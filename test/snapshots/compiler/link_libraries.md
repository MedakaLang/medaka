# META
source_lines=257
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
-- looks.  The list says what to link, whatever `<FFI "lib">` the program's rows
-- name; its manifest holds `FFI "c/<name>"` for each (`check_policy.withLinked`).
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
import driver.diagnostic_value.{DiagId(..), withCode}
import driver.manifest_keys.{Declared(..), foreignLibrariesOf, keyFaultText}
import support.diag_codes.{DiagCode(..)}
import support.manifest.{controlIn, keyValueLine, readManifestAt}
import support.path.{canonicalOrSelf, relativeBetween}
import support.util.{startsWith}
import set as Set
import map as M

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
-- with no directory.  `flAlso` is the other dependency lines of the name, in
-- reach order, which the deciding line hides, whether that line is the root's
-- or a dependency's.
public export data ForeignLib = ForeignLib {
  flName : String,
  flDir : String,
  flManifest : String,
  flLine : Int,
  flRemedy : Remedy,
  flAlso : List OtherLine,
} deriving (Eq, Debug)

-- A dependency's line of a library name that another line decided: its
-- manifest and line as `flManifest` and `flLine` spell them, and the
-- directory the line wrote, none when it wrote `""`.
public export data OtherLine = OtherLine {
  olManifest : String,
  olLine : Int,
  olDir : Option String,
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

-- A note of a plan as a terminal shows it: its text, then its code.
export
shownNote : String -> String
shownNote note = withCode (Coded WFfiLibDirUnused) note

-- The libraries a native link of the build whose packages are [g] carries,
-- or the fault of the first line that cannot be read, at its line in the
-- manifest that holds it, which the package graph has already reported.  The
-- order is the root's lines, then each dependency's in reach order, each name
-- at its first place.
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
    let hidden = linesByName theirs
    Ok LinkPlan {
      lpLibs =
        map
          (alsoDeclared hidden)
          (firstOfEach
            (map (rootLib root) own
              ++ flatMap
                ((dir, ds) => map (dependencyLib remedyAt dir) ds)
                kept)),
      lpNotes =
        flatMap ((dir, ds) => flatMap (unusedDirNote root remedyAt dir) ds) kept,
    }

-- The dependency lines of [deps] by library name, each name's lines in reach
-- order.
linesByName : List (String, List Declared) -> M.Map String (List OtherLine)
linesByName deps =
  foldRight
    ((dir, d) m => M.insertWith (++) d.dcName [otherLine dir d] m)
    (M.fromList [])
    (flatMap ((dir, ds) => map (d => (dir, d)) ds) deps)

otherLine : String -> Declared -> OtherLine
otherLine dir d = OtherLine {
  olManifest = "\{dir}/medaka.toml",
  olLine = d.dcLine,
  olDir = if d.dcValue == "" then None else Some d.dcValue,
}

-- [lib] with the lines of its name in [hidden] that did not decide it.
alsoDeclared : M.Map String (List OtherLine) -> ForeignLib -> ForeignLib
alsoDeclared hidden lib = { lib |
  flAlso =
    filter
      (o => not (o.olManifest == lib.flManifest && o.olLine == lib.flLine))
      (M.getOr [] lib.flName hidden),
}

-- The lines of each package directory of [dirs], in order, or the first fault.
declaredIn : List String -> <IO> Result String (List (String, List Declared))
declaredIn [] = Ok []
declaredIn (dir :: rest) = do
  ds <- readForeignLibs dir
  more <- declaredIn rest
  Ok ((dir, ds) :: more)

-- The `[foreign-libraries]` lines of `<dir>/medaka.toml` (`foreignLibrariesOf`),
-- none when there is no manifest, or the fault of the first line that cannot be
-- read, at its line.
readForeignLibs : String -> <IO> Result String (List Declared)
readForeignLibs dir =
  readManifestAt dir
    |> optionOr []
    |> foreignLibrariesOf
    |> mapErr (keyFaultText "\{dir}/medaka.toml")

-- A library the root package at [root] declares.
rootLib : String -> Declared -> ForeignLib
rootLib root d = ForeignLib {
  flName = d.dcName,
  flDir = if d.dcValue == "" then "" else joinPathL root d.dcValue,
  flManifest = "\{root}/medaka.toml",
  flLine = d.dcLine,
  flRemedy = NoRemedy,
  flAlso = [],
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
  flAlso = [],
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
-- root project (canonically [rootCanon]) when [value] is absolute or found,
-- and holds no control character: the reader refuses the line that would
-- write one.
remedyFrom : String -> String -> String -> <IO> Remedy
remedyFrom rootCanon dir value =
  let pkg = canonicalOrSelf dir
  if value == "" then
    NoRemedy
  else if inPackageCache pkg then
    CacheEntry
  else if startsWith "/" value then
    remedyDir value
  else
    joinPathL pkg value
      |> canonicalOrSelf
      |> relativeBetween rootCanon
      |> remedyDir

-- `WriteDir [to]`, or `NoRemedy` when [to] holds a control character.
remedyDir : String -> Remedy
remedyDir to = match controlIn to
  Some _ => NoRemedy
  None => WriteDir to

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
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "DiagId" true) (mem "withCode" false))))
(DUse false (UseGroup ("driver" "manifest_keys") ((mem "Declared" true) (mem "foreignLibrariesOf" false) (mem "keyFaultText" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "manifest") ((mem "controlIn" false) (mem "keyValueLine" false) (mem "readManifestAt" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "relativeBetween" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DUse false (UseAlias ("set") "Set"))
(DUse false (UseAlias ("map") "M"))
(DData Public "Remedy" () ((variant "NoRemedy" (ConPos)) (variant "CacheEntry" (ConPos)) (variant "WriteDir" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Remedy")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NoRemedy") (PCon "NoRemedy")) () (EVar "True")) (arm (PTuple (PCon "CacheEntry") (PCon "CacheEntry")) () (EVar "True")) (arm (PTuple (PCon "WriteDir" (PVar "$der$a0")) (PCon "WriteDir" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Remedy")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NoRemedy") () (ELit (LString "NoRemedy"))) (arm (PCon "CacheEntry") () (ELit (LString "CacheEntry"))) (arm (PCon "WriteDir" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WriteDir ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "ForeignLib" () ((variant "ForeignLib" (ConNamed (field "flName" (TyCon "String")) (field "flDir" (TyCon "String")) (field "flManifest" (TyCon "String")) (field "flLine" (TyCon "Int")) (field "flRemedy" (TyCon "Remedy")) (field "flAlso" (TyApp (TyCon "List") (TyCon "OtherLine")))))) ())
(DImpl true "Eq" ((TyCon "ForeignLib")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ForeignLib" ((rf "flName" (PVar "$der$a0")) (rf "flDir" (PVar "$der$a1")) (rf "flManifest" (PVar "$der$a2")) (rf "flLine" (PVar "$der$a3")) (rf "flRemedy" (PVar "$der$a4")) (rf "flAlso" (PVar "$der$a5"))) false) (PRec "ForeignLib" ((rf "flName" (PVar "$der$b0")) (rf "flDir" (PVar "$der$b1")) (rf "flManifest" (PVar "$der$b2")) (rf "flLine" (PVar "$der$b3")) (rf "flRemedy" (PVar "$der$b4")) (rf "flAlso" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "ForeignLib")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "ForeignLib" ((rf "flName" (PVar "$der$a0")) (rf "flDir" (PVar "$der$a1")) (rf "flManifest" (PVar "$der$a2")) (rf "flLine" (PVar "$der$a3")) (rf "flRemedy" (PVar "$der$a4")) (rf "flAlso" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ForeignLib {")) (ELit (LString " flName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", flDir = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", flManifest = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", flLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", flRemedy = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", flAlso = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
(DData Public "OtherLine" () ((variant "OtherLine" (ConNamed (field "olManifest" (TyCon "String")) (field "olLine" (TyCon "Int")) (field "olDir" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "OtherLine")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "OtherLine" ((rf "olManifest" (PVar "$der$a0")) (rf "olLine" (PVar "$der$a1")) (rf "olDir" (PVar "$der$a2"))) false) (PRec "OtherLine" ((rf "olManifest" (PVar "$der$b0")) (rf "olLine" (PVar "$der$b1")) (rf "olDir" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "OtherLine")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "OtherLine" ((rf "olManifest" (PVar "$der$a0")) (rf "olLine" (PVar "$der$a1")) (rf "olDir" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "OtherLine {")) (ELit (LString " olManifest = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", olLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", olDir = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "LinkPlan" () ((variant "LinkPlan" (ConNamed (field "lpLibs" (TyApp (TyCon "List") (TyCon "ForeignLib"))) (field "lpNotes" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "LinkPlan")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "LinkPlan" ((rf "lpLibs" (PVar "$der$a0")) (rf "lpNotes" (PVar "$der$a1"))) false) (PRec "LinkPlan" ((rf "lpLibs" (PVar "$der$b0")) (rf "lpNotes" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "LinkPlan")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "LinkPlan" ((rf "lpLibs" (PVar "$der$a0")) (rf "lpNotes" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LinkPlan {")) (ELit (LString " lpLibs = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", lpNotes = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "emptyLinkPlan" (TyCon "LinkPlan"))
(DFunDef false "emptyLinkPlan" () (ERecordCreate "LinkPlan" ((fa "lpLibs" (EListLit)) (fa "lpNotes" (EListLit)))))
(DTypeSig true "shownNote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shownNote" ((PVar "note")) (EApp (EApp (EVar "withCode") (EApp (EVar "Coded") (EVar "WFfiLibDirUnused"))) (EVar "note")))
(DTypeSig true "linkPlanOf" (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkPlan")))))
(DFunDef false "linkPlanOf" ((PVar "g")) (EMatch (EApp (EVar "graphPackages") (EVar "g")) (arm (PList) () (EApp (EVar "Ok") (EVar "emptyLinkPlan"))) (arm (PCons (PVar "root") (PVar "deps")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readForeignLibs") (EVar "root"))) (ELam ((PVar "own")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "declaredIn") (EVar "deps"))) (ELam ((PVar "theirs")) (ELet false (PVar "rootNames") (EApp (EVar "Set.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dcName"))) (EVar "own"))) (ELet false (PVar "kept") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "dir") (PVar "ds"))) (ETuple (EVar "dir") (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "d") "dcName")) (EVar "rootNames"))))) (EVar "ds"))))) (EVar "theirs")) (ELet false (PVar "remedyAt") (EApp (EVar "remedyFrom") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (ELet false (PVar "hidden") (EApp (EVar "linesByName") (EVar "theirs")) (EApp (EVar "Ok") (ERecordCreate "LinkPlan" ((fa "lpLibs" (EApp (EApp (EVar "map") (EApp (EVar "alsoDeclared") (EVar "hidden"))) (EApp (EVar "firstOfEach") (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EVar "rootLib") (EVar "root"))) (EVar "own")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "dir") (PVar "ds"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "dependencyLib") (EVar "remedyAt")) (EVar "dir"))) (EVar "ds")))) (EVar "kept")))))) (fa "lpNotes" (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "dir") (PVar "ds"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "unusedDirNote") (EVar "root")) (EVar "remedyAt")) (EVar "dir"))) (EVar "ds")))) (EVar "kept")))))))))))))))))
(DTypeSig false "linesByName" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Declared")))) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyCon "OtherLine")))))
(DFunDef false "linesByName" ((PVar "deps")) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PTuple (PVar "dir") (PVar "d")) (PVar "m")) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EVar "d") "dcName")) (EListLit (EApp (EApp (EVar "otherLine") (EVar "dir")) (EVar "d")))) (EVar "m")))) (EApp (EVar "M.fromList") (EListLit))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "dir") (PVar "ds"))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (ETuple (EVar "dir") (EVar "d")))) (EVar "ds")))) (EVar "deps"))))
(DTypeSig false "otherLine" (TyFun (TyCon "String") (TyFun (TyCon "Declared") (TyCon "OtherLine"))))
(DFunDef false "otherLine" ((PVar "dir") (PVar "d")) (ERecordCreate "OtherLine" ((fa "olManifest" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (fa "olLine" (EFieldAccess (EVar "d") "dcLine")) (fa "olDir" (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcValue") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "d") "dcValue")))))))
(DTypeSig false "alsoDeclared" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyCon "OtherLine"))) (TyFun (TyCon "ForeignLib") (TyCon "ForeignLib"))))
(DFunDef false "alsoDeclared" ((PVar "hidden") (PVar "lib")) (ERecordUpdate (EVar "lib") ((fa "flAlso" (EApp (EApp (EVar "filter") (ELam ((PVar "o")) (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "o") "olManifest") (EFieldAccess (EVar "lib") "flManifest")) (EBinOp "==" (EFieldAccess (EVar "o") "olLine") (EFieldAccess (EVar "lib") "flLine")))))) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EFieldAccess (EVar "lib") "flName")) (EVar "hidden")))))))
(DTypeSig false "declaredIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Declared"))))))))
(DFunDef false "declaredIn" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "declaredIn" ((PCons (PVar "dir") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readForeignLibs") (EVar "dir"))) (ELam ((PVar "ds")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "declaredIn") (EVar "rest"))) (ELam ((PVar "more")) (EApp (EVar "Ok") (EBinOp "::" (ETuple (EVar "dir") (EVar "ds")) (EVar "more"))))))))
(DTypeSig false "readForeignLibs" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Declared"))))))
(DFunDef false "readForeignLibs" ((PVar "dir")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "readManifestAt") (EVar "dir")) (EApp (EVar "optionOr") (EListLit))) (EVar "foreignLibrariesOf")) (EApp (EVar "mapErr") (EApp (EVar "keyFaultText") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))))))
(DTypeSig false "rootLib" (TyFun (TyCon "String") (TyFun (TyCon "Declared") (TyCon "ForeignLib"))))
(DFunDef false "rootLib" ((PVar "root") (PVar "d")) (ERecordCreate "ForeignLib" ((fa "flName" (EFieldAccess (EVar "d") "dcName")) (fa "flDir" (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcValue") (ELit (LString ""))) (ELit (LString "")) (EApp (EApp (EVar "joinPathL") (EVar "root")) (EFieldAccess (EVar "d") "dcValue")))) (fa "flManifest" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml")))) (fa "flLine" (EFieldAccess (EVar "d") "dcLine")) (fa "flRemedy" (EVar "NoRemedy")) (fa "flAlso" (EListLit)))))
(DTypeSig false "dependencyLib" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Remedy")))) (TyFun (TyCon "String") (TyFun (TyCon "Declared") (TyEffect ("IO") None (TyCon "ForeignLib"))))))
(DFunDef false "dependencyLib" ((PVar "remedyAt") (PVar "dir") (PVar "d")) (ERecordCreate "ForeignLib" ((fa "flName" (EFieldAccess (EVar "d") "dcName")) (fa "flDir" (ELit (LString ""))) (fa "flManifest" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (fa "flLine" (EFieldAccess (EVar "d") "dcLine")) (fa "flRemedy" (EApp (EApp (EVar "remedyAt") (EVar "dir")) (EFieldAccess (EVar "d") "dcValue"))) (fa "flAlso" (EListLit)))))
(DTypeSig false "unusedDirNote" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Remedy")))) (TyFun (TyCon "String") (TyFun (TyCon "Declared") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "unusedDirNote" ((PVar "root") (PVar "remedyAt") (PVar "dir") (PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcValue") (ELit (LString ""))) (EListLit) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EVar "d") "dcName")) (DoLet false false (PVar "fix") (EMatch (EApp (EApp (EVar "remedyAt") (EVar "dir")) (EFieldAccess (EVar "d") "dcValue")) (arm (PCon "WriteDir" (PVar "to")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "To link from it, write `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "name")) (EVar "to")))) (ELit (LString "` under [foreign-libraries] in "))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml.")))) (arm (PCon "NoRemedy") () (EApp (EApp (EVar "nameADirectory") (EVar "root")) (EVar "name"))) (arm (PCon "CacheEntry") () (EApp (EApp (EVar "nameADirectory") (EVar "root")) (EVar "name"))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml:"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "d") "dcLine")))) (ELit (LString ": note: the directory `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "dcValue"))) (ELit (LString "` of the foreign library `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is not searched: a dependency's `[foreign-libraries]` gives library names, and the root manifest gives directories. "))) (EApp (EVar "$core.display") (EVar "fix"))) (ELit (LString ""))))))))
(DTypeSig false "nameADirectory" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nameADirectory" ((PVar "root") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "To link from a directory, name it under [foreign-libraries] in ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml, such as `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "name")) (ELit (LString "vendor/lib"))))) (ELit (LString "`."))))
(DTypeSig false "remedyFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Remedy"))))))
(DFunDef false "remedyFrom" ((PVar "rootCanon") (PVar "dir") (PVar "value")) (EBlock (DoLet false false (PVar "pkg") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoExpr (EIf (EBinOp "==" (EVar "value") (ELit (LString ""))) (EVar "NoRemedy") (EIf (EApp (EVar "inPackageCache") (EVar "pkg")) (EVar "CacheEntry") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "value")) (EApp (EVar "remedyDir") (EVar "value")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "joinPathL") (EVar "pkg")) (EVar "value")) (EVar "canonicalOrSelf")) (EApp (EVar "relativeBetween") (EVar "rootCanon"))) (EVar "remedyDir"))))))))
(DTypeSig false "remedyDir" (TyFun (TyCon "String") (TyCon "Remedy")))
(DFunDef false "remedyDir" ((PVar "to")) (EMatch (EApp (EVar "controlIn") (EVar "to")) (arm (PCon "Some" PWild) () (EVar "NoRemedy")) (arm (PCon "None") () (EApp (EVar "WriteDir") (EVar "to")))))
(DTypeSig false "inPackageCache" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "inPackageCache" ((PVar "pkg")) (EMatch (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EApp (EVar "packageCacheRoot") (ELit LUnit))) (arm (PCon "Some" (PVar "cache")) () (EBinOp "||" (EBinOp "==" (EVar "pkg") (EVar "cache")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "/")))) (EVar "pkg")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "firstOfEach" (TyFun (TyApp (TyCon "List") (TyCon "ForeignLib")) (TyApp (TyCon "List") (TyCon "ForeignLib"))))
(DFunDef false "firstOfEach" ((PVar "libs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PVar "l") (PVar "rest"))) (EIf (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "l") "flName")) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EBinOp "::" (EVar "l") (EApp (EApp (EVar "go") (EApp (EApp (EVar "Set.insert") (EFieldAccess (EVar "l") "flName")) (EVar "seen"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EApp (EVar "Set.fromList") (EListLit))) (EVar "libs0"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageGraph" false) (mem "graphPackages" false) (mem "joinPathL" false) (mem "packageCacheRoot" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "DiagId" true) (mem "withCode" false))))
(DUse false (UseGroup ("driver" "manifest_keys") ((mem "Declared" true) (mem "foreignLibrariesOf" false) (mem "keyFaultText" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "manifest") ((mem "controlIn" false) (mem "keyValueLine" false) (mem "readManifestAt" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "relativeBetween" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DUse false (UseAlias ("set") "Set"))
(DUse false (UseAlias ("map") "M"))
(DData Public "Remedy" () ((variant "NoRemedy" (ConPos)) (variant "CacheEntry" (ConPos)) (variant "WriteDir" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Remedy")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NoRemedy") (PCon "NoRemedy")) () (EVar "True")) (arm (PTuple (PCon "CacheEntry") (PCon "CacheEntry")) () (EVar "True")) (arm (PTuple (PCon "WriteDir" (PVar "$der$a0")) (PCon "WriteDir" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Remedy")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NoRemedy") () (ELit (LString "NoRemedy"))) (arm (PCon "CacheEntry") () (ELit (LString "CacheEntry"))) (arm (PCon "WriteDir" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WriteDir ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "ForeignLib" () ((variant "ForeignLib" (ConNamed (field "flName" (TyCon "String")) (field "flDir" (TyCon "String")) (field "flManifest" (TyCon "String")) (field "flLine" (TyCon "Int")) (field "flRemedy" (TyCon "Remedy")) (field "flAlso" (TyApp (TyCon "List") (TyCon "OtherLine")))))) ())
(DImpl true "Eq" ((TyCon "ForeignLib")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ForeignLib" ((rf "flName" (PVar "$der$a0")) (rf "flDir" (PVar "$der$a1")) (rf "flManifest" (PVar "$der$a2")) (rf "flLine" (PVar "$der$a3")) (rf "flRemedy" (PVar "$der$a4")) (rf "flAlso" (PVar "$der$a5"))) false) (PRec "ForeignLib" ((rf "flName" (PVar "$der$b0")) (rf "flDir" (PVar "$der$b1")) (rf "flManifest" (PVar "$der$b2")) (rf "flLine" (PVar "$der$b3")) (rf "flRemedy" (PVar "$der$b4")) (rf "flAlso" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "ForeignLib")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "ForeignLib" ((rf "flName" (PVar "$der$a0")) (rf "flDir" (PVar "$der$a1")) (rf "flManifest" (PVar "$der$a2")) (rf "flLine" (PVar "$der$a3")) (rf "flRemedy" (PVar "$der$a4")) (rf "flAlso" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ForeignLib {")) (ELit (LString " flName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", flDir = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", flManifest = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", flLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", flRemedy = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", flAlso = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
(DData Public "OtherLine" () ((variant "OtherLine" (ConNamed (field "olManifest" (TyCon "String")) (field "olLine" (TyCon "Int")) (field "olDir" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "OtherLine")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "OtherLine" ((rf "olManifest" (PVar "$der$a0")) (rf "olLine" (PVar "$der$a1")) (rf "olDir" (PVar "$der$a2"))) false) (PRec "OtherLine" ((rf "olManifest" (PVar "$der$b0")) (rf "olLine" (PVar "$der$b1")) (rf "olDir" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "OtherLine")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "OtherLine" ((rf "olManifest" (PVar "$der$a0")) (rf "olLine" (PVar "$der$a1")) (rf "olDir" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "OtherLine {")) (ELit (LString " olManifest = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", olLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", olDir = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "LinkPlan" () ((variant "LinkPlan" (ConNamed (field "lpLibs" (TyApp (TyCon "List") (TyCon "ForeignLib"))) (field "lpNotes" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "LinkPlan")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "LinkPlan" ((rf "lpLibs" (PVar "$der$a0")) (rf "lpNotes" (PVar "$der$a1"))) false) (PRec "LinkPlan" ((rf "lpLibs" (PVar "$der$b0")) (rf "lpNotes" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "LinkPlan")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "LinkPlan" ((rf "lpLibs" (PVar "$der$a0")) (rf "lpNotes" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LinkPlan {")) (ELit (LString " lpLibs = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", lpNotes = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "emptyLinkPlan" (TyCon "LinkPlan"))
(DFunDef false "emptyLinkPlan" () (ERecordCreate "LinkPlan" ((fa "lpLibs" (EListLit)) (fa "lpNotes" (EListLit)))))
(DTypeSig true "shownNote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shownNote" ((PVar "note")) (EApp (EApp (EVar "withCode") (EApp (EVar "Coded") (EVar "WFfiLibDirUnused"))) (EVar "note")))
(DTypeSig true "linkPlanOf" (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkPlan")))))
(DFunDef false "linkPlanOf" ((PVar "g")) (EMatch (EApp (EVar "graphPackages") (EVar "g")) (arm (PList) () (EApp (EVar "Ok") (EVar "emptyLinkPlan"))) (arm (PCons (PVar "root") (PVar "deps")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readForeignLibs") (EVar "root"))) (ELam ((PVar "own")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "declaredIn") (EVar "deps"))) (ELam ((PVar "theirs")) (ELet false (PVar "rootNames") (EApp (EVar "Set.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dcName"))) (EVar "own"))) (ELet false (PVar "kept") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "dir") (PVar "ds"))) (ETuple (EVar "dir") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "d") "dcName")) (EVar "rootNames"))))) (EVar "ds"))))) (EVar "theirs")) (ELet false (PVar "remedyAt") (EApp (EVar "remedyFrom") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (ELet false (PVar "hidden") (EApp (EVar "linesByName") (EVar "theirs")) (EApp (EVar "Ok") (ERecordCreate "LinkPlan" ((fa "lpLibs" (EApp (EApp (EMethodRef "map") (EApp (EVar "alsoDeclared") (EVar "hidden"))) (EApp (EVar "firstOfEach") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EVar "rootLib") (EVar "root"))) (EVar "own")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "dir") (PVar "ds"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "dependencyLib") (EVar "remedyAt")) (EVar "dir"))) (EVar "ds")))) (EVar "kept")))))) (fa "lpNotes" (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "dir") (PVar "ds"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "unusedDirNote") (EVar "root")) (EVar "remedyAt")) (EVar "dir"))) (EVar "ds")))) (EVar "kept")))))))))))))))))
(DTypeSig false "linesByName" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Declared")))) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyCon "OtherLine")))))
(DFunDef false "linesByName" ((PVar "deps")) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PTuple (PVar "dir") (PVar "d")) (PVar "m")) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EVar "d") "dcName")) (EListLit (EApp (EApp (EVar "otherLine") (EVar "dir")) (EVar "d")))) (EVar "m")))) (EApp (EVar "M.fromList") (EListLit))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "dir") (PVar "ds"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (ETuple (EVar "dir") (EVar "d")))) (EVar "ds")))) (EVar "deps"))))
(DTypeSig false "otherLine" (TyFun (TyCon "String") (TyFun (TyCon "Declared") (TyCon "OtherLine"))))
(DFunDef false "otherLine" ((PVar "dir") (PVar "d")) (ERecordCreate "OtherLine" ((fa "olManifest" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (fa "olLine" (EFieldAccess (EVar "d") "dcLine")) (fa "olDir" (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcValue") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "d") "dcValue")))))))
(DTypeSig false "alsoDeclared" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyCon "OtherLine"))) (TyFun (TyCon "ForeignLib") (TyCon "ForeignLib"))))
(DFunDef false "alsoDeclared" ((PVar "hidden") (PVar "lib")) (ERecordUpdate (EVar "lib") ((fa "flAlso" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "o")) (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "o") "olManifest") (EFieldAccess (EVar "lib") "flManifest")) (EBinOp "==" (EFieldAccess (EVar "o") "olLine") (EFieldAccess (EVar "lib") "flLine")))))) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EFieldAccess (EVar "lib") "flName")) (EVar "hidden")))))))
(DTypeSig false "declaredIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Declared"))))))))
(DFunDef false "declaredIn" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "declaredIn" ((PCons (PVar "dir") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readForeignLibs") (EVar "dir"))) (ELam ((PVar "ds")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "declaredIn") (EVar "rest"))) (ELam ((PVar "more")) (EApp (EVar "Ok") (EBinOp "::" (ETuple (EVar "dir") (EVar "ds")) (EVar "more"))))))))
(DTypeSig false "readForeignLibs" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Declared"))))))
(DFunDef false "readForeignLibs" ((PVar "dir")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "readManifestAt") (EVar "dir")) (EApp (EVar "optionOr") (EListLit))) (EVar "foreignLibrariesOf")) (EApp (EVar "mapErr") (EApp (EVar "keyFaultText") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))))))
(DTypeSig false "rootLib" (TyFun (TyCon "String") (TyFun (TyCon "Declared") (TyCon "ForeignLib"))))
(DFunDef false "rootLib" ((PVar "root") (PVar "d")) (ERecordCreate "ForeignLib" ((fa "flName" (EFieldAccess (EVar "d") "dcName")) (fa "flDir" (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcValue") (ELit (LString ""))) (ELit (LString "")) (EApp (EApp (EVar "joinPathL") (EVar "root")) (EFieldAccess (EVar "d") "dcValue")))) (fa "flManifest" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml")))) (fa "flLine" (EFieldAccess (EVar "d") "dcLine")) (fa "flRemedy" (EVar "NoRemedy")) (fa "flAlso" (EListLit)))))
(DTypeSig false "dependencyLib" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Remedy")))) (TyFun (TyCon "String") (TyFun (TyCon "Declared") (TyEffect ("IO") None (TyCon "ForeignLib"))))))
(DFunDef false "dependencyLib" ((PVar "remedyAt") (PVar "dir") (PVar "d")) (ERecordCreate "ForeignLib" ((fa "flName" (EFieldAccess (EVar "d") "dcName")) (fa "flDir" (ELit (LString ""))) (fa "flManifest" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (fa "flLine" (EFieldAccess (EVar "d") "dcLine")) (fa "flRemedy" (EApp (EApp (EVar "remedyAt") (EVar "dir")) (EFieldAccess (EVar "d") "dcValue"))) (fa "flAlso" (EListLit)))))
(DTypeSig false "unusedDirNote" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Remedy")))) (TyFun (TyCon "String") (TyFun (TyCon "Declared") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "unusedDirNote" ((PVar "root") (PVar "remedyAt") (PVar "dir") (PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcValue") (ELit (LString ""))) (EListLit) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EVar "d") "dcName")) (DoLet false false (PVar "fix") (EMatch (EApp (EApp (EVar "remedyAt") (EVar "dir")) (EFieldAccess (EVar "d") "dcValue")) (arm (PCon "WriteDir" (PVar "to")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "To link from it, write `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "name")) (EVar "to")))) (ELit (LString "` under [foreign-libraries] in "))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml.")))) (arm (PCon "NoRemedy") () (EApp (EApp (EVar "nameADirectory") (EVar "root")) (EVar "name"))) (arm (PCon "CacheEntry") () (EApp (EApp (EVar "nameADirectory") (EVar "root")) (EVar "name"))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml:"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "d") "dcLine")))) (ELit (LString ": note: the directory `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "dcValue"))) (ELit (LString "` of the foreign library `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is not searched: a dependency's `[foreign-libraries]` gives library names, and the root manifest gives directories. "))) (EApp (EVar "$core.display") (EVar "fix"))) (ELit (LString ""))))))))
(DTypeSig false "nameADirectory" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nameADirectory" ((PVar "root") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "To link from a directory, name it under [foreign-libraries] in ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml, such as `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "name")) (ELit (LString "vendor/lib"))))) (ELit (LString "`."))))
(DTypeSig false "remedyFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Remedy"))))))
(DFunDef false "remedyFrom" ((PVar "rootCanon") (PVar "dir") (PVar "value")) (EBlock (DoLet false false (PVar "pkg") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoExpr (EIf (EBinOp "==" (EVar "value") (ELit (LString ""))) (EVar "NoRemedy") (EIf (EApp (EVar "inPackageCache") (EVar "pkg")) (EVar "CacheEntry") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "value")) (EApp (EVar "remedyDir") (EVar "value")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "joinPathL") (EVar "pkg")) (EVar "value")) (EVar "canonicalOrSelf")) (EApp (EVar "relativeBetween") (EVar "rootCanon"))) (EVar "remedyDir"))))))))
(DTypeSig false "remedyDir" (TyFun (TyCon "String") (TyCon "Remedy")))
(DFunDef false "remedyDir" ((PVar "to")) (EMatch (EApp (EVar "controlIn") (EVar "to")) (arm (PCon "Some" PWild) () (EVar "NoRemedy")) (arm (PCon "None") () (EApp (EVar "WriteDir") (EVar "to")))))
(DTypeSig false "inPackageCache" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "inPackageCache" ((PVar "pkg")) (EMatch (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EApp (EVar "packageCacheRoot") (ELit LUnit))) (arm (PCon "Some" (PVar "cache")) () (EBinOp "||" (EBinOp "==" (EVar "pkg") (EVar "cache")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "/")))) (EVar "pkg")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "firstOfEach" (TyFun (TyApp (TyCon "List") (TyCon "ForeignLib")) (TyApp (TyCon "List") (TyCon "ForeignLib"))))
(DFunDef false "firstOfEach" ((PVar "libs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PVar "l") (PVar "rest"))) (EIf (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "l") "flName")) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EBinOp "::" (EVar "l") (EApp (EApp (EVar "go") (EApp (EApp (EVar "Set.insert") (EFieldAccess (EVar "l") "flName")) (EVar "seen"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EApp (EVar "Set.fromList") (EListLit))) (EVar "libs0"))))
