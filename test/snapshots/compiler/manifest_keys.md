# META
source_lines=252
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/manifest_keys.mdk — the value of each key the compiler reads
-- from a `medaka.toml`, judged as its reader reads it.
--
-- One reader per key, over the lines `support/manifest.mdk` reads a manifest
-- into: `[package] name` and `medaka`, `site-root`, `[target] profile`, the
-- `[foreign-libraries]` lines, `allow-internal` and `[lint] internal`.  Each
-- returns the key's value or the fault of its line.  The first occurrence of a
-- key decides, and a line the reader refused is no value of its key: the
-- package graph faults that line itself.  A boolean key takes `true` or
-- `false` and nothing else; a string key holding a value of another type, or a
-- path or name holding a control character, is a fault.
--
-- The package graph judges the entry project's manifest with `rootKeyFaults`
-- and every other package's with `packageKeyFaults`, so the fault of a key is
-- reported on every verb that loads the project.  `[package] medaka`,
-- `site-root`, `[target]`, `allow-internal` and `[lint] internal` are read from
-- the entry project's manifest only.

import list.{errs, sortOn}
import support.manifest.{
  ManifestLine(..),
  codePointText,
  controlCharText,
  controlIn,
  controlNameText,
  holdsNames,
  keyValueLine,
  linesOfKey,
  notAString,
  targetLine,
  targetProfile,
}
import toml.{TomlValue(..), keySegments}
import types.target_profile.{TargetProfile, selectProfile}
import driver.version.{medakaVersion}

-- The fault of a key: the line it is at, none when the fault has no line, and
-- the reason.
public export data KeyFault = KeyFault {
  kfLine : Option Int,
  kfReason : String,
} deriving (Eq, Debug)

-- One `[foreign-libraries]` line: the library, its value and its number.
public export data Declared = Declared {
  dcName : String,
  dcValue : String,
  dcLine : Int,
} deriving (Eq, Debug)

-- [fault] as a message about the manifest [manifest], at its line when it has
-- one.
export
keyFaultText : String -> KeyFault -> String
keyFaultText manifest fault = match fault.kfLine
  Some n => "\{manifest}:\{intToString n}: \{fault.kfReason}"
  None => "\{manifest}: \{fault.kfReason}"

-- ── the judges ──────────────────────────────────────────────────────────────

-- The faults of the keys the compiler reads in the entry project's manifest
-- [ls], in line order.
export
rootKeyFaults : List ManifestLine -> List KeyFault
rootKeyFaults ls =
  inLineOrder
    (packageKeyFaults ls
      ++ faultOf (requiredCompilerOf ls)
      ++ faultOf (siteRootOf ls)
      ++ faultOf (targetOf ls)
      ++ faultOf (allowsInternalOf ls)
      ++ faultOf (lintInternalOf ls))

-- The faults of the keys the compiler reads in every package's manifest [ls],
-- in line order.
export
packageKeyFaults : List ManifestLine -> List KeyFault
packageKeyFaults ls =
  inLineOrder (faultOf (packageNameOf ls) ++ errs (librariesDeclared ls))

faultOf : Result KeyFault a -> List KeyFault
faultOf (Err fault) = [fault]
faultOf (Ok _) = []

-- [faults] by line, a fault with no line first; one line's in the order given.
inLineOrder : List KeyFault -> List KeyFault
inLineOrder faults = sortOn (f => optionOr 0 f.kfLine) faults

-- ── the readers ─────────────────────────────────────────────────────────────

-- The line number and value of the first line of [key] in a section
-- [inSection] holds; none when there is none or the reader refused it.
firstValue : (String -> Bool) ->
  String ->
  List ManifestLine ->
  Option (Int, TomlValue)
firstValue inSection key ls = match linesOfKey inSection key ls
  (KeyLine n _ _ v _) :: _ => Some (n, v)
  _ => None

faultAt : Int -> String -> KeyFault
faultAt n why = KeyFault { kfLine = Some n, kfReason = why }

-- The string [value] of the key [key] at line [n], or the fault of a control
-- character in it.
pathValue : Int -> String -> String -> Result KeyFault String
pathValue n key value = match controlIn value
  Some code => Err (faultAt n (controlCharText key code))
  None => Ok value

-- Every section whose keys are settings: not `[dependencies]` or
-- `[foreign-libraries]`, whose keys are names (`holdsNames`).
outsideNames : String -> Bool
outsideNames section = not (holdsNames section)

-- The `name` of the `[package]` section, if it states one.
export
packageNameOf : List ManifestLine -> Result KeyFault (Option String)
packageNameOf ls = match firstValue (== "package") "name" ls
  Some (_, TString name) => Ok (Some name)
  Some (n, _) =>
    Err
      (faultAt
        n
        (notAString "name" "the package's name, such as `name = \"app\"`"))
  None => Ok None

