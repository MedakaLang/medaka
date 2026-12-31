# META
source_lines=333
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_sync.mdk — a document opened, changed or closed in the editor, or a
-- file changed on disk: the documents analysed again and the diagnostics published.

import driver.diagnostics.{Diag(..), DiagId(..), diagIdIsSyntax, eachPlace}
import driver.interface_files.{PreludeInputs}
import driver.parse_failures.{parseFailures}
import frontend.ast.{Loc(..)}
import frontend.parse_diagnostic.{
  ParseDiagnostic, diagnosticCode, diagnosticLoc
}
import frontend.parser.{parseLocatedResult}
import json.{Json(..), jObject, jArray, asInt, asArray}
import list.{head, unique, findMap, lookup}
import string.{endsWith}
import support.manifest.{manifestThere}
import support.ordmap.{OrdMap, omEmpty, omLookup, omInsert}
import tools.lsp_analysis.{Analysis(..), analyzeDocument}
import tools.lsp_diagnostics.{
  diagnosticWithRange, parseDiagnosticJson, wholeDocRange, diagsToJson
}
import tools.lsp_documents.{
  Docs(..), docsPut, docsKeep, docsSetVersion, docsSnapshot, docsGet,
  docsRemove, openNamesOf
}
import tools.lsp_message.{
  writeMessage, notificationMsg, lastChangeText, fieldOr, fieldStr
}
import tools.lsp_placement.{
  pathOfUri, placementOf, selectProfileOf, ledgerKey, documentKey, openTable,
  ownFirst
}
import tools.lsp_publish.{
  notUnder, Owner(..), Ledger, withOwned, homing, closing, publications,
  readersOf, projectOwners
}
import tools.syntax_queries.{jRange}

-- Analyze a freshly-edited buffer under its project's profile and publish
-- what changed.
publishFor : PreludeInputs ->
  List (String, String) ->
  String ->
  String ->
  Docs ->
  <IO> Docs
publishFor prelude table uri text docs =
  let placement = placementOf prelude.pnStdlibDir uri
  selectProfileOf placement
  let opens = ownFirst uri table
  let (Analysis judged sources kept) =
    analyzeDocument prelude placement uri text opens docs
  publishJudged (docsKeep uri kept docs) opens uri sources judged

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
  let (gone, before) = leftProject uri docs.dcLedger judged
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
  { docs | dcLedger = published }

-- Forget the document open under [uri], and publish each other URI of a file
-- it stated whose diagnostics the remaining analyses change.  When its buffer
-- is not its file's text on disk, or the readers of the file read another text
-- once it is gone, each other open document whose last analysis read the file
-- is then analysed again as an edit analyses it, the most recently edited
-- first, so what it states is read from the file's newest remaining open
-- buffer, else from disk.
export
handleDidClose : PreludeInputs -> String -> Docs -> <IO> Docs
handleDidClose prelude uri docs =
  let readers = closeReaders uri docs
  let closed = closedDocs uri docs
  analyseReaders prelude (openTable closed.dcTexts) readers closed

-- What another program did to files: each open document that read one of them is
-- analysed again, and all of them when a file came or went or a manifest changed, since
-- what an import finds is then another matter.  A file open in the editor is read from
-- its buffer whatever is on disk.
export
handleWatchedFiles : PreludeInputs -> Json -> Docs -> <IO> Docs
handleWatchedFiles prelude params docs =
  let table = openTable docs.dcTexts
  let changes =
    option [] toList (asArray (fieldOr "changes" params))
      |> filterMap (change => do
        uri <- fieldStr "uri" change
        kind <- asInt (fieldOr "type" change)
        Some (uri, documentKey uri, kind))
      |> filter ((_, key, _) => isNone (lookup key table))
  let moves (uri, _, kind) = kind /= 2 || endsWith "/medaka.toml" uri
  let open = map fst docs.dcTexts
  let readers =
    if any moves changes then
      open
    else
      unique
        (flatMap
          ((uri, key, _) => readersOf uri key open docs.dcLedger)
          changes)
  analyseReaders prelude table readers docs

-- Each of [readers] still open in [docs], analysed again as an edit analyses
-- it, in order.
analyseReaders : PreludeInputs ->
  List (String, String) ->
  List String ->
  Docs ->
  <IO> Docs
analyseReaders prelude table readers docs =
  fold
    (acc reader => match docsGet reader acc
      Some text => publishFor prelude table reader text acc
      None => acc)
    docs
    readers

