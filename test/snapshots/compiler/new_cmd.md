# META
source_lines=69
stages=DESUGAR,MARK
# SOURCE
-- Implementation of `medaka new <name>`.
--
-- Usage (from new_main.mdk):
--   newProject name  ->  exit code Int

-- True if the name contains character c.
import support.cli_targets.{hostText}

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

-- Write a file; panic on unexpected error (directory was just created).
writeProjectFile : String -> String -> <IO> Unit
writeProjectFile path contents = match writeFile path contents
  Ok _ => ()
  Err msg => panic ("medaka new: writeFile failed: " ++ hostText msg)

-- Scaffold the project.  Returns the exit code.
export
newProject : String -> <IO> Int
newProject name =
  if invalidName name then
    ePutStrLn ("medaka new: invalid project name: \"" ++ name ++ "\"")
    2
  else if fileExists name then
    ePutStrLn ("medaka new: path already exists: " ++ name)
    1
  else match makeDir name
    Err msg =>
      ePutStrLn ("medaka new: mkdir failed: " ++ hostText msg)
      1
    Ok _ =>
      writeProjectFile (name ++ "/medaka.toml") (tomlTemplate name)
      writeProjectFile (name ++ "/main.mdk") mainTemplate
      writeProjectFile (name ++ "/.gitignore") gitignoreTemplate
      writeProjectFile (name ++ "/README.md") (readmeTemplate name)
      putStrLn ("Created " ++ name ++ "/")
      0
