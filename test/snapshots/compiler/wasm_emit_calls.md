# META
source_lines=135
stages=DESUGAR,MARK
# SOURCE
-- Call instructions: direct calls, the application of a closure, tail calls, and the
-- self calls that are jumps.

import backend.wasm_symbol_names as WN
import backend.wasm_scope.{Env, EnvRef(..), envLookup}
import backend.wasm_host_imports.{JsImport(..)}
import backend.wasm_closures as WC
import support.util.{reverseL}
import support.symbol_origin.{SymbolOrigin(..)}
import backend.wasm_text_coverage.{checkedCall}
import backend.wasm_emit_lines.{indent, labelName}
import backend.wasm_emit_params.{codeOperandsW}
import backend.wasm_emit_state.{WasmEmit(..)}
import backend.wasm_emit_prog.{
  FnCtx(..), Prog(..), SelfLoopW(..), progEmit, progFnCtx
}

-- the body [lines] of the function [prog] emits, in the loop its self calls jump to
export
selfLoopBodyW : Prog -> List String -> List String
selfLoopBodyW prog lines = match (progFnCtx prog).selfLoop
  Some loop if !loop.jumped =>
    ["loop " ++ labelName WN.WTmcLoop 0]
      ++ indent lines
      ++ ["end", "unreachable"]
  _ => lines

-- Applies the closure [x] names, under [n] operands on the stack, to them: a local
-- function given all its parameters is called itself.
export
applyLocalW : Prog -> Env -> String -> CallEndW -> Int -> List String
applyLocalW prog env x end n = match envLookup x env
  LocalFunction _ symbol arity if arity == n =>
    let packed =
      if WC.isDirectArity n then
        []
      else
        ["array.new_fixed $argarr " ++ intToString n]
    optionOr
      (packed ++ [callFnW prog end symbol (codeOperandsW n)])
      (selfJumpW prog end symbol)
  _ => applyW prog end n

-- Applies the closure under [n] operands on the stack to them, whatever its arity.
export
applyW : Prog -> CallEndW -> Int -> List String
applyW prog end n =
  if WC.isDirectArity n then
    let emit = progEmit prog
    let use = !emit.closureUse
    if not (elem n use.applied) then
      emit.closureUse := { use | applied = n :: use.applied }
    [callFnW prog end "mdk_ap\{n}" (n + 1)]
  else
    ["array.new_fixed $argarr " ++ intToString n, applyPackedW prog end n]

-- the call that applies a closure to the array of [n] operands on top of it
export
applyPackedW : Prog -> CallEndW -> Int -> String
applyPackedW prog end n =
  let emit = progEmit prog
  let use = !emit.closureUse
  if not (elem n use.packed) then
    emit.closureUse := { use | packed = n :: use.packed }
  callFnW prog end "__mdk_apply" 2

-- the instruction that calls `$<target>` with [operands] operands
export
callFnW : Prog -> CallEndW -> String -> Int -> String
callFnW prog end target operands =
  callFnAtW (progEmit prog) (progFnCtx prog).origin end target operands

-- `callFnW` of a function that may be the one [prog] emits
export
callOrJumpW : Prog -> CallEndW -> String -> Int -> List String
callOrJumpW prog end target operands =
  optionOr [callFnW prog end target operands] (selfJumpW prog end target)

-- The jump a tail call of [target] is when [target] is the function being emitted: its
-- operands, all evaluated and on the stack, become the parameters.
selfJumpW : Prog -> CallEndW -> String -> Option (List String)
selfJumpW _ CallValueW _ = None
selfJumpW prog CallTailW target = match (progFnCtx prog).selfLoop
  Some loop if loop.symbol == target =>
    loop.jumped := True
    Some
      (map ("local.set $" ++ _) (reverseL loop.params)
        ++ (if loop.takesClosure then ["drop"] else [])
        ++ ["br " ++ labelName WN.WTmcLoop 0])
  _ => None

-- `callFnW` for code no binding's body owns, its uses attributed to [origin]
export
callFnAtW : WasmEmit -> SymbolOrigin -> CallEndW -> String -> Int -> String
callFnAtW emit origin end target operands =
  match (checkedCall
    !emit.symbols
    (end == CallTailW)
    target
    operands
    origin
    !emit.callCoverage)
    Ok (reg, coverage, text) =>
      emit.symbols := reg
      emit.callCoverage := coverage
      text
    Err d =>
      emit.symbolDefects := d :: !emit.symbolDefects
      ""

