# META
source_lines=378
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/eval_props.mdk — nonce-framed property and test rows for the
-- isolated interpreter worker.
--
-- A property body, generator, shrinker, or `test` body may panic. Panics are not
-- catchable in Medaka, so test_cmd runs a file's interpreter properties and
-- `test` decls in one child process. This module owns the narrow stdout
-- protocol between that child and its parent. A fresh nonce separates ordinary
-- target output from runner rows. One transcript carries the rows of a mixed
-- request list, properties first and then tests, and a row's tag is its
-- position in that list.
--
-- The child prints one `prepared` marker once preparation is over and before
-- the first body runs, then each row the moment it is known, each followed by a
-- `row-end` sentinel, then `END`. The sentinel terminates the row: a chunk
-- counts as complete only when another sentinel follows it, so without it the
-- last row a child finished before an abort would read as cut off. A body's own
-- stdout never reaches this transcript. A child
-- that exits 0 must have printed every row and `END`; `decodeEvalPropRows`
-- reads exactly that, so a truncated transcript is a protocol error. A child
-- that exits nonzero was aborted by a panic, and only then does the parent read
-- the rows that finished (`decodeEvalPropPrefix`): the first request without a
-- row takes the abort detail, and the parent re-runs the requests after it in a
-- fresh child. A re-run child builds a fresh root environment, so refs and
-- memoized globals its bodies share start over; the bodies of one child still
-- share one. Each re-run spends at least one request, so a batch spawns at most one
-- child per request. An abort before the marker gives every request the abort
-- detail and re-runs nothing.

import json.{Json(..), jObject, parse, stringify, get, asInt, asString}
import support.util.{splitNl, joinNl, startsWith, anyList}
import tools.doctest.{ExResult(..)}
import tools.probe_transcript.{
  Chunk(..),
  chunksOf,
  endTag,
  mintNonce,
  noncedPrefix,
  sentinelLine,
}
import tools.prop_runner.{
  PropResult(..),
  PropStatus(..),
  PropFailureKind(..),
  PropRequest,
  propRequestName,
  propRequestSeed,
  propRequestCases,
}

-- One request of the worker's mixed list: a property by its replay request, or
-- a `test` by its position among the file's selected tests, its name and its
-- source line.
public export data EvalWorkerRequest =
  | EvalPropRequest PropRequest
  | EvalTestRequest Int String Int

-- One decoded row, before the two kinds are split apart.
data WorkerRow = WorkerPropRow PropResult | WorkerTestRow String Int ExResult

bootstrapBase : String
bootstrapBase = "@@__mdk_eval_props_bootstrap__@@ "

export
startEvalPropWorker : Unit -> <IO> String
startEvalPropWorker _ =
  let nonce = mintNonce ()
  putStrLn "\{bootstrapBase}\{nonce}"
  flushStdout ()
  nonce

-- Emit the bootstrap before loading the target, and keep the nonce out of
-- argv and the environment. Framing avoids accidental output collisions;
-- property programs with OS effects remain trusted code.
export
takeEvalPropBootstrap : String -> Result String (String, String)
takeEvalPropBootstrap stdout = match splitNl stdout
  [] => Err "interpreter property worker omitted its bootstrap header"
  header :: rest =>
    if not (startsWith bootstrapBase header) then
      Err "interpreter property worker emitted a malformed bootstrap header"
    else
      let nonce =
        stringSlice (stringLength bootstrapBase) (stringLength header) header
      if nonce == "" then
        Err "interpreter property worker emitted an empty bootstrap nonce"
      else if anyList (startsWith bootstrapBase) rest then
        Err "interpreter property worker emitted a duplicate bootstrap header"
      else
        Ok (nonce, joinNl rest)

sentinelBase : String
sentinelBase = "@@__mdk_eval_props__@@"

rowTag : Int -> String
rowTag i = "row-\{intToString i}"

preparedTag : String
preparedTag = "prepared"

rowEndTag : String
rowEndTag = "row-end"

-- Preparation is over; no law has run.
export
emitEvalPropPrepared : String -> <IO> Unit
emitEvalPropPrepared nonce = do
  let _ = putStrLn (sentinelLine (noncedPrefix sentinelBase nonce) preparedTag)
  flushStdout ()

-- Request [i]'s row, flushed before the next law can abort the process.
export
emitEvalPropRow : String -> Int -> PropResult -> <IO> Unit
emitEvalPropRow nonce i row = do
  let prefix = noncedPrefix sentinelBase nonce
  let _ = putStrLn (sentinelLine prefix (rowTag i))
  let _ = putStrLn (stringify (propResultJson row))
  let _ = putStrLn (sentinelLine prefix rowEndTag)
  flushStdout ()

-- Request [i]'s row for a `test` named [name] at source line [line].
export
emitEvalTestRow : String -> Int -> String -> Int -> ExResult -> <IO> Unit
emitEvalTestRow nonce i name line result = do
  let prefix = noncedPrefix sentinelBase nonce
  let _ = putStrLn (sentinelLine prefix (rowTag i))
  let _ = putStrLn (stringify (testResultJson name line result))
  let _ = putStrLn (sentinelLine prefix rowEndTag)
  flushStdout ()

export
emitEvalPropEnd : String -> <IO> Unit
emitEvalPropEnd nonce = do
  let _ = putStrLn (sentinelLine (noncedPrefix sentinelBase nonce) endTag)
  flushStdout ()

-- The marker, then rows that were known without running a law.
export
emitEvalPropRows : String -> List PropResult -> <IO> Unit
emitEvalPropRows nonce rows = do
  let _ = emitEvalPropPrepared nonce
  emitRows nonce 0 rows

emitRows : String -> Int -> List PropResult -> <IO> Unit
emitRows _ _ [] = ()
emitRows nonce i (row :: rest) = do
  let _ = emitEvalPropRow nonce i row
  emitRows nonce (i + 1) rest

export
propResultJson : PropResult -> Json
propResultJson (PropResult engine name status failure detail seed cases) = jObject
  [
    ("engine", JString engine),
    ("name", JString name),
    ("status", JString (propStatusText status)),
    ("failureKind", propFailureKindJson failure),
    ("detail", JString detail),
    ("seed", JInt seed),
    ("cases", JInt cases),
  ]

export
testResultJson : String -> Int -> ExResult -> Json
testResultJson name line (Pass expected actual) =
  testRowJson name line "pass" "" expected actual
testResultJson name line (Fail message expected actual) =
  testRowJson name line "fail" message expected actual
testResultJson name line (Errored message) =
  testRowJson name line "error" message "" ""

testRowJson : String -> Int -> String -> String -> String -> String -> Json
testRowJson name line status message expected actual = jObject [
  ("kind", JString "test"),
  ("name", JString name),
  ("line", JInt line),
  ("status", JString status),
  ("message", JString message),
  ("expected", JString expected),
  ("actual", JString actual),
]

export
propStatusText : PropStatus -> String
propStatusText PropPassedResult = "pass"
propStatusText PropFailedResult = "fail"
propStatusText PropErroredResult = "error"

export
propFailureKindJson : Option PropFailureKind -> Json
propFailureKindJson None = JNull
propFailureKindJson (Some kind) = JString (propFailureKindText kind)

export
propFailureKindText : PropFailureKind -> String
propFailureKindText PropLawFalse = "law-false"
propFailureKindText PropCapabilityError = "capability"
propFailureKindText PropBuildError = "build"
propFailureKindText PropRuntimeError = "runtime"
propFailureKindText PropProtocolError = "protocol"
propFailureKindText PropTypeError = "type"

