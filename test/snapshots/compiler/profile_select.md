# META
source_lines=127
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/profile_select.mdk — which target profile a verb typechecks
-- under: `--target` first, then the `[target] profile` of the project holding
-- the entry, then none.  Every verb that typechecks selects through here, and
-- the selection is published on `selectedProfile`, the Ref the typechecker's
-- IO join and the target refusal read.
import support.path.{hostTextAt, canonicalOrSelf}
import support.manifest.{readManifestText}
import types.target_profile.{TargetProfile, selectProfile, selectedProfile}
import driver.manifest_keys.{KeyFault(..), targetOf}
import driver.search_roots.{
  DerivedProject(..), findProjectRoot, projectRootFrom
}
import driver.load_error.{LoadError(..)}
import driver.package_fault_text.{PackageNotes(..)}
import driver.package_graph.{PackageError(..), entryDirOf, manifestPath}

-- The `medaka.toml` of the project holding `entry`, whose package is found from
-- `entryDirOf` over the stdlib directory [stdlibDir].  The walk-up starts from
-- that directory's absolute path: a relative entry's directory is `.`, whose
-- parent is itself.
manifestPathOf : String -> String -> <IO> Option String
manifestPathOf stdlibDir entry =
  entryDirOf stdlibDir entry
    |> canonicalOrSelf
    |> findProjectRoot
    |> map manifestPath

-- The manifest's `[target] profile` for the project holding `entry`
-- (`targetOf`); `Err` when a manifest exists but its `[target]` cannot be
-- read, located at the line of the fault.  A line the manifest reader refuses
-- is no key of `[target]`: the package graph faults it at its line on every
-- verb that loads.  The graph also judges `[target]`, beside every other
-- fault of the manifest, so a verb does not report this `Err`: it selects no
-- profile and its load reports the manifest.
manifestProfileOf : String ->
  String ->
  <IO> Result LoadError (Option TargetProfile)
manifestProfileOf stdlibDir entry =
  profileOfManifest (manifestPathOf stdlibDir entry)

-- The profile of the manifest at [found], if any.
profileOfManifest : Option String ->
  <IO> Result LoadError (Option TargetProfile)
profileOfManifest None = Ok None
profileOfManifest (Some path) = match readFile path
  Err e =>
    Err (targetFault path None "cannot read the manifest: \{hostTextAt path e}")
  Ok text =>
    mapErr
      (f => targetFault path f.kfLine f.kfReason)
      (targetOf (readManifestText text))

-- The fault of the manifest at [path] whose `[target]` selects no profile.
targetFault : String -> Option Int -> String -> LoadError
targetFault path line why =
  LoadPackages
    [ManifestUnread path line why]
    PackageNotes {
      pnRootManifest = path,
      pnNames = [],
      pnNotKeys = [],
      pnLineNotes = [],
    }

-- The profile for `entry`: `flagValue` (`--target`) over the manifest, which
-- is not read when the flag is given.  `Err` is the usage line for a
-- `--target` value the profile table does not know; a manifest whose
-- `[target]` cannot be read selects no profile (`manifestProfileOf`).
export
selectProjectProfile : Option String ->
  String ->
  String ->
  <IO> Result String (Option TargetProfile)
selectProjectProfile (Some flag) _ _ =
  mapErr ("error: " ++ _) (selectProfile (Some flag) None)
selectProjectProfile None stdlibDir entry =
  Ok (resultOr None (manifestProfileOf stdlibDir entry))

-- Select and publish: after the call the typechecker reads the profile for
-- `entry`, or no profile when it cannot be read.  A long-lived process calls
-- this once per analysis, so a failed selection must not leave the previous
-- project's profile behind.
carryProjectProfile : Option String ->
  String ->
  String ->
  <IO> Result String Unit
carryProjectProfile flagValue stdlibDir entry =
  carried (selectProjectProfile flagValue stdlibDir entry)

-- `carryProjectProfile` for a verb that aborts through [die]: a name the
-- profile table does not know is a usage error on stderr.
export
carryVerbProfile : (String -> <IO> Unit) ->
  Option String ->
  String ->
  String ->
  <IO> Unit
carryVerbProfile die flagValue stdlibDir entry =
  match carryProjectProfile flagValue stdlibDir entry
    Ok _ => ()
    Err line => die line

-- `carryProjectProfile` with no `--target`: the manifest's profile alone, and
-- `manifestProfileOf`'s `Err` for a caller whose own load may not report the
-- manifest.
export
carryManifestProfile : String -> String -> <IO> Result LoadError Unit
carryManifestProfile stdlibDir entry =
  carried (manifestProfileOf stdlibDir entry)

-- `carryManifestProfile` for the entry whose project the analysis has derived
-- already: the manifest of the root found from its home directory.
export
carryManifestProfileIn : DerivedProject -> <IO> Result LoadError Unit
carryManifestProfileIn project =
  carried
    (profileOfManifest
      (projectRootFrom project (canonicalOrSelf project.dpHome)
        |> map manifestPath))

