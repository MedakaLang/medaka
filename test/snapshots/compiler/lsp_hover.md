# META
source_lines=176
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_hover.mdk — `textDocument/hover`, and the type of the name at a
-- position of a source, which the MCP server asks for too.

import driver.interface_files.{PreludeInputs}
import frontend.parser.{parseWithPositionsOpt}
import json.{Json(..), jObject}
import support.display_text.{displayText}
import support.source_index.{SourceIndex, indexSource}
import support.util.{allList}
import tools.doc.{docsAbove}
import tools.doctest_code.{placedCode}
import tools.lsp_asked.{askedOf}
import tools.lsp_document_env.{hoverEnvFor}
import tools.lsp_documents.{
  Docs, emptyDocs, docsPut, docsPrepareResult, docsParsed, docsGet, readAs,
  bufferDecls, repairedSource
}
import tools.lsp_env.{
  HoverHit(..), NameSort(..), writtenNameAt, scopesOf, hoverSchemeAt,
  ppHoverScheme
}
import tools.lsp_message.{requestUri, writeMessage, responseMsg}
import tools.lsp_names.{describedAt, importedAs}
import tools.lsp_placement.{mcpDocumentKey, placementOf, selectProfileOf}
import tools.lsp_positions.{sourceCursor, sourceCursorIndexed}
import tools.syntax_queries.{jPosition}

-- A Markdown text: the name with its type, a top-level binding's or a local's, in a
-- `medaka` block, and then the documentation of its declaration.  A name with no scheme,
-- such as a type or a field, shows the source that declares it.
hoverFor : PreludeInputs ->
  String ->
  String ->
  Json ->
  Docs ->
  <IO> (Json, Docs)
hoverFor prelude uri src params docs =
  let asked = do
    cursor <- sourceCursor src params
    writtenNameAt (placedCode src) cursor
  match asked
    None => (JNull, docs)
    Some name =>
      let prepared = fst (docsPrepareResult uri docs)
      let scopes = scopesOf (docsParsed uri src prepared)
      let env = hoverEnvFor prelude uri src docs
      let typedAs spelled = do
        known <- env
        hit <- hoverSchemeAt scopes known spelled
        Some (hit, displayText (ppHoverScheme known.heTypeScope hit))
      match typedAs name
        Some (LocalHit _, shown) =>
          (jHover "\{name.wnText} : \{shown}" "", prepared)
        typed =>
          let about = map fst (askedOf prelude params prepared)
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
typeAtPoint : PreludeInputs ->
  String ->
  String ->
  Int ->
  Int ->
  <IO> Option String
typeAtPoint prelude filePath src line col =
  match typeAtPoints prelude filePath src line [col]
    [answer] => answer
    _ => None

-- `typeAtPoint` at each of `cols` on `line`, all answered from ONE env: the
-- env is built once, and only when some column is on an identifier.
typeAtPoints : PreludeInputs ->
  String ->
  String ->
  Int ->
  List Int ->
  <IO> List (Option String)
typeAtPoints prelude filePath src line cols =
  typeAtPointsWithIndex (indexSource src) prelude filePath src line cols

export
typeAtPointsWithIndex : SourceIndex ->
  PreludeInputs ->
  String ->
  String ->
  Int ->
  List Int ->
  <IO> List (Option String)
typeAtPointsWithIndex index prelude filePath src line cols =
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
    match hoverEnvFor prelude key src docs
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

