# META
source_lines=80
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_navigation.mdk — the requests for the definition, the
-- references and the highlights of the name under the cursor.

import driver.interface_files.{PreludeInputs}
import json.{Json(..), jObject, jArray, get}
import support.ordmap.{omEmpty, omLookup, omInsert}
import support.source_index.{indexSource}
import tools.agent_symbols.{Site(..)}
import tools.lsp_asked.{askedOf}
import tools.lsp_documents.{Docs}
import tools.lsp_message.{writeMessage, responseMsg}
import tools.lsp_names.{
  Asked, askedPath, askedText, definitionSites, highlightSites, referenceSites
}
import tools.lsp_placement.{nameOfPath}
import tools.lsp_positions.{locToLspRange}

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
export
handleDefinition : PreludeInputs -> Json -> Json -> Docs -> <IO> Unit
handleDefinition prelude idJson params docs =
  let result = match askedOf prelude params docs
    None => JNull
    Some (asked, names) => match sitesJson names asked (definitionSites asked)
      [] => JNull
      rows => jArray rows
  writeMessage (responseMsg idJson result)

-- textDocument/references → Location[], over the whole project the document is in; the
-- library's own files are not searched.
export
handleReferences : PreludeInputs -> Json -> Json -> Docs -> <IO> Unit
handleReferences prelude idJson params docs =
  let result = match askedOf prelude params docs
    None => []
    Some (asked, names) =>
      sitesJson names asked (referenceSites (includeDeclarationOf params) asked)
  writeMessage (responseMsg idJson (jArray result))

-- textDocument/documentHighlight → DocumentHighlight[], or null off a name.
export
handleHighlight : PreludeInputs -> Json -> Json -> Docs -> <IO> Unit
handleHighlight prelude idJson params docs =
  let result = match askedOf prelude params docs
    None => JNull
    Some (asked, _) =>
      let index = map indexSource (askedText asked (askedPath asked))
      let ranges =
        filterMap
          ((Site _ loc) => andThen index (i => locToLspRange i loc))
          (highlightSites asked)
      jArray (map (range => jObject [("range", range)]) ranges)
  writeMessage (responseMsg idJson result)

-- `params.context.includeDeclaration` (LSP `ReferenceContext`). Missing
-- `context`/field, or a non-bool value, defaults to `True` (F6, locked).
includeDeclarationOf : Json -> Bool
includeDeclarationOf params = match get "context" params
  None => True
  Some ctx => match get "includeDeclaration" ctx
    Some (JBool b) => b
    _ => True
