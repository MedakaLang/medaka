# META
source_lines=193
stages=DESUGAR,MARK
# SOURCE
-- What a native image registers with the bytecode VM: its static cells, its file
-- ids, and a bridge for each function bytecode may call.

import backend.llvm_emit_calls.{rtLine, symRef}
import backend.llvm_emit_closures.{argNames, liftedAdapterType}
import backend.llvm_emit_expr.{emitClauseResult}
import backend.llvm_emit_globals.{emitGlobal, registerGlobal}
import backend.llvm_emit_params.{closParam, implParamEnvTyped}
import backend.llvm_emit_shapes.{clausePairs}
import backend.llvm_emit_sigs.{sigLookup}
import backend.llvm_emit_state.{
  ClauseReturn(..), Emit, packageMode, libraryHalf
}
import backend.llvm_emit_text.{
  generatedName, scopeImage, withScope, setScopeOfBind, beginDefine, endDefine,
  emit, registerL, DefineSite(..), defineHeaderAs, moduleOrigin, setSymOrigin,
  closeDefine
}
import backend.llvm_emit_types.{FnSig(..)}
import backend.llvm_emit_vm_transfer.{
  emitVmBridgeDecls, emitVmBridgeArguments, emitVmBridgeValue
}
import backend.llvm_preamble.{RuntimeDecl(..), declareLine, declareRuntime}
import backend.llvm_symbol_names as LN
import backend.llvm_symbols.{CallConvention(..), LlvmParam(..), Prototype(..)}
import backend.llvm_vm_bridge.{VmBridge}
import backend.package_identity.{packageRangeRows}
import backend.trmc_analysis.{lengthS}
import support.util.{reverseL, isEmptyL, joinWith}

export
emitVmBridges : Emit -> List VmBridge -> Unit
emitVmBridges _ [] = ()
emitVmBridges e bridges =
  emitVmBridgeDecls e
  each (emitVmBridge e) bridges

export
emitImageRegistration : Emit -> Unit
emitImageRegistration e =
  let cells = match e.staticCells
    Some rows => reverseL !rows
    None => []
  let vectors = map (tailVectorRow e) (reverseL !e.vectorArities)
  let ranges = match e.packageSites
    Some sites => map packageRangeRow (packageRangeRows !sites)
    None => []
  withScope e scopeImage (_ =>
    if isSome e.staticCells || libraryHalf e.input then
      if not (isEmptyL cells && isEmptyL vectors && isEmptyL ranges) then
        emitRegistrationThunk e cells vectors ranges
    else match vectors
      [] => ()
      _ =>
        let rows = emitImageRows e "{ ptr, ptr, i64 }" vectors
        let count = intToString (lengthS vectors)
        registerGlobal e False "mdk_program_tail_vectors" "{ ptr, ptr, i64 }"
        emitGlobal
          e
          "@mdk_program_tail_vectors = constant { ptr, ptr, i64 } { ptr null, ptr @\{rows}, i64 \{count} }")

packageRangeRow : (Int, Int, Int) -> String
packageRangeRow (start, el, ec) =
  "{ i64, i32, i32 } { i64 \{display start}, i32 \{display el}, i32 \{display ec} }"

tailVectorRow : Emit -> Int -> String
tailVectorRow e n =
  let ordinary = symRef e (LN.llvmName (LN.LVectorCall n))
  let tail = symRef e (LN.llvmName (LN.LVectorTail n))
  "{ ptr, ptr, i64 } { ptr @\{ordinary}, ptr @\{tail}, i64 \{intToString n} }"

emitImageRows : Emit -> String -> List String -> String
emitImageRows e rowTy entries =
  let table = generatedName e LN.GenDictCell ""
  let ty = "[\{intToString (lengthS entries)} x \{rowTy}]"
  registerGlobal e False table ty
  emitGlobal e "@\{table} = internal constant \{ty} [\{joinWith ", " entries}]"
  symRef e table

