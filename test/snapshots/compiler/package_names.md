# META
source_lines=79
stages=DESUGAR,MARK
# SOURCE
-- What a package goes by: its directory and its name, whether it is a fetched
-- copy, and why a name is no key a manifest may declare it under.

import support.path.{dirOf, baseOf, canonicalOrSelf}
import support.ordmap.{
  omEmpty,
  omFromNames,
}
import driver.package_graph.{
  findManifestDir, isName, readPackageName, shadowedBy
}
import support.util.{
  contains,
  startsWith,
}

import driver.module_path.{isImportSegment}
import driver.package_fault_text.{shadowedText}

-- Whether the canonical directory [c] lies in the package cache [cache].
export
inFetchedCache : Option String -> String -> Bool
inFetchedCache None _ = False
inFetchedCache (Some cache) c = startsWith "\{cache}/" c

-- Whether [name] is a key a manifest at [dir] may declare the package at the
-- canonical directory [cBoundary] under: one import segment that shadows
-- nothing of [dir], of the root package at [rootDir] or of the stdlib
-- (`shadowedBy`).  A key the manifest declares already is taken (`otherRemedy`).
keyAccepted : Option String -> String -> String -> String -> String -> <IO> Bool
keyAccepted stdlib dir rootDir cBoundary name =
  isImportSegment name
    && isNone
      (shadowedBy (omFromNames [cBoundary] omEmpty) dir rootDir stdlib name)

-- The directory of the package that holds the file [path]: that of the nearest
-- `medaka.toml` above it, else its own directory.
export
packageDirOf : String -> <IO> String
packageDirOf path =
  let dir = dirOf path
  optionOr dir (findManifestDir dir)

-- The name a package goes by: its `[package]` name, else its directory's.
export
packageNameIn : String -> <IO> String
packageNameIn dir = match readPackageName dir
  Some n => n
  None => baseOf (canonicalOrSelf dir)

-- Why [name] is no key the manifest at [dir] takes for the package at the
-- canonical directory [cBoundary], when it is none: the manifest declares it
-- already (it is one of the keys [taken]), or `keyAccepted` refuses it.
export
whyNotKey : Option String ->
  String ->
  String ->
  String ->
  String ->
  List String ->
  <IO> Option String
whyNotKey stdlib dir rootDir cBoundary name taken
  | contains name taken =
    Some "`\{name}` is a key this manifest declares already"
  | keyAccepted stdlib dir rootDir cBoundary name = None
  | otherwise = Some (notKeyWhy stdlib dir rootDir cBoundary name)

-- Why [name] is no key a manifest at [dir] takes for the package at the
-- canonical directory [boundary], as `keyAccepted` decides.
notKeyWhy : Option String -> String -> String -> String -> String -> <IO> String
notKeyWhy stdlib dir rootDir boundary name
  | not (isName name) = "a dependency name is one import segment"
  | not (isImportSegment name) =
    "`\{name}` is a reserved word of the language, so `import \{name}.x` cannot be written"
  | otherwise =
    match shadowedBy (omFromNames [boundary] omEmpty) dir rootDir stdlib name
      Some what =>
        "`\{name}` is also the name of \{shadowedText what}, so `import \{name}.x` could mean either"
      None => "it is not a name this manifest accepts"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "findManifestDir" false) (mem "isName" false) (mem "readPackageName" false) (mem "shadowedBy" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "startsWith" false))))
