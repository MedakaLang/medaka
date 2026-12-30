# META
source_lines=154
stages=DESUGAR,MARK
# SOURCE
-- Declares, defines and uses the module's physical identities, one step of
-- `wasm_symbols.mdk`'s registry at a time, keeping the defects found.

import backend.wasm_demand.{WasmDemandPlan}
import backend.wasm_demand as WD
import backend.wasm_closures as WC
import support.util.{contains, reverseL}
import backend.emit_support.{forEachU}
import backend.wasm_symbols.{
  SymbolDefect, SymbolRegistry, WasmShape(..), WasmSymbol(..), checkRef,
  checkTypeUse, declareSymbol, defineSymbol, unresolved, unresolvedFunctions
}
import support.symbol_origin.{SymbolOrigin(..)}
import backend.wasm_preamble.{checkPlannedHelperUses, declarePlannedHelpers}
import backend.wasm_emit_lines.{symNameW}
import backend.wasm_emit_state.{WasmEmit(..), emitDemandW}
import backend.wasm_emit_prog.{
  FnCtx(..), Prog(..), progEmit, progFnCtx, progUseClos
}

export
noteClosureMadeW : WasmEmit -> Int -> Unit
noteClosureMadeW emit arity =
  let use = !emit.closureUse
  if not (elem arity use.made) then
    emit.closureUse := { use | made = arity :: use.made }

-- Apply one registry step for [emit]: keep the registry it returns, or keep the
-- defect it found.
export
registerW : WasmEmit ->
  (SymbolRegistry -> Result SymbolDefect SymbolRegistry) ->
  Unit
registerW emit step = match step !emit.symbols
  Ok reg => emit.symbols := reg
  Err d => emit.symbolDefects := d :: !emit.symbolDefects

-- [prog] defines function [name] with [shape]; a function declared through a
-- type uses that type, which the type section must declare.
export
defineFnW : Prog -> String -> WasmShape -> Unit
defineFnW prog name shape =
  let emit = progEmit prog
  let origin = (progFnCtx prog).origin
  let _ = match shape
    FuncOfType t operands => noteCodeTypeW emit t operands
    _ => ()
  registerW emit (defineSymbol (WasmFunc (symNameW name)) shape origin)

-- A type the plan does not declare is a closure's code type, which the module
-- declares for each closure it is noted to make (`declareClosuresW`).
noteCodeTypeW : WasmEmit -> String -> Int -> Unit
noteCodeTypeW emit t operands =
  if t == WC.codeTypeName 0 then
    noteClosureMadeW emit (WC.directArityMax + 1)
  else if not (contains t (emitDemandW emit).representationTypes) then
    noteClosureMadeW emit (operands - 1)

-- `<op> <name>` for the access [op] (`global.get`, `global.set`) of the global
-- [name].  The gap census declares no globals, so it checks no access.
export
globalW : Prog -> String -> String -> String
globalW prog op name =
  let emit = progEmit prog
  let _ =
    if emit.closureChecked then
      registerW
        emit
        (checkRef (WasmGlobal (symNameW name)) (progFnCtx prog).origin)
  "\{op} \{name}"

-- Computed type identities pass the same closed-type registry as signatures.
-- Census fragments have no complete type section to judge them against.
export
typeNameW : Prog -> String -> String
typeNameW prog name =
  let emit = progEmit prog
  let _ =
    if emit.closureChecked then
      registerW emit (checkTypeUse name name (progFnCtx prog).origin)
  name

-- `ref.func` of [name] in a body: the function must exist and an element
-- declaration must list it.
export
refFuncW : Prog -> String -> String
refFuncW prog name =
  let origin = (progFnCtx prog).origin
  registerW (progEmit prog) (checkRef (WasmFunc (symNameW name)) origin)
  registerW (progEmit prog) (checkRef (WasmElem (symNameW name)) origin)
  "ref.func " ++ name

