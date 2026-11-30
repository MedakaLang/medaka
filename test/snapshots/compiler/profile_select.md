# META
source_lines=80
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/profile_select.mdk — which target profile a verb typechecks
-- under: `--target` first, then the `[target] profile` of the project holding
-- the entry, then none.  Every verb that typechecks selects through here, and
-- the selection is published on `selectedProfile`, the Ref the typechecker's
-- IO join and the target refusal read.
import support.path.{hostText, canonicalOrSelf}
import support.manifest.{
  codePointText, controlIn, targetProfile, readManifestText
}
import types.target_profile.{TargetProfile, selectProfile, selectedProfile}
import driver.loader.{findProjectRoot}
import driver.package_graph.{entryDirOf}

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
-- when a manifest exists but its `[target]` cannot be read.  A line the
-- manifest reader refuses is no key of `[target]`: the package graph faults it
-- at its line on every verb that loads.
export
manifestProfileOf : String -> String -> <IO> Result String (Option String)
manifestProfileOf stdlibDir entry = match manifestPathOf stdlibDir entry
  None => Ok None
  Some path =>
    let read = do
      text <- mapErr hostText (readFile path)
      profile <- targetProfile (readManifestText text)
      nameWithoutControl profile
    mapErr (why => "cannot read `[target]` in \{path}: \{why}") read

-- A profile is a name, and `unknown target` would print one holding a newline
-- as a line of its own.
nameWithoutControl : Option String -> Result String (Option String)
nameWithoutControl None = Ok None
nameWithoutControl (Some name) = match controlIn name
  Some code =>
    Err
      "`profile` holds a control character (\{codePointText code}), which a name cannot hold; write the profile name without the escape"
  None => Ok (Some name)

-- The profile for `entry`: `flagValue` (`--target`) over the manifest.  A name
-- the profile table does not know is an `Err`.
export
selectProjectProfile : Option String ->
  String ->
  String ->
  <IO> Result String (Option TargetProfile)
selectProjectProfile flagValue stdlibDir entry =
  let fromManifest = match flagValue
    Some _ => Ok None
    None => manifestProfileOf stdlibDir entry
  andThen fromManifest (selectProfile flagValue)

-- Select and publish: after the call the typechecker reads the profile for
-- `entry`, or no profile when it cannot be read.  A long-lived process calls
-- this once per analysis, so a failed selection must not leave the previous
-- project's profile behind.
export
carryProjectProfile : Option String ->
  String ->
  String ->
  <IO> Result String Unit
