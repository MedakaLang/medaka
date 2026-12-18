# META
source_lines=143
stages=DESUGAR,MARK
# SOURCE
{- | Output to standard error, debug printing, and helpers for files and
   the environment.

   The primitive operations are in scope without an import: `readFile`,
   `writeFile`, `appendFile`, `readLine`, `readLineOpt`, `readAll`, `args`,
   `getEnv`, `fileExists`, `listDir`, `exit`, `putStr`, `putStrLn`,
   `ePutStr`, and `ePutStrLn`, plus `print` and `println` from the prelude.
   This module adds the convenience layer on top of them.

   File operations return `Result String a`, with the host's error message
   in `Err`. An action runs where it is written, so `match readFile path`
   works directly. -}

import core.{Debug, Display, Result, optionOr}
import io_error.{IoError, fromHostTextAt}
import string.{lines}

-- # File permissions

-- | See [file modes and private writes](file_mode.md).
export import file_mode.{ownerOnlyMode, isPrivateMode, writeFilePrivate}

-- # Standard error

{- | Writes a value to standard error with no trailing newline.

   The value is rendered with `display`, like `print`. -}
-- The same shape as `core.print` on a different stream (`<Stderr>` via
-- `ePutStr` vs. stdout via `putStr`) — not a real duplicate.
export
eprint : Display a => a -> <Stderr> Unit
-- lint-disable-next-line rule-stdlib-reimpl
eprint x = ePutStr (display x)

{- | Writes a value to standard error, followed by a newline.

   The value is rendered with `display`, like `println`. Use it for
   diagnostics and errors so they do not mix with standard output. -}
-- The same shape as `core.println` on a different stream (`<Stderr>` via
-- `ePutStrLn` vs. stdout via `putStrLn`) — not a real duplicate.
export
eprintln : Display a => a -> <Stderr> Unit
-- lint-disable-next-line rule-stdlib-reimpl
eprintln x = ePutStrLn (display x)

-- # Debug output

{- | Writes a value to standard output in its `debug` rendering, followed by
   a newline.

   Unlike `println`, strings and characters are quoted and constructors are
   shown by name, so the output reads as Medaka source. Use it to trace
   values without writing a `Display` instance. -}
export
inspect : Debug a => a -> <Stdout> Unit
inspect x = putStrLn (debug x)

-- # Files

-- `string.lines` keeps the empty line a final newline produces and reads an
-- empty text as one empty line; `readLines` gives neither, so one final `\n`
-- is removed before the split.
splitLines : String -> List String
-- lint-disable-next-line rule-stdlib-reimpl
splitLines s =
  let n = stringByteLength s
  if n == 0 then
    []
  else if stringEndsWith "\n" s then
    lines (stringSliceBytes 0 (n - 1) s)
  else
    lines s

{- | The lines of a file, or `Err` when the file cannot be read.

   Lines are split on `\n`, with a `\r` before it removed. A trailing
   newline does not produce a final empty line. -}
export
readLines : (path : String) -> <FileRead path> Result IoError (List String)
readLines path = map splitLines (mapErr (fromHostTextAt path) (readFile path))

-- # Commands

{- | Runs a program with arguments and waits for it, folding a spawn
   failure and a nonzero exit into one `Err`.

   `Ok` carries the captured stdout and stderr on a zero exit. `Err` names
   the command and carries the host's message on a spawn failure, or the
   exit code and captured stderr on a nonzero exit.

   > runCommandOk "true" []
   Ok ("", "") -}
export
runCommandOk : (cmd : String) ->
  List String ->
  <Exec cmd> Result String (String, String)
runCommandOk cmd args = match runCommand cmd args
  Err e => Err "\{cmd}: \{e}"
  Ok (0, out, err) => Ok (out, err)
  Ok (code, _, err) => Err (if err == "" then
    "\{cmd} exited \{intToString code}"
  else
    "\{cmd} exited \{intToString code}: \{err}")

