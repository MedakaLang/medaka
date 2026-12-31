# META
source_lines=179
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_message.mdk — the JSON-RPC messages of `medaka lsp`: their framing on
-- stdin and stdout, the envelopes of an answer, the fields a request is read by, which
-- waiting messages take another back, and the session log.

import array.{get as arrayAt}
import int as Int
import json.{Json(..), jObject, render, parse, get, asString}
import regex.{Regex, compileOrPanic, find}
import string.{stripCR}
import support.util.{utf8Len}

-- params.textDocument.uri for a request.
export
requestUri : Json -> Option String
requestUri params = fieldStr "uri" (fieldOr "textDocument" params)

-- The session log is append-only.  A message is logged as received before it is handled
-- and `handled` is logged after, each line durable before the next step, so a `recv` with
-- no `handled` below it is the message a panic was in.
logFilePath : Unit -> <IO> String
logFilePath _ = match getEnv "MEDAKA_LSP_LOG"
  Some v => if v == "" then "/tmp/medaka-lsp.log" else v
  None => "/tmp/medaka-lsp.log"

export
logLine : String -> <IO> Unit
logLine s =
  let ts = wallTimeSec ()
  bestEffort
    "the log is diagnostic only; a failed append must not take the language server down"
    (appendFile
      (logFilePath ())
      (stringConcat [floatToString ts, " ", s, "\n"]))

-- Write a JSON value as a JSON-RPC packet to stdout, and flush it: buffered stdout would
-- strand the answer.  `Content-Length` counts the bytes of the body, not its characters.
export
writeMessage : Json -> <IO> Unit
writeMessage j =
  let body = render j
  let n = utf8Len body
  let header = stringConcat ["Content-Length: ", intToString n, "\r\n\r\n"]
  putStr header
  putStr body
  flushStdout ()

-- A JSON-RPC response envelope: { jsonrpc, id, result }.
export
responseMsg : Json -> Json -> Json
responseMsg idJson result =
  jObject [("jsonrpc", JString "2.0"), ("id", idJson), ("result", result)]

-- A JSON-RPC error response: { jsonrpc, id, error: { code, message } }.
export
errorMsg : Json -> Int -> String -> Json
errorMsg idJson code message = jObject [
  ("jsonrpc", JString "2.0"),
  ("id", idJson),
  ("error", jObject [("code", JInt code), ("message", JString message)]),
]

-- A JSON-RPC notification envelope: { jsonrpc, method, params }.
export
notificationMsg : String -> Json -> Json
notificationMsg meth params = jObject [
  ("jsonrpc", JString "2.0"),
  ("method", JString meth),
  ("params", params),
]

-- The byte length of the next message, from its header lines up to the blank line that
-- ends them; None at the end of the input.
readHeaders : Int -> <IO> Option Int
readHeaders lenAcc = match readLineOpt ()
  None => None
  Some raw =>
    let line = stripCR raw
    if line == "" then
      Some lenAcc
    else
      let lenAcc2 = optionOr lenAcc (parseContentLength line)
      readHeaders lenAcc2

-- The header that gives the length.  Not anchored at its end: text after the digits is
-- passed over.
contentLengthRe : Regex
contentLengthRe = compileOrPanic "^Content-Length: *([0-9]+)"

parseContentLength : String -> Option Int
parseContentLength line = do
  m <- find contentLengthRe line
  match m.groups
    [Some g] => Int.parse g.text
    _ => None

-- The `.text` of the LAST element of a contentChanges JArray (Full sync).
export
lastChangeText : Json -> Option String
lastChangeText (JArray arr)
  | arrayLength arr == 0 = None
  | otherwise = fieldStr "text" (arrayGetUnsafe (arrayLength arr - 1) arr)
lastChangeText _ = None

-- json field accessors specialized to the shapes we read.
export
fieldOr : String -> Json -> Json
fieldOr key j = optionOr JNull (get key j)

export
fieldStr : String -> Json -> Option String
fieldStr key j = do
  v <- get key j
  asString v

