# META
source_lines=359
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp.mdk — the language server `medaka lsp`: JSON-RPC over stdio, the
-- capabilities `initializeResultFor` lists, the handler of each request and the session
-- loop.  Every change of a document sends its whole text.
--
-- The runtime and core prelude sources are threaded in from the driver, which reads them
-- once at startup.

import driver.interface_files.{PreludeInputs}
import driver.parse_memo.{retainParsed}
import driver.parse_failures.{parseFailures}
import frontend.parse_diagnostic.{diagnosticCode, diagnosticLoc}
import frontend.parser.{ParseError}
import json.{Json(..), jObject, jArray, get, asInt, asArray}
import list.{dropWhile, head, unique}
import support.diag_codes.{codeText}
import support.ordmap.{omEmpty}
import support.source_index.{indexSource}
import tools.agent_symbols.{flushStores}
import tools.lsp_actions.{
  codeActionKinds, documentActions, kindAsked, quickFixKind
}
import tools.lsp_asked.{projectDocument}
import tools.lsp_client.{actionFor, clientOf, watchRegistration}
import tools.lsp_completion.{handleCompletion}
import tools.lsp_diagnostics.{parseDiagnosticActions, snapshotJson}
import tools.lsp_documents.{
  Docs(..), docsWithFiles, docsSnapshot, docsGet, projectCache,
  projectParseCache, retainOpenProjectSources, clearSessionSourceOwners,
  bufferDecls, docsRepaired, preparedFor
}
import tools.lsp_folding.{foldingRanges}
import tools.lsp_formatting.{handleFormatting, handleRangeFormatting}
import tools.lsp_hover.{handleHover}
import tools.lsp_imports.{importActions}
import tools.lsp_inlay_hints.{handleInlayHint}
import tools.lsp_message.{
  requestUri, logLine, writeMessage, responseMsg, errorMsg, fieldOr, fieldStr,
  methodOf, changedDocument, waitingMessages, takenBack, requestIdOf
}
import tools.lsp_navigation.{
  handleDefinition, handleReferences, handleHighlight
}
import tools.lsp_placement.{pathOfUri, documentKey}
import tools.lsp_positions.{locToLspRange}
import tools.lsp_publish.{shownTo}
import tools.lsp_rename.{handlePrepareRename, handleRename}
import tools.lsp_semantic_tokens.{semanticTokensOptions, handleSemanticTokens}
import tools.lsp_signature.{handleSignatureHelp}
import tools.lsp_symbols.{handleWorkspaceSymbol, handleDocumentSymbol}
import tools.lsp_sync.{
  handleDidClose, handleWatchedFiles, handleDidOpen, handleDidChange
}
import tools.request_id.{requestIdIn}
import tools.source_snapshot.{SourceSnapshot}

-- The `initialize` result: what the server can do and what it is.  `textDocumentSync` 1
-- is the full text at each change.  `serverVersion` is threaded in from the driver, which
-- this module sits below and cannot import.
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
  let shown = map (actionFor docs.dcClient) actions
  writeMessage (responseMsg id (jArray shown))
  left

codeActionsFor : String -> Json -> Docs -> <IO> (List Json, Docs)
codeActionsFor stdlibDir params docs = match requestUri params
  None => ([], docs)
  Some uri => match (docsGet uri docs, docsSnapshot uri docs)
    (Some text, Some snapshot) => match bufferDecls text
      Err e => (parseErrorActions params snapshot text e, docs)
      Ok _ =>
        let shown = shownTo uri (documentKey uri) docs.dcLedger
        let range = fieldOr "range" params
        let context = fieldOr "context" params
        let imports =
          if kindAsked context quickFixKind then
            importActions
              docs.dcSymbols
              (_ => fst (projectDocument stdlibDir uri text docs))
              snapshot
              shown
              range
          else
            []
        let (actions, linted) =
          documentActions
            docs.dcLint
            snapshot
            (pathOfUri uri)
            shown
            range
            context
        (imports ++ actions, { docs | dcLint = linted })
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

-- textDocument/foldingRange → FoldingRange[].
handleFoldingRange : Json -> Json -> Docs -> <IO> Unit
handleFoldingRange idJson params docs =
  let texts = do
    uri <- requestUri params
    src <- docsGet uri docs
    Some (unique (src :: toList (docsRepaired uri docs)))
  writeMessage (responseMsg idJson (option JNull foldingRanges texts))

-- One decoded message's effect on the session: the (possibly updated) Docs
-- store and a flag, True = keep looping, False = `exit` was received (stop).
public export data Step = Step Docs Bool

-- A message that holds an `id` key is a request and gets exactly one response;
-- one that holds none is a notification and gets none.
dispatch : PreludeInputs -> String -> Json -> Docs -> <IO> Step
dispatch prelude serverVersion msg docs = match (
  get "id" msg,
  methodOf msg,
)
  (Some id, _) =>
    let next = handleRequest prelude serverVersion id msg docs
    -- the answer is sent, so what it indexed can be written for the next server
    flushStores next.dcSymbols
    Step next True
  (None, Some "exit") =>
    logLine "exit (clean shutdown)"
    Step docs False
  (None, _) => Step (handleNotification prelude msg docs) True

handleNotification : PreludeInputs -> Json -> Docs -> <IO> Docs
handleNotification prelude msg docs =
  let params = fieldOr "params" msg
  match methodOf msg
    Some "initialized" =>
      if docs.dcClient.clWatches then
        writeMessage
          (jObject [
            ("jsonrpc", JString "2.0"),
            ("id", JString "medaka-watched-files"),
            ("method", JString "client/registerCapability"),
            ("params", watchRegistration),
          ])
      docs
    Some "workspace/didChangeWatchedFiles" =>
      handleWatchedFiles prelude params docs
    Some "textDocument/didOpen" => handleDidOpen prelude params docs
    Some "textDocument/didChange" => handleDidChange prelude params docs
    Some "textDocument/didClose" =>
      let updated = match fieldStr "uri" (fieldOr "textDocument" params)
        Some uri => handleDidClose prelude uri docs
        None => docs
      retainParsed projectParseCache (map snd updated.dcTexts)
      retainOpenProjectSources updated
      if isEmpty updated.dcTexts then
        clearSessionSourceOwners ()
        match updated.dcFiles
          Some receipts => receipts := omEmpty
          None => ()
      updated
    _ => docs

