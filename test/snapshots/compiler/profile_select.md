# META
source_lines=144
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/profile_select.mdk — which target profile a verb typechecks
-- under: `--target` first, then the `[target] profile` of the project holding
-- the entry, then none.  Every verb that typechecks selects through here, and
-- the selection is published on `selectedProfile`, the Ref the typechecker's
-- IO join and the target refusal read.
import support.path.{hostText, canonicalOrSelf}
import support.manifest.{
  codePointText, controlIn, targetLine, targetProfile, readManifestText
}
import types.target_profile.{TargetProfile, selectProfile, selectedProfile}
import driver.loader.{
  LoadError(..), PackageNotes(..), findProjectRoot, loadErrorMessage
}
import driver.package_graph.{PackageError(..), entryDirOf}
import driver.diagnostics.{checkJsonLoadErr, ppCheckJson}
import support.stage_count.{stageExit}
import support.timer.{emitAbortTotal}

-- Why no profile could be selected: a `--target` value the profile table does
-- not know, as the line a verb prints for it, or a manifest whose `[target]`
-- cannot be read, which is a fault of the manifest as the package graph's are.
-- lint-disable-next-line rule-clone-type
public export data ProfileFault = ProfileUsage String | ManifestFault LoadError

-- The text a verb prints for [fault].
export
profileFaultText : ProfileFault -> String
profileFaultText (ProfileUsage line) = line
profileFaultText (ManifestFault le) = loadErrorMessage le

-- The `medaka.toml` of the project holding `entry`, whose package is found from
-- `entryDirOf` over the stdlib directory [stdlibDir].  The walk-up starts from
-- that directory's absolute path: a relative entry's directory is `.`, whose
-- parent is itself.
export
manifestPathOf : String -> String -> <IO> Option String
manifestPathOf stdlibDir entry =
  entryDirOf stdlibDir entry
    |> canonicalOrSelf
    |> findProjectRoot
    |> map (++ "/medaka.toml")

-- The manifest's `[target] profile` for the project holding `entry`; `Err`
-- when a manifest exists but its `[target]` cannot be read, located at the
-- line of the fault.  A line the manifest reader refuses is no key of
-- `[target]`: the package graph faults it at its line on every verb that loads.
export
manifestProfileOf : String ->
  String ->
  <IO> Result LoadError (Option TargetProfile)
manifestProfileOf stdlibDir entry = match manifestPathOf stdlibDir entry
  None => Ok None
  Some path => match readFile path
    Err e =>
      Err (targetFault path None "cannot read the manifest: \{hostText e}")
    Ok text =>
      let ls = readManifestText text
      let read = do
        profile <- targetProfile ls
        named <- nameWithoutControl profile
        selectProfile None named
      mapErr (targetFault path (targetLine ls)) read

-- The fault of the manifest at [path] whose `[target]` selects no profile.
targetFault : String -> Option Int -> String -> LoadError
targetFault path line why =
  LoadPackages
    [TargetUnread path line why]
    PackageNotes { pnRootManifest = path, pnNames = [] }

-- A profile is a name, and `unknown target` would print one holding a newline
-- as a line of its own.
nameWithoutControl : Option String -> Result String (Option String)
nameWithoutControl None = Ok None
nameWithoutControl (Some name) = match controlIn name
  Some code =>
    Err
      "`profile` holds a control character (\{codePointText code}), which a name cannot hold; write the profile name without the escape"
  None => Ok (Some name)

-- The profile for `entry`: `flagValue` (`--target`) over the manifest, which
-- is not read when the flag is given.
export
selectProjectProfile : Option String ->
  String ->
  String ->
  <IO> Result ProfileFault (Option TargetProfile)
selectProjectProfile (Some flag) _ _ =
  mapErr (m => ProfileUsage ("error: " ++ m)) (selectProfile (Some flag) None)
selectProjectProfile None stdlibDir entry =
  mapErr ManifestFault (manifestProfileOf stdlibDir entry)

-- Select and publish: after the call the typechecker reads the profile for
-- `entry`, or no profile when it cannot be read.  A long-lived process calls
-- this once per analysis, so a failed selection must not leave the previous
-- project's profile behind.
export
carryProjectProfile : Option String ->
  String ->
  String ->
  <IO> Result ProfileFault Unit
carryProjectProfile flagValue stdlibDir entry =
  carried (selectProjectProfile flagValue stdlibDir entry)

-- `carryProjectProfile` for a verb that aborts through [die]: a name the
-- profile table does not know is a usage error on stderr.  With [json] a
-- manifest whose `[target]` cannot be read aborts with the one document
-- `check --json` prints for a failed load.
export
carryVerbProfile : (String -> <IO> Unit) ->
  Bool ->
  Option String ->
  String ->
  String ->
  <IO> Unit
