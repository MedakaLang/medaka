# META
source_lines=3622
stages=DESUGAR,MARK
# SOURCE
import support.diag_codes.{DiagCode(..), codeText}
import tools.request_id.{requestIdIn}
import tools.syntax_queries.{
  strictDocumentSymbols, symbolsFromRecovered, innerDecl, jPosition, jRange
}
import tools.snapshot_syntax.{
  PreparedSyntax, parseSnapshotSyntax, prepareSnapshotSyntaxWithCheckedDecls,
  defaultParseOptions, snapshotSyntaxSource
}
import tools.syntax_cache.{
  SyntaxCache, emptySyntaxCache, defaultSyntaxCacheLimits, lookupSyntax,
  insertSyntax, invalidateSyntax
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
import frontend.parse_diagnostic.{
  ParseDiagnostic, diagnosticCode, diagnosticLoc
}
import driver.errors_beside.{errorsBeside}
import driver.parse_failures.{parseFailures}
-- lint-disable-file rule-duplicate-body
-- (A handful of small pure cursor/env helpers here — identifierAt/
--  prefixBefore/lookupSchemeL/jHover/… — are intentionally mirrored in
--  compiler/entries/playground_main.mdk, which cannot import this module: doing so
--  drags tools.fmt + io into that entry's graph and trips a pre-existing
--  multi-module flat-union conflation.  The duplication is deliberate; see the
--  note atop playground_main.mdk.)
-- compiler/tools/lsp.mdk — the language server `medaka lsp`: JSON-RPC over stdio, the
-- open documents with what the last check of each kept, and a handler for each request.
-- `initializeResultFor` lists what is advertised.  Every change of a document sends its
-- whole text.
--
-- The runtime/core prelude sources are threaded in from the driver
-- (lsp_main.mdk reads them once at startup) so `analyze` can run the full
-- resolve+typecheck pipeline per document.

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
  judgeQuery,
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
import support.path.{canonicalOrSelf, dirOf, baseName, joinPath}
import support.manifest.{manifestThere}
import tools.lsp_actions.{
  KeptLint, codeActionKinds, documentActions, kindAsked, quickFixKind
}
import tools.lsp_imports.{importActions}
import tools.format_range.{rangeEdits}
import tools.lsp_client.{
  Client(..), actionFor, clientOf, plainClient, watchRegistration, workspaceEdit
}
import tools.lsp_folding.{foldingRanges}
import tools.lsp_signature.{signatureHelp}
import tools.lsp_symbols.{workspaceSymbols}
import tools.signature_site.{CallSite(..), callSiteAt}
import tools.lsp_publish.{
  Owner(..), Ledger, emptyLedger, withOwned, homing, closing, publications,
  readersOf, fileUri, uriLocalPath, uriSpellings, projectOwners, shownTo
}
import support.source_index.{
  SourceIndex, indexSource, sourcePositionToOffset, offsetToSourcePosition,
  offsetToUtf16Position
}
import tools.lsp_positions.{jRangeOfLoc, locToLspRange, lspPositionToOffset}
import tools.lsp_rename.{documentEdit, renamable, renameEdits}
import tools.change_check.{Toolchain(..)}
import tools.text_edits.{FileEdit(..)}
import driver.profile_select.{carryManifestProfileIn}
import frontend.parser.{
  ParseError,
  parseLocatedResult,
  parseWithPositionsOpt,
  positionsDecls,
  Positions,
  DeclPos,
  declPosLine,
  declPosNameLoc,
}
import frontend.lexer.{Token(..), tokenizeWithOffsetPairs}
import frontend.resolve.{
  fileDriveName, internalExterns, resolveFile, TrustClass(..)
}
import support.char.{isIdentChar}
import support.display_text.{displayText}
import support.util.{utf8Len, startsWith, allList, preludeModuleId}
import string.{endsWith, split, splitOnce, stripCR, stripPrefix, indexOf}
import int as Int
import array.{get as arrayAt}
import regex.{Regex, compileOrPanic, find}
import frontend.desugar.{desugarStamped}
import frontend.desugar_cache.{desugaredPrelude}
import frontend.visibility.{corePrivateNames}
import types.repr.{Mono(..), Scheme(..)}
import types.tc_mono.{headMonoNode}
import types.type_spelling.{TypeScope, scopeOfFile}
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
import tools.name_places.{NamePlace(..), isUpperName}
import tools.doctest_code.{placedCode}
import tools.doc.{docsAbove}
import tools.source_tokens.{Tok(..)}
import tools.agent_symbols.{
  Session, Site(..), SymbolKind(..), flushStores, newSession
}
import tools.lsp_names.{
  Asked, ProjectDocument(..), askedAt, askedLoc, askedPath, askedText,
  definitionSites, RecordType(..), describedAt, importedAs, highlightSites,
  moduleMembers, recordFields, referenceSites, snapshotOfDocument,
  undecidedReads, withReads
}
import tools.receivers.{
  Receiver(..), boundReceiver, receivedValue, withReceivers
}
import tools.source_repair.{namesText, repairedText, signaturesBut}
import types.type_spelling.{anyScope}
import tools.completion_site.{
  CompletionSite(..), Wanted(..), completionSiteAt, localsInScope, receiverText
}
import list.{
  dropWhile, head, take, unique, zip, uniqueOn, maximumBy, partition, findMap,
  reverse
}
import frontend.ast.{
  TyConOrigin(..),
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
  ecSymbols : Session,
  ecRepaired : Ref (OrdMap (String, String)),
  ecClient : Client,
}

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
  ecSymbols = newSession (),
  ecRepaired = Ref omEmpty,
  ecClient = plainClient,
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
    docId
    (checkOneReportK (driveInputsFor !selectedProfile False []) False resolved)

-- The single-document env of a drive's report: its own schemes and the
-- prelude's (see `docEnv`), with the locals and seed of its partial analysis.
reportEnv : String -> TcReport -> HoverEnv
reportEnv docId report =
  let (preludeSchemes, ownSchemes, _, _) = entrySplit report
  let env = hoverEnvOf ownSchemes preludeSchemes report.trPartial
  { env | heTypeScope = scopeOfFile docId env.heTypeScope }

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
-- A Markdown text: the name with its type, a top-level binding's or a local's, in a
-- `medaka` block, and then the documentation of its declaration.  A name with no scheme,
-- such as a type or a field, shows the source that declares it.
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
    writtenNameAt (placedCode src) cursor
  match asked
    None => (JNull, docs)
    Some name =>
      let prepared = docsPrepare uri docs
      let scopes = scopesOf (docsParsed uri src prepared)
      let env = hoverEnvFor runtimeSrc coreSrc stdlibDir uri src docs
      let typedAs spelled = do
        known <- env
        hit <- hoverSchemeAt scopes known spelled
        Some (hit, displayText (ppHoverScheme known.heTypeScope hit))
      match typedAs name
        Some (LocalHit _, shown) =>
          (jHover "\{name.wnText} : \{shown}" "", prepared)
        typed =>
          let about =
            map fst (askedOf runtimeSrc coreSrc stdlibDir params prepared)
          let declared = andThen about (describedAt docsAbove)
          -- `name` of `import m.{name as f}` is in scope as `f` alone
          let aliased = do
            alias <- andThen about importedAs
            typedAs { name | wnText = alias }
          -- a value of a program that parses and has no type here is one the check could
          -- not settle, which its declaration does not say
          let unsettled =
            name.wnSort == SortValue && isSome (toOption (bufferDecls src))
          let shown = match (orElse typed aliased, declared)
            (Some (_, shown), _) =>
              jHover "\{name.wnText} : \{shown}" (option "" snd declared)
            (None, _) if unsettled => JNull
            (None, Some (text, doc)) => jHover text doc
            (None, None) => JNull
          (shown, prepared)

-- Build the Hover { contents: MarkupContent{ kind:"markdown", value } } object.
jHover : String -> String -> Json
jHover code doc =
  let block = "```medaka\n\{displayText code}\n```"
  let value = if doc == "" then block else "\{block}\n\n\{doc}"
  jObject [
    (
      "contents",
      jObject [("kind", JString "markdown"), ("value", JString value)],
    ),
  ]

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
  let tokens = placedCode src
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

-- The name that covers the (0-based) line and column or ends there, or None on a
-- string's text, a comment, an operator or a blank.  No two names touch.
writtenNameAt : List (Tok, NamePlace) -> (Int, Int) -> Option WrittenName
writtenNameAt tokens = nameCovering (writtenNames tokens)

nameCovering : List WrittenName -> (Int, Int) -> Option WrittenName
nameCovering names (line, col) =
  findMap
    (name => match name.wnLoc
      Loc _ l c _ ec if l == line + 1 && c <= col && col <= ec => Some name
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

-- The lexical scopes of a buffer that parses.
scopesOf : Option (List Decl, Positions) -> Option FileScopes
scopesOf = map ((decls, _) => buildScopes decls)

-- The scheme of the binding a name refers to where it stands.  A name a local
-- binder of the buffer binds has that binder's scheme, or none when the drive
-- captured none for it: another binding of the same spelling is not its type.
-- Any other name is a global, looked up as it is written.  A type, a variable of one and
-- a label have no scheme.
hoverSchemeAt : Option FileScopes -> HoverEnv -> WrittenName -> Option HoverHit
hoverSchemeAt scopes env name = match name.wnQualified
  _ if name.wnSort == SortField || name.wnSort == SortType => None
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
handleHover : String -> String -> String -> Json -> Json -> Docs -> <IO> Docs
handleHover runtimeSrc coreSrc stdlibDir idJson params docs =
  let (result, updated) = match requestUri params
    None => (JNull, docs)
    Some uri => match docsGet uri docs
      None => (JNull, docs)
      Some src =>
        selectProfileOf (placementOf stdlibDir uri)
        let text = repairedSource src
        if text == src then
          hoverFor runtimeSrc coreSrc stdlibDir uri src params docs
        else
          let answer = readAs uri text docs (held docs2 =>
            fst (hoverFor runtimeSrc coreSrc stdlibDir uri held params docs2))
          (answer, docs)
  writeMessage (responseMsg idJson result)
  updated

-- ── textDocument/completion ─────────────────────────────────────────────────
-- handle_completion: the identifier prefix ending
-- just before the cursor → env names with that prefix → CompletionItem[]
-- { label, kind, detail }.  Names are
-- emitted in env order, deduplicated, prefix-filtered — mirroring
-- filter_completions.
-- One name completion can offer: its spelling, the protocol's number for its kind, and
-- the scheme of a value or a constructor.
data Offer = Offer String Int (Option PubScheme)

kindFunction : Int
kindFunction = 3

kindConstructor : Int
kindConstructor = 4

kindModule : Int
kindModule = 9

kindField : Int
kindField = 5

kindVariable : Int
kindVariable = 6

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
  PlaceType =>
    plainOffers kindType names.snTypes
      ++ plainOffers kindInterface names.snIfaces
      ++ plainOffers kindLabel names.snLabels
  PlaceTypeHead | PlaceConstructor | PlaceField | PlaceImport => []
  where
    valueOffers = schemeOffers kindFunction values

schemeOffers : Int -> List (String, PubScheme) -> List Offer
schemeOffers kind = map ((n, scheme) => Offer n kind (Some scheme))

plainOffers : Int -> List String -> List Offer
plainOffers kind = map (n => Offer n kind None)

-- What is offered where the cursor is: the names of the kind that stands there and that
-- the place sees.  The declarations of the buffer that do not parse are left out of
-- what is read, so an unfinished one costs no other its names.
completionFor : String ->
  String ->
  String ->
  String ->
  String ->
  Json ->
  Docs ->
  <IO> Json
completionFor runtimeSrc coreSrc stdlibDir uri src params docs =
  match lspPositionToOffset (indexSource src) (fieldOr "position" params)
    None => JNull
    -- the second `.` of a range asks for nothing
    Some offset if isTyped "." params
      && stringSlice (max 0 (offset - 2)) offset src == ".." => jArray []
    Some offset =>
      let site = completionSiteAt src offset
      let (scope, offers) =
        offersFor runtimeSrc coreSrc stdlibDir uri src site docs
      jArray (filterCompletions scope site.stPrefix offers)

-- Whether an editor asks by itself, because [char] was typed.
isTyped : String -> Json -> Bool
isTyped char params =
  andThen (get "context" params) (fieldStr "triggerCharacter") == Some char

-- The offers at [site] of the buffer [src], with the scope their types are shown in.
offersFor : String ->
  String ->
  String ->
  String ->
  String ->
  CompletionSite ->
  Docs ->
  <IO> (TypeScope, List Offer)
offersFor runtimeSrc coreSrc stdlibDir uri src site docs =
  let (document, _) = projectDocument stdlibDir uri src docs
  let session = (editorCache docs).ecSymbols
  -- the text to check when the last check did not read the source
  let checked text = signaturesBut (fst site.stAt) (repairedSource text)
  let whole = if isChecked uri src docs then src else checked site.stText
  let envOf _ = readAs uri whole docs (text held =>
    completionEnvFor runtimeSrc coreSrc stdlibDir uri text held)
  let fieldsOf record =
    plainOffers kindField (recordFields session document record)
  match site.stWanted
    Unknown => (anyScope, [])
    MemberOf spelling =>
      let offer (name, kind) = Offer name (memberKind kind) None
      -- the import may be one that nothing else makes, so it has to be read whole
      let (asked, _) =
        projectDocument stdlibDir uri site.stText (docsPut uri site.stText docs)
      (anyScope, map offer (moduleMembers session asked spelling))
    LabelOf constructor => (anyScope, fieldsOf (Written constructor))
    FieldOf receiver =>
      let record = andThen (receiverText site receiver) (text =>
        boundRecords runtimeSrc coreSrc stdlibDir uri docs (checked text) [
            receivedValue 0,
          ]
          |> head
          |> option None snd)
      (anyScope, option [] fieldsOf record)
    NameIn place qualifier => match envOf ()
      None => (anyScope, [])
      Some (env, values) =>
        let locals =
          if place == PlaceValue && isNone qualifier then
            localOffers env (localsInScope site)
          else
            []
        let known = offersAt place (env.heNames ()) values
        let offered = locals ++ qualifiersOf known ++ known
        (
          env.heTypeScope,
          option offered (q => qualifiedOffers q offered) qualifier,
        )

-- Whether the last check of the document [uri] was of the text [src], and kept its types.
isChecked : String -> String -> Docs -> Bool
isChecked uri src docs = match docsKept uri docs
  Some (KeptOne text _ | KeptGraph text _ _) => text == src
  None => False

-- The qualifiers some of [offers] are written under.
qualifiersOf : List Offer -> List Offer
qualifiersOf offers =
  offers
    |> filterMap ((Offer name _ _) => map fst (splitOnce "." name))
    |> unique
    |> plainOffers kindModule

-- The locals [binders], each with the type the check gave it.
localOffers : HoverEnv -> List Binder -> List Offer
localOffers env =
  map (b => Offer b.binderName kindVariable (binderScheme b env.heLocals))

memberKind : SymbolKind -> Int
memberKind KindType = kindType
memberKind KindInterface = kindInterface
memberKind KindEffect = kindLabel
memberKind _ = kindFunction

-- The type of the value [tok] names, without its arguments, when it may be a record's.
recordTypeOf : Option FileScopes -> HoverEnv -> Tok -> Option RecordType
recordTypeOf scopes env tok = do
  name <- head (writtenNames [(tok, PlaceValue)])
  hit <- hoverSchemeAt scopes env name
  recordOf hit

recordOf : HoverHit -> Option RecordType
recordOf (EnvHit p | LocalHit p | SeedHit p) =
  let (Forall _ _ _ _ _ t) = p.psScheme
  match headMonoNode t
    TCon name (OriginModule declarer) => Some (DeclaredIn declarer name)
    TCon name _ => Some (Written name)
    _ => None

scopesOfSource : String -> Option FileScopes
scopesOfSource text = scopesOf (parseWithPositionsOpt text)

-- [ask] of the text [text] for the document [uri], which holds another when the text
-- was made for the question.  Such a text is no source to fall back on later.
readAs : String -> String -> Docs -> (String -> Docs -> <IO> a) -> <IO> a
readAs uri text docs ask =
  if docsGet uri docs == Some text then
    ask text docs
  else
    let held = !projectCache
    let answer = ask text (docsPut uri text docs)
    projectCache := held
    answer

-- The offers under qualifier [q], as they are written after `q.`.
qualifiedOffers : String -> List Offer -> List Offer
qualifiedOffers q = filterMap ((Offer name kind scheme) =>
  map (n => Offer n kind scheme) (stripPrefix "\{q}." name))

-- The env of the buffer and the values it sees: its own, and those of the prelude, the
-- runtime and its imports.  Of core's names only the exported ones are offered; a
-- private one's spelling is still offered where the buffer or an import binds it.  A
-- primitive the buffer may not name is not offered.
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
        env.heSchemes ++ offered env.heImported (env.hePrelude ++ env.heSeed),
      ))
      (projectEntryEnv runtimeSrc coreSrc stdlibDir uri src docs)
  Ok decls =>
    let env = docEnvFor runtimeSrc coreSrc stdlibDir uri src decls docs
    Some (env, env.heSchemes ++ offered omEmpty (env.hePrelude ++ env.heSeed))
  where
    trust = placedTrust stdlibDir (placementOf stdlibDir uri)
    primitives = if trust.etTrusted then [] else internalExterns
    private =
      omFromNames primitives (corePrivateNames (desugaredPrelude coreSrc))
    -- a name that starts with `$` is the compiler's, and no program can write it
    offered imported = filter ((name, _) =>
      not (startsWith "$" name)
        && (omHasKey name imported || not (omHasKey name private)))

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

-- ── textDocument/signatureHelp ─────────────────────────────────────────────
-- What the application around the cursor is of, with its type and the parameter the
-- cursor is at; null where there is none, or its type is not known.
handleSignatureHelp : String ->
  String ->
  String ->
  Json ->
  Json ->
  Docs ->
  <IO> Unit
handleSignatureHelp runtimeSrc coreSrc stdlibDir idJson params docs =
  let result = do
    uri <- requestUri params
    src <- docsGet uri docs
    offset <- lspPositionToOffset (indexSource src) (fieldOr "position" params)
    call <- callSiteAt src offset
    let _ = selectProfileOf (placementOf stdlibDir uri)
    type' <- calledType runtimeSrc coreSrc stdlibDir uri src offset call docs
    signatureHelp
      (editorCache docs).ecClient.clOffsets
      (stringSlice call.caFrom call.caTo src)
      type'
      call.caArgument
  writeMessage (responseMsg idJson (optionOr JNull result))

-- The type of what [call] applies, as hover shows it.  The text the last check read
-- answers for a name; else the application is replaced by what it applies, bound to a
-- name, which parses whatever is missing after it.
calledType : String ->
  String ->
  String ->
  String ->
  String ->
  Int ->
  CallSite ->
  Docs ->
  <IO> Option String
calledType runtimeSrc coreSrc stdlibDir uri src offset call docs = do
  (line, col) <- offsetToSourcePosition (indexSource src) call.caTo
  let isName = isWrittenName (stringSlice call.caFrom call.caTo src)
  (text, moved) <- if isName && isChecked uri src docs then
    Some (src, 0)
  else
    let applied = Receiver {
      reWhole = call.caFrom,
      reFrom = call.caFrom,
      reTo = call.caTo,
    }
    map
      (bound => (
        signaturesBut line (repairedSource bound),
        stringLength (boundReceiver 0 "") - 2,
      ))
      (receiverText (completionSiteAt src offset) applied)
  env <- readAs uri text docs (held docs2 =>
    hoverEnvFor runtimeSrc coreSrc stdlibDir uri held docs2)
  let scopes = scopesOfSource text
  hit <- if isName then
    andThen
      (writtenNameAt (placedCode text) (line - 1, col + moved))
      (hoverSchemeAt scopes env)
  else do
    seen <- scopes
    binder <- head (bindersNamed seen (receivedValue 0))
    map LocalHit (binderScheme binder env.heLocals)
  Some (displayText (ppHoverScheme env.heTypeScope hit))

