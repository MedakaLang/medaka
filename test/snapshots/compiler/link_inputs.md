# META
source_lines=196
stages=DESUGAR,MARK
# SOURCE
-- The packages and foreign libraries of a build, judged before its emitter runs.

import driver.build_request.{BuildPaths(..), BuildRun(..)}
import driver.clang_flags.{probeClang, clangMissingError}
import driver.build_output.{couldNotWrite}
import support.diag_codes.{DiagCode(..)}
import support.util.{joinWith}
import driver.load_error.{codedLoadErrorMessage}
import driver.load_graph.{packageGraphOfTyped}
import driver.search_roots.{targetSearchRoots}
import driver.package_graph.{PackageGraph, graphPackages}
import driver.link_libraries.{
  ForeignLib(..), LinkPlan(..), OtherLine(..), Remedy(..), emptyLinkPlan,
  linkPlanOf
}
import support.manifest.{keyValueLine}
import support.path.{joinPath}
import driver.front_gate.{GateAsk}

-- Where a build's entry lies: the stdlib directory, the entry's absolute path,
-- and the directory its package is found from.
public export data EntryPlace = EntryPlace {
  epStdlibDir : String,
  epInput : String,
  epHome : String,
}

-- What `build` judges before any target-specific step, on either target: the
-- graph of the packages, with every key of their manifests (`site-root` and
-- `[foreign-libraries]` among them), for a `build` whose emitter child runs the
-- front gate ([frontGate] `Some`).  A fault is the status `check` prints for
-- it, and ends the build.  The `--json` route leaves it to the child, whose
-- envelope carries it (`R-PACKAGE-MANIFEST`): printing it here would turn it
-- into `R-BUILD-FAILED`.  `Ok None` = no graph to plan from.
export
judgedFirst : Option GateAsk ->
  EntryPlace ->
  <IO> Result String (Option PackageGraph)
judgedFirst None _ = Ok None
judgedFirst (Some ask) place = match targetGraph place.epStdlibDir place.epInput
  Err fault => if ask.askDiagJson then Ok None else Err fault
  Ok g => Ok (Some g)

-- The package graph of the entry [input] over the roots a build of it searches,
-- or the fault's text.
export
targetGraph : String -> String -> <IO> Result String PackageGraph
targetGraph stdlibDir input =
  match packageGraphOfTyped (targetSearchRoots stdlibDir input) input
    Err fault => Err (codedLoadErrorMessage fault)
    Ok (_, g) => Ok g

-- The libraries a native build of the entry [input] links, in link order, or
-- the fault of its packages.
export
linkedLibraries : String -> String -> <IO> Result String (List ForeignLib)
linkedLibraries stdlibDir input = do
  g <- targetGraph stdlibDir input
  (_, plan) <- planOfGraph "" g
  Ok plan.lpLibs

-- The directory of the build's root package, which the provenance stamp reads,
-- and the plan of the link.  A library the linker does not find is its own
-- error; a line that cannot name a library or a directory is the graph's fault,
-- and the plan's own reading of it is a refusal the graph has already made.
--
-- A build with no front gate is a native test engine's probe, built in a
-- scratch project whose manifest `scratchProbeManifest` wrote the target's
-- libraries into: its plan is read here and judged nothing more.  It is the
-- front gate that selects this route, not the absence of a graph: the `--json`
-- route's `Ok None` leaves a fault of the packages to its child.
export
linkInputsOf : BuildRun -> EntryPlace -> <IO> Result String (String, LinkPlan)
linkInputsOf run place
  | isNone run.brGate = do
    g <- targetGraph place.epStdlibDir place.epInput
    planOfGraph place.epHome g
  | otherwise = match judgedFirst run.brGate place
    Err status => Err status
    -- The `--json` route leaves a fault of the packages to its child.
    Ok None => Ok (place.epHome, emptyLinkPlan)
    Ok (Some g) =>
      let site = PlanSite run.brPaths.bpCc run.brTmpDir place.epHome
      judgedPlanOf site g

-- The root package's directory and the libraries of the link of the packages
-- [g]; [home] stands for a graph with no root.
planOfGraph : String -> PackageGraph -> <IO> Result String (String, LinkPlan)
planOfGraph home g =
  let root = match graphPackages g
    r :: _ => r
    [] => home
  match linkPlanOf g
    Err why => Err "error: \{why}"
    Ok plan => Ok (root, plan)

