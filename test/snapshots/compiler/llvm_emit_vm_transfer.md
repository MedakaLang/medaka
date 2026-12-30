# META
source_lines=147
stages=DESUGAR,MARK
# SOURCE
-- Handing a call over to the bytecode VM and taking its result back.

import backend.emit_support.{appParts}
import backend.llvm_emit_apply.{emitApplyAnyRet, storeArgv}
import backend.llvm_emit_calls.{rtLine, i64Ops, emitDirectTailCall}
import backend.llvm_emit_sites.{packageCallSite}
import backend.llvm_emit_state.{TailDefine, Emit}
import backend.llvm_emit_text.{
  freshLocal, freshReg, emit, registerL, moduleOrigin, emitEntryAlloca,
  emitLines
}
import backend.llvm_emit_types.{LTy, isLocal}
import backend.llvm_preamble.{RuntimeDecl(..), declareLine, declareRuntime}
import backend.llvm_symbol_names as LN
import backend.trmc_analysis.{lengthS}
import ir.core_ir.{CExpr(..), runtimeBoundKind}
import support.ordmap.{OrdMap}

-- Both entries share the body, including every nested lambda and its captures.
-- The ordinary entry tail-calls its target. The raw entry has a result sink.
export
emitPackageTailCall : Emit ->
  OrdMap (String, LTy) ->
  TailDefine ->
  CExpr ->
  CExpr ->
  String ->
  List String ->
  Unit
emitPackageTailCall e env self hd body closure arguments =
  let id = intToString (freshLocal e)
  let native = "native" ++ id
  let transfer = "transfer" ++ id
  let ordinary = freshReg e
  emit e "  \{ordinary} = icmp eq i64 %sink, 0"
  emit e "  br i1 \{ordinary}, label %\{native}, label %\{transfer}"
  emit e (native ++ ":")
  match hd
    CVar name _ if not (isLocal env name) =>
      emitDirectTailCall e self (LN.llvmName (LN.LUserFunction name)) arguments
    _ => emitApplyAnyRet e (packageCallSite e body) closure arguments
  emit e (transfer ++ ":")
  let box = freshReg e
  let out = freshReg e
  emit e "  \{box} = inttoptr i64 %sink to ptr"
  emit e "  \{out} = load ptr, ptr \{box}"
  emit e "  store ptr null, ptr \{box}"
  emitTransferTo e out body closure arguments
  emit e "  ret i64 0"

-- The kind (`runtimeBoundKind`) and the grant and thunk of a declared bound.
export
fileBoundArgs : CExpr -> Option (String, List CExpr)
fileBoundArgs ex = match appParts ex
  (CVar name _, args, _) =>
    map (kind => (intToString kind, args)) (runtimeBoundKind name)
  _ => None

-- A file bound in tail position.  One already in force adds nothing, so its
-- body is applied as a tail call, and a loop whose calls are bounded runs in
-- constant stack; otherwise the runtime enters it around the body.
export
emitFileBoundRet : Emit -> String -> List String -> Unit
emitFileBoundRet e mode [grant, thunk] =
  let active = freshReg e
  emit e (rtLine e active "i64" "mdk_file_bound_active" (i64Ops [mode, grant]))
  let held = freshReg e
  emit e "  \{held} = icmp ne i64 \{active}, 0"
  let n = intToString (freshLocal e)
  let againL = "fbagain" ++ n
  let enterL = "fbenter" ++ n
  emit e "  br i1 \{held}, label %\{againL}, label %\{enterL}"
  emit e (againL ++ ":")
  emitApplyAnyRet e "0" thunk ["1"]
  emit e (enterL ++ ":")
  let r = freshReg e
  emit e (rtLine e r "i64" "mdk_with_file_bound" (i64Ops [mode, grant, thunk]))
  emit e "  ret i64 \{r}"
emitFileBoundRet _ _ _ = panic "llvm: file bound takes a grant and a thunk"

