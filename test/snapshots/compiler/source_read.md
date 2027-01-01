# META
source_lines=105
stages=DESUGAR,MARK
# SOURCE
-- Reads the text of a source file: from disk for a load, for a verb's target, and
-- for a file a verb reads again or writes back.

import support.stage_count.{stageBump}
import support.path.{hostTextAt}
import support.diag_codes.{DiagCode(..)}
import driver.diagnostic_value.{DiagId(..), withCode}
import fs.{errCode}
import support.util.{
  startsWith,
}

-- The text of a Medaka source file, or why it could not be read: `Err None`
-- for a file that is not valid UTF-8, `Err (Some msg)` with the host's text of
-- `readFile`'s message (`hostTextAt`: no error token, no path) for any other failure.
-- `readFile` words the encoding refusal for a library caller (use
-- `readFileBytes`); a source file wants the compiler's own wording, and `--json`
-- its own code.
export
readSourceE : String -> <FileRead> Result (Option String) String
readSourceE path =
  stageBump "read.source"
  match readFile path
    Ok src => Ok src
    Err e =>
      if errCode e == "EILSEQ" then Err None else Err (Some (hostTextAt path e))

-- Why [path] cannot be the file of a load, or of a verb that reads its target
-- again or writes it back, or `None`.  A pipe or another special file gives its text
-- once and is empty after that, and where opening a descriptor's name shares its
-- offset (macOS) so does a regular file under `/dev/stdin` or `/dev/fd/`: the second
-- reader would judge an empty program.
export
readOnceFault : String -> <FileRead> Option String
readOnceFault path =
  let special = match statFile path
    Ok (_, isDirectory, isRegular, _) => not isDirectory && not isRegular
    Err _ => False
  if special || path == stdinPath || startsWith "/dev/fd/" path then
    Some
      "a pipe or another special file gives its text only once; save the program to a file"
  else
    None

-- The file name of standard input.
export
stdinPath : String
stdinPath = "/dev/stdin"

-- `readSourceE` for a file that is read again or written back
-- (`readOnceFault`).
export
readTargetE : String -> <FileRead> Result (Option String) String
readTargetE path = match readOnceFault path
  Some why => Err (Some why)
  None => readSourceE path

-- The message for a source file that is not valid UTF-8.
export
sourceNotUtf8Message : String -> String
sourceNotUtf8Message path =
  "\{path}: not valid UTF-8; re-save the file as UTF-8"

-- `sourceNotUtf8Message` with its code, for text output.
export
sourceNotUtf8Line : String -> String
sourceNotUtf8Line path =
  withCode (Coded RFileNotUtf8) (sourceNotUtf8Message path)

-- A failed read of a source file, as text output prints it.
export
unreadableLine : String -> String
unreadableLine text = withCode (Coded RFileNotFound) text

-- `readSourceE` with the failure as the line a verb prints: the encoding
-- refusal as an `Error:` naming the path, any other failure as `<path>: <reason>`.
export
readSource : String -> <FileRead> Result String String
readSource path = match readSourceE path
  Ok src => Ok src
  Err None => Err "Error: \{sourceNotUtf8Line path}"
  Err (Some e) => Err (unreadableLine "\{path}: \{e}")

-- The text of a verb's target file. A file that cannot be read fails with
-- `medaka <verb>: <path>: <reason>`: `readFile`'s reason carries no path of
-- its own. A file that is not valid UTF-8 keeps `readSource`'s line, which
-- already names the path.
export
readVerbTarget : String -> String -> <FileRead> Result String String
readVerbTarget verb path = verbRead verb path (readSourceE path)

-- `readVerbTarget` for a verb that reads the file again or writes it back
-- (`readOnceFault`).
export
readKeptTarget : String -> String -> <FileRead> Result String String
readKeptTarget verb path = verbRead verb path (readTargetE path)

verbRead : String ->
  String ->
  Result (Option String) String ->
  Result String String
