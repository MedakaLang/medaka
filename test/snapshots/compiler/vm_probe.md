# META
source_lines=152
stages=DESUGAR,MARK
# SOURCE
import backend.bc_emit.{emitProgramObject}
import backend.bc_object.{BytecodeObject, FunctionCode, encodeObject}
import backend.emit_plan.{buildEmitPlan}
import backend.emit_target.{Backend(..)}
import backend.dispatch_reach.{reachClosedProgram}
import backend.extern_catalog.{runtimeDomain}
import frontend.ast.{Decl, TyConOrigin(..), externDecls}
import frontend.parser.{parse}
import frontend.desugar.{desugar}
import types.typecheck.{defaultDriveInputs, elaborateModulesWithReport, tcMsg}
import types.program_facts.{factsOfElab, withSymbolOrigins}
import types.private_mangle.{mangleUnitsEv}
import types.publish.{TcReport, CheckedProgram, PubScheme}
import types.repr.{Mono(..), Scheme(..), normalize}
import types.capability_manifest.{ManifestRequirement(..)}
import ir.core_ir_lower.{lowerProgramEmitWith}
import ir.core_ir.{
  CProgram(..), CBind(..), DeclFacts, originModule, isModuleMain
}
import ir.dce.{dceFilter, valueRoots}
import driver.loader.{loadProgram}
import list.{last}
import string.{join}
import map as M
import bytes as B

isInt : Mono -> Bool
isInt ty = match normalize ty
  TCon "Int" OriginBuiltin => True
  TQual inner _ => isInt inner
  _ => False

checkEntry : String -> CheckedProgram -> Result String Unit
checkEntry owner checked =
  let schemes = M.fromList checked.cpSchemes
  let found = do
    moduleSchemes <- M.get owner schemes
    scheme <- M.get "main" (M.fromList moduleSchemes)
    let (Forall _ _ _ _ _ ty) = (scheme : PubScheme).psScheme
    Some (isInt ty)
  if found == Some True then Ok () else Err "VM probe requires main : Int"

entryIndex : String -> DeclFacts -> List FunctionCode -> Result String Int
entryIndex owner facts functions = go 0 functions None
  where
    go _ [] None = Err "VM object has no main entry"
    go _ [] (Some index) = Ok index
    go index (entry :: rest) found =
      let name = (entry : FunctionCode).name
      if isModuleMain facts name
        && originModule facts name == owner then match found
        Some _ => Err "VM object has ambiguous main origins"
        None => go (index + 1) rest (Some index)
      else
        go (index + 1) rest found

export
compileVmInt : List Decl ->
  List Decl ->
  List (String, List Decl) ->
  Result String (BytecodeObject, Int)
compileVmInt runtime core modules = do
  (owner, _) <- match last modules
    Some entry => Ok entry
    None => Err "VM probe has no entry module"
  let (elab, report, _) =
    elaborateModulesWithReport
      defaultDriveInputs
      False
      None
      runtime
      core
      modules
  let errors =
    flatMap
      ((_, (_, errors, _)) => map tcMsg errors)
      (report : TcReport).trDiagnostics
  _ <- if isEmpty errors then Ok () else Err (join "\n" errors)
  checked <- match report.trChecked
    Some checked => Ok checked
    None => Err "VM probe requires a checked program"
  _ <- checkEntry owner checked
  let (coreD, modulesD, origins) = mangleUnitsEv elab.erCore elab.erModules
  let facts = withSymbolOrigins origins (factsOfElab elab)
  let declarations = coreD ++ flatMap snd modulesD
  let unreached = lowerProgramEmitWith facts (dceFilter declarations)
  let (CProgram bindings _ _ _ _ sourceFacts) = unreached
  let entries =
    flatMap
      ((CBind name _ _ _) =>
        if isModuleMain sourceFacts name
          && originModule sourceFacts name == owner then
          [name]
        else
          [])
      bindings
  let initializers =
    filter
      (name => not (isModuleMain sourceFacts name))
      (valueRoots declarations)
  let program = reachClosedProgram (entries ++ initializers) unreached
  let domain = runtimeDomain (externDecls runtime)
  object <- mapErr
    display
    (emitProgramObject
      RawUnchecked
      owner
      program
      (buildEmitPlan VmBackend domain program))
  let (CProgram _ _ _ _ _ declared) = program
  entry <- entryIndex owner declared object.functions
  Ok (object, entry)

