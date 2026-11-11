# META
source_lines=163
stages=DESUGAR,MARK
# SOURCE
import tools.vm_run.{compilePreparedVm, runScalarObject}
import backend.bc_object.{BytecodeObject, encodeObject}
import bytes as B
import frontend.ast.{Decl, TyConOrigin(..)}
import frontend.parser.{parseLocated}
import frontend.desugar.{desugar, desugarIn}
import types.typecheck.{defaultDriveInputs, elaborateModulesWithReport, tcMsg}
import types.tc_types.{DriveInputs(..)}
import types.program_facts.{factsOfElab}
import types.publish.{TcReport, CheckedProgram, PubScheme}
import types.repr.{Mono(..), Scheme(..), normalize}
import types.capability_manifest.{
  EntryKey(..), ManifestRequirement(..), ManifestSelector(..),
  InvocationProtocol(..)
}
import driver.loader.{
  loadProgramFilesLocatedE, loadErrorMessage, dropPathTriple
}
import list.{last}
import string.{join}
import map as M

scalarKinds : M.Map String Int
scalarKinds = M.fromList [
  ("Int", 0),
  ("Float", 1),
  ("U8", 2),
  ("U16", 3),
  ("U32", 4),
  ("U64", 5),
  ("I32", 6),
  ("I64", 7),
  ("Char", 8),
  ("Bool", 9),
  ("String", 10),
  ("Unit", 11),
]

scalarKind : Mono -> Option Int
scalarKind ty = match normalize ty
  TCon name OriginBuiltin => M.get name scalarKinds
  TQual inner _ => scalarKind inner
  _ => None

checkEntry : Option Int -> String -> CheckedProgram -> Result String Int
checkEntry expected owner checked =
  let schemes = M.fromList checked.cpSchemes
  let found = do
    moduleSchemes <- M.get owner schemes
    scheme <- M.get "main" (M.fromList moduleSchemes)
    let (Forall _ _ _ _ _ ty) = (scheme : PubScheme).psScheme
    scalarKind ty
  if expected == Some 0 && found /= Some 0 then
    Err "VM probe requires main : Int"
  else match found
    Some kind => Ok kind
    None => Err "VM value probe requires a builtin scalar main result"

export
compileVmInt : List Decl ->
  List Decl ->
  List (String, List Decl) ->
  Result String (BytecodeObject, Int)
compileVmInt runtime core modules = do
  (object, entry, _) <- compileVm (Some 0) runtime core modules
  Ok (object, entry)

export
compileVmScalar : List Decl ->
  List Decl ->
  List (String, List Decl) ->
  Result String (BytecodeObject, Int, Int)
compileVmScalar = compileVm None

compileVm : Option Int ->
  List Decl ->
  List Decl ->
  List (String, List Decl) ->
  Result String (BytecodeObject, Int, Int)
compileVm expected runtime core modules = do
  (owner, _) <- match last modules
    Some entry => Ok entry
    None => Err "VM probe has no entry module"
  let entryKey = EntryKey owner "main"
  let inputs = { defaultDriveInputs |
    diManifestRequests = [ExactEntry entryKey HostInvocation],
  }
  let (elab, report, _) =
    elaborateModulesWithReport inputs False None runtime core modules
  let errors =
    flatMap
      ((_, (_, errors, _)) => map tcMsg errors)
      (report : TcReport).trDiagnostics
  _ <- if isEmpty errors then Ok () else Err (join "\n" errors)
  checked <- match report.trChecked
    Some checked => Ok checked
    None => Err "VM probe requires a checked program"
  kind <- checkEntry expected owner checked
  (object, entry) <- compilePreparedVm
    (CheckedEntry entryKey HostInvocation)
    owner
    runtime
    (factsOfElab elab)
    elab.erCore
    elab.erModules
  Ok (object, entry, kind)

export
runVmModules : String ->
  String ->
  String ->
  List String ->
  <IO> Result String String
