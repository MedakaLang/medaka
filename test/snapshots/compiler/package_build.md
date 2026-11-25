# META
source_lines=212
stages=DESUGAR,MARK
# SOURCE
-- A library package, lowered and emitted from its modules alone: no entry, no
-- reach filter, no source DCE, the whole-program passes off, no program `main`.
-- `vm_run.mdk` owns the same lowering for one program.

import frontend.ast.{Decl, externDecls}
import types.program_facts.{ProgramFacts(..), withSymbolOrigins}
import types.private_mangle.{mangleUnitsEvFor}
import types.capability_manifest.{ManifestRequirement(..)}
import backend.emit_plan.{buildEmitPlan}
import backend.emit_target.{Backend(..)}
import backend.extern_catalog.{runtimeDomain}
import backend.llvm_emit.{
  emitPackage, makeEmitInput, withNoInlineFns, PackageEmission(..)
}
import backend.package_identity.{planPackageIdentity, renderIdentityDefect}
import backend.package_identity_sexp.{hash}
import backend.package_interface.{PackageInterface(..), interfaceDigest}
import backend.package_plan.{PackagePlan(..)}
import ir.core_ir.{CProgram}
import ir.core_ir_lower.{
  lowerProgramEmitChecked, ctorFieldTypeNames, noInlineFnNames
}
import ir.core_pass.{PassConfig(..), defaultPassConfig}
import fs.{walkFiles}
import list.{sort, indexed}
import string.{
  join, endsWith, stripPrefix, stripSuffix, replaceAll, toChars, isAlphaNum
}

-- The package's native module text, with its `mdk_pkg` record, and the interface
-- the record's digest names.
public export data PackageArtifact = PackageArtifact {
  nativeText : String,
  packageInterface : PackageInterface,
}

-- Every non-test module under the stdlib root [root] but `runtime`, as module
-- ids in sorted order.
export
packageModules : String -> <FileRead> Result String (List String)
packageModules root = do
  paths <- walkFiles root
  Ok
    (sort
      (flatMap
        (path => match moduleIdOf root path
          Some mid => [mid]
          None => [])
        paths))

-- The fingerprint of the stdlib under [root]: the hash of `runtime.mdk` and
-- `core.mdk` (their texts [rsrc] and [csrc]) and of every other package
-- module's source in module-id order. A package carries it in its identity, and
-- a program is lowered against a package only when the sources it is lowered
-- from hash to the same value, so both sides derive it here.
export
stdlibFingerprint : String ->
  String ->
  String ->
  <FileRead> Result String String
stdlibFingerprint root rsrc csrc = do
  ids <- packageModules root
  sources <- traverse
    (mid => readFile "\{root}/\{replaceAll "." "/" mid}.mdk")
    (filter (/= "core") ids)
  Ok (hash (join "\n" (rsrc :: csrc :: sources)))

-- The source of the one-line-per-module entry a loader needs to reach [ids]; `core`
-- is the auto-prelude and is not imported. Aliased, because a bare dotted import
-- binds no module a loader can name.
export
packageEntrySource : List String -> String
packageEntrySource ids =
  join
      "\n"
      (map
        (pair => "import \{snd pair} as P\{intToString (fst pair)}")
        (indexed (filter (/= "core") ids)))
    ++ "\n"

moduleIdOf : String -> String -> Option String
moduleIdOf root path = do
  below <- stripPrefix "\{root}/" path
  stem <- stripSuffix ".mdk" below
  if endsWith "_test" stem || stem == "runtime" then
    None
  else
    Some (replaceAll "/" "." stem)

-- The program a package lowers: every declaration of [core] and [modules] is a
-- root, so nothing a module defines is dropped for being unreferenced.
export
lowerPackage : PassConfig ->
  ProgramFacts ->
  List Decl ->
  List (String, List Decl) ->
  CProgram
lowerPackage config facts core modules =
  let (declarations, loweredFacts) = packageDecls facts core modules
  lowerProgramEmitChecked config loweredFacts [] declarations

packageDecls : ProgramFacts ->
  List Decl ->
  List (String, List Decl) ->
  (List Decl, ProgramFacts)