runObject : (BytecodeObject, Int) -> <IO> Result String Int
runObject (object, entry) = do
  bytes <- mapErr display (encodeObject object)
  program <- vmLoadObject (B.lendByteBlockUnsafe bytes)
  vmRunInt program entry

export
runVmModules : String ->
  String ->
  String ->
  List String ->
  <IO> Result String Int
runVmModules runtimePath corePath entry roots = do
  runtime <- readFile runtimePath
  core <- readFile corePath
  modules <- loadProgram entry roots
  object <- compileVmInt
    (parse runtime)
    (desugar (parse core))
    (map ((owner, decls) => (owner, desugar decls)) modules)
  runObject object

export
runVmSource : String -> String -> String -> <IO> Result String Int
runVmSource runtimePath corePath sourcePath = do
  runtime <- readFile runtimePath
  core <- readFile corePath
  source <- readFile sourcePath
  object <- compileVmInt (parse runtime) (desugar (parse core)) [
    ("sample", desugar (parse source)),
  ]
  runObject object

export
printVmResult : Result String Int -> <IO> Unit
printVmResult (Ok value) = println value
printVmResult (Err reason) =
  ePutStrLn reason
  exit 1
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit") ((mem "emitProgramObject" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "FunctionCode" false) (mem "encodeObject" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "buildEmitPlan" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "dispatch_reach") ((mem "reachClosedProgram" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "runtimeDomain" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "TyConOrigin" true) (mem "externDecls" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parse" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "defaultDriveInputs" false) (mem "elaborateModulesWithReport" false) (mem "tcMsg" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElab" false) (mem "withSymbolOrigins" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleUnitsEv" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" false) (mem "CheckedProgram" false) (mem "PubScheme" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" true))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerProgramEmitWith" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "DeclFacts" false) (mem "originModule" false) (mem "isModuleMain" false))))
(DUse false (UseGroup ("ir" "dce") ((mem "dceFilter" false) (mem "valueRoots" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgram" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("bytes") "B"))
(DTypeSig false "isInt" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isInt" ((PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TCon" (PLit (LString "Int")) (PCon "OriginBuiltin")) () (EVar "True")) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "isInt") (EVar "inner"))) (arm PWild () (EVar "False"))))
(DTypeSig false "checkEntry" (TyFun (TyCon "String") (TyFun (TyCon "CheckedProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "checkEntry" ((PVar "owner") (PVar "checked")) (EBlock (DoLet false false (PVar "schemes") (EApp (EVar "M.fromList") (EFieldAccess (EVar "checked") "cpSchemes"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (EVar "owner")) (EVar "schemes"))) (ELam ((PVar "moduleSchemes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (ELit (LString "main"))) (EApp (EVar "M.fromList") (EVar "moduleSchemes")))) (ELam ((PVar "scheme")) (ELet false (PCon "Forall" PWild PWild PWild PWild PWild (PVar "ty")) (EFieldAccess (EAnnot (EVar "scheme") (TyCon "PubScheme")) "psScheme") (EApp (EVar "Some") (EApp (EVar "isInt") (EVar "ty"))))))))) (DoExpr (EIf (EBinOp "==" (EVar "found") (EApp (EVar "Some") (EVar "True"))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (ELit (LString "VM probe requires main : Int")))))))
(DTypeSig false "entryIndex" (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "FunctionCode")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "entryIndex" ((PVar "owner") (PVar "facts") (PVar "functions")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PCon "None")) (EApp (EVar "Err") (ELit (LString "VM object has no main entry")))) (clause (PWild (PList) (PCon "Some" (PVar "index"))) (EApp (EVar "Ok") (EVar "index"))) (clause ((PVar "index") (PCons (PVar "entry") (PVar "rest")) (PVar "found")) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EAnnot (EVar "entry") (TyCon "FunctionCode")) "name")) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "isModuleMain") (EVar "facts")) (EVar "name")) (EBinOp "==" (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name")) (EVar "owner"))) (EMatch (EVar "found") (arm (PCon "Some" PWild) () (EApp (EVar "Err") (ELit (LString "VM object has ambiguous main origins")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "rest")) (EApp (EVar "Some") (EVar "index"))))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "rest")) (EVar "found")))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "functions")) (EVar "None"))))
(DTypeSig true "compileVmInt" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "BytecodeObject") (TyCon "Int")))))))
(DFunDef false "compileVmInt" ((PVar "runtime") (PVar "core") (PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "last") (EVar "modules")) (arm (PCon "Some" (PVar "entry")) () (EApp (EVar "Ok") (EVar "entry"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "VM probe has no entry module")))))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "owner") PWild) () (ELet false (PTuple (PVar "elab") (PVar "report") PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "defaultDriveInputs")) (EVar "False")) (EVar "None")) (EVar "runtime")) (EVar "core")) (EVar "modules")) (ELet false (PVar "errors") (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild (PTuple PWild (PVar "errors") PWild))) (EApp (EApp (EVar "map") (EVar "tcMsg")) (EVar "errors")))) (EFieldAccess (EAnnot (EVar "report") (TyCon "TcReport")) "trDiagnostics")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EVar "isEmpty") (EVar "errors")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "errors"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EVar "report") "trChecked") (arm (PCon "Some" (PVar "checked")) () (EApp (EVar "Ok") (EVar "checked"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "VM probe requires a checked program")))))) (ELam ((PVar "checked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkEntry") (EVar "owner")) (EVar "checked"))) (ELam (PWild) (ELet false (PTuple (PVar "coreD") (PVar "modulesD") (PVar "origins")) (EApp (EApp (EVar "mangleUnitsEv") (EFieldAccess (EVar "elab") "erCore")) (EFieldAccess (EVar "elab") "erModules")) (ELet false (PVar "facts") (EApp (EApp (EVar "withSymbolOrigins") (EVar "origins")) (EApp (EVar "factsOfElab") (EVar "elab"))) (ELet false (PVar "declarations") (EBinOp "++" (EVar "coreD") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modulesD"))) (ELet false (PVar "unreached") (EApp (EApp (EVar "lowerProgramEmitWith") (EVar "facts")) (EApp (EVar "dceFilter") (EVar "declarations"))) (ELet false (PCon "CProgram" (PVar "bindings") PWild PWild PWild PWild (PVar "sourceFacts")) (EVar "unreached") (ELet false (PVar "entries") (EApp (EApp (EVar "flatMap") (ELam ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EIf (EBinOp "&&" (EApp (EApp (EVar "isModuleMain") (EVar "sourceFacts")) (EVar "name")) (EBinOp "==" (EApp (EApp (EVar "originModule") (EVar "sourceFacts")) (EVar "name")) (EVar "owner"))) (EListLit (EVar "name")) (EListLit)))) (EVar "bindings")) (ELet false (PVar "initializers") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "isModuleMain") (EVar "sourceFacts")) (EVar "name"))))) (EApp (EVar "valueRoots") (EVar "declarations"))) (ELet false (PVar "program") (EApp (EApp (EVar "reachClosedProgram") (EBinOp "++" (EVar "entries") (EVar "initializers"))) (EVar "unreached")) (ELet false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtime"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EApp (EApp (EVar "emitProgramObject") (EVar "RawUnchecked")) (EVar "owner")) (EVar "program")) (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "VmBackend")) (EVar "domain")) (EVar "program"))))) (ELam ((PVar "object")) (ELet false (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "declared")) (EVar "program") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "entryIndex") (EVar "owner")) (EVar "declared")) (EFieldAccess (EVar "object") "functions"))) (ELam ((PVar "entry")) (EApp (EVar "Ok") (ETuple (EVar "object") (EVar "entry"))))))))))))))))))))))))))))))
(DTypeSig false "runObject" (TyFun (TyTuple (TyCon "BytecodeObject") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "runObject" ((PTuple (PVar "object") (PVar "entry"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "encodeObject") (EVar "object")))) (ELam ((PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "vmLoadObject") (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes")))) (ELam ((PVar "program")) (EApp (EApp (EVar "vmRunInt") (EVar "program")) (EVar "entry")))))))
(DTypeSig true "runVmModules" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))))
(DFunDef false "runVmModules" ((PVar "runtimePath") (PVar "corePath") (PVar "entry") (PVar "roots")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "runtimePath"))) (ELam ((PVar "runtime")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "corePath"))) (ELam ((PVar "core")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "loadProgram") (EVar "entry")) (EVar "roots"))) (ELam ((PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "compileVmInt") (EApp (EVar "parse") (EVar "runtime"))) (EApp (EVar "desugar") (EApp (EVar "parse") (EVar "core")))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "owner") (PVar "decls"))) (ETuple (EVar "owner") (EApp (EVar "desugar") (EVar "decls"))))) (EVar "modules")))) (ELam ((PVar "object")) (EApp (EVar "runObject") (EVar "object")))))))))))
(DTypeSig true "runVmSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))))
(DFunDef false "runVmSource" ((PVar "runtimePath") (PVar "corePath") (PVar "sourcePath")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "runtimePath"))) (ELam ((PVar "runtime")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "corePath"))) (ELam ((PVar "core")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "sourcePath"))) (ELam ((PVar "source")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "compileVmInt") (EApp (EVar "parse") (EVar "runtime"))) (EApp (EVar "desugar") (EApp (EVar "parse") (EVar "core")))) (EListLit (ETuple (ELit (LString "sample")) (EApp (EVar "desugar") (EApp (EVar "parse") (EVar "source"))))))) (ELam ((PVar "object")) (EApp (EVar "runObject") (EVar "object")))))))))))
(DTypeSig true "printVmResult" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printVmResult" ((PCon "Ok" (PVar "value"))) (EApp (EVar "println") (EVar "value")))
(DFunDef false "printVmResult" ((PCon "Err" (PVar "reason"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "reason"))) (DoExpr (EApp (EVar "exit") (ELit (LInt 1))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit") ((mem "emitProgramObject" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "FunctionCode" false) (mem "encodeObject" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "buildEmitPlan" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "dispatch_reach") ((mem "reachClosedProgram" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "runtimeDomain" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "TyConOrigin" true) (mem "externDecls" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parse" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "defaultDriveInputs" false) (mem "elaborateModulesWithReport" false) (mem "tcMsg" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElab" false) (mem "withSymbolOrigins" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleUnitsEv" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" false) (mem "CheckedProgram" false) (mem "PubScheme" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" true))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerProgramEmitWith" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "DeclFacts" false) (mem "originModule" false) (mem "isModuleMain" false))))
(DUse false (UseGroup ("ir" "dce") ((mem "dceFilter" false) (mem "valueRoots" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgram" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("bytes") "B"))
(DTypeSig false "isInt" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isInt" ((PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TCon" (PLit (LString "Int")) (PCon "OriginBuiltin")) () (EVar "True")) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "isInt") (EVar "inner"))) (arm PWild () (EVar "False"))))
(DTypeSig false "checkEntry" (TyFun (TyCon "String") (TyFun (TyCon "CheckedProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "checkEntry" ((PVar "owner") (PVar "checked")) (EBlock (DoLet false false (PVar "schemes") (EApp (EVar "M.fromList") (EFieldAccess (EVar "checked") "cpSchemes"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (EVar "owner")) (EVar "schemes"))) (ELam ((PVar "moduleSchemes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (ELit (LString "main"))) (EApp (EVar "M.fromList") (EVar "moduleSchemes")))) (ELam ((PVar "scheme")) (ELet false (PCon "Forall" PWild PWild PWild PWild PWild (PVar "ty")) (EFieldAccess (EAnnot (EVar "scheme") (TyCon "PubScheme")) "psScheme") (EApp (EVar "Some") (EApp (EVar "isInt") (EVar "ty"))))))))) (DoExpr (EIf (EBinOp "==" (EVar "found") (EApp (EVar "Some") (EVar "True"))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (ELit (LString "VM probe requires main : Int")))))))
(DTypeSig false "entryIndex" (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "FunctionCode")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "entryIndex" ((PVar "owner") (PVar "facts") (PVar "functions")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PCon "None")) (EApp (EVar "Err") (ELit (LString "VM object has no main entry")))) (clause (PWild (PList) (PCon "Some" (PVar "index"))) (EApp (EVar "Ok") (EMethodRef "index"))) (clause ((PVar "index") (PCons (PVar "entry") (PVar "rest")) (PVar "found")) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EAnnot (EVar "entry") (TyCon "FunctionCode")) "name")) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "isModuleMain") (EVar "facts")) (EVar "name")) (EBinOp "==" (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name")) (EVar "owner"))) (EMatch (EVar "found") (arm (PCon "Some" PWild) () (EApp (EVar "Err") (ELit (LString "VM object has ambiguous main origins")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EVar "rest")) (EApp (EVar "Some") (EMethodRef "index"))))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EVar "rest")) (EVar "found")))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "functions")) (EVar "None"))))
(DTypeSig true "compileVmInt" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "BytecodeObject") (TyCon "Int")))))))
(DFunDef false "compileVmInt" ((PVar "runtime") (PVar "core") (PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "last") (EVar "modules")) (arm (PCon "Some" (PVar "entry")) () (EApp (EVar "Ok") (EVar "entry"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "VM probe has no entry module")))))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "owner") PWild) () (ELet false (PTuple (PVar "elab") (PVar "report") PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "defaultDriveInputs")) (EVar "False")) (EVar "None")) (EVar "runtime")) (EVar "core")) (EVar "modules")) (ELet false (PVar "errors") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild (PTuple PWild (PVar "errors") PWild))) (EApp (EApp (EMethodRef "map") (EVar "tcMsg")) (EVar "errors")))) (EFieldAccess (EAnnot (EVar "report") (TyCon "TcReport")) "trDiagnostics")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EMethodRef "isEmpty") (EVar "errors")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "errors"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EVar "report") "trChecked") (arm (PCon "Some" (PVar "checked")) () (EApp (EVar "Ok") (EVar "checked"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "VM probe requires a checked program")))))) (ELam ((PVar "checked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkEntry") (EVar "owner")) (EVar "checked"))) (ELam (PWild) (ELet false (PTuple (PVar "coreD") (PVar "modulesD") (PVar "origins")) (EApp (EApp (EVar "mangleUnitsEv") (EFieldAccess (EVar "elab") "erCore")) (EFieldAccess (EVar "elab") "erModules")) (ELet false (PVar "facts") (EApp (EApp (EVar "withSymbolOrigins") (EVar "origins")) (EApp (EVar "factsOfElab") (EVar "elab"))) (ELet false (PVar "declarations") (EBinOp "++" (EVar "coreD") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modulesD"))) (ELet false (PVar "unreached") (EApp (EApp (EVar "lowerProgramEmitWith") (EVar "facts")) (EApp (EVar "dceFilter") (EVar "declarations"))) (ELet false (PCon "CProgram" (PVar "bindings") PWild PWild PWild PWild (PVar "sourceFacts")) (EVar "unreached") (ELet false (PVar "entries") (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EIf (EBinOp "&&" (EApp (EApp (EVar "isModuleMain") (EVar "sourceFacts")) (EVar "name")) (EBinOp "==" (EApp (EApp (EVar "originModule") (EVar "sourceFacts")) (EVar "name")) (EVar "owner"))) (EListLit (EVar "name")) (EListLit)))) (EVar "bindings")) (ELet false (PVar "initializers") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "isModuleMain") (EVar "sourceFacts")) (EVar "name"))))) (EApp (EVar "valueRoots") (EVar "declarations"))) (ELet false (PVar "program") (EApp (EApp (EVar "reachClosedProgram") (EBinOp "++" (EVar "entries") (EVar "initializers"))) (EVar "unreached")) (ELet false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtime"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EApp (EApp (EVar "emitProgramObject") (EVar "RawUnchecked")) (EVar "owner")) (EVar "program")) (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "VmBackend")) (EVar "domain")) (EVar "program"))))) (ELam ((PVar "object")) (ELet false (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "declared")) (EVar "program") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "entryIndex") (EVar "owner")) (EVar "declared")) (EFieldAccess (EVar "object") "functions"))) (ELam ((PVar "entry")) (EApp (EVar "Ok") (ETuple (EVar "object") (EVar "entry"))))))))))))))))))))))))))))))
(DTypeSig false "runObject" (TyFun (TyTuple (TyCon "BytecodeObject") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "runObject" ((PTuple (PVar "object") (PVar "entry"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "encodeObject") (EVar "object")))) (ELam ((PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "vmLoadObject") (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes")))) (ELam ((PVar "program")) (EApp (EApp (EVar "vmRunInt") (EVar "program")) (EVar "entry")))))))
(DTypeSig true "runVmModules" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))))
(DFunDef false "runVmModules" ((PVar "runtimePath") (PVar "corePath") (PVar "entry") (PVar "roots")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "runtimePath"))) (ELam ((PVar "runtime")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "corePath"))) (ELam ((PVar "core")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "loadProgram") (EVar "entry")) (EVar "roots"))) (ELam ((PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "compileVmInt") (EApp (EVar "parse") (EVar "runtime"))) (EApp (EVar "desugar") (EApp (EVar "parse") (EVar "core")))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "owner") (PVar "decls"))) (ETuple (EVar "owner") (EApp (EVar "desugar") (EVar "decls"))))) (EVar "modules")))) (ELam ((PVar "object")) (EApp (EVar "runObject") (EVar "object")))))))))))
(DTypeSig true "runVmSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))))
(DFunDef false "runVmSource" ((PVar "runtimePath") (PVar "corePath") (PVar "sourcePath")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "runtimePath"))) (ELam ((PVar "runtime")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "corePath"))) (ELam ((PVar "core")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "sourcePath"))) (ELam ((PVar "source")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "compileVmInt") (EApp (EVar "parse") (EVar "runtime"))) (EApp (EVar "desugar") (EApp (EVar "parse") (EVar "core")))) (EListLit (ETuple (ELit (LString "sample")) (EApp (EVar "desugar") (EApp (EVar "parse") (EVar "source"))))))) (ELam ((PVar "object")) (EApp (EVar "runObject") (EVar "object")))))))))))
(DTypeSig true "printVmResult" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printVmResult" ((PCon "Ok" (PVar "value"))) (EApp (EDictApp "println") (EVar "value")))
(DFunDef false "printVmResult" ((PCon "Err" (PVar "reason"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "reason"))) (DoExpr (EApp (EVar "exit") (ELit (LInt 1))))))