carryProjectProfile flagValue stdlibDir entry =
  match selectProjectProfile flagValue stdlibDir entry
    Ok p =>
      selectedProfile := p
      Ok ()
    Err m =>
      selectedProfile := None
      Err m
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "codePointText" false) (mem "controlIn" false) (mem "targetProfile" false) (mem "readManifestText" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false) (mem "selectProfile" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "findProjectRoot" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DTypeSig true "manifestPathOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "manifestPathOf" ((PVar "stdlibDir") (PVar "entry")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "entry")) (EVar "canonicalOrSelf")) (EVar "findProjectRoot")) (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "$sec$s") (ELit (LString "/medaka.toml")))))))
(DTypeSig true "manifestProfileOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "manifestProfileOf" ((PVar "stdlibDir") (PVar "entry")) (EMatch (EApp (EApp (EVar "manifestPathOf") (EVar "stdlibDir")) (EVar "entry")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Some" (PVar "path")) () (EBlock (DoLet false false (PVar "read") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "readFile") (EVar "path")))) (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "targetProfile") (EApp (EVar "readManifestText") (EVar "text")))) (ELam ((PVar "profile")) (EApp (EVar "nameWithoutControl") (EVar "profile"))))))) (DoExpr (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read `[target]` in ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EVar "read")))))))
(DTypeSig false "nameWithoutControl" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nameWithoutControl" ((PCon "None")) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "nameWithoutControl" ((PCon "Some" (PVar "name"))) (EMatch (EApp (EVar "controlIn") (EVar "name")) (arm (PCon "Some" (PVar "code")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`profile` holds a control character (")) (EApp (EVar "$core.display") (EApp (EVar "codePointText") (EVar "code")))) (ELit (LString "), which a name cannot hold; write the profile name without the escape"))))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "name"))))))
(DTypeSig true "selectProjectProfile" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "TargetProfile"))))))))
(DFunDef false "selectProjectProfile" ((PVar "flagValue") (PVar "stdlibDir") (PVar "entry")) (EBlock (DoLet false false (PVar "fromManifest") (EMatch (EVar "flagValue") (arm (PCon "Some" PWild) () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "None") () (EApp (EApp (EVar "manifestProfileOf") (EVar "stdlibDir")) (EVar "entry"))))) (DoExpr (EApp (EApp (EVar "andThen") (EVar "fromManifest")) (EApp (EVar "selectProfile") (EVar "flagValue"))))))
(DTypeSig true "carryProjectProfile" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "carryProjectProfile" ((PVar "flagValue") (PVar "stdlibDir") (PVar "entry")) (EMatch (EApp (EApp (EApp (EVar "selectProjectProfile") (EVar "flagValue")) (EVar "stdlibDir")) (EVar "entry")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "selectedProfile")) (EVar "p"))) (DoExpr (EApp (EVar "Ok") (ELit LUnit))))) (arm (PCon "Err" (PVar "m")) () (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "selectedProfile")) (EVar "None"))) (DoExpr (EApp (EVar "Err") (EVar "m")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "codePointText" false) (mem "controlIn" false) (mem "targetProfile" false) (mem "readManifestText" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false) (mem "selectProfile" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "findProjectRoot" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DTypeSig true "manifestPathOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "manifestPathOf" ((PVar "stdlibDir") (PVar "entry")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "entry")) (EVar "canonicalOrSelf")) (EVar "findProjectRoot")) (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "$sec$s") (ELit (LString "/medaka.toml")))))))
(DTypeSig true "manifestProfileOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "manifestProfileOf" ((PVar "stdlibDir") (PVar "entry")) (EMatch (EApp (EApp (EVar "manifestPathOf") (EVar "stdlibDir")) (EVar "entry")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Some" (PVar "path")) () (EBlock (DoLet false false (PVar "read") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "readFile") (EVar "path")))) (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "targetProfile") (EApp (EVar "readManifestText") (EVar "text")))) (ELam ((PVar "profile")) (EApp (EVar "nameWithoutControl") (EVar "profile"))))))) (DoExpr (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read `[target]` in ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EVar "read")))))))
(DTypeSig false "nameWithoutControl" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nameWithoutControl" ((PCon "None")) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "nameWithoutControl" ((PCon "Some" (PVar "name"))) (EMatch (EApp (EVar "controlIn") (EVar "name")) (arm (PCon "Some" (PVar "code")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`profile` holds a control character (")) (EApp (EVar "$core.display") (EApp (EVar "codePointText") (EVar "code")))) (ELit (LString "), which a name cannot hold; write the profile name without the escape"))))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "name"))))))
(DTypeSig true "selectProjectProfile" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "TargetProfile"))))))))
(DFunDef false "selectProjectProfile" ((PVar "flagValue") (PVar "stdlibDir") (PVar "entry")) (EBlock (DoLet false false (PVar "fromManifest") (EMatch (EVar "flagValue") (arm (PCon "Some" PWild) () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "None") () (EApp (EApp (EVar "manifestProfileOf") (EVar "stdlibDir")) (EVar "entry"))))) (DoExpr (EApp (EApp (EMethodRef "andThen") (EVar "fromManifest")) (EApp (EVar "selectProfile") (EVar "flagValue"))))))
(DTypeSig true "carryProjectProfile" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "carryProjectProfile" ((PVar "flagValue") (PVar "stdlibDir") (PVar "entry")) (EMatch (EApp (EApp (EApp (EVar "selectProjectProfile") (EVar "flagValue")) (EVar "stdlibDir")) (EVar "entry")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "selectedProfile")) (EVar "p"))) (DoExpr (EApp (EVar "Ok") (ELit LUnit))))) (arm (PCon "Err" (PVar "m")) () (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "selectedProfile")) (EVar "None"))) (DoExpr (EApp (EVar "Err") (EVar "m")))))))
