# META
source_lines=318
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_summary.mdk — an MCP tool's JSON answer as text.
--
-- Each function reads the document a tool returns as structuredContent and
-- says the same thing in lines a person or a model can act on without it: codes,
-- ranges, messages and fixes. Nothing is cut off. Two things are shortened, and
-- are whole in the document: files with no diagnostics are counted, not named,
-- and doctests that passed are listed by line.
import json.{Json(..), asArray, asInt, asString, get, render}
import list.{groupBy, partition}
import string.{contains, replaceAll}
import support.util.{joinWith}

-- # Reading a document

textField : String -> Json -> Option String
textField key j = andThen (get key j) asString

textOr : String -> String -> Json -> String
textOr absent key j = optionOr absent (textField key j)

intField : String -> Json -> Option Int
intField key j = andThen (get key j) asInt

countField : String -> Json -> Int
countField key j = optionOr 0 (intField key j)

items : String -> Json -> List Json
items key j = option [] toList (andThen (get key j) asArray)

isSet : String -> Json -> Bool
isSet key j = get key j == Some (JBool True)

-- # Wording

counted : Int -> String -> String
counted 1 noun = "1 \{noun}"
counted n noun = "\{n} \{noun}s"

positionsNote : String
positionsNote = "Lines and columns are zero-based (UTF-16)."

-- A multi-line message stays inside its own entry.
indented : String -> String
indented text = replaceAll "\n" "\n  " text

positionText : Json -> String
positionText p = match (intField "line" p, intField "character" p)
  (Some line, Some col) => "\{line}:\{col}"
  _ => "?"

rangeText : Json -> Option String
rangeText j = do
  start <- get "start" j
  end <- get "end" j
  Some "\{positionText start}-\{positionText end}"

rangeOf : Json -> Option String
rangeOf j = andThen (get "range" j) rangeText

locationText : Json -> String
locationText location =
  "\{textOr "?" "uri" location}:\{optionOr "?" (rangeOf location)}"

-- # Diagnostics

{- | A `{"files": [{"file", "diagnostics"}]}` document. -}
export
diagnosticsSummary : Json -> String
diagnosticsSummary doc =
  let files = items "files" doc
  match filter (file => not (isEmpty (items "diagnostics" file))) files
    [] if isEmpty files => "Nothing was checked: no file was given."
    [] => "No diagnostics\{cleanScope files}."
    faulty =>
      let found = flatMap (items "diagnostics") faulty
      let clean = length files - length faulty
      let rest =
        if clean == 0 then "" else " \{counted clean "other file"} had none."
      joinWith
        "\n"
        ("\{severityCounts found}.\{rest} \{positionsNote}"
          :: flatMap fileLines faulty)

cleanScope : List Json -> String
cleanScope [] = ""
cleanScope [file] = " in \{textOr "?" "file" file}"
cleanScope files = " in \{length files} files (named in `files`)"

severityCounts : List Json -> String
severityCounts diagnostics =
  let errors = count isErrorDiagnostic diagnostics
  let warnings = length diagnostics - errors
  match (errors, warnings)
    (_, 0) => counted errors "error"
    (0, _) => counted warnings "warning"
    _ => "\{counted errors "error"}, \{counted warnings "warning"}"

isErrorDiagnostic : Json -> Bool
isErrorDiagnostic d = intField "severity" d == Some 1

fileLines : Json -> List String
fileLines file =
  flatMap (diagnosticLines (textOr "?" "file" file)) (items "diagnostics" file)

diagnosticLines : String -> Json -> List String
diagnosticLines path d =
  let place = option "\{path} (no position)" (r => "\{path}:\{r}") (rangeOf d)
  let severity = if isErrorDiagnostic d then "error" else "warning"
  let message = textOr "" "message" d
  let help = match textField "help" d
    Some text if not (contains text message) => ["  help: \{indented text}"]
    _ => []
  "\{place} \{severity} \{textOr "?" "code" d}: \{indented message}"
    :: help ++ option [] (fix => [fixLine fix]) (get "fix" d)

-- A fix is one `{range, replacement}` or an `edits` list of them that apply
-- together.
fixLine : Json -> String
fixLine fix =
  let edits = match get "edits" fix
    None => [fix]
    Some _ => items "edits" fix
  let kind = option "" (text => " (\{text})") (textField "applicability" fix)
  "  fix\{kind}: \{joinWith "; " (map editText edits)}"

editText : Json -> String
editText edit =
  let replacement = render (JString (textOr "" "replacement" edit))
  "replace \{optionOr "?" (rangeOf edit)} with \{replacement}"

-- # Tests

{- | A medaka_test report. -}
export
testSummary : Json -> String
testSummary doc =
  let file = textOr "?" "file" doc
  let engine = engineText (textOr "?" "engine" doc)
  let skipped =
    if isSet "typecheckSkipped" doc then " It was not typechecked." else ""
  match textField "typeError" doc
    Some failure =>
      joinWith
        "\n"
        ("\{file}: FAILED before any test ran."
          :: (match items "typeDiagnostics" doc
            [] => [failure]
            files => positionsNote :: flatMap fileLines files))
    None =>
      joinWith
        "\n"
        ("\{file}: \{outcome doc} under \{engine}.\{skipped} `test` declarations were not run. Doctest lines are zero-based."
          :: exampleLines (option [] (items "examples") (get "doctests" doc))
            ++ map propertyLine (items "properties" doc))

engineText : String -> String
engineText "eval" = "eval (the interpreter, not the native backend)"
engineText name = "the \{name} engine"

outcome : Json -> String
outcome doc = match get "summary" doc
  None => "no summary"
  Some summary =>
    let passed = countField "passed" summary
    let failed = countField "failed" summary
    let held = countField "knownRed" summary
    let verdict =
      if not (isSet "ok" summary) then
        "FAILED"
      else if passed + held == 0 then
        "nothing to run"
      else
        "ok"
    let known = if held == 0 then "" else ", \{held} known red"
    "\{verdict}, \{passed} passed, \{failed} failed\{known}"

exampleLines : List Json -> List String
exampleLines examples =
  let (passed, others) =
    partition (e => textField "status" e == Some "pass") examples
  let passedLine = match passed
    [] => []
    _ => [
      "doctests passed, by line: \{joinWith ", " (map exampleLineNumber passed)}",
    ]
  flatMap failedExampleLines others ++ passedLine

exampleLineNumber : Json -> String
exampleLineNumber e = option "?" display (intField "line" e)

failedExampleLines : Json -> List String
failedExampleLines e =
  "doctest at line \{exampleLineNumber e} \{textOr "?" "status" e}: \{indented (textOr "" "input" e)}"
    :: flatMap
      (key =>
        option [] (text => ["  \{key}: \{indented text}"]) (textField key e))
      ["expected", "actual", "detail"]

