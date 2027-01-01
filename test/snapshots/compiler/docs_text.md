# META
source_lines=37
stages=DESUGAR,MARK
# SOURCE
{- | An entry of the documentation as Markdown, as `medaka docs` and the agent
   service both print it. -}

import string as Str
import tools.docs_catalog.{DocEntry(..), DocKind(..)}

{- | The whole of an entry. `place` says where it was read from. -}
export
entryText : String -> DocEntry -> String
entryText place e =
  [
      "# \{e.name}",
      option "" (s => "```\n\{s}\n```") e.signature,
      option "" asProse (importLine e),
      e.body,
      "Source: \{place}",
    ]
    |> filter (/= "")
    |> Str.join "\n\n"

asProse : String -> String
asProse line
  | Str.startsWith "import " line = "`\{line}`"
  | otherwise = "In the prelude: no import needed."

{- | What a program writes to use an entry of the standard library. -}
export
importLine : DocEntry -> Option String
importLine e = match e.module_
  None => None
  Some "core" | Some "runtime" => Some "in the prelude: no import needed"
  Some m => match e.kind
    StdlibModule => Some "import \{m}"
    StdlibInstance => Some "import \{m}"
    StdlibType if any (Str.contains "\n  = ") e.signature =>
      Some "import \{m}.{\{e.name}(..)}"
    _ => Some "import \{m}.{\{e.name}}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("tools" "docs_catalog") ((mem "DocEntry" true) (mem "DocKind" true))))
(DTypeSig true "entryText" (TyFun (TyCon "String") (TyFun (TyCon "DocEntry") (TyCon "String"))))
(DFunDef false "entryText" ((PVar "place") (PVar "e")) (EBinOp "|>" (EBinOp "|>" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "# ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "name"))) (ELit (LString ""))) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "```\n")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "\n```"))))) (EFieldAccess (EVar "e") "signature")) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "asProse")) (EApp (EVar "importLine") (EVar "e"))) (EFieldAccess (EVar "e") "body") (EBinOp "++" (EBinOp "++" (ELit (LString "Source: ")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString "")))) (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "")))))) (EApp (EVar "Str.join") (ELit (LString "\n\n")))))
(DTypeSig false "asProse" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "asProse" ((PVar "line")) (EIf (EApp (EApp (EVar "Str.startsWith") (ELit (LString "import "))) (EVar "line")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "`"))) (EIf (EVar "otherwise") (ELit (LString "In the prelude: no import needed.")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "importLine" (TyFun (TyCon "DocEntry") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "importLine" ((PVar "e")) (EMatch (EFieldAccess (EVar "e") "module_") (arm (PCon "None") () (EVar "None")) (arm (POr (PCon "Some" (PLit (LString "core"))) (PCon "Some" (PLit (LString "runtime")))) () (EApp (EVar "Some") (ELit (LString "in the prelude: no import needed")))) (arm (PCon "Some" (PVar "m")) () (EMatch (EFieldAccess (EVar "e") "kind") (arm (PCon "StdlibModule") () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "StdlibInstance") () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "StdlibType") ((GBool (EApp (EApp (EVar "any") (EApp (EVar "Str.contains") (ELit (LString "\n  = ")))) (EFieldAccess (EVar "e") "signature")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "name"))) (ELit (LString "(..)}"))))) (arm PWild () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "name"))) (ELit (LString "}")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("tools" "docs_catalog") ((mem "DocEntry" true) (mem "DocKind" true))))
(DTypeSig true "entryText" (TyFun (TyCon "String") (TyFun (TyCon "DocEntry") (TyCon "String"))))
(DFunDef false "entryText" ((PVar "place") (PVar "e")) (EBinOp "|>" (EBinOp "|>" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "# ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "name"))) (ELit (LString ""))) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "```\n")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "\n```"))))) (EFieldAccess (EVar "e") "signature")) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "asProse")) (EApp (EVar "importLine") (EVar "e"))) (EFieldAccess (EVar "e") "body") (EBinOp "++" (EBinOp "++" (ELit (LString "Source: ")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString "")))) (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "")))))) (EApp (EVar "Str.join") (ELit (LString "\n\n")))))
(DTypeSig false "asProse" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "asProse" ((PVar "line")) (EIf (EApp (EApp (EVar "Str.startsWith") (ELit (LString "import "))) (EVar "line")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "`"))) (EIf (EVar "otherwise") (ELit (LString "In the prelude: no import needed.")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "importLine" (TyFun (TyCon "DocEntry") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "importLine" ((PVar "e")) (EMatch (EFieldAccess (EVar "e") "module_") (arm (PCon "None") () (EVar "None")) (arm (POr (PCon "Some" (PLit (LString "core"))) (PCon "Some" (PLit (LString "runtime")))) () (EApp (EVar "Some") (ELit (LString "in the prelude: no import needed")))) (arm (PCon "Some" (PVar "m")) () (EMatch (EFieldAccess (EVar "e") "kind") (arm (PCon "StdlibModule") () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "StdlibInstance") () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "StdlibType") ((GBool (EApp (EApp (EDictApp "any") (EApp (EVar "Str.contains") (ELit (LString "\n  = ")))) (EFieldAccess (EVar "e") "signature")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "name"))) (ELit (LString "(..)}"))))) (arm PWild () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "name"))) (ELit (LString "}")))))))))
