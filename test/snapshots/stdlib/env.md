# META
source_lines=71
stages=DESUGAR,MARK
# SOURCE
{- | The process's environment: its variables, arguments, working directory
   and executable.

   The primitives `getEnv`, `environment`, `args`, `currentDir` and
   `executablePath` are in scope without an import. This module gives each a
   qualified name, and gives `currentDir` a typed error.

   ```medaka
   import env as Env

   main = match Env.currentDir ()
     Err e => println "cannot read the working directory: \{e}"
     Ok dir => println "\{Env.getOr "USER" "someone"} is in \{dir}"
   ```

   Reading a variable needs the `Env` effect for that variable's name, and
   listing them needs it for every name. -}

import env_host as Host
import io_error.{IoError, fromHostText}

-- # Variables

{- | The value of the environment variable `name`, or `None` when it is unset.

   A variable set to the empty text is `Some ""`. Bytes that are not valid
   UTF-8 read as U+FFFD.

   > get "MEDAKA_DOCTEST_UNSET_VARIABLE"
   None -}
export
get : (name : String) -> <Env name> Option String
get name = getEnv name

{- | The value of the environment variable `name`, or `fallback` when it is
   unset.

   > getOr "MEDAKA_DOCTEST_UNSET_VARIABLE" "fallback"
   "fallback" -}
export
getOr : (name : String) -> String -> <Env name> String
getOr name fallback = optionOr fallback (getEnv name)

{- | Every environment variable as a name and its value, in the order the
   system lists them.

   A value may contain `=`. An entry the system lists without `=` is left
   out. -}
export
vars : Unit -> <Env> List (String, String)
vars () = environment ()

-- # The process

{- | The command-line arguments after the program name. -}
export
args : Unit -> List String
args () = Host.argsRaw ()

{- | The absolute path of the process's working directory.

   It is an `Err` when the directory cannot be read, for instance because it
   has been removed. -}
export
currentDir : Unit -> <Env> Result IoError String
currentDir () = mapErr fromHostText (Host.currentDirRaw ())

{- | The absolute path of the running executable. -}
export
executablePath : Unit -> <Env> String
executablePath () = Host.executablePathRaw ()
# DESUGAR
(DUse false (UseAlias ("env_host") "Host"))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "fromHostText" false))))
(DTypeSig true "get" (TyFun (TyNamed "name" (TyCon "String")) (TyEffect ((atom "Env" (name "name"))) None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "get" ((PVar "name")) (EApp (EVar "getEnv") (EVar "name")))
(DTypeSig true "getOr" (TyFun (TyNamed "name" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "Env" (name "name"))) None (TyCon "String")))))
(DFunDef false "getOr" ((PVar "name") (PVar "fallback")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EApp (EVar "getEnv") (EVar "name"))))
(DTypeSig true "vars" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "vars" ((PLit LUnit)) (EApp (EVar "environment") (ELit LUnit)))
(DTypeSig true "args" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "args" ((PLit LUnit)) (EApp (EVar "Host.argsRaw") (ELit LUnit)))
(DTypeSig true "currentDir" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "String")))))
(DFunDef false "currentDir" ((PLit LUnit)) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EVar "Host.currentDirRaw") (ELit LUnit))))
(DTypeSig true "executablePath" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "String"))))
(DFunDef false "executablePath" ((PLit LUnit)) (EApp (EVar "Host.executablePathRaw") (ELit LUnit)))
# MARK
(DUse false (UseAlias ("env_host") "Host"))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "fromHostText" false))))
(DTypeSig true "get" (TyFun (TyNamed "name" (TyCon "String")) (TyEffect ((atom "Env" (name "name"))) None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "get" ((PVar "name")) (EApp (EVar "getEnv") (EVar "name")))
(DTypeSig true "getOr" (TyFun (TyNamed "name" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "Env" (name "name"))) None (TyCon "String")))))
(DFunDef false "getOr" ((PVar "name") (PVar "fallback")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EApp (EVar "getEnv") (EVar "name"))))
(DTypeSig true "vars" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "vars" ((PLit LUnit)) (EApp (EVar "environment") (ELit LUnit)))
(DTypeSig true "args" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "args" ((PLit LUnit)) (EApp (EVar "Host.argsRaw") (ELit LUnit)))
(DTypeSig true "currentDir" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "String")))))
(DFunDef false "currentDir" ((PLit LUnit)) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EVar "Host.currentDirRaw") (ELit LUnit))))
(DTypeSig true "executablePath" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "String"))))
(DFunDef false "executablePath" ((PLit LUnit)) (EApp (EVar "Host.executablePathRaw") (ELit LUnit)))
