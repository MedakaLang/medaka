# META
source_lines=102
stages=DESUGAR,MARK
# SOURCE
import backend.runtime_layout.{abiVersion}
import support.symbol_encoding.{encodeComponent}

public export data GeneratedFamily =
  | GenString
  | GenTrap
  | GenLambda
  | GenMethodValue
  | GenDictValue
  | GenNamedPap
  | GenIndirectPap
  | GenDictCell
  | GenDataCell
  | GenCtorCell
  | GenEta
  | GenCtorPap
  | GenCtorEta
  | GenExternEta
  | GenU64
  | GenI64
  | GenCString

public export data LlvmName =
  | LUserFunction String
  | LUserGlobal String
  | LModuleInit String
  | LRawWorker String
  | LFloatWorker String
  | LImplMethod String String
  | LDefaultMethod String String String
  | LSlotFunction String String
  | LSlotClosure String String
  | LSlotCall Int
  | LTailApply Int
  | LVectorTail Int
  | LVectorCall Int
  | LNativeCallBridge String
  | LVmBridge String
  | LRuntimeAbi
  | LProgramAbi
  | LProgramProfile
  | LProgramConfine
  | LProgramConfineHook
  | LPreludeAbi
  | LSuperCount String
  | LConstructor String
  | LSiteTable String
  | LGeneratedName GeneratedFamily String String Int

export
familyTag : GeneratedFamily -> String
familyTag GenString = "string"
familyTag GenTrap = "trap"
familyTag GenLambda = "lambda"
familyTag GenMethodValue = "methodvalue"
familyTag GenDictValue = "dictvalue"
familyTag GenNamedPap = "namedpap"
familyTag GenIndirectPap = "indirectpap"
familyTag GenDictCell = "dictcell"
familyTag GenDataCell = "datacell"
familyTag GenCtorCell = "ctorcell"
familyTag GenEta = "eta"
familyTag GenCtorPap = "ctorpap"
familyTag GenCtorEta = "ctoreta"
familyTag GenExternEta = "externeta"
familyTag GenU64 = "u64"
familyTag GenI64 = "i64"
familyTag GenCString = "cstring"

export
llvmName : LlvmName -> String
llvmName (LUserFunction name) = "mdk.user." ++ encodeComponent name
llvmName (LUserGlobal name) = "mdk.global." ++ encodeComponent name
llvmName (LModuleInit mid) = "mdk.init." ++ encodeComponent mid
llvmName (LRawWorker name) = "mdk.worker.raw." ++ encodeComponent name
llvmName (LFloatWorker name) = "mdk.worker.float." ++ encodeComponent name
llvmName (LImplMethod tag method) =
  "mdk.impl.\{encodeComponent tag}.\{encodeComponent method}"
llvmName (LDefaultMethod iface method key) =
  "mdk.default.\{encodeComponent iface}.\{encodeComponent method}.\{encodeComponent key}"
llvmName (LSlotFunction key method) =
  "mdk.slot.\{encodeComponent key}.\{encodeComponent method}"
llvmName (LSlotClosure key method) =
  "mdk.slotclosure.\{encodeComponent key}.\{encodeComponent method}"
llvmName (LSlotCall arity) = "mdk.slotcall." ++ intToString arity
llvmName (LTailApply arity) = "mdk.tailapply." ++ intToString arity
llvmName (LVectorTail arity) = "mdk.vectortail." ++ intToString arity
llvmName (LVectorCall arity) = "mdk.vectorcall." ++ intToString arity
llvmName (LNativeCallBridge signature) =
  "mdk.nativebridge." ++ encodeComponent signature