export
methodOf : Json -> Option String
methodOf msg = fieldStr "method" msg

-- The body of the next message with what it parses to, or None at the end of the input
-- and at a message it cuts short.
readMessage : Unit -> <IO> Option (String, Result String Json)
readMessage _ = do
  length <- readHeaders 0
  body <- readExactly length
  let _ = logLine (stringConcat ["recv ", body])
  Some (body, parse body)

-- Whether more input has come: what a buffer of the C library holds is not seen.
inputWaiting : Unit -> <IO> Bool
inputWaiting _ = match ioPoll [|0|] [|1|] 0
  Ok ready => arrayAt 0 ready /= Some 0
  Err _ => False

-- The document a message gives a whole new text.
export
changedDocument : Result String Json -> Option String
changedDocument (Err _) = None
changedDocument (Ok msg) =
  if methodOf msg /= Some "textDocument/didChange" then
    None
  else do
    params <- get "params" msg
    _ <- lastChangeText (fieldOr "contentChanges" params)
    requestUri params

-- The messages that have come, or the next one when [wait] and none has.  None is the
-- end of the input.
export
waitingMessages : Bool -> <IO> List (String, Result String Json)
waitingMessages wait =
  if wait || inputWaiting () then match readMessage ()
    None => []
    Some message => message :: waitingMessages False
  else
    []

-- Whether a message is a request that one of [later] takes back, or takes one back.
export
takenBack : List (String, Result String Json) -> Result String Json -> Bool
takenBack later =
  let ids = filterMap (cancelledId << snd) later
  message => match requestIdOf message
    Some id => elem id ids
    None => isSome (cancelledId message)

export
requestIdOf : Result String Json -> Option Json
requestIdOf message = do
  request <- toOption message
  _ <- methodOf request
  get "id" request

cancelledId : Result String Json -> Option Json
cancelledId message = do
  notice <- toOption message
  if methodOf notice == Some "$/cancelRequest" then
    get "id" (fieldOr "params" notice)
  else
    None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "get" false "arrayAt"))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "render" false) (mem "parse" false) (mem "get" false) (mem "asString" false))))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "compileOrPanic" false) (mem "find" false))))
