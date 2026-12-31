# META
source_lines=97
stages=DESUGAR,MARK
# SOURCE
-- The project a file belongs to, and the roots its imports resolve against: the
-- directory its package is found from, the project root, the stdlib.

import support.path.{canonicalOrSelf}
import driver.package_graph.{entryDirOf, findManifestDir}

-- The project root of [startDir]: the nearest directory at or above it that holds a
-- `medaka.toml`, or `None` when there is none up to the top.
export
findProjectRoot : String -> <IO> Option String
findProjectRoot startDir = findManifestDir startDir

-- `findProjectRoot`, or [startDir] itself for a directory of no project.  It is for
-- resolving imports, where the two are the same thing; a caller that grants or
-- refuses something by there being a project asks `findProjectRoot`.
export
findProjectRootOrSelf : String -> <IO> String
findProjectRootOrSelf startDir = optionOr startDir (findProjectRoot startDir)

-- The root of the project the file at [path] belongs to: the nearest
-- `medaka.toml` above it, or the file's own directory when none is above it.
export
projectRootOfPath : String -> String -> <IO> String
projectRootOfPath stdlibDir path =
  findProjectRootOrSelf (canonicalOrSelf (entryDirOf stdlibDir path))

-- The module-resolution roots for a single entry file, from [entryDir], the
-- directory its package is found from (`entryDirOf`): that directory first,
-- then the project root found by walking up from there (`findProjectRoot`).
-- Two roots, not one, because they answer different questions and neither
-- subsumes the other:
--   * the entry's directory resolves a sibling import (`import helper`) next to the
--     entry file, wherever a `medaka.toml` lies;
--   * the project root resolves a dotted import from the top of the project
--     (`import frontend.ast` in `compiler/frontend/parser.mdk`, whose root is
--     `compiler/`).
-- They are one root when the entry lies at the project root, or in no project.
export
entrySearchRoots : String -> <IO> List String
entrySearchRoots entryDir =
  searchRootsAt entryDir (findProjectRootOrSelf entryDir)

-- The entry search roots of [entryDir] whose project root is [projRoot].
searchRootsAt : String -> String -> List String
searchRootsAt entryDir projRoot =
  if projRoot == entryDir then [projRoot] else [entryDir, projRoot]

-- The project one single-document analysis derives once: [dpHome], the
-- directory the entry's package is found from (`entryDirOf`), and [dpRoot],
-- the project root found from it (`findProjectRoot`).
public export data DerivedProject = DerivedProject {
  dpHome : String,
  dpRoot : Option String,
}

-- The project of the entry file [entry] over [stdlibDir]: two walks, which
-- every question the analysis asks of the home directory then reuses.
export
deriveProject : String -> String -> <IO> DerivedProject
deriveProject stdlibDir entry =
  let home = entryDirOf stdlibDir entry
  DerivedProject { dpHome = home, dpRoot = findProjectRoot home }

-- `findProjectRoot` over [project]: the derived root for its home directory,
-- a walk for any other directory.
export
projectRootFrom : DerivedProject -> String -> <IO> Option String
projectRootFrom project dir =
  if dir == project.dpHome then project.dpRoot else findProjectRoot dir

-- The directory of [project]: its root, or its home when no manifest holds it
-- (`findProjectRootOrSelf` of the home).
export
projectDirOf : DerivedProject -> String
projectDirOf project = optionOr project.dpHome project.dpRoot

-- `targetSearchRoots` of the entry [project] derives, over [stdlibDir].
export
targetSearchRootsOf : DerivedProject -> String -> List String
targetSearchRootsOf project stdlibDir =
  searchRootsAt project.dpHome (projectDirOf project) ++ [stdlibDir]

-- The roots a target file's imports resolve against short of the stdlib: the
-- entry search roots of the directory its package is found from (see
-- `entrySearchRoots`), over [stdlibDir].
export
targetEntryRoots : String -> String -> <IO> List String
targetEntryRoots stdlibDir target =
  entrySearchRoots (entryDirOf stdlibDir target)

-- The roots a target file's imports resolve against: `targetEntryRoots`, then
-- the stdlib. Every verb that loads a target by path resolves through this one
-- definition.
export
targetSearchRoots : String -> String -> <IO> List String
targetSearchRoots stdlibDir target =
  targetEntryRoots stdlibDir target ++ [stdlibDir]