-- The compiler release the `[package]` section's `medaka` key names, if it
-- names one.  A project that names one is built and tested with exactly that
-- release, so a release other than this compiler's own is a fault, and so is a
-- value that is not a string.
export
requiredCompilerOf : List ManifestLine -> Result KeyFault (Option String)
requiredCompilerOf ls = match firstValue (== "package") "medaka" ls
  Some (_, TString wanted) if wanted == medakaVersion => Ok (Some wanted)
  Some (n, TString wanted) => Err (faultAt n (otherReleaseText wanted))
  Some (n, _) =>
    Err
      (faultAt
        n
        (notAString
          "medaka"
          "the compiler release the project is built with, such as `medaka = \"\{medakaVersion}\"`"))
  None => Ok None

-- The fault of a project that asks for the compiler release [wanted].
otherReleaseText : String -> String
otherReleaseText wanted =
  "the project is built with medaka \{wanted} (`medaka = \"\{wanted}\"`), and this is medaka \{medakaVersion}: run it with medaka \{wanted}, or set `medaka = \"\{medakaVersion}\"` once the project passes its tests with this release"

-- The directory `site-root` names, if the manifest names one, read in every
-- section but those whose keys are names.  A value that is not a string, or holds a
-- control character (`controlIn`), is a fault.
export
siteRootOf : List ManifestLine -> Result KeyFault (Option String)
siteRootOf ls = match firstValue outsideNames "site-root" ls
  Some (n, TString dir) => map Some (pathValue n "site-root" dir)
  Some (n, _) =>
    Err
      (faultAt
        n
        (notAString "site-root" "a directory, such as `site-root = \"..\"`"))
  None => Ok None

-- The profile `[target]` selects, none when the manifest states no `[target]`
-- key.  A `[target]` that names no profile the table knows is a fault at its
-- line (`targetLine`).
export
targetOf : List ManifestLine -> Result KeyFault (Option TargetProfile)
targetOf ls =
  let read = do
    profile <- targetProfile ls
    named <- nameWithoutControl profile
    selectProfile None named
  mapErr (why => KeyFault { kfLine = targetLine ls, kfReason = why }) read

-- A profile is a name, and `unknown target` would print one holding a newline
-- as a line of its own.
nameWithoutControl : Option String -> Result String (Option String)
nameWithoutControl None = Ok None
nameWithoutControl (Some name) = match controlIn name
  Some code =>
    Err
      "`profile` holds a control character (\{codePointText code}), which a name cannot hold; write the profile name without the escape"
  None => Ok (Some name)

-- Whether the manifest grants `allow-internal`, read in every section but
-- those whose keys are names.  Only the boolean `true` grants it, `false` declines, and
-- any other value is a fault.
export
allowsInternalOf : List ManifestLine -> Result KeyFault Bool
allowsInternalOf ls =
  booleanKey "allow-internal" (firstValue outsideNames "allow-internal" ls)

-- Whether the manifest switches on the linter's internal-scope rules, read as
-- `allow-internal` is but in `[lint]` only: `internal` is too common a word to
-- claim in every section.
export
lintInternalOf : List ManifestLine -> Result KeyFault Bool
lintInternalOf ls = booleanKey "internal" (firstValue (== "lint") "internal" ls)

-- A boolean key's value, false when it is not stated.
booleanKey : String -> Option (Int, TomlValue) -> Result KeyFault Bool
booleanKey _ None = Ok False
booleanKey _ (Some (_, TBool b)) = Ok b
booleanKey key (Some (n, _)) =
  Err
    (faultAt
      n
      "`\{key}` is not a boolean; write `true` or `false`, such as `\{key} = true`")

-- The `[foreign-libraries]` lines of a manifest, or the fault of the first
-- that cannot be read: a name or a value that holds a control character, or a
-- value that is not a string.  The name is an argument of the linker and the
-- value names a directory, and nothing else can stand for either.
export
foreignLibrariesOf : List ManifestLine -> Result KeyFault (List Declared)
foreignLibrariesOf ls = sequence (librariesDeclared ls)

-- Each `[foreign-libraries]` line of [ls], read or faulted, in order.
librariesDeclared : List ManifestLine -> List (Result KeyFault Declared)
librariesDeclared [] = []
librariesDeclared ((KeyLine n "foreign-libraries" k v _) :: rest) =
  declaredAs n k v :: librariesDeclared rest
librariesDeclared (_ :: rest) = librariesDeclared rest

