# META
source_lines=99
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/resolve_trust.mdk - which modules may reference the
-- internal-only externs of `stdlib/runtime.mdk`, and the class of a module that
-- may not, which picks the remedy of its error.

import support.ordmap.{OrdMap, omEmpty, omHasKey}
import support.util.{contains}

-- ── internal-only externs ──────────────────────────────────────────────────
-- Array-kernel and byte-block-kernel primitives declared in stdlib/runtime.mdk
-- that bypass bounds checks / mutate in place.
-- They are globally in scope (runtime.mdk is the
-- implicit prelude), so a module that is neither part of the standard library
-- nor compiled with `--allow-internal` must not reference them.  Mirrors the
-- hardcoded-set pattern of builtInEffects.  The guard-fallthrough sentinel is
-- deliberately EXCLUDED: desugar generates it into every user program, under the
-- unspellable `fallthroughName`, so no user spelling can reach it.
export
internalExterns : List String
internalExterns = [
  "arrayGetUnsafe", "arraySetUnsafe", "arrayBlit", "arrayFill",
  "bytesToFloat64", "byteBlockGetUnsafe", "byteBlockSetUnsafe",
  "byteBlockCopyUnsafe", "byteBlockMake", "byteBlockFromIntArray",
  "byteBlockBlit", "byteBlockToString", "byteBlockWriteStdout",
  "byteBlockWriteStderr", "sha256Native", "u8Truncate", "u8ToInt",
  "u16Truncate", "u16ToInt", "u32Truncate", "u32ToInt", "intBitAnd", "intBitOr",
  "intBitXor", "intBitNot", "intShiftLeft", "intShiftRight", "u64Truncate",
  "u64TruncateToInt", "u64BitAnd", "u64BitOr", "u64BitXor", "u64ShiftLeft",
  "u64ShiftRight", "u64MulHigh", "i32Truncate", "i32ToInt", "i64FromBits",
  "i64ToBits", "indexErrorAtSite", "panicAt", "setAbortReport",
  "stashRunStdout", "enableRunStdoutFlush", "stringCodepointAtByte",
  "stringFindBytesFrom", "stringSliceBytes", "vmLoadObject", "vmRunInt",
  "vmPackageInterface", "vmRunScalar", "vmExecuteReported", "vmOpenSession",
  "vmLoadInput", "vmRunValue", "vmReadBinding", "vmValueScalar",
  "fileOpenReadRaw", "fileOpenWriteRaw", "fileOpenAppendRaw",
  "createPrivateEntryRaw", "fileReadRaw", "fileWriteRaw", "fileWriteBlockRaw",
  "fileSeekReadRaw", "fileSeekWriteRaw", "fileCloseReadRaw",
  "fileCloseWriteRaw", "signalWatchRaw", "signalPendingRaw", "signalUnwatchRaw",
  "isTerminalFd", "terminalWidthFd", "terminalHeightFd", "processSubmitRaw",
  "processStartRaw", "ioWatch", "ioWatchEnd", "regionEnter", "regionLeave",
  "readFileStartRaw", "readFileBlockStartRaw", "readJobTakeRaw",
  "readJobCancelRaw", "readJobWaitRaw", "poolRoomWaitRaw"
]

-- Whether a module is exempt from the internal-extern guard: internal access is
-- allowed outright, or the module is among the stdlib-owned `trusted` ones.
export
moduleTrusted : Bool -> List String -> String -> Bool
moduleTrusted allowInternal trusted mid = allowInternal || contains mid trusted

-- Where a module stands when it may not reference an internal-only extern:
-- a module of the entry's own project, a dependency's module, or a module of
-- no project: a file, a program read with the working directory as its home
-- (standard input, the repl), or a text with no file and no home.  The class
-- picks the remedy `ppResError` prints.  `TrustHeld`
-- is a module of a program read for the claim its rows make (a run held to a
-- policy, `manifest`, `check-policy`), whose own manifest is not asked.
public export data TrustClass =
  | TrustOwnProject
  | TrustDependency
  | TrustNoProject
  | TrustWorkingDirectory
  | TrustNoFile
  | TrustHeld

-- The class of every module of a graph: the entry's [TrustClass] for a module
-- of its own roots, and `TrustDependency` for each of the module ids keyed.
public export data TrustClasses = TrustClasses TrustClass (OrdMap Unit)

-- Every module of class [cls].
export
ownClasses : TrustClass -> TrustClasses
ownClasses cls = TrustClasses cls omEmpty

-- Every module of no project.
export
noClasses : TrustClasses
noClasses = ownClasses TrustNoProject

