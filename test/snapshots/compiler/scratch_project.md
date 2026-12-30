# META
source_lines=179
stages=DESUGAR,MARK
# SOURCE
-- The scratch project a native test probe is compiled in: its manifest, the target's own
-- dependencies and libraries, and the shim package it reaches the stdlib through.

import driver.install_root.{installedStdlib}
import driver.clang_flags.{buildCc}
import driver.build_output.{firstWriteError}
import driver.link_inputs.{targetGraph, PlanSite(..), judgedPlanOf}
import fs.{makeDirAll}
import support.util.{joinNl}
import driver.loader.{findProjectRootOrSelf, readDeps}
import driver.package_graph.{PackageGraph, entryDirOf}
import driver.link_libraries.{ForeignLib(..)}
import support.manifest.{keyValueLine}
import support.path.{joinPath, canonicalOrSelf}

-- The manifest of the scratch project a native probe for `target` is compiled
-- in, written to [tmpDir]'s `medaka.toml` by its caller.  It carries the
-- target project's own `[dependencies]`, because dependency names are resolved
-- from the ENTRY's manifest, never from the module search roots (`loader.mdk`'s
-- `readDeps` -> path resolution): a scratch manifest with no `[dependencies]`
-- makes every cross-project import of the target unresolvable in the probe,
-- however many roots the emitter is handed.  Every dep path is absolutized by
-- canonicalizing the project root FIRST: `readDeps` joins each declared path
-- onto the root literally, so a relatively named target would otherwise yield
-- a relatively named dep that the scratch dir re-resolves wrongly, silently.
--
-- It also carries one private dependency, a package of the generated name
-- `spRuntimeDep` written beside the manifest (`writeProbeShim`): two modules
-- that re-export the installed stdlib's `runtime` and `io`.  The name is
-- nonce-qualified by its caller, so it cannot redirect an ordinary target
-- import.  A target that already claims that exact name is an error: replacing
-- it would make a valid project silently compile against another package.
--
-- The probe's load has the scratch directory as its root package, so the
-- target's own packages and libraries are judged here first, from the target
-- (`judgedPlanOf`, probing in `spTmpDir`): a fault in either then reads as
-- `build` reports it, naming the project's manifests, and its callers print it
-- as it is.  When the probe links (`spLinks`), the libraries of the target's link
-- are written as root lines, each name with its directory made absolute, so the
-- probe's own link carries them and has nothing left to judge or note.  The
-- plan's notes go to stderr once per process.  A probe that does not link has
-- its packages judged and no plan read.  A git dependency is written as the path of its cache entry, which
-- the probe's load holds to that entry as it would the git line.
export
scratchProbeManifest : ScratchProbe -> <IO> Result ScratchManifestError String
scratchProbeManifest probe =
  let stdlib = installedStdlib ()
  let home = entryDirOf stdlib probe.spTarget
  let targetRoot = canonicalOrSelf (findProjectRootOrSelf home)
  let deps = readDeps targetRoot
  if scratchDepExists probe.spRuntimeDep deps then
    Err
      (ScratchFailure
        ("native probe scratch manifest: target dependency name "
          ++ probe.spRuntimeDep
          ++ " is already declared"))
  else match targetGraph stdlib probe.spTarget
    Err fault => Err (TargetPackages fault)
    Ok g => match scratchLibs probe home g
      Err why => Err (TargetPackages why)
      Ok libs => match writeProbeShim probe
        Err why => Err (ScratchFailure why)
        Ok shimDir =>
          Ok
            (scratchManifestText
              probe.spName
              (deps ++ [(probe.spRuntimeDep, shimDir)])
              libs)

