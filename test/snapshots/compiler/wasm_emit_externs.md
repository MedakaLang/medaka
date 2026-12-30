# META
source_lines=206
stages=DESUGAR,MARK
# SOURCE
-- Which lowering family an extern belongs to, and the calls of a user's foreign
-- function: its wrapper, and its closure when it is named as a value.

import backend.wasm_symbol_names as WN
import support.diag_codes.{DiagCode(..)}
import backend.wasm_demand.{JsImport(..)}
import backend.wasm_demand as WD
import types.extern_source.{ExternBindingKind(..)}
import frontend.ast.{hostSymbol}
import ir.extern_lower.{externRuntimeKey}
import ir.core_ir.{siteSentinelName}
import backend.extern_catalog.{WasmFamily(..), isWasmExternFamily}
import support.ordmap.{omLookup}
import support.util.{allList, contains, listLen, lookupAssoc, setRefName}
import backend.emit_support.{forEachU}
import backend.wasm_symbols.{WasmShape(..), checkRef}
import backend.wasm_preamble_js.{
  jsCrossableHead, jsffiWrapperId, jsffiWrapperLines
}
import backend.wasm_emit_lines.{indent}
import backend.wasm_emit_params.{
  codeHeadW, codeParamLoadsW, codeParamLocalsW, codeShapeW, synthWParams,
  wParamId
}
import backend.wasm_emit_state.{WasmEmit(..), emitDemandW}
import backend.wasm_emit_prog.{
  FnCtx(..), Prog(..), SelfLoopW(..), progEmit, progFnCtx
}
import backend.wasm_emit_gaps.{gapLP, missLP}
import backend.wasm_emit_registry.{noteFuncRef, registerW}
import backend.wasm_emit_calls.{CallEndW(..), callFnAtW, callFnW}
import backend.wasm_emit_constants.{wConstClos}
import backend.wasm_emit_lifted.{addLiftedNamed}
import backend.wasm_emit_traps.{wasmTrap}

-- The host binding of a foreign function the user declared.  A program's own name comes
-- before a runtime extern's, as resolution has it.
ffiBindsOfW : Prog -> String -> Option (List (String, String))
ffiBindsOfW prog name = match omLookup name (progEmit prog).externFacts
  Some fact if fact.bindingKind == ForeignBinding => Some fact.hostBindings
  _ => None

export
isFfiExternW : Prog -> String -> Bool
isFfiExternW prog name = isSome (ffiBindsOfW prog name)

-- The plan's import for the foreign function [name], or the gap its reference is.
-- `check --target` refuses one that is reached and has no `js` binding
-- (T-TARGET-NO-BINDING), so only a lowering without that check meets the last gap.  An
-- `Array Int` result crosses the boundary on neither target (`compiler/FFI-ABI.md`
-- section 2.4).
export
jsImportForW : Prog -> String -> Result (List String) JsImport
jsImportForW prog name = match selectedJsImport prog name
  Some imp =>
    if not (allList jsCrossableHead (imp.result :: imp.params)) then
      Err
        (gapLP
          prog
          "wasm: a non-crossable type reached the lowering of foreign call '\{externDisplayW (progEmit prog) name}' (compiler/FFI-ABI.md section 1)")
    else if imp.result == "Array" then
      Err
        (gapLP
          prog
          "wasm: foreign call '\{externDisplayW (progEmit prog) name}' returns 'Array Int', which no FFI target can return (compiler/FFI-ABI.md section 2.4, docs/spec/WASM-SEMANTICS.md section 3.1). Declare the array as a parameter instead and have the binding fill it in place: its elements are copied back after the call returns")
    else
      Ok imp
  None => match ffiBindsOfW prog name
    Some binds if isSome (hostSymbol "js" binds) =>
      Err
        (missLP
          prog
          "internal error: the emit plan has no `jsffi` import for the reached extern '\{externDisplayW (progEmit prog) name}'")
    _ =>
      Err
        (missLP
          prog
          "wasm: the extern '\{externDisplayW (progEmit prog) name}' has no `js` binding, so the module has nothing to import for it; `check --target` refuses a reached extern with no binding for its target's host (T-TARGET-NO-BINDING)")