-- The library line [n] declares: the name is judged before the value, since
-- the value's fault prints the name.
declaredAs : Int -> String -> TomlValue -> Result KeyFault Declared
declaredAs n written v =
  -- A key that holds a `.` arrives in its quotes (`toml.keySegments`).
  let k = match keySegments written
    [name] => name
    _ => written
  match (controlIn k, v)
    (Some code, _) => Err (faultAt n (controlNameText k code))
    (None, _) if isSome (stringIndexOf "/" k) =>
      Err
        (faultAt
          n
          "the library name `\{k}` holds a `/`: a name is what the linker searches for, and the directory that holds the library is the value")
    (None, TString dir) =>
      map
        (path => Declared { dcName = k, dcValue = path, dcLine = n })
        (pathValue n k dir)
    (None, _) =>
      Err
        (faultAt
          n
          (notAString
            k
            "a search directory, such as `\{keyValueLine k "vendor/lib"}`, or `\"\"` for none"))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "errs" false) (mem "sortOn" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "ManifestLine" true) (mem "codePointText" false) (mem "controlCharText" false) (mem "controlIn" false) (mem "controlNameText" false) (mem "holdsNames" false) (mem "keyValueLine" false) (mem "linesOfKey" false) (mem "notAString" false) (mem "targetLine" false) (mem "targetProfile" false))))
