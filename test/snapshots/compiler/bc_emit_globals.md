# META
source_lines=128
stages=DESUGAR,MARK
# SOURCE
import backend.bc_emit_state.{
  EmitState, EmitFault(..), reference, instruction, newFunction,
  FunctionUnit(..), literal
}
import backend.bc_frames.{FunctionFrame(..)}
import backend.bc_object.{Reference(..), FunctionCode(..)}
import backend.bc_asm.{assemble}
import backend.global_plan.{GlobalInitPlan, ModuleInit, initialisedModules}
import frontend.ast.{Lit(..), noDeclLoc}
import ir.core_ir.{DeclFacts, isModuleMain}
import map as M
import list.{reverse}

-- `main` is the program body, never a value: it has no cell and no init order
-- (spec rule I4). A read of it is a closure over its function, which nothing
-- applies, as eval's read of `main` is a deferred thunk nothing forces. As the
-- entry's own result it stands in a Unit position, which carries no value, so
-- the entry check (`mdk_vm_run_scalar`) takes it for `()` as eval does.
export
reserveGlobalValues : EmitState -> DeclFacts -> Unit
reserveGlobalValues state facts = walk (M.entries !state.globals)
  where
    walk [] = ()
    walk ((name, (_, arity)) :: rest) =
      if arity == 0 && name /= "main" && not (isModuleMain facts name) then
        let index = reference state (GlobalDefinition name)
        state.globalValues := M.set name index !state.globalValues
      walk rest

-- The values this object initialises, in plan order. A value another artifact
-- owns (a `GlobalImport`, with no local value function) is initialised there.
initNames : Bool ->
  EmitState ->
  String ->
  GlobalInitPlan ->
  Result EmitFault (List String)
initNames whole state moduleName plan = go (initialisedModules plan) empty []
  where
    imported =
      M.fromList
        (flatMap
          (ref => match ref
            GlobalImport _ name => [(name, ())]
            _ => [])
          !state.references)
    go [] seen names =
      if M.size seen + M.size imported /= M.size !state.globalValues then
        Err (EmitFault moduleName "initializer plan omits local values")
      else
        Ok (reverse names)
    go (row :: rest) seen names =
      if not whole
        && (row : ModuleInit).module /= ""
        && row.module /= moduleName then
        Err (EmitFault moduleName "initializer plan contains another module")
      else do
        (seen2, names2) <- add row.values seen names
        go rest seen2 names2
    add [] seen names = Ok (seen, names)
    add (name :: rest) seen names =
      if M.has name imported then
        add rest seen names
      else if M.has name seen || not (M.has name !state.globalValues) then
        Err (EmitFault name "initializer plan has a duplicate or unknown value")
      else
        add rest (M.set name () seen) (name :: names)

export
emitInitializer : EmitState ->
  String ->
  GlobalInitPlan ->
  Result EmitFault (Option Int)
emitInitializer = emitInitializerWith False

export
emitProgramInitializer : EmitState ->
  String ->
  GlobalInitPlan ->
  Result EmitFault (Option Int)
emitProgramInitializer = emitInitializerWith True

emitInitializerWith : Bool ->
  EmitState ->
  String ->
  GlobalInitPlan ->
  Result EmitFault (Option Int)
emitInitializerWith whole state moduleName plan = do
  names <- initNames whole state moduleName plan
  if isEmpty names then Ok None else emitValues state moduleName names