# DESUGAR
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "get" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omLookup" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Site" true))))
(DUse false (UseGroup ("tools" "lsp_asked") ((mem "askedOf" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "writeMessage" false) (mem "responseMsg" false))))
(DUse false (UseGroup ("tools" "lsp_names") ((mem "Asked" false) (mem "askedPath" false) (mem "askedText" false) (mem "definitionSites" false) (mem "highlightSites" false) (mem "referenceSites" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "nameOfPath" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "locToLspRange" false))))
(DTypeSig false "sitesJson" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Asked") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "sitesJson" ((PVar "names") (PVar "asked") (PVar "sites")) (EBlock (DoLet false false (PVar "texts") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false true (PVar "fileOf") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EUnOp "!" (EVar "texts"))) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "made") (ETuple (EApp (EApp (EVar "nameOfPath") (EVar "names")) (EVar "path")) (EApp (EApp (EVar "map") (EVar "indexSource")) (EApp (EApp (EVar "askedText") (EVar "asked")) (EVar "path"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "texts")) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (EVar "made")) (EUnOp "!" (EVar "texts"))))) (DoExpr (EVar "made"))))))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PCon "Site" (PVar "path") (PVar "loc"))) (EBlock (DoLet false false (PTuple (PVar "uri") (PVar "index")) (EApp (EVar "fileOf") (EVar "path"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "range")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "range")) (EVar "range")))))) (EApp (EApp (EVar "andThen") (EVar "index")) (ELam ((PVar "i")) (EApp (EApp (EVar "locToLspRange") (EVar "i")) (EVar "loc"))))))))) (EVar "sites")))))
(DTypeSig true "handleDefinition" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "handleDefinition" ((PVar "prelude") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EApp (EVar "askedOf") (EVar "prelude")) (EVar "params")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PTuple (PVar "asked") (PVar "names"))) () (EMatch (EApp (EApp (EApp (EVar "sitesJson") (EVar "names")) (EVar "asked")) (EApp (EVar "definitionSites") (EVar "asked"))) (arm (PList) () (EVar "JNull")) (arm (PVar "rows") () (EApp (EVar "jArray") (EVar "rows"))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
(DTypeSig true "handleReferences" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "handleReferences" ((PVar "prelude") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EApp (EVar "askedOf") (EVar "prelude")) (EVar "params")) (EVar "docs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "asked") (PVar "names"))) () (EApp (EApp (EApp (EVar "sitesJson") (EVar "names")) (EVar "asked")) (EApp (EApp (EVar "referenceSites") (EApp (EVar "includeDeclarationOf") (EVar "params"))) (EVar "asked")))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EVar "result")))))))
(DTypeSig true "handleHighlight" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "handleHighlight" ((PVar "prelude") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EApp (EVar "askedOf") (EVar "prelude")) (EVar "params")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PTuple (PVar "asked") PWild)) () (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "map") (EVar "indexSource")) (EApp (EApp (EVar "askedText") (EVar "asked")) (EApp (EVar "askedPath") (EVar "asked"))))) (DoLet false false (PVar "ranges") (EApp (EApp (EVar "filterMap") (ELam ((PCon "Site" PWild (PVar "loc"))) (EApp (EApp (EVar "andThen") (EVar "index")) (ELam ((PVar "i")) (EApp (EApp (EVar "locToLspRange") (EVar "i")) (EVar "loc")))))) (EApp (EVar "highlightSites") (EVar "asked")))) (DoExpr (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PVar "range")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EVar "range")))))) (EVar "ranges")))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
(DTypeSig false "includeDeclarationOf" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "includeDeclarationOf" ((PVar "params")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "context"))) (EVar "params")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "ctx")) () (EMatch (EApp (EApp (EVar "get") (ELit (LString "includeDeclaration"))) (EVar "ctx")) (arm (PCon "Some" (PCon "JBool" (PVar "b"))) () (EVar "b")) (arm PWild () (EVar "True"))))))
# MARK
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "get" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omLookup" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Site" true))))
(DUse false (UseGroup ("tools" "lsp_asked") ((mem "askedOf" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "writeMessage" false) (mem "responseMsg" false))))
(DUse false (UseGroup ("tools" "lsp_names") ((mem "Asked" false) (mem "askedPath" false) (mem "askedText" false) (mem "definitionSites" false) (mem "highlightSites" false) (mem "referenceSites" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "nameOfPath" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "locToLspRange" false))))
(DTypeSig false "sitesJson" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Asked") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "sitesJson" ((PVar "names") (PVar "asked") (PVar "sites")) (EBlock (DoLet false false (PVar "texts") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false true (PVar "fileOf") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EUnOp "!" (EVar "texts"))) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "made") (ETuple (EApp (EApp (EVar "nameOfPath") (EVar "names")) (EVar "path")) (EApp (EApp (EMethodRef "map") (EVar "indexSource")) (EApp (EApp (EVar "askedText") (EVar "asked")) (EVar "path"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "texts")) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (EVar "made")) (EUnOp "!" (EVar "texts"))))) (DoExpr (EVar "made"))))))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PCon "Site" (PVar "path") (PVar "loc"))) (EBlock (DoLet false false (PTuple (PVar "uri") (PVar "index")) (EApp (EVar "fileOf") (EVar "path"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "range")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "range")) (EVar "range")))))) (EApp (EApp (EMethodRef "andThen") (EMethodRef "index")) (ELam ((PVar "i")) (EApp (EApp (EVar "locToLspRange") (EVar "i")) (EVar "loc"))))))))) (EVar "sites")))))
(DTypeSig true "handleDefinition" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "handleDefinition" ((PVar "prelude") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EApp (EVar "askedOf") (EVar "prelude")) (EVar "params")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PTuple (PVar "asked") (PVar "names"))) () (EMatch (EApp (EApp (EApp (EVar "sitesJson") (EVar "names")) (EVar "asked")) (EApp (EVar "definitionSites") (EVar "asked"))) (arm (PList) () (EVar "JNull")) (arm (PVar "rows") () (EApp (EVar "jArray") (EVar "rows"))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
(DTypeSig true "handleReferences" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "handleReferences" ((PVar "prelude") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EApp (EVar "askedOf") (EVar "prelude")) (EVar "params")) (EVar "docs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "asked") (PVar "names"))) () (EApp (EApp (EApp (EVar "sitesJson") (EVar "names")) (EVar "asked")) (EApp (EApp (EVar "referenceSites") (EApp (EVar "includeDeclarationOf") (EVar "params"))) (EVar "asked")))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EVar "result")))))))
(DTypeSig true "handleHighlight" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "handleHighlight" ((PVar "prelude") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EApp (EVar "askedOf") (EVar "prelude")) (EVar "params")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PTuple (PVar "asked") PWild)) () (EBlock (DoLet false false (PVar "index") (EApp (EApp (EMethodRef "map") (EVar "indexSource")) (EApp (EApp (EVar "askedText") (EVar "asked")) (EApp (EVar "askedPath") (EVar "asked"))))) (DoLet false false (PVar "ranges") (EApp (EApp (EMethodRef "filterMap") (ELam ((PCon "Site" PWild (PVar "loc"))) (EApp (EApp (EMethodRef "andThen") (EMethodRef "index")) (ELam ((PVar "i")) (EApp (EApp (EVar "locToLspRange") (EVar "i")) (EVar "loc")))))) (EApp (EVar "highlightSites") (EVar "asked")))) (DoExpr (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PVar "range")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EVar "range")))))) (EVar "ranges")))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
(DTypeSig false "includeDeclarationOf" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "includeDeclarationOf" ((PVar "params")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "context"))) (EVar "params")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "ctx")) () (EMatch (EApp (EApp (EVar "get") (ELit (LString "includeDeclaration"))) (EVar "ctx")) (arm (PCon "Some" (PCon "JBool" (PVar "b"))) () (EVar "b")) (arm PWild () (EVar "True"))))))