(DUse false (UseGroup ("toml") ((mem "TomlValue" true) (mem "keySegments" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false) (mem "selectProfile" false))))
(DUse false (UseGroup ("driver" "version") ((mem "medakaVersion" false))))
(DData Public "KeyFault" () ((variant "KeyFault" (ConNamed (field "kfLine" (TyApp (TyCon "Option") (TyCon "Int"))) (field "kfReason" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "KeyFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "KeyFault" ((rf "kfLine" (PVar "$der$a0")) (rf "kfReason" (PVar "$der$a1"))) false) (PRec "KeyFault" ((rf "kfLine" (PVar "$der$b0")) (rf "kfReason" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "KeyFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "KeyFault" ((rf "kfLine" (PVar "$der$a0")) (rf "kfReason" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "KeyFault {")) (ELit (LString " kfLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", kfReason = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DData Public "Declared" () ((variant "Declared" (ConNamed (field "dcName" (TyCon "String")) (field "dcValue" (TyCon "String")) (field "dcLine" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Declared")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Declared" ((rf "dcName" (PVar "$der$a0")) (rf "dcValue" (PVar "$der$a1")) (rf "dcLine" (PVar "$der$a2"))) false) (PRec "Declared" ((rf "dcName" (PVar "$der$b0")) (rf "dcValue" (PVar "$der$b1")) (rf "dcLine" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Declared")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Declared" ((rf "dcName" (PVar "$der$a0")) (rf "dcValue" (PVar "$der$a1")) (rf "dcLine" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Declared {")) (ELit (LString " dcName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", dcValue = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", dcLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "keyFaultText" (TyFun (TyCon "String") (TyFun (TyCon "KeyFault") (TyCon "String"))))
(DFunDef false "keyFaultText" ((PVar "manifest") (PVar "fault")) (EMatch (EFieldAccess (EVar "fault") "kfLine") (arm (PCon "Some" (PVar "n")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "kfReason"))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "kfReason"))) (ELit (LString ""))))))
(DTypeSig true "rootKeyFaults" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "List") (TyCon "KeyFault"))))
(DFunDef false "rootKeyFaults" ((PVar "ls")) (EApp (EVar "inLineOrder") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "packageKeyFaults") (EVar "ls")) (EApp (EVar "faultOf") (EApp (EVar "requiredCompilerOf") (EVar "ls")))) (EApp (EVar "faultOf") (EApp (EVar "siteRootOf") (EVar "ls")))) (EApp (EVar "faultOf") (EApp (EVar "targetOf") (EVar "ls")))) (EApp (EVar "faultOf") (EApp (EVar "allowsInternalOf") (EVar "ls")))) (EApp (EVar "faultOf") (EApp (EVar "lintInternalOf") (EVar "ls"))))))
(DTypeSig true "packageKeyFaults" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "List") (TyCon "KeyFault"))))
(DFunDef false "packageKeyFaults" ((PVar "ls")) (EApp (EVar "inLineOrder") (EBinOp "++" (EApp (EVar "faultOf") (EApp (EVar "packageNameOf") (EVar "ls"))) (EApp (EVar "errs") (EApp (EVar "librariesDeclared") (EVar "ls"))))))
(DTypeSig false "faultOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyVar "a")) (TyApp (TyCon "List") (TyCon "KeyFault"))))
(DFunDef false "faultOf" ((PCon "Err" (PVar "fault"))) (EListLit (EVar "fault")))
(DFunDef false "faultOf" ((PCon "Ok" PWild)) (EListLit))
(DTypeSig false "inLineOrder" (TyFun (TyApp (TyCon "List") (TyCon "KeyFault")) (TyApp (TyCon "List") (TyCon "KeyFault"))))
(DFunDef false "inLineOrder" ((PVar "faults")) (EApp (EApp (EVar "sortOn") (ELam ((PVar "f")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EFieldAccess (EVar "f") "kfLine")))) (EVar "faults")))
(DTypeSig false "firstValue" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "TomlValue")))))))
(DFunDef false "firstValue" ((PVar "inSection") (PVar "key") (PVar "ls")) (EMatch (EApp (EApp (EApp (EVar "linesOfKey") (EVar "inSection")) (EVar "key")) (EVar "ls")) (arm (PCons (PCon "KeyLine" (PVar "n") PWild PWild (PVar "v") PWild) PWild) () (EApp (EVar "Some") (ETuple (EVar "n") (EVar "v")))) (arm PWild () (EVar "None"))))
(DTypeSig false "faultAt" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "KeyFault"))))
(DFunDef false "faultAt" ((PVar "n") (PVar "why")) (ERecordCreate "KeyFault" ((fa "kfLine" (EApp (EVar "Some") (EVar "n"))) (fa "kfReason" (EVar "why")))))
(DTypeSig false "pathValue" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyCon "String"))))))
(DFunDef false "pathValue" ((PVar "n") (PVar "key") (PVar "value")) (EMatch (EApp (EVar "controlIn") (EVar "value")) (arm (PCon "Some" (PVar "code")) () (EApp (EVar "Err") (EApp (EApp (EVar "faultAt") (EVar "n")) (EApp (EApp (EVar "controlCharText") (EVar "key")) (EVar "code"))))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "value")))))
(DTypeSig false "outsideNames" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "outsideNames" ((PVar "section")) (EApp (EVar "not") (EApp (EVar "holdsNames") (EVar "section"))))
(DTypeSig true "packageNameOf" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "packageNameOf" ((PVar "ls")) (EMatch (EApp (EApp (EApp (EVar "firstValue") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "package"))))) (ELit (LString "name"))) (EVar "ls")) (arm (PCon "Some" (PTuple PWild (PCon "TString" (PVar "name")))) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "name")))) (arm (PCon "Some" (PTuple (PVar "n") PWild)) () (EApp (EVar "Err") (EApp (EApp (EVar "faultAt") (EVar "n")) (EApp (EApp (EVar "notAString") (ELit (LString "name"))) (ELit (LString "the package's name, such as `name = \"app\"`")))))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None")))))
(DTypeSig true "requiredCompilerOf" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "requiredCompilerOf" ((PVar "ls")) (EMatch (EApp (EApp (EApp (EVar "firstValue") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "package"))))) (ELit (LString "medaka"))) (EVar "ls")) (arm (PCon "Some" (PTuple PWild (PCon "TString" (PVar "wanted")))) ((GBool (EBinOp "==" (EVar "wanted") (EVar "medakaVersion")))) (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "wanted")))) (arm (PCon "Some" (PTuple (PVar "n") (PCon "TString" (PVar "wanted")))) () (EApp (EVar "Err") (EApp (EApp (EVar "faultAt") (EVar "n")) (EApp (EVar "otherReleaseText") (EVar "wanted"))))) (arm (PCon "Some" (PTuple (PVar "n") PWild)) () (EApp (EVar "Err") (EApp (EApp (EVar "faultAt") (EVar "n")) (EApp (EApp (EVar "notAString") (ELit (LString "medaka"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the compiler release the project is built with, such as `medaka = \"")) (EApp (EVar "$core.display") (EVar "medakaVersion"))) (ELit (LString "\"`"))))))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None")))))
(DTypeSig false "otherReleaseText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "otherReleaseText" ((PVar "wanted")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the project is built with medaka ")) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString " (`medaka = \""))) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString "\"`), and this is medaka "))) (EApp (EVar "$core.display") (EVar "medakaVersion"))) (ELit (LString ": run it with medaka "))) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString ", or set `medaka = \""))) (EApp (EVar "$core.display") (EVar "medakaVersion"))) (ELit (LString "\"` once the project passes its tests with this release"))))
(DTypeSig true "siteRootOf" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "siteRootOf" ((PVar "ls")) (EMatch (EApp (EApp (EApp (EVar "firstValue") (EVar "outsideNames")) (ELit (LString "site-root"))) (EVar "ls")) (arm (PCon "Some" (PTuple (PVar "n") (PCon "TString" (PVar "dir")))) () (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EApp (EApp (EVar "pathValue") (EVar "n")) (ELit (LString "site-root"))) (EVar "dir")))) (arm (PCon "Some" (PTuple (PVar "n") PWild)) () (EApp (EVar "Err") (EApp (EApp (EVar "faultAt") (EVar "n")) (EApp (EApp (EVar "notAString") (ELit (LString "site-root"))) (ELit (LString "a directory, such as `site-root = \"..\"`")))))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None")))))
(DTypeSig true "targetOf" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyApp (TyCon "Option") (TyCon "TargetProfile")))))
(DFunDef false "targetOf" ((PVar "ls")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "targetProfile") (EVar "ls"))) (ELam ((PVar "profile")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "nameWithoutControl") (EVar "profile"))) (ELam ((PVar "named")) (EApp (EApp (EVar "selectProfile") (EVar "None")) (EVar "named"))))))) (DoExpr (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (ERecordCreate "KeyFault" ((fa "kfLine" (EApp (EVar "targetLine") (EVar "ls"))) (fa "kfReason" (EVar "why")))))) (EVar "read")))))
(DTypeSig false "nameWithoutControl" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nameWithoutControl" ((PCon "None")) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "nameWithoutControl" ((PCon "Some" (PVar "name"))) (EMatch (EApp (EVar "controlIn") (EVar "name")) (arm (PCon "Some" (PVar "code")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`profile` holds a control character (")) (EApp (EVar "$core.display") (EApp (EVar "codePointText") (EVar "code")))) (ELit (LString "), which a name cannot hold; write the profile name without the escape"))))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "name"))))))
(DTypeSig true "allowsInternalOf" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyCon "Bool"))))
(DFunDef false "allowsInternalOf" ((PVar "ls")) (EApp (EApp (EVar "booleanKey") (ELit (LString "allow-internal"))) (EApp (EApp (EApp (EVar "firstValue") (EVar "outsideNames")) (ELit (LString "allow-internal"))) (EVar "ls"))))
(DTypeSig true "lintInternalOf" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyCon "Bool"))))
(DFunDef false "lintInternalOf" ((PVar "ls")) (EApp (EApp (EVar "booleanKey") (ELit (LString "internal"))) (EApp (EApp (EApp (EVar "firstValue") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "lint"))))) (ELit (LString "internal"))) (EVar "ls"))))
(DTypeSig false "booleanKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "TomlValue"))) (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyCon "Bool")))))
(DFunDef false "booleanKey" (PWild (PCon "None")) (EApp (EVar "Ok") (EVar "False")))
(DFunDef false "booleanKey" (PWild (PCon "Some" (PTuple PWild (PCon "TBool" (PVar "b"))))) (EApp (EVar "Ok") (EVar "b")))
(DFunDef false "booleanKey" ((PVar "key") (PCon "Some" (PTuple (PVar "n") PWild))) (EApp (EVar "Err") (EApp (EApp (EVar "faultAt") (EVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` is not a boolean; write `true` or `false`, such as `"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " = true`"))))))
(DTypeSig true "foreignLibrariesOf" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyApp (TyCon "List") (TyCon "Declared")))))
(DFunDef false "foreignLibrariesOf" ((PVar "ls")) (EApp (EVar "sequence") (EApp (EVar "librariesDeclared") (EVar "ls"))))
(DTypeSig false "librariesDeclared" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyCon "Declared")))))
(DFunDef false "librariesDeclared" ((PList)) (EListLit))
(DFunDef false "librariesDeclared" ((PCons (PCon "KeyLine" (PVar "n") (PLit (LString "foreign-libraries")) (PVar "k") (PVar "v") PWild) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "declaredAs") (EVar "n")) (EVar "k")) (EVar "v")) (EApp (EVar "librariesDeclared") (EVar "rest"))))
(DFunDef false "librariesDeclared" ((PCons PWild (PVar "rest"))) (EApp (EVar "librariesDeclared") (EVar "rest")))
(DTypeSig false "declaredAs" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "TomlValue") (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyCon "Declared"))))))
(DFunDef false "declaredAs" ((PVar "n") (PVar "written") (PVar "v")) (EBlock (DoLet false false (PVar "k") (EMatch (EApp (EVar "keySegments") (EVar "written")) (arm (PList (PVar "name")) () (EVar "name")) (arm PWild () (EVar "written")))) (DoExpr (EMatch (ETuple (EApp (EVar "controlIn") (EVar "k")) (EVar "v")) (arm (PTuple (PCon "Some" (PVar "code")) PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "faultAt") (EVar "n")) (EApp (EApp (EVar "controlNameText") (EVar "k")) (EVar "code"))))) (arm (PTuple (PCon "None") PWild) ((GBool (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "/"))) (EVar "k"))))) (EApp (EVar "Err") (EApp (EApp (EVar "faultAt") (EVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "the library name `")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "` holds a `/`: a name is what the linker searches for, and the directory that holds the library is the value")))))) (arm (PTuple (PCon "None") (PCon "TString" (PVar "dir"))) () (EApp (EApp (EVar "map") (ELam ((PVar "path")) (ERecordCreate "Declared" ((fa "dcName" (EVar "k")) (fa "dcValue" (EVar "path")) (fa "dcLine" (EVar "n")))))) (EApp (EApp (EApp (EVar "pathValue") (EVar "n")) (EVar "k")) (EVar "dir")))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "faultAt") (EVar "n")) (EApp (EApp (EVar "notAString") (EVar "k")) (EBinOp "++" (EBinOp "++" (ELit (LString "a search directory, such as `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "k")) (ELit (LString "vendor/lib"))))) (ELit (LString "`, or `\"\"` for none")))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "errs" false) (mem "sortOn" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "ManifestLine" true) (mem "codePointText" false) (mem "controlCharText" false) (mem "controlIn" false) (mem "controlNameText" false) (mem "holdsNames" false) (mem "keyValueLine" false) (mem "linesOfKey" false) (mem "notAString" false) (mem "targetLine" false) (mem "targetProfile" false))))
(DUse false (UseGroup ("toml") ((mem "TomlValue" true) (mem "keySegments" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false) (mem "selectProfile" false))))
(DUse false (UseGroup ("driver" "version") ((mem "medakaVersion" false))))
(DData Public "KeyFault" () ((variant "KeyFault" (ConNamed (field "kfLine" (TyApp (TyCon "Option") (TyCon "Int"))) (field "kfReason" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "KeyFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "KeyFault" ((rf "kfLine" (PVar "$der$a0")) (rf "kfReason" (PVar "$der$a1"))) false) (PRec "KeyFault" ((rf "kfLine" (PVar "$der$b0")) (rf "kfReason" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "KeyFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "KeyFault" ((rf "kfLine" (PVar "$der$a0")) (rf "kfReason" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "KeyFault {")) (ELit (LString " kfLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", kfReason = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DData Public "Declared" () ((variant "Declared" (ConNamed (field "dcName" (TyCon "String")) (field "dcValue" (TyCon "String")) (field "dcLine" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Declared")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Declared" ((rf "dcName" (PVar "$der$a0")) (rf "dcValue" (PVar "$der$a1")) (rf "dcLine" (PVar "$der$a2"))) false) (PRec "Declared" ((rf "dcName" (PVar "$der$b0")) (rf "dcValue" (PVar "$der$b1")) (rf "dcLine" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Declared")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Declared" ((rf "dcName" (PVar "$der$a0")) (rf "dcValue" (PVar "$der$a1")) (rf "dcLine" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Declared {")) (ELit (LString " dcName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", dcValue = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", dcLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "keyFaultText" (TyFun (TyCon "String") (TyFun (TyCon "KeyFault") (TyCon "String"))))
(DFunDef false "keyFaultText" ((PVar "manifest") (PVar "fault")) (EMatch (EFieldAccess (EVar "fault") "kfLine") (arm (PCon "Some" (PVar "n")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "kfReason"))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "kfReason"))) (ELit (LString ""))))))
(DTypeSig true "rootKeyFaults" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "List") (TyCon "KeyFault"))))
(DFunDef false "rootKeyFaults" ((PVar "ls")) (EApp (EVar "inLineOrder") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "packageKeyFaults") (EVar "ls")) (EApp (EVar "faultOf") (EApp (EVar "requiredCompilerOf") (EVar "ls")))) (EApp (EVar "faultOf") (EApp (EVar "siteRootOf") (EVar "ls")))) (EApp (EVar "faultOf") (EApp (EVar "targetOf") (EVar "ls")))) (EApp (EVar "faultOf") (EApp (EVar "allowsInternalOf") (EVar "ls")))) (EApp (EVar "faultOf") (EApp (EVar "lintInternalOf") (EVar "ls"))))))
(DTypeSig true "packageKeyFaults" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "List") (TyCon "KeyFault"))))
(DFunDef false "packageKeyFaults" ((PVar "ls")) (EApp (EVar "inLineOrder") (EBinOp "++" (EApp (EVar "faultOf") (EApp (EVar "packageNameOf") (EVar "ls"))) (EApp (EVar "errs") (EApp (EVar "librariesDeclared") (EVar "ls"))))))
(DTypeSig false "faultOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyVar "a")) (TyApp (TyCon "List") (TyCon "KeyFault"))))
(DFunDef false "faultOf" ((PCon "Err" (PVar "fault"))) (EListLit (EVar "fault")))
(DFunDef false "faultOf" ((PCon "Ok" PWild)) (EListLit))
(DTypeSig false "inLineOrder" (TyFun (TyApp (TyCon "List") (TyCon "KeyFault")) (TyApp (TyCon "List") (TyCon "KeyFault"))))
(DFunDef false "inLineOrder" ((PVar "faults")) (EApp (EApp (EVar "sortOn") (ELam ((PVar "f")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EFieldAccess (EVar "f") "kfLine")))) (EVar "faults")))
(DTypeSig false "firstValue" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "TomlValue")))))))
(DFunDef false "firstValue" ((PVar "inSection") (PVar "key") (PVar "ls")) (EMatch (EApp (EApp (EApp (EVar "linesOfKey") (EVar "inSection")) (EVar "key")) (EVar "ls")) (arm (PCons (PCon "KeyLine" (PVar "n") PWild PWild (PVar "v") PWild) PWild) () (EApp (EVar "Some") (ETuple (EVar "n") (EVar "v")))) (arm PWild () (EVar "None"))))
(DTypeSig false "faultAt" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "KeyFault"))))
(DFunDef false "faultAt" ((PVar "n") (PVar "why")) (ERecordCreate "KeyFault" ((fa "kfLine" (EApp (EVar "Some") (EVar "n"))) (fa "kfReason" (EVar "why")))))
(DTypeSig false "pathValue" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyCon "String"))))))
(DFunDef false "pathValue" ((PVar "n") (PVar "key") (PVar "value")) (EMatch (EApp (EVar "controlIn") (EVar "value")) (arm (PCon "Some" (PVar "code")) () (EApp (EVar "Err") (EApp (EApp (EVar "faultAt") (EVar "n")) (EApp (EApp (EVar "controlCharText") (EVar "key")) (EVar "code"))))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "value")))))
(DTypeSig false "outsideNames" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "outsideNames" ((PVar "section")) (EApp (EVar "not") (EApp (EVar "holdsNames") (EVar "section"))))
(DTypeSig true "packageNameOf" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "packageNameOf" ((PVar "ls")) (EMatch (EApp (EApp (EApp (EVar "firstValue") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "package"))))) (ELit (LString "name"))) (EVar "ls")) (arm (PCon "Some" (PTuple PWild (PCon "TString" (PVar "name")))) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "name")))) (arm (PCon "Some" (PTuple (PVar "n") PWild)) () (EApp (EVar "Err") (EApp (EApp (EVar "faultAt") (EVar "n")) (EApp (EApp (EVar "notAString") (ELit (LString "name"))) (ELit (LString "the package's name, such as `name = \"app\"`")))))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None")))))
(DTypeSig true "requiredCompilerOf" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "requiredCompilerOf" ((PVar "ls")) (EMatch (EApp (EApp (EApp (EVar "firstValue") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "package"))))) (ELit (LString "medaka"))) (EVar "ls")) (arm (PCon "Some" (PTuple PWild (PCon "TString" (PVar "wanted")))) ((GBool (EBinOp "==" (EVar "wanted") (EVar "medakaVersion")))) (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "wanted")))) (arm (PCon "Some" (PTuple (PVar "n") (PCon "TString" (PVar "wanted")))) () (EApp (EVar "Err") (EApp (EApp (EVar "faultAt") (EVar "n")) (EApp (EVar "otherReleaseText") (EVar "wanted"))))) (arm (PCon "Some" (PTuple (PVar "n") PWild)) () (EApp (EVar "Err") (EApp (EApp (EVar "faultAt") (EVar "n")) (EApp (EApp (EVar "notAString") (ELit (LString "medaka"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the compiler release the project is built with, such as `medaka = \"")) (EApp (EVar "$core.display") (EVar "medakaVersion"))) (ELit (LString "\"`"))))))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None")))))
(DTypeSig false "otherReleaseText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "otherReleaseText" ((PVar "wanted")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the project is built with medaka ")) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString " (`medaka = \""))) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString "\"`), and this is medaka "))) (EApp (EVar "$core.display") (EVar "medakaVersion"))) (ELit (LString ": run it with medaka "))) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString ", or set `medaka = \""))) (EApp (EVar "$core.display") (EVar "medakaVersion"))) (ELit (LString "\"` once the project passes its tests with this release"))))
(DTypeSig true "siteRootOf" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "siteRootOf" ((PVar "ls")) (EMatch (EApp (EApp (EApp (EVar "firstValue") (EVar "outsideNames")) (ELit (LString "site-root"))) (EVar "ls")) (arm (PCon "Some" (PTuple (PVar "n") (PCon "TString" (PVar "dir")))) () (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EApp (EApp (EVar "pathValue") (EVar "n")) (ELit (LString "site-root"))) (EVar "dir")))) (arm (PCon "Some" (PTuple (PVar "n") PWild)) () (EApp (EVar "Err") (EApp (EApp (EVar "faultAt") (EVar "n")) (EApp (EApp (EVar "notAString") (ELit (LString "site-root"))) (ELit (LString "a directory, such as `site-root = \"..\"`")))))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None")))))
(DTypeSig true "targetOf" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyApp (TyCon "Option") (TyCon "TargetProfile")))))
(DFunDef false "targetOf" ((PVar "ls")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "targetProfile") (EVar "ls"))) (ELam ((PVar "profile")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "nameWithoutControl") (EVar "profile"))) (ELam ((PVar "named")) (EApp (EApp (EVar "selectProfile") (EVar "None")) (EVar "named"))))))) (DoExpr (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (ERecordCreate "KeyFault" ((fa "kfLine" (EApp (EVar "targetLine") (EVar "ls"))) (fa "kfReason" (EVar "why")))))) (EVar "read")))))
(DTypeSig false "nameWithoutControl" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nameWithoutControl" ((PCon "None")) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "nameWithoutControl" ((PCon "Some" (PVar "name"))) (EMatch (EApp (EVar "controlIn") (EVar "name")) (arm (PCon "Some" (PVar "code")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`profile` holds a control character (")) (EApp (EVar "$core.display") (EApp (EVar "codePointText") (EVar "code")))) (ELit (LString "), which a name cannot hold; write the profile name without the escape"))))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "name"))))))
(DTypeSig true "allowsInternalOf" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyCon "Bool"))))
(DFunDef false "allowsInternalOf" ((PVar "ls")) (EApp (EApp (EVar "booleanKey") (ELit (LString "allow-internal"))) (EApp (EApp (EApp (EVar "firstValue") (EVar "outsideNames")) (ELit (LString "allow-internal"))) (EVar "ls"))))
(DTypeSig true "lintInternalOf" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyCon "Bool"))))
(DFunDef false "lintInternalOf" ((PVar "ls")) (EApp (EApp (EVar "booleanKey") (ELit (LString "internal"))) (EApp (EApp (EApp (EVar "firstValue") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "lint"))))) (ELit (LString "internal"))) (EVar "ls"))))
(DTypeSig false "booleanKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "TomlValue"))) (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyCon "Bool")))))
(DFunDef false "booleanKey" (PWild (PCon "None")) (EApp (EVar "Ok") (EVar "False")))
(DFunDef false "booleanKey" (PWild (PCon "Some" (PTuple PWild (PCon "TBool" (PVar "b"))))) (EApp (EVar "Ok") (EVar "b")))
(DFunDef false "booleanKey" ((PVar "key") (PCon "Some" (PTuple (PVar "n") PWild))) (EApp (EVar "Err") (EApp (EApp (EVar "faultAt") (EVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` is not a boolean; write `true` or `false`, such as `"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " = true`"))))))
(DTypeSig true "foreignLibrariesOf" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyApp (TyCon "List") (TyCon "Declared")))))
(DFunDef false "foreignLibrariesOf" ((PVar "ls")) (EApp (EMethodRef "sequence") (EApp (EVar "librariesDeclared") (EVar "ls"))))
(DTypeSig false "librariesDeclared" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyCon "Declared")))))
(DFunDef false "librariesDeclared" ((PList)) (EListLit))
(DFunDef false "librariesDeclared" ((PCons (PCon "KeyLine" (PVar "n") (PLit (LString "foreign-libraries")) (PVar "k") (PVar "v") PWild) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "declaredAs") (EVar "n")) (EVar "k")) (EVar "v")) (EApp (EVar "librariesDeclared") (EVar "rest"))))
(DFunDef false "librariesDeclared" ((PCons PWild (PVar "rest"))) (EApp (EVar "librariesDeclared") (EVar "rest")))
(DTypeSig false "declaredAs" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "TomlValue") (TyApp (TyApp (TyCon "Result") (TyCon "KeyFault")) (TyCon "Declared"))))))
(DFunDef false "declaredAs" ((PVar "n") (PVar "written") (PVar "v")) (EBlock (DoLet false false (PVar "k") (EMatch (EApp (EVar "keySegments") (EVar "written")) (arm (PList (PVar "name")) () (EVar "name")) (arm PWild () (EVar "written")))) (DoExpr (EMatch (ETuple (EApp (EVar "controlIn") (EVar "k")) (EVar "v")) (arm (PTuple (PCon "Some" (PVar "code")) PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "faultAt") (EVar "n")) (EApp (EApp (EVar "controlNameText") (EVar "k")) (EVar "code"))))) (arm (PTuple (PCon "None") PWild) ((GBool (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "/"))) (EVar "k"))))) (EApp (EVar "Err") (EApp (EApp (EVar "faultAt") (EVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "the library name `")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "` holds a `/`: a name is what the linker searches for, and the directory that holds the library is the value")))))) (arm (PTuple (PCon "None") (PCon "TString" (PVar "dir"))) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (ERecordCreate "Declared" ((fa "dcName" (EVar "k")) (fa "dcValue" (EVar "path")) (fa "dcLine" (EVar "n")))))) (EApp (EApp (EApp (EVar "pathValue") (EVar "n")) (EVar "k")) (EVar "dir")))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "faultAt") (EVar "n")) (EApp (EApp (EVar "notAString") (EVar "k")) (EBinOp "++" (EBinOp "++" (ELit (LString "a search directory, such as `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "k")) (ELit (LString "vendor/lib"))))) (ELit (LString "`, or `\"\"` for none")))))))))))
