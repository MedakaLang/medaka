# META
source_lines=101
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_formatting.mdk — `textDocument/formatting` and
-- `textDocument/rangeFormatting`: the formatter's result as edits of the document.

import frontend.lexer.{tokenizeWithOffsetPairs}
import json.{Json(..), jObject, jArray, asInt}
import support.pinned_paths.{pinnedRefusal}
import support.source_index.{indexSource, offsetToUtf16Position}
import tools.fmt.{formatSourceChecked}
import tools.format_range.{rangeEdits}
import tools.lsp_documents.{Docs, docsGet}
import tools.lsp_message.{
  requestUri, writeMessage, responseMsg, errorMsg, fieldOr
}
import tools.lsp_placement.{pathOfUri}
import tools.source_edits.{Replacement(..)}
import tools.syntax_queries.{jPosition, jRange}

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

-- textDocument/formatting → TextEdit[] (or [] when already formatted).
-- A byte-pinned file is answered with an error instead of edits, because the
-- client applies the edits on save; a document that needs no edit is never
-- refused.
export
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
export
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
              ((Replacement from to new) => jObject [
                ("range", jObject [("start", place from), ("end", place to)]),
                ("newText", JString new),
              ])
              found)))

-- The refusal for a document whose local file is byte-pinned.  A path that is
-- not on disk yet cannot be listed, so it is not consulted.
pinnedFormatRefusal : String -> <IO> Option String
pinnedFormatRefusal uri = match pathOfUri uri
  Some path if fileExists path => pinnedRefusal path
  _ => None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "asInt" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false) (mem "offsetToUtf16Position" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false))))
