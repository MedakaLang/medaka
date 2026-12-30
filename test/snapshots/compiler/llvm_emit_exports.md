# META
source_lines=201
stages=DESUGAR,MARK
# SOURCE
-- The export and instance tables of a native library package.

import backend.emit_plan.{EmitPlan, MethodSlot, SlotCallee, interfaceSlots}
import backend.global_plan.{initialisedModules}
import backend.llvm_emit_calls.{directCall, symRef}
import backend.llvm_emit_closures.{wordNames, emitEtaClosure, exportClosure}
import backend.llvm_emit_expr.{emitClauseResult}
import backend.llvm_emit_globals.{emitGlobal, registerGlobal}
import backend.llvm_emit_literals.{emitCString}
import backend.llvm_emit_params.{
  selfFnParamNames, closParam, clauseParamPrefix, patPosTys
}
import backend.llvm_emit_slots.{
  slotWords, slotReqCount, slotParamNames, slotGroupArguments, defaultReceiverOf
}
import backend.llvm_emit_state.{
  selfFnParamPositions, setCurImplSelfFns, clearCurImplSelfFns,
  ClauseReturn(..), Emit, packageMode, ImplGroup(..)
}
import backend.llvm_emit_text.{
  generatedName, scopeProgram, setScope, setScopeOfBind, beginDefine, endDefine,
  emit, DefineSite(..), defineHeaderAs, closeDefine, packageLinkage
}
import backend.llvm_emit_vm_transfer.{
  emitVmBridgeDecls, emitVmBridgeArguments, emitVmBridgeValue
}
import backend.llvm_symbol_names as LN
import backend.llvm_symbols.{
  CallConvention(..), LlvmParam(..), LlvmSymbol(..), Prototype(..)
}
import backend.llvm_vm_bridge.{VmBridge, clauseReturnsCallback}
import backend.package_plan.{
  PackageBinding, PackageBindingKind(..), PackageInstance
}
import backend.trmc_analysis.{lengthS}
import frontend.ast.{noDeclLoc}
import list.{sortOn, zip}
import support.ordmap.{omLookup, omHasKey, omFromPairs, omEmpty}
import support.util.{isNonEmptyL, isEmptyL, joinWith}

export
packageInitSymbol : Int -> String
packageInitSymbol k = "mdk_pkg_init_\{intToString k}"

export
emitExportTable : Emit ->
  List String ->
  List PackageBinding ->
  List PackageInstance ->
  EmitPlan ->
  List VmBridge ->
  Unit
emitExportTable e libs rows instances plan bridges =
  if isEmptyL bridges && isNonEmptyL instances then emitVmBridgeDecls e
  let rowTy = "{ ptr, ptr, i32, ptr, i64, ptr, ptr, i32, i32, i32 }"
  let count = lengthS rows + lengthS instances
  let tableTy = "[\{intToString count} x \{rowTy}]"
  -- The loader searches the rows by module and name.
  let entries =
    map
      snd
      (sortOn
        fst
        (map
            (row => ((row.owner, row.coreName), emitExportRow e rowTy row))
            rows
          ++ map
            (row => ((row.owner, row.key), emitInstanceRow e rowTy row))
            instances))
  setScope e scopeProgram
  registerGlobal e False "mdk_vm_export_table" tableTy
  let linkage = packageLinkage e "constant"
  emitGlobal
    e
    "@mdk_vm_export_table = \{linkage} \{tableTy} [\{joinWith ", " entries}]"
  registerGlobal e False "mdk_vm_export_count" "i64"
  emitGlobal e "@mdk_vm_export_count = \{linkage} i64 \{intToString count}"
  let _ = beginDefine e
  defineHeaderAs
    e
    (if packageMode e.input then "define internal" else "define")
    TopLevelDefine
    "mdk_vm_export_init"
    (FuncProto CCall "void" [] "")
  emit e "entry:"
  each
    (row =>
      emit
        e
        ("  "
          ++ directCall
            e
            (Generated (LN.llvmName (LN.LModuleInit row.module)))
            "void"
            []))
    (filter (row => elem row.module libs) (initialisedModules plan.globalInit))
  emit e "  ret void"
  closeDefine e

emitExportRow : Emit -> String -> PackageBinding -> String
emitExportRow e rowTy row =
  setScopeOfBind e row.coreName
  let (arity, payload) = match row.kind
    PackageFunction n =>
      let (closure, raw) = match e.packageCallbacks
        Some callbacks if omHasKey row.coreName callbacks.targets => (
          exportClosure e callbacks row.coreName,
          "@" ++ symRef e (LN.llvmName (LN.LVmBridge row.coreName)),
        )
        _ => (fst (emitEtaClosure e row.coreName), "null")
      (n, "ptr \{raw}, i64 \{closure}, ptr null")
    PackageGlobal =>
      let cell = symRef e (LN.llvmName (LN.LUserGlobal row.coreName))
      (0, "ptr null, i64 0, ptr @\{cell}")
  setScope e scopeProgram
  "\{rowTy} { ptr \{emitCString e row.owner}, ptr \{emitCString e row.coreName}, i32 \{intToString arity}, \{payload}, ptr null, i32 0, i32 0, i32 0 }"

