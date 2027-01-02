# META
source_lines=79
stages=DESUGAR,MARK
# SOURCE
-- The installed `runtime.mdk` and `core.mdk`, read and checked for a verb that needs them.

import support.path.{hostTextAt, joinPath}
import driver.interface_files.{
  PreludeInputs(..), shippedInputs, takePreludeDecls
}
import frontend.parser.{parseResult}
import frontend.parse_cache.{notePreludeParse}
import driver.diagnostics.{parseErrDiag}
import driver.diag_text.{ppDiagCliSrc}

-- The text of the prelude file [path], or an error that names the file and says how to point
-- medaka at its stdlib.
--
-- The text is parsed here, so that a mistake in the prelude is a located diagnostic: its
-- readers parse it with a parser that panics.  The declarations go to the prelude parse memo
-- (frontend/parse_cache.mdk), which serves every later parse of the text.
export
readPreludeFile : String -> <IO> Result String String
readPreludeFile path = do
  src <- readPreludeText path
  validatedPrelude path src

readPreludeText : String -> <IO> Result String String
readPreludeText path = match readFile path
  Err e =>
    let remedy = match getEnv "MEDAKA_ROOT"
      None | Some "" => "set MEDAKA_ROOT to your medaka checkout"
      Some root =>
        "MEDAKA_ROOT=\{root} names a directory that has to hold `stdlib/`"
    Err
      "error: cannot read the stdlib prelude at `\{path}`: \{hostTextAt path e}; \{remedy}"
  Ok src => Ok src

validatedPrelude : String -> String -> Result String String
validatedPrelude path src = match parseResult src
  Err pe =>
    Err
      "\{ppDiagCliSrc src path (parseErrDiag path pe)}\n  (while loading the implicit prelude)"
  Ok decls =>
    notePreludeParse src decls
    Ok src

-- The two prelude texts in [stdlibDir], `runtime.mdk` then `core.mdk`, as the
-- inputs the running binary reads the prelude's files for, for a verb that
-- drives them.  When `core.mdkd` is fresh for them the desugar memo takes
-- its trees and neither text is parsed: the file's key holds both texts' hashes,
-- and `medaka interface write` writes no file for a text that does not parse.
-- Otherwise each is parsed as `readPreludeFile` parses it, and a failure is
-- reported in the same order: the runtime text's parse error before an
-- unreadable core.
export
readPreludeSources : String -> <IO> Result String PreludeInputs
readPreludeSources stdlibDir =
  readPreludeSourcesAs (buildFingerprint ()) stdlibDir

