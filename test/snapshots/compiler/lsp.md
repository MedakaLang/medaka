# META
source_lines=3435
stages=DESUGAR,MARK
# SOURCE
import support.diag_codes.{DiagCode(..), codeText}
import tools.request_id.{requestIdIn}
import tools.syntax_queries.{
  strictDocumentSymbols, symbolsFromRecovered, wholeLineRange, innerDecl,
  jPosition, jRange
}
import tools.snapshot_syntax.{
  PreparedSyntax, parseSnapshotSyntax, prepareSnapshotSyntaxWithCheckedDecls,
  defaultParseOptions, snapshotSyntaxSource
}
import tools.syntax_cache.{
  SyntaxCache, emptySyntaxCache, defaultSyntaxCacheLimits, lookupSyntax,
  insertSyntax, invalidateSyntax, syntaxCacheEntryLimit
}
import frontend.syntax_source.{
  syntaxStructural, syntaxIndex, syntaxTokens, syntaxTokenSpans, SourceSpan(..)
}
import frontend.parse_result.{parsedDecls, parsedPositions}

import tools.lsp_diagnostics.{
  diagnosticJsonOr, diagnosticWithRange, parseDiagnosticJson,
  parseDiagnosticActions, snapshotJson
}
import tools.source_snapshot.{
  SourceSnapshot, SourceRevision(..), SnapshotId(..), makeSnapshot
}
import frontend.parse_diagnostic.{diagnosticCode, diagnosticLoc}
import driver.parse_diag_adapter.{parseDiagnosticToDiag}
-- lint-disable-file rule-duplicate-body
-- (A handful of small pure cursor/env helpers here — identifierAt/
--  prefixBefore/lookupSchemeL/jHover/… — are intentionally mirrored in
--  compiler/entries/playground_main.mdk, which cannot import this module: doing so
--  drags tools.fmt + io into that entry's graph and trips a pre-existing
--  multi-module flat-union conflation.  The duplication is deliberate; see the
--  note atop playground_main.mdk.)
-- compiler/tools/lsp.mdk — self-hosted Language Server (Stage 4 Phase B.10)
--
-- Slices B.10.0 + B.10.1:
--   B.10.0 — JSON-RPC-over-stdio skeleton: Content-Length framing, the
--            `initialize` handshake, `shutdown`, `exit`.
--   B.10.1 — textDocument/didOpen + didChange → publishDiagnostics
--            (decl-level fidelity; the compiler AST is location-stripped so
--            resolve/typecheck diagnostics span the whole document, parse
--            errors use parseResult's located line/col).
--
-- Framing (`Content-Length: N\r\n\r\n` then exactly
-- N body bytes) and the initialize capability set, but only advertises
-- what B.10 implements: textDocumentSync = Full (1).  Hover/completion/
-- definition/symbols/highlight/inlay and the ELoc expr-level ranges are LATER
-- slices and are deliberately NOT advertised here.
--
-- The runtime/core prelude sources are threaded in from the driver
-- (lsp_main.mdk reads them once at startup) so `analyze` can run the full
-- resolve+typecheck pipeline per document.

import array.{get as arrayGet, sliceClamped}
import json.{
  Json(..),
  jObject,
  jArray,
  render,
  parse,
  get,
  asString,
  asInt,
  asArray,
}
import driver.interface_files.{
  PreludeInputs(..), FactReceipt, shippedInputs, stdlibModuleParser,
  seedSessionFacts
}
import driver.diagnostics.{
  Diag(..),
  DiagId(..),
  diagIdIsSyntax,
  eachPlace,
  Severity(..),
  mkDiag,
  fileFront,
  FrontOutput(..),
  analyzeProjectKeyedSources,
  SourcesAnalysis(..),
  loadErrorDiag,
  withOverrideNotes,
  projectEntryAnalysisOr,
  ProjectLoad(..),
  rootsOwnership,
  checkQuery,
  GraphId,
  graphIdSame,
  stdlibExportsReader,
  clearProjectPassEntries,
  internalFrontWalk,
}
import driver.loader.{
  LoadError(..), isPreludeFile, stdlibHolds, entryFileFrom, parseCachedLocated,
  retainParsed, clearLoadedSourceRecords, GraphJudged, judgeGraphFrom,
  overrideNotesOf, targetSearchRootsOf, loadErrorMessage, EntryTrust(..),
  entryTrustFrom, DerivedProject(..), deriveProject, projectDirOf,
  projectRootFrom, textEntry, namesPrelude
}
import driver.package_graph.{
  PackageError, faultSites, faultManifests, rootDependent, graphPackages,
  rootPackageDir
}
import support.ordmap.{
  OrdMap, omEmpty, omLookup, omFromNames, omHasKey, omInsert
}
import support.stage_count.{stageBump}
import support.path.{canonicalOrSelf, dirOf, baseName, joinPath}
import support.manifest.{manifestThere}
import tools.lsp_actions.{KeptLint, codeActionKinds, documentActions, kindAsked}
import tools.lsp_publish.{
  Owner(..), Ledger, emptyLedger, withOwned, homing, closing, publications,
  readersOf, fileUri, uriLocalPath, uriSpellings, projectOwners, shownTo
}
import support.source_index.{
  SourceIndex, indexSource, sourcePositionToOffset, offsetToSourcePosition,
  offsetToUtf16Position
}
import tools.lsp_positions.{locToLspRange, lspPositionToOffset}
import driver.profile_select.{carryManifestProfileIn}
import frontend.parser.{
  ParseError,
  parseLocatedResult,
  parseErrorDiagnostic,
  parseWithPositionsOpt,
  positionsDecls,
  Positions,
  DeclPos,
  declPosLine,
  declPosEndLine,
  declPosNameLoc,
  declPosChildLocs,
}
import frontend.lexer.{Token(..), tokenizeWithOffsetPairs}
import frontend.resolve.{fileDriveName, resolveFile, TrustClass(..)}
import support.char.{isIdentChar}
import support.display_text.{displayText}
import support.util.{utf8Len, startsWith, allList, preludeModuleId}
import string.{stripCR, stripPrefix, indexOf}
import int as Int
import regex.{Regex, compileOrPanic, find}
import frontend.desugar.{desugarStamped}
import frontend.desugar_cache.{desugaredPrelude}
import frontend.visibility.{corePrivateNames}
import types.repr.{Scheme(..)}
import types.type_spelling.{TypeScope}
import types.publish.{
  PubScheme(..),
  PartialAnalysis(..),
  ScopeNames(..),
  TcReport(..),
  ppPubScheme,
  pubSchemeIn,
  publishedEntrySchemes,
}
import tools.target_gate.{withTargetRefusal}
import types.typecheck.{driveInputsFor, checkOneReportK, entrySplit}
import types.target_profile.{selectedProfile}
import tools.fmt.{formatSourceChecked}
import support.pinned_paths.{pinnedRefusal}
import tools.lint_scope.{
  Binder(..), BinderKind(..), FileScopes, bindersNamed, binderOf, buildScopes,
  isLocalBinder
}
import tools.name_places.{NamePlace(..), placeAt, placedIdentifiers}
import tools.source_tokens.{Tok(..)}
import tools.refindex.{
  ProjectSource, RefIndex, buildRefIndexOver, projectSources, binderAt, usesOf,
  defsOf
}
import list.{sortBy, take, maximumBy, partition, findMap, reverse}
import frontend.ast.{
  fieldName,
  ifaceMethodName,
  implMethodName,
  letBindName,
  locLine,
  Decl(..),
  ExternDecl(..),
  Ty(..),
  Loc(..),
  Variant(..),
  ConPayload(..),
  LetBind(..),
  UsePath(..),
}

-- ── open-document store ─────────────────────────────────────────────────────
-- uri → source text.  A plain association list; LSP sessions open a handful of
-- files, so linear scan is fine.  The second field is what every owner last
-- published (`Ledger`), so a diagnostic that has gone is cleared.  The third
-- is what each buffer's last publish kept for hover, completion and inlay to
-- answer from (`Kept`).

public export data Docs =
  Docs (List (String, String)) Ledger (List (String, Kept)) (List (String, Option Int)) (List (String, Int)) Int EditorCache

export data EditorCache = {
  ecSyntax : SyntaxCache,
  ecFiles : Option (Ref (OrdMap FactReceipt)),
  ecLint : Option KeptLint,
  ecIndex : Option KeptIndex,
}

-- The reference index of the project at [kxRoot], with the files it was built over.
-- It answers while a fresh reading of the project gives the same files with the same
-- texts.  [kxParses] holds parses of those texts, keyed by the text, for the build
-- after an edit; `keptParseLimit` bounds the source they are of.
data KeptIndex = KeptIndex {
  kxRoot : String,
  kxSources : List ProjectSource,
  kxIndex : RefIndex,
  kxParses : OrdMap (List Decl, Positions),
}

keptParseLimit : Int
keptParseLimit = 1048576

-- What the last publish of a buffer kept, with the buffer source it analyzed.
-- A single-document publish keeps the env its drive gave.  A project publish
-- keeps the entry's analysis and the identity of the graph its load read; a
-- request answers from it only while a fresh load reads the same graph, so a
-- sibling edited in another buffer or on disk makes it a miss.
export data Kept =
  | KeptOne String HoverEnv
  | KeptGraph String GraphId PartialAnalysis

export
emptyDocs : Docs
emptyDocs = docsWithFiles None

docsWithFiles : Option (Ref (OrdMap FactReceipt)) -> Docs
docsWithFiles files = Docs [] emptyLedger [] [] [] 0 EditorCache {
  ecSyntax = emptySyntaxCache defaultSyntaxCacheLimits,
  ecFiles = files,
  ecLint = None,
  ecIndex = None,
}

export
docsPut : String -> String -> Docs -> Docs
docsPut uri src (Docs xs ledger kept versions generations next cache) = Docs ((
    uri,
    src,
  )
  :: docsRemove uri xs) ledger kept versions ((uri, next)
  :: docsRemove uri generations) (next + 1) { cache |
  ecSyntax = invalidateSyntax uri cache.ecSyntax,
}

-- The key an MCP door gives a caller's `file` path as a document's uri.  The
-- LSP reads a uri by RFC 3986 section 3.1, so a relative path whose text before
-- its first `/` holds a `:` would name a scheme, and a path with no `/` would
-- name no directory.  Those two get `./` in front; an absolute path, a path
-- already starting `./` or `../`, and any other relative path keep their text.
export
mcpDocumentKey : String -> String
mcpDocumentKey path
  | startsWith "/" path || startsWith "./" path || startsWith "../" path = path
  | otherwise = match indexOf "/" path
    None => "./" ++ path
    Some slash => match indexOf ":" path
      Some colon => if colon < slash then "./" ++ path else path
      None => path

-- Replace what `uri`'s publish kept; `None` drops the previous entry.
docsKeep : String -> Option Kept -> Docs -> Docs
docsKeep uri k (Docs xs ledger kept versions generations next cache) =
  let rest = docsRemove uri kept
  let kept2 = match k
    Some v => (uri, v) :: rest
    None => rest
  Docs xs ledger kept2 versions generations next cache

docsKeepIndex : Option KeptIndex -> Docs -> Docs
docsKeepIndex index (Docs xs ledger kept versions generations next cache) =
  Docs xs ledger kept versions generations next { cache | ecIndex = index }

docsKept : String -> Docs -> Option Kept
docsKept uri (Docs _ _ kept _ _ _ _) = docsLookup uri kept

docsRemove : String -> List (String, a) -> List (String, a)
docsRemove _ [] = []
docsRemove uri ((k, v) :: rest)
  | k == uri = docsRemove uri rest
  | otherwise = (k, v) :: docsRemove uri rest

docsVersion : String -> Docs -> Option Int
docsVersion uri (Docs _ _ _ versions _ _ _) =
  optionOr None (docsLookup uri versions)

docsSetVersion : String -> Option Int -> Docs -> Docs
docsSetVersion uri version (Docs xs ledger kept versions generations next cache) =
  Docs
    xs
    ledger
    kept
    ((uri, version) :: docsRemove uri versions)
    generations
    next
    cache

docsSnapshot : String -> Docs -> Option SourceSnapshot
docsSnapshot uri docs = match docs
  Docs _ _ _ _ generations _ _ => do
    generation <- docsLookup uri generations
    map (makeSnapshot uri (docsVersion uri docs) generation) (docsGet uri docs)

docsRevision : String -> Docs -> Option SourceRevision
docsRevision uri (docs@(Docs _ _ _ _ generations _ _)) = do
  generation <- docsLookup uri generations
  text <- docsGet uri docs
  Some (SourceRevision uri (docsVersion uri docs) generation text)

docsResident : String -> Docs -> Option PreparedSyntax
docsResident uri (docs@(Docs _ _ _ _ _ _ cache)) = do
  (SourceRevision _ version generation _) <- docsRevision uri docs
  lookupSyntax
    (SnapshotId uri generation)
    version
    defaultParseOptions
    cache.ecSyntax

docsPrepared : String -> Docs -> Option PreparedSyntax
docsPrepared uri docs = docsResident uri docs

docsPrepare : String -> Docs -> Docs
docsPrepare uri docs = fst (docsPrepareResult uri docs)

docsPrepareResult : String -> Docs -> (Docs, Option PreparedSyntax)
docsPrepareResult uri (docs@(Docs xs ledger kept versions generations next cache)) =
  match (docsResident uri docs, docsRevision uri docs)
    (Some prepared, _) => (docs, Some prepared)
    (_, None) => (docs, None)
    (None, Some (revision@(SourceRevision _ _ _ text))) =>
      let prepared = match omLookup text !projectParseCache
        Some decls =>
          prepareSnapshotSyntaxWithCheckedDecls
            defaultParseOptions
            revision
            decls
        None => parseSnapshotSyntax revision
      (
        Docs xs ledger kept versions generations next { cache |
          ecSyntax = insertSyntax defaultParseOptions prepared cache.ecSyntax,
        },
        Some prepared,
      )

export
structuralParsed : PreparedSyntax -> Option (List Decl, Positions)
structuralParsed prepared = do
  syntax <- snapshotSyntaxSource prepared
  parsed <- syntaxStructural syntax
  Some (parsedDecls parsed, parsedPositions parsed)

-- The parse of [src], the text of the document open under [uri]: the prepared one
-- when it is held.
docsParsed : String -> String -> Docs -> Option (List Decl, Positions)
docsParsed uri src docs = match docsPrepared uri docs
  Some prepared if docsGet uri docs == Some src => parsedOr src prepared
  _ => parseWithPositionsOpt src

-- The parse [prepared] holds of [src], or a new one when the text was over the limits
-- it is prepared under.
parsedOr : String -> PreparedSyntax -> Option (List Decl, Positions)
parsedOr src prepared = match snapshotSyntaxSource prepared
  Some _ => structuralParsed prepared
  None => parseWithPositionsOpt src

-- ── JSON helpers ────────────────────────────────────────────────────────────

-- Loc-less diagnostics retain their whole-line range.
wholeDocRange : String -> Json
wholeDocRange src =
  match offsetToUtf16Position (indexSource src) (stringLength src)
    Some (line, _) => jRange 0 0 line 0
    None => JNull

diagsToJson : String -> List Diag -> List Json
diagsToJson src diags =
  let index = indexSource src
  map (diagnosticJsonOr index (wholeDocRange src)) (flatMap eachPlace diags)

-- ── document store accessor (request handlers) ──────────────────────────────
-- Look up an open document's source by uri.  Request handlers (formatting/
-- documentSymbol/definition/highlight) read the buffer the client last sent.
docsGet : String -> Docs -> Option String
docsGet uri (Docs xs _ _ _ _ _ _) = docsLookup uri xs

docsLookup : String -> List (String, a) -> Option a
docsLookup _ [] = None
docsLookup uri ((k, v) :: rest)
  | k == uri = Some v
  | otherwise = docsLookup uri rest

docsLedger : Docs -> Ledger
docsLedger (Docs _ ledger _ _ _ _ _) = ledger

docsSetLedger : Ledger -> Docs -> Docs
docsSetLedger ledger (Docs xs _ kept versions generations next cache) =
  Docs xs ledger kept versions generations next cache

-- ── textDocument/formatting ─────────────────────────────────────────────────
fullDocRangeFmt : String -> Json
fullDocRangeFmt src =
  match offsetToUtf16Position (indexSource src) (stringLength src)
    Some (line, col) => jRange 0 0 line col
    None => JNull

-- Run the formatter; if the text is
-- unchanged return [] (no edits); otherwise return ONE TextEdit replacing the
-- whole document through EOF. A parse failure yields [] here: the source
-- is lexed once and `formatSourceChecked` returns the parse error instead of
-- panicking.
formattingEdits : String -> List Json
formattingEdits src = match tokenizeWithOffsetPairs src
  (toks, pairs) => match formatSourceChecked src toks pairs
    Err _ => []
    Ok formatted =>
      if formatted == src then
        []
      else
        [
          jObject [
            ("range", fullDocRangeFmt src),
            ("newText", JString formatted),
          ],
        ]
-- unparseable → no edits (client keeps buffer)

-- ── identifier-at-cursor + occurrence scan (pure string ops) ────────────────

-- Expand left/right from `pos` over identifier chars; returns (start, stopExcl).
identStart : Array Char -> Int -> Int
identStart arr i
  | i <= 0 = 0
  | isIdentChar (arrayGetUnsafe (i - 1) arr) = identStart arr (i - 1)
  | otherwise = i

identStop : Array Char -> Int -> Int -> Int
identStop arr len i0 = go i0
  where
    go i
      | i + 1 >= len = i + 1
      | isIdentChar (arrayGetUnsafe (i + 1) arr) = go (i + 1)
      | otherwise = i + 1

-- The identifier under (line, col), or None if the cursor isn't on one.
identifierAt : SourceIndex -> Array Char -> Int -> Int -> Option String
identifierAt index arr line col =
  let len = arrayLength arr
  do
    pos <- sourcePositionToOffset index (line + 1) col
    if pos >= len || not (isIdentChar (arrayGetUnsafe pos arr)) then
      None
    else
      let s = identStart arr pos
      let e = identStop arr len pos
      Some (stringFromChars (sliceClamped s e arr))

-- ── textDocument/documentHighlight ───────────────────────────────────────────
-- The ranges of the names of [src] that can mean what the name under [cursor] does: they
-- are written alike, qualifier included, stand for the same kind of name, and no local
-- binder parts them.  A word of a comment or a string is no name.
highlightRanges : String ->
  Option (List Decl, Positions) ->
  (Int, Int) ->
  Option (List Json)
highlightRanges src parsed cursor = do
  let names = writtenNames (placedIdentifiers src)
  let scopes = scopesOf parsed
  here <- nameCovering names cursor
  let binderOfName n = map (b => b.binderId) (flatMap (localBinderAt n) scopes)
  let binderHere = binderOfName here
  let alike n =
    n.wnText == here.wnText
      && n.wnQualified == here.wnQualified
      && n.wnSort == here.wnSort
      && binderOfName n == binderHere
  let index = indexSource src
  Some
    (names
      |> filter alike
      |> filterMap (n => locToLspRange index n.wnLoc)
      |> map (range => jObject [("range", range)]))

-- ── textDocument/documentSymbol ─────────────────────────────────────────────
-- parseWithPositions → zip decls with their DeclPos (1-based line..end_line) →
-- one DocumentSymbol per decl: { name, kind, range, selectionRange, children }.
-- Consecutive same-name decls (a signature + its clauses, or a multi-clause
-- function) COLLAPSE to a single outline symbol spanning them (#300 part 3), so a
-- 2-clause dirGo is one entry, not three.  `range` is decl-level: (line-1,
-- 0)..(end_line-1, 0).  selectionRange is the decl's real NAME-token span
-- (#331, `DeclPos`'s third field / `declPosNameLoc`) — for `DImpl` this is
-- its head TYPE's `TyCon` token, falling back to the `impl` keyword for a
-- fully-parametric head (F4/increment 5) — or the same col-0 `range` on the
-- rare miss.  Child symbols (variant ctors/fields/methods/let-binds) carry
-- their OWN name spans (increment 2).  SymbolKind codes are the LSP spec
-- integers (Struct=23,
-- Method=6, Field=8, Enum=10, EnumMember=22, Interface=11, Class=5,
-- Function=12, Variable=13, TypeParameter=26, Event=24).  Mirrors
-- symbol_of_decl's kind mapping + child nesting.

export
documentSymbols : String -> List Json
documentSymbols src = strictDocumentSymbols src

-- ── textDocument/definition ─────────────────────────────────────────────────
-- identifier-at-cursor → first decl that DEFINES that name → THAT NAME's own
-- span as a Location { uri, range }.  #331 increment 5 (Part B): a query name
-- can be a decl's OWN name (the type/function/interface/… name itself) or one
-- of its CHILDREN (variant ctor / record field / interface|impl method /
-- let-bind) — these want DIFFERENT spans (`declPosNameLoc` vs the matching
-- entry of `declPosChildLocs`), so go-to-definition on a child now lands on
-- the child, not the parent decl.  Own-name is checked FIRST: a
-- single-constructor `data Wrapper = Wrapper Int` (ctor name == type name, a
-- common idiom) still resolves to the TYPE name, matching prior behavior.
-- Mirror decl_defines / find_definition_loc.

-- Does `d` define `name` as its OWN name (as opposed to a CHILD's — see
-- `declChildNames`)? `DImpl` has no own name (only methods, all children), so
-- it is always False here.
declOwnNameMatches : Decl -> String -> Bool
declOwnNameMatches d name = match innerDecl d
  DTypeSig _ n _ _ => n == name
  DExtern (ExternDecl { edName = n, ... }) => n == name
  DFunDef _ n _ _ _ _ => n == name
  DLetGroup _ binds => anyName (map letBindName binds) name
  DData { dataName = n } => n == name
  DInterface { name = n, ... } => n == name
  DImpl { ... } => False
  DTypeAlias { tyAliasName = n } => n == name
  DNewtype { newtypeName = n } => n == name
  DUse _ _ _ => False
  DProp _ n _ _ _ => n == name
  DTest _ n _ _ => n == name
  DEffect _ n _ _ _ _ => n == name
  DAttrib _ _ => False

-- `d`'s CHILD names, in the SAME order `declPosChildLocs`/`symbolPartsOfDecl`
-- emit them. ⚠️ THE ORDERING INVARIANT: index `k` here must be index `k` in
-- `declPosChildLocs` — a mismatch attaches a `Loc` to the WRONG child, a
-- silent wrong answer (same invariant `declChildSpansOf`, parser.mdk, names).
-- `[]` for decl kinds with no children.
declChildNames : Decl -> List String
declChildNames d = match innerDecl d
  DData { dataCtors = vs } => dataChildNames vs
  DNewtype { newtypeCtor = c } => [c]
  DInterface { methods = ms, ... } => map ifaceMethodName ms
  DImpl { methods = ms, ... } => map implMethodName ms
  DLetGroup _ binds => map letBindName binds
  _ => []

-- Mirrors `variantKids`'s traversal exactly: a nameOmitted record variant
-- (`data X = { … }`) expands to one entry per field; any other variant
-- contributes its single ctor name.
dataChildNames : List Variant -> List String
dataChildNames [] = []
dataChildNames ((Variant _ (ConNamed fs True)) :: vs) =
  map fieldName fs ++ dataChildNames vs
dataChildNames ((Variant vn _) :: vs) = vn :: dataChildNames vs

anyName : List String -> String -> Bool
anyName [] _ = False
anyName (x :: xs) name = x == name || anyName xs name

-- 0-based index of the first occurrence of `name` in `xs`, or `None`.
indexOfName : String -> List String -> Option Int
indexOfName name xs = indexOfNameGo name xs 0

indexOfNameGo : String -> List String -> Int -> Option Int
indexOfNameGo _ [] _ = None
indexOfNameGo name (x :: xs) i =
  if x == name then Some i else indexOfNameGo name xs (i + 1)

-- The `Option Loc` at 0-based index `i` of `ls`, or `None` if out of range.
locAtIndex : Int -> List (Option Loc) -> Option Loc
locAtIndex _ [] = None
locAtIndex 0 (l :: _) = l
locAtIndex i (_ :: ls) = locAtIndex (i - 1) ls

-- The DeclPos of the first decl defining `name`, or None.
definitionRangeParsed : String ->
  String ->
  Option (List Decl, Positions) ->
  Option Json
definitionRangeParsed _ _ None = None
definitionRangeParsed src name (Some (decls, positions)) =
  defZip
    (indexSource src)
    (stringLength src)
    decls
    (positionsDecls positions)
    name

-- #331: the go-to-definition RANGE for `name` in the decl (`d`, `p`) that
-- defines it — own-name span first, else the matching child's span
-- (increment 5, Part B) — falling back to the old (line, 0)..(end_line, 0)
-- whole-decl range only when the parser's name-finder didn't resolve a span
-- for that particular name.  A span that does not fit the text gives no
-- location: a `Location`'s range is required.
defZip : SourceIndex ->
  Int ->
  List Decl ->
  List DeclPos ->
  String ->
  Option Json
defZip index len xs0 xs1 name = go xs0 xs1
  where
    go (d :: ds) (p :: ps) = match defZipDeclMatch index len d p name
      Some j => Some j
      None => go ds ps
    go _ _ = None

defZipDeclMatch : SourceIndex -> Int -> Decl -> DeclPos -> String -> Option Json
defZipDeclMatch index len d p name
  | declOwnNameMatches d name = defZipLocOr index len (declPosNameLoc p) p
  | otherwise = do
    k <- indexOfName name (declChildNames d)
    defZipLocOr index len (locAtIndex k (declPosChildLocs p)) p

defZipLocOr : SourceIndex -> Int -> Option Loc -> DeclPos -> Option Json
defZipLocOr index _ (Some l) _ = locToLspRange index l
defZipLocOr index len None p =
  Some (wholeLineRange index len (declPosLine p - 1) (declPosEndLine p))

-- ── typecheck-env build (hover / completion / inlayHint) ────────────────────
-- The handlers run `checkProgram prog`
-- (which prepends the prelude) and look names up in the returned env.  The
-- handlers need the FULL visible env — a hover or a completion lands on a
-- prelude name (`map`, `println`) as readily as on one the buffer declares — so
-- this returns the prelude's schemes as well as the buffer's own.
--
-- This is the MODULE arm, via `checkOneSchemeFullK`
-- (the buffer is a degenerate one-module graph, `"__user__"` as its id, matching
-- `checkOneToLinesWithRuntime`'s own rootId convention).  It hands back
-- `(preludeSchemes, ownSchemes)` separately, and `HoverEnv` keeps them apart:
-- a lookup asks the buffer's own schemes first, so a buffer binding that shadows
-- a prelude name answers for it
-- (#2054's shape on the Flat arm; see `checkModulesEntryFullSplitK`'s note).
-- [userRaw] is the buffer parsed through `parseLocatedResult`, not `parseResult`: the
-- LOCATED entry is the only one that sets the parser's loc-state refs, so it is
-- the only one whose `PVar`/`PAs` binders carry a REAL `Loc`.  `recordLocalBind`
-- now keeps those spans (#2092) and the hover path selects a local by position,
-- so an unlocated parse here would silently degrade every single-file buffer's
-- binders to a placeholder span and put the prelude back in front of a local
-- that shadows it.  The import-bearing path already parses located (the loader
-- uses `parseLocatedResult`).  Prelude sources go through the S-1 memoized
-- `parsePrelude` (the cheap unlocated entry, cached) and are parsed FIRST, so
-- the live loc-state at typecheck time is this buffer's.
docEnv : String -> String -> String -> List Decl -> HoverEnv
docEnv runtimeSrc coreSrc docId userRaw =
  -- Hover, completion and inlay hints report no faults, so the env is built
  -- with the internal-extern guard off whatever the buffer's file is trusted for.
  let walk = internalFrontWalk [] runtimeSrc coreSrc
  let resolved =
    resolveFile walk (fileDriveName docId) (desugarStamped docId "" userRaw)
  reportEnv
    (checkOneReportK (driveInputsFor !selectedProfile False []) False resolved)

-- The single-document env of a drive's report: its own schemes and the
-- prelude's (see `docEnv`), with the locals and seed of its partial analysis.
reportEnv : TcReport -> HoverEnv
reportEnv report =
  let (preludeSchemes, ownSchemes, _, _) = entrySplit report
  hoverEnvOf ownSchemes preludeSchemes report.trPartial

-- `docEnv` answered from what the buffer's last publish kept, when that
-- publish analyzed exactly `src`; otherwise a fresh drive over its declarations
-- `decls`.
docEnvFor : String ->
  String ->
  String ->
  String ->
  String ->
  List Decl ->
  Docs ->
  <IO> HoverEnv
docEnvFor runtimeSrc coreSrc stdlibDir uri src decls docs =
  match docsKept uri docs
    Some (KeptOne keptSrc env) if keptSrc == src => env
    _ =>
      docEnv
        runtimeSrc
        coreSrc
        (documentId stdlibDir (placementOf stdlibDir uri))
        decls

-- The module id of a document analysed alone: the prelude's for the prelude's own
-- file, and none for any other.
documentId : String -> Placement -> <IO> String
documentId stdlibDir (OnDisk file _) =
  if isPreludeFile stdlibDir file then preludeModuleId else ""
documentId _ (NoFile _) = ""

-- The lookup tiers one drive gave a document: the entry's own schemes, then the
-- prelude's (a project's are in its seed), then the locals and the import seed
-- its `PartialAnalysis` holds, with the names an import binds and the capitalised
-- names the document can write.
data HoverEnv = HoverEnv {
  heSchemes : List (String, PubScheme),
  hePrelude : List (String, PubScheme),
  heLocals : List (String, PubScheme, Option Loc),
  heSeed : List (String, PubScheme),
  heImported : OrdMap Unit,
  heTypeScope : TypeScope,
  heNames : Unit -> ScopeNames,
}

hoverEnvOf : List (String, PubScheme) ->
  List (String, PubScheme) ->
  PartialAnalysis ->
  HoverEnv
hoverEnvOf schemes prelude pa = HoverEnv {
  heSchemes = schemes,
  hePrelude = prelude,
  heLocals = pa.paLocals,
  heSeed = pa.paSeed,
  heImported = pa.paImported,
  heTypeScope = pa.paTypeScope,
  heNames = pa.paNames,
}

-- Lookup a name's Scheme in the env (mirror repl.mdk lookupScheme / OCaml
-- List.assoc_opt).
lookupSchemeL : String -> List (String, a) -> Option a
lookupSchemeL _ [] = None
lookupSchemeL name ((n, s) :: rest)
  | name == n = Some s
  | otherwise = lookupSchemeL name rest

-- ── textDocument/hover ──────────────────────────────────────────────────────
-- handle_hover: identifier-at-cursor → checkProgram
-- env → lookup → a Hover whose contents is a Markdown MarkupContent rendering
--   ```medaka
--   <name> : <type>
--   ```
-- (exactly the OCaml format string).  Null when off an identifier or not in env.
-- Extension over the OCaml oracle: when the name isn't a top-level/global binding,
-- fall back to the locals the drive captured (let-bound names, lambda/clause
-- params, match binders), so local variables also show their inferred type on
-- hover.
-- Produce the hover Json for the cursor position.  Resolve the identifier FIRST
-- (cheap), then build the env (potentially loading the project graph), so an
-- off-identifier hover never pays for a typecheck/load.
hoverFor : String ->
  String ->
  String ->
  String ->
  String ->
  Json ->
  Docs ->
  <IO> (Json, Docs)
hoverFor runtimeSrc coreSrc stdlibDir uri src params docs =
  let asked = do
    cursor <- sourceCursor src params
    writtenNameAt (placedIdentifiers src) cursor
  match asked
    None => (JNull, docs)
    Some name => match hoverEnvFor runtimeSrc coreSrc stdlibDir uri src docs
      None => (JNull, docs)
      Some env =>
        let prepared = docsPrepare uri docs
        let shown =
          match hoverSchemeAt (scopesOf (docsParsed uri src prepared)) env name
            None => JNull
            Some hit =>
              jHover
                name.wnText
                (displayText (ppHoverScheme env.heTypeScope hit))
        (shown, prepared)

-- Stateless type-at-point for the `medaka mcp` medaka_explain tool (#251) — and
-- the shared query substrate #255 reuses.  It is `hoverFor` with two differences:
-- it takes the (0-based, LSP-style) line/col as plain Ints rather than fishing
-- them out of a synthetic params Json, and it returns the rendered `<name> :
-- <type>` as PLAIN TEXT (no markdown/JSON wrapper) so the MCP layer drops it
-- straight into a tool-result content block.  The ORDER mirrors hoverFor:
-- resolve the identifier first (cheap), THEN build the env, which carries the
-- locals and the import seed its drive captured.  The buffer is seeded into
-- `docs` under its own uri so the import-bearing project load (projectEntryEnv) sees exactly this
-- text as the entry module; imported siblings resolve from disk through the
-- loader's read/disk fallback (readModuleAt).  None ⇒ off any identifier or
-- not in scope — the caller maps that to a clean "no symbol" result, never a
-- crash.
export
typeAtPoint : String ->
  String ->
  String ->
  String ->
  String ->
  Int ->
  Int ->
  <IO> Option String
typeAtPoint runtimeSrc coreSrc stdlibDir filePath src line col =
  match typeAtPoints runtimeSrc coreSrc stdlibDir filePath src line [col]
    [answer] => answer
    _ => None

-- `typeAtPoint` at each of `cols` on `line`, all answered from ONE env: the
-- env is built once, and only when some column is on an identifier.
export
typeAtPoints : String ->
  String ->
  String ->
  String ->
  String ->
  Int ->
  List Int ->
  <IO> List (Option String)
typeAtPoints runtimeSrc coreSrc stdlibDir filePath src line cols =
  typeAtPointsWithIndex
    (indexSource src)
    runtimeSrc
    coreSrc
    stdlibDir
    filePath
    src
    line
    cols

export
typeAtPointsWithIndex : SourceIndex ->
  String ->
  String ->
  String ->
  String ->
  String ->
  Int ->
  List Int ->
  <IO> List (Option String)
typeAtPointsWithIndex index runtimeSrc coreSrc stdlibDir filePath src line cols =
  let tokens = placedIdentifiers src
  let names =
    map
      (col =>
        jObject [("position", jPosition line col)]
          |> sourceCursorIndexed index
          |> flatMap (writtenNameAt tokens))
      cols
  if allList isNone names then
    map (_ => None) cols
  else
    -- A scheme-less key names the caller's path, where `file://` before a
    -- relative one names a host.
    let key = mcpDocumentKey filePath
    let docs = docsPut key src emptyDocs
    match hoverEnvFor runtimeSrc coreSrc stdlibDir key src docs
      None => map (_ => None) cols
      Some env =>
        let scopes = scopesOf (parseWithPositionsOpt src)
        map
          (flatMap (name =>
            map
              (hit =>
                displayText
                  "\{name.wnText} : \{ppHoverScheme env.heTypeScope hit}")
              (hoverSchemeAt scopes env name)))
          names

-- The hover lookup env for the buffer.  A buffer with a non-core sibling import
-- goes through the multi-module project pipeline (`projectEntryEnv`: it loads the
-- import graph and builds the env from the drive's `PartialAnalysis`, the entry's
-- own schemes plus its locals and import-scoped seed), so imported names resolve.
-- A single-file buffer keeps the fast `docEnv` path (core + runtime + this buffer
-- only).
hoverEnvFor : String ->
  String ->
  String ->
  String ->
  String ->
  Docs ->
  <IO> Option HoverEnv
hoverEnvFor runtimeSrc coreSrc stdlibDir uri src docs = match bufferDecls src
  Err _ => None
  Ok decls if anyImport decls =>
    projectEntryEnv runtimeSrc coreSrc stdlibDir uri src docs
  Ok decls => Some (docEnvFor runtimeSrc coreSrc stdlibDir uri src decls docs)

-- Load the import graph rooted at this buffer (same loader, cache and disk
-- fallback as `projectAnalysis`) and return the ENTRY module's own
-- schemes, with the entry's locals + import-scoped seed (runtime + core +
-- imported names) from the drive's `PartialAnalysis`.  The analysis the
-- buffer's last publish kept answers when that publish read `src` and the
-- graph this load read; otherwise the load is driven.
projectEntryEnv : String ->
  String ->
  String ->
  String ->
  String ->
  Docs ->
  <IO> Option HoverEnv
projectEntryEnv runtimeSrc coreSrc stdlibDir uri src docs =
  let load =
    editorProjectLoad
      (shippedInputs stdlibDir runtimeSrc coreSrc)
      (placementOf stdlibDir uri)
      (openNamesOf uri docs)
      docs
  map
    (pa => hoverEnvOf (publishedEntrySchemes pa.paSchemes) [] pa)
    (projectEntryAnalysisOr
      (stdlibExportsReader (placedRoots stdlibDir (placementOf stdlibDir uri)))
      (keptGraph uri src docs)
      load)

-- Unsaved buffers supply their own text, found by the file of the document
-- open under [uri] first. The loader checks its content memo first, then asks
-- for verified syntax for the exact dependency it read.
editorProjectLoad : PreludeInputs ->
  Placement ->
  List (String, String) ->
  Docs ->
  <IO> ProjectLoad
editorProjectLoad prelude placement opens docs =
  let (entryFile, readIn) = lspEntryReadIn prelude.pnStdlibDir placement
  let read = readIn opens docs
  let (Docs _ _ _ _ _ _ cache) = docs
  let notice =
    msg =>
      writeMessage
        (notificationMsg
          "window/logMessage"
          (jObject [("type", JInt 2), ("message", JString msg)]))
  -- Never `[]` for a document with no file: a load with no root would read
  -- `./medaka.toml`.
  let roots = match placement
    OnDisk _ derived => [projectDirOf derived, prelude.pnStdlibDir]
    NoFile _ => [prelude.pnStdlibDir]
  let ownership = rootsOwnership entryFile roots
  let prepare =
    receipts mods =>
      let (flat, owned) = ownership mods
      let files = seedSessionFacts receipts notice prelude owned mods
      (driveInputsFor !selectedProfile flat owned, files)
  ProjectLoad {
    plCache = projectCache,
    plParseCache = projectParseCache,
    plParse = stdlibModuleParser True notice prelude,
    plFacts = map prepare cache.ecFiles,
    plOwnership = ownership,
    plRead = read,
    plEntry = entryFile,
    plRoots = roots,
    plRuntimeSrc = prelude.pnRuntimeSrc,
    plCoreSrc = prelude.pnCoreSrc,
  }

-- The entry analysis `uri`'s last publish kept, if it analyzed `src` over the
-- graph `current` names.
keptGraph : String -> String -> Docs -> GraphId -> Option PartialAnalysis
keptGraph uri src docs current = match docsKept uri docs
  Some (KeptGraph keptSrc keptId pa) =>
    if keptSrc == src && graphIdSame keptId current then Some pa else None
  _ => None

-- A hover hit, tagged by the tier that answered it.  An env hit
-- carries the context its binding was published with, and so do a local and a
-- seed hit: each was frozen with its own context when the drive captured it.
-- The tag records which tier answered (F2, the #2054 family).
data HoverHit = EnvHit PubScheme | LocalHit PubScheme | SeedHit PubScheme

-- The locals without their binder spans.
localSchemes : List (String, PubScheme, Option Loc) -> List (String, PubScheme)
localSchemes = map ((n, s, _) => (n, s))

-- An identifier under a cursor: its text and place, and as the source writes it,
-- with the qualifier in front when it has one.
-- [wnHead] marks the first name of a line, outside braces: where a clause of a
-- `where` or `let` helper is named.
data WrittenName = WrittenName {
  wnText : String,
  wnLoc : Loc,
  wnQualified : Option String,
  wnHead : Bool,
  wnSort : NameSort,
}

-- What kind of thing a name stands for where it is written.  A field, after a `.` that no
-- qualifier is before or as a label, has no scheme here.
data NameSort =
  | SortValue
  | SortConstructor
  | SortType
  | SortField
  | SortQualifier
  deriving (Eq)

nameSort : Tok -> NamePlace -> NameSort
nameSort tok place =
  let upper = isUpperName tok.tkText
  match place
    _ if tok.tkQualifier => SortQualifier
    PlaceType | PlaceTypeHead => SortType
    PlaceField => SortField
    PlaceImport if upper => SortType
    _ if upper => SortConstructor
    _ => SortValue

-- The name that covers the (0-based) line and column, or None on a string's
-- text, a comment, an operator or a blank.
writtenNameAt : List (Tok, NamePlace) -> (Int, Int) -> Option WrittenName
writtenNameAt tokens = nameCovering (writtenNames tokens)

nameCovering : List WrittenName -> (Int, Int) -> Option WrittenName
nameCovering names (line, col) =
  findMap
    (name => match name.wnLoc
      Loc _ l c _ ec if l == line + 1 && c <= col && col < ec => Some name
      _ => None)
    names

writtenNames : List (Tok, NamePlace) -> List WrittenName
writtenNames tokens = go None 0 [] tokens
  where
    go _ _ names [] = reverse names
    go before above names ((tok, place) :: rest) =
      let line = locLine tok.tkLoc
      let qualifier = if tok.tkAfterDot && not tok.tkPath then before else None
      let name = WrittenName {
        wnText = tok.tkText,
        wnLoc = tok.tkLoc,
        wnQualified = map (q => "\{q}.\{tok.tkText}") qualifier,
        wnHead = above < line && not tok.tkInBrace,
        wnSort =
          if tok.tkAfterDot && not tok.tkPath && isNone qualifier then
            SortField
          else
            nameSort tok place,
      }
      let next = if tok.tkQualifier then Some tok.tkText else None
      go next line (name :: names) rest

isUpperName : String -> Bool
isUpperName name = option False charIsUpper (stringToChars name |> arrayGet 0)

-- The lexical scopes of a buffer that parses.
scopesOf : Option (List Decl, Positions) -> Option FileScopes
scopesOf = map ((decls, _) => buildScopes decls)

-- The scheme of the binding a name refers to where it stands.  A name a local
-- binder of the buffer binds has that binder's scheme, or none when the drive
-- captured none for it: another binding of the same spelling is not its type.
-- Any other name is a global, looked up as it is written.  A type has no scheme.
hoverSchemeAt : Option FileScopes -> HoverEnv -> WrittenName -> Option HoverHit
hoverSchemeAt scopes env name = match name.wnQualified
  _ if name.wnSort == SortField => None
  _ if isUpperName name.wnText =>
    if name.wnSort == SortConstructor then
      (env.heNames ()).snCtors
        |> lookupSchemeL (optionOr name.wnText name.wnQualified)
        |> map EnvHit
    else
      None
  Some qualified => globalScheme qualified env
  None => match flatMap (localBinderAt name) scopes
    Some binder => map LocalHit (binderScheme binder env.heLocals)
    None => globalScheme name.wnText env

-- The env carries neither the import seed's names nor `runtime.mdk`'s externs.
globalScheme : String -> HoverEnv -> Option HoverHit
globalScheme name env =
  match lookupSchemeL name (env.heSchemes ++ env.hePrelude)
    Some p => Some (EnvHit p)
    None => map SeedHit (lookupSchemeL name env.heSeed)

localBinderAt : WrittenName -> FileScopes -> Option Binder
localBinderAt name scopes = match binderOf scopes name.wnLoc
  Some binder =>
    if isLocalBinder binder && binder.binderName == name.wnText then
      Some binder
    else
      None
  None => if name.wnHead then clauseBinder name scopes else None

-- The helper whose later clause [name] heads, a place the scope model holds no
-- site for: layout puts it under the first clause, so it is the last binder of the
-- name above it in its own column.
clauseBinder : WrittenName -> FileScopes -> Option Binder
clauseBinder name scopes =
  let (Loc _ line col _ _) = name.wnLoc
  let above b = match b.binderSpan
    Loc _ l c _ _ => b.binderKind == BWhere && c == col && l < line
  maximumBy
    (a b => compare (locLine a.binderSpan) (locLine b.binderSpan))
    (filter above (bindersNamed scopes name.wnText))

-- The scheme the drive captured where [binder] stands.
binderScheme : Binder ->
  List (String, PubScheme, Option Loc) ->
  Option PubScheme
binderScheme binder locals =
  findMap
    ((name, scheme, loc) => match loc
      Some at if name == binder.binderName && sameStart at binder.binderSpan =>
        Some scheme
      _ => None)
    locals

sameStart : Loc -> Loc -> Bool
sameStart (Loc _ l1 c1 _ _) (Loc _ l2 c2 _ _) = l1 == l2 && c1 == c2

-- Render a hit with the context it was published with: an own binding never
-- takes the prelude's context, and a prelude binding takes its own.
ppHoverScheme : TypeScope -> HoverHit -> String
ppHoverScheme scope (EnvHit p) = ppPubScheme (pubSchemeIn scope p)
ppHoverScheme scope (LocalHit p) = ppPubScheme (pubSchemeIn scope p)
ppHoverScheme scope (SeedHit p) = ppPubScheme (pubSchemeIn scope p)

-- Build the Hover { contents: MarkupContent{ kind:"markdown", value } } object.
jHover : String -> String -> Json
jHover name ty =
  let value = stringConcat ["```medaka\n", name, " : ", ty, "\n```"]
  jObject [
    (
      "contents",
      jObject [("kind", JString "markdown"), ("value", JString value)],
    ),
  ]

handleHover : String -> String -> String -> Json -> Json -> Docs -> <IO> Docs
handleHover runtimeSrc coreSrc stdlibDir idJson params docs =
  let (result, updated) = match requestUri params
    None => (JNull, docs)
    Some uri => match docsGet uri docs
      None => (JNull, docs)
      Some src =>
        selectProfileOf (placementOf stdlibDir uri)
        hoverFor runtimeSrc coreSrc stdlibDir uri src params docs
  writeMessage (responseMsg idJson result)
  updated

-- ── textDocument/completion ─────────────────────────────────────────────────
-- handle_completion: the identifier prefix ending
-- just before the cursor → env names with that prefix → CompletionItem[]
-- { label, kind, detail }.  Names are
-- emitted in env order, deduplicated, prefix-filtered — mirroring
-- filter_completions.
prefixBefore : SourceIndex -> String -> Int -> Int -> String
prefixBefore index src line col =
  let arr = stringToChars src
  let len = arrayLength arr
  match sourcePositionToOffset index (line + 1) 0
    None => ""
    Some lineStart =>
      let stop = lineStart + col - 1
      if stop < lineStart then
        ""
      else if stop >= len then
        ""
      else if not (isIdentChar (arrayGetUnsafe stop arr)) then
        ""
      else
        let start = prefixStart arr lineStart stop
        stringSlice start (stop + 1) src

-- Walk left from `stop` over identifier chars, not past the line start.
prefixStart : Array Char -> Int -> Int -> Int
prefixStart arr lineStart i0 = go i0
  where
    go i
      | i <= lineStart = lineStart
      | isIdentChar (arrayGetUnsafe (i - 1) arr) = go (i - 1)
      | otherwise = i

-- One name completion can offer: its spelling, the protocol's number for its kind, and
-- the scheme of a value or a constructor.
data Offer = Offer String Int (Option PubScheme)

kindFunction : Int
kindFunction = 3

kindConstructor : Int
kindConstructor = 4

kindType : Int
kindType = 7

kindInterface : Int
kindInterface = 8

kindLabel : Int
kindLabel = 23

-- The offers that start with [prefix], each spelling once: the first of a spelling
-- wins, so the nearer tier answers.
filterCompletions : TypeScope -> String -> List Offer -> List Json
filterCompletions scope prefix = go omEmpty
  where
    go _ [] = []
    go seen ((Offer n kind scheme) :: rest)
      | startsWith prefix n && not (omHasKey n seen) =
        jCompletionItem n kind (map (ppPubScheme << pubSchemeIn scope) scheme)
          :: go (omInsert n () seen) rest
      | otherwise = go seen rest

-- One CompletionItem { label, kind, detail }; a name with no scheme has no detail.
jCompletionItem : String -> Int -> Option String -> Json
jCompletionItem label kind detail =
  jObject
    ([("label", JString label), ("kind", JInt kind)]
      ++ option [] (d => [("detail", JString d)]) detail)

-- What a document offers at [place]: a type where one is written, a value or a
-- constructor in an expression or a pattern, and nothing where a declaration makes a
-- name.
offersAt : NamePlace -> ScopeNames -> List (String, PubScheme) -> List Offer
offersAt place names values = match place
  PlaceValue => valueOffers ++ schemeOffers kindConstructor names.snCtors
  PlaceImport => valueOffers
  PlaceType =>
    plainOffers kindType names.snTypes
      ++ plainOffers kindInterface names.snIfaces
      ++ plainOffers kindLabel names.snLabels
  PlaceTypeHead | PlaceConstructor | PlaceField => []
  where
    valueOffers = schemeOffers kindFunction values

schemeOffers : Int -> List (String, PubScheme) -> List Offer
schemeOffers kind = map ((n, scheme) => Offer n kind (Some scheme))

plainOffers : Int -> List String -> List Offer
plainOffers kind = map (n => Offer n kind None)

completionFor : String ->
  String ->
  String ->
  String ->
  String ->
  Json ->
  Docs ->
  <IO> Json
completionFor runtimeSrc coreSrc stdlibDir uri src params docs =
  let index = indexSource src
  match sourceCursorIndexed index params
    Some (line, col) =>
      let prefix = prefixBefore index src line col
      let qualifier = qualifierAt index src line col
      let envOf = completionEnvFor runtimeSrc coreSrc stdlibDir uri
      -- A name stands at the cursor in this text: the prefix, or one put there.
      let named = if prefix == "" then withNameAt index src line col else src
      let found = match qualifier
        Some _ if prefix == "" =>
          -- The buffer never held this text, so it is no source to fall back on.
          let held = !projectCache
          let env = envOf named (docsPut uri named docs)
          projectCache := held
          env
        _ => envOf src docs
      match found
        None => JNull
        Some (env, values) =>
          let place = namePlaceAt named line (col - stringLength prefix)
          let offered = offersAt place (env.heNames ()) values
          jArray
            (filterCompletions
              env.heTypeScope
              prefix
              (option offered (q => qualifiedOffers q offered) qualifier))
    _ => JNull

-- The place of the name that starts at the 0-based [line] and codepoint column [col].
namePlaceAt : String -> Int -> Int -> NamePlace
namePlaceAt src line col =
  match sourcePositionToOffset (indexSource src) (line + 1) col
    None => PlaceValue
    Some at =>
      let (tokens, offsets) = tokenizeWithOffsetPairs src
      placeAt at tokens offsets

-- The module qualifier written in front of the name that ends at the cursor, `H` at
-- `H.` and at `H.gr`.
qualifierAt : SourceIndex -> String -> Int -> Int -> Option String
qualifierAt index src line col = do
  stop <- sourcePositionToOffset index (line + 1) col
  let arr = stringToChars src
  let dot = identStart arr stop - 1
  if dot > 0 && arrayGetUnsafe dot arr == '.' then
    let start = identStart arr dot
    if start < dot && charIsUpper (arrayGetUnsafe start arr) then
      Some (stringSlice start dot src)
    else
      None
  else
    None

-- [src] with a name written at the cursor.  A qualifier with no name after it does not
-- parse, and an import binds the qualifier its module's name gives it only where the
-- file writes a name under it.  The name is capitalised: `H.X` can stand in an
-- expression, a pattern and a type.
withNameAt : SourceIndex -> String -> Int -> Int -> String
withNameAt index src line col =
  match sourcePositionToOffset index (line + 1) col
    None => src
    Some at => stringConcat [
      stringSlice 0 at src,
      "X",
      stringSlice at (stringLength src) src,
    ]

-- The offers under qualifier [q], as they are written after `q.`.
qualifiedOffers : String -> List Offer -> List Offer
qualifiedOffers q = filterMap ((Offer name kind scheme) =>
  map (n => Offer n kind scheme) (stripPrefix "\{q}." name))

-- Completion suggests names from the env directly, so for a project buffer the
-- env must be the FULL visible set: the entry's own schemes + its locals + its
-- import-scoped seed (core + runtime + imported names).  A single-file buffer
-- keeps `docEnv`'s schemes alone — adding the seed/locals there would change the
-- single-file completion golden.  Of core's names only the exported ones are
-- offered; a private one's spelling is still offered where the buffer or an
-- import binds it.
completionEnvFor : String ->
  String ->
  String ->
  String ->
  String ->
  Docs ->
  <IO> Option (HoverEnv, List (String, PubScheme))
completionEnvFor runtimeSrc coreSrc stdlibDir uri src docs = match (bufferDecls
  src)
  Err _ => None
  Ok decls if anyImport decls =>
    map
      (env => (
        env,
        env.heSchemes
          ++ localSchemes env.heLocals
          ++ offered env.heImported env.heSeed,
      ))
      (projectEntryEnv runtimeSrc coreSrc stdlibDir uri src docs)
  Ok decls =>
    let env = docEnvFor runtimeSrc coreSrc stdlibDir uri src decls docs
    Some (env, env.heSchemes ++ offered omEmpty env.hePrelude)
  where
    private = corePrivateNames (desugaredPrelude coreSrc)
    offered imported = filter ((name, _) =>
      omHasKey name imported || not (omHasKey name private))

handleCompletion : String ->
  String ->
  String ->
  Json ->
  Json ->
  Docs ->
  <IO> Unit
handleCompletion runtimeSrc coreSrc stdlibDir idJson params docs =
  let result = match requestUri params
    None => JNull
    Some uri => match docsGet uri docs
      None => JNull
      Some src =>
        selectProfileOf (placementOf stdlibDir uri)
        completionFor runtimeSrc coreSrc stdlibDir uri src params docs
  writeMessage (responseMsg idJson result)

-- ── textDocument/inlayHint ──────────────────────────────────────────────────
-- For each top-level decl that
-- binds a value (DFunDef, or the first name of a DLetGroup) AND has no explicit
-- DTypeSig in the program AND is in the typecheck env, emit one hint at the
-- column right after its name on its start line, labelled `: <ppScheme>` with
-- paddingLeft.  #331: now placed from the decl's real NAME-token `Loc`
-- (`declPosNameLoc` — end column is exact, no scanning) when available;
-- `columnAfterName`'s col-0 leading-identifier scan survives only as the
-- fallback for the (should-not-happen for `DFunDef`/`DLetGroup`) `None` case.

-- The binding name a decl introduces a value hint for, or None (mirror
-- decl_binding_name: only DFunDef + DLetGroup-first).
declBindingName : Decl -> Option String
declBindingName d = match innerDecl d
  DFunDef _ n _ _ _ _ => Some n
  DLetGroup _ binds => match binds
    (LetBind n _ _ _) :: _ => Some n
    [] => None
  _ => None

-- The name an explicit type signature is of.
signedName : Decl -> Option String
signedName d = match innerDecl d
  DTypeSig _ n _ _ => Some n
  _ => None

-- Column right after the name on the decl's start line (0-based `line`).  Scan
-- from char 0 over identifier chars; None if the line has no leading identifier.
-- Intentionally kept (not retired) as `inlayNamePos`'s `None` fallback — full F5 retirement stays deferred.
columnAfterName : SourceIndex -> Array Char -> Int -> Option Int
columnAfterName index arr line =
  let len = arrayLength arr
  do
    lineStart <- sourcePositionToOffset index (line + 1) 0
    let endCol = identRunLen arr len lineStart 0
    if endCol == 0 then None else Some endCol

-- Length of the leading identifier run starting at byte `i` (stops at EOL/EOF).
identRunLen : Array Char -> Int -> Int -> Int -> Int
identRunLen arr len i0 acc0 = go i0 acc0
  where
    go i acc
      | i >= len = acc
      | arrayGetUnsafe i arr == '\n' = acc
      | isIdentChar (arrayGetUnsafe i arr) = go (i + 1) (acc + 1)
      | otherwise = acc

-- inlay hints for a buffer: zip parse decls with positions, filter to
-- unsignatured value bindings present in the env, place one hint each.  The
-- env is hover's (`hoverEnvFor`), so an import-bearing buffer's hints come
-- from its project analysis, not from the buffer typechecked alone.
inlayHints : String ->
  String ->
  String ->
  String ->
  String ->
  Docs ->
  <IO> List Json
inlayHints runtimeSrc coreSrc stdlibDir uri src docs =
  match hoverEnvFor runtimeSrc coreSrc stdlibDir uri src docs
    None => []
    Some env => match docsParsed uri src docs
      None => []
      Some (decls, positions) =>
        inlayZip
          (indexSource src)
          (stringToChars src)
          decls
          (positionsDecls positions)
          env.heTypeScope
          (schemesByName env.heSchemes)

-- Each name's first scheme.
schemesByName : List (String, PubScheme) -> OrdMap PubScheme
schemesByName =
  fold
    (held (name, scheme) =>
      if omHasKey name held then held else omInsert name scheme held)
    omEmpty

-- The (0-based line, col) right after a decl's name: the real name `Loc`'s end
-- position (#331) when there is one, else the old `columnAfterName` heuristic
-- over the decl's start line.
inlayNamePos : SourceIndex -> Array Char -> DeclPos -> Option (Int, Int)
inlayNamePos index arr p = match declPosNameLoc p
  Some (Loc _ _ _ el ec) => do
    off <- sourcePositionToOffset index el ec
    offsetToUtf16Position index off
  None =>
    map
      (col => (declPosLine p - 1, col))
      (columnAfterName index arr (declPosLine p - 1))

-- `name` always comes from `declBindingName d`, i.e. the BUFFER's own top-level
-- binder, and `env` is the buffer's own schemes, so the hit renders the context
-- the buffer's binding was published with.
inlayZip : SourceIndex ->
  Array Char ->
  List Decl ->
  List DeclPos ->
  TypeScope ->
  OrdMap PubScheme ->
  List Json
inlayZip index arr decls poss scope env = go decls poss
  where
    signed = omFromNames (filterMap signedName decls) omEmpty
    go (d :: ds) (p :: ps) = match declBindingName d
      None => go ds ps
      Some name =>
        if omHasKey name signed then
          go ds ps
        else match omLookup name env
          None => go ds ps
          Some sch => match inlayNamePos index arr p
            None => go ds ps
            Some (line, col) =>
              jInlayHint line col ": \{ppPubScheme (pubSchemeIn scope sch)}"
                :: go ds ps
    go _ _ = []

-- One InlayHint { position, label, paddingLeft } (mirror the OCaml create).
jInlayHint : Int -> Int -> String -> Json
jInlayHint line col label = jObject [
  ("position", jPosition line col),
  ("label", JString label),
  ("paddingLeft", JBool True),
]

handleInlayHint : String ->
  String ->
  String ->
  Json ->
  Json ->
  Docs ->
  <IO> Unit
handleInlayHint runtimeSrc coreSrc stdlibDir idJson params docs =
  let result = match requestUri params
    None => JNull
    Some uri => match docsGet uri docs
      None => JNull
      Some src =>
        selectProfileOf (placementOf stdlibDir uri)
        jArray (inlayHints runtimeSrc coreSrc stdlibDir uri src docs)
  writeMessage (responseMsg idJson result)

-- ── request-position helpers ────────────────────────────────────────────────
sourceCursor : String -> Json -> Option (Int, Int)
sourceCursor src params = sourceCursorIndexed (indexSource src) params

sourceCursorIndexed : SourceIndex -> Json -> Option (Int, Int)
sourceCursorIndexed index params = do
  pos <- get "position" params
  off <- lspPositionToOffset index pos
  map ((line, col) => (line - 1, col)) (offsetToSourcePosition index off)

-- params.textDocument.uri for a request.
requestUri : Json -> Option String
requestUri params = fieldStr "uri" (fieldOr "textDocument" params)

-- ── logging (crash diagnosis) ───────────────────────────────────────────────
--
-- Append-only session log so an unrecoverable panic leaves the CRASHING message
-- as the last line: each incoming body is logged BEFORE dispatch, and a
-- "handled" marker is logged AFTER dispatch returns.  A `recv` with no following
-- `handled` ⇒ the panic was in that message's dispatch.  Path: $MEDAKA_LSP_LOG,
-- else /tmp/medaka-lsp.log.  appendFile opens/appends/closes each call, so every
-- line is durable before the next step (no buffering to strand a pre-crash
-- entry).  Always on during the soak/dev phase; gate behind an env flag if noisy.
-- Each line is prefixed with the wall-clock epoch seconds (`wallTimeSec`, native
-- since the extern was wired) so log entries correlate to when a crash happened.
logFilePath : Unit -> <IO> String
logFilePath _ = match getEnv "MEDAKA_LSP_LOG"
  Some v => if v == "" then "/tmp/medaka-lsp.log" else v
  None => "/tmp/medaka-lsp.log"

logLine : String -> <IO> Unit
logLine s =
  let ts = wallTimeSec ()
  bestEffort
    "the log is diagnostic only; a failed append must not take the language server down"
    (appendFile
      (logFilePath ())
      (stringConcat [floatToString ts, " ", s, "\n"]))

-- ── JSON-RPC framing ────────────────────────────────────────────────────────

-- Write a JSON value as a Content-Length-framed JSON-RPC packet to stdout,
-- then flush (the buffered stdout would otherwise strand the response).
writeMessage : Json -> <IO> Unit
writeMessage j =
  let body = render j
  let n = utf8Len body
  let header = stringConcat ["Content-Length: ", intToString n, "\r\n\r\n"]
  putStr header
  putStr body
  flushStdout ()

-- Content-Length counts BYTES on the wire, but `stringLength` counts Unicode
-- CODEPOINTS.  Medaka source routinely carries multibyte UTF-8 (em-dashes,
-- arrows, box-drawing in comments), and any response embedding that text (a
-- diagnostic, a documentSymbol body) would otherwise under-declare its length —
-- the client then reads too few bytes and the frame boundary slips ("Header must
-- provide a Content-Length property", server shutdown).  utf8Len / utf8CharWidth
-- live in `compiler/support/util.mdk` (imported above).

-- A JSON-RPC response envelope: { jsonrpc, id, result }.
export
responseMsg : Json -> Json -> Json
responseMsg idJson result =
  jObject [("jsonrpc", JString "2.0"), ("id", idJson), ("result", result)]

-- A JSON-RPC error response: { jsonrpc, id, error: { code, message } }.
export
errorMsg : Json -> Int -> String -> Json
errorMsg idJson code message = jObject [
  ("jsonrpc", JString "2.0"),
  ("id", idJson),
  ("error", jObject [("code", JInt code), ("message", JString message)]),
]

-- A JSON-RPC notification envelope: { jsonrpc, method, params }.
notificationMsg : String -> Json -> Json
notificationMsg meth params = jObject [
  ("jsonrpc", JString "2.0"),
  ("method", JString meth),
  ("params", params),
]

-- ── header reading ──────────────────────────────────────────────────────────
--
-- Read header lines via readLineOpt until a blank line, accumulating the
-- Content-Length.  readLineOpt strips the trailing '\n'; a CRLF line therefore
-- arrives as "...\r", so we trim a trailing '\r'.  Returns the byte length, or
-- None at EOF (clean shutdown of the input stream).

public export data Headers = Headers Int

readHeaders : Int -> <IO> Option Int
readHeaders lenAcc = match readLineOpt ()
  None => None
  Some raw =>
    let line = stripCR raw
    if line == "" then
      Some lenAcc
    else
      let lenAcc2 = optionOr lenAcc (parseContentLength line)
      readHeaders lenAcc2
-- EOF mid-stream

-- blank line ends the header block

-- Parse "Content-Length: <n>" (case-sensitive, as clients emit it).  Returns
-- the integer N or None if this header line is something else. Not anchored
-- at the end: the hand-rolled parser this replaces stopped at the first
-- non-digit and returned what it had, so trailing text after the digits
-- (there never is any, in practice) is tolerated rather than rejected —
-- preserved here by `find` rather than `isFullMatch`.
contentLengthRe : Regex
contentLengthRe = compileOrPanic "^Content-Length: *([0-9]+)"

parseContentLength : String -> Option Int
parseContentLength line = do
  m <- find contentLengthRe line
  match m.groups
    [Some g] => Int.parse g.text
    _ => None

{- ── textDocument/semanticTokens/full ────────────────────────────────────────

   Lexer-driven semantic highlighting.  The TextMate grammar in the VSCode
   extension is regex and can't parse, so the SAME type name colors
   inconsistently (e.g. in `f : List (Expr, Expr) -> Expr` the comma-followed
   `Expr` is mis-scoped vs the trailing one).  The lexer already disambiguates
   `TUpper` (type) from `TIdent` (variable), so server-emitted semantic tokens
   fix it deterministically.

   Legend (index = the "tokenType" int on the wire — keep in lockstep with
   `semanticLegend` / `semanticTokensOptions`):
     0 keyword  1 type  2 function  3 variable  4 string  5 number  6 operator

   Positions: token spans are codepoint offsets; synthetic layout tokens have
   empty spans and are filtered. SourceIndex converts offsets to zero-based
   UTF-16 positions. The wire format is delta-encoded:
   5 ints per token `[deltaLine, deltaChar, length, tokenType, tokenModifiers]`,
   tokens in start order (the lexer stream already is). -}

-- The legend, in index order.  These are standard semantic-token scope names;
-- the THEME maps them to colors.  Two are chosen for hue, not literal meaning, so
-- roles get real contrast in Cursor Dark (the most common case):
--   * type names → `class` (entity.name.type.class = blue #87c3ff), since plain
--     `type` shares the warm hue of `function` and would be indistinguishable.
--   * constructors → `macro` (#a8cc7c green), since enumMember is a near-default
--     light grey (#d6d6dd) that reads as plain text.
--   * typeclasses (interfaces) → `selfParameter` (#cc7c8a rose), so they read apart
--     from plain types (blue); `interface`/`enum` fall back to the warm `type` hue.
--   0 keyword  1 class(type)  2 macro(constructor)  3 function  4 property(field)
--   5 string   6 number  7 selfParameter(typeclass/interface)
semanticLegend : List String
semanticLegend = [
  "keyword",
  "class",
  "macro",
  "function",
  "property",
  "string",
  "number",
  "selfParameter",
]

semanticTokensOptions : Json
semanticTokensOptions = jObject [
  (
    "legend",
    jObject [
      ("tokenTypes", jArray (map JString semanticLegend)),
      ("tokenModifiers", jArray []),
    ],
  ),
  ("full", JBool True),
]

{- Token → semantic role, threaded with a small syntactic CONTEXT so the same
   token SHAPE colors by ROLE: an uppercase name is a `type` in type position but
   an enumMember (constructor) in expression/pattern position; a lowercase name
   is a `function` only at a definition head (top-level, line start) — references,
   locals and params stay default foreground.  No AST/parse is needed (the AST has
   no per-occurrence spans) and no parser changes: a single ordered pass over the
   token stream tracks indent depth, line-start, and a type/expr/data/record mode.
   Layout tokens (NEWLINE/INDENT/DEDENT) carry the depth/line-start signal and emit
   no token.  Robust on unparseable buffers (pure token walk). -}

-- Decides how an uppercase name is colored at this point.
--
-- There is no `MRecord` mode here: its only producer was the removed
-- `record` keyword (`nextMode TRecord _ = MRecord`).  Freeing `record` as an
-- ordinary identifier (#62) deleted that producer, so the mode is
-- unreachable.  This is not a highlighting regression: the
-- token it keyed on could not appear in any program that parsed, so no valid
-- source ever entered the mode — today's record fields live in `data X = { … }`
-- and are already coloured by the `MDataHead`/`MDataVariant` path.
data SMode =
  | MExpr
  | MType
  | MDataHead
  | MDataVariant
  | MDataPayload
  | MIfaceOne
  | MIfaceMany

-- depth (indent nesting; 0 = top level), lineStart (next token begins a logical
-- line), mode.
data SemCtx = SemCtx Int Bool SMode

isKeywordTok : Token -> Bool
isKeywordTok TLet = True
isKeywordTok TRec = True
isKeywordTok TWith = True
isKeywordTok TMut = True
isKeywordTok TIn = True
isKeywordTok TIf = True
isKeywordTok TThen = True
isKeywordTok TElse = True
isKeywordTok TMatch = True
isKeywordTok TData = True
isKeywordTok TInterface = True
isKeywordTok TDefault = True
isKeywordTok TImpl = True
isKeywordTok TImport = True
isKeywordTok TExport = True
isKeywordTok TPublic = True
isKeywordTok TWhere = True
isKeywordTok TOf = True
isKeywordTok TRequires = True
isKeywordTok TDo = True
isKeywordTok TAs = True
isKeywordTok TExtern = True
isKeywordTok TDeriving = True
isKeywordTok TType = True
isKeywordTok TNewtype = True
isKeywordTok TProp = True
isKeywordTok TTest = True
isKeywordTok TBench = True
isKeywordTok TEffect = True
isKeywordTok TFunction = True
isKeywordTok _ = False

-- An uppercase name's role given the current mode: constructor in expr/variant
-- position, type otherwise.
upperRole : SMode -> Int
upperRole MExpr = 2
upperRole MDataVariant = 2
upperRole _ = 1

-- The legend index for a token (None = leave default fg), given depth/lineStart/mode.
roleOf : Token -> Int -> Bool -> SMode -> Option Int
roleOf (TUpper _) _ _ MIfaceOne = Some 7  -- interface/impl name → typeclass
roleOf (TUpper _) _ _ MIfaceMany = Some 7  -- requires/deriving names → typeclass
roleOf (TUpper _) _ _ mode = Some (upperRole mode)
roleOf (TIdent _) depth lineStart _ =
  if lineStart && depth == 0 then
    Some 3  -- top-level definition head
  else
    None  -- local / param / reference
roleOf (TBacktickIdent _) _ _ _ = Some 3
roleOf (TString _) _ _ _ = Some 5
roleOf (TChar _) _ _ _ = Some 5
roleOf (TByte _) _ _ _ = Some 5
roleOf (TInterpOpen _) _ _ _ = Some 5
roleOf (TInterpMid _) _ _ _ = Some 5
roleOf (TInterpEnd _) _ _ _ = Some 5
roleOf (TInt _ _) _ _ _ = Some 6
roleOf (TWideInt _ _ _) _ _ _ = Some 6
roleOf (TFloat _) _ _ _ = Some 6
roleOf (TBool _) _ _ _ = Some 0
roleOf t _ _ _ = if isKeywordTok t then Some 0 else None

-- The mode AFTER consuming a token.
nextMode : Token -> SMode -> SMode
nextMode TData _ = MDataHead
nextMode TNewtype _ = MDataHead
nextMode TInterface _ = MIfaceOne
nextMode TImpl _ = MIfaceOne
nextMode TRequires _ = MIfaceMany
nextMode TDeriving _ = MIfaceMany
nextMode TExtern _ = MType
nextMode TType _ = MType
nextMode TOf _ = MType
nextMode TWhere _ = MExpr
nextMode (TUpper _) MIfaceOne = MType
nextMode TColon _ = MType
nextMode TEqual MDataHead = MDataVariant
nextMode TEqual _ = MExpr
nextMode TPipe MDataVariant = MDataVariant
nextMode TPipe MDataPayload = MDataVariant
nextMode (TUpper _) MDataVariant = MDataPayload
nextMode _ mode = mode

{- A classified token ready for delta-encoding: absolute 0-based line + char,
   UTF-16 length, and the legend index. -}
public export data SemTok = SemTok Int Int Int Int

-- Classify one token: its role (None = emit nothing) + the updated context.
-- Layout tokens update depth/line-start; a real token may flip the mode and
-- always clears line-start.
classify : Token -> SemCtx -> (Option Int, SemCtx)
classify TIndent (SemCtx depth ls mode) = (None, SemCtx (depth + 1) ls mode)
classify TDedent (SemCtx depth ls mode) = (None, SemCtx (depth - 1) ls mode)
classify TNewline (SemCtx depth _ mode) =
  let mode2 = if depth <= 0 then MExpr else mode
  (None, SemCtx depth True mode2)
classify tok (SemCtx depth ls mode) =
  (roleOf tok depth ls mode, SemCtx depth False (nextMode tok mode))

{- Build the absolute SemTok list, threading the context.  Filters tokens with no
   role, empty/synthetic spans (start == end), and any token straddling a line
   boundary (LSP forbids multi-line tokens; a triple-quoted or raw triple string
   can straddle lines, and those stay with TextMate). -}
semToksOf : SourceIndex ->
  List Token ->
  List (Int, Int) ->
  SemCtx ->
  Result String (List SemTok)
semToksOf _ [] _ _ = Ok []
semToksOf _ _ [] _ = Err "semantic token spans ended before the token stream"
semToksOf arr (t :: ts) ((s, e) :: ps) ctx = match classify t ctx
  (roleOpt, ctx2) => match roleOpt
    None => semToksOf arr ts ps ctx2
    Some ty =>
      if s >= e then
        semToksOf arr ts ps ctx2
      else match (offsetToUtf16Position arr s, offsetToUtf16Position arr e)
        (Some (sl, sc), Some (el, ec)) =>
          if sl == el then
            map (SemTok sl sc (ec - sc) ty :: _) (semToksOf arr ts ps ctx2)
          else
            semToksOf arr ts ps ctx2
        _ => Err "semantic token endpoint is not a source boundary"

{- Delta-encode the (start-ordered) SemTok list into the flat 5-int LSP array.
   prevLine/prevChar start at 0, so the first token's deltaLine is its absolute
   line; deltaChar is relative to prevChar only when deltaLine == 0. -}
encodeSemToks : Int -> Int -> List SemTok -> List Int
encodeSemToks _ _ [] = []
encodeSemToks prevLine prevChar ((SemTok line ch len ty) :: rest) =
  let dLine = line - prevLine
  let dChar = if dLine == 0 then ch - prevChar else ch
  dLine :: dChar :: len :: ty :: 0 :: encodeSemToks line ch rest

-- The full semantic-tokens `data` array (flat ints) for a source string.
semanticTokensData : String -> Result String (List Int)
semanticTokensData src =
  let arr = indexSource src
  match tokenizeWithOffsetPairs src
    (toks, pairs) =>
      map (encodeSemToks 0 0) (semToksOf arr toks pairs (SemCtx 0 True MExpr))

semanticTokensPrepared : PreparedSyntax -> Result String (List Int)
semanticTokensPrepared prepared = match snapshotSyntaxSource prepared
  None => Err "syntax unavailable"
  Some syntax =>
    let pairs =
      map ((SourceSpan a b) => (a, b)) (toList (syntaxTokenSpans syntax))
    map
      (encodeSemToks 0 0)
      (semToksOf
        (syntaxIndex syntax)
        (toList (syntaxTokens syntax))
        pairs
        (SemCtx 0 True MExpr))

-- ── request dispatch ────────────────────────────────────────────────────────
--
-- The driver loops: read headers → read body → parse JSON → dispatch.  The
-- state threaded through the loop is the Docs store; the runtime/core prelude
-- sources are constants for the session.

-- The `initialize` result: serverInfo + the B.10 capability set.
-- textDocumentSync = 1 (Full).  B.10.3 adds the decl/textual providers:
-- formatting / documentSymbol / definition / documentHighlight (each a plain
-- `true`).  The richer providers
-- (hover/completion/inlayHint) and ELoc expr-precise ranges are later slices.
-- `serverVersion` is threaded in from the driver (medaka_cli.mdk's
-- `medakaVersion`), the same way tools/mcp.mdk threads its own: this module
-- sits below the CLI in the dependency graph and cannot import it.
initializeResultFor : String -> Json
initializeResultFor serverVersion = jObject [
  (
    "capabilities",
    jObject [
      ("textDocumentSync", JInt 1),
      (
        "codeActionProvider",
        jObject [("codeActionKinds", jArray (map JString codeActionKinds))],
      ),
      ("documentFormattingProvider", JBool True),
      ("documentSymbolProvider", JBool True),
      ("definitionProvider", JBool True),
      ("documentHighlightProvider", JBool True),
      ("referencesProvider", JBool True),
      ("hoverProvider", JBool True),
      ("completionProvider", jObject []),
      ("inlayHintProvider", JBool True),
      ("semanticTokensProvider", semanticTokensOptions),
    ],
  ),
  (
    "serverInfo",
    jObject [("name", JString "medaka-lsp"), ("version", JString serverVersion)],
  ),
]

-- Single-document diagnostics over the buffer's located decls, through
-- `frontEnd`, with the typecheck drive's report: `None` when resolve rejected
-- the buffer and nothing was driven.  The internal-extern guard is lifted only
-- for a document `placedTrust` trusts.  A clean buffer that declares a `main`
-- the selected profile refuses carries the refusal.
singleDocumentDiagnostics : String ->
  String ->
  String ->
  Placement ->
  List Decl ->
  <IO> (List Diag, Option TcReport)
singleDocumentDiagnostics runtimeSrc coreSrc stdlibDir placement decls =
  let trust = placedTrust stdlibDir placement
  let ofStdlib = match placement
    OnDisk file _ => stdlibHolds stdlibDir file
    NoFile _ => False
  let front =
    fileFront
      (stdlibExportsReader (placedRoots stdlibDir placement))
      (documentId stdlibDir placement)
      ofStdlib
      trust.etTrusted
      trust.etClass
      runtimeSrc
      coreSrc
      decls
  let judged =
    withTargetRefusal
      runtimeSrc
      coreSrc
      (placedName placement)
      front.foDriven
      front.foDiags
  (flatMap snd judged, map (_ => front.foReport) front.foDriven)

-- ── B.10.5: project-wide (multi-file) diagnostics ───────────────────────────
--
-- When the edited buffer imports a sibling module, run analyzeProject over the
-- whole import graph (with the OPEN BUFFERS as unsaved-source overrides). The
-- buffer itself is published with the project's view; a dependency module that
-- is open is published with its own document judgement, and one that is not
-- open is published at its real path by the ledger (`tools.lsp_publish`). A
-- buffer with no (non-core) imports takes the single-document path
-- (`singleDocumentDiagnostics`).
--
-- Simplifications (consistent with the single-root compiler
-- loader, which has no medaka.toml / multi-root support — see loader.mdk):
--   * project_dir = the DIRECTORY OF THE EDITED FILE (the loader's default root),
--     not a medaka.toml / .git walk-up (no Project_config port in compiler).
--   * last-good source cache is a SESSION-LIVED module Ref (projectCache), so a
--     buffer that currently fails to parse falls back to its last-parsed source
--     across didChange events (mirror analyze_project's last_good_source Hashtbl)
--     without threading extra state through the serve loop.

-- session-lived last-good-source cache (file path → last source that parsed).
projectCache : Ref (List (String, String))
projectCache = Ref []

-- session-lived parse memo (source string → located decls): lets an import-bearing
-- buffer's UNCHANGED dependency modules skip re-parsing on every didChange (the
-- ~80% cost of an import-bearing keystroke — see driver.loader.parseCachedLocated).
-- Shared by the diagnostics path AND the project-aware hover/completion path so
-- both reuse the same parsed deps.  Source-keyed (pure parse ⇒ equal source ⇒ equal
-- decls), bounded inside loadProgramFilesLocatedCached.
projectParseCache : Ref (OrdMap (List Decl))
projectParseCache = Ref omEmpty

-- Keep the last-good source of each file a document is open for.  The load
-- names a file by its own path, which may spell it other than the URI does,
-- so both sides are compared by ledger key.
retainOpenProjectSources : Docs -> <FileRead> Unit
retainOpenProjectSources (Docs xs _ _ _ _ _ _) =
  let openKeys = omFromNames (map ((uri, _) => documentKey uri) xs) omEmpty
  projectCache :=
    filter ((path, _) => omHasKey (ledgerKey path) openKeys) !projectCache

clearSessionSourceOwners : Unit -> Unit
clearSessionSourceOwners () =
  clearLoadedSourceRecords ()
  clearProjectPassEntries ()

-- The local file a URI names (`tools.lsp_publish`), or `None` when it names
-- none; the loader works in plain paths. A raw `%` in a client's spelling is
-- ambiguous, so the decoded path wins when it exists on disk, else the text as
-- spelled when that exists, else the decoded path.
pathOfUri : String -> <FileRead> Option String
pathOfUri uri = match filter fileExists (uriSpellings uri)
  path :: _ => Some path
  [] => uriLocalPath uri

-- Where the document open under a URI is analysed: as the file at a local
-- path, in the project derived from it; or, when its URI names no local file,
-- as a text of no project whose imports resolve over the stdlib alone.
data Placement = OnDisk String DerivedProject | NoFile String

placementOf : String -> String -> <IO> Placement
placementOf stdlibDir uri = match pathOfUri uri
  Some path => OnDisk path (deriveProject stdlibDir path)
  None => NoFile uri

-- The name the document's own diagnostics are stated under: its file's path,
-- or the URI that names no file.
placedName : Placement -> String
placedName (OnDisk path _) = path
placedName (NoFile uri) = uri

-- What the internal-extern guard trusts the document for: one under the
-- stdlib, or in a project that grants `allow-internal`; a document in no
-- project is trusted for nothing.
placedTrust : String -> Placement -> <IO> EntryTrust
placedTrust stdlibDir (OnDisk file derived) =
  entryTrustFrom (projectRootFrom derived) file stdlibDir
placedTrust _ (NoFile _) =
  EntryTrust { etTrusted = False, etClass = TrustNoFile }

-- The search roots of the document's imports, the stdlib last.
placedRoots : String -> Placement -> List String
placedRoots stdlibDir (OnDisk _ derived) = targetSearchRootsOf derived stdlibDir
placedRoots stdlibDir (NoFile _) = [stdlibDir]

export
uriOfPath : String -> String
uriOfPath path = fileUri path

-- The declarations of a buffer, from the parse memo when it has them.  A buffer with
-- imports is put in the memo for the load that comes next, which narrows it to the
-- graph; one without is not, since no load would take it out.
bufferDecls : String -> Result ParseError (List Decl)
bufferDecls src = match omLookup src !projectParseCache
  Some decls => Ok decls
  None =>
    let parsed = parseLocatedResult src
    match parsed
      Ok decls if anyImport decls =>
        projectParseCache := omInsert src decls !projectParseCache
      _ => ()
    parsed

-- Whether a buffer has a non-core `import` (→ project / multi-file path).

anyImport : List Decl -> Bool
anyImport [] = False
anyImport ((DUse _ path _) :: rest) = not (namesPrelude path) || anyImport rest
anyImport ((DAttrib _ d) :: rest) = anyImport (d :: rest)
anyImport (_ :: rest) = anyImport rest

-- One analysis of an open document: each owner's diagnostics by the path the
-- load names the file at (clean files → []), the texts the load read by that
-- path, and what the analysis keeps for requests.
data Analysis =
  Analysis (List (Owner, List (String, List Diag))) (OrdMap String) (Option Kept)

-- Run analyzeProject over the graph rooted at the edited file.  `docs` already
-- holds the just-edited buffer; the read override maps a loader file path back
-- to the Docs buffer for that uri (unsaved buffers shadow disk).  The judgement
-- of the package graph the load made is the project's, whether or not the
-- module walk then failed; every other diagnostic, the at-entry copy included,
-- is the document's.
--
-- Roots mirror the build/run loader (`medaka_cli` runRunCmd): the edited file's
-- directory first (user modules shadow stdlib), then MEDAKA_ROOT/stdlib so an
-- `import json` / other stdlib module resolves (without this, a buffer importing
-- a stdlib module reports a spurious `UnknownModule`).
projectAnalysis : String ->
  String ->
  String ->
  Placement ->
  String ->
  String ->
  List (String, String) ->
  Docs ->
  <IO> Analysis
projectAnalysis runtimeSrc coreSrc stdlibDir placement uri text opens docs =
  let rootFile = placedName placement
  let load =
    editorProjectLoad
      (shippedInputs stdlibDir runtimeSrc coreSrc)
      placement
      opens
      docs
  -- The internal-extern guard is `check`'s without `--allow-internal`: the
  -- stdlib's modules, and the entry project's own when its manifest grants
  -- `allow-internal`, are trusted; a dependency's never.  The single-document
  -- path (`singleDocumentDiagnostics`) judges the same rule on the one file.
  let analysed =
    analyzeProjectKeyedSources
      (stdlibExportsReader (placedRoots stdlibDir placement))
      (checkQuery load stdlibDir)
  let judged =
    withTargetRefusal
      runtimeSrc
      coreSrc
      load.plEntry
      analysed.saDrive
      analysed.saDiags
  let named =
    map (b => if fst b == load.plEntry then (rootFile, snd b) else b) judged
  let (project, files) = match placement
    OnDisk _ derived =>
      let projectDir = projectDirOf derived
      let dependency = dependencyPlacement analysed.saJudged
      (
        graphStatements (canonicalOrSelf projectDir) analysed.saJudged,
        withEntryFault rootFile dependency named,
      )
    NoFile _ => ([], named)
  -- A resolve-blocked entry is not the last module the drive checked, so its
  -- report holds another module's locals and seed: nothing is kept.
  let kept = do
    ((report, _), graph) <- analysed.saKeyed
    if report.trPartial.paModule == graph.giEntry then
      Some (KeptGraph text graph report.trPartial)
    else
      None
  Analysis
    (project ++ [(OwnerDoc uri, notStatedBy project files)])
    analysed.saSources
    kept

-- [files] less those the statements [project] name: the load reports the
-- graph's faults and notes on the manifests the graph's judgement states.
notStatedBy : List (Owner, List (String, List Diag)) ->
  List (String, List Diag) ->
  List (String, List Diag)
notStatedBy project files =
  let stated = omFromNames (flatMap (b => map fst (snd b)) project) omEmpty
  filter (b => not (omHasKey (fst b) stated)) files

-- A package fault, and an import fault raised in a module of a dependency, are
-- published on the file they belong to; the document whose load they failed
-- gets them too, at the start of its first line, because that is the buffer an
-- editor shows.  [dependency] says whether a file is a dependency's module.
withEntryFault : String ->
  (String -> <IO> Bool) ->
  List (String, List Diag) ->
  <IO> List (String, List Diag)
withEntryFault entry dependency results =
  match packageFaults entry dependency results
    [] => results
    faults => results ++ [(entry, faults)]

packageFaults : String ->
  (String -> <IO> Bool) ->
  List (String, List Diag) ->
  <IO> List Diag
packageFaults entry dependency results =
  flatMap
    (b =>
      if fst b == entry then
        []
      else
        flatMap (atEntry entry (dependency (fst b))) (snd b))
    results

atEntry : String -> Bool -> Diag -> List Diag
atEntry entry _ (Diag _ (Coded RPackageManifest) msg _ _ _ _) =
  [mkDiag SevError RPackageManifest msg (Some (Loc entry 1 0 1 0))]
atEntry entry True (Diag _ (Coded RModuleLoad) msg _ _ _ _) =
  [mkDiag SevError RModuleLoad msg (Some (Loc entry 1 0 1 0))]
atEntry _ _ _ = []

-- Whether a file is a module of a dependency of the load [judged] made: the
-- deepest package directory of its graph holding the file is not the root
-- package's.  A graph that failed has no packages and walked no module; a
-- file no package directory holds (a stdlib module) is no dependency's.
dependencyPlacement : GraphJudged -> <IO> (String -> <IO> Bool)
dependencyPlacement judged = match judged.gjResult
  Err _ => _ => False
  Ok (_, graph) =>
    let root = canonicalOrSelf (rootPackageDir graph)
    let dirs = map canonicalOrSelf (graphPackages graph)
    file =>
      let canon = canonicalOrSelf file
      let holding = filter (dir => startsWith "\{dir}/" canon) dirs
      match maximumBy (a b => compare (stringLength a) (stringLength b)) holding
        Some dir => dir /= root
        None => False

-- Module root = nearest ancestor with medaka.toml (NOT the file's own dir), so
-- a nested module's imports (rooted at the project dir) resolve.  Falls back to
-- the file's dir when there's no medaka.toml.

-- The path the project load reads the open document [placement] places at,
-- and the reader that answers a path the load names from the open documents of
-- a `Docs`, named as `openNames` names them.  An index or a diagnostic names
-- the document at that path, and its text is the document's open buffer.  A
-- document with no file is the load's `textEntry`.  The reader is built once
-- per table and asked once per file the load reads.
lspEntryReadIn : String ->
  Placement ->
  <IO> (String, List (String, String) -> Docs -> <FileRead> (String -> <FileRead> Option String))
lspEntryReadIn stdlibDir (OnDisk rootFile derived) =
  let entryFile =
    entryFileFrom derived.dpHome [projectDirOf derived, stdlibDir] rootFile
  (
    entryFile,
    opens docs =>
      let read = openReader stdlibDir opens docs
      path => read (bufferPath rootFile entryFile path),
  )
lspEntryReadIn stdlibDir (NoFile uri) = (
  textEntry,
  opens docs =>
    let read = openReader stdlibDir opens docs
    path => if path == textEntry then docsGet uri docs else read path,
)

-- [path] as the open documents are keyed: a file the load reads at the real
-- path of the open file [rootFile] ([entryFile]) is that file's buffer.
bufferPath : String -> String -> String -> String
bufferPath rootFile entryFile path =
  if path == entryFile then rootFile else path

-- Put the profile of the project holding a document in force, chosen afresh per
-- drive because one server serves many projects.  A manifest whose `[target]`
-- cannot be read leaves the file under no profile; the fault is the package
-- graph's, which the document's analysis states.  A document in no project is
-- under no profile.
selectProfileOf : Placement -> <IO> Unit
selectProfileOf (OnDisk _ derived) =
  bestEffort
    "the package graph states the fault the profile could not be read for"
    (carryManifestProfileIn derived)
selectProfileOf (NoFile _) = selectedProfile := None

-- Analyze a freshly-edited buffer under its project's profile and publish
-- what changed.
publishFor : String ->
  String ->
  String ->
  List (String, String) ->
  String ->
  String ->
  Docs ->
  <IO> Docs
publishFor runtimeSrc coreSrc stdlibDir table uri text docs =
  let placement = placementOf stdlibDir uri
  selectProfileOf placement
  let opens = ownFirst uri table
  let (Analysis judged sources kept) =
    analyzeDocument runtimeSrc coreSrc stdlibDir placement uri text opens docs
  publishJudged (docsKeep uri kept docs) opens uri sources judged

-- The statements of the package graph judgement [judged] of the project whose
-- real root directory is [dir].  The project's owner states every manifest the
-- graph read, `[]` when clean, with the faults any reader of it finds; the
-- root graph's owner states them with the faults that depend on the root
-- (`rootDependent`) and the notes of the requirements the root replaced.  The
-- root-only owner states the root manifest with the faults of the keys only it
-- is judged for.
graphStatements : String ->
  GraphJudged ->
  <IO> List (Owner, List (String, List Diag))
graphStatements dir judged =
  let reading = judged.gjReading
  let read = map (manifest => (manifest, [])) reading.grManifests
  let rootOnly = err => elem err reading.grRootFaults
  let (notes, placed) = match judged.gjResult
    Ok (_, graph) => (withOverrideNotes (overrideNotesOf graph) read, _ => [])
    Err fault => (read, keep => diagsByManifest (placedFaults keep fault))
  let anyReader = err => not (rootOnly err || rootDependent err)
  [
    (OwnerProject dir, read ++ placed anyReader),
    (OwnerRootGraph dir, notes ++ placed rootDependent),
    (OwnerRootKeys dir, take 1 read ++ placed rootOnly),
  ]

-- Each fault [keep] picks of a failed load's packages as the diagnostic of
-- the manifest it is in, at the start of the line it is at (a `Loc` line
-- counts from 1), or of the manifest alone when the fault has no line.  A
-- fault on two lines is stated on both.  Empty for a load error that is no
-- package fault.
placedFaults : (PackageError -> Bool) -> LoadError -> List (String, Diag)
placedFaults keep (LoadPackages errs notes) =
  flatMap
    (err =>
      let text = loadErrorMessage (LoadPackages [err] notes)
      match faultSites err
        [] =>
          map
            (manifest => (manifest, mkDiag SevError RPackageManifest text None))
            (faultManifests err)
        sites =>
          map
            ((manifest, line) => (
              manifest,
              mkDiag
                SevError
                RPackageManifest
                text
                (Some (Loc manifest line 0 line 0)),
            ))
            sites)
    (filter keep errs)
placedFaults _ _ = []

-- [placed], each diagnostic filed under its manifest on its own.
diagsByManifest : List (String, Diag) -> List (String, List Diag)
diagsByManifest = map ((manifest, p) => (manifest, [p]))

-- The single-document or project analysis of a freshly-edited buffer.  A
-- buffer that does not parse is its parse error and its project's package
-- graph judgement.
analyzeDocument : String ->
  String ->
  String ->
  Placement ->
  String ->
  String ->
  List (String, String) ->
  Docs ->
  <IO> Analysis
analyzeDocument runtimeSrc coreSrc stdlibDir placement uri text opens docs =
  let own = ds => [(OwnerDoc uri, [(placedName placement, ds)])]
  match parseCachedLocated projectParseCache text
    Err e =>
      let (project, atDoc) = graphJudgement stdlibDir placement text
      Analysis
        (project
          ++ own (parseDiagnosticToDiag "" (parseErrorDiagnostic e) :: atDoc))
        omEmpty
        None
    Ok decls =>
      if anyImport decls then
        projectAnalysis
          runtimeSrc
          coreSrc
          stdlibDir
          placement
          uri
          text
          opens
          docs
      else
        -- a one-module graph: the parse memo keeps this buffer's parse alone
        retainParsed projectParseCache [text]
        let (diags, driven) =
          singleDocumentDiagnostics runtimeSrc coreSrc stdlibDir placement decls
        let kept = do
          report <- driven
          let driven = fileDriveName (documentId stdlibDir placement)
          if report.trPartial.paModule == driven then
            Some (KeptOne text (reportEnv report))
          else
            None
        let (project, atDoc) = graphJudgement stdlibDir placement text
        Analysis (project ++ own (diags ++ atDoc)) omEmpty kept

-- The judgement of the package graph of the project holding a document the
-- project path does not analyse, stated as the project path states the one its
-- load made (`graphStatements`), and the faults the document is given at the
-- start of its first line.  A document in no project has neither.
graphJudgement : String ->
  Placement ->
  String ->
  <IO> (List (Owner, List (String, List Diag)), List Diag)
graphJudgement _ (NoFile _) _ = ([], [])
graphJudgement stdlibDir (OnDisk rootFile derived) text =
  let dir = canonicalOrSelf (projectDirOf derived)
  let judged =
    judgeGraphFrom
      derived.dpHome
      (projectRootFrom derived)
      (targetSearchRootsOf derived stdlibDir)
      rootFile
  let atDoc = match judged.gjResult
    Ok _ => []
    Err fault =>
      let (_, _, d) = loadErrorDiag (Some stdlibDir) text rootFile fault
      atEntry rootFile False d
  (graphStatements dir judged, atDoc)

-- The project directory a judgement is the project owner's of.
projectDirOfJudgement : (Owner, List (String, List Diag)) -> Option String
projectDirOfJudgement (OwnerProject dir, _) = Some dir
projectDirOfJudgement _ = None

-- The project the open document [uri] is in now is the one [judged] states.
-- When it is not the one the document was in, the project it left states
-- nothing more once its directory holds no manifest: each of its owners is
-- taken back, ahead of the new judgements.  Asked once per move, of the
-- directory left.
leftProject : String ->
  Ledger ->
  List (Owner, List (String, List Diag)) ->
  <IO> (List (Owner, List (String, List Diag)), Ledger)
leftProject uri ledger judged = match filterMap projectDirOfJudgement judged
  [] => ([], ledger)
  dir :: _ =>
    let (left, homed) = homing uri dir ledger
    match left
      Some prev =>
        if manifestThere prev then
          ([], homed)
        else
          (map (owner => (owner, [])) (projectOwners prev), homed)
      None => ([], homed)

-- The ledger's key for the file at [path]: its real path, or, when it has none
-- (a dangling link), its directory's real path joined with its own name, so a
-- later live file at that path is the same entry.
ledgerKey : (path : String) -> <FileRead> String
ledgerKey path = match canonicalizePath path
  Ok real => real
  Err _ => joinPath (canonicalOrSelf (dirOf path)) (baseName path)

-- The ledger's key for the document open under [uri]: its file's, or, when
-- [uri] names no local file, [uri] itself.
documentKey : String -> <FileRead> String
documentKey uri = match pathOfUri uri
  Some path => ledgerKey path
  None => uri

-- The ledger key and URI of each open document, the one open under [own] first:
-- a file open under two URIs is named by the first.
openNames : String -> List (String, a) -> <FileRead> List (String, String)
openNames own xs = ownFirst own (openTable xs)

-- The ledger key and URI of each document in [xs]: one canonicalisation each,
-- read once per message and ordered for each analysis the message runs by
-- `ownFirst`.
openTable : List (String, a) -> <FileRead> List (String, String)
openTable xs = map ((uri, _) => (documentKey uri, uri)) xs

-- [table] with the entry open under [own] first.
ownFirst : String -> List (String, String) -> List (String, String)
ownFirst own table =
  let (ownNames, rest) = partition ((_, uri) => uri == own) table
  ownNames ++ rest

openNamesOf : String -> Docs -> <FileRead> List (String, String)
openNamesOf own (Docs xs _ _ _ _ _ _) = openNames own xs

-- Whether [key] is a path the MCP doors pass as a document key, not a URI.
isSchemeLessKey : String -> Bool
isSchemeLessKey key = uriLocalPath key == Some key

-- The URI [path] is named by: that of the open document whose file it is, as
-- its client spelled it, else its ledger key's `file:` URI. A path that is not
-- absolute, and a document keyed by a scheme-less string, belong to
-- medaka_find, whose goldens pin `uriOfPath`: no publication names them.
nameOfPath : List (String, String) -> String -> <FileRead> String
nameOfPath opens path
  | not (startsWith "/" path) = uriOfPath path
  | otherwise = match openDocumentAt opens path
    (_, Some uri) => if isSchemeLessKey uri then uriOfPath uri else uri
    (key, None) => fileUri key

-- The ledger key of the file at [path], and the URI of the open document of
-- that file [opens] lists first, if one is open.
openDocumentAt : List (String, String) ->
  String ->
  <FileRead> (String, Option String)
openDocumentAt opens path =
  let key = ledgerKey path
  (key, docsLookup key opens)

-- The URI of the open document of the file at [path] that [opens] lists first,
-- else the `file:` URI of [path] itself.
openUriOrPath : List (String, String) -> String -> <FileRead> String
openUriOrPath opens path = match snd (openDocumentAt opens path)
  Some uri => uri
  None => uriOfPath path

-- The open buffer of the file at [path], by the open document [opens] names it
-- by.  A path under [stdlibDir] is read from disk without a lookup when no
-- open document's file is under it.
openReader : String ->
  List (String, String) ->
  Docs ->
  <FileRead> (String -> <FileRead> Option String)
openReader stdlibDir opens docs =
  let stdlibRoot = "\{canonicalOrSelf stdlibDir}/"
  let stdlibOpen = any ((key, _) => startsWith stdlibRoot key) opens
  path =>
    if not stdlibOpen && startsWith "\{stdlibDir}/" path then
      None
    else match openDocumentAt opens path
      (_, Some uri) => docsGet uri docs
      (_, None) => None

-- Record each owner's judgement at the real paths of its files and publish
-- what the ledger says changed.  [sources] are the texts the load read, by the
-- path it named each file at; [uri] is the document analysed, whose own
-- diagnostics are stated under its URI when it names no file.
publishJudged : Docs ->
  List (String, String) ->
  String ->
  OrdMap String ->
  List (Owner, List (String, List Diag)) ->
  <IO> Docs
publishJudged docs opens uri sources judged =
  let (gone, before) = leftProject uri (docsLedger docs) judged
  let keyOf = path => if path == uri then documentKey uri else ledgerKey path
  let located =
    map
      ((owner, files) =>
        (owner, map ((path, ds) => (path, keyOf path, ds)) files))
      (gone ++ judged)
  let texts =
    fold
      (acc (_, files) =>
        fold
          (m (path, real, _) => match omLookup path sources
            Some text => omInsert real text m
            None => m)
          acc
          files)
      omEmpty
      located
  let after =
    fold
      (ledger (owner, files) =>
        withOwned owner (map ((_, real, ds) => (real, ds)) files) ledger)
      before
      located
  let (shown, published) = publications before after opens
  publishShown docs texts shown
  docsSetLedger published docs

-- Forget the document open under [uri], and publish each other URI of a file
-- it stated whose diagnostics the remaining analyses change.  When its buffer
-- is not its file's text on disk, or the readers of the file read another text
-- once it is gone, each other open document whose last analysis read the file
-- is then analysed again as an edit analyses it, the most recently edited
-- first, so what it states is read from the file's newest remaining open
-- buffer, else from disk.
handleDidClose : String -> String -> String -> String -> Docs -> <IO> Docs
handleDidClose runtimeSrc coreSrc stdlibDir uri docs =
  let readers = closeReaders uri docs
  let closed = closedDocs uri docs
  let (Docs xs _ _ _ _ _ _) = closed
  analyseReaders runtimeSrc coreSrc stdlibDir (openTable xs) readers closed

-- Each of [readers] still open in [docs], analysed again as an edit analyses
-- it, in order.
analyseReaders : String ->
  String ->
  String ->
  List (String, String) ->
  List String ->
  Docs ->
  <IO> Docs
analyseReaders runtimeSrc coreSrc stdlibDir table readers docs =
  fold
    (acc reader => match docsGet reader acc
      Some text => publishFor runtimeSrc coreSrc stdlibDir table reader text acc
      None => acc)
    docs
    readers

-- The open documents other than [uri] whose last analysis read the file of
-- the document open under [uri], without the other URIs of that file: those
-- read their own buffer first, so analysing them again states nothing new.
readersOfFile : String -> Docs -> <FileRead> List String
readersOfFile uri (Docs xs ledger _ _ _ _ _) =
  let key = documentKey uri
  filter (r => documentKey r /= key) (readersOf uri key (map fst xs) ledger)

-- The open documents whose last analysis read the file of the document open
-- under [uri], when its buffer is not that file's text on disk (or the file
-- is not on disk) or what they read moves with the close; none when neither,
-- as what they read does not change, and none when no document is open under
-- [uri].
closeReaders : String -> Docs -> <IO> List String
closeReaders uri (Docs xs ledger _ _ _ _ _) = match docsLookup uri xs
  None => []
  buffer =>
    let unchanged =
      diskText uri == buffer
        && readersText uri xs == readersText uri (docsRemove uri xs)
    if unchanged then
      []
    else
      readersOf uri (documentKey uri) (map fst xs) ledger

-- The text of the file of the document open under [uri] on disk.
diskText : String -> <IO> Option String
diskText uri = do
  path <- pathOfUri uri
  sourceForPath (_ => None) path

-- The text the open readers of the file of [uri] read among the open
-- documents [xs]: the newest open buffer of that file, else its text on disk.
readersText : String -> List (String, String) -> <IO> Option String
readersText uri xs =
  let key = documentKey uri
  let buffer =
    findMap ((u, text) => if documentKey u == key then Some text else None) xs
  match buffer
    Some text => Some text
    None => diskText uri

-- Open or change the document under [uri] to [text] and publish it; when
-- [text] is not what the readers of its file read before, each open reader is
-- then analysed again after it.
publishEdit : String ->
  String ->
  String ->
  String ->
  String ->
  Option Int ->
  Docs ->
  <IO> Docs
publishEdit runtimeSrc coreSrc stdlibDir uri text version docs =
  let docs2 = docsSetVersion uri version (docsPut uri text docs)
  let (Docs xs _ _ _ _ _ _) = docs2
  let (Docs before _ _ _ _ _ _) = docs
  let table = openTable xs
  let docs3 = publishFor runtimeSrc coreSrc stdlibDir table uri text docs2
  match readersOfFile uri docs3
    [] => docs3
    readers =>
      if readersText uri before == Some text then
        docs3
      else
        analyseReaders runtimeSrc coreSrc stdlibDir table readers docs3

-- [docs] without the document open under [uri], each URI the close changes
-- published.
closedDocs : String -> Docs -> <IO> Docs
closedDocs uri (Docs xs ledger kept versions generations next cache) =
  let open = docsRemove uri xs
  let opens = openNames uri open
  let (shown, closed) = closing uri opens ledger
  let docs = Docs open closed (docsRemove uri kept) (docsRemove
    uri
    versions) (docsRemove uri generations) next { cache |
    ecSyntax = invalidateSyntax uri cache.ecSyntax,
  }
  publishShown docs omEmpty shown
  docs

-- Publish each URI's diagnostics, measured against the text it shows: its open
-- buffer, else the text the load read, else the file on disk.
publishShown : Docs -> OrdMap String -> List (String, List Diag) -> <IO> Unit
publishShown docs texts xs0 = go xs0
  where
    go [] = ()
    go ((uri, ds) :: rest) =
      let diagnostics = match shownText docs texts uri ds
        Some text => shownJson docs uri text ds
        None =>
          map (diagnosticWithRange (jRange 0 0 0 0)) (flatMap eachPlace ds)
      let params =
        jObject [("uri", JString uri), ("diagnostics", jArray diagnostics)]
      writeMessage (notificationMsg "textDocument/publishDiagnostics" params)
      go rest

-- Disk reads must only run when neither in-memory source is available, and an
-- empty set needs no text.
shownText : Docs -> OrdMap String -> String -> List Diag -> <IO> Option String
shownText docs texts uri ds = match docsGet uri docs
  Some text => Some text
  None =>
    if isEmpty ds then
      None
    else do
      path <- pathOfUri uri
      match omLookup path texts
        Some text => Some text
        None => sourceForPath (_ => None) path

-- A syntax diagnostic on an open buffer that does not parse carries the
-- snapshot its code actions answer from.
shownJson : Docs -> String -> String -> List Diag -> List Json
shownJson docs uri text ds = match docsSnapshot uri docs
  Some snapshot if any isSyntaxDiag ds => match parseLocatedResult text
    Err e =>
      map
        (d =>
          parseDiagnosticJson
            snapshot
            (wholeDocRange text)
            d
            (parseErrorDiagnostic e))
        (flatMap eachPlace ds)
    Ok _ => diagsToJson text ds
  _ => diagsToJson text ds

isSyntaxDiag : Diag -> Bool
isSyntaxDiag (Diag _ code _ _ _ _ _) = diagIdIsSyntax code

-- Extract a textDocument/{didOpen,didChange} uri + text and publish.
-- didOpen:   params.textDocument.{uri,text}
-- didChange: params.textDocument.uri + params.contentChanges[last].text
--            (Full sync: the last change replaces the whole document).
handleDidOpen : String -> String -> String -> Json -> Docs -> <IO> Docs
handleDidOpen runtimeSrc coreSrc stdlibDir params docs =
  match fieldStr "uri" (fieldOr "textDocument" params)
    None => docs
    Some uri => match fieldStr "text" (fieldOr "textDocument" params)
      None => docs
      Some text =>
        let version = asInt (fieldOr "version" (fieldOr "textDocument" params))
        publishEdit runtimeSrc coreSrc stdlibDir uri text version docs

handleDidChange : String -> String -> String -> Json -> Docs -> <IO> Docs
handleDidChange runtimeSrc coreSrc stdlibDir params docs =
  match fieldStr "uri" (fieldOr "textDocument" params)
    None => docs
    Some uri => match lastChangeText (fieldOr "contentChanges" params)
      None => docs
      Some text =>
        let version = asInt (fieldOr "version" (fieldOr "textDocument" params))
        publishEdit runtimeSrc coreSrc stdlibDir uri text version docs

samePosition : Json -> Json -> Bool
samePosition a b =
  asInt (fieldOr "line" a) == asInt (fieldOr "line" b)
    && asInt (fieldOr "character" a) == asInt (fieldOr "character" b)
    && asInt (fieldOr "line" a) /= None
    && asInt (fieldOr "character" a) /= None

sameRange : Json -> Json -> Bool
sameRange a b =
  samePosition (fieldOr "start" a) (fieldOr "start" b)
    && samePosition (fieldOr "end" a) (fieldOr "end" b)

actionDiagnosticMatches : SourceSnapshot -> String -> Json -> Json -> Bool
actionDiagnosticMatches snapshot code range diagnostic =
  let expected = snapshotJson snapshot
  let actual = fieldOr "data" diagnostic
  fieldStr "uri" actual == fieldStr "uri" expected
    && asInt (fieldOr "generation" actual)
      == asInt (fieldOr "generation" expected)
    && fieldOr "code" diagnostic == JString code
    && sameRange (fieldOr "range" diagnostic) range

-- The Docs store it leaves holds the lint result the next request may reuse.
handleCodeAction : Json -> Json -> Docs -> <IO> Docs
handleCodeAction id params docs =
  let (actions, left) = codeActionsFor params docs
  writeMessage (responseMsg id (jArray actions))
  left

codeActionsFor : Json -> Docs -> <IO> (List Json, Docs)
codeActionsFor params docs = match requestUri params
  None => ([], docs)
  Some uri => match (docsGet uri docs, docsSnapshot uri docs)
    (Some text, Some snapshot) => match bufferDecls text
      Err e => (parseErrorActions params snapshot text e, docs)
      Ok _ =>
        let (Docs xs ledger kept versions generations next cache) = docs
        let (actions, linted) =
          documentActions
            cache.ecLint
            snapshot
            (pathOfUri uri)
            (shownTo uri (documentKey uri) ledger)
            (fieldOr "range" params)
            (fieldOr "context" params)
        (
          actions,
          Docs xs ledger kept versions generations next { cache |
            ecLint = linted,
          },
        )
    _ => ([], docs)

-- The fixes of the parse error [e] of [text], when the request names the diagnostic
-- the server published for it.
parseErrorActions : Json -> SourceSnapshot -> String -> ParseError -> List Json
parseErrorActions params snapshot text e =
  let pd = parseErrorDiagnostic e
  let range =
    optionOr JNull (locToLspRange (indexSource text) (diagnosticLoc pd))
  let context = fieldOr "context" params
  let diagnostics =
    fieldOr "diagnostics" context |> asArray |> map toList |> optionOr []
  if kindAsked context "quickfix"
    && any
      (actionDiagnosticMatches snapshot (codeText (diagnosticCode pd)) range)
      diagnostics then
    parseDiagnosticActions snapshot [pd]
  else
    []

-- ── B.10.3 request handlers ─────────────────────────────────────────────────
-- Each looks the doc up in the store and writes a JSON-RPC response.  A missing
-- doc / no-identifier-at-cursor yields the LSP "no result" — JNull (mirroring
-- the OCaml handlers returning None, which the rpc layer renders as null).

-- textDocument/formatting → TextEdit[] (or [] when already formatted).
-- A byte-pinned file is answered with an error instead of edits, because the
-- client applies the edits on save; a document that needs no edit is never
-- refused.
handleFormatting : Json -> Json -> Docs -> <IO> Unit
handleFormatting idJson params docs = match requestUri params
  None => writeMessage (responseMsg idJson JNull)
  Some uri => match docsGet uri docs
    None => writeMessage (responseMsg idJson JNull)
    Some src => match formattingEdits src
      [] => writeMessage (responseMsg idJson (jArray []))
      edits => match pinnedFormatRefusal uri
        Some refusal => writeMessage (errorMsg idJson (-32803) refusal)
        None => writeMessage (responseMsg idJson (jArray edits))

-- The refusal for a document whose local file is byte-pinned.  A path that is
-- not on disk yet cannot be listed, so it is not consulted.
pinnedFormatRefusal : String -> <IO> Option String
pinnedFormatRefusal uri = match pathOfUri uri
  Some path if fileExists path => pinnedRefusal path
  _ => None

-- textDocument/documentSymbol → DocumentSymbol[].  The syntax is taken as prepared: a
-- document over the cache's limits has symbols too.
handleDocumentSymbol : Json -> Json -> Docs -> <IO> Docs
handleDocumentSymbol idJson params docs =
  let (result, updated) = match requestUri params
    None => (JNull, docs)
    Some uri =>
      let (held, syntax) = docsPrepareResult uri docs
      let symbols = do
        revision <- docsRevision uri docs
        prepared <- syntax
        toOption (symbolsFromRecovered revision prepared)
      (option JNull jArray symbols, held)
  writeMessage (responseMsg idJson result)
  updated

cursorIdentifier : String -> Json -> Option (Int, Int, String)
cursorIdentifier src params = do
  let index = indexSource src
  (line, col) <- sourceCursorIndexed index params
  name <- identifierAt index (stringToChars src) line col
  Some (line, col, name)

-- The index of the project [rootFile] is in, read through the open documents
-- [opens] names (`openNames`).
projectRefIndexPrepared : String ->
  String ->
  String ->
  DerivedProject ->
  String ->
  List (String, String) ->
  Docs ->
  <IO> (RefIndex, Docs, Option PreparedSyntax)
projectRefIndexPrepared runtimeSrc coreSrc stdlibDir derived rootFile opens docs =
  let projectDir = projectDirOf derived
  let (entryFile, readIn) = lspEntryReadIn stdlibDir (OnDisk rootFile derived)
  let rootUri = openUriOrPath opens rootFile
  let (initial, rootPrepared) = docsPrepareResult rootUri docs
  let current = Ref initial
  let (Docs _ _ _ _ _ _ cache) = docs
  let budget =
    Ref
      (max
        0
        (max 1 (syntaxCacheEntryLimit cache.ecSyntax)
          - (match docsResident rootUri docs
            None => 1
            Some _ => 0)))
  let root = Ref rootPrepared
  let sources = projectSources (readIn opens docs) projectDir
  let earlier = match cache.ecIndex
    Some kept if kept.kxRoot == projectDir => kept.kxParses
    _ => omEmpty
  let parses = Ref omEmpty
  let room = Ref keptParseLimit
  -- A text no open buffer has the parse of: parsed once while its parse is kept.
  let parseKept src =
    let found = match omLookup src earlier
      Some parsed => Some parsed
      None => parseWithPositionsOpt src
    match found
      Some parsed if stringLength src <= !room =>
        room := !room - stringLength src
        parses := omInsert src parsed !parses
      _ => ()
    found
  let parse =
    path0 src =>
      let path = bufferPath rootFile entryFile path0
      let uri = openUriOrPath opens path
      match docsGet uri !current
        Some text if text == src =>
          let before =
            if path == rootFile then !root else docsResident uri !current
          let prepared = match before
            None if !budget > 0 =>
              budget := !budget - 1
              let (updated, fresh) = docsPrepareResult uri !current
              current := updated
              fresh
            _ => before
          match prepared
            Some value => match snapshotSyntaxSource value
              Some _ =>
                stageBump "lsp.project.parsed_hit"
                structuralParsed value
              None => parseKept src
            None => parseKept src
        _ => parseKept src
  match cache.ecIndex
    Some kept if kept.kxRoot == projectDir && kept.kxSources == sources =>
      stageBump "lsp.project.index_hit"
      (kept.kxIndex, initial, rootPrepared)
    _ =>
      let idx = buildRefIndexOver parse projectDir sources runtimeSrc coreSrc
      let built = KeptIndex {
        kxRoot = projectDir,
        kxSources = sources,
        kxIndex = idx,
        kxParses = !parses,
      }
      (idx, docsKeepIndex (Some built) !current, !root)

-- textDocument/definition → Location[] (singleton) or null.
handleDefinition : String ->
  String ->
  String ->
  Json ->
  Json ->
  Docs ->
  <IO> Docs
handleDefinition runtimeSrc coreSrc stdlibDir idJson params docs =
  let (result, updated) = match requestUri params
    None => (JNull, docs)
    Some uri => match docsGet uri docs
      None => (JNull, docs)
      Some src =>
        projectDefinitionPrepared
          runtimeSrc
          coreSrc
          stdlibDir
          uri
          src
          params
          docs
  writeMessage (responseMsg idJson result)
  updated

projectDefinitionPrepared : String ->
  String ->
  String ->
  String ->
  String ->
  Json ->
  Docs ->
  <IO> (Json, Docs)
projectDefinitionPrepared runtimeSrc coreSrc stdlibDir uri src params docs =
  match cursorIdentifier src params
    None => (JNull, docs)
    Some (line, col, _) => match placementOf stdlibDir uri
      -- A document in no project has no index: only its own binders answer.
      NoFile _ => (
        definitionResultParsed uri src params (parseWithPositionsOpt src),
        docs,
      )
      placement@(OnDisk rootFile derived) =>
        let opens = openNamesOf uri docs
        let (idx, updated, root) =
          projectRefIndexPrepared
            runtimeSrc
            coreSrc
            stdlibDir
            derived
            rootFile
            opens
            docs
        let (entryFile, readIn) = lspEntryReadIn stdlibDir placement
        let result = match binderAt idx entryFile (line + 1) col
          None => definitionResultParsed uri src params (match root
            None => parseWithPositionsOpt src
            Some prepared => parsedOr src prepared)
          Some key =>
            jArray
              (locationsJson
                (readIn opens updated)
                opens
                (sortBy compareUseLoc (defsOf idx key)))
        (result, updated)

-- The definition of the cursor's name in this source alone; a name another file defines
-- has none.
definitionResultParsed : String ->
  String ->
  Json ->
  Option (List Decl, Positions) ->
  Json
definitionResultParsed uri src params parsed = match loneNameAt src params
  Some name => match definitionRangeParsed src name parsed
    None => JNull
    Some range => jArray [jObject [("uri", JString uri), ("range", range)]]
  None => JNull

-- The name under the cursor, when it is one a declaration of the source can be found by
-- its spelling for: not a qualified name, nor a field.
loneNameAt : String -> Json -> Option String
loneNameAt src params = do
  cursor <- sourceCursor src params
  name <- writtenNameAt (placedIdentifiers src) cursor
  if isSome name.wnQualified || name.wnSort == SortField then
    None
  else
    Some name.wnText

-- textDocument/references → Location[] (cross-file, #254 Stage 1): build (or
-- load-and-build) the whole-project reference index
-- rooted at this buffer's project, resolve the click to a `BinderKey` via
-- `binderAt`, then emit every recorded use — plus the def site when
-- `includeDeclaration` (default true, F6) — as `{uri, range}` pairs across
-- files. A position off any identifier, or one that resolves to nothing
-- indexed (unparseable sibling, external/prelude symbol with zero project
-- uses, …), returns `[]` — NEVER a crash, NEVER a wrong hit (F2 best-effort).
-- `identifierAt` gates the (potentially whole-project) index build the same
-- way `hoverFor`/`typeAtPoint` gate their env build: resolve the cheap,
-- pure check first, only pay for the project load on an actual identifier.
handleReferences : String ->
  String ->
  String ->
  Json ->
  Json ->
  Docs ->
  <IO> Docs
handleReferences runtimeSrc coreSrc stdlibDir idJson params docs =
  let (result, updated) = match requestUri params
    None => (JNull, docs)
    Some uri => match docsGet uri docs
      None => (JNull, docs)
      Some src =>
        referencesResultPrepared
          runtimeSrc
          coreSrc
          stdlibDir
          uri
          src
          params
          docs
  writeMessage (responseMsg idJson result)
  updated

-- TRUE WHOLE-PROJECT scope, not
-- one entry's import closure (#254 Stage 1.1: the entry-rooted
-- `buildRefIndex` only walks the clicked file's OWN imports downward, so a
-- query on a leaf module's DEFINITION missed every use in a file that
-- IMPORTS it — a reverse-dependent is never on that closure. `findProjectRoot`
-- + `tools.refindex.buildRefIndexProject` fixes this: enumerate every `.mdk`
-- under the project root and index all of them, so a click anywhere in the
-- project finds uses anywhere else in the project). `binderAt`/`usesOf`/
-- `defsOf` resolve through import origin + re-export chains + lexical scope
-- (never spelling), so shadowing, `import m as A`, selective/`as`-renamed
-- imports, and same-name-in-two-modules are each resolved correctly by
-- construction (docs/design/REFERENCES-RENAME-DESIGN.md §5). `uri` is the
-- Docs-table key for the CLICKED buffer (so unsaved edits there win, exactly
-- like `projectEntryEnv`); every OTHER project file is read through the same
-- `docs`-then-disk override the loader already uses elsewhere, so an unsaved
-- sibling buffer's edits are seen too. Each result entry's own `uri` is the one
-- the publisher names that file by (`nameOfPath`), independent of the query's
-- own `uri` shape. F1 (locked):
-- intra-project only — `buildRefIndexProject` enumerates under the project
-- root alone, never the separate stdlib root, so it never descends into
-- stdlib/prelude bodies.
referencesResultPrepared : String ->
  String ->
  String ->
  String ->
  String ->
  Json ->
  Docs ->
  <IO> (Json, Docs)
referencesResultPrepared runtimeSrc coreSrc stdlibDir uri src params docs =
  match cursorIdentifier src params
    None => (jArray [], docs)
    Some (line, col, _) => match placementOf stdlibDir uri
      -- A document in no project has no index to search.
      NoFile _ => (jArray [], docs)
      placement@(OnDisk rootFile derived) =>
        let opens = openNamesOf uri docs
        let (idx, updated, _) =
          projectRefIndexPrepared
            runtimeSrc
            coreSrc
            stdlibDir
            derived
            rootFile
            opens
            docs
        let (entryFile, readIn) = lspEntryReadIn stdlibDir placement
        let result = match binderAt idx entryFile (line + 1) col
          None => jArray []
          Some key =>
            jArray
              (referenceLocations
                (readIn opens updated)
                opens
                idx
                key
                (includeDeclarationOf params))
        (result, updated)

-- Every recorded use of `key`, plus its def site(s) when `includeDecl`. `defsOf`
-- is `[]` for an external/prelude key (F1: intra-project scope), which correctly
-- drops the declaration line.
--
-- `defsOf` is plural (#964): a MULTI-CLAUSE top-level function is N separate
-- `DFunDef` decls sharing ONE BinderKey, so it has N clause-head def sites and
-- find-references must report EVERY one. Reporting just one head silently omitted
-- the others — an incomplete result here, and a source-corrupting one for a
-- rename built on the same set.
--
-- NO DEDUP IS DONE HERE, and that is a claim about the INDEX, not an oversight:
--   * def-vs-use — a def site is never also a use (`recordDef` never pushes into
--     `refs`), so the two lists cannot overlap;
--   * def-vs-def — `refindex.mdk`'s `pushDef` refuses a (uri, span) it already
--     holds, so `defsOf` cannot itself repeat one.
-- The second half is load-bearing and was NOT free: `defsOfDecl` records a record
-- field once PER VARIANT at the enclosing `data` decl's single name `Loc`, so
-- without that check `data T = A { x : Int } | B { x : Int }` would put the same
-- range in this list twice — and two edits over an identical range in one
-- `WorkspaceEdit` is rejected by strict LSP clients and double-applied by lenient
-- ones. If either invariant above is ever weakened, dedup MUST appear here.
--
-- DETERMINISM: sorted by (path, start line, start char) BEFORE rendering —
-- neither `usesOf`'s underlying `Ref`-list nor the whole-project build order
-- (`buildRefIndexProject`, refindex.mdk) is guaranteed stable across
-- runs/machines (the build order itself now sorts too, but this output-level
-- sort is the robust fix: it makes the RESULT order-stable no matter how the
-- index was built). #912 bounced the merge queue on exactly this — one
-- runner's golden didn't match another's. The def site is sorted IN with the
-- uses, not pinned to the front — nothing in the spec/F6 requires it first.
referenceLocations : (String -> <FileRead> Option String) ->
  List (String, String) ->
  RefIndex ->
  String ->
  Bool ->
  <IO> List Json
referenceLocations read opens idx key includeDecl =
  let uses = usesOf idx key
  let all = if includeDecl then defsOf idx key ++ uses else uses
  locationsJson read opens (sortBy compareUseLoc all)

-- (path, then start line, then start char) — see `referenceLocations`.
compareUseLoc : (String, Loc) -> (String, Loc) -> Ordering
compareUseLoc (p1, Loc _ sl1 sc1 _ _) (p2, Loc _ sl2 sc2 _ _) =
  match compare p1 p2
    Lt => Lt
    Gt => Gt
    Eq => match compare sl1 sl2
      Lt => Lt
      Gt => Gt
      Eq => compare sc1 sc2

-- The text of [path]: what [read] holds for it, else the file on disk.
sourceForPath : (String -> <FileRead> Option String) ->
  String ->
  <IO> Option String
sourceForPath read path = match read path
  Some src => Some src
  None => match readFile path
    Ok src => Some src
    Err _ => None

-- Each location's range is measured against the text the index was built from,
-- so [read] must answer a path the load names with the open buffer, not with
-- the file on disk.
locationsJson : (String -> <FileRead> Option String) ->
  List (String, String) ->
  List (String, Loc) ->
  <IO> List Json
locationsJson _ _ [] = []
locationsJson read opens ((path, loc) :: rest) =
  let index = map indexSource (sourceForPath read path)
  locationsForPath read opens path index ((path, loc) :: rest)

locationsForPath : (String -> <FileRead> Option String) ->
  List (String, String) ->
  String ->
  Option SourceIndex ->
  List (String, Loc) ->
  <IO> List Json
locationsForPath read opens path index rows = go (nameOfPath opens path) rows
  where
    go _ [] = []
    go uri ((next, loc) :: rest) =
      if next /= path then
        locationsJson read opens ((next, loc) :: rest)
      else
        let tail = go uri rest
        match index
          None => tail
          Some idx => match locToLspRange idx loc
            None => tail
            Some range =>
              jObject [("uri", JString uri), ("range", range)] :: tail

-- `params.context.includeDeclaration` (LSP `ReferenceContext`). Missing
-- `context`/field, or a non-bool value, defaults to `True` (F6, locked).
includeDeclarationOf : Json -> Bool
includeDeclarationOf params = match get "context" params
  None => True
  Some ctx => match get "includeDeclaration" ctx
    Some (JBool b) => b
    _ => True

-- textDocument/documentHighlight → DocumentHighlight[].
handleHighlight : Json -> Json -> Docs -> <IO> Unit
handleHighlight idJson params docs =
  let result = match requestUri params
    None => JNull
    Some uri => match docsGet uri docs
      None => JNull
      Some src => highlightResult src (docsParsed uri src docs) params
  writeMessage (responseMsg idJson result)

highlightResult : String -> Option (List Decl, Positions) -> Json -> Json
highlightResult src parsed params =
  sourceCursor src params
    |> flatMap (highlightRanges src parsed)
    |> option JNull jArray

-- textDocument/semanticTokens/full → { data: [int] } (delta-encoded).
handleSemanticTokens : Json -> Json -> Docs -> <IO> Unit
handleSemanticTokens idJson params docs =
  let result = match requestUri params
    None => Ok JNull
    Some uri => match docsGet uri docs
      None => Ok JNull
      Some src =>
        map
          (tokens => jObject [("data", jArray (map JInt tokens))])
          (match docsPrepared uri docs
            Some prepared => match snapshotSyntaxSource prepared
              Some _ => semanticTokensPrepared prepared
              None => semanticTokensData src
            None => semanticTokensData src)
  match result
    Ok value => writeMessage (responseMsg idJson value)
    Err message =>
      writeMessage
        (jObject [
          ("jsonrpc", JString "2.0"),
          ("id", idJson),
          (
            "error",
            jObject [("code", JInt (-32603)), ("message", JString message)],
          ),
        ])

-- The `.text` of the LAST element of a contentChanges JArray (Full sync).
lastChangeText : Json -> Option String
lastChangeText (JArray arr)
  | arrayLength arr == 0 = None
  | otherwise = fieldStr "text" (arrayGetUnsafe (arrayLength arr - 1) arr)
lastChangeText _ = None

-- json field accessors specialized to the shapes we read.
export
fieldOr : String -> Json -> Json
fieldOr key j = optionOr JNull (get key j)

export
fieldStr : String -> Json -> Option String
fieldStr key j = do
  v <- get key j
  asString v

export
methodOf : Json -> Option String
methodOf msg = fieldStr "method" msg

-- One decoded message's effect on the session: the (possibly updated) Docs
-- store and a flag, True = keep looping, False = `exit` was received (stop).
public export data Step = Step Docs Bool

-- A message that holds an `id` key is a request and gets exactly one response;
-- one that holds none is a notification and gets none.
dispatch : String -> String -> String -> String -> Json -> Docs -> <IO> Step
dispatch runtimeSrc coreSrc stdlibDir serverVersion msg docs = match (
  get "id" msg,
  methodOf msg,
)
  (Some id, _) =>
    Step
      (handleRequest runtimeSrc coreSrc stdlibDir serverVersion id msg docs)
      True
  (None, Some "exit") =>
    logLine "exit (clean shutdown)"
    Step docs False
  (None, _) =>
    Step (handleNotification runtimeSrc coreSrc stdlibDir msg docs) True

handleNotification : String -> String -> String -> Json -> Docs -> <IO> Docs
handleNotification runtimeSrc coreSrc stdlibDir msg docs =
  let params = fieldOr "params" msg
  match methodOf msg
    Some "textDocument/didOpen" =>
      handleDidOpen runtimeSrc coreSrc stdlibDir params docs
    Some "textDocument/didChange" =>
      handleDidChange runtimeSrc coreSrc stdlibDir params docs
    Some "textDocument/didClose" =>
      let updated = match fieldStr "uri" (fieldOr "textDocument" params)
        Some uri => handleDidClose runtimeSrc coreSrc stdlibDir uri docs
        None => docs
      let (Docs open _ _ _ _ _ cache) = updated
      retainParsed projectParseCache (map snd open)
      retainOpenProjectSources updated
      if isEmpty open then
        clearSessionSourceOwners ()
        match cache.ecFiles
          Some receipts => receipts := omEmpty
          None => ()
      updated
    _ => docs

-- Answers the request [idJson] and returns the Docs store its handler left.  A
-- message with an `id` and no method is the client's response to a server
-- request when it carries a `result` or an `error`, and an invalid request
-- otherwise.
handleRequest : String ->
  String ->
  String ->
  String ->
  Json ->
  Json ->
  Docs ->
  <IO> Docs
handleRequest runtimeSrc coreSrc stdlibDir serverVersion idJson msg docs =
  let params = fieldOr "params" msg
  match methodOf msg
    Some "initialize" =>
      writeMessage (responseMsg idJson (initializeResultFor serverVersion))
      docs
    Some "textDocument/codeAction" => handleCodeAction idJson params docs
    Some "textDocument/formatting" =>
      handleFormatting idJson params docs
      docs
    Some "textDocument/documentSymbol" =>
      handleDocumentSymbol idJson params docs
    Some "textDocument/definition" =>
      handleDefinition runtimeSrc coreSrc stdlibDir idJson params docs
    Some "textDocument/documentHighlight" =>
      let prepared = preparedFor params docs
      handleHighlight idJson params prepared
      prepared
    Some "textDocument/references" =>
      handleReferences runtimeSrc coreSrc stdlibDir idJson params docs
    Some "textDocument/hover" =>
      handleHover runtimeSrc coreSrc stdlibDir idJson params docs
    Some "textDocument/completion" =>
      handleCompletion runtimeSrc coreSrc stdlibDir idJson params docs
      docs
    Some "textDocument/inlayHint" =>
      let prepared = preparedFor params docs
      handleInlayHint runtimeSrc coreSrc stdlibDir idJson params prepared
      prepared
    Some "textDocument/semanticTokens/full" =>
      let prepared = preparedFor params docs
      handleSemanticTokens idJson params prepared
      prepared
    Some "shutdown" =>
      writeMessage (responseMsg idJson JNull)
      docs
    Some meth =>
      writeMessage (errorMsg idJson (-32601) "method not found: \{meth}")
      docs
    None if isNone (get "result" msg) && isNone (get "error" msg) =>
      writeMessage
        (errorMsg idJson (-32600) "invalid request: `method` must be a string")
      docs
    None => docs

-- [docs] with the syntax of the document [params] names prepared.
preparedFor : Json -> Docs -> Docs
preparedFor params docs = match requestUri params
  Some uri => docsPrepare uri docs
  None => docs

-- ── the framed read/dispatch loop ───────────────────────────────────────────

-- Read one full message (headers + body), parse it, dispatch.  Returns the
-- next Step, or a terminal Step on EOF.
serveOnce : String -> String -> String -> String -> Docs -> <IO> Step
serveOnce runtimeSrc coreSrc stdlibDir serverVersion docs = match readHeaders 0
  None => Step docs False
  Some len => match readExactly len
    None => Step docs False
    Some body =>
      logLine (stringConcat ["recv ", body])
      match parse body
        Err why =>
          logLine "  parse-error: \{why}"
          writeMessage (errorMsg (requestIdIn body) (-32700) why)
          Step docs True
        Ok msg =>
          let step =
            dispatch runtimeSrc coreSrc stdlibDir serverVersion msg docs
          logLine "  handled"
          step
-- input stream closed

-- short read / EOF mid-body

-- malformed JSON body — answered, keep going

-- The session loop: serve messages until `exit` or EOF.
serve : String -> String -> String -> String -> Docs -> <IO> Unit
serve runtimeSrc coreSrc stdlibDir serverVersion docs0 = go docs0
  where
    go docs = match serveOnce runtimeSrc coreSrc stdlibDir serverVersion docs
      Step _ False => unit
      Step docs2 True => go docs2

-- Public entry point for the driver.  `serverVersion` is reported in the
-- `initialize` response's serverInfo; see `initializeResultFor`.
export
runServer : String -> String -> String -> String -> <IO> Unit
runServer runtimeSrc coreSrc stdlibDir serverVersion =
  logLine "=== medaka-lsp session start ==="
  projectCache := []
  projectParseCache := omEmpty
  serve
    runtimeSrc
    coreSrc
    stdlibDir
    serverVersion
    (docsWithFiles (Some (Ref omEmpty)))
  projectCache := []
  projectParseCache := omEmpty
  clearSessionSourceOwners ()

export
unit : Unit
unit = ()
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true) (mem "codeText" false))))
(DUse false (UseGroup ("tools" "request_id") ((mem "requestIdIn" false))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "strictDocumentSymbols" false) (mem "symbolsFromRecovered" false) (mem "wholeLineRange" false) (mem "innerDecl" false) (mem "jPosition" false) (mem "jRange" false))))
(DUse false (UseGroup ("tools" "snapshot_syntax") ((mem "PreparedSyntax" false) (mem "parseSnapshotSyntax" false) (mem "prepareSnapshotSyntaxWithCheckedDecls" false) (mem "defaultParseOptions" false) (mem "snapshotSyntaxSource" false))))
(DUse false (UseGroup ("tools" "syntax_cache") ((mem "SyntaxCache" false) (mem "emptySyntaxCache" false) (mem "defaultSyntaxCacheLimits" false) (mem "lookupSyntax" false) (mem "insertSyntax" false) (mem "invalidateSyntax" false) (mem "syntaxCacheEntryLimit" false))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "syntaxStructural" false) (mem "syntaxIndex" false) (mem "syntaxTokens" false) (mem "syntaxTokenSpans" false) (mem "SourceSpan" true))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "parsedDecls" false) (mem "parsedPositions" false))))
(DUse false (UseGroup ("tools" "lsp_diagnostics") ((mem "diagnosticJsonOr" false) (mem "diagnosticWithRange" false) (mem "parseDiagnosticJson" false) (mem "parseDiagnosticActions" false) (mem "snapshotJson" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SourceSnapshot" false) (mem "SourceRevision" true) (mem "SnapshotId" true) (mem "makeSnapshot" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "diagnosticCode" false) (mem "diagnosticLoc" false))))
(DUse false (UseGroup ("driver" "parse_diag_adapter") ((mem "parseDiagnosticToDiag" false))))
(DUse false (UseGroup ("array") ((mem "get" false "arrayGet") (mem "sliceClamped" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "render" false) (mem "parse" false) (mem "get" false) (mem "asString" false) (mem "asInt" false) (mem "asArray" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "FactReceipt" false) (mem "shippedInputs" false) (mem "stdlibModuleParser" false) (mem "seedSessionFacts" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" true) (mem "DiagId" true) (mem "diagIdIsSyntax" false) (mem "eachPlace" false) (mem "Severity" true) (mem "mkDiag" false) (mem "fileFront" false) (mem "FrontOutput" true) (mem "analyzeProjectKeyedSources" false) (mem "SourcesAnalysis" true) (mem "loadErrorDiag" false) (mem "withOverrideNotes" false) (mem "projectEntryAnalysisOr" false) (mem "ProjectLoad" true) (mem "rootsOwnership" false) (mem "checkQuery" false) (mem "GraphId" false) (mem "graphIdSame" false) (mem "stdlibExportsReader" false) (mem "clearProjectPassEntries" false) (mem "internalFrontWalk" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "LoadError" true) (mem "isPreludeFile" false) (mem "stdlibHolds" false) (mem "entryFileFrom" false) (mem "parseCachedLocated" false) (mem "retainParsed" false) (mem "clearLoadedSourceRecords" false) (mem "GraphJudged" false) (mem "judgeGraphFrom" false) (mem "overrideNotesOf" false) (mem "targetSearchRootsOf" false) (mem "loadErrorMessage" false) (mem "EntryTrust" true) (mem "entryTrustFrom" false) (mem "DerivedProject" true) (mem "deriveProject" false) (mem "projectDirOf" false) (mem "projectRootFrom" false) (mem "textEntry" false) (mem "namesPrelude" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageError" false) (mem "faultSites" false) (mem "faultManifests" false) (mem "rootDependent" false) (mem "graphPackages" false) (mem "rootPackageDir" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false) (mem "baseName" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "manifestThere" false))))
(DUse false (UseGroup ("tools" "lsp_actions") ((mem "KeptLint" false) (mem "codeActionKinds" false) (mem "documentActions" false) (mem "kindAsked" false))))
(DUse false (UseGroup ("tools" "lsp_publish") ((mem "Owner" true) (mem "Ledger" false) (mem "emptyLedger" false) (mem "withOwned" false) (mem "homing" false) (mem "closing" false) (mem "publications" false) (mem "readersOf" false) (mem "fileUri" false) (mem "uriLocalPath" false) (mem "uriSpellings" false) (mem "projectOwners" false) (mem "shownTo" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false) (mem "offsetToSourcePosition" false) (mem "offsetToUtf16Position" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "locToLspRange" false) (mem "lspPositionToOffset" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfileIn" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseLocatedResult" false) (mem "parseErrorDiagnostic" false) (mem "parseWithPositionsOpt" false) (mem "positionsDecls" false) (mem "Positions" false) (mem "DeclPos" false) (mem "declPosLine" false) (mem "declPosEndLine" false) (mem "declPosNameLoc" false) (mem "declPosChildLocs" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "fileDriveName" false) (mem "resolveFile" false) (mem "TrustClass" true))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "util") ((mem "utf8Len" false) (mem "startsWith" false) (mem "allList" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("string") ((mem "stripCR" false) (mem "stripPrefix" false) (mem "indexOf" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "compileOrPanic" false) (mem "find" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarStamped" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "corePrivateNames" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" true))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "TypeScope" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" true) (mem "PartialAnalysis" true) (mem "ScopeNames" true) (mem "TcReport" true) (mem "ppPubScheme" false) (mem "pubSchemeIn" false) (mem "publishedEntrySchemes" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "withTargetRefusal" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false) (mem "checkOneReportK" false) (mem "entrySplit" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "BinderKind" true) (mem "FileScopes" false) (mem "bindersNamed" false) (mem "binderOf" false) (mem "buildScopes" false) (mem "isLocalBinder" false))))
(DUse false (UseGroup ("tools" "name_places") ((mem "NamePlace" true) (mem "placeAt" false) (mem "placedIdentifiers" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" true))))
(DUse false (UseGroup ("tools" "refindex") ((mem "ProjectSource" false) (mem "RefIndex" false) (mem "buildRefIndexOver" false) (mem "projectSources" false) (mem "binderAt" false) (mem "usesOf" false) (mem "defsOf" false))))
(DUse false (UseGroup ("list") ((mem "sortBy" false) (mem "take" false) (mem "maximumBy" false) (mem "partition" false) (mem "findMap" false) (mem "reverse" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "fieldName" false) (mem "ifaceMethodName" false) (mem "implMethodName" false) (mem "letBindName" false) (mem "locLine" false) (mem "Decl" true) (mem "ExternDecl" true) (mem "Ty" true) (mem "Loc" true) (mem "Variant" true) (mem "ConPayload" true) (mem "LetBind" true) (mem "UsePath" true))))
(DData Public "Docs" () ((variant "Docs" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Ledger") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kept"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Int") (TyCon "EditorCache")))) ())
(DData Abstract "EditorCache" () ((variant "EditorCache" (ConNamed (field "ecSyntax" (TyCon "SyntaxCache")) (field "ecFiles" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "FactReceipt"))))) (field "ecLint" (TyApp (TyCon "Option") (TyCon "KeptLint"))) (field "ecIndex" (TyApp (TyCon "Option") (TyCon "KeptIndex")))))) ())
(DData Private "KeptIndex" () ((variant "KeptIndex" (ConNamed (field "kxRoot" (TyCon "String")) (field "kxSources" (TyApp (TyCon "List") (TyCon "ProjectSource"))) (field "kxIndex" (TyCon "RefIndex")) (field "kxParses" (TyApp (TyCon "OrdMap") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))))) ())
(DTypeSig false "keptParseLimit" (TyCon "Int"))
(DFunDef false "keptParseLimit" () (ELit (LInt 1048576)))
(DData Abstract "Kept" () ((variant "KeptOne" (ConPos (TyCon "String") (TyCon "HoverEnv"))) (variant "KeptGraph" (ConPos (TyCon "String") (TyCon "GraphId") (TyCon "PartialAnalysis")))) ())
(DTypeSig true "emptyDocs" (TyCon "Docs"))
(DFunDef false "emptyDocs" () (EApp (EVar "docsWithFiles") (EVar "None")))
(DTypeSig false "docsWithFiles" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "FactReceipt")))) (TyCon "Docs")))
(DFunDef false "docsWithFiles" ((PVar "files")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EListLit)) (EVar "emptyLedger")) (EListLit)) (EListLit)) (EListLit)) (ELit (LInt 0))) (ERecordCreate "EditorCache" ((fa "ecSyntax" (EApp (EVar "emptySyntaxCache") (EVar "defaultSyntaxCacheLimits"))) (fa "ecFiles" (EVar "files")) (fa "ecLint" (EVar "None")) (fa "ecIndex" (EVar "None"))))))
(DTypeSig true "docsPut" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyCon "Docs")))))
(DFunDef false "docsPut" ((PVar "uri") (PVar "src") (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EBinOp "::" (ETuple (EVar "uri") (EVar "src")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "xs")))) (EVar "ledger")) (EVar "kept")) (EVar "versions")) (EBinOp "::" (ETuple (EVar "uri") (EVar "next")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "generations")))) (EBinOp "+" (EVar "next") (ELit (LInt 1)))) (ERecordUpdate (EVar "cache") ((fa "ecSyntax" (EApp (EApp (EVar "invalidateSyntax") (EVar "uri")) (EFieldAccess (EVar "cache") "ecSyntax")))))))
(DTypeSig true "mcpDocumentKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "mcpDocumentKey" ((PVar "path")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EApp (EApp (EVar "startsWith") (ELit (LString "./"))) (EVar "path"))) (EApp (EApp (EVar "startsWith") (ELit (LString "../"))) (EVar "path"))) (EVar "path") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "None") () (EBinOp "++" (ELit (LString "./")) (EVar "path"))) (arm (PCon "Some" (PVar "slash")) () (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString ":"))) (EVar "path")) (arm (PCon "Some" (PVar "colon")) () (EIf (EBinOp "<" (EVar "colon") (EVar "slash")) (EBinOp "++" (ELit (LString "./")) (EVar "path")) (EVar "path"))) (arm (PCon "None") () (EVar "path"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "docsKeep" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Kept")) (TyFun (TyCon "Docs") (TyCon "Docs")))))
(DFunDef false "docsKeep" ((PVar "uri") (PVar "k") (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache"))) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "kept"))) (DoLet false false (PVar "kept2") (EMatch (EVar "k") (arm (PCon "Some" (PVar "v")) () (EBinOp "::" (ETuple (EVar "uri") (EVar "v")) (EVar "rest"))) (arm (PCon "None") () (EVar "rest")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "xs")) (EVar "ledger")) (EVar "kept2")) (EVar "versions")) (EVar "generations")) (EVar "next")) (EVar "cache")))))
(DTypeSig false "docsKeepIndex" (TyFun (TyApp (TyCon "Option") (TyCon "KeptIndex")) (TyFun (TyCon "Docs") (TyCon "Docs"))))
(DFunDef false "docsKeepIndex" ((PVar "index") (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "xs")) (EVar "ledger")) (EVar "kept")) (EVar "versions")) (EVar "generations")) (EVar "next")) (ERecordUpdate (EVar "cache") ((fa "ecIndex" (EVar "index"))))))
(DTypeSig false "docsKept" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "Kept")))))
(DFunDef false "docsKept" ((PVar "uri") (PCon "Docs" PWild PWild (PVar "kept") PWild PWild PWild PWild)) (EApp (EApp (EVar "docsLookup") (EVar "uri")) (EVar "kept")))
(DTypeSig false "docsRemove" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "docsRemove" (PWild (PList)) (EListLit))
(DFunDef false "docsRemove" ((PVar "uri") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "uri")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "docsVersion" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "docsVersion" ((PVar "uri") (PCon "Docs" PWild PWild PWild (PVar "versions") PWild PWild PWild)) (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "docsLookup") (EVar "uri")) (EVar "versions"))))
(DTypeSig false "docsSetVersion" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Docs") (TyCon "Docs")))))
(DFunDef false "docsSetVersion" ((PVar "uri") (PVar "version") (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "xs")) (EVar "ledger")) (EVar "kept")) (EBinOp "::" (ETuple (EVar "uri") (EVar "version")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "versions")))) (EVar "generations")) (EVar "next")) (EVar "cache")))
(DTypeSig false "docsSnapshot" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "SourceSnapshot")))))
(DFunDef false "docsSnapshot" ((PVar "uri") (PVar "docs")) (EMatch (EVar "docs") (arm (PCon "Docs" PWild PWild PWild PWild (PVar "generations") PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsLookup") (EVar "uri")) (EVar "generations"))) (ELam ((PVar "generation")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "makeSnapshot") (EVar "uri")) (EApp (EApp (EVar "docsVersion") (EVar "uri")) (EVar "docs"))) (EVar "generation"))) (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))))))))
(DTypeSig false "docsRevision" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "SourceRevision")))))
(DFunDef false "docsRevision" ((PVar "uri") (PAs "docs" (PCon "Docs" PWild PWild PWild PWild (PVar "generations") PWild PWild))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsLookup") (EVar "uri")) (EVar "generations"))) (ELam ((PVar "generation")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "text")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "SourceRevision") (EVar "uri")) (EApp (EApp (EVar "docsVersion") (EVar "uri")) (EVar "docs"))) (EVar "generation")) (EVar "text"))))))))
(DTypeSig false "docsResident" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "PreparedSyntax")))))
(DFunDef false "docsResident" ((PVar "uri") (PAs "docs" (PCon "Docs" PWild PWild PWild PWild PWild PWild (PVar "cache")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsRevision") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "SourceRevision" PWild (PVar "version") (PVar "generation") PWild) () (EApp (EApp (EApp (EApp (EVar "lookupSyntax") (EApp (EApp (EVar "SnapshotId") (EVar "uri")) (EVar "generation"))) (EVar "version")) (EVar "defaultParseOptions")) (EFieldAccess (EVar "cache") "ecSyntax")))))))
(DTypeSig false "docsPrepared" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "PreparedSyntax")))))
(DFunDef false "docsPrepared" ((PVar "uri") (PVar "docs")) (EApp (EApp (EVar "docsResident") (EVar "uri")) (EVar "docs")))
(DTypeSig false "docsPrepare" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyCon "Docs"))))
(DFunDef false "docsPrepare" ((PVar "uri") (PVar "docs")) (EApp (EVar "fst") (EApp (EApp (EVar "docsPrepareResult") (EVar "uri")) (EVar "docs"))))
(DTypeSig false "docsPrepareResult" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyTuple (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "PreparedSyntax"))))))
(DFunDef false "docsPrepareResult" ((PVar "uri") (PAs "docs" (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache")))) (EMatch (ETuple (EApp (EApp (EVar "docsResident") (EVar "uri")) (EVar "docs")) (EApp (EApp (EVar "docsRevision") (EVar "uri")) (EVar "docs"))) (arm (PTuple (PCon "Some" (PVar "prepared")) PWild) () (ETuple (EVar "docs") (EApp (EVar "Some") (EVar "prepared")))) (arm (PTuple PWild (PCon "None")) () (ETuple (EVar "docs") (EVar "None"))) (arm (PTuple (PCon "None") (PCon "Some" (PAs "revision" (PCon "SourceRevision" PWild PWild PWild (PVar "text"))))) () (EBlock (DoLet false false (PVar "prepared") (EMatch (EApp (EApp (EVar "omLookup") (EVar "text")) (EUnOp "!" (EVar "projectParseCache"))) (arm (PCon "Some" (PVar "decls")) () (EApp (EApp (EApp (EVar "prepareSnapshotSyntaxWithCheckedDecls") (EVar "defaultParseOptions")) (EVar "revision")) (EVar "decls"))) (arm (PCon "None") () (EApp (EVar "parseSnapshotSyntax") (EVar "revision"))))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "xs")) (EVar "ledger")) (EVar "kept")) (EVar "versions")) (EVar "generations")) (EVar "next")) (ERecordUpdate (EVar "cache") ((fa "ecSyntax" (EApp (EApp (EApp (EVar "insertSyntax") (EVar "defaultParseOptions")) (EVar "prepared")) (EFieldAccess (EVar "cache") "ecSyntax")))))) (EApp (EVar "Some") (EVar "prepared"))))))))
(DTypeSig true "structuralParsed" (TyFun (TyCon "PreparedSyntax") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))
(DFunDef false "structuralParsed" ((PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "snapshotSyntaxSource") (EVar "prepared"))) (ELam ((PVar "syntax")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "syntaxStructural") (EVar "syntax"))) (ELam ((PVar "parsed")) (EApp (EVar "Some") (ETuple (EApp (EVar "parsedDecls") (EVar "parsed")) (EApp (EVar "parsedPositions") (EVar "parsed")))))))))
(DTypeSig false "docsParsed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))
(DFunDef false "docsParsed" ((PVar "uri") (PVar "src") (PVar "docs")) (EMatch (EApp (EApp (EVar "docsPrepared") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PVar "prepared")) ((GBool (EBinOp "==" (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (EApp (EVar "Some") (EVar "src"))))) (EApp (EApp (EVar "parsedOr") (EVar "src")) (EVar "prepared"))) (arm PWild () (EApp (EVar "parseWithPositionsOpt") (EVar "src")))))
(DTypeSig false "parsedOr" (TyFun (TyCon "String") (TyFun (TyCon "PreparedSyntax") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))))
(DFunDef false "parsedOr" ((PVar "src") (PVar "prepared")) (EMatch (EApp (EVar "snapshotSyntaxSource") (EVar "prepared")) (arm (PCon "Some" PWild) () (EApp (EVar "structuralParsed") (EVar "prepared"))) (arm (PCon "None") () (EApp (EVar "parseWithPositionsOpt") (EVar "src")))))
(DTypeSig false "wholeDocRange" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "wholeDocRange" ((PVar "src")) (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EVar "stringLength") (EVar "src"))) (arm (PCon "Some" (PTuple (PVar "line") PWild)) () (EApp (EApp (EApp (EApp (EVar "jRange") (ELit (LInt 0))) (ELit (LInt 0))) (EVar "line")) (ELit (LInt 0)))) (arm (PCon "None") () (EVar "JNull"))))
(DTypeSig false "diagsToJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "diagsToJson" ((PVar "src") (PVar "diags")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoExpr (EApp (EApp (EVar "map") (EApp (EApp (EVar "diagnosticJsonOr") (EVar "index")) (EApp (EVar "wholeDocRange") (EVar "src")))) (EApp (EApp (EVar "flatMap") (EVar "eachPlace")) (EVar "diags"))))))
(DTypeSig false "docsGet" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "docsGet" ((PVar "uri") (PCon "Docs" (PVar "xs") PWild PWild PWild PWild PWild PWild)) (EApp (EApp (EVar "docsLookup") (EVar "uri")) (EVar "xs")))
(DTypeSig false "docsLookup" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "docsLookup" (PWild (PList)) (EVar "None"))
(DFunDef false "docsLookup" ((PVar "uri") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "uri")) (EApp (EVar "Some") (EVar "v")) (EIf (EVar "otherwise") (EApp (EApp (EVar "docsLookup") (EVar "uri")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "docsLedger" (TyFun (TyCon "Docs") (TyCon "Ledger")))
(DFunDef false "docsLedger" ((PCon "Docs" PWild (PVar "ledger") PWild PWild PWild PWild PWild)) (EVar "ledger"))
(DTypeSig false "docsSetLedger" (TyFun (TyCon "Ledger") (TyFun (TyCon "Docs") (TyCon "Docs"))))
(DFunDef false "docsSetLedger" ((PVar "ledger") (PCon "Docs" (PVar "xs") PWild (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "xs")) (EVar "ledger")) (EVar "kept")) (EVar "versions")) (EVar "generations")) (EVar "next")) (EVar "cache")))
(DTypeSig false "fullDocRangeFmt" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "fullDocRangeFmt" ((PVar "src")) (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EVar "stringLength") (EVar "src"))) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EApp (EApp (EApp (EApp (EVar "jRange") (ELit (LInt 0))) (ELit (LInt 0))) (EVar "line")) (EVar "col"))) (arm (PCon "None") () (EVar "JNull"))))
(DTypeSig false "formattingEdits" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "formattingEdits" ((PVar "src")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "formatted")) () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (EListLit) (EListLit (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EVar "fullDocRangeFmt") (EVar "src"))) (ETuple (ELit (LString "newText")) (EApp (EVar "JString") (EVar "formatted"))))))))))))
(DTypeSig false "identStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "identStart" ((PVar "arr") (PVar "i")) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (ELit (LInt 0)) (EIf (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "arr"))) (EApp (EApp (EVar "identStart") (EVar "arr")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "identStop" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "identStop" ((PVar "arr") (PVar "len") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "len")) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "arr"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "identifierAt" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "identifierAt" ((PVar "index") (PVar "arr") (PVar "line") (PVar "col")) (EBlock (DoLet false false (PVar "len") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EVar "col"))) (ELam ((PVar "pos")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "pos") (EVar "len")) (EApp (EVar "not") (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "pos")) (EVar "arr"))))) (EVar "None") (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "identStart") (EVar "arr")) (EVar "pos"))) (DoLet false false (PVar "e") (EApp (EApp (EApp (EVar "identStop") (EVar "arr")) (EVar "len")) (EVar "pos"))) (DoExpr (EApp (EVar "Some") (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceClamped") (EVar "s")) (EVar "e")) (EVar "arr"))))))))))))
(DTypeSig false "highlightRanges" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "highlightRanges" ((PVar "src") (PVar "parsed") (PVar "cursor")) (ELet false (PVar "names") (EApp (EVar "writtenNames") (EApp (EVar "placedIdentifiers") (EVar "src"))) (ELet false (PVar "scopes") (EApp (EVar "scopesOf") (EVar "parsed")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "nameCovering") (EVar "names")) (EVar "cursor"))) (ELam ((PVar "here")) (ELet false (PVar "binderOfName") (ELam ((PVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "binderId"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "localBinderAt") (EVar "n"))) (EVar "scopes")))) (ELet false (PVar "binderHere") (EApp (EVar "binderOfName") (EVar "here")) (ELet false (PVar "alike") (ELam ((PVar "n")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "n") "wnText") (EFieldAccess (EVar "here") "wnText")) (EBinOp "==" (EFieldAccess (EVar "n") "wnQualified") (EFieldAccess (EVar "here") "wnQualified"))) (EBinOp "==" (EFieldAccess (EVar "n") "wnSort") (EFieldAccess (EVar "here") "wnSort"))) (EBinOp "==" (EApp (EVar "binderOfName") (EVar "n")) (EVar "binderHere")))) (ELet false (PVar "index") (EApp (EVar "indexSource") (EVar "src")) (EApp (EVar "Some") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "names") (EApp (EVar "filter") (EVar "alike"))) (EApp (EVar "filterMap") (ELam ((PVar "n")) (EApp (EApp (EVar "locToLspRange") (EVar "index")) (EFieldAccess (EVar "n") "wnLoc"))))) (EApp (EVar "map") (ELam ((PVar "range")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EVar "range")))))))))))))))))
(DTypeSig true "documentSymbols" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "documentSymbols" ((PVar "src")) (EApp (EVar "strictDocumentSymbols") (EVar "src")))
(DTypeSig false "declOwnNameMatches" (TyFun (TyCon "Decl") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "declOwnNameMatches" ((PVar "d") (PVar "name")) (EMatch (EApp (EVar "innerDecl") (EVar "d")) (arm (PCon "DTypeSig" PWild (PVar "n") PWild PWild) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true)) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PCon "DLetGroup" PWild (PVar "binds")) () (EApp (EApp (EVar "anyName") (EApp (EApp (EVar "map") (EVar "letBindName")) (EVar "binds"))) (EVar "name"))) (arm (PRec "DData" ((rf "dataName" (PVar "n"))) false) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PRec "DInterface" ((rf "name" (PVar "n"))) true) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PRec "DImpl" () true) () (EVar "False")) (arm (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n"))) false) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PRec "DNewtype" ((rf "newtypeName" (PVar "n"))) false) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PCon "DUse" PWild PWild PWild) () (EVar "False")) (arm (PCon "DProp" PWild (PVar "n") PWild PWild PWild) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PCon "DTest" PWild (PVar "n") PWild PWild) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PCon "DEffect" PWild (PVar "n") PWild PWild PWild PWild) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PCon "DAttrib" PWild PWild) () (EVar "False"))))
(DTypeSig false "declChildNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declChildNames" ((PVar "d")) (EMatch (EApp (EVar "innerDecl") (EVar "d")) (arm (PRec "DData" ((rf "dataCtors" (PVar "vs"))) false) () (EApp (EVar "dataChildNames") (EVar "vs"))) (arm (PRec "DNewtype" ((rf "newtypeCtor" (PVar "c"))) false) () (EListLit (EVar "c"))) (arm (PRec "DInterface" ((rf "methods" (PVar "ms"))) true) () (EApp (EApp (EVar "map") (EVar "ifaceMethodName")) (EVar "ms"))) (arm (PRec "DImpl" ((rf "methods" (PVar "ms"))) true) () (EApp (EApp (EVar "map") (EVar "implMethodName")) (EVar "ms"))) (arm (PCon "DLetGroup" PWild (PVar "binds")) () (EApp (EApp (EVar "map") (EVar "letBindName")) (EVar "binds"))) (arm PWild () (EListLit))))
(DTypeSig false "dataChildNames" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dataChildNames" ((PList)) (EListLit))
(DFunDef false "dataChildNames" ((PCons (PCon "Variant" PWild (PCon "ConNamed" (PVar "fs") (PCon "True"))) (PVar "vs"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fieldName")) (EVar "fs")) (EApp (EVar "dataChildNames") (EVar "vs"))))
(DFunDef false "dataChildNames" ((PCons (PCon "Variant" (PVar "vn") PWild) (PVar "vs"))) (EBinOp "::" (EVar "vn") (EApp (EVar "dataChildNames") (EVar "vs"))))
(DTypeSig false "anyName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "anyName" ((PList) PWild) (EVar "False"))
(DFunDef false "anyName" ((PCons (PVar "x") (PVar "xs")) (PVar "name")) (EBinOp "||" (EBinOp "==" (EVar "x") (EVar "name")) (EApp (EApp (EVar "anyName") (EVar "xs")) (EVar "name"))))
(DTypeSig false "indexOfName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "indexOfName" ((PVar "name") (PVar "xs")) (EApp (EApp (EApp (EVar "indexOfNameGo") (EVar "name")) (EVar "xs")) (ELit (LInt 0))))
(DTypeSig false "indexOfNameGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "indexOfNameGo" (PWild (PList) PWild) (EVar "None"))
(DFunDef false "indexOfNameGo" ((PVar "name") (PCons (PVar "x") (PVar "xs")) (PVar "i")) (EIf (EBinOp "==" (EVar "x") (EVar "name")) (EApp (EVar "Some") (EVar "i")) (EApp (EApp (EApp (EVar "indexOfNameGo") (EVar "name")) (EVar "xs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig false "locAtIndex" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "locAtIndex" (PWild (PList)) (EVar "None"))
(DFunDef false "locAtIndex" ((PLit (LInt 0)) (PCons (PVar "l") PWild)) (EVar "l"))
(DFunDef false "locAtIndex" ((PVar "i") (PCons PWild (PVar "ls"))) (EApp (EApp (EVar "locAtIndex") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "ls")))
(DTypeSig false "definitionRangeParsed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyApp (TyCon "Option") (TyCon "Json"))))))
(DFunDef false "definitionRangeParsed" (PWild PWild (PCon "None")) (EVar "None"))
(DFunDef false "definitionRangeParsed" ((PVar "src") (PVar "name") (PCon "Some" (PTuple (PVar "decls") (PVar "positions")))) (EApp (EApp (EApp (EApp (EApp (EVar "defZip") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EVar "stringLength") (EVar "src"))) (EVar "decls")) (EApp (EVar "positionsDecls") (EVar "positions"))) (EVar "name")))
(DTypeSig false "defZip" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "DeclPos")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Json"))))))))
(DFunDef false "defZip" ((PVar "index") (PVar "len") (PVar "xs0") (PVar "xs1") (PVar "name")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "d") (PVar "ds")) (PCons (PVar "p") (PVar "ps"))) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "defZipDeclMatch") (EVar "index")) (EVar "len")) (EVar "d")) (EVar "p")) (EVar "name")) (arm (PCon "Some" (PVar "j")) () (EApp (EVar "Some") (EVar "j"))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps"))))) (clause (PWild PWild) (EVar "None")))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "defZipDeclMatch" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Int") (TyFun (TyCon "Decl") (TyFun (TyCon "DeclPos") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Json"))))))))
(DFunDef false "defZipDeclMatch" ((PVar "index") (PVar "len") (PVar "d") (PVar "p") (PVar "name")) (EIf (EApp (EApp (EVar "declOwnNameMatches") (EVar "d")) (EVar "name")) (EApp (EApp (EApp (EApp (EVar "defZipLocOr") (EVar "index")) (EVar "len")) (EApp (EVar "declPosNameLoc") (EVar "p"))) (EVar "p")) (EIf (EVar "otherwise") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "indexOfName") (EVar "name")) (EApp (EVar "declChildNames") (EVar "d")))) (ELam ((PVar "k")) (EApp (EApp (EApp (EApp (EVar "defZipLocOr") (EVar "index")) (EVar "len")) (EApp (EApp (EVar "locAtIndex") (EVar "k")) (EApp (EVar "declPosChildLocs") (EVar "p")))) (EVar "p")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "defZipLocOr" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "DeclPos") (TyApp (TyCon "Option") (TyCon "Json")))))))
(DFunDef false "defZipLocOr" ((PVar "index") PWild (PCon "Some" (PVar "l")) PWild) (EApp (EApp (EVar "locToLspRange") (EVar "index")) (EVar "l")))
(DFunDef false "defZipLocOr" ((PVar "index") (PVar "len") (PCon "None") (PVar "p")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "wholeLineRange") (EVar "index")) (EVar "len")) (EBinOp "-" (EApp (EVar "declPosLine") (EVar "p")) (ELit (LInt 1)))) (EApp (EVar "declPosEndLine") (EVar "p")))))
(DTypeSig false "docEnv" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "HoverEnv"))))))
(DFunDef false "docEnv" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "docId") (PVar "userRaw")) (EBlock (DoLet false false (PVar "walk") (EApp (EApp (EApp (EVar "internalFrontWalk") (EListLit)) (EVar "runtimeSrc")) (EVar "coreSrc"))) (DoLet false false (PVar "resolved") (EApp (EApp (EApp (EVar "resolveFile") (EVar "walk")) (EApp (EVar "fileDriveName") (EVar "docId"))) (EApp (EApp (EApp (EVar "desugarStamped") (EVar "docId")) (ELit (LString ""))) (EVar "userRaw")))) (DoExpr (EApp (EVar "reportEnv") (EApp (EApp (EApp (EVar "checkOneReportK") (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit))) (EVar "False")) (EVar "resolved"))))))
(DTypeSig false "reportEnv" (TyFun (TyCon "TcReport") (TyCon "HoverEnv")))
(DFunDef false "reportEnv" ((PVar "report")) (EBlock (DoLet false false (PTuple (PVar "preludeSchemes") (PVar "ownSchemes") PWild PWild) (EApp (EVar "entrySplit") (EVar "report"))) (DoExpr (EApp (EApp (EApp (EVar "hoverEnvOf") (EVar "ownSchemes")) (EVar "preludeSchemes")) (EFieldAccess (EVar "report") "trPartial")))))
(DTypeSig false "docEnvFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "HoverEnv"))))))))))
(DFunDef false "docEnvFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "decls") (PVar "docs")) (EMatch (EApp (EApp (EVar "docsKept") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PCon "KeptOne" (PVar "keptSrc") (PVar "env"))) ((GBool (EBinOp "==" (EVar "keptSrc") (EVar "src")))) (EVar "env")) (arm PWild () (EApp (EApp (EApp (EApp (EVar "docEnv") (EVar "runtimeSrc")) (EVar "coreSrc")) (EApp (EApp (EVar "documentId") (EVar "stdlibDir")) (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")))) (EVar "decls")))))
(DTypeSig false "documentId" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "documentId" ((PVar "stdlibDir") (PCon "OnDisk" (PVar "file") PWild)) (EIf (EApp (EApp (EVar "isPreludeFile") (EVar "stdlibDir")) (EVar "file")) (EVar "preludeModuleId") (ELit (LString ""))))
(DFunDef false "documentId" (PWild (PCon "NoFile" PWild)) (ELit (LString "")))
(DData Private "HoverEnv" () ((variant "HoverEnv" (ConNamed (field "heSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "hePrelude" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "heLocals" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme") (TyApp (TyCon "Option") (TyCon "Loc"))))) (field "heSeed" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "heImported" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "heTypeScope" (TyCon "TypeScope")) (field "heNames" (TyFun (TyCon "Unit") (TyCon "ScopeNames")))))) ())
(DTypeSig false "hoverEnvOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyFun (TyCon "PartialAnalysis") (TyCon "HoverEnv")))))
(DFunDef false "hoverEnvOf" ((PVar "schemes") (PVar "prelude") (PVar "pa")) (ERecordCreate "HoverEnv" ((fa "heSchemes" (EVar "schemes")) (fa "hePrelude" (EVar "prelude")) (fa "heLocals" (EFieldAccess (EVar "pa") "paLocals")) (fa "heSeed" (EFieldAccess (EVar "pa") "paSeed")) (fa "heImported" (EFieldAccess (EVar "pa") "paImported")) (fa "heTypeScope" (EFieldAccess (EVar "pa") "paTypeScope")) (fa "heNames" (EFieldAccess (EVar "pa") "paNames")))))
(DTypeSig false "lookupSchemeL" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "lookupSchemeL" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupSchemeL" ((PVar "name") (PCons (PTuple (PVar "n") (PVar "s")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "name") (EVar "n")) (EApp (EVar "Some") (EVar "s")) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupSchemeL") (EVar "name")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "hoverFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "Json") (TyCon "Docs")))))))))))
(DFunDef false "hoverFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "sourceCursor") (EVar "src")) (EVar "params"))) (ELam ((PVar "cursor")) (EApp (EApp (EVar "writtenNameAt") (EApp (EVar "placedIdentifiers") (EVar "src"))) (EVar "cursor"))))) (DoExpr (EMatch (EVar "asked") (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "name")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "env")) () (EBlock (DoLet false false (PVar "prepared") (EApp (EApp (EVar "docsPrepare") (EVar "uri")) (EVar "docs"))) (DoLet false false (PVar "shown") (EMatch (EApp (EApp (EApp (EVar "hoverSchemeAt") (EApp (EVar "scopesOf") (EApp (EApp (EApp (EVar "docsParsed") (EVar "uri")) (EVar "src")) (EVar "prepared")))) (EVar "env")) (EVar "name")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "hit")) () (EApp (EApp (EVar "jHover") (EFieldAccess (EVar "name") "wnText")) (EApp (EVar "displayText") (EApp (EApp (EVar "ppHoverScheme") (EFieldAccess (EVar "env") "heTypeScope")) (EVar "hit"))))))) (DoExpr (ETuple (EVar "shown") (EVar "prepared")))))))))))
(DTypeSig true "typeAtPoint" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))))))
(DFunDef false "typeAtPoint" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "filePath") (PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPoints") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "filePath")) (EVar "src")) (EVar "line")) (EListLit (EVar "col"))) (arm (PList (PVar "answer")) () (EVar "answer")) (arm PWild () (EVar "None"))))
(DTypeSig true "typeAtPoints" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))))))))))
(DFunDef false "typeAtPoints" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "filePath") (PVar "src") (PVar "line") (PVar "cols")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPointsWithIndex") (EApp (EVar "indexSource") (EVar "src"))) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "filePath")) (EVar "src")) (EVar "line")) (EVar "cols")))
(DTypeSig true "typeAtPointsWithIndex" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))))))))))
(DFunDef false "typeAtPointsWithIndex" ((PVar "index") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "filePath") (PVar "src") (PVar "line") (PVar "cols")) (EBlock (DoLet false false (PVar "tokens") (EApp (EVar "placedIdentifiers") (EVar "src"))) (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (ELam ((PVar "col")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "position")) (EApp (EApp (EVar "jPosition") (EVar "line")) (EVar "col"))))) (EApp (EVar "sourceCursorIndexed") (EVar "index"))) (EApp (EVar "flatMap") (EApp (EVar "writtenNameAt") (EVar "tokens")))))) (EVar "cols"))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EVar "isNone")) (EVar "names")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "None"))) (EVar "cols")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "mcpDocumentKey") (EVar "filePath"))) (DoLet false false (PVar "docs") (EApp (EApp (EApp (EVar "docsPut") (EVar "key")) (EVar "src")) (EVar "emptyDocs"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "key")) (EVar "src")) (EVar "docs")) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam (PWild) (EVar "None"))) (EVar "cols"))) (arm (PCon "Some" (PVar "env")) () (EBlock (DoLet false false (PVar "scopes") (EApp (EVar "scopesOf") (EApp (EVar "parseWithPositionsOpt") (EVar "src")))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "flatMap") (ELam ((PVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "hit")) (EApp (EVar "displayText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "name") "wnText"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppHoverScheme") (EFieldAccess (EVar "env") "heTypeScope")) (EVar "hit")))) (ELit (LString "")))))) (EApp (EApp (EApp (EVar "hoverSchemeAt") (EVar "scopes")) (EVar "env")) (EVar "name")))))) (EVar "names"))))))))))))
(DTypeSig false "hoverEnvFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "HoverEnv"))))))))))
(DFunDef false "hoverEnvFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "docs")) (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectEntryEnv") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs"))) (arm (PCon "Ok" (PVar "decls")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "docEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "decls")) (EVar "docs"))))))
(DTypeSig false "projectEntryEnv" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "HoverEnv"))))))))))
(DFunDef false "projectEntryEnv" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "docs")) (EBlock (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EVar "editorProjectLoad") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri"))) (EApp (EApp (EVar "openNamesOf") (EVar "uri")) (EVar "docs"))) (EVar "docs"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "pa")) (EApp (EApp (EApp (EVar "hoverEnvOf") (EApp (EVar "publishedEntrySchemes") (EFieldAccess (EVar "pa") "paSchemes"))) (EListLit)) (EVar "pa")))) (EApp (EApp (EApp (EVar "projectEntryAnalysisOr") (EApp (EVar "stdlibExportsReader") (EApp (EApp (EVar "placedRoots") (EVar "stdlibDir")) (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri"))))) (EApp (EApp (EApp (EVar "keptGraph") (EVar "uri")) (EVar "src")) (EVar "docs"))) (EVar "load"))))))
(DTypeSig false "editorProjectLoad" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Placement") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "ProjectLoad")))))))
(DFunDef false "editorProjectLoad" ((PVar "prelude") (PVar "placement") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "entryFile") (PVar "readIn")) (EApp (EApp (EVar "lspEntryReadIn") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement"))) (DoLet false false (PVar "read") (EApp (EApp (EVar "readIn") (EVar "opens")) (EVar "docs"))) (DoLet false false (PCon "Docs" PWild PWild PWild PWild PWild PWild (PVar "cache")) (EVar "docs")) (DoLet false false (PVar "notice") (ELam ((PVar "msg")) (EApp (EVar "writeMessage") (EApp (EApp (EVar "notificationMsg") (ELit (LString "window/logMessage"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EVar "msg"))))))))) (DoLet false false (PVar "roots") (EMatch (EVar "placement") (arm (PCon "OnDisk" PWild (PVar "derived")) () (EListLit (EApp (EVar "projectDirOf") (EVar "derived")) (EFieldAccess (EVar "prelude") "pnStdlibDir"))) (arm (PCon "NoFile" PWild) () (EListLit (EFieldAccess (EVar "prelude") "pnStdlibDir"))))) (DoLet false false (PVar "ownership") (EApp (EApp (EVar "rootsOwnership") (EVar "entryFile")) (EVar "roots"))) (DoLet false false (PVar "prepare") (ELam ((PVar "receipts") (PVar "mods")) (EBlock (DoLet false false (PTuple (PVar "flat") (PVar "owned")) (EApp (EVar "ownership") (EVar "mods"))) (DoLet false false (PVar "files") (EApp (EApp (EApp (EApp (EApp (EVar "seedSessionFacts") (EVar "receipts")) (EVar "notice")) (EVar "prelude")) (EVar "owned")) (EVar "mods"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flat")) (EVar "owned")) (EVar "files")))))) (DoExpr (ERecordCreate "ProjectLoad" ((fa "plCache" (EVar "projectCache")) (fa "plParseCache" (EVar "projectParseCache")) (fa "plParse" (EApp (EApp (EApp (EVar "stdlibModuleParser") (EVar "True")) (EVar "notice")) (EVar "prelude"))) (fa "plFacts" (EApp (EApp (EVar "map") (EVar "prepare")) (EFieldAccess (EVar "cache") "ecFiles"))) (fa "plOwnership" (EVar "ownership")) (fa "plRead" (EVar "read")) (fa "plEntry" (EVar "entryFile")) (fa "plRoots" (EVar "roots")) (fa "plRuntimeSrc" (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (fa "plCoreSrc" (EFieldAccess (EVar "prelude") "pnCoreSrc")))))))
(DTypeSig false "keptGraph" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyCon "GraphId") (TyApp (TyCon "Option") (TyCon "PartialAnalysis")))))))
(DFunDef false "keptGraph" ((PVar "uri") (PVar "src") (PVar "docs") (PVar "current")) (EMatch (EApp (EApp (EVar "docsKept") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PCon "KeptGraph" (PVar "keptSrc") (PVar "keptId") (PVar "pa"))) () (EIf (EBinOp "&&" (EBinOp "==" (EVar "keptSrc") (EVar "src")) (EApp (EApp (EVar "graphIdSame") (EVar "keptId")) (EVar "current"))) (EApp (EVar "Some") (EVar "pa")) (EVar "None"))) (arm PWild () (EVar "None"))))
(DData Private "HoverHit" () ((variant "EnvHit" (ConPos (TyCon "PubScheme"))) (variant "LocalHit" (ConPos (TyCon "PubScheme"))) (variant "SeedHit" (ConPos (TyCon "PubScheme")))) ())
(DTypeSig false "localSchemes" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))))
(DFunDef false "localSchemes" () (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "s") PWild)) (ETuple (EVar "n") (EVar "s")))))
(DData Private "WrittenName" () ((variant "WrittenName" (ConNamed (field "wnText" (TyCon "String")) (field "wnLoc" (TyCon "Loc")) (field "wnQualified" (TyApp (TyCon "Option") (TyCon "String"))) (field "wnHead" (TyCon "Bool")) (field "wnSort" (TyCon "NameSort"))))) ())
(DData Private "NameSort" () ((variant "SortValue" (ConPos)) (variant "SortConstructor" (ConPos)) (variant "SortType" (ConPos)) (variant "SortField" (ConPos)) (variant "SortQualifier" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NameSort")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SortValue") (PCon "SortValue")) () (EVar "True")) (arm (PTuple (PCon "SortConstructor") (PCon "SortConstructor")) () (EVar "True")) (arm (PTuple (PCon "SortType") (PCon "SortType")) () (EVar "True")) (arm (PTuple (PCon "SortField") (PCon "SortField")) () (EVar "True")) (arm (PTuple (PCon "SortQualifier") (PCon "SortQualifier")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "nameSort" (TyFun (TyCon "Tok") (TyFun (TyCon "NamePlace") (TyCon "NameSort"))))
(DFunDef false "nameSort" ((PVar "tok") (PVar "place")) (EBlock (DoLet false false (PVar "upper") (EApp (EVar "isUpperName") (EFieldAccess (EVar "tok") "tkText"))) (DoExpr (EMatch (EVar "place") (arm PWild ((GBool (EFieldAccess (EVar "tok") "tkQualifier"))) (EVar "SortQualifier")) (arm (POr (PCon "PlaceType") (PCon "PlaceTypeHead")) () (EVar "SortType")) (arm (PCon "PlaceField") () (EVar "SortField")) (arm (PCon "PlaceImport") ((GBool (EVar "upper"))) (EVar "SortType")) (arm PWild ((GBool (EVar "upper"))) (EVar "SortConstructor")) (arm PWild () (EVar "SortValue"))))))
(DTypeSig false "writtenNameAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Tok") (TyCon "NamePlace"))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "WrittenName")))))
(DFunDef false "writtenNameAt" ((PVar "tokens")) (EApp (EVar "nameCovering") (EApp (EVar "writtenNames") (EVar "tokens"))))
(DTypeSig false "nameCovering" (TyFun (TyApp (TyCon "List") (TyCon "WrittenName")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "WrittenName")))))
(DFunDef false "nameCovering" ((PVar "names") (PTuple (PVar "line") (PVar "col"))) (EApp (EApp (EVar "findMap") (ELam ((PVar "name")) (EMatch (EFieldAccess (EVar "name") "wnLoc") (arm (PCon "Loc" PWild (PVar "l") (PVar "c") PWild (PVar "ec")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "l") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EBinOp "<=" (EVar "c") (EVar "col"))) (EBinOp "<" (EVar "col") (EVar "ec"))))) (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))) (EVar "names")))
(DTypeSig false "writtenNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Tok") (TyCon "NamePlace"))) (TyApp (TyCon "List") (TyCon "WrittenName"))))
(DFunDef false "writtenNames" ((PVar "tokens")) (ELetGroup ((lgb "go" (clause (PWild PWild (PVar "names") (PList)) (EApp (EVar "reverse") (EVar "names"))) (clause ((PVar "before") (PVar "above") (PVar "names") (PCons (PTuple (PVar "tok") (PVar "place")) (PVar "rest"))) (EBlock (DoLet false false (PVar "line") (EApp (EVar "locLine") (EFieldAccess (EVar "tok") "tkLoc"))) (DoLet false false (PVar "qualifier") (EIf (EBinOp "&&" (EFieldAccess (EVar "tok") "tkAfterDot") (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkPath"))) (EVar "before") (EVar "None"))) (DoLet false false (PVar "name") (ERecordCreate "WrittenName" ((fa "wnText" (EFieldAccess (EVar "tok") "tkText")) (fa "wnLoc" (EFieldAccess (EVar "tok") "tkLoc")) (fa "wnQualified" (EApp (EApp (EVar "map") (ELam ((PVar "q")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "tok") "tkText"))) (ELit (LString ""))))) (EVar "qualifier"))) (fa "wnHead" (EBinOp "&&" (EBinOp "<" (EVar "above") (EVar "line")) (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkInBrace")))) (fa "wnSort" (EIf (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "tok") "tkAfterDot") (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkPath"))) (EApp (EVar "isNone") (EVar "qualifier"))) (EVar "SortField") (EApp (EApp (EVar "nameSort") (EVar "tok")) (EVar "place"))))))) (DoLet false false (PVar "next") (EIf (EFieldAccess (EVar "tok") "tkQualifier") (EApp (EVar "Some") (EFieldAccess (EVar "tok") "tkText")) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "next")) (EVar "line")) (EBinOp "::" (EVar "name") (EVar "names"))) (EVar "rest"))))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "None")) (ELit (LInt 0))) (EListLit)) (EVar "tokens"))))
(DTypeSig false "isUpperName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isUpperName" ((PVar "name")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "charIsUpper")) (EBinOp "|>" (EApp (EVar "stringToChars") (EVar "name")) (EApp (EVar "arrayGet") (ELit (LInt 0))))))
(DTypeSig false "scopesOf" (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyApp (TyCon "Option") (TyCon "FileScopes"))))
(DFunDef false "scopesOf" () (EApp (EVar "map") (ELam ((PTuple (PVar "decls") PWild)) (EApp (EVar "buildScopes") (EVar "decls")))))
(DTypeSig false "hoverSchemeAt" (TyFun (TyApp (TyCon "Option") (TyCon "FileScopes")) (TyFun (TyCon "HoverEnv") (TyFun (TyCon "WrittenName") (TyApp (TyCon "Option") (TyCon "HoverHit"))))))
(DFunDef false "hoverSchemeAt" ((PVar "scopes") (PVar "env") (PVar "name")) (EMatch (EFieldAccess (EVar "name") "wnQualified") (arm PWild ((GBool (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortField")))) (EVar "None")) (arm PWild ((GBool (EApp (EVar "isUpperName") (EFieldAccess (EVar "name") "wnText")))) (EIf (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortConstructor")) (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EApp (EFieldAccess (EVar "env") "heNames") (ELit LUnit)) "snCtors") (EApp (EVar "lookupSchemeL") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "name") "wnText")) (EFieldAccess (EVar "name") "wnQualified")))) (EApp (EVar "map") (EVar "EnvHit"))) (EVar "None"))) (arm (PCon "Some" (PVar "qualified")) () (EApp (EApp (EVar "globalScheme") (EVar "qualified")) (EVar "env"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "flatMap") (EApp (EVar "localBinderAt") (EVar "name"))) (EVar "scopes")) (arm (PCon "Some" (PVar "binder")) () (EApp (EApp (EVar "map") (EVar "LocalHit")) (EApp (EApp (EVar "binderScheme") (EVar "binder")) (EFieldAccess (EVar "env") "heLocals")))) (arm (PCon "None") () (EApp (EApp (EVar "globalScheme") (EFieldAccess (EVar "name") "wnText")) (EVar "env")))))))
(DTypeSig false "globalScheme" (TyFun (TyCon "String") (TyFun (TyCon "HoverEnv") (TyApp (TyCon "Option") (TyCon "HoverHit")))))
(DFunDef false "globalScheme" ((PVar "name") (PVar "env")) (EMatch (EApp (EApp (EVar "lookupSchemeL") (EVar "name")) (EBinOp "++" (EFieldAccess (EVar "env") "heSchemes") (EFieldAccess (EVar "env") "hePrelude"))) (arm (PCon "Some" (PVar "p")) () (EApp (EVar "Some") (EApp (EVar "EnvHit") (EVar "p")))) (arm (PCon "None") () (EApp (EApp (EVar "map") (EVar "SeedHit")) (EApp (EApp (EVar "lookupSchemeL") (EVar "name")) (EFieldAccess (EVar "env") "heSeed"))))))
(DTypeSig false "localBinderAt" (TyFun (TyCon "WrittenName") (TyFun (TyCon "FileScopes") (TyApp (TyCon "Option") (TyCon "Binder")))))
(DFunDef false "localBinderAt" ((PVar "name") (PVar "scopes")) (EMatch (EApp (EApp (EVar "binderOf") (EVar "scopes")) (EFieldAccess (EVar "name") "wnLoc")) (arm (PCon "Some" (PVar "binder")) () (EIf (EBinOp "&&" (EApp (EVar "isLocalBinder") (EVar "binder")) (EBinOp "==" (EFieldAccess (EVar "binder") "binderName") (EFieldAccess (EVar "name") "wnText"))) (EApp (EVar "Some") (EVar "binder")) (EVar "None"))) (arm (PCon "None") () (EIf (EFieldAccess (EVar "name") "wnHead") (EApp (EApp (EVar "clauseBinder") (EVar "name")) (EVar "scopes")) (EVar "None")))))
(DTypeSig false "clauseBinder" (TyFun (TyCon "WrittenName") (TyFun (TyCon "FileScopes") (TyApp (TyCon "Option") (TyCon "Binder")))))
(DFunDef false "clauseBinder" ((PVar "name") (PVar "scopes")) (EBlock (DoLet false false (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) (EFieldAccess (EVar "name") "wnLoc")) (DoLet false true (PVar "above") (ELam ((PVar "b")) (EMatch (EFieldAccess (EVar "b") "binderSpan") (arm (PCon "Loc" PWild (PVar "l") (PVar "c") PWild PWild) () (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BWhere")) (EBinOp "==" (EVar "c") (EVar "col"))) (EBinOp "<" (EVar "l") (EVar "line"))))))) (DoExpr (EApp (EApp (EVar "maximumBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "locLine") (EFieldAccess (EVar "a") "binderSpan"))) (EApp (EVar "locLine") (EFieldAccess (EVar "b") "binderSpan"))))) (EApp (EApp (EVar "filter") (EVar "above")) (EApp (EApp (EVar "bindersNamed") (EVar "scopes")) (EFieldAccess (EVar "name") "wnText")))))))
(DTypeSig false "binderScheme" (TyFun (TyCon "Binder") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "Option") (TyCon "PubScheme")))))
(DFunDef false "binderScheme" ((PVar "binder") (PVar "locals")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "name") (PVar "scheme") (PVar "loc"))) (EMatch (EVar "loc") (arm (PCon "Some" (PVar "at")) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "name") (EFieldAccess (EVar "binder") "binderName")) (EApp (EApp (EVar "sameStart") (EVar "at")) (EFieldAccess (EVar "binder") "binderSpan"))))) (EApp (EVar "Some") (EVar "scheme"))) (arm PWild () (EVar "None"))))) (EVar "locals")))
(DTypeSig false "sameStart" (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Bool"))))
(DFunDef false "sameStart" ((PCon "Loc" PWild (PVar "l1") (PVar "c1") PWild PWild) (PCon "Loc" PWild (PVar "l2") (PVar "c2") PWild PWild)) (EBinOp "&&" (EBinOp "==" (EVar "l1") (EVar "l2")) (EBinOp "==" (EVar "c1") (EVar "c2"))))
(DTypeSig false "ppHoverScheme" (TyFun (TyCon "TypeScope") (TyFun (TyCon "HoverHit") (TyCon "String"))))
(DFunDef false "ppHoverScheme" ((PVar "scope") (PCon "EnvHit" (PVar "p"))) (EApp (EVar "ppPubScheme") (EApp (EApp (EVar "pubSchemeIn") (EVar "scope")) (EVar "p"))))
(DFunDef false "ppHoverScheme" ((PVar "scope") (PCon "LocalHit" (PVar "p"))) (EApp (EVar "ppPubScheme") (EApp (EApp (EVar "pubSchemeIn") (EVar "scope")) (EVar "p"))))
(DFunDef false "ppHoverScheme" ((PVar "scope") (PCon "SeedHit" (PVar "p"))) (EApp (EVar "ppPubScheme") (EApp (EApp (EVar "pubSchemeIn") (EVar "scope")) (EVar "p"))))
(DTypeSig false "jHover" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Json"))))
(DFunDef false "jHover" ((PVar "name") (PVar "ty")) (EBlock (DoLet false false (PVar "value") (EApp (EVar "stringConcat") (EListLit (ELit (LString "```medaka\n")) (EVar "name") (ELit (LString " : ")) (EVar "ty") (ELit (LString "\n```"))))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "contents")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (ELit (LString "markdown")))) (ETuple (ELit (LString "value")) (EApp (EVar "JString") (EVar "value")))))))))))
(DTypeSig false "handleHover" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))))
(DFunDef false "handleHover" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "updated")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "src")) () (EBlock (DoExpr (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "params")) (EVar "docs"))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (DoExpr (EVar "updated"))))
(DTypeSig false "prefixBefore" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "prefixBefore" ((PVar "index") (PVar "src") (PVar "line") (PVar "col")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "src"))) (DoLet false false (PVar "len") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LInt 0))) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PVar "lineStart")) () (EBlock (DoLet false false (PVar "stop") (EBinOp "-" (EBinOp "+" (EVar "lineStart") (EVar "col")) (ELit (LInt 1)))) (DoExpr (EIf (EBinOp "<" (EVar "stop") (EVar "lineStart")) (ELit (LString "")) (EIf (EBinOp ">=" (EVar "stop") (EVar "len")) (ELit (LString "")) (EIf (EApp (EVar "not") (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "stop")) (EVar "arr")))) (ELit (LString "")) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EApp (EVar "prefixStart") (EVar "arr")) (EVar "lineStart")) (EVar "stop"))) (DoExpr (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EBinOp "+" (EVar "stop") (ELit (LInt 1)))) (EVar "src"))))))))))))))
(DTypeSig false "prefixStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "prefixStart" ((PVar "arr") (PVar "lineStart") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "<=" (EVar "i") (EVar "lineStart")) (EVar "lineStart") (EIf (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "arr"))) (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DData Private "Offer" () ((variant "Offer" (ConPos (TyCon "String") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "PubScheme"))))) ())
(DTypeSig false "kindFunction" (TyCon "Int"))
(DFunDef false "kindFunction" () (ELit (LInt 3)))
(DTypeSig false "kindConstructor" (TyCon "Int"))
(DFunDef false "kindConstructor" () (ELit (LInt 4)))
(DTypeSig false "kindType" (TyCon "Int"))
(DFunDef false "kindType" () (ELit (LInt 7)))
(DTypeSig false "kindInterface" (TyCon "Int"))
(DFunDef false "kindInterface" () (ELit (LInt 8)))
(DTypeSig false "kindLabel" (TyCon "Int"))
(DFunDef false "kindLabel" () (ELit (LInt 23)))
(DTypeSig false "filterCompletions" (TyFun (TyCon "TypeScope") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Offer")) (TyApp (TyCon "List") (TyCon "Json"))))))
(DFunDef false "filterCompletions" ((PVar "scope") (PVar "prefix")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PCon "Offer" (PVar "n") (PVar "kind") (PVar "scheme")) (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")))) (EBinOp "::" (EApp (EApp (EApp (EVar "jCompletionItem") (EVar "n")) (EVar "kind")) (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "ppPubScheme") (EApp (EVar "pubSchemeIn") (EVar "scope")))) (EVar "scheme"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen"))) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "omEmpty"))))
(DTypeSig false "jCompletionItem" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Json")))))
(DFunDef false "jCompletionItem" ((PVar "label") (PVar "kind") (PVar "detail")) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "label")) (EApp (EVar "JString") (EVar "label"))) (ETuple (ELit (LString "kind")) (EApp (EVar "JInt") (EVar "kind")))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "d")) (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "d")))))) (EVar "detail")))))
(DTypeSig false "offersAt" (TyFun (TyCon "NamePlace") (TyFun (TyCon "ScopeNames") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "List") (TyCon "Offer"))))))
(DFunDef false "offersAt" ((PVar "place") (PVar "names") (PVar "values")) (ELetGroup ((lgb "valueOffers" (clause () (EApp (EApp (EVar "schemeOffers") (EVar "kindFunction")) (EVar "values"))))) (EMatch (EVar "place") (arm (PCon "PlaceValue") () (EBinOp "++" (EVar "valueOffers") (EApp (EApp (EVar "schemeOffers") (EVar "kindConstructor")) (EFieldAccess (EVar "names") "snCtors")))) (arm (PCon "PlaceImport") () (EVar "valueOffers")) (arm (PCon "PlaceType") () (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "plainOffers") (EVar "kindType")) (EFieldAccess (EVar "names") "snTypes")) (EApp (EApp (EVar "plainOffers") (EVar "kindInterface")) (EFieldAccess (EVar "names") "snIfaces"))) (EApp (EApp (EVar "plainOffers") (EVar "kindLabel")) (EFieldAccess (EVar "names") "snLabels")))) (arm (POr (PCon "PlaceTypeHead") (PCon "PlaceConstructor") (PCon "PlaceField")) () (EListLit)))))
(DTypeSig false "schemeOffers" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "schemeOffers" ((PVar "kind")) (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "scheme"))) (EApp (EApp (EApp (EVar "Offer") (EVar "n")) (EVar "kind")) (EApp (EVar "Some") (EVar "scheme"))))))
(DTypeSig false "plainOffers" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "plainOffers" ((PVar "kind")) (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "Offer") (EVar "n")) (EVar "kind")) (EVar "None")))))
(DTypeSig false "completionFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Json"))))))))))
(DFunDef false "completionFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EVar "sourceCursorIndexed") (EVar "index")) (EVar "params")) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EBlock (DoLet false false (PVar "prefix") (EApp (EApp (EApp (EApp (EVar "prefixBefore") (EVar "index")) (EVar "src")) (EVar "line")) (EVar "col"))) (DoLet false false (PVar "qualifier") (EApp (EApp (EApp (EApp (EVar "qualifierAt") (EVar "index")) (EVar "src")) (EVar "line")) (EVar "col"))) (DoLet false false (PVar "envOf") (EApp (EApp (EApp (EApp (EVar "completionEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri"))) (DoLet false false (PVar "named") (EIf (EBinOp "==" (EVar "prefix") (ELit (LString ""))) (EApp (EApp (EApp (EApp (EVar "withNameAt") (EVar "index")) (EVar "src")) (EVar "line")) (EVar "col")) (EVar "src"))) (DoLet false false (PVar "found") (EMatch (EVar "qualifier") (arm (PCon "Some" PWild) ((GBool (EBinOp "==" (EVar "prefix") (ELit (LString ""))))) (EBlock (DoLet false false (PVar "held") (EUnOp "!" (EVar "projectCache"))) (DoLet false false (PVar "env") (EApp (EApp (EVar "envOf") (EVar "named")) (EApp (EApp (EApp (EVar "docsPut") (EVar "uri")) (EVar "named")) (EVar "docs")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EVar "held"))) (DoExpr (EVar "env")))) (arm PWild () (EApp (EApp (EVar "envOf") (EVar "src")) (EVar "docs"))))) (DoExpr (EMatch (EVar "found") (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PTuple (PVar "env") (PVar "values"))) () (EBlock (DoLet false false (PVar "place") (EApp (EApp (EApp (EVar "namePlaceAt") (EVar "named")) (EVar "line")) (EBinOp "-" (EVar "col") (EApp (EVar "stringLength") (EVar "prefix"))))) (DoLet false false (PVar "offered") (EApp (EApp (EApp (EVar "offersAt") (EVar "place")) (EApp (EFieldAccess (EVar "env") "heNames") (ELit LUnit))) (EVar "values"))) (DoExpr (EApp (EVar "jArray") (EApp (EApp (EApp (EVar "filterCompletions") (EFieldAccess (EVar "env") "heTypeScope")) (EVar "prefix")) (EApp (EApp (EApp (EVar "option") (EVar "offered")) (ELam ((PVar "q")) (EApp (EApp (EVar "qualifiedOffers") (EVar "q")) (EVar "offered")))) (EVar "qualifier"))))))))))) (arm PWild () (EVar "JNull"))))))
(DTypeSig false "namePlaceAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "NamePlace")))))
(DFunDef false "namePlaceAt" ((PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EApp (EVar "indexSource") (EVar "src"))) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EVar "col")) (arm (PCon "None") () (EVar "PlaceValue")) (arm (PCon "Some" (PVar "at")) () (EBlock (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EApp (EApp (EApp (EVar "placeAt") (EVar "at")) (EVar "tokens")) (EVar "offsets")))))))
(DTypeSig false "qualifierAt" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "qualifierAt" ((PVar "index") (PVar "src") (PVar "line") (PVar "col")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EVar "col"))) (ELam ((PVar "stop")) (ELet false (PVar "arr") (EApp (EVar "stringToChars") (EVar "src")) (ELet false (PVar "dot") (EBinOp "-" (EApp (EApp (EVar "identStart") (EVar "arr")) (EVar "stop")) (ELit (LInt 1))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "dot") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "dot")) (EVar "arr")) (ELit (LChar ".")))) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EVar "identStart") (EVar "arr")) (EVar "dot"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EVar "start") (EVar "dot")) (EApp (EVar "charIsUpper") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "start")) (EVar "arr")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EVar "dot")) (EVar "src"))) (EVar "None")))) (EVar "None")))))))
(DTypeSig false "withNameAt" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "withNameAt" ((PVar "index") (PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EVar "col")) (arm (PCon "None") () (EVar "src")) (arm (PCon "Some" (PVar "at")) () (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "at")) (EVar "src")) (ELit (LString "X")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "at")) (EApp (EVar "stringLength") (EVar "src"))) (EVar "src")))))))
(DTypeSig false "qualifiedOffers" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Offer")) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "qualifiedOffers" ((PVar "q")) (EApp (EVar "filterMap") (ELam ((PCon "Offer" (PVar "name") (PVar "kind") (PVar "scheme"))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "Offer") (EVar "n")) (EVar "kind")) (EVar "scheme")))) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString ".")))) (EVar "name"))))))
(DTypeSig false "completionEnvFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "HoverEnv") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))))))))))))
(DFunDef false "completionEnvFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "docs")) (ELetGroup ((lgb "private" (clause () (EApp (EVar "corePrivateNames") (EApp (EVar "desugaredPrelude") (EVar "coreSrc"))))) (lgb "offered" (clause ((PVar "imported")) (EApp (EVar "filter") (ELam ((PTuple (PVar "name") PWild)) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "imported")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "private"))))))))) (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EApp (EApp (EVar "map") (ELam ((PVar "env")) (ETuple (EVar "env") (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "env") "heSchemes") (EApp (EVar "localSchemes") (EFieldAccess (EVar "env") "heLocals"))) (EApp (EApp (EVar "offered") (EFieldAccess (EVar "env") "heImported")) (EFieldAccess (EVar "env") "heSeed")))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectEntryEnv") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "docEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "decls")) (EVar "docs"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "env") (EBinOp "++" (EFieldAccess (EVar "env") "heSchemes") (EApp (EApp (EVar "offered") (EVar "omEmpty")) (EFieldAccess (EVar "env") "hePrelude")))))))))))
(DTypeSig false "handleCompletion" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "handleCompletion" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "src")) () (EBlock (DoExpr (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "completionFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "params")) (EVar "docs"))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
(DTypeSig false "declBindingName" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "declBindingName" ((PVar "d")) (EMatch (EApp (EVar "innerDecl") (EVar "d")) (arm (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) () (EApp (EVar "Some") (EVar "n"))) (arm (PCon "DLetGroup" PWild (PVar "binds")) () (EMatch (EVar "binds") (arm (PCons (PCon "LetBind" (PVar "n") PWild PWild PWild) PWild) () (EApp (EVar "Some") (EVar "n"))) (arm (PList) () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "signedName" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "signedName" ((PVar "d")) (EMatch (EApp (EVar "innerDecl") (EVar "d")) (arm (PCon "DTypeSig" PWild (PVar "n") PWild PWild) () (EApp (EVar "Some") (EVar "n"))) (arm PWild () (EVar "None"))))
(DTypeSig false "columnAfterName" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "columnAfterName" ((PVar "index") (PVar "arr") (PVar "line")) (EBlock (DoLet false false (PVar "len") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LInt 0)))) (ELam ((PVar "lineStart")) (ELet false (PVar "endCol") (EApp (EApp (EApp (EApp (EVar "identRunLen") (EVar "arr")) (EVar "len")) (EVar "lineStart")) (ELit (LInt 0))) (EIf (EBinOp "==" (EVar "endCol") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (EVar "endCol")))))))))
(DTypeSig false "identRunLen" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "identRunLen" ((PVar "arr") (PVar "len") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "len")) (EVar "acc") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\n"))) (EVar "acc") (EIf (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "acc") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "acc") (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "inlayHints" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json"))))))))))
(DFunDef false "inlayHints" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "docs")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "env")) () (EMatch (EApp (EApp (EApp (EVar "docsParsed") (EVar "uri")) (EVar "src")) (EVar "docs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlayZip") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EVar "stringToChars") (EVar "src"))) (EVar "decls")) (EApp (EVar "positionsDecls") (EVar "positions"))) (EFieldAccess (EVar "env") "heTypeScope")) (EApp (EVar "schemesByName") (EFieldAccess (EVar "env") "heSchemes"))))))))
(DTypeSig false "schemesByName" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "OrdMap") (TyCon "PubScheme"))))
(DFunDef false "schemesByName" () (EApp (EApp (EVar "fold") (ELam ((PVar "held") (PTuple (PVar "name") (PVar "scheme"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "held")) (EVar "held") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "scheme")) (EVar "held"))))) (EVar "omEmpty")))
(DTypeSig false "inlayNamePos" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "DeclPos") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "inlayNamePos" ((PVar "index") (PVar "arr") (PVar "p")) (EMatch (EApp (EVar "declPosNameLoc") (EVar "p")) (arm (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "el")) (EVar "ec"))) (ELam ((PVar "off")) (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EVar "off"))))) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "col")) (ETuple (EBinOp "-" (EApp (EVar "declPosLine") (EVar "p")) (ELit (LInt 1))) (EVar "col")))) (EApp (EApp (EApp (EVar "columnAfterName") (EVar "index")) (EVar "arr")) (EBinOp "-" (EApp (EVar "declPosLine") (EVar "p")) (ELit (LInt 1))))))))
(DTypeSig false "inlayZip" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "DeclPos")) (TyFun (TyCon "TypeScope") (TyFun (TyApp (TyCon "OrdMap") (TyCon "PubScheme")) (TyApp (TyCon "List") (TyCon "Json")))))))))
(DFunDef false "inlayZip" ((PVar "index") (PVar "arr") (PVar "decls") (PVar "poss") (PVar "scope") (PVar "env")) (ELetGroup ((lgb "signed" (clause () (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (EVar "signedName")) (EVar "decls"))) (EVar "omEmpty")))) (lgb "go" (clause ((PCons (PVar "d") (PVar "ds")) (PCons (PVar "p") (PVar "ps"))) (EMatch (EApp (EVar "declBindingName") (EVar "d")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps"))) (arm (PCon "Some" (PVar "name")) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "signed")) (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "env")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps"))) (arm (PCon "Some" (PVar "sch")) () (EMatch (EApp (EApp (EApp (EVar "inlayNamePos") (EVar "index")) (EVar "arr")) (EVar "p")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps"))) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EBinOp "::" (EApp (EApp (EApp (EVar "jInlayHint") (EVar "line")) (EVar "col")) (EBinOp "++" (EBinOp "++" (ELit (LString ": ")) (EApp (EVar "$core.display") (EApp (EVar "ppPubScheme") (EApp (EApp (EVar "pubSchemeIn") (EVar "scope")) (EVar "sch"))))) (ELit (LString "")))) (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps"))))))))))) (clause (PWild PWild) (EListLit)))) (EApp (EApp (EVar "go") (EVar "decls")) (EVar "poss"))))
(DTypeSig false "jInlayHint" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Json")))))
(DFunDef false "jInlayHint" ((PVar "line") (PVar "col") (PVar "label")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "position")) (EApp (EApp (EVar "jPosition") (EVar "line")) (EVar "col"))) (ETuple (ELit (LString "label")) (EApp (EVar "JString") (EVar "label"))) (ETuple (ELit (LString "paddingLeft")) (EApp (EVar "JBool") (EVar "True"))))))
(DTypeSig false "handleInlayHint" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "handleInlayHint" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "src")) () (EBlock (DoExpr (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")))) (DoExpr (EApp (EVar "jArray") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlayHints") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
(DTypeSig false "sourceCursor" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "sourceCursor" ((PVar "src") (PVar "params")) (EApp (EApp (EVar "sourceCursorIndexed") (EApp (EVar "indexSource") (EVar "src"))) (EVar "params")))
(DTypeSig false "sourceCursorIndexed" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "sourceCursorIndexed" ((PVar "index") (PVar "params")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "position"))) (EVar "params"))) (ELam ((PVar "pos")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lspPositionToOffset") (EVar "index")) (EVar "pos"))) (ELam ((PVar "off")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "line") (PVar "col"))) (ETuple (EBinOp "-" (EVar "line") (ELit (LInt 1))) (EVar "col")))) (EApp (EApp (EVar "offsetToSourcePosition") (EVar "index")) (EVar "off"))))))))
(DTypeSig false "requestUri" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "requestUri" ((PVar "params")) (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))))
(DTypeSig false "logFilePath" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "logFilePath" (PWild) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_LSP_LOG"))) (arm (PCon "Some" (PVar "v")) () (EIf (EBinOp "==" (EVar "v") (ELit (LString ""))) (ELit (LString "/tmp/medaka-lsp.log")) (EVar "v"))) (arm (PCon "None") () (ELit (LString "/tmp/medaka-lsp.log")))))
(DTypeSig false "logLine" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "logLine" ((PVar "s")) (EBlock (DoLet false false (PVar "ts") (EApp (EVar "wallTimeSec") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the log is diagnostic only; a failed append must not take the language server down"))) (EApp (EApp (EVar "appendFile") (EApp (EVar "logFilePath") (ELit LUnit))) (EApp (EVar "stringConcat") (EListLit (EApp (EVar "floatToString") (EVar "ts")) (ELit (LString " ")) (EVar "s") (ELit (LString "\n")))))))))
(DTypeSig false "writeMessage" (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "writeMessage" ((PVar "j")) (EBlock (DoLet false false (PVar "body") (EApp (EVar "render") (EVar "j"))) (DoLet false false (PVar "n") (EApp (EVar "utf8Len") (EVar "body"))) (DoLet false false (PVar "header") (EApp (EVar "stringConcat") (EListLit (ELit (LString "Content-Length: ")) (EApp (EVar "intToString") (EVar "n")) (ELit (LString "\r\n\r\n"))))) (DoExpr (EApp (EVar "putStr") (EVar "header"))) (DoExpr (EApp (EVar "putStr") (EVar "body"))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit)))))
(DTypeSig true "responseMsg" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Json"))))
(DFunDef false "responseMsg" ((PVar "idJson") (PVar "result")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jsonrpc")) (EApp (EVar "JString") (ELit (LString "2.0")))) (ETuple (ELit (LString "id")) (EVar "idJson")) (ETuple (ELit (LString "result")) (EVar "result")))))
(DTypeSig true "errorMsg" (TyFun (TyCon "Json") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Json")))))
(DFunDef false "errorMsg" ((PVar "idJson") (PVar "code") (PVar "message")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jsonrpc")) (EApp (EVar "JString") (ELit (LString "2.0")))) (ETuple (ELit (LString "id")) (EVar "idJson")) (ETuple (ELit (LString "error")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "code")) (EApp (EVar "JInt") (EVar "code"))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EVar "message")))))))))
(DTypeSig false "notificationMsg" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Json"))))
(DFunDef false "notificationMsg" ((PVar "meth") (PVar "params")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jsonrpc")) (EApp (EVar "JString") (ELit (LString "2.0")))) (ETuple (ELit (LString "method")) (EApp (EVar "JString") (EVar "meth"))) (ETuple (ELit (LString "params")) (EVar "params")))))
(DData Public "Headers" () ((variant "Headers" (ConPos (TyCon "Int")))) ())
(DTypeSig false "readHeaders" (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "readHeaders" ((PVar "lenAcc")) (EMatch (EApp (EVar "readLineOpt") (ELit LUnit)) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "raw")) () (EBlock (DoLet false false (PVar "line") (EApp (EVar "stripCR") (EVar "raw"))) (DoExpr (EIf (EBinOp "==" (EVar "line") (ELit (LString ""))) (EApp (EVar "Some") (EVar "lenAcc")) (EBlock (DoLet false false (PVar "lenAcc2") (EApp (EApp (EVar "optionOr") (EVar "lenAcc")) (EApp (EVar "parseContentLength") (EVar "line")))) (DoExpr (EApp (EVar "readHeaders") (EVar "lenAcc2"))))))))))
(DTypeSig false "contentLengthRe" (TyCon "Regex"))
(DFunDef false "contentLengthRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^Content-Length: *([0-9]+)"))))
(DTypeSig false "parseContentLength" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "parseContentLength" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "find") (EVar "contentLengthRe")) (EVar "line"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PList (PCon "Some" (PVar "g"))) () (EApp (EVar "Int.parse") (EFieldAccess (EVar "g") "text"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "semanticLegend" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "semanticLegend" () (EListLit (ELit (LString "keyword")) (ELit (LString "class")) (ELit (LString "macro")) (ELit (LString "function")) (ELit (LString "property")) (ELit (LString "string")) (ELit (LString "number")) (ELit (LString "selfParameter"))))
(DTypeSig false "semanticTokensOptions" (TyCon "Json"))
(DFunDef false "semanticTokensOptions" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "legend")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "tokenTypes")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "semanticLegend")))) (ETuple (ELit (LString "tokenModifiers")) (EApp (EVar "jArray") (EListLit)))))) (ETuple (ELit (LString "full")) (EApp (EVar "JBool") (EVar "True"))))))
(DData Private "SMode" () ((variant "MExpr" (ConPos)) (variant "MType" (ConPos)) (variant "MDataHead" (ConPos)) (variant "MDataVariant" (ConPos)) (variant "MDataPayload" (ConPos)) (variant "MIfaceOne" (ConPos)) (variant "MIfaceMany" (ConPos))) ())
(DData Private "SemCtx" () ((variant "SemCtx" (ConPos (TyCon "Int") (TyCon "Bool") (TyCon "SMode")))) ())
(DTypeSig false "isKeywordTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isKeywordTok" ((PCon "TLet")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TRec")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TWith")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TMut")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TIn")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TIf")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TThen")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TElse")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TMatch")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TData")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TInterface")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TDefault")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TImpl")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TImport")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TExport")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TPublic")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TWhere")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TOf")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TRequires")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TDo")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TAs")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TExtern")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TDeriving")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TType")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TNewtype")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TProp")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TTest")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TBench")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TEffect")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TFunction")) (EVar "True"))
(DFunDef false "isKeywordTok" (PWild) (EVar "False"))
(DTypeSig false "upperRole" (TyFun (TyCon "SMode") (TyCon "Int")))
(DFunDef false "upperRole" ((PCon "MExpr")) (ELit (LInt 2)))
(DFunDef false "upperRole" ((PCon "MDataVariant")) (ELit (LInt 2)))
(DFunDef false "upperRole" (PWild) (ELit (LInt 1)))
(DTypeSig false "roleOf" (TyFun (TyCon "Token") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "SMode") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "roleOf" ((PCon "TUpper" PWild) PWild PWild (PCon "MIfaceOne")) (EApp (EVar "Some") (ELit (LInt 7))))
(DFunDef false "roleOf" ((PCon "TUpper" PWild) PWild PWild (PCon "MIfaceMany")) (EApp (EVar "Some") (ELit (LInt 7))))
(DFunDef false "roleOf" ((PCon "TUpper" PWild) PWild PWild (PVar "mode")) (EApp (EVar "Some") (EApp (EVar "upperRole") (EVar "mode"))))
(DFunDef false "roleOf" ((PCon "TIdent" PWild) (PVar "depth") (PVar "lineStart") PWild) (EIf (EBinOp "&&" (EVar "lineStart") (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EApp (EVar "Some") (ELit (LInt 3))) (EVar "None")))
(DFunDef false "roleOf" ((PCon "TBacktickIdent" PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 3))))
(DFunDef false "roleOf" ((PCon "TString" PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 5))))
(DFunDef false "roleOf" ((PCon "TChar" PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 5))))
(DFunDef false "roleOf" ((PCon "TByte" PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 5))))
(DFunDef false "roleOf" ((PCon "TInterpOpen" PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 5))))
(DFunDef false "roleOf" ((PCon "TInterpMid" PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 5))))
(DFunDef false "roleOf" ((PCon "TInterpEnd" PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 5))))
(DFunDef false "roleOf" ((PCon "TInt" PWild PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 6))))
(DFunDef false "roleOf" ((PCon "TWideInt" PWild PWild PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 6))))
(DFunDef false "roleOf" ((PCon "TFloat" PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 6))))
(DFunDef false "roleOf" ((PCon "TBool" PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 0))))
(DFunDef false "roleOf" ((PVar "t") PWild PWild PWild) (EIf (EApp (EVar "isKeywordTok") (EVar "t")) (EApp (EVar "Some") (ELit (LInt 0))) (EVar "None")))
(DTypeSig false "nextMode" (TyFun (TyCon "Token") (TyFun (TyCon "SMode") (TyCon "SMode"))))
(DFunDef false "nextMode" ((PCon "TData") PWild) (EVar "MDataHead"))
(DFunDef false "nextMode" ((PCon "TNewtype") PWild) (EVar "MDataHead"))
(DFunDef false "nextMode" ((PCon "TInterface") PWild) (EVar "MIfaceOne"))
(DFunDef false "nextMode" ((PCon "TImpl") PWild) (EVar "MIfaceOne"))
(DFunDef false "nextMode" ((PCon "TRequires") PWild) (EVar "MIfaceMany"))
(DFunDef false "nextMode" ((PCon "TDeriving") PWild) (EVar "MIfaceMany"))
(DFunDef false "nextMode" ((PCon "TExtern") PWild) (EVar "MType"))
(DFunDef false "nextMode" ((PCon "TType") PWild) (EVar "MType"))
(DFunDef false "nextMode" ((PCon "TOf") PWild) (EVar "MType"))
(DFunDef false "nextMode" ((PCon "TWhere") PWild) (EVar "MExpr"))
(DFunDef false "nextMode" ((PCon "TUpper" PWild) (PCon "MIfaceOne")) (EVar "MType"))
(DFunDef false "nextMode" ((PCon "TColon") PWild) (EVar "MType"))
(DFunDef false "nextMode" ((PCon "TEqual") (PCon "MDataHead")) (EVar "MDataVariant"))
(DFunDef false "nextMode" ((PCon "TEqual") PWild) (EVar "MExpr"))
(DFunDef false "nextMode" ((PCon "TPipe") (PCon "MDataVariant")) (EVar "MDataVariant"))
(DFunDef false "nextMode" ((PCon "TPipe") (PCon "MDataPayload")) (EVar "MDataVariant"))
(DFunDef false "nextMode" ((PCon "TUpper" PWild) (PCon "MDataVariant")) (EVar "MDataPayload"))
(DFunDef false "nextMode" (PWild (PVar "mode")) (EVar "mode"))
(DData Public "SemTok" () ((variant "SemTok" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))) ())
(DTypeSig false "classify" (TyFun (TyCon "Token") (TyFun (TyCon "SemCtx") (TyTuple (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "SemCtx")))))
(DFunDef false "classify" ((PCon "TIndent") (PCon "SemCtx" (PVar "depth") (PVar "ls") (PVar "mode"))) (ETuple (EVar "None") (EApp (EApp (EApp (EVar "SemCtx") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "ls")) (EVar "mode"))))
(DFunDef false "classify" ((PCon "TDedent") (PCon "SemCtx" (PVar "depth") (PVar "ls") (PVar "mode"))) (ETuple (EVar "None") (EApp (EApp (EApp (EVar "SemCtx") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "ls")) (EVar "mode"))))
(DFunDef false "classify" ((PCon "TNewline") (PCon "SemCtx" (PVar "depth") PWild (PVar "mode"))) (EBlock (DoLet false false (PVar "mode2") (EIf (EBinOp "<=" (EVar "depth") (ELit (LInt 0))) (EVar "MExpr") (EVar "mode"))) (DoExpr (ETuple (EVar "None") (EApp (EApp (EApp (EVar "SemCtx") (EVar "depth")) (EVar "True")) (EVar "mode2"))))))
(DFunDef false "classify" ((PVar "tok") (PCon "SemCtx" (PVar "depth") (PVar "ls") (PVar "mode"))) (ETuple (EApp (EApp (EApp (EApp (EVar "roleOf") (EVar "tok")) (EVar "depth")) (EVar "ls")) (EVar "mode")) (EApp (EApp (EApp (EVar "SemCtx") (EVar "depth")) (EVar "False")) (EApp (EApp (EVar "nextMode") (EVar "tok")) (EVar "mode")))))
(DTypeSig false "semToksOf" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "SemCtx") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "SemTok"))))))))
(DFunDef false "semToksOf" (PWild (PList) PWild PWild) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "semToksOf" (PWild PWild (PList) PWild) (EApp (EVar "Err") (ELit (LString "semantic token spans ended before the token stream"))))
(DFunDef false "semToksOf" ((PVar "arr") (PCons (PVar "t") (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps")) (PVar "ctx")) (EMatch (EApp (EApp (EVar "classify") (EVar "t")) (EVar "ctx")) (arm (PTuple (PVar "roleOpt") (PVar "ctx2")) () (EMatch (EVar "roleOpt") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "ts")) (EVar "ps")) (EVar "ctx2"))) (arm (PCon "Some" (PVar "ty")) () (EIf (EBinOp ">=" (EVar "s") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "ts")) (EVar "ps")) (EVar "ctx2")) (EMatch (ETuple (EApp (EApp (EVar "offsetToUtf16Position") (EVar "arr")) (EVar "s")) (EApp (EApp (EVar "offsetToUtf16Position") (EVar "arr")) (EVar "e"))) (arm (PTuple (PCon "Some" (PTuple (PVar "sl") (PVar "sc"))) (PCon "Some" (PTuple (PVar "el") (PVar "ec")))) () (EIf (EBinOp "==" (EVar "sl") (EVar "el")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "SemTok") (EVar "sl")) (EVar "sc")) (EBinOp "-" (EVar "ec") (EVar "sc"))) (EVar "ty")) (EVar "$sec$s")))) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "ts")) (EVar "ps")) (EVar "ctx2"))) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "ts")) (EVar "ps")) (EVar "ctx2")))) (arm PWild () (EApp (EVar "Err") (ELit (LString "semantic token endpoint is not a source boundary")))))))))))
(DTypeSig false "encodeSemToks" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "SemTok")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "encodeSemToks" (PWild PWild (PList)) (EListLit))
(DFunDef false "encodeSemToks" ((PVar "prevLine") (PVar "prevChar") (PCons (PCon "SemTok" (PVar "line") (PVar "ch") (PVar "len") (PVar "ty")) (PVar "rest"))) (EBlock (DoLet false false (PVar "dLine") (EBinOp "-" (EVar "line") (EVar "prevLine"))) (DoLet false false (PVar "dChar") (EIf (EBinOp "==" (EVar "dLine") (ELit (LInt 0))) (EBinOp "-" (EVar "ch") (EVar "prevChar")) (EVar "ch"))) (DoExpr (EBinOp "::" (EVar "dLine") (EBinOp "::" (EVar "dChar") (EBinOp "::" (EVar "len") (EBinOp "::" (EVar "ty") (EBinOp "::" (ELit (LInt 0)) (EApp (EApp (EApp (EVar "encodeSemToks") (EVar "line")) (EVar "ch")) (EVar "rest"))))))))))
(DTypeSig false "semanticTokensData" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "semanticTokensData" ((PVar "src")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "indexSource") (EVar "src"))) (DoExpr (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EApp (EApp (EVar "map") (EApp (EApp (EVar "encodeSemToks") (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "toks")) (EVar "pairs")) (EApp (EApp (EApp (EVar "SemCtx") (ELit (LInt 0))) (EVar "True")) (EVar "MExpr")))))))))
(DTypeSig false "semanticTokensPrepared" (TyFun (TyCon "PreparedSyntax") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "semanticTokensPrepared" ((PVar "prepared")) (EMatch (EApp (EVar "snapshotSyntaxSource") (EVar "prepared")) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "syntax unavailable")))) (arm (PCon "Some" (PVar "syntax")) () (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EVar "map") (ELam ((PCon "SourceSpan" (PVar "a") (PVar "b"))) (ETuple (EVar "a") (EVar "b")))) (EApp (EVar "toList") (EApp (EVar "syntaxTokenSpans") (EVar "syntax"))))) (DoExpr (EApp (EApp (EVar "map") (EApp (EApp (EVar "encodeSemToks") (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EApp (EVar "syntaxIndex") (EVar "syntax"))) (EApp (EVar "toList") (EApp (EVar "syntaxTokens") (EVar "syntax")))) (EVar "pairs")) (EApp (EApp (EApp (EVar "SemCtx") (ELit (LInt 0))) (EVar "True")) (EVar "MExpr")))))))))
(DTypeSig false "initializeResultFor" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "initializeResultFor" ((PVar "serverVersion")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "capabilities")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "textDocumentSync")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "codeActionProvider")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "codeActionKinds")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "codeActionKinds"))))))) (ETuple (ELit (LString "documentFormattingProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "documentSymbolProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "definitionProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "documentHighlightProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "referencesProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "hoverProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "completionProvider")) (EApp (EVar "jObject") (EListLit))) (ETuple (ELit (LString "inlayHintProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "semanticTokensProvider")) (EVar "semanticTokensOptions"))))) (ETuple (ELit (LString "serverInfo")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (ELit (LString "medaka-lsp")))) (ETuple (ELit (LString "version")) (EApp (EVar "JString") (EVar "serverVersion")))))))))
(DTypeSig false "singleDocumentDiagnostics" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "Option") (TyCon "TcReport"))))))))))
(DFunDef false "singleDocumentDiagnostics" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "placement") (PVar "decls")) (EBlock (DoLet false false (PVar "trust") (EApp (EApp (EVar "placedTrust") (EVar "stdlibDir")) (EVar "placement"))) (DoLet false false (PVar "ofStdlib") (EMatch (EVar "placement") (arm (PCon "OnDisk" (PVar "file") PWild) () (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibDir")) (EVar "file"))) (arm (PCon "NoFile" PWild) () (EVar "False")))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fileFront") (EApp (EVar "stdlibExportsReader") (EApp (EApp (EVar "placedRoots") (EVar "stdlibDir")) (EVar "placement")))) (EApp (EApp (EVar "documentId") (EVar "stdlibDir")) (EVar "placement"))) (EVar "ofStdlib")) (EFieldAccess (EVar "trust") "etTrusted")) (EFieldAccess (EVar "trust") "etClass")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "decls"))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EApp (EVar "withTargetRefusal") (EVar "runtimeSrc")) (EVar "coreSrc")) (EApp (EVar "placedName") (EVar "placement"))) (EFieldAccess (EVar "front") "foDriven")) (EFieldAccess (EVar "front") "foDiags"))) (DoExpr (ETuple (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "judged")) (EApp (EApp (EVar "map") (ELam (PWild) (EFieldAccess (EVar "front") "foReport"))) (EFieldAccess (EVar "front") "foDriven"))))))
(DTypeSig false "projectCache" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "projectCache" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "projectParseCache" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "projectParseCache" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig false "retainOpenProjectSources" (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyCon "Unit"))))
(DFunDef false "retainOpenProjectSources" ((PCon "Docs" (PVar "xs") PWild PWild PWild PWild PWild PWild)) (EBlock (DoLet false false (PVar "openKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "uri") PWild)) (EApp (EVar "documentKey") (EVar "uri")))) (EVar "xs"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "path") PWild)) (EApp (EApp (EVar "omHasKey") (EApp (EVar "ledgerKey") (EVar "path"))) (EVar "openKeys")))) (EUnOp "!" (EVar "projectCache")))))))
(DTypeSig false "clearSessionSourceOwners" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DFunDef false "clearSessionSourceOwners" ((PLit LUnit)) (EBlock (DoExpr (EApp (EVar "clearLoadedSourceRecords") (ELit LUnit))) (DoExpr (EApp (EVar "clearProjectPassEntries") (ELit LUnit)))))
(DTypeSig false "pathOfUri" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pathOfUri" ((PVar "uri")) (EMatch (EApp (EApp (EVar "filter") (EVar "fileExists")) (EApp (EVar "uriSpellings") (EVar "uri"))) (arm (PCons (PVar "path") PWild) () (EApp (EVar "Some") (EVar "path"))) (arm (PList) () (EApp (EVar "uriLocalPath") (EVar "uri")))))
(DData Private "Placement" () ((variant "OnDisk" (ConPos (TyCon "String") (TyCon "DerivedProject"))) (variant "NoFile" (ConPos (TyCon "String")))) ())
(DTypeSig false "placementOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Placement")))))
(DFunDef false "placementOf" ((PVar "stdlibDir") (PVar "uri")) (EMatch (EApp (EVar "pathOfUri") (EVar "uri")) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "OnDisk") (EVar "path")) (EApp (EApp (EVar "deriveProject") (EVar "stdlibDir")) (EVar "path")))) (arm (PCon "None") () (EApp (EVar "NoFile") (EVar "uri")))))
(DTypeSig false "placedName" (TyFun (TyCon "Placement") (TyCon "String")))
(DFunDef false "placedName" ((PCon "OnDisk" (PVar "path") PWild)) (EVar "path"))
(DFunDef false "placedName" ((PCon "NoFile" (PVar "uri"))) (EVar "uri"))
(DTypeSig false "placedTrust" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyEffect ("IO") None (TyCon "EntryTrust")))))
(DFunDef false "placedTrust" ((PVar "stdlibDir") (PCon "OnDisk" (PVar "file") (PVar "derived"))) (EApp (EApp (EApp (EVar "entryTrustFrom") (EApp (EVar "projectRootFrom") (EVar "derived"))) (EVar "file")) (EVar "stdlibDir")))
(DFunDef false "placedTrust" (PWild (PCon "NoFile" PWild)) (ERecordCreate "EntryTrust" ((fa "etTrusted" (EVar "False")) (fa "etClass" (EVar "TrustNoFile")))))
(DTypeSig false "placedRoots" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "placedRoots" ((PVar "stdlibDir") (PCon "OnDisk" PWild (PVar "derived"))) (EApp (EApp (EVar "targetSearchRootsOf") (EVar "derived")) (EVar "stdlibDir")))
(DFunDef false "placedRoots" ((PVar "stdlibDir") (PCon "NoFile" PWild)) (EListLit (EVar "stdlibDir")))
(DTypeSig true "uriOfPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "uriOfPath" ((PVar "path")) (EApp (EVar "fileUri") (EVar "path")))
(DTypeSig false "bufferDecls" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "bufferDecls" ((PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "src")) (EUnOp "!" (EVar "projectParseCache"))) (arm (PCon "Some" (PVar "decls")) () (EApp (EVar "Ok") (EVar "decls"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "parsed") (EApp (EVar "parseLocatedResult") (EVar "src"))) (DoExpr (EMatch (EVar "parsed") (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EApp (EApp (EVar "$setRef") (EVar "projectParseCache")) (EApp (EApp (EApp (EVar "omInsert") (EVar "src")) (EVar "decls")) (EUnOp "!" (EVar "projectParseCache"))))) (arm PWild () (ELit LUnit)))) (DoExpr (EVar "parsed"))))))
(DTypeSig false "anyImport" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "anyImport" ((PList)) (EVar "False"))
(DFunDef false "anyImport" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "namesPrelude") (EVar "path"))) (EApp (EVar "anyImport") (EVar "rest"))))
(DFunDef false "anyImport" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "anyImport") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "anyImport" ((PCons PWild (PVar "rest"))) (EApp (EVar "anyImport") (EVar "rest")))
(DData Private "Analysis" () ((variant "Analysis" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Kept"))))) ())
(DTypeSig false "projectAnalysis" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Analysis")))))))))))
(DFunDef false "projectAnalysis" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "placement") (PVar "uri") (PVar "text") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "rootFile") (EApp (EVar "placedName") (EVar "placement"))) (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EVar "editorProjectLoad") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (EVar "placement")) (EVar "opens")) (EVar "docs"))) (DoLet false false (PVar "analysed") (EApp (EApp (EVar "analyzeProjectKeyedSources") (EApp (EVar "stdlibExportsReader") (EApp (EApp (EVar "placedRoots") (EVar "stdlibDir")) (EVar "placement")))) (EApp (EApp (EVar "checkQuery") (EVar "load")) (EVar "stdlibDir")))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EApp (EVar "withTargetRefusal") (EVar "runtimeSrc")) (EVar "coreSrc")) (EFieldAccess (EVar "load") "plEntry")) (EFieldAccess (EVar "analysed") "saDrive")) (EFieldAccess (EVar "analysed") "saDiags"))) (DoLet false false (PVar "named") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "b")) (EFieldAccess (EVar "load") "plEntry")) (ETuple (EVar "rootFile") (EApp (EVar "snd") (EVar "b"))) (EVar "b")))) (EVar "judged"))) (DoLet false false (PTuple (PVar "project") (PVar "files")) (EMatch (EVar "placement") (arm (PCon "OnDisk" PWild (PVar "derived")) () (EBlock (DoLet false false (PVar "projectDir") (EApp (EVar "projectDirOf") (EVar "derived"))) (DoLet false false (PVar "dependency") (EApp (EVar "dependencyPlacement") (EFieldAccess (EVar "analysed") "saJudged"))) (DoExpr (ETuple (EApp (EApp (EVar "graphStatements") (EApp (EVar "canonicalOrSelf") (EVar "projectDir"))) (EFieldAccess (EVar "analysed") "saJudged")) (EApp (EApp (EApp (EVar "withEntryFault") (EVar "rootFile")) (EVar "dependency")) (EVar "named")))))) (arm (PCon "NoFile" PWild) () (ETuple (EListLit) (EVar "named"))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "analysed") "saKeyed")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PTuple (PVar "report") PWild) (PVar "graph")) () (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "report") "trPartial") "paModule") (EFieldAccess (EVar "graph") "giEntry")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KeptGraph") (EVar "text")) (EVar "graph")) (EFieldAccess (EVar "report") "trPartial"))) (EVar "None"))))))) (DoExpr (EApp (EApp (EApp (EVar "Analysis") (EBinOp "++" (EVar "project") (EListLit (ETuple (EApp (EVar "OwnerDoc") (EVar "uri")) (EApp (EApp (EVar "notStatedBy") (EVar "project")) (EVar "files")))))) (EFieldAccess (EVar "analysed") "saSources")) (EVar "kept")))))
(DTypeSig false "notStatedBy" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "notStatedBy" ((PVar "project") (PVar "files")) (EBlock (DoLet false false (PVar "stated") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "snd") (EVar "b"))))) (EVar "project"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "b"))) (EVar "stated"))))) (EVar "files")))))
(DTypeSig false "withEntryFault" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "withEntryFault" ((PVar "entry") (PVar "dependency") (PVar "results")) (EMatch (EApp (EApp (EApp (EVar "packageFaults") (EVar "entry")) (EVar "dependency")) (EVar "results")) (arm (PList) () (EVar "results")) (arm (PVar "faults") () (EBinOp "++" (EVar "results") (EListLit (ETuple (EVar "entry") (EVar "faults")))))))
(DTypeSig false "packageFaults" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "packageFaults" ((PVar "entry") (PVar "dependency") (PVar "results")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "b")) (EVar "entry")) (EListLit) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "atEntry") (EVar "entry")) (EApp (EVar "dependency") (EApp (EVar "fst") (EVar "b"))))) (EApp (EVar "snd") (EVar "b")))))) (EVar "results")))
(DTypeSig false "atEntry" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Diag") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "atEntry" ((PVar "entry") PWild (PCon "Diag" PWild (PCon "Coded" (PCon "RPackageManifest")) (PVar "msg") PWild PWild PWild PWild)) (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RPackageManifest")) (EVar "msg")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "entry")) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0)))))))
(DFunDef false "atEntry" ((PVar "entry") (PCon "True") (PCon "Diag" PWild (PCon "Coded" (PCon "RModuleLoad")) (PVar "msg") PWild PWild PWild PWild)) (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RModuleLoad")) (EVar "msg")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "entry")) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0)))))))
(DFunDef false "atEntry" (PWild PWild PWild) (EListLit))
(DTypeSig false "dependencyPlacement" (TyFun (TyCon "GraphJudged") (TyEffect ("IO") None (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "dependencyPlacement" ((PVar "judged")) (EMatch (EFieldAccess (EVar "judged") "gjResult") (arm (PCon "Err" PWild) () (ELam (PWild) (EVar "False"))) (arm (PCon "Ok" (PTuple PWild (PVar "graph"))) () (EBlock (DoLet false false (PVar "root") (EApp (EVar "canonicalOrSelf") (EApp (EVar "rootPackageDir") (EVar "graph")))) (DoLet false false (PVar "dirs") (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EApp (EVar "graphPackages") (EVar "graph")))) (DoExpr (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "canon") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (DoLet false false (PVar "holding") (EApp (EApp (EVar "filter") (ELam ((PVar "dir")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (EVar "canon")))) (EVar "dirs"))) (DoExpr (EMatch (EApp (EApp (EVar "maximumBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "stringLength") (EVar "a"))) (EApp (EVar "stringLength") (EVar "b"))))) (EVar "holding")) (arm (PCon "Some" (PVar "dir")) () (EBinOp "/=" (EVar "dir") (EVar "root"))) (arm (PCon "None") () (EVar "False")))))))))))
(DTypeSig false "lspEntryReadIn" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))))))))))
(DFunDef false "lspEntryReadIn" ((PVar "stdlibDir") (PCon "OnDisk" (PVar "rootFile") (PVar "derived"))) (EBlock (DoLet false false (PVar "entryFile") (EApp (EApp (EApp (EVar "entryFileFrom") (EFieldAccess (EVar "derived") "dpHome")) (EListLit (EApp (EVar "projectDirOf") (EVar "derived")) (EVar "stdlibDir"))) (EVar "rootFile"))) (DoExpr (ETuple (EVar "entryFile") (ELam ((PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "openReader") (EVar "stdlibDir")) (EVar "opens")) (EVar "docs"))) (DoExpr (ELam ((PVar "path")) (EApp (EVar "read") (EApp (EApp (EApp (EVar "bufferPath") (EVar "rootFile")) (EVar "entryFile")) (EVar "path")))))))))))
(DFunDef false "lspEntryReadIn" ((PVar "stdlibDir") (PCon "NoFile" (PVar "uri"))) (ETuple (EVar "textEntry") (ELam ((PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "openReader") (EVar "stdlibDir")) (EVar "opens")) (EVar "docs"))) (DoExpr (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "textEntry")) (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (EApp (EVar "read") (EVar "path")))))))))
(DTypeSig false "bufferPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "bufferPath" ((PVar "rootFile") (PVar "entryFile") (PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "entryFile")) (EVar "rootFile") (EVar "path")))
(DTypeSig false "selectProfileOf" (TyFun (TyCon "Placement") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "selectProfileOf" ((PCon "OnDisk" PWild (PVar "derived"))) (EApp (EApp (EVar "bestEffort") (ELit (LString "the package graph states the fault the profile could not be read for"))) (EApp (EVar "carryManifestProfileIn") (EVar "derived"))))
(DFunDef false "selectProfileOf" ((PCon "NoFile" PWild)) (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None")))
(DTypeSig false "publishFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))))
(DFunDef false "publishFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "table") (PVar "uri") (PVar "text") (PVar "docs")) (EBlock (DoLet false false (PVar "placement") (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri"))) (DoExpr (EApp (EVar "selectProfileOf") (EVar "placement"))) (DoLet false false (PVar "opens") (EApp (EApp (EVar "ownFirst") (EVar "uri")) (EVar "table"))) (DoLet false false (PCon "Analysis" (PVar "judged") (PVar "sources") (PVar "kept")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyzeDocument") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "placement")) (EVar "uri")) (EVar "text")) (EVar "opens")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "publishJudged") (EApp (EApp (EApp (EVar "docsKeep") (EVar "uri")) (EVar "kept")) (EVar "docs"))) (EVar "opens")) (EVar "uri")) (EVar "sources")) (EVar "judged")))))
(DTypeSig false "graphStatements" (TyFun (TyCon "String") (TyFun (TyCon "GraphJudged") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))))
(DFunDef false "graphStatements" ((PVar "dir") (PVar "judged")) (EBlock (DoLet false false (PVar "reading") (EFieldAccess (EVar "judged") "gjReading")) (DoLet false false (PVar "read") (EApp (EApp (EVar "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (EListLit)))) (EFieldAccess (EVar "reading") "grManifests"))) (DoLet false false (PVar "rootOnly") (ELam ((PVar "err")) (EApp (EApp (EVar "elem") (EVar "err")) (EFieldAccess (EVar "reading") "grRootFaults")))) (DoLet false false (PTuple (PVar "notes") (PVar "placed")) (EMatch (EFieldAccess (EVar "judged") "gjResult") (arm (PCon "Ok" (PTuple PWild (PVar "graph"))) () (ETuple (EApp (EApp (EVar "withOverrideNotes") (EApp (EVar "overrideNotesOf") (EVar "graph"))) (EVar "read")) (ELam (PWild) (EListLit)))) (arm (PCon "Err" (PVar "fault")) () (ETuple (EVar "read") (ELam ((PVar "keep")) (EApp (EVar "diagsByManifest") (EApp (EApp (EVar "placedFaults") (EVar "keep")) (EVar "fault")))))))) (DoLet false false (PVar "anyReader") (ELam ((PVar "err")) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "rootOnly") (EVar "err")) (EApp (EVar "rootDependent") (EVar "err")))))) (DoExpr (EListLit (ETuple (EApp (EVar "OwnerProject") (EVar "dir")) (EBinOp "++" (EVar "read") (EApp (EVar "placed") (EVar "anyReader")))) (ETuple (EApp (EVar "OwnerRootGraph") (EVar "dir")) (EBinOp "++" (EVar "notes") (EApp (EVar "placed") (EVar "rootDependent")))) (ETuple (EApp (EVar "OwnerRootKeys") (EVar "dir")) (EBinOp "++" (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "read")) (EApp (EVar "placed") (EVar "rootOnly"))))))))
(DTypeSig false "placedFaults" (TyFun (TyFun (TyCon "PackageError") (TyCon "Bool")) (TyFun (TyCon "LoadError") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))))))
(DFunDef false "placedFaults" ((PVar "keep") (PCon "LoadPackages" (PVar "errs") (PVar "notes"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "err")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "loadErrorMessage") (EApp (EApp (EVar "LoadPackages") (EListLit (EVar "err"))) (EVar "notes")))) (DoExpr (EMatch (EApp (EVar "faultSites") (EVar "err")) (arm (PList) () (EApp (EApp (EVar "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RPackageManifest")) (EVar "text")) (EVar "None"))))) (EApp (EVar "faultManifests") (EVar "err")))) (arm (PVar "sites") () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "manifest") (PVar "line"))) (ETuple (EVar "manifest") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RPackageManifest")) (EVar "text")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "manifest")) (EVar "line")) (ELit (LInt 0))) (EVar "line")) (ELit (LInt 0)))))))) (EVar "sites")))))))) (EApp (EApp (EVar "filter") (EVar "keep")) (EVar "errs"))))
(DFunDef false "placedFaults" (PWild PWild) (EListLit))
(DTypeSig false "diagsByManifest" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "diagsByManifest" () (EApp (EVar "map") (ELam ((PTuple (PVar "manifest") (PVar "p"))) (ETuple (EVar "manifest") (EListLit (EVar "p"))))))
(DTypeSig false "analyzeDocument" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Analysis")))))))))))
(DFunDef false "analyzeDocument" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "placement") (PVar "uri") (PVar "text") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "own") (ELam ((PVar "ds")) (EListLit (ETuple (EApp (EVar "OwnerDoc") (EVar "uri")) (EListLit (ETuple (EApp (EVar "placedName") (EVar "placement")) (EVar "ds"))))))) (DoExpr (EMatch (EApp (EApp (EVar "parseCachedLocated") (EVar "projectParseCache")) (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PTuple (PVar "project") (PVar "atDoc")) (EApp (EApp (EApp (EVar "graphJudgement") (EVar "stdlibDir")) (EVar "placement")) (EVar "text"))) (DoExpr (EApp (EApp (EApp (EVar "Analysis") (EBinOp "++" (EVar "project") (EApp (EVar "own") (EBinOp "::" (EApp (EApp (EVar "parseDiagnosticToDiag") (ELit (LString ""))) (EApp (EVar "parseErrorDiagnostic") (EVar "e"))) (EVar "atDoc"))))) (EVar "omEmpty")) (EVar "None"))))) (arm (PCon "Ok" (PVar "decls")) () (EIf (EApp (EVar "anyImport") (EVar "decls")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectAnalysis") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "placement")) (EVar "uri")) (EVar "text")) (EVar "opens")) (EVar "docs")) (EBlock (DoExpr (EApp (EApp (EVar "retainParsed") (EVar "projectParseCache")) (EListLit (EVar "text")))) (DoLet false false (PTuple (PVar "diags") (PVar "driven")) (EApp (EApp (EApp (EApp (EApp (EVar "singleDocumentDiagnostics") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "placement")) (EVar "decls"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "$core.andThen") (EVar "driven")) (ELam ((PVar "report")) (ELet false (PVar "driven") (EApp (EVar "fileDriveName") (EApp (EApp (EVar "documentId") (EVar "stdlibDir")) (EVar "placement"))) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "report") "trPartial") "paModule") (EVar "driven")) (EApp (EVar "Some") (EApp (EApp (EVar "KeptOne") (EVar "text")) (EApp (EVar "reportEnv") (EVar "report")))) (EVar "None")))))) (DoLet false false (PTuple (PVar "project") (PVar "atDoc")) (EApp (EApp (EApp (EVar "graphJudgement") (EVar "stdlibDir")) (EVar "placement")) (EVar "text"))) (DoExpr (EApp (EApp (EApp (EVar "Analysis") (EBinOp "++" (EVar "project") (EApp (EVar "own") (EBinOp "++" (EVar "diags") (EVar "atDoc"))))) (EVar "omEmpty")) (EVar "kept"))))))))))
(DTypeSig false "graphJudgement" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "graphJudgement" (PWild (PCon "NoFile" PWild) PWild) (ETuple (EListLit) (EListLit)))
(DFunDef false "graphJudgement" ((PVar "stdlibDir") (PCon "OnDisk" (PVar "rootFile") (PVar "derived")) (PVar "text")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "canonicalOrSelf") (EApp (EVar "projectDirOf") (EVar "derived")))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EVar "judgeGraphFrom") (EFieldAccess (EVar "derived") "dpHome")) (EApp (EVar "projectRootFrom") (EVar "derived"))) (EApp (EApp (EVar "targetSearchRootsOf") (EVar "derived")) (EVar "stdlibDir"))) (EVar "rootFile"))) (DoLet false false (PVar "atDoc") (EMatch (EFieldAccess (EVar "judged") "gjResult") (arm (PCon "Ok" PWild) () (EListLit)) (arm (PCon "Err" (PVar "fault")) () (EBlock (DoLet false false (PTuple PWild PWild (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "text")) (EVar "rootFile")) (EVar "fault"))) (DoExpr (EApp (EApp (EApp (EVar "atEntry") (EVar "rootFile")) (EVar "False")) (EVar "d"))))))) (DoExpr (ETuple (EApp (EApp (EVar "graphStatements") (EVar "dir")) (EVar "judged")) (EVar "atDoc")))))
(DTypeSig false "projectDirOfJudgement" (TyFun (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "projectDirOfJudgement" ((PTuple (PCon "OwnerProject" (PVar "dir")) PWild)) (EApp (EVar "Some") (EVar "dir")))
(DFunDef false "projectDirOfJudgement" (PWild) (EVar "None"))
(DTypeSig false "leftProject" (TyFun (TyCon "String") (TyFun (TyCon "Ledger") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyCon "Ledger")))))))
(DFunDef false "leftProject" ((PVar "uri") (PVar "ledger") (PVar "judged")) (EMatch (EApp (EApp (EVar "filterMap") (EVar "projectDirOfJudgement")) (EVar "judged")) (arm (PList) () (ETuple (EListLit) (EVar "ledger"))) (arm (PCons (PVar "dir") PWild) () (EBlock (DoLet false false (PTuple (PVar "left") (PVar "homed")) (EApp (EApp (EApp (EVar "homing") (EVar "uri")) (EVar "dir")) (EVar "ledger"))) (DoExpr (EMatch (EVar "left") (arm (PCon "Some" (PVar "prev")) () (EIf (EApp (EVar "manifestThere") (EVar "prev")) (ETuple (EListLit) (EVar "homed")) (ETuple (EApp (EApp (EVar "map") (ELam ((PVar "owner")) (ETuple (EVar "owner") (EListLit)))) (EApp (EVar "projectOwners") (EVar "prev"))) (EVar "homed")))) (arm (PCon "None") () (ETuple (EListLit) (EVar "homed")))))))))
(DTypeSig false "ledgerKey" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ("FileRead") None (TyCon "String"))))
(DFunDef false "ledgerKey" ((PVar "path")) (EMatch (EApp (EVar "canonicalizePath") (EVar "path")) (arm (PCon "Ok" (PVar "real")) () (EVar "real")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "joinPath") (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "path")))) (EApp (EVar "baseName") (EVar "path"))))))
(DTypeSig false "documentKey" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "String"))))
(DFunDef false "documentKey" ((PVar "uri")) (EMatch (EApp (EVar "pathOfUri") (EVar "uri")) (arm (PCon "Some" (PVar "path")) () (EApp (EVar "ledgerKey") (EVar "path"))) (arm (PCon "None") () (EVar "uri"))))
(DTypeSig false "openNames" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "openNames" ((PVar "own") (PVar "xs")) (EApp (EApp (EVar "ownFirst") (EVar "own")) (EApp (EVar "openTable") (EVar "xs"))))
(DTypeSig false "openTable" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "openTable" ((PVar "xs")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "uri") PWild)) (ETuple (EApp (EVar "documentKey") (EVar "uri")) (EVar "uri")))) (EVar "xs")))
(DTypeSig false "ownFirst" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "ownFirst" ((PVar "own") (PVar "table")) (EBlock (DoLet false false (PTuple (PVar "ownNames") (PVar "rest")) (EApp (EApp (EVar "partition") (ELam ((PTuple PWild (PVar "uri"))) (EBinOp "==" (EVar "uri") (EVar "own")))) (EVar "table"))) (DoExpr (EBinOp "++" (EVar "ownNames") (EVar "rest")))))
(DTypeSig false "openNamesOf" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "openNamesOf" ((PVar "own") (PCon "Docs" (PVar "xs") PWild PWild PWild PWild PWild PWild)) (EApp (EApp (EVar "openNames") (EVar "own")) (EVar "xs")))
(DTypeSig false "isSchemeLessKey" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSchemeLessKey" ((PVar "key")) (EBinOp "==" (EApp (EVar "uriLocalPath") (EVar "key")) (EApp (EVar "Some") (EVar "key"))))
(DTypeSig false "nameOfPath" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "String")))))
(DFunDef false "nameOfPath" ((PVar "opens") (PVar "path")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path"))) (EApp (EVar "uriOfPath") (EVar "path")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "openDocumentAt") (EVar "opens")) (EVar "path")) (arm (PTuple PWild (PCon "Some" (PVar "uri"))) () (EIf (EApp (EVar "isSchemeLessKey") (EVar "uri")) (EApp (EVar "uriOfPath") (EVar "uri")) (EVar "uri"))) (arm (PTuple (PVar "key") (PCon "None")) () (EApp (EVar "fileUri") (EVar "key")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "openDocumentAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "openDocumentAt" ((PVar "opens") (PVar "path")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "ledgerKey") (EVar "path"))) (DoExpr (ETuple (EVar "key") (EApp (EApp (EVar "docsLookup") (EVar "key")) (EVar "opens"))))))
(DTypeSig false "openUriOrPath" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "String")))))
(DFunDef false "openUriOrPath" ((PVar "opens") (PVar "path")) (EMatch (EApp (EVar "snd") (EApp (EApp (EVar "openDocumentAt") (EVar "opens")) (EVar "path"))) (arm (PCon "Some" (PVar "uri")) () (EVar "uri")) (arm (PCon "None") () (EApp (EVar "uriOfPath") (EVar "path")))))
(DTypeSig false "openReader" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "openReader" ((PVar "stdlibDir") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "stdlibRoot") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "stdlibDir")))) (ELit (LString "/")))) (DoLet false false (PVar "stdlibOpen") (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "key") PWild)) (EApp (EApp (EVar "startsWith") (EVar "stdlibRoot")) (EVar "key")))) (EVar "opens"))) (DoExpr (ELam ((PVar "path")) (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "stdlibOpen")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/")))) (EVar "path"))) (EVar "None") (EMatch (EApp (EApp (EVar "openDocumentAt") (EVar "opens")) (EVar "path")) (arm (PTuple PWild (PCon "Some" (PVar "uri"))) () (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (arm (PTuple PWild (PCon "None")) () (EVar "None"))))))))
(DTypeSig false "publishJudged" (TyFun (TyCon "Docs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "publishJudged" ((PVar "docs") (PVar "opens") (PVar "uri") (PVar "sources") (PVar "judged")) (EBlock (DoLet false false (PTuple (PVar "gone") (PVar "before")) (EApp (EApp (EApp (EVar "leftProject") (EVar "uri")) (EApp (EVar "docsLedger") (EVar "docs"))) (EVar "judged"))) (DoLet false false (PVar "keyOf") (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "uri")) (EApp (EVar "documentKey") (EVar "uri")) (EApp (EVar "ledgerKey") (EVar "path"))))) (DoLet false false (PVar "located") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "owner") (PVar "files"))) (ETuple (EVar "owner") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") (PVar "ds"))) (ETuple (EVar "path") (EApp (EVar "keyOf") (EVar "path")) (EVar "ds")))) (EVar "files"))))) (EBinOp "++" (EVar "gone") (EVar "judged")))) (DoLet false false (PVar "texts") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple PWild (PVar "files"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "path") (PVar "real") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "real")) (EVar "text")) (EVar "m"))) (arm (PCon "None") () (EVar "m"))))) (EVar "acc")) (EVar "files")))) (EVar "omEmpty")) (EVar "located"))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ledger") (PTuple (PVar "owner") (PVar "files"))) (EApp (EApp (EApp (EVar "withOwned") (EVar "owner")) (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "real") (PVar "ds"))) (ETuple (EVar "real") (EVar "ds")))) (EVar "files"))) (EVar "ledger")))) (EVar "before")) (EVar "located"))) (DoLet false false (PTuple (PVar "shown") (PVar "published")) (EApp (EApp (EApp (EVar "publications") (EVar "before")) (EVar "after")) (EVar "opens"))) (DoExpr (EApp (EApp (EApp (EVar "publishShown") (EVar "docs")) (EVar "texts")) (EVar "shown"))) (DoExpr (EApp (EApp (EVar "docsSetLedger") (EVar "published")) (EVar "docs")))))
(DTypeSig false "handleDidClose" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "handleDidClose" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "docs")) (EBlock (DoLet false false (PVar "readers") (EApp (EApp (EVar "closeReaders") (EVar "uri")) (EVar "docs"))) (DoLet false false (PVar "closed") (EApp (EApp (EVar "closedDocs") (EVar "uri")) (EVar "docs"))) (DoLet false false (PCon "Docs" (PVar "xs") PWild PWild PWild PWild PWild PWild) (EVar "closed")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyseReaders") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EApp (EVar "openTable") (EVar "xs"))) (EVar "readers")) (EVar "closed")))))
(DTypeSig false "analyseReaders" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))))
(DFunDef false "analyseReaders" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "table") (PVar "readers") (PVar "docs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "reader")) (EMatch (EApp (EApp (EVar "docsGet") (EVar "reader")) (EVar "acc")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "publishFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "table")) (EVar "reader")) (EVar "text")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EVar "docs")) (EVar "readers")))
(DTypeSig false "readersOfFile" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "readersOfFile" ((PVar "uri") (PCon "Docs" (PVar "xs") (PVar "ledger") PWild PWild PWild PWild PWild)) (EBlock (DoLet false false (PVar "key") (EApp (EVar "documentKey") (EVar "uri"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EBinOp "/=" (EApp (EVar "documentKey") (EVar "r")) (EVar "key")))) (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "uri")) (EVar "key")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "xs"))) (EVar "ledger"))))))
(DTypeSig false "closeReaders" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "closeReaders" ((PVar "uri") (PCon "Docs" (PVar "xs") (PVar "ledger") PWild PWild PWild PWild PWild)) (EMatch (EApp (EApp (EVar "docsLookup") (EVar "uri")) (EVar "xs")) (arm (PCon "None") () (EListLit)) (arm (PVar "buffer") () (EBlock (DoLet false false (PVar "unchanged") (EBinOp "&&" (EBinOp "==" (EApp (EVar "diskText") (EVar "uri")) (EVar "buffer")) (EBinOp "==" (EApp (EApp (EVar "readersText") (EVar "uri")) (EVar "xs")) (EApp (EApp (EVar "readersText") (EVar "uri")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "xs")))))) (DoExpr (EIf (EVar "unchanged") (EListLit) (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "uri")) (EApp (EVar "documentKey") (EVar "uri"))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "xs"))) (EVar "ledger"))))))))
(DTypeSig false "diskText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "diskText" ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "pathOfUri") (EVar "uri"))) (ELam ((PVar "path")) (EApp (EApp (EVar "sourceForPath") (ELam (PWild) (EVar "None"))) (EVar "path")))))
(DTypeSig false "readersText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "readersText" ((PVar "uri") (PVar "xs")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "documentKey") (EVar "uri"))) (DoLet false false (PVar "buffer") (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "u") (PVar "text"))) (EIf (EBinOp "==" (EApp (EVar "documentKey") (EVar "u")) (EVar "key")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))) (EVar "xs"))) (DoExpr (EMatch (EVar "buffer") (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "diskText") (EVar "uri")))))))
(DTypeSig false "publishEdit" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))))
(DFunDef false "publishEdit" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "text") (PVar "version") (PVar "docs")) (EBlock (DoLet false false (PVar "docs2") (EApp (EApp (EApp (EVar "docsSetVersion") (EVar "uri")) (EVar "version")) (EApp (EApp (EApp (EVar "docsPut") (EVar "uri")) (EVar "text")) (EVar "docs")))) (DoLet false false (PCon "Docs" (PVar "xs") PWild PWild PWild PWild PWild PWild) (EVar "docs2")) (DoLet false false (PCon "Docs" (PVar "before") PWild PWild PWild PWild PWild PWild) (EVar "docs")) (DoLet false false (PVar "table") (EApp (EVar "openTable") (EVar "xs"))) (DoLet false false (PVar "docs3") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "publishFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "table")) (EVar "uri")) (EVar "text")) (EVar "docs2"))) (DoExpr (EMatch (EApp (EApp (EVar "readersOfFile") (EVar "uri")) (EVar "docs3")) (arm (PList) () (EVar "docs3")) (arm (PVar "readers") () (EIf (EBinOp "==" (EApp (EApp (EVar "readersText") (EVar "uri")) (EVar "before")) (EApp (EVar "Some") (EVar "text"))) (EVar "docs3") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyseReaders") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "table")) (EVar "readers")) (EVar "docs3"))))))))
(DTypeSig false "closedDocs" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))
(DFunDef false "closedDocs" ((PVar "uri") (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache"))) (EBlock (DoLet false false (PVar "open") (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "xs"))) (DoLet false false (PVar "opens") (EApp (EApp (EVar "openNames") (EVar "uri")) (EVar "open"))) (DoLet false false (PTuple (PVar "shown") (PVar "closed")) (EApp (EApp (EApp (EVar "closing") (EVar "uri")) (EVar "opens")) (EVar "ledger"))) (DoLet false false (PVar "docs") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "open")) (EVar "closed")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "kept"))) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "versions"))) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "generations"))) (EVar "next")) (ERecordUpdate (EVar "cache") ((fa "ecSyntax" (EApp (EApp (EVar "invalidateSyntax") (EVar "uri")) (EFieldAccess (EVar "cache") "ecSyntax"))))))) (DoExpr (EApp (EApp (EApp (EVar "publishShown") (EVar "docs")) (EVar "omEmpty")) (EVar "shown"))) (DoExpr (EVar "docs"))))
(DTypeSig false "publishShown" (TyFun (TyCon "Docs") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "publishShown" ((PVar "docs") (PVar "texts") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "uri") (PVar "ds")) (PVar "rest"))) (EBlock (DoLet false false (PVar "diagnostics") (EMatch (EApp (EApp (EApp (EApp (EVar "shownText") (EVar "docs")) (EVar "texts")) (EVar "uri")) (EVar "ds")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EApp (EVar "shownJson") (EVar "docs")) (EVar "uri")) (EVar "text")) (EVar "ds"))) (arm (PCon "None") () (EApp (EApp (EVar "map") (EApp (EVar "diagnosticWithRange") (EApp (EApp (EApp (EApp (EVar "jRange") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "flatMap") (EVar "eachPlace")) (EVar "ds")))))) (DoLet false false (PVar "params") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EVar "diagnostics")))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "notificationMsg") (ELit (LString "textDocument/publishDiagnostics"))) (EVar "params")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "shownText" (TyFun (TyCon "Docs") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "shownText" ((PVar "docs") (PVar "texts") (PVar "uri") (PVar "ds")) (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EIf (EApp (EVar "isEmpty") (EVar "ds")) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "pathOfUri") (EVar "uri"))) (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "texts")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EApp (EApp (EVar "sourceForPath") (ELam (PWild) (EVar "None"))) (EVar "path"))))))))))
(DTypeSig false "shownJson" (TyFun (TyCon "Docs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "shownJson" ((PVar "docs") (PVar "uri") (PVar "text") (PVar "ds")) (EMatch (EApp (EApp (EVar "docsSnapshot") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PVar "snapshot")) ((GBool (EApp (EApp (EVar "any") (EVar "isSyntaxDiag")) (EVar "ds")))) (EMatch (EApp (EVar "parseLocatedResult") (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EApp (EApp (EApp (EVar "parseDiagnosticJson") (EVar "snapshot")) (EApp (EVar "wholeDocRange") (EVar "text"))) (EVar "d")) (EApp (EVar "parseErrorDiagnostic") (EVar "e"))))) (EApp (EApp (EVar "flatMap") (EVar "eachPlace")) (EVar "ds")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "diagsToJson") (EVar "text")) (EVar "ds"))))) (arm PWild () (EApp (EApp (EVar "diagsToJson") (EVar "text")) (EVar "ds")))))
(DTypeSig false "isSyntaxDiag" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isSyntaxDiag" ((PCon "Diag" PWild (PVar "code") PWild PWild PWild PWild PWild)) (EApp (EVar "diagIdIsSyntax") (EVar "code")))
(DTypeSig false "handleDidOpen" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "handleDidOpen" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "params") (PVar "docs")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))) (arm (PCon "None") () (EVar "docs")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "text"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))) (arm (PCon "None") () (EVar "docs")) (arm (PCon "Some" (PVar "text")) () (EBlock (DoLet false false (PVar "version") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "version"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "publishEdit") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "text")) (EVar "version")) (EVar "docs")))))))))
(DTypeSig false "handleDidChange" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "handleDidChange" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "params") (PVar "docs")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))) (arm (PCon "None") () (EVar "docs")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EVar "lastChangeText") (EApp (EApp (EVar "fieldOr") (ELit (LString "contentChanges"))) (EVar "params"))) (arm (PCon "None") () (EVar "docs")) (arm (PCon "Some" (PVar "text")) () (EBlock (DoLet false false (PVar "version") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "version"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "publishEdit") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "text")) (EVar "version")) (EVar "docs")))))))))
(DTypeSig false "samePosition" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Bool"))))
(DFunDef false "samePosition" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EVar "a"))) (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EVar "b")))) (EBinOp "==" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EVar "a"))) (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EVar "b"))))) (EBinOp "/=" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EVar "a"))) (EVar "None"))) (EBinOp "/=" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EVar "a"))) (EVar "None"))))
(DTypeSig false "sameRange" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Bool"))))
(DFunDef false "sameRange" ((PVar "a") (PVar "b")) (EBinOp "&&" (EApp (EApp (EVar "samePosition") (EApp (EApp (EVar "fieldOr") (ELit (LString "start"))) (EVar "a"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "start"))) (EVar "b"))) (EApp (EApp (EVar "samePosition") (EApp (EApp (EVar "fieldOr") (ELit (LString "end"))) (EVar "a"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "end"))) (EVar "b")))))
(DTypeSig false "actionDiagnosticMatches" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Bool"))))))
(DFunDef false "actionDiagnosticMatches" ((PVar "snapshot") (PVar "code") (PVar "range") (PVar "diagnostic")) (EBlock (DoLet false false (PVar "expected") (EApp (EVar "snapshotJson") (EVar "snapshot"))) (DoLet false false (PVar "actual") (EApp (EApp (EVar "fieldOr") (ELit (LString "data"))) (EVar "diagnostic"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EVar "actual")) (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EVar "expected"))) (EBinOp "==" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "generation"))) (EVar "actual"))) (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "generation"))) (EVar "expected"))))) (EBinOp "==" (EApp (EApp (EVar "fieldOr") (ELit (LString "code"))) (EVar "diagnostic")) (EApp (EVar "JString") (EVar "code")))) (EApp (EApp (EVar "sameRange") (EApp (EApp (EVar "fieldOr") (ELit (LString "range"))) (EVar "diagnostic"))) (EVar "range"))))))
(DTypeSig false "handleCodeAction" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))
(DFunDef false "handleCodeAction" ((PVar "id") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "actions") (PVar "left")) (EApp (EApp (EVar "codeActionsFor") (EVar "params")) (EVar "docs"))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "id")) (EApp (EVar "jArray") (EVar "actions"))))) (DoExpr (EVar "left"))))
(DTypeSig false "codeActionsFor" (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyCon "Docs"))))))
(DFunDef false "codeActionsFor" ((PVar "params") (PVar "docs")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EListLit) (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EMatch (ETuple (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (EApp (EApp (EVar "docsSnapshot") (EVar "uri")) (EVar "docs"))) (arm (PTuple (PCon "Some" (PVar "text")) (PCon "Some" (PVar "snapshot"))) () (EMatch (EApp (EVar "bufferDecls") (EVar "text")) (arm (PCon "Err" (PVar "e")) () (ETuple (EApp (EApp (EApp (EApp (EVar "parseErrorActions") (EVar "params")) (EVar "snapshot")) (EVar "text")) (EVar "e")) (EVar "docs"))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache")) (EVar "docs")) (DoLet false false (PTuple (PVar "actions") (PVar "linted")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "documentActions") (EFieldAccess (EVar "cache") "ecLint")) (EVar "snapshot")) (EApp (EVar "pathOfUri") (EVar "uri"))) (EApp (EApp (EApp (EVar "shownTo") (EVar "uri")) (EApp (EVar "documentKey") (EVar "uri"))) (EVar "ledger"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "range"))) (EVar "params"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "context"))) (EVar "params")))) (DoExpr (ETuple (EVar "actions") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "xs")) (EVar "ledger")) (EVar "kept")) (EVar "versions")) (EVar "generations")) (EVar "next")) (ERecordUpdate (EVar "cache") ((fa "ecLint" (EVar "linted"))))))))))) (arm PWild () (ETuple (EListLit) (EVar "docs")))))))
(DTypeSig false "parseErrorActions" (TyFun (TyCon "Json") (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "parseErrorActions" ((PVar "params") (PVar "snapshot") (PVar "text") (PVar "e")) (EBlock (DoLet false false (PVar "pd") (EApp (EVar "parseErrorDiagnostic") (EVar "e"))) (DoLet false false (PVar "range") (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EVar "locToLspRange") (EApp (EVar "indexSource") (EVar "text"))) (EApp (EVar "diagnosticLoc") (EVar "pd"))))) (DoLet false false (PVar "context") (EApp (EApp (EVar "fieldOr") (ELit (LString "context"))) (EVar "params"))) (DoLet false false (PVar "diagnostics") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "fieldOr") (ELit (LString "diagnostics"))) (EVar "context")) (EVar "asArray")) (EApp (EVar "map") (EVar "toList"))) (EApp (EVar "optionOr") (EListLit)))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "kindAsked") (EVar "context")) (ELit (LString "quickfix"))) (EApp (EApp (EVar "any") (EApp (EApp (EApp (EVar "actionDiagnosticMatches") (EVar "snapshot")) (EApp (EVar "codeText") (EApp (EVar "diagnosticCode") (EVar "pd")))) (EVar "range"))) (EVar "diagnostics"))) (EApp (EApp (EVar "parseDiagnosticActions") (EVar "snapshot")) (EListLit (EVar "pd"))) (EListLit)))))
(DTypeSig false "handleFormatting" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleFormatting" ((PVar "idJson") (PVar "params") (PVar "docs")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (arm (PCon "Some" (PVar "src")) () (EMatch (EApp (EVar "formattingEdits") (EVar "src")) (arm (PList) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EListLit))))) (arm (PVar "edits") () (EMatch (EApp (EVar "pinnedFormatRefusal") (EVar "uri")) (arm (PCon "Some" (PVar "refusal")) () (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32803)))) (EVar "refusal")))) (arm (PCon "None") () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EVar "edits")))))))))))))
(DTypeSig false "pinnedFormatRefusal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pinnedFormatRefusal" ((PVar "uri")) (EMatch (EApp (EVar "pathOfUri") (EVar "uri")) (arm (PCon "Some" (PVar "path")) ((GBool (EApp (EVar "fileExists") (EVar "path")))) (EApp (EVar "pinnedRefusal") (EVar "path"))) (arm PWild () (EVar "None"))))
(DTypeSig false "handleDocumentSymbol" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))
(DFunDef false "handleDocumentSymbol" ((PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "updated")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EBlock (DoLet false false (PTuple (PVar "held") (PVar "syntax")) (EApp (EApp (EVar "docsPrepareResult") (EVar "uri")) (EVar "docs"))) (DoLet false false (PVar "symbols") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsRevision") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "revision")) (EApp (EApp (EVar "$core.andThen") (EVar "syntax")) (ELam ((PVar "prepared")) (EApp (EVar "toOption") (EApp (EApp (EVar "symbolsFromRecovered") (EVar "revision")) (EVar "prepared")))))))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "jArray")) (EVar "symbols")) (EVar "held"))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (DoExpr (EVar "updated"))))
(DTypeSig false "cursorIdentifier" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))))
(DFunDef false "cursorIdentifier" ((PVar "src") (PVar "params")) (ELet false (PVar "index") (EApp (EVar "indexSource") (EVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "sourceCursorIndexed") (EVar "index")) (EVar "params"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "line") (PVar "col")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "identifierAt") (EVar "index")) (EApp (EVar "stringToChars") (EVar "src"))) (EVar "line")) (EVar "col"))) (ELam ((PVar "name")) (EApp (EVar "Some") (ETuple (EVar "line") (EVar "col") (EVar "name")))))))))))
(DTypeSig false "projectRefIndexPrepared" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "DerivedProject") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "RefIndex") (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "PreparedSyntax"))))))))))))
(DFunDef false "projectRefIndexPrepared" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "derived") (PVar "rootFile") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "projectDir") (EApp (EVar "projectDirOf") (EVar "derived"))) (DoLet false false (PTuple (PVar "entryFile") (PVar "readIn")) (EApp (EApp (EVar "lspEntryReadIn") (EVar "stdlibDir")) (EApp (EApp (EVar "OnDisk") (EVar "rootFile")) (EVar "derived")))) (DoLet false false (PVar "rootUri") (EApp (EApp (EVar "openUriOrPath") (EVar "opens")) (EVar "rootFile"))) (DoLet false false (PTuple (PVar "initial") (PVar "rootPrepared")) (EApp (EApp (EVar "docsPrepareResult") (EVar "rootUri")) (EVar "docs"))) (DoLet false false (PVar "current") (EApp (EVar "Ref") (EVar "initial"))) (DoLet false false (PCon "Docs" PWild PWild PWild PWild PWild PWild (PVar "cache")) (EVar "docs")) (DoLet false false (PVar "budget") (EApp (EVar "Ref") (EApp (EApp (EVar "max") (ELit (LInt 0))) (EBinOp "-" (EApp (EApp (EVar "max") (ELit (LInt 1))) (EApp (EVar "syntaxCacheEntryLimit") (EFieldAccess (EVar "cache") "ecSyntax"))) (EMatch (EApp (EApp (EVar "docsResident") (EVar "rootUri")) (EVar "docs")) (arm (PCon "None") () (ELit (LInt 1))) (arm (PCon "Some" PWild) () (ELit (LInt 0)))))))) (DoLet false false (PVar "root") (EApp (EVar "Ref") (EVar "rootPrepared"))) (DoLet false false (PVar "sources") (EApp (EApp (EVar "projectSources") (EApp (EApp (EVar "readIn") (EVar "opens")) (EVar "docs"))) (EVar "projectDir"))) (DoLet false false (PVar "earlier") (EMatch (EFieldAccess (EVar "cache") "ecIndex") (arm (PCon "Some" (PVar "kept")) ((GBool (EBinOp "==" (EFieldAccess (EVar "kept") "kxRoot") (EVar "projectDir")))) (EFieldAccess (EVar "kept") "kxParses")) (arm PWild () (EVar "omEmpty")))) (DoLet false false (PVar "parses") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "room") (EApp (EVar "Ref") (EVar "keptParseLimit"))) (DoLet false true (PVar "parseKept") (ELam ((PVar "src")) (EBlock (DoLet false false (PVar "found") (EMatch (EApp (EApp (EVar "omLookup") (EVar "src")) (EVar "earlier")) (arm (PCon "Some" (PVar "parsed")) () (EApp (EVar "Some") (EVar "parsed"))) (arm (PCon "None") () (EApp (EVar "parseWithPositionsOpt") (EVar "src"))))) (DoExpr (EMatch (EVar "found") (arm (PCon "Some" (PVar "parsed")) ((GBool (EBinOp "<=" (EApp (EVar "stringLength") (EVar "src")) (EUnOp "!" (EVar "room"))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "room")) (EBinOp "-" (EUnOp "!" (EVar "room")) (EApp (EVar "stringLength") (EVar "src"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "parses")) (EApp (EApp (EApp (EVar "omInsert") (EVar "src")) (EVar "parsed")) (EUnOp "!" (EVar "parses"))))))) (arm PWild () (ELit LUnit)))) (DoExpr (EVar "found"))))) (DoLet false false (PVar "parse") (ELam ((PVar "path0") (PVar "src")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EApp (EVar "bufferPath") (EVar "rootFile")) (EVar "entryFile")) (EVar "path0"))) (DoLet false false (PVar "uri") (EApp (EApp (EVar "openUriOrPath") (EVar "opens")) (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EUnOp "!" (EVar "current"))) (arm (PCon "Some" (PVar "text")) ((GBool (EBinOp "==" (EVar "text") (EVar "src")))) (EBlock (DoLet false false (PVar "before") (EIf (EBinOp "==" (EVar "path") (EVar "rootFile")) (EUnOp "!" (EVar "root")) (EApp (EApp (EVar "docsResident") (EVar "uri")) (EUnOp "!" (EVar "current"))))) (DoLet false false (PVar "prepared") (EMatch (EVar "before") (arm (PCon "None") ((GBool (EBinOp ">" (EUnOp "!" (EVar "budget")) (ELit (LInt 0))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "budget")) (EBinOp "-" (EUnOp "!" (EVar "budget")) (ELit (LInt 1))))) (DoLet false false (PTuple (PVar "updated") (PVar "fresh")) (EApp (EApp (EVar "docsPrepareResult") (EVar "uri")) (EUnOp "!" (EVar "current")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "current")) (EVar "updated"))) (DoExpr (EVar "fresh")))) (arm PWild () (EVar "before")))) (DoExpr (EMatch (EVar "prepared") (arm (PCon "Some" (PVar "value")) () (EMatch (EApp (EVar "snapshotSyntaxSource") (EVar "value")) (arm (PCon "Some" PWild) () (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "lsp.project.parsed_hit")))) (DoExpr (EApp (EVar "structuralParsed") (EVar "value"))))) (arm (PCon "None") () (EApp (EVar "parseKept") (EVar "src"))))) (arm (PCon "None") () (EApp (EVar "parseKept") (EVar "src"))))))) (arm PWild () (EApp (EVar "parseKept") (EVar "src")))))))) (DoExpr (EMatch (EFieldAccess (EVar "cache") "ecIndex") (arm (PCon "Some" (PVar "kept")) ((GBool (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "kept") "kxRoot") (EVar "projectDir")) (EBinOp "==" (EFieldAccess (EVar "kept") "kxSources") (EVar "sources"))))) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "lsp.project.index_hit")))) (DoExpr (ETuple (EFieldAccess (EVar "kept") "kxIndex") (EVar "initial") (EVar "rootPrepared"))))) (arm PWild () (EBlock (DoLet false false (PVar "idx") (EApp (EApp (EApp (EApp (EApp (EVar "buildRefIndexOver") (EVar "parse")) (EVar "projectDir")) (EVar "sources")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (DoLet false false (PVar "built") (ERecordCreate "KeptIndex" ((fa "kxRoot" (EVar "projectDir")) (fa "kxSources" (EVar "sources")) (fa "kxIndex" (EVar "idx")) (fa "kxParses" (EUnOp "!" (EVar "parses")))))) (DoExpr (ETuple (EVar "idx") (EApp (EApp (EVar "docsKeepIndex") (EApp (EVar "Some") (EVar "built"))) (EUnOp "!" (EVar "current"))) (EUnOp "!" (EVar "root"))))))))))
(DTypeSig false "handleDefinition" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))))
(DFunDef false "handleDefinition" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "updated")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectDefinitionPrepared") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "params")) (EVar "docs"))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (DoExpr (EVar "updated"))))
(DTypeSig false "projectDefinitionPrepared" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "Json") (TyCon "Docs")))))))))))
(DFunDef false "projectDefinitionPrepared" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "params") (PVar "docs")) (EMatch (EApp (EApp (EVar "cursorIdentifier") (EVar "src")) (EVar "params")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col") PWild)) () (EMatch (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")) (arm (PCon "NoFile" PWild) () (ETuple (EApp (EApp (EApp (EApp (EVar "definitionResultParsed") (EVar "uri")) (EVar "src")) (EVar "params")) (EApp (EVar "parseWithPositionsOpt") (EVar "src"))) (EVar "docs"))) (arm (PAs "placement" (PCon "OnDisk" (PVar "rootFile") (PVar "derived"))) () (EBlock (DoLet false false (PVar "opens") (EApp (EApp (EVar "openNamesOf") (EVar "uri")) (EVar "docs"))) (DoLet false false (PTuple (PVar "idx") (PVar "updated") (PVar "root")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectRefIndexPrepared") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "derived")) (EVar "rootFile")) (EVar "opens")) (EVar "docs"))) (DoLet false false (PTuple (PVar "entryFile") (PVar "readIn")) (EApp (EApp (EVar "lspEntryReadIn") (EVar "stdlibDir")) (EVar "placement"))) (DoLet false false (PVar "result") (EMatch (EApp (EApp (EApp (EApp (EVar "binderAt") (EVar "idx")) (EVar "entryFile")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EVar "col")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "definitionResultParsed") (EVar "uri")) (EVar "src")) (EVar "params")) (EMatch (EVar "root") (arm (PCon "None") () (EApp (EVar "parseWithPositionsOpt") (EVar "src"))) (arm (PCon "Some" (PVar "prepared")) () (EApp (EApp (EVar "parsedOr") (EVar "src")) (EVar "prepared")))))) (arm (PCon "Some" (PVar "key")) () (EApp (EVar "jArray") (EApp (EApp (EApp (EVar "locationsJson") (EApp (EApp (EVar "readIn") (EVar "opens")) (EVar "updated"))) (EVar "opens")) (EApp (EApp (EVar "sortBy") (EVar "compareUseLoc")) (EApp (EApp (EVar "defsOf") (EVar "idx")) (EVar "key")))))))) (DoExpr (ETuple (EVar "result") (EVar "updated")))))))))
(DTypeSig false "definitionResultParsed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyCon "Json"))))))
(DFunDef false "definitionResultParsed" ((PVar "uri") (PVar "src") (PVar "params") (PVar "parsed")) (EMatch (EApp (EApp (EVar "loneNameAt") (EVar "src")) (EVar "params")) (arm (PCon "Some" (PVar "name")) () (EMatch (EApp (EApp (EApp (EVar "definitionRangeParsed") (EVar "src")) (EVar "name")) (EVar "parsed")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "range")) () (EApp (EVar "jArray") (EListLit (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "range")) (EVar "range"))))))))) (arm (PCon "None") () (EVar "JNull"))))
(DTypeSig false "loneNameAt" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "loneNameAt" ((PVar "src") (PVar "params")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "sourceCursor") (EVar "src")) (EVar "params"))) (ELam ((PVar "cursor")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writtenNameAt") (EApp (EVar "placedIdentifiers") (EVar "src"))) (EVar "cursor"))) (ELam ((PVar "name")) (EIf (EBinOp "||" (EApp (EVar "isSome") (EFieldAccess (EVar "name") "wnQualified")) (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortField"))) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "name") "wnText"))))))))
(DTypeSig false "handleReferences" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))))
(DFunDef false "handleReferences" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "updated")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "referencesResultPrepared") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "params")) (EVar "docs"))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (DoExpr (EVar "updated"))))
(DTypeSig false "referencesResultPrepared" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "Json") (TyCon "Docs")))))))))))
(DFunDef false "referencesResultPrepared" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "params") (PVar "docs")) (EMatch (EApp (EApp (EVar "cursorIdentifier") (EVar "src")) (EVar "params")) (arm (PCon "None") () (ETuple (EApp (EVar "jArray") (EListLit)) (EVar "docs"))) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col") PWild)) () (EMatch (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")) (arm (PCon "NoFile" PWild) () (ETuple (EApp (EVar "jArray") (EListLit)) (EVar "docs"))) (arm (PAs "placement" (PCon "OnDisk" (PVar "rootFile") (PVar "derived"))) () (EBlock (DoLet false false (PVar "opens") (EApp (EApp (EVar "openNamesOf") (EVar "uri")) (EVar "docs"))) (DoLet false false (PTuple (PVar "idx") (PVar "updated") PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectRefIndexPrepared") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "derived")) (EVar "rootFile")) (EVar "opens")) (EVar "docs"))) (DoLet false false (PTuple (PVar "entryFile") (PVar "readIn")) (EApp (EApp (EVar "lspEntryReadIn") (EVar "stdlibDir")) (EVar "placement"))) (DoLet false false (PVar "result") (EMatch (EApp (EApp (EApp (EApp (EVar "binderAt") (EVar "idx")) (EVar "entryFile")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EVar "col")) (arm (PCon "None") () (EApp (EVar "jArray") (EListLit))) (arm (PCon "Some" (PVar "key")) () (EApp (EVar "jArray") (EApp (EApp (EApp (EApp (EApp (EVar "referenceLocations") (EApp (EApp (EVar "readIn") (EVar "opens")) (EVar "updated"))) (EVar "opens")) (EVar "idx")) (EVar "key")) (EApp (EVar "includeDeclarationOf") (EVar "params"))))))) (DoExpr (ETuple (EVar "result") (EVar "updated")))))))))
(DTypeSig false "referenceLocations" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json")))))))))
(DFunDef false "referenceLocations" ((PVar "read") (PVar "opens") (PVar "idx") (PVar "key") (PVar "includeDecl")) (EBlock (DoLet false false (PVar "uses") (EApp (EApp (EVar "usesOf") (EVar "idx")) (EVar "key"))) (DoLet false false (PVar "all") (EIf (EVar "includeDecl") (EBinOp "++" (EApp (EApp (EVar "defsOf") (EVar "idx")) (EVar "key")) (EVar "uses")) (EVar "uses"))) (DoExpr (EApp (EApp (EApp (EVar "locationsJson") (EVar "read")) (EVar "opens")) (EApp (EApp (EVar "sortBy") (EVar "compareUseLoc")) (EVar "all"))))))
(DTypeSig false "compareUseLoc" (TyFun (TyTuple (TyCon "String") (TyCon "Loc")) (TyFun (TyTuple (TyCon "String") (TyCon "Loc")) (TyCon "Ordering"))))
(DFunDef false "compareUseLoc" ((PTuple (PVar "p1") (PCon "Loc" PWild (PVar "sl1") (PVar "sc1") PWild PWild)) (PTuple (PVar "p2") (PCon "Loc" PWild (PVar "sl2") (PVar "sc2") PWild PWild))) (EMatch (EApp (EApp (EVar "compare") (EVar "p1")) (EVar "p2")) (arm (PCon "Lt") () (EVar "Lt")) (arm (PCon "Gt") () (EVar "Gt")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "compare") (EVar "sl1")) (EVar "sl2")) (arm (PCon "Lt") () (EVar "Lt")) (arm (PCon "Gt") () (EVar "Gt")) (arm (PCon "Eq") () (EApp (EApp (EVar "compare") (EVar "sc1")) (EVar "sc2")))))))
(DTypeSig false "sourceForPath" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "sourceForPath" ((PVar "read") (PVar "path")) (EMatch (EApp (EVar "read") (EVar "path")) (arm (PCon "Some" (PVar "src")) () (EApp (EVar "Some") (EVar "src"))) (arm (PCon "None") () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Some") (EVar "src"))) (arm (PCon "Err" PWild) () (EVar "None"))))))
(DTypeSig false "locationsJson" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "locationsJson" (PWild PWild (PList)) (EListLit))
(DFunDef false "locationsJson" ((PVar "read") (PVar "opens") (PCons (PTuple (PVar "path") (PVar "loc")) (PVar "rest"))) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "map") (EVar "indexSource")) (EApp (EApp (EVar "sourceForPath") (EVar "read")) (EVar "path")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "locationsForPath") (EVar "read")) (EVar "opens")) (EVar "path")) (EVar "index")) (EBinOp "::" (ETuple (EVar "path") (EVar "loc")) (EVar "rest"))))))
(DTypeSig false "locationsForPath" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json")))))))))
(DFunDef false "locationsForPath" ((PVar "read") (PVar "opens") (PVar "path") (PVar "index") (PVar "rows")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "uri") (PCons (PTuple (PVar "next") (PVar "loc")) (PVar "rest"))) (EIf (EBinOp "/=" (EVar "next") (EVar "path")) (EApp (EApp (EApp (EVar "locationsJson") (EVar "read")) (EVar "opens")) (EBinOp "::" (ETuple (EVar "next") (EVar "loc")) (EVar "rest"))) (EBlock (DoLet false false (PVar "tail") (EApp (EApp (EVar "go") (EVar "uri")) (EVar "rest"))) (DoExpr (EMatch (EVar "index") (arm (PCon "None") () (EVar "tail")) (arm (PCon "Some" (PVar "idx")) () (EMatch (EApp (EApp (EVar "locToLspRange") (EVar "idx")) (EVar "loc")) (arm (PCon "None") () (EVar "tail")) (arm (PCon "Some" (PVar "range")) () (EBinOp "::" (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "range")) (EVar "range")))) (EVar "tail")))))))))))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "nameOfPath") (EVar "opens")) (EVar "path"))) (EVar "rows"))))
(DTypeSig false "includeDeclarationOf" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "includeDeclarationOf" ((PVar "params")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "context"))) (EVar "params")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "ctx")) () (EMatch (EApp (EApp (EVar "get") (ELit (LString "includeDeclaration"))) (EVar "ctx")) (arm (PCon "Some" (PCon "JBool" (PVar "b"))) () (EVar "b")) (arm PWild () (EVar "True"))))))
(DTypeSig false "handleHighlight" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleHighlight" ((PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EApp (EVar "highlightResult") (EVar "src")) (EApp (EApp (EApp (EVar "docsParsed") (EVar "uri")) (EVar "src")) (EVar "docs"))) (EVar "params"))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
(DTypeSig false "highlightResult" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyFun (TyCon "Json") (TyCon "Json")))))
(DFunDef false "highlightResult" ((PVar "src") (PVar "parsed") (PVar "params")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "sourceCursor") (EVar "src")) (EVar "params")) (EApp (EVar "flatMap") (EApp (EApp (EVar "highlightRanges") (EVar "src")) (EVar "parsed")))) (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "jArray"))))
(DTypeSig false "handleSemanticTokens" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleSemanticTokens" ((PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "JNull"))) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "JNull"))) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EVar "map") (ELam ((PVar "tokens")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "data")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JInt")) (EVar "tokens")))))))) (EMatch (EApp (EApp (EVar "docsPrepared") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PVar "prepared")) () (EMatch (EApp (EVar "snapshotSyntaxSource") (EVar "prepared")) (arm (PCon "Some" PWild) () (EApp (EVar "semanticTokensPrepared") (EVar "prepared"))) (arm (PCon "None") () (EApp (EVar "semanticTokensData") (EVar "src"))))) (arm (PCon "None") () (EApp (EVar "semanticTokensData") (EVar "src")))))))))) (DoExpr (EMatch (EVar "result") (arm (PCon "Ok" (PVar "value")) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "value")))) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "writeMessage") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jsonrpc")) (EApp (EVar "JString") (ELit (LString "2.0")))) (ETuple (ELit (LString "id")) (EVar "idJson")) (ETuple (ELit (LString "error")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "code")) (EApp (EVar "JInt") (EUnOp "-" (ELit (LInt 32603))))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EVar "message"))))))))))))))
(DTypeSig false "lastChangeText" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lastChangeText" ((PCon "JArray" (PVar "arr"))) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 0))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EVar "fieldStr") (ELit (LString "text"))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "lastChangeText" (PWild) (EVar "None"))
(DTypeSig true "fieldOr" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Json"))))
(DFunDef false "fieldOr" ((PVar "key") (PVar "j")) (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))))
(DTypeSig true "fieldStr" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "fieldStr" ((PVar "key") (PVar "j")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (ELam ((PVar "v")) (EApp (EVar "asString") (EVar "v")))))
(DTypeSig true "methodOf" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "methodOf" ((PVar "msg")) (EApp (EApp (EVar "fieldStr") (ELit (LString "method"))) (EVar "msg")))
(DData Public "Step" () ((variant "Step" (ConPos (TyCon "Docs") (TyCon "Bool")))) ())
(DTypeSig false "dispatch" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Step")))))))))
(DFunDef false "dispatch" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion") (PVar "msg") (PVar "docs")) (EMatch (ETuple (EApp (EApp (EVar "get") (ELit (LString "id"))) (EVar "msg")) (EApp (EVar "methodOf") (EVar "msg"))) (arm (PTuple (PCon "Some" (PVar "id")) PWild) () (EApp (EApp (EVar "Step") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleRequest") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "serverVersion")) (EVar "id")) (EVar "msg")) (EVar "docs"))) (EVar "True"))) (arm (PTuple (PCon "None") (PCon "Some" (PLit (LString "exit")))) () (EBlock (DoExpr (EApp (EVar "logLine") (ELit (LString "exit (clean shutdown)")))) (DoExpr (EApp (EApp (EVar "Step") (EVar "docs")) (EVar "False"))))) (arm (PTuple (PCon "None") PWild) () (EApp (EApp (EVar "Step") (EApp (EApp (EApp (EApp (EApp (EVar "handleNotification") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "msg")) (EVar "docs"))) (EVar "True")))))
(DTypeSig false "handleNotification" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "handleNotification" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "msg") (PVar "docs")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (DoExpr (EMatch (EApp (EVar "methodOf") (EVar "msg")) (arm (PCon "Some" (PLit (LString "textDocument/didOpen"))) () (EApp (EApp (EApp (EApp (EApp (EVar "handleDidOpen") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/didChange"))) () (EApp (EApp (EApp (EApp (EApp (EVar "handleDidChange") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/didClose"))) () (EBlock (DoLet false false (PVar "updated") (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))) (arm (PCon "Some" (PVar "uri")) () (EApp (EApp (EApp (EApp (EApp (EVar "handleDidClose") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "docs"))) (arm (PCon "None") () (EVar "docs")))) (DoLet false false (PCon "Docs" (PVar "open") PWild PWild PWild PWild PWild (PVar "cache")) (EVar "updated")) (DoExpr (EApp (EApp (EVar "retainParsed") (EVar "projectParseCache")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "open")))) (DoExpr (EApp (EVar "retainOpenProjectSources") (EVar "updated"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "open")) (EBlock (DoExpr (EApp (EVar "clearSessionSourceOwners") (ELit LUnit))) (DoExpr (EMatch (EFieldAccess (EVar "cache") "ecFiles") (arm (PCon "Some" (PVar "receipts")) () (EApp (EApp (EVar "$setRef") (EVar "receipts")) (EVar "omEmpty"))) (arm (PCon "None") () (ELit LUnit))))) (ELit LUnit))) (DoExpr (EVar "updated")))) (arm PWild () (EVar "docs"))))))
(DTypeSig false "handleRequest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))))
(DFunDef false "handleRequest" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion") (PVar "idJson") (PVar "msg") (PVar "docs")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (DoExpr (EMatch (EApp (EVar "methodOf") (EVar "msg")) (arm (PCon "Some" (PLit (LString "initialize"))) () (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "initializeResultFor") (EVar "serverVersion"))))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/codeAction"))) () (EApp (EApp (EApp (EVar "handleCodeAction") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/formatting"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "handleFormatting") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/documentSymbol"))) () (EApp (EApp (EApp (EVar "handleDocumentSymbol") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/definition"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleDefinition") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/documentHighlight"))) () (EBlock (DoLet false false (PVar "prepared") (EApp (EApp (EVar "preparedFor") (EVar "params")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EVar "handleHighlight") (EVar "idJson")) (EVar "params")) (EVar "prepared"))) (DoExpr (EVar "prepared")))) (arm (PCon "Some" (PLit (LString "textDocument/references"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleReferences") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/hover"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleHover") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/completion"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleCompletion") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/inlayHint"))) () (EBlock (DoLet false false (PVar "prepared") (EApp (EApp (EVar "preparedFor") (EVar "params")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleInlayHint") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "prepared"))) (DoExpr (EVar "prepared")))) (arm (PCon "Some" (PLit (LString "textDocument/semanticTokens/full"))) () (EBlock (DoLet false false (PVar "prepared") (EApp (EApp (EVar "preparedFor") (EVar "params")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EVar "handleSemanticTokens") (EVar "idJson")) (EVar "params")) (EVar "prepared"))) (DoExpr (EVar "prepared")))) (arm (PCon "Some" (PLit (LString "shutdown"))) () (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PVar "meth")) () (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32601)))) (EBinOp "++" (EBinOp "++" (ELit (LString "method not found: ")) (EApp (EVar "$core.display") (EVar "meth"))) (ELit (LString "")))))) (DoExpr (EVar "docs")))) (arm (PCon "None") ((GBool (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "msg"))) (EApp (EVar "isNone") (EApp (EApp (EVar "get") (ELit (LString "error"))) (EVar "msg")))))) (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32600)))) (ELit (LString "invalid request: `method` must be a string"))))) (DoExpr (EVar "docs")))) (arm (PCon "None") () (EVar "docs"))))))
(DTypeSig false "preparedFor" (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyCon "Docs"))))
(DFunDef false "preparedFor" ((PVar "params") (PVar "docs")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "Some" (PVar "uri")) () (EApp (EApp (EVar "docsPrepare") (EVar "uri")) (EVar "docs"))) (arm (PCon "None") () (EVar "docs"))))
(DTypeSig false "serveOnce" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Step"))))))))
(DFunDef false "serveOnce" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion") (PVar "docs")) (EMatch (EApp (EVar "readHeaders") (ELit (LInt 0))) (arm (PCon "None") () (EApp (EApp (EVar "Step") (EVar "docs")) (EVar "False"))) (arm (PCon "Some" (PVar "len")) () (EMatch (EApp (EVar "readExactly") (EVar "len")) (arm (PCon "None") () (EApp (EApp (EVar "Step") (EVar "docs")) (EVar "False"))) (arm (PCon "Some" (PVar "body")) () (EBlock (DoExpr (EApp (EVar "logLine") (EApp (EVar "stringConcat") (EListLit (ELit (LString "recv ")) (EVar "body"))))) (DoExpr (EMatch (EApp (EVar "parse") (EVar "body")) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "logLine") (EBinOp "++" (EBinOp "++" (ELit (LString "  parse-error: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EApp (EVar "requestIdIn") (EVar "body"))) (EUnOp "-" (ELit (LInt 32700)))) (EVar "why")))) (DoExpr (EApp (EApp (EVar "Step") (EVar "docs")) (EVar "True"))))) (arm (PCon "Ok" (PVar "msg")) () (EBlock (DoLet false false (PVar "step") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispatch") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "serverVersion")) (EVar "msg")) (EVar "docs"))) (DoExpr (EApp (EVar "logLine") (ELit (LString "  handled")))) (DoExpr (EVar "step"))))))))))))
(DTypeSig false "serve" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "serve" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion") (PVar "docs0")) (ELetGroup ((lgb "go" (clause ((PVar "docs")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "serveOnce") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "serverVersion")) (EVar "docs")) (arm (PCon "Step" PWild (PCon "False")) () (EVar "unit")) (arm (PCon "Step" (PVar "docs2") (PCon "True")) () (EApp (EVar "go") (EVar "docs2"))))))) (EApp (EVar "go") (EVar "docs0"))))
(DTypeSig true "runServer" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runServer" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion")) (EBlock (DoExpr (EApp (EVar "logLine") (ELit (LString "=== medaka-lsp session start ===")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectParseCache")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "serve") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "serverVersion")) (EApp (EVar "docsWithFiles") (EApp (EVar "Some") (EApp (EVar "Ref") (EVar "omEmpty")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectParseCache")) (EVar "omEmpty"))) (DoExpr (EApp (EVar "clearSessionSourceOwners") (ELit LUnit)))))
(DTypeSig true "unit" (TyCon "Unit"))
(DFunDef false "unit" () (ELit LUnit))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true) (mem "codeText" false))))
(DUse false (UseGroup ("tools" "request_id") ((mem "requestIdIn" false))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "strictDocumentSymbols" false) (mem "symbolsFromRecovered" false) (mem "wholeLineRange" false) (mem "innerDecl" false) (mem "jPosition" false) (mem "jRange" false))))
(DUse false (UseGroup ("tools" "snapshot_syntax") ((mem "PreparedSyntax" false) (mem "parseSnapshotSyntax" false) (mem "prepareSnapshotSyntaxWithCheckedDecls" false) (mem "defaultParseOptions" false) (mem "snapshotSyntaxSource" false))))
(DUse false (UseGroup ("tools" "syntax_cache") ((mem "SyntaxCache" false) (mem "emptySyntaxCache" false) (mem "defaultSyntaxCacheLimits" false) (mem "lookupSyntax" false) (mem "insertSyntax" false) (mem "invalidateSyntax" false) (mem "syntaxCacheEntryLimit" false))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "syntaxStructural" false) (mem "syntaxIndex" false) (mem "syntaxTokens" false) (mem "syntaxTokenSpans" false) (mem "SourceSpan" true))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "parsedDecls" false) (mem "parsedPositions" false))))
(DUse false (UseGroup ("tools" "lsp_diagnostics") ((mem "diagnosticJsonOr" false) (mem "diagnosticWithRange" false) (mem "parseDiagnosticJson" false) (mem "parseDiagnosticActions" false) (mem "snapshotJson" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SourceSnapshot" false) (mem "SourceRevision" true) (mem "SnapshotId" true) (mem "makeSnapshot" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "diagnosticCode" false) (mem "diagnosticLoc" false))))
(DUse false (UseGroup ("driver" "parse_diag_adapter") ((mem "parseDiagnosticToDiag" false))))
(DUse false (UseGroup ("array") ((mem "get" false "arrayGet") (mem "sliceClamped" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "render" false) (mem "parse" false) (mem "get" false) (mem "asString" false) (mem "asInt" false) (mem "asArray" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "FactReceipt" false) (mem "shippedInputs" false) (mem "stdlibModuleParser" false) (mem "seedSessionFacts" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" true) (mem "DiagId" true) (mem "diagIdIsSyntax" false) (mem "eachPlace" false) (mem "Severity" true) (mem "mkDiag" false) (mem "fileFront" false) (mem "FrontOutput" true) (mem "analyzeProjectKeyedSources" false) (mem "SourcesAnalysis" true) (mem "loadErrorDiag" false) (mem "withOverrideNotes" false) (mem "projectEntryAnalysisOr" false) (mem "ProjectLoad" true) (mem "rootsOwnership" false) (mem "checkQuery" false) (mem "GraphId" false) (mem "graphIdSame" false) (mem "stdlibExportsReader" false) (mem "clearProjectPassEntries" false) (mem "internalFrontWalk" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "LoadError" true) (mem "isPreludeFile" false) (mem "stdlibHolds" false) (mem "entryFileFrom" false) (mem "parseCachedLocated" false) (mem "retainParsed" false) (mem "clearLoadedSourceRecords" false) (mem "GraphJudged" false) (mem "judgeGraphFrom" false) (mem "overrideNotesOf" false) (mem "targetSearchRootsOf" false) (mem "loadErrorMessage" false) (mem "EntryTrust" true) (mem "entryTrustFrom" false) (mem "DerivedProject" true) (mem "deriveProject" false) (mem "projectDirOf" false) (mem "projectRootFrom" false) (mem "textEntry" false) (mem "namesPrelude" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageError" false) (mem "faultSites" false) (mem "faultManifests" false) (mem "rootDependent" false) (mem "graphPackages" false) (mem "rootPackageDir" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false) (mem "baseName" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "manifestThere" false))))
(DUse false (UseGroup ("tools" "lsp_actions") ((mem "KeptLint" false) (mem "codeActionKinds" false) (mem "documentActions" false) (mem "kindAsked" false))))
(DUse false (UseGroup ("tools" "lsp_publish") ((mem "Owner" true) (mem "Ledger" false) (mem "emptyLedger" false) (mem "withOwned" false) (mem "homing" false) (mem "closing" false) (mem "publications" false) (mem "readersOf" false) (mem "fileUri" false) (mem "uriLocalPath" false) (mem "uriSpellings" false) (mem "projectOwners" false) (mem "shownTo" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false) (mem "offsetToSourcePosition" false) (mem "offsetToUtf16Position" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "locToLspRange" false) (mem "lspPositionToOffset" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfileIn" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseLocatedResult" false) (mem "parseErrorDiagnostic" false) (mem "parseWithPositionsOpt" false) (mem "positionsDecls" false) (mem "Positions" false) (mem "DeclPos" false) (mem "declPosLine" false) (mem "declPosEndLine" false) (mem "declPosNameLoc" false) (mem "declPosChildLocs" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "fileDriveName" false) (mem "resolveFile" false) (mem "TrustClass" true))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "util") ((mem "utf8Len" false) (mem "startsWith" false) (mem "allList" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("string") ((mem "stripCR" false) (mem "stripPrefix" false) (mem "indexOf" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "compileOrPanic" false) (mem "find" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarStamped" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "corePrivateNames" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" true))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "TypeScope" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" true) (mem "PartialAnalysis" true) (mem "ScopeNames" true) (mem "TcReport" true) (mem "ppPubScheme" false) (mem "pubSchemeIn" false) (mem "publishedEntrySchemes" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "withTargetRefusal" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false) (mem "checkOneReportK" false) (mem "entrySplit" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "BinderKind" true) (mem "FileScopes" false) (mem "bindersNamed" false) (mem "binderOf" false) (mem "buildScopes" false) (mem "isLocalBinder" false))))
(DUse false (UseGroup ("tools" "name_places") ((mem "NamePlace" true) (mem "placeAt" false) (mem "placedIdentifiers" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" true))))
(DUse false (UseGroup ("tools" "refindex") ((mem "ProjectSource" false) (mem "RefIndex" false) (mem "buildRefIndexOver" false) (mem "projectSources" false) (mem "binderAt" false) (mem "usesOf" false) (mem "defsOf" false))))
(DUse false (UseGroup ("list") ((mem "sortBy" false) (mem "take" false) (mem "maximumBy" false) (mem "partition" false) (mem "findMap" false) (mem "reverse" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "fieldName" false) (mem "ifaceMethodName" false) (mem "implMethodName" false) (mem "letBindName" false) (mem "locLine" false) (mem "Decl" true) (mem "ExternDecl" true) (mem "Ty" true) (mem "Loc" true) (mem "Variant" true) (mem "ConPayload" true) (mem "LetBind" true) (mem "UsePath" true))))
(DData Public "Docs" () ((variant "Docs" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Ledger") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kept"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Int") (TyCon "EditorCache")))) ())
(DData Abstract "EditorCache" () ((variant "EditorCache" (ConNamed (field "ecSyntax" (TyCon "SyntaxCache")) (field "ecFiles" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "FactReceipt"))))) (field "ecLint" (TyApp (TyCon "Option") (TyCon "KeptLint"))) (field "ecIndex" (TyApp (TyCon "Option") (TyCon "KeptIndex")))))) ())
(DData Private "KeptIndex" () ((variant "KeptIndex" (ConNamed (field "kxRoot" (TyCon "String")) (field "kxSources" (TyApp (TyCon "List") (TyCon "ProjectSource"))) (field "kxIndex" (TyCon "RefIndex")) (field "kxParses" (TyApp (TyCon "OrdMap") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))))) ())
(DTypeSig false "keptParseLimit" (TyCon "Int"))
(DFunDef false "keptParseLimit" () (ELit (LInt 1048576)))
(DData Abstract "Kept" () ((variant "KeptOne" (ConPos (TyCon "String") (TyCon "HoverEnv"))) (variant "KeptGraph" (ConPos (TyCon "String") (TyCon "GraphId") (TyCon "PartialAnalysis")))) ())
(DTypeSig true "emptyDocs" (TyCon "Docs"))
(DFunDef false "emptyDocs" () (EApp (EVar "docsWithFiles") (EVar "None")))
(DTypeSig false "docsWithFiles" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "FactReceipt")))) (TyCon "Docs")))
(DFunDef false "docsWithFiles" ((PVar "files")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EListLit)) (EVar "emptyLedger")) (EListLit)) (EListLit)) (EListLit)) (ELit (LInt 0))) (ERecordCreate "EditorCache" ((fa "ecSyntax" (EApp (EVar "emptySyntaxCache") (EVar "defaultSyntaxCacheLimits"))) (fa "ecFiles" (EVar "files")) (fa "ecLint" (EVar "None")) (fa "ecIndex" (EVar "None"))))))
(DTypeSig true "docsPut" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyCon "Docs")))))
(DFunDef false "docsPut" ((PVar "uri") (PVar "src") (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EBinOp "::" (ETuple (EVar "uri") (EVar "src")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "xs")))) (EVar "ledger")) (EVar "kept")) (EVar "versions")) (EBinOp "::" (ETuple (EVar "uri") (EVar "next")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "generations")))) (EBinOp "+" (EVar "next") (ELit (LInt 1)))) (ERecordUpdate (EVar "cache") ((fa "ecSyntax" (EApp (EApp (EVar "invalidateSyntax") (EVar "uri")) (EFieldAccess (EVar "cache") "ecSyntax")))))))
(DTypeSig true "mcpDocumentKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "mcpDocumentKey" ((PVar "path")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EApp (EApp (EVar "startsWith") (ELit (LString "./"))) (EVar "path"))) (EApp (EApp (EVar "startsWith") (ELit (LString "../"))) (EVar "path"))) (EVar "path") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "None") () (EBinOp "++" (ELit (LString "./")) (EVar "path"))) (arm (PCon "Some" (PVar "slash")) () (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString ":"))) (EVar "path")) (arm (PCon "Some" (PVar "colon")) () (EIf (EBinOp "<" (EVar "colon") (EVar "slash")) (EBinOp "++" (ELit (LString "./")) (EVar "path")) (EVar "path"))) (arm (PCon "None") () (EVar "path"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "docsKeep" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Kept")) (TyFun (TyCon "Docs") (TyCon "Docs")))))
(DFunDef false "docsKeep" ((PVar "uri") (PVar "k") (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache"))) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "kept"))) (DoLet false false (PVar "kept2") (EMatch (EVar "k") (arm (PCon "Some" (PVar "v")) () (EBinOp "::" (ETuple (EVar "uri") (EVar "v")) (EVar "rest"))) (arm (PCon "None") () (EVar "rest")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "xs")) (EVar "ledger")) (EVar "kept2")) (EVar "versions")) (EVar "generations")) (EVar "next")) (EVar "cache")))))
(DTypeSig false "docsKeepIndex" (TyFun (TyApp (TyCon "Option") (TyCon "KeptIndex")) (TyFun (TyCon "Docs") (TyCon "Docs"))))
(DFunDef false "docsKeepIndex" ((PVar "index") (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "xs")) (EVar "ledger")) (EVar "kept")) (EVar "versions")) (EVar "generations")) (EVar "next")) (ERecordUpdate (EVar "cache") ((fa "ecIndex" (EMethodRef "index"))))))
(DTypeSig false "docsKept" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "Kept")))))
(DFunDef false "docsKept" ((PVar "uri") (PCon "Docs" PWild PWild (PVar "kept") PWild PWild PWild PWild)) (EApp (EApp (EVar "docsLookup") (EVar "uri")) (EVar "kept")))
(DTypeSig false "docsRemove" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "docsRemove" (PWild (PList)) (EListLit))
(DFunDef false "docsRemove" ((PVar "uri") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "uri")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "docsVersion" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "docsVersion" ((PVar "uri") (PCon "Docs" PWild PWild PWild (PVar "versions") PWild PWild PWild)) (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "docsLookup") (EVar "uri")) (EVar "versions"))))
(DTypeSig false "docsSetVersion" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Docs") (TyCon "Docs")))))
(DFunDef false "docsSetVersion" ((PVar "uri") (PVar "version") (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "xs")) (EVar "ledger")) (EVar "kept")) (EBinOp "::" (ETuple (EVar "uri") (EVar "version")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "versions")))) (EVar "generations")) (EVar "next")) (EVar "cache")))
(DTypeSig false "docsSnapshot" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "SourceSnapshot")))))
(DFunDef false "docsSnapshot" ((PVar "uri") (PVar "docs")) (EMatch (EVar "docs") (arm (PCon "Docs" PWild PWild PWild PWild (PVar "generations") PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsLookup") (EVar "uri")) (EVar "generations"))) (ELam ((PVar "generation")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "makeSnapshot") (EVar "uri")) (EApp (EApp (EVar "docsVersion") (EVar "uri")) (EVar "docs"))) (EVar "generation"))) (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))))))))
(DTypeSig false "docsRevision" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "SourceRevision")))))
(DFunDef false "docsRevision" ((PVar "uri") (PAs "docs" (PCon "Docs" PWild PWild PWild PWild (PVar "generations") PWild PWild))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsLookup") (EVar "uri")) (EVar "generations"))) (ELam ((PVar "generation")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "text")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "SourceRevision") (EVar "uri")) (EApp (EApp (EVar "docsVersion") (EVar "uri")) (EVar "docs"))) (EVar "generation")) (EVar "text"))))))))
(DTypeSig false "docsResident" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "PreparedSyntax")))))
(DFunDef false "docsResident" ((PVar "uri") (PAs "docs" (PCon "Docs" PWild PWild PWild PWild PWild PWild (PVar "cache")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsRevision") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "SourceRevision" PWild (PVar "version") (PVar "generation") PWild) () (EApp (EApp (EApp (EApp (EVar "lookupSyntax") (EApp (EApp (EVar "SnapshotId") (EVar "uri")) (EVar "generation"))) (EVar "version")) (EVar "defaultParseOptions")) (EFieldAccess (EVar "cache") "ecSyntax")))))))
(DTypeSig false "docsPrepared" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "PreparedSyntax")))))
(DFunDef false "docsPrepared" ((PVar "uri") (PVar "docs")) (EApp (EApp (EVar "docsResident") (EVar "uri")) (EVar "docs")))
(DTypeSig false "docsPrepare" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyCon "Docs"))))
(DFunDef false "docsPrepare" ((PVar "uri") (PVar "docs")) (EApp (EVar "fst") (EApp (EApp (EVar "docsPrepareResult") (EVar "uri")) (EVar "docs"))))
(DTypeSig false "docsPrepareResult" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyTuple (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "PreparedSyntax"))))))
(DFunDef false "docsPrepareResult" ((PVar "uri") (PAs "docs" (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache")))) (EMatch (ETuple (EApp (EApp (EVar "docsResident") (EVar "uri")) (EVar "docs")) (EApp (EApp (EVar "docsRevision") (EVar "uri")) (EVar "docs"))) (arm (PTuple (PCon "Some" (PVar "prepared")) PWild) () (ETuple (EVar "docs") (EApp (EVar "Some") (EVar "prepared")))) (arm (PTuple PWild (PCon "None")) () (ETuple (EVar "docs") (EVar "None"))) (arm (PTuple (PCon "None") (PCon "Some" (PAs "revision" (PCon "SourceRevision" PWild PWild PWild (PVar "text"))))) () (EBlock (DoLet false false (PVar "prepared") (EMatch (EApp (EApp (EVar "omLookup") (EVar "text")) (EUnOp "!" (EVar "projectParseCache"))) (arm (PCon "Some" (PVar "decls")) () (EApp (EApp (EApp (EVar "prepareSnapshotSyntaxWithCheckedDecls") (EVar "defaultParseOptions")) (EVar "revision")) (EVar "decls"))) (arm (PCon "None") () (EApp (EVar "parseSnapshotSyntax") (EVar "revision"))))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "xs")) (EVar "ledger")) (EVar "kept")) (EVar "versions")) (EVar "generations")) (EVar "next")) (ERecordUpdate (EVar "cache") ((fa "ecSyntax" (EApp (EApp (EApp (EVar "insertSyntax") (EVar "defaultParseOptions")) (EVar "prepared")) (EFieldAccess (EVar "cache") "ecSyntax")))))) (EApp (EVar "Some") (EVar "prepared"))))))))
(DTypeSig true "structuralParsed" (TyFun (TyCon "PreparedSyntax") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))
(DFunDef false "structuralParsed" ((PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "snapshotSyntaxSource") (EVar "prepared"))) (ELam ((PVar "syntax")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "syntaxStructural") (EVar "syntax"))) (ELam ((PVar "parsed")) (EApp (EVar "Some") (ETuple (EApp (EVar "parsedDecls") (EVar "parsed")) (EApp (EVar "parsedPositions") (EVar "parsed")))))))))
(DTypeSig false "docsParsed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))
(DFunDef false "docsParsed" ((PVar "uri") (PVar "src") (PVar "docs")) (EMatch (EApp (EApp (EVar "docsPrepared") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PVar "prepared")) ((GBool (EBinOp "==" (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (EApp (EVar "Some") (EVar "src"))))) (EApp (EApp (EVar "parsedOr") (EVar "src")) (EVar "prepared"))) (arm PWild () (EApp (EVar "parseWithPositionsOpt") (EVar "src")))))
(DTypeSig false "parsedOr" (TyFun (TyCon "String") (TyFun (TyCon "PreparedSyntax") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))))
(DFunDef false "parsedOr" ((PVar "src") (PVar "prepared")) (EMatch (EApp (EVar "snapshotSyntaxSource") (EVar "prepared")) (arm (PCon "Some" PWild) () (EApp (EVar "structuralParsed") (EVar "prepared"))) (arm (PCon "None") () (EApp (EVar "parseWithPositionsOpt") (EVar "src")))))
(DTypeSig false "wholeDocRange" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "wholeDocRange" ((PVar "src")) (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EVar "stringLength") (EVar "src"))) (arm (PCon "Some" (PTuple (PVar "line") PWild)) () (EApp (EApp (EApp (EApp (EVar "jRange") (ELit (LInt 0))) (ELit (LInt 0))) (EVar "line")) (ELit (LInt 0)))) (arm (PCon "None") () (EVar "JNull"))))
(DTypeSig false "diagsToJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "diagsToJson" ((PVar "src") (PVar "diags")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "diagnosticJsonOr") (EMethodRef "index")) (EApp (EVar "wholeDocRange") (EVar "src")))) (EApp (EApp (EDictApp "flatMap") (EVar "eachPlace")) (EVar "diags"))))))
(DTypeSig false "docsGet" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "docsGet" ((PVar "uri") (PCon "Docs" (PVar "xs") PWild PWild PWild PWild PWild PWild)) (EApp (EApp (EVar "docsLookup") (EVar "uri")) (EVar "xs")))
(DTypeSig false "docsLookup" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "docsLookup" (PWild (PList)) (EVar "None"))
(DFunDef false "docsLookup" ((PVar "uri") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "uri")) (EApp (EVar "Some") (EVar "v")) (EIf (EVar "otherwise") (EApp (EApp (EVar "docsLookup") (EVar "uri")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "docsLedger" (TyFun (TyCon "Docs") (TyCon "Ledger")))
(DFunDef false "docsLedger" ((PCon "Docs" PWild (PVar "ledger") PWild PWild PWild PWild PWild)) (EVar "ledger"))
(DTypeSig false "docsSetLedger" (TyFun (TyCon "Ledger") (TyFun (TyCon "Docs") (TyCon "Docs"))))
(DFunDef false "docsSetLedger" ((PVar "ledger") (PCon "Docs" (PVar "xs") PWild (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "xs")) (EVar "ledger")) (EVar "kept")) (EVar "versions")) (EVar "generations")) (EVar "next")) (EVar "cache")))
(DTypeSig false "fullDocRangeFmt" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "fullDocRangeFmt" ((PVar "src")) (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EVar "stringLength") (EVar "src"))) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EApp (EApp (EApp (EApp (EVar "jRange") (ELit (LInt 0))) (ELit (LInt 0))) (EVar "line")) (EVar "col"))) (arm (PCon "None") () (EVar "JNull"))))
(DTypeSig false "formattingEdits" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "formattingEdits" ((PVar "src")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "formatted")) () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (EListLit) (EListLit (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EVar "fullDocRangeFmt") (EVar "src"))) (ETuple (ELit (LString "newText")) (EApp (EVar "JString") (EVar "formatted"))))))))))))
(DTypeSig false "identStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "identStart" ((PVar "arr") (PVar "i")) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (ELit (LInt 0)) (EIf (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "arr"))) (EApp (EApp (EVar "identStart") (EVar "arr")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "identStop" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "identStop" ((PVar "arr") (PVar "len") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "len")) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "arr"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "identifierAt" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "identifierAt" ((PVar "index") (PVar "arr") (PVar "line") (PVar "col")) (EBlock (DoLet false false (PVar "len") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EVar "col"))) (ELam ((PVar "pos")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "pos") (EVar "len")) (EApp (EVar "not") (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "pos")) (EVar "arr"))))) (EVar "None") (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "identStart") (EVar "arr")) (EVar "pos"))) (DoLet false false (PVar "e") (EApp (EApp (EApp (EVar "identStop") (EVar "arr")) (EVar "len")) (EVar "pos"))) (DoExpr (EApp (EVar "Some") (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceClamped") (EVar "s")) (EVar "e")) (EVar "arr"))))))))))))
(DTypeSig false "highlightRanges" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "highlightRanges" ((PVar "src") (PVar "parsed") (PVar "cursor")) (ELet false (PVar "names") (EApp (EVar "writtenNames") (EApp (EVar "placedIdentifiers") (EVar "src"))) (ELet false (PVar "scopes") (EApp (EVar "scopesOf") (EVar "parsed")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "nameCovering") (EVar "names")) (EVar "cursor"))) (ELam ((PVar "here")) (ELet false (PVar "binderOfName") (ELam ((PVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "binderId"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "localBinderAt") (EVar "n"))) (EVar "scopes")))) (ELet false (PVar "binderHere") (EApp (EVar "binderOfName") (EVar "here")) (ELet false (PVar "alike") (ELam ((PVar "n")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "n") "wnText") (EFieldAccess (EVar "here") "wnText")) (EBinOp "==" (EFieldAccess (EVar "n") "wnQualified") (EFieldAccess (EVar "here") "wnQualified"))) (EBinOp "==" (EFieldAccess (EVar "n") "wnSort") (EFieldAccess (EVar "here") "wnSort"))) (EBinOp "==" (EApp (EVar "binderOfName") (EVar "n")) (EVar "binderHere")))) (ELet false (PVar "index") (EApp (EVar "indexSource") (EVar "src")) (EApp (EVar "Some") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "names") (EApp (EMethodRef "filter") (EVar "alike"))) (EApp (EMethodRef "filterMap") (ELam ((PVar "n")) (EApp (EApp (EVar "locToLspRange") (EMethodRef "index")) (EFieldAccess (EVar "n") "wnLoc"))))) (EApp (EMethodRef "map") (ELam ((PVar "range")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EVar "range")))))))))))))))))
(DTypeSig true "documentSymbols" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "documentSymbols" ((PVar "src")) (EApp (EVar "strictDocumentSymbols") (EVar "src")))
(DTypeSig false "declOwnNameMatches" (TyFun (TyCon "Decl") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "declOwnNameMatches" ((PVar "d") (PVar "name")) (EMatch (EApp (EVar "innerDecl") (EVar "d")) (arm (PCon "DTypeSig" PWild (PVar "n") PWild PWild) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true)) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PCon "DLetGroup" PWild (PVar "binds")) () (EApp (EApp (EVar "anyName") (EApp (EApp (EMethodRef "map") (EVar "letBindName")) (EVar "binds"))) (EVar "name"))) (arm (PRec "DData" ((rf "dataName" (PVar "n"))) false) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PRec "DInterface" ((rf "name" (PVar "n"))) true) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PRec "DImpl" () true) () (EVar "False")) (arm (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n"))) false) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PRec "DNewtype" ((rf "newtypeName" (PVar "n"))) false) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PCon "DUse" PWild PWild PWild) () (EVar "False")) (arm (PCon "DProp" PWild (PVar "n") PWild PWild PWild) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PCon "DTest" PWild (PVar "n") PWild PWild) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PCon "DEffect" PWild (PVar "n") PWild PWild PWild PWild) () (EBinOp "==" (EVar "n") (EVar "name"))) (arm (PCon "DAttrib" PWild PWild) () (EVar "False"))))
(DTypeSig false "declChildNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declChildNames" ((PVar "d")) (EMatch (EApp (EVar "innerDecl") (EVar "d")) (arm (PRec "DData" ((rf "dataCtors" (PVar "vs"))) false) () (EApp (EVar "dataChildNames") (EVar "vs"))) (arm (PRec "DNewtype" ((rf "newtypeCtor" (PVar "c"))) false) () (EListLit (EVar "c"))) (arm (PRec "DInterface" ((rf "methods" (PVar "ms"))) true) () (EApp (EApp (EMethodRef "map") (EVar "ifaceMethodName")) (EVar "ms"))) (arm (PRec "DImpl" ((rf "methods" (PVar "ms"))) true) () (EApp (EApp (EMethodRef "map") (EVar "implMethodName")) (EVar "ms"))) (arm (PCon "DLetGroup" PWild (PVar "binds")) () (EApp (EApp (EMethodRef "map") (EVar "letBindName")) (EVar "binds"))) (arm PWild () (EListLit))))
(DTypeSig false "dataChildNames" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dataChildNames" ((PList)) (EListLit))
(DFunDef false "dataChildNames" ((PCons (PCon "Variant" PWild (PCon "ConNamed" (PVar "fs") (PCon "True"))) (PVar "vs"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fieldName")) (EVar "fs")) (EApp (EVar "dataChildNames") (EVar "vs"))))
(DFunDef false "dataChildNames" ((PCons (PCon "Variant" (PVar "vn") PWild) (PVar "vs"))) (EBinOp "::" (EVar "vn") (EApp (EVar "dataChildNames") (EVar "vs"))))
(DTypeSig false "anyName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "anyName" ((PList) PWild) (EVar "False"))
(DFunDef false "anyName" ((PCons (PVar "x") (PVar "xs")) (PVar "name")) (EBinOp "||" (EBinOp "==" (EVar "x") (EVar "name")) (EApp (EApp (EVar "anyName") (EVar "xs")) (EVar "name"))))
(DTypeSig false "indexOfName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "indexOfName" ((PVar "name") (PVar "xs")) (EApp (EApp (EApp (EVar "indexOfNameGo") (EVar "name")) (EVar "xs")) (ELit (LInt 0))))
(DTypeSig false "indexOfNameGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "indexOfNameGo" (PWild (PList) PWild) (EVar "None"))
(DFunDef false "indexOfNameGo" ((PVar "name") (PCons (PVar "x") (PVar "xs")) (PVar "i")) (EIf (EBinOp "==" (EVar "x") (EVar "name")) (EApp (EVar "Some") (EVar "i")) (EApp (EApp (EApp (EVar "indexOfNameGo") (EVar "name")) (EVar "xs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig false "locAtIndex" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "locAtIndex" (PWild (PList)) (EVar "None"))
(DFunDef false "locAtIndex" ((PLit (LInt 0)) (PCons (PVar "l") PWild)) (EVar "l"))
(DFunDef false "locAtIndex" ((PVar "i") (PCons PWild (PVar "ls"))) (EApp (EApp (EVar "locAtIndex") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "ls")))
(DTypeSig false "definitionRangeParsed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyApp (TyCon "Option") (TyCon "Json"))))))
(DFunDef false "definitionRangeParsed" (PWild PWild (PCon "None")) (EVar "None"))
(DFunDef false "definitionRangeParsed" ((PVar "src") (PVar "name") (PCon "Some" (PTuple (PVar "decls") (PVar "positions")))) (EApp (EApp (EApp (EApp (EApp (EVar "defZip") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EVar "stringLength") (EVar "src"))) (EVar "decls")) (EApp (EVar "positionsDecls") (EVar "positions"))) (EVar "name")))
(DTypeSig false "defZip" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "DeclPos")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Json"))))))))
(DFunDef false "defZip" ((PVar "index") (PVar "len") (PVar "xs0") (PVar "xs1") (PVar "name")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "d") (PVar "ds")) (PCons (PVar "p") (PVar "ps"))) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "defZipDeclMatch") (EMethodRef "index")) (EVar "len")) (EVar "d")) (EVar "p")) (EVar "name")) (arm (PCon "Some" (PVar "j")) () (EApp (EVar "Some") (EVar "j"))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps"))))) (clause (PWild PWild) (EVar "None")))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "defZipDeclMatch" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Int") (TyFun (TyCon "Decl") (TyFun (TyCon "DeclPos") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Json"))))))))
(DFunDef false "defZipDeclMatch" ((PVar "index") (PVar "len") (PVar "d") (PVar "p") (PVar "name")) (EIf (EApp (EApp (EVar "declOwnNameMatches") (EVar "d")) (EVar "name")) (EApp (EApp (EApp (EApp (EVar "defZipLocOr") (EMethodRef "index")) (EVar "len")) (EApp (EVar "declPosNameLoc") (EVar "p"))) (EVar "p")) (EIf (EVar "otherwise") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "indexOfName") (EVar "name")) (EApp (EVar "declChildNames") (EVar "d")))) (ELam ((PVar "k")) (EApp (EApp (EApp (EApp (EVar "defZipLocOr") (EMethodRef "index")) (EVar "len")) (EApp (EApp (EVar "locAtIndex") (EVar "k")) (EApp (EVar "declPosChildLocs") (EVar "p")))) (EVar "p")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "defZipLocOr" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "DeclPos") (TyApp (TyCon "Option") (TyCon "Json")))))))
(DFunDef false "defZipLocOr" ((PVar "index") PWild (PCon "Some" (PVar "l")) PWild) (EApp (EApp (EVar "locToLspRange") (EMethodRef "index")) (EVar "l")))
(DFunDef false "defZipLocOr" ((PVar "index") (PVar "len") (PCon "None") (PVar "p")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "wholeLineRange") (EMethodRef "index")) (EVar "len")) (EBinOp "-" (EApp (EVar "declPosLine") (EVar "p")) (ELit (LInt 1)))) (EApp (EVar "declPosEndLine") (EVar "p")))))
(DTypeSig false "docEnv" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "HoverEnv"))))))
(DFunDef false "docEnv" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "docId") (PVar "userRaw")) (EBlock (DoLet false false (PVar "walk") (EApp (EApp (EApp (EVar "internalFrontWalk") (EListLit)) (EVar "runtimeSrc")) (EVar "coreSrc"))) (DoLet false false (PVar "resolved") (EApp (EApp (EApp (EVar "resolveFile") (EVar "walk")) (EApp (EVar "fileDriveName") (EVar "docId"))) (EApp (EApp (EApp (EVar "desugarStamped") (EVar "docId")) (ELit (LString ""))) (EVar "userRaw")))) (DoExpr (EApp (EVar "reportEnv") (EApp (EApp (EApp (EVar "checkOneReportK") (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit))) (EVar "False")) (EVar "resolved"))))))
(DTypeSig false "reportEnv" (TyFun (TyCon "TcReport") (TyCon "HoverEnv")))
(DFunDef false "reportEnv" ((PVar "report")) (EBlock (DoLet false false (PTuple (PVar "preludeSchemes") (PVar "ownSchemes") PWild PWild) (EApp (EVar "entrySplit") (EVar "report"))) (DoExpr (EApp (EApp (EApp (EVar "hoverEnvOf") (EVar "ownSchemes")) (EVar "preludeSchemes")) (EFieldAccess (EVar "report") "trPartial")))))
(DTypeSig false "docEnvFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "HoverEnv"))))))))))
(DFunDef false "docEnvFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "decls") (PVar "docs")) (EMatch (EApp (EApp (EVar "docsKept") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PCon "KeptOne" (PVar "keptSrc") (PVar "env"))) ((GBool (EBinOp "==" (EVar "keptSrc") (EVar "src")))) (EVar "env")) (arm PWild () (EApp (EApp (EApp (EApp (EVar "docEnv") (EVar "runtimeSrc")) (EVar "coreSrc")) (EApp (EApp (EVar "documentId") (EVar "stdlibDir")) (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")))) (EVar "decls")))))
(DTypeSig false "documentId" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "documentId" ((PVar "stdlibDir") (PCon "OnDisk" (PVar "file") PWild)) (EIf (EApp (EApp (EVar "isPreludeFile") (EVar "stdlibDir")) (EVar "file")) (EVar "preludeModuleId") (ELit (LString ""))))
(DFunDef false "documentId" (PWild (PCon "NoFile" PWild)) (ELit (LString "")))
(DData Private "HoverEnv" () ((variant "HoverEnv" (ConNamed (field "heSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "hePrelude" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "heLocals" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme") (TyApp (TyCon "Option") (TyCon "Loc"))))) (field "heSeed" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "heImported" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "heTypeScope" (TyCon "TypeScope")) (field "heNames" (TyFun (TyCon "Unit") (TyCon "ScopeNames")))))) ())
(DTypeSig false "hoverEnvOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyFun (TyCon "PartialAnalysis") (TyCon "HoverEnv")))))
(DFunDef false "hoverEnvOf" ((PVar "schemes") (PVar "prelude") (PVar "pa")) (ERecordCreate "HoverEnv" ((fa "heSchemes" (EVar "schemes")) (fa "hePrelude" (EVar "prelude")) (fa "heLocals" (EFieldAccess (EVar "pa") "paLocals")) (fa "heSeed" (EFieldAccess (EVar "pa") "paSeed")) (fa "heImported" (EFieldAccess (EVar "pa") "paImported")) (fa "heTypeScope" (EFieldAccess (EVar "pa") "paTypeScope")) (fa "heNames" (EFieldAccess (EVar "pa") "paNames")))))
(DTypeSig false "lookupSchemeL" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "lookupSchemeL" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupSchemeL" ((PVar "name") (PCons (PTuple (PVar "n") (PVar "s")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "name") (EVar "n")) (EApp (EVar "Some") (EVar "s")) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupSchemeL") (EVar "name")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "hoverFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "Json") (TyCon "Docs")))))))))))
(DFunDef false "hoverFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "sourceCursor") (EVar "src")) (EVar "params"))) (ELam ((PVar "cursor")) (EApp (EApp (EVar "writtenNameAt") (EApp (EVar "placedIdentifiers") (EVar "src"))) (EVar "cursor"))))) (DoExpr (EMatch (EVar "asked") (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "name")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "env")) () (EBlock (DoLet false false (PVar "prepared") (EApp (EApp (EVar "docsPrepare") (EVar "uri")) (EVar "docs"))) (DoLet false false (PVar "shown") (EMatch (EApp (EApp (EApp (EVar "hoverSchemeAt") (EApp (EVar "scopesOf") (EApp (EApp (EApp (EVar "docsParsed") (EVar "uri")) (EVar "src")) (EVar "prepared")))) (EVar "env")) (EVar "name")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "hit")) () (EApp (EApp (EVar "jHover") (EFieldAccess (EVar "name") "wnText")) (EApp (EVar "displayText") (EApp (EApp (EVar "ppHoverScheme") (EFieldAccess (EVar "env") "heTypeScope")) (EVar "hit"))))))) (DoExpr (ETuple (EVar "shown") (EVar "prepared")))))))))))
(DTypeSig true "typeAtPoint" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))))))
(DFunDef false "typeAtPoint" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "filePath") (PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPoints") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "filePath")) (EVar "src")) (EVar "line")) (EListLit (EVar "col"))) (arm (PList (PVar "answer")) () (EVar "answer")) (arm PWild () (EVar "None"))))
(DTypeSig true "typeAtPoints" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))))))))))
(DFunDef false "typeAtPoints" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "filePath") (PVar "src") (PVar "line") (PVar "cols")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPointsWithIndex") (EApp (EVar "indexSource") (EVar "src"))) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "filePath")) (EVar "src")) (EVar "line")) (EVar "cols")))
(DTypeSig true "typeAtPointsWithIndex" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))))))))))
(DFunDef false "typeAtPointsWithIndex" ((PVar "index") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "filePath") (PVar "src") (PVar "line") (PVar "cols")) (EBlock (DoLet false false (PVar "tokens") (EApp (EVar "placedIdentifiers") (EVar "src"))) (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (ELam ((PVar "col")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "position")) (EApp (EApp (EVar "jPosition") (EVar "line")) (EVar "col"))))) (EApp (EVar "sourceCursorIndexed") (EMethodRef "index"))) (EApp (EDictApp "flatMap") (EApp (EVar "writtenNameAt") (EVar "tokens")))))) (EVar "cols"))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EVar "isNone")) (EVar "names")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "None"))) (EVar "cols")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "mcpDocumentKey") (EVar "filePath"))) (DoLet false false (PVar "docs") (EApp (EApp (EApp (EVar "docsPut") (EVar "key")) (EVar "src")) (EVar "emptyDocs"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "key")) (EVar "src")) (EVar "docs")) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "None"))) (EVar "cols"))) (arm (PCon "Some" (PVar "env")) () (EBlock (DoLet false false (PVar "scopes") (EApp (EVar "scopesOf") (EApp (EVar "parseWithPositionsOpt") (EVar "src")))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EDictApp "flatMap") (ELam ((PVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "hit")) (EApp (EVar "displayText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "name") "wnText"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppHoverScheme") (EFieldAccess (EVar "env") "heTypeScope")) (EVar "hit")))) (ELit (LString "")))))) (EApp (EApp (EApp (EVar "hoverSchemeAt") (EVar "scopes")) (EVar "env")) (EVar "name")))))) (EVar "names"))))))))))))
(DTypeSig false "hoverEnvFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "HoverEnv"))))))))))
(DFunDef false "hoverEnvFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "docs")) (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectEntryEnv") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs"))) (arm (PCon "Ok" (PVar "decls")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "docEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "decls")) (EVar "docs"))))))
(DTypeSig false "projectEntryEnv" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "HoverEnv"))))))))))
(DFunDef false "projectEntryEnv" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "docs")) (EBlock (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EVar "editorProjectLoad") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri"))) (EApp (EApp (EVar "openNamesOf") (EVar "uri")) (EVar "docs"))) (EVar "docs"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "pa")) (EApp (EApp (EApp (EVar "hoverEnvOf") (EApp (EVar "publishedEntrySchemes") (EFieldAccess (EVar "pa") "paSchemes"))) (EListLit)) (EVar "pa")))) (EApp (EApp (EApp (EVar "projectEntryAnalysisOr") (EApp (EVar "stdlibExportsReader") (EApp (EApp (EVar "placedRoots") (EVar "stdlibDir")) (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri"))))) (EApp (EApp (EApp (EVar "keptGraph") (EVar "uri")) (EVar "src")) (EVar "docs"))) (EVar "load"))))))
(DTypeSig false "editorProjectLoad" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Placement") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "ProjectLoad")))))))
(DFunDef false "editorProjectLoad" ((PVar "prelude") (PVar "placement") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "entryFile") (PVar "readIn")) (EApp (EApp (EVar "lspEntryReadIn") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement"))) (DoLet false false (PVar "read") (EApp (EApp (EVar "readIn") (EVar "opens")) (EVar "docs"))) (DoLet false false (PCon "Docs" PWild PWild PWild PWild PWild PWild (PVar "cache")) (EVar "docs")) (DoLet false false (PVar "notice") (ELam ((PVar "msg")) (EApp (EVar "writeMessage") (EApp (EApp (EVar "notificationMsg") (ELit (LString "window/logMessage"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EVar "msg"))))))))) (DoLet false false (PVar "roots") (EMatch (EVar "placement") (arm (PCon "OnDisk" PWild (PVar "derived")) () (EListLit (EApp (EVar "projectDirOf") (EVar "derived")) (EFieldAccess (EVar "prelude") "pnStdlibDir"))) (arm (PCon "NoFile" PWild) () (EListLit (EFieldAccess (EVar "prelude") "pnStdlibDir"))))) (DoLet false false (PVar "ownership") (EApp (EApp (EVar "rootsOwnership") (EVar "entryFile")) (EVar "roots"))) (DoLet false false (PVar "prepare") (ELam ((PVar "receipts") (PVar "mods")) (EBlock (DoLet false false (PTuple (PVar "flat") (PVar "owned")) (EApp (EVar "ownership") (EVar "mods"))) (DoLet false false (PVar "files") (EApp (EApp (EApp (EApp (EApp (EVar "seedSessionFacts") (EVar "receipts")) (EVar "notice")) (EVar "prelude")) (EVar "owned")) (EVar "mods"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EDictApp "flat")) (EVar "owned")) (EVar "files")))))) (DoExpr (ERecordCreate "ProjectLoad" ((fa "plCache" (EVar "projectCache")) (fa "plParseCache" (EVar "projectParseCache")) (fa "plParse" (EApp (EApp (EApp (EVar "stdlibModuleParser") (EVar "True")) (EVar "notice")) (EVar "prelude"))) (fa "plFacts" (EApp (EApp (EMethodRef "map") (EVar "prepare")) (EFieldAccess (EVar "cache") "ecFiles"))) (fa "plOwnership" (EVar "ownership")) (fa "plRead" (EVar "read")) (fa "plEntry" (EVar "entryFile")) (fa "plRoots" (EVar "roots")) (fa "plRuntimeSrc" (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (fa "plCoreSrc" (EFieldAccess (EVar "prelude") "pnCoreSrc")))))))
(DTypeSig false "keptGraph" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyCon "GraphId") (TyApp (TyCon "Option") (TyCon "PartialAnalysis")))))))
(DFunDef false "keptGraph" ((PVar "uri") (PVar "src") (PVar "docs") (PVar "current")) (EMatch (EApp (EApp (EVar "docsKept") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PCon "KeptGraph" (PVar "keptSrc") (PVar "keptId") (PVar "pa"))) () (EIf (EBinOp "&&" (EBinOp "==" (EVar "keptSrc") (EVar "src")) (EApp (EApp (EVar "graphIdSame") (EVar "keptId")) (EVar "current"))) (EApp (EVar "Some") (EVar "pa")) (EVar "None"))) (arm PWild () (EVar "None"))))
(DData Private "HoverHit" () ((variant "EnvHit" (ConPos (TyCon "PubScheme"))) (variant "LocalHit" (ConPos (TyCon "PubScheme"))) (variant "SeedHit" (ConPos (TyCon "PubScheme")))) ())
(DTypeSig false "localSchemes" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))))
(DFunDef false "localSchemes" () (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "s") PWild)) (ETuple (EVar "n") (EVar "s")))))
(DData Private "WrittenName" () ((variant "WrittenName" (ConNamed (field "wnText" (TyCon "String")) (field "wnLoc" (TyCon "Loc")) (field "wnQualified" (TyApp (TyCon "Option") (TyCon "String"))) (field "wnHead" (TyCon "Bool")) (field "wnSort" (TyCon "NameSort"))))) ())
(DData Private "NameSort" () ((variant "SortValue" (ConPos)) (variant "SortConstructor" (ConPos)) (variant "SortType" (ConPos)) (variant "SortField" (ConPos)) (variant "SortQualifier" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NameSort")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SortValue") (PCon "SortValue")) () (EVar "True")) (arm (PTuple (PCon "SortConstructor") (PCon "SortConstructor")) () (EVar "True")) (arm (PTuple (PCon "SortType") (PCon "SortType")) () (EVar "True")) (arm (PTuple (PCon "SortField") (PCon "SortField")) () (EVar "True")) (arm (PTuple (PCon "SortQualifier") (PCon "SortQualifier")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "nameSort" (TyFun (TyCon "Tok") (TyFun (TyCon "NamePlace") (TyCon "NameSort"))))
(DFunDef false "nameSort" ((PVar "tok") (PVar "place")) (EBlock (DoLet false false (PVar "upper") (EApp (EVar "isUpperName") (EFieldAccess (EVar "tok") "tkText"))) (DoExpr (EMatch (EVar "place") (arm PWild ((GBool (EFieldAccess (EVar "tok") "tkQualifier"))) (EVar "SortQualifier")) (arm (POr (PCon "PlaceType") (PCon "PlaceTypeHead")) () (EVar "SortType")) (arm (PCon "PlaceField") () (EVar "SortField")) (arm (PCon "PlaceImport") ((GBool (EVar "upper"))) (EVar "SortType")) (arm PWild ((GBool (EVar "upper"))) (EVar "SortConstructor")) (arm PWild () (EVar "SortValue"))))))
(DTypeSig false "writtenNameAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Tok") (TyCon "NamePlace"))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "WrittenName")))))
(DFunDef false "writtenNameAt" ((PVar "tokens")) (EApp (EVar "nameCovering") (EApp (EVar "writtenNames") (EVar "tokens"))))
(DTypeSig false "nameCovering" (TyFun (TyApp (TyCon "List") (TyCon "WrittenName")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "WrittenName")))))
(DFunDef false "nameCovering" ((PVar "names") (PTuple (PVar "line") (PVar "col"))) (EApp (EApp (EVar "findMap") (ELam ((PVar "name")) (EMatch (EFieldAccess (EVar "name") "wnLoc") (arm (PCon "Loc" PWild (PVar "l") (PVar "c") PWild (PVar "ec")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "l") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EBinOp "<=" (EVar "c") (EVar "col"))) (EBinOp "<" (EVar "col") (EVar "ec"))))) (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))) (EVar "names")))
(DTypeSig false "writtenNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Tok") (TyCon "NamePlace"))) (TyApp (TyCon "List") (TyCon "WrittenName"))))
(DFunDef false "writtenNames" ((PVar "tokens")) (ELetGroup ((lgb "go" (clause (PWild PWild (PVar "names") (PList)) (EApp (EVar "reverse") (EVar "names"))) (clause ((PVar "before") (PVar "above") (PVar "names") (PCons (PTuple (PVar "tok") (PVar "place")) (PVar "rest"))) (EBlock (DoLet false false (PVar "line") (EApp (EVar "locLine") (EFieldAccess (EVar "tok") "tkLoc"))) (DoLet false false (PVar "qualifier") (EIf (EBinOp "&&" (EFieldAccess (EVar "tok") "tkAfterDot") (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkPath"))) (EVar "before") (EVar "None"))) (DoLet false false (PVar "name") (ERecordCreate "WrittenName" ((fa "wnText" (EFieldAccess (EVar "tok") "tkText")) (fa "wnLoc" (EFieldAccess (EVar "tok") "tkLoc")) (fa "wnQualified" (EApp (EApp (EMethodRef "map") (ELam ((PVar "q")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "tok") "tkText"))) (ELit (LString ""))))) (EVar "qualifier"))) (fa "wnHead" (EBinOp "&&" (EBinOp "<" (EVar "above") (EVar "line")) (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkInBrace")))) (fa "wnSort" (EIf (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "tok") "tkAfterDot") (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkPath"))) (EApp (EVar "isNone") (EVar "qualifier"))) (EVar "SortField") (EApp (EApp (EVar "nameSort") (EVar "tok")) (EVar "place"))))))) (DoLet false false (PVar "next") (EIf (EFieldAccess (EVar "tok") "tkQualifier") (EApp (EVar "Some") (EFieldAccess (EVar "tok") "tkText")) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "next")) (EVar "line")) (EBinOp "::" (EVar "name") (EVar "names"))) (EVar "rest"))))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "None")) (ELit (LInt 0))) (EListLit)) (EVar "tokens"))))
(DTypeSig false "isUpperName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isUpperName" ((PVar "name")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "charIsUpper")) (EBinOp "|>" (EApp (EVar "stringToChars") (EVar "name")) (EApp (EVar "arrayGet") (ELit (LInt 0))))))
(DTypeSig false "scopesOf" (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyApp (TyCon "Option") (TyCon "FileScopes"))))
(DFunDef false "scopesOf" () (EApp (EMethodRef "map") (ELam ((PTuple (PVar "decls") PWild)) (EApp (EVar "buildScopes") (EVar "decls")))))
(DTypeSig false "hoverSchemeAt" (TyFun (TyApp (TyCon "Option") (TyCon "FileScopes")) (TyFun (TyCon "HoverEnv") (TyFun (TyCon "WrittenName") (TyApp (TyCon "Option") (TyCon "HoverHit"))))))
(DFunDef false "hoverSchemeAt" ((PVar "scopes") (PVar "env") (PVar "name")) (EMatch (EFieldAccess (EVar "name") "wnQualified") (arm PWild ((GBool (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortField")))) (EVar "None")) (arm PWild ((GBool (EApp (EVar "isUpperName") (EFieldAccess (EVar "name") "wnText")))) (EIf (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortConstructor")) (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EApp (EFieldAccess (EVar "env") "heNames") (ELit LUnit)) "snCtors") (EApp (EVar "lookupSchemeL") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "name") "wnText")) (EFieldAccess (EVar "name") "wnQualified")))) (EApp (EMethodRef "map") (EVar "EnvHit"))) (EVar "None"))) (arm (PCon "Some" (PVar "qualified")) () (EApp (EApp (EVar "globalScheme") (EVar "qualified")) (EVar "env"))) (arm (PCon "None") () (EMatch (EApp (EApp (EDictApp "flatMap") (EApp (EVar "localBinderAt") (EVar "name"))) (EVar "scopes")) (arm (PCon "Some" (PVar "binder")) () (EApp (EApp (EMethodRef "map") (EVar "LocalHit")) (EApp (EApp (EVar "binderScheme") (EVar "binder")) (EFieldAccess (EVar "env") "heLocals")))) (arm (PCon "None") () (EApp (EApp (EVar "globalScheme") (EFieldAccess (EVar "name") "wnText")) (EVar "env")))))))
(DTypeSig false "globalScheme" (TyFun (TyCon "String") (TyFun (TyCon "HoverEnv") (TyApp (TyCon "Option") (TyCon "HoverHit")))))
(DFunDef false "globalScheme" ((PVar "name") (PVar "env")) (EMatch (EApp (EApp (EVar "lookupSchemeL") (EVar "name")) (EBinOp "++" (EFieldAccess (EVar "env") "heSchemes") (EFieldAccess (EVar "env") "hePrelude"))) (arm (PCon "Some" (PVar "p")) () (EApp (EVar "Some") (EApp (EVar "EnvHit") (EVar "p")))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (EVar "SeedHit")) (EApp (EApp (EVar "lookupSchemeL") (EVar "name")) (EFieldAccess (EVar "env") "heSeed"))))))
(DTypeSig false "localBinderAt" (TyFun (TyCon "WrittenName") (TyFun (TyCon "FileScopes") (TyApp (TyCon "Option") (TyCon "Binder")))))
(DFunDef false "localBinderAt" ((PVar "name") (PVar "scopes")) (EMatch (EApp (EApp (EVar "binderOf") (EVar "scopes")) (EFieldAccess (EVar "name") "wnLoc")) (arm (PCon "Some" (PVar "binder")) () (EIf (EBinOp "&&" (EApp (EVar "isLocalBinder") (EVar "binder")) (EBinOp "==" (EFieldAccess (EVar "binder") "binderName") (EFieldAccess (EVar "name") "wnText"))) (EApp (EVar "Some") (EVar "binder")) (EVar "None"))) (arm (PCon "None") () (EIf (EFieldAccess (EVar "name") "wnHead") (EApp (EApp (EVar "clauseBinder") (EVar "name")) (EVar "scopes")) (EVar "None")))))
(DTypeSig false "clauseBinder" (TyFun (TyCon "WrittenName") (TyFun (TyCon "FileScopes") (TyApp (TyCon "Option") (TyCon "Binder")))))
(DFunDef false "clauseBinder" ((PVar "name") (PVar "scopes")) (EBlock (DoLet false false (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) (EFieldAccess (EVar "name") "wnLoc")) (DoLet false true (PVar "above") (ELam ((PVar "b")) (EMatch (EFieldAccess (EVar "b") "binderSpan") (arm (PCon "Loc" PWild (PVar "l") (PVar "c") PWild PWild) () (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BWhere")) (EBinOp "==" (EVar "c") (EVar "col"))) (EBinOp "<" (EVar "l") (EVar "line"))))))) (DoExpr (EApp (EApp (EVar "maximumBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "locLine") (EFieldAccess (EVar "a") "binderSpan"))) (EApp (EVar "locLine") (EFieldAccess (EVar "b") "binderSpan"))))) (EApp (EApp (EMethodRef "filter") (EVar "above")) (EApp (EApp (EVar "bindersNamed") (EVar "scopes")) (EFieldAccess (EVar "name") "wnText")))))))
(DTypeSig false "binderScheme" (TyFun (TyCon "Binder") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "Option") (TyCon "PubScheme")))))
(DFunDef false "binderScheme" ((PVar "binder") (PVar "locals")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "name") (PVar "scheme") (PVar "loc"))) (EMatch (EVar "loc") (arm (PCon "Some" (PVar "at")) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "name") (EFieldAccess (EVar "binder") "binderName")) (EApp (EApp (EVar "sameStart") (EVar "at")) (EFieldAccess (EVar "binder") "binderSpan"))))) (EApp (EVar "Some") (EVar "scheme"))) (arm PWild () (EVar "None"))))) (EVar "locals")))
(DTypeSig false "sameStart" (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Bool"))))
(DFunDef false "sameStart" ((PCon "Loc" PWild (PVar "l1") (PVar "c1") PWild PWild) (PCon "Loc" PWild (PVar "l2") (PVar "c2") PWild PWild)) (EBinOp "&&" (EBinOp "==" (EVar "l1") (EVar "l2")) (EBinOp "==" (EVar "c1") (EVar "c2"))))
(DTypeSig false "ppHoverScheme" (TyFun (TyCon "TypeScope") (TyFun (TyCon "HoverHit") (TyCon "String"))))
(DFunDef false "ppHoverScheme" ((PVar "scope") (PCon "EnvHit" (PVar "p"))) (EApp (EVar "ppPubScheme") (EApp (EApp (EVar "pubSchemeIn") (EVar "scope")) (EVar "p"))))
(DFunDef false "ppHoverScheme" ((PVar "scope") (PCon "LocalHit" (PVar "p"))) (EApp (EVar "ppPubScheme") (EApp (EApp (EVar "pubSchemeIn") (EVar "scope")) (EVar "p"))))
(DFunDef false "ppHoverScheme" ((PVar "scope") (PCon "SeedHit" (PVar "p"))) (EApp (EVar "ppPubScheme") (EApp (EApp (EVar "pubSchemeIn") (EVar "scope")) (EVar "p"))))
(DTypeSig false "jHover" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Json"))))
(DFunDef false "jHover" ((PVar "name") (PVar "ty")) (EBlock (DoLet false false (PVar "value") (EApp (EVar "stringConcat") (EListLit (ELit (LString "```medaka\n")) (EVar "name") (ELit (LString " : ")) (EVar "ty") (ELit (LString "\n```"))))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "contents")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (ELit (LString "markdown")))) (ETuple (ELit (LString "value")) (EApp (EVar "JString") (EVar "value")))))))))))
(DTypeSig false "handleHover" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))))
(DFunDef false "handleHover" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "updated")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "src")) () (EBlock (DoExpr (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "params")) (EVar "docs"))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (DoExpr (EVar "updated"))))
(DTypeSig false "prefixBefore" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "prefixBefore" ((PVar "index") (PVar "src") (PVar "line") (PVar "col")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "src"))) (DoLet false false (PVar "len") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LInt 0))) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PVar "lineStart")) () (EBlock (DoLet false false (PVar "stop") (EBinOp "-" (EBinOp "+" (EVar "lineStart") (EVar "col")) (ELit (LInt 1)))) (DoExpr (EIf (EBinOp "<" (EVar "stop") (EVar "lineStart")) (ELit (LString "")) (EIf (EBinOp ">=" (EVar "stop") (EVar "len")) (ELit (LString "")) (EIf (EApp (EVar "not") (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "stop")) (EVar "arr")))) (ELit (LString "")) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EApp (EVar "prefixStart") (EVar "arr")) (EVar "lineStart")) (EVar "stop"))) (DoExpr (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EBinOp "+" (EVar "stop") (ELit (LInt 1)))) (EVar "src"))))))))))))))
(DTypeSig false "prefixStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "prefixStart" ((PVar "arr") (PVar "lineStart") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "<=" (EVar "i") (EVar "lineStart")) (EVar "lineStart") (EIf (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "arr"))) (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DData Private "Offer" () ((variant "Offer" (ConPos (TyCon "String") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "PubScheme"))))) ())
(DTypeSig false "kindFunction" (TyCon "Int"))
(DFunDef false "kindFunction" () (ELit (LInt 3)))
(DTypeSig false "kindConstructor" (TyCon "Int"))
(DFunDef false "kindConstructor" () (ELit (LInt 4)))
(DTypeSig false "kindType" (TyCon "Int"))
(DFunDef false "kindType" () (ELit (LInt 7)))
(DTypeSig false "kindInterface" (TyCon "Int"))
(DFunDef false "kindInterface" () (ELit (LInt 8)))
(DTypeSig false "kindLabel" (TyCon "Int"))
(DFunDef false "kindLabel" () (ELit (LInt 23)))
(DTypeSig false "filterCompletions" (TyFun (TyCon "TypeScope") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Offer")) (TyApp (TyCon "List") (TyCon "Json"))))))
(DFunDef false "filterCompletions" ((PVar "scope") (PVar "prefix")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PCon "Offer" (PVar "n") (PVar "kind") (PVar "scheme")) (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")))) (EBinOp "::" (EApp (EApp (EApp (EVar "jCompletionItem") (EVar "n")) (EVar "kind")) (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EVar "ppPubScheme") (EApp (EVar "pubSchemeIn") (EVar "scope")))) (EVar "scheme"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen"))) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "omEmpty"))))
(DTypeSig false "jCompletionItem" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Json")))))
(DFunDef false "jCompletionItem" ((PVar "label") (PVar "kind") (PVar "detail")) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "label")) (EApp (EVar "JString") (EVar "label"))) (ETuple (ELit (LString "kind")) (EApp (EVar "JInt") (EVar "kind")))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "d")) (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "d")))))) (EVar "detail")))))
(DTypeSig false "offersAt" (TyFun (TyCon "NamePlace") (TyFun (TyCon "ScopeNames") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "List") (TyCon "Offer"))))))
(DFunDef false "offersAt" ((PVar "place") (PVar "names") (PVar "values")) (ELetGroup ((lgb "valueOffers" (clause () (EApp (EApp (EVar "schemeOffers") (EVar "kindFunction")) (EVar "values"))))) (EMatch (EVar "place") (arm (PCon "PlaceValue") () (EBinOp "++" (EVar "valueOffers") (EApp (EApp (EVar "schemeOffers") (EVar "kindConstructor")) (EFieldAccess (EVar "names") "snCtors")))) (arm (PCon "PlaceImport") () (EVar "valueOffers")) (arm (PCon "PlaceType") () (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "plainOffers") (EVar "kindType")) (EFieldAccess (EVar "names") "snTypes")) (EApp (EApp (EVar "plainOffers") (EVar "kindInterface")) (EFieldAccess (EVar "names") "snIfaces"))) (EApp (EApp (EVar "plainOffers") (EVar "kindLabel")) (EFieldAccess (EVar "names") "snLabels")))) (arm (POr (PCon "PlaceTypeHead") (PCon "PlaceConstructor") (PCon "PlaceField")) () (EListLit)))))
(DTypeSig false "schemeOffers" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "schemeOffers" ((PVar "kind")) (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "scheme"))) (EApp (EApp (EApp (EVar "Offer") (EVar "n")) (EVar "kind")) (EApp (EVar "Some") (EVar "scheme"))))))
(DTypeSig false "plainOffers" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "plainOffers" ((PVar "kind")) (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "Offer") (EVar "n")) (EVar "kind")) (EVar "None")))))
(DTypeSig false "completionFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Json"))))))))))
(DFunDef false "completionFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EVar "sourceCursorIndexed") (EMethodRef "index")) (EVar "params")) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EBlock (DoLet false false (PVar "prefix") (EApp (EApp (EApp (EApp (EVar "prefixBefore") (EMethodRef "index")) (EVar "src")) (EVar "line")) (EVar "col"))) (DoLet false false (PVar "qualifier") (EApp (EApp (EApp (EApp (EVar "qualifierAt") (EMethodRef "index")) (EVar "src")) (EVar "line")) (EVar "col"))) (DoLet false false (PVar "envOf") (EApp (EApp (EApp (EApp (EVar "completionEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri"))) (DoLet false false (PVar "named") (EIf (EBinOp "==" (EVar "prefix") (ELit (LString ""))) (EApp (EApp (EApp (EApp (EVar "withNameAt") (EMethodRef "index")) (EVar "src")) (EVar "line")) (EVar "col")) (EVar "src"))) (DoLet false false (PVar "found") (EMatch (EVar "qualifier") (arm (PCon "Some" PWild) ((GBool (EBinOp "==" (EVar "prefix") (ELit (LString ""))))) (EBlock (DoLet false false (PVar "held") (EUnOp "!" (EVar "projectCache"))) (DoLet false false (PVar "env") (EApp (EApp (EVar "envOf") (EVar "named")) (EApp (EApp (EApp (EVar "docsPut") (EVar "uri")) (EVar "named")) (EVar "docs")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EVar "held"))) (DoExpr (EVar "env")))) (arm PWild () (EApp (EApp (EVar "envOf") (EVar "src")) (EVar "docs"))))) (DoExpr (EMatch (EVar "found") (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PTuple (PVar "env") (PVar "values"))) () (EBlock (DoLet false false (PVar "place") (EApp (EApp (EApp (EVar "namePlaceAt") (EVar "named")) (EVar "line")) (EBinOp "-" (EVar "col") (EApp (EVar "stringLength") (EVar "prefix"))))) (DoLet false false (PVar "offered") (EApp (EApp (EApp (EVar "offersAt") (EVar "place")) (EApp (EFieldAccess (EVar "env") "heNames") (ELit LUnit))) (EVar "values"))) (DoExpr (EApp (EVar "jArray") (EApp (EApp (EApp (EVar "filterCompletions") (EFieldAccess (EVar "env") "heTypeScope")) (EVar "prefix")) (EApp (EApp (EApp (EVar "option") (EVar "offered")) (ELam ((PVar "q")) (EApp (EApp (EVar "qualifiedOffers") (EVar "q")) (EVar "offered")))) (EVar "qualifier"))))))))))) (arm PWild () (EVar "JNull"))))))
(DTypeSig false "namePlaceAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "NamePlace")))))
(DFunDef false "namePlaceAt" ((PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EApp (EVar "indexSource") (EVar "src"))) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EVar "col")) (arm (PCon "None") () (EVar "PlaceValue")) (arm (PCon "Some" (PVar "at")) () (EBlock (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EApp (EApp (EApp (EVar "placeAt") (EVar "at")) (EVar "tokens")) (EVar "offsets")))))))
(DTypeSig false "qualifierAt" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "qualifierAt" ((PVar "index") (PVar "src") (PVar "line") (PVar "col")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EVar "col"))) (ELam ((PVar "stop")) (ELet false (PVar "arr") (EApp (EVar "stringToChars") (EVar "src")) (ELet false (PVar "dot") (EBinOp "-" (EApp (EApp (EVar "identStart") (EVar "arr")) (EVar "stop")) (ELit (LInt 1))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "dot") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "dot")) (EVar "arr")) (ELit (LChar ".")))) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EVar "identStart") (EVar "arr")) (EVar "dot"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EVar "start") (EVar "dot")) (EApp (EVar "charIsUpper") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "start")) (EVar "arr")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EVar "dot")) (EVar "src"))) (EVar "None")))) (EVar "None")))))))
(DTypeSig false "withNameAt" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "withNameAt" ((PVar "index") (PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EVar "col")) (arm (PCon "None") () (EVar "src")) (arm (PCon "Some" (PVar "at")) () (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "at")) (EVar "src")) (ELit (LString "X")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "at")) (EApp (EVar "stringLength") (EVar "src"))) (EVar "src")))))))
(DTypeSig false "qualifiedOffers" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Offer")) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "qualifiedOffers" ((PVar "q")) (EApp (EMethodRef "filterMap") (ELam ((PCon "Offer" (PVar "name") (PVar "kind") (PVar "scheme"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "Offer") (EVar "n")) (EVar "kind")) (EVar "scheme")))) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString ".")))) (EVar "name"))))))
(DTypeSig false "completionEnvFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "HoverEnv") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))))))))))))
(DFunDef false "completionEnvFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "docs")) (ELetGroup ((lgb "private" (clause () (EApp (EVar "corePrivateNames") (EApp (EVar "desugaredPrelude") (EVar "coreSrc"))))) (lgb "offered" (clause ((PVar "imported")) (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "name") PWild)) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "imported")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "private"))))))))) (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "env")) (ETuple (EVar "env") (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "env") "heSchemes") (EApp (EVar "localSchemes") (EFieldAccess (EVar "env") "heLocals"))) (EApp (EApp (EVar "offered") (EFieldAccess (EVar "env") "heImported")) (EFieldAccess (EVar "env") "heSeed")))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectEntryEnv") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "docEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "decls")) (EVar "docs"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "env") (EBinOp "++" (EFieldAccess (EVar "env") "heSchemes") (EApp (EApp (EVar "offered") (EVar "omEmpty")) (EFieldAccess (EVar "env") "hePrelude")))))))))))
(DTypeSig false "handleCompletion" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "handleCompletion" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "src")) () (EBlock (DoExpr (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "completionFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "params")) (EVar "docs"))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
(DTypeSig false "declBindingName" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "declBindingName" ((PVar "d")) (EMatch (EApp (EVar "innerDecl") (EVar "d")) (arm (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) () (EApp (EVar "Some") (EVar "n"))) (arm (PCon "DLetGroup" PWild (PVar "binds")) () (EMatch (EVar "binds") (arm (PCons (PCon "LetBind" (PVar "n") PWild PWild PWild) PWild) () (EApp (EVar "Some") (EVar "n"))) (arm (PList) () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "signedName" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "signedName" ((PVar "d")) (EMatch (EApp (EVar "innerDecl") (EVar "d")) (arm (PCon "DTypeSig" PWild (PVar "n") PWild PWild) () (EApp (EVar "Some") (EVar "n"))) (arm PWild () (EVar "None"))))
(DTypeSig false "columnAfterName" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "columnAfterName" ((PVar "index") (PVar "arr") (PVar "line")) (EBlock (DoLet false false (PVar "len") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LInt 0)))) (ELam ((PVar "lineStart")) (ELet false (PVar "endCol") (EApp (EApp (EApp (EApp (EVar "identRunLen") (EVar "arr")) (EVar "len")) (EVar "lineStart")) (ELit (LInt 0))) (EIf (EBinOp "==" (EVar "endCol") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (EVar "endCol")))))))))
(DTypeSig false "identRunLen" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "identRunLen" ((PVar "arr") (PVar "len") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "len")) (EVar "acc") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\n"))) (EVar "acc") (EIf (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "acc") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "acc") (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "inlayHints" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json"))))))))))
(DFunDef false "inlayHints" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "docs")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "env")) () (EMatch (EApp (EApp (EApp (EVar "docsParsed") (EVar "uri")) (EVar "src")) (EVar "docs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlayZip") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EVar "stringToChars") (EVar "src"))) (EVar "decls")) (EApp (EVar "positionsDecls") (EVar "positions"))) (EFieldAccess (EVar "env") "heTypeScope")) (EApp (EVar "schemesByName") (EFieldAccess (EVar "env") "heSchemes"))))))))
(DTypeSig false "schemesByName" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "OrdMap") (TyCon "PubScheme"))))
(DFunDef false "schemesByName" () (EApp (EApp (EMethodRef "fold") (ELam ((PVar "held") (PTuple (PVar "name") (PVar "scheme"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "held")) (EVar "held") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "scheme")) (EVar "held"))))) (EVar "omEmpty")))
(DTypeSig false "inlayNamePos" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "DeclPos") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "inlayNamePos" ((PVar "index") (PVar "arr") (PVar "p")) (EMatch (EApp (EVar "declPosNameLoc") (EVar "p")) (arm (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "el")) (EVar "ec"))) (ELam ((PVar "off")) (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EVar "off"))))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "col")) (ETuple (EBinOp "-" (EApp (EVar "declPosLine") (EVar "p")) (ELit (LInt 1))) (EVar "col")))) (EApp (EApp (EApp (EVar "columnAfterName") (EMethodRef "index")) (EVar "arr")) (EBinOp "-" (EApp (EVar "declPosLine") (EVar "p")) (ELit (LInt 1))))))))
(DTypeSig false "inlayZip" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "DeclPos")) (TyFun (TyCon "TypeScope") (TyFun (TyApp (TyCon "OrdMap") (TyCon "PubScheme")) (TyApp (TyCon "List") (TyCon "Json")))))))))
(DFunDef false "inlayZip" ((PVar "index") (PVar "arr") (PVar "decls") (PVar "poss") (PVar "scope") (PVar "env")) (ELetGroup ((lgb "signed" (clause () (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (EVar "signedName")) (EVar "decls"))) (EVar "omEmpty")))) (lgb "go" (clause ((PCons (PVar "d") (PVar "ds")) (PCons (PVar "p") (PVar "ps"))) (EMatch (EApp (EVar "declBindingName") (EVar "d")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps"))) (arm (PCon "Some" (PVar "name")) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "signed")) (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "env")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps"))) (arm (PCon "Some" (PVar "sch")) () (EMatch (EApp (EApp (EApp (EVar "inlayNamePos") (EMethodRef "index")) (EVar "arr")) (EVar "p")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps"))) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EBinOp "::" (EApp (EApp (EApp (EVar "jInlayHint") (EVar "line")) (EVar "col")) (EBinOp "++" (EBinOp "++" (ELit (LString ": ")) (EApp (EVar "$core.display") (EApp (EVar "ppPubScheme") (EApp (EApp (EVar "pubSchemeIn") (EVar "scope")) (EVar "sch"))))) (ELit (LString "")))) (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps"))))))))))) (clause (PWild PWild) (EListLit)))) (EApp (EApp (EVar "go") (EVar "decls")) (EVar "poss"))))
(DTypeSig false "jInlayHint" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Json")))))
(DFunDef false "jInlayHint" ((PVar "line") (PVar "col") (PVar "label")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "position")) (EApp (EApp (EVar "jPosition") (EVar "line")) (EVar "col"))) (ETuple (ELit (LString "label")) (EApp (EVar "JString") (EVar "label"))) (ETuple (ELit (LString "paddingLeft")) (EApp (EVar "JBool") (EVar "True"))))))
(DTypeSig false "handleInlayHint" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "handleInlayHint" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "src")) () (EBlock (DoExpr (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")))) (DoExpr (EApp (EVar "jArray") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlayHints") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
(DTypeSig false "sourceCursor" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "sourceCursor" ((PVar "src") (PVar "params")) (EApp (EApp (EVar "sourceCursorIndexed") (EApp (EVar "indexSource") (EVar "src"))) (EVar "params")))
(DTypeSig false "sourceCursorIndexed" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "sourceCursorIndexed" ((PVar "index") (PVar "params")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "position"))) (EVar "params"))) (ELam ((PVar "pos")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lspPositionToOffset") (EMethodRef "index")) (EVar "pos"))) (ELam ((PVar "off")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "line") (PVar "col"))) (ETuple (EBinOp "-" (EVar "line") (ELit (LInt 1))) (EVar "col")))) (EApp (EApp (EVar "offsetToSourcePosition") (EMethodRef "index")) (EVar "off"))))))))
(DTypeSig false "requestUri" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "requestUri" ((PVar "params")) (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))))
(DTypeSig false "logFilePath" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "logFilePath" (PWild) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_LSP_LOG"))) (arm (PCon "Some" (PVar "v")) () (EIf (EBinOp "==" (EVar "v") (ELit (LString ""))) (ELit (LString "/tmp/medaka-lsp.log")) (EVar "v"))) (arm (PCon "None") () (ELit (LString "/tmp/medaka-lsp.log")))))
(DTypeSig false "logLine" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "logLine" ((PVar "s")) (EBlock (DoLet false false (PVar "ts") (EApp (EVar "wallTimeSec") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the log is diagnostic only; a failed append must not take the language server down"))) (EApp (EApp (EVar "appendFile") (EApp (EVar "logFilePath") (ELit LUnit))) (EApp (EVar "stringConcat") (EListLit (EApp (EVar "floatToString") (EVar "ts")) (ELit (LString " ")) (EVar "s") (ELit (LString "\n")))))))))
(DTypeSig false "writeMessage" (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "writeMessage" ((PVar "j")) (EBlock (DoLet false false (PVar "body") (EApp (EVar "render") (EVar "j"))) (DoLet false false (PVar "n") (EApp (EVar "utf8Len") (EVar "body"))) (DoLet false false (PVar "header") (EApp (EVar "stringConcat") (EListLit (ELit (LString "Content-Length: ")) (EApp (EVar "intToString") (EVar "n")) (ELit (LString "\r\n\r\n"))))) (DoExpr (EApp (EVar "putStr") (EVar "header"))) (DoExpr (EApp (EVar "putStr") (EVar "body"))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit)))))
(DTypeSig true "responseMsg" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Json"))))
(DFunDef false "responseMsg" ((PVar "idJson") (PVar "result")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jsonrpc")) (EApp (EVar "JString") (ELit (LString "2.0")))) (ETuple (ELit (LString "id")) (EVar "idJson")) (ETuple (ELit (LString "result")) (EVar "result")))))
(DTypeSig true "errorMsg" (TyFun (TyCon "Json") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Json")))))
(DFunDef false "errorMsg" ((PVar "idJson") (PVar "code") (PVar "message")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jsonrpc")) (EApp (EVar "JString") (ELit (LString "2.0")))) (ETuple (ELit (LString "id")) (EVar "idJson")) (ETuple (ELit (LString "error")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "code")) (EApp (EVar "JInt") (EVar "code"))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EVar "message")))))))))
(DTypeSig false "notificationMsg" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Json"))))
(DFunDef false "notificationMsg" ((PVar "meth") (PVar "params")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jsonrpc")) (EApp (EVar "JString") (ELit (LString "2.0")))) (ETuple (ELit (LString "method")) (EApp (EVar "JString") (EVar "meth"))) (ETuple (ELit (LString "params")) (EVar "params")))))
(DData Public "Headers" () ((variant "Headers" (ConPos (TyCon "Int")))) ())
(DTypeSig false "readHeaders" (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "readHeaders" ((PVar "lenAcc")) (EMatch (EApp (EVar "readLineOpt") (ELit LUnit)) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "raw")) () (EBlock (DoLet false false (PVar "line") (EApp (EVar "stripCR") (EVar "raw"))) (DoExpr (EIf (EBinOp "==" (EVar "line") (ELit (LString ""))) (EApp (EVar "Some") (EVar "lenAcc")) (EBlock (DoLet false false (PVar "lenAcc2") (EApp (EApp (EVar "optionOr") (EVar "lenAcc")) (EApp (EVar "parseContentLength") (EVar "line")))) (DoExpr (EApp (EVar "readHeaders") (EVar "lenAcc2"))))))))))
(DTypeSig false "contentLengthRe" (TyCon "Regex"))
(DFunDef false "contentLengthRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^Content-Length: *([0-9]+)"))))
(DTypeSig false "parseContentLength" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "parseContentLength" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EDictApp "find") (EVar "contentLengthRe")) (EVar "line"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PList (PCon "Some" (PVar "g"))) () (EApp (EVar "Int.parse") (EFieldAccess (EVar "g") "text"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "semanticLegend" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "semanticLegend" () (EListLit (ELit (LString "keyword")) (ELit (LString "class")) (ELit (LString "macro")) (ELit (LString "function")) (ELit (LString "property")) (ELit (LString "string")) (ELit (LString "number")) (ELit (LString "selfParameter"))))
(DTypeSig false "semanticTokensOptions" (TyCon "Json"))
(DFunDef false "semanticTokensOptions" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "legend")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "tokenTypes")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "semanticLegend")))) (ETuple (ELit (LString "tokenModifiers")) (EApp (EVar "jArray") (EListLit)))))) (ETuple (ELit (LString "full")) (EApp (EVar "JBool") (EVar "True"))))))
(DData Private "SMode" () ((variant "MExpr" (ConPos)) (variant "MType" (ConPos)) (variant "MDataHead" (ConPos)) (variant "MDataVariant" (ConPos)) (variant "MDataPayload" (ConPos)) (variant "MIfaceOne" (ConPos)) (variant "MIfaceMany" (ConPos))) ())
(DData Private "SemCtx" () ((variant "SemCtx" (ConPos (TyCon "Int") (TyCon "Bool") (TyCon "SMode")))) ())
(DTypeSig false "isKeywordTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isKeywordTok" ((PCon "TLet")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TRec")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TWith")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TMut")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TIn")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TIf")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TThen")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TElse")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TMatch")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TData")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TInterface")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TDefault")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TImpl")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TImport")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TExport")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TPublic")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TWhere")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TOf")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TRequires")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TDo")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TAs")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TExtern")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TDeriving")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TType")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TNewtype")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TProp")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TTest")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TBench")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TEffect")) (EVar "True"))
(DFunDef false "isKeywordTok" ((PCon "TFunction")) (EVar "True"))
(DFunDef false "isKeywordTok" (PWild) (EVar "False"))
(DTypeSig false "upperRole" (TyFun (TyCon "SMode") (TyCon "Int")))
(DFunDef false "upperRole" ((PCon "MExpr")) (ELit (LInt 2)))
(DFunDef false "upperRole" ((PCon "MDataVariant")) (ELit (LInt 2)))
(DFunDef false "upperRole" (PWild) (ELit (LInt 1)))
(DTypeSig false "roleOf" (TyFun (TyCon "Token") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "SMode") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "roleOf" ((PCon "TUpper" PWild) PWild PWild (PCon "MIfaceOne")) (EApp (EVar "Some") (ELit (LInt 7))))
(DFunDef false "roleOf" ((PCon "TUpper" PWild) PWild PWild (PCon "MIfaceMany")) (EApp (EVar "Some") (ELit (LInt 7))))
(DFunDef false "roleOf" ((PCon "TUpper" PWild) PWild PWild (PVar "mode")) (EApp (EVar "Some") (EApp (EVar "upperRole") (EVar "mode"))))
(DFunDef false "roleOf" ((PCon "TIdent" PWild) (PVar "depth") (PVar "lineStart") PWild) (EIf (EBinOp "&&" (EVar "lineStart") (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EApp (EVar "Some") (ELit (LInt 3))) (EVar "None")))
(DFunDef false "roleOf" ((PCon "TBacktickIdent" PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 3))))
(DFunDef false "roleOf" ((PCon "TString" PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 5))))
(DFunDef false "roleOf" ((PCon "TChar" PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 5))))
(DFunDef false "roleOf" ((PCon "TByte" PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 5))))
(DFunDef false "roleOf" ((PCon "TInterpOpen" PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 5))))
(DFunDef false "roleOf" ((PCon "TInterpMid" PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 5))))
(DFunDef false "roleOf" ((PCon "TInterpEnd" PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 5))))
(DFunDef false "roleOf" ((PCon "TInt" PWild PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 6))))
(DFunDef false "roleOf" ((PCon "TWideInt" PWild PWild PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 6))))
(DFunDef false "roleOf" ((PCon "TFloat" PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 6))))
(DFunDef false "roleOf" ((PCon "TBool" PWild) PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 0))))
(DFunDef false "roleOf" ((PVar "t") PWild PWild PWild) (EIf (EApp (EVar "isKeywordTok") (EVar "t")) (EApp (EVar "Some") (ELit (LInt 0))) (EVar "None")))
(DTypeSig false "nextMode" (TyFun (TyCon "Token") (TyFun (TyCon "SMode") (TyCon "SMode"))))
(DFunDef false "nextMode" ((PCon "TData") PWild) (EVar "MDataHead"))
(DFunDef false "nextMode" ((PCon "TNewtype") PWild) (EVar "MDataHead"))
(DFunDef false "nextMode" ((PCon "TInterface") PWild) (EVar "MIfaceOne"))
(DFunDef false "nextMode" ((PCon "TImpl") PWild) (EVar "MIfaceOne"))
(DFunDef false "nextMode" ((PCon "TRequires") PWild) (EVar "MIfaceMany"))
(DFunDef false "nextMode" ((PCon "TDeriving") PWild) (EVar "MIfaceMany"))
(DFunDef false "nextMode" ((PCon "TExtern") PWild) (EVar "MType"))
(DFunDef false "nextMode" ((PCon "TType") PWild) (EVar "MType"))
(DFunDef false "nextMode" ((PCon "TOf") PWild) (EVar "MType"))
(DFunDef false "nextMode" ((PCon "TWhere") PWild) (EVar "MExpr"))
(DFunDef false "nextMode" ((PCon "TUpper" PWild) (PCon "MIfaceOne")) (EVar "MType"))
(DFunDef false "nextMode" ((PCon "TColon") PWild) (EVar "MType"))
(DFunDef false "nextMode" ((PCon "TEqual") (PCon "MDataHead")) (EVar "MDataVariant"))
(DFunDef false "nextMode" ((PCon "TEqual") PWild) (EVar "MExpr"))
(DFunDef false "nextMode" ((PCon "TPipe") (PCon "MDataVariant")) (EVar "MDataVariant"))
(DFunDef false "nextMode" ((PCon "TPipe") (PCon "MDataPayload")) (EVar "MDataVariant"))
(DFunDef false "nextMode" ((PCon "TUpper" PWild) (PCon "MDataVariant")) (EVar "MDataPayload"))
(DFunDef false "nextMode" (PWild (PVar "mode")) (EVar "mode"))
(DData Public "SemTok" () ((variant "SemTok" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))) ())
(DTypeSig false "classify" (TyFun (TyCon "Token") (TyFun (TyCon "SemCtx") (TyTuple (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "SemCtx")))))
(DFunDef false "classify" ((PCon "TIndent") (PCon "SemCtx" (PVar "depth") (PVar "ls") (PVar "mode"))) (ETuple (EVar "None") (EApp (EApp (EApp (EVar "SemCtx") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "ls")) (EVar "mode"))))
(DFunDef false "classify" ((PCon "TDedent") (PCon "SemCtx" (PVar "depth") (PVar "ls") (PVar "mode"))) (ETuple (EVar "None") (EApp (EApp (EApp (EVar "SemCtx") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "ls")) (EVar "mode"))))
(DFunDef false "classify" ((PCon "TNewline") (PCon "SemCtx" (PVar "depth") PWild (PVar "mode"))) (EBlock (DoLet false false (PVar "mode2") (EIf (EBinOp "<=" (EVar "depth") (ELit (LInt 0))) (EVar "MExpr") (EVar "mode"))) (DoExpr (ETuple (EVar "None") (EApp (EApp (EApp (EVar "SemCtx") (EVar "depth")) (EVar "True")) (EVar "mode2"))))))
(DFunDef false "classify" ((PVar "tok") (PCon "SemCtx" (PVar "depth") (PVar "ls") (PVar "mode"))) (ETuple (EApp (EApp (EApp (EApp (EVar "roleOf") (EVar "tok")) (EVar "depth")) (EVar "ls")) (EVar "mode")) (EApp (EApp (EApp (EVar "SemCtx") (EVar "depth")) (EVar "False")) (EApp (EApp (EVar "nextMode") (EVar "tok")) (EVar "mode")))))
(DTypeSig false "semToksOf" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "SemCtx") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "SemTok"))))))))
(DFunDef false "semToksOf" (PWild (PList) PWild PWild) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "semToksOf" (PWild PWild (PList) PWild) (EApp (EVar "Err") (ELit (LString "semantic token spans ended before the token stream"))))
(DFunDef false "semToksOf" ((PVar "arr") (PCons (PVar "t") (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps")) (PVar "ctx")) (EMatch (EApp (EApp (EVar "classify") (EVar "t")) (EVar "ctx")) (arm (PTuple (PVar "roleOpt") (PVar "ctx2")) () (EMatch (EVar "roleOpt") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "ts")) (EVar "ps")) (EVar "ctx2"))) (arm (PCon "Some" (PVar "ty")) () (EIf (EBinOp ">=" (EVar "s") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "ts")) (EVar "ps")) (EVar "ctx2")) (EMatch (ETuple (EApp (EApp (EVar "offsetToUtf16Position") (EVar "arr")) (EVar "s")) (EApp (EApp (EVar "offsetToUtf16Position") (EVar "arr")) (EVar "e"))) (arm (PTuple (PCon "Some" (PTuple (PVar "sl") (PVar "sc"))) (PCon "Some" (PTuple (PVar "el") (PVar "ec")))) () (EIf (EBinOp "==" (EVar "sl") (EVar "el")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "SemTok") (EVar "sl")) (EVar "sc")) (EBinOp "-" (EVar "ec") (EVar "sc"))) (EVar "ty")) (EVar "$sec$s")))) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "ts")) (EVar "ps")) (EVar "ctx2"))) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "ts")) (EVar "ps")) (EVar "ctx2")))) (arm PWild () (EApp (EVar "Err") (ELit (LString "semantic token endpoint is not a source boundary")))))))))))
(DTypeSig false "encodeSemToks" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "SemTok")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "encodeSemToks" (PWild PWild (PList)) (EListLit))
(DFunDef false "encodeSemToks" ((PVar "prevLine") (PVar "prevChar") (PCons (PCon "SemTok" (PVar "line") (PVar "ch") (PVar "len") (PVar "ty")) (PVar "rest"))) (EBlock (DoLet false false (PVar "dLine") (EBinOp "-" (EVar "line") (EVar "prevLine"))) (DoLet false false (PVar "dChar") (EIf (EBinOp "==" (EVar "dLine") (ELit (LInt 0))) (EBinOp "-" (EVar "ch") (EVar "prevChar")) (EVar "ch"))) (DoExpr (EBinOp "::" (EVar "dLine") (EBinOp "::" (EVar "dChar") (EBinOp "::" (EVar "len") (EBinOp "::" (EVar "ty") (EBinOp "::" (ELit (LInt 0)) (EApp (EApp (EApp (EVar "encodeSemToks") (EVar "line")) (EVar "ch")) (EVar "rest"))))))))))
(DTypeSig false "semanticTokensData" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "semanticTokensData" ((PVar "src")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "indexSource") (EVar "src"))) (DoExpr (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "encodeSemToks") (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "toks")) (EVar "pairs")) (EApp (EApp (EApp (EVar "SemCtx") (ELit (LInt 0))) (EVar "True")) (EVar "MExpr")))))))))
(DTypeSig false "semanticTokensPrepared" (TyFun (TyCon "PreparedSyntax") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "semanticTokensPrepared" ((PVar "prepared")) (EMatch (EApp (EVar "snapshotSyntaxSource") (EVar "prepared")) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "syntax unavailable")))) (arm (PCon "Some" (PVar "syntax")) () (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EMethodRef "map") (ELam ((PCon "SourceSpan" (PVar "a") (PVar "b"))) (ETuple (EVar "a") (EVar "b")))) (EApp (EMethodRef "toList") (EApp (EVar "syntaxTokenSpans") (EVar "syntax"))))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "encodeSemToks") (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EApp (EVar "syntaxIndex") (EVar "syntax"))) (EApp (EMethodRef "toList") (EApp (EVar "syntaxTokens") (EVar "syntax")))) (EVar "pairs")) (EApp (EApp (EApp (EVar "SemCtx") (ELit (LInt 0))) (EVar "True")) (EVar "MExpr")))))))))
(DTypeSig false "initializeResultFor" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "initializeResultFor" ((PVar "serverVersion")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "capabilities")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "textDocumentSync")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "codeActionProvider")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "codeActionKinds")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "codeActionKinds"))))))) (ETuple (ELit (LString "documentFormattingProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "documentSymbolProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "definitionProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "documentHighlightProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "referencesProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "hoverProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "completionProvider")) (EApp (EVar "jObject") (EListLit))) (ETuple (ELit (LString "inlayHintProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "semanticTokensProvider")) (EVar "semanticTokensOptions"))))) (ETuple (ELit (LString "serverInfo")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (ELit (LString "medaka-lsp")))) (ETuple (ELit (LString "version")) (EApp (EVar "JString") (EVar "serverVersion")))))))))
(DTypeSig false "singleDocumentDiagnostics" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "Option") (TyCon "TcReport"))))))))))
(DFunDef false "singleDocumentDiagnostics" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "placement") (PVar "decls")) (EBlock (DoLet false false (PVar "trust") (EApp (EApp (EVar "placedTrust") (EVar "stdlibDir")) (EVar "placement"))) (DoLet false false (PVar "ofStdlib") (EMatch (EVar "placement") (arm (PCon "OnDisk" (PVar "file") PWild) () (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibDir")) (EVar "file"))) (arm (PCon "NoFile" PWild) () (EVar "False")))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fileFront") (EApp (EVar "stdlibExportsReader") (EApp (EApp (EVar "placedRoots") (EVar "stdlibDir")) (EVar "placement")))) (EApp (EApp (EVar "documentId") (EVar "stdlibDir")) (EVar "placement"))) (EVar "ofStdlib")) (EFieldAccess (EVar "trust") "etTrusted")) (EFieldAccess (EVar "trust") "etClass")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "decls"))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EApp (EVar "withTargetRefusal") (EVar "runtimeSrc")) (EVar "coreSrc")) (EApp (EVar "placedName") (EVar "placement"))) (EFieldAccess (EVar "front") "foDriven")) (EFieldAccess (EVar "front") "foDiags"))) (DoExpr (ETuple (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "judged")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EFieldAccess (EVar "front") "foReport"))) (EFieldAccess (EVar "front") "foDriven"))))))
(DTypeSig false "projectCache" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "projectCache" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "projectParseCache" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "projectParseCache" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig false "retainOpenProjectSources" (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyCon "Unit"))))
(DFunDef false "retainOpenProjectSources" ((PCon "Docs" (PVar "xs") PWild PWild PWild PWild PWild PWild)) (EBlock (DoLet false false (PVar "openKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "uri") PWild)) (EApp (EVar "documentKey") (EVar "uri")))) (EVar "xs"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "path") PWild)) (EApp (EApp (EVar "omHasKey") (EApp (EVar "ledgerKey") (EVar "path"))) (EVar "openKeys")))) (EUnOp "!" (EVar "projectCache")))))))
(DTypeSig false "clearSessionSourceOwners" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DFunDef false "clearSessionSourceOwners" ((PLit LUnit)) (EBlock (DoExpr (EApp (EVar "clearLoadedSourceRecords") (ELit LUnit))) (DoExpr (EApp (EVar "clearProjectPassEntries") (ELit LUnit)))))
(DTypeSig false "pathOfUri" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pathOfUri" ((PVar "uri")) (EMatch (EApp (EApp (EMethodRef "filter") (EVar "fileExists")) (EApp (EVar "uriSpellings") (EVar "uri"))) (arm (PCons (PVar "path") PWild) () (EApp (EVar "Some") (EVar "path"))) (arm (PList) () (EApp (EVar "uriLocalPath") (EVar "uri")))))
(DData Private "Placement" () ((variant "OnDisk" (ConPos (TyCon "String") (TyCon "DerivedProject"))) (variant "NoFile" (ConPos (TyCon "String")))) ())
(DTypeSig false "placementOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Placement")))))
(DFunDef false "placementOf" ((PVar "stdlibDir") (PVar "uri")) (EMatch (EApp (EVar "pathOfUri") (EVar "uri")) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "OnDisk") (EVar "path")) (EApp (EApp (EVar "deriveProject") (EVar "stdlibDir")) (EVar "path")))) (arm (PCon "None") () (EApp (EVar "NoFile") (EVar "uri")))))
(DTypeSig false "placedName" (TyFun (TyCon "Placement") (TyCon "String")))
(DFunDef false "placedName" ((PCon "OnDisk" (PVar "path") PWild)) (EVar "path"))
(DFunDef false "placedName" ((PCon "NoFile" (PVar "uri"))) (EVar "uri"))
(DTypeSig false "placedTrust" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyEffect ("IO") None (TyCon "EntryTrust")))))
(DFunDef false "placedTrust" ((PVar "stdlibDir") (PCon "OnDisk" (PVar "file") (PVar "derived"))) (EApp (EApp (EApp (EVar "entryTrustFrom") (EApp (EVar "projectRootFrom") (EVar "derived"))) (EVar "file")) (EVar "stdlibDir")))
(DFunDef false "placedTrust" (PWild (PCon "NoFile" PWild)) (ERecordCreate "EntryTrust" ((fa "etTrusted" (EVar "False")) (fa "etClass" (EVar "TrustNoFile")))))
(DTypeSig false "placedRoots" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "placedRoots" ((PVar "stdlibDir") (PCon "OnDisk" PWild (PVar "derived"))) (EApp (EApp (EVar "targetSearchRootsOf") (EVar "derived")) (EVar "stdlibDir")))
(DFunDef false "placedRoots" ((PVar "stdlibDir") (PCon "NoFile" PWild)) (EListLit (EVar "stdlibDir")))
(DTypeSig true "uriOfPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "uriOfPath" ((PVar "path")) (EApp (EVar "fileUri") (EVar "path")))
(DTypeSig false "bufferDecls" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "bufferDecls" ((PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "src")) (EUnOp "!" (EVar "projectParseCache"))) (arm (PCon "Some" (PVar "decls")) () (EApp (EVar "Ok") (EVar "decls"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "parsed") (EApp (EVar "parseLocatedResult") (EVar "src"))) (DoExpr (EMatch (EVar "parsed") (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EApp (EApp (EVar "$setRef") (EVar "projectParseCache")) (EApp (EApp (EApp (EVar "omInsert") (EVar "src")) (EVar "decls")) (EUnOp "!" (EVar "projectParseCache"))))) (arm PWild () (ELit LUnit)))) (DoExpr (EVar "parsed"))))))
(DTypeSig false "anyImport" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "anyImport" ((PList)) (EVar "False"))
(DFunDef false "anyImport" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "namesPrelude") (EVar "path"))) (EApp (EVar "anyImport") (EVar "rest"))))
(DFunDef false "anyImport" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "anyImport") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "anyImport" ((PCons PWild (PVar "rest"))) (EApp (EVar "anyImport") (EVar "rest")))
(DData Private "Analysis" () ((variant "Analysis" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Kept"))))) ())
(DTypeSig false "projectAnalysis" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Analysis")))))))))))
(DFunDef false "projectAnalysis" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "placement") (PVar "uri") (PVar "text") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "rootFile") (EApp (EVar "placedName") (EVar "placement"))) (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EVar "editorProjectLoad") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (EVar "placement")) (EVar "opens")) (EVar "docs"))) (DoLet false false (PVar "analysed") (EApp (EApp (EVar "analyzeProjectKeyedSources") (EApp (EVar "stdlibExportsReader") (EApp (EApp (EVar "placedRoots") (EVar "stdlibDir")) (EVar "placement")))) (EApp (EApp (EVar "checkQuery") (EVar "load")) (EVar "stdlibDir")))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EApp (EVar "withTargetRefusal") (EVar "runtimeSrc")) (EVar "coreSrc")) (EFieldAccess (EVar "load") "plEntry")) (EFieldAccess (EVar "analysed") "saDrive")) (EFieldAccess (EVar "analysed") "saDiags"))) (DoLet false false (PVar "named") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "b")) (EFieldAccess (EVar "load") "plEntry")) (ETuple (EVar "rootFile") (EApp (EVar "snd") (EVar "b"))) (EVar "b")))) (EVar "judged"))) (DoLet false false (PTuple (PVar "project") (PVar "files")) (EMatch (EVar "placement") (arm (PCon "OnDisk" PWild (PVar "derived")) () (EBlock (DoLet false false (PVar "projectDir") (EApp (EVar "projectDirOf") (EVar "derived"))) (DoLet false false (PVar "dependency") (EApp (EVar "dependencyPlacement") (EFieldAccess (EVar "analysed") "saJudged"))) (DoExpr (ETuple (EApp (EApp (EVar "graphStatements") (EApp (EVar "canonicalOrSelf") (EVar "projectDir"))) (EFieldAccess (EVar "analysed") "saJudged")) (EApp (EApp (EApp (EVar "withEntryFault") (EVar "rootFile")) (EVar "dependency")) (EVar "named")))))) (arm (PCon "NoFile" PWild) () (ETuple (EListLit) (EVar "named"))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "analysed") "saKeyed")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PTuple (PVar "report") PWild) (PVar "graph")) () (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "report") "trPartial") "paModule") (EFieldAccess (EVar "graph") "giEntry")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KeptGraph") (EVar "text")) (EVar "graph")) (EFieldAccess (EVar "report") "trPartial"))) (EVar "None"))))))) (DoExpr (EApp (EApp (EApp (EVar "Analysis") (EBinOp "++" (EVar "project") (EListLit (ETuple (EApp (EVar "OwnerDoc") (EVar "uri")) (EApp (EApp (EVar "notStatedBy") (EVar "project")) (EVar "files")))))) (EFieldAccess (EVar "analysed") "saSources")) (EVar "kept")))))
(DTypeSig false "notStatedBy" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "notStatedBy" ((PVar "project") (PVar "files")) (EBlock (DoLet false false (PVar "stated") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "snd") (EVar "b"))))) (EVar "project"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "b"))) (EVar "stated"))))) (EVar "files")))))
(DTypeSig false "withEntryFault" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "withEntryFault" ((PVar "entry") (PVar "dependency") (PVar "results")) (EMatch (EApp (EApp (EApp (EVar "packageFaults") (EVar "entry")) (EVar "dependency")) (EVar "results")) (arm (PList) () (EVar "results")) (arm (PVar "faults") () (EBinOp "++" (EVar "results") (EListLit (ETuple (EVar "entry") (EVar "faults")))))))
(DTypeSig false "packageFaults" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "packageFaults" ((PVar "entry") (PVar "dependency") (PVar "results")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "b")) (EVar "entry")) (EListLit) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "atEntry") (EVar "entry")) (EApp (EVar "dependency") (EApp (EVar "fst") (EVar "b"))))) (EApp (EVar "snd") (EVar "b")))))) (EVar "results")))
(DTypeSig false "atEntry" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Diag") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "atEntry" ((PVar "entry") PWild (PCon "Diag" PWild (PCon "Coded" (PCon "RPackageManifest")) (PVar "msg") PWild PWild PWild PWild)) (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RPackageManifest")) (EVar "msg")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "entry")) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0)))))))
(DFunDef false "atEntry" ((PVar "entry") (PCon "True") (PCon "Diag" PWild (PCon "Coded" (PCon "RModuleLoad")) (PVar "msg") PWild PWild PWild PWild)) (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RModuleLoad")) (EVar "msg")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "entry")) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0)))))))
(DFunDef false "atEntry" (PWild PWild PWild) (EListLit))
(DTypeSig false "dependencyPlacement" (TyFun (TyCon "GraphJudged") (TyEffect ("IO") None (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "dependencyPlacement" ((PVar "judged")) (EMatch (EFieldAccess (EVar "judged") "gjResult") (arm (PCon "Err" PWild) () (ELam (PWild) (EVar "False"))) (arm (PCon "Ok" (PTuple PWild (PVar "graph"))) () (EBlock (DoLet false false (PVar "root") (EApp (EVar "canonicalOrSelf") (EApp (EVar "rootPackageDir") (EVar "graph")))) (DoLet false false (PVar "dirs") (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EApp (EVar "graphPackages") (EVar "graph")))) (DoExpr (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "canon") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (DoLet false false (PVar "holding") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "dir")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (EVar "canon")))) (EVar "dirs"))) (DoExpr (EMatch (EApp (EApp (EVar "maximumBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "stringLength") (EVar "a"))) (EApp (EVar "stringLength") (EVar "b"))))) (EVar "holding")) (arm (PCon "Some" (PVar "dir")) () (EBinOp "/=" (EVar "dir") (EVar "root"))) (arm (PCon "None") () (EVar "False")))))))))))
(DTypeSig false "lspEntryReadIn" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))))))))))
(DFunDef false "lspEntryReadIn" ((PVar "stdlibDir") (PCon "OnDisk" (PVar "rootFile") (PVar "derived"))) (EBlock (DoLet false false (PVar "entryFile") (EApp (EApp (EApp (EVar "entryFileFrom") (EFieldAccess (EVar "derived") "dpHome")) (EListLit (EApp (EVar "projectDirOf") (EVar "derived")) (EVar "stdlibDir"))) (EVar "rootFile"))) (DoExpr (ETuple (EVar "entryFile") (ELam ((PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "openReader") (EVar "stdlibDir")) (EVar "opens")) (EVar "docs"))) (DoExpr (ELam ((PVar "path")) (EApp (EVar "read") (EApp (EApp (EApp (EVar "bufferPath") (EVar "rootFile")) (EVar "entryFile")) (EVar "path")))))))))))
(DFunDef false "lspEntryReadIn" ((PVar "stdlibDir") (PCon "NoFile" (PVar "uri"))) (ETuple (EVar "textEntry") (ELam ((PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "openReader") (EVar "stdlibDir")) (EVar "opens")) (EVar "docs"))) (DoExpr (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "textEntry")) (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (EApp (EVar "read") (EVar "path")))))))))
(DTypeSig false "bufferPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "bufferPath" ((PVar "rootFile") (PVar "entryFile") (PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "entryFile")) (EVar "rootFile") (EVar "path")))
(DTypeSig false "selectProfileOf" (TyFun (TyCon "Placement") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "selectProfileOf" ((PCon "OnDisk" PWild (PVar "derived"))) (EApp (EApp (EVar "bestEffort") (ELit (LString "the package graph states the fault the profile could not be read for"))) (EApp (EVar "carryManifestProfileIn") (EVar "derived"))))
(DFunDef false "selectProfileOf" ((PCon "NoFile" PWild)) (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None")))
(DTypeSig false "publishFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))))
(DFunDef false "publishFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "table") (PVar "uri") (PVar "text") (PVar "docs")) (EBlock (DoLet false false (PVar "placement") (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri"))) (DoExpr (EApp (EVar "selectProfileOf") (EVar "placement"))) (DoLet false false (PVar "opens") (EApp (EApp (EVar "ownFirst") (EVar "uri")) (EVar "table"))) (DoLet false false (PCon "Analysis" (PVar "judged") (PVar "sources") (PVar "kept")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyzeDocument") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "placement")) (EVar "uri")) (EVar "text")) (EVar "opens")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "publishJudged") (EApp (EApp (EApp (EVar "docsKeep") (EVar "uri")) (EVar "kept")) (EVar "docs"))) (EVar "opens")) (EVar "uri")) (EVar "sources")) (EVar "judged")))))
(DTypeSig false "graphStatements" (TyFun (TyCon "String") (TyFun (TyCon "GraphJudged") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))))
(DFunDef false "graphStatements" ((PVar "dir") (PVar "judged")) (EBlock (DoLet false false (PVar "reading") (EFieldAccess (EVar "judged") "gjReading")) (DoLet false false (PVar "read") (EApp (EApp (EMethodRef "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (EListLit)))) (EFieldAccess (EVar "reading") "grManifests"))) (DoLet false false (PVar "rootOnly") (ELam ((PVar "err")) (EApp (EApp (EDictApp "elem") (EVar "err")) (EFieldAccess (EVar "reading") "grRootFaults")))) (DoLet false false (PTuple (PVar "notes") (PVar "placed")) (EMatch (EFieldAccess (EVar "judged") "gjResult") (arm (PCon "Ok" (PTuple PWild (PVar "graph"))) () (ETuple (EApp (EApp (EVar "withOverrideNotes") (EApp (EVar "overrideNotesOf") (EVar "graph"))) (EVar "read")) (ELam (PWild) (EListLit)))) (arm (PCon "Err" (PVar "fault")) () (ETuple (EVar "read") (ELam ((PVar "keep")) (EApp (EVar "diagsByManifest") (EApp (EApp (EVar "placedFaults") (EVar "keep")) (EVar "fault")))))))) (DoLet false false (PVar "anyReader") (ELam ((PVar "err")) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "rootOnly") (EVar "err")) (EApp (EVar "rootDependent") (EVar "err")))))) (DoExpr (EListLit (ETuple (EApp (EVar "OwnerProject") (EVar "dir")) (EBinOp "++" (EVar "read") (EApp (EVar "placed") (EVar "anyReader")))) (ETuple (EApp (EVar "OwnerRootGraph") (EVar "dir")) (EBinOp "++" (EVar "notes") (EApp (EVar "placed") (EVar "rootDependent")))) (ETuple (EApp (EVar "OwnerRootKeys") (EVar "dir")) (EBinOp "++" (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "read")) (EApp (EVar "placed") (EVar "rootOnly"))))))))
(DTypeSig false "placedFaults" (TyFun (TyFun (TyCon "PackageError") (TyCon "Bool")) (TyFun (TyCon "LoadError") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))))))
(DFunDef false "placedFaults" ((PVar "keep") (PCon "LoadPackages" (PVar "errs") (PVar "notes"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "err")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "loadErrorMessage") (EApp (EApp (EVar "LoadPackages") (EListLit (EVar "err"))) (EVar "notes")))) (DoExpr (EMatch (EApp (EVar "faultSites") (EVar "err")) (arm (PList) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RPackageManifest")) (EVar "text")) (EVar "None"))))) (EApp (EVar "faultManifests") (EVar "err")))) (arm (PVar "sites") () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "manifest") (PVar "line"))) (ETuple (EVar "manifest") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RPackageManifest")) (EVar "text")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "manifest")) (EVar "line")) (ELit (LInt 0))) (EVar "line")) (ELit (LInt 0)))))))) (EVar "sites")))))))) (EApp (EApp (EMethodRef "filter") (EVar "keep")) (EVar "errs"))))
(DFunDef false "placedFaults" (PWild PWild) (EListLit))
(DTypeSig false "diagsByManifest" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "diagsByManifest" () (EApp (EMethodRef "map") (ELam ((PTuple (PVar "manifest") (PVar "p"))) (ETuple (EVar "manifest") (EListLit (EVar "p"))))))
(DTypeSig false "analyzeDocument" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Analysis")))))))))))
(DFunDef false "analyzeDocument" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "placement") (PVar "uri") (PVar "text") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "own") (ELam ((PVar "ds")) (EListLit (ETuple (EApp (EVar "OwnerDoc") (EVar "uri")) (EListLit (ETuple (EApp (EVar "placedName") (EVar "placement")) (EVar "ds"))))))) (DoExpr (EMatch (EApp (EApp (EVar "parseCachedLocated") (EVar "projectParseCache")) (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PTuple (PVar "project") (PVar "atDoc")) (EApp (EApp (EApp (EVar "graphJudgement") (EVar "stdlibDir")) (EVar "placement")) (EVar "text"))) (DoExpr (EApp (EApp (EApp (EVar "Analysis") (EBinOp "++" (EVar "project") (EApp (EVar "own") (EBinOp "::" (EApp (EApp (EVar "parseDiagnosticToDiag") (ELit (LString ""))) (EApp (EVar "parseErrorDiagnostic") (EVar "e"))) (EVar "atDoc"))))) (EVar "omEmpty")) (EVar "None"))))) (arm (PCon "Ok" (PVar "decls")) () (EIf (EApp (EVar "anyImport") (EVar "decls")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectAnalysis") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "placement")) (EVar "uri")) (EVar "text")) (EVar "opens")) (EVar "docs")) (EBlock (DoExpr (EApp (EApp (EVar "retainParsed") (EVar "projectParseCache")) (EListLit (EVar "text")))) (DoLet false false (PTuple (PVar "diags") (PVar "driven")) (EApp (EApp (EApp (EApp (EApp (EVar "singleDocumentDiagnostics") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "placement")) (EVar "decls"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "$core.andThen") (EVar "driven")) (ELam ((PVar "report")) (ELet false (PVar "driven") (EApp (EVar "fileDriveName") (EApp (EApp (EVar "documentId") (EVar "stdlibDir")) (EVar "placement"))) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "report") "trPartial") "paModule") (EVar "driven")) (EApp (EVar "Some") (EApp (EApp (EVar "KeptOne") (EVar "text")) (EApp (EVar "reportEnv") (EVar "report")))) (EVar "None")))))) (DoLet false false (PTuple (PVar "project") (PVar "atDoc")) (EApp (EApp (EApp (EVar "graphJudgement") (EVar "stdlibDir")) (EVar "placement")) (EVar "text"))) (DoExpr (EApp (EApp (EApp (EVar "Analysis") (EBinOp "++" (EVar "project") (EApp (EVar "own") (EBinOp "++" (EVar "diags") (EVar "atDoc"))))) (EVar "omEmpty")) (EVar "kept"))))))))))
(DTypeSig false "graphJudgement" (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "graphJudgement" (PWild (PCon "NoFile" PWild) PWild) (ETuple (EListLit) (EListLit)))
(DFunDef false "graphJudgement" ((PVar "stdlibDir") (PCon "OnDisk" (PVar "rootFile") (PVar "derived")) (PVar "text")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "canonicalOrSelf") (EApp (EVar "projectDirOf") (EVar "derived")))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EVar "judgeGraphFrom") (EFieldAccess (EVar "derived") "dpHome")) (EApp (EVar "projectRootFrom") (EVar "derived"))) (EApp (EApp (EVar "targetSearchRootsOf") (EVar "derived")) (EVar "stdlibDir"))) (EVar "rootFile"))) (DoLet false false (PVar "atDoc") (EMatch (EFieldAccess (EVar "judged") "gjResult") (arm (PCon "Ok" PWild) () (EListLit)) (arm (PCon "Err" (PVar "fault")) () (EBlock (DoLet false false (PTuple PWild PWild (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "text")) (EVar "rootFile")) (EVar "fault"))) (DoExpr (EApp (EApp (EApp (EVar "atEntry") (EVar "rootFile")) (EVar "False")) (EVar "d"))))))) (DoExpr (ETuple (EApp (EApp (EVar "graphStatements") (EVar "dir")) (EVar "judged")) (EVar "atDoc")))))
(DTypeSig false "projectDirOfJudgement" (TyFun (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "projectDirOfJudgement" ((PTuple (PCon "OwnerProject" (PVar "dir")) PWild)) (EApp (EVar "Some") (EVar "dir")))
(DFunDef false "projectDirOfJudgement" (PWild) (EVar "None"))
(DTypeSig false "leftProject" (TyFun (TyCon "String") (TyFun (TyCon "Ledger") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyCon "Ledger")))))))
(DFunDef false "leftProject" ((PVar "uri") (PVar "ledger") (PVar "judged")) (EMatch (EApp (EApp (EMethodRef "filterMap") (EVar "projectDirOfJudgement")) (EVar "judged")) (arm (PList) () (ETuple (EListLit) (EVar "ledger"))) (arm (PCons (PVar "dir") PWild) () (EBlock (DoLet false false (PTuple (PVar "left") (PVar "homed")) (EApp (EApp (EApp (EVar "homing") (EVar "uri")) (EVar "dir")) (EVar "ledger"))) (DoExpr (EMatch (EVar "left") (arm (PCon "Some" (PVar "prev")) () (EIf (EApp (EVar "manifestThere") (EVar "prev")) (ETuple (EListLit) (EVar "homed")) (ETuple (EApp (EApp (EMethodRef "map") (ELam ((PVar "owner")) (ETuple (EVar "owner") (EListLit)))) (EApp (EVar "projectOwners") (EVar "prev"))) (EVar "homed")))) (arm (PCon "None") () (ETuple (EListLit) (EVar "homed")))))))))
(DTypeSig false "ledgerKey" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ("FileRead") None (TyCon "String"))))
(DFunDef false "ledgerKey" ((PVar "path")) (EMatch (EApp (EVar "canonicalizePath") (EVar "path")) (arm (PCon "Ok" (PVar "real")) () (EVar "real")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "joinPath") (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "path")))) (EApp (EVar "baseName") (EVar "path"))))))
(DTypeSig false "documentKey" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "String"))))
(DFunDef false "documentKey" ((PVar "uri")) (EMatch (EApp (EVar "pathOfUri") (EVar "uri")) (arm (PCon "Some" (PVar "path")) () (EApp (EVar "ledgerKey") (EVar "path"))) (arm (PCon "None") () (EVar "uri"))))
(DTypeSig false "openNames" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "openNames" ((PVar "own") (PVar "xs")) (EApp (EApp (EVar "ownFirst") (EVar "own")) (EApp (EVar "openTable") (EVar "xs"))))
(DTypeSig false "openTable" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "openTable" ((PVar "xs")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "uri") PWild)) (ETuple (EApp (EVar "documentKey") (EVar "uri")) (EVar "uri")))) (EVar "xs")))
(DTypeSig false "ownFirst" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "ownFirst" ((PVar "own") (PVar "table")) (EBlock (DoLet false false (PTuple (PVar "ownNames") (PVar "rest")) (EApp (EApp (EVar "partition") (ELam ((PTuple PWild (PVar "uri"))) (EBinOp "==" (EVar "uri") (EVar "own")))) (EVar "table"))) (DoExpr (EBinOp "++" (EVar "ownNames") (EVar "rest")))))
(DTypeSig false "openNamesOf" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "openNamesOf" ((PVar "own") (PCon "Docs" (PVar "xs") PWild PWild PWild PWild PWild PWild)) (EApp (EApp (EVar "openNames") (EVar "own")) (EVar "xs")))
(DTypeSig false "isSchemeLessKey" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSchemeLessKey" ((PVar "key")) (EBinOp "==" (EApp (EVar "uriLocalPath") (EVar "key")) (EApp (EVar "Some") (EVar "key"))))
(DTypeSig false "nameOfPath" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "String")))))
(DFunDef false "nameOfPath" ((PVar "opens") (PVar "path")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path"))) (EApp (EVar "uriOfPath") (EVar "path")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "openDocumentAt") (EVar "opens")) (EVar "path")) (arm (PTuple PWild (PCon "Some" (PVar "uri"))) () (EIf (EApp (EVar "isSchemeLessKey") (EVar "uri")) (EApp (EVar "uriOfPath") (EVar "uri")) (EVar "uri"))) (arm (PTuple (PVar "key") (PCon "None")) () (EApp (EVar "fileUri") (EVar "key")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "openDocumentAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "openDocumentAt" ((PVar "opens") (PVar "path")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "ledgerKey") (EVar "path"))) (DoExpr (ETuple (EVar "key") (EApp (EApp (EVar "docsLookup") (EVar "key")) (EVar "opens"))))))
(DTypeSig false "openUriOrPath" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "String")))))
(DFunDef false "openUriOrPath" ((PVar "opens") (PVar "path")) (EMatch (EApp (EVar "snd") (EApp (EApp (EVar "openDocumentAt") (EVar "opens")) (EVar "path"))) (arm (PCon "Some" (PVar "uri")) () (EVar "uri")) (arm (PCon "None") () (EApp (EVar "uriOfPath") (EVar "path")))))
(DTypeSig false "openReader" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "openReader" ((PVar "stdlibDir") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "stdlibRoot") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "stdlibDir")))) (ELit (LString "/")))) (DoLet false false (PVar "stdlibOpen") (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "key") PWild)) (EApp (EApp (EVar "startsWith") (EVar "stdlibRoot")) (EVar "key")))) (EVar "opens"))) (DoExpr (ELam ((PVar "path")) (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "stdlibOpen")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/")))) (EVar "path"))) (EVar "None") (EMatch (EApp (EApp (EVar "openDocumentAt") (EVar "opens")) (EVar "path")) (arm (PTuple PWild (PCon "Some" (PVar "uri"))) () (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (arm (PTuple PWild (PCon "None")) () (EVar "None"))))))))
(DTypeSig false "publishJudged" (TyFun (TyCon "Docs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "publishJudged" ((PVar "docs") (PVar "opens") (PVar "uri") (PVar "sources") (PVar "judged")) (EBlock (DoLet false false (PTuple (PVar "gone") (PVar "before")) (EApp (EApp (EApp (EVar "leftProject") (EVar "uri")) (EApp (EVar "docsLedger") (EVar "docs"))) (EVar "judged"))) (DoLet false false (PVar "keyOf") (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "uri")) (EApp (EVar "documentKey") (EVar "uri")) (EApp (EVar "ledgerKey") (EVar "path"))))) (DoLet false false (PVar "located") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "owner") (PVar "files"))) (ETuple (EVar "owner") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") (PVar "ds"))) (ETuple (EVar "path") (EApp (EVar "keyOf") (EVar "path")) (EVar "ds")))) (EVar "files"))))) (EBinOp "++" (EVar "gone") (EVar "judged")))) (DoLet false false (PVar "texts") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple PWild (PVar "files"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "path") (PVar "real") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "real")) (EVar "text")) (EVar "m"))) (arm (PCon "None") () (EVar "m"))))) (EVar "acc")) (EVar "files")))) (EVar "omEmpty")) (EVar "located"))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ledger") (PTuple (PVar "owner") (PVar "files"))) (EApp (EApp (EApp (EVar "withOwned") (EVar "owner")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "real") (PVar "ds"))) (ETuple (EVar "real") (EVar "ds")))) (EVar "files"))) (EVar "ledger")))) (EVar "before")) (EVar "located"))) (DoLet false false (PTuple (PVar "shown") (PVar "published")) (EApp (EApp (EApp (EVar "publications") (EVar "before")) (EVar "after")) (EVar "opens"))) (DoExpr (EApp (EApp (EApp (EVar "publishShown") (EVar "docs")) (EVar "texts")) (EVar "shown"))) (DoExpr (EApp (EApp (EVar "docsSetLedger") (EVar "published")) (EVar "docs")))))
(DTypeSig false "handleDidClose" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "handleDidClose" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "docs")) (EBlock (DoLet false false (PVar "readers") (EApp (EApp (EVar "closeReaders") (EVar "uri")) (EVar "docs"))) (DoLet false false (PVar "closed") (EApp (EApp (EVar "closedDocs") (EVar "uri")) (EVar "docs"))) (DoLet false false (PCon "Docs" (PVar "xs") PWild PWild PWild PWild PWild PWild) (EVar "closed")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyseReaders") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EApp (EVar "openTable") (EVar "xs"))) (EVar "readers")) (EVar "closed")))))
(DTypeSig false "analyseReaders" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))))
(DFunDef false "analyseReaders" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "table") (PVar "readers") (PVar "docs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "reader")) (EMatch (EApp (EApp (EVar "docsGet") (EVar "reader")) (EVar "acc")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "publishFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "table")) (EVar "reader")) (EVar "text")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EVar "docs")) (EVar "readers")))
(DTypeSig false "readersOfFile" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "readersOfFile" ((PVar "uri") (PCon "Docs" (PVar "xs") (PVar "ledger") PWild PWild PWild PWild PWild)) (EBlock (DoLet false false (PVar "key") (EApp (EVar "documentKey") (EVar "uri"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EBinOp "/=" (EApp (EVar "documentKey") (EVar "r")) (EVar "key")))) (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "uri")) (EVar "key")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "xs"))) (EVar "ledger"))))))
(DTypeSig false "closeReaders" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "closeReaders" ((PVar "uri") (PCon "Docs" (PVar "xs") (PVar "ledger") PWild PWild PWild PWild PWild)) (EMatch (EApp (EApp (EVar "docsLookup") (EVar "uri")) (EVar "xs")) (arm (PCon "None") () (EListLit)) (arm (PVar "buffer") () (EBlock (DoLet false false (PVar "unchanged") (EBinOp "&&" (EBinOp "==" (EApp (EVar "diskText") (EVar "uri")) (EVar "buffer")) (EBinOp "==" (EApp (EApp (EVar "readersText") (EVar "uri")) (EVar "xs")) (EApp (EApp (EVar "readersText") (EVar "uri")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "xs")))))) (DoExpr (EIf (EVar "unchanged") (EListLit) (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "uri")) (EApp (EVar "documentKey") (EVar "uri"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "xs"))) (EVar "ledger"))))))))
(DTypeSig false "diskText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "diskText" ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "pathOfUri") (EVar "uri"))) (ELam ((PVar "path")) (EApp (EApp (EVar "sourceForPath") (ELam (PWild) (EVar "None"))) (EVar "path")))))
(DTypeSig false "readersText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "readersText" ((PVar "uri") (PVar "xs")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "documentKey") (EVar "uri"))) (DoLet false false (PVar "buffer") (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "u") (PVar "text"))) (EIf (EBinOp "==" (EApp (EVar "documentKey") (EVar "u")) (EVar "key")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))) (EVar "xs"))) (DoExpr (EMatch (EVar "buffer") (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "diskText") (EVar "uri")))))))
(DTypeSig false "publishEdit" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))))
(DFunDef false "publishEdit" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "text") (PVar "version") (PVar "docs")) (EBlock (DoLet false false (PVar "docs2") (EApp (EApp (EApp (EVar "docsSetVersion") (EVar "uri")) (EVar "version")) (EApp (EApp (EApp (EVar "docsPut") (EVar "uri")) (EVar "text")) (EVar "docs")))) (DoLet false false (PCon "Docs" (PVar "xs") PWild PWild PWild PWild PWild PWild) (EVar "docs2")) (DoLet false false (PCon "Docs" (PVar "before") PWild PWild PWild PWild PWild PWild) (EVar "docs")) (DoLet false false (PVar "table") (EApp (EVar "openTable") (EVar "xs"))) (DoLet false false (PVar "docs3") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "publishFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "table")) (EVar "uri")) (EVar "text")) (EVar "docs2"))) (DoExpr (EMatch (EApp (EApp (EVar "readersOfFile") (EVar "uri")) (EVar "docs3")) (arm (PList) () (EVar "docs3")) (arm (PVar "readers") () (EIf (EBinOp "==" (EApp (EApp (EVar "readersText") (EVar "uri")) (EVar "before")) (EApp (EVar "Some") (EVar "text"))) (EVar "docs3") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyseReaders") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "table")) (EVar "readers")) (EVar "docs3"))))))))
(DTypeSig false "closedDocs" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))
(DFunDef false "closedDocs" ((PVar "uri") (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache"))) (EBlock (DoLet false false (PVar "open") (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "xs"))) (DoLet false false (PVar "opens") (EApp (EApp (EVar "openNames") (EVar "uri")) (EVar "open"))) (DoLet false false (PTuple (PVar "shown") (PVar "closed")) (EApp (EApp (EApp (EVar "closing") (EVar "uri")) (EVar "opens")) (EVar "ledger"))) (DoLet false false (PVar "docs") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "open")) (EVar "closed")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "kept"))) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "versions"))) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "generations"))) (EVar "next")) (ERecordUpdate (EVar "cache") ((fa "ecSyntax" (EApp (EApp (EVar "invalidateSyntax") (EVar "uri")) (EFieldAccess (EVar "cache") "ecSyntax"))))))) (DoExpr (EApp (EApp (EApp (EVar "publishShown") (EVar "docs")) (EVar "omEmpty")) (EVar "shown"))) (DoExpr (EVar "docs"))))
(DTypeSig false "publishShown" (TyFun (TyCon "Docs") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "publishShown" ((PVar "docs") (PVar "texts") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "uri") (PVar "ds")) (PVar "rest"))) (EBlock (DoLet false false (PVar "diagnostics") (EMatch (EApp (EApp (EApp (EApp (EVar "shownText") (EVar "docs")) (EVar "texts")) (EVar "uri")) (EVar "ds")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EApp (EVar "shownJson") (EVar "docs")) (EVar "uri")) (EVar "text")) (EVar "ds"))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (EApp (EVar "diagnosticWithRange") (EApp (EApp (EApp (EApp (EVar "jRange") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EDictApp "flatMap") (EVar "eachPlace")) (EVar "ds")))))) (DoLet false false (PVar "params") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EVar "diagnostics")))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "notificationMsg") (ELit (LString "textDocument/publishDiagnostics"))) (EVar "params")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "shownText" (TyFun (TyCon "Docs") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "shownText" ((PVar "docs") (PVar "texts") (PVar "uri") (PVar "ds")) (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EIf (EApp (EMethodRef "isEmpty") (EVar "ds")) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "pathOfUri") (EVar "uri"))) (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "texts")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EApp (EApp (EVar "sourceForPath") (ELam (PWild) (EVar "None"))) (EVar "path"))))))))))
(DTypeSig false "shownJson" (TyFun (TyCon "Docs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "shownJson" ((PVar "docs") (PVar "uri") (PVar "text") (PVar "ds")) (EMatch (EApp (EApp (EVar "docsSnapshot") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PVar "snapshot")) ((GBool (EApp (EApp (EDictApp "any") (EVar "isSyntaxDiag")) (EVar "ds")))) (EMatch (EApp (EVar "parseLocatedResult") (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EApp (EApp (EApp (EVar "parseDiagnosticJson") (EVar "snapshot")) (EApp (EVar "wholeDocRange") (EVar "text"))) (EVar "d")) (EApp (EVar "parseErrorDiagnostic") (EVar "e"))))) (EApp (EApp (EDictApp "flatMap") (EVar "eachPlace")) (EVar "ds")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "diagsToJson") (EVar "text")) (EVar "ds"))))) (arm PWild () (EApp (EApp (EVar "diagsToJson") (EVar "text")) (EVar "ds")))))
(DTypeSig false "isSyntaxDiag" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isSyntaxDiag" ((PCon "Diag" PWild (PVar "code") PWild PWild PWild PWild PWild)) (EApp (EVar "diagIdIsSyntax") (EVar "code")))
(DTypeSig false "handleDidOpen" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "handleDidOpen" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "params") (PVar "docs")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))) (arm (PCon "None") () (EVar "docs")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "text"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))) (arm (PCon "None") () (EVar "docs")) (arm (PCon "Some" (PVar "text")) () (EBlock (DoLet false false (PVar "version") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "version"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "publishEdit") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "text")) (EVar "version")) (EVar "docs")))))))))
(DTypeSig false "handleDidChange" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "handleDidChange" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "params") (PVar "docs")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))) (arm (PCon "None") () (EVar "docs")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EVar "lastChangeText") (EApp (EApp (EVar "fieldOr") (ELit (LString "contentChanges"))) (EVar "params"))) (arm (PCon "None") () (EVar "docs")) (arm (PCon "Some" (PVar "text")) () (EBlock (DoLet false false (PVar "version") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "version"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "publishEdit") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "text")) (EVar "version")) (EVar "docs")))))))))
(DTypeSig false "samePosition" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Bool"))))
(DFunDef false "samePosition" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EVar "a"))) (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EVar "b")))) (EBinOp "==" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EVar "a"))) (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EVar "b"))))) (EBinOp "/=" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EVar "a"))) (EVar "None"))) (EBinOp "/=" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EVar "a"))) (EVar "None"))))
(DTypeSig false "sameRange" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Bool"))))
(DFunDef false "sameRange" ((PVar "a") (PVar "b")) (EBinOp "&&" (EApp (EApp (EVar "samePosition") (EApp (EApp (EVar "fieldOr") (ELit (LString "start"))) (EVar "a"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "start"))) (EVar "b"))) (EApp (EApp (EVar "samePosition") (EApp (EApp (EVar "fieldOr") (ELit (LString "end"))) (EVar "a"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "end"))) (EVar "b")))))
(DTypeSig false "actionDiagnosticMatches" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Bool"))))))
(DFunDef false "actionDiagnosticMatches" ((PVar "snapshot") (PVar "code") (PVar "range") (PVar "diagnostic")) (EBlock (DoLet false false (PVar "expected") (EApp (EVar "snapshotJson") (EVar "snapshot"))) (DoLet false false (PVar "actual") (EApp (EApp (EVar "fieldOr") (ELit (LString "data"))) (EVar "diagnostic"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EVar "actual")) (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EVar "expected"))) (EBinOp "==" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "generation"))) (EVar "actual"))) (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "generation"))) (EVar "expected"))))) (EBinOp "==" (EApp (EApp (EVar "fieldOr") (ELit (LString "code"))) (EVar "diagnostic")) (EApp (EVar "JString") (EVar "code")))) (EApp (EApp (EVar "sameRange") (EApp (EApp (EVar "fieldOr") (ELit (LString "range"))) (EVar "diagnostic"))) (EVar "range"))))))
(DTypeSig false "handleCodeAction" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))
(DFunDef false "handleCodeAction" ((PVar "id") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "actions") (PVar "left")) (EApp (EApp (EVar "codeActionsFor") (EVar "params")) (EVar "docs"))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "id")) (EApp (EVar "jArray") (EVar "actions"))))) (DoExpr (EVar "left"))))
(DTypeSig false "codeActionsFor" (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyCon "Docs"))))))
(DFunDef false "codeActionsFor" ((PVar "params") (PVar "docs")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EListLit) (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EMatch (ETuple (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (EApp (EApp (EVar "docsSnapshot") (EVar "uri")) (EVar "docs"))) (arm (PTuple (PCon "Some" (PVar "text")) (PCon "Some" (PVar "snapshot"))) () (EMatch (EApp (EVar "bufferDecls") (EVar "text")) (arm (PCon "Err" (PVar "e")) () (ETuple (EApp (EApp (EApp (EApp (EVar "parseErrorActions") (EVar "params")) (EVar "snapshot")) (EVar "text")) (EVar "e")) (EVar "docs"))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache")) (EVar "docs")) (DoLet false false (PTuple (PVar "actions") (PVar "linted")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "documentActions") (EFieldAccess (EVar "cache") "ecLint")) (EVar "snapshot")) (EApp (EVar "pathOfUri") (EVar "uri"))) (EApp (EApp (EApp (EVar "shownTo") (EVar "uri")) (EApp (EVar "documentKey") (EVar "uri"))) (EVar "ledger"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "range"))) (EVar "params"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "context"))) (EVar "params")))) (DoExpr (ETuple (EVar "actions") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "xs")) (EVar "ledger")) (EVar "kept")) (EVar "versions")) (EVar "generations")) (EVar "next")) (ERecordUpdate (EVar "cache") ((fa "ecLint" (EVar "linted"))))))))))) (arm PWild () (ETuple (EListLit) (EVar "docs")))))))
(DTypeSig false "parseErrorActions" (TyFun (TyCon "Json") (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "parseErrorActions" ((PVar "params") (PVar "snapshot") (PVar "text") (PVar "e")) (EBlock (DoLet false false (PVar "pd") (EApp (EVar "parseErrorDiagnostic") (EVar "e"))) (DoLet false false (PVar "range") (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EVar "locToLspRange") (EApp (EVar "indexSource") (EVar "text"))) (EApp (EVar "diagnosticLoc") (EVar "pd"))))) (DoLet false false (PVar "context") (EApp (EApp (EVar "fieldOr") (ELit (LString "context"))) (EVar "params"))) (DoLet false false (PVar "diagnostics") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "fieldOr") (ELit (LString "diagnostics"))) (EVar "context")) (EVar "asArray")) (EApp (EMethodRef "map") (EMethodRef "toList"))) (EApp (EVar "optionOr") (EListLit)))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "kindAsked") (EVar "context")) (ELit (LString "quickfix"))) (EApp (EApp (EDictApp "any") (EApp (EApp (EApp (EVar "actionDiagnosticMatches") (EVar "snapshot")) (EApp (EVar "codeText") (EApp (EVar "diagnosticCode") (EVar "pd")))) (EVar "range"))) (EVar "diagnostics"))) (EApp (EApp (EVar "parseDiagnosticActions") (EVar "snapshot")) (EListLit (EVar "pd"))) (EListLit)))))
(DTypeSig false "handleFormatting" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleFormatting" ((PVar "idJson") (PVar "params") (PVar "docs")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (arm (PCon "Some" (PVar "src")) () (EMatch (EApp (EVar "formattingEdits") (EVar "src")) (arm (PList) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EListLit))))) (arm (PVar "edits") () (EMatch (EApp (EVar "pinnedFormatRefusal") (EVar "uri")) (arm (PCon "Some" (PVar "refusal")) () (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32803)))) (EVar "refusal")))) (arm (PCon "None") () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EVar "edits")))))))))))))
(DTypeSig false "pinnedFormatRefusal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pinnedFormatRefusal" ((PVar "uri")) (EMatch (EApp (EVar "pathOfUri") (EVar "uri")) (arm (PCon "Some" (PVar "path")) ((GBool (EApp (EVar "fileExists") (EVar "path")))) (EApp (EVar "pinnedRefusal") (EVar "path"))) (arm PWild () (EVar "None"))))
(DTypeSig false "handleDocumentSymbol" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))
(DFunDef false "handleDocumentSymbol" ((PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "updated")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EBlock (DoLet false false (PTuple (PVar "held") (PVar "syntax")) (EApp (EApp (EVar "docsPrepareResult") (EVar "uri")) (EVar "docs"))) (DoLet false false (PVar "symbols") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsRevision") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "revision")) (EApp (EApp (EVar "$core.andThen") (EVar "syntax")) (ELam ((PVar "prepared")) (EApp (EVar "toOption") (EApp (EApp (EVar "symbolsFromRecovered") (EVar "revision")) (EVar "prepared")))))))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "jArray")) (EVar "symbols")) (EVar "held"))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (DoExpr (EVar "updated"))))
(DTypeSig false "cursorIdentifier" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))))
(DFunDef false "cursorIdentifier" ((PVar "src") (PVar "params")) (ELet false (PVar "index") (EApp (EVar "indexSource") (EVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "sourceCursorIndexed") (EMethodRef "index")) (EVar "params"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "line") (PVar "col")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "identifierAt") (EMethodRef "index")) (EApp (EVar "stringToChars") (EVar "src"))) (EVar "line")) (EVar "col"))) (ELam ((PVar "name")) (EApp (EVar "Some") (ETuple (EVar "line") (EVar "col") (EVar "name")))))))))))
(DTypeSig false "projectRefIndexPrepared" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "DerivedProject") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "RefIndex") (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "PreparedSyntax"))))))))))))
(DFunDef false "projectRefIndexPrepared" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "derived") (PVar "rootFile") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "projectDir") (EApp (EVar "projectDirOf") (EVar "derived"))) (DoLet false false (PTuple (PVar "entryFile") (PVar "readIn")) (EApp (EApp (EVar "lspEntryReadIn") (EVar "stdlibDir")) (EApp (EApp (EVar "OnDisk") (EVar "rootFile")) (EVar "derived")))) (DoLet false false (PVar "rootUri") (EApp (EApp (EVar "openUriOrPath") (EVar "opens")) (EVar "rootFile"))) (DoLet false false (PTuple (PVar "initial") (PVar "rootPrepared")) (EApp (EApp (EVar "docsPrepareResult") (EVar "rootUri")) (EVar "docs"))) (DoLet false false (PVar "current") (EApp (EVar "Ref") (EVar "initial"))) (DoLet false false (PCon "Docs" PWild PWild PWild PWild PWild PWild (PVar "cache")) (EVar "docs")) (DoLet false false (PVar "budget") (EApp (EVar "Ref") (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EBinOp "-" (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EApp (EVar "syntaxCacheEntryLimit") (EFieldAccess (EVar "cache") "ecSyntax"))) (EMatch (EApp (EApp (EVar "docsResident") (EVar "rootUri")) (EVar "docs")) (arm (PCon "None") () (ELit (LInt 1))) (arm (PCon "Some" PWild) () (ELit (LInt 0)))))))) (DoLet false false (PVar "root") (EApp (EVar "Ref") (EVar "rootPrepared"))) (DoLet false false (PVar "sources") (EApp (EApp (EVar "projectSources") (EApp (EApp (EVar "readIn") (EVar "opens")) (EVar "docs"))) (EVar "projectDir"))) (DoLet false false (PVar "earlier") (EMatch (EFieldAccess (EVar "cache") "ecIndex") (arm (PCon "Some" (PVar "kept")) ((GBool (EBinOp "==" (EFieldAccess (EVar "kept") "kxRoot") (EVar "projectDir")))) (EFieldAccess (EVar "kept") "kxParses")) (arm PWild () (EVar "omEmpty")))) (DoLet false false (PVar "parses") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "room") (EApp (EVar "Ref") (EVar "keptParseLimit"))) (DoLet false true (PVar "parseKept") (ELam ((PVar "src")) (EBlock (DoLet false false (PVar "found") (EMatch (EApp (EApp (EVar "omLookup") (EVar "src")) (EVar "earlier")) (arm (PCon "Some" (PVar "parsed")) () (EApp (EVar "Some") (EVar "parsed"))) (arm (PCon "None") () (EApp (EVar "parseWithPositionsOpt") (EVar "src"))))) (DoExpr (EMatch (EVar "found") (arm (PCon "Some" (PVar "parsed")) ((GBool (EBinOp "<=" (EApp (EVar "stringLength") (EVar "src")) (EUnOp "!" (EVar "room"))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "room")) (EBinOp "-" (EUnOp "!" (EVar "room")) (EApp (EVar "stringLength") (EVar "src"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "parses")) (EApp (EApp (EApp (EVar "omInsert") (EVar "src")) (EVar "parsed")) (EUnOp "!" (EVar "parses"))))))) (arm PWild () (ELit LUnit)))) (DoExpr (EVar "found"))))) (DoLet false false (PVar "parse") (ELam ((PVar "path0") (PVar "src")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EApp (EVar "bufferPath") (EVar "rootFile")) (EVar "entryFile")) (EVar "path0"))) (DoLet false false (PVar "uri") (EApp (EApp (EVar "openUriOrPath") (EVar "opens")) (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EUnOp "!" (EVar "current"))) (arm (PCon "Some" (PVar "text")) ((GBool (EBinOp "==" (EVar "text") (EVar "src")))) (EBlock (DoLet false false (PVar "before") (EIf (EBinOp "==" (EVar "path") (EVar "rootFile")) (EUnOp "!" (EVar "root")) (EApp (EApp (EVar "docsResident") (EVar "uri")) (EUnOp "!" (EVar "current"))))) (DoLet false false (PVar "prepared") (EMatch (EVar "before") (arm (PCon "None") ((GBool (EBinOp ">" (EUnOp "!" (EVar "budget")) (ELit (LInt 0))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "budget")) (EBinOp "-" (EUnOp "!" (EVar "budget")) (ELit (LInt 1))))) (DoLet false false (PTuple (PVar "updated") (PVar "fresh")) (EApp (EApp (EVar "docsPrepareResult") (EVar "uri")) (EUnOp "!" (EVar "current")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "current")) (EVar "updated"))) (DoExpr (EVar "fresh")))) (arm PWild () (EVar "before")))) (DoExpr (EMatch (EVar "prepared") (arm (PCon "Some" (PVar "value")) () (EMatch (EApp (EVar "snapshotSyntaxSource") (EVar "value")) (arm (PCon "Some" PWild) () (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "lsp.project.parsed_hit")))) (DoExpr (EApp (EVar "structuralParsed") (EVar "value"))))) (arm (PCon "None") () (EApp (EVar "parseKept") (EVar "src"))))) (arm (PCon "None") () (EApp (EVar "parseKept") (EVar "src"))))))) (arm PWild () (EApp (EVar "parseKept") (EVar "src")))))))) (DoExpr (EMatch (EFieldAccess (EVar "cache") "ecIndex") (arm (PCon "Some" (PVar "kept")) ((GBool (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "kept") "kxRoot") (EVar "projectDir")) (EBinOp "==" (EFieldAccess (EVar "kept") "kxSources") (EVar "sources"))))) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "lsp.project.index_hit")))) (DoExpr (ETuple (EFieldAccess (EVar "kept") "kxIndex") (EVar "initial") (EVar "rootPrepared"))))) (arm PWild () (EBlock (DoLet false false (PVar "idx") (EApp (EApp (EApp (EApp (EApp (EVar "buildRefIndexOver") (EVar "parse")) (EVar "projectDir")) (EVar "sources")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (DoLet false false (PVar "built") (ERecordCreate "KeptIndex" ((fa "kxRoot" (EVar "projectDir")) (fa "kxSources" (EVar "sources")) (fa "kxIndex" (EVar "idx")) (fa "kxParses" (EUnOp "!" (EVar "parses")))))) (DoExpr (ETuple (EVar "idx") (EApp (EApp (EVar "docsKeepIndex") (EApp (EVar "Some") (EVar "built"))) (EUnOp "!" (EVar "current"))) (EUnOp "!" (EVar "root"))))))))))
(DTypeSig false "handleDefinition" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))))
(DFunDef false "handleDefinition" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "updated")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectDefinitionPrepared") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "params")) (EVar "docs"))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (DoExpr (EVar "updated"))))
(DTypeSig false "projectDefinitionPrepared" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "Json") (TyCon "Docs")))))))))))
(DFunDef false "projectDefinitionPrepared" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "params") (PVar "docs")) (EMatch (EApp (EApp (EVar "cursorIdentifier") (EVar "src")) (EVar "params")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col") PWild)) () (EMatch (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")) (arm (PCon "NoFile" PWild) () (ETuple (EApp (EApp (EApp (EApp (EVar "definitionResultParsed") (EVar "uri")) (EVar "src")) (EVar "params")) (EApp (EVar "parseWithPositionsOpt") (EVar "src"))) (EVar "docs"))) (arm (PAs "placement" (PCon "OnDisk" (PVar "rootFile") (PVar "derived"))) () (EBlock (DoLet false false (PVar "opens") (EApp (EApp (EVar "openNamesOf") (EVar "uri")) (EVar "docs"))) (DoLet false false (PTuple (PVar "idx") (PVar "updated") (PVar "root")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectRefIndexPrepared") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "derived")) (EVar "rootFile")) (EVar "opens")) (EVar "docs"))) (DoLet false false (PTuple (PVar "entryFile") (PVar "readIn")) (EApp (EApp (EVar "lspEntryReadIn") (EVar "stdlibDir")) (EVar "placement"))) (DoLet false false (PVar "result") (EMatch (EApp (EApp (EApp (EApp (EVar "binderAt") (EVar "idx")) (EVar "entryFile")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EVar "col")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "definitionResultParsed") (EVar "uri")) (EVar "src")) (EVar "params")) (EMatch (EVar "root") (arm (PCon "None") () (EApp (EVar "parseWithPositionsOpt") (EVar "src"))) (arm (PCon "Some" (PVar "prepared")) () (EApp (EApp (EVar "parsedOr") (EVar "src")) (EVar "prepared")))))) (arm (PCon "Some" (PVar "key")) () (EApp (EVar "jArray") (EApp (EApp (EApp (EVar "locationsJson") (EApp (EApp (EVar "readIn") (EVar "opens")) (EVar "updated"))) (EVar "opens")) (EApp (EApp (EVar "sortBy") (EVar "compareUseLoc")) (EApp (EApp (EVar "defsOf") (EVar "idx")) (EVar "key")))))))) (DoExpr (ETuple (EVar "result") (EVar "updated")))))))))
(DTypeSig false "definitionResultParsed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyCon "Json"))))))
(DFunDef false "definitionResultParsed" ((PVar "uri") (PVar "src") (PVar "params") (PVar "parsed")) (EMatch (EApp (EApp (EVar "loneNameAt") (EVar "src")) (EVar "params")) (arm (PCon "Some" (PVar "name")) () (EMatch (EApp (EApp (EApp (EVar "definitionRangeParsed") (EVar "src")) (EVar "name")) (EVar "parsed")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "range")) () (EApp (EVar "jArray") (EListLit (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "range")) (EVar "range"))))))))) (arm (PCon "None") () (EVar "JNull"))))
(DTypeSig false "loneNameAt" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "loneNameAt" ((PVar "src") (PVar "params")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "sourceCursor") (EVar "src")) (EVar "params"))) (ELam ((PVar "cursor")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writtenNameAt") (EApp (EVar "placedIdentifiers") (EVar "src"))) (EVar "cursor"))) (ELam ((PVar "name")) (EIf (EBinOp "||" (EApp (EVar "isSome") (EFieldAccess (EVar "name") "wnQualified")) (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortField"))) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "name") "wnText"))))))))
(DTypeSig false "handleReferences" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))))
(DFunDef false "handleReferences" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "updated")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "referencesResultPrepared") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "params")) (EVar "docs"))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (DoExpr (EVar "updated"))))
(DTypeSig false "referencesResultPrepared" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "Json") (TyCon "Docs")))))))))))
(DFunDef false "referencesResultPrepared" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "params") (PVar "docs")) (EMatch (EApp (EApp (EVar "cursorIdentifier") (EVar "src")) (EVar "params")) (arm (PCon "None") () (ETuple (EApp (EVar "jArray") (EListLit)) (EVar "docs"))) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col") PWild)) () (EMatch (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")) (arm (PCon "NoFile" PWild) () (ETuple (EApp (EVar "jArray") (EListLit)) (EVar "docs"))) (arm (PAs "placement" (PCon "OnDisk" (PVar "rootFile") (PVar "derived"))) () (EBlock (DoLet false false (PVar "opens") (EApp (EApp (EVar "openNamesOf") (EVar "uri")) (EVar "docs"))) (DoLet false false (PTuple (PVar "idx") (PVar "updated") PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectRefIndexPrepared") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "derived")) (EVar "rootFile")) (EVar "opens")) (EVar "docs"))) (DoLet false false (PTuple (PVar "entryFile") (PVar "readIn")) (EApp (EApp (EVar "lspEntryReadIn") (EVar "stdlibDir")) (EVar "placement"))) (DoLet false false (PVar "result") (EMatch (EApp (EApp (EApp (EApp (EVar "binderAt") (EVar "idx")) (EVar "entryFile")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EVar "col")) (arm (PCon "None") () (EApp (EVar "jArray") (EListLit))) (arm (PCon "Some" (PVar "key")) () (EApp (EVar "jArray") (EApp (EApp (EApp (EApp (EApp (EVar "referenceLocations") (EApp (EApp (EVar "readIn") (EVar "opens")) (EVar "updated"))) (EVar "opens")) (EVar "idx")) (EVar "key")) (EApp (EVar "includeDeclarationOf") (EVar "params"))))))) (DoExpr (ETuple (EVar "result") (EVar "updated")))))))))
(DTypeSig false "referenceLocations" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json")))))))))
(DFunDef false "referenceLocations" ((PVar "read") (PVar "opens") (PVar "idx") (PVar "key") (PVar "includeDecl")) (EBlock (DoLet false false (PVar "uses") (EApp (EApp (EVar "usesOf") (EVar "idx")) (EVar "key"))) (DoLet false false (PVar "all") (EIf (EVar "includeDecl") (EBinOp "++" (EApp (EApp (EVar "defsOf") (EVar "idx")) (EVar "key")) (EVar "uses")) (EVar "uses"))) (DoExpr (EApp (EApp (EApp (EVar "locationsJson") (EVar "read")) (EVar "opens")) (EApp (EApp (EVar "sortBy") (EVar "compareUseLoc")) (EDictApp "all"))))))
(DTypeSig false "compareUseLoc" (TyFun (TyTuple (TyCon "String") (TyCon "Loc")) (TyFun (TyTuple (TyCon "String") (TyCon "Loc")) (TyCon "Ordering"))))
(DFunDef false "compareUseLoc" ((PTuple (PVar "p1") (PCon "Loc" PWild (PVar "sl1") (PVar "sc1") PWild PWild)) (PTuple (PVar "p2") (PCon "Loc" PWild (PVar "sl2") (PVar "sc2") PWild PWild))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "p1")) (EVar "p2")) (arm (PCon "Lt") () (EVar "Lt")) (arm (PCon "Gt") () (EVar "Gt")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EMethodRef "compare") (EVar "sl1")) (EVar "sl2")) (arm (PCon "Lt") () (EVar "Lt")) (arm (PCon "Gt") () (EVar "Gt")) (arm (PCon "Eq") () (EApp (EApp (EMethodRef "compare") (EVar "sc1")) (EVar "sc2")))))))
(DTypeSig false "sourceForPath" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "sourceForPath" ((PVar "read") (PVar "path")) (EMatch (EApp (EVar "read") (EVar "path")) (arm (PCon "Some" (PVar "src")) () (EApp (EVar "Some") (EVar "src"))) (arm (PCon "None") () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Some") (EVar "src"))) (arm (PCon "Err" PWild) () (EVar "None"))))))
(DTypeSig false "locationsJson" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "locationsJson" (PWild PWild (PList)) (EListLit))
(DFunDef false "locationsJson" ((PVar "read") (PVar "opens") (PCons (PTuple (PVar "path") (PVar "loc")) (PVar "rest"))) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EMethodRef "map") (EVar "indexSource")) (EApp (EApp (EVar "sourceForPath") (EVar "read")) (EVar "path")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "locationsForPath") (EVar "read")) (EVar "opens")) (EVar "path")) (EMethodRef "index")) (EBinOp "::" (ETuple (EVar "path") (EVar "loc")) (EVar "rest"))))))
(DTypeSig false "locationsForPath" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json")))))))))
(DFunDef false "locationsForPath" ((PVar "read") (PVar "opens") (PVar "path") (PVar "index") (PVar "rows")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "uri") (PCons (PTuple (PVar "next") (PVar "loc")) (PVar "rest"))) (EIf (EBinOp "/=" (EVar "next") (EVar "path")) (EApp (EApp (EApp (EVar "locationsJson") (EVar "read")) (EVar "opens")) (EBinOp "::" (ETuple (EVar "next") (EVar "loc")) (EVar "rest"))) (EBlock (DoLet false false (PVar "tail") (EApp (EApp (EVar "go") (EVar "uri")) (EVar "rest"))) (DoExpr (EMatch (EMethodRef "index") (arm (PCon "None") () (EVar "tail")) (arm (PCon "Some" (PVar "idx")) () (EMatch (EApp (EApp (EVar "locToLspRange") (EVar "idx")) (EVar "loc")) (arm (PCon "None") () (EVar "tail")) (arm (PCon "Some" (PVar "range")) () (EBinOp "::" (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "range")) (EVar "range")))) (EVar "tail")))))))))))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "nameOfPath") (EVar "opens")) (EVar "path"))) (EVar "rows"))))
(DTypeSig false "includeDeclarationOf" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "includeDeclarationOf" ((PVar "params")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "context"))) (EVar "params")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "ctx")) () (EMatch (EApp (EApp (EVar "get") (ELit (LString "includeDeclaration"))) (EVar "ctx")) (arm (PCon "Some" (PCon "JBool" (PVar "b"))) () (EVar "b")) (arm PWild () (EVar "True"))))))
(DTypeSig false "handleHighlight" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleHighlight" ((PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EApp (EVar "highlightResult") (EVar "src")) (EApp (EApp (EApp (EVar "docsParsed") (EVar "uri")) (EVar "src")) (EVar "docs"))) (EVar "params"))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
(DTypeSig false "highlightResult" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyFun (TyCon "Json") (TyCon "Json")))))
(DFunDef false "highlightResult" ((PVar "src") (PVar "parsed") (PVar "params")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "sourceCursor") (EVar "src")) (EVar "params")) (EApp (EDictApp "flatMap") (EApp (EApp (EVar "highlightRanges") (EVar "src")) (EVar "parsed")))) (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "jArray"))))
(DTypeSig false "handleSemanticTokens" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleSemanticTokens" ((PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "JNull"))) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "JNull"))) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "tokens")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "data")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JInt")) (EVar "tokens")))))))) (EMatch (EApp (EApp (EVar "docsPrepared") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PVar "prepared")) () (EMatch (EApp (EVar "snapshotSyntaxSource") (EVar "prepared")) (arm (PCon "Some" PWild) () (EApp (EVar "semanticTokensPrepared") (EVar "prepared"))) (arm (PCon "None") () (EApp (EVar "semanticTokensData") (EVar "src"))))) (arm (PCon "None") () (EApp (EVar "semanticTokensData") (EVar "src")))))))))) (DoExpr (EMatch (EVar "result") (arm (PCon "Ok" (PVar "value")) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "value")))) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "writeMessage") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jsonrpc")) (EApp (EVar "JString") (ELit (LString "2.0")))) (ETuple (ELit (LString "id")) (EVar "idJson")) (ETuple (ELit (LString "error")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "code")) (EApp (EVar "JInt") (EUnOp "-" (ELit (LInt 32603))))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EVar "message"))))))))))))))
(DTypeSig false "lastChangeText" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lastChangeText" ((PCon "JArray" (PVar "arr"))) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 0))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EVar "fieldStr") (ELit (LString "text"))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "lastChangeText" (PWild) (EVar "None"))
(DTypeSig true "fieldOr" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Json"))))
(DFunDef false "fieldOr" ((PVar "key") (PVar "j")) (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))))
(DTypeSig true "fieldStr" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "fieldStr" ((PVar "key") (PVar "j")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (ELam ((PVar "v")) (EApp (EVar "asString") (EVar "v")))))
(DTypeSig true "methodOf" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "methodOf" ((PVar "msg")) (EApp (EApp (EVar "fieldStr") (ELit (LString "method"))) (EVar "msg")))
(DData Public "Step" () ((variant "Step" (ConPos (TyCon "Docs") (TyCon "Bool")))) ())
(DTypeSig false "dispatch" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Step")))))))))
(DFunDef false "dispatch" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion") (PVar "msg") (PVar "docs")) (EMatch (ETuple (EApp (EApp (EVar "get") (ELit (LString "id"))) (EVar "msg")) (EApp (EVar "methodOf") (EVar "msg"))) (arm (PTuple (PCon "Some" (PVar "id")) PWild) () (EApp (EApp (EVar "Step") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleRequest") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "serverVersion")) (EVar "id")) (EVar "msg")) (EVar "docs"))) (EVar "True"))) (arm (PTuple (PCon "None") (PCon "Some" (PLit (LString "exit")))) () (EBlock (DoExpr (EApp (EVar "logLine") (ELit (LString "exit (clean shutdown)")))) (DoExpr (EApp (EApp (EVar "Step") (EVar "docs")) (EVar "False"))))) (arm (PTuple (PCon "None") PWild) () (EApp (EApp (EVar "Step") (EApp (EApp (EApp (EApp (EApp (EVar "handleNotification") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "msg")) (EVar "docs"))) (EVar "True")))))
(DTypeSig false "handleNotification" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "handleNotification" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "msg") (PVar "docs")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (DoExpr (EMatch (EApp (EVar "methodOf") (EVar "msg")) (arm (PCon "Some" (PLit (LString "textDocument/didOpen"))) () (EApp (EApp (EApp (EApp (EApp (EVar "handleDidOpen") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/didChange"))) () (EApp (EApp (EApp (EApp (EApp (EVar "handleDidChange") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/didClose"))) () (EBlock (DoLet false false (PVar "updated") (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))) (arm (PCon "Some" (PVar "uri")) () (EApp (EApp (EApp (EApp (EApp (EVar "handleDidClose") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "docs"))) (arm (PCon "None") () (EVar "docs")))) (DoLet false false (PCon "Docs" (PVar "open") PWild PWild PWild PWild PWild (PVar "cache")) (EVar "updated")) (DoExpr (EApp (EApp (EVar "retainParsed") (EVar "projectParseCache")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "open")))) (DoExpr (EApp (EVar "retainOpenProjectSources") (EVar "updated"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "open")) (EBlock (DoExpr (EApp (EVar "clearSessionSourceOwners") (ELit LUnit))) (DoExpr (EMatch (EFieldAccess (EVar "cache") "ecFiles") (arm (PCon "Some" (PVar "receipts")) () (EApp (EApp (EVar "$setRef") (EVar "receipts")) (EVar "omEmpty"))) (arm (PCon "None") () (ELit LUnit))))) (ELit LUnit))) (DoExpr (EVar "updated")))) (arm PWild () (EVar "docs"))))))
(DTypeSig false "handleRequest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))))
(DFunDef false "handleRequest" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion") (PVar "idJson") (PVar "msg") (PVar "docs")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (DoExpr (EMatch (EApp (EVar "methodOf") (EVar "msg")) (arm (PCon "Some" (PLit (LString "initialize"))) () (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "initializeResultFor") (EVar "serverVersion"))))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/codeAction"))) () (EApp (EApp (EApp (EVar "handleCodeAction") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/formatting"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "handleFormatting") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/documentSymbol"))) () (EApp (EApp (EApp (EVar "handleDocumentSymbol") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/definition"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleDefinition") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/documentHighlight"))) () (EBlock (DoLet false false (PVar "prepared") (EApp (EApp (EVar "preparedFor") (EVar "params")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EVar "handleHighlight") (EVar "idJson")) (EVar "params")) (EVar "prepared"))) (DoExpr (EVar "prepared")))) (arm (PCon "Some" (PLit (LString "textDocument/references"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleReferences") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/hover"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleHover") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/completion"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleCompletion") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/inlayHint"))) () (EBlock (DoLet false false (PVar "prepared") (EApp (EApp (EVar "preparedFor") (EVar "params")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleInlayHint") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "prepared"))) (DoExpr (EVar "prepared")))) (arm (PCon "Some" (PLit (LString "textDocument/semanticTokens/full"))) () (EBlock (DoLet false false (PVar "prepared") (EApp (EApp (EVar "preparedFor") (EVar "params")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EVar "handleSemanticTokens") (EVar "idJson")) (EVar "params")) (EVar "prepared"))) (DoExpr (EVar "prepared")))) (arm (PCon "Some" (PLit (LString "shutdown"))) () (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PVar "meth")) () (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32601)))) (EBinOp "++" (EBinOp "++" (ELit (LString "method not found: ")) (EApp (EVar "$core.display") (EVar "meth"))) (ELit (LString "")))))) (DoExpr (EVar "docs")))) (arm (PCon "None") ((GBool (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "msg"))) (EApp (EVar "isNone") (EApp (EApp (EVar "get") (ELit (LString "error"))) (EVar "msg")))))) (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32600)))) (ELit (LString "invalid request: `method` must be a string"))))) (DoExpr (EVar "docs")))) (arm (PCon "None") () (EVar "docs"))))))
(DTypeSig false "preparedFor" (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyCon "Docs"))))
(DFunDef false "preparedFor" ((PVar "params") (PVar "docs")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "Some" (PVar "uri")) () (EApp (EApp (EVar "docsPrepare") (EVar "uri")) (EVar "docs"))) (arm (PCon "None") () (EVar "docs"))))
(DTypeSig false "serveOnce" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Step"))))))))
(DFunDef false "serveOnce" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion") (PVar "docs")) (EMatch (EApp (EVar "readHeaders") (ELit (LInt 0))) (arm (PCon "None") () (EApp (EApp (EVar "Step") (EVar "docs")) (EVar "False"))) (arm (PCon "Some" (PVar "len")) () (EMatch (EApp (EVar "readExactly") (EVar "len")) (arm (PCon "None") () (EApp (EApp (EVar "Step") (EVar "docs")) (EVar "False"))) (arm (PCon "Some" (PVar "body")) () (EBlock (DoExpr (EApp (EVar "logLine") (EApp (EVar "stringConcat") (EListLit (ELit (LString "recv ")) (EVar "body"))))) (DoExpr (EMatch (EApp (EVar "parse") (EVar "body")) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "logLine") (EBinOp "++" (EBinOp "++" (ELit (LString "  parse-error: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EApp (EVar "requestIdIn") (EVar "body"))) (EUnOp "-" (ELit (LInt 32700)))) (EVar "why")))) (DoExpr (EApp (EApp (EVar "Step") (EVar "docs")) (EVar "True"))))) (arm (PCon "Ok" (PVar "msg")) () (EBlock (DoLet false false (PVar "step") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispatch") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "serverVersion")) (EVar "msg")) (EVar "docs"))) (DoExpr (EApp (EVar "logLine") (ELit (LString "  handled")))) (DoExpr (EVar "step"))))))))))))
(DTypeSig false "serve" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "serve" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion") (PVar "docs0")) (ELetGroup ((lgb "go" (clause ((PVar "docs")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "serveOnce") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "serverVersion")) (EVar "docs")) (arm (PCon "Step" PWild (PCon "False")) () (EVar "unit")) (arm (PCon "Step" (PVar "docs2") (PCon "True")) () (EApp (EVar "go") (EVar "docs2"))))))) (EApp (EVar "go") (EVar "docs0"))))
(DTypeSig true "runServer" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runServer" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion")) (EBlock (DoExpr (EApp (EVar "logLine") (ELit (LString "=== medaka-lsp session start ===")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectParseCache")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "serve") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "serverVersion")) (EApp (EVar "docsWithFiles") (EApp (EVar "Some") (EApp (EVar "Ref") (EVar "omEmpty")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectParseCache")) (EVar "omEmpty"))) (DoExpr (EApp (EVar "clearSessionSourceOwners") (ELit LUnit)))))
(DTypeSig true "unit" (TyCon "Unit"))
(DFunDef false "unit" () (ELit LUnit))