runVmModules runtimePath corePath entry roots = do
  runtime <- readFile runtimePath
  core <- readFile corePath
  loaded <- mapErr
    loadErrorMessage
    (loadProgramFilesLocatedE (_ => None) entry roots)
  let modules = map dropPathTriple loaded
  object <- compileVmScalar
    (parseLocated runtime)
    (desugar (parseLocated core))
    (map ((owner, decls) => (owner, desugarIn owner decls)) modules)
  runScalarObject object

export
runVmSource : String -> String -> String -> <IO> Result String String
runVmSource runtimePath corePath sourcePath = do
  object <- prepareVmSource None runtimePath corePath sourcePath
  runScalarObject object

prepareVmSource : Option Int ->
  String ->
  String ->
  String ->
  <IO> Result String (BytecodeObject, Int, Int)
prepareVmSource expected runtimePath corePath sourcePath = do
  runtime <- readFile runtimePath
  core <- readFile corePath
  source <- readFile sourcePath
  compileVm expected (parseLocated runtime) (desugar (parseLocated core)) [
    ("sample", desugarIn "sample" (parseLocated source)),
  ]

export
writeVmIntObject : String ->
  String ->
  String ->
  String ->
  <IO> Result String Int
writeVmIntObject runtimePath corePath sourcePath output = do
  (object, entry, _) <- prepareVmSource (Some 0) runtimePath corePath sourcePath
  bytes <- mapErr display (encodeObject object)
  _ <- writeFileBytes output (B.toArray bytes)
  Ok entry

