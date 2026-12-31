# META
source_lines=150
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_asked.mdk — the name under a request's cursor, asked of the project
-- its document is in, with the texts the editor has open.

import driver.interface_files.{PreludeInputs}
import driver.search_roots.{projectDirOf}
import json.{Json, asInt}
import list.{head, zip, uniqueOn}
import tools.lint_scope.{bindersNamed}
import tools.lsp_document_env.{hoverEnvFor}
import tools.lsp_documents.{Docs, docsGet, readAs, docsRepaired}
import tools.lsp_env.{
  HoverHit(..), binderScheme, recordTypeOf, recordOf, scopesOfSource
}
import tools.lsp_message.{requestUri, fieldOr}
import tools.lsp_names.{
  Asked, ProjectDocument(..), askedAt, RecordType, undecidedReads, withReads
}
import tools.lsp_placement.{
  Placement(..), placementOf, ledgerKey, openTable, ownFirst
}
import tools.receivers.{withReceivers}

-- The document [params] names, for an answer about the name under its cursor: the
-- project it is in with the texts the editor has open.  A document that names no file
-- is in a project of its own, over the library.
export
askedOf : PreludeInputs ->
  Json ->
  Docs ->
  <IO> Option (Asked, List (String, String))
askedOf prelude params docs = do
  uri <- requestUri params
  src <- docsGet uri docs
  let (document, names) = projectDocument prelude.pnStdlibDir uri src docs
  asked <- askedIn prelude uri document params docs
  Some (asked, names)

export
askedIn : PreludeInputs ->
  String ->
  ProjectDocument ->
  Json ->
  Docs ->
  <IO> Option Asked
askedIn prelude uri document params docs = do
  (line, col) <- lspCursor params
  asked <- askedAt docs.dcSymbols document line col
  Some (withReadType prelude uri docs asked)

-- [asked] with the types of the records that the field it is about is read from in the
-- document, where the name may be several fields and the type is known.
withReadType : PreludeInputs -> String -> Docs -> Asked -> <IO> Asked
withReadType prelude uri docs asked = match (
  undecidedReads asked,
  docsRepaired uri docs,
)
  (reads@(_ :: _), Some text) =>
    let env =
      readAs uri text docs (held docs2 => hoverEnvFor prelude uri held docs2)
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
        let records = boundRecords prelude uri docs bound (map snd names)
        filterMap
          (((loc, _), (_, record)) => map (r => (loc, r)) record)
          (zip names records)
    withReads (filterMap typed reads ++ received) asked
  _ => asked

-- The record type of the value each of [names] is bound to in [text], a text of the
-- document [uri] that `withReceivers` made.
export
boundRecords : PreludeInputs ->
  String ->
  Docs ->
  String ->
  List String ->
  <IO> List (String, Option RecordType)
boundRecords prelude uri docs text names = readAs uri text docs (held docs2 =>
  let env = hoverEnvFor prelude uri held docs2
  let scopes = scopesOfSource text
  let record name = do
    known <- env
    binder <- head (flatMap (seen => bindersNamed seen name) (toList scopes))
    scheme <- binderScheme binder known.heLocals
    recordOf (LocalHit scheme)
  map (name => (name, record name)) names)

-- The document [uri] with the text [src] in its project, and the uri of each file
-- that is open.
export
projectDocument : String ->
  String ->
  String ->
  Docs ->
  <IO> (ProjectDocument, List (String, String))
projectDocument = projectDocumentOf docsRepaired

