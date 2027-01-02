# META
source_lines=398
stages=DESUGAR,MARK
# SOURCE
-- Mints the id of a module from its file: the walk (`driver.loader`) follows each
-- import to the file the package graph resolves it to and asks here for the file's
-- `ModuleId` (`mintImported`), which is read from the realpath of the file and the
-- load's `MintScope`, fixed before the walk starts.  The importing module, the
-- import's spelling and the root that resolved it do not enter, so a file has one id
-- in a load, the entry included (`mintEntry`), with one exception: a file whose
-- realpath leaves every root is named by the path its import resolved, so two
-- symlinks to it give it two ids.  The walk dedups, detects cycles and records trust
-- by that id, never by a string, and never resolves a key back to a file.
--
-- A module keeps its dotted spelling as its key unless another module of the load
-- could have that spelling (`spellingTaken`); then it is `ModuleFile` and its key is
-- its path.  That covers a user module named like a stdlib module, a dotted file or
-- directory name, which `slashToDot` cannot tell from a separator, a spelling the
-- name of any dependency of the load captures, two dependency packages declared
-- under one name, and two unrelated search roots holding one path.  The stdlib
-- always keeps its spelling, so adding a stdlib module re-keys a same-named user
-- module.

import support.path.{
  relativeBetween, canonicalOrSelf, RealPaths, newRealPaths, realPathIn
}
import support.ordmap.{
  omEmpty,
  omInsert,
  omLookup,
}
import frontend.ast.{ModuleHome(..), ModuleId(..), moduleKey}
import driver.package_graph.{entryDirOf}
import string as Str
import list.{last}
import path as Path
import support.util.{
  contains,
  startsWith,
  reverseL,
  joinDot,
  sortUniqS,
}

import driver.entry_file.{stdinEntry, entryDirectory, entryUnder}
import driver.load_records.{noteLoadedName}
import driver.module_path.{
  fileOfModuleId, relUnderRoots, segmentsUnder, segmentsBelow, underDir
}
import driver.project_manifest.{readDeps}
import driver.search_roots.{findProjectRootOrSelf, targetSearchRoots}

-- What a load mints ids against, fixed before the walk so that a file's id
-- does not depend on which module imported it, how the import spelled it or
-- the order of the roots: the canonical stdlib root (the last root the load
-- was given, none when it was given no root), the other roots
-- canonicalized, the load's dependency packages as (name, canonical root),
-- one per root, and every dependency name declared anywhere in the load.  A
-- load given one root takes it as the stdlib, so its files are `StdlibHome`
-- and `spellingTaken` rules (b) to (e) never apply to them.
public export data MintScope = {
  stdlibRoot : Option String,
  searchRoots : List String,
  packages : List (String, String),
  depNames : List String,
  -- The real paths the load has found: the walk asks through it.
  real : RealPaths,
}

mintScopeOf : List (String, String) -> List String -> <IO> MintScope
mintScopeOf = mintScopeIn (newRealPaths ())

-- `mintScopeOf` for a load that asks for real paths through [real].
export
mintScopeIn : RealPaths ->
  List (String, String) ->
  List String ->
  <IO> MintScope
mintScopeIn real deps roots =
  let decls = dependencyDecls deps
  let cStdlib = match reverseL roots
    [] => None
    r :: _ => Some (realPathIn real r)
  MintScope {
    stdlibRoot = cStdlib,
    searchRoots = filter (r => Some r /= cStdlib) (map (realPathIn real) roots),
    packages = firstNamePerRoot decls,
    depNames = sortUniqS (map fst decls),
    real = real,
  }

-- Every dependency declaration of a load as (name, canonical root): the entry
-- project's `deps`, then, breadth first, the manifest of each package reached
-- for the first time, each in declaration order.  These include a line the
-- entry's manifest overrides, which the package graph never follows, so the
-- mint's rules (`spellingTaken`) see every directory a name was declared for
-- and do not depend on which one the graph chose; they are read once, before
-- the walk.  Roots are compared by realpath, so the entry's
-- `parsec = "../parsec"` and a transitive `parsec = "../../lib/parsec"` that
-- names the same directory are one package.
dependencyDecls : List (String, String) -> <IO> List (String, String)
dependencyDecls deps = go omEmpty deps
  where
    go _ [] = []
    go seen ((name, root) :: rest) =
      let cRoot = canonicalOrSelf root
      match omLookup cRoot seen
        Some _ => (name, cRoot) :: go seen rest
        None =>
          (name, cRoot) :: go (omInsert cRoot name seen) (rest ++ readDeps root)

-- One row per canonical root, with the first name declared for it.  The
-- entry's declarations come first, so a package the entry declares is spelled
-- by the entry's name for it.
firstNamePerRoot : List (String, String) -> List (String, String)
firstNamePerRoot decls = go omEmpty decls
  where
    go _ [] = []
    go seen ((name, cRoot) :: rest) = match omLookup cRoot seen
      Some _ => go seen rest
      None => (name, cRoot) :: go (omInsert cRoot name seen) rest

-- The id of the file at `path`, which an import resolved under `owningRoot`,
-- and the canonical root of its home, which trust judges.  The id is read
-- from the file's realpath (`fileHome`), not from `owningRoot`.  A file whose
-- realpath leaves every root, through a symlinked directory or file, is named
-- by the path the import resolved with its root canonicalized, so it keeps
-- the spelling it was imported by.
export
mintImported : MintScope -> String -> String -> <IO> (ModuleId, String)
mintImported scope path owningRoot =
  let cPath = realPathIn scope.real path
  match mintAt scope cPath cPath
    Some minted => minted
    None =>
      optionOr
        (ModuleFile cPath, owningRoot)
        (mintSpelled scope cPath owningRoot path)

-- `mintAt` measured at `path`, the file at `cPath` as spelled below `root`,
-- with `root` canonicalized: the id of a file whose realpath leaves every root.
-- A root above the working directory (`..`) holds a path that does not start with
-- it (`entryUnder`), which is measured from the working directory.
mintSpelled : MintScope ->
  String ->
  String ->
  String ->
  <IO> Option (ModuleId, String)
mintSpelled scope cPath root path = mintAt scope cPath (if underDir root path
  || startsWith "/" path then
  "\{realPathIn scope.real root}/\{relUnderRoots [root] path}"
else
  Path.normalize "\{realPathIn scope.real "."}/\{path}")