-- An instance row points at a constant array of the instance's slot closure
-- words; the slot closures are the ones every dictionary cell of the instance
-- holds.
emitInstanceRow : Emit -> String -> PackageInstance -> String
emitInstanceRow e rowTy row =
  setScope e scopeProgram
  let words = slotWords e row.key
  let raw = instanceSlotEntries e row.key
  let ty = "[\{intToString (lengthS words)} x i64]"
  let sym = generatedName e LN.GenDictCell ""
  registerGlobal e False sym ty
  emitGlobal
    e
    "@\{symRef e sym} = internal constant \{ty} [\{joinWith ", " (map ("i64 " ++ _) words)}]"
  "\{rowTy} { ptr \{emitCString e row.owner}, ptr \{emitCString e row.key}, i32 0, ptr \{raw}, i64 0, ptr null, ptr @\{symRef e sym}, i32 \{intToString row.supers}, i32 \{intToString row.requirements}, i32 \{intToString (lengthS words)} }"

instanceSlotEntries : Emit -> String -> String
instanceSlotEntries e key = match omLookup key e.methodTables.instances
  None => "null"
  Some table =>
    let rows =
      map
        ((slot, fill) => match fill
          [callee] => slotVmEntry e key table.iface slot callee
          _ => "null")
        (zip (interfaceSlots e.methodTables table.iface) table.fills)
    if all (== "null") rows then
      "null"
    else
      let sym = generatedName e LN.GenDictCell ""
      let ty = "[\{intToString (lengthS rows)} x ptr]"
      registerGlobal e False sym ty
      emitGlobal
        e
        "@\{symRef e sym} = internal constant \{ty} [\{joinWith ", " (map ("ptr " ++ _) rows)}]"
      "@" ++ symRef e sym

