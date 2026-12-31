# META
source_lines=145
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_inlay_hints.mdk — `textDocument/inlayHint`: the inferred type after the
-- name of each top-level binding that has no signature.

import driver.interface_files.{PreludeInputs}
import frontend.ast.{Decl(..), Loc(..), LetBind(..)}
import frontend.parser.{positionsDecls, DeclPos, declPosLine, declPosNameLoc}
import json.{Json(..), jObject, jArray}
import support.char.{isIdentChar}
import support.ordmap.{
  OrdMap, omEmpty, omLookup, omFromNames, omHasKey, omInsert
}
import support.source_index.{
  SourceIndex, indexSource, sourcePositionToOffset, offsetToUtf16Position
}
import tools.lsp_document_env.{hoverEnvFor}
import tools.lsp_documents.{Docs, docsParsed, docsGet, readAs, repairedSource}
import tools.lsp_message.{requestUri, writeMessage, responseMsg}
import tools.lsp_placement.{placementOf, selectProfileOf}
import tools.syntax_queries.{innerDecl, jPosition}
import types.publish.{PubScheme, ppPubScheme, pubSchemeIn}
import types.type_spelling.{TypeScope}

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
inlayHints : PreludeInputs -> String -> String -> Docs -> <IO> List Json
inlayHints prelude uri src docs = match hoverEnvFor prelude uri src docs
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

export
handleInlayHint : PreludeInputs -> Json -> Json -> Docs -> <IO> Unit
handleInlayHint prelude idJson params docs =
  let result = match requestUri params
    None => JNull
    Some uri => match docsGet uri docs
      None => JNull
      Some src =>
        selectProfileOf (placementOf prelude.pnStdlibDir uri)
        readAs uri (repairedSource src) docs (text held =>
          jArray (inlayHints prelude uri text held))
  writeMessage (responseMsg idJson result)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "LetBind" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "positionsDecls" false) (mem "DeclPos" false) (mem "declPosLine" false) (mem "declPosNameLoc" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false) (mem "offsetToUtf16Position" false))))