packageDecls facts core modules =
  let (coreD, modulesD, origins) = mangleUnitsEvFor facts.pfSibling core modules
  (coreD ++ flatMap snd modulesD, withSymbolOrigins origins facts)

export
buildPackage : String ->
  List Decl ->
  ProgramFacts ->
  List Decl ->
  List (String, List Decl) ->
  Result String PackageArtifact
buildPackage = buildPackageWith defaultPassConfig

-- A package lowered with the whole-program passes on would be specialised to the
-- modules it was lowered with, so a config that asks for them is refused.
export
buildPackageWith : PassConfig ->
  String ->
  List Decl ->
  ProgramFacts ->
  List Decl ->
  List (String, List Decl) ->
  Result String PackageArtifact
buildPackageWith config fingerprint runtime facts core modules =
  if config.wholeProgram then
    Err "package: a package is not lowered with the whole-program passes"
  else do
    let (declarations, loweredFacts) = packageDecls facts core modules
    let program = lowerProgramEmitChecked config loweredFacts [] declarations
    let domain = runtimeDomain (externDecls runtime)
    let input =
      withNoInlineFns
        (noInlineFnNames declarations)
        (makeEmitInput
          RawUnchecked
          domain
          (ctorFieldTypeNames declarations)
          0
          []
          []
          "package")
    identity <- mapErr
      (defects => join "; " (map renderIdentityDefect defects))
      (planPackageIdentity fingerprint program)
    let libs = "core" :: map fst modules
    emission <- emitPackage
      libs
      input
      (buildEmitPlan LlvmBackend domain program)
      program
    let described = PackageInterface {
      identity = identity,
      modules = libs,
      plan = emission.plan,
    }
    record <- packageRecord (interfaceDigest described) emission
    Ok PackageArtifact {
      nativeText = "\{emission.text}\n\{record}",
      packageInterface = described,
    }

-- The `mdk_pkg` global (`runtime/vm/package.h`): the interface digest, the export
-- table, and the modules in initialisation order with each initialiser.
packageRecord : String -> PackageEmission -> Result String String
packageRecord digest emission = do
  digestConstant <- cString "mdk_pkg_digest" digest
  names <- traverse
    (pair => cString (nameSymbol (fst pair)) (snd pair))
    (indexed (map fst emission.initialisers))
  let rows =
    map
      (pair =>
        "{ ptr, ptr } { ptr @\{nameSymbol (fst pair)}, ptr \{initRef (snd (snd pair))} }")
      (indexed emission.initialisers)
  let moduleCount = length emission.initialisers
  let exportCount =
    length emission.plan.bindings + length emission.plan.instances
  Ok
    (join
      "\n"
      ([digestConstant]
        ++ names
        ++ [
          "@mdk_pkg_modules = private constant [\{intToString moduleCount} x { ptr, ptr }] [\{join ", " rows}]",
          "@mdk_pkg = constant { ptr, ptr, i64, ptr, i64 } { ptr @mdk_pkg_digest, ptr @mdk_vm_export_table, i64 \{intToString exportCount}, ptr @mdk_pkg_modules, i64 \{intToString moduleCount} }",
        ]))

nameSymbol : Int -> String
nameSymbol k = "mdk_pkg_module_\{intToString k}"

initRef : Option String -> String
initRef None = "null"
initRef (Some symbol) = "@\{symbol}"

-- A NUL-terminated constant of [text]. A module id or a hex digest has no
-- character that needs an escape; anything else is refused rather than
-- escaped.
cString : String -> String -> Result String String
cString symbol text =
  if all isPlain (toChars text) then
    Ok
      "@\{symbol} = private unnamed_addr constant [\{intToString (length (toChars text) + 1)} x i8] c\"\{text}\\00\""
  else
    Err "package: `\{text}` is not a plain symbol text"