carried : Result e (Option TargetProfile) -> <IO> Result e Unit
carried (Ok p) =
  selectedProfile := p
  Ok ()
carried (Err e) =
  selectedProfile := None
  Err e
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "readManifestText" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false) (mem "selectProfile" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("driver" "manifest_keys") ((mem "KeyFault" true) (mem "targetOf" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "DerivedProject" true) (mem "findProjectRoot" false) (mem "projectRootFrom" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "LoadError" true))))
(DUse false (UseGroup ("driver" "package_fault_text") ((mem "PackageNotes" true))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageError" true) (mem "entryDirOf" false) (mem "manifestPath" false))))
(DTypeSig false "manifestPathOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "manifestPathOf" ((PVar "stdlibDir") (PVar "entry")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "entry")) (EVar "canonicalOrSelf")) (EVar "findProjectRoot")) (EApp (EVar "map") (EVar "manifestPath"))))
(DTypeSig false "manifestProfileOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "Option") (TyCon "TargetProfile")))))))
(DFunDef false "manifestProfileOf" ((PVar "stdlibDir") (PVar "entry")) (EApp (EVar "profileOfManifest") (EApp (EApp (EVar "manifestPathOf") (EVar "stdlibDir")) (EVar "entry"))))
(DTypeSig false "profileOfManifest" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "Option") (TyCon "TargetProfile"))))))
(DFunDef false "profileOfManifest" ((PCon "None")) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "profileOfManifest" ((PCon "Some" (PVar "path"))) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "targetFault") (EVar "path")) (EVar "None")) (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read the manifest: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EVar "mapErr") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "targetFault") (EVar "path")) (EFieldAccess (EVar "f") "kfLine")) (EFieldAccess (EVar "f") "kfReason")))) (EApp (EVar "targetOf") (EApp (EVar "readManifestText") (EVar "text")))))))
(DTypeSig false "targetFault" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyCon "LoadError")))))
(DFunDef false "targetFault" ((PVar "path") (PVar "line") (PVar "why")) (EApp (EApp (EVar "LoadPackages") (EListLit (EApp (EApp (EApp (EVar "ManifestUnread") (EVar "path")) (EVar "line")) (EVar "why")))) (ERecordCreate "PackageNotes" ((fa "pnRootManifest" (EVar "path")) (fa "pnNames" (EListLit)) (fa "pnNotKeys" (EListLit)) (fa "pnLineNotes" (EListLit))))))
(DTypeSig true "selectProjectProfile" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "TargetProfile"))))))))
(DFunDef false "selectProjectProfile" ((PCon "Some" (PVar "flag")) PWild PWild) (EApp (EApp (EVar "mapErr") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "error: ")) (EVar "$sec$s")))) (EApp (EApp (EVar "selectProfile") (EApp (EVar "Some") (EVar "flag"))) (EVar "None"))))
(DFunDef false "selectProjectProfile" ((PCon "None") (PVar "stdlibDir") (PVar "entry")) (EApp (EVar "Ok") (EApp (EApp (EVar "resultOr") (EVar "None")) (EApp (EApp (EVar "manifestProfileOf") (EVar "stdlibDir")) (EVar "entry")))))
(DTypeSig false "carryProjectProfile" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "carryProjectProfile" ((PVar "flagValue") (PVar "stdlibDir") (PVar "entry")) (EApp (EVar "carried") (EApp (EApp (EApp (EVar "selectProjectProfile") (EVar "flagValue")) (EVar "stdlibDir")) (EVar "entry"))))
(DTypeSig true "carryVerbProfile" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "carryVerbProfile" ((PVar "die") (PVar "flagValue") (PVar "stdlibDir") (PVar "entry")) (EMatch (EApp (EApp (EApp (EVar "carryProjectProfile") (EVar "flagValue")) (EVar "stdlibDir")) (EVar "entry")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PVar "line")) () (EApp (EVar "die") (EVar "line")))))
(DTypeSig true "carryManifestProfile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyCon "Unit"))))))
(DFunDef false "carryManifestProfile" ((PVar "stdlibDir") (PVar "entry")) (EApp (EVar "carried") (EApp (EApp (EVar "manifestProfileOf") (EVar "stdlibDir")) (EVar "entry"))))
(DTypeSig true "carryManifestProfileIn" (TyFun (TyCon "DerivedProject") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyCon "Unit")))))
(DFunDef false "carryManifestProfileIn" ((PVar "project")) (EApp (EVar "carried") (EApp (EVar "profileOfManifest") (EBinOp "|>" (EApp (EApp (EVar "projectRootFrom") (EVar "project")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "project") "dpHome"))) (EApp (EVar "map") (EVar "manifestPath"))))))
(DTypeSig false "carried" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyApp (TyCon "Option") (TyCon "TargetProfile"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "carried" ((PCon "Ok" (PVar "p"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "p"))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))
(DFunDef false "carried" ((PCon "Err" (PVar "e"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None"))) (DoExpr (EApp (EVar "Err") (EVar "e")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "readManifestText" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false) (mem "selectProfile" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("driver" "manifest_keys") ((mem "KeyFault" true) (mem "targetOf" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "DerivedProject" true) (mem "findProjectRoot" false) (mem "projectRootFrom" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "LoadError" true))))
(DUse false (UseGroup ("driver" "package_fault_text") ((mem "PackageNotes" true))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageError" true) (mem "entryDirOf" false) (mem "manifestPath" false))))
(DTypeSig false "manifestPathOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "manifestPathOf" ((PVar "stdlibDir") (PVar "entry")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "entry")) (EVar "canonicalOrSelf")) (EVar "findProjectRoot")) (EApp (EMethodRef "map") (EVar "manifestPath"))))
(DTypeSig false "manifestProfileOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "Option") (TyCon "TargetProfile")))))))
(DFunDef false "manifestProfileOf" ((PVar "stdlibDir") (PVar "entry")) (EApp (EVar "profileOfManifest") (EApp (EApp (EVar "manifestPathOf") (EVar "stdlibDir")) (EVar "entry"))))
(DTypeSig false "profileOfManifest" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "Option") (TyCon "TargetProfile"))))))
(DFunDef false "profileOfManifest" ((PCon "None")) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "profileOfManifest" ((PCon "Some" (PVar "path"))) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "targetFault") (EVar "path")) (EVar "None")) (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read the manifest: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EVar "mapErr") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "targetFault") (EVar "path")) (EFieldAccess (EVar "f") "kfLine")) (EFieldAccess (EVar "f") "kfReason")))) (EApp (EVar "targetOf") (EApp (EVar "readManifestText") (EVar "text")))))))
(DTypeSig false "targetFault" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyCon "LoadError")))))
(DFunDef false "targetFault" ((PVar "path") (PVar "line") (PVar "why")) (EApp (EApp (EVar "LoadPackages") (EListLit (EApp (EApp (EApp (EVar "ManifestUnread") (EVar "path")) (EVar "line")) (EVar "why")))) (ERecordCreate "PackageNotes" ((fa "pnRootManifest" (EVar "path")) (fa "pnNames" (EListLit)) (fa "pnNotKeys" (EListLit)) (fa "pnLineNotes" (EListLit))))))
(DTypeSig true "selectProjectProfile" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "TargetProfile"))))))))
(DFunDef false "selectProjectProfile" ((PCon "Some" (PVar "flag")) PWild PWild) (EApp (EApp (EVar "mapErr") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "error: ")) (EVar "$sec$s")))) (EApp (EApp (EVar "selectProfile") (EApp (EVar "Some") (EVar "flag"))) (EVar "None"))))
(DFunDef false "selectProjectProfile" ((PCon "None") (PVar "stdlibDir") (PVar "entry")) (EApp (EVar "Ok") (EApp (EApp (EVar "resultOr") (EVar "None")) (EApp (EApp (EVar "manifestProfileOf") (EVar "stdlibDir")) (EVar "entry")))))
(DTypeSig false "carryProjectProfile" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "carryProjectProfile" ((PVar "flagValue") (PVar "stdlibDir") (PVar "entry")) (EApp (EVar "carried") (EApp (EApp (EApp (EVar "selectProjectProfile") (EVar "flagValue")) (EVar "stdlibDir")) (EVar "entry"))))
(DTypeSig true "carryVerbProfile" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "carryVerbProfile" ((PVar "die") (PVar "flagValue") (PVar "stdlibDir") (PVar "entry")) (EMatch (EApp (EApp (EApp (EVar "carryProjectProfile") (EVar "flagValue")) (EVar "stdlibDir")) (EVar "entry")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PVar "line")) () (EApp (EVar "die") (EVar "line")))))
(DTypeSig true "carryManifestProfile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyCon "Unit"))))))
(DFunDef false "carryManifestProfile" ((PVar "stdlibDir") (PVar "entry")) (EApp (EVar "carried") (EApp (EApp (EVar "manifestProfileOf") (EVar "stdlibDir")) (EVar "entry"))))
(DTypeSig true "carryManifestProfileIn" (TyFun (TyCon "DerivedProject") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyCon "Unit")))))
(DFunDef false "carryManifestProfileIn" ((PVar "project")) (EApp (EVar "carried") (EApp (EVar "profileOfManifest") (EBinOp "|>" (EApp (EApp (EVar "projectRootFrom") (EVar "project")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "project") "dpHome"))) (EApp (EMethodRef "map") (EVar "manifestPath"))))))
(DTypeSig false "carried" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyApp (TyCon "Option") (TyCon "TargetProfile"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "carried" ((PCon "Ok" (PVar "p"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "p"))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))
(DFunDef false "carried" ((PCon "Err" (PVar "e"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None"))) (DoExpr (EApp (EVar "Err") (EVar "e")))))