-- Answers the request [idJson] and returns the Docs store its handler left.  A
-- message with an `id` and no method is the client's response to a server
-- request when it carries a `result` or an `error`, and an invalid request
-- otherwise.
handleRequest : PreludeInputs -> String -> Json -> Json -> Docs -> <IO> Docs
handleRequest prelude serverVersion idJson msg docs =
  let params = fieldOr "params" msg
  match methodOf msg
    Some "initialize" =>
      writeMessage (responseMsg idJson (initializeResultFor serverVersion))
      { docs | dcClient = clientOf params }
    Some "textDocument/codeAction" =>
      handleCodeAction prelude.pnStdlibDir idJson params docs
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
      handleWorkspaceSymbol prelude.pnStdlibDir idJson params docs
      docs
    Some "textDocument/signatureHelp" =>
      handleSignatureHelp prelude idJson params docs
      docs
    Some "textDocument/documentSymbol" =>
      handleDocumentSymbol idJson params docs
    Some "textDocument/definition" =>
      handleDefinition prelude idJson params docs
      docs
    Some "textDocument/documentHighlight" =>
      handleHighlight prelude idJson params docs
      docs
    Some "textDocument/references" =>
      handleReferences prelude idJson params docs
      docs
    Some "textDocument/prepareRename" =>
      handlePrepareRename prelude idJson params docs
      docs
    Some "textDocument/rename" =>
      handleRename prelude idJson params docs
      docs
    Some "textDocument/hover" => handleHover prelude idJson params docs
    Some "textDocument/completion" =>
      handleCompletion prelude idJson params docs
      docs
    Some "textDocument/inlayHint" =>
      let prepared = preparedFor params docs
      handleInlayHint prelude idJson params prepared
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

-- Handle one message: a body that is no JSON is answered, and the session goes on.
handled : PreludeInputs ->
  String ->
  Docs ->
  (String, Result String Json) ->
  <IO> Step
handled _ _ docs (body, Err why) =
  logLine "  parse-error: \{why}"
  writeMessage (errorMsg (requestIdIn body) (-32700) why)
  Step docs True
handled prelude serverVersion docs (_, Ok msg) =
  let step = dispatch prelude serverVersion msg docs
  logLine "  handled"
  step

-- The session loop: serve messages until `exit` or the end of the input.  A text that
-- the client's messages already replace is not analysed, and a request it has taken back is
-- not worked on: under fast typing the answers would come later with each key.
serve : PreludeInputs -> String -> Docs -> <IO> Unit
serve prelude serverVersion docs0 = go docs0 []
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
      else match handled prelude serverVersion docs message
        Step _ False => ()
        Step after True => go after rest

