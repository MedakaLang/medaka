# META
source_lines=331
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_explain.mdk — the MCP tool `medaka_explain`: the type at a position or
-- of a name on a line, beside the interface dispatches `tools/mcp_dispatch.mdk` finds there.

import driver.interface_files.{PreludeInputs}
import json.{Json(..), jObject, get, asInt, asArray}
import list.{head, sortOn, zipWith}
import support.source_index.{SourceIndex, indexSource, sourcePositionToOffset}
import support.util.{joinWith}
import tools.lsp_hover.{typeAtPoint, typeAtPointsWithIndex}
import tools.lsp_message.{fieldStr}
import tools.mcp_dispatch.{
  errorAtLine, explainReply, isTokenOnLine, refusedLines, saysWhere
}
import tools.mcp_navigation.{identifiersOnLine}
import tools.mcp_reply.{
  ReplyBody(..), ToolReply, succeeded, toolArgError, cannotReadFile
}
import tools.mcp_summary.{intField}

-- A caller that cannot reliably count characters gives a `symbol` to find on `line` in
-- place of a `col`.  A miss names the identifiers that are on the line.

-- The `symbol` argument.  An empty string is one that was not given.
fieldSymbol : Json -> Option String
fieldSymbol args = match fieldStr "symbol" args
  Some "" => None
  other => other

-- The raw text of a zero-based line, excluding its line terminator.
lineTextAt : String -> Int -> Option String
lineTextAt src line = lineTextAtIndexed (indexSource src) src line

lineTextAtIndexed : SourceIndex -> String -> Int -> Option String
lineTextAtIndexed index src line =
  map
    (start =>
      stringSlice
        start
        (lineTextEnd (stringToChars src) (stringLength src) start)
        src)
    (sourcePositionToOffset index (line + 1) 0)

lineTextEnd : Array Char -> Int -> Int -> Int
lineTextEnd arr len i0 = go i0
  where
    go i
      | i >= len = len
      | arrayGetUnsafe i arr == '\n' || arrayGetUnsafe i arr == '\r' = i
      | otherwise = go (i + 1)

-- Columns of the identifier tokens on a line that spell `symbol`; a word in a comment
-- or a string is no token.
symbolColumns : String -> Int -> String -> List Int
symbolColumns src line symbol =
  filterMap
    ((name, col) => if name == symbol then Some col else None)
    (identifiersOnLine src line)

-- "name (col N), name (col N), …" for a miss-hint message; "(none)" for an
-- identifier-free line.
describeIdentifiers : List (String, Int) -> String
describeIdentifiers [] = "(none)"
describeIdentifiers ids = joinWith ", " (map identColDesc ids)

identColDesc : (String, Int) -> String
identColDesc pair =
  stringConcat [fst pair, " (col ", intToString (snd pair), ")"]

-- The type at `line` of `file` and either `col` or `symbol`; every match of a symbol the
-- line has twice.  A place with no name on it is an answer that names the identifiers of
-- the line; only a file that cannot be read or a wrong argument is an error.
typeAt : PreludeInputs -> Json -> <IO> TypeAt
typeAt prelude args = match (
  fieldStr "file" args,
  intField "line" args,
)
  (Some path, Some line) => match readFile path
    Err e => TypeRefused (cannotReadFile "medaka_explain" path e)
    Ok src => match (intField "col" args, fieldSymbol args)
      -- The name decides and the column chooses among its places on the line, so
      -- a column counted another way still finds the name.
      (Some col, Some symbol) =>
        let nearest =
          head (sortOn (c => abs (c - col)) (symbolColumns src line symbol))
        -- An operator or a literal of the line is the place asked about, and has
        -- no type of a name: the column is not read as another place.
        if isNone nearest && isTokenOnLine src line symbol then
          NoNameThere
            "`\{symbol}` on line \{intToString (line + 1)} of '\{path}' is not a name, so it has no type here."
        else
          typeAtOneCol prelude path src line (optionOr col nearest)
      (None, None) =>
        TypeRefused
          (toolArgError
            "medaka_explain: missing argument — provide 'col' (integer) or 'symbol' (string)")
      (Some col, None) => typeAtOneCol prelude path src line col
      (None, Some symbol) =>
        let index = indexSource src
        match lineTextAtIndexed index src line
          None =>
            NoNameThere
              (stringConcat [
                "medaka_explain: line ",
                intToString (line + 1),
                " does not exist in '",
                path,
                "'",
              ])
          Some _ => match symbolColumns src line symbol
            [] =>
              NoNameThere
                (stringConcat [
                  "no identifier named '",
                  symbol,
                  "' on line ",
                  intToString (line + 1),
                  " of '",
                  path,
                  "' — identifiers on this line: ",
                  describeIdentifiers (identifiersOnLine src line),
                ])
            [col] => typeAtOneCol prelude path src line col
            cols => typeAtManyCols index prelude path src line symbol cols
  _ =>
    TypeRefused
      (toolArgError
        "medaka_explain: missing or invalid argument — require 'file' (string), 'line' (integer), and one of 'col' (integer) or 'symbol' (string)")

