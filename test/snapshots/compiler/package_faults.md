# META
source_lines=214
stages=DESUGAR,MARK
# SOURCE
-- Finds what the words of a load's package faults need from the disk
-- (`driver.package_fault_text.PackageNotes`): the names behind the manifests a
-- fault cites, which lines lie in a fetched copy, and why a package's name is no
-- key for its line.

import support.path.{dirOf, canonicalOrSelf}
import driver.package_graph.{
  DepLine(..), PackageError(..), ShadowOwner(..), Unnamed(..), faultManifests,
  packageCacheRoot, readDepLines, readPackageName
}
import support.util.{
  sortUniqS,
}

import driver.package_fault_text.{
  PackageNotes(..), NotKey(..), KeyHolder(..), OwnKey(..), OwnName(..),
  LineNote(..), shadowedManifest, lineRef
}
import driver.package_names.{
  inFetchedCache, packageDirOf, packageNameIn, whyNotKey
}

-- What the wording of the faults [errs] of the load of [entry] reads from the
-- disk.
export
packageNotes : String -> List PackageError -> <IO> PackageNotes
packageNotes entry errs = PackageNotes {
  pnRootManifest = "\{packageDirOf entry}/medaka.toml",
  pnNames =
    map
      (m => (m, packageNameIn (dirOf m)))
      (sortUniqS (flatMap citedManifests errs)),
  pnNotKeys = [],
  pnLineNotes =
    flatMap (lineNotesIn (map canonicalOrSelf (packageCacheRoot ()))) errs,
}

-- What the fault [err] reads of its lines: whether the manifest of a line is a
-- fetched copy in the package cache [cache], and whether a line's path is no
-- directory.
lineNotesIn : Option String -> PackageError -> <IO> List (String, LineNote)
lineNotesIn cache (TwoRoots a b) = copyNote cache a ++ copyNote cache b
lineNotesIn cache (KeyNotName l _) = copyNote cache l
lineNotesIn cache (NamesNoPackage l _) = copyNote cache l
lineNotesIn cache (ShadowingName l _) = copyNote cache l
lineNotesIn _ (MissingDirectory l) = [(lineRef l, DirectoryAbsent)]
lineNotesIn _ (NotADirectory l) = [(lineRef l, DirectoryAbsent)]
lineNotesIn _ (LinkedEntry l) = [(lineRef l, DirectoryAbsent)]
lineNotesIn _ _ = []

-- `InFetchedCopy` for the line [l], when its manifest lies in the cache.
copyNote : Option String -> DepLine -> <IO> List (String, LineNote)
copyNote cache l =
  if inFetchedCache cache (canonicalOrSelf (dirOf l.dlManifest)) then
    [(lineRef l, InFetchedCopy)]
  else
    []

-- `KeyOfNeither`, on the line [a], when the key the lines [a] and [b] require
-- two directories under is the `[package] name` of neither, both of which are
-- read, with what each name is as the key of its line.
clashNote : Option String ->
  String ->
  DepLine ->
  DepLine ->
  <IO> List (String, LineNote)
clashNote stdlib rootDir a b = match (
  readPackageName a.dlRoot,
  readPackageName b.dlRoot,
)
  (Some nameA, Some nameB) =>
    if nameA == a.dlName || nameB == a.dlName then
      []
    else
      [
          (
            lineRef a,
            KeyOfNeither
              (OwnName nameA (ownKey stdlib rootDir a nameA))
              (OwnName nameB (ownKey stdlib rootDir b nameB)),
          ),
        ]
        ++ (if any (d => d.dlName == nameA) (readDepLines rootDir) then
          [(lineRef a, RootDeclares nameA)]
        else
          [])
  _ => []

-- What the package name [name] of the line [l] is as that line's key
-- (`whyNotKey`): no key, a key a line of the manifest declares already, or a key.
ownKey : Option String -> String -> DepLine -> String -> <IO> OwnKey
ownKey stdlib rootDir l name =
  let dir = dirOf l.dlManifest
  match whyNotKey stdlib dir rootDir (canonicalOrSelf l.dlRoot) name []
    Some why => OwnKeyRefused why
    None => match find (d => d.dlName == name) (readDepLines dir)
      Some held => OwnKeyTaken held
      None => OwnKeyFree