-- the module-level identities, declared before any body is emitted: the type
-- section, the host imports, the planned runtime helpers, the globals and the
-- closure-apply element entry, whose function the closure helpers define
export
seedSymbolsW : Prog -> WasmDemandPlan -> List String -> Unit
seedSymbolsW prog physical globals =
  let emit = progEmit prog
  let origin = SymbolOrigin "module" "" 0 0
  let declare = sym shape => registerW emit (declareSymbol sym shape origin)
  forEachU (t => declare (WasmType t) TypeDecl) physical.representationTypes
  forEachU
    (imp => declare (WasmFunc imp.watSymbol) (FuncImported imp.parameterCount))
    physical.imports
  forEachU (registerW emit) (declarePlannedHelpers physical)
  forEachU (g => declare (WasmGlobal g) GlobalDecl) globals
  let _ =
    if emit.closureChecked then
      forEachU (registerW emit) (checkPlannedHelperUses physical)

-- The identities of the closure types and runtime, once every body is written and
-- [physical] says what closures they make and apply.
export
declareClosuresW : WasmEmit -> WasmDemandPlan -> WC.ClosureReach -> Unit
declareClosuresW emit physical reach =
  let origin = SymbolOrigin "module" "" 0 0
  let runtime = { physical | helpers = ["closApplyLines"] }
  forEachU
    (t =>
      if not (contains t physical.representationTypes) then
        registerW emit (declareSymbol (WasmType t) TypeDecl origin))
    (WC.closureTypes reach)
  forEachU (registerW emit) (declarePlannedHelpers runtime)
  forEachU (registerW emit) (checkPlannedHelperUses runtime)
  forEachU
    (name =>
      registerW emit (declareSymbol (WasmElem name) ElemDecl origin)
      registerW emit (checkRef (WasmFunc name) origin))
    (WC.partialCodes reach)

-- every defect this emission found: those found as it went, then (unless it is
-- the census or the input-isolation harness) one for each identity a use still
-- waits for
export
symbolDefectsW : WasmEmit -> List SymbolDefect
symbolDefectsW emit =
  reverseL !emit.symbolDefects
    ++ (if emit.closureChecked && emit.completionChecked then
      unresolved !emit.symbols
    else if not emit.closureChecked && emit.completionChecked then
      unresolvedFunctions WD.helperFunctionNames !emit.symbols
    else
      [])

-- [nm] is taken by `ref.func`, so the element declaration lists it.  That
-- declaration is written only for a module with closures.
export
noteFuncRef : Prog -> String -> Unit
noteFuncRef prog nm =
  if progUseClos prog then
    registerW
      (progEmit prog)
      (declareSymbol (WasmElem (symNameW nm)) ElemDecl (progFnCtx prog).origin)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "WasmDemandPlan" false))))
