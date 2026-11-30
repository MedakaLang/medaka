# META
source_lines=233
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/link_libraries.mdk — the foreign (C) libraries one native
-- link carries, read from the `[foreign-libraries]` lines of every package of
-- the build's graph.
--
-- A manifest declares a library as one line of its `[foreign-libraries]`
-- section:
--
--     [foreign-libraries]
--     m = ""
--     mylib = "vendor/lib"
--
-- The key is the linker's library name, the `<name>` of `-l<name>`, so `m`
-- means libm.  The value is a search directory (`-L`), relative to the
-- manifest's directory unless absolute; `""` means wherever the linker already
-- looks.  The list says what to link: it is not cross-checked against the
-- `<FFI "lib">` effect parameters of the program, which document a row.
--
-- Every package of the graph contributes its library names, whether or not a
-- module of it is imported.  Only the root manifest gives search directories:
-- a dependency's value names a place inside a package or on its author's disk,
-- so it is never searched, and a line of the root's for the same name decides
-- for every package.  A dependency's directory the root does not replace draws
-- a note naming the root line that would use it.
import driver.package_graph.{
  PackageGraph, graphPackages, joinPathL, packageCacheRoot
}
import support.manifest.{
  ManifestLine(..),
  controlCharText,
  controlIn,
  controlNameText,
  keyValueLine,
  notAString,
  readManifestAt,
}
import support.path.{canonicalOrSelf, relativeBetween}
import support.util.{startsWith}
import toml.{TomlValue(..)}
import set as Set

-- What to tell the user to write in the root's line for a library a
-- dependency declares: the dependency's directory spelled from the root
-- project, or why there is none to offer.  A package inside the package cache
-- has none, since its tree is not the user's to point into.
public export data Remedy =
  | NoRemedy
  | CacheEntry
  | WriteDir String
  deriving (Eq, Debug)

-- One library of a link.  `flDir` is the search directory, already joined to
-- the root, `""` for none; it is always `""` for a library only a dependency
-- declares.  `flManifest` and `flLine` are the line that decided the library:
-- the root's when it declares the name, else the first declaring package's in
-- reach order, spelled as the graph's faults spell that manifest.  `flRemedy`
-- is `NoRemedy` for a library the root declares and for a dependency's line
-- with no directory.
public export data ForeignLib = ForeignLib {
  flName : String,
  flDir : String,
  flManifest : String,
  flLine : Int,
  flRemedy : Remedy,
} deriving (Eq, Debug)

-- The libraries of one link, one per name in link order, and the notes to
-- print before it.
public export data LinkPlan = LinkPlan {
  lpLibs : List ForeignLib,
  lpNotes : List String,
} deriving (Eq, Debug)

-- The plan of a link that carries no library and prints no note.
export
emptyLinkPlan : LinkPlan
emptyLinkPlan = LinkPlan { lpLibs = [], lpNotes = [] }

-- One `[foreign-libraries]` line: the library, its value and its number.
data Declared = Declared {
  dcName : String,
  dcValue : String,
  dcLine : Int,
} deriving (Eq, Debug)

-- The libraries a native link of the build whose packages are [g] carries,
-- or the fault of the first value that cannot name a directory, naming the
-- manifest that holds it.  The order is the root's lines, then each
-- dependency's in reach order, each name at its first place.
export
linkPlanOf : PackageGraph -> <IO> Result String LinkPlan
linkPlanOf g = match graphPackages g
  [] => Ok emptyLinkPlan
  root :: deps => do
    own <- readForeignLibs root
    theirs <- declaredIn deps
    let rootNames = Set.fromList (map (d => d.dcName) own)
    let kept =
      map
        ((dir, ds) => (dir, filter (d => not (Set.has d.dcName rootNames)) ds))
        theirs
    let remedyAt = remedyFrom (canonicalOrSelf root)
    Ok LinkPlan {
      lpLibs =
        firstOfEach
          (map (rootLib root) own
            ++ flatMap ((dir, ds) => map (dependencyLib remedyAt dir) ds) kept),
      lpNotes =
        flatMap ((dir, ds) => flatMap (unusedDirNote root remedyAt dir) ds) kept,
    }

-- The lines of each package directory of [dirs], in order, or the first fault.
declaredIn : List String -> <IO> Result String (List (String, List Declared))
declaredIn [] = Ok []
declaredIn (dir :: rest) = do
  ds <- readForeignLibs dir
  more <- declaredIn rest
  Ok ((dir, ds) :: more)