export
printVmResult : Result String String -> <IO> Unit
printVmResult (Ok value) = println value
printVmResult (Err reason) =
  ePutStrLn reason
  exit 1
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "vm_run") ((mem "compilePreparedVm" false) (mem "runScalarObject" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "encodeObject" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "TyConOrigin" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocated" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false) (mem "desugarIn" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "defaultDriveInputs" false) (mem "elaborateModulesWithReport" false) (mem "tcMsg" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElab" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" false) (mem "CheckedProgram" false) (mem "PubScheme" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "ManifestRequirement" true) (mem "ManifestSelector" true) (mem "InvocationProtocol" true))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesLocatedE" false) (mem "loadErrorMessage" false) (mem "dropPathTriple" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseAlias ("map") "M"))
(DTypeSig false "scalarKinds" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")))
(DFunDef false "scalarKinds" () (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LString "Int")) (ELit (LInt 0))) (ETuple (ELit (LString "Float")) (ELit (LInt 1))) (ETuple (ELit (LString "U8")) (ELit (LInt 2))) (ETuple (ELit (LString "U16")) (ELit (LInt 3))) (ETuple (ELit (LString "U32")) (ELit (LInt 4))) (ETuple (ELit (LString "U64")) (ELit (LInt 5))) (ETuple (ELit (LString "I32")) (ELit (LInt 6))) (ETuple (ELit (LString "I64")) (ELit (LInt 7))) (ETuple (ELit (LString "Char")) (ELit (LInt 8))) (ETuple (ELit (LString "Bool")) (ELit (LInt 9))) (ETuple (ELit (LString "String")) (ELit (LInt 10))) (ETuple (ELit (LString "Unit")) (ELit (LInt 11))))))
(DTypeSig false "scalarKind" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "scalarKind" ((PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TCon" (PVar "name") (PCon "OriginBuiltin")) () (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "scalarKinds"))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "scalarKind") (EVar "inner"))) (arm PWild () (EVar "None"))))
(DTypeSig false "checkEntry" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "CheckedProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "checkEntry" ((PVar "expected") (PVar "owner") (PVar "checked")) (EBlock (DoLet false false (PVar "schemes") (EApp (EVar "M.fromList") (EFieldAccess (EVar "checked") "cpSchemes"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (EVar "owner")) (EVar "schemes"))) (ELam ((PVar "moduleSchemes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (ELit (LString "main"))) (EApp (EVar "M.fromList") (EVar "moduleSchemes")))) (ELam ((PVar "scheme")) (ELet false (PCon "Forall" PWild PWild PWild PWild PWild (PVar "ty")) (EFieldAccess (EAnnot (EVar "scheme") (TyCon "PubScheme")) "psScheme") (EApp (EVar "scalarKind") (EVar "ty")))))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "expected") (EApp (EVar "Some") (ELit (LInt 0)))) (EBinOp "/=" (EVar "found") (EApp (EVar "Some") (ELit (LInt 0))))) (EApp (EVar "Err") (ELit (LString "VM probe requires main : Int"))) (EMatch (EVar "found") (arm (PCon "Some" (PVar "kind")) () (EApp (EVar "Ok") (EVar "kind"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "VM value probe requires a builtin scalar main result")))))))))
(DTypeSig true "compileVmInt" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "BytecodeObject") (TyCon "Int")))))))
(DFunDef false "compileVmInt" ((PVar "runtime") (PVar "core") (PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "compileVm") (EApp (EVar "Some") (ELit (LInt 0)))) (EVar "runtime")) (EVar "core")) (EVar "modules"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "object") (PVar "entry") PWild) () (EApp (EVar "Ok") (ETuple (EVar "object") (EVar "entry"))))))))
(DTypeSig true "compileVmScalar" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "BytecodeObject") (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "compileVmScalar" () (EApp (EVar "compileVm") (EVar "None")))
(DTypeSig false "compileVm" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "BytecodeObject") (TyCon "Int") (TyCon "Int"))))))))
(DFunDef false "compileVm" ((PVar "expected") (PVar "runtime") (PVar "core") (PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "last") (EVar "modules")) (arm (PCon "Some" (PVar "entry")) () (EApp (EVar "Ok") (EVar "entry"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "VM probe has no entry module")))))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "owner") PWild) () (ELet false (PVar "entryKey") (EApp (EApp (EVar "EntryKey") (EVar "owner")) (ELit (LString "main"))) (ELet false (PVar "inputs") (ERecordUpdate (EVar "defaultDriveInputs") ((fa "diManifestRequests" (EListLit (EApp (EApp (EVar "ExactEntry") (EVar "entryKey")) (EVar "HostInvocation")))))) (ELet false (PTuple (PVar "elab") (PVar "report") PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "inputs")) (EVar "False")) (EVar "None")) (EVar "runtime")) (EVar "core")) (EVar "modules")) (ELet false (PVar "errors") (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild (PTuple PWild (PVar "errors") PWild))) (EApp (EApp (EVar "map") (EVar "tcMsg")) (EVar "errors")))) (EFieldAccess (EAnnot (EVar "report") (TyCon "TcReport")) "trDiagnostics")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EVar "isEmpty") (EVar "errors")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "errors"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EVar "report") "trChecked") (arm (PCon "Some" (PVar "checked")) () (EApp (EVar "Ok") (EVar "checked"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "VM probe requires a checked program")))))) (ELam ((PVar "checked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkEntry") (EVar "expected")) (EVar "owner")) (EVar "checked"))) (ELam ((PVar "kind")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compilePreparedVm") (EApp (EApp (EVar "CheckedEntry") (EVar "entryKey")) (EVar "HostInvocation"))) (EVar "owner")) (EVar "runtime")) (EApp (EVar "factsOfElab") (EVar "elab"))) (EFieldAccess (EVar "elab") "erCore")) (EFieldAccess (EVar "elab") "erModules"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "object") (PVar "entry")) () (EApp (EVar "Ok") (ETuple (EVar "object") (EVar "entry") (EVar "kind"))))))))))))))))))))))
(DTypeSig true "runVmModules" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "runVmModules" ((PVar "runtimePath") (PVar "corePath") (PVar "entry") (PVar "roots")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "runtimePath"))) (ELam ((PVar "runtime")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "corePath"))) (ELam ((PVar "core")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "loadErrorMessage")) (EApp (EApp (EApp (EVar "loadProgramFilesLocatedE") (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots")))) (ELam ((PVar "loaded")) (ELet false (PVar "modules") (EApp (EApp (EVar "map") (EVar "dropPathTriple")) (EVar "loaded")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "compileVmScalar") (EApp (EVar "parseLocated") (EVar "runtime"))) (EApp (EVar "desugar") (EApp (EVar "parseLocated") (EVar "core")))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "owner") (PVar "decls"))) (ETuple (EVar "owner") (EApp (EApp (EVar "desugarIn") (EVar "owner")) (EVar "decls"))))) (EVar "modules")))) (ELam ((PVar "object")) (EApp (EVar "runScalarObject") (EVar "object"))))))))))))
(DTypeSig true "runVmSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "runVmSource" ((PVar "runtimePath") (PVar "corePath") (PVar "sourcePath")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "prepareVmSource") (EVar "None")) (EVar "runtimePath")) (EVar "corePath")) (EVar "sourcePath"))) (ELam ((PVar "object")) (EApp (EVar "runScalarObject") (EVar "object")))))
(DTypeSig false "prepareVmSource" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "BytecodeObject") (TyCon "Int") (TyCon "Int")))))))))
(DFunDef false "prepareVmSource" ((PVar "expected") (PVar "runtimePath") (PVar "corePath") (PVar "sourcePath")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "runtimePath"))) (ELam ((PVar "runtime")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "corePath"))) (ELam ((PVar "core")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "sourcePath"))) (ELam ((PVar "source")) (EApp (EApp (EApp (EApp (EVar "compileVm") (EVar "expected")) (EApp (EVar "parseLocated") (EVar "runtime"))) (EApp (EVar "desugar") (EApp (EVar "parseLocated") (EVar "core")))) (EListLit (ETuple (ELit (LString "sample")) (EApp (EApp (EVar "desugarIn") (ELit (LString "sample"))) (EApp (EVar "parseLocated") (EVar "source")))))))))))))
(DTypeSig true "writeVmIntObject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))))
(DFunDef false "writeVmIntObject" ((PVar "runtimePath") (PVar "corePath") (PVar "sourcePath") (PVar "output")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "prepareVmSource") (EApp (EVar "Some") (ELit (LInt 0)))) (EVar "runtimePath")) (EVar "corePath")) (EVar "sourcePath"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "object") (PVar "entry") PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "encodeObject") (EVar "object")))) (ELam ((PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EVar "output")) (EApp (EVar "B.toArray") (EVar "bytes")))) (ELam (PWild) (EApp (EVar "Ok") (EVar "entry")))))))))))
(DTypeSig true "printVmResult" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printVmResult" ((PCon "Ok" (PVar "value"))) (EApp (EVar "println") (EVar "value")))
(DFunDef false "printVmResult" ((PCon "Err" (PVar "reason"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "reason"))) (DoExpr (EApp (EVar "exit") (ELit (LInt 1))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "vm_run") ((mem "compilePreparedVm" false) (mem "runScalarObject" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "encodeObject" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "TyConOrigin" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocated" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false) (mem "desugarIn" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "defaultDriveInputs" false) (mem "elaborateModulesWithReport" false) (mem "tcMsg" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElab" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" false) (mem "CheckedProgram" false) (mem "PubScheme" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "ManifestRequirement" true) (mem "ManifestSelector" true) (mem "InvocationProtocol" true))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesLocatedE" false) (mem "loadErrorMessage" false) (mem "dropPathTriple" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseAlias ("map") "M"))
(DTypeSig false "scalarKinds" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")))
(DFunDef false "scalarKinds" () (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LString "Int")) (ELit (LInt 0))) (ETuple (ELit (LString "Float")) (ELit (LInt 1))) (ETuple (ELit (LString "U8")) (ELit (LInt 2))) (ETuple (ELit (LString "U16")) (ELit (LInt 3))) (ETuple (ELit (LString "U32")) (ELit (LInt 4))) (ETuple (ELit (LString "U64")) (ELit (LInt 5))) (ETuple (ELit (LString "I32")) (ELit (LInt 6))) (ETuple (ELit (LString "I64")) (ELit (LInt 7))) (ETuple (ELit (LString "Char")) (ELit (LInt 8))) (ETuple (ELit (LString "Bool")) (ELit (LInt 9))) (ETuple (ELit (LString "String")) (ELit (LInt 10))) (ETuple (ELit (LString "Unit")) (ELit (LInt 11))))))
(DTypeSig false "scalarKind" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "scalarKind" ((PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TCon" (PVar "name") (PCon "OriginBuiltin")) () (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "scalarKinds"))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "scalarKind") (EVar "inner"))) (arm PWild () (EVar "None"))))
(DTypeSig false "checkEntry" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "CheckedProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "checkEntry" ((PVar "expected") (PVar "owner") (PVar "checked")) (EBlock (DoLet false false (PVar "schemes") (EApp (EVar "M.fromList") (EFieldAccess (EVar "checked") "cpSchemes"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (EVar "owner")) (EVar "schemes"))) (ELam ((PVar "moduleSchemes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (ELit (LString "main"))) (EApp (EVar "M.fromList") (EVar "moduleSchemes")))) (ELam ((PVar "scheme")) (ELet false (PCon "Forall" PWild PWild PWild PWild PWild (PVar "ty")) (EFieldAccess (EAnnot (EVar "scheme") (TyCon "PubScheme")) "psScheme") (EApp (EVar "scalarKind") (EVar "ty")))))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "expected") (EApp (EVar "Some") (ELit (LInt 0)))) (EBinOp "/=" (EVar "found") (EApp (EVar "Some") (ELit (LInt 0))))) (EApp (EVar "Err") (ELit (LString "VM probe requires main : Int"))) (EMatch (EVar "found") (arm (PCon "Some" (PVar "kind")) () (EApp (EVar "Ok") (EVar "kind"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "VM value probe requires a builtin scalar main result")))))))))
(DTypeSig true "compileVmInt" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "BytecodeObject") (TyCon "Int")))))))
(DFunDef false "compileVmInt" ((PVar "runtime") (PVar "core") (PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "compileVm") (EApp (EVar "Some") (ELit (LInt 0)))) (EVar "runtime")) (EVar "core")) (EVar "modules"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "object") (PVar "entry") PWild) () (EApp (EVar "Ok") (ETuple (EVar "object") (EVar "entry"))))))))
(DTypeSig true "compileVmScalar" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "BytecodeObject") (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "compileVmScalar" () (EApp (EVar "compileVm") (EVar "None")))
(DTypeSig false "compileVm" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "BytecodeObject") (TyCon "Int") (TyCon "Int"))))))))
(DFunDef false "compileVm" ((PVar "expected") (PVar "runtime") (PVar "core") (PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "last") (EVar "modules")) (arm (PCon "Some" (PVar "entry")) () (EApp (EVar "Ok") (EVar "entry"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "VM probe has no entry module")))))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "owner") PWild) () (ELet false (PVar "entryKey") (EApp (EApp (EVar "EntryKey") (EVar "owner")) (ELit (LString "main"))) (ELet false (PVar "inputs") (ERecordUpdate (EVar "defaultDriveInputs") ((fa "diManifestRequests" (EListLit (EApp (EApp (EVar "ExactEntry") (EVar "entryKey")) (EVar "HostInvocation")))))) (ELet false (PTuple (PVar "elab") (PVar "report") PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "inputs")) (EVar "False")) (EVar "None")) (EVar "runtime")) (EVar "core")) (EVar "modules")) (ELet false (PVar "errors") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild (PTuple PWild (PVar "errors") PWild))) (EApp (EApp (EMethodRef "map") (EVar "tcMsg")) (EVar "errors")))) (EFieldAccess (EAnnot (EVar "report") (TyCon "TcReport")) "trDiagnostics")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EMethodRef "isEmpty") (EVar "errors")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "errors"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EVar "report") "trChecked") (arm (PCon "Some" (PVar "checked")) () (EApp (EVar "Ok") (EVar "checked"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "VM probe requires a checked program")))))) (ELam ((PVar "checked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkEntry") (EVar "expected")) (EVar "owner")) (EVar "checked"))) (ELam ((PVar "kind")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compilePreparedVm") (EApp (EApp (EVar "CheckedEntry") (EVar "entryKey")) (EVar "HostInvocation"))) (EVar "owner")) (EVar "runtime")) (EApp (EVar "factsOfElab") (EVar "elab"))) (EFieldAccess (EVar "elab") "erCore")) (EFieldAccess (EVar "elab") "erModules"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "object") (PVar "entry")) () (EApp (EVar "Ok") (ETuple (EVar "object") (EVar "entry") (EVar "kind"))))))))))))))))))))))
(DTypeSig true "runVmModules" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "runVmModules" ((PVar "runtimePath") (PVar "corePath") (PVar "entry") (PVar "roots")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "runtimePath"))) (ELam ((PVar "runtime")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "corePath"))) (ELam ((PVar "core")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "loadErrorMessage")) (EApp (EApp (EApp (EVar "loadProgramFilesLocatedE") (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots")))) (ELam ((PVar "loaded")) (ELet false (PVar "modules") (EApp (EApp (EMethodRef "map") (EVar "dropPathTriple")) (EVar "loaded")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "compileVmScalar") (EApp (EVar "parseLocated") (EVar "runtime"))) (EApp (EVar "desugar") (EApp (EVar "parseLocated") (EVar "core")))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "owner") (PVar "decls"))) (ETuple (EVar "owner") (EApp (EApp (EVar "desugarIn") (EVar "owner")) (EVar "decls"))))) (EVar "modules")))) (ELam ((PVar "object")) (EApp (EVar "runScalarObject") (EVar "object"))))))))))))
(DTypeSig true "runVmSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "runVmSource" ((PVar "runtimePath") (PVar "corePath") (PVar "sourcePath")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "prepareVmSource") (EVar "None")) (EVar "runtimePath")) (EVar "corePath")) (EVar "sourcePath"))) (ELam ((PVar "object")) (EApp (EVar "runScalarObject") (EVar "object")))))
(DTypeSig false "prepareVmSource" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "BytecodeObject") (TyCon "Int") (TyCon "Int")))))))))
(DFunDef false "prepareVmSource" ((PVar "expected") (PVar "runtimePath") (PVar "corePath") (PVar "sourcePath")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "runtimePath"))) (ELam ((PVar "runtime")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "corePath"))) (ELam ((PVar "core")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "sourcePath"))) (ELam ((PVar "source")) (EApp (EApp (EApp (EApp (EVar "compileVm") (EVar "expected")) (EApp (EVar "parseLocated") (EVar "runtime"))) (EApp (EVar "desugar") (EApp (EVar "parseLocated") (EVar "core")))) (EListLit (ETuple (ELit (LString "sample")) (EApp (EApp (EVar "desugarIn") (ELit (LString "sample"))) (EApp (EVar "parseLocated") (EVar "source")))))))))))))
(DTypeSig true "writeVmIntObject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))))
(DFunDef false "writeVmIntObject" ((PVar "runtimePath") (PVar "corePath") (PVar "sourcePath") (PVar "output")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "prepareVmSource") (EApp (EVar "Some") (ELit (LInt 0)))) (EVar "runtimePath")) (EVar "corePath")) (EVar "sourcePath"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "object") (PVar "entry") PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "encodeObject") (EVar "object")))) (ELam ((PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EVar "output")) (EApp (EVar "B.toArray") (EVar "bytes")))) (ELam (PWild) (EApp (EVar "Ok") (EVar "entry")))))))))))
(DTypeSig true "printVmResult" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printVmResult" ((PCon "Ok" (PVar "value"))) (EApp (EDictApp "println") (EVar "value")))
(DFunDef false "printVmResult" ((PCon "Err" (PVar "reason"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "reason"))) (DoExpr (EApp (EVar "exit") (ELit (LInt 1))))))