(DUse false (UseGroup ("driver" "module_path") ((mem "isImportSegment" false))))
(DUse false (UseGroup ("driver" "package_fault_text") ((mem "shadowedText" false))))
(DTypeSig true "inFetchedCache" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "inFetchedCache" ((PCon "None") PWild) (EVar "False"))
(DFunDef false "inFetchedCache" ((PCon "Some" (PVar "cache")) (PVar "c")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "/")))) (EVar "c")))
(DTypeSig false "keyAccepted" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "keyAccepted" ((PVar "stdlib") (PVar "dir") (PVar "rootDir") (PVar "cBoundary") (PVar "name")) (EBinOp "&&" (EApp (EVar "isImportSegment") (EVar "name")) (EApp (EVar "isNone") (EApp (EApp (EApp (EApp (EApp (EVar "shadowedBy") (EApp (EApp (EVar "omFromNames") (EListLit (EVar "cBoundary"))) (EVar "omEmpty"))) (EVar "dir")) (EVar "rootDir")) (EVar "stdlib")) (EVar "name")))))
(DTypeSig true "packageDirOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "packageDirOf" ((PVar "path")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EVar "path"))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "dir")) (EApp (EVar "findManifestDir") (EVar "dir"))))))
(DTypeSig true "packageNameIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "packageNameIn" ((PVar "dir")) (EMatch (EApp (EVar "readPackageName") (EVar "dir")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EApp (EVar "baseOf") (EApp (EVar "canonicalOrSelf") (EVar "dir"))))))
(DTypeSig true "whyNotKey" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "whyNotKey" ((PVar "stdlib") (PVar "dir") (PVar "rootDir") (PVar "cBoundary") (PVar "name") (PVar "taken")) (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EVar "taken")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a key this manifest declares already")))) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "keyAccepted") (EVar "stdlib")) (EVar "dir")) (EVar "rootDir")) (EVar "cBoundary")) (EVar "name")) (EVar "None") (EIf (EVar "otherwise") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "notKeyWhy") (EVar "stdlib")) (EVar "dir")) (EVar "rootDir")) (EVar "cBoundary")) (EVar "name"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "notKeyWhy" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "notKeyWhy" ((PVar "stdlib") (PVar "dir") (PVar "rootDir") (PVar "boundary") (PVar "name")) (EIf (EApp (EVar "not") (EApp (EVar "isName") (EVar "name"))) (ELit (LString "a dependency name is one import segment")) (EIf (EApp (EVar "not") (EApp (EVar "isImportSegment") (EVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a reserved word of the language, so `import "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".x` cannot be written"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "shadowedBy") (EApp (EApp (EVar "omFromNames") (EListLit (EVar "boundary"))) (EVar "omEmpty"))) (EVar "dir")) (EVar "rootDir")) (EVar "stdlib")) (EVar "name")) (arm (PCon "Some" (PVar "what")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is also the name of "))) (EApp (EVar "$core.display") (EApp (EVar "shadowedText") (EVar "what")))) (ELit (LString ", so `import "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".x` could mean either")))) (arm (PCon "None") () (ELit (LString "it is not a name this manifest accepts")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "findManifestDir" false) (mem "isName" false) (mem "readPackageName" false) (mem "shadowedBy" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "startsWith" false))))
(DUse false (UseGroup ("driver" "module_path") ((mem "isImportSegment" false))))
(DUse false (UseGroup ("driver" "package_fault_text") ((mem "shadowedText" false))))
(DTypeSig true "inFetchedCache" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "inFetchedCache" ((PCon "None") PWild) (EVar "False"))
(DFunDef false "inFetchedCache" ((PCon "Some" (PVar "cache")) (PVar "c")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "/")))) (EVar "c")))
(DTypeSig false "keyAccepted" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "keyAccepted" ((PVar "stdlib") (PVar "dir") (PVar "rootDir") (PVar "cBoundary") (PVar "name")) (EBinOp "&&" (EApp (EVar "isImportSegment") (EVar "name")) (EApp (EVar "isNone") (EApp (EApp (EApp (EApp (EApp (EVar "shadowedBy") (EApp (EApp (EVar "omFromNames") (EListLit (EVar "cBoundary"))) (EVar "omEmpty"))) (EVar "dir")) (EVar "rootDir")) (EVar "stdlib")) (EVar "name")))))
(DTypeSig true "packageDirOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "packageDirOf" ((PVar "path")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EVar "path"))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "dir")) (EApp (EVar "findManifestDir") (EVar "dir"))))))
(DTypeSig true "packageNameIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "packageNameIn" ((PVar "dir")) (EMatch (EApp (EVar "readPackageName") (EVar "dir")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EApp (EVar "baseOf") (EApp (EVar "canonicalOrSelf") (EVar "dir"))))))
(DTypeSig true "whyNotKey" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "whyNotKey" ((PVar "stdlib") (PVar "dir") (PVar "rootDir") (PVar "cBoundary") (PVar "name") (PVar "taken")) (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EVar "taken")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a key this manifest declares already")))) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "keyAccepted") (EVar "stdlib")) (EVar "dir")) (EVar "rootDir")) (EVar "cBoundary")) (EVar "name")) (EVar "None") (EIf (EVar "otherwise") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "notKeyWhy") (EVar "stdlib")) (EVar "dir")) (EVar "rootDir")) (EVar "cBoundary")) (EVar "name"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "notKeyWhy" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "notKeyWhy" ((PVar "stdlib") (PVar "dir") (PVar "rootDir") (PVar "boundary") (PVar "name")) (EIf (EApp (EVar "not") (EApp (EVar "isName") (EVar "name"))) (ELit (LString "a dependency name is one import segment")) (EIf (EApp (EVar "not") (EApp (EVar "isImportSegment") (EVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a reserved word of the language, so `import "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".x` cannot be written"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "shadowedBy") (EApp (EApp (EVar "omFromNames") (EListLit (EVar "boundary"))) (EVar "omEmpty"))) (EVar "dir")) (EVar "rootDir")) (EVar "stdlib")) (EVar "name")) (arm (PCon "Some" (PVar "what")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is also the name of "))) (EApp (EVar "$core.display") (EApp (EVar "shadowedText") (EVar "what")))) (ELit (LString ", so `import "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".x` could mean either")))) (arm (PCon "None") () (ELit (LString "it is not a name this manifest accepts")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