llvmName (LVmBridge name) = "mdk.vmbridge." ++ encodeComponent name
llvmName LRuntimeAbi = "mdk_runtime_abi_" ++ intToString abiVersion
llvmName LProgramAbi = "mdk_program_abi_" ++ intToString abiVersion
llvmName LProgramProfile = "mdk_program_profile"
llvmName LProgramConfine = "mdk_program_confine"
llvmName LProgramConfineHook = "mdk_program_confine_hook"
llvmName LPreludeAbi = "mdk.prelude.abi." ++ intToString abiVersion
llvmName (LSuperCount iface) = "mdk.supers." ++ encodeComponent iface
llvmName (LConstructor name) = "mdk.ctor." ++ encodeComponent name
llvmName (LSiteTable table) = "mdk.sites." ++ encodeComponent table
llvmName (LGeneratedName family scope subject ordinal) =
  "mdk.gen.\{familyTag family}.\{encodeComponent scope}.\{encodeComponent subject}.\{intToString ordinal}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodeComponent" false))))
(DData Public "GeneratedFamily" () ((variant "GenString" (ConPos)) (variant "GenTrap" (ConPos)) (variant "GenLambda" (ConPos)) (variant "GenMethodValue" (ConPos)) (variant "GenDictValue" (ConPos)) (variant "GenNamedPap" (ConPos)) (variant "GenIndirectPap" (ConPos)) (variant "GenDictCell" (ConPos)) (variant "GenDataCell" (ConPos)) (variant "GenCtorCell" (ConPos)) (variant "GenEta" (ConPos)) (variant "GenCtorPap" (ConPos)) (variant "GenCtorEta" (ConPos)) (variant "GenExternEta" (ConPos)) (variant "GenU64" (ConPos)) (variant "GenI64" (ConPos)) (variant "GenCString" (ConPos))) ())
(DData Public "LlvmName" () ((variant "LUserFunction" (ConPos (TyCon "String"))) (variant "LUserGlobal" (ConPos (TyCon "String"))) (variant "LModuleInit" (ConPos (TyCon "String"))) (variant "LRawWorker" (ConPos (TyCon "String"))) (variant "LFloatWorker" (ConPos (TyCon "String"))) (variant "LImplMethod" (ConPos (TyCon "String") (TyCon "String"))) (variant "LDefaultMethod" (ConPos (TyCon "String") (TyCon "String") (TyCon "String"))) (variant "LSlotFunction" (ConPos (TyCon "String") (TyCon "String"))) (variant "LSlotClosure" (ConPos (TyCon "String") (TyCon "String"))) (variant "LSlotCall" (ConPos (TyCon "Int"))) (variant "LTailApply" (ConPos (TyCon "Int"))) (variant "LVectorTail" (ConPos (TyCon "Int"))) (variant "LVectorCall" (ConPos (TyCon "Int"))) (variant "LNativeCallBridge" (ConPos (TyCon "String"))) (variant "LVmBridge" (ConPos (TyCon "String"))) (variant "LRuntimeAbi" (ConPos)) (variant "LProgramAbi" (ConPos)) (variant "LProgramProfile" (ConPos)) (variant "LProgramConfine" (ConPos)) (variant "LProgramConfineHook" (ConPos)) (variant "LPreludeAbi" (ConPos)) (variant "LSuperCount" (ConPos (TyCon "String"))) (variant "LConstructor" (ConPos (TyCon "String"))) (variant "LSiteTable" (ConPos (TyCon "String"))) (variant "LGeneratedName" (ConPos (TyCon "GeneratedFamily") (TyCon "String") (TyCon "String") (TyCon "Int")))) ())
(DTypeSig true "familyTag" (TyFun (TyCon "GeneratedFamily") (TyCon "String")))
(DFunDef false "familyTag" ((PCon "GenString")) (ELit (LString "string")))
(DFunDef false "familyTag" ((PCon "GenTrap")) (ELit (LString "trap")))
(DFunDef false "familyTag" ((PCon "GenLambda")) (ELit (LString "lambda")))
(DFunDef false "familyTag" ((PCon "GenMethodValue")) (ELit (LString "methodvalue")))
(DFunDef false "familyTag" ((PCon "GenDictValue")) (ELit (LString "dictvalue")))
(DFunDef false "familyTag" ((PCon "GenNamedPap")) (ELit (LString "namedpap")))
(DFunDef false "familyTag" ((PCon "GenIndirectPap")) (ELit (LString "indirectpap")))
(DFunDef false "familyTag" ((PCon "GenDictCell")) (ELit (LString "dictcell")))
(DFunDef false "familyTag" ((PCon "GenDataCell")) (ELit (LString "datacell")))
(DFunDef false "familyTag" ((PCon "GenCtorCell")) (ELit (LString "ctorcell")))
(DFunDef false "familyTag" ((PCon "GenEta")) (ELit (LString "eta")))
(DFunDef false "familyTag" ((PCon "GenCtorPap")) (ELit (LString "ctorpap")))
(DFunDef false "familyTag" ((PCon "GenCtorEta")) (ELit (LString "ctoreta")))
(DFunDef false "familyTag" ((PCon "GenExternEta")) (ELit (LString "externeta")))
(DFunDef false "familyTag" ((PCon "GenU64")) (ELit (LString "u64")))
(DFunDef false "familyTag" ((PCon "GenI64")) (ELit (LString "i64")))
(DFunDef false "familyTag" ((PCon "GenCString")) (ELit (LString "cstring")))
(DTypeSig true "llvmName" (TyFun (TyCon "LlvmName") (TyCon "String")))
(DFunDef false "llvmName" ((PCon "LUserFunction" (PVar "name"))) (EBinOp "++" (ELit (LString "mdk.user.")) (EApp (EVar "encodeComponent") (EVar "name"))))
(DFunDef false "llvmName" ((PCon "LUserGlobal" (PVar "name"))) (EBinOp "++" (ELit (LString "mdk.global.")) (EApp (EVar "encodeComponent") (EVar "name"))))
(DFunDef false "llvmName" ((PCon "LModuleInit" (PVar "mid"))) (EBinOp "++" (ELit (LString "mdk.init.")) (EApp (EVar "encodeComponent") (EVar "mid"))))
(DFunDef false "llvmName" ((PCon "LRawWorker" (PVar "name"))) (EBinOp "++" (ELit (LString "mdk.worker.raw.")) (EApp (EVar "encodeComponent") (EVar "name"))))
(DFunDef false "llvmName" ((PCon "LFloatWorker" (PVar "name"))) (EBinOp "++" (ELit (LString "mdk.worker.float.")) (EApp (EVar "encodeComponent") (EVar "name"))))
(DFunDef false "llvmName" ((PCon "LImplMethod" (PVar "tag") (PVar "method"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mdk.impl.")) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "tag")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "method")))) (ELit (LString ""))))
(DFunDef false "llvmName" ((PCon "LDefaultMethod" (PVar "iface") (PVar "method") (PVar "key"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mdk.default.")) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "iface")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "method")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "key")))) (ELit (LString ""))))
(DFunDef false "llvmName" ((PCon "LSlotFunction" (PVar "key") (PVar "method"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mdk.slot.")) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "key")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "method")))) (ELit (LString ""))))
(DFunDef false "llvmName" ((PCon "LSlotClosure" (PVar "key") (PVar "method"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mdk.slotclosure.")) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "key")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "method")))) (ELit (LString ""))))
(DFunDef false "llvmName" ((PCon "LSlotCall" (PVar "arity"))) (EBinOp "++" (ELit (LString "mdk.slotcall.")) (EApp (EVar "intToString") (EVar "arity"))))
(DFunDef false "llvmName" ((PCon "LTailApply" (PVar "arity"))) (EBinOp "++" (ELit (LString "mdk.tailapply.")) (EApp (EVar "intToString") (EVar "arity"))))
(DFunDef false "llvmName" ((PCon "LVectorTail" (PVar "arity"))) (EBinOp "++" (ELit (LString "mdk.vectortail.")) (EApp (EVar "intToString") (EVar "arity"))))
(DFunDef false "llvmName" ((PCon "LVectorCall" (PVar "arity"))) (EBinOp "++" (ELit (LString "mdk.vectorcall.")) (EApp (EVar "intToString") (EVar "arity"))))
(DFunDef false "llvmName" ((PCon "LNativeCallBridge" (PVar "signature"))) (EBinOp "++" (ELit (LString "mdk.nativebridge.")) (EApp (EVar "encodeComponent") (EVar "signature"))))
(DFunDef false "llvmName" ((PCon "LVmBridge" (PVar "name"))) (EBinOp "++" (ELit (LString "mdk.vmbridge.")) (EApp (EVar "encodeComponent") (EVar "name"))))
(DFunDef false "llvmName" ((PCon "LRuntimeAbi")) (EBinOp "++" (ELit (LString "mdk_runtime_abi_")) (EApp (EVar "intToString") (EVar "abiVersion"))))
(DFunDef false "llvmName" ((PCon "LProgramAbi")) (EBinOp "++" (ELit (LString "mdk_program_abi_")) (EApp (EVar "intToString") (EVar "abiVersion"))))
(DFunDef false "llvmName" ((PCon "LProgramProfile")) (ELit (LString "mdk_program_profile")))
(DFunDef false "llvmName" ((PCon "LProgramConfine")) (ELit (LString "mdk_program_confine")))
(DFunDef false "llvmName" ((PCon "LProgramConfineHook")) (ELit (LString "mdk_program_confine_hook")))
(DFunDef false "llvmName" ((PCon "LPreludeAbi")) (EBinOp "++" (ELit (LString "mdk.prelude.abi.")) (EApp (EVar "intToString") (EVar "abiVersion"))))
(DFunDef false "llvmName" ((PCon "LSuperCount" (PVar "iface"))) (EBinOp "++" (ELit (LString "mdk.supers.")) (EApp (EVar "encodeComponent") (EVar "iface"))))
(DFunDef false "llvmName" ((PCon "LConstructor" (PVar "name"))) (EBinOp "++" (ELit (LString "mdk.ctor.")) (EApp (EVar "encodeComponent") (EVar "name"))))
(DFunDef false "llvmName" ((PCon "LSiteTable" (PVar "table"))) (EBinOp "++" (ELit (LString "mdk.sites.")) (EApp (EVar "encodeComponent") (EVar "table"))))
(DFunDef false "llvmName" ((PCon "LGeneratedName" (PVar "family") (PVar "scope") (PVar "subject") (PVar "ordinal"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mdk.gen.")) (EApp (EVar "$core.display") (EApp (EVar "familyTag") (EVar "family")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "scope")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "subject")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ordinal")))) (ELit (LString ""))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodeComponent" false))))
(DData Public "GeneratedFamily" () ((variant "GenString" (ConPos)) (variant "GenTrap" (ConPos)) (variant "GenLambda" (ConPos)) (variant "GenMethodValue" (ConPos)) (variant "GenDictValue" (ConPos)) (variant "GenNamedPap" (ConPos)) (variant "GenIndirectPap" (ConPos)) (variant "GenDictCell" (ConPos)) (variant "GenDataCell" (ConPos)) (variant "GenCtorCell" (ConPos)) (variant "GenEta" (ConPos)) (variant "GenCtorPap" (ConPos)) (variant "GenCtorEta" (ConPos)) (variant "GenExternEta" (ConPos)) (variant "GenU64" (ConPos)) (variant "GenI64" (ConPos)) (variant "GenCString" (ConPos))) ())
(DData Public "LlvmName" () ((variant "LUserFunction" (ConPos (TyCon "String"))) (variant "LUserGlobal" (ConPos (TyCon "String"))) (variant "LModuleInit" (ConPos (TyCon "String"))) (variant "LRawWorker" (ConPos (TyCon "String"))) (variant "LFloatWorker" (ConPos (TyCon "String"))) (variant "LImplMethod" (ConPos (TyCon "String") (TyCon "String"))) (variant "LDefaultMethod" (ConPos (TyCon "String") (TyCon "String") (TyCon "String"))) (variant "LSlotFunction" (ConPos (TyCon "String") (TyCon "String"))) (variant "LSlotClosure" (ConPos (TyCon "String") (TyCon "String"))) (variant "LSlotCall" (ConPos (TyCon "Int"))) (variant "LTailApply" (ConPos (TyCon "Int"))) (variant "LVectorTail" (ConPos (TyCon "Int"))) (variant "LVectorCall" (ConPos (TyCon "Int"))) (variant "LNativeCallBridge" (ConPos (TyCon "String"))) (variant "LVmBridge" (ConPos (TyCon "String"))) (variant "LRuntimeAbi" (ConPos)) (variant "LProgramAbi" (ConPos)) (variant "LProgramProfile" (ConPos)) (variant "LProgramConfine" (ConPos)) (variant "LProgramConfineHook" (ConPos)) (variant "LPreludeAbi" (ConPos)) (variant "LSuperCount" (ConPos (TyCon "String"))) (variant "LConstructor" (ConPos (TyCon "String"))) (variant "LSiteTable" (ConPos (TyCon "String"))) (variant "LGeneratedName" (ConPos (TyCon "GeneratedFamily") (TyCon "String") (TyCon "String") (TyCon "Int")))) ())
(DTypeSig true "familyTag" (TyFun (TyCon "GeneratedFamily") (TyCon "String")))
(DFunDef false "familyTag" ((PCon "GenString")) (ELit (LString "string")))
(DFunDef false "familyTag" ((PCon "GenTrap")) (ELit (LString "trap")))
(DFunDef false "familyTag" ((PCon "GenLambda")) (ELit (LString "lambda")))
(DFunDef false "familyTag" ((PCon "GenMethodValue")) (ELit (LString "methodvalue")))
(DFunDef false "familyTag" ((PCon "GenDictValue")) (ELit (LString "dictvalue")))
(DFunDef false "familyTag" ((PCon "GenNamedPap")) (ELit (LString "namedpap")))
(DFunDef false "familyTag" ((PCon "GenIndirectPap")) (ELit (LString "indirectpap")))
(DFunDef false "familyTag" ((PCon "GenDictCell")) (ELit (LString "dictcell")))
(DFunDef false "familyTag" ((PCon "GenDataCell")) (ELit (LString "datacell")))
(DFunDef false "familyTag" ((PCon "GenCtorCell")) (ELit (LString "ctorcell")))
(DFunDef false "familyTag" ((PCon "GenEta")) (ELit (LString "eta")))
(DFunDef false "familyTag" ((PCon "GenCtorPap")) (ELit (LString "ctorpap")))
(DFunDef false "familyTag" ((PCon "GenCtorEta")) (ELit (LString "ctoreta")))
(DFunDef false "familyTag" ((PCon "GenExternEta")) (ELit (LString "externeta")))
(DFunDef false "familyTag" ((PCon "GenU64")) (ELit (LString "u64")))
(DFunDef false "familyTag" ((PCon "GenI64")) (ELit (LString "i64")))
(DFunDef false "familyTag" ((PCon "GenCString")) (ELit (LString "cstring")))
(DTypeSig true "llvmName" (TyFun (TyCon "LlvmName") (TyCon "String")))
(DFunDef false "llvmName" ((PCon "LUserFunction" (PVar "name"))) (EBinOp "++" (ELit (LString "mdk.user.")) (EApp (EVar "encodeComponent") (EVar "name"))))
(DFunDef false "llvmName" ((PCon "LUserGlobal" (PVar "name"))) (EBinOp "++" (ELit (LString "mdk.global.")) (EApp (EVar "encodeComponent") (EVar "name"))))
(DFunDef false "llvmName" ((PCon "LModuleInit" (PVar "mid"))) (EBinOp "++" (ELit (LString "mdk.init.")) (EApp (EVar "encodeComponent") (EVar "mid"))))
(DFunDef false "llvmName" ((PCon "LRawWorker" (PVar "name"))) (EBinOp "++" (ELit (LString "mdk.worker.raw.")) (EApp (EVar "encodeComponent") (EVar "name"))))
(DFunDef false "llvmName" ((PCon "LFloatWorker" (PVar "name"))) (EBinOp "++" (ELit (LString "mdk.worker.float.")) (EApp (EVar "encodeComponent") (EVar "name"))))
(DFunDef false "llvmName" ((PCon "LImplMethod" (PVar "tag") (PVar "method"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mdk.impl.")) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "tag")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "method")))) (ELit (LString ""))))
(DFunDef false "llvmName" ((PCon "LDefaultMethod" (PVar "iface") (PVar "method") (PVar "key"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mdk.default.")) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "iface")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "method")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "key")))) (ELit (LString ""))))
(DFunDef false "llvmName" ((PCon "LSlotFunction" (PVar "key") (PVar "method"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mdk.slot.")) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "key")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "method")))) (ELit (LString ""))))
(DFunDef false "llvmName" ((PCon "LSlotClosure" (PVar "key") (PVar "method"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mdk.slotclosure.")) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "key")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "method")))) (ELit (LString ""))))
(DFunDef false "llvmName" ((PCon "LSlotCall" (PVar "arity"))) (EBinOp "++" (ELit (LString "mdk.slotcall.")) (EApp (EVar "intToString") (EVar "arity"))))
(DFunDef false "llvmName" ((PCon "LTailApply" (PVar "arity"))) (EBinOp "++" (ELit (LString "mdk.tailapply.")) (EApp (EVar "intToString") (EVar "arity"))))
(DFunDef false "llvmName" ((PCon "LVectorTail" (PVar "arity"))) (EBinOp "++" (ELit (LString "mdk.vectortail.")) (EApp (EVar "intToString") (EVar "arity"))))
(DFunDef false "llvmName" ((PCon "LVectorCall" (PVar "arity"))) (EBinOp "++" (ELit (LString "mdk.vectorcall.")) (EApp (EVar "intToString") (EVar "arity"))))
(DFunDef false "llvmName" ((PCon "LNativeCallBridge" (PVar "signature"))) (EBinOp "++" (ELit (LString "mdk.nativebridge.")) (EApp (EVar "encodeComponent") (EVar "signature"))))
(DFunDef false "llvmName" ((PCon "LVmBridge" (PVar "name"))) (EBinOp "++" (ELit (LString "mdk.vmbridge.")) (EApp (EVar "encodeComponent") (EVar "name"))))
(DFunDef false "llvmName" ((PCon "LRuntimeAbi")) (EBinOp "++" (ELit (LString "mdk_runtime_abi_")) (EApp (EVar "intToString") (EVar "abiVersion"))))
(DFunDef false "llvmName" ((PCon "LProgramAbi")) (EBinOp "++" (ELit (LString "mdk_program_abi_")) (EApp (EVar "intToString") (EVar "abiVersion"))))
(DFunDef false "llvmName" ((PCon "LProgramProfile")) (ELit (LString "mdk_program_profile")))
(DFunDef false "llvmName" ((PCon "LProgramConfine")) (ELit (LString "mdk_program_confine")))
(DFunDef false "llvmName" ((PCon "LProgramConfineHook")) (ELit (LString "mdk_program_confine_hook")))
(DFunDef false "llvmName" ((PCon "LPreludeAbi")) (EBinOp "++" (ELit (LString "mdk.prelude.abi.")) (EApp (EVar "intToString") (EVar "abiVersion"))))
(DFunDef false "llvmName" ((PCon "LSuperCount" (PVar "iface"))) (EBinOp "++" (ELit (LString "mdk.supers.")) (EApp (EVar "encodeComponent") (EVar "iface"))))
(DFunDef false "llvmName" ((PCon "LConstructor" (PVar "name"))) (EBinOp "++" (ELit (LString "mdk.ctor.")) (EApp (EVar "encodeComponent") (EVar "name"))))
(DFunDef false "llvmName" ((PCon "LSiteTable" (PVar "table"))) (EBinOp "++" (ELit (LString "mdk.sites.")) (EApp (EVar "encodeComponent") (EVar "table"))))
(DFunDef false "llvmName" ((PCon "LGeneratedName" (PVar "family") (PVar "scope") (PVar "subject") (PVar "ordinal"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mdk.gen.")) (EApp (EVar "$core.display") (EApp (EVar "familyTag") (EVar "family")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "scope")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "subject")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ordinal")))) (ELit (LString ""))))