(DUse false (UseGroup ("tools" "format_range") ((mem "rangeEdits" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" false) (mem "docsGet" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "requestUri" false) (mem "writeMessage" false) (mem "responseMsg" false) (mem "errorMsg" false) (mem "fieldOr" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "pathOfUri" false))))
(DUse false (UseGroup ("tools" "source_edits") ((mem "Replacement" true))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "jPosition" false) (mem "jRange" false))))
(DTypeSig false "fullDocRangeFmt" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "fullDocRangeFmt" ((PVar "src")) (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EVar "stringLength") (EVar "src"))) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EApp (EApp (EApp (EApp (EVar "jRange") (ELit (LInt 0))) (ELit (LInt 0))) (EVar "line")) (EVar "col"))) (arm (PCon "None") () (EVar "JNull"))))
(DTypeSig false "formattingEdits" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "formattingEdits" ((PVar "src")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "formatted")) () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (EListLit) (EListLit (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EVar "fullDocRangeFmt") (EVar "src"))) (ETuple (ELit (LString "newText")) (EApp (EVar "JString") (EVar "formatted"))))))))))))
(DTypeSig true "handleFormatting" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleFormatting" ((PVar "idJson") (PVar "params") (PVar "docs")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (arm (PCon "Some" (PVar "src")) () (EMatch (EApp (EVar "formattingEdits") (EVar "src")) (arm (PList) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EListLit))))) (arm (PVar "edits") () (EMatch (EApp (EVar "pinnedFormatRefusal") (EVar "uri")) (arm (PCon "Some" (PVar "refusal")) () (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32803)))) (EVar "refusal")))) (arm (PCon "None") () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EVar "edits")))))))))))))
(DTypeSig true "handleRangeFormatting" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleRangeFormatting" ((PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "edits") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "andThen") (EApp (EVar "requestUri") (EVar "params"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))))) (ELam ((PVar "src")) (ELet false (PVar "range") (EApp (EApp (EVar "fieldOr") (ELit (LString "range"))) (EVar "params")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "start"))) (EVar "range"))))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "end"))) (EVar "range"))))) (ELam ((PVar "last'")) (ELet false (PVar "isBefore") (EBinOp "==" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "end"))) (EVar "range")))) (EApp (EVar "Some") (ELit (LInt 0)))) (ELet false (PVar "end") (EIf (EBinOp "&&" (EVar "isBefore") (EBinOp ">" (EVar "last'") (EVar "first"))) (EVar "last'") (EBinOp "+" (EVar "last'") (ELit (LInt 1)))) (EApp (EVar "Some") (ETuple (EVar "src") (EApp (EApp (EApp (EVar "rangeEdits") (EVar "src")) (EBinOp "+" (EVar "first") (ELit (LInt 1)))) (EVar "end")))))))))))))) (DoLet false false (PVar "refusal") (EApp (EApp (EVar "andThen") (EApp (EVar "requestUri") (EVar "params"))) (EVar "pinnedFormatRefusal"))) (DoExpr (EMatch (ETuple (EVar "edits") (EVar "refusal")) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (arm (PTuple (PCon "Some" (PTuple PWild (PCons PWild PWild))) (PCon "Some" (PVar "why"))) () (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32803)))) (EVar "why")))) (arm (PTuple (PCon "Some" (PTuple (PVar "src") (PVar "found"))) PWild) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoLet false true (PVar "place") (ELam ((PVar "offset")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (ELam ((PVar "at")) (EApp (EApp (EVar "uncurry") (EVar "jPosition")) (EVar "at")))) (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EVar "offset"))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PCon "Replacement" (PVar "from") (PVar "to") (PVar "new"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "start")) (EApp (EVar "place") (EVar "from"))) (ETuple (ELit (LString "end")) (EApp (EVar "place") (EVar "to")))))) (ETuple (ELit (LString "newText")) (EApp (EVar "JString") (EVar "new"))))))) (EVar "found"))))))))))))
(DTypeSig false "pinnedFormatRefusal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pinnedFormatRefusal" ((PVar "uri")) (EMatch (EApp (EVar "pathOfUri") (EVar "uri")) (arm (PCon "Some" (PVar "path")) ((GBool (EApp (EVar "fileExists") (EVar "path")))) (EApp (EVar "pinnedRefusal") (EVar "path"))) (arm PWild () (EVar "None"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "asInt" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false) (mem "offsetToUtf16Position" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false))))
(DUse false (UseGroup ("tools" "format_range") ((mem "rangeEdits" false))))
(DUse false (UseGroup ("tools" "lsp_documents") ((mem "Docs" false) (mem "docsGet" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "requestUri" false) (mem "writeMessage" false) (mem "responseMsg" false) (mem "errorMsg" false) (mem "fieldOr" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "pathOfUri" false))))
(DUse false (UseGroup ("tools" "source_edits") ((mem "Replacement" true))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "jPosition" false) (mem "jRange" false))))
(DTypeSig false "fullDocRangeFmt" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "fullDocRangeFmt" ((PVar "src")) (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EVar "stringLength") (EVar "src"))) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EApp (EApp (EApp (EApp (EVar "jRange") (ELit (LInt 0))) (ELit (LInt 0))) (EVar "line")) (EVar "col"))) (arm (PCon "None") () (EVar "JNull"))))
(DTypeSig false "formattingEdits" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "formattingEdits" ((PVar "src")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "formatted")) () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (EListLit) (EListLit (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EVar "fullDocRangeFmt") (EVar "src"))) (ETuple (ELit (LString "newText")) (EApp (EVar "JString") (EVar "formatted"))))))))))))
(DTypeSig true "handleFormatting" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleFormatting" ((PVar "idJson") (PVar "params") (PVar "docs")) (EMatch (EApp (EVar "requestUri") (EVar "params")) (arm (PCon "None") () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (arm (PCon "Some" (PVar "uri")) () (EMatch (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs")) (arm (PCon "None") () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (arm (PCon "Some" (PVar "src")) () (EMatch (EApp (EVar "formattingEdits") (EVar "src")) (arm (PList) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EListLit))))) (arm (PVar "edits") () (EMatch (EApp (EVar "pinnedFormatRefusal") (EVar "uri")) (arm (PCon "Some" (PVar "refusal")) () (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32803)))) (EVar "refusal")))) (arm (PCon "None") () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EVar "edits")))))))))))))
(DTypeSig true "handleRangeFormatting" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "Docs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleRangeFormatting" ((PVar "idJson") (PVar "params") (PVar "docs")) (EBlock (DoLet false false (PVar "edits") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "andThen") (EApp (EVar "requestUri") (EVar "params"))) (ELam ((PVar "uri")) (EApp (EApp (EVar "docsGet") (EVar "uri")) (EVar "docs"))))) (ELam ((PVar "src")) (ELet false (PVar "range") (EApp (EApp (EVar "fieldOr") (ELit (LString "range"))) (EVar "params")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "start"))) (EVar "range"))))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "line"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "end"))) (EVar "range"))))) (ELam ((PVar "last'")) (ELet false (PVar "isBefore") (EBinOp "==" (EApp (EVar "asInt") (EApp (EApp (EVar "fieldOr") (ELit (LString "character"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "end"))) (EVar "range")))) (EApp (EVar "Some") (ELit (LInt 0)))) (ELet false (PVar "end") (EIf (EBinOp "&&" (EVar "isBefore") (EBinOp ">" (EVar "last'") (EVar "first"))) (EVar "last'") (EBinOp "+" (EVar "last'") (ELit (LInt 1)))) (EApp (EVar "Some") (ETuple (EVar "src") (EApp (EApp (EApp (EVar "rangeEdits") (EVar "src")) (EBinOp "+" (EVar "first") (ELit (LInt 1)))) (EVar "end")))))))))))))) (DoLet false false (PVar "refusal") (EApp (EApp (EMethodRef "andThen") (EApp (EVar "requestUri") (EVar "params"))) (EVar "pinnedFormatRefusal"))) (DoExpr (EMatch (ETuple (EVar "edits") (EVar "refusal")) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "JNull")))) (arm (PTuple (PCon "Some" (PTuple PWild (PCons PWild PWild))) (PCon "Some" (PVar "why"))) () (EApp (EVar "writeMessage") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32803)))) (EVar "why")))) (arm (PTuple (PCon "Some" (PTuple (PVar "src") (PVar "found"))) PWild) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoLet false true (PVar "place") (ELam ((PVar "offset")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (ELam ((PVar "at")) (EApp (EApp (EVar "uncurry") (EVar "jPosition")) (EVar "at")))) (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EVar "offset"))))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PCon "Replacement" (PVar "from") (PVar "to") (PVar "new"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "start")) (EApp (EVar "place") (EVar "from"))) (ETuple (ELit (LString "end")) (EApp (EVar "place") (EVar "to")))))) (ETuple (ELit (LString "newText")) (EApp (EVar "JString") (EVar "new"))))))) (EVar "found"))))))))))))
(DTypeSig false "pinnedFormatRefusal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pinnedFormatRefusal" ((PVar "uri")) (EMatch (EApp (EVar "pathOfUri") (EVar "uri")) (arm (PCon "Some" (PVar "path")) ((GBool (EApp (EVar "fileExists") (EVar "path")))) (EApp (EVar "pinnedRefusal") (EVar "path"))) (arm PWild () (EVar "None"))))