verbRead _ _ (Ok src) = Ok src
verbRead _ path (Err None) = Err "Error: \{sourceNotUtf8Line path}"
verbRead verb path (Err (Some e)) =
  Err (unreadableLine "medaka \{verb}: \{path}: \{e}")
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "DiagId" true) (mem "withCode" false))))
(DUse false (UseGroup ("fs") ((mem "errCode" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DTypeSig true "readSourceE" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "readSourceE" ((PVar "path")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "read.source")))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src"))) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "EILSEQ"))) (EApp (EVar "Err") (EVar "None")) (EApp (EVar "Err") (EApp (EVar "Some") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e"))))))))))
(DTypeSig true "readOnceFault" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "readOnceFault" ((PVar "path")) (EBlock (DoLet false false (PVar "special") (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild (PVar "isDirectory") (PVar "isRegular") PWild)) () (EBinOp "&&" (EApp (EVar "not") (EVar "isDirectory")) (EApp (EVar "not") (EVar "isRegular")))) (arm (PCon "Err" PWild) () (EVar "False")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EVar "special") (EBinOp "==" (EVar "path") (EVar "stdinPath"))) (EApp (EApp (EVar "startsWith") (ELit (LString "/dev/fd/"))) (EVar "path"))) (EApp (EVar "Some") (ELit (LString "a pipe or another special file gives its text only once; save the program to a file"))) (EVar "None")))))
(DTypeSig true "stdinPath" (TyCon "String"))
(DFunDef false "stdinPath" () (ELit (LString "/dev/stdin")))
(DTypeSig true "readTargetE" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "readTargetE" ((PVar "path")) (EMatch (EApp (EVar "readOnceFault") (EVar "path")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Err") (EApp (EVar "Some") (EVar "why")))) (arm (PCon "None") () (EApp (EVar "readSourceE") (EVar "path")))))
(DTypeSig true "sourceNotUtf8Message" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "sourceNotUtf8Message" ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": not valid UTF-8; re-save the file as UTF-8"))))
(DTypeSig true "sourceNotUtf8Line" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "sourceNotUtf8Line" ((PVar "path")) (EApp (EApp (EVar "withCode") (EApp (EVar "Coded") (EVar "RFileNotUtf8"))) (EApp (EVar "sourceNotUtf8Message") (EVar "path"))))
(DTypeSig true "unreadableLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unreadableLine" ((PVar "text")) (EApp (EApp (EVar "withCode") (EApp (EVar "Coded") (EVar "RFileNotFound"))) (EVar "text")))
(DTypeSig true "readSource" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readSource" ((PVar "path")) (EMatch (EApp (EVar "readSourceE") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src"))) (arm (PCon "Err" (PCon "None")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "Error: ")) (EApp (EVar "$core.display") (EApp (EVar "sourceNotUtf8Line") (EVar "path")))) (ELit (LString ""))))) (arm (PCon "Err" (PCon "Some" (PVar "e"))) () (EApp (EVar "Err") (EApp (EVar "unreadableLine") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))))))
(DTypeSig true "readVerbTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "readVerbTarget" ((PVar "verb") (PVar "path")) (EApp (EApp (EApp (EVar "verbRead") (EVar "verb")) (EVar "path")) (EApp (EVar "readSourceE") (EVar "path"))))
(DTypeSig true "readKeptTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "readKeptTarget" ((PVar "verb") (PVar "path")) (EApp (EApp (EApp (EVar "verbRead") (EVar "verb")) (EVar "path")) (EApp (EVar "readTargetE") (EVar "path"))))
(DTypeSig false "verbRead" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "verbRead" (PWild PWild (PCon "Ok" (PVar "src"))) (EApp (EVar "Ok") (EVar "src")))
(DFunDef false "verbRead" (PWild (PVar "path") (PCon "Err" (PCon "None"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "Error: ")) (EApp (EVar "$core.display") (EApp (EVar "sourceNotUtf8Line") (EVar "path")))) (ELit (LString "")))))
(DFunDef false "verbRead" ((PVar "verb") (PVar "path") (PCon "Err" (PCon "Some" (PVar "e")))) (EApp (EVar "Err") (EApp (EVar "unreadableLine") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "DiagId" true) (mem "withCode" false))))
(DUse false (UseGroup ("fs") ((mem "errCode" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DTypeSig true "readSourceE" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "readSourceE" ((PVar "path")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "read.source")))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src"))) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "EILSEQ"))) (EApp (EVar "Err") (EVar "None")) (EApp (EVar "Err") (EApp (EVar "Some") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e"))))))))))
(DTypeSig true "readOnceFault" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "readOnceFault" ((PVar "path")) (EBlock (DoLet false false (PVar "special") (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild (PVar "isDirectory") (PVar "isRegular") PWild)) () (EBinOp "&&" (EApp (EVar "not") (EVar "isDirectory")) (EApp (EVar "not") (EVar "isRegular")))) (arm (PCon "Err" PWild) () (EVar "False")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EVar "special") (EBinOp "==" (EVar "path") (EVar "stdinPath"))) (EApp (EApp (EVar "startsWith") (ELit (LString "/dev/fd/"))) (EVar "path"))) (EApp (EVar "Some") (ELit (LString "a pipe or another special file gives its text only once; save the program to a file"))) (EVar "None")))))
(DTypeSig true "stdinPath" (TyCon "String"))
(DFunDef false "stdinPath" () (ELit (LString "/dev/stdin")))
(DTypeSig true "readTargetE" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "readTargetE" ((PVar "path")) (EMatch (EApp (EVar "readOnceFault") (EVar "path")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Err") (EApp (EVar "Some") (EVar "why")))) (arm (PCon "None") () (EApp (EVar "readSourceE") (EVar "path")))))
(DTypeSig true "sourceNotUtf8Message" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "sourceNotUtf8Message" ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": not valid UTF-8; re-save the file as UTF-8"))))
(DTypeSig true "sourceNotUtf8Line" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "sourceNotUtf8Line" ((PVar "path")) (EApp (EApp (EVar "withCode") (EApp (EVar "Coded") (EVar "RFileNotUtf8"))) (EApp (EVar "sourceNotUtf8Message") (EVar "path"))))
(DTypeSig true "unreadableLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unreadableLine" ((PVar "text")) (EApp (EApp (EVar "withCode") (EApp (EVar "Coded") (EVar "RFileNotFound"))) (EVar "text")))
(DTypeSig true "readSource" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readSource" ((PVar "path")) (EMatch (EApp (EVar "readSourceE") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src"))) (arm (PCon "Err" (PCon "None")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "Error: ")) (EApp (EVar "$core.display") (EApp (EVar "sourceNotUtf8Line") (EVar "path")))) (ELit (LString ""))))) (arm (PCon "Err" (PCon "Some" (PVar "e"))) () (EApp (EVar "Err") (EApp (EVar "unreadableLine") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))))))
(DTypeSig true "readVerbTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "readVerbTarget" ((PVar "verb") (PVar "path")) (EApp (EApp (EApp (EVar "verbRead") (EVar "verb")) (EVar "path")) (EApp (EVar "readSourceE") (EVar "path"))))
(DTypeSig true "readKeptTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "readKeptTarget" ((PVar "verb") (PVar "path")) (EApp (EApp (EApp (EVar "verbRead") (EVar "verb")) (EVar "path")) (EApp (EVar "readTargetE") (EVar "path"))))
(DTypeSig false "verbRead" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "verbRead" (PWild PWild (PCon "Ok" (PVar "src"))) (EApp (EVar "Ok") (EVar "src")))
(DFunDef false "verbRead" (PWild (PVar "path") (PCon "Err" (PCon "None"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "Error: ")) (EApp (EVar "$core.display") (EApp (EVar "sourceNotUtf8Line") (EVar "path")))) (ELit (LString "")))))
(DFunDef false "verbRead" ((PVar "verb") (PVar "path") (PCon "Err" (PCon "Some" (PVar "e")))) (EApp (EVar "Err") (EApp (EVar "unreadableLine") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))))