-- Decode only an exact complete inventory. The parent knows every requested
-- name, seed and case budget (and every test's name and line) before it starts
-- the child, so accepting a prefix or an unexpected row would turn a child abort
-- into a false pass. The marker and the row terminators carry no rows. The rows
-- come back split by kind, each list in request order.
export
decodeEvalPropRows : String ->
  List EvalWorkerRequest ->
  String ->
  Result String (List PropResult, List (String, Int, ExResult))
decodeEvalPropRows nonce requests stdout =
  let chunks =
    dropFraming (chunksOf (noncedPrefix sentinelBase nonce) (splitNl stdout))
  if exactTags (expectedTags 0 requests) chunks then
    map splitRows (decodeRows requests chunks 0)
  else
    Err
      "interpreter property worker emitted an incomplete or malformed transcript"

-- The rows an aborted child finished, in request order, or None when it never
-- reached the marker. Reading stops at the first row that is missing, was cut
-- off, or disagrees with its request. Only the caller that saw a nonzero exit
-- may use this.
export
decodeEvalPropPrefix : String ->
  List EvalWorkerRequest ->
  String ->
  Option (List PropResult, List (String, Int, ExResult))
decodeEvalPropPrefix nonce requests stdout =
  match chunksOf (noncedPrefix sentinelBase nonce) (splitNl stdout)
    (Chunk tag _ _) :: chunks if tag == preparedTag =>
      Some (splitRows (prefixRows requests (dropFraming chunks) 0))
    _ => None

splitRows : List WorkerRow -> (List PropResult, List (String, Int, ExResult))
splitRows [] = ([], [])
splitRows (row :: rest) =
  let (props, tests) = splitRows rest
  match row
    WorkerPropRow result => (result :: props, tests)
    WorkerTestRow name line result => (props, (name, line, result) :: tests)

prefixRows : List EvalWorkerRequest -> List Chunk -> Int -> List WorkerRow
prefixRows (request :: rest) ((Chunk tag lines True) :: chunks) i
  | tag == rowTag i = match decodeRow request lines
    Ok row => row :: prefixRows rest chunks (i + 1)
    Err _ => []
prefixRows _ _ _ = []

-- The marker and every row terminator: chunks that carry no row.
dropFraming : List Chunk -> List Chunk
dropFraming chunks = filter (chunk => not (isFraming chunk)) chunks

isFraming : Chunk -> Bool
isFraming (Chunk tag _ _) = tag == preparedTag || tag == rowEndTag

expectedTags : Int -> List EvalWorkerRequest -> List String
expectedTags _ [] = [endTag]
expectedTags i (_ :: rest) = rowTag i :: expectedTags (i + 1) rest

exactTags : List String -> List Chunk -> Bool
exactTags [] [] = True
exactTags (expected :: rest) ((Chunk actual lines terminated) :: chunks) =
  expected == actual
    && (if expected == endTag then
      not terminated && lines == [""]
    else
      terminated)
    && exactTags rest chunks
exactTags _ _ = False

decodeRows : List EvalWorkerRequest ->
  List Chunk ->
  Int ->
  Result String (List WorkerRow)
decodeRows [] [Chunk tag _ _] _
  | tag == endTag = Ok []
decodeRows [] _ _ = Err "interpreter property worker omitted its terminator"
decodeRows (request :: rest) ((Chunk tag lines _) :: chunks) i
  | tag /= rowTag i = Err "interpreter property worker row order changed"
  | otherwise = do
    row <- decodeRow request lines
    rows <- decodeRows rest chunks (i + 1)
    Ok (row :: rows)
decodeRows _ _ _ = Err "interpreter property worker omitted a requested row"

decodeRow : EvalWorkerRequest -> List String -> Result String WorkerRow
decodeRow request [line] = do
  json <- parse line
  match request
    EvalPropRequest propRequest =>
      map WorkerPropRow (decodeResult propRequest json)
    EvalTestRequest _ name testLine => decodeTestRow name testLine json
decodeRow _ _ = Err "interpreter property worker row was not one JSON value"

decodeResult : PropRequest -> Json -> Result String PropResult
decodeResult request json = do
  engine <- requiredString "engine" json
  name <- requiredString "name" json
  status <- requiredString "status" json
  failure <- requiredFailure json
  detail <- requiredString "detail" json
  seed <- requiredInt "seed" json
  cases <- requiredInt "cases" json
  if engine /= "eval" then
    Err "interpreter property worker changed a row engine"
  else if name /= propRequestName request then
    Err "interpreter property worker changed a row name"
  else if seed /= propRequestSeed request
    || cases /= propRequestCases request then
    Err "interpreter property worker changed a row replay request"
  else do
    parsedStatus <- parseStatus status
    checkedFailure <- validateFailure parsedStatus failure
    Ok (PropResult engine name parsedStatus checkedFailure detail seed cases)

decodeTestRow : String -> Int -> Json -> Result String WorkerRow
decodeTestRow expectedName expectedLine json = do
  kind <- requiredString "kind" json
  name <- requiredString "name" json
  line <- requiredInt "line" json
  status <- requiredString "status" json
  message <- requiredString "message" json
  expected <- requiredString "expected" json
  actual <- requiredString "actual" json
  if kind /= "test" then
    Err "interpreter test worker row is not a test row"
  else if name /= expectedName || line /= expectedLine then
    Err "interpreter test worker changed a row name or line"
  else match status
    "pass" => Ok (WorkerTestRow name line (Pass expected actual))
    "fail" => Ok (WorkerTestRow name line (Fail message expected actual))
    "error" => Ok (WorkerTestRow name line (Errored message))
    _ => Err "interpreter test worker row has an invalid status"

requiredString : String -> Json -> Result String String
requiredString name json = match flatMap asString (get name json)
  Some value => Ok value
  None => Err "interpreter property worker row has no string \{debug name}"

requiredInt : String -> Json -> Result String Int
requiredInt name json = match flatMap asInt (get name json)
  Some value => Ok value
  None => Err "interpreter property worker row has no integer \{debug name}"

requiredFailure : Json -> Result String (Option PropFailureKind)
requiredFailure json = match get "failureKind" json
  Some JNull => Ok None
  Some (JString text) => map Some (parseFailure text)
  _ => Err "interpreter property worker row has an invalid failureKind"

parseStatus : String -> Result String PropStatus
parseStatus "pass" = Ok PropPassedResult
parseStatus "fail" = Ok PropFailedResult
parseStatus "error" = Ok PropErroredResult
parseStatus _ = Err "interpreter property worker row has an invalid status"

parseFailure : String -> Result String PropFailureKind
parseFailure "law-false" = Ok PropLawFalse
parseFailure "capability" = Ok PropCapabilityError
parseFailure "build" = Ok PropBuildError
parseFailure "runtime" = Ok PropRuntimeError
parseFailure "protocol" = Ok PropProtocolError
parseFailure "type" = Ok PropTypeError
parseFailure _ =
  Err "interpreter property worker row has an invalid failureKind"

validateFailure : PropStatus ->
  Option PropFailureKind ->
  Result String (Option PropFailureKind)
validateFailure PropPassedResult None = Ok None
validateFailure PropFailedResult (Some PropLawFalse) = Ok (Some PropLawFalse)
validateFailure PropErroredResult (Some PropLawFalse) =
  Err "interpreter property worker row has an invalid status/failureKind pair"
validateFailure PropErroredResult (Some kind) = Ok (Some kind)
validateFailure _ _ =
  Err "interpreter property worker row has an invalid status/failureKind pair"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "parse" false) (mem "stringify" false) (mem "get" false) (mem "asInt" false) (mem "asString" false))))
