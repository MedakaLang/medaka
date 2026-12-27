# META
source_lines=119
stages=DESUGAR,MARK
# SOURCE
import backend.native_call_plan.{
  NativeCall, NativeArgument(..), NativeResult(..), inertCalls, nativeCalls
}
import backend.extern_catalog.{totalCalls}
import list.{zip}
import map as M
import string.{join}

cArgumentType : NativeArgument -> String
cArgumentType UnboxFloat = "double"
cArgumentType _ = "long long"

cResultType : NativeResult -> String
cResultType BoxFloat = "double"
cResultType (ReturnUnit | ReturnNever) = "void"
cResultType _ = "long long"

argumentCheck : Int -> NativeArgument -> String -> String
argumentCheck index UnboxFloat _ =
  "  double arg_\{display index};\n  if (!mdk_vm_native_float(args[\{display index}], &arg_\{display index})) return 0;\n"
argumentCheck index StringList _ =
  "  if (!mdk_vm_native_list(args[\{display index}], 1)) return 0;\n"
argumentCheck index CharArray _ =
  "  if (!mdk_vm_native_array(args[\{display index}], 1)) return 0;\n"
argumentCheck index IntArray _ =
  "  if (!mdk_vm_native_array(args[\{display index}], 0)) return 0;\n"
argumentCheck index _ head =
  "  if (!mdk_vm_native_word(args[\{display index}], \"\{head}\")) return 0;\n"

argumentValue : (NativeArgument, Int) -> String
argumentValue (PassWord | StringList | CharArray | IntArray, index) =
  "args[\{display index}]"
argumentValue (UntagInt | UntagChar | UntagBool, index) =
  "((args[\{display index}] - 1) / 2)"
argumentValue (UnboxFloat, index) = "arg_\{display index}"
argumentValue (IgnoreSite, _) = ""

renderCall : NativeCall -> String
renderCall call =
  let n = length call.arguments
  let params =
    join ", " (map cArgumentType (filter (/= IgnoreSite) call.arguments))
  let checks =
    stringConcat
      (map
        ((index, (argument, head)) => argumentCheck index argument head)
        (zip [0..n] (zip call.arguments call.argumentHeads)))
  let values =
    join
      ", "
      (map
        argumentValue
        (filter
          ((argument, _) => argument /= IgnoreSite)
          (zip call.arguments [0..n])))
  let located = call.key == "panicAt" || call.key == "indexErrorAtSite"
  let invoke =
    if call.key == "panicAt" then
      "mdk_panic_source(\{values}, source)"
    else if call.key == "indexErrorAtSite" then
      "mdk_oob_at_source(\{values}, source)"
    else
      "\{call.symbol}(\{values})"
  -- A span the runtime does not check itself must return adapter failure before
  -- the call reads outside its cell.
  let bounds =
    if call.key == "args" then
      "  if (!mdk_args_scope_active()) return 0;\n"
    else if call.key == "arrayBlit" then
      "  if (!mdk_vm_native_blit(args)) return 0;\n"
    else if call.key == "byteBlockGetUnsafe" then
      "  if (!mdk_vm_native_byteblock_span(args[1], args[0], 3)) return 0;\n"
    else if call.key == "byteBlockSetUnsafe" then
      "  if (!mdk_vm_native_byteblock_span(args[2], args[0], 3)) return 0;\n"
    else if call.key == "byteBlockCopyUnsafe" then
      "  if (!mdk_vm_native_byteblock_span(args[1], 1, args[0])) return 0;\n"
    else if call.key == "byteBlockBlit" then
      "  if (!mdk_vm_native_byteblock_span(args[0], args[1], args[4]) || !mdk_vm_native_byteblock_span(args[2], args[3], args[4])) return 0;\n"
    else if call.key == "processSubmitRaw" || call.key == "processStartRaw" then
      "  if (!mdk_vm_native_pairs(args[3])) return 0;\n"
    else
      ""
  -- An inert adapter checks its arguments and never calls the runtime.
  let body = match call.result
    ReturnWord => "  *result = \{invoke};\n  return 1;\n"
    ReturnUnit =>
      if elem call.key inertCalls then
        "  *result = 1;\n  return 1;\n"
      else
        "  \{invoke};\n  *result = 1;\n  return 1;\n"
    ReturnNever => "  (void)result;\n  \{invoke};\n"
    TagInt =>
      "  return mdk_vm_native_tag(\{invoke}, \"\{call.shape.resultHead}\", result);\n"
    WrapInt =>
      "  *result = (mdk_vm_word)((uint64_t)\{invoke} * UINT64_C(2) + UINT64_C(1));\n  return 1;\n"
    BoxFloat => "  return mdk_vm_native_box(\{invoke}, result);\n"
  let sourceUnused = if located then "" else "  (void)source;\n"
  let noReturn = if call.result == ReturnNever then "_Noreturn " else ""
  "extern \{noReturn}\{cResultType call.result} \{call.symbol}(\{params});\nstatic int call_\{call.key}(const mdk_vm_word *args, mdk_vm_word *result, const struct mdk_source_location *source) {\n\{sourceUnused}\{checks}\{bounds}\{body}}\n\n"

