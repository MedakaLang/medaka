# META
source_lines=391
stages=DESUGAR,MARK
# SOURCE
-- The tables of externs a driver installs: the oracle's, a running program's, and
-- the part of that one `medaka test` and `medaka repl` allow.

import eval.abort.{
  runtimePanic, pPanic, pIndexErrorAt, pIndexErrorAtSite, pPanicAt, pSliceError,
  pExit
}
import eval.array_externs.{
  pRef, pSetRef, pArrayLength, pArrayFromList, pArrayGetUnsafe, pArrayMake,
  pArrayMakeWith, pArrayCopy, pArraySetUnsafe, pArrayFill, pArrayBlit,
  pByteBlockMake, pByteBlockLength, pByteBlockGetUnsafe, pByteBlockSetUnsafe,
  pByteBlockCopyUnsafe, pByteBlockBlit, pByteBlockFromIntArray,
  pByteBlockToIntArray, pByteBlockFromString, pSha256Native, pByteBlockToString
}
import eval.confine.{
  granted1, granted2, granted3, grantedPair, grantedCopy, Confine(..),
  scopedFileBound, grantedEntry2, grantedLink
}
import eval.expr.{apply}
import eval.file_externs.{
  pReadFile, pReadFileStart, pReadFileBlockStart, pReadJobTake, pReadJobCancel,
  pHashFile, pCopyFile, pReadFileBytes, pFileExists, pPathEntryExists,
  pFileMode, pIsSymlink, pSetFileMode, pMakeTempDir, pReadLink, pCreateSymlink,
  pSetModifiedTime, pCanonicalizePath, pListDir, pStatFile, pWriteFile,
  pWriteFileBytes, pWriteFileMode, pAppendFile, pAppendFileExceptStdout,
  pCreatePrivateEntry, pMakeDir, pRemoveFile, pRemoveDir, pRename, pRenameLink,
  pFsync
}
import eval.file_streams.{
  grantedOpen, grantedStream, grantedStreamClose, pFileOpenRead, pFileOpenWrite,
  pFileOpenAppend, pFileRead, pFileWrite, pFileWriteBlock, pFileSeekRead,
  pFileSeekWrite, pFileCloseRead, pFileCloseWrite
}
import eval.hash_externs.{
  pHashInt, pHashChar, pHashBool, pHashFloat, pHashString, pHashStringHex
}
import eval.host_externs.{
  pWallTimeSec, pMonotonicSec, pSleepMs, pAllocBytes, pRegionEnter,
  pRegionLeave, pWallTimeSecIO, pMonotonicSecIO, pSleepMsIO, pAllocBytesIO,
  pArgs, pGetEnv, pExecutablePath, pCurrentDir, pEnvironment, pBuildTarget,
  pProcessId, pHostName, pCpuCount, pIsTerminalFd, pTerminalWidthFd,
  pTerminalHeightFd, pBuildFingerprint, pBuildCommit, pBuildDate, pReadLine,
  pReadLineOpt, pReadAll, pReadAllBytes, pReadExactly, pOsEntropyBytes
}
import eval.marshal.{
  prim1, prim2, prim3, prim2, prim3, prim5, prim1, tokenErr, unString
}
import eval.number_externs.{
  pIntToString, pBitAnd, pBitOr, pBitXor, pShiftLeft, pShiftRight, pBitNot,
  pTruncateBits, pU64Truncate, pU64TruncateToInt, pU64Bin, pU64Shift,
  pFixedToInt, pI32Truncate, pI64FromBits, pI64ToBits, pIntToFloat, pFloatToInt,
  pIntBitsToFloat, pBytesToFloat64, pFloatToBytes64, pFloatToString,
  pFloatToFixed, pFloatToSignificant, floatPrim, floatPrim2
}
import eval.output.{
  pPutStr, pPutStrLn, pStashRunStdout, pSetAbortReport, pEnableRunStdoutFlush,
  pDiscard, pFlushStdout, pByteBlockWriteStdout, pByteBlockWriteStderr,
  pEPutStr, pEPutStrLn, pByteBlockWriteStdoutIO
}
import eval.random_externs.{
  rngU64Ref, rngDraw, pRandomInt, pRandomBool, pRandomFloat, pRandomChar,
  pSetSeed, pRandomState, pRestoreRandomState, runRngRef, runRngDraw, runSeeds,
  runRandomState
}
import eval.text_externs.{
  pDebugStringLit, pDebugCharLit, pStringToFloat, charPred, pCharToStr,
  pCharCode, pCharFromCode, pCharToUpper, pCharToLower, pStringLength,
  pStringByteLength, pStringConcat, pStringToChars, pStringFromChars,
  pStringToUtf8Bytes, pStringFromUtf8Bytes, pStringToUpper, pStringToLower,
  pStringCompare, pStringIndexOf, pStringStartsWith, pStringEndsWith,
  pStringCountOccurrences, pStringLastIndexOf, pStringToInt, pStringReverse,
  pStringJoin, pStringSlice, pStringCodepointAtByte, pStringFindBytesFrom,
  pStringSliceBytes
}
import eval.u64_halves as H
import eval.value.{Value(..)}
import support.diag_codes.{DiagCode(..)}
import support.util.{fallthroughName, setRefName}

-- The oracle's externs, which touch nothing outside the evaluator: the clock stands
-- still, standard error goes nowhere and no file can be opened, so an oracle's output
-- is the same on every run.  A driver installs a table after this one, and the last
-- entry of a name is the one a program calls.
--
-- A function, so that each driver has its own row `e`: a top-level value has one.
export
externBindings : Unit -> List (String, Value e)
externBindings _ = [
  (
    "appendFileExceptStdout",
    prim3 (_ _ _ => tokenErr "ENOSYS" "file I/O unavailable"),
  ),
  -- this table reaches no file, so a bound has nothing to hold
  ("$withFileReadBound", prim2 (_ thunk => apply thunk VUnit)),
  ("$withFileWriteBound", prim2 (_ thunk => apply thunk VUnit)),
  -- This engine starts no program and opens no socket, so these hold nothing.
  ("$withExecBound", prim2 (_ thunk => apply thunk VUnit)),
  ("$withNetBound", prim2 (_ thunk => apply thunk VUnit)),
  ("randomInt", prim2 (pRandomInt rngDraw)),
  ("randomBool", prim1 (pRandomBool rngDraw)),
  ("randomFloat", prim1 (pRandomFloat rngDraw)),
  ("randomChar", prim1 (pRandomChar rngDraw)),
  ("setSeed", prim1 (pSetSeed rngU64Ref)),
  ("randomState", prim1 (pRandomState rngU64Ref)),
  ("restoreRandomState", prim1 (pRestoreRandomState rngU64Ref)),
  ("wallTimeSec", prim1 pWallTimeSec),
  ("monotonicSec", prim1 pMonotonicSec),
  ("sleepMs", prim1 pSleepMs),
  ("allocBytes", prim1 pAllocBytes),
  ("regionEnter", prim1 pRegionEnter),
  ("readFileStartRaw", prim2 (_ _ => tokenErr "ENOSYS" "file I/O unavailable")),
  (
    "readFileBlockStartRaw",
    prim2 (_ _ => tokenErr "ENOSYS" "file I/O unavailable"),
  ),
  ("readJobTakeRaw", prim1 pReadJobTake),
  ("readJobCancelRaw", prim1 pReadJobCancel),
  ("readJobWaitRaw", prim1 (_ => VInt 0)),
  ("poolRoomWaitRaw", prim1 (_ => VInt 0)),
  ("regionLeave", prim2 pRegionLeave),
  ("flushStdout", prim1 pFlushStdout),
  ("buildTarget", prim1 pBuildTarget),
  ("processIdRaw", prim1 (_ => VInt 1)),
  ("hostNameRaw", prim1 (_ => VString "localhost")),
  ("cpuCountRaw", prim1 (_ => VInt 1)),
  ("isTerminalFd", prim1 (_ => VBool False)),
  ("terminalWidthFd", prim1 (_ => VInt 0)),
  ("terminalHeightFd", prim1 (_ => VInt 0)),
  ("intToString", prim1 pIntToString),
  ("bitAnd", prim2 pBitAnd),
  ("bitOr", prim2 pBitOr),
  ("bitXor", prim2 pBitXor),
  ("shiftLeft", prim2 pShiftLeft),
  ("shiftRight", prim2 pShiftRight),
  ("bitNot", prim1 pBitNot),
  ("u8Truncate", prim1 (pTruncateBits 255)),
  ("u8ToInt", prim1 pFixedToInt),
  ("u16Truncate", prim1 (pTruncateBits 65535)),
  ("u16ToInt", prim1 pFixedToInt),
  ("u32Truncate", prim1 (pTruncateBits 4294967295)),
  ("u32ToInt", prim1 pFixedToInt),
  ("u64Truncate", prim1 pU64Truncate),
  ("u64TruncateToInt", prim1 pU64TruncateToInt),
  ("u64BitAnd", prim2 (pU64Bin H.bitAndU64)),
  ("u64BitOr", prim2 (pU64Bin H.bitOrU64)),
  ("u64BitXor", prim2 (pU64Bin H.bitXorU64)),
  ("u64ShiftLeft", prim2 (pU64Shift H.shiftLeft64)),
  ("u64ShiftRight", prim2 (pU64Shift H.shiftRight64)),
  ("u64MulHigh", prim2 (pU64Bin H.mulHigh)),
  ("i32Truncate", prim1 pI32Truncate),
  ("i32ToInt", prim1 pFixedToInt),
  ("i64FromBits", prim1 pI64FromBits),
  ("i64ToBits", prim1 pI64ToBits),
  ("intBitAnd", prim2 pBitAnd),
  ("intBitOr", prim2 pBitOr),
  ("intBitXor", prim2 pBitXor),
  ("intBitNot", prim1 pBitNot),
  ("intShiftLeft", prim2 pShiftLeft),
  ("intShiftRight", prim2 pShiftRight),
  ("intToFloat", prim1 pIntToFloat),
  ("floatToInt", prim1 pFloatToInt),
  ("floatToString", prim1 pFloatToString),
  ("floatToFixed", prim2 pFloatToFixed),
  ("floatToSignificant", prim2 pFloatToSignificant),
  ("charToStr", prim1 pCharToStr),
  ("charCode", prim1 pCharCode),
  ("charFromCode", prim1 pCharFromCode),
  ("charToUpper", prim1 pCharToUpper),
  ("charToLower", prim1 pCharToLower),
  ("stringLength", prim1 pStringLength),
  ("stringByteLength", prim1 pStringByteLength),
  ("stringConcat", prim1 pStringConcat),
  ("stringToChars", prim1 pStringToChars),
  ("stringFromChars", prim1 pStringFromChars),
  ("stringToUtf8Bytes", prim1 pStringToUtf8Bytes),
  ("stringFromUtf8Bytes", prim1 pStringFromUtf8Bytes),
  ("floatRem", prim2 (floatPrim2 "floatRem" floatRem)),
  ("sqrt", prim1 (floatPrim "sqrt" sqrt)),
  ("cbrt", prim1 (floatPrim "cbrt" cbrt)),
  ("exp", prim1 (floatPrim "exp" exp)),
  ("log", prim1 (floatPrim "log" log)),
  ("log2", prim1 (floatPrim "log2" log2)),
  ("log10", prim1 (floatPrim "log10" log10)),
  ("sin", prim1 (floatPrim "sin" sin)),
  ("cos", prim1 (floatPrim "cos" cos)),
  ("tan", prim1 (floatPrim "tan" tan)),
  ("asin", prim1 (floatPrim "asin" asin)),
  ("acos", prim1 (floatPrim "acos" acos)),
  ("atan", prim1 (floatPrim "atan" atan)),
  ("sinh", prim1 (floatPrim "sinh" sinh)),
  ("cosh", prim1 (floatPrim "cosh" cosh)),
  ("tanh", prim1 (floatPrim "tanh" tanh)),
  ("floor", prim1 (floatPrim "floor" floor)),
  ("ceil", prim1 (floatPrim "ceil" ceil)),
  ("round", prim1 (floatPrim "round" round)),
  ("trunc", prim1 (floatPrim "trunc" trunc)),
  ("pow", prim2 (floatPrim2 "pow" pow)),
  ("atan2", prim2 (floatPrim2 "atan2" atan2)),
  ("hypot", prim2 (floatPrim2 "hypot" hypot)),
  ("stringToUpper", prim1 pStringToUpper),
  ("hashStringHex", prim1 pHashStringHex),
  ("stringToLower", prim1 pStringToLower),
  ("stringCompare", prim2 pStringCompare),
  ("stringIndexOf", prim2 pStringIndexOf),
  ("stringStartsWith", prim2 pStringStartsWith),
  ("stringEndsWith", prim2 pStringEndsWith),
  ("stringCountOccurrences", prim2 pStringCountOccurrences),
  ("stringLastIndexOf", prim2 pStringLastIndexOf),
  ("stringToInt", prim1 pStringToInt),
  ("stringReverse", prim1 pStringReverse),
  ("stringJoin", prim2 pStringJoin),
  ("stringSlice", prim3 pStringSlice),
  ("stringCodepointAtByte", prim2 pStringCodepointAtByte),
  ("stringFindBytesFrom", prim3 pStringFindBytesFrom),
  ("stringSliceBytes", prim3 pStringSliceBytes),
  ("arrayLength", prim1 pArrayLength),
  ("arrayFromList", prim1 pArrayFromList),
  ("arrayGetUnsafe", prim2 pArrayGetUnsafe),
  ("arrayMake", prim2 pArrayMake),
  ("arrayMakeWith", prim2 pArrayMakeWith),
  ("arrayCopy", prim1 pArrayCopy),
  ("arraySetUnsafe", prim3 pArraySetUnsafe),
  ("arrayBlit", prim5 pArrayBlit),
  ("arrayFill", prim2 pArrayFill),
  ("byteBlockMake", prim1 pByteBlockMake),
  ("byteBlockLength", prim1 pByteBlockLength),
  ("byteBlockGetUnsafe", prim2 pByteBlockGetUnsafe),
  ("byteBlockSetUnsafe", prim3 pByteBlockSetUnsafe),
  ("byteBlockCopyUnsafe", prim2 pByteBlockCopyUnsafe),
  ("byteBlockBlit", prim5 pByteBlockBlit),
  ("byteBlockFromIntArray", prim1 pByteBlockFromIntArray),
  ("byteBlockToIntArray", prim1 pByteBlockToIntArray),
  ("byteBlockFromString", prim1 pByteBlockFromString),
  ("sha256Native", prim1 pSha256Native),
  ("byteBlockToString", prim1 pByteBlockToString),
  ("byteBlockWriteStdout", prim1 pByteBlockWriteStdout),
  ("Ref", prim1 pRef),
  ("setRef", prim2 pSetRef),
  (setRefName, prim2 pSetRef),
  ("putStr", prim1 pPutStr),
  ("putStrLn", prim1 pPutStrLn),
  ("ePutStr", prim1 pDiscard),
  ("ePutStrLn", prim1 pDiscard),
  ("byteBlockWriteStderr", prim1 pDiscard),
  ("stashRunStdout", prim1 pStashRunStdout),
  ("setAbortReport", prim2 pSetAbortReport),
  ("enableRunStdoutFlush", prim1 pEnableRunStdoutFlush),
  ("panic", prim1 pPanic),
  ("indexError", prim1 (s => runtimePanic EIndexOob (unString s))),
  ("indexErrorAt", prim1 pIndexErrorAt),
  ("indexErrorAtSite", prim2 pIndexErrorAtSite),
  ("panicAt", prim2 pPanicAt),
  ("sliceError", prim2 pSliceError),
  ("debugStringLit", prim1 pDebugStringLit),
  ("debugCharLit", prim1 pDebugCharLit),
  ("stringToFloat", prim1 pStringToFloat),
  ("charIsAlpha", prim1 (charPred charIsAlpha)),
  ("charIsSpace", prim1 (charPred charIsSpace)),
  ("charIsUpper", prim1 (charPred charIsUpper)),
  ("charIsLower", prim1 (charPred charIsLower)),
  ("charIsPunct", prim1 (charPred charIsPunct)),
  ("intMinBound", VInt intMinBound),
  ("intMaxBound", VInt intMaxBound),
  ("charMinBound", VChar (charToStr charMinBound)),
  ("charMaxBound", VChar (charToStr charMaxBound)),
  ("pi", VFloat pi),
  ("e", VFloat e),
  ("intBitsToFloat", prim1 pIntBitsToFloat),
  ("bytesToFloat64", prim2 pBytesToFloat64),
  ("floatToBytes64", prim1 pFloatToBytes64),
  ("hashInt", prim1 pHashInt),
  ("hashFloat", prim1 pHashFloat),
  ("hashString", prim1 pHashString),
  ("hashChar", prim1 pHashChar),
  ("hashBool", prim1 pHashBool),
  (fallthroughName, prim1 (_ => VFallthrough)),
]