-- Whether [text] is a name, bare or under a qualifier.
isWrittenName : String -> Bool
isWrittenName text = match reverse (split "." text)
  name :: qualifiers =>
    all isIdentChar (toList (stringToChars name)) && all isUpperName qualifiers
  [] => False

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
        readAs uri (repairedSource src) docs (text held =>
          jArray (inlayHints runtimeSrc coreSrc stdlibDir uri text held))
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
   `semanticLegend` / `semanticTokensOptions`).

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
--   8 namespace(a module's qualifier)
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
  "namespace",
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
  -- an import: outside its braces, and in them
  | MImport
  | MMembers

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
upperRole MImport = 8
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
nextMode (TExtern | TEffect) _ = MType
nextMode TImport _ = MImport
nextMode (TLBrace | TDotLBrace) MImport = MMembers
nextMode _ (mode@(MImport | MMembers)) = mode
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

-- `classify` of a token the tokens [rest] follow.  A qualifier is of no kind that its
-- place calls for: that is the name after its `.`.
classifyBefore : Token -> List Token -> SemCtx -> (Option Int, SemCtx)
classifyBefore (TUpper _) (TDot :: _) (SemCtx depth _ mode) =
  (Some 8, SemCtx depth False mode)
classifyBefore tok _ ctx = classify tok ctx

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
semToksOf arr (t :: ts) ((s, e) :: ps) ctx = match classifyBefore t ts ctx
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
      ("documentRangeFormattingProvider", JBool True),
      ("foldingRangeProvider", JBool True),
      ("workspaceSymbolProvider", JBool True),
      (
        "signatureHelpProvider",
        jObject [("triggerCharacters", jArray [JString " ", JString "("])],
      ),
      ("documentSymbolProvider", JBool True),
      ("definitionProvider", JBool True),
      ("documentHighlightProvider", JBool True),
      ("referencesProvider", JBool True),
      ("renameProvider", jObject [("prepareProvider", JBool True)]),
      ("hoverProvider", JBool True),
      (
        "completionProvider",
        jObject [("triggerCharacters", jArray [JString "."])],
      ),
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

-- What the analysis of [text] in the place of the document at [placement] says of it
-- (`driver.errors_beside`).  [text] is not the document's: the sources and trees the
-- session keeps by file are read and not added to.
judgeDocument : String ->
  String ->
  String ->
  Placement ->
  List (String, String) ->
  Docs ->
  String ->
  <IO> List Diag
judgeDocument runtimeSrc coreSrc stdlibDir placement opens docs text =
  match parseLocatedResult text
    Err _ => []
    Ok decls if anyImport decls =>
      let load =
        editorProjectLoad
          (shippedInputs stdlibDir runtimeSrc coreSrc)
          placement
          opens
          docs
      let read = load.plRead
      let entry = load.plEntry
      judgeQuery
        (stdlibExportsReader (placedRoots stdlibDir placement))
        (checkQuery
          { load |
            plCache = Ref !load.plCache,
            plParseCache = Ref !load.plParseCache,
            plRead = path => if path == entry then Some text else read path,
          }
          stdlibDir)
    Ok decls =>
      fst
        (singleDocumentDiagnostics runtimeSrc coreSrc stdlibDir placement decls)

-- The single-document or project analysis of a freshly-edited buffer.  A
-- buffer that does not parse is its errors (`errorsBeside`) and its project's
-- package graph judgement.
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
      let judge other =
        if isEmpty atDoc then
          judgeDocument runtimeSrc coreSrc stdlibDir placement opens docs other
        else
          []
      Analysis
        (project ++ own (errorsBeside judge "" text e ++ atDoc))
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
          let docId = documentId stdlibDir placement
          if report.trPartial.paModule == fileDriveName docId then
            Some (KeptOne text (reportEnv docId report))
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

-- What another program did to files: each open document that read one of them is
-- analysed again, and all of them when a file came or went or a manifest changed, since
-- what an import finds is then another matter.  A file open in the editor is read from
-- its buffer whatever is on disk.
handleWatchedFiles : String -> String -> String -> Json -> Docs -> <IO> Docs
handleWatchedFiles runtimeSrc coreSrc stdlibDir params docs =
  let (Docs xs ledger _ _ _ _ _) = docs
  let table = openTable xs
  let changes =
    option [] toList (asArray (fieldOr "changes" params))
      |> filterMap (change => do
        uri <- fieldStr "uri" change
        kind <- asInt (fieldOr "type" change)
        Some (uri, documentKey uri, kind))
      |> filter ((_, key, _) => isNone (docsLookup key table))
  let moves (uri, _, kind) = kind /= 2 || endsWith "/medaka.toml" uri
  let open = map fst xs
  let readers =
    if any moves changes then
      open
    else
      unique (flatMap ((uri, key, _) => readersOf uri key open ledger) changes)
  analyseReaders runtimeSrc coreSrc stdlibDir table readers docs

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
  toOption (readFile path)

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
        None => toOption (readFile path)

-- A syntax diagnostic on an open buffer that does not parse carries the
-- snapshot its code actions answer from.
shownJson : Docs -> String -> String -> List Diag -> List Json
shownJson docs uri text ds = match docsSnapshot uri docs
  Some snapshot if any isSyntaxDiag ds => match parseLocatedResult text
    Err e =>
      let failures = parseFailures text e
      flatMap
        (d => match head (filter (saidBy d) failures)
          Some failure =>
            [parseDiagnosticJson snapshot (wholeDocRange text) d failure]
          None => diagsToJson text [d])
        ds
    Ok _ => diagsToJson text ds
  _ => diagsToJson text ds

-- Whether [d] is the diagnostic of [failure].
saidBy : Diag -> ParseDiagnostic -> Bool
saidBy (Diag _ code _ at _ _ _) failure =
  code == Coded (diagnosticCode failure)
    && map startOf at == Some (startOf (diagnosticLoc failure))

startOf : Loc -> (Int, Int)
startOf (Loc _ line col _ _) = (line, col)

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
handleCodeAction : String -> Json -> Json -> Docs -> <IO> Docs
handleCodeAction stdlibDir id params docs =
  let (actions, left) = codeActionsFor stdlibDir params docs
  let shown = map (actionFor (editorCache docs).ecClient) actions
  writeMessage (responseMsg id (jArray shown))
  left

codeActionsFor : String -> Json -> Docs -> <IO> (List Json, Docs)
codeActionsFor stdlibDir params docs = match requestUri params
  None => ([], docs)
  Some uri => match (docsGet uri docs, docsSnapshot uri docs)
    (Some text, Some snapshot) => match bufferDecls text
      Err e => (parseErrorActions params snapshot text e, docs)
      Ok _ =>
        let (Docs xs ledger kept versions generations next cache) = docs
        let shown = shownTo uri (documentKey uri) ledger
        let range = fieldOr "range" params
        let context = fieldOr "context" params
        let imports =
          if kindAsked context quickFixKind then
            importActions
              cache.ecSymbols
              (_ => fst (projectDocument stdlibDir uri text docs))
              snapshot
              shown
              range
          else
            []
        let (actions, linted) =
          documentActions
            cache.ecLint
            snapshot
            (pathOfUri uri)
            shown
            range
            context
        (
          imports ++ actions,
          Docs xs ledger kept versions generations next { cache |
            ecLint = linted,
          },
        )
    _ => ([], docs)

-- The fixes of the syntax errors of [text], the first being [e], whose diagnostics the
-- request names as the server published them.
parseErrorActions : Json -> SourceSnapshot -> String -> ParseError -> List Json
parseErrorActions params snapshot text e =
  let index = indexSource text
  let context = fieldOr "context" params
  let diagnostics =
    fieldOr "diagnostics" context |> asArray |> map toList |> optionOr []
  let isNamed pd =
    let range = optionOr JNull (locToLspRange index (diagnosticLoc pd))
    any
      (actionDiagnosticMatches snapshot (codeText (diagnosticCode pd)) range)
      diagnostics
  if kindAsked context "quickfix" then
    parseDiagnosticActions snapshot (filter isNamed (parseFailures text e))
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

-- textDocument/rangeFormatting → the edits that format the declarations on the lines of
-- the range as formatting the document does.
handleRangeFormatting : Json -> Json -> Docs -> <IO> Unit
handleRangeFormatting idJson params docs =
  let edits = do
    src <- andThen (requestUri params) (uri => docsGet uri docs)
    let range = fieldOr "range" params
    first <- asInt (fieldOr "line" (fieldOr "start" range))
    last' <- asInt (fieldOr "line" (fieldOr "end" range))
    -- a range that ends at the start of a line does not have the line
    let isBefore = asInt (fieldOr "character" (fieldOr "end" range)) == Some 0
    let end = if isBefore && last' > first then last' else last' + 1
    Some (src, rangeEdits src (first + 1) end)
  let refusal = andThen (requestUri params) pinnedFormatRefusal
  match (edits, refusal)
    (None, _) => writeMessage (responseMsg idJson JNull)
    (Some (_, _ :: _), Some why) => writeMessage (errorMsg idJson (-32803) why)
    (Some (src, found), _) =>
      let index = indexSource src
      let place offset =
        option
          JNull
          (at => uncurry jPosition at)
          (offsetToUtf16Position index offset)
      writeMessage
        (responseMsg
          idJson
          (jArray
            (map
              ((from, to, new) => jObject [
                ("range", jObject [("start", place from), ("end", place to)]),
                ("newText", JString new),
              ])
              found)))

-- textDocument/foldingRange → FoldingRange[].
handleFoldingRange : Json -> Json -> Docs -> <IO> Unit
handleFoldingRange idJson params docs =
  let texts = do
    uri <- requestUri params
    src <- docsGet uri docs
    Some (unique (src :: toList (docsRepaired uri docs)))
  writeMessage (responseMsg idJson (option JNull foldingRanges texts))

-- workspace/symbol → SymbolInformation[], of the projects of the open documents and of
-- the folders the client has open.
handleWorkspaceSymbol : String -> Json -> Json -> Docs -> <IO> Unit
handleWorkspaceSymbol stdlibDir idJson params docs =
  let query = optionOr "" (fieldStr "query" params)
  let cache = editorCache docs
  let opened =
    map ((uri, src) => projectDocument stdlibDir uri src docs) (openDocs docs)
  let blank = ProjectDocument {
    prStdlib = stdlibDir,
    prRoot = "",
    prFile = "",
    prText = "",
    prBuffers = [],
  }
  let (anyDocument, names) = optionOr (blank, []) (head opened)
  let folders =
    filterMap
      (folder => match pathOfUri folder
        Some dir if manifestThere dir =>
          Some ({ anyDocument | prRoot = canonicalOrSelf dir })
        _ => None)
      cache.ecClient.clFolders
  let projects = uniqueOn (d => d.prRoot) (map fst opened ++ folders)
  let found =
    flatMap
      (project =>
        workspaceSymbols
          (snapshotOfDocument cache.ecSymbols project)
          (nameOfPath names)
          query)
      projects
  writeMessage (responseMsg idJson (jArray found))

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

-- The document [params] names, for an answer about the name under its cursor: the
-- project it is in with the texts the editor has open.  A document that names no file
-- is in a project of its own, over the library.
askedOf : String ->
  String ->
  String ->
  Json ->
  Docs ->
  <IO> Option (Asked, List (String, String))
askedOf runtimeSrc coreSrc stdlibDir params docs = do
  uri <- requestUri params
  src <- docsGet uri docs
  let (document, names) = projectDocument stdlibDir uri src docs
  asked <- askedIn runtimeSrc coreSrc stdlibDir uri document params docs
  Some (asked, names)

askedIn : String ->
  String ->
  String ->
  String ->
  ProjectDocument ->
  Json ->
  Docs ->
  <IO> Option Asked
askedIn runtimeSrc coreSrc stdlibDir uri document params docs = do
  (line, col) <- lspCursor params
  asked <- askedAt (editorCache docs).ecSymbols document line col
  Some (withReadType runtimeSrc coreSrc stdlibDir uri docs asked)

-- [asked] with the types of the records that the field it is about is read from in the
-- document, where the name may be several fields and the type is known.
withReadType : String ->
  String ->
  String ->
  String ->
  Docs ->
  Asked ->
  <IO> Asked
withReadType runtimeSrc coreSrc stdlibDir uri docs asked = match (
  undecidedReads asked,
  docsRepaired uri docs,
)
  (reads@(_ :: _), Some text) =>
    let env = readAs uri text docs (held docs2 =>
      hoverEnvFor runtimeSrc coreSrc stdlibDir uri held docs2)
    let scopes = scopesOfSource text
    let typed (loc, value) = do
      name <- value
      known <- env
      map (record => (loc, record)) (recordTypeOf scopes known name)
    let expressions = filter ((_, value) => isNone value) reads |> map fst
    let received = match expressions
      [] => []
      places =>
        let (bound, names) = withReceivers text places
        let records =
          boundRecords
            runtimeSrc
            coreSrc
            stdlibDir
            uri
            docs
            bound
            (map snd names)
        filterMap
          (((loc, _), (_, record)) => map (r => (loc, r)) record)
          (zip names records)
    withReads (filterMap typed reads ++ received) asked
  _ => asked

-- The record type of the value each of [names] is bound to in [text], a text of the
-- document [uri] that `withReceivers` made.
boundRecords : String ->
  String ->
  String ->
  String ->
  Docs ->
  String ->
  List String ->
  <IO> List (String, Option RecordType)
boundRecords runtimeSrc coreSrc stdlibDir uri docs text names = readAs
  uri
  text
  docs
  (held docs2 =>
    let env = hoverEnvFor runtimeSrc coreSrc stdlibDir uri held docs2
    let scopes = scopesOfSource text
    let record name = do
      known <- env
      binder <- head (flatMap (seen => bindersNamed seen name) (toList scopes))
      scheme <- binderScheme binder known.heLocals
      recordOf (LocalHit scheme)
    map (name => (name, record name)) names)

-- The document [uri] with the text [src] in its project, and the uri of each file
-- that is open.
projectDocument : String ->
  String ->
  String ->
  Docs ->
  <IO> (ProjectDocument, List (String, String))
projectDocument = projectDocumentOf docsRepaired

-- `projectDocument` with the text of each open file as [textIn] gives it.
projectDocumentOf : (String -> Docs -> <IO> Option String) ->
  String ->
  String ->
  String ->
  Docs ->
  <IO> (ProjectDocument, List (String, String))
projectDocumentOf textIn stdlibDir uri src docs =
  let (root, file) = match placementOf stdlibDir uri
    OnDisk path derived => (projectDirOf derived, ledgerKey path)
    NoFile _ => (unplacedRoot, unplacedFile)
  let names = ownFirst uri (openTable (openDocs docs))
  let buffers =
    filterMap
      ((key, name) =>
        map
          (text => (if name == uri then file else key, text))
          (textIn name docs))
      -- a file open under two names is read as [uri] names it
      (uniqueOn fst names)
  let document = ProjectDocument {
    prStdlib = stdlibDir,
    prRoot = root,
    prFile = file,
    prText = src,
    prBuffers = buffers,
  }
  (document, (file, uri) :: names)

-- The project a document that names no file is in, and its file there.
unplacedRoot : String
unplacedRoot = "untitled:"

unplacedFile : String
unplacedFile = "\{unplacedRoot}/buffer.mdk"

-- The zero-based line and UTF-16 column of a request.
lspCursor : Json -> Option (Int, Int)
lspCursor params =
  let position = fieldOr "position" params
  do
    line <- asInt (fieldOr "line" position)
    col <- asInt (fieldOr "character" position)
    Some (line, col)

-- The text of the document open under [uri] to look names up in, without what does not
-- parse of it.
docsRepaired : String -> Docs -> Option String
docsRepaired uri docs =
  let cache = editorCache docs
  map
    (src => match omLookup uri !cache.ecRepaired
      Some (held, repaired) if held == src => repaired
      _ =>
        let repaired = match bufferDecls src
          Ok _ => src
          Err _ => namesText src
        cache.ecRepaired := omInsert uri (src, repaired) !cache.ecRepaired
        repaired)
    (docsGet uri docs)

repairedSource : String -> String
repairedSource src = match bufferDecls src
  Ok _ => src
  Err _ => repairedText src

openDocs : Docs -> List (String, String)
openDocs (Docs xs _ _ _ _ _ _) = xs

editorCache : Docs -> EditorCache
editorCache (Docs _ _ _ _ _ _ cache) = cache

-- The Location of each of [sites], measured against the text the index was built from.
sitesJson : List (String, String) -> Asked -> List Site -> <IO> List Json
sitesJson names asked sites =
  let texts = Ref omEmpty
  let fileOf path = match omLookup path !texts
    Some known => known
    None =>
      let made = (nameOfPath names path, map indexSource (askedText asked path))
      texts := omInsert path made !texts
      made
  filterMap
    ((Site path loc) =>
      let (uri, index) = fileOf path
      map
        (range => jObject [("uri", JString uri), ("range", range)])
        (andThen index (i => locToLspRange i loc)))
    sites

-- textDocument/definition → Location[] or null.
handleDefinition : String ->
  String ->
  String ->
  Json ->
  Json ->
  Docs ->
  <IO> Unit
handleDefinition runtimeSrc coreSrc stdlibDir idJson params docs =
  let result = match askedOf runtimeSrc coreSrc stdlibDir params docs
    None => JNull
    Some (asked, names) => match sitesJson names asked (definitionSites asked)
      [] => JNull
      rows => jArray rows
  writeMessage (responseMsg idJson result)

-- textDocument/references → Location[], over the whole project the document is in; the
-- library's own files are not searched.
handleReferences : String ->
  String ->
  String ->
  Json ->
  Json ->
  Docs ->
  <IO> Unit
handleReferences runtimeSrc coreSrc stdlibDir idJson params docs =
  let result = match askedOf runtimeSrc coreSrc stdlibDir params docs
    None => []
    Some (asked, names) =>
      sitesJson names asked (referenceSites (includeDeclarationOf params) asked)
  writeMessage (responseMsg idJson (jArray result))

-- textDocument/documentHighlight → DocumentHighlight[], or null off a name.
handleHighlight : String ->
  String ->
  String ->
  Json ->
  Json ->
  Docs ->
  <IO> Unit
handleHighlight runtimeSrc coreSrc stdlibDir idJson params docs =
  let result = match askedOf runtimeSrc coreSrc stdlibDir params docs
    None => JNull
    Some (asked, _) =>
      let index = map indexSource (askedText asked (askedPath asked))
      let ranges =
        filterMap
          ((Site _ loc) => andThen index (i => locToLspRange i loc))
          (highlightSites asked)
      jArray (map (range => jObject [("range", range)]) ranges)
  writeMessage (responseMsg idJson result)

-- textDocument/prepareRename → the range and the text of the name, null where there is
-- none, or an error that says why the name cannot be changed.
handlePrepareRename : String ->
  String ->
  String ->
  Json ->
  Json ->
  Docs ->
  <IO> Unit
handlePrepareRename runtimeSrc coreSrc stdlibDir idJson params docs =
  let answer = do
    (_, asked, _) <- renameAsked runtimeSrc coreSrc stdlibDir params docs
    name <- renamable asked
    let text = optionOr "" (askedText asked (askedPath asked))
    Ok
      (jObject [
        ("range", jRangeOfLoc (indexSource text) (askedLoc asked)),
        ("placeholder", JString name),
      ])
  match answer
    Ok result => writeMessage (responseMsg idJson result)
    Err None => writeMessage (responseMsg idJson JNull)
    Err (Some why) => writeMessage (renameRefusal idJson why)

-- textDocument/rename → a WorkspaceEdit over the project, or an error that says why the
-- name keeps its spelling.
handleRename : String -> String -> String -> Json -> Json -> Docs -> <IO> Unit
handleRename runtimeSrc coreSrc stdlibDir idJson params docs =
  let profile = !selectedProfile
  let toolchain = Toolchain {
    tcStdlibDir = stdlibDir,
    tcRuntimeSrc = runtimeSrc,
    tcCoreSrc = coreSrc,
  }
  let answer = do
    (document, asked, names) <- mapErr
      (optionOr "no name of the program is there")
      (renameAsked runtimeSrc coreSrc stdlibDir params docs)
    let new = optionOr "" (fieldStr "newName" params)
    edits <- renameEdits
      toolchain
      (editorCache docs).ecSymbols
      document
      asked
      new
    let ofFile edit =
      let uri = nameOfPath names edit.fePath
      documentEdit uri (docsVersion uri docs) edit
    Ok (workspaceEdit (editorCache docs).ecClient (map ofFile edits))
  selectedProfile := profile
  match answer
    Ok result => writeMessage (responseMsg idJson result)
    Err why => writeMessage (renameRefusal idJson why)

renameRefusal : Json -> String -> Json
renameRefusal idJson why = errorMsg idJson (-32803) "Cannot rename: \{why}."

-- The name to rename, in the project with the open texts as they are: an edit is made
-- to the text the editor has, not to what was understood of it.
renameAsked : String ->
  String ->
  String ->
  Json ->
  Docs ->
  <IO> Result (Option String) (ProjectDocument, Asked, List (String, String))
renameAsked runtimeSrc coreSrc stdlibDir params docs = do
  uri <- okOr None (requestUri params)
  src <- okOr None (docsGet uri docs)
  _ <- mapErr
    (_ =>
      Some
        "the file does not parse as it is, so not every use of the name can be found: correct it first")
    (bufferDecls src)
  let (document, names) = projectDocumentOf docsGet stdlibDir uri src docs
  asked <- okOr
    None
    (askedIn runtimeSrc coreSrc stdlibDir uri document params docs)
  Ok (document, asked, names)

-- `params.context.includeDeclaration` (LSP `ReferenceContext`). Missing
-- `context`/field, or a non-bool value, defaults to `True` (F6, locked).
includeDeclarationOf : Json -> Bool
includeDeclarationOf params = match get "context" params
  None => True
  Some ctx => match get "includeDeclaration" ctx
    Some (JBool b) => b
    _ => True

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
    let next =
      handleRequest runtimeSrc coreSrc stdlibDir serverVersion id msg docs
    -- the answer is sent, so what it indexed can be written for the next server
    flushStores (editorCache next).ecSymbols
    Step next True
  (None, Some "exit") =>
    logLine "exit (clean shutdown)"
    Step docs False
  (None, _) =>
    Step (handleNotification runtimeSrc coreSrc stdlibDir msg docs) True

handleNotification : String -> String -> String -> Json -> Docs -> <IO> Docs
handleNotification runtimeSrc coreSrc stdlibDir msg docs =
  let params = fieldOr "params" msg
  match methodOf msg
    Some "initialized" =>
      if (editorCache docs).ecClient.clWatches then
        writeMessage
          (jObject [
            ("jsonrpc", JString "2.0"),
            ("id", JString "medaka-watched-files"),
            ("method", JString "client/registerCapability"),
            ("params", watchRegistration),
          ])
      docs
    Some "workspace/didChangeWatchedFiles" =>
      handleWatchedFiles runtimeSrc coreSrc stdlibDir params docs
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
      let (Docs xs ledger kept versions generations next cache) = docs
      Docs xs ledger kept versions generations next { cache |
        ecClient = clientOf params,
      }
    Some "textDocument/codeAction" =>
      handleCodeAction stdlibDir idJson params docs
    Some "textDocument/formatting" =>
      handleFormatting idJson params docs
      docs
    Some "textDocument/rangeFormatting" =>
      handleRangeFormatting idJson params docs
      docs
    Some "textDocument/foldingRange" =>
      handleFoldingRange idJson params docs
      docs
    Some "workspace/symbol" =>
      handleWorkspaceSymbol stdlibDir idJson params docs
      docs
    Some "textDocument/signatureHelp" =>
      handleSignatureHelp runtimeSrc coreSrc stdlibDir idJson params docs
      docs
    Some "textDocument/documentSymbol" =>
      handleDocumentSymbol idJson params docs
    Some "textDocument/definition" =>
      handleDefinition runtimeSrc coreSrc stdlibDir idJson params docs
      docs
    Some "textDocument/documentHighlight" =>
      handleHighlight runtimeSrc coreSrc stdlibDir idJson params docs
      docs
    Some "textDocument/references" =>
      handleReferences runtimeSrc coreSrc stdlibDir idJson params docs
      docs
    Some "textDocument/prepareRename" =>
      handlePrepareRename runtimeSrc coreSrc stdlibDir idJson params docs
      docs
    Some "textDocument/rename" =>
      handleRename runtimeSrc coreSrc stdlibDir idJson params docs
      docs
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

-- The body of the next message with what it parses to, or None at the end of the input
-- and at a message it cuts short.
readMessage : Unit -> <IO> Option (String, Result String Json)
readMessage _ = do
  length <- readHeaders 0
  body <- readExactly length
  let _ = logLine (stringConcat ["recv ", body])
  Some (body, parse body)

-- Whether more input has come: what a buffer of the C library holds is not seen.
inputWaiting : Unit -> <IO> Bool
inputWaiting _ = match ioPoll [|0|] [|1|] 0
  Ok ready => arrayAt 0 ready /= Some 0
  Err _ => False

-- The document a message gives a whole new text.
changedDocument : Result String Json -> Option String
changedDocument (Err _) = None
changedDocument (Ok msg) =
  if methodOf msg /= Some "textDocument/didChange" then
    None
  else do
    params <- get "params" msg
    _ <- lastChangeText (fieldOr "contentChanges" params)
    requestUri params

-- Handle one message: a body that is no JSON is answered, and the session goes on.
handled : String ->
  String ->
  String ->
  String ->
  Docs ->
  (String, Result String Json) ->
  <IO> Step
handled _ _ _ _ docs (body, Err why) =
  logLine "  parse-error: \{why}"
  writeMessage (errorMsg (requestIdIn body) (-32700) why)
  Step docs True
handled runtimeSrc coreSrc stdlibDir serverVersion docs (_, Ok msg) =
  let step = dispatch runtimeSrc coreSrc stdlibDir serverVersion msg docs
  logLine "  handled"
  step

-- The session loop: serve messages until `exit` or the end of the input.  A text that
-- the client's messages already replace is not analysed, and a request it has taken back is
-- not worked on: under fast typing the answers would come later with each key.
serve : String -> String -> String -> String -> Docs -> <IO> Unit
serve runtimeSrc coreSrc stdlibDir serverVersion docs0 = go docs0 []
  where
    go docs queued = match queued ++ waitingMessages (isEmpty queued)
      [] => ()
      message :: rest => serveOne docs message rest
    serveOne docs message rest =
      let isTakenBack = takenBack rest
      let nextChange = dropWhile (isTakenBack << snd) rest |> head |> map snd
      let changed = changedDocument (snd message)
      if isSome changed && andThen nextChange changedDocument == changed then
        logLine "  superseded"
        go docs rest
      else if isTakenBack (snd message) then
        each
          (id =>
            writeMessage (errorMsg id (-32800) "the request was cancelled"))
          (toList (requestIdOf (snd message)))
        go docs rest
      else match handled runtimeSrc coreSrc stdlibDir serverVersion docs message
        Step _ False => ()
        Step after True => go after rest

-- The messages that have come, or the next one when [wait] and none has.  None is the
-- end of the input.
waitingMessages : Bool -> <IO> List (String, Result String Json)
waitingMessages wait =
  if wait || inputWaiting () then match readMessage ()
    None => []
    Some message => message :: waitingMessages False
  else
    []

-- Whether a message is a request that one of [later] takes back, or takes one back.
takenBack : List (String, Result String Json) -> Result String Json -> Bool
takenBack later =
  let ids = filterMap (cancelledId << snd) later
  message => match requestIdOf message
    Some id => elem id ids
    None => isSome (cancelledId message)

requestIdOf : Result String Json -> Option Json
requestIdOf message = do
  request <- toOption message
  _ <- methodOf request
  get "id" request

cancelledId : Result String Json -> Option Json
cancelledId message = do
  notice <- toOption message
  if methodOf notice == Some "$/cancelRequest" then
    get "id" (fieldOr "params" notice)
  else
    None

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
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "strictDocumentSymbols" false) (mem "symbolsFromRecovered" false) (mem "innerDecl" false) (mem "jPosition" false) (mem "jRange" false))))
(DUse false (UseGroup ("tools" "snapshot_syntax") ((mem "PreparedSyntax" false) (mem "parseSnapshotSyntax" false) (mem "prepareSnapshotSyntaxWithCheckedDecls" false) (mem "defaultParseOptions" false) (mem "snapshotSyntaxSource" false))))
(DUse false (UseGroup ("tools" "syntax_cache") ((mem "SyntaxCache" false) (mem "emptySyntaxCache" false) (mem "defaultSyntaxCacheLimits" false) (mem "lookupSyntax" false) (mem "insertSyntax" false) (mem "invalidateSyntax" false))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "syntaxStructural" false) (mem "syntaxIndex" false) (mem "syntaxTokens" false) (mem "syntaxTokenSpans" false) (mem "SourceSpan" true))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "parsedDecls" false) (mem "parsedPositions" false))))
(DUse false (UseGroup ("tools" "lsp_diagnostics") ((mem "diagnosticJsonOr" false) (mem "diagnosticWithRange" false) (mem "parseDiagnosticJson" false) (mem "parseDiagnosticActions" false) (mem "snapshotJson" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SourceSnapshot" false) (mem "SourceRevision" true) (mem "SnapshotId" true) (mem "makeSnapshot" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "diagnosticCode" false) (mem "diagnosticLoc" false))))
(DUse false (UseGroup ("driver" "errors_beside") ((mem "errorsBeside" false))))
(DUse false (UseGroup ("driver" "parse_failures") ((mem "parseFailures" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "render" false) (mem "parse" false) (mem "get" false) (mem "asString" false) (mem "asInt" false) (mem "asArray" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "FactReceipt" false) (mem "shippedInputs" false) (mem "stdlibModuleParser" false) (mem "seedSessionFacts" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" true) (mem "DiagId" true) (mem "diagIdIsSyntax" false) (mem "eachPlace" false) (mem "Severity" true) (mem "mkDiag" false) (mem "fileFront" false) (mem "FrontOutput" true) (mem "analyzeProjectKeyedSources" false) (mem "SourcesAnalysis" true) (mem "loadErrorDiag" false) (mem "judgeQuery" false) (mem "withOverrideNotes" false) (mem "projectEntryAnalysisOr" false) (mem "ProjectLoad" true) (mem "rootsOwnership" false) (mem "checkQuery" false) (mem "GraphId" false) (mem "graphIdSame" false) (mem "stdlibExportsReader" false) (mem "clearProjectPassEntries" false) (mem "internalFrontWalk" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "LoadError" true) (mem "isPreludeFile" false) (mem "stdlibHolds" false) (mem "entryFileFrom" false) (mem "parseCachedLocated" false) (mem "retainParsed" false) (mem "clearLoadedSourceRecords" false) (mem "GraphJudged" false) (mem "judgeGraphFrom" false) (mem "overrideNotesOf" false) (mem "targetSearchRootsOf" false) (mem "loadErrorMessage" false) (mem "EntryTrust" true) (mem "entryTrustFrom" false) (mem "DerivedProject" true) (mem "deriveProject" false) (mem "projectDirOf" false) (mem "projectRootFrom" false) (mem "textEntry" false) (mem "namesPrelude" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageError" false) (mem "faultSites" false) (mem "faultManifests" false) (mem "rootDependent" false) (mem "graphPackages" false) (mem "rootPackageDir" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false) (mem "baseName" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "manifestThere" false))))
(DUse false (UseGroup ("tools" "lsp_actions") ((mem "KeptLint" false) (mem "codeActionKinds" false) (mem "documentActions" false) (mem "kindAsked" false) (mem "quickFixKind" false))))
(DUse false (UseGroup ("tools" "lsp_imports") ((mem "importActions" false))))
(DUse false (UseGroup ("tools" "format_range") ((mem "rangeEdits" false))))
(DUse false (UseGroup ("tools" "lsp_client") ((mem "Client" true) (mem "actionFor" false) (mem "clientOf" false) (mem "plainClient" false) (mem "watchRegistration" false) (mem "workspaceEdit" false))))
(DUse false (UseGroup ("tools" "lsp_folding") ((mem "foldingRanges" false))))
(DUse false (UseGroup ("tools" "lsp_signature") ((mem "signatureHelp" false))))
(DUse false (UseGroup ("tools" "lsp_symbols") ((mem "workspaceSymbols" false))))
(DUse false (UseGroup ("tools" "signature_site") ((mem "CallSite" true) (mem "callSiteAt" false))))
(DUse false (UseGroup ("tools" "lsp_publish") ((mem "Owner" true) (mem "Ledger" false) (mem "emptyLedger" false) (mem "withOwned" false) (mem "homing" false) (mem "closing" false) (mem "publications" false) (mem "readersOf" false) (mem "fileUri" false) (mem "uriLocalPath" false) (mem "uriSpellings" false) (mem "projectOwners" false) (mem "shownTo" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false) (mem "offsetToSourcePosition" false) (mem "offsetToUtf16Position" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "jRangeOfLoc" false) (mem "locToLspRange" false) (mem "lspPositionToOffset" false))))
(DUse false (UseGroup ("tools" "lsp_rename") ((mem "documentEdit" false) (mem "renamable" false) (mem "renameEdits" false))))
(DUse false (UseGroup ("tools" "change_check") ((mem "Toolchain" true))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "FileEdit" true))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfileIn" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseLocatedResult" false) (mem "parseWithPositionsOpt" false) (mem "positionsDecls" false) (mem "Positions" false) (mem "DeclPos" false) (mem "declPosLine" false) (mem "declPosNameLoc" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "fileDriveName" false) (mem "internalExterns" false) (mem "resolveFile" false) (mem "TrustClass" true))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "util") ((mem "utf8Len" false) (mem "startsWith" false) (mem "allList" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "split" false) (mem "splitOnce" false) (mem "stripCR" false) (mem "stripPrefix" false) (mem "indexOf" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("array") ((mem "get" false "arrayAt"))))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "compileOrPanic" false) (mem "find" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarStamped" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "corePrivateNames" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "headMonoNode" false))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "TypeScope" false) (mem "scopeOfFile" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" true) (mem "PartialAnalysis" true) (mem "ScopeNames" true) (mem "TcReport" true) (mem "ppPubScheme" false) (mem "pubSchemeIn" false) (mem "publishedEntrySchemes" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "withTargetRefusal" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false) (mem "checkOneReportK" false) (mem "entrySplit" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "BinderKind" true) (mem "FileScopes" false) (mem "bindersNamed" false) (mem "binderOf" false) (mem "buildScopes" false) (mem "isLocalBinder" false))))
(DUse false (UseGroup ("tools" "name_places") ((mem "NamePlace" true) (mem "isUpperName" false))))
(DUse false (UseGroup ("tools" "doctest_code") ((mem "placedCode" false))))
(DUse false (UseGroup ("tools" "doc") ((mem "docsAbove" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" true))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Session" false) (mem "Site" true) (mem "SymbolKind" true) (mem "flushStores" false) (mem "newSession" false))))
(DUse false (UseGroup ("tools" "lsp_names") ((mem "Asked" false) (mem "ProjectDocument" true) (mem "askedAt" false) (mem "askedLoc" false) (mem "askedPath" false) (mem "askedText" false) (mem "definitionSites" false) (mem "RecordType" true) (mem "describedAt" false) (mem "importedAs" false) (mem "highlightSites" false) (mem "moduleMembers" false) (mem "recordFields" false) (mem "referenceSites" false) (mem "snapshotOfDocument" false) (mem "undecidedReads" false) (mem "withReads" false))))
(DUse false (UseGroup ("tools" "receivers") ((mem "Receiver" true) (mem "boundReceiver" false) (mem "receivedValue" false) (mem "withReceivers" false))))
(DUse false (UseGroup ("tools" "source_repair") ((mem "namesText" false) (mem "repairedText" false) (mem "signaturesBut" false))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "anyScope" false))))
(DUse false (UseGroup ("tools" "completion_site") ((mem "CompletionSite" true) (mem "Wanted" true) (mem "completionSiteAt" false) (mem "localsInScope" false) (mem "receiverText" false))))
(DUse false (UseGroup ("list") ((mem "dropWhile" false) (mem "head" false) (mem "take" false) (mem "unique" false) (mem "zip" false) (mem "uniqueOn" false) (mem "maximumBy" false) (mem "partition" false) (mem "findMap" false) (mem "reverse" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TyConOrigin" true) (mem "locLine" false) (mem "Decl" true) (mem "ExternDecl" true) (mem "Ty" true) (mem "Loc" true) (mem "Variant" true) (mem "ConPayload" true) (mem "LetBind" true) (mem "UsePath" true))))
(DData Public "Docs" () ((variant "Docs" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Ledger") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kept"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Int") (TyCon "EditorCache")))) ())
(DData Abstract "EditorCache" () ((variant "EditorCache" (ConNamed (field "ecSyntax" (TyCon "SyntaxCache")) (field "ecFiles" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "FactReceipt"))))) (field "ecLint" (TyApp (TyCon "Option") (TyCon "KeptLint"))) (field "ecSymbols" (TyCon "Session")) (field "ecRepaired" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "String"))))) (field "ecClient" (TyCon "Client"))))) ())
(DData Abstract "Kept" () ((variant "KeptOne" (ConPos (TyCon "String") (TyCon "HoverEnv"))) (variant "KeptGraph" (ConPos (TyCon "String") (TyCon "GraphId") (TyCon "PartialAnalysis")))) ())
(DTypeSig true "emptyDocs" (TyCon "Docs"))
(DFunDef false "emptyDocs" () (EApp (EVar "docsWithFiles") (EVar "None")))
(DTypeSig false "docsWithFiles" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "FactReceipt")))) (TyCon "Docs")))
(DFunDef false "docsWithFiles" ((PVar "files")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EListLit)) (EVar "emptyLedger")) (EListLit)) (EListLit)) (EListLit)) (ELit (LInt 0))) (ERecordCreate "EditorCache" ((fa "ecSyntax" (EApp (EVar "emptySyntaxCache") (EVar "defaultSyntaxCacheLimits"))) (fa "ecFiles" (EVar "files")) (fa "ecLint" (EVar "None")) (fa "ecSymbols" (EApp (EVar "newSession") (ELit LUnit))) (fa "ecRepaired" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "ecClient" (EVar "plainClient"))))))
(DTypeSig true "docsPut" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyCon "Docs")))))
(DFunDef false "docsPut" ((PVar "uri") (PVar "src") (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EBinOp "::" (ETuple (EVar "uri") (EVar "src")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "xs")))) (EVar "ledger")) (EVar "kept")) (EVar "versions")) (EBinOp "::" (ETuple (EVar "uri") (EVar "next")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "generations")))) (EBinOp "+" (EVar "next") (ELit (LInt 1)))) (ERecordUpdate (EVar "cache") ((fa "ecSyntax" (EApp (EApp (EVar "invalidateSyntax") (EVar "uri")) (EFieldAccess (EVar "cache") "ecSyntax")))))))
(DTypeSig true "mcpDocumentKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "mcpDocumentKey" ((PVar "path")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EApp (EApp (EVar "startsWith") (ELit (LString "./"))) (EVar "path"))) (EApp (EApp (EVar "startsWith") (ELit (LString "../"))) (EVar "path"))) (EVar "path") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "None") () (EBinOp "++" (ELit (LString "./")) (EVar "path"))) (arm (PCon "Some" (PVar "slash")) () (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString ":"))) (EVar "path")) (arm (PCon "Some" (PVar "colon")) () (EIf (EBinOp "<" (EVar "colon") (EVar "slash")) (EBinOp "++" (ELit (LString "./")) (EVar "path")) (EVar "path"))) (arm (PCon "None") () (EVar "path"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "docsKeep" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Kept")) (TyFun (TyCon "Docs") (TyCon "Docs")))))
(DFunDef false "docsKeep" ((PVar "uri") (PVar "k") (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache"))) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "kept"))) (DoLet false false (PVar "kept2") (EMatch (EVar "k") (arm (PCon "Some" (PVar "v")) () (EBinOp "::" (ETuple (EVar "uri") (EVar "v")) (EVar "rest"))) (arm (PCon "None") () (EVar "rest")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "xs")) (EVar "ledger")) (EVar "kept2")) (EVar "versions")) (EVar "generations")) (EVar "next")) (EVar "cache")))))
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
(DTypeSig true "documentSymbols" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "documentSymbols" ((PVar "src")) (EApp (EVar "strictDocumentSymbols") (EVar "src")))
(DTypeSig false "docEnv" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "HoverEnv"))))))
(DFunDef false "docEnv" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "docId") (PVar "userRaw")) (EBlock (DoLet false false (PVar "walk") (EApp (EApp (EApp (EVar "internalFrontWalk") (EListLit)) (EVar "runtimeSrc")) (EVar "coreSrc"))) (DoLet false false (PVar "resolved") (EApp (EApp (EApp (EVar "resolveFile") (EVar "walk")) (EApp (EVar "fileDriveName") (EVar "docId"))) (EApp (EApp (EApp (EVar "desugarStamped") (EVar "docId")) (ELit (LString ""))) (EVar "userRaw")))) (DoExpr (EApp (EApp (EVar "reportEnv") (EVar "docId")) (EApp (EApp (EApp (EVar "checkOneReportK") (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit))) (EVar "False")) (EVar "resolved"))))))
(DTypeSig false "reportEnv" (TyFun (TyCon "String") (TyFun (TyCon "TcReport") (TyCon "HoverEnv"))))
(DFunDef false "reportEnv" ((PVar "docId") (PVar "report")) (EBlock (DoLet false false (PTuple (PVar "preludeSchemes") (PVar "ownSchemes") PWild PWild) (EApp (EVar "entrySplit") (EVar "report"))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "hoverEnvOf") (EVar "ownSchemes")) (EVar "preludeSchemes")) (EFieldAccess (EVar "report") "trPartial"))) (DoExpr (ERecordUpdate (EVar "env") ((fa "heTypeScope" (EApp (EApp (EVar "scopeOfFile") (EVar "docId")) (EFieldAccess (EVar "env") "heTypeScope"))))))))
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
(DFunDef false "hoverFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "sourceCursor") (EVar "src")) (EVar "params"))) (ELam ((PVar "cursor")) (EApp (EApp (EVar "writtenNameAt") (EApp (EVar "placedCode") (EVar "src"))) (EVar "cursor"))))) (DoExpr (EMatch (EVar "asked") (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "name")) () (EBlock (DoLet false false (PVar "prepared") (EApp (EApp (EVar "docsPrepare") (EVar "uri")) (EVar "docs"))) (DoLet false false (PVar "scopes") (EApp (EVar "scopesOf") (EApp (EApp (EApp (EVar "docsParsed") (EVar "uri")) (EVar "src")) (EVar "prepared")))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs"))) (DoLet false true (PVar "typedAs") (ELam ((PVar "spelled")) (EApp (EApp (EVar "$core.andThen") (EVar "env")) (ELam ((PVar "known")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "hoverSchemeAt") (EVar "scopes")) (EVar "known")) (EVar "spelled"))) (ELam ((PVar "hit")) (EApp (EVar "Some") (ETuple (EVar "hit") (EApp (EVar "displayText") (EApp (EApp (EVar "ppHoverScheme") (EFieldAccess (EVar "known") "heTypeScope")) (EVar "hit"))))))))))) (DoExpr (EMatch (EApp (EVar "typedAs") (EVar "name")) (arm (PCon "Some" (PTuple (PCon "LocalHit" PWild) (PVar "shown"))) () (ETuple (EApp (EApp (EVar "jHover") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "name") "wnText"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "")))) (ELit (LString ""))) (EVar "prepared"))) (arm (PVar "typed") () (EBlock (DoLet false false (PVar "about") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EApp (EVar "askedOf") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "prepared")))) (DoLet false false (PVar "declared") (EApp (EApp (EVar "andThen") (EVar "about")) (EApp (EVar "describedAt") (EVar "docsAbove")))) (DoLet false false (PVar "aliased") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "andThen") (EVar "about")) (EVar "importedAs"))) (ELam ((PVar "alias")) (EApp (EVar "typedAs") (ERecordUpdate (EVar "name") ((fa "wnText" (EVar "alias")))))))) (DoLet false false (PVar "unsettled") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortValue")) (EApp (EVar "isSome") (EApp (EVar "toOption") (EApp (EVar "bufferDecls") (EVar "src")))))) (DoLet false false (PVar "shown") (EMatch (ETuple (EApp (EApp (EVar "orElse") (EVar "typed")) (EVar "aliased")) (EVar "declared")) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "shown"))) PWild) () (EApp (EApp (EVar "jHover") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "name") "wnText"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "")))) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "snd")) (EVar "declared")))) (arm (PTuple (PCon "None") PWild) ((GBool (EVar "unsettled"))) (EVar "JNull")) (arm (PTuple (PCon "None") (PCon "Some" (PTuple (PVar "text") (PVar "doc")))) () (EApp (EApp (EVar "jHover") (EVar "text")) (EVar "doc"))) (arm (PTuple (PCon "None") (PCon "None")) () (EVar "JNull")))) (DoExpr (ETuple (EVar "shown") (EVar "prepared")))))))))))))
(DTypeSig false "jHover" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Json"))))
(DFunDef false "jHover" ((PVar "code") (PVar "doc")) (EBlock (DoLet false false (PVar "block") (EBinOp "++" (EBinOp "++" (ELit (LString "```medaka\n")) (EApp (EVar "$core.display") (EApp (EVar "displayText") (EVar "code")))) (ELit (LString "\n```")))) (DoLet false false (PVar "value") (EIf (EBinOp "==" (EVar "doc") (ELit (LString ""))) (EVar "block") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "block"))) (ELit (LString "\n\n"))) (EApp (EVar "$core.display") (EVar "doc"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "contents")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (ELit (LString "markdown")))) (ETuple (ELit (LString "value")) (EApp (EVar "JString") (EVar "value")))))))))))
(DTypeSig true "typeAtPoint" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))))))
(DFunDef false "typeAtPoint" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "filePath") (PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPoints") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "filePath")) (EVar "src")) (EVar "line")) (EListLit (EVar "col"))) (arm (PList (PVar "answer")) () (EVar "answer")) (arm PWild () (EVar "None"))))
(DTypeSig true "typeAtPoints" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))))))))))
(DFunDef false "typeAtPoints" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "filePath") (PVar "src") (PVar "line") (PVar "cols")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPointsWithIndex") (EApp (EVar "indexSource") (EVar "src"))) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "filePath")) (EVar "src")) (EVar "line")) (EVar "cols")))
(DTypeSig true "typeAtPointsWithIndex" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))))))))))
(DFunDef false "typeAtPointsWithIndex" ((PVar "index") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "filePath") (PVar "src") (PVar "line") (PVar "cols")) (EBlock (DoLet false false (PVar "tokens") (EApp (EVar "placedCode") (EVar "src"))) (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (ELam ((PVar "col")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "position")) (EApp (EApp (EVar "jPosition") (EVar "line")) (EVar "col"))))) (EApp (EVar "sourceCursorIndexed") (EVar "index"))) (EApp (EVar "flatMap") (EApp (EVar "writtenNameAt") (EVar "tokens")))))) (EVar "cols"))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EVar "isNone")) (EVar "names")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "None"))) (EVar "cols")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "mcpDocumentKey") (EVar "filePath"))) (DoLet false false (PVar "docs") (EApp (EApp (EApp (EVar "docsPut") (EVar "key")) (EVar "src")) (EVar "emptyDocs"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "key")) (EVar "src")) (EVar "docs")) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam (PWild) (EVar "None"))) (EVar "cols"))) (arm (PCon "Some" (PVar "env")) () (EBlock (DoLet false false (PVar "scopes") (EApp (EVar "scopesOf") (EApp (EVar "parseWithPositionsOpt") (EVar "src")))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "flatMap") (ELam ((PVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "hit")) (EApp (EVar "displayText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "name") "wnText"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppHoverScheme") (EFieldAccess (EVar "env") "heTypeScope")) (EVar "hit")))) (ELit (LString "")))))) (EApp (EApp (EApp (EVar "hoverSchemeAt") (EVar "scopes")) (EVar "env")) (EVar "name")))))) (EVar "names"))))))))))))
(DTypeSig false "hoverEnvFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "HoverEnv"))))))))))
(DFunDef false "hoverEnvFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "docs")) (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectEntryEnv") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs"))) (arm (PCon "Ok" (PVar "decls")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "docEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "decls")) (EVar "docs"))))))
(DTypeSig false "projectEntryEnv" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "HoverEnv"))))))))))
(DFunDef false "projectEntryEnv" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "docs")) (EBlock (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EVar "editorProjectLoad") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri"))) (EApp (EApp (EVar "openNamesOf") (EVar "uri")) (EVar "docs"))) (EVar "docs"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "pa")) (EApp (EApp (EApp (EVar "hoverEnvOf") (EApp (EVar "publishedEntrySchemes") (EFieldAccess (EVar "pa") "paSchemes"))) (EListLit)) (EVar "pa")))) (EApp (EApp (EApp (EVar "projectEntryAnalysisOr") (EApp (EVar "stdlibExportsReader") (EApp (EApp (EVar "placedRoots") (EVar "stdlibDir")) (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri"))))) (EApp (EApp (EApp (EVar "keptGraph") (EVar "uri")) (EVar "src")) (EVar "docs"))) (EVar "load"))))))
(DTypeSig false "editorProjectLoad" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Placement") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "ProjectLoad")))))))
(DFunDef false "editorProjectLoad" ((PVar "prelude") (PVar "placement") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "entryFile") (PVar "readIn")) (EApp (EApp (EVar "lspEntryReadIn") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement"))) (DoLet false false (PVar "read") (EApp (EApp (EVar "readIn") (EVar "opens")) (EVar "docs"))) (DoLet false false (PCon "Docs" PWild PWild PWild PWild PWild PWild (PVar "cache")) (EVar "docs")) (DoLet false false (PVar "notice") (ELam ((PVar "msg")) (EApp (EVar "writeMessage") (EApp (EApp (EVar "notificationMsg") (ELit (LString "window/logMessage"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EVar "msg"))))))))) (DoLet false false (PVar "roots") (EMatch (EVar "placement") (arm (PCon "OnDisk" PWild (PVar "derived")) () (EListLit (EApp (EVar "projectDirOf") (EVar "derived")) (EFieldAccess (EVar "prelude") "pnStdlibDir"))) (arm (PCon "NoFile" PWild) () (EListLit (EFieldAccess (EVar "prelude") "pnStdlibDir"))))) (DoLet false false (PVar "ownership") (EApp (EApp (EVar "rootsOwnership") (EVar "entryFile")) (EVar "roots"))) (DoLet false false (PVar "prepare") (ELam ((PVar "receipts") (PVar "mods")) (EBlock (DoLet false false (PTuple (PVar "flat") (PVar "owned")) (EApp (EVar "ownership") (EVar "mods"))) (DoLet false false (PVar "files") (EApp (EApp (EApp (EApp (EApp (EVar "seedSessionFacts") (EVar "receipts")) (EVar "notice")) (EVar "prelude")) (EVar "owned")) (EVar "mods"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flat")) (EVar "owned")) (EVar "files")))))) (DoExpr (ERecordCreate "ProjectLoad" ((fa "plCache" (EVar "projectCache")) (fa "plParseCache" (EVar "projectParseCache")) (fa "plParse" (EApp (EApp (EApp (EVar "stdlibModuleParser") (EVar "True")) (EVar "notice")) (EVar "prelude"))) (fa "plFacts" (EApp (EApp (EVar "map") (EVar "prepare")) (EFieldAccess (EVar "cache") "ecFiles"))) (fa "plOwnership" (EVar "ownership")) (fa "plRead" (EVar "read")) (fa "plEntry" (EVar "entryFile")) (fa "plRoots" (EVar "roots")) (fa "plRuntimeSrc" (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (fa "plCoreSrc" (EFieldAccess (EVar "prelude") "pnCoreSrc")))))))
(DTypeSig false "keptGraph" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyCon "GraphId") (TyApp (TyCon "Option") (TyCon "PartialAnalysis")))))))
(DFunDef false "keptGraph" ((PVar "uri") (PVar "src") (PVar "docs") (PVar "current")) (EMatch (EApp (EApp (EVar "docsKept") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PCon "KeptGraph" (PVar "keptSrc") (PVar "keptId") (PVar "pa"))) () (EIf (EBinOp "&&" (EBinOp "==" (EVar "keptSrc") (EVar "src")) (EApp (EApp (EVar "graphIdSame") (EVar "keptId")) (EVar "current"))) (EApp (EVar "Some") (EVar "pa")) (EVar "None"))) (arm PWild () (EVar "None"))))
(DData Private "HoverHit" () ((variant "EnvHit" (ConPos (TyCon "PubScheme"))) (variant "LocalHit" (ConPos (TyCon "PubScheme"))) (variant "SeedHit" (ConPos (TyCon "PubScheme")))) ())
(DData Private "WrittenName" () ((variant "WrittenName" (ConNamed (field "wnText" (TyCon "String")) (field "wnLoc" (TyCon "Loc")) (field "wnQualified" (TyApp (TyCon "Option") (TyCon "String"))) (field "wnHead" (TyCon "Bool")) (field "wnSort" (TyCon "NameSort"))))) ())
(DData Private "NameSort" () ((variant "SortValue" (ConPos)) (variant "SortConstructor" (ConPos)) (variant "SortType" (ConPos)) (variant "SortField" (ConPos)) (variant "SortQualifier" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NameSort")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SortValue") (PCon "SortValue")) () (EVar "True")) (arm (PTuple (PCon "SortConstructor") (PCon "SortConstructor")) () (EVar "True")) (arm (PTuple (PCon "SortType") (PCon "SortType")) () (EVar "True")) (arm (PTuple (PCon "SortField") (PCon "SortField")) () (EVar "True")) (arm (PTuple (PCon "SortQualifier") (PCon "SortQualifier")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "nameSort" (TyFun (TyCon "Tok") (TyFun (TyCon "NamePlace") (TyCon "NameSort"))))
(DFunDef false "nameSort" ((PVar "tok") (PVar "place")) (EBlock (DoLet false false (PVar "upper") (EApp (EVar "isUpperName") (EFieldAccess (EVar "tok") "tkText"))) (DoExpr (EMatch (EVar "place") (arm PWild ((GBool (EFieldAccess (EVar "tok") "tkQualifier"))) (EVar "SortQualifier")) (arm (POr (PCon "PlaceType") (PCon "PlaceTypeHead")) () (EVar "SortType")) (arm (PCon "PlaceField") () (EVar "SortField")) (arm (PCon "PlaceImport") ((GBool (EVar "upper"))) (EVar "SortType")) (arm PWild ((GBool (EVar "upper"))) (EVar "SortConstructor")) (arm PWild () (EVar "SortValue"))))))
(DTypeSig false "writtenNameAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Tok") (TyCon "NamePlace"))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "WrittenName")))))
(DFunDef false "writtenNameAt" ((PVar "tokens")) (EApp (EVar "nameCovering") (EApp (EVar "writtenNames") (EVar "tokens"))))
(DTypeSig false "nameCovering" (TyFun (TyApp (TyCon "List") (TyCon "WrittenName")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "WrittenName")))))
(DFunDef false "nameCovering" ((PVar "names") (PTuple (PVar "line") (PVar "col"))) (EApp (EApp (EVar "findMap") (ELam ((PVar "name")) (EMatch (EFieldAccess (EVar "name") "wnLoc") (arm (PCon "Loc" PWild (PVar "l") (PVar "c") PWild (PVar "ec")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "l") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EBinOp "<=" (EVar "c") (EVar "col"))) (EBinOp "<=" (EVar "col") (EVar "ec"))))) (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))) (EVar "names")))
(DTypeSig false "writtenNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Tok") (TyCon "NamePlace"))) (TyApp (TyCon "List") (TyCon "WrittenName"))))
(DFunDef false "writtenNames" ((PVar "tokens")) (ELetGroup ((lgb "go" (clause (PWild PWild (PVar "names") (PList)) (EApp (EVar "reverse") (EVar "names"))) (clause ((PVar "before") (PVar "above") (PVar "names") (PCons (PTuple (PVar "tok") (PVar "place")) (PVar "rest"))) (EBlock (DoLet false false (PVar "line") (EApp (EVar "locLine") (EFieldAccess (EVar "tok") "tkLoc"))) (DoLet false false (PVar "qualifier") (EIf (EBinOp "&&" (EFieldAccess (EVar "tok") "tkAfterDot") (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkPath"))) (EVar "before") (EVar "None"))) (DoLet false false (PVar "name") (ERecordCreate "WrittenName" ((fa "wnText" (EFieldAccess (EVar "tok") "tkText")) (fa "wnLoc" (EFieldAccess (EVar "tok") "tkLoc")) (fa "wnQualified" (EApp (EApp (EVar "map") (ELam ((PVar "q")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "tok") "tkText"))) (ELit (LString ""))))) (EVar "qualifier"))) (fa "wnHead" (EBinOp "&&" (EBinOp "<" (EVar "above") (EVar "line")) (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkInBrace")))) (fa "wnSort" (EIf (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "tok") "tkAfterDot") (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkPath"))) (EApp (EVar "isNone") (EVar "qualifier"))) (EVar "SortField") (EApp (EApp (EVar "nameSort") (EVar "tok")) (EVar "place"))))))) (DoLet false false (PVar "next") (EIf (EFieldAccess (EVar "tok") "tkQualifier") (EApp (EVar "Some") (EFieldAccess (EVar "tok") "tkText")) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "next")) (EVar "line")) (EBinOp "::" (EVar "name") (EVar "names"))) (EVar "rest"))))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "None")) (ELit (LInt 0))) (EListLit)) (EVar "tokens"))))
(DTypeSig false "scopesOf" (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyApp (TyCon "Option") (TyCon "FileScopes"))))
(DFunDef false "scopesOf" () (EApp (EVar "map") (ELam ((PTuple (PVar "decls") PWild)) (EApp (EVar "buildScopes") (EVar "decls")))))
(DTypeSig false "hoverSchemeAt" (TyFun (TyApp (TyCon "Option") (TyCon "FileScopes")) (TyFun (TyCon "HoverEnv") (TyFun (TyCon "WrittenName") (TyApp (TyCon "Option") (TyCon "HoverHit"))))))
(DFunDef false "hoverSchemeAt" ((PVar "scopes") (PVar "env") (PVar "name")) (EMatch (EFieldAccess (EVar "name") "wnQualified") (arm PWild ((GBool (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortField")) (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortType"))))) (EVar "None")) (arm PWild ((GBool (EApp (EVar "isUpperName") (EFieldAccess (EVar "name") "wnText")))) (EIf (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortConstructor")) (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EApp (EFieldAccess (EVar "env") "heNames") (ELit LUnit)) "snCtors") (EApp (EVar "lookupSchemeL") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "name") "wnText")) (EFieldAccess (EVar "name") "wnQualified")))) (EApp (EVar "map") (EVar "EnvHit"))) (EVar "None"))) (arm (PCon "Some" (PVar "qualified")) () (EApp (EApp (EVar "globalScheme") (EVar "qualified")) (EVar "env"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "flatMap") (EApp (EVar "localBinderAt") (EVar "name"))) (EVar "scopes")) (arm (PCon "Some" (PVar "binder")) () (EApp (EApp (EVar "map") (EVar "LocalHit")) (EApp (EApp (EVar "binderScheme") (EVar "binder")) (EFieldAccess (EVar "env") "heLocals")))) (arm (PCon "None") () (EApp (EApp (EVar "globalScheme") (EFieldAccess (EVar "name") "wnText")) (EVar "env")))))))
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
(DTypeSig false "handleHover" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))))
(DFunDef false "handleHover" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "updated")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "src")) () (EBlock (DoExpr (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")))) (DoLet false false (PVar "text") (EApp (EVar "repairedSource") (EVar "src"))) (DoExpr (EIf (EBinOp "==" (EVar "text") (EVar "src")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "params")) (EVar "docs")) (EBlock (DoLet false false (PVar "answer") (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "text")) (EVar "docs")) (ELam ((PVar "held") (PVar "docs2")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "held")) (EVar "params")) (EVar "docs2")))))) (DoExpr (ETuple (EVar "answer") (EVar "docs")))))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (DoExpr (EVar "updated"))))
(DData Private "Offer" () ((variant "Offer" (ConPos (TyCon "String") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "PubScheme"))))) ())
(DTypeSig false "kindFunction" (TyCon "Int"))
(DFunDef false "kindFunction" () (ELit (LInt 3)))
(DTypeSig false "kindConstructor" (TyCon "Int"))
(DFunDef false "kindConstructor" () (ELit (LInt 4)))
(DTypeSig false "kindModule" (TyCon "Int"))
(DFunDef false "kindModule" () (ELit (LInt 9)))
(DTypeSig false "kindField" (TyCon "Int"))
(DFunDef false "kindField" () (ELit (LInt 5)))
(DTypeSig false "kindVariable" (TyCon "Int"))
(DFunDef false "kindVariable" () (ELit (LInt 6)))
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
(DFunDef false "offersAt" ((PVar "place") (PVar "names") (PVar "values")) (ELetGroup ((lgb "valueOffers" (clause () (EApp (EApp (EVar "schemeOffers") (EVar "kindFunction")) (EVar "values"))))) (EMatch (EVar "place") (arm (PCon "PlaceValue") () (EBinOp "++" (EVar "valueOffers") (EApp (EApp (EVar "schemeOffers") (EVar "kindConstructor")) (EFieldAccess (EVar "names") "snCtors")))) (arm (PCon "PlaceType") () (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "plainOffers") (EVar "kindType")) (EFieldAccess (EVar "names") "snTypes")) (EApp (EApp (EVar "plainOffers") (EVar "kindInterface")) (EFieldAccess (EVar "names") "snIfaces"))) (EApp (EApp (EVar "plainOffers") (EVar "kindLabel")) (EFieldAccess (EVar "names") "snLabels")))) (arm (POr (PCon "PlaceTypeHead") (PCon "PlaceConstructor") (PCon "PlaceField") (PCon "PlaceImport")) () (EListLit)))))
(DTypeSig false "schemeOffers" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "schemeOffers" ((PVar "kind")) (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "scheme"))) (EApp (EApp (EApp (EVar "Offer") (EVar "n")) (EVar "kind")) (EApp (EVar "Some") (EVar "scheme"))))))
(DTypeSig false "plainOffers" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "plainOffers" ((PVar "kind")) (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "Offer") (EVar "n")) (EVar "kind")) (EVar "None")))))
(DTypeSig false "completionFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Json"))))))))))
(DFunDef false "completionFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "params") (PVar "docs")) (EMatch (EApp (EApp (EVar "lspPositionToOffset") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "position"))) (EVar "params"))) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "offset")) ((GBool (EBinOp "&&" (EApp (EApp (EVar "isTyped") (ELit (LString "."))) (EVar "params")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EApp (EApp (EVar "max") (ELit (LInt 0))) (EBinOp "-" (EVar "offset") (ELit (LInt 2))))) (EVar "offset")) (EVar "src")) (ELit (LString "..")))))) (EApp (EVar "jArray") (EListLit))) (arm (PCon "Some" (PVar "offset")) () (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "completionSiteAt") (EVar "src")) (EVar "offset"))) (DoLet false false (PTuple (PVar "scope") (PVar "offers")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "offersFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "site")) (EVar "docs"))) (DoExpr (EApp (EVar "jArray") (EApp (EApp (EApp (EVar "filterCompletions") (EVar "scope")) (EFieldAccess (EVar "site") "stPrefix")) (EVar "offers"))))))))
(DTypeSig false "isTyped" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Bool"))))
(DFunDef false "isTyped" ((PVar "char") (PVar "params")) (EBinOp "==" (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "context"))) (EVar "params"))) (EApp (EVar "fieldStr") (ELit (LString "triggerCharacter")))) (EApp (EVar "Some") (EVar "char"))))
(DTypeSig false "offersFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CompletionSite") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "TypeScope") (TyApp (TyCon "List") (TyCon "Offer"))))))))))))
(DFunDef false "offersFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "site") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "document") PWild) (EApp (EApp (EApp (EApp (EVar "projectDocument") (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs"))) (DoLet false false (PVar "session") (EFieldAccess (EApp (EVar "editorCache") (EVar "docs")) "ecSymbols")) (DoLet false true (PVar "checked") (ELam ((PVar "text")) (EApp (EApp (EVar "signaturesBut") (EApp (EVar "fst") (EFieldAccess (EVar "site") "stAt"))) (EApp (EVar "repairedSource") (EVar "text"))))) (DoLet false false (PVar "whole") (EIf (EApp (EApp (EApp (EVar "isChecked") (EVar "uri")) (EVar "src")) (EVar "docs")) (EVar "src") (EApp (EVar "checked") (EFieldAccess (EVar "site") "stText")))) (DoLet false true (PVar "envOf") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "whole")) (EVar "docs")) (ELam ((PVar "text") (PVar "held")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "completionEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "text")) (EVar "held")))))) (DoLet false true (PVar "fieldsOf") (ELam ((PVar "record")) (EApp (EApp (EVar "plainOffers") (EVar "kindField")) (EApp (EApp (EApp (EVar "recordFields") (EVar "session")) (EVar "document")) (EVar "record"))))) (DoExpr (EMatch (EFieldAccess (EVar "site") "stWanted") (arm (PCon "Unknown") () (ETuple (EVar "anyScope") (EListLit))) (arm (PCon "MemberOf" (PVar "spelling")) () (EBlock (DoLet false true (PVar "offer") (ELam ((PTuple (PVar "name") (PVar "kind"))) (EApp (EApp (EApp (EVar "Offer") (EVar "name")) (EApp (EVar "memberKind") (EVar "kind"))) (EVar "None")))) (DoLet false false (PTuple (PVar "asked") PWild) (EApp (EApp (EApp (EApp (EVar "projectDocument") (EVar "stdlibDir")) (EVar "uri")) (EFieldAccess (EVar "site") "stText")) (EApp (EApp (EApp (EVar "docsPut") (EVar "uri")) (EFieldAccess (EVar "site") "stText")) (EVar "docs")))) (DoExpr (ETuple (EVar "anyScope") (EApp (EApp (EVar "map") (EVar "offer")) (EApp (EApp (EApp (EVar "moduleMembers") (EVar "session")) (EVar "asked")) (EVar "spelling"))))))) (arm (PCon "LabelOf" (PVar "constructor")) () (ETuple (EVar "anyScope") (EApp (EVar "fieldsOf") (EApp (EVar "Written") (EVar "constructor"))))) (arm (PCon "FieldOf" (PVar "receiver")) () (EBlock (DoLet false false (PVar "record") (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "receiverText") (EVar "site")) (EVar "receiver"))) (ELam ((PVar "text")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "boundRecords") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "docs")) (EApp (EVar "checked") (EVar "text"))) (EListLit (EApp (EVar "receivedValue") (ELit (LInt 0))))) (EVar "head")) (EApp (EApp (EVar "option") (EVar "None")) (EVar "snd")))))) (DoExpr (ETuple (EVar "anyScope") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "fieldsOf")) (EVar "record")))))) (arm (PCon "NameIn" (PVar "place") (PVar "qualifier")) () (EMatch (EApp (EVar "envOf") (ELit LUnit)) (arm (PCon "None") () (ETuple (EVar "anyScope") (EListLit))) (arm (PCon "Some" (PTuple (PVar "env") (PVar "values"))) () (EBlock (DoLet false false (PVar "locals") (EIf (EBinOp "&&" (EBinOp "==" (EVar "place") (EVar "PlaceValue")) (EApp (EVar "isNone") (EVar "qualifier"))) (EApp (EApp (EVar "localOffers") (EVar "env")) (EApp (EVar "localsInScope") (EVar "site"))) (EListLit))) (DoLet false false (PVar "known") (EApp (EApp (EApp (EVar "offersAt") (EVar "place")) (EApp (EFieldAccess (EVar "env") "heNames") (ELit LUnit))) (EVar "values"))) (DoLet false false (PVar "offered") (EBinOp "++" (EBinOp "++" (EVar "locals") (EApp (EVar "qualifiersOf") (EVar "known"))) (EVar "known"))) (DoExpr (ETuple (EFieldAccess (EVar "env") "heTypeScope") (EApp (EApp (EApp (EVar "option") (EVar "offered")) (ELam ((PVar "q")) (EApp (EApp (EVar "qualifiedOffers") (EVar "q")) (EVar "offered")))) (EVar "qualifier"))))))))))))
(DTypeSig false "isChecked" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyCon "Bool")))))
(DFunDef false "isChecked" ((PVar "uri") (PVar "src") (PVar "docs")) (EMatch (EApp (EApp (EVar "docsKept") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (POr (PCon "KeptOne" (PVar "text") PWild) (PCon "KeptGraph" (PVar "text") PWild PWild))) () (EBinOp "==" (EVar "text") (EVar "src"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "qualifiersOf" (TyFun (TyApp (TyCon "List") (TyCon "Offer")) (TyApp (TyCon "List") (TyCon "Offer"))))
(DFunDef false "qualifiersOf" ((PVar "offers")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "offers") (EApp (EVar "filterMap") (ELam ((PCon "Offer" (PVar "name") PWild PWild)) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "splitOnce") (ELit (LString "."))) (EVar "name")))))) (EVar "unique")) (EApp (EVar "plainOffers") (EVar "kindModule"))))
(DTypeSig false "localOffers" (TyFun (TyCon "HoverEnv") (TyFun (TyApp (TyCon "List") (TyCon "Binder")) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "localOffers" ((PVar "env")) (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EApp (EApp (EVar "Offer") (EFieldAccess (EVar "b") "binderName")) (EVar "kindVariable")) (EApp (EApp (EVar "binderScheme") (EVar "b")) (EFieldAccess (EVar "env") "heLocals"))))))
(DTypeSig false "memberKind" (TyFun (TyCon "SymbolKind") (TyCon "Int")))
(DFunDef false "memberKind" ((PCon "KindType")) (EVar "kindType"))
(DFunDef false "memberKind" ((PCon "KindInterface")) (EVar "kindInterface"))
(DFunDef false "memberKind" ((PCon "KindEffect")) (EVar "kindLabel"))
(DFunDef false "memberKind" (PWild) (EVar "kindFunction"))
(DTypeSig false "recordTypeOf" (TyFun (TyApp (TyCon "Option") (TyCon "FileScopes")) (TyFun (TyCon "HoverEnv") (TyFun (TyCon "Tok") (TyApp (TyCon "Option") (TyCon "RecordType"))))))
(DFunDef false "recordTypeOf" ((PVar "scopes") (PVar "env") (PVar "tok")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EApp (EVar "writtenNames") (EListLit (ETuple (EVar "tok") (EVar "PlaceValue")))))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "hoverSchemeAt") (EVar "scopes")) (EVar "env")) (EVar "name"))) (ELam ((PVar "hit")) (EApp (EVar "recordOf") (EVar "hit")))))))
(DTypeSig false "recordOf" (TyFun (TyCon "HoverHit") (TyApp (TyCon "Option") (TyCon "RecordType"))))
(DFunDef false "recordOf" ((POr (PCon "EnvHit" (PVar "p")) (PCon "LocalHit" (PVar "p")) (PCon "SeedHit" (PVar "p")))) (EBlock (DoLet false false (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t")) (EFieldAccess (EVar "p") "psScheme")) (DoExpr (EMatch (EApp (EVar "headMonoNode") (EVar "t")) (arm (PCon "TCon" (PVar "name") (PCon "OriginModule" (PVar "declarer"))) () (EApp (EVar "Some") (EApp (EApp (EVar "DeclaredIn") (EVar "declarer")) (EVar "name")))) (arm (PCon "TCon" (PVar "name") PWild) () (EApp (EVar "Some") (EApp (EVar "Written") (EVar "name")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "scopesOfSource" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "FileScopes"))))
(DFunDef false "scopesOfSource" ((PVar "text")) (EApp (EVar "scopesOf") (EApp (EVar "parseWithPositionsOpt") (EVar "text"))))
(DTypeSig false "readAs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyVar "a")))) (TyEffect ("IO") None (TyVar "a")))))))
(DFunDef false "readAs" ((PVar "uri") (PVar "text") (PVar "docs") (PVar "ask")) (EIf (EBinOp "==" (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (EApp (EVar "Some") (EVar "text"))) (EApp (EApp (EVar "ask") (EVar "text")) (EVar "docs")) (EBlock (DoLet false false (PVar "held") (EUnOp "!" (EVar "projectCache"))) (DoLet false false (PVar "answer") (EApp (EApp (EVar "ask") (EVar "text")) (EApp (EApp (EApp (EVar "docsPut") (EVar "uri")) (EVar "text")) (EVar "docs")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EVar "held"))) (DoExpr (EVar "answer")))))
(DTypeSig false "qualifiedOffers" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Offer")) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "qualifiedOffers" ((PVar "q")) (EApp (EVar "filterMap") (ELam ((PCon "Offer" (PVar "name") (PVar "kind") (PVar "scheme"))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "Offer") (EVar "n")) (EVar "kind")) (EVar "scheme")))) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString ".")))) (EVar "name"))))))
(DTypeSig false "completionEnvFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "HoverEnv") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))))))))))))
(DFunDef false "completionEnvFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "docs")) (ELetGroup ((lgb "trust" (clause () (EApp (EApp (EVar "placedTrust") (EVar "stdlibDir")) (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri"))))) (lgb "primitives" (clause () (EIf (EFieldAccess (EVar "trust") "etTrusted") (EListLit) (EVar "internalExterns")))) (lgb "private" (clause () (EApp (EApp (EVar "omFromNames") (EVar "primitives")) (EApp (EVar "corePrivateNames") (EApp (EVar "desugaredPrelude") (EVar "coreSrc")))))) (lgb "offered" (clause ((PVar "imported")) (EApp (EVar "filter") (ELam ((PTuple (PVar "name") PWild)) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "$"))) (EVar "name"))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "imported")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "private")))))))))) (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EApp (EApp (EVar "map") (ELam ((PVar "env")) (ETuple (EVar "env") (EBinOp "++" (EFieldAccess (EVar "env") "heSchemes") (EApp (EApp (EVar "offered") (EFieldAccess (EVar "env") "heImported")) (EBinOp "++" (EFieldAccess (EVar "env") "hePrelude") (EFieldAccess (EVar "env") "heSeed"))))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectEntryEnv") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "docEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "decls")) (EVar "docs"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "env") (EBinOp "++" (EFieldAccess (EVar "env") "heSchemes") (EApp (EApp (EVar "offered") (EVar "omEmpty")) (EBinOp "++" (EFieldAccess (EVar "env") "hePrelude") (EFieldAccess (EVar "env") "heSeed"))))))))))))
(DTypeSig false "handleCompletion" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "handleCompletion" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "src")) () (EBlock (DoExpr (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "completionFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "params")) (EVar "docs"))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
(DTypeSig false "handleSignatureHelp" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "handleSignatureHelp" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "requestUri") (EVar "params"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lspPositionToOffset") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "position"))) (EVar "params")))) (ELam ((PVar "offset")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "callSiteAt") (EVar "src")) (EVar "offset"))) (ELam ((PVar "call")) (ELet false PWild (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "calledType") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "offset")) (EVar "call")) (EVar "docs"))) (ELam ((PVar "type'")) (EApp (EApp (EApp (EApp (EVar "signatureHelp") (EFieldAccess (EFieldAccess (EApp (EVar "editorCache") (EVar "docs")) "ecClient") "clOffsets")) (EApp (EApp (EApp (EVar "stringSlice") (EFieldAccess (EVar "call") "caFrom")) (EFieldAccess (EVar "call") "caTo")) (EVar "src"))) (EVar "type'")) (EFieldAccess (EVar "call") "caArgument")))))))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EVar "result")))))))
(DTypeSig false "calledType" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "CallSite") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))))))
(DFunDef false "calledType" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "offset") (PVar "call") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EApp (EVar "indexSource") (EVar "src"))) (EFieldAccess (EVar "call") "caTo"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "line") (PVar "col")) () (ELet false (PVar "isName") (EApp (EVar "isWrittenName") (EApp (EApp (EApp (EVar "stringSlice") (EFieldAccess (EVar "call") "caFrom")) (EFieldAccess (EVar "call") "caTo")) (EVar "src"))) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "&&" (EVar "isName") (EApp (EApp (EApp (EVar "isChecked") (EVar "uri")) (EVar "src")) (EVar "docs"))) (EApp (EVar "Some") (ETuple (EVar "src") (ELit (LInt 0)))) (EBlock (DoLet false false (PVar "applied") (ERecordCreate "Receiver" ((fa "reWhole" (EFieldAccess (EVar "call") "caFrom")) (fa "reFrom" (EFieldAccess (EVar "call") "caFrom")) (fa "reTo" (EFieldAccess (EVar "call") "caTo"))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "bound")) (ETuple (EApp (EApp (EVar "signaturesBut") (EVar "line")) (EApp (EVar "repairedSource") (EVar "bound"))) (EBinOp "-" (EApp (EVar "stringLength") (EApp (EApp (EVar "boundReceiver") (ELit (LInt 0))) (ELit (LString "")))) (ELit (LInt 2)))))) (EApp (EApp (EVar "receiverText") (EApp (EApp (EVar "completionSiteAt") (EVar "src")) (EVar "offset"))) (EVar "applied"))))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "text") (PVar "moved")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "text")) (EVar "docs")) (ELam ((PVar "held") (PVar "docs2")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "held")) (EVar "docs2"))))) (ELam ((PVar "env")) (ELet false (PVar "scopes") (EApp (EVar "scopesOfSource") (EVar "text")) (EApp (EApp (EVar "$core.andThen") (EIf (EVar "isName") (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "writtenNameAt") (EApp (EVar "placedCode") (EVar "text"))) (ETuple (EBinOp "-" (EVar "line") (ELit (LInt 1))) (EBinOp "+" (EVar "col") (EVar "moved"))))) (EApp (EApp (EVar "hoverSchemeAt") (EVar "scopes")) (EVar "env"))) (EApp (EApp (EVar "$core.andThen") (EVar "scopes")) (ELam ((PVar "seen")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EApp (EApp (EVar "bindersNamed") (EVar "seen")) (EApp (EVar "receivedValue") (ELit (LInt 0)))))) (ELam ((PVar "binder")) (EApp (EApp (EVar "map") (EVar "LocalHit")) (EApp (EApp (EVar "binderScheme") (EVar "binder")) (EFieldAccess (EVar "env") "heLocals"))))))))) (ELam ((PVar "hit")) (EApp (EVar "Some") (EApp (EVar "displayText") (EApp (EApp (EVar "ppHoverScheme") (EFieldAccess (EVar "env") "heTypeScope")) (EVar "hit")))))))))))))))))))
(DTypeSig false "isWrittenName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isWrittenName" ((PVar "text")) (EMatch (EApp (EVar "reverse") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "text"))) (arm (PCons (PVar "name") (PVar "qualifiers")) () (EBinOp "&&" (EApp (EApp (EVar "all") (EVar "isIdentChar")) (EApp (EVar "toList") (EApp (EVar "stringToChars") (EVar "name")))) (EApp (EApp (EVar "all") (EVar "isUpperName")) (EVar "qualifiers")))) (arm (PList) () (EVar "False"))))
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
(DFunDef false "handleInlayHint" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "src")) () (EBlock (DoExpr (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EApp (EVar "repairedSource") (EVar "src"))) (EVar "docs")) (ELam ((PVar "text") (PVar "held")) (EApp (EVar "jArray") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlayHints") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "text")) (EVar "held")))))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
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
(DFunDef false "semanticLegend" () (EListLit (ELit (LString "keyword")) (ELit (LString "class")) (ELit (LString "macro")) (ELit (LString "function")) (ELit (LString "property")) (ELit (LString "string")) (ELit (LString "number")) (ELit (LString "selfParameter")) (ELit (LString "namespace"))))
(DTypeSig false "semanticTokensOptions" (TyCon "Json"))
(DFunDef false "semanticTokensOptions" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "legend")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "tokenTypes")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "semanticLegend")))) (ETuple (ELit (LString "tokenModifiers")) (EApp (EVar "jArray") (EListLit)))))) (ETuple (ELit (LString "full")) (EApp (EVar "JBool") (EVar "True"))))))
(DData Private "SMode" () ((variant "MExpr" (ConPos)) (variant "MType" (ConPos)) (variant "MDataHead" (ConPos)) (variant "MDataVariant" (ConPos)) (variant "MDataPayload" (ConPos)) (variant "MIfaceOne" (ConPos)) (variant "MIfaceMany" (ConPos)) (variant "MImport" (ConPos)) (variant "MMembers" (ConPos))) ())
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
(DFunDef false "upperRole" ((PCon "MImport")) (ELit (LInt 8)))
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
(DFunDef false "nextMode" ((POr (PCon "TExtern") (PCon "TEffect")) PWild) (EVar "MType"))
(DFunDef false "nextMode" ((PCon "TImport") PWild) (EVar "MImport"))
(DFunDef false "nextMode" ((POr (PCon "TLBrace") (PCon "TDotLBrace")) (PCon "MImport")) (EVar "MMembers"))
(DFunDef false "nextMode" (PWild (PAs "mode" (POr (PCon "MImport") (PCon "MMembers")))) (EVar "mode"))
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
(DTypeSig false "classifyBefore" (TyFun (TyCon "Token") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyCon "SemCtx") (TyTuple (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "SemCtx"))))))
(DFunDef false "classifyBefore" ((PCon "TUpper" PWild) (PCons (PCon "TDot") PWild) (PCon "SemCtx" (PVar "depth") PWild (PVar "mode"))) (ETuple (EApp (EVar "Some") (ELit (LInt 8))) (EApp (EApp (EApp (EVar "SemCtx") (EVar "depth")) (EVar "False")) (EVar "mode"))))
(DFunDef false "classifyBefore" ((PVar "tok") PWild (PVar "ctx")) (EApp (EApp (EVar "classify") (EVar "tok")) (EVar "ctx")))
(DTypeSig false "semToksOf" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "SemCtx") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "SemTok"))))))))
(DFunDef false "semToksOf" (PWild (PList) PWild PWild) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "semToksOf" (PWild PWild (PList) PWild) (EApp (EVar "Err") (ELit (LString "semantic token spans ended before the token stream"))))
(DFunDef false "semToksOf" ((PVar "arr") (PCons (PVar "t") (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps")) (PVar "ctx")) (EMatch (EApp (EApp (EApp (EVar "classifyBefore") (EVar "t")) (EVar "ts")) (EVar "ctx")) (arm (PTuple (PVar "roleOpt") (PVar "ctx2")) () (EMatch (EVar "roleOpt") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "ts")) (EVar "ps")) (EVar "ctx2"))) (arm (PCon "Some" (PVar "ty")) () (EIf (EBinOp ">=" (EVar "s") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "ts")) (EVar "ps")) (EVar "ctx2")) (EMatch (ETuple (EApp (EApp (EVar "offsetToUtf16Position") (EVar "arr")) (EVar "s")) (EApp (EApp (EVar "offsetToUtf16Position") (EVar "arr")) (EVar "e"))) (arm (PTuple (PCon "Some" (PTuple (PVar "sl") (PVar "sc"))) (PCon "Some" (PTuple (PVar "el") (PVar "ec")))) () (EIf (EBinOp "==" (EVar "sl") (EVar "el")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "SemTok") (EVar "sl")) (EVar "sc")) (EBinOp "-" (EVar "ec") (EVar "sc"))) (EVar "ty")) (EVar "$sec$s")))) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "ts")) (EVar "ps")) (EVar "ctx2"))) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "ts")) (EVar "ps")) (EVar "ctx2")))) (arm PWild () (EApp (EVar "Err") (ELit (LString "semantic token endpoint is not a source boundary")))))))))))
(DTypeSig false "encodeSemToks" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "SemTok")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "encodeSemToks" (PWild PWild (PList)) (EListLit))
(DFunDef false "encodeSemToks" ((PVar "prevLine") (PVar "prevChar") (PCons (PCon "SemTok" (PVar "line") (PVar "ch") (PVar "len") (PVar "ty")) (PVar "rest"))) (EBlock (DoLet false false (PVar "dLine") (EBinOp "-" (EVar "line") (EVar "prevLine"))) (DoLet false false (PVar "dChar") (EIf (EBinOp "==" (EVar "dLine") (ELit (LInt 0))) (EBinOp "-" (EVar "ch") (EVar "prevChar")) (EVar "ch"))) (DoExpr (EBinOp "::" (EVar "dLine") (EBinOp "::" (EVar "dChar") (EBinOp "::" (EVar "len") (EBinOp "::" (EVar "ty") (EBinOp "::" (ELit (LInt 0)) (EApp (EApp (EApp (EVar "encodeSemToks") (EVar "line")) (EVar "ch")) (EVar "rest"))))))))))
(DTypeSig false "semanticTokensData" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "semanticTokensData" ((PVar "src")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "indexSource") (EVar "src"))) (DoExpr (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EApp (EApp (EVar "map") (EApp (EApp (EVar "encodeSemToks") (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "toks")) (EVar "pairs")) (EApp (EApp (EApp (EVar "SemCtx") (ELit (LInt 0))) (EVar "True")) (EVar "MExpr")))))))))
(DTypeSig false "semanticTokensPrepared" (TyFun (TyCon "PreparedSyntax") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "semanticTokensPrepared" ((PVar "prepared")) (EMatch (EApp (EVar "snapshotSyntaxSource") (EVar "prepared")) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "syntax unavailable")))) (arm (PCon "Some" (PVar "syntax")) () (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EVar "map") (ELam ((PCon "SourceSpan" (PVar "a") (PVar "b"))) (ETuple (EVar "a") (EVar "b")))) (EApp (EVar "toList") (EApp (EVar "syntaxTokenSpans") (EVar "syntax"))))) (DoExpr (EApp (EApp (EVar "map") (EApp (EApp (EVar "encodeSemToks") (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EApp (EVar "syntaxIndex") (EVar "syntax"))) (EApp (EVar "toList") (EApp (EVar "syntaxTokens") (EVar "syntax")))) (EVar "pairs")) (EApp (EApp (EApp (EVar "SemCtx") (ELit (LInt 0))) (EVar "True")) (EVar "MExpr")))))))))
(DTypeSig false "initializeResultFor" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "initializeResultFor" ((PVar "serverVersion")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "capabilities")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "textDocumentSync")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "codeActionProvider")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "codeActionKinds")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "codeActionKinds"))))))) (ETuple (ELit (LString "documentFormattingProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "documentRangeFormattingProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "foldingRangeProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "workspaceSymbolProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "signatureHelpProvider")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "triggerCharacters")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString " "))) (EApp (EVar "JString") (ELit (LString "("))))))))) (ETuple (ELit (LString "documentSymbolProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "definitionProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "documentHighlightProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "referencesProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "renameProvider")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "prepareProvider")) (EApp (EVar "JBool") (EVar "True")))))) (ETuple (ELit (LString "hoverProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "completionProvider")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "triggerCharacters")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "."))))))))) (ETuple (ELit (LString "inlayHintProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "semanticTokensProvider")) (EVar "semanticTokensOptions"))))) (ETuple (ELit (LString "serverInfo")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (ELit (LString "medaka-lsp")))) (ETuple (ELit (LString "version")) (EApp (EVar "JString") (EVar "serverVersion")))))))))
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
(DTypeSig false "judgeDocument" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag")))))))))))
(DFunDef false "judgeDocument" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "placement") (PVar "opens") (PVar "docs") (PVar "text")) (EMatch (EApp (EVar "parseLocatedResult") (EVar "text")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EBlock (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EVar "editorProjectLoad") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (EVar "placement")) (EVar "opens")) (EVar "docs"))) (DoLet false false (PVar "read") (EFieldAccess (EVar "load") "plRead")) (DoLet false false (PVar "entry") (EFieldAccess (EVar "load") "plEntry")) (DoExpr (EApp (EApp (EVar "judgeQuery") (EApp (EVar "stdlibExportsReader") (EApp (EApp (EVar "placedRoots") (EVar "stdlibDir")) (EVar "placement")))) (EApp (EApp (EVar "checkQuery") (ERecordUpdate (EVar "load") ((fa "plCache" (EApp (EVar "Ref") (EUnOp "!" (EFieldAccess (EVar "load") "plCache")))) (fa "plParseCache" (EApp (EVar "Ref") (EUnOp "!" (EFieldAccess (EVar "load") "plParseCache")))) (fa "plRead" (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "entry")) (EApp (EVar "Some") (EVar "text")) (EApp (EVar "read") (EVar "path")))))))) (EVar "stdlibDir")))))) (arm (PCon "Ok" (PVar "decls")) () (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "singleDocumentDiagnostics") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "placement")) (EVar "decls"))))))
(DTypeSig false "analyzeDocument" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Analysis")))))))))))
(DFunDef false "analyzeDocument" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "placement") (PVar "uri") (PVar "text") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "own") (ELam ((PVar "ds")) (EListLit (ETuple (EApp (EVar "OwnerDoc") (EVar "uri")) (EListLit (ETuple (EApp (EVar "placedName") (EVar "placement")) (EVar "ds"))))))) (DoExpr (EMatch (EApp (EApp (EVar "parseCachedLocated") (EVar "projectParseCache")) (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PTuple (PVar "project") (PVar "atDoc")) (EApp (EApp (EApp (EVar "graphJudgement") (EVar "stdlibDir")) (EVar "placement")) (EVar "text"))) (DoLet false true (PVar "judge") (ELam ((PVar "other")) (EIf (EApp (EVar "isEmpty") (EVar "atDoc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "judgeDocument") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "placement")) (EVar "opens")) (EVar "docs")) (EVar "other")) (EListLit)))) (DoExpr (EApp (EApp (EApp (EVar "Analysis") (EBinOp "++" (EVar "project") (EApp (EVar "own") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "errorsBeside") (EVar "judge")) (ELit (LString ""))) (EVar "text")) (EVar "e")) (EVar "atDoc"))))) (EVar "omEmpty")) (EVar "None"))))) (arm (PCon "Ok" (PVar "decls")) () (EIf (EApp (EVar "anyImport") (EVar "decls")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectAnalysis") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "placement")) (EVar "uri")) (EVar "text")) (EVar "opens")) (EVar "docs")) (EBlock (DoExpr (EApp (EApp (EVar "retainParsed") (EVar "projectParseCache")) (EListLit (EVar "text")))) (DoLet false false (PTuple (PVar "diags") (PVar "driven")) (EApp (EApp (EApp (EApp (EApp (EVar "singleDocumentDiagnostics") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "placement")) (EVar "decls"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "$core.andThen") (EVar "driven")) (ELam ((PVar "report")) (ELet false (PVar "docId") (EApp (EApp (EVar "documentId") (EVar "stdlibDir")) (EVar "placement")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "report") "trPartial") "paModule") (EApp (EVar "fileDriveName") (EVar "docId"))) (EApp (EVar "Some") (EApp (EApp (EVar "KeptOne") (EVar "text")) (EApp (EApp (EVar "reportEnv") (EVar "docId")) (EVar "report")))) (EVar "None")))))) (DoLet false false (PTuple (PVar "project") (PVar "atDoc")) (EApp (EApp (EApp (EVar "graphJudgement") (EVar "stdlibDir")) (EVar "placement")) (EVar "text"))) (DoExpr (EApp (EApp (EApp (EVar "Analysis") (EBinOp "++" (EVar "project") (EApp (EVar "own") (EBinOp "++" (EVar "diags") (EVar "atDoc"))))) (EVar "omEmpty")) (EVar "kept"))))))))))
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
(DTypeSig false "openReader" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "openReader" ((PVar "stdlibDir") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "stdlibRoot") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "stdlibDir")))) (ELit (LString "/")))) (DoLet false false (PVar "stdlibOpen") (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "key") PWild)) (EApp (EApp (EVar "startsWith") (EVar "stdlibRoot")) (EVar "key")))) (EVar "opens"))) (DoExpr (ELam ((PVar "path")) (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "stdlibOpen")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/")))) (EVar "path"))) (EVar "None") (EMatch (EApp (EApp (EVar "openDocumentAt") (EVar "opens")) (EVar "path")) (arm (PTuple PWild (PCon "Some" (PVar "uri"))) () (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (arm (PTuple PWild (PCon "None")) () (EVar "None"))))))))
(DTypeSig false "publishJudged" (TyFun (TyCon "Docs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "publishJudged" ((PVar "docs") (PVar "opens") (PVar "uri") (PVar "sources") (PVar "judged")) (EBlock (DoLet false false (PTuple (PVar "gone") (PVar "before")) (EApp (EApp (EApp (EVar "leftProject") (EVar "uri")) (EApp (EVar "docsLedger") (EVar "docs"))) (EVar "judged"))) (DoLet false false (PVar "keyOf") (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "uri")) (EApp (EVar "documentKey") (EVar "uri")) (EApp (EVar "ledgerKey") (EVar "path"))))) (DoLet false false (PVar "located") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "owner") (PVar "files"))) (ETuple (EVar "owner") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") (PVar "ds"))) (ETuple (EVar "path") (EApp (EVar "keyOf") (EVar "path")) (EVar "ds")))) (EVar "files"))))) (EBinOp "++" (EVar "gone") (EVar "judged")))) (DoLet false false (PVar "texts") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple PWild (PVar "files"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "path") (PVar "real") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "real")) (EVar "text")) (EVar "m"))) (arm (PCon "None") () (EVar "m"))))) (EVar "acc")) (EVar "files")))) (EVar "omEmpty")) (EVar "located"))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ledger") (PTuple (PVar "owner") (PVar "files"))) (EApp (EApp (EApp (EVar "withOwned") (EVar "owner")) (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "real") (PVar "ds"))) (ETuple (EVar "real") (EVar "ds")))) (EVar "files"))) (EVar "ledger")))) (EVar "before")) (EVar "located"))) (DoLet false false (PTuple (PVar "shown") (PVar "published")) (EApp (EApp (EApp (EVar "publications") (EVar "before")) (EVar "after")) (EVar "opens"))) (DoExpr (EApp (EApp (EApp (EVar "publishShown") (EVar "docs")) (EVar "texts")) (EVar "shown"))) (DoExpr (EApp (EApp (EVar "docsSetLedger") (EVar "published")) (EVar "docs")))))
(DTypeSig false "handleDidClose" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "handleDidClose" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "docs")) (EBlock (DoLet false false (PVar "readers") (EApp (EApp (EVar "closeReaders") (EVar "uri")) (EVar "docs"))) (DoLet false false (PVar "closed") (EApp (EApp (EVar "closedDocs") (EVar "uri")) (EVar "docs"))) (DoLet false false (PCon "Docs" (PVar "xs") PWild PWild PWild PWild PWild PWild) (EVar "closed")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyseReaders") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EApp (EVar "openTable") (EVar "xs"))) (EVar "readers")) (EVar "closed")))))
(DTypeSig false "handleWatchedFiles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "handleWatchedFiles" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PCon "Docs" (PVar "xs") (PVar "ledger") PWild PWild PWild PWild PWild) (EVar "docs")) (DoLet false false (PVar "table") (EApp (EVar "openTable") (EVar "xs"))) (DoLet false false (PVar "changes") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EVar "asArray") (EApp (EApp (EVar "fieldOr") (ELit (LString "changes"))) (EVar "params")))) (EApp (EVar "filterMap") (ELam ((PVar "change")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EVar "change"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "type"))) (EVar "change")))) (ELam ((PVar "kind")) (EApp (EVar "Some") (ETuple (EVar "uri") (EApp (EVar "documentKey") (EVar "uri")) (EVar "kind")))))))))) (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "key") PWild)) (EApp (EVar "isNone") (EApp (EApp (EVar "docsLookup") (EVar "key")) (EVar "table"))))))) (DoLet false true (PVar "moves") (ELam ((PTuple (PVar "uri") PWild (PVar "kind"))) (EBinOp "||" (EBinOp "/=" (EVar "kind") (ELit (LInt 2))) (EApp (EApp (EVar "endsWith") (ELit (LString "/medaka.toml"))) (EVar "uri"))))) (DoLet false false (PVar "open") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "xs"))) (DoLet false false (PVar "readers") (EIf (EApp (EApp (EVar "any") (EVar "moves")) (EVar "changes")) (EVar "open") (EApp (EVar "unique") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "uri") (PVar "key") PWild)) (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "uri")) (EVar "key")) (EVar "open")) (EVar "ledger")))) (EVar "changes"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyseReaders") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "table")) (EVar "readers")) (EVar "docs")))))
(DTypeSig false "analyseReaders" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))))
(DFunDef false "analyseReaders" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "table") (PVar "readers") (PVar "docs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "reader")) (EMatch (EApp (EApp (EVar "docsGet") (EVar "reader")) (EVar "acc")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "publishFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "table")) (EVar "reader")) (EVar "text")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EVar "docs")) (EVar "readers")))
(DTypeSig false "readersOfFile" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "readersOfFile" ((PVar "uri") (PCon "Docs" (PVar "xs") (PVar "ledger") PWild PWild PWild PWild PWild)) (EBlock (DoLet false false (PVar "key") (EApp (EVar "documentKey") (EVar "uri"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EBinOp "/=" (EApp (EVar "documentKey") (EVar "r")) (EVar "key")))) (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "uri")) (EVar "key")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "xs"))) (EVar "ledger"))))))
(DTypeSig false "closeReaders" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "closeReaders" ((PVar "uri") (PCon "Docs" (PVar "xs") (PVar "ledger") PWild PWild PWild PWild PWild)) (EMatch (EApp (EApp (EVar "docsLookup") (EVar "uri")) (EVar "xs")) (arm (PCon "None") () (EListLit)) (arm (PVar "buffer") () (EBlock (DoLet false false (PVar "unchanged") (EBinOp "&&" (EBinOp "==" (EApp (EVar "diskText") (EVar "uri")) (EVar "buffer")) (EBinOp "==" (EApp (EApp (EVar "readersText") (EVar "uri")) (EVar "xs")) (EApp (EApp (EVar "readersText") (EVar "uri")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "xs")))))) (DoExpr (EIf (EVar "unchanged") (EListLit) (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "uri")) (EApp (EVar "documentKey") (EVar "uri"))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "xs"))) (EVar "ledger"))))))))
(DTypeSig false "diskText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "diskText" ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "pathOfUri") (EVar "uri"))) (ELam ((PVar "path")) (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path"))))))
(DTypeSig false "readersText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "readersText" ((PVar "uri") (PVar "xs")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "documentKey") (EVar "uri"))) (DoLet false false (PVar "buffer") (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "u") (PVar "text"))) (EIf (EBinOp "==" (EApp (EVar "documentKey") (EVar "u")) (EVar "key")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))) (EVar "xs"))) (DoExpr (EMatch (EVar "buffer") (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "diskText") (EVar "uri")))))))
(DTypeSig false "publishEdit" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))))
(DFunDef false "publishEdit" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "text") (PVar "version") (PVar "docs")) (EBlock (DoLet false false (PVar "docs2") (EApp (EApp (EApp (EVar "docsSetVersion") (EVar "uri")) (EVar "version")) (EApp (EApp (EApp (EVar "docsPut") (EVar "uri")) (EVar "text")) (EVar "docs")))) (DoLet false false (PCon "Docs" (PVar "xs") PWild PWild PWild PWild PWild PWild) (EVar "docs2")) (DoLet false false (PCon "Docs" (PVar "before") PWild PWild PWild PWild PWild PWild) (EVar "docs")) (DoLet false false (PVar "table") (EApp (EVar "openTable") (EVar "xs"))) (DoLet false false (PVar "docs3") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "publishFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "table")) (EVar "uri")) (EVar "text")) (EVar "docs2"))) (DoExpr (EMatch (EApp (EApp (EVar "readersOfFile") (EVar "uri")) (EVar "docs3")) (arm (PList) () (EVar "docs3")) (arm (PVar "readers") () (EIf (EBinOp "==" (EApp (EApp (EVar "readersText") (EVar "uri")) (EVar "before")) (EApp (EVar "Some") (EVar "text"))) (EVar "docs3") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyseReaders") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "table")) (EVar "readers")) (EVar "docs3"))))))))
(DTypeSig false "closedDocs" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))
(DFunDef false "closedDocs" ((PVar "uri") (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache"))) (EBlock (DoLet false false (PVar "open") (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "xs"))) (DoLet false false (PVar "opens") (EApp (EApp (EVar "openNames") (EVar "uri")) (EVar "open"))) (DoLet false false (PTuple (PVar "shown") (PVar "closed")) (EApp (EApp (EApp (EVar "closing") (EVar "uri")) (EVar "opens")) (EVar "ledger"))) (DoLet false false (PVar "docs") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "open")) (EVar "closed")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "kept"))) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "versions"))) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "generations"))) (EVar "next")) (ERecordUpdate (EVar "cache") ((fa "ecSyntax" (EApp (EApp (EVar "invalidateSyntax") (EVar "uri")) (EFieldAccess (EVar "cache") "ecSyntax"))))))) (DoExpr (EApp (EApp (EApp (EVar "publishShown") (EVar "docs")) (EVar "omEmpty")) (EVar "shown"))) (DoExpr (EVar "docs"))))
(DTypeSig false "publishShown" (TyFun (TyCon "Docs") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "publishShown" ((PVar "docs") (PVar "texts") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "uri") (PVar "ds")) (PVar "rest"))) (EBlock (DoLet false false (PVar "diagnostics") (EMatch (EApp (EApp (EApp (EApp (EVar "shownText") (EVar "docs")) (EVar "texts")) (EVar "uri")) (EVar "ds")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EApp (EVar "shownJson") (EVar "docs")) (EVar "uri")) (EVar "text")) (EVar "ds"))) (arm (PCon "None") () (EApp (EApp (EVar "map") (EApp (EVar "diagnosticWithRange") (EApp (EApp (EApp (EApp (EVar "jRange") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "flatMap") (EVar "eachPlace")) (EVar "ds")))))) (DoLet false false (PVar "params") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EVar "diagnostics")))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "notificationMsg") (ELit (LString "textDocument/publishDiagnostics"))) (EVar "params")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "shownText" (TyFun (TyCon "Docs") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "shownText" ((PVar "docs") (PVar "texts") (PVar "uri") (PVar "ds")) (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EIf (EApp (EVar "isEmpty") (EVar "ds")) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "pathOfUri") (EVar "uri"))) (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "texts")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path")))))))))))
(DTypeSig false "shownJson" (TyFun (TyCon "Docs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "shownJson" ((PVar "docs") (PVar "uri") (PVar "text") (PVar "ds")) (EMatch (EApp (EApp (EVar "docsSnapshot") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PVar "snapshot")) ((GBool (EApp (EApp (EVar "any") (EVar "isSyntaxDiag")) (EVar "ds")))) (EMatch (EApp (EVar "parseLocatedResult") (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "failures") (EApp (EApp (EVar "parseFailures") (EVar "text")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EMatch (EApp (EVar "head") (EApp (EApp (EVar "filter") (EApp (EVar "saidBy") (EVar "d"))) (EVar "failures"))) (arm (PCon "Some" (PVar "failure")) () (EListLit (EApp (EApp (EApp (EApp (EVar "parseDiagnosticJson") (EVar "snapshot")) (EApp (EVar "wholeDocRange") (EVar "text"))) (EVar "d")) (EVar "failure")))) (arm (PCon "None") () (EApp (EApp (EVar "diagsToJson") (EVar "text")) (EListLit (EVar "d"))))))) (EVar "ds"))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "diagsToJson") (EVar "text")) (EVar "ds"))))) (arm PWild () (EApp (EApp (EVar "diagsToJson") (EVar "text")) (EVar "ds")))))
(DTypeSig false "saidBy" (TyFun (TyCon "Diag") (TyFun (TyCon "ParseDiagnostic") (TyCon "Bool"))))
(DFunDef false "saidBy" ((PCon "Diag" PWild (PVar "code") PWild (PVar "at") PWild PWild PWild) (PVar "failure")) (EBinOp "&&" (EBinOp "==" (EVar "code") (EApp (EVar "Coded") (EApp (EVar "diagnosticCode") (EVar "failure")))) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "startOf")) (EVar "at")) (EApp (EVar "Some") (EApp (EVar "startOf") (EApp (EVar "diagnosticLoc") (EVar "failure")))))))
(DTypeSig false "startOf" (TyFun (TyCon "Loc") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "startOf" ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (ETuple (EVar "line") (EVar "col")))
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
(DTypeSig false "handleCodeAction" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))
(DFunDef false "handleCodeAction" ((PVar "stdlibDir") (PVar "id") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "actions") (PVar "left")) (EApp (EApp (EApp (EVar "codeActionsFor") (EVar "stdlibDir")) (EVar "params")) (EVar "docs"))) (DoLet false false (PVar "shown") (EApp (EApp (EVar "map") (EApp (EVar "actionFor") (EFieldAccess (EApp (EVar "editorCache") (EVar "docs")) "ecClient"))) (EVar "actions"))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "id")) (EApp (EVar "jArray") (EVar "shown"))))) (DoExpr (EVar "left"))))
(DTypeSig false "codeActionsFor" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyCon "Docs")))))))
(DFunDef false "codeActionsFor" ((PVar "stdlibDir") (PVar "params") (PVar "docs")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EListLit) (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EMatch (ETuple (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (EApp (EApp (EVar "docsSnapshot") (EVar "uri")) (EVar "docs"))) (arm (PTuple (PCon "Some" (PVar "text")) (PCon "Some" (PVar "snapshot"))) () (EMatch (EApp (EVar "bufferDecls") (EVar "text")) (arm (PCon "Err" (PVar "e")) () (ETuple (EApp (EApp (EApp (EApp (EVar "parseErrorActions") (EVar "params")) (EVar "snapshot")) (EVar "text")) (EVar "e")) (EVar "docs"))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache")) (EVar "docs")) (DoLet false false (PVar "shown") (EApp (EApp (EApp (EVar "shownTo") (EVar "uri")) (EApp (EVar "documentKey") (EVar "uri"))) (EVar "ledger"))) (DoLet false false (PVar "range") (EApp (EApp (EVar "fieldOr") (ELit (LString "range"))) (EVar "params"))) (DoLet false false (PVar "context") (EApp (EApp (EVar "fieldOr") (ELit (LString "context"))) (EVar "params"))) (DoLet false false (PVar "imports") (EIf (EApp (EApp (EVar "kindAsked") (EVar "context")) (EVar "quickFixKind")) (EApp (EApp (EApp (EApp (EApp (EVar "importActions") (EFieldAccess (EVar "cache") "ecSymbols")) (ELam (PWild) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EVar "projectDocument") (EVar "stdlibDir")) (EVar "uri")) (EVar "text")) (EVar "docs"))))) (EVar "snapshot")) (EVar "shown")) (EVar "range")) (EListLit))) (DoLet false false (PTuple (PVar "actions") (PVar "linted")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "documentActions") (EFieldAccess (EVar "cache") "ecLint")) (EVar "snapshot")) (EApp (EVar "pathOfUri") (EVar "uri"))) (EVar "shown")) (EVar "range")) (EVar "context"))) (DoExpr (ETuple (EBinOp "++" (EVar "imports") (EVar "actions")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "xs")) (EVar "ledger")) (EVar "kept")) (EVar "versions")) (EVar "generations")) (EVar "next")) (ERecordUpdate (EVar "cache") ((fa "ecLint" (EVar "linted"))))))))))) (arm PWild () (ETuple (EListLit) (EVar "docs")))))))
(DTypeSig false "parseErrorActions" (TyFun (TyCon "Json") (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "parseErrorActions" ((PVar "params") (PVar "snapshot") (PVar "text") (PVar "e")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "text"))) (DoLet false false (PVar "context") (EApp (EApp (EVar "fieldOr") (ELit (LString "context"))) (EVar "params"))) (DoLet false false (PVar "diagnostics") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "fieldOr") (ELit (LString "diagnostics"))) (EVar "context")) (EVar "asArray")) (EApp (EVar "map") (EVar "toList"))) (EApp (EVar "optionOr") (EListLit)))) (DoLet false true (PVar "isNamed") (ELam ((PVar "pd")) (EBlock (DoLet false false (PVar "range") (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EVar "locToLspRange") (EVar "index")) (EApp (EVar "diagnosticLoc") (EVar "pd"))))) (DoExpr (EApp (EApp (EVar "any") (EApp (EApp (EApp (EVar "actionDiagnosticMatches") (EVar "snapshot")) (EApp (EVar "codeText") (EApp (EVar "diagnosticCode") (EVar "pd")))) (EVar "range"))) (EVar "diagnostics")))))) (DoExpr (EIf (EApp (EApp (EVar "kindAsked") (EVar "context")) (ELit (LString "quickfix"))) (EApp (EApp (EVar "parseDiagnosticActions") (EVar "snapshot")) (EApp (EApp (EVar "filter") (EVar "isNamed")) (EApp (EApp (EVar "parseFailures") (EVar "text")) (EVar "e")))) (EListLit)))))
(DTypeSig false "handleFormatting" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleFormatting" ((PVar "idJson") (PVar "params") (PVar "docs")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (arm (PCon "Some" (PVar "src")) () (EMatch (EApp (EVar "formattingEdits") (EVar "src")) (arm (PList) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EListLit))))) (arm (PVar "edits") () (EMatch (EApp (EVar "pinnedFormatRefusal") (EVar "uri")) (arm (PCon "Some" (PVar "refusal")) () (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32803)))) (EVar "refusal")))) (arm (PCon "None") () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EVar "edits")))))))))))))
(DTypeSig false "handleRangeFormatting" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleRangeFormatting" ((PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "edits") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "andThen") (EApp (EVar "requestUri") (EVar "params"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))))) (ELam ((PVar "src")) (ELet false (PVar "range") (EApp (EApp (EVar "fieldOr") (ELit (LString "range"))) (EVar "params")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "start"))) (EVar "range"))))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "end"))) (EVar "range"))))) (ELam ((PVar "last'")) (ELet false (PVar "isBefore") (EBinOp "==" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "end"))) (EVar "range")))) (EApp (EVar "Some") (ELit (LInt 0)))) (ELet false (PVar "end") (EIf (EBinOp "&&" (EVar "isBefore") (EBinOp ">" (EVar "last'") (EVar "first"))) (EVar "last'") (EBinOp "+" (EVar "last'") (ELit (LInt 1)))) (EApp (EVar "Some") (ETuple (EVar "src") (EApp (EApp (EApp (EVar "rangeEdits") (EVar "src")) (EBinOp "+" (EVar "first") (ELit (LInt 1)))) (EVar "end")))))))))))))) (DoLet false false (PVar "refusal") (EApp (EApp (EVar "andThen") (EApp (EVar "requestUri") (EVar "params"))) (EVar "pinnedFormatRefusal"))) (DoExpr (EMatch (ETuple (EVar "edits") (EVar "refusal")) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (arm (PTuple (PCon "Some" (PTuple PWild (PCons PWild PWild))) (PCon "Some" (PVar "why"))) () (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32803)))) (EVar "why")))) (arm (PTuple (PCon "Some" (PTuple (PVar "src") (PVar "found"))) PWild) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoLet false true (PVar "place") (ELam ((PVar "offset")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (ELam ((PVar "at")) (EApp (EApp (EVar "uncurry") (EVar "jPosition")) (EVar "at")))) (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EVar "offset"))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "from") (PVar "to") (PVar "new"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "start")) (EApp (EVar "place") (EVar "from"))) (ETuple (ELit (LString "end")) (EApp (EVar "place") (EVar "to")))))) (ETuple (ELit (LString "newText")) (EApp (EVar "JString") (EVar "new"))))))) (EVar "found"))))))))))))
(DTypeSig false "handleFoldingRange" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleFoldingRange" ((PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "texts") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "requestUri") (EVar "params"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "src")) (EApp (EVar "Some") (EApp (EVar "unique") (EBinOp "::" (EVar "src") (EApp (EVar "toList") (EApp (EApp (EVar "docsRepaired") (EVar "uri")) (EVar "docs"))))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "foldingRanges")) (EVar "texts")))))))
(DTypeSig false "handleWorkspaceSymbol" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "handleWorkspaceSymbol" ((PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "query") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "fieldStr") (ELit (LString "query"))) (EVar "params")))) (DoLet false false (PVar "cache") (EApp (EVar "editorCache") (EVar "docs"))) (DoLet false false (PVar "opened") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "uri") (PVar "src"))) (EApp (EApp (EApp (EApp (EVar "projectDocument") (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")))) (EApp (EVar "openDocs") (EVar "docs")))) (DoLet false false (PVar "blank") (ERecordCreate "ProjectDocument" ((fa "prStdlib" (EVar "stdlibDir")) (fa "prRoot" (ELit (LString ""))) (fa "prFile" (ELit (LString ""))) (fa "prText" (ELit (LString ""))) (fa "prBuffers" (EListLit))))) (DoLet false false (PTuple (PVar "anyDocument") (PVar "names")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "blank") (EListLit))) (EApp (EVar "head") (EVar "opened")))) (DoLet false false (PVar "folders") (EApp (EApp (EVar "filterMap") (ELam ((PVar "folder")) (EMatch (EApp (EVar "pathOfUri") (EVar "folder")) (arm (PCon "Some" (PVar "dir")) ((GBool (EApp (EVar "manifestThere") (EVar "dir")))) (EApp (EVar "Some") (ERecordUpdate (EVar "anyDocument") ((fa "prRoot" (EApp (EVar "canonicalOrSelf") (EVar "dir"))))))) (arm PWild () (EVar "None"))))) (EFieldAccess (EFieldAccess (EVar "cache") "ecClient") "clFolders"))) (DoLet false false (PVar "projects") (EApp (EApp (EVar "uniqueOn") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "prRoot"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "opened")) (EVar "folders")))) (DoLet false false (PVar "found") (EApp (EApp (EVar "flatMap") (ELam ((PVar "project")) (EApp (EApp (EApp (EVar "workspaceSymbols") (EApp (EApp (EVar "snapshotOfDocument") (EFieldAccess (EVar "cache") "ecSymbols")) (EVar "project"))) (EApp (EVar "nameOfPath") (EVar "names"))) (EVar "query")))) (EVar "projects"))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EVar "found")))))))
(DTypeSig false "pinnedFormatRefusal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pinnedFormatRefusal" ((PVar "uri")) (EMatch (EApp (EVar "pathOfUri") (EVar "uri")) (arm (PCon "Some" (PVar "path")) ((GBool (EApp (EVar "fileExists") (EVar "path")))) (EApp (EVar "pinnedRefusal") (EVar "path"))) (arm PWild () (EVar "None"))))
(DTypeSig false "handleDocumentSymbol" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))
(DFunDef false "handleDocumentSymbol" ((PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "updated")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EBlock (DoLet false false (PTuple (PVar "held") (PVar "syntax")) (EApp (EApp (EVar "docsPrepareResult") (EVar "uri")) (EVar "docs"))) (DoLet false false (PVar "symbols") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsRevision") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "revision")) (EApp (EApp (EVar "$core.andThen") (EVar "syntax")) (ELam ((PVar "prepared")) (EApp (EVar "toOption") (EApp (EApp (EVar "symbolsFromRecovered") (EVar "revision")) (EVar "prepared")))))))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "jArray")) (EVar "symbols")) (EVar "held"))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (DoExpr (EVar "updated"))))
(DTypeSig false "askedOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "Asked") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))))))
(DFunDef false "askedOf" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "params") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "requestUri") (EVar "params"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "src")) (ELet false (PTuple (PVar "document") (PVar "names")) (EApp (EApp (EApp (EApp (EVar "projectDocument") (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "askedIn") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "document")) (EVar "params")) (EVar "docs"))) (ELam ((PVar "asked")) (EApp (EVar "Some") (ETuple (EVar "asked") (EVar "names")))))))))))
(DTypeSig false "askedIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ProjectDocument") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Asked")))))))))))
(DFunDef false "askedIn" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "document") (PVar "params") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "lspCursor") (EVar "params"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "line") (PVar "col")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "askedAt") (EFieldAccess (EApp (EVar "editorCache") (EVar "docs")) "ecSymbols")) (EVar "document")) (EVar "line")) (EVar "col"))) (ELam ((PVar "asked")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "withReadType") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "docs")) (EVar "asked"))))))))))
(DTypeSig false "withReadType" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyCon "Asked") (TyEffect ("IO") None (TyCon "Asked")))))))))
(DFunDef false "withReadType" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "docs") (PVar "asked")) (EMatch (ETuple (EApp (EVar "undecidedReads") (EVar "asked")) (EApp (EApp (EVar "docsRepaired") (EVar "uri")) (EVar "docs"))) (arm (PTuple (PAs "reads" (PCons PWild PWild)) (PCon "Some" (PVar "text"))) () (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "text")) (EVar "docs")) (ELam ((PVar "held") (PVar "docs2")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "held")) (EVar "docs2"))))) (DoLet false false (PVar "scopes") (EApp (EVar "scopesOfSource") (EVar "text"))) (DoLet false true (PVar "typed") (ELam ((PTuple (PVar "loc") (PVar "value"))) (EApp (EApp (EVar "$core.andThen") (EVar "value")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EVar "env")) (ELam ((PVar "known")) (EApp (EApp (EVar "map") (ELam ((PVar "record")) (ETuple (EVar "loc") (EVar "record")))) (EApp (EApp (EApp (EVar "recordTypeOf") (EVar "scopes")) (EVar "known")) (EVar "name"))))))))) (DoLet false false (PVar "expressions") (EBinOp "|>" (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "value"))) (EApp (EVar "isNone") (EVar "value")))) (EVar "reads")) (EApp (EVar "map") (EVar "fst")))) (DoLet false false (PVar "received") (EMatch (EVar "expressions") (arm (PList) () (EListLit)) (arm (PVar "places") () (EBlock (DoLet false false (PTuple (PVar "bound") (PVar "names")) (EApp (EApp (EVar "withReceivers") (EVar "text")) (EVar "places"))) (DoLet false false (PVar "records") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "boundRecords") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "docs")) (EVar "bound")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "names")))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PTuple (PVar "loc") PWild) (PTuple PWild (PVar "record")))) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (EVar "loc") (EVar "r")))) (EVar "record")))) (EApp (EApp (EVar "zip") (EVar "names")) (EVar "records")))))))) (DoExpr (EApp (EApp (EVar "withReads") (EBinOp "++" (EApp (EApp (EVar "filterMap") (EVar "typed")) (EVar "reads")) (EVar "received"))) (EVar "asked"))))) (arm PWild () (EVar "asked"))))
(DTypeSig false "boundRecords" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "RecordType")))))))))))))
(DFunDef false "boundRecords" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "docs") (PVar "text") (PVar "names")) (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "text")) (EVar "docs")) (ELam ((PVar "held") (PVar "docs2")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "held")) (EVar "docs2"))) (DoLet false false (PVar "scopes") (EApp (EVar "scopesOfSource") (EVar "text"))) (DoLet false true (PVar "record") (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EVar "env")) (ELam ((PVar "known")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EApp (EApp (EVar "flatMap") (ELam ((PVar "seen")) (EApp (EApp (EVar "bindersNamed") (EVar "seen")) (EVar "name")))) (EApp (EVar "toList") (EVar "scopes"))))) (ELam ((PVar "binder")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "binderScheme") (EVar "binder")) (EFieldAccess (EVar "known") "heLocals"))) (ELam ((PVar "scheme")) (EApp (EVar "recordOf") (EApp (EVar "LocalHit") (EVar "scheme"))))))))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EApp (EVar "record") (EVar "name"))))) (EVar "names")))))))
(DTypeSig false "projectDocument" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "ProjectDocument") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))))
(DFunDef false "projectDocument" () (EApp (EVar "projectDocumentOf") (EVar "docsRepaired")))
(DTypeSig false "projectDocumentOf" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "ProjectDocument") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))))
(DFunDef false "projectDocumentOf" ((PVar "textIn") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "root") (PVar "file")) (EMatch (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")) (arm (PCon "OnDisk" (PVar "path") (PVar "derived")) () (ETuple (EApp (EVar "projectDirOf") (EVar "derived")) (EApp (EVar "ledgerKey") (EVar "path")))) (arm (PCon "NoFile" PWild) () (ETuple (EVar "unplacedRoot") (EVar "unplacedFile"))))) (DoLet false false (PVar "names") (EApp (EApp (EVar "ownFirst") (EVar "uri")) (EApp (EVar "openTable") (EApp (EVar "openDocs") (EVar "docs"))))) (DoLet false false (PVar "buffers") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "key") (PVar "name"))) (EApp (EApp (EVar "map") (ELam ((PVar "text")) (ETuple (EIf (EBinOp "==" (EVar "name") (EVar "uri")) (EVar "file") (EVar "key")) (EVar "text")))) (EApp (EApp (EVar "textIn") (EVar "name")) (EVar "docs"))))) (EApp (EApp (EVar "uniqueOn") (EVar "fst")) (EVar "names")))) (DoLet false false (PVar "document") (ERecordCreate "ProjectDocument" ((fa "prStdlib" (EVar "stdlibDir")) (fa "prRoot" (EVar "root")) (fa "prFile" (EVar "file")) (fa "prText" (EVar "src")) (fa "prBuffers" (EVar "buffers"))))) (DoExpr (ETuple (EVar "document") (EBinOp "::" (ETuple (EVar "file") (EVar "uri")) (EVar "names"))))))
(DTypeSig false "unplacedRoot" (TyCon "String"))
(DFunDef false "unplacedRoot" () (ELit (LString "untitled:")))
(DTypeSig false "unplacedFile" (TyCon "String"))
(DFunDef false "unplacedFile" () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "unplacedRoot"))) (ELit (LString "/buffer.mdk"))))
(DTypeSig false "lspCursor" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lspCursor" ((PVar "params")) (EBlock (DoLet false false (PVar "position") (EApp (EApp (EVar "fieldOr") (ELit (LString "position"))) (EVar "params"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EVar "position")))) (ELam ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EVar "position")))) (ELam ((PVar "col")) (EApp (EVar "Some") (ETuple (EVar "line") (EVar "col"))))))))))
(DTypeSig false "docsRepaired" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "docsRepaired" ((PVar "uri") (PVar "docs")) (EBlock (DoLet false false (PVar "cache") (EApp (EVar "editorCache") (EVar "docs"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "uri")) (EUnOp "!" (EFieldAccess (EVar "cache") "ecRepaired"))) (arm (PCon "Some" (PTuple (PVar "held") (PVar "repaired"))) ((GBool (EBinOp "==" (EVar "held") (EVar "src")))) (EVar "repaired")) (arm PWild () (EBlock (DoLet false false (PVar "repaired") (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Ok" PWild) () (EVar "src")) (arm (PCon "Err" PWild) () (EApp (EVar "namesText") (EVar "src"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cache") "ecRepaired")) (EApp (EApp (EApp (EVar "omInsert") (EVar "uri")) (ETuple (EVar "src") (EVar "repaired"))) (EUnOp "!" (EFieldAccess (EVar "cache") "ecRepaired"))))) (DoExpr (EVar "repaired"))))))) (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))))))
(DTypeSig false "repairedSource" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "repairedSource" ((PVar "src")) (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Ok" PWild) () (EVar "src")) (arm (PCon "Err" PWild) () (EApp (EVar "repairedText") (EVar "src")))))
(DTypeSig false "openDocs" (TyFun (TyCon "Docs") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "openDocs" ((PCon "Docs" (PVar "xs") PWild PWild PWild PWild PWild PWild)) (EVar "xs"))
(DTypeSig false "editorCache" (TyFun (TyCon "Docs") (TyCon "EditorCache")))
(DFunDef false "editorCache" ((PCon "Docs" PWild PWild PWild PWild PWild PWild (PVar "cache"))) (EVar "cache"))
(DTypeSig false "sitesJson" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Asked") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "sitesJson" ((PVar "names") (PVar "asked") (PVar "sites")) (EBlock (DoLet false false (PVar "texts") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false true (PVar "fileOf") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EUnOp "!" (EVar "texts"))) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "made") (ETuple (EApp (EApp (EVar "nameOfPath") (EVar "names")) (EVar "path")) (EApp (EApp (EVar "map") (EVar "indexSource")) (EApp (EApp (EVar "askedText") (EVar "asked")) (EVar "path"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "texts")) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (EVar "made")) (EUnOp "!" (EVar "texts"))))) (DoExpr (EVar "made"))))))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PCon "Site" (PVar "path") (PVar "loc"))) (EBlock (DoLet false false (PTuple (PVar "uri") (PVar "index")) (EApp (EVar "fileOf") (EVar "path"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "range")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "range")) (EVar "range")))))) (EApp (EApp (EVar "andThen") (EVar "index")) (ELam ((PVar "i")) (EApp (EApp (EVar "locToLspRange") (EVar "i")) (EVar "loc"))))))))) (EVar "sites")))))
(DTypeSig false "handleDefinition" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "handleDefinition" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "askedOf") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PTuple (PVar "asked") (PVar "names"))) () (EMatch (EApp (EApp (EApp (EVar "sitesJson") (EVar "names")) (EVar "asked")) (EApp (EVar "definitionSites") (EVar "asked"))) (arm (PList) () (EVar "JNull")) (arm (PVar "rows") () (EApp (EVar "jArray") (EVar "rows"))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
(DTypeSig false "handleReferences" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "handleReferences" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "askedOf") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "asked") (PVar "names"))) () (EApp (EApp (EApp (EVar "sitesJson") (EVar "names")) (EVar "asked")) (EApp (EApp (EVar "referenceSites") (EApp (EVar "includeDeclarationOf") (EVar "params"))) (EVar "asked")))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EVar "result")))))))
(DTypeSig false "handleHighlight" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "handleHighlight" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "askedOf") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PTuple (PVar "asked") PWild)) () (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "map") (EVar "indexSource")) (EApp (EApp (EVar "askedText") (EVar "asked")) (EApp (EVar "askedPath") (EVar "asked"))))) (DoLet false false (PVar "ranges") (EApp (EApp (EVar "filterMap") (ELam ((PCon "Site" PWild (PVar "loc"))) (EApp (EApp (EVar "andThen") (EVar "index")) (ELam ((PVar "i")) (EApp (EApp (EVar "locToLspRange") (EVar "i")) (EVar "loc")))))) (EApp (EVar "highlightSites") (EVar "asked")))) (DoExpr (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PVar "range")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EVar "range")))))) (EVar "ranges")))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
(DTypeSig false "handlePrepareRename" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "handlePrepareRename" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "answer") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "renameAsked") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "asked") PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "renamable") (EVar "asked"))) (ELam ((PVar "name")) (ELet false (PVar "text") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "askedText") (EVar "asked")) (EApp (EVar "askedPath") (EVar "asked")))) (EApp (EVar "Ok") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EApp (EVar "jRangeOfLoc") (EApp (EVar "indexSource") (EVar "text"))) (EApp (EVar "askedLoc") (EVar "asked")))) (ETuple (ELit (LString "placeholder")) (EApp (EVar "JString") (EVar "name")))))))))))))) (DoExpr (EMatch (EVar "answer") (arm (PCon "Ok" (PVar "result")) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (arm (PCon "Err" (PCon "None")) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (arm (PCon "Err" (PCon "Some" (PVar "why"))) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "renameRefusal") (EVar "idJson")) (EVar "why"))))))))
(DTypeSig false "handleRename" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "handleRename" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "profile") (EUnOp "!" (EVar "selectedProfile"))) (DoLet false false (PVar "toolchain") (ERecordCreate "Toolchain" ((fa "tcStdlibDir" (EVar "stdlibDir")) (fa "tcRuntimeSrc" (EVar "runtimeSrc")) (fa "tcCoreSrc" (EVar "coreSrc"))))) (DoLet false false (PVar "answer") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "optionOr") (ELit (LString "no name of the program is there")))) (EApp (EApp (EApp (EApp (EApp (EVar "renameAsked") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "document") (PVar "asked") (PVar "names")) () (ELet false (PVar "new") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "fieldStr") (ELit (LString "newName"))) (EVar "params"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "renameEdits") (EVar "toolchain")) (EFieldAccess (EApp (EVar "editorCache") (EVar "docs")) "ecSymbols")) (EVar "document")) (EVar "asked")) (EVar "new"))) (ELam ((PVar "edits")) (ELet false (PVar "ofFile") (ELam ((PVar "edit")) (EBlock (DoLet false false (PVar "uri") (EApp (EApp (EVar "nameOfPath") (EVar "names")) (EFieldAccess (EVar "edit") "fePath"))) (DoExpr (EApp (EApp (EApp (EVar "documentEdit") (EVar "uri")) (EApp (EApp (EVar "docsVersion") (EVar "uri")) (EVar "docs"))) (EVar "edit"))))) (EApp (EVar "Ok") (EApp (EApp (EVar "workspaceEdit") (EFieldAccess (EApp (EVar "editorCache") (EVar "docs")) "ecClient")) (EApp (EApp (EVar "map") (EVar "ofFile")) (EVar "edits"))))))))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "profile"))) (DoExpr (EMatch (EVar "answer") (arm (PCon "Ok" (PVar "result")) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "renameRefusal") (EVar "idJson")) (EVar "why"))))))))
(DTypeSig false "renameRefusal" (TyFun (TyCon "Json") (TyFun (TyCon "String") (TyCon "Json"))))
(DFunDef false "renameRefusal" ((PVar "idJson") (PVar "why")) (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32803)))) (EBinOp "++" (EBinOp "++" (ELit (LString "Cannot rename: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ".")))))
(DTypeSig false "renameAsked" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyTuple (TyCon "ProjectDocument") (TyCon "Asked") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))))))
(DFunDef false "renameAsked" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "params") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "okOr") (EVar "None")) (EApp (EVar "requestUri") (EVar "params")))) (ELam ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "okOr") (EVar "None")) (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")))) (ELam ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam (PWild) (EApp (EVar "Some") (ELit (LString "the file does not parse as it is, so not every use of the name can be found: correct it first"))))) (EApp (EVar "bufferDecls") (EVar "src")))) (ELam (PWild) (ELet false (PTuple (PVar "document") (PVar "names")) (EApp (EApp (EApp (EApp (EApp (EVar "projectDocumentOf") (EVar "docsGet")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "okOr") (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "askedIn") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "document")) (EVar "params")) (EVar "docs")))) (ELam ((PVar "asked")) (EApp (EVar "Ok") (ETuple (EVar "document") (EVar "asked") (EVar "names")))))))))))))
(DTypeSig false "includeDeclarationOf" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "includeDeclarationOf" ((PVar "params")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "context"))) (EVar "params")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "ctx")) () (EMatch (EApp (EApp (EVar "get") (ELit (LString "includeDeclaration"))) (EVar "ctx")) (arm (PCon "Some" (PCon "JBool" (PVar "b"))) () (EVar "b")) (arm PWild () (EVar "True"))))))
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
(DFunDef false "dispatch" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion") (PVar "msg") (PVar "docs")) (EMatch (ETuple (EApp (EApp (EVar "get") (ELit (LString "id"))) (EVar "msg")) (EApp (EVar "methodOf") (EVar "msg"))) (arm (PTuple (PCon "Some" (PVar "id")) PWild) () (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleRequest") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "serverVersion")) (EVar "id")) (EVar "msg")) (EVar "docs"))) (DoExpr (EApp (EVar "flushStores") (EFieldAccess (EApp (EVar "editorCache") (EVar "next")) "ecSymbols"))) (DoExpr (EApp (EApp (EVar "Step") (EVar "next")) (EVar "True"))))) (arm (PTuple (PCon "None") (PCon "Some" (PLit (LString "exit")))) () (EBlock (DoExpr (EApp (EVar "logLine") (ELit (LString "exit (clean shutdown)")))) (DoExpr (EApp (EApp (EVar "Step") (EVar "docs")) (EVar "False"))))) (arm (PTuple (PCon "None") PWild) () (EApp (EApp (EVar "Step") (EApp (EApp (EApp (EApp (EApp (EVar "handleNotification") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "msg")) (EVar "docs"))) (EVar "True")))))
(DTypeSig false "handleNotification" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "handleNotification" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "msg") (PVar "docs")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (DoExpr (EMatch (EApp (EVar "methodOf") (EVar "msg")) (arm (PCon "Some" (PLit (LString "initialized"))) () (EBlock (DoExpr (EIf (EFieldAccess (EFieldAccess (EApp (EVar "editorCache") (EVar "docs")) "ecClient") "clWatches") (EApp (EVar "writeMessage") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jsonrpc")) (EApp (EVar "JString") (ELit (LString "2.0")))) (ETuple (ELit (LString "id")) (EApp (EVar "JString") (ELit (LString "medaka-watched-files")))) (ETuple (ELit (LString "method")) (EApp (EVar "JString") (ELit (LString "client/registerCapability")))) (ETuple (ELit (LString "params")) (EVar "watchRegistration"))))) (ELit LUnit))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "workspace/didChangeWatchedFiles"))) () (EApp (EApp (EApp (EApp (EApp (EVar "handleWatchedFiles") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/didOpen"))) () (EApp (EApp (EApp (EApp (EApp (EVar "handleDidOpen") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/didChange"))) () (EApp (EApp (EApp (EApp (EApp (EVar "handleDidChange") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/didClose"))) () (EBlock (DoLet false false (PVar "updated") (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))) (arm (PCon "Some" (PVar "uri")) () (EApp (EApp (EApp (EApp (EApp (EVar "handleDidClose") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "docs"))) (arm (PCon "None") () (EVar "docs")))) (DoLet false false (PCon "Docs" (PVar "open") PWild PWild PWild PWild PWild (PVar "cache")) (EVar "updated")) (DoExpr (EApp (EApp (EVar "retainParsed") (EVar "projectParseCache")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "open")))) (DoExpr (EApp (EVar "retainOpenProjectSources") (EVar "updated"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "open")) (EBlock (DoExpr (EApp (EVar "clearSessionSourceOwners") (ELit LUnit))) (DoExpr (EMatch (EFieldAccess (EVar "cache") "ecFiles") (arm (PCon "Some" (PVar "receipts")) () (EApp (EApp (EVar "$setRef") (EVar "receipts")) (EVar "omEmpty"))) (arm (PCon "None") () (ELit LUnit))))) (ELit LUnit))) (DoExpr (EVar "updated")))) (arm PWild () (EVar "docs"))))))
(DTypeSig false "handleRequest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))))
(DFunDef false "handleRequest" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion") (PVar "idJson") (PVar "msg") (PVar "docs")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (DoExpr (EMatch (EApp (EVar "methodOf") (EVar "msg")) (arm (PCon "Some" (PLit (LString "initialize"))) () (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "initializeResultFor") (EVar "serverVersion"))))) (DoLet false false (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache")) (EVar "docs")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "xs")) (EVar "ledger")) (EVar "kept")) (EVar "versions")) (EVar "generations")) (EVar "next")) (ERecordUpdate (EVar "cache") ((fa "ecClient" (EApp (EVar "clientOf") (EVar "params"))))))))) (arm (PCon "Some" (PLit (LString "textDocument/codeAction"))) () (EApp (EApp (EApp (EApp (EVar "handleCodeAction") (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/formatting"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "handleFormatting") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/rangeFormatting"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "handleRangeFormatting") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/foldingRange"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "handleFoldingRange") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "workspace/symbol"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handleWorkspaceSymbol") (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/signatureHelp"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleSignatureHelp") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/documentSymbol"))) () (EApp (EApp (EApp (EVar "handleDocumentSymbol") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/definition"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleDefinition") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/documentHighlight"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleHighlight") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/references"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleReferences") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/prepareRename"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handlePrepareRename") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/rename"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleRename") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/hover"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleHover") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/completion"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleCompletion") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/inlayHint"))) () (EBlock (DoLet false false (PVar "prepared") (EApp (EApp (EVar "preparedFor") (EVar "params")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleInlayHint") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "prepared"))) (DoExpr (EVar "prepared")))) (arm (PCon "Some" (PLit (LString "textDocument/semanticTokens/full"))) () (EBlock (DoLet false false (PVar "prepared") (EApp (EApp (EVar "preparedFor") (EVar "params")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EVar "handleSemanticTokens") (EVar "idJson")) (EVar "params")) (EVar "prepared"))) (DoExpr (EVar "prepared")))) (arm (PCon "Some" (PLit (LString "shutdown"))) () (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PVar "meth")) () (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32601)))) (EBinOp "++" (EBinOp "++" (ELit (LString "method not found: ")) (EApp (EVar "$core.display") (EVar "meth"))) (ELit (LString "")))))) (DoExpr (EVar "docs")))) (arm (PCon "None") ((GBool (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "msg"))) (EApp (EVar "isNone") (EApp (EApp (EVar "get") (ELit (LString "error"))) (EVar "msg")))))) (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32600)))) (ELit (LString "invalid request: `method` must be a string"))))) (DoExpr (EVar "docs")))) (arm (PCon "None") () (EVar "docs"))))))
(DTypeSig false "preparedFor" (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyCon "Docs"))))
(DFunDef false "preparedFor" ((PVar "params") (PVar "docs")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "Some" (PVar "uri")) () (EApp (EApp (EVar "docsPrepare") (EVar "uri")) (EVar "docs"))) (arm (PCon "None") () (EVar "docs"))))
(DTypeSig false "readMessage" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))
(DFunDef false "readMessage" (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readHeaders") (ELit (LInt 0)))) (ELam ((PVar "length")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readExactly") (EVar "length"))) (ELam ((PVar "body")) (ELet false PWild (EApp (EVar "logLine") (EApp (EVar "stringConcat") (EListLit (ELit (LString "recv ")) (EVar "body")))) (EApp (EVar "Some") (ETuple (EVar "body") (EApp (EVar "parse") (EVar "body"))))))))))
(DTypeSig false "inputWaiting" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "inputWaiting" (PWild) (EMatch (EApp (EApp (EApp (EVar "ioPoll") (EArrayLit (ELit (LInt 0)))) (EArrayLit (ELit (LInt 1)))) (ELit (LInt 0))) (arm (PCon "Ok" (PVar "ready")) () (EBinOp "/=" (EApp (EApp (EVar "arrayAt") (ELit (LInt 0))) (EVar "ready")) (EApp (EVar "Some") (ELit (LInt 0))))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "changedDocument" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "changedDocument" ((PCon "Err" PWild)) (EVar "None"))
(DFunDef false "changedDocument" ((PCon "Ok" (PVar "msg"))) (EIf (EBinOp "/=" (EApp (EVar "methodOf") (EVar "msg")) (EApp (EVar "Some") (ELit (LString "textDocument/didChange")))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "params"))) (EVar "msg"))) (ELam ((PVar "params")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "lastChangeText") (EApp (EApp (EVar "fieldOr") (ELit (LString "contentChanges"))) (EVar "params")))) (ELam (PWild) (EApp (EVar "requestUri") (EVar "params"))))))))
(DTypeSig false "handled" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))) (TyEffect ("IO") None (TyCon "Step")))))))))
(DFunDef false "handled" (PWild PWild PWild PWild (PVar "docs") (PTuple (PVar "body") (PCon "Err" (PVar "why")))) (EBlock (DoExpr (EApp (EVar "logLine") (EBinOp "++" (EBinOp "++" (ELit (LString "  parse-error: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EApp (EVar "requestIdIn") (EVar "body"))) (EUnOp "-" (ELit (LInt 32700)))) (EVar "why")))) (DoExpr (EApp (EApp (EVar "Step") (EVar "docs")) (EVar "True")))))
(DFunDef false "handled" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion") (PVar "docs") (PTuple PWild (PCon "Ok" (PVar "msg")))) (EBlock (DoLet false false (PVar "step") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispatch") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "serverVersion")) (EVar "msg")) (EVar "docs"))) (DoExpr (EApp (EVar "logLine") (ELit (LString "  handled")))) (DoExpr (EVar "step"))))
(DTypeSig false "serve" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "serve" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion") (PVar "docs0")) (ELetGroup ((lgb "go" (clause ((PVar "docs") (PVar "queued")) (EMatch (EBinOp "++" (EVar "queued") (EApp (EVar "waitingMessages") (EApp (EVar "isEmpty") (EVar "queued")))) (arm (PList) () (ELit LUnit)) (arm (PCons (PVar "message") (PVar "rest")) () (EApp (EApp (EApp (EVar "serveOne") (EVar "docs")) (EVar "message")) (EVar "rest")))))) (lgb "serveOne" (clause ((PVar "docs") (PVar "message") (PVar "rest")) (EBlock (DoLet false false (PVar "isTakenBack") (EApp (EVar "takenBack") (EVar "rest"))) (DoLet false false (PVar "nextChange") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "dropWhile") (EBinOp "<<" (EVar "isTakenBack") (EVar "snd"))) (EVar "rest")) (EVar "head")) (EApp (EVar "map") (EVar "snd")))) (DoLet false false (PVar "changed") (EApp (EVar "changedDocument") (EApp (EVar "snd") (EVar "message")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "changed")) (EBinOp "==" (EApp (EApp (EVar "andThen") (EVar "nextChange")) (EVar "changedDocument")) (EVar "changed"))) (EBlock (DoExpr (EApp (EVar "logLine") (ELit (LString "  superseded")))) (DoExpr (EApp (EApp (EVar "go") (EVar "docs")) (EVar "rest")))) (EIf (EApp (EVar "isTakenBack") (EApp (EVar "snd") (EVar "message"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "id")) (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "id")) (EUnOp "-" (ELit (LInt 32800)))) (ELit (LString "the request was cancelled")))))) (EApp (EVar "toList") (EApp (EVar "requestIdOf") (EApp (EVar "snd") (EVar "message")))))) (DoExpr (EApp (EApp (EVar "go") (EVar "docs")) (EVar "rest")))) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handled") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "serverVersion")) (EVar "docs")) (EVar "message")) (arm (PCon "Step" PWild (PCon "False")) () (ELit LUnit)) (arm (PCon "Step" (PVar "after") (PCon "True")) () (EApp (EApp (EVar "go") (EVar "after")) (EVar "rest"))))))))))) (EApp (EApp (EVar "go") (EVar "docs0")) (EListLit))))
(DTypeSig false "waitingMessages" (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))
(DFunDef false "waitingMessages" ((PVar "wait")) (EIf (EBinOp "||" (EVar "wait") (EApp (EVar "inputWaiting") (ELit LUnit))) (EMatch (EApp (EVar "readMessage") (ELit LUnit)) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "message")) () (EBinOp "::" (EVar "message") (EApp (EVar "waitingMessages") (EVar "False"))))) (EListLit)))
(DTypeSig false "takenBack" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyCon "Bool"))))
(DFunDef false "takenBack" ((PVar "later")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EVar "filterMap") (EBinOp "<<" (EVar "cancelledId") (EVar "snd"))) (EVar "later"))) (DoExpr (ELam ((PVar "message")) (EMatch (EApp (EVar "requestIdOf") (EVar "message")) (arm (PCon "Some" (PVar "id")) () (EApp (EApp (EVar "elem") (EVar "id")) (EVar "ids"))) (arm (PCon "None") () (EApp (EVar "isSome") (EApp (EVar "cancelledId") (EVar "message")))))))))
(DTypeSig false "requestIdOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyApp (TyCon "Option") (TyCon "Json"))))
(DFunDef false "requestIdOf" ((PVar "message")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EVar "message"))) (ELam ((PVar "request")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "methodOf") (EVar "request"))) (ELam (PWild) (EApp (EApp (EVar "get") (ELit (LString "id"))) (EVar "request")))))))
(DTypeSig false "cancelledId" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyApp (TyCon "Option") (TyCon "Json"))))
(DFunDef false "cancelledId" ((PVar "message")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EVar "message"))) (ELam ((PVar "notice")) (EIf (EBinOp "==" (EApp (EVar "methodOf") (EVar "notice")) (EApp (EVar "Some") (ELit (LString "$/cancelRequest")))) (EApp (EApp (EVar "get") (ELit (LString "id"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "notice"))) (EVar "None")))))
(DTypeSig true "runServer" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runServer" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion")) (EBlock (DoExpr (EApp (EVar "logLine") (ELit (LString "=== medaka-lsp session start ===")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectParseCache")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "serve") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "serverVersion")) (EApp (EVar "docsWithFiles") (EApp (EVar "Some") (EApp (EVar "Ref") (EVar "omEmpty")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectParseCache")) (EVar "omEmpty"))) (DoExpr (EApp (EVar "clearSessionSourceOwners") (ELit LUnit)))))
(DTypeSig true "unit" (TyCon "Unit"))
(DFunDef false "unit" () (ELit LUnit))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true) (mem "codeText" false))))
(DUse false (UseGroup ("tools" "request_id") ((mem "requestIdIn" false))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "strictDocumentSymbols" false) (mem "symbolsFromRecovered" false) (mem "innerDecl" false) (mem "jPosition" false) (mem "jRange" false))))
(DUse false (UseGroup ("tools" "snapshot_syntax") ((mem "PreparedSyntax" false) (mem "parseSnapshotSyntax" false) (mem "prepareSnapshotSyntaxWithCheckedDecls" false) (mem "defaultParseOptions" false) (mem "snapshotSyntaxSource" false))))
(DUse false (UseGroup ("tools" "syntax_cache") ((mem "SyntaxCache" false) (mem "emptySyntaxCache" false) (mem "defaultSyntaxCacheLimits" false) (mem "lookupSyntax" false) (mem "insertSyntax" false) (mem "invalidateSyntax" false))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "syntaxStructural" false) (mem "syntaxIndex" false) (mem "syntaxTokens" false) (mem "syntaxTokenSpans" false) (mem "SourceSpan" true))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "parsedDecls" false) (mem "parsedPositions" false))))
(DUse false (UseGroup ("tools" "lsp_diagnostics") ((mem "diagnosticJsonOr" false) (mem "diagnosticWithRange" false) (mem "parseDiagnosticJson" false) (mem "parseDiagnosticActions" false) (mem "snapshotJson" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SourceSnapshot" false) (mem "SourceRevision" true) (mem "SnapshotId" true) (mem "makeSnapshot" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "diagnosticCode" false) (mem "diagnosticLoc" false))))
(DUse false (UseGroup ("driver" "errors_beside") ((mem "errorsBeside" false))))
(DUse false (UseGroup ("driver" "parse_failures") ((mem "parseFailures" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "render" false) (mem "parse" false) (mem "get" false) (mem "asString" false) (mem "asInt" false) (mem "asArray" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "FactReceipt" false) (mem "shippedInputs" false) (mem "stdlibModuleParser" false) (mem "seedSessionFacts" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" true) (mem "DiagId" true) (mem "diagIdIsSyntax" false) (mem "eachPlace" false) (mem "Severity" true) (mem "mkDiag" false) (mem "fileFront" false) (mem "FrontOutput" true) (mem "analyzeProjectKeyedSources" false) (mem "SourcesAnalysis" true) (mem "loadErrorDiag" false) (mem "judgeQuery" false) (mem "withOverrideNotes" false) (mem "projectEntryAnalysisOr" false) (mem "ProjectLoad" true) (mem "rootsOwnership" false) (mem "checkQuery" false) (mem "GraphId" false) (mem "graphIdSame" false) (mem "stdlibExportsReader" false) (mem "clearProjectPassEntries" false) (mem "internalFrontWalk" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "LoadError" true) (mem "isPreludeFile" false) (mem "stdlibHolds" false) (mem "entryFileFrom" false) (mem "parseCachedLocated" false) (mem "retainParsed" false) (mem "clearLoadedSourceRecords" false) (mem "GraphJudged" false) (mem "judgeGraphFrom" false) (mem "overrideNotesOf" false) (mem "targetSearchRootsOf" false) (mem "loadErrorMessage" false) (mem "EntryTrust" true) (mem "entryTrustFrom" false) (mem "DerivedProject" true) (mem "deriveProject" false) (mem "projectDirOf" false) (mem "projectRootFrom" false) (mem "textEntry" false) (mem "namesPrelude" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageError" false) (mem "faultSites" false) (mem "faultManifests" false) (mem "rootDependent" false) (mem "graphPackages" false) (mem "rootPackageDir" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false) (mem "baseName" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "manifestThere" false))))
(DUse false (UseGroup ("tools" "lsp_actions") ((mem "KeptLint" false) (mem "codeActionKinds" false) (mem "documentActions" false) (mem "kindAsked" false) (mem "quickFixKind" false))))
(DUse false (UseGroup ("tools" "lsp_imports") ((mem "importActions" false))))
(DUse false (UseGroup ("tools" "format_range") ((mem "rangeEdits" false))))
(DUse false (UseGroup ("tools" "lsp_client") ((mem "Client" true) (mem "actionFor" false) (mem "clientOf" false) (mem "plainClient" false) (mem "watchRegistration" false) (mem "workspaceEdit" false))))
(DUse false (UseGroup ("tools" "lsp_folding") ((mem "foldingRanges" false))))
(DUse false (UseGroup ("tools" "lsp_signature") ((mem "signatureHelp" false))))
(DUse false (UseGroup ("tools" "lsp_symbols") ((mem "workspaceSymbols" false))))
(DUse false (UseGroup ("tools" "signature_site") ((mem "CallSite" true) (mem "callSiteAt" false))))
(DUse false (UseGroup ("tools" "lsp_publish") ((mem "Owner" true) (mem "Ledger" false) (mem "emptyLedger" false) (mem "withOwned" false) (mem "homing" false) (mem "closing" false) (mem "publications" false) (mem "readersOf" false) (mem "fileUri" false) (mem "uriLocalPath" false) (mem "uriSpellings" false) (mem "projectOwners" false) (mem "shownTo" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false) (mem "offsetToSourcePosition" false) (mem "offsetToUtf16Position" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "jRangeOfLoc" false) (mem "locToLspRange" false) (mem "lspPositionToOffset" false))))
(DUse false (UseGroup ("tools" "lsp_rename") ((mem "documentEdit" false) (mem "renamable" false) (mem "renameEdits" false))))
(DUse false (UseGroup ("tools" "change_check") ((mem "Toolchain" true))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "FileEdit" true))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfileIn" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseLocatedResult" false) (mem "parseWithPositionsOpt" false) (mem "positionsDecls" false) (mem "Positions" false) (mem "DeclPos" false) (mem "declPosLine" false) (mem "declPosNameLoc" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "fileDriveName" false) (mem "internalExterns" false) (mem "resolveFile" false) (mem "TrustClass" true))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "util") ((mem "utf8Len" false) (mem "startsWith" false) (mem "allList" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "split" false) (mem "splitOnce" false) (mem "stripCR" false) (mem "stripPrefix" false) (mem "indexOf" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("array") ((mem "get" false "arrayAt"))))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "compileOrPanic" false) (mem "find" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarStamped" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "corePrivateNames" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "headMonoNode" false))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "TypeScope" false) (mem "scopeOfFile" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" true) (mem "PartialAnalysis" true) (mem "ScopeNames" true) (mem "TcReport" true) (mem "ppPubScheme" false) (mem "pubSchemeIn" false) (mem "publishedEntrySchemes" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "withTargetRefusal" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false) (mem "checkOneReportK" false) (mem "entrySplit" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "BinderKind" true) (mem "FileScopes" false) (mem "bindersNamed" false) (mem "binderOf" false) (mem "buildScopes" false) (mem "isLocalBinder" false))))
(DUse false (UseGroup ("tools" "name_places") ((mem "NamePlace" true) (mem "isUpperName" false))))
(DUse false (UseGroup ("tools" "doctest_code") ((mem "placedCode" false))))
(DUse false (UseGroup ("tools" "doc") ((mem "docsAbove" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" true))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Session" false) (mem "Site" true) (mem "SymbolKind" true) (mem "flushStores" false) (mem "newSession" false))))
(DUse false (UseGroup ("tools" "lsp_names") ((mem "Asked" false) (mem "ProjectDocument" true) (mem "askedAt" false) (mem "askedLoc" false) (mem "askedPath" false) (mem "askedText" false) (mem "definitionSites" false) (mem "RecordType" true) (mem "describedAt" false) (mem "importedAs" false) (mem "highlightSites" false) (mem "moduleMembers" false) (mem "recordFields" false) (mem "referenceSites" false) (mem "snapshotOfDocument" false) (mem "undecidedReads" false) (mem "withReads" false))))
(DUse false (UseGroup ("tools" "receivers") ((mem "Receiver" true) (mem "boundReceiver" false) (mem "receivedValue" false) (mem "withReceivers" false))))
(DUse false (UseGroup ("tools" "source_repair") ((mem "namesText" false) (mem "repairedText" false) (mem "signaturesBut" false))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "anyScope" false))))
(DUse false (UseGroup ("tools" "completion_site") ((mem "CompletionSite" true) (mem "Wanted" true) (mem "completionSiteAt" false) (mem "localsInScope" false) (mem "receiverText" false))))
(DUse false (UseGroup ("list") ((mem "dropWhile" false) (mem "head" false) (mem "take" false) (mem "unique" false) (mem "zip" false) (mem "uniqueOn" false) (mem "maximumBy" false) (mem "partition" false) (mem "findMap" false) (mem "reverse" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TyConOrigin" true) (mem "locLine" false) (mem "Decl" true) (mem "ExternDecl" true) (mem "Ty" true) (mem "Loc" true) (mem "Variant" true) (mem "ConPayload" true) (mem "LetBind" true) (mem "UsePath" true))))
(DData Public "Docs" () ((variant "Docs" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Ledger") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kept"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Int") (TyCon "EditorCache")))) ())
(DData Abstract "EditorCache" () ((variant "EditorCache" (ConNamed (field "ecSyntax" (TyCon "SyntaxCache")) (field "ecFiles" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "FactReceipt"))))) (field "ecLint" (TyApp (TyCon "Option") (TyCon "KeptLint"))) (field "ecSymbols" (TyCon "Session")) (field "ecRepaired" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "String"))))) (field "ecClient" (TyCon "Client"))))) ())
(DData Abstract "Kept" () ((variant "KeptOne" (ConPos (TyCon "String") (TyCon "HoverEnv"))) (variant "KeptGraph" (ConPos (TyCon "String") (TyCon "GraphId") (TyCon "PartialAnalysis")))) ())
(DTypeSig true "emptyDocs" (TyCon "Docs"))
(DFunDef false "emptyDocs" () (EApp (EVar "docsWithFiles") (EVar "None")))
(DTypeSig false "docsWithFiles" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "FactReceipt")))) (TyCon "Docs")))
(DFunDef false "docsWithFiles" ((PVar "files")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EListLit)) (EVar "emptyLedger")) (EListLit)) (EListLit)) (EListLit)) (ELit (LInt 0))) (ERecordCreate "EditorCache" ((fa "ecSyntax" (EApp (EVar "emptySyntaxCache") (EVar "defaultSyntaxCacheLimits"))) (fa "ecFiles" (EVar "files")) (fa "ecLint" (EVar "None")) (fa "ecSymbols" (EApp (EVar "newSession") (ELit LUnit))) (fa "ecRepaired" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "ecClient" (EVar "plainClient"))))))
(DTypeSig true "docsPut" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyCon "Docs")))))
(DFunDef false "docsPut" ((PVar "uri") (PVar "src") (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EBinOp "::" (ETuple (EVar "uri") (EVar "src")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "xs")))) (EVar "ledger")) (EVar "kept")) (EVar "versions")) (EBinOp "::" (ETuple (EVar "uri") (EVar "next")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "generations")))) (EBinOp "+" (EVar "next") (ELit (LInt 1)))) (ERecordUpdate (EVar "cache") ((fa "ecSyntax" (EApp (EApp (EVar "invalidateSyntax") (EVar "uri")) (EFieldAccess (EVar "cache") "ecSyntax")))))))
(DTypeSig true "mcpDocumentKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "mcpDocumentKey" ((PVar "path")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EApp (EApp (EVar "startsWith") (ELit (LString "./"))) (EVar "path"))) (EApp (EApp (EVar "startsWith") (ELit (LString "../"))) (EVar "path"))) (EVar "path") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "None") () (EBinOp "++" (ELit (LString "./")) (EVar "path"))) (arm (PCon "Some" (PVar "slash")) () (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString ":"))) (EVar "path")) (arm (PCon "Some" (PVar "colon")) () (EIf (EBinOp "<" (EVar "colon") (EVar "slash")) (EBinOp "++" (ELit (LString "./")) (EVar "path")) (EVar "path"))) (arm (PCon "None") () (EVar "path"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "docsKeep" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Kept")) (TyFun (TyCon "Docs") (TyCon "Docs")))))
(DFunDef false "docsKeep" ((PVar "uri") (PVar "k") (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache"))) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "kept"))) (DoLet false false (PVar "kept2") (EMatch (EVar "k") (arm (PCon "Some" (PVar "v")) () (EBinOp "::" (ETuple (EVar "uri") (EVar "v")) (EVar "rest"))) (arm (PCon "None") () (EVar "rest")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "xs")) (EVar "ledger")) (EVar "kept2")) (EVar "versions")) (EVar "generations")) (EVar "next")) (EVar "cache")))))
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
(DTypeSig true "documentSymbols" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "documentSymbols" ((PVar "src")) (EApp (EVar "strictDocumentSymbols") (EVar "src")))
(DTypeSig false "docEnv" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "HoverEnv"))))))
(DFunDef false "docEnv" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "docId") (PVar "userRaw")) (EBlock (DoLet false false (PVar "walk") (EApp (EApp (EApp (EVar "internalFrontWalk") (EListLit)) (EVar "runtimeSrc")) (EVar "coreSrc"))) (DoLet false false (PVar "resolved") (EApp (EApp (EApp (EVar "resolveFile") (EVar "walk")) (EApp (EVar "fileDriveName") (EVar "docId"))) (EApp (EApp (EApp (EVar "desugarStamped") (EVar "docId")) (ELit (LString ""))) (EVar "userRaw")))) (DoExpr (EApp (EApp (EVar "reportEnv") (EVar "docId")) (EApp (EApp (EApp (EVar "checkOneReportK") (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit))) (EVar "False")) (EVar "resolved"))))))
(DTypeSig false "reportEnv" (TyFun (TyCon "String") (TyFun (TyCon "TcReport") (TyCon "HoverEnv"))))
(DFunDef false "reportEnv" ((PVar "docId") (PVar "report")) (EBlock (DoLet false false (PTuple (PVar "preludeSchemes") (PVar "ownSchemes") PWild PWild) (EApp (EVar "entrySplit") (EVar "report"))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "hoverEnvOf") (EVar "ownSchemes")) (EVar "preludeSchemes")) (EFieldAccess (EVar "report") "trPartial"))) (DoExpr (ERecordUpdate (EVar "env") ((fa "heTypeScope" (EApp (EApp (EVar "scopeOfFile") (EVar "docId")) (EFieldAccess (EVar "env") "heTypeScope"))))))))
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
(DFunDef false "hoverFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "sourceCursor") (EVar "src")) (EVar "params"))) (ELam ((PVar "cursor")) (EApp (EApp (EVar "writtenNameAt") (EApp (EVar "placedCode") (EVar "src"))) (EVar "cursor"))))) (DoExpr (EMatch (EVar "asked") (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "name")) () (EBlock (DoLet false false (PVar "prepared") (EApp (EApp (EVar "docsPrepare") (EVar "uri")) (EVar "docs"))) (DoLet false false (PVar "scopes") (EApp (EVar "scopesOf") (EApp (EApp (EApp (EVar "docsParsed") (EVar "uri")) (EVar "src")) (EVar "prepared")))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs"))) (DoLet false true (PVar "typedAs") (ELam ((PVar "spelled")) (EApp (EApp (EVar "$core.andThen") (EVar "env")) (ELam ((PVar "known")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "hoverSchemeAt") (EVar "scopes")) (EVar "known")) (EVar "spelled"))) (ELam ((PVar "hit")) (EApp (EVar "Some") (ETuple (EVar "hit") (EApp (EVar "displayText") (EApp (EApp (EVar "ppHoverScheme") (EFieldAccess (EVar "known") "heTypeScope")) (EVar "hit"))))))))))) (DoExpr (EMatch (EApp (EVar "typedAs") (EVar "name")) (arm (PCon "Some" (PTuple (PCon "LocalHit" PWild) (PVar "shown"))) () (ETuple (EApp (EApp (EVar "jHover") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "name") "wnText"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "")))) (ELit (LString ""))) (EVar "prepared"))) (arm (PVar "typed") () (EBlock (DoLet false false (PVar "about") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EApp (EVar "askedOf") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "prepared")))) (DoLet false false (PVar "declared") (EApp (EApp (EMethodRef "andThen") (EVar "about")) (EApp (EVar "describedAt") (EVar "docsAbove")))) (DoLet false false (PVar "aliased") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "andThen") (EVar "about")) (EVar "importedAs"))) (ELam ((PVar "alias")) (EApp (EVar "typedAs") (ERecordUpdate (EVar "name") ((fa "wnText" (EVar "alias")))))))) (DoLet false false (PVar "unsettled") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortValue")) (EApp (EVar "isSome") (EApp (EVar "toOption") (EApp (EVar "bufferDecls") (EVar "src")))))) (DoLet false false (PVar "shown") (EMatch (ETuple (EApp (EApp (EMethodRef "orElse") (EVar "typed")) (EVar "aliased")) (EVar "declared")) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "shown"))) PWild) () (EApp (EApp (EVar "jHover") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "name") "wnText"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "")))) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "snd")) (EVar "declared")))) (arm (PTuple (PCon "None") PWild) ((GBool (EVar "unsettled"))) (EVar "JNull")) (arm (PTuple (PCon "None") (PCon "Some" (PTuple (PVar "text") (PVar "doc")))) () (EApp (EApp (EVar "jHover") (EVar "text")) (EVar "doc"))) (arm (PTuple (PCon "None") (PCon "None")) () (EVar "JNull")))) (DoExpr (ETuple (EVar "shown") (EVar "prepared")))))))))))))
(DTypeSig false "jHover" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Json"))))
(DFunDef false "jHover" ((PVar "code") (PVar "doc")) (EBlock (DoLet false false (PVar "block") (EBinOp "++" (EBinOp "++" (ELit (LString "```medaka\n")) (EApp (EVar "$core.display") (EApp (EVar "displayText") (EVar "code")))) (ELit (LString "\n```")))) (DoLet false false (PVar "value") (EIf (EBinOp "==" (EVar "doc") (ELit (LString ""))) (EVar "block") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "block"))) (ELit (LString "\n\n"))) (EApp (EVar "$core.display") (EVar "doc"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "contents")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (ELit (LString "markdown")))) (ETuple (ELit (LString "value")) (EApp (EVar "JString") (EVar "value")))))))))))
(DTypeSig true "typeAtPoint" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))))))
(DFunDef false "typeAtPoint" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "filePath") (PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPoints") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "filePath")) (EVar "src")) (EVar "line")) (EListLit (EVar "col"))) (arm (PList (PVar "answer")) () (EVar "answer")) (arm PWild () (EVar "None"))))
(DTypeSig true "typeAtPoints" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))))))))))
(DFunDef false "typeAtPoints" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "filePath") (PVar "src") (PVar "line") (PVar "cols")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPointsWithIndex") (EApp (EVar "indexSource") (EVar "src"))) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "filePath")) (EVar "src")) (EVar "line")) (EVar "cols")))
(DTypeSig true "typeAtPointsWithIndex" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))))))))))
(DFunDef false "typeAtPointsWithIndex" ((PVar "index") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "filePath") (PVar "src") (PVar "line") (PVar "cols")) (EBlock (DoLet false false (PVar "tokens") (EApp (EVar "placedCode") (EVar "src"))) (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (ELam ((PVar "col")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "position")) (EApp (EApp (EVar "jPosition") (EVar "line")) (EVar "col"))))) (EApp (EVar "sourceCursorIndexed") (EMethodRef "index"))) (EApp (EDictApp "flatMap") (EApp (EVar "writtenNameAt") (EVar "tokens")))))) (EVar "cols"))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EVar "isNone")) (EVar "names")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "None"))) (EVar "cols")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "mcpDocumentKey") (EVar "filePath"))) (DoLet false false (PVar "docs") (EApp (EApp (EApp (EVar "docsPut") (EVar "key")) (EVar "src")) (EVar "emptyDocs"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "key")) (EVar "src")) (EVar "docs")) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "None"))) (EVar "cols"))) (arm (PCon "Some" (PVar "env")) () (EBlock (DoLet false false (PVar "scopes") (EApp (EVar "scopesOf") (EApp (EVar "parseWithPositionsOpt") (EVar "src")))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EDictApp "flatMap") (ELam ((PVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "hit")) (EApp (EVar "displayText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "name") "wnText"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppHoverScheme") (EFieldAccess (EVar "env") "heTypeScope")) (EVar "hit")))) (ELit (LString "")))))) (EApp (EApp (EApp (EVar "hoverSchemeAt") (EVar "scopes")) (EVar "env")) (EVar "name")))))) (EVar "names"))))))))))))
(DTypeSig false "hoverEnvFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "HoverEnv"))))))))))
(DFunDef false "hoverEnvFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "docs")) (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectEntryEnv") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs"))) (arm (PCon "Ok" (PVar "decls")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "docEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "decls")) (EVar "docs"))))))
(DTypeSig false "projectEntryEnv" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "HoverEnv"))))))))))
(DFunDef false "projectEntryEnv" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "docs")) (EBlock (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EVar "editorProjectLoad") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri"))) (EApp (EApp (EVar "openNamesOf") (EVar "uri")) (EVar "docs"))) (EVar "docs"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "pa")) (EApp (EApp (EApp (EVar "hoverEnvOf") (EApp (EVar "publishedEntrySchemes") (EFieldAccess (EVar "pa") "paSchemes"))) (EListLit)) (EVar "pa")))) (EApp (EApp (EApp (EVar "projectEntryAnalysisOr") (EApp (EVar "stdlibExportsReader") (EApp (EApp (EVar "placedRoots") (EVar "stdlibDir")) (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri"))))) (EApp (EApp (EApp (EVar "keptGraph") (EVar "uri")) (EVar "src")) (EVar "docs"))) (EVar "load"))))))
(DTypeSig false "editorProjectLoad" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Placement") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "ProjectLoad")))))))
(DFunDef false "editorProjectLoad" ((PVar "prelude") (PVar "placement") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "entryFile") (PVar "readIn")) (EApp (EApp (EVar "lspEntryReadIn") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "placement"))) (DoLet false false (PVar "read") (EApp (EApp (EVar "readIn") (EVar "opens")) (EVar "docs"))) (DoLet false false (PCon "Docs" PWild PWild PWild PWild PWild PWild (PVar "cache")) (EVar "docs")) (DoLet false false (PVar "notice") (ELam ((PVar "msg")) (EApp (EVar "writeMessage") (EApp (EApp (EVar "notificationMsg") (ELit (LString "window/logMessage"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EVar "msg"))))))))) (DoLet false false (PVar "roots") (EMatch (EVar "placement") (arm (PCon "OnDisk" PWild (PVar "derived")) () (EListLit (EApp (EVar "projectDirOf") (EVar "derived")) (EFieldAccess (EVar "prelude") "pnStdlibDir"))) (arm (PCon "NoFile" PWild) () (EListLit (EFieldAccess (EVar "prelude") "pnStdlibDir"))))) (DoLet false false (PVar "ownership") (EApp (EApp (EVar "rootsOwnership") (EVar "entryFile")) (EVar "roots"))) (DoLet false false (PVar "prepare") (ELam ((PVar "receipts") (PVar "mods")) (EBlock (DoLet false false (PTuple (PVar "flat") (PVar "owned")) (EApp (EVar "ownership") (EVar "mods"))) (DoLet false false (PVar "files") (EApp (EApp (EApp (EApp (EApp (EVar "seedSessionFacts") (EVar "receipts")) (EVar "notice")) (EVar "prelude")) (EVar "owned")) (EVar "mods"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EDictApp "flat")) (EVar "owned")) (EVar "files")))))) (DoExpr (ERecordCreate "ProjectLoad" ((fa "plCache" (EVar "projectCache")) (fa "plParseCache" (EVar "projectParseCache")) (fa "plParse" (EApp (EApp (EApp (EVar "stdlibModuleParser") (EVar "True")) (EVar "notice")) (EVar "prelude"))) (fa "plFacts" (EApp (EApp (EMethodRef "map") (EVar "prepare")) (EFieldAccess (EVar "cache") "ecFiles"))) (fa "plOwnership" (EVar "ownership")) (fa "plRead" (EVar "read")) (fa "plEntry" (EVar "entryFile")) (fa "plRoots" (EVar "roots")) (fa "plRuntimeSrc" (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (fa "plCoreSrc" (EFieldAccess (EVar "prelude") "pnCoreSrc")))))))
(DTypeSig false "keptGraph" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyCon "GraphId") (TyApp (TyCon "Option") (TyCon "PartialAnalysis")))))))
(DFunDef false "keptGraph" ((PVar "uri") (PVar "src") (PVar "docs") (PVar "current")) (EMatch (EApp (EApp (EVar "docsKept") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PCon "KeptGraph" (PVar "keptSrc") (PVar "keptId") (PVar "pa"))) () (EIf (EBinOp "&&" (EBinOp "==" (EVar "keptSrc") (EVar "src")) (EApp (EApp (EVar "graphIdSame") (EVar "keptId")) (EVar "current"))) (EApp (EVar "Some") (EVar "pa")) (EVar "None"))) (arm PWild () (EVar "None"))))
(DData Private "HoverHit" () ((variant "EnvHit" (ConPos (TyCon "PubScheme"))) (variant "LocalHit" (ConPos (TyCon "PubScheme"))) (variant "SeedHit" (ConPos (TyCon "PubScheme")))) ())
(DData Private "WrittenName" () ((variant "WrittenName" (ConNamed (field "wnText" (TyCon "String")) (field "wnLoc" (TyCon "Loc")) (field "wnQualified" (TyApp (TyCon "Option") (TyCon "String"))) (field "wnHead" (TyCon "Bool")) (field "wnSort" (TyCon "NameSort"))))) ())
(DData Private "NameSort" () ((variant "SortValue" (ConPos)) (variant "SortConstructor" (ConPos)) (variant "SortType" (ConPos)) (variant "SortField" (ConPos)) (variant "SortQualifier" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NameSort")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SortValue") (PCon "SortValue")) () (EVar "True")) (arm (PTuple (PCon "SortConstructor") (PCon "SortConstructor")) () (EVar "True")) (arm (PTuple (PCon "SortType") (PCon "SortType")) () (EVar "True")) (arm (PTuple (PCon "SortField") (PCon "SortField")) () (EVar "True")) (arm (PTuple (PCon "SortQualifier") (PCon "SortQualifier")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "nameSort" (TyFun (TyCon "Tok") (TyFun (TyCon "NamePlace") (TyCon "NameSort"))))
(DFunDef false "nameSort" ((PVar "tok") (PVar "place")) (EBlock (DoLet false false (PVar "upper") (EApp (EVar "isUpperName") (EFieldAccess (EVar "tok") "tkText"))) (DoExpr (EMatch (EVar "place") (arm PWild ((GBool (EFieldAccess (EVar "tok") "tkQualifier"))) (EVar "SortQualifier")) (arm (POr (PCon "PlaceType") (PCon "PlaceTypeHead")) () (EVar "SortType")) (arm (PCon "PlaceField") () (EVar "SortField")) (arm (PCon "PlaceImport") ((GBool (EVar "upper"))) (EVar "SortType")) (arm PWild ((GBool (EVar "upper"))) (EVar "SortConstructor")) (arm PWild () (EVar "SortValue"))))))
(DTypeSig false "writtenNameAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Tok") (TyCon "NamePlace"))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "WrittenName")))))
(DFunDef false "writtenNameAt" ((PVar "tokens")) (EApp (EVar "nameCovering") (EApp (EVar "writtenNames") (EVar "tokens"))))
(DTypeSig false "nameCovering" (TyFun (TyApp (TyCon "List") (TyCon "WrittenName")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "WrittenName")))))
(DFunDef false "nameCovering" ((PVar "names") (PTuple (PVar "line") (PVar "col"))) (EApp (EApp (EVar "findMap") (ELam ((PVar "name")) (EMatch (EFieldAccess (EVar "name") "wnLoc") (arm (PCon "Loc" PWild (PVar "l") (PVar "c") PWild (PVar "ec")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "l") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EBinOp "<=" (EVar "c") (EVar "col"))) (EBinOp "<=" (EVar "col") (EVar "ec"))))) (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))) (EVar "names")))
(DTypeSig false "writtenNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Tok") (TyCon "NamePlace"))) (TyApp (TyCon "List") (TyCon "WrittenName"))))
(DFunDef false "writtenNames" ((PVar "tokens")) (ELetGroup ((lgb "go" (clause (PWild PWild (PVar "names") (PList)) (EApp (EVar "reverse") (EVar "names"))) (clause ((PVar "before") (PVar "above") (PVar "names") (PCons (PTuple (PVar "tok") (PVar "place")) (PVar "rest"))) (EBlock (DoLet false false (PVar "line") (EApp (EVar "locLine") (EFieldAccess (EVar "tok") "tkLoc"))) (DoLet false false (PVar "qualifier") (EIf (EBinOp "&&" (EFieldAccess (EVar "tok") "tkAfterDot") (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkPath"))) (EVar "before") (EVar "None"))) (DoLet false false (PVar "name") (ERecordCreate "WrittenName" ((fa "wnText" (EFieldAccess (EVar "tok") "tkText")) (fa "wnLoc" (EFieldAccess (EVar "tok") "tkLoc")) (fa "wnQualified" (EApp (EApp (EMethodRef "map") (ELam ((PVar "q")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "tok") "tkText"))) (ELit (LString ""))))) (EVar "qualifier"))) (fa "wnHead" (EBinOp "&&" (EBinOp "<" (EVar "above") (EVar "line")) (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkInBrace")))) (fa "wnSort" (EIf (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "tok") "tkAfterDot") (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkPath"))) (EApp (EVar "isNone") (EVar "qualifier"))) (EVar "SortField") (EApp (EApp (EVar "nameSort") (EVar "tok")) (EVar "place"))))))) (DoLet false false (PVar "next") (EIf (EFieldAccess (EVar "tok") "tkQualifier") (EApp (EVar "Some") (EFieldAccess (EVar "tok") "tkText")) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "next")) (EVar "line")) (EBinOp "::" (EVar "name") (EVar "names"))) (EVar "rest"))))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "None")) (ELit (LInt 0))) (EListLit)) (EVar "tokens"))))
(DTypeSig false "scopesOf" (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyApp (TyCon "Option") (TyCon "FileScopes"))))
(DFunDef false "scopesOf" () (EApp (EMethodRef "map") (ELam ((PTuple (PVar "decls") PWild)) (EApp (EVar "buildScopes") (EVar "decls")))))
(DTypeSig false "hoverSchemeAt" (TyFun (TyApp (TyCon "Option") (TyCon "FileScopes")) (TyFun (TyCon "HoverEnv") (TyFun (TyCon "WrittenName") (TyApp (TyCon "Option") (TyCon "HoverHit"))))))
(DFunDef false "hoverSchemeAt" ((PVar "scopes") (PVar "env") (PVar "name")) (EMatch (EFieldAccess (EVar "name") "wnQualified") (arm PWild ((GBool (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortField")) (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortType"))))) (EVar "None")) (arm PWild ((GBool (EApp (EVar "isUpperName") (EFieldAccess (EVar "name") "wnText")))) (EIf (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortConstructor")) (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EApp (EFieldAccess (EVar "env") "heNames") (ELit LUnit)) "snCtors") (EApp (EVar "lookupSchemeL") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "name") "wnText")) (EFieldAccess (EVar "name") "wnQualified")))) (EApp (EMethodRef "map") (EVar "EnvHit"))) (EVar "None"))) (arm (PCon "Some" (PVar "qualified")) () (EApp (EApp (EVar "globalScheme") (EVar "qualified")) (EVar "env"))) (arm (PCon "None") () (EMatch (EApp (EApp (EDictApp "flatMap") (EApp (EVar "localBinderAt") (EVar "name"))) (EVar "scopes")) (arm (PCon "Some" (PVar "binder")) () (EApp (EApp (EMethodRef "map") (EVar "LocalHit")) (EApp (EApp (EVar "binderScheme") (EVar "binder")) (EFieldAccess (EVar "env") "heLocals")))) (arm (PCon "None") () (EApp (EApp (EVar "globalScheme") (EFieldAccess (EVar "name") "wnText")) (EVar "env")))))))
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
(DTypeSig false "handleHover" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))))
(DFunDef false "handleHover" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "updated")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "src")) () (EBlock (DoExpr (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")))) (DoLet false false (PVar "text") (EApp (EVar "repairedSource") (EVar "src"))) (DoExpr (EIf (EBinOp "==" (EVar "text") (EVar "src")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "params")) (EVar "docs")) (EBlock (DoLet false false (PVar "answer") (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "text")) (EVar "docs")) (ELam ((PVar "held") (PVar "docs2")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "held")) (EVar "params")) (EVar "docs2")))))) (DoExpr (ETuple (EVar "answer") (EVar "docs")))))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (DoExpr (EVar "updated"))))
(DData Private "Offer" () ((variant "Offer" (ConPos (TyCon "String") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "PubScheme"))))) ())
(DTypeSig false "kindFunction" (TyCon "Int"))
(DFunDef false "kindFunction" () (ELit (LInt 3)))
(DTypeSig false "kindConstructor" (TyCon "Int"))
(DFunDef false "kindConstructor" () (ELit (LInt 4)))
(DTypeSig false "kindModule" (TyCon "Int"))
(DFunDef false "kindModule" () (ELit (LInt 9)))
(DTypeSig false "kindField" (TyCon "Int"))
(DFunDef false "kindField" () (ELit (LInt 5)))
(DTypeSig false "kindVariable" (TyCon "Int"))
(DFunDef false "kindVariable" () (ELit (LInt 6)))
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
(DFunDef false "offersAt" ((PVar "place") (PVar "names") (PVar "values")) (ELetGroup ((lgb "valueOffers" (clause () (EApp (EApp (EVar "schemeOffers") (EVar "kindFunction")) (EVar "values"))))) (EMatch (EVar "place") (arm (PCon "PlaceValue") () (EBinOp "++" (EVar "valueOffers") (EApp (EApp (EVar "schemeOffers") (EVar "kindConstructor")) (EFieldAccess (EVar "names") "snCtors")))) (arm (PCon "PlaceType") () (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "plainOffers") (EVar "kindType")) (EFieldAccess (EVar "names") "snTypes")) (EApp (EApp (EVar "plainOffers") (EVar "kindInterface")) (EFieldAccess (EVar "names") "snIfaces"))) (EApp (EApp (EVar "plainOffers") (EVar "kindLabel")) (EFieldAccess (EVar "names") "snLabels")))) (arm (POr (PCon "PlaceTypeHead") (PCon "PlaceConstructor") (PCon "PlaceField") (PCon "PlaceImport")) () (EListLit)))))
(DTypeSig false "schemeOffers" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "schemeOffers" ((PVar "kind")) (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "scheme"))) (EApp (EApp (EApp (EVar "Offer") (EVar "n")) (EVar "kind")) (EApp (EVar "Some") (EVar "scheme"))))))
(DTypeSig false "plainOffers" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "plainOffers" ((PVar "kind")) (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "Offer") (EVar "n")) (EVar "kind")) (EVar "None")))))
(DTypeSig false "completionFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Json"))))))))))
(DFunDef false "completionFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "params") (PVar "docs")) (EMatch (EApp (EApp (EVar "lspPositionToOffset") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "position"))) (EVar "params"))) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "offset")) ((GBool (EBinOp "&&" (EApp (EApp (EVar "isTyped") (ELit (LString "."))) (EVar "params")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EBinOp "-" (EVar "offset") (ELit (LInt 2))))) (EVar "offset")) (EVar "src")) (ELit (LString "..")))))) (EApp (EVar "jArray") (EListLit))) (arm (PCon "Some" (PVar "offset")) () (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "completionSiteAt") (EVar "src")) (EVar "offset"))) (DoLet false false (PTuple (PVar "scope") (PVar "offers")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "offersFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "site")) (EVar "docs"))) (DoExpr (EApp (EVar "jArray") (EApp (EApp (EApp (EVar "filterCompletions") (EVar "scope")) (EFieldAccess (EVar "site") "stPrefix")) (EVar "offers"))))))))
(DTypeSig false "isTyped" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Bool"))))
(DFunDef false "isTyped" ((PVar "char") (PVar "params")) (EBinOp "==" (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "context"))) (EVar "params"))) (EApp (EVar "fieldStr") (ELit (LString "triggerCharacter")))) (EApp (EVar "Some") (EVar "char"))))
(DTypeSig false "offersFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CompletionSite") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "TypeScope") (TyApp (TyCon "List") (TyCon "Offer"))))))))))))
(DFunDef false "offersFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "site") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "document") PWild) (EApp (EApp (EApp (EApp (EVar "projectDocument") (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs"))) (DoLet false false (PVar "session") (EFieldAccess (EApp (EVar "editorCache") (EVar "docs")) "ecSymbols")) (DoLet false true (PVar "checked") (ELam ((PVar "text")) (EApp (EApp (EVar "signaturesBut") (EApp (EVar "fst") (EFieldAccess (EVar "site") "stAt"))) (EApp (EVar "repairedSource") (EVar "text"))))) (DoLet false false (PVar "whole") (EIf (EApp (EApp (EApp (EVar "isChecked") (EVar "uri")) (EVar "src")) (EVar "docs")) (EVar "src") (EApp (EVar "checked") (EFieldAccess (EVar "site") "stText")))) (DoLet false true (PVar "envOf") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "whole")) (EVar "docs")) (ELam ((PVar "text") (PVar "held")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "completionEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "text")) (EVar "held")))))) (DoLet false true (PVar "fieldsOf") (ELam ((PVar "record")) (EApp (EApp (EVar "plainOffers") (EVar "kindField")) (EApp (EApp (EApp (EVar "recordFields") (EVar "session")) (EVar "document")) (EVar "record"))))) (DoExpr (EMatch (EFieldAccess (EVar "site") "stWanted") (arm (PCon "Unknown") () (ETuple (EVar "anyScope") (EListLit))) (arm (PCon "MemberOf" (PVar "spelling")) () (EBlock (DoLet false true (PVar "offer") (ELam ((PTuple (PVar "name") (PVar "kind"))) (EApp (EApp (EApp (EVar "Offer") (EVar "name")) (EApp (EVar "memberKind") (EVar "kind"))) (EVar "None")))) (DoLet false false (PTuple (PVar "asked") PWild) (EApp (EApp (EApp (EApp (EVar "projectDocument") (EVar "stdlibDir")) (EVar "uri")) (EFieldAccess (EVar "site") "stText")) (EApp (EApp (EApp (EVar "docsPut") (EVar "uri")) (EFieldAccess (EVar "site") "stText")) (EVar "docs")))) (DoExpr (ETuple (EVar "anyScope") (EApp (EApp (EMethodRef "map") (EVar "offer")) (EApp (EApp (EApp (EVar "moduleMembers") (EVar "session")) (EVar "asked")) (EVar "spelling"))))))) (arm (PCon "LabelOf" (PVar "constructor")) () (ETuple (EVar "anyScope") (EApp (EVar "fieldsOf") (EApp (EVar "Written") (EVar "constructor"))))) (arm (PCon "FieldOf" (PVar "receiver")) () (EBlock (DoLet false false (PVar "record") (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "receiverText") (EVar "site")) (EVar "receiver"))) (ELam ((PVar "text")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "boundRecords") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "docs")) (EApp (EVar "checked") (EVar "text"))) (EListLit (EApp (EVar "receivedValue") (ELit (LInt 0))))) (EVar "head")) (EApp (EApp (EVar "option") (EVar "None")) (EVar "snd")))))) (DoExpr (ETuple (EVar "anyScope") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "fieldsOf")) (EVar "record")))))) (arm (PCon "NameIn" (PVar "place") (PVar "qualifier")) () (EMatch (EApp (EVar "envOf") (ELit LUnit)) (arm (PCon "None") () (ETuple (EVar "anyScope") (EListLit))) (arm (PCon "Some" (PTuple (PVar "env") (PVar "values"))) () (EBlock (DoLet false false (PVar "locals") (EIf (EBinOp "&&" (EBinOp "==" (EVar "place") (EVar "PlaceValue")) (EApp (EVar "isNone") (EVar "qualifier"))) (EApp (EApp (EVar "localOffers") (EVar "env")) (EApp (EVar "localsInScope") (EVar "site"))) (EListLit))) (DoLet false false (PVar "known") (EApp (EApp (EApp (EVar "offersAt") (EVar "place")) (EApp (EFieldAccess (EVar "env") "heNames") (ELit LUnit))) (EVar "values"))) (DoLet false false (PVar "offered") (EBinOp "++" (EBinOp "++" (EVar "locals") (EApp (EVar "qualifiersOf") (EVar "known"))) (EVar "known"))) (DoExpr (ETuple (EFieldAccess (EVar "env") "heTypeScope") (EApp (EApp (EApp (EVar "option") (EVar "offered")) (ELam ((PVar "q")) (EApp (EApp (EVar "qualifiedOffers") (EVar "q")) (EVar "offered")))) (EVar "qualifier"))))))))))))
(DTypeSig false "isChecked" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyCon "Bool")))))
(DFunDef false "isChecked" ((PVar "uri") (PVar "src") (PVar "docs")) (EMatch (EApp (EApp (EVar "docsKept") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (POr (PCon "KeptOne" (PVar "text") PWild) (PCon "KeptGraph" (PVar "text") PWild PWild))) () (EBinOp "==" (EVar "text") (EVar "src"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "qualifiersOf" (TyFun (TyApp (TyCon "List") (TyCon "Offer")) (TyApp (TyCon "List") (TyCon "Offer"))))
(DFunDef false "qualifiersOf" ((PVar "offers")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "offers") (EApp (EMethodRef "filterMap") (ELam ((PCon "Offer" (PVar "name") PWild PWild)) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "splitOnce") (ELit (LString "."))) (EVar "name")))))) (EVar "unique")) (EApp (EVar "plainOffers") (EVar "kindModule"))))
(DTypeSig false "localOffers" (TyFun (TyCon "HoverEnv") (TyFun (TyApp (TyCon "List") (TyCon "Binder")) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "localOffers" ((PVar "env")) (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EApp (EApp (EVar "Offer") (EFieldAccess (EVar "b") "binderName")) (EVar "kindVariable")) (EApp (EApp (EVar "binderScheme") (EVar "b")) (EFieldAccess (EVar "env") "heLocals"))))))
(DTypeSig false "memberKind" (TyFun (TyCon "SymbolKind") (TyCon "Int")))
(DFunDef false "memberKind" ((PCon "KindType")) (EVar "kindType"))
(DFunDef false "memberKind" ((PCon "KindInterface")) (EVar "kindInterface"))
(DFunDef false "memberKind" ((PCon "KindEffect")) (EVar "kindLabel"))
(DFunDef false "memberKind" (PWild) (EVar "kindFunction"))
(DTypeSig false "recordTypeOf" (TyFun (TyApp (TyCon "Option") (TyCon "FileScopes")) (TyFun (TyCon "HoverEnv") (TyFun (TyCon "Tok") (TyApp (TyCon "Option") (TyCon "RecordType"))))))
(DFunDef false "recordTypeOf" ((PVar "scopes") (PVar "env") (PVar "tok")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EApp (EVar "writtenNames") (EListLit (ETuple (EVar "tok") (EVar "PlaceValue")))))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "hoverSchemeAt") (EVar "scopes")) (EVar "env")) (EVar "name"))) (ELam ((PVar "hit")) (EApp (EVar "recordOf") (EVar "hit")))))))
(DTypeSig false "recordOf" (TyFun (TyCon "HoverHit") (TyApp (TyCon "Option") (TyCon "RecordType"))))
(DFunDef false "recordOf" ((POr (PCon "EnvHit" (PVar "p")) (PCon "LocalHit" (PVar "p")) (PCon "SeedHit" (PVar "p")))) (EBlock (DoLet false false (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t")) (EFieldAccess (EVar "p") "psScheme")) (DoExpr (EMatch (EApp (EVar "headMonoNode") (EVar "t")) (arm (PCon "TCon" (PVar "name") (PCon "OriginModule" (PVar "declarer"))) () (EApp (EVar "Some") (EApp (EApp (EVar "DeclaredIn") (EVar "declarer")) (EVar "name")))) (arm (PCon "TCon" (PVar "name") PWild) () (EApp (EVar "Some") (EApp (EVar "Written") (EVar "name")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "scopesOfSource" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "FileScopes"))))
(DFunDef false "scopesOfSource" ((PVar "text")) (EApp (EVar "scopesOf") (EApp (EVar "parseWithPositionsOpt") (EVar "text"))))
(DTypeSig false "readAs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyVar "a")))) (TyEffect ("IO") None (TyVar "a")))))))
(DFunDef false "readAs" ((PVar "uri") (PVar "text") (PVar "docs") (PVar "ask")) (EIf (EBinOp "==" (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (EApp (EVar "Some") (EVar "text"))) (EApp (EApp (EVar "ask") (EVar "text")) (EVar "docs")) (EBlock (DoLet false false (PVar "held") (EUnOp "!" (EVar "projectCache"))) (DoLet false false (PVar "answer") (EApp (EApp (EVar "ask") (EVar "text")) (EApp (EApp (EApp (EVar "docsPut") (EVar "uri")) (EVar "text")) (EVar "docs")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EVar "held"))) (DoExpr (EVar "answer")))))
(DTypeSig false "qualifiedOffers" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Offer")) (TyApp (TyCon "List") (TyCon "Offer")))))
(DFunDef false "qualifiedOffers" ((PVar "q")) (EApp (EMethodRef "filterMap") (ELam ((PCon "Offer" (PVar "name") (PVar "kind") (PVar "scheme"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "Offer") (EVar "n")) (EVar "kind")) (EVar "scheme")))) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString ".")))) (EVar "name"))))))
(DTypeSig false "completionEnvFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "HoverEnv") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))))))))))))
(DFunDef false "completionEnvFor" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "docs")) (ELetGroup ((lgb "trust" (clause () (EApp (EApp (EVar "placedTrust") (EVar "stdlibDir")) (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri"))))) (lgb "primitives" (clause () (EIf (EFieldAccess (EVar "trust") "etTrusted") (EListLit) (EVar "internalExterns")))) (lgb "private" (clause () (EApp (EApp (EVar "omFromNames") (EVar "primitives")) (EApp (EVar "corePrivateNames") (EApp (EVar "desugaredPrelude") (EVar "coreSrc")))))) (lgb "offered" (clause ((PVar "imported")) (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "name") PWild)) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "$"))) (EVar "name"))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "imported")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "private")))))))))) (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "env")) (ETuple (EVar "env") (EBinOp "++" (EFieldAccess (EVar "env") "heSchemes") (EApp (EApp (EVar "offered") (EFieldAccess (EVar "env") "heImported")) (EBinOp "++" (EFieldAccess (EVar "env") "hePrelude") (EFieldAccess (EVar "env") "heSeed"))))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectEntryEnv") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "docEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "decls")) (EVar "docs"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "env") (EBinOp "++" (EFieldAccess (EVar "env") "heSchemes") (EApp (EApp (EVar "offered") (EVar "omEmpty")) (EBinOp "++" (EFieldAccess (EVar "env") "hePrelude") (EFieldAccess (EVar "env") "heSeed"))))))))))))
(DTypeSig false "handleCompletion" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "handleCompletion" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "src")) () (EBlock (DoExpr (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "completionFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "params")) (EVar "docs"))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
(DTypeSig false "handleSignatureHelp" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "handleSignatureHelp" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "requestUri") (EVar "params"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lspPositionToOffset") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "position"))) (EVar "params")))) (ELam ((PVar "offset")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "callSiteAt") (EVar "src")) (EVar "offset"))) (ELam ((PVar "call")) (ELet false PWild (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "calledType") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "offset")) (EVar "call")) (EVar "docs"))) (ELam ((PVar "type'")) (EApp (EApp (EApp (EApp (EVar "signatureHelp") (EFieldAccess (EFieldAccess (EApp (EVar "editorCache") (EVar "docs")) "ecClient") "clOffsets")) (EApp (EApp (EApp (EVar "stringSlice") (EFieldAccess (EVar "call") "caFrom")) (EFieldAccess (EVar "call") "caTo")) (EVar "src"))) (EVar "type'")) (EFieldAccess (EVar "call") "caArgument")))))))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EVar "result")))))))
(DTypeSig false "calledType" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "CallSite") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))))))
(DFunDef false "calledType" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "offset") (PVar "call") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EApp (EVar "indexSource") (EVar "src"))) (EFieldAccess (EVar "call") "caTo"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "line") (PVar "col")) () (ELet false (PVar "isName") (EApp (EVar "isWrittenName") (EApp (EApp (EApp (EVar "stringSlice") (EFieldAccess (EVar "call") "caFrom")) (EFieldAccess (EVar "call") "caTo")) (EVar "src"))) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "&&" (EVar "isName") (EApp (EApp (EApp (EVar "isChecked") (EVar "uri")) (EVar "src")) (EVar "docs"))) (EApp (EVar "Some") (ETuple (EVar "src") (ELit (LInt 0)))) (EBlock (DoLet false false (PVar "applied") (ERecordCreate "Receiver" ((fa "reWhole" (EFieldAccess (EVar "call") "caFrom")) (fa "reFrom" (EFieldAccess (EVar "call") "caFrom")) (fa "reTo" (EFieldAccess (EVar "call") "caTo"))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "bound")) (ETuple (EApp (EApp (EVar "signaturesBut") (EVar "line")) (EApp (EVar "repairedSource") (EVar "bound"))) (EBinOp "-" (EApp (EVar "stringLength") (EApp (EApp (EVar "boundReceiver") (ELit (LInt 0))) (ELit (LString "")))) (ELit (LInt 2)))))) (EApp (EApp (EVar "receiverText") (EApp (EApp (EVar "completionSiteAt") (EVar "src")) (EVar "offset"))) (EVar "applied"))))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "text") (PVar "moved")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "text")) (EVar "docs")) (ELam ((PVar "held") (PVar "docs2")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "held")) (EVar "docs2"))))) (ELam ((PVar "env")) (ELet false (PVar "scopes") (EApp (EVar "scopesOfSource") (EVar "text")) (EApp (EApp (EVar "$core.andThen") (EIf (EVar "isName") (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "writtenNameAt") (EApp (EVar "placedCode") (EVar "text"))) (ETuple (EBinOp "-" (EVar "line") (ELit (LInt 1))) (EBinOp "+" (EVar "col") (EVar "moved"))))) (EApp (EApp (EVar "hoverSchemeAt") (EVar "scopes")) (EVar "env"))) (EApp (EApp (EVar "$core.andThen") (EVar "scopes")) (ELam ((PVar "seen")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EApp (EApp (EVar "bindersNamed") (EVar "seen")) (EApp (EVar "receivedValue") (ELit (LInt 0)))))) (ELam ((PVar "binder")) (EApp (EApp (EMethodRef "map") (EVar "LocalHit")) (EApp (EApp (EVar "binderScheme") (EVar "binder")) (EFieldAccess (EVar "env") "heLocals"))))))))) (ELam ((PVar "hit")) (EApp (EVar "Some") (EApp (EVar "displayText") (EApp (EApp (EVar "ppHoverScheme") (EFieldAccess (EVar "env") "heTypeScope")) (EVar "hit")))))))))))))))))))
(DTypeSig false "isWrittenName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isWrittenName" ((PVar "text")) (EMatch (EApp (EVar "reverse") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "text"))) (arm (PCons (PVar "name") (PVar "qualifiers")) () (EBinOp "&&" (EApp (EApp (EDictApp "all") (EVar "isIdentChar")) (EApp (EMethodRef "toList") (EApp (EVar "stringToChars") (EVar "name")))) (EApp (EApp (EDictApp "all") (EVar "isUpperName")) (EVar "qualifiers")))) (arm (PList) () (EVar "False"))))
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
(DFunDef false "handleInlayHint" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "src")) () (EBlock (DoExpr (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EApp (EVar "repairedSource") (EVar "src"))) (EVar "docs")) (ELam ((PVar "text") (PVar "held")) (EApp (EVar "jArray") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlayHints") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "text")) (EVar "held")))))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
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
(DFunDef false "semanticLegend" () (EListLit (ELit (LString "keyword")) (ELit (LString "class")) (ELit (LString "macro")) (ELit (LString "function")) (ELit (LString "property")) (ELit (LString "string")) (ELit (LString "number")) (ELit (LString "selfParameter")) (ELit (LString "namespace"))))
(DTypeSig false "semanticTokensOptions" (TyCon "Json"))
(DFunDef false "semanticTokensOptions" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "legend")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "tokenTypes")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "semanticLegend")))) (ETuple (ELit (LString "tokenModifiers")) (EApp (EVar "jArray") (EListLit)))))) (ETuple (ELit (LString "full")) (EApp (EVar "JBool") (EVar "True"))))))
(DData Private "SMode" () ((variant "MExpr" (ConPos)) (variant "MType" (ConPos)) (variant "MDataHead" (ConPos)) (variant "MDataVariant" (ConPos)) (variant "MDataPayload" (ConPos)) (variant "MIfaceOne" (ConPos)) (variant "MIfaceMany" (ConPos)) (variant "MImport" (ConPos)) (variant "MMembers" (ConPos))) ())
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
(DFunDef false "upperRole" ((PCon "MImport")) (ELit (LInt 8)))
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
(DFunDef false "nextMode" ((POr (PCon "TExtern") (PCon "TEffect")) PWild) (EVar "MType"))
(DFunDef false "nextMode" ((PCon "TImport") PWild) (EVar "MImport"))
(DFunDef false "nextMode" ((POr (PCon "TLBrace") (PCon "TDotLBrace")) (PCon "MImport")) (EVar "MMembers"))
(DFunDef false "nextMode" (PWild (PAs "mode" (POr (PCon "MImport") (PCon "MMembers")))) (EVar "mode"))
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
(DTypeSig false "classifyBefore" (TyFun (TyCon "Token") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyCon "SemCtx") (TyTuple (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "SemCtx"))))))
(DFunDef false "classifyBefore" ((PCon "TUpper" PWild) (PCons (PCon "TDot") PWild) (PCon "SemCtx" (PVar "depth") PWild (PVar "mode"))) (ETuple (EApp (EVar "Some") (ELit (LInt 8))) (EApp (EApp (EApp (EVar "SemCtx") (EVar "depth")) (EVar "False")) (EVar "mode"))))
(DFunDef false "classifyBefore" ((PVar "tok") PWild (PVar "ctx")) (EApp (EApp (EVar "classify") (EVar "tok")) (EVar "ctx")))
(DTypeSig false "semToksOf" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "SemCtx") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "SemTok"))))))))
(DFunDef false "semToksOf" (PWild (PList) PWild PWild) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "semToksOf" (PWild PWild (PList) PWild) (EApp (EVar "Err") (ELit (LString "semantic token spans ended before the token stream"))))
(DFunDef false "semToksOf" ((PVar "arr") (PCons (PVar "t") (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps")) (PVar "ctx")) (EMatch (EApp (EApp (EApp (EVar "classifyBefore") (EVar "t")) (EVar "ts")) (EVar "ctx")) (arm (PTuple (PVar "roleOpt") (PVar "ctx2")) () (EMatch (EVar "roleOpt") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "ts")) (EVar "ps")) (EVar "ctx2"))) (arm (PCon "Some" (PVar "ty")) () (EIf (EBinOp ">=" (EVar "s") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "ts")) (EVar "ps")) (EVar "ctx2")) (EMatch (ETuple (EApp (EApp (EVar "offsetToUtf16Position") (EVar "arr")) (EVar "s")) (EApp (EApp (EVar "offsetToUtf16Position") (EVar "arr")) (EVar "e"))) (arm (PTuple (PCon "Some" (PTuple (PVar "sl") (PVar "sc"))) (PCon "Some" (PTuple (PVar "el") (PVar "ec")))) () (EIf (EBinOp "==" (EVar "sl") (EVar "el")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "SemTok") (EVar "sl")) (EVar "sc")) (EBinOp "-" (EVar "ec") (EVar "sc"))) (EVar "ty")) (EVar "$sec$s")))) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "ts")) (EVar "ps")) (EVar "ctx2"))) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "ts")) (EVar "ps")) (EVar "ctx2")))) (arm PWild () (EApp (EVar "Err") (ELit (LString "semantic token endpoint is not a source boundary")))))))))))
(DTypeSig false "encodeSemToks" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "SemTok")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "encodeSemToks" (PWild PWild (PList)) (EListLit))
(DFunDef false "encodeSemToks" ((PVar "prevLine") (PVar "prevChar") (PCons (PCon "SemTok" (PVar "line") (PVar "ch") (PVar "len") (PVar "ty")) (PVar "rest"))) (EBlock (DoLet false false (PVar "dLine") (EBinOp "-" (EVar "line") (EVar "prevLine"))) (DoLet false false (PVar "dChar") (EIf (EBinOp "==" (EVar "dLine") (ELit (LInt 0))) (EBinOp "-" (EVar "ch") (EVar "prevChar")) (EVar "ch"))) (DoExpr (EBinOp "::" (EVar "dLine") (EBinOp "::" (EVar "dChar") (EBinOp "::" (EVar "len") (EBinOp "::" (EVar "ty") (EBinOp "::" (ELit (LInt 0)) (EApp (EApp (EApp (EVar "encodeSemToks") (EVar "line")) (EVar "ch")) (EVar "rest"))))))))))
(DTypeSig false "semanticTokensData" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "semanticTokensData" ((PVar "src")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "indexSource") (EVar "src"))) (DoExpr (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "encodeSemToks") (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EVar "arr")) (EVar "toks")) (EVar "pairs")) (EApp (EApp (EApp (EVar "SemCtx") (ELit (LInt 0))) (EVar "True")) (EVar "MExpr")))))))))
(DTypeSig false "semanticTokensPrepared" (TyFun (TyCon "PreparedSyntax") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "semanticTokensPrepared" ((PVar "prepared")) (EMatch (EApp (EVar "snapshotSyntaxSource") (EVar "prepared")) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "syntax unavailable")))) (arm (PCon "Some" (PVar "syntax")) () (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EMethodRef "map") (ELam ((PCon "SourceSpan" (PVar "a") (PVar "b"))) (ETuple (EVar "a") (EVar "b")))) (EApp (EMethodRef "toList") (EApp (EVar "syntaxTokenSpans") (EVar "syntax"))))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "encodeSemToks") (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "semToksOf") (EApp (EVar "syntaxIndex") (EVar "syntax"))) (EApp (EMethodRef "toList") (EApp (EVar "syntaxTokens") (EVar "syntax")))) (EVar "pairs")) (EApp (EApp (EApp (EVar "SemCtx") (ELit (LInt 0))) (EVar "True")) (EVar "MExpr")))))))))
(DTypeSig false "initializeResultFor" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "initializeResultFor" ((PVar "serverVersion")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "capabilities")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "textDocumentSync")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "codeActionProvider")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "codeActionKinds")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "codeActionKinds"))))))) (ETuple (ELit (LString "documentFormattingProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "documentRangeFormattingProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "foldingRangeProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "workspaceSymbolProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "signatureHelpProvider")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "triggerCharacters")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString " "))) (EApp (EVar "JString") (ELit (LString "("))))))))) (ETuple (ELit (LString "documentSymbolProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "definitionProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "documentHighlightProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "referencesProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "renameProvider")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "prepareProvider")) (EApp (EVar "JBool") (EVar "True")))))) (ETuple (ELit (LString "hoverProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "completionProvider")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "triggerCharacters")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "."))))))))) (ETuple (ELit (LString "inlayHintProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "semanticTokensProvider")) (EVar "semanticTokensOptions"))))) (ETuple (ELit (LString "serverInfo")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (ELit (LString "medaka-lsp")))) (ETuple (ELit (LString "version")) (EApp (EVar "JString") (EVar "serverVersion")))))))))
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
(DTypeSig false "judgeDocument" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag")))))))))))
(DFunDef false "judgeDocument" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "placement") (PVar "opens") (PVar "docs") (PVar "text")) (EMatch (EApp (EVar "parseLocatedResult") (EVar "text")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EBlock (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EVar "editorProjectLoad") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (EVar "placement")) (EVar "opens")) (EVar "docs"))) (DoLet false false (PVar "read") (EFieldAccess (EVar "load") "plRead")) (DoLet false false (PVar "entry") (EFieldAccess (EVar "load") "plEntry")) (DoExpr (EApp (EApp (EVar "judgeQuery") (EApp (EVar "stdlibExportsReader") (EApp (EApp (EVar "placedRoots") (EVar "stdlibDir")) (EVar "placement")))) (EApp (EApp (EVar "checkQuery") (ERecordUpdate (EVar "load") ((fa "plCache" (EApp (EVar "Ref") (EUnOp "!" (EFieldAccess (EVar "load") "plCache")))) (fa "plParseCache" (EApp (EVar "Ref") (EUnOp "!" (EFieldAccess (EVar "load") "plParseCache")))) (fa "plRead" (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "entry")) (EApp (EVar "Some") (EVar "text")) (EApp (EVar "read") (EVar "path")))))))) (EVar "stdlibDir")))))) (arm (PCon "Ok" (PVar "decls")) () (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "singleDocumentDiagnostics") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "placement")) (EVar "decls"))))))
(DTypeSig false "analyzeDocument" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Placement") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Analysis")))))))))))
(DFunDef false "analyzeDocument" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "placement") (PVar "uri") (PVar "text") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "own") (ELam ((PVar "ds")) (EListLit (ETuple (EApp (EVar "OwnerDoc") (EVar "uri")) (EListLit (ETuple (EApp (EVar "placedName") (EVar "placement")) (EVar "ds"))))))) (DoExpr (EMatch (EApp (EApp (EVar "parseCachedLocated") (EVar "projectParseCache")) (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PTuple (PVar "project") (PVar "atDoc")) (EApp (EApp (EApp (EVar "graphJudgement") (EVar "stdlibDir")) (EVar "placement")) (EVar "text"))) (DoLet false true (PVar "judge") (ELam ((PVar "other")) (EIf (EApp (EMethodRef "isEmpty") (EVar "atDoc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "judgeDocument") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "placement")) (EVar "opens")) (EVar "docs")) (EVar "other")) (EListLit)))) (DoExpr (EApp (EApp (EApp (EVar "Analysis") (EBinOp "++" (EVar "project") (EApp (EVar "own") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "errorsBeside") (EVar "judge")) (ELit (LString ""))) (EVar "text")) (EVar "e")) (EVar "atDoc"))))) (EVar "omEmpty")) (EVar "None"))))) (arm (PCon "Ok" (PVar "decls")) () (EIf (EApp (EVar "anyImport") (EVar "decls")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectAnalysis") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "placement")) (EVar "uri")) (EVar "text")) (EVar "opens")) (EVar "docs")) (EBlock (DoExpr (EApp (EApp (EVar "retainParsed") (EVar "projectParseCache")) (EListLit (EVar "text")))) (DoLet false false (PTuple (PVar "diags") (PVar "driven")) (EApp (EApp (EApp (EApp (EApp (EVar "singleDocumentDiagnostics") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "placement")) (EVar "decls"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "$core.andThen") (EVar "driven")) (ELam ((PVar "report")) (ELet false (PVar "docId") (EApp (EApp (EVar "documentId") (EVar "stdlibDir")) (EVar "placement")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "report") "trPartial") "paModule") (EApp (EVar "fileDriveName") (EVar "docId"))) (EApp (EVar "Some") (EApp (EApp (EVar "KeptOne") (EVar "text")) (EApp (EApp (EVar "reportEnv") (EVar "docId")) (EVar "report")))) (EVar "None")))))) (DoLet false false (PTuple (PVar "project") (PVar "atDoc")) (EApp (EApp (EApp (EVar "graphJudgement") (EVar "stdlibDir")) (EVar "placement")) (EVar "text"))) (DoExpr (EApp (EApp (EApp (EVar "Analysis") (EBinOp "++" (EVar "project") (EApp (EVar "own") (EBinOp "++" (EVar "diags") (EVar "atDoc"))))) (EVar "omEmpty")) (EVar "kept"))))))))))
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
(DTypeSig false "openReader" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "openReader" ((PVar "stdlibDir") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "stdlibRoot") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "stdlibDir")))) (ELit (LString "/")))) (DoLet false false (PVar "stdlibOpen") (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "key") PWild)) (EApp (EApp (EVar "startsWith") (EVar "stdlibRoot")) (EVar "key")))) (EVar "opens"))) (DoExpr (ELam ((PVar "path")) (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "stdlibOpen")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/")))) (EVar "path"))) (EVar "None") (EMatch (EApp (EApp (EVar "openDocumentAt") (EVar "opens")) (EVar "path")) (arm (PTuple PWild (PCon "Some" (PVar "uri"))) () (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (arm (PTuple PWild (PCon "None")) () (EVar "None"))))))))
(DTypeSig false "publishJudged" (TyFun (TyCon "Docs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "publishJudged" ((PVar "docs") (PVar "opens") (PVar "uri") (PVar "sources") (PVar "judged")) (EBlock (DoLet false false (PTuple (PVar "gone") (PVar "before")) (EApp (EApp (EApp (EVar "leftProject") (EVar "uri")) (EApp (EVar "docsLedger") (EVar "docs"))) (EVar "judged"))) (DoLet false false (PVar "keyOf") (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "uri")) (EApp (EVar "documentKey") (EVar "uri")) (EApp (EVar "ledgerKey") (EVar "path"))))) (DoLet false false (PVar "located") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "owner") (PVar "files"))) (ETuple (EVar "owner") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") (PVar "ds"))) (ETuple (EVar "path") (EApp (EVar "keyOf") (EVar "path")) (EVar "ds")))) (EVar "files"))))) (EBinOp "++" (EVar "gone") (EVar "judged")))) (DoLet false false (PVar "texts") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple PWild (PVar "files"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "path") (PVar "real") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "real")) (EVar "text")) (EVar "m"))) (arm (PCon "None") () (EVar "m"))))) (EVar "acc")) (EVar "files")))) (EVar "omEmpty")) (EVar "located"))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ledger") (PTuple (PVar "owner") (PVar "files"))) (EApp (EApp (EApp (EVar "withOwned") (EVar "owner")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "real") (PVar "ds"))) (ETuple (EVar "real") (EVar "ds")))) (EVar "files"))) (EVar "ledger")))) (EVar "before")) (EVar "located"))) (DoLet false false (PTuple (PVar "shown") (PVar "published")) (EApp (EApp (EApp (EVar "publications") (EVar "before")) (EVar "after")) (EVar "opens"))) (DoExpr (EApp (EApp (EApp (EVar "publishShown") (EVar "docs")) (EVar "texts")) (EVar "shown"))) (DoExpr (EApp (EApp (EVar "docsSetLedger") (EVar "published")) (EVar "docs")))))
(DTypeSig false "handleDidClose" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "handleDidClose" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "docs")) (EBlock (DoLet false false (PVar "readers") (EApp (EApp (EVar "closeReaders") (EVar "uri")) (EVar "docs"))) (DoLet false false (PVar "closed") (EApp (EApp (EVar "closedDocs") (EVar "uri")) (EVar "docs"))) (DoLet false false (PCon "Docs" (PVar "xs") PWild PWild PWild PWild PWild PWild) (EVar "closed")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyseReaders") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EApp (EVar "openTable") (EVar "xs"))) (EVar "readers")) (EVar "closed")))))
(DTypeSig false "handleWatchedFiles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "handleWatchedFiles" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PCon "Docs" (PVar "xs") (PVar "ledger") PWild PWild PWild PWild PWild) (EVar "docs")) (DoLet false false (PVar "table") (EApp (EVar "openTable") (EVar "xs"))) (DoLet false false (PVar "changes") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EVar "asArray") (EApp (EApp (EVar "fieldOr") (ELit (LString "changes"))) (EVar "params")))) (EApp (EMethodRef "filterMap") (ELam ((PVar "change")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EVar "change"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "type"))) (EVar "change")))) (ELam ((PVar "kind")) (EApp (EVar "Some") (ETuple (EVar "uri") (EApp (EVar "documentKey") (EVar "uri")) (EVar "kind")))))))))) (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "key") PWild)) (EApp (EVar "isNone") (EApp (EApp (EVar "docsLookup") (EVar "key")) (EVar "table"))))))) (DoLet false true (PVar "moves") (ELam ((PTuple (PVar "uri") PWild (PVar "kind"))) (EBinOp "||" (EBinOp "/=" (EVar "kind") (ELit (LInt 2))) (EApp (EApp (EVar "endsWith") (ELit (LString "/medaka.toml"))) (EVar "uri"))))) (DoLet false false (PVar "open") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "xs"))) (DoLet false false (PVar "readers") (EIf (EApp (EApp (EDictApp "any") (EVar "moves")) (EVar "changes")) (EVar "open") (EApp (EVar "unique") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "uri") (PVar "key") PWild)) (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "uri")) (EVar "key")) (EVar "open")) (EVar "ledger")))) (EVar "changes"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyseReaders") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "table")) (EVar "readers")) (EVar "docs")))))
(DTypeSig false "analyseReaders" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))))
(DFunDef false "analyseReaders" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "table") (PVar "readers") (PVar "docs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "reader")) (EMatch (EApp (EApp (EVar "docsGet") (EVar "reader")) (EVar "acc")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "publishFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "table")) (EVar "reader")) (EVar "text")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EVar "docs")) (EVar "readers")))
(DTypeSig false "readersOfFile" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "readersOfFile" ((PVar "uri") (PCon "Docs" (PVar "xs") (PVar "ledger") PWild PWild PWild PWild PWild)) (EBlock (DoLet false false (PVar "key") (EApp (EVar "documentKey") (EVar "uri"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EBinOp "/=" (EApp (EVar "documentKey") (EVar "r")) (EVar "key")))) (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "uri")) (EVar "key")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "xs"))) (EVar "ledger"))))))
(DTypeSig false "closeReaders" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "closeReaders" ((PVar "uri") (PCon "Docs" (PVar "xs") (PVar "ledger") PWild PWild PWild PWild PWild)) (EMatch (EApp (EApp (EVar "docsLookup") (EVar "uri")) (EVar "xs")) (arm (PCon "None") () (EListLit)) (arm (PVar "buffer") () (EBlock (DoLet false false (PVar "unchanged") (EBinOp "&&" (EBinOp "==" (EApp (EVar "diskText") (EVar "uri")) (EVar "buffer")) (EBinOp "==" (EApp (EApp (EVar "readersText") (EVar "uri")) (EVar "xs")) (EApp (EApp (EVar "readersText") (EVar "uri")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "xs")))))) (DoExpr (EIf (EVar "unchanged") (EListLit) (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "uri")) (EApp (EVar "documentKey") (EVar "uri"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "xs"))) (EVar "ledger"))))))))
(DTypeSig false "diskText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "diskText" ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "pathOfUri") (EVar "uri"))) (ELam ((PVar "path")) (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path"))))))
(DTypeSig false "readersText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "readersText" ((PVar "uri") (PVar "xs")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "documentKey") (EVar "uri"))) (DoLet false false (PVar "buffer") (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "u") (PVar "text"))) (EIf (EBinOp "==" (EApp (EVar "documentKey") (EVar "u")) (EVar "key")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))) (EVar "xs"))) (DoExpr (EMatch (EVar "buffer") (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "diskText") (EVar "uri")))))))
(DTypeSig false "publishEdit" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))))
(DFunDef false "publishEdit" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "text") (PVar "version") (PVar "docs")) (EBlock (DoLet false false (PVar "docs2") (EApp (EApp (EApp (EVar "docsSetVersion") (EVar "uri")) (EVar "version")) (EApp (EApp (EApp (EVar "docsPut") (EVar "uri")) (EVar "text")) (EVar "docs")))) (DoLet false false (PCon "Docs" (PVar "xs") PWild PWild PWild PWild PWild PWild) (EVar "docs2")) (DoLet false false (PCon "Docs" (PVar "before") PWild PWild PWild PWild PWild PWild) (EVar "docs")) (DoLet false false (PVar "table") (EApp (EVar "openTable") (EVar "xs"))) (DoLet false false (PVar "docs3") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "publishFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "table")) (EVar "uri")) (EVar "text")) (EVar "docs2"))) (DoExpr (EMatch (EApp (EApp (EVar "readersOfFile") (EVar "uri")) (EVar "docs3")) (arm (PList) () (EVar "docs3")) (arm (PVar "readers") () (EIf (EBinOp "==" (EApp (EApp (EVar "readersText") (EVar "uri")) (EVar "before")) (EApp (EVar "Some") (EVar "text"))) (EVar "docs3") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyseReaders") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "table")) (EVar "readers")) (EVar "docs3"))))))))
(DTypeSig false "closedDocs" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))
(DFunDef false "closedDocs" ((PVar "uri") (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache"))) (EBlock (DoLet false false (PVar "open") (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "xs"))) (DoLet false false (PVar "opens") (EApp (EApp (EVar "openNames") (EVar "uri")) (EVar "open"))) (DoLet false false (PTuple (PVar "shown") (PVar "closed")) (EApp (EApp (EApp (EVar "closing") (EVar "uri")) (EVar "opens")) (EVar "ledger"))) (DoLet false false (PVar "docs") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "open")) (EVar "closed")) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "kept"))) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "versions"))) (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "generations"))) (EVar "next")) (ERecordUpdate (EVar "cache") ((fa "ecSyntax" (EApp (EApp (EVar "invalidateSyntax") (EVar "uri")) (EFieldAccess (EVar "cache") "ecSyntax"))))))) (DoExpr (EApp (EApp (EApp (EVar "publishShown") (EVar "docs")) (EVar "omEmpty")) (EVar "shown"))) (DoExpr (EVar "docs"))))
(DTypeSig false "publishShown" (TyFun (TyCon "Docs") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "publishShown" ((PVar "docs") (PVar "texts") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "uri") (PVar "ds")) (PVar "rest"))) (EBlock (DoLet false false (PVar "diagnostics") (EMatch (EApp (EApp (EApp (EApp (EVar "shownText") (EVar "docs")) (EVar "texts")) (EVar "uri")) (EVar "ds")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EApp (EVar "shownJson") (EVar "docs")) (EVar "uri")) (EVar "text")) (EVar "ds"))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (EApp (EVar "diagnosticWithRange") (EApp (EApp (EApp (EApp (EVar "jRange") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EDictApp "flatMap") (EVar "eachPlace")) (EVar "ds")))))) (DoLet false false (PVar "params") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EVar "diagnostics")))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "notificationMsg") (ELit (LString "textDocument/publishDiagnostics"))) (EVar "params")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "shownText" (TyFun (TyCon "Docs") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "shownText" ((PVar "docs") (PVar "texts") (PVar "uri") (PVar "ds")) (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EIf (EApp (EMethodRef "isEmpty") (EVar "ds")) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "pathOfUri") (EVar "uri"))) (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "texts")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path")))))))))))
(DTypeSig false "shownJson" (TyFun (TyCon "Docs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "shownJson" ((PVar "docs") (PVar "uri") (PVar "text") (PVar "ds")) (EMatch (EApp (EApp (EVar "docsSnapshot") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PVar "snapshot")) ((GBool (EApp (EApp (EDictApp "any") (EVar "isSyntaxDiag")) (EVar "ds")))) (EMatch (EApp (EVar "parseLocatedResult") (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "failures") (EApp (EApp (EVar "parseFailures") (EVar "text")) (EVar "e"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EMatch (EApp (EVar "head") (EApp (EApp (EMethodRef "filter") (EApp (EVar "saidBy") (EVar "d"))) (EVar "failures"))) (arm (PCon "Some" (PVar "failure")) () (EListLit (EApp (EApp (EApp (EApp (EVar "parseDiagnosticJson") (EVar "snapshot")) (EApp (EVar "wholeDocRange") (EVar "text"))) (EVar "d")) (EVar "failure")))) (arm (PCon "None") () (EApp (EApp (EVar "diagsToJson") (EVar "text")) (EListLit (EVar "d"))))))) (EVar "ds"))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "diagsToJson") (EVar "text")) (EVar "ds"))))) (arm PWild () (EApp (EApp (EVar "diagsToJson") (EVar "text")) (EVar "ds")))))
(DTypeSig false "saidBy" (TyFun (TyCon "Diag") (TyFun (TyCon "ParseDiagnostic") (TyCon "Bool"))))
(DFunDef false "saidBy" ((PCon "Diag" PWild (PVar "code") PWild (PVar "at") PWild PWild PWild) (PVar "failure")) (EBinOp "&&" (EBinOp "==" (EVar "code") (EApp (EVar "Coded") (EApp (EVar "diagnosticCode") (EVar "failure")))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "startOf")) (EVar "at")) (EApp (EVar "Some") (EApp (EVar "startOf") (EApp (EVar "diagnosticLoc") (EVar "failure")))))))
(DTypeSig false "startOf" (TyFun (TyCon "Loc") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "startOf" ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (ETuple (EVar "line") (EVar "col")))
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
(DTypeSig false "handleCodeAction" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))
(DFunDef false "handleCodeAction" ((PVar "stdlibDir") (PVar "id") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "actions") (PVar "left")) (EApp (EApp (EApp (EVar "codeActionsFor") (EVar "stdlibDir")) (EVar "params")) (EVar "docs"))) (DoLet false false (PVar "shown") (EApp (EApp (EMethodRef "map") (EApp (EVar "actionFor") (EFieldAccess (EApp (EVar "editorCache") (EVar "docs")) "ecClient"))) (EVar "actions"))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "id")) (EApp (EVar "jArray") (EVar "shown"))))) (DoExpr (EVar "left"))))
(DTypeSig false "codeActionsFor" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyCon "Docs")))))))
(DFunDef false "codeActionsFor" ((PVar "stdlibDir") (PVar "params") (PVar "docs")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EListLit) (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EMatch (ETuple (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (EApp (EApp (EVar "docsSnapshot") (EVar "uri")) (EVar "docs"))) (arm (PTuple (PCon "Some" (PVar "text")) (PCon "Some" (PVar "snapshot"))) () (EMatch (EApp (EVar "bufferDecls") (EVar "text")) (arm (PCon "Err" (PVar "e")) () (ETuple (EApp (EApp (EApp (EApp (EVar "parseErrorActions") (EVar "params")) (EVar "snapshot")) (EVar "text")) (EVar "e")) (EVar "docs"))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache")) (EVar "docs")) (DoLet false false (PVar "shown") (EApp (EApp (EApp (EVar "shownTo") (EVar "uri")) (EApp (EVar "documentKey") (EVar "uri"))) (EVar "ledger"))) (DoLet false false (PVar "range") (EApp (EApp (EVar "fieldOr") (ELit (LString "range"))) (EVar "params"))) (DoLet false false (PVar "context") (EApp (EApp (EVar "fieldOr") (ELit (LString "context"))) (EVar "params"))) (DoLet false false (PVar "imports") (EIf (EApp (EApp (EVar "kindAsked") (EVar "context")) (EVar "quickFixKind")) (EApp (EApp (EApp (EApp (EApp (EVar "importActions") (EFieldAccess (EVar "cache") "ecSymbols")) (ELam (PWild) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EVar "projectDocument") (EVar "stdlibDir")) (EVar "uri")) (EVar "text")) (EVar "docs"))))) (EVar "snapshot")) (EVar "shown")) (EVar "range")) (EListLit))) (DoLet false false (PTuple (PVar "actions") (PVar "linted")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "documentActions") (EFieldAccess (EVar "cache") "ecLint")) (EVar "snapshot")) (EApp (EVar "pathOfUri") (EVar "uri"))) (EVar "shown")) (EVar "range")) (EVar "context"))) (DoExpr (ETuple (EBinOp "++" (EVar "imports") (EVar "actions")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "xs")) (EVar "ledger")) (EVar "kept")) (EVar "versions")) (EVar "generations")) (EVar "next")) (ERecordUpdate (EVar "cache") ((fa "ecLint" (EVar "linted"))))))))))) (arm PWild () (ETuple (EListLit) (EVar "docs")))))))
(DTypeSig false "parseErrorActions" (TyFun (TyCon "Json") (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "parseErrorActions" ((PVar "params") (PVar "snapshot") (PVar "text") (PVar "e")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "text"))) (DoLet false false (PVar "context") (EApp (EApp (EVar "fieldOr") (ELit (LString "context"))) (EVar "params"))) (DoLet false false (PVar "diagnostics") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "fieldOr") (ELit (LString "diagnostics"))) (EVar "context")) (EVar "asArray")) (EApp (EMethodRef "map") (EMethodRef "toList"))) (EApp (EVar "optionOr") (EListLit)))) (DoLet false true (PVar "isNamed") (ELam ((PVar "pd")) (EBlock (DoLet false false (PVar "range") (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EVar "locToLspRange") (EMethodRef "index")) (EApp (EVar "diagnosticLoc") (EVar "pd"))))) (DoExpr (EApp (EApp (EDictApp "any") (EApp (EApp (EApp (EVar "actionDiagnosticMatches") (EVar "snapshot")) (EApp (EVar "codeText") (EApp (EVar "diagnosticCode") (EVar "pd")))) (EVar "range"))) (EVar "diagnostics")))))) (DoExpr (EIf (EApp (EApp (EVar "kindAsked") (EVar "context")) (ELit (LString "quickfix"))) (EApp (EApp (EVar "parseDiagnosticActions") (EVar "snapshot")) (EApp (EApp (EMethodRef "filter") (EVar "isNamed")) (EApp (EApp (EVar "parseFailures") (EVar "text")) (EVar "e")))) (EListLit)))))
(DTypeSig false "handleFormatting" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleFormatting" ((PVar "idJson") (PVar "params") (PVar "docs")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (arm (PCon "Some" (PVar "src")) () (EMatch (EApp (EVar "formattingEdits") (EVar "src")) (arm (PList) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EListLit))))) (arm (PVar "edits") () (EMatch (EApp (EVar "pinnedFormatRefusal") (EVar "uri")) (arm (PCon "Some" (PVar "refusal")) () (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32803)))) (EVar "refusal")))) (arm (PCon "None") () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EVar "edits")))))))))))))
(DTypeSig false "handleRangeFormatting" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleRangeFormatting" ((PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "edits") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "andThen") (EApp (EVar "requestUri") (EVar "params"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))))) (ELam ((PVar "src")) (ELet false (PVar "range") (EApp (EApp (EVar "fieldOr") (ELit (LString "range"))) (EVar "params")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "start"))) (EVar "range"))))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "end"))) (EVar "range"))))) (ELam ((PVar "last'")) (ELet false (PVar "isBefore") (EBinOp "==" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "end"))) (EVar "range")))) (EApp (EVar "Some") (ELit (LInt 0)))) (ELet false (PVar "end") (EIf (EBinOp "&&" (EVar "isBefore") (EBinOp ">" (EVar "last'") (EVar "first"))) (EVar "last'") (EBinOp "+" (EVar "last'") (ELit (LInt 1)))) (EApp (EVar "Some") (ETuple (EVar "src") (EApp (EApp (EApp (EVar "rangeEdits") (EVar "src")) (EBinOp "+" (EVar "first") (ELit (LInt 1)))) (EVar "end")))))))))))))) (DoLet false false (PVar "refusal") (EApp (EApp (EMethodRef "andThen") (EApp (EVar "requestUri") (EVar "params"))) (EVar "pinnedFormatRefusal"))) (DoExpr (EMatch (ETuple (EVar "edits") (EVar "refusal")) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (arm (PTuple (PCon "Some" (PTuple PWild (PCons PWild PWild))) (PCon "Some" (PVar "why"))) () (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32803)))) (EVar "why")))) (arm (PTuple (PCon "Some" (PTuple (PVar "src") (PVar "found"))) PWild) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoLet false true (PVar "place") (ELam ((PVar "offset")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (ELam ((PVar "at")) (EApp (EApp (EVar "uncurry") (EVar "jPosition")) (EVar "at")))) (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EVar "offset"))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "from") (PVar "to") (PVar "new"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "start")) (EApp (EVar "place") (EVar "from"))) (ETuple (ELit (LString "end")) (EApp (EVar "place") (EVar "to")))))) (ETuple (ELit (LString "newText")) (EApp (EVar "JString") (EVar "new"))))))) (EVar "found"))))))))))))
(DTypeSig false "handleFoldingRange" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleFoldingRange" ((PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "texts") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "requestUri") (EVar "params"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "src")) (EApp (EVar "Some") (EApp (EVar "unique") (EBinOp "::" (EVar "src") (EApp (EMethodRef "toList") (EApp (EApp (EVar "docsRepaired") (EVar "uri")) (EVar "docs"))))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "foldingRanges")) (EVar "texts")))))))
(DTypeSig false "handleWorkspaceSymbol" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "handleWorkspaceSymbol" ((PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "query") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "fieldStr") (ELit (LString "query"))) (EVar "params")))) (DoLet false false (PVar "cache") (EApp (EVar "editorCache") (EVar "docs"))) (DoLet false false (PVar "opened") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "uri") (PVar "src"))) (EApp (EApp (EApp (EApp (EVar "projectDocument") (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")))) (EApp (EVar "openDocs") (EVar "docs")))) (DoLet false false (PVar "blank") (ERecordCreate "ProjectDocument" ((fa "prStdlib" (EVar "stdlibDir")) (fa "prRoot" (ELit (LString ""))) (fa "prFile" (ELit (LString ""))) (fa "prText" (ELit (LString ""))) (fa "prBuffers" (EListLit))))) (DoLet false false (PTuple (PVar "anyDocument") (PVar "names")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "blank") (EListLit))) (EApp (EVar "head") (EVar "opened")))) (DoLet false false (PVar "folders") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "folder")) (EMatch (EApp (EVar "pathOfUri") (EVar "folder")) (arm (PCon "Some" (PVar "dir")) ((GBool (EApp (EVar "manifestThere") (EVar "dir")))) (EApp (EVar "Some") (ERecordUpdate (EVar "anyDocument") ((fa "prRoot" (EApp (EVar "canonicalOrSelf") (EVar "dir"))))))) (arm PWild () (EVar "None"))))) (EFieldAccess (EFieldAccess (EVar "cache") "ecClient") "clFolders"))) (DoLet false false (PVar "projects") (EApp (EApp (EVar "uniqueOn") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "prRoot"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "opened")) (EVar "folders")))) (DoLet false false (PVar "found") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "project")) (EApp (EApp (EApp (EVar "workspaceSymbols") (EApp (EApp (EVar "snapshotOfDocument") (EFieldAccess (EVar "cache") "ecSymbols")) (EVar "project"))) (EApp (EVar "nameOfPath") (EVar "names"))) (EVar "query")))) (EVar "projects"))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EVar "found")))))))
(DTypeSig false "pinnedFormatRefusal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pinnedFormatRefusal" ((PVar "uri")) (EMatch (EApp (EVar "pathOfUri") (EVar "uri")) (arm (PCon "Some" (PVar "path")) ((GBool (EApp (EVar "fileExists") (EVar "path")))) (EApp (EVar "pinnedRefusal") (EVar "path"))) (arm PWild () (EVar "None"))))
(DTypeSig false "handleDocumentSymbol" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))
(DFunDef false "handleDocumentSymbol" ((PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "updated")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EBlock (DoLet false false (PTuple (PVar "held") (PVar "syntax")) (EApp (EApp (EVar "docsPrepareResult") (EVar "uri")) (EVar "docs"))) (DoLet false false (PVar "symbols") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsRevision") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "revision")) (EApp (EApp (EVar "$core.andThen") (EVar "syntax")) (ELam ((PVar "prepared")) (EApp (EVar "toOption") (EApp (EApp (EVar "symbolsFromRecovered") (EVar "revision")) (EVar "prepared")))))))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "jArray")) (EVar "symbols")) (EVar "held"))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (DoExpr (EVar "updated"))))
(DTypeSig false "askedOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "Asked") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))))))
(DFunDef false "askedOf" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "params") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "requestUri") (EVar "params"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "src")) (ELet false (PTuple (PVar "document") (PVar "names")) (EApp (EApp (EApp (EApp (EVar "projectDocument") (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "askedIn") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "document")) (EVar "params")) (EVar "docs"))) (ELam ((PVar "asked")) (EApp (EVar "Some") (ETuple (EVar "asked") (EVar "names")))))))))))
(DTypeSig false "askedIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ProjectDocument") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Asked")))))))))))
(DFunDef false "askedIn" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "document") (PVar "params") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "lspCursor") (EVar "params"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "line") (PVar "col")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "askedAt") (EFieldAccess (EApp (EVar "editorCache") (EVar "docs")) "ecSymbols")) (EVar "document")) (EVar "line")) (EVar "col"))) (ELam ((PVar "asked")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "withReadType") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "docs")) (EVar "asked"))))))))))
(DTypeSig false "withReadType" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyCon "Asked") (TyEffect ("IO") None (TyCon "Asked")))))))))
(DFunDef false "withReadType" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "docs") (PVar "asked")) (EMatch (ETuple (EApp (EVar "undecidedReads") (EVar "asked")) (EApp (EApp (EVar "docsRepaired") (EVar "uri")) (EVar "docs"))) (arm (PTuple (PAs "reads" (PCons PWild PWild)) (PCon "Some" (PVar "text"))) () (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "text")) (EVar "docs")) (ELam ((PVar "held") (PVar "docs2")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "held")) (EVar "docs2"))))) (DoLet false false (PVar "scopes") (EApp (EVar "scopesOfSource") (EVar "text"))) (DoLet false true (PVar "typed") (ELam ((PTuple (PVar "loc") (PVar "value"))) (EApp (EApp (EVar "$core.andThen") (EVar "value")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EVar "env")) (ELam ((PVar "known")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "record")) (ETuple (EVar "loc") (EVar "record")))) (EApp (EApp (EApp (EVar "recordTypeOf") (EVar "scopes")) (EVar "known")) (EVar "name"))))))))) (DoLet false false (PVar "expressions") (EBinOp "|>" (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "value"))) (EApp (EVar "isNone") (EVar "value")))) (EVar "reads")) (EApp (EMethodRef "map") (EVar "fst")))) (DoLet false false (PVar "received") (EMatch (EVar "expressions") (arm (PList) () (EListLit)) (arm (PVar "places") () (EBlock (DoLet false false (PTuple (PVar "bound") (PVar "names")) (EApp (EApp (EVar "withReceivers") (EVar "text")) (EVar "places"))) (DoLet false false (PVar "records") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "boundRecords") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "docs")) (EVar "bound")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "names")))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PTuple (PVar "loc") PWild) (PTuple PWild (PVar "record")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (EVar "loc") (EVar "r")))) (EVar "record")))) (EApp (EApp (EVar "zip") (EVar "names")) (EVar "records")))))))) (DoExpr (EApp (EApp (EVar "withReads") (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (EVar "typed")) (EVar "reads")) (EVar "received"))) (EVar "asked"))))) (arm PWild () (EVar "asked"))))
(DTypeSig false "boundRecords" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "RecordType")))))))))))))
(DFunDef false "boundRecords" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "uri") (PVar "docs") (PVar "text") (PVar "names")) (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "text")) (EVar "docs")) (ELam ((PVar "held") (PVar "docs2")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "held")) (EVar "docs2"))) (DoLet false false (PVar "scopes") (EApp (EVar "scopesOfSource") (EVar "text"))) (DoLet false true (PVar "record") (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EVar "env")) (ELam ((PVar "known")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "seen")) (EApp (EApp (EVar "bindersNamed") (EVar "seen")) (EVar "name")))) (EApp (EMethodRef "toList") (EVar "scopes"))))) (ELam ((PVar "binder")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "binderScheme") (EVar "binder")) (EFieldAccess (EVar "known") "heLocals"))) (ELam ((PVar "scheme")) (EApp (EVar "recordOf") (EApp (EVar "LocalHit") (EVar "scheme"))))))))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EApp (EVar "record") (EVar "name"))))) (EVar "names")))))))
(DTypeSig false "projectDocument" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "ProjectDocument") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))))
(DFunDef false "projectDocument" () (EApp (EVar "projectDocumentOf") (EVar "docsRepaired")))
(DTypeSig false "projectDocumentOf" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "ProjectDocument") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))))
(DFunDef false "projectDocumentOf" ((PVar "textIn") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "root") (PVar "file")) (EMatch (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")) (arm (PCon "OnDisk" (PVar "path") (PVar "derived")) () (ETuple (EApp (EVar "projectDirOf") (EVar "derived")) (EApp (EVar "ledgerKey") (EVar "path")))) (arm (PCon "NoFile" PWild) () (ETuple (EVar "unplacedRoot") (EVar "unplacedFile"))))) (DoLet false false (PVar "names") (EApp (EApp (EVar "ownFirst") (EVar "uri")) (EApp (EVar "openTable") (EApp (EVar "openDocs") (EVar "docs"))))) (DoLet false false (PVar "buffers") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "key") (PVar "name"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "text")) (ETuple (EIf (EBinOp "==" (EVar "name") (EVar "uri")) (EVar "file") (EVar "key")) (EVar "text")))) (EApp (EApp (EVar "textIn") (EVar "name")) (EVar "docs"))))) (EApp (EApp (EVar "uniqueOn") (EVar "fst")) (EVar "names")))) (DoLet false false (PVar "document") (ERecordCreate "ProjectDocument" ((fa "prStdlib" (EVar "stdlibDir")) (fa "prRoot" (EVar "root")) (fa "prFile" (EVar "file")) (fa "prText" (EVar "src")) (fa "prBuffers" (EVar "buffers"))))) (DoExpr (ETuple (EVar "document") (EBinOp "::" (ETuple (EVar "file") (EVar "uri")) (EVar "names"))))))
(DTypeSig false "unplacedRoot" (TyCon "String"))
(DFunDef false "unplacedRoot" () (ELit (LString "untitled:")))
(DTypeSig false "unplacedFile" (TyCon "String"))
(DFunDef false "unplacedFile" () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "unplacedRoot"))) (ELit (LString "/buffer.mdk"))))
(DTypeSig false "lspCursor" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lspCursor" ((PVar "params")) (EBlock (DoLet false false (PVar "position") (EApp (EApp (EVar "fieldOr") (ELit (LString "position"))) (EVar "params"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EVar "position")))) (ELam ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EVar "position")))) (ELam ((PVar "col")) (EApp (EVar "Some") (ETuple (EVar "line") (EVar "col"))))))))))
(DTypeSig false "docsRepaired" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "docsRepaired" ((PVar "uri") (PVar "docs")) (EBlock (DoLet false false (PVar "cache") (EApp (EVar "editorCache") (EVar "docs"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "uri")) (EUnOp "!" (EFieldAccess (EVar "cache") "ecRepaired"))) (arm (PCon "Some" (PTuple (PVar "held") (PVar "repaired"))) ((GBool (EBinOp "==" (EVar "held") (EVar "src")))) (EVar "repaired")) (arm PWild () (EBlock (DoLet false false (PVar "repaired") (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Ok" PWild) () (EVar "src")) (arm (PCon "Err" PWild) () (EApp (EVar "namesText") (EVar "src"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cache") "ecRepaired")) (EApp (EApp (EApp (EVar "omInsert") (EVar "uri")) (ETuple (EVar "src") (EVar "repaired"))) (EUnOp "!" (EFieldAccess (EVar "cache") "ecRepaired"))))) (DoExpr (EVar "repaired"))))))) (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))))))
(DTypeSig false "repairedSource" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "repairedSource" ((PVar "src")) (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Ok" PWild) () (EVar "src")) (arm (PCon "Err" PWild) () (EApp (EVar "repairedText") (EVar "src")))))
(DTypeSig false "openDocs" (TyFun (TyCon "Docs") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "openDocs" ((PCon "Docs" (PVar "xs") PWild PWild PWild PWild PWild PWild)) (EVar "xs"))
(DTypeSig false "editorCache" (TyFun (TyCon "Docs") (TyCon "EditorCache")))
(DFunDef false "editorCache" ((PCon "Docs" PWild PWild PWild PWild PWild PWild (PVar "cache"))) (EVar "cache"))
(DTypeSig false "sitesJson" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Asked") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "sitesJson" ((PVar "names") (PVar "asked") (PVar "sites")) (EBlock (DoLet false false (PVar "texts") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false true (PVar "fileOf") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EUnOp "!" (EVar "texts"))) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "made") (ETuple (EApp (EApp (EVar "nameOfPath") (EVar "names")) (EVar "path")) (EApp (EApp (EMethodRef "map") (EVar "indexSource")) (EApp (EApp (EVar "askedText") (EVar "asked")) (EVar "path"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "texts")) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (EVar "made")) (EUnOp "!" (EVar "texts"))))) (DoExpr (EVar "made"))))))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PCon "Site" (PVar "path") (PVar "loc"))) (EBlock (DoLet false false (PTuple (PVar "uri") (PVar "index")) (EApp (EVar "fileOf") (EVar "path"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "range")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "range")) (EVar "range")))))) (EApp (EApp (EMethodRef "andThen") (EMethodRef "index")) (ELam ((PVar "i")) (EApp (EApp (EVar "locToLspRange") (EVar "i")) (EVar "loc"))))))))) (EVar "sites")))))
(DTypeSig false "handleDefinition" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "handleDefinition" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "askedOf") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PTuple (PVar "asked") (PVar "names"))) () (EMatch (EApp (EApp (EApp (EVar "sitesJson") (EVar "names")) (EVar "asked")) (EApp (EVar "definitionSites") (EVar "asked"))) (arm (PList) () (EVar "JNull")) (arm (PVar "rows") () (EApp (EVar "jArray") (EVar "rows"))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
(DTypeSig false "handleReferences" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "handleReferences" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "askedOf") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "asked") (PVar "names"))) () (EApp (EApp (EApp (EVar "sitesJson") (EVar "names")) (EVar "asked")) (EApp (EApp (EVar "referenceSites") (EApp (EVar "includeDeclarationOf") (EVar "params"))) (EVar "asked")))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EVar "result")))))))
(DTypeSig false "handleHighlight" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "handleHighlight" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "askedOf") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PTuple (PVar "asked") PWild)) () (EBlock (DoLet false false (PVar "index") (EApp (EApp (EMethodRef "map") (EVar "indexSource")) (EApp (EApp (EVar "askedText") (EVar "asked")) (EApp (EVar "askedPath") (EVar "asked"))))) (DoLet false false (PVar "ranges") (EApp (EApp (EMethodRef "filterMap") (ELam ((PCon "Site" PWild (PVar "loc"))) (EApp (EApp (EMethodRef "andThen") (EMethodRef "index")) (ELam ((PVar "i")) (EApp (EApp (EVar "locToLspRange") (EVar "i")) (EVar "loc")))))) (EApp (EVar "highlightSites") (EVar "asked")))) (DoExpr (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PVar "range")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EVar "range")))))) (EVar "ranges")))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
(DTypeSig false "handlePrepareRename" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "handlePrepareRename" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "answer") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "renameAsked") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "asked") PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "renamable") (EVar "asked"))) (ELam ((PVar "name")) (ELet false (PVar "text") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "askedText") (EVar "asked")) (EApp (EVar "askedPath") (EVar "asked")))) (EApp (EVar "Ok") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EApp (EVar "jRangeOfLoc") (EApp (EVar "indexSource") (EVar "text"))) (EApp (EVar "askedLoc") (EVar "asked")))) (ETuple (ELit (LString "placeholder")) (EApp (EVar "JString") (EVar "name")))))))))))))) (DoExpr (EMatch (EVar "answer") (arm (PCon "Ok" (PVar "result")) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (arm (PCon "Err" (PCon "None")) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (arm (PCon "Err" (PCon "Some" (PVar "why"))) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "renameRefusal") (EVar "idJson")) (EVar "why"))))))))
(DTypeSig false "handleRename" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "handleRename" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "profile") (EUnOp "!" (EVar "selectedProfile"))) (DoLet false false (PVar "toolchain") (ERecordCreate "Toolchain" ((fa "tcStdlibDir" (EVar "stdlibDir")) (fa "tcRuntimeSrc" (EVar "runtimeSrc")) (fa "tcCoreSrc" (EVar "coreSrc"))))) (DoLet false false (PVar "answer") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "optionOr") (ELit (LString "no name of the program is there")))) (EApp (EApp (EApp (EApp (EApp (EVar "renameAsked") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "document") (PVar "asked") (PVar "names")) () (ELet false (PVar "new") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "fieldStr") (ELit (LString "newName"))) (EVar "params"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "renameEdits") (EVar "toolchain")) (EFieldAccess (EApp (EVar "editorCache") (EVar "docs")) "ecSymbols")) (EVar "document")) (EVar "asked")) (EVar "new"))) (ELam ((PVar "edits")) (ELet false (PVar "ofFile") (ELam ((PVar "edit")) (EBlock (DoLet false false (PVar "uri") (EApp (EApp (EVar "nameOfPath") (EVar "names")) (EFieldAccess (EVar "edit") "fePath"))) (DoExpr (EApp (EApp (EApp (EVar "documentEdit") (EVar "uri")) (EApp (EApp (EVar "docsVersion") (EVar "uri")) (EVar "docs"))) (EVar "edit"))))) (EApp (EVar "Ok") (EApp (EApp (EVar "workspaceEdit") (EFieldAccess (EApp (EVar "editorCache") (EVar "docs")) "ecClient")) (EApp (EApp (EMethodRef "map") (EVar "ofFile")) (EVar "edits"))))))))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "profile"))) (DoExpr (EMatch (EVar "answer") (arm (PCon "Ok" (PVar "result")) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "renameRefusal") (EVar "idJson")) (EVar "why"))))))))
(DTypeSig false "renameRefusal" (TyFun (TyCon "Json") (TyFun (TyCon "String") (TyCon "Json"))))
(DFunDef false "renameRefusal" ((PVar "idJson") (PVar "why")) (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32803)))) (EBinOp "++" (EBinOp "++" (ELit (LString "Cannot rename: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ".")))))
(DTypeSig false "renameAsked" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyTuple (TyCon "ProjectDocument") (TyCon "Asked") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))))))
(DFunDef false "renameAsked" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "params") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "okOr") (EVar "None")) (EApp (EVar "requestUri") (EVar "params")))) (ELam ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "okOr") (EVar "None")) (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")))) (ELam ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam (PWild) (EApp (EVar "Some") (ELit (LString "the file does not parse as it is, so not every use of the name can be found: correct it first"))))) (EApp (EVar "bufferDecls") (EVar "src")))) (ELam (PWild) (ELet false (PTuple (PVar "document") (PVar "names")) (EApp (EApp (EApp (EApp (EApp (EVar "projectDocumentOf") (EVar "docsGet")) (EVar "stdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "okOr") (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "askedIn") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "document")) (EVar "params")) (EVar "docs")))) (ELam ((PVar "asked")) (EApp (EVar "Ok") (ETuple (EVar "document") (EVar "asked") (EVar "names")))))))))))))
(DTypeSig false "includeDeclarationOf" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "includeDeclarationOf" ((PVar "params")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "context"))) (EVar "params")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "ctx")) () (EMatch (EApp (EApp (EVar "get") (ELit (LString "includeDeclaration"))) (EVar "ctx")) (arm (PCon "Some" (PCon "JBool" (PVar "b"))) () (EVar "b")) (arm PWild () (EVar "True"))))))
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
(DFunDef false "dispatch" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion") (PVar "msg") (PVar "docs")) (EMatch (ETuple (EApp (EApp (EVar "get") (ELit (LString "id"))) (EVar "msg")) (EApp (EVar "methodOf") (EVar "msg"))) (arm (PTuple (PCon "Some" (PVar "id")) PWild) () (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleRequest") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "serverVersion")) (EVar "id")) (EVar "msg")) (EVar "docs"))) (DoExpr (EApp (EVar "flushStores") (EFieldAccess (EApp (EVar "editorCache") (EVar "next")) "ecSymbols"))) (DoExpr (EApp (EApp (EVar "Step") (EVar "next")) (EVar "True"))))) (arm (PTuple (PCon "None") (PCon "Some" (PLit (LString "exit")))) () (EBlock (DoExpr (EApp (EVar "logLine") (ELit (LString "exit (clean shutdown)")))) (DoExpr (EApp (EApp (EVar "Step") (EVar "docs")) (EVar "False"))))) (arm (PTuple (PCon "None") PWild) () (EApp (EApp (EVar "Step") (EApp (EApp (EApp (EApp (EApp (EVar "handleNotification") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "msg")) (EVar "docs"))) (EVar "True")))))
(DTypeSig false "handleNotification" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "handleNotification" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "msg") (PVar "docs")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (DoExpr (EMatch (EApp (EVar "methodOf") (EVar "msg")) (arm (PCon "Some" (PLit (LString "initialized"))) () (EBlock (DoExpr (EIf (EFieldAccess (EFieldAccess (EApp (EVar "editorCache") (EVar "docs")) "ecClient") "clWatches") (EApp (EVar "writeMessage") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jsonrpc")) (EApp (EVar "JString") (ELit (LString "2.0")))) (ETuple (ELit (LString "id")) (EApp (EVar "JString") (ELit (LString "medaka-watched-files")))) (ETuple (ELit (LString "method")) (EApp (EVar "JString") (ELit (LString "client/registerCapability")))) (ETuple (ELit (LString "params")) (EVar "watchRegistration"))))) (ELit LUnit))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "workspace/didChangeWatchedFiles"))) () (EApp (EApp (EApp (EApp (EApp (EVar "handleWatchedFiles") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/didOpen"))) () (EApp (EApp (EApp (EApp (EApp (EVar "handleDidOpen") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/didChange"))) () (EApp (EApp (EApp (EApp (EApp (EVar "handleDidChange") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/didClose"))) () (EBlock (DoLet false false (PVar "updated") (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))) (arm (PCon "Some" (PVar "uri")) () (EApp (EApp (EApp (EApp (EApp (EVar "handleDidClose") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "uri")) (EVar "docs"))) (arm (PCon "None") () (EVar "docs")))) (DoLet false false (PCon "Docs" (PVar "open") PWild PWild PWild PWild PWild (PVar "cache")) (EVar "updated")) (DoExpr (EApp (EApp (EVar "retainParsed") (EVar "projectParseCache")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "open")))) (DoExpr (EApp (EVar "retainOpenProjectSources") (EVar "updated"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "open")) (EBlock (DoExpr (EApp (EVar "clearSessionSourceOwners") (ELit LUnit))) (DoExpr (EMatch (EFieldAccess (EVar "cache") "ecFiles") (arm (PCon "Some" (PVar "receipts")) () (EApp (EApp (EVar "$setRef") (EVar "receipts")) (EVar "omEmpty"))) (arm (PCon "None") () (ELit LUnit))))) (ELit LUnit))) (DoExpr (EVar "updated")))) (arm PWild () (EVar "docs"))))))
(DTypeSig false "handleRequest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))))
(DFunDef false "handleRequest" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion") (PVar "idJson") (PVar "msg") (PVar "docs")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (DoExpr (EMatch (EApp (EVar "methodOf") (EVar "msg")) (arm (PCon "Some" (PLit (LString "initialize"))) () (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "initializeResultFor") (EVar "serverVersion"))))) (DoLet false false (PCon "Docs" (PVar "xs") (PVar "ledger") (PVar "kept") (PVar "versions") (PVar "generations") (PVar "next") (PVar "cache")) (EVar "docs")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Docs") (EVar "xs")) (EVar "ledger")) (EVar "kept")) (EVar "versions")) (EVar "generations")) (EVar "next")) (ERecordUpdate (EVar "cache") ((fa "ecClient" (EApp (EVar "clientOf") (EVar "params"))))))))) (arm (PCon "Some" (PLit (LString "textDocument/codeAction"))) () (EApp (EApp (EApp (EApp (EVar "handleCodeAction") (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/formatting"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "handleFormatting") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/rangeFormatting"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "handleRangeFormatting") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/foldingRange"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "handleFoldingRange") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "workspace/symbol"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handleWorkspaceSymbol") (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/signatureHelp"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleSignatureHelp") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/documentSymbol"))) () (EApp (EApp (EApp (EVar "handleDocumentSymbol") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/definition"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleDefinition") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/documentHighlight"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleHighlight") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/references"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleReferences") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/prepareRename"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handlePrepareRename") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/rename"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleRename") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/hover"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleHover") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/completion"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleCompletion") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/inlayHint"))) () (EBlock (DoLet false false (PVar "prepared") (EApp (EApp (EVar "preparedFor") (EVar "params")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleInlayHint") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "prepared"))) (DoExpr (EVar "prepared")))) (arm (PCon "Some" (PLit (LString "textDocument/semanticTokens/full"))) () (EBlock (DoLet false false (PVar "prepared") (EApp (EApp (EVar "preparedFor") (EVar "params")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EVar "handleSemanticTokens") (EVar "idJson")) (EVar "params")) (EVar "prepared"))) (DoExpr (EVar "prepared")))) (arm (PCon "Some" (PLit (LString "shutdown"))) () (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PVar "meth")) () (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32601)))) (EBinOp "++" (EBinOp "++" (ELit (LString "method not found: ")) (EApp (EVar "$core.display") (EVar "meth"))) (ELit (LString "")))))) (DoExpr (EVar "docs")))) (arm (PCon "None") ((GBool (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "msg"))) (EApp (EVar "isNone") (EApp (EApp (EVar "get") (ELit (LString "error"))) (EVar "msg")))))) (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32600)))) (ELit (LString "invalid request: `method` must be a string"))))) (DoExpr (EVar "docs")))) (arm (PCon "None") () (EVar "docs"))))))
(DTypeSig false "preparedFor" (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyCon "Docs"))))
(DFunDef false "preparedFor" ((PVar "params") (PVar "docs")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "Some" (PVar "uri")) () (EApp (EApp (EVar "docsPrepare") (EVar "uri")) (EVar "docs"))) (arm (PCon "None") () (EVar "docs"))))
(DTypeSig false "readMessage" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))
(DFunDef false "readMessage" (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readHeaders") (ELit (LInt 0)))) (ELam ((PVar "length")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readExactly") (EMethodRef "length"))) (ELam ((PVar "body")) (ELet false PWild (EApp (EVar "logLine") (EApp (EVar "stringConcat") (EListLit (ELit (LString "recv ")) (EVar "body")))) (EApp (EVar "Some") (ETuple (EVar "body") (EApp (EVar "parse") (EVar "body"))))))))))
(DTypeSig false "inputWaiting" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "inputWaiting" (PWild) (EMatch (EApp (EApp (EApp (EVar "ioPoll") (EArrayLit (ELit (LInt 0)))) (EArrayLit (ELit (LInt 1)))) (ELit (LInt 0))) (arm (PCon "Ok" (PVar "ready")) () (EBinOp "/=" (EApp (EApp (EVar "arrayAt") (ELit (LInt 0))) (EVar "ready")) (EApp (EVar "Some") (ELit (LInt 0))))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "changedDocument" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "changedDocument" ((PCon "Err" PWild)) (EVar "None"))
(DFunDef false "changedDocument" ((PCon "Ok" (PVar "msg"))) (EIf (EBinOp "/=" (EApp (EVar "methodOf") (EVar "msg")) (EApp (EVar "Some") (ELit (LString "textDocument/didChange")))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "params"))) (EVar "msg"))) (ELam ((PVar "params")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "lastChangeText") (EApp (EApp (EVar "fieldOr") (ELit (LString "contentChanges"))) (EVar "params")))) (ELam (PWild) (EApp (EVar "requestUri") (EVar "params"))))))))
(DTypeSig false "handled" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))) (TyEffect ("IO") None (TyCon "Step")))))))))
(DFunDef false "handled" (PWild PWild PWild PWild (PVar "docs") (PTuple (PVar "body") (PCon "Err" (PVar "why")))) (EBlock (DoExpr (EApp (EVar "logLine") (EBinOp "++" (EBinOp "++" (ELit (LString "  parse-error: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EApp (EVar "requestIdIn") (EVar "body"))) (EUnOp "-" (ELit (LInt 32700)))) (EVar "why")))) (DoExpr (EApp (EApp (EVar "Step") (EVar "docs")) (EVar "True")))))
(DFunDef false "handled" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion") (PVar "docs") (PTuple PWild (PCon "Ok" (PVar "msg")))) (EBlock (DoLet false false (PVar "step") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispatch") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "serverVersion")) (EVar "msg")) (EVar "docs"))) (DoExpr (EApp (EVar "logLine") (ELit (LString "  handled")))) (DoExpr (EVar "step"))))
(DTypeSig false "serve" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "serve" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion") (PVar "docs0")) (ELetGroup ((lgb "go" (clause ((PVar "docs") (PVar "queued")) (EMatch (EBinOp "++" (EVar "queued") (EApp (EVar "waitingMessages") (EApp (EMethodRef "isEmpty") (EVar "queued")))) (arm (PList) () (ELit LUnit)) (arm (PCons (PVar "message") (PVar "rest")) () (EApp (EApp (EApp (EVar "serveOne") (EVar "docs")) (EVar "message")) (EVar "rest")))))) (lgb "serveOne" (clause ((PVar "docs") (PVar "message") (PVar "rest")) (EBlock (DoLet false false (PVar "isTakenBack") (EApp (EVar "takenBack") (EVar "rest"))) (DoLet false false (PVar "nextChange") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "dropWhile") (EBinOp "<<" (EVar "isTakenBack") (EVar "snd"))) (EVar "rest")) (EVar "head")) (EApp (EMethodRef "map") (EVar "snd")))) (DoLet false false (PVar "changed") (EApp (EVar "changedDocument") (EApp (EVar "snd") (EVar "message")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "changed")) (EBinOp "==" (EApp (EApp (EMethodRef "andThen") (EVar "nextChange")) (EVar "changedDocument")) (EVar "changed"))) (EBlock (DoExpr (EApp (EVar "logLine") (ELit (LString "  superseded")))) (DoExpr (EApp (EApp (EVar "go") (EVar "docs")) (EVar "rest")))) (EIf (EApp (EVar "isTakenBack") (EApp (EVar "snd") (EVar "message"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "id")) (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "id")) (EUnOp "-" (ELit (LInt 32800)))) (ELit (LString "the request was cancelled")))))) (EApp (EMethodRef "toList") (EApp (EVar "requestIdOf") (EApp (EVar "snd") (EVar "message")))))) (DoExpr (EApp (EApp (EVar "go") (EVar "docs")) (EVar "rest")))) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handled") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "serverVersion")) (EVar "docs")) (EVar "message")) (arm (PCon "Step" PWild (PCon "False")) () (ELit LUnit)) (arm (PCon "Step" (PVar "after") (PCon "True")) () (EApp (EApp (EVar "go") (EVar "after")) (EVar "rest"))))))))))) (EApp (EApp (EVar "go") (EVar "docs0")) (EListLit))))
(DTypeSig false "waitingMessages" (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))
(DFunDef false "waitingMessages" ((PVar "wait")) (EIf (EBinOp "||" (EVar "wait") (EApp (EVar "inputWaiting") (ELit LUnit))) (EMatch (EApp (EVar "readMessage") (ELit LUnit)) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "message")) () (EBinOp "::" (EVar "message") (EApp (EVar "waitingMessages") (EVar "False"))))) (EListLit)))
(DTypeSig false "takenBack" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyCon "Bool"))))
(DFunDef false "takenBack" ((PVar "later")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EMethodRef "filterMap") (EBinOp "<<" (EVar "cancelledId") (EVar "snd"))) (EVar "later"))) (DoExpr (ELam ((PVar "message")) (EMatch (EApp (EVar "requestIdOf") (EVar "message")) (arm (PCon "Some" (PVar "id")) () (EApp (EApp (EDictApp "elem") (EVar "id")) (EVar "ids"))) (arm (PCon "None") () (EApp (EVar "isSome") (EApp (EVar "cancelledId") (EVar "message")))))))))
(DTypeSig false "requestIdOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyApp (TyCon "Option") (TyCon "Json"))))
(DFunDef false "requestIdOf" ((PVar "message")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EVar "message"))) (ELam ((PVar "request")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "methodOf") (EVar "request"))) (ELam (PWild) (EApp (EApp (EVar "get") (ELit (LString "id"))) (EVar "request")))))))
(DTypeSig false "cancelledId" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyApp (TyCon "Option") (TyCon "Json"))))
(DFunDef false "cancelledId" ((PVar "message")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EVar "message"))) (ELam ((PVar "notice")) (EIf (EBinOp "==" (EApp (EVar "methodOf") (EVar "notice")) (EApp (EVar "Some") (ELit (LString "$/cancelRequest")))) (EApp (EApp (EVar "get") (ELit (LString "id"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "notice"))) (EVar "None")))))
(DTypeSig true "runServer" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runServer" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "serverVersion")) (EBlock (DoExpr (EApp (EVar "logLine") (ELit (LString "=== medaka-lsp session start ===")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectParseCache")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "serve") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "serverVersion")) (EApp (EVar "docsWithFiles") (EApp (EVar "Some") (EApp (EVar "Ref") (EVar "omEmpty")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectParseCache")) (EVar "omEmpty"))) (DoExpr (EApp (EVar "clearSessionSourceOwners") (ELit LUnit)))))
(DTypeSig true "unit" (TyCon "Unit"))
(DFunDef false "unit" () (ELit LUnit))
