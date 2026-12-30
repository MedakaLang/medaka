# META
source_lines=60
stages=DESUGAR,MARK
# SOURCE
-- What every `medaka gate` subcommand shares: how it finds and reads the registry, how it
-- words a bad argument, and the one place it prints its answer and exits.

import support.path.{hostText, joinPath}
import driver.install_root.{installedRoot}
import args.{ArgSpec, missingValueMessage}
import tools.gate_registry.{Selector, parseSelector}
import string.{trimAscii}

-- [msg], with the library's sentence for a flag with no value replaced by the
-- subcommand's own, which [custom] gives for each flag of [sp].
export
missingValueOverride : ArgSpec -> List (String, String) -> String -> String
missingValueOverride sp custom msg = go custom
  where
    go [] = msg
    go ((flg, own) :: rest) =
      if msg == missingValueMessage sp flg then own else go rest

export
parseSelectors : List String -> Result String (List Selector)
parseSelectors tokens = traverse parseSelector tokens

-- `test/gates.toml` of the installed tree, unless `--registry` names another.
export
registryPath : Option String -> <IO> String
registryPath (Some p) = p
registryPath None = joinPath (joinPath (installedRoot ()) "test") "gates.toml"

-- The text of the registry at [path], or what [verb] says when it cannot be read.
export
readRegistry : String -> String -> <IO> Result String String
readRegistry verb path =
  mapErr
    (m => "medaka gate \{verb}: cannot read registry: \{hostText m}")
    (readFile path)

-- The error [r] holds, said by [verb].
export
saidBy : String -> Result String a -> Result String a
saidBy verb r = mapErr (m => "medaka gate \{verb}: \{m}") r

-- Prints a subcommand's answer, or its error and exits 1.  A subcommand builds
-- its answer as a `Result` and prints it here alone, so no error is printed
-- without the exit code, or the reverse.
export
emit : Result String String -> <IO> Unit
emit (Err msg) =
  ePutStrLn msg
  exit 1
emit (Ok out) = putStr out

-- [names] as the lines of a message, indented by two.
export
indentedNames : List String -> List String
indentedNames names = map (n => "  \{n}") names

export
nonBlank : String -> Bool
nonBlank s = trimAscii s /= ""
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "joinPath" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "missingValueMessage" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Selector" false) (mem "parseSelector" false))))
(DUse false (UseGroup ("string") ((mem "trimAscii" false))))
(DTypeSig true "missingValueOverride" (TyFun (TyCon "ArgSpec") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "missingValueOverride" ((PVar "sp") (PVar "custom") (PVar "msg")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "msg")) (clause ((PCons (PTuple (PVar "flg") (PVar "own")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "msg") (EApp (EApp (EVar "missingValueMessage") (EVar "sp")) (EVar "flg"))) (EVar "own") (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "custom"))))
(DTypeSig true "parseSelectors" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Selector")))))
(DFunDef false "parseSelectors" ((PVar "tokens")) (EApp (EApp (EVar "traverse") (EVar "parseSelector")) (EVar "tokens")))
(DTypeSig true "registryPath" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "registryPath" ((PCon "Some" (PVar "p"))) (EVar "p"))
(DFunDef false "registryPath" ((PCon "None")) (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EApp (EVar "installedRoot") (ELit LUnit))) (ELit (LString "test")))) (ELit (LString "gates.toml"))))
(DTypeSig true "readRegistry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "readRegistry" ((PVar "verb") (PVar "path")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString ": cannot read registry: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "m")))) (ELit (LString ""))))) (EApp (EVar "readFile") (EVar "path"))))
(DTypeSig true "saidBy" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")))))
(DFunDef false "saidBy" ((PVar "verb") (PVar "r")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (EVar "r")))
(DTypeSig true "emit" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "emit" ((PCon "Err" (PVar "msg"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (EApp (EVar "exit") (ELit (LInt 1))))))
(DFunDef false "emit" ((PCon "Ok" (PVar "out"))) (EApp (EVar "putStr") (EVar "out")))
(DTypeSig true "indentedNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "indentedNames" ((PVar "names")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))) (EVar "names")))
(DTypeSig true "nonBlank" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "nonBlank" ((PVar "s")) (EBinOp "/=" (EApp (EVar "trimAscii") (EVar "s")) (ELit (LString ""))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "joinPath" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "missingValueMessage" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Selector" false) (mem "parseSelector" false))))
(DUse false (UseGroup ("string") ((mem "trimAscii" false))))
(DTypeSig true "missingValueOverride" (TyFun (TyCon "ArgSpec") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "missingValueOverride" ((PVar "sp") (PVar "custom") (PVar "msg")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "msg")) (clause ((PCons (PTuple (PVar "flg") (PVar "own")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "msg") (EApp (EApp (EVar "missingValueMessage") (EVar "sp")) (EVar "flg"))) (EVar "own") (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "custom"))))
(DTypeSig true "parseSelectors" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Selector")))))
(DFunDef false "parseSelectors" ((PVar "tokens")) (EApp (EApp (EMethodRef "traverse") (EVar "parseSelector")) (EVar "tokens")))
(DTypeSig true "registryPath" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "registryPath" ((PCon "Some" (PVar "p"))) (EVar "p"))
(DFunDef false "registryPath" ((PCon "None")) (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EApp (EVar "installedRoot") (ELit LUnit))) (ELit (LString "test")))) (ELit (LString "gates.toml"))))
(DTypeSig true "readRegistry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "readRegistry" ((PVar "verb") (PVar "path")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString ": cannot read registry: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "m")))) (ELit (LString ""))))) (EApp (EVar "readFile") (EVar "path"))))
(DTypeSig true "saidBy" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")))))
(DFunDef false "saidBy" ((PVar "verb") (PVar "r")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (EVar "r")))
(DTypeSig true "emit" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "emit" ((PCon "Err" (PVar "msg"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (EApp (EVar "exit") (ELit (LInt 1))))))
(DFunDef false "emit" ((PCon "Ok" (PVar "out"))) (EApp (EVar "putStr") (EVar "out")))
(DTypeSig true "indentedNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "indentedNames" ((PVar "names")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))) (EVar "names")))
(DTypeSig true "nonBlank" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "nonBlank" ((PVar "s")) (EBinOp "/=" (EApp (EVar "trimAscii") (EVar "s")) (ELit (LString ""))))