export
emitVmBridgeDecls : Emit -> Unit
emitVmBridgeDecls e =
  let declarations = [
    RuntimeDecl "" "void" "mdk_vm_native_value" ["ptr", "i64"] "",
    RuntimeDecl
      ""
      "void"
      "mdk_vm_native_transfer"
      ["ptr", "i64", "i32", "ptr"]
      "",
    RuntimeDecl
      ""
      "void"
      "mdk_vm_native_transfer_at"
      ["ptr", "i64", "i32", "ptr", "i64"]
      "",
  ]
  registerL e (declareRuntime moduleOrigin declarations)
  emitLines e (map declareLine declarations)

export
emitVmBridgeArguments : Emit -> List String -> Unit
emitVmBridgeArguments e = go 0
  where
    go _ [] = ()
    go index (name :: rest) =
      let pointer = freshReg e
      emit
        e
        "  \{pointer} = getelementptr i64, ptr %argv, i64 \{intToString index}"
      emit e "  \{name} = load i64, ptr \{pointer}"
      go (index + 1) rest

export
emitTransferTo : Emit -> String -> CExpr -> String -> List String -> Unit
emitTransferTo e out app closure words =
  let count = lengthS words
  let vector = freshReg e
  emitEntryAlloca e "  \{vector} = alloca i64, i64 \{intToString count}"
  storeArgv e vector words 0
  let fields = [
    ("ptr", out),
    ("i64", closure),
    ("i32", intToString count),
    ("ptr", vector),
  ]
  let site = packageCallSite e app
  if site == "0" then
    emit e (rtLine e "" "void" "mdk_vm_native_transfer" fields)
  else
    emit
      e
      (rtLine
        e
        ""
        "void"
        "mdk_vm_native_transfer_at"
        (fields ++ [("i64", site)]))

export
emitVmBridgeValue : Emit -> String -> Unit
emitVmBridgeValue e word =
  emit
    e
    (rtLine e "" "void" "mdk_vm_native_value" [("ptr", "%out"), ("i64", word)])
  emit e "  ret void"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_support") ((mem "appParts" false))))