-- Where a plan's libraries are probed: the C compiler, the scratch directory it
-- probes in, and the directory standing for a graph with no root.
public export data PlanSite = PlanSite {
  psCc : String,
  psTmpDir : String,
  psHome : String,
}

-- `planOfGraph`, with each library probed at [site].
export
judgedPlanOf : PlanSite -> PackageGraph -> <IO> Result String (String, LinkPlan)
judgedPlanOf site g = do
  (root, plan) <- planOfGraph site.psHome g
  let manifest = "\{root}/medaka.toml"
  if not (isEmpty plan.lpLibs) && isNone (probeClang site.psCc) then
    Err (clangMissingError site.psCc)
  else match foreignLibErr site manifest plan.lpLibs
    Some why => Err why
    None => Ok (root, plan)

-- `-L<dir>`/`-l<name>` for each library, in link order.  A library with no
-- search directory contributes `-l<name>` alone.
export
libLinkFlags : List ForeignLib -> List String
libLinkFlags [] = []
libLinkFlags (lib :: rest) =
  let here =
    if lib.flDir == "" then
      ["-l\{lib.flName}"]
    else
      ["-L\{lib.flDir}", "-l\{lib.flName}"]
  here ++ libLinkFlags rest

-- The first library of [libs] the linker does not find, as the build's error, or `None`.
-- Each is asked of the linker itself, with an empty `main` linked against that library
-- alone.  A linker's own words for a missing library differ by platform and arrive mixed
-- with whatever else the real link reports, and its search order (sysroot, `-L`, default
-- directories, multiarch paths) cannot be worked out from here, so neither its error text nor
-- a look at the file system answers this.  [rootManifest] is the root package's manifest.
foreignLibErr : PlanSite -> String -> List ForeignLib -> <IO> Option String
foreignLibErr _ _ [] = None
foreignLibErr site rootManifest libs =
  let probeC = joinPath site.psTmpDir "ffi_lib_probe.c"
  match writeFile probeC "int main(void) { return 0; }\n"
    Err e => Some (couldNotWrite "the foreign-library probe source" e)
    Ok _ => go probeC libs
  where
    go _ [] = None
    go probeC (lib :: rest) =
      let probeOut = joinPath site.psTmpDir "ffi_lib_probe.out"
      match (runCommand
        site.psCc
        ([probeC, "-o", probeOut] ++ libLinkFlags [lib]))
        Err e =>
          Some
            "error: could not run \{site.psCc} to check the foreign library `\{lib.flName}`: \{e}"
        -- The probe's own error text gives way to `missingLibMsg`, which names the library, the
        -- manifest line and the directory searched.
        Ok (0, _, _) => go probeC rest
        Ok (_, _, _) => Some (missingLibMsg rootManifest lib)

