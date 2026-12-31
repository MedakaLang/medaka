# META
source_lines=146
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lint_settings.mdk — the settings file of a source tree,
-- `medaka-lint.toml`: which rules hold the files under it, and by which tables.
--
-- The nearest one at or above a file decides, whatever the working directory and
-- whatever `medaka.toml` lies between them.  A tree of several projects therefore
-- needs one file, and a directory that belongs to no project is held as well.
-- A tree without the file is linted as `medaka.toml` and the flags say.
--
-- A file that cannot be read as settings is a fault and never "no settings", as a
-- baseline that cannot answer is an error in `lint_baseline.mdk`.

import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup}
import support.path.{canonicalOrSelf, dirOf, hostTextAt}
import support.util.{joinWith}
import list.{lookup}
import string.{contains, startsWith, stripPrefix, stripSuffix}
import toml.{Toml(..), TomlValue(..), parse}
import tools.lint.{allRuleNames}
import tools.lint_baseline.{
  LintBaseline, LintExempt, baselineKeyOf, noExempt, readLintBaseline,
  readLintExempt
}

-- What one settings file says.  [lsRoot] is its directory, canonical, which the keys
-- of [lsBaseline] and [lsExempt] and the paths [lsOutside] are relative to.
public export data LintSettings = LintSettings {
  lsRoot : String,
  lsInternal : Bool,
  lsBaseline : Option LintBaseline,
  lsExempt : LintExempt,
  lsOutside : List String,
}

export
settingsFile : String
settingsFile = "medaka-lint.toml"

-- The settings that hold the file [target], if any does: those of the nearest
-- settings file at or above it, unless they leave its path outside.
export
settingsOf : String -> <IO> Result String (Option LintSettings)
settingsOf target =
  let path = canonicalOrSelf target
  map (found => andThen found (holding path)) (settingsAt (dirOf path))

-- The settings that would hold [target] if they did not leave its path outside.
export
settingsLeavingOut : String -> <IO> Option LintSettings
settingsLeavingOut target =
  let path = canonicalOrSelf target
  let nearest = resultOr None (settingsAt (dirOf path))
  if isNone (andThen nearest (holding path)) then nearest else None

holding : String -> LintSettings -> Option LintSettings
holding path settings =
  let key = settingsKey settings path
  if any (leavesOut key) settings.lsOutside then None else Some settings

-- Whether an `outside` entry covers the file [key]: a path covers itself and all below
-- it, and `dir/*` all below the directories in `dir`, but no file that is in `dir`.
export
leavesOut : String -> String -> Bool
leavesOut key entry = match stripSuffix "/*" entry
  Some dir => match stripPrefix "\{dir}/" key
    Some below => contains "/" below
    None => False
  None => key == entry || startsWith "\{entry}/" key

-- The key of a file, given its canonical path, in the tables of [settings].
export
settingsKey : LintSettings -> String -> String
settingsKey settings path = baselineKeyOf settings.lsRoot path

-- One answer per directory for the process, so that a run over many files reads
-- each settings file and its tables once.
settingsMemo : Ref (OrdMap (Result String (Option LintSettings)))
settingsMemo = Ref omEmpty

settingsAt : String -> <IO> Result String (Option LintSettings)
settingsAt dir = match omLookup dir !settingsMemo
  Some known => known
  None =>
    let found = findSettings dir
    settingsMemo := omInsert dir found !settingsMemo
    found

-- [dir] is canonical, or "" for the root of the filesystem.
findSettings : String -> <IO> Result String (Option LintSettings)
findSettings dir
  | fileExists "\{dir}/\{settingsFile}" = map Some (readSettings dir)
  | dir == "" || dir == "." = Ok None
  | otherwise = settingsAt (dirOf dir)

readSettings : String -> <IO> Result String LintSettings
readSettings root =
  let origin = "\{root}/\{settingsFile}"
  match readFile origin
    Err why => Err "cannot read `\{origin}`: \{hostTextAt origin why}"
    Ok src => do
      said <- mapErr (why => "\{origin}: \{why}") (parseSettings src)
      baseline <- traverse (f => readLintBaseline "\{root}/\{f}") said.baseline
      exempt <- option
        (Ok noExempt)
        (f => readLintExempt allRuleNames root "\{root}/\{f}")
        said.exempt
      Ok LintSettings {
        lsRoot = root,
        lsInternal = said.internal,
        lsBaseline = baseline,
        lsExempt = exempt,
        lsOutside = said.outside,
      }

