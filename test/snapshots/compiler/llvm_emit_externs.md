# META
source_lines=105
stages=DESUGAR,MARK
# SOURCE
-- How an extern's name is answered: its lowering family in the runtime catalog, its
-- arity, and its signature when a program declared it.

import backend.core_validate.{unrefusedExternMessage}
import backend.emit_target.{Backend(..)}
import backend.extern_catalog.{LlvmFamily(..), llvmFamily, isLlvmExternFamily}
import backend.llvm_emit_boxes.{untagInt, unboxFloat}
import backend.llvm_emit_state.{GapMode(..), Emit}
import backend.llvm_emit_text.{runtimeName}
import backend.llvm_emit_types.{LTy(..)}
import backend.native_call_plan.{NativeArgument(..)}
import backend.trmc_analysis.{lengthS}
import frontend.ast.{hostSymbol}
import support.ordmap.{omLookup}
import types.extern_source.{ExternBindingKind(..)}

-- The fallthrough for a runtime extern llvm does not lower.  The extern check
-- (`unprovidedExterns`) has already refused it in strict mode and
-- recorded it in record mode, so record mode adds no second event, and strict
-- mode reaching here means the two disagree about which references are free.
export
unprovidedExtern : Emit -> String -> (String, LTy)
unprovidedExtern e name = match e.gapMode
  Record => ("0", LTInt)
  Strict => panic (unrefusedExternMessage LlvmBackend name)

export
plannedArgument : Emit -> (NativeArgument, String) -> (String, String)
plannedArgument _ (PassWord | StringList | CharArray | IntArray, value) =
  ("i64", value)
plannedArgument e (UntagInt | UntagChar | UntagBool, value) =
  ("i64", untagInt e value)
plannedArgument e (UnboxFloat, value) = ("double", unboxFloat e value)
plannedArgument _ (IgnoreSite, _) =
  panic "llvm: site tokens require abort lowering"

-- Is `name` a runtime extern lowered through `externEmitter`?  Drives both the
-- saturated CApp head path (emitExternApplied) and the value-position eta-wrap
-- (emitVar → emitExternEtaClosure).
export
isAnyExtern : Emit -> String -> Bool
isAnyExtern e name = match llvmFamily (runtimeName e name)
  Some f => isLlvmExternFamily f
  None => False

export
isRefCellName : Emit -> String -> Bool
isRefCellName e name = match llvmFamily (runtimeName e name)
  Some LlvmRefCell => True
  _ => False

export
isConstantName : Emit -> String -> Bool
isConstantName e name = match llvmFamily (runtimeName e name)
  Some LlvmConstant => True
  _ => False

export
notAnExternFamily : String -> String
notAnExternFamily fname =
  "internal error: emitExternApplied reached '\{fname}', which has no llvm extern family (callers guard isAnyExtern)"

-- A program's own `extern` names a C symbol, called by that name and marshalled by
-- its declared signature (compiler/FFI-ABI.md §2).  A runtime extern is a name whose
-- lowering `backend.extern_catalog` picks.  `externFacts` says which of the two a
-- name is (`bindingKind`), so a foreign one spelled like a runtime extern is still
-- foreign.

-- the declared (param type-head names, return type-head name) of a USER extern,
-- or None when `name` is not one.
export
ffiSigOf : Emit -> String -> Option (List String, String)
ffiSigOf e name = match omLookup name e.externFacts
  Some fact if fact.bindingKind == ForeignBinding
    && isSome (hostSymbol "c" fact.hostBindings) =>
    map (shape => (shape.parameterHeads, shape.resultHead)) fact.callableShape
  _ => None

-- the C symbol a user extern links to: its `bind c` symbol, else its own name.
export
ffiSymOf : Emit -> String -> String
ffiSymOf e name = match omLookup name e.externFacts
  Some fact => optionOr name (hostSymbol "c" fact.hostBindings)
  None => name

export
isFfiExtern : Emit -> String -> Bool
isFfiExtern e name = isSome (ffiSigOf e name)

-- declared arity = the arrow count of the declared signature (`Unit` params
-- included: they are real Medaka arguments, they just marshal to nothing).
export
ffiExternArity : Emit -> String -> Int
ffiExternArity e name = match ffiSigOf e name
  Some (ptys, _) => lengthS ptys
  None => 0

-- Grant parameters are already present in Core; eta wrappers forward them once.
export
externArity : Emit -> String -> Int
externArity e name = match omLookup name e.externFacts
  Some fact => match fact.callableShape
    Some shape => shape.loweredCoreArity
    None => panic ("internal error: missing-extern-abi: " ++ name)
  None => panic ("internal error: missing-extern-requirement: " ++ name)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "core_validate") ((mem "unrefusedExternMessage" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "LlvmFamily" true) (mem "llvmFamily" false) (mem "isLlvmExternFamily" false))))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "untagInt" false) (mem "unboxFloat" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "GapMode" true) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "runtimeName" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseGroup ("backend" "native_call_plan") ((mem "NativeArgument" true))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "hostSymbol" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseGroup ("types" "extern_source") ((mem "ExternBindingKind" true))))