carryVerbProfile die json flagValue stdlibDir entry =
  match carryProjectProfile flagValue stdlibDir entry
    Ok _ => ()
    Err (ManifestFault le) if json => dieManifestJson stdlibDir entry le
    Err fault => die (profileFaultText fault)

-- Print a manifest's fault as the `{"files":[…]}` document of a failed load,
-- and exit 1.
export
dieManifestJson : String -> String -> LoadError -> <IO> Unit
dieManifestJson stdlibDir entry le =
  let (cj, _) = checkJsonLoadErr entry "" stdlibDir le
  emitAbortTotal ()
  println (ppCheckJson cj)
  stageExit 1

-- `carryProjectProfile` with no `--target`: the manifest's profile alone.
export
carryManifestProfile : String -> String -> <IO> Result LoadError Unit
carryManifestProfile stdlibDir entry =
  carried (manifestProfileOf stdlibDir entry)

carried : Result e (Option TargetProfile) -> <IO> Result e Unit
carried (Ok p) =
  selectedProfile := p
  Ok ()
carried (Err e) =
  selectedProfile := None
  Err e
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "codePointText" false) (mem "controlIn" false) (mem "targetLine" false) (mem "targetProfile" false) (mem "readManifestText" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false) (mem "selectProfile" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "LoadError" true) (mem "PackageNotes" true) (mem "findProjectRoot" false) (mem "loadErrorMessage" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageError" true) (mem "entryDirOf" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "checkJsonLoadErr" false) (mem "ppCheckJson" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "timer") ((mem "emitAbortTotal" false))))
(DData Public "ProfileFault" () ((variant "ProfileUsage" (ConPos (TyCon "String"))) (variant "ManifestFault" (ConPos (TyCon "LoadError")))) ())
(DTypeSig true "profileFaultText" (TyFun (TyCon "ProfileFault") (TyCon "String")))
(DFunDef false "profileFaultText" ((PCon "ProfileUsage" (PVar "line"))) (EVar "line"))
(DFunDef false "profileFaultText" ((PCon "ManifestFault" (PVar "le"))) (EApp (EVar "loadErrorMessage") (EVar "le")))
(DTypeSig true "manifestPathOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "manifestPathOf" ((PVar "stdlibDir") (PVar "entry")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "entry")) (EVar "canonicalOrSelf")) (EVar "findProjectRoot")) (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "$sec$s") (ELit (LString "/medaka.toml")))))))
(DTypeSig true "manifestProfileOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "Option") (TyCon "TargetProfile")))))))
(DFunDef false "manifestProfileOf" ((PVar "stdlibDir") (PVar "entry")) (EMatch (EApp (EApp (EVar "manifestPathOf") (EVar "stdlibDir")) (EVar "entry")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "targetFault") (EVar "path")) (EVar "None")) (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read the manifest: ")) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "text")) () (EBlock (DoLet false false (PVar "ls") (EApp (EVar "readManifestText") (EVar "text"))) (DoLet false false (PVar "read") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "targetProfile") (EVar "ls"))) (ELam ((PVar "profile")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "nameWithoutControl") (EVar "profile"))) (ELam ((PVar "named")) (EApp (EApp (EVar "selectProfile") (EVar "None")) (EVar "named"))))))) (DoExpr (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "targetFault") (EVar "path")) (EApp (EVar "targetLine") (EVar "ls")))) (EVar "read")))))))))
(DTypeSig false "targetFault" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyCon "LoadError")))))
(DFunDef false "targetFault" ((PVar "path") (PVar "line") (PVar "why")) (EApp (EApp (EVar "LoadPackages") (EListLit (EApp (EApp (EApp (EVar "TargetUnread") (EVar "path")) (EVar "line")) (EVar "why")))) (ERecordCreate "PackageNotes" ((fa "pnRootManifest" (EVar "path")) (fa "pnNames" (EListLit))))))
(DTypeSig false "nameWithoutControl" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nameWithoutControl" ((PCon "None")) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "nameWithoutControl" ((PCon "Some" (PVar "name"))) (EMatch (EApp (EVar "controlIn") (EVar "name")) (arm (PCon "Some" (PVar "code")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`profile` holds a control character (")) (EApp (EVar "$core.display") (EApp (EVar "codePointText") (EVar "code")))) (ELit (LString "), which a name cannot hold; write the profile name without the escape"))))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "name"))))))
(DTypeSig true "selectProjectProfile" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ProfileFault")) (TyApp (TyCon "Option") (TyCon "TargetProfile"))))))))
(DFunDef false "selectProjectProfile" ((PCon "Some" (PVar "flag")) PWild PWild) (EApp (EApp (EVar "mapErr") (ELam ((PVar "m")) (EApp (EVar "ProfileUsage") (EBinOp "++" (ELit (LString "error: ")) (EVar "m"))))) (EApp (EApp (EVar "selectProfile") (EApp (EVar "Some") (EVar "flag"))) (EVar "None"))))
(DFunDef false "selectProjectProfile" ((PCon "None") (PVar "stdlibDir") (PVar "entry")) (EApp (EApp (EVar "mapErr") (EVar "ManifestFault")) (EApp (EApp (EVar "manifestProfileOf") (EVar "stdlibDir")) (EVar "entry"))))
(DTypeSig true "carryProjectProfile" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ProfileFault")) (TyCon "Unit")))))))
(DFunDef false "carryProjectProfile" ((PVar "flagValue") (PVar "stdlibDir") (PVar "entry")) (EApp (EVar "carried") (EApp (EApp (EApp (EVar "selectProjectProfile") (EVar "flagValue")) (EVar "stdlibDir")) (EVar "entry"))))
(DTypeSig true "carryVerbProfile" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "carryVerbProfile" ((PVar "die") (PVar "json") (PVar "flagValue") (PVar "stdlibDir") (PVar "entry")) (EMatch (EApp (EApp (EApp (EVar "carryProjectProfile") (EVar "flagValue")) (EVar "stdlibDir")) (EVar "entry")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PCon "ManifestFault" (PVar "le"))) ((GBool (EVar "json"))) (EApp (EApp (EApp (EVar "dieManifestJson") (EVar "stdlibDir")) (EVar "entry")) (EVar "le"))) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "die") (EApp (EVar "profileFaultText") (EVar "fault"))))))
(DTypeSig true "dieManifestJson" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "dieManifestJson" ((PVar "stdlibDir") (PVar "entry") (PVar "le")) (EBlock (DoLet false false (PTuple (PVar "cj") PWild) (EApp (EApp (EApp (EApp (EVar "checkJsonLoadErr") (EVar "entry")) (ELit (LString ""))) (EVar "stdlibDir")) (EVar "le"))) (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EVar "println") (EApp (EVar "ppCheckJson") (EVar "cj")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DTypeSig true "carryManifestProfile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyCon "Unit"))))))
(DFunDef false "carryManifestProfile" ((PVar "stdlibDir") (PVar "entry")) (EApp (EVar "carried") (EApp (EApp (EVar "manifestProfileOf") (EVar "stdlibDir")) (EVar "entry"))))
(DTypeSig false "carried" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyApp (TyCon "Option") (TyCon "TargetProfile"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "carried" ((PCon "Ok" (PVar "p"))) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "selectedProfile")) (EVar "p"))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))
(DFunDef false "carried" ((PCon "Err" (PVar "e"))) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "selectedProfile")) (EVar "None"))) (DoExpr (EApp (EVar "Err") (EVar "e")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "codePointText" false) (mem "controlIn" false) (mem "targetLine" false) (mem "targetProfile" false) (mem "readManifestText" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false) (mem "selectProfile" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "LoadError" true) (mem "PackageNotes" true) (mem "findProjectRoot" false) (mem "loadErrorMessage" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageError" true) (mem "entryDirOf" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "checkJsonLoadErr" false) (mem "ppCheckJson" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "timer") ((mem "emitAbortTotal" false))))
(DData Public "ProfileFault" () ((variant "ProfileUsage" (ConPos (TyCon "String"))) (variant "ManifestFault" (ConPos (TyCon "LoadError")))) ())
(DTypeSig true "profileFaultText" (TyFun (TyCon "ProfileFault") (TyCon "String")))
(DFunDef false "profileFaultText" ((PCon "ProfileUsage" (PVar "line"))) (EVar "line"))
(DFunDef false "profileFaultText" ((PCon "ManifestFault" (PVar "le"))) (EApp (EVar "loadErrorMessage") (EVar "le")))
(DTypeSig true "manifestPathOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "manifestPathOf" ((PVar "stdlibDir") (PVar "entry")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "entry")) (EVar "canonicalOrSelf")) (EVar "findProjectRoot")) (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "$sec$s") (ELit (LString "/medaka.toml")))))))
(DTypeSig true "manifestProfileOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "Option") (TyCon "TargetProfile")))))))
(DFunDef false "manifestProfileOf" ((PVar "stdlibDir") (PVar "entry")) (EMatch (EApp (EApp (EVar "manifestPathOf") (EVar "stdlibDir")) (EVar "entry")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "targetFault") (EVar "path")) (EVar "None")) (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read the manifest: ")) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "text")) () (EBlock (DoLet false false (PVar "ls") (EApp (EVar "readManifestText") (EVar "text"))) (DoLet false false (PVar "read") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "targetProfile") (EVar "ls"))) (ELam ((PVar "profile")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "nameWithoutControl") (EVar "profile"))) (ELam ((PVar "named")) (EApp (EApp (EVar "selectProfile") (EVar "None")) (EVar "named"))))))) (DoExpr (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "targetFault") (EVar "path")) (EApp (EVar "targetLine") (EVar "ls")))) (EVar "read")))))))))
(DTypeSig false "targetFault" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyCon "LoadError")))))
(DFunDef false "targetFault" ((PVar "path") (PVar "line") (PVar "why")) (EApp (EApp (EVar "LoadPackages") (EListLit (EApp (EApp (EApp (EVar "TargetUnread") (EVar "path")) (EVar "line")) (EVar "why")))) (ERecordCreate "PackageNotes" ((fa "pnRootManifest" (EVar "path")) (fa "pnNames" (EListLit))))))
(DTypeSig false "nameWithoutControl" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nameWithoutControl" ((PCon "None")) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "nameWithoutControl" ((PCon "Some" (PVar "name"))) (EMatch (EApp (EVar "controlIn") (EVar "name")) (arm (PCon "Some" (PVar "code")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`profile` holds a control character (")) (EApp (EVar "$core.display") (EApp (EVar "codePointText") (EVar "code")))) (ELit (LString "), which a name cannot hold; write the profile name without the escape"))))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "name"))))))
(DTypeSig true "selectProjectProfile" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ProfileFault")) (TyApp (TyCon "Option") (TyCon "TargetProfile"))))))))
(DFunDef false "selectProjectProfile" ((PCon "Some" (PVar "flag")) PWild PWild) (EApp (EApp (EVar "mapErr") (ELam ((PVar "m")) (EApp (EVar "ProfileUsage") (EBinOp "++" (ELit (LString "error: ")) (EVar "m"))))) (EApp (EApp (EVar "selectProfile") (EApp (EVar "Some") (EVar "flag"))) (EVar "None"))))
(DFunDef false "selectProjectProfile" ((PCon "None") (PVar "stdlibDir") (PVar "entry")) (EApp (EApp (EVar "mapErr") (EVar "ManifestFault")) (EApp (EApp (EVar "manifestProfileOf") (EVar "stdlibDir")) (EVar "entry"))))
(DTypeSig true "carryProjectProfile" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ProfileFault")) (TyCon "Unit")))))))
(DFunDef false "carryProjectProfile" ((PVar "flagValue") (PVar "stdlibDir") (PVar "entry")) (EApp (EVar "carried") (EApp (EApp (EApp (EVar "selectProjectProfile") (EVar "flagValue")) (EVar "stdlibDir")) (EVar "entry"))))
(DTypeSig true "carryVerbProfile" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "carryVerbProfile" ((PVar "die") (PVar "json") (PVar "flagValue") (PVar "stdlibDir") (PVar "entry")) (EMatch (EApp (EApp (EApp (EVar "carryProjectProfile") (EVar "flagValue")) (EVar "stdlibDir")) (EVar "entry")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PCon "ManifestFault" (PVar "le"))) ((GBool (EVar "json"))) (EApp (EApp (EApp (EVar "dieManifestJson") (EVar "stdlibDir")) (EVar "entry")) (EVar "le"))) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "die") (EApp (EVar "profileFaultText") (EVar "fault"))))))
(DTypeSig true "dieManifestJson" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "dieManifestJson" ((PVar "stdlibDir") (PVar "entry") (PVar "le")) (EBlock (DoLet false false (PTuple (PVar "cj") PWild) (EApp (EApp (EApp (EApp (EVar "checkJsonLoadErr") (EVar "entry")) (ELit (LString ""))) (EVar "stdlibDir")) (EVar "le"))) (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EDictApp "println") (EApp (EVar "ppCheckJson") (EVar "cj")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DTypeSig true "carryManifestProfile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyCon "Unit"))))))
(DFunDef false "carryManifestProfile" ((PVar "stdlibDir") (PVar "entry")) (EApp (EVar "carried") (EApp (EApp (EVar "manifestProfileOf") (EVar "stdlibDir")) (EVar "entry"))))
(DTypeSig false "carried" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyApp (TyCon "Option") (TyCon "TargetProfile"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "carried" ((PCon "Ok" (PVar "p"))) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "selectedProfile")) (EVar "p"))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))
(DFunDef false "carried" ((PCon "Err" (PVar "e"))) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "selectedProfile")) (EVar "None"))) (DoExpr (EApp (EVar "Err") (EVar "e")))))
