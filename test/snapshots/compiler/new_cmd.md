# META
source_lines=224
stages=DESUGAR,MARK
# SOURCE
-- Implementation of `medaka new <name>`.
--
-- Usage (from new_main.mdk):
--   newProject name  ->  exit code Int

import args.{ArgSpec, spec, unknownFlagMessage}
import support.stage_count.{stageExit}
import support.util.{filterList, startsWith}

import support.path.{hostTextAt}

-- True if the name contains character c.
nameContainsChar : Char -> String -> Bool
nameContainsChar c name = isSome (stringIndexOf (charToStr c) name)

-- True if the project name is invalid.
invalidName : String -> Bool
invalidName name =
  name == ""
    || name == "."
    || name == ".."
    || nameContainsChar '/' name
    || nameContainsChar '\\' name
    || nameContainsChar '"' name
    || any (< ' ') (stringToChars name)

-- File templates, interpolating the project name where needed.
tomlTemplate : String -> String
tomlTemplate name = stringConcat [
  "[package]\nname = \"",
  name,
  "\"\nversion = \"0.1.0\"\nentry = \"main.mdk\"\n",
]

mainTemplate : String
mainTemplate = "main : <IO> Unit\nmain = println \"Hello, Medaka\"\n"

-- `.medaka/` holds `medaka lint --cache`'s per-file shard cache (#395) — derived
-- data, regenerable by definition (a missing shard is a cache miss, which just
-- re-lints the file), so a project must not commit it.  Listed here rather than
-- left for the user to discover after their first `--cache` run puts a few MB of
-- JSON in `git status`.
gitignoreTemplate : String
gitignoreTemplate = "_build/\n.medaka/\n"

-- The commands both of the project's documents start from.
commandLines : String
commandLines =
  """
  ```sh
  medaka check             # report every error in the project
  medaka run main.mdk      # check the program, then run it
  medaka test              # run the tests, and the examples in comments
  medaka fmt --write .     # format every file
  ```
  """

readmeTemplate : String -> String
readmeTemplate name =
  """
  # \{name}

  A program in [Medaka](https://medaka-lang.dev).

  \{commandLines}
  [AGENTS.md](AGENTS.md) has notes for anyone new to the language: where its
  documentation is, and what trips people up.
  """

-- What someone new to the language, or an agent, needs before the first edit.
-- `new_cmd_test.mdk` checks every command and piece of code in it.
agentsTemplate : String -> String
agentsTemplate name =
  """
  # Working on \{name}

  \{name} is written in [Medaka](https://medaka-lang.dev), a typed functional
  language. The program starts at `main` in `main.mdk`.

  \{commandLines}
  Run `medaka check` after every edit. The `help:` line under an error often has
  the corrected code.

  ## Looking things up

  The documentation is installed with the compiler, so it describes the version
  you have.

  ```sh
  medaka docs one-page               # the language in one page; read it first
  medaka docs json                   # a library module and what is in it
  medaka docs list.sortOn            # one function, with examples
  medaka docs remove duplicates      # a search
  ```

  `medaka docs R-UNBOUND` explains an error code, the part in brackets in a message.
  `medaka mcp` is an MCP server with tools to check and test code, find or rename a name,
  and explain which `impl` a call uses. Register it with your client as the command `medaka mcp`.

  ## What trips people up

  - Arguments follow the function with spaces: `max 3 4`. `max(3, 4)` passes one
    tuple, which is a type error.
  - A lambda is `x => x + 1`, without a `\\` or `fun`.
  - Join strings with `++` or write `"total: \\{n}"`. `+` only adds numbers.
  - Not equal is `a /= b`, and the opposite of `ok` is `not ok`.
  - `import json` gives you `Json.parse`, with a capital. `json.parse` is an error.
  - An arm of a `match` is `Some x => x`, with no `|` before it.
  - Lines of a block run in order, and `let` names a result. `do` and `<-` are for
    steps that return an `Option` or a `Result`.

  ## Effects

  A signature lists the I/O a function may do. `double` does none, and `save` can
  write files:

  ```medaka
  double : Int -> Int
  double n = n * 2

  save : String -> <FileWrite> Result String Unit
  save text = writeFile "out.txt" text
  ```

  A `println` inside `double` would be an error. `<IO>`, on `main`, allows all
  I/O except foreign calls, such as calls to C, which need `FFI` as well. For a
  function with no signature, `medaka check main.mdk` prints one you can paste in.
  """