-- The class of [mid] under [classes].
export
moduleClass : TrustClasses -> String -> TrustClass
moduleClass (TrustClasses own deps) mid =
  if omHasKey mid deps then TrustDependency else own

-- The internal-extern guard of a module: its class and the externs it may not
-- reference.
public export data InternalGuard = InternalGuard TrustClass (List String)

-- The guard of a module of class [cls], given whether internal access is
-- permitted (a trusted module / `--allow-internal`): no externs ⇒ no restriction.
export
internalGuardFor : Bool -> TrustClass -> InternalGuard
internalGuardFor True cls = InternalGuard cls []
internalGuardFor False cls = InternalGuard cls internalExterns

-- No restriction on any module, whose class is never read.
export
openGuard : InternalGuard
openGuard = InternalGuard TrustNoProject []
# DESUGAR
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false))))
(DTypeSig true "internalExterns" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "internalExterns" () (EListLit (ELit (LString "arrayGetUnsafe")) (ELit (LString "arraySetUnsafe")) (ELit (LString "arrayBlit")) (ELit (LString "arrayFill")) (ELit (LString "bytesToFloat64")) (ELit (LString "byteBlockGetUnsafe")) (ELit (LString "byteBlockSetUnsafe")) (ELit (LString "byteBlockCopyUnsafe")) (ELit (LString "byteBlockMake")) (ELit (LString "byteBlockFromIntArray")) (ELit (LString "byteBlockBlit")) (ELit (LString "byteBlockToString")) (ELit (LString "byteBlockWriteStdout")) (ELit (LString "byteBlockWriteStderr")) (ELit (LString "sha256Native")) (ELit (LString "u8Truncate")) (ELit (LString "u8ToInt")) (ELit (LString "u16Truncate")) (ELit (LString "u16ToInt")) (ELit (LString "u32Truncate")) (ELit (LString "u32ToInt")) (ELit (LString "intBitAnd")) (ELit (LString "intBitOr")) (ELit (LString "intBitXor")) (ELit (LString "intBitNot")) (ELit (LString "intShiftLeft")) (ELit (LString "intShiftRight")) (ELit (LString "u64Truncate")) (ELit (LString "u64TruncateToInt")) (ELit (LString "u64BitAnd")) (ELit (LString "u64BitOr")) (ELit (LString "u64BitXor")) (ELit (LString "u64ShiftLeft")) (ELit (LString "u64ShiftRight")) (ELit (LString "u64MulHigh")) (ELit (LString "i32Truncate")) (ELit (LString "i32ToInt")) (ELit (LString "i64FromBits")) (ELit (LString "i64ToBits")) (ELit (LString "indexErrorAtSite")) (ELit (LString "panicAt")) (ELit (LString "setAbortReport")) (ELit (LString "stashRunStdout")) (ELit (LString "enableRunStdoutFlush")) (ELit (LString "stringCodepointAtByte")) (ELit (LString "stringFindBytesFrom")) (ELit (LString "stringSliceBytes")) (ELit (LString "vmLoadObject")) (ELit (LString "vmRunInt")) (ELit (LString "vmPackageInterface")) (ELit (LString "vmRunScalar")) (ELit (LString "vmExecuteReported")) (ELit (LString "vmOpenSession")) (ELit (LString "vmLoadInput")) (ELit (LString "vmRunValue")) (ELit (LString "vmReadBinding")) (ELit (LString "vmValueScalar")) (ELit (LString "fileOpenReadRaw")) (ELit (LString "fileOpenWriteRaw")) (ELit (LString "fileOpenAppendRaw")) (ELit (LString "createPrivateEntryRaw")) (ELit (LString "fileReadRaw")) (ELit (LString "fileWriteRaw")) (ELit (LString "fileWriteBlockRaw")) (ELit (LString "fileSeekReadRaw")) (ELit (LString "fileSeekWriteRaw")) (ELit (LString "fileCloseReadRaw")) (ELit (LString "fileCloseWriteRaw")) (ELit (LString "signalWatchRaw")) (ELit (LString "signalPendingRaw")) (ELit (LString "signalUnwatchRaw")) (ELit (LString "isTerminalFd")) (ELit (LString "terminalWidthFd")) (ELit (LString "terminalHeightFd")) (ELit (LString "processSubmitRaw")) (ELit (LString "processStartRaw")) (ELit (LString "ioWatch")) (ELit (LString "ioWatchEnd")) (ELit (LString "regionEnter")) (ELit (LString "regionLeave")) (ELit (LString "readFileStartRaw")) (ELit (LString "readFileBlockStartRaw")) (ELit (LString "readJobTakeRaw")) (ELit (LString "readJobCancelRaw")) (ELit (LString "readJobWaitRaw")) (ELit (LString "poolRoomWaitRaw"))))
(DTypeSig true "moduleTrusted" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "moduleTrusted" ((PVar "allowInternal") (PVar "trusted") (PVar "mid")) (EBinOp "||" (EVar "allowInternal") (EApp (EApp (EVar "contains") (EVar "mid")) (EVar "trusted"))))
(DData Public "TrustClass" () ((variant "TrustOwnProject" (ConPos)) (variant "TrustDependency" (ConPos)) (variant "TrustNoProject" (ConPos)) (variant "TrustWorkingDirectory" (ConPos)) (variant "TrustNoFile" (ConPos)) (variant "TrustHeld" (ConPos))) ())
(DData Public "TrustClasses" () ((variant "TrustClasses" (ConPos (TyCon "TrustClass") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))) ())
(DTypeSig true "ownClasses" (TyFun (TyCon "TrustClass") (TyCon "TrustClasses")))
(DFunDef false "ownClasses" ((PVar "cls")) (EApp (EApp (EVar "TrustClasses") (EVar "cls")) (EVar "omEmpty")))
(DTypeSig true "noClasses" (TyCon "TrustClasses"))
(DFunDef false "noClasses" () (EApp (EVar "ownClasses") (EVar "TrustNoProject")))
(DTypeSig true "moduleClass" (TyFun (TyCon "TrustClasses") (TyFun (TyCon "String") (TyCon "TrustClass"))))
(DFunDef false "moduleClass" ((PCon "TrustClasses" (PVar "own") (PVar "deps")) (PVar "mid")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "deps")) (EVar "TrustDependency") (EVar "own")))
(DData Public "InternalGuard" () ((variant "InternalGuard" (ConPos (TyCon "TrustClass") (TyApp (TyCon "List") (TyCon "String"))))) ())
(DTypeSig true "internalGuardFor" (TyFun (TyCon "Bool") (TyFun (TyCon "TrustClass") (TyCon "InternalGuard"))))
(DFunDef false "internalGuardFor" ((PCon "True") (PVar "cls")) (EApp (EApp (EVar "InternalGuard") (EVar "cls")) (EListLit)))
(DFunDef false "internalGuardFor" ((PCon "False") (PVar "cls")) (EApp (EApp (EVar "InternalGuard") (EVar "cls")) (EVar "internalExterns")))
(DTypeSig true "openGuard" (TyCon "InternalGuard"))
(DFunDef false "openGuard" () (EApp (EApp (EVar "InternalGuard") (EVar "TrustNoProject")) (EListLit)))
# MARK
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false))))
(DTypeSig true "internalExterns" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "internalExterns" () (EListLit (ELit (LString "arrayGetUnsafe")) (ELit (LString "arraySetUnsafe")) (ELit (LString "arrayBlit")) (ELit (LString "arrayFill")) (ELit (LString "bytesToFloat64")) (ELit (LString "byteBlockGetUnsafe")) (ELit (LString "byteBlockSetUnsafe")) (ELit (LString "byteBlockCopyUnsafe")) (ELit (LString "byteBlockMake")) (ELit (LString "byteBlockFromIntArray")) (ELit (LString "byteBlockBlit")) (ELit (LString "byteBlockToString")) (ELit (LString "byteBlockWriteStdout")) (ELit (LString "byteBlockWriteStderr")) (ELit (LString "sha256Native")) (ELit (LString "u8Truncate")) (ELit (LString "u8ToInt")) (ELit (LString "u16Truncate")) (ELit (LString "u16ToInt")) (ELit (LString "u32Truncate")) (ELit (LString "u32ToInt")) (ELit (LString "intBitAnd")) (ELit (LString "intBitOr")) (ELit (LString "intBitXor")) (ELit (LString "intBitNot")) (ELit (LString "intShiftLeft")) (ELit (LString "intShiftRight")) (ELit (LString "u64Truncate")) (ELit (LString "u64TruncateToInt")) (ELit (LString "u64BitAnd")) (ELit (LString "u64BitOr")) (ELit (LString "u64BitXor")) (ELit (LString "u64ShiftLeft")) (ELit (LString "u64ShiftRight")) (ELit (LString "u64MulHigh")) (ELit (LString "i32Truncate")) (ELit (LString "i32ToInt")) (ELit (LString "i64FromBits")) (ELit (LString "i64ToBits")) (ELit (LString "indexErrorAtSite")) (ELit (LString "panicAt")) (ELit (LString "setAbortReport")) (ELit (LString "stashRunStdout")) (ELit (LString "enableRunStdoutFlush")) (ELit (LString "stringCodepointAtByte")) (ELit (LString "stringFindBytesFrom")) (ELit (LString "stringSliceBytes")) (ELit (LString "vmLoadObject")) (ELit (LString "vmRunInt")) (ELit (LString "vmPackageInterface")) (ELit (LString "vmRunScalar")) (ELit (LString "vmExecuteReported")) (ELit (LString "vmOpenSession")) (ELit (LString "vmLoadInput")) (ELit (LString "vmRunValue")) (ELit (LString "vmReadBinding")) (ELit (LString "vmValueScalar")) (ELit (LString "fileOpenReadRaw")) (ELit (LString "fileOpenWriteRaw")) (ELit (LString "fileOpenAppendRaw")) (ELit (LString "createPrivateEntryRaw")) (ELit (LString "fileReadRaw")) (ELit (LString "fileWriteRaw")) (ELit (LString "fileWriteBlockRaw")) (ELit (LString "fileSeekReadRaw")) (ELit (LString "fileSeekWriteRaw")) (ELit (LString "fileCloseReadRaw")) (ELit (LString "fileCloseWriteRaw")) (ELit (LString "signalWatchRaw")) (ELit (LString "signalPendingRaw")) (ELit (LString "signalUnwatchRaw")) (ELit (LString "isTerminalFd")) (ELit (LString "terminalWidthFd")) (ELit (LString "terminalHeightFd")) (ELit (LString "processSubmitRaw")) (ELit (LString "processStartRaw")) (ELit (LString "ioWatch")) (ELit (LString "ioWatchEnd")) (ELit (LString "regionEnter")) (ELit (LString "regionLeave")) (ELit (LString "readFileStartRaw")) (ELit (LString "readFileBlockStartRaw")) (ELit (LString "readJobTakeRaw")) (ELit (LString "readJobCancelRaw")) (ELit (LString "readJobWaitRaw")) (ELit (LString "poolRoomWaitRaw"))))
(DTypeSig true "moduleTrusted" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "moduleTrusted" ((PVar "allowInternal") (PVar "trusted") (PVar "mid")) (EBinOp "||" (EVar "allowInternal") (EApp (EApp (EVar "contains") (EVar "mid")) (EVar "trusted"))))
(DData Public "TrustClass" () ((variant "TrustOwnProject" (ConPos)) (variant "TrustDependency" (ConPos)) (variant "TrustNoProject" (ConPos)) (variant "TrustWorkingDirectory" (ConPos)) (variant "TrustNoFile" (ConPos)) (variant "TrustHeld" (ConPos))) ())
(DData Public "TrustClasses" () ((variant "TrustClasses" (ConPos (TyCon "TrustClass") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))) ())
(DTypeSig true "ownClasses" (TyFun (TyCon "TrustClass") (TyCon "TrustClasses")))
(DFunDef false "ownClasses" ((PVar "cls")) (EApp (EApp (EVar "TrustClasses") (EVar "cls")) (EVar "omEmpty")))
(DTypeSig true "noClasses" (TyCon "TrustClasses"))
(DFunDef false "noClasses" () (EApp (EVar "ownClasses") (EVar "TrustNoProject")))
(DTypeSig true "moduleClass" (TyFun (TyCon "TrustClasses") (TyFun (TyCon "String") (TyCon "TrustClass"))))
(DFunDef false "moduleClass" ((PCon "TrustClasses" (PVar "own") (PVar "deps")) (PVar "mid")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "deps")) (EVar "TrustDependency") (EVar "own")))
(DData Public "InternalGuard" () ((variant "InternalGuard" (ConPos (TyCon "TrustClass") (TyApp (TyCon "List") (TyCon "String"))))) ())
(DTypeSig true "internalGuardFor" (TyFun (TyCon "Bool") (TyFun (TyCon "TrustClass") (TyCon "InternalGuard"))))
(DFunDef false "internalGuardFor" ((PCon "True") (PVar "cls")) (EApp (EApp (EVar "InternalGuard") (EVar "cls")) (EListLit)))
(DFunDef false "internalGuardFor" ((PCon "False") (PVar "cls")) (EApp (EApp (EVar "InternalGuard") (EVar "cls")) (EVar "internalExterns")))
(DTypeSig true "openGuard" (TyCon "InternalGuard"))
(DFunDef false "openGuard" () (EApp (EApp (EVar "InternalGuard") (EVar "TrustNoProject")) (EListLit)))
