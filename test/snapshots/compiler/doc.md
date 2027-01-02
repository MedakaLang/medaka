# META
source_lines=2501
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/doc.mdk — the native `medaka doc` documentation extractor.
--
-- A doc-comment extractor and Markdown renderer, in two modes:
--   • SINGLE-FILE (`runDoc`) — one module in, one Markdown page on stdout.
--   • LIBRARY (`computeModuleDoc` + `renderLibrary`, driven by
--     `medaka doc --out DIR`) — many modules in, one page each plus an index
--     and a machine-readable inventory, with what no single-file run can do:
--     `rebucketLibraryImpls`, links from a signature's types to their pages and
--     links from an entry to its source.
--
-- Both modes share one pipeline: harvest comments from the lexer's
-- side-channel (`collectComments`), match them to top-level declarations by
-- source position, infer schemes through the SAME multi-module loader path
-- `check`/`run`/LSP use (`projectEntrySchemes`, so an import-bearing module
-- resolves its siblings — S-doc-multimodule), and render.
--
-- Entries are extracted from the RAW, PRE-DESUGAR program, so `renderSig`
-- shows the surface a reader wrote.  Type rendering is this file's own
-- `ppTyP`, not `types/typecheck.ppTy`, because the latter DROPS `TyEffect`
-- rows and interface method types carry them.

import frontend.lexer.{Comment, collectComments, commentLine, commentText}
import frontend.parser.{
  parseWithPositions,
  parseResult,
  parseErrorLine,
  parseErrorCol,
  parseErrorMessage,
  DeclPos,
  positionsDecls,
  declPosLine,
}
import frontend.ast.{
  KindAnn(..),
  Decl(..),
  ExternDecl(..),
  Ty(..),
  EffAtomTy(..),
  qualifierSource,
  effAtomSurface,
  binderDomainSurface,
  ctorBindersSource,
  tyParamSources,
  Constraint(..),
  DataVis(..),
  Variant(..),
  ConPayload(..),
  Field(..),
  IfaceMethod(..),
  ifaceMethodName,
  Require(..),
  LetBind(..),
  Pat(..),
  UsePath(..),
  UseMember(..),
  useMemberLocal,
  DeriveRef,
  deriveRefName,
  authTermsSurface,
}
import support.foreign_names.{exportAliases, preludeAliases}
import types.repr.{Scheme(..), ppScheme}
import types.publish.{pubSchemes}
import frontend.resolve_trust.{internalExterns}
import support.util.{
  zipL, joinWith, preludeModuleId, reverseL, escStr, splitNl, lookupAssoc,
  startsWith, dedupBy
}
import support.path.{baseOf, chopExt, canonicalOrSelf}
import support.stage_count.{stageExit}
import driver.judge_text.{judgeText}
import driver.diagnostics.{projectEntrySchemes, freshLoad, loadErrorText}
import driver.module_mint.{canonicalPathId}
import driver.loader.{loadProgramFilesLocatedE}
import driver.source_read.{readSource}
import driver.module_trust.{stdlibHolds}
import tools.doc_groups.{
  ModuleGroup(..), importNotes, isSupport, membersShown, moduleGroups,
  ungroupedTitle
}
import frontend.desugar.{dataDerivers, newtypeDerivers, typeKindedParams}
import frontend.import_qualifier.{moduleQualifier}
import json.{Json(..), jObject, jArray, render}
import args.{ArgSpec, spec, switch, value, withStrictDash}
import list.{findMap, last, lookup, partition, take, unique, zip}
import map as M
import set as S
import string.{
  countWhere, split, stripPrefix, stripSuffix, toLowerAscii, trimAscii,
  trimRight
}
import string as Str
import regex.{
  Regex, Match, compileOrPanic, isMatch, replaceAll, escape, find as findMatch,
  findAll
}

-- ── cli surface ──────────────────────────────────────────────────────────
export
docHelpText : String
docHelpText = stringConcat [
  "medaka doc — Generate Markdown documentation for a file or module library\n",
  "\n", "Usage:\n", "  medaka doc <file.mdk>\n",
  "  medaka doc --out DIR <file.mdk> [<file.mdk> ...]\n",
  "  medaka doc --check [--except FILE] <file.mdk> [<file.mdk> ...]\n", "\n",
  "Single-file mode prints Markdown for every PUBLIC declaration (with\n",
  "inferred type schemes) in <file.mdk> to stdout.\n", "\n",
  "Library mode (--out DIR) writes one Markdown page per module, an\n",
  "index.md linking them (the standard library's names are on all-names.md),\n",
  "and an inventory.json (every name with its kind, signature,\n",
  "documentation and page) into DIR.\n", "\n",
  "Check mode (--check) writes nothing. It reads the page of each module of\n",
  "the standard library given and reports, with exit 1, every name its prose\n",
  "has in backticks that the page does not show: neither a name of the page\n",
  "or the prelude, nor one written with its module's path, as in `list.sort`.\n",
  "\n", "  --out DIR      output directory; enables library mode\n",
  "  --check        check the names in the prose of each page\n",
  "  --except FILE  with --check, spans that are no names: a line for each, with\n",
  "                 the module, a tab and the span\n"
]

-- `withStrictDash`: an undeclared `-x` would otherwise fall through as the target
-- file; it is rejected as an unknown flag.
export
docArgSpec : ArgSpec
docArgSpec =
  withStrictDash
    (spec "doc" [
      value ["--out"] "DIR" "output directory; enables library mode",
      switch ["--check"] "check the names in the prose of each page",
      value ["--except"] "FILE" "with --check, spans that are no names",
    ])

-- ── doc_entry ──────────────────────────────────────────────────────────────
-- de_name / de_sig (never empty) / de_head (the call shape `name a b _` of a
-- value entry, naming its parameters from the defining clauses — see
-- `clauseHeads`; "" when the entry has no parameter to name) /
-- de_doc (stripped doc prose, may be "") /
-- de_kind (S-doc-surface-truth: the ATTRIBUTION facts about the declaration
-- this entry came from, threaded at extraction time rather than re-derived by
-- parsing de_sig back — the sig is a rendering, not a data structure) /
-- de_line (the declaration's source line, which is what places a `-- # Title`
-- section heading relative to the entries around it).
export data DocEntry = DocEntry String String String String DocKind Int

-- What kind of declaration produced an entry, for the library-mode impl
-- rebucketing pass (`rebucketLibraryImpls`).  `KTypeDecl` marks a `data`/
-- `newtype` declaration — the evidence that this module OWNS that type name.
-- `KImplOn` carries the head type-constructor name of the impl's FIRST type
-- argument (`impl Debug (Array a)` -> `Some "Array"`), or `None` when the impl
-- has no type arguments or its head is a type VARIABLE (`impl Debug a`), which
-- has no owner by construction.  `KSection` is not a declaration at all: a
-- `-- # Title` comment between declarations, rendered as a page section and
-- excluded from the index and the inventory.  Everything else is `KPlain`.
public export data DocKind =
  | KPlain
  | KTypeDecl
  | KImplOn (Option String)
  | KSection

-- One row of the comment table: (source line, text, block).  The last component is the
-- start line of the `{- -}` comment the row came from, or 0 for a line
-- comment.  It is what lets `markedDoc` stop at the end of a doc block
-- instead of absorbing a maintainer note written directly under it.
type CommentRow = (Int, String, Int)

-- ── small string helpers (builtins; mirror doctest's local wrappers) ────────
dlen : String -> Int
dlen s = stringLength s

-- ── pre-desugar type rendering ──────────────────────────────────────────
-- NOTE: types/typecheck.ppTy drops `TyEffect` rows, but interface method
-- types carry effect rows that doc output needs to show.  So this module
-- has its own precedence-passing renderer that keeps `TyEffect`/`TyRow`.

ppTyP : Int -> Ty -> String
ppTyP _ (TyCon { tyConName = s }) = s
ppTyP _ (TyVar s) = s
ppTyP _ (TyTuple ts) = "(" ++ joinWith ", " (map (ppTyP 0) ts) ++ ")"
ppTyP p (TyApp f x) =
  let s = "\{ppTyP 1 f} \{ppTyP 2 x}"
  if p >= 2 then "(" ++ s ++ ")" else s
ppTyP p (TyFun a b) =
  let s = "\{ppTyP 1 a} -> \{ppTyP 0 b}"
  if p >= 1 then "(" ++ s ++ ")" else s
ppTyP p (TyEffect effs tail t) =
  let s = "<\{ppEffInsideDoc effs tail}> \{ppTyP 0 t}"
  if p >= 1 then "(" ++ s ++ ")" else s
-- A label-free join takes its parenthesised type-argument spelling
-- (`f (e | e2) b`), matching printer_types.mdk.
-- Intentional cross-file duplicate of printer_types.mdk's `ppTyPrec` clause; not
-- consolidating (same divergent-by-design printer trio as `ppEffAtomDoc` below).
-- lint-disable-next-line rule-duplicate-body
ppTyP _ (TyRow [] (a :: b :: rest) _) = "(\{joinWith " | " (a :: b :: rest)})"
-- A bare row atom (#997) is already atomic (no wrapped type), so — unlike
-- `TyEffect` above — it never needs precedence-parens at any `p`.
ppTyP _ (TyRow effs tail _) = "<\{ppEffInsideDoc effs tail}>"
ppTyP _ (TyAuth ps _) = authTermsSurface escStr ps
ppTyP _ (TyNamed n t d) = "(\{n} : \{ppTyP 0 t}\{binderDomainSurface d})"
-- A qualifier takes the whole application on its left, so a qualified type
-- that is itself an argument keeps its parentheses: `List (String @root)`
-- is a list of bounded texts, and `List String @root` is not.
ppTyP p (TyQual t ns _) =
  let s = "\{ppTyP 2 t} \{qualifierSource escStr ns}"
  if p >= 2 then "(\{s})" else s
ppTyP _ (TyConstrained cs t) =
  let csStr = match cs
    [c] => ppConstrDoc c
    _ => "(" ++ joinWith ", " (map ppConstrDoc cs) ++ ")"
  "\{csStr} => \{ppTyP 0 t}"

-- shared `<...>` row-body renderer for `TyEffect`/`TyRow` (factored out of
-- `TyEffect`'s arm above so `TyRow` doesn't duplicate it — lint's
-- rule-duplicate-body would flag an inlined copy).
ppEffInsideDoc : List EffAtomTy -> List String -> String
ppEffInsideDoc effs tails =
  let labs = map ppEffAtomDoc effs
  match tails
    [] => joinWith ", " labs
    _ =>
      let tls = joinWith " | " tails
      match effs
        [] => tls
        _ => "\{joinWith ", " labs} | \{tls}"

-- effect atom: the label and its written parameter, spelled as the parser
-- reads it.
ppEffAtomDoc : EffAtomTy -> String
ppEffAtomDoc a = effAtomSurface escStr a

-- a constraint `Iface arg…` (mirror pp_c inside TyConstrained / pp_requires).
ppConstrDoc : Constraint -> String
ppConstrDoc (Constraint { constraintHead = iface, constraintArgs = args }) =
  match args
    [] => iface
    _ => "\{iface} \{joinWith " " (map (ppTyP 2) args)}"

ppTyDoc : Ty -> String
ppTyDoc t = ppTyP 0 t

-- ── Comment-text extraction ───────────────────────────────────────────────

-- Strip the `-- ` prefix from a line-comment text, returning the bare prose.
--   "--"            -> ""
--   "-- foo"        -> "foo"   (3-char `-- ` prefix)
--   "--foo"         -> "foo"   (len>2, drop first 2)
dashSpaceRe : Regex
dashSpaceRe = compileOrPanic "^-- "

commentBody : String -> String
commentBody t =
  if t == "--" then
    ""
  else if isMatch dashSpaceRe t then
    stringSlice 3 (dlen t) t
  else if dlen t > 2 then
    stringSlice 2 (dlen t) t
  else
    ""

-- doctest.mdk's OWN rule for "this comment line is a doctest INPUT line",
-- spelled out on the raw comment lexeme: `isInputLine c = startsWith "-- > "
-- (clText c)` (compiler/tools/doctest.mdk).  Kept here as the single place
-- doc's example detection is tied to doctest's, so the two cannot drift.
isDoctestInputText : String -> Bool
isDoctestInputText t = startsWith "-- > " t

-- The prose body of a LINE comment, with one correction on top of
-- `commentBody` (S2-2).
--
-- doc's segmenter (`isExampleStart`) keys on a `> ` prefix in the extracted
-- BODY; doctest keys on the literal 5-char `-- > ` prefix in the RAW lexeme.
-- Enumerating `commentBody`'s branches against `isDoctestInputText` shows the
-- two agree on every comment shape but ONE: `--> x` (no space after the `--`)
-- takes the 2-char-strip branch and yields the body `> x`, which doctest never
-- runs — so doc must not fence it and label it "run by `medaka test`", a claim
-- `medaka test` contradicts.
--
-- For exactly that shape the body's leading `>` is emitted MARKDOWN-ESCAPED
-- (`\> x`): it renders as the literal text the author wrote (rather than as a
-- blockquote, which is what an unescaped leading `>` means in Markdown), and
-- it cannot open an `ExampleSeg`.  An `ExampleSeg` therefore exists iff
-- doctest would collect the same line, which is what makes the fence's marker
-- true.  Block-comment lines need no correction: doctest's `expandBlock`
-- reshapes an inner `> x` into `-- > x` and runs it, which is precisely what
-- `isExampleStart` accepts.
docLineBody : String -> String
docLineBody t =
  let body = commentBody t
  if isDoctestInputText t || not (isExampleStart body) then
    body
  else
    "\\" ++ body

-- Undo `docLineBody`'s escape.  Inside a fenced example block a line is
-- reproduced VERBATIM, so the prose-level Markdown escape must not leak into
-- the fence.
unescapeGtPrefix : String -> String
unescapeGtPrefix line =
  if startsWith "\\> " line then stringSlice 1 (dlen line) line else line

-- Expand a comment into table rows.  Block comments expand to one row per
-- inner line, all tagged with the block's start line.  Line comments →
-- [(line, docLineBody text, 0)].
expandComment : Comment -> List CommentRow
expandComment c =
  let t = commentText c
  if startsWith "{-" t then
    let n = dlen t
    -- OCaml String.sub t 2 (n-4): start 2, LENGTH n-4 → end index n-2.
    -- stringSlice takes (start, end), so end = n-2 (drops the 2-char `-}`).
    let inner = if n >= 4 then stringSlice 2 (n - 2) t else ""
    expandBlockLines (commentLine c) 0 None (splitNl inner)
  else
    [(commentLine c, docLineBody t, 0)]

-- A prose line is trimmed.  Inside a fenced code block a line keeps its
-- indentation past the opening fence's, as CommonMark reads a fence, so an
-- indented example renders as written.  [fence] is the open fence's marker
-- and indentation.
expandBlockLines : Int ->
  Int ->
  Option (String, Int) ->
  List String ->
  List CommentRow
expandBlockLines _ _ _ [] = []
expandBlockLines baseLine i fence (line :: rest) =
  let t = trimAscii line
  let (text, next) = match fence
    None => match fenceMarker t
      Some marker => (t, Some (marker, leadingSpaces line))
      None => (t, None)
    Some (marker, indent) =>
      if startsWith marker t then
        (t, None)
      else
        (trimRight (Str.drop (min indent (leadingSpaces line)) line), fence)
  (baseLine + i, text, baseLine) :: expandBlockLines baseLine (i + 1) next rest

-- The run of backticks or tildes, three or more, that opens a fence.
fenceMarker : String -> Option String
fenceMarker t
  | startsWith "```" t = Some (Str.takeWhile (== '`') t)
  | startsWith "~~~" t = Some (Str.takeWhile (== '~') t)
  | otherwise = None

leadingSpaces : String -> Int
leadingSpaces line = stringLength (Str.takeWhile (== ' ') line)

-- splitNl → support/util.mdk (imported above; #242 dedup of the splitNl cluster).

-- ── comment table ───────────────────────────────────────────────────────────

-- The rows of the file, in its order.
buildCommentTbl : List Comment -> List CommentRow
buildCommentTbl comments = flatMap expandComment comments

-- The last row of each line that has one, as its text and block.
type CommentIndex = M.Map Int (String, Int)

commentIndex : List CommentRow -> CommentIndex
commentIndex rows = M.fromList (map ((l, t, b) => (l, (t, b))) rows)

-- Return doc prose for the decl at [startLine]: the doc comment inside the
-- maximal consecutive run of comments immediately above it (no line gap),
-- per `markedDoc`.  Newline-joined + trimmed.
findDocForLine : CommentIndex -> Int -> String
findDocForLine tbl startLine =
  markedDoc (collectDocLines tbl (startLine - 1) [])

-- The doc comment above each of [lines] (1-based) in [src], without its marker, or "".
export
docsAbove : String -> List Int -> List String
docsAbove src lines =
  let rows = commentIndex (buildCommentTbl (collectComments src))
  map (line => stripPipePrefix (findDocForLine rows line)) lines

-- Collect backwards; accumulator ends up in ascending line order.
collectDocLines : CommentIndex -> Int -> List CommentRow -> List CommentRow
collectDocLines tbl line acc = match M.get line tbl
  None => acc
  Some (t, b) => collectDocLines tbl (line - 1) ((line, t, b) :: acc)

-- THE RULE for what renders (`stdlib/README.md` § "Writing documentation"):
-- only a MARKED comment is documentation.  Within a run of comment rows, the
-- doc is the marker row and every row after it that belongs to the same
-- comment: the rest of the `{- | -}` block, or the following line comments
-- of a `-- |` run.  Rows before the marker and rows from a different comment
-- after it are maintainer notes and are dropped.  A run with no marker
-- documents nothing.
--
-- Where a marker may sit: on the run's first row (blank and decorative rows
-- excepted, `markerEligibleAfter`), or on the FIRST row of a `{- -}` block
-- anywhere in the run.  A `| ` deeper inside a line-comment run is user
-- content — a wrapped `data` declaration or a table row (S2-3) — and must not
-- start a doc; that is also why a `-- |` run cannot follow a note without a
-- blank line between them.
--
-- A `lint-disable…` row is a suppression directive for the linter, not prose:
-- it sits between the doc and its declaration and is dropped from the doc.
markedDoc : List CommentRow -> String
markedDoc rows = match dropToMarker True rows
  [] => ""
  (_, t, b) :: rest =>
    trimAscii
      (joinWith
        "\n"
        (t :: filter (x => not (isLintDirective x)) (sameBlockTexts b rest)))

isLintDirective : String -> Bool
isLintDirective t = startsWith "lint-disable" (trimAscii t)

dropToMarker : Bool -> List CommentRow -> List CommentRow
dropToMarker _ [] = []
dropToMarker atStart ((l, t, b) :: rest)
  | hasPipeMarker t && (atStart || b > 0 && l == b) = (l, t, b) :: rest
  | otherwise = dropToMarker (atStart && markerEligibleAfter t) rest

sameBlockTexts : Int -> List CommentRow -> List String
sameBlockTexts _ [] = []
sameBlockTexts b ((_, t, b2) :: rest) =
  if b2 == b then t :: sameBlockTexts b rest else []

-- Section headings: every `-- # Title` line comment, as (line, title).  A
-- section is a page-level grouping of the entries that follow it, not
-- documentation of any one declaration, so it is collected from the whole
-- table rather than attached to a decl.
sectionsFrom : List CommentRow -> List (Int, String)
sectionsFrom rows = filterMap sectionHeading rows

sectionHeading : CommentRow -> Option (Int, String)
sectionHeading (l, t, b)
  | b == 0 && startsWith "# " t = Some (l, trimAscii (stringSlice 2 (dlen t) t))
  | otherwise = None

-- ── signature rendering ────────────────────────────────────────────────────

ppDataVariant : List (String, KindAnn) -> Variant -> String
ppDataVariant [] (Variant name (ConPos [])) = name
ppDataVariant binders (Variant name (ConPos tys)) =
  "\{name} \{ctorBindersSource binders}\{joinWith " " (map (ppTyP 2) tys)}"
ppDataVariant binders (Variant name (ConNamed fs _)) =
  "\{name} \{ctorBindersSource binders}{ \{joinWith ", " (map ppFieldDoc fs)} }"

-- positional with the variants; a short list reads as "no binders".
padBindersDoc : List Variant ->
  List (List (String, KindAnn)) ->
  List (List (String, KindAnn))
padBindersDoc [] _ = []
padBindersDoc (_ :: vs) (b :: bs) = b :: padBindersDoc vs bs
padBindersDoc (_ :: vs) [] = [] :: padBindersDoc vs []

ppFieldDoc : Field -> String
ppFieldDoc (Field fn ft) = "\{fn} : \{ppTyDoc ft}"

ppRequiresDoc : List Require -> String
ppRequiresDoc [] = ""
ppRequiresDoc rs = " requires " ++ joinWith ", " (map ppRequireOne rs)

ppRequireOne : Require -> String
ppRequireOne (Require { requireHead = iface, requireArgs = tys }) = match tys
  [] => iface
  _ => "\{iface} \{joinWith " " (map (ppTyP 2) tys)}"

-- Render the signature line for [name].  The AST annotation WINS when the
-- author wrote one (`DTypeSig`/`DExtern`), because it is the surface a reader
-- wrote and `ppTyDoc` renders it faithfully — `ppScheme` (types/typecheck)
-- DROPS constraint contexts and `TyEffect` rows, so rendering off the inferred
-- scheme silently published `unique : List a -> List a` for a source line reading
-- `unique : Ord a => List a -> List a` (#2448).  Only when there is no written
-- annotation at all (a bare `DFunDef`, or a `let` group) is the inferred scheme
-- the sole source of truth; its lossiness there is a separate problem.
valueSig : String -> SchemeIndex -> Option Ty -> String
valueSig name _ (Some ty) = "\{name} : \{ppTyDoc ty}"
valueSig name schemes None = match M.get name schemes
  Some s => "\{name} : \{ppScheme s}"
  None => name

-- Last match wins, so a user's top-level binding is preferred to a same-named
-- interface method scheme that stands before it.
type SchemeIndex = M.Map String Scheme

schemeIndex : List (String, Scheme) -> SchemeIndex
schemeIndex schemes = M.fromList schemes

-- The lines of an interface's methods, `  name : ty`.  The parser gives a method
-- with a default body a second entry, typed `_`, for the body: the method has
-- one line here, which says that there is a default.
ppIfaceMethods : List IfaceMethod -> List String
ppIfaceMethods methods =
  let (typed, bodies) = partition (m => ifaceMethodType m /= "_") methods
  let defaulted =
    S.fromList (map ifaceMethodName (filter ifaceMethodHasBody methods))
  map
    (m =>
      let name = ifaceMethodName m
      let note = if S.has name defaulted then defaultNote else ""
      "  \{name} : \{ifaceMethodType m}\{note}")
    (dedupBy ifaceMethodName (typed ++ bodies))

defaultNote : String
defaultNote = "  -- has a default"

ifaceMethodType : IfaceMethod -> String
ifaceMethodType (IfaceMethod _ ty _ _) = ppTyDoc ty

ifaceMethodHasBody : IfaceMethod -> Bool
ifaceMethodHasBody (IfaceMethod _ _ body _) = isSome body

-- Compute (name, sig) for a public decl, or None to skip it.  Mirror render_sig.
--
-- The leading `Bool` is the doc-bare-externs flag (S-doc-surface-truth hole (c)): when
-- True, an UNEXPORTED `extern` is documented anyway.  It is set for exactly one
-- module — the stdlib's `runtime` (`PrimitivePage` below) — because `export` status is
-- MEANINGLESS there, verified first-hand rather than assumed: `stdlib/runtime.mdk`
-- contains no `export` at all, and a selective import of one of its names is a
-- hard error ("Module 'runtime' has no exported name 'stringLength'"), so nothing
-- can reach those 138 externs by importing them — they are visible only because
-- runtime.mdk IS the prelude.  Every OTHER module's `pub = False` decls are
-- genuinely private helpers and stay undocumented, which is why this is a
-- per-module exception (keyed on which file it is) and not a global
-- "ignore `pub`" relaxation.
renderSig : Bool -> Decl -> SchemeIndex -> Option (String, String)
renderSig _ (DTypeSig True name ty _) schemes =
  Some (name, valueSig name schemes (Some ty))
renderSig _ (DFunDef True name _ _ _ _) schemes =
  Some (name, valueSig name schemes None)
renderSig bare (DExtern (ExternDecl { edPub = pub, edName = name, edTy = ty, ... })) schemes
  | pub || bare = Some (name, valueSig name schemes (Some ty))
renderSig _ (DLetGroup True bindings) schemes = match bindings
  (LetBind name _ _ _) :: _ => Some (name, valueSig name schemes None)
  [] => None
renderSig _ (DData { dataVis = vis, dataName = name, dataParams = params, dataParamKinds = kinds, dataExtern = True }) _
  | not (dataVisPrivate vis) = Some (
    name,
    "extern data \{joinWith " " (name :: tyParamSources params kinds)}",
  )
renderSig _ (DData { dataVis = vis, dataName = name, dataParams = params, dataParamKinds = kinds, dataCtors = variants, dataCtorBinders = binders }) _
  | not (dataVisPrivate vis) =
    let head = joinWith " " (name :: tyParamSources params kinds)
    let body = match variants
      [] => ""
      _ =>
        if dataVisAbstract vis then
          "  -- abstract: the constructors are not exported"
        else
          "\n  = "
            ++ joinWith
              "\n  | "
              (map
                (vb => ppDataVariant (snd vb) (fst vb))
                (zipL variants (padBindersDoc variants binders)))
    Some (name, "data \{head}\{body}")
renderSig _ (DInterface { pub = True, name, typarams, typaramKinds, methods }) _ =
  let head = joinWith " " (name :: tyParamSources typarams typaramKinds)
  let ms = ppIfaceMethods methods
  let body = match ms
    [] => ""
    _ => "\n" ++ joinWith "\n" ms
  Some (name, "interface \{head}\{body}")
renderSig _ (DTypeAlias { tyAliasPub = True, tyAliasName = name, tyAliasParams = params, tyAliasParamKinds = kinds, tyAliasRhs = ty }) _ =
  let head = joinWith " " (name :: tyParamSources params kinds)
  Some (name, "type \{head} = \{ppTyDoc ty}")
renderSig _ (DNewtype { newtypePub = True, newtypeName = name, newtypeParams = params, newtypeParamKinds = kinds, newtypeCtor = ctor, newtypeCtorBinders = binders, newtypeFieldTy = ty }) _ =
  let head = joinWith " " (name :: tyParamSources params kinds)
  Some (
    name,
    "newtype \{head} = \{ctor} \{ctorBindersSource binders}\{ppTyP 2 ty}",
  )
renderSig _ (DImpl { pub = True, iface, tys, reqs }) _ =
  let args = match tys
    [] => ""
    _ => " " ++ joinWith " " (map (ppTyP 2) tys)
  Some (iface ++ args, "impl \{iface}\{args}\{ppRequiresDoc reqs}")
renderSig _ _ _ = None

dataVisPrivate : DataVis -> Bool
dataVisPrivate VisPrivate = True
dataVisPrivate _ = False

-- ── parameter names ──────────────────────────────────────────────────────
-- A value entry's signature is `name : type`, which names no parameter, yet
-- its prose refers to parameters by name (`n`, `sep`, `xs` — the register in
-- stdlib/README.md § Writing documentation).  The head line makes those names
-- visible on the page: one call shape per value entry, `name a b _`, derived
-- from the defining clauses.  Each argument position takes the variable the
-- FIRST clause binding a plain variable there uses (so `take _ []` then
-- `take n (x :: xs)` yields `take n _`); a position no clause binds to a
-- variable renders `_`.  A head with nothing named is omitted, so a
-- point-free or zero-argument value and a wholly destructuring one show the
-- signature alone.  An `extern` and an interface method have no clauses and
-- no head.
clauseHeads : List Decl -> M.Map String String
clauseHeads decls = clauseHeadsGo decls M.empty

clauseHeadsGo : List Decl -> M.Map String (List String) -> M.Map String String
clauseHeadsGo [] acc = M.mapWithKey renderHead acc
clauseHeadsGo ((DFunDef _ name pats _ _ _) :: rest) acc =
  let names = map headArgName pats
  clauseHeadsGo
    rest
    (M.insertWith (new have => mergeArgs have new) name names acc)
clauseHeadsGo ((DAttrib _ d) :: rest) acc = clauseHeadsGo (d :: rest) acc
clauseHeadsGo (_ :: rest) acc = clauseHeadsGo rest acc

-- The argument names of two clauses, position by position, the first named binding at
-- each position standing.
mergeArgs : List String -> List String -> List String
mergeArgs [] ys = ys
mergeArgs xs [] = xs
mergeArgs (x :: xs) (y :: ys) = (if x == "_" then y else x) :: mergeArgs xs ys

-- The variable a clause argument binds, or `_` when the pattern binds none
-- at its top: an as-pattern names the whole argument; a constructor, tuple,
-- list, literal or record pattern does not.
headArgName : Pat -> String
headArgName (PVar v _ _) = v
headArgName (PAs v _ _ _) = v
headArgName (PAnn p _ | PLoc _ p) = headArgName p
headArgName _ = "_"

renderHead : String -> List String -> String
renderHead name args =
  if all (== "_") args then "" else joinWith " " (name :: args)

headFor : String -> M.Map String String -> String
headFor name heads = optionOr "" (M.get name heads)

-- An abstract export (`export data`, not `public export data`) publishes the
-- type and keeps its constructors private, so the reference shows the head
-- alone: a constructor no importer can name is not part of the surface.
dataVisAbstract : DataVis -> Bool
dataVisAbstract VisAbstract = True
dataVisAbstract _ = False

-- Which module a page documents, where that decides what the page says: the stdlib's
-- catalog of host externs, whose unexported `extern`s are documented anyway (hole (c)),
-- its prelude, another of its modules, or a file outside it, whatever that file's name.
public export data PageKind =
  | PrimitivePage
  | PreludePage
  | LibraryPage
  | ProjectPage
  deriving (Eq)

pageKindOf : List String -> String -> <IO> PageKind
pageKindOf roots filename = match last roots
  Some stdlibDir if stdlibHolds
    stdlibDir
    filename => match docModuleName roots filename
    "runtime" => PrimitivePage
    name => if name == preludeModuleId then PreludePage else LibraryPage
  _ => ProjectPage

-- ── attribution: what kind of declaration is this? (hole (b)) ───────────────

declKind : Decl -> DocKind
declKind (DImpl { tys = tys }) = KImplOn (headTyName tys)
declKind (DData { dataName = _ }) = KTypeDecl
declKind (DNewtype { newtypeName = _ }) = KTypeDecl
declKind _ = KPlain

-- Every type name this module DECLARES, public or private (S2-1).
--
-- `declKind` above answers the same question about a RENDERED entry, and that
-- is not good enough for ownership: `renderSig` emits no entry at all for a
-- private `data`/`newtype`, so an owner map built from entries is blind to a
-- privately-declared type and `rebucketLibraryImpls` would otherwise fall through to
-- its bare-name clause and file the impl on an unrelated module's page.  A
-- declaration is evidence of ownership whether or not it is public, so the
-- owner map is built from the RAW decls instead.
declaredTypeName : Decl -> List String
declaredTypeName (DData { dataName = n }) = [n]
declaredTypeName (DNewtype { newtypeName = n }) = [n]
declaredTypeName _ = []

headTyName : List Ty -> Option String
headTyName [] = None
headTyName (t :: _) = tyHeadName t

-- The head type CONSTRUCTOR of a type application spine: `Array a` -> `Array`,
-- `Array` -> `Array`, `a` -> None (a type variable owns nothing).
tyHeadName : Ty -> Option String
tyHeadName (TyCon { tyConName = s }) = Some s
tyHeadName (TyApp f _) = tyHeadName f
tyHeadName _ = None

-- ── entry extraction ───────────────────────────────────────────────────────

-- Expand a public DLetGroup into one (name, DocEntry) per binding.
allLetgroupEntries : Bool ->
  List LetBind ->
  Int ->
  SchemeIndex ->
  CommentIndex ->
  List (String, DocEntry)
allLetgroupEntries False _ _ _ _ = []
allLetgroupEntries True bindings line schemes tbl =
  let doc = findDocForLine tbl line
  letgroupEntriesGo bindings schemes doc line

letgroupEntriesGo : List LetBind ->
  SchemeIndex ->
  String ->
  Int ->
  List (String, DocEntry)
letgroupEntriesGo xs0 schemes doc line = go xs0
  where
    go [] = []
    go ((LetBind name _ _ _) :: rest) =
      let sigStr = valueSig name schemes None
      (name, DocEntry name sigStr "" doc KPlain line) :: go rest

-- ── derived instances (`deriving (…)`) ─────────────────────────────────────
-- `export data Duration = Duration Int deriving (Eq, Ord, Debug)`
-- (`stdlib/time/duration.mdk`) would otherwise publish ONE entry — the type — and nothing
-- for the three instances it brings into existence, so the reference would assert
-- by omission that `Duration` has no `Eq` (#2436).  Those instances are real:
-- `desugar.mdk`'s `expandDecl` turns each `DeriveRef` into exactly
-- `impl C (T p…) requires C p…` (`applyDeriveParams`/`appliedHead`/
-- `paramRequires`), a PUBLIC `DImpl`.
--
-- They are SYNTHESIZED here rather than read off the desugared program because
-- this file extracts from the RAW, PRE-DESUGAR decls on purpose (the surface
-- the author wrote).  The synthesis mirrors `applyDeriveParams` exactly — head
-- `(T p…)` when the type has params, bare `T` when it has none, and one
-- `requires C p` per param — so the rendered line is the impl desugar actually
-- generates, not an approximation of it.  Entry name and `DocKind` mirror
-- `renderSig`'s own `DImpl` arm (`iface ++ args`, `KImplOn (Some T)`) so that
-- dedup, anchors, and `rebucketLibraryImpls` treat a derived instance and a
-- hand-written one identically.
--
-- Derived entries carry NO doc prose: the type's doc comment belongs to the
-- type's entry, and repeating it under three instance headings would be noise.
-- Which type-shape a `deriving (…)` clause is attached to — carries exactly
-- the shape info `dataDerivers`/`newtypeDerivers` need to answer "does this
-- class have a deriver for this shape," so `derivedEntries` can filter
-- against the SAME oracle `unknownDerive`/`declDeriveErrors` (desugar.mdk)
-- already use to reject an unsupported class at compile time.
data DeriveShape = ShapeData (List Variant) | ShapeNewtype String Ty

-- True when `iface` has a deriver for this shape, per the canonical tables.
hasDeriver : String ->
  List String ->
  List (Option KindAnn) ->
  DeriveShape ->
  String ->
  Bool
hasDeriver tyName params kinds (ShapeData variants) iface =
  elem iface (map fst (dataDerivers tyName params kinds variants))
hasDeriver tyName params kinds (ShapeNewtype con fty) iface =
  elem iface (map fst (newtypeDerivers tyName params kinds con fty))

derivedEntries : String ->
  List String ->
  List (Option KindAnn) ->
  DeriveShape ->
  Int ->
  List DeriveRef ->
  List (String, DocEntry)
derivedEntries tyName params kinds shape line xs0 = go xs0
  where
    go [] = []
    go (d :: ds) =
      let iface = deriveRefName d
      let rest = go ds
      if not (hasDeriver tyName params kinds shape iface) then
        rest
      else
        let args = derivedHead tyName params
        let name = "\{iface} \{args}"
        let sigStr =
          "impl \{iface} \{args}\{derivedRequires iface (typeKindedParams params kinds)}"
        (name, DocEntry name sigStr "" "" (KImplOn (Some tyName)) line) :: rest

-- `T` with no params, `(T a b)` with them — `ppTyP 2`'s rendering of the head
-- `appliedHead` builds.
derivedHead : String -> List String -> String
derivedHead tyName [] = tyName
derivedHead tyName params = "(\{joinWith " " (tyName :: params)})"

-- `requires C a, C b` — `paramRequires`, one constraint per TYPE-kinded
-- param (a row or authority parameter owes none).
derivedRequires : String -> List String -> String
derivedRequires _ [] = ""
derivedRequires iface params =
  " requires " ++ joinWith ", " (map (p => "\{iface} \{p}") params)

noDerives : List DeriveRef -> Bool
noDerives [] = True
noDerives _ = False

-- (typeName, params, derives) for a decl carrying a non-empty `deriving (…)`
-- clause, else None.  A PRIVATE `data`/`newtype` is excluded here exactly as
-- in `renderSig`: an unpublished type's instances are not part of the surface.
derivesOf : Decl ->
  Option (String, List String, List (Option KindAnn), List DeriveRef, DeriveShape)
derivesOf (DData { dataVis = vis, dataName = n, dataParams = ps, dataParamKinds = ks, dataCtors = variants, dataDerives = ds })
  | not (dataVisPrivate vis) && not (noDerives ds) =
    Some (n, ps, ks, ds, ShapeData variants)
derivesOf (DNewtype { newtypePub = True, newtypeName = n, newtypeParams = ps, newtypeParamKinds = ks, newtypeCtor = con, newtypeFieldTy = fty, newtypeDerives = ds })
  | not (noDerives ds) = Some (n, ps, ks, ds, ShapeNewtype con fty)
derivesOf _ = None

-- The type's own entry (exactly what the single-entry path would have made)
-- followed by one entry per derived class.
derivingEntries : Bool ->
  Decl ->
  Int ->
  SchemeIndex ->
  CommentIndex ->
  (String, List String, List (Option KindAnn), List DeriveRef, DeriveShape) ->
  List (String, DocEntry)
derivingEntries bare decl line schemes tbl (tyName, params, kinds, derives, shape) =
  let doc = findDocForLine tbl line
  let own = match renderSig bare decl schemes
    None => []
    Some (name, sigStr) =>
      [(name, DocEntry name sigStr "" doc (declKind decl) line)]
  own ++ derivedEntries tyName params kinds shape line derives

-- ── re-exports ──────────────────────────────────────────────────────────────
-- `export import m.{a, b as c}` documents one entry per member, under the name
-- the member has here.  A re-export is not a top-level binding of the page's
-- module, so its signature is read from the module it comes from: the type its
-- author wrote (an interface method's joined with the interface's own
-- constraint), or the declaration of a type or interface.  A value nobody
-- annotated renders its inferred scheme.  Only a name with none of these, and a
-- type or interface re-exported under another name, whose declaration names
-- something this page's reader cannot write, is documented by its origin alone.

-- What a module of re-exported names says of them: the written surface of each
-- name it declares, and its inferred schemes.
data Origin = Origin {
  originSurface : M.Map String Surface,
  originSchemes : SchemeIndex,
}

-- `Method` carries the interface's head as a constraint, `Filterable f`.
data Surface = Written Ty | Method String Ty | Declared Decl

noOrigin : Origin
noOrigin = Origin { originSurface = M.empty, originSchemes = M.empty }

reexportEntries : Int ->
  CommentIndex ->
  List (String, Origin) ->
  (List String, List UseMember) ->
  List (String, DocEntry)
reexportEntries line tbl origins (path, members) =
  let doc = findDocForLine tbl line
  let originMod = joinWith "." path
  let origin = optionOr noOrigin (lookupAssoc originMod origins)
  map
    (m =>
      let local = useMemberLocal m
      let sig = reexportSig originMod origin m
      (local, DocEntry local sig "" doc KPlain line))
    members

reexportSig : String -> Origin -> UseMember -> String
reexportSig originMod origin m =
  -- An `export import` cannot rename, so this is also the name of the origin's
  -- own declaration.
  let name = useMemberLocal m
  let byOrigin = "\{name} : re-export of \{originMod}.\{name}"
  match M.get name origin.originSurface
    Some (Written ty) => "\{name} : \{ppTyDoc ty}"
    Some (Method goal ty) => "\{name} : \{constrainedBy goal (ppTyDoc ty)}"
    Some (Declared decl) =>
      optionOr
        byOrigin
        (map snd (renderSig False (asReexported m decl) origin.originSchemes))
    None => match M.get name origin.originSchemes
      Some s => "\{name} : \{ppScheme s}"
      None => byOrigin

-- A type re-exported without `(..)` leaves its constructors behind.
asReexported : UseMember -> Decl -> Decl
asReexported (UseMember _ False _ _) (decl@(DData { dataName = _ })) =
  DData { decl | dataVis = VisAbstract }
asReexported _ decl = decl

-- The written surface of each name [decls] declares.  An interface method with
-- a default body is listed twice, the written type first, so the first stands.
surfacesOf : List Decl -> M.Map String Surface
surfacesOf decls =
  fold
    (acc (name, surface) =>
      if M.has name acc then acc else M.insert name surface acc)
    M.empty
    (flatMap declSurfaces decls)

declSurfaces : Decl -> List (String, Surface)
declSurfaces (DAttrib _ decl) = declSurfaces decl
declSurfaces (DTypeSig _ name ty _) = [(name, Written ty)]
declSurfaces (DExtern (ExternDecl { edName = name, edTy = ty, ... })) =
  [(name, Written ty)]
declSurfaces (decl@(DInterface { name, typarams, methods })) =
  let goal = joinWith " " (name :: typarams)
  (name, Declared decl)
    :: map ((IfaceMethod method ty _ _) => (method, Method goal ty)) methods
declSurfaces (decl@(DData { dataName = name })) = [(name, Declared decl)]
declSurfaces (decl@(DNewtype { newtypeName = name })) = [(name, Declared decl)]
declSurfaces (decl@(DTypeAlias { tyAliasName = name })) =
  [(name, Declared decl)]
declSurfaces _ = []

-- Dotted module id -> what that module says of its names, for every
-- `export import m.{…}` in the page's raw decls.
originTable : String ->
  String ->
  List String ->
  List Decl ->
  <IO> List (String, Origin)
originTable runtimeSrc coreSrc roots decls =
  map
    (path => (joinWith "." path, originOf runtimeSrc coreSrc roots path))
    (dedupBy (joinWith ".") (map fst (filterMap useGroupOf decls)))

-- Quiet where `docSchemesFor` is loud: an origin module that cannot be found or
-- loaded costs a re-export line its signature, never the page.  `core` is the
-- implicit prelude, so it is never a member of the importing module's loaded
-- graph; an origin's schemes come from a load of its own.
originOf : String -> String -> List String -> List String -> <IO> Origin
originOf runtimeSrc coreSrc roots path =
  match findOriginFile roots (joinWith "/" path)
    None => noOrigin
    Some p => Origin {
      originSurface = match map parseResult (readSource p)
        Ok (Ok decls) => surfacesOf decls
        _ => M.empty,
      originSchemes =
        match (projectEntrySchemes
          (freshLoad (_ => None) p roots runtimeSrc coreSrc))
          None => M.empty
          Some ss => schemeIndex (pubSchemes ss),
    }

findOriginFile : List String -> String -> <IO> Option String
findOriginFile [] _ = None
findOriginFile (r :: rs) rel =
  let p = "\{r}/\{rel}.mdk"
  if fileExists p then Some p else findOriginFile rs rel

-- Match a re-exporting `export import m.{a, b}`, returning (path, members).
-- Only `UseGroup` re-exports name members; `export import m.*` / `m as A` name
-- none individually and are left alone.
useGroupOf : Decl -> Option (List String, List UseMember)
useGroupOf (DUse True (UseGroup path members) _) = Some (path, members)
useGroupOf _ = None

reexportLines : List Decl -> List DeclPos -> S.Set Int
reexportLines decls positions =
  zip decls positions
    |> filter ((decl, _) => isSome (useGroupOf decl))
    |> map ((_, pos) => declPosLine pos)
    |> S.fromList

-- The driver: zip decls with their positions, fold collecting entries, dedup by
-- name (first wins), emit in source order.  Mirror extract_entries.
extractEntries : Bool ->
  List Decl ->
  List DeclPos ->
  List (String, Scheme) ->
  List (String, Origin) ->
  List Comment ->
  List DocEntry
extractEntries bare decls positions schemes origins comments =
  let tbl = commentIndex (buildCommentTbl comments)
  let pairs = zip decls positions
  let heads = clauseHeads decls
  let result =
    extractFold
      bare
      heads
      pairs
      (schemeIndex schemes)
      origins
      tbl
      []
      (S.fromList [])
  reverseL (fst result)

-- Fold over (decl, pos) pairs.  State: (revEntries, seenNames).  Returns it.
extractFold : Bool ->
  M.Map String String ->
  List (Decl, DeclPos) ->
  SchemeIndex ->
  List (String, Origin) ->
  CommentIndex ->
  List DocEntry ->
  S.Set String ->
  (List DocEntry, S.Set String)
extractFold bare heads xs0 schemes origins tbl revs0 seen0 = go xs0 revs0 seen0
  where
    go [] revEntries seen = (revEntries, seen)
    -- An attribute documents nothing itself: the declaration under it is the
    -- entry, at the attribute's line, which is where its doc comment sits above.
    go ((DAttrib _ decl, dp) :: rest) revEntries seen =
      go ((decl, dp) :: rest) revEntries seen
    go ((decl, dp) :: rest) revEntries seen =
      let line = declPosLine dp
      match multiEntriesFor bare decl line schemes origins tbl
        Some extras =>
          let acc = foldExtras extras revEntries seen
          go rest (fst acc) (snd acc)
        None => match renderSig bare decl schemes
          None => go rest revEntries seen
          Some (name, sigStr) =>
            if S.has name seen then
              go rest revEntries seen
            else
              let doc = findDocForLine tbl line
              go
                rest
                (DocEntry
                    name
                    sigStr
                    (headFor name heads)
                    doc
                    (declKind decl)
                    line
                  :: revEntries)
                (S.insert name seen)

-- Interleave `-- # Title` sections with the entries by source line: a section
-- precedes the first entry declared after it.  Both lists arrive in
-- ascending line order.
insertSections : List (Int, String) -> List DocEntry -> List DocEntry
insertSections [] entries = entries
insertSections ((l, title) :: secs) [] =
  sectionEntry l title :: insertSections secs []
insertSections ((l, title) :: secs) (e :: es) =
  if l < entryLine e then
    sectionEntry l title :: insertSections secs (e :: es)
  else
    e :: insertSections ((l, title) :: secs) es

-- The entries with each section that holds only re-exports, declared on one of
-- the lines [reexported], moved after the module's own.
reexportsLast : S.Set Int -> List DocEntry -> List DocEntry
reexportsLast reexported entries =
  let isReexport = e => S.has (entryLine e) reexported
  let (moved, own) =
    partition
      (run => match run
        first :: rest =>
          isSection first && not (isEmpty rest) && all isReexport rest
        [] => False)
      (sectionRuns entries)
  flat (own ++ moved)

-- The entries cut before each section heading.
sectionRuns : List DocEntry -> List (List DocEntry)
sectionRuns entries =
  foldRight
    (e runs => match runs
      (run@(first :: _)) :: rest if not (isSection first) => (e :: run) :: rest
      _ => [e] :: runs)
    []
    entries

sectionEntry : Int -> String -> DocEntry
sectionEntry line title = DocEntry title "" "" "" KSection line

entryLine : DocEntry -> Int
entryLine (DocEntry _ _ _ _ _ line) = line

-- The three decl shapes that expand to MANY entries (a `let` group, a
-- re-exporting `export import`, a `data`/`newtype` with a `deriving (…)`
-- clause); `None` means "one entry at most, ask `renderSig`".
multiEntriesFor : Bool ->
  Decl ->
  Int ->
  SchemeIndex ->
  List (String, Origin) ->
  CommentIndex ->
  Option (List (String, DocEntry))
multiEntriesFor bare decl line schemes origins tbl = match letgroupOf decl
  Some (isPub, bindings) =>
    Some (allLetgroupEntries isPub bindings line schemes tbl)
  None => match useGroupOf decl
    Some pm => Some (reexportEntries line tbl origins pm)
    None => map (derivingEntries bare decl line schemes tbl) (derivesOf decl)

-- Add each letgroup extra if its name is unseen (first wins).
foldExtras : List (String, DocEntry) ->
  List DocEntry ->
  S.Set String ->
  (List DocEntry, S.Set String)
foldExtras [] revEntries seen = (revEntries, seen)
foldExtras ((name, e) :: rest) revEntries seen =
  if S.has name seen then
    foldExtras rest revEntries seen
  else
    foldExtras rest (e :: revEntries) (S.insert name seen)

-- Match a DLetGroup, returning (is_pub, bindings) or None.
letgroupOf : Decl -> Option (Bool, List LetBind)
letgroupOf (DLetGroup isPub bindings) = Some (isPub, bindings)
letgroupOf _ = None

-- ── Markdown rendering (mirror render_markdown) ─────────────────────────────
--
-- S-doc-library-mode rendering fixes (contract §4 E): the extracted doc prose
-- can (1) start with a literal `| ` Haddock marker (`{- | ... -}` / `-- | ...`
-- — the block/line-comment convention that flags a comment as attached doc
-- prose rather than a stray note) which must be stripped, not rendered, and
-- (2) contain a doctest example (`> expr` + its expected-output lines up to
-- the next blank line/EOF, doctest.mdk's own `-- > ` convention after
-- `commentBody` strips the leading `-- `) which must render as a fenced code
-- block, not a Markdown blockquote.  `renderDocProse` is the single place
-- both fixes apply, so every consumer (per-entry docs, the module header lead
-- paragraph) gets clean Markdown.

-- Does this prose line carry a leading `| ` (or bare `|`) Haddock marker?
hasPipeMarker : String -> Bool
hasPipeMarker line = startsWith "| " line || line == "|"

-- Strip a leading `| ` (or bare `|`) marker from a prose line.  Applied ONLY
-- where a marker can legitimately sit (`markerEligibleAfter` below) — never to
-- every prose line, because a `|`-led line deeper in prose is USER CONTENT (a
-- BNF alternative, a Markdown table row) and deleting its `|` silently
-- destroys what the author wrote (S2-3).
stripPipePrefix : String -> String
stripPipePrefix line =
  if startsWith "| " line then
    stringSlice 2 (dlen line) line
  else if line == "|" then
    ""
  else
    line

-- Can a Haddock marker still sit on the NEXT line of a doc block?
--
-- Normally the marker is on the block's very first line (`{- | ... -}` marks
-- once at the top; a continuation `--   line two` never repeats it).  But a
-- decorative, unmarked section-separator comment (`-- ── Duration ──`) can
-- sit directly above a `-- | ...`-marked one with no
-- blank line between, and `findDocForLine`'s proximity rule merges both into
-- ONE doc block — putting the marker on an interior line.  So marker
-- eligibility survives a blank line and a decorative separator, and nothing
-- else; the first real prose (or the marker itself) ends it.
--
-- "Decorative" is read off the first character: not a letter and not a digit
-- and not a space.  That covers the box-drawing/dash/equals rules the tree
-- actually writes, without this file naming a Unicode literal, and it
-- excludes indented continuation prose (which starts with a space).
markerEligibleAfter : String -> Bool
markerEligibleAfter line = line == "" || isDecorativeLine line

decorativeLineRe : Regex
decorativeLineRe = compileOrPanic "^[^a-zA-Z0-9 ]"

isDecorativeLine : String -> Bool
isDecorativeLine line = isMatch decorativeLineRe line

-- A run of extracted doc-prose lines is either plain prose or a doctest
-- example block (starts at a `> ` line, extends through following non-blank
-- lines — its expected-output lines — up to the next blank line or EOF).
-- lint-disable-next-line rule-clone-type
data DocSegment = ProseSeg (List String) | ExampleSeg (List String)
data SegMode = ModeProse | ModeExample

isExampleStart : String -> Bool
isExampleStart line = startsWith "> " line

-- Flush the current accumulator (source order) as a segment, dropping an
-- all-blank prose run (keeps paragraph gaps from becoming empty segments).
pushSeg : SegMode -> List String -> List DocSegment -> List DocSegment
pushSeg _ [] segs = segs
pushSeg ModeProse acc segs =
  let ls = reverseL (dropWhileBlank acc)
  if all (== "") ls then segs else ProseSeg ls :: segs
pushSeg ModeExample acc segs = ExampleSeg (reverseL acc) :: segs

-- The accumulator is reversed, so its head is the run's LAST line: dropping
-- leading blanks here trims the paragraph gap that precedes an example, which
-- would otherwise render as a double blank line above the fence.
dropWhileBlank : List String -> List String
dropWhileBlank ("" :: rest) = dropWhileBlank rest
dropWhileBlank ls = ls

-- The `Bool` is marker eligibility: True while a Haddock `| ` marker could
-- still legitimately open this doc block (see `markerEligibleAfter`).  It
-- starts True (the block's first line), is consumed by the one marker the
-- block may carry, and is never restored — a `|`-led line after that is user
-- content.
docSegGo : List String ->
  SegMode ->
  Bool ->
  List String ->
  List DocSegment ->
  List DocSegment
docSegGo [] mode _ acc segs = reverseL (pushSeg mode acc segs)
docSegGo (line :: rest) ModeProse markerOk acc segs =
  if isExampleStart line then
    docSegGo rest ModeExample False [line] (pushSeg ModeProse acc segs)
  else if markerOk && hasPipeMarker line then
    docSegGo rest ModeProse False (stripPipePrefix line :: acc) segs
  else
    docSegGo
      rest
      ModeProse
      (markerOk && markerEligibleAfter line)
      (line :: acc)
      segs
docSegGo (line :: rest) ModeExample _ acc segs =
  if line == "" then
    docSegGo rest ModeProse False [] (pushSeg ModeExample acc segs)
  else
    docSegGo rest ModeExample False (unescapeGtPrefix line :: acc) segs

docSegments : List String -> List DocSegment
docSegments lines = docSegGo lines ModeProse True [] []

-- An `ExampleSeg` is a doctest: `medaka test` extracts and runs it
-- (`compiler/tools/doctest.mdk`), so every rendered example is a verified
-- one.  The segmenter and doctest agree on what an example IS because
-- `docLineBody` (above) neutralises the one comment shape (`--> x`) whose
-- body would reach `isExampleStart` without satisfying doctest's `-- > `
-- rule; `isDoctestInputText` is the single place that rule is spelled.
-- Change `isExampleStart` or `docLineBody` together, never one alone.
renderDocSegment : DocSegment -> String
renderDocSegment (ProseSeg ls) = joinWith "\n" ls
renderDocSegment (ExampleSeg ls) = "```medaka\n" ++ joinWith "\n" ls ++ "\n```"

-- Render extracted doc prose (an entry's own doc, or a module's header
-- comment) as valid Markdown: marker stripped, doctest examples fenced.
renderDocProse : String -> String
renderDocProse doc =
  if doc == "" then
    ""
  else
    let segs = docSegments (splitNl doc)
    joinWith "\n\n" (map renderDocSegment segs)

-- The module's own header: the comment block starting at the first comment in
-- the file (contiguous by line, so it stops at the first line with no comment),
-- when a gap separates it from [firstDecl], the line of the first declaration
-- that is not an import.  A block directly above that declaration is its doc,
-- whether or not the declaration is public, and one below it heads nothing.
moduleHeaderFrom : Option Int -> List CommentRow -> String
moduleHeaderFrom _ [] = ""
moduleHeaderFrom firstDecl (tbl@((startLine, _, _) :: _)) =
  let rows = collectHeaderLines (commentIndex tbl) startLine
  if any (startLine + length rows >= _) firstDecl then "" else markedDoc rows

firstDeclLine : List Decl -> List DeclPos -> Option Int
firstDeclLine decls positions =
  zip decls positions
    |> find ((decl, _) => not (isPlainImport decl))
    |> map ((_, pos) => declPosLine pos)

isPlainImport : Decl -> Bool
isPlainImport (DUse isPub _ _) = not isPub
isPlainImport _ = False

collectHeaderLines : CommentIndex -> Int -> List CommentRow
collectHeaderLines tbl line = match M.get line tbl
  None => []
  Some (t, b) => (line, t, b) :: collectHeaderLines tbl (line + 1)

-- A page: title, the header's lead paragraph, how to import the module, the rest
-- of the header, the entries, then a closing "Instances" section.  A `KSection` renders as a `##` section heading (and
-- demotes every entry heading after it to `###`; an entry above the page's
-- first section stays at `##`).  An `impl` on a type (`Eq Int`,
-- `Debug (List a)`) never gets a heading in the main run of the page: it is
-- named on the "Instances" line under its type's entry when the page declares
-- that type, and otherwise in the closing section's list,
-- grouped by type.  An impl WITH prose of its own is also rendered as an
-- entry inside the closing section, and the listings link to it.
renderMarkdown : Links ->
  PageKind ->
  String ->
  String ->
  List DocEntry ->
  String
renderMarkdown links kind moduleName header entries =
  let titleBlock = "# " ++ moduleName ++ "\n\n"
  let (lead, others) = leadParagraph (renderDocProse header)
  let headerBlock =
    stringConcat
      (map
        (++ "\n\n")
        (filter (/= "") ([lead] ++ scopeNotes kind moduleName ++ [others])))
  let main = mainRun entries
  let tbl = pageAnchors moduleName entries
  stringConcat
    (titleBlock
      :: primitiveLayerBanner kind
      :: headerBlock
      :: renderRun links tbl entries main
        ++ [renderInstancesSection links tbl entries])

-- The first paragraph of a header, which says what the module is, and the rest.
leadParagraph : String -> (String, String)
leadParagraph prose = match stringIndexOf "\n\n" prose
  Some at => (stringSlice 0 at prose, stringSlice (at + 2) (dlen prose) prose)
  None => (prose, "")

-- How a program reaches the page's names.  `primitiveLayerBanner` says it for the
-- primitives, and where a project's module is imported from is not known here.
scopeNotes : PageKind -> String -> List String
scopeNotes LibraryPage moduleName = importNotes moduleName
scopeNotes PreludePage _ =
  ["Every file can use the names on this page without an import."]
scopeNotes _ _ = []

-- Renders the main run in order; the flag is whether a section heading has
-- been rendered ahead of the entry, which sets the entry's heading level.
renderRun : Links ->
  AnchorTable ->
  List DocEntry ->
  List DocEntry ->
  List String
renderRun links tbl entries run = go False run
  where
    go _ [] = []
    go underSection (e :: rest) =
      renderEntry underSection links tbl entries e
        :: go (underSection || isSection e) rest

-- The prelude-only page publishes host externs whose `<type><Op>` names sit
-- beside the library layer's (`stringToUpper` / `string.toUpperAscii`); the page
-- says which layer it is so the two do not read as rival APIs.
primitiveLayerBanner : PageKind -> String
primitiveLayerBanner kind
  | kind == PrimitivePage =
    "> These are the host primitives. They are in scope everywhere without an\n> import, and their `<type><Op>` names (`stringToUpper`, `intToString`)\n> mark them as the primitive layer. Prefer the library name where one\n> exists (`string.toUpperAscii`, `float.parse`), and reach for a name on this\n> page only when no library module covers it.\n\n"
  | otherwise = ""

-- The entries the page renders before its closing "Instances" section: every
-- entry that is not a listed impl, minus each section heading with no
-- rendered entry under it before the next section or the end of the run.
-- `renderMarkdown` and `pageAnchors` both take this run, so a dropped
-- heading has no anchor row either.
mainRun : List DocEntry -> List DocEntry
mainRun entries = dropEmptySections (filter (e => not (isListedImpl e)) entries)

dropEmptySections : List DocEntry -> List DocEntry
dropEmptySections [] = []
dropEmptySections (e :: rest)
  | isSection e && not (startsEntry rest) = dropEmptySections rest
  | otherwise = e :: dropEmptySections rest

startsEntry : List DocEntry -> Bool
startsEntry [] = False
startsEntry (e :: _) = not (isSection e)

isSection : DocEntry -> Bool
isSection (DocEntry _ _ _ _ KSection _) = True
isSection _ = False

isImpl : DocEntry -> Bool
isImpl (DocEntry _ _ _ _ (KImplOn _) _) = True
isImpl _ = False

-- An impl entry whose name carries at least one type argument (`Eq Int`,
-- `Debug (a, b)`) — the shape the instance listings absorb.  `impl Foo` with
-- no arguments has no type to be listed under and stays an ordinary entry.
isListedImpl : DocEntry -> Bool
isListedImpl (DocEntry name _ _ _ (KImplOn _) _) = instanceHead name /= ""
isListedImpl _ = False

-- The interface name of an impl entry: `Eq (List a)` -> `Eq`.
instanceIface : String -> String
instanceIface name = match stringIndexOf " " name
  None => name
  Some i => stringSlice 0 i name

-- The type part of an impl entry's name: `Eq (List a)` -> `(List a)`,
-- `Eq Int` -> `Int`, `Foo` -> "".
instanceHead : String -> String
instanceHead name = match stringIndexOf " " name
  None => ""
  Some i => stringSlice (i + 1) (dlen name) name

-- What an impl is listed under: its head type constructor when it has one
-- (`Eq (List a)` and `Mappable List` both file under `List`), else the
-- literal type part of its name (`(a, b)` for a tuple instance).
instanceKey : DocEntry -> String
instanceKey (DocEntry _ _ _ _ (KImplOn (Some hd)) _) = hd
instanceKey (DocEntry name _ _ _ _ _) = instanceHead name

renderEntry : Bool ->
  Links ->
  AnchorTable ->
  List DocEntry ->
  DocEntry ->
  String
renderEntry _ _ _ _ (DocEntry title _ _ _ KSection _) = "## \{title}\n\n"
renderEntry underSection links tbl entries (e@(DocEntry name sig head doc kind _)) =
  let level = if underSection then "### " else "## "
  let header = "\{level}`\{name}`\n\n"
  let headLine = if head == "" then "" else "\n" ++ head
  let sigBlock = "```\n\{sig}\{headLine}\n```\n"
  let instances = match kind
    KTypeDecl => instanceLine tbl (instancesOf name entries)
    _ => ""
  let rendered = renderDocProse doc
  let docBlock = if rendered == "" then "" else "\n" ++ rendered ++ "\n"
  let types = typesLine links.typeAt name sig
  let implemented =
    if inventoryKind e == InvInterface then links.implementedBy name else ""
  let source = sourceLine name (links.sourceOf e)
  "\{header}\{sigBlock}\{types}\{docBlock}\{instances}\{implemented}\{source}\n"

-- ── links out of an entry ────────────────────────────────────────────────
-- What an entry links to: the heading of a type or an interface its signature
-- names, and the line of the source that declares it.  `None` is no link.
data Links = Links {
  typeAt : String -> Option String,
  sourceOf : DocEntry -> Option String,
  implementedBy : String -> String,
}

-- A page alone links to its own types, and does not know where its source is.
ownLinks : String -> List DocEntry -> Links
ownLinks moduleName entries = Links {
  typeAt = typeTargets moduleName entries M.empty,
  sourceOf = _ => None,
  implementedBy = _ => "",
}

-- What a page links each type to: its own heading for it, else what [elsewhere]
-- has.  The type a module is named for, `Map` on the page of `map`, is what the
-- whole page is about and gets no link.
typeTargets : String ->
  List DocEntry ->
  M.Map String String ->
  String ->
  Option String
typeTargets moduleName entries elsewhere =
  let own = M.mapWithKey (_ a => "#" ++ a) (typeAnchors moduleName entries)
  let all = M.delete (moduleQualifier moduleName) (M.union own elsewhere)
  name => M.get name all

-- The anchor of each type and interface with a heading on a page.
typeAnchors : String -> List DocEntry -> M.Map String String
typeAnchors moduleName entries =
  let tbl = pageAnchors moduleName entries
  entries
    |> filter isTypeEntry
    |> map (e => (entryName e, anchorOf tbl e))
    |> M.fromList

isTypeEntry : DocEntry -> Bool
isTypeEntry e =
  not (isSection e)
    && (inventoryKind e == InvType || inventoryKind e == InvInterface)

entryName : DocEntry -> String
entryName (DocEntry name _ _ _ _ _) = name

-- Links between the pages of a library.  The page's own types come first, then the
-- one page that declares a type: a type two modules declare, neither of them this
-- one, is named without a link.
libraryLinks : M.Map String String ->
  M.Map (String, Int) String ->
  M.Map String (List String) ->
  ModuleDoc ->
  Links
libraryLinks types homes implementors (ModuleDoc kind moduleName _ entries _) =
  let sourceOf (e@(DocEntry name _ _ _ _ line)) =
    if kind == ProjectPage then
      None
    else
      let home =
        if isImpl e then M.getOr moduleName (name, line) homes else moduleName
      Some (sourceHref home line)
  Links {
    typeAt = typeTargets moduleName entries types,
    sourceOf = sourceOf,
    implementedBy =
      iface => implementedLine types (M.getOr [] iface implementors),
  }

-- The types of the library that implement each interface, from the modules a
-- program is expected to import.
libraryImplementors : List ModuleDoc -> M.Map String (List String)
libraryImplementors mds = mds |> filter (md => not (isSupport (mdName md))) |> flatMap implementations |> M.groupOn fst |> M.mapWithKey (_ found => sortUnique (map snd found))
  where
    implementations (ModuleDoc _ _ _ entries _) =
      map
        (e => (instanceIface (entryName e), implementorName e))
        (filter isListedImpl entries)

-- The type of an impl as a reader writes it: the head constructor, and `(a, b)`
-- for a tuple.
implementorName : DocEntry -> String
implementorName e =
  let key = instanceKey e
  match stripPrefix "__tuple" key
    Some rest =>
      let digits = optionOr rest (stripSuffix "__" rest)
      let arity = optionOr 2 (stringToInt digits)
      "(\{joinWith ", " (take arity ["a", "b", "c", "d", "e", "f", "g"])})"
    None => key

sortUnique : List String -> List String
sortUnique names = toList (S.fromList names)

-- `Implemented by: `Int`, [`Option`](core.md#option)`
implementedLine : M.Map String String -> List String -> String
implementedLine _ [] = ""
implementedLine types names =
  let linked n = match M.get n types
    Some target => "[`\{n}`](\{target})"
    None => "`\{n}`"
  "\nImplemented by: \{joinWith ", " (map linked names)}\n"

-- From `docs/stdlib/`, where the library's pages are committed.  The line is the
-- one the pages were generated from, and the committed pages have to match a
-- fresh run, so in any one commit the two agree.
sourceHref : String -> Int -> String
sourceHref moduleName line =
  "../../stdlib/\{Str.replaceAll "." "/" moduleName}.mdk#L\{intToString line}"

-- Where each type of the library is described.  A name on several pages is
-- re-exported by all but one, which the prelude's page or a `data` declaration
-- tells.
libraryTypes : List ModuleDoc -> M.Map String String
libraryTypes mds =
  filterMap
    (found => describedAt (map snd found))
    (M.groupOn fst (flatMap typePages mds))

-- The target of the page that declares a type, or of the only page with it.
describedAt : List (String, Bool) -> Option String
describedAt found = match (filter snd found, found)
  ([(target, _)], _) | ([], [(target, _)]) => Some target
  _ => None

-- A page's types, each with its target and whether the page declares it.
typePages : ModuleDoc -> List (String, (String, Bool))
typePages (ModuleDoc kind moduleName _ entries _) =
  let declared =
    S.fromList
      (map
        entryName
        (filter (e => kind == PreludePage || isTypeDecl e) entries))
  map
    ((name, anchor) =>
      (name, ("\{moduleName}.md#\{anchor}", S.has name declared)))
    (M.entries (typeAnchors moduleName entries))

isTypeDecl : DocEntry -> Bool
isTypeDecl (DocEntry _ _ _ _ KTypeDecl _) = True
isTypeDecl _ = False

-- The module each `impl` is written in, which is not always the one whose page
-- shows it.
implHomes : List ModuleDoc -> M.Map (String, Int) String
implHomes mds = M.fromList (flatMap homesOf mds)
  where
    homesOf (ModuleDoc _ moduleName _ entries _) =
      map
        ((DocEntry name _ _ _ _ line) => ((name, line), moduleName))
        (filter isImpl entries)

-- The modules that may hold the page of an impl [md] declares, by the names of its
-- impls' types in lower case (`rebucketLibraryImpls`).
export
implPageNames : ModuleDoc -> List String
implPageNames (ModuleDoc _ _ _ entries _) = filterMap pageName entries
  where
    pageName (DocEntry _ _ _ _ (KImplOn (Some head)) _) =
      Some (toLowerAscii head)
    pageName _ = None

-- `Types: [`Option`](core.md#option)`, for the types a signature names that have
-- an entry to link to.  `Int`, `List` and the other built-in types have none, so a
-- signature of those alone gets no line.
typesLine : (String -> Option String) -> String -> String -> String
typesLine typeAt name sig =
  let linked n = map (target => "[`\{n}`](\{target})") (typeAt n)
  match filterMap linked (filter (/= name) (typeNames sig))
    [] => ""
    links => "\nTypes: \{joinWith ", " links}\n"

-- The capitalized names of a rendered declaration that stand for types: not its
-- constructors, its effect labels or the text of a bound.
typeNames : String -> List String
typeNames sig =
  let constructors = S.fromList (constructorNames sig)
  let bare =
    if isEmpty constructors then
      sig
    else
      replaceAll newtypeCtorRe "" (replaceAll constructorRe "" sig)
  findAll typeNameRe (replaceAll notTypesRe "" bare)
    |> map (m => m.text)
    |> unique

typeNameRe : Regex
typeNameRe = compileOrPanic "\\b[A-Z][A-Za-z0-9_']*"

-- A quoted bound, an effect row, and the authority after an `@`.
notTypesRe : Regex
notTypesRe = compileOrPanic "\"[^\"]*\"|<[^<>]*>|@[A-Za-z]+"

sourceLine : String -> Option String -> String
sourceLine _ None = ""
sourceLine name (Some href) = "\n[Source of `\{name}`](\{href})\n"

-- Every impl entry on the page whose head type constructor is `tyName`.
instancesOf : String -> List DocEntry -> List DocEntry
instancesOf tyName entries = filter (e => implHeadIs tyName e) entries

implHeadIs : String -> DocEntry -> Bool
implHeadIs tyName (DocEntry _ _ _ _ (KImplOn (Some hd)) _) = hd == tyName
implHeadIs _ _ = False

-- `Instances: \`Eq\`, \`Ord\`, [\`Debug\`](#debug-list-a)` — a documented
-- impl links to its own heading, an undocumented one is just named.
instanceLine : AnchorTable -> List DocEntry -> String
instanceLine _ [] = ""
instanceLine tbl impls =
  "\nInstances: " ++ joinWith ", " (map (instanceRef tbl) impls) ++ "\n"

instanceRef : AnchorTable -> DocEntry -> String
instanceRef tbl e = match e
  DocEntry name _ _ doc _ _ =>
    let iface = "`" ++ instanceIface name ++ "`"
    if doc == "" then iface else "[\{iface}](#\{anchorOf tbl e})"

-- The closing section: one list line per type the page does not declare
-- (`Eq Int` on `core`, `Debug (a, b)`), in first-seen order, followed by the
-- documented impls as entries.  Empty when the page lists no impl at all.
renderInstancesSection : Links -> AnchorTable -> List DocEntry -> String
renderInstancesSection links tbl entries =
  let listed = filter isListedImpl entries
  let orphans = filter (e => not (hasTypeEntry entries e)) listed
  let keys = unique (map instanceKey orphans)
  let bullets = match keys
    [] => ""
    _ => "\{joinWith "\n" (map (orphanLine tbl orphans) keys)}\n\n"
  let documented =
    stringConcat
      (map
        (renderEntry True links tbl entries)
        (filter (e => entryDoc e /= "") listed))
  if bullets == "" && documented == "" then
    ""
  else
    "## Instances\n\n\{bullets}\{documented}"

orphanLine : AnchorTable -> List DocEntry -> String -> String
orphanLine tbl orphans key =
  let mine = filter (e => instanceKey e == key) orphans
  "- `\{key}`: \{joinWith ", " (map (instanceRef tbl) mine)}"

hasTypeEntry : List DocEntry -> DocEntry -> Bool
hasTypeEntry entries (DocEntry _ _ _ _ (KImplOn (Some hd)) _) =
  any (e => isTypeNamed hd e) entries
hasTypeEntry _ _ = False

isTypeNamed : String -> DocEntry -> Bool
isTypeNamed n (DocEntry name _ _ _ KTypeDecl _) = name == n
isTypeNamed _ _ = False

entryDoc : DocEntry -> String
entryDoc (DocEntry _ _ _ doc _ _) = doc

-- ── top-level driver ────────────────────────────────────────────────────────
-- Mirror bin/main.ml's `doc` arm: parse (capturing positions + comments),
-- typecheck a desugared copy for schemes ([] on type error), extract entries
-- from the RAW (pre-desugar) program + positions, render Markdown.
--
-- runtimeSrc / coreSrc are the prelude sources (runtime.mdk + core.mdk), read
-- by the caller from MEDAKA_ROOT; src is the target file; filename gives the
-- module-name basename; roots are the import search roots (`check`'s
-- `targetSearchRoots stdlibDir target`, front_gate.mdk) so an
-- import-bearing target resolves its siblings before inferring schemes.
export
runDoc : String -> String -> String -> String -> List String -> <IO> String
runDoc runtimeSrc coreSrc src filename roots =
  match computeModuleDoc runtimeSrc coreSrc src filename roots
    md => renderModulePage md

-- ── library mode (S-doc-library-mode) ───────────────────────────────────────
-- A module's full extracted doc: which module it is, name (page/index title, page filename minus
-- `.md`), header (lead paragraph, from `moduleHeaderFrom`), entries, and the
-- type names the module DECLARES — public or private, straight off the raw
-- decls, which is the ownership evidence `rebucketLibraryImpls` reads (S2-1;
-- the entries alone cannot answer it, see `declaredTypeName`).
-- Constructors are public (with `DocEntry`/`DocKind`) so `doc_test.mdk` can
-- build pages; `medaka doc --out` reads it only through `mdName` and
-- `renderLibrary`.
public export data ModuleDoc =
  ModuleDoc PageKind String String (List DocEntry) (List String)

export
mdName : ModuleDoc -> String
mdName (ModuleDoc _ n _ _ _) = n

-- Extern names the prelude-only `runtime` page omits, on top of the resolver's
-- `internalExterns`. `isInternalExtern` drops an extern found in either list.
-- `dropInternalExterns` applies that test only when `primitiveLayer` holds,
-- so every other page keeps these names.
-- `internalExterns` is imported, not copied: a name added to the resolver
-- guard leaves the page in the same change. Each name here is a compiler or
-- harness internal that the resolver does not guard. `__fallthrough__` and
-- `__setRef__` are the spellings in the raw runtime.mdk this page reads, before
-- desugar renames them.
-- This list is doc-only: `resolve.mdk` never imports it.
docOnlyExcluded : List String
docOnlyExcluded = [
  "__fallthrough__",
  "__setRef__",
  "setRef",
  "assertSnapshot",
  "indexError",
  "indexErrorAt",
  "sliceError",
  "debugStringLit",
  "debugCharLit",
  "buildFingerprint",
  "buildCommit",
  "buildDate",
]

dropInternalExterns : Bool -> List DocEntry -> List DocEntry
dropInternalExterns False entries = entries
dropInternalExterns True entries =
  filter (e => not (isInternalExtern e)) entries

isInternalExtern : DocEntry -> Bool
isInternalExtern (DocEntry name _ _ _ _ _) =
  elem name internalExterns || elem name docOnlyExcluded

-- A page's name. A stdlib module is named by its key, so
-- `stdlib/crypto/hmac.mdk` is `crypto.hmac`; any other file keeps its
-- basename. Both callers append the stdlib directory as the last root.
docModuleName : List String -> String -> <IO> String
docModuleName roots filename = match reverseL roots
  stdlibDir :: _ =>
    let dir = canonicalOrSelf stdlibDir
    let path = canonicalOrSelf filename
    if startsWith (dir ++ "/") path then
      canonicalPathId [] [dir] path
    else
      chopExt (baseOf filename)
  [] => chopExt (baseOf filename)

-- Library mode documents a batch of files; a file that does not parse must be
-- reported by path (`path:line:col: message`), since `computeModuleDoc` would
-- otherwise panic with a bare "parse error" that names no file.
export
docParseError : String -> String -> Option String
docParseError path src = match parseResult src
  Ok _ => None
  Err e =>
    Some
      "\{path}:\{parseErrorLine e}:\{parseErrorCol e}: \{parseErrorMessage e}"

-- Shared by `runDoc` (single-file) and library mode: parse, infer schemes,
-- extract entries + the module header, in one place so both modes see
-- identical resolution behavior.
export
computeModuleDoc : String ->
  String ->
  String ->
  String ->
  List String ->
  <IO> ModuleDoc
computeModuleDoc runtimeSrc coreSrc src filename roots =
  let parsed = parseWithPositions src
  let rawDecls = fst parsed
  let positions = positionsDecls (snd parsed)
  let comments = collectComments src
  let schemes = docSchemesFor runtimeSrc coreSrc filename roots rawDecls
  let origins = originTable runtimeSrc coreSrc roots rawDecls
  let moduleName = docModuleName roots filename
  let tbl = buildCommentTbl comments
  let header = moduleHeaderFrom (firstDeclLine rawDecls positions) tbl
  let kind = pageKindOf roots filename
  let primitiveLayer = kind == PrimitivePage
  let entries =
    dropInternalExterns
      primitiveLayer
      (extractEntries
        primitiveLayer
        rawDecls
        positions
        schemes
        origins
        comments)
  ModuleDoc
    kind
    moduleName
    header
    (reexportsLast
      (reexportLines rawDecls positions)
      (insertSections (sectionsFrom tbl) entries))
    (flatMap declaredTypeName rawDecls)

-- One module's page with no library around it.
renderModulePage : ModuleDoc -> String
renderModulePage (md@(ModuleDoc _ name _ entries _)) =
  renderPageWith (ownLinks name entries) md

renderPageWith : Links -> ModuleDoc -> String
renderPageWith links (ModuleDoc kind name header entries _) =
  renderMarkdown links kind name header entries

-- The files of a library's reference, as (name, text): a page for each module, the
-- index and the inventory.  All of them read the entries where
-- `rebucketLibraryImpls` files them, so an impl is indexed on the page it is on.
export
renderLibrary : List ModuleDoc -> List (String, String)
renderLibrary written =
  let mds = rebucketLibraryImpls written
  let types = libraryTypes mds
  let homes = implHomes written
  let implementors = libraryImplementors written
  let page md =
    let links = libraryLinks types homes implementors md
    ("\{mdName md}.md", renderPageWith links md)
  let names = match indexGroups mds
    [] => []
    _ => [("\{namesPage}.md", renderNames mds)]
  map page mds
    ++ names
    ++ [("index.md", renderIndex mds), ("inventory.json", renderInventory mds)]

-- ── which page an impl is on ────────────────────────────────────────────────
--
-- `impl Debug (Array a)` is declared in `stdlib/core.mdk`, and a reader looks for
-- it on `array`'s page.  In library mode an impl entry moves to the page of the
-- module that owns the head type constructor of its first argument.  Single-file
-- `medaka doc` knows no other page, so `runDoc` does not call this.
--
-- The owner of a type `T` is:
--
--   1. the module that declares it by `data` or `newtype`, public or private,
--      read off the declarations (`declaredTypeName`): a private type renders
--      no entry to read;
--   2. failing that, the module whose name is `T` in lower case, if a signature of its
--      own entries mentions `T`.  This is for a type the compiler builds in, such
--      as `Array`, which no module declares.  The name alone is not enough: a
--      module called widget may have nothing to do with a type Widget;
--   3. otherwise none.
--
-- An impl with no owner stays where it is declared: one over a type variable, one
-- with no type arguments, one over a builtin with no module named for it (`Bool`,
-- `Ref`, `Unit`).
rebucketLibraryImpls : List ModuleDoc -> List ModuleDoc
rebucketLibraryImpls mds =
  let owners = flatMap typeOwnersOf mds
  let mentions = map moduleMentionIndex mds
  let moved = flatMap (movedFrom owners mentions) mds
  map (rebucketOne owners mentions moved) mds

-- Clause 1's evidence: every (typeName, declaringModule) pair in the library,
-- from the raw declarations — private `data`/`newtype` included.
typeOwnersOf : ModuleDoc -> List (String, String)
typeOwnersOf (ModuleDoc _ n _ _ tyNames) = map (t => (t, n)) tyNames

-- Clause 2's evidence, per module: the module's name paired with the text its
-- own entries render, which is where a mention of the type has to show up.
moduleMentionIndex : ModuleDoc -> (String, List String)
moduleMentionIndex (ModuleDoc _ n _ es _) = (n, map entrySigOf es)

entrySigOf : DocEntry -> String
entrySigOf (DocEntry _ sig _ _ _ _) = sig

ownerOfType : List (String, String) ->
  List (String, List String) ->
  String ->
  Option String
ownerOfType owners mentions tyName = match lookup tyName owners
  Some m => Some m
  None =>
    let lowered = toLowerAscii tyName
    do
      sigs <- lookup lowered mentions
      if any (mentionsToken tyName) sigs then Some lowered else None

-- Does `hay` contain `needle` as a whole identifier token?  Word-bounded on
-- both sides, so a module named `array` does not "mention" `Array` merely by
-- rendering `ArrayBuilder`.
-- The boundary class is the wide Medaka identifier class (alnum + `_` + `'`,
-- matching `support.char.isAlnum`) — NOT the engine's built-in `\b`, which is
-- ASCII `[A-Za-z0-9_]` only and would narrow this to miss a needle abutting an
-- apostrophe (e.g. `x'`). Built by hand as a CONSUMING class around the
-- escaped needle rather than lookaround, per the design's own rewrite for
-- what a lookbehind/lookahead would otherwise do.
mentionsToken : String -> String -> Bool
mentionsToken needle hay =
  isMatch
    (compileOrPanic
      ("(?:^|[^A-Za-z0-9_'])" ++ escape needle ++ "(?:$|[^A-Za-z0-9_'])"))
    hay

-- `Some target` iff this entry is an impl that belongs on ANOTHER module's page.
entryTarget : List (String, String) ->
  List (String, List String) ->
  String ->
  DocEntry ->
  Option String
entryTarget owners mentions here (DocEntry _ _ _ _ (KImplOn (Some hd)) _) = do
  m <- ownerOfType owners mentions hd
  if m == here then None else Some m
entryTarget _ _ _ _ = None

movedFrom : List (String, String) ->
  List (String, List String) ->
  ModuleDoc ->
  List (String, DocEntry)
movedFrom owners mentions (ModuleDoc _ here _ es _) =
  flatMap (movedEntry owners mentions here) es

movedEntry : List (String, String) ->
  List (String, List String) ->
  String ->
  DocEntry ->
  List (String, DocEntry)
movedEntry owners mentions here e = match entryTarget owners mentions here e
  Some m => [(m, e)]
  None => []

-- Keep everything that did not move out, then append everything that moved in
-- (source order preserved within each group; incoming impls land after the
-- module's own entries, which is where a reader expects "instances" to sit).
rebucketOne : List (String, String) ->
  List (String, List String) ->
  List (String, DocEntry) ->
  ModuleDoc ->
  ModuleDoc
rebucketOne owners mentions moved (ModuleDoc kind here header es tyNames) =
  let kept = filter (e => isNoneDoc (entryTarget owners mentions here e)) es
  let incoming = flatMap (takeForModule here) moved
  ModuleDoc kind here header (kept ++ incoming) tyNames

takeForModule : String -> (String, DocEntry) -> List DocEntry
takeForModule here (m, e) = if m == here then [e] else []

isNoneDoc : Option String -> Bool
isNoneDoc None = True
isNoneDoc _ = False

-- GitHub's auto-anchor slug for a `## \`name\`` header: lowercase, run of
-- non `[a-z0-9_-]` chars collapses to one `-`, leading/trailing `-` trimmed.
-- Exact enough for the plain identifiers most entries render as; an impl
-- entry's compound name (`Debug (Array a)`) still gets a stable (if not
-- necessarily GitHub-exact) anchor — same-page linking never depended on
-- exactness, only on the entry's OWN header and the index's link agreeing,
-- which `slugifyAnchor` guarantees by construction (both read from the same
-- function).
-- A maximal run of non-slug chars becomes one `-`; a pre-existing `-` is a
-- slug char, so it is never absorbed into an adjacent converted run on
-- either side (`a- b` -> `a--b`, `.-a` -> `--a`). The pre-migration walk
-- treated a `-` that FOLLOWED a run differently (`.-a` -> `-a`, one dash);
-- no doc-entry name exercises that distinction, so this is a deliberate,
-- symmetric replacement rather than a byte-for-byte port.
nonSlugRunRe : Regex
nonSlugRunRe = compileOrPanic "[^a-z0-9_-]+"

slugifyAnchor : String -> String
slugifyAnchor name =
  stringTrimDashes (replaceAll nonSlugRunRe "-" (toLowerAscii name))

-- One resolved anchor per heading a page renders: (heading text, source line,
-- entry tag, anchor).  The tag tells a section / impl / ordinary entry apart,
-- so a type and a function that share a name keep distinct rows.
type AnchorTable = List (String, Int, String, String)

entryTag : DocEntry -> String
entryTag e
  | isSection e = "s"
  | isImpl e = "i"
  | otherwise = "p"

-- GitHub gives the n-th heading whose slug repeats the suffix `-(n-1)`, so a
-- link to the later heading must carry that suffix too.  Headings are taken in
-- the order `renderMarkdown` emits them: the page title, the main entries, the
-- closing "Instances" heading, then the documented impls under it.
pageAnchors : String -> List DocEntry -> AnchorTable
pageAnchors moduleName entries =
  let listed = filter isListedImpl entries
  let orphans = filter (e => not (hasTypeEntry entries e)) listed
  let documented = filter (e => entryDoc e /= "") listed
  let main = mainRun entries
  let hasInstances = not (isNilDoc orphans) || not (isNilDoc documented)
  let instHead = if hasInstances then [("Instances", 0 - 1, "h")] else []
  let rows =
    [(moduleName, 0 - 1, "h")]
      ++ map entryRow main
      ++ instHead
      ++ map entryRow documented
  assignAnchors [] rows

isNilDoc : List a -> Bool
isNilDoc [] = True
isNilDoc _ = False

entryRow : DocEntry -> (String, Int, String)
entryRow e = match e
  DocEntry name _ _ _ _ line => (name, line, entryTag e)

assignAnchors : List String -> List (String, Int, String) -> AnchorTable
assignAnchors _ [] = []
assignAnchors used ((name, line, tag) :: rest) =
  let a = freshAnchor used (slugifyAnchor name) 0
  (name, line, tag, a) :: assignAnchors (a :: used) rest

freshAnchor : List String -> String -> Int -> String
freshAnchor used base start = go start
  where
    go n =
      let cand = if n == 0 then base else "\{base}-\{n}"
      if any (== cand) used then go (n + 1) else cand

anchorOf : AnchorTable -> DocEntry -> String
anchorOf tbl e = match e
  DocEntry name _ _ _ _ line => lookupAnchor tbl name line (entryTag e)

lookupAnchor : AnchorTable -> String -> Int -> String -> String
lookupAnchor xs0 name line tag = go xs0
  where
    go [] = slugifyAnchor name
    go ((n, l, t, a) :: rest) =
      if n == name && l == line && t == tag then a else go rest

stringTrimDashes : String -> String
stringTrimDashes s = stringTrimDashEnd (stringTrimDashStart s)

stringTrimDashStart : String -> String
stringTrimDashStart s =
  if startsWith "-" s then stringTrimDashStart (stringSlice 1 (dlen s) s) else s

stringTrimDashEnd : String -> String
stringTrimDashEnd s =
  if dlen s >= 1 && stringSlice (dlen s - 1) (dlen s) s == "-" then
    stringTrimDashEnd (stringSlice 0 (dlen s - 1) s)
  else
    s

-- The library inventory: a JSON array holding one object for every documented
-- name, an interface's methods included, so a search over it finds every
-- callable.  Each entry is on a line of its own, so a change to one name is a
-- change to one line of the committed file.
renderInventory : List ModuleDoc -> String
renderInventory mds =
  "[\n\{joinWith ",\n" (map render (flatMap inventoryEntriesFor mds))}\n]\n"

inventoryEntriesFor : ModuleDoc -> List Json
inventoryEntriesFor (ModuleDoc kind moduleName _ entries _) =
  let tbl = pageAnchors moduleName entries
  let exported =
    S.fromList
      (flatMap
        exportedNames
        (filter (e => not (isSection e) && not (isImpl e)) entries))
  let held = heldAliases kind moduleName exported
  let headed = headedNames entries
  flatMap
    (e =>
      if isSection e then
        []
      else
        map
          (inventoryJson moduleName (inventoryAnchor tbl entries e) held)
          (inventoryRows headed e))
    entries

-- One name of the inventory.  `call` is the call shape the page prints under a
-- function's type, which names the parameters `doc` refers to.  `within` is a
-- method's interface.
data InventoryRow = InventoryRow {
  name : String,
  kind : InventoryKind,
  signature : String,
  call : String,
  summary : String,
  doc : String,
  within : Option String,
}

data InventoryKind =
  | InvValue
  | InvType
  | InvInterface
  | InvMethod
  | InvInstance
  deriving (Eq)

inventoryKindName : InventoryKind -> String
inventoryKindName InvValue = "value"
inventoryKindName InvType = "type"
inventoryKindName InvInterface = "interface"
inventoryKindName InvMethod = "method"
inventoryKindName InvInstance = "instance"

-- An entry's own row, then one for each method of an interface that [headed],
-- the names with a heading on the page, lacks.
inventoryRows : S.Set String -> DocEntry -> List InventoryRow
inventoryRows headed (e@(DocEntry name sig head doc _ _)) =
  let prose = renderDocProse doc
  let own = InventoryRow {
    name = name,
    kind = inventoryKind e,
    signature = sig,
    call = head,
    summary = firstSentence prose,
    doc = prose,
    within = None,
  }
  own :: map (methodInventoryRow name prose) (unheadedMethods headed sig)

inventoryKind : DocEntry -> InventoryKind
inventoryKind (DocEntry _ _ _ _ KTypeDecl _) = InvType
inventoryKind (DocEntry _ _ _ _ (KImplOn _) _) = InvInstance
inventoryKind (DocEntry name sig _ _ _ _)
  | startsWith "interface " sig = InvInterface
  | startsWith "type " sig || startsCapital name = InvType
  | otherwise = InvValue

-- A capitalized plain entry is a type or an interface re-exported by name.
startsCapital : String -> Bool
startsCapital name = isMatch capitalRe name

capitalRe : Regex
capitalRe = compileOrPanic "^[A-Z]"

-- A method has no comment of its own, so what the inventory says of it is the
-- first sentence of its interface's that names it.
methodInventoryRow : String -> String -> (String, String) -> InventoryRow
methodInventoryRow iface prose (name, ty) =
  let naming =
    find
      (s => Str.contains "`\{name}`" s || Str.contains "`\{name} " s)
      (proseSentences prose)
  InventoryRow {
    name = name,
    kind = InvMethod,
    signature = "\{name} : \{ty}",
    call = "",
    summary = optionOrElse (_ => firstSentence prose) naming,
    doc = "",
    within = Some iface,
  }

-- The sentences of a rendered doc, its examples left out.
proseSentences : String -> List String
proseSentences prose =
  split "\n\n" prose |> filter (not << startsWith "```") |> flatMap sentencesOf

sentencesOf : String -> List String
sentencesOf "" = []
sentencesOf text =
  let cut = firstSentenceCut text
  firstSentence text
    :: sentencesOf (trimAscii (stringSlice cut (dlen text) text))

-- An empty `call`, `summary` or `doc` is left out, and so are absent facts.
inventoryJson : String ->
  String ->
  List (String, String) ->
  InventoryRow ->
  Json
inventoryJson moduleName anchor held row =
  let text key value = if value == "" then [] else [(key, JString value)]
  let parent = match row.within
    None => []
    Some iface => [("parent", JString iface)]
  let aliases = match foreignNames held row
    [] => []
    names => [("aliases", jArray (map JString names))]
  jObject
    ([
        ("module", JString moduleName),
        ("name", JString row.name),
        ("kind", JString (inventoryKindName row.kind)),
        ("signature", JString row.signature),
      ]
      ++ text "call" row.call
      ++ parent
      ++ text "summary" row.summary
      ++ text "doc" row.doc
      ++ aliases
      ++ [("page", JString "\{moduleName}.md"), ("anchor", JString anchor)])

-- Where the page shows an entry.  An instance with no prose has no heading: it
-- is named under its type's, or in the closing "Instances" list.
inventoryAnchor : AnchorTable -> List DocEntry -> DocEntry -> String
inventoryAnchor tbl entries e
  | isListedImpl e && entryDoc e == "" =
    let owner = find (isTypeNamed (instanceKey e)) entries
    optionOrElse (_ => slugifyAnchor "Instances") (map (anchorOf tbl) owner)
  | otherwise = anchorOf tbl e

-- The names an entry puts in scope: its own, a type's constructors, an
-- interface's methods.
exportedNames : DocEntry -> List String
exportedNames (DocEntry name sig _ _ _ _) =
  name :: constructorNames sig ++ map fst (typedMethods sig)

-- The constructors a type's rendered declaration shows.
constructorNames : String -> List String
constructorNames sig =
  if startsWith "data " sig || startsWith "newtype " sig then
    map (m => stringSlice (m.start + 4) m.end sig) (findAll constructorRe sig)
      ++ map
        (m => optionOr "" (last (split " " (stringSlice m.start m.end sig))))
        (findAll newtypeCtorRe sig)
  else
    []

-- A constructor on a line of its own, `  = Some a` or `  | None`.
constructorRe : Regex
constructorRe = compileOrPanic "(?m)^  [=|] [A-Z][A-Za-z0-9_']*"

newtypeCtorRe : Regex
newtypeCtorRe = compileOrPanic "^newtype [^=]*= [A-Z][A-Za-z0-9_']*"

-- The foreign names that stand for a module's exports, from the tables
-- `resolve` answers unbound names with, and by the same rule: a row holds only
-- where the module does not export the foreign name itself.  `exportAliases` names the
-- stdlib's modules, so a project's is asked for by no name.
heldAliases : PageKind -> String -> S.Set String -> List (String, String)
heldAliases kind moduleName exported =
  let prelude = kind == PreludePage || kind == PrimitivePage
  let id = if kind == ProjectPage then "" else moduleName
  (if prelude then preludeAliases else []) ++ exportAliases id
    |> filter ((written, answer) =>
      S.has answer exported && not (S.has written exported))

-- What other languages call a row.  A type answers for its constructors.
foreignNames : List (String, String) -> InventoryRow -> List String
foreignNames held row =
  let own = match row.kind
    InvInstance => []
    InvType => row.name :: constructorNames row.signature
    _ => [row.name]
  unique (map fst (filter ((_, answer) => elem answer own) held))

-- Index page: the standard library's modules by purpose.  Its names are on a page
-- of their own, so that a reader, or a fetch that stops at a size limit, gets all
-- of the index.  A library with no groups has its names on the index itself.
renderIndex : List ModuleDoc -> String
renderIndex mds = match indexGroups mds
  [] => stringConcat ("# Library Index\n\n" :: map (renderIndexModule 2) mds)
  groups =>
    stringConcat
      (["# Library Index\n\n", indexLead, "## Modules by purpose\n\n"]
        ++ map renderIndexGroup groups)

-- The page of names.  A hyphen is in no module's name, so it takes no module's
-- page.
namesPage : String
namesPage = "all-names"

-- One heading per module (linked to its page) with the module's one-line summary
-- and a link to every function and type on the page, each followed by its type
-- or its declaration.  An interface's methods follow it, one row each.
-- Instances are not listed: a reader looks a type up, not `Eq Int`.
renderNames : List ModuleDoc -> String
renderNames mds =
  stringConcat
    (["# Names by Module\n\n", namesLead] ++ map (renderIndexModule 2) mds)

namesLead : String
namesLead =
  "Each name in the library, with its type or its declaration, under the module that has it. The [library index](index.md) lists the modules by purpose.\n\n"

indexLead : String
indexLead =
  "Each module has a page, which also shows how to import it. To find a function by the job it does, start from the guide's [table of common tasks](../guide/06-working-with-data.md#how-do-i). [Names by module](all-names.md) lists every name with its type.\n\n<a id=\"names-by-module\"></a>\n\n"

-- The groups of `moduleGroups` with the modules of [mds] that are in each.  A
-- module of the standard library that is in none is in a group of its own.
indexGroups : List ModuleDoc -> List (String, String, List ModuleDoc)
indexGroups mds =
  let library = filter isLibraryModule mds
  let byName = M.fromList (map (md => (mdName md, md)) library)
  let grouped =
    map
      (g => (g.title, g.note, filterMap ((m, _) => M.get m byName) g.modules))
      moduleGroups
  let others = filter (md => isNone (membersShown (mdName md))) library
  filter
    ((_, _, members) => not (isEmpty members))
    (grouped ++ [(ungroupedTitle, "", others)])

isLibraryModule : ModuleDoc -> Bool
isLibraryModule (ModuleDoc kind _ _ _ _) = kind /= ProjectPage

-- The rows are marked `*`: a line of this page that starts with `- [` is a name's,
-- and the checks of the published index count those.
renderIndexGroup : (String, String, List ModuleDoc) -> String
renderIndexGroup (title, note, members) =
  let noteBlock = if note == "" then "" else note ++ "\n\n"
  let row (ModuleDoc _ name header _ _) =
    "* [`\{name}`](\{name}.md): \{firstSentence (renderDocProse header)}"
  "### \{title}\n\n\{noteBlock}\{joinWith "\n" (map row members)}\n\n"

renderIndexModule : Int -> ModuleDoc -> String
renderIndexModule level (ModuleDoc _ name header entries _) =
  let head = "\{Str.repeat level "#"} [`\{name}`](\{name}.md)\n\n"
  let summary = firstSentence (renderDocProse header)
  let summaryBlock = if summary == "" then "" else summary ++ "\n\n"
  let listed = filter (e => not (isImpl e) && not (isSection e)) entries
  let tbl = pageAnchors name entries
  let links =
    joinWith "\n" (map (renderIndexLink name tbl (headedNames entries)) listed)
  "\{head}\{summaryBlock}\{links}\n\n"

renderIndexLink : String -> AnchorTable -> S.Set String -> DocEntry -> String
renderIndexLink moduleName tbl headed e = match e
  DocEntry name sig _ _ _ _ =>
    let target = "\{moduleName}.md#\{anchorOf tbl e}"
    joinWith
      "\n"
      ("- [`\{name}`](\{target})\{indexSignature name sig}"
        :: indexMethodRows headed target sig)

-- The rows of an interface's methods, each typed as a function of that name
-- is and linked to the interface.  A method is on no page heading of its own
-- unless the page re-exports it by name, so without a row a search of the index
-- for `andThen` or `fold` finds nothing, or finds another module's function of
-- the same name.
indexMethodRows : S.Set String -> String -> String -> List String
indexMethodRows headed target sig =
  map (methodRow target) (unheadedMethods headed sig)

-- The names a page gives a heading: every entry's but a section's or an
-- instance's.
headedNames : List DocEntry -> S.Set String
headedNames entries =
  entries
    |> filter (e => not (isImpl e) && not (isSection e))
    |> map ((DocEntry name _ _ _ _ _) => name)
    |> S.fromList

unheadedMethods : S.Set String -> String -> List (String, String)
unheadedMethods headed sig =
  filter ((name, _) => not (S.has name headed)) (typedMethods sig)

-- The methods an interface's rendered declaration lists, each with its type as
-- a function of that name has it.  Empty for any other declaration.
typedMethods : String -> List (String, String)
typedMethods sig = match splitNl sig
  first :: methods if startsWith "interface " first =>
    let goal = interfaceGoal (stringSlice 10 (dlen first) first)
    map
      ((name, ty) => (name, constrainedBy goal ty))
      (filterMap methodOf methods)
  _ => []

methodRow : String -> (String, String) -> String
methodRow target (name, ty) = "  - [`\{name}`](\{target}): `\{ty}`"

-- `  name : ty` as its two parts, without the note of a default.
methodOf : String -> Option (String, String)
methodOf line = do
  at <- stringIndexOf " : " line
  let ty = stringSlice (at + 3) (dlen line) line
  if startsWith "  " line then
    Some (stringSlice 2 at line, optionOr ty (stripSuffix defaultNote ty))
  else
    None

-- A method's type under its interface's goal, joined with the constraints the
-- method declares itself: `(Foldable t, Monoid m) => ...`.
constrainedBy : String -> String -> String
constrainedBy goal ty = match stringIndexOf " => " ty
  None => "\{goal} => \{ty}"
  Some at =>
    let own = stringSlice 0 at ty
    let bare =
      if startsWith "(" own then stringSlice 1 (dlen own - 1) own else own
    "(\{goal}, \{bare}) => \{stringSlice (at + 4) (dlen ty) ty}"

-- An interface's head as a constraint: a parameter written with its kind,
-- `(f : Effect -> Type -> Type)`, is its name alone.
interfaceGoal : String -> String
interfaceGoal head = joinWith " " (goalWords 0 (split " " head))

-- [depth] counts the parentheses open before the word.
goalWords : Int -> List String -> List String
goalWords _ [] = []
goalWords depth (word :: rest) =
  let after = depth + countWhere (== '(') word - countWhere (== ')') word
  if depth > 0 then
    goalWords after rest
  else if startsWith "(" word then
    stringSlice 1 (dlen word) word :: goalWords after rest
  else
    word :: goalWords after rest

-- What the index says of an entry after its link: a value's type, or a type's
-- declaration on one line.  A search of the index for a
-- name is then answered with what the name is, with no page to open.
indexSignature : String -> String -> String
indexSignature name sig = match splitNl sig
  [] => ""
  first :: _ =>
    let own = "\{name} : "
    if first == "" then
      ""
    else if startsWith own first then
      ": `\{stringSlice (dlen own) (dlen first) first}`"
    else
      ": `\{first}\{indexConstructors sig}`"

-- The constructors of a type's declaration, with their fields, on one line.
indexConstructors : String -> String
indexConstructors sig =
  splitNl sig
    |> filter (line => startsWith "  = " line || startsWith "  | " line)
    |> map (Str.drop 1)
    |> stringConcat

-- The first sentence of a prose block: up to and including the first `.`
-- that ends a word, or the first line when there is none.  Newlines inside
-- the sentence become spaces, since the source wraps at a fixed width.
periodRe : Regex
periodRe = compileOrPanic "\\."

newlineRe : Regex
newlineRe = compileOrPanic "\\n"

firstSentence : String -> String
firstSentence prose =
  let cut = firstSentenceCut prose
  joinWith " " (splitNl (trimAscii (stringSlice 0 cut prose)))

-- The end of the first `.` that is itself followed by end-of-string or a
-- sentence gap (a space or a newline), matched then tail-tested rather than
-- via lookahead; falling back to the first newline, or the whole string.
firstSentenceCut : String -> Int
firstSentenceCut prose = match sentenceEndAt prose (findAll periodRe prose)
  Some cut => cut
  None => match findMatch newlineRe prose
    Some m => m.start
    None => dlen prose

sentenceEndAt : String -> List Match -> Option Int
sentenceEndAt prose matches = findMap (sentenceEnd prose) matches

sentenceEnd : String -> Match -> Option Int
sentenceEnd prose m
  | m.end >= dlen prose
    || stringSlice m.end (m.end + 1) prose == " "
    || stringSlice m.end (m.end + 1) prose == "\n" = Some m.end
  | otherwise = None

-- Inferred schemes via the SAME multi-module loader path `check`/`run`/LSP
-- project-hover use (`projectEntrySchemes`, driver.diagnostics) — loads the
-- import graph rooted at `filename`, typechecks it, and returns the entry
-- module's own top-level schemes with siblings resolved.  A check of the file
-- alone would leave a name imported from a sibling unbound, and an inferred (no
-- `DTypeSig`) entry whose signature depends on it wrong or missing (#213).  A fresh `Ref []` cache/parseCache per call is
-- correct here — `doc` is a single CLI invocation, no cross-call reuse.
-- `projectEntrySchemes` returns `None` only on a LOAD error (missing/cyclic
-- import, or a fault in the package graph, which a file with no import hits
-- too), never on a type error. Unlike lsp.mdk's completion consumer, this call
-- site only ever looks up schemes BY NAME for names the caller already knows it
-- declared (extractEntries/renderSig, never a full-environment enumeration).
-- #2422: falling back to `[]` here makes a module with a broken
-- import graph and an un-annotated export render a silent, signature-less
-- page at exit 0 — indistinguishable from a module that simply has no
-- annotatable exports. `[]` is still the right EXTRACTION-level value (there
-- is nothing to look up), but the failure must stop being invisible, so this
-- now also reports the load error and exits non-zero, mirroring every other
-- load-error arm in this file's own callers (`runDocTargets`/
-- `runDocLibraryTargets`, medaka_cli.mdk) rather than swallowing it here.
docSchemesFor : String ->
  String ->
  String ->
  List String ->
  List Decl ->
  <IO> List (String, Scheme)
docSchemesFor runtimeSrc coreSrc filename roots _rawUser =
  match (projectEntrySchemes
    (freshLoad (_ => None) filename roots runtimeSrc coreSrc))
    None =>
      ePutStrLn (loadFailureText filename roots)
      stageExit 1
      []
    Some schemes => pubSchemes schemes

-- What the failed load of [filename] reports, as `medaka check` prints it; the
-- generic line stands only when the second load does not fail.  The stdlib is
-- the last search root and [filename] was read by the load that just failed.
loadFailureText : String -> List String -> <IO> String
loadFailureText filename roots =
  match loadProgramFilesLocatedE (_ => None) filename roots
    Err le =>
      loadErrorText
        (option (_ _ => []) judgeText (last roots))
        (last roots)
        (resultOr "" (readSource filename))
        filename
        le
    Ok _ =>
      "medaka doc: '\{filename}' has an unresolved import graph (missing or cyclic import) — signatures unavailable"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "collectComments" false) (mem "commentLine" false) (mem "commentText" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositions" false) (mem "parseResult" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false) (mem "DeclPos" false) (mem "positionsDecls" false) (mem "declPosLine" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "KindAnn" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "Ty" true) (mem "EffAtomTy" true) (mem "qualifierSource" false) (mem "effAtomSurface" false) (mem "binderDomainSurface" false) (mem "ctorBindersSource" false) (mem "tyParamSources" false) (mem "Constraint" true) (mem "DataVis" true) (mem "Variant" true) (mem "ConPayload" true) (mem "Field" true) (mem "IfaceMethod" true) (mem "ifaceMethodName" false) (mem "Require" true) (mem "LetBind" true) (mem "Pat" true) (mem "UsePath" true) (mem "UseMember" true) (mem "useMemberLocal" false) (mem "DeriveRef" false) (mem "deriveRefName" false) (mem "authTermsSurface" false))))
(DUse false (UseGroup ("support" "foreign_names") ((mem "exportAliases" false) (mem "preludeAliases" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" true) (mem "ppScheme" false))))
(DUse false (UseGroup ("types" "publish") ((mem "pubSchemes" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "internalExterns" false))))
(DUse false (UseGroup ("support" "util") ((mem "zipL" false) (mem "joinWith" false) (mem "preludeModuleId" false) (mem "reverseL" false) (mem "escStr" false) (mem "splitNl" false) (mem "lookupAssoc" false) (mem "startsWith" false) (mem "dedupBy" false))))
(DUse false (UseGroup ("support" "path") ((mem "baseOf" false) (mem "chopExt" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("driver" "judge_text") ((mem "judgeText" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "projectEntrySchemes" false) (mem "freshLoad" false) (mem "loadErrorText" false))))
(DUse false (UseGroup ("driver" "module_mint") ((mem "canonicalPathId" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesLocatedE" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readSource" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "stdlibHolds" false))))
(DUse false (UseGroup ("tools" "doc_groups") ((mem "ModuleGroup" true) (mem "importNotes" false) (mem "isSupport" false) (mem "membersShown" false) (mem "moduleGroups" false) (mem "ungroupedTitle" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "dataDerivers" false) (mem "newtypeDerivers" false) (mem "typeKindedParams" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "render" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "last" false) (mem "lookup" false) (mem "partition" false) (mem "take" false) (mem "unique" false) (mem "zip" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("string") ((mem "countWhere" false) (mem "split" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "toLowerAscii" false) (mem "trimAscii" false) (mem "trimRight" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "Match" false) (mem "compileOrPanic" false) (mem "isMatch" false) (mem "replaceAll" false) (mem "escape" false) (mem "find" false "findMatch") (mem "findAll" false))))
(DTypeSig true "docHelpText" (TyCon "String"))
(DFunDef false "docHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka doc — Generate Markdown documentation for a file or module library\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka doc <file.mdk>\n")) (ELit (LString "  medaka doc --out DIR <file.mdk> [<file.mdk> ...]\n")) (ELit (LString "  medaka doc --check [--except FILE] <file.mdk> [<file.mdk> ...]\n")) (ELit (LString "\n")) (ELit (LString "Single-file mode prints Markdown for every PUBLIC declaration (with\n")) (ELit (LString "inferred type schemes) in <file.mdk> to stdout.\n")) (ELit (LString "\n")) (ELit (LString "Library mode (--out DIR) writes one Markdown page per module, an\n")) (ELit (LString "index.md linking them (the standard library's names are on all-names.md),\n")) (ELit (LString "and an inventory.json (every name with its kind, signature,\n")) (ELit (LString "documentation and page) into DIR.\n")) (ELit (LString "\n")) (ELit (LString "Check mode (--check) writes nothing. It reads the page of each module of\n")) (ELit (LString "the standard library given and reports, with exit 1, every name its prose\n")) (ELit (LString "has in backticks that the page does not show: neither a name of the page\n")) (ELit (LString "or the prelude, nor one written with its module's path, as in `list.sort`.\n")) (ELit (LString "\n")) (ELit (LString "  --out DIR      output directory; enables library mode\n")) (ELit (LString "  --check        check the names in the prose of each page\n")) (ELit (LString "  --except FILE  with --check, spans that are no names: a line for each, with\n")) (ELit (LString "                 the module, a tab and the span\n")))))
(DTypeSig true "docArgSpec" (TyCon "ArgSpec"))
(DFunDef false "docArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "doc"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--out")))) (ELit (LString "DIR"))) (ELit (LString "output directory; enables library mode"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--check")))) (ELit (LString "check the names in the prose of each page"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--except")))) (ELit (LString "FILE"))) (ELit (LString "with --check, spans that are no names")))))))
(DData Abstract "DocEntry" () ((variant "DocEntry" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "DocKind") (TyCon "Int")))) ())
(DData Public "DocKind" () ((variant "KPlain" (ConPos)) (variant "KTypeDecl" (ConPos)) (variant "KImplOn" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "KSection" (ConPos))) ())
(DTypeAlias false "CommentRow" () (TyTuple (TyCon "Int") (TyCon "String") (TyCon "Int")))
(DTypeSig false "dlen" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "dlen" ((PVar "s")) (EApp (EVar "stringLength") (EVar "s")))
(DTypeSig false "ppTyP" (TyFun (TyCon "Int") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "ppTyP" (PWild (PRec "TyCon" ((rf "tyConName" (PVar "s"))) false)) (EVar "s"))
(DFunDef false "ppTyP" (PWild (PCon "TyVar" (PVar "s"))) (EVar "s"))
(DFunDef false "ppTyP" (PWild (PCon "TyTuple" (PVar "ts"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EApp (EVar "ppTyP") (ELit (LInt 0)))) (EVar "ts")))) (ELit (LString ")"))))
(DFunDef false "ppTyP" ((PVar "p") (PCon "TyApp" (PVar "f") (PVar "x"))) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyP") (ELit (LInt 1))) (EVar "f")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyP") (ELit (LInt 2))) (EVar "x")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 2))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyP" ((PVar "p") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyP") (ELit (LInt 1))) (EVar "a")))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyP") (ELit (LInt 0))) (EVar "b")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 1))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyP" ((PVar "p") (PCon "TyEffect" (PVar "effs") (PVar "tail") (PVar "t"))) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideDoc") (EVar "effs")) (EVar "tail")))) (ELit (LString "> "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyP") (ELit (LInt 0))) (EVar "t")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 1))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyP" (PWild (PCon "TyRow" (PList) (PCons (PVar "a") (PCons (PVar "b") (PVar "rest"))) PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "rest")))))) (ELit (LString ")"))))
(DFunDef false "ppTyP" (PWild (PCon "TyRow" (PVar "effs") (PVar "tail") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideDoc") (EVar "effs")) (EVar "tail")))) (ELit (LString ">"))))
(DFunDef false "ppTyP" (PWild (PCon "TyAuth" (PVar "ps") PWild)) (EApp (EApp (EVar "authTermsSurface") (EVar "escStr")) (EVar "ps")))
(DFunDef false "ppTyP" (PWild (PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyP") (ELit (LInt 0))) (EVar "t")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "binderDomainSurface") (EVar "d")))) (ELit (LString ")"))))
(DFunDef false "ppTyP" ((PVar "p") (PCon "TyQual" (PVar "t") (PVar "ns") PWild)) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyP") (ELit (LInt 2))) (EVar "t")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "qualifierSource") (EVar "escStr")) (EVar "ns")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 2))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyP" (PWild (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoLet false false (PVar "csStr") (EMatch (EVar "cs") (arm (PList (PVar "c")) () (EApp (EVar "ppConstrDoc") (EVar "c"))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "ppConstrDoc")) (EVar "cs")))) (ELit (LString ")")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "csStr"))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyP") (ELit (LInt 0))) (EVar "t")))) (ELit (LString ""))))))
(DTypeSig false "ppEffInsideDoc" (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "ppEffInsideDoc" ((PVar "effs") (PVar "tails")) (EBlock (DoLet false false (PVar "labs") (EApp (EApp (EVar "map") (EVar "ppEffAtomDoc")) (EVar "effs"))) (DoExpr (EMatch (EVar "tails") (arm (PList) () (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "labs"))) (arm PWild () (EBlock (DoLet false false (PVar "tls") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails"))) (DoExpr (EMatch (EVar "effs") (arm (PList) () (EVar "tls")) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "labs")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "tls"))) (ELit (LString ""))))))))))))
(DTypeSig false "ppEffAtomDoc" (TyFun (TyCon "EffAtomTy") (TyCon "String")))
(DFunDef false "ppEffAtomDoc" ((PVar "a")) (EApp (EApp (EVar "effAtomSurface") (EVar "escStr")) (EVar "a")))
(DTypeSig false "ppConstrDoc" (TyFun (TyCon "Constraint") (TyCon "String")))
(DFunDef false "ppConstrDoc" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "args"))) false)) (EMatch (EVar "args") (arm (PList) () (EVar "iface")) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EApp (EVar "ppTyP") (ELit (LInt 2)))) (EVar "args"))))) (ELit (LString ""))))))
(DTypeSig false "ppTyDoc" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "ppTyDoc" ((PVar "t")) (EApp (EApp (EVar "ppTyP") (ELit (LInt 0))) (EVar "t")))
(DTypeSig false "dashSpaceRe" (TyCon "Regex"))
(DFunDef false "dashSpaceRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^-- "))))
(DTypeSig false "commentBody" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "commentBody" ((PVar "t")) (EIf (EBinOp "==" (EVar "t") (ELit (LString "--"))) (ELit (LString "")) (EIf (EApp (EApp (EVar "isMatch") (EVar "dashSpaceRe")) (EVar "t")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (EApp (EVar "dlen") (EVar "t"))) (EVar "t")) (EIf (EBinOp ">" (EApp (EVar "dlen") (EVar "t")) (ELit (LInt 2))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "dlen") (EVar "t"))) (EVar "t")) (ELit (LString ""))))))
(DTypeSig false "isDoctestInputText" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDoctestInputText" ((PVar "t")) (EApp (EApp (EVar "startsWith") (ELit (LString "-- > "))) (EVar "t")))
(DTypeSig false "docLineBody" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "docLineBody" ((PVar "t")) (EBlock (DoLet false false (PVar "body") (EApp (EVar "commentBody") (EVar "t"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isDoctestInputText") (EVar "t")) (EApp (EVar "not") (EApp (EVar "isExampleStart") (EVar "body")))) (EVar "body") (EBinOp "++" (ELit (LString "\\")) (EVar "body"))))))
(DTypeSig false "unescapeGtPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unescapeGtPrefix" ((PVar "line")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "\\> "))) (EVar "line")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "dlen") (EVar "line"))) (EVar "line")) (EVar "line")))
(DTypeSig false "expandComment" (TyFun (TyCon "Comment") (TyApp (TyCon "List") (TyCon "CommentRow"))))
(DFunDef false "expandComment" ((PVar "c")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "commentText") (EVar "c"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "{-"))) (EVar "t")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "dlen") (EVar "t"))) (DoLet false false (PVar "inner") (EIf (EBinOp ">=" (EVar "n") (ELit (LInt 4))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EBinOp "-" (EVar "n") (ELit (LInt 2)))) (EVar "t")) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "expandBlockLines") (EApp (EVar "commentLine") (EVar "c"))) (ELit (LInt 0))) (EVar "None")) (EApp (EVar "splitNl") (EVar "inner"))))) (EListLit (ETuple (EApp (EVar "commentLine") (EVar "c")) (EApp (EVar "docLineBody") (EVar "t")) (ELit (LInt 0))))))))
(DTypeSig false "expandBlockLines" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CommentRow")))))))
(DFunDef false "expandBlockLines" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "expandBlockLines" ((PVar "baseLine") (PVar "i") (PVar "fence") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "trimAscii") (EVar "line"))) (DoLet false false (PTuple (PVar "text") (PVar "next")) (EMatch (EVar "fence") (arm (PCon "None") () (EMatch (EApp (EVar "fenceMarker") (EVar "t")) (arm (PCon "Some" (PVar "marker")) () (ETuple (EVar "t") (EApp (EVar "Some") (ETuple (EVar "marker") (EApp (EVar "leadingSpaces") (EVar "line")))))) (arm (PCon "None") () (ETuple (EVar "t") (EVar "None"))))) (arm (PCon "Some" (PTuple (PVar "marker") (PVar "indent"))) () (EIf (EApp (EApp (EVar "startsWith") (EVar "marker")) (EVar "t")) (ETuple (EVar "t") (EVar "None")) (ETuple (EApp (EVar "trimRight") (EApp (EApp (EVar "Str.drop") (EApp (EApp (EVar "min") (EVar "indent")) (EApp (EVar "leadingSpaces") (EVar "line")))) (EVar "line"))) (EVar "fence")))))) (DoExpr (EBinOp "::" (ETuple (EBinOp "+" (EVar "baseLine") (EVar "i")) (EVar "text") (EVar "baseLine")) (EApp (EApp (EApp (EApp (EVar "expandBlockLines") (EVar "baseLine")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "next")) (EVar "rest"))))))
(DTypeSig false "fenceMarker" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "fenceMarker" ((PVar "t")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "```"))) (EVar "t")) (EApp (EVar "Some") (EApp (EApp (EVar "Str.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "`"))))) (EVar "t"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "~~~"))) (EVar "t")) (EApp (EVar "Some") (EApp (EApp (EVar "Str.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "~"))))) (EVar "t"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "leadingSpaces" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "leadingSpaces" ((PVar "line")) (EApp (EVar "stringLength") (EApp (EApp (EVar "Str.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar " "))))) (EVar "line"))))
(DTypeSig false "buildCommentTbl" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "CommentRow"))))
(DFunDef false "buildCommentTbl" ((PVar "comments")) (EApp (EApp (EVar "flatMap") (EVar "expandComment")) (EVar "comments")))
(DTypeAlias false "CommentIndex" () (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyTuple (TyCon "String") (TyCon "Int"))))
(DTypeSig false "commentIndex" (TyFun (TyApp (TyCon "List") (TyCon "CommentRow")) (TyCon "CommentIndex")))
(DFunDef false "commentIndex" ((PVar "rows")) (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "l") (PVar "t") (PVar "b"))) (ETuple (EVar "l") (ETuple (EVar "t") (EVar "b"))))) (EVar "rows"))))
(DTypeSig false "findDocForLine" (TyFun (TyCon "CommentIndex") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "findDocForLine" ((PVar "tbl") (PVar "startLine")) (EApp (EVar "markedDoc") (EApp (EApp (EApp (EVar "collectDocLines") (EVar "tbl")) (EBinOp "-" (EVar "startLine") (ELit (LInt 1)))) (EListLit))))
(DTypeSig true "docsAbove" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "docsAbove" ((PVar "src") (PVar "lines")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "commentIndex") (EApp (EVar "buildCommentTbl") (EApp (EVar "collectComments") (EVar "src"))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "line")) (EApp (EVar "stripPipePrefix") (EApp (EApp (EVar "findDocForLine") (EVar "rows")) (EVar "line"))))) (EVar "lines")))))
(DTypeSig false "collectDocLines" (TyFun (TyCon "CommentIndex") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CommentRow")) (TyApp (TyCon "List") (TyCon "CommentRow"))))))
(DFunDef false "collectDocLines" ((PVar "tbl") (PVar "line") (PVar "acc")) (EMatch (EApp (EApp (EVar "M.get") (EVar "line")) (EVar "tbl")) (arm (PCon "None") () (EVar "acc")) (arm (PCon "Some" (PTuple (PVar "t") (PVar "b"))) () (EApp (EApp (EApp (EVar "collectDocLines") (EVar "tbl")) (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EBinOp "::" (ETuple (EVar "line") (EVar "t") (EVar "b")) (EVar "acc"))))))
(DTypeSig false "markedDoc" (TyFun (TyApp (TyCon "List") (TyCon "CommentRow")) (TyCon "String")))
(DFunDef false "markedDoc" ((PVar "rows")) (EMatch (EApp (EApp (EVar "dropToMarker") (EVar "True")) (EVar "rows")) (arm (PList) () (ELit (LString ""))) (arm (PCons (PTuple PWild (PVar "t") (PVar "b")) (PVar "rest")) () (EApp (EVar "trimAscii") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EVar "t") (EApp (EApp (EVar "filter") (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EVar "isLintDirective") (EVar "x"))))) (EApp (EApp (EVar "sameBlockTexts") (EVar "b")) (EVar "rest")))))))))
(DTypeSig false "isLintDirective" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLintDirective" ((PVar "t")) (EApp (EApp (EVar "startsWith") (ELit (LString "lint-disable"))) (EApp (EVar "trimAscii") (EVar "t"))))
(DTypeSig false "dropToMarker" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "CommentRow")) (TyApp (TyCon "List") (TyCon "CommentRow")))))
(DFunDef false "dropToMarker" (PWild (PList)) (EListLit))
(DFunDef false "dropToMarker" ((PVar "atStart") (PCons (PTuple (PVar "l") (PVar "t") (PVar "b")) (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EVar "hasPipeMarker") (EVar "t")) (EBinOp "||" (EVar "atStart") (EBinOp "&&" (EBinOp ">" (EVar "b") (ELit (LInt 0))) (EBinOp "==" (EVar "l") (EVar "b"))))) (EBinOp "::" (ETuple (EVar "l") (EVar "t") (EVar "b")) (EVar "rest")) (EIf (EVar "otherwise") (EApp (EApp (EVar "dropToMarker") (EBinOp "&&" (EVar "atStart") (EApp (EVar "markerEligibleAfter") (EVar "t")))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "sameBlockTexts" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CommentRow")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "sameBlockTexts" (PWild (PList)) (EListLit))
(DFunDef false "sameBlockTexts" ((PVar "b") (PCons (PTuple PWild (PVar "t") (PVar "b2")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "b2") (EVar "b")) (EBinOp "::" (EVar "t") (EApp (EApp (EVar "sameBlockTexts") (EVar "b")) (EVar "rest"))) (EListLit)))
(DTypeSig false "sectionsFrom" (TyFun (TyApp (TyCon "List") (TyCon "CommentRow")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "sectionsFrom" ((PVar "rows")) (EApp (EApp (EVar "filterMap") (EVar "sectionHeading")) (EVar "rows")))
(DTypeSig false "sectionHeading" (TyFun (TyCon "CommentRow") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "sectionHeading" ((PTuple (PVar "l") (PVar "t") (PVar "b"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "b") (ELit (LInt 0))) (EApp (EApp (EVar "startsWith") (ELit (LString "# "))) (EVar "t"))) (EApp (EVar "Some") (ETuple (EVar "l") (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "dlen") (EVar "t"))) (EVar "t"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ppDataVariant" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyCon "Variant") (TyCon "String"))))
(DFunDef false "ppDataVariant" ((PList) (PCon "Variant" (PVar "name") (PCon "ConPos" (PList)))) (EVar "name"))
(DFunDef false "ppDataVariant" ((PVar "binders") (PCon "Variant" (PVar "name") (PCon "ConPos" (PVar "tys")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ctorBindersSource") (EVar "binders")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EApp (EVar "ppTyP") (ELit (LInt 2)))) (EVar "tys"))))) (ELit (LString ""))))
(DFunDef false "ppDataVariant" ((PVar "binders") (PCon "Variant" (PVar "name") (PCon "ConNamed" (PVar "fs") PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ctorBindersSource") (EVar "binders")))) (ELit (LString "{ "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "ppFieldDoc")) (EVar "fs"))))) (ELit (LString " }"))))
(DTypeSig false "padBindersDoc" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))))))
(DFunDef false "padBindersDoc" ((PList) PWild) (EListLit))
(DFunDef false "padBindersDoc" ((PCons PWild (PVar "vs")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "::" (EVar "b") (EApp (EApp (EVar "padBindersDoc") (EVar "vs")) (EVar "bs"))))
(DFunDef false "padBindersDoc" ((PCons PWild (PVar "vs")) (PList)) (EBinOp "::" (EListLit) (EApp (EApp (EVar "padBindersDoc") (EVar "vs")) (EListLit))))
(DTypeSig false "ppFieldDoc" (TyFun (TyCon "Field") (TyCon "String")))
(DFunDef false "ppFieldDoc" ((PCon "Field" (PVar "fn") (PVar "ft"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppTyDoc") (EVar "ft")))) (ELit (LString ""))))
(DTypeSig false "ppRequiresDoc" (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyCon "String")))
(DFunDef false "ppRequiresDoc" ((PList)) (ELit (LString "")))
(DFunDef false "ppRequiresDoc" ((PVar "rs")) (EBinOp "++" (ELit (LString " requires ")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "ppRequireOne")) (EVar "rs")))))
(DTypeSig false "ppRequireOne" (TyFun (TyCon "Require") (TyCon "String")))
(DFunDef false "ppRequireOne" ((PRec "Require" ((rf "requireHead" (PVar "iface")) (rf "requireArgs" (PVar "tys"))) false)) (EMatch (EVar "tys") (arm (PList) () (EVar "iface")) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EApp (EVar "ppTyP") (ELit (LInt 2)))) (EVar "tys"))))) (ELit (LString ""))))))
(DTypeSig false "valueSig" (TyFun (TyCon "String") (TyFun (TyCon "SchemeIndex") (TyFun (TyApp (TyCon "Option") (TyCon "Ty")) (TyCon "String")))))
(DFunDef false "valueSig" ((PVar "name") PWild (PCon "Some" (PVar "ty"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppTyDoc") (EVar "ty")))) (ELit (LString ""))))
(DFunDef false "valueSig" ((PVar "name") (PVar "schemes") (PCon "None")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "schemes")) (arm (PCon "Some" (PVar "s")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppScheme") (EVar "s")))) (ELit (LString "")))) (arm (PCon "None") () (EVar "name"))))
(DTypeAlias false "SchemeIndex" () (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Scheme")))
(DTypeSig false "schemeIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "SchemeIndex")))
(DFunDef false "schemeIndex" ((PVar "schemes")) (EApp (EVar "M.fromList") (EVar "schemes")))
(DTypeSig false "ppIfaceMethods" (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ppIfaceMethods" ((PVar "methods")) (EBlock (DoLet false false (PTuple (PVar "typed") (PVar "bodies")) (EApp (EApp (EVar "partition") (ELam ((PVar "m")) (EBinOp "/=" (EApp (EVar "ifaceMethodType") (EVar "m")) (ELit (LString "_"))))) (EVar "methods"))) (DoLet false false (PVar "defaulted") (EApp (EVar "S.fromList") (EApp (EApp (EVar "map") (EVar "ifaceMethodName")) (EApp (EApp (EVar "filter") (EVar "ifaceMethodHasBody")) (EVar "methods"))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "ifaceMethodName") (EVar "m"))) (DoLet false false (PVar "note") (EIf (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "defaulted")) (EVar "defaultNote") (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ifaceMethodType") (EVar "m")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ""))))))) (EApp (EApp (EVar "dedupBy") (EVar "ifaceMethodName")) (EBinOp "++" (EVar "typed") (EVar "bodies")))))))
(DTypeSig false "defaultNote" (TyCon "String"))
(DFunDef false "defaultNote" () (ELit (LString "  -- has a default")))
(DTypeSig false "ifaceMethodType" (TyFun (TyCon "IfaceMethod") (TyCon "String")))
(DFunDef false "ifaceMethodType" ((PCon "IfaceMethod" PWild (PVar "ty") PWild PWild)) (EApp (EVar "ppTyDoc") (EVar "ty")))
(DTypeSig false "ifaceMethodHasBody" (TyFun (TyCon "IfaceMethod") (TyCon "Bool")))
(DFunDef false "ifaceMethodHasBody" ((PCon "IfaceMethod" PWild PWild (PVar "body") PWild)) (EApp (EVar "isSome") (EVar "body")))
(DTypeSig false "renderSig" (TyFun (TyCon "Bool") (TyFun (TyCon "Decl") (TyFun (TyCon "SchemeIndex") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "renderSig" (PWild (PCon "DTypeSig" (PCon "True") (PVar "name") (PVar "ty") PWild) (PVar "schemes")) (EApp (EVar "Some") (ETuple (EVar "name") (EApp (EApp (EApp (EVar "valueSig") (EVar "name")) (EVar "schemes")) (EApp (EVar "Some") (EVar "ty"))))))
(DFunDef false "renderSig" (PWild (PCon "DFunDef" (PCon "True") (PVar "name") PWild PWild PWild PWild) (PVar "schemes")) (EApp (EVar "Some") (ETuple (EVar "name") (EApp (EApp (EApp (EVar "valueSig") (EVar "name")) (EVar "schemes")) (EVar "None")))))
(DFunDef false "renderSig" ((PVar "bare") (PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PVar "pub")) (rf "edName" (PVar "name")) (rf "edTy" (PVar "ty"))) true)) (PVar "schemes")) (EIf (EBinOp "||" (EVar "pub") (EVar "bare")) (EApp (EVar "Some") (ETuple (EVar "name") (EApp (EApp (EApp (EVar "valueSig") (EVar "name")) (EVar "schemes")) (EApp (EVar "Some") (EVar "ty"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "renderSig" (PWild (PCon "DLetGroup" (PCon "True") (PVar "bindings")) (PVar "schemes")) (EMatch (EVar "bindings") (arm (PCons (PCon "LetBind" (PVar "name") PWild PWild PWild) PWild) () (EApp (EVar "Some") (ETuple (EVar "name") (EApp (EApp (EApp (EVar "valueSig") (EVar "name")) (EVar "schemes")) (EVar "None"))))) (arm (PList) () (EVar "None"))))
(DFunDef false "renderSig" (PWild (PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "name")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataExtern" (PCon "True"))) false) PWild) (EIf (EApp (EVar "not") (EApp (EVar "dataVisPrivate") (EVar "vis"))) (EApp (EVar "Some") (ETuple (EVar "name") (EBinOp "++" (EBinOp "++" (ELit (LString "extern data ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "tyParamSources") (EVar "params")) (EVar "kinds")))))) (ELit (LString ""))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "renderSig" (PWild (PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "name")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataCtors" (PVar "variants")) (rf "dataCtorBinders" (PVar "binders"))) false) PWild) (EIf (EApp (EVar "not") (EApp (EVar "dataVisPrivate") (EVar "vis"))) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "tyParamSources") (EVar "params")) (EVar "kinds"))))) (DoLet false false (PVar "body") (EMatch (EVar "variants") (arm (PList) () (ELit (LString ""))) (arm PWild () (EIf (EApp (EVar "dataVisAbstract") (EVar "vis")) (ELit (LString "  -- abstract: the constructors are not exported")) (EBinOp "++" (ELit (LString "\n  = ")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n  | "))) (EApp (EApp (EVar "map") (ELam ((PVar "vb")) (EApp (EApp (EVar "ppDataVariant") (EApp (EVar "snd") (EVar "vb"))) (EApp (EVar "fst") (EVar "vb"))))) (EApp (EApp (EVar "zipL") (EVar "variants")) (EApp (EApp (EVar "padBindersDoc") (EVar "variants")) (EVar "binders")))))))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "data ")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString ""))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "renderSig" (PWild (PRec "DInterface" ((rf "pub" (PCon "True")) (rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "methods" None)) false) PWild) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "tyParamSources") (EVar "typarams")) (EVar "typaramKinds"))))) (DoLet false false (PVar "ms") (EApp (EVar "ppIfaceMethods") (EVar "methods"))) (DoLet false false (PVar "body") (EMatch (EVar "ms") (arm (PList) () (ELit (LString ""))) (arm PWild () (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EVar "ms")))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "interface ")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString ""))))))))
(DFunDef false "renderSig" (PWild (PRec "DTypeAlias" ((rf "tyAliasPub" (PCon "True")) (rf "tyAliasName" (PVar "name")) (rf "tyAliasParams" (PVar "params")) (rf "tyAliasParamKinds" (PVar "kinds")) (rf "tyAliasRhs" (PVar "ty"))) false) PWild) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "tyParamSources") (EVar "params")) (EVar "kinds"))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type ")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "ppTyDoc") (EVar "ty")))) (ELit (LString ""))))))))
(DFunDef false "renderSig" (PWild (PRec "DNewtype" ((rf "newtypePub" (PCon "True")) (rf "newtypeName" (PVar "name")) (rf "newtypeParams" (PVar "params")) (rf "newtypeParamKinds" (PVar "kinds")) (rf "newtypeCtor" (PVar "ctor")) (rf "newtypeCtorBinders" (PVar "binders")) (rf "newtypeFieldTy" (PVar "ty"))) false) PWild) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "tyParamSources") (EVar "params")) (EVar "kinds"))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "newtype ")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "ctor"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ctorBindersSource") (EVar "binders")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyP") (ELit (LInt 2))) (EVar "ty")))) (ELit (LString ""))))))))
(DFunDef false "renderSig" (PWild (PRec "DImpl" ((rf "pub" (PCon "True")) (rf "iface" None) (rf "tys" None) (rf "reqs" None)) false) PWild) (EBlock (DoLet false false (PVar "args") (EMatch (EVar "tys") (arm (PList) () (ELit (LString ""))) (arm PWild () (EBinOp "++" (ELit (LString " ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EApp (EVar "ppTyP") (ELit (LInt 2)))) (EVar "tys"))))))) (DoExpr (EApp (EVar "Some") (ETuple (EBinOp "++" (EVar "iface") (EVar "args")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "args"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "ppRequiresDoc") (EVar "reqs")))) (ELit (LString ""))))))))
(DFunDef false "renderSig" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "dataVisPrivate" (TyFun (TyCon "DataVis") (TyCon "Bool")))
(DFunDef false "dataVisPrivate" ((PCon "VisPrivate")) (EVar "True"))
(DFunDef false "dataVisPrivate" (PWild) (EVar "False"))
(DTypeSig false "clauseHeads" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String"))))
(DFunDef false "clauseHeads" ((PVar "decls")) (EApp (EApp (EVar "clauseHeadsGo") (EVar "decls")) (EVar "M.empty")))
(DTypeSig false "clauseHeadsGo" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")))))
(DFunDef false "clauseHeadsGo" ((PList) (PVar "acc")) (EApp (EApp (EVar "M.mapWithKey") (EVar "renderHead")) (EVar "acc")))
(DFunDef false "clauseHeadsGo" ((PCons (PCon "DFunDef" PWild (PVar "name") (PVar "pats") PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (EVar "headArgName")) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "clauseHeadsGo") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "new") (PVar "have")) (EApp (EApp (EVar "mergeArgs") (EVar "have")) (EVar "new")))) (EVar "name")) (EVar "names")) (EVar "acc"))))))
(DFunDef false "clauseHeadsGo" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "clauseHeadsGo") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "clauseHeadsGo" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "clauseHeadsGo") (EVar "rest")) (EVar "acc")))
(DTypeSig false "mergeArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "mergeArgs" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "mergeArgs" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "mergeArgs" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EBinOp "::" (EIf (EBinOp "==" (EVar "x") (ELit (LString "_"))) (EVar "y") (EVar "x")) (EApp (EApp (EVar "mergeArgs") (EVar "xs")) (EVar "ys"))))
(DTypeSig false "headArgName" (TyFun (TyCon "Pat") (TyCon "String")))
(DFunDef false "headArgName" ((PCon "PVar" (PVar "v") PWild PWild)) (EVar "v"))
(DFunDef false "headArgName" ((PCon "PAs" (PVar "v") PWild PWild PWild)) (EVar "v"))
(DFunDef false "headArgName" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "headArgName") (EVar "p")))
(DFunDef false "headArgName" (PWild) (ELit (LString "_")))
(DTypeSig false "renderHead" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "renderHead" ((PVar "name") (PVar "args")) (EIf (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "_"))))) (EVar "args")) (ELit (LString "")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "name") (EVar "args")))))
(DTypeSig false "headFor" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")) (TyCon "String"))))
(DFunDef false "headFor" ((PVar "name") (PVar "heads")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "heads"))))
(DTypeSig false "dataVisAbstract" (TyFun (TyCon "DataVis") (TyCon "Bool")))
(DFunDef false "dataVisAbstract" ((PCon "VisAbstract")) (EVar "True"))
(DFunDef false "dataVisAbstract" (PWild) (EVar "False"))
(DData Public "PageKind" () ((variant "PrimitivePage" (ConPos)) (variant "PreludePage" (ConPos)) (variant "LibraryPage" (ConPos)) (variant "ProjectPage" (ConPos))) ())
(DImpl true "Eq" ((TyCon "PageKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PrimitivePage") (PCon "PrimitivePage")) () (EVar "True")) (arm (PTuple (PCon "PreludePage") (PCon "PreludePage")) () (EVar "True")) (arm (PTuple (PCon "LibraryPage") (PCon "LibraryPage")) () (EVar "True")) (arm (PTuple (PCon "ProjectPage") (PCon "ProjectPage")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "pageKindOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "PageKind")))))
(DFunDef false "pageKindOf" ((PVar "roots") (PVar "filename")) (EMatch (EApp (EVar "last") (EVar "roots")) (arm (PCon "Some" (PVar "stdlibDir")) ((GBool (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibDir")) (EVar "filename")))) (EMatch (EApp (EApp (EVar "docModuleName") (EVar "roots")) (EVar "filename")) (arm (PLit (LString "runtime")) () (EVar "PrimitivePage")) (arm (PVar "name") () (EIf (EBinOp "==" (EVar "name") (EVar "preludeModuleId")) (EVar "PreludePage") (EVar "LibraryPage"))))) (arm PWild () (EVar "ProjectPage"))))
(DTypeSig false "declKind" (TyFun (TyCon "Decl") (TyCon "DocKind")))
(DFunDef false "declKind" ((PRec "DImpl" ((rf "tys" (PVar "tys"))) false)) (EApp (EVar "KImplOn") (EApp (EVar "headTyName") (EVar "tys"))))
(DFunDef false "declKind" ((PRec "DData" ((rf "dataName" PWild)) false)) (EVar "KTypeDecl"))
(DFunDef false "declKind" ((PRec "DNewtype" ((rf "newtypeName" PWild)) false)) (EVar "KTypeDecl"))
(DFunDef false "declKind" (PWild) (EVar "KPlain"))
(DTypeSig false "declaredTypeName" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredTypeName" ((PRec "DData" ((rf "dataName" (PVar "n"))) false)) (EListLit (EVar "n")))
(DFunDef false "declaredTypeName" ((PRec "DNewtype" ((rf "newtypeName" (PVar "n"))) false)) (EListLit (EVar "n")))
(DFunDef false "declaredTypeName" (PWild) (EListLit))
(DTypeSig false "headTyName" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "headTyName" ((PList)) (EVar "None"))
(DFunDef false "headTyName" ((PCons (PVar "t") PWild)) (EApp (EVar "tyHeadName") (EVar "t")))
(DTypeSig false "tyHeadName" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "tyHeadName" ((PRec "TyCon" ((rf "tyConName" (PVar "s"))) false)) (EApp (EVar "Some") (EVar "s")))
(DFunDef false "tyHeadName" ((PCon "TyApp" (PVar "f") PWild)) (EApp (EVar "tyHeadName") (EVar "f")))
(DFunDef false "tyHeadName" (PWild) (EVar "None"))
(DTypeSig false "allLetgroupEntries" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Int") (TyFun (TyCon "SchemeIndex") (TyFun (TyCon "CommentIndex") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry")))))))))
(DFunDef false "allLetgroupEntries" ((PCon "False") PWild PWild PWild PWild) (EListLit))
(DFunDef false "allLetgroupEntries" ((PCon "True") (PVar "bindings") (PVar "line") (PVar "schemes") (PVar "tbl")) (EBlock (DoLet false false (PVar "doc") (EApp (EApp (EVar "findDocForLine") (EVar "tbl")) (EVar "line"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "letgroupEntriesGo") (EVar "bindings")) (EVar "schemes")) (EVar "doc")) (EVar "line")))))
(DTypeSig false "letgroupEntriesGo" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "SchemeIndex") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry"))))))))
(DFunDef false "letgroupEntriesGo" ((PVar "xs0") (PVar "schemes") (PVar "doc") (PVar "line")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "LetBind" (PVar "name") PWild PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "sigStr") (EApp (EApp (EApp (EVar "valueSig") (EVar "name")) (EVar "schemes")) (EVar "None"))) (DoExpr (EBinOp "::" (ETuple (EVar "name") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DocEntry") (EVar "name")) (EVar "sigStr")) (ELit (LString ""))) (EVar "doc")) (EVar "KPlain")) (EVar "line"))) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DData Private "DeriveShape" () ((variant "ShapeData" (ConPos (TyApp (TyCon "List") (TyCon "Variant")))) (variant "ShapeNewtype" (ConPos (TyCon "String") (TyCon "Ty")))) ())
(DTypeSig false "hasDeriver" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyCon "DeriveShape") (TyFun (TyCon "String") (TyCon "Bool")))))))
(DFunDef false "hasDeriver" ((PVar "tyName") (PVar "params") (PVar "kinds") (PCon "ShapeData" (PVar "variants")) (PVar "iface")) (EApp (EApp (EVar "elem") (EVar "iface")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EVar "dataDerivers") (EVar "tyName")) (EVar "params")) (EVar "kinds")) (EVar "variants")))))
(DFunDef false "hasDeriver" ((PVar "tyName") (PVar "params") (PVar "kinds") (PCon "ShapeNewtype" (PVar "con") (PVar "fty")) (PVar "iface")) (EApp (EApp (EVar "elem") (EVar "iface")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EApp (EVar "newtypeDerivers") (EVar "tyName")) (EVar "params")) (EVar "kinds")) (EVar "con")) (EVar "fty")))))
(DTypeSig false "derivedEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyCon "DeriveShape") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry"))))))))))
(DFunDef false "derivedEntries" ((PVar "tyName") (PVar "params") (PVar "kinds") (PVar "shape") (PVar "line") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "d") (PVar "ds"))) (EBlock (DoLet false false (PVar "iface") (EApp (EVar "deriveRefName") (EVar "d"))) (DoLet false false (PVar "rest") (EApp (EVar "go") (EVar "ds"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EVar "hasDeriver") (EVar "tyName")) (EVar "params")) (EVar "kinds")) (EVar "shape")) (EVar "iface"))) (EVar "rest") (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "derivedHead") (EVar "tyName")) (EVar "params"))) (DoLet false false (PVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "args"))) (ELit (LString "")))) (DoLet false false (PVar "sigStr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "args"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "derivedRequires") (EVar "iface")) (EApp (EApp (EVar "typeKindedParams") (EVar "params")) (EVar "kinds"))))) (ELit (LString "")))) (DoExpr (EBinOp "::" (ETuple (EVar "name") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DocEntry") (EVar "name")) (EVar "sigStr")) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "KImplOn") (EApp (EVar "Some") (EVar "tyName")))) (EVar "line"))) (EVar "rest")))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "derivedHead" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "derivedHead" ((PVar "tyName") (PList)) (EVar "tyName"))
(DFunDef false "derivedHead" ((PVar "tyName") (PVar "params")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "tyName") (EVar "params"))))) (ELit (LString ")"))))
(DTypeSig false "derivedRequires" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "derivedRequires" (PWild (PList)) (ELit (LString "")))
(DFunDef false "derivedRequires" ((PVar "iface") (PVar "params")) (EBinOp "++" (ELit (LString " requires ")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))))) (EVar "params")))))
(DTypeSig false "noDerives" (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Bool")))
(DFunDef false "noDerives" ((PList)) (EVar "True"))
(DFunDef false "noDerives" (PWild) (EVar "False"))
(DTypeSig false "derivesOf" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "DeriveShape")))))
(DFunDef false "derivesOf" ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "ps")) (rf "dataParamKinds" (PVar "ks")) (rf "dataCtors" (PVar "variants")) (rf "dataDerives" (PVar "ds"))) false)) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "dataVisPrivate") (EVar "vis"))) (EApp (EVar "not") (EApp (EVar "noDerives") (EVar "ds")))) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "ps") (EVar "ks") (EVar "ds") (EApp (EVar "ShapeData") (EVar "variants")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "derivesOf" ((PRec "DNewtype" ((rf "newtypePub" (PCon "True")) (rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "ps")) (rf "newtypeParamKinds" (PVar "ks")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeDerives" (PVar "ds"))) false)) (EIf (EApp (EVar "not") (EApp (EVar "noDerives") (EVar "ds"))) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "ps") (EVar "ks") (EVar "ds") (EApp (EApp (EVar "ShapeNewtype") (EVar "con")) (EVar "fty")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "derivesOf" (PWild) (EVar "None"))
(DTypeSig false "derivingEntries" (TyFun (TyCon "Bool") (TyFun (TyCon "Decl") (TyFun (TyCon "Int") (TyFun (TyCon "SchemeIndex") (TyFun (TyCon "CommentIndex") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "DeriveShape")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry"))))))))))
(DFunDef false "derivingEntries" ((PVar "bare") (PVar "decl") (PVar "line") (PVar "schemes") (PVar "tbl") (PTuple (PVar "tyName") (PVar "params") (PVar "kinds") (PVar "derives") (PVar "shape"))) (EBlock (DoLet false false (PVar "doc") (EApp (EApp (EVar "findDocForLine") (EVar "tbl")) (EVar "line"))) (DoLet false false (PVar "own") (EMatch (EApp (EApp (EApp (EVar "renderSig") (EVar "bare")) (EVar "decl")) (EVar "schemes")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "name") (PVar "sigStr"))) () (EListLit (ETuple (EVar "name") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DocEntry") (EVar "name")) (EVar "sigStr")) (ELit (LString ""))) (EVar "doc")) (EApp (EVar "declKind") (EVar "decl"))) (EVar "line"))))))) (DoExpr (EBinOp "++" (EVar "own") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "derivedEntries") (EVar "tyName")) (EVar "params")) (EVar "kinds")) (EVar "shape")) (EVar "line")) (EVar "derives"))))))
(DData Private "Origin" () ((variant "Origin" (ConNamed (field "originSurface" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Surface"))) (field "originSchemes" (TyCon "SchemeIndex"))))) ())
(DData Private "Surface" () ((variant "Written" (ConPos (TyCon "Ty"))) (variant "Method" (ConPos (TyCon "String") (TyCon "Ty"))) (variant "Declared" (ConPos (TyCon "Decl")))) ())
(DTypeSig false "noOrigin" (TyCon "Origin"))
(DFunDef false "noOrigin" () (ERecordCreate "Origin" ((fa "originSurface" (EVar "M.empty")) (fa "originSchemes" (EVar "M.empty")))))
(DTypeSig false "reexportEntries" (TyFun (TyCon "Int") (TyFun (TyCon "CommentIndex") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Origin"))) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "UseMember"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry"))))))))
(DFunDef false "reexportEntries" ((PVar "line") (PVar "tbl") (PVar "origins") (PTuple (PVar "path") (PVar "members"))) (EBlock (DoLet false false (PVar "doc") (EApp (EApp (EVar "findDocForLine") (EVar "tbl")) (EVar "line"))) (DoLet false false (PVar "originMod") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "path"))) (DoLet false false (PVar "origin") (EApp (EApp (EVar "optionOr") (EVar "noOrigin")) (EApp (EApp (EVar "lookupAssoc") (EVar "originMod")) (EVar "origins")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EBlock (DoLet false false (PVar "local") (EApp (EVar "useMemberLocal") (EVar "m"))) (DoLet false false (PVar "sig") (EApp (EApp (EApp (EVar "reexportSig") (EVar "originMod")) (EVar "origin")) (EVar "m"))) (DoExpr (ETuple (EVar "local") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DocEntry") (EVar "local")) (EVar "sig")) (ELit (LString ""))) (EVar "doc")) (EVar "KPlain")) (EVar "line"))))))) (EVar "members")))))
(DTypeSig false "reexportSig" (TyFun (TyCon "String") (TyFun (TyCon "Origin") (TyFun (TyCon "UseMember") (TyCon "String")))))
(DFunDef false "reexportSig" ((PVar "originMod") (PVar "origin") (PVar "m")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "useMemberLocal") (EVar "m"))) (DoLet false false (PVar "byOrigin") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : re-export of "))) (EApp (EVar "$core.display") (EVar "originMod"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EFieldAccess (EVar "origin") "originSurface")) (arm (PCon "Some" (PCon "Written" (PVar "ty"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppTyDoc") (EVar "ty")))) (ELit (LString "")))) (arm (PCon "Some" (PCon "Method" (PVar "goal") (PVar "ty"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "constrainedBy") (EVar "goal")) (EApp (EVar "ppTyDoc") (EVar "ty"))))) (ELit (LString "")))) (arm (PCon "Some" (PCon "Declared" (PVar "decl"))) () (EApp (EApp (EVar "optionOr") (EVar "byOrigin")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EApp (EVar "renderSig") (EVar "False")) (EApp (EApp (EVar "asReexported") (EVar "m")) (EVar "decl"))) (EFieldAccess (EVar "origin") "originSchemes"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EFieldAccess (EVar "origin") "originSchemes")) (arm (PCon "Some" (PVar "s")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppScheme") (EVar "s")))) (ELit (LString "")))) (arm (PCon "None") () (EVar "byOrigin"))))))))
(DTypeSig false "asReexported" (TyFun (TyCon "UseMember") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "asReexported" ((PCon "UseMember" PWild (PCon "False") PWild PWild) (PAs "decl" (PRec "DData" ((rf "dataName" PWild)) false))) (EVariantUpdate "DData" (EVar "decl") ((fa "dataVis" (EVar "VisAbstract")))))
(DFunDef false "asReexported" (PWild (PVar "decl")) (EVar "decl"))
(DTypeSig false "surfacesOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Surface"))))
(DFunDef false "surfacesOf" ((PVar "decls")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "surface"))) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "acc")) (EVar "acc") (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (EVar "surface")) (EVar "acc"))))) (EVar "M.empty")) (EApp (EApp (EVar "flatMap") (EVar "declSurfaces")) (EVar "decls"))))
(DTypeSig false "declSurfaces" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Surface")))))
(DFunDef false "declSurfaces" ((PCon "DAttrib" PWild (PVar "decl"))) (EApp (EVar "declSurfaces") (EVar "decl")))
(DFunDef false "declSurfaces" ((PCon "DTypeSig" PWild (PVar "name") (PVar "ty") PWild)) (EListLit (ETuple (EVar "name") (EApp (EVar "Written") (EVar "ty")))))
(DFunDef false "declSurfaces" ((PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "name")) (rf "edTy" (PVar "ty"))) true))) (EListLit (ETuple (EVar "name") (EApp (EVar "Written") (EVar "ty")))))
(DFunDef false "declSurfaces" ((PAs "decl" (PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "methods" None)) false))) (EBlock (DoLet false false (PVar "goal") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "name") (EVar "typarams")))) (DoExpr (EBinOp "::" (ETuple (EVar "name") (EApp (EVar "Declared") (EVar "decl"))) (EApp (EApp (EVar "map") (ELam ((PCon "IfaceMethod" (PVar "method") (PVar "ty") PWild PWild)) (ETuple (EVar "method") (EApp (EApp (EVar "Method") (EVar "goal")) (EVar "ty"))))) (EVar "methods"))))))
(DFunDef false "declSurfaces" ((PAs "decl" (PRec "DData" ((rf "dataName" (PVar "name"))) false))) (EListLit (ETuple (EVar "name") (EApp (EVar "Declared") (EVar "decl")))))
(DFunDef false "declSurfaces" ((PAs "decl" (PRec "DNewtype" ((rf "newtypeName" (PVar "name"))) false))) (EListLit (ETuple (EVar "name") (EApp (EVar "Declared") (EVar "decl")))))
(DFunDef false "declSurfaces" ((PAs "decl" (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "name"))) false))) (EListLit (ETuple (EVar "name") (EApp (EVar "Declared") (EVar "decl")))))
(DFunDef false "declSurfaces" (PWild) (EListLit))
(DTypeSig false "originTable" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Origin")))))))))
(DFunDef false "originTable" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "roots") (PVar "decls")) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (ETuple (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "path")) (EApp (EApp (EApp (EApp (EVar "originOf") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "roots")) (EVar "path"))))) (EApp (EApp (EVar "dedupBy") (EApp (EVar "joinWith") (ELit (LString ".")))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filterMap") (EVar "useGroupOf")) (EVar "decls"))))))
(DTypeSig false "originOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Origin")))))))
(DFunDef false "originOf" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "roots") (PVar "path")) (EMatch (EApp (EApp (EVar "findOriginFile") (EVar "roots")) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "path"))) (arm (PCon "None") () (EVar "noOrigin")) (arm (PCon "Some" (PVar "p")) () (ERecordCreate "Origin" ((fa "originSurface" (EMatch (EApp (EApp (EVar "map") (EVar "parseResult")) (EApp (EVar "readSource") (EVar "p"))) (arm (PCon "Ok" (PCon "Ok" (PVar "decls"))) () (EApp (EVar "surfacesOf") (EVar "decls"))) (arm PWild () (EVar "M.empty")))) (fa "originSchemes" (EMatch (EApp (EVar "projectEntrySchemes") (EApp (EApp (EApp (EApp (EApp (EVar "freshLoad") (ELam (PWild) (EVar "None"))) (EVar "p")) (EVar "roots")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (arm (PCon "None") () (EVar "M.empty")) (arm (PCon "Some" (PVar "ss")) () (EApp (EVar "schemeIndex") (EApp (EVar "pubSchemes") (EVar "ss")))))))))))
(DTypeSig false "findOriginFile" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "findOriginFile" ((PList) PWild) (EVar "None"))
(DFunDef false "findOriginFile" ((PCons (PVar "r") (PVar "rs")) (PVar "rel")) (EBlock (DoLet false false (PVar "p") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString ".mdk")))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "p")) (EApp (EVar "Some") (EVar "p")) (EApp (EApp (EVar "findOriginFile") (EVar "rs")) (EVar "rel"))))))
(DTypeSig false "useGroupOf" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "UseMember"))))))
(DFunDef false "useGroupOf" ((PCon "DUse" (PCon "True") (PCon "UseGroup" (PVar "path") (PVar "members")) PWild)) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "members"))))
(DFunDef false "useGroupOf" (PWild) (EVar "None"))
(DTypeSig false "reexportLines" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "DeclPos")) (TyApp (TyCon "S.Set") (TyCon "Int")))))
(DFunDef false "reexportLines" ((PVar "decls") (PVar "positions")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "zip") (EVar "decls")) (EVar "positions")) (EApp (EVar "filter") (ELam ((PTuple (PVar "decl") PWild)) (EApp (EVar "isSome") (EApp (EVar "useGroupOf") (EVar "decl")))))) (EApp (EVar "map") (ELam ((PTuple PWild (PVar "pos"))) (EApp (EVar "declPosLine") (EVar "pos"))))) (EVar "S.fromList")))
(DTypeSig false "extractEntries" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "DeclPos")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Origin"))) (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "DocEntry")))))))))
(DFunDef false "extractEntries" ((PVar "bare") (PVar "decls") (PVar "positions") (PVar "schemes") (PVar "origins") (PVar "comments")) (EBlock (DoLet false false (PVar "tbl") (EApp (EVar "commentIndex") (EApp (EVar "buildCommentTbl") (EVar "comments")))) (DoLet false false (PVar "pairs") (EApp (EApp (EVar "zip") (EVar "decls")) (EVar "positions"))) (DoLet false false (PVar "heads") (EApp (EVar "clauseHeads") (EVar "decls"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "extractFold") (EVar "bare")) (EVar "heads")) (EVar "pairs")) (EApp (EVar "schemeIndex") (EVar "schemes"))) (EVar "origins")) (EVar "tbl")) (EListLit)) (EApp (EVar "S.fromList") (EListLit)))) (DoExpr (EApp (EVar "reverseL") (EApp (EVar "fst") (EVar "result"))))))
(DTypeSig false "extractFold" (TyFun (TyCon "Bool") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyFun (TyCon "SchemeIndex") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Origin"))) (TyFun (TyCon "CommentIndex") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "S.Set") (TyCon "String"))))))))))))
(DFunDef false "extractFold" ((PVar "bare") (PVar "heads") (PVar "xs0") (PVar "schemes") (PVar "origins") (PVar "tbl") (PVar "revs0") (PVar "seen0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "revEntries") (PVar "seen")) (ETuple (EVar "revEntries") (EVar "seen"))) (clause ((PCons (PTuple (PCon "DAttrib" PWild (PVar "decl")) (PVar "dp")) (PVar "rest")) (PVar "revEntries") (PVar "seen")) (EApp (EApp (EApp (EVar "go") (EBinOp "::" (ETuple (EVar "decl") (EVar "dp")) (EVar "rest"))) (EVar "revEntries")) (EVar "seen"))) (clause ((PCons (PTuple (PVar "decl") (PVar "dp")) (PVar "rest")) (PVar "revEntries") (PVar "seen")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "declPosLine") (EVar "dp"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "multiEntriesFor") (EVar "bare")) (EVar "decl")) (EVar "line")) (EVar "schemes")) (EVar "origins")) (EVar "tbl")) (arm (PCon "Some" (PVar "extras")) () (EBlock (DoLet false false (PVar "acc") (EApp (EApp (EApp (EVar "foldExtras") (EVar "extras")) (EVar "revEntries")) (EVar "seen"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EVar "fst") (EVar "acc"))) (EApp (EVar "snd") (EVar "acc")))))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "renderSig") (EVar "bare")) (EVar "decl")) (EVar "schemes")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "revEntries")) (EVar "seen"))) (arm (PCon "Some" (PTuple (PVar "name") (PVar "sigStr"))) () (EIf (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "seen")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "revEntries")) (EVar "seen")) (EBlock (DoLet false false (PVar "doc") (EApp (EApp (EVar "findDocForLine") (EVar "tbl")) (EVar "line"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DocEntry") (EVar "name")) (EVar "sigStr")) (EApp (EApp (EVar "headFor") (EVar "name")) (EVar "heads"))) (EVar "doc")) (EApp (EVar "declKind") (EVar "decl"))) (EVar "line")) (EVar "revEntries"))) (EApp (EApp (EVar "S.insert") (EVar "name")) (EVar "seen"))))))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "revs0")) (EVar "seen0"))))
(DTypeSig false "insertSections" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "DocEntry")))))
(DFunDef false "insertSections" ((PList) (PVar "entries")) (EVar "entries"))
(DFunDef false "insertSections" ((PCons (PTuple (PVar "l") (PVar "title")) (PVar "secs")) (PList)) (EBinOp "::" (EApp (EApp (EVar "sectionEntry") (EVar "l")) (EVar "title")) (EApp (EApp (EVar "insertSections") (EVar "secs")) (EListLit))))
(DFunDef false "insertSections" ((PCons (PTuple (PVar "l") (PVar "title")) (PVar "secs")) (PCons (PVar "e") (PVar "es"))) (EIf (EBinOp "<" (EVar "l") (EApp (EVar "entryLine") (EVar "e"))) (EBinOp "::" (EApp (EApp (EVar "sectionEntry") (EVar "l")) (EVar "title")) (EApp (EApp (EVar "insertSections") (EVar "secs")) (EBinOp "::" (EVar "e") (EVar "es")))) (EBinOp "::" (EVar "e") (EApp (EApp (EVar "insertSections") (EBinOp "::" (ETuple (EVar "l") (EVar "title")) (EVar "secs"))) (EVar "es")))))
(DTypeSig false "reexportsLast" (TyFun (TyApp (TyCon "S.Set") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "DocEntry")))))
(DFunDef false "reexportsLast" ((PVar "reexported") (PVar "entries")) (EBlock (DoLet false false (PVar "isReexport") (ELam ((PVar "e")) (EApp (EApp (EVar "S.has") (EApp (EVar "entryLine") (EVar "e"))) (EVar "reexported")))) (DoLet false false (PTuple (PVar "moved") (PVar "own")) (EApp (EApp (EVar "partition") (ELam ((PVar "run")) (EMatch (EVar "run") (arm (PCons (PVar "first") (PVar "rest")) () (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isSection") (EVar "first")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "rest")))) (EApp (EApp (EVar "all") (EVar "isReexport")) (EVar "rest")))) (arm (PList) () (EVar "False"))))) (EApp (EVar "sectionRuns") (EVar "entries")))) (DoExpr (EApp (EVar "flat") (EBinOp "++" (EVar "own") (EVar "moved"))))))
(DTypeSig false "sectionRuns" (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "DocEntry")))))
(DFunDef false "sectionRuns" ((PVar "entries")) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "e") (PVar "runs")) (EMatch (EVar "runs") (arm (PCons (PAs "run" (PCons (PVar "first") PWild)) (PVar "rest")) ((GBool (EApp (EVar "not") (EApp (EVar "isSection") (EVar "first"))))) (EBinOp "::" (EBinOp "::" (EVar "e") (EVar "run")) (EVar "rest"))) (arm PWild () (EBinOp "::" (EListLit (EVar "e")) (EVar "runs")))))) (EListLit)) (EVar "entries")))
(DTypeSig false "sectionEntry" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "DocEntry"))))
(DFunDef false "sectionEntry" ((PVar "line") (PVar "title")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DocEntry") (EVar "title")) (ELit (LString ""))) (ELit (LString ""))) (ELit (LString ""))) (EVar "KSection")) (EVar "line")))
(DTypeSig false "entryLine" (TyFun (TyCon "DocEntry") (TyCon "Int")))
(DFunDef false "entryLine" ((PCon "DocEntry" PWild PWild PWild PWild PWild (PVar "line"))) (EVar "line"))
(DTypeSig false "multiEntriesFor" (TyFun (TyCon "Bool") (TyFun (TyCon "Decl") (TyFun (TyCon "Int") (TyFun (TyCon "SchemeIndex") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Origin"))) (TyFun (TyCon "CommentIndex") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry")))))))))))
(DFunDef false "multiEntriesFor" ((PVar "bare") (PVar "decl") (PVar "line") (PVar "schemes") (PVar "origins") (PVar "tbl")) (EMatch (EApp (EVar "letgroupOf") (EVar "decl")) (arm (PCon "Some" (PTuple (PVar "isPub") (PVar "bindings"))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "allLetgroupEntries") (EVar "isPub")) (EVar "bindings")) (EVar "line")) (EVar "schemes")) (EVar "tbl")))) (arm (PCon "None") () (EMatch (EApp (EVar "useGroupOf") (EVar "decl")) (arm (PCon "Some" (PVar "pm")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "reexportEntries") (EVar "line")) (EVar "tbl")) (EVar "origins")) (EVar "pm")))) (arm (PCon "None") () (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EApp (EVar "derivingEntries") (EVar "bare")) (EVar "decl")) (EVar "line")) (EVar "schemes")) (EVar "tbl"))) (EApp (EVar "derivesOf") (EVar "decl"))))))))
(DTypeSig false "foldExtras" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry"))) (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "S.Set") (TyCon "String")))))))
(DFunDef false "foldExtras" ((PList) (PVar "revEntries") (PVar "seen")) (ETuple (EVar "revEntries") (EVar "seen")))
(DFunDef false "foldExtras" ((PCons (PTuple (PVar "name") (PVar "e")) (PVar "rest")) (PVar "revEntries") (PVar "seen")) (EIf (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "seen")) (EApp (EApp (EApp (EVar "foldExtras") (EVar "rest")) (EVar "revEntries")) (EVar "seen")) (EApp (EApp (EApp (EVar "foldExtras") (EVar "rest")) (EBinOp "::" (EVar "e") (EVar "revEntries"))) (EApp (EApp (EVar "S.insert") (EVar "name")) (EVar "seen")))))
(DTypeSig false "letgroupOf" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "LetBind"))))))
(DFunDef false "letgroupOf" ((PCon "DLetGroup" (PVar "isPub") (PVar "bindings"))) (EApp (EVar "Some") (ETuple (EVar "isPub") (EVar "bindings"))))
(DFunDef false "letgroupOf" (PWild) (EVar "None"))
(DTypeSig false "hasPipeMarker" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasPipeMarker" ((PVar "line")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "| "))) (EVar "line")) (EBinOp "==" (EVar "line") (ELit (LString "|")))))
(DTypeSig false "stripPipePrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripPipePrefix" ((PVar "line")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "| "))) (EVar "line")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "dlen") (EVar "line"))) (EVar "line")) (EIf (EBinOp "==" (EVar "line") (ELit (LString "|"))) (ELit (LString "")) (EVar "line"))))
(DTypeSig false "markerEligibleAfter" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "markerEligibleAfter" ((PVar "line")) (EBinOp "||" (EBinOp "==" (EVar "line") (ELit (LString ""))) (EApp (EVar "isDecorativeLine") (EVar "line"))))
(DTypeSig false "decorativeLineRe" (TyCon "Regex"))
(DFunDef false "decorativeLineRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^[^a-zA-Z0-9 ]"))))
(DTypeSig false "isDecorativeLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDecorativeLine" ((PVar "line")) (EApp (EApp (EVar "isMatch") (EVar "decorativeLineRe")) (EVar "line")))
(DData Private "DocSegment" () ((variant "ProseSeg" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "ExampleSeg" (ConPos (TyApp (TyCon "List") (TyCon "String"))))) ())
(DData Private "SegMode" () ((variant "ModeProse" (ConPos)) (variant "ModeExample" (ConPos))) ())
(DTypeSig false "isExampleStart" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isExampleStart" ((PVar "line")) (EApp (EApp (EVar "startsWith") (ELit (LString "> "))) (EVar "line")))
(DTypeSig false "pushSeg" (TyFun (TyCon "SegMode") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "DocSegment")) (TyApp (TyCon "List") (TyCon "DocSegment"))))))
(DFunDef false "pushSeg" (PWild (PList) (PVar "segs")) (EVar "segs"))
(DFunDef false "pushSeg" ((PCon "ModeProse") (PVar "acc") (PVar "segs")) (EBlock (DoLet false false (PVar "ls") (EApp (EVar "reverseL") (EApp (EVar "dropWhileBlank") (EVar "acc")))) (DoExpr (EIf (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ""))))) (EVar "ls")) (EVar "segs") (EBinOp "::" (EApp (EVar "ProseSeg") (EVar "ls")) (EVar "segs"))))))
(DFunDef false "pushSeg" ((PCon "ModeExample") (PVar "acc") (PVar "segs")) (EBinOp "::" (EApp (EVar "ExampleSeg") (EApp (EVar "reverseL") (EVar "acc"))) (EVar "segs")))
(DTypeSig false "dropWhileBlank" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dropWhileBlank" ((PCons (PLit (LString "")) (PVar "rest"))) (EApp (EVar "dropWhileBlank") (EVar "rest")))
(DFunDef false "dropWhileBlank" ((PVar "ls")) (EVar "ls"))
(DTypeSig false "docSegGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "SegMode") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "DocSegment")) (TyApp (TyCon "List") (TyCon "DocSegment"))))))))
(DFunDef false "docSegGo" ((PList) (PVar "mode") PWild (PVar "acc") (PVar "segs")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "pushSeg") (EVar "mode")) (EVar "acc")) (EVar "segs"))))
(DFunDef false "docSegGo" ((PCons (PVar "line") (PVar "rest")) (PCon "ModeProse") (PVar "markerOk") (PVar "acc") (PVar "segs")) (EIf (EApp (EVar "isExampleStart") (EVar "line")) (EApp (EApp (EApp (EApp (EApp (EVar "docSegGo") (EVar "rest")) (EVar "ModeExample")) (EVar "False")) (EListLit (EVar "line"))) (EApp (EApp (EApp (EVar "pushSeg") (EVar "ModeProse")) (EVar "acc")) (EVar "segs"))) (EIf (EBinOp "&&" (EVar "markerOk") (EApp (EVar "hasPipeMarker") (EVar "line"))) (EApp (EApp (EApp (EApp (EApp (EVar "docSegGo") (EVar "rest")) (EVar "ModeProse")) (EVar "False")) (EBinOp "::" (EApp (EVar "stripPipePrefix") (EVar "line")) (EVar "acc"))) (EVar "segs")) (EApp (EApp (EApp (EApp (EApp (EVar "docSegGo") (EVar "rest")) (EVar "ModeProse")) (EBinOp "&&" (EVar "markerOk") (EApp (EVar "markerEligibleAfter") (EVar "line")))) (EBinOp "::" (EVar "line") (EVar "acc"))) (EVar "segs")))))
(DFunDef false "docSegGo" ((PCons (PVar "line") (PVar "rest")) (PCon "ModeExample") PWild (PVar "acc") (PVar "segs")) (EIf (EBinOp "==" (EVar "line") (ELit (LString ""))) (EApp (EApp (EApp (EApp (EApp (EVar "docSegGo") (EVar "rest")) (EVar "ModeProse")) (EVar "False")) (EListLit)) (EApp (EApp (EApp (EVar "pushSeg") (EVar "ModeExample")) (EVar "acc")) (EVar "segs"))) (EApp (EApp (EApp (EApp (EApp (EVar "docSegGo") (EVar "rest")) (EVar "ModeExample")) (EVar "False")) (EBinOp "::" (EApp (EVar "unescapeGtPrefix") (EVar "line")) (EVar "acc"))) (EVar "segs"))))
(DTypeSig false "docSegments" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "DocSegment"))))
(DFunDef false "docSegments" ((PVar "lines")) (EApp (EApp (EApp (EApp (EApp (EVar "docSegGo") (EVar "lines")) (EVar "ModeProse")) (EVar "True")) (EListLit)) (EListLit)))
(DTypeSig false "renderDocSegment" (TyFun (TyCon "DocSegment") (TyCon "String")))
(DFunDef false "renderDocSegment" ((PCon "ProseSeg" (PVar "ls"))) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EVar "ls")))
(DFunDef false "renderDocSegment" ((PCon "ExampleSeg" (PVar "ls"))) (EBinOp "++" (EBinOp "++" (ELit (LString "```medaka\n")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EVar "ls"))) (ELit (LString "\n```"))))
(DTypeSig false "renderDocProse" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "renderDocProse" ((PVar "doc")) (EIf (EBinOp "==" (EVar "doc") (ELit (LString ""))) (ELit (LString "")) (EBlock (DoLet false false (PVar "segs") (EApp (EVar "docSegments") (EApp (EVar "splitNl") (EVar "doc")))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "\n\n"))) (EApp (EApp (EVar "map") (EVar "renderDocSegment")) (EVar "segs")))))))
(DTypeSig false "moduleHeaderFrom" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CommentRow")) (TyCon "String"))))
(DFunDef false "moduleHeaderFrom" (PWild (PList)) (ELit (LString "")))
(DFunDef false "moduleHeaderFrom" ((PVar "firstDecl") (PAs "tbl" (PCons (PTuple (PVar "startLine") PWild PWild) PWild))) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "collectHeaderLines") (EApp (EVar "commentIndex") (EVar "tbl"))) (EVar "startLine"))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EBinOp "+" (EVar "startLine") (EApp (EVar "length") (EVar "rows"))) (EVar "$sec$s")))) (EVar "firstDecl")) (ELit (LString "")) (EApp (EVar "markedDoc") (EVar "rows"))))))
(DTypeSig false "firstDeclLine" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "DeclPos")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "firstDeclLine" ((PVar "decls") (PVar "positions")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "zip") (EVar "decls")) (EVar "positions")) (EApp (EVar "find") (ELam ((PTuple (PVar "decl") PWild)) (EApp (EVar "not") (EApp (EVar "isPlainImport") (EVar "decl")))))) (EApp (EVar "map") (ELam ((PTuple PWild (PVar "pos"))) (EApp (EVar "declPosLine") (EVar "pos"))))))
(DTypeSig false "isPlainImport" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isPlainImport" ((PCon "DUse" (PVar "isPub") PWild PWild)) (EApp (EVar "not") (EVar "isPub")))
(DFunDef false "isPlainImport" (PWild) (EVar "False"))
(DTypeSig false "collectHeaderLines" (TyFun (TyCon "CommentIndex") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "CommentRow")))))
(DFunDef false "collectHeaderLines" ((PVar "tbl") (PVar "line")) (EMatch (EApp (EApp (EVar "M.get") (EVar "line")) (EVar "tbl")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "t") (PVar "b"))) () (EBinOp "::" (ETuple (EVar "line") (EVar "t") (EVar "b")) (EApp (EApp (EVar "collectHeaderLines") (EVar "tbl")) (EBinOp "+" (EVar "line") (ELit (LInt 1))))))))
(DTypeSig false "renderMarkdown" (TyFun (TyCon "Links") (TyFun (TyCon "PageKind") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyCon "String")))))))
(DFunDef false "renderMarkdown" ((PVar "links") (PVar "kind") (PVar "moduleName") (PVar "header") (PVar "entries")) (EBlock (DoLet false false (PVar "titleBlock") (EBinOp "++" (EBinOp "++" (ELit (LString "# ")) (EVar "moduleName")) (ELit (LString "\n\n")))) (DoLet false false (PTuple (PVar "lead") (PVar "others")) (EApp (EVar "leadParagraph") (EApp (EVar "renderDocProse") (EVar "header")))) (DoLet false false (PVar "headerBlock") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "$sec$s") (ELit (LString "\n\n"))))) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EBinOp "++" (EBinOp "++" (EListLit (EVar "lead")) (EApp (EApp (EVar "scopeNotes") (EVar "kind")) (EVar "moduleName"))) (EListLit (EVar "others"))))))) (DoLet false false (PVar "main") (EApp (EVar "mainRun") (EVar "entries"))) (DoLet false false (PVar "tbl") (EApp (EApp (EVar "pageAnchors") (EVar "moduleName")) (EVar "entries"))) (DoExpr (EApp (EVar "stringConcat") (EBinOp "::" (EVar "titleBlock") (EBinOp "::" (EApp (EVar "primitiveLayerBanner") (EVar "kind")) (EBinOp "::" (EVar "headerBlock") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "renderRun") (EVar "links")) (EVar "tbl")) (EVar "entries")) (EVar "main")) (EListLit (EApp (EApp (EApp (EVar "renderInstancesSection") (EVar "links")) (EVar "tbl")) (EVar "entries")))))))))))
(DTypeSig false "leadParagraph" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "leadParagraph" ((PVar "prose")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\n\n"))) (EVar "prose")) (arm (PCon "Some" (PVar "at")) () (ETuple (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "at")) (EVar "prose")) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "at") (ELit (LInt 2)))) (EApp (EVar "dlen") (EVar "prose"))) (EVar "prose")))) (arm (PCon "None") () (ETuple (EVar "prose") (ELit (LString ""))))))
(DTypeSig false "scopeNotes" (TyFun (TyCon "PageKind") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "scopeNotes" ((PCon "LibraryPage") (PVar "moduleName")) (EApp (EVar "importNotes") (EVar "moduleName")))
(DFunDef false "scopeNotes" ((PCon "PreludePage") PWild) (EListLit (ELit (LString "Every file can use the names on this page without an import."))))
(DFunDef false "scopeNotes" (PWild PWild) (EListLit))
(DTypeSig false "renderRun" (TyFun (TyCon "Links") (TyFun (TyCon "AnchorTable") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "renderRun" ((PVar "links") (PVar "tbl") (PVar "entries") (PVar "run")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "underSection") (PCons (PVar "e") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "renderEntry") (EVar "underSection")) (EVar "links")) (EVar "tbl")) (EVar "entries")) (EVar "e")) (EApp (EApp (EVar "go") (EBinOp "||" (EVar "underSection") (EApp (EVar "isSection") (EVar "e")))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "False")) (EVar "run"))))
(DTypeSig false "primitiveLayerBanner" (TyFun (TyCon "PageKind") (TyCon "String")))
(DFunDef false "primitiveLayerBanner" ((PVar "kind")) (EIf (EBinOp "==" (EVar "kind") (EVar "PrimitivePage")) (ELit (LString "> These are the host primitives. They are in scope everywhere without an\n> import, and their `<type><Op>` names (`stringToUpper`, `intToString`)\n> mark them as the primitive layer. Prefer the library name where one\n> exists (`string.toUpperAscii`, `float.parse`), and reach for a name on this\n> page only when no library module covers it.\n\n")) (EIf (EVar "otherwise") (ELit (LString "")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mainRun" (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "DocEntry"))))
(DFunDef false "mainRun" ((PVar "entries")) (EApp (EVar "dropEmptySections") (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EVar "isListedImpl") (EVar "e"))))) (EVar "entries"))))
(DTypeSig false "dropEmptySections" (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "DocEntry"))))
(DFunDef false "dropEmptySections" ((PList)) (EListLit))
(DFunDef false "dropEmptySections" ((PCons (PVar "e") (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EVar "isSection") (EVar "e")) (EApp (EVar "not") (EApp (EVar "startsEntry") (EVar "rest")))) (EApp (EVar "dropEmptySections") (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "e") (EApp (EVar "dropEmptySections") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "startsEntry" (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyCon "Bool")))
(DFunDef false "startsEntry" ((PList)) (EVar "False"))
(DFunDef false "startsEntry" ((PCons (PVar "e") PWild)) (EApp (EVar "not") (EApp (EVar "isSection") (EVar "e"))))
(DTypeSig false "isSection" (TyFun (TyCon "DocEntry") (TyCon "Bool")))
(DFunDef false "isSection" ((PCon "DocEntry" PWild PWild PWild PWild (PCon "KSection") PWild)) (EVar "True"))
(DFunDef false "isSection" (PWild) (EVar "False"))
(DTypeSig false "isImpl" (TyFun (TyCon "DocEntry") (TyCon "Bool")))
(DFunDef false "isImpl" ((PCon "DocEntry" PWild PWild PWild PWild (PCon "KImplOn" PWild) PWild)) (EVar "True"))
(DFunDef false "isImpl" (PWild) (EVar "False"))
(DTypeSig false "isListedImpl" (TyFun (TyCon "DocEntry") (TyCon "Bool")))
(DFunDef false "isListedImpl" ((PCon "DocEntry" (PVar "name") PWild PWild PWild (PCon "KImplOn" PWild) PWild)) (EBinOp "/=" (EApp (EVar "instanceHead") (EVar "name")) (ELit (LString ""))))
(DFunDef false "isListedImpl" (PWild) (EVar "False"))
(DTypeSig false "instanceIface" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "instanceIface" ((PVar "name")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString " "))) (EVar "name")) (arm (PCon "None") () (EVar "name")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "name")))))
(DTypeSig false "instanceHead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "instanceHead" ((PVar "name")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString " "))) (EVar "name")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "dlen") (EVar "name"))) (EVar "name")))))
(DTypeSig false "instanceKey" (TyFun (TyCon "DocEntry") (TyCon "String")))
(DFunDef false "instanceKey" ((PCon "DocEntry" PWild PWild PWild PWild (PCon "KImplOn" (PCon "Some" (PVar "hd"))) PWild)) (EVar "hd"))
(DFunDef false "instanceKey" ((PCon "DocEntry" (PVar "name") PWild PWild PWild PWild PWild)) (EApp (EVar "instanceHead") (EVar "name")))
(DTypeSig false "renderEntry" (TyFun (TyCon "Bool") (TyFun (TyCon "Links") (TyFun (TyCon "AnchorTable") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyFun (TyCon "DocEntry") (TyCon "String")))))))
(DFunDef false "renderEntry" (PWild PWild PWild PWild (PCon "DocEntry" (PVar "title") PWild PWild PWild (PCon "KSection") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "## ")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString "\n\n"))))
(DFunDef false "renderEntry" ((PVar "underSection") (PVar "links") (PVar "tbl") (PVar "entries") (PAs "e" (PCon "DocEntry" (PVar "name") (PVar "sig") (PVar "head") (PVar "doc") (PVar "kind") PWild))) (EBlock (DoLet false false (PVar "level") (EIf (EVar "underSection") (ELit (LString "### ")) (ELit (LString "## ")))) (DoLet false false (PVar "header") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "level"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`\n\n")))) (DoLet false false (PVar "headLine") (EIf (EBinOp "==" (EVar "head") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (ELit (LString "\n")) (EVar "head")))) (DoLet false false (PVar "sigBlock") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "```\n")) (EApp (EVar "$core.display") (EVar "sig"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "headLine"))) (ELit (LString "\n```\n")))) (DoLet false false (PVar "instances") (EMatch (EVar "kind") (arm (PCon "KTypeDecl") () (EApp (EApp (EVar "instanceLine") (EVar "tbl")) (EApp (EApp (EVar "instancesOf") (EVar "name")) (EVar "entries")))) (arm PWild () (ELit (LString ""))))) (DoLet false false (PVar "rendered") (EApp (EVar "renderDocProse") (EVar "doc"))) (DoLet false false (PVar "docBlock") (EIf (EBinOp "==" (EVar "rendered") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "\n")) (EVar "rendered")) (ELit (LString "\n"))))) (DoLet false false (PVar "types") (EApp (EApp (EApp (EVar "typesLine") (EFieldAccess (EVar "links") "typeAt")) (EVar "name")) (EVar "sig"))) (DoLet false false (PVar "implemented") (EIf (EBinOp "==" (EApp (EVar "inventoryKind") (EVar "e")) (EVar "InvInterface")) (EApp (EFieldAccess (EVar "links") "implementedBy") (EVar "name")) (ELit (LString "")))) (DoLet false false (PVar "source") (EApp (EApp (EVar "sourceLine") (EVar "name")) (EApp (EFieldAccess (EVar "links") "sourceOf") (EVar "e")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "header"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sigBlock"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "types"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "docBlock"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "instances"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "implemented"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "source"))) (ELit (LString "\n"))))))
(DData Private "Links" () ((variant "Links" (ConNamed (field "typeAt" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (field "sourceOf" (TyFun (TyCon "DocEntry") (TyApp (TyCon "Option") (TyCon "String")))) (field "implementedBy" (TyFun (TyCon "String") (TyCon "String")))))) ())
(DTypeSig false "ownLinks" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyCon "Links"))))
(DFunDef false "ownLinks" ((PVar "moduleName") (PVar "entries")) (ERecordCreate "Links" ((fa "typeAt" (EApp (EApp (EApp (EVar "typeTargets") (EVar "moduleName")) (EVar "entries")) (EVar "M.empty"))) (fa "sourceOf" (ELam (PWild) (EVar "None"))) (fa "implementedBy" (ELam (PWild) (ELit (LString "")))))))
(DTypeSig false "typeTargets" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "typeTargets" ((PVar "moduleName") (PVar "entries") (PVar "elsewhere")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "M.mapWithKey") (ELam (PWild (PVar "a")) (EBinOp "++" (ELit (LString "#")) (EVar "a")))) (EApp (EApp (EVar "typeAnchors") (EVar "moduleName")) (EVar "entries")))) (DoLet false false (PVar "all") (EApp (EApp (EVar "M.delete") (EApp (EVar "moduleQualifier") (EVar "moduleName"))) (EApp (EApp (EVar "M.union") (EVar "own")) (EVar "elsewhere")))) (DoExpr (ELam ((PVar "name")) (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "all"))))))
(DTypeSig false "typeAnchors" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")))))
(DFunDef false "typeAnchors" ((PVar "moduleName") (PVar "entries")) (EBlock (DoLet false false (PVar "tbl") (EApp (EApp (EVar "pageAnchors") (EVar "moduleName")) (EVar "entries"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "entries") (EApp (EVar "filter") (EVar "isTypeEntry"))) (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "entryName") (EVar "e")) (EApp (EApp (EVar "anchorOf") (EVar "tbl")) (EVar "e")))))) (EVar "M.fromList")))))
(DTypeSig false "isTypeEntry" (TyFun (TyCon "DocEntry") (TyCon "Bool")))
(DFunDef false "isTypeEntry" ((PVar "e")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isSection") (EVar "e"))) (EBinOp "||" (EBinOp "==" (EApp (EVar "inventoryKind") (EVar "e")) (EVar "InvType")) (EBinOp "==" (EApp (EVar "inventoryKind") (EVar "e")) (EVar "InvInterface")))))
(DTypeSig false "entryName" (TyFun (TyCon "DocEntry") (TyCon "String")))
(DFunDef false "entryName" ((PCon "DocEntry" (PVar "name") PWild PWild PWild PWild PWild)) (EVar "name"))
(DTypeSig false "libraryLinks" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "ModuleDoc") (TyCon "Links"))))))
(DFunDef false "libraryLinks" ((PVar "types") (PVar "homes") (PVar "implementors") (PCon "ModuleDoc" (PVar "kind") (PVar "moduleName") PWild (PVar "entries") PWild)) (EBlock (DoLet false true (PVar "sourceOf") (ELam ((PAs "e" (PCon "DocEntry" (PVar "name") PWild PWild PWild PWild (PVar "line")))) (EIf (EBinOp "==" (EVar "kind") (EVar "ProjectPage")) (EVar "None") (EBlock (DoLet false false (PVar "home") (EIf (EApp (EVar "isImpl") (EVar "e")) (EApp (EApp (EApp (EVar "M.getOr") (EVar "moduleName")) (ETuple (EVar "name") (EVar "line"))) (EVar "homes")) (EVar "moduleName"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EVar "sourceHref") (EVar "home")) (EVar "line")))))))) (DoExpr (ERecordCreate "Links" ((fa "typeAt" (EApp (EApp (EApp (EVar "typeTargets") (EVar "moduleName")) (EVar "entries")) (EVar "types"))) (fa "sourceOf" (EVar "sourceOf")) (fa "implementedBy" (ELam ((PVar "iface")) (EApp (EApp (EVar "implementedLine") (EVar "types")) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "iface")) (EVar "implementors"))))))))))
(DTypeSig false "libraryImplementors" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "libraryImplementors" ((PVar "mds")) (ELetGroup ((lgb "implementations" (clause ((PCon "ModuleDoc" PWild PWild PWild (PVar "entries") PWild)) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "instanceIface") (EApp (EVar "entryName") (EVar "e"))) (EApp (EVar "implementorName") (EVar "e"))))) (EApp (EApp (EVar "filter") (EVar "isListedImpl")) (EVar "entries")))))) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "mds") (EApp (EVar "filter") (ELam ((PVar "md")) (EApp (EVar "not") (EApp (EVar "isSupport") (EApp (EVar "mdName") (EVar "md"))))))) (EApp (EVar "flatMap") (EVar "implementations"))) (EApp (EVar "M.groupOn") (EVar "fst"))) (EApp (EVar "M.mapWithKey") (ELam (PWild (PVar "found")) (EApp (EVar "sortUnique") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "found"))))))))
(DTypeSig false "implementorName" (TyFun (TyCon "DocEntry") (TyCon "String")))
(DFunDef false "implementorName" ((PVar "e")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "instanceKey") (EVar "e"))) (DoExpr (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "__tuple"))) (EVar "key")) (arm (PCon "Some" (PVar "rest")) () (EBlock (DoLet false false (PVar "digits") (EApp (EApp (EVar "optionOr") (EVar "rest")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "__"))) (EVar "rest")))) (DoLet false false (PVar "arity") (EApp (EApp (EVar "optionOr") (ELit (LInt 2))) (EApp (EVar "stringToInt") (EVar "digits")))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "arity")) (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")) (ELit (LString "d")) (ELit (LString "e")) (ELit (LString "f")) (ELit (LString "g"))))))) (ELit (LString ")")))))) (arm (PCon "None") () (EVar "key"))))))
(DTypeSig false "sortUnique" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "sortUnique" ((PVar "names")) (EApp (EVar "toList") (EApp (EVar "S.fromList") (EVar "names"))))
(DTypeSig false "implementedLine" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "implementedLine" (PWild (PList)) (ELit (LString "")))
(DFunDef false "implementedLine" ((PVar "types") (PVar "names")) (EBlock (DoLet false true (PVar "linked") (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "M.get") (EVar "n")) (EVar "types")) (arm (PCon "Some" (PVar "target")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`]("))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ")")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "\nImplemented by: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "linked")) (EVar "names"))))) (ELit (LString "\n"))))))
(DTypeSig false "sourceHref" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "sourceHref" ((PVar "moduleName") (PVar "line")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "../../stdlib/")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "."))) (ELit (LString "/"))) (EVar "moduleName")))) (ELit (LString ".mdk#L"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ""))))
(DTypeSig false "libraryTypes" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String"))))
(DFunDef false "libraryTypes" ((PVar "mds")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "found")) (EApp (EVar "describedAt") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "found"))))) (EApp (EApp (EVar "M.groupOn") (EVar "fst")) (EApp (EApp (EVar "flatMap") (EVar "typePages")) (EVar "mds")))))
(DTypeSig false "describedAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "describedAt" ((PVar "found")) (EMatch (ETuple (EApp (EApp (EVar "filter") (EVar "snd")) (EVar "found")) (EVar "found")) (arm (POr (PTuple (PList (PTuple (PVar "target") PWild)) PWild) (PTuple (PList) (PList (PTuple (PVar "target") PWild)))) () (EApp (EVar "Some") (EVar "target"))) (arm PWild () (EVar "None"))))
(DTypeSig false "typePages" (TyFun (TyCon "ModuleDoc") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "typePages" ((PCon "ModuleDoc" (PVar "kind") (PVar "moduleName") PWild (PVar "entries") PWild)) (EBlock (DoLet false false (PVar "declared") (EApp (EVar "S.fromList") (EApp (EApp (EVar "map") (EVar "entryName")) (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EBinOp "||" (EBinOp "==" (EVar "kind") (EVar "PreludePage")) (EApp (EVar "isTypeDecl") (EVar "e"))))) (EVar "entries"))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "anchor"))) (ETuple (EVar "name") (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "moduleName"))) (ELit (LString ".md#"))) (EApp (EVar "$core.display") (EVar "anchor"))) (ELit (LString ""))) (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "declared")))))) (EApp (EVar "M.entries") (EApp (EApp (EVar "typeAnchors") (EVar "moduleName")) (EVar "entries")))))))
(DTypeSig false "isTypeDecl" (TyFun (TyCon "DocEntry") (TyCon "Bool")))
(DFunDef false "isTypeDecl" ((PCon "DocEntry" PWild PWild PWild PWild (PCon "KTypeDecl") PWild)) (EVar "True"))
(DFunDef false "isTypeDecl" (PWild) (EVar "False"))
(DTypeSig false "implHomes" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "String"))))
(DFunDef false "implHomes" ((PVar "mds")) (ELetGroup ((lgb "homesOf" (clause ((PCon "ModuleDoc" PWild (PVar "moduleName") PWild (PVar "entries") PWild)) (EApp (EApp (EVar "map") (ELam ((PCon "DocEntry" (PVar "name") PWild PWild PWild PWild (PVar "line"))) (ETuple (ETuple (EVar "name") (EVar "line")) (EVar "moduleName")))) (EApp (EApp (EVar "filter") (EVar "isImpl")) (EVar "entries")))))) (EApp (EVar "M.fromList") (EApp (EApp (EVar "flatMap") (EVar "homesOf")) (EVar "mds")))))
(DTypeSig true "implPageNames" (TyFun (TyCon "ModuleDoc") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "implPageNames" ((PCon "ModuleDoc" PWild PWild PWild (PVar "entries") PWild)) (ELetGroup ((lgb "pageName" (clause ((PCon "DocEntry" PWild PWild PWild PWild (PCon "KImplOn" (PCon "Some" (PVar "head"))) PWild)) (EApp (EVar "Some") (EApp (EVar "toLowerAscii") (EVar "head")))) (clause (PWild) (EVar "None")))) (EApp (EApp (EVar "filterMap") (EVar "pageName")) (EVar "entries"))))
(DTypeSig false "typesLine" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "typesLine" ((PVar "typeAt") (PVar "name") (PVar "sig")) (EBlock (DoLet false true (PVar "linked") (ELam ((PVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "target")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`]("))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ")"))))) (EApp (EVar "typeAt") (EVar "n"))))) (DoExpr (EMatch (EApp (EApp (EVar "filterMap") (EVar "linked")) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "name")))) (EApp (EVar "typeNames") (EVar "sig")))) (arm (PList) () (ELit (LString ""))) (arm (PVar "links") () (EBinOp "++" (EBinOp "++" (ELit (LString "\nTypes: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "links")))) (ELit (LString "\n"))))))))
(DTypeSig false "typeNames" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "typeNames" ((PVar "sig")) (EBlock (DoLet false false (PVar "constructors") (EApp (EVar "S.fromList") (EApp (EVar "constructorNames") (EVar "sig")))) (DoLet false false (PVar "bare") (EIf (EApp (EVar "isEmpty") (EVar "constructors")) (EVar "sig") (EApp (EApp (EApp (EVar "replaceAll") (EVar "newtypeCtorRe")) (ELit (LString ""))) (EApp (EApp (EApp (EVar "replaceAll") (EVar "constructorRe")) (ELit (LString ""))) (EVar "sig"))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "findAll") (EVar "typeNameRe")) (EApp (EApp (EApp (EVar "replaceAll") (EVar "notTypesRe")) (ELit (LString ""))) (EVar "bare"))) (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "text")))) (EVar "unique")))))
(DTypeSig false "typeNameRe" (TyCon "Regex"))
(DFunDef false "typeNameRe" () (EApp (EVar "compileOrPanic") (ELit (LString "\\b[A-Z][A-Za-z0-9_']*"))))
(DTypeSig false "notTypesRe" (TyCon "Regex"))
(DFunDef false "notTypesRe" () (EApp (EVar "compileOrPanic") (ELit (LString "\"[^\"]*\"|<[^<>]*>|@[A-Za-z]+"))))
(DTypeSig false "sourceLine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "sourceLine" (PWild (PCon "None")) (ELit (LString "")))
(DFunDef false "sourceLine" ((PVar "name") (PCon "Some" (PVar "href"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\n[Source of `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`]("))) (EApp (EVar "$core.display") (EVar "href"))) (ELit (LString ")\n"))))
(DTypeSig false "instancesOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "DocEntry")))))
(DFunDef false "instancesOf" ((PVar "tyName") (PVar "entries")) (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EApp (EApp (EVar "implHeadIs") (EVar "tyName")) (EVar "e")))) (EVar "entries")))
(DTypeSig false "implHeadIs" (TyFun (TyCon "String") (TyFun (TyCon "DocEntry") (TyCon "Bool"))))
(DFunDef false "implHeadIs" ((PVar "tyName") (PCon "DocEntry" PWild PWild PWild PWild (PCon "KImplOn" (PCon "Some" (PVar "hd"))) PWild)) (EBinOp "==" (EVar "hd") (EVar "tyName")))
(DFunDef false "implHeadIs" (PWild PWild) (EVar "False"))
(DTypeSig false "instanceLine" (TyFun (TyCon "AnchorTable") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyCon "String"))))
(DFunDef false "instanceLine" (PWild (PList)) (ELit (LString "")))
(DFunDef false "instanceLine" ((PVar "tbl") (PVar "impls")) (EBinOp "++" (EBinOp "++" (ELit (LString "\nInstances: ")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EApp (EVar "instanceRef") (EVar "tbl"))) (EVar "impls")))) (ELit (LString "\n"))))
(DTypeSig false "instanceRef" (TyFun (TyCon "AnchorTable") (TyFun (TyCon "DocEntry") (TyCon "String"))))
(DFunDef false "instanceRef" ((PVar "tbl") (PVar "e")) (EMatch (EVar "e") (arm (PCon "DocEntry" (PVar "name") PWild PWild (PVar "doc") PWild PWild) () (EBlock (DoLet false false (PVar "iface") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "instanceIface") (EVar "name"))) (ELit (LString "`")))) (DoExpr (EIf (EBinOp "==" (EVar "doc") (ELit (LString ""))) (EVar "iface") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "](#"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "anchorOf") (EVar "tbl")) (EVar "e")))) (ELit (LString ")")))))))))
(DTypeSig false "renderInstancesSection" (TyFun (TyCon "Links") (TyFun (TyCon "AnchorTable") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyCon "String")))))
(DFunDef false "renderInstancesSection" ((PVar "links") (PVar "tbl") (PVar "entries")) (EBlock (DoLet false false (PVar "listed") (EApp (EApp (EVar "filter") (EVar "isListedImpl")) (EVar "entries"))) (DoLet false false (PVar "orphans") (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "hasTypeEntry") (EVar "entries")) (EVar "e"))))) (EVar "listed"))) (DoLet false false (PVar "keys") (EApp (EVar "unique") (EApp (EApp (EVar "map") (EVar "instanceKey")) (EVar "orphans")))) (DoLet false false (PVar "bullets") (EMatch (EVar "keys") (arm (PList) () (ELit (LString ""))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "orphanLine") (EVar "tbl")) (EVar "orphans"))) (EVar "keys"))))) (ELit (LString "\n\n")))))) (DoLet false false (PVar "documented") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "renderEntry") (EVar "True")) (EVar "links")) (EVar "tbl")) (EVar "entries"))) (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EBinOp "/=" (EApp (EVar "entryDoc") (EVar "e")) (ELit (LString ""))))) (EVar "listed"))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "bullets") (ELit (LString ""))) (EBinOp "==" (EVar "documented") (ELit (LString "")))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "## Instances\n\n")) (EApp (EVar "$core.display") (EVar "bullets"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "documented"))) (ELit (LString "")))))))
(DTypeSig false "orphanLine" (TyFun (TyCon "AnchorTable") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "orphanLine" ((PVar "tbl") (PVar "orphans") (PVar "key")) (EBlock (DoLet false false (PVar "mine") (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "instanceKey") (EVar "e")) (EVar "key")))) (EVar "orphans"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "- `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EApp (EVar "instanceRef") (EVar "tbl"))) (EVar "mine"))))) (ELit (LString ""))))))
(DTypeSig false "hasTypeEntry" (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyFun (TyCon "DocEntry") (TyCon "Bool"))))
(DFunDef false "hasTypeEntry" ((PVar "entries") (PCon "DocEntry" PWild PWild PWild PWild (PCon "KImplOn" (PCon "Some" (PVar "hd"))) PWild)) (EApp (EApp (EVar "any") (ELam ((PVar "e")) (EApp (EApp (EVar "isTypeNamed") (EVar "hd")) (EVar "e")))) (EVar "entries")))
(DFunDef false "hasTypeEntry" (PWild PWild) (EVar "False"))
(DTypeSig false "isTypeNamed" (TyFun (TyCon "String") (TyFun (TyCon "DocEntry") (TyCon "Bool"))))
(DFunDef false "isTypeNamed" ((PVar "n") (PCon "DocEntry" (PVar "name") PWild PWild PWild (PCon "KTypeDecl") PWild)) (EBinOp "==" (EVar "name") (EVar "n")))
(DFunDef false "isTypeNamed" (PWild PWild) (EVar "False"))
(DTypeSig false "entryDoc" (TyFun (TyCon "DocEntry") (TyCon "String")))
(DFunDef false "entryDoc" ((PCon "DocEntry" PWild PWild PWild (PVar "doc") PWild PWild)) (EVar "doc"))
(DTypeSig true "runDoc" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "runDoc" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "src") (PVar "filename") (PVar "roots")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "computeModuleDoc") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "src")) (EVar "filename")) (EVar "roots")) (arm (PVar "md") () (EApp (EVar "renderModulePage") (EVar "md")))))
(DData Public "ModuleDoc" () ((variant "ModuleDoc" (ConPos (TyCon "PageKind") (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "String"))))) ())
(DTypeSig true "mdName" (TyFun (TyCon "ModuleDoc") (TyCon "String")))
(DFunDef false "mdName" ((PCon "ModuleDoc" PWild (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig false "docOnlyExcluded" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "docOnlyExcluded" () (EListLit (ELit (LString "__fallthrough__")) (ELit (LString "__setRef__")) (ELit (LString "setRef")) (ELit (LString "assertSnapshot")) (ELit (LString "indexError")) (ELit (LString "indexErrorAt")) (ELit (LString "sliceError")) (ELit (LString "debugStringLit")) (ELit (LString "debugCharLit")) (ELit (LString "buildFingerprint")) (ELit (LString "buildCommit")) (ELit (LString "buildDate"))))
(DTypeSig false "dropInternalExterns" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "DocEntry")))))
(DFunDef false "dropInternalExterns" ((PCon "False") (PVar "entries")) (EVar "entries"))
(DFunDef false "dropInternalExterns" ((PCon "True") (PVar "entries")) (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EVar "isInternalExtern") (EVar "e"))))) (EVar "entries")))
(DTypeSig false "isInternalExtern" (TyFun (TyCon "DocEntry") (TyCon "Bool")))
(DFunDef false "isInternalExtern" ((PCon "DocEntry" (PVar "name") PWild PWild PWild PWild PWild)) (EBinOp "||" (EApp (EApp (EVar "elem") (EVar "name")) (EVar "internalExterns")) (EApp (EApp (EVar "elem") (EVar "name")) (EVar "docOnlyExcluded"))))
(DTypeSig false "docModuleName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "docModuleName" ((PVar "roots") (PVar "filename")) (EMatch (EApp (EVar "reverseL") (EVar "roots")) (arm (PCons (PVar "stdlibDir") PWild) () (EBlock (DoLet false false (PVar "dir") (EApp (EVar "canonicalOrSelf") (EVar "stdlibDir"))) (DoLet false false (PVar "path") (EApp (EVar "canonicalOrSelf") (EVar "filename"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EBinOp "++" (EVar "dir") (ELit (LString "/")))) (EVar "path")) (EApp (EApp (EApp (EVar "canonicalPathId") (EListLit)) (EListLit (EVar "dir"))) (EVar "path")) (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "filename"))))))) (arm (PList) () (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "filename"))))))
(DTypeSig true "docParseError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "docParseError" ((PVar "path") (PVar "src")) (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Ok" PWild) () (EVar "None")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorLine") (EVar "e")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorCol") (EVar "e")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorMessage") (EVar "e")))) (ELit (LString "")))))))
(DTypeSig true "computeModuleDoc" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ModuleDoc"))))))))
(DFunDef false "computeModuleDoc" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "src") (PVar "filename") (PVar "roots")) (EBlock (DoLet false false (PVar "parsed") (EApp (EVar "parseWithPositions") (EVar "src"))) (DoLet false false (PVar "rawDecls") (EApp (EVar "fst") (EVar "parsed"))) (DoLet false false (PVar "positions") (EApp (EVar "positionsDecls") (EApp (EVar "snd") (EVar "parsed")))) (DoLet false false (PVar "comments") (EApp (EVar "collectComments") (EVar "src"))) (DoLet false false (PVar "schemes") (EApp (EApp (EApp (EApp (EApp (EVar "docSchemesFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "filename")) (EVar "roots")) (EVar "rawDecls"))) (DoLet false false (PVar "origins") (EApp (EApp (EApp (EApp (EVar "originTable") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "roots")) (EVar "rawDecls"))) (DoLet false false (PVar "moduleName") (EApp (EApp (EVar "docModuleName") (EVar "roots")) (EVar "filename"))) (DoLet false false (PVar "tbl") (EApp (EVar "buildCommentTbl") (EVar "comments"))) (DoLet false false (PVar "header") (EApp (EApp (EVar "moduleHeaderFrom") (EApp (EApp (EVar "firstDeclLine") (EVar "rawDecls")) (EVar "positions"))) (EVar "tbl"))) (DoLet false false (PVar "kind") (EApp (EApp (EVar "pageKindOf") (EVar "roots")) (EVar "filename"))) (DoLet false false (PVar "primitiveLayer") (EBinOp "==" (EVar "kind") (EVar "PrimitivePage"))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "dropInternalExterns") (EVar "primitiveLayer")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "extractEntries") (EVar "primitiveLayer")) (EVar "rawDecls")) (EVar "positions")) (EVar "schemes")) (EVar "origins")) (EVar "comments")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "ModuleDoc") (EVar "kind")) (EVar "moduleName")) (EVar "header")) (EApp (EApp (EVar "reexportsLast") (EApp (EApp (EVar "reexportLines") (EVar "rawDecls")) (EVar "positions"))) (EApp (EApp (EVar "insertSections") (EApp (EVar "sectionsFrom") (EVar "tbl"))) (EVar "entries")))) (EApp (EApp (EVar "flatMap") (EVar "declaredTypeName")) (EVar "rawDecls"))))))
(DTypeSig false "renderModulePage" (TyFun (TyCon "ModuleDoc") (TyCon "String")))
(DFunDef false "renderModulePage" ((PAs "md" (PCon "ModuleDoc" PWild (PVar "name") PWild (PVar "entries") PWild))) (EApp (EApp (EVar "renderPageWith") (EApp (EApp (EVar "ownLinks") (EVar "name")) (EVar "entries"))) (EVar "md")))
(DTypeSig false "renderPageWith" (TyFun (TyCon "Links") (TyFun (TyCon "ModuleDoc") (TyCon "String"))))
(DFunDef false "renderPageWith" ((PVar "links") (PCon "ModuleDoc" (PVar "kind") (PVar "name") (PVar "header") (PVar "entries") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "renderMarkdown") (EVar "links")) (EVar "kind")) (EVar "name")) (EVar "header")) (EVar "entries")))
(DTypeSig true "renderLibrary" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "renderLibrary" ((PVar "written")) (EBlock (DoLet false false (PVar "mds") (EApp (EVar "rebucketLibraryImpls") (EVar "written"))) (DoLet false false (PVar "types") (EApp (EVar "libraryTypes") (EVar "mds"))) (DoLet false false (PVar "homes") (EApp (EVar "implHomes") (EVar "written"))) (DoLet false false (PVar "implementors") (EApp (EVar "libraryImplementors") (EVar "written"))) (DoLet false true (PVar "page") (ELam ((PVar "md")) (EBlock (DoLet false false (PVar "links") (EApp (EApp (EApp (EApp (EVar "libraryLinks") (EVar "types")) (EVar "homes")) (EVar "implementors")) (EVar "md"))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "mdName") (EVar "md")))) (ELit (LString ".md"))) (EApp (EApp (EVar "renderPageWith") (EVar "links")) (EVar "md"))))))) (DoLet false false (PVar "names") (EMatch (EApp (EVar "indexGroups") (EVar "mds")) (arm (PList) () (EListLit)) (arm PWild () (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "namesPage"))) (ELit (LString ".md"))) (EApp (EVar "renderNames") (EVar "mds"))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "page")) (EVar "mds")) (EVar "names")) (EListLit (ETuple (ELit (LString "index.md")) (EApp (EVar "renderIndex") (EVar "mds"))) (ETuple (ELit (LString "inventory.json")) (EApp (EVar "renderInventory") (EVar "mds"))))))))
(DTypeSig false "rebucketLibraryImpls" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyApp (TyCon "List") (TyCon "ModuleDoc"))))
(DFunDef false "rebucketLibraryImpls" ((PVar "mds")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "flatMap") (EVar "typeOwnersOf")) (EVar "mds"))) (DoLet false false (PVar "mentions") (EApp (EApp (EVar "map") (EVar "moduleMentionIndex")) (EVar "mds"))) (DoLet false false (PVar "moved") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "movedFrom") (EVar "owners")) (EVar "mentions"))) (EVar "mds"))) (DoExpr (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "rebucketOne") (EVar "owners")) (EVar "mentions")) (EVar "moved"))) (EVar "mds")))))
(DTypeSig false "typeOwnersOf" (TyFun (TyCon "ModuleDoc") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "typeOwnersOf" ((PCon "ModuleDoc" PWild (PVar "n") PWild PWild (PVar "tyNames"))) (EApp (EApp (EVar "map") (ELam ((PVar "t")) (ETuple (EVar "t") (EVar "n")))) (EVar "tyNames")))
(DTypeSig false "moduleMentionIndex" (TyFun (TyCon "ModuleDoc") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "moduleMentionIndex" ((PCon "ModuleDoc" PWild (PVar "n") PWild (PVar "es") PWild)) (ETuple (EVar "n") (EApp (EApp (EVar "map") (EVar "entrySigOf")) (EVar "es"))))
(DTypeSig false "entrySigOf" (TyFun (TyCon "DocEntry") (TyCon "String")))
(DFunDef false "entrySigOf" ((PCon "DocEntry" PWild (PVar "sig") PWild PWild PWild PWild)) (EVar "sig"))
(DTypeSig false "ownerOfType" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "ownerOfType" ((PVar "owners") (PVar "mentions") (PVar "tyName")) (EMatch (EApp (EApp (EVar "lookup") (EVar "tyName")) (EVar "owners")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "Some") (EVar "m"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "lowered") (EApp (EVar "toLowerAscii") (EVar "tyName"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "lowered")) (EVar "mentions"))) (ELam ((PVar "sigs")) (EIf (EApp (EApp (EVar "any") (EApp (EVar "mentionsToken") (EVar "tyName"))) (EVar "sigs")) (EApp (EVar "Some") (EVar "lowered")) (EVar "None")))))))))
(DTypeSig false "mentionsToken" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "mentionsToken" ((PVar "needle") (PVar "hay")) (EApp (EApp (EVar "isMatch") (EApp (EVar "compileOrPanic") (EBinOp "++" (EBinOp "++" (ELit (LString "(?:^|[^A-Za-z0-9_'])")) (EApp (EVar "escape") (EVar "needle"))) (ELit (LString "(?:$|[^A-Za-z0-9_'])"))))) (EVar "hay")))
(DTypeSig false "entryTarget" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyCon "DocEntry") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "entryTarget" ((PVar "owners") (PVar "mentions") (PVar "here") (PCon "DocEntry" PWild PWild PWild PWild (PCon "KImplOn" (PCon "Some" (PVar "hd"))) PWild)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "ownerOfType") (EVar "owners")) (EVar "mentions")) (EVar "hd"))) (ELam ((PVar "m")) (EIf (EBinOp "==" (EVar "m") (EVar "here")) (EVar "None") (EApp (EVar "Some") (EVar "m"))))))
(DFunDef false "entryTarget" (PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "movedFrom" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "ModuleDoc") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry")))))))
(DFunDef false "movedFrom" ((PVar "owners") (PVar "mentions") (PCon "ModuleDoc" PWild (PVar "here") PWild (PVar "es") PWild)) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "movedEntry") (EVar "owners")) (EVar "mentions")) (EVar "here"))) (EVar "es")))
(DTypeSig false "movedEntry" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyCon "DocEntry") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry"))))))))
(DFunDef false "movedEntry" ((PVar "owners") (PVar "mentions") (PVar "here") (PVar "e")) (EMatch (EApp (EApp (EApp (EApp (EVar "entryTarget") (EVar "owners")) (EVar "mentions")) (EVar "here")) (EVar "e")) (arm (PCon "Some" (PVar "m")) () (EListLit (ETuple (EVar "m") (EVar "e")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "rebucketOne" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry"))) (TyFun (TyCon "ModuleDoc") (TyCon "ModuleDoc"))))))
(DFunDef false "rebucketOne" ((PVar "owners") (PVar "mentions") (PVar "moved") (PCon "ModuleDoc" (PVar "kind") (PVar "here") (PVar "header") (PVar "es") (PVar "tyNames"))) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EApp (EVar "isNoneDoc") (EApp (EApp (EApp (EApp (EVar "entryTarget") (EVar "owners")) (EVar "mentions")) (EVar "here")) (EVar "e"))))) (EVar "es"))) (DoLet false false (PVar "incoming") (EApp (EApp (EVar "flatMap") (EApp (EVar "takeForModule") (EVar "here"))) (EVar "moved"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "ModuleDoc") (EVar "kind")) (EVar "here")) (EVar "header")) (EBinOp "++" (EVar "kept") (EVar "incoming"))) (EVar "tyNames")))))
(DTypeSig false "takeForModule" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "DocEntry")))))
(DFunDef false "takeForModule" ((PVar "here") (PTuple (PVar "m") (PVar "e"))) (EIf (EBinOp "==" (EVar "m") (EVar "here")) (EListLit (EVar "e")) (EListLit)))
(DTypeSig false "isNoneDoc" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isNoneDoc" ((PCon "None")) (EVar "True"))
(DFunDef false "isNoneDoc" (PWild) (EVar "False"))
(DTypeSig false "nonSlugRunRe" (TyCon "Regex"))
(DFunDef false "nonSlugRunRe" () (EApp (EVar "compileOrPanic") (ELit (LString "[^a-z0-9_-]+"))))
(DTypeSig false "slugifyAnchor" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "slugifyAnchor" ((PVar "name")) (EApp (EVar "stringTrimDashes") (EApp (EApp (EApp (EVar "replaceAll") (EVar "nonSlugRunRe")) (ELit (LString "-"))) (EApp (EVar "toLowerAscii") (EVar "name")))))
(DTypeAlias false "AnchorTable" () (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "String") (TyCon "String"))))
(DTypeSig false "entryTag" (TyFun (TyCon "DocEntry") (TyCon "String")))
(DFunDef false "entryTag" ((PVar "e")) (EIf (EApp (EVar "isSection") (EVar "e")) (ELit (LString "s")) (EIf (EApp (EVar "isImpl") (EVar "e")) (ELit (LString "i")) (EIf (EVar "otherwise") (ELit (LString "p")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "pageAnchors" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyCon "AnchorTable"))))
(DFunDef false "pageAnchors" ((PVar "moduleName") (PVar "entries")) (EBlock (DoLet false false (PVar "listed") (EApp (EApp (EVar "filter") (EVar "isListedImpl")) (EVar "entries"))) (DoLet false false (PVar "orphans") (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "hasTypeEntry") (EVar "entries")) (EVar "e"))))) (EVar "listed"))) (DoLet false false (PVar "documented") (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EBinOp "/=" (EApp (EVar "entryDoc") (EVar "e")) (ELit (LString ""))))) (EVar "listed"))) (DoLet false false (PVar "main") (EApp (EVar "mainRun") (EVar "entries"))) (DoLet false false (PVar "hasInstances") (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isNilDoc") (EVar "orphans"))) (EApp (EVar "not") (EApp (EVar "isNilDoc") (EVar "documented"))))) (DoLet false false (PVar "instHead") (EIf (EVar "hasInstances") (EListLit (ETuple (ELit (LString "Instances")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (ELit (LString "h")))) (EListLit))) (DoLet false false (PVar "rows") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (EVar "moduleName") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (ELit (LString "h")))) (EApp (EApp (EVar "map") (EVar "entryRow")) (EVar "main"))) (EVar "instHead")) (EApp (EApp (EVar "map") (EVar "entryRow")) (EVar "documented")))) (DoExpr (EApp (EApp (EVar "assignAnchors") (EListLit)) (EVar "rows")))))
(DTypeSig false "isNilDoc" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "isNilDoc" ((PList)) (EVar "True"))
(DFunDef false "isNilDoc" (PWild) (EVar "False"))
(DTypeSig false "entryRow" (TyFun (TyCon "DocEntry") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "String"))))
(DFunDef false "entryRow" ((PVar "e")) (EMatch (EVar "e") (arm (PCon "DocEntry" (PVar "name") PWild PWild PWild PWild (PVar "line")) () (ETuple (EVar "name") (EVar "line") (EApp (EVar "entryTag") (EVar "e"))))))
(DTypeSig false "assignAnchors" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "String"))) (TyCon "AnchorTable"))))
(DFunDef false "assignAnchors" (PWild (PList)) (EListLit))
(DFunDef false "assignAnchors" ((PVar "used") (PCons (PTuple (PVar "name") (PVar "line") (PVar "tag")) (PVar "rest"))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "freshAnchor") (EVar "used")) (EApp (EVar "slugifyAnchor") (EVar "name"))) (ELit (LInt 0)))) (DoExpr (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EVar "tag") (EVar "a")) (EApp (EApp (EVar "assignAnchors") (EBinOp "::" (EVar "a") (EVar "used"))) (EVar "rest"))))))
(DTypeSig false "freshAnchor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "freshAnchor" ((PVar "used") (PVar "base") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "n")) (EBlock (DoLet false false (PVar "cand") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EVar "base") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "cand")))) (EVar "used")) (EApp (EVar "go") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "cand"))))))) (EApp (EVar "go") (EVar "start"))))
(DTypeSig false "anchorOf" (TyFun (TyCon "AnchorTable") (TyFun (TyCon "DocEntry") (TyCon "String"))))
(DFunDef false "anchorOf" ((PVar "tbl") (PVar "e")) (EMatch (EVar "e") (arm (PCon "DocEntry" (PVar "name") PWild PWild PWild PWild (PVar "line")) () (EApp (EApp (EApp (EApp (EVar "lookupAnchor") (EVar "tbl")) (EVar "name")) (EVar "line")) (EApp (EVar "entryTag") (EVar "e"))))))
(DTypeSig false "lookupAnchor" (TyFun (TyCon "AnchorTable") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "lookupAnchor" ((PVar "xs0") (PVar "name") (PVar "line") (PVar "tag")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "slugifyAnchor") (EVar "name"))) (clause ((PCons (PTuple (PVar "n") (PVar "l") (PVar "t") (PVar "a")) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "name")) (EBinOp "==" (EVar "l") (EVar "line"))) (EBinOp "==" (EVar "t") (EVar "tag"))) (EVar "a") (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "stringTrimDashes" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stringTrimDashes" ((PVar "s")) (EApp (EVar "stringTrimDashEnd") (EApp (EVar "stringTrimDashStart") (EVar "s"))))
(DTypeSig false "stringTrimDashStart" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stringTrimDashStart" ((PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "s")) (EApp (EVar "stringTrimDashStart") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "dlen") (EVar "s"))) (EVar "s"))) (EVar "s")))
(DTypeSig false "stringTrimDashEnd" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stringTrimDashEnd" ((PVar "s")) (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "dlen") (EVar "s")) (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EApp (EVar "dlen") (EVar "s")) (ELit (LInt 1)))) (EApp (EVar "dlen") (EVar "s"))) (EVar "s")) (ELit (LString "-")))) (EApp (EVar "stringTrimDashEnd") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "dlen") (EVar "s")) (ELit (LInt 1)))) (EVar "s"))) (EVar "s")))
(DTypeSig false "renderInventory" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyCon "String")))
(DFunDef false "renderInventory" ((PVar "mds")) (EBinOp "++" (EBinOp "++" (ELit (LString "[\n")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ",\n"))) (EApp (EApp (EVar "map") (EVar "render")) (EApp (EApp (EVar "flatMap") (EVar "inventoryEntriesFor")) (EVar "mds")))))) (ELit (LString "\n]\n"))))
(DTypeSig false "inventoryEntriesFor" (TyFun (TyCon "ModuleDoc") (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "inventoryEntriesFor" ((PCon "ModuleDoc" (PVar "kind") (PVar "moduleName") PWild (PVar "entries") PWild)) (EBlock (DoLet false false (PVar "tbl") (EApp (EApp (EVar "pageAnchors") (EVar "moduleName")) (EVar "entries"))) (DoLet false false (PVar "exported") (EApp (EVar "S.fromList") (EApp (EApp (EVar "flatMap") (EVar "exportedNames")) (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isSection") (EVar "e"))) (EApp (EVar "not") (EApp (EVar "isImpl") (EVar "e")))))) (EVar "entries"))))) (DoLet false false (PVar "held") (EApp (EApp (EApp (EVar "heldAliases") (EVar "kind")) (EVar "moduleName")) (EVar "exported"))) (DoLet false false (PVar "headed") (EApp (EVar "headedNames") (EVar "entries"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EIf (EApp (EVar "isSection") (EVar "e")) (EListLit) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "inventoryJson") (EVar "moduleName")) (EApp (EApp (EApp (EVar "inventoryAnchor") (EVar "tbl")) (EVar "entries")) (EVar "e"))) (EVar "held"))) (EApp (EApp (EVar "inventoryRows") (EVar "headed")) (EVar "e")))))) (EVar "entries")))))
(DData Private "InventoryRow" () ((variant "InventoryRow" (ConNamed (field "name" (TyCon "String")) (field "kind" (TyCon "InventoryKind")) (field "signature" (TyCon "String")) (field "call" (TyCon "String")) (field "summary" (TyCon "String")) (field "doc" (TyCon "String")) (field "within" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Private "InventoryKind" () ((variant "InvValue" (ConPos)) (variant "InvType" (ConPos)) (variant "InvInterface" (ConPos)) (variant "InvMethod" (ConPos)) (variant "InvInstance" (ConPos))) ())
(DImpl true "Eq" ((TyCon "InventoryKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InvValue") (PCon "InvValue")) () (EVar "True")) (arm (PTuple (PCon "InvType") (PCon "InvType")) () (EVar "True")) (arm (PTuple (PCon "InvInterface") (PCon "InvInterface")) () (EVar "True")) (arm (PTuple (PCon "InvMethod") (PCon "InvMethod")) () (EVar "True")) (arm (PTuple (PCon "InvInstance") (PCon "InvInstance")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "inventoryKindName" (TyFun (TyCon "InventoryKind") (TyCon "String")))
(DFunDef false "inventoryKindName" ((PCon "InvValue")) (ELit (LString "value")))
(DFunDef false "inventoryKindName" ((PCon "InvType")) (ELit (LString "type")))
(DFunDef false "inventoryKindName" ((PCon "InvInterface")) (ELit (LString "interface")))
(DFunDef false "inventoryKindName" ((PCon "InvMethod")) (ELit (LString "method")))
(DFunDef false "inventoryKindName" ((PCon "InvInstance")) (ELit (LString "instance")))
(DTypeSig false "inventoryRows" (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyFun (TyCon "DocEntry") (TyApp (TyCon "List") (TyCon "InventoryRow")))))
(DFunDef false "inventoryRows" ((PVar "headed") (PAs "e" (PCon "DocEntry" (PVar "name") (PVar "sig") (PVar "head") (PVar "doc") PWild PWild))) (EBlock (DoLet false false (PVar "prose") (EApp (EVar "renderDocProse") (EVar "doc"))) (DoLet false false (PVar "own") (ERecordCreate "InventoryRow" ((fa "name" (EVar "name")) (fa "kind" (EApp (EVar "inventoryKind") (EVar "e"))) (fa "signature" (EVar "sig")) (fa "call" (EVar "head")) (fa "summary" (EApp (EVar "firstSentence") (EVar "prose"))) (fa "doc" (EVar "prose")) (fa "within" (EVar "None"))))) (DoExpr (EBinOp "::" (EVar "own") (EApp (EApp (EVar "map") (EApp (EApp (EVar "methodInventoryRow") (EVar "name")) (EVar "prose"))) (EApp (EApp (EVar "unheadedMethods") (EVar "headed")) (EVar "sig")))))))
(DTypeSig false "inventoryKind" (TyFun (TyCon "DocEntry") (TyCon "InventoryKind")))
(DFunDef false "inventoryKind" ((PCon "DocEntry" PWild PWild PWild PWild (PCon "KTypeDecl") PWild)) (EVar "InvType"))
(DFunDef false "inventoryKind" ((PCon "DocEntry" PWild PWild PWild PWild (PCon "KImplOn" PWild) PWild)) (EVar "InvInstance"))
(DFunDef false "inventoryKind" ((PCon "DocEntry" (PVar "name") (PVar "sig") PWild PWild PWild PWild)) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "interface "))) (EVar "sig")) (EVar "InvInterface") (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "type "))) (EVar "sig")) (EApp (EVar "startsCapital") (EVar "name"))) (EVar "InvType") (EIf (EVar "otherwise") (EVar "InvValue") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "startsCapital" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsCapital" ((PVar "name")) (EApp (EApp (EVar "isMatch") (EVar "capitalRe")) (EVar "name")))
(DTypeSig false "capitalRe" (TyCon "Regex"))
(DFunDef false "capitalRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^[A-Z]"))))
(DTypeSig false "methodInventoryRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "InventoryRow")))))
(DFunDef false "methodInventoryRow" ((PVar "iface") (PVar "prose") (PTuple (PVar "name") (PVar "ty"))) (EBlock (DoLet false false (PVar "naming") (EApp (EApp (EVar "find") (ELam ((PVar "s")) (EBinOp "||" (EApp (EApp (EVar "Str.contains") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`")))) (EVar "s")) (EApp (EApp (EVar "Str.contains") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ")))) (EVar "s"))))) (EApp (EVar "proseSentences") (EVar "prose")))) (DoExpr (ERecordCreate "InventoryRow" ((fa "name" (EVar "name")) (fa "kind" (EVar "InvMethod")) (fa "signature" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "")))) (fa "call" (ELit (LString ""))) (fa "summary" (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "firstSentence") (EVar "prose")))) (EVar "naming"))) (fa "doc" (ELit (LString ""))) (fa "within" (EApp (EVar "Some") (EVar "iface"))))))))
(DTypeSig false "proseSentences" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "proseSentences" ((PVar "prose")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "split") (ELit (LString "\n\n"))) (EVar "prose")) (EApp (EVar "filter") (EBinOp "<<" (EVar "not") (EApp (EVar "startsWith") (ELit (LString "```")))))) (EApp (EVar "flatMap") (EVar "sentencesOf"))))
(DTypeSig false "sentencesOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "sentencesOf" ((PLit (LString ""))) (EListLit))
(DFunDef false "sentencesOf" ((PVar "text")) (EBlock (DoLet false false (PVar "cut") (EApp (EVar "firstSentenceCut") (EVar "text"))) (DoExpr (EBinOp "::" (EApp (EVar "firstSentence") (EVar "text")) (EApp (EVar "sentencesOf") (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (EVar "cut")) (EApp (EVar "dlen") (EVar "text"))) (EVar "text"))))))))
(DTypeSig false "inventoryJson" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "InventoryRow") (TyCon "Json"))))))
(DFunDef false "inventoryJson" ((PVar "moduleName") (PVar "anchor") (PVar "held") (PVar "row")) (EBlock (DoLet false true (PVar "text") (ELam ((PVar "key")) (ELam ((PVar "value")) (EIf (EBinOp "==" (EVar "value") (ELit (LString ""))) (EListLit) (EListLit (ETuple (EVar "key") (EApp (EVar "JString") (EVar "value")))))))) (DoLet false false (PVar "parent") (EMatch (EFieldAccess (EVar "row") "within") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "iface")) () (EListLit (ETuple (ELit (LString "parent")) (EApp (EVar "JString") (EVar "iface"))))))) (DoLet false false (PVar "aliases") (EMatch (EApp (EApp (EVar "foreignNames") (EVar "held")) (EVar "row")) (arm (PList) () (EListLit)) (arm (PVar "names") () (EListLit (ETuple (ELit (LString "aliases")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "names")))))))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "module")) (EApp (EVar "JString") (EVar "moduleName"))) (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EFieldAccess (EVar "row") "name"))) (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (EApp (EVar "inventoryKindName") (EFieldAccess (EVar "row") "kind")))) (ETuple (ELit (LString "signature")) (EApp (EVar "JString") (EFieldAccess (EVar "row") "signature")))) (EApp (EApp (EVar "text") (ELit (LString "call"))) (EFieldAccess (EVar "row") "call"))) (EVar "parent")) (EApp (EApp (EVar "text") (ELit (LString "summary"))) (EFieldAccess (EVar "row") "summary"))) (EApp (EApp (EVar "text") (ELit (LString "doc"))) (EFieldAccess (EVar "row") "doc"))) (EVar "aliases")) (EListLit (ETuple (ELit (LString "page")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "moduleName"))) (ELit (LString ".md"))))) (ETuple (ELit (LString "anchor")) (EApp (EVar "JString") (EVar "anchor")))))))))
(DTypeSig false "inventoryAnchor" (TyFun (TyCon "AnchorTable") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyFun (TyCon "DocEntry") (TyCon "String")))))
(DFunDef false "inventoryAnchor" ((PVar "tbl") (PVar "entries") (PVar "e")) (EIf (EBinOp "&&" (EApp (EVar "isListedImpl") (EVar "e")) (EBinOp "==" (EApp (EVar "entryDoc") (EVar "e")) (ELit (LString "")))) (EBlock (DoLet false false (PVar "owner") (EApp (EApp (EVar "find") (EApp (EVar "isTypeNamed") (EApp (EVar "instanceKey") (EVar "e")))) (EVar "entries"))) (DoExpr (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "slugifyAnchor") (ELit (LString "Instances"))))) (EApp (EApp (EVar "map") (EApp (EVar "anchorOf") (EVar "tbl"))) (EVar "owner"))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "anchorOf") (EVar "tbl")) (EVar "e")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "exportedNames" (TyFun (TyCon "DocEntry") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exportedNames" ((PCon "DocEntry" (PVar "name") (PVar "sig") PWild PWild PWild PWild)) (EBinOp "::" (EVar "name") (EBinOp "++" (EApp (EVar "constructorNames") (EVar "sig")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "typedMethods") (EVar "sig"))))))
(DTypeSig false "constructorNames" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constructorNames" ((PVar "sig")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "data "))) (EVar "sig")) (EApp (EApp (EVar "startsWith") (ELit (LString "newtype "))) (EVar "sig"))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EFieldAccess (EVar "m") "start") (ELit (LInt 4)))) (EFieldAccess (EVar "m") "end")) (EVar "sig")))) (EApp (EApp (EVar "findAll") (EVar "constructorRe")) (EVar "sig"))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EApp (EApp (EVar "stringSlice") (EFieldAccess (EVar "m") "start")) (EFieldAccess (EVar "m") "end")) (EVar "sig"))))))) (EApp (EApp (EVar "findAll") (EVar "newtypeCtorRe")) (EVar "sig")))) (EListLit)))
(DTypeSig false "constructorRe" (TyCon "Regex"))
(DFunDef false "constructorRe" () (EApp (EVar "compileOrPanic") (ELit (LString "(?m)^  [=|] [A-Z][A-Za-z0-9_']*"))))
(DTypeSig false "newtypeCtorRe" (TyCon "Regex"))
(DFunDef false "newtypeCtorRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^newtype [^=]*= [A-Z][A-Za-z0-9_']*"))))
(DTypeSig false "heldAliases" (TyFun (TyCon "PageKind") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "heldAliases" ((PVar "kind") (PVar "moduleName") (PVar "exported")) (EBlock (DoLet false false (PVar "prelude") (EBinOp "||" (EBinOp "==" (EVar "kind") (EVar "PreludePage")) (EBinOp "==" (EVar "kind") (EVar "PrimitivePage")))) (DoLet false false (PVar "id") (EIf (EBinOp "==" (EVar "kind") (EVar "ProjectPage")) (ELit (LString "")) (EVar "moduleName"))) (DoExpr (EBinOp "|>" (EBinOp "++" (EIf (EVar "prelude") (EVar "preludeAliases") (EListLit)) (EApp (EVar "exportAliases") (EVar "id"))) (EApp (EVar "filter") (ELam ((PTuple (PVar "written") (PVar "answer"))) (EBinOp "&&" (EApp (EApp (EVar "S.has") (EVar "answer")) (EVar "exported")) (EApp (EVar "not") (EApp (EApp (EVar "S.has") (EVar "written")) (EVar "exported"))))))))))
(DTypeSig false "foreignNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "InventoryRow") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "foreignNames" ((PVar "held") (PVar "row")) (EBlock (DoLet false false (PVar "own") (EMatch (EFieldAccess (EVar "row") "kind") (arm (PCon "InvInstance") () (EListLit)) (arm (PCon "InvType") () (EBinOp "::" (EFieldAccess (EVar "row") "name") (EApp (EVar "constructorNames") (EFieldAccess (EVar "row") "signature")))) (arm PWild () (EListLit (EFieldAccess (EVar "row") "name"))))) (DoExpr (EApp (EVar "unique") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "answer"))) (EApp (EApp (EVar "elem") (EVar "answer")) (EVar "own")))) (EVar "held")))))))
(DTypeSig false "renderIndex" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyCon "String")))
(DFunDef false "renderIndex" ((PVar "mds")) (EMatch (EApp (EVar "indexGroups") (EVar "mds")) (arm (PList) () (EApp (EVar "stringConcat") (EBinOp "::" (ELit (LString "# Library Index\n\n")) (EApp (EApp (EVar "map") (EApp (EVar "renderIndexModule") (ELit (LInt 2)))) (EVar "mds"))))) (arm (PVar "groups") () (EApp (EVar "stringConcat") (EBinOp "++" (EListLit (ELit (LString "# Library Index\n\n")) (EVar "indexLead") (ELit (LString "## Modules by purpose\n\n"))) (EApp (EApp (EVar "map") (EVar "renderIndexGroup")) (EVar "groups")))))))
(DTypeSig false "namesPage" (TyCon "String"))
(DFunDef false "namesPage" () (ELit (LString "all-names")))
(DTypeSig false "renderNames" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyCon "String")))
(DFunDef false "renderNames" ((PVar "mds")) (EApp (EVar "stringConcat") (EBinOp "++" (EListLit (ELit (LString "# Names by Module\n\n")) (EVar "namesLead")) (EApp (EApp (EVar "map") (EApp (EVar "renderIndexModule") (ELit (LInt 2)))) (EVar "mds")))))
(DTypeSig false "namesLead" (TyCon "String"))
(DFunDef false "namesLead" () (ELit (LString "Each name in the library, with its type or its declaration, under the module that has it. The [library index](index.md) lists the modules by purpose.\n\n")))
(DTypeSig false "indexLead" (TyCon "String"))
(DFunDef false "indexLead" () (ELit (LString "Each module has a page, which also shows how to import it. To find a function by the job it does, start from the guide's [table of common tasks](../guide/06-working-with-data.md#how-do-i). [Names by module](all-names.md) lists every name with its type.\n\n<a id=\"names-by-module\"></a>\n\n")))
(DTypeSig false "indexGroups" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "ModuleDoc"))))))
(DFunDef false "indexGroups" ((PVar "mds")) (EBlock (DoLet false false (PVar "library") (EApp (EApp (EVar "filter") (EVar "isLibraryModule")) (EVar "mds"))) (DoLet false false (PVar "byName") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "md")) (ETuple (EApp (EVar "mdName") (EVar "md")) (EVar "md")))) (EVar "library")))) (DoLet false false (PVar "grouped") (EApp (EApp (EVar "map") (ELam ((PVar "g")) (ETuple (EFieldAccess (EVar "g") "title") (EFieldAccess (EVar "g") "note") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "m") PWild)) (EApp (EApp (EVar "M.get") (EVar "m")) (EVar "byName")))) (EFieldAccess (EVar "g") "modules"))))) (EVar "moduleGroups"))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PVar "md")) (EApp (EVar "isNone") (EApp (EVar "membersShown") (EApp (EVar "mdName") (EVar "md")))))) (EVar "library"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PTuple PWild PWild (PVar "members"))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "members"))))) (EBinOp "++" (EVar "grouped") (EListLit (ETuple (EVar "ungroupedTitle") (ELit (LString "")) (EVar "others"))))))))
(DTypeSig false "isLibraryModule" (TyFun (TyCon "ModuleDoc") (TyCon "Bool")))
(DFunDef false "isLibraryModule" ((PCon "ModuleDoc" (PVar "kind") PWild PWild PWild PWild)) (EBinOp "/=" (EVar "kind") (EVar "ProjectPage")))
(DTypeSig false "renderIndexGroup" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "ModuleDoc"))) (TyCon "String")))
(DFunDef false "renderIndexGroup" ((PTuple (PVar "title") (PVar "note") (PVar "members"))) (EBlock (DoLet false false (PVar "noteBlock") (EIf (EBinOp "==" (EVar "note") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EVar "note") (ELit (LString "\n\n"))))) (DoLet false true (PVar "row") (ELam ((PCon "ModuleDoc" PWild (PVar "name") (PVar "header") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "* [`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`]("))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".md): "))) (EApp (EVar "$core.display") (EApp (EVar "firstSentence") (EApp (EVar "renderDocProse") (EVar "header"))))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "### ")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString "\n\n"))) (EApp (EVar "$core.display") (EVar "noteBlock"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EVar "row")) (EVar "members"))))) (ELit (LString "\n\n"))))))
(DTypeSig false "renderIndexModule" (TyFun (TyCon "Int") (TyFun (TyCon "ModuleDoc") (TyCon "String"))))
(DFunDef false "renderIndexModule" ((PVar "level") (PCon "ModuleDoc" PWild (PVar "name") (PVar "header") (PVar "entries") PWild)) (EBlock (DoLet false false (PVar "head") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "Str.repeat") (EVar "level")) (ELit (LString "#"))))) (ELit (LString " [`"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`]("))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".md)\n\n")))) (DoLet false false (PVar "summary") (EApp (EVar "firstSentence") (EApp (EVar "renderDocProse") (EVar "header")))) (DoLet false false (PVar "summaryBlock") (EIf (EBinOp "==" (EVar "summary") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EVar "summary") (ELit (LString "\n\n"))))) (DoLet false false (PVar "listed") (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isImpl") (EVar "e"))) (EApp (EVar "not") (EApp (EVar "isSection") (EVar "e")))))) (EVar "entries"))) (DoLet false false (PVar "tbl") (EApp (EApp (EVar "pageAnchors") (EVar "name")) (EVar "entries"))) (DoLet false false (PVar "links") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "renderIndexLink") (EVar "name")) (EVar "tbl")) (EApp (EVar "headedNames") (EVar "entries")))) (EVar "listed")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "summaryBlock"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "links"))) (ELit (LString "\n\n"))))))
(DTypeSig false "renderIndexLink" (TyFun (TyCon "String") (TyFun (TyCon "AnchorTable") (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyFun (TyCon "DocEntry") (TyCon "String"))))))
(DFunDef false "renderIndexLink" ((PVar "moduleName") (PVar "tbl") (PVar "headed") (PVar "e")) (EMatch (EVar "e") (arm (PCon "DocEntry" (PVar "name") (PVar "sig") PWild PWild PWild PWild) () (EBlock (DoLet false false (PVar "target") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "moduleName"))) (ELit (LString ".md#"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "anchorOf") (EVar "tbl")) (EVar "e")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "- [`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`]("))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ")"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "indexSignature") (EVar "name")) (EVar "sig")))) (ELit (LString ""))) (EApp (EApp (EApp (EVar "indexMethodRows") (EVar "headed")) (EVar "target")) (EVar "sig")))))))))
(DTypeSig false "indexMethodRows" (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "indexMethodRows" ((PVar "headed") (PVar "target") (PVar "sig")) (EApp (EApp (EVar "map") (EApp (EVar "methodRow") (EVar "target"))) (EApp (EApp (EVar "unheadedMethods") (EVar "headed")) (EVar "sig"))))
(DTypeSig false "headedNames" (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "S.Set") (TyCon "String"))))
(DFunDef false "headedNames" ((PVar "entries")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "entries") (EApp (EVar "filter") (ELam ((PVar "e")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isImpl") (EVar "e"))) (EApp (EVar "not") (EApp (EVar "isSection") (EVar "e"))))))) (EApp (EVar "map") (ELam ((PCon "DocEntry" (PVar "name") PWild PWild PWild PWild PWild)) (EVar "name")))) (EVar "S.fromList")))
(DTypeSig false "unheadedMethods" (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "unheadedMethods" ((PVar "headed") (PVar "sig")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "name") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "headed"))))) (EApp (EVar "typedMethods") (EVar "sig"))))
(DTypeSig false "typedMethods" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "typedMethods" ((PVar "sig")) (EMatch (EApp (EVar "splitNl") (EVar "sig")) (arm (PCons (PVar "first") (PVar "methods")) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "interface "))) (EVar "first")))) (EBlock (DoLet false false (PVar "goal") (EApp (EVar "interfaceGoal") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 10))) (EApp (EVar "dlen") (EVar "first"))) (EVar "first")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "ty"))) (ETuple (EVar "name") (EApp (EApp (EVar "constrainedBy") (EVar "goal")) (EVar "ty"))))) (EApp (EApp (EVar "filterMap") (EVar "methodOf")) (EVar "methods")))))) (arm PWild () (EListLit))))
(DTypeSig false "methodRow" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String"))))
(DFunDef false "methodRow" ((PVar "target") (PTuple (PVar "name") (PVar "ty"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  - [`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`]("))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "): `"))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "`"))))
(DTypeSig false "methodOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "methodOf" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stringIndexOf") (ELit (LString " : "))) (EVar "line"))) (ELam ((PVar "at")) (ELet false (PVar "ty") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "at") (ELit (LInt 3)))) (EApp (EVar "dlen") (EVar "line"))) (EVar "line")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "  "))) (EVar "line")) (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EVar "at")) (EVar "line")) (EApp (EApp (EVar "optionOr") (EVar "ty")) (EApp (EApp (EVar "stripSuffix") (EVar "defaultNote")) (EVar "ty"))))) (EVar "None"))))))
(DTypeSig false "constrainedBy" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "constrainedBy" ((PVar "goal") (PVar "ty")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString " => "))) (EVar "ty")) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "")))) (arm (PCon "Some" (PVar "at")) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "at")) (EVar "ty"))) (DoLet false false (PVar "bare") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "("))) (EVar "own")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EBinOp "-" (EApp (EVar "dlen") (EVar "own")) (ELit (LInt 1)))) (EVar "own")) (EVar "own"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "bare"))) (ELit (LString ") => "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "at") (ELit (LInt 4)))) (EApp (EVar "dlen") (EVar "ty"))) (EVar "ty")))) (ELit (LString ""))))))))
(DTypeSig false "interfaceGoal" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "interfaceGoal" ((PVar "head")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "goalWords") (ELit (LInt 0))) (EApp (EApp (EVar "split") (ELit (LString " "))) (EVar "head")))))
(DTypeSig false "goalWords" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "goalWords" (PWild (PList)) (EListLit))
(DFunDef false "goalWords" ((PVar "depth") (PCons (PVar "word") (PVar "rest"))) (EBlock (DoLet false false (PVar "after") (EBinOp "-" (EBinOp "+" (EVar "depth") (EApp (EApp (EVar "countWhere") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "("))))) (EVar "word"))) (EApp (EApp (EVar "countWhere") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar ")"))))) (EVar "word")))) (DoExpr (EIf (EBinOp ">" (EVar "depth") (ELit (LInt 0))) (EApp (EApp (EVar "goalWords") (EVar "after")) (EVar "rest")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "("))) (EVar "word")) (EBinOp "::" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "dlen") (EVar "word"))) (EVar "word")) (EApp (EApp (EVar "goalWords") (EVar "after")) (EVar "rest"))) (EBinOp "::" (EVar "word") (EApp (EApp (EVar "goalWords") (EVar "after")) (EVar "rest"))))))))
(DTypeSig false "indexSignature" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "indexSignature" ((PVar "name") (PVar "sig")) (EMatch (EApp (EVar "splitNl") (EVar "sig")) (arm (PList) () (ELit (LString ""))) (arm (PCons (PVar "first") PWild) () (EBlock (DoLet false false (PVar "own") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : ")))) (DoExpr (EIf (EBinOp "==" (EVar "first") (ELit (LString ""))) (ELit (LString "")) (EIf (EApp (EApp (EVar "startsWith") (EVar "own")) (EVar "first")) (EBinOp "++" (EBinOp "++" (ELit (LString ": `")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "dlen") (EVar "own"))) (EApp (EVar "dlen") (EVar "first"))) (EVar "first")))) (ELit (LString "`"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ": `")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "indexConstructors") (EVar "sig")))) (ELit (LString "`"))))))))))
(DTypeSig false "indexConstructors" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "indexConstructors" ((PVar "sig")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "splitNl") (EVar "sig")) (EApp (EVar "filter") (ELam ((PVar "line")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "  = "))) (EVar "line")) (EApp (EApp (EVar "startsWith") (ELit (LString "  | "))) (EVar "line")))))) (EApp (EVar "map") (EApp (EVar "Str.drop") (ELit (LInt 1))))) (EVar "stringConcat")))
(DTypeSig false "periodRe" (TyCon "Regex"))
(DFunDef false "periodRe" () (EApp (EVar "compileOrPanic") (ELit (LString "\\."))))
(DTypeSig false "newlineRe" (TyCon "Regex"))
(DFunDef false "newlineRe" () (EApp (EVar "compileOrPanic") (ELit (LString "\\n"))))
(DTypeSig false "firstSentence" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstSentence" ((PVar "prose")) (EBlock (DoLet false false (PVar "cut") (EApp (EVar "firstSentenceCut") (EVar "prose"))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EVar "splitNl") (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "cut")) (EVar "prose"))))))))
(DTypeSig false "firstSentenceCut" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "firstSentenceCut" ((PVar "prose")) (EMatch (EApp (EApp (EVar "sentenceEndAt") (EVar "prose")) (EApp (EApp (EVar "findAll") (EVar "periodRe")) (EVar "prose"))) (arm (PCon "Some" (PVar "cut")) () (EVar "cut")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "findMatch") (EVar "newlineRe")) (EVar "prose")) (arm (PCon "Some" (PVar "m")) () (EFieldAccess (EVar "m") "start")) (arm (PCon "None") () (EApp (EVar "dlen") (EVar "prose")))))))
(DTypeSig false "sentenceEndAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Match")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "sentenceEndAt" ((PVar "prose") (PVar "matches")) (EApp (EApp (EVar "findMap") (EApp (EVar "sentenceEnd") (EVar "prose"))) (EVar "matches")))
(DTypeSig false "sentenceEnd" (TyFun (TyCon "String") (TyFun (TyCon "Match") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "sentenceEnd" ((PVar "prose") (PVar "m")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp ">=" (EFieldAccess (EVar "m") "end") (EApp (EVar "dlen") (EVar "prose"))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EFieldAccess (EVar "m") "end")) (EBinOp "+" (EFieldAccess (EVar "m") "end") (ELit (LInt 1)))) (EVar "prose")) (ELit (LString " ")))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EFieldAccess (EVar "m") "end")) (EBinOp "+" (EFieldAccess (EVar "m") "end") (ELit (LInt 1)))) (EVar "prose")) (ELit (LString "\n")))) (EApp (EVar "Some") (EFieldAccess (EVar "m") "end")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "docSchemesFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))))
(DFunDef false "docSchemesFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "filename") (PVar "roots") (PVar "_rawUser")) (EMatch (EApp (EVar "projectEntrySchemes") (EApp (EApp (EApp (EApp (EApp (EVar "freshLoad") (ELam (PWild) (EVar "None"))) (EVar "filename")) (EVar "roots")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "loadFailureText") (EVar "filename")) (EVar "roots")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))) (DoExpr (EListLit)))) (arm (PCon "Some" (PVar "schemes")) () (EApp (EVar "pubSchemes") (EVar "schemes")))))
(DTypeSig false "loadFailureText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "loadFailureText" ((PVar "filename") (PVar "roots")) (EMatch (EApp (EApp (EApp (EVar "loadProgramFilesLocatedE") (ELam (PWild) (EVar "None"))) (EVar "filename")) (EVar "roots")) (arm (PCon "Err" (PVar "le")) () (EApp (EApp (EApp (EApp (EApp (EVar "loadErrorText") (EApp (EApp (EApp (EVar "option") (ELam (PWild PWild) (EListLit))) (EVar "judgeText")) (EApp (EVar "last") (EVar "roots")))) (EApp (EVar "last") (EVar "roots"))) (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readSource") (EVar "filename")))) (EVar "filename")) (EVar "le"))) (arm (PCon "Ok" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "medaka doc: '")) (EApp (EVar "$core.display") (EVar "filename"))) (ELit (LString "' has an unresolved import graph (missing or cyclic import) — signatures unavailable"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "collectComments" false) (mem "commentLine" false) (mem "commentText" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositions" false) (mem "parseResult" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false) (mem "DeclPos" false) (mem "positionsDecls" false) (mem "declPosLine" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "KindAnn" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "Ty" true) (mem "EffAtomTy" true) (mem "qualifierSource" false) (mem "effAtomSurface" false) (mem "binderDomainSurface" false) (mem "ctorBindersSource" false) (mem "tyParamSources" false) (mem "Constraint" true) (mem "DataVis" true) (mem "Variant" true) (mem "ConPayload" true) (mem "Field" true) (mem "IfaceMethod" true) (mem "ifaceMethodName" false) (mem "Require" true) (mem "LetBind" true) (mem "Pat" true) (mem "UsePath" true) (mem "UseMember" true) (mem "useMemberLocal" false) (mem "DeriveRef" false) (mem "deriveRefName" false) (mem "authTermsSurface" false))))
(DUse false (UseGroup ("support" "foreign_names") ((mem "exportAliases" false) (mem "preludeAliases" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" true) (mem "ppScheme" false))))
(DUse false (UseGroup ("types" "publish") ((mem "pubSchemes" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "internalExterns" false))))
(DUse false (UseGroup ("support" "util") ((mem "zipL" false) (mem "joinWith" false) (mem "preludeModuleId" false) (mem "reverseL" false) (mem "escStr" false) (mem "splitNl" false) (mem "lookupAssoc" false) (mem "startsWith" false) (mem "dedupBy" false))))
(DUse false (UseGroup ("support" "path") ((mem "baseOf" false) (mem "chopExt" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("driver" "judge_text") ((mem "judgeText" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "projectEntrySchemes" false) (mem "freshLoad" false) (mem "loadErrorText" false))))
(DUse false (UseGroup ("driver" "module_mint") ((mem "canonicalPathId" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesLocatedE" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readSource" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "stdlibHolds" false))))
(DUse false (UseGroup ("tools" "doc_groups") ((mem "ModuleGroup" true) (mem "importNotes" false) (mem "isSupport" false) (mem "membersShown" false) (mem "moduleGroups" false) (mem "ungroupedTitle" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "dataDerivers" false) (mem "newtypeDerivers" false) (mem "typeKindedParams" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "render" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "last" false) (mem "lookup" false) (mem "partition" false) (mem "take" false) (mem "unique" false) (mem "zip" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("string") ((mem "countWhere" false) (mem "split" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "toLowerAscii" false) (mem "trimAscii" false) (mem "trimRight" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "Match" false) (mem "compileOrPanic" false) (mem "isMatch" false) (mem "replaceAll" false) (mem "escape" false) (mem "find" false "findMatch") (mem "findAll" false))))
(DTypeSig true "docHelpText" (TyCon "String"))
(DFunDef false "docHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka doc — Generate Markdown documentation for a file or module library\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka doc <file.mdk>\n")) (ELit (LString "  medaka doc --out DIR <file.mdk> [<file.mdk> ...]\n")) (ELit (LString "  medaka doc --check [--except FILE] <file.mdk> [<file.mdk> ...]\n")) (ELit (LString "\n")) (ELit (LString "Single-file mode prints Markdown for every PUBLIC declaration (with\n")) (ELit (LString "inferred type schemes) in <file.mdk> to stdout.\n")) (ELit (LString "\n")) (ELit (LString "Library mode (--out DIR) writes one Markdown page per module, an\n")) (ELit (LString "index.md linking them (the standard library's names are on all-names.md),\n")) (ELit (LString "and an inventory.json (every name with its kind, signature,\n")) (ELit (LString "documentation and page) into DIR.\n")) (ELit (LString "\n")) (ELit (LString "Check mode (--check) writes nothing. It reads the page of each module of\n")) (ELit (LString "the standard library given and reports, with exit 1, every name its prose\n")) (ELit (LString "has in backticks that the page does not show: neither a name of the page\n")) (ELit (LString "or the prelude, nor one written with its module's path, as in `list.sort`.\n")) (ELit (LString "\n")) (ELit (LString "  --out DIR      output directory; enables library mode\n")) (ELit (LString "  --check        check the names in the prose of each page\n")) (ELit (LString "  --except FILE  with --check, spans that are no names: a line for each, with\n")) (ELit (LString "                 the module, a tab and the span\n")))))
(DTypeSig true "docArgSpec" (TyCon "ArgSpec"))
(DFunDef false "docArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "doc"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--out")))) (ELit (LString "DIR"))) (ELit (LString "output directory; enables library mode"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--check")))) (ELit (LString "check the names in the prose of each page"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--except")))) (ELit (LString "FILE"))) (ELit (LString "with --check, spans that are no names")))))))
(DData Abstract "DocEntry" () ((variant "DocEntry" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "DocKind") (TyCon "Int")))) ())
(DData Public "DocKind" () ((variant "KPlain" (ConPos)) (variant "KTypeDecl" (ConPos)) (variant "KImplOn" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "KSection" (ConPos))) ())
(DTypeAlias false "CommentRow" () (TyTuple (TyCon "Int") (TyCon "String") (TyCon "Int")))
(DTypeSig false "dlen" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "dlen" ((PVar "s")) (EApp (EVar "stringLength") (EVar "s")))
(DTypeSig false "ppTyP" (TyFun (TyCon "Int") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "ppTyP" (PWild (PRec "TyCon" ((rf "tyConName" (PVar "s"))) false)) (EVar "s"))
(DFunDef false "ppTyP" (PWild (PCon "TyVar" (PVar "s"))) (EVar "s"))
(DFunDef false "ppTyP" (PWild (PCon "TyTuple" (PVar "ts"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "ppTyP") (ELit (LInt 0)))) (EVar "ts")))) (ELit (LString ")"))))
(DFunDef false "ppTyP" ((PVar "p") (PCon "TyApp" (PVar "f") (PVar "x"))) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyP") (ELit (LInt 1))) (EVar "f")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyP") (ELit (LInt 2))) (EVar "x")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 2))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyP" ((PVar "p") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyP") (ELit (LInt 1))) (EVar "a")))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyP") (ELit (LInt 0))) (EVar "b")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 1))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyP" ((PVar "p") (PCon "TyEffect" (PVar "effs") (PVar "tail") (PVar "t"))) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideDoc") (EVar "effs")) (EVar "tail")))) (ELit (LString "> "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyP") (ELit (LInt 0))) (EVar "t")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 1))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyP" (PWild (PCon "TyRow" (PList) (PCons (PVar "a") (PCons (PVar "b") (PVar "rest"))) PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "rest")))))) (ELit (LString ")"))))
(DFunDef false "ppTyP" (PWild (PCon "TyRow" (PVar "effs") (PVar "tail") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideDoc") (EVar "effs")) (EVar "tail")))) (ELit (LString ">"))))
(DFunDef false "ppTyP" (PWild (PCon "TyAuth" (PVar "ps") PWild)) (EApp (EApp (EVar "authTermsSurface") (EVar "escStr")) (EVar "ps")))
(DFunDef false "ppTyP" (PWild (PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyP") (ELit (LInt 0))) (EVar "t")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "binderDomainSurface") (EVar "d")))) (ELit (LString ")"))))
(DFunDef false "ppTyP" ((PVar "p") (PCon "TyQual" (PVar "t") (PVar "ns") PWild)) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyP") (ELit (LInt 2))) (EVar "t")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "qualifierSource") (EVar "escStr")) (EVar "ns")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 2))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyP" (PWild (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoLet false false (PVar "csStr") (EMatch (EVar "cs") (arm (PList (PVar "c")) () (EApp (EVar "ppConstrDoc") (EVar "c"))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "ppConstrDoc")) (EVar "cs")))) (ELit (LString ")")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "csStr"))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyP") (ELit (LInt 0))) (EVar "t")))) (ELit (LString ""))))))
(DTypeSig false "ppEffInsideDoc" (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "ppEffInsideDoc" ((PVar "effs") (PVar "tails")) (EBlock (DoLet false false (PVar "labs") (EApp (EApp (EMethodRef "map") (EVar "ppEffAtomDoc")) (EVar "effs"))) (DoExpr (EMatch (EVar "tails") (arm (PList) () (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "labs"))) (arm PWild () (EBlock (DoLet false false (PVar "tls") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails"))) (DoExpr (EMatch (EVar "effs") (arm (PList) () (EVar "tls")) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "labs")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "tls"))) (ELit (LString ""))))))))))))
(DTypeSig false "ppEffAtomDoc" (TyFun (TyCon "EffAtomTy") (TyCon "String")))
(DFunDef false "ppEffAtomDoc" ((PVar "a")) (EApp (EApp (EVar "effAtomSurface") (EVar "escStr")) (EVar "a")))
(DTypeSig false "ppConstrDoc" (TyFun (TyCon "Constraint") (TyCon "String")))
(DFunDef false "ppConstrDoc" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "args"))) false)) (EMatch (EVar "args") (arm (PList) () (EVar "iface")) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "ppTyP") (ELit (LInt 2)))) (EVar "args"))))) (ELit (LString ""))))))
(DTypeSig false "ppTyDoc" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "ppTyDoc" ((PVar "t")) (EApp (EApp (EVar "ppTyP") (ELit (LInt 0))) (EVar "t")))
(DTypeSig false "dashSpaceRe" (TyCon "Regex"))
(DFunDef false "dashSpaceRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^-- "))))
(DTypeSig false "commentBody" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "commentBody" ((PVar "t")) (EIf (EBinOp "==" (EVar "t") (ELit (LString "--"))) (ELit (LString "")) (EIf (EApp (EApp (EVar "isMatch") (EVar "dashSpaceRe")) (EVar "t")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (EApp (EVar "dlen") (EVar "t"))) (EVar "t")) (EIf (EBinOp ">" (EApp (EVar "dlen") (EVar "t")) (ELit (LInt 2))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "dlen") (EVar "t"))) (EVar "t")) (ELit (LString ""))))))
(DTypeSig false "isDoctestInputText" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDoctestInputText" ((PVar "t")) (EApp (EApp (EVar "startsWith") (ELit (LString "-- > "))) (EVar "t")))
(DTypeSig false "docLineBody" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "docLineBody" ((PVar "t")) (EBlock (DoLet false false (PVar "body") (EApp (EVar "commentBody") (EVar "t"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isDoctestInputText") (EVar "t")) (EApp (EVar "not") (EApp (EVar "isExampleStart") (EVar "body")))) (EVar "body") (EBinOp "++" (ELit (LString "\\")) (EVar "body"))))))
(DTypeSig false "unescapeGtPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unescapeGtPrefix" ((PVar "line")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "\\> "))) (EVar "line")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "dlen") (EVar "line"))) (EVar "line")) (EVar "line")))
(DTypeSig false "expandComment" (TyFun (TyCon "Comment") (TyApp (TyCon "List") (TyCon "CommentRow"))))
(DFunDef false "expandComment" ((PVar "c")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "commentText") (EVar "c"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "{-"))) (EVar "t")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "dlen") (EVar "t"))) (DoLet false false (PVar "inner") (EIf (EBinOp ">=" (EVar "n") (ELit (LInt 4))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EBinOp "-" (EVar "n") (ELit (LInt 2)))) (EVar "t")) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "expandBlockLines") (EApp (EVar "commentLine") (EVar "c"))) (ELit (LInt 0))) (EVar "None")) (EApp (EVar "splitNl") (EVar "inner"))))) (EListLit (ETuple (EApp (EVar "commentLine") (EVar "c")) (EApp (EVar "docLineBody") (EVar "t")) (ELit (LInt 0))))))))
(DTypeSig false "expandBlockLines" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CommentRow")))))))
(DFunDef false "expandBlockLines" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "expandBlockLines" ((PVar "baseLine") (PVar "i") (PVar "fence") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "trimAscii") (EVar "line"))) (DoLet false false (PTuple (PVar "text") (PVar "next")) (EMatch (EVar "fence") (arm (PCon "None") () (EMatch (EApp (EVar "fenceMarker") (EVar "t")) (arm (PCon "Some" (PVar "marker")) () (ETuple (EVar "t") (EApp (EVar "Some") (ETuple (EVar "marker") (EApp (EVar "leadingSpaces") (EVar "line")))))) (arm (PCon "None") () (ETuple (EVar "t") (EVar "None"))))) (arm (PCon "Some" (PTuple (PVar "marker") (PVar "indent"))) () (EIf (EApp (EApp (EVar "startsWith") (EVar "marker")) (EVar "t")) (ETuple (EVar "t") (EVar "None")) (ETuple (EApp (EVar "trimRight") (EApp (EApp (EVar "Str.drop") (EApp (EApp (EMethodRef "min") (EVar "indent")) (EApp (EVar "leadingSpaces") (EVar "line")))) (EVar "line"))) (EVar "fence")))))) (DoExpr (EBinOp "::" (ETuple (EBinOp "+" (EVar "baseLine") (EVar "i")) (EVar "text") (EVar "baseLine")) (EApp (EApp (EApp (EApp (EVar "expandBlockLines") (EVar "baseLine")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "next")) (EVar "rest"))))))
(DTypeSig false "fenceMarker" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "fenceMarker" ((PVar "t")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "```"))) (EVar "t")) (EApp (EVar "Some") (EApp (EApp (EVar "Str.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "`"))))) (EVar "t"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "~~~"))) (EVar "t")) (EApp (EVar "Some") (EApp (EApp (EVar "Str.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "~"))))) (EVar "t"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "leadingSpaces" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "leadingSpaces" ((PVar "line")) (EApp (EVar "stringLength") (EApp (EApp (EVar "Str.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar " "))))) (EVar "line"))))
(DTypeSig false "buildCommentTbl" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "CommentRow"))))
(DFunDef false "buildCommentTbl" ((PVar "comments")) (EApp (EApp (EDictApp "flatMap") (EVar "expandComment")) (EVar "comments")))
(DTypeAlias false "CommentIndex" () (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyTuple (TyCon "String") (TyCon "Int"))))
(DTypeSig false "commentIndex" (TyFun (TyApp (TyCon "List") (TyCon "CommentRow")) (TyCon "CommentIndex")))
(DFunDef false "commentIndex" ((PVar "rows")) (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "l") (PVar "t") (PVar "b"))) (ETuple (EVar "l") (ETuple (EVar "t") (EVar "b"))))) (EVar "rows"))))
(DTypeSig false "findDocForLine" (TyFun (TyCon "CommentIndex") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "findDocForLine" ((PVar "tbl") (PVar "startLine")) (EApp (EVar "markedDoc") (EApp (EApp (EApp (EVar "collectDocLines") (EVar "tbl")) (EBinOp "-" (EVar "startLine") (ELit (LInt 1)))) (EListLit))))
(DTypeSig true "docsAbove" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "docsAbove" ((PVar "src") (PVar "lines")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "commentIndex") (EApp (EVar "buildCommentTbl") (EApp (EVar "collectComments") (EVar "src"))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "line")) (EApp (EVar "stripPipePrefix") (EApp (EApp (EVar "findDocForLine") (EVar "rows")) (EVar "line"))))) (EVar "lines")))))
(DTypeSig false "collectDocLines" (TyFun (TyCon "CommentIndex") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CommentRow")) (TyApp (TyCon "List") (TyCon "CommentRow"))))))
(DFunDef false "collectDocLines" ((PVar "tbl") (PVar "line") (PVar "acc")) (EMatch (EApp (EApp (EVar "M.get") (EVar "line")) (EVar "tbl")) (arm (PCon "None") () (EVar "acc")) (arm (PCon "Some" (PTuple (PVar "t") (PVar "b"))) () (EApp (EApp (EApp (EVar "collectDocLines") (EVar "tbl")) (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EBinOp "::" (ETuple (EVar "line") (EVar "t") (EVar "b")) (EVar "acc"))))))
(DTypeSig false "markedDoc" (TyFun (TyApp (TyCon "List") (TyCon "CommentRow")) (TyCon "String")))
(DFunDef false "markedDoc" ((PVar "rows")) (EMatch (EApp (EApp (EVar "dropToMarker") (EVar "True")) (EVar "rows")) (arm (PList) () (ELit (LString ""))) (arm (PCons (PTuple PWild (PVar "t") (PVar "b")) (PVar "rest")) () (EApp (EVar "trimAscii") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EVar "t") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EVar "isLintDirective") (EVar "x"))))) (EApp (EApp (EVar "sameBlockTexts") (EVar "b")) (EVar "rest")))))))))
(DTypeSig false "isLintDirective" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLintDirective" ((PVar "t")) (EApp (EApp (EVar "startsWith") (ELit (LString "lint-disable"))) (EApp (EVar "trimAscii") (EVar "t"))))
(DTypeSig false "dropToMarker" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "CommentRow")) (TyApp (TyCon "List") (TyCon "CommentRow")))))
(DFunDef false "dropToMarker" (PWild (PList)) (EListLit))
(DFunDef false "dropToMarker" ((PVar "atStart") (PCons (PTuple (PVar "l") (PVar "t") (PVar "b")) (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EVar "hasPipeMarker") (EVar "t")) (EBinOp "||" (EVar "atStart") (EBinOp "&&" (EBinOp ">" (EVar "b") (ELit (LInt 0))) (EBinOp "==" (EVar "l") (EVar "b"))))) (EBinOp "::" (ETuple (EVar "l") (EVar "t") (EVar "b")) (EVar "rest")) (EIf (EVar "otherwise") (EApp (EApp (EVar "dropToMarker") (EBinOp "&&" (EVar "atStart") (EApp (EVar "markerEligibleAfter") (EVar "t")))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "sameBlockTexts" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CommentRow")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "sameBlockTexts" (PWild (PList)) (EListLit))
(DFunDef false "sameBlockTexts" ((PVar "b") (PCons (PTuple PWild (PVar "t") (PVar "b2")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "b2") (EVar "b")) (EBinOp "::" (EVar "t") (EApp (EApp (EVar "sameBlockTexts") (EVar "b")) (EVar "rest"))) (EListLit)))
(DTypeSig false "sectionsFrom" (TyFun (TyApp (TyCon "List") (TyCon "CommentRow")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "sectionsFrom" ((PVar "rows")) (EApp (EApp (EMethodRef "filterMap") (EVar "sectionHeading")) (EVar "rows")))
(DTypeSig false "sectionHeading" (TyFun (TyCon "CommentRow") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "sectionHeading" ((PTuple (PVar "l") (PVar "t") (PVar "b"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "b") (ELit (LInt 0))) (EApp (EApp (EVar "startsWith") (ELit (LString "# "))) (EVar "t"))) (EApp (EVar "Some") (ETuple (EVar "l") (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "dlen") (EVar "t"))) (EVar "t"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ppDataVariant" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyCon "Variant") (TyCon "String"))))
(DFunDef false "ppDataVariant" ((PList) (PCon "Variant" (PVar "name") (PCon "ConPos" (PList)))) (EVar "name"))
(DFunDef false "ppDataVariant" ((PVar "binders") (PCon "Variant" (PVar "name") (PCon "ConPos" (PVar "tys")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ctorBindersSource") (EVar "binders")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "ppTyP") (ELit (LInt 2)))) (EVar "tys"))))) (ELit (LString ""))))
(DFunDef false "ppDataVariant" ((PVar "binders") (PCon "Variant" (PVar "name") (PCon "ConNamed" (PVar "fs") PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ctorBindersSource") (EVar "binders")))) (ELit (LString "{ "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "ppFieldDoc")) (EVar "fs"))))) (ELit (LString " }"))))
(DTypeSig false "padBindersDoc" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))))))
(DFunDef false "padBindersDoc" ((PList) PWild) (EListLit))
(DFunDef false "padBindersDoc" ((PCons PWild (PVar "vs")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "::" (EVar "b") (EApp (EApp (EVar "padBindersDoc") (EVar "vs")) (EVar "bs"))))
(DFunDef false "padBindersDoc" ((PCons PWild (PVar "vs")) (PList)) (EBinOp "::" (EListLit) (EApp (EApp (EVar "padBindersDoc") (EVar "vs")) (EListLit))))
(DTypeSig false "ppFieldDoc" (TyFun (TyCon "Field") (TyCon "String")))
(DFunDef false "ppFieldDoc" ((PCon "Field" (PVar "fn") (PVar "ft"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppTyDoc") (EVar "ft")))) (ELit (LString ""))))
(DTypeSig false "ppRequiresDoc" (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyCon "String")))
(DFunDef false "ppRequiresDoc" ((PList)) (ELit (LString "")))
(DFunDef false "ppRequiresDoc" ((PVar "rs")) (EBinOp "++" (ELit (LString " requires ")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "ppRequireOne")) (EVar "rs")))))
(DTypeSig false "ppRequireOne" (TyFun (TyCon "Require") (TyCon "String")))
(DFunDef false "ppRequireOne" ((PRec "Require" ((rf "requireHead" (PVar "iface")) (rf "requireArgs" (PVar "tys"))) false)) (EMatch (EVar "tys") (arm (PList) () (EVar "iface")) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "ppTyP") (ELit (LInt 2)))) (EVar "tys"))))) (ELit (LString ""))))))
(DTypeSig false "valueSig" (TyFun (TyCon "String") (TyFun (TyCon "SchemeIndex") (TyFun (TyApp (TyCon "Option") (TyCon "Ty")) (TyCon "String")))))
(DFunDef false "valueSig" ((PVar "name") PWild (PCon "Some" (PVar "ty"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppTyDoc") (EVar "ty")))) (ELit (LString ""))))
(DFunDef false "valueSig" ((PVar "name") (PVar "schemes") (PCon "None")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "schemes")) (arm (PCon "Some" (PVar "s")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppScheme") (EVar "s")))) (ELit (LString "")))) (arm (PCon "None") () (EVar "name"))))
(DTypeAlias false "SchemeIndex" () (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Scheme")))
(DTypeSig false "schemeIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "SchemeIndex")))
(DFunDef false "schemeIndex" ((PVar "schemes")) (EApp (EVar "M.fromList") (EVar "schemes")))
(DTypeSig false "ppIfaceMethods" (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ppIfaceMethods" ((PVar "methods")) (EBlock (DoLet false false (PTuple (PVar "typed") (PVar "bodies")) (EApp (EApp (EVar "partition") (ELam ((PVar "m")) (EBinOp "/=" (EApp (EVar "ifaceMethodType") (EVar "m")) (ELit (LString "_"))))) (EVar "methods"))) (DoLet false false (PVar "defaulted") (EApp (EVar "S.fromList") (EApp (EApp (EMethodRef "map") (EVar "ifaceMethodName")) (EApp (EApp (EMethodRef "filter") (EVar "ifaceMethodHasBody")) (EVar "methods"))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "ifaceMethodName") (EVar "m"))) (DoLet false false (PVar "note") (EIf (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "defaulted")) (EVar "defaultNote") (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ifaceMethodType") (EVar "m")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ""))))))) (EApp (EApp (EVar "dedupBy") (EVar "ifaceMethodName")) (EBinOp "++" (EVar "typed") (EVar "bodies")))))))
(DTypeSig false "defaultNote" (TyCon "String"))
(DFunDef false "defaultNote" () (ELit (LString "  -- has a default")))
(DTypeSig false "ifaceMethodType" (TyFun (TyCon "IfaceMethod") (TyCon "String")))
(DFunDef false "ifaceMethodType" ((PCon "IfaceMethod" PWild (PVar "ty") PWild PWild)) (EApp (EVar "ppTyDoc") (EVar "ty")))
(DTypeSig false "ifaceMethodHasBody" (TyFun (TyCon "IfaceMethod") (TyCon "Bool")))
(DFunDef false "ifaceMethodHasBody" ((PCon "IfaceMethod" PWild PWild (PVar "body") PWild)) (EApp (EVar "isSome") (EVar "body")))
(DTypeSig false "renderSig" (TyFun (TyCon "Bool") (TyFun (TyCon "Decl") (TyFun (TyCon "SchemeIndex") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "renderSig" (PWild (PCon "DTypeSig" (PCon "True") (PVar "name") (PVar "ty") PWild) (PVar "schemes")) (EApp (EVar "Some") (ETuple (EVar "name") (EApp (EApp (EApp (EVar "valueSig") (EVar "name")) (EVar "schemes")) (EApp (EVar "Some") (EVar "ty"))))))
(DFunDef false "renderSig" (PWild (PCon "DFunDef" (PCon "True") (PVar "name") PWild PWild PWild PWild) (PVar "schemes")) (EApp (EVar "Some") (ETuple (EVar "name") (EApp (EApp (EApp (EVar "valueSig") (EVar "name")) (EVar "schemes")) (EVar "None")))))
(DFunDef false "renderSig" ((PVar "bare") (PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PVar "pub")) (rf "edName" (PVar "name")) (rf "edTy" (PVar "ty"))) true)) (PVar "schemes")) (EIf (EBinOp "||" (EVar "pub") (EVar "bare")) (EApp (EVar "Some") (ETuple (EVar "name") (EApp (EApp (EApp (EVar "valueSig") (EVar "name")) (EVar "schemes")) (EApp (EVar "Some") (EVar "ty"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "renderSig" (PWild (PCon "DLetGroup" (PCon "True") (PVar "bindings")) (PVar "schemes")) (EMatch (EVar "bindings") (arm (PCons (PCon "LetBind" (PVar "name") PWild PWild PWild) PWild) () (EApp (EVar "Some") (ETuple (EVar "name") (EApp (EApp (EApp (EVar "valueSig") (EVar "name")) (EVar "schemes")) (EVar "None"))))) (arm (PList) () (EVar "None"))))
(DFunDef false "renderSig" (PWild (PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "name")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataExtern" (PCon "True"))) false) PWild) (EIf (EApp (EVar "not") (EApp (EVar "dataVisPrivate") (EVar "vis"))) (EApp (EVar "Some") (ETuple (EVar "name") (EBinOp "++" (EBinOp "++" (ELit (LString "extern data ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "tyParamSources") (EVar "params")) (EVar "kinds")))))) (ELit (LString ""))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "renderSig" (PWild (PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "name")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataCtors" (PVar "variants")) (rf "dataCtorBinders" (PVar "binders"))) false) PWild) (EIf (EApp (EVar "not") (EApp (EVar "dataVisPrivate") (EVar "vis"))) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "tyParamSources") (EVar "params")) (EVar "kinds"))))) (DoLet false false (PVar "body") (EMatch (EVar "variants") (arm (PList) () (ELit (LString ""))) (arm PWild () (EIf (EApp (EVar "dataVisAbstract") (EVar "vis")) (ELit (LString "  -- abstract: the constructors are not exported")) (EBinOp "++" (ELit (LString "\n  = ")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n  | "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "vb")) (EApp (EApp (EVar "ppDataVariant") (EApp (EVar "snd") (EVar "vb"))) (EApp (EVar "fst") (EVar "vb"))))) (EApp (EApp (EVar "zipL") (EVar "variants")) (EApp (EApp (EVar "padBindersDoc") (EVar "variants")) (EVar "binders")))))))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "data ")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString ""))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "renderSig" (PWild (PRec "DInterface" ((rf "pub" (PCon "True")) (rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "methods" None)) false) PWild) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "tyParamSources") (EVar "typarams")) (EVar "typaramKinds"))))) (DoLet false false (PVar "ms") (EApp (EVar "ppIfaceMethods") (EVar "methods"))) (DoLet false false (PVar "body") (EMatch (EVar "ms") (arm (PList) () (ELit (LString ""))) (arm PWild () (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EVar "ms")))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "interface ")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString ""))))))))
(DFunDef false "renderSig" (PWild (PRec "DTypeAlias" ((rf "tyAliasPub" (PCon "True")) (rf "tyAliasName" (PVar "name")) (rf "tyAliasParams" (PVar "params")) (rf "tyAliasParamKinds" (PVar "kinds")) (rf "tyAliasRhs" (PVar "ty"))) false) PWild) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "tyParamSources") (EVar "params")) (EVar "kinds"))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type ")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "ppTyDoc") (EVar "ty")))) (ELit (LString ""))))))))
(DFunDef false "renderSig" (PWild (PRec "DNewtype" ((rf "newtypePub" (PCon "True")) (rf "newtypeName" (PVar "name")) (rf "newtypeParams" (PVar "params")) (rf "newtypeParamKinds" (PVar "kinds")) (rf "newtypeCtor" (PVar "ctor")) (rf "newtypeCtorBinders" (PVar "binders")) (rf "newtypeFieldTy" (PVar "ty"))) false) PWild) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "tyParamSources") (EVar "params")) (EVar "kinds"))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "newtype ")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "ctor"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ctorBindersSource") (EVar "binders")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyP") (ELit (LInt 2))) (EVar "ty")))) (ELit (LString ""))))))))
(DFunDef false "renderSig" (PWild (PRec "DImpl" ((rf "pub" (PCon "True")) (rf "iface" None) (rf "tys" None) (rf "reqs" None)) false) PWild) (EBlock (DoLet false false (PVar "args") (EMatch (EVar "tys") (arm (PList) () (ELit (LString ""))) (arm PWild () (EBinOp "++" (ELit (LString " ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "ppTyP") (ELit (LInt 2)))) (EVar "tys"))))))) (DoExpr (EApp (EVar "Some") (ETuple (EBinOp "++" (EVar "iface") (EVar "args")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "args"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "ppRequiresDoc") (EVar "reqs")))) (ELit (LString ""))))))))
(DFunDef false "renderSig" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "dataVisPrivate" (TyFun (TyCon "DataVis") (TyCon "Bool")))
(DFunDef false "dataVisPrivate" ((PCon "VisPrivate")) (EVar "True"))
(DFunDef false "dataVisPrivate" (PWild) (EVar "False"))
(DTypeSig false "clauseHeads" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String"))))
(DFunDef false "clauseHeads" ((PVar "decls")) (EApp (EApp (EVar "clauseHeadsGo") (EVar "decls")) (EVar "M.empty")))
(DTypeSig false "clauseHeadsGo" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")))))
(DFunDef false "clauseHeadsGo" ((PList) (PVar "acc")) (EApp (EApp (EVar "M.mapWithKey") (EVar "renderHead")) (EVar "acc")))
(DFunDef false "clauseHeadsGo" ((PCons (PCon "DFunDef" PWild (PVar "name") (PVar "pats") PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (EVar "headArgName")) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "clauseHeadsGo") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "new") (PVar "have")) (EApp (EApp (EVar "mergeArgs") (EVar "have")) (EVar "new")))) (EVar "name")) (EVar "names")) (EVar "acc"))))))
(DFunDef false "clauseHeadsGo" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "clauseHeadsGo") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "clauseHeadsGo" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "clauseHeadsGo") (EVar "rest")) (EVar "acc")))
(DTypeSig false "mergeArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "mergeArgs" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "mergeArgs" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "mergeArgs" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EBinOp "::" (EIf (EBinOp "==" (EVar "x") (ELit (LString "_"))) (EVar "y") (EVar "x")) (EApp (EApp (EVar "mergeArgs") (EVar "xs")) (EVar "ys"))))
(DTypeSig false "headArgName" (TyFun (TyCon "Pat") (TyCon "String")))
(DFunDef false "headArgName" ((PCon "PVar" (PVar "v") PWild PWild)) (EVar "v"))
(DFunDef false "headArgName" ((PCon "PAs" (PVar "v") PWild PWild PWild)) (EVar "v"))
(DFunDef false "headArgName" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "headArgName") (EVar "p")))
(DFunDef false "headArgName" (PWild) (ELit (LString "_")))
(DTypeSig false "renderHead" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "renderHead" ((PVar "name") (PVar "args")) (EIf (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "_"))))) (EVar "args")) (ELit (LString "")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "name") (EVar "args")))))
(DTypeSig false "headFor" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")) (TyCon "String"))))
(DFunDef false "headFor" ((PVar "name") (PVar "heads")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "heads"))))
(DTypeSig false "dataVisAbstract" (TyFun (TyCon "DataVis") (TyCon "Bool")))
(DFunDef false "dataVisAbstract" ((PCon "VisAbstract")) (EVar "True"))
(DFunDef false "dataVisAbstract" (PWild) (EVar "False"))
(DData Public "PageKind" () ((variant "PrimitivePage" (ConPos)) (variant "PreludePage" (ConPos)) (variant "LibraryPage" (ConPos)) (variant "ProjectPage" (ConPos))) ())
(DImpl true "Eq" ((TyCon "PageKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PrimitivePage") (PCon "PrimitivePage")) () (EVar "True")) (arm (PTuple (PCon "PreludePage") (PCon "PreludePage")) () (EVar "True")) (arm (PTuple (PCon "LibraryPage") (PCon "LibraryPage")) () (EVar "True")) (arm (PTuple (PCon "ProjectPage") (PCon "ProjectPage")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "pageKindOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "PageKind")))))
(DFunDef false "pageKindOf" ((PVar "roots") (PVar "filename")) (EMatch (EApp (EVar "last") (EVar "roots")) (arm (PCon "Some" (PVar "stdlibDir")) ((GBool (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibDir")) (EVar "filename")))) (EMatch (EApp (EApp (EVar "docModuleName") (EVar "roots")) (EVar "filename")) (arm (PLit (LString "runtime")) () (EVar "PrimitivePage")) (arm (PVar "name") () (EIf (EBinOp "==" (EVar "name") (EVar "preludeModuleId")) (EVar "PreludePage") (EVar "LibraryPage"))))) (arm PWild () (EVar "ProjectPage"))))
(DTypeSig false "declKind" (TyFun (TyCon "Decl") (TyCon "DocKind")))
(DFunDef false "declKind" ((PRec "DImpl" ((rf "tys" (PVar "tys"))) false)) (EApp (EVar "KImplOn") (EApp (EVar "headTyName") (EVar "tys"))))
(DFunDef false "declKind" ((PRec "DData" ((rf "dataName" PWild)) false)) (EVar "KTypeDecl"))
(DFunDef false "declKind" ((PRec "DNewtype" ((rf "newtypeName" PWild)) false)) (EVar "KTypeDecl"))
(DFunDef false "declKind" (PWild) (EVar "KPlain"))
(DTypeSig false "declaredTypeName" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredTypeName" ((PRec "DData" ((rf "dataName" (PVar "n"))) false)) (EListLit (EVar "n")))
(DFunDef false "declaredTypeName" ((PRec "DNewtype" ((rf "newtypeName" (PVar "n"))) false)) (EListLit (EVar "n")))
(DFunDef false "declaredTypeName" (PWild) (EListLit))
(DTypeSig false "headTyName" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "headTyName" ((PList)) (EVar "None"))
(DFunDef false "headTyName" ((PCons (PVar "t") PWild)) (EApp (EVar "tyHeadName") (EVar "t")))
(DTypeSig false "tyHeadName" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "tyHeadName" ((PRec "TyCon" ((rf "tyConName" (PVar "s"))) false)) (EApp (EVar "Some") (EVar "s")))
(DFunDef false "tyHeadName" ((PCon "TyApp" (PVar "f") PWild)) (EApp (EVar "tyHeadName") (EVar "f")))
(DFunDef false "tyHeadName" (PWild) (EVar "None"))
(DTypeSig false "allLetgroupEntries" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Int") (TyFun (TyCon "SchemeIndex") (TyFun (TyCon "CommentIndex") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry")))))))))
(DFunDef false "allLetgroupEntries" ((PCon "False") PWild PWild PWild PWild) (EListLit))
(DFunDef false "allLetgroupEntries" ((PCon "True") (PVar "bindings") (PVar "line") (PVar "schemes") (PVar "tbl")) (EBlock (DoLet false false (PVar "doc") (EApp (EApp (EVar "findDocForLine") (EVar "tbl")) (EVar "line"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "letgroupEntriesGo") (EVar "bindings")) (EVar "schemes")) (EVar "doc")) (EVar "line")))))
(DTypeSig false "letgroupEntriesGo" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "SchemeIndex") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry"))))))))
(DFunDef false "letgroupEntriesGo" ((PVar "xs0") (PVar "schemes") (PVar "doc") (PVar "line")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "LetBind" (PVar "name") PWild PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "sigStr") (EApp (EApp (EApp (EVar "valueSig") (EVar "name")) (EVar "schemes")) (EVar "None"))) (DoExpr (EBinOp "::" (ETuple (EVar "name") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DocEntry") (EVar "name")) (EVar "sigStr")) (ELit (LString ""))) (EVar "doc")) (EVar "KPlain")) (EVar "line"))) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DData Private "DeriveShape" () ((variant "ShapeData" (ConPos (TyApp (TyCon "List") (TyCon "Variant")))) (variant "ShapeNewtype" (ConPos (TyCon "String") (TyCon "Ty")))) ())
(DTypeSig false "hasDeriver" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyCon "DeriveShape") (TyFun (TyCon "String") (TyCon "Bool")))))))
(DFunDef false "hasDeriver" ((PVar "tyName") (PVar "params") (PVar "kinds") (PCon "ShapeData" (PVar "variants")) (PVar "iface")) (EApp (EApp (EDictApp "elem") (EVar "iface")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EVar "dataDerivers") (EVar "tyName")) (EVar "params")) (EVar "kinds")) (EVar "variants")))))
(DFunDef false "hasDeriver" ((PVar "tyName") (PVar "params") (PVar "kinds") (PCon "ShapeNewtype" (PVar "con") (PVar "fty")) (PVar "iface")) (EApp (EApp (EDictApp "elem") (EVar "iface")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EApp (EVar "newtypeDerivers") (EVar "tyName")) (EVar "params")) (EVar "kinds")) (EVar "con")) (EVar "fty")))))
(DTypeSig false "derivedEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyCon "DeriveShape") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry"))))))))))
(DFunDef false "derivedEntries" ((PVar "tyName") (PVar "params") (PVar "kinds") (PVar "shape") (PVar "line") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "d") (PVar "ds"))) (EBlock (DoLet false false (PVar "iface") (EApp (EVar "deriveRefName") (EVar "d"))) (DoLet false false (PVar "rest") (EApp (EVar "go") (EVar "ds"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EVar "hasDeriver") (EVar "tyName")) (EVar "params")) (EVar "kinds")) (EVar "shape")) (EVar "iface"))) (EVar "rest") (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "derivedHead") (EVar "tyName")) (EVar "params"))) (DoLet false false (PVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "args"))) (ELit (LString "")))) (DoLet false false (PVar "sigStr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "args"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "derivedRequires") (EVar "iface")) (EApp (EApp (EVar "typeKindedParams") (EVar "params")) (EVar "kinds"))))) (ELit (LString "")))) (DoExpr (EBinOp "::" (ETuple (EVar "name") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DocEntry") (EVar "name")) (EVar "sigStr")) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "KImplOn") (EApp (EVar "Some") (EVar "tyName")))) (EVar "line"))) (EVar "rest")))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "derivedHead" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "derivedHead" ((PVar "tyName") (PList)) (EVar "tyName"))
(DFunDef false "derivedHead" ((PVar "tyName") (PVar "params")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "tyName") (EVar "params"))))) (ELit (LString ")"))))
(DTypeSig false "derivedRequires" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "derivedRequires" (PWild (PList)) (ELit (LString "")))
(DFunDef false "derivedRequires" ((PVar "iface") (PVar "params")) (EBinOp "++" (ELit (LString " requires ")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))))) (EVar "params")))))
(DTypeSig false "noDerives" (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Bool")))
(DFunDef false "noDerives" ((PList)) (EVar "True"))
(DFunDef false "noDerives" (PWild) (EVar "False"))
(DTypeSig false "derivesOf" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "DeriveShape")))))
(DFunDef false "derivesOf" ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "ps")) (rf "dataParamKinds" (PVar "ks")) (rf "dataCtors" (PVar "variants")) (rf "dataDerives" (PVar "ds"))) false)) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "dataVisPrivate") (EVar "vis"))) (EApp (EVar "not") (EApp (EVar "noDerives") (EVar "ds")))) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "ps") (EVar "ks") (EVar "ds") (EApp (EVar "ShapeData") (EVar "variants")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "derivesOf" ((PRec "DNewtype" ((rf "newtypePub" (PCon "True")) (rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "ps")) (rf "newtypeParamKinds" (PVar "ks")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeDerives" (PVar "ds"))) false)) (EIf (EApp (EVar "not") (EApp (EVar "noDerives") (EVar "ds"))) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "ps") (EVar "ks") (EVar "ds") (EApp (EApp (EVar "ShapeNewtype") (EVar "con")) (EVar "fty")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "derivesOf" (PWild) (EVar "None"))
(DTypeSig false "derivingEntries" (TyFun (TyCon "Bool") (TyFun (TyCon "Decl") (TyFun (TyCon "Int") (TyFun (TyCon "SchemeIndex") (TyFun (TyCon "CommentIndex") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "DeriveShape")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry"))))))))))
(DFunDef false "derivingEntries" ((PVar "bare") (PVar "decl") (PVar "line") (PVar "schemes") (PVar "tbl") (PTuple (PVar "tyName") (PVar "params") (PVar "kinds") (PVar "derives") (PVar "shape"))) (EBlock (DoLet false false (PVar "doc") (EApp (EApp (EVar "findDocForLine") (EVar "tbl")) (EVar "line"))) (DoLet false false (PVar "own") (EMatch (EApp (EApp (EApp (EVar "renderSig") (EVar "bare")) (EVar "decl")) (EVar "schemes")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "name") (PVar "sigStr"))) () (EListLit (ETuple (EVar "name") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DocEntry") (EVar "name")) (EVar "sigStr")) (ELit (LString ""))) (EVar "doc")) (EApp (EVar "declKind") (EVar "decl"))) (EVar "line"))))))) (DoExpr (EBinOp "++" (EVar "own") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "derivedEntries") (EVar "tyName")) (EVar "params")) (EVar "kinds")) (EVar "shape")) (EVar "line")) (EVar "derives"))))))
(DData Private "Origin" () ((variant "Origin" (ConNamed (field "originSurface" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Surface"))) (field "originSchemes" (TyCon "SchemeIndex"))))) ())
(DData Private "Surface" () ((variant "Written" (ConPos (TyCon "Ty"))) (variant "Method" (ConPos (TyCon "String") (TyCon "Ty"))) (variant "Declared" (ConPos (TyCon "Decl")))) ())
(DTypeSig false "noOrigin" (TyCon "Origin"))
(DFunDef false "noOrigin" () (ERecordCreate "Origin" ((fa "originSurface" (EVar "M.empty")) (fa "originSchemes" (EVar "M.empty")))))
(DTypeSig false "reexportEntries" (TyFun (TyCon "Int") (TyFun (TyCon "CommentIndex") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Origin"))) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "UseMember"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry"))))))))
(DFunDef false "reexportEntries" ((PVar "line") (PVar "tbl") (PVar "origins") (PTuple (PVar "path") (PVar "members"))) (EBlock (DoLet false false (PVar "doc") (EApp (EApp (EVar "findDocForLine") (EVar "tbl")) (EVar "line"))) (DoLet false false (PVar "originMod") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "path"))) (DoLet false false (PVar "origin") (EApp (EApp (EVar "optionOr") (EVar "noOrigin")) (EApp (EApp (EVar "lookupAssoc") (EVar "originMod")) (EVar "origins")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EBlock (DoLet false false (PVar "local") (EApp (EVar "useMemberLocal") (EVar "m"))) (DoLet false false (PVar "sig") (EApp (EApp (EApp (EVar "reexportSig") (EVar "originMod")) (EVar "origin")) (EVar "m"))) (DoExpr (ETuple (EVar "local") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DocEntry") (EVar "local")) (EVar "sig")) (ELit (LString ""))) (EVar "doc")) (EVar "KPlain")) (EVar "line"))))))) (EVar "members")))))
(DTypeSig false "reexportSig" (TyFun (TyCon "String") (TyFun (TyCon "Origin") (TyFun (TyCon "UseMember") (TyCon "String")))))
(DFunDef false "reexportSig" ((PVar "originMod") (PVar "origin") (PVar "m")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "useMemberLocal") (EVar "m"))) (DoLet false false (PVar "byOrigin") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : re-export of "))) (EApp (EVar "$core.display") (EVar "originMod"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EFieldAccess (EVar "origin") "originSurface")) (arm (PCon "Some" (PCon "Written" (PVar "ty"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppTyDoc") (EVar "ty")))) (ELit (LString "")))) (arm (PCon "Some" (PCon "Method" (PVar "goal") (PVar "ty"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "constrainedBy") (EVar "goal")) (EApp (EVar "ppTyDoc") (EVar "ty"))))) (ELit (LString "")))) (arm (PCon "Some" (PCon "Declared" (PVar "decl"))) () (EApp (EApp (EVar "optionOr") (EVar "byOrigin")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EApp (EVar "renderSig") (EVar "False")) (EApp (EApp (EVar "asReexported") (EVar "m")) (EVar "decl"))) (EFieldAccess (EVar "origin") "originSchemes"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EFieldAccess (EVar "origin") "originSchemes")) (arm (PCon "Some" (PVar "s")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppScheme") (EVar "s")))) (ELit (LString "")))) (arm (PCon "None") () (EVar "byOrigin"))))))))
(DTypeSig false "asReexported" (TyFun (TyCon "UseMember") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "asReexported" ((PCon "UseMember" PWild (PCon "False") PWild PWild) (PAs "decl" (PRec "DData" ((rf "dataName" PWild)) false))) (EVariantUpdate "DData" (EVar "decl") ((fa "dataVis" (EVar "VisAbstract")))))
(DFunDef false "asReexported" (PWild (PVar "decl")) (EVar "decl"))
(DTypeSig false "surfacesOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Surface"))))
(DFunDef false "surfacesOf" ((PVar "decls")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "surface"))) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "acc")) (EVar "acc") (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (EVar "surface")) (EVar "acc"))))) (EVar "M.empty")) (EApp (EApp (EDictApp "flatMap") (EVar "declSurfaces")) (EVar "decls"))))
(DTypeSig false "declSurfaces" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Surface")))))
(DFunDef false "declSurfaces" ((PCon "DAttrib" PWild (PVar "decl"))) (EApp (EVar "declSurfaces") (EVar "decl")))
(DFunDef false "declSurfaces" ((PCon "DTypeSig" PWild (PVar "name") (PVar "ty") PWild)) (EListLit (ETuple (EVar "name") (EApp (EVar "Written") (EVar "ty")))))
(DFunDef false "declSurfaces" ((PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "name")) (rf "edTy" (PVar "ty"))) true))) (EListLit (ETuple (EVar "name") (EApp (EVar "Written") (EVar "ty")))))
(DFunDef false "declSurfaces" ((PAs "decl" (PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "methods" None)) false))) (EBlock (DoLet false false (PVar "goal") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "name") (EVar "typarams")))) (DoExpr (EBinOp "::" (ETuple (EVar "name") (EApp (EVar "Declared") (EVar "decl"))) (EApp (EApp (EMethodRef "map") (ELam ((PCon "IfaceMethod" (PVar "method") (PVar "ty") PWild PWild)) (ETuple (EVar "method") (EApp (EApp (EVar "Method") (EVar "goal")) (EVar "ty"))))) (EVar "methods"))))))
(DFunDef false "declSurfaces" ((PAs "decl" (PRec "DData" ((rf "dataName" (PVar "name"))) false))) (EListLit (ETuple (EVar "name") (EApp (EVar "Declared") (EVar "decl")))))
(DFunDef false "declSurfaces" ((PAs "decl" (PRec "DNewtype" ((rf "newtypeName" (PVar "name"))) false))) (EListLit (ETuple (EVar "name") (EApp (EVar "Declared") (EVar "decl")))))
(DFunDef false "declSurfaces" ((PAs "decl" (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "name"))) false))) (EListLit (ETuple (EVar "name") (EApp (EVar "Declared") (EVar "decl")))))
(DFunDef false "declSurfaces" (PWild) (EListLit))
(DTypeSig false "originTable" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Origin")))))))))
(DFunDef false "originTable" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "roots") (PVar "decls")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (ETuple (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "path")) (EApp (EApp (EApp (EApp (EVar "originOf") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "roots")) (EVar "path"))))) (EApp (EApp (EVar "dedupBy") (EApp (EVar "joinWith") (ELit (LString ".")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EMethodRef "filterMap") (EVar "useGroupOf")) (EVar "decls"))))))
(DTypeSig false "originOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Origin")))))))
(DFunDef false "originOf" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "roots") (PVar "path")) (EMatch (EApp (EApp (EVar "findOriginFile") (EVar "roots")) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "path"))) (arm (PCon "None") () (EVar "noOrigin")) (arm (PCon "Some" (PVar "p")) () (ERecordCreate "Origin" ((fa "originSurface" (EMatch (EApp (EApp (EMethodRef "map") (EVar "parseResult")) (EApp (EVar "readSource") (EVar "p"))) (arm (PCon "Ok" (PCon "Ok" (PVar "decls"))) () (EApp (EVar "surfacesOf") (EVar "decls"))) (arm PWild () (EVar "M.empty")))) (fa "originSchemes" (EMatch (EApp (EVar "projectEntrySchemes") (EApp (EApp (EApp (EApp (EApp (EVar "freshLoad") (ELam (PWild) (EVar "None"))) (EVar "p")) (EVar "roots")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (arm (PCon "None") () (EVar "M.empty")) (arm (PCon "Some" (PVar "ss")) () (EApp (EVar "schemeIndex") (EApp (EVar "pubSchemes") (EVar "ss")))))))))))
(DTypeSig false "findOriginFile" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "findOriginFile" ((PList) PWild) (EVar "None"))
(DFunDef false "findOriginFile" ((PCons (PVar "r") (PVar "rs")) (PVar "rel")) (EBlock (DoLet false false (PVar "p") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString ".mdk")))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "p")) (EApp (EVar "Some") (EVar "p")) (EApp (EApp (EVar "findOriginFile") (EVar "rs")) (EVar "rel"))))))
(DTypeSig false "useGroupOf" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "UseMember"))))))
(DFunDef false "useGroupOf" ((PCon "DUse" (PCon "True") (PCon "UseGroup" (PVar "path") (PVar "members")) PWild)) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "members"))))
(DFunDef false "useGroupOf" (PWild) (EVar "None"))
(DTypeSig false "reexportLines" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "DeclPos")) (TyApp (TyCon "S.Set") (TyCon "Int")))))
(DFunDef false "reexportLines" ((PVar "decls") (PVar "positions")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "zip") (EVar "decls")) (EVar "positions")) (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "decl") PWild)) (EApp (EVar "isSome") (EApp (EVar "useGroupOf") (EVar "decl")))))) (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "pos"))) (EApp (EVar "declPosLine") (EVar "pos"))))) (EVar "S.fromList")))
(DTypeSig false "extractEntries" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "DeclPos")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Origin"))) (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "DocEntry")))))))))
(DFunDef false "extractEntries" ((PVar "bare") (PVar "decls") (PVar "positions") (PVar "schemes") (PVar "origins") (PVar "comments")) (EBlock (DoLet false false (PVar "tbl") (EApp (EVar "commentIndex") (EApp (EVar "buildCommentTbl") (EVar "comments")))) (DoLet false false (PVar "pairs") (EApp (EApp (EVar "zip") (EVar "decls")) (EVar "positions"))) (DoLet false false (PVar "heads") (EApp (EVar "clauseHeads") (EVar "decls"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "extractFold") (EVar "bare")) (EVar "heads")) (EVar "pairs")) (EApp (EVar "schemeIndex") (EVar "schemes"))) (EVar "origins")) (EVar "tbl")) (EListLit)) (EApp (EVar "S.fromList") (EListLit)))) (DoExpr (EApp (EVar "reverseL") (EApp (EVar "fst") (EVar "result"))))))
(DTypeSig false "extractFold" (TyFun (TyCon "Bool") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyFun (TyCon "SchemeIndex") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Origin"))) (TyFun (TyCon "CommentIndex") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "S.Set") (TyCon "String"))))))))))))
(DFunDef false "extractFold" ((PVar "bare") (PVar "heads") (PVar "xs0") (PVar "schemes") (PVar "origins") (PVar "tbl") (PVar "revs0") (PVar "seen0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "revEntries") (PVar "seen")) (ETuple (EVar "revEntries") (EVar "seen"))) (clause ((PCons (PTuple (PCon "DAttrib" PWild (PVar "decl")) (PVar "dp")) (PVar "rest")) (PVar "revEntries") (PVar "seen")) (EApp (EApp (EApp (EVar "go") (EBinOp "::" (ETuple (EVar "decl") (EVar "dp")) (EVar "rest"))) (EVar "revEntries")) (EVar "seen"))) (clause ((PCons (PTuple (PVar "decl") (PVar "dp")) (PVar "rest")) (PVar "revEntries") (PVar "seen")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "declPosLine") (EVar "dp"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "multiEntriesFor") (EVar "bare")) (EVar "decl")) (EVar "line")) (EVar "schemes")) (EVar "origins")) (EVar "tbl")) (arm (PCon "Some" (PVar "extras")) () (EBlock (DoLet false false (PVar "acc") (EApp (EApp (EApp (EVar "foldExtras") (EVar "extras")) (EVar "revEntries")) (EVar "seen"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EVar "fst") (EVar "acc"))) (EApp (EVar "snd") (EVar "acc")))))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "renderSig") (EVar "bare")) (EVar "decl")) (EVar "schemes")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "revEntries")) (EVar "seen"))) (arm (PCon "Some" (PTuple (PVar "name") (PVar "sigStr"))) () (EIf (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "seen")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "revEntries")) (EVar "seen")) (EBlock (DoLet false false (PVar "doc") (EApp (EApp (EVar "findDocForLine") (EVar "tbl")) (EVar "line"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DocEntry") (EVar "name")) (EVar "sigStr")) (EApp (EApp (EVar "headFor") (EVar "name")) (EVar "heads"))) (EVar "doc")) (EApp (EVar "declKind") (EVar "decl"))) (EVar "line")) (EVar "revEntries"))) (EApp (EApp (EVar "S.insert") (EVar "name")) (EVar "seen"))))))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "revs0")) (EVar "seen0"))))
(DTypeSig false "insertSections" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "DocEntry")))))
(DFunDef false "insertSections" ((PList) (PVar "entries")) (EVar "entries"))
(DFunDef false "insertSections" ((PCons (PTuple (PVar "l") (PVar "title")) (PVar "secs")) (PList)) (EBinOp "::" (EApp (EApp (EVar "sectionEntry") (EVar "l")) (EVar "title")) (EApp (EApp (EVar "insertSections") (EVar "secs")) (EListLit))))
(DFunDef false "insertSections" ((PCons (PTuple (PVar "l") (PVar "title")) (PVar "secs")) (PCons (PVar "e") (PVar "es"))) (EIf (EBinOp "<" (EVar "l") (EApp (EVar "entryLine") (EVar "e"))) (EBinOp "::" (EApp (EApp (EVar "sectionEntry") (EVar "l")) (EVar "title")) (EApp (EApp (EVar "insertSections") (EVar "secs")) (EBinOp "::" (EVar "e") (EVar "es")))) (EBinOp "::" (EVar "e") (EApp (EApp (EVar "insertSections") (EBinOp "::" (ETuple (EVar "l") (EVar "title")) (EVar "secs"))) (EVar "es")))))
(DTypeSig false "reexportsLast" (TyFun (TyApp (TyCon "S.Set") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "DocEntry")))))
(DFunDef false "reexportsLast" ((PVar "reexported") (PVar "entries")) (EBlock (DoLet false false (PVar "isReexport") (ELam ((PVar "e")) (EApp (EApp (EVar "S.has") (EApp (EVar "entryLine") (EVar "e"))) (EVar "reexported")))) (DoLet false false (PTuple (PVar "moved") (PVar "own")) (EApp (EApp (EVar "partition") (ELam ((PVar "run")) (EMatch (EVar "run") (arm (PCons (PVar "first") (PVar "rest")) () (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isSection") (EVar "first")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "rest")))) (EApp (EApp (EDictApp "all") (EVar "isReexport")) (EVar "rest")))) (arm (PList) () (EVar "False"))))) (EApp (EVar "sectionRuns") (EVar "entries")))) (DoExpr (EApp (EDictApp "flat") (EBinOp "++" (EVar "own") (EVar "moved"))))))
(DTypeSig false "sectionRuns" (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "DocEntry")))))
(DFunDef false "sectionRuns" ((PVar "entries")) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "e") (PVar "runs")) (EMatch (EVar "runs") (arm (PCons (PAs "run" (PCons (PVar "first") PWild)) (PVar "rest")) ((GBool (EApp (EVar "not") (EApp (EVar "isSection") (EVar "first"))))) (EBinOp "::" (EBinOp "::" (EVar "e") (EVar "run")) (EVar "rest"))) (arm PWild () (EBinOp "::" (EListLit (EVar "e")) (EVar "runs")))))) (EListLit)) (EVar "entries")))
(DTypeSig false "sectionEntry" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "DocEntry"))))
(DFunDef false "sectionEntry" ((PVar "line") (PVar "title")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DocEntry") (EVar "title")) (ELit (LString ""))) (ELit (LString ""))) (ELit (LString ""))) (EVar "KSection")) (EVar "line")))
(DTypeSig false "entryLine" (TyFun (TyCon "DocEntry") (TyCon "Int")))
(DFunDef false "entryLine" ((PCon "DocEntry" PWild PWild PWild PWild PWild (PVar "line"))) (EVar "line"))
(DTypeSig false "multiEntriesFor" (TyFun (TyCon "Bool") (TyFun (TyCon "Decl") (TyFun (TyCon "Int") (TyFun (TyCon "SchemeIndex") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Origin"))) (TyFun (TyCon "CommentIndex") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry")))))))))))
(DFunDef false "multiEntriesFor" ((PVar "bare") (PVar "decl") (PVar "line") (PVar "schemes") (PVar "origins") (PVar "tbl")) (EMatch (EApp (EVar "letgroupOf") (EVar "decl")) (arm (PCon "Some" (PTuple (PVar "isPub") (PVar "bindings"))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "allLetgroupEntries") (EVar "isPub")) (EVar "bindings")) (EVar "line")) (EVar "schemes")) (EVar "tbl")))) (arm (PCon "None") () (EMatch (EApp (EVar "useGroupOf") (EVar "decl")) (arm (PCon "Some" (PVar "pm")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "reexportEntries") (EVar "line")) (EVar "tbl")) (EVar "origins")) (EVar "pm")))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EApp (EVar "derivingEntries") (EVar "bare")) (EVar "decl")) (EVar "line")) (EVar "schemes")) (EVar "tbl"))) (EApp (EVar "derivesOf") (EVar "decl"))))))))
(DTypeSig false "foldExtras" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry"))) (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "S.Set") (TyCon "String")))))))
(DFunDef false "foldExtras" ((PList) (PVar "revEntries") (PVar "seen")) (ETuple (EVar "revEntries") (EVar "seen")))
(DFunDef false "foldExtras" ((PCons (PTuple (PVar "name") (PVar "e")) (PVar "rest")) (PVar "revEntries") (PVar "seen")) (EIf (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "seen")) (EApp (EApp (EApp (EVar "foldExtras") (EVar "rest")) (EVar "revEntries")) (EVar "seen")) (EApp (EApp (EApp (EVar "foldExtras") (EVar "rest")) (EBinOp "::" (EVar "e") (EVar "revEntries"))) (EApp (EApp (EVar "S.insert") (EVar "name")) (EVar "seen")))))
(DTypeSig false "letgroupOf" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "LetBind"))))))
(DFunDef false "letgroupOf" ((PCon "DLetGroup" (PVar "isPub") (PVar "bindings"))) (EApp (EVar "Some") (ETuple (EVar "isPub") (EVar "bindings"))))
(DFunDef false "letgroupOf" (PWild) (EVar "None"))
(DTypeSig false "hasPipeMarker" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasPipeMarker" ((PVar "line")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "| "))) (EVar "line")) (EBinOp "==" (EVar "line") (ELit (LString "|")))))
(DTypeSig false "stripPipePrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripPipePrefix" ((PVar "line")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "| "))) (EVar "line")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "dlen") (EVar "line"))) (EVar "line")) (EIf (EBinOp "==" (EVar "line") (ELit (LString "|"))) (ELit (LString "")) (EVar "line"))))
(DTypeSig false "markerEligibleAfter" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "markerEligibleAfter" ((PVar "line")) (EBinOp "||" (EBinOp "==" (EVar "line") (ELit (LString ""))) (EApp (EVar "isDecorativeLine") (EVar "line"))))
(DTypeSig false "decorativeLineRe" (TyCon "Regex"))
(DFunDef false "decorativeLineRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^[^a-zA-Z0-9 ]"))))
(DTypeSig false "isDecorativeLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDecorativeLine" ((PVar "line")) (EApp (EApp (EVar "isMatch") (EVar "decorativeLineRe")) (EVar "line")))
(DData Private "DocSegment" () ((variant "ProseSeg" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "ExampleSeg" (ConPos (TyApp (TyCon "List") (TyCon "String"))))) ())
(DData Private "SegMode" () ((variant "ModeProse" (ConPos)) (variant "ModeExample" (ConPos))) ())
(DTypeSig false "isExampleStart" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isExampleStart" ((PVar "line")) (EApp (EApp (EVar "startsWith") (ELit (LString "> "))) (EVar "line")))
(DTypeSig false "pushSeg" (TyFun (TyCon "SegMode") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "DocSegment")) (TyApp (TyCon "List") (TyCon "DocSegment"))))))
(DFunDef false "pushSeg" (PWild (PList) (PVar "segs")) (EVar "segs"))
(DFunDef false "pushSeg" ((PCon "ModeProse") (PVar "acc") (PVar "segs")) (EBlock (DoLet false false (PVar "ls") (EApp (EVar "reverseL") (EApp (EVar "dropWhileBlank") (EVar "acc")))) (DoExpr (EIf (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ""))))) (EVar "ls")) (EVar "segs") (EBinOp "::" (EApp (EVar "ProseSeg") (EVar "ls")) (EVar "segs"))))))
(DFunDef false "pushSeg" ((PCon "ModeExample") (PVar "acc") (PVar "segs")) (EBinOp "::" (EApp (EVar "ExampleSeg") (EApp (EVar "reverseL") (EVar "acc"))) (EVar "segs")))
(DTypeSig false "dropWhileBlank" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dropWhileBlank" ((PCons (PLit (LString "")) (PVar "rest"))) (EApp (EVar "dropWhileBlank") (EVar "rest")))
(DFunDef false "dropWhileBlank" ((PVar "ls")) (EVar "ls"))
(DTypeSig false "docSegGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "SegMode") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "DocSegment")) (TyApp (TyCon "List") (TyCon "DocSegment"))))))))
(DFunDef false "docSegGo" ((PList) (PVar "mode") PWild (PVar "acc") (PVar "segs")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "pushSeg") (EVar "mode")) (EVar "acc")) (EVar "segs"))))
(DFunDef false "docSegGo" ((PCons (PVar "line") (PVar "rest")) (PCon "ModeProse") (PVar "markerOk") (PVar "acc") (PVar "segs")) (EIf (EApp (EVar "isExampleStart") (EVar "line")) (EApp (EApp (EApp (EApp (EApp (EVar "docSegGo") (EVar "rest")) (EVar "ModeExample")) (EVar "False")) (EListLit (EVar "line"))) (EApp (EApp (EApp (EVar "pushSeg") (EVar "ModeProse")) (EVar "acc")) (EVar "segs"))) (EIf (EBinOp "&&" (EVar "markerOk") (EApp (EVar "hasPipeMarker") (EVar "line"))) (EApp (EApp (EApp (EApp (EApp (EVar "docSegGo") (EVar "rest")) (EVar "ModeProse")) (EVar "False")) (EBinOp "::" (EApp (EVar "stripPipePrefix") (EVar "line")) (EVar "acc"))) (EVar "segs")) (EApp (EApp (EApp (EApp (EApp (EVar "docSegGo") (EVar "rest")) (EVar "ModeProse")) (EBinOp "&&" (EVar "markerOk") (EApp (EVar "markerEligibleAfter") (EVar "line")))) (EBinOp "::" (EVar "line") (EVar "acc"))) (EVar "segs")))))
(DFunDef false "docSegGo" ((PCons (PVar "line") (PVar "rest")) (PCon "ModeExample") PWild (PVar "acc") (PVar "segs")) (EIf (EBinOp "==" (EVar "line") (ELit (LString ""))) (EApp (EApp (EApp (EApp (EApp (EVar "docSegGo") (EVar "rest")) (EVar "ModeProse")) (EVar "False")) (EListLit)) (EApp (EApp (EApp (EVar "pushSeg") (EVar "ModeExample")) (EVar "acc")) (EVar "segs"))) (EApp (EApp (EApp (EApp (EApp (EVar "docSegGo") (EVar "rest")) (EVar "ModeExample")) (EVar "False")) (EBinOp "::" (EApp (EVar "unescapeGtPrefix") (EVar "line")) (EVar "acc"))) (EVar "segs"))))
(DTypeSig false "docSegments" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "DocSegment"))))
(DFunDef false "docSegments" ((PVar "lines")) (EApp (EApp (EApp (EApp (EApp (EVar "docSegGo") (EVar "lines")) (EVar "ModeProse")) (EVar "True")) (EListLit)) (EListLit)))
(DTypeSig false "renderDocSegment" (TyFun (TyCon "DocSegment") (TyCon "String")))
(DFunDef false "renderDocSegment" ((PCon "ProseSeg" (PVar "ls"))) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EVar "ls")))
(DFunDef false "renderDocSegment" ((PCon "ExampleSeg" (PVar "ls"))) (EBinOp "++" (EBinOp "++" (ELit (LString "```medaka\n")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EVar "ls"))) (ELit (LString "\n```"))))
(DTypeSig false "renderDocProse" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "renderDocProse" ((PVar "doc")) (EIf (EBinOp "==" (EVar "doc") (ELit (LString ""))) (ELit (LString "")) (EBlock (DoLet false false (PVar "segs") (EApp (EVar "docSegments") (EApp (EVar "splitNl") (EVar "doc")))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "\n\n"))) (EApp (EApp (EMethodRef "map") (EVar "renderDocSegment")) (EVar "segs")))))))
(DTypeSig false "moduleHeaderFrom" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CommentRow")) (TyCon "String"))))
(DFunDef false "moduleHeaderFrom" (PWild (PList)) (ELit (LString "")))
(DFunDef false "moduleHeaderFrom" ((PVar "firstDecl") (PAs "tbl" (PCons (PTuple (PVar "startLine") PWild PWild) PWild))) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "collectHeaderLines") (EApp (EVar "commentIndex") (EVar "tbl"))) (EVar "startLine"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EBinOp "+" (EVar "startLine") (EApp (EMethodRef "length") (EVar "rows"))) (EVar "$sec$s")))) (EVar "firstDecl")) (ELit (LString "")) (EApp (EVar "markedDoc") (EVar "rows"))))))
(DTypeSig false "firstDeclLine" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "DeclPos")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "firstDeclLine" ((PVar "decls") (PVar "positions")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "zip") (EVar "decls")) (EVar "positions")) (EApp (EDictApp "find") (ELam ((PTuple (PVar "decl") PWild)) (EApp (EVar "not") (EApp (EVar "isPlainImport") (EVar "decl")))))) (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "pos"))) (EApp (EVar "declPosLine") (EVar "pos"))))))
(DTypeSig false "isPlainImport" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isPlainImport" ((PCon "DUse" (PVar "isPub") PWild PWild)) (EApp (EVar "not") (EVar "isPub")))
(DFunDef false "isPlainImport" (PWild) (EVar "False"))
(DTypeSig false "collectHeaderLines" (TyFun (TyCon "CommentIndex") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "CommentRow")))))
(DFunDef false "collectHeaderLines" ((PVar "tbl") (PVar "line")) (EMatch (EApp (EApp (EVar "M.get") (EVar "line")) (EVar "tbl")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "t") (PVar "b"))) () (EBinOp "::" (ETuple (EVar "line") (EVar "t") (EVar "b")) (EApp (EApp (EVar "collectHeaderLines") (EVar "tbl")) (EBinOp "+" (EVar "line") (ELit (LInt 1))))))))
(DTypeSig false "renderMarkdown" (TyFun (TyCon "Links") (TyFun (TyCon "PageKind") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyCon "String")))))))
(DFunDef false "renderMarkdown" ((PVar "links") (PVar "kind") (PVar "moduleName") (PVar "header") (PVar "entries")) (EBlock (DoLet false false (PVar "titleBlock") (EBinOp "++" (EBinOp "++" (ELit (LString "# ")) (EVar "moduleName")) (ELit (LString "\n\n")))) (DoLet false false (PTuple (PVar "lead") (PVar "others")) (EApp (EVar "leadParagraph") (EApp (EVar "renderDocProse") (EVar "header")))) (DoLet false false (PVar "headerBlock") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "$sec$s") (ELit (LString "\n\n"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EBinOp "++" (EBinOp "++" (EListLit (EVar "lead")) (EApp (EApp (EVar "scopeNotes") (EVar "kind")) (EVar "moduleName"))) (EListLit (EVar "others"))))))) (DoLet false false (PVar "main") (EApp (EVar "mainRun") (EVar "entries"))) (DoLet false false (PVar "tbl") (EApp (EApp (EVar "pageAnchors") (EVar "moduleName")) (EVar "entries"))) (DoExpr (EApp (EVar "stringConcat") (EBinOp "::" (EVar "titleBlock") (EBinOp "::" (EApp (EVar "primitiveLayerBanner") (EVar "kind")) (EBinOp "::" (EVar "headerBlock") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "renderRun") (EVar "links")) (EVar "tbl")) (EVar "entries")) (EVar "main")) (EListLit (EApp (EApp (EApp (EVar "renderInstancesSection") (EVar "links")) (EVar "tbl")) (EVar "entries")))))))))))
(DTypeSig false "leadParagraph" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "leadParagraph" ((PVar "prose")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\n\n"))) (EVar "prose")) (arm (PCon "Some" (PVar "at")) () (ETuple (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "at")) (EVar "prose")) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "at") (ELit (LInt 2)))) (EApp (EVar "dlen") (EVar "prose"))) (EVar "prose")))) (arm (PCon "None") () (ETuple (EVar "prose") (ELit (LString ""))))))
(DTypeSig false "scopeNotes" (TyFun (TyCon "PageKind") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "scopeNotes" ((PCon "LibraryPage") (PVar "moduleName")) (EApp (EVar "importNotes") (EVar "moduleName")))
(DFunDef false "scopeNotes" ((PCon "PreludePage") PWild) (EListLit (ELit (LString "Every file can use the names on this page without an import."))))
(DFunDef false "scopeNotes" (PWild PWild) (EListLit))
(DTypeSig false "renderRun" (TyFun (TyCon "Links") (TyFun (TyCon "AnchorTable") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "renderRun" ((PVar "links") (PVar "tbl") (PVar "entries") (PVar "run")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "underSection") (PCons (PVar "e") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "renderEntry") (EVar "underSection")) (EVar "links")) (EVar "tbl")) (EVar "entries")) (EVar "e")) (EApp (EApp (EVar "go") (EBinOp "||" (EVar "underSection") (EApp (EVar "isSection") (EVar "e")))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "False")) (EVar "run"))))
(DTypeSig false "primitiveLayerBanner" (TyFun (TyCon "PageKind") (TyCon "String")))
(DFunDef false "primitiveLayerBanner" ((PVar "kind")) (EIf (EBinOp "==" (EVar "kind") (EVar "PrimitivePage")) (ELit (LString "> These are the host primitives. They are in scope everywhere without an\n> import, and their `<type><Op>` names (`stringToUpper`, `intToString`)\n> mark them as the primitive layer. Prefer the library name where one\n> exists (`string.toUpperAscii`, `float.parse`), and reach for a name on this\n> page only when no library module covers it.\n\n")) (EIf (EVar "otherwise") (ELit (LString "")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mainRun" (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "DocEntry"))))
(DFunDef false "mainRun" ((PVar "entries")) (EApp (EVar "dropEmptySections") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EVar "isListedImpl") (EVar "e"))))) (EVar "entries"))))
(DTypeSig false "dropEmptySections" (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "DocEntry"))))
(DFunDef false "dropEmptySections" ((PList)) (EListLit))
(DFunDef false "dropEmptySections" ((PCons (PVar "e") (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EVar "isSection") (EVar "e")) (EApp (EVar "not") (EApp (EVar "startsEntry") (EVar "rest")))) (EApp (EVar "dropEmptySections") (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "e") (EApp (EVar "dropEmptySections") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "startsEntry" (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyCon "Bool")))
(DFunDef false "startsEntry" ((PList)) (EVar "False"))
(DFunDef false "startsEntry" ((PCons (PVar "e") PWild)) (EApp (EVar "not") (EApp (EVar "isSection") (EVar "e"))))
(DTypeSig false "isSection" (TyFun (TyCon "DocEntry") (TyCon "Bool")))
(DFunDef false "isSection" ((PCon "DocEntry" PWild PWild PWild PWild (PCon "KSection") PWild)) (EVar "True"))
(DFunDef false "isSection" (PWild) (EVar "False"))
(DTypeSig false "isImpl" (TyFun (TyCon "DocEntry") (TyCon "Bool")))
(DFunDef false "isImpl" ((PCon "DocEntry" PWild PWild PWild PWild (PCon "KImplOn" PWild) PWild)) (EVar "True"))
(DFunDef false "isImpl" (PWild) (EVar "False"))
(DTypeSig false "isListedImpl" (TyFun (TyCon "DocEntry") (TyCon "Bool")))
(DFunDef false "isListedImpl" ((PCon "DocEntry" (PVar "name") PWild PWild PWild (PCon "KImplOn" PWild) PWild)) (EBinOp "/=" (EApp (EVar "instanceHead") (EVar "name")) (ELit (LString ""))))
(DFunDef false "isListedImpl" (PWild) (EVar "False"))
(DTypeSig false "instanceIface" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "instanceIface" ((PVar "name")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString " "))) (EVar "name")) (arm (PCon "None") () (EVar "name")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "name")))))
(DTypeSig false "instanceHead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "instanceHead" ((PVar "name")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString " "))) (EVar "name")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "dlen") (EVar "name"))) (EVar "name")))))
(DTypeSig false "instanceKey" (TyFun (TyCon "DocEntry") (TyCon "String")))
(DFunDef false "instanceKey" ((PCon "DocEntry" PWild PWild PWild PWild (PCon "KImplOn" (PCon "Some" (PVar "hd"))) PWild)) (EVar "hd"))
(DFunDef false "instanceKey" ((PCon "DocEntry" (PVar "name") PWild PWild PWild PWild PWild)) (EApp (EVar "instanceHead") (EVar "name")))
(DTypeSig false "renderEntry" (TyFun (TyCon "Bool") (TyFun (TyCon "Links") (TyFun (TyCon "AnchorTable") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyFun (TyCon "DocEntry") (TyCon "String")))))))
(DFunDef false "renderEntry" (PWild PWild PWild PWild (PCon "DocEntry" (PVar "title") PWild PWild PWild (PCon "KSection") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "## ")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString "\n\n"))))
(DFunDef false "renderEntry" ((PVar "underSection") (PVar "links") (PVar "tbl") (PVar "entries") (PAs "e" (PCon "DocEntry" (PVar "name") (PVar "sig") (PVar "head") (PVar "doc") (PVar "kind") PWild))) (EBlock (DoLet false false (PVar "level") (EIf (EVar "underSection") (ELit (LString "### ")) (ELit (LString "## ")))) (DoLet false false (PVar "header") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "level"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`\n\n")))) (DoLet false false (PVar "headLine") (EIf (EBinOp "==" (EVar "head") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (ELit (LString "\n")) (EVar "head")))) (DoLet false false (PVar "sigBlock") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "```\n")) (EApp (EVar "$core.display") (EVar "sig"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "headLine"))) (ELit (LString "\n```\n")))) (DoLet false false (PVar "instances") (EMatch (EVar "kind") (arm (PCon "KTypeDecl") () (EApp (EApp (EVar "instanceLine") (EVar "tbl")) (EApp (EApp (EVar "instancesOf") (EVar "name")) (EVar "entries")))) (arm PWild () (ELit (LString ""))))) (DoLet false false (PVar "rendered") (EApp (EVar "renderDocProse") (EVar "doc"))) (DoLet false false (PVar "docBlock") (EIf (EBinOp "==" (EVar "rendered") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "\n")) (EVar "rendered")) (ELit (LString "\n"))))) (DoLet false false (PVar "types") (EApp (EApp (EApp (EVar "typesLine") (EFieldAccess (EVar "links") "typeAt")) (EVar "name")) (EVar "sig"))) (DoLet false false (PVar "implemented") (EIf (EBinOp "==" (EApp (EVar "inventoryKind") (EVar "e")) (EVar "InvInterface")) (EApp (EFieldAccess (EVar "links") "implementedBy") (EVar "name")) (ELit (LString "")))) (DoLet false false (PVar "source") (EApp (EApp (EVar "sourceLine") (EVar "name")) (EApp (EFieldAccess (EVar "links") "sourceOf") (EVar "e")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "header"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sigBlock"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "types"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "docBlock"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "instances"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "implemented"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "source"))) (ELit (LString "\n"))))))
(DData Private "Links" () ((variant "Links" (ConNamed (field "typeAt" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (field "sourceOf" (TyFun (TyCon "DocEntry") (TyApp (TyCon "Option") (TyCon "String")))) (field "implementedBy" (TyFun (TyCon "String") (TyCon "String")))))) ())
(DTypeSig false "ownLinks" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyCon "Links"))))
(DFunDef false "ownLinks" ((PVar "moduleName") (PVar "entries")) (ERecordCreate "Links" ((fa "typeAt" (EApp (EApp (EApp (EVar "typeTargets") (EVar "moduleName")) (EVar "entries")) (EVar "M.empty"))) (fa "sourceOf" (ELam (PWild) (EVar "None"))) (fa "implementedBy" (ELam (PWild) (ELit (LString "")))))))
(DTypeSig false "typeTargets" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "typeTargets" ((PVar "moduleName") (PVar "entries") (PVar "elsewhere")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "M.mapWithKey") (ELam (PWild (PVar "a")) (EBinOp "++" (ELit (LString "#")) (EVar "a")))) (EApp (EApp (EVar "typeAnchors") (EVar "moduleName")) (EVar "entries")))) (DoLet false false (PVar "all") (EApp (EApp (EVar "M.delete") (EApp (EVar "moduleQualifier") (EVar "moduleName"))) (EApp (EApp (EVar "M.union") (EVar "own")) (EVar "elsewhere")))) (DoExpr (ELam ((PVar "name")) (EApp (EApp (EVar "M.get") (EVar "name")) (EDictApp "all"))))))
(DTypeSig false "typeAnchors" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")))))
(DFunDef false "typeAnchors" ((PVar "moduleName") (PVar "entries")) (EBlock (DoLet false false (PVar "tbl") (EApp (EApp (EVar "pageAnchors") (EVar "moduleName")) (EVar "entries"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "entries") (EApp (EMethodRef "filter") (EVar "isTypeEntry"))) (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "entryName") (EVar "e")) (EApp (EApp (EVar "anchorOf") (EVar "tbl")) (EVar "e")))))) (EVar "M.fromList")))))
(DTypeSig false "isTypeEntry" (TyFun (TyCon "DocEntry") (TyCon "Bool")))
(DFunDef false "isTypeEntry" ((PVar "e")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isSection") (EVar "e"))) (EBinOp "||" (EBinOp "==" (EApp (EVar "inventoryKind") (EVar "e")) (EVar "InvType")) (EBinOp "==" (EApp (EVar "inventoryKind") (EVar "e")) (EVar "InvInterface")))))
(DTypeSig false "entryName" (TyFun (TyCon "DocEntry") (TyCon "String")))
(DFunDef false "entryName" ((PCon "DocEntry" (PVar "name") PWild PWild PWild PWild PWild)) (EVar "name"))
(DTypeSig false "libraryLinks" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "ModuleDoc") (TyCon "Links"))))))
(DFunDef false "libraryLinks" ((PVar "types") (PVar "homes") (PVar "implementors") (PCon "ModuleDoc" (PVar "kind") (PVar "moduleName") PWild (PVar "entries") PWild)) (EBlock (DoLet false true (PVar "sourceOf") (ELam ((PAs "e" (PCon "DocEntry" (PVar "name") PWild PWild PWild PWild (PVar "line")))) (EIf (EBinOp "==" (EVar "kind") (EVar "ProjectPage")) (EVar "None") (EBlock (DoLet false false (PVar "home") (EIf (EApp (EVar "isImpl") (EVar "e")) (EApp (EApp (EApp (EVar "M.getOr") (EVar "moduleName")) (ETuple (EVar "name") (EVar "line"))) (EVar "homes")) (EVar "moduleName"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EVar "sourceHref") (EVar "home")) (EVar "line")))))))) (DoExpr (ERecordCreate "Links" ((fa "typeAt" (EApp (EApp (EApp (EVar "typeTargets") (EVar "moduleName")) (EVar "entries")) (EVar "types"))) (fa "sourceOf" (EVar "sourceOf")) (fa "implementedBy" (ELam ((PVar "iface")) (EApp (EApp (EVar "implementedLine") (EVar "types")) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "iface")) (EVar "implementors"))))))))))
(DTypeSig false "libraryImplementors" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "libraryImplementors" ((PVar "mds")) (ELetGroup ((lgb "implementations" (clause ((PCon "ModuleDoc" PWild PWild PWild (PVar "entries") PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "instanceIface") (EApp (EVar "entryName") (EVar "e"))) (EApp (EVar "implementorName") (EVar "e"))))) (EApp (EApp (EMethodRef "filter") (EVar "isListedImpl")) (EVar "entries")))))) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "mds") (EApp (EMethodRef "filter") (ELam ((PVar "md")) (EApp (EVar "not") (EApp (EVar "isSupport") (EApp (EVar "mdName") (EVar "md"))))))) (EApp (EDictApp "flatMap") (EVar "implementations"))) (EApp (EVar "M.groupOn") (EVar "fst"))) (EApp (EVar "M.mapWithKey") (ELam (PWild (PVar "found")) (EApp (EVar "sortUnique") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "found"))))))))
(DTypeSig false "implementorName" (TyFun (TyCon "DocEntry") (TyCon "String")))
(DFunDef false "implementorName" ((PVar "e")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "instanceKey") (EVar "e"))) (DoExpr (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "__tuple"))) (EVar "key")) (arm (PCon "Some" (PVar "rest")) () (EBlock (DoLet false false (PVar "digits") (EApp (EApp (EVar "optionOr") (EVar "rest")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "__"))) (EVar "rest")))) (DoLet false false (PVar "arity") (EApp (EApp (EVar "optionOr") (ELit (LInt 2))) (EApp (EVar "stringToInt") (EVar "digits")))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "arity")) (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")) (ELit (LString "d")) (ELit (LString "e")) (ELit (LString "f")) (ELit (LString "g"))))))) (ELit (LString ")")))))) (arm (PCon "None") () (EVar "key"))))))
(DTypeSig false "sortUnique" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "sortUnique" ((PVar "names")) (EApp (EMethodRef "toList") (EApp (EVar "S.fromList") (EVar "names"))))
(DTypeSig false "implementedLine" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "implementedLine" (PWild (PList)) (ELit (LString "")))
(DFunDef false "implementedLine" ((PVar "types") (PVar "names")) (EBlock (DoLet false true (PVar "linked") (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "M.get") (EVar "n")) (EVar "types")) (arm (PCon "Some" (PVar "target")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`]("))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ")")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "\nImplemented by: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "linked")) (EVar "names"))))) (ELit (LString "\n"))))))
(DTypeSig false "sourceHref" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "sourceHref" ((PVar "moduleName") (PVar "line")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "../../stdlib/")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "."))) (ELit (LString "/"))) (EVar "moduleName")))) (ELit (LString ".mdk#L"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ""))))
(DTypeSig false "libraryTypes" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String"))))
(DFunDef false "libraryTypes" ((PVar "mds")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "found")) (EApp (EVar "describedAt") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "found"))))) (EApp (EApp (EVar "M.groupOn") (EVar "fst")) (EApp (EApp (EDictApp "flatMap") (EVar "typePages")) (EVar "mds")))))
(DTypeSig false "describedAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "describedAt" ((PVar "found")) (EMatch (ETuple (EApp (EApp (EMethodRef "filter") (EVar "snd")) (EVar "found")) (EVar "found")) (arm (POr (PTuple (PList (PTuple (PVar "target") PWild)) PWild) (PTuple (PList) (PList (PTuple (PVar "target") PWild)))) () (EApp (EVar "Some") (EVar "target"))) (arm PWild () (EVar "None"))))
(DTypeSig false "typePages" (TyFun (TyCon "ModuleDoc") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "typePages" ((PCon "ModuleDoc" (PVar "kind") (PVar "moduleName") PWild (PVar "entries") PWild)) (EBlock (DoLet false false (PVar "declared") (EApp (EVar "S.fromList") (EApp (EApp (EMethodRef "map") (EVar "entryName")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EBinOp "||" (EBinOp "==" (EVar "kind") (EVar "PreludePage")) (EApp (EVar "isTypeDecl") (EVar "e"))))) (EVar "entries"))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "anchor"))) (ETuple (EVar "name") (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "moduleName"))) (ELit (LString ".md#"))) (EApp (EVar "$core.display") (EVar "anchor"))) (ELit (LString ""))) (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "declared")))))) (EApp (EVar "M.entries") (EApp (EApp (EVar "typeAnchors") (EVar "moduleName")) (EVar "entries")))))))
(DTypeSig false "isTypeDecl" (TyFun (TyCon "DocEntry") (TyCon "Bool")))
(DFunDef false "isTypeDecl" ((PCon "DocEntry" PWild PWild PWild PWild (PCon "KTypeDecl") PWild)) (EVar "True"))
(DFunDef false "isTypeDecl" (PWild) (EVar "False"))
(DTypeSig false "implHomes" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "String"))))
(DFunDef false "implHomes" ((PVar "mds")) (ELetGroup ((lgb "homesOf" (clause ((PCon "ModuleDoc" PWild (PVar "moduleName") PWild (PVar "entries") PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PCon "DocEntry" (PVar "name") PWild PWild PWild PWild (PVar "line"))) (ETuple (ETuple (EVar "name") (EVar "line")) (EVar "moduleName")))) (EApp (EApp (EMethodRef "filter") (EVar "isImpl")) (EVar "entries")))))) (EApp (EVar "M.fromList") (EApp (EApp (EDictApp "flatMap") (EVar "homesOf")) (EVar "mds")))))
(DTypeSig true "implPageNames" (TyFun (TyCon "ModuleDoc") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "implPageNames" ((PCon "ModuleDoc" PWild PWild PWild (PVar "entries") PWild)) (ELetGroup ((lgb "pageName" (clause ((PCon "DocEntry" PWild PWild PWild PWild (PCon "KImplOn" (PCon "Some" (PVar "head"))) PWild)) (EApp (EVar "Some") (EApp (EVar "toLowerAscii") (EVar "head")))) (clause (PWild) (EVar "None")))) (EApp (EApp (EMethodRef "filterMap") (EVar "pageName")) (EVar "entries"))))
(DTypeSig false "typesLine" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "typesLine" ((PVar "typeAt") (PVar "name") (PVar "sig")) (EBlock (DoLet false true (PVar "linked") (ELam ((PVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "target")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`]("))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ")"))))) (EApp (EVar "typeAt") (EVar "n"))))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filterMap") (EVar "linked")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "name")))) (EApp (EVar "typeNames") (EVar "sig")))) (arm (PList) () (ELit (LString ""))) (arm (PVar "links") () (EBinOp "++" (EBinOp "++" (ELit (LString "\nTypes: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "links")))) (ELit (LString "\n"))))))))
(DTypeSig false "typeNames" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "typeNames" ((PVar "sig")) (EBlock (DoLet false false (PVar "constructors") (EApp (EVar "S.fromList") (EApp (EVar "constructorNames") (EVar "sig")))) (DoLet false false (PVar "bare") (EIf (EApp (EMethodRef "isEmpty") (EVar "constructors")) (EVar "sig") (EApp (EApp (EApp (EVar "replaceAll") (EVar "newtypeCtorRe")) (ELit (LString ""))) (EApp (EApp (EApp (EVar "replaceAll") (EVar "constructorRe")) (ELit (LString ""))) (EVar "sig"))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "findAll") (EVar "typeNameRe")) (EApp (EApp (EApp (EVar "replaceAll") (EVar "notTypesRe")) (ELit (LString ""))) (EVar "bare"))) (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "text")))) (EVar "unique")))))
(DTypeSig false "typeNameRe" (TyCon "Regex"))
(DFunDef false "typeNameRe" () (EApp (EVar "compileOrPanic") (ELit (LString "\\b[A-Z][A-Za-z0-9_']*"))))
(DTypeSig false "notTypesRe" (TyCon "Regex"))
(DFunDef false "notTypesRe" () (EApp (EVar "compileOrPanic") (ELit (LString "\"[^\"]*\"|<[^<>]*>|@[A-Za-z]+"))))
(DTypeSig false "sourceLine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "sourceLine" (PWild (PCon "None")) (ELit (LString "")))
(DFunDef false "sourceLine" ((PVar "name") (PCon "Some" (PVar "href"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\n[Source of `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`]("))) (EApp (EVar "$core.display") (EVar "href"))) (ELit (LString ")\n"))))
(DTypeSig false "instancesOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "DocEntry")))))
(DFunDef false "instancesOf" ((PVar "tyName") (PVar "entries")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EApp (EApp (EVar "implHeadIs") (EVar "tyName")) (EVar "e")))) (EVar "entries")))
(DTypeSig false "implHeadIs" (TyFun (TyCon "String") (TyFun (TyCon "DocEntry") (TyCon "Bool"))))
(DFunDef false "implHeadIs" ((PVar "tyName") (PCon "DocEntry" PWild PWild PWild PWild (PCon "KImplOn" (PCon "Some" (PVar "hd"))) PWild)) (EBinOp "==" (EVar "hd") (EVar "tyName")))
(DFunDef false "implHeadIs" (PWild PWild) (EVar "False"))
(DTypeSig false "instanceLine" (TyFun (TyCon "AnchorTable") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyCon "String"))))
(DFunDef false "instanceLine" (PWild (PList)) (ELit (LString "")))
(DFunDef false "instanceLine" ((PVar "tbl") (PVar "impls")) (EBinOp "++" (EBinOp "++" (ELit (LString "\nInstances: ")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "instanceRef") (EVar "tbl"))) (EVar "impls")))) (ELit (LString "\n"))))
(DTypeSig false "instanceRef" (TyFun (TyCon "AnchorTable") (TyFun (TyCon "DocEntry") (TyCon "String"))))
(DFunDef false "instanceRef" ((PVar "tbl") (PVar "e")) (EMatch (EVar "e") (arm (PCon "DocEntry" (PVar "name") PWild PWild (PVar "doc") PWild PWild) () (EBlock (DoLet false false (PVar "iface") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "instanceIface") (EVar "name"))) (ELit (LString "`")))) (DoExpr (EIf (EBinOp "==" (EVar "doc") (ELit (LString ""))) (EVar "iface") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "](#"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "anchorOf") (EVar "tbl")) (EVar "e")))) (ELit (LString ")")))))))))
(DTypeSig false "renderInstancesSection" (TyFun (TyCon "Links") (TyFun (TyCon "AnchorTable") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyCon "String")))))
(DFunDef false "renderInstancesSection" ((PVar "links") (PVar "tbl") (PVar "entries")) (EBlock (DoLet false false (PVar "listed") (EApp (EApp (EMethodRef "filter") (EVar "isListedImpl")) (EVar "entries"))) (DoLet false false (PVar "orphans") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "hasTypeEntry") (EVar "entries")) (EVar "e"))))) (EVar "listed"))) (DoLet false false (PVar "keys") (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (EVar "instanceKey")) (EVar "orphans")))) (DoLet false false (PVar "bullets") (EMatch (EVar "keys") (arm (PList) () (ELit (LString ""))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "orphanLine") (EVar "tbl")) (EVar "orphans"))) (EVar "keys"))))) (ELit (LString "\n\n")))))) (DoLet false false (PVar "documented") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "renderEntry") (EVar "True")) (EVar "links")) (EVar "tbl")) (EVar "entries"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EBinOp "/=" (EApp (EVar "entryDoc") (EVar "e")) (ELit (LString ""))))) (EVar "listed"))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "bullets") (ELit (LString ""))) (EBinOp "==" (EVar "documented") (ELit (LString "")))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "## Instances\n\n")) (EApp (EVar "$core.display") (EVar "bullets"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "documented"))) (ELit (LString "")))))))
(DTypeSig false "orphanLine" (TyFun (TyCon "AnchorTable") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "orphanLine" ((PVar "tbl") (PVar "orphans") (PVar "key")) (EBlock (DoLet false false (PVar "mine") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "instanceKey") (EVar "e")) (EVar "key")))) (EVar "orphans"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "- `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "instanceRef") (EVar "tbl"))) (EVar "mine"))))) (ELit (LString ""))))))
(DTypeSig false "hasTypeEntry" (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyFun (TyCon "DocEntry") (TyCon "Bool"))))
(DFunDef false "hasTypeEntry" ((PVar "entries") (PCon "DocEntry" PWild PWild PWild PWild (PCon "KImplOn" (PCon "Some" (PVar "hd"))) PWild)) (EApp (EApp (EDictApp "any") (ELam ((PVar "e")) (EApp (EApp (EVar "isTypeNamed") (EVar "hd")) (EVar "e")))) (EVar "entries")))
(DFunDef false "hasTypeEntry" (PWild PWild) (EVar "False"))
(DTypeSig false "isTypeNamed" (TyFun (TyCon "String") (TyFun (TyCon "DocEntry") (TyCon "Bool"))))
(DFunDef false "isTypeNamed" ((PVar "n") (PCon "DocEntry" (PVar "name") PWild PWild PWild (PCon "KTypeDecl") PWild)) (EBinOp "==" (EVar "name") (EVar "n")))
(DFunDef false "isTypeNamed" (PWild PWild) (EVar "False"))
(DTypeSig false "entryDoc" (TyFun (TyCon "DocEntry") (TyCon "String")))
(DFunDef false "entryDoc" ((PCon "DocEntry" PWild PWild PWild (PVar "doc") PWild PWild)) (EVar "doc"))
(DTypeSig true "runDoc" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "runDoc" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "src") (PVar "filename") (PVar "roots")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "computeModuleDoc") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "src")) (EVar "filename")) (EVar "roots")) (arm (PVar "md") () (EApp (EVar "renderModulePage") (EVar "md")))))
(DData Public "ModuleDoc" () ((variant "ModuleDoc" (ConPos (TyCon "PageKind") (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "String"))))) ())
(DTypeSig true "mdName" (TyFun (TyCon "ModuleDoc") (TyCon "String")))
(DFunDef false "mdName" ((PCon "ModuleDoc" PWild (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig false "docOnlyExcluded" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "docOnlyExcluded" () (EListLit (ELit (LString "__fallthrough__")) (ELit (LString "__setRef__")) (ELit (LString "setRef")) (ELit (LString "assertSnapshot")) (ELit (LString "indexError")) (ELit (LString "indexErrorAt")) (ELit (LString "sliceError")) (ELit (LString "debugStringLit")) (ELit (LString "debugCharLit")) (ELit (LString "buildFingerprint")) (ELit (LString "buildCommit")) (ELit (LString "buildDate"))))
(DTypeSig false "dropInternalExterns" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "DocEntry")))))
(DFunDef false "dropInternalExterns" ((PCon "False") (PVar "entries")) (EVar "entries"))
(DFunDef false "dropInternalExterns" ((PCon "True") (PVar "entries")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EVar "isInternalExtern") (EVar "e"))))) (EVar "entries")))
(DTypeSig false "isInternalExtern" (TyFun (TyCon "DocEntry") (TyCon "Bool")))
(DFunDef false "isInternalExtern" ((PCon "DocEntry" (PVar "name") PWild PWild PWild PWild PWild)) (EBinOp "||" (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "internalExterns")) (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "docOnlyExcluded"))))
(DTypeSig false "docModuleName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "docModuleName" ((PVar "roots") (PVar "filename")) (EMatch (EApp (EVar "reverseL") (EVar "roots")) (arm (PCons (PVar "stdlibDir") PWild) () (EBlock (DoLet false false (PVar "dir") (EApp (EVar "canonicalOrSelf") (EVar "stdlibDir"))) (DoLet false false (PVar "path") (EApp (EVar "canonicalOrSelf") (EVar "filename"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EBinOp "++" (EVar "dir") (ELit (LString "/")))) (EVar "path")) (EApp (EApp (EApp (EVar "canonicalPathId") (EListLit)) (EListLit (EVar "dir"))) (EVar "path")) (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "filename"))))))) (arm (PList) () (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "filename"))))))
(DTypeSig true "docParseError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "docParseError" ((PVar "path") (PVar "src")) (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Ok" PWild) () (EVar "None")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorLine") (EVar "e")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorCol") (EVar "e")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorMessage") (EVar "e")))) (ELit (LString "")))))))
(DTypeSig true "computeModuleDoc" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ModuleDoc"))))))))
(DFunDef false "computeModuleDoc" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "src") (PVar "filename") (PVar "roots")) (EBlock (DoLet false false (PVar "parsed") (EApp (EVar "parseWithPositions") (EVar "src"))) (DoLet false false (PVar "rawDecls") (EApp (EVar "fst") (EVar "parsed"))) (DoLet false false (PVar "positions") (EApp (EVar "positionsDecls") (EApp (EVar "snd") (EVar "parsed")))) (DoLet false false (PVar "comments") (EApp (EVar "collectComments") (EVar "src"))) (DoLet false false (PVar "schemes") (EApp (EApp (EApp (EApp (EApp (EVar "docSchemesFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "filename")) (EVar "roots")) (EVar "rawDecls"))) (DoLet false false (PVar "origins") (EApp (EApp (EApp (EApp (EVar "originTable") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "roots")) (EVar "rawDecls"))) (DoLet false false (PVar "moduleName") (EApp (EApp (EVar "docModuleName") (EVar "roots")) (EVar "filename"))) (DoLet false false (PVar "tbl") (EApp (EVar "buildCommentTbl") (EVar "comments"))) (DoLet false false (PVar "header") (EApp (EApp (EVar "moduleHeaderFrom") (EApp (EApp (EVar "firstDeclLine") (EVar "rawDecls")) (EVar "positions"))) (EVar "tbl"))) (DoLet false false (PVar "kind") (EApp (EApp (EVar "pageKindOf") (EVar "roots")) (EVar "filename"))) (DoLet false false (PVar "primitiveLayer") (EBinOp "==" (EVar "kind") (EVar "PrimitivePage"))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "dropInternalExterns") (EVar "primitiveLayer")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "extractEntries") (EVar "primitiveLayer")) (EVar "rawDecls")) (EVar "positions")) (EVar "schemes")) (EVar "origins")) (EVar "comments")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "ModuleDoc") (EVar "kind")) (EVar "moduleName")) (EVar "header")) (EApp (EApp (EVar "reexportsLast") (EApp (EApp (EVar "reexportLines") (EVar "rawDecls")) (EVar "positions"))) (EApp (EApp (EVar "insertSections") (EApp (EVar "sectionsFrom") (EVar "tbl"))) (EVar "entries")))) (EApp (EApp (EDictApp "flatMap") (EVar "declaredTypeName")) (EVar "rawDecls"))))))
(DTypeSig false "renderModulePage" (TyFun (TyCon "ModuleDoc") (TyCon "String")))
(DFunDef false "renderModulePage" ((PAs "md" (PCon "ModuleDoc" PWild (PVar "name") PWild (PVar "entries") PWild))) (EApp (EApp (EVar "renderPageWith") (EApp (EApp (EVar "ownLinks") (EVar "name")) (EVar "entries"))) (EVar "md")))
(DTypeSig false "renderPageWith" (TyFun (TyCon "Links") (TyFun (TyCon "ModuleDoc") (TyCon "String"))))
(DFunDef false "renderPageWith" ((PVar "links") (PCon "ModuleDoc" (PVar "kind") (PVar "name") (PVar "header") (PVar "entries") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "renderMarkdown") (EVar "links")) (EVar "kind")) (EVar "name")) (EVar "header")) (EVar "entries")))
(DTypeSig true "renderLibrary" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "renderLibrary" ((PVar "written")) (EBlock (DoLet false false (PVar "mds") (EApp (EVar "rebucketLibraryImpls") (EVar "written"))) (DoLet false false (PVar "types") (EApp (EVar "libraryTypes") (EVar "mds"))) (DoLet false false (PVar "homes") (EApp (EVar "implHomes") (EVar "written"))) (DoLet false false (PVar "implementors") (EApp (EVar "libraryImplementors") (EVar "written"))) (DoLet false true (PVar "page") (ELam ((PVar "md")) (EBlock (DoLet false false (PVar "links") (EApp (EApp (EApp (EApp (EVar "libraryLinks") (EVar "types")) (EVar "homes")) (EVar "implementors")) (EVar "md"))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "mdName") (EVar "md")))) (ELit (LString ".md"))) (EApp (EApp (EVar "renderPageWith") (EVar "links")) (EVar "md"))))))) (DoLet false false (PVar "names") (EMatch (EApp (EVar "indexGroups") (EVar "mds")) (arm (PList) () (EListLit)) (arm PWild () (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "namesPage"))) (ELit (LString ".md"))) (EApp (EVar "renderNames") (EVar "mds"))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "page")) (EVar "mds")) (EVar "names")) (EListLit (ETuple (ELit (LString "index.md")) (EApp (EVar "renderIndex") (EVar "mds"))) (ETuple (ELit (LString "inventory.json")) (EApp (EVar "renderInventory") (EVar "mds"))))))))
(DTypeSig false "rebucketLibraryImpls" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyApp (TyCon "List") (TyCon "ModuleDoc"))))
(DFunDef false "rebucketLibraryImpls" ((PVar "mds")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EDictApp "flatMap") (EVar "typeOwnersOf")) (EVar "mds"))) (DoLet false false (PVar "mentions") (EApp (EApp (EMethodRef "map") (EVar "moduleMentionIndex")) (EVar "mds"))) (DoLet false false (PVar "moved") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "movedFrom") (EVar "owners")) (EVar "mentions"))) (EVar "mds"))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "rebucketOne") (EVar "owners")) (EVar "mentions")) (EVar "moved"))) (EVar "mds")))))
(DTypeSig false "typeOwnersOf" (TyFun (TyCon "ModuleDoc") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "typeOwnersOf" ((PCon "ModuleDoc" PWild (PVar "n") PWild PWild (PVar "tyNames"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (ETuple (EVar "t") (EVar "n")))) (EVar "tyNames")))
(DTypeSig false "moduleMentionIndex" (TyFun (TyCon "ModuleDoc") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "moduleMentionIndex" ((PCon "ModuleDoc" PWild (PVar "n") PWild (PVar "es") PWild)) (ETuple (EVar "n") (EApp (EApp (EMethodRef "map") (EVar "entrySigOf")) (EVar "es"))))
(DTypeSig false "entrySigOf" (TyFun (TyCon "DocEntry") (TyCon "String")))
(DFunDef false "entrySigOf" ((PCon "DocEntry" PWild (PVar "sig") PWild PWild PWild PWild)) (EVar "sig"))
(DTypeSig false "ownerOfType" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "ownerOfType" ((PVar "owners") (PVar "mentions") (PVar "tyName")) (EMatch (EApp (EApp (EVar "lookup") (EVar "tyName")) (EVar "owners")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "Some") (EVar "m"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "lowered") (EApp (EVar "toLowerAscii") (EVar "tyName"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "lowered")) (EVar "mentions"))) (ELam ((PVar "sigs")) (EIf (EApp (EApp (EDictApp "any") (EApp (EVar "mentionsToken") (EVar "tyName"))) (EVar "sigs")) (EApp (EVar "Some") (EVar "lowered")) (EVar "None")))))))))
(DTypeSig false "mentionsToken" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "mentionsToken" ((PVar "needle") (PVar "hay")) (EApp (EApp (EVar "isMatch") (EApp (EVar "compileOrPanic") (EBinOp "++" (EBinOp "++" (ELit (LString "(?:^|[^A-Za-z0-9_'])")) (EApp (EVar "escape") (EVar "needle"))) (ELit (LString "(?:$|[^A-Za-z0-9_'])"))))) (EVar "hay")))
(DTypeSig false "entryTarget" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyCon "DocEntry") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "entryTarget" ((PVar "owners") (PVar "mentions") (PVar "here") (PCon "DocEntry" PWild PWild PWild PWild (PCon "KImplOn" (PCon "Some" (PVar "hd"))) PWild)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "ownerOfType") (EVar "owners")) (EVar "mentions")) (EVar "hd"))) (ELam ((PVar "m")) (EIf (EBinOp "==" (EVar "m") (EVar "here")) (EVar "None") (EApp (EVar "Some") (EVar "m"))))))
(DFunDef false "entryTarget" (PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "movedFrom" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "ModuleDoc") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry")))))))
(DFunDef false "movedFrom" ((PVar "owners") (PVar "mentions") (PCon "ModuleDoc" PWild (PVar "here") PWild (PVar "es") PWild)) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "movedEntry") (EVar "owners")) (EVar "mentions")) (EVar "here"))) (EVar "es")))
(DTypeSig false "movedEntry" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyCon "DocEntry") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry"))))))))
(DFunDef false "movedEntry" ((PVar "owners") (PVar "mentions") (PVar "here") (PVar "e")) (EMatch (EApp (EApp (EApp (EApp (EVar "entryTarget") (EVar "owners")) (EVar "mentions")) (EVar "here")) (EVar "e")) (arm (PCon "Some" (PVar "m")) () (EListLit (ETuple (EVar "m") (EVar "e")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "rebucketOne" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DocEntry"))) (TyFun (TyCon "ModuleDoc") (TyCon "ModuleDoc"))))))
(DFunDef false "rebucketOne" ((PVar "owners") (PVar "mentions") (PVar "moved") (PCon "ModuleDoc" (PVar "kind") (PVar "here") (PVar "header") (PVar "es") (PVar "tyNames"))) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EApp (EVar "isNoneDoc") (EApp (EApp (EApp (EApp (EVar "entryTarget") (EVar "owners")) (EVar "mentions")) (EVar "here")) (EVar "e"))))) (EVar "es"))) (DoLet false false (PVar "incoming") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "takeForModule") (EVar "here"))) (EVar "moved"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "ModuleDoc") (EVar "kind")) (EVar "here")) (EVar "header")) (EBinOp "++" (EVar "kept") (EVar "incoming"))) (EVar "tyNames")))))
(DTypeSig false "takeForModule" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "DocEntry")))))
(DFunDef false "takeForModule" ((PVar "here") (PTuple (PVar "m") (PVar "e"))) (EIf (EBinOp "==" (EVar "m") (EVar "here")) (EListLit (EVar "e")) (EListLit)))
(DTypeSig false "isNoneDoc" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isNoneDoc" ((PCon "None")) (EVar "True"))
(DFunDef false "isNoneDoc" (PWild) (EVar "False"))
(DTypeSig false "nonSlugRunRe" (TyCon "Regex"))
(DFunDef false "nonSlugRunRe" () (EApp (EVar "compileOrPanic") (ELit (LString "[^a-z0-9_-]+"))))
(DTypeSig false "slugifyAnchor" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "slugifyAnchor" ((PVar "name")) (EApp (EVar "stringTrimDashes") (EApp (EApp (EApp (EVar "replaceAll") (EVar "nonSlugRunRe")) (ELit (LString "-"))) (EApp (EVar "toLowerAscii") (EVar "name")))))
(DTypeAlias false "AnchorTable" () (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "String") (TyCon "String"))))
(DTypeSig false "entryTag" (TyFun (TyCon "DocEntry") (TyCon "String")))
(DFunDef false "entryTag" ((PVar "e")) (EIf (EApp (EVar "isSection") (EVar "e")) (ELit (LString "s")) (EIf (EApp (EVar "isImpl") (EVar "e")) (ELit (LString "i")) (EIf (EVar "otherwise") (ELit (LString "p")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "pageAnchors" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyCon "AnchorTable"))))
(DFunDef false "pageAnchors" ((PVar "moduleName") (PVar "entries")) (EBlock (DoLet false false (PVar "listed") (EApp (EApp (EMethodRef "filter") (EVar "isListedImpl")) (EVar "entries"))) (DoLet false false (PVar "orphans") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "hasTypeEntry") (EVar "entries")) (EVar "e"))))) (EVar "listed"))) (DoLet false false (PVar "documented") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EBinOp "/=" (EApp (EVar "entryDoc") (EVar "e")) (ELit (LString ""))))) (EVar "listed"))) (DoLet false false (PVar "main") (EApp (EVar "mainRun") (EVar "entries"))) (DoLet false false (PVar "hasInstances") (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isNilDoc") (EVar "orphans"))) (EApp (EVar "not") (EApp (EVar "isNilDoc") (EVar "documented"))))) (DoLet false false (PVar "instHead") (EIf (EVar "hasInstances") (EListLit (ETuple (ELit (LString "Instances")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (ELit (LString "h")))) (EListLit))) (DoLet false false (PVar "rows") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (EVar "moduleName") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (ELit (LString "h")))) (EApp (EApp (EMethodRef "map") (EVar "entryRow")) (EVar "main"))) (EVar "instHead")) (EApp (EApp (EMethodRef "map") (EVar "entryRow")) (EVar "documented")))) (DoExpr (EApp (EApp (EVar "assignAnchors") (EListLit)) (EVar "rows")))))
(DTypeSig false "isNilDoc" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "isNilDoc" ((PList)) (EVar "True"))
(DFunDef false "isNilDoc" (PWild) (EVar "False"))
(DTypeSig false "entryRow" (TyFun (TyCon "DocEntry") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "String"))))
(DFunDef false "entryRow" ((PVar "e")) (EMatch (EVar "e") (arm (PCon "DocEntry" (PVar "name") PWild PWild PWild PWild (PVar "line")) () (ETuple (EVar "name") (EVar "line") (EApp (EVar "entryTag") (EVar "e"))))))
(DTypeSig false "assignAnchors" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "String"))) (TyCon "AnchorTable"))))
(DFunDef false "assignAnchors" (PWild (PList)) (EListLit))
(DFunDef false "assignAnchors" ((PVar "used") (PCons (PTuple (PVar "name") (PVar "line") (PVar "tag")) (PVar "rest"))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "freshAnchor") (EVar "used")) (EApp (EVar "slugifyAnchor") (EVar "name"))) (ELit (LInt 0)))) (DoExpr (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EVar "tag") (EVar "a")) (EApp (EApp (EVar "assignAnchors") (EBinOp "::" (EVar "a") (EVar "used"))) (EVar "rest"))))))
(DTypeSig false "freshAnchor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "freshAnchor" ((PVar "used") (PVar "base") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "n")) (EBlock (DoLet false false (PVar "cand") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EVar "base") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "cand")))) (EVar "used")) (EApp (EVar "go") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "cand"))))))) (EApp (EVar "go") (EVar "start"))))
(DTypeSig false "anchorOf" (TyFun (TyCon "AnchorTable") (TyFun (TyCon "DocEntry") (TyCon "String"))))
(DFunDef false "anchorOf" ((PVar "tbl") (PVar "e")) (EMatch (EVar "e") (arm (PCon "DocEntry" (PVar "name") PWild PWild PWild PWild (PVar "line")) () (EApp (EApp (EApp (EApp (EVar "lookupAnchor") (EVar "tbl")) (EVar "name")) (EVar "line")) (EApp (EVar "entryTag") (EVar "e"))))))
(DTypeSig false "lookupAnchor" (TyFun (TyCon "AnchorTable") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "lookupAnchor" ((PVar "xs0") (PVar "name") (PVar "line") (PVar "tag")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "slugifyAnchor") (EVar "name"))) (clause ((PCons (PTuple (PVar "n") (PVar "l") (PVar "t") (PVar "a")) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "name")) (EBinOp "==" (EVar "l") (EVar "line"))) (EBinOp "==" (EVar "t") (EVar "tag"))) (EVar "a") (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "stringTrimDashes" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stringTrimDashes" ((PVar "s")) (EApp (EVar "stringTrimDashEnd") (EApp (EVar "stringTrimDashStart") (EVar "s"))))
(DTypeSig false "stringTrimDashStart" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stringTrimDashStart" ((PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "s")) (EApp (EVar "stringTrimDashStart") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "dlen") (EVar "s"))) (EVar "s"))) (EVar "s")))
(DTypeSig false "stringTrimDashEnd" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stringTrimDashEnd" ((PVar "s")) (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "dlen") (EVar "s")) (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EApp (EVar "dlen") (EVar "s")) (ELit (LInt 1)))) (EApp (EVar "dlen") (EVar "s"))) (EVar "s")) (ELit (LString "-")))) (EApp (EVar "stringTrimDashEnd") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "dlen") (EVar "s")) (ELit (LInt 1)))) (EVar "s"))) (EVar "s")))
(DTypeSig false "renderInventory" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyCon "String")))
(DFunDef false "renderInventory" ((PVar "mds")) (EBinOp "++" (EBinOp "++" (ELit (LString "[\n")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ",\n"))) (EApp (EApp (EMethodRef "map") (EVar "render")) (EApp (EApp (EDictApp "flatMap") (EVar "inventoryEntriesFor")) (EVar "mds")))))) (ELit (LString "\n]\n"))))
(DTypeSig false "inventoryEntriesFor" (TyFun (TyCon "ModuleDoc") (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "inventoryEntriesFor" ((PCon "ModuleDoc" (PVar "kind") (PVar "moduleName") PWild (PVar "entries") PWild)) (EBlock (DoLet false false (PVar "tbl") (EApp (EApp (EVar "pageAnchors") (EVar "moduleName")) (EVar "entries"))) (DoLet false false (PVar "exported") (EApp (EVar "S.fromList") (EApp (EApp (EDictApp "flatMap") (EVar "exportedNames")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isSection") (EVar "e"))) (EApp (EVar "not") (EApp (EVar "isImpl") (EVar "e")))))) (EVar "entries"))))) (DoLet false false (PVar "held") (EApp (EApp (EApp (EVar "heldAliases") (EVar "kind")) (EVar "moduleName")) (EVar "exported"))) (DoLet false false (PVar "headed") (EApp (EVar "headedNames") (EVar "entries"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EIf (EApp (EVar "isSection") (EVar "e")) (EListLit) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "inventoryJson") (EVar "moduleName")) (EApp (EApp (EApp (EVar "inventoryAnchor") (EVar "tbl")) (EVar "entries")) (EVar "e"))) (EVar "held"))) (EApp (EApp (EVar "inventoryRows") (EVar "headed")) (EVar "e")))))) (EVar "entries")))))
(DData Private "InventoryRow" () ((variant "InventoryRow" (ConNamed (field "name" (TyCon "String")) (field "kind" (TyCon "InventoryKind")) (field "signature" (TyCon "String")) (field "call" (TyCon "String")) (field "summary" (TyCon "String")) (field "doc" (TyCon "String")) (field "within" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Private "InventoryKind" () ((variant "InvValue" (ConPos)) (variant "InvType" (ConPos)) (variant "InvInterface" (ConPos)) (variant "InvMethod" (ConPos)) (variant "InvInstance" (ConPos))) ())
(DImpl true "Eq" ((TyCon "InventoryKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InvValue") (PCon "InvValue")) () (EVar "True")) (arm (PTuple (PCon "InvType") (PCon "InvType")) () (EVar "True")) (arm (PTuple (PCon "InvInterface") (PCon "InvInterface")) () (EVar "True")) (arm (PTuple (PCon "InvMethod") (PCon "InvMethod")) () (EVar "True")) (arm (PTuple (PCon "InvInstance") (PCon "InvInstance")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "inventoryKindName" (TyFun (TyCon "InventoryKind") (TyCon "String")))
(DFunDef false "inventoryKindName" ((PCon "InvValue")) (ELit (LString "value")))
(DFunDef false "inventoryKindName" ((PCon "InvType")) (ELit (LString "type")))
(DFunDef false "inventoryKindName" ((PCon "InvInterface")) (ELit (LString "interface")))
(DFunDef false "inventoryKindName" ((PCon "InvMethod")) (ELit (LString "method")))
(DFunDef false "inventoryKindName" ((PCon "InvInstance")) (ELit (LString "instance")))
(DTypeSig false "inventoryRows" (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyFun (TyCon "DocEntry") (TyApp (TyCon "List") (TyCon "InventoryRow")))))
(DFunDef false "inventoryRows" ((PVar "headed") (PAs "e" (PCon "DocEntry" (PVar "name") (PVar "sig") (PVar "head") (PVar "doc") PWild PWild))) (EBlock (DoLet false false (PVar "prose") (EApp (EVar "renderDocProse") (EVar "doc"))) (DoLet false false (PVar "own") (ERecordCreate "InventoryRow" ((fa "name" (EVar "name")) (fa "kind" (EApp (EVar "inventoryKind") (EVar "e"))) (fa "signature" (EVar "sig")) (fa "call" (EVar "head")) (fa "summary" (EApp (EVar "firstSentence") (EVar "prose"))) (fa "doc" (EVar "prose")) (fa "within" (EVar "None"))))) (DoExpr (EBinOp "::" (EVar "own") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "methodInventoryRow") (EVar "name")) (EVar "prose"))) (EApp (EApp (EVar "unheadedMethods") (EVar "headed")) (EVar "sig")))))))
(DTypeSig false "inventoryKind" (TyFun (TyCon "DocEntry") (TyCon "InventoryKind")))
(DFunDef false "inventoryKind" ((PCon "DocEntry" PWild PWild PWild PWild (PCon "KTypeDecl") PWild)) (EVar "InvType"))
(DFunDef false "inventoryKind" ((PCon "DocEntry" PWild PWild PWild PWild (PCon "KImplOn" PWild) PWild)) (EVar "InvInstance"))
(DFunDef false "inventoryKind" ((PCon "DocEntry" (PVar "name") (PVar "sig") PWild PWild PWild PWild)) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "interface "))) (EVar "sig")) (EVar "InvInterface") (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "type "))) (EVar "sig")) (EApp (EVar "startsCapital") (EVar "name"))) (EVar "InvType") (EIf (EVar "otherwise") (EVar "InvValue") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "startsCapital" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsCapital" ((PVar "name")) (EApp (EApp (EVar "isMatch") (EVar "capitalRe")) (EVar "name")))
(DTypeSig false "capitalRe" (TyCon "Regex"))
(DFunDef false "capitalRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^[A-Z]"))))
(DTypeSig false "methodInventoryRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "InventoryRow")))))
(DFunDef false "methodInventoryRow" ((PVar "iface") (PVar "prose") (PTuple (PVar "name") (PVar "ty"))) (EBlock (DoLet false false (PVar "naming") (EApp (EApp (EDictApp "find") (ELam ((PVar "s")) (EBinOp "||" (EApp (EApp (EVar "Str.contains") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`")))) (EVar "s")) (EApp (EApp (EVar "Str.contains") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ")))) (EVar "s"))))) (EApp (EVar "proseSentences") (EVar "prose")))) (DoExpr (ERecordCreate "InventoryRow" ((fa "name" (EVar "name")) (fa "kind" (EVar "InvMethod")) (fa "signature" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "")))) (fa "call" (ELit (LString ""))) (fa "summary" (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "firstSentence") (EVar "prose")))) (EVar "naming"))) (fa "doc" (ELit (LString ""))) (fa "within" (EApp (EVar "Some") (EVar "iface"))))))))
(DTypeSig false "proseSentences" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "proseSentences" ((PVar "prose")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "split") (ELit (LString "\n\n"))) (EVar "prose")) (EApp (EMethodRef "filter") (EBinOp "<<" (EVar "not") (EApp (EVar "startsWith") (ELit (LString "```")))))) (EApp (EDictApp "flatMap") (EVar "sentencesOf"))))
(DTypeSig false "sentencesOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "sentencesOf" ((PLit (LString ""))) (EListLit))
(DFunDef false "sentencesOf" ((PVar "text")) (EBlock (DoLet false false (PVar "cut") (EApp (EVar "firstSentenceCut") (EVar "text"))) (DoExpr (EBinOp "::" (EApp (EVar "firstSentence") (EVar "text")) (EApp (EVar "sentencesOf") (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (EVar "cut")) (EApp (EVar "dlen") (EVar "text"))) (EVar "text"))))))))
(DTypeSig false "inventoryJson" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "InventoryRow") (TyCon "Json"))))))
(DFunDef false "inventoryJson" ((PVar "moduleName") (PVar "anchor") (PVar "held") (PVar "row")) (EBlock (DoLet false true (PVar "text") (ELam ((PVar "key")) (ELam ((PVar "value")) (EIf (EBinOp "==" (EVar "value") (ELit (LString ""))) (EListLit) (EListLit (ETuple (EVar "key") (EApp (EVar "JString") (EVar "value")))))))) (DoLet false false (PVar "parent") (EMatch (EFieldAccess (EVar "row") "within") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "iface")) () (EListLit (ETuple (ELit (LString "parent")) (EApp (EVar "JString") (EVar "iface"))))))) (DoLet false false (PVar "aliases") (EMatch (EApp (EApp (EVar "foreignNames") (EVar "held")) (EVar "row")) (arm (PList) () (EListLit)) (arm (PVar "names") () (EListLit (ETuple (ELit (LString "aliases")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "names")))))))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "module")) (EApp (EVar "JString") (EVar "moduleName"))) (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EFieldAccess (EVar "row") "name"))) (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (EApp (EVar "inventoryKindName") (EFieldAccess (EVar "row") "kind")))) (ETuple (ELit (LString "signature")) (EApp (EVar "JString") (EFieldAccess (EVar "row") "signature")))) (EApp (EApp (EVar "text") (ELit (LString "call"))) (EFieldAccess (EVar "row") "call"))) (EVar "parent")) (EApp (EApp (EVar "text") (ELit (LString "summary"))) (EFieldAccess (EVar "row") "summary"))) (EApp (EApp (EVar "text") (ELit (LString "doc"))) (EFieldAccess (EVar "row") "doc"))) (EVar "aliases")) (EListLit (ETuple (ELit (LString "page")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "moduleName"))) (ELit (LString ".md"))))) (ETuple (ELit (LString "anchor")) (EApp (EVar "JString") (EVar "anchor")))))))))
(DTypeSig false "inventoryAnchor" (TyFun (TyCon "AnchorTable") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyFun (TyCon "DocEntry") (TyCon "String")))))
(DFunDef false "inventoryAnchor" ((PVar "tbl") (PVar "entries") (PVar "e")) (EIf (EBinOp "&&" (EApp (EVar "isListedImpl") (EVar "e")) (EBinOp "==" (EApp (EVar "entryDoc") (EVar "e")) (ELit (LString "")))) (EBlock (DoLet false false (PVar "owner") (EApp (EApp (EDictApp "find") (EApp (EVar "isTypeNamed") (EApp (EVar "instanceKey") (EVar "e")))) (EVar "entries"))) (DoExpr (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "slugifyAnchor") (ELit (LString "Instances"))))) (EApp (EApp (EMethodRef "map") (EApp (EVar "anchorOf") (EVar "tbl"))) (EVar "owner"))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "anchorOf") (EVar "tbl")) (EVar "e")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "exportedNames" (TyFun (TyCon "DocEntry") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exportedNames" ((PCon "DocEntry" (PVar "name") (PVar "sig") PWild PWild PWild PWild)) (EBinOp "::" (EVar "name") (EBinOp "++" (EApp (EVar "constructorNames") (EVar "sig")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "typedMethods") (EVar "sig"))))))
(DTypeSig false "constructorNames" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constructorNames" ((PVar "sig")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "data "))) (EVar "sig")) (EApp (EApp (EVar "startsWith") (ELit (LString "newtype "))) (EVar "sig"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EFieldAccess (EVar "m") "start") (ELit (LInt 4)))) (EFieldAccess (EVar "m") "end")) (EVar "sig")))) (EApp (EApp (EVar "findAll") (EVar "constructorRe")) (EVar "sig"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EApp (EApp (EVar "stringSlice") (EFieldAccess (EVar "m") "start")) (EFieldAccess (EVar "m") "end")) (EVar "sig"))))))) (EApp (EApp (EVar "findAll") (EVar "newtypeCtorRe")) (EVar "sig")))) (EListLit)))
(DTypeSig false "constructorRe" (TyCon "Regex"))
(DFunDef false "constructorRe" () (EApp (EVar "compileOrPanic") (ELit (LString "(?m)^  [=|] [A-Z][A-Za-z0-9_']*"))))
(DTypeSig false "newtypeCtorRe" (TyCon "Regex"))
(DFunDef false "newtypeCtorRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^newtype [^=]*= [A-Z][A-Za-z0-9_']*"))))
(DTypeSig false "heldAliases" (TyFun (TyCon "PageKind") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "heldAliases" ((PVar "kind") (PVar "moduleName") (PVar "exported")) (EBlock (DoLet false false (PVar "prelude") (EBinOp "||" (EBinOp "==" (EVar "kind") (EVar "PreludePage")) (EBinOp "==" (EVar "kind") (EVar "PrimitivePage")))) (DoLet false false (PVar "id") (EIf (EBinOp "==" (EVar "kind") (EVar "ProjectPage")) (ELit (LString "")) (EVar "moduleName"))) (DoExpr (EBinOp "|>" (EBinOp "++" (EIf (EVar "prelude") (EVar "preludeAliases") (EListLit)) (EApp (EVar "exportAliases") (EVar "id"))) (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "written") (PVar "answer"))) (EBinOp "&&" (EApp (EApp (EVar "S.has") (EVar "answer")) (EVar "exported")) (EApp (EVar "not") (EApp (EApp (EVar "S.has") (EVar "written")) (EVar "exported"))))))))))
(DTypeSig false "foreignNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "InventoryRow") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "foreignNames" ((PVar "held") (PVar "row")) (EBlock (DoLet false false (PVar "own") (EMatch (EFieldAccess (EVar "row") "kind") (arm (PCon "InvInstance") () (EListLit)) (arm (PCon "InvType") () (EBinOp "::" (EFieldAccess (EVar "row") "name") (EApp (EVar "constructorNames") (EFieldAccess (EVar "row") "signature")))) (arm PWild () (EListLit (EFieldAccess (EVar "row") "name"))))) (DoExpr (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "answer"))) (EApp (EApp (EDictApp "elem") (EVar "answer")) (EVar "own")))) (EVar "held")))))))
(DTypeSig false "renderIndex" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyCon "String")))
(DFunDef false "renderIndex" ((PVar "mds")) (EMatch (EApp (EVar "indexGroups") (EVar "mds")) (arm (PList) () (EApp (EVar "stringConcat") (EBinOp "::" (ELit (LString "# Library Index\n\n")) (EApp (EApp (EMethodRef "map") (EApp (EVar "renderIndexModule") (ELit (LInt 2)))) (EVar "mds"))))) (arm (PVar "groups") () (EApp (EVar "stringConcat") (EBinOp "++" (EListLit (ELit (LString "# Library Index\n\n")) (EVar "indexLead") (ELit (LString "## Modules by purpose\n\n"))) (EApp (EApp (EMethodRef "map") (EVar "renderIndexGroup")) (EVar "groups")))))))
(DTypeSig false "namesPage" (TyCon "String"))
(DFunDef false "namesPage" () (ELit (LString "all-names")))
(DTypeSig false "renderNames" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyCon "String")))
(DFunDef false "renderNames" ((PVar "mds")) (EApp (EVar "stringConcat") (EBinOp "++" (EListLit (ELit (LString "# Names by Module\n\n")) (EVar "namesLead")) (EApp (EApp (EMethodRef "map") (EApp (EVar "renderIndexModule") (ELit (LInt 2)))) (EVar "mds")))))
(DTypeSig false "namesLead" (TyCon "String"))
(DFunDef false "namesLead" () (ELit (LString "Each name in the library, with its type or its declaration, under the module that has it. The [library index](index.md) lists the modules by purpose.\n\n")))
(DTypeSig false "indexLead" (TyCon "String"))
(DFunDef false "indexLead" () (ELit (LString "Each module has a page, which also shows how to import it. To find a function by the job it does, start from the guide's [table of common tasks](../guide/06-working-with-data.md#how-do-i). [Names by module](all-names.md) lists every name with its type.\n\n<a id=\"names-by-module\"></a>\n\n")))
(DTypeSig false "indexGroups" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "ModuleDoc"))))))
(DFunDef false "indexGroups" ((PVar "mds")) (EBlock (DoLet false false (PVar "library") (EApp (EApp (EMethodRef "filter") (EVar "isLibraryModule")) (EVar "mds"))) (DoLet false false (PVar "byName") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "md")) (ETuple (EApp (EVar "mdName") (EVar "md")) (EVar "md")))) (EVar "library")))) (DoLet false false (PVar "grouped") (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (ETuple (EFieldAccess (EVar "g") "title") (EFieldAccess (EVar "g") "note") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "m") PWild)) (EApp (EApp (EVar "M.get") (EVar "m")) (EVar "byName")))) (EFieldAccess (EVar "g") "modules"))))) (EVar "moduleGroups"))) (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "md")) (EApp (EVar "isNone") (EApp (EVar "membersShown") (EApp (EVar "mdName") (EVar "md")))))) (EVar "library"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild PWild (PVar "members"))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "members"))))) (EBinOp "++" (EVar "grouped") (EListLit (ETuple (EVar "ungroupedTitle") (ELit (LString "")) (EVar "others"))))))))
(DTypeSig false "isLibraryModule" (TyFun (TyCon "ModuleDoc") (TyCon "Bool")))
(DFunDef false "isLibraryModule" ((PCon "ModuleDoc" (PVar "kind") PWild PWild PWild PWild)) (EBinOp "/=" (EVar "kind") (EVar "ProjectPage")))
(DTypeSig false "renderIndexGroup" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "ModuleDoc"))) (TyCon "String")))
(DFunDef false "renderIndexGroup" ((PTuple (PVar "title") (PVar "note") (PVar "members"))) (EBlock (DoLet false false (PVar "noteBlock") (EIf (EBinOp "==" (EVar "note") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EVar "note") (ELit (LString "\n\n"))))) (DoLet false true (PVar "row") (ELam ((PCon "ModuleDoc" PWild (PVar "name") (PVar "header") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "* [`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`]("))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".md): "))) (EApp (EVar "$core.display") (EApp (EVar "firstSentence") (EApp (EVar "renderDocProse") (EVar "header"))))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "### ")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString "\n\n"))) (EApp (EVar "$core.display") (EVar "noteBlock"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EVar "row")) (EVar "members"))))) (ELit (LString "\n\n"))))))
(DTypeSig false "renderIndexModule" (TyFun (TyCon "Int") (TyFun (TyCon "ModuleDoc") (TyCon "String"))))
(DFunDef false "renderIndexModule" ((PVar "level") (PCon "ModuleDoc" PWild (PVar "name") (PVar "header") (PVar "entries") PWild)) (EBlock (DoLet false false (PVar "head") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "Str.repeat") (EVar "level")) (ELit (LString "#"))))) (ELit (LString " [`"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`]("))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".md)\n\n")))) (DoLet false false (PVar "summary") (EApp (EVar "firstSentence") (EApp (EVar "renderDocProse") (EVar "header")))) (DoLet false false (PVar "summaryBlock") (EIf (EBinOp "==" (EVar "summary") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EVar "summary") (ELit (LString "\n\n"))))) (DoLet false false (PVar "listed") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isImpl") (EVar "e"))) (EApp (EVar "not") (EApp (EVar "isSection") (EVar "e")))))) (EVar "entries"))) (DoLet false false (PVar "tbl") (EApp (EApp (EVar "pageAnchors") (EVar "name")) (EVar "entries"))) (DoLet false false (PVar "links") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "renderIndexLink") (EVar "name")) (EVar "tbl")) (EApp (EVar "headedNames") (EVar "entries")))) (EVar "listed")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "summaryBlock"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "links"))) (ELit (LString "\n\n"))))))
(DTypeSig false "renderIndexLink" (TyFun (TyCon "String") (TyFun (TyCon "AnchorTable") (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyFun (TyCon "DocEntry") (TyCon "String"))))))
(DFunDef false "renderIndexLink" ((PVar "moduleName") (PVar "tbl") (PVar "headed") (PVar "e")) (EMatch (EVar "e") (arm (PCon "DocEntry" (PVar "name") (PVar "sig") PWild PWild PWild PWild) () (EBlock (DoLet false false (PVar "target") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "moduleName"))) (ELit (LString ".md#"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "anchorOf") (EVar "tbl")) (EVar "e")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "- [`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`]("))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ")"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "indexSignature") (EVar "name")) (EVar "sig")))) (ELit (LString ""))) (EApp (EApp (EApp (EVar "indexMethodRows") (EVar "headed")) (EVar "target")) (EVar "sig")))))))))
(DTypeSig false "indexMethodRows" (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "indexMethodRows" ((PVar "headed") (PVar "target") (PVar "sig")) (EApp (EApp (EMethodRef "map") (EApp (EVar "methodRow") (EVar "target"))) (EApp (EApp (EVar "unheadedMethods") (EVar "headed")) (EVar "sig"))))
(DTypeSig false "headedNames" (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "S.Set") (TyCon "String"))))
(DFunDef false "headedNames" ((PVar "entries")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "entries") (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isImpl") (EVar "e"))) (EApp (EVar "not") (EApp (EVar "isSection") (EVar "e"))))))) (EApp (EMethodRef "map") (ELam ((PCon "DocEntry" (PVar "name") PWild PWild PWild PWild PWild)) (EVar "name")))) (EVar "S.fromList")))
(DTypeSig false "unheadedMethods" (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "unheadedMethods" ((PVar "headed") (PVar "sig")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "name") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "headed"))))) (EApp (EVar "typedMethods") (EVar "sig"))))
(DTypeSig false "typedMethods" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "typedMethods" ((PVar "sig")) (EMatch (EApp (EVar "splitNl") (EVar "sig")) (arm (PCons (PVar "first") (PVar "methods")) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "interface "))) (EVar "first")))) (EBlock (DoLet false false (PVar "goal") (EApp (EVar "interfaceGoal") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 10))) (EApp (EVar "dlen") (EVar "first"))) (EVar "first")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "ty"))) (ETuple (EVar "name") (EApp (EApp (EVar "constrainedBy") (EVar "goal")) (EVar "ty"))))) (EApp (EApp (EMethodRef "filterMap") (EVar "methodOf")) (EVar "methods")))))) (arm PWild () (EListLit))))
(DTypeSig false "methodRow" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String"))))
(DFunDef false "methodRow" ((PVar "target") (PTuple (PVar "name") (PVar "ty"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  - [`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`]("))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "): `"))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "`"))))
(DTypeSig false "methodOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "methodOf" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stringIndexOf") (ELit (LString " : "))) (EVar "line"))) (ELam ((PVar "at")) (ELet false (PVar "ty") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "at") (ELit (LInt 3)))) (EApp (EVar "dlen") (EVar "line"))) (EVar "line")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "  "))) (EVar "line")) (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EVar "at")) (EVar "line")) (EApp (EApp (EVar "optionOr") (EVar "ty")) (EApp (EApp (EVar "stripSuffix") (EVar "defaultNote")) (EVar "ty"))))) (EVar "None"))))))
(DTypeSig false "constrainedBy" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "constrainedBy" ((PVar "goal") (PVar "ty")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString " => "))) (EVar "ty")) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "")))) (arm (PCon "Some" (PVar "at")) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "at")) (EVar "ty"))) (DoLet false false (PVar "bare") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "("))) (EVar "own")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EBinOp "-" (EApp (EVar "dlen") (EVar "own")) (ELit (LInt 1)))) (EVar "own")) (EVar "own"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "bare"))) (ELit (LString ") => "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "at") (ELit (LInt 4)))) (EApp (EVar "dlen") (EVar "ty"))) (EVar "ty")))) (ELit (LString ""))))))))
(DTypeSig false "interfaceGoal" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "interfaceGoal" ((PVar "head")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "goalWords") (ELit (LInt 0))) (EApp (EApp (EVar "split") (ELit (LString " "))) (EVar "head")))))
(DTypeSig false "goalWords" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "goalWords" (PWild (PList)) (EListLit))
(DFunDef false "goalWords" ((PVar "depth") (PCons (PVar "word") (PVar "rest"))) (EBlock (DoLet false false (PVar "after") (EBinOp "-" (EBinOp "+" (EVar "depth") (EApp (EApp (EVar "countWhere") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "("))))) (EVar "word"))) (EApp (EApp (EVar "countWhere") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar ")"))))) (EVar "word")))) (DoExpr (EIf (EBinOp ">" (EVar "depth") (ELit (LInt 0))) (EApp (EApp (EVar "goalWords") (EVar "after")) (EVar "rest")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "("))) (EVar "word")) (EBinOp "::" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "dlen") (EVar "word"))) (EVar "word")) (EApp (EApp (EVar "goalWords") (EVar "after")) (EVar "rest"))) (EBinOp "::" (EVar "word") (EApp (EApp (EVar "goalWords") (EVar "after")) (EVar "rest"))))))))
(DTypeSig false "indexSignature" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "indexSignature" ((PVar "name") (PVar "sig")) (EMatch (EApp (EVar "splitNl") (EVar "sig")) (arm (PList) () (ELit (LString ""))) (arm (PCons (PVar "first") PWild) () (EBlock (DoLet false false (PVar "own") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : ")))) (DoExpr (EIf (EBinOp "==" (EVar "first") (ELit (LString ""))) (ELit (LString "")) (EIf (EApp (EApp (EVar "startsWith") (EVar "own")) (EVar "first")) (EBinOp "++" (EBinOp "++" (ELit (LString ": `")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "dlen") (EVar "own"))) (EApp (EVar "dlen") (EVar "first"))) (EVar "first")))) (ELit (LString "`"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ": `")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "indexConstructors") (EVar "sig")))) (ELit (LString "`"))))))))))
(DTypeSig false "indexConstructors" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "indexConstructors" ((PVar "sig")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "splitNl") (EVar "sig")) (EApp (EMethodRef "filter") (ELam ((PVar "line")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "  = "))) (EVar "line")) (EApp (EApp (EVar "startsWith") (ELit (LString "  | "))) (EVar "line")))))) (EApp (EMethodRef "map") (EApp (EVar "Str.drop") (ELit (LInt 1))))) (EVar "stringConcat")))
(DTypeSig false "periodRe" (TyCon "Regex"))
(DFunDef false "periodRe" () (EApp (EVar "compileOrPanic") (ELit (LString "\\."))))
(DTypeSig false "newlineRe" (TyCon "Regex"))
(DFunDef false "newlineRe" () (EApp (EVar "compileOrPanic") (ELit (LString "\\n"))))
(DTypeSig false "firstSentence" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstSentence" ((PVar "prose")) (EBlock (DoLet false false (PVar "cut") (EApp (EVar "firstSentenceCut") (EVar "prose"))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EVar "splitNl") (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "cut")) (EVar "prose"))))))))
(DTypeSig false "firstSentenceCut" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "firstSentenceCut" ((PVar "prose")) (EMatch (EApp (EApp (EVar "sentenceEndAt") (EVar "prose")) (EApp (EApp (EVar "findAll") (EVar "periodRe")) (EVar "prose"))) (arm (PCon "Some" (PVar "cut")) () (EVar "cut")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "findMatch") (EVar "newlineRe")) (EVar "prose")) (arm (PCon "Some" (PVar "m")) () (EFieldAccess (EVar "m") "start")) (arm (PCon "None") () (EApp (EVar "dlen") (EVar "prose")))))))
(DTypeSig false "sentenceEndAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Match")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "sentenceEndAt" ((PVar "prose") (PVar "matches")) (EApp (EApp (EVar "findMap") (EApp (EVar "sentenceEnd") (EVar "prose"))) (EVar "matches")))
(DTypeSig false "sentenceEnd" (TyFun (TyCon "String") (TyFun (TyCon "Match") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "sentenceEnd" ((PVar "prose") (PVar "m")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp ">=" (EFieldAccess (EVar "m") "end") (EApp (EVar "dlen") (EVar "prose"))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EFieldAccess (EVar "m") "end")) (EBinOp "+" (EFieldAccess (EVar "m") "end") (ELit (LInt 1)))) (EVar "prose")) (ELit (LString " ")))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EFieldAccess (EVar "m") "end")) (EBinOp "+" (EFieldAccess (EVar "m") "end") (ELit (LInt 1)))) (EVar "prose")) (ELit (LString "\n")))) (EApp (EVar "Some") (EFieldAccess (EVar "m") "end")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "docSchemesFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))))
(DFunDef false "docSchemesFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "filename") (PVar "roots") (PVar "_rawUser")) (EMatch (EApp (EVar "projectEntrySchemes") (EApp (EApp (EApp (EApp (EApp (EVar "freshLoad") (ELam (PWild) (EVar "None"))) (EVar "filename")) (EVar "roots")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "loadFailureText") (EVar "filename")) (EVar "roots")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))) (DoExpr (EListLit)))) (arm (PCon "Some" (PVar "schemes")) () (EApp (EVar "pubSchemes") (EVar "schemes")))))
(DTypeSig false "loadFailureText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "loadFailureText" ((PVar "filename") (PVar "roots")) (EMatch (EApp (EApp (EApp (EVar "loadProgramFilesLocatedE") (ELam (PWild) (EVar "None"))) (EVar "filename")) (EVar "roots")) (arm (PCon "Err" (PVar "le")) () (EApp (EApp (EApp (EApp (EApp (EVar "loadErrorText") (EApp (EApp (EApp (EVar "option") (ELam (PWild PWild) (EListLit))) (EVar "judgeText")) (EApp (EVar "last") (EVar "roots")))) (EApp (EVar "last") (EVar "roots"))) (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readSource") (EVar "filename")))) (EVar "filename")) (EVar "le"))) (arm (PCon "Ok" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "medaka doc: '")) (EApp (EVar "$core.display") (EVar "filename"))) (ELit (LString "' has an unresolved import graph (missing or cyclic import) — signatures unavailable"))))))
