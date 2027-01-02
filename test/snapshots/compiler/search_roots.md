# META
source_lines=98
stages=DESUGAR,MARK
# SOURCE
-- The project a file belongs to, and the roots its imports resolve against: the
-- project root, or the file's own directory when it is in no project, then the stdlib.

import support.path.{canonicalOrSelf}
import driver.package_graph.{entryDirOf, findManifestDir, nearestAbove}
import support.util.{startsWith}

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
-- directory its package is found from (`entryDirOf`): the project root above it,
-- or [entryDir] itself in no project.  The directory of an entry inside a project
-- is no root: it would give one file two meanings, one as the entry and another
-- as a module of a program elsewhere in the project.
export
entrySearchRoots : String -> <IO> List String
entrySearchRoots entryDir = [findProjectRootOrSelf entryDir]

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
targetSearchRootsOf : DerivedProject -> String -> <IO> List String
targetSearchRootsOf project stdlibDir =
  [packageRootFrom stdlibDir project.dpHome (projectDirOf project), stdlibDir]

-- The root of the package that files of [home] belong to: [project], the project
-- root found from there, or the stdlib's own directory, spelled as [home] is, for a
-- file of the stdlib, which is a package without a manifest.
packageRootFrom : String -> String -> String -> <IO> String
packageRootFrom stdlibDir home project =
  let cStdlib = canonicalOrSelf stdlibDir
  if startsWith "\{cStdlib}/" (canonicalOrSelf home) then
    optionOr project (nearestAbove (d => canonicalOrSelf d == cStdlib) home)
  else
    project

-- The roots a target file's imports resolve against short of the stdlib: the
-- entry search roots of the directory its package is found from (see
-- `entrySearchRoots`), over [stdlibDir], which is the root of its own files.
export
targetEntryRoots : String -> String -> <IO> List String
targetEntryRoots stdlibDir target =
  let home = entryDirOf stdlibDir target
  map (packageRootFrom stdlibDir home) (entrySearchRoots home)

-- The roots a target file's imports resolve against: `targetEntryRoots`, then
-- the stdlib. Every verb that loads a target by path resolves through this one
-- definition.
export
targetSearchRoots : String -> String -> <IO> List String
targetSearchRoots stdlibDir target =
  targetEntryRoots stdlibDir target ++ [stdlibDir]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false) (mem "findManifestDir" false) (mem "nearestAbove" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DTypeSig true "findProjectRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findProjectRoot" ((PVar "startDir")) (EApp (EVar "findManifestDir") (EVar "startDir")))
