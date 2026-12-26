# META
source_lines=142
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

readmeTemplate : String -> String
readmeTemplate name = stringConcat ["# ", name, "\n\nA new Medaka project.\n"]

-- The files of the project [name], in the directory of that name.
projectFiles : String -> List (String, String)
projectFiles name = [
  ("\{name}/medaka.toml", tomlTemplate name),
  ("\{name}/main.mdk", mainTemplate),
  ("\{name}/.gitignore", gitignoreTemplate),
  ("\{name}/README.md", readmeTemplate name),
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
(DTypeSig false "readmeTemplate" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "readmeTemplate" ((PVar "name")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "# ")) (EVar "name") (ELit (LString "\n\nA new Medaka project.\n")))))
(DTypeSig false "projectFiles" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "projectFiles" ((PVar "name")) (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/medaka.toml"))) (EApp (EVar "tomlTemplate") (EVar "name"))) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/main.mdk"))) (EVar "mainTemplate")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/.gitignore"))) (EVar "gitignoreTemplate")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/README.md"))) (EApp (EVar "readmeTemplate") (EVar "name")))))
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
(DTypeSig false "readmeTemplate" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "readmeTemplate" ((PVar "name")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "# ")) (EVar "name") (ELit (LString "\n\nA new Medaka project.\n")))))
(DTypeSig false "projectFiles" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "projectFiles" ((PVar "name")) (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/medaka.toml"))) (EApp (EVar "tomlTemplate") (EVar "name"))) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/main.mdk"))) (EVar "mainTemplate")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/.gitignore"))) (EVar "gitignoreTemplate")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/README.md"))) (EApp (EVar "readmeTemplate") (EVar "name")))))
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
