# META
source_lines=222
stages=DESUGAR,MARK
# SOURCE
{- | The process's environment: its variables, arguments, working directory
   and executable, and the machine it runs on.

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
   listing them needs it for every name. No function here changes a variable
   of the running process: `override` makes the list of variables for a child
   that `process.run` starts. -}

import env_host as Host
import io_error.{IoError, fromHostText}
import list.{lookup, reverse, unique}
import string.{splitOnce}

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
   out.

   ```medaka
   import env
   import string.{startsWith}

   main =
     let ours = filter ((name, _) => startsWith "GIT_" name) (Env.vars ())
     each ((name, value) => println "\{name}=\{value}") ours
   ``` -}
export
vars : Unit -> <Env> List (String, String)
vars () = environment ()

{- | The variables of `base` with those of `changes` added, or replaced where
   `base` has them.

   It builds the environment of a child process, which may not name a
   variable twice. The variables of `base` keep their order, and new ones
   follow. When `changes` names a variable twice the later value is used, and
   when `base` does the earlier.

   ```medaka
   import env as Env
   import process.{SpawnOptions(..), inheritOptions, run}

   main =
     let base = inheritOptions ()
     let options = { base |
       arguments = ["-c", "echo $GREETING"],
       environment = Env.override [("GREETING", "hello")] base.environment,
     }
     println (map (result => result.out) (run "/bin/sh" options))
   ```

   > override [("LANG", "C"), ("HOME", "/srv")] [("HOME", "/root"), ("PATH", "/bin")]
   [("HOME", "/srv"), ("PATH", "/bin"), ("LANG", "C")] -}
export
override : List (String, String) ->
  List (String, String) ->
  List (String, String)
override changes base =
  let latest = reverse changes ++ base
  filterMap
    (name => map (value => (name, value)) (lookup name latest))
    (unique (map fst (base ++ changes)))

{- | The user's home directory: the value of `HOME`, or `None` when it is unset
   or empty.

   ```medaka
   import env
   import path as Path

   settingsPath : Unit -> <Env "HOME"> Option String
   settingsPath () =
     map (home => Path.join home ".config/notes.toml") (Env.homeDir ())
   ``` -}
export
homeDir : Unit -> <Env "HOME"> Option String
homeDir () = nonEmpty (getEnv "HOME")

{- | The directory for temporary files: the value of `TMPDIR`, or `/tmp` when it
   is unset or empty.

   `temp.createFileIn` makes a file there that no other program can guess. -}
export
tempDir : Unit -> <Env "TMPDIR"> String
tempDir () = optionOr "/tmp" (nonEmpty (getEnv "TMPDIR"))

nonEmpty : Option String -> Option String
nonEmpty (Some "") = None
nonEmpty value = value

-- # The process

{- | The command-line arguments after the program name.

   ```medaka
   import env

   main = match Env.args ()
     [name] => println "hello, \{name}"
     _ =>
       ePutStrLn "usage: greet <name>"
       exit 2
   ``` -}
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

{- | The number the system knows this process by. -}
export
pid : Unit -> <Env> Int
pid () = processIdRaw ()

-- # The machine

{- | An operating system. `OtherOs` carries the name of one that has no
   constructor of its own. -}
public export data Os = Linux | MacOs | OtherOs String deriving (Eq, Debug)

{- | A processor type. `OtherArch` carries the name of one that has no
   constructor of its own. -}
public export data Arch = X86_64 | Arm64 | OtherArch String deriving (Eq, Debug)

{- | The operating system this program was built for. A program built for the
   browser has `OtherOs "wasm"`.

   ```medaka
   import env.{Os(..)}

   openCommand : String
   openCommand = match Env.os
     MacOs => "open"
     _ => "xdg-open"
   ``` -}
export
os : Os
os = match snd target
  "linux" => Linux
  "macos" => MacOs
  name => OtherOs name

{- | The processor type this program was built for. A program built for the
   browser has `OtherArch "wasm32"`. -}