(DTypeSig true "findProjectRootOrSelf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "findProjectRootOrSelf" ((PVar "startDir")) (EApp (EApp (EVar "optionOr") (EVar "startDir")) (EApp (EVar "findProjectRoot") (EVar "startDir"))))
(DTypeSig true "projectRootOfPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "projectRootOfPath" ((PVar "stdlibDir") (PVar "path")) (EApp (EVar "findProjectRootOrSelf") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "path")))))
(DTypeSig true "entrySearchRoots" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "entrySearchRoots" ((PVar "entryDir")) (EListLit (EApp (EVar "findProjectRootOrSelf") (EVar "entryDir"))))
(DData Public "DerivedProject" () ((variant "DerivedProject" (ConNamed (field "dpHome" (TyCon "String")) (field "dpRoot" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig true "deriveProject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "DerivedProject")))))
(DFunDef false "deriveProject" ((PVar "stdlibDir") (PVar "entry")) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "entry"))) (DoExpr (ERecordCreate "DerivedProject" ((fa "dpHome" (EVar "home")) (fa "dpRoot" (EApp (EVar "findProjectRoot") (EVar "home"))))))))
(DTypeSig true "projectRootFrom" (TyFun (TyCon "DerivedProject") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "projectRootFrom" ((PVar "project") (PVar "dir")) (EIf (EBinOp "==" (EVar "dir") (EFieldAccess (EVar "project") "dpHome")) (EFieldAccess (EVar "project") "dpRoot") (EApp (EVar "findProjectRoot") (EVar "dir"))))
(DTypeSig true "projectDirOf" (TyFun (TyCon "DerivedProject") (TyCon "String")))
(DFunDef false "projectDirOf" ((PVar "project")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "project") "dpHome")) (EFieldAccess (EVar "project") "dpRoot")))
(DTypeSig true "targetSearchRootsOf" (TyFun (TyCon "DerivedProject") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "targetSearchRootsOf" ((PVar "project") (PVar "stdlibDir")) (EListLit (EApp (EApp (EApp (EVar "packageRootFrom") (EVar "stdlibDir")) (EFieldAccess (EVar "project") "dpHome")) (EApp (EVar "projectDirOf") (EVar "project"))) (EVar "stdlibDir")))
(DTypeSig false "packageRootFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "packageRootFrom" ((PVar "stdlibDir") (PVar "home") (PVar "project")) (EBlock (DoLet false false (PVar "cStdlib") (EApp (EVar "canonicalOrSelf") (EVar "stdlibDir"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cStdlib"))) (ELit (LString "/")))) (EApp (EVar "canonicalOrSelf") (EVar "home"))) (EApp (EApp (EVar "optionOr") (EVar "project")) (EApp (EApp (EVar "nearestAbove") (ELam ((PVar "d")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "d")) (EVar "cStdlib")))) (EVar "home"))) (EVar "project")))))
(DTypeSig true "targetEntryRoots" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "targetEntryRoots" ((PVar "stdlibDir") (PVar "target")) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "target"))) (DoExpr (EApp (EApp (EVar "map") (EApp (EApp (EVar "packageRootFrom") (EVar "stdlibDir")) (EVar "home"))) (EApp (EVar "entrySearchRoots") (EVar "home"))))))
(DTypeSig true "targetSearchRoots" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "targetSearchRoots" ((PVar "stdlibDir") (PVar "target")) (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "target")) (EListLit (EVar "stdlibDir"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false) (mem "findManifestDir" false) (mem "nearestAbove" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DTypeSig true "findProjectRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findProjectRoot" ((PVar "startDir")) (EApp (EVar "findManifestDir") (EVar "startDir")))
(DTypeSig true "findProjectRootOrSelf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "findProjectRootOrSelf" ((PVar "startDir")) (EApp (EApp (EVar "optionOr") (EVar "startDir")) (EApp (EVar "findProjectRoot") (EVar "startDir"))))
(DTypeSig true "projectRootOfPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "projectRootOfPath" ((PVar "stdlibDir") (PVar "path")) (EApp (EVar "findProjectRootOrSelf") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "path")))))
(DTypeSig true "entrySearchRoots" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "entrySearchRoots" ((PVar "entryDir")) (EListLit (EApp (EVar "findProjectRootOrSelf") (EVar "entryDir"))))
(DData Public "DerivedProject" () ((variant "DerivedProject" (ConNamed (field "dpHome" (TyCon "String")) (field "dpRoot" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig true "deriveProject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "DerivedProject")))))
(DFunDef false "deriveProject" ((PVar "stdlibDir") (PVar "entry")) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "entry"))) (DoExpr (ERecordCreate "DerivedProject" ((fa "dpHome" (EVar "home")) (fa "dpRoot" (EApp (EVar "findProjectRoot") (EVar "home"))))))))
(DTypeSig true "projectRootFrom" (TyFun (TyCon "DerivedProject") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "projectRootFrom" ((PVar "project") (PVar "dir")) (EIf (EBinOp "==" (EVar "dir") (EFieldAccess (EVar "project") "dpHome")) (EFieldAccess (EVar "project") "dpRoot") (EApp (EVar "findProjectRoot") (EVar "dir"))))
(DTypeSig true "projectDirOf" (TyFun (TyCon "DerivedProject") (TyCon "String")))
(DFunDef false "projectDirOf" ((PVar "project")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "project") "dpHome")) (EFieldAccess (EVar "project") "dpRoot")))
(DTypeSig true "targetSearchRootsOf" (TyFun (TyCon "DerivedProject") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "targetSearchRootsOf" ((PVar "project") (PVar "stdlibDir")) (EListLit (EApp (EApp (EApp (EVar "packageRootFrom") (EVar "stdlibDir")) (EFieldAccess (EVar "project") "dpHome")) (EApp (EVar "projectDirOf") (EVar "project"))) (EVar "stdlibDir")))
(DTypeSig false "packageRootFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "packageRootFrom" ((PVar "stdlibDir") (PVar "home") (PVar "project")) (EBlock (DoLet false false (PVar "cStdlib") (EApp (EVar "canonicalOrSelf") (EVar "stdlibDir"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cStdlib"))) (ELit (LString "/")))) (EApp (EVar "canonicalOrSelf") (EVar "home"))) (EApp (EApp (EVar "optionOr") (EVar "project")) (EApp (EApp (EVar "nearestAbove") (ELam ((PVar "d")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "d")) (EVar "cStdlib")))) (EVar "home"))) (EVar "project")))))
(DTypeSig true "targetEntryRoots" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "targetEntryRoots" ((PVar "stdlibDir") (PVar "target")) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "target"))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "packageRootFrom") (EVar "stdlibDir")) (EVar "home"))) (EApp (EVar "entrySearchRoots") (EVar "home"))))))
(DTypeSig true "targetSearchRoots" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "targetSearchRoots" ((PVar "stdlibDir") (PVar "target")) (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "target")) (EListLit (EVar "stdlibDir"))))