(DUse false (UseGroup ("tools" "lsp_document_env") ((mem "hoverEnvFor" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" false) (mem "docsParsed" false) (mem "docsGet" false) (mem "readAs" false) (mem "repairedSource" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "requestUri" false) (mem "writeMessage" false) (mem "responseMsg" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "placementOf" false) (mem "selectProfileOf" false))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "innerDecl" false) (mem "jPosition" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" false) (mem "ppPubScheme" false) (mem "pubSchemeIn" false))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "TypeScope" false))))
(DTypeSig false "declBindingName" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "declBindingName" ((PVar "d")) (EMatch (EApp (EVar "innerDecl") (EVar "d")) (arm (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) () (EApp (EVar "Some") (EVar "n"))) (arm (PCon "DLetGroup" PWild (PVar "binds")) () (EMatch (EVar "binds") (arm (PCons (PCon "LetBind" (PVar "n") PWild PWild PWild) PWild) () (EApp (EVar "Some") (EVar "n"))) (arm (PList) () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "signedName" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "signedName" ((PVar "d")) (EMatch (EApp (EVar "innerDecl") (EVar "d")) (arm (PCon "DTypeSig" PWild (PVar "n") PWild PWild) () (EApp (EVar "Some") (EVar "n"))) (arm PWild () (EVar "None"))))
(DTypeSig false "columnAfterName" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "columnAfterName" ((PVar "index") (PVar "arr") (PVar "line")) (EBlock (DoLet false false (PVar "len") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LInt 0)))) (ELam ((PVar "lineStart")) (ELet false (PVar "endCol") (EApp (EApp (EApp (EApp (EVar "identRunLen") (EVar "arr")) (EVar "len")) (EVar "lineStart")) (ELit (LInt 0))) (EIf (EBinOp "==" (EVar "endCol") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (EVar "endCol")))))))))
(DTypeSig false "identRunLen" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "identRunLen" ((PVar "arr") (PVar "len") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "len")) (EVar "acc") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\n"))) (EVar "acc") (EIf (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "acc") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "acc") (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "inlayHints" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json"))))))))
(DFunDef false "inlayHints" ((PVar "prelude") (PVar "uri") (PVar "src") (PVar "docs")) (EMatch (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "docs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "env")) () (EMatch (EApp (EApp (EApp (EVar "docsParsed") (EVar "uri")) (EVar "src")) (EVar "docs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlayZip") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EVar "stringToChars") (EVar "src"))) (EVar "decls")) (EApp (EVar "positionsDecls") (EVar "positions"))) (EFieldAccess (EVar "env") "heTypeScope")) (EApp (EVar "schemesByName") (EFieldAccess (EVar "env") "heSchemes"))))))))
(DTypeSig false "schemesByName" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "OrdMap") (TyCon "PubScheme"))))
(DFunDef false "schemesByName" () (EApp (EApp (EVar "fold") (ELam ((PVar "held") (PTuple (PVar "name") (PVar "scheme"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "held")) (EVar "held") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "scheme")) (EVar "held"))))) (EVar "omEmpty")))
(DTypeSig false "inlayNamePos" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "DeclPos") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "inlayNamePos" ((PVar "index") (PVar "arr") (PVar "p")) (EMatch (EApp (EVar "declPosNameLoc") (EVar "p")) (arm (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "el")) (EVar "ec"))) (ELam ((PVar "off")) (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EVar "off"))))) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "col")) (ETuple (EBinOp "-" (EApp (EVar "declPosLine") (EVar "p")) (ELit (LInt 1))) (EVar "col")))) (EApp (EApp (EApp (EVar "columnAfterName") (EVar "index")) (EVar "arr")) (EBinOp "-" (EApp (EVar "declPosLine") (EVar "p")) (ELit (LInt 1))))))))
(DTypeSig false "inlayZip" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "DeclPos")) (TyFun (TyCon "TypeScope") (TyFun (TyApp (TyCon "OrdMap") (TyCon "PubScheme")) (TyApp (TyCon "List") (TyCon "Json")))))))))
(DFunDef false "inlayZip" ((PVar "index") (PVar "arr") (PVar "decls") (PVar "poss") (PVar "scope") (PVar "env")) (ELetGroup ((lgb "signed" (clause () (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (EVar "signedName")) (EVar "decls"))) (EVar "omEmpty")))) (lgb "go" (clause ((PCons (PVar "d") (PVar "ds")) (PCons (PVar "p") (PVar "ps"))) (EMatch (EApp (EVar "declBindingName") (EVar "d")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps"))) (arm (PCon "Some" (PVar "name")) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "signed")) (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "env")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps"))) (arm (PCon "Some" (PVar "sch")) () (EMatch (EApp (EApp (EApp (EVar "inlayNamePos") (EVar "index")) (EVar "arr")) (EVar "p")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps"))) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EBinOp "::" (EApp (EApp (EApp (EVar "jInlayHint") (EVar "line")) (EVar "col")) (EBinOp "++" (EBinOp "++" (ELit (LString ": ")) (EApp (EVar "$core.display") (EApp (EVar "ppPubScheme") (EApp (EApp (EVar "pubSchemeIn") (EVar "scope")) (EVar "sch"))))) (ELit (LString "")))) (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps"))))))))))) (clause (PWild PWild) (EListLit)))) (EApp (EApp (EVar "go") (EVar "decls")) (EVar "poss"))))
(DTypeSig false "jInlayHint" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Json")))))
(DFunDef false "jInlayHint" ((PVar "line") (PVar "col") (PVar "label")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "position")) (EApp (EApp (EVar "jPosition") (EVar "line")) (EVar "col"))) (ETuple (ELit (LString "label")) (EApp (EVar "JString") (EVar "label"))) (ETuple (ELit (LString "paddingLeft")) (EApp (EVar "JBool") (EVar "True"))))))
(DTypeSig true "handleInlayHint" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "handleInlayHint" ((PVar "prelude") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "src")) () (EBlock (DoExpr (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EApp (EVar "repairedSource") (EVar "src"))) (EVar "docs")) (ELam ((PVar "text") (PVar "held")) (EApp (EVar "jArray") (EApp (EApp (EApp (EApp (EVar "inlayHints") (EVar "prelude")) (EVar "uri")) (EVar "text")) (EVar "held")))))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "LetBind" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "positionsDecls" false) (mem "DeclPos" false) (mem "declPosLine" false) (mem "declPosNameLoc" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false) (mem "offsetToUtf16Position" false))))
(DUse false (UseGroup ("tools" "lsp_document_env") ((mem "hoverEnvFor" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" false) (mem "docsParsed" false) (mem "docsGet" false) (mem "readAs" false) (mem "repairedSource" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "requestUri" false) (mem "writeMessage" false) (mem "responseMsg" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "placementOf" false) (mem "selectProfileOf" false))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "innerDecl" false) (mem "jPosition" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" false) (mem "ppPubScheme" false) (mem "pubSchemeIn" false))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "TypeScope" false))))
(DTypeSig false "declBindingName" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "declBindingName" ((PVar "d")) (EMatch (EApp (EVar "innerDecl") (EVar "d")) (arm (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) () (EApp (EVar "Some") (EVar "n"))) (arm (PCon "DLetGroup" PWild (PVar "binds")) () (EMatch (EVar "binds") (arm (PCons (PCon "LetBind" (PVar "n") PWild PWild PWild) PWild) () (EApp (EVar "Some") (EVar "n"))) (arm (PList) () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "signedName" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "signedName" ((PVar "d")) (EMatch (EApp (EVar "innerDecl") (EVar "d")) (arm (PCon "DTypeSig" PWild (PVar "n") PWild PWild) () (EApp (EVar "Some") (EVar "n"))) (arm PWild () (EVar "None"))))
(DTypeSig false "columnAfterName" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "columnAfterName" ((PVar "index") (PVar "arr") (PVar "line")) (EBlock (DoLet false false (PVar "len") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LInt 0)))) (ELam ((PVar "lineStart")) (ELet false (PVar "endCol") (EApp (EApp (EApp (EApp (EVar "identRunLen") (EVar "arr")) (EVar "len")) (EVar "lineStart")) (ELit (LInt 0))) (EIf (EBinOp "==" (EVar "endCol") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (EVar "endCol")))))))))
(DTypeSig false "identRunLen" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "identRunLen" ((PVar "arr") (PVar "len") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "len")) (EVar "acc") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\n"))) (EVar "acc") (EIf (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "acc") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "acc") (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "inlayHints" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json"))))))))
(DFunDef false "inlayHints" ((PVar "prelude") (PVar "uri") (PVar "src") (PVar "docs")) (EMatch (EApp (EApp (EApp (EApp (EVar "hoverEnvFor") (EVar "prelude")) (EVar "uri")) (EVar "src")) (EVar "docs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "env")) () (EMatch (EApp (EApp (EApp (EVar "docsParsed") (EVar "uri")) (EVar "src")) (EVar "docs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlayZip") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EVar "stringToChars") (EVar "src"))) (EVar "decls")) (EApp (EVar "positionsDecls") (EVar "positions"))) (EFieldAccess (EVar "env") "heTypeScope")) (EApp (EVar "schemesByName") (EFieldAccess (EVar "env") "heSchemes"))))))))
(DTypeSig false "schemesByName" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "OrdMap") (TyCon "PubScheme"))))
(DFunDef false "schemesByName" () (EApp (EApp (EMethodRef "fold") (ELam ((PVar "held") (PTuple (PVar "name") (PVar "scheme"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "held")) (EVar "held") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "scheme")) (EVar "held"))))) (EVar "omEmpty")))
(DTypeSig false "inlayNamePos" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "DeclPos") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "inlayNamePos" ((PVar "index") (PVar "arr") (PVar "p")) (EMatch (EApp (EVar "declPosNameLoc") (EVar "p")) (arm (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "el")) (EVar "ec"))) (ELam ((PVar "off")) (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EVar "off"))))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "col")) (ETuple (EBinOp "-" (EApp (EVar "declPosLine") (EVar "p")) (ELit (LInt 1))) (EVar "col")))) (EApp (EApp (EApp (EVar "columnAfterName") (EMethodRef "index")) (EVar "arr")) (EBinOp "-" (EApp (EVar "declPosLine") (EVar "p")) (ELit (LInt 1))))))))
(DTypeSig false "inlayZip" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "DeclPos")) (TyFun (TyCon "TypeScope") (TyFun (TyApp (TyCon "OrdMap") (TyCon "PubScheme")) (TyApp (TyCon "List") (TyCon "Json")))))))))
(DFunDef false "inlayZip" ((PVar "index") (PVar "arr") (PVar "decls") (PVar "poss") (PVar "scope") (PVar "env")) (ELetGroup ((lgb "signed" (clause () (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (EVar "signedName")) (EVar "decls"))) (EVar "omEmpty")))) (lgb "go" (clause ((PCons (PVar "d") (PVar "ds")) (PCons (PVar "p") (PVar "ps"))) (EMatch (EApp (EVar "declBindingName") (EVar "d")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps"))) (arm (PCon "Some" (PVar "name")) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "signed")) (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "env")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps"))) (arm (PCon "Some" (PVar "sch")) () (EMatch (EApp (EApp (EApp (EVar "inlayNamePos") (EMethodRef "index")) (EVar "arr")) (EVar "p")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps"))) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EBinOp "::" (EApp (EApp (EApp (EVar "jInlayHint") (EVar "line")) (EVar "col")) (EBinOp "++" (EBinOp "++" (ELit (LString ": ")) (EApp (EVar "$core.display") (EApp (EVar "ppPubScheme") (EApp (EApp (EVar "pubSchemeIn") (EVar "scope")) (EVar "sch"))))) (ELit (LString "")))) (EApp (EApp (EVar "go") (EVar "ds")) (EVar "ps"))))))))))) (clause (PWild PWild) (EListLit)))) (EApp (EApp (EVar "go") (EVar "decls")) (EVar "poss"))))
(DTypeSig false "jInlayHint" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Json")))))
(DFunDef false "jInlayHint" ((PVar "line") (PVar "col") (PVar "label")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "position")) (EApp (EApp (EVar "jPosition") (EVar "line")) (EVar "col"))) (ETuple (ELit (LString "label")) (EApp (EVar "JString") (EVar "label"))) (ETuple (ELit (LString "paddingLeft")) (EApp (EVar "JBool") (EVar "True"))))))
(DTypeSig true "handleInlayHint" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "handleInlayHint" ((PVar "prelude") (PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PVar "src")) () (EBlock (DoExpr (EApp (EVar "selectProfileOf") (EApp (EApp (EVar "placementOf") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "uri")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "readAs") (EVar "uri")) (EApp (EVar "repairedSource") (EVar "src"))) (EVar "docs")) (ELam ((PVar "text") (PVar "held")) (EApp (EVar "jArray") (EApp (EApp (EApp (EApp (EVar "inlayHints") (EVar "prelude")) (EVar "uri")) (EVar "text")) (EVar "held")))))))))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))))))