-- The files of the project [name], in the directory of that name.
projectFiles : String -> List (String, String)
projectFiles name = [
  ("\{name}/medaka.toml", tomlTemplate name),
  ("\{name}/main.mdk", mainTemplate),
  ("\{name}/.gitignore", gitignoreTemplate),
  ("\{name}/README.md", readmeTemplate name),
  ("\{name}/AGENTS.md", agentsTemplate name),
]

-- Writes [files] into the directory [dir], which this command just made.  A
-- write that fails takes back the files and the directory, so that the command
-- can be run again.
fillProject : String -> List (String, String) -> <IO> Result String Unit
fillProject dir files =
  let filled =
    traverse
      ((path, text) =>
        mapErr
          (why => "cannot write `\{path}`: \{hostTextAt path why}")
          (writeFile path text))
      files
  match filled
    Ok _ => Ok ()
    Err why =>
      each
        ((path, _) =>
          bestEffort
            "the files after the one that failed were never made"
            (removeFile path))
        files
      bestEffort
        "a file another program put there keeps the directory"
        (removeDir dir)
      Err why

-- Scaffold the project.  Returns the exit code.
export
newProject : String -> <IO> Int
newProject name =
  if invalidName name then
    ePutStrLn
      "medaka new: invalid project name: \"\{name}\"; a name is one directory here, with no `/`, `\\` or `\"`"
    1
  else if fileExists name then
    ePutStrLn ("medaka new: path already exists: " ++ name)
    1
  else match makeDir name
    Err msg =>
      ePutStrLn
        "medaka new: cannot make the directory `\{name}`: \{hostTextAt name msg}"
      1
    Ok _ => match fillProject name (projectFiles name)
      Err why =>
        ePutStrLn "medaka new: \{why}; nothing was created"
        1
      Ok _ =>
        putStrLn ("Created " ++ name ++ "/")
        0