-- Build the Hover { contents: MarkupContent{ kind:"markdown", value } } object.
export
handleHover : PreludeInputs -> Json -> Json -> Docs -> <IO> Docs
handleHover prelude idJson params docs =
  let (result, updated) = match requestUri params
    None => (JNull, docs)
    Some uri => match docsGet uri docs
      None => (JNull, docs)
      Some src =>
        selectProfileOf (placementOf prelude.pnStdlibDir uri)
        let text = repairedSource src
        if text == src then
          hoverFor prelude uri src params docs
        else
          let answer = readAs uri text docs (held docs2 =>
            fst (hoverFor prelude uri held params docs2))
          (answer, docs)
  writeMessage (responseMsg idJson result)
  updated
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositionsOpt" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false))))
(DUse false (UseGroup ("tools" "doc") ((mem "docsAbove" false))))
(DUse false (UseGroup ("tools" "doctest_code") ((mem "placedCode" false))))
(DUse false (UseGroup ("tools" "lsp_asked") ((mem "askedOf" false))))
(DUse false (UseGroup ("tools" "lsp_document_env") ((mem "hoverEnvFor" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" false) (mem "emptyDocs" false) (mem "docsPut" false) (mem "docsPrepareResult" false) (mem "docsParsed" false) (mem "docsGet" false) (mem "readAs" false) (mem "bufferDecls" false) (mem "repairedSource" false))))
(DUse false (UseGroup ("tools" "lsp_env") ((mem "HoverHit" true) (mem "NameSort" true) (mem "writtenNameAt" false) (mem "scopesOf" false) (mem "hoverSchemeAt" false) (mem "ppHoverScheme" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "requestUri" false) (mem "writeMessage" false) (mem "responseMsg" false))))
(DUse false (UseGroup ("tools" "lsp_names") ((mem "describedAt" false) (mem "importedAs" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "mcpDocumentKey" false) (mem "placementOf" false) (mem "selectProfileOf" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "sourceCursor" false) (mem "sourceCursorIndexed" false))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "jPosition" false))))
(DTypeSig false "hoverFor" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "Json") (TyCon "Docs")))))))))
(DFunDef false "hoverFor" ((PVar "prelude") (PVar "uri") (PVar "src") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "sourceCursor") (EVar "src")) (EVar "params"))) (ELam ((PVar "cursor")) (EApp (EApp (EVar "writtenNameAt") (EApp (EVar "placedCode") (EVar "src"))) (EVar "cursor"))))) (DoExpr (EMatch (EVar "asked") (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "name")) () (EBlock (DoLet false false (PVar "prepared") (EApp (EVar "fst") (EApp (EApp (EVar "docsPrepareResult") (EVar "uri")) (EVar "docs")))) (DoLet false false (PVar "scopes") (EApp (EVar "scopesOf") (EApp (EApp (EApp (EVar "docsParsed") (EVar "uri")) (EVar "src")) (EVar "prepared")))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "docs"))) (DoLet false true (PVar "typedAs") (ELam ((PVar "spelled")) (EApp (EApp (EVar "$core.andThen") (EVar "env")) (ELam ((PVar "known")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "hoverSchemeAt") (EVar "scopes")) (EVar "known")) (EVar "spelled"))) (ELam ((PVar "hit")) (EApp (EVar "Some") (ETuple (EVar "hit") (EApp (EVar "displayText") (EApp (EApp (EVar "ppHoverScheme") (EFieldAccess (EVar "known") "heTypeScope")) (EVar "hit"))))))))))) (DoExpr (EMatch (EApp (EVar "typedAs") (EVar "name")) (arm (PCon "Some" (PTuple (PCon "LocalHit" PWild) (PVar "shown"))) () (ETuple (EApp (EApp (EVar "jHover") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "name") "wnText"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "")))) (ELit (LString ""))) (EVar "prepared"))) (arm (PVar "typed") () (EBlock (DoLet false false (PVar "about") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EVar "askedOf") (EVar "prelude")) (EVar "params")) (EVar "prepared")))) (DoLet false false (PVar "declared") (EApp (EApp (EVar "andThen") (EVar "about")) (EApp (EVar "describedAt") (EVar "docsAbove")))) (DoLet false false (PVar "aliased") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "andThen") (EVar "about")) (EVar "importedAs"))) (ELam ((PVar "alias")) (EApp (EVar "typedAs") (ERecordUpdate (EVar "name") ((fa "wnText" (EVar "alias")))))))) (DoLet false false (PVar "unsettled") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortValue")) (EApp (EVar "isSome") (EApp (EVar "toOption") (EApp (EVar "bufferDecls") (EVar "src")))))) (DoLet false false (PVar "shown") (EMatch (ETuple (EApp (EApp (EVar "orElse") (EVar "typed")) (EVar "aliased")) (EVar "declared")) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "shown"))) PWild) () (EApp (EApp (EVar "jHover") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "name") "wnText"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "")))) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "snd")) (EVar "declared")))) (arm (PTuple (PCon "None") PWild) ((GBool (EVar "unsettled"))) (EVar "JNull")) (arm (PTuple (PCon "None") (PCon "Some" (PTuple (PVar "text") (PVar "doc")))) () (EApp (EApp (EVar "jHover") (EVar "text")) (EVar "doc"))) (arm (PTuple (PCon "None") (PCon "None")) () (EVar "JNull")))) (DoExpr (ETuple (EVar "shown") (EVar "prepared")))))))))))))
(DTypeSig false "jHover" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Json"))))
(DFunDef false "jHover" ((PVar "code") (PVar "doc")) (EBlock (DoLet false false (PVar "block") (EBinOp "++" (EBinOp "++" (ELit (LString "```medaka\n")) (EApp (EVar "$core.display") (EApp (EVar "displayText") (EVar "code")))) (ELit (LString "\n```")))) (DoLet false false (PVar "value") (EIf (EBinOp "==" (EVar "doc") (ELit (LString ""))) (EVar "block") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "block"))) (ELit (LString "\n\n"))) (EApp (EVar "$core.display") (EVar "doc"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "contents")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (ELit (LString "markdown")))) (ETuple (ELit (LString "value")) (EApp (EVar "JString") (EVar "value")))))))))))
(DTypeSig true "typeAtPoint" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "typeAtPoint" ((PVar "prelude") (PVar "filePath") (PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPoints") (EVar "prelude")) (EVar "filePath")) (EVar "src")) (EVar "line")) (EListLit (EVar "col"))) (arm (PList (PVar "answer")) () (EVar "answer")) (arm PWild () (EVar "None"))))
(DTypeSig false "typeAtPoints" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "typeAtPoints" ((PVar "prelude") (PVar "filePath") (PVar "src") (PVar "line") (PVar "cols")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPointsWithIndex") (EApp (EVar "indexSource") (EVar "src"))) (EVar "prelude")) (EVar "filePath")) (EVar "src")) (EVar "line")) (EVar "cols")))
(DTypeSig true "typeAtPointsWithIndex" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))))))))
(DFunDef false "typeAtPointsWithIndex" ((PVar "index") (PVar "prelude") (PVar "filePath") (PVar "src") (PVar "line") (PVar "cols")) (EBlock (DoLet false false (PVar "tokens") (EApp (EVar "placedCode") (EVar "src"))) (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (ELam ((PVar "col")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "position")) (EApp (EApp (EVar "jPosition") (EVar "line")) (EVar "col"))))) (EApp (EVar "sourceCursorIndexed") (EVar "index"))) (EApp (EVar "flatMap") (EApp (EVar "writtenNameAt") (EVar "tokens")))))) (EVar "cols"))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EVar "isNone")) (EVar "names")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "None"))) (EVar "cols")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "mcpDocumentKey") (EVar "filePath"))) (DoLet false false (PVar "docs") (EApp (EApp (EApp (EVar "docsPut") (EVar "key")) (EVar "src")) (EVar "emptyDocs"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "prelude")) (EVar "key")) (EVar "src")) (EVar "docs")) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam (PWild) (EVar "None"))) (EVar "cols"))) (arm (PCon "Some" (PVar "env")) () (EBlock (DoLet false false (PVar "scopes") (EApp (EVar "scopesOf") (EApp (EVar "parseWithPositionsOpt") (EVar "src")))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "flatMap") (ELam ((PVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "hit")) (EApp (EVar "displayText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "name") "wnText"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppHoverScheme") (EFieldAccess (EVar "env") "heTypeScope")) (EVar "hit")))) (ELit (LString "")))))) (EApp (EApp (EApp (EVar "hoverSchemeAt") (EVar "scopes")) (EVar "env")) (EVar "name")))))) (EVar "names"))))))))))))
(DTypeSig true "handleHover" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))
(DFunDef false "handleHover" ((PVar "prelude") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "updated")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "src")) () (EBlock (DoExpr (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri")))) (DoLet false false (PVar "text") (EApp (EVar "repairedSource") (EVar "src"))) (DoExpr (EIf (EBinOp "==" (EVar "text") (EVar "src")) (EApp (EApp (EApp (EApp (EApp (EVar "hoverFor") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "params")) (EVar "docs")) (EBlock (DoLet false false (PVar "answer") (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "text")) (EVar "docs")) (ELam ((PVar "held") (PVar "docs2")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "hoverFor") (EVar "prelude")) (EVar "uri")) (EVar "held")) (EVar "params")) (EVar "docs2")))))) (DoExpr (ETuple (EVar "answer") (EVar "docs")))))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (DoExpr (EVar "updated"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositionsOpt" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false))))
(DUse false (UseGroup ("tools" "doc") ((mem "docsAbove" false))))
(DUse false (UseGroup ("tools" "doctest_code") ((mem "placedCode" false))))
(DUse false (UseGroup ("tools" "lsp_asked") ((mem "askedOf" false))))
(DUse false (UseGroup ("tools" "lsp_document_env") ((mem "hoverEnvFor" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" false) (mem "emptyDocs" false) (mem "docsPut" false) (mem "docsPrepareResult" false) (mem "docsParsed" false) (mem "docsGet" false) (mem "readAs" false) (mem "bufferDecls" false) (mem "repairedSource" false))))
(DUse false (UseGroup ("tools" "lsp_env") ((mem "HoverHit" true) (mem "NameSort" true) (mem "writtenNameAt" false) (mem "scopesOf" false) (mem "hoverSchemeAt" false) (mem "ppHoverScheme" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "requestUri" false) (mem "writeMessage" false) (mem "responseMsg" false))))
(DUse false (UseGroup ("tools" "lsp_names") ((mem "describedAt" false) (mem "importedAs" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "mcpDocumentKey" false) (mem "placementOf" false) (mem "selectProfileOf" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "sourceCursor" false) (mem "sourceCursorIndexed" false))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "jPosition" false))))
(DTypeSig false "hoverFor" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyTuple (TyCon "Json") (TyCon "Docs")))))))))
(DFunDef false "hoverFor" ((PVar "prelude") (PVar "uri") (PVar "src") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "sourceCursor") (EVar "src")) (EVar "params"))) (ELam ((PVar "cursor")) (EApp (EApp (EVar "writtenNameAt") (EApp (EVar "placedCode") (EVar "src"))) (EVar "cursor"))))) (DoExpr (EMatch (EVar "asked") (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "name")) () (EBlock (DoLet false false (PVar "prepared") (EApp (EVar "fst") (EApp (EApp (EVar "docsPrepareResult") (EVar "uri")) (EVar "docs")))) (DoLet false false (PVar "scopes") (EApp (EVar "scopesOf") (EApp (EApp (EApp (EVar "docsParsed") (EVar "uri")) (EVar "src")) (EVar "prepared")))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "docs"))) (DoLet false true (PVar "typedAs") (ELam ((PVar "spelled")) (EApp (EApp (EVar "$core.andThen") (EVar "env")) (ELam ((PVar "known")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "hoverSchemeAt") (EVar "scopes")) (EVar "known")) (EVar "spelled"))) (ELam ((PVar "hit")) (EApp (EVar "Some") (ETuple (EVar "hit") (EApp (EVar "displayText") (EApp (EApp (EVar "ppHoverScheme") (EFieldAccess (EVar "known") "heTypeScope")) (EVar "hit"))))))))))) (DoExpr (EMatch (EApp (EVar "typedAs") (EVar "name")) (arm (PCon "Some" (PTuple (PCon "LocalHit" PWild) (PVar "shown"))) () (ETuple (EApp (EApp (EVar "jHover") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "name") "wnText"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "")))) (ELit (LString ""))) (EVar "prepared"))) (arm (PVar "typed") () (EBlock (DoLet false false (PVar "about") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EVar "askedOf") (EVar "prelude")) (EVar "params")) (EVar "prepared")))) (DoLet false false (PVar "declared") (EApp (EApp (EMethodRef "andThen") (EVar "about")) (EApp (EVar "describedAt") (EVar "docsAbove")))) (DoLet false false (PVar "aliased") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "andThen") (EVar "about")) (EVar "importedAs"))) (ELam ((PVar "alias")) (EApp (EVar "typedAs") (ERecordUpdate (EVar "name") ((fa "wnText" (EVar "alias")))))))) (DoLet false false (PVar "unsettled") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortValue")) (EApp (EVar "isSome") (EApp (EVar "toOption") (EApp (EVar "bufferDecls") (EVar "src")))))) (DoLet false false (PVar "shown") (EMatch (ETuple (EApp (EApp (EMethodRef "orElse") (EVar "typed")) (EVar "aliased")) (EVar "declared")) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "shown"))) PWild) () (EApp (EApp (EVar "jHover") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "name") "wnText"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "")))) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "snd")) (EVar "declared")))) (arm (PTuple (PCon "None") PWild) ((GBool (EVar "unsettled"))) (EVar "JNull")) (arm (PTuple (PCon "None") (PCon "Some" (PTuple (PVar "text") (PVar "doc")))) () (EApp (EApp (EVar "jHover") (EVar "text")) (EVar "doc"))) (arm (PTuple (PCon "None") (PCon "None")) () (EVar "JNull")))) (DoExpr (ETuple (EVar "shown") (EVar "prepared")))))))))))))
(DTypeSig false "jHover" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Json"))))
(DFunDef false "jHover" ((PVar "code") (PVar "doc")) (EBlock (DoLet false false (PVar "block") (EBinOp "++" (EBinOp "++" (ELit (LString "```medaka\n")) (EApp (EVar "$core.display") (EApp (EVar "displayText") (EVar "code")))) (ELit (LString "\n```")))) (DoLet false false (PVar "value") (EIf (EBinOp "==" (EVar "doc") (ELit (LString ""))) (EVar "block") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "block"))) (ELit (LString "\n\n"))) (EApp (EVar "$core.display") (EVar "doc"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "contents")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (ELit (LString "markdown")))) (ETuple (ELit (LString "value")) (EApp (EVar "JString") (EVar "value")))))))))))
(DTypeSig true "typeAtPoint" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "typeAtPoint" ((PVar "prelude") (PVar "filePath") (PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPoints") (EVar "prelude")) (EVar "filePath")) (EVar "src")) (EVar "line")) (EListLit (EVar "col"))) (arm (PList (PVar "answer")) () (EVar "answer")) (arm PWild () (EVar "None"))))
(DTypeSig false "typeAtPoints" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "typeAtPoints" ((PVar "prelude") (PVar "filePath") (PVar "src") (PVar "line") (PVar "cols")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPointsWithIndex") (EApp (EVar "indexSource") (EVar "src"))) (EVar "prelude")) (EVar "filePath")) (EVar "src")) (EVar "line")) (EVar "cols")))
(DTypeSig true "typeAtPointsWithIndex" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))))))))
(DFunDef false "typeAtPointsWithIndex" ((PVar "index") (PVar "prelude") (PVar "filePath") (PVar "src") (PVar "line") (PVar "cols")) (EBlock (DoLet false false (PVar "tokens") (EApp (EVar "placedCode") (EVar "src"))) (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (ELam ((PVar "col")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "position")) (EApp (EApp (EVar "jPosition") (EVar "line")) (EVar "col"))))) (EApp (EVar "sourceCursorIndexed") (EMethodRef "index"))) (EApp (EDictApp "flatMap") (EApp (EVar "writtenNameAt") (EVar "tokens")))))) (EVar "cols"))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EVar "isNone")) (EVar "names")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "None"))) (EVar "cols")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "mcpDocumentKey") (EVar "filePath"))) (DoLet false false (PVar "docs") (EApp (EApp (EApp (EVar "docsPut") (EVar "key")) (EVar "src")) (EVar "emptyDocs"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "prelude")) (EVar "key")) (EVar "src")) (EVar "docs")) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "None"))) (EVar "cols"))) (arm (PCon "Some" (PVar "env")) () (EBlock (DoLet false false (PVar "scopes") (EApp (EVar "scopesOf") (EApp (EVar "parseWithPositionsOpt") (EVar "src")))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EDictApp "flatMap") (ELam ((PVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "hit")) (EApp (EVar "displayText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "name") "wnText"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppHoverScheme") (EFieldAccess (EVar "env") "heTypeScope")) (EVar "hit")))) (ELit (LString "")))))) (EApp (EApp (EApp (EVar "hoverSchemeAt") (EVar "scopes")) (EVar "env")) (EVar "name")))))) (EVar "names"))))))))))))
(DTypeSig true "handleHover" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Docs")))))))
(DFunDef false "handleHover" ((PVar "prelude") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "updated")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (ETuple (EVar "JNull") (EVar "docs"))) (arm (PCon "Some" (PVar "src")) () (EBlock (DoExpr (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri")))) (DoLet false false (PVar "text") (EApp (EVar "repairedSource") (EVar "src"))) (DoExpr (EIf (EBinOp "==" (EVar "text") (EVar "src")) (EApp (EApp (EApp (EApp (EApp (EVar "hoverFor") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "params")) (EVar "docs")) (EBlock (DoLet false false (PVar "answer") (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EVar "text")) (EVar "docs")) (ELam ((PVar "held") (PVar "docs2")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "hoverFor") (EVar "prelude")) (EVar "uri")) (EVar "held")) (EVar "params")) (EVar "docs2")))))) (DoExpr (ETuple (EVar "answer") (EVar "docs")))))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result")))) (DoExpr (EVar "updated"))))
