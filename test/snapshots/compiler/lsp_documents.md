# META
source_lines=325
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_documents.mdk — what the language server holds between messages: the
-- text of each open document (`Docs`), what its last publish kept, the syntax and the
-- repaired text made from it, and the source and parse caches a project load reads.

import driver.diagnostics.{GraphId}
import driver.interface_files.{FactReceipt}
import driver.load_records.{clearLoadedSourceRecords}
import driver.import_edges.{namesPrelude}
import driver.pass_cache.{clearProjectPassEntries}
import frontend.ast.{Decl(..)}
import frontend.parse_result.{parsedDecls, parsedPositions}
import frontend.parser.{
  ParseError, parseLocatedResult, parseWithPositionsOpt, Positions
}
import frontend.syntax_source.{syntaxStructural}
import json.{Json}
import list.{lookup}
import support.ordmap.{
  OrdMap, omEmpty, omLookup, omFromNames, omHasKey, omInsert
}
import support.path.{canonicalOrSelf}
import support.util.{startsWith}
import tools.agent_symbols.{Session, newSession}
import tools.lsp_actions.{KeptLint}
import tools.lsp_client.{Client, plainClient}
import tools.lsp_env.{HoverEnv}
import tools.lsp_message.{requestUri}
import tools.lsp_placement.{ledgerKey, documentKey, openNames, openDocumentAt}
import tools.lsp_publish.{notUnder, Ledger, emptyLedger}
import tools.snapshot_syntax.{
  PreparedSyntax, parseSnapshotSyntax, prepareSnapshotSyntaxWithCheckedDecls,
  defaultParseOptions, snapshotSyntaxSource
}
import tools.source_repair.{namesText, repairedText}
import tools.source_snapshot.{
  SourceSnapshot, SourceRevision(..), SnapshotId(..), makeSnapshot
}
import tools.syntax_cache.{
  SyntaxCache, emptySyntaxCache, defaultSyntaxCacheLimits, lookupSyntax,
  insertSyntax, invalidateSyntax
}
import types.publish.{PartialAnalysis}

-- The session's state.  A session has a handful of documents open, so what is kept by URI
-- is an association list, the most recently edited document first.
public export data Docs = Docs {
  dcTexts : List (String, String),
  -- what every owner last published, so that a diagnostic that has gone is cleared
  dcLedger : Ledger,
  -- what each document's last publish kept for requests to answer from
  dcKept : List (String, Kept),
  -- the version its client gave each text
  dcVersions : List (String, Option Int),
  -- the server's own number of each text, and the next one: no two texts share one
  dcGenerations : List (String, Int),
  dcNextGeneration : Int,
  dcSyntax : SyntaxCache,
  -- the interface files the session's drives read; `None` keeps none
  dcFiles : Option (Ref (OrdMap FactReceipt)),
  dcLint : Option KeptLint,
  dcSymbols : Session,
  -- each document's text with what does not parse left out, beside the text it was made of
  dcRepaired : Ref (OrdMap (String, String)),
  dcClient : Client,
}

-- What the last publish of a buffer kept, with the buffer source it analyzed.
-- A single-document publish keeps the env its drive gave.  A project publish
-- keeps the entry's analysis and the identity of the graph its load read; a
-- request answers from it only while a fresh load reads the same graph, so a
-- sibling edited in another buffer or on disk makes it a miss.
public export data Kept =
  | KeptOne String HoverEnv
  | KeptGraph String GraphId PartialAnalysis

export
emptyDocs : Docs
emptyDocs = docsWithFiles None

export
docsWithFiles : Option (Ref (OrdMap FactReceipt)) -> Docs
docsWithFiles files = Docs {
  dcTexts = [],
  dcLedger = emptyLedger,
  dcKept = [],
  dcVersions = [],
  dcGenerations = [],
  dcNextGeneration = 0,
  dcSyntax = emptySyntaxCache defaultSyntaxCacheLimits,
  dcFiles = files,
  dcLint = None,
  dcSymbols = newSession (),
  dcRepaired = Ref omEmpty,
  dcClient = plainClient,
}

-- The text of the document open under [uri], as its client last sent it.
export
docsGet : String -> Docs -> Option String
docsGet uri docs = lookup uri docs.dcTexts

export
docsPut : String -> String -> Docs -> Docs
docsPut uri src docs = { docs |
  dcTexts = (uri, src) :: notUnder uri docs.dcTexts,
  dcGenerations =
    (uri, docs.dcNextGeneration) :: notUnder uri docs.dcGenerations,
  dcNextGeneration = docs.dcNextGeneration + 1,
  dcSyntax = invalidateSyntax uri docs.dcSyntax,
}

-- [docs] with nothing held for the document [uri].  The ledger is not the document's
-- alone, and stays.
export
docsRemove : String -> Docs -> Docs
docsRemove uri docs = { docs |
  dcTexts = notUnder uri docs.dcTexts,
  dcKept = notUnder uri docs.dcKept,
  dcVersions = notUnder uri docs.dcVersions,
  dcGenerations = notUnder uri docs.dcGenerations,
  dcSyntax = invalidateSyntax uri docs.dcSyntax,
}

-- Replace what `uri`'s publish kept; `None` drops the previous entry.
export
docsKeep : String -> Option Kept -> Docs -> Docs
docsKeep uri kept docs =
  let rest = notUnder uri docs.dcKept
  { docs | dcKept = option rest (k => (uri, k) :: rest) kept }

export
docsKept : String -> Docs -> Option Kept
docsKept uri docs = lookup uri docs.dcKept

export
docsVersion : String -> Docs -> Option Int
docsVersion uri docs = optionOr None (lookup uri docs.dcVersions)

export
docsSetVersion : String -> Option Int -> Docs -> Docs
docsSetVersion uri version docs =
  { docs | dcVersions = (uri, version) :: notUnder uri docs.dcVersions }