-- `medaka new <name>` scaffolds a directory named after `name`, so `name` is
-- validated before any filesystem write (#582).  A leading-dash argument is
-- never a legal name: `--help`/`-h` prints usage and exits 0, anything else
-- starting with `-` is an unrecognized option.
newUsageLine : String
newUsageLine = "Usage: medaka new <name>"

-- `new` takes no flags, so its roster renders "none".  Not routed through
-- `requireArgs`: it takes a bare NAME, not a flag-and-positional argv.
newArgSpec : ArgSpec
newArgSpec = spec "new" []

export
runNewCmd : List String -> <IO> Unit
runNewCmd [arg] =
  if arg == "--help" || arg == "-h" then
    putStrLn newUsageLine
  else if stringLength arg > 0 && stringSlice 0 1 arg == "-" then
    ePutStrLn (unknownFlagMessage newArgSpec arg)
    ePutStrLn newUsageLine
    stageExit 1
  else
    let code = newProject arg
    if code == 0 then () else stageExit code
runNewCmd args = match filterList (startsWith "-") args
  -- Arity mismatch (0 or 2+ args): still name a leading-dash token before
  -- falling back to the generic usage line.

  flagTok :: _ =>
    ePutStrLn (unknownFlagMessage newArgSpec flagTok)
    ePutStrLn newUsageLine
    stageExit 1
  [] =>
    ePutStrLn newUsageLine
    stageExit 1
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "spec" false) (mem "unknownFlagMessage" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DTypeSig false "nameContainsChar" (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "nameContainsChar" ((PVar "c") (PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (EApp (EVar "charToStr") (EVar "c"))) (EVar "name"))))
(DTypeSig false "invalidName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "invalidName" ((PVar "name")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString ""))) (EBinOp "==" (EVar "name") (ELit (LString ".")))) (EBinOp "==" (EVar "name") (ELit (LString "..")))) (EApp (EApp (EVar "nameContainsChar") (ELit (LChar "/"))) (EVar "name"))) (EApp (EApp (EVar "nameContainsChar") (ELit (LChar "\\"))) (EVar "name"))) (EApp (EApp (EVar "nameContainsChar") (ELit (LChar "\""))) (EVar "name"))) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LChar " "))))) (EApp (EVar "stringToChars") (EVar "name")))))
(DTypeSig false "tomlTemplate" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "tomlTemplate" ((PVar "name")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[package]\nname = \"")) (EVar "name") (ELit (LString "\"\nversion = \"0.1.0\"\nentry = \"main.mdk\"\n")))))
(DTypeSig false "mainTemplate" (TyCon "String"))
(DFunDef false "mainTemplate" () (ELit (LString "main : <IO> Unit\nmain = println \"Hello, Medaka\"\n")))
(DTypeSig false "gitignoreTemplate" (TyCon "String"))
(DFunDef false "gitignoreTemplate" () (ELit (LString "_build/\n.medaka/\n")))
(DTypeSig false "commandLines" (TyCon "String"))
(DFunDef false "commandLines" () (ELit (LString "```sh\nmedaka check             # report every error in the project\nmedaka run main.mdk      # check the program, then run it\nmedaka test              # run the tests, and the examples in comments\nmedaka fmt --write .     # format every file\n```\n")))
(DTypeSig false "readmeTemplate" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "readmeTemplate" ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "# ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\n\nA program in [Medaka](https://medaka-lang.dev).\n\n"))) (EApp (EVar "$core.display") (EVar "commandLines"))) (ELit (LString "\n[AGENTS.md](AGENTS.md) has notes for anyone new to the language: where its\ndocumentation is, and what trips people up.\n"))))
(DTypeSig false "agentsTemplate" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "agentsTemplate" ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "# Working on ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\n\n"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " is written in [Medaka](https://medaka-lang.dev), a typed functional\nlanguage. The program starts at `main` in `main.mdk`.\n\n"))) (EApp (EVar "$core.display") (EVar "commandLines"))) (ELit (LString "\nRun `medaka check` after every edit. The `help:` line under an error often has\nthe corrected code.\n\n## Looking things up\n\nThe documentation is installed with the compiler, so it describes the version\nyou have.\n\n```sh\nmedaka docs one-page               # the language in one page; read it first\nmedaka docs json                   # a library module and what is in it\nmedaka docs list.sortOn            # one function, with examples\nmedaka docs remove duplicates      # a search\n```\n\n`medaka docs R-UNBOUND` explains an error code, the part in brackets in a message.\n`medaka mcp` is an MCP server with tools to check and test code, find or rename a name,\nand explain which `impl` a call uses. Register it with your client as the command `medaka mcp`.\n\n## What trips people up\n\n- Arguments follow the function with spaces: `max 3 4`. `max(3, 4)` passes one\n  tuple, which is a type error.\n- A lambda is `x => x + 1`, without a `\\` or `fun`.\n- Join strings with `++` or write `\"total: \\{n}\"`. `+` only adds numbers.\n- Not equal is `a /= b`, and the opposite of `ok` is `not ok`.\n- `import json` gives you `Json.parse`, with a capital. `json.parse` is an error.\n- An arm of a `match` is `Some x => x`, with no `|` before it.\n- Lines of a block run in order, and `let` names a result. `do` and `<-` are for\n  steps that return an `Option` or a `Result`.\n\n## Effects\n\nA signature lists the I/O a function may do. `double` does none, and `save` can\nwrite files:\n\n```medaka\ndouble : Int -> Int\ndouble n = n * 2\n\nsave : String -> <FileWrite> Result String Unit\nsave text = writeFile \"out.txt\" text\n```\n\nA `println` inside `double` would be an error. `<IO>`, on `main`, allows all\nI/O except foreign calls, such as calls to C, which need `FFI` as well. For a\nfunction with no signature, `medaka check main.mdk` prints one you can paste in.\n"))))
(DTypeSig false "projectFiles" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "projectFiles" ((PVar "name")) (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/medaka.toml"))) (EApp (EVar "tomlTemplate") (EVar "name"))) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/main.mdk"))) (EVar "mainTemplate")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/.gitignore"))) (EVar "gitignoreTemplate")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/README.md"))) (EApp (EVar "readmeTemplate") (EVar "name"))) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/AGENTS.md"))) (EApp (EVar "agentsTemplate") (EVar "name")))))
(DTypeSig false "fillProject" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "fillProject" ((PVar "dir") (PVar "files")) (EBlock (DoLet false false (PVar "filled") (EApp (EApp (EVar "traverse") (ELam ((PTuple (PVar "path") (PVar "text"))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot write `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "why")))) (ELit (LString ""))))) (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text"))))) (EVar "files"))) (DoExpr (EMatch (EVar "filled") (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "path") PWild)) (EApp (EApp (EVar "bestEffort") (ELit (LString "the files after the one that failed were never made"))) (EApp (EVar "removeFile") (EVar "path"))))) (EVar "files"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a file another program put there keeps the directory"))) (EApp (EVar "removeDir") (EVar "dir")))) (DoExpr (EApp (EVar "Err") (EVar "why")))))))))
(DTypeSig true "newProject" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "newProject" ((PVar "name")) (EIf (EApp (EVar "invalidName") (EVar "name")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka new: invalid project name: \"")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\"; a name is one directory here, with no `/`, `\\` or `\"`"))))) (DoExpr (ELit (LInt 1)))) (EIf (EApp (EVar "fileExists") (EVar "name")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (ELit (LString "medaka new: path already exists: ")) (EVar "name")))) (DoExpr (ELit (LInt 1)))) (EMatch (EApp (EVar "makeDir") (EVar "name")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka new: cannot make the directory `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "name")) (EVar "msg")))) (ELit (LString ""))))) (DoExpr (ELit (LInt 1))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "fillProject") (EVar "name")) (EApp (EVar "projectFiles") (EVar "name"))) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka new: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "; nothing was created"))))) (DoExpr (ELit (LInt 1))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "Created ")) (EVar "name")) (ELit (LString "/"))))) (DoExpr (ELit (LInt 0)))))))))))
(DTypeSig false "newUsageLine" (TyCon "String"))
(DFunDef false "newUsageLine" () (ELit (LString "Usage: medaka new <name>")))
(DTypeSig false "newArgSpec" (TyCon "ArgSpec"))
(DFunDef false "newArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "new"))) (EListLit)))
(DTypeSig true "runNewCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runNewCmd" ((PList (PVar "arg"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "arg") (ELit (LString "--help"))) (EBinOp "==" (EVar "arg") (ELit (LString "-h")))) (EApp (EVar "putStrLn") (EVar "newUsageLine")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "arg")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "arg")) (ELit (LString "-")))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "unknownFlagMessage") (EVar "newArgSpec")) (EVar "arg")))) (DoExpr (EApp (EVar "ePutStrLn") (EVar "newUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))) (EBlock (DoLet false false (PVar "code") (EApp (EVar "newProject") (EVar "arg"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (ELit LUnit) (EApp (EVar "stageExit") (EVar "code"))))))))
(DFunDef false "runNewCmd" ((PVar "args")) (EMatch (EApp (EApp (EVar "filterList") (EApp (EVar "startsWith") (ELit (LString "-")))) (EVar "args")) (arm (PCons (PVar "flagTok") PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "unknownFlagMessage") (EVar "newArgSpec")) (EVar "flagTok")))) (DoExpr (EApp (EVar "ePutStrLn") (EVar "newUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PList) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "newUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "spec" false) (mem "unknownFlagMessage" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DTypeSig false "nameContainsChar" (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "nameContainsChar" ((PVar "c") (PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (EApp (EVar "charToStr") (EVar "c"))) (EVar "name"))))
(DTypeSig false "invalidName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "invalidName" ((PVar "name")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString ""))) (EBinOp "==" (EVar "name") (ELit (LString ".")))) (EBinOp "==" (EVar "name") (ELit (LString "..")))) (EApp (EApp (EVar "nameContainsChar") (ELit (LChar "/"))) (EVar "name"))) (EApp (EApp (EVar "nameContainsChar") (ELit (LChar "\\"))) (EVar "name"))) (EApp (EApp (EVar "nameContainsChar") (ELit (LChar "\""))) (EVar "name"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LChar " "))))) (EApp (EVar "stringToChars") (EVar "name")))))
(DTypeSig false "tomlTemplate" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "tomlTemplate" ((PVar "name")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[package]\nname = \"")) (EVar "name") (ELit (LString "\"\nversion = \"0.1.0\"\nentry = \"main.mdk\"\n")))))
(DTypeSig false "mainTemplate" (TyCon "String"))
(DFunDef false "mainTemplate" () (ELit (LString "main : <IO> Unit\nmain = println \"Hello, Medaka\"\n")))
(DTypeSig false "gitignoreTemplate" (TyCon "String"))
(DFunDef false "gitignoreTemplate" () (ELit (LString "_build/\n.medaka/\n")))
(DTypeSig false "commandLines" (TyCon "String"))
(DFunDef false "commandLines" () (ELit (LString "```sh\nmedaka check             # report every error in the project\nmedaka run main.mdk      # check the program, then run it\nmedaka test              # run the tests, and the examples in comments\nmedaka fmt --write .     # format every file\n```\n")))
(DTypeSig false "readmeTemplate" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "readmeTemplate" ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "# ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\n\nA program in [Medaka](https://medaka-lang.dev).\n\n"))) (EApp (EVar "$core.display") (EVar "commandLines"))) (ELit (LString "\n[AGENTS.md](AGENTS.md) has notes for anyone new to the language: where its\ndocumentation is, and what trips people up.\n"))))
(DTypeSig false "agentsTemplate" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "agentsTemplate" ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "# Working on ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\n\n"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " is written in [Medaka](https://medaka-lang.dev), a typed functional\nlanguage. The program starts at `main` in `main.mdk`.\n\n"))) (EApp (EVar "$core.display") (EVar "commandLines"))) (ELit (LString "\nRun `medaka check` after every edit. The `help:` line under an error often has\nthe corrected code.\n\n## Looking things up\n\nThe documentation is installed with the compiler, so it describes the version\nyou have.\n\n```sh\nmedaka docs one-page               # the language in one page; read it first\nmedaka docs json                   # a library module and what is in it\nmedaka docs list.sortOn            # one function, with examples\nmedaka docs remove duplicates      # a search\n```\n\n`medaka docs R-UNBOUND` explains an error code, the part in brackets in a message.\n`medaka mcp` is an MCP server with tools to check and test code, find or rename a name,\nand explain which `impl` a call uses. Register it with your client as the command `medaka mcp`.\n\n## What trips people up\n\n- Arguments follow the function with spaces: `max 3 4`. `max(3, 4)` passes one\n  tuple, which is a type error.\n- A lambda is `x => x + 1`, without a `\\` or `fun`.\n- Join strings with `++` or write `\"total: \\{n}\"`. `+` only adds numbers.\n- Not equal is `a /= b`, and the opposite of `ok` is `not ok`.\n- `import json` gives you `Json.parse`, with a capital. `json.parse` is an error.\n- An arm of a `match` is `Some x => x`, with no `|` before it.\n- Lines of a block run in order, and `let` names a result. `do` and `<-` are for\n  steps that return an `Option` or a `Result`.\n\n## Effects\n\nA signature lists the I/O a function may do. `double` does none, and `save` can\nwrite files:\n\n```medaka\ndouble : Int -> Int\ndouble n = n * 2\n\nsave : String -> <FileWrite> Result String Unit\nsave text = writeFile \"out.txt\" text\n```\n\nA `println` inside `double` would be an error. `<IO>`, on `main`, allows all\nI/O except foreign calls, such as calls to C, which need `FFI` as well. For a\nfunction with no signature, `medaka check main.mdk` prints one you can paste in.\n"))))
(DTypeSig false "projectFiles" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "projectFiles" ((PVar "name")) (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/medaka.toml"))) (EApp (EVar "tomlTemplate") (EVar "name"))) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/main.mdk"))) (EVar "mainTemplate")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/.gitignore"))) (EVar "gitignoreTemplate")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/README.md"))) (EApp (EVar "readmeTemplate") (EVar "name"))) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/AGENTS.md"))) (EApp (EVar "agentsTemplate") (EVar "name")))))
(DTypeSig false "fillProject" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "fillProject" ((PVar "dir") (PVar "files")) (EBlock (DoLet false false (PVar "filled") (EApp (EApp (EMethodRef "traverse") (ELam ((PTuple (PVar "path") (PVar "text"))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot write `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "why")))) (ELit (LString ""))))) (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text"))))) (EVar "files"))) (DoExpr (EMatch (EVar "filled") (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "path") PWild)) (EApp (EApp (EVar "bestEffort") (ELit (LString "the files after the one that failed were never made"))) (EApp (EVar "removeFile") (EVar "path"))))) (EVar "files"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a file another program put there keeps the directory"))) (EApp (EVar "removeDir") (EVar "dir")))) (DoExpr (EApp (EVar "Err") (EVar "why")))))))))
(DTypeSig true "newProject" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "newProject" ((PVar "name")) (EIf (EApp (EVar "invalidName") (EVar "name")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka new: invalid project name: \"")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\"; a name is one directory here, with no `/`, `\\` or `\"`"))))) (DoExpr (ELit (LInt 1)))) (EIf (EApp (EVar "fileExists") (EVar "name")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (ELit (LString "medaka new: path already exists: ")) (EVar "name")))) (DoExpr (ELit (LInt 1)))) (EMatch (EApp (EVar "makeDir") (EVar "name")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka new: cannot make the directory `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "name")) (EVar "msg")))) (ELit (LString ""))))) (DoExpr (ELit (LInt 1))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "fillProject") (EVar "name")) (EApp (EVar "projectFiles") (EVar "name"))) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka new: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "; nothing was created"))))) (DoExpr (ELit (LInt 1))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "Created ")) (EVar "name")) (ELit (LString "/"))))) (DoExpr (ELit (LInt 0)))))))))))
(DTypeSig false "newUsageLine" (TyCon "String"))
(DFunDef false "newUsageLine" () (ELit (LString "Usage: medaka new <name>")))
(DTypeSig false "newArgSpec" (TyCon "ArgSpec"))
(DFunDef false "newArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "new"))) (EListLit)))
(DTypeSig true "runNewCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runNewCmd" ((PList (PVar "arg"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "arg") (ELit (LString "--help"))) (EBinOp "==" (EVar "arg") (ELit (LString "-h")))) (EApp (EVar "putStrLn") (EVar "newUsageLine")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "arg")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "arg")) (ELit (LString "-")))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "unknownFlagMessage") (EVar "newArgSpec")) (EVar "arg")))) (DoExpr (EApp (EVar "ePutStrLn") (EVar "newUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))) (EBlock (DoLet false false (PVar "code") (EApp (EVar "newProject") (EVar "arg"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (ELit LUnit) (EApp (EVar "stageExit") (EVar "code"))))))))
(DFunDef false "runNewCmd" ((PVar "args")) (EMatch (EApp (EApp (EVar "filterList") (EApp (EVar "startsWith") (ELit (LString "-")))) (EVar "args")) (arm (PCons (PVar "flagTok") PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "unknownFlagMessage") (EVar "newArgSpec")) (EVar "flagTok")))) (DoExpr (EApp (EVar "ePutStrLn") (EVar "newUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PList) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "newUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))
