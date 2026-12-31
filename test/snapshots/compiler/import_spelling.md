# META
source_lines=91
stages=DESUGAR,MARK
# SOURCE
-- The file an import reads, and the import that reaches a file, for a caller outside
-- a load.

import support.path.{canonicalOrSelf}
import driver.package_graph.{ImportTarget(..), declaredContext, resolveImport}
import list.{last}
import support.util.{
  joinDot,
}

import driver.module_path.{
  fileOfModuleId, segmentsUnder, isImportSegment, underDir
}

-- The file an `import` spelled `spelling` reads in a load with `deps` and the
-- search `roots`: a declared dependency's module when its first segment is a
-- declared name, else the first root holding it (`resolveImport`).  This is how a
-- module outside the loader turns a module name into a file.
export
moduleFileOf : List (String, String) ->
  List String ->
  String ->
  <IO> Option String
moduleFileOf deps roots spelling =
  match resolveImport (declaredContext deps roots) spelling
    Found file _ => Some file
    _ => None

-- Whether an `import` spelled [mid], the id of a module of the stdlib, reads that
-- module in a load over the search [roots], whose last is the stdlib: a project's
-- own file of the spelling is read before it.  No dependency has such a name.
export
readsStdlib : List String -> String -> <IO> Bool
readsStdlib roots mid = match last roots
  Some stdlibDir =>
    map canonicalOrSelf (moduleFileOf [] roots mid)
      == Some (canonicalOrSelf (fileOfModuleId stdlibDir mid))
  None => False