-- What the program can ask about its own build.  `medaka check-policy`'s sample run
-- installs these too.
export
buildStampExterns : Unit -> List (String, Value e)
buildStampExterns _ = [
  ("buildFingerprint", prim1 pBuildFingerprint),
  ("buildCommit", prim1 pBuildCommit),
  ("buildDate", prim1 pBuildDate),
]

export
ioExternBindings : Unit -> List (String, Value <IO>)
ioExternBindings _ =
  buildStampExterns () ++ testCapableExterns () ++ ioHostExterns ()

-- What a running program has beyond `testCapableExterns`.
ioHostExterns : Unit -> List (String, Value <IO>)
ioHostExterns _ = [
  ("$withFileReadBound", scopedFileBound False),
  ("$withFileWriteBound", scopedFileBound True),
  -- Clock
  ("sleepMs", prim1 pSleepMsIO),
  -- File
  ("fileOpenReadRaw", grantedOpen False pFileOpenRead),
  ("fileOpenWriteRaw", grantedOpen True pFileOpenWrite),
  ("fileOpenAppendRaw", grantedOpen True pFileOpenAppend),
  ("fileReadRaw", grantedStream False pFileRead),
  ("fileWriteRaw", grantedStream True pFileWrite),
  ("fileWriteBlockRaw", grantedStream True pFileWriteBlock),
  ("fileSeekReadRaw", grantedStream False pFileSeekRead),
  ("fileSeekWriteRaw", grantedStream True pFileSeekWrite),
  ("fileCloseReadRaw", grantedStreamClose pFileCloseRead),
  ("fileCloseWriteRaw", grantedStreamClose pFileCloseWrite),
  ("readFile", granted1 False Follow pReadFile),
  ("readFileBytes", granted1 False Follow pReadFileBytes),
  ("readFileStartRaw", granted1 False Follow pReadFileStart),
  ("readFileBlockStartRaw", granted1 False Follow pReadFileBlockStart),
  ("readJobTakeRaw", prim1 pReadJobTake),
  ("readJobCancelRaw", prim1 pReadJobCancel),
  ("copyFileRaw", grantedCopy pCopyFile),
  ("hashFile", granted1 False Follow pHashFile),
  ("fileExists", granted1 False (Presence False) pFileExists),
  ("pathEntryExists", granted1 False (Presence True) pPathEntryExists),
  ("fileMode", granted1 False Follow pFileMode),
  ("isSymlink", granted1 False Inspect pIsSymlink),
  ("setFileMode", grantedEntry2 Inspect pSetFileMode),
  ("makeTempDir", prim1 pMakeTempDir),
  ("readLink", granted1 False Inspect pReadLink),
  ("createSymlink", grantedLink pCreateSymlink),
  ("setModifiedTime", granted2 pSetModifiedTime),
  ("canonicalizePath", granted1 False Follow pCanonicalizePath),
  ("listDir", granted1 False Follow pListDir),
  ("statFile", granted1 False Follow pStatFile),
  ("writeFile", granted2 pWriteFile),
  ("writeFileBytes", granted2 pWriteFileBytes),
  ("writeFileMode", granted3 pWriteFileMode),
  ("appendFile", granted2 pAppendFile),
  ("appendFileExceptStdout", granted2 pAppendFileExceptStdout),
  ("makeDir", granted1 True Entry pMakeDir),
  ("createPrivateEntryRaw", grantedEntry2 Entry pCreatePrivateEntry),
  ("removeFile", granted1 True Entry pRemoveFile),
  ("removeDir", granted1 True Entry pRemoveDir),
  ("rename", grantedPair pRename),
  ("renameLink", grantedPair pRenameLink),
  ("fsync", granted1 True Follow pFsync),
  -- Env
  ("args", prim1 pArgs),
  ("getEnv", prim1 pGetEnv),
  ("executablePath", prim1 pExecutablePath),
  ("currentDir", prim1 pCurrentDir),
  ("environment", prim1 pEnvironment),
  ("processIdRaw", prim1 pProcessId),
  ("hostNameRaw", prim1 pHostName),
  ("cpuCountRaw", prim1 pCpuCount),
  ("isTerminalFd", prim1 pIsTerminalFd),
  ("terminalWidthFd", prim1 pTerminalWidthFd),
  ("terminalHeightFd", prim1 pTerminalHeightFd),
  -- Stdin
  ("readLine", prim1 pReadLine),
  ("readLineOpt", prim1 pReadLineOpt),
  ("readAll", prim1 pReadAll),
  ("readAllBytes", prim1 pReadAllBytes),
  ("readExactly", prim1 pReadExactly),
  -- Stdout
  ("byteBlockWriteStdout", prim1 pByteBlockWriteStdoutIO),
  -- Entropy
  ("osEntropyBytes", prim1 pOsEntropyBytes),
  -- Process
  ("exit", prim1 pExit),
]