-- The id of the file at the canonical path `cPath`, measured at `at`, which
-- is `cPath` itself or an import's spelling of it, with the root of its home.
-- `None` when no root holds `at`.
mintAt : MintScope -> String -> String -> <IO> Option (ModuleId, String)
mintAt scope cPath at =
  map
    ((home, cRoot) => (
      spelledOrFile scope cPath (ModuleAt home (segmentsUnder cRoot at)),
      cRoot,
    ))
    (fileHome scope at)

-- The home of the file at `at` and the root its segments are measured from:
-- the stdlib's when it lies under the stdlib root; else the innermost
-- dependency package holding it, unless the outermost search root holding it
-- is that package's root or lies inside it; else that outermost search root.
-- Every root holding one file lies on its path, so neither the order of the
-- roots nor the root an import resolved under decides the home.  A dependency
-- inside the project tree is the dependency's, and an import reaches it by its
-- name only (`resolveImport`).  `src/util.mdk` under a project root is
-- `src.util` whether it was imported as `util` from `src/` or as `src.util`.
fileHome : MintScope -> String -> Option (ModuleHome, String)
fileHome scope at = match find (c => underDir c at) (toList scope.stdlibRoot)
  Some cStdlib => Some (StdlibHome, cStdlib)
  None =>
    let search = fold (outerOf at) None scope.searchRoots
    match fold (innerPackageOf at) None scope.packages
      Some (name, cRoot) =>
        if packageWins cRoot search then
          Some (DependencyHome name cRoot, cRoot)
        else
          map rootHome search
      None => map rootHome search

rootHome : String -> (ModuleHome, String)
rootHome r = (RootHome r, r)

-- Both roots hold the file, so the longer one lies inside the other.
packageWins : String -> Option String -> Bool
packageWins _ None = True
packageWins cRoot (Some r) = stringLength cRoot > stringLength r

outerOf : String -> Option String -> String -> Option String
outerOf cPath best r =
  if not (underDir r cPath) then
    best
  else match best
    Some b => if stringLength b <= stringLength r then best else Some r
    None => Some r

innerPackageOf : String ->
  Option (String, String) ->
  (String, String) ->
  Option (String, String)
innerPackageOf cPath best (name, cRoot) =
  if not (underDir cRoot cPath) then
    best
  else match best
    Some (_, b) =>
      if stringLength b >= stringLength cRoot then best else Some (name, cRoot)
    None => Some (name, cRoot)

-- The entry's id: the one an import of the file at `path` gets (`mintImported`),
-- `root` being the root that holds it.  Text with no file behind it keeps the id
-- it is spelled by, below the first root holding that spelling.
export
mintEntry : MintScope ->
  List String ->
  String ->
  String ->
  String ->
  <IO> ModuleId
mintEntry scope roots entry path root =
  if entry == stdinEntry || isNone (entryDirectory entry) then
    ModuleAt (entryHome scope roots entry) (segmentsBelow roots entry)
  else
    fst (mintImported scope path root)

-- The home of the entry, from the first root holding its path as typed
-- (`entryUnder`), so an entry typed relative to the working directory
-- (`x.mdk`, root `.`) is at home in the working directory's realpath, as an
-- import of the same file is.  An entry no root holds was read as an import
-- spelling (`walkFromEntry`) and is `RootHome ""`, which `spellingTaken` rule
-- (d) treats as holding every absolute root.
entryHome : MintScope -> List String -> String -> <IO> ModuleHome
entryHome scope roots0 entry = go roots0
  where
    go [] = RootHome ""
    go (r :: rs) =
      if entryUnder r entry then
        let cr = canonicalOrSelf r
        if Some cr == scope.stdlibRoot then StdlibHome else RootHome cr
      else
        go rs

-- `id` when its dotted spelling can name this module alone, else the file's
-- own path.
spelledOrFile : MintScope -> String -> ModuleId -> <IO> ModuleId
spelledOrFile scope cPath id =
  if spellingTaken scope cPath id then ModuleFile cPath else id

-- The name the project calls a module of the load by: its dotted spelling
-- where that names it alone among the project's modules and its dependencies',
-- else its file's path from the project's directory, which holds a `/` and so
-- is no module's spelling.  A project module spelled like a stdlib module has
-- another key than its spelling, and keeps the spelling as its name: the stdlib
-- declares nothing a policy names.  No name depends on where the project lies.
export
projectName : MintScope -> ModuleId -> <IO> String
projectName _ (id@(ModuleAt _ _)) = moduleKey id
projectName scope (ModuleFile cPath) =
  let byFile = relativeBetween (optionOr "" (last scope.searchRoots)) cPath
  match fileHome scope cPath
    None => byFile
    Some (home, cRoot) =>
      let id = ModuleAt home (segmentsUnder cRoot cPath)
      if spellingShared scope cPath id then byFile else moduleKey id

-- The module keyed `key` is a scratch copy of the file at `real`, a probe
-- `medaka test` built around its tests: the project calls it what it calls that
-- file.
export
noteStandIn : String -> String -> String -> <IO> Unit
noteStandIn stdlibDir key real =
  let deps = readDeps (findProjectRootOrSelf (entryDirOf stdlibDir real))
  let scope = mintScopeOf deps (targetSearchRoots stdlibDir real)
  let cPath = canonicalOrSelf real
  let id = optionOr (ModuleFile cPath) (map fst (mintAt scope cPath cPath))
  noteLoadedName key (projectName scope id)

-- Whether the dotted spelling of `id`, the module at `cPath`, cannot be its
-- key because another module of the load could be spelled that way: (a) a
-- segment holds a dot, or the dependency name it is spelled under is not a
-- plain name, so the spelling reads as another path; (b) the stdlib has a
-- module of that spelling and this is not it; (c) it is a search root's
-- module whose first segment names a dependency declared anywhere in the
-- load; (d) another search root, not inside this module's own root, holds a
-- different file at that path; (e) another dependency package spelled by the
-- same name holds a different file at that path.
spellingTaken : MintScope -> String -> ModuleId -> <IO> Bool
spellingTaken _ _ (ModuleFile _) = False
spellingTaken scope cPath (ModuleAt home segments) =
  home /= StdlibHome
      && stdlibHas scope.stdlibRoot (moduleKey (ModuleAt home segments))
    || spellingShared scope cPath (ModuleAt home segments)

-- `spellingTaken` but for rule (b).
spellingShared : MintScope -> String -> ModuleId -> <IO> Bool
spellingShared _ _ (ModuleFile _) = False
spellingShared scope cPath (ModuleAt home segments) =
  any (seg => Str.contains "." seg) segments
    || notPlainName home
    || homeSpellingTaken
      scope.searchRoots
      scope.packages
      scope.depNames
      cPath
      home
      segments

notPlainName : ModuleHome -> Bool
notPlainName (DependencyHome name _) =
  name == "" || Str.contains "." name || Str.contains "/" name