-- The spelling an `import` in a load with `deps` and the search `roots` reaches
-- the file at `path` by: the first of its paths below a dependency's root
-- (prefixed by the dependency's name), then below a search root, written with
-- dots, whose segments are each one import identifier and which
-- `moduleFileOf` resolves back to that file, compared by realpath.  `Err`
-- says why there is none.  This is how a module outside the loader turns a
-- file into an import it can write.
export
importSpellingOf : List (String, String) ->
  List String ->
  String ->
  <IO> Result String String
importSpellingOf deps roots path =
  let cPath = canonicalOrSelf path
  let paths =
    flatMap (depSpelling cPath) deps ++ flatMap (rootSpelling cPath) roots
  match paths
    [] => Err "no search root holds it"
    first :: _ => match filter (all isImportSegment) paths
      [] =>
        let bad = optionOr "" (find (seg => not (isImportSegment seg)) first)
        Err
          "no import can write its path below a search root, because `\{bad}` is not one identifier"
      written@(shown :: _) =>
        match find (readsFile deps roots cPath) (map joinDot written)
          Some spelling => Ok spelling
          None => Err (readsOther deps roots (joinDot shown))

-- Why the import spelled `spelling` does not reach the file it spells.
readsOther : List (String, String) -> List String -> String -> <IO> String
readsOther deps roots spelling = match moduleFileOf deps roots spelling
  Some file =>
    "the import `\{spelling}` reads `\{canonicalOrSelf file}` instead"
  None => "the import `\{spelling}` reads no module"

depSpelling : String -> (String, String) -> <IO> List (List String)
depSpelling cPath (name, root) =
  let cRoot = canonicalOrSelf root
  if underDir cRoot cPath then [name :: segmentsUnder cRoot cPath] else []

rootSpelling : String -> String -> <IO> List (List String)
rootSpelling cPath root =
  let cRoot = canonicalOrSelf root
  if underDir cRoot cPath then [segmentsUnder cRoot cPath] else []

readsFile : List (String, String) ->
  List String ->
  String ->
  String ->
  <IO> Bool
readsFile deps roots cPath spelling =
  map canonicalOrSelf (moduleFileOf deps roots spelling) == Some cPath
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "ImportTarget" true) (mem "declaredContext" false) (mem "resolveImport" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinDot" false))))
(DUse false (UseGroup ("driver" "module_path") ((mem "fileOfModuleId" false) (mem "segmentsUnder" false) (mem "isImportSegment" false) (mem "underDir" false))))
(DTypeSig true "moduleFileOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "moduleFileOf" ((PVar "deps") (PVar "roots") (PVar "spelling")) (EMatch (EApp (EApp (EVar "resolveImport") (EApp (EApp (EVar "declaredContext") (EVar "deps")) (EVar "roots"))) (EVar "spelling")) (arm (PCon "Found" (PVar "file") PWild) () (EApp (EVar "Some") (EVar "file"))) (arm PWild () (EVar "None"))))
(DTypeSig true "readsStdlib" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "readsStdlib" ((PVar "roots") (PVar "mid")) (EMatch (EApp (EVar "last") (EVar "roots")) (arm (PCon "Some" (PVar "stdlibDir")) () (EBinOp "==" (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EApp (EApp (EApp (EVar "moduleFileOf") (EListLit)) (EVar "roots")) (EVar "mid"))) (EApp (EVar "Some") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "fileOfModuleId") (EVar "stdlibDir")) (EVar "mid")))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "importSpellingOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "importSpellingOf" ((PVar "deps") (PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "cPath") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoLet false false (PVar "paths") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "depSpelling") (EVar "cPath"))) (EVar "deps")) (EApp (EApp (EVar "flatMap") (EApp (EVar "rootSpelling") (EVar "cPath"))) (EVar "roots")))) (DoExpr (EMatch (EVar "paths") (arm (PList) () (EApp (EVar "Err") (ELit (LString "no search root holds it")))) (arm (PCons (PVar "first") PWild) () (EMatch (EApp (EApp (EVar "filter") (EApp (EVar "all") (EVar "isImportSegment"))) (EVar "paths")) (arm (PList) () (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "find") (ELam ((PVar "seg")) (EApp (EVar "not") (EApp (EVar "isImportSegment") (EVar "seg"))))) (EVar "first")))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "no import can write its path below a search root, because `")) (EApp (EVar "$core.display") (EVar "bad"))) (ELit (LString "` is not one identifier"))))))) (arm (PAs "written" (PCons (PVar "shown") PWild)) () (EMatch (EApp (EApp (EVar "find") (EApp (EApp (EApp (EVar "readsFile") (EVar "deps")) (EVar "roots")) (EVar "cPath"))) (EApp (EApp (EVar "map") (EVar "joinDot")) (EVar "written"))) (arm (PCon "Some" (PVar "spelling")) () (EApp (EVar "Ok") (EVar "spelling"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "readsOther") (EVar "deps")) (EVar "roots")) (EApp (EVar "joinDot") (EVar "shown")))))))))))))
(DTypeSig false "readsOther" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "readsOther" ((PVar "deps") (PVar "roots") (PVar "spelling")) (EMatch (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EVar "roots")) (EVar "spelling")) (arm (PCon "Some" (PVar "file")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the import `")) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString "` reads `"))) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "file")))) (ELit (LString "` instead")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "the import `")) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString "` reads no module"))))))
(DTypeSig false "depSpelling" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "depSpelling" ((PVar "cPath") (PTuple (PVar "name") (PVar "root"))) (EBlock (DoLet false false (PVar "cRoot") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EIf (EApp (EApp (EVar "underDir") (EVar "cRoot")) (EVar "cPath")) (EListLit (EBinOp "::" (EVar "name") (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "cPath")))) (EListLit)))))
(DTypeSig false "rootSpelling" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "rootSpelling" ((PVar "cPath") (PVar "root")) (EBlock (DoLet false false (PVar "cRoot") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EIf (EApp (EApp (EVar "underDir") (EVar "cRoot")) (EVar "cPath")) (EListLit (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "cPath"))) (EListLit)))))
(DTypeSig false "readsFile" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "readsFile" ((PVar "deps") (PVar "roots") (PVar "cPath") (PVar "spelling")) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EVar "roots")) (EVar "spelling"))) (EApp (EVar "Some") (EVar "cPath"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "ImportTarget" true) (mem "declaredContext" false) (mem "resolveImport" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinDot" false))))
(DUse false (UseGroup ("driver" "module_path") ((mem "fileOfModuleId" false) (mem "segmentsUnder" false) (mem "isImportSegment" false) (mem "underDir" false))))
(DTypeSig true "moduleFileOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "moduleFileOf" ((PVar "deps") (PVar "roots") (PVar "spelling")) (EMatch (EApp (EApp (EVar "resolveImport") (EApp (EApp (EVar "declaredContext") (EVar "deps")) (EVar "roots"))) (EVar "spelling")) (arm (PCon "Found" (PVar "file") PWild) () (EApp (EVar "Some") (EVar "file"))) (arm PWild () (EVar "None"))))
(DTypeSig true "readsStdlib" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "readsStdlib" ((PVar "roots") (PVar "mid")) (EMatch (EApp (EVar "last") (EVar "roots")) (arm (PCon "Some" (PVar "stdlibDir")) () (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EApp (EApp (EApp (EVar "moduleFileOf") (EListLit)) (EVar "roots")) (EVar "mid"))) (EApp (EVar "Some") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "fileOfModuleId") (EVar "stdlibDir")) (EVar "mid")))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "importSpellingOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "importSpellingOf" ((PVar "deps") (PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "cPath") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoLet false false (PVar "paths") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "depSpelling") (EVar "cPath"))) (EVar "deps")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "rootSpelling") (EVar "cPath"))) (EVar "roots")))) (DoExpr (EMatch (EVar "paths") (arm (PList) () (EApp (EVar "Err") (ELit (LString "no search root holds it")))) (arm (PCons (PVar "first") PWild) () (EMatch (EApp (EApp (EMethodRef "filter") (EApp (EDictApp "all") (EVar "isImportSegment"))) (EVar "paths")) (arm (PList) () (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EDictApp "find") (ELam ((PVar "seg")) (EApp (EVar "not") (EApp (EVar "isImportSegment") (EVar "seg"))))) (EVar "first")))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "no import can write its path below a search root, because `")) (EApp (EVar "$core.display") (EVar "bad"))) (ELit (LString "` is not one identifier"))))))) (arm (PAs "written" (PCons (PVar "shown") PWild)) () (EMatch (EApp (EApp (EDictApp "find") (EApp (EApp (EApp (EVar "readsFile") (EVar "deps")) (EVar "roots")) (EVar "cPath"))) (EApp (EApp (EMethodRef "map") (EVar "joinDot")) (EVar "written"))) (arm (PCon "Some" (PVar "spelling")) () (EApp (EVar "Ok") (EVar "spelling"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "readsOther") (EVar "deps")) (EVar "roots")) (EApp (EVar "joinDot") (EVar "shown")))))))))))))
(DTypeSig false "readsOther" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "readsOther" ((PVar "deps") (PVar "roots") (PVar "spelling")) (EMatch (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EVar "roots")) (EVar "spelling")) (arm (PCon "Some" (PVar "file")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the import `")) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString "` reads `"))) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "file")))) (ELit (LString "` instead")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "the import `")) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString "` reads no module"))))))
(DTypeSig false "depSpelling" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "depSpelling" ((PVar "cPath") (PTuple (PVar "name") (PVar "root"))) (EBlock (DoLet false false (PVar "cRoot") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EIf (EApp (EApp (EVar "underDir") (EVar "cRoot")) (EVar "cPath")) (EListLit (EBinOp "::" (EVar "name") (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "cPath")))) (EListLit)))))
(DTypeSig false "rootSpelling" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "rootSpelling" ((PVar "cPath") (PVar "root")) (EBlock (DoLet false false (PVar "cRoot") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EIf (EApp (EApp (EVar "underDir") (EVar "cRoot")) (EVar "cPath")) (EListLit (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "cPath"))) (EListLit)))))
(DTypeSig false "readsFile" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "readsFile" ((PVar "deps") (PVar "roots") (PVar "cPath") (PVar "spelling")) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EVar "roots")) (EVar "spelling"))) (EApp (EVar "Some") (EVar "cPath"))))