emitValues : EmitState -> String -> List String -> Result EmitFault (Option Int)
emitValues state moduleName names =
  let index = !state.nextFunction
  let name = "<initializer:" ++ moduleName ++ ">"
  let output =
    newFunction
      (FunctionUnit moduleName name index (FunctionFrame 0 0 0 [] [] noDeclLoc))
  let emitOne value = match (
    M.get value !state.globals,
    M.get value !state.globalValues,
  )
    (Some (entry, 0), Some global) =>
      instruction output 29 [entry, 0]
      Ok (instruction output 6 [global])
    _ => Err (EmitFault value "initializer has no closed value function")
  do
    emitAll emitOne names
    unit <- literal state LUnit
    let _ = instruction output 0 [unit]
    let _ = instruction output 35 []
    assembled <- match assemble (reverse !output.code) []
      Ok result => Ok result
      Err fault => Err (EmitFault name (display fault))
    let _ = state.nextFunction := index + 1
    let _ =
      state.functions :=
        M.set index (FunctionCode name 0 0 0 assembled.code) !state.functions
    Ok (Some index)

emitAll : (String -> Result EmitFault Unit) ->
  List String ->
  Result EmitFault Unit
emitAll emitOne = go
  where
    go [] = Ok ()
    go (name :: rest) = do
      emitOne name
      go rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "EmitState" false) (mem "EmitFault" true) (mem "reference" false) (mem "instruction" false) (mem "newFunction" false) (mem "FunctionUnit" true) (mem "literal" false))))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "FunctionFrame" true))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "Reference" true) (mem "FunctionCode" true))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "assemble" false))))