-- `readPreludeSources` for the files [compiler] wrote: a binary built without
-- an identity of its own (a test) names the writer it trusts.
export
readPreludeSourcesAs : String -> String -> <IO> Result String PreludeInputs
readPreludeSourcesAs compiler stdlibDir =
  let rtPath = joinPath stdlibDir "runtime.mdk"
  let corePath = joinPath stdlibDir "core.mdk"
  do
    rsrc <- readPreludeText rtPath
    match readPreludeText corePath
      Err e => do
        _ <- validatedPrelude rtPath rsrc
        Err e
      Ok csrc =>
        let inputs = { shippedInputs stdlibDir rsrc csrc |
          pnCompiler = compiler,
        }
        if takePreludeDecls inputs then
          Ok inputs
        else do
          _ <- validatedPrelude rtPath rsrc
          _ <- validatedPrelude corePath csrc
          Ok inputs
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "joinPath" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "shippedInputs" false) (mem "takePreludeDecls" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("frontend" "parse_cache") ((mem "notePreludeParse" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "parseErrDiag" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliSrc" false))))
(DTypeSig true "readPreludeFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readPreludeFile" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeText") (EVar "path"))) (ELam ((PVar "src")) (EApp (EApp (EVar "validatedPrelude") (EVar "path")) (EVar "src")))))
(DTypeSig false "readPreludeText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readPreludeText" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "remedy") (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_ROOT"))) (arm (POr (PCon "None") (PCon "Some" (PLit (LString "")))) () (ELit (LString "set MEDAKA_ROOT to your medaka checkout"))) (arm (PCon "Some" (PVar "root")) () (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_ROOT=")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString " names a directory that has to hold `stdlib/`")))))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot read the stdlib prelude at `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ""))))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src")))))
(DTypeSig false "validatedPrelude" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "validatedPrelude" ((PVar "path") (PVar "src")) (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Err" (PVar "pe")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ppDiagCliSrc") (EVar "src")) (EVar "path")) (EApp (EApp (EVar "parseErrDiag") (EVar "path")) (EVar "pe"))))) (ELit (LString "\n  (while loading the implicit prelude)"))))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoExpr (EApp (EApp (EVar "notePreludeParse") (EVar "src")) (EVar "decls"))) (DoExpr (EApp (EVar "Ok") (EVar "src")))))))
(DTypeSig true "readPreludeSources" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeInputs")))))
(DFunDef false "readPreludeSources" ((PVar "stdlibDir")) (EApp (EApp (EVar "readPreludeSourcesAs") (EApp (EVar "buildFingerprint") (ELit LUnit))) (EVar "stdlibDir")))
(DTypeSig true "readPreludeSourcesAs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeInputs"))))))
(DFunDef false "readPreludeSourcesAs" ((PVar "compiler") (PVar "stdlibDir")) (EBlock (DoLet false false (PVar "rtPath") (EApp (EApp (EVar "joinPath") (EVar "stdlibDir")) (ELit (LString "runtime.mdk")))) (DoLet false false (PVar "corePath") (EApp (EApp (EVar "joinPath") (EVar "stdlibDir")) (ELit (LString "core.mdk")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeText") (EVar "rtPath"))) (ELam ((PVar "rsrc")) (EMatch (EApp (EVar "readPreludeText") (EVar "corePath")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validatedPrelude") (EVar "rtPath")) (EVar "rsrc"))) (ELam (PWild) (EApp (EVar "Err") (EVar "e"))))) (arm (PCon "Ok" (PVar "csrc")) () (EBlock (DoLet false false (PVar "inputs") (ERecordUpdate (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")) ((fa "pnCompiler" (EVar "compiler"))))) (DoExpr (EIf (EApp (EVar "takePreludeDecls") (EVar "inputs")) (EApp (EVar "Ok") (EVar "inputs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validatedPrelude") (EVar "rtPath")) (EVar "rsrc"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validatedPrelude") (EVar "corePath")) (EVar "csrc"))) (ELam (PWild) (EApp (EVar "Ok") (EVar "inputs"))))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "joinPath" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "shippedInputs" false) (mem "takePreludeDecls" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("frontend" "parse_cache") ((mem "notePreludeParse" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "parseErrDiag" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliSrc" false))))
(DTypeSig true "readPreludeFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readPreludeFile" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeText") (EVar "path"))) (ELam ((PVar "src")) (EApp (EApp (EVar "validatedPrelude") (EVar "path")) (EVar "src")))))
(DTypeSig false "readPreludeText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readPreludeText" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "remedy") (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_ROOT"))) (arm (POr (PCon "None") (PCon "Some" (PLit (LString "")))) () (ELit (LString "set MEDAKA_ROOT to your medaka checkout"))) (arm (PCon "Some" (PVar "root")) () (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_ROOT=")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString " names a directory that has to hold `stdlib/`")))))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot read the stdlib prelude at `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ""))))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src")))))
(DTypeSig false "validatedPrelude" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "validatedPrelude" ((PVar "path") (PVar "src")) (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Err" (PVar "pe")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ppDiagCliSrc") (EVar "src")) (EVar "path")) (EApp (EApp (EVar "parseErrDiag") (EVar "path")) (EVar "pe"))))) (ELit (LString "\n  (while loading the implicit prelude)"))))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoExpr (EApp (EApp (EVar "notePreludeParse") (EVar "src")) (EVar "decls"))) (DoExpr (EApp (EVar "Ok") (EVar "src")))))))
(DTypeSig true "readPreludeSources" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeInputs")))))
(DFunDef false "readPreludeSources" ((PVar "stdlibDir")) (EApp (EApp (EVar "readPreludeSourcesAs") (EApp (EVar "buildFingerprint") (ELit LUnit))) (EVar "stdlibDir")))
(DTypeSig true "readPreludeSourcesAs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeInputs"))))))
(DFunDef false "readPreludeSourcesAs" ((PVar "compiler") (PVar "stdlibDir")) (EBlock (DoLet false false (PVar "rtPath") (EApp (EApp (EVar "joinPath") (EVar "stdlibDir")) (ELit (LString "runtime.mdk")))) (DoLet false false (PVar "corePath") (EApp (EApp (EVar "joinPath") (EVar "stdlibDir")) (ELit (LString "core.mdk")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeText") (EVar "rtPath"))) (ELam ((PVar "rsrc")) (EMatch (EApp (EVar "readPreludeText") (EVar "corePath")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validatedPrelude") (EVar "rtPath")) (EVar "rsrc"))) (ELam (PWild) (EApp (EVar "Err") (EVar "e"))))) (arm (PCon "Ok" (PVar "csrc")) () (EBlock (DoLet false false (PVar "inputs") (ERecordUpdate (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")) ((fa "pnCompiler" (EVar "compiler"))))) (DoExpr (EIf (EApp (EVar "takePreludeDecls") (EVar "inputs")) (EApp (EVar "Ok") (EVar "inputs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validatedPrelude") (EVar "rtPath")) (EVar "rsrc"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validatedPrelude") (EVar "corePath")) (EVar "csrc"))) (ELam (PWild) (EApp (EVar "Ok") (EVar "inputs"))))))))))))))))