-- The keys of a settings file as written.
data Said = Said {
  internal : Bool,
  baseline : Option String,
  exempt : Option String,
  outside : List String,
} deriving (Eq, Debug)

parseSettings : String -> Result String Said
parseSettings src =
  let nothing =
    Said { internal = False, baseline = None, exempt = None, outside = [] }
  match parse src
    Err why => Err "not valid TOML: \{why}"
    Ok (Toml entries) => foldThen sayKey nothing entries

sayKey : Said -> (String, TomlValue) -> Result String Said
sayKey said ("internal", TBool on) = Ok ({ said | internal = on })
sayKey said ("baseline", TString path) = Ok ({ said | baseline = Some path })
sayKey said ("exempt", TString path) = Ok ({ said | exempt = Some path })
sayKey said ("outside", TArray paths) = Ok ({ said | outside = paths })
sayKey _ (key, _) = match lookup key settingsKeys
  Some shape => Err "`\{key}` is not \{shape}"
  None =>
    Err "unknown key `\{key}` (known: \{joinWith ", " (map fst settingsKeys)})"

settingsKeys : List (String, String)
settingsKeys = [
  ("internal", "a boolean; write `true` or `false`"),
  ("baseline", "a path in quotes"),
  ("exempt", "a path in quotes"),
  ("outside", "a list of paths, such as `[\"test\"]`"),
]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false))))
(DUse false (UseGroup ("toml") ((mem "Toml" true) (mem "TomlValue" true) (mem "parse" false))))
(DUse false (UseGroup ("tools" "lint") ((mem "allRuleNames" false))))
(DUse false (UseGroup ("tools" "lint_baseline") ((mem "LintBaseline" false) (mem "LintExempt" false) (mem "baselineKeyOf" false) (mem "noExempt" false) (mem "readLintBaseline" false) (mem "readLintExempt" false))))
(DData Public "LintSettings" () ((variant "LintSettings" (ConNamed (field "lsRoot" (TyCon "String")) (field "lsInternal" (TyCon "Bool")) (field "lsBaseline" (TyApp (TyCon "Option") (TyCon "LintBaseline"))) (field "lsExempt" (TyCon "LintExempt")) (field "lsOutside" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "settingsFile" (TyCon "String"))
(DFunDef false "settingsFile" () (ELit (LString "medaka-lint.toml")))
(DTypeSig true "settingsOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "LintSettings"))))))
(DFunDef false "settingsOf" ((PVar "target")) (EBlock (DoLet false false (PVar "path") (EApp (EVar "canonicalOrSelf") (EVar "target"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "found")) (EApp (EApp (EVar "andThen") (EVar "found")) (EApp (EVar "holding") (EVar "path"))))) (EApp (EVar "settingsAt") (EApp (EVar "dirOf") (EVar "path")))))))
(DTypeSig true "settingsLeavingOut" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LintSettings")))))
(DFunDef false "settingsLeavingOut" ((PVar "target")) (EBlock (DoLet false false (PVar "path") (EApp (EVar "canonicalOrSelf") (EVar "target"))) (DoLet false false (PVar "nearest") (EApp (EApp (EVar "resultOr") (EVar "None")) (EApp (EVar "settingsAt") (EApp (EVar "dirOf") (EVar "path"))))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "andThen") (EVar "nearest")) (EApp (EVar "holding") (EVar "path")))) (EVar "nearest") (EVar "None")))))
(DTypeSig false "holding" (TyFun (TyCon "String") (TyFun (TyCon "LintSettings") (TyApp (TyCon "Option") (TyCon "LintSettings")))))
(DFunDef false "holding" ((PVar "path") (PVar "settings")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "settingsKey") (EVar "settings")) (EVar "path"))) (DoExpr (EIf (EApp (EApp (EVar "any") (EApp (EVar "leavesOut") (EVar "key"))) (EFieldAccess (EVar "settings") "lsOutside")) (EVar "None") (EApp (EVar "Some") (EVar "settings"))))))
(DTypeSig true "leavesOut" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "leavesOut" ((PVar "key") (PVar "entry")) (EMatch (EApp (EApp (EVar "stripSuffix") (ELit (LString "/*"))) (EVar "entry")) (arm (PCon "Some" (PVar "dir")) () (EMatch (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (EVar "key")) (arm (PCon "Some" (PVar "below")) () (EApp (EApp (EVar "contains") (ELit (LString "/"))) (EVar "below"))) (arm (PCon "None") () (EVar "False")))) (arm (PCon "None") () (EBinOp "||" (EBinOp "==" (EVar "key") (EVar "entry")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "/")))) (EVar "key"))))))
(DTypeSig true "settingsKey" (TyFun (TyCon "LintSettings") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "settingsKey" ((PVar "settings") (PVar "path")) (EApp (EApp (EVar "baselineKeyOf") (EFieldAccess (EVar "settings") "lsRoot")) (EVar "path")))
(DTypeSig false "settingsMemo" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "LintSettings"))))))
(DFunDef false "settingsMemo" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig false "settingsAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "LintSettings"))))))
(DFunDef false "settingsAt" ((PVar "dir")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "dir")) (EUnOp "!" (EVar "settingsMemo"))) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EVar "findSettings") (EVar "dir"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "settingsMemo")) (EApp (EApp (EApp (EVar "omInsert") (EVar "dir")) (EVar "found")) (EUnOp "!" (EVar "settingsMemo"))))) (DoExpr (EVar "found"))))))
(DTypeSig false "findSettings" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "LintSettings"))))))
(DFunDef false "findSettings" ((PVar "dir")) (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "settingsFile"))) (ELit (LString "")))) (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EVar "readSettings") (EVar "dir"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EBinOp "==" (EVar "dir") (ELit (LString ".")))) (EApp (EVar "Ok") (EVar "None")) (EIf (EVar "otherwise") (EApp (EVar "settingsAt") (EApp (EVar "dirOf") (EVar "dir"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "readSettings" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LintSettings")))))
(DFunDef false "readSettings" ((PVar "root")) (EBlock (DoLet false false (PVar "origin") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "settingsFile"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "origin")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read `")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "origin")) (EVar "why")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EApp (EVar "parseSettings") (EVar "src")))) (ELam ((PVar "said")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (ELam ((PVar "f")) (EApp (EVar "readLintBaseline") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "")))))) (EFieldAccess (EVar "said") "baseline"))) (ELam ((PVar "baseline")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "option") (EApp (EVar "Ok") (EVar "noExempt"))) (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "readLintExempt") (EVar "allRuleNames")) (EVar "root")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "")))))) (EFieldAccess (EVar "said") "exempt"))) (ELam ((PVar "exempt")) (EApp (EVar "Ok") (ERecordCreate "LintSettings" ((fa "lsRoot" (EVar "root")) (fa "lsInternal" (EFieldAccess (EVar "said") "internal")) (fa "lsBaseline" (EVar "baseline")) (fa "lsExempt" (EVar "exempt")) (fa "lsOutside" (EFieldAccess (EVar "said") "outside"))))))))))))))))
(DData Private "Said" () ((variant "Said" (ConNamed (field "internal" (TyCon "Bool")) (field "baseline" (TyApp (TyCon "Option") (TyCon "String"))) (field "exempt" (TyApp (TyCon "Option") (TyCon "String"))) (field "outside" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Said")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Said" ((rf "internal" (PVar "$der$a0")) (rf "baseline" (PVar "$der$a1")) (rf "exempt" (PVar "$der$a2")) (rf "outside" (PVar "$der$a3"))) false) (PRec "Said" ((rf "internal" (PVar "$der$b0")) (rf "baseline" (PVar "$der$b1")) (rf "exempt" (PVar "$der$b2")) (rf "outside" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "Said")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Said" ((rf "internal" (PVar "$der$a0")) (rf "baseline" (PVar "$der$a1")) (rf "exempt" (PVar "$der$a2")) (rf "outside" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Said {")) (ELit (LString " internal = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", baseline = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", exempt = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", outside = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DTypeSig false "parseSettings" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Said"))))
(DFunDef false "parseSettings" ((PVar "src")) (EBlock (DoLet false false (PVar "nothing") (ERecordCreate "Said" ((fa "internal" (EVar "False")) (fa "baseline" (EVar "None")) (fa "exempt" (EVar "None")) (fa "outside" (EListLit))))) (DoExpr (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "not valid TOML: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PCon "Toml" (PVar "entries"))) () (EApp (EApp (EApp (EVar "foldThen") (EVar "sayKey")) (EVar "nothing")) (EVar "entries")))))))
(DTypeSig false "sayKey" (TyFun (TyCon "Said") (TyFun (TyTuple (TyCon "String") (TyCon "TomlValue")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Said")))))
(DFunDef false "sayKey" ((PVar "said") (PTuple (PLit (LString "internal")) (PCon "TBool" (PVar "on")))) (EApp (EVar "Ok") (ERecordUpdate (EVar "said") ((fa "internal" (EVar "on"))))))
(DFunDef false "sayKey" ((PVar "said") (PTuple (PLit (LString "baseline")) (PCon "TString" (PVar "path")))) (EApp (EVar "Ok") (ERecordUpdate (EVar "said") ((fa "baseline" (EApp (EVar "Some") (EVar "path")))))))
(DFunDef false "sayKey" ((PVar "said") (PTuple (PLit (LString "exempt")) (PCon "TString" (PVar "path")))) (EApp (EVar "Ok") (ERecordUpdate (EVar "said") ((fa "exempt" (EApp (EVar "Some") (EVar "path")))))))
(DFunDef false "sayKey" ((PVar "said") (PTuple (PLit (LString "outside")) (PCon "TArray" (PVar "paths")))) (EApp (EVar "Ok") (ERecordUpdate (EVar "said") ((fa "outside" (EVar "paths"))))))
(DFunDef false "sayKey" (PWild (PTuple (PVar "key") PWild)) (EMatch (EApp (EApp (EVar "lookup") (EVar "key")) (EVar "settingsKeys")) (arm (PCon "Some" (PVar "shape")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` is not "))) (EApp (EVar "$core.display") (EVar "shape"))) (ELit (LString ""))))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown key `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` (known: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "settingsKeys"))))) (ELit (LString ")")))))))
(DTypeSig false "settingsKeys" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "settingsKeys" () (EListLit (ETuple (ELit (LString "internal")) (ELit (LString "a boolean; write `true` or `false`"))) (ETuple (ELit (LString "baseline")) (ELit (LString "a path in quotes"))) (ETuple (ELit (LString "exempt")) (ELit (LString "a path in quotes"))) (ETuple (ELit (LString "outside")) (ELit (LString "a list of paths, such as `[\"test\"]`")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false))))
(DUse false (UseGroup ("toml") ((mem "Toml" true) (mem "TomlValue" true) (mem "parse" false))))
(DUse false (UseGroup ("tools" "lint") ((mem "allRuleNames" false))))
(DUse false (UseGroup ("tools" "lint_baseline") ((mem "LintBaseline" false) (mem "LintExempt" false) (mem "baselineKeyOf" false) (mem "noExempt" false) (mem "readLintBaseline" false) (mem "readLintExempt" false))))
(DData Public "LintSettings" () ((variant "LintSettings" (ConNamed (field "lsRoot" (TyCon "String")) (field "lsInternal" (TyCon "Bool")) (field "lsBaseline" (TyApp (TyCon "Option") (TyCon "LintBaseline"))) (field "lsExempt" (TyCon "LintExempt")) (field "lsOutside" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "settingsFile" (TyCon "String"))
(DFunDef false "settingsFile" () (ELit (LString "medaka-lint.toml")))
(DTypeSig true "settingsOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "LintSettings"))))))
(DFunDef false "settingsOf" ((PVar "target")) (EBlock (DoLet false false (PVar "path") (EApp (EVar "canonicalOrSelf") (EVar "target"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "found")) (EApp (EApp (EMethodRef "andThen") (EVar "found")) (EApp (EVar "holding") (EVar "path"))))) (EApp (EVar "settingsAt") (EApp (EVar "dirOf") (EVar "path")))))))
(DTypeSig true "settingsLeavingOut" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LintSettings")))))
(DFunDef false "settingsLeavingOut" ((PVar "target")) (EBlock (DoLet false false (PVar "path") (EApp (EVar "canonicalOrSelf") (EVar "target"))) (DoLet false false (PVar "nearest") (EApp (EApp (EVar "resultOr") (EVar "None")) (EApp (EVar "settingsAt") (EApp (EVar "dirOf") (EVar "path"))))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EMethodRef "andThen") (EVar "nearest")) (EApp (EVar "holding") (EVar "path")))) (EVar "nearest") (EVar "None")))))
(DTypeSig false "holding" (TyFun (TyCon "String") (TyFun (TyCon "LintSettings") (TyApp (TyCon "Option") (TyCon "LintSettings")))))
(DFunDef false "holding" ((PVar "path") (PVar "settings")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "settingsKey") (EVar "settings")) (EVar "path"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EApp (EVar "leavesOut") (EVar "key"))) (EFieldAccess (EVar "settings") "lsOutside")) (EVar "None") (EApp (EVar "Some") (EVar "settings"))))))
(DTypeSig true "leavesOut" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "leavesOut" ((PVar "key") (PVar "entry")) (EMatch (EApp (EApp (EVar "stripSuffix") (ELit (LString "/*"))) (EVar "entry")) (arm (PCon "Some" (PVar "dir")) () (EMatch (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (EVar "key")) (arm (PCon "Some" (PVar "below")) () (EApp (EApp (EVar "contains") (ELit (LString "/"))) (EVar "below"))) (arm (PCon "None") () (EVar "False")))) (arm (PCon "None") () (EBinOp "||" (EBinOp "==" (EVar "key") (EVar "entry")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "/")))) (EVar "key"))))))
(DTypeSig true "settingsKey" (TyFun (TyCon "LintSettings") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "settingsKey" ((PVar "settings") (PVar "path")) (EApp (EApp (EVar "baselineKeyOf") (EFieldAccess (EVar "settings") "lsRoot")) (EVar "path")))
(DTypeSig false "settingsMemo" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "LintSettings"))))))
(DFunDef false "settingsMemo" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig false "settingsAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "LintSettings"))))))
(DFunDef false "settingsAt" ((PVar "dir")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "dir")) (EUnOp "!" (EVar "settingsMemo"))) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EVar "findSettings") (EVar "dir"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "settingsMemo")) (EApp (EApp (EApp (EVar "omInsert") (EVar "dir")) (EVar "found")) (EUnOp "!" (EVar "settingsMemo"))))) (DoExpr (EVar "found"))))))
(DTypeSig false "findSettings" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "LintSettings"))))))
(DFunDef false "findSettings" ((PVar "dir")) (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "settingsFile"))) (ELit (LString "")))) (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EVar "readSettings") (EVar "dir"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EBinOp "==" (EVar "dir") (ELit (LString ".")))) (EApp (EVar "Ok") (EVar "None")) (EIf (EVar "otherwise") (EApp (EVar "settingsAt") (EApp (EVar "dirOf") (EVar "dir"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "readSettings" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LintSettings")))))
(DFunDef false "readSettings" ((PVar "root")) (EBlock (DoLet false false (PVar "origin") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "settingsFile"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "origin")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read `")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "origin")) (EVar "why")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EApp (EVar "parseSettings") (EVar "src")))) (ELam ((PVar "said")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "f")) (EApp (EVar "readLintBaseline") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "")))))) (EFieldAccess (EVar "said") "baseline"))) (ELam ((PVar "baseline")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "option") (EApp (EVar "Ok") (EVar "noExempt"))) (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "readLintExempt") (EVar "allRuleNames")) (EVar "root")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "")))))) (EFieldAccess (EVar "said") "exempt"))) (ELam ((PVar "exempt")) (EApp (EVar "Ok") (ERecordCreate "LintSettings" ((fa "lsRoot" (EVar "root")) (fa "lsInternal" (EFieldAccess (EVar "said") "internal")) (fa "lsBaseline" (EVar "baseline")) (fa "lsExempt" (EVar "exempt")) (fa "lsOutside" (EFieldAccess (EVar "said") "outside"))))))))))))))))
(DData Private "Said" () ((variant "Said" (ConNamed (field "internal" (TyCon "Bool")) (field "baseline" (TyApp (TyCon "Option") (TyCon "String"))) (field "exempt" (TyApp (TyCon "Option") (TyCon "String"))) (field "outside" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Said")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Said" ((rf "internal" (PVar "$der$a0")) (rf "baseline" (PVar "$der$a1")) (rf "exempt" (PVar "$der$a2")) (rf "outside" (PVar "$der$a3"))) false) (PRec "Said" ((rf "internal" (PVar "$der$b0")) (rf "baseline" (PVar "$der$b1")) (rf "exempt" (PVar "$der$b2")) (rf "outside" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "Said")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Said" ((rf "internal" (PVar "$der$a0")) (rf "baseline" (PVar "$der$a1")) (rf "exempt" (PVar "$der$a2")) (rf "outside" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Said {")) (ELit (LString " internal = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", baseline = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", exempt = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", outside = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DTypeSig false "parseSettings" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Said"))))
(DFunDef false "parseSettings" ((PVar "src")) (EBlock (DoLet false false (PVar "nothing") (ERecordCreate "Said" ((fa "internal" (EVar "False")) (fa "baseline" (EVar "None")) (fa "exempt" (EVar "None")) (fa "outside" (EListLit))))) (DoExpr (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "not valid TOML: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PCon "Toml" (PVar "entries"))) () (EApp (EApp (EApp (EDictApp "foldThen") (EVar "sayKey")) (EVar "nothing")) (EVar "entries")))))))
(DTypeSig false "sayKey" (TyFun (TyCon "Said") (TyFun (TyTuple (TyCon "String") (TyCon "TomlValue")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Said")))))
(DFunDef false "sayKey" ((PVar "said") (PTuple (PLit (LString "internal")) (PCon "TBool" (PVar "on")))) (EApp (EVar "Ok") (ERecordUpdate (EVar "said") ((fa "internal" (EVar "on"))))))
(DFunDef false "sayKey" ((PVar "said") (PTuple (PLit (LString "baseline")) (PCon "TString" (PVar "path")))) (EApp (EVar "Ok") (ERecordUpdate (EVar "said") ((fa "baseline" (EApp (EVar "Some") (EVar "path")))))))
(DFunDef false "sayKey" ((PVar "said") (PTuple (PLit (LString "exempt")) (PCon "TString" (PVar "path")))) (EApp (EVar "Ok") (ERecordUpdate (EVar "said") ((fa "exempt" (EApp (EVar "Some") (EVar "path")))))))
(DFunDef false "sayKey" ((PVar "said") (PTuple (PLit (LString "outside")) (PCon "TArray" (PVar "paths")))) (EApp (EVar "Ok") (ERecordUpdate (EVar "said") ((fa "outside" (EVar "paths"))))))
(DFunDef false "sayKey" (PWild (PTuple (PVar "key") PWild)) (EMatch (EApp (EApp (EVar "lookup") (EVar "key")) (EVar "settingsKeys")) (arm (PCon "Some" (PVar "shape")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` is not "))) (EApp (EVar "$core.display") (EVar "shape"))) (ELit (LString ""))))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown key `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` (known: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "settingsKeys"))))) (ELit (LString ")")))))))
(DTypeSig false "settingsKeys" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "settingsKeys" () (EListLit (ETuple (ELit (LString "internal")) (ELit (LString "a boolean; write `true` or `false`"))) (ETuple (ELit (LString "baseline")) (ELit (LString "a path in quotes"))) (ETuple (ELit (LString "exempt")) (ELit (LString "a path in quotes"))) (ETuple (ELit (LString "outside")) (ELit (LString "a list of paths, such as `[\"test\"]`")))))
