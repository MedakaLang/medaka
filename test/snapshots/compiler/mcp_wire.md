# META
source_lines=53
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_wire.mdk — how `medaka mcp` writes: one JSON-RPC message to a line of
-- stdout, which holds nothing else, and what the server says of itself to stderr and to
-- the log of its calls.

import json.{Json(..), render}
import string.{byteLength}
import support.path.{hostText}

-- Write one JSON-RPC message as a single newline-terminated line to stdout, then
-- flush (buffered stdout would otherwise strand the response).  `render` is
-- single-line, so this is exactly one MCP frame.
export
writeMessage : Json -> <IO> Unit
writeMessage j =
  putStr (render j)
  putStr "\n"
  flushStdout ()

-- All diagnostics go to stderr — stdout is protocol-only.
export
logMcp : String -> <IO> Unit
logMcp s = ePutStrLn (stringConcat ["[mcp] ", s])

-- One line of the log a caller asks for with `MEDAKA_MCP_LOG`, appended to that file:
-- the epoch seconds, [method], [name] and [args], with a tab between them.  Unset or
-- empty, no file is touched.  [method] and [name] are written as JSON strings, since the
-- client chooses the name of a tool and a raw line break or tab in it would split the
-- line; [args] is a rendered JSON value already, or empty.  A failed write is told on
-- stderr and the call goes on.
export
logMcpCall : String -> String -> String -> <IO> Unit
logMcpCall method name args = match getEnv "MEDAKA_MCP_LOG"
  None => ()
  Some "" => ()
  Some path =>
    let ts = floatToString (wallTimeSec ())
    let line = stringConcat [
      ts,
      "\t",
      render (JString method),
      "\t",
      render (JString name),
      "\t",
      args,
      "\n",
    ]
    match appendFile path line
      Ok _ => ()
      Err e => logMcp (stringConcat ["log write failed: ", hostText e])

export
responseWireSize : Json -> Int
responseWireSize response = byteLength (render response) + 1
# DESUGAR
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "render" false))))
(DUse false (UseGroup ("string") ((mem "byteLength" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false))))
(DTypeSig true "writeMessage" (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "writeMessage" ((PVar "j")) (EBlock (DoExpr (EApp (EVar "putStr") (EApp (EVar "render") (EVar "j")))) (DoExpr (EApp (EVar "putStr") (ELit (LString "\n")))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit)))))
(DTypeSig true "logMcp" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "logMcp" ((PVar "s")) (EApp (EVar "ePutStrLn") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[mcp] ")) (EVar "s")))))
(DTypeSig true "logMcpCall" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "logMcpCall" ((PVar "method") (PVar "name") (PVar "args")) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_LOG"))) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PLit (LString ""))) () (ELit LUnit)) (arm (PCon "Some" (PVar "path")) () (EBlock (DoLet false false (PVar "ts") (EApp (EVar "floatToString") (EApp (EVar "wallTimeSec") (ELit LUnit)))) (DoLet false false (PVar "line") (EApp (EVar "stringConcat") (EListLit (EVar "ts") (ELit (LString "\t")) (EApp (EVar "render") (EApp (EVar "JString") (EVar "method"))) (ELit (LString "\t")) (EApp (EVar "render") (EApp (EVar "JString") (EVar "name"))) (ELit (LString "\t")) (EVar "args") (ELit (LString "\n"))))) (DoExpr (EMatch (EApp (EApp (EVar "appendFile") (EVar "path")) (EVar "line")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "logMcp") (EApp (EVar "stringConcat") (EListLit (ELit (LString "log write failed: ")) (EApp (EVar "hostText") (EVar "e"))))))))))))
(DTypeSig true "responseWireSize" (TyFun (TyCon "Json") (TyCon "Int")))
(DFunDef false "responseWireSize" ((PVar "response")) (EBinOp "+" (EApp (EVar "byteLength") (EApp (EVar "render") (EVar "response"))) (ELit (LInt 1))))
# MARK
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "render" false))))
(DUse false (UseGroup ("string") ((mem "byteLength" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false))))
(DTypeSig true "writeMessage" (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "writeMessage" ((PVar "j")) (EBlock (DoExpr (EApp (EVar "putStr") (EApp (EVar "render") (EVar "j")))) (DoExpr (EApp (EVar "putStr") (ELit (LString "\n")))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit)))))
(DTypeSig true "logMcp" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "logMcp" ((PVar "s")) (EApp (EVar "ePutStrLn") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[mcp] ")) (EVar "s")))))
(DTypeSig true "logMcpCall" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "logMcpCall" ((PVar "method") (PVar "name") (PVar "args")) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_LOG"))) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PLit (LString ""))) () (ELit LUnit)) (arm (PCon "Some" (PVar "path")) () (EBlock (DoLet false false (PVar "ts") (EApp (EVar "floatToString") (EApp (EVar "wallTimeSec") (ELit LUnit)))) (DoLet false false (PVar "line") (EApp (EVar "stringConcat") (EListLit (EVar "ts") (ELit (LString "\t")) (EApp (EVar "render") (EApp (EVar "JString") (EVar "method"))) (ELit (LString "\t")) (EApp (EVar "render") (EApp (EVar "JString") (EVar "name"))) (ELit (LString "\t")) (EVar "args") (ELit (LString "\n"))))) (DoExpr (EMatch (EApp (EApp (EVar "appendFile") (EVar "path")) (EVar "line")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "logMcp") (EApp (EVar "stringConcat") (EListLit (ELit (LString "log write failed: ")) (EApp (EVar "hostText") (EVar "e"))))))))))))
(DTypeSig true "responseWireSize" (TyFun (TyCon "Json") (TyCon "Int")))
(DFunDef false "responseWireSize" ((PVar "response")) (EBinOp "+" (EApp (EVar "byteLength") (EApp (EVar "render") (EVar "response"))) (ELit (LInt 1))))