selectedJsImport : Prog -> String -> Option JsImport
selectedJsImport prog name = match omLookup name (progEmit prog).externFacts
  Some fact if fact.bindingKind == ForeignBinding => do
    host <- hostSymbol "js" fact.hostBindings
    map
      (shape => JsImport {
        medakaName = name,
        jsName = host,
        params = shape.parameterHeads,
        result = shape.resultHead,
      })
      fact.callableShape
  _ => None

-- a foreign function as a value: a closure whose code calls the wrapper
export
emitFfiEtaW : Prog -> String -> List String
emitFfiEtaW prog name = match jsImportForW prog name
  Err gap => gap
  Ok imp =>
    let arity = listLen imp.params
    let lamName = "$" ++ WN.wasmName (WN.WGenerated WN.WFfi name 0)
    let params = synthWParams arity
    let body =
      codeParamLoadsW arity
        ++ map (p => "local.get $" ++ wParamId p) params
        ++ [callFnW prog CallValueW (jsffiWrapperW prog imp) arity, "return"]
    noteFuncRef prog lamName
    addLiftedNamed
      prog
      lamName
      (codeShapeW arity)
      ([codeHeadW lamName arity]
        ++ map ("    " ++ _) (codeParamLocalsW arity)
        ++ indent body
        ++ ["  )"])
    wConstClos prog lamName arity

-- The binding's wrapper, lifted once; its name without the `$`.  Its traps are
-- the native boundary's (compiler/FFI-ABI.md section 2.1a, 2.4).
export
jsffiWrapperW : Prog -> JsImport -> String
jsffiWrapperW prog imp =
  let emit = progEmit prog
  let name = jsffiWrapperId imp.medakaName
  let call = "foreign call '\{imp.jsName}'"
  let intTrap =
    if imp.result == "Int" then
      wasmTrap
        emit
        EPanic
        "\{call} returned a value outside Int's range -4611686018427387904..4611686018427387903 (docs/spec/WASM-SEMANTICS.md section 3.1); declare the result I64 to receive the full 64-bit range"
    else
      []
  let charTrap =
    if imp.result == "Char" then
      wasmTrap
        emit
        EPanic
        "\{call} returned a value that is not a valid Char: a Char must be a Unicode scalar, i.e. in 0..1114111 excluding the UTF-16 surrogates 55296..57343 (docs/spec/WASM-SEMANTICS.md section 3.1)"
    else
      []
  let copyTrap =
    if contains "Array" imp.params then
      wasmTrap
        emit
        EPanic
        "\{call} wrote a value outside Int's range -4611686018427387904..4611686018427387903 into an Array Int argument (docs/spec/WASM-SEMANTICS.md section 3.1)"
    else
      []
  let _ =
    if emit.closureChecked then
      forEachU
        ((sym, _) => registerW emit (checkRef sym (progFnCtx prog).origin))
        (WD.jsWrapperUses imp)
  addLiftedNamed
    prog
    ("$" ++ name)
    (FuncParams (listLen imp.params))
    (jsffiWrapperLines
      (target count =>
        callFnAtW emit (progFnCtx prog).origin CallValueW target count)
      imp
      intTrap
      charTrap
      copyTrap)
  name

export
externFamilyW : WasmEmit -> String -> Option WasmFamily
externFamilyW emit name =
  if name == siteSentinelName then
    Some WasmLeaf
  else do
    f <- lookupAssoc name (emitDemandW emit).catalogFamilies
    if isWasmExternFamily f then Some f else None

export
isWasmEtaExtern : WasmEmit -> String -> Bool
isWasmEtaExtern emit name = isSome (externFamilyW emit name)

export
runtimeNameW : Prog -> String -> String
runtimeNameW prog symbol =
  optionOr "" (externRuntimeKey (progEmit prog).externFacts symbol)

-- `setRef` and the name `r := v` desugars to are one ref-cell write.
export
isRefSetW : Prog -> String -> Bool
isRefSetW prog symbol =
  let name = runtimeNameW prog symbol
  hasFamilyW prog symbol "ref" && (name == "setRef" || name == setRefName)