-- Public entry point for the driver.  `serverVersion` is reported in the
-- `initialize` response's serverInfo; see `initializeResultFor`.
export
runServer : PreludeInputs -> String -> <IO> Unit
runServer prelude serverVersion =
  logLine "=== medaka-lsp session start ==="
  projectCache := []
  projectParseCache := omEmpty
  serve prelude serverVersion (docsWithFiles (Some (Ref omEmpty)))
  projectCache := []
  projectParseCache := omEmpty
  clearSessionSourceOwners ()
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "parse_memo") ((mem "retainParsed" false))))
(DUse false (UseGroup ("driver" "parse_failures") ((mem "parseFailures" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "diagnosticCode" false) (mem "diagnosticLoc" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "get" false) (mem "asInt" false) (mem "asArray" false))))
(DUse false (UseGroup ("list") ((mem "dropWhile" false) (mem "head" false) (mem "unique" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "codeText" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "flushStores" false))))
(DUse false (UseGroup ("tools" "lsp_actions") ((mem "codeActionKinds" false) (mem "documentActions" false) (mem "kindAsked" false) (mem "quickFixKind" false))))
(DUse false (UseGroup ("tools" "lsp_asked") ((mem "projectDocument" false))))
(DUse false (UseGroup ("tools" "lsp_client") ((mem "actionFor" false) (mem "clientOf" false) (mem "watchRegistration" false))))
(DUse false (UseGroup ("tools" "lsp_completion") ((mem "handleCompletion" false))))
(DUse false (UseGroup ("tools" "lsp_diagnostics") ((mem "parseDiagnosticActions" false) (mem "snapshotJson" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" true) (mem "docsWithFiles" false) (mem "docsSnapshot" false) (mem "docsGet" false) (mem "projectCache" false) (mem "projectParseCache" false) (mem "retainOpenProjectSources" false) (mem "clearSessionSourceOwners" false) (mem "bufferDecls" false) (mem "docsRepaired" false) (mem "preparedFor" false))))
(DUse false (UseGroup ("tools" "lsp_folding") ((mem "foldingRanges" false))))
(DUse false (UseGroup ("tools" "lsp_formatting") ((mem "handleFormatting" false) (mem "handleRangeFormatting" false))))
(DUse false (UseGroup ("tools" "lsp_hover") ((mem "handleHover" false))))
(DUse false (UseGroup ("tools" "lsp_imports") ((mem "importActions" false))))
(DUse false (UseGroup ("tools" "lsp_inlay_hints") ((mem "handleInlayHint" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "requestUri" false) (mem "logLine" false) (mem "writeMessage" false) (mem "responseMsg" false) (mem "errorMsg" false) (mem "fieldOr" false) (mem "fieldStr" false) (mem "methodOf" false) (mem "changedDocument" false) (mem "waitingMessages" false) (mem "takenBack" false) (mem "requestIdOf" false))))
(DUse false (UseGroup ("tools" "lsp_navigation") ((mem "handleDefinition" false) (mem "handleReferences" false) (mem "handleHighlight" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "pathOfUri" false) (mem "documentKey" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "locToLspRange" false))))
(DUse false (UseGroup ("tools" "lsp_publish") ((mem "shownTo" false))))
(DUse false (UseGroup ("tools" "lsp_rename") ((mem "handlePrepareRename" false) (mem "handleRename" false))))
(DUse false (UseGroup ("tools" "lsp_semantic_tokens") ((mem "semanticTokensOptions" false) (mem "handleSemanticTokens" false))))
(DUse false (UseGroup ("tools" "lsp_signature") ((mem "handleSignatureHelp" false))))
(DUse false (UseGroup ("tools" "lsp_symbols") ((mem "handleWorkspaceSymbol" false) (mem "handleDocumentSymbol" false))))
(DUse false (UseGroup ("tools" "lsp_sync") ((mem "handleDidClose" false) (mem "handleWatchedFiles" false) (mem "handleDidOpen" false) (mem "handleDidChange" false))))
(DUse false (UseGroup ("tools" "request_id") ((mem "requestIdIn" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SourceSnapshot" false))))
(DTypeSig false "initializeResultFor" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "initializeResultFor" ((PVar "serverVersion")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "capabilities")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "textDocumentSync")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "codeActionProvider")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "codeActionKinds")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "codeActionKinds"))))))) (ETuple (ELit (LString "documentFormattingProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "documentRangeFormattingProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "foldingRangeProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "workspaceSymbolProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "signatureHelpProvider")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "triggerCharacters")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString " "))) (EApp (EVar "JString") (ELit (LString "("))))))))) (ETuple (ELit (LString "documentSymbolProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "definitionProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "documentHighlightProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "referencesProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "renameProvider")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "prepareProvider")) (EApp (EVar "JBool") (EVar "True")))))) (ETuple (ELit (LString "hoverProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "completionProvider")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "triggerCharacters")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "."))))))))) (ETuple (ELit (LString "inlayHintProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "semanticTokensProvider")) (EVar "semanticTokensOptions"))))) (ETuple (ELit (LString "serverInfo")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (ELit (LString "medaka-lsp")))) (ETuple (ELit (LString "version")) (EApp (EVar "JString") (EVar "serverVersion")))))))))
(DTypeSig false "samePosition" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Bool"))))
(DFunDef false "samePosition" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EVar "a"))) (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EVar "b")))) (EBinOp "==" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EVar "a"))) (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EVar "b"))))) (EBinOp "/=" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EVar "a"))) (EVar "None"))) (EBinOp "/=" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EVar "a"))) (EVar "None"))))
(DTypeSig false "sameRange" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Bool"))))
(DFunDef false "sameRange" ((PVar "a") (PVar "b")) (EBinOp "&&" (EApp (EApp (EVar "samePosition") (EApp (EApp (EVar "fieldOr") (ELit (LString "start"))) (EVar "a"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "start"))) (EVar "b"))) (EApp (EApp (EVar "samePosition") (EApp (EApp (EVar "fieldOr") (ELit (LString "end"))) (EVar "a"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "end"))) (EVar "b")))))
(DTypeSig false "actionDiagnosticMatches" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Bool"))))))
(DFunDef false "actionDiagnosticMatches" ((PVar "snapshot") (PVar "code") (PVar "range") (PVar "diagnostic")) (EBlock (DoLet false false (PVar "expected") (EApp (EVar "snapshotJson") (EVar "snapshot"))) (DoLet false false (PVar "actual") (EApp (EApp (EVar "fieldOr") (ELit (LString "data"))) (EVar "diagnostic"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EVar "actual")) (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EVar "expected"))) (EBinOp "==" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "generation"))) (EVar "actual"))) (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "generation"))) (EVar "expected"))))) (EBinOp "==" (EApp (EApp (EVar "fieldOr") (ELit (LString "code"))) (EVar "diagnostic")) (EApp (EVar "JString") (EVar "code")))) (EApp (EApp (EVar "sameRange") (EApp (EApp (EVar "fieldOr") (ELit (LString "range"))) (EVar "diagnostic"))) (EVar "range"))))))
(DTypeSig false "handleCodeAction" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))
(DFunDef false "handleCodeAction" ((PVar "stdlibDir") (PVar "id") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "actions") (PVar "left")) (EApp (EApp (EApp (EVar "codeActionsFor") (EVar "stdlibDir")) (EVar "params")) (EVar "docs"))) (DoLet false false (PVar "shown") (EApp (EApp (EVar "map") (EApp (EVar "actionFor") (EFieldAccess (EVar "docs") "dcClient"))) (EVar "actions"))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "id")) (EApp (EVar "jArray") (EVar "shown"))))) (DoExpr (EVar "left"))))
(DTypeSig false "codeActionsFor" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyCon "Docs")))))))
(DFunDef false "codeActionsFor" ((PVar "stdlibDir") (PVar "params") (PVar "docs")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EListLit) (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EMatch (ETuple (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (EApp (EApp (EVar "docsSnapshot") (EVar "uri")) (EVar "docs"))) (arm (PTuple (PCon "Some" (PVar "text")) (PCon "Some" (PVar "snapshot"))) () (EMatch (EApp (EVar "bufferDecls") (EVar "text")) (arm (PCon "Err" (PVar "e")) () (ETuple (EApp (EApp (EApp (EApp (EVar "parseErrorActions") (EVar "params")) (EVar "snapshot")) (EVar "text")) (EVar "e")) (EVar "docs"))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EApp (EVar "shownTo") (EVar "uri")) (EApp (EVar "documentKey") (EVar "uri"))) (EFieldAccess (EVar "docs") "dcLedger"))) (DoLet false false (PVar "range") (EApp (EApp (EVar "fieldOr") (ELit (LString "range"))) (EVar "params"))) (DoLet false false (PVar "context") (EApp (EApp (EVar "fieldOr") (ELit (LString "context"))) (EVar "params"))) (DoLet false false (PVar "imports") (EIf (EApp (EApp (EVar "kindAsked") (EVar "context")) (EVar "quickFixKind")) (EApp (EApp (EApp (EApp (EApp (EVar "importActions") (EFieldAccess (EVar "docs") "dcSymbols")) (ELam (PWild) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EVar "projectDocument") (EVar "stdlibDir")) (EVar "uri")) (EVar "text")) (EVar "docs"))))) (EVar "snapshot")) (EVar "shown")) (EVar "range")) (EListLit))) (DoLet false false (PTuple (PVar "actions") (PVar "linted")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "documentActions") (EFieldAccess (EVar "docs") "dcLint")) (EVar "snapshot")) (EApp (EVar "pathOfUri") (EVar "uri"))) (EVar "shown")) (EVar "range")) (EVar "context"))) (DoExpr (ETuple (EBinOp "++" (EVar "imports") (EVar "actions")) (ERecordUpdate (EVar "docs") ((fa "dcLint" (EVar "linted")))))))))) (arm PWild () (ETuple (EListLit) (EVar "docs")))))))
(DTypeSig false "parseErrorActions" (TyFun (TyCon "Json") (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "parseErrorActions" ((PVar "params") (PVar "snapshot") (PVar "text") (PVar "e")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "text"))) (DoLet false false (PVar "context") (EApp (EApp (EVar "fieldOr") (ELit (LString "context"))) (EVar "params"))) (DoLet false false (PVar "diagnostics") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "fieldOr") (ELit (LString "diagnostics"))) (EVar "context")) (EVar "asArray")) (EApp (EVar "map") (EVar "toList"))) (EApp (EVar "optionOr") (EListLit)))) (DoLet false true (PVar "isNamed") (ELam ((PVar "pd")) (EBlock (DoLet false false (PVar "range") (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EVar "locToLspRange") (EVar "index")) (EApp (EVar "diagnosticLoc") (EVar "pd"))))) (DoExpr (EApp (EApp (EVar "any") (EApp (EApp (EApp (EVar "actionDiagnosticMatches") (EVar "snapshot")) (EApp (EVar "codeText") (EApp (EVar "diagnosticCode") (EVar "pd")))) (EVar "range"))) (EVar "diagnostics")))))) (DoExpr (EIf (EApp (EApp (EVar "kindAsked") (EVar "context")) (ELit (LString "quickfix"))) (EApp (EApp (EVar "parseDiagnosticActions") (EVar "snapshot")) (EApp (EApp (EVar "filter") (EVar "isNamed")) (EApp (EApp (EVar "parseFailures") (EVar "text")) (EVar "e")))) (EListLit)))))
(DTypeSig false "handleFoldingRange" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleFoldingRange" ((PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "texts") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "requestUri") (EVar "params"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "src")) (EApp (EVar "Some") (EApp (EVar "unique") (EBinOp "::" (EVar "src") (EApp (EVar "toList") (EApp (EApp (EVar "docsRepaired") (EVar "uri")) (EVar "docs"))))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "foldingRanges")) (EVar "texts")))))))
(DData Public "Step" () ((variant "Step" (ConPos (TyCon "Docs") (TyCon "Bool")))) ())
(DTypeSig false "dispatch" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Step")))))))
(DFunDef false "dispatch" ((PVar "prelude") (PVar "serverVersion") (PVar "msg") (PVar "docs")) (EMatch (ETuple (EApp (EApp (EVar "get") (ELit (LString "id"))) (EVar "msg")) (EApp (EVar "methodOf") (EVar "msg"))) (arm (PTuple (PCon "Some" (PVar "id")) PWild) () (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EApp (EVar "handleRequest") (EVar "prelude")) (EVar "serverVersion")) (EVar "id")) (EVar "msg")) (EVar "docs"))) (DoExpr (EApp (EVar "flushStores") (EFieldAccess (EVar "next") "dcSymbols"))) (DoExpr (EApp (EApp (EVar "Step") (EVar "next")) (EVar "True"))))) (arm (PTuple (PCon "None") (PCon "Some" (PLit (LString "exit")))) () (EBlock (DoExpr (EApp (EVar "logLine") (ELit (LString "exit (clean shutdown)")))) (DoExpr (EApp (EApp (EVar "Step") (EVar "docs")) (EVar "False"))))) (arm (PTuple (PCon "None") PWild) () (EApp (EApp (EVar "Step") (EApp (EApp (EApp (EVar "handleNotification") (EVar "prelude")) (EVar "msg")) (EVar "docs"))) (EVar "True")))))
(DTypeSig false "handleNotification" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))
(DFunDef false "handleNotification" ((PVar "prelude") (PVar "msg") (PVar "docs")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (DoExpr (EMatch (EApp (EVar "methodOf") (EVar "msg")) (arm (PCon "Some" (PLit (LString "initialized"))) () (EBlock (DoExpr (EIf (EFieldAccess (EFieldAccess (EVar "docs") "dcClient") "clWatches") (EApp (EVar "writeMessage") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jsonrpc")) (EApp (EVar "JString") (ELit (LString "2.0")))) (ETuple (ELit (LString "id")) (EApp (EVar "JString") (ELit (LString "medaka-watched-files")))) (ETuple (ELit (LString "method")) (EApp (EVar "JString") (ELit (LString "client/registerCapability")))) (ETuple (ELit (LString "params")) (EVar "watchRegistration"))))) (ELit LUnit))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "workspace/didChangeWatchedFiles"))) () (EApp (EApp (EApp (EVar "handleWatchedFiles") (EVar "prelude")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/didOpen"))) () (EApp (EApp (EApp (EVar "handleDidOpen") (EVar "prelude")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/didChange"))) () (EApp (EApp (EApp (EVar "handleDidChange") (EVar "prelude")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/didClose"))) () (EBlock (DoLet false false (PVar "updated") (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))) (arm (PCon "Some" (PVar "uri")) () (EApp (EApp (EApp (EVar "handleDidClose") (EVar "prelude")) (EVar "uri")) (EVar "docs"))) (arm (PCon "None") () (EVar "docs")))) (DoExpr (EApp (EApp (EVar "retainParsed") (EVar "projectParseCache")) (EApp (EApp (EVar "map") (EVar "snd")) (EFieldAccess (EVar "updated") "dcTexts")))) (DoExpr (EApp (EVar "retainOpenProjectSources") (EVar "updated"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "updated") "dcTexts")) (EBlock (DoExpr (EApp (EVar "clearSessionSourceOwners") (ELit LUnit))) (DoExpr (EMatch (EFieldAccess (EVar "updated") "dcFiles") (arm (PCon "Some" (PVar "receipts")) () (EApp (EApp (EVar "$setRef") (EVar "receipts")) (EVar "omEmpty"))) (arm (PCon "None") () (ELit LUnit))))) (ELit LUnit))) (DoExpr (EVar "updated")))) (arm PWild () (EVar "docs"))))))
(DTypeSig false "handleRequest" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "handleRequest" ((PVar "prelude") (PVar "serverVersion") (PVar "idJson") (PVar "msg") (PVar "docs")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (DoExpr (EMatch (EApp (EVar "methodOf") (EVar "msg")) (arm (PCon "Some" (PLit (LString "initialize"))) () (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "initializeResultFor") (EVar "serverVersion"))))) (DoExpr (ERecordUpdate (EVar "docs") ((fa "dcClient" (EApp (EVar "clientOf") (EVar "params")))))))) (arm (PCon "Some" (PLit (LString "textDocument/codeAction"))) () (EApp (EApp (EApp (EApp (EVar "handleCodeAction") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/formatting"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "handleFormatting") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/rangeFormatting"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "handleRangeFormatting") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/foldingRange"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "handleFoldingRange") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "workspace/symbol"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handleWorkspaceSymbol") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/signatureHelp"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handleSignatureHelp") (EVar "prelude")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/documentSymbol"))) () (EApp (EApp (EApp (EVar "handleDocumentSymbol") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/definition"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handleDefinition") (EVar "prelude")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/documentHighlight"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handleHighlight") (EVar "prelude")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/references"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handleReferences") (EVar "prelude")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/prepareRename"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handlePrepareRename") (EVar "prelude")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/rename"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handleRename") (EVar "prelude")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/hover"))) () (EApp (EApp (EApp (EApp (EVar "handleHover") (EVar "prelude")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/completion"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handleCompletion") (EVar "prelude")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/inlayHint"))) () (EBlock (DoLet false false (PVar "prepared") (EApp (EApp (EVar "preparedFor") (EVar "params")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "handleInlayHint") (EVar "prelude")) (EVar "idJson")) (EVar "params")) (EVar "prepared"))) (DoExpr (EVar "prepared")))) (arm (PCon "Some" (PLit (LString "textDocument/semanticTokens/full"))) () (EBlock (DoLet false false (PVar "prepared") (EApp (EApp (EVar "preparedFor") (EVar "params")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EVar "handleSemanticTokens") (EVar "idJson")) (EVar "params")) (EVar "prepared"))) (DoExpr (EVar "prepared")))) (arm (PCon "Some" (PLit (LString "shutdown"))) () (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PVar "meth")) () (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32601)))) (EBinOp "++" (EBinOp "++" (ELit (LString "method not found: ")) (EApp (EVar "$core.display") (EVar "meth"))) (ELit (LString "")))))) (DoExpr (EVar "docs")))) (arm (PCon "None") ((GBool (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "msg"))) (EApp (EVar "isNone") (EApp (EApp (EVar "get") (ELit (LString "error"))) (EVar "msg")))))) (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32600)))) (ELit (LString "invalid request: `method` must be a string"))))) (DoExpr (EVar "docs")))) (arm (PCon "None") () (EVar "docs"))))))
(DTypeSig false "handled" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))) (TyEffect ("IO") None (TyCon "Step")))))))
(DFunDef false "handled" (PWild PWild (PVar "docs") (PTuple (PVar "body") (PCon "Err" (PVar "why")))) (EBlock (DoExpr (EApp (EVar "logLine") (EBinOp "++" (EBinOp "++" (ELit (LString "  parse-error: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EApp (EVar "requestIdIn") (EVar "body"))) (EUnOp "-" (ELit (LInt 32700)))) (EVar "why")))) (DoExpr (EApp (EApp (EVar "Step") (EVar "docs")) (EVar "True")))))
(DFunDef false "handled" ((PVar "prelude") (PVar "serverVersion") (PVar "docs") (PTuple PWild (PCon "Ok" (PVar "msg")))) (EBlock (DoLet false false (PVar "step") (EApp (EApp (EApp (EApp (EVar "dispatch") (EVar "prelude")) (EVar "serverVersion")) (EVar "msg")) (EVar "docs"))) (DoExpr (EApp (EVar "logLine") (ELit (LString "  handled")))) (DoExpr (EVar "step"))))
(DTypeSig false "serve" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "serve" ((PVar "prelude") (PVar "serverVersion") (PVar "docs0")) (ELetGroup ((lgb "go" (clause ((PVar "docs") (PVar "queued")) (EMatch (EBinOp "++" (EVar "queued") (EApp (EVar "waitingMessages") (EApp (EVar "isEmpty") (EVar "queued")))) (arm (PList) () (ELit LUnit)) (arm (PCons (PVar "message") (PVar "rest")) () (EApp (EApp (EApp (EVar "serveOne") (EVar "docs")) (EVar "message")) (EVar "rest")))))) (lgb "serveOne" (clause ((PVar "docs") (PVar "message") (PVar "rest")) (EBlock (DoLet false false (PVar "isTakenBack") (EApp (EVar "takenBack") (EVar "rest"))) (DoLet false false (PVar "nextChange") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "dropWhile") (EBinOp "<<" (EVar "isTakenBack") (EVar "snd"))) (EVar "rest")) (EVar "head")) (EApp (EVar "map") (EVar "snd")))) (DoLet false false (PVar "changed") (EApp (EVar "changedDocument") (EApp (EVar "snd") (EVar "message")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "changed")) (EBinOp "==" (EApp (EApp (EVar "andThen") (EVar "nextChange")) (EVar "changedDocument")) (EVar "changed"))) (EBlock (DoExpr (EApp (EVar "logLine") (ELit (LString "  superseded")))) (DoExpr (EApp (EApp (EVar "go") (EVar "docs")) (EVar "rest")))) (EIf (EApp (EVar "isTakenBack") (EApp (EVar "snd") (EVar "message"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "id")) (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "id")) (EUnOp "-" (ELit (LInt 32800)))) (ELit (LString "the request was cancelled")))))) (EApp (EVar "toList") (EApp (EVar "requestIdOf") (EApp (EVar "snd") (EVar "message")))))) (DoExpr (EApp (EApp (EVar "go") (EVar "docs")) (EVar "rest")))) (EMatch (EApp (EApp (EApp (EApp (EVar "handled") (EVar "prelude")) (EVar "serverVersion")) (EVar "docs")) (EVar "message")) (arm (PCon "Step" PWild (PCon "False")) () (ELit LUnit)) (arm (PCon "Step" (PVar "after") (PCon "True")) () (EApp (EApp (EVar "go") (EVar "after")) (EVar "rest"))))))))))) (EApp (EApp (EVar "go") (EVar "docs0")) (EListLit))))
(DTypeSig true "runServer" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runServer" ((PVar "prelude") (PVar "serverVersion")) (EBlock (DoExpr (EApp (EVar "logLine") (ELit (LString "=== medaka-lsp session start ===")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectParseCache")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "serve") (EVar "prelude")) (EVar "serverVersion")) (EApp (EVar "docsWithFiles") (EApp (EVar "Some") (EApp (EVar "Ref") (EVar "omEmpty")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectParseCache")) (EVar "omEmpty"))) (DoExpr (EApp (EVar "clearSessionSourceOwners") (ELit LUnit)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "parse_memo") ((mem "retainParsed" false))))
(DUse false (UseGroup ("driver" "parse_failures") ((mem "parseFailures" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "diagnosticCode" false) (mem "diagnosticLoc" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "get" false) (mem "asInt" false) (mem "asArray" false))))
(DUse false (UseGroup ("list") ((mem "dropWhile" false) (mem "head" false) (mem "unique" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "codeText" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "flushStores" false))))
(DUse false (UseGroup ("tools" "lsp_actions") ((mem "codeActionKinds" false) (mem "documentActions" false) (mem "kindAsked" false) (mem "quickFixKind" false))))
(DUse false (UseGroup ("tools" "lsp_asked") ((mem "projectDocument" false))))
(DUse false (UseGroup ("tools" "lsp_client") ((mem "actionFor" false) (mem "clientOf" false) (mem "watchRegistration" false))))
(DUse false (UseGroup ("tools" "lsp_completion") ((mem "handleCompletion" false))))
(DUse false (UseGroup ("tools" "lsp_diagnostics") ((mem "parseDiagnosticActions" false) (mem "snapshotJson" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" true) (mem "docsWithFiles" false) (mem "docsSnapshot" false) (mem "docsGet" false) (mem "projectCache" false) (mem "projectParseCache" false) (mem "retainOpenProjectSources" false) (mem "clearSessionSourceOwners" false) (mem "bufferDecls" false) (mem "docsRepaired" false) (mem "preparedFor" false))))
(DUse false (UseGroup ("tools" "lsp_folding") ((mem "foldingRanges" false))))
(DUse false (UseGroup ("tools" "lsp_formatting") ((mem "handleFormatting" false) (mem "handleRangeFormatting" false))))
(DUse false (UseGroup ("tools" "lsp_hover") ((mem "handleHover" false))))
(DUse false (UseGroup ("tools" "lsp_imports") ((mem "importActions" false))))
(DUse false (UseGroup ("tools" "lsp_inlay_hints") ((mem "handleInlayHint" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "requestUri" false) (mem "logLine" false) (mem "writeMessage" false) (mem "responseMsg" false) (mem "errorMsg" false) (mem "fieldOr" false) (mem "fieldStr" false) (mem "methodOf" false) (mem "changedDocument" false) (mem "waitingMessages" false) (mem "takenBack" false) (mem "requestIdOf" false))))
(DUse false (UseGroup ("tools" "lsp_navigation") ((mem "handleDefinition" false) (mem "handleReferences" false) (mem "handleHighlight" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "pathOfUri" false) (mem "documentKey" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "locToLspRange" false))))
(DUse false (UseGroup ("tools" "lsp_publish") ((mem "shownTo" false))))
(DUse false (UseGroup ("tools" "lsp_rename") ((mem "handlePrepareRename" false) (mem "handleRename" false))))
(DUse false (UseGroup ("tools" "lsp_semantic_tokens") ((mem "semanticTokensOptions" false) (mem "handleSemanticTokens" false))))
(DUse false (UseGroup ("tools" "lsp_signature") ((mem "handleSignatureHelp" false))))
(DUse false (UseGroup ("tools" "lsp_symbols") ((mem "handleWorkspaceSymbol" false) (mem "handleDocumentSymbol" false))))
(DUse false (UseGroup ("tools" "lsp_sync") ((mem "handleDidClose" false) (mem "handleWatchedFiles" false) (mem "handleDidOpen" false) (mem "handleDidChange" false))))
(DUse false (UseGroup ("tools" "request_id") ((mem "requestIdIn" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SourceSnapshot" false))))
(DTypeSig false "initializeResultFor" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "initializeResultFor" ((PVar "serverVersion")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "capabilities")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "textDocumentSync")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "codeActionProvider")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "codeActionKinds")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "codeActionKinds"))))))) (ETuple (ELit (LString "documentFormattingProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "documentRangeFormattingProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "foldingRangeProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "workspaceSymbolProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "signatureHelpProvider")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "triggerCharacters")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString " "))) (EApp (EVar "JString") (ELit (LString "("))))))))) (ETuple (ELit (LString "documentSymbolProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "definitionProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "documentHighlightProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "referencesProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "renameProvider")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "prepareProvider")) (EApp (EVar "JBool") (EVar "True")))))) (ETuple (ELit (LString "hoverProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "completionProvider")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "triggerCharacters")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "."))))))))) (ETuple (ELit (LString "inlayHintProvider")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "semanticTokensProvider")) (EVar "semanticTokensOptions"))))) (ETuple (ELit (LString "serverInfo")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (ELit (LString "medaka-lsp")))) (ETuple (ELit (LString "version")) (EApp (EVar "JString") (EVar "serverVersion")))))))))
(DTypeSig false "samePosition" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Bool"))))
(DFunDef false "samePosition" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EVar "a"))) (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EVar "b")))) (EBinOp "==" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EVar "a"))) (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EVar "b"))))) (EBinOp "/=" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EVar "a"))) (EVar "None"))) (EBinOp "/=" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EVar "a"))) (EVar "None"))))
(DTypeSig false "sameRange" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Bool"))))
(DFunDef false "sameRange" ((PVar "a") (PVar "b")) (EBinOp "&&" (EApp (EApp (EVar "samePosition") (EApp (EApp (EVar "fieldOr") (ELit (LString "start"))) (EVar "a"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "start"))) (EVar "b"))) (EApp (EApp (EVar "samePosition") (EApp (EApp (EVar "fieldOr") (ELit (LString "end"))) (EVar "a"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "end"))) (EVar "b")))))
(DTypeSig false "actionDiagnosticMatches" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Bool"))))))
(DFunDef false "actionDiagnosticMatches" ((PVar "snapshot") (PVar "code") (PVar "range") (PVar "diagnostic")) (EBlock (DoLet false false (PVar "expected") (EApp (EVar "snapshotJson") (EVar "snapshot"))) (DoLet false false (PVar "actual") (EApp (EApp (EVar "fieldOr") (ELit (LString "data"))) (EVar "diagnostic"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EVar "actual")) (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EVar "expected"))) (EBinOp "==" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "generation"))) (EVar "actual"))) (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "generation"))) (EVar "expected"))))) (EBinOp "==" (EApp (EApp (EVar "fieldOr") (ELit (LString "code"))) (EVar "diagnostic")) (EApp (EVar "JString") (EVar "code")))) (EApp (EApp (EVar "sameRange") (EApp (EApp (EVar "fieldOr") (ELit (LString "range"))) (EVar "diagnostic"))) (EVar "range"))))))
(DTypeSig false "handleCodeAction" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))
(DFunDef false "handleCodeAction" ((PVar "stdlibDir") (PVar "id") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "actions") (PVar "left")) (EApp (EApp (EApp (EVar "codeActionsFor") (EVar "stdlibDir")) (EVar "params")) (EVar "docs"))) (DoLet false false (PVar "shown") (EApp (EApp (EMethodRef "map") (EApp (EVar "actionFor") (EFieldAccess (EVar "docs") "dcClient"))) (EVar "actions"))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "id")) (EApp (EVar "jArray") (EVar "shown"))))) (DoExpr (EVar "left"))))
(DTypeSig false "codeActionsFor" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyCon "Docs")))))))
(DFunDef false "codeActionsFor" ((PVar "stdlibDir") (PVar "params") (PVar "docs")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EListLit) (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EMatch (ETuple (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (EApp (EApp (EVar "docsSnapshot") (EVar "uri")) (EVar "docs"))) (arm (PTuple (PCon "Some" (PVar "text")) (PCon "Some" (PVar "snapshot"))) () (EMatch (EApp (EVar "bufferDecls") (EVar "text")) (arm (PCon "Err" (PVar "e")) () (ETuple (EApp (EApp (EApp (EApp (EVar "parseErrorActions") (EVar "params")) (EVar "snapshot")) (EVar "text")) (EVar "e")) (EVar "docs"))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EApp (EVar "shownTo") (EVar "uri")) (EApp (EVar "documentKey") (EVar "uri"))) (EFieldAccess (EVar "docs") "dcLedger"))) (DoLet false false (PVar "range") (EApp (EApp (EVar "fieldOr") (ELit (LString "range"))) (EVar "params"))) (DoLet false false (PVar "context") (EApp (EApp (EVar "fieldOr") (ELit (LString "context"))) (EVar "params"))) (DoLet false false (PVar "imports") (EIf (EApp (EApp (EVar "kindAsked") (EVar "context")) (EVar "quickFixKind")) (EApp (EApp (EApp (EApp (EApp (EVar "importActions") (EFieldAccess (EVar "docs") "dcSymbols")) (ELam (PWild) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EVar "projectDocument") (EVar "stdlibDir")) (EVar "uri")) (EVar "text")) (EVar "docs"))))) (EVar "snapshot")) (EVar "shown")) (EVar "range")) (EListLit))) (DoLet false false (PTuple (PVar "actions") (PVar "linted")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "documentActions") (EFieldAccess (EVar "docs") "dcLint")) (EVar "snapshot")) (EApp (EVar "pathOfUri") (EVar "uri"))) (EVar "shown")) (EVar "range")) (EVar "context"))) (DoExpr (ETuple (EBinOp "++" (EVar "imports") (EVar "actions")) (ERecordUpdate (EVar "docs") ((fa "dcLint" (EVar "linted")))))))))) (arm PWild () (ETuple (EListLit) (EVar "docs")))))))
(DTypeSig false "parseErrorActions" (TyFun (TyCon "Json") (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "parseErrorActions" ((PVar "params") (PVar "snapshot") (PVar "text") (PVar "e")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "text"))) (DoLet false false (PVar "context") (EApp (EApp (EVar "fieldOr") (ELit (LString "context"))) (EVar "params"))) (DoLet false false (PVar "diagnostics") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "fieldOr") (ELit (LString "diagnostics"))) (EVar "context")) (EVar "asArray")) (EApp (EMethodRef "map") (EMethodRef "toList"))) (EApp (EVar "optionOr") (EListLit)))) (DoLet false true (PVar "isNamed") (ELam ((PVar "pd")) (EBlock (DoLet false false (PVar "range") (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EVar "locToLspRange") (EMethodRef "index")) (EApp (EVar "diagnosticLoc") (EVar "pd"))))) (DoExpr (EApp (EApp (EDictApp "any") (EApp (EApp (EApp (EVar "actionDiagnosticMatches") (EVar "snapshot")) (EApp (EVar "codeText") (EApp (EVar "diagnosticCode") (EVar "pd")))) (EVar "range"))) (EVar "diagnostics")))))) (DoExpr (EIf (EApp (EApp (EVar "kindAsked") (EVar "context")) (ELit (LString "quickfix"))) (EApp (EApp (EVar "parseDiagnosticActions") (EVar "snapshot")) (EApp (EApp (EMethodRef "filter") (EVar "isNamed")) (EApp (EApp (EVar "parseFailures") (EVar "text")) (EVar "e")))) (EListLit)))))
(DTypeSig false "handleFoldingRange" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleFoldingRange" ((PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "texts") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "requestUri") (EVar "params"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))) (ELam ((PVar "src")) (EApp (EVar "Some") (EApp (EVar "unique") (EBinOp "::" (EVar "src") (EApp (EMethodRef "toList") (EApp (EApp (EVar "docsRepaired") (EVar "uri")) (EVar "docs"))))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "foldingRanges")) (EVar "texts")))))))
(DData Public "Step" () ((variant "Step" (ConPos (TyCon "Docs") (TyCon "Bool")))) ())
(DTypeSig false "dispatch" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Step")))))))
(DFunDef false "dispatch" ((PVar "prelude") (PVar "serverVersion") (PVar "msg") (PVar "docs")) (EMatch (ETuple (EApp (EApp (EVar "get") (ELit (LString "id"))) (EVar "msg")) (EApp (EVar "methodOf") (EVar "msg"))) (arm (PTuple (PCon "Some" (PVar "id")) PWild) () (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EApp (EVar "handleRequest") (EVar "prelude")) (EVar "serverVersion")) (EVar "id")) (EVar "msg")) (EVar "docs"))) (DoExpr (EApp (EVar "flushStores") (EFieldAccess (EVar "next") "dcSymbols"))) (DoExpr (EApp (EApp (EVar "Step") (EVar "next")) (EVar "True"))))) (arm (PTuple (PCon "None") (PCon "Some" (PLit (LString "exit")))) () (EBlock (DoExpr (EApp (EVar "logLine") (ELit (LString "exit (clean shutdown)")))) (DoExpr (EApp (EApp (EVar "Step") (EVar "docs")) (EVar "False"))))) (arm (PTuple (PCon "None") PWild) () (EApp (EApp (EVar "Step") (EApp (EApp (EApp (EVar "handleNotification") (EVar "prelude")) (EVar "msg")) (EVar "docs"))) (EVar "True")))))
(DTypeSig false "handleNotification" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))
(DFunDef false "handleNotification" ((PVar "prelude") (PVar "msg") (PVar "docs")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (DoExpr (EMatch (EApp (EVar "methodOf") (EVar "msg")) (arm (PCon "Some" (PLit (LString "initialized"))) () (EBlock (DoExpr (EIf (EFieldAccess (EFieldAccess (EVar "docs") "dcClient") "clWatches") (EApp (EVar "writeMessage") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jsonrpc")) (EApp (EVar "JString") (ELit (LString "2.0")))) (ETuple (ELit (LString "id")) (EApp (EVar "JString") (ELit (LString "medaka-watched-files")))) (ETuple (ELit (LString "method")) (EApp (EVar "JString") (ELit (LString "client/registerCapability")))) (ETuple (ELit (LString "params")) (EVar "watchRegistration"))))) (ELit LUnit))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "workspace/didChangeWatchedFiles"))) () (EApp (EApp (EApp (EVar "handleWatchedFiles") (EVar "prelude")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/didOpen"))) () (EApp (EApp (EApp (EVar "handleDidOpen") (EVar "prelude")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/didChange"))) () (EApp (EApp (EApp (EVar "handleDidChange") (EVar "prelude")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/didClose"))) () (EBlock (DoLet false false (PVar "updated") (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))) (arm (PCon "Some" (PVar "uri")) () (EApp (EApp (EApp (EVar "handleDidClose") (EVar "prelude")) (EVar "uri")) (EVar "docs"))) (arm (PCon "None") () (EVar "docs")))) (DoExpr (EApp (EApp (EVar "retainParsed") (EVar "projectParseCache")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EFieldAccess (EVar "updated") "dcTexts")))) (DoExpr (EApp (EVar "retainOpenProjectSources") (EVar "updated"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "updated") "dcTexts")) (EBlock (DoExpr (EApp (EVar "clearSessionSourceOwners") (ELit LUnit))) (DoExpr (EMatch (EFieldAccess (EVar "updated") "dcFiles") (arm (PCon "Some" (PVar "receipts")) () (EApp (EApp (EVar "$setRef") (EVar "receipts")) (EVar "omEmpty"))) (arm (PCon "None") () (ELit LUnit))))) (ELit LUnit))) (DoExpr (EVar "updated")))) (arm PWild () (EVar "docs"))))))
(DTypeSig false "handleRequest" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs"))))))))
(DFunDef false "handleRequest" ((PVar "prelude") (PVar "serverVersion") (PVar "idJson") (PVar "msg") (PVar "docs")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (DoExpr (EMatch (EApp (EVar "methodOf") (EVar "msg")) (arm (PCon "Some" (PLit (LString "initialize"))) () (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "initializeResultFor") (EVar "serverVersion"))))) (DoExpr (ERecordUpdate (EVar "docs") ((fa "dcClient" (EApp (EVar "clientOf") (EVar "params")))))))) (arm (PCon "Some" (PLit (LString "textDocument/codeAction"))) () (EApp (EApp (EApp (EApp (EVar "handleCodeAction") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/formatting"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "handleFormatting") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/rangeFormatting"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "handleRangeFormatting") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/foldingRange"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "handleFoldingRange") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "workspace/symbol"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handleWorkspaceSymbol") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/signatureHelp"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handleSignatureHelp") (EVar "prelude")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/documentSymbol"))) () (EApp (EApp (EApp (EVar "handleDocumentSymbol") (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/definition"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handleDefinition") (EVar "prelude")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/documentHighlight"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handleHighlight") (EVar "prelude")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/references"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handleReferences") (EVar "prelude")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/prepareRename"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handlePrepareRename") (EVar "prelude")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/rename"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handleRename") (EVar "prelude")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/hover"))) () (EApp (EApp (EApp (EApp (EVar "handleHover") (EVar "prelude")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (arm (PCon "Some" (PLit (LString "textDocument/completion"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handleCompletion") (EVar "prelude")) (EVar "idJson")) (EVar "params")) (EVar "docs"))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PLit (LString "textDocument/inlayHint"))) () (EBlock (DoLet false false (PVar "prepared") (EApp (EApp (EVar "preparedFor") (EVar "params")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "handleInlayHint") (EVar "prelude")) (EVar "idJson")) (EVar "params")) (EVar "prepared"))) (DoExpr (EVar "prepared")))) (arm (PCon "Some" (PLit (LString "textDocument/semanticTokens/full"))) () (EBlock (DoLet false false (PVar "prepared") (EApp (EApp (EVar "preparedFor") (EVar "params")) (EVar "docs"))) (DoExpr (EApp (EApp (EApp (EVar "handleSemanticTokens") (EVar "idJson")) (EVar "params")) (EVar "prepared"))) (DoExpr (EVar "prepared")))) (arm (PCon "Some" (PLit (LString "shutdown"))) () (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (DoExpr (EVar "docs")))) (arm (PCon "Some" (PVar "meth")) () (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32601)))) (EBinOp "++" (EBinOp "++" (ELit (LString "method not found: ")) (EApp (EVar "$core.display") (EVar "meth"))) (ELit (LString "")))))) (DoExpr (EVar "docs")))) (arm (PCon "None") ((GBool (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "msg"))) (EApp (EVar "isNone") (EApp (EApp (EVar "get") (ELit (LString "error"))) (EVar "msg")))))) (EBlock (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32600)))) (ELit (LString "invalid request: `method` must be a string"))))) (DoExpr (EVar "docs")))) (arm (PCon "None") () (EVar "docs"))))))
(DTypeSig false "handled" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyFun (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))) (TyEffect ("IO") None (TyCon "Step")))))))
(DFunDef false "handled" (PWild PWild (PVar "docs") (PTuple (PVar "body") (PCon "Err" (PVar "why")))) (EBlock (DoExpr (EApp (EVar "logLine") (EBinOp "++" (EBinOp "++" (ELit (LString "  parse-error: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EApp (EVar "requestIdIn") (EVar "body"))) (EUnOp "-" (ELit (LInt 32700)))) (EVar "why")))) (DoExpr (EApp (EApp (EVar "Step") (EVar "docs")) (EVar "True")))))
(DFunDef false "handled" ((PVar "prelude") (PVar "serverVersion") (PVar "docs") (PTuple PWild (PCon "Ok" (PVar "msg")))) (EBlock (DoLet false false (PVar "step") (EApp (EApp (EApp (EApp (EVar "dispatch") (EVar "prelude")) (EVar "serverVersion")) (EVar "msg")) (EVar "docs"))) (DoExpr (EApp (EVar "logLine") (ELit (LString "  handled")))) (DoExpr (EVar "step"))))
(DTypeSig false "serve" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "serve" ((PVar "prelude") (PVar "serverVersion") (PVar "docs0")) (ELetGroup ((lgb "go" (clause ((PVar "docs") (PVar "queued")) (EMatch (EBinOp "++" (EVar "queued") (EApp (EVar "waitingMessages") (EApp (EMethodRef "isEmpty") (EVar "queued")))) (arm (PList) () (ELit LUnit)) (arm (PCons (PVar "message") (PVar "rest")) () (EApp (EApp (EApp (EVar "serveOne") (EVar "docs")) (EVar "message")) (EVar "rest")))))) (lgb "serveOne" (clause ((PVar "docs") (PVar "message") (PVar "rest")) (EBlock (DoLet false false (PVar "isTakenBack") (EApp (EVar "takenBack") (EVar "rest"))) (DoLet false false (PVar "nextChange") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "dropWhile") (EBinOp "<<" (EVar "isTakenBack") (EVar "snd"))) (EVar "rest")) (EVar "head")) (EApp (EMethodRef "map") (EVar "snd")))) (DoLet false false (PVar "changed") (EApp (EVar "changedDocument") (EApp (EVar "snd") (EVar "message")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "changed")) (EBinOp "==" (EApp (EApp (EMethodRef "andThen") (EVar "nextChange")) (EVar "changedDocument")) (EVar "changed"))) (EBlock (DoExpr (EApp (EVar "logLine") (ELit (LString "  superseded")))) (DoExpr (EApp (EApp (EVar "go") (EVar "docs")) (EVar "rest")))) (EIf (EApp (EVar "isTakenBack") (EApp (EVar "snd") (EVar "message"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "id")) (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "id")) (EUnOp "-" (ELit (LInt 32800)))) (ELit (LString "the request was cancelled")))))) (EApp (EMethodRef "toList") (EApp (EVar "requestIdOf") (EApp (EVar "snd") (EVar "message")))))) (DoExpr (EApp (EApp (EVar "go") (EVar "docs")) (EVar "rest")))) (EMatch (EApp (EApp (EApp (EApp (EVar "handled") (EVar "prelude")) (EVar "serverVersion")) (EVar "docs")) (EVar "message")) (arm (PCon "Step" PWild (PCon "False")) () (ELit LUnit)) (arm (PCon "Step" (PVar "after") (PCon "True")) () (EApp (EApp (EVar "go") (EVar "after")) (EVar "rest"))))))))))) (EApp (EApp (EVar "go") (EVar "docs0")) (EListLit))))
(DTypeSig true "runServer" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runServer" ((PVar "prelude") (PVar "serverVersion")) (EBlock (DoExpr (EApp (EVar "logLine") (ELit (LString "=== medaka-lsp session start ===")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectParseCache")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "serve") (EVar "prelude")) (EVar "serverVersion")) (EApp (EVar "docsWithFiles") (EApp (EVar "Some") (EApp (EVar "Ref") (EVar "omEmpty")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectCache")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "projectParseCache")) (EVar "omEmpty"))) (DoExpr (EApp (EVar "clearSessionSourceOwners") (ELit LUnit)))))