propertyLine : Json -> String
propertyLine p =
  let status = textOr "?" "status" p
  let raw = match textField "rawStatus" p
    Some text if text /= status => ", ran as \{text}"
    _ => ""
  let kind = match get "failureKind" p
    None | Some JNull => ""
    Some why => ", \{render why}"
  let issue = option "" (n => ", issue #\{n}") (intField "issue" p)
  let detail = match textOr "" "detail" p
    "" => ""
    text => ": \{indented text}"
  let pin = option "" (text => "\n  pin: \{indented text}") (textField "pin" p)
  "property \{render (JString (textOr "?" "name" p))} \{status}\{raw}\{kind}\{issue}\{detail} (seed \{countField "seed" p}, cases \{countField "cases" p})\{pin}"

-- # Symbols and positions

{- | A medaka_symbols outline. -}
export
outlineSummary : Json -> String
outlineSummary doc =
  let symbols = items "symbols" doc
  let uri = option "?" (textOr "?" "uri") (get "origin" doc)
  let partial = match textField "completeness" doc
    Some "partial" => [
      "PARTIAL (\{textOr "?" "stop" doc}): the source was not read to its end, so declarations may be missing.",
    ]
    _ => []
  joinWith
    "\n"
    ("\{counted (length symbols) "declaration"} in \{uri}. \{positionsNote}"
      :: partial
        ++ map regionLine (items "invalidRegions" doc)
        ++ flatMap (diagnosticLines uri) (items "diagnostics" doc)
        ++ flatMap (symbolLines "") symbols)

regionLine : Json -> String
regionLine region =
  "not read: \{optionOr "?" (rangeText region)} (\{textOr "?" "reason" region})"

-- A name's own position is given where the declaration does not start with it.
symbolLines : String -> Json -> List String
symbolLines indent symbol =
  let kind = option "?" symbolKind (intField "kind" symbol)
  let start = startOf "range" symbol
  let named = match startOf "selectionRange" symbol
    Some at if Some at /= start => ", name at \{at}"
    _ => ""
  "\{indent}\{textOr "?" "name" symbol} (\{kind}) \{optionOr "?" (rangeOf symbol)}\{named}"
    :: flatMap (symbolLines "\{indent}  ") (items "children" symbol)

startOf : String -> Json -> Option String
startOf key symbol = do
  range <- get key symbol
  map positionText (get "start" range)

-- The LSP symbol kinds `tools.syntax_queries` gives Medaka's declarations.
symbolKind : Int -> String
symbolKind 5 = "impl"
symbolKind 6 = "method"
symbolKind 8 = "field"
symbolKind 10 = "data"
symbolKind 11 = "interface"
symbolKind 12 = "function"
symbolKind 13 = "signature"
symbolKind 22 = "constructor"
symbolKind 23 = "newtype"
symbolKind 24 = "effect"
symbolKind 26 = "type alias"
symbolKind other = "symbol kind \{other}"

{- | A medaka_definition answer: `locations`, or `matches` with a note or one
   entry per column. -}
export
definitionSummary : Json -> String
definitionSummary doc = match get "locations" doc
  Some _ =>
    "Defined at \{joinWith ", " (map locationText (items "locations" doc))}. \{positionsNote}"
  None if isSet "ambiguous" doc =>
    joinWith
      "\n"
      ("'\{textOr "?" "symbol" doc}' is on the line more than once. \{positionsNote}"
        :: map matchLine (items "matches" doc))
  None =>
    let hint = match get "identifiersOnLine" doc
      None => ""
      Some _ =>
        " Identifiers on the line: \{identifiersText (items "identifiersOnLine" doc)}."
    "\{textOr "no definition found" "note" doc}.\{hint}"

matchLine : Json -> String
matchLine found =
  let place = match items "result" found
    [] => "no definition in this file"
    locations => joinWith ", " (map locationText locations)
  "col \{countField "col" found}: \{place}"

identifiersText : List Json -> String
identifiersText [] = "(none)"
identifiersText ids =
  joinWith
    ", "
    (map (i => "\{textOr "?" "name" i} (col \{countField "col" i})") ids)

{- | A medaka_references answer, one line per run of uses in one file. -}
export
referencesSummary : Json -> String
referencesSummary doc =
  let locations = items "locations" doc
  let runs = groupBy (a b => textField "uri" a == textField "uri" b) locations
  joinWith
    "\n"
    ("\{counted (length locations) "reference"}. \{positionsNote}"
      :: map referenceLine runs)

referenceLine : List Json -> String
referenceLine [] = ""
referenceLine (uses@(first :: _)) =
  "\{textOr "?" "uri" first}: \{joinWith ", " (map (use => optionOr "?" (rangeOf use)) uses)}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asArray" false) (mem "asInt" false) (mem "asString" false) (mem "get" false) (mem "render" false))))