(DUse false (UseAlias ("backend" "wasm_demand") "WD"))
(DUse false (UseAlias ("backend" "wasm_closures") "WC"))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "reverseL" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "forEachU" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "SymbolDefect" false) (mem "SymbolRegistry" false) (mem "WasmShape" true) (mem "WasmSymbol" true) (mem "checkRef" false) (mem "checkTypeUse" false) (mem "declareSymbol" false) (mem "defineSymbol" false) (mem "unresolved" false) (mem "unresolvedFunctions" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("backend" "wasm_preamble") ((mem "checkPlannedHelperUses" false) (mem "declarePlannedHelpers" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "symNameW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true) (mem "emitDemandW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "FnCtx" true) (mem "Prog" true) (mem "progEmit" false) (mem "progFnCtx" false) (mem "progUseClos" false))))
(DTypeSig true "noteClosureMadeW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "noteClosureMadeW" ((PVar "emit") (PVar "arity")) (EBlock (DoLet false false (PVar "use") (EUnOp "!" (EFieldAccess (EVar "emit") "closureUse"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "arity")) (EFieldAccess (EVar "use") "made"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "closureUse")) (ERecordUpdate (EVar "use") ((fa "made" (EBinOp "::" (EVar "arity") (EFieldAccess (EVar "use") "made")))))) (ELit LUnit)))))
(DTypeSig true "registerW" (TyFun (TyCon "WasmEmit") (TyFun (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))) (TyCon "Unit"))))
(DFunDef false "registerW" ((PVar "emit") (PVar "step")) (EMatch (EApp (EVar "step") (EUnOp "!" (EFieldAccess (EVar "emit") "symbols"))) (arm (PCon "Ok" (PVar "reg")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "symbols")) (EVar "reg"))) (arm (PCon "Err" (PVar "d")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "symbolDefects")) (EBinOp "::" (EVar "d") (EUnOp "!" (EFieldAccess (EVar "emit") "symbolDefects")))))))
(DTypeSig true "defineFnW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "WasmShape") (TyCon "Unit")))))
(DFunDef false "defineFnW" ((PVar "prog") (PVar "name") (PVar "shape")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false (PVar "origin") (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin")) (DoLet false false PWild (EMatch (EVar "shape") (arm (PCon "FuncOfType" (PVar "t") (PVar "operands")) () (EApp (EApp (EApp (EVar "noteCodeTypeW") (EVar "emit")) (EVar "t")) (EVar "operands"))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "defineSymbol") (EApp (EVar "WasmFunc") (EApp (EVar "symNameW") (EVar "name")))) (EVar "shape")) (EVar "origin"))))))
(DTypeSig false "noteCodeTypeW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "noteCodeTypeW" ((PVar "emit") (PVar "t") (PVar "operands")) (EIf (EBinOp "==" (EVar "t") (EApp (EVar "WC.codeTypeName") (ELit (LInt 0)))) (EApp (EApp (EVar "noteClosureMadeW") (EVar "emit")) (EBinOp "+" (EVar "WC.directArityMax") (ELit (LInt 1)))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "t")) (EFieldAccess (EApp (EVar "emitDemandW") (EVar "emit")) "representationTypes"))) (EApp (EApp (EVar "noteClosureMadeW") (EVar "emit")) (EBinOp "-" (EVar "operands") (ELit (LInt 1)))) (ELit LUnit))))
(DTypeSig true "globalW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "globalW" ((PVar "prog") (PVar "op") (PVar "name")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false PWild (EIf (EFieldAccess (EVar "emit") "closureChecked") (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EVar "checkRef") (EApp (EVar "WasmGlobal") (EApp (EVar "symNameW") (EVar "name")))) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin"))) (ELit LUnit))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "op"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))))
(DTypeSig true "typeNameW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "typeNameW" ((PVar "prog") (PVar "name")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false PWild (EIf (EFieldAccess (EVar "emit") "closureChecked") (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "checkTypeUse") (EVar "name")) (EVar "name")) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin"))) (ELit LUnit))) (DoExpr (EVar "name"))))
(DTypeSig true "refFuncW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "refFuncW" ((PVar "prog") (PVar "name")) (EBlock (DoLet false false (PVar "origin") (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin")) (DoExpr (EApp (EApp (EVar "registerW") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EVar "checkRef") (EApp (EVar "WasmFunc") (EApp (EVar "symNameW") (EVar "name")))) (EVar "origin")))) (DoExpr (EApp (EApp (EVar "registerW") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EVar "checkRef") (EApp (EVar "WasmElem") (EApp (EVar "symNameW") (EVar "name")))) (EVar "origin")))) (DoExpr (EBinOp "++" (ELit (LString "ref.func ")) (EVar "name")))))
(DTypeSig true "seedSymbolsW" (TyFun (TyCon "Prog") (TyFun (TyCon "WasmDemandPlan") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "seedSymbolsW" ((PVar "prog") (PVar "physical") (PVar "globals")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false (PVar "origin") (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (ELit (LString "module"))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0)))) (DoLet false false (PVar "declare") (ELam ((PVar "sym") (PVar "shape")) (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "declareSymbol") (EVar "sym")) (EVar "shape")) (EVar "origin"))))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "t")) (EApp (EApp (EVar "declare") (EApp (EVar "WasmType") (EVar "t"))) (EVar "TypeDecl")))) (EFieldAccess (EVar "physical") "representationTypes"))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "imp")) (EApp (EApp (EVar "declare") (EApp (EVar "WasmFunc") (EFieldAccess (EVar "imp") "watSymbol"))) (EApp (EVar "FuncImported") (EFieldAccess (EVar "imp") "parameterCount"))))) (EFieldAccess (EVar "physical") "imports"))) (DoExpr (EApp (EApp (EVar "forEachU") (EApp (EVar "registerW") (EVar "emit"))) (EApp (EVar "declarePlannedHelpers") (EVar "physical")))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "g")) (EApp (EApp (EVar "declare") (EApp (EVar "WasmGlobal") (EVar "g"))) (EVar "GlobalDecl")))) (EVar "globals"))) (DoLet false false PWild (EIf (EFieldAccess (EVar "emit") "closureChecked") (EApp (EApp (EVar "forEachU") (EApp (EVar "registerW") (EVar "emit"))) (EApp (EVar "checkPlannedHelperUses") (EVar "physical"))) (ELit LUnit)))))
(DTypeSig true "declareClosuresW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "WasmDemandPlan") (TyFun (TyCon "WC.ClosureReach") (TyCon "Unit")))))
(DFunDef false "declareClosuresW" ((PVar "emit") (PVar "physical") (PVar "reach")) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (ELit (LString "module"))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0)))) (DoLet false false (PVar "runtime") (ERecordUpdate (EVar "physical") ((fa "helpers" (EListLit (ELit (LString "closApplyLines"))))))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "t")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "t")) (EFieldAccess (EVar "physical") "representationTypes"))) (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "WasmType") (EVar "t"))) (EVar "TypeDecl")) (EVar "origin"))) (ELit LUnit)))) (EApp (EVar "WC.closureTypes") (EVar "reach")))) (DoExpr (EApp (EApp (EVar "forEachU") (EApp (EVar "registerW") (EVar "emit"))) (EApp (EVar "declarePlannedHelpers") (EVar "runtime")))) (DoExpr (EApp (EApp (EVar "forEachU") (EApp (EVar "registerW") (EVar "emit"))) (EApp (EVar "checkPlannedHelperUses") (EVar "runtime")))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "name")) (EBlock (DoExpr (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "WasmElem") (EVar "name"))) (EVar "ElemDecl")) (EVar "origin")))) (DoExpr (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EVar "checkRef") (EApp (EVar "WasmFunc") (EVar "name"))) (EVar "origin"))))))) (EApp (EVar "WC.partialCodes") (EVar "reach"))))))
(DTypeSig true "symbolDefectsW" (TyFun (TyCon "WasmEmit") (TyApp (TyCon "List") (TyCon "SymbolDefect"))))
(DFunDef false "symbolDefectsW" ((PVar "emit")) (EBinOp "++" (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "emit") "symbolDefects"))) (EIf (EBinOp "&&" (EFieldAccess (EVar "emit") "closureChecked") (EFieldAccess (EVar "emit") "completionChecked")) (EApp (EVar "unresolved") (EUnOp "!" (EFieldAccess (EVar "emit") "symbols"))) (EIf (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "emit") "closureChecked")) (EFieldAccess (EVar "emit") "completionChecked")) (EApp (EApp (EVar "unresolvedFunctions") (EVar "WD.helperFunctionNames")) (EUnOp "!" (EFieldAccess (EVar "emit") "symbols"))) (EListLit)))))
(DTypeSig true "noteFuncRef" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteFuncRef" ((PVar "prog") (PVar "nm")) (EIf (EApp (EVar "progUseClos") (EVar "prog")) (EApp (EApp (EVar "registerW") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "WasmElem") (EApp (EVar "symNameW") (EVar "nm")))) (EVar "ElemDecl")) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin"))) (ELit LUnit)))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "WasmDemandPlan" false))))
(DUse false (UseAlias ("backend" "wasm_demand") "WD"))
(DUse false (UseAlias ("backend" "wasm_closures") "WC"))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "reverseL" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "forEachU" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "SymbolDefect" false) (mem "SymbolRegistry" false) (mem "WasmShape" true) (mem "WasmSymbol" true) (mem "checkRef" false) (mem "checkTypeUse" false) (mem "declareSymbol" false) (mem "defineSymbol" false) (mem "unresolved" false) (mem "unresolvedFunctions" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("backend" "wasm_preamble") ((mem "checkPlannedHelperUses" false) (mem "declarePlannedHelpers" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "symNameW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true) (mem "emitDemandW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "FnCtx" true) (mem "Prog" true) (mem "progEmit" false) (mem "progFnCtx" false) (mem "progUseClos" false))))
(DTypeSig true "noteClosureMadeW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "noteClosureMadeW" ((PVar "emit") (PVar "arity")) (EBlock (DoLet false false (PVar "use") (EUnOp "!" (EFieldAccess (EVar "emit") "closureUse"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "arity")) (EFieldAccess (EVar "use") "made"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "closureUse")) (ERecordUpdate (EVar "use") ((fa "made" (EBinOp "::" (EVar "arity") (EFieldAccess (EVar "use") "made")))))) (ELit LUnit)))))
(DTypeSig true "registerW" (TyFun (TyCon "WasmEmit") (TyFun (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))) (TyCon "Unit"))))
(DFunDef false "registerW" ((PVar "emit") (PVar "step")) (EMatch (EApp (EVar "step") (EUnOp "!" (EFieldAccess (EVar "emit") "symbols"))) (arm (PCon "Ok" (PVar "reg")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "symbols")) (EVar "reg"))) (arm (PCon "Err" (PVar "d")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "symbolDefects")) (EBinOp "::" (EVar "d") (EUnOp "!" (EFieldAccess (EVar "emit") "symbolDefects")))))))
(DTypeSig true "defineFnW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "WasmShape") (TyCon "Unit")))))
(DFunDef false "defineFnW" ((PVar "prog") (PVar "name") (PVar "shape")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false (PVar "origin") (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin")) (DoLet false false PWild (EMatch (EVar "shape") (arm (PCon "FuncOfType" (PVar "t") (PVar "operands")) () (EApp (EApp (EApp (EVar "noteCodeTypeW") (EVar "emit")) (EVar "t")) (EVar "operands"))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "defineSymbol") (EApp (EVar "WasmFunc") (EApp (EVar "symNameW") (EVar "name")))) (EVar "shape")) (EVar "origin"))))))
(DTypeSig false "noteCodeTypeW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "noteCodeTypeW" ((PVar "emit") (PVar "t") (PVar "operands")) (EIf (EBinOp "==" (EVar "t") (EApp (EVar "WC.codeTypeName") (ELit (LInt 0)))) (EApp (EApp (EVar "noteClosureMadeW") (EVar "emit")) (EBinOp "+" (EVar "WC.directArityMax") (ELit (LInt 1)))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "t")) (EFieldAccess (EApp (EVar "emitDemandW") (EVar "emit")) "representationTypes"))) (EApp (EApp (EVar "noteClosureMadeW") (EVar "emit")) (EBinOp "-" (EVar "operands") (ELit (LInt 1)))) (ELit LUnit))))
(DTypeSig true "globalW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "globalW" ((PVar "prog") (PVar "op") (PVar "name")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false PWild (EIf (EFieldAccess (EVar "emit") "closureChecked") (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EVar "checkRef") (EApp (EVar "WasmGlobal") (EApp (EVar "symNameW") (EVar "name")))) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin"))) (ELit LUnit))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "op"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))))
(DTypeSig true "typeNameW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "typeNameW" ((PVar "prog") (PVar "name")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false PWild (EIf (EFieldAccess (EVar "emit") "closureChecked") (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "checkTypeUse") (EVar "name")) (EVar "name")) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin"))) (ELit LUnit))) (DoExpr (EVar "name"))))
(DTypeSig true "refFuncW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "refFuncW" ((PVar "prog") (PVar "name")) (EBlock (DoLet false false (PVar "origin") (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin")) (DoExpr (EApp (EApp (EVar "registerW") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EVar "checkRef") (EApp (EVar "WasmFunc") (EApp (EVar "symNameW") (EVar "name")))) (EVar "origin")))) (DoExpr (EApp (EApp (EVar "registerW") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EVar "checkRef") (EApp (EVar "WasmElem") (EApp (EVar "symNameW") (EVar "name")))) (EVar "origin")))) (DoExpr (EBinOp "++" (ELit (LString "ref.func ")) (EVar "name")))))
(DTypeSig true "seedSymbolsW" (TyFun (TyCon "Prog") (TyFun (TyCon "WasmDemandPlan") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "seedSymbolsW" ((PVar "prog") (PVar "physical") (PVar "globals")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false (PVar "origin") (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (ELit (LString "module"))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0)))) (DoLet false false (PVar "declare") (ELam ((PVar "sym") (PVar "shape")) (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "declareSymbol") (EVar "sym")) (EVar "shape")) (EVar "origin"))))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "t")) (EApp (EApp (EVar "declare") (EApp (EVar "WasmType") (EVar "t"))) (EVar "TypeDecl")))) (EFieldAccess (EVar "physical") "representationTypes"))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "imp")) (EApp (EApp (EVar "declare") (EApp (EVar "WasmFunc") (EFieldAccess (EVar "imp") "watSymbol"))) (EApp (EVar "FuncImported") (EFieldAccess (EVar "imp") "parameterCount"))))) (EFieldAccess (EVar "physical") "imports"))) (DoExpr (EApp (EApp (EVar "forEachU") (EApp (EVar "registerW") (EVar "emit"))) (EApp (EVar "declarePlannedHelpers") (EVar "physical")))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "g")) (EApp (EApp (EVar "declare") (EApp (EVar "WasmGlobal") (EVar "g"))) (EVar "GlobalDecl")))) (EVar "globals"))) (DoLet false false PWild (EIf (EFieldAccess (EVar "emit") "closureChecked") (EApp (EApp (EVar "forEachU") (EApp (EVar "registerW") (EVar "emit"))) (EApp (EVar "checkPlannedHelperUses") (EVar "physical"))) (ELit LUnit)))))
(DTypeSig true "declareClosuresW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "WasmDemandPlan") (TyFun (TyCon "WC.ClosureReach") (TyCon "Unit")))))
(DFunDef false "declareClosuresW" ((PVar "emit") (PVar "physical") (PVar "reach")) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (ELit (LString "module"))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0)))) (DoLet false false (PVar "runtime") (ERecordUpdate (EVar "physical") ((fa "helpers" (EListLit (ELit (LString "closApplyLines"))))))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "t")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "t")) (EFieldAccess (EVar "physical") "representationTypes"))) (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "WasmType") (EVar "t"))) (EVar "TypeDecl")) (EVar "origin"))) (ELit LUnit)))) (EApp (EVar "WC.closureTypes") (EVar "reach")))) (DoExpr (EApp (EApp (EVar "forEachU") (EApp (EVar "registerW") (EVar "emit"))) (EApp (EVar "declarePlannedHelpers") (EVar "runtime")))) (DoExpr (EApp (EApp (EVar "forEachU") (EApp (EVar "registerW") (EVar "emit"))) (EApp (EVar "checkPlannedHelperUses") (EVar "runtime")))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "name")) (EBlock (DoExpr (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "WasmElem") (EVar "name"))) (EVar "ElemDecl")) (EVar "origin")))) (DoExpr (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EVar "checkRef") (EApp (EVar "WasmFunc") (EVar "name"))) (EVar "origin"))))))) (EApp (EVar "WC.partialCodes") (EVar "reach"))))))
(DTypeSig true "symbolDefectsW" (TyFun (TyCon "WasmEmit") (TyApp (TyCon "List") (TyCon "SymbolDefect"))))
(DFunDef false "symbolDefectsW" ((PVar "emit")) (EBinOp "++" (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "emit") "symbolDefects"))) (EIf (EBinOp "&&" (EFieldAccess (EVar "emit") "closureChecked") (EFieldAccess (EVar "emit") "completionChecked")) (EApp (EVar "unresolved") (EUnOp "!" (EFieldAccess (EVar "emit") "symbols"))) (EIf (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "emit") "closureChecked")) (EFieldAccess (EVar "emit") "completionChecked")) (EApp (EApp (EVar "unresolvedFunctions") (EVar "WD.helperFunctionNames")) (EUnOp "!" (EFieldAccess (EVar "emit") "symbols"))) (EListLit)))))
(DTypeSig true "noteFuncRef" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteFuncRef" ((PVar "prog") (PVar "nm")) (EIf (EApp (EVar "progUseClos") (EVar "prog")) (EApp (EApp (EVar "registerW") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "WasmElem") (EApp (EVar "symNameW") (EVar "nm")))) (EVar "ElemDecl")) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin"))) (ELit LUnit)))