notPlainName _ = False

stdlibHas : Option String -> String -> <IO> Bool
stdlibHas None _ = False
stdlibHas (Some cStdlib) s = fileExists (fileOfModuleId cStdlib s)

-- Rules (c) to (e) of `spellingTaken`, which compare a module with the other
-- roots of its kind.
homeSpellingTaken : List String ->
  List (String, String) ->
  List String ->
  String ->
  ModuleHome ->
  List String ->
  <IO> Bool
homeSpellingTaken roots _ depNames cPath (RootHome own) segments =
  namesDependency depNames segments
    || any (otherRootHas own cPath (joinDot segments)) roots
homeSpellingTaken _ packages _ cPath (DependencyHome name own) segments =
  any (otherPackageHas name own cPath (joinDot segments)) packages
homeSpellingTaken _ _ _ _ StdlibHome _ = False

namesDependency : List String -> List String -> Bool
namesDependency depNames (first :: _ :: _) = contains first depNames
namesDependency _ _ = False

-- `r` is a search root other than `own` and not inside it, holding a file at
-- `s` other than `cPath`.
otherRootHas : String -> String -> String -> String -> <IO> Bool
otherRootHas own cPath s r =
  r /= own && not (underDir own r) && holdsOtherFile cPath s r

-- Whether the root `r` holds a file at `s` other than `cPath`.
export
holdsOtherFile : String -> String -> String -> <IO> Bool
holdsOtherFile cPath s r =
  let p = fileOfModuleId r s
  fileExists p && canonicalOrSelf p /= cPath

-- `(n, r)` is a dependency package other than `own` spelled `name`, holding a
-- file at `s` other than `cPath`.
otherPackageHas : String ->
  String ->
  String ->
  String ->
  (String, String) ->
  <IO> Bool
otherPackageHas name own cPath s (n, r) =
  n == name && r /= own && holdsOtherFile cPath s r

-- The key a load with `deps` and the search `roots` (the stdlib root last)
-- gives the module in the file at `path` when an import reaches it: the
-- mint's own answer, so a file whose dotted spelling names another module is
-- keyed by its path here as the walk keys it.  This is how a module outside
-- the loader turns a file into a key: a tool that enumerates files, and the
-- test driver for a single-file target.  A caller with one root and no
-- stdlib passes that root alone; its files then keep their dotted spellings,
-- except one with a dot in a segment.  A file whose realpath leaves every
-- root, through a symlinked directory or file, is named by `path` below the
-- first root it is spelled under, as `mintImported` names it by the path its
-- import resolved; so `path` must be spelled as an import reaches the file
-- (below a root, not resolved), and a caller that passes a realpath gets the
-- realpath's answer.  A file outside every root under both spellings is keyed
-- by its path.
export
canonicalPathId : List (String, String) -> List String -> String -> <IO> String
canonicalPathId deps roots path = canonicalPathIds deps roots path

-- `canonicalPathId` of any number of files.  The manifests of every package [deps]
-- lead to are read when it is given [roots], once for them all.
export
canonicalPathIds : List (String, String) ->
  List String ->
  <IO> (String -> <IO> String)
canonicalPathIds deps roots =
  let scope = mintScopeOf deps roots
  path =>
    let cPath = canonicalOrSelf path
    let minted = match mintAt scope cPath cPath
      Some m => Some m
      None =>
        flatMap
          (root => mintSpelled scope cPath root path)
          (find (root => underDir root path) roots)
    moduleKey (optionOr (ModuleFile cPath) (map fst minted))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "relativeBetween" false) (mem "canonicalOrSelf" false) (mem "RealPaths" false) (mem "newRealPaths" false) (mem "realPathIn" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "ModuleHome" true) (mem "ModuleId" true) (mem "moduleKey" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseAlias ("path") "Path"))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "startsWith" false) (mem "reverseL" false) (mem "joinDot" false) (mem "sortUniqS" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "stdinEntry" false) (mem "entryDirectory" false) (mem "entryUnder" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "noteLoadedName" false))))