export
docsSnapshot : String -> Docs -> Option SourceSnapshot
docsSnapshot uri docs = do
  generation <- lookup uri docs.dcGenerations
  map (makeSnapshot uri (docsVersion uri docs) generation) (docsGet uri docs)

export
docsRevision : String -> Docs -> Option SourceRevision
docsRevision uri docs = do
  generation <- lookup uri docs.dcGenerations
  text <- docsGet uri docs
  Some (SourceRevision uri (docsVersion uri docs) generation text)

-- The syntax held of the document's present text, if it is.
export
docsPrepared : String -> Docs -> Option PreparedSyntax
docsPrepared uri docs = do
  (SourceRevision _ version generation _) <- docsRevision uri docs
  lookupSyntax
    (SnapshotId uri generation)
    version
    defaultParseOptions
    docs.dcSyntax

-- [docs] holding the syntax of the document [uri], and that syntax.
export
docsPrepareResult : String -> Docs -> (Docs, Option PreparedSyntax)
docsPrepareResult uri docs = match (
  docsPrepared uri docs,
  docsRevision uri docs,
)
  (Some prepared, _) => (docs, Some prepared)
  (_, None) => (docs, None)
  (None, Some (revision@(SourceRevision _ _ _ text))) =>
    let prepared = match omLookup text !projectParseCache
      Some decls =>
        prepareSnapshotSyntaxWithCheckedDecls defaultParseOptions revision decls
      None => parseSnapshotSyntax revision
    (
      { docs |
        dcSyntax = insertSyntax defaultParseOptions prepared docs.dcSyntax,
      },
      Some prepared,
    )

structuralParsed : PreparedSyntax -> Option (List Decl, Positions)
structuralParsed prepared = do
  syntax <- snapshotSyntaxSource prepared
  parsed <- syntaxStructural syntax
  Some (parsedDecls parsed, parsedPositions parsed)

-- The parse of [src], the text of the document open under [uri]: the prepared one
-- when it is held.
export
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

-- [ask] of the text [text] for the document [uri], which holds another when the text
-- was made for the question.  Such a text is no source to fall back on later.
export
readAs : String -> String -> Docs -> (String -> Docs -> <IO> a) -> <IO> a
readAs uri text docs ask =
  if docsGet uri docs == Some text then
    ask text docs
  else
    let held = !projectCache
    let answer = ask text (docsPut uri text docs)
    projectCache := held
    answer

-- The last text of each file that parsed, by path: a load reads it for a file that does
-- not parse now.
export
projectCache : Ref (List (String, String))
projectCache = Ref []

-- The located declarations of a source, by the source.  Every load of the session reads
-- it, for diagnostics and for requests alike, so a keystroke parses the edited document
-- and not the modules it imports.  A load leaves in it only what it read.
export
projectParseCache : Ref (OrdMap (List Decl))
projectParseCache = Ref omEmpty

-- Keep the last-good source of each file a document is open for.  The load
-- names a file by its own path, which may spell it other than the URI does,
-- so both sides are compared by ledger key.
export
retainOpenProjectSources : Docs -> <FileRead> Unit
retainOpenProjectSources docs =
  let openKeys =
    omFromNames (map ((uri, _) => documentKey uri) docs.dcTexts) omEmpty
  projectCache :=
    filter ((path, _) => omHasKey (ledgerKey path) openKeys) !projectCache

export
clearSessionSourceOwners : Unit -> Unit
clearSessionSourceOwners () =
  clearLoadedSourceRecords ()
  clearProjectPassEntries ()

-- The declarations of a buffer, from the parse memo when it has them.  A buffer with
-- imports is put in the memo for the load that comes next, which narrows it to the
-- graph; one without is not, since no load would take it out.
export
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

-- Whether a buffer imports a module other than `core`, and so is checked with its project.
export
anyImport : List Decl -> Bool
anyImport [] = False
anyImport ((DUse _ path _) :: rest) = not (namesPrelude path) || anyImport rest
anyImport ((DAttrib _ d) :: rest) = anyImport (d :: rest)
anyImport (_ :: rest) = anyImport rest

export
openNamesOf : String -> Docs -> <FileRead> List (String, String)
openNamesOf own docs = openNames own docs.dcTexts

-- The open buffer of the file at [path], by the open document [opens] names it
-- by.  A path under [stdlibDir] is read from disk without a lookup when no
-- open document's file is under it.
export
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

-- The text of the document open under [uri] to look names up in, without what does not
-- parse of it.
export
docsRepaired : String -> Docs -> Option String
docsRepaired uri docs =
  map
    (src => match omLookup uri !docs.dcRepaired
      Some (held, repaired) if held == src => repaired
      _ =>
        let repaired = match bufferDecls src
          Ok _ => src
          Err _ => namesText src
        docs.dcRepaired := omInsert uri (src, repaired) !docs.dcRepaired
        repaired)
    (docsGet uri docs)

export
repairedSource : String -> String
repairedSource src = match bufferDecls src
  Ok _ => src
  Err _ => repairedText src