-- Edge cases: a nonzero exit threads stderr into the message, and a
-- program the host cannot find still exits (127, from the forked child's
-- own failed `execvp` writing its errno string) rather than failing to
-- spawn, so it is the nonzero branch below, not the `Err e` branch, that
-- fires. The `Err e` branch fires only on a fork/temp-file failure at the
-- OS level (runtime/medaka_rt.c's `mdk_run_command`), which no fixture can
-- reliably force.
-- > runCommandOk "sh" ["-c", "printf err >&2; exit 3"]
-- Err "sh exited 3: err"
-- > runCommandOk "medaka-io-doctest-no-such-command" []
-- Err "medaka-io-doctest-no-such-command exited 127: No such file or directory"

{- | Runs a program with arguments and waits for it, returning the exit
   code, stdout, and stderr.

   Only a failure to start the program is `Err`, with the host's message. A
   nonzero exit is still `Ok`, so a caller can assert on the exit code and
   stderr of a failing run. `runCommandOk` folds a nonzero exit into `Err`
   instead.

   > runVerb "true" []
   Ok (0, "", "")
   > runVerb "sh" ["-c", "printf err >&2; exit 3"]
   Ok (3, "", "err") -}
export
runVerb : (cmd : String) ->
  List String ->
  <Exec cmd> Result String (Int, String, String)
runVerb cmd args = match runCommand cmd args
  Err e => Err "\{cmd}: \{e}"
  Ok (code, out, err) => Ok (code, out, err)

-- # Environment

-- | The value of the environment variable `name`, or `fallback` when it is
-- unset.
export
getEnvOr : (name : String) -> String -> <Env name> String
getEnvOr name fallback = optionOr fallback (getEnv name)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Debug" false) (mem "Display" false) (mem "Result" false) (mem "optionOr" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "fromHostTextAt" false))))
(DUse false (UseGroup ("string") ((mem "lines" false))))
(DUse true (UseGroup ("file_mode") ((mem "ownerOnlyMode" false) (mem "isPrivateMode" false) (mem "writeFilePrivate" false))))
(DTypeSig true "eprint" (TyConstrained ((cstr "Display" (TyVar "a"))) (TyFun (TyVar "a") (TyEffect ("Stderr") None (TyCon "Unit")))))
(DFunDef false "eprint" ((PVar "x")) (EApp (EVar "ePutStr") (EApp (EVar "display") (EVar "x"))))
(DTypeSig true "eprintln" (TyConstrained ((cstr "Display" (TyVar "a"))) (TyFun (TyVar "a") (TyEffect ("Stderr") None (TyCon "Unit")))))
(DFunDef false "eprintln" ((PVar "x")) (EApp (EVar "ePutStrLn") (EApp (EVar "display") (EVar "x"))))
(DTypeSig true "inspect" (TyConstrained ((cstr "Debug" (TyVar "a"))) (TyFun (TyVar "a") (TyEffect ("Stdout") None (TyCon "Unit")))))
(DFunDef false "inspect" ((PVar "x")) (EApp (EVar "putStrLn") (EApp (EVar "debug") (EVar "x"))))
(DTypeSig false "splitLines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "splitLines" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringByteLength") (EVar "s"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EApp (EApp (EVar "stringEndsWith") (ELit (LString "\n"))) (EVar "s")) (EApp (EVar "lines") (EApp (EApp (EApp (EVar "stringSliceBytes") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s"))) (EApp (EVar "lines") (EVar "s")))))))
(DTypeSig true "readLines" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "readLines" ((PVar "path")) (EApp (EApp (EVar "map") (EVar "splitLines")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "readFile") (EVar "path")))))
(DTypeSig true "runCommandOk" (TyFun (TyNamed "cmd" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ((atom "Exec" (name "cmd"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "runCommandOk" ((PVar "cmd") (PVar "args")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "cmd")) (EVar "args")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cmd"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") (PVar "err"))) () (EApp (EVar "Ok") (ETuple (EVar "out") (EVar "err")))) (arm (PCon "Ok" (PTuple (PVar "code") PWild (PVar "err"))) () (EApp (EVar "Err") (EIf (EBinOp "==" (EVar "err") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cmd"))) (ELit (LString " exited "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cmd"))) (ELit (LString " exited "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString ""))))))))
(DTypeSig true "runVerb" (TyFun (TyNamed "cmd" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ((atom "Exec" (name "cmd"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))
(DFunDef false "runVerb" ((PVar "cmd") (PVar "args")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "cmd")) (EVar "args")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cmd"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EApp (EVar "Ok") (ETuple (EVar "code") (EVar "out") (EVar "err"))))))
(DTypeSig true "getEnvOr" (TyFun (TyNamed "name" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "Env" (name "name"))) None (TyCon "String")))))
(DFunDef false "getEnvOr" ((PVar "name") (PVar "fallback")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EApp (EVar "getEnv") (EVar "name"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Debug" false) (mem "Display" false) (mem "Result" false) (mem "optionOr" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "fromHostTextAt" false))))
(DUse false (UseGroup ("string") ((mem "lines" false))))
(DUse true (UseGroup ("file_mode") ((mem "ownerOnlyMode" false) (mem "isPrivateMode" false) (mem "writeFilePrivate" false))))
(DTypeSig true "eprint" (TyConstrained ((cstr "Display" (TyVar "a"))) (TyFun (TyVar "a") (TyEffect ("Stderr") None (TyCon "Unit")))))
(DFunDef false "eprint" ((PVar "x")) (EApp (EVar "ePutStr") (EApp (EMethodRef "display") (EVar "x"))))
(DTypeSig true "eprintln" (TyConstrained ((cstr "Display" (TyVar "a"))) (TyFun (TyVar "a") (TyEffect ("Stderr") None (TyCon "Unit")))))
(DFunDef false "eprintln" ((PVar "x")) (EApp (EVar "ePutStrLn") (EApp (EMethodRef "display") (EVar "x"))))
(DTypeSig true "inspect" (TyConstrained ((cstr "Debug" (TyVar "a"))) (TyFun (TyVar "a") (TyEffect ("Stdout") None (TyCon "Unit")))))
(DFunDef false "inspect" ((PVar "x")) (EApp (EVar "putStrLn") (EApp (EMethodRef "debug") (EVar "x"))))
(DTypeSig false "splitLines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "splitLines" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringByteLength") (EVar "s"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EApp (EApp (EVar "stringEndsWith") (ELit (LString "\n"))) (EVar "s")) (EApp (EVar "lines") (EApp (EApp (EApp (EVar "stringSliceBytes") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s"))) (EApp (EVar "lines") (EVar "s")))))))
(DTypeSig true "readLines" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "readLines" ((PVar "path")) (EApp (EApp (EMethodRef "map") (EVar "splitLines")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "readFile") (EVar "path")))))
(DTypeSig true "runCommandOk" (TyFun (TyNamed "cmd" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ((atom "Exec" (name "cmd"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "runCommandOk" ((PVar "cmd") (PVar "args")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "cmd")) (EVar "args")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cmd"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") (PVar "err"))) () (EApp (EVar "Ok") (ETuple (EVar "out") (EVar "err")))) (arm (PCon "Ok" (PTuple (PVar "code") PWild (PVar "err"))) () (EApp (EVar "Err") (EIf (EBinOp "==" (EVar "err") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cmd"))) (ELit (LString " exited "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cmd"))) (ELit (LString " exited "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString ""))))))))
(DTypeSig true "runVerb" (TyFun (TyNamed "cmd" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ((atom "Exec" (name "cmd"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))
(DFunDef false "runVerb" ((PVar "cmd") (PVar "args")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "cmd")) (EVar "args")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cmd"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EApp (EVar "Ok") (ETuple (EVar "code") (EVar "out") (EVar "err"))))))
(DTypeSig true "getEnvOr" (TyFun (TyNamed "name" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "Env" (name "name"))) None (TyCon "String")))))
(DFunDef false "getEnvOr" ((PVar "name") (PVar "fallback")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EApp (EVar "getEnv") (EVar "name"))))
