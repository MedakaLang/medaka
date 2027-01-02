# META
source_lines=384
stages=DESUGAR,MARK
# SOURCE
-- The faults the module walk raises at an import: one that resolves to nothing or
-- outside its package, one of a test module, and one that closes a cycle; with the
-- place of the import and what the words of the fault read from the disk
-- (`driver.import_fault_text.ImportNotes`).

import support.path.{
  dirOf, relativeBetween, stripMdk, canonicalOrSelf, RealPaths, realPathIn
}
import frontend.ast.{Decl(..), Loc}
import frontend.parser.{
  parseLocated,
}
import frontend.visibility.{useModId}
import driver.package_graph.{
  DepLine(..), DepSource(..), ImportTarget(..), PackageGraph, contextOf,
  declaredNamesOf, inDependency, packageCacheRoot, readDepLines, rootOverrides,
  rootPackageDir
}
import string as Str
import list.{last, take, unique}
import support.manifest.{manifestThere}
import support.util.{
  reverseL,
  startsWith,
  endsWith,
  joinWith,
  sortUniqS,
  testFileSuffix,
}

import driver.import_edges.{ImportEdge(..)}
import driver.import_fault_text.{
  ImportNotes(..), OtherRemedy(..), noImportNotes
}
import driver.load_error.{LoadError(..)}
import driver.load_records.{loadedSourceOf}
import driver.missing_module.{importWritten, moduleIdsUnder, spellingFromRoot}
import driver.module_mint.{holdsOtherFile}
import driver.module_path.{joinSlash, fileOfModuleId, splitDot}
import driver.package_names.{
  inFetchedCache, packageDirOf, packageNameIn, whyNotKey
}

-- The Loc of the first `DUse` (top-level or under `DAttrib`) importing module
-- id `mid`, or `None` if no such import appears in `decls`.
findImportLoc : String -> List Decl -> Option Loc
findImportLoc _ [] = None
findImportLoc mid ((DUse _ path loc) :: rest) =
  if useModId path == mid then Some loc else findImportLoc mid rest
findImportLoc mid ((DAttrib _ d) :: rest) = findImportLoc mid (d :: rest)
findImportLoc mid (_ :: rest) = findImportLoc mid rest

-- The cycle an import of [modId] closes: [stack] is the modules being visited, newest
-- first, so for `a` importing `b` importing `a` it is ["b", "a"] and the cycle
-- ["a", "b", "a"].
export
cycleChain : String -> List String -> List String
cycleChain modId stack = reverseL (takeTo modId stack) ++ [modId]

-- What to add to the cycle of a file that imports its own spelling, when
-- another search root holds a module of that name: the import was meant for
-- that one, and the nearer file took it.
export
selfImportClause : List String -> String -> String -> <IO> String
selfImportClause roots written file =
  match find (holdsOtherFile (canonicalOrSelf file) written) roots
    Some r =>
      "; `import \{written}` reads this file, not `\{fileOfModuleId r written}`: rename this file to import that module"
    None => ""

takeTo : String -> List String -> List String
takeTo _ [] = []
takeTo target (x :: xs) = if x == target then [x] else x :: takeTo target xs

export
joinArrow : List String -> String
joinArrow [] = ""
joinArrow [x] = x
joinArrow (x :: xs) = stringConcat [x, " → ", joinArrow xs]

-- Where an import edge points: the `import` written [written] inside the
-- module at [importer], as `(source, span)`.  The importer's source is
-- re-parsed with `parseLocated` because the plain loader's decls carry
-- placeholder locs.  `None` for the entry's own edge, or when no such import is
-- found.
export
importSiteOf : String -> String -> Option (String, Loc)
importSiteOf importer written = do
  src <- loadedSourceOf importer
  loc <- findImportLoc written (parseLocated src)
  Some (src, loc)

-- A module whose file is not `*_test.mdk` may not import one whose file is.
-- The decision reads the resolved files' real names, not the module id text,
-- so a symbolic link to a test file is a test file.  `importer` is "" only for
-- the entry's own visit, which has no importer.
export
testImportViolation : RealPaths -> String -> ImportEdge -> <IO> Option LoadError
testImportViolation real importer (EdgeTo { written, file }) =
  if importer == ""
    || not (isTestFile real file)
    || isTestFile real importer then
    None
  else
    Some
      (LoadTestImport
        "import `\{written}` in \{importer}: `\{written}` is a test module; only `*_test.mdk` files may import one. Move the shared code out of the test file."
        importer
        (importSiteOf importer written))
testImportViolation _ _ (EdgeMissing _ _ _ | EdgeToPrelude) = None

isTestFile : RealPaths -> String -> <IO> Bool
isTestFile real path = endsWith testFileSuffix (realPathIn real path)

-- What the wording of an import fault reads from the disk: the modules of the
-- package it names, or the packages involved when the importer does not declare
-- the one it names or reaches a file of another.  [stdlib] is the load's
-- stdlib root and [written] the import.
importNotes : Option String ->
  PackageGraph ->
  String ->
  String ->
  String ->
  ImportTarget ->
  <IO> ImportNotes
importNotes _ _ _ _ _ (NotInPackage _ root) =
  { noImportNotes | inModules = sortUniqS (moduleIdsUnder [] root "") }
importNotes _ graph importer root _ (Undeclared l) =
  let dir = importingPackageDir graph importer root
  { importerNotes dir |
    inDeclarer = Some (packageNameIn (dirOf l.dlManifest)),
    inPath = Some (pathFromManifest dir l),
  }
importNotes stdlib graph importer root _ (OtherPackage _ boundary) =
  let dir = importingPackageDir graph importer root
  let cBoundary = canonicalOrSelf boundary
  let name = packageNameIn boundary
  let isStdlib = map canonicalOrSelf stdlib == Some cBoundary
  let reach = ForeignReach { stdlib, graph, root, dir, boundary, name }
  { importerNotes dir |
    inPath = Some (relativeBetween (canonicalOrSelf dir) cBoundary),
    inOwner = if isStdlib then None else Some name,
    inRename = if isStdlib then None else renameStep reach,
    inRemedy = if isStdlib then NoRemedy else otherRemedy reach,
  }
importNotes _ _ importer root written NotFound = { noImportNotes |
  inImporter = Some (packageNameIn root),
  inRoot = Some root,
  inDeclares = unique (map (l => l.dlName) (readDepLines root)),
  inSpelling = spellingFromRoot root (dirOf importer) written written,
}
importNotes _ _ _ _ _ (Found _ _ | OwnName _ _) = noImportNotes

-- The notes naming the importer's package at [dir]: its name, directory and
-- manifest, which only the root package may not have.
importerNotes : String -> <IO> ImportNotes
importerNotes dir = { noImportNotes |
  inImporter = Some (packageNameIn dir),
  inRootDir = Some dir,
  inManifest = Some "\{dir}/medaka.toml",
  inHasManifest = manifestThere dir,
}

-- The directory of the package that holds the module [importer], which the
-- load found under [root].  A dependency's package is [root], which holds its
-- manifest; the entry's is that of the nearest manifest, if any.
importingPackageDir : PackageGraph -> String -> String -> <IO> String
importingPackageDir graph importer root =
  if importer == "" then
    root
  else
    let found = packageDirOf importer
    if inDependency graph root
      && canonicalOrSelf found /= canonicalOrSelf root then
      root
    else
      found