(DTypeSig true "unprovidedExtern" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "unprovidedExtern" ((PVar "e") (PVar "name")) (EMatch (EFieldAccess (EVar "e") "gapMode") (arm (PCon "Record") () (ETuple (ELit (LString "0")) (EVar "LTInt"))) (arm (PCon "Strict") () (EApp (EVar "panic") (EApp (EApp (EVar "unrefusedExternMessage") (EVar "LlvmBackend")) (EVar "name"))))))
(DTypeSig true "plannedArgument" (TyFun (TyCon "Emit") (TyFun (TyTuple (TyCon "NativeArgument") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "plannedArgument" (PWild (PTuple (POr (PCon "PassWord") (PCon "StringList") (PCon "CharArray") (PCon "IntArray")) (PVar "value"))) (ETuple (ELit (LString "i64")) (EVar "value")))
(DFunDef false "plannedArgument" ((PVar "e") (PTuple (POr (PCon "UntagInt") (PCon "UntagChar") (PCon "UntagBool")) (PVar "value"))) (ETuple (ELit (LString "i64")) (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "value"))))
(DFunDef false "plannedArgument" ((PVar "e") (PTuple (PCon "UnboxFloat") (PVar "value"))) (ETuple (ELit (LString "double")) (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "value"))))
(DFunDef false "plannedArgument" (PWild (PTuple (PCon "IgnoreSite") PWild)) (EApp (EVar "panic") (ELit (LString "llvm: site tokens require abort lowering"))))
(DTypeSig true "isAnyExtern" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isAnyExtern" ((PVar "e") (PVar "name")) (EMatch (EApp (EVar "llvmFamily") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "name"))) (arm (PCon "Some" (PVar "f")) () (EApp (EVar "isLlvmExternFamily") (EVar "f"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "isRefCellName" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isRefCellName" ((PVar "e") (PVar "name")) (EMatch (EApp (EVar "llvmFamily") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "name"))) (arm (PCon "Some" (PCon "LlvmRefCell")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "isConstantName" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isConstantName" ((PVar "e") (PVar "name")) (EMatch (EApp (EVar "llvmFamily") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "name"))) (arm (PCon "Some" (PCon "LlvmConstant")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "notAnExternFamily" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "notAnExternFamily" ((PVar "fname")) (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: emitExternApplied reached '")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "', which has no llvm extern family (callers guard isAnyExtern)"))))
(DTypeSig true "ffiSigOf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "ffiSigOf" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "e") "externFacts")) (arm (PCon "Some" (PVar "fact")) ((GBool (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "fact") "bindingKind") (EVar "ForeignBinding")) (EApp (EVar "isSome") (EApp (EApp (EVar "hostSymbol") (ELit (LString "c"))) (EFieldAccess (EVar "fact") "hostBindings")))))) (EApp (EApp (EVar "map") (ELam ((PVar "shape")) (ETuple (EFieldAccess (EVar "shape") "parameterHeads") (EFieldAccess (EVar "shape") "resultHead")))) (EFieldAccess (EVar "fact") "callableShape"))) (arm PWild () (EVar "None"))))
(DTypeSig true "ffiSymOf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ffiSymOf" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "e") "externFacts")) (arm (PCon "Some" (PVar "fact")) () (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "hostSymbol") (ELit (LString "c"))) (EFieldAccess (EVar "fact") "hostBindings")))) (arm (PCon "None") () (EVar "name"))))
(DTypeSig true "isFfiExtern" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isFfiExtern" ((PVar "e") (PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "ffiSigOf") (EVar "e")) (EVar "name"))))
(DTypeSig true "ffiExternArity" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "ffiExternArity" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "ffiSigOf") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PTuple (PVar "ptys") PWild)) () (EApp (EVar "lengthS") (EVar "ptys"))) (arm (PCon "None") () (ELit (LInt 0)))))
(DTypeSig true "externArity" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "externArity" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "e") "externFacts")) (arm (PCon "Some" (PVar "fact")) () (EMatch (EFieldAccess (EVar "fact") "callableShape") (arm (PCon "Some" (PVar "shape")) () (EFieldAccess (EVar "shape") "loweredCoreArity")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "internal error: missing-extern-abi: ")) (EVar "name")))))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "internal error: missing-extern-requirement: ")) (EVar "name"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "core_validate") ((mem "unrefusedExternMessage" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "LlvmFamily" true) (mem "llvmFamily" false) (mem "isLlvmExternFamily" false))))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "untagInt" false) (mem "unboxFloat" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "GapMode" true) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "runtimeName" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseGroup ("backend" "native_call_plan") ((mem "NativeArgument" true))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "hostSymbol" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseGroup ("types" "extern_source") ((mem "ExternBindingKind" true))))
(DTypeSig true "unprovidedExtern" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "unprovidedExtern" ((PVar "e") (PVar "name")) (EMatch (EFieldAccess (EVar "e") "gapMode") (arm (PCon "Record") () (ETuple (ELit (LString "0")) (EVar "LTInt"))) (arm (PCon "Strict") () (EApp (EVar "panic") (EApp (EApp (EVar "unrefusedExternMessage") (EVar "LlvmBackend")) (EVar "name"))))))
(DTypeSig true "plannedArgument" (TyFun (TyCon "Emit") (TyFun (TyTuple (TyCon "NativeArgument") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "plannedArgument" (PWild (PTuple (POr (PCon "PassWord") (PCon "StringList") (PCon "CharArray") (PCon "IntArray")) (PVar "value"))) (ETuple (ELit (LString "i64")) (EVar "value")))
(DFunDef false "plannedArgument" ((PVar "e") (PTuple (POr (PCon "UntagInt") (PCon "UntagChar") (PCon "UntagBool")) (PVar "value"))) (ETuple (ELit (LString "i64")) (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "value"))))
(DFunDef false "plannedArgument" ((PVar "e") (PTuple (PCon "UnboxFloat") (PVar "value"))) (ETuple (ELit (LString "double")) (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "value"))))
(DFunDef false "plannedArgument" (PWild (PTuple (PCon "IgnoreSite") PWild)) (EApp (EVar "panic") (ELit (LString "llvm: site tokens require abort lowering"))))
(DTypeSig true "isAnyExtern" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isAnyExtern" ((PVar "e") (PVar "name")) (EMatch (EApp (EVar "llvmFamily") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "name"))) (arm (PCon "Some" (PVar "f")) () (EApp (EVar "isLlvmExternFamily") (EVar "f"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "isRefCellName" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isRefCellName" ((PVar "e") (PVar "name")) (EMatch (EApp (EVar "llvmFamily") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "name"))) (arm (PCon "Some" (PCon "LlvmRefCell")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "isConstantName" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isConstantName" ((PVar "e") (PVar "name")) (EMatch (EApp (EVar "llvmFamily") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "name"))) (arm (PCon "Some" (PCon "LlvmConstant")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "notAnExternFamily" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "notAnExternFamily" ((PVar "fname")) (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: emitExternApplied reached '")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "', which has no llvm extern family (callers guard isAnyExtern)"))))
(DTypeSig true "ffiSigOf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "ffiSigOf" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "e") "externFacts")) (arm (PCon "Some" (PVar "fact")) ((GBool (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "fact") "bindingKind") (EVar "ForeignBinding")) (EApp (EVar "isSome") (EApp (EApp (EVar "hostSymbol") (ELit (LString "c"))) (EFieldAccess (EVar "fact") "hostBindings")))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "shape")) (ETuple (EFieldAccess (EVar "shape") "parameterHeads") (EFieldAccess (EVar "shape") "resultHead")))) (EFieldAccess (EVar "fact") "callableShape"))) (arm PWild () (EVar "None"))))
(DTypeSig true "ffiSymOf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ffiSymOf" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "e") "externFacts")) (arm (PCon "Some" (PVar "fact")) () (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "hostSymbol") (ELit (LString "c"))) (EFieldAccess (EVar "fact") "hostBindings")))) (arm (PCon "None") () (EVar "name"))))
(DTypeSig true "isFfiExtern" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isFfiExtern" ((PVar "e") (PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "ffiSigOf") (EVar "e")) (EVar "name"))))
(DTypeSig true "ffiExternArity" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "ffiExternArity" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "ffiSigOf") (EVar "e")) (EVar "name")) (arm (PCon "Some" (PTuple (PVar "ptys") PWild)) () (EApp (EVar "lengthS") (EVar "ptys"))) (arm (PCon "None") () (ELit (LInt 0)))))
(DTypeSig true "externArity" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "externArity" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "e") "externFacts")) (arm (PCon "Some" (PVar "fact")) () (EMatch (EFieldAccess (EVar "fact") "callableShape") (arm (PCon "Some" (PVar "shape")) () (EFieldAccess (EVar "shape") "loweredCoreArity")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "internal error: missing-extern-abi: ")) (EVar "name")))))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "internal error: missing-extern-requirement: ")) (EVar "name"))))))
