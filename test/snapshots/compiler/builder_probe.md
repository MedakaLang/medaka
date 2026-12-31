# META
source_lines=126
stages=DESUGAR,MARK
# SOURCE
-- The builder of a development tree, and whether it emits a program of that tree.

import driver.build_request.{BuildPaths(..), BuildOptions(..)}
import driver.prelude_object.{preludeObjOf}
import support.util.{envOr, splitOnChar}
import string.{chars, splitOnce, startsWith}
import support.ordmap.{omKeys, omLookup}
import driver.interface_files.{preludeCompilerEnv}
import driver.search_roots.{findProjectRoot}
import driver.project_manifest.{manifestSiteRoot}
import driver.package_graph.{entryDirOf}
import support.path.{joinPath, canonicalOrSelf}
import types.target_profile.{targetProfileEnv}
import driver.emit_child.{standInRows}

-- A development tree's `medaka` is linked from units its builder emitted
-- (`test/build_native_medaka.sh`), and a store holds them.  The probe of a
-- test of a module of that tree is the same modules and a few more, so the
-- builder emits it too, under the environment the build gave it: every unit
-- the build made is found, with the object the last probe compiled of it, and
-- only the test's own modules are lowered.  The verdict on the test's source
-- is the one the test verb's own gate gave.  The probe's machine code is the
-- builder's, as the tree's `medaka` is.
public export data BuilderProbe = BuilderProbe {
  bbEmitter : String,
  -- the arguments of the `env` that runs it: what it unsets, then what it sets
  bbEnv : List String,
}

-- The file the build leaves beside its builder: the environment it emitted the
-- compiler's units under, a `NAME=value` a line.
builderEnvFile : String
builderEnvFile = "probe.env"

-- `MEDAKA_TEST_BUILDER=0` has every probe built whole by this compiler's own
-- emitter.
builderProbeEnv : String
builderProbeEnv = "MEDAKA_TEST_BUILDER"

-- `MEDAKA_BUILD_BUILDER=1` has `medaka build` hand a program to the builder
-- where a probe would be handed to it.  A build says so itself: its program
-- may be the thing under test, and then the tree's own emitter is what the
-- test is of.  `test/build_oracles.sh` sets it for the oracles, which are
-- programs over the compiler's own modules that a gate runs and does not
-- compare the machine code of.
export
builderBuildEnv : String
builderBuildEnv = "MEDAKA_BUILD_BUILDER"

-- The builder a probe built under [options] is emitted by, when there is one.
export
builderProbe : BuildPaths -> BuildOptions -> <IO> Option BuilderProbe
builderProbe paths options = builderOf paths options (probeTarget options)

-- The builder the program that stands for the file [target] is emitted by,
-- when there is one: nothing in the environment chose an emitter or a way to
-- split the program, the tree holds a builder and the environment of its last
-- emission, and the file's project names its trap sites from the tree's
-- root, as the build names the compiler's.  Under any other root a module's
-- unit would be another than the build's, kept under a name only this path
-- gives.  A program built to hold itself reads the same units: the profile is
-- in the entry's unit alone (`tools.unit_run.KeyConfig`).
export
builderOf : BuildPaths ->
  BuildOptions ->
  Option String ->
  <IO> Option BuilderProbe
builderOf paths options target =
  let root = paths.bpRoot
  let dir = joinPath (joinPath root ".medaka") "builder"
  let emitter = joinPath dir "medaka_emitter"
  let chosen =
    envOr "MEDAKA_EMITTER" "" /= ""
      || envOr "MEDAKA_BUILD_UNITS" "" /= ""
      || envOr builderProbeEnv "" == "0"
      || envOr "MEDAKA_NO_OBJ_CACHE" "" /= ""
      || preludeObjOf () /= ""
      || options.boKeepIr
  if chosen || not (fileExists emitter) then
    None
  else do
    real <- target
    project <- findProjectRoot (entryDirOf (joinPath root "stdlib") real)
    base <- match manifestSiteRoot project
      Ok (Some rel) => Some (canonicalOrSelf (joinPath project rel))
      _ => None
    text <- toOption (readFile (joinPath dir builderEnvFile))
    let set = filter isBuilderSetting (splitOnChar '\n' text)
    if base == canonicalOrSelf root && not (isEmpty set) then
      Some
        BuilderProbe {
          bbEmitter = emitter,
          -- A probe lowers its own few modules: a second lowering process
          -- costs more than it saves.
          bbEnv =
            ["-u", targetProfileEnv, "-u", preludeCompilerEnv, "MEDAKA_STRICT="]
              ++ set
              ++ ["MEDAKA_UNIT_JOBS=1"],
        }
    else
      None

-- A file the probe built under [options] stands for: the target of a test's
-- own probe, or the first of a group's.
export
probeTarget : BuildOptions -> <IO> Option String
probeTarget options = match (options.boRealTarget, options.boStandIns)
  (Some real, _) => Some real
  (None, Some rowsFile) => do
    text <- toOption (readFile rowsFile)
    rows <- toOption (standInRows text)
    match omKeys rows
      copy :: _ => omLookup copy rows
      [] => None
  (None, None) => None