export
externDisplayW : WasmEmit -> String -> String
externDisplayW emit symbol = match omLookup symbol emit.externFacts
  Some fact => fact.declaredName
  None => symbol

export
hasFamilyW : Prog -> String -> String -> Bool
hasFamilyW prog symbol tag =
  match (lookupAssoc
    (runtimeNameW prog symbol)
    (emitDemandW (progEmit prog)).catalogFamilies)
    Some family => WD.wasmFamilyTag family == tag
    None => False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "JsImport" true))))
(DUse false (UseAlias ("backend" "wasm_demand") "WD"))
(DUse false (UseGroup ("types" "extern_source") ((mem "ExternBindingKind" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "hostSymbol" false))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "externRuntimeKey" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "siteSentinelName" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "WasmFamily" true) (mem "isWasmExternFamily" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "contains" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "setRefName" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "forEachU" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmShape" true) (mem "checkRef" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_js") ((mem "jsCrossableHead" false) (mem "jsffiWrapperId" false) (mem "jsffiWrapperLines" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "indent" false))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "codeHeadW" false) (mem "codeParamLoadsW" false) (mem "codeParamLocalsW" false) (mem "codeShapeW" false) (mem "synthWParams" false) (mem "wParamId" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true) (mem "emitDemandW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "FnCtx" true) (mem "Prog" true) (mem "SelfLoopW" true) (mem "progEmit" false) (mem "progFnCtx" false))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "gapLP" false) (mem "missLP" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "noteFuncRef" false) (mem "registerW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "CallEndW" true) (mem "callFnAtW" false) (mem "callFnW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_constants") ((mem "wConstClos" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lifted") ((mem "addLiftedNamed" false))))
(DUse false (UseGroup ("backend" "wasm_emit_traps") ((mem "wasmTrap" false))))
(DTypeSig false "ffiBindsOfW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "ffiBindsOfW" ((PVar "prog") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "externFacts")) (arm (PCon "Some" (PVar "fact")) ((GBool (EBinOp "==" (EFieldAccess (EVar "fact") "bindingKind") (EVar "ForeignBinding")))) (EApp (EVar "Some") (EFieldAccess (EVar "fact") "hostBindings"))) (arm PWild () (EVar "None"))))
(DTypeSig true "isFfiExternW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isFfiExternW" ((PVar "prog") (PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "ffiBindsOfW") (EVar "prog")) (EVar "name"))))
(DTypeSig true "jsImportForW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "JsImport")))))
(DFunDef false "jsImportForW" ((PVar "prog") (PVar "name")) (EMatch (EApp (EApp (EVar "selectedJsImport") (EVar "prog")) (EVar "name")) (arm (PCon "Some" (PVar "imp")) () (EIf (EApp (EVar "not") (EApp (EApp (EVar "allList") (EVar "jsCrossableHead")) (EBinOp "::" (EFieldAccess (EVar "imp") "result") (EFieldAccess (EVar "imp") "params")))) (EApp (EVar "Err") (EApp (EApp (EVar "gapLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: a non-crossable type reached the lowering of foreign call '")) (EApp (EVar "$core.display") (EApp (EApp (EVar "externDisplayW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "name")))) (ELit (LString "' (compiler/FFI-ABI.md section 1)"))))) (EIf (EBinOp "==" (EFieldAccess (EVar "imp") "result") (ELit (LString "Array"))) (EApp (EVar "Err") (EApp (EApp (EVar "gapLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: foreign call '")) (EApp (EVar "$core.display") (EApp (EApp (EVar "externDisplayW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "name")))) (ELit (LString "' returns 'Array Int', which no FFI target can return (compiler/FFI-ABI.md section 2.4, docs/spec/WASM-SEMANTICS.md section 3.1). Declare the array as a parameter instead and have the binding fill it in place: its elements are copied back after the call returns"))))) (EApp (EVar "Ok") (EVar "imp"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "ffiBindsOfW") (EVar "prog")) (EVar "name")) (arm (PCon "Some" (PVar "binds")) ((GBool (EApp (EVar "isSome") (EApp (EApp (EVar "hostSymbol") (ELit (LString "js"))) (EVar "binds"))))) (EApp (EVar "Err") (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the emit plan has no `jsffi` import for the reached extern '")) (EApp (EVar "$core.display") (EApp (EApp (EVar "externDisplayW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "name")))) (ELit (LString "'")))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: the extern '")) (EApp (EVar "$core.display") (EApp (EApp (EVar "externDisplayW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "name")))) (ELit (LString "' has no `js` binding, so the module has nothing to import for it; `check --target` refuses a reached extern with no binding for its target's host (T-TARGET-NO-BINDING)"))))))))))
(DTypeSig false "selectedJsImport" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "JsImport")))))
(DFunDef false "selectedJsImport" ((PVar "prog") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "externFacts")) (arm (PCon "Some" (PVar "fact")) ((GBool (EBinOp "==" (EFieldAccess (EVar "fact") "bindingKind") (EVar "ForeignBinding")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "hostSymbol") (ELit (LString "js"))) (EFieldAccess (EVar "fact") "hostBindings"))) (ELam ((PVar "host")) (EApp (EApp (EVar "map") (ELam ((PVar "shape")) (ERecordCreate "JsImport" ((fa "medakaName" (EVar "name")) (fa "jsName" (EVar "host")) (fa "params" (EFieldAccess (EVar "shape") "parameterHeads")) (fa "result" (EFieldAccess (EVar "shape") "resultHead")))))) (EFieldAccess (EVar "fact") "callableShape"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "emitFfiEtaW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitFfiEtaW" ((PVar "prog") (PVar "name")) (EMatch (EApp (EApp (EVar "jsImportForW") (EVar "prog")) (EVar "name")) (arm (PCon "Err" (PVar "gap")) () (EVar "gap")) (arm (PCon "Ok" (PVar "imp")) () (EBlock (DoLet false false (PVar "arity") (EApp (EVar "listLen") (EFieldAccess (EVar "imp") "params"))) (DoLet false false (PVar "lamName") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WFfi")) (EVar "name")) (ELit (LInt 0)))))) (DoLet false false (PVar "params") (EApp (EVar "synthWParams") (EVar "arity"))) (DoLet false false (PVar "body") (EBinOp "++" (EBinOp "++" (EApp (EVar "codeParamLoadsW") (EVar "arity")) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "wParamId") (EVar "p"))))) (EVar "params"))) (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallValueW")) (EApp (EApp (EVar "jsffiWrapperW") (EVar "prog")) (EVar "imp"))) (EVar "arity")) (ELit (LString "return"))))) (DoExpr (EApp (EApp (EVar "noteFuncRef") (EVar "prog")) (EVar "lamName"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addLiftedNamed") (EVar "prog")) (EVar "lamName")) (EApp (EVar "codeShapeW") (EVar "arity"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "codeHeadW") (EVar "lamName")) (EVar "arity"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "    ")) (EVar "$sec$s")))) (EApp (EVar "codeParamLocalsW") (EVar "arity")))) (EApp (EVar "indent") (EVar "body"))) (EListLit (ELit (LString "  )")))))) (DoExpr (EApp (EApp (EApp (EVar "wConstClos") (EVar "prog")) (EVar "lamName")) (EVar "arity")))))))
(DTypeSig true "jsffiWrapperW" (TyFun (TyCon "Prog") (TyFun (TyCon "JsImport") (TyCon "String"))))
(DFunDef false "jsffiWrapperW" ((PVar "prog") (PVar "imp")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false (PVar "name") (EApp (EVar "jsffiWrapperId") (EFieldAccess (EVar "imp") "medakaName"))) (DoLet false false (PVar "call") (EBinOp "++" (EBinOp "++" (ELit (LString "foreign call '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "imp") "jsName"))) (ELit (LString "'")))) (DoLet false false (PVar "intTrap") (EIf (EBinOp "==" (EFieldAccess (EVar "imp") "result") (ELit (LString "Int"))) (EApp (EApp (EApp (EVar "wasmTrap") (EVar "emit")) (EVar "EPanic")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString " returned a value outside Int's range -4611686018427387904..4611686018427387903 (docs/spec/WASM-SEMANTICS.md section 3.1); declare the result I64 to receive the full 64-bit range")))) (EListLit))) (DoLet false false (PVar "charTrap") (EIf (EBinOp "==" (EFieldAccess (EVar "imp") "result") (ELit (LString "Char"))) (EApp (EApp (EApp (EVar "wasmTrap") (EVar "emit")) (EVar "EPanic")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString " returned a value that is not a valid Char: a Char must be a Unicode scalar, i.e. in 0..1114111 excluding the UTF-16 surrogates 55296..57343 (docs/spec/WASM-SEMANTICS.md section 3.1)")))) (EListLit))) (DoLet false false (PVar "copyTrap") (EIf (EApp (EApp (EVar "contains") (ELit (LString "Array"))) (EFieldAccess (EVar "imp") "params")) (EApp (EApp (EApp (EVar "wasmTrap") (EVar "emit")) (EVar "EPanic")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString " wrote a value outside Int's range -4611686018427387904..4611686018427387903 into an Array Int argument (docs/spec/WASM-SEMANTICS.md section 3.1)")))) (EListLit))) (DoLet false false PWild (EIf (EFieldAccess (EVar "emit") "closureChecked") (EApp (EApp (EVar "forEachU") (ELam ((PTuple (PVar "sym") PWild)) (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EVar "checkRef") (EVar "sym")) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin"))))) (EApp (EVar "WD.jsWrapperUses") (EVar "imp"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addLiftedNamed") (EVar "prog")) (EBinOp "++" (ELit (LString "$")) (EVar "name"))) (EApp (EVar "FuncParams") (EApp (EVar "listLen") (EFieldAccess (EVar "imp") "params")))) (EApp (EApp (EApp (EApp (EApp (EVar "jsffiWrapperLines") (ELam ((PVar "target") (PVar "count")) (EApp (EApp (EApp (EApp (EApp (EVar "callFnAtW") (EVar "emit")) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin")) (EVar "CallValueW")) (EVar "target")) (EVar "count")))) (EVar "imp")) (EVar "intTrap")) (EVar "charTrap")) (EVar "copyTrap")))) (DoExpr (EVar "name"))))
(DTypeSig true "externFamilyW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "WasmFamily")))))
(DFunDef false "externFamilyW" ((PVar "emit") (PVar "name")) (EIf (EBinOp "==" (EVar "name") (EVar "siteSentinelName")) (EApp (EVar "Some") (EVar "WasmLeaf")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EFieldAccess (EApp (EVar "emitDemandW") (EVar "emit")) "catalogFamilies"))) (ELam ((PVar "f")) (EIf (EApp (EVar "isWasmExternFamily") (EVar "f")) (EApp (EVar "Some") (EVar "f")) (EVar "None"))))))
(DTypeSig true "isWasmEtaExtern" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isWasmEtaExtern" ((PVar "emit") (PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "externFamilyW") (EVar "emit")) (EVar "name"))))
(DTypeSig true "runtimeNameW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "runtimeNameW" ((PVar "prog") (PVar "symbol")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "externFacts")) (EVar "symbol"))))
(DTypeSig true "isRefSetW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isRefSetW" ((PVar "prog") (PVar "symbol")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "symbol"))) (DoExpr (EBinOp "&&" (EApp (EApp (EApp (EVar "hasFamilyW") (EVar "prog")) (EVar "symbol")) (ELit (LString "ref"))) (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "setRef"))) (EBinOp "==" (EVar "name") (EVar "setRefName")))))))
(DTypeSig true "externDisplayW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "externDisplayW" ((PVar "emit") (PVar "symbol")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "symbol")) (EFieldAccess (EVar "emit") "externFacts")) (arm (PCon "Some" (PVar "fact")) () (EFieldAccess (EVar "fact") "declaredName")) (arm (PCon "None") () (EVar "symbol"))))
(DTypeSig true "hasFamilyW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "hasFamilyW" ((PVar "prog") (PVar "symbol") (PVar "tag")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "symbol"))) (EFieldAccess (EApp (EVar "emitDemandW") (EApp (EVar "progEmit") (EVar "prog"))) "catalogFamilies")) (arm (PCon "Some" (PVar "family")) () (EBinOp "==" (EApp (EVar "WD.wasmFamilyTag") (EVar "family")) (EVar "tag"))) (arm (PCon "None") () (EVar "False"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "JsImport" true))))
(DUse false (UseAlias ("backend" "wasm_demand") "WD"))
(DUse false (UseGroup ("types" "extern_source") ((mem "ExternBindingKind" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "hostSymbol" false))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "externRuntimeKey" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "siteSentinelName" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "WasmFamily" true) (mem "isWasmExternFamily" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "contains" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "setRefName" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "forEachU" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmShape" true) (mem "checkRef" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_js") ((mem "jsCrossableHead" false) (mem "jsffiWrapperId" false) (mem "jsffiWrapperLines" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "indent" false))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "codeHeadW" false) (mem "codeParamLoadsW" false) (mem "codeParamLocalsW" false) (mem "codeShapeW" false) (mem "synthWParams" false) (mem "wParamId" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true) (mem "emitDemandW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "FnCtx" true) (mem "Prog" true) (mem "SelfLoopW" true) (mem "progEmit" false) (mem "progFnCtx" false))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "gapLP" false) (mem "missLP" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "noteFuncRef" false) (mem "registerW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "CallEndW" true) (mem "callFnAtW" false) (mem "callFnW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_constants") ((mem "wConstClos" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lifted") ((mem "addLiftedNamed" false))))
(DUse false (UseGroup ("backend" "wasm_emit_traps") ((mem "wasmTrap" false))))
(DTypeSig false "ffiBindsOfW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "ffiBindsOfW" ((PVar "prog") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "externFacts")) (arm (PCon "Some" (PVar "fact")) ((GBool (EBinOp "==" (EFieldAccess (EVar "fact") "bindingKind") (EVar "ForeignBinding")))) (EApp (EVar "Some") (EFieldAccess (EVar "fact") "hostBindings"))) (arm PWild () (EVar "None"))))
(DTypeSig true "isFfiExternW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isFfiExternW" ((PVar "prog") (PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "ffiBindsOfW") (EVar "prog")) (EVar "name"))))
(DTypeSig true "jsImportForW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "JsImport")))))
(DFunDef false "jsImportForW" ((PVar "prog") (PVar "name")) (EMatch (EApp (EApp (EVar "selectedJsImport") (EVar "prog")) (EVar "name")) (arm (PCon "Some" (PVar "imp")) () (EIf (EApp (EVar "not") (EApp (EApp (EVar "allList") (EVar "jsCrossableHead")) (EBinOp "::" (EFieldAccess (EVar "imp") "result") (EFieldAccess (EVar "imp") "params")))) (EApp (EVar "Err") (EApp (EApp (EVar "gapLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: a non-crossable type reached the lowering of foreign call '")) (EApp (EVar "$core.display") (EApp (EApp (EVar "externDisplayW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "name")))) (ELit (LString "' (compiler/FFI-ABI.md section 1)"))))) (EIf (EBinOp "==" (EFieldAccess (EVar "imp") "result") (ELit (LString "Array"))) (EApp (EVar "Err") (EApp (EApp (EVar "gapLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: foreign call '")) (EApp (EVar "$core.display") (EApp (EApp (EVar "externDisplayW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "name")))) (ELit (LString "' returns 'Array Int', which no FFI target can return (compiler/FFI-ABI.md section 2.4, docs/spec/WASM-SEMANTICS.md section 3.1). Declare the array as a parameter instead and have the binding fill it in place: its elements are copied back after the call returns"))))) (EApp (EVar "Ok") (EVar "imp"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "ffiBindsOfW") (EVar "prog")) (EVar "name")) (arm (PCon "Some" (PVar "binds")) ((GBool (EApp (EVar "isSome") (EApp (EApp (EVar "hostSymbol") (ELit (LString "js"))) (EVar "binds"))))) (EApp (EVar "Err") (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the emit plan has no `jsffi` import for the reached extern '")) (EApp (EVar "$core.display") (EApp (EApp (EVar "externDisplayW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "name")))) (ELit (LString "'")))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: the extern '")) (EApp (EVar "$core.display") (EApp (EApp (EVar "externDisplayW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "name")))) (ELit (LString "' has no `js` binding, so the module has nothing to import for it; `check --target` refuses a reached extern with no binding for its target's host (T-TARGET-NO-BINDING)"))))))))))
(DTypeSig false "selectedJsImport" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "JsImport")))))
(DFunDef false "selectedJsImport" ((PVar "prog") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "externFacts")) (arm (PCon "Some" (PVar "fact")) ((GBool (EBinOp "==" (EFieldAccess (EVar "fact") "bindingKind") (EVar "ForeignBinding")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "hostSymbol") (ELit (LString "js"))) (EFieldAccess (EVar "fact") "hostBindings"))) (ELam ((PVar "host")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "shape")) (ERecordCreate "JsImport" ((fa "medakaName" (EVar "name")) (fa "jsName" (EVar "host")) (fa "params" (EFieldAccess (EVar "shape") "parameterHeads")) (fa "result" (EFieldAccess (EVar "shape") "resultHead")))))) (EFieldAccess (EVar "fact") "callableShape"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "emitFfiEtaW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitFfiEtaW" ((PVar "prog") (PVar "name")) (EMatch (EApp (EApp (EVar "jsImportForW") (EVar "prog")) (EVar "name")) (arm (PCon "Err" (PVar "gap")) () (EVar "gap")) (arm (PCon "Ok" (PVar "imp")) () (EBlock (DoLet false false (PVar "arity") (EApp (EVar "listLen") (EFieldAccess (EVar "imp") "params"))) (DoLet false false (PVar "lamName") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WFfi")) (EVar "name")) (ELit (LInt 0)))))) (DoLet false false (PVar "params") (EApp (EVar "synthWParams") (EVar "arity"))) (DoLet false false (PVar "body") (EBinOp "++" (EBinOp "++" (EApp (EVar "codeParamLoadsW") (EVar "arity")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "wParamId") (EVar "p"))))) (EVar "params"))) (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallValueW")) (EApp (EApp (EVar "jsffiWrapperW") (EVar "prog")) (EVar "imp"))) (EVar "arity")) (ELit (LString "return"))))) (DoExpr (EApp (EApp (EVar "noteFuncRef") (EVar "prog")) (EVar "lamName"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addLiftedNamed") (EVar "prog")) (EVar "lamName")) (EApp (EVar "codeShapeW") (EVar "arity"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "codeHeadW") (EVar "lamName")) (EVar "arity"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "    ")) (EVar "$sec$s")))) (EApp (EVar "codeParamLocalsW") (EVar "arity")))) (EApp (EVar "indent") (EVar "body"))) (EListLit (ELit (LString "  )")))))) (DoExpr (EApp (EApp (EApp (EVar "wConstClos") (EVar "prog")) (EVar "lamName")) (EVar "arity")))))))
(DTypeSig true "jsffiWrapperW" (TyFun (TyCon "Prog") (TyFun (TyCon "JsImport") (TyCon "String"))))
(DFunDef false "jsffiWrapperW" ((PVar "prog") (PVar "imp")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false (PVar "name") (EApp (EVar "jsffiWrapperId") (EFieldAccess (EVar "imp") "medakaName"))) (DoLet false false (PVar "call") (EBinOp "++" (EBinOp "++" (ELit (LString "foreign call '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "imp") "jsName"))) (ELit (LString "'")))) (DoLet false false (PVar "intTrap") (EIf (EBinOp "==" (EFieldAccess (EVar "imp") "result") (ELit (LString "Int"))) (EApp (EApp (EApp (EVar "wasmTrap") (EVar "emit")) (EVar "EPanic")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString " returned a value outside Int's range -4611686018427387904..4611686018427387903 (docs/spec/WASM-SEMANTICS.md section 3.1); declare the result I64 to receive the full 64-bit range")))) (EListLit))) (DoLet false false (PVar "charTrap") (EIf (EBinOp "==" (EFieldAccess (EVar "imp") "result") (ELit (LString "Char"))) (EApp (EApp (EApp (EVar "wasmTrap") (EVar "emit")) (EVar "EPanic")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString " returned a value that is not a valid Char: a Char must be a Unicode scalar, i.e. in 0..1114111 excluding the UTF-16 surrogates 55296..57343 (docs/spec/WASM-SEMANTICS.md section 3.1)")))) (EListLit))) (DoLet false false (PVar "copyTrap") (EIf (EApp (EApp (EVar "contains") (ELit (LString "Array"))) (EFieldAccess (EVar "imp") "params")) (EApp (EApp (EApp (EVar "wasmTrap") (EVar "emit")) (EVar "EPanic")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString " wrote a value outside Int's range -4611686018427387904..4611686018427387903 into an Array Int argument (docs/spec/WASM-SEMANTICS.md section 3.1)")))) (EListLit))) (DoLet false false PWild (EIf (EFieldAccess (EVar "emit") "closureChecked") (EApp (EApp (EVar "forEachU") (ELam ((PTuple (PVar "sym") PWild)) (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EVar "checkRef") (EVar "sym")) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin"))))) (EApp (EVar "WD.jsWrapperUses") (EVar "imp"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addLiftedNamed") (EVar "prog")) (EBinOp "++" (ELit (LString "$")) (EVar "name"))) (EApp (EVar "FuncParams") (EApp (EVar "listLen") (EFieldAccess (EVar "imp") "params")))) (EApp (EApp (EApp (EApp (EApp (EVar "jsffiWrapperLines") (ELam ((PVar "target") (PVar "count")) (EApp (EApp (EApp (EApp (EApp (EVar "callFnAtW") (EVar "emit")) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin")) (EVar "CallValueW")) (EVar "target")) (EDictApp "count")))) (EVar "imp")) (EVar "intTrap")) (EVar "charTrap")) (EVar "copyTrap")))) (DoExpr (EVar "name"))))
(DTypeSig true "externFamilyW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "WasmFamily")))))
(DFunDef false "externFamilyW" ((PVar "emit") (PVar "name")) (EIf (EBinOp "==" (EVar "name") (EVar "siteSentinelName")) (EApp (EVar "Some") (EVar "WasmLeaf")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EFieldAccess (EApp (EVar "emitDemandW") (EVar "emit")) "catalogFamilies"))) (ELam ((PVar "f")) (EIf (EApp (EVar "isWasmExternFamily") (EVar "f")) (EApp (EVar "Some") (EVar "f")) (EVar "None"))))))
(DTypeSig true "isWasmEtaExtern" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isWasmEtaExtern" ((PVar "emit") (PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "externFamilyW") (EVar "emit")) (EVar "name"))))
(DTypeSig true "runtimeNameW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "runtimeNameW" ((PVar "prog") (PVar "symbol")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "externFacts")) (EVar "symbol"))))
(DTypeSig true "isRefSetW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isRefSetW" ((PVar "prog") (PVar "symbol")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "symbol"))) (DoExpr (EBinOp "&&" (EApp (EApp (EApp (EVar "hasFamilyW") (EVar "prog")) (EVar "symbol")) (ELit (LString "ref"))) (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "setRef"))) (EBinOp "==" (EVar "name") (EVar "setRefName")))))))
(DTypeSig true "externDisplayW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "externDisplayW" ((PVar "emit") (PVar "symbol")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "symbol")) (EFieldAccess (EVar "emit") "externFacts")) (arm (PCon "Some" (PVar "fact")) () (EFieldAccess (EVar "fact") "declaredName")) (arm (PCon "None") () (EVar "symbol"))))
(DTypeSig true "hasFamilyW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "hasFamilyW" ((PVar "prog") (PVar "symbol") (PVar "tag")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "symbol"))) (EFieldAccess (EApp (EVar "emitDemandW") (EApp (EVar "progEmit") (EVar "prog"))) "catalogFamilies")) (arm (PCon "Some" (PVar "family")) () (EBinOp "==" (EApp (EVar "WD.wasmFamilyTag") (EVar "family")) (EVar "tag"))) (arm (PCon "None") () (EVar "False"))))
