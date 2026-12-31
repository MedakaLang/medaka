# META
source_lines=76
stages=DESUGAR,MARK
# SOURCE
-- How a module id and a file's path spell each other below a root: `a.b` is
-- `a/b.mdk`.  These are the spellings alone; which file an import reads is
-- `driver.import_spelling`'s answer, and which id a file has `driver.module_mint`'s.

import support.path.{stripMdk}
import frontend.ast.{Decl(..), UsePath(..)}
import frontend.parser.{
  parseResult,
}
import string as Str
import support.util.{
  startsWith,
  joinDot,
}

export
joinSlash : List String -> String
joinSlash xs = Str.join "/" xs

export
slashToDot : String -> String
slashToDot s = joinDot (Str.split "/" s)

-- The file of the module [modId] under [root], whether or not it is there: a
-- dotted id is a nested path.  Another module asks `moduleFileOf` instead.
export
fileOfModuleId : String -> String -> String
fileOfModuleId root modId =
  stringConcat [root, "/", joinSlash (Str.split "." modId), ".mdk"]

-- [path] below the first of the roots that holds it, or [path] itself.
export
relUnderRoots : List String -> String -> String
relUnderRoots [] path = path
relUnderRoots (r :: rs) path =
  let pre = stringConcat [r, "/"]
  if startsWith pre path then
    Str.drop (stringLength pre) path
  else
    relUnderRoots rs path

-- The dotted spelling of `path` below the first root containing it: the
-- entry's spelling when it must be resolved like an import (`walkFromEntry`).
-- Lossy, so it is never a module's key; another module asks `canonicalPathId`.
export
moduleIdOfPath : List String -> String -> String
moduleIdOfPath roots path =
  let rel = relUnderRoots roots path
  slashToDot (optionOr rel (Str.stripSuffix ".mdk" rel))

export
splitDot : String -> List String
splitDot s = Str.split "." s

-- `cPath` below the canonical root `cRoot` as segments, `.mdk` dropped: the
-- segments `moduleIdOfPath [cRoot] cPath` joins with dots.
export
segmentsUnder : String -> String -> List String
segmentsUnder cRoot cPath = segmentsBelow [cRoot] cPath

-- `path` below the first of `roots` containing it as segments, `.mdk` dropped.
export
segmentsBelow : List String -> String -> List String
segmentsBelow roots path = relUnderRoots roots path |> stripMdk |> Str.split "/"

-- `seg` written alone as an import's module path parses back as that one
-- segment.
export
isImportSegment : String -> Bool
isImportSegment seg = match parseResult "import \{seg} as M"
  Ok [DUse _ (UseAlias [written] _) _] => written == seg
  _ => False

