# META
source_lines=138
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_format.mdk — the formatting a check is asked for: files formatted in place, or
-- judged, and what became of each.

import frontend.lexer.{tokenizeWithOffsetPairs}
import frontend.parser.{parseErrorLine, parseErrorCol, parseErrorMessage}
import json.{Json(..), jObject, jArray}
import string.{stripPrefix}
import support.path.{hostTextAt}
import support.pinned_paths.{pinnedRefusal}
import support.replace_file.{rewriteSource}
import support.source_index.{
  indexSource, offsetToUtf16Position, clampSourcePositionToOffset
}
import support.util.{joinWith}
import tools.fmt.{formatSourceChecked, formattedParseFault}
import tools.mcp_reply.{ReplyBody(..), ToolReply(..)}
import tools.mcp_summary.{counted}
import tools.text_edits.{lineEdits}

-- The formatted text, or why there is none: the source does not parse.
fmtOutcome : String -> Result String String
fmtOutcome src = match tokenizeWithOffsetPairs src
  (toks, pairs) => match formatSourceChecked src toks pairs
    Err e =>
      let index = indexSource src
      let offset =
        clampSourcePositionToOffset index (parseErrorLine e) (parseErrorCol e)
      let loc = match offsetToUtf16Position index offset
        Some (line, col) => "line \{intToString line}, col \{intToString col}"
        None => "unknown position"
      Err "does not parse (\{loc}): \{parseErrorMessage e}"
    Ok formatted => Ok formatted

-- What became of one file.  [Reformatted] counts the runs of lines that changed,
-- and is a file that was written, or under `check` one that would be.
data Formatting =
  | Reformatted Int
  | Formatted
  | Unparsed String
  | Unformattable String

-- Formats the file at [path] where it is, as `medaka fmt --write` does: a
-- byte-pinned file and formatted text that does not parse are left as they are.
formatFile : Bool -> String -> <IO> Formatting
formatFile check path = match readFile path
  Err e => Unformattable "cannot be read: \{hostTextAt path e}"
  Ok src => match fmtOutcome src
    Err why => Unparsed why
    Ok formatted if formatted == src => Formatted
    Ok formatted =>
      let runs = length (lineEdits src formatted)
      if check then
        Reformatted runs
      else match (pinnedRefusal path, formattedParseFault formatted)
        (Some refusal, _) =>
          Unformattable (optionOr refusal (stripPrefix "\{path} " refusal))
        (None, Some fault) =>
          Unformattable
            "was not rewritten: the formatted text does not parse (\{fault}). This is a fault in the formatter, and the file is unchanged"
        (None, None) => match rewriteSource path src formatted
          Err e => Unformattable "cannot be written: \{hostTextAt path e}"
          Ok _ => Reformatted runs

formattingJson : (String, Formatting) -> Json
formattingJson (path, outcome) =
  jObject
    (("file", JString path)
      :: (match outcome
        Reformatted runs => [("changed", JBool True), ("runs", JInt runs)]
        Formatted => [("changed", JBool False)]
        Unparsed why => [("failed", JString why)]
        Unformattable why => [("failed", JString why)]))

-- One line for each file that was not formatted already.
formattingLine : Bool -> (String, Formatting) -> List String
formattingLine check (path, outcome) = match outcome
  Reformatted runs =>
    let said =
      if check then
        "not formatted, \{counted runs "place"} would change"
      else
        "formatted, \{counted runs "place"} changed"
    ["\{path}: \{said}"]
  Formatted => []
  Unparsed _ =>
    if check then [] else ["\{path}: not formatted, it does not parse"]
  Unformattable why => ["\{path}: FAILED, it \{why}"]