-- The missing-library diagnostic: names the library, where we looked, the
-- manifest line that declared it, and the edit to the root manifest
-- [rootManifest] that fixes it — instead of clang's bare `ld: library not found
-- for -lfoo`.  A library a dependency declares is searched for in no directory
-- of its own, so the edit is a root line: the dependency's directory spelled
-- from the root project when there is one (`flRemedy`).  Each other dependency
-- line of the name (`flAlso`) is named after it, since the deciding line is
-- not the only one a user may mean to change.
missingLibMsg : String -> ForeignLib -> String
missingLibMsg rootManifest lib =
  let name = lib.flName
  let searched =
    if lib.flDir == "" then
      "the linker's default search path"
    else
      "\{lib.flDir} or on the linker's default search path"
  let pointAt =
    "point the key `\{name}` under [foreign-libraries] in \{rootManifest} at the directory holding it, such as `\{keyValueLine name "vendor/lib"}`"
  let declaredAt =
    "it is declared at \{lib.flManifest}:\{intToString lib.flLine}"
  let fix =
    if lib.flManifest == rootManifest then
      pointAt
    else match lib.flRemedy
      NoRemedy => "\{declaredAt}; \{pointAt}"
      CacheEntry =>
        "\{declaredAt}, a package in the package cache, whose directory is not yours to point into; \{pointAt}"
      WriteDir dir =>
        "\{declaredAt}, whose directory is not searched; write `\{keyValueLine name dir}` under [foreign-libraries] in \{rootManifest}"
  "error [\{BFfiLibNotFound}]: foreign library `\{name}` not found in \{searched}; \{fix}\{joinWith "" (map alsoClause lib.flAlso)}"

-- `; it is also declared at <manifest>:<line> (`dir`)`, the directory left out
-- when the line wrote none.
alsoClause : OtherLine -> String
alsoClause o =
  let dir = match o.olDir
    None => ""
    Some d => " (`\{d}`)"
  "; it is also declared at \{o.olManifest}:\{intToString o.olLine}\{dir}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildPaths" true) (mem "BuildRun" true))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "probeClang" false) (mem "clangMissingError" false))))
(DUse false (UseGroup ("driver" "build_output") ((mem "couldNotWrite" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "codedLoadErrorMessage" false))))
(DUse false (UseGroup ("driver" "load_graph") ((mem "packageGraphOfTyped" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageGraph" false) (mem "graphPackages" false))))
(DUse false (UseGroup ("driver" "link_libraries") ((mem "ForeignLib" true) (mem "LinkPlan" true) (mem "OtherLine" true) (mem "Remedy" true) (mem "emptyLinkPlan" false) (mem "linkPlanOf" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "keyValueLine" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" false))))
(DData Public "EntryPlace" () ((variant "EntryPlace" (ConNamed (field "epStdlibDir" (TyCon "String")) (field "epInput" (TyCon "String")) (field "epHome" (TyCon "String"))))) ())
(DTypeSig true "judgedFirst" (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyFun (TyCon "EntryPlace") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "PackageGraph")))))))
(DFunDef false "judgedFirst" ((PCon "None") PWild) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "judgedFirst" ((PCon "Some" (PVar "ask")) (PVar "place")) (EMatch (EApp (EApp (EVar "targetGraph") (EFieldAccess (EVar "place") "epStdlibDir")) (EFieldAccess (EVar "place") "epInput")) (arm (PCon "Err" (PVar "fault")) () (EIf (EFieldAccess (EVar "ask") "askDiagJson") (EApp (EVar "Ok") (EVar "None")) (EApp (EVar "Err") (EVar "fault")))) (arm (PCon "Ok" (PVar "g")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "g"))))))
(DTypeSig true "targetGraph" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageGraph"))))))
(DFunDef false "targetGraph" ((PVar "stdlibDir") (PVar "input")) (EMatch (EApp (EApp (EVar "packageGraphOfTyped") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "input"))) (EVar "input")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EVar "codedLoadErrorMessage") (EVar "fault")))) (arm (PCon "Ok" (PTuple PWild (PVar "g"))) () (EApp (EVar "Ok") (EVar "g")))))
(DTypeSig true "linkedLibraries" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ForeignLib")))))))
(DFunDef false "linkedLibraries" ((PVar "stdlibDir") (PVar "input")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "targetGraph") (EVar "stdlibDir")) (EVar "input"))) (ELam ((PVar "g")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "planOfGraph") (ELit (LString ""))) (EVar "g"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "plan")) () (EApp (EVar "Ok") (EFieldAccess (EVar "plan") "lpLibs")))))))))
(DTypeSig true "linkInputsOf" (TyFun (TyCon "BuildRun") (TyFun (TyCon "EntryPlace") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LinkPlan")))))))
(DFunDef false "linkInputsOf" ((PVar "run") (PVar "place")) (EIf (EApp (EVar "isNone") (EFieldAccess (EVar "run") "brGate")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "targetGraph") (EFieldAccess (EVar "place") "epStdlibDir")) (EFieldAccess (EVar "place") "epInput"))) (ELam ((PVar "g")) (EApp (EApp (EVar "planOfGraph") (EFieldAccess (EVar "place") "epHome")) (EVar "g")))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "judgedFirst") (EFieldAccess (EVar "run") "brGate")) (EVar "place")) (arm (PCon "Err" (PVar "status")) () (EApp (EVar "Err") (EVar "status"))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Ok") (ETuple (EFieldAccess (EVar "place") "epHome") (EVar "emptyLinkPlan")))) (arm (PCon "Ok" (PCon "Some" (PVar "g"))) () (EBlock (DoLet false false (PVar "site") (EApp (EApp (EApp (EVar "PlanSite") (EFieldAccess (EFieldAccess (EVar "run") "brPaths") "bpCc")) (EFieldAccess (EVar "run") "brTmpDir")) (EFieldAccess (EVar "place") "epHome"))) (DoExpr (EApp (EApp (EVar "judgedPlanOf") (EVar "site")) (EVar "g")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "planOfGraph" (TyFun (TyCon "String") (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LinkPlan")))))))
(DFunDef false "planOfGraph" ((PVar "home") (PVar "g")) (EBlock (DoLet false false (PVar "root") (EMatch (EApp (EVar "graphPackages") (EVar "g")) (arm (PCons (PVar "r") PWild) () (EVar "r")) (arm (PList) () (EVar "home")))) (DoExpr (EMatch (EApp (EVar "linkPlanOf") (EVar "g")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "plan")) () (EApp (EVar "Ok") (ETuple (EVar "root") (EVar "plan"))))))))
(DData Public "PlanSite" () ((variant "PlanSite" (ConNamed (field "psCc" (TyCon "String")) (field "psTmpDir" (TyCon "String")) (field "psHome" (TyCon "String"))))) ())
(DTypeSig true "judgedPlanOf" (TyFun (TyCon "PlanSite") (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LinkPlan")))))))
(DFunDef false "judgedPlanOf" ((PVar "site") (PVar "g")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "planOfGraph") (EFieldAccess (EVar "site") "psHome")) (EVar "g"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "root") (PVar "plan")) () (ELet false (PVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml"))) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "plan") "lpLibs"))) (EApp (EVar "isNone") (EApp (EVar "probeClang") (EFieldAccess (EVar "site") "psCc")))) (EApp (EVar "Err") (EApp (EVar "clangMissingError") (EFieldAccess (EVar "site") "psCc"))) (EMatch (EApp (EApp (EApp (EVar "foreignLibErr") (EVar "site")) (EVar "manifest")) (EFieldAccess (EVar "plan") "lpLibs")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Err") (EVar "why"))) (arm (PCon "None") () (EApp (EVar "Ok") (ETuple (EVar "root") (EVar "plan"))))))))))))
(DTypeSig true "libLinkFlags" (TyFun (TyApp (TyCon "List") (TyCon "ForeignLib")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "libLinkFlags" ((PList)) (EListLit))
(DFunDef false "libLinkFlags" ((PCons (PVar "lib") (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EIf (EBinOp "==" (EFieldAccess (EVar "lib") "flDir") (ELit (LString ""))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "-l")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flName"))) (ELit (LString "")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "-L")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flDir"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "-l")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flName"))) (ELit (LString "")))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EVar "libLinkFlags") (EVar "rest"))))))
(DTypeSig false "foreignLibErr" (TyFun (TyCon "PlanSite") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ForeignLib")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "foreignLibErr" (PWild PWild (PList)) (EVar "None"))
(DFunDef false "foreignLibErr" ((PVar "site") (PVar "rootManifest") (PVar "libs")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "None")) (clause ((PVar "probeC") (PCons (PVar "lib") (PVar "rest"))) (EBlock (DoLet false false (PVar "probeOut") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "site") "psTmpDir")) (ELit (LString "ffi_lib_probe.out")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (EFieldAccess (EVar "site") "psCc")) (EBinOp "++" (EListLit (EVar "probeC") (ELit (LString "-o")) (EVar "probeOut")) (EApp (EVar "libLinkFlags") (EListLit (EVar "lib"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "site") "psCc"))) (ELit (LString " to check the foreign library `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flName"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EApp (EVar "go") (EVar "probeC")) (EVar "rest"))) (arm (PCon "Ok" (PTuple PWild PWild PWild)) () (EApp (EVar "Some") (EApp (EApp (EVar "missingLibMsg") (EVar "rootManifest")) (EVar "lib")))))))))) (EBlock (DoLet false false (PVar "probeC") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "site") "psTmpDir")) (ELit (LString "ffi_lib_probe.c")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "probeC")) (ELit (LString "int main(void) { return 0; }\n"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "the foreign-library probe source"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "go") (EVar "probeC")) (EVar "libs"))))))))
(DTypeSig false "missingLibMsg" (TyFun (TyCon "String") (TyFun (TyCon "ForeignLib") (TyCon "String"))))
(DFunDef false "missingLibMsg" ((PVar "rootManifest") (PVar "lib")) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EVar "lib") "flName")) (DoLet false false (PVar "searched") (EIf (EBinOp "==" (EFieldAccess (EVar "lib") "flDir") (ELit (LString ""))) (ELit (LString "the linker's default search path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flDir"))) (ELit (LString " or on the linker's default search path"))))) (DoLet false false (PVar "pointAt") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "point the key `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` under [foreign-libraries] in "))) (EApp (EVar "$core.display") (EVar "rootManifest"))) (ELit (LString " at the directory holding it, such as `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "name")) (ELit (LString "vendor/lib"))))) (ELit (LString "`")))) (DoLet false false (PVar "declaredAt") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "it is declared at ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "lib") "flLine")))) (ELit (LString "")))) (DoLet false false (PVar "fix") (EIf (EBinOp "==" (EFieldAccess (EVar "lib") "flManifest") (EVar "rootManifest")) (EVar "pointAt") (EMatch (EFieldAccess (EVar "lib") "flRemedy") (arm (PCon "NoRemedy") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "declaredAt"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "pointAt"))) (ELit (LString "")))) (arm (PCon "CacheEntry") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "declaredAt"))) (ELit (LString ", a package in the package cache, whose directory is not yours to point into; "))) (EApp (EVar "$core.display") (EVar "pointAt"))) (ELit (LString "")))) (arm (PCon "WriteDir" (PVar "dir")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "declaredAt"))) (ELit (LString ", whose directory is not searched; write `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "name")) (EVar "dir")))) (ELit (LString "` under [foreign-libraries] in "))) (EApp (EVar "$core.display") (EVar "rootManifest"))) (ELit (LString ""))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error [")) (EApp (EVar "$core.display") (EVar "BFfiLibNotFound"))) (ELit (LString "]: foreign library `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` not found in "))) (EApp (EVar "$core.display") (EVar "searched"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "fix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "alsoClause")) (EFieldAccess (EVar "lib") "flAlso"))))) (ELit (LString ""))))))
(DTypeSig false "alsoClause" (TyFun (TyCon "OtherLine") (TyCon "String")))
(DFunDef false "alsoClause" ((PVar "o")) (EBlock (DoLet false false (PVar "dir") (EMatch (EFieldAccess (EVar "o") "olDir") (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PVar "d")) () (EBinOp "++" (EBinOp "++" (ELit (LString " (`")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "`)")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; it is also declared at ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "o") "olManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "o") "olLine")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ""))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildPaths" true) (mem "BuildRun" true))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "probeClang" false) (mem "clangMissingError" false))))
(DUse false (UseGroup ("driver" "build_output") ((mem "couldNotWrite" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "codedLoadErrorMessage" false))))
(DUse false (UseGroup ("driver" "load_graph") ((mem "packageGraphOfTyped" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageGraph" false) (mem "graphPackages" false))))
(DUse false (UseGroup ("driver" "link_libraries") ((mem "ForeignLib" true) (mem "LinkPlan" true) (mem "OtherLine" true) (mem "Remedy" true) (mem "emptyLinkPlan" false) (mem "linkPlanOf" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "keyValueLine" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" false))))
(DData Public "EntryPlace" () ((variant "EntryPlace" (ConNamed (field "epStdlibDir" (TyCon "String")) (field "epInput" (TyCon "String")) (field "epHome" (TyCon "String"))))) ())
(DTypeSig true "judgedFirst" (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyFun (TyCon "EntryPlace") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "PackageGraph")))))))
(DFunDef false "judgedFirst" ((PCon "None") PWild) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "judgedFirst" ((PCon "Some" (PVar "ask")) (PVar "place")) (EMatch (EApp (EApp (EVar "targetGraph") (EFieldAccess (EVar "place") "epStdlibDir")) (EFieldAccess (EVar "place") "epInput")) (arm (PCon "Err" (PVar "fault")) () (EIf (EFieldAccess (EVar "ask") "askDiagJson") (EApp (EVar "Ok") (EVar "None")) (EApp (EVar "Err") (EVar "fault")))) (arm (PCon "Ok" (PVar "g")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "g"))))))
(DTypeSig true "targetGraph" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageGraph"))))))
(DFunDef false "targetGraph" ((PVar "stdlibDir") (PVar "input")) (EMatch (EApp (EApp (EVar "packageGraphOfTyped") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "input"))) (EVar "input")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EVar "codedLoadErrorMessage") (EVar "fault")))) (arm (PCon "Ok" (PTuple PWild (PVar "g"))) () (EApp (EVar "Ok") (EVar "g")))))
(DTypeSig true "linkedLibraries" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ForeignLib")))))))
(DFunDef false "linkedLibraries" ((PVar "stdlibDir") (PVar "input")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "targetGraph") (EVar "stdlibDir")) (EVar "input"))) (ELam ((PVar "g")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "planOfGraph") (ELit (LString ""))) (EVar "g"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "plan")) () (EApp (EVar "Ok") (EFieldAccess (EVar "plan") "lpLibs")))))))))
(DTypeSig true "linkInputsOf" (TyFun (TyCon "BuildRun") (TyFun (TyCon "EntryPlace") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LinkPlan")))))))
(DFunDef false "linkInputsOf" ((PVar "run") (PVar "place")) (EIf (EApp (EVar "isNone") (EFieldAccess (EVar "run") "brGate")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "targetGraph") (EFieldAccess (EVar "place") "epStdlibDir")) (EFieldAccess (EVar "place") "epInput"))) (ELam ((PVar "g")) (EApp (EApp (EVar "planOfGraph") (EFieldAccess (EVar "place") "epHome")) (EVar "g")))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "judgedFirst") (EFieldAccess (EVar "run") "brGate")) (EVar "place")) (arm (PCon "Err" (PVar "status")) () (EApp (EVar "Err") (EVar "status"))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Ok") (ETuple (EFieldAccess (EVar "place") "epHome") (EVar "emptyLinkPlan")))) (arm (PCon "Ok" (PCon "Some" (PVar "g"))) () (EBlock (DoLet false false (PVar "site") (EApp (EApp (EApp (EVar "PlanSite") (EFieldAccess (EFieldAccess (EVar "run") "brPaths") "bpCc")) (EFieldAccess (EVar "run") "brTmpDir")) (EFieldAccess (EVar "place") "epHome"))) (DoExpr (EApp (EApp (EVar "judgedPlanOf") (EVar "site")) (EVar "g")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "planOfGraph" (TyFun (TyCon "String") (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LinkPlan")))))))
(DFunDef false "planOfGraph" ((PVar "home") (PVar "g")) (EBlock (DoLet false false (PVar "root") (EMatch (EApp (EVar "graphPackages") (EVar "g")) (arm (PCons (PVar "r") PWild) () (EVar "r")) (arm (PList) () (EVar "home")))) (DoExpr (EMatch (EApp (EVar "linkPlanOf") (EVar "g")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "plan")) () (EApp (EVar "Ok") (ETuple (EVar "root") (EVar "plan"))))))))
(DData Public "PlanSite" () ((variant "PlanSite" (ConNamed (field "psCc" (TyCon "String")) (field "psTmpDir" (TyCon "String")) (field "psHome" (TyCon "String"))))) ())
(DTypeSig true "judgedPlanOf" (TyFun (TyCon "PlanSite") (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LinkPlan")))))))
(DFunDef false "judgedPlanOf" ((PVar "site") (PVar "g")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "planOfGraph") (EFieldAccess (EVar "site") "psHome")) (EVar "g"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "root") (PVar "plan")) () (ELet false (PVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml"))) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "plan") "lpLibs"))) (EApp (EVar "isNone") (EApp (EVar "probeClang") (EFieldAccess (EVar "site") "psCc")))) (EApp (EVar "Err") (EApp (EVar "clangMissingError") (EFieldAccess (EVar "site") "psCc"))) (EMatch (EApp (EApp (EApp (EVar "foreignLibErr") (EVar "site")) (EVar "manifest")) (EFieldAccess (EVar "plan") "lpLibs")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Err") (EVar "why"))) (arm (PCon "None") () (EApp (EVar "Ok") (ETuple (EVar "root") (EVar "plan"))))))))))))
(DTypeSig true "libLinkFlags" (TyFun (TyApp (TyCon "List") (TyCon "ForeignLib")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "libLinkFlags" ((PList)) (EListLit))
(DFunDef false "libLinkFlags" ((PCons (PVar "lib") (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EIf (EBinOp "==" (EFieldAccess (EVar "lib") "flDir") (ELit (LString ""))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "-l")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flName"))) (ELit (LString "")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "-L")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flDir"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "-l")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flName"))) (ELit (LString "")))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EVar "libLinkFlags") (EVar "rest"))))))
(DTypeSig false "foreignLibErr" (TyFun (TyCon "PlanSite") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ForeignLib")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "foreignLibErr" (PWild PWild (PList)) (EVar "None"))
(DFunDef false "foreignLibErr" ((PVar "site") (PVar "rootManifest") (PVar "libs")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "None")) (clause ((PVar "probeC") (PCons (PVar "lib") (PVar "rest"))) (EBlock (DoLet false false (PVar "probeOut") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "site") "psTmpDir")) (ELit (LString "ffi_lib_probe.out")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (EFieldAccess (EVar "site") "psCc")) (EBinOp "++" (EListLit (EVar "probeC") (ELit (LString "-o")) (EVar "probeOut")) (EApp (EVar "libLinkFlags") (EListLit (EVar "lib"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "site") "psCc"))) (ELit (LString " to check the foreign library `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flName"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EApp (EVar "go") (EVar "probeC")) (EVar "rest"))) (arm (PCon "Ok" (PTuple PWild PWild PWild)) () (EApp (EVar "Some") (EApp (EApp (EVar "missingLibMsg") (EVar "rootManifest")) (EVar "lib")))))))))) (EBlock (DoLet false false (PVar "probeC") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "site") "psTmpDir")) (ELit (LString "ffi_lib_probe.c")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "probeC")) (ELit (LString "int main(void) { return 0; }\n"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "the foreign-library probe source"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "go") (EVar "probeC")) (EVar "libs"))))))))
(DTypeSig false "missingLibMsg" (TyFun (TyCon "String") (TyFun (TyCon "ForeignLib") (TyCon "String"))))
(DFunDef false "missingLibMsg" ((PVar "rootManifest") (PVar "lib")) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EVar "lib") "flName")) (DoLet false false (PVar "searched") (EIf (EBinOp "==" (EFieldAccess (EVar "lib") "flDir") (ELit (LString ""))) (ELit (LString "the linker's default search path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flDir"))) (ELit (LString " or on the linker's default search path"))))) (DoLet false false (PVar "pointAt") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "point the key `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` under [foreign-libraries] in "))) (EApp (EVar "$core.display") (EVar "rootManifest"))) (ELit (LString " at the directory holding it, such as `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "name")) (ELit (LString "vendor/lib"))))) (ELit (LString "`")))) (DoLet false false (PVar "declaredAt") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "it is declared at ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "lib") "flLine")))) (ELit (LString "")))) (DoLet false false (PVar "fix") (EIf (EBinOp "==" (EFieldAccess (EVar "lib") "flManifest") (EVar "rootManifest")) (EVar "pointAt") (EMatch (EFieldAccess (EVar "lib") "flRemedy") (arm (PCon "NoRemedy") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "declaredAt"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "pointAt"))) (ELit (LString "")))) (arm (PCon "CacheEntry") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "declaredAt"))) (ELit (LString ", a package in the package cache, whose directory is not yours to point into; "))) (EApp (EVar "$core.display") (EVar "pointAt"))) (ELit (LString "")))) (arm (PCon "WriteDir" (PVar "dir")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "declaredAt"))) (ELit (LString ", whose directory is not searched; write `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "name")) (EVar "dir")))) (ELit (LString "` under [foreign-libraries] in "))) (EApp (EVar "$core.display") (EVar "rootManifest"))) (ELit (LString ""))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error [")) (EApp (EVar "$core.display") (EVar "BFfiLibNotFound"))) (ELit (LString "]: foreign library `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` not found in "))) (EApp (EVar "$core.display") (EVar "searched"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "fix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "alsoClause")) (EFieldAccess (EVar "lib") "flAlso"))))) (ELit (LString ""))))))
(DTypeSig false "alsoClause" (TyFun (TyCon "OtherLine") (TyCon "String")))
(DFunDef false "alsoClause" ((PVar "o")) (EBlock (DoLet false false (PVar "dir") (EMatch (EFieldAccess (EVar "o") "olDir") (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PVar "d")) () (EBinOp "++" (EBinOp "++" (ELit (LString " (`")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "`)")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; it is also declared at ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "o") "olManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "o") "olLine")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ""))))))