isPlain : Char -> Bool
isPlain c = isAlphaNum c || c == '_' || c == '.'
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "externDecls" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true) (mem "withSymbolOrigins" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleUnitsEvFor" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" true))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "buildEmitPlan" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "runtimeDomain" false))))
(DUse false (UseGroup ("backend" "llvm_emit") ((mem "emitPackage" false) (mem "makeEmitInput" false) (mem "withNoInlineFns" false) (mem "PackageEmission" true))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "planPackageIdentity" false) (mem "renderIdentityDefect" false))))
(DUse false (UseGroup ("backend" "package_identity_sexp") ((mem "hash" false))))
(DUse false (UseGroup ("backend" "package_interface") ((mem "PackageInterface" true) (mem "interfaceDigest" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "PackagePlan" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerProgramEmitChecked" false) (mem "ctorFieldTypeNames" false) (mem "noInlineFnNames" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "PassConfig" true) (mem "defaultPassConfig" false))))
(DUse false (UseGroup ("fs") ((mem "walkFiles" false))))
(DUse false (UseGroup ("list") ((mem "sort" false) (mem "indexed" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "endsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "replaceAll" false) (mem "toChars" false) (mem "isAlphaNum" false))))
(DData Public "PackageArtifact" () ((variant "PackageArtifact" (ConNamed (field "nativeText" (TyCon "String")) (field "packageInterface" (TyCon "PackageInterface"))))) ())
(DTypeSig true "packageModules" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "packageModules" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "walkFiles") (EVar "root"))) (ELam ((PVar "paths")) (EApp (EVar "Ok") (EApp (EVar "sort") (EApp (EApp (EVar "flatMap") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "moduleIdOf") (EVar "root")) (EVar "path")) (arm (PCon "Some" (PVar "mid")) () (EListLit (EVar "mid"))) (arm (PCon "None") () (EListLit))))) (EVar "paths")))))))
(DTypeSig true "stdlibFingerprint" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "stdlibFingerprint" ((PVar "root") (PVar "rsrc") (PVar "csrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "packageModules") (EVar "root"))) (ELam ((PVar "ids")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (ELam ((PVar "mid")) (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "."))) (ELit (LString "/"))) (EVar "mid")))) (ELit (LString ".mdk")))))) (EApp (EApp (EVar "filter") (ELam ((PVar "_s")) (EBinOp "/=" (EVar "_s") (ELit (LString "core"))))) (EVar "ids")))) (ELam ((PVar "sources")) (EApp (EVar "Ok") (EApp (EVar "hash") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EVar "rsrc") (EBinOp "::" (EVar "csrc") (EVar "sources")))))))))))
(DTypeSig true "packageEntrySource" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "packageEntrySource" ((PVar "ids")) (EBinOp "++" (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (ELam ((PVar "pair")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EApp (EVar "snd") (EVar "pair")))) (ELit (LString " as P"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "fst") (EVar "pair"))))) (ELit (LString ""))))) (EApp (EVar "indexed") (EApp (EApp (EVar "filter") (ELam ((PVar "_s")) (EBinOp "/=" (EVar "_s") (ELit (LString "core"))))) (EVar "ids"))))) (ELit (LString "\n"))))
(DTypeSig false "moduleIdOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "moduleIdOf" ((PVar "root") (PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))) (EVar "path"))) (ELam ((PVar "below")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripSuffix") (ELit (LString ".mdk"))) (EVar "below"))) (ELam ((PVar "stem")) (EIf (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "stem")) (EBinOp "==" (EVar "stem") (ELit (LString "runtime")))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "/"))) (ELit (LString "."))) (EVar "stem")))))))))
(DTypeSig true "lowerPackage" (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "CProgram"))))))
(DFunDef false "lowerPackage" ((PVar "config") (PVar "facts") (PVar "core") (PVar "modules")) (EBlock (DoLet false false (PTuple (PVar "declarations") (PVar "loweredFacts")) (EApp (EApp (EApp (EVar "packageDecls") (EVar "facts")) (EVar "core")) (EVar "modules"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitChecked") (EVar "config")) (EVar "loweredFacts")) (EListLit)) (EVar "declarations")))))
(DTypeSig false "packageDecls" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ProgramFacts"))))))
(DFunDef false "packageDecls" ((PVar "facts") (PVar "core") (PVar "modules")) (EBlock (DoLet false false (PTuple (PVar "coreD") (PVar "modulesD") (PVar "origins")) (EApp (EApp (EApp (EVar "mangleUnitsEvFor") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "core")) (EVar "modules"))) (DoExpr (ETuple (EBinOp "++" (EVar "coreD") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modulesD"))) (EApp (EApp (EVar "withSymbolOrigins") (EVar "origins")) (EVar "facts"))))))
(DTypeSig true "buildPackage" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageArtifact"))))))))
(DFunDef false "buildPackage" () (EApp (EVar "buildPackageWith") (EVar "defaultPassConfig")))
(DTypeSig true "buildPackageWith" (TyFun (TyCon "PassConfig") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageArtifact")))))))))
(DFunDef false "buildPackageWith" ((PVar "config") (PVar "fingerprint") (PVar "runtime") (PVar "facts") (PVar "core") (PVar "modules")) (EIf (EFieldAccess (EVar "config") "wholeProgram") (EApp (EVar "Err") (ELit (LString "package: a package is not lowered with the whole-program passes"))) (ELet false (PTuple (PVar "declarations") (PVar "loweredFacts")) (EApp (EApp (EApp (EVar "packageDecls") (EVar "facts")) (EVar "core")) (EVar "modules")) (ELet false (PVar "program") (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitChecked") (EVar "config")) (EVar "loweredFacts")) (EListLit)) (EVar "declarations")) (ELet false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtime"))) (ELet false (PVar "input") (EApp (EApp (EVar "withNoInlineFns") (EApp (EVar "noInlineFnNames") (EVar "declarations"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "makeEmitInput") (EVar "RawUnchecked")) (EVar "domain")) (EApp (EVar "ctorFieldTypeNames") (EVar "declarations"))) (ELit (LInt 0))) (EListLit)) (EListLit)) (ELit (LString "package")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "defects")) (EApp (EApp (EVar "join") (ELit (LString "; "))) (EApp (EApp (EVar "map") (EVar "renderIdentityDefect")) (EVar "defects"))))) (EApp (EApp (EVar "planPackageIdentity") (EVar "fingerprint")) (EVar "program")))) (ELam ((PVar "identity")) (ELet false (PVar "libs") (EBinOp "::" (ELit (LString "core")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "modules"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitPackage") (EVar "libs")) (EVar "input")) (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "LlvmBackend")) (EVar "domain")) (EVar "program"))) (EVar "program"))) (ELam ((PVar "emission")) (ELet false (PVar "described") (ERecordCreate "PackageInterface" ((fa "identity" (EVar "identity")) (fa "modules" (EVar "libs")) (fa "plan" (EFieldAccess (EVar "emission") "plan")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "packageRecord") (EApp (EVar "interfaceDigest") (EVar "described"))) (EVar "emission"))) (ELam ((PVar "record")) (EApp (EVar "Ok") (ERecordCreate "PackageArtifact" ((fa "nativeText" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "emission") "text"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "record"))) (ELit (LString "")))) (fa "packageInterface" (EVar "described")))))))))))))))))))
(DTypeSig false "packageRecord" (TyFun (TyCon "String") (TyFun (TyCon "PackageEmission") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "packageRecord" ((PVar "digest") (PVar "emission")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "cString") (ELit (LString "mdk_pkg_digest"))) (EVar "digest"))) (ELam ((PVar "digestConstant")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (ELam ((PVar "pair")) (EApp (EApp (EVar "cString") (EApp (EVar "nameSymbol") (EApp (EVar "fst") (EVar "pair")))) (EApp (EVar "snd") (EVar "pair"))))) (EApp (EVar "indexed") (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "emission") "initialisers"))))) (ELam ((PVar "names")) (ELet false (PVar "rows") (EApp (EApp (EVar "map") (ELam ((PVar "pair")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "{ ptr, ptr } { ptr @")) (EApp (EVar "$core.display") (EApp (EVar "nameSymbol") (EApp (EVar "fst") (EVar "pair"))))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EApp (EVar "initRef") (EApp (EVar "snd") (EApp (EVar "snd") (EVar "pair")))))) (ELit (LString " }"))))) (EApp (EVar "indexed") (EFieldAccess (EVar "emission") "initialisers"))) (ELet false (PVar "moduleCount") (EApp (EVar "length") (EFieldAccess (EVar "emission") "initialisers")) (ELet false (PVar "exportCount") (EBinOp "+" (EApp (EVar "length") (EFieldAccess (EFieldAccess (EVar "emission") "plan") "bindings")) (EApp (EVar "length") (EFieldAccess (EFieldAccess (EVar "emission") "plan") "instances"))) (EApp (EVar "Ok") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EListLit (EVar "digestConstant")) (EVar "names")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@mdk_pkg_modules = private constant [")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "moduleCount")))) (ELit (LString " x { ptr, ptr }] ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "rows")))) (ELit (LString "]"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@mdk_pkg = constant { ptr, ptr, i64, ptr, i64 } { ptr @mdk_pkg_digest, ptr @mdk_vm_export_table, i64 ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "exportCount")))) (ELit (LString ", ptr @mdk_pkg_modules, i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "moduleCount")))) (ELit (LString " }")))))))))))))))
(DTypeSig false "nameSymbol" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "nameSymbol" ((PVar "k")) (EBinOp "++" (EBinOp "++" (ELit (LString "mdk_pkg_module_")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString ""))))
(DTypeSig false "initRef" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "initRef" ((PCon "None")) (ELit (LString "null")))
(DFunDef false "initRef" ((PCon "Some" (PVar "symbol"))) (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString ""))))
(DTypeSig false "cString" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "cString" ((PVar "symbol") (PVar "text")) (EIf (EApp (EApp (EVar "all") (EVar "isPlain")) (EApp (EVar "toChars") (EVar "text"))) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString " = private unnamed_addr constant ["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EApp (EVar "length") (EApp (EVar "toChars") (EVar "text"))) (ELit (LInt 1)))))) (ELit (LString " x i8] c\""))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\\00\"")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "package: `")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "` is not a plain symbol text"))))))
(DTypeSig false "isPlain" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isPlain" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isAlphaNum") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EBinOp "==" (EVar "c") (ELit (LChar ".")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "externDecls" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true) (mem "withSymbolOrigins" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleUnitsEvFor" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" true))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "buildEmitPlan" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "runtimeDomain" false))))
(DUse false (UseGroup ("backend" "llvm_emit") ((mem "emitPackage" false) (mem "makeEmitInput" false) (mem "withNoInlineFns" false) (mem "PackageEmission" true))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "planPackageIdentity" false) (mem "renderIdentityDefect" false))))
(DUse false (UseGroup ("backend" "package_identity_sexp") ((mem "hash" false))))
(DUse false (UseGroup ("backend" "package_interface") ((mem "PackageInterface" true) (mem "interfaceDigest" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "PackagePlan" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerProgramEmitChecked" false) (mem "ctorFieldTypeNames" false) (mem "noInlineFnNames" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "PassConfig" true) (mem "defaultPassConfig" false))))
(DUse false (UseGroup ("fs") ((mem "walkFiles" false))))
(DUse false (UseGroup ("list") ((mem "sort" false) (mem "indexed" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "endsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "replaceAll" false) (mem "toChars" false) (mem "isAlphaNum" false))))
(DData Public "PackageArtifact" () ((variant "PackageArtifact" (ConNamed (field "nativeText" (TyCon "String")) (field "packageInterface" (TyCon "PackageInterface"))))) ())
(DTypeSig true "packageModules" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "packageModules" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "walkFiles") (EVar "root"))) (ELam ((PVar "paths")) (EApp (EVar "Ok") (EApp (EVar "sort") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "moduleIdOf") (EVar "root")) (EVar "path")) (arm (PCon "Some" (PVar "mid")) () (EListLit (EVar "mid"))) (arm (PCon "None") () (EListLit))))) (EVar "paths")))))))
(DTypeSig true "stdlibFingerprint" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "stdlibFingerprint" ((PVar "root") (PVar "rsrc") (PVar "csrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "packageModules") (EVar "root"))) (ELam ((PVar "ids")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "mid")) (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "."))) (ELit (LString "/"))) (EVar "mid")))) (ELit (LString ".mdk")))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "_s")) (EBinOp "/=" (EVar "_s") (ELit (LString "core"))))) (EVar "ids")))) (ELam ((PVar "sources")) (EApp (EVar "Ok") (EApp (EMethodRef "hash") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EVar "rsrc") (EBinOp "::" (EVar "csrc") (EVar "sources")))))))))))
(DTypeSig true "packageEntrySource" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "packageEntrySource" ((PVar "ids")) (EBinOp "++" (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "pair")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EApp (EVar "snd") (EVar "pair")))) (ELit (LString " as P"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "fst") (EVar "pair"))))) (ELit (LString ""))))) (EApp (EVar "indexed") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "_s")) (EBinOp "/=" (EVar "_s") (ELit (LString "core"))))) (EVar "ids"))))) (ELit (LString "\n"))))
(DTypeSig false "moduleIdOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "moduleIdOf" ((PVar "root") (PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))) (EVar "path"))) (ELam ((PVar "below")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripSuffix") (ELit (LString ".mdk"))) (EVar "below"))) (ELam ((PVar "stem")) (EIf (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "stem")) (EBinOp "==" (EVar "stem") (ELit (LString "runtime")))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "/"))) (ELit (LString "."))) (EVar "stem")))))))))
(DTypeSig true "lowerPackage" (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "CProgram"))))))
(DFunDef false "lowerPackage" ((PVar "config") (PVar "facts") (PVar "core") (PVar "modules")) (EBlock (DoLet false false (PTuple (PVar "declarations") (PVar "loweredFacts")) (EApp (EApp (EApp (EVar "packageDecls") (EVar "facts")) (EVar "core")) (EVar "modules"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitChecked") (EVar "config")) (EVar "loweredFacts")) (EListLit)) (EVar "declarations")))))
(DTypeSig false "packageDecls" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ProgramFacts"))))))
(DFunDef false "packageDecls" ((PVar "facts") (PVar "core") (PVar "modules")) (EBlock (DoLet false false (PTuple (PVar "coreD") (PVar "modulesD") (PVar "origins")) (EApp (EApp (EApp (EVar "mangleUnitsEvFor") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "core")) (EVar "modules"))) (DoExpr (ETuple (EBinOp "++" (EVar "coreD") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modulesD"))) (EApp (EApp (EVar "withSymbolOrigins") (EVar "origins")) (EVar "facts"))))))
(DTypeSig true "buildPackage" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageArtifact"))))))))
(DFunDef false "buildPackage" () (EApp (EVar "buildPackageWith") (EVar "defaultPassConfig")))
(DTypeSig true "buildPackageWith" (TyFun (TyCon "PassConfig") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageArtifact")))))))))
(DFunDef false "buildPackageWith" ((PVar "config") (PVar "fingerprint") (PVar "runtime") (PVar "facts") (PVar "core") (PVar "modules")) (EIf (EFieldAccess (EVar "config") "wholeProgram") (EApp (EVar "Err") (ELit (LString "package: a package is not lowered with the whole-program passes"))) (ELet false (PTuple (PVar "declarations") (PVar "loweredFacts")) (EApp (EApp (EApp (EVar "packageDecls") (EVar "facts")) (EVar "core")) (EVar "modules")) (ELet false (PVar "program") (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitChecked") (EVar "config")) (EVar "loweredFacts")) (EListLit)) (EVar "declarations")) (ELet false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtime"))) (ELet false (PVar "input") (EApp (EApp (EVar "withNoInlineFns") (EApp (EVar "noInlineFnNames") (EVar "declarations"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "makeEmitInput") (EVar "RawUnchecked")) (EVar "domain")) (EApp (EVar "ctorFieldTypeNames") (EVar "declarations"))) (ELit (LInt 0))) (EListLit)) (EListLit)) (ELit (LString "package")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "defects")) (EApp (EApp (EVar "join") (ELit (LString "; "))) (EApp (EApp (EMethodRef "map") (EVar "renderIdentityDefect")) (EVar "defects"))))) (EApp (EApp (EVar "planPackageIdentity") (EVar "fingerprint")) (EVar "program")))) (ELam ((PVar "identity")) (ELet false (PVar "libs") (EBinOp "::" (ELit (LString "core")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "modules"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitPackage") (EVar "libs")) (EVar "input")) (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "LlvmBackend")) (EVar "domain")) (EVar "program"))) (EVar "program"))) (ELam ((PVar "emission")) (ELet false (PVar "described") (ERecordCreate "PackageInterface" ((fa "identity" (EVar "identity")) (fa "modules" (EVar "libs")) (fa "plan" (EFieldAccess (EVar "emission") "plan")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "packageRecord") (EApp (EVar "interfaceDigest") (EVar "described"))) (EVar "emission"))) (ELam ((PVar "record")) (EApp (EVar "Ok") (ERecordCreate "PackageArtifact" ((fa "nativeText" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "emission") "text"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "record"))) (ELit (LString "")))) (fa "packageInterface" (EVar "described")))))))))))))))))))
(DTypeSig false "packageRecord" (TyFun (TyCon "String") (TyFun (TyCon "PackageEmission") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "packageRecord" ((PVar "digest") (PVar "emission")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "cString") (ELit (LString "mdk_pkg_digest"))) (EVar "digest"))) (ELam ((PVar "digestConstant")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "pair")) (EApp (EApp (EVar "cString") (EApp (EVar "nameSymbol") (EApp (EVar "fst") (EVar "pair")))) (EApp (EVar "snd") (EVar "pair"))))) (EApp (EVar "indexed") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "emission") "initialisers"))))) (ELam ((PVar "names")) (ELet false (PVar "rows") (EApp (EApp (EMethodRef "map") (ELam ((PVar "pair")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "{ ptr, ptr } { ptr @")) (EApp (EVar "$core.display") (EApp (EVar "nameSymbol") (EApp (EVar "fst") (EVar "pair"))))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EApp (EVar "initRef") (EApp (EVar "snd") (EApp (EVar "snd") (EVar "pair")))))) (ELit (LString " }"))))) (EApp (EVar "indexed") (EFieldAccess (EVar "emission") "initialisers"))) (ELet false (PVar "moduleCount") (EApp (EMethodRef "length") (EFieldAccess (EVar "emission") "initialisers")) (ELet false (PVar "exportCount") (EBinOp "+" (EApp (EMethodRef "length") (EFieldAccess (EFieldAccess (EVar "emission") "plan") "bindings")) (EApp (EMethodRef "length") (EFieldAccess (EFieldAccess (EVar "emission") "plan") "instances"))) (EApp (EVar "Ok") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EListLit (EVar "digestConstant")) (EVar "names")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@mdk_pkg_modules = private constant [")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "moduleCount")))) (ELit (LString " x { ptr, ptr }] ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "rows")))) (ELit (LString "]"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@mdk_pkg = constant { ptr, ptr, i64, ptr, i64 } { ptr @mdk_pkg_digest, ptr @mdk_vm_export_table, i64 ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "exportCount")))) (ELit (LString ", ptr @mdk_pkg_modules, i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "moduleCount")))) (ELit (LString " }")))))))))))))))
(DTypeSig false "nameSymbol" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "nameSymbol" ((PVar "k")) (EBinOp "++" (EBinOp "++" (ELit (LString "mdk_pkg_module_")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString ""))))
(DTypeSig false "initRef" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "initRef" ((PCon "None")) (ELit (LString "null")))
(DFunDef false "initRef" ((PCon "Some" (PVar "symbol"))) (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString ""))))
(DTypeSig false "cString" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "cString" ((PVar "symbol") (PVar "text")) (EIf (EApp (EApp (EDictApp "all") (EVar "isPlain")) (EApp (EVar "toChars") (EVar "text"))) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString " = private unnamed_addr constant ["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EApp (EMethodRef "length") (EApp (EVar "toChars") (EVar "text"))) (ELit (LInt 1)))))) (ELit (LString " x i8] c\""))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\\00\"")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "package: `")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "` is not a plain symbol text"))))))
(DTypeSig false "isPlain" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isPlain" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isAlphaNum") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EBinOp "==" (EVar "c") (ELit (LChar ".")))))