-- The `[foreign-libraries]` lines of `<dir>/medaka.toml`, none when there is no
-- manifest, or the fault of a value that cannot name a directory, naming the
-- manifest.
readForeignLibs : String -> <IO> Result String (List Declared)
readForeignLibs dir =
  mapErr
    (why => "cannot read `[foreign-libraries]` in \{dir}/medaka.toml: \{why}")
    (collectLibs (optionOr [] (readManifestAt dir)))

-- The `[foreign-libraries]` lines of a manifest's lines.  A name or a value
-- that holds a control character, or a value that is not a string, is an
-- `Err`: the name is an argument of the linker and the value names a
-- directory, and nothing else can stand for either.
collectLibs : List ManifestLine -> Result String (List Declared)
collectLibs [] = Ok []
collectLibs ((KeyLine n "foreign-libraries" k v _) :: rest) = do
  d <- declaredAs n k v
  more <- collectLibs rest
  Ok (d :: more)
collectLibs (_ :: rest) = collectLibs rest

-- The library line [n] declares: the name is judged before the value, since
-- the value's fault prints the name.
declaredAs : Int -> String -> TomlValue -> Result String Declared
declaredAs n k v = match (controlIn k, v)
  (Some code, _) => Err (controlNameText k code)
  (None, TString dir) => match controlIn dir
    Some code => Err (controlCharText k code)
    None => Ok Declared { dcName = k, dcValue = dir, dcLine = n }
  (None, _) =>
    Err
      (notAString
        k
        "a search directory, such as `\{keyValueLine k "vendor/lib"}`, or `\"\"` for none")

-- A library the root package at [root] declares.
rootLib : String -> Declared -> ForeignLib
rootLib root d = ForeignLib {
  flName = d.dcName,
  flDir = if d.dcValue == "" then "" else joinPathL root d.dcValue,
  flManifest = "\{root}/medaka.toml",
  flLine = d.dcLine,
  flRemedy = NoRemedy,
}

-- A library the dependency at [dir] declares and the root does not.
dependencyLib : (String -> String -> <IO> Remedy) ->
  String ->
  Declared ->
  <IO> ForeignLib
dependencyLib remedyAt dir d = ForeignLib {
  flName = d.dcName,
  flDir = "",
  flManifest = "\{dir}/medaka.toml",
  flLine = d.dcLine,
  flRemedy = remedyAt dir d.dcValue,
}

-- The note for a line of the dependency at [dir] whose directory is not
-- searched: the line, and the root line that would search it.
unusedDirNote : String ->
  (String -> String -> <IO> Remedy) ->
  String ->
  Declared ->
  <IO> List String
unusedDirNote root remedyAt dir d =
  if d.dcValue == "" then
    []
  else
    let name = d.dcName
    let fix = match remedyAt dir d.dcValue
      WriteDir to =>
        "To link from it, write `\{keyValueLine name to}` under [foreign-libraries] in \{root}/medaka.toml."
      NoRemedy => nameADirectory root name
      CacheEntry => nameADirectory root name
    [
      "\{dir}/medaka.toml:\{intToString d.dcLine}: note: the directory `\{d.dcValue}` of the foreign library `\{name}` is not searched: a dependency's `[foreign-libraries]` gives library names, and the root manifest gives directories. \{fix}",
    ]

-- The end of a note that has no directory to offer.
nameADirectory : String -> String -> String
nameADirectory root name =
  "To link from a directory, name it under [foreign-libraries] in \{root}/medaka.toml, such as `\{keyValueLine name "vendor/lib"}`."

-- What the root's line for the library of a dependency's line [value], read in
-- the package at [dir], is to say (`Remedy`): the directory spelled from the
-- root project (canonically [rootCanon]) when [value] is absolute or found.
remedyFrom : String -> String -> String -> <IO> Remedy
remedyFrom rootCanon dir value =
  let pkg = canonicalOrSelf dir
  if value == "" then
    NoRemedy
  else if inPackageCache pkg then
    CacheEntry
  else if startsWith "/" value then
    WriteDir value
  else
    WriteDir (relativeBetween rootCanon (canonicalOrSelf (joinPathL pkg value)))