(DUse false (UseGroup ("backend" "llvm_emit_apply") ((mem "emitApplyAnyRet" false) (mem "storeArgv" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "rtLine" false) (mem "i64Ops" false) (mem "emitDirectTailCall" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sites") ((mem "packageCallSite" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "TailDefine" false) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshLocal" false) (mem "freshReg" false) (mem "emit" false) (mem "registerL" false) (mem "moduleOrigin" false) (mem "emitEntryAlloca" false) (mem "emitLines" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" false) (mem "isLocal" false))))
(DUse false (UseGroup ("backend" "llvm_preamble") ((mem "RuntimeDecl" true) (mem "declareLine" false) (mem "declareRuntime" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "runtimeBoundKind" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DTypeSig true "emitPackageTailCall" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "TailDefine") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))))))
(DFunDef false "emitPackageTailCall" ((PVar "e") (PVar "env") (PVar "self") (PVar "hd") (PVar "body") (PVar "closure") (PVar "arguments")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "native") (EBinOp "++" (ELit (LString "native")) (EVar "id"))) (DoLet false false (PVar "transfer") (EBinOp "++" (ELit (LString "transfer")) (EVar "id"))) (DoLet false false (PVar "ordinary") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "ordinary"))) (ELit (LString " = icmp eq i64 %sink, 0"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "ordinary"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "native"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "transfer"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "native") (ELit (LString ":"))))) (DoExpr (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "name") PWild) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "name"))))) (EApp (EApp (EApp (EApp (EVar "emitDirectTailCall") (EVar "e")) (EVar "self")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name")))) (EVar "arguments"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitApplyAnyRet") (EVar "e")) (EApp (EApp (EVar "packageCallSite") (EVar "e")) (EVar "body"))) (EVar "closure")) (EVar "arguments"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "transfer") (ELit (LString ":"))))) (DoLet false false (PVar "box") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "out") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "box"))) (ELit (LString " = inttoptr i64 %sink to ptr"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString " = load ptr, ptr "))) (EApp (EVar "$core.display") (EVar "box"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  store ptr null, ptr ")) (EApp (EVar "$core.display") (EVar "box"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitTransferTo") (EVar "e")) (EVar "out")) (EVar "body")) (EVar "closure")) (EVar "arguments"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret i64 0"))))))
(DTypeSig true "fileBoundArgs" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "CExpr"))))))
(DFunDef false "fileBoundArgs" ((PVar "ex")) (EMatch (EApp (EVar "appParts") (EVar "ex")) (arm (PTuple (PCon "CVar" (PVar "name") PWild) (PVar "args") PWild) () (EApp (EApp (EVar "map") (ELam ((PVar "kind")) (ETuple (EApp (EVar "intToString") (EVar "kind")) (EVar "args")))) (EApp (EVar "runtimeBoundKind") (EVar "name")))) (arm PWild () (EVar "None"))))
(DTypeSig true "emitFileBoundRet" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "emitFileBoundRet" ((PVar "e") (PVar "mode") (PList (PVar "grant") (PVar "thunk"))) (EBlock (DoLet false false (PVar "active") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "active")) (ELit (LString "i64"))) (ELit (LString "mdk_file_bound_active"))) (EApp (EVar "i64Ops") (EListLit (EVar "mode") (EVar "grant")))))) (DoLet false false (PVar "held") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "held"))) (ELit (LString " = icmp ne i64 "))) (EApp (EVar "$core.display") (EVar "active"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "againL") (EBinOp "++" (ELit (LString "fbagain")) (EVar "n"))) (DoLet false false (PVar "enterL") (EBinOp "++" (ELit (LString "fbenter")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "held"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "againL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "enterL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "againL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitApplyAnyRet") (EVar "e")) (ELit (LString "0"))) (EVar "thunk")) (EListLit (ELit (LString "1"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "enterL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_with_file_bound"))) (EApp (EVar "i64Ops") (EListLit (EVar "mode") (EVar "grant") (EVar "thunk")))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ret i64 ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "")))))))
(DFunDef false "emitFileBoundRet" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "llvm: file bound takes a grant and a thunk"))))
(DTypeSig true "emitVmBridgeDecls" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "emitVmBridgeDecls" ((PVar "e")) (EBlock (DoLet false false (PVar "declarations") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "RuntimeDecl") (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_vm_native_value"))) (EListLit (ELit (LString "ptr")) (ELit (LString "i64")))) (ELit (LString ""))) (EApp (EApp (EApp (EApp (EApp (EVar "RuntimeDecl") (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_vm_native_transfer"))) (EListLit (ELit (LString "ptr")) (ELit (LString "i64")) (ELit (LString "i32")) (ELit (LString "ptr")))) (ELit (LString ""))) (EApp (EApp (EApp (EApp (EApp (EVar "RuntimeDecl") (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_vm_native_transfer_at"))) (EListLit (ELit (LString "ptr")) (ELit (LString "i64")) (ELit (LString "i32")) (ELit (LString "ptr")) (ELit (LString "i64")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EVar "declareRuntime") (EVar "moduleOrigin")) (EVar "declarations")))) (DoExpr (EApp (EApp (EVar "emitLines") (EVar "e")) (EApp (EApp (EVar "map") (EVar "declareLine")) (EVar "declarations"))))))
(DTypeSig true "emitVmBridgeArguments" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "emitVmBridgeArguments" ((PVar "e")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "index") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "pointer") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "pointer"))) (ELit (LString " = getelementptr i64, ptr %argv, i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "index")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "pointer"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig true "emitTransferTo" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "emitTransferTo" ((PVar "e") (PVar "out") (PVar "app") (PVar "closure") (PVar "words")) (EBlock (DoLet false false (PVar "count") (EApp (EVar "lengthS") (EVar "words"))) (DoLet false false (PVar "vector") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emitEntryAlloca") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "vector"))) (ELit (LString " = alloca i64, i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "count")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "storeArgv") (EVar "e")) (EVar "vector")) (EVar "words")) (ELit (LInt 0)))) (DoLet false false (PVar "fields") (EListLit (ETuple (ELit (LString "ptr")) (EVar "out")) (ETuple (ELit (LString "i64")) (EVar "closure")) (ETuple (ELit (LString "i32")) (EApp (EVar "intToString") (EVar "count"))) (ETuple (ELit (LString "ptr")) (EVar "vector")))) (DoLet false false (PVar "site") (EApp (EApp (EVar "packageCallSite") (EVar "e")) (EVar "app"))) (DoExpr (EIf (EBinOp "==" (EVar "site") (ELit (LString "0"))) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_vm_native_transfer"))) (EVar "fields"))) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_vm_native_transfer_at"))) (EBinOp "++" (EVar "fields") (EListLit (ETuple (ELit (LString "i64")) (EVar "site"))))))))))
(DTypeSig true "emitVmBridgeValue" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "emitVmBridgeValue" ((PVar "e") (PVar "word")) (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_vm_native_value"))) (EListLit (ETuple (ELit (LString "ptr")) (ELit (LString "%out"))) (ETuple (ELit (LString "i64")) (EVar "word")))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret void"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_support") ((mem "appParts" false))))
(DUse false (UseGroup ("backend" "llvm_emit_apply") ((mem "emitApplyAnyRet" false) (mem "storeArgv" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "rtLine" false) (mem "i64Ops" false) (mem "emitDirectTailCall" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sites") ((mem "packageCallSite" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "TailDefine" false) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshLocal" false) (mem "freshReg" false) (mem "emit" false) (mem "registerL" false) (mem "moduleOrigin" false) (mem "emitEntryAlloca" false) (mem "emitLines" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" false) (mem "isLocal" false))))
(DUse false (UseGroup ("backend" "llvm_preamble") ((mem "RuntimeDecl" true) (mem "declareLine" false) (mem "declareRuntime" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "runtimeBoundKind" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DTypeSig true "emitPackageTailCall" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "TailDefine") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))))))
(DFunDef false "emitPackageTailCall" ((PVar "e") (PVar "env") (PVar "self") (PVar "hd") (PVar "body") (PVar "closure") (PVar "arguments")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "native") (EBinOp "++" (ELit (LString "native")) (EVar "id"))) (DoLet false false (PVar "transfer") (EBinOp "++" (ELit (LString "transfer")) (EVar "id"))) (DoLet false false (PVar "ordinary") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "ordinary"))) (ELit (LString " = icmp eq i64 %sink, 0"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "ordinary"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "native"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "transfer"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "native") (ELit (LString ":"))))) (DoExpr (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "name") PWild) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "name"))))) (EApp (EApp (EApp (EApp (EVar "emitDirectTailCall") (EVar "e")) (EVar "self")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name")))) (EVar "arguments"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitApplyAnyRet") (EVar "e")) (EApp (EApp (EVar "packageCallSite") (EVar "e")) (EVar "body"))) (EVar "closure")) (EVar "arguments"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "transfer") (ELit (LString ":"))))) (DoLet false false (PVar "box") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "out") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "box"))) (ELit (LString " = inttoptr i64 %sink to ptr"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString " = load ptr, ptr "))) (EApp (EVar "$core.display") (EVar "box"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  store ptr null, ptr ")) (EApp (EVar "$core.display") (EVar "box"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitTransferTo") (EVar "e")) (EVar "out")) (EVar "body")) (EVar "closure")) (EVar "arguments"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret i64 0"))))))
(DTypeSig true "fileBoundArgs" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "CExpr"))))))
(DFunDef false "fileBoundArgs" ((PVar "ex")) (EMatch (EApp (EVar "appParts") (EVar "ex")) (arm (PTuple (PCon "CVar" (PVar "name") PWild) (PVar "args") PWild) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "kind")) (ETuple (EApp (EVar "intToString") (EVar "kind")) (EVar "args")))) (EApp (EVar "runtimeBoundKind") (EVar "name")))) (arm PWild () (EVar "None"))))
(DTypeSig true "emitFileBoundRet" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "emitFileBoundRet" ((PVar "e") (PVar "mode") (PList (PVar "grant") (PVar "thunk"))) (EBlock (DoLet false false (PVar "active") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "active")) (ELit (LString "i64"))) (ELit (LString "mdk_file_bound_active"))) (EApp (EVar "i64Ops") (EListLit (EVar "mode") (EVar "grant")))))) (DoLet false false (PVar "held") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "held"))) (ELit (LString " = icmp ne i64 "))) (EApp (EVar "$core.display") (EVar "active"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "againL") (EBinOp "++" (ELit (LString "fbagain")) (EVar "n"))) (DoLet false false (PVar "enterL") (EBinOp "++" (ELit (LString "fbenter")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "held"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "againL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "enterL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "againL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitApplyAnyRet") (EVar "e")) (ELit (LString "0"))) (EVar "thunk")) (EListLit (ELit (LString "1"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "enterL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_with_file_bound"))) (EApp (EVar "i64Ops") (EListLit (EVar "mode") (EVar "grant") (EVar "thunk")))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ret i64 ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "")))))))
(DFunDef false "emitFileBoundRet" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "llvm: file bound takes a grant and a thunk"))))
(DTypeSig true "emitVmBridgeDecls" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "emitVmBridgeDecls" ((PVar "e")) (EBlock (DoLet false false (PVar "declarations") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "RuntimeDecl") (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_vm_native_value"))) (EListLit (ELit (LString "ptr")) (ELit (LString "i64")))) (ELit (LString ""))) (EApp (EApp (EApp (EApp (EApp (EVar "RuntimeDecl") (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_vm_native_transfer"))) (EListLit (ELit (LString "ptr")) (ELit (LString "i64")) (ELit (LString "i32")) (ELit (LString "ptr")))) (ELit (LString ""))) (EApp (EApp (EApp (EApp (EApp (EVar "RuntimeDecl") (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_vm_native_transfer_at"))) (EListLit (ELit (LString "ptr")) (ELit (LString "i64")) (ELit (LString "i32")) (ELit (LString "ptr")) (ELit (LString "i64")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EVar "declareRuntime") (EVar "moduleOrigin")) (EVar "declarations")))) (DoExpr (EApp (EApp (EVar "emitLines") (EVar "e")) (EApp (EApp (EMethodRef "map") (EVar "declareLine")) (EVar "declarations"))))))
(DTypeSig true "emitVmBridgeArguments" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "emitVmBridgeArguments" ((PVar "e")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "index") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "pointer") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "pointer"))) (ELit (LString " = getelementptr i64, ptr %argv, i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EMethodRef "index")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "pointer"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig true "emitTransferTo" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "emitTransferTo" ((PVar "e") (PVar "out") (PVar "app") (PVar "closure") (PVar "words")) (EBlock (DoLet false false (PVar "count") (EApp (EVar "lengthS") (EVar "words"))) (DoLet false false (PVar "vector") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emitEntryAlloca") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "vector"))) (ELit (LString " = alloca i64, i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EDictApp "count")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "storeArgv") (EVar "e")) (EVar "vector")) (EVar "words")) (ELit (LInt 0)))) (DoLet false false (PVar "fields") (EListLit (ETuple (ELit (LString "ptr")) (EVar "out")) (ETuple (ELit (LString "i64")) (EVar "closure")) (ETuple (ELit (LString "i32")) (EApp (EVar "intToString") (EDictApp "count"))) (ETuple (ELit (LString "ptr")) (EVar "vector")))) (DoLet false false (PVar "site") (EApp (EApp (EVar "packageCallSite") (EVar "e")) (EVar "app"))) (DoExpr (EIf (EBinOp "==" (EVar "site") (ELit (LString "0"))) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_vm_native_transfer"))) (EVar "fields"))) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_vm_native_transfer_at"))) (EBinOp "++" (EVar "fields") (EListLit (ETuple (ELit (LString "i64")) (EVar "site"))))))))))
(DTypeSig true "emitVmBridgeValue" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "emitVmBridgeValue" ((PVar "e") (PVar "word")) (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_vm_native_value"))) (EListLit (ETuple (ELit (LString "ptr")) (ELit (LString "%out"))) (ETuple (ELit (LString "i64")) (EVar "word")))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret void"))))))