-- Resolve one (line, col) via the existing stateless hover harness
-- (tools.lsp_hover.typeAtPoint).  A miss is enriched with the identifiers actually
-- on that line (#849) — applies to BOTH addressing modes, since a col-mode
-- miss is exactly the ambiguity #849 reports.
typeAtOneCol : PreludeInputs -> String -> String -> Int -> Int -> <IO> TypeAt
typeAtOneCol prelude path src line col =
  match typeAtPoint prelude path src line col
    Some ty => TypeIs ty
    None => NoNameThere (typeAtMissNote src line col)

typeAtMissNote : String -> Int -> Int -> String
typeAtMissNote src line col = match lineTextAt src line
  None => stringConcat [
    "no symbol at line ",
    intToString (line + 1),
    " col ",
    intToString col,
  ]
  Some _ =>
    let names = identifiersOnLine src line
    -- A name at the column is a place the analysis gave no type: it did not
    -- reach it, or the name is no value.
    let lead = match find ((_, at) => at == col) names
      Some (name, _) => "no type is recorded for `\{name}` at line "
      None => "no symbol at line "
    stringConcat [
      lead,
      intToString (line + 1),
      " col ",
      intToString col,
      " — identifiers on this line: ",
      describeIdentifiers names,
    ]

-- `symbol` matched more than one identifier on `line` — report EACH
-- resolved type rather than silently picking the first (#849's "or all
-- matches if ambiguous, returning each").
typeAtManyCols : SourceIndex ->
  PreludeInputs ->
  String ->
  String ->
  Int ->
  String ->
  List Int ->
  <IO> TypeAt
typeAtManyCols index prelude path src line symbol cols =
  let header = stringConcat
    [
      "'",
      symbol,
      "' is ambiguous on line ",
      intToString (line + 1),
      " — ",
      intToString (length cols),
      " matches:",
    ]
  -- Every match is answered from one analysis of the file.
  let answers = typeAtPointsWithIndex index prelude path src line cols
  let bodies = zipWith typeAtColLine cols answers
  TypeIs (joinWith "\n" (header :: bodies))

typeAtColLine : Int -> Option String -> String
typeAtColLine col (Some ty) = stringConcat ["  col ", intToString col, ": ", ty]
typeAtColLine col None = stringConcat ["  col ", intToString col, ": no symbol"]

-- medaka_explain: the type of the name at a place, and the dispatch there when the
-- typechecker recorded one.
export
runExplainTool : PreludeInputs -> Json -> <IO> ToolReply
runExplainTool prelude args =
  if isSome (fieldStr "file" args)
    && not (saysWhere args) then match explainReply prelude args
    -- Every dispatch of a file or of a line: no one name is asked about, so no type.

    Ok (text, doc) => succeeded (Worded text doc)
    Err why => toolArgError why
  else match typeAt prelude args
    TypeRefused reply => reply
    found =>
      let explained = explainReply prelude args
      let dispatch = match explained
        Ok (text, doc) if saysDispatch doc => Some (text, doc)
        _ => None
      let (errors, refusals) = match explained
        Ok (_, doc) => (countIn "errorCount" doc, countIn "targetRefusals" doc)
        Err _ => (0, 0)
      -- What is known of the errors: the declarations asked about that have one
      -- of their own, and the first errors of the file.
      let (ownErrors, firstErrors) = match explained
        Ok (_, doc) =>
          (placeNotes doc, map errorAtLine (itemsIn "firstErrors" doc))
        Err _ => ([], [])
      match (found, dispatch)
        -- The type is read from an analysis that goes on past an error, so it is
        -- given for a file `medaka check` refuses: the answer says so.
        (TypeIs ty, None) if errors > 0 =>
          let note =
            "Note: the program has \{if errors == 1 then "1 error" else "\{intToString errors} errors"}, so `medaka check` refuses it, and a type given here is not one of a program that checks: an error can change a type anywhere. medaka_check lists the errors."
          succeeded (PlainText (joinWith "\n" (ty :: note :: ownErrors)))
        (TypeIs ty, None) if refusals > 0 =>
          let note =
            "Note: the project's target profile refuses this program, so `medaka check` exits 1 on it with \{if refusals == 1 then "1 error" else "\{intToString refusals} errors"} that medaka_check lists. The type is as the check decided it."
          succeeded (PlainText "\{ty}\n\{note}")
        (TypeIs ty, Some (text, doc)) =>
          succeeded
            (Worded
              "\{ty}\n\{text}"
              (jObject [("type", JString ty), ("dispatch", doc)]))
        (TypeIs ty, None) => succeeded (PlainText ty)
        (NoNameThere _, Some (text, doc)) =>
          succeeded (Worded text (jObject [("dispatch", doc)]))
        (NoNameThere why, None) if errors > 0 =>
          let count =
            if errors == 1 then "1 error" else "\{intToString errors} errors"
          let note = match firstErrors
            [] => "Note: the program has \{count}, which medaka_check lists."
            _ =>
              "Note: the program has \{count}, which medaka_check lists. A name has no type where an error stopped the analysis. The first:"
          succeeded (PlainText (joinWith "\n" (why :: note :: firstErrors)))
        (NoNameThere why, None) if refusals > 0 =>
          succeeded
            (PlainText
              "\{why}\nNote: the project's target profile refuses this program, as medaka_check says.")
        (NoNameThere why, None) => succeeded (PlainText why)
        (TypeRefused reply, _) => reply

-- The error a dispatch answer reports over the place asked about, as the line
-- its text has for it.
errorHereLine : Json -> String
errorHereLine d = match get "message" d
  Some (JString message) => "error here: \{message}"
  _ => "error here"

-- What a dispatch answer knows of the errors at its one place: the error over
-- it, and the declarations asked about that have an error of their own.
notesOf : Json -> List String
notesOf doc =
  let listed key = option [] toList (andThen (get key doc) asArray)
  map errorHereLine (listed "diagnostics")
    ++ flatMap refusedLines (listed "refusedDeclarations")

-- The same of an answer about a name: its one place, or, of a name that is on
-- the line more than once, each place's own under the columns it holds for.
placeNotes : Json -> List String
placeNotes doc = match option [] toList (andThen (get "matches" doc) asArray)
  [] => notesOf doc
  places =>
    let noted =
      filterMap
        (place => match (andThen (get "col" place) asInt, get "result" place)
          (Some col, Some result) => match notesOf result
            [] => None
            notes => Some (joinWith "\n" notes, col)
          _ => None)
        places
    flatMap
      ((cols, notes) =>
        ["At col \{joinWith ", " (map intToString cols)}:", notes])
      (sortOn fst (sameNotes (sortOn fst noted)))

-- The columns of each run of places with the same notes.
sameNotes : List (String, Int) -> List (List Int, String)
sameNotes [] = []
sameNotes ((notes, col) :: rest) = match sameNotes rest
  (cols, same) :: more if same == notes => (col :: cols, same) :: more
  others => ([col], notes) :: others

-- What the type lookup found at a place.  [NoNameThere] says what names the line
-- has: an operator or a literal is such a place, and may have a dispatch all the same.
data TypeAt = TypeIs String | NoNameThere String | TypeRefused ToolReply

-- The count a dispatch answer gives under [key], of the one place it is about
-- or of the first of several.
countIn : String -> Json -> Int
countIn key doc =
  let counted d = andThen (get key d) asInt
  let places = option [] toList (andThen (get "matches" doc) asArray)
  optionOr
    0
    (orElse
      (counted doc)
      (head (filterMap (place => andThen (get "result" place) counted) places)))

-- The list a dispatch answer gives under [key], of the one place it is about
-- or of the first of several.
itemsIn : String -> Json -> List Json
itemsIn key doc =
  let listed d = andThen (get key d) asArray
  let places = option [] toList (andThen (get "matches" doc) asArray)
  option
    []
    toList
    (orElse
      (listed doc)
      (head (filterMap (place => andThen (get "result" place) listed) places)))

saysDispatch : Json -> Bool
saysDispatch doc =
  let dispatches d = get "answer" d == Some (JString "dispatches")
  dispatches doc
    || any
      (place => option False dispatches (get "result" place))
      (option [] toList (andThen (get "matches" doc) asArray))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "get" false) (mem "asInt" false) (mem "asArray" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "sortOn" false) (mem "zipWith" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("tools" "lsp_hover") ((mem "typeAtPoint" false) (mem "typeAtPointsWithIndex" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "mcp_dispatch") ((mem "errorAtLine" false) (mem "explainReply" false) (mem "isTokenOnLine" false) (mem "refusedLines" false) (mem "saysWhere" false))))
(DUse false (UseGroup ("tools" "mcp_navigation") ((mem "identifiersOnLine" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ToolReply" false) (mem "succeeded" false) (mem "toolArgError" false) (mem "cannotReadFile" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "intField" false))))
(DTypeSig false "fieldSymbol" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "fieldSymbol" ((PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "symbol"))) (EVar "args")) (arm (PCon "Some" (PLit (LString ""))) () (EVar "None")) (arm (PVar "other") () (EVar "other"))))
(DTypeSig false "lineTextAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "lineTextAt" ((PVar "src") (PVar "line")) (EApp (EApp (EApp (EVar "lineTextAtIndexed") (EApp (EVar "indexSource") (EVar "src"))) (EVar "src")) (EVar "line")))
(DTypeSig false "lineTextAtIndexed" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "lineTextAtIndexed" ((PVar "index") (PVar "src") (PVar "line")) (EApp (EApp (EVar "map") (ELam ((PVar "start")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EApp (EApp (EApp (EVar "lineTextEnd") (EApp (EVar "stringToChars") (EVar "src"))) (EApp (EVar "stringLength") (EVar "src"))) (EVar "start"))) (EVar "src")))) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LInt 0)))))
(DTypeSig false "lineTextEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lineTextEnd" ((PVar "arr") (PVar "len") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "len")) (EVar "len") (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\n"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\r")))) (EVar "i") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "symbolColumns" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "symbolColumns" ((PVar "src") (PVar "line") (PVar "symbol")) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "name") (PVar "col"))) (EIf (EBinOp "==" (EVar "name") (EVar "symbol")) (EApp (EVar "Some") (EVar "col")) (EVar "None")))) (EApp (EApp (EVar "identifiersOnLine") (EVar "src")) (EVar "line"))))
(DTypeSig false "describeIdentifiers" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "String")))
(DFunDef false "describeIdentifiers" ((PList)) (ELit (LString "(none)")))
(DFunDef false "describeIdentifiers" ((PVar "ids")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "identColDesc")) (EVar "ids"))))
(DTypeSig false "identColDesc" (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "String")))
(DFunDef false "identColDesc" ((PVar "pair")) (EApp (EVar "stringConcat") (EListLit (EApp (EVar "fst") (EVar "pair")) (ELit (LString " (col ")) (EApp (EVar "intToString") (EApp (EVar "snd") (EVar "pair"))) (ELit (LString ")")))))
(DTypeSig false "typeAt" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "TypeAt")))))
(DFunDef false "typeAt" ((PVar "prelude") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "path")) (PCon "Some" (PVar "line"))) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "TypeRefused") (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_explain"))) (EVar "path")) (EVar "e")))) (arm (PCon "Ok" (PVar "src")) () (EMatch (ETuple (EApp (EApp (EVar "intField") (ELit (LString "col"))) (EVar "args")) (EApp (EVar "fieldSymbol") (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "Some" (PVar "symbol"))) () (EBlock (DoLet false false (PVar "nearest") (EApp (EVar "head") (EApp (EApp (EVar "sortOn") (ELam ((PVar "c")) (EApp (EVar "abs") (EBinOp "-" (EVar "c") (EVar "col"))))) (EApp (EApp (EApp (EVar "symbolColumns") (EVar "src")) (EVar "line")) (EVar "symbol"))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNone") (EVar "nearest")) (EApp (EApp (EApp (EVar "isTokenOnLine") (EVar "src")) (EVar "line")) (EVar "symbol"))) (EApp (EVar "NoNameThere") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString "` on line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))))) (ELit (LString " of '"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "' is not a name, so it has no type here.")))) (EApp (EApp (EApp (EApp (EApp (EVar "typeAtOneCol") (EVar "prelude")) (EVar "path")) (EVar "src")) (EVar "line")) (EApp (EApp (EVar "optionOr") (EVar "col")) (EVar "nearest"))))))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "TypeRefused") (EApp (EVar "toolArgError") (ELit (LString "medaka_explain: missing argument — provide 'col' (integer) or 'symbol' (string)"))))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "None")) () (EApp (EApp (EApp (EApp (EApp (EVar "typeAtOneCol") (EVar "prelude")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "symbol"))) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "lineTextAtIndexed") (EVar "index")) (EVar "src")) (EVar "line")) (arm (PCon "None") () (EApp (EVar "NoNameThere") (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka_explain: line ")) (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " does not exist in '")) (EVar "path") (ELit (LString "'")))))) (arm (PCon "Some" PWild) () (EMatch (EApp (EApp (EApp (EVar "symbolColumns") (EVar "src")) (EVar "line")) (EVar "symbol")) (arm (PList) () (EApp (EVar "NoNameThere") (EApp (EVar "stringConcat") (EListLit (ELit (LString "no identifier named '")) (EVar "symbol") (ELit (LString "' on line ")) (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " of '")) (EVar "path") (ELit (LString "' — identifiers on this line: ")) (EApp (EVar "describeIdentifiers") (EApp (EApp (EVar "identifiersOnLine") (EVar "src")) (EVar "line"))))))) (arm (PList (PVar "col")) () (EApp (EApp (EApp (EApp (EApp (EVar "typeAtOneCol") (EVar "prelude")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col"))) (arm (PVar "cols") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtManyCols") (EVar "index")) (EVar "prelude")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "symbol")) (EVar "cols"))))))))))))) (arm PWild () (EApp (EVar "TypeRefused") (EApp (EVar "toolArgError") (ELit (LString "medaka_explain: missing or invalid argument — require 'file' (string), 'line' (integer), and one of 'col' (integer) or 'symbol' (string)")))))))
(DTypeSig false "typeAtOneCol" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "TypeAt"))))))))
(DFunDef false "typeAtOneCol" ((PVar "prelude") (PVar "path") (PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPoint") (EVar "prelude")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col")) (arm (PCon "Some" (PVar "ty")) () (EApp (EVar "TypeIs") (EVar "ty"))) (arm (PCon "None") () (EApp (EVar "NoNameThere") (EApp (EApp (EApp (EVar "typeAtMissNote") (EVar "src")) (EVar "line")) (EVar "col"))))))
(DTypeSig false "typeAtMissNote" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "typeAtMissNote" ((PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EVar "lineTextAt") (EVar "src")) (EVar "line")) (arm (PCon "None") () (EApp (EVar "stringConcat") (EListLit (ELit (LString "no symbol at line ")) (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " col ")) (EApp (EVar "intToString") (EVar "col"))))) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "identifiersOnLine") (EVar "src")) (EVar "line"))) (DoLet false false (PVar "lead") (EMatch (EApp (EApp (EVar "find") (ELam ((PTuple PWild (PVar "at"))) (EBinOp "==" (EVar "at") (EVar "col")))) (EVar "names")) (arm (PCon "Some" (PTuple (PVar "name") PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString "no type is recorded for `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` at line ")))) (arm (PCon "None") () (ELit (LString "no symbol at line "))))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EVar "lead") (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " col ")) (EApp (EVar "intToString") (EVar "col")) (ELit (LString " — identifiers on this line: ")) (EApp (EVar "describeIdentifiers") (EVar "names")))))))))
(DTypeSig false "typeAtManyCols" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect ("IO") None (TyCon "TypeAt"))))))))))
(DFunDef false "typeAtManyCols" ((PVar "index") (PVar "prelude") (PVar "path") (PVar "src") (PVar "line") (PVar "symbol") (PVar "cols")) (EBlock (DoLet false false (PVar "header") (EApp (EVar "stringConcat") (EListLit (ELit (LString "'")) (EVar "symbol") (ELit (LString "' is ambiguous on line ")) (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " — ")) (EApp (EVar "intToString") (EApp (EVar "length") (EVar "cols"))) (ELit (LString " matches:"))))) (DoLet false false (PVar "answers") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPointsWithIndex") (EVar "index")) (EVar "prelude")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "cols"))) (DoLet false false (PVar "bodies") (EApp (EApp (EApp (EVar "zipWith") (EVar "typeAtColLine")) (EVar "cols")) (EVar "answers"))) (DoExpr (EApp (EVar "TypeIs") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EVar "header") (EVar "bodies")))))))
(DTypeSig false "typeAtColLine" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "typeAtColLine" ((PVar "col") (PCon "Some" (PVar "ty"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "  col ")) (EApp (EVar "intToString") (EVar "col")) (ELit (LString ": ")) (EVar "ty"))))
(DFunDef false "typeAtColLine" ((PVar "col") (PCon "None")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "  col ")) (EApp (EVar "intToString") (EVar "col")) (ELit (LString ": no symbol")))))
(DTypeSig true "runExplainTool" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "runExplainTool" ((PVar "prelude") (PVar "args")) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args"))) (EApp (EVar "not") (EApp (EVar "saysWhere") (EVar "args")))) (EMatch (EApp (EApp (EVar "explainReply") (EVar "prelude")) (EVar "args")) (arm (PCon "Ok" (PTuple (PVar "text") (PVar "doc"))) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Worded") (EVar "text")) (EVar "doc")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "toolArgError") (EVar "why")))) (EMatch (EApp (EApp (EVar "typeAt") (EVar "prelude")) (EVar "args")) (arm (PCon "TypeRefused" (PVar "reply")) () (EVar "reply")) (arm (PVar "found") () (EBlock (DoLet false false (PVar "explained") (EApp (EApp (EVar "explainReply") (EVar "prelude")) (EVar "args"))) (DoLet false false (PVar "dispatch") (EMatch (EVar "explained") (arm (PCon "Ok" (PTuple (PVar "text") (PVar "doc"))) ((GBool (EApp (EVar "saysDispatch") (EVar "doc")))) (EApp (EVar "Some") (ETuple (EVar "text") (EVar "doc")))) (arm PWild () (EVar "None")))) (DoLet false false (PTuple (PVar "errors") (PVar "refusals")) (EMatch (EVar "explained") (arm (PCon "Ok" (PTuple PWild (PVar "doc"))) () (ETuple (EApp (EApp (EVar "countIn") (ELit (LString "errorCount"))) (EVar "doc")) (EApp (EApp (EVar "countIn") (ELit (LString "targetRefusals"))) (EVar "doc")))) (arm (PCon "Err" PWild) () (ETuple (ELit (LInt 0)) (ELit (LInt 0)))))) (DoLet false false (PTuple (PVar "ownErrors") (PVar "firstErrors")) (EMatch (EVar "explained") (arm (PCon "Ok" (PTuple PWild (PVar "doc"))) () (ETuple (EApp (EVar "placeNotes") (EVar "doc")) (EApp (EApp (EVar "map") (EVar "errorAtLine")) (EApp (EApp (EVar "itemsIn") (ELit (LString "firstErrors"))) (EVar "doc"))))) (arm (PCon "Err" PWild) () (ETuple (EListLit) (EListLit))))) (DoExpr (EMatch (ETuple (EVar "found") (EVar "dispatch")) (arm (PTuple (PCon "TypeIs" (PVar "ty")) (PCon "None")) ((GBool (EBinOp ">" (EVar "errors") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "note") (EBinOp "++" (EBinOp "++" (ELit (LString "Note: the program has ")) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "errors") (ELit (LInt 1))) (ELit (LString "1 error")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "errors")))) (ELit (LString " errors")))))) (ELit (LString ", so `medaka check` refuses it, and a type given here is not one of a program that checks: an error can change a type anywhere. medaka_check lists the errors.")))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EVar "ty") (EBinOp "::" (EVar "note") (EVar "ownErrors"))))))))) (arm (PTuple (PCon "TypeIs" (PVar "ty")) (PCon "None")) ((GBool (EBinOp ">" (EVar "refusals") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "note") (EBinOp "++" (EBinOp "++" (ELit (LString "Note: the project's target profile refuses this program, so `medaka check` exits 1 on it with ")) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "refusals") (ELit (LInt 1))) (ELit (LString "1 error")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "refusals")))) (ELit (LString " errors")))))) (ELit (LString " that medaka_check lists. The type is as the check decided it.")))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString "")))))))) (arm (PTuple (PCon "TypeIs" (PVar "ty")) (PCon "Some" (PTuple (PVar "text") (PVar "doc")))) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Worded") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (EVar "ty"))) (ETuple (ELit (LString "dispatch")) (EVar "doc"))))))) (arm (PTuple (PCon "TypeIs" (PVar "ty")) (PCon "None")) () (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EVar "ty")))) (arm (PTuple (PCon "NoNameThere" PWild) (PCon "Some" (PTuple (PVar "text") (PVar "doc")))) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Worded") (EVar "text")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "dispatch")) (EVar "doc"))))))) (arm (PTuple (PCon "NoNameThere" (PVar "why")) (PCon "None")) ((GBool (EBinOp ">" (EVar "errors") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "count") (EIf (EBinOp "==" (EVar "errors") (ELit (LInt 1))) (ELit (LString "1 error")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "errors")))) (ELit (LString " errors"))))) (DoLet false false (PVar "note") (EMatch (EVar "firstErrors") (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "Note: the program has ")) (EApp (EVar "$core.display") (EVar "count"))) (ELit (LString ", which medaka_check lists.")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "Note: the program has ")) (EApp (EVar "$core.display") (EVar "count"))) (ELit (LString ", which medaka_check lists. A name has no type where an error stopped the analysis. The first:")))))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EVar "why") (EBinOp "::" (EVar "note") (EVar "firstErrors"))))))))) (arm (PTuple (PCon "NoNameThere" (PVar "why")) (PCon "None")) ((GBool (EBinOp ">" (EVar "refusals") (ELit (LInt 0))))) (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "\nNote: the project's target profile refuses this program, as medaka_check says.")))))) (arm (PTuple (PCon "NoNameThere" (PVar "why")) (PCon "None")) () (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EVar "why")))) (arm (PTuple (PCon "TypeRefused" (PVar "reply")) PWild) () (EVar "reply")))))))))
(DTypeSig false "errorHereLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "errorHereLine" ((PVar "d")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "message"))) (EVar "d")) (arm (PCon "Some" (PCon "JString" (PVar "message"))) () (EBinOp "++" (EBinOp "++" (ELit (LString "error here: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (arm PWild () (ELit (LString "error here")))))
(DTypeSig false "notesOf" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "notesOf" ((PVar "doc")) (EBlock (DoLet false true (PVar "listed") (ELam ((PVar "key")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "doc"))) (EVar "asArray"))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (EVar "errorHereLine")) (EApp (EVar "listed") (ELit (LString "diagnostics")))) (EApp (EApp (EVar "flatMap") (EVar "refusedLines")) (EApp (EVar "listed") (ELit (LString "refusedDeclarations"))))))))
(DTypeSig false "placeNotes" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "placeNotes" ((PVar "doc")) (EMatch (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "matches"))) (EVar "doc"))) (EVar "asArray"))) (arm (PList) () (EApp (EVar "notesOf") (EVar "doc"))) (arm (PVar "places") () (EBlock (DoLet false false (PVar "noted") (EApp (EApp (EVar "filterMap") (ELam ((PVar "place")) (EMatch (ETuple (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "col"))) (EVar "place"))) (EVar "asInt")) (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "place"))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "Some" (PVar "result"))) () (EMatch (EApp (EVar "notesOf") (EVar "result")) (arm (PList) () (EVar "None")) (arm (PVar "notes") () (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EVar "notes")) (EVar "col")))))) (arm PWild () (EVar "None"))))) (EVar "places"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "cols") (PVar "notes"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "At col ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "intToString")) (EVar "cols"))))) (ELit (LString ":"))) (EVar "notes")))) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EVar "sameNotes") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EVar "noted"))))))))))
(DTypeSig false "sameNotes" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))))
(DFunDef false "sameNotes" ((PList)) (EListLit))
(DFunDef false "sameNotes" ((PCons (PTuple (PVar "notes") (PVar "col")) (PVar "rest"))) (EMatch (EApp (EVar "sameNotes") (EVar "rest")) (arm (PCons (PTuple (PVar "cols") (PVar "same")) (PVar "more")) ((GBool (EBinOp "==" (EVar "same") (EVar "notes")))) (EBinOp "::" (ETuple (EBinOp "::" (EVar "col") (EVar "cols")) (EVar "same")) (EVar "more"))) (arm (PVar "others") () (EBinOp "::" (ETuple (EListLit (EVar "col")) (EVar "notes")) (EVar "others")))))
(DData Private "TypeAt" () ((variant "TypeIs" (ConPos (TyCon "String"))) (variant "NoNameThere" (ConPos (TyCon "String"))) (variant "TypeRefused" (ConPos (TyCon "ToolReply")))) ())
(DTypeSig false "countIn" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Int"))))
(DFunDef false "countIn" ((PVar "key") (PVar "doc")) (EBlock (DoLet false true (PVar "counted") (ELam ((PVar "d")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "d"))) (EVar "asInt")))) (DoLet false false (PVar "places") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "matches"))) (EVar "doc"))) (EVar "asArray")))) (DoExpr (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "orElse") (EApp (EVar "counted") (EVar "doc"))) (EApp (EVar "head") (EApp (EApp (EVar "filterMap") (ELam ((PVar "place")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "place"))) (EVar "counted")))) (EVar "places"))))))))
(DTypeSig false "itemsIn" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "itemsIn" ((PVar "key") (PVar "doc")) (EBlock (DoLet false true (PVar "listed") (ELam ((PVar "d")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "d"))) (EVar "asArray")))) (DoLet false false (PVar "places") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "matches"))) (EVar "doc"))) (EVar "asArray")))) (DoExpr (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "orElse") (EApp (EVar "listed") (EVar "doc"))) (EApp (EVar "head") (EApp (EApp (EVar "filterMap") (ELam ((PVar "place")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "place"))) (EVar "listed")))) (EVar "places"))))))))
(DTypeSig false "saysDispatch" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "saysDispatch" ((PVar "doc")) (EBlock (DoLet false true (PVar "dispatches") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EVar "get") (ELit (LString "answer"))) (EVar "d")) (EApp (EVar "Some") (EApp (EVar "JString") (ELit (LString "dispatches"))))))) (DoExpr (EBinOp "||" (EApp (EVar "dispatches") (EVar "doc")) (EApp (EApp (EVar "any") (ELam ((PVar "place")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "dispatches")) (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "place"))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "matches"))) (EVar "doc"))) (EVar "asArray"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "get" false) (mem "asInt" false) (mem "asArray" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "sortOn" false) (mem "zipWith" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("tools" "lsp_hover") ((mem "typeAtPoint" false) (mem "typeAtPointsWithIndex" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "mcp_dispatch") ((mem "errorAtLine" false) (mem "explainReply" false) (mem "isTokenOnLine" false) (mem "refusedLines" false) (mem "saysWhere" false))))
(DUse false (UseGroup ("tools" "mcp_navigation") ((mem "identifiersOnLine" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ToolReply" false) (mem "succeeded" false) (mem "toolArgError" false) (mem "cannotReadFile" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "intField" false))))
(DTypeSig false "fieldSymbol" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "fieldSymbol" ((PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "symbol"))) (EVar "args")) (arm (PCon "Some" (PLit (LString ""))) () (EVar "None")) (arm (PVar "other") () (EVar "other"))))
(DTypeSig false "lineTextAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "lineTextAt" ((PVar "src") (PVar "line")) (EApp (EApp (EApp (EVar "lineTextAtIndexed") (EApp (EVar "indexSource") (EVar "src"))) (EVar "src")) (EVar "line")))
(DTypeSig false "lineTextAtIndexed" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "lineTextAtIndexed" ((PVar "index") (PVar "src") (PVar "line")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "start")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EApp (EApp (EApp (EVar "lineTextEnd") (EApp (EVar "stringToChars") (EVar "src"))) (EApp (EVar "stringLength") (EVar "src"))) (EVar "start"))) (EVar "src")))) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LInt 0)))))
(DTypeSig false "lineTextEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lineTextEnd" ((PVar "arr") (PVar "len") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "len")) (EVar "len") (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\n"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\r")))) (EVar "i") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "symbolColumns" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "symbolColumns" ((PVar "src") (PVar "line") (PVar "symbol")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "name") (PVar "col"))) (EIf (EBinOp "==" (EVar "name") (EVar "symbol")) (EApp (EVar "Some") (EVar "col")) (EVar "None")))) (EApp (EApp (EVar "identifiersOnLine") (EVar "src")) (EVar "line"))))
(DTypeSig false "describeIdentifiers" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "String")))
(DFunDef false "describeIdentifiers" ((PList)) (ELit (LString "(none)")))
(DFunDef false "describeIdentifiers" ((PVar "ids")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "identColDesc")) (EVar "ids"))))
(DTypeSig false "identColDesc" (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "String")))
(DFunDef false "identColDesc" ((PVar "pair")) (EApp (EVar "stringConcat") (EListLit (EApp (EVar "fst") (EVar "pair")) (ELit (LString " (col ")) (EApp (EVar "intToString") (EApp (EVar "snd") (EVar "pair"))) (ELit (LString ")")))))
(DTypeSig false "typeAt" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "TypeAt")))))
(DFunDef false "typeAt" ((PVar "prelude") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "path")) (PCon "Some" (PVar "line"))) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "TypeRefused") (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_explain"))) (EVar "path")) (EVar "e")))) (arm (PCon "Ok" (PVar "src")) () (EMatch (ETuple (EApp (EApp (EVar "intField") (ELit (LString "col"))) (EVar "args")) (EApp (EVar "fieldSymbol") (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "Some" (PVar "symbol"))) () (EBlock (DoLet false false (PVar "nearest") (EApp (EVar "head") (EApp (EApp (EVar "sortOn") (ELam ((PVar "c")) (EApp (EMethodRef "abs") (EBinOp "-" (EVar "c") (EVar "col"))))) (EApp (EApp (EApp (EVar "symbolColumns") (EVar "src")) (EVar "line")) (EVar "symbol"))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNone") (EVar "nearest")) (EApp (EApp (EApp (EVar "isTokenOnLine") (EVar "src")) (EVar "line")) (EVar "symbol"))) (EApp (EVar "NoNameThere") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString "` on line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))))) (ELit (LString " of '"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "' is not a name, so it has no type here.")))) (EApp (EApp (EApp (EApp (EApp (EVar "typeAtOneCol") (EVar "prelude")) (EVar "path")) (EVar "src")) (EVar "line")) (EApp (EApp (EVar "optionOr") (EVar "col")) (EVar "nearest"))))))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "TypeRefused") (EApp (EVar "toolArgError") (ELit (LString "medaka_explain: missing argument — provide 'col' (integer) or 'symbol' (string)"))))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "None")) () (EApp (EApp (EApp (EApp (EApp (EVar "typeAtOneCol") (EVar "prelude")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "symbol"))) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "lineTextAtIndexed") (EMethodRef "index")) (EVar "src")) (EVar "line")) (arm (PCon "None") () (EApp (EVar "NoNameThere") (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka_explain: line ")) (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " does not exist in '")) (EVar "path") (ELit (LString "'")))))) (arm (PCon "Some" PWild) () (EMatch (EApp (EApp (EApp (EVar "symbolColumns") (EVar "src")) (EVar "line")) (EVar "symbol")) (arm (PList) () (EApp (EVar "NoNameThere") (EApp (EVar "stringConcat") (EListLit (ELit (LString "no identifier named '")) (EVar "symbol") (ELit (LString "' on line ")) (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " of '")) (EVar "path") (ELit (LString "' — identifiers on this line: ")) (EApp (EVar "describeIdentifiers") (EApp (EApp (EVar "identifiersOnLine") (EVar "src")) (EVar "line"))))))) (arm (PList (PVar "col")) () (EApp (EApp (EApp (EApp (EApp (EVar "typeAtOneCol") (EVar "prelude")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col"))) (arm (PVar "cols") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtManyCols") (EMethodRef "index")) (EVar "prelude")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "symbol")) (EVar "cols"))))))))))))) (arm PWild () (EApp (EVar "TypeRefused") (EApp (EVar "toolArgError") (ELit (LString "medaka_explain: missing or invalid argument — require 'file' (string), 'line' (integer), and one of 'col' (integer) or 'symbol' (string)")))))))
(DTypeSig false "typeAtOneCol" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "TypeAt"))))))))
(DFunDef false "typeAtOneCol" ((PVar "prelude") (PVar "path") (PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPoint") (EVar "prelude")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col")) (arm (PCon "Some" (PVar "ty")) () (EApp (EVar "TypeIs") (EVar "ty"))) (arm (PCon "None") () (EApp (EVar "NoNameThere") (EApp (EApp (EApp (EVar "typeAtMissNote") (EVar "src")) (EVar "line")) (EVar "col"))))))
(DTypeSig false "typeAtMissNote" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "typeAtMissNote" ((PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EVar "lineTextAt") (EVar "src")) (EVar "line")) (arm (PCon "None") () (EApp (EVar "stringConcat") (EListLit (ELit (LString "no symbol at line ")) (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " col ")) (EApp (EVar "intToString") (EVar "col"))))) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "identifiersOnLine") (EVar "src")) (EVar "line"))) (DoLet false false (PVar "lead") (EMatch (EApp (EApp (EDictApp "find") (ELam ((PTuple PWild (PVar "at"))) (EBinOp "==" (EVar "at") (EVar "col")))) (EVar "names")) (arm (PCon "Some" (PTuple (PVar "name") PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString "no type is recorded for `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` at line ")))) (arm (PCon "None") () (ELit (LString "no symbol at line "))))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EVar "lead") (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " col ")) (EApp (EVar "intToString") (EVar "col")) (ELit (LString " — identifiers on this line: ")) (EApp (EVar "describeIdentifiers") (EVar "names")))))))))
(DTypeSig false "typeAtManyCols" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect ("IO") None (TyCon "TypeAt"))))))))))
(DFunDef false "typeAtManyCols" ((PVar "index") (PVar "prelude") (PVar "path") (PVar "src") (PVar "line") (PVar "symbol") (PVar "cols")) (EBlock (DoLet false false (PVar "header") (EApp (EVar "stringConcat") (EListLit (ELit (LString "'")) (EVar "symbol") (ELit (LString "' is ambiguous on line ")) (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " — ")) (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "cols"))) (ELit (LString " matches:"))))) (DoLet false false (PVar "answers") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPointsWithIndex") (EMethodRef "index")) (EVar "prelude")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "cols"))) (DoLet false false (PVar "bodies") (EApp (EApp (EApp (EVar "zipWith") (EVar "typeAtColLine")) (EVar "cols")) (EVar "answers"))) (DoExpr (EApp (EVar "TypeIs") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EVar "header") (EVar "bodies")))))))
(DTypeSig false "typeAtColLine" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "typeAtColLine" ((PVar "col") (PCon "Some" (PVar "ty"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "  col ")) (EApp (EVar "intToString") (EVar "col")) (ELit (LString ": ")) (EVar "ty"))))
(DFunDef false "typeAtColLine" ((PVar "col") (PCon "None")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "  col ")) (EApp (EVar "intToString") (EVar "col")) (ELit (LString ": no symbol")))))
(DTypeSig true "runExplainTool" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "runExplainTool" ((PVar "prelude") (PVar "args")) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args"))) (EApp (EVar "not") (EApp (EVar "saysWhere") (EVar "args")))) (EMatch (EApp (EApp (EVar "explainReply") (EVar "prelude")) (EVar "args")) (arm (PCon "Ok" (PTuple (PVar "text") (PVar "doc"))) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Worded") (EVar "text")) (EVar "doc")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "toolArgError") (EVar "why")))) (EMatch (EApp (EApp (EVar "typeAt") (EVar "prelude")) (EVar "args")) (arm (PCon "TypeRefused" (PVar "reply")) () (EVar "reply")) (arm (PVar "found") () (EBlock (DoLet false false (PVar "explained") (EApp (EApp (EVar "explainReply") (EVar "prelude")) (EVar "args"))) (DoLet false false (PVar "dispatch") (EMatch (EVar "explained") (arm (PCon "Ok" (PTuple (PVar "text") (PVar "doc"))) ((GBool (EApp (EVar "saysDispatch") (EVar "doc")))) (EApp (EVar "Some") (ETuple (EVar "text") (EVar "doc")))) (arm PWild () (EVar "None")))) (DoLet false false (PTuple (PVar "errors") (PVar "refusals")) (EMatch (EVar "explained") (arm (PCon "Ok" (PTuple PWild (PVar "doc"))) () (ETuple (EApp (EApp (EVar "countIn") (ELit (LString "errorCount"))) (EVar "doc")) (EApp (EApp (EVar "countIn") (ELit (LString "targetRefusals"))) (EVar "doc")))) (arm (PCon "Err" PWild) () (ETuple (ELit (LInt 0)) (ELit (LInt 0)))))) (DoLet false false (PTuple (PVar "ownErrors") (PVar "firstErrors")) (EMatch (EVar "explained") (arm (PCon "Ok" (PTuple PWild (PVar "doc"))) () (ETuple (EApp (EVar "placeNotes") (EVar "doc")) (EApp (EApp (EMethodRef "map") (EVar "errorAtLine")) (EApp (EApp (EVar "itemsIn") (ELit (LString "firstErrors"))) (EVar "doc"))))) (arm (PCon "Err" PWild) () (ETuple (EListLit) (EListLit))))) (DoExpr (EMatch (ETuple (EVar "found") (EVar "dispatch")) (arm (PTuple (PCon "TypeIs" (PVar "ty")) (PCon "None")) ((GBool (EBinOp ">" (EVar "errors") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "note") (EBinOp "++" (EBinOp "++" (ELit (LString "Note: the program has ")) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "errors") (ELit (LInt 1))) (ELit (LString "1 error")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "errors")))) (ELit (LString " errors")))))) (ELit (LString ", so `medaka check` refuses it, and a type given here is not one of a program that checks: an error can change a type anywhere. medaka_check lists the errors.")))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EVar "ty") (EBinOp "::" (EVar "note") (EVar "ownErrors"))))))))) (arm (PTuple (PCon "TypeIs" (PVar "ty")) (PCon "None")) ((GBool (EBinOp ">" (EVar "refusals") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "note") (EBinOp "++" (EBinOp "++" (ELit (LString "Note: the project's target profile refuses this program, so `medaka check` exits 1 on it with ")) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "refusals") (ELit (LInt 1))) (ELit (LString "1 error")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "refusals")))) (ELit (LString " errors")))))) (ELit (LString " that medaka_check lists. The type is as the check decided it.")))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString "")))))))) (arm (PTuple (PCon "TypeIs" (PVar "ty")) (PCon "Some" (PTuple (PVar "text") (PVar "doc")))) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Worded") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (EVar "ty"))) (ETuple (ELit (LString "dispatch")) (EVar "doc"))))))) (arm (PTuple (PCon "TypeIs" (PVar "ty")) (PCon "None")) () (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EVar "ty")))) (arm (PTuple (PCon "NoNameThere" PWild) (PCon "Some" (PTuple (PVar "text") (PVar "doc")))) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Worded") (EVar "text")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "dispatch")) (EVar "doc"))))))) (arm (PTuple (PCon "NoNameThere" (PVar "why")) (PCon "None")) ((GBool (EBinOp ">" (EVar "errors") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "count") (EIf (EBinOp "==" (EVar "errors") (ELit (LInt 1))) (ELit (LString "1 error")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "errors")))) (ELit (LString " errors"))))) (DoLet false false (PVar "note") (EMatch (EVar "firstErrors") (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "Note: the program has ")) (EApp (EVar "$core.display") (EDictApp "count"))) (ELit (LString ", which medaka_check lists.")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "Note: the program has ")) (EApp (EVar "$core.display") (EDictApp "count"))) (ELit (LString ", which medaka_check lists. A name has no type where an error stopped the analysis. The first:")))))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EVar "why") (EBinOp "::" (EVar "note") (EVar "firstErrors"))))))))) (arm (PTuple (PCon "NoNameThere" (PVar "why")) (PCon "None")) ((GBool (EBinOp ">" (EVar "refusals") (ELit (LInt 0))))) (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "\nNote: the project's target profile refuses this program, as medaka_check says.")))))) (arm (PTuple (PCon "NoNameThere" (PVar "why")) (PCon "None")) () (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EVar "why")))) (arm (PTuple (PCon "TypeRefused" (PVar "reply")) PWild) () (EVar "reply")))))))))
(DTypeSig false "errorHereLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "errorHereLine" ((PVar "d")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "message"))) (EVar "d")) (arm (PCon "Some" (PCon "JString" (PVar "message"))) () (EBinOp "++" (EBinOp "++" (ELit (LString "error here: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (arm PWild () (ELit (LString "error here")))))
(DTypeSig false "notesOf" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "notesOf" ((PVar "doc")) (EBlock (DoLet false true (PVar "listed") (ELam ((PVar "key")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "doc"))) (EVar "asArray"))))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "errorHereLine")) (EApp (EVar "listed") (ELit (LString "diagnostics")))) (EApp (EApp (EDictApp "flatMap") (EVar "refusedLines")) (EApp (EVar "listed") (ELit (LString "refusedDeclarations"))))))))
(DTypeSig false "placeNotes" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "placeNotes" ((PVar "doc")) (EMatch (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "matches"))) (EVar "doc"))) (EVar "asArray"))) (arm (PList) () (EApp (EVar "notesOf") (EVar "doc"))) (arm (PVar "places") () (EBlock (DoLet false false (PVar "noted") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "place")) (EMatch (ETuple (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "col"))) (EVar "place"))) (EVar "asInt")) (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "place"))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "Some" (PVar "result"))) () (EMatch (EApp (EVar "notesOf") (EVar "result")) (arm (PList) () (EVar "None")) (arm (PVar "notes") () (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EVar "notes")) (EVar "col")))))) (arm PWild () (EVar "None"))))) (EVar "places"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "cols") (PVar "notes"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "At col ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EVar "cols"))))) (ELit (LString ":"))) (EVar "notes")))) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EVar "sameNotes") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EVar "noted"))))))))))
(DTypeSig false "sameNotes" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))))
(DFunDef false "sameNotes" ((PList)) (EListLit))
(DFunDef false "sameNotes" ((PCons (PTuple (PVar "notes") (PVar "col")) (PVar "rest"))) (EMatch (EApp (EVar "sameNotes") (EVar "rest")) (arm (PCons (PTuple (PVar "cols") (PVar "same")) (PVar "more")) ((GBool (EBinOp "==" (EVar "same") (EVar "notes")))) (EBinOp "::" (ETuple (EBinOp "::" (EVar "col") (EVar "cols")) (EVar "same")) (EVar "more"))) (arm (PVar "others") () (EBinOp "::" (ETuple (EListLit (EVar "col")) (EVar "notes")) (EVar "others")))))
(DData Private "TypeAt" () ((variant "TypeIs" (ConPos (TyCon "String"))) (variant "NoNameThere" (ConPos (TyCon "String"))) (variant "TypeRefused" (ConPos (TyCon "ToolReply")))) ())
(DTypeSig false "countIn" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Int"))))
(DFunDef false "countIn" ((PVar "key") (PVar "doc")) (EBlock (DoLet false true (PVar "counted") (ELam ((PVar "d")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "d"))) (EVar "asInt")))) (DoLet false false (PVar "places") (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "matches"))) (EVar "doc"))) (EVar "asArray")))) (DoExpr (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EMethodRef "orElse") (EApp (EVar "counted") (EVar "doc"))) (EApp (EVar "head") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "place")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "place"))) (EVar "counted")))) (EVar "places"))))))))
(DTypeSig false "itemsIn" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "itemsIn" ((PVar "key") (PVar "doc")) (EBlock (DoLet false true (PVar "listed") (ELam ((PVar "d")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "d"))) (EVar "asArray")))) (DoLet false false (PVar "places") (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "matches"))) (EVar "doc"))) (EVar "asArray")))) (DoExpr (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "orElse") (EApp (EVar "listed") (EVar "doc"))) (EApp (EVar "head") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "place")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "place"))) (EVar "listed")))) (EVar "places"))))))))
(DTypeSig false "saysDispatch" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "saysDispatch" ((PVar "doc")) (EBlock (DoLet false true (PVar "dispatches") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EVar "get") (ELit (LString "answer"))) (EVar "d")) (EApp (EVar "Some") (EApp (EVar "JString") (ELit (LString "dispatches"))))))) (DoExpr (EBinOp "||" (EApp (EVar "dispatches") (EVar "doc")) (EApp (EApp (EDictApp "any") (ELam ((PVar "place")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "dispatches")) (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "place"))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "matches"))) (EVar "doc"))) (EVar "asArray"))))))))