-- The package a probe reaches the stdlib's `runtime` and `env` through, written
-- as the directory `spRuntimeDep` of the scratch directory and returned as that
-- directory's absolute path.  Its modules are named `rt` and `sys`
-- (`runtimeShimModule`, `envShimModule`) and never `runtime` or `env`: the
-- package's own root is searched before the stdlib, so a module of either name
-- would re-export itself.  The package re-exports rather than copies, so a type
-- of `runtime` has the one identity it has everywhere.
writeProbeShim : ScratchProbe -> <IO> Result String String
writeProbeShim probe =
  let dir = joinPath probe.spTmpDir probe.spRuntimeDep
  match makeDirAll dir
    Err e => Err "native probe scratch manifest: could not create \{display e}"
    Ok _ => match firstWriteError [
      (
        joinPath dir "medaka.toml",
        "[package]\nname = \"\{probe.spRuntimeDep}\"\n",
      ),
      (joinPath dir "rt.mdk", "export import runtime.*\n"),
      (joinPath dir "sys.mdk", "export import env.*\n"),
    ]
      Some e => Err e
      None => Ok (canonicalOrSelf dir)

-- The libraries a probe's scratch manifest carries as root lines.  A probe that
-- is linked ([spLinks]) reads the target's plan and prints its notes; any other
-- probe carries none, and its graph has been judged for faults by the load.
scratchLibs : ScratchProbe ->
  String ->
  PackageGraph ->
  <IO> Result String (List (String, String))
scratchLibs probe home g
  | probe.spLinks = do
    (_, plan) <- judgedPlanOf (PlanSite (buildCc ()) probe.spTmpDir home) g
    let _ = noteOnce plan.lpNotes
    Ok (map scratchLibRoot plan.lpLibs)
  | otherwise = Ok []

-- The notes a native test build already printed: the engines build one probe
-- per file and kind, each reading the same target plan, and a note says its
-- one thing once.
printedNotes : Ref (List String)
printedNotes = Ref []

noteOnce : List String -> <IO> Unit
noteOnce notes = each noteOne notes

noteOne : String -> <IO> Unit
noteOne note =
  if elem note !printedNotes then
    ()
  else
    printedNotes := note :: !printedNotes
    ePutStrLn note

-- Why a native probe has no scratch manifest: the target project's packages
-- are invalid (the fault as `check` words it) or its libraries cannot be
-- linked (the fault as `build` words it), or the manifest cannot be made
-- (why).  Both are failures, printed differently, not failure and success.
-- lint-disable-next-line rule-clone-type
public export data ScratchManifestError =
  | TargetPackages String
  | ScratchFailure String
  deriving (Eq, Debug)

-- The probe a scratch manifest is written for: the project name it carries,
-- the target the user gave, the generated name of the runtime dependency, the
-- scratch directory, and whether the probe is linked with the target's
-- libraries.
public export data ScratchProbe = ScratchProbe {
  spName : String,
  spTarget : String,
  spRuntimeDep : String,
  spTmpDir : String,
  spLinks : Bool,
}

scratchDepExists : String -> List (String, String) -> Bool
scratchDepExists _ [] = False
scratchDepExists wanted ((name, _) :: rest) =
  name == wanted || scratchDepExists wanted rest

-- The scratch project's manifest: its [project] name, its `[dependencies]`
-- as (name, path) and its `[foreign-libraries]` as (name, directory).
export
scratchManifestText : String ->
  List (String, String) ->
  List (String, String) ->
  String
scratchManifestText projectName deps libs = stringConcat [
  "[project]\nname = \"",
  projectName,
  "\"\n",
  renderScratchSection "dependencies" (map scratchLine deps),
  renderScratchSection "foreign-libraries" (map scratchLine libs),
]

renderScratchSection : String -> List String -> String
renderScratchSection _ [] = ""
renderScratchSection title lines =
  stringConcat ["\n[", title, "]\n", joinNl lines, "\n"]

scratchLine : (String, String) -> String
scratchLine (name, value) = keyValueLine name value

-- A library of the plan as a root line's name and directory: the directory made
-- absolute (`""` for none), so no reader of the scratch manifest resolves it
-- against the scratch project.
scratchLibRoot : ForeignLib -> <IO> (String, String)
scratchLibRoot lib =
  (lib.flName, if lib.flDir == "" then "" else canonicalOrSelf lib.flDir)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedStdlib" false))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "buildCc" false))))