# DESUGAR
(DUse false (UseGroup ("support" "cli_targets") ((mem "hostText" false))))
(DTypeSig false "nameContainsChar" (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "nameContainsChar" ((PVar "c") (PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (EApp (EVar "charToStr") (EVar "c"))) (EVar "name"))))
(DTypeSig false "invalidName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "invalidName" ((PVar "name")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString ""))) (EBinOp "==" (EVar "name") (ELit (LString ".")))) (EBinOp "==" (EVar "name") (ELit (LString "..")))) (EApp (EApp (EVar "nameContainsChar") (ELit (LChar "/"))) (EVar "name"))) (EApp (EApp (EVar "nameContainsChar") (ELit (LChar "\\"))) (EVar "name"))))
(DTypeSig false "tomlTemplate" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "tomlTemplate" ((PVar "name")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[package]\nname = \"")) (EVar "name") (ELit (LString "\"\nversion = \"0.1.0\"\nentry = \"main.mdk\"\n")))))
(DTypeSig false "mainTemplate" (TyCon "String"))
(DFunDef false "mainTemplate" () (ELit (LString "main : <IO> Unit\nmain = println \"Hello, Medaka\"\n")))
(DTypeSig false "gitignoreTemplate" (TyCon "String"))
(DFunDef false "gitignoreTemplate" () (ELit (LString "_build/\n.medaka/\n")))
(DTypeSig false "readmeTemplate" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "readmeTemplate" ((PVar "name")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "# ")) (EVar "name") (ELit (LString "\n\nA new Medaka project.\n")))))
(DTypeSig false "writeProjectFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "writeProjectFile" ((PVar "path") (PVar "contents")) (EMatch (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "contents")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "medaka new: writeFile failed: ")) (EApp (EVar "hostText") (EVar "msg")))))))
(DTypeSig true "newProject" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "newProject" ((PVar "name")) (EIf (EApp (EVar "invalidName") (EVar "name")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka new: invalid project name: \"")) (EVar "name")) (ELit (LString "\""))))) (DoExpr (ELit (LInt 2)))) (EIf (EApp (EVar "fileExists") (EVar "name")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (ELit (LString "medaka new: path already exists: ")) (EVar "name")))) (DoExpr (ELit (LInt 1)))) (EMatch (EApp (EVar "makeDir") (EVar "name")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (ELit (LString "medaka new: mkdir failed: ")) (EApp (EVar "hostText") (EVar "msg"))))) (DoExpr (ELit (LInt 1))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "writeProjectFile") (EBinOp "++" (EVar "name") (ELit (LString "/medaka.toml")))) (EApp (EVar "tomlTemplate") (EVar "name")))) (DoExpr (EApp (EApp (EVar "writeProjectFile") (EBinOp "++" (EVar "name") (ELit (LString "/main.mdk")))) (EVar "mainTemplate"))) (DoExpr (EApp (EApp (EVar "writeProjectFile") (EBinOp "++" (EVar "name") (ELit (LString "/.gitignore")))) (EVar "gitignoreTemplate"))) (DoExpr (EApp (EApp (EVar "writeProjectFile") (EBinOp "++" (EVar "name") (ELit (LString "/README.md")))) (EApp (EVar "readmeTemplate") (EVar "name")))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "Created ")) (EVar "name")) (ELit (LString "/"))))) (DoExpr (ELit (LInt 0)))))))))
# MARK
(DUse false (UseGroup ("support" "cli_targets") ((mem "hostText" false))))
(DTypeSig false "nameContainsChar" (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "nameContainsChar" ((PVar "c") (PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (EApp (EVar "charToStr") (EVar "c"))) (EVar "name"))))
(DTypeSig false "invalidName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "invalidName" ((PVar "name")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString ""))) (EBinOp "==" (EVar "name") (ELit (LString ".")))) (EBinOp "==" (EVar "name") (ELit (LString "..")))) (EApp (EApp (EVar "nameContainsChar") (ELit (LChar "/"))) (EVar "name"))) (EApp (EApp (EVar "nameContainsChar") (ELit (LChar "\\"))) (EVar "name"))))
(DTypeSig false "tomlTemplate" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "tomlTemplate" ((PVar "name")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[package]\nname = \"")) (EVar "name") (ELit (LString "\"\nversion = \"0.1.0\"\nentry = \"main.mdk\"\n")))))
(DTypeSig false "mainTemplate" (TyCon "String"))
(DFunDef false "mainTemplate" () (ELit (LString "main : <IO> Unit\nmain = println \"Hello, Medaka\"\n")))
(DTypeSig false "gitignoreTemplate" (TyCon "String"))
(DFunDef false "gitignoreTemplate" () (ELit (LString "_build/\n.medaka/\n")))
(DTypeSig false "readmeTemplate" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "readmeTemplate" ((PVar "name")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "# ")) (EVar "name") (ELit (LString "\n\nA new Medaka project.\n")))))
(DTypeSig false "writeProjectFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "writeProjectFile" ((PVar "path") (PVar "contents")) (EMatch (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "contents")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "medaka new: writeFile failed: ")) (EApp (EVar "hostText") (EVar "msg")))))))
(DTypeSig true "newProject" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "newProject" ((PVar "name")) (EIf (EApp (EVar "invalidName") (EVar "name")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka new: invalid project name: \"")) (EVar "name")) (ELit (LString "\""))))) (DoExpr (ELit (LInt 2)))) (EIf (EApp (EVar "fileExists") (EVar "name")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (ELit (LString "medaka new: path already exists: ")) (EVar "name")))) (DoExpr (ELit (LInt 1)))) (EMatch (EApp (EVar "makeDir") (EVar "name")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (ELit (LString "medaka new: mkdir failed: ")) (EApp (EVar "hostText") (EVar "msg"))))) (DoExpr (ELit (LInt 1))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "writeProjectFile") (EBinOp "++" (EVar "name") (ELit (LString "/medaka.toml")))) (EApp (EVar "tomlTemplate") (EVar "name")))) (DoExpr (EApp (EApp (EVar "writeProjectFile") (EBinOp "++" (EVar "name") (ELit (LString "/main.mdk")))) (EVar "mainTemplate"))) (DoExpr (EApp (EApp (EVar "writeProjectFile") (EBinOp "++" (EVar "name") (ELit (LString "/.gitignore")))) (EVar "gitignoreTemplate"))) (DoExpr (EApp (EApp (EVar "writeProjectFile") (EBinOp "++" (EVar "name") (ELit (LString "/README.md")))) (EApp (EVar "readmeTemplate") (EVar "name")))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "Created ")) (EVar "name")) (ELit (LString "/"))))) (DoExpr (ELit (LInt 0)))))))))