-- [notes] with the reason each key fault of [errs] has no line to write, and
-- the key each two-roots fault's packages are rewritten as, read from the
-- manifests of the load of the root package at [rootDir] over the stdlib
-- [stdlib].
export
withNotKeys : Option String ->
  String ->
  List PackageError ->
  PackageNotes ->
  <IO> PackageNotes
withNotKeys stdlib rootDir errs notes = { notes |
  pnNotKeys = flatMap (notKeyIn stdlib rootDir errs) errs,
  pnLineNotes = notes.pnLineNotes ++ flatMap (clashNotesIn stdlib rootDir) errs,
}

clashNotesIn : Option String ->
  String ->
  PackageError ->
  <IO> List (String, LineNote)
clashNotesIn stdlib rootDir (TwoRoots a b) = clashNote stdlib rootDir a b
clashNotesIn _ _ _ = []

-- Why the package name of a `KeyNotName` fault, or the key of a
-- `NamesNoPackage` one that names no stdlib, cannot be written as the key, when
-- it cannot (`whyNotKey`), and for a key fault the line that holds the key
-- already.  The key of a `NamesNoPackage` line is judged at the line's own
-- directory.  Every other fault carries no note.
notKeyIn : Option String ->
  String ->
  List PackageError ->
  PackageError ->
  <IO> List (String, NotKey)
notKeyIn stdlib rootDir errs (KeyNotName l name) =
  let dir = dirOf l.dlManifest
  let lines = readDepLines dir
  let holder = find (d => d.dlName == name) lines
  map
    (why => (
      lineRef l,
      NotKey { nkWhy = why, nkHolder = map (keyHolder errs l) holder },
    ))
    (toList
      (whyNotKey
        stdlib
        dir
        rootDir
        (canonicalOrSelf l.dlRoot)
        name
        (map (d => d.dlName) lines)))
notKeyIn stdlib rootDir _ (NamesNoPackage l what)
  | what /= TheStdlib =
    map
      (why => (lineRef l, NotKey { nkWhy = why, nkHolder = None }))
      (toList
        (whyNotKey
          stdlib
          (dirOf l.dlManifest)
          rootDir
          (canonicalOrSelf l.dlRoot)
          l.dlName
          []))
notKeyIn _ _ _ _ = []

-- What the line [held] of the manifest of [l] is to the fault of [l], which
-- needs the key [held] has.
keyHolder : List PackageError -> DepLine -> DepLine -> <IO> KeyHolder
keyHolder errs l held
  | canonicalOrSelf held.dlRoot == canonicalOrSelf l.dlRoot = HeldSame held
  | any (isKeyFaultAt held) errs =
    optionOr (HeldFaulted held) (map (HeldRing held) (keyRing errs l))
  | isNone (readPackageName held.dlRoot) = HeldUnnamed held
  | otherwise = HeldOther held

isKeyFaultAt : DepLine -> PackageError -> Bool
isKeyFaultAt held (KeyNotName l _) =
  l.dlManifest == held.dlManifest && l.dlLine == held.dlLine
isKeyFaultAt _ _ = False

-- The lines of the key faults that hold each other's keys in a ring through
-- the key fault at [l], from [l] on, each with the name its package needs as
-- its key: each line holds the key the line before it needs, and [l] the key
-- the last needs.  `None` when [l] is on no ring.
keyRing : List PackageError -> DepLine -> Option (List (DepLine, String))
keyRing errs start = go [] start (length errs)
  where
    go seen cur fuel = match find (isKeyFaultAt cur) errs
      Some (KeyNotName _ need) =>
        let seen2 = seen ++ [(cur, need)]
        match find (keyFaultDeclaring cur need) errs
          Some (KeyNotName next _) =>
            if next.dlManifest == start.dlManifest
              && next.dlLine == start.dlLine then
              Some seen2
            else if fuel <= 0 then
              None
            else
              go seen2 next (fuel - 1)
          _ => None
      _ => None

-- Whether [err] is a key fault in the manifest of [l] at a line that declares
-- the key [key].
keyFaultDeclaring : DepLine -> String -> PackageError -> Bool
keyFaultDeclaring l key (KeyNotName at _) =
  at.dlManifest == l.dlManifest && at.dlName == key
keyFaultDeclaring _ _ _ = False