(DUse false (UseGroup ("support" "util") ((mem "splitNl" false) (mem "joinNl" false) (mem "startsWith" false) (mem "anyList" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "ExResult" true))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "Chunk" true) (mem "chunksOf" false) (mem "endTag" false) (mem "mintNonce" false) (mem "noncedPrefix" false) (mem "sentinelLine" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "PropResult" true) (mem "PropStatus" true) (mem "PropFailureKind" true) (mem "PropRequest" false) (mem "propRequestName" false) (mem "propRequestSeed" false) (mem "propRequestCases" false))))
(DData Public "EvalWorkerRequest" () ((variant "EvalPropRequest" (ConPos (TyCon "PropRequest"))) (variant "EvalTestRequest" (ConPos (TyCon "Int") (TyCon "String") (TyCon "Int")))) ())
(DData Private "WorkerRow" () ((variant "WorkerPropRow" (ConPos (TyCon "PropResult"))) (variant "WorkerTestRow" (ConPos (TyCon "String") (TyCon "Int") (TyCon "ExResult")))) ())
(DTypeSig false "bootstrapBase" (TyCon "String"))
(DFunDef false "bootstrapBase" () (ELit (LString "@@__mdk_eval_props_bootstrap__@@ ")))
(DTypeSig true "startEvalPropWorker" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "startEvalPropWorker" (PWild) (EBlock (DoLet false false (PVar "nonce") (EApp (EVar "mintNonce") (ELit LUnit))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "bootstrapBase"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "nonce"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit))) (DoExpr (EVar "nonce"))))
(DTypeSig true "takeEvalPropBootstrap" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "takeEvalPropBootstrap" ((PVar "stdout")) (EMatch (EApp (EVar "splitNl") (EVar "stdout")) (arm (PList) () (EApp (EVar "Err") (ELit (LString "interpreter property worker omitted its bootstrap header")))) (arm (PCons (PVar "header") (PVar "rest")) () (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "bootstrapBase")) (EVar "header"))) (EApp (EVar "Err") (ELit (LString "interpreter property worker emitted a malformed bootstrap header"))) (EBlock (DoLet false false (PVar "nonce") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "bootstrapBase"))) (EApp (EVar "stringLength") (EVar "header"))) (EVar "header"))) (DoExpr (EIf (EBinOp "==" (EVar "nonce") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "interpreter property worker emitted an empty bootstrap nonce"))) (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "startsWith") (EVar "bootstrapBase"))) (EVar "rest")) (EApp (EVar "Err") (ELit (LString "interpreter property worker emitted a duplicate bootstrap header"))) (EApp (EVar "Ok") (ETuple (EVar "nonce") (EApp (EVar "joinNl") (EVar "rest"))))))))))))
(DTypeSig false "sentinelBase" (TyCon "String"))
(DFunDef false "sentinelBase" () (ELit (LString "@@__mdk_eval_props__@@")))
(DTypeSig false "rowTag" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "rowTag" ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "row-")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))
(DTypeSig false "preparedTag" (TyCon "String"))
(DFunDef false "preparedTag" () (ELit (LString "prepared")))
(DTypeSig false "rowEndTag" (TyCon "String"))
(DFunDef false "rowEndTag" () (ELit (LString "row-end")))
(DTypeSig true "emitEvalPropPrepared" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "emitEvalPropPrepared" ((PVar "nonce")) (ELet false PWild (EApp (EVar "putStrLn") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EVar "preparedTag"))) (EApp (EVar "flushStdout") (ELit LUnit))))
(DTypeSig true "emitEvalPropRow" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "PropResult") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitEvalPropRow" ((PVar "nonce") (PVar "i") (PVar "row")) (ELet false (PVar "prefix") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce")) (ELet false PWild (EApp (EVar "putStrLn") (EApp (EApp (EVar "sentinelLine") (EVar "prefix")) (EApp (EVar "rowTag") (EVar "i")))) (ELet false PWild (EApp (EVar "putStrLn") (EApp (EVar "stringify") (EApp (EVar "propResultJson") (EVar "row")))) (ELet false PWild (EApp (EVar "putStrLn") (EApp (EApp (EVar "sentinelLine") (EVar "prefix")) (EVar "rowEndTag"))) (EApp (EVar "flushStdout") (ELit LUnit)))))))
(DTypeSig true "emitEvalTestRow" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "ExResult") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "emitEvalTestRow" ((PVar "nonce") (PVar "i") (PVar "name") (PVar "line") (PVar "result")) (ELet false (PVar "prefix") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce")) (ELet false PWild (EApp (EVar "putStrLn") (EApp (EApp (EVar "sentinelLine") (EVar "prefix")) (EApp (EVar "rowTag") (EVar "i")))) (ELet false PWild (EApp (EVar "putStrLn") (EApp (EVar "stringify") (EApp (EApp (EApp (EVar "testResultJson") (EVar "name")) (EVar "line")) (EVar "result")))) (ELet false PWild (EApp (EVar "putStrLn") (EApp (EApp (EVar "sentinelLine") (EVar "prefix")) (EVar "rowEndTag"))) (EApp (EVar "flushStdout") (ELit LUnit)))))))
(DTypeSig true "emitEvalPropEnd" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "emitEvalPropEnd" ((PVar "nonce")) (ELet false PWild (EApp (EVar "putStrLn") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EVar "endTag"))) (EApp (EVar "flushStdout") (ELit LUnit))))
(DTypeSig true "emitEvalPropRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PropResult")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "emitEvalPropRows" ((PVar "nonce") (PVar "rows")) (ELet false PWild (EApp (EVar "emitEvalPropPrepared") (EVar "nonce")) (EApp (EApp (EApp (EVar "emitRows") (EVar "nonce")) (ELit (LInt 0))) (EVar "rows"))))
(DTypeSig false "emitRows" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PropResult")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitRows" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "emitRows" ((PVar "nonce") (PVar "i") (PCons (PVar "row") (PVar "rest"))) (ELet false PWild (EApp (EApp (EApp (EVar "emitEvalPropRow") (EVar "nonce")) (EVar "i")) (EVar "row")) (EApp (EApp (EApp (EVar "emitRows") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig true "propResultJson" (TyFun (TyCon "PropResult") (TyCon "Json")))
(DFunDef false "propResultJson" ((PCon "PropResult" (PVar "engine") (PVar "name") (PVar "status") (PVar "failure") (PVar "detail") (PVar "seed") (PVar "cases"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EVar "engine"))) (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "propStatusText") (EVar "status")))) (ETuple (ELit (LString "failureKind")) (EApp (EVar "propFailureKindJson") (EVar "failure"))) (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "detail"))) (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EVar "seed"))) (ETuple (ELit (LString "cases")) (EApp (EVar "JInt") (EVar "cases"))))))
(DTypeSig true "testResultJson" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "ExResult") (TyCon "Json")))))
(DFunDef false "testResultJson" ((PVar "name") (PVar "line") (PCon "Pass" (PVar "expected") (PVar "actual"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testRowJson") (EVar "name")) (EVar "line")) (ELit (LString "pass"))) (ELit (LString ""))) (EVar "expected")) (EVar "actual")))
(DFunDef false "testResultJson" ((PVar "name") (PVar "line") (PCon "Fail" (PVar "message") (PVar "expected") (PVar "actual"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testRowJson") (EVar "name")) (EVar "line")) (ELit (LString "fail"))) (EVar "message")) (EVar "expected")) (EVar "actual")))
(DFunDef false "testResultJson" ((PVar "name") (PVar "line") (PCon "Errored" (PVar "message"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testRowJson") (EVar "name")) (EVar "line")) (ELit (LString "error"))) (EVar "message")) (ELit (LString ""))) (ELit (LString ""))))
(DTypeSig false "testRowJson" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Json"))))))))
(DFunDef false "testRowJson" ((PVar "name") (PVar "line") (PVar "status") (PVar "message") (PVar "expected") (PVar "actual")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (ELit (LString "test")))) (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EVar "status"))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EVar "message"))) (ETuple (ELit (LString "expected")) (EApp (EVar "JString") (EVar "expected"))) (ETuple (ELit (LString "actual")) (EApp (EVar "JString") (EVar "actual"))))))
(DTypeSig true "propStatusText" (TyFun (TyCon "PropStatus") (TyCon "String")))
(DFunDef false "propStatusText" ((PCon "PropPassedResult")) (ELit (LString "pass")))
(DFunDef false "propStatusText" ((PCon "PropFailedResult")) (ELit (LString "fail")))
(DFunDef false "propStatusText" ((PCon "PropErroredResult")) (ELit (LString "error")))
(DTypeSig true "propFailureKindJson" (TyFun (TyApp (TyCon "Option") (TyCon "PropFailureKind")) (TyCon "Json")))
(DFunDef false "propFailureKindJson" ((PCon "None")) (EVar "JNull"))
(DFunDef false "propFailureKindJson" ((PCon "Some" (PVar "kind"))) (EApp (EVar "JString") (EApp (EVar "propFailureKindText") (EVar "kind"))))
(DTypeSig true "propFailureKindText" (TyFun (TyCon "PropFailureKind") (TyCon "String")))
(DFunDef false "propFailureKindText" ((PCon "PropLawFalse")) (ELit (LString "law-false")))
(DFunDef false "propFailureKindText" ((PCon "PropCapabilityError")) (ELit (LString "capability")))
(DFunDef false "propFailureKindText" ((PCon "PropBuildError")) (ELit (LString "build")))
(DFunDef false "propFailureKindText" ((PCon "PropRuntimeError")) (ELit (LString "runtime")))
(DFunDef false "propFailureKindText" ((PCon "PropProtocolError")) (ELit (LString "protocol")))
(DFunDef false "propFailureKindText" ((PCon "PropTypeError")) (ELit (LString "type")))
(DTypeSig true "decodeEvalPropRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))
(DFunDef false "decodeEvalPropRows" ((PVar "nonce") (PVar "requests") (PVar "stdout")) (EBlock (DoLet false false (PVar "chunks") (EApp (EVar "dropFraming") (EApp (EApp (EVar "chunksOf") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EApp (EVar "splitNl") (EVar "stdout"))))) (DoExpr (EIf (EApp (EApp (EVar "exactTags") (EApp (EApp (EVar "expectedTags") (ELit (LInt 0))) (EVar "requests"))) (EVar "chunks")) (EApp (EApp (EVar "map") (EVar "splitRows")) (EApp (EApp (EApp (EVar "decodeRows") (EVar "requests")) (EVar "chunks")) (ELit (LInt 0)))) (EApp (EVar "Err") (ELit (LString "interpreter property worker emitted an incomplete or malformed transcript")))))))
(DTypeSig true "decodeEvalPropPrefix" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))
(DFunDef false "decodeEvalPropPrefix" ((PVar "nonce") (PVar "requests") (PVar "stdout")) (EMatch (EApp (EApp (EVar "chunksOf") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EApp (EVar "splitNl") (EVar "stdout"))) (arm (PCons (PCon "Chunk" (PVar "tag") PWild PWild) (PVar "chunks")) ((GBool (EBinOp "==" (EVar "tag") (EVar "preparedTag")))) (EApp (EVar "Some") (EApp (EVar "splitRows") (EApp (EApp (EApp (EVar "prefixRows") (EVar "requests")) (EApp (EVar "dropFraming") (EVar "chunks"))) (ELit (LInt 0)))))) (arm PWild () (EVar "None"))))
(DTypeSig false "splitRows" (TyFun (TyApp (TyCon "List") (TyCon "WorkerRow")) (TyTuple (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult"))))))
(DFunDef false "splitRows" ((PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "splitRows" ((PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "props") (PVar "tests")) (EApp (EVar "splitRows") (EVar "rest"))) (DoExpr (EMatch (EVar "row") (arm (PCon "WorkerPropRow" (PVar "result")) () (ETuple (EBinOp "::" (EVar "result") (EVar "props")) (EVar "tests"))) (arm (PCon "WorkerTestRow" (PVar "name") (PVar "line") (PVar "result")) () (ETuple (EVar "props") (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EVar "result")) (EVar "tests"))))))))
(DTypeSig false "prefixRows" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "WorkerRow"))))))
(DFunDef false "prefixRows" ((PCons (PVar "request") (PVar "rest")) (PCons (PCon "Chunk" (PVar "tag") (PVar "lines") (PCon "True")) (PVar "chunks")) (PVar "i")) (EIf (EBinOp "==" (EVar "tag") (EApp (EVar "rowTag") (EVar "i"))) (EMatch (EApp (EApp (EVar "decodeRow") (EVar "request")) (EVar "lines")) (arm (PCon "Ok" (PVar "row")) () (EBinOp "::" (EVar "row") (EApp (EApp (EApp (EVar "prefixRows") (EVar "rest")) (EVar "chunks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (arm (PCon "Err" PWild) () (EListLit))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "prefixRows" (PWild PWild PWild) (EListLit))
(DTypeSig false "dropFraming" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyApp (TyCon "List") (TyCon "Chunk"))))
(DFunDef false "dropFraming" ((PVar "chunks")) (EApp (EApp (EVar "filter") (ELam ((PVar "chunk")) (EApp (EVar "not") (EApp (EVar "isFraming") (EVar "chunk"))))) (EVar "chunks")))
(DTypeSig false "isFraming" (TyFun (TyCon "Chunk") (TyCon "Bool")))
(DFunDef false "isFraming" ((PCon "Chunk" (PVar "tag") PWild PWild)) (EBinOp "||" (EBinOp "==" (EVar "tag") (EVar "preparedTag")) (EBinOp "==" (EVar "tag") (EVar "rowEndTag"))))
(DTypeSig false "expectedTags" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "expectedTags" (PWild (PList)) (EListLit (EVar "endTag")))
(DFunDef false "expectedTags" ((PVar "i") (PCons PWild (PVar "rest"))) (EBinOp "::" (EApp (EVar "rowTag") (EVar "i")) (EApp (EApp (EVar "expectedTags") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "exactTags" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyCon "Bool"))))
(DFunDef false "exactTags" ((PList) (PList)) (EVar "True"))
(DFunDef false "exactTags" ((PCons (PVar "expected") (PVar "rest")) (PCons (PCon "Chunk" (PVar "actual") (PVar "lines") (PVar "terminated")) (PVar "chunks"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "expected") (EVar "actual")) (EIf (EBinOp "==" (EVar "expected") (EVar "endTag")) (EBinOp "&&" (EApp (EVar "not") (EVar "terminated")) (EBinOp "==" (EVar "lines") (EListLit (ELit (LString ""))))) (EVar "terminated"))) (EApp (EApp (EVar "exactTags") (EVar "rest")) (EVar "chunks"))))
(DFunDef false "exactTags" (PWild PWild) (EVar "False"))
(DTypeSig false "decodeRows" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "WorkerRow")))))))
(DFunDef false "decodeRows" ((PList) (PList (PCon "Chunk" (PVar "tag") PWild PWild)) PWild) (EIf (EBinOp "==" (EVar "tag") (EVar "endTag")) (EApp (EVar "Ok") (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "decodeRows" ((PList) PWild PWild) (EApp (EVar "Err") (ELit (LString "interpreter property worker omitted its terminator"))))
(DFunDef false "decodeRows" ((PCons (PVar "request") (PVar "rest")) (PCons (PCon "Chunk" (PVar "tag") (PVar "lines") PWild) (PVar "chunks")) (PVar "i")) (EIf (EBinOp "/=" (EVar "tag") (EApp (EVar "rowTag") (EVar "i"))) (EApp (EVar "Err") (ELit (LString "interpreter property worker row order changed"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decodeRow") (EVar "request")) (EVar "lines"))) (ELam ((PVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "decodeRows") (EVar "rest")) (EVar "chunks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (ELam ((PVar "rows")) (EApp (EVar "Ok") (EBinOp "::" (EVar "row") (EVar "rows"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "decodeRows" (PWild PWild PWild) (EApp (EVar "Err") (ELit (LString "interpreter property worker omitted a requested row"))))
(DTypeSig false "decodeRow" (TyFun (TyCon "EvalWorkerRequest") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "WorkerRow")))))
(DFunDef false "decodeRow" ((PVar "request") (PList (PVar "line"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parse") (EVar "line"))) (ELam ((PVar "json")) (EMatch (EVar "request") (arm (PCon "EvalPropRequest" (PVar "propRequest")) () (EApp (EApp (EVar "map") (EVar "WorkerPropRow")) (EApp (EApp (EVar "decodeResult") (EVar "propRequest")) (EVar "json")))) (arm (PCon "EvalTestRequest" PWild (PVar "name") (PVar "testLine")) () (EApp (EApp (EApp (EVar "decodeTestRow") (EVar "name")) (EVar "testLine")) (EVar "json")))))))
(DFunDef false "decodeRow" (PWild PWild) (EApp (EVar "Err") (ELit (LString "interpreter property worker row was not one JSON value"))))
(DTypeSig false "decodeResult" (TyFun (TyCon "PropRequest") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PropResult")))))
(DFunDef false "decodeResult" ((PVar "request") (PVar "json")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "engine"))) (EVar "json"))) (ELam ((PVar "engine")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "name"))) (EVar "json"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "status"))) (EVar "json"))) (ELam ((PVar "status")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "requiredFailure") (EVar "json"))) (ELam ((PVar "failure")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "detail"))) (EVar "json"))) (ELam ((PVar "detail")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredInt") (ELit (LString "seed"))) (EVar "json"))) (ELam ((PVar "seed")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredInt") (ELit (LString "cases"))) (EVar "json"))) (ELam ((PVar "cases")) (EIf (EBinOp "/=" (EVar "engine") (ELit (LString "eval"))) (EApp (EVar "Err") (ELit (LString "interpreter property worker changed a row engine"))) (EIf (EBinOp "/=" (EVar "name") (EApp (EVar "propRequestName") (EVar "request"))) (EApp (EVar "Err") (ELit (LString "interpreter property worker changed a row name"))) (EIf (EBinOp "||" (EBinOp "/=" (EVar "seed") (EApp (EVar "propRequestSeed") (EVar "request"))) (EBinOp "/=" (EVar "cases") (EApp (EVar "propRequestCases") (EVar "request")))) (EApp (EVar "Err") (ELit (LString "interpreter property worker changed a row replay request"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseStatus") (EVar "status"))) (ELam ((PVar "parsedStatus")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validateFailure") (EVar "parsedStatus")) (EVar "failure"))) (ELam ((PVar "checkedFailure")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "parsedStatus")) (EVar "checkedFailure")) (EVar "detail")) (EVar "seed")) (EVar "cases")))))))))))))))))))))))))
(DTypeSig false "decodeTestRow" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "WorkerRow"))))))
(DFunDef false "decodeTestRow" ((PVar "expectedName") (PVar "expectedLine") (PVar "json")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "kind"))) (EVar "json"))) (ELam ((PVar "kind")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "name"))) (EVar "json"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredInt") (ELit (LString "line"))) (EVar "json"))) (ELam ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "status"))) (EVar "json"))) (ELam ((PVar "status")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "message"))) (EVar "json"))) (ELam ((PVar "message")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "expected"))) (EVar "json"))) (ELam ((PVar "expected")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "actual"))) (EVar "json"))) (ELam ((PVar "actual")) (EIf (EBinOp "/=" (EVar "kind") (ELit (LString "test"))) (EApp (EVar "Err") (ELit (LString "interpreter test worker row is not a test row"))) (EIf (EBinOp "||" (EBinOp "/=" (EVar "name") (EVar "expectedName")) (EBinOp "/=" (EVar "line") (EVar "expectedLine"))) (EApp (EVar "Err") (ELit (LString "interpreter test worker changed a row name or line"))) (EMatch (EVar "status") (arm (PLit (LString "pass")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "WorkerTestRow") (EVar "name")) (EVar "line")) (EApp (EApp (EVar "Pass") (EVar "expected")) (EVar "actual"))))) (arm (PLit (LString "fail")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "WorkerTestRow") (EVar "name")) (EVar "line")) (EApp (EApp (EApp (EVar "Fail") (EVar "message")) (EVar "expected")) (EVar "actual"))))) (arm (PLit (LString "error")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "WorkerTestRow") (EVar "name")) (EVar "line")) (EApp (EVar "Errored") (EVar "message"))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "interpreter test worker row has an invalid status"))))))))))))))))))))))
(DTypeSig false "requiredString" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "requiredString" ((PVar "name") (PVar "json")) (EMatch (EApp (EApp (EVar "flatMap") (EVar "asString")) (EApp (EApp (EVar "get") (EVar "name")) (EVar "json"))) (arm (PCon "Some" (PVar "value")) () (EApp (EVar "Ok") (EVar "value"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter property worker row has no string ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "name")))) (ELit (LString "")))))))
(DTypeSig false "requiredInt" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "requiredInt" ((PVar "name") (PVar "json")) (EMatch (EApp (EApp (EVar "flatMap") (EVar "asInt")) (EApp (EApp (EVar "get") (EVar "name")) (EVar "json"))) (arm (PCon "Some" (PVar "value")) () (EApp (EVar "Ok") (EVar "value"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter property worker row has no integer ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "name")))) (ELit (LString "")))))))
(DTypeSig false "requiredFailure" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "PropFailureKind")))))
(DFunDef false "requiredFailure" ((PVar "json")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "failureKind"))) (EVar "json")) (arm (PCon "Some" (PCon "JNull")) () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Some" (PCon "JString" (PVar "text"))) () (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EVar "parseFailure") (EVar "text")))) (arm PWild () (EApp (EVar "Err") (ELit (LString "interpreter property worker row has an invalid failureKind"))))))
(DTypeSig false "parseStatus" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PropStatus"))))
(DFunDef false "parseStatus" ((PLit (LString "pass"))) (EApp (EVar "Ok") (EVar "PropPassedResult")))
(DFunDef false "parseStatus" ((PLit (LString "fail"))) (EApp (EVar "Ok") (EVar "PropFailedResult")))
(DFunDef false "parseStatus" ((PLit (LString "error"))) (EApp (EVar "Ok") (EVar "PropErroredResult")))
(DFunDef false "parseStatus" (PWild) (EApp (EVar "Err") (ELit (LString "interpreter property worker row has an invalid status"))))
(DTypeSig false "parseFailure" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PropFailureKind"))))
(DFunDef false "parseFailure" ((PLit (LString "law-false"))) (EApp (EVar "Ok") (EVar "PropLawFalse")))
(DFunDef false "parseFailure" ((PLit (LString "capability"))) (EApp (EVar "Ok") (EVar "PropCapabilityError")))
(DFunDef false "parseFailure" ((PLit (LString "build"))) (EApp (EVar "Ok") (EVar "PropBuildError")))
(DFunDef false "parseFailure" ((PLit (LString "runtime"))) (EApp (EVar "Ok") (EVar "PropRuntimeError")))
(DFunDef false "parseFailure" ((PLit (LString "protocol"))) (EApp (EVar "Ok") (EVar "PropProtocolError")))
(DFunDef false "parseFailure" ((PLit (LString "type"))) (EApp (EVar "Ok") (EVar "PropTypeError")))
(DFunDef false "parseFailure" (PWild) (EApp (EVar "Err") (ELit (LString "interpreter property worker row has an invalid failureKind"))))
(DTypeSig false "validateFailure" (TyFun (TyCon "PropStatus") (TyFun (TyApp (TyCon "Option") (TyCon "PropFailureKind")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "PropFailureKind"))))))
(DFunDef false "validateFailure" ((PCon "PropPassedResult") (PCon "None")) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "validateFailure" ((PCon "PropFailedResult") (PCon "Some" (PCon "PropLawFalse"))) (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "PropLawFalse"))))
(DFunDef false "validateFailure" ((PCon "PropErroredResult") (PCon "Some" (PCon "PropLawFalse"))) (EApp (EVar "Err") (ELit (LString "interpreter property worker row has an invalid status/failureKind pair"))))
(DFunDef false "validateFailure" ((PCon "PropErroredResult") (PCon "Some" (PVar "kind"))) (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "kind"))))
(DFunDef false "validateFailure" (PWild PWild) (EApp (EVar "Err") (ELit (LString "interpreter property worker row has an invalid status/failureKind pair"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "parse" false) (mem "stringify" false) (mem "get" false) (mem "asInt" false) (mem "asString" false))))
(DUse false (UseGroup ("support" "util") ((mem "splitNl" false) (mem "joinNl" false) (mem "startsWith" false) (mem "anyList" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "ExResult" true))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "Chunk" true) (mem "chunksOf" false) (mem "endTag" false) (mem "mintNonce" false) (mem "noncedPrefix" false) (mem "sentinelLine" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "PropResult" true) (mem "PropStatus" true) (mem "PropFailureKind" true) (mem "PropRequest" false) (mem "propRequestName" false) (mem "propRequestSeed" false) (mem "propRequestCases" false))))
(DData Public "EvalWorkerRequest" () ((variant "EvalPropRequest" (ConPos (TyCon "PropRequest"))) (variant "EvalTestRequest" (ConPos (TyCon "Int") (TyCon "String") (TyCon "Int")))) ())
(DData Private "WorkerRow" () ((variant "WorkerPropRow" (ConPos (TyCon "PropResult"))) (variant "WorkerTestRow" (ConPos (TyCon "String") (TyCon "Int") (TyCon "ExResult")))) ())
(DTypeSig false "bootstrapBase" (TyCon "String"))
(DFunDef false "bootstrapBase" () (ELit (LString "@@__mdk_eval_props_bootstrap__@@ ")))
(DTypeSig true "startEvalPropWorker" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "startEvalPropWorker" (PWild) (EBlock (DoLet false false (PVar "nonce") (EApp (EVar "mintNonce") (ELit LUnit))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "bootstrapBase"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "nonce"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit))) (DoExpr (EVar "nonce"))))
(DTypeSig true "takeEvalPropBootstrap" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "takeEvalPropBootstrap" ((PVar "stdout")) (EMatch (EApp (EVar "splitNl") (EVar "stdout")) (arm (PList) () (EApp (EVar "Err") (ELit (LString "interpreter property worker omitted its bootstrap header")))) (arm (PCons (PVar "header") (PVar "rest")) () (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "bootstrapBase")) (EVar "header"))) (EApp (EVar "Err") (ELit (LString "interpreter property worker emitted a malformed bootstrap header"))) (EBlock (DoLet false false (PVar "nonce") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "bootstrapBase"))) (EApp (EVar "stringLength") (EVar "header"))) (EVar "header"))) (DoExpr (EIf (EBinOp "==" (EVar "nonce") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "interpreter property worker emitted an empty bootstrap nonce"))) (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "startsWith") (EVar "bootstrapBase"))) (EVar "rest")) (EApp (EVar "Err") (ELit (LString "interpreter property worker emitted a duplicate bootstrap header"))) (EApp (EVar "Ok") (ETuple (EVar "nonce") (EApp (EVar "joinNl") (EVar "rest"))))))))))))
(DTypeSig false "sentinelBase" (TyCon "String"))
(DFunDef false "sentinelBase" () (ELit (LString "@@__mdk_eval_props__@@")))
(DTypeSig false "rowTag" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "rowTag" ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "row-")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))
(DTypeSig false "preparedTag" (TyCon "String"))
(DFunDef false "preparedTag" () (ELit (LString "prepared")))
(DTypeSig false "rowEndTag" (TyCon "String"))
(DFunDef false "rowEndTag" () (ELit (LString "row-end")))
(DTypeSig true "emitEvalPropPrepared" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "emitEvalPropPrepared" ((PVar "nonce")) (ELet false PWild (EApp (EVar "putStrLn") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EVar "preparedTag"))) (EApp (EVar "flushStdout") (ELit LUnit))))
(DTypeSig true "emitEvalPropRow" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "PropResult") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitEvalPropRow" ((PVar "nonce") (PVar "i") (PVar "row")) (ELet false (PVar "prefix") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce")) (ELet false PWild (EApp (EVar "putStrLn") (EApp (EApp (EVar "sentinelLine") (EVar "prefix")) (EApp (EVar "rowTag") (EVar "i")))) (ELet false PWild (EApp (EVar "putStrLn") (EApp (EVar "stringify") (EApp (EVar "propResultJson") (EVar "row")))) (ELet false PWild (EApp (EVar "putStrLn") (EApp (EApp (EVar "sentinelLine") (EVar "prefix")) (EVar "rowEndTag"))) (EApp (EVar "flushStdout") (ELit LUnit)))))))
(DTypeSig true "emitEvalTestRow" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "ExResult") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "emitEvalTestRow" ((PVar "nonce") (PVar "i") (PVar "name") (PVar "line") (PVar "result")) (ELet false (PVar "prefix") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce")) (ELet false PWild (EApp (EVar "putStrLn") (EApp (EApp (EVar "sentinelLine") (EVar "prefix")) (EApp (EVar "rowTag") (EVar "i")))) (ELet false PWild (EApp (EVar "putStrLn") (EApp (EVar "stringify") (EApp (EApp (EApp (EVar "testResultJson") (EVar "name")) (EVar "line")) (EVar "result")))) (ELet false PWild (EApp (EVar "putStrLn") (EApp (EApp (EVar "sentinelLine") (EVar "prefix")) (EVar "rowEndTag"))) (EApp (EVar "flushStdout") (ELit LUnit)))))))
(DTypeSig true "emitEvalPropEnd" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "emitEvalPropEnd" ((PVar "nonce")) (ELet false PWild (EApp (EVar "putStrLn") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EVar "endTag"))) (EApp (EVar "flushStdout") (ELit LUnit))))
(DTypeSig true "emitEvalPropRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PropResult")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "emitEvalPropRows" ((PVar "nonce") (PVar "rows")) (ELet false PWild (EApp (EVar "emitEvalPropPrepared") (EVar "nonce")) (EApp (EApp (EApp (EVar "emitRows") (EVar "nonce")) (ELit (LInt 0))) (EVar "rows"))))
(DTypeSig false "emitRows" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PropResult")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitRows" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "emitRows" ((PVar "nonce") (PVar "i") (PCons (PVar "row") (PVar "rest"))) (ELet false PWild (EApp (EApp (EApp (EVar "emitEvalPropRow") (EVar "nonce")) (EVar "i")) (EVar "row")) (EApp (EApp (EApp (EVar "emitRows") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig true "propResultJson" (TyFun (TyCon "PropResult") (TyCon "Json")))
(DFunDef false "propResultJson" ((PCon "PropResult" (PVar "engine") (PVar "name") (PVar "status") (PVar "failure") (PVar "detail") (PVar "seed") (PVar "cases"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EVar "engine"))) (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "propStatusText") (EVar "status")))) (ETuple (ELit (LString "failureKind")) (EApp (EVar "propFailureKindJson") (EVar "failure"))) (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "detail"))) (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EVar "seed"))) (ETuple (ELit (LString "cases")) (EApp (EVar "JInt") (EVar "cases"))))))
(DTypeSig true "testResultJson" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "ExResult") (TyCon "Json")))))
(DFunDef false "testResultJson" ((PVar "name") (PVar "line") (PCon "Pass" (PVar "expected") (PVar "actual"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testRowJson") (EVar "name")) (EVar "line")) (ELit (LString "pass"))) (ELit (LString ""))) (EVar "expected")) (EVar "actual")))
(DFunDef false "testResultJson" ((PVar "name") (PVar "line") (PCon "Fail" (PVar "message") (PVar "expected") (PVar "actual"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testRowJson") (EVar "name")) (EVar "line")) (ELit (LString "fail"))) (EVar "message")) (EVar "expected")) (EVar "actual")))
(DFunDef false "testResultJson" ((PVar "name") (PVar "line") (PCon "Errored" (PVar "message"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testRowJson") (EVar "name")) (EVar "line")) (ELit (LString "error"))) (EVar "message")) (ELit (LString ""))) (ELit (LString ""))))
(DTypeSig false "testRowJson" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Json"))))))))
(DFunDef false "testRowJson" ((PVar "name") (PVar "line") (PVar "status") (PVar "message") (PVar "expected") (PVar "actual")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (ELit (LString "test")))) (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EVar "status"))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EVar "message"))) (ETuple (ELit (LString "expected")) (EApp (EVar "JString") (EVar "expected"))) (ETuple (ELit (LString "actual")) (EApp (EVar "JString") (EVar "actual"))))))
(DTypeSig true "propStatusText" (TyFun (TyCon "PropStatus") (TyCon "String")))
(DFunDef false "propStatusText" ((PCon "PropPassedResult")) (ELit (LString "pass")))
(DFunDef false "propStatusText" ((PCon "PropFailedResult")) (ELit (LString "fail")))
(DFunDef false "propStatusText" ((PCon "PropErroredResult")) (ELit (LString "error")))
(DTypeSig true "propFailureKindJson" (TyFun (TyApp (TyCon "Option") (TyCon "PropFailureKind")) (TyCon "Json")))
(DFunDef false "propFailureKindJson" ((PCon "None")) (EVar "JNull"))
(DFunDef false "propFailureKindJson" ((PCon "Some" (PVar "kind"))) (EApp (EVar "JString") (EApp (EVar "propFailureKindText") (EVar "kind"))))
(DTypeSig true "propFailureKindText" (TyFun (TyCon "PropFailureKind") (TyCon "String")))
(DFunDef false "propFailureKindText" ((PCon "PropLawFalse")) (ELit (LString "law-false")))
(DFunDef false "propFailureKindText" ((PCon "PropCapabilityError")) (ELit (LString "capability")))
(DFunDef false "propFailureKindText" ((PCon "PropBuildError")) (ELit (LString "build")))
(DFunDef false "propFailureKindText" ((PCon "PropRuntimeError")) (ELit (LString "runtime")))
(DFunDef false "propFailureKindText" ((PCon "PropProtocolError")) (ELit (LString "protocol")))
(DFunDef false "propFailureKindText" ((PCon "PropTypeError")) (ELit (LString "type")))
(DTypeSig true "decodeEvalPropRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))
(DFunDef false "decodeEvalPropRows" ((PVar "nonce") (PVar "requests") (PVar "stdout")) (EBlock (DoLet false false (PVar "chunks") (EApp (EVar "dropFraming") (EApp (EApp (EVar "chunksOf") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EApp (EVar "splitNl") (EVar "stdout"))))) (DoExpr (EIf (EApp (EApp (EVar "exactTags") (EApp (EApp (EVar "expectedTags") (ELit (LInt 0))) (EVar "requests"))) (EVar "chunks")) (EApp (EApp (EMethodRef "map") (EVar "splitRows")) (EApp (EApp (EApp (EVar "decodeRows") (EVar "requests")) (EVar "chunks")) (ELit (LInt 0)))) (EApp (EVar "Err") (ELit (LString "interpreter property worker emitted an incomplete or malformed transcript")))))))
(DTypeSig true "decodeEvalPropPrefix" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))
(DFunDef false "decodeEvalPropPrefix" ((PVar "nonce") (PVar "requests") (PVar "stdout")) (EMatch (EApp (EApp (EVar "chunksOf") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EApp (EVar "splitNl") (EVar "stdout"))) (arm (PCons (PCon "Chunk" (PVar "tag") PWild PWild) (PVar "chunks")) ((GBool (EBinOp "==" (EVar "tag") (EVar "preparedTag")))) (EApp (EVar "Some") (EApp (EVar "splitRows") (EApp (EApp (EApp (EVar "prefixRows") (EVar "requests")) (EApp (EVar "dropFraming") (EVar "chunks"))) (ELit (LInt 0)))))) (arm PWild () (EVar "None"))))
(DTypeSig false "splitRows" (TyFun (TyApp (TyCon "List") (TyCon "WorkerRow")) (TyTuple (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult"))))))
(DFunDef false "splitRows" ((PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "splitRows" ((PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "props") (PVar "tests")) (EApp (EVar "splitRows") (EVar "rest"))) (DoExpr (EMatch (EVar "row") (arm (PCon "WorkerPropRow" (PVar "result")) () (ETuple (EBinOp "::" (EVar "result") (EVar "props")) (EVar "tests"))) (arm (PCon "WorkerTestRow" (PVar "name") (PVar "line") (PVar "result")) () (ETuple (EVar "props") (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EVar "result")) (EVar "tests"))))))))
(DTypeSig false "prefixRows" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "WorkerRow"))))))
(DFunDef false "prefixRows" ((PCons (PVar "request") (PVar "rest")) (PCons (PCon "Chunk" (PVar "tag") (PVar "lines") (PCon "True")) (PVar "chunks")) (PVar "i")) (EIf (EBinOp "==" (EVar "tag") (EApp (EVar "rowTag") (EVar "i"))) (EMatch (EApp (EApp (EVar "decodeRow") (EVar "request")) (EVar "lines")) (arm (PCon "Ok" (PVar "row")) () (EBinOp "::" (EVar "row") (EApp (EApp (EApp (EVar "prefixRows") (EVar "rest")) (EVar "chunks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (arm (PCon "Err" PWild) () (EListLit))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "prefixRows" (PWild PWild PWild) (EListLit))
(DTypeSig false "dropFraming" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyApp (TyCon "List") (TyCon "Chunk"))))
(DFunDef false "dropFraming" ((PVar "chunks")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "chunk")) (EApp (EVar "not") (EApp (EVar "isFraming") (EVar "chunk"))))) (EVar "chunks")))
(DTypeSig false "isFraming" (TyFun (TyCon "Chunk") (TyCon "Bool")))
(DFunDef false "isFraming" ((PCon "Chunk" (PVar "tag") PWild PWild)) (EBinOp "||" (EBinOp "==" (EVar "tag") (EVar "preparedTag")) (EBinOp "==" (EVar "tag") (EVar "rowEndTag"))))
(DTypeSig false "expectedTags" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "expectedTags" (PWild (PList)) (EListLit (EVar "endTag")))
(DFunDef false "expectedTags" ((PVar "i") (PCons PWild (PVar "rest"))) (EBinOp "::" (EApp (EVar "rowTag") (EVar "i")) (EApp (EApp (EVar "expectedTags") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "exactTags" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyCon "Bool"))))
(DFunDef false "exactTags" ((PList) (PList)) (EVar "True"))
(DFunDef false "exactTags" ((PCons (PVar "expected") (PVar "rest")) (PCons (PCon "Chunk" (PVar "actual") (PVar "lines") (PVar "terminated")) (PVar "chunks"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "expected") (EVar "actual")) (EIf (EBinOp "==" (EVar "expected") (EVar "endTag")) (EBinOp "&&" (EApp (EVar "not") (EVar "terminated")) (EBinOp "==" (EVar "lines") (EListLit (ELit (LString ""))))) (EVar "terminated"))) (EApp (EApp (EVar "exactTags") (EVar "rest")) (EVar "chunks"))))
(DFunDef false "exactTags" (PWild PWild) (EVar "False"))
(DTypeSig false "decodeRows" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "WorkerRow")))))))
(DFunDef false "decodeRows" ((PList) (PList (PCon "Chunk" (PVar "tag") PWild PWild)) PWild) (EIf (EBinOp "==" (EVar "tag") (EVar "endTag")) (EApp (EVar "Ok") (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "decodeRows" ((PList) PWild PWild) (EApp (EVar "Err") (ELit (LString "interpreter property worker omitted its terminator"))))
(DFunDef false "decodeRows" ((PCons (PVar "request") (PVar "rest")) (PCons (PCon "Chunk" (PVar "tag") (PVar "lines") PWild) (PVar "chunks")) (PVar "i")) (EIf (EBinOp "/=" (EVar "tag") (EApp (EVar "rowTag") (EVar "i"))) (EApp (EVar "Err") (ELit (LString "interpreter property worker row order changed"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decodeRow") (EVar "request")) (EVar "lines"))) (ELam ((PVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "decodeRows") (EVar "rest")) (EVar "chunks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (ELam ((PVar "rows")) (EApp (EVar "Ok") (EBinOp "::" (EVar "row") (EVar "rows"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "decodeRows" (PWild PWild PWild) (EApp (EVar "Err") (ELit (LString "interpreter property worker omitted a requested row"))))
(DTypeSig false "decodeRow" (TyFun (TyCon "EvalWorkerRequest") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "WorkerRow")))))
(DFunDef false "decodeRow" ((PVar "request") (PList (PVar "line"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parse") (EVar "line"))) (ELam ((PVar "json")) (EMatch (EVar "request") (arm (PCon "EvalPropRequest" (PVar "propRequest")) () (EApp (EApp (EMethodRef "map") (EVar "WorkerPropRow")) (EApp (EApp (EVar "decodeResult") (EVar "propRequest")) (EVar "json")))) (arm (PCon "EvalTestRequest" PWild (PVar "name") (PVar "testLine")) () (EApp (EApp (EApp (EVar "decodeTestRow") (EVar "name")) (EVar "testLine")) (EVar "json")))))))
(DFunDef false "decodeRow" (PWild PWild) (EApp (EVar "Err") (ELit (LString "interpreter property worker row was not one JSON value"))))
(DTypeSig false "decodeResult" (TyFun (TyCon "PropRequest") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PropResult")))))
(DFunDef false "decodeResult" ((PVar "request") (PVar "json")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "engine"))) (EVar "json"))) (ELam ((PVar "engine")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "name"))) (EVar "json"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "status"))) (EVar "json"))) (ELam ((PVar "status")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "requiredFailure") (EVar "json"))) (ELam ((PVar "failure")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "detail"))) (EVar "json"))) (ELam ((PVar "detail")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredInt") (ELit (LString "seed"))) (EVar "json"))) (ELam ((PVar "seed")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredInt") (ELit (LString "cases"))) (EVar "json"))) (ELam ((PVar "cases")) (EIf (EBinOp "/=" (EVar "engine") (ELit (LString "eval"))) (EApp (EVar "Err") (ELit (LString "interpreter property worker changed a row engine"))) (EIf (EBinOp "/=" (EVar "name") (EApp (EVar "propRequestName") (EVar "request"))) (EApp (EVar "Err") (ELit (LString "interpreter property worker changed a row name"))) (EIf (EBinOp "||" (EBinOp "/=" (EVar "seed") (EApp (EVar "propRequestSeed") (EVar "request"))) (EBinOp "/=" (EVar "cases") (EApp (EVar "propRequestCases") (EVar "request")))) (EApp (EVar "Err") (ELit (LString "interpreter property worker changed a row replay request"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseStatus") (EVar "status"))) (ELam ((PVar "parsedStatus")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validateFailure") (EVar "parsedStatus")) (EVar "failure"))) (ELam ((PVar "checkedFailure")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "parsedStatus")) (EVar "checkedFailure")) (EVar "detail")) (EVar "seed")) (EVar "cases")))))))))))))))))))))))))
(DTypeSig false "decodeTestRow" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "WorkerRow"))))))
(DFunDef false "decodeTestRow" ((PVar "expectedName") (PVar "expectedLine") (PVar "json")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "kind"))) (EVar "json"))) (ELam ((PVar "kind")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "name"))) (EVar "json"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredInt") (ELit (LString "line"))) (EVar "json"))) (ELam ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "status"))) (EVar "json"))) (ELam ((PVar "status")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "message"))) (EVar "json"))) (ELam ((PVar "message")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "expected"))) (EVar "json"))) (ELam ((PVar "expected")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "requiredString") (ELit (LString "actual"))) (EVar "json"))) (ELam ((PVar "actual")) (EIf (EBinOp "/=" (EVar "kind") (ELit (LString "test"))) (EApp (EVar "Err") (ELit (LString "interpreter test worker row is not a test row"))) (EIf (EBinOp "||" (EBinOp "/=" (EVar "name") (EVar "expectedName")) (EBinOp "/=" (EVar "line") (EVar "expectedLine"))) (EApp (EVar "Err") (ELit (LString "interpreter test worker changed a row name or line"))) (EMatch (EVar "status") (arm (PLit (LString "pass")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "WorkerTestRow") (EVar "name")) (EVar "line")) (EApp (EApp (EVar "Pass") (EVar "expected")) (EVar "actual"))))) (arm (PLit (LString "fail")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "WorkerTestRow") (EVar "name")) (EVar "line")) (EApp (EApp (EApp (EVar "Fail") (EVar "message")) (EVar "expected")) (EVar "actual"))))) (arm (PLit (LString "error")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "WorkerTestRow") (EVar "name")) (EVar "line")) (EApp (EVar "Errored") (EVar "message"))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "interpreter test worker row has an invalid status"))))))))))))))))))))))
(DTypeSig false "requiredString" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "requiredString" ((PVar "name") (PVar "json")) (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "asString")) (EApp (EApp (EVar "get") (EVar "name")) (EVar "json"))) (arm (PCon "Some" (PVar "value")) () (EApp (EVar "Ok") (EVar "value"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter property worker row has no string ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "name")))) (ELit (LString "")))))))
(DTypeSig false "requiredInt" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "requiredInt" ((PVar "name") (PVar "json")) (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "asInt")) (EApp (EApp (EVar "get") (EVar "name")) (EVar "json"))) (arm (PCon "Some" (PVar "value")) () (EApp (EVar "Ok") (EVar "value"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter property worker row has no integer ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "name")))) (ELit (LString "")))))))
(DTypeSig false "requiredFailure" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "PropFailureKind")))))
(DFunDef false "requiredFailure" ((PVar "json")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "failureKind"))) (EVar "json")) (arm (PCon "Some" (PCon "JNull")) () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Some" (PCon "JString" (PVar "text"))) () (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EVar "parseFailure") (EVar "text")))) (arm PWild () (EApp (EVar "Err") (ELit (LString "interpreter property worker row has an invalid failureKind"))))))
(DTypeSig false "parseStatus" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PropStatus"))))
(DFunDef false "parseStatus" ((PLit (LString "pass"))) (EApp (EVar "Ok") (EVar "PropPassedResult")))
(DFunDef false "parseStatus" ((PLit (LString "fail"))) (EApp (EVar "Ok") (EVar "PropFailedResult")))
(DFunDef false "parseStatus" ((PLit (LString "error"))) (EApp (EVar "Ok") (EVar "PropErroredResult")))
(DFunDef false "parseStatus" (PWild) (EApp (EVar "Err") (ELit (LString "interpreter property worker row has an invalid status"))))
(DTypeSig false "parseFailure" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PropFailureKind"))))
(DFunDef false "parseFailure" ((PLit (LString "law-false"))) (EApp (EVar "Ok") (EVar "PropLawFalse")))
(DFunDef false "parseFailure" ((PLit (LString "capability"))) (EApp (EVar "Ok") (EVar "PropCapabilityError")))
(DFunDef false "parseFailure" ((PLit (LString "build"))) (EApp (EVar "Ok") (EVar "PropBuildError")))
(DFunDef false "parseFailure" ((PLit (LString "runtime"))) (EApp (EVar "Ok") (EVar "PropRuntimeError")))
(DFunDef false "parseFailure" ((PLit (LString "protocol"))) (EApp (EVar "Ok") (EVar "PropProtocolError")))
(DFunDef false "parseFailure" ((PLit (LString "type"))) (EApp (EVar "Ok") (EVar "PropTypeError")))
(DFunDef false "parseFailure" (PWild) (EApp (EVar "Err") (ELit (LString "interpreter property worker row has an invalid failureKind"))))
(DTypeSig false "validateFailure" (TyFun (TyCon "PropStatus") (TyFun (TyApp (TyCon "Option") (TyCon "PropFailureKind")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "PropFailureKind"))))))
(DFunDef false "validateFailure" ((PCon "PropPassedResult") (PCon "None")) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "validateFailure" ((PCon "PropFailedResult") (PCon "Some" (PCon "PropLawFalse"))) (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "PropLawFalse"))))
(DFunDef false "validateFailure" ((PCon "PropErroredResult") (PCon "Some" (PCon "PropLawFalse"))) (EApp (EVar "Err") (ELit (LString "interpreter property worker row has an invalid status/failureKind pair"))))
(DFunDef false "validateFailure" ((PCon "PropErroredResult") (PCon "Some" (PVar "kind"))) (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "kind"))))
(DFunDef false "validateFailure" (PWild PWild) (EApp (EVar "Err") (ELit (LString "interpreter property worker row has an invalid status/failureKind pair"))))