slotVmEntry : Emit -> String -> String -> MethodSlot -> SlotCallee -> String
slotVmEntry e key iface slot callee =
  let g =
    optionOrPanic
      "llvm: a method table names no impl group"
      (omLookup (intToString callee.group) !e.implGroupAt)
  let (ImplGroup method tag _ _ positions arity clauses _) = g
  let cells = if callee.inherited then 1 else slotReqCount slot g
  let values = arity - slot.contextDicts - cells
  if values < 0 || not (any clauseReturnsCallback clauses) then
    "null"
  else
    let symbol =
      LN.llvmName (LN.LVmBridge (LN.llvmName (LN.LSlotFunction key method)))
    let scope = beginDefine e
    defineHeaderAs
      e
      "define internal"
      TopLevelDefine
      symbol
      (FuncProto
        CCall
        "void"
        [closParam, LlvmParam "ptr" "%argv", LlvmParam "ptr" "%out"]
        "")
    emit e "entry:"
    emitVmBridgeArguments e (slotParamNames slot.contextDicts values)
    let args = slotGroupArguments e iface slot callee g values
    let types = patPosTys tag positions arity 0
    let env =
      omFromPairs
        (zip (wordNames clauseParamPrefix arity 0) (zip args types))
        omEmpty
    e.defaultReceiver := defaultReceiverOf e g
    setCurImplSelfFns
      e
      tag
      (selfFnParamNames clauses (selfFnParamPositions e iface method))
    e.clauseReturn := VmTransfer
    let word = emitClauseResult e env arity clauses "" noDeclLoc
    emitVmBridgeValue e word
    clearCurImplSelfFns e
    e.defaultReceiver := None
    closeDefine e
    emit e ""
    endDefine e scope
    "@" ++ symRef e symbol
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "MethodSlot" false) (mem "SlotCallee" false) (mem "interfaceSlots" false))))
(DUse false (UseGroup ("backend" "global_plan") ((mem "initialisedModules" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "directCall" false) (mem "symRef" false))))
(DUse false (UseGroup ("backend" "llvm_emit_closures") ((mem "wordNames" false) (mem "emitEtaClosure" false) (mem "exportClosure" false))))
(DUse false (UseGroup ("backend" "llvm_emit_expr") ((mem "emitClauseResult" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "emitGlobal" false) (mem "registerGlobal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "emitCString" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "selfFnParamNames" false) (mem "closParam" false) (mem "clauseParamPrefix" false) (mem "patPosTys" false))))
(DUse false (UseGroup ("backend" "llvm_emit_slots") ((mem "slotWords" false) (mem "slotReqCount" false) (mem "slotParamNames" false) (mem "slotGroupArguments" false) (mem "defaultReceiverOf" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "selfFnParamPositions" false) (mem "setCurImplSelfFns" false) (mem "clearCurImplSelfFns" false) (mem "ClauseReturn" true) (mem "Emit" false) (mem "packageMode" false) (mem "ImplGroup" true))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "generatedName" false) (mem "scopeProgram" false) (mem "setScope" false) (mem "setScopeOfBind" false) (mem "beginDefine" false) (mem "endDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeaderAs" false) (mem "closeDefine" false) (mem "packageLinkage" false))))
(DUse false (UseGroup ("backend" "llvm_emit_vm_transfer") ((mem "emitVmBridgeDecls" false) (mem "emitVmBridgeArguments" false) (mem "emitVmBridgeValue" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "LlvmSymbol" true) (mem "Prototype" true))))
(DUse false (UseGroup ("backend" "llvm_vm_bridge") ((mem "VmBridge" false) (mem "clauseReturnsCallback" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "PackageBinding" false) (mem "PackageBindingKind" true) (mem "PackageInstance" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "noDeclLoc" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false) (mem "omHasKey" false) (mem "omFromPairs" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "isNonEmptyL" false) (mem "isEmptyL" false) (mem "joinWith" false))))
(DTypeSig true "packageInitSymbol" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "packageInitSymbol" ((PVar "k")) (EBinOp "++" (EBinOp "++" (ELit (LString "mdk_pkg_init_")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString ""))))
(DTypeSig true "emitExportTable" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "PackageBinding")) (TyFun (TyApp (TyCon "List") (TyCon "PackageInstance")) (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "VmBridge")) (TyCon "Unit"))))))))
(DFunDef false "emitExportTable" ((PVar "e") (PVar "libs") (PVar "rows") (PVar "instances") (PVar "plan") (PVar "bridges")) (EBlock (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "bridges")) (EApp (EVar "isNonEmptyL") (EVar "instances"))) (EApp (EVar "emitVmBridgeDecls") (EVar "e")) (ELit LUnit))) (DoLet false false (PVar "rowTy") (ELit (LString "{ ptr, ptr, i32, ptr, i64, ptr, ptr, i32, i32, i32 }"))) (DoLet false false (PVar "count") (EBinOp "+" (EApp (EVar "lengthS") (EVar "rows")) (EApp (EVar "lengthS") (EVar "instances")))) (DoLet false false (PVar "tableTy") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "count")))) (ELit (LString " x "))) (EApp (EVar "$core.display") (EVar "rowTy"))) (ELit (LString "]")))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (ETuple (EFieldAccess (EVar "row") "owner") (EFieldAccess (EVar "row") "coreName")) (EApp (EApp (EApp (EVar "emitExportRow") (EVar "e")) (EVar "rowTy")) (EVar "row"))))) (EVar "rows")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (ETuple (EFieldAccess (EVar "row") "owner") (EFieldAccess (EVar "row") "key")) (EApp (EApp (EApp (EVar "emitInstanceRow") (EVar "e")) (EVar "rowTy")) (EVar "row"))))) (EVar "instances")))))) (DoExpr (EApp (EApp (EVar "setScope") (EVar "e")) (EVar "scopeProgram"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (ELit (LString "mdk_vm_export_table"))) (EVar "tableTy"))) (DoLet false false (PVar "linkage") (EApp (EApp (EVar "packageLinkage") (EVar "e")) (ELit (LString "constant")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@mdk_vm_export_table = ")) (EApp (EVar "$core.display") (EVar "linkage"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "tableTy"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "entries")))) (ELit (LString "]"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (ELit (LString "mdk_vm_export_count"))) (ELit (LString "i64")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@mdk_vm_export_count = ")) (EApp (EVar "$core.display") (EVar "linkage"))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "count")))) (ELit (LString ""))))) (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (EIf (EApp (EVar "packageMode") (EFieldAccess (EVar "e") "input")) (ELit (LString "define internal")) (ELit (LString "define")))) (EVar "TopLevelDefine")) (ELit (LString "mdk_vm_export_init"))) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "CCall")) (ELit (LString "void"))) (EListLit)) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "row")) (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ")) (EApp (EApp (EApp (EApp (EVar "directCall") (EVar "e")) (EApp (EVar "Generated") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LModuleInit") (EFieldAccess (EVar "row") "module"))))) (ELit (LString "void"))) (EListLit)))))) (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (EApp (EApp (EVar "elem") (EFieldAccess (EVar "row") "module")) (EVar "libs")))) (EApp (EVar "initialisedModules") (EFieldAccess (EVar "plan") "globalInit"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret void")))) (DoExpr (EApp (EVar "closeDefine") (EVar "e")))))
(DTypeSig false "emitExportRow" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "PackageBinding") (TyCon "String")))))
(DFunDef false "emitExportRow" ((PVar "e") (PVar "rowTy") (PVar "row")) (EBlock (DoExpr (EApp (EApp (EVar "setScopeOfBind") (EVar "e")) (EFieldAccess (EVar "row") "coreName"))) (DoLet false false (PTuple (PVar "arity") (PVar "payload")) (EMatch (EFieldAccess (EVar "row") "kind") (arm (PCon "PackageFunction" (PVar "n")) () (EBlock (DoLet false false (PTuple (PVar "closure") (PVar "raw")) (EMatch (EFieldAccess (EVar "e") "packageCallbacks") (arm (PCon "Some" (PVar "callbacks")) ((GBool (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "coreName")) (EFieldAccess (EVar "callbacks") "targets")))) (ETuple (EApp (EApp (EApp (EVar "exportClosure") (EVar "e")) (EVar "callbacks")) (EFieldAccess (EVar "row") "coreName")) (EBinOp "++" (ELit (LString "@")) (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LVmBridge") (EFieldAccess (EVar "row") "coreName"))))))) (arm PWild () (ETuple (EApp (EVar "fst") (EApp (EApp (EVar "emitEtaClosure") (EVar "e")) (EFieldAccess (EVar "row") "coreName"))) (ELit (LString "null")))))) (DoExpr (ETuple (EVar "n") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ptr ")) (EApp (EVar "$core.display") (EVar "raw"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "closure"))) (ELit (LString ", ptr null"))))))) (arm (PCon "PackageGlobal") () (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserGlobal") (EFieldAccess (EVar "row") "coreName"))))) (DoExpr (ETuple (ELit (LInt 0)) (EBinOp "++" (EBinOp "++" (ELit (LString "ptr null, i64 0, ptr @")) (EApp (EVar "$core.display") (EVar "cell"))) (ELit (LString ""))))))))) (DoExpr (EApp (EApp (EVar "setScope") (EVar "e")) (EVar "scopeProgram"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowTy"))) (ELit (LString " { ptr "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "emitCString") (EVar "e")) (EFieldAccess (EVar "row") "owner")))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "emitCString") (EVar "e")) (EFieldAccess (EVar "row") "coreName")))) (ELit (LString ", i32 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "arity")))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "payload"))) (ELit (LString ", ptr null, i32 0, i32 0, i32 0 }"))))))
(DTypeSig false "emitInstanceRow" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "PackageInstance") (TyCon "String")))))
(DFunDef false "emitInstanceRow" ((PVar "e") (PVar "rowTy") (PVar "row")) (EBlock (DoExpr (EApp (EApp (EVar "setScope") (EVar "e")) (EVar "scopeProgram"))) (DoLet false false (PVar "words") (EApp (EApp (EVar "slotWords") (EVar "e")) (EFieldAccess (EVar "row") "key"))) (DoLet false false (PVar "raw") (EApp (EApp (EVar "instanceSlotEntries") (EVar "e")) (EFieldAccess (EVar "row") "key"))) (DoLet false false (PVar "ty") (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "lengthS") (EVar "words"))))) (ELit (LString " x i64]")))) (DoLet false false (PVar "sym") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenDictCell")) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "sym")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "sym")))) (ELit (LString " = internal constant "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "i64 ")) (EVar "$sec$s")))) (EVar "words"))))) (ELit (LString "]"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowTy"))) (ELit (LString " { ptr "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "emitCString") (EVar "e")) (EFieldAccess (EVar "row") "owner")))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "emitCString") (EVar "e")) (EFieldAccess (EVar "row") "key")))) (ELit (LString ", i32 0, ptr "))) (EApp (EVar "$core.display") (EVar "raw"))) (ELit (LString ", i64 0, ptr null, ptr @"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "sym")))) (ELit (LString ", i32 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "row") "supers")))) (ELit (LString ", i32 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "row") "requirements")))) (ELit (LString ", i32 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "lengthS") (EVar "words"))))) (ELit (LString " }"))))))
(DTypeSig false "instanceSlotEntries" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "instanceSlotEntries" ((PVar "e") (PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "e") "methodTables") "instances")) (arm (PCon "None") () (ELit (LString "null"))) (arm (PCon "Some" (PVar "table")) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "slot") (PVar "fill"))) (EMatch (EVar "fill") (arm (PList (PVar "callee")) () (EApp (EApp (EApp (EApp (EApp (EVar "slotVmEntry") (EVar "e")) (EVar "key")) (EFieldAccess (EVar "table") "iface")) (EVar "slot")) (EVar "callee"))) (arm PWild () (ELit (LString "null")))))) (EApp (EApp (EVar "zip") (EApp (EApp (EVar "interfaceSlots") (EFieldAccess (EVar "e") "methodTables")) (EFieldAccess (EVar "table") "iface"))) (EFieldAccess (EVar "table") "fills")))) (DoExpr (EIf (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "null"))))) (EVar "rows")) (ELit (LString "null")) (EBlock (DoLet false false (PVar "sym") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenDictCell")) (ELit (LString "")))) (DoLet false false (PVar "ty") (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "lengthS") (EVar "rows"))))) (ELit (LString " x ptr]")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "sym")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "sym")))) (ELit (LString " = internal constant "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "ptr ")) (EVar "$sec$s")))) (EVar "rows"))))) (ELit (LString "]"))))) (DoExpr (EBinOp "++" (ELit (LString "@")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "sym")))))))))))
(DTypeSig false "slotVmEntry" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "MethodSlot") (TyFun (TyCon "SlotCallee") (TyCon "String")))))))
(DFunDef false "slotVmEntry" ((PVar "e") (PVar "key") (PVar "iface") (PVar "slot") (PVar "callee")) (EBlock (DoLet false false (PVar "g") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "llvm: a method table names no impl group"))) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EFieldAccess (EVar "callee") "group"))) (EUnOp "!" (EFieldAccess (EVar "e") "implGroupAt"))))) (DoLet false false (PCon "ImplGroup" (PVar "method") (PVar "tag") PWild PWild (PVar "positions") (PVar "arity") (PVar "clauses") PWild) (EVar "g")) (DoLet false false (PVar "cells") (EIf (EFieldAccess (EVar "callee") "inherited") (ELit (LInt 1)) (EApp (EApp (EVar "slotReqCount") (EVar "slot")) (EVar "g")))) (DoLet false false (PVar "values") (EBinOp "-" (EBinOp "-" (EVar "arity") (EFieldAccess (EVar "slot") "contextDicts")) (EVar "cells"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "values") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "clauseReturnsCallback")) (EVar "clauses")))) (ELit (LString "null")) (EBlock (DoLet false false (PVar "symbol") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LVmBridge") (EApp (EVar "LN.llvmName") (EApp (EApp (EVar "LN.LSlotFunction") (EVar "key")) (EVar "method")))))) (DoLet false false (PVar "scope") (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "TopLevelDefine")) (EVar "symbol")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "CCall")) (ELit (LString "void"))) (EListLit (EVar "closParam") (EApp (EApp (EVar "LlvmParam") (ELit (LString "ptr"))) (ELit (LString "%argv"))) (EApp (EApp (EVar "LlvmParam") (ELit (LString "ptr"))) (ELit (LString "%out"))))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EVar "emitVmBridgeArguments") (EVar "e")) (EApp (EApp (EVar "slotParamNames") (EFieldAccess (EVar "slot") "contextDicts")) (EVar "values")))) (DoLet false false (PVar "args") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "slotGroupArguments") (EVar "e")) (EVar "iface")) (EVar "slot")) (EVar "callee")) (EVar "g")) (EVar "values"))) (DoLet false false (PVar "types") (EApp (EApp (EApp (EApp (EVar "patPosTys") (EVar "tag")) (EVar "positions")) (EVar "arity")) (ELit (LInt 0)))) (DoLet false false (PVar "env") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "zip") (EApp (EApp (EApp (EVar "wordNames") (EVar "clauseParamPrefix")) (EVar "arity")) (ELit (LInt 0)))) (EApp (EApp (EVar "zip") (EVar "args")) (EVar "types")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "defaultReceiver")) (EApp (EApp (EVar "defaultReceiverOf") (EVar "e")) (EVar "g")))) (DoExpr (EApp (EApp (EApp (EVar "setCurImplSelfFns") (EVar "e")) (EVar "tag")) (EApp (EApp (EVar "selfFnParamNames") (EVar "clauses")) (EApp (EApp (EApp (EVar "selfFnParamPositions") (EVar "e")) (EVar "iface")) (EVar "method"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EVar "VmTransfer"))) (DoLet false false (PVar "word") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitClauseResult") (EVar "e")) (EVar "env")) (EVar "arity")) (EVar "clauses")) (ELit (LString ""))) (EVar "noDeclLoc"))) (DoExpr (EApp (EApp (EVar "emitVmBridgeValue") (EVar "e")) (EVar "word"))) (DoExpr (EApp (EVar "clearCurImplSelfFns") (EVar "e"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "defaultReceiver")) (EVar "None"))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "endDefine") (EVar "e")) (EVar "scope"))) (DoExpr (EBinOp "++" (ELit (LString "@")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "symbol")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "MethodSlot" false) (mem "SlotCallee" false) (mem "interfaceSlots" false))))
(DUse false (UseGroup ("backend" "global_plan") ((mem "initialisedModules" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "directCall" false) (mem "symRef" false))))
(DUse false (UseGroup ("backend" "llvm_emit_closures") ((mem "wordNames" false) (mem "emitEtaClosure" false) (mem "exportClosure" false))))
(DUse false (UseGroup ("backend" "llvm_emit_expr") ((mem "emitClauseResult" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "emitGlobal" false) (mem "registerGlobal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "emitCString" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "selfFnParamNames" false) (mem "closParam" false) (mem "clauseParamPrefix" false) (mem "patPosTys" false))))
(DUse false (UseGroup ("backend" "llvm_emit_slots") ((mem "slotWords" false) (mem "slotReqCount" false) (mem "slotParamNames" false) (mem "slotGroupArguments" false) (mem "defaultReceiverOf" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "selfFnParamPositions" false) (mem "setCurImplSelfFns" false) (mem "clearCurImplSelfFns" false) (mem "ClauseReturn" true) (mem "Emit" false) (mem "packageMode" false) (mem "ImplGroup" true))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "generatedName" false) (mem "scopeProgram" false) (mem "setScope" false) (mem "setScopeOfBind" false) (mem "beginDefine" false) (mem "endDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeaderAs" false) (mem "closeDefine" false) (mem "packageLinkage" false))))
(DUse false (UseGroup ("backend" "llvm_emit_vm_transfer") ((mem "emitVmBridgeDecls" false) (mem "emitVmBridgeArguments" false) (mem "emitVmBridgeValue" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "LlvmSymbol" true) (mem "Prototype" true))))
(DUse false (UseGroup ("backend" "llvm_vm_bridge") ((mem "VmBridge" false) (mem "clauseReturnsCallback" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "PackageBinding" false) (mem "PackageBindingKind" true) (mem "PackageInstance" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "noDeclLoc" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false) (mem "omHasKey" false) (mem "omFromPairs" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "isNonEmptyL" false) (mem "isEmptyL" false) (mem "joinWith" false))))
(DTypeSig true "packageInitSymbol" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "packageInitSymbol" ((PVar "k")) (EBinOp "++" (EBinOp "++" (ELit (LString "mdk_pkg_init_")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString ""))))
(DTypeSig true "emitExportTable" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "PackageBinding")) (TyFun (TyApp (TyCon "List") (TyCon "PackageInstance")) (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "VmBridge")) (TyCon "Unit"))))))))
(DFunDef false "emitExportTable" ((PVar "e") (PVar "libs") (PVar "rows") (PVar "instances") (PVar "plan") (PVar "bridges")) (EBlock (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "bridges")) (EApp (EVar "isNonEmptyL") (EVar "instances"))) (EApp (EVar "emitVmBridgeDecls") (EVar "e")) (ELit LUnit))) (DoLet false false (PVar "rowTy") (ELit (LString "{ ptr, ptr, i32, ptr, i64, ptr, ptr, i32, i32, i32 }"))) (DoLet false false (PVar "count") (EBinOp "+" (EApp (EVar "lengthS") (EVar "rows")) (EApp (EVar "lengthS") (EVar "instances")))) (DoLet false false (PVar "tableTy") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EDictApp "count")))) (ELit (LString " x "))) (EApp (EVar "$core.display") (EVar "rowTy"))) (ELit (LString "]")))) (DoLet false false (PVar "entries") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (ETuple (EFieldAccess (EVar "row") "owner") (EFieldAccess (EVar "row") "coreName")) (EApp (EApp (EApp (EVar "emitExportRow") (EVar "e")) (EVar "rowTy")) (EVar "row"))))) (EVar "rows")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (ETuple (EFieldAccess (EVar "row") "owner") (EFieldAccess (EVar "row") "key")) (EApp (EApp (EApp (EVar "emitInstanceRow") (EVar "e")) (EVar "rowTy")) (EVar "row"))))) (EVar "instances")))))) (DoExpr (EApp (EApp (EVar "setScope") (EVar "e")) (EVar "scopeProgram"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (ELit (LString "mdk_vm_export_table"))) (EVar "tableTy"))) (DoLet false false (PVar "linkage") (EApp (EApp (EVar "packageLinkage") (EVar "e")) (ELit (LString "constant")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@mdk_vm_export_table = ")) (EApp (EVar "$core.display") (EVar "linkage"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "tableTy"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "entries")))) (ELit (LString "]"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (ELit (LString "mdk_vm_export_count"))) (ELit (LString "i64")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@mdk_vm_export_count = ")) (EApp (EVar "$core.display") (EVar "linkage"))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EDictApp "count")))) (ELit (LString ""))))) (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (EIf (EApp (EVar "packageMode") (EFieldAccess (EVar "e") "input")) (ELit (LString "define internal")) (ELit (LString "define")))) (EVar "TopLevelDefine")) (ELit (LString "mdk_vm_export_init"))) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "CCall")) (ELit (LString "void"))) (EListLit)) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "row")) (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ")) (EApp (EApp (EApp (EApp (EVar "directCall") (EVar "e")) (EApp (EVar "Generated") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LModuleInit") (EFieldAccess (EVar "row") "module"))))) (ELit (LString "void"))) (EListLit)))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (EApp (EApp (EDictApp "elem") (EFieldAccess (EVar "row") "module")) (EVar "libs")))) (EApp (EVar "initialisedModules") (EFieldAccess (EVar "plan") "globalInit"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret void")))) (DoExpr (EApp (EVar "closeDefine") (EVar "e")))))
(DTypeSig false "emitExportRow" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "PackageBinding") (TyCon "String")))))
(DFunDef false "emitExportRow" ((PVar "e") (PVar "rowTy") (PVar "row")) (EBlock (DoExpr (EApp (EApp (EVar "setScopeOfBind") (EVar "e")) (EFieldAccess (EVar "row") "coreName"))) (DoLet false false (PTuple (PVar "arity") (PVar "payload")) (EMatch (EFieldAccess (EVar "row") "kind") (arm (PCon "PackageFunction" (PVar "n")) () (EBlock (DoLet false false (PTuple (PVar "closure") (PVar "raw")) (EMatch (EFieldAccess (EVar "e") "packageCallbacks") (arm (PCon "Some" (PVar "callbacks")) ((GBool (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "coreName")) (EFieldAccess (EVar "callbacks") "targets")))) (ETuple (EApp (EApp (EApp (EVar "exportClosure") (EVar "e")) (EVar "callbacks")) (EFieldAccess (EVar "row") "coreName")) (EBinOp "++" (ELit (LString "@")) (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LVmBridge") (EFieldAccess (EVar "row") "coreName"))))))) (arm PWild () (ETuple (EApp (EVar "fst") (EApp (EApp (EVar "emitEtaClosure") (EVar "e")) (EFieldAccess (EVar "row") "coreName"))) (ELit (LString "null")))))) (DoExpr (ETuple (EVar "n") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ptr ")) (EApp (EVar "$core.display") (EVar "raw"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "closure"))) (ELit (LString ", ptr null"))))))) (arm (PCon "PackageGlobal") () (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserGlobal") (EFieldAccess (EVar "row") "coreName"))))) (DoExpr (ETuple (ELit (LInt 0)) (EBinOp "++" (EBinOp "++" (ELit (LString "ptr null, i64 0, ptr @")) (EApp (EVar "$core.display") (EVar "cell"))) (ELit (LString ""))))))))) (DoExpr (EApp (EApp (EVar "setScope") (EVar "e")) (EVar "scopeProgram"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowTy"))) (ELit (LString " { ptr "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "emitCString") (EVar "e")) (EFieldAccess (EVar "row") "owner")))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "emitCString") (EVar "e")) (EFieldAccess (EVar "row") "coreName")))) (ELit (LString ", i32 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "arity")))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "payload"))) (ELit (LString ", ptr null, i32 0, i32 0, i32 0 }"))))))
(DTypeSig false "emitInstanceRow" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "PackageInstance") (TyCon "String")))))
(DFunDef false "emitInstanceRow" ((PVar "e") (PVar "rowTy") (PVar "row")) (EBlock (DoExpr (EApp (EApp (EVar "setScope") (EVar "e")) (EVar "scopeProgram"))) (DoLet false false (PVar "words") (EApp (EApp (EVar "slotWords") (EVar "e")) (EFieldAccess (EVar "row") "key"))) (DoLet false false (PVar "raw") (EApp (EApp (EVar "instanceSlotEntries") (EVar "e")) (EFieldAccess (EVar "row") "key"))) (DoLet false false (PVar "ty") (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "lengthS") (EVar "words"))))) (ELit (LString " x i64]")))) (DoLet false false (PVar "sym") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenDictCell")) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "sym")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "sym")))) (ELit (LString " = internal constant "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "i64 ")) (EVar "$sec$s")))) (EVar "words"))))) (ELit (LString "]"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowTy"))) (ELit (LString " { ptr "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "emitCString") (EVar "e")) (EFieldAccess (EVar "row") "owner")))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "emitCString") (EVar "e")) (EFieldAccess (EVar "row") "key")))) (ELit (LString ", i32 0, ptr "))) (EApp (EVar "$core.display") (EVar "raw"))) (ELit (LString ", i64 0, ptr null, ptr @"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "sym")))) (ELit (LString ", i32 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "row") "supers")))) (ELit (LString ", i32 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "row") "requirements")))) (ELit (LString ", i32 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "lengthS") (EVar "words"))))) (ELit (LString " }"))))))
(DTypeSig false "instanceSlotEntries" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "instanceSlotEntries" ((PVar "e") (PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "e") "methodTables") "instances")) (arm (PCon "None") () (ELit (LString "null"))) (arm (PCon "Some" (PVar "table")) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "slot") (PVar "fill"))) (EMatch (EVar "fill") (arm (PList (PVar "callee")) () (EApp (EApp (EApp (EApp (EApp (EVar "slotVmEntry") (EVar "e")) (EVar "key")) (EFieldAccess (EVar "table") "iface")) (EVar "slot")) (EVar "callee"))) (arm PWild () (ELit (LString "null")))))) (EApp (EApp (EVar "zip") (EApp (EApp (EVar "interfaceSlots") (EFieldAccess (EVar "e") "methodTables")) (EFieldAccess (EVar "table") "iface"))) (EFieldAccess (EVar "table") "fills")))) (DoExpr (EIf (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "null"))))) (EVar "rows")) (ELit (LString "null")) (EBlock (DoLet false false (PVar "sym") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenDictCell")) (ELit (LString "")))) (DoLet false false (PVar "ty") (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "lengthS") (EVar "rows"))))) (ELit (LString " x ptr]")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "sym")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "sym")))) (ELit (LString " = internal constant "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "ptr ")) (EVar "$sec$s")))) (EVar "rows"))))) (ELit (LString "]"))))) (DoExpr (EBinOp "++" (ELit (LString "@")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "sym")))))))))))
(DTypeSig false "slotVmEntry" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "MethodSlot") (TyFun (TyCon "SlotCallee") (TyCon "String")))))))
(DFunDef false "slotVmEntry" ((PVar "e") (PVar "key") (PVar "iface") (PVar "slot") (PVar "callee")) (EBlock (DoLet false false (PVar "g") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "llvm: a method table names no impl group"))) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EFieldAccess (EVar "callee") "group"))) (EUnOp "!" (EFieldAccess (EVar "e") "implGroupAt"))))) (DoLet false false (PCon "ImplGroup" (PVar "method") (PVar "tag") PWild PWild (PVar "positions") (PVar "arity") (PVar "clauses") PWild) (EVar "g")) (DoLet false false (PVar "cells") (EIf (EFieldAccess (EVar "callee") "inherited") (ELit (LInt 1)) (EApp (EApp (EVar "slotReqCount") (EVar "slot")) (EVar "g")))) (DoLet false false (PVar "values") (EBinOp "-" (EBinOp "-" (EVar "arity") (EFieldAccess (EVar "slot") "contextDicts")) (EVar "cells"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "values") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "clauseReturnsCallback")) (EVar "clauses")))) (ELit (LString "null")) (EBlock (DoLet false false (PVar "symbol") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LVmBridge") (EApp (EVar "LN.llvmName") (EApp (EApp (EVar "LN.LSlotFunction") (EVar "key")) (EVar "method")))))) (DoLet false false (PVar "scope") (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "TopLevelDefine")) (EVar "symbol")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "CCall")) (ELit (LString "void"))) (EListLit (EVar "closParam") (EApp (EApp (EVar "LlvmParam") (ELit (LString "ptr"))) (ELit (LString "%argv"))) (EApp (EApp (EVar "LlvmParam") (ELit (LString "ptr"))) (ELit (LString "%out"))))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EVar "emitVmBridgeArguments") (EVar "e")) (EApp (EApp (EVar "slotParamNames") (EFieldAccess (EVar "slot") "contextDicts")) (EVar "values")))) (DoLet false false (PVar "args") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "slotGroupArguments") (EVar "e")) (EVar "iface")) (EVar "slot")) (EVar "callee")) (EVar "g")) (EVar "values"))) (DoLet false false (PVar "types") (EApp (EApp (EApp (EApp (EVar "patPosTys") (EVar "tag")) (EVar "positions")) (EVar "arity")) (ELit (LInt 0)))) (DoLet false false (PVar "env") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "zip") (EApp (EApp (EApp (EVar "wordNames") (EVar "clauseParamPrefix")) (EVar "arity")) (ELit (LInt 0)))) (EApp (EApp (EVar "zip") (EVar "args")) (EVar "types")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "defaultReceiver")) (EApp (EApp (EVar "defaultReceiverOf") (EVar "e")) (EVar "g")))) (DoExpr (EApp (EApp (EApp (EVar "setCurImplSelfFns") (EVar "e")) (EVar "tag")) (EApp (EApp (EVar "selfFnParamNames") (EVar "clauses")) (EApp (EApp (EApp (EVar "selfFnParamPositions") (EVar "e")) (EVar "iface")) (EVar "method"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EVar "VmTransfer"))) (DoLet false false (PVar "word") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitClauseResult") (EVar "e")) (EVar "env")) (EVar "arity")) (EVar "clauses")) (ELit (LString ""))) (EVar "noDeclLoc"))) (DoExpr (EApp (EApp (EVar "emitVmBridgeValue") (EVar "e")) (EVar "word"))) (DoExpr (EApp (EVar "clearCurImplSelfFns") (EVar "e"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "defaultReceiver")) (EVar "None"))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "endDefine") (EVar "e")) (EVar "scope"))) (DoExpr (EBinOp "++" (ELit (LString "@")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "symbol")))))))))