-- The part of a running program's externs that `medaka test` and `medaka repl` also
-- allow: the clock, the allocation count, standard error and the program's random
-- stream.  Both run many programs in one process, so `exit` is not among them (an
-- `exit 0` in one doctest would end the run as a success), nor is `sleepMs`, nor any
-- extern that reaches a file, the environment or standard input.
export
testCapableExterns : Unit -> List (String, Value <IO>)
testCapableExterns _ = [
  ("wallTimeSec", prim1 pWallTimeSecIO),
  ("monotonicSec", prim1 pMonotonicSecIO),
  ("allocBytes", prim1 pAllocBytesIO),
  ("ePutStr", prim1 pEPutStr),
  ("ePutStrLn", prim1 pEPutStrLn),
  ("byteBlockWriteStderr", prim1 pByteBlockWriteStderr),
  ("randomInt", prim2 (pRandomInt runRngDraw)),
  ("randomBool", prim1 (pRandomBool runRngDraw)),
  ("randomFloat", prim1 (pRandomFloat runRngDraw)),
  ("randomChar", prim1 (pRandomChar runRngDraw)),
  ("setSeed", prim1 (runSeeds (pSetSeed runRngRef))),
  ("randomState", prim1 runRandomState),
  ("restoreRandomState", prim1 (runSeeds (pRestoreRandomState runRngRef))),
]
# DESUGAR
(DUse false (UseGroup ("eval" "abort") ((mem "runtimePanic" false) (mem "pPanic" false) (mem "pIndexErrorAt" false) (mem "pIndexErrorAtSite" false) (mem "pPanicAt" false) (mem "pSliceError" false) (mem "pExit" false))))
(DUse false (UseGroup ("eval" "array_externs") ((mem "pRef" false) (mem "pSetRef" false) (mem "pArrayLength" false) (mem "pArrayFromList" false) (mem "pArrayGetUnsafe" false) (mem "pArrayMake" false) (mem "pArrayMakeWith" false) (mem "pArrayCopy" false) (mem "pArraySetUnsafe" false) (mem "pArrayFill" false) (mem "pArrayBlit" false) (mem "pByteBlockMake" false) (mem "pByteBlockLength" false) (mem "pByteBlockGetUnsafe" false) (mem "pByteBlockSetUnsafe" false) (mem "pByteBlockCopyUnsafe" false) (mem "pByteBlockBlit" false) (mem "pByteBlockFromIntArray" false) (mem "pByteBlockToIntArray" false) (mem "pByteBlockFromString" false) (mem "pSha256Native" false) (mem "pByteBlockToString" false))))
(DUse false (UseGroup ("eval" "confine") ((mem "granted1" false) (mem "granted2" false) (mem "granted3" false) (mem "grantedPair" false) (mem "grantedCopy" false) (mem "Confine" true) (mem "scopedFileBound" false) (mem "grantedEntry2" false) (mem "grantedLink" false))))
(DUse false (UseGroup ("eval" "expr") ((mem "apply" false))))
(DUse false (UseGroup ("eval" "file_externs") ((mem "pReadFile" false) (mem "pReadFileStart" false) (mem "pReadFileBlockStart" false) (mem "pReadJobTake" false) (mem "pReadJobCancel" false) (mem "pHashFile" false) (mem "pCopyFile" false) (mem "pReadFileBytes" false) (mem "pFileExists" false) (mem "pPathEntryExists" false) (mem "pFileMode" false) (mem "pIsSymlink" false) (mem "pSetFileMode" false) (mem "pMakeTempDir" false) (mem "pReadLink" false) (mem "pCreateSymlink" false) (mem "pSetModifiedTime" false) (mem "pCanonicalizePath" false) (mem "pListDir" false) (mem "pStatFile" false) (mem "pWriteFile" false) (mem "pWriteFileBytes" false) (mem "pWriteFileMode" false) (mem "pAppendFile" false) (mem "pAppendFileExceptStdout" false) (mem "pCreatePrivateEntry" false) (mem "pMakeDir" false) (mem "pRemoveFile" false) (mem "pRemoveDir" false) (mem "pRename" false) (mem "pRenameLink" false) (mem "pFsync" false))))
(DUse false (UseGroup ("eval" "file_streams") ((mem "grantedOpen" false) (mem "grantedStream" false) (mem "grantedStreamClose" false) (mem "pFileOpenRead" false) (mem "pFileOpenWrite" false) (mem "pFileOpenAppend" false) (mem "pFileRead" false) (mem "pFileWrite" false) (mem "pFileWriteBlock" false) (mem "pFileSeekRead" false) (mem "pFileSeekWrite" false) (mem "pFileCloseRead" false) (mem "pFileCloseWrite" false))))
(DUse false (UseGroup ("eval" "hash_externs") ((mem "pHashInt" false) (mem "pHashChar" false) (mem "pHashBool" false) (mem "pHashFloat" false) (mem "pHashString" false) (mem "pHashStringHex" false))))
(DUse false (UseGroup ("eval" "host_externs") ((mem "pWallTimeSec" false) (mem "pMonotonicSec" false) (mem "pSleepMs" false) (mem "pAllocBytes" false) (mem "pRegionEnter" false) (mem "pRegionLeave" false) (mem "pWallTimeSecIO" false) (mem "pMonotonicSecIO" false) (mem "pSleepMsIO" false) (mem "pAllocBytesIO" false) (mem "pArgs" false) (mem "pGetEnv" false) (mem "pExecutablePath" false) (mem "pCurrentDir" false) (mem "pEnvironment" false) (mem "pBuildTarget" false) (mem "pProcessId" false) (mem "pHostName" false) (mem "pCpuCount" false) (mem "pIsTerminalFd" false) (mem "pTerminalWidthFd" false) (mem "pTerminalHeightFd" false) (mem "pBuildFingerprint" false) (mem "pBuildCommit" false) (mem "pBuildDate" false) (mem "pReadLine" false) (mem "pReadLineOpt" false) (mem "pReadAll" false) (mem "pReadAllBytes" false) (mem "pReadExactly" false) (mem "pOsEntropyBytes" false))))
(DUse false (UseGroup ("eval" "marshal") ((mem "prim1" false) (mem "prim2" false) (mem "prim3" false) (mem "prim2" false) (mem "prim3" false) (mem "prim5" false) (mem "prim1" false) (mem "tokenErr" false) (mem "unString" false))))
(DUse false (UseGroup ("eval" "number_externs") ((mem "pIntToString" false) (mem "pBitAnd" false) (mem "pBitOr" false) (mem "pBitXor" false) (mem "pShiftLeft" false) (mem "pShiftRight" false) (mem "pBitNot" false) (mem "pTruncateBits" false) (mem "pU64Truncate" false) (mem "pU64TruncateToInt" false) (mem "pU64Bin" false) (mem "pU64Shift" false) (mem "pFixedToInt" false) (mem "pI32Truncate" false) (mem "pI64FromBits" false) (mem "pI64ToBits" false) (mem "pIntToFloat" false) (mem "pFloatToInt" false) (mem "pIntBitsToFloat" false) (mem "pBytesToFloat64" false) (mem "pFloatToBytes64" false) (mem "pFloatToString" false) (mem "pFloatToFixed" false) (mem "pFloatToSignificant" false) (mem "floatPrim" false) (mem "floatPrim2" false))))
(DUse false (UseGroup ("eval" "output") ((mem "pPutStr" false) (mem "pPutStrLn" false) (mem "pStashRunStdout" false) (mem "pSetAbortReport" false) (mem "pEnableRunStdoutFlush" false) (mem "pDiscard" false) (mem "pFlushStdout" false) (mem "pByteBlockWriteStdout" false) (mem "pByteBlockWriteStderr" false) (mem "pEPutStr" false) (mem "pEPutStrLn" false) (mem "pByteBlockWriteStdoutIO" false))))
(DUse false (UseGroup ("eval" "random_externs") ((mem "rngU64Ref" false) (mem "rngDraw" false) (mem "pRandomInt" false) (mem "pRandomBool" false) (mem "pRandomFloat" false) (mem "pRandomChar" false) (mem "pSetSeed" false) (mem "pRandomState" false) (mem "pRestoreRandomState" false) (mem "runRngRef" false) (mem "runRngDraw" false) (mem "runSeeds" false) (mem "runRandomState" false))))
(DUse false (UseGroup ("eval" "text_externs") ((mem "pDebugStringLit" false) (mem "pDebugCharLit" false) (mem "pStringToFloat" false) (mem "charPred" false) (mem "pCharToStr" false) (mem "pCharCode" false) (mem "pCharFromCode" false) (mem "pCharToUpper" false) (mem "pCharToLower" false) (mem "pStringLength" false) (mem "pStringByteLength" false) (mem "pStringConcat" false) (mem "pStringToChars" false) (mem "pStringFromChars" false) (mem "pStringToUtf8Bytes" false) (mem "pStringFromUtf8Bytes" false) (mem "pStringToUpper" false) (mem "pStringToLower" false) (mem "pStringCompare" false) (mem "pStringIndexOf" false) (mem "pStringStartsWith" false) (mem "pStringEndsWith" false) (mem "pStringCountOccurrences" false) (mem "pStringLastIndexOf" false) (mem "pStringToInt" false) (mem "pStringReverse" false) (mem "pStringJoin" false) (mem "pStringSlice" false) (mem "pStringCodepointAtByte" false) (mem "pStringFindBytesFrom" false) (mem "pStringSliceBytes" false))))
(DUse false (UseAlias ("eval" "u64_halves") "H"))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "fallthroughName" false) (mem "setRefName" false))))
(DTypeSig true "externBindings" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "externBindings" (PWild) (EListLit (ETuple (ELit (LString "appendFileExceptStdout")) (EApp (EVar "prim3") (ELam (PWild PWild PWild) (EApp (EApp (EVar "tokenErr") (ELit (LString "ENOSYS"))) (ELit (LString "file I/O unavailable")))))) (ETuple (ELit (LString "$withFileReadBound")) (EApp (EVar "prim2") (ELam (PWild (PVar "thunk")) (EApp (EApp (EVar "apply") (EVar "thunk")) (EVar "VUnit"))))) (ETuple (ELit (LString "$withFileWriteBound")) (EApp (EVar "prim2") (ELam (PWild (PVar "thunk")) (EApp (EApp (EVar "apply") (EVar "thunk")) (EVar "VUnit"))))) (ETuple (ELit (LString "$withExecBound")) (EApp (EVar "prim2") (ELam (PWild (PVar "thunk")) (EApp (EApp (EVar "apply") (EVar "thunk")) (EVar "VUnit"))))) (ETuple (ELit (LString "$withNetBound")) (EApp (EVar "prim2") (ELam (PWild (PVar "thunk")) (EApp (EApp (EVar "apply") (EVar "thunk")) (EVar "VUnit"))))) (ETuple (ELit (LString "randomInt")) (EApp (EVar "prim2") (EApp (EVar "pRandomInt") (EVar "rngDraw")))) (ETuple (ELit (LString "randomBool")) (EApp (EVar "prim1") (EApp (EVar "pRandomBool") (EVar "rngDraw")))) (ETuple (ELit (LString "randomFloat")) (EApp (EVar "prim1") (EApp (EVar "pRandomFloat") (EVar "rngDraw")))) (ETuple (ELit (LString "randomChar")) (EApp (EVar "prim1") (EApp (EVar "pRandomChar") (EVar "rngDraw")))) (ETuple (ELit (LString "setSeed")) (EApp (EVar "prim1") (EApp (EVar "pSetSeed") (EVar "rngU64Ref")))) (ETuple (ELit (LString "randomState")) (EApp (EVar "prim1") (EApp (EVar "pRandomState") (EVar "rngU64Ref")))) (ETuple (ELit (LString "restoreRandomState")) (EApp (EVar "prim1") (EApp (EVar "pRestoreRandomState") (EVar "rngU64Ref")))) (ETuple (ELit (LString "wallTimeSec")) (EApp (EVar "prim1") (EVar "pWallTimeSec"))) (ETuple (ELit (LString "monotonicSec")) (EApp (EVar "prim1") (EVar "pMonotonicSec"))) (ETuple (ELit (LString "sleepMs")) (EApp (EVar "prim1") (EVar "pSleepMs"))) (ETuple (ELit (LString "allocBytes")) (EApp (EVar "prim1") (EVar "pAllocBytes"))) (ETuple (ELit (LString "regionEnter")) (EApp (EVar "prim1") (EVar "pRegionEnter"))) (ETuple (ELit (LString "readFileStartRaw")) (EApp (EVar "prim2") (ELam (PWild PWild) (EApp (EApp (EVar "tokenErr") (ELit (LString "ENOSYS"))) (ELit (LString "file I/O unavailable")))))) (ETuple (ELit (LString "readFileBlockStartRaw")) (EApp (EVar "prim2") (ELam (PWild PWild) (EApp (EApp (EVar "tokenErr") (ELit (LString "ENOSYS"))) (ELit (LString "file I/O unavailable")))))) (ETuple (ELit (LString "readJobTakeRaw")) (EApp (EVar "prim1") (EVar "pReadJobTake"))) (ETuple (ELit (LString "readJobCancelRaw")) (EApp (EVar "prim1") (EVar "pReadJobCancel"))) (ETuple (ELit (LString "readJobWaitRaw")) (EApp (EVar "prim1") (ELam (PWild) (EApp (EVar "VInt") (ELit (LInt 0)))))) (ETuple (ELit (LString "poolRoomWaitRaw")) (EApp (EVar "prim1") (ELam (PWild) (EApp (EVar "VInt") (ELit (LInt 0)))))) (ETuple (ELit (LString "regionLeave")) (EApp (EVar "prim2") (EVar "pRegionLeave"))) (ETuple (ELit (LString "flushStdout")) (EApp (EVar "prim1") (EVar "pFlushStdout"))) (ETuple (ELit (LString "buildTarget")) (EApp (EVar "prim1") (EVar "pBuildTarget"))) (ETuple (ELit (LString "processIdRaw")) (EApp (EVar "prim1") (ELam (PWild) (EApp (EVar "VInt") (ELit (LInt 1)))))) (ETuple (ELit (LString "hostNameRaw")) (EApp (EVar "prim1") (ELam (PWild) (EApp (EVar "VString") (ELit (LString "localhost")))))) (ETuple (ELit (LString "cpuCountRaw")) (EApp (EVar "prim1") (ELam (PWild) (EApp (EVar "VInt") (ELit (LInt 1)))))) (ETuple (ELit (LString "isTerminalFd")) (EApp (EVar "prim1") (ELam (PWild) (EApp (EVar "VBool") (EVar "False"))))) (ETuple (ELit (LString "terminalWidthFd")) (EApp (EVar "prim1") (ELam (PWild) (EApp (EVar "VInt") (ELit (LInt 0)))))) (ETuple (ELit (LString "terminalHeightFd")) (EApp (EVar "prim1") (ELam (PWild) (EApp (EVar "VInt") (ELit (LInt 0)))))) (ETuple (ELit (LString "intToString")) (EApp (EVar "prim1") (EVar "pIntToString"))) (ETuple (ELit (LString "bitAnd")) (EApp (EVar "prim2") (EVar "pBitAnd"))) (ETuple (ELit (LString "bitOr")) (EApp (EVar "prim2") (EVar "pBitOr"))) (ETuple (ELit (LString "bitXor")) (EApp (EVar "prim2") (EVar "pBitXor"))) (ETuple (ELit (LString "shiftLeft")) (EApp (EVar "prim2") (EVar "pShiftLeft"))) (ETuple (ELit (LString "shiftRight")) (EApp (EVar "prim2") (EVar "pShiftRight"))) (ETuple (ELit (LString "bitNot")) (EApp (EVar "prim1") (EVar "pBitNot"))) (ETuple (ELit (LString "u8Truncate")) (EApp (EVar "prim1") (EApp (EVar "pTruncateBits") (ELit (LInt 255))))) (ETuple (ELit (LString "u8ToInt")) (EApp (EVar "prim1") (EVar "pFixedToInt"))) (ETuple (ELit (LString "u16Truncate")) (EApp (EVar "prim1") (EApp (EVar "pTruncateBits") (ELit (LInt 65535))))) (ETuple (ELit (LString "u16ToInt")) (EApp (EVar "prim1") (EVar "pFixedToInt"))) (ETuple (ELit (LString "u32Truncate")) (EApp (EVar "prim1") (EApp (EVar "pTruncateBits") (ELit (LInt 4294967295))))) (ETuple (ELit (LString "u32ToInt")) (EApp (EVar "prim1") (EVar "pFixedToInt"))) (ETuple (ELit (LString "u64Truncate")) (EApp (EVar "prim1") (EVar "pU64Truncate"))) (ETuple (ELit (LString "u64TruncateToInt")) (EApp (EVar "prim1") (EVar "pU64TruncateToInt"))) (ETuple (ELit (LString "u64BitAnd")) (EApp (EVar "prim2") (EApp (EVar "pU64Bin") (EVar "H.bitAndU64")))) (ETuple (ELit (LString "u64BitOr")) (EApp (EVar "prim2") (EApp (EVar "pU64Bin") (EVar "H.bitOrU64")))) (ETuple (ELit (LString "u64BitXor")) (EApp (EVar "prim2") (EApp (EVar "pU64Bin") (EVar "H.bitXorU64")))) (ETuple (ELit (LString "u64ShiftLeft")) (EApp (EVar "prim2") (EApp (EVar "pU64Shift") (EVar "H.shiftLeft64")))) (ETuple (ELit (LString "u64ShiftRight")) (EApp (EVar "prim2") (EApp (EVar "pU64Shift") (EVar "H.shiftRight64")))) (ETuple (ELit (LString "u64MulHigh")) (EApp (EVar "prim2") (EApp (EVar "pU64Bin") (EVar "H.mulHigh")))) (ETuple (ELit (LString "i32Truncate")) (EApp (EVar "prim1") (EVar "pI32Truncate"))) (ETuple (ELit (LString "i32ToInt")) (EApp (EVar "prim1") (EVar "pFixedToInt"))) (ETuple (ELit (LString "i64FromBits")) (EApp (EVar "prim1") (EVar "pI64FromBits"))) (ETuple (ELit (LString "i64ToBits")) (EApp (EVar "prim1") (EVar "pI64ToBits"))) (ETuple (ELit (LString "intBitAnd")) (EApp (EVar "prim2") (EVar "pBitAnd"))) (ETuple (ELit (LString "intBitOr")) (EApp (EVar "prim2") (EVar "pBitOr"))) (ETuple (ELit (LString "intBitXor")) (EApp (EVar "prim2") (EVar "pBitXor"))) (ETuple (ELit (LString "intBitNot")) (EApp (EVar "prim1") (EVar "pBitNot"))) (ETuple (ELit (LString "intShiftLeft")) (EApp (EVar "prim2") (EVar "pShiftLeft"))) (ETuple (ELit (LString "intShiftRight")) (EApp (EVar "prim2") (EVar "pShiftRight"))) (ETuple (ELit (LString "intToFloat")) (EApp (EVar "prim1") (EVar "pIntToFloat"))) (ETuple (ELit (LString "floatToInt")) (EApp (EVar "prim1") (EVar "pFloatToInt"))) (ETuple (ELit (LString "floatToString")) (EApp (EVar "prim1") (EVar "pFloatToString"))) (ETuple (ELit (LString "floatToFixed")) (EApp (EVar "prim2") (EVar "pFloatToFixed"))) (ETuple (ELit (LString "floatToSignificant")) (EApp (EVar "prim2") (EVar "pFloatToSignificant"))) (ETuple (ELit (LString "charToStr")) (EApp (EVar "prim1") (EVar "pCharToStr"))) (ETuple (ELit (LString "charCode")) (EApp (EVar "prim1") (EVar "pCharCode"))) (ETuple (ELit (LString "charFromCode")) (EApp (EVar "prim1") (EVar "pCharFromCode"))) (ETuple (ELit (LString "charToUpper")) (EApp (EVar "prim1") (EVar "pCharToUpper"))) (ETuple (ELit (LString "charToLower")) (EApp (EVar "prim1") (EVar "pCharToLower"))) (ETuple (ELit (LString "stringLength")) (EApp (EVar "prim1") (EVar "pStringLength"))) (ETuple (ELit (LString "stringByteLength")) (EApp (EVar "prim1") (EVar "pStringByteLength"))) (ETuple (ELit (LString "stringConcat")) (EApp (EVar "prim1") (EVar "pStringConcat"))) (ETuple (ELit (LString "stringToChars")) (EApp (EVar "prim1") (EVar "pStringToChars"))) (ETuple (ELit (LString "stringFromChars")) (EApp (EVar "prim1") (EVar "pStringFromChars"))) (ETuple (ELit (LString "stringToUtf8Bytes")) (EApp (EVar "prim1") (EVar "pStringToUtf8Bytes"))) (ETuple (ELit (LString "stringFromUtf8Bytes")) (EApp (EVar "prim1") (EVar "pStringFromUtf8Bytes"))) (ETuple (ELit (LString "floatRem")) (EApp (EVar "prim2") (EApp (EApp (EVar "floatPrim2") (ELit (LString "floatRem"))) (EVar "floatRem")))) (ETuple (ELit (LString "sqrt")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "sqrt"))) (EVar "sqrt")))) (ETuple (ELit (LString "cbrt")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "cbrt"))) (EVar "cbrt")))) (ETuple (ELit (LString "exp")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "exp"))) (EVar "exp")))) (ETuple (ELit (LString "log")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "log"))) (EVar "log")))) (ETuple (ELit (LString "log2")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "log2"))) (EVar "log2")))) (ETuple (ELit (LString "log10")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "log10"))) (EVar "log10")))) (ETuple (ELit (LString "sin")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "sin"))) (EVar "sin")))) (ETuple (ELit (LString "cos")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "cos"))) (EVar "cos")))) (ETuple (ELit (LString "tan")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "tan"))) (EVar "tan")))) (ETuple (ELit (LString "asin")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "asin"))) (EVar "asin")))) (ETuple (ELit (LString "acos")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "acos"))) (EVar "acos")))) (ETuple (ELit (LString "atan")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "atan"))) (EVar "atan")))) (ETuple (ELit (LString "sinh")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "sinh"))) (EVar "sinh")))) (ETuple (ELit (LString "cosh")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "cosh"))) (EVar "cosh")))) (ETuple (ELit (LString "tanh")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "tanh"))) (EVar "tanh")))) (ETuple (ELit (LString "floor")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "floor"))) (EVar "floor")))) (ETuple (ELit (LString "ceil")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "ceil"))) (EVar "ceil")))) (ETuple (ELit (LString "round")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "round"))) (EVar "round")))) (ETuple (ELit (LString "trunc")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "trunc"))) (EVar "trunc")))) (ETuple (ELit (LString "pow")) (EApp (EVar "prim2") (EApp (EApp (EVar "floatPrim2") (ELit (LString "pow"))) (EVar "pow")))) (ETuple (ELit (LString "atan2")) (EApp (EVar "prim2") (EApp (EApp (EVar "floatPrim2") (ELit (LString "atan2"))) (EVar "atan2")))) (ETuple (ELit (LString "hypot")) (EApp (EVar "prim2") (EApp (EApp (EVar "floatPrim2") (ELit (LString "hypot"))) (EVar "hypot")))) (ETuple (ELit (LString "stringToUpper")) (EApp (EVar "prim1") (EVar "pStringToUpper"))) (ETuple (ELit (LString "hashStringHex")) (EApp (EVar "prim1") (EVar "pHashStringHex"))) (ETuple (ELit (LString "stringToLower")) (EApp (EVar "prim1") (EVar "pStringToLower"))) (ETuple (ELit (LString "stringCompare")) (EApp (EVar "prim2") (EVar "pStringCompare"))) (ETuple (ELit (LString "stringIndexOf")) (EApp (EVar "prim2") (EVar "pStringIndexOf"))) (ETuple (ELit (LString "stringStartsWith")) (EApp (EVar "prim2") (EVar "pStringStartsWith"))) (ETuple (ELit (LString "stringEndsWith")) (EApp (EVar "prim2") (EVar "pStringEndsWith"))) (ETuple (ELit (LString "stringCountOccurrences")) (EApp (EVar "prim2") (EVar "pStringCountOccurrences"))) (ETuple (ELit (LString "stringLastIndexOf")) (EApp (EVar "prim2") (EVar "pStringLastIndexOf"))) (ETuple (ELit (LString "stringToInt")) (EApp (EVar "prim1") (EVar "pStringToInt"))) (ETuple (ELit (LString "stringReverse")) (EApp (EVar "prim1") (EVar "pStringReverse"))) (ETuple (ELit (LString "stringJoin")) (EApp (EVar "prim2") (EVar "pStringJoin"))) (ETuple (ELit (LString "stringSlice")) (EApp (EVar "prim3") (EVar "pStringSlice"))) (ETuple (ELit (LString "stringCodepointAtByte")) (EApp (EVar "prim2") (EVar "pStringCodepointAtByte"))) (ETuple (ELit (LString "stringFindBytesFrom")) (EApp (EVar "prim3") (EVar "pStringFindBytesFrom"))) (ETuple (ELit (LString "stringSliceBytes")) (EApp (EVar "prim3") (EVar "pStringSliceBytes"))) (ETuple (ELit (LString "arrayLength")) (EApp (EVar "prim1") (EVar "pArrayLength"))) (ETuple (ELit (LString "arrayFromList")) (EApp (EVar "prim1") (EVar "pArrayFromList"))) (ETuple (ELit (LString "arrayGetUnsafe")) (EApp (EVar "prim2") (EVar "pArrayGetUnsafe"))) (ETuple (ELit (LString "arrayMake")) (EApp (EVar "prim2") (EVar "pArrayMake"))) (ETuple (ELit (LString "arrayMakeWith")) (EApp (EVar "prim2") (EVar "pArrayMakeWith"))) (ETuple (ELit (LString "arrayCopy")) (EApp (EVar "prim1") (EVar "pArrayCopy"))) (ETuple (ELit (LString "arraySetUnsafe")) (EApp (EVar "prim3") (EVar "pArraySetUnsafe"))) (ETuple (ELit (LString "arrayBlit")) (EApp (EVar "prim5") (EVar "pArrayBlit"))) (ETuple (ELit (LString "arrayFill")) (EApp (EVar "prim2") (EVar "pArrayFill"))) (ETuple (ELit (LString "byteBlockMake")) (EApp (EVar "prim1") (EVar "pByteBlockMake"))) (ETuple (ELit (LString "byteBlockLength")) (EApp (EVar "prim1") (EVar "pByteBlockLength"))) (ETuple (ELit (LString "byteBlockGetUnsafe")) (EApp (EVar "prim2") (EVar "pByteBlockGetUnsafe"))) (ETuple (ELit (LString "byteBlockSetUnsafe")) (EApp (EVar "prim3") (EVar "pByteBlockSetUnsafe"))) (ETuple (ELit (LString "byteBlockCopyUnsafe")) (EApp (EVar "prim2") (EVar "pByteBlockCopyUnsafe"))) (ETuple (ELit (LString "byteBlockBlit")) (EApp (EVar "prim5") (EVar "pByteBlockBlit"))) (ETuple (ELit (LString "byteBlockFromIntArray")) (EApp (EVar "prim1") (EVar "pByteBlockFromIntArray"))) (ETuple (ELit (LString "byteBlockToIntArray")) (EApp (EVar "prim1") (EVar "pByteBlockToIntArray"))) (ETuple (ELit (LString "byteBlockFromString")) (EApp (EVar "prim1") (EVar "pByteBlockFromString"))) (ETuple (ELit (LString "sha256Native")) (EApp (EVar "prim1") (EVar "pSha256Native"))) (ETuple (ELit (LString "byteBlockToString")) (EApp (EVar "prim1") (EVar "pByteBlockToString"))) (ETuple (ELit (LString "byteBlockWriteStdout")) (EApp (EVar "prim1") (EVar "pByteBlockWriteStdout"))) (ETuple (ELit (LString "Ref")) (EApp (EVar "prim1") (EVar "pRef"))) (ETuple (ELit (LString "setRef")) (EApp (EVar "prim2") (EVar "pSetRef"))) (ETuple (EVar "setRefName") (EApp (EVar "prim2") (EVar "pSetRef"))) (ETuple (ELit (LString "putStr")) (EApp (EVar "prim1") (EVar "pPutStr"))) (ETuple (ELit (LString "putStrLn")) (EApp (EVar "prim1") (EVar "pPutStrLn"))) (ETuple (ELit (LString "ePutStr")) (EApp (EVar "prim1") (EVar "pDiscard"))) (ETuple (ELit (LString "ePutStrLn")) (EApp (EVar "prim1") (EVar "pDiscard"))) (ETuple (ELit (LString "byteBlockWriteStderr")) (EApp (EVar "prim1") (EVar "pDiscard"))) (ETuple (ELit (LString "stashRunStdout")) (EApp (EVar "prim1") (EVar "pStashRunStdout"))) (ETuple (ELit (LString "setAbortReport")) (EApp (EVar "prim2") (EVar "pSetAbortReport"))) (ETuple (ELit (LString "enableRunStdoutFlush")) (EApp (EVar "prim1") (EVar "pEnableRunStdoutFlush"))) (ETuple (ELit (LString "panic")) (EApp (EVar "prim1") (EVar "pPanic"))) (ETuple (ELit (LString "indexError")) (EApp (EVar "prim1") (ELam ((PVar "s")) (EApp (EApp (EVar "runtimePanic") (EVar "EIndexOob")) (EApp (EVar "unString") (EVar "s")))))) (ETuple (ELit (LString "indexErrorAt")) (EApp (EVar "prim1") (EVar "pIndexErrorAt"))) (ETuple (ELit (LString "indexErrorAtSite")) (EApp (EVar "prim2") (EVar "pIndexErrorAtSite"))) (ETuple (ELit (LString "panicAt")) (EApp (EVar "prim2") (EVar "pPanicAt"))) (ETuple (ELit (LString "sliceError")) (EApp (EVar "prim2") (EVar "pSliceError"))) (ETuple (ELit (LString "debugStringLit")) (EApp (EVar "prim1") (EVar "pDebugStringLit"))) (ETuple (ELit (LString "debugCharLit")) (EApp (EVar "prim1") (EVar "pDebugCharLit"))) (ETuple (ELit (LString "stringToFloat")) (EApp (EVar "prim1") (EVar "pStringToFloat"))) (ETuple (ELit (LString "charIsAlpha")) (EApp (EVar "prim1") (EApp (EVar "charPred") (EVar "charIsAlpha")))) (ETuple (ELit (LString "charIsSpace")) (EApp (EVar "prim1") (EApp (EVar "charPred") (EVar "charIsSpace")))) (ETuple (ELit (LString "charIsUpper")) (EApp (EVar "prim1") (EApp (EVar "charPred") (EVar "charIsUpper")))) (ETuple (ELit (LString "charIsLower")) (EApp (EVar "prim1") (EApp (EVar "charPred") (EVar "charIsLower")))) (ETuple (ELit (LString "charIsPunct")) (EApp (EVar "prim1") (EApp (EVar "charPred") (EVar "charIsPunct")))) (ETuple (ELit (LString "intMinBound")) (EApp (EVar "VInt") (EVar "intMinBound"))) (ETuple (ELit (LString "intMaxBound")) (EApp (EVar "VInt") (EVar "intMaxBound"))) (ETuple (ELit (LString "charMinBound")) (EApp (EVar "VChar") (EApp (EVar "charToStr") (EVar "charMinBound")))) (ETuple (ELit (LString "charMaxBound")) (EApp (EVar "VChar") (EApp (EVar "charToStr") (EVar "charMaxBound")))) (ETuple (ELit (LString "pi")) (EApp (EVar "VFloat") (EVar "pi"))) (ETuple (ELit (LString "e")) (EApp (EVar "VFloat") (EVar "e"))) (ETuple (ELit (LString "intBitsToFloat")) (EApp (EVar "prim1") (EVar "pIntBitsToFloat"))) (ETuple (ELit (LString "bytesToFloat64")) (EApp (EVar "prim2") (EVar "pBytesToFloat64"))) (ETuple (ELit (LString "floatToBytes64")) (EApp (EVar "prim1") (EVar "pFloatToBytes64"))) (ETuple (ELit (LString "hashInt")) (EApp (EVar "prim1") (EVar "pHashInt"))) (ETuple (ELit (LString "hashFloat")) (EApp (EVar "prim1") (EVar "pHashFloat"))) (ETuple (ELit (LString "hashString")) (EApp (EVar "prim1") (EVar "pHashString"))) (ETuple (ELit (LString "hashChar")) (EApp (EVar "prim1") (EVar "pHashChar"))) (ETuple (ELit (LString "hashBool")) (EApp (EVar "prim1") (EVar "pHashBool"))) (ETuple (EVar "fallthroughName") (EApp (EVar "prim1") (ELam (PWild) (EVar "VFallthrough"))))))
(DTypeSig true "buildStampExterns" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "buildStampExterns" (PWild) (EListLit (ETuple (ELit (LString "buildFingerprint")) (EApp (EVar "prim1") (EVar "pBuildFingerprint"))) (ETuple (ELit (LString "buildCommit")) (EApp (EVar "prim1") (EVar "pBuildCommit"))) (ETuple (ELit (LString "buildDate")) (EApp (EVar "prim1") (EVar "pBuildDate")))))
(DTypeSig true "ioExternBindings" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyRow ("IO") None))))))
(DFunDef false "ioExternBindings" (PWild) (EBinOp "++" (EBinOp "++" (EApp (EVar "buildStampExterns") (ELit LUnit)) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EApp (EVar "ioHostExterns") (ELit LUnit))))
(DTypeSig false "ioHostExterns" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyRow ("IO") None))))))
(DFunDef false "ioHostExterns" (PWild) (EListLit (ETuple (ELit (LString "$withFileReadBound")) (EApp (EVar "scopedFileBound") (EVar "False"))) (ETuple (ELit (LString "$withFileWriteBound")) (EApp (EVar "scopedFileBound") (EVar "True"))) (ETuple (ELit (LString "sleepMs")) (EApp (EVar "prim1") (EVar "pSleepMsIO"))) (ETuple (ELit (LString "fileOpenReadRaw")) (EApp (EApp (EVar "grantedOpen") (EVar "False")) (EVar "pFileOpenRead"))) (ETuple (ELit (LString "fileOpenWriteRaw")) (EApp (EApp (EVar "grantedOpen") (EVar "True")) (EVar "pFileOpenWrite"))) (ETuple (ELit (LString "fileOpenAppendRaw")) (EApp (EApp (EVar "grantedOpen") (EVar "True")) (EVar "pFileOpenAppend"))) (ETuple (ELit (LString "fileReadRaw")) (EApp (EApp (EVar "grantedStream") (EVar "False")) (EVar "pFileRead"))) (ETuple (ELit (LString "fileWriteRaw")) (EApp (EApp (EVar "grantedStream") (EVar "True")) (EVar "pFileWrite"))) (ETuple (ELit (LString "fileWriteBlockRaw")) (EApp (EApp (EVar "grantedStream") (EVar "True")) (EVar "pFileWriteBlock"))) (ETuple (ELit (LString "fileSeekReadRaw")) (EApp (EApp (EVar "grantedStream") (EVar "False")) (EVar "pFileSeekRead"))) (ETuple (ELit (LString "fileSeekWriteRaw")) (EApp (EApp (EVar "grantedStream") (EVar "True")) (EVar "pFileSeekWrite"))) (ETuple (ELit (LString "fileCloseReadRaw")) (EApp (EVar "grantedStreamClose") (EVar "pFileCloseRead"))) (ETuple (ELit (LString "fileCloseWriteRaw")) (EApp (EVar "grantedStreamClose") (EVar "pFileCloseWrite"))) (ETuple (ELit (LString "readFile")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Follow")) (EVar "pReadFile"))) (ETuple (ELit (LString "readFileBytes")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Follow")) (EVar "pReadFileBytes"))) (ETuple (ELit (LString "readFileStartRaw")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Follow")) (EVar "pReadFileStart"))) (ETuple (ELit (LString "readFileBlockStartRaw")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Follow")) (EVar "pReadFileBlockStart"))) (ETuple (ELit (LString "readJobTakeRaw")) (EApp (EVar "prim1") (EVar "pReadJobTake"))) (ETuple (ELit (LString "readJobCancelRaw")) (EApp (EVar "prim1") (EVar "pReadJobCancel"))) (ETuple (ELit (LString "copyFileRaw")) (EApp (EVar "grantedCopy") (EVar "pCopyFile"))) (ETuple (ELit (LString "hashFile")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Follow")) (EVar "pHashFile"))) (ETuple (ELit (LString "fileExists")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EApp (EVar "Presence") (EVar "False"))) (EVar "pFileExists"))) (ETuple (ELit (LString "pathEntryExists")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EApp (EVar "Presence") (EVar "True"))) (EVar "pPathEntryExists"))) (ETuple (ELit (LString "fileMode")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Follow")) (EVar "pFileMode"))) (ETuple (ELit (LString "isSymlink")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Inspect")) (EVar "pIsSymlink"))) (ETuple (ELit (LString "setFileMode")) (EApp (EApp (EVar "grantedEntry2") (EVar "Inspect")) (EVar "pSetFileMode"))) (ETuple (ELit (LString "makeTempDir")) (EApp (EVar "prim1") (EVar "pMakeTempDir"))) (ETuple (ELit (LString "readLink")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Inspect")) (EVar "pReadLink"))) (ETuple (ELit (LString "createSymlink")) (EApp (EVar "grantedLink") (EVar "pCreateSymlink"))) (ETuple (ELit (LString "setModifiedTime")) (EApp (EVar "granted2") (EVar "pSetModifiedTime"))) (ETuple (ELit (LString "canonicalizePath")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Follow")) (EVar "pCanonicalizePath"))) (ETuple (ELit (LString "listDir")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Follow")) (EVar "pListDir"))) (ETuple (ELit (LString "statFile")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Follow")) (EVar "pStatFile"))) (ETuple (ELit (LString "writeFile")) (EApp (EVar "granted2") (EVar "pWriteFile"))) (ETuple (ELit (LString "writeFileBytes")) (EApp (EVar "granted2") (EVar "pWriteFileBytes"))) (ETuple (ELit (LString "writeFileMode")) (EApp (EVar "granted3") (EVar "pWriteFileMode"))) (ETuple (ELit (LString "appendFile")) (EApp (EVar "granted2") (EVar "pAppendFile"))) (ETuple (ELit (LString "appendFileExceptStdout")) (EApp (EVar "granted2") (EVar "pAppendFileExceptStdout"))) (ETuple (ELit (LString "makeDir")) (EApp (EApp (EApp (EVar "granted1") (EVar "True")) (EVar "Entry")) (EVar "pMakeDir"))) (ETuple (ELit (LString "createPrivateEntryRaw")) (EApp (EApp (EVar "grantedEntry2") (EVar "Entry")) (EVar "pCreatePrivateEntry"))) (ETuple (ELit (LString "removeFile")) (EApp (EApp (EApp (EVar "granted1") (EVar "True")) (EVar "Entry")) (EVar "pRemoveFile"))) (ETuple (ELit (LString "removeDir")) (EApp (EApp (EApp (EVar "granted1") (EVar "True")) (EVar "Entry")) (EVar "pRemoveDir"))) (ETuple (ELit (LString "rename")) (EApp (EVar "grantedPair") (EVar "pRename"))) (ETuple (ELit (LString "renameLink")) (EApp (EVar "grantedPair") (EVar "pRenameLink"))) (ETuple (ELit (LString "fsync")) (EApp (EApp (EApp (EVar "granted1") (EVar "True")) (EVar "Follow")) (EVar "pFsync"))) (ETuple (ELit (LString "args")) (EApp (EVar "prim1") (EVar "pArgs"))) (ETuple (ELit (LString "getEnv")) (EApp (EVar "prim1") (EVar "pGetEnv"))) (ETuple (ELit (LString "executablePath")) (EApp (EVar "prim1") (EVar "pExecutablePath"))) (ETuple (ELit (LString "currentDir")) (EApp (EVar "prim1") (EVar "pCurrentDir"))) (ETuple (ELit (LString "environment")) (EApp (EVar "prim1") (EVar "pEnvironment"))) (ETuple (ELit (LString "processIdRaw")) (EApp (EVar "prim1") (EVar "pProcessId"))) (ETuple (ELit (LString "hostNameRaw")) (EApp (EVar "prim1") (EVar "pHostName"))) (ETuple (ELit (LString "cpuCountRaw")) (EApp (EVar "prim1") (EVar "pCpuCount"))) (ETuple (ELit (LString "isTerminalFd")) (EApp (EVar "prim1") (EVar "pIsTerminalFd"))) (ETuple (ELit (LString "terminalWidthFd")) (EApp (EVar "prim1") (EVar "pTerminalWidthFd"))) (ETuple (ELit (LString "terminalHeightFd")) (EApp (EVar "prim1") (EVar "pTerminalHeightFd"))) (ETuple (ELit (LString "readLine")) (EApp (EVar "prim1") (EVar "pReadLine"))) (ETuple (ELit (LString "readLineOpt")) (EApp (EVar "prim1") (EVar "pReadLineOpt"))) (ETuple (ELit (LString "readAll")) (EApp (EVar "prim1") (EVar "pReadAll"))) (ETuple (ELit (LString "readAllBytes")) (EApp (EVar "prim1") (EVar "pReadAllBytes"))) (ETuple (ELit (LString "readExactly")) (EApp (EVar "prim1") (EVar "pReadExactly"))) (ETuple (ELit (LString "byteBlockWriteStdout")) (EApp (EVar "prim1") (EVar "pByteBlockWriteStdoutIO"))) (ETuple (ELit (LString "osEntropyBytes")) (EApp (EVar "prim1") (EVar "pOsEntropyBytes"))) (ETuple (ELit (LString "exit")) (EApp (EVar "prim1") (EVar "pExit")))))
(DTypeSig true "testCapableExterns" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyRow ("IO") None))))))
(DFunDef false "testCapableExterns" (PWild) (EListLit (ETuple (ELit (LString "wallTimeSec")) (EApp (EVar "prim1") (EVar "pWallTimeSecIO"))) (ETuple (ELit (LString "monotonicSec")) (EApp (EVar "prim1") (EVar "pMonotonicSecIO"))) (ETuple (ELit (LString "allocBytes")) (EApp (EVar "prim1") (EVar "pAllocBytesIO"))) (ETuple (ELit (LString "ePutStr")) (EApp (EVar "prim1") (EVar "pEPutStr"))) (ETuple (ELit (LString "ePutStrLn")) (EApp (EVar "prim1") (EVar "pEPutStrLn"))) (ETuple (ELit (LString "byteBlockWriteStderr")) (EApp (EVar "prim1") (EVar "pByteBlockWriteStderr"))) (ETuple (ELit (LString "randomInt")) (EApp (EVar "prim2") (EApp (EVar "pRandomInt") (EVar "runRngDraw")))) (ETuple (ELit (LString "randomBool")) (EApp (EVar "prim1") (EApp (EVar "pRandomBool") (EVar "runRngDraw")))) (ETuple (ELit (LString "randomFloat")) (EApp (EVar "prim1") (EApp (EVar "pRandomFloat") (EVar "runRngDraw")))) (ETuple (ELit (LString "randomChar")) (EApp (EVar "prim1") (EApp (EVar "pRandomChar") (EVar "runRngDraw")))) (ETuple (ELit (LString "setSeed")) (EApp (EVar "prim1") (EApp (EVar "runSeeds") (EApp (EVar "pSetSeed") (EVar "runRngRef"))))) (ETuple (ELit (LString "randomState")) (EApp (EVar "prim1") (EVar "runRandomState"))) (ETuple (ELit (LString "restoreRandomState")) (EApp (EVar "prim1") (EApp (EVar "runSeeds") (EApp (EVar "pRestoreRandomState") (EVar "runRngRef")))))))
# MARK
(DUse false (UseGroup ("eval" "abort") ((mem "runtimePanic" false) (mem "pPanic" false) (mem "pIndexErrorAt" false) (mem "pIndexErrorAtSite" false) (mem "pPanicAt" false) (mem "pSliceError" false) (mem "pExit" false))))
(DUse false (UseGroup ("eval" "array_externs") ((mem "pRef" false) (mem "pSetRef" false) (mem "pArrayLength" false) (mem "pArrayFromList" false) (mem "pArrayGetUnsafe" false) (mem "pArrayMake" false) (mem "pArrayMakeWith" false) (mem "pArrayCopy" false) (mem "pArraySetUnsafe" false) (mem "pArrayFill" false) (mem "pArrayBlit" false) (mem "pByteBlockMake" false) (mem "pByteBlockLength" false) (mem "pByteBlockGetUnsafe" false) (mem "pByteBlockSetUnsafe" false) (mem "pByteBlockCopyUnsafe" false) (mem "pByteBlockBlit" false) (mem "pByteBlockFromIntArray" false) (mem "pByteBlockToIntArray" false) (mem "pByteBlockFromString" false) (mem "pSha256Native" false) (mem "pByteBlockToString" false))))
(DUse false (UseGroup ("eval" "confine") ((mem "granted1" false) (mem "granted2" false) (mem "granted3" false) (mem "grantedPair" false) (mem "grantedCopy" false) (mem "Confine" true) (mem "scopedFileBound" false) (mem "grantedEntry2" false) (mem "grantedLink" false))))
(DUse false (UseGroup ("eval" "expr") ((mem "apply" false))))
(DUse false (UseGroup ("eval" "file_externs") ((mem "pReadFile" false) (mem "pReadFileStart" false) (mem "pReadFileBlockStart" false) (mem "pReadJobTake" false) (mem "pReadJobCancel" false) (mem "pHashFile" false) (mem "pCopyFile" false) (mem "pReadFileBytes" false) (mem "pFileExists" false) (mem "pPathEntryExists" false) (mem "pFileMode" false) (mem "pIsSymlink" false) (mem "pSetFileMode" false) (mem "pMakeTempDir" false) (mem "pReadLink" false) (mem "pCreateSymlink" false) (mem "pSetModifiedTime" false) (mem "pCanonicalizePath" false) (mem "pListDir" false) (mem "pStatFile" false) (mem "pWriteFile" false) (mem "pWriteFileBytes" false) (mem "pWriteFileMode" false) (mem "pAppendFile" false) (mem "pAppendFileExceptStdout" false) (mem "pCreatePrivateEntry" false) (mem "pMakeDir" false) (mem "pRemoveFile" false) (mem "pRemoveDir" false) (mem "pRename" false) (mem "pRenameLink" false) (mem "pFsync" false))))
(DUse false (UseGroup ("eval" "file_streams") ((mem "grantedOpen" false) (mem "grantedStream" false) (mem "grantedStreamClose" false) (mem "pFileOpenRead" false) (mem "pFileOpenWrite" false) (mem "pFileOpenAppend" false) (mem "pFileRead" false) (mem "pFileWrite" false) (mem "pFileWriteBlock" false) (mem "pFileSeekRead" false) (mem "pFileSeekWrite" false) (mem "pFileCloseRead" false) (mem "pFileCloseWrite" false))))
(DUse false (UseGroup ("eval" "hash_externs") ((mem "pHashInt" false) (mem "pHashChar" false) (mem "pHashBool" false) (mem "pHashFloat" false) (mem "pHashString" false) (mem "pHashStringHex" false))))
(DUse false (UseGroup ("eval" "host_externs") ((mem "pWallTimeSec" false) (mem "pMonotonicSec" false) (mem "pSleepMs" false) (mem "pAllocBytes" false) (mem "pRegionEnter" false) (mem "pRegionLeave" false) (mem "pWallTimeSecIO" false) (mem "pMonotonicSecIO" false) (mem "pSleepMsIO" false) (mem "pAllocBytesIO" false) (mem "pArgs" false) (mem "pGetEnv" false) (mem "pExecutablePath" false) (mem "pCurrentDir" false) (mem "pEnvironment" false) (mem "pBuildTarget" false) (mem "pProcessId" false) (mem "pHostName" false) (mem "pCpuCount" false) (mem "pIsTerminalFd" false) (mem "pTerminalWidthFd" false) (mem "pTerminalHeightFd" false) (mem "pBuildFingerprint" false) (mem "pBuildCommit" false) (mem "pBuildDate" false) (mem "pReadLine" false) (mem "pReadLineOpt" false) (mem "pReadAll" false) (mem "pReadAllBytes" false) (mem "pReadExactly" false) (mem "pOsEntropyBytes" false))))
(DUse false (UseGroup ("eval" "marshal") ((mem "prim1" false) (mem "prim2" false) (mem "prim3" false) (mem "prim2" false) (mem "prim3" false) (mem "prim5" false) (mem "prim1" false) (mem "tokenErr" false) (mem "unString" false))))
(DUse false (UseGroup ("eval" "number_externs") ((mem "pIntToString" false) (mem "pBitAnd" false) (mem "pBitOr" false) (mem "pBitXor" false) (mem "pShiftLeft" false) (mem "pShiftRight" false) (mem "pBitNot" false) (mem "pTruncateBits" false) (mem "pU64Truncate" false) (mem "pU64TruncateToInt" false) (mem "pU64Bin" false) (mem "pU64Shift" false) (mem "pFixedToInt" false) (mem "pI32Truncate" false) (mem "pI64FromBits" false) (mem "pI64ToBits" false) (mem "pIntToFloat" false) (mem "pFloatToInt" false) (mem "pIntBitsToFloat" false) (mem "pBytesToFloat64" false) (mem "pFloatToBytes64" false) (mem "pFloatToString" false) (mem "pFloatToFixed" false) (mem "pFloatToSignificant" false) (mem "floatPrim" false) (mem "floatPrim2" false))))
(DUse false (UseGroup ("eval" "output") ((mem "pPutStr" false) (mem "pPutStrLn" false) (mem "pStashRunStdout" false) (mem "pSetAbortReport" false) (mem "pEnableRunStdoutFlush" false) (mem "pDiscard" false) (mem "pFlushStdout" false) (mem "pByteBlockWriteStdout" false) (mem "pByteBlockWriteStderr" false) (mem "pEPutStr" false) (mem "pEPutStrLn" false) (mem "pByteBlockWriteStdoutIO" false))))
(DUse false (UseGroup ("eval" "random_externs") ((mem "rngU64Ref" false) (mem "rngDraw" false) (mem "pRandomInt" false) (mem "pRandomBool" false) (mem "pRandomFloat" false) (mem "pRandomChar" false) (mem "pSetSeed" false) (mem "pRandomState" false) (mem "pRestoreRandomState" false) (mem "runRngRef" false) (mem "runRngDraw" false) (mem "runSeeds" false) (mem "runRandomState" false))))
(DUse false (UseGroup ("eval" "text_externs") ((mem "pDebugStringLit" false) (mem "pDebugCharLit" false) (mem "pStringToFloat" false) (mem "charPred" false) (mem "pCharToStr" false) (mem "pCharCode" false) (mem "pCharFromCode" false) (mem "pCharToUpper" false) (mem "pCharToLower" false) (mem "pStringLength" false) (mem "pStringByteLength" false) (mem "pStringConcat" false) (mem "pStringToChars" false) (mem "pStringFromChars" false) (mem "pStringToUtf8Bytes" false) (mem "pStringFromUtf8Bytes" false) (mem "pStringToUpper" false) (mem "pStringToLower" false) (mem "pStringCompare" false) (mem "pStringIndexOf" false) (mem "pStringStartsWith" false) (mem "pStringEndsWith" false) (mem "pStringCountOccurrences" false) (mem "pStringLastIndexOf" false) (mem "pStringToInt" false) (mem "pStringReverse" false) (mem "pStringJoin" false) (mem "pStringSlice" false) (mem "pStringCodepointAtByte" false) (mem "pStringFindBytesFrom" false) (mem "pStringSliceBytes" false))))
(DUse false (UseAlias ("eval" "u64_halves") "H"))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "fallthroughName" false) (mem "setRefName" false))))
(DTypeSig true "externBindings" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "externBindings" (PWild) (EListLit (ETuple (ELit (LString "appendFileExceptStdout")) (EApp (EVar "prim3") (ELam (PWild PWild PWild) (EApp (EApp (EVar "tokenErr") (ELit (LString "ENOSYS"))) (ELit (LString "file I/O unavailable")))))) (ETuple (ELit (LString "$withFileReadBound")) (EApp (EVar "prim2") (ELam (PWild (PVar "thunk")) (EApp (EApp (EVar "apply") (EVar "thunk")) (EVar "VUnit"))))) (ETuple (ELit (LString "$withFileWriteBound")) (EApp (EVar "prim2") (ELam (PWild (PVar "thunk")) (EApp (EApp (EVar "apply") (EVar "thunk")) (EVar "VUnit"))))) (ETuple (ELit (LString "$withExecBound")) (EApp (EVar "prim2") (ELam (PWild (PVar "thunk")) (EApp (EApp (EVar "apply") (EVar "thunk")) (EVar "VUnit"))))) (ETuple (ELit (LString "$withNetBound")) (EApp (EVar "prim2") (ELam (PWild (PVar "thunk")) (EApp (EApp (EVar "apply") (EVar "thunk")) (EVar "VUnit"))))) (ETuple (ELit (LString "randomInt")) (EApp (EVar "prim2") (EApp (EVar "pRandomInt") (EVar "rngDraw")))) (ETuple (ELit (LString "randomBool")) (EApp (EVar "prim1") (EApp (EVar "pRandomBool") (EVar "rngDraw")))) (ETuple (ELit (LString "randomFloat")) (EApp (EVar "prim1") (EApp (EVar "pRandomFloat") (EVar "rngDraw")))) (ETuple (ELit (LString "randomChar")) (EApp (EVar "prim1") (EApp (EVar "pRandomChar") (EVar "rngDraw")))) (ETuple (ELit (LString "setSeed")) (EApp (EVar "prim1") (EApp (EVar "pSetSeed") (EVar "rngU64Ref")))) (ETuple (ELit (LString "randomState")) (EApp (EVar "prim1") (EApp (EVar "pRandomState") (EVar "rngU64Ref")))) (ETuple (ELit (LString "restoreRandomState")) (EApp (EVar "prim1") (EApp (EVar "pRestoreRandomState") (EVar "rngU64Ref")))) (ETuple (ELit (LString "wallTimeSec")) (EApp (EVar "prim1") (EVar "pWallTimeSec"))) (ETuple (ELit (LString "monotonicSec")) (EApp (EVar "prim1") (EVar "pMonotonicSec"))) (ETuple (ELit (LString "sleepMs")) (EApp (EVar "prim1") (EVar "pSleepMs"))) (ETuple (ELit (LString "allocBytes")) (EApp (EVar "prim1") (EVar "pAllocBytes"))) (ETuple (ELit (LString "regionEnter")) (EApp (EVar "prim1") (EVar "pRegionEnter"))) (ETuple (ELit (LString "readFileStartRaw")) (EApp (EVar "prim2") (ELam (PWild PWild) (EApp (EApp (EVar "tokenErr") (ELit (LString "ENOSYS"))) (ELit (LString "file I/O unavailable")))))) (ETuple (ELit (LString "readFileBlockStartRaw")) (EApp (EVar "prim2") (ELam (PWild PWild) (EApp (EApp (EVar "tokenErr") (ELit (LString "ENOSYS"))) (ELit (LString "file I/O unavailable")))))) (ETuple (ELit (LString "readJobTakeRaw")) (EApp (EVar "prim1") (EVar "pReadJobTake"))) (ETuple (ELit (LString "readJobCancelRaw")) (EApp (EVar "prim1") (EVar "pReadJobCancel"))) (ETuple (ELit (LString "readJobWaitRaw")) (EApp (EVar "prim1") (ELam (PWild) (EApp (EVar "VInt") (ELit (LInt 0)))))) (ETuple (ELit (LString "poolRoomWaitRaw")) (EApp (EVar "prim1") (ELam (PWild) (EApp (EVar "VInt") (ELit (LInt 0)))))) (ETuple (ELit (LString "regionLeave")) (EApp (EVar "prim2") (EVar "pRegionLeave"))) (ETuple (ELit (LString "flushStdout")) (EApp (EVar "prim1") (EVar "pFlushStdout"))) (ETuple (ELit (LString "buildTarget")) (EApp (EVar "prim1") (EVar "pBuildTarget"))) (ETuple (ELit (LString "processIdRaw")) (EApp (EVar "prim1") (ELam (PWild) (EApp (EVar "VInt") (ELit (LInt 1)))))) (ETuple (ELit (LString "hostNameRaw")) (EApp (EVar "prim1") (ELam (PWild) (EApp (EVar "VString") (ELit (LString "localhost")))))) (ETuple (ELit (LString "cpuCountRaw")) (EApp (EVar "prim1") (ELam (PWild) (EApp (EVar "VInt") (ELit (LInt 1)))))) (ETuple (ELit (LString "isTerminalFd")) (EApp (EVar "prim1") (ELam (PWild) (EApp (EVar "VBool") (EVar "False"))))) (ETuple (ELit (LString "terminalWidthFd")) (EApp (EVar "prim1") (ELam (PWild) (EApp (EVar "VInt") (ELit (LInt 0)))))) (ETuple (ELit (LString "terminalHeightFd")) (EApp (EVar "prim1") (ELam (PWild) (EApp (EVar "VInt") (ELit (LInt 0)))))) (ETuple (ELit (LString "intToString")) (EApp (EVar "prim1") (EVar "pIntToString"))) (ETuple (ELit (LString "bitAnd")) (EApp (EVar "prim2") (EVar "pBitAnd"))) (ETuple (ELit (LString "bitOr")) (EApp (EVar "prim2") (EVar "pBitOr"))) (ETuple (ELit (LString "bitXor")) (EApp (EVar "prim2") (EVar "pBitXor"))) (ETuple (ELit (LString "shiftLeft")) (EApp (EVar "prim2") (EVar "pShiftLeft"))) (ETuple (ELit (LString "shiftRight")) (EApp (EVar "prim2") (EVar "pShiftRight"))) (ETuple (ELit (LString "bitNot")) (EApp (EVar "prim1") (EVar "pBitNot"))) (ETuple (ELit (LString "u8Truncate")) (EApp (EVar "prim1") (EApp (EVar "pTruncateBits") (ELit (LInt 255))))) (ETuple (ELit (LString "u8ToInt")) (EApp (EVar "prim1") (EVar "pFixedToInt"))) (ETuple (ELit (LString "u16Truncate")) (EApp (EVar "prim1") (EApp (EVar "pTruncateBits") (ELit (LInt 65535))))) (ETuple (ELit (LString "u16ToInt")) (EApp (EVar "prim1") (EVar "pFixedToInt"))) (ETuple (ELit (LString "u32Truncate")) (EApp (EVar "prim1") (EApp (EVar "pTruncateBits") (ELit (LInt 4294967295))))) (ETuple (ELit (LString "u32ToInt")) (EApp (EVar "prim1") (EVar "pFixedToInt"))) (ETuple (ELit (LString "u64Truncate")) (EApp (EVar "prim1") (EVar "pU64Truncate"))) (ETuple (ELit (LString "u64TruncateToInt")) (EApp (EVar "prim1") (EVar "pU64TruncateToInt"))) (ETuple (ELit (LString "u64BitAnd")) (EApp (EVar "prim2") (EApp (EVar "pU64Bin") (EVar "H.bitAndU64")))) (ETuple (ELit (LString "u64BitOr")) (EApp (EVar "prim2") (EApp (EVar "pU64Bin") (EVar "H.bitOrU64")))) (ETuple (ELit (LString "u64BitXor")) (EApp (EVar "prim2") (EApp (EVar "pU64Bin") (EVar "H.bitXorU64")))) (ETuple (ELit (LString "u64ShiftLeft")) (EApp (EVar "prim2") (EApp (EVar "pU64Shift") (EVar "H.shiftLeft64")))) (ETuple (ELit (LString "u64ShiftRight")) (EApp (EVar "prim2") (EApp (EVar "pU64Shift") (EVar "H.shiftRight64")))) (ETuple (ELit (LString "u64MulHigh")) (EApp (EVar "prim2") (EApp (EVar "pU64Bin") (EVar "H.mulHigh")))) (ETuple (ELit (LString "i32Truncate")) (EApp (EVar "prim1") (EVar "pI32Truncate"))) (ETuple (ELit (LString "i32ToInt")) (EApp (EVar "prim1") (EVar "pFixedToInt"))) (ETuple (ELit (LString "i64FromBits")) (EApp (EVar "prim1") (EVar "pI64FromBits"))) (ETuple (ELit (LString "i64ToBits")) (EApp (EVar "prim1") (EVar "pI64ToBits"))) (ETuple (ELit (LString "intBitAnd")) (EApp (EVar "prim2") (EVar "pBitAnd"))) (ETuple (ELit (LString "intBitOr")) (EApp (EVar "prim2") (EVar "pBitOr"))) (ETuple (ELit (LString "intBitXor")) (EApp (EVar "prim2") (EVar "pBitXor"))) (ETuple (ELit (LString "intBitNot")) (EApp (EVar "prim1") (EVar "pBitNot"))) (ETuple (ELit (LString "intShiftLeft")) (EApp (EVar "prim2") (EVar "pShiftLeft"))) (ETuple (ELit (LString "intShiftRight")) (EApp (EVar "prim2") (EVar "pShiftRight"))) (ETuple (ELit (LString "intToFloat")) (EApp (EVar "prim1") (EVar "pIntToFloat"))) (ETuple (ELit (LString "floatToInt")) (EApp (EVar "prim1") (EVar "pFloatToInt"))) (ETuple (ELit (LString "floatToString")) (EApp (EVar "prim1") (EVar "pFloatToString"))) (ETuple (ELit (LString "floatToFixed")) (EApp (EVar "prim2") (EVar "pFloatToFixed"))) (ETuple (ELit (LString "floatToSignificant")) (EApp (EVar "prim2") (EVar "pFloatToSignificant"))) (ETuple (ELit (LString "charToStr")) (EApp (EVar "prim1") (EVar "pCharToStr"))) (ETuple (ELit (LString "charCode")) (EApp (EVar "prim1") (EVar "pCharCode"))) (ETuple (ELit (LString "charFromCode")) (EApp (EVar "prim1") (EVar "pCharFromCode"))) (ETuple (ELit (LString "charToUpper")) (EApp (EVar "prim1") (EVar "pCharToUpper"))) (ETuple (ELit (LString "charToLower")) (EApp (EVar "prim1") (EVar "pCharToLower"))) (ETuple (ELit (LString "stringLength")) (EApp (EVar "prim1") (EVar "pStringLength"))) (ETuple (ELit (LString "stringByteLength")) (EApp (EVar "prim1") (EVar "pStringByteLength"))) (ETuple (ELit (LString "stringConcat")) (EApp (EVar "prim1") (EVar "pStringConcat"))) (ETuple (ELit (LString "stringToChars")) (EApp (EVar "prim1") (EVar "pStringToChars"))) (ETuple (ELit (LString "stringFromChars")) (EApp (EVar "prim1") (EVar "pStringFromChars"))) (ETuple (ELit (LString "stringToUtf8Bytes")) (EApp (EVar "prim1") (EVar "pStringToUtf8Bytes"))) (ETuple (ELit (LString "stringFromUtf8Bytes")) (EApp (EVar "prim1") (EVar "pStringFromUtf8Bytes"))) (ETuple (ELit (LString "floatRem")) (EApp (EVar "prim2") (EApp (EApp (EVar "floatPrim2") (ELit (LString "floatRem"))) (EVar "floatRem")))) (ETuple (ELit (LString "sqrt")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "sqrt"))) (EVar "sqrt")))) (ETuple (ELit (LString "cbrt")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "cbrt"))) (EVar "cbrt")))) (ETuple (ELit (LString "exp")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "exp"))) (EVar "exp")))) (ETuple (ELit (LString "log")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "log"))) (EVar "log")))) (ETuple (ELit (LString "log2")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "log2"))) (EVar "log2")))) (ETuple (ELit (LString "log10")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "log10"))) (EVar "log10")))) (ETuple (ELit (LString "sin")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "sin"))) (EVar "sin")))) (ETuple (ELit (LString "cos")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "cos"))) (EVar "cos")))) (ETuple (ELit (LString "tan")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "tan"))) (EVar "tan")))) (ETuple (ELit (LString "asin")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "asin"))) (EVar "asin")))) (ETuple (ELit (LString "acos")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "acos"))) (EVar "acos")))) (ETuple (ELit (LString "atan")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "atan"))) (EVar "atan")))) (ETuple (ELit (LString "sinh")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "sinh"))) (EVar "sinh")))) (ETuple (ELit (LString "cosh")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "cosh"))) (EVar "cosh")))) (ETuple (ELit (LString "tanh")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "tanh"))) (EVar "tanh")))) (ETuple (ELit (LString "floor")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "floor"))) (EVar "floor")))) (ETuple (ELit (LString "ceil")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "ceil"))) (EVar "ceil")))) (ETuple (ELit (LString "round")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "round"))) (EVar "round")))) (ETuple (ELit (LString "trunc")) (EApp (EVar "prim1") (EApp (EApp (EVar "floatPrim") (ELit (LString "trunc"))) (EVar "trunc")))) (ETuple (ELit (LString "pow")) (EApp (EVar "prim2") (EApp (EApp (EVar "floatPrim2") (ELit (LString "pow"))) (EVar "pow")))) (ETuple (ELit (LString "atan2")) (EApp (EVar "prim2") (EApp (EApp (EVar "floatPrim2") (ELit (LString "atan2"))) (EVar "atan2")))) (ETuple (ELit (LString "hypot")) (EApp (EVar "prim2") (EApp (EApp (EVar "floatPrim2") (ELit (LString "hypot"))) (EVar "hypot")))) (ETuple (ELit (LString "stringToUpper")) (EApp (EVar "prim1") (EVar "pStringToUpper"))) (ETuple (ELit (LString "hashStringHex")) (EApp (EVar "prim1") (EVar "pHashStringHex"))) (ETuple (ELit (LString "stringToLower")) (EApp (EVar "prim1") (EVar "pStringToLower"))) (ETuple (ELit (LString "stringCompare")) (EApp (EVar "prim2") (EVar "pStringCompare"))) (ETuple (ELit (LString "stringIndexOf")) (EApp (EVar "prim2") (EVar "pStringIndexOf"))) (ETuple (ELit (LString "stringStartsWith")) (EApp (EVar "prim2") (EVar "pStringStartsWith"))) (ETuple (ELit (LString "stringEndsWith")) (EApp (EVar "prim2") (EVar "pStringEndsWith"))) (ETuple (ELit (LString "stringCountOccurrences")) (EApp (EVar "prim2") (EVar "pStringCountOccurrences"))) (ETuple (ELit (LString "stringLastIndexOf")) (EApp (EVar "prim2") (EVar "pStringLastIndexOf"))) (ETuple (ELit (LString "stringToInt")) (EApp (EVar "prim1") (EVar "pStringToInt"))) (ETuple (ELit (LString "stringReverse")) (EApp (EVar "prim1") (EVar "pStringReverse"))) (ETuple (ELit (LString "stringJoin")) (EApp (EVar "prim2") (EVar "pStringJoin"))) (ETuple (ELit (LString "stringSlice")) (EApp (EVar "prim3") (EVar "pStringSlice"))) (ETuple (ELit (LString "stringCodepointAtByte")) (EApp (EVar "prim2") (EVar "pStringCodepointAtByte"))) (ETuple (ELit (LString "stringFindBytesFrom")) (EApp (EVar "prim3") (EVar "pStringFindBytesFrom"))) (ETuple (ELit (LString "stringSliceBytes")) (EApp (EVar "prim3") (EVar "pStringSliceBytes"))) (ETuple (ELit (LString "arrayLength")) (EApp (EVar "prim1") (EVar "pArrayLength"))) (ETuple (ELit (LString "arrayFromList")) (EApp (EVar "prim1") (EVar "pArrayFromList"))) (ETuple (ELit (LString "arrayGetUnsafe")) (EApp (EVar "prim2") (EVar "pArrayGetUnsafe"))) (ETuple (ELit (LString "arrayMake")) (EApp (EVar "prim2") (EVar "pArrayMake"))) (ETuple (ELit (LString "arrayMakeWith")) (EApp (EVar "prim2") (EVar "pArrayMakeWith"))) (ETuple (ELit (LString "arrayCopy")) (EApp (EVar "prim1") (EVar "pArrayCopy"))) (ETuple (ELit (LString "arraySetUnsafe")) (EApp (EVar "prim3") (EVar "pArraySetUnsafe"))) (ETuple (ELit (LString "arrayBlit")) (EApp (EVar "prim5") (EVar "pArrayBlit"))) (ETuple (ELit (LString "arrayFill")) (EApp (EVar "prim2") (EVar "pArrayFill"))) (ETuple (ELit (LString "byteBlockMake")) (EApp (EVar "prim1") (EVar "pByteBlockMake"))) (ETuple (ELit (LString "byteBlockLength")) (EApp (EVar "prim1") (EVar "pByteBlockLength"))) (ETuple (ELit (LString "byteBlockGetUnsafe")) (EApp (EVar "prim2") (EVar "pByteBlockGetUnsafe"))) (ETuple (ELit (LString "byteBlockSetUnsafe")) (EApp (EVar "prim3") (EVar "pByteBlockSetUnsafe"))) (ETuple (ELit (LString "byteBlockCopyUnsafe")) (EApp (EVar "prim2") (EVar "pByteBlockCopyUnsafe"))) (ETuple (ELit (LString "byteBlockBlit")) (EApp (EVar "prim5") (EVar "pByteBlockBlit"))) (ETuple (ELit (LString "byteBlockFromIntArray")) (EApp (EVar "prim1") (EVar "pByteBlockFromIntArray"))) (ETuple (ELit (LString "byteBlockToIntArray")) (EApp (EVar "prim1") (EVar "pByteBlockToIntArray"))) (ETuple (ELit (LString "byteBlockFromString")) (EApp (EVar "prim1") (EVar "pByteBlockFromString"))) (ETuple (ELit (LString "sha256Native")) (EApp (EVar "prim1") (EVar "pSha256Native"))) (ETuple (ELit (LString "byteBlockToString")) (EApp (EVar "prim1") (EVar "pByteBlockToString"))) (ETuple (ELit (LString "byteBlockWriteStdout")) (EApp (EVar "prim1") (EVar "pByteBlockWriteStdout"))) (ETuple (ELit (LString "Ref")) (EApp (EVar "prim1") (EVar "pRef"))) (ETuple (ELit (LString "setRef")) (EApp (EVar "prim2") (EVar "pSetRef"))) (ETuple (EVar "setRefName") (EApp (EVar "prim2") (EVar "pSetRef"))) (ETuple (ELit (LString "putStr")) (EApp (EVar "prim1") (EVar "pPutStr"))) (ETuple (ELit (LString "putStrLn")) (EApp (EVar "prim1") (EVar "pPutStrLn"))) (ETuple (ELit (LString "ePutStr")) (EApp (EVar "prim1") (EVar "pDiscard"))) (ETuple (ELit (LString "ePutStrLn")) (EApp (EVar "prim1") (EVar "pDiscard"))) (ETuple (ELit (LString "byteBlockWriteStderr")) (EApp (EVar "prim1") (EVar "pDiscard"))) (ETuple (ELit (LString "stashRunStdout")) (EApp (EVar "prim1") (EVar "pStashRunStdout"))) (ETuple (ELit (LString "setAbortReport")) (EApp (EVar "prim2") (EVar "pSetAbortReport"))) (ETuple (ELit (LString "enableRunStdoutFlush")) (EApp (EVar "prim1") (EVar "pEnableRunStdoutFlush"))) (ETuple (ELit (LString "panic")) (EApp (EVar "prim1") (EVar "pPanic"))) (ETuple (ELit (LString "indexError")) (EApp (EVar "prim1") (ELam ((PVar "s")) (EApp (EApp (EVar "runtimePanic") (EVar "EIndexOob")) (EApp (EVar "unString") (EVar "s")))))) (ETuple (ELit (LString "indexErrorAt")) (EApp (EVar "prim1") (EVar "pIndexErrorAt"))) (ETuple (ELit (LString "indexErrorAtSite")) (EApp (EVar "prim2") (EVar "pIndexErrorAtSite"))) (ETuple (ELit (LString "panicAt")) (EApp (EVar "prim2") (EVar "pPanicAt"))) (ETuple (ELit (LString "sliceError")) (EApp (EVar "prim2") (EVar "pSliceError"))) (ETuple (ELit (LString "debugStringLit")) (EApp (EVar "prim1") (EVar "pDebugStringLit"))) (ETuple (ELit (LString "debugCharLit")) (EApp (EVar "prim1") (EVar "pDebugCharLit"))) (ETuple (ELit (LString "stringToFloat")) (EApp (EVar "prim1") (EVar "pStringToFloat"))) (ETuple (ELit (LString "charIsAlpha")) (EApp (EVar "prim1") (EApp (EVar "charPred") (EVar "charIsAlpha")))) (ETuple (ELit (LString "charIsSpace")) (EApp (EVar "prim1") (EApp (EVar "charPred") (EVar "charIsSpace")))) (ETuple (ELit (LString "charIsUpper")) (EApp (EVar "prim1") (EApp (EVar "charPred") (EVar "charIsUpper")))) (ETuple (ELit (LString "charIsLower")) (EApp (EVar "prim1") (EApp (EVar "charPred") (EVar "charIsLower")))) (ETuple (ELit (LString "charIsPunct")) (EApp (EVar "prim1") (EApp (EVar "charPred") (EVar "charIsPunct")))) (ETuple (ELit (LString "intMinBound")) (EApp (EVar "VInt") (EVar "intMinBound"))) (ETuple (ELit (LString "intMaxBound")) (EApp (EVar "VInt") (EVar "intMaxBound"))) (ETuple (ELit (LString "charMinBound")) (EApp (EVar "VChar") (EApp (EVar "charToStr") (EVar "charMinBound")))) (ETuple (ELit (LString "charMaxBound")) (EApp (EVar "VChar") (EApp (EVar "charToStr") (EVar "charMaxBound")))) (ETuple (ELit (LString "pi")) (EApp (EVar "VFloat") (EVar "pi"))) (ETuple (ELit (LString "e")) (EApp (EVar "VFloat") (EVar "e"))) (ETuple (ELit (LString "intBitsToFloat")) (EApp (EVar "prim1") (EVar "pIntBitsToFloat"))) (ETuple (ELit (LString "bytesToFloat64")) (EApp (EVar "prim2") (EVar "pBytesToFloat64"))) (ETuple (ELit (LString "floatToBytes64")) (EApp (EVar "prim1") (EVar "pFloatToBytes64"))) (ETuple (ELit (LString "hashInt")) (EApp (EVar "prim1") (EVar "pHashInt"))) (ETuple (ELit (LString "hashFloat")) (EApp (EVar "prim1") (EVar "pHashFloat"))) (ETuple (ELit (LString "hashString")) (EApp (EVar "prim1") (EVar "pHashString"))) (ETuple (ELit (LString "hashChar")) (EApp (EVar "prim1") (EVar "pHashChar"))) (ETuple (ELit (LString "hashBool")) (EApp (EVar "prim1") (EVar "pHashBool"))) (ETuple (EVar "fallthroughName") (EApp (EVar "prim1") (ELam (PWild) (EVar "VFallthrough"))))))
(DTypeSig true "buildStampExterns" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "buildStampExterns" (PWild) (EListLit (ETuple (ELit (LString "buildFingerprint")) (EApp (EVar "prim1") (EVar "pBuildFingerprint"))) (ETuple (ELit (LString "buildCommit")) (EApp (EVar "prim1") (EVar "pBuildCommit"))) (ETuple (ELit (LString "buildDate")) (EApp (EVar "prim1") (EVar "pBuildDate")))))
(DTypeSig true "ioExternBindings" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyRow ("IO") None))))))
(DFunDef false "ioExternBindings" (PWild) (EBinOp "++" (EBinOp "++" (EApp (EVar "buildStampExterns") (ELit LUnit)) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EApp (EVar "ioHostExterns") (ELit LUnit))))
(DTypeSig false "ioHostExterns" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyRow ("IO") None))))))
(DFunDef false "ioHostExterns" (PWild) (EListLit (ETuple (ELit (LString "$withFileReadBound")) (EApp (EVar "scopedFileBound") (EVar "False"))) (ETuple (ELit (LString "$withFileWriteBound")) (EApp (EVar "scopedFileBound") (EVar "True"))) (ETuple (ELit (LString "sleepMs")) (EApp (EVar "prim1") (EVar "pSleepMsIO"))) (ETuple (ELit (LString "fileOpenReadRaw")) (EApp (EApp (EVar "grantedOpen") (EVar "False")) (EVar "pFileOpenRead"))) (ETuple (ELit (LString "fileOpenWriteRaw")) (EApp (EApp (EVar "grantedOpen") (EVar "True")) (EVar "pFileOpenWrite"))) (ETuple (ELit (LString "fileOpenAppendRaw")) (EApp (EApp (EVar "grantedOpen") (EVar "True")) (EVar "pFileOpenAppend"))) (ETuple (ELit (LString "fileReadRaw")) (EApp (EApp (EVar "grantedStream") (EVar "False")) (EVar "pFileRead"))) (ETuple (ELit (LString "fileWriteRaw")) (EApp (EApp (EVar "grantedStream") (EVar "True")) (EVar "pFileWrite"))) (ETuple (ELit (LString "fileWriteBlockRaw")) (EApp (EApp (EVar "grantedStream") (EVar "True")) (EVar "pFileWriteBlock"))) (ETuple (ELit (LString "fileSeekReadRaw")) (EApp (EApp (EVar "grantedStream") (EVar "False")) (EVar "pFileSeekRead"))) (ETuple (ELit (LString "fileSeekWriteRaw")) (EApp (EApp (EVar "grantedStream") (EVar "True")) (EVar "pFileSeekWrite"))) (ETuple (ELit (LString "fileCloseReadRaw")) (EApp (EVar "grantedStreamClose") (EVar "pFileCloseRead"))) (ETuple (ELit (LString "fileCloseWriteRaw")) (EApp (EVar "grantedStreamClose") (EVar "pFileCloseWrite"))) (ETuple (ELit (LString "readFile")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Follow")) (EVar "pReadFile"))) (ETuple (ELit (LString "readFileBytes")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Follow")) (EVar "pReadFileBytes"))) (ETuple (ELit (LString "readFileStartRaw")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Follow")) (EVar "pReadFileStart"))) (ETuple (ELit (LString "readFileBlockStartRaw")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Follow")) (EVar "pReadFileBlockStart"))) (ETuple (ELit (LString "readJobTakeRaw")) (EApp (EVar "prim1") (EVar "pReadJobTake"))) (ETuple (ELit (LString "readJobCancelRaw")) (EApp (EVar "prim1") (EVar "pReadJobCancel"))) (ETuple (ELit (LString "copyFileRaw")) (EApp (EVar "grantedCopy") (EVar "pCopyFile"))) (ETuple (ELit (LString "hashFile")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Follow")) (EVar "pHashFile"))) (ETuple (ELit (LString "fileExists")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EApp (EVar "Presence") (EVar "False"))) (EVar "pFileExists"))) (ETuple (ELit (LString "pathEntryExists")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EApp (EVar "Presence") (EVar "True"))) (EVar "pPathEntryExists"))) (ETuple (ELit (LString "fileMode")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Follow")) (EVar "pFileMode"))) (ETuple (ELit (LString "isSymlink")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Inspect")) (EVar "pIsSymlink"))) (ETuple (ELit (LString "setFileMode")) (EApp (EApp (EVar "grantedEntry2") (EVar "Inspect")) (EVar "pSetFileMode"))) (ETuple (ELit (LString "makeTempDir")) (EApp (EVar "prim1") (EVar "pMakeTempDir"))) (ETuple (ELit (LString "readLink")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Inspect")) (EVar "pReadLink"))) (ETuple (ELit (LString "createSymlink")) (EApp (EVar "grantedLink") (EVar "pCreateSymlink"))) (ETuple (ELit (LString "setModifiedTime")) (EApp (EVar "granted2") (EVar "pSetModifiedTime"))) (ETuple (ELit (LString "canonicalizePath")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Follow")) (EVar "pCanonicalizePath"))) (ETuple (ELit (LString "listDir")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Follow")) (EVar "pListDir"))) (ETuple (ELit (LString "statFile")) (EApp (EApp (EApp (EVar "granted1") (EVar "False")) (EVar "Follow")) (EVar "pStatFile"))) (ETuple (ELit (LString "writeFile")) (EApp (EVar "granted2") (EVar "pWriteFile"))) (ETuple (ELit (LString "writeFileBytes")) (EApp (EVar "granted2") (EVar "pWriteFileBytes"))) (ETuple (ELit (LString "writeFileMode")) (EApp (EVar "granted3") (EVar "pWriteFileMode"))) (ETuple (ELit (LString "appendFile")) (EApp (EVar "granted2") (EVar "pAppendFile"))) (ETuple (ELit (LString "appendFileExceptStdout")) (EApp (EVar "granted2") (EVar "pAppendFileExceptStdout"))) (ETuple (ELit (LString "makeDir")) (EApp (EApp (EApp (EVar "granted1") (EVar "True")) (EVar "Entry")) (EVar "pMakeDir"))) (ETuple (ELit (LString "createPrivateEntryRaw")) (EApp (EApp (EVar "grantedEntry2") (EVar "Entry")) (EVar "pCreatePrivateEntry"))) (ETuple (ELit (LString "removeFile")) (EApp (EApp (EApp (EVar "granted1") (EVar "True")) (EVar "Entry")) (EVar "pRemoveFile"))) (ETuple (ELit (LString "removeDir")) (EApp (EApp (EApp (EVar "granted1") (EVar "True")) (EVar "Entry")) (EVar "pRemoveDir"))) (ETuple (ELit (LString "rename")) (EApp (EVar "grantedPair") (EVar "pRename"))) (ETuple (ELit (LString "renameLink")) (EApp (EVar "grantedPair") (EVar "pRenameLink"))) (ETuple (ELit (LString "fsync")) (EApp (EApp (EApp (EVar "granted1") (EVar "True")) (EVar "Follow")) (EVar "pFsync"))) (ETuple (ELit (LString "args")) (EApp (EVar "prim1") (EVar "pArgs"))) (ETuple (ELit (LString "getEnv")) (EApp (EVar "prim1") (EVar "pGetEnv"))) (ETuple (ELit (LString "executablePath")) (EApp (EVar "prim1") (EVar "pExecutablePath"))) (ETuple (ELit (LString "currentDir")) (EApp (EVar "prim1") (EVar "pCurrentDir"))) (ETuple (ELit (LString "environment")) (EApp (EVar "prim1") (EVar "pEnvironment"))) (ETuple (ELit (LString "processIdRaw")) (EApp (EVar "prim1") (EVar "pProcessId"))) (ETuple (ELit (LString "hostNameRaw")) (EApp (EVar "prim1") (EVar "pHostName"))) (ETuple (ELit (LString "cpuCountRaw")) (EApp (EVar "prim1") (EVar "pCpuCount"))) (ETuple (ELit (LString "isTerminalFd")) (EApp (EVar "prim1") (EVar "pIsTerminalFd"))) (ETuple (ELit (LString "terminalWidthFd")) (EApp (EVar "prim1") (EVar "pTerminalWidthFd"))) (ETuple (ELit (LString "terminalHeightFd")) (EApp (EVar "prim1") (EVar "pTerminalHeightFd"))) (ETuple (ELit (LString "readLine")) (EApp (EVar "prim1") (EVar "pReadLine"))) (ETuple (ELit (LString "readLineOpt")) (EApp (EVar "prim1") (EVar "pReadLineOpt"))) (ETuple (ELit (LString "readAll")) (EApp (EVar "prim1") (EVar "pReadAll"))) (ETuple (ELit (LString "readAllBytes")) (EApp (EVar "prim1") (EVar "pReadAllBytes"))) (ETuple (ELit (LString "readExactly")) (EApp (EVar "prim1") (EVar "pReadExactly"))) (ETuple (ELit (LString "byteBlockWriteStdout")) (EApp (EVar "prim1") (EVar "pByteBlockWriteStdoutIO"))) (ETuple (ELit (LString "osEntropyBytes")) (EApp (EVar "prim1") (EVar "pOsEntropyBytes"))) (ETuple (ELit (LString "exit")) (EApp (EVar "prim1") (EVar "pExit")))))
(DTypeSig true "testCapableExterns" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyRow ("IO") None))))))
(DFunDef false "testCapableExterns" (PWild) (EListLit (ETuple (ELit (LString "wallTimeSec")) (EApp (EVar "prim1") (EVar "pWallTimeSecIO"))) (ETuple (ELit (LString "monotonicSec")) (EApp (EVar "prim1") (EVar "pMonotonicSecIO"))) (ETuple (ELit (LString "allocBytes")) (EApp (EVar "prim1") (EVar "pAllocBytesIO"))) (ETuple (ELit (LString "ePutStr")) (EApp (EVar "prim1") (EVar "pEPutStr"))) (ETuple (ELit (LString "ePutStrLn")) (EApp (EVar "prim1") (EVar "pEPutStrLn"))) (ETuple (ELit (LString "byteBlockWriteStderr")) (EApp (EVar "prim1") (EVar "pByteBlockWriteStderr"))) (ETuple (ELit (LString "randomInt")) (EApp (EVar "prim2") (EApp (EVar "pRandomInt") (EVar "runRngDraw")))) (ETuple (ELit (LString "randomBool")) (EApp (EVar "prim1") (EApp (EVar "pRandomBool") (EVar "runRngDraw")))) (ETuple (ELit (LString "randomFloat")) (EApp (EVar "prim1") (EApp (EVar "pRandomFloat") (EVar "runRngDraw")))) (ETuple (ELit (LString "randomChar")) (EApp (EVar "prim1") (EApp (EVar "pRandomChar") (EVar "runRngDraw")))) (ETuple (ELit (LString "setSeed")) (EApp (EVar "prim1") (EApp (EVar "runSeeds") (EApp (EVar "pSetSeed") (EVar "runRngRef"))))) (ETuple (ELit (LString "randomState")) (EApp (EVar "prim1") (EVar "runRandomState"))) (ETuple (ELit (LString "restoreRandomState")) (EApp (EVar "prim1") (EApp (EVar "runSeeds") (EApp (EVar "pRestoreRandomState") (EVar "runRngRef")))))))