-- The open documents other than [uri] whose last analysis read the file of
-- the document open under [uri], without the other URIs of that file: those
-- read their own buffer first, so analysing them again states nothing new.
readersOfFile : String -> Docs -> <FileRead> List String
readersOfFile uri docs =
  let key = documentKey uri
  filter
    (r => documentKey r /= key)
    (readersOf uri key (map fst docs.dcTexts) docs.dcLedger)

-- The open documents whose last analysis read the file of the document open
-- under [uri], when its buffer is not that file's text on disk (or the file
-- is not on disk) or what they read moves with the close; none when neither,
-- as what they read does not change, and none when no document is open under
-- [uri].
closeReaders : String -> Docs -> <IO> List String
closeReaders uri docs = match docsGet uri docs
  None => []
  buffer =>
    let xs = docs.dcTexts
    let unchanged =
      diskText uri == buffer
        && readersText uri xs == readersText uri (notUnder uri xs)
    if unchanged then
      []
    else
      readersOf uri (documentKey uri) (map fst xs) docs.dcLedger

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
publishEdit : PreludeInputs ->
  String ->
  String ->
  Option Int ->
  Docs ->
  <IO> Docs
publishEdit prelude uri text version docs =
  let docs2 = docsSetVersion uri version (docsPut uri text docs)
  let table = openTable docs2.dcTexts
  let docs3 = publishFor prelude table uri text docs2
  match readersOfFile uri docs3
    [] => docs3
    readers =>
      if readersText uri docs.dcTexts == Some text then
        docs3
      else
        analyseReaders prelude table readers docs3

-- [docs] without the document open under [uri], each URI the close changes
-- published.
closedDocs : String -> Docs -> <IO> Docs
closedDocs uri docs =
  let rest = docsRemove uri docs
  let (shown, closed) = closing uri (openNamesOf uri rest) docs.dcLedger
  let left = { rest | dcLedger = closed }
  publishShown left omEmpty shown
  left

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
export
handleDidOpen : PreludeInputs -> Json -> Docs -> <IO> Docs
handleDidOpen prelude params docs =
  match fieldStr "uri" (fieldOr "textDocument" params)
    None => docs
    Some uri => match fieldStr "text" (fieldOr "textDocument" params)
      None => docs
      Some text =>
        let version = asInt (fieldOr "version" (fieldOr "textDocument" params))
        publishEdit prelude uri text version docs