(DUse false (UseGroup ("driver" "build_output") ((mem "firstWriteError" false))))
(DUse false (UseGroup ("driver" "link_inputs") ((mem "targetGraph" false) (mem "PlanSite" true) (mem "judgedPlanOf" false))))
(DUse false (UseGroup ("fs") ((mem "makeDirAll" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "findProjectRootOrSelf" false) (mem "readDeps" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageGraph" false) (mem "entryDirOf" false))))
(DUse false (UseGroup ("driver" "link_libraries") ((mem "ForeignLib" true))))
(DUse false (UseGroup ("support" "manifest") ((mem "keyValueLine" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DTypeSig true "scratchProbeManifest" (TyFun (TyCon "ScratchProbe") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ScratchManifestError")) (TyCon "String")))))
(DFunDef false "scratchProbeManifest" ((PVar "probe")) (EBlock (DoLet false false (PVar "stdlib") (EApp (EVar "installedStdlib") (ELit LUnit))) (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOf") (EVar "stdlib")) (EFieldAccess (EVar "probe") "spTarget"))) (DoLet false false (PVar "targetRoot") (EApp (EVar "canonicalOrSelf") (EApp (EVar "findProjectRootOrSelf") (EVar "home")))) (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EVar "targetRoot"))) (DoExpr (EIf (EApp (EApp (EVar "scratchDepExists") (EFieldAccess (EVar "probe") "spRuntimeDep")) (EVar "deps")) (EApp (EVar "Err") (EApp (EVar "ScratchFailure") (EBinOp "++" (EBinOp "++" (ELit (LString "native probe scratch manifest: target dependency name ")) (EFieldAccess (EVar "probe") "spRuntimeDep")) (ELit (LString " is already declared"))))) (EMatch (EApp (EApp (EVar "targetGraph") (EVar "stdlib")) (EFieldAccess (EVar "probe") "spTarget")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EVar "TargetPackages") (EVar "fault")))) (arm (PCon "Ok" (PVar "g")) () (EMatch (EApp (EApp (EApp (EVar "scratchLibs") (EVar "probe")) (EVar "home")) (EVar "g")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EVar "TargetPackages") (EVar "why")))) (arm (PCon "Ok" (PVar "libs")) () (EMatch (EApp (EVar "writeProbeShim") (EVar "probe")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EVar "ScratchFailure") (EVar "why")))) (arm (PCon "Ok" (PVar "shimDir")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "scratchManifestText") (EFieldAccess (EVar "probe") "spName")) (EBinOp "++" (EVar "deps") (EListLit (ETuple (EFieldAccess (EVar "probe") "spRuntimeDep") (EVar "shimDir"))))) (EVar "libs")))))))))))))
(DTypeSig false "writeProbeShim" (TyFun (TyCon "ScratchProbe") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "writeProbeShim" ((PVar "probe")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "probe") "spTmpDir")) (EFieldAccess (EVar "probe") "spRuntimeDep"))) (DoExpr (EMatch (EApp (EVar "makeDirAll") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "native probe scratch manifest: could not create ")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "firstWriteError") (EListLit (ETuple (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "medaka.toml"))) (EBinOp "++" (EBinOp "++" (ELit (LString "[package]\nname = \"")) (EApp (EVar "$core.display") (EFieldAccess (EVar "probe") "spRuntimeDep"))) (ELit (LString "\"\n")))) (ETuple (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "rt.mdk"))) (ELit (LString "export import runtime.*\n"))) (ETuple (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "sys.mdk"))) (ELit (LString "export import env.*\n"))))) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "canonicalOrSelf") (EVar "dir"))))))))))
(DTypeSig false "scratchLibs" (TyFun (TyCon "ScratchProbe") (TyFun (TyCon "String") (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "scratchLibs" ((PVar "probe") (PVar "home") (PVar "g")) (EIf (EFieldAccess (EVar "probe") "spLinks") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "judgedPlanOf") (EApp (EApp (EApp (EVar "PlanSite") (EApp (EVar "buildCc") (ELit LUnit))) (EFieldAccess (EVar "probe") "spTmpDir")) (EVar "home"))) (EVar "g"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "plan")) () (ELet false PWild (EApp (EVar "noteOnce") (EFieldAccess (EVar "plan") "lpNotes")) (EApp (EVar "Ok") (EApp (EApp (EVar "map") (EVar "scratchLibRoot")) (EFieldAccess (EVar "plan") "lpLibs")))))))) (EIf (EVar "otherwise") (EApp (EVar "Ok") (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "printedNotes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "printedNotes" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "noteOnce" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "noteOnce" ((PVar "notes")) (EApp (EApp (EVar "each") (EVar "noteOne")) (EVar "notes")))
(DTypeSig false "noteOne" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "noteOne" ((PVar "note")) (EIf (EApp (EApp (EVar "elem") (EVar "note")) (EUnOp "!" (EVar "printedNotes"))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "printedNotes")) (EBinOp "::" (EVar "note") (EUnOp "!" (EVar "printedNotes"))))) (DoExpr (EApp (EVar "ePutStrLn") (EVar "note"))))))
(DData Public "ScratchManifestError" () ((variant "TargetPackages" (ConPos (TyCon "String"))) (variant "ScratchFailure" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "ScratchManifestError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TargetPackages" (PVar "$der$a0")) (PCon "TargetPackages" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "ScratchFailure" (PVar "$der$a0")) (PCon "ScratchFailure" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ScratchManifestError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "TargetPackages" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "TargetPackages ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "ScratchFailure" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ScratchFailure ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "ScratchProbe" () ((variant "ScratchProbe" (ConNamed (field "spName" (TyCon "String")) (field "spTarget" (TyCon "String")) (field "spRuntimeDep" (TyCon "String")) (field "spTmpDir" (TyCon "String")) (field "spLinks" (TyCon "Bool"))))) ())
(DTypeSig false "scratchDepExists" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Bool"))))
(DFunDef false "scratchDepExists" (PWild (PList)) (EVar "False"))
(DFunDef false "scratchDepExists" ((PVar "wanted") (PCons (PTuple (PVar "name") PWild) (PVar "rest"))) (EBinOp "||" (EBinOp "==" (EVar "name") (EVar "wanted")) (EApp (EApp (EVar "scratchDepExists") (EVar "wanted")) (EVar "rest"))))
(DTypeSig true "scratchManifestText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "scratchManifestText" ((PVar "projectName") (PVar "deps") (PVar "libs")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[project]\nname = \"")) (EVar "projectName") (ELit (LString "\"\n")) (EApp (EApp (EVar "renderScratchSection") (ELit (LString "dependencies"))) (EApp (EApp (EVar "map") (EVar "scratchLine")) (EVar "deps"))) (EApp (EApp (EVar "renderScratchSection") (ELit (LString "foreign-libraries"))) (EApp (EApp (EVar "map") (EVar "scratchLine")) (EVar "libs"))))))
(DTypeSig false "renderScratchSection" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "renderScratchSection" (PWild (PList)) (ELit (LString "")))
(DFunDef false "renderScratchSection" ((PVar "title") (PVar "lines")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\n[")) (EVar "title") (ELit (LString "]\n")) (EApp (EVar "joinNl") (EVar "lines")) (ELit (LString "\n")))))
(DTypeSig false "scratchLine" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "scratchLine" ((PTuple (PVar "name") (PVar "value"))) (EApp (EApp (EVar "keyValueLine") (EVar "name")) (EVar "value")))
(DTypeSig false "scratchLibRoot" (TyFun (TyCon "ForeignLib") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "scratchLibRoot" ((PVar "lib")) (ETuple (EFieldAccess (EVar "lib") "flName") (EIf (EBinOp "==" (EFieldAccess (EVar "lib") "flDir") (ELit (LString ""))) (ELit (LString "")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "lib") "flDir")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedStdlib" false))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "buildCc" false))))
(DUse false (UseGroup ("driver" "build_output") ((mem "firstWriteError" false))))
(DUse false (UseGroup ("driver" "link_inputs") ((mem "targetGraph" false) (mem "PlanSite" true) (mem "judgedPlanOf" false))))
(DUse false (UseGroup ("fs") ((mem "makeDirAll" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "findProjectRootOrSelf" false) (mem "readDeps" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageGraph" false) (mem "entryDirOf" false))))
(DUse false (UseGroup ("driver" "link_libraries") ((mem "ForeignLib" true))))
(DUse false (UseGroup ("support" "manifest") ((mem "keyValueLine" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DTypeSig true "scratchProbeManifest" (TyFun (TyCon "ScratchProbe") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ScratchManifestError")) (TyCon "String")))))
(DFunDef false "scratchProbeManifest" ((PVar "probe")) (EBlock (DoLet false false (PVar "stdlib") (EApp (EVar "installedStdlib") (ELit LUnit))) (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOf") (EVar "stdlib")) (EFieldAccess (EVar "probe") "spTarget"))) (DoLet false false (PVar "targetRoot") (EApp (EVar "canonicalOrSelf") (EApp (EVar "findProjectRootOrSelf") (EVar "home")))) (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EVar "targetRoot"))) (DoExpr (EIf (EApp (EApp (EVar "scratchDepExists") (EFieldAccess (EVar "probe") "spRuntimeDep")) (EVar "deps")) (EApp (EVar "Err") (EApp (EVar "ScratchFailure") (EBinOp "++" (EBinOp "++" (ELit (LString "native probe scratch manifest: target dependency name ")) (EFieldAccess (EVar "probe") "spRuntimeDep")) (ELit (LString " is already declared"))))) (EMatch (EApp (EApp (EVar "targetGraph") (EVar "stdlib")) (EFieldAccess (EVar "probe") "spTarget")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EVar "TargetPackages") (EVar "fault")))) (arm (PCon "Ok" (PVar "g")) () (EMatch (EApp (EApp (EApp (EVar "scratchLibs") (EVar "probe")) (EVar "home")) (EVar "g")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EVar "TargetPackages") (EVar "why")))) (arm (PCon "Ok" (PVar "libs")) () (EMatch (EApp (EVar "writeProbeShim") (EVar "probe")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EVar "ScratchFailure") (EVar "why")))) (arm (PCon "Ok" (PVar "shimDir")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "scratchManifestText") (EFieldAccess (EVar "probe") "spName")) (EBinOp "++" (EVar "deps") (EListLit (ETuple (EFieldAccess (EVar "probe") "spRuntimeDep") (EVar "shimDir"))))) (EVar "libs")))))))))))))
(DTypeSig false "writeProbeShim" (TyFun (TyCon "ScratchProbe") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "writeProbeShim" ((PVar "probe")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "probe") "spTmpDir")) (EFieldAccess (EVar "probe") "spRuntimeDep"))) (DoExpr (EMatch (EApp (EVar "makeDirAll") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "native probe scratch manifest: could not create ")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "firstWriteError") (EListLit (ETuple (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "medaka.toml"))) (EBinOp "++" (EBinOp "++" (ELit (LString "[package]\nname = \"")) (EApp (EVar "$core.display") (EFieldAccess (EVar "probe") "spRuntimeDep"))) (ELit (LString "\"\n")))) (ETuple (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "rt.mdk"))) (ELit (LString "export import runtime.*\n"))) (ETuple (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "sys.mdk"))) (ELit (LString "export import env.*\n"))))) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "canonicalOrSelf") (EVar "dir"))))))))))
(DTypeSig false "scratchLibs" (TyFun (TyCon "ScratchProbe") (TyFun (TyCon "String") (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "scratchLibs" ((PVar "probe") (PVar "home") (PVar "g")) (EIf (EFieldAccess (EVar "probe") "spLinks") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "judgedPlanOf") (EApp (EApp (EApp (EVar "PlanSite") (EApp (EVar "buildCc") (ELit LUnit))) (EFieldAccess (EVar "probe") "spTmpDir")) (EVar "home"))) (EVar "g"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "plan")) () (ELet false PWild (EApp (EVar "noteOnce") (EFieldAccess (EVar "plan") "lpNotes")) (EApp (EVar "Ok") (EApp (EApp (EMethodRef "map") (EVar "scratchLibRoot")) (EFieldAccess (EVar "plan") "lpLibs")))))))) (EIf (EVar "otherwise") (EApp (EVar "Ok") (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "printedNotes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "printedNotes" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "noteOnce" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "noteOnce" ((PVar "notes")) (EApp (EApp (EDictApp "each") (EVar "noteOne")) (EVar "notes")))
(DTypeSig false "noteOne" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "noteOne" ((PVar "note")) (EIf (EApp (EApp (EDictApp "elem") (EVar "note")) (EUnOp "!" (EVar "printedNotes"))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "printedNotes")) (EBinOp "::" (EVar "note") (EUnOp "!" (EVar "printedNotes"))))) (DoExpr (EApp (EVar "ePutStrLn") (EVar "note"))))))
(DData Public "ScratchManifestError" () ((variant "TargetPackages" (ConPos (TyCon "String"))) (variant "ScratchFailure" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "ScratchManifestError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TargetPackages" (PVar "$der$a0")) (PCon "TargetPackages" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "ScratchFailure" (PVar "$der$a0")) (PCon "ScratchFailure" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ScratchManifestError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "TargetPackages" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "TargetPackages ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "ScratchFailure" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ScratchFailure ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "ScratchProbe" () ((variant "ScratchProbe" (ConNamed (field "spName" (TyCon "String")) (field "spTarget" (TyCon "String")) (field "spRuntimeDep" (TyCon "String")) (field "spTmpDir" (TyCon "String")) (field "spLinks" (TyCon "Bool"))))) ())
(DTypeSig false "scratchDepExists" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Bool"))))
(DFunDef false "scratchDepExists" (PWild (PList)) (EVar "False"))
(DFunDef false "scratchDepExists" ((PVar "wanted") (PCons (PTuple (PVar "name") PWild) (PVar "rest"))) (EBinOp "||" (EBinOp "==" (EVar "name") (EVar "wanted")) (EApp (EApp (EVar "scratchDepExists") (EVar "wanted")) (EVar "rest"))))
(DTypeSig true "scratchManifestText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "scratchManifestText" ((PVar "projectName") (PVar "deps") (PVar "libs")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[project]\nname = \"")) (EVar "projectName") (ELit (LString "\"\n")) (EApp (EApp (EVar "renderScratchSection") (ELit (LString "dependencies"))) (EApp (EApp (EMethodRef "map") (EVar "scratchLine")) (EVar "deps"))) (EApp (EApp (EVar "renderScratchSection") (ELit (LString "foreign-libraries"))) (EApp (EApp (EMethodRef "map") (EVar "scratchLine")) (EVar "libs"))))))
(DTypeSig false "renderScratchSection" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "renderScratchSection" (PWild (PList)) (ELit (LString "")))
(DFunDef false "renderScratchSection" ((PVar "title") (PVar "lines")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\n[")) (EVar "title") (ELit (LString "]\n")) (EApp (EVar "joinNl") (EVar "lines")) (ELit (LString "\n")))))
(DTypeSig false "scratchLine" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "scratchLine" ((PTuple (PVar "name") (PVar "value"))) (EApp (EApp (EVar "keyValueLine") (EVar "name")) (EVar "value")))
(DTypeSig false "scratchLibRoot" (TyFun (TyCon "ForeignLib") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "scratchLibRoot" ((PVar "lib")) (ETuple (EFieldAccess (EVar "lib") "flName") (EIf (EBinOp "==" (EFieldAccess (EVar "lib") "flDir") (ELit (LString ""))) (ELit (LString "")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "lib") "flDir")))))