# DESUGAR
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false) (mem "findManifestDir" false))))
(DTypeSig true "findProjectRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findProjectRoot" ((PVar "startDir")) (EApp (EVar "findManifestDir") (EVar "startDir")))
(DTypeSig true "findProjectRootOrSelf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "findProjectRootOrSelf" ((PVar "startDir")) (EApp (EApp (EVar "optionOr") (EVar "startDir")) (EApp (EVar "findProjectRoot") (EVar "startDir"))))
(DTypeSig true "projectRootOfPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "projectRootOfPath" ((PVar "stdlibDir") (PVar "path")) (EApp (EVar "findProjectRootOrSelf") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "path")))))
(DTypeSig true "entrySearchRoots" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "entrySearchRoots" ((PVar "entryDir")) (EApp (EApp (EVar "searchRootsAt") (EVar "entryDir")) (EApp (EVar "findProjectRootOrSelf") (EVar "entryDir"))))
(DTypeSig false "searchRootsAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "searchRootsAt" ((PVar "entryDir") (PVar "projRoot")) (EIf (EBinOp "==" (EVar "projRoot") (EVar "entryDir")) (EListLit (EVar "projRoot")) (EListLit (EVar "entryDir") (EVar "projRoot"))))
(DData Public "DerivedProject" () ((variant "DerivedProject" (ConNamed (field "dpHome" (TyCon "String")) (field "dpRoot" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig true "deriveProject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "DerivedProject")))))
(DFunDef false "deriveProject" ((PVar "stdlibDir") (PVar "entry")) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "entry"))) (DoExpr (ERecordCreate "DerivedProject" ((fa "dpHome" (EVar "home")) (fa "dpRoot" (EApp (EVar "findProjectRoot") (EVar "home"))))))))
(DTypeSig true "projectRootFrom" (TyFun (TyCon "DerivedProject") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "projectRootFrom" ((PVar "project") (PVar "dir")) (EIf (EBinOp "==" (EVar "dir") (EFieldAccess (EVar "project") "dpHome")) (EFieldAccess (EVar "project") "dpRoot") (EApp (EVar "findProjectRoot") (EVar "dir"))))
(DTypeSig true "projectDirOf" (TyFun (TyCon "DerivedProject") (TyCon "String")))
(DFunDef false "projectDirOf" ((PVar "project")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "project") "dpHome")) (EFieldAccess (EVar "project") "dpRoot")))
(DTypeSig true "targetSearchRootsOf" (TyFun (TyCon "DerivedProject") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "targetSearchRootsOf" ((PVar "project") (PVar "stdlibDir")) (EBinOp "++" (EApp (EApp (EVar "searchRootsAt") (EFieldAccess (EVar "project") "dpHome")) (EApp (EVar "projectDirOf") (EVar "project"))) (EListLit (EVar "stdlibDir"))))
(DTypeSig true "targetEntryRoots" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "targetEntryRoots" ((PVar "stdlibDir") (PVar "target")) (EApp (EVar "entrySearchRoots") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "target"))))
(DTypeSig true "targetSearchRoots" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "targetSearchRoots" ((PVar "stdlibDir") (PVar "target")) (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "target")) (EListLit (EVar "stdlibDir"))))
# MARK
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false) (mem "findManifestDir" false))))
(DTypeSig true "findProjectRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findProjectRoot" ((PVar "startDir")) (EApp (EVar "findManifestDir") (EVar "startDir")))
(DTypeSig true "findProjectRootOrSelf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "findProjectRootOrSelf" ((PVar "startDir")) (EApp (EApp (EVar "optionOr") (EVar "startDir")) (EApp (EVar "findProjectRoot") (EVar "startDir"))))
(DTypeSig true "projectRootOfPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "projectRootOfPath" ((PVar "stdlibDir") (PVar "path")) (EApp (EVar "findProjectRootOrSelf") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "path")))))
(DTypeSig true "entrySearchRoots" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "entrySearchRoots" ((PVar "entryDir")) (EApp (EApp (EVar "searchRootsAt") (EVar "entryDir")) (EApp (EVar "findProjectRootOrSelf") (EVar "entryDir"))))
(DTypeSig false "searchRootsAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "searchRootsAt" ((PVar "entryDir") (PVar "projRoot")) (EIf (EBinOp "==" (EVar "projRoot") (EVar "entryDir")) (EListLit (EVar "projRoot")) (EListLit (EVar "entryDir") (EVar "projRoot"))))
(DData Public "DerivedProject" () ((variant "DerivedProject" (ConNamed (field "dpHome" (TyCon "String")) (field "dpRoot" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig true "deriveProject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "DerivedProject")))))
(DFunDef false "deriveProject" ((PVar "stdlibDir") (PVar "entry")) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "entry"))) (DoExpr (ERecordCreate "DerivedProject" ((fa "dpHome" (EVar "home")) (fa "dpRoot" (EApp (EVar "findProjectRoot") (EVar "home"))))))))
(DTypeSig true "projectRootFrom" (TyFun (TyCon "DerivedProject") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "projectRootFrom" ((PVar "project") (PVar "dir")) (EIf (EBinOp "==" (EVar "dir") (EFieldAccess (EVar "project") "dpHome")) (EFieldAccess (EVar "project") "dpRoot") (EApp (EVar "findProjectRoot") (EVar "dir"))))
(DTypeSig true "projectDirOf" (TyFun (TyCon "DerivedProject") (TyCon "String")))
(DFunDef false "projectDirOf" ((PVar "project")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "project") "dpHome")) (EFieldAccess (EVar "project") "dpRoot")))
(DTypeSig true "targetSearchRootsOf" (TyFun (TyCon "DerivedProject") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "targetSearchRootsOf" ((PVar "project") (PVar "stdlibDir")) (EBinOp "++" (EApp (EApp (EVar "searchRootsAt") (EFieldAccess (EVar "project") "dpHome")) (EApp (EVar "projectDirOf") (EVar "project"))) (EListLit (EVar "stdlibDir"))))
(DTypeSig true "targetEntryRoots" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "targetEntryRoots" ((PVar "stdlibDir") (PVar "target")) (EApp (EVar "entrySearchRoots") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "target"))))
(DTypeSig true "targetSearchRoots" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "targetSearchRoots" ((PVar "stdlibDir") (PVar "target")) (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "target")) (EListLit (EVar "stdlibDir"))))