(DUse false (UseGroup ("driver" "module_path") ((mem "fileOfModuleId" false) (mem "relUnderRoots" false) (mem "segmentsUnder" false) (mem "segmentsBelow" false) (mem "underDir" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRootOrSelf" false) (mem "targetSearchRoots" false))))
(DData Public "MintScope" () ((variant "MintScope" (ConNamed (field "stdlibRoot" (TyApp (TyCon "Option") (TyCon "String"))) (field "searchRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "packages" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "depNames" (TyApp (TyCon "List") (TyCon "String"))) (field "real" (TyCon "RealPaths"))))) ())
(DTypeSig false "mintScopeOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "MintScope")))))
(DFunDef false "mintScopeOf" () (EApp (EVar "mintScopeIn") (EApp (EVar "newRealPaths") (ELit LUnit))))
(DTypeSig true "mintScopeIn" (TyFun (TyCon "RealPaths") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "MintScope"))))))
(DFunDef false "mintScopeIn" ((PVar "real") (PVar "deps") (PVar "roots")) (EBlock (DoLet false false (PVar "decls") (EApp (EVar "dependencyDecls") (EVar "deps"))) (DoLet false false (PVar "cStdlib") (EMatch (EApp (EVar "reverseL") (EVar "roots")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "r") PWild) () (EApp (EVar "Some") (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "r")))))) (DoExpr (ERecordCreate "MintScope" ((fa "stdlibRoot" (EVar "cStdlib")) (fa "searchRoots" (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EBinOp "/=" (EApp (EVar "Some") (EVar "r")) (EVar "cStdlib")))) (EApp (EApp (EVar "map") (EApp (EVar "realPathIn") (EVar "real"))) (EVar "roots")))) (fa "packages" (EApp (EVar "firstNamePerRoot") (EVar "decls"))) (fa "depNames" (EApp (EVar "sortUniqS") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "decls")))) (fa "real" (EVar "real")))))))
(DTypeSig false "dependencyDecls" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "dependencyDecls" ((PVar "deps")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PTuple (PVar "name") (PVar "root")) (PVar "rest"))) (EBlock (DoLet false false (PVar "cRoot") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "cRoot")) (EVar "seen")) (arm (PCon "Some" PWild) () (EBinOp "::" (ETuple (EVar "name") (EVar "cRoot")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "name") (EVar "cRoot")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "cRoot")) (EVar "name")) (EVar "seen"))) (EBinOp "++" (EVar "rest") (EApp (EVar "readDeps") (EVar "root")))))))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "deps"))))
(DTypeSig false "firstNamePerRoot" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "firstNamePerRoot" ((PVar "decls")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PTuple (PVar "name") (PVar "cRoot")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "cRoot")) (EVar "seen")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest"))) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "name") (EVar "cRoot")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "cRoot")) (EVar "name")) (EVar "seen"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "decls"))))
(DTypeSig true "mintImported" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "ModuleId") (TyCon "String")))))))
(DFunDef false "mintImported" ((PVar "scope") (PVar "path") (PVar "owningRoot")) (EBlock (DoLet false false (PVar "cPath") (EApp (EApp (EVar "realPathIn") (EFieldAccess (EVar "scope") "real")) (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EVar "cPath")) (arm (PCon "Some" (PVar "minted")) () (EVar "minted")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ETuple (EApp (EVar "ModuleFile") (EVar "cPath")) (EVar "owningRoot"))) (EApp (EApp (EApp (EApp (EVar "mintSpelled") (EVar "scope")) (EVar "cPath")) (EVar "owningRoot")) (EVar "path"))))))))
(DTypeSig false "mintSpelled" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleId") (TyCon "String")))))))))
(DFunDef false "mintSpelled" ((PVar "scope") (PVar "cPath") (PVar "root") (PVar "path")) (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EIf (EBinOp "||" (EApp (EApp (EVar "underDir") (EVar "root")) (EVar "path")) (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "realPathIn") (EFieldAccess (EVar "scope") "real")) (EVar "root")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "relUnderRoots") (EListLit (EVar "root"))) (EVar "path")))) (ELit (LString ""))) (EApp (EVar "Path.normalize") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "realPathIn") (EFieldAccess (EVar "scope") "real")) (ELit (LString "."))))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "")))))))
(DTypeSig false "mintAt" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleId") (TyCon "String"))))))))
(DFunDef false "mintAt" ((PVar "scope") (PVar "cPath") (PVar "at")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "home") (PVar "cRoot"))) (ETuple (EApp (EApp (EApp (EVar "spelledOrFile") (EVar "scope")) (EVar "cPath")) (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "at")))) (EVar "cRoot")))) (EApp (EApp (EVar "fileHome") (EVar "scope")) (EVar "at"))))
(DTypeSig false "fileHome" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleHome") (TyCon "String"))))))
(DFunDef false "fileHome" ((PVar "scope") (PVar "at")) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "c")) (EApp (EApp (EVar "underDir") (EVar "c")) (EVar "at")))) (EApp (EVar "toList") (EFieldAccess (EVar "scope") "stdlibRoot"))) (arm (PCon "Some" (PVar "cStdlib")) () (EApp (EVar "Some") (ETuple (EVar "StdlibHome") (EVar "cStdlib")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "search") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "outerOf") (EVar "at"))) (EVar "None")) (EFieldAccess (EVar "scope") "searchRoots"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "fold") (EApp (EVar "innerPackageOf") (EVar "at"))) (EVar "None")) (EFieldAccess (EVar "scope") "packages")) (arm (PCon "Some" (PTuple (PVar "name") (PVar "cRoot"))) () (EIf (EApp (EApp (EVar "packageWins") (EVar "cRoot")) (EVar "search")) (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "DependencyHome") (EVar "name")) (EVar "cRoot")) (EVar "cRoot"))) (EApp (EApp (EVar "map") (EVar "rootHome")) (EVar "search")))) (arm (PCon "None") () (EApp (EApp (EVar "map") (EVar "rootHome")) (EVar "search")))))))))
(DTypeSig false "rootHome" (TyFun (TyCon "String") (TyTuple (TyCon "ModuleHome") (TyCon "String"))))
(DFunDef false "rootHome" ((PVar "r")) (ETuple (EApp (EVar "RootHome") (EVar "r")) (EVar "r")))
(DTypeSig false "packageWins" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "packageWins" (PWild (PCon "None")) (EVar "True"))
(DFunDef false "packageWins" ((PVar "cRoot") (PCon "Some" (PVar "r"))) (EBinOp ">" (EApp (EVar "stringLength") (EVar "cRoot")) (EApp (EVar "stringLength") (EVar "r"))))
(DTypeSig false "outerOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "outerOf" ((PVar "cPath") (PVar "best") (PVar "r")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "underDir") (EVar "r")) (EVar "cPath"))) (EVar "best") (EMatch (EVar "best") (arm (PCon "Some" (PVar "b")) () (EIf (EBinOp "<=" (EApp (EVar "stringLength") (EVar "b")) (EApp (EVar "stringLength") (EVar "r"))) (EVar "best") (EApp (EVar "Some") (EVar "r")))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "r"))))))
(DTypeSig false "innerPackageOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "innerPackageOf" ((PVar "cPath") (PVar "best") (PTuple (PVar "name") (PVar "cRoot"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "underDir") (EVar "cRoot")) (EVar "cPath"))) (EVar "best") (EMatch (EVar "best") (arm (PCon "Some" (PTuple PWild (PVar "b"))) () (EIf (EBinOp ">=" (EApp (EVar "stringLength") (EVar "b")) (EApp (EVar "stringLength") (EVar "cRoot"))) (EVar "best") (EApp (EVar "Some") (ETuple (EVar "name") (EVar "cRoot"))))) (arm (PCon "None") () (EApp (EVar "Some") (ETuple (EVar "name") (EVar "cRoot")))))))
(DTypeSig true "mintEntry" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ModuleId"))))))))
(DFunDef false "mintEntry" ((PVar "scope") (PVar "roots") (PVar "entry") (PVar "path") (PVar "root")) (EIf (EBinOp "||" (EBinOp "==" (EVar "entry") (EVar "stdinEntry")) (EApp (EVar "isNone") (EApp (EVar "entryDirectory") (EVar "entry")))) (EApp (EApp (EVar "ModuleAt") (EApp (EApp (EApp (EVar "entryHome") (EVar "scope")) (EVar "roots")) (EVar "entry"))) (EApp (EApp (EVar "segmentsBelow") (EVar "roots")) (EVar "entry"))) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "mintImported") (EVar "scope")) (EVar "path")) (EVar "root")))))
(DTypeSig false "entryHome" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ModuleHome"))))))
(DFunDef false "entryHome" ((PVar "scope") (PVar "roots0") (PVar "entry")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "RootHome") (ELit (LString "")))) (clause ((PCons (PVar "r") (PVar "rs"))) (EIf (EApp (EApp (EVar "entryUnder") (EVar "r")) (EVar "entry")) (EBlock (DoLet false false (PVar "cr") (EApp (EVar "canonicalOrSelf") (EVar "r"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "Some") (EVar "cr")) (EFieldAccess (EVar "scope") "stdlibRoot")) (EVar "StdlibHome") (EApp (EVar "RootHome") (EVar "cr"))))) (EApp (EVar "go") (EVar "rs")))))) (EApp (EVar "go") (EVar "roots0"))))
(DTypeSig false "spelledOrFile" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "ModuleId"))))))
(DFunDef false "spelledOrFile" ((PVar "scope") (PVar "cPath") (PVar "id")) (EIf (EApp (EApp (EApp (EVar "spellingTaken") (EVar "scope")) (EVar "cPath")) (EVar "id")) (EApp (EVar "ModuleFile") (EVar "cPath")) (EVar "id")))
(DTypeSig true "projectName" (TyFun (TyCon "MintScope") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "projectName" (PWild (PAs "id" (PCon "ModuleAt" PWild PWild))) (EApp (EVar "moduleKey") (EVar "id")))
(DFunDef false "projectName" ((PVar "scope") (PCon "ModuleFile" (PVar "cPath"))) (EBlock (DoLet false false (PVar "byFile") (EApp (EApp (EVar "relativeBetween") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EFieldAccess (EVar "scope") "searchRoots")))) (EVar "cPath"))) (DoExpr (EMatch (EApp (EApp (EVar "fileHome") (EVar "scope")) (EVar "cPath")) (arm (PCon "None") () (EVar "byFile")) (arm (PCon "Some" (PTuple (PVar "home") (PVar "cRoot"))) () (EBlock (DoLet false false (PVar "id") (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "cPath")))) (DoExpr (EIf (EApp (EApp (EApp (EVar "spellingShared") (EVar "scope")) (EVar "cPath")) (EVar "id")) (EVar "byFile") (EApp (EVar "moduleKey") (EVar "id"))))))))))
(DTypeSig true "noteStandIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "noteStandIn" ((PVar "stdlibDir") (PVar "key") (PVar "real")) (EBlock (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "real"))))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "mintScopeOf") (EVar "deps")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "real")))) (DoLet false false (PVar "cPath") (EApp (EVar "canonicalOrSelf") (EVar "real"))) (DoLet false false (PVar "id") (EApp (EApp (EVar "optionOr") (EApp (EVar "ModuleFile") (EVar "cPath"))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EVar "cPath"))))) (DoExpr (EApp (EApp (EVar "noteLoadedName") (EVar "key")) (EApp (EApp (EVar "projectName") (EVar "scope")) (EVar "id"))))))
(DTypeSig false "spellingTaken" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "spellingTaken" (PWild PWild (PCon "ModuleFile" PWild)) (EVar "False"))
(DFunDef false "spellingTaken" ((PVar "scope") (PVar "cPath") (PCon "ModuleAt" (PVar "home") (PVar "segments"))) (EBinOp "||" (EBinOp "&&" (EBinOp "/=" (EVar "home") (EVar "StdlibHome")) (EApp (EApp (EVar "stdlibHas") (EFieldAccess (EVar "scope") "stdlibRoot")) (EApp (EVar "moduleKey") (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EVar "segments"))))) (EApp (EApp (EApp (EVar "spellingShared") (EVar "scope")) (EVar "cPath")) (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EVar "segments")))))
(DTypeSig false "spellingShared" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "spellingShared" (PWild PWild (PCon "ModuleFile" PWild)) (EVar "False"))
(DFunDef false "spellingShared" ((PVar "scope") (PVar "cPath") (PCon "ModuleAt" (PVar "home") (PVar "segments"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "seg")) (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "seg")))) (EVar "segments")) (EApp (EVar "notPlainName") (EVar "home"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "homeSpellingTaken") (EFieldAccess (EVar "scope") "searchRoots")) (EFieldAccess (EVar "scope") "packages")) (EFieldAccess (EVar "scope") "depNames")) (EVar "cPath")) (EVar "home")) (EVar "segments"))))
(DTypeSig false "notPlainName" (TyFun (TyCon "ModuleHome") (TyCon "Bool")))
(DFunDef false "notPlainName" ((PCon "DependencyHome" (PVar "name") PWild)) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString ""))) (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "name"))) (EApp (EApp (EVar "Str.contains") (ELit (LString "/"))) (EVar "name"))))
(DFunDef false "notPlainName" (PWild) (EVar "False"))
(DTypeSig false "stdlibHas" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "stdlibHas" ((PCon "None") PWild) (EVar "False"))
(DFunDef false "stdlibHas" ((PCon "Some" (PVar "cStdlib")) (PVar "s")) (EApp (EVar "fileExists") (EApp (EApp (EVar "fileOfModuleId") (EVar "cStdlib")) (EVar "s"))))
(DTypeSig false "homeSpellingTaken" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "ModuleHome") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "homeSpellingTaken" ((PVar "roots") PWild (PVar "depNames") (PVar "cPath") (PCon "RootHome" (PVar "own")) (PVar "segments")) (EBinOp "||" (EApp (EApp (EVar "namesDependency") (EVar "depNames")) (EVar "segments")) (EApp (EApp (EVar "any") (EApp (EApp (EApp (EVar "otherRootHas") (EVar "own")) (EVar "cPath")) (EApp (EVar "joinDot") (EVar "segments")))) (EVar "roots"))))
(DFunDef false "homeSpellingTaken" (PWild (PVar "packages") PWild (PVar "cPath") (PCon "DependencyHome" (PVar "name") (PVar "own")) (PVar "segments")) (EApp (EApp (EVar "any") (EApp (EApp (EApp (EApp (EVar "otherPackageHas") (EVar "name")) (EVar "own")) (EVar "cPath")) (EApp (EVar "joinDot") (EVar "segments")))) (EVar "packages")))
(DFunDef false "homeSpellingTaken" (PWild PWild PWild PWild (PCon "StdlibHome") PWild) (EVar "False"))
(DTypeSig false "namesDependency" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "namesDependency" ((PVar "depNames") (PCons (PVar "first") (PCons PWild PWild))) (EApp (EApp (EVar "contains") (EVar "first")) (EVar "depNames")))
(DFunDef false "namesDependency" (PWild PWild) (EVar "False"))
(DTypeSig false "otherRootHas" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "otherRootHas" ((PVar "own") (PVar "cPath") (PVar "s") (PVar "r")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "r") (EVar "own")) (EApp (EVar "not") (EApp (EApp (EVar "underDir") (EVar "own")) (EVar "r")))) (EApp (EApp (EApp (EVar "holdsOtherFile") (EVar "cPath")) (EVar "s")) (EVar "r"))))
(DTypeSig true "holdsOtherFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "holdsOtherFile" ((PVar "cPath") (PVar "s") (PVar "r")) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "fileOfModuleId") (EVar "r")) (EVar "s"))) (DoExpr (EBinOp "&&" (EApp (EVar "fileExists") (EVar "p")) (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EVar "p")) (EVar "cPath"))))))
(DTypeSig false "otherPackageHas" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "otherPackageHas" ((PVar "name") (PVar "own") (PVar "cPath") (PVar "s") (PTuple (PVar "n") (PVar "r"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "name")) (EBinOp "/=" (EVar "r") (EVar "own"))) (EApp (EApp (EApp (EVar "holdsOtherFile") (EVar "cPath")) (EVar "s")) (EVar "r"))))
(DTypeSig true "canonicalPathId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "canonicalPathId" ((PVar "deps") (PVar "roots") (PVar "path")) (EApp (EApp (EApp (EVar "canonicalPathIds") (EVar "deps")) (EVar "roots")) (EVar "path")))
(DTypeSig true "canonicalPathIds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "canonicalPathIds" ((PVar "deps") (PVar "roots")) (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EVar "mintScopeOf") (EVar "deps")) (EVar "roots"))) (DoExpr (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "cPath") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoLet false false (PVar "minted") (EMatch (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EVar "cPath")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "Some") (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EVar "flatMap") (ELam ((PVar "root")) (EApp (EApp (EApp (EApp (EVar "mintSpelled") (EVar "scope")) (EVar "cPath")) (EVar "root")) (EVar "path")))) (EApp (EApp (EVar "find") (ELam ((PVar "root")) (EApp (EApp (EVar "underDir") (EVar "root")) (EVar "path")))) (EVar "roots")))))) (DoExpr (EApp (EVar "moduleKey") (EApp (EApp (EVar "optionOr") (EApp (EVar "ModuleFile") (EVar "cPath"))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "minted"))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "relativeBetween" false) (mem "canonicalOrSelf" false) (mem "RealPaths" false) (mem "newRealPaths" false) (mem "realPathIn" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "ModuleHome" true) (mem "ModuleId" true) (mem "moduleKey" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseAlias ("path") "Path"))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "startsWith" false) (mem "reverseL" false) (mem "joinDot" false) (mem "sortUniqS" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "stdinEntry" false) (mem "entryDirectory" false) (mem "entryUnder" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "noteLoadedName" false))))
(DUse false (UseGroup ("driver" "module_path") ((mem "fileOfModuleId" false) (mem "relUnderRoots" false) (mem "segmentsUnder" false) (mem "segmentsBelow" false) (mem "underDir" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRootOrSelf" false) (mem "targetSearchRoots" false))))
(DData Public "MintScope" () ((variant "MintScope" (ConNamed (field "stdlibRoot" (TyApp (TyCon "Option") (TyCon "String"))) (field "searchRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "packages" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "depNames" (TyApp (TyCon "List") (TyCon "String"))) (field "real" (TyCon "RealPaths"))))) ())
(DTypeSig false "mintScopeOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "MintScope")))))
(DFunDef false "mintScopeOf" () (EApp (EVar "mintScopeIn") (EApp (EVar "newRealPaths") (ELit LUnit))))
(DTypeSig true "mintScopeIn" (TyFun (TyCon "RealPaths") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "MintScope"))))))
(DFunDef false "mintScopeIn" ((PVar "real") (PVar "deps") (PVar "roots")) (EBlock (DoLet false false (PVar "decls") (EApp (EVar "dependencyDecls") (EVar "deps"))) (DoLet false false (PVar "cStdlib") (EMatch (EApp (EVar "reverseL") (EVar "roots")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "r") PWild) () (EApp (EVar "Some") (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "r")))))) (DoExpr (ERecordCreate "MintScope" ((fa "stdlibRoot" (EVar "cStdlib")) (fa "searchRoots" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EBinOp "/=" (EApp (EVar "Some") (EVar "r")) (EVar "cStdlib")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "realPathIn") (EVar "real"))) (EVar "roots")))) (fa "packages" (EApp (EVar "firstNamePerRoot") (EVar "decls"))) (fa "depNames" (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "decls")))) (fa "real" (EVar "real")))))))
(DTypeSig false "dependencyDecls" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "dependencyDecls" ((PVar "deps")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PTuple (PVar "name") (PVar "root")) (PVar "rest"))) (EBlock (DoLet false false (PVar "cRoot") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "cRoot")) (EVar "seen")) (arm (PCon "Some" PWild) () (EBinOp "::" (ETuple (EVar "name") (EVar "cRoot")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "name") (EVar "cRoot")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "cRoot")) (EVar "name")) (EVar "seen"))) (EBinOp "++" (EVar "rest") (EApp (EVar "readDeps") (EVar "root")))))))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "deps"))))
(DTypeSig false "firstNamePerRoot" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "firstNamePerRoot" ((PVar "decls")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PTuple (PVar "name") (PVar "cRoot")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "cRoot")) (EVar "seen")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest"))) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "name") (EVar "cRoot")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "cRoot")) (EVar "name")) (EVar "seen"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "decls"))))
(DTypeSig true "mintImported" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "ModuleId") (TyCon "String")))))))
(DFunDef false "mintImported" ((PVar "scope") (PVar "path") (PVar "owningRoot")) (EBlock (DoLet false false (PVar "cPath") (EApp (EApp (EVar "realPathIn") (EFieldAccess (EVar "scope") "real")) (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EVar "cPath")) (arm (PCon "Some" (PVar "minted")) () (EVar "minted")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ETuple (EApp (EVar "ModuleFile") (EVar "cPath")) (EVar "owningRoot"))) (EApp (EApp (EApp (EApp (EVar "mintSpelled") (EVar "scope")) (EVar "cPath")) (EVar "owningRoot")) (EVar "path"))))))))
(DTypeSig false "mintSpelled" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleId") (TyCon "String")))))))))
(DFunDef false "mintSpelled" ((PVar "scope") (PVar "cPath") (PVar "root") (PVar "path")) (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EIf (EBinOp "||" (EApp (EApp (EVar "underDir") (EVar "root")) (EVar "path")) (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "realPathIn") (EFieldAccess (EVar "scope") "real")) (EVar "root")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "relUnderRoots") (EListLit (EVar "root"))) (EVar "path")))) (ELit (LString ""))) (EApp (EVar "Path.normalize") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "realPathIn") (EFieldAccess (EVar "scope") "real")) (ELit (LString "."))))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "")))))))
(DTypeSig false "mintAt" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleId") (TyCon "String"))))))))
(DFunDef false "mintAt" ((PVar "scope") (PVar "cPath") (PVar "at")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "home") (PVar "cRoot"))) (ETuple (EApp (EApp (EApp (EVar "spelledOrFile") (EVar "scope")) (EVar "cPath")) (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "at")))) (EVar "cRoot")))) (EApp (EApp (EVar "fileHome") (EVar "scope")) (EVar "at"))))
(DTypeSig false "fileHome" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleHome") (TyCon "String"))))))
(DFunDef false "fileHome" ((PVar "scope") (PVar "at")) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "c")) (EApp (EApp (EVar "underDir") (EVar "c")) (EVar "at")))) (EApp (EMethodRef "toList") (EFieldAccess (EVar "scope") "stdlibRoot"))) (arm (PCon "Some" (PVar "cStdlib")) () (EApp (EVar "Some") (ETuple (EVar "StdlibHome") (EVar "cStdlib")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "search") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "outerOf") (EVar "at"))) (EVar "None")) (EFieldAccess (EVar "scope") "searchRoots"))) (DoExpr (EMatch (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "innerPackageOf") (EVar "at"))) (EVar "None")) (EFieldAccess (EVar "scope") "packages")) (arm (PCon "Some" (PTuple (PVar "name") (PVar "cRoot"))) () (EIf (EApp (EApp (EVar "packageWins") (EVar "cRoot")) (EVar "search")) (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "DependencyHome") (EVar "name")) (EVar "cRoot")) (EVar "cRoot"))) (EApp (EApp (EMethodRef "map") (EVar "rootHome")) (EVar "search")))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (EVar "rootHome")) (EVar "search")))))))))
(DTypeSig false "rootHome" (TyFun (TyCon "String") (TyTuple (TyCon "ModuleHome") (TyCon "String"))))
(DFunDef false "rootHome" ((PVar "r")) (ETuple (EApp (EVar "RootHome") (EVar "r")) (EVar "r")))
(DTypeSig false "packageWins" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "packageWins" (PWild (PCon "None")) (EVar "True"))
(DFunDef false "packageWins" ((PVar "cRoot") (PCon "Some" (PVar "r"))) (EBinOp ">" (EApp (EVar "stringLength") (EVar "cRoot")) (EApp (EVar "stringLength") (EVar "r"))))
(DTypeSig false "outerOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "outerOf" ((PVar "cPath") (PVar "best") (PVar "r")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "underDir") (EVar "r")) (EVar "cPath"))) (EVar "best") (EMatch (EVar "best") (arm (PCon "Some" (PVar "b")) () (EIf (EBinOp "<=" (EApp (EVar "stringLength") (EVar "b")) (EApp (EVar "stringLength") (EVar "r"))) (EVar "best") (EApp (EVar "Some") (EVar "r")))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "r"))))))
(DTypeSig false "innerPackageOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "innerPackageOf" ((PVar "cPath") (PVar "best") (PTuple (PVar "name") (PVar "cRoot"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "underDir") (EVar "cRoot")) (EVar "cPath"))) (EVar "best") (EMatch (EVar "best") (arm (PCon "Some" (PTuple PWild (PVar "b"))) () (EIf (EBinOp ">=" (EApp (EVar "stringLength") (EVar "b")) (EApp (EVar "stringLength") (EVar "cRoot"))) (EVar "best") (EApp (EVar "Some") (ETuple (EVar "name") (EVar "cRoot"))))) (arm (PCon "None") () (EApp (EVar "Some") (ETuple (EVar "name") (EVar "cRoot")))))))
(DTypeSig true "mintEntry" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ModuleId"))))))))
(DFunDef false "mintEntry" ((PVar "scope") (PVar "roots") (PVar "entry") (PVar "path") (PVar "root")) (EIf (EBinOp "||" (EBinOp "==" (EVar "entry") (EVar "stdinEntry")) (EApp (EVar "isNone") (EApp (EVar "entryDirectory") (EVar "entry")))) (EApp (EApp (EVar "ModuleAt") (EApp (EApp (EApp (EVar "entryHome") (EVar "scope")) (EVar "roots")) (EVar "entry"))) (EApp (EApp (EVar "segmentsBelow") (EVar "roots")) (EVar "entry"))) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "mintImported") (EVar "scope")) (EVar "path")) (EVar "root")))))
(DTypeSig false "entryHome" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ModuleHome"))))))
(DFunDef false "entryHome" ((PVar "scope") (PVar "roots0") (PVar "entry")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "RootHome") (ELit (LString "")))) (clause ((PCons (PVar "r") (PVar "rs"))) (EIf (EApp (EApp (EVar "entryUnder") (EVar "r")) (EVar "entry")) (EBlock (DoLet false false (PVar "cr") (EApp (EVar "canonicalOrSelf") (EVar "r"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "Some") (EVar "cr")) (EFieldAccess (EVar "scope") "stdlibRoot")) (EVar "StdlibHome") (EApp (EVar "RootHome") (EVar "cr"))))) (EApp (EVar "go") (EVar "rs")))))) (EApp (EVar "go") (EVar "roots0"))))
(DTypeSig false "spelledOrFile" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "ModuleId"))))))
(DFunDef false "spelledOrFile" ((PVar "scope") (PVar "cPath") (PVar "id")) (EIf (EApp (EApp (EApp (EVar "spellingTaken") (EVar "scope")) (EVar "cPath")) (EVar "id")) (EApp (EVar "ModuleFile") (EVar "cPath")) (EVar "id")))
(DTypeSig true "projectName" (TyFun (TyCon "MintScope") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "projectName" (PWild (PAs "id" (PCon "ModuleAt" PWild PWild))) (EApp (EVar "moduleKey") (EVar "id")))
(DFunDef false "projectName" ((PVar "scope") (PCon "ModuleFile" (PVar "cPath"))) (EBlock (DoLet false false (PVar "byFile") (EApp (EApp (EVar "relativeBetween") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EFieldAccess (EVar "scope") "searchRoots")))) (EVar "cPath"))) (DoExpr (EMatch (EApp (EApp (EVar "fileHome") (EVar "scope")) (EVar "cPath")) (arm (PCon "None") () (EVar "byFile")) (arm (PCon "Some" (PTuple (PVar "home") (PVar "cRoot"))) () (EBlock (DoLet false false (PVar "id") (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "cPath")))) (DoExpr (EIf (EApp (EApp (EApp (EVar "spellingShared") (EVar "scope")) (EVar "cPath")) (EVar "id")) (EVar "byFile") (EApp (EVar "moduleKey") (EVar "id"))))))))))
(DTypeSig true "noteStandIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "noteStandIn" ((PVar "stdlibDir") (PVar "key") (PVar "real")) (EBlock (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "real"))))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "mintScopeOf") (EVar "deps")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "real")))) (DoLet false false (PVar "cPath") (EApp (EVar "canonicalOrSelf") (EVar "real"))) (DoLet false false (PVar "id") (EApp (EApp (EVar "optionOr") (EApp (EVar "ModuleFile") (EVar "cPath"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EVar "cPath"))))) (DoExpr (EApp (EApp (EVar "noteLoadedName") (EVar "key")) (EApp (EApp (EVar "projectName") (EVar "scope")) (EVar "id"))))))
(DTypeSig false "spellingTaken" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "spellingTaken" (PWild PWild (PCon "ModuleFile" PWild)) (EVar "False"))
(DFunDef false "spellingTaken" ((PVar "scope") (PVar "cPath") (PCon "ModuleAt" (PVar "home") (PVar "segments"))) (EBinOp "||" (EBinOp "&&" (EBinOp "/=" (EVar "home") (EVar "StdlibHome")) (EApp (EApp (EVar "stdlibHas") (EFieldAccess (EVar "scope") "stdlibRoot")) (EApp (EVar "moduleKey") (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EVar "segments"))))) (EApp (EApp (EApp (EVar "spellingShared") (EVar "scope")) (EVar "cPath")) (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EVar "segments")))))
(DTypeSig false "spellingShared" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "spellingShared" (PWild PWild (PCon "ModuleFile" PWild)) (EVar "False"))
(DFunDef false "spellingShared" ((PVar "scope") (PVar "cPath") (PCon "ModuleAt" (PVar "home") (PVar "segments"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "seg")) (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "seg")))) (EVar "segments")) (EApp (EVar "notPlainName") (EVar "home"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "homeSpellingTaken") (EFieldAccess (EVar "scope") "searchRoots")) (EFieldAccess (EVar "scope") "packages")) (EFieldAccess (EVar "scope") "depNames")) (EVar "cPath")) (EVar "home")) (EVar "segments"))))
(DTypeSig false "notPlainName" (TyFun (TyCon "ModuleHome") (TyCon "Bool")))
(DFunDef false "notPlainName" ((PCon "DependencyHome" (PVar "name") PWild)) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString ""))) (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "name"))) (EApp (EApp (EVar "Str.contains") (ELit (LString "/"))) (EVar "name"))))
(DFunDef false "notPlainName" (PWild) (EVar "False"))
(DTypeSig false "stdlibHas" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "stdlibHas" ((PCon "None") PWild) (EVar "False"))
(DFunDef false "stdlibHas" ((PCon "Some" (PVar "cStdlib")) (PVar "s")) (EApp (EVar "fileExists") (EApp (EApp (EVar "fileOfModuleId") (EVar "cStdlib")) (EVar "s"))))
(DTypeSig false "homeSpellingTaken" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "ModuleHome") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "homeSpellingTaken" ((PVar "roots") PWild (PVar "depNames") (PVar "cPath") (PCon "RootHome" (PVar "own")) (PVar "segments")) (EBinOp "||" (EApp (EApp (EVar "namesDependency") (EVar "depNames")) (EVar "segments")) (EApp (EApp (EDictApp "any") (EApp (EApp (EApp (EVar "otherRootHas") (EVar "own")) (EVar "cPath")) (EApp (EVar "joinDot") (EVar "segments")))) (EVar "roots"))))
(DFunDef false "homeSpellingTaken" (PWild (PVar "packages") PWild (PVar "cPath") (PCon "DependencyHome" (PVar "name") (PVar "own")) (PVar "segments")) (EApp (EApp (EDictApp "any") (EApp (EApp (EApp (EApp (EVar "otherPackageHas") (EVar "name")) (EVar "own")) (EVar "cPath")) (EApp (EVar "joinDot") (EVar "segments")))) (EVar "packages")))
(DFunDef false "homeSpellingTaken" (PWild PWild PWild PWild (PCon "StdlibHome") PWild) (EVar "False"))
(DTypeSig false "namesDependency" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "namesDependency" ((PVar "depNames") (PCons (PVar "first") (PCons PWild PWild))) (EApp (EApp (EVar "contains") (EVar "first")) (EVar "depNames")))
(DFunDef false "namesDependency" (PWild PWild) (EVar "False"))
(DTypeSig false "otherRootHas" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "otherRootHas" ((PVar "own") (PVar "cPath") (PVar "s") (PVar "r")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "r") (EVar "own")) (EApp (EVar "not") (EApp (EApp (EVar "underDir") (EVar "own")) (EVar "r")))) (EApp (EApp (EApp (EVar "holdsOtherFile") (EVar "cPath")) (EVar "s")) (EVar "r"))))
(DTypeSig true "holdsOtherFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "holdsOtherFile" ((PVar "cPath") (PVar "s") (PVar "r")) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "fileOfModuleId") (EVar "r")) (EVar "s"))) (DoExpr (EBinOp "&&" (EApp (EVar "fileExists") (EVar "p")) (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EVar "p")) (EVar "cPath"))))))
(DTypeSig false "otherPackageHas" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "otherPackageHas" ((PVar "name") (PVar "own") (PVar "cPath") (PVar "s") (PTuple (PVar "n") (PVar "r"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "name")) (EBinOp "/=" (EVar "r") (EVar "own"))) (EApp (EApp (EApp (EVar "holdsOtherFile") (EVar "cPath")) (EVar "s")) (EVar "r"))))
(DTypeSig true "canonicalPathId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "canonicalPathId" ((PVar "deps") (PVar "roots") (PVar "path")) (EApp (EApp (EApp (EVar "canonicalPathIds") (EVar "deps")) (EVar "roots")) (EVar "path")))
(DTypeSig true "canonicalPathIds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "canonicalPathIds" ((PVar "deps") (PVar "roots")) (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EVar "mintScopeOf") (EVar "deps")) (EVar "roots"))) (DoExpr (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "cPath") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoLet false false (PVar "minted") (EMatch (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EVar "cPath")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "Some") (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "root")) (EApp (EApp (EApp (EApp (EVar "mintSpelled") (EVar "scope")) (EVar "cPath")) (EVar "root")) (EVar "path")))) (EApp (EApp (EDictApp "find") (ELam ((PVar "root")) (EApp (EApp (EVar "underDir") (EVar "root")) (EVar "path")))) (EVar "roots")))))) (DoExpr (EApp (EVar "moduleKey") (EApp (EApp (EVar "optionOr") (EApp (EVar "ModuleFile") (EVar "cPath"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "minted"))))))))))