export
handleDidChange : PreludeInputs -> Json -> Docs -> <IO> Docs
handleDidChange prelude params docs =
  match fieldStr "uri" (fieldOr "textDocument" params)
    None => docs
    Some uri => match lastChangeText (fieldOr "contentChanges" params)
      None => docs
      Some text =>
        let version = asInt (fieldOr "version" (fieldOr "textDocument" params))
        publishEdit prelude uri text version docs
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" true) (mem "DiagId" true) (mem "diagIdIsSyntax" false) (mem "eachPlace" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "parse_failures") ((mem "parseFailures" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "diagnosticCode" false) (mem "diagnosticLoc" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "asInt" false) (mem "asArray" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "unique" false) (mem "findMap" false) (mem "lookup" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "manifestThere" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omInsert" false))))
(DUse false (UseGroup ("tools" "lsp_analysis") ((mem "Analysis" true) (mem "analyzeDocument" false))))
(DUse false (UseGroup ("tools" "lsp_diagnostics") ((mem "diagnosticWithRange" false) (mem "parseDiagnosticJson" false) (mem "wholeDocRange" false) (mem "diagsToJson" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" true) (mem "docsPut" false) (mem "docsKeep" false) (mem "docsSetVersion" false) (mem "docsSnapshot" false) (mem "docsGet" false) (mem "docsRemove" false) (mem "openNamesOf" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "writeMessage" false) (mem "notificationMsg" false) (mem "lastChangeText" false) (mem "fieldOr" false) (mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "pathOfUri" false) (mem "placementOf" false) (mem "selectProfileOf" false) (mem "ledgerKey" false) (mem "documentKey" false) (mem "openTable" false) (mem "ownFirst" false))))
(DUse false (UseGroup ("tools" "lsp_publish") ((mem "notUnder" false) (mem "Owner" true) (mem "Ledger" false) (mem "withOwned" false) (mem "homing" false) (mem "closing" false) (mem "publications" false) (mem "readersOf" false) (mem "projectOwners" false))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "jRange" false))))
(DTypeSig false "publishFor" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "publishFor" ((PVar "prelude") (PVar "table") (PVar "uri") (PVar "text") (PVar "docs")) (EBlock (DoLet false false (PVar "placement") (EApp (EApp (EVar "placementOf") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri"))) (DoExpr (EApp (EVar "selectProfileOf") (EVar "placement"))) (DoLet false false (PVar "opens") (EApp (EApp (EVar "ownFirst") (EVar "uri")) (EVar "table"))) (DoLet false false (PCon "Analysis" (PVar "judged") (PVar "sources") (PVar "kept")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyzeDocument") (EVar "prelude")) (EVar "placement")) (EVar "uri")) (EVar "text")) (EVar "opens")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "publishJudged") (EApp (EApp (EApp (EVar "docsKeep") (EVar "uri")) (EVar "kept")) (EVar "docs"))) (EVar "opens")) (EVar "uri")) (EVar "sources")) (EVar "judged")))))
(DTypeSig false "projectDirOfJudgement" (TyFun (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "projectDirOfJudgement" ((PTuple (PCon "OwnerProject" (PVar "dir")) PWild)) (EApp (EVar "Some") (EVar "dir")))
(DFunDef false "projectDirOfJudgement" (PWild) (EVar "None"))
(DTypeSig false "leftProject" (TyFun (TyCon "String") (TyFun (TyCon "Ledger") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyCon "Ledger")))))))
(DFunDef false "leftProject" ((PVar "uri") (PVar "ledger") (PVar "judged")) (EMatch (EApp (EApp (EVar "filterMap") (EVar "projectDirOfJudgement")) (EVar "judged")) (arm (PList) () (ETuple (EListLit) (EVar "ledger"))) (arm (PCons (PVar "dir") PWild) () (EBlock (DoLet false false (PTuple (PVar "left") (PVar "homed")) (EApp (EApp (EApp (EVar "homing") (EVar "uri")) (EVar "dir")) (EVar "ledger"))) (DoExpr (EMatch (EVar "left") (arm (PCon "Some" (PVar "prev")) () (EIf (EApp (EVar "manifestThere") (EVar "prev")) (ETuple (EListLit) (EVar "homed")) (ETuple (EApp (EApp (EVar "map") (ELam ((PVar "owner")) (ETuple (EVar "owner") (EListLit)))) (EApp (EVar "projectOwners") (EVar "prev"))) (EVar "homed")))) (arm (PCon "None") () (ETuple (EListLit) (EVar "homed")))))))))
(DTypeSig false "publishJudged" (TyFun (TyCon "Docs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "publishJudged" ((PVar "docs") (PVar "opens") (PVar "uri") (PVar "sources") (PVar "judged")) (EBlock (DoLet false false (PTuple (PVar "gone") (PVar "before")) (EApp (EApp (EApp (EVar "leftProject") (EVar "uri")) (EFieldAccess (EVar "docs") "dcLedger")) (EVar "judged"))) (DoLet false false (PVar "keyOf") (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "uri")) (EApp (EVar "documentKey") (EVar "uri")) (EApp (EVar "ledgerKey") (EVar "path"))))) (DoLet false false (PVar "located") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "owner") (PVar "files"))) (ETuple (EVar "owner") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") (PVar "ds"))) (ETuple (EVar "path") (EApp (EVar "keyOf") (EVar "path")) (EVar "ds")))) (EVar "files"))))) (EBinOp "++" (EVar "gone") (EVar "judged")))) (DoLet false false (PVar "texts") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple PWild (PVar "files"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "path") (PVar "real") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "real")) (EVar "text")) (EVar "m"))) (arm (PCon "None") () (EVar "m"))))) (EVar "acc")) (EVar "files")))) (EVar "omEmpty")) (EVar "located"))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ledger") (PTuple (PVar "owner") (PVar "files"))) (EApp (EApp (EApp (EVar "withOwned") (EVar "owner")) (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "real") (PVar "ds"))) (ETuple (EVar "real") (EVar "ds")))) (EVar "files"))) (EVar "ledger")))) (EVar "before")) (EVar "located"))) (DoLet false false (PTuple (PVar "shown") (PVar "published")) (EApp (EApp (EApp (EVar "publications") (EVar "before")) (EVar "after")) (EVar "opens"))) (DoExpr (EApp (EApp (EApp (EVar "publishShown") (EVar "docs")) (EVar "texts")) (EVar "shown"))) (DoExpr (ERecordUpdate (EVar "docs") ((fa "dcLedger" (EVar "published")))))))
(DTypeSig true "handleDidClose" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))
(DFunDef false "handleDidClose" ((PVar "prelude") (PVar "uri") (PVar "docs")) (EBlock (DoLet false false (PVar "readers") (EApp (EApp (EVar "closeReaders") (EVar "uri")) (EVar "docs"))) (DoLet false false (PVar "closed") (EApp (EApp (EVar "closedDocs") (EVar "uri")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "analyseReaders") (EVar "prelude")) (EApp (EVar "openTable") (EFieldAccess (EVar "closed") "dcTexts"))) (EVar "readers")) (EVar "closed")))))
(DTypeSig true "handleWatchedFiles" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))
(DFunDef false "handleWatchedFiles" ((PVar "prelude") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "openTable") (EFieldAccess (EVar "docs") "dcTexts"))) (DoLet false false (PVar "changes") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EVar "asArray") (EApp (EApp (EVar "fieldOr") (ELit (LString "changes"))) (EVar "params")))) (EApp (EVar "filterMap") (ELam ((PVar "change")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EVar "change"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "type"))) (EVar "change")))) (ELam ((PVar "kind")) (EApp (EVar "Some") (ETuple (EVar "uri") (EApp (EVar "documentKey") (EVar "uri")) (EVar "kind")))))))))) (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "key") PWild)) (EApp (EVar "isNone") (EApp (EApp (EVar "lookup") (EVar "key")) (EVar "table"))))))) (DoLet false true (PVar "moves") (ELam ((PTuple (PVar "uri") PWild (PVar "kind"))) (EBinOp "||" (EBinOp "/=" (EVar "kind") (ELit (LInt 2))) (EApp (EApp (EVar "endsWith") (ELit (LString "/medaka.toml"))) (EVar "uri"))))) (DoLet false false (PVar "open") (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "docs") "dcTexts"))) (DoLet false false (PVar "readers") (EIf (EApp (EApp (EVar "any") (EVar "moves")) (EVar "changes")) (EVar "open") (EApp (EVar "unique") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "uri") (PVar "key") PWild)) (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "uri")) (EVar "key")) (EVar "open")) (EFieldAccess (EVar "docs") "dcLedger")))) (EVar "changes"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "analyseReaders") (EVar "prelude")) (EVar "table")) (EVar "readers")) (EVar "docs")))))
(DTypeSig false "analyseReaders" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))
(DFunDef false "analyseReaders" ((PVar "prelude") (PVar "table") (PVar "readers") (PVar "docs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "reader")) (EMatch (EApp (EApp (EVar "docsGet") (EVar "reader")) (EVar "acc")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EApp (EApp (EVar "publishFor") (EVar "prelude")) (EVar "table")) (EVar "reader")) (EVar "text")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EVar "docs")) (EVar "readers")))
(DTypeSig false "readersOfFile" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "readersOfFile" ((PVar "uri") (PVar "docs")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "documentKey") (EVar "uri"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EBinOp "/=" (EApp (EVar "documentKey") (EVar "r")) (EVar "key")))) (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "uri")) (EVar "key")) (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "docs") "dcTexts"))) (EFieldAccess (EVar "docs") "dcLedger"))))))
(DTypeSig false "closeReaders" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "closeReaders" ((PVar "uri") (PVar "docs")) (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EListLit)) (arm (PVar "buffer") () (EBlock (DoLet false false (PVar "xs") (EFieldAccess (EVar "docs") "dcTexts")) (DoLet false false (PVar "unchanged") (EBinOp "&&" (EBinOp "==" (EApp (EVar "diskText") (EVar "uri")) (EVar "buffer")) (EBinOp "==" (EApp (EApp (EVar "readersText") (EVar "uri")) (EVar "xs")) (EApp (EApp (EVar "readersText") (EVar "uri")) (EApp (EApp (EVar "notUnder") (EVar "uri")) (EVar "xs")))))) (DoExpr (EIf (EVar "unchanged") (EListLit) (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "uri")) (EApp (EVar "documentKey") (EVar "uri"))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "xs"))) (EFieldAccess (EVar "docs") "dcLedger"))))))))
(DTypeSig false "diskText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "diskText" ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "pathOfUri") (EVar "uri"))) (ELam ((PVar "path")) (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path"))))))
(DTypeSig false "readersText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "readersText" ((PVar "uri") (PVar "xs")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "documentKey") (EVar "uri"))) (DoLet false false (PVar "buffer") (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "u") (PVar "text"))) (EIf (EBinOp "==" (EApp (EVar "documentKey") (EVar "u")) (EVar "key")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))) (EVar "xs"))) (DoExpr (EMatch (EVar "buffer") (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "diskText") (EVar "uri")))))))
(DTypeSig false "publishEdit" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "publishEdit" ((PVar "prelude") (PVar "uri") (PVar "text") (PVar "version") (PVar "docs")) (EBlock (DoLet false false (PVar "docs2") (EApp (EApp (EApp (EVar "docsSetVersion") (EVar "uri")) (EVar "version")) (EApp (EApp (EApp (EVar "docsPut") (EVar "uri")) (EVar "text")) (EVar "docs")))) (DoLet false false (PVar "table") (EApp (EVar "openTable") (EFieldAccess (EVar "docs2") "dcTexts"))) (DoLet false false (PVar "docs3") (EApp (EApp (EApp (EApp (EApp (EVar "publishFor") (EVar "prelude")) (EVar "table")) (EVar "uri")) (EVar "text")) (EVar "docs2"))) (DoExpr (EMatch (EApp (EApp (EVar "readersOfFile") (EVar "uri")) (EVar "docs3")) (arm (PList) () (EVar "docs3")) (arm (PVar "readers") () (EIf (EBinOp "==" (EApp (EApp (EVar "readersText") (EVar "uri")) (EFieldAccess (EVar "docs") "dcTexts")) (EApp (EVar "Some") (EVar "text"))) (EVar "docs3") (EApp (EApp (EApp (EApp (EVar "analyseReaders") (EVar "prelude")) (EVar "table")) (EVar "readers")) (EVar "docs3"))))))))
(DTypeSig false "closedDocs" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))
(DFunDef false "closedDocs" ((PVar "uri") (PVar "docs")) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "docs"))) (DoLet false false (PTuple (PVar "shown") (PVar "closed")) (EApp (EApp (EApp (EVar "closing") (EVar "uri")) (EApp (EApp (EVar "openNamesOf") (EVar "uri")) (EVar "rest"))) (EFieldAccess (EVar "docs") "dcLedger"))) (DoLet false false (PVar "left") (ERecordUpdate (EVar "rest") ((fa "dcLedger" (EVar "closed"))))) (DoExpr (EApp (EApp (EApp (EVar "publishShown") (EVar "left")) (EVar "omEmpty")) (EVar "shown"))) (DoExpr (EVar "left"))))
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
(DTypeSig true "handleDidOpen" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))
(DFunDef false "handleDidOpen" ((PVar "prelude") (PVar "params") (PVar "docs")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))) (arm (PCon "None") () (EVar "docs")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "text"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))) (arm (PCon "None") () (EVar "docs")) (arm (PCon "Some" (PVar "text")) () (EBlock (DoLet false false (PVar "version") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "version"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "publishEdit") (EVar "prelude")) (EVar "uri")) (EVar "text")) (EVar "version")) (EVar "docs")))))))))
(DTypeSig true "handleDidChange" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))
(DFunDef false "handleDidChange" ((PVar "prelude") (PVar "params") (PVar "docs")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))) (arm (PCon "None") () (EVar "docs")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EVar "lastChangeText") (EApp (EApp (EVar "fieldOr") (ELit (LString "contentChanges"))) (EVar "params"))) (arm (PCon "None") () (EVar "docs")) (arm (PCon "Some" (PVar "text")) () (EBlock (DoLet false false (PVar "version") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "version"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "publishEdit") (EVar "prelude")) (EVar "uri")) (EVar "text")) (EVar "version")) (EVar "docs")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" true) (mem "DiagId" true) (mem "diagIdIsSyntax" false) (mem "eachPlace" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "parse_failures") ((mem "parseFailures" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "diagnosticCode" false) (mem "diagnosticLoc" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "asInt" false) (mem "asArray" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "unique" false) (mem "findMap" false) (mem "lookup" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "manifestThere" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omInsert" false))))
(DUse false (UseGroup ("tools" "lsp_analysis") ((mem "Analysis" true) (mem "analyzeDocument" false))))
(DUse false (UseGroup ("tools" "lsp_diagnostics") ((mem "diagnosticWithRange" false) (mem "parseDiagnosticJson" false) (mem "wholeDocRange" false) (mem "diagsToJson" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" true) (mem "docsPut" false) (mem "docsKeep" false) (mem "docsSetVersion" false) (mem "docsSnapshot" false) (mem "docsGet" false) (mem "docsRemove" false) (mem "openNamesOf" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "writeMessage" false) (mem "notificationMsg" false) (mem "lastChangeText" false) (mem "fieldOr" false) (mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "pathOfUri" false) (mem "placementOf" false) (mem "selectProfileOf" false) (mem "ledgerKey" false) (mem "documentKey" false) (mem "openTable" false) (mem "ownFirst" false))))
(DUse false (UseGroup ("tools" "lsp_publish") ((mem "notUnder" false) (mem "Owner" true) (mem "Ledger" false) (mem "withOwned" false) (mem "homing" false) (mem "closing" false) (mem "publications" false) (mem "readersOf" false) (mem "projectOwners" false))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "jRange" false))))
(DTypeSig false "publishFor" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "publishFor" ((PVar "prelude") (PVar "table") (PVar "uri") (PVar "text") (PVar "docs")) (EBlock (DoLet false false (PVar "placement") (EApp (EApp (EVar "placementOf") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri"))) (DoExpr (EApp (EVar "selectProfileOf") (EVar "placement"))) (DoLet false false (PVar "opens") (EApp (EApp (EVar "ownFirst") (EVar "uri")) (EVar "table"))) (DoLet false false (PCon "Analysis" (PVar "judged") (PVar "sources") (PVar "kept")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyzeDocument") (EVar "prelude")) (EVar "placement")) (EVar "uri")) (EVar "text")) (EVar "opens")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "publishJudged") (EApp (EApp (EApp (EVar "docsKeep") (EVar "uri")) (EVar "kept")) (EVar "docs"))) (EVar "opens")) (EVar "uri")) (EVar "sources")) (EVar "judged")))))
(DTypeSig false "projectDirOfJudgement" (TyFun (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "projectDirOfJudgement" ((PTuple (PCon "OwnerProject" (PVar "dir")) PWild)) (EApp (EVar "Some") (EVar "dir")))
(DFunDef false "projectDirOfJudgement" (PWild) (EVar "None"))
(DTypeSig false "leftProject" (TyFun (TyCon "String") (TyFun (TyCon "Ledger") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyCon "Ledger")))))))
(DFunDef false "leftProject" ((PVar "uri") (PVar "ledger") (PVar "judged")) (EMatch (EApp (EApp (EMethodRef "filterMap") (EVar "projectDirOfJudgement")) (EVar "judged")) (arm (PList) () (ETuple (EListLit) (EVar "ledger"))) (arm (PCons (PVar "dir") PWild) () (EBlock (DoLet false false (PTuple (PVar "left") (PVar "homed")) (EApp (EApp (EApp (EVar "homing") (EVar "uri")) (EVar "dir")) (EVar "ledger"))) (DoExpr (EMatch (EVar "left") (arm (PCon "Some" (PVar "prev")) () (EIf (EApp (EVar "manifestThere") (EVar "prev")) (ETuple (EListLit) (EVar "homed")) (ETuple (EApp (EApp (EMethodRef "map") (ELam ((PVar "owner")) (ETuple (EVar "owner") (EListLit)))) (EApp (EVar "projectOwners") (EVar "prev"))) (EVar "homed")))) (arm (PCon "None") () (ETuple (EListLit) (EVar "homed")))))))))
(DTypeSig false "publishJudged" (TyFun (TyCon "Docs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "publishJudged" ((PVar "docs") (PVar "opens") (PVar "uri") (PVar "sources") (PVar "judged")) (EBlock (DoLet false false (PTuple (PVar "gone") (PVar "before")) (EApp (EApp (EApp (EVar "leftProject") (EVar "uri")) (EFieldAccess (EVar "docs") "dcLedger")) (EVar "judged"))) (DoLet false false (PVar "keyOf") (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "uri")) (EApp (EVar "documentKey") (EVar "uri")) (EApp (EVar "ledgerKey") (EVar "path"))))) (DoLet false false (PVar "located") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "owner") (PVar "files"))) (ETuple (EVar "owner") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") (PVar "ds"))) (ETuple (EVar "path") (EApp (EVar "keyOf") (EVar "path")) (EVar "ds")))) (EVar "files"))))) (EBinOp "++" (EVar "gone") (EVar "judged")))) (DoLet false false (PVar "texts") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple PWild (PVar "files"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "path") (PVar "real") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "real")) (EVar "text")) (EVar "m"))) (arm (PCon "None") () (EVar "m"))))) (EVar "acc")) (EVar "files")))) (EVar "omEmpty")) (EVar "located"))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ledger") (PTuple (PVar "owner") (PVar "files"))) (EApp (EApp (EApp (EVar "withOwned") (EVar "owner")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "real") (PVar "ds"))) (ETuple (EVar "real") (EVar "ds")))) (EVar "files"))) (EVar "ledger")))) (EVar "before")) (EVar "located"))) (DoLet false false (PTuple (PVar "shown") (PVar "published")) (EApp (EApp (EApp (EVar "publications") (EVar "before")) (EVar "after")) (EVar "opens"))) (DoExpr (EApp (EApp (EApp (EVar "publishShown") (EVar "docs")) (EVar "texts")) (EVar "shown"))) (DoExpr (ERecordUpdate (EVar "docs") ((fa "dcLedger" (EVar "published")))))))
(DTypeSig true "handleDidClose" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))
(DFunDef false "handleDidClose" ((PVar "prelude") (PVar "uri") (PVar "docs")) (EBlock (DoLet false false (PVar "readers") (EApp (EApp (EVar "closeReaders") (EVar "uri")) (EVar "docs"))) (DoLet false false (PVar "closed") (EApp (EApp (EVar "closedDocs") (EVar "uri")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "analyseReaders") (EVar "prelude")) (EApp (EVar "openTable") (EFieldAccess (EVar "closed") "dcTexts"))) (EVar "readers")) (EVar "closed")))))
(DTypeSig true "handleWatchedFiles" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))
(DFunDef false "handleWatchedFiles" ((PVar "prelude") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "openTable") (EFieldAccess (EVar "docs") "dcTexts"))) (DoLet false false (PVar "changes") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EVar "asArray") (EApp (EApp (EVar "fieldOr") (ELit (LString "changes"))) (EVar "params")))) (EApp (EMethodRef "filterMap") (ELam ((PVar "change")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EVar "change"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "type"))) (EVar "change")))) (ELam ((PVar "kind")) (EApp (EVar "Some") (ETuple (EVar "uri") (EApp (EVar "documentKey") (EVar "uri")) (EVar "kind")))))))))) (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "key") PWild)) (EApp (EVar "isNone") (EApp (EApp (EVar "lookup") (EVar "key")) (EVar "table"))))))) (DoLet false true (PVar "moves") (ELam ((PTuple (PVar "uri") PWild (PVar "kind"))) (EBinOp "||" (EBinOp "/=" (EVar "kind") (ELit (LInt 2))) (EApp (EApp (EVar "endsWith") (ELit (LString "/medaka.toml"))) (EVar "uri"))))) (DoLet false false (PVar "open") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "docs") "dcTexts"))) (DoLet false false (PVar "readers") (EIf (EApp (EApp (EDictApp "any") (EVar "moves")) (EVar "changes")) (EVar "open") (EApp (EVar "unique") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "uri") (PVar "key") PWild)) (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "uri")) (EVar "key")) (EVar "open")) (EFieldAccess (EVar "docs") "dcLedger")))) (EVar "changes"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "analyseReaders") (EVar "prelude")) (EVar "table")) (EVar "readers")) (EVar "docs")))))
(DTypeSig false "analyseReaders" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))
(DFunDef false "analyseReaders" ((PVar "prelude") (PVar "table") (PVar "readers") (PVar "docs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "reader")) (EMatch (EApp (EApp (EVar "docsGet") (EVar "reader")) (EVar "acc")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EApp (EApp (EVar "publishFor") (EVar "prelude")) (EVar "table")) (EVar "reader")) (EVar "text")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EVar "docs")) (EVar "readers")))
(DTypeSig false "readersOfFile" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "readersOfFile" ((PVar "uri") (PVar "docs")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "documentKey") (EVar "uri"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EBinOp "/=" (EApp (EVar "documentKey") (EVar "r")) (EVar "key")))) (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "uri")) (EVar "key")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "docs") "dcTexts"))) (EFieldAccess (EVar "docs") "dcLedger"))))))
(DTypeSig false "closeReaders" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "closeReaders" ((PVar "uri") (PVar "docs")) (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EListLit)) (arm (PVar "buffer") () (EBlock (DoLet false false (PVar "xs") (EFieldAccess (EVar "docs") "dcTexts")) (DoLet false false (PVar "unchanged") (EBinOp "&&" (EBinOp "==" (EApp (EVar "diskText") (EVar "uri")) (EVar "buffer")) (EBinOp "==" (EApp (EApp (EVar "readersText") (EVar "uri")) (EVar "xs")) (EApp (EApp (EVar "readersText") (EVar "uri")) (EApp (EApp (EVar "notUnder") (EVar "uri")) (EVar "xs")))))) (DoExpr (EIf (EVar "unchanged") (EListLit) (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "uri")) (EApp (EVar "documentKey") (EVar "uri"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "xs"))) (EFieldAccess (EVar "docs") "dcLedger"))))))))
(DTypeSig false "diskText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "diskText" ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "pathOfUri") (EVar "uri"))) (ELam ((PVar "path")) (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path"))))))
(DTypeSig false "readersText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "readersText" ((PVar "uri") (PVar "xs")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "documentKey") (EVar "uri"))) (DoLet false false (PVar "buffer") (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "u") (PVar "text"))) (EIf (EBinOp "==" (EApp (EVar "documentKey") (EVar "u")) (EVar "key")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))) (EVar "xs"))) (DoExpr (EMatch (EVar "buffer") (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "diskText") (EVar "uri")))))))
(DTypeSig false "publishEdit" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "publishEdit" ((PVar "prelude") (PVar "uri") (PVar "text") (PVar "version") (PVar "docs")) (EBlock (DoLet false false (PVar "docs2") (EApp (EApp (EApp (EVar "docsSetVersion") (EVar "uri")) (EVar "version")) (EApp (EApp (EApp (EVar "docsPut") (EVar "uri")) (EVar "text")) (EVar "docs")))) (DoLet false false (PVar "table") (EApp (EVar "openTable") (EFieldAccess (EVar "docs2") "dcTexts"))) (DoLet false false (PVar "docs3") (EApp (EApp (EApp (EApp (EApp (EVar "publishFor") (EVar "prelude")) (EVar "table")) (EVar "uri")) (EVar "text")) (EVar "docs2"))) (DoExpr (EMatch (EApp (EApp (EVar "readersOfFile") (EVar "uri")) (EVar "docs3")) (arm (PList) () (EVar "docs3")) (arm (PVar "readers") () (EIf (EBinOp "==" (EApp (EApp (EVar "readersText") (EVar "uri")) (EFieldAccess (EVar "docs") "dcTexts")) (EApp (EVar "Some") (EVar "text"))) (EVar "docs3") (EApp (EApp (EApp (EApp (EVar "analyseReaders") (EVar "prelude")) (EVar "table")) (EVar "readers")) (EVar "docs3"))))))))
(DTypeSig false "closedDocs" (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))
(DFunDef false "closedDocs" ((PVar "uri") (PVar "docs")) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "docsRemove") (EVar "uri")) (EVar "docs"))) (DoLet false false (PTuple (PVar "shown") (PVar "closed")) (EApp (EApp (EApp (EVar "closing") (EVar "uri")) (EApp (EApp (EVar "openNamesOf") (EVar "uri")) (EVar "rest"))) (EFieldAccess (EVar "docs") "dcLedger"))) (DoLet false false (PVar "left") (ERecordUpdate (EVar "rest") ((fa "dcLedger" (EVar "closed"))))) (DoExpr (EApp (EApp (EApp (EVar "publishShown") (EVar "left")) (EVar "omEmpty")) (EVar "shown"))) (DoExpr (EVar "left"))))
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
(DTypeSig true "handleDidOpen" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))
(DFunDef false "handleDidOpen" ((PVar "prelude") (PVar "params") (PVar "docs")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))) (arm (PCon "None") () (EVar "docs")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "text"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))) (arm (PCon "None") () (EVar "docs")) (arm (PCon "Some" (PVar "text")) () (EBlock (DoLet false false (PVar "version") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "version"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "publishEdit") (EVar "prelude")) (EVar "uri")) (EVar "text")) (EVar "version")) (EVar "docs")))))))))
(DTypeSig true "handleDidChange" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))
(DFunDef false "handleDidChange" ((PVar "prelude") (PVar "params") (PVar "docs")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))) (arm (PCon "None") () (EVar "docs")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EVar "lastChangeText") (EApp (EApp (EVar "fieldOr") (ELit (LString "contentChanges"))) (EVar "params"))) (arm (PCon "None") () (EVar "docs")) (arm (PCon "Some" (PVar "text")) () (EBlock (DoLet false false (PVar "version") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "version"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "publishEdit") (EVar "prelude")) (EVar "uri")) (EVar "text")) (EVar "version")) (EVar "docs")))))))))