-- `projectDocument` with the text of each open file as [textIn] gives it.
export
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
  let names = ownFirst uri (openTable docs.dcTexts)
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
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "projectDirOf" false))))
(DUse false (UseGroup ("json") ((mem "Json" false) (mem "asInt" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "zip" false) (mem "uniqueOn" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "bindersNamed" false))))
(DUse false (UseGroup ("tools" "lsp_document_env") ((mem "hoverEnvFor" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" false) (mem "docsGet" false) (mem "readAs" false) (mem "docsRepaired" false))))
(DUse false (UseGroup ("tools" "lsp_env") ((mem "HoverHit" true) (mem "binderScheme" false) (mem "recordTypeOf" false) (mem "recordOf" false) (mem "scopesOfSource" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "requestUri" false) (mem "fieldOr" false))))
(DUse false (UseGroup ("tools" "lsp_names") ((mem "Asked" false) (mem "ProjectDocument" true) (mem "askedAt" false) (mem "RecordType" false) (mem "undecidedReads" false) (mem "withReads" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "Placement" true) (mem "placementOf" false) (mem "ledgerKey" false) (mem "openTable" false) (mem "ownFirst" false))))
(DUse false (UseGroup ("tools" "receivers") ((mem "withReceivers" false))))
(DTypeSig true "askedOf" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "Asked") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))))
(DFunDef false "askedOf" ((PVar "prelude") (PVar "params") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "requestUri") (EVar "params"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "src")) (ELet false (PTuple (PVar "document") (PVar "names")) (EApp (EApp (EApp (EApp (EVar "projectDocument") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "askedIn") (EVar "prelude")) (EVar "uri")) (EVar "document")) (EVar "params")) (EVar "docs"))) (ELam ((PVar "asked")) (EApp (EVar "Some") (ETuple (EVar "asked") (EVar "names")))))))))))
(DTypeSig true "askedIn" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "ProjectDocument") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Asked")))))))))
(DFunDef false "askedIn" ((PVar "prelude") (PVar "uri") (PVar "document") (PVar "params") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "lspCursor") (EVar "params"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "line") (PVar "col")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "askedAt") (EFieldAccess (EVar "docs") "dcSymbols")) (EVar "document")) (EVar "line")) (EVar "col"))) (ELam ((PVar "asked")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "withReadType") (EVar "prelude")) (EVar "uri")) (EVar "docs")) (EVar "asked"))))))))))
(DTypeSig false "withReadType" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyCon "Asked") (TyEffect ("IO") None (TyCon "Asked")))))))
(DFunDef false "withReadType" ((PVar "prelude") (PVar "uri") (PVar "docs") (PVar "asked")) (EMatch (ETuple (EApp (EVar "undecidedReads") (EVar "asked")) (EApp (EApp (EVar "docsRepaired") (EVar "uri")) (EVar "docs"))) (arm (PTuple (PAs "reads" (PCons PWild PWild)) (PCon "Some" (PVar "text"))) () (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "text")) (EVar "docs")) (ELam ((PVar "held") (PVar "docs2")) (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "prelude")) (EVar "uri")) (EVar "held")) (EVar "docs2"))))) (DoLet false false (PVar "scopes") (EApp (EVar "scopesOfSource") (EVar "text"))) (DoLet false true (PVar "typed") (ELam ((PTuple (PVar "loc") (PVar "value"))) (EApp (EApp (EVar "$core.andThen") (EVar "value")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EVar "env")) (ELam ((PVar "known")) (EApp (EApp (EVar "map") (ELam ((PVar "record")) (ETuple (EVar "loc") (EVar "record")))) (EApp (EApp (EApp (EVar "recordTypeOf") (EVar "scopes")) (EVar "known")) (EVar "name"))))))))) (DoLet false false (PVar "expressions") (EBinOp "|>" (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "value"))) (EApp (EVar "isNone") (EVar "value")))) (EVar "reads")) (EApp (EVar "map") (EVar "fst")))) (DoLet false false (PVar "received") (EMatch (EVar "expressions") (arm (PList) () (EListLit)) (arm (PVar "places") () (EBlock (DoLet false false (PTuple (PVar "bound") (PVar "names")) (EApp (EApp (EVar "withReceivers") (EVar "text")) (EVar "places"))) (DoLet false false (PVar "records") (EApp (EApp (EApp (EApp (EApp (EVar "boundRecords") (EVar "prelude")) (EVar "uri")) (EVar "docs")) (EVar "bound")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "names")))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PTuple (PVar "loc") PWild) (PTuple PWild (PVar "record")))) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (EVar "loc") (EVar "r")))) (EVar "record")))) (EApp (EApp (EVar "zip") (EVar "names")) (EVar "records")))))))) (DoExpr (EApp (EApp (EVar "withReads") (EBinOp "++" (EApp (EApp (EVar "filterMap") (EVar "typed")) (EVar "reads")) (EVar "received"))) (EVar "asked"))))) (arm PWild () (EVar "asked"))))
(DTypeSig true "boundRecords" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "RecordType")))))))))))
(DFunDef false "boundRecords" ((PVar "prelude") (PVar "uri") (PVar "docs") (PVar "text") (PVar "names")) (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "text")) (EVar "docs")) (ELam ((PVar "held") (PVar "docs2")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "prelude")) (EVar "uri")) (EVar "held")) (EVar "docs2"))) (DoLet false false (PVar "scopes") (EApp (EVar "scopesOfSource") (EVar "text"))) (DoLet false true (PVar "record") (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EVar "env")) (ELam ((PVar "known")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EApp (EApp (EVar "flatMap") (ELam ((PVar "seen")) (EApp (EApp (EVar "bindersNamed") (EVar "seen")) (EVar "name")))) (EApp (EVar "toList") (EVar "scopes"))))) (ELam ((PVar "binder")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "binderScheme") (EVar "binder")) (EFieldAccess (EVar "known") "heLocals"))) (ELam ((PVar "scheme")) (EApp (EVar "recordOf") (EApp (EVar "LocalHit") (EVar "scheme"))))))))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EApp (EVar "record") (EVar "name"))))) (EVar "names")))))))
(DTypeSig true "projectDocument" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "ProjectDocument") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))))
(DFunDef false "projectDocument" () (EApp (EVar "projectDocumentOf") (EVar "docsRepaired")))
(DTypeSig true "projectDocumentOf" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "ProjectDocument") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))))
(DFunDef false "projectDocumentOf" ((PVar "textIn") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "root") (PVar "file")) (EMatch (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")) (arm (PCon "OnDisk" (PVar "path") (PVar "derived")) () (ETuple (EApp (EVar "projectDirOf") (EVar "derived")) (EApp (EVar "ledgerKey") (EVar "path")))) (arm (PCon "NoFile" PWild) () (ETuple (EVar "unplacedRoot") (EVar "unplacedFile"))))) (DoLet false false (PVar "names") (EApp (EApp (EVar "ownFirst") (EVar "uri")) (EApp (EVar "openTable") (EFieldAccess (EVar "docs") "dcTexts")))) (DoLet false false (PVar "buffers") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "key") (PVar "name"))) (EApp (EApp (EVar "map") (ELam ((PVar "text")) (ETuple (EIf (EBinOp "==" (EVar "name") (EVar "uri")) (EVar "file") (EVar "key")) (EVar "text")))) (EApp (EApp (EVar "textIn") (EVar "name")) (EVar "docs"))))) (EApp (EApp (EVar "uniqueOn") (EVar "fst")) (EVar "names")))) (DoLet false false (PVar "document") (ERecordCreate "ProjectDocument" ((fa "prStdlib" (EVar "stdlibDir")) (fa "prRoot" (EVar "root")) (fa "prFile" (EVar "file")) (fa "prText" (EVar "src")) (fa "prBuffers" (EVar "buffers"))))) (DoExpr (ETuple (EVar "document") (EBinOp "::" (ETuple (EVar "file") (EVar "uri")) (EVar "names"))))))
(DTypeSig false "unplacedRoot" (TyCon "String"))
(DFunDef false "unplacedRoot" () (ELit (LString "untitled:")))
(DTypeSig false "unplacedFile" (TyCon "String"))
(DFunDef false "unplacedFile" () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "unplacedRoot"))) (ELit (LString "/buffer.mdk"))))
(DTypeSig false "lspCursor" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lspCursor" ((PVar "params")) (EBlock (DoLet false false (PVar "position") (EApp (EApp (EVar "fieldOr") (ELit (LString "position"))) (EVar "params"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EVar "position")))) (ELam ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EVar "position")))) (ELam ((PVar "col")) (EApp (EVar "Some") (ETuple (EVar "line") (EVar "col"))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "projectDirOf" false))))
(DUse false (UseGroup ("json") ((mem "Json" false) (mem "asInt" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "zip" false) (mem "uniqueOn" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "bindersNamed" false))))
(DUse false (UseGroup ("tools" "lsp_document_env") ((mem "hoverEnvFor" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" false) (mem "docsGet" false) (mem "readAs" false) (mem "docsRepaired" false))))
(DUse false (UseGroup ("tools" "lsp_env") ((mem "HoverHit" true) (mem "binderScheme" false) (mem "recordTypeOf" false) (mem "recordOf" false) (mem "scopesOfSource" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "requestUri" false) (mem "fieldOr" false))))
(DUse false (UseGroup ("tools" "lsp_names") ((mem "Asked" false) (mem "ProjectDocument" true) (mem "askedAt" false) (mem "RecordType" false) (mem "undecidedReads" false) (mem "withReads" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "Placement" true) (mem "placementOf" false) (mem "ledgerKey" false) (mem "openTable" false) (mem "ownFirst" false))))
(DUse false (UseGroup ("tools" "receivers") ((mem "withReceivers" false))))
(DTypeSig true "askedOf" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "Asked") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))))
(DFunDef false "askedOf" ((PVar "prelude") (PVar "params") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "requestUri") (EVar "params"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "src")) (ELet false (PTuple (PVar "document") (PVar "names")) (EApp (EApp (EApp (EApp (EVar "projectDocument") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri")) (EVar "src")) (EVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "askedIn") (EVar "prelude")) (EVar "uri")) (EVar "document")) (EVar "params")) (EVar "docs"))) (ELam ((PVar "asked")) (EApp (EVar "Some") (ETuple (EVar "asked") (EVar "names")))))))))))
(DTypeSig true "askedIn" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "ProjectDocument") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Asked")))))))))
(DFunDef false "askedIn" ((PVar "prelude") (PVar "uri") (PVar "document") (PVar "params") (PVar "docs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "lspCursor") (EVar "params"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "line") (PVar "col")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "askedAt") (EFieldAccess (EVar "docs") "dcSymbols")) (EVar "document")) (EVar "line")) (EVar "col"))) (ELam ((PVar "asked")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "withReadType") (EVar "prelude")) (EVar "uri")) (EVar "docs")) (EVar "asked"))))))))))
(DTypeSig false "withReadType" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyCon "Asked") (TyEffect ("IO") None (TyCon "Asked")))))))
(DFunDef false "withReadType" ((PVar "prelude") (PVar "uri") (PVar "docs") (PVar "asked")) (EMatch (ETuple (EApp (EVar "undecidedReads") (EVar "asked")) (EApp (EApp (EVar "docsRepaired") (EVar "uri")) (EVar "docs"))) (arm (PTuple (PAs "reads" (PCons PWild PWild)) (PCon "Some" (PVar "text"))) () (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "text")) (EVar "docs")) (ELam ((PVar "held") (PVar "docs2")) (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "prelude")) (EVar "uri")) (EVar "held")) (EVar "docs2"))))) (DoLet false false (PVar "scopes") (EApp (EVar "scopesOfSource") (EVar "text"))) (DoLet false true (PVar "typed") (ELam ((PTuple (PVar "loc") (PVar "value"))) (EApp (EApp (EVar "$core.andThen") (EVar "value")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EVar "env")) (ELam ((PVar "known")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "record")) (ETuple (EVar "loc") (EVar "record")))) (EApp (EApp (EApp (EVar "recordTypeOf") (EVar "scopes")) (EVar "known")) (EVar "name"))))))))) (DoLet false false (PVar "expressions") (EBinOp "|>" (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "value"))) (EApp (EVar "isNone") (EVar "value")))) (EVar "reads")) (EApp (EMethodRef "map") (EVar "fst")))) (DoLet false false (PVar "received") (EMatch (EVar "expressions") (arm (PList) () (EListLit)) (arm (PVar "places") () (EBlock (DoLet false false (PTuple (PVar "bound") (PVar "names")) (EApp (EApp (EVar "withReceivers") (EVar "text")) (EVar "places"))) (DoLet false false (PVar "records") (EApp (EApp (EApp (EApp (EApp (EVar "boundRecords") (EVar "prelude")) (EVar "uri")) (EVar "docs")) (EVar "bound")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "names")))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PTuple (PVar "loc") PWild) (PTuple PWild (PVar "record")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (EVar "loc") (EVar "r")))) (EVar "record")))) (EApp (EApp (EVar "zip") (EVar "names")) (EVar "records")))))))) (DoExpr (EApp (EApp (EVar "withReads") (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (EVar "typed")) (EVar "reads")) (EVar "received"))) (EVar "asked"))))) (arm PWild () (EVar "asked"))))
(DTypeSig true "boundRecords" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "RecordType")))))))))))
(DFunDef false "boundRecords" ((PVar "prelude") (PVar "uri") (PVar "docs") (PVar "text") (PVar "names")) (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "text")) (EVar "docs")) (ELam ((PVar "held") (PVar "docs2")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "prelude")) (EVar "uri")) (EVar "held")) (EVar "docs2"))) (DoLet false false (PVar "scopes") (EApp (EVar "scopesOfSource") (EVar "text"))) (DoLet false true (PVar "record") (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EVar "env")) (ELam ((PVar "known")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "seen")) (EApp (EApp (EVar "bindersNamed") (EVar "seen")) (EVar "name")))) (EApp (EMethodRef "toList") (EVar "scopes"))))) (ELam ((PVar "binder")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "binderScheme") (EVar "binder")) (EFieldAccess (EVar "known") "heLocals"))) (ELam ((PVar "scheme")) (EApp (EVar "recordOf") (EApp (EVar "LocalHit") (EVar "scheme"))))))))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EApp (EVar "record") (EVar "name"))))) (EVar "names")))))))
(DTypeSig true "projectDocument" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "ProjectDocument") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))))
(DFunDef false "projectDocument" () (EApp (EVar "projectDocumentOf") (EVar "docsRepaired")))
(DTypeSig true "projectDocumentOf" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "ProjectDocument") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))))
(DFunDef false "projectDocumentOf" ((PVar "textIn") (PVar "stdlibDir") (PVar "uri") (PVar "src") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "root") (PVar "file")) (EMatch (EApp (EApp (EVar "placementOf") (EVar "stdlibDir")) (EVar "uri")) (arm (PCon "OnDisk" (PVar "path") (PVar "derived")) () (ETuple (EApp (EVar "projectDirOf") (EVar "derived")) (EApp (EVar "ledgerKey") (EVar "path")))) (arm (PCon "NoFile" PWild) () (ETuple (EVar "unplacedRoot") (EVar "unplacedFile"))))) (DoLet false false (PVar "names") (EApp (EApp (EVar "ownFirst") (EVar "uri")) (EApp (EVar "openTable") (EFieldAccess (EVar "docs") "dcTexts")))) (DoLet false false (PVar "buffers") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "key") (PVar "name"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "text")) (ETuple (EIf (EBinOp "==" (EVar "name") (EVar "uri")) (EVar "file") (EVar "key")) (EVar "text")))) (EApp (EApp (EVar "textIn") (EVar "name")) (EVar "docs"))))) (EApp (EApp (EVar "uniqueOn") (EVar "fst")) (EVar "names")))) (DoLet false false (PVar "document") (ERecordCreate "ProjectDocument" ((fa "prStdlib" (EVar "stdlibDir")) (fa "prRoot" (EVar "root")) (fa "prFile" (EVar "file")) (fa "prText" (EVar "src")) (fa "prBuffers" (EVar "buffers"))))) (DoExpr (ETuple (EVar "document") (EBinOp "::" (ETuple (EVar "file") (EVar "uri")) (EVar "names"))))))
(DTypeSig false "unplacedRoot" (TyCon "String"))
(DFunDef false "unplacedRoot" () (ELit (LString "untitled:")))
(DTypeSig false "unplacedFile" (TyCon "String"))
(DFunDef false "unplacedFile" () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "unplacedRoot"))) (ELit (LString "/buffer.mdk"))))
(DTypeSig false "lspCursor" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lspCursor" ((PVar "params")) (EBlock (DoLet false false (PVar "position") (EApp (EApp (EVar "fieldOr") (ELit (LString "position"))) (EVar "params"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EVar "position")))) (ELam ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EVar "position")))) (ELam ((PVar "col")) (EApp (EVar "Some") (ETuple (EVar "line") (EVar "col"))))))))))