-- Whether the canonical directory [pkg] lies in the package cache.
inPackageCache : String -> <IO> Bool
inPackageCache pkg = match map canonicalOrSelf (packageCacheRoot ())
  Some cache => pkg == cache || startsWith "\{cache}/" pkg
  None => False

-- [libs] with each name at its first place only.
firstOfEach : List ForeignLib -> List ForeignLib
firstOfEach libs0 = go (Set.fromList []) libs0
  where
    go _ [] = []
    go seen (l :: rest) =
      if Set.has l.flName seen then
        go seen rest
      else
        l :: go (Set.insert l.flName seen) rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageGraph" false) (mem "graphPackages" false) (mem "joinPathL" false) (mem "packageCacheRoot" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "ManifestLine" true) (mem "controlCharText" false) (mem "controlIn" false) (mem "controlNameText" false) (mem "keyValueLine" false) (mem "notAString" false) (mem "readManifestAt" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "relativeBetween" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DUse false (UseGroup ("toml") ((mem "TomlValue" true))))
(DUse false (UseAlias ("set") "Set"))
(DData Public "Remedy" () ((variant "NoRemedy" (ConPos)) (variant "CacheEntry" (ConPos)) (variant "WriteDir" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Remedy")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NoRemedy") (PCon "NoRemedy")) () (EVar "True")) (arm (PTuple (PCon "CacheEntry") (PCon "CacheEntry")) () (EVar "True")) (arm (PTuple (PCon "WriteDir" (PVar "$der$a0")) (PCon "WriteDir" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Remedy")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NoRemedy") () (ELit (LString "NoRemedy"))) (arm (PCon "CacheEntry") () (ELit (LString "CacheEntry"))) (arm (PCon "WriteDir" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WriteDir ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "ForeignLib" () ((variant "ForeignLib" (ConNamed (field "flName" (TyCon "String")) (field "flDir" (TyCon "String")) (field "flManifest" (TyCon "String")) (field "flLine" (TyCon "Int")) (field "flRemedy" (TyCon "Remedy"))))) ())
(DImpl true "Eq" ((TyCon "ForeignLib")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ForeignLib" ((rf "flName" (PVar "$der$a0")) (rf "flDir" (PVar "$der$a1")) (rf "flManifest" (PVar "$der$a2")) (rf "flLine" (PVar "$der$a3")) (rf "flRemedy" (PVar "$der$a4"))) false) (PRec "ForeignLib" ((rf "flName" (PVar "$der$b0")) (rf "flDir" (PVar "$der$b1")) (rf "flManifest" (PVar "$der$b2")) (rf "flLine" (PVar "$der$b3")) (rf "flRemedy" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "ForeignLib")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "ForeignLib" ((rf "flName" (PVar "$der$a0")) (rf "flDir" (PVar "$der$a1")) (rf "flManifest" (PVar "$der$a2")) (rf "flLine" (PVar "$der$a3")) (rf "flRemedy" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ForeignLib {")) (ELit (LString " flName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", flDir = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", flManifest = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", flLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", flRemedy = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "LinkPlan" () ((variant "LinkPlan" (ConNamed (field "lpLibs" (TyApp (TyCon "List") (TyCon "ForeignLib"))) (field "lpNotes" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "LinkPlan")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "LinkPlan" ((rf "lpLibs" (PVar "$der$a0")) (rf "lpNotes" (PVar "$der$a1"))) false) (PRec "LinkPlan" ((rf "lpLibs" (PVar "$der$b0")) (rf "lpNotes" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "LinkPlan")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "LinkPlan" ((rf "lpLibs" (PVar "$der$a0")) (rf "lpNotes" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LinkPlan {")) (ELit (LString " lpLibs = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", lpNotes = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "emptyLinkPlan" (TyCon "LinkPlan"))
(DFunDef false "emptyLinkPlan" () (ERecordCreate "LinkPlan" ((fa "lpLibs" (EListLit)) (fa "lpNotes" (EListLit)))))
(DData Private "Declared" () ((variant "Declared" (ConNamed (field "dcName" (TyCon "String")) (field "dcValue" (TyCon "String")) (field "dcLine" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Declared")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Declared" ((rf "dcName" (PVar "$der$a0")) (rf "dcValue" (PVar "$der$a1")) (rf "dcLine" (PVar "$der$a2"))) false) (PRec "Declared" ((rf "dcName" (PVar "$der$b0")) (rf "dcValue" (PVar "$der$b1")) (rf "dcLine" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Declared")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Declared" ((rf "dcName" (PVar "$der$a0")) (rf "dcValue" (PVar "$der$a1")) (rf "dcLine" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Declared {")) (ELit (LString " dcName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", dcValue = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", dcLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "linkPlanOf" (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkPlan")))))
(DFunDef false "linkPlanOf" ((PVar "g")) (EMatch (EApp (EVar "graphPackages") (EVar "g")) (arm (PList) () (EApp (EVar "Ok") (EVar "emptyLinkPlan"))) (arm (PCons (PVar "root") (PVar "deps")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readForeignLibs") (EVar "root"))) (ELam ((PVar "own")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "declaredIn") (EVar "deps"))) (ELam ((PVar "theirs")) (ELet false (PVar "rootNames") (EApp (EVar "Set.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dcName"))) (EVar "own"))) (ELet false (PVar "kept") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "dir") (PVar "ds"))) (ETuple (EVar "dir") (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "d") "dcName")) (EVar "rootNames"))))) (EVar "ds"))))) (EVar "theirs")) (ELet false (PVar "remedyAt") (EApp (EVar "remedyFrom") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (EApp (EVar "Ok") (ERecordCreate "LinkPlan" ((fa "lpLibs" (EApp (EVar "firstOfEach") (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EVar "rootLib") (EVar "root"))) (EVar "own")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "dir") (PVar "ds"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "dependencyLib") (EVar "remedyAt")) (EVar "dir"))) (EVar "ds")))) (EVar "kept"))))) (fa "lpNotes" (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "dir") (PVar "ds"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "unusedDirNote") (EVar "root")) (EVar "remedyAt")) (EVar "dir"))) (EVar "ds")))) (EVar "kept"))))))))))))))))
(DTypeSig false "declaredIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Declared"))))))))
(DFunDef false "declaredIn" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "declaredIn" ((PCons (PVar "dir") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readForeignLibs") (EVar "dir"))) (ELam ((PVar "ds")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "declaredIn") (EVar "rest"))) (ELam ((PVar "more")) (EApp (EVar "Ok") (EBinOp "::" (ETuple (EVar "dir") (EVar "ds")) (EVar "more"))))))))
(DTypeSig false "readForeignLibs" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Declared"))))))
(DFunDef false "readForeignLibs" ((PVar "dir")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read `[foreign-libraries]` in ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EApp (EVar "collectLibs") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "readManifestAt") (EVar "dir"))))))
(DTypeSig false "collectLibs" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Declared")))))
(DFunDef false "collectLibs" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "collectLibs" ((PCons (PCon "KeyLine" (PVar "n") (PLit (LString "foreign-libraries")) (PVar "k") (PVar "v") PWild) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "declaredAs") (EVar "n")) (EVar "k")) (EVar "v"))) (ELam ((PVar "d")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "collectLibs") (EVar "rest"))) (ELam ((PVar "more")) (EApp (EVar "Ok") (EBinOp "::" (EVar "d") (EVar "more"))))))))
(DFunDef false "collectLibs" ((PCons PWild (PVar "rest"))) (EApp (EVar "collectLibs") (EVar "rest")))
(DTypeSig false "declaredAs" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "TomlValue") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Declared"))))))
(DFunDef false "declaredAs" ((PVar "n") (PVar "k") (PVar "v")) (EMatch (ETuple (EApp (EVar "controlIn") (EVar "k")) (EVar "v")) (arm (PTuple (PCon "Some" (PVar "code")) PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "controlNameText") (EVar "k")) (EVar "code")))) (arm (PTuple (PCon "None") (PCon "TString" (PVar "dir"))) () (EMatch (EApp (EVar "controlIn") (EVar "dir")) (arm (PCon "Some" (PVar "code")) () (EApp (EVar "Err") (EApp (EApp (EVar "controlCharText") (EVar "k")) (EVar "code")))) (arm (PCon "None") () (EApp (EVar "Ok") (ERecordCreate "Declared" ((fa "dcName" (EVar "k")) (fa "dcValue" (EVar "dir")) (fa "dcLine" (EVar "n")))))))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "notAString") (EVar "k")) (EBinOp "++" (EBinOp "++" (ELit (LString "a search directory, such as `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "k")) (ELit (LString "vendor/lib"))))) (ELit (LString "`, or `\"\"` for none"))))))))
(DTypeSig false "rootLib" (TyFun (TyCon "String") (TyFun (TyCon "Declared") (TyCon "ForeignLib"))))
(DFunDef false "rootLib" ((PVar "root") (PVar "d")) (ERecordCreate "ForeignLib" ((fa "flName" (EFieldAccess (EVar "d") "dcName")) (fa "flDir" (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcValue") (ELit (LString ""))) (ELit (LString "")) (EApp (EApp (EVar "joinPathL") (EVar "root")) (EFieldAccess (EVar "d") "dcValue")))) (fa "flManifest" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml")))) (fa "flLine" (EFieldAccess (EVar "d") "dcLine")) (fa "flRemedy" (EVar "NoRemedy")))))
(DTypeSig false "dependencyLib" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Remedy")))) (TyFun (TyCon "String") (TyFun (TyCon "Declared") (TyEffect ("IO") None (TyCon "ForeignLib"))))))
(DFunDef false "dependencyLib" ((PVar "remedyAt") (PVar "dir") (PVar "d")) (ERecordCreate "ForeignLib" ((fa "flName" (EFieldAccess (EVar "d") "dcName")) (fa "flDir" (ELit (LString ""))) (fa "flManifest" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (fa "flLine" (EFieldAccess (EVar "d") "dcLine")) (fa "flRemedy" (EApp (EApp (EVar "remedyAt") (EVar "dir")) (EFieldAccess (EVar "d") "dcValue"))))))
(DTypeSig false "unusedDirNote" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Remedy")))) (TyFun (TyCon "String") (TyFun (TyCon "Declared") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "unusedDirNote" ((PVar "root") (PVar "remedyAt") (PVar "dir") (PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcValue") (ELit (LString ""))) (EListLit) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EVar "d") "dcName")) (DoLet false false (PVar "fix") (EMatch (EApp (EApp (EVar "remedyAt") (EVar "dir")) (EFieldAccess (EVar "d") "dcValue")) (arm (PCon "WriteDir" (PVar "to")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "To link from it, write `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "name")) (EVar "to")))) (ELit (LString "` under [foreign-libraries] in "))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml.")))) (arm (PCon "NoRemedy") () (EApp (EApp (EVar "nameADirectory") (EVar "root")) (EVar "name"))) (arm (PCon "CacheEntry") () (EApp (EApp (EVar "nameADirectory") (EVar "root")) (EVar "name"))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml:"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "d") "dcLine")))) (ELit (LString ": note: the directory `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "dcValue"))) (ELit (LString "` of the foreign library `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is not searched: a dependency's `[foreign-libraries]` gives library names, and the root manifest gives directories. "))) (EApp (EVar "$core.display") (EVar "fix"))) (ELit (LString ""))))))))
(DTypeSig false "nameADirectory" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nameADirectory" ((PVar "root") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "To link from a directory, name it under [foreign-libraries] in ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml, such as `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "name")) (ELit (LString "vendor/lib"))))) (ELit (LString "`."))))
(DTypeSig false "remedyFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Remedy"))))))
(DFunDef false "remedyFrom" ((PVar "rootCanon") (PVar "dir") (PVar "value")) (EBlock (DoLet false false (PVar "pkg") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoExpr (EIf (EBinOp "==" (EVar "value") (ELit (LString ""))) (EVar "NoRemedy") (EIf (EApp (EVar "inPackageCache") (EVar "pkg")) (EVar "CacheEntry") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "value")) (EApp (EVar "WriteDir") (EVar "value")) (EApp (EVar "WriteDir") (EApp (EApp (EVar "relativeBetween") (EVar "rootCanon")) (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "joinPathL") (EVar "pkg")) (EVar "value")))))))))))
(DTypeSig false "inPackageCache" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "inPackageCache" ((PVar "pkg")) (EMatch (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EApp (EVar "packageCacheRoot") (ELit LUnit))) (arm (PCon "Some" (PVar "cache")) () (EBinOp "||" (EBinOp "==" (EVar "pkg") (EVar "cache")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "/")))) (EVar "pkg")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "firstOfEach" (TyFun (TyApp (TyCon "List") (TyCon "ForeignLib")) (TyApp (TyCon "List") (TyCon "ForeignLib"))))
(DFunDef false "firstOfEach" ((PVar "libs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PVar "l") (PVar "rest"))) (EIf (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "l") "flName")) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EBinOp "::" (EVar "l") (EApp (EApp (EVar "go") (EApp (EApp (EVar "Set.insert") (EFieldAccess (EVar "l") "flName")) (EVar "seen"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EApp (EVar "Set.fromList") (EListLit))) (EVar "libs0"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageGraph" false) (mem "graphPackages" false) (mem "joinPathL" false) (mem "packageCacheRoot" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "ManifestLine" true) (mem "controlCharText" false) (mem "controlIn" false) (mem "controlNameText" false) (mem "keyValueLine" false) (mem "notAString" false) (mem "readManifestAt" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "relativeBetween" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DUse false (UseGroup ("toml") ((mem "TomlValue" true))))
(DUse false (UseAlias ("set") "Set"))
(DData Public "Remedy" () ((variant "NoRemedy" (ConPos)) (variant "CacheEntry" (ConPos)) (variant "WriteDir" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Remedy")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NoRemedy") (PCon "NoRemedy")) () (EVar "True")) (arm (PTuple (PCon "CacheEntry") (PCon "CacheEntry")) () (EVar "True")) (arm (PTuple (PCon "WriteDir" (PVar "$der$a0")) (PCon "WriteDir" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Remedy")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NoRemedy") () (ELit (LString "NoRemedy"))) (arm (PCon "CacheEntry") () (ELit (LString "CacheEntry"))) (arm (PCon "WriteDir" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WriteDir ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "ForeignLib" () ((variant "ForeignLib" (ConNamed (field "flName" (TyCon "String")) (field "flDir" (TyCon "String")) (field "flManifest" (TyCon "String")) (field "flLine" (TyCon "Int")) (field "flRemedy" (TyCon "Remedy"))))) ())
(DImpl true "Eq" ((TyCon "ForeignLib")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ForeignLib" ((rf "flName" (PVar "$der$a0")) (rf "flDir" (PVar "$der$a1")) (rf "flManifest" (PVar "$der$a2")) (rf "flLine" (PVar "$der$a3")) (rf "flRemedy" (PVar "$der$a4"))) false) (PRec "ForeignLib" ((rf "flName" (PVar "$der$b0")) (rf "flDir" (PVar "$der$b1")) (rf "flManifest" (PVar "$der$b2")) (rf "flLine" (PVar "$der$b3")) (rf "flRemedy" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "ForeignLib")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "ForeignLib" ((rf "flName" (PVar "$der$a0")) (rf "flDir" (PVar "$der$a1")) (rf "flManifest" (PVar "$der$a2")) (rf "flLine" (PVar "$der$a3")) (rf "flRemedy" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ForeignLib {")) (ELit (LString " flName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", flDir = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", flManifest = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", flLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", flRemedy = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "LinkPlan" () ((variant "LinkPlan" (ConNamed (field "lpLibs" (TyApp (TyCon "List") (TyCon "ForeignLib"))) (field "lpNotes" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "LinkPlan")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "LinkPlan" ((rf "lpLibs" (PVar "$der$a0")) (rf "lpNotes" (PVar "$der$a1"))) false) (PRec "LinkPlan" ((rf "lpLibs" (PVar "$der$b0")) (rf "lpNotes" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "LinkPlan")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "LinkPlan" ((rf "lpLibs" (PVar "$der$a0")) (rf "lpNotes" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LinkPlan {")) (ELit (LString " lpLibs = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", lpNotes = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "emptyLinkPlan" (TyCon "LinkPlan"))
(DFunDef false "emptyLinkPlan" () (ERecordCreate "LinkPlan" ((fa "lpLibs" (EListLit)) (fa "lpNotes" (EListLit)))))
(DData Private "Declared" () ((variant "Declared" (ConNamed (field "dcName" (TyCon "String")) (field "dcValue" (TyCon "String")) (field "dcLine" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Declared")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Declared" ((rf "dcName" (PVar "$der$a0")) (rf "dcValue" (PVar "$der$a1")) (rf "dcLine" (PVar "$der$a2"))) false) (PRec "Declared" ((rf "dcName" (PVar "$der$b0")) (rf "dcValue" (PVar "$der$b1")) (rf "dcLine" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Declared")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Declared" ((rf "dcName" (PVar "$der$a0")) (rf "dcValue" (PVar "$der$a1")) (rf "dcLine" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Declared {")) (ELit (LString " dcName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", dcValue = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", dcLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "linkPlanOf" (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkPlan")))))
(DFunDef false "linkPlanOf" ((PVar "g")) (EMatch (EApp (EVar "graphPackages") (EVar "g")) (arm (PList) () (EApp (EVar "Ok") (EVar "emptyLinkPlan"))) (arm (PCons (PVar "root") (PVar "deps")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readForeignLibs") (EVar "root"))) (ELam ((PVar "own")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "declaredIn") (EVar "deps"))) (ELam ((PVar "theirs")) (ELet false (PVar "rootNames") (EApp (EVar "Set.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dcName"))) (EVar "own"))) (ELet false (PVar "kept") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "dir") (PVar "ds"))) (ETuple (EVar "dir") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "d") "dcName")) (EVar "rootNames"))))) (EVar "ds"))))) (EVar "theirs")) (ELet false (PVar "remedyAt") (EApp (EVar "remedyFrom") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (EApp (EVar "Ok") (ERecordCreate "LinkPlan" ((fa "lpLibs" (EApp (EVar "firstOfEach") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EVar "rootLib") (EVar "root"))) (EVar "own")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "dir") (PVar "ds"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "dependencyLib") (EVar "remedyAt")) (EVar "dir"))) (EVar "ds")))) (EVar "kept"))))) (fa "lpNotes" (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "dir") (PVar "ds"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "unusedDirNote") (EVar "root")) (EVar "remedyAt")) (EVar "dir"))) (EVar "ds")))) (EVar "kept"))))))))))))))))
(DTypeSig false "declaredIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Declared"))))))))
(DFunDef false "declaredIn" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "declaredIn" ((PCons (PVar "dir") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readForeignLibs") (EVar "dir"))) (ELam ((PVar "ds")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "declaredIn") (EVar "rest"))) (ELam ((PVar "more")) (EApp (EVar "Ok") (EBinOp "::" (ETuple (EVar "dir") (EVar "ds")) (EVar "more"))))))))
(DTypeSig false "readForeignLibs" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Declared"))))))
(DFunDef false "readForeignLibs" ((PVar "dir")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read `[foreign-libraries]` in ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EApp (EVar "collectLibs") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "readManifestAt") (EVar "dir"))))))
(DTypeSig false "collectLibs" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Declared")))))
(DFunDef false "collectLibs" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "collectLibs" ((PCons (PCon "KeyLine" (PVar "n") (PLit (LString "foreign-libraries")) (PVar "k") (PVar "v") PWild) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "declaredAs") (EVar "n")) (EVar "k")) (EVar "v"))) (ELam ((PVar "d")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "collectLibs") (EVar "rest"))) (ELam ((PVar "more")) (EApp (EVar "Ok") (EBinOp "::" (EVar "d") (EVar "more"))))))))
(DFunDef false "collectLibs" ((PCons PWild (PVar "rest"))) (EApp (EVar "collectLibs") (EVar "rest")))
(DTypeSig false "declaredAs" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "TomlValue") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Declared"))))))
(DFunDef false "declaredAs" ((PVar "n") (PVar "k") (PVar "v")) (EMatch (ETuple (EApp (EVar "controlIn") (EVar "k")) (EVar "v")) (arm (PTuple (PCon "Some" (PVar "code")) PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "controlNameText") (EVar "k")) (EVar "code")))) (arm (PTuple (PCon "None") (PCon "TString" (PVar "dir"))) () (EMatch (EApp (EVar "controlIn") (EVar "dir")) (arm (PCon "Some" (PVar "code")) () (EApp (EVar "Err") (EApp (EApp (EVar "controlCharText") (EVar "k")) (EVar "code")))) (arm (PCon "None") () (EApp (EVar "Ok") (ERecordCreate "Declared" ((fa "dcName" (EVar "k")) (fa "dcValue" (EVar "dir")) (fa "dcLine" (EVar "n")))))))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "notAString") (EVar "k")) (EBinOp "++" (EBinOp "++" (ELit (LString "a search directory, such as `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "k")) (ELit (LString "vendor/lib"))))) (ELit (LString "`, or `\"\"` for none"))))))))
(DTypeSig false "rootLib" (TyFun (TyCon "String") (TyFun (TyCon "Declared") (TyCon "ForeignLib"))))
(DFunDef false "rootLib" ((PVar "root") (PVar "d")) (ERecordCreate "ForeignLib" ((fa "flName" (EFieldAccess (EVar "d") "dcName")) (fa "flDir" (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcValue") (ELit (LString ""))) (ELit (LString "")) (EApp (EApp (EVar "joinPathL") (EVar "root")) (EFieldAccess (EVar "d") "dcValue")))) (fa "flManifest" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml")))) (fa "flLine" (EFieldAccess (EVar "d") "dcLine")) (fa "flRemedy" (EVar "NoRemedy")))))
(DTypeSig false "dependencyLib" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Remedy")))) (TyFun (TyCon "String") (TyFun (TyCon "Declared") (TyEffect ("IO") None (TyCon "ForeignLib"))))))
(DFunDef false "dependencyLib" ((PVar "remedyAt") (PVar "dir") (PVar "d")) (ERecordCreate "ForeignLib" ((fa "flName" (EFieldAccess (EVar "d") "dcName")) (fa "flDir" (ELit (LString ""))) (fa "flManifest" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (fa "flLine" (EFieldAccess (EVar "d") "dcLine")) (fa "flRemedy" (EApp (EApp (EVar "remedyAt") (EVar "dir")) (EFieldAccess (EVar "d") "dcValue"))))))
(DTypeSig false "unusedDirNote" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Remedy")))) (TyFun (TyCon "String") (TyFun (TyCon "Declared") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "unusedDirNote" ((PVar "root") (PVar "remedyAt") (PVar "dir") (PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcValue") (ELit (LString ""))) (EListLit) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EVar "d") "dcName")) (DoLet false false (PVar "fix") (EMatch (EApp (EApp (EVar "remedyAt") (EVar "dir")) (EFieldAccess (EVar "d") "dcValue")) (arm (PCon "WriteDir" (PVar "to")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "To link from it, write `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "name")) (EVar "to")))) (ELit (LString "` under [foreign-libraries] in "))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml.")))) (arm (PCon "NoRemedy") () (EApp (EApp (EVar "nameADirectory") (EVar "root")) (EVar "name"))) (arm (PCon "CacheEntry") () (EApp (EApp (EVar "nameADirectory") (EVar "root")) (EVar "name"))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml:"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "d") "dcLine")))) (ELit (LString ": note: the directory `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "dcValue"))) (ELit (LString "` of the foreign library `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is not searched: a dependency's `[foreign-libraries]` gives library names, and the root manifest gives directories. "))) (EApp (EVar "$core.display") (EVar "fix"))) (ELit (LString ""))))))))
(DTypeSig false "nameADirectory" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nameADirectory" ((PVar "root") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "To link from a directory, name it under [foreign-libraries] in ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml, such as `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "name")) (ELit (LString "vendor/lib"))))) (ELit (LString "`."))))
(DTypeSig false "remedyFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Remedy"))))))
(DFunDef false "remedyFrom" ((PVar "rootCanon") (PVar "dir") (PVar "value")) (EBlock (DoLet false false (PVar "pkg") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoExpr (EIf (EBinOp "==" (EVar "value") (ELit (LString ""))) (EVar "NoRemedy") (EIf (EApp (EVar "inPackageCache") (EVar "pkg")) (EVar "CacheEntry") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "value")) (EApp (EVar "WriteDir") (EVar "value")) (EApp (EVar "WriteDir") (EApp (EApp (EVar "relativeBetween") (EVar "rootCanon")) (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "joinPathL") (EVar "pkg")) (EVar "value")))))))))))
(DTypeSig false "inPackageCache" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "inPackageCache" ((PVar "pkg")) (EMatch (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EApp (EVar "packageCacheRoot") (ELit LUnit))) (arm (PCon "Some" (PVar "cache")) () (EBinOp "||" (EBinOp "==" (EVar "pkg") (EVar "cache")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "/")))) (EVar "pkg")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "firstOfEach" (TyFun (TyApp (TyCon "List") (TyCon "ForeignLib")) (TyApp (TyCon "List") (TyCon "ForeignLib"))))
(DFunDef false "firstOfEach" ((PVar "libs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PVar "l") (PVar "rest"))) (EIf (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "l") "flName")) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EBinOp "::" (EVar "l") (EApp (EApp (EVar "go") (EApp (EApp (EVar "Set.insert") (EFieldAccess (EVar "l") "flName")) (EVar "seen"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EApp (EVar "Set.fromList") (EListLit))) (EVar "libs0"))))