-- `call $<name>` of a runtime helper or host import, with [operands] operands
export
rtCallW : Prog -> String -> Int -> String
rtCallW prog name operands = callFnW prog CallValueW name operands

-- the Int box seam's two calls
export
unboxIntW : Prog -> String
unboxIntW prog = rtCallW prog "mdk_unbox_int" 1

-- A box is given an i64 that is an `Int` already, bit 62 its sign: a reader of the raw
-- value leaves the box out (`emitIntRawW`), and what the box would drop with it.
export
boxIntW : Prog -> String
boxIntW prog = rtCallW prog "mdk_box_int" 1

-- How an application's final call is made: for its value, which the code after it
-- consumes, or as the tail call that replaces the enclosing function's frame.
public export data CallEndW = CallValueW | CallTailW deriving (Eq)

-- what follows a value an application computes without a call to end on
export
endValueW : CallEndW -> List String
endValueW CallValueW = []
endValueW CallTailW = ["return"]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("backend" "wasm_scope") ((mem "Env" false) (mem "EnvRef" true) (mem "envLookup" false))))
(DUse false (UseGroup ("backend" "wasm_host_imports") ((mem "JsImport" true))))
(DUse false (UseAlias ("backend" "wasm_closures") "WC"))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("backend" "wasm_text_coverage") ((mem "checkedCall" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "indent" false) (mem "labelName" false))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "codeOperandsW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "FnCtx" true) (mem "Prog" true) (mem "SelfLoopW" true) (mem "progEmit" false) (mem "progFnCtx" false))))
(DTypeSig true "selfLoopBodyW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "selfLoopBodyW" ((PVar "prog") (PVar "lines")) (EMatch (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "selfLoop") (arm (PCon "Some" (PVar "loop")) ((GBool (EUnOp "!" (EFieldAccess (EVar "loop") "jumped")))) (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "loop ")) (EApp (EApp (EVar "labelName") (EVar "WN.WTmcLoop")) (ELit (LInt 0))))) (EApp (EVar "indent") (EVar "lines"))) (EListLit (ELit (LString "end")) (ELit (LString "unreachable"))))) (arm PWild () (EVar "lines"))))
(DTypeSig true "applyLocalW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CallEndW") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "applyLocalW" ((PVar "prog") (PVar "env") (PVar "x") (PVar "end") (PVar "n")) (EMatch (EApp (EApp (EVar "envLookup") (EVar "x")) (EVar "env")) (arm (PCon "LocalFunction" PWild (PVar "symbol") (PVar "arity")) ((GBool (EBinOp "==" (EVar "arity") (EVar "n")))) (EBlock (DoLet false false (PVar "packed") (EIf (EApp (EVar "WC.isDirectArity") (EVar "n")) (EListLit) (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $argarr ")) (EApp (EVar "intToString") (EVar "n")))))) (DoExpr (EApp (EApp (EVar "optionOr") (EBinOp "++" (EVar "packed") (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "end")) (EVar "symbol")) (EApp (EVar "codeOperandsW") (EVar "n")))))) (EApp (EApp (EApp (EVar "selfJumpW") (EVar "prog")) (EVar "end")) (EVar "symbol")))))) (arm PWild () (EApp (EApp (EApp (EVar "applyW") (EVar "prog")) (EVar "end")) (EVar "n")))))
(DTypeSig true "applyW" (TyFun (TyCon "Prog") (TyFun (TyCon "CallEndW") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "applyW" ((PVar "prog") (PVar "end") (PVar "n")) (EIf (EApp (EVar "WC.isDirectArity") (EVar "n")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false (PVar "use") (EUnOp "!" (EFieldAccess (EVar "emit") "closureUse"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "n")) (EFieldAccess (EVar "use") "applied"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "closureUse")) (ERecordUpdate (EVar "use") ((fa "applied" (EBinOp "::" (EVar "n") (EFieldAccess (EVar "use") "applied")))))) (ELit LUnit))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "end")) (EBinOp "++" (EBinOp "++" (ELit (LString "mdk_ap")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $argarr ")) (EApp (EVar "intToString") (EVar "n"))) (EApp (EApp (EApp (EVar "applyPackedW") (EVar "prog")) (EVar "end")) (EVar "n")))))
(DTypeSig true "applyPackedW" (TyFun (TyCon "Prog") (TyFun (TyCon "CallEndW") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "applyPackedW" ((PVar "prog") (PVar "end") (PVar "n")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false (PVar "use") (EUnOp "!" (EFieldAccess (EVar "emit") "closureUse"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "n")) (EFieldAccess (EVar "use") "packed"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "closureUse")) (ERecordUpdate (EVar "use") ((fa "packed" (EBinOp "::" (EVar "n") (EFieldAccess (EVar "use") "packed")))))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "end")) (ELit (LString "__mdk_apply"))) (ELit (LInt 2))))))
(DTypeSig true "callFnW" (TyFun (TyCon "Prog") (TyFun (TyCon "CallEndW") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "callFnW" ((PVar "prog") (PVar "end") (PVar "target") (PVar "operands")) (EApp (EApp (EApp (EApp (EApp (EVar "callFnAtW") (EApp (EVar "progEmit") (EVar "prog"))) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin")) (EVar "end")) (EVar "target")) (EVar "operands")))
(DTypeSig true "callOrJumpW" (TyFun (TyCon "Prog") (TyFun (TyCon "CallEndW") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "callOrJumpW" ((PVar "prog") (PVar "end") (PVar "target") (PVar "operands")) (EApp (EApp (EVar "optionOr") (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "end")) (EVar "target")) (EVar "operands")))) (EApp (EApp (EApp (EVar "selfJumpW") (EVar "prog")) (EVar "end")) (EVar "target"))))
(DTypeSig false "selfJumpW" (TyFun (TyCon "Prog") (TyFun (TyCon "CallEndW") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "selfJumpW" (PWild (PCon "CallValueW") PWild) (EVar "None"))
(DFunDef false "selfJumpW" ((PVar "prog") (PCon "CallTailW") (PVar "target")) (EMatch (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "selfLoop") (arm (PCon "Some" (PVar "loop")) ((GBool (EBinOp "==" (EFieldAccess (EVar "loop") "symbol") (EVar "target")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "loop") "jumped")) (EVar "True"))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "local.set $")) (EVar "$sec$s")))) (EApp (EVar "reverseL") (EFieldAccess (EVar "loop") "params"))) (EIf (EFieldAccess (EVar "loop") "takesClosure") (EListLit (ELit (LString "drop"))) (EListLit))) (EListLit (EBinOp "++" (ELit (LString "br ")) (EApp (EApp (EVar "labelName") (EVar "WN.WTmcLoop")) (ELit (LInt 0)))))))))) (arm PWild () (EVar "None"))))
(DTypeSig true "callFnAtW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "CallEndW") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))))
(DFunDef false "callFnAtW" ((PVar "emit") (PVar "origin") (PVar "end") (PVar "target") (PVar "operands")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkedCall") (EUnOp "!" (EFieldAccess (EVar "emit") "symbols"))) (EBinOp "==" (EVar "end") (EVar "CallTailW"))) (EVar "target")) (EVar "operands")) (EVar "origin")) (EUnOp "!" (EFieldAccess (EVar "emit") "callCoverage"))) (arm (PCon "Ok" (PTuple (PVar "reg") (PVar "coverage") (PVar "text"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "symbols")) (EVar "reg"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "callCoverage")) (EVar "coverage"))) (DoExpr (EVar "text")))) (arm (PCon "Err" (PVar "d")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "symbolDefects")) (EBinOp "::" (EVar "d") (EUnOp "!" (EFieldAccess (EVar "emit") "symbolDefects"))))) (DoExpr (ELit (LString "")))))))
(DTypeSig true "rtCallW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "rtCallW" ((PVar "prog") (PVar "name") (PVar "operands")) (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallValueW")) (EVar "name")) (EVar "operands")))
(DTypeSig true "unboxIntW" (TyFun (TyCon "Prog") (TyCon "String")))
(DFunDef false "unboxIntW" ((PVar "prog")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))
(DTypeSig true "boxIntW" (TyFun (TyCon "Prog") (TyCon "String")))
(DFunDef false "boxIntW" ((PVar "prog")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))
(DData Public "CallEndW" () ((variant "CallValueW" (ConPos)) (variant "CallTailW" (ConPos))) ())
(DImpl true "Eq" ((TyCon "CallEndW")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "CallValueW") (PCon "CallValueW")) () (EVar "True")) (arm (PTuple (PCon "CallTailW") (PCon "CallTailW")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "endValueW" (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "endValueW" ((PCon "CallValueW")) (EListLit))
(DFunDef false "endValueW" ((PCon "CallTailW")) (EListLit (ELit (LString "return"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("backend" "wasm_scope") ((mem "Env" false) (mem "EnvRef" true) (mem "envLookup" false))))
(DUse false (UseGroup ("backend" "wasm_host_imports") ((mem "JsImport" true))))
(DUse false (UseAlias ("backend" "wasm_closures") "WC"))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("backend" "wasm_text_coverage") ((mem "checkedCall" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "indent" false) (mem "labelName" false))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "codeOperandsW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "FnCtx" true) (mem "Prog" true) (mem "SelfLoopW" true) (mem "progEmit" false) (mem "progFnCtx" false))))
(DTypeSig true "selfLoopBodyW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "selfLoopBodyW" ((PVar "prog") (PVar "lines")) (EMatch (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "selfLoop") (arm (PCon "Some" (PVar "loop")) ((GBool (EUnOp "!" (EFieldAccess (EVar "loop") "jumped")))) (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "loop ")) (EApp (EApp (EVar "labelName") (EVar "WN.WTmcLoop")) (ELit (LInt 0))))) (EApp (EVar "indent") (EVar "lines"))) (EListLit (ELit (LString "end")) (ELit (LString "unreachable"))))) (arm PWild () (EVar "lines"))))
(DTypeSig true "applyLocalW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CallEndW") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "applyLocalW" ((PVar "prog") (PVar "env") (PVar "x") (PVar "end") (PVar "n")) (EMatch (EApp (EApp (EVar "envLookup") (EVar "x")) (EVar "env")) (arm (PCon "LocalFunction" PWild (PVar "symbol") (PVar "arity")) ((GBool (EBinOp "==" (EVar "arity") (EVar "n")))) (EBlock (DoLet false false (PVar "packed") (EIf (EApp (EVar "WC.isDirectArity") (EVar "n")) (EListLit) (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $argarr ")) (EApp (EVar "intToString") (EVar "n")))))) (DoExpr (EApp (EApp (EVar "optionOr") (EBinOp "++" (EVar "packed") (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "end")) (EVar "symbol")) (EApp (EVar "codeOperandsW") (EVar "n")))))) (EApp (EApp (EApp (EVar "selfJumpW") (EVar "prog")) (EVar "end")) (EVar "symbol")))))) (arm PWild () (EApp (EApp (EApp (EVar "applyW") (EVar "prog")) (EVar "end")) (EVar "n")))))
(DTypeSig true "applyW" (TyFun (TyCon "Prog") (TyFun (TyCon "CallEndW") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "applyW" ((PVar "prog") (PVar "end") (PVar "n")) (EIf (EApp (EVar "WC.isDirectArity") (EVar "n")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false (PVar "use") (EUnOp "!" (EFieldAccess (EVar "emit") "closureUse"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "n")) (EFieldAccess (EVar "use") "applied"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "closureUse")) (ERecordUpdate (EVar "use") ((fa "applied" (EBinOp "::" (EVar "n") (EFieldAccess (EVar "use") "applied")))))) (ELit LUnit))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "end")) (EBinOp "++" (EBinOp "++" (ELit (LString "mdk_ap")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $argarr ")) (EApp (EVar "intToString") (EVar "n"))) (EApp (EApp (EApp (EVar "applyPackedW") (EVar "prog")) (EVar "end")) (EVar "n")))))
(DTypeSig true "applyPackedW" (TyFun (TyCon "Prog") (TyFun (TyCon "CallEndW") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "applyPackedW" ((PVar "prog") (PVar "end") (PVar "n")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false (PVar "use") (EUnOp "!" (EFieldAccess (EVar "emit") "closureUse"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "n")) (EFieldAccess (EVar "use") "packed"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "closureUse")) (ERecordUpdate (EVar "use") ((fa "packed" (EBinOp "::" (EVar "n") (EFieldAccess (EVar "use") "packed")))))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "end")) (ELit (LString "__mdk_apply"))) (ELit (LInt 2))))))
(DTypeSig true "callFnW" (TyFun (TyCon "Prog") (TyFun (TyCon "CallEndW") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "callFnW" ((PVar "prog") (PVar "end") (PVar "target") (PVar "operands")) (EApp (EApp (EApp (EApp (EApp (EVar "callFnAtW") (EApp (EVar "progEmit") (EVar "prog"))) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin")) (EVar "end")) (EVar "target")) (EVar "operands")))
(DTypeSig true "callOrJumpW" (TyFun (TyCon "Prog") (TyFun (TyCon "CallEndW") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "callOrJumpW" ((PVar "prog") (PVar "end") (PVar "target") (PVar "operands")) (EApp (EApp (EVar "optionOr") (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "end")) (EVar "target")) (EVar "operands")))) (EApp (EApp (EApp (EVar "selfJumpW") (EVar "prog")) (EVar "end")) (EVar "target"))))
(DTypeSig false "selfJumpW" (TyFun (TyCon "Prog") (TyFun (TyCon "CallEndW") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "selfJumpW" (PWild (PCon "CallValueW") PWild) (EVar "None"))
(DFunDef false "selfJumpW" ((PVar "prog") (PCon "CallTailW") (PVar "target")) (EMatch (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "selfLoop") (arm (PCon "Some" (PVar "loop")) ((GBool (EBinOp "==" (EFieldAccess (EVar "loop") "symbol") (EVar "target")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "loop") "jumped")) (EVar "True"))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "local.set $")) (EVar "$sec$s")))) (EApp (EVar "reverseL") (EFieldAccess (EVar "loop") "params"))) (EIf (EFieldAccess (EVar "loop") "takesClosure") (EListLit (ELit (LString "drop"))) (EListLit))) (EListLit (EBinOp "++" (ELit (LString "br ")) (EApp (EApp (EVar "labelName") (EVar "WN.WTmcLoop")) (ELit (LInt 0)))))))))) (arm PWild () (EVar "None"))))
(DTypeSig true "callFnAtW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "CallEndW") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))))
(DFunDef false "callFnAtW" ((PVar "emit") (PVar "origin") (PVar "end") (PVar "target") (PVar "operands")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkedCall") (EUnOp "!" (EFieldAccess (EVar "emit") "symbols"))) (EBinOp "==" (EVar "end") (EVar "CallTailW"))) (EVar "target")) (EVar "operands")) (EVar "origin")) (EUnOp "!" (EFieldAccess (EVar "emit") "callCoverage"))) (arm (PCon "Ok" (PTuple (PVar "reg") (PVar "coverage") (PVar "text"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "symbols")) (EVar "reg"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "callCoverage")) (EVar "coverage"))) (DoExpr (EVar "text")))) (arm (PCon "Err" (PVar "d")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "symbolDefects")) (EBinOp "::" (EVar "d") (EUnOp "!" (EFieldAccess (EVar "emit") "symbolDefects"))))) (DoExpr (ELit (LString "")))))))
(DTypeSig true "rtCallW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "rtCallW" ((PVar "prog") (PVar "name") (PVar "operands")) (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallValueW")) (EVar "name")) (EVar "operands")))
(DTypeSig true "unboxIntW" (TyFun (TyCon "Prog") (TyCon "String")))
(DFunDef false "unboxIntW" ((PVar "prog")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))
(DTypeSig true "boxIntW" (TyFun (TyCon "Prog") (TyCon "String")))
(DFunDef false "boxIntW" ((PVar "prog")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))
(DData Public "CallEndW" () ((variant "CallValueW" (ConPos)) (variant "CallTailW" (ConPos))) ())
(DImpl true "Eq" ((TyCon "CallEndW")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "CallValueW") (PCon "CallValueW")) () (EVar "True")) (arm (PTuple (PCon "CallTailW") (PCon "CallTailW")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "endValueW" (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "endValueW" ((PCon "CallValueW")) (EListLit))
(DFunDef false "endValueW" ((PCon "CallTailW")) (EListLit (ELit (LString "return"))))