-- Formats [paths] where they are, or under [check] says which are not formatted.
-- A file that could not be formatted makes the result an error, and the others
-- are formatted all the same.  A file that does not parse is not such a file: the
-- check that follows reports it, with the place.
export
fmtFiles : Bool -> List String -> <IO> ToolReply
fmtFiles check paths =
  let outcomes = map (path => (path, formatFile check path)) paths
  let isClean (_, outcome) = match outcome
    Formatted => True
    _ => False
  let hasFailed (_, outcome) = match outcome
    Unformattable _ => True
    _ => False
  let isUnparsed (_, outcome) = match outcome
    Unparsed _ => True
    _ => False
  let unparsed = count isUnparsed outcomes
  let total = length outcomes - unparsed
  let clean = count isClean outcomes
  let failures = count hasFailed outcomes
  let changed = total - clean - failures
  let headline =
    if check then
      if changed + failures == 0 then
        "Formatted already: \{counted total "file"}. Nothing was written."
      else
        "\{counted changed "file"} of \{intToString total} not formatted. Nothing was written; call again with `fix` to format."
    else if changed + failures == 0 then
      "Formatted already: \{counted total "file"}. Nothing needed writing."
    else
      "Formatted and wrote \{counted changed "file"} of \{intToString total}; \{intToString clean} formatted already."
  let failed =
    if failures == 0 then [] else ["\{counted failures "file"} FAILED."]
  ToolReply {
    body =
      Worded
        (joinWith
          "\n"
          ((if total == 0 then [] else [headline])
            ++ failed
            ++ flatMap (formattingLine check) outcomes))
        (jObject [
          ("clean", JBool (changed + failures + unparsed == 0)),
          ("written", JBool (not check && changed > 0)),
          ("files", jArray (map formattingJson outcomes)),
        ]),
    isError = failures > 0,
    notices = [],
  }
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false))))
(DUse false (UseGroup ("string") ((mem "stripPrefix" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "rewriteSource" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false) (mem "offsetToUtf16Position" false) (mem "clampSourcePositionToOffset" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false) (mem "formattedParseFault" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ToolReply" true))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "counted" false))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "lineEdits" false))))
(DTypeSig false "fmtOutcome" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "fmtOutcome" ((PVar "src")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoLet false false (PVar "offset") (EApp (EApp (EApp (EVar "clampSourcePositionToOffset") (EVar "index")) (EApp (EVar "parseErrorLine") (EVar "e"))) (EApp (EVar "parseErrorCol") (EVar "e")))) (DoLet false false (PVar "loc") (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EVar "offset")) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ", col "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "unknown position"))))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "does not parse (")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString "): "))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorMessage") (EVar "e")))) (ELit (LString ""))))))) (arm (PCon "Ok" (PVar "formatted")) () (EApp (EVar "Ok") (EVar "formatted")))))))
(DData Private "Formatting" () ((variant "Reformatted" (ConPos (TyCon "Int"))) (variant "Formatted" (ConPos)) (variant "Unparsed" (ConPos (TyCon "String"))) (variant "Unformattable" (ConPos (TyCon "String")))) ())
(DTypeSig false "formatFile" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Formatting")))))
(DFunDef false "formatFile" ((PVar "check") (PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Unformattable") (EBinOp "++" (EBinOp "++" (ELit (LString "cannot be read: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EVar "fmtOutcome") (EVar "src")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Unparsed") (EVar "why"))) (arm (PCon "Ok" (PVar "formatted")) ((GBool (EBinOp "==" (EVar "formatted") (EVar "src")))) (EVar "Formatted")) (arm (PCon "Ok" (PVar "formatted")) () (EBlock (DoLet false false (PVar "runs") (EApp (EVar "length") (EApp (EApp (EVar "lineEdits") (EVar "src")) (EVar "formatted")))) (DoExpr (EIf (EVar "check") (EApp (EVar "Reformatted") (EVar "runs")) (EMatch (ETuple (EApp (EVar "pinnedRefusal") (EVar "path")) (EApp (EVar "formattedParseFault") (EVar "formatted"))) (arm (PTuple (PCon "Some" (PVar "refusal")) PWild) () (EApp (EVar "Unformattable") (EApp (EApp (EVar "optionOr") (EVar "refusal")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " ")))) (EVar "refusal"))))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "fault"))) () (EApp (EVar "Unformattable") (EBinOp "++" (EBinOp "++" (ELit (LString "was not rewritten: the formatted text does not parse (")) (EApp (EVar "$core.display") (EVar "fault"))) (ELit (LString "). This is a fault in the formatter, and the file is unchanged"))))) (arm (PTuple (PCon "None") (PCon "None")) () (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "path")) (EVar "src")) (EVar "formatted")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Unformattable") (EBinOp "++" (EBinOp "++" (ELit (LString "cannot be written: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Reformatted") (EVar "runs"))))))))))))))
(DTypeSig false "formattingJson" (TyFun (TyTuple (TyCon "String") (TyCon "Formatting")) (TyCon "Json")))
(DFunDef false "formattingJson" ((PTuple (PVar "path") (PVar "outcome"))) (EApp (EVar "jObject") (EBinOp "::" (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (EMatch (EVar "outcome") (arm (PCon "Reformatted" (PVar "runs")) () (EListLit (ETuple (ELit (LString "changed")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "runs")) (EApp (EVar "JInt") (EVar "runs"))))) (arm (PCon "Formatted") () (EListLit (ETuple (ELit (LString "changed")) (EApp (EVar "JBool") (EVar "False"))))) (arm (PCon "Unparsed" (PVar "why")) () (EListLit (ETuple (ELit (LString "failed")) (EApp (EVar "JString") (EVar "why"))))) (arm (PCon "Unformattable" (PVar "why")) () (EListLit (ETuple (ELit (LString "failed")) (EApp (EVar "JString") (EVar "why")))))))))
(DTypeSig false "formattingLine" (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "String") (TyCon "Formatting")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "formattingLine" ((PVar "check") (PTuple (PVar "path") (PVar "outcome"))) (EMatch (EVar "outcome") (arm (PCon "Reformatted" (PVar "runs")) () (EBlock (DoLet false false (PVar "said") (EIf (EVar "check") (EBinOp "++" (EBinOp "++" (ELit (LString "not formatted, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "runs")) (ELit (LString "place"))))) (ELit (LString " would change"))) (EBinOp "++" (EBinOp "++" (ELit (LString "formatted, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "runs")) (ELit (LString "place"))))) (ELit (LString " changed"))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString ""))))))) (arm (PCon "Formatted") () (EListLit)) (arm (PCon "Unparsed" PWild) () (EIf (EVar "check") (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": not formatted, it does not parse")))))) (arm (PCon "Unformattable" (PVar "why")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": FAILED, it "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))))
(DTypeSig true "fmtFiles" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "fmtFiles" ((PVar "check") (PVar "paths")) (EBlock (DoLet false false (PVar "outcomes") (EApp (EApp (EVar "map") (ELam ((PVar "path")) (ETuple (EVar "path") (EApp (EApp (EVar "formatFile") (EVar "check")) (EVar "path"))))) (EVar "paths"))) (DoLet false true (PVar "isClean") (ELam ((PTuple PWild (PVar "outcome"))) (EMatch (EVar "outcome") (arm (PCon "Formatted") () (EVar "True")) (arm PWild () (EVar "False"))))) (DoLet false true (PVar "hasFailed") (ELam ((PTuple PWild (PVar "outcome"))) (EMatch (EVar "outcome") (arm (PCon "Unformattable" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (DoLet false true (PVar "isUnparsed") (ELam ((PTuple PWild (PVar "outcome"))) (EMatch (EVar "outcome") (arm (PCon "Unparsed" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (DoLet false false (PVar "unparsed") (EApp (EApp (EVar "count") (EVar "isUnparsed")) (EVar "outcomes"))) (DoLet false false (PVar "total") (EBinOp "-" (EApp (EVar "length") (EVar "outcomes")) (EVar "unparsed"))) (DoLet false false (PVar "clean") (EApp (EApp (EVar "count") (EVar "isClean")) (EVar "outcomes"))) (DoLet false false (PVar "failures") (EApp (EApp (EVar "count") (EVar "hasFailed")) (EVar "outcomes"))) (DoLet false false (PVar "changed") (EBinOp "-" (EBinOp "-" (EVar "total") (EVar "clean")) (EVar "failures"))) (DoLet false false (PVar "headline") (EIf (EVar "check") (EIf (EBinOp "==" (EBinOp "+" (EVar "changed") (EVar "failures")) (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "Formatted already: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "total")) (ELit (LString "file"))))) (ELit (LString ". Nothing was written."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "changed")) (ELit (LString "file"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " not formatted. Nothing was written; call again with `fix` to format.")))) (EIf (EBinOp "==" (EBinOp "+" (EVar "changed") (EVar "failures")) (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "Formatted already: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "total")) (ELit (LString "file"))))) (ELit (LString ". Nothing needed writing."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Formatted and wrote ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "changed")) (ELit (LString "file"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "clean")))) (ELit (LString " formatted already.")))))) (DoLet false false (PVar "failed") (EIf (EBinOp "==" (EVar "failures") (ELit (LInt 0))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "failures")) (ELit (LString "file"))))) (ELit (LString " FAILED.")))))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EIf (EBinOp "==" (EVar "total") (ELit (LInt 0))) (EListLit) (EListLit (EVar "headline"))) (EVar "failed")) (EApp (EApp (EVar "flatMap") (EApp (EVar "formattingLine") (EVar "check"))) (EVar "outcomes"))))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "clean")) (EApp (EVar "JBool") (EBinOp "==" (EBinOp "+" (EBinOp "+" (EVar "changed") (EVar "failures")) (EVar "unparsed")) (ELit (LInt 0))))) (ETuple (ELit (LString "written")) (EApp (EVar "JBool") (EBinOp "&&" (EApp (EVar "not") (EVar "check")) (EBinOp ">" (EVar "changed") (ELit (LInt 0)))))) (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "formattingJson")) (EVar "outcomes")))))))) (fa "isError" (EBinOp ">" (EVar "failures") (ELit (LInt 0)))) (fa "notices" (EListLit)))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false))))
(DUse false (UseGroup ("string") ((mem "stripPrefix" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "rewriteSource" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false) (mem "offsetToUtf16Position" false) (mem "clampSourcePositionToOffset" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false) (mem "formattedParseFault" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ToolReply" true))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "counted" false))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "lineEdits" false))))
(DTypeSig false "fmtOutcome" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "fmtOutcome" ((PVar "src")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoLet false false (PVar "offset") (EApp (EApp (EApp (EVar "clampSourcePositionToOffset") (EMethodRef "index")) (EApp (EVar "parseErrorLine") (EVar "e"))) (EApp (EVar "parseErrorCol") (EVar "e")))) (DoLet false false (PVar "loc") (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EVar "offset")) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ", col "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "unknown position"))))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "does not parse (")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString "): "))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorMessage") (EVar "e")))) (ELit (LString ""))))))) (arm (PCon "Ok" (PVar "formatted")) () (EApp (EVar "Ok") (EVar "formatted")))))))
(DData Private "Formatting" () ((variant "Reformatted" (ConPos (TyCon "Int"))) (variant "Formatted" (ConPos)) (variant "Unparsed" (ConPos (TyCon "String"))) (variant "Unformattable" (ConPos (TyCon "String")))) ())
(DTypeSig false "formatFile" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Formatting")))))
(DFunDef false "formatFile" ((PVar "check") (PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Unformattable") (EBinOp "++" (EBinOp "++" (ELit (LString "cannot be read: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EVar "fmtOutcome") (EVar "src")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Unparsed") (EVar "why"))) (arm (PCon "Ok" (PVar "formatted")) ((GBool (EBinOp "==" (EVar "formatted") (EVar "src")))) (EVar "Formatted")) (arm (PCon "Ok" (PVar "formatted")) () (EBlock (DoLet false false (PVar "runs") (EApp (EMethodRef "length") (EApp (EApp (EVar "lineEdits") (EVar "src")) (EVar "formatted")))) (DoExpr (EIf (EVar "check") (EApp (EVar "Reformatted") (EVar "runs")) (EMatch (ETuple (EApp (EVar "pinnedRefusal") (EVar "path")) (EApp (EVar "formattedParseFault") (EVar "formatted"))) (arm (PTuple (PCon "Some" (PVar "refusal")) PWild) () (EApp (EVar "Unformattable") (EApp (EApp (EVar "optionOr") (EVar "refusal")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " ")))) (EVar "refusal"))))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "fault"))) () (EApp (EVar "Unformattable") (EBinOp "++" (EBinOp "++" (ELit (LString "was not rewritten: the formatted text does not parse (")) (EApp (EVar "$core.display") (EVar "fault"))) (ELit (LString "). This is a fault in the formatter, and the file is unchanged"))))) (arm (PTuple (PCon "None") (PCon "None")) () (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "path")) (EVar "src")) (EVar "formatted")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Unformattable") (EBinOp "++" (EBinOp "++" (ELit (LString "cannot be written: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Reformatted") (EVar "runs"))))))))))))))
(DTypeSig false "formattingJson" (TyFun (TyTuple (TyCon "String") (TyCon "Formatting")) (TyCon "Json")))
(DFunDef false "formattingJson" ((PTuple (PVar "path") (PVar "outcome"))) (EApp (EVar "jObject") (EBinOp "::" (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (EMatch (EVar "outcome") (arm (PCon "Reformatted" (PVar "runs")) () (EListLit (ETuple (ELit (LString "changed")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "runs")) (EApp (EVar "JInt") (EVar "runs"))))) (arm (PCon "Formatted") () (EListLit (ETuple (ELit (LString "changed")) (EApp (EVar "JBool") (EVar "False"))))) (arm (PCon "Unparsed" (PVar "why")) () (EListLit (ETuple (ELit (LString "failed")) (EApp (EVar "JString") (EVar "why"))))) (arm (PCon "Unformattable" (PVar "why")) () (EListLit (ETuple (ELit (LString "failed")) (EApp (EVar "JString") (EVar "why")))))))))
(DTypeSig false "formattingLine" (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "String") (TyCon "Formatting")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "formattingLine" ((PVar "check") (PTuple (PVar "path") (PVar "outcome"))) (EMatch (EVar "outcome") (arm (PCon "Reformatted" (PVar "runs")) () (EBlock (DoLet false false (PVar "said") (EIf (EVar "check") (EBinOp "++" (EBinOp "++" (ELit (LString "not formatted, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "runs")) (ELit (LString "place"))))) (ELit (LString " would change"))) (EBinOp "++" (EBinOp "++" (ELit (LString "formatted, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "runs")) (ELit (LString "place"))))) (ELit (LString " changed"))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString ""))))))) (arm (PCon "Formatted") () (EListLit)) (arm (PCon "Unparsed" PWild) () (EIf (EVar "check") (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": not formatted, it does not parse")))))) (arm (PCon "Unformattable" (PVar "why")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": FAILED, it "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))))
(DTypeSig true "fmtFiles" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "fmtFiles" ((PVar "check") (PVar "paths")) (EBlock (DoLet false false (PVar "outcomes") (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (ETuple (EVar "path") (EApp (EApp (EVar "formatFile") (EVar "check")) (EVar "path"))))) (EVar "paths"))) (DoLet false true (PVar "isClean") (ELam ((PTuple PWild (PVar "outcome"))) (EMatch (EVar "outcome") (arm (PCon "Formatted") () (EVar "True")) (arm PWild () (EVar "False"))))) (DoLet false true (PVar "hasFailed") (ELam ((PTuple PWild (PVar "outcome"))) (EMatch (EVar "outcome") (arm (PCon "Unformattable" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (DoLet false true (PVar "isUnparsed") (ELam ((PTuple PWild (PVar "outcome"))) (EMatch (EVar "outcome") (arm (PCon "Unparsed" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (DoLet false false (PVar "unparsed") (EApp (EApp (EDictApp "count") (EVar "isUnparsed")) (EVar "outcomes"))) (DoLet false false (PVar "total") (EBinOp "-" (EApp (EMethodRef "length") (EVar "outcomes")) (EVar "unparsed"))) (DoLet false false (PVar "clean") (EApp (EApp (EDictApp "count") (EVar "isClean")) (EVar "outcomes"))) (DoLet false false (PVar "failures") (EApp (EApp (EDictApp "count") (EVar "hasFailed")) (EVar "outcomes"))) (DoLet false false (PVar "changed") (EBinOp "-" (EBinOp "-" (EVar "total") (EVar "clean")) (EVar "failures"))) (DoLet false false (PVar "headline") (EIf (EVar "check") (EIf (EBinOp "==" (EBinOp "+" (EVar "changed") (EVar "failures")) (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "Formatted already: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "total")) (ELit (LString "file"))))) (ELit (LString ". Nothing was written."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "changed")) (ELit (LString "file"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " not formatted. Nothing was written; call again with `fix` to format.")))) (EIf (EBinOp "==" (EBinOp "+" (EVar "changed") (EVar "failures")) (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "Formatted already: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "total")) (ELit (LString "file"))))) (ELit (LString ". Nothing needed writing."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Formatted and wrote ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "changed")) (ELit (LString "file"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "clean")))) (ELit (LString " formatted already.")))))) (DoLet false false (PVar "failed") (EIf (EBinOp "==" (EVar "failures") (ELit (LInt 0))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "failures")) (ELit (LString "file"))))) (ELit (LString " FAILED.")))))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EIf (EBinOp "==" (EVar "total") (ELit (LInt 0))) (EListLit) (EListLit (EVar "headline"))) (EVar "failed")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "formattingLine") (EVar "check"))) (EVar "outcomes"))))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "clean")) (EApp (EVar "JBool") (EBinOp "==" (EBinOp "+" (EBinOp "+" (EVar "changed") (EVar "failures")) (EVar "unparsed")) (ELit (LInt 0))))) (ETuple (ELit (LString "written")) (EApp (EVar "JBool") (EBinOp "&&" (EApp (EVar "not") (EVar "check")) (EBinOp ">" (EVar "changed") (ELit (LInt 0)))))) (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "formattingJson")) (EVar "outcomes")))))))) (fa "isError" (EBinOp ">" (EVar "failures") (ELit (LInt 0)))) (fa "notices" (EListLit)))))))