-- [docs] with the syntax of the document [params] names prepared.
export
preparedFor : Json -> Docs -> Docs
preparedFor params docs = match requestUri params
  Some uri => fst (docsPrepareResult uri docs)
  None => docs
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "GraphId" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "FactReceipt" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "clearLoadedSourceRecords" false))))
(DUse false (UseGroup ("driver" "import_edges") ((mem "namesPrelude" false))))
(DUse false (UseGroup ("driver" "pass_cache") ((mem "clearProjectPassEntries" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "parsedDecls" false) (mem "parsedPositions" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseLocatedResult" false) (mem "parseWithPositionsOpt" false) (mem "Positions" false))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "syntaxStructural" false))))
(DUse false (UseGroup ("json") ((mem "Json" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Session" false) (mem "newSession" false))))
(DUse false (UseGroup ("tools" "lsp_actions") ((mem "KeptLint" false))))
(DUse false (UseGroup ("tools" "lsp_client") ((mem "Client" false) (mem "plainClient" false))))
(DUse false (UseGroup ("tools" "lsp_env") ((mem "HoverEnv" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "requestUri" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "ledgerKey" false) (mem "documentKey" false) (mem "openNames" false) (mem "openDocumentAt" false))))
(DUse false (UseGroup ("tools" "lsp_publish") ((mem "notUnder" false) (mem "Ledger" false) (mem "emptyLedger" false))))
(DUse false (UseGroup ("tools" "snapshot_syntax") ((mem "PreparedSyntax" false) (mem "parseSnapshotSyntax" false) (mem "prepareSnapshotSyntaxWithCheckedDecls" false) (mem "defaultParseOptions" false) (mem "snapshotSyntaxSource" false))))
(DUse false (UseGroup ("tools" "source_repair") ((mem "namesText" false) (mem "repairedText" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SourceSnapshot" false) (mem "SourceRevision" true) (mem "SnapshotId" true) (mem "makeSnapshot" false))))
(DUse false (UseGroup ("tools" "syntax_cache") ((mem "SyntaxCache" false) (mem "emptySyntaxCache" false) (mem "defaultSyntaxCacheLimits" false) (mem "lookupSyntax" false) (mem "insertSyntax" false) (mem "invalidateSyntax" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PartialAnalysis" false))))
(DData Public "Docs" () ((variant "Docs" (ConNamed (field "dcTexts" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "dcLedger" (TyCon "Ledger")) (field "dcKept" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kept")))) (field "dcVersions" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))) (field "dcGenerations" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "dcNextGeneration" (TyCon "Int")) (field "dcSyntax" (TyCon "SyntaxCache")) (field "dcFiles" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "FactReceipt"))))) (field "dcLint" (TyApp (TyCon "Option") (TyCon "KeptLint"))) (field "dcSymbols" (TyCon "Session")) (field "dcRepaired" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "String"))))) (field "dcClient" (TyCon "Client"))))) ())
(DData Public "Kept" () ((variant "KeptOne" (ConPos (TyCon "String") (TyCon "HoverEnv"))) (variant "KeptGraph" (ConPos (TyCon "String") (TyCon "GraphId") (TyCon "PartialAnalysis")))) ())
(DTypeSig true "emptyDocs" (TyCon "Docs"))
(DFunDef false "emptyDocs" () (EApp (EVar "docsWithFiles") (EVar "None")))
(DTypeSig true "docsWithFiles" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "FactReceipt")))) (TyCon "Docs")))
(DFunDef false "docsWithFiles" ((PVar "files")) (ERecordCreate "Docs" ((fa "dcTexts" (EListLit)) (fa "dcLedger" (EVar "emptyLedger")) (fa "dcKept" (EListLit)) (fa "dcVersions" (EListLit)) (fa "dcGenerations" (EListLit)) (fa "dcNextGeneration" (ELit (LInt 0))) (fa "dcSyntax" (EApp (EVar "emptySyntaxCache") (EVar "defaultSyntaxCacheLimits"))) (fa "dcFiles" (EVar "files")) (fa "dcLint" (EVar "None")) (fa "dcSymbols" (EApp (EVar "newSession") (ELit LUnit))) (fa "dcRepaired" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "dcClient" (EVar "plainClient")))))
(DTypeSig true "docsGet" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "docsGet" ((PVar "uri") (PVar "docs")) (EApp (EApp (EVar "lookup") (EVar "uri")) (EFieldAccess (EVar "docs") "dcTexts")))
(DTypeSig true "docsPut" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyCon "Docs")))))
(DFunDef false "docsPut" ((PVar "uri") (PVar "src") (PVar "docs")) (ERecordUpdate (EVar "docs") ((fa "dcTexts" (EBinOp "::" (ETuple (EVar "uri") (EVar "src")) (EApp (EApp (EVar "notUnder") (EVar "uri")) (EFieldAccess (EVar "docs") "dcTexts")))) (fa "dcGenerations" (EBinOp "::" (ETuple (EVar "uri") (EFieldAccess (EVar "docs") "dcNextGeneration")) (EApp (EApp (EVar "notUnder") (EVar "uri")) (EFieldAccess (EVar "docs") "dcGenerations")))) (fa "dcNextGeneration" (EBinOp "+" (EFieldAccess (EVar "docs") "dcNextGeneration") (ELit (LInt 1)))) (fa "dcSyntax" (EApp (EApp (EVar "invalidateSyntax") (EVar "uri")) (EFieldAccess (EVar "docs") "dcSyntax"))))))
(DTypeSig true "docsRemove" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyCon "Docs"))))
(DFunDef false "docsRemove" ((PVar "uri") (PVar "docs")) (ERecordUpdate (EVar "docs") ((fa "dcTexts" (EApp (EApp (EVar "notUnder") (EVar "uri")) (EFieldAccess (EVar "docs") "dcTexts"))) (fa "dcKept" (EApp (EApp (EVar "notUnder") (EVar "uri")) (EFieldAccess (EVar "docs") "dcKept"))) (fa "dcVersions" (EApp (EApp (EVar "notUnder") (EVar "uri")) (EFieldAccess (EVar "docs") "dcVersions"))) (fa "dcGenerations" (EApp (EApp (EVar "notUnder") (EVar "uri")) (EFieldAccess (EVar "docs") "dcGenerations"))) (fa "dcSyntax" (EApp (EApp (EVar "invalidateSyntax") (EVar "uri")) (EFieldAccess (EVar "docs") "dcSyntax"))))))
(DTypeSig true "docsKeep" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Kept")) (TyFun (TyCon "Docs") (TyCon "Docs")))))
(DFunDef false "docsKeep" ((PVar "uri") (PVar "kept") (PVar "docs")) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "notUnder") (EVar "uri")) (EFieldAccess (EVar "docs") "dcKept"))) (DoExpr (ERecordUpdate (EVar "docs") ((fa "dcKept" (EApp (EApp (EApp (EVar "option") (EVar "rest")) (ELam ((PVar "k")) (EBinOp "::" (ETuple (EVar "uri") (EVar "k")) (EVar "rest")))) (EVar "kept"))))))))
(DTypeSig true "docsKept" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "Kept")))))
(DFunDef false "docsKept" ((PVar "uri") (PVar "docs")) (EApp (EApp (EVar "lookup") (EVar "uri")) (EFieldAccess (EVar "docs") "dcKept")))
(DTypeSig true "docsVersion" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "docsVersion" ((PVar "uri") (PVar "docs")) (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "lookup") (EVar "uri")) (EFieldAccess (EVar "docs") "dcVersions"))))
(DTypeSig true "docsSetVersion" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Docs") (TyCon "Docs")))))
(DFunDef false "docsSetVersion" ((PVar "uri") (PVar "version") (PVar "docs")) (ERecordUpdate (EVar "docs") ((fa "dcVersions" (EBinOp "::" (ETuple (EVar "uri") (EVar "version")) (EApp (EApp (EVar "notUnder") (EVar "uri")) (EFieldAccess (EVar "docs") "dcVersions")))))))
(DTypeSig true "docsSnapshot" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "SourceSnapshot")))))
(DFunDef false "docsSnapshot" ((PVar "uri") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "uri")) (EFieldAccess (EVar "docs") "dcGenerations"))) (ELam ((PVar "generation")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "makeSnapshot") (EVar "uri")) (EApp (EApp (EVar "docsVersion") (EVar "uri")) (EVar "docs"))) (EVar "generation"))) (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))))))
(DTypeSig true "docsRevision" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "SourceRevision")))))
(DFunDef false "docsRevision" ((PVar "uri") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "uri")) (EFieldAccess (EVar "docs") "dcGenerations"))) (ELam ((PVar "generation")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "text")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "SourceRevision") (EVar "uri")) (EApp (EApp (EVar "docsVersion") (EVar "uri")) (EVar "docs"))) (EVar "generation")) (EVar "text"))))))))
(DTypeSig true "docsPrepared" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "PreparedSyntax")))))
(DFunDef false "docsPrepared" ((PVar "uri") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsRevision") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "SourceRevision" PWild (PVar "version") (PVar "generation") PWild) () (EApp (EApp (EApp (EApp (EVar "lookupSyntax") (EApp (EApp (EVar "SnapshotId") (EVar "uri")) (EVar "generation"))) (EVar "version")) (EVar "defaultParseOptions")) (EFieldAccess (EVar "docs") "dcSyntax")))))))
(DTypeSig true "docsPrepareResult" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyTuple (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "PreparedSyntax"))))))
(DFunDef false "docsPrepareResult" ((PVar "uri") (PVar "docs")) (EMatch (ETuple (EApp (EApp (EVar "docsPrepared") (EVar "uri")) (EVar "docs")) (EApp (EApp (EVar "docsRevision") (EVar "uri")) (EVar "docs"))) (arm (PTuple (PCon "Some" (PVar "prepared")) PWild) () (ETuple (EVar "docs") (EApp (EVar "Some") (EVar "prepared")))) (arm (PTuple PWild (PCon "None")) () (ETuple (EVar "docs") (EVar "None"))) (arm (PTuple (PCon "None") (PCon "Some" (PAs "revision" (PCon "SourceRevision" PWild PWild PWild (PVar "text"))))) () (EBlock (DoLet false false (PVar "prepared") (EMatch (EApp (EApp (EVar "omLookup") (EVar "text")) (EUnOp "!" (EVar "projectParseCache"))) (arm (PCon "Some" (PVar "decls")) () (EApp (EApp (EApp (EVar "prepareSnapshotSyntaxWithCheckedDecls") (EVar "defaultParseOptions")) (EVar "revision")) (EVar "decls"))) (arm (PCon "None") () (EApp (EVar "parseSnapshotSyntax") (EVar "revision"))))) (DoExpr (ETuple (ERecordUpdate (EVar "docs") ((fa "dcSyntax" (EApp (EApp (EApp (EVar "insertSyntax") (EVar "defaultParseOptions")) (EVar "prepared")) (EFieldAccess (EVar "docs") "dcSyntax"))))) (EApp (EVar "Some") (EVar "prepared"))))))))
(DTypeSig false "structuralParsed" (TyFun (TyCon "PreparedSyntax") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))
(DFunDef false "structuralParsed" ((PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "snapshotSyntaxSource") (EVar "prepared"))) (ELam ((PVar "syntax")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "syntaxStructural") (EVar "syntax"))) (ELam ((PVar "parsed")) (EApp (EVar "Some") (ETuple (EApp (EVar "parsedDecls") (EVar "parsed")) (EApp (EVar "parsedPositions") (EVar "parsed")))))))))
(DTypeSig true "docsParsed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))
(DFunDef false "docsParsed" ((PVar "uri") (PVar "src") (PVar "docs")) (EMatch (EApp (EApp (EVar "docsPrepared") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PVar "prepared")) ((GBool (EBinOp "==" (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (EApp (EVar "Some") (EVar "src"))))) (EApp (EApp (EVar "parsedOr") (EVar "src")) (EVar "prepared"))) (arm PWild () (EApp (EVar "parseWithPositionsOpt") (EVar "src")))))
(DTypeSig false "parsedOr" (TyFun (TyCon "String") (TyFun (TyCon "PreparedSyntax") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))))
(DFunDef false "parsedOr" ((PVar "src") (PVar "prepared")) (EMatch (EApp (EVar "snapshotSyntaxSource") (EVar "prepared")) (arm (PCon "Some" PWild) () (EApp (EVar "structuralParsed") (EVar "prepared"))) (arm (PCon "None") () (EApp (EVar "parseWithPositionsOpt") (EVar "src")))))
(DTypeSig true "readAs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyVar "a")))) (TyEffect ("IO") None (TyVar "a")))))))
(DFunDef false "readAs" ((PVar "uri") (PVar "text") (PVar "docs") (PVar "ask")) (EIf (EBinOp "==" (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (EApp (EVar "Some") (EVar "text"))) (EApp (EApp (EVar "ask") (EVar "text")) (EVar "docs")) (EBlock (DoLet false false (PVar "held") (EUnOp "!" (EVar "projectCache"))) (DoLet false false (PVar "answer") (EApp (EApp (EVar "ask") (EVar "text")) (EApp (EApp (EApp (EVar "docsPut") (EVar "uri")) (EVar "text")) (EVar "docs")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EVar "held"))) (DoExpr (EVar "answer")))))
(DTypeSig true "projectCache" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "projectCache" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "projectParseCache" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "projectParseCache" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig true "retainOpenProjectSources" (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyCon "Unit"))))
(DFunDef false "retainOpenProjectSources" ((PVar "docs")) (EBlock (DoLet false false (PVar "openKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "uri") PWild)) (EApp (EVar "documentKey") (EVar "uri")))) (EFieldAccess (EVar "docs") "dcTexts"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "path") PWild)) (EApp (EApp (EVar "omHasKey") (EApp (EVar "ledgerKey") (EVar "path"))) (EVar "openKeys")))) (EUnOp "!" (EVar "projectCache")))))))
(DTypeSig true "clearSessionSourceOwners" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DFunDef false "clearSessionSourceOwners" ((PLit LUnit)) (EBlock (DoExpr (EApp (EVar "clearLoadedSourceRecords") (ELit LUnit))) (DoExpr (EApp (EVar "clearProjectPassEntries") (ELit LUnit)))))
(DTypeSig true "bufferDecls" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "bufferDecls" ((PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "src")) (EUnOp "!" (EVar "projectParseCache"))) (arm (PCon "Some" (PVar "decls")) () (EApp (EVar "Ok") (EVar "decls"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "parsed") (EApp (EVar "parseLocatedResult") (EVar "src"))) (DoExpr (EMatch (EVar "parsed") (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EApp (EApp (EVar "$setRef") (EVar "projectParseCache")) (EApp (EApp (EApp (EVar "omInsert") (EVar "src")) (EVar "decls")) (EUnOp "!" (EVar "projectParseCache"))))) (arm PWild () (ELit LUnit)))) (DoExpr (EVar "parsed"))))))
(DTypeSig true "anyImport" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "anyImport" ((PList)) (EVar "False"))
(DFunDef false "anyImport" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "namesPrelude") (EVar "path"))) (EApp (EVar "anyImport") (EVar "rest"))))
(DFunDef false "anyImport" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "anyImport") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "anyImport" ((PCons PWild (PVar "rest"))) (EApp (EVar "anyImport") (EVar "rest")))
(DTypeSig true "openNamesOf" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "openNamesOf" ((PVar "own") (PVar "docs")) (EApp (EApp (EVar "openNames") (EVar "own")) (EFieldAccess (EVar "docs") "dcTexts")))
(DTypeSig true "openReader" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "openReader" ((PVar "stdlibDir") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "stdlibRoot") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "stdlibDir")))) (ELit (LString "/")))) (DoLet false false (PVar "stdlibOpen") (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "key") PWild)) (EApp (EApp (EVar "startsWith") (EVar "stdlibRoot")) (EVar "key")))) (EVar "opens"))) (DoExpr (ELam ((PVar "path")) (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "stdlibOpen")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/")))) (EVar "path"))) (EVar "None") (EMatch (EApp (EApp (EVar "openDocumentAt") (EVar "opens")) (EVar "path")) (arm (PTuple PWild (PCon "Some" (PVar "uri"))) () (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (arm (PTuple PWild (PCon "None")) () (EVar "None"))))))))
(DTypeSig true "docsRepaired" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "docsRepaired" ((PVar "uri") (PVar "docs")) (EApp (EApp (EVar "map") (ELam ((PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "uri")) (EUnOp "!" (EFieldAccess (EVar "docs") "dcRepaired"))) (arm (PCon "Some" (PTuple (PVar "held") (PVar "repaired"))) ((GBool (EBinOp "==" (EVar "held") (EVar "src")))) (EVar "repaired")) (arm PWild () (EBlock (DoLet false false (PVar "repaired") (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Ok" PWild) () (EVar "src")) (arm (PCon "Err" PWild) () (EApp (EVar "namesText") (EVar "src"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "docs") "dcRepaired")) (EApp (EApp (EApp (EVar "omInsert") (EVar "uri")) (ETuple (EVar "src") (EVar "repaired"))) (EUnOp "!" (EFieldAccess (EVar "docs") "dcRepaired"))))) (DoExpr (EVar "repaired"))))))) (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))))
(DTypeSig true "repairedSource" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "repairedSource" ((PVar "src")) (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Ok" PWild) () (EVar "src")) (arm (PCon "Err" PWild) () (EApp (EVar "repairedText") (EVar "src")))))
(DTypeSig true "preparedFor" (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyCon "Docs"))))
(DFunDef false "preparedFor" ((PVar "params") (PVar "docs")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "Some" (PVar "uri")) () (EApp (EVar "fst") (EApp (EApp (EVar "docsPrepareResult") (EVar "uri")) (EVar "docs")))) (arm (PCon "None") () (EVar "docs"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "GraphId" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "FactReceipt" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "clearLoadedSourceRecords" false))))
(DUse false (UseGroup ("driver" "import_edges") ((mem "namesPrelude" false))))
(DUse false (UseGroup ("driver" "pass_cache") ((mem "clearProjectPassEntries" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "parsedDecls" false) (mem "parsedPositions" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseLocatedResult" false) (mem "parseWithPositionsOpt" false) (mem "Positions" false))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "syntaxStructural" false))))
(DUse false (UseGroup ("json") ((mem "Json" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Session" false) (mem "newSession" false))))
(DUse false (UseGroup ("tools" "lsp_actions") ((mem "KeptLint" false))))
(DUse false (UseGroup ("tools" "lsp_client") ((mem "Client" false) (mem "plainClient" false))))
(DUse false (UseGroup ("tools" "lsp_env") ((mem "HoverEnv" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "requestUri" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "ledgerKey" false) (mem "documentKey" false) (mem "openNames" false) (mem "openDocumentAt" false))))
(DUse false (UseGroup ("tools" "lsp_publish") ((mem "notUnder" false) (mem "Ledger" false) (mem "emptyLedger" false))))
(DUse false (UseGroup ("tools" "snapshot_syntax") ((mem "PreparedSyntax" false) (mem "parseSnapshotSyntax" false) (mem "prepareSnapshotSyntaxWithCheckedDecls" false) (mem "defaultParseOptions" false) (mem "snapshotSyntaxSource" false))))
(DUse false (UseGroup ("tools" "source_repair") ((mem "namesText" false) (mem "repairedText" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SourceSnapshot" false) (mem "SourceRevision" true) (mem "SnapshotId" true) (mem "makeSnapshot" false))))
(DUse false (UseGroup ("tools" "syntax_cache") ((mem "SyntaxCache" false) (mem "emptySyntaxCache" false) (mem "defaultSyntaxCacheLimits" false) (mem "lookupSyntax" false) (mem "insertSyntax" false) (mem "invalidateSyntax" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PartialAnalysis" false))))
(DData Public "Docs" () ((variant "Docs" (ConNamed (field "dcTexts" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "dcLedger" (TyCon "Ledger")) (field "dcKept" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kept")))) (field "dcVersions" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))) (field "dcGenerations" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "dcNextGeneration" (TyCon "Int")) (field "dcSyntax" (TyCon "SyntaxCache")) (field "dcFiles" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "FactReceipt"))))) (field "dcLint" (TyApp (TyCon "Option") (TyCon "KeptLint"))) (field "dcSymbols" (TyCon "Session")) (field "dcRepaired" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "String"))))) (field "dcClient" (TyCon "Client"))))) ())
(DData Public "Kept" () ((variant "KeptOne" (ConPos (TyCon "String") (TyCon "HoverEnv"))) (variant "KeptGraph" (ConPos (TyCon "String") (TyCon "GraphId") (TyCon "PartialAnalysis")))) ())
(DTypeSig true "emptyDocs" (TyCon "Docs"))
(DFunDef false "emptyDocs" () (EApp (EVar "docsWithFiles") (EVar "None")))
(DTypeSig true "docsWithFiles" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "FactReceipt")))) (TyCon "Docs")))
(DFunDef false "docsWithFiles" ((PVar "files")) (ERecordCreate "Docs" ((fa "dcTexts" (EListLit)) (fa "dcLedger" (EVar "emptyLedger")) (fa "dcKept" (EListLit)) (fa "dcVersions" (EListLit)) (fa "dcGenerations" (EListLit)) (fa "dcNextGeneration" (ELit (LInt 0))) (fa "dcSyntax" (EApp (EVar "emptySyntaxCache") (EVar "defaultSyntaxCacheLimits"))) (fa "dcFiles" (EVar "files")) (fa "dcLint" (EVar "None")) (fa "dcSymbols" (EApp (EVar "newSession") (ELit LUnit))) (fa "dcRepaired" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "dcClient" (EVar "plainClient")))))
(DTypeSig true "docsGet" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "docsGet" ((PVar "uri") (PVar "docs")) (EApp (EApp (EVar "lookup") (EVar "uri")) (EFieldAccess (EVar "docs") "dcTexts")))
(DTypeSig true "docsPut" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyCon "Docs")))))
(DFunDef false "docsPut" ((PVar "uri") (PVar "src") (PVar "docs")) (ERecordUpdate (EVar "docs") ((fa "dcTexts" (EBinOp "::" (ETuple (EVar "uri") (EVar "src")) (EApp (EApp (EVar "notUnder") (EVar "uri")) (EFieldAccess (EVar "docs") "dcTexts")))) (fa "dcGenerations" (EBinOp "::" (ETuple (EVar "uri") (EFieldAccess (EVar "docs") "dcNextGeneration")) (EApp (EApp (EVar "notUnder") (EVar "uri")) (EFieldAccess (EVar "docs") "dcGenerations")))) (fa "dcNextGeneration" (EBinOp "+" (EFieldAccess (EVar "docs") "dcNextGeneration") (ELit (LInt 1)))) (fa "dcSyntax" (EApp (EApp (EVar "invalidateSyntax") (EVar "uri")) (EFieldAccess (EVar "docs") "dcSyntax"))))))
(DTypeSig true "docsRemove" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyCon "Docs"))))
(DFunDef false "docsRemove" ((PVar "uri") (PVar "docs")) (ERecordUpdate (EVar "docs") ((fa "dcTexts" (EApp (EApp (EVar "notUnder") (EVar "uri")) (EFieldAccess (EVar "docs") "dcTexts"))) (fa "dcKept" (EApp (EApp (EVar "notUnder") (EVar "uri")) (EFieldAccess (EVar "docs") "dcKept"))) (fa "dcVersions" (EApp (EApp (EVar "notUnder") (EVar "uri")) (EFieldAccess (EVar "docs") "dcVersions"))) (fa "dcGenerations" (EApp (EApp (EVar "notUnder") (EVar "uri")) (EFieldAccess (EVar "docs") "dcGenerations"))) (fa "dcSyntax" (EApp (EApp (EVar "invalidateSyntax") (EVar "uri")) (EFieldAccess (EVar "docs") "dcSyntax"))))))
(DTypeSig true "docsKeep" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Kept")) (TyFun (TyCon "Docs") (TyCon "Docs")))))
(DFunDef false "docsKeep" ((PVar "uri") (PVar "kept") (PVar "docs")) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "notUnder") (EVar "uri")) (EFieldAccess (EVar "docs") "dcKept"))) (DoExpr (ERecordUpdate (EVar "docs") ((fa "dcKept" (EApp (EApp (EApp (EVar "option") (EVar "rest")) (ELam ((PVar "k")) (EBinOp "::" (ETuple (EVar "uri") (EVar "k")) (EVar "rest")))) (EVar "kept"))))))))
(DTypeSig true "docsKept" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "Kept")))))
(DFunDef false "docsKept" ((PVar "uri") (PVar "docs")) (EApp (EApp (EVar "lookup") (EVar "uri")) (EFieldAccess (EVar "docs") "dcKept")))
(DTypeSig true "docsVersion" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "docsVersion" ((PVar "uri") (PVar "docs")) (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "lookup") (EVar "uri")) (EFieldAccess (EVar "docs") "dcVersions"))))
(DTypeSig true "docsSetVersion" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Docs") (TyCon "Docs")))))
(DFunDef false "docsSetVersion" ((PVar "uri") (PVar "version") (PVar "docs")) (ERecordUpdate (EVar "docs") ((fa "dcVersions" (EBinOp "::" (ETuple (EVar "uri") (EVar "version")) (EApp (EApp (EVar "notUnder") (EVar "uri")) (EFieldAccess (EVar "docs") "dcVersions")))))))
(DTypeSig true "docsSnapshot" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "SourceSnapshot")))))
(DFunDef false "docsSnapshot" ((PVar "uri") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "uri")) (EFieldAccess (EVar "docs") "dcGenerations"))) (ELam ((PVar "generation")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "makeSnapshot") (EVar "uri")) (EApp (EApp (EVar "docsVersion") (EVar "uri")) (EVar "docs"))) (EVar "generation"))) (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))))))
(DTypeSig true "docsRevision" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "SourceRevision")))))
(DFunDef false "docsRevision" ((PVar "uri") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "uri")) (EFieldAccess (EVar "docs") "dcGenerations"))) (ELam ((PVar "generation")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "text")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "SourceRevision") (EVar "uri")) (EApp (EApp (EVar "docsVersion") (EVar "uri")) (EVar "docs"))) (EVar "generation")) (EVar "text"))))))))
(DTypeSig true "docsPrepared" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "PreparedSyntax")))))
(DFunDef false "docsPrepared" ((PVar "uri") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsRevision") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "SourceRevision" PWild (PVar "version") (PVar "generation") PWild) () (EApp (EApp (EApp (EApp (EVar "lookupSyntax") (EApp (EApp (EVar "SnapshotId") (EVar "uri")) (EVar "generation"))) (EVar "version")) (EVar "defaultParseOptions")) (EFieldAccess (EVar "docs") "dcSyntax")))))))
(DTypeSig true "docsPrepareResult" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyTuple (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "PreparedSyntax"))))))
(DFunDef false "docsPrepareResult" ((PVar "uri") (PVar "docs")) (EMatch (ETuple (EApp (EApp (EVar "docsPrepared") (EVar "uri")) (EVar "docs")) (EApp (EApp (EVar "docsRevision") (EVar "uri")) (EVar "docs"))) (arm (PTuple (PCon "Some" (PVar "prepared")) PWild) () (ETuple (EVar "docs") (EApp (EVar "Some") (EVar "prepared")))) (arm (PTuple PWild (PCon "None")) () (ETuple (EVar "docs") (EVar "None"))) (arm (PTuple (PCon "None") (PCon "Some" (PAs "revision" (PCon "SourceRevision" PWild PWild PWild (PVar "text"))))) () (EBlock (DoLet false false (PVar "prepared") (EMatch (EApp (EApp (EVar "omLookup") (EVar "text")) (EUnOp "!" (EVar "projectParseCache"))) (arm (PCon "Some" (PVar "decls")) () (EApp (EApp (EApp (EVar "prepareSnapshotSyntaxWithCheckedDecls") (EVar "defaultParseOptions")) (EVar "revision")) (EVar "decls"))) (arm (PCon "None") () (EApp (EVar "parseSnapshotSyntax") (EVar "revision"))))) (DoExpr (ETuple (ERecordUpdate (EVar "docs") ((fa "dcSyntax" (EApp (EApp (EApp (EVar "insertSyntax") (EVar "defaultParseOptions")) (EVar "prepared")) (EFieldAccess (EVar "docs") "dcSyntax"))))) (EApp (EVar "Some") (EVar "prepared"))))))))
(DTypeSig false "structuralParsed" (TyFun (TyCon "PreparedSyntax") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))
(DFunDef false "structuralParsed" ((PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "snapshotSyntaxSource") (EVar "prepared"))) (ELam ((PVar "syntax")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "syntaxStructural") (EVar "syntax"))) (ELam ((PVar "parsed")) (EApp (EVar "Some") (ETuple (EApp (EVar "parsedDecls") (EVar "parsed")) (EApp (EVar "parsedPositions") (EVar "parsed")))))))))
(DTypeSig true "docsParsed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))
(DFunDef false "docsParsed" ((PVar "uri") (PVar "src") (PVar "docs")) (EMatch (EApp (EApp (EVar "docsPrepared") (EVar "uri")) (EVar "docs")) (arm (PCon "Some" (PVar "prepared")) ((GBool (EBinOp "==" (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (EApp (EVar "Some") (EVar "src"))))) (EApp (EApp (EVar "parsedOr") (EVar "src")) (EVar "prepared"))) (arm PWild () (EApp (EVar "parseWithPositionsOpt") (EVar "src")))))
(DTypeSig false "parsedOr" (TyFun (TyCon "String") (TyFun (TyCon "PreparedSyntax") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))))
(DFunDef false "parsedOr" ((PVar "src") (PVar "prepared")) (EMatch (EApp (EVar "snapshotSyntaxSource") (EVar "prepared")) (arm (PCon "Some" PWild) () (EApp (EVar "structuralParsed") (EVar "prepared"))) (arm (PCon "None") () (EApp (EVar "parseWithPositionsOpt") (EVar "src")))))
(DTypeSig true "readAs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyVar "a")))) (TyEffect ("IO") None (TyVar "a")))))))
(DFunDef false "readAs" ((PVar "uri") (PVar "text") (PVar "docs") (PVar "ask")) (EIf (EBinOp "==" (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (EApp (EVar "Some") (EVar "text"))) (EApp (EApp (EVar "ask") (EVar "text")) (EVar "docs")) (EBlock (DoLet false false (PVar "held") (EUnOp "!" (EVar "projectCache"))) (DoLet false false (PVar "answer") (EApp (EApp (EVar "ask") (EVar "text")) (EApp (EApp (EApp (EVar "docsPut") (EVar "uri")) (EVar "text")) (EVar "docs")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EVar "held"))) (DoExpr (EVar "answer")))))
(DTypeSig true "projectCache" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "projectCache" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "projectParseCache" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "projectParseCache" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig true "retainOpenProjectSources" (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyCon "Unit"))))
(DFunDef false "retainOpenProjectSources" ((PVar "docs")) (EBlock (DoLet false false (PVar "openKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "uri") PWild)) (EApp (EVar "documentKey") (EVar "uri")))) (EFieldAccess (EVar "docs") "dcTexts"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "path") PWild)) (EApp (EApp (EVar "omHasKey") (EApp (EVar "ledgerKey") (EVar "path"))) (EVar "openKeys")))) (EUnOp "!" (EVar "projectCache")))))))
(DTypeSig true "clearSessionSourceOwners" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DFunDef false "clearSessionSourceOwners" ((PLit LUnit)) (EBlock (DoExpr (EApp (EVar "clearLoadedSourceRecords") (ELit LUnit))) (DoExpr (EApp (EVar "clearProjectPassEntries") (ELit LUnit)))))
(DTypeSig true "bufferDecls" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "bufferDecls" ((PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "src")) (EUnOp "!" (EVar "projectParseCache"))) (arm (PCon "Some" (PVar "decls")) () (EApp (EVar "Ok") (EVar "decls"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "parsed") (EApp (EVar "parseLocatedResult") (EVar "src"))) (DoExpr (EMatch (EVar "parsed") (arm (PCon "Ok" (PVar "decls")) ((GBool (EApp (EVar "anyImport") (EVar "decls")))) (EApp (EApp (EVar "$setRef") (EVar "projectParseCache")) (EApp (EApp (EApp (EVar "omInsert") (EVar "src")) (EVar "decls")) (EUnOp "!" (EVar "projectParseCache"))))) (arm PWild () (ELit LUnit)))) (DoExpr (EVar "parsed"))))))
(DTypeSig true "anyImport" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "anyImport" ((PList)) (EVar "False"))
(DFunDef false "anyImport" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "namesPrelude") (EVar "path"))) (EApp (EVar "anyImport") (EVar "rest"))))
(DFunDef false "anyImport" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "anyImport") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "anyImport" ((PCons PWild (PVar "rest"))) (EApp (EVar "anyImport") (EVar "rest")))
(DTypeSig true "openNamesOf" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "openNamesOf" ((PVar "own") (PVar "docs")) (EApp (EApp (EVar "openNames") (EVar "own")) (EFieldAccess (EVar "docs") "dcTexts")))
(DTypeSig true "openReader" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "openReader" ((PVar "stdlibDir") (PVar "opens") (PVar "docs")) (EBlock (DoLet false false (PVar "stdlibRoot") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "stdlibDir")))) (ELit (LString "/")))) (DoLet false false (PVar "stdlibOpen") (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "key") PWild)) (EApp (EApp (EVar "startsWith") (EVar "stdlibRoot")) (EVar "key")))) (EVar "opens"))) (DoExpr (ELam ((PVar "path")) (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "stdlibOpen")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/")))) (EVar "path"))) (EVar "None") (EMatch (EApp (EApp (EVar "openDocumentAt") (EVar "opens")) (EVar "path")) (arm (PTuple PWild (PCon "Some" (PVar "uri"))) () (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (arm (PTuple PWild (PCon "None")) () (EVar "None"))))))))
(DTypeSig true "docsRepaired" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "docsRepaired" ((PVar "uri") (PVar "docs")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "uri")) (EUnOp "!" (EFieldAccess (EVar "docs") "dcRepaired"))) (arm (PCon "Some" (PTuple (PVar "held") (PVar "repaired"))) ((GBool (EBinOp "==" (EVar "held") (EVar "src")))) (EVar "repaired")) (arm PWild () (EBlock (DoLet false false (PVar "repaired") (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Ok" PWild) () (EVar "src")) (arm (PCon "Err" PWild) () (EApp (EVar "namesText") (EVar "src"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "docs") "dcRepaired")) (EApp (EApp (EApp (EVar "omInsert") (EVar "uri")) (ETuple (EVar "src") (EVar "repaired"))) (EUnOp "!" (EFieldAccess (EVar "docs") "dcRepaired"))))) (DoExpr (EVar "repaired"))))))) (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))))
(DTypeSig true "repairedSource" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "repairedSource" ((PVar "src")) (EMatch (EApp (EVar "bufferDecls") (EVar "src")) (arm (PCon "Ok" PWild) () (EVar "src")) (arm (PCon "Err" PWild) () (EApp (EVar "repairedText") (EVar "src")))))
(DTypeSig true "preparedFor" (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyCon "Docs"))))
(DFunDef false "preparedFor" ((PVar "params") (PVar "docs")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "Some" (PVar "uri")) () (EApp (EVar "fst") (EApp (EApp (EVar "docsPrepareResult") (EVar "uri")) (EVar "docs")))) (arm (PCon "None") () (EVar "docs"))))