(DUse false (UseGroup ("string") ((mem "stripCR" false))))
(DUse false (UseGroup ("support" "util") ((mem "utf8Len" false))))
(DTypeSig true "requestUri" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "requestUri" ((PVar "params")) (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))))
(DTypeSig false "logFilePath" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "logFilePath" (PWild) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_LSP_LOG"))) (arm (PCon "Some" (PVar "v")) () (EIf (EBinOp "==" (EVar "v") (ELit (LString ""))) (ELit (LString "/tmp/medaka-lsp.log")) (EVar "v"))) (arm (PCon "None") () (ELit (LString "/tmp/medaka-lsp.log")))))
(DTypeSig true "logLine" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "logLine" ((PVar "s")) (EBlock (DoLet false false (PVar "ts") (EApp (EVar "wallTimeSec") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the log is diagnostic only; a failed append must not take the language server down"))) (EApp (EApp (EVar "appendFile") (EApp (EVar "logFilePath") (ELit LUnit))) (EApp (EVar "stringConcat") (EListLit (EApp (EVar "floatToString") (EVar "ts")) (ELit (LString " ")) (EVar "s") (ELit (LString "\n")))))))))
(DTypeSig true "writeMessage" (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "writeMessage" ((PVar "j")) (EBlock (DoLet false false (PVar "body") (EApp (EVar "render") (EVar "j"))) (DoLet false false (PVar "n") (EApp (EVar "utf8Len") (EVar "body"))) (DoLet false false (PVar "header") (EApp (EVar "stringConcat") (EListLit (ELit (LString "Content-Length: ")) (EApp (EVar "intToString") (EVar "n")) (ELit (LString "\r\n\r\n"))))) (DoExpr (EApp (EVar "putStr") (EVar "header"))) (DoExpr (EApp (EVar "putStr") (EVar "body"))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit)))))
(DTypeSig true "responseMsg" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Json"))))
(DFunDef false "responseMsg" ((PVar "idJson") (PVar "result")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jsonrpc")) (EApp (EVar "JString") (ELit (LString "2.0")))) (ETuple (ELit (LString "id")) (EVar "idJson")) (ETuple (ELit (LString "result")) (EVar "result")))))
(DTypeSig true "errorMsg" (TyFun (TyCon "Json") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Json")))))
(DFunDef false "errorMsg" ((PVar "idJson") (PVar "code") (PVar "message")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jsonrpc")) (EApp (EVar "JString") (ELit (LString "2.0")))) (ETuple (ELit (LString "id")) (EVar "idJson")) (ETuple (ELit (LString "error")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "code")) (EApp (EVar "JInt") (EVar "code"))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EVar "message")))))))))
(DTypeSig true "notificationMsg" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Json"))))
(DFunDef false "notificationMsg" ((PVar "meth") (PVar "params")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jsonrpc")) (EApp (EVar "JString") (ELit (LString "2.0")))) (ETuple (ELit (LString "method")) (EApp (EVar "JString") (EVar "meth"))) (ETuple (ELit (LString "params")) (EVar "params")))))
(DTypeSig false "readHeaders" (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "readHeaders" ((PVar "lenAcc")) (EMatch (EApp (EVar "readLineOpt") (ELit LUnit)) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "raw")) () (EBlock (DoLet false false (PVar "line") (EApp (EVar "stripCR") (EVar "raw"))) (DoExpr (EIf (EBinOp "==" (EVar "line") (ELit (LString ""))) (EApp (EVar "Some") (EVar "lenAcc")) (EBlock (DoLet false false (PVar "lenAcc2") (EApp (EApp (EVar "optionOr") (EVar "lenAcc")) (EApp (EVar "parseContentLength") (EVar "line")))) (DoExpr (EApp (EVar "readHeaders") (EVar "lenAcc2"))))))))))
(DTypeSig false "contentLengthRe" (TyCon "Regex"))
(DFunDef false "contentLengthRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^Content-Length: *([0-9]+)"))))
(DTypeSig false "parseContentLength" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "parseContentLength" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "find") (EVar "contentLengthRe")) (EVar "line"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PList (PCon "Some" (PVar "g"))) () (EApp (EVar "Int.parse") (EFieldAccess (EVar "g") "text"))) (arm PWild () (EVar "None"))))))
(DTypeSig true "lastChangeText" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lastChangeText" ((PCon "JArray" (PVar "arr"))) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 0))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EVar "fieldStr") (ELit (LString "text"))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "lastChangeText" (PWild) (EVar "None"))
(DTypeSig true "fieldOr" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Json"))))
(DFunDef false "fieldOr" ((PVar "key") (PVar "j")) (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))))
(DTypeSig true "fieldStr" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "fieldStr" ((PVar "key") (PVar "j")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (ELam ((PVar "v")) (EApp (EVar "asString") (EVar "v")))))
(DTypeSig true "methodOf" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "methodOf" ((PVar "msg")) (EApp (EApp (EVar "fieldStr") (ELit (LString "method"))) (EVar "msg")))
(DTypeSig false "readMessage" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))
(DFunDef false "readMessage" (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readHeaders") (ELit (LInt 0)))) (ELam ((PVar "length")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readExactly") (EVar "length"))) (ELam ((PVar "body")) (ELet false PWild (EApp (EVar "logLine") (EApp (EVar "stringConcat") (EListLit (ELit (LString "recv ")) (EVar "body")))) (EApp (EVar "Some") (ETuple (EVar "body") (EApp (EVar "parse") (EVar "body"))))))))))
(DTypeSig false "inputWaiting" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "inputWaiting" (PWild) (EMatch (EApp (EApp (EApp (EVar "ioPoll") (EArrayLit (ELit (LInt 0)))) (EArrayLit (ELit (LInt 1)))) (ELit (LInt 0))) (arm (PCon "Ok" (PVar "ready")) () (EBinOp "/=" (EApp (EApp (EVar "arrayAt") (ELit (LInt 0))) (EVar "ready")) (EApp (EVar "Some") (ELit (LInt 0))))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig true "changedDocument" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "changedDocument" ((PCon "Err" PWild)) (EVar "None"))
(DFunDef false "changedDocument" ((PCon "Ok" (PVar "msg"))) (EIf (EBinOp "/=" (EApp (EVar "methodOf") (EVar "msg")) (EApp (EVar "Some") (ELit (LString "textDocument/didChange")))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "params"))) (EVar "msg"))) (ELam ((PVar "params")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "lastChangeText") (EApp (EApp (EVar "fieldOr") (ELit (LString "contentChanges"))) (EVar "params")))) (ELam (PWild) (EApp (EVar "requestUri") (EVar "params"))))))))
(DTypeSig true "waitingMessages" (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))
(DFunDef false "waitingMessages" ((PVar "wait")) (EIf (EBinOp "||" (EVar "wait") (EApp (EVar "inputWaiting") (ELit LUnit))) (EMatch (EApp (EVar "readMessage") (ELit LUnit)) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "message")) () (EBinOp "::" (EVar "message") (EApp (EVar "waitingMessages") (EVar "False"))))) (EListLit)))
(DTypeSig true "takenBack" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyCon "Bool"))))
(DFunDef false "takenBack" ((PVar "later")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EVar "filterMap") (EBinOp "<<" (EVar "cancelledId") (EVar "snd"))) (EVar "later"))) (DoExpr (ELam ((PVar "message")) (EMatch (EApp (EVar "requestIdOf") (EVar "message")) (arm (PCon "Some" (PVar "id")) () (EApp (EApp (EVar "elem") (EVar "id")) (EVar "ids"))) (arm (PCon "None") () (EApp (EVar "isSome") (EApp (EVar "cancelledId") (EVar "message")))))))))
(DTypeSig true "requestIdOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyApp (TyCon "Option") (TyCon "Json"))))
(DFunDef false "requestIdOf" ((PVar "message")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EVar "message"))) (ELam ((PVar "request")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "methodOf") (EVar "request"))) (ELam (PWild) (EApp (EApp (EVar "get") (ELit (LString "id"))) (EVar "request")))))))
(DTypeSig false "cancelledId" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyApp (TyCon "Option") (TyCon "Json"))))
(DFunDef false "cancelledId" ((PVar "message")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EVar "message"))) (ELam ((PVar "notice")) (EIf (EBinOp "==" (EApp (EVar "methodOf") (EVar "notice")) (EApp (EVar "Some") (ELit (LString "$/cancelRequest")))) (EApp (EApp (EVar "get") (ELit (LString "id"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "notice"))) (EVar "None")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "get" false "arrayAt"))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "render" false) (mem "parse" false) (mem "get" false) (mem "asString" false))))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "compileOrPanic" false) (mem "find" false))))
(DUse false (UseGroup ("string") ((mem "stripCR" false))))
(DUse false (UseGroup ("support" "util") ((mem "utf8Len" false))))
(DTypeSig true "requestUri" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "requestUri" ((PVar "params")) (EApp (EApp (EVar "fieldStr") (ELit (LString "uri"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "textDocument"))) (EVar "params"))))
(DTypeSig false "logFilePath" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "logFilePath" (PWild) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_LSP_LOG"))) (arm (PCon "Some" (PVar "v")) () (EIf (EBinOp "==" (EVar "v") (ELit (LString ""))) (ELit (LString "/tmp/medaka-lsp.log")) (EVar "v"))) (arm (PCon "None") () (ELit (LString "/tmp/medaka-lsp.log")))))
(DTypeSig true "logLine" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "logLine" ((PVar "s")) (EBlock (DoLet false false (PVar "ts") (EApp (EVar "wallTimeSec") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the log is diagnostic only; a failed append must not take the language server down"))) (EApp (EApp (EVar "appendFile") (EApp (EVar "logFilePath") (ELit LUnit))) (EApp (EVar "stringConcat") (EListLit (EApp (EVar "floatToString") (EVar "ts")) (ELit (LString " ")) (EVar "s") (ELit (LString "\n")))))))))
(DTypeSig true "writeMessage" (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "writeMessage" ((PVar "j")) (EBlock (DoLet false false (PVar "body") (EApp (EVar "render") (EVar "j"))) (DoLet false false (PVar "n") (EApp (EVar "utf8Len") (EVar "body"))) (DoLet false false (PVar "header") (EApp (EVar "stringConcat") (EListLit (ELit (LString "Content-Length: ")) (EApp (EVar "intToString") (EVar "n")) (ELit (LString "\r\n\r\n"))))) (DoExpr (EApp (EVar "putStr") (EVar "header"))) (DoExpr (EApp (EVar "putStr") (EVar "body"))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit)))))
(DTypeSig true "responseMsg" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Json"))))
(DFunDef false "responseMsg" ((PVar "idJson") (PVar "result")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jsonrpc")) (EApp (EVar "JString") (ELit (LString "2.0")))) (ETuple (ELit (LString "id")) (EVar "idJson")) (ETuple (ELit (LString "result")) (EVar "result")))))
(DTypeSig true "errorMsg" (TyFun (TyCon "Json") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Json")))))
(DFunDef false "errorMsg" ((PVar "idJson") (PVar "code") (PVar "message")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jsonrpc")) (EApp (EVar "JString") (ELit (LString "2.0")))) (ETuple (ELit (LString "id")) (EVar "idJson")) (ETuple (ELit (LString "error")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "code")) (EApp (EVar "JInt") (EVar "code"))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EVar "message")))))))))
(DTypeSig true "notificationMsg" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Json"))))
(DFunDef false "notificationMsg" ((PVar "meth") (PVar "params")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "jsonrpc")) (EApp (EVar "JString") (ELit (LString "2.0")))) (ETuple (ELit (LString "method")) (EApp (EVar "JString") (EVar "meth"))) (ETuple (ELit (LString "params")) (EVar "params")))))
(DTypeSig false "readHeaders" (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "readHeaders" ((PVar "lenAcc")) (EMatch (EApp (EVar "readLineOpt") (ELit LUnit)) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "raw")) () (EBlock (DoLet false false (PVar "line") (EApp (EVar "stripCR") (EVar "raw"))) (DoExpr (EIf (EBinOp "==" (EVar "line") (ELit (LString ""))) (EApp (EVar "Some") (EVar "lenAcc")) (EBlock (DoLet false false (PVar "lenAcc2") (EApp (EApp (EVar "optionOr") (EVar "lenAcc")) (EApp (EVar "parseContentLength") (EVar "line")))) (DoExpr (EApp (EVar "readHeaders") (EVar "lenAcc2"))))))))))
(DTypeSig false "contentLengthRe" (TyCon "Regex"))
(DFunDef false "contentLengthRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^Content-Length: *([0-9]+)"))))
(DTypeSig false "parseContentLength" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "parseContentLength" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EDictApp "find") (EVar "contentLengthRe")) (EVar "line"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PList (PCon "Some" (PVar "g"))) () (EApp (EVar "Int.parse") (EFieldAccess (EVar "g") "text"))) (arm PWild () (EVar "None"))))))
(DTypeSig true "lastChangeText" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lastChangeText" ((PCon "JArray" (PVar "arr"))) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 0))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EVar "fieldStr") (ELit (LString "text"))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "lastChangeText" (PWild) (EVar "None"))
(DTypeSig true "fieldOr" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Json"))))
(DFunDef false "fieldOr" ((PVar "key") (PVar "j")) (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))))
(DTypeSig true "fieldStr" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "fieldStr" ((PVar "key") (PVar "j")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (ELam ((PVar "v")) (EApp (EVar "asString") (EVar "v")))))
(DTypeSig true "methodOf" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "methodOf" ((PVar "msg")) (EApp (EApp (EVar "fieldStr") (ELit (LString "method"))) (EVar "msg")))
(DTypeSig false "readMessage" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))
(DFunDef false "readMessage" (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readHeaders") (ELit (LInt 0)))) (ELam ((PVar "length")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readExactly") (EMethodRef "length"))) (ELam ((PVar "body")) (ELet false PWild (EApp (EVar "logLine") (EApp (EVar "stringConcat") (EListLit (ELit (LString "recv ")) (EVar "body")))) (EApp (EVar "Some") (ETuple (EVar "body") (EApp (EVar "parse") (EVar "body"))))))))))
(DTypeSig false "inputWaiting" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "inputWaiting" (PWild) (EMatch (EApp (EApp (EApp (EVar "ioPoll") (EArrayLit (ELit (LInt 0)))) (EArrayLit (ELit (LInt 1)))) (ELit (LInt 0))) (arm (PCon "Ok" (PVar "ready")) () (EBinOp "/=" (EApp (EApp (EVar "arrayAt") (ELit (LInt 0))) (EVar "ready")) (EApp (EVar "Some") (ELit (LInt 0))))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig true "changedDocument" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "changedDocument" ((PCon "Err" PWild)) (EVar "None"))
(DFunDef false "changedDocument" ((PCon "Ok" (PVar "msg"))) (EIf (EBinOp "/=" (EApp (EVar "methodOf") (EVar "msg")) (EApp (EVar "Some") (ELit (LString "textDocument/didChange")))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "params"))) (EVar "msg"))) (ELam ((PVar "params")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "lastChangeText") (EApp (EApp (EVar "fieldOr") (ELit (LString "contentChanges"))) (EVar "params")))) (ELam (PWild) (EApp (EVar "requestUri") (EVar "params"))))))))
(DTypeSig true "waitingMessages" (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))
(DFunDef false "waitingMessages" ((PVar "wait")) (EIf (EBinOp "||" (EVar "wait") (EApp (EVar "inputWaiting") (ELit LUnit))) (EMatch (EApp (EVar "readMessage") (ELit LUnit)) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "message")) () (EBinOp "::" (EVar "message") (EApp (EVar "waitingMessages") (EVar "False"))))) (EListLit)))
(DTypeSig true "takenBack" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyCon "Bool"))))
(DFunDef false "takenBack" ((PVar "later")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EMethodRef "filterMap") (EBinOp "<<" (EVar "cancelledId") (EVar "snd"))) (EVar "later"))) (DoExpr (ELam ((PVar "message")) (EMatch (EApp (EVar "requestIdOf") (EVar "message")) (arm (PCon "Some" (PVar "id")) () (EApp (EApp (EDictApp "elem") (EVar "id")) (EVar "ids"))) (arm (PCon "None") () (EApp (EVar "isSome") (EApp (EVar "cancelledId") (EVar "message")))))))))
(DTypeSig true "requestIdOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyApp (TyCon "Option") (TyCon "Json"))))
(DFunDef false "requestIdOf" ((PVar "message")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EVar "message"))) (ELam ((PVar "request")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "methodOf") (EVar "request"))) (ELam (PWild) (EApp (EApp (EVar "get") (ELit (LString "id"))) (EVar "request")))))))
(DTypeSig false "cancelledId" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyApp (TyCon "Option") (TyCon "Json"))))
(DFunDef false "cancelledId" ((PVar "message")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EVar "message"))) (ELam ((PVar "notice")) (EIf (EBinOp "==" (EApp (EVar "methodOf") (EVar "notice")) (EApp (EVar "Some") (ELit (LString "$/cancelRequest")))) (EApp (EApp (EVar "get") (ELit (LString "id"))) (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "notice"))) (EVar "None")))))