-- An import that reaches a file of another package: the load's stdlib root and graph, the
-- package at [dir] whose module imports, found under [root], and the package [name] at
-- [boundary] whose file it is.
export data ForeignReach = ForeignReach {
  stdlib : Option String,
  graph : PackageGraph,
  root : String,
  dir : String,
  boundary : String,
  name : String,
}

-- What the reader does about an import that reaches another package's file.  The first
-- of: the file is [dir]'s own; [dir] declares the package; [dir] is a fetched copy; the
-- package lies in a fetched copy; [dir]'s line is replaced by the root manifest's; the
-- name is [dir]'s own; the name is no key.
otherRemedy : ForeignReach -> <IO> OtherRemedy
otherRemedy reach =
  let ForeignReach { graph, root, dir, boundary, name, ... } = reach
  let cBoundary = canonicalOrSelf boundary
  let cDir = canonicalOrSelf dir
  let declared = declaredNamesOf (contextOf graph root)
  let declaredAs = find (kd => canonicalOrSelf (snd kd) == cBoundary) declared
  let cache = map canonicalOrSelf (packageCacheRoot ())
  let notKey = notKeyReason reach
  if cDir == cBoundary then
    OwnPackage
  else match declaredAs
    Some (k, _) => DeclaredAs k
    None =>
      if inFetchedCache cache cDir then
        FetchedImporter notKey
      else if inFetchedCache cache cBoundary then
        FetchedBoundary (fetchedKey cache declared cBoundary)
      else match overriddenLine graph cDir cBoundary
        Some (k, by, path) => Overridden k by path
        None =>
          if name == packageNameIn dir then
            SameName
          else match notKey
            None => AddLine
            Some _ => RenamePackage

-- Why the name of the package reached is no key for it in the importing package's manifest:
-- the manifest declares it already, or does not accept it (`keyAccepted`).
notKeyReason : ForeignReach -> <IO> Option String
notKeyReason (ForeignReach { stdlib, graph, root, dir, boundary, name }) =
  let taken = map fst (declaredNamesOf (contextOf graph root))
  whyNotKey
    stdlib
    dir
    (rootPackageDir graph)
    (canonicalOrSelf boundary)
    name
    taken

-- The step that renames the package reached, in its own manifest, when its name is no key
-- the importing package's manifest takes.
renameStep : ForeignReach -> <IO> Option String
renameStep reach =
  let ForeignReach { boundary, name, ... } = reach
  map
    (why =>
      "`\{name}` cannot be the key of that line: \{why}. Rename the package `\{name}` in \{boundary}/medaka.toml, then declare it under its new name.")
    (notKeyReason reach)

-- The name a package declares for the fetched copy that holds the canonical
-- directory [c]: the entry is the first two segments of [c] below the cache.
fetchedKey : Option String ->
  List (String, String) ->
  String ->
  <IO> Option String
fetchedKey None _ _ = None
fetchedKey (Some cache) declared c =
  let below = optionOr c (Str.stripPrefix "\{cache}/" c)
  let entry = "\{cache}/\{joinWith "/" (take 2 (Str.split "/" below))}"
  map fst (find (kd => canonicalOrSelf (snd kd) == entry) declared)

-- The root manifest's replacement of the line that the package at the
-- canonical directory [cDir] wrote for [cBoundary]: the key that line has, the
-- name of the root package and the path it gives the key.
overriddenLine : PackageGraph ->
  String ->
  String ->
  <IO> Option (String, String, String)
overriddenLine graph cDir cBoundary =
  map
    (pair => (
      (fst pair).dlName,
      packageNameIn (dirOf (snd pair).dlManifest),
      (snd pair).dlPath,
    ))
    (find
      (pair =>
        canonicalOrSelf (fst pair).dlRoot == cBoundary
          && canonicalOrSelf (dirOf (fst pair).dlManifest) == cDir)
      (rootOverrides graph))

-- The value to write in the manifest of the package at [dir] for the
-- dependency [l]: a git source as written, which names the same entry from any
-- manifest; the line's own path when it is absolute; else the way from [dir]
-- to the directory the line names.
pathFromManifest : String -> DepLine -> <IO> String
pathFromManifest dir l = match l.dlSource
  GitSource _ _ => l.dlPath
  _ =>
    if startsWith "/" l.dlPath then
      l.dlPath
    else
      relativeBetween (canonicalOrSelf dir) (canonicalOrSelf l.dlRoot)

-- The fault of the import [written] of [importer] that resolved to [target]
-- from the context of [root] rather than to a file.  An import from a module
-- of a dependency, or one that names a package, says in which package it
-- failed (`LoadImport`).  Otherwise a miss beside a file whose dotted name
-- spells the import says that file cannot be imported (`LoadNotImportable`),
-- and any other miss is an unknown module.
export
missingImport : PackageGraph ->
  List String ->
  String ->
  String ->
  String ->
  ImportTarget ->
  <IO> LoadError
missingImport _ _ importer written _ (OwnName name dir)
  | importer /= "" = ownNameImport importer written name dir
missingImport graph roots importer written root target
  | isReached target || inDependency graph root =
    packageImportFault (last roots) graph importer written root target
  | otherwise = match notImportableFile importer (root :: roots) written
    None => LoadUnknownModule written importer (importSiteOf importer written)
    Some file =>
      LoadNotImportable
        (notImportableMessage written file)
        importer
        (importSiteOf importer written)

-- Whether an import that resolved to [target] leads to a file or names a package.
isReached : ImportTarget -> Bool
isReached (NotFound | OwnName _ _) = False
isReached _ = True

-- The fault of an import of [importer] that starts with [name], its own package's
-- name, and reads no file: [mid] is the module it reads, which for an `import a.b.c`
-- leaves out the last segment ([importWritten]).
ownNameImport : String -> String -> String -> String -> <IO> LoadError
ownNameImport importer mid name dir =
  let site = importSiteOf importer mid
  let written =
    option mid ((src, _) => importWritten mid (parseLocated src)) site
  let below m = Str.stripPrefix "\{name}." m
  let holds m = any (m => fileExists (fileOfModuleId dir m)) (below m)
  let spelled = if holds written || holds mid then below written else None
  LoadImport written importer (OwnName name dir) site { noImportNotes |
    inModules = sortUniqS (moduleIdsUnder [] dir ""),
    inSpelling = map (s => (s, None)) spelled,
  }

-- [stdlib] is the load's stdlib root, the last of its roots.
packageImportFault : Option String ->
  PackageGraph ->
  String ->
  String ->
  String ->
  ImportTarget ->
  <IO> LoadError
packageImportFault stdlib graph importer written root target =
  LoadImport
    written
    importer
    target
    (importSiteOf importer written)
    (importNotes stdlib graph importer root written target)

-- An import of `m` that found no module, from a module (not the entry): the
-- first file under `roots` whose path spells `m` with a dot kept in a name,
-- such as `a.b.mdk` or `a.b/c.mdk` for `a.b.c`.  Such a file is never a
-- module an import can name, because a name with a dot in it is not an
-- identifier, so the miss says so instead of only that the module is unknown.
notImportableFile : String -> List String -> String -> <IO> Option String
notImportableFile "" _ _ = None
notImportableFile _ roots m = map (rel => "\{rel}.mdk") (start (splitDot m))
  where
    start [] = None
    start (first :: rest) = go first rest
    -- `path` is the spelling so far; each remaining dot is a directory step
    -- or a dot kept in a name.  A directory step is taken only from a
    -- directory some root holds, so the walk follows what exists, not every
    -- spelling of the import.
    go path [] =
      if Str.contains "." path && inSomeRoot "\{path}.mdk" then
        Some path
      else
        None
    go path (seg :: segs) =
      let viaDir = if inSomeRoot path then go "\{path}/\{seg}" segs else None
      match viaDir
        Some rel => Some rel
        None => go "\{path}.\{seg}" segs
    inSomeRoot rel = any (r => fileExists "\{r}/\{rel}") roots