-- Whether [line] sets a variable of the compiler's own: `env` runs anything
-- else as a command.
isBuilderSetting : String -> Bool
isBuilderSetting line = match splitOnce "=" line
  Some (name, _) =>
    startsWith "MEDAKA_" name
      && all
        (c => c == '_' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9')
        (chars name)
  None => False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildPaths" true) (mem "BuildOptions" true))))
(DUse false (UseGroup ("driver" "prelude_object") ((mem "preludeObjOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "splitOnce" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "preludeCompilerEnv" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRoot" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "manifestSiteRoot" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "targetProfileEnv" false))))
(DUse false (UseGroup ("driver" "emit_child") ((mem "standInRows" false))))
(DData Public "BuilderProbe" () ((variant "BuilderProbe" (ConNamed (field "bbEmitter" (TyCon "String")) (field "bbEnv" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "builderEnvFile" (TyCon "String"))
(DFunDef false "builderEnvFile" () (ELit (LString "probe.env")))
(DTypeSig false "builderProbeEnv" (TyCon "String"))
(DFunDef false "builderProbeEnv" () (ELit (LString "MEDAKA_TEST_BUILDER")))
(DTypeSig true "builderBuildEnv" (TyCon "String"))
(DFunDef false "builderBuildEnv" () (ELit (LString "MEDAKA_BUILD_BUILDER")))
(DTypeSig true "builderProbe" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "BuilderProbe"))))))
(DFunDef false "builderProbe" ((PVar "paths") (PVar "options")) (EApp (EApp (EApp (EVar "builderOf") (EVar "paths")) (EVar "options")) (EApp (EVar "probeTarget") (EVar "options"))))
(DTypeSig true "builderOf" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "BuilderProbe")))))))
(DFunDef false "builderOf" ((PVar "paths") (PVar "options") (PVar "target")) (EBlock (DoLet false false (PVar "root") (EFieldAccess (EVar "paths") "bpRoot")) (DoLet false false (PVar "dir") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString ".medaka")))) (ELit (LString "builder")))) (DoLet false false (PVar "emitter") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "medaka_emitter")))) (DoLet false false (PVar "chosen") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (ELit (LString ""))) (ELit (LString ""))) (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_BUILD_UNITS"))) (ELit (LString ""))) (ELit (LString "")))) (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "builderProbeEnv")) (ELit (LString ""))) (ELit (LString "0")))) (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_OBJ_CACHE"))) (ELit (LString ""))) (ELit (LString "")))) (EBinOp "/=" (EApp (EVar "preludeObjOf") (ELit LUnit)) (ELit (LString "")))) (EFieldAccess (EVar "options") "boKeepIr"))) (DoExpr (EIf (EBinOp "||" (EVar "chosen") (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "emitter")))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EVar "target")) (ELam ((PVar "real")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "findProjectRoot") (EApp (EApp (EVar "entryDirOf") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (EVar "real")))) (ELam ((PVar "project")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "manifestSiteRoot") (EVar "project")) (arm (PCon "Ok" (PCon "Some" (PVar "rel"))) () (EApp (EVar "Some") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "joinPath") (EVar "project")) (EVar "rel"))))) (arm PWild () (EVar "None")))) (ELam ((PVar "base")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "builderEnvFile"))))) (ELam ((PVar "text")) (ELet false (PVar "set") (EApp (EApp (EVar "filter") (EVar "isBuilderSetting")) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\n"))) (EVar "text"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "base") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "set")))) (EApp (EVar "Some") (ERecordCreate "BuilderProbe" ((fa "bbEmitter" (EVar "emitter")) (fa "bbEnv" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "-u")) (EVar "targetProfileEnv") (ELit (LString "-u")) (EVar "preludeCompilerEnv") (ELit (LString "MEDAKA_STRICT="))) (EVar "set")) (EListLit (ELit (LString "MEDAKA_UNIT_JOBS=1")))))))) (EVar "None")))))))))))))))
(DTypeSig true "probeTarget" (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "probeTarget" ((PVar "options")) (EMatch (ETuple (EFieldAccess (EVar "options") "boRealTarget") (EFieldAccess (EVar "options") "boStandIns")) (arm (PTuple (PCon "Some" (PVar "real")) PWild) () (EApp (EVar "Some") (EVar "real"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "rowsFile"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "rowsFile")))) (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EApp (EVar "standInRows") (EVar "text")))) (ELam ((PVar "rows")) (EMatch (EApp (EVar "omKeys") (EVar "rows")) (arm (PCons (PVar "copy") PWild) () (EApp (EApp (EVar "omLookup") (EVar "copy")) (EVar "rows"))) (arm (PList) () (EVar "None")))))))) (arm (PTuple (PCon "None") (PCon "None")) () (EVar "None"))))
(DTypeSig false "isBuilderSetting" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBuilderSetting" ((PVar "line")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "="))) (EVar "line")) (arm (PCon "Some" (PTuple (PVar "name") PWild)) () (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "MEDAKA_"))) (EVar "name")) (EApp (EApp (EVar "all") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "_"))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "A"))) (EBinOp "<=" (EVar "c") (ELit (LChar "Z"))))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9"))))))) (EApp (EVar "chars") (EVar "name"))))) (arm (PCon "None") () (EVar "False"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildPaths" true) (mem "BuildOptions" true))))
(DUse false (UseGroup ("driver" "prelude_object") ((mem "preludeObjOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "splitOnce" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "preludeCompilerEnv" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRoot" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "manifestSiteRoot" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "targetProfileEnv" false))))
(DUse false (UseGroup ("driver" "emit_child") ((mem "standInRows" false))))
(DData Public "BuilderProbe" () ((variant "BuilderProbe" (ConNamed (field "bbEmitter" (TyCon "String")) (field "bbEnv" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "builderEnvFile" (TyCon "String"))
(DFunDef false "builderEnvFile" () (ELit (LString "probe.env")))
(DTypeSig false "builderProbeEnv" (TyCon "String"))
(DFunDef false "builderProbeEnv" () (ELit (LString "MEDAKA_TEST_BUILDER")))
(DTypeSig true "builderBuildEnv" (TyCon "String"))
(DFunDef false "builderBuildEnv" () (ELit (LString "MEDAKA_BUILD_BUILDER")))
(DTypeSig true "builderProbe" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "BuilderProbe"))))))
(DFunDef false "builderProbe" ((PVar "paths") (PVar "options")) (EApp (EApp (EApp (EVar "builderOf") (EVar "paths")) (EVar "options")) (EApp (EVar "probeTarget") (EVar "options"))))
(DTypeSig true "builderOf" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "BuilderProbe")))))))
(DFunDef false "builderOf" ((PVar "paths") (PVar "options") (PVar "target")) (EBlock (DoLet false false (PVar "root") (EFieldAccess (EVar "paths") "bpRoot")) (DoLet false false (PVar "dir") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString ".medaka")))) (ELit (LString "builder")))) (DoLet false false (PVar "emitter") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "medaka_emitter")))) (DoLet false false (PVar "chosen") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (ELit (LString ""))) (ELit (LString ""))) (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_BUILD_UNITS"))) (ELit (LString ""))) (ELit (LString "")))) (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "builderProbeEnv")) (ELit (LString ""))) (ELit (LString "0")))) (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_OBJ_CACHE"))) (ELit (LString ""))) (ELit (LString "")))) (EBinOp "/=" (EApp (EVar "preludeObjOf") (ELit LUnit)) (ELit (LString "")))) (EFieldAccess (EVar "options") "boKeepIr"))) (DoExpr (EIf (EBinOp "||" (EVar "chosen") (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "emitter")))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EVar "target")) (ELam ((PVar "real")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "findProjectRoot") (EApp (EApp (EVar "entryDirOf") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (EVar "real")))) (ELam ((PVar "project")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "manifestSiteRoot") (EVar "project")) (arm (PCon "Ok" (PCon "Some" (PVar "rel"))) () (EApp (EVar "Some") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "joinPath") (EVar "project")) (EVar "rel"))))) (arm PWild () (EVar "None")))) (ELam ((PVar "base")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "builderEnvFile"))))) (ELam ((PVar "text")) (ELet false (PVar "set") (EApp (EApp (EMethodRef "filter") (EVar "isBuilderSetting")) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\n"))) (EVar "text"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "base") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "set")))) (EApp (EVar "Some") (ERecordCreate "BuilderProbe" ((fa "bbEmitter" (EVar "emitter")) (fa "bbEnv" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "-u")) (EVar "targetProfileEnv") (ELit (LString "-u")) (EVar "preludeCompilerEnv") (ELit (LString "MEDAKA_STRICT="))) (EVar "set")) (EListLit (ELit (LString "MEDAKA_UNIT_JOBS=1")))))))) (EVar "None")))))))))))))))
(DTypeSig true "probeTarget" (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "probeTarget" ((PVar "options")) (EMatch (ETuple (EFieldAccess (EVar "options") "boRealTarget") (EFieldAccess (EVar "options") "boStandIns")) (arm (PTuple (PCon "Some" (PVar "real")) PWild) () (EApp (EVar "Some") (EVar "real"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "rowsFile"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "rowsFile")))) (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EApp (EVar "standInRows") (EVar "text")))) (ELam ((PVar "rows")) (EMatch (EApp (EVar "omKeys") (EVar "rows")) (arm (PCons (PVar "copy") PWild) () (EApp (EApp (EVar "omLookup") (EVar "copy")) (EVar "rows"))) (arm (PList) () (EVar "None")))))))) (arm (PTuple (PCon "None") (PCon "None")) () (EVar "None"))))
(DTypeSig false "isBuilderSetting" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBuilderSetting" ((PVar "line")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "="))) (EVar "line")) (arm (PCon "Some" (PTuple (PVar "name") PWild)) () (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "MEDAKA_"))) (EVar "name")) (EApp (EApp (EDictApp "all") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "_"))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "A"))) (EBinOp "<=" (EVar "c") (ELit (LChar "Z"))))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9"))))))) (EApp (EVar "chars") (EVar "name"))))) (arm (PCon "None") () (EVar "False"))))