citedManifests : PackageError -> List String
citedManifests err =
  let atFaults = faultManifests err
  match err
    ShadowingName _ what => match what.shOwner
      RootPackage => atFaults ++ [shadowedManifest what.shPath]
      _ => atFaults
    _ => atFaults
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "DepLine" true) (mem "PackageError" true) (mem "ShadowOwner" true) (mem "Unnamed" true) (mem "faultManifests" false) (mem "packageCacheRoot" false) (mem "readDepLines" false) (mem "readPackageName" false))))
(DUse false (UseGroup ("support" "util") ((mem "sortUniqS" false))))
(DUse false (UseGroup ("driver" "package_fault_text") ((mem "PackageNotes" true) (mem "NotKey" true) (mem "KeyHolder" true) (mem "OwnKey" true) (mem "OwnName" true) (mem "LineNote" true) (mem "shadowedManifest" false) (mem "lineRef" false))))
(DUse false (UseGroup ("driver" "package_names") ((mem "inFetchedCache" false) (mem "packageDirOf" false) (mem "packageNameIn" false) (mem "whyNotKey" false))))
(DTypeSig true "packageNotes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyEffect ("IO") None (TyCon "PackageNotes")))))
(DFunDef false "packageNotes" ((PVar "entry") (PVar "errs")) (ERecordCreate "PackageNotes" ((fa "pnRootManifest" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "packageDirOf") (EVar "entry")))) (ELit (LString "/medaka.toml")))) (fa "pnNames" (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EVar "m") (EApp (EVar "packageNameIn") (EApp (EVar "dirOf") (EVar "m")))))) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "flatMap") (EVar "citedManifests")) (EVar "errs"))))) (fa "pnNotKeys" (EListLit)) (fa "pnLineNotes" (EApp (EApp (EVar "flatMap") (EApp (EVar "lineNotesIn") (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EApp (EVar "packageCacheRoot") (ELit LUnit))))) (EVar "errs"))))))
(DTypeSig false "lineNotesIn" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PackageError") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LineNote")))))))
(DFunDef false "lineNotesIn" ((PVar "cache") (PCon "TwoRoots" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "a")) (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "b"))))
(DFunDef false "lineNotesIn" ((PVar "cache") (PCon "KeyNotName" (PVar "l") PWild)) (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "l")))
(DFunDef false "lineNotesIn" ((PVar "cache") (PCon "NamesNoPackage" (PVar "l") PWild)) (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "l")))
(DFunDef false "lineNotesIn" ((PVar "cache") (PCon "ShadowingName" (PVar "l") PWild)) (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "l")))
(DFunDef false "lineNotesIn" (PWild (PCon "MissingDirectory" (PVar "l"))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "l")) (EVar "DirectoryAbsent"))))
(DFunDef false "lineNotesIn" (PWild (PCon "NotADirectory" (PVar "l"))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "l")) (EVar "DirectoryAbsent"))))
(DFunDef false "lineNotesIn" (PWild (PCon "LinkedEntry" (PVar "l"))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "l")) (EVar "DirectoryAbsent"))))
(DFunDef false "lineNotesIn" (PWild PWild) (EListLit))
(DTypeSig false "copyNote" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LineNote")))))))
(DFunDef false "copyNote" ((PVar "cache") (PVar "l")) (EIf (EApp (EApp (EVar "inFetchedCache") (EVar "cache")) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest")))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "l")) (EVar "InFetchedCopy"))) (EListLit)))
(DTypeSig false "clashNote" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "DepLine") (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LineNote")))))))))
(DFunDef false "clashNote" ((PVar "stdlib") (PVar "rootDir") (PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "readPackageName") (EFieldAccess (EVar "a") "dlRoot")) (EApp (EVar "readPackageName") (EFieldAccess (EVar "b") "dlRoot"))) (arm (PTuple (PCon "Some" (PVar "nameA")) (PCon "Some" (PVar "nameB"))) () (EIf (EBinOp "||" (EBinOp "==" (EVar "nameA") (EFieldAccess (EVar "a") "dlName")) (EBinOp "==" (EVar "nameB") (EFieldAccess (EVar "a") "dlName"))) (EListLit) (EBinOp "++" (EListLit (ETuple (EApp (EVar "lineRef") (EVar "a")) (EApp (EApp (EVar "KeyOfNeither") (EApp (EApp (EVar "OwnName") (EVar "nameA")) (EApp (EApp (EApp (EApp (EVar "ownKey") (EVar "stdlib")) (EVar "rootDir")) (EVar "a")) (EVar "nameA")))) (EApp (EApp (EVar "OwnName") (EVar "nameB")) (EApp (EApp (EApp (EApp (EVar "ownKey") (EVar "stdlib")) (EVar "rootDir")) (EVar "b")) (EVar "nameB")))))) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "d")) (EBinOp "==" (EFieldAccess (EVar "d") "dlName") (EVar "nameA")))) (EApp (EVar "readDepLines") (EVar "rootDir"))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "a")) (EApp (EVar "RootDeclares") (EVar "nameA")))) (EListLit))))) (arm PWild () (EListLit))))
(DTypeSig false "ownKey" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "DepLine") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "OwnKey")))))))
(DFunDef false "ownKey" ((PVar "stdlib") (PVar "rootDir") (PVar "l") (PVar "name")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whyNotKey") (EVar "stdlib")) (EVar "dir")) (EVar "rootDir")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot"))) (EVar "name")) (EListLit)) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "OwnKeyRefused") (EVar "why"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "d")) (EBinOp "==" (EFieldAccess (EVar "d") "dlName") (EVar "name")))) (EApp (EVar "readDepLines") (EVar "dir"))) (arm (PCon "Some" (PVar "held")) () (EApp (EVar "OwnKeyTaken") (EVar "held"))) (arm (PCon "None") () (EVar "OwnKeyFree"))))))))
(DTypeSig true "withNotKeys" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyFun (TyCon "PackageNotes") (TyEffect ("IO") None (TyCon "PackageNotes")))))))
(DFunDef false "withNotKeys" ((PVar "stdlib") (PVar "rootDir") (PVar "errs") (PVar "notes")) (ERecordUpdate (EVar "notes") ((fa "pnNotKeys" (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "notKeyIn") (EVar "stdlib")) (EVar "rootDir")) (EVar "errs"))) (EVar "errs"))) (fa "pnLineNotes" (EBinOp "++" (EFieldAccess (EVar "notes") "pnLineNotes") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "clashNotesIn") (EVar "stdlib")) (EVar "rootDir"))) (EVar "errs")))))))
(DTypeSig false "clashNotesIn" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PackageError") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LineNote"))))))))
(DFunDef false "clashNotesIn" ((PVar "stdlib") (PVar "rootDir") (PCon "TwoRoots" (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EApp (EVar "clashNote") (EVar "stdlib")) (EVar "rootDir")) (EVar "a")) (EVar "b")))
(DFunDef false "clashNotesIn" (PWild PWild PWild) (EListLit))
(DTypeSig false "notKeyIn" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyFun (TyCon "PackageError") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "NotKey")))))))))
(DFunDef false "notKeyIn" ((PVar "stdlib") (PVar "rootDir") (PVar "errs") (PCon "KeyNotName" (PVar "l") (PVar "name"))) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest"))) (DoLet false false (PVar "lines") (EApp (EVar "readDepLines") (EVar "dir"))) (DoLet false false (PVar "holder") (EApp (EApp (EVar "find") (ELam ((PVar "d")) (EBinOp "==" (EFieldAccess (EVar "d") "dlName") (EVar "name")))) (EVar "lines"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "why")) (ETuple (EApp (EVar "lineRef") (EVar "l")) (ERecordCreate "NotKey" ((fa "nkWhy" (EVar "why")) (fa "nkHolder" (EApp (EApp (EVar "map") (EApp (EApp (EVar "keyHolder") (EVar "errs")) (EVar "l"))) (EVar "holder")))))))) (EApp (EVar "toList") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whyNotKey") (EVar "stdlib")) (EVar "dir")) (EVar "rootDir")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot"))) (EVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dlName"))) (EVar "lines"))))))))
(DFunDef false "notKeyIn" ((PVar "stdlib") (PVar "rootDir") PWild (PCon "NamesNoPackage" (PVar "l") (PVar "what"))) (EIf (EBinOp "/=" (EVar "what") (EVar "TheStdlib")) (EApp (EApp (EVar "map") (ELam ((PVar "why")) (ETuple (EApp (EVar "lineRef") (EVar "l")) (ERecordCreate "NotKey" ((fa "nkWhy" (EVar "why")) (fa "nkHolder" (EVar "None"))))))) (EApp (EVar "toList") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whyNotKey") (EVar "stdlib")) (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest"))) (EVar "rootDir")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot"))) (EFieldAccess (EVar "l") "dlName")) (EListLit)))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "notKeyIn" (PWild PWild PWild PWild) (EListLit))
(DTypeSig false "keyHolder" (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyFun (TyCon "DepLine") (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyCon "KeyHolder"))))))
(DFunDef false "keyHolder" ((PVar "errs") (PVar "l") (PVar "held")) (EIf (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "held") "dlRoot")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot"))) (EApp (EVar "HeldSame") (EVar "held")) (EIf (EApp (EApp (EVar "any") (EApp (EVar "isKeyFaultAt") (EVar "held"))) (EVar "errs")) (EApp (EApp (EVar "optionOr") (EApp (EVar "HeldFaulted") (EVar "held"))) (EApp (EApp (EVar "map") (EApp (EVar "HeldRing") (EVar "held"))) (EApp (EApp (EVar "keyRing") (EVar "errs")) (EVar "l")))) (EIf (EApp (EVar "isNone") (EApp (EVar "readPackageName") (EFieldAccess (EVar "held") "dlRoot"))) (EApp (EVar "HeldUnnamed") (EVar "held")) (EIf (EVar "otherwise") (EApp (EVar "HeldOther") (EVar "held")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "isKeyFaultAt" (TyFun (TyCon "DepLine") (TyFun (TyCon "PackageError") (TyCon "Bool"))))
(DFunDef false "isKeyFaultAt" ((PVar "held") (PCon "KeyNotName" (PVar "l") PWild)) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "l") "dlManifest") (EFieldAccess (EVar "held") "dlManifest")) (EBinOp "==" (EFieldAccess (EVar "l") "dlLine") (EFieldAccess (EVar "held") "dlLine"))))
(DFunDef false "isKeyFaultAt" (PWild PWild) (EVar "False"))
(DTypeSig false "keyRing" (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyFun (TyCon "DepLine") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "String")))))))
(DFunDef false "keyRing" ((PVar "errs") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "seen") (PVar "cur") (PVar "fuel")) (EMatch (EApp (EApp (EVar "find") (EApp (EVar "isKeyFaultAt") (EVar "cur"))) (EVar "errs")) (arm (PCon "Some" (PCon "KeyNotName" PWild (PVar "need"))) () (EBlock (DoLet false false (PVar "seen2") (EBinOp "++" (EVar "seen") (EListLit (ETuple (EVar "cur") (EVar "need"))))) (DoExpr (EMatch (EApp (EApp (EVar "find") (EApp (EApp (EVar "keyFaultDeclaring") (EVar "cur")) (EVar "need"))) (EVar "errs")) (arm (PCon "Some" (PCon "KeyNotName" (PVar "next") PWild)) () (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "next") "dlManifest") (EFieldAccess (EVar "start") "dlManifest")) (EBinOp "==" (EFieldAccess (EVar "next") "dlLine") (EFieldAccess (EVar "start") "dlLine"))) (EApp (EVar "Some") (EVar "seen2")) (EIf (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EApp (EVar "go") (EVar "seen2")) (EVar "next")) (EBinOp "-" (EVar "fuel") (ELit (LInt 1))))))) (arm PWild () (EVar "None")))))) (arm PWild () (EVar "None")))))) (EApp (EApp (EApp (EVar "go") (EListLit)) (EVar "start")) (EApp (EVar "length") (EVar "errs")))))
(DTypeSig false "keyFaultDeclaring" (TyFun (TyCon "DepLine") (TyFun (TyCon "String") (TyFun (TyCon "PackageError") (TyCon "Bool")))))
(DFunDef false "keyFaultDeclaring" ((PVar "l") (PVar "key") (PCon "KeyNotName" (PVar "at") PWild)) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "at") "dlManifest") (EFieldAccess (EVar "l") "dlManifest")) (EBinOp "==" (EFieldAccess (EVar "at") "dlName") (EVar "key"))))
(DFunDef false "keyFaultDeclaring" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "citedManifests" (TyFun (TyCon "PackageError") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "citedManifests" ((PVar "err")) (EBlock (DoLet false false (PVar "atFaults") (EApp (EVar "faultManifests") (EVar "err"))) (DoExpr (EMatch (EVar "err") (arm (PCon "ShadowingName" PWild (PVar "what")) () (EMatch (EFieldAccess (EVar "what") "shOwner") (arm (PCon "RootPackage") () (EBinOp "++" (EVar "atFaults") (EListLit (EApp (EVar "shadowedManifest") (EFieldAccess (EVar "what") "shPath"))))) (arm PWild () (EVar "atFaults")))) (arm PWild () (EVar "atFaults"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "DepLine" true) (mem "PackageError" true) (mem "ShadowOwner" true) (mem "Unnamed" true) (mem "faultManifests" false) (mem "packageCacheRoot" false) (mem "readDepLines" false) (mem "readPackageName" false))))
(DUse false (UseGroup ("support" "util") ((mem "sortUniqS" false))))
(DUse false (UseGroup ("driver" "package_fault_text") ((mem "PackageNotes" true) (mem "NotKey" true) (mem "KeyHolder" true) (mem "OwnKey" true) (mem "OwnName" true) (mem "LineNote" true) (mem "shadowedManifest" false) (mem "lineRef" false))))
(DUse false (UseGroup ("driver" "package_names") ((mem "inFetchedCache" false) (mem "packageDirOf" false) (mem "packageNameIn" false) (mem "whyNotKey" false))))
(DTypeSig true "packageNotes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyEffect ("IO") None (TyCon "PackageNotes")))))
(DFunDef false "packageNotes" ((PVar "entry") (PVar "errs")) (ERecordCreate "PackageNotes" ((fa "pnRootManifest" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "packageDirOf") (EVar "entry")))) (ELit (LString "/medaka.toml")))) (fa "pnNames" (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EVar "m") (EApp (EVar "packageNameIn") (EApp (EVar "dirOf") (EVar "m")))))) (EApp (EVar "sortUniqS") (EApp (EApp (EDictApp "flatMap") (EVar "citedManifests")) (EVar "errs"))))) (fa "pnNotKeys" (EListLit)) (fa "pnLineNotes" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "lineNotesIn") (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EApp (EVar "packageCacheRoot") (ELit LUnit))))) (EVar "errs"))))))
(DTypeSig false "lineNotesIn" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PackageError") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LineNote")))))))
(DFunDef false "lineNotesIn" ((PVar "cache") (PCon "TwoRoots" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "a")) (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "b"))))
(DFunDef false "lineNotesIn" ((PVar "cache") (PCon "KeyNotName" (PVar "l") PWild)) (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "l")))
(DFunDef false "lineNotesIn" ((PVar "cache") (PCon "NamesNoPackage" (PVar "l") PWild)) (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "l")))
(DFunDef false "lineNotesIn" ((PVar "cache") (PCon "ShadowingName" (PVar "l") PWild)) (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "l")))
(DFunDef false "lineNotesIn" (PWild (PCon "MissingDirectory" (PVar "l"))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "l")) (EVar "DirectoryAbsent"))))
(DFunDef false "lineNotesIn" (PWild (PCon "NotADirectory" (PVar "l"))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "l")) (EVar "DirectoryAbsent"))))
(DFunDef false "lineNotesIn" (PWild (PCon "LinkedEntry" (PVar "l"))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "l")) (EVar "DirectoryAbsent"))))
(DFunDef false "lineNotesIn" (PWild PWild) (EListLit))
(DTypeSig false "copyNote" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LineNote")))))))
(DFunDef false "copyNote" ((PVar "cache") (PVar "l")) (EIf (EApp (EApp (EVar "inFetchedCache") (EVar "cache")) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest")))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "l")) (EVar "InFetchedCopy"))) (EListLit)))
(DTypeSig false "clashNote" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "DepLine") (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LineNote")))))))))
(DFunDef false "clashNote" ((PVar "stdlib") (PVar "rootDir") (PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "readPackageName") (EFieldAccess (EVar "a") "dlRoot")) (EApp (EVar "readPackageName") (EFieldAccess (EVar "b") "dlRoot"))) (arm (PTuple (PCon "Some" (PVar "nameA")) (PCon "Some" (PVar "nameB"))) () (EIf (EBinOp "||" (EBinOp "==" (EVar "nameA") (EFieldAccess (EVar "a") "dlName")) (EBinOp "==" (EVar "nameB") (EFieldAccess (EVar "a") "dlName"))) (EListLit) (EBinOp "++" (EListLit (ETuple (EApp (EVar "lineRef") (EVar "a")) (EApp (EApp (EVar "KeyOfNeither") (EApp (EApp (EVar "OwnName") (EVar "nameA")) (EApp (EApp (EApp (EApp (EVar "ownKey") (EVar "stdlib")) (EVar "rootDir")) (EVar "a")) (EVar "nameA")))) (EApp (EApp (EVar "OwnName") (EVar "nameB")) (EApp (EApp (EApp (EApp (EVar "ownKey") (EVar "stdlib")) (EVar "rootDir")) (EVar "b")) (EVar "nameB")))))) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "d")) (EBinOp "==" (EFieldAccess (EVar "d") "dlName") (EVar "nameA")))) (EApp (EVar "readDepLines") (EVar "rootDir"))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "a")) (EApp (EVar "RootDeclares") (EVar "nameA")))) (EListLit))))) (arm PWild () (EListLit))))
(DTypeSig false "ownKey" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "DepLine") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "OwnKey")))))))
(DFunDef false "ownKey" ((PVar "stdlib") (PVar "rootDir") (PVar "l") (PVar "name")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whyNotKey") (EVar "stdlib")) (EVar "dir")) (EVar "rootDir")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot"))) (EVar "name")) (EListLit)) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "OwnKeyRefused") (EVar "why"))) (arm (PCon "None") () (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "d")) (EBinOp "==" (EFieldAccess (EVar "d") "dlName") (EVar "name")))) (EApp (EVar "readDepLines") (EVar "dir"))) (arm (PCon "Some" (PVar "held")) () (EApp (EVar "OwnKeyTaken") (EVar "held"))) (arm (PCon "None") () (EVar "OwnKeyFree"))))))))
(DTypeSig true "withNotKeys" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyFun (TyCon "PackageNotes") (TyEffect ("IO") None (TyCon "PackageNotes")))))))
(DFunDef false "withNotKeys" ((PVar "stdlib") (PVar "rootDir") (PVar "errs") (PVar "notes")) (ERecordUpdate (EVar "notes") ((fa "pnNotKeys" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "notKeyIn") (EVar "stdlib")) (EVar "rootDir")) (EVar "errs"))) (EVar "errs"))) (fa "pnLineNotes" (EBinOp "++" (EFieldAccess (EVar "notes") "pnLineNotes") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "clashNotesIn") (EVar "stdlib")) (EVar "rootDir"))) (EVar "errs")))))))
(DTypeSig false "clashNotesIn" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PackageError") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LineNote"))))))))
(DFunDef false "clashNotesIn" ((PVar "stdlib") (PVar "rootDir") (PCon "TwoRoots" (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EApp (EVar "clashNote") (EVar "stdlib")) (EVar "rootDir")) (EVar "a")) (EVar "b")))
(DFunDef false "clashNotesIn" (PWild PWild PWild) (EListLit))
(DTypeSig false "notKeyIn" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyFun (TyCon "PackageError") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "NotKey")))))))))
(DFunDef false "notKeyIn" ((PVar "stdlib") (PVar "rootDir") (PVar "errs") (PCon "KeyNotName" (PVar "l") (PVar "name"))) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest"))) (DoLet false false (PVar "lines") (EApp (EVar "readDepLines") (EVar "dir"))) (DoLet false false (PVar "holder") (EApp (EApp (EDictApp "find") (ELam ((PVar "d")) (EBinOp "==" (EFieldAccess (EVar "d") "dlName") (EVar "name")))) (EVar "lines"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "why")) (ETuple (EApp (EVar "lineRef") (EVar "l")) (ERecordCreate "NotKey" ((fa "nkWhy" (EVar "why")) (fa "nkHolder" (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "keyHolder") (EVar "errs")) (EVar "l"))) (EVar "holder")))))))) (EApp (EMethodRef "toList") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whyNotKey") (EVar "stdlib")) (EVar "dir")) (EVar "rootDir")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot"))) (EVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dlName"))) (EVar "lines"))))))))
(DFunDef false "notKeyIn" ((PVar "stdlib") (PVar "rootDir") PWild (PCon "NamesNoPackage" (PVar "l") (PVar "what"))) (EIf (EBinOp "/=" (EVar "what") (EVar "TheStdlib")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "why")) (ETuple (EApp (EVar "lineRef") (EVar "l")) (ERecordCreate "NotKey" ((fa "nkWhy" (EVar "why")) (fa "nkHolder" (EVar "None"))))))) (EApp (EMethodRef "toList") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whyNotKey") (EVar "stdlib")) (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest"))) (EVar "rootDir")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot"))) (EFieldAccess (EVar "l") "dlName")) (EListLit)))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "notKeyIn" (PWild PWild PWild PWild) (EListLit))
(DTypeSig false "keyHolder" (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyFun (TyCon "DepLine") (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyCon "KeyHolder"))))))
(DFunDef false "keyHolder" ((PVar "errs") (PVar "l") (PVar "held")) (EIf (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "held") "dlRoot")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot"))) (EApp (EVar "HeldSame") (EVar "held")) (EIf (EApp (EApp (EDictApp "any") (EApp (EVar "isKeyFaultAt") (EVar "held"))) (EVar "errs")) (EApp (EApp (EVar "optionOr") (EApp (EVar "HeldFaulted") (EVar "held"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "HeldRing") (EVar "held"))) (EApp (EApp (EVar "keyRing") (EVar "errs")) (EVar "l")))) (EIf (EApp (EVar "isNone") (EApp (EVar "readPackageName") (EFieldAccess (EVar "held") "dlRoot"))) (EApp (EVar "HeldUnnamed") (EVar "held")) (EIf (EVar "otherwise") (EApp (EVar "HeldOther") (EVar "held")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "isKeyFaultAt" (TyFun (TyCon "DepLine") (TyFun (TyCon "PackageError") (TyCon "Bool"))))
(DFunDef false "isKeyFaultAt" ((PVar "held") (PCon "KeyNotName" (PVar "l") PWild)) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "l") "dlManifest") (EFieldAccess (EVar "held") "dlManifest")) (EBinOp "==" (EFieldAccess (EVar "l") "dlLine") (EFieldAccess (EVar "held") "dlLine"))))
(DFunDef false "isKeyFaultAt" (PWild PWild) (EVar "False"))
(DTypeSig false "keyRing" (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyFun (TyCon "DepLine") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "String")))))))
(DFunDef false "keyRing" ((PVar "errs") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "seen") (PVar "cur") (PVar "fuel")) (EMatch (EApp (EApp (EDictApp "find") (EApp (EVar "isKeyFaultAt") (EVar "cur"))) (EVar "errs")) (arm (PCon "Some" (PCon "KeyNotName" PWild (PVar "need"))) () (EBlock (DoLet false false (PVar "seen2") (EBinOp "++" (EVar "seen") (EListLit (ETuple (EVar "cur") (EVar "need"))))) (DoExpr (EMatch (EApp (EApp (EDictApp "find") (EApp (EApp (EVar "keyFaultDeclaring") (EVar "cur")) (EVar "need"))) (EVar "errs")) (arm (PCon "Some" (PCon "KeyNotName" (PVar "next") PWild)) () (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "next") "dlManifest") (EFieldAccess (EVar "start") "dlManifest")) (EBinOp "==" (EFieldAccess (EVar "next") "dlLine") (EFieldAccess (EVar "start") "dlLine"))) (EApp (EVar "Some") (EVar "seen2")) (EIf (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EApp (EVar "go") (EVar "seen2")) (EVar "next")) (EBinOp "-" (EVar "fuel") (ELit (LInt 1))))))) (arm PWild () (EVar "None")))))) (arm PWild () (EVar "None")))))) (EApp (EApp (EApp (EVar "go") (EListLit)) (EVar "start")) (EApp (EMethodRef "length") (EVar "errs")))))
(DTypeSig false "keyFaultDeclaring" (TyFun (TyCon "DepLine") (TyFun (TyCon "String") (TyFun (TyCon "PackageError") (TyCon "Bool")))))
(DFunDef false "keyFaultDeclaring" ((PVar "l") (PVar "key") (PCon "KeyNotName" (PVar "at") PWild)) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "at") "dlManifest") (EFieldAccess (EVar "l") "dlManifest")) (EBinOp "==" (EFieldAccess (EVar "at") "dlName") (EVar "key"))))
(DFunDef false "keyFaultDeclaring" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "citedManifests" (TyFun (TyCon "PackageError") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "citedManifests" ((PVar "err")) (EBlock (DoLet false false (PVar "atFaults") (EApp (EVar "faultManifests") (EVar "err"))) (DoExpr (EMatch (EVar "err") (arm (PCon "ShadowingName" PWild (PVar "what")) () (EMatch (EFieldAccess (EVar "what") "shOwner") (arm (PCon "RootPackage") () (EBinOp "++" (EVar "atFaults") (EListLit (EApp (EVar "shadowedManifest") (EFieldAccess (EVar "what") "shPath"))))) (arm PWild () (EVar "atFaults")))) (arm PWild () (EVar "atFaults"))))))