notImportableMessage : String -> String -> String
notImportableMessage m file =
  let name = find (Str.contains ".") (Str.split "/" (stripMdk file))
  "unknown module `\{m}`: `\{file}` cannot be imported because `\{optionOr m name}` is not an identifier; move it to `\{joinSlash (splitDot m)}.mdk`"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "relativeBetween" false) (mem "stripMdk" false) (mem "canonicalOrSelf" false) (mem "RealPaths" false) (mem "realPathIn" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocated" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "DepLine" true) (mem "DepSource" true) (mem "ImportTarget" true) (mem "PackageGraph" false) (mem "contextOf" false) (mem "declaredNamesOf" false) (mem "inDependency" false) (mem "packageCacheRoot" false) (mem "readDepLines" false) (mem "rootOverrides" false) (mem "rootPackageDir" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "manifestThere" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "startsWith" false) (mem "endsWith" false) (mem "joinWith" false) (mem "sortUniqS" false) (mem "testFileSuffix" false))))
(DUse false (UseGroup ("driver" "import_edges") ((mem "ImportEdge" true))))
(DUse false (UseGroup ("driver" "import_fault_text") ((mem "ImportNotes" true) (mem "OtherRemedy" true) (mem "noImportNotes" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "LoadError" true))))
(DUse false (UseGroup ("driver" "load_records") ((mem "loadedSourceOf" false))))
(DUse false (UseGroup ("driver" "missing_module") ((mem "importWritten" false) (mem "moduleIdsUnder" false) (mem "spellingFromRoot" false))))
(DUse false (UseGroup ("driver" "module_mint") ((mem "holdsOtherFile" false))))
(DUse false (UseGroup ("driver" "module_path") ((mem "joinSlash" false) (mem "fileOfModuleId" false) (mem "splitDot" false))))
(DUse false (UseGroup ("driver" "package_names") ((mem "inFetchedCache" false) (mem "packageDirOf" false) (mem "packageNameIn" false) (mem "whyNotKey" false))))
(DTypeSig false "findImportLoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "findImportLoc" (PWild (PList)) (EVar "None"))
(DFunDef false "findImportLoc" ((PVar "mid") (PCons (PCon "DUse" PWild (PVar "path") (PVar "loc")) (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (EVar "mid")) (EApp (EVar "Some") (EVar "loc")) (EApp (EApp (EVar "findImportLoc") (EVar "mid")) (EVar "rest"))))
(DFunDef false "findImportLoc" ((PVar "mid") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "findImportLoc") (EVar "mid")) (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "findImportLoc" ((PVar "mid") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "findImportLoc") (EVar "mid")) (EVar "rest")))
(DTypeSig true "cycleChain" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "cycleChain" ((PVar "modId") (PVar "stack")) (EBinOp "++" (EApp (EVar "reverseL") (EApp (EApp (EVar "takeTo") (EVar "modId")) (EVar "stack"))) (EListLit (EVar "modId"))))
(DTypeSig true "selfImportClause" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "selfImportClause" ((PVar "roots") (PVar "written") (PVar "file")) (EMatch (EApp (EApp (EVar "find") (EApp (EApp (EVar "holdsOtherFile") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (EVar "written"))) (EVar "roots")) (arm (PCon "Some" (PVar "r")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; `import ")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` reads this file, not `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "fileOfModuleId") (EVar "r")) (EVar "written")))) (ELit (LString "`: rename this file to import that module")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "takeTo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "takeTo" (PWild (PList)) (EListLit))
(DFunDef false "takeTo" ((PVar "target") (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "==" (EVar "x") (EVar "target")) (EListLit (EVar "x")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "takeTo") (EVar "target")) (EVar "xs")))))
(DTypeSig true "joinArrow" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinArrow" ((PList)) (ELit (LString "")))
(DFunDef false "joinArrow" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "joinArrow" ((PCons (PVar "x") (PVar "xs"))) (EApp (EVar "stringConcat") (EListLit (EVar "x") (ELit (LString " → ")) (EApp (EVar "joinArrow") (EVar "xs")))))
(DTypeSig true "importSiteOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "importSiteOf" ((PVar "importer") (PVar "written")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "loadedSourceOf") (EVar "importer"))) (ELam ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "findImportLoc") (EVar "written")) (EApp (EVar "parseLocated") (EVar "src")))) (ELam ((PVar "loc")) (EApp (EVar "Some") (ETuple (EVar "src") (EVar "loc"))))))))
(DTypeSig true "testImportViolation" (TyFun (TyCon "RealPaths") (TyFun (TyCon "String") (TyFun (TyCon "ImportEdge") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LoadError")))))))
(DFunDef false "testImportViolation" ((PVar "real") (PVar "importer") (PRec "EdgeTo" ((rf "written" None) (rf "file" None)) false)) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "importer") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "isTestFile") (EVar "real")) (EVar "file")))) (EApp (EApp (EVar "isTestFile") (EVar "real")) (EVar "importer"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "LoadTestImport") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` in "))) (EApp (EVar "$core.display") (EVar "importer"))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` is a test module; only `*_test.mdk` files may import one. Move the shared code out of the test file.")))) (EVar "importer")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written"))))))
(DFunDef false "testImportViolation" (PWild PWild (POr (PCon "EdgeMissing" PWild PWild PWild) (PCon "EdgeToPrelude"))) (EVar "None"))
(DTypeSig false "isTestFile" (TyFun (TyCon "RealPaths") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "isTestFile" ((PVar "real") (PVar "path")) (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "path"))))
(DTypeSig false "importNotes" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportTarget") (TyEffect ("IO") None (TyCon "ImportNotes")))))))))
(DFunDef false "importNotes" (PWild PWild PWild PWild PWild (PCon "NotInPackage" PWild (PVar "root"))) (ERecordUpdate (EVar "noImportNotes") ((fa "inModules" (EApp (EVar "sortUniqS") (EApp (EApp (EApp (EVar "moduleIdsUnder") (EListLit)) (EVar "root")) (ELit (LString ""))))))))
(DFunDef false "importNotes" (PWild (PVar "graph") (PVar "importer") (PVar "root") PWild (PCon "Undeclared" (PVar "l"))) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EApp (EVar "importingPackageDir") (EVar "graph")) (EVar "importer")) (EVar "root"))) (DoExpr (ERecordUpdate (EApp (EVar "importerNotes") (EVar "dir")) ((fa "inDeclarer" (EApp (EVar "Some") (EApp (EVar "packageNameIn") (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest"))))) (fa "inPath" (EApp (EVar "Some") (EApp (EApp (EVar "pathFromManifest") (EVar "dir")) (EVar "l")))))))))
(DFunDef false "importNotes" ((PVar "stdlib") (PVar "graph") (PVar "importer") (PVar "root") PWild (PCon "OtherPackage" PWild (PVar "boundary"))) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EApp (EVar "importingPackageDir") (EVar "graph")) (EVar "importer")) (EVar "root"))) (DoLet false false (PVar "cBoundary") (EApp (EVar "canonicalOrSelf") (EVar "boundary"))) (DoLet false false (PVar "name") (EApp (EVar "packageNameIn") (EVar "boundary"))) (DoLet false false (PVar "isStdlib") (EBinOp "==" (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EVar "stdlib")) (EApp (EVar "Some") (EVar "cBoundary")))) (DoLet false false (PVar "reach") (ERecordCreate "ForeignReach" ((fa "stdlib" (EVar "stdlib")) (fa "graph" (EVar "graph")) (fa "root" (EVar "root")) (fa "dir" (EVar "dir")) (fa "boundary" (EVar "boundary")) (fa "name" (EVar "name"))))) (DoExpr (ERecordUpdate (EApp (EVar "importerNotes") (EVar "dir")) ((fa "inPath" (EApp (EVar "Some") (EApp (EApp (EVar "relativeBetween") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (EVar "cBoundary")))) (fa "inOwner" (EIf (EVar "isStdlib") (EVar "None") (EApp (EVar "Some") (EVar "name")))) (fa "inRename" (EIf (EVar "isStdlib") (EVar "None") (EApp (EVar "renameStep") (EVar "reach")))) (fa "inRemedy" (EIf (EVar "isStdlib") (EVar "NoRemedy") (EApp (EVar "otherRemedy") (EVar "reach")))))))))
(DFunDef false "importNotes" (PWild PWild (PVar "importer") (PVar "root") (PVar "written") (PCon "NotFound")) (ERecordUpdate (EVar "noImportNotes") ((fa "inImporter" (EApp (EVar "Some") (EApp (EVar "packageNameIn") (EVar "root")))) (fa "inRoot" (EApp (EVar "Some") (EVar "root"))) (fa "inDeclares" (EApp (EVar "unique") (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "dlName"))) (EApp (EVar "readDepLines") (EVar "root"))))) (fa "inSpelling" (EApp (EApp (EApp (EApp (EVar "spellingFromRoot") (EVar "root")) (EApp (EVar "dirOf") (EVar "importer"))) (EVar "written")) (EVar "written"))))))
(DFunDef false "importNotes" (PWild PWild PWild PWild PWild (POr (PCon "Found" PWild PWild) (PCon "OwnName" PWild PWild))) (EVar "noImportNotes"))
(DTypeSig false "importerNotes" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportNotes"))))
(DFunDef false "importerNotes" ((PVar "dir")) (ERecordUpdate (EVar "noImportNotes") ((fa "inImporter" (EApp (EVar "Some") (EApp (EVar "packageNameIn") (EVar "dir")))) (fa "inRootDir" (EApp (EVar "Some") (EVar "dir"))) (fa "inManifest" (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml"))))) (fa "inHasManifest" (EApp (EVar "manifestThere") (EVar "dir"))))))
(DTypeSig false "importingPackageDir" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "importingPackageDir" ((PVar "graph") (PVar "importer") (PVar "root")) (EIf (EBinOp "==" (EVar "importer") (ELit (LString ""))) (EVar "root") (EBlock (DoLet false false (PVar "found") (EApp (EVar "packageDirOf") (EVar "importer"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "inDependency") (EVar "graph")) (EVar "root")) (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EVar "found")) (EApp (EVar "canonicalOrSelf") (EVar "root")))) (EVar "root") (EVar "found"))))))
(DData Abstract "ForeignReach" () ((variant "ForeignReach" (ConNamed (field "stdlib" (TyApp (TyCon "Option") (TyCon "String"))) (field "graph" (TyCon "PackageGraph")) (field "root" (TyCon "String")) (field "dir" (TyCon "String")) (field "boundary" (TyCon "String")) (field "name" (TyCon "String"))))) ())
(DTypeSig false "otherRemedy" (TyFun (TyCon "ForeignReach") (TyEffect ("IO") None (TyCon "OtherRemedy"))))
(DFunDef false "otherRemedy" ((PVar "reach")) (EBlock (DoLet false false (PRec "ForeignReach" ((rf "graph" None) (rf "root" None) (rf "dir" None) (rf "boundary" None) (rf "name" None)) true) (EVar "reach")) (DoLet false false (PVar "cBoundary") (EApp (EVar "canonicalOrSelf") (EVar "boundary"))) (DoLet false false (PVar "cDir") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoLet false false (PVar "declared") (EApp (EVar "declaredNamesOf") (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "root")))) (DoLet false false (PVar "declaredAs") (EApp (EApp (EVar "find") (ELam ((PVar "kd")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "snd") (EVar "kd"))) (EVar "cBoundary")))) (EVar "declared"))) (DoLet false false (PVar "cache") (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EApp (EVar "packageCacheRoot") (ELit LUnit)))) (DoLet false false (PVar "notKey") (EApp (EVar "notKeyReason") (EVar "reach"))) (DoExpr (EIf (EBinOp "==" (EVar "cDir") (EVar "cBoundary")) (EVar "OwnPackage") (EMatch (EVar "declaredAs") (arm (PCon "Some" (PTuple (PVar "k") PWild)) () (EApp (EVar "DeclaredAs") (EVar "k"))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "inFetchedCache") (EVar "cache")) (EVar "cDir")) (EApp (EVar "FetchedImporter") (EVar "notKey")) (EIf (EApp (EApp (EVar "inFetchedCache") (EVar "cache")) (EVar "cBoundary")) (EApp (EVar "FetchedBoundary") (EApp (EApp (EApp (EVar "fetchedKey") (EVar "cache")) (EVar "declared")) (EVar "cBoundary"))) (EMatch (EApp (EApp (EApp (EVar "overriddenLine") (EVar "graph")) (EVar "cDir")) (EVar "cBoundary")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "by") (PVar "path"))) () (EApp (EApp (EApp (EVar "Overridden") (EVar "k")) (EVar "by")) (EVar "path"))) (arm (PCon "None") () (EIf (EBinOp "==" (EVar "name") (EApp (EVar "packageNameIn") (EVar "dir"))) (EVar "SameName") (EMatch (EVar "notKey") (arm (PCon "None") () (EVar "AddLine")) (arm (PCon "Some" PWild) () (EVar "RenamePackage"))))))))))))))
(DTypeSig false "notKeyReason" (TyFun (TyCon "ForeignReach") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "notKeyReason" ((PRec "ForeignReach" ((rf "stdlib" None) (rf "graph" None) (rf "root" None) (rf "dir" None) (rf "boundary" None) (rf "name" None)) false)) (EBlock (DoLet false false (PVar "taken") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "declaredNamesOf") (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "root"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whyNotKey") (EVar "stdlib")) (EVar "dir")) (EApp (EVar "rootPackageDir") (EVar "graph"))) (EApp (EVar "canonicalOrSelf") (EVar "boundary"))) (EVar "name")) (EVar "taken")))))
(DTypeSig false "renameStep" (TyFun (TyCon "ForeignReach") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "renameStep" ((PVar "reach")) (EBlock (DoLet false false (PRec "ForeignReach" ((rf "boundary" None) (rf "name" None)) true) (EVar "reach")) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` cannot be the key of that line: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ". Rename the package `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` in "))) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "/medaka.toml, then declare it under its new name."))))) (EApp (EVar "notKeyReason") (EVar "reach"))))))
(DTypeSig false "fetchedKey" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "fetchedKey" ((PCon "None") PWild PWild) (EVar "None"))
(DFunDef false "fetchedKey" ((PCon "Some" (PVar "cache")) (PVar "declared") (PVar "c")) (EBlock (DoLet false false (PVar "below") (EApp (EApp (EVar "optionOr") (EVar "c")) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "/")))) (EVar "c")))) (DoLet false false (PVar "entry") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EApp (EApp (EVar "take") (ELit (LInt 2))) (EApp (EApp (EVar "Str.split") (ELit (LString "/"))) (EVar "below")))))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "find") (ELam ((PVar "kd")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "snd") (EVar "kd"))) (EVar "entry")))) (EVar "declared"))))))
(DTypeSig false "overriddenLine" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "overriddenLine" ((PVar "graph") (PVar "cDir") (PVar "cBoundary")) (EApp (EApp (EVar "map") (ELam ((PVar "pair")) (ETuple (EFieldAccess (EApp (EVar "fst") (EVar "pair")) "dlName") (EApp (EVar "packageNameIn") (EApp (EVar "dirOf") (EFieldAccess (EApp (EVar "snd") (EVar "pair")) "dlManifest"))) (EFieldAccess (EApp (EVar "snd") (EVar "pair")) "dlPath")))) (EApp (EApp (EVar "find") (ELam ((PVar "pair")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EFieldAccess (EApp (EVar "fst") (EVar "pair")) "dlRoot")) (EVar "cBoundary")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EFieldAccess (EApp (EVar "fst") (EVar "pair")) "dlManifest"))) (EVar "cDir"))))) (EApp (EVar "rootOverrides") (EVar "graph")))))
(DTypeSig false "pathFromManifest" (TyFun (TyCon "String") (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "pathFromManifest" ((PVar "dir") (PVar "l")) (EMatch (EFieldAccess (EVar "l") "dlSource") (arm (PCon "GitSource" PWild PWild) () (EFieldAccess (EVar "l") "dlPath")) (arm PWild () (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EFieldAccess (EVar "l") "dlPath")) (EFieldAccess (EVar "l") "dlPath") (EApp (EApp (EVar "relativeBetween") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot")))))))
(DTypeSig true "missingImport" (TyFun (TyCon "PackageGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportTarget") (TyEffect ("IO") None (TyCon "LoadError")))))))))
(DFunDef false "missingImport" (PWild PWild (PVar "importer") (PVar "written") PWild (PCon "OwnName" (PVar "name") (PVar "dir"))) (EIf (EBinOp "/=" (EVar "importer") (ELit (LString ""))) (EApp (EApp (EApp (EApp (EVar "ownNameImport") (EVar "importer")) (EVar "written")) (EVar "name")) (EVar "dir")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "missingImport" ((PVar "graph") (PVar "roots") (PVar "importer") (PVar "written") (PVar "root") (PVar "target")) (EIf (EBinOp "||" (EApp (EVar "isReached") (EVar "target")) (EApp (EApp (EVar "inDependency") (EVar "graph")) (EVar "root"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "packageImportFault") (EApp (EVar "last") (EVar "roots"))) (EVar "graph")) (EVar "importer")) (EVar "written")) (EVar "root")) (EVar "target")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "notImportableFile") (EVar "importer")) (EBinOp "::" (EVar "root") (EVar "roots"))) (EVar "written")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "LoadUnknownModule") (EVar "written")) (EVar "importer")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written")))) (arm (PCon "Some" (PVar "file")) () (EApp (EApp (EApp (EVar "LoadNotImportable") (EApp (EApp (EVar "notImportableMessage") (EVar "written")) (EVar "file"))) (EVar "importer")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isReached" (TyFun (TyCon "ImportTarget") (TyCon "Bool")))
(DFunDef false "isReached" ((POr (PCon "NotFound") (PCon "OwnName" PWild PWild))) (EVar "False"))
(DFunDef false "isReached" (PWild) (EVar "True"))
(DTypeSig false "ownNameImport" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "LoadError")))))))
(DFunDef false "ownNameImport" ((PVar "importer") (PVar "mid") (PVar "name") (PVar "dir")) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "mid"))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EVar "option") (EVar "mid")) (ELam ((PTuple (PVar "src") PWild)) (EApp (EApp (EVar "importWritten") (EVar "mid")) (EApp (EVar "parseLocated") (EVar "src"))))) (EVar "site"))) (DoLet false true (PVar "below") (ELam ((PVar "m")) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".")))) (EVar "m")))) (DoLet false true (PVar "holds") (ELam ((PVar "m")) (EApp (EApp (EVar "any") (ELam ((PVar "m")) (EApp (EVar "fileExists") (EApp (EApp (EVar "fileOfModuleId") (EVar "dir")) (EVar "m"))))) (EApp (EVar "below") (EVar "m"))))) (DoLet false false (PVar "spelled") (EIf (EBinOp "||" (EApp (EVar "holds") (EVar "written")) (EApp (EVar "holds") (EVar "mid"))) (EApp (EVar "below") (EVar "written")) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "LoadImport") (EVar "written")) (EVar "importer")) (EApp (EApp (EVar "OwnName") (EVar "name")) (EVar "dir"))) (EVar "site")) (ERecordUpdate (EVar "noImportNotes") ((fa "inModules" (EApp (EVar "sortUniqS") (EApp (EApp (EApp (EVar "moduleIdsUnder") (EListLit)) (EVar "dir")) (ELit (LString ""))))) (fa "inSpelling" (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EVar "s") (EVar "None")))) (EVar "spelled")))))))))
(DTypeSig false "packageImportFault" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportTarget") (TyEffect ("IO") None (TyCon "LoadError")))))))))
(DFunDef false "packageImportFault" ((PVar "stdlib") (PVar "graph") (PVar "importer") (PVar "written") (PVar "root") (PVar "target")) (EApp (EApp (EApp (EApp (EApp (EVar "LoadImport") (EVar "written")) (EVar "importer")) (EVar "target")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "importNotes") (EVar "stdlib")) (EVar "graph")) (EVar "importer")) (EVar "root")) (EVar "written")) (EVar "target"))))
(DTypeSig false "notImportableFile" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "notImportableFile" ((PLit (LString "")) PWild PWild) (EVar "None"))
(DFunDef false "notImportableFile" (PWild (PVar "roots") (PVar "m")) (ELetGroup ((lgb "start" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "first") (PVar "rest"))) (EApp (EApp (EVar "go") (EVar "first")) (EVar "rest")))) (lgb "go" (clause ((PVar "path") (PList)) (EIf (EBinOp "&&" (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "path")) (EApp (EVar "inSomeRoot") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ".mdk"))))) (EApp (EVar "Some") (EVar "path")) (EVar "None"))) (clause ((PVar "path") (PCons (PVar "seg") (PVar "segs"))) (EBlock (DoLet false false (PVar "viaDir") (EIf (EApp (EVar "inSomeRoot") (EVar "path")) (EApp (EApp (EVar "go") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString "")))) (EVar "segs")) (EVar "None"))) (DoExpr (EMatch (EVar "viaDir") (arm (PCon "Some" (PVar "rel")) () (EApp (EVar "Some") (EVar "rel"))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString "")))) (EVar "segs")))))))) (lgb "inSomeRoot" (clause ((PVar "rel")) (EApp (EApp (EVar "any") (ELam ((PVar "r")) (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString "")))))) (EVar "roots"))))) (EApp (EApp (EVar "map") (ELam ((PVar "rel")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString ".mdk"))))) (EApp (EVar "start") (EApp (EVar "splitDot") (EVar "m"))))))
(DTypeSig false "notImportableMessage" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "notImportableMessage" ((PVar "m") (PVar "file")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "find") (EApp (EVar "Str.contains") (ELit (LString ".")))) (EApp (EApp (EVar "Str.split") (ELit (LString "/"))) (EApp (EVar "stripMdk") (EVar "file"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "` cannot be imported because `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "m")) (EVar "name")))) (ELit (LString "` is not an identifier; move it to `"))) (EApp (EVar "$core.display") (EApp (EVar "joinSlash") (EApp (EVar "splitDot") (EVar "m"))))) (ELit (LString ".mdk`"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "relativeBetween" false) (mem "stripMdk" false) (mem "canonicalOrSelf" false) (mem "RealPaths" false) (mem "realPathIn" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocated" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "DepLine" true) (mem "DepSource" true) (mem "ImportTarget" true) (mem "PackageGraph" false) (mem "contextOf" false) (mem "declaredNamesOf" false) (mem "inDependency" false) (mem "packageCacheRoot" false) (mem "readDepLines" false) (mem "rootOverrides" false) (mem "rootPackageDir" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "manifestThere" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "startsWith" false) (mem "endsWith" false) (mem "joinWith" false) (mem "sortUniqS" false) (mem "testFileSuffix" false))))
(DUse false (UseGroup ("driver" "import_edges") ((mem "ImportEdge" true))))
(DUse false (UseGroup ("driver" "import_fault_text") ((mem "ImportNotes" true) (mem "OtherRemedy" true) (mem "noImportNotes" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "LoadError" true))))
(DUse false (UseGroup ("driver" "load_records") ((mem "loadedSourceOf" false))))
(DUse false (UseGroup ("driver" "missing_module") ((mem "importWritten" false) (mem "moduleIdsUnder" false) (mem "spellingFromRoot" false))))
(DUse false (UseGroup ("driver" "module_mint") ((mem "holdsOtherFile" false))))
(DUse false (UseGroup ("driver" "module_path") ((mem "joinSlash" false) (mem "fileOfModuleId" false) (mem "splitDot" false))))
(DUse false (UseGroup ("driver" "package_names") ((mem "inFetchedCache" false) (mem "packageDirOf" false) (mem "packageNameIn" false) (mem "whyNotKey" false))))
(DTypeSig false "findImportLoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "findImportLoc" (PWild (PList)) (EVar "None"))
(DFunDef false "findImportLoc" ((PVar "mid") (PCons (PCon "DUse" PWild (PVar "path") (PVar "loc")) (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (EVar "mid")) (EApp (EVar "Some") (EVar "loc")) (EApp (EApp (EVar "findImportLoc") (EVar "mid")) (EVar "rest"))))
(DFunDef false "findImportLoc" ((PVar "mid") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "findImportLoc") (EVar "mid")) (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "findImportLoc" ((PVar "mid") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "findImportLoc") (EVar "mid")) (EVar "rest")))
(DTypeSig true "cycleChain" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "cycleChain" ((PVar "modId") (PVar "stack")) (EBinOp "++" (EApp (EVar "reverseL") (EApp (EApp (EVar "takeTo") (EVar "modId")) (EVar "stack"))) (EListLit (EVar "modId"))))
(DTypeSig true "selfImportClause" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "selfImportClause" ((PVar "roots") (PVar "written") (PVar "file")) (EMatch (EApp (EApp (EDictApp "find") (EApp (EApp (EVar "holdsOtherFile") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (EVar "written"))) (EVar "roots")) (arm (PCon "Some" (PVar "r")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; `import ")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` reads this file, not `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "fileOfModuleId") (EVar "r")) (EVar "written")))) (ELit (LString "`: rename this file to import that module")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "takeTo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "takeTo" (PWild (PList)) (EListLit))
(DFunDef false "takeTo" ((PVar "target") (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "==" (EVar "x") (EVar "target")) (EListLit (EVar "x")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "takeTo") (EVar "target")) (EVar "xs")))))
(DTypeSig true "joinArrow" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinArrow" ((PList)) (ELit (LString "")))
(DFunDef false "joinArrow" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "joinArrow" ((PCons (PVar "x") (PVar "xs"))) (EApp (EVar "stringConcat") (EListLit (EVar "x") (ELit (LString " → ")) (EApp (EVar "joinArrow") (EVar "xs")))))
(DTypeSig true "importSiteOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "importSiteOf" ((PVar "importer") (PVar "written")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "loadedSourceOf") (EVar "importer"))) (ELam ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "findImportLoc") (EVar "written")) (EApp (EVar "parseLocated") (EVar "src")))) (ELam ((PVar "loc")) (EApp (EVar "Some") (ETuple (EVar "src") (EVar "loc"))))))))
(DTypeSig true "testImportViolation" (TyFun (TyCon "RealPaths") (TyFun (TyCon "String") (TyFun (TyCon "ImportEdge") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LoadError")))))))
(DFunDef false "testImportViolation" ((PVar "real") (PVar "importer") (PRec "EdgeTo" ((rf "written" None) (rf "file" None)) false)) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "importer") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "isTestFile") (EVar "real")) (EVar "file")))) (EApp (EApp (EVar "isTestFile") (EVar "real")) (EVar "importer"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "LoadTestImport") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` in "))) (EApp (EVar "$core.display") (EVar "importer"))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` is a test module; only `*_test.mdk` files may import one. Move the shared code out of the test file.")))) (EVar "importer")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written"))))))
(DFunDef false "testImportViolation" (PWild PWild (POr (PCon "EdgeMissing" PWild PWild PWild) (PCon "EdgeToPrelude"))) (EVar "None"))
(DTypeSig false "isTestFile" (TyFun (TyCon "RealPaths") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "isTestFile" ((PVar "real") (PVar "path")) (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "path"))))
(DTypeSig false "importNotes" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportTarget") (TyEffect ("IO") None (TyCon "ImportNotes")))))))))
(DFunDef false "importNotes" (PWild PWild PWild PWild PWild (PCon "NotInPackage" PWild (PVar "root"))) (ERecordUpdate (EVar "noImportNotes") ((fa "inModules" (EApp (EVar "sortUniqS") (EApp (EApp (EApp (EVar "moduleIdsUnder") (EListLit)) (EVar "root")) (ELit (LString ""))))))))
(DFunDef false "importNotes" (PWild (PVar "graph") (PVar "importer") (PVar "root") PWild (PCon "Undeclared" (PVar "l"))) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EApp (EVar "importingPackageDir") (EVar "graph")) (EVar "importer")) (EVar "root"))) (DoExpr (ERecordUpdate (EApp (EVar "importerNotes") (EVar "dir")) ((fa "inDeclarer" (EApp (EVar "Some") (EApp (EVar "packageNameIn") (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest"))))) (fa "inPath" (EApp (EVar "Some") (EApp (EApp (EVar "pathFromManifest") (EVar "dir")) (EVar "l")))))))))
(DFunDef false "importNotes" ((PVar "stdlib") (PVar "graph") (PVar "importer") (PVar "root") PWild (PCon "OtherPackage" PWild (PVar "boundary"))) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EApp (EVar "importingPackageDir") (EVar "graph")) (EVar "importer")) (EVar "root"))) (DoLet false false (PVar "cBoundary") (EApp (EVar "canonicalOrSelf") (EVar "boundary"))) (DoLet false false (PVar "name") (EApp (EVar "packageNameIn") (EVar "boundary"))) (DoLet false false (PVar "isStdlib") (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EVar "stdlib")) (EApp (EVar "Some") (EVar "cBoundary")))) (DoLet false false (PVar "reach") (ERecordCreate "ForeignReach" ((fa "stdlib" (EVar "stdlib")) (fa "graph" (EVar "graph")) (fa "root" (EVar "root")) (fa "dir" (EVar "dir")) (fa "boundary" (EVar "boundary")) (fa "name" (EVar "name"))))) (DoExpr (ERecordUpdate (EApp (EVar "importerNotes") (EVar "dir")) ((fa "inPath" (EApp (EVar "Some") (EApp (EApp (EVar "relativeBetween") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (EVar "cBoundary")))) (fa "inOwner" (EIf (EVar "isStdlib") (EVar "None") (EApp (EVar "Some") (EVar "name")))) (fa "inRename" (EIf (EVar "isStdlib") (EVar "None") (EApp (EVar "renameStep") (EVar "reach")))) (fa "inRemedy" (EIf (EVar "isStdlib") (EVar "NoRemedy") (EApp (EVar "otherRemedy") (EVar "reach")))))))))
(DFunDef false "importNotes" (PWild PWild (PVar "importer") (PVar "root") (PVar "written") (PCon "NotFound")) (ERecordUpdate (EVar "noImportNotes") ((fa "inImporter" (EApp (EVar "Some") (EApp (EVar "packageNameIn") (EVar "root")))) (fa "inRoot" (EApp (EVar "Some") (EVar "root"))) (fa "inDeclares" (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "dlName"))) (EApp (EVar "readDepLines") (EVar "root"))))) (fa "inSpelling" (EApp (EApp (EApp (EApp (EVar "spellingFromRoot") (EVar "root")) (EApp (EVar "dirOf") (EVar "importer"))) (EVar "written")) (EVar "written"))))))
(DFunDef false "importNotes" (PWild PWild PWild PWild PWild (POr (PCon "Found" PWild PWild) (PCon "OwnName" PWild PWild))) (EVar "noImportNotes"))
(DTypeSig false "importerNotes" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportNotes"))))
(DFunDef false "importerNotes" ((PVar "dir")) (ERecordUpdate (EVar "noImportNotes") ((fa "inImporter" (EApp (EVar "Some") (EApp (EVar "packageNameIn") (EVar "dir")))) (fa "inRootDir" (EApp (EVar "Some") (EVar "dir"))) (fa "inManifest" (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml"))))) (fa "inHasManifest" (EApp (EVar "manifestThere") (EVar "dir"))))))
(DTypeSig false "importingPackageDir" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "importingPackageDir" ((PVar "graph") (PVar "importer") (PVar "root")) (EIf (EBinOp "==" (EVar "importer") (ELit (LString ""))) (EVar "root") (EBlock (DoLet false false (PVar "found") (EApp (EVar "packageDirOf") (EVar "importer"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "inDependency") (EVar "graph")) (EVar "root")) (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EVar "found")) (EApp (EVar "canonicalOrSelf") (EVar "root")))) (EVar "root") (EVar "found"))))))
(DData Abstract "ForeignReach" () ((variant "ForeignReach" (ConNamed (field "stdlib" (TyApp (TyCon "Option") (TyCon "String"))) (field "graph" (TyCon "PackageGraph")) (field "root" (TyCon "String")) (field "dir" (TyCon "String")) (field "boundary" (TyCon "String")) (field "name" (TyCon "String"))))) ())
(DTypeSig false "otherRemedy" (TyFun (TyCon "ForeignReach") (TyEffect ("IO") None (TyCon "OtherRemedy"))))
(DFunDef false "otherRemedy" ((PVar "reach")) (EBlock (DoLet false false (PRec "ForeignReach" ((rf "graph" None) (rf "root" None) (rf "dir" None) (rf "boundary" None) (rf "name" None)) true) (EVar "reach")) (DoLet false false (PVar "cBoundary") (EApp (EVar "canonicalOrSelf") (EVar "boundary"))) (DoLet false false (PVar "cDir") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoLet false false (PVar "declared") (EApp (EVar "declaredNamesOf") (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "root")))) (DoLet false false (PVar "declaredAs") (EApp (EApp (EDictApp "find") (ELam ((PVar "kd")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "snd") (EVar "kd"))) (EVar "cBoundary")))) (EVar "declared"))) (DoLet false false (PVar "cache") (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EApp (EVar "packageCacheRoot") (ELit LUnit)))) (DoLet false false (PVar "notKey") (EApp (EVar "notKeyReason") (EVar "reach"))) (DoExpr (EIf (EBinOp "==" (EVar "cDir") (EVar "cBoundary")) (EVar "OwnPackage") (EMatch (EVar "declaredAs") (arm (PCon "Some" (PTuple (PVar "k") PWild)) () (EApp (EVar "DeclaredAs") (EVar "k"))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "inFetchedCache") (EVar "cache")) (EVar "cDir")) (EApp (EVar "FetchedImporter") (EVar "notKey")) (EIf (EApp (EApp (EVar "inFetchedCache") (EVar "cache")) (EVar "cBoundary")) (EApp (EVar "FetchedBoundary") (EApp (EApp (EApp (EVar "fetchedKey") (EVar "cache")) (EVar "declared")) (EVar "cBoundary"))) (EMatch (EApp (EApp (EApp (EVar "overriddenLine") (EVar "graph")) (EVar "cDir")) (EVar "cBoundary")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "by") (PVar "path"))) () (EApp (EApp (EApp (EVar "Overridden") (EVar "k")) (EVar "by")) (EVar "path"))) (arm (PCon "None") () (EIf (EBinOp "==" (EVar "name") (EApp (EVar "packageNameIn") (EVar "dir"))) (EVar "SameName") (EMatch (EVar "notKey") (arm (PCon "None") () (EVar "AddLine")) (arm (PCon "Some" PWild) () (EVar "RenamePackage"))))))))))))))
(DTypeSig false "notKeyReason" (TyFun (TyCon "ForeignReach") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "notKeyReason" ((PRec "ForeignReach" ((rf "stdlib" None) (rf "graph" None) (rf "root" None) (rf "dir" None) (rf "boundary" None) (rf "name" None)) false)) (EBlock (DoLet false false (PVar "taken") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "declaredNamesOf") (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "root"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whyNotKey") (EVar "stdlib")) (EVar "dir")) (EApp (EVar "rootPackageDir") (EVar "graph"))) (EApp (EVar "canonicalOrSelf") (EVar "boundary"))) (EVar "name")) (EVar "taken")))))
(DTypeSig false "renameStep" (TyFun (TyCon "ForeignReach") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "renameStep" ((PVar "reach")) (EBlock (DoLet false false (PRec "ForeignReach" ((rf "boundary" None) (rf "name" None)) true) (EVar "reach")) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` cannot be the key of that line: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ". Rename the package `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` in "))) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "/medaka.toml, then declare it under its new name."))))) (EApp (EVar "notKeyReason") (EVar "reach"))))))
(DTypeSig false "fetchedKey" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "fetchedKey" ((PCon "None") PWild PWild) (EVar "None"))
(DFunDef false "fetchedKey" ((PCon "Some" (PVar "cache")) (PVar "declared") (PVar "c")) (EBlock (DoLet false false (PVar "below") (EApp (EApp (EVar "optionOr") (EVar "c")) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "/")))) (EVar "c")))) (DoLet false false (PVar "entry") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EApp (EApp (EVar "take") (ELit (LInt 2))) (EApp (EApp (EVar "Str.split") (ELit (LString "/"))) (EVar "below")))))) (ELit (LString "")))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EDictApp "find") (ELam ((PVar "kd")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "snd") (EVar "kd"))) (EVar "entry")))) (EVar "declared"))))))
(DTypeSig false "overriddenLine" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "overriddenLine" ((PVar "graph") (PVar "cDir") (PVar "cBoundary")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "pair")) (ETuple (EFieldAccess (EApp (EVar "fst") (EVar "pair")) "dlName") (EApp (EVar "packageNameIn") (EApp (EVar "dirOf") (EFieldAccess (EApp (EVar "snd") (EVar "pair")) "dlManifest"))) (EFieldAccess (EApp (EVar "snd") (EVar "pair")) "dlPath")))) (EApp (EApp (EDictApp "find") (ELam ((PVar "pair")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EFieldAccess (EApp (EVar "fst") (EVar "pair")) "dlRoot")) (EVar "cBoundary")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EFieldAccess (EApp (EVar "fst") (EVar "pair")) "dlManifest"))) (EVar "cDir"))))) (EApp (EVar "rootOverrides") (EVar "graph")))))
(DTypeSig false "pathFromManifest" (TyFun (TyCon "String") (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "pathFromManifest" ((PVar "dir") (PVar "l")) (EMatch (EFieldAccess (EVar "l") "dlSource") (arm (PCon "GitSource" PWild PWild) () (EFieldAccess (EVar "l") "dlPath")) (arm PWild () (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EFieldAccess (EVar "l") "dlPath")) (EFieldAccess (EVar "l") "dlPath") (EApp (EApp (EVar "relativeBetween") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot")))))))
(DTypeSig true "missingImport" (TyFun (TyCon "PackageGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportTarget") (TyEffect ("IO") None (TyCon "LoadError")))))))))
(DFunDef false "missingImport" (PWild PWild (PVar "importer") (PVar "written") PWild (PCon "OwnName" (PVar "name") (PVar "dir"))) (EIf (EBinOp "/=" (EVar "importer") (ELit (LString ""))) (EApp (EApp (EApp (EApp (EVar "ownNameImport") (EVar "importer")) (EVar "written")) (EVar "name")) (EVar "dir")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "missingImport" ((PVar "graph") (PVar "roots") (PVar "importer") (PVar "written") (PVar "root") (PVar "target")) (EIf (EBinOp "||" (EApp (EVar "isReached") (EVar "target")) (EApp (EApp (EVar "inDependency") (EVar "graph")) (EVar "root"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "packageImportFault") (EApp (EVar "last") (EVar "roots"))) (EVar "graph")) (EVar "importer")) (EVar "written")) (EVar "root")) (EVar "target")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "notImportableFile") (EVar "importer")) (EBinOp "::" (EVar "root") (EVar "roots"))) (EVar "written")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "LoadUnknownModule") (EVar "written")) (EVar "importer")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written")))) (arm (PCon "Some" (PVar "file")) () (EApp (EApp (EApp (EVar "LoadNotImportable") (EApp (EApp (EVar "notImportableMessage") (EVar "written")) (EVar "file"))) (EVar "importer")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isReached" (TyFun (TyCon "ImportTarget") (TyCon "Bool")))
(DFunDef false "isReached" ((POr (PCon "NotFound") (PCon "OwnName" PWild PWild))) (EVar "False"))
(DFunDef false "isReached" (PWild) (EVar "True"))
(DTypeSig false "ownNameImport" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "LoadError")))))))
(DFunDef false "ownNameImport" ((PVar "importer") (PVar "mid") (PVar "name") (PVar "dir")) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "mid"))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EVar "option") (EVar "mid")) (ELam ((PTuple (PVar "src") PWild)) (EApp (EApp (EVar "importWritten") (EVar "mid")) (EApp (EVar "parseLocated") (EVar "src"))))) (EVar "site"))) (DoLet false true (PVar "below") (ELam ((PVar "m")) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".")))) (EVar "m")))) (DoLet false true (PVar "holds") (ELam ((PVar "m")) (EApp (EApp (EDictApp "any") (ELam ((PVar "m")) (EApp (EVar "fileExists") (EApp (EApp (EVar "fileOfModuleId") (EVar "dir")) (EVar "m"))))) (EApp (EVar "below") (EVar "m"))))) (DoLet false false (PVar "spelled") (EIf (EBinOp "||" (EApp (EVar "holds") (EVar "written")) (EApp (EVar "holds") (EVar "mid"))) (EApp (EVar "below") (EVar "written")) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "LoadImport") (EVar "written")) (EVar "importer")) (EApp (EApp (EVar "OwnName") (EVar "name")) (EVar "dir"))) (EVar "site")) (ERecordUpdate (EVar "noImportNotes") ((fa "inModules" (EApp (EVar "sortUniqS") (EApp (EApp (EApp (EVar "moduleIdsUnder") (EListLit)) (EVar "dir")) (ELit (LString ""))))) (fa "inSpelling" (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EVar "s") (EVar "None")))) (EVar "spelled")))))))))
(DTypeSig false "packageImportFault" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportTarget") (TyEffect ("IO") None (TyCon "LoadError")))))))))
(DFunDef false "packageImportFault" ((PVar "stdlib") (PVar "graph") (PVar "importer") (PVar "written") (PVar "root") (PVar "target")) (EApp (EApp (EApp (EApp (EApp (EVar "LoadImport") (EVar "written")) (EVar "importer")) (EVar "target")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "importNotes") (EVar "stdlib")) (EVar "graph")) (EVar "importer")) (EVar "root")) (EVar "written")) (EVar "target"))))
(DTypeSig false "notImportableFile" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "notImportableFile" ((PLit (LString "")) PWild PWild) (EVar "None"))
(DFunDef false "notImportableFile" (PWild (PVar "roots") (PVar "m")) (ELetGroup ((lgb "start" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "first") (PVar "rest"))) (EApp (EApp (EVar "go") (EVar "first")) (EVar "rest")))) (lgb "go" (clause ((PVar "path") (PList)) (EIf (EBinOp "&&" (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "path")) (EApp (EVar "inSomeRoot") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ".mdk"))))) (EApp (EVar "Some") (EVar "path")) (EVar "None"))) (clause ((PVar "path") (PCons (PVar "seg") (PVar "segs"))) (EBlock (DoLet false false (PVar "viaDir") (EIf (EApp (EVar "inSomeRoot") (EVar "path")) (EApp (EApp (EVar "go") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString "")))) (EVar "segs")) (EVar "None"))) (DoExpr (EMatch (EVar "viaDir") (arm (PCon "Some" (PVar "rel")) () (EApp (EVar "Some") (EVar "rel"))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString "")))) (EVar "segs")))))))) (lgb "inSomeRoot" (clause ((PVar "rel")) (EApp (EApp (EDictApp "any") (ELam ((PVar "r")) (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString "")))))) (EVar "roots"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "rel")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString ".mdk"))))) (EApp (EVar "start") (EApp (EVar "splitDot") (EVar "m"))))))
(DTypeSig false "notImportableMessage" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "notImportableMessage" ((PVar "m") (PVar "file")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EDictApp "find") (EApp (EVar "Str.contains") (ELit (LString ".")))) (EApp (EApp (EVar "Str.split") (ELit (LString "/"))) (EApp (EVar "stripMdk") (EVar "file"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "` cannot be imported because `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "m")) (EVar "name")))) (ELit (LString "` is not an identifier; move it to `"))) (EApp (EVar "$core.display") (EApp (EVar "joinSlash") (EApp (EVar "splitDot") (EVar "m"))))) (ELit (LString ".mdk`"))))))