(DUse false (UseGroup ("backend" "global_plan") ((mem "GlobalInitPlan" false) (mem "ModuleInit" false) (mem "initialisedModules" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "DeclFacts" false) (mem "isModuleMain" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DTypeSig true "reserveGlobalValues" (TyFun (TyCon "EmitState") (TyFun (TyCon "DeclFacts") (TyCon "Unit"))))
(DFunDef false "reserveGlobalValues" ((PVar "state") (PVar "facts")) (ELetGroup ((lgb "walk" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "name") (PTuple PWild (PVar "arity"))) (PVar "rest"))) (EBlock (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "arity") (ELit (LInt 0))) (EBinOp "/=" (EVar "name") (ELit (LString "main")))) (EApp (EVar "not") (EApp (EApp (EVar "isModuleMain") (EVar "facts")) (EVar "name")))) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EVar "GlobalDefinition") (EVar "name")))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "state") "globalValues")) (EApp (EApp (EApp (EVar "M.set") (EVar "name")) (EVar "index")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues")))))) (ELit LUnit))) (DoExpr (EApp (EVar "walk") (EVar "rest"))))))) (EApp (EVar "walk") (EApp (EVar "M.entries") (EUnOp "!" (EFieldAccess (EVar "state") "globals"))))))
(DTypeSig false "initNames" (TyFun (TyCon "Bool") (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "GlobalInitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "initNames" ((PVar "whole") (PVar "state") (PVar "moduleName") (PVar "plan")) (ELetGroup ((lgb "imported" (clause () (EApp (EVar "M.fromList") (EApp (EApp (EVar "flatMap") (ELam ((PVar "ref")) (EMatch (EVar "ref") (arm (PCon "GlobalImport" PWild (PVar "name")) () (EListLit (ETuple (EVar "name") (ELit LUnit)))) (arm PWild () (EListLit))))) (EUnOp "!" (EFieldAccess (EVar "state") "references")))))) (lgb "go" (clause ((PList) (PVar "seen") (PVar "names")) (EIf (EBinOp "/=" (EBinOp "+" (EApp (EVar "M.size") (EVar "seen")) (EApp (EVar "M.size") (EVar "imported"))) (EApp (EVar "M.size") (EUnOp "!" (EFieldAccess (EVar "state") "globalValues")))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "moduleName")) (ELit (LString "initializer plan omits local values")))) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "names"))))) (clause ((PCons (PVar "row") (PVar "rest")) (PVar "seen") (PVar "names")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "whole")) (EBinOp "/=" (EFieldAccess (EAnnot (EVar "row") (TyCon "ModuleInit")) "module") (ELit (LString "")))) (EBinOp "/=" (EFieldAccess (EVar "row") "module") (EVar "moduleName"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "moduleName")) (ELit (LString "initializer plan contains another module")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "add") (EFieldAccess (EVar "row") "values")) (EVar "seen")) (EVar "names"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "seen2") (PVar "names2")) () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen2")) (EVar "names2"))))))))) (lgb "add" (clause ((PList) (PVar "seen") (PVar "names")) (EApp (EVar "Ok") (ETuple (EVar "seen") (EVar "names")))) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "seen") (PVar "names")) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "imported")) (EApp (EApp (EApp (EVar "add") (EVar "rest")) (EVar "seen")) (EVar "names")) (EIf (EBinOp "||" (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "seen")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues"))))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "initializer plan has a duplicate or unknown value")))) (EApp (EApp (EApp (EVar "add") (EVar "rest")) (EApp (EApp (EApp (EVar "M.set") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EBinOp "::" (EVar "name") (EVar "names")))))))) (EApp (EApp (EApp (EVar "go") (EApp (EVar "initialisedModules") (EVar "plan"))) (EVar "empty")) (EListLit))))
(DTypeSig true "emitInitializer" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "GlobalInitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "emitInitializer" () (EApp (EVar "emitInitializerWith") (EVar "False")))
(DTypeSig true "emitProgramInitializer" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "GlobalInitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "emitProgramInitializer" () (EApp (EVar "emitInitializerWith") (EVar "True")))
(DTypeSig false "emitInitializerWith" (TyFun (TyCon "Bool") (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "GlobalInitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "Option") (TyCon "Int"))))))))
(DFunDef false "emitInitializerWith" ((PVar "whole") (PVar "state") (PVar "moduleName") (PVar "plan")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "initNames") (EVar "whole")) (EVar "state")) (EVar "moduleName")) (EVar "plan"))) (ELam ((PVar "names")) (EIf (EApp (EVar "isEmpty") (EVar "names")) (EApp (EVar "Ok") (EVar "None")) (EApp (EApp (EApp (EVar "emitValues") (EVar "state")) (EVar "moduleName")) (EVar "names"))))))
(DTypeSig false "emitValues" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "emitValues" ((PVar "state") (PVar "moduleName") (PVar "names")) (EBlock (DoLet false false (PVar "index") (EUnOp "!" (EFieldAccess (EVar "state") "nextFunction"))) (DoLet false false (PVar "name") (EBinOp "++" (EBinOp "++" (ELit (LString "<initializer:")) (EVar "moduleName")) (ELit (LString ">")))) (DoLet false false (PVar "output") (EApp (EVar "newFunction") (EApp (EApp (EApp (EApp (EVar "FunctionUnit") (EVar "moduleName")) (EVar "name")) (EVar "index")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FunctionFrame") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)) (EListLit)) (EVar "noDeclLoc"))))) (DoLet false true (PVar "emitOne") (ELam ((PVar "value")) (EMatch (ETuple (EApp (EApp (EVar "M.get") (EVar "value")) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))) (EApp (EApp (EVar "M.get") (EVar "value")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues")))) (arm (PTuple (PCon "Some" (PTuple (PVar "entry") (PLit (LInt 0)))) (PCon "Some" (PVar "global"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 29))) (EListLit (EVar "entry") (ELit (LInt 0))))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 6))) (EListLit (EVar "global"))))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "value")) (ELit (LString "initializer has no closed value function")))))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitAll") (EVar "emitOne")) (EVar "names"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EVar "LUnit"))) (ELam ((PVar "unit")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "unit"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 35))) (EListLit)) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "assemble") (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "output") "code")))) (EListLit)) (arm (PCon "Ok" (PVar "result")) () (EApp (EVar "Ok") (EVar "result"))) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (EApp (EVar "display") (EVar "fault"))))))) (ELam ((PVar "assembled")) (ELet false PWild (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "state") "nextFunction")) (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (ELet false PWild (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "state") "functions")) (EApp (EApp (EApp (EVar "M.set") (EVar "index")) (EApp (EApp (EApp (EApp (EApp (EVar "FunctionCode") (EVar "name")) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EFieldAccess (EVar "assembled") "code"))) (EUnOp "!" (EFieldAccess (EVar "state") "functions")))) (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "index"))))))))))))))))
(DTypeSig false "emitAll" (TyFun (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))
(DFunDef false "emitAll" ((PVar "emitOne")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "name") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "emitOne") (EVar "name"))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))) (EVar "go")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "EmitState" false) (mem "EmitFault" true) (mem "reference" false) (mem "instruction" false) (mem "newFunction" false) (mem "FunctionUnit" true) (mem "literal" false))))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "FunctionFrame" true))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "Reference" true) (mem "FunctionCode" true))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "assemble" false))))
(DUse false (UseGroup ("backend" "global_plan") ((mem "GlobalInitPlan" false) (mem "ModuleInit" false) (mem "initialisedModules" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "DeclFacts" false) (mem "isModuleMain" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DTypeSig true "reserveGlobalValues" (TyFun (TyCon "EmitState") (TyFun (TyCon "DeclFacts") (TyCon "Unit"))))
(DFunDef false "reserveGlobalValues" ((PVar "state") (PVar "facts")) (ELetGroup ((lgb "walk" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "name") (PTuple PWild (PVar "arity"))) (PVar "rest"))) (EBlock (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "arity") (ELit (LInt 0))) (EBinOp "/=" (EVar "name") (ELit (LString "main")))) (EApp (EVar "not") (EApp (EApp (EVar "isModuleMain") (EVar "facts")) (EVar "name")))) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EVar "GlobalDefinition") (EVar "name")))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "state") "globalValues")) (EApp (EApp (EApp (EVar "M.set") (EVar "name")) (EMethodRef "index")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues")))))) (ELit LUnit))) (DoExpr (EApp (EVar "walk") (EVar "rest"))))))) (EApp (EVar "walk") (EApp (EVar "M.entries") (EUnOp "!" (EFieldAccess (EVar "state") "globals"))))))
(DTypeSig false "initNames" (TyFun (TyCon "Bool") (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "GlobalInitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "initNames" ((PVar "whole") (PVar "state") (PVar "moduleName") (PVar "plan")) (ELetGroup ((lgb "imported" (clause () (EApp (EVar "M.fromList") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "ref")) (EMatch (EVar "ref") (arm (PCon "GlobalImport" PWild (PVar "name")) () (EListLit (ETuple (EVar "name") (ELit LUnit)))) (arm PWild () (EListLit))))) (EUnOp "!" (EFieldAccess (EVar "state") "references")))))) (lgb "go" (clause ((PList) (PVar "seen") (PVar "names")) (EIf (EBinOp "/=" (EBinOp "+" (EApp (EVar "M.size") (EVar "seen")) (EApp (EVar "M.size") (EVar "imported"))) (EApp (EVar "M.size") (EUnOp "!" (EFieldAccess (EVar "state") "globalValues")))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "moduleName")) (ELit (LString "initializer plan omits local values")))) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "names"))))) (clause ((PCons (PVar "row") (PVar "rest")) (PVar "seen") (PVar "names")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "whole")) (EBinOp "/=" (EFieldAccess (EAnnot (EVar "row") (TyCon "ModuleInit")) "module") (ELit (LString "")))) (EBinOp "/=" (EFieldAccess (EVar "row") "module") (EVar "moduleName"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "moduleName")) (ELit (LString "initializer plan contains another module")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EMethodRef "add") (EFieldAccess (EVar "row") "values")) (EVar "seen")) (EVar "names"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "seen2") (PVar "names2")) () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen2")) (EVar "names2"))))))))) (lgb "add" (clause ((PList) (PVar "seen") (PVar "names")) (EApp (EVar "Ok") (ETuple (EVar "seen") (EVar "names")))) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "seen") (PVar "names")) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "imported")) (EApp (EApp (EApp (EMethodRef "add") (EVar "rest")) (EVar "seen")) (EVar "names")) (EIf (EBinOp "||" (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "seen")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues"))))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "initializer plan has a duplicate or unknown value")))) (EApp (EApp (EApp (EMethodRef "add") (EVar "rest")) (EApp (EApp (EApp (EVar "M.set") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EBinOp "::" (EVar "name") (EVar "names")))))))) (EApp (EApp (EApp (EVar "go") (EApp (EVar "initialisedModules") (EVar "plan"))) (EMethodRef "empty")) (EListLit))))
(DTypeSig true "emitInitializer" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "GlobalInitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "emitInitializer" () (EApp (EVar "emitInitializerWith") (EVar "False")))
(DTypeSig true "emitProgramInitializer" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "GlobalInitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "emitProgramInitializer" () (EApp (EVar "emitInitializerWith") (EVar "True")))
(DTypeSig false "emitInitializerWith" (TyFun (TyCon "Bool") (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "GlobalInitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "Option") (TyCon "Int"))))))))
(DFunDef false "emitInitializerWith" ((PVar "whole") (PVar "state") (PVar "moduleName") (PVar "plan")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "initNames") (EVar "whole")) (EVar "state")) (EVar "moduleName")) (EVar "plan"))) (ELam ((PVar "names")) (EIf (EApp (EMethodRef "isEmpty") (EVar "names")) (EApp (EVar "Ok") (EVar "None")) (EApp (EApp (EApp (EVar "emitValues") (EVar "state")) (EVar "moduleName")) (EVar "names"))))))
(DTypeSig false "emitValues" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "emitValues" ((PVar "state") (PVar "moduleName") (PVar "names")) (EBlock (DoLet false false (PVar "index") (EUnOp "!" (EFieldAccess (EVar "state") "nextFunction"))) (DoLet false false (PVar "name") (EBinOp "++" (EBinOp "++" (ELit (LString "<initializer:")) (EVar "moduleName")) (ELit (LString ">")))) (DoLet false false (PVar "output") (EApp (EVar "newFunction") (EApp (EApp (EApp (EApp (EVar "FunctionUnit") (EVar "moduleName")) (EVar "name")) (EMethodRef "index")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FunctionFrame") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)) (EListLit)) (EVar "noDeclLoc"))))) (DoLet false true (PVar "emitOne") (ELam ((PVar "value")) (EMatch (ETuple (EApp (EApp (EVar "M.get") (EVar "value")) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))) (EApp (EApp (EVar "M.get") (EVar "value")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues")))) (arm (PTuple (PCon "Some" (PTuple (PVar "entry") (PLit (LInt 0)))) (PCon "Some" (PVar "global"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 29))) (EListLit (EVar "entry") (ELit (LInt 0))))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 6))) (EListLit (EVar "global"))))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "value")) (ELit (LString "initializer has no closed value function")))))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitAll") (EVar "emitOne")) (EVar "names"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EVar "LUnit"))) (ELam ((PVar "unit")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "unit"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 35))) (EListLit)) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "assemble") (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "output") "code")))) (EListLit)) (arm (PCon "Ok" (PVar "result")) () (EApp (EVar "Ok") (EVar "result"))) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (EApp (EMethodRef "display") (EVar "fault"))))))) (ELam ((PVar "assembled")) (ELet false PWild (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "state") "nextFunction")) (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (ELet false PWild (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "state") "functions")) (EApp (EApp (EApp (EVar "M.set") (EMethodRef "index")) (EApp (EApp (EApp (EApp (EApp (EVar "FunctionCode") (EVar "name")) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EFieldAccess (EVar "assembled") "code"))) (EUnOp "!" (EFieldAccess (EVar "state") "functions")))) (EApp (EVar "Ok") (EApp (EVar "Some") (EMethodRef "index"))))))))))))))))
(DTypeSig false "emitAll" (TyFun (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))
(DFunDef false "emitAll" ((PVar "emitOne")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "name") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "emitOne") (EVar "name"))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))) (EVar "go")))