export
arch : Arch
arch = match fst target
  "x86_64" => X86_64
  "arm64" => Arm64
  name => OtherArch name

-- The processor type and the operating system, by the runtime's names.
target : (String, String)
target = optionOr ("unknown", "unknown") (splitOnce "-" (buildTarget ()))

{- | The name the system reports for this machine, or the empty text when it
   reports none. -}
export
hostName : Unit -> <Env> String
hostName () = hostNameRaw ()

{- | How many processors this process may use, at least 1.

   On Linux it counts the processors the process is allowed to run on, which can
   be fewer than the machine has. It does not see a limit on processor time,
   such as a container's CPU quota.

   ```medaka
   import env

   -- One job for each processor, with one left for other work.
   main = println "make -j\{max 1 (Env.cpuCount () - 1)}"
   ``` -}
export
cpuCount : Unit -> <Env> Int
cpuCount () = cpuCountRaw ()
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("env_host") "Host"))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "fromHostText" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "reverse" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "splitOnce" false))))
(DTypeSig true "get" (TyFun (TyNamed "name" (TyCon "String")) (TyEffect ((atom "Env" (name "name"))) None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "get" ((PVar "name")) (EApp (EVar "getEnv") (EVar "name")))
(DTypeSig true "getOr" (TyFun (TyNamed "name" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "Env" (name "name"))) None (TyCon "String")))))
(DFunDef false "getOr" ((PVar "name") (PVar "fallback")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EApp (EVar "getEnv") (EVar "name"))))
(DTypeSig true "vars" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "vars" ((PLit LUnit)) (EApp (EVar "environment") (ELit LUnit)))
(DTypeSig true "override" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "override" ((PVar "changes") (PVar "base")) (EBlock (DoLet false false (PVar "latest") (EBinOp "++" (EApp (EVar "reverse") (EVar "changes")) (EVar "base"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "value")) (ETuple (EVar "name") (EVar "value")))) (EApp (EApp (EVar "lookup") (EVar "name")) (EVar "latest"))))) (EApp (EVar "unique") (EApp (EApp (EVar "map") (EVar "fst")) (EBinOp "++" (EVar "base") (EVar "changes"))))))))
(DTypeSig true "homeDir" (TyFun (TyCon "Unit") (TyEffect ((atom "Env" "HOME")) None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "homeDir" ((PLit LUnit)) (EApp (EVar "nonEmpty") (EApp (EVar "getEnv") (ELit (LString "HOME")))))
(DTypeSig true "tempDir" (TyFun (TyCon "Unit") (TyEffect ((atom "Env" "TMPDIR")) None (TyCon "String"))))
(DFunDef false "tempDir" ((PLit LUnit)) (EApp (EApp (EVar "optionOr") (ELit (LString "/tmp"))) (EApp (EVar "nonEmpty") (EApp (EVar "getEnv") (ELit (LString "TMPDIR"))))))
(DTypeSig false "nonEmpty" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "nonEmpty" ((PCon "Some" (PLit (LString "")))) (EVar "None"))
(DFunDef false "nonEmpty" ((PVar "value")) (EVar "value"))
(DTypeSig true "args" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "args" ((PLit LUnit)) (EApp (EVar "Host.argsRaw") (ELit LUnit)))
(DTypeSig true "currentDir" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "String")))))
(DFunDef false "currentDir" ((PLit LUnit)) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EVar "Host.currentDirRaw") (ELit LUnit))))
(DTypeSig true "executablePath" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "String"))))
(DFunDef false "executablePath" ((PLit LUnit)) (EApp (EVar "Host.executablePathRaw") (ELit LUnit)))
(DTypeSig true "pid" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "Int"))))
(DFunDef false "pid" ((PLit LUnit)) (EApp (EVar "processIdRaw") (ELit LUnit)))
(DData Public "Os" () ((variant "Linux" (ConPos)) (variant "MacOs" (ConPos)) (variant "OtherOs" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Os")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Linux") (PCon "Linux")) () (EVar "True")) (arm (PTuple (PCon "MacOs") (PCon "MacOs")) () (EVar "True")) (arm (PTuple (PCon "OtherOs" (PVar "$der$a0")) (PCon "OtherOs" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Os")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Linux") () (ELit (LString "Linux"))) (arm (PCon "MacOs") () (ELit (LString "MacOs"))) (arm (PCon "OtherOs" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OtherOs ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "Arch" () ((variant "X86_64" (ConPos)) (variant "Arm64" (ConPos)) (variant "OtherArch" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Arch")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "X86_64") (PCon "X86_64")) () (EVar "True")) (arm (PTuple (PCon "Arm64") (PCon "Arm64")) () (EVar "True")) (arm (PTuple (PCon "OtherArch" (PVar "$der$a0")) (PCon "OtherArch" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Arch")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "X86_64") () (ELit (LString "X86_64"))) (arm (PCon "Arm64") () (ELit (LString "Arm64"))) (arm (PCon "OtherArch" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OtherArch ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "os" (TyCon "Os"))
(DFunDef false "os" () (EMatch (EApp (EVar "snd") (EVar "target")) (arm (PLit (LString "linux")) () (EVar "Linux")) (arm (PLit (LString "macos")) () (EVar "MacOs")) (arm (PVar "name") () (EApp (EVar "OtherOs") (EVar "name")))))
(DTypeSig true "arch" (TyCon "Arch"))
(DFunDef false "arch" () (EMatch (EApp (EVar "fst") (EVar "target")) (arm (PLit (LString "x86_64")) () (EVar "X86_64")) (arm (PLit (LString "arm64")) () (EVar "Arm64")) (arm (PVar "name") () (EApp (EVar "OtherArch") (EVar "name")))))
(DTypeSig false "target" (TyTuple (TyCon "String") (TyCon "String")))
(DFunDef false "target" () (EApp (EApp (EVar "optionOr") (ETuple (ELit (LString "unknown")) (ELit (LString "unknown")))) (EApp (EApp (EVar "splitOnce") (ELit (LString "-"))) (EApp (EVar "buildTarget") (ELit LUnit)))))
(DTypeSig true "hostName" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "String"))))
(DFunDef false "hostName" ((PLit LUnit)) (EApp (EVar "hostNameRaw") (ELit LUnit)))
(DTypeSig true "cpuCount" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "Int"))))
(DFunDef false "cpuCount" ((PLit LUnit)) (EApp (EVar "cpuCountRaw") (ELit LUnit)))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("env_host") "Host"))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "fromHostText" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "reverse" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "splitOnce" false))))
(DTypeSig true "get" (TyFun (TyNamed "name" (TyCon "String")) (TyEffect ((atom "Env" (name "name"))) None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "get" ((PVar "name")) (EApp (EVar "getEnv") (EVar "name")))
(DTypeSig true "getOr" (TyFun (TyNamed "name" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "Env" (name "name"))) None (TyCon "String")))))
(DFunDef false "getOr" ((PVar "name") (PVar "fallback")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EApp (EVar "getEnv") (EVar "name"))))
(DTypeSig true "vars" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "vars" ((PLit LUnit)) (EApp (EVar "environment") (ELit LUnit)))
(DTypeSig true "override" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "override" ((PVar "changes") (PVar "base")) (EBlock (DoLet false false (PVar "latest") (EBinOp "++" (EApp (EVar "reverse") (EVar "changes")) (EVar "base"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "value")) (ETuple (EVar "name") (EVar "value")))) (EApp (EApp (EVar "lookup") (EVar "name")) (EVar "latest"))))) (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EBinOp "++" (EVar "base") (EVar "changes"))))))))
(DTypeSig true "homeDir" (TyFun (TyCon "Unit") (TyEffect ((atom "Env" "HOME")) None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "homeDir" ((PLit LUnit)) (EApp (EVar "nonEmpty") (EApp (EVar "getEnv") (ELit (LString "HOME")))))
(DTypeSig true "tempDir" (TyFun (TyCon "Unit") (TyEffect ((atom "Env" "TMPDIR")) None (TyCon "String"))))
(DFunDef false "tempDir" ((PLit LUnit)) (EApp (EApp (EVar "optionOr") (ELit (LString "/tmp"))) (EApp (EVar "nonEmpty") (EApp (EVar "getEnv") (ELit (LString "TMPDIR"))))))
(DTypeSig false "nonEmpty" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "nonEmpty" ((PCon "Some" (PLit (LString "")))) (EVar "None"))
(DFunDef false "nonEmpty" ((PVar "value")) (EVar "value"))
(DTypeSig true "args" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "args" ((PLit LUnit)) (EApp (EVar "Host.argsRaw") (ELit LUnit)))
(DTypeSig true "currentDir" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "String")))))
(DFunDef false "currentDir" ((PLit LUnit)) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EVar "Host.currentDirRaw") (ELit LUnit))))
(DTypeSig true "executablePath" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "String"))))
(DFunDef false "executablePath" ((PLit LUnit)) (EApp (EVar "Host.executablePathRaw") (ELit LUnit)))
(DTypeSig true "pid" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "Int"))))
(DFunDef false "pid" ((PLit LUnit)) (EApp (EVar "processIdRaw") (ELit LUnit)))
(DData Public "Os" () ((variant "Linux" (ConPos)) (variant "MacOs" (ConPos)) (variant "OtherOs" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Os")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Linux") (PCon "Linux")) () (EVar "True")) (arm (PTuple (PCon "MacOs") (PCon "MacOs")) () (EVar "True")) (arm (PTuple (PCon "OtherOs" (PVar "$der$a0")) (PCon "OtherOs" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Os")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Linux") () (ELit (LString "Linux"))) (arm (PCon "MacOs") () (ELit (LString "MacOs"))) (arm (PCon "OtherOs" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OtherOs ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "Arch" () ((variant "X86_64" (ConPos)) (variant "Arm64" (ConPos)) (variant "OtherArch" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Arch")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "X86_64") (PCon "X86_64")) () (EVar "True")) (arm (PTuple (PCon "Arm64") (PCon "Arm64")) () (EVar "True")) (arm (PTuple (PCon "OtherArch" (PVar "$der$a0")) (PCon "OtherArch" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Arch")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "X86_64") () (ELit (LString "X86_64"))) (arm (PCon "Arm64") () (ELit (LString "Arm64"))) (arm (PCon "OtherArch" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OtherArch ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "os" (TyCon "Os"))
(DFunDef false "os" () (EMatch (EApp (EVar "snd") (EVar "target")) (arm (PLit (LString "linux")) () (EVar "Linux")) (arm (PLit (LString "macos")) () (EVar "MacOs")) (arm (PVar "name") () (EApp (EVar "OtherOs") (EVar "name")))))
(DTypeSig true "arch" (TyCon "Arch"))
(DFunDef false "arch" () (EMatch (EApp (EVar "fst") (EVar "target")) (arm (PLit (LString "x86_64")) () (EVar "X86_64")) (arm (PLit (LString "arm64")) () (EVar "Arm64")) (arm (PVar "name") () (EApp (EVar "OtherArch") (EVar "name")))))
(DTypeSig false "target" (TyTuple (TyCon "String") (TyCon "String")))
(DFunDef false "target" () (EApp (EApp (EVar "optionOr") (ETuple (ELit (LString "unknown")) (ELit (LString "unknown")))) (EApp (EApp (EVar "splitOnce") (ELit (LString "-"))) (EApp (EVar "buildTarget") (ELit LUnit)))))
(DTypeSig true "hostName" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "String"))))
(DFunDef false "hostName" ((PLit LUnit)) (EApp (EVar "hostNameRaw") (ELit LUnit)))
(DTypeSig true "cpuCount" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "Int"))))
(DFunDef false "cpuCount" ((PLit LUnit)) (EApp (EVar "cpuCountRaw") (ELit LUnit)))