emitRegistrationRows : Emit ->
  String ->
  List (String, String) ->
  String ->
  List String ->
  Unit
emitRegistrationRows _ _ _ _ [] = ()
emitRegistrationRows e register prefix rowTy entries =
  let table = emitImageRows e rowTy entries
  emit
    e
    (rtLine
      e
      ""
      "void"
      register
      (prefix
        ++ [("ptr", "@" ++ table), ("i64", intToString (lengthS entries))]))

declarePackageRegistration : Emit -> String -> List String -> Unit
declarePackageRegistration _ _ [] = ()
declarePackageRegistration e name _ =
  let decl = RuntimeDecl "" "void" name ["ptr", "ptr", "i64"] ""
  registerL e (declareRuntime moduleOrigin [decl])
  emit e (declareLine decl)

emitRegistrationThunk : Emit ->
  List (String, Int) ->
  List String ->
  List String ->
  Unit
emitRegistrationThunk e cells vectors ranges =
  let lifted = match e.packageCallbacks
    Some callbacks => reverseL !callbacks.lifted
    None => []
  declarePackageRegistration e "mdk_register_closure_adapters" lifted
  declarePackageRegistration e "mdk_register_package_sites" ranges
  let thunk = generatedName e LN.GenDictCell ""
  let entries =
    map
      ((name, words) =>
        "{ ptr, i64 } { ptr @\{symRef e name}, i64 \{intToString words} }")
      cells
  let scope = beginDefine e
  defineHeaderAs
    e
    "define internal"
    TopLevelDefine
    thunk
    (FuncProto CCall "void" [] "")
  emit e "entry:"
  emitRegistrationRows e "mdk_register_static_cells" [] "{ ptr, i64 }" entries
  emitRegistrationRows
    e
    "mdk_register_tail_vectors"
    []
    "{ ptr, ptr, i64 }"
    vectors
  let owner = [("ptr", "@mdk_vm_export_table")]
  emitRegistrationRows
    e
    "mdk_register_closure_adapters"
    owner
    liftedAdapterType
    lifted
  emitRegistrationRows
    e
    "mdk_register_package_sites"
    owner
    "{ i64, i32, i32 }"
    ranges
  emit e "  ret void"
  closeDefine e
  endDefine e scope
  let ctorTy = "[1 x { i32, ptr, ptr }]"
  registerGlobal e False "llvm.global_ctors" ctorTy
  emitGlobal
    e
    "@llvm.global_ctors = appending global \{ctorTy} [{ i32, ptr, ptr } { i32 65535, ptr @\{symRef e thunk}, ptr null }]"