renderRow : NativeCall -> String
renderRow call =
  let located =
    if call.key == "panicAt" || call.key == "indexErrorAtSite" then 1 else 0
  let total = if elem call.key totalCalls then 1 else 0
  "  {\"\{call.key}\", \{display (length call.arguments)}, call_\{call.key}, \{display located}, \{display total}},\n"

export
renderExternTable : Unit -> Result String String
renderExternTable _ = match nativeCalls ()
  Err fault => Err (display fault)
  Ok calls =>
    let ordered =
      map
        snd
        (M.entries
          (M.fromList (map (call => ((call : NativeCall).key, call)) calls)))
    Ok
      "/* Generated by compiler/entries/bc_extern_gen_main.mdk. */\n\n\{stringConcat (map renderCall ordered)}static const mdk_vm_extern externs[] = {\n\{stringConcat (map renderRow ordered)}};\n"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "native_call_plan") ((mem "NativeCall" false) (mem "NativeArgument" true) (mem "NativeResult" true) (mem "inertCalls" false) (mem "nativeCalls" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "totalCalls" false))))
(DUse false (UseGroup ("list") ((mem "zip" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DTypeSig false "cArgumentType" (TyFun (TyCon "NativeArgument") (TyCon "String")))
(DFunDef false "cArgumentType" ((PCon "UnboxFloat")) (ELit (LString "double")))
(DFunDef false "cArgumentType" (PWild) (ELit (LString "long long")))
(DTypeSig false "cResultType" (TyFun (TyCon "NativeResult") (TyCon "String")))
(DFunDef false "cResultType" ((PCon "BoxFloat")) (ELit (LString "double")))
(DFunDef false "cResultType" ((POr (PCon "ReturnUnit") (PCon "ReturnNever"))) (ELit (LString "void")))
(DFunDef false "cResultType" (PWild) (ELit (LString "long long")))
(DTypeSig false "argumentCheck" (TyFun (TyCon "Int") (TyFun (TyCon "NativeArgument") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "argumentCheck" ((PVar "index") (PCon "UnboxFloat") PWild) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  double arg_")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "index")))) (ELit (LString ";\n  if (!mdk_vm_native_float(args["))) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "index")))) (ELit (LString "], &arg_"))) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "index")))) (ELit (LString ")) return 0;\n"))))
(DFunDef false "argumentCheck" ((PVar "index") (PCon "StringList") PWild) (EBinOp "++" (EBinOp "++" (ELit (LString "  if (!mdk_vm_native_list(args[")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "index")))) (ELit (LString "], 1)) return 0;\n"))))
(DFunDef false "argumentCheck" ((PVar "index") (PCon "CharArray") PWild) (EBinOp "++" (EBinOp "++" (ELit (LString "  if (!mdk_vm_native_array(args[")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "index")))) (ELit (LString "], 1)) return 0;\n"))))
(DFunDef false "argumentCheck" ((PVar "index") (PCon "IntArray") PWild) (EBinOp "++" (EBinOp "++" (ELit (LString "  if (!mdk_vm_native_array(args[")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "index")))) (ELit (LString "], 0)) return 0;\n"))))
(DFunDef false "argumentCheck" ((PVar "index") PWild (PVar "head")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  if (!mdk_vm_native_word(args[")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "index")))) (ELit (LString "], \""))) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "\")) return 0;\n"))))
(DTypeSig false "argumentValue" (TyFun (TyTuple (TyCon "NativeArgument") (TyCon "Int")) (TyCon "String")))
(DFunDef false "argumentValue" ((PTuple (POr (PCon "PassWord") (PCon "StringList") (PCon "CharArray") (PCon "IntArray")) (PVar "index"))) (EBinOp "++" (EBinOp "++" (ELit (LString "args[")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "index")))) (ELit (LString "]"))))
(DFunDef false "argumentValue" ((PTuple (POr (PCon "UntagInt") (PCon "UntagChar") (PCon "UntagBool")) (PVar "index"))) (EBinOp "++" (EBinOp "++" (ELit (LString "((args[")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "index")))) (ELit (LString "] - 1) / 2)"))))
(DFunDef false "argumentValue" ((PTuple (PCon "UnboxFloat") (PVar "index"))) (EBinOp "++" (EBinOp "++" (ELit (LString "arg_")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "index")))) (ELit (LString ""))))
(DFunDef false "argumentValue" ((PTuple (PCon "IgnoreSite") PWild)) (ELit (LString "")))
(DTypeSig false "renderCall" (TyFun (TyCon "NativeCall") (TyCon "String")))
(DFunDef false "renderCall" ((PVar "call")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "length") (EFieldAccess (EVar "call") "arguments"))) (DoLet false false (PVar "params") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "cArgumentType")) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "IgnoreSite")))) (EFieldAccess (EVar "call") "arguments"))))) (DoLet false false (PVar "checks") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "index") (PTuple (PVar "argument") (PVar "head")))) (EApp (EApp (EApp (EVar "argumentCheck") (EVar "index")) (EVar "argument")) (EVar "head")))) (EApp (EApp (EVar "zip") (ERangeList (ELit (LInt 0)) (EVar "n") false)) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "call") "arguments")) (EFieldAccess (EVar "call") "argumentHeads")))))) (DoLet false false (PVar "values") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "argumentValue")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "argument") PWild)) (EBinOp "/=" (EVar "argument") (EVar "IgnoreSite")))) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "call") "arguments")) (ERangeList (ELit (LInt 0)) (EVar "n") false)))))) (DoLet false false (PVar "located") (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "panicAt"))) (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "indexErrorAtSite"))))) (DoLet false false (PVar "invoke") (EIf (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "panicAt"))) (EBinOp "++" (EBinOp "++" (ELit (LString "mdk_panic_source(")) (EApp (EVar "$core.display") (EVar "values"))) (ELit (LString ", source)"))) (EIf (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "indexErrorAtSite"))) (EBinOp "++" (EBinOp "++" (ELit (LString "mdk_oob_at_source(")) (EApp (EVar "$core.display") (EVar "values"))) (ELit (LString ", source)"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "call") "symbol"))) (ELit (LString "("))) (EApp (EVar "$core.display") (EVar "values"))) (ELit (LString ")")))))) (DoLet false false (PVar "bounds") (EIf (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "args"))) (ELit (LString "  if (!mdk_args_scope_active()) return 0;\n")) (EIf (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "arrayBlit"))) (ELit (LString "  if (!mdk_vm_native_blit(args)) return 0;\n")) (EIf (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "byteBlockGetUnsafe"))) (ELit (LString "  if (!mdk_vm_native_byteblock_span(args[1], args[0], 3)) return 0;\n")) (EIf (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "byteBlockSetUnsafe"))) (ELit (LString "  if (!mdk_vm_native_byteblock_span(args[2], args[0], 3)) return 0;\n")) (EIf (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "byteBlockCopyUnsafe"))) (ELit (LString "  if (!mdk_vm_native_byteblock_span(args[1], 1, args[0])) return 0;\n")) (EIf (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "byteBlockBlit"))) (ELit (LString "  if (!mdk_vm_native_byteblock_span(args[0], args[1], args[4]) || !mdk_vm_native_byteblock_span(args[2], args[3], args[4])) return 0;\n")) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "processSubmitRaw"))) (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "processStartRaw")))) (ELit (LString "  if (!mdk_vm_native_pairs(args[3])) return 0;\n")) (ELit (LString "")))))))))) (DoLet false false (PVar "body") (EMatch (EFieldAccess (EVar "call") "result") (arm (PCon "ReturnWord") () (EBinOp "++" (EBinOp "++" (ELit (LString "  *result = ")) (EApp (EVar "$core.display") (EVar "invoke"))) (ELit (LString ";\n  return 1;\n")))) (arm (PCon "ReturnUnit") () (EIf (EApp (EApp (EVar "elem") (EFieldAccess (EVar "call") "key")) (EVar "inertCalls")) (ELit (LString "  *result = 1;\n  return 1;\n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "invoke"))) (ELit (LString ";\n  *result = 1;\n  return 1;\n"))))) (arm (PCon "ReturnNever") () (EBinOp "++" (EBinOp "++" (ELit (LString "  (void)result;\n  ")) (EApp (EVar "$core.display") (EVar "invoke"))) (ELit (LString ";\n")))) (arm (PCon "TagInt") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  return mdk_vm_native_tag(")) (EApp (EVar "$core.display") (EVar "invoke"))) (ELit (LString ", \""))) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "call") "shape") "resultHead"))) (ELit (LString "\", result);\n")))) (arm (PCon "WrapInt") () (EBinOp "++" (EBinOp "++" (ELit (LString "  *result = (mdk_vm_word)((uint64_t)")) (EApp (EVar "$core.display") (EVar "invoke"))) (ELit (LString " * UINT64_C(2) + UINT64_C(1));\n  return 1;\n")))) (arm (PCon "BoxFloat") () (EBinOp "++" (EBinOp "++" (ELit (LString "  return mdk_vm_native_box(")) (EApp (EVar "$core.display") (EVar "invoke"))) (ELit (LString ", result);\n")))))) (DoLet false false (PVar "sourceUnused") (EIf (EVar "located") (ELit (LString "")) (ELit (LString "  (void)source;\n")))) (DoLet false false (PVar "noReturn") (EIf (EBinOp "==" (EFieldAccess (EVar "call") "result") (EVar "ReturnNever")) (ELit (LString "_Noreturn ")) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "extern ")) (EApp (EVar "$core.display") (EVar "noReturn"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "cResultType") (EFieldAccess (EVar "call") "result")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "call") "symbol"))) (ELit (LString "("))) (EApp (EVar "$core.display") (EVar "params"))) (ELit (LString ");\nstatic int call_"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "call") "key"))) (ELit (LString "(const mdk_vm_word *args, mdk_vm_word *result, const struct mdk_source_location *source) {\n"))) (EApp (EVar "$core.display") (EVar "sourceUnused"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "checks"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "bounds"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString "}\n\n"))))))
(DTypeSig false "renderRow" (TyFun (TyCon "NativeCall") (TyCon "String")))
(DFunDef false "renderRow" ((PVar "call")) (EBlock (DoLet false false (PVar "located") (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "panicAt"))) (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "indexErrorAtSite")))) (ELit (LInt 1)) (ELit (LInt 0)))) (DoLet false false (PVar "total") (EIf (EApp (EApp (EVar "elem") (EFieldAccess (EVar "call") "key")) (EVar "totalCalls")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  {\"")) (EApp (EVar "$core.display") (EFieldAccess (EVar "call") "key"))) (ELit (LString "\", "))) (EApp (EVar "$core.display") (EApp (EVar "display") (EApp (EVar "length") (EFieldAccess (EVar "call") "arguments"))))) (ELit (LString ", call_"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "call") "key"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "located")))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "total")))) (ELit (LString "},\n"))))))
(DTypeSig true "renderExternTable" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "renderExternTable" (PWild) (EMatch (EApp (EVar "nativeCalls") (ELit LUnit)) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EVar "display") (EVar "fault")))) (arm (PCon "Ok" (PVar "calls")) () (EBlock (DoLet false false (PVar "ordered") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "M.entries") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "call")) (ETuple (EFieldAccess (EAnnot (EVar "call") (TyCon "NativeCall")) "key") (EVar "call")))) (EVar "calls")))))) (DoExpr (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "/* Generated by compiler/entries/bc_extern_gen_main.mdk. */\n\n")) (EApp (EVar "$core.display") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EVar "renderCall")) (EVar "ordered"))))) (ELit (LString "static const mdk_vm_extern externs[] = {\n"))) (EApp (EVar "$core.display") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EVar "renderRow")) (EVar "ordered"))))) (ELit (LString "};\n")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "native_call_plan") ((mem "NativeCall" false) (mem "NativeArgument" true) (mem "NativeResult" true) (mem "inertCalls" false) (mem "nativeCalls" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "totalCalls" false))))
(DUse false (UseGroup ("list") ((mem "zip" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DTypeSig false "cArgumentType" (TyFun (TyCon "NativeArgument") (TyCon "String")))
(DFunDef false "cArgumentType" ((PCon "UnboxFloat")) (ELit (LString "double")))
(DFunDef false "cArgumentType" (PWild) (ELit (LString "long long")))
(DTypeSig false "cResultType" (TyFun (TyCon "NativeResult") (TyCon "String")))
(DFunDef false "cResultType" ((PCon "BoxFloat")) (ELit (LString "double")))
(DFunDef false "cResultType" ((POr (PCon "ReturnUnit") (PCon "ReturnNever"))) (ELit (LString "void")))
(DFunDef false "cResultType" (PWild) (ELit (LString "long long")))
(DTypeSig false "argumentCheck" (TyFun (TyCon "Int") (TyFun (TyCon "NativeArgument") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "argumentCheck" ((PVar "index") (PCon "UnboxFloat") PWild) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  double arg_")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EMethodRef "index")))) (ELit (LString ";\n  if (!mdk_vm_native_float(args["))) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EMethodRef "index")))) (ELit (LString "], &arg_"))) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EMethodRef "index")))) (ELit (LString ")) return 0;\n"))))
(DFunDef false "argumentCheck" ((PVar "index") (PCon "StringList") PWild) (EBinOp "++" (EBinOp "++" (ELit (LString "  if (!mdk_vm_native_list(args[")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EMethodRef "index")))) (ELit (LString "], 1)) return 0;\n"))))
(DFunDef false "argumentCheck" ((PVar "index") (PCon "CharArray") PWild) (EBinOp "++" (EBinOp "++" (ELit (LString "  if (!mdk_vm_native_array(args[")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EMethodRef "index")))) (ELit (LString "], 1)) return 0;\n"))))
(DFunDef false "argumentCheck" ((PVar "index") (PCon "IntArray") PWild) (EBinOp "++" (EBinOp "++" (ELit (LString "  if (!mdk_vm_native_array(args[")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EMethodRef "index")))) (ELit (LString "], 0)) return 0;\n"))))
(DFunDef false "argumentCheck" ((PVar "index") PWild (PVar "head")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  if (!mdk_vm_native_word(args[")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EMethodRef "index")))) (ELit (LString "], \""))) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "\")) return 0;\n"))))
(DTypeSig false "argumentValue" (TyFun (TyTuple (TyCon "NativeArgument") (TyCon "Int")) (TyCon "String")))
(DFunDef false "argumentValue" ((PTuple (POr (PCon "PassWord") (PCon "StringList") (PCon "CharArray") (PCon "IntArray")) (PVar "index"))) (EBinOp "++" (EBinOp "++" (ELit (LString "args[")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EMethodRef "index")))) (ELit (LString "]"))))
(DFunDef false "argumentValue" ((PTuple (POr (PCon "UntagInt") (PCon "UntagChar") (PCon "UntagBool")) (PVar "index"))) (EBinOp "++" (EBinOp "++" (ELit (LString "((args[")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EMethodRef "index")))) (ELit (LString "] - 1) / 2)"))))
(DFunDef false "argumentValue" ((PTuple (PCon "UnboxFloat") (PVar "index"))) (EBinOp "++" (EBinOp "++" (ELit (LString "arg_")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EMethodRef "index")))) (ELit (LString ""))))
(DFunDef false "argumentValue" ((PTuple (PCon "IgnoreSite") PWild)) (ELit (LString "")))
(DTypeSig false "renderCall" (TyFun (TyCon "NativeCall") (TyCon "String")))
(DFunDef false "renderCall" ((PVar "call")) (EBlock (DoLet false false (PVar "n") (EApp (EMethodRef "length") (EFieldAccess (EVar "call") "arguments"))) (DoLet false false (PVar "params") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "cArgumentType")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "IgnoreSite")))) (EFieldAccess (EVar "call") "arguments"))))) (DoLet false false (PVar "checks") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "index") (PTuple (PVar "argument") (PVar "head")))) (EApp (EApp (EApp (EVar "argumentCheck") (EMethodRef "index")) (EVar "argument")) (EVar "head")))) (EApp (EApp (EVar "zip") (ERangeList (ELit (LInt 0)) (EVar "n") false)) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "call") "arguments")) (EFieldAccess (EVar "call") "argumentHeads")))))) (DoLet false false (PVar "values") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "argumentValue")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "argument") PWild)) (EBinOp "/=" (EVar "argument") (EVar "IgnoreSite")))) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "call") "arguments")) (ERangeList (ELit (LInt 0)) (EVar "n") false)))))) (DoLet false false (PVar "located") (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "panicAt"))) (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "indexErrorAtSite"))))) (DoLet false false (PVar "invoke") (EIf (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "panicAt"))) (EBinOp "++" (EBinOp "++" (ELit (LString "mdk_panic_source(")) (EApp (EVar "$core.display") (EVar "values"))) (ELit (LString ", source)"))) (EIf (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "indexErrorAtSite"))) (EBinOp "++" (EBinOp "++" (ELit (LString "mdk_oob_at_source(")) (EApp (EVar "$core.display") (EVar "values"))) (ELit (LString ", source)"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "call") "symbol"))) (ELit (LString "("))) (EApp (EVar "$core.display") (EVar "values"))) (ELit (LString ")")))))) (DoLet false false (PVar "bounds") (EIf (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "args"))) (ELit (LString "  if (!mdk_args_scope_active()) return 0;\n")) (EIf (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "arrayBlit"))) (ELit (LString "  if (!mdk_vm_native_blit(args)) return 0;\n")) (EIf (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "byteBlockGetUnsafe"))) (ELit (LString "  if (!mdk_vm_native_byteblock_span(args[1], args[0], 3)) return 0;\n")) (EIf (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "byteBlockSetUnsafe"))) (ELit (LString "  if (!mdk_vm_native_byteblock_span(args[2], args[0], 3)) return 0;\n")) (EIf (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "byteBlockCopyUnsafe"))) (ELit (LString "  if (!mdk_vm_native_byteblock_span(args[1], 1, args[0])) return 0;\n")) (EIf (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "byteBlockBlit"))) (ELit (LString "  if (!mdk_vm_native_byteblock_span(args[0], args[1], args[4]) || !mdk_vm_native_byteblock_span(args[2], args[3], args[4])) return 0;\n")) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "processSubmitRaw"))) (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "processStartRaw")))) (ELit (LString "  if (!mdk_vm_native_pairs(args[3])) return 0;\n")) (ELit (LString "")))))))))) (DoLet false false (PVar "body") (EMatch (EFieldAccess (EVar "call") "result") (arm (PCon "ReturnWord") () (EBinOp "++" (EBinOp "++" (ELit (LString "  *result = ")) (EApp (EVar "$core.display") (EVar "invoke"))) (ELit (LString ";\n  return 1;\n")))) (arm (PCon "ReturnUnit") () (EIf (EApp (EApp (EDictApp "elem") (EFieldAccess (EVar "call") "key")) (EVar "inertCalls")) (ELit (LString "  *result = 1;\n  return 1;\n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "invoke"))) (ELit (LString ";\n  *result = 1;\n  return 1;\n"))))) (arm (PCon "ReturnNever") () (EBinOp "++" (EBinOp "++" (ELit (LString "  (void)result;\n  ")) (EApp (EVar "$core.display") (EVar "invoke"))) (ELit (LString ";\n")))) (arm (PCon "TagInt") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  return mdk_vm_native_tag(")) (EApp (EVar "$core.display") (EVar "invoke"))) (ELit (LString ", \""))) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "call") "shape") "resultHead"))) (ELit (LString "\", result);\n")))) (arm (PCon "WrapInt") () (EBinOp "++" (EBinOp "++" (ELit (LString "  *result = (mdk_vm_word)((uint64_t)")) (EApp (EVar "$core.display") (EVar "invoke"))) (ELit (LString " * UINT64_C(2) + UINT64_C(1));\n  return 1;\n")))) (arm (PCon "BoxFloat") () (EBinOp "++" (EBinOp "++" (ELit (LString "  return mdk_vm_native_box(")) (EApp (EVar "$core.display") (EVar "invoke"))) (ELit (LString ", result);\n")))))) (DoLet false false (PVar "sourceUnused") (EIf (EVar "located") (ELit (LString "")) (ELit (LString "  (void)source;\n")))) (DoLet false false (PVar "noReturn") (EIf (EBinOp "==" (EFieldAccess (EVar "call") "result") (EVar "ReturnNever")) (ELit (LString "_Noreturn ")) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "extern ")) (EApp (EVar "$core.display") (EVar "noReturn"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "cResultType") (EFieldAccess (EVar "call") "result")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "call") "symbol"))) (ELit (LString "("))) (EApp (EVar "$core.display") (EVar "params"))) (ELit (LString ");\nstatic int call_"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "call") "key"))) (ELit (LString "(const mdk_vm_word *args, mdk_vm_word *result, const struct mdk_source_location *source) {\n"))) (EApp (EVar "$core.display") (EVar "sourceUnused"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "checks"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "bounds"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString "}\n\n"))))))
(DTypeSig false "renderRow" (TyFun (TyCon "NativeCall") (TyCon "String")))
(DFunDef false "renderRow" ((PVar "call")) (EBlock (DoLet false false (PVar "located") (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "panicAt"))) (EBinOp "==" (EFieldAccess (EVar "call") "key") (ELit (LString "indexErrorAtSite")))) (ELit (LInt 1)) (ELit (LInt 0)))) (DoLet false false (PVar "total") (EIf (EApp (EApp (EDictApp "elem") (EFieldAccess (EVar "call") "key")) (EVar "totalCalls")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  {\"")) (EApp (EVar "$core.display") (EFieldAccess (EVar "call") "key"))) (ELit (LString "\", "))) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EApp (EMethodRef "length") (EFieldAccess (EVar "call") "arguments"))))) (ELit (LString ", call_"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "call") "key"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "located")))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "total")))) (ELit (LString "},\n"))))))
(DTypeSig true "renderExternTable" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "renderExternTable" (PWild) (EMatch (EApp (EVar "nativeCalls") (ELit LUnit)) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EMethodRef "display") (EVar "fault")))) (arm (PCon "Ok" (PVar "calls")) () (EBlock (DoLet false false (PVar "ordered") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "M.entries") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "call")) (ETuple (EFieldAccess (EAnnot (EVar "call") (TyCon "NativeCall")) "key") (EVar "call")))) (EVar "calls")))))) (DoExpr (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "/* Generated by compiler/entries/bc_extern_gen_main.mdk. */\n\n")) (EApp (EVar "$core.display") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EVar "renderCall")) (EVar "ordered"))))) (ELit (LString "static const mdk_vm_extern externs[] = {\n"))) (EApp (EVar "$core.display") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EVar "renderRow")) (EVar "ordered"))))) (ELit (LString "};\n")))))))))