export
underDir : String -> String -> Bool
underDir dir path = startsWith "\{dir}/" path
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "stripMdk" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "UsePath" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false) (mem "joinDot" false))))
(DTypeSig true "joinSlash" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinSlash" ((PVar "xs")) (EApp (EApp (EVar "Str.join") (ELit (LString "/"))) (EVar "xs")))
(DTypeSig true "slashToDot" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "slashToDot" ((PVar "s")) (EApp (EVar "joinDot") (EApp (EApp (EVar "Str.split") (ELit (LString "/"))) (EVar "s"))))
(DTypeSig true "fileOfModuleId" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fileOfModuleId" ((PVar "root") (PVar "modId")) (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/")) (EApp (EVar "joinSlash") (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "modId"))) (ELit (LString ".mdk")))))
(DTypeSig true "relUnderRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relUnderRoots" ((PList) (PVar "path")) (EVar "path"))
(DFunDef false "relUnderRoots" ((PCons (PVar "r") (PVar "rs")) (PVar "path")) (EBlock (DoLet false false (PVar "pre") (EApp (EVar "stringConcat") (EListLit (EVar "r") (ELit (LString "/"))))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "pre")) (EVar "path")) (EApp (EApp (EVar "Str.drop") (EApp (EVar "stringLength") (EVar "pre"))) (EVar "path")) (EApp (EApp (EVar "relUnderRoots") (EVar "rs")) (EVar "path"))))))
(DTypeSig true "moduleIdOfPath" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "moduleIdOfPath" ((PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "rel") (EApp (EApp (EVar "relUnderRoots") (EVar "roots")) (EVar "path"))) (DoExpr (EApp (EVar "slashToDot") (EApp (EApp (EVar "optionOr") (EVar "rel")) (EApp (EApp (EVar "Str.stripSuffix") (ELit (LString ".mdk"))) (EVar "rel")))))))
(DTypeSig true "splitDot" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "splitDot" ((PVar "s")) (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "s")))
(DTypeSig true "segmentsUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "segmentsUnder" ((PVar "cRoot") (PVar "cPath")) (EApp (EApp (EVar "segmentsBelow") (EListLit (EVar "cRoot"))) (EVar "cPath")))
(DTypeSig true "segmentsBelow" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "segmentsBelow" ((PVar "roots") (PVar "path")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "relUnderRoots") (EVar "roots")) (EVar "path")) (EVar "stripMdk")) (EApp (EVar "Str.split") (ELit (LString "/")))))
(DTypeSig true "isImportSegment" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isImportSegment" ((PVar "seg")) (EMatch (EApp (EVar "parseResult") (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString " as M")))) (arm (PCon "Ok" (PList (PCon "DUse" PWild (PCon "UseAlias" (PList (PVar "written")) PWild) PWild))) () (EBinOp "==" (EVar "written") (EVar "seg"))) (arm PWild () (EVar "False"))))
(DTypeSig true "underDir" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "underDir" ((PVar "dir") (PVar "path")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (EVar "path")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "stripMdk" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "UsePath" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false) (mem "joinDot" false))))
(DTypeSig true "joinSlash" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinSlash" ((PVar "xs")) (EApp (EApp (EVar "Str.join") (ELit (LString "/"))) (EVar "xs")))
(DTypeSig true "slashToDot" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "slashToDot" ((PVar "s")) (EApp (EVar "joinDot") (EApp (EApp (EVar "Str.split") (ELit (LString "/"))) (EVar "s"))))
(DTypeSig true "fileOfModuleId" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fileOfModuleId" ((PVar "root") (PVar "modId")) (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/")) (EApp (EVar "joinSlash") (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "modId"))) (ELit (LString ".mdk")))))
(DTypeSig true "relUnderRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relUnderRoots" ((PList) (PVar "path")) (EVar "path"))
(DFunDef false "relUnderRoots" ((PCons (PVar "r") (PVar "rs")) (PVar "path")) (EBlock (DoLet false false (PVar "pre") (EApp (EVar "stringConcat") (EListLit (EVar "r") (ELit (LString "/"))))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "pre")) (EVar "path")) (EApp (EApp (EVar "Str.drop") (EApp (EVar "stringLength") (EVar "pre"))) (EVar "path")) (EApp (EApp (EVar "relUnderRoots") (EVar "rs")) (EVar "path"))))))
(DTypeSig true "moduleIdOfPath" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "moduleIdOfPath" ((PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "rel") (EApp (EApp (EVar "relUnderRoots") (EVar "roots")) (EVar "path"))) (DoExpr (EApp (EVar "slashToDot") (EApp (EApp (EVar "optionOr") (EVar "rel")) (EApp (EApp (EVar "Str.stripSuffix") (ELit (LString ".mdk"))) (EVar "rel")))))))
(DTypeSig true "splitDot" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "splitDot" ((PVar "s")) (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "s")))
(DTypeSig true "segmentsUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "segmentsUnder" ((PVar "cRoot") (PVar "cPath")) (EApp (EApp (EVar "segmentsBelow") (EListLit (EVar "cRoot"))) (EVar "cPath")))
(DTypeSig true "segmentsBelow" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "segmentsBelow" ((PVar "roots") (PVar "path")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "relUnderRoots") (EVar "roots")) (EVar "path")) (EVar "stripMdk")) (EApp (EVar "Str.split") (ELit (LString "/")))))
(DTypeSig true "isImportSegment" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isImportSegment" ((PVar "seg")) (EMatch (EApp (EVar "parseResult") (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString " as M")))) (arm (PCon "Ok" (PList (PCon "DUse" PWild (PCon "UseAlias" (PList (PVar "written")) PWild) PWild))) () (EBinOp "==" (EVar "written") (EVar "seg"))) (arm PWild () (EVar "False"))))
(DTypeSig true "underDir" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "underDir" ((PVar "dir") (PVar "path")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (EVar "path")))