emitVmBridge : Emit -> VmBridge -> Unit
emitVmBridge e bridge =
  setScopeOfBind e bridge.name
  setSymOrigin e bridge.name bridge.site
  let types = match sigLookup e bridge.name
    Some (FnSig parameters _) => parameters
    None => []
  let env = implParamEnvTyped bridge.arity types 0
  let scope = beginDefine e
  defineHeaderAs
    e
    (if packageMode e.input then "define internal" else "define")
    TopLevelDefine
    (LN.llvmName (LN.LVmBridge bridge.name))
    (FuncProto
      CCall
      "void"
      [closParam, LlvmParam "ptr" "%argv", LlvmParam "ptr" "%out"]
      "")
  emit e "entry:"
  emitVmBridgeArguments e (argNames bridge.arity)
  e.clauseReturn := VmTransfer
  let word =
    emitClauseResult
      e
      env
      bridge.arity
      (clausePairs bridge.clauses)
      ""
      bridge.site
  emitVmBridgeValue e word
  closeDefine e
  emit e ""
  endDefine e scope
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "rtLine" false) (mem "symRef" false))))
(DUse false (UseGroup ("backend" "llvm_emit_closures") ((mem "argNames" false) (mem "liftedAdapterType" false))))
(DUse false (UseGroup ("backend" "llvm_emit_expr") ((mem "emitClauseResult" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "emitGlobal" false) (mem "registerGlobal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "closParam" false) (mem "implParamEnvTyped" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "clausePairs" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "sigLookup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "ClauseReturn" true) (mem "Emit" false) (mem "packageMode" false) (mem "libraryHalf" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "generatedName" false) (mem "scopeImage" false) (mem "withScope" false) (mem "setScopeOfBind" false) (mem "beginDefine" false) (mem "endDefine" false) (mem "emit" false) (mem "registerL" false) (mem "DefineSite" true) (mem "defineHeaderAs" false) (mem "moduleOrigin" false) (mem "setSymOrigin" false) (mem "closeDefine" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "FnSig" true))))
(DUse false (UseGroup ("backend" "llvm_emit_vm_transfer") ((mem "emitVmBridgeDecls" false) (mem "emitVmBridgeArguments" false) (mem "emitVmBridgeValue" false))))
(DUse false (UseGroup ("backend" "llvm_preamble") ((mem "RuntimeDecl" true) (mem "declareLine" false) (mem "declareRuntime" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "Prototype" true))))
(DUse false (UseGroup ("backend" "llvm_vm_bridge") ((mem "VmBridge" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "packageRangeRows" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "isEmptyL" false) (mem "joinWith" false))))
(DTypeSig true "emitVmBridges" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "VmBridge")) (TyCon "Unit"))))
(DFunDef false "emitVmBridges" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitVmBridges" ((PVar "e") (PVar "bridges")) (EBlock (DoExpr (EApp (EVar "emitVmBridgeDecls") (EVar "e"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "emitVmBridge") (EVar "e"))) (EVar "bridges")))))
(DTypeSig true "emitImageRegistration" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "emitImageRegistration" ((PVar "e")) (EBlock (DoLet false false (PVar "cells") (EMatch (EFieldAccess (EVar "e") "staticCells") (arm (PCon "Some" (PVar "rows")) () (EApp (EVar "reverseL") (EUnOp "!" (EVar "rows")))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "vectors") (EApp (EApp (EVar "map") (EApp (EVar "tailVectorRow") (EVar "e"))) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "vectorArities"))))) (DoLet false false (PVar "ranges") (EMatch (EFieldAccess (EVar "e") "packageSites") (arm (PCon "Some" (PVar "sites")) () (EApp (EApp (EVar "map") (EVar "packageRangeRow")) (EApp (EVar "packageRangeRows") (EUnOp "!" (EVar "sites"))))) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EVar "withScope") (EVar "e")) (EVar "scopeImage")) (ELam (PWild) (EIf (EBinOp "||" (EApp (EVar "isSome") (EFieldAccess (EVar "e") "staticCells")) (EApp (EVar "libraryHalf") (EFieldAccess (EVar "e") "input"))) (EIf (EApp (EVar "not") (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "cells")) (EApp (EVar "isEmptyL") (EVar "vectors"))) (EApp (EVar "isEmptyL") (EVar "ranges")))) (EApp (EApp (EApp (EApp (EVar "emitRegistrationThunk") (EVar "e")) (EVar "cells")) (EVar "vectors")) (EVar "ranges")) (ELit LUnit)) (EMatch (EVar "vectors") (arm (PList) () (ELit LUnit)) (arm PWild () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "emitImageRows") (EVar "e")) (ELit (LString "{ ptr, ptr, i64 }"))) (EVar "vectors"))) (DoLet false false (PVar "count") (EApp (EVar "intToString") (EApp (EVar "lengthS") (EVar "vectors")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (ELit (LString "mdk_program_tail_vectors"))) (ELit (LString "{ ptr, ptr, i64 }")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@mdk_program_tail_vectors = constant { ptr, ptr, i64 } { ptr null, ptr @")) (EApp (EVar "$core.display") (EVar "rows"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "count"))) (ELit (LString " }"))))))))))))))
(DTypeSig false "packageRangeRow" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyCon "String")))
(DFunDef false "packageRangeRow" ((PTuple (PVar "start") (PVar "el") (PVar "ec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "{ i64, i32, i32 } { i64 ")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "start")))) (ELit (LString ", i32 "))) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "el")))) (ELit (LString ", i32 "))) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "ec")))) (ELit (LString " }"))))
(DTypeSig false "tailVectorRow" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "tailVectorRow" ((PVar "e") (PVar "n")) (EBlock (DoLet false false (PVar "ordinary") (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LVectorCall") (EVar "n"))))) (DoLet false false (PVar "tail") (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LVectorTail") (EVar "n"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "{ ptr, ptr, i64 } { ptr @")) (EApp (EVar "$core.display") (EVar "ordinary"))) (ELit (LString ", ptr @"))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " }"))))))
(DTypeSig false "emitImageRows" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "emitImageRows" ((PVar "e") (PVar "rowTy") (PVar "entries")) (EBlock (DoLet false false (PVar "table") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenDictCell")) (ELit (LString "")))) (DoLet false false (PVar "ty") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "lengthS") (EVar "entries"))))) (ELit (LString " x "))) (EApp (EVar "$core.display") (EVar "rowTy"))) (ELit (LString "]")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "table")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString " = internal constant "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "entries")))) (ELit (LString "]"))))) (DoExpr (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "table")))))
(DTypeSig false "emitRegistrationRows" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "emitRegistrationRows" (PWild PWild PWild PWild (PList)) (ELit LUnit))
(DFunDef false "emitRegistrationRows" ((PVar "e") (PVar "register") (PVar "prefix") (PVar "rowTy") (PVar "entries")) (EBlock (DoLet false false (PVar "table") (EApp (EApp (EApp (EVar "emitImageRows") (EVar "e")) (EVar "rowTy")) (EVar "entries"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (EVar "register")) (EBinOp "++" (EVar "prefix") (EListLit (ETuple (ELit (LString "ptr")) (EBinOp "++" (ELit (LString "@")) (EVar "table"))) (ETuple (ELit (LString "i64")) (EApp (EVar "intToString") (EApp (EVar "lengthS") (EVar "entries")))))))))))
(DTypeSig false "declarePackageRegistration" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "declarePackageRegistration" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "declarePackageRegistration" ((PVar "e") (PVar "name") PWild) (EBlock (DoLet false false (PVar "decl") (EApp (EApp (EApp (EApp (EApp (EVar "RuntimeDecl") (ELit (LString ""))) (ELit (LString "void"))) (EVar "name")) (EListLit (ELit (LString "ptr")) (ELit (LString "ptr")) (ELit (LString "i64")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EVar "declareRuntime") (EVar "moduleOrigin")) (EListLit (EVar "decl"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EVar "declareLine") (EVar "decl"))))))
(DTypeSig false "emitRegistrationThunk" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "emitRegistrationThunk" ((PVar "e") (PVar "cells") (PVar "vectors") (PVar "ranges")) (EBlock (DoLet false false (PVar "lifted") (EMatch (EFieldAccess (EVar "e") "packageCallbacks") (arm (PCon "Some" (PVar "callbacks")) () (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "callbacks") "lifted")))) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EVar "declarePackageRegistration") (EVar "e")) (ELit (LString "mdk_register_closure_adapters"))) (EVar "lifted"))) (DoExpr (EApp (EApp (EApp (EVar "declarePackageRegistration") (EVar "e")) (ELit (LString "mdk_register_package_sites"))) (EVar "ranges"))) (DoLet false false (PVar "thunk") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenDictCell")) (ELit (LString "")))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "words"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "{ ptr, i64 } { ptr @")) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "name")))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "words")))) (ELit (LString " }"))))) (EVar "cells"))) (DoLet false false (PVar "scope") (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "TopLevelDefine")) (EVar "thunk")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "CCall")) (ELit (LString "void"))) (EListLit)) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitRegistrationRows") (EVar "e")) (ELit (LString "mdk_register_static_cells"))) (EListLit)) (ELit (LString "{ ptr, i64 }"))) (EVar "entries"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitRegistrationRows") (EVar "e")) (ELit (LString "mdk_register_tail_vectors"))) (EListLit)) (ELit (LString "{ ptr, ptr, i64 }"))) (EVar "vectors"))) (DoLet false false (PVar "owner") (EListLit (ETuple (ELit (LString "ptr")) (ELit (LString "@mdk_vm_export_table"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitRegistrationRows") (EVar "e")) (ELit (LString "mdk_register_closure_adapters"))) (EVar "owner")) (EVar "liftedAdapterType")) (EVar "lifted"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitRegistrationRows") (EVar "e")) (ELit (LString "mdk_register_package_sites"))) (EVar "owner")) (ELit (LString "{ i64, i32, i32 }"))) (EVar "ranges"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret void")))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "endDefine") (EVar "e")) (EVar "scope"))) (DoLet false false (PVar "ctorTy") (ELit (LString "[1 x { i32, ptr, ptr }]"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (ELit (LString "llvm.global_ctors"))) (EVar "ctorTy"))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@llvm.global_ctors = appending global ")) (EApp (EVar "$core.display") (EVar "ctorTy"))) (ELit (LString " [{ i32, ptr, ptr } { i32 65535, ptr @"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "thunk")))) (ELit (LString ", ptr null }]")))))))
(DTypeSig false "emitVmBridge" (TyFun (TyCon "Emit") (TyFun (TyCon "VmBridge") (TyCon "Unit"))))
(DFunDef false "emitVmBridge" ((PVar "e") (PVar "bridge")) (EBlock (DoExpr (EApp (EApp (EVar "setScopeOfBind") (EVar "e")) (EFieldAccess (EVar "bridge") "name"))) (DoExpr (EApp (EApp (EApp (EVar "setSymOrigin") (EVar "e")) (EFieldAccess (EVar "bridge") "name")) (EFieldAccess (EVar "bridge") "site"))) (DoLet false false (PVar "types") (EMatch (EApp (EApp (EVar "sigLookup") (EVar "e")) (EFieldAccess (EVar "bridge") "name")) (arm (PCon "Some" (PCon "FnSig" (PVar "parameters") PWild)) () (EVar "parameters")) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "implParamEnvTyped") (EFieldAccess (EVar "bridge") "arity")) (EVar "types")) (ELit (LInt 0)))) (DoLet false false (PVar "scope") (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (EIf (EApp (EVar "packageMode") (EFieldAccess (EVar "e") "input")) (ELit (LString "define internal")) (ELit (LString "define")))) (EVar "TopLevelDefine")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LVmBridge") (EFieldAccess (EVar "bridge") "name")))) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "CCall")) (ELit (LString "void"))) (EListLit (EVar "closParam") (EApp (EApp (EVar "LlvmParam") (ELit (LString "ptr"))) (ELit (LString "%argv"))) (EApp (EApp (EVar "LlvmParam") (ELit (LString "ptr"))) (ELit (LString "%out"))))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EVar "emitVmBridgeArguments") (EVar "e")) (EApp (EVar "argNames") (EFieldAccess (EVar "bridge") "arity")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EVar "VmTransfer"))) (DoLet false false (PVar "word") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitClauseResult") (EVar "e")) (EVar "env")) (EFieldAccess (EVar "bridge") "arity")) (EApp (EVar "clausePairs") (EFieldAccess (EVar "bridge") "clauses"))) (ELit (LString ""))) (EFieldAccess (EVar "bridge") "site"))) (DoExpr (EApp (EApp (EVar "emitVmBridgeValue") (EVar "e")) (EVar "word"))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "endDefine") (EVar "e")) (EVar "scope")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "rtLine" false) (mem "symRef" false))))
(DUse false (UseGroup ("backend" "llvm_emit_closures") ((mem "argNames" false) (mem "liftedAdapterType" false))))
(DUse false (UseGroup ("backend" "llvm_emit_expr") ((mem "emitClauseResult" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "emitGlobal" false) (mem "registerGlobal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "closParam" false) (mem "implParamEnvTyped" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "clausePairs" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "sigLookup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "ClauseReturn" true) (mem "Emit" false) (mem "packageMode" false) (mem "libraryHalf" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "generatedName" false) (mem "scopeImage" false) (mem "withScope" false) (mem "setScopeOfBind" false) (mem "beginDefine" false) (mem "endDefine" false) (mem "emit" false) (mem "registerL" false) (mem "DefineSite" true) (mem "defineHeaderAs" false) (mem "moduleOrigin" false) (mem "setSymOrigin" false) (mem "closeDefine" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "FnSig" true))))
(DUse false (UseGroup ("backend" "llvm_emit_vm_transfer") ((mem "emitVmBridgeDecls" false) (mem "emitVmBridgeArguments" false) (mem "emitVmBridgeValue" false))))
(DUse false (UseGroup ("backend" "llvm_preamble") ((mem "RuntimeDecl" true) (mem "declareLine" false) (mem "declareRuntime" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "Prototype" true))))
(DUse false (UseGroup ("backend" "llvm_vm_bridge") ((mem "VmBridge" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "packageRangeRows" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "isEmptyL" false) (mem "joinWith" false))))
(DTypeSig true "emitVmBridges" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "VmBridge")) (TyCon "Unit"))))
(DFunDef false "emitVmBridges" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitVmBridges" ((PVar "e") (PVar "bridges")) (EBlock (DoExpr (EApp (EVar "emitVmBridgeDecls") (EVar "e"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "emitVmBridge") (EVar "e"))) (EVar "bridges")))))
(DTypeSig true "emitImageRegistration" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "emitImageRegistration" ((PVar "e")) (EBlock (DoLet false false (PVar "cells") (EMatch (EFieldAccess (EVar "e") "staticCells") (arm (PCon "Some" (PVar "rows")) () (EApp (EVar "reverseL") (EUnOp "!" (EVar "rows")))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "vectors") (EApp (EApp (EMethodRef "map") (EApp (EVar "tailVectorRow") (EVar "e"))) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "vectorArities"))))) (DoLet false false (PVar "ranges") (EMatch (EFieldAccess (EVar "e") "packageSites") (arm (PCon "Some" (PVar "sites")) () (EApp (EApp (EMethodRef "map") (EVar "packageRangeRow")) (EApp (EVar "packageRangeRows") (EUnOp "!" (EVar "sites"))))) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EVar "withScope") (EVar "e")) (EVar "scopeImage")) (ELam (PWild) (EIf (EBinOp "||" (EApp (EVar "isSome") (EFieldAccess (EVar "e") "staticCells")) (EApp (EVar "libraryHalf") (EFieldAccess (EVar "e") "input"))) (EIf (EApp (EVar "not") (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "cells")) (EApp (EVar "isEmptyL") (EVar "vectors"))) (EApp (EVar "isEmptyL") (EVar "ranges")))) (EApp (EApp (EApp (EApp (EVar "emitRegistrationThunk") (EVar "e")) (EVar "cells")) (EVar "vectors")) (EVar "ranges")) (ELit LUnit)) (EMatch (EVar "vectors") (arm (PList) () (ELit LUnit)) (arm PWild () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "emitImageRows") (EVar "e")) (ELit (LString "{ ptr, ptr, i64 }"))) (EVar "vectors"))) (DoLet false false (PVar "count") (EApp (EVar "intToString") (EApp (EVar "lengthS") (EVar "vectors")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (ELit (LString "mdk_program_tail_vectors"))) (ELit (LString "{ ptr, ptr, i64 }")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@mdk_program_tail_vectors = constant { ptr, ptr, i64 } { ptr null, ptr @")) (EApp (EVar "$core.display") (EVar "rows"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EDictApp "count"))) (ELit (LString " }"))))))))))))))
(DTypeSig false "packageRangeRow" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyCon "String")))
(DFunDef false "packageRangeRow" ((PTuple (PVar "start") (PVar "el") (PVar "ec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "{ i64, i32, i32 } { i64 ")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "start")))) (ELit (LString ", i32 "))) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "el")))) (ELit (LString ", i32 "))) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "ec")))) (ELit (LString " }"))))
(DTypeSig false "tailVectorRow" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "tailVectorRow" ((PVar "e") (PVar "n")) (EBlock (DoLet false false (PVar "ordinary") (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LVectorCall") (EVar "n"))))) (DoLet false false (PVar "tail") (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LVectorTail") (EVar "n"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "{ ptr, ptr, i64 } { ptr @")) (EApp (EVar "$core.display") (EVar "ordinary"))) (ELit (LString ", ptr @"))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " }"))))))
(DTypeSig false "emitImageRows" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "emitImageRows" ((PVar "e") (PVar "rowTy") (PVar "entries")) (EBlock (DoLet false false (PVar "table") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenDictCell")) (ELit (LString "")))) (DoLet false false (PVar "ty") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "lengthS") (EVar "entries"))))) (ELit (LString " x "))) (EApp (EVar "$core.display") (EVar "rowTy"))) (ELit (LString "]")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "table")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString " = internal constant "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "entries")))) (ELit (LString "]"))))) (DoExpr (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "table")))))
(DTypeSig false "emitRegistrationRows" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "emitRegistrationRows" (PWild PWild PWild PWild (PList)) (ELit LUnit))
(DFunDef false "emitRegistrationRows" ((PVar "e") (PVar "register") (PVar "prefix") (PVar "rowTy") (PVar "entries")) (EBlock (DoLet false false (PVar "table") (EApp (EApp (EApp (EVar "emitImageRows") (EVar "e")) (EVar "rowTy")) (EVar "entries"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (EVar "register")) (EBinOp "++" (EVar "prefix") (EListLit (ETuple (ELit (LString "ptr")) (EBinOp "++" (ELit (LString "@")) (EVar "table"))) (ETuple (ELit (LString "i64")) (EApp (EVar "intToString") (EApp (EVar "lengthS") (EVar "entries")))))))))))
(DTypeSig false "declarePackageRegistration" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "declarePackageRegistration" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "declarePackageRegistration" ((PVar "e") (PVar "name") PWild) (EBlock (DoLet false false (PVar "decl") (EApp (EApp (EApp (EApp (EApp (EVar "RuntimeDecl") (ELit (LString ""))) (ELit (LString "void"))) (EVar "name")) (EListLit (ELit (LString "ptr")) (ELit (LString "ptr")) (ELit (LString "i64")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EVar "declareRuntime") (EVar "moduleOrigin")) (EListLit (EVar "decl"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EVar "declareLine") (EVar "decl"))))))
(DTypeSig false "emitRegistrationThunk" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "emitRegistrationThunk" ((PVar "e") (PVar "cells") (PVar "vectors") (PVar "ranges")) (EBlock (DoLet false false (PVar "lifted") (EMatch (EFieldAccess (EVar "e") "packageCallbacks") (arm (PCon "Some" (PVar "callbacks")) () (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "callbacks") "lifted")))) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EVar "declarePackageRegistration") (EVar "e")) (ELit (LString "mdk_register_closure_adapters"))) (EVar "lifted"))) (DoExpr (EApp (EApp (EApp (EVar "declarePackageRegistration") (EVar "e")) (ELit (LString "mdk_register_package_sites"))) (EVar "ranges"))) (DoLet false false (PVar "thunk") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenDictCell")) (ELit (LString "")))) (DoLet false false (PVar "entries") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "words"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "{ ptr, i64 } { ptr @")) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "name")))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "words")))) (ELit (LString " }"))))) (EVar "cells"))) (DoLet false false (PVar "scope") (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "TopLevelDefine")) (EVar "thunk")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "CCall")) (ELit (LString "void"))) (EListLit)) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitRegistrationRows") (EVar "e")) (ELit (LString "mdk_register_static_cells"))) (EListLit)) (ELit (LString "{ ptr, i64 }"))) (EVar "entries"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitRegistrationRows") (EVar "e")) (ELit (LString "mdk_register_tail_vectors"))) (EListLit)) (ELit (LString "{ ptr, ptr, i64 }"))) (EVar "vectors"))) (DoLet false false (PVar "owner") (EListLit (ETuple (ELit (LString "ptr")) (ELit (LString "@mdk_vm_export_table"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitRegistrationRows") (EVar "e")) (ELit (LString "mdk_register_closure_adapters"))) (EVar "owner")) (EVar "liftedAdapterType")) (EVar "lifted"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitRegistrationRows") (EVar "e")) (ELit (LString "mdk_register_package_sites"))) (EVar "owner")) (ELit (LString "{ i64, i32, i32 }"))) (EVar "ranges"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret void")))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "endDefine") (EVar "e")) (EVar "scope"))) (DoLet false false (PVar "ctorTy") (ELit (LString "[1 x { i32, ptr, ptr }]"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (ELit (LString "llvm.global_ctors"))) (EVar "ctorTy"))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@llvm.global_ctors = appending global ")) (EApp (EVar "$core.display") (EVar "ctorTy"))) (ELit (LString " [{ i32, ptr, ptr } { i32 65535, ptr @"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "thunk")))) (ELit (LString ", ptr null }]")))))))
(DTypeSig false "emitVmBridge" (TyFun (TyCon "Emit") (TyFun (TyCon "VmBridge") (TyCon "Unit"))))
(DFunDef false "emitVmBridge" ((PVar "e") (PVar "bridge")) (EBlock (DoExpr (EApp (EApp (EVar "setScopeOfBind") (EVar "e")) (EFieldAccess (EVar "bridge") "name"))) (DoExpr (EApp (EApp (EApp (EVar "setSymOrigin") (EVar "e")) (EFieldAccess (EVar "bridge") "name")) (EFieldAccess (EVar "bridge") "site"))) (DoLet false false (PVar "types") (EMatch (EApp (EApp (EVar "sigLookup") (EVar "e")) (EFieldAccess (EVar "bridge") "name")) (arm (PCon "Some" (PCon "FnSig" (PVar "parameters") PWild)) () (EVar "parameters")) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "implParamEnvTyped") (EFieldAccess (EVar "bridge") "arity")) (EVar "types")) (ELit (LInt 0)))) (DoLet false false (PVar "scope") (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (EIf (EApp (EVar "packageMode") (EFieldAccess (EVar "e") "input")) (ELit (LString "define internal")) (ELit (LString "define")))) (EVar "TopLevelDefine")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LVmBridge") (EFieldAccess (EVar "bridge") "name")))) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "CCall")) (ELit (LString "void"))) (EListLit (EVar "closParam") (EApp (EApp (EVar "LlvmParam") (ELit (LString "ptr"))) (ELit (LString "%argv"))) (EApp (EApp (EVar "LlvmParam") (ELit (LString "ptr"))) (ELit (LString "%out"))))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EVar "emitVmBridgeArguments") (EVar "e")) (EApp (EVar "argNames") (EFieldAccess (EVar "bridge") "arity")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EVar "VmTransfer"))) (DoLet false false (PVar "word") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitClauseResult") (EVar "e")) (EVar "env")) (EFieldAccess (EVar "bridge") "arity")) (EApp (EVar "clausePairs") (EFieldAccess (EVar "bridge") "clauses"))) (ELit (LString ""))) (EFieldAccess (EVar "bridge") "site"))) (DoExpr (EApp (EApp (EVar "emitVmBridgeValue") (EVar "e")) (EVar "word"))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "endDefine") (EVar "e")) (EVar "scope")))))