(DUse false (UseGroup ("list") ((mem "groupBy" false) (mem "partition" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "replaceAll" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DTypeSig false "textField" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "textField" ((PVar "key") (PVar "j")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (EVar "asString")))
(DTypeSig false "textOr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "String")))))
(DFunDef false "textOr" ((PVar "absent") (PVar "key") (PVar "j")) (EApp (EApp (EVar "optionOr") (EVar "absent")) (EApp (EApp (EVar "textField") (EVar "key")) (EVar "j"))))
(DTypeSig false "intField" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "intField" ((PVar "key") (PVar "j")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (EVar "asInt")))
(DTypeSig false "countField" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Int"))))
(DFunDef false "countField" ((PVar "key") (PVar "j")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "intField") (EVar "key")) (EVar "j"))))
(DTypeSig false "items" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "items" ((PVar "key") (PVar "j")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (EVar "asArray"))))
(DTypeSig false "isSet" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Bool"))))
(DFunDef false "isSet" ((PVar "key") (PVar "j")) (EBinOp "==" (EApp (EApp (EVar "get") (EVar "key")) (EVar "j")) (EApp (EVar "Some") (EApp (EVar "JBool") (EVar "True")))))
(DTypeSig false "counted" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "counted" ((PLit (LInt 1)) (PVar "noun")) (EBinOp "++" (EBinOp "++" (ELit (LString "1 ")) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString ""))))
(DFunDef false "counted" ((PVar "n") (PVar "noun")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString "s"))))
(DTypeSig false "positionsNote" (TyCon "String"))
(DFunDef false "positionsNote" () (ELit (LString "Lines and columns are zero-based (UTF-16).")))
(DTypeSig false "indented" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "indented" ((PVar "text")) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "\n"))) (ELit (LString "\n  "))) (EVar "text")))
(DTypeSig false "positionText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "positionText" ((PVar "p")) (EMatch (ETuple (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "p")) (EApp (EApp (EVar "intField") (ELit (LString "character"))) (EVar "p"))) (arm (PTuple (PCon "Some" (PVar "line")) (PCon "Some" (PVar "col"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString "")))) (arm PWild () (ELit (LString "?")))))
(DTypeSig false "rangeText" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "rangeText" ((PVar "j")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "start"))) (EVar "j"))) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "end"))) (EVar "j"))) (ELam ((PVar "end")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "positionText") (EVar "start")))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EVar "positionText") (EVar "end")))) (ELit (LString "")))))))))
(DTypeSig false "rangeOf" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "rangeOf" ((PVar "j")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "range"))) (EVar "j"))) (EVar "rangeText")))
(DTypeSig false "locationText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "locationText" ((PVar "location")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "uri"))) (EVar "location")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EVar "rangeOf") (EVar "location"))))) (ELit (LString ""))))
(DTypeSig true "diagnosticsSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "diagnosticsSummary" ((PVar "doc")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EVar "items") (ELit (LString "files"))) (EVar "doc"))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "file")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EVar "items") (ELit (LString "diagnostics"))) (EVar "file")))))) (EVar "files")) (arm (PList) ((GBool (EApp (EVar "isEmpty") (EVar "files")))) (ELit (LString "Nothing was checked: no file was given."))) (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "No diagnostics")) (EApp (EVar "$core.display") (EApp (EVar "cleanScope") (EVar "files")))) (ELit (LString ".")))) (arm (PVar "faulty") () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "flatMap") (EApp (EVar "items") (ELit (LString "diagnostics")))) (EVar "faulty"))) (DoLet false false (PVar "clean") (EBinOp "-" (EApp (EVar "length") (EVar "files")) (EApp (EVar "length") (EVar "faulty")))) (DoLet false false (PVar "rest") (EIf (EBinOp "==" (EVar "clean") (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "clean")) (ELit (LString "other file"))))) (ELit (LString " had none."))))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "severityCounts") (EVar "found")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "positionsNote"))) (ELit (LString ""))) (EApp (EApp (EVar "flatMap") (EVar "fileLines")) (EVar "faulty")))))))))))
(DTypeSig false "cleanScope" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "String")))
(DFunDef false "cleanScope" ((PList)) (ELit (LString "")))
(DFunDef false "cleanScope" ((PList (PVar "file"))) (EBinOp "++" (EBinOp "++" (ELit (LString " in ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "file"))) (EVar "file")))) (ELit (LString ""))))
(DFunDef false "cleanScope" ((PVar "files")) (EBinOp "++" (EBinOp "++" (ELit (LString " in ")) (EApp (EVar "$core.display") (EApp (EVar "length") (EVar "files")))) (ELit (LString " files (named in `files`)"))))
(DTypeSig false "severityCounts" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "String")))
(DFunDef false "severityCounts" ((PVar "diagnostics")) (EBlock (DoLet false false (PVar "errors") (EApp (EApp (EVar "count") (EVar "isErrorDiagnostic")) (EVar "diagnostics"))) (DoLet false false (PVar "warnings") (EBinOp "-" (EApp (EVar "length") (EVar "diagnostics")) (EVar "errors"))) (DoExpr (EMatch (ETuple (EVar "errors") (EVar "warnings")) (arm (PTuple PWild (PLit (LInt 0))) () (EApp (EApp (EVar "counted") (EVar "errors")) (ELit (LString "error")))) (arm (PTuple (PLit (LInt 0)) PWild) () (EApp (EApp (EVar "counted") (EVar "warnings")) (ELit (LString "warning")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "errors")) (ELit (LString "error"))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "warnings")) (ELit (LString "warning"))))) (ELit (LString ""))))))))
(DTypeSig false "isErrorDiagnostic" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "isErrorDiagnostic" ((PVar "d")) (EBinOp "==" (EApp (EApp (EVar "intField") (ELit (LString "severity"))) (EVar "d")) (EApp (EVar "Some") (ELit (LInt 1)))))
(DTypeSig false "fileLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fileLines" ((PVar "file")) (EApp (EApp (EVar "flatMap") (EApp (EVar "diagnosticLines") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "file"))) (EVar "file")))) (EApp (EApp (EVar "items") (ELit (LString "diagnostics"))) (EVar "file"))))
(DTypeSig false "diagnosticLines" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "diagnosticLines" ((PVar "path") (PVar "d")) (EBlock (DoLet false false (PVar "place") (EApp (EApp (EApp (EVar "option") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " (no position)")))) (ELam ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ""))))) (EApp (EVar "rangeOf") (EVar "d")))) (DoLet false false (PVar "severity") (EIf (EApp (EVar "isErrorDiagnostic") (EVar "d")) (ELit (LString "error")) (ELit (LString "warning")))) (DoLet false false (PVar "message") (EApp (EApp (EApp (EVar "textOr") (ELit (LString ""))) (ELit (LString "message"))) (EVar "d"))) (DoLet false false (PVar "help") (EMatch (EApp (EApp (EVar "textField") (ELit (LString "help"))) (EVar "d")) (arm (PCon "Some" (PVar "text")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "text")) (EVar "message"))))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  help: ")) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString ""))))) (arm PWild () (EListLit)))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "severity"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "code"))) (EVar "d")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "message")))) (ELit (LString ""))) (EBinOp "++" (EVar "help") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "fix")) (EListLit (EApp (EVar "fixLine") (EVar "fix"))))) (EApp (EApp (EVar "get") (ELit (LString "fix"))) (EVar "d"))))))))
(DTypeSig false "fixLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "fixLine" ((PVar "fix")) (EBlock (DoLet false false (PVar "edits") (EMatch (EApp (EApp (EVar "get") (ELit (LString "edits"))) (EVar "fix")) (arm (PCon "None") () (EListLit (EVar "fix"))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "items") (ELit (LString "edits"))) (EVar "fix"))))) (DoLet false false (PVar "kind") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "text")) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ")"))))) (EApp (EApp (EVar "textField") (ELit (LString "applicability"))) (EVar "fix")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  fix")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "; "))) (EApp (EApp (EVar "map") (EVar "editText")) (EVar "edits"))))) (ELit (LString ""))))))
(DTypeSig false "editText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "editText" ((PVar "edit")) (EBlock (DoLet false false (PVar "replacement") (EApp (EVar "render") (EApp (EVar "JString") (EApp (EApp (EApp (EVar "textOr") (ELit (LString ""))) (ELit (LString "replacement"))) (EVar "edit"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "replace ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EVar "rangeOf") (EVar "edit"))))) (ELit (LString " with "))) (EApp (EVar "$core.display") (EVar "replacement"))) (ELit (LString ""))))))
(DTypeSig true "testSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "testSummary" ((PVar "doc")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "file"))) (EVar "doc"))) (DoLet false false (PVar "engine") (EApp (EVar "engineText") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "engine"))) (EVar "doc")))) (DoLet false false (PVar "skipped") (EIf (EApp (EApp (EVar "isSet") (ELit (LString "typecheckSkipped"))) (EVar "doc")) (ELit (LString " It was not typechecked.")) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "textField") (ELit (LString "typeError"))) (EVar "doc")) (arm (PCon "Some" (PVar "failure")) () (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": FAILED before any test ran."))) (EMatch (EApp (EApp (EVar "items") (ELit (LString "typeDiagnostics"))) (EVar "doc")) (arm (PList) () (EListLit (EVar "failure"))) (arm (PVar "files") () (EBinOp "::" (EVar "positionsNote") (EApp (EApp (EVar "flatMap") (EVar "fileLines")) (EVar "files")))))))) (arm (PCon "None") () (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "outcome") (EVar "doc")))) (ELit (LString " under "))) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "skipped"))) (ELit (LString " `test` declarations were not run. Doctest lines are zero-based."))) (EBinOp "++" (EApp (EVar "exampleLines") (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "items") (ELit (LString "examples")))) (EApp (EApp (EVar "get") (ELit (LString "doctests"))) (EVar "doc")))) (EApp (EApp (EVar "map") (EVar "propertyLine")) (EApp (EApp (EVar "items") (ELit (LString "properties"))) (EVar "doc")))))))))))
(DTypeSig false "engineText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "engineText" ((PLit (LString "eval"))) (ELit (LString "eval (the interpreter, not the native backend)")))
(DFunDef false "engineText" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " engine"))))
(DTypeSig false "outcome" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "outcome" ((PVar "doc")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "summary"))) (EVar "doc")) (arm (PCon "None") () (ELit (LString "no summary"))) (arm (PCon "Some" (PVar "summary")) () (EBlock (DoLet false false (PVar "passed") (EApp (EApp (EVar "countField") (ELit (LString "passed"))) (EVar "summary"))) (DoLet false false (PVar "failed") (EApp (EApp (EVar "countField") (ELit (LString "failed"))) (EVar "summary"))) (DoLet false false (PVar "held") (EApp (EApp (EVar "countField") (ELit (LString "knownRed"))) (EVar "summary"))) (DoLet false false (PVar "verdict") (EIf (EApp (EVar "not") (EApp (EApp (EVar "isSet") (ELit (LString "ok"))) (EVar "summary"))) (ELit (LString "FAILED")) (EIf (EBinOp "==" (EBinOp "+" (EVar "passed") (EVar "held")) (ELit (LInt 0))) (ELit (LString "nothing to run")) (ELit (LString "ok"))))) (DoLet false false (PVar "known") (EIf (EBinOp "==" (EVar "held") (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EVar "held"))) (ELit (LString " known red"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "verdict"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "passed"))) (ELit (LString " passed, "))) (EApp (EVar "$core.display") (EVar "failed"))) (ELit (LString " failed"))) (EApp (EVar "$core.display") (EVar "known"))) (ELit (LString ""))))))))
(DTypeSig false "exampleLines" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exampleLines" ((PVar "examples")) (EBlock (DoLet false false (PTuple (PVar "passed") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "e")) (EBinOp "==" (EApp (EApp (EVar "textField") (ELit (LString "status"))) (EVar "e")) (EApp (EVar "Some") (ELit (LString "pass")))))) (EVar "examples"))) (DoLet false false (PVar "passedLine") (EMatch (EVar "passed") (arm (PList) () (EListLit)) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "doctests passed, by line: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "exampleLineNumber")) (EVar "passed"))))) (ELit (LString ""))))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "failedExampleLines")) (EVar "others")) (EVar "passedLine")))))
(DTypeSig false "exampleLineNumber" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "exampleLineNumber" ((PVar "e")) (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (EVar "display")) (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "e"))))
(DTypeSig false "failedExampleLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "failedExampleLines" ((PVar "e")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "doctest at line ")) (EApp (EVar "$core.display") (EApp (EVar "exampleLineNumber") (EVar "e")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "status"))) (EVar "e")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "indented") (EApp (EApp (EApp (EVar "textOr") (ELit (LString ""))) (ELit (LString "input"))) (EVar "e"))))) (ELit (LString ""))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "key")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "text")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString "")))))) (EApp (EApp (EVar "textField") (EVar "key")) (EVar "e"))))) (EListLit (ELit (LString "expected")) (ELit (LString "actual")) (ELit (LString "detail"))))))
(DTypeSig false "propertyLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "propertyLine" ((PVar "p")) (EBlock (DoLet false false (PVar "status") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "status"))) (EVar "p"))) (DoLet false false (PVar "raw") (EMatch (EApp (EApp (EVar "textField") (ELit (LString "rawStatus"))) (EVar "p")) (arm (PCon "Some" (PVar "text")) ((GBool (EBinOp "/=" (EVar "text") (EVar "status")))) (EBinOp "++" (EBinOp "++" (ELit (LString ", ran as ")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (arm PWild () (ELit (LString ""))))) (DoLet false false (PVar "kind") (EMatch (EApp (EApp (EVar "get") (ELit (LString "failureKind"))) (EVar "p")) (arm (POr (PCon "None") (PCon "Some" (PCon "JNull"))) () (ELit (LString ""))) (arm (PCon "Some" (PVar "why")) () (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "why")))) (ELit (LString "")))))) (DoLet false false (PVar "issue") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString ", issue #")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))) (EApp (EApp (EVar "intField") (ELit (LString "issue"))) (EVar "p")))) (DoLet false false (PVar "detail") (EMatch (EApp (EApp (EApp (EVar "textOr") (ELit (LString ""))) (ELit (LString "detail"))) (EVar "p")) (arm (PLit (LString "")) () (ELit (LString ""))) (arm (PVar "text") () (EBinOp "++" (EBinOp "++" (ELit (LString ": ")) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString "")))))) (DoLet false false (PVar "pin") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "text")) (EBinOp "++" (EBinOp "++" (ELit (LString "\n  pin: ")) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString ""))))) (EApp (EApp (EVar "textField") (ELit (LString "pin"))) (EVar "p")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "property ")) (EApp (EVar "$core.display") (EApp (EVar "render") (EApp (EVar "JString") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "name"))) (EVar "p")))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "status"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "raw"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "issue"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "detail"))) (ELit (LString " (seed "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "seed"))) (EVar "p")))) (ELit (LString ", cases "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "cases"))) (EVar "p")))) (ELit (LString ")"))) (EApp (EVar "$core.display") (EVar "pin"))) (ELit (LString ""))))))
(DTypeSig true "outlineSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "outlineSummary" ((PVar "doc")) (EBlock (DoLet false false (PVar "symbols") (EApp (EApp (EVar "items") (ELit (LString "symbols"))) (EVar "doc"))) (DoLet false false (PVar "uri") (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "uri")))) (EApp (EApp (EVar "get") (ELit (LString "origin"))) (EVar "doc")))) (DoLet false false (PVar "partial") (EMatch (EApp (EApp (EVar "textField") (ELit (LString "completeness"))) (EVar "doc")) (arm (PCon "Some" (PLit (LString "partial"))) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "PARTIAL (")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "stop"))) (EVar "doc")))) (ELit (LString "): the source was not read to its end, so declarations may be missing."))))) (arm PWild () (EListLit)))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "symbols"))) (ELit (LString "declaration"))))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EVar "uri"))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EVar "positionsNote"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "partial") (EApp (EApp (EVar "map") (EVar "regionLine")) (EApp (EApp (EVar "items") (ELit (LString "invalidRegions"))) (EVar "doc")))) (EApp (EApp (EVar "flatMap") (EApp (EVar "diagnosticLines") (EVar "uri"))) (EApp (EApp (EVar "items") (ELit (LString "diagnostics"))) (EVar "doc")))) (EApp (EApp (EVar "flatMap") (EApp (EVar "symbolLines") (ELit (LString "")))) (EVar "symbols"))))))))
(DTypeSig false "regionLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "regionLine" ((PVar "region")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "not read: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EVar "rangeText") (EVar "region"))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "reason"))) (EVar "region")))) (ELit (LString ")"))))
(DTypeSig false "symbolLines" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "symbolLines" ((PVar "indent") (PVar "symbol")) (EBlock (DoLet false false (PVar "kind") (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (EVar "symbolKind")) (EApp (EApp (EVar "intField") (ELit (LString "kind"))) (EVar "symbol")))) (DoLet false false (PVar "start") (EApp (EApp (EVar "startOf") (ELit (LString "range"))) (EVar "symbol"))) (DoLet false false (PVar "named") (EMatch (EApp (EApp (EVar "startOf") (ELit (LString "selectionRange"))) (EVar "symbol")) (arm (PCon "Some" (PVar "at")) ((GBool (EBinOp "/=" (EApp (EVar "Some") (EVar "at")) (EVar "start")))) (EBinOp "++" (EBinOp "++" (ELit (LString ", name at ")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "")))) (arm PWild () (ELit (LString ""))))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "indent"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "name"))) (EVar "symbol")))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ") "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EVar "rangeOf") (EVar "symbol"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString ""))) (EApp (EApp (EVar "flatMap") (EApp (EVar "symbolLines") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "indent"))) (ELit (LString "  "))))) (EApp (EApp (EVar "items") (ELit (LString "children"))) (EVar "symbol")))))))
(DTypeSig false "startOf" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "startOf" ((PVar "key") (PVar "symbol")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "symbol"))) (ELam ((PVar "range")) (EApp (EApp (EVar "map") (EVar "positionText")) (EApp (EApp (EVar "get") (ELit (LString "start"))) (EVar "range"))))))
(DTypeSig false "symbolKind" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "symbolKind" ((PLit (LInt 5))) (ELit (LString "impl")))
(DFunDef false "symbolKind" ((PLit (LInt 6))) (ELit (LString "method")))
(DFunDef false "symbolKind" ((PLit (LInt 8))) (ELit (LString "field")))
(DFunDef false "symbolKind" ((PLit (LInt 10))) (ELit (LString "data")))
(DFunDef false "symbolKind" ((PLit (LInt 11))) (ELit (LString "interface")))
(DFunDef false "symbolKind" ((PLit (LInt 12))) (ELit (LString "function")))
(DFunDef false "symbolKind" ((PLit (LInt 13))) (ELit (LString "signature")))
(DFunDef false "symbolKind" ((PLit (LInt 22))) (ELit (LString "constructor")))
(DFunDef false "symbolKind" ((PLit (LInt 23))) (ELit (LString "newtype")))
(DFunDef false "symbolKind" ((PLit (LInt 24))) (ELit (LString "effect")))
(DFunDef false "symbolKind" ((PLit (LInt 26))) (ELit (LString "type alias")))
(DFunDef false "symbolKind" ((PVar "other")) (EBinOp "++" (EBinOp "++" (ELit (LString "symbol kind ")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString ""))))
(DTypeSig true "definitionSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "definitionSummary" ((PVar "doc")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "locations"))) (EVar "doc")) (arm (PCon "Some" PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Defined at ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "locationText")) (EApp (EApp (EVar "items") (ELit (LString "locations"))) (EVar "doc")))))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EVar "positionsNote"))) (ELit (LString "")))) (arm (PCon "None") ((GBool (EApp (EApp (EVar "isSet") (ELit (LString "ambiguous"))) (EVar "doc")))) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "symbol"))) (EVar "doc")))) (ELit (LString "' is on the line more than once. "))) (EApp (EVar "$core.display") (EVar "positionsNote"))) (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "matchLine")) (EApp (EApp (EVar "items") (ELit (LString "matches"))) (EVar "doc")))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "hint") (EMatch (EApp (EApp (EVar "get") (ELit (LString "identifiersOnLine"))) (EVar "doc")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString " Identifiers on the line: ")) (EApp (EVar "$core.display") (EApp (EVar "identifiersText") (EApp (EApp (EVar "items") (ELit (LString "identifiersOnLine"))) (EVar "doc"))))) (ELit (LString ".")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "no definition found"))) (ELit (LString "note"))) (EVar "doc")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "hint"))) (ELit (LString ""))))))))
(DTypeSig false "matchLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "matchLine" ((PVar "found")) (EBlock (DoLet false false (PVar "place") (EMatch (EApp (EApp (EVar "items") (ELit (LString "result"))) (EVar "found")) (arm (PList) () (ELit (LString "no definition in this file"))) (arm (PVar "locations") () (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "locationText")) (EVar "locations")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "col ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "col"))) (EVar "found")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString ""))))))
(DTypeSig false "identifiersText" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "String")))
(DFunDef false "identifiersText" ((PList)) (ELit (LString "(none)")))
(DFunDef false "identifiersText" ((PVar "ids")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "name"))) (EVar "i")))) (ELit (LString " (col "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "col"))) (EVar "i")))) (ELit (LString ")"))))) (EVar "ids"))))
(DTypeSig true "referencesSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "referencesSummary" ((PVar "doc")) (EBlock (DoLet false false (PVar "locations") (EApp (EApp (EVar "items") (ELit (LString "locations"))) (EVar "doc"))) (DoLet false false (PVar "runs") (EApp (EApp (EVar "groupBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EApp (EApp (EVar "textField") (ELit (LString "uri"))) (EVar "a")) (EApp (EApp (EVar "textField") (ELit (LString "uri"))) (EVar "b"))))) (EVar "locations"))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "locations"))) (ELit (LString "reference"))))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EVar "positionsNote"))) (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "referenceLine")) (EVar "runs")))))))
(DTypeSig false "referenceLine" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "String")))
(DFunDef false "referenceLine" ((PList)) (ELit (LString "")))
(DFunDef false "referenceLine" ((PAs "uses" (PCons (PVar "first") PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "uri"))) (EVar "first")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "use")) (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EVar "rangeOf") (EVar "use"))))) (EVar "uses"))))) (ELit (LString ""))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asArray" false) (mem "asInt" false) (mem "asString" false) (mem "get" false) (mem "render" false))))
(DUse false (UseGroup ("list") ((mem "groupBy" false) (mem "partition" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "replaceAll" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DTypeSig false "textField" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "textField" ((PVar "key") (PVar "j")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (EVar "asString")))
(DTypeSig false "textOr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "String")))))
(DFunDef false "textOr" ((PVar "absent") (PVar "key") (PVar "j")) (EApp (EApp (EVar "optionOr") (EVar "absent")) (EApp (EApp (EVar "textField") (EVar "key")) (EVar "j"))))
(DTypeSig false "intField" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "intField" ((PVar "key") (PVar "j")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (EVar "asInt")))
(DTypeSig false "countField" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Int"))))
(DFunDef false "countField" ((PVar "key") (PVar "j")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "intField") (EVar "key")) (EVar "j"))))
(DTypeSig false "items" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "items" ((PVar "key") (PVar "j")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (EVar "asArray"))))
(DTypeSig false "isSet" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Bool"))))
(DFunDef false "isSet" ((PVar "key") (PVar "j")) (EBinOp "==" (EApp (EApp (EVar "get") (EVar "key")) (EVar "j")) (EApp (EVar "Some") (EApp (EVar "JBool") (EVar "True")))))
(DTypeSig false "counted" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "counted" ((PLit (LInt 1)) (PVar "noun")) (EBinOp "++" (EBinOp "++" (ELit (LString "1 ")) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString ""))))
(DFunDef false "counted" ((PVar "n") (PVar "noun")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString "s"))))
(DTypeSig false "positionsNote" (TyCon "String"))
(DFunDef false "positionsNote" () (ELit (LString "Lines and columns are zero-based (UTF-16).")))
(DTypeSig false "indented" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "indented" ((PVar "text")) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "\n"))) (ELit (LString "\n  "))) (EVar "text")))
(DTypeSig false "positionText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "positionText" ((PVar "p")) (EMatch (ETuple (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "p")) (EApp (EApp (EVar "intField") (ELit (LString "character"))) (EVar "p"))) (arm (PTuple (PCon "Some" (PVar "line")) (PCon "Some" (PVar "col"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString "")))) (arm PWild () (ELit (LString "?")))))
(DTypeSig false "rangeText" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "rangeText" ((PVar "j")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "start"))) (EVar "j"))) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "end"))) (EVar "j"))) (ELam ((PVar "end")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "positionText") (EVar "start")))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EVar "positionText") (EVar "end")))) (ELit (LString "")))))))))
(DTypeSig false "rangeOf" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "rangeOf" ((PVar "j")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "range"))) (EVar "j"))) (EVar "rangeText")))
(DTypeSig false "locationText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "locationText" ((PVar "location")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "uri"))) (EVar "location")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EVar "rangeOf") (EVar "location"))))) (ELit (LString ""))))
(DTypeSig true "diagnosticsSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "diagnosticsSummary" ((PVar "doc")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EVar "items") (ELit (LString "files"))) (EVar "doc"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "file")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "items") (ELit (LString "diagnostics"))) (EVar "file")))))) (EVar "files")) (arm (PList) ((GBool (EApp (EMethodRef "isEmpty") (EVar "files")))) (ELit (LString "Nothing was checked: no file was given."))) (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "No diagnostics")) (EApp (EVar "$core.display") (EApp (EVar "cleanScope") (EVar "files")))) (ELit (LString ".")))) (arm (PVar "faulty") () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "items") (ELit (LString "diagnostics")))) (EVar "faulty"))) (DoLet false false (PVar "clean") (EBinOp "-" (EApp (EMethodRef "length") (EVar "files")) (EApp (EMethodRef "length") (EVar "faulty")))) (DoLet false false (PVar "rest") (EIf (EBinOp "==" (EVar "clean") (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "clean")) (ELit (LString "other file"))))) (ELit (LString " had none."))))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "severityCounts") (EVar "found")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "positionsNote"))) (ELit (LString ""))) (EApp (EApp (EDictApp "flatMap") (EVar "fileLines")) (EVar "faulty")))))))))))
(DTypeSig false "cleanScope" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "String")))
(DFunDef false "cleanScope" ((PList)) (ELit (LString "")))
(DFunDef false "cleanScope" ((PList (PVar "file"))) (EBinOp "++" (EBinOp "++" (ELit (LString " in ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "file"))) (EVar "file")))) (ELit (LString ""))))
(DFunDef false "cleanScope" ((PVar "files")) (EBinOp "++" (EBinOp "++" (ELit (LString " in ")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EVar "files")))) (ELit (LString " files (named in `files`)"))))
(DTypeSig false "severityCounts" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "String")))
(DFunDef false "severityCounts" ((PVar "diagnostics")) (EBlock (DoLet false false (PVar "errors") (EApp (EApp (EDictApp "count") (EVar "isErrorDiagnostic")) (EVar "diagnostics"))) (DoLet false false (PVar "warnings") (EBinOp "-" (EApp (EMethodRef "length") (EVar "diagnostics")) (EVar "errors"))) (DoExpr (EMatch (ETuple (EVar "errors") (EVar "warnings")) (arm (PTuple PWild (PLit (LInt 0))) () (EApp (EApp (EVar "counted") (EVar "errors")) (ELit (LString "error")))) (arm (PTuple (PLit (LInt 0)) PWild) () (EApp (EApp (EVar "counted") (EVar "warnings")) (ELit (LString "warning")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "errors")) (ELit (LString "error"))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "warnings")) (ELit (LString "warning"))))) (ELit (LString ""))))))))
(DTypeSig false "isErrorDiagnostic" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "isErrorDiagnostic" ((PVar "d")) (EBinOp "==" (EApp (EApp (EVar "intField") (ELit (LString "severity"))) (EVar "d")) (EApp (EVar "Some") (ELit (LInt 1)))))
(DTypeSig false "fileLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fileLines" ((PVar "file")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "diagnosticLines") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "file"))) (EVar "file")))) (EApp (EApp (EVar "items") (ELit (LString "diagnostics"))) (EVar "file"))))
(DTypeSig false "diagnosticLines" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "diagnosticLines" ((PVar "path") (PVar "d")) (EBlock (DoLet false false (PVar "place") (EApp (EApp (EApp (EVar "option") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " (no position)")))) (ELam ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ""))))) (EApp (EVar "rangeOf") (EVar "d")))) (DoLet false false (PVar "severity") (EIf (EApp (EVar "isErrorDiagnostic") (EVar "d")) (ELit (LString "error")) (ELit (LString "warning")))) (DoLet false false (PVar "message") (EApp (EApp (EApp (EVar "textOr") (ELit (LString ""))) (ELit (LString "message"))) (EVar "d"))) (DoLet false false (PVar "help") (EMatch (EApp (EApp (EVar "textField") (ELit (LString "help"))) (EVar "d")) (arm (PCon "Some" (PVar "text")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "text")) (EVar "message"))))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  help: ")) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString ""))))) (arm PWild () (EListLit)))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "severity"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "code"))) (EVar "d")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "message")))) (ELit (LString ""))) (EBinOp "++" (EVar "help") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "fix")) (EListLit (EApp (EVar "fixLine") (EVar "fix"))))) (EApp (EApp (EVar "get") (ELit (LString "fix"))) (EVar "d"))))))))
(DTypeSig false "fixLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "fixLine" ((PVar "fix")) (EBlock (DoLet false false (PVar "edits") (EMatch (EApp (EApp (EVar "get") (ELit (LString "edits"))) (EVar "fix")) (arm (PCon "None") () (EListLit (EVar "fix"))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "items") (ELit (LString "edits"))) (EVar "fix"))))) (DoLet false false (PVar "kind") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "text")) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ")"))))) (EApp (EApp (EVar "textField") (ELit (LString "applicability"))) (EVar "fix")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  fix")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "; "))) (EApp (EApp (EMethodRef "map") (EVar "editText")) (EVar "edits"))))) (ELit (LString ""))))))
(DTypeSig false "editText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "editText" ((PVar "edit")) (EBlock (DoLet false false (PVar "replacement") (EApp (EVar "render") (EApp (EVar "JString") (EApp (EApp (EApp (EVar "textOr") (ELit (LString ""))) (ELit (LString "replacement"))) (EVar "edit"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "replace ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EVar "rangeOf") (EVar "edit"))))) (ELit (LString " with "))) (EApp (EVar "$core.display") (EVar "replacement"))) (ELit (LString ""))))))
(DTypeSig true "testSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "testSummary" ((PVar "doc")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "file"))) (EVar "doc"))) (DoLet false false (PVar "engine") (EApp (EVar "engineText") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "engine"))) (EVar "doc")))) (DoLet false false (PVar "skipped") (EIf (EApp (EApp (EVar "isSet") (ELit (LString "typecheckSkipped"))) (EVar "doc")) (ELit (LString " It was not typechecked.")) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "textField") (ELit (LString "typeError"))) (EVar "doc")) (arm (PCon "Some" (PVar "failure")) () (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": FAILED before any test ran."))) (EMatch (EApp (EApp (EVar "items") (ELit (LString "typeDiagnostics"))) (EVar "doc")) (arm (PList) () (EListLit (EVar "failure"))) (arm (PVar "files") () (EBinOp "::" (EVar "positionsNote") (EApp (EApp (EDictApp "flatMap") (EVar "fileLines")) (EVar "files")))))))) (arm (PCon "None") () (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "outcome") (EVar "doc")))) (ELit (LString " under "))) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "skipped"))) (ELit (LString " `test` declarations were not run. Doctest lines are zero-based."))) (EBinOp "++" (EApp (EVar "exampleLines") (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "items") (ELit (LString "examples")))) (EApp (EApp (EVar "get") (ELit (LString "doctests"))) (EVar "doc")))) (EApp (EApp (EMethodRef "map") (EVar "propertyLine")) (EApp (EApp (EVar "items") (ELit (LString "properties"))) (EVar "doc")))))))))))
(DTypeSig false "engineText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "engineText" ((PLit (LString "eval"))) (ELit (LString "eval (the interpreter, not the native backend)")))
(DFunDef false "engineText" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " engine"))))
(DTypeSig false "outcome" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "outcome" ((PVar "doc")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "summary"))) (EVar "doc")) (arm (PCon "None") () (ELit (LString "no summary"))) (arm (PCon "Some" (PVar "summary")) () (EBlock (DoLet false false (PVar "passed") (EApp (EApp (EVar "countField") (ELit (LString "passed"))) (EVar "summary"))) (DoLet false false (PVar "failed") (EApp (EApp (EVar "countField") (ELit (LString "failed"))) (EVar "summary"))) (DoLet false false (PVar "held") (EApp (EApp (EVar "countField") (ELit (LString "knownRed"))) (EVar "summary"))) (DoLet false false (PVar "verdict") (EIf (EApp (EVar "not") (EApp (EApp (EVar "isSet") (ELit (LString "ok"))) (EVar "summary"))) (ELit (LString "FAILED")) (EIf (EBinOp "==" (EBinOp "+" (EVar "passed") (EVar "held")) (ELit (LInt 0))) (ELit (LString "nothing to run")) (ELit (LString "ok"))))) (DoLet false false (PVar "known") (EIf (EBinOp "==" (EVar "held") (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EVar "held"))) (ELit (LString " known red"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "verdict"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "passed"))) (ELit (LString " passed, "))) (EApp (EVar "$core.display") (EVar "failed"))) (ELit (LString " failed"))) (EApp (EVar "$core.display") (EVar "known"))) (ELit (LString ""))))))))
(DTypeSig false "exampleLines" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exampleLines" ((PVar "examples")) (EBlock (DoLet false false (PTuple (PVar "passed") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "e")) (EBinOp "==" (EApp (EApp (EVar "textField") (ELit (LString "status"))) (EVar "e")) (EApp (EVar "Some") (ELit (LString "pass")))))) (EVar "examples"))) (DoLet false false (PVar "passedLine") (EMatch (EVar "passed") (arm (PList) () (EListLit)) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "doctests passed, by line: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "exampleLineNumber")) (EVar "passed"))))) (ELit (LString ""))))))) (DoExpr (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "failedExampleLines")) (EVar "others")) (EVar "passedLine")))))
(DTypeSig false "exampleLineNumber" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "exampleLineNumber" ((PVar "e")) (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (EMethodRef "display")) (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "e"))))
(DTypeSig false "failedExampleLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "failedExampleLines" ((PVar "e")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "doctest at line ")) (EApp (EVar "$core.display") (EApp (EVar "exampleLineNumber") (EVar "e")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "status"))) (EVar "e")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "indented") (EApp (EApp (EApp (EVar "textOr") (ELit (LString ""))) (ELit (LString "input"))) (EVar "e"))))) (ELit (LString ""))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "key")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "text")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString "")))))) (EApp (EApp (EVar "textField") (EVar "key")) (EVar "e"))))) (EListLit (ELit (LString "expected")) (ELit (LString "actual")) (ELit (LString "detail"))))))
(DTypeSig false "propertyLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "propertyLine" ((PVar "p")) (EBlock (DoLet false false (PVar "status") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "status"))) (EVar "p"))) (DoLet false false (PVar "raw") (EMatch (EApp (EApp (EVar "textField") (ELit (LString "rawStatus"))) (EVar "p")) (arm (PCon "Some" (PVar "text")) ((GBool (EBinOp "/=" (EVar "text") (EVar "status")))) (EBinOp "++" (EBinOp "++" (ELit (LString ", ran as ")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (arm PWild () (ELit (LString ""))))) (DoLet false false (PVar "kind") (EMatch (EApp (EApp (EVar "get") (ELit (LString "failureKind"))) (EVar "p")) (arm (POr (PCon "None") (PCon "Some" (PCon "JNull"))) () (ELit (LString ""))) (arm (PCon "Some" (PVar "why")) () (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "why")))) (ELit (LString "")))))) (DoLet false false (PVar "issue") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString ", issue #")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))) (EApp (EApp (EVar "intField") (ELit (LString "issue"))) (EVar "p")))) (DoLet false false (PVar "detail") (EMatch (EApp (EApp (EApp (EVar "textOr") (ELit (LString ""))) (ELit (LString "detail"))) (EVar "p")) (arm (PLit (LString "")) () (ELit (LString ""))) (arm (PVar "text") () (EBinOp "++" (EBinOp "++" (ELit (LString ": ")) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString "")))))) (DoLet false false (PVar "pin") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "text")) (EBinOp "++" (EBinOp "++" (ELit (LString "\n  pin: ")) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString ""))))) (EApp (EApp (EVar "textField") (ELit (LString "pin"))) (EVar "p")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "property ")) (EApp (EVar "$core.display") (EApp (EVar "render") (EApp (EVar "JString") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "name"))) (EVar "p")))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "status"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "raw"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "issue"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "detail"))) (ELit (LString " (seed "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "seed"))) (EVar "p")))) (ELit (LString ", cases "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "cases"))) (EVar "p")))) (ELit (LString ")"))) (EApp (EVar "$core.display") (EVar "pin"))) (ELit (LString ""))))))
(DTypeSig true "outlineSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "outlineSummary" ((PVar "doc")) (EBlock (DoLet false false (PVar "symbols") (EApp (EApp (EVar "items") (ELit (LString "symbols"))) (EVar "doc"))) (DoLet false false (PVar "uri") (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "uri")))) (EApp (EApp (EVar "get") (ELit (LString "origin"))) (EVar "doc")))) (DoLet false false (PVar "partial") (EMatch (EApp (EApp (EVar "textField") (ELit (LString "completeness"))) (EVar "doc")) (arm (PCon "Some" (PLit (LString "partial"))) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "PARTIAL (")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "stop"))) (EVar "doc")))) (ELit (LString "): the source was not read to its end, so declarations may be missing."))))) (arm PWild () (EListLit)))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "symbols"))) (ELit (LString "declaration"))))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EVar "uri"))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EVar "positionsNote"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "partial") (EApp (EApp (EMethodRef "map") (EVar "regionLine")) (EApp (EApp (EVar "items") (ELit (LString "invalidRegions"))) (EVar "doc")))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "diagnosticLines") (EVar "uri"))) (EApp (EApp (EVar "items") (ELit (LString "diagnostics"))) (EVar "doc")))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "symbolLines") (ELit (LString "")))) (EVar "symbols"))))))))
(DTypeSig false "regionLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "regionLine" ((PVar "region")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "not read: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EVar "rangeText") (EVar "region"))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "reason"))) (EVar "region")))) (ELit (LString ")"))))
(DTypeSig false "symbolLines" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "symbolLines" ((PVar "indent") (PVar "symbol")) (EBlock (DoLet false false (PVar "kind") (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (EVar "symbolKind")) (EApp (EApp (EVar "intField") (ELit (LString "kind"))) (EVar "symbol")))) (DoLet false false (PVar "start") (EApp (EApp (EVar "startOf") (ELit (LString "range"))) (EVar "symbol"))) (DoLet false false (PVar "named") (EMatch (EApp (EApp (EVar "startOf") (ELit (LString "selectionRange"))) (EVar "symbol")) (arm (PCon "Some" (PVar "at")) ((GBool (EBinOp "/=" (EApp (EVar "Some") (EVar "at")) (EVar "start")))) (EBinOp "++" (EBinOp "++" (ELit (LString ", name at ")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "")))) (arm PWild () (ELit (LString ""))))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "indent"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "name"))) (EVar "symbol")))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ") "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EVar "rangeOf") (EVar "symbol"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString ""))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "symbolLines") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "indent"))) (ELit (LString "  "))))) (EApp (EApp (EVar "items") (ELit (LString "children"))) (EVar "symbol")))))))
(DTypeSig false "startOf" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "startOf" ((PVar "key") (PVar "symbol")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "symbol"))) (ELam ((PVar "range")) (EApp (EApp (EMethodRef "map") (EVar "positionText")) (EApp (EApp (EVar "get") (ELit (LString "start"))) (EVar "range"))))))
(DTypeSig false "symbolKind" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "symbolKind" ((PLit (LInt 5))) (ELit (LString "impl")))
(DFunDef false "symbolKind" ((PLit (LInt 6))) (ELit (LString "method")))
(DFunDef false "symbolKind" ((PLit (LInt 8))) (ELit (LString "field")))
(DFunDef false "symbolKind" ((PLit (LInt 10))) (ELit (LString "data")))
(DFunDef false "symbolKind" ((PLit (LInt 11))) (ELit (LString "interface")))
(DFunDef false "symbolKind" ((PLit (LInt 12))) (ELit (LString "function")))
(DFunDef false "symbolKind" ((PLit (LInt 13))) (ELit (LString "signature")))
(DFunDef false "symbolKind" ((PLit (LInt 22))) (ELit (LString "constructor")))
(DFunDef false "symbolKind" ((PLit (LInt 23))) (ELit (LString "newtype")))
(DFunDef false "symbolKind" ((PLit (LInt 24))) (ELit (LString "effect")))
(DFunDef false "symbolKind" ((PLit (LInt 26))) (ELit (LString "type alias")))
(DFunDef false "symbolKind" ((PVar "other")) (EBinOp "++" (EBinOp "++" (ELit (LString "symbol kind ")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString ""))))
(DTypeSig true "definitionSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "definitionSummary" ((PVar "doc")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "locations"))) (EVar "doc")) (arm (PCon "Some" PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Defined at ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "locationText")) (EApp (EApp (EVar "items") (ELit (LString "locations"))) (EVar "doc")))))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EVar "positionsNote"))) (ELit (LString "")))) (arm (PCon "None") ((GBool (EApp (EApp (EVar "isSet") (ELit (LString "ambiguous"))) (EVar "doc")))) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "symbol"))) (EVar "doc")))) (ELit (LString "' is on the line more than once. "))) (EApp (EVar "$core.display") (EVar "positionsNote"))) (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "matchLine")) (EApp (EApp (EVar "items") (ELit (LString "matches"))) (EVar "doc")))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "hint") (EMatch (EApp (EApp (EVar "get") (ELit (LString "identifiersOnLine"))) (EVar "doc")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString " Identifiers on the line: ")) (EApp (EVar "$core.display") (EApp (EVar "identifiersText") (EApp (EApp (EVar "items") (ELit (LString "identifiersOnLine"))) (EVar "doc"))))) (ELit (LString ".")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "no definition found"))) (ELit (LString "note"))) (EVar "doc")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "hint"))) (ELit (LString ""))))))))
(DTypeSig false "matchLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "matchLine" ((PVar "found")) (EBlock (DoLet false false (PVar "place") (EMatch (EApp (EApp (EVar "items") (ELit (LString "result"))) (EVar "found")) (arm (PList) () (ELit (LString "no definition in this file"))) (arm (PVar "locations") () (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "locationText")) (EVar "locations")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "col ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "col"))) (EVar "found")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString ""))))))
(DTypeSig false "identifiersText" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "String")))
(DFunDef false "identifiersText" ((PList)) (ELit (LString "(none)")))
(DFunDef false "identifiersText" ((PVar "ids")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "name"))) (EVar "i")))) (ELit (LString " (col "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "col"))) (EVar "i")))) (ELit (LString ")"))))) (EVar "ids"))))
(DTypeSig true "referencesSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "referencesSummary" ((PVar "doc")) (EBlock (DoLet false false (PVar "locations") (EApp (EApp (EVar "items") (ELit (LString "locations"))) (EVar "doc"))) (DoLet false false (PVar "runs") (EApp (EApp (EVar "groupBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EApp (EApp (EVar "textField") (ELit (LString "uri"))) (EVar "a")) (EApp (EApp (EVar "textField") (ELit (LString "uri"))) (EVar "b"))))) (EVar "locations"))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "locations"))) (ELit (LString "reference"))))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EVar "positionsNote"))) (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "referenceLine")) (EVar "runs")))))))
(DTypeSig false "referenceLine" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "String")))
(DFunDef false "referenceLine" ((PList)) (ELit (LString "")))
(DFunDef false "referenceLine" ((PAs "uses" (PCons (PVar "first") PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "uri"))) (EVar "first")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "use")) (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EVar "rangeOf") (EVar "use"))))) (EVar "uses"))))) (ELit (LString ""))))
