# META
source_lines=556
stages=DESUGAR,MARK
# SOURCE
import backend.extern_catalog.{
  ExternRow, Disposition(..), LlvmFamily(..), catalogRows, rowName, rowLlvm
}
import backend.llvm_preamble.{runtimeDecls}
import backend.runtime_c_abi.{AbiType(..), RuntimeAbiRow, runtimeAbiRows}
import types.runtime_abi_data as R
import types.runtime_abi_types.{CallableShape}
import types.runtime_grants.{runtimePathCount}
import support.memo.{Memo, memoGet, memoNew}
import map as M
import list.{replicate, zip}

public export data NativeArgument =
  | PassWord
  | StringList
  | CharArray
  | IntArray
  | UntagInt
  | UntagChar
  | UntagBool
  | UnboxFloat
  | IgnoreSite
  deriving (Eq, Debug)
public export data NativeResult =
  | ReturnWord
  | TagInt
  | WrapInt
  | BoxFloat
  | ReturnUnit
  | ReturnNever
  deriving (Eq, Debug)
public export data NativeCallSpec = NativeCallSpec {
  key : String,
  arguments : List NativeArgument,
  result : NativeResult,
} deriving (Eq, Debug)
public export data NativeCall = NativeCall {
  key : String,
  symbol : String,
  arguments : List NativeArgument,
  result : NativeResult,
  shape : CallableShape,
  argumentHeads : List String,
} deriving (Eq, Debug)
public export data NativeCallFault =
  NativeCallFault String String
  deriving (Eq, Debug, Display)

nativeSpec : String -> List NativeArgument -> NativeResult -> NativeCallSpec
nativeSpec key arguments result = NativeCallSpec {
  key = key,
  arguments = arguments,
  result = result,
}

-- Admitted leaves neither call a closure nor borrow a native static object.
-- The catalog owns symbols; this table owns only word-to-C conversions.
export
nativeCallSpecs : List NativeCallSpec
nativeCallSpecs =
  [
      nativeSpec "args" [PassWord] ReturnWord,
      nativeSpec "getEnv" [PassWord] ReturnWord,
      nativeSpec "executablePath" [PassWord] ReturnWord,
      nativeSpec "currentDir" [PassWord] ReturnWord,
      nativeSpec "environment" [PassWord] ReturnWord,
      nativeSpec "buildTarget" [PassWord] ReturnWord,
      nativeSpec "processIdRaw" [PassWord] ReturnWord,
      nativeSpec "hostNameRaw" [PassWord] ReturnWord,
      nativeSpec "cpuCountRaw" [PassWord] ReturnWord,
      nativeSpec "isTerminalFd" [PassWord] ReturnWord,
      nativeSpec "terminalWidthFd" [PassWord] ReturnWord,
      nativeSpec "terminalHeightFd" [PassWord] ReturnWord,
      nativeSpec "wallTimeSec" [PassWord] ReturnWord,
      nativeSpec "monotonicSec" [PassWord] ReturnWord,
      nativeSpec "sleepMs" [PassWord] ReturnUnit,
      nativeSpec "randomInt" [PassWord, PassWord] TagInt,
      nativeSpec "randomBool" [PassWord] TagInt,
      nativeSpec "randomFloat" [PassWord] ReturnWord,
      nativeSpec "randomChar" [PassWord] TagInt,
      nativeSpec "setSeed" [PassWord] ReturnUnit,
      nativeSpec "randomState" [PassWord] ReturnWord,
      nativeSpec "osEntropyBytes" [PassWord] ReturnWord,
      nativeSpec "restoreRandomState" [PassWord] ReturnUnit,
      nativeSpec "readLine" [PassWord] ReturnWord,
      nativeSpec "readLineOpt" [PassWord] ReturnWord,
      nativeSpec "readAll" [PassWord] ReturnWord,
      nativeSpec "readAllBytes" [PassWord] ReturnWord,
      nativeSpec "readExactly" [PassWord] ReturnWord,
      nativeSpec "flushStdout" [PassWord] ReturnUnit,
      nativeSpec "runCommand" [PassWord, PassWord, StringList] ReturnWord,
      nativeSpec
        "runCommandBatch"
        [PassWord, PassWord, PassWord, StringList]
        ReturnWord,
      nativeSpec "processSubmitRaw" launchArguments ReturnWord,
      nativeSpec "processStartRaw" launchArguments ReturnWord,
      nativeSpec "processRetryStartRaw" [PassWord] ReturnWord,
      nativeSpec "processCheckStartRaw" [PassWord] ReturnWord,
      nativeSpec "processAbortStartRaw" [PassWord] ReturnWord,
      nativeSpec "processPollExitRaw" [PassWord] ReturnWord,
      nativeSpec "processCloseStdinRaw" [PassWord] ReturnWord,
      nativeSpec "processDisposeRaw" [PassWord] ReturnWord,
      nativeSpec "processSignalRaw" [PassWord, PassWord] ReturnWord,
      nativeSpec "processTryReadRaw" [PassWord, PassWord, PassWord] ReturnWord,
      nativeSpec
        "processTryWriteRaw"
        [PassWord, PassWord, PassWord, PassWord]
        ReturnWord,
      nativeSpec "processStreamFdRaw" [PassWord, PassWord] ReturnWord,
      nativeSpec "processPidRaw" [PassWord] ReturnWord,
      nativeSpec "ioPoll" [IntArray, IntArray, PassWord] ReturnWord,
      nativeSpec "ioWatch" [PassWord, IntArray, PassWord] ReturnWord,
      nativeSpec "ioWatchEnd" [PassWord] ReturnUnit,
      nativeSpec "signalWatchRaw" [PassWord] ReturnWord,
      nativeSpec "signalPendingRaw" [PassWord, PassWord] ReturnWord,
      nativeSpec "signalUnwatchRaw" [PassWord] ReturnUnit,
      nativeSpec "panic" [PassWord] ReturnNever,
      nativeSpec "panicAt" [IgnoreSite, PassWord] ReturnNever,
      nativeSpec "indexError" [PassWord] ReturnNever,
      nativeSpec "indexErrorAt" [UntagInt] ReturnNever,
      nativeSpec "indexErrorAtSite" [IgnoreSite, UntagInt] ReturnNever,
      nativeSpec "sliceError" [UntagInt, UntagInt] ReturnNever,
      nativeSpec "exit" [PassWord] ReturnNever,
      nativeSpec "debugStringLit" [PassWord] ReturnWord,
      nativeSpec "debugCharLit" [UntagChar] ReturnWord,
      nativeSpec "hashInt" [UntagInt] TagInt,
      nativeSpec "hashChar" [UntagChar] TagInt,
      nativeSpec "hashBool" [UntagBool] TagInt,
      nativeSpec "hashFloat" [UnboxFloat] TagInt,
      nativeSpec "hashString" [PassWord] TagInt,
      nativeSpec "hashStringHex" [PassWord] ReturnWord,
      nativeSpec "intToString" [PassWord] ReturnWord,
      nativeSpec "putStr" [PassWord] ReturnUnit,
      nativeSpec "putStrLn" [PassWord] ReturnUnit,
      nativeSpec "ePutStr" [PassWord] ReturnUnit,
      nativeSpec "ePutStrLn" [PassWord] ReturnUnit,
      nativeSpec "readFile" [PassWord, StringList] ReturnWord,
      nativeSpec "readFileBytes" [PassWord, StringList] ReturnWord,
      nativeSpec "readFileStartRaw" [PassWord, StringList] ReturnWord,
      nativeSpec "readFileBlockStartRaw" [PassWord, StringList] ReturnWord,
      nativeSpec "readJobTakeRaw" [PassWord] ReturnWord,
      nativeSpec "readJobCancelRaw" [PassWord] TagInt,
      nativeSpec "readJobWaitRaw" [PassWord] ReturnWord,
      nativeSpec "poolRoomWaitRaw" [PassWord] ReturnWord,
      nativeSpec
        "copyFileRaw"
        [PassWord, PassWord, StringList, StringList]
        ReturnWord,
      nativeSpec "writeFileBytes" [PassWord, IntArray, StringList] ReturnWord,
      nativeSpec "fileExists" [PassWord, StringList] TagInt,
      nativeSpec "pathEntryExists" [PassWord, StringList] TagInt,
      nativeSpec "statFile" [PassWord, StringList] ReturnWord,
      nativeSpec "writeFile" [PassWord, PassWord, StringList] ReturnWord,
      nativeSpec "appendFile" [PassWord, PassWord, StringList] ReturnWord,
      nativeSpec
        "rename"
        [PassWord, PassWord, StringList, StringList]
        ReturnWord,
      nativeSpec
        "renameLink"
        [PassWord, PassWord, StringList, StringList]
        ReturnWord,
      nativeSpec "removeFile" [PassWord, StringList] ReturnWord,
      nativeSpec "makeDir" [PassWord, StringList] ReturnWord,
      nativeSpec
        "createPrivateEntryRaw"
        [PassWord, PassWord, StringList]
        ReturnWord,
      nativeSpec "removeDir" [PassWord, StringList] ReturnWord,
      nativeSpec "listDir" [PassWord, StringList] ReturnWord,
      nativeSpec "fileOpenReadRaw" [PassWord, StringList] ReturnWord,
      nativeSpec "fileOpenWriteRaw" [PassWord, StringList] ReturnWord,
      nativeSpec "fileOpenAppendRaw" [PassWord, StringList] ReturnWord,
      nativeSpec
        "fileReadRaw"
        [PassWord, PassWord, PassWord, StringList]
        ReturnWord,
      nativeSpec
        "fileWriteRaw"
        [PassWord, PassWord, IntArray, StringList]
        ReturnWord,
      nativeSpec
        "fileWriteBlockRaw"
        [PassWord, PassWord, PassWord, StringList]
        ReturnWord,
      nativeSpec
        "fileSeekReadRaw"
        [PassWord, PassWord, PassWord, StringList]
        ReturnWord,
      nativeSpec
        "fileSeekWriteRaw"
        [PassWord, PassWord, PassWord, StringList]
        ReturnWord,
      nativeSpec "fileCloseReadRaw" [PassWord, PassWord, StringList] ReturnWord,
      nativeSpec
        "fileCloseWriteRaw"
        [PassWord, PassWord, StringList]
        ReturnWord,
      nativeSpec
        "writeFileMode"
        [PassWord, PassWord, PassWord, StringList]
        ReturnWord,
      nativeSpec
        "appendFileExceptStdout"
        [PassWord, PassWord, StringList]
        ReturnWord,
      nativeSpec "fileMode" [PassWord, StringList] ReturnWord,
      nativeSpec "isSymlink" [PassWord, StringList] ReturnWord,
      nativeSpec "setFileMode" [PassWord, PassWord, StringList] ReturnWord,
      nativeSpec "makeTempDir" [PassWord] ReturnWord,
      nativeSpec "readLink" [PassWord, StringList] ReturnWord,
      nativeSpec "createSymlink" [PassWord, PassWord, StringList] ReturnWord,
      nativeSpec
        "setModifiedTime"
        [PassWord, UnboxFloat, StringList]
        ReturnWord,
      nativeSpec "canonicalizePath" [PassWord, StringList] ReturnWord,
      nativeSpec "fsync" [PassWord, StringList] ReturnWord,
      nativeSpec "hashFile" [PassWord, StringList] ReturnWord,
      nativeSpec "buildFingerprint" [PassWord] ReturnWord,
      nativeSpec "buildCommit" [PassWord] ReturnWord,
      nativeSpec "buildDate" [PassWord] ReturnWord,
      nativeSpec "allocBytes" [PassWord] ReturnWord,
      nativeSpec "regionEnter" [PassWord] ReturnWord,
      nativeSpec "regionLeave" [PassWord, PassWord] ReturnWord,
      nativeSpec "stashRunStdout" [PassWord] ReturnUnit,
      nativeSpec "enableRunStdoutFlush" [PassWord] ReturnUnit,
      nativeSpec "setAbortReport" [PassWord, PassWord] ReturnUnit,
      nativeSpec "charToStr" [PassWord] ReturnWord,
      nativeSpec "charFromCode" [PassWord] ReturnWord,
      nativeSpec "stringToChars" [PassWord] ReturnWord,
      nativeSpec "stringFromChars" [CharArray] ReturnWord,
      nativeSpec "stringToUtf8Bytes" [PassWord] ReturnWord,
      nativeSpec "stringFromUtf8Bytes" [IntArray] ReturnWord,
      nativeSpec "stringSlice" [PassWord, PassWord, PassWord] ReturnWord,
      nativeSpec "stringSliceBytes" [PassWord, PassWord, PassWord] ReturnWord,
      nativeSpec "stringCodepointAtByte" [PassWord, PassWord] ReturnWord,
      nativeSpec "stringIndexOf" [PassWord, PassWord] ReturnWord,
      nativeSpec "stringLastIndexOf" [PassWord, PassWord] ReturnWord,
      nativeSpec "stringToInt" [PassWord] ReturnWord,
      nativeSpec "stringToFloat" [PassWord] ReturnWord,
      nativeSpec "stringCompare" [PassWord, PassWord] ReturnWord,
      nativeSpec "charIsAlpha" [PassWord] TagInt,
      nativeSpec "charIsSpace" [PassWord] TagInt,
      nativeSpec "charIsUpper" [PassWord] TagInt,
      nativeSpec "charIsLower" [PassWord] TagInt,
      nativeSpec "charIsPunct" [PassWord] TagInt,
      nativeSpec "charToUpper" [PassWord] ReturnWord,
      nativeSpec "charToLower" [PassWord] ReturnWord,
      nativeSpec "stringToUpper" [PassWord] ReturnWord,
      nativeSpec "stringToLower" [PassWord] ReturnWord,
      nativeSpec "stringConcat" [StringList] ReturnWord,
      nativeSpec "stringReverse" [PassWord] ReturnWord,
      nativeSpec "stringJoin" [PassWord, StringList] ReturnWord,
      nativeSpec "stringStartsWith" [PassWord, PassWord] TagInt,
      nativeSpec "stringEndsWith" [PassWord, PassWord] TagInt,
      nativeSpec "stringCountOccurrences" [PassWord, PassWord] TagInt,
      nativeSpec
        "stringFindBytesFrom"
        [PassWord, PassWord, PassWord]
        ReturnWord,
      nativeSpec "floatToString" [UnboxFloat] ReturnWord,
      nativeSpec "floatToFixed" [UntagInt, UnboxFloat] ReturnWord,
      nativeSpec "floatToSignificant" [UntagInt, UnboxFloat] ReturnWord,
      nativeSpec "intBitsToFloat" [UntagInt] ReturnWord,
      nativeSpec "bytesToFloat64" [PassWord, UntagInt] ReturnWord,
      nativeSpec "floatToBytes64" [UnboxFloat] ReturnWord,
      nativeSpec "floatRem" [UnboxFloat, UnboxFloat] BoxFloat,
      nativeSpec "bitAnd" [UntagInt, UntagInt] WrapInt,
      nativeSpec "bitOr" [UntagInt, UntagInt] WrapInt,
      nativeSpec "bitXor" [UntagInt, UntagInt] WrapInt,
      nativeSpec "shiftLeft" [UntagInt, UntagInt] WrapInt,
      nativeSpec "shiftRight" [UntagInt, UntagInt] WrapInt,
      nativeSpec "intBitAnd" [UntagInt, UntagInt] WrapInt,
      nativeSpec "intBitOr" [UntagInt, UntagInt] WrapInt,
      nativeSpec "intBitXor" [UntagInt, UntagInt] WrapInt,
      nativeSpec "intShiftLeft" [UntagInt, UntagInt] WrapInt,
      nativeSpec "intShiftRight" [UntagInt, UntagInt] WrapInt,
      nativeSpec "bitNot" [UntagInt] WrapInt,
      nativeSpec "intBitNot" [UntagInt] WrapInt,
      nativeSpec "byteBlockMake" [PassWord] ReturnWord,
      nativeSpec "byteBlockLength" [PassWord] ReturnWord,
      nativeSpec "byteBlockGetUnsafe" [PassWord, PassWord] ReturnWord,
      nativeSpec "byteBlockSetUnsafe" [PassWord, PassWord, PassWord] ReturnUnit,
      nativeSpec "byteBlockCopyUnsafe" [PassWord, PassWord] ReturnWord,
      nativeSpec
        "byteBlockBlit"
        [PassWord, PassWord, PassWord, PassWord, PassWord]
        ReturnUnit,
      nativeSpec "byteBlockFromIntArray" [IntArray] ReturnWord,
      nativeSpec "byteBlockToIntArray" [PassWord] ReturnWord,
      nativeSpec "byteBlockFromString" [PassWord] ReturnWord,
      nativeSpec "byteBlockToString" [PassWord] ReturnWord,
      nativeSpec "byteBlockWriteStdout" [PassWord] ReturnUnit,
      nativeSpec "byteBlockWriteStderr" [PassWord] ReturnUnit,
      nativeSpec "sha256Native" [PassWord] ReturnWord,
      nativeSpec "arrayMake" [PassWord, PassWord] ReturnWord,
      nativeSpec "arrayCopy" [PassWord] ReturnWord,
      nativeSpec "arrayFromList" [PassWord] ReturnWord,
      nativeSpec
        "arrayBlit"
        [PassWord, PassWord, PassWord, PassWord, PassWord]
        ReturnUnit,
      nativeSpec "arrayFill" [PassWord, PassWord] ReturnUnit,
    ]
    ++ map
      (name => nativeSpec name [UnboxFloat] BoxFloat)
      [
        "sqrt", "cbrt", "exp", "log", "log2", "log10", "sin", "cos", "tan",
        "asin", "acos", "atan", "sinh", "cosh", "tanh", "floor", "ceil",
        "round", "trunc"
      ]
    ++ map
      (name => nativeSpec name [UnboxFloat, UnboxFloat] BoxFloat)
      ["pow", "atan2", "hypot"]

-- A launch: the program, its arguments, the working directory, the
-- environment, then the three stream choices and the group choice.
launchArguments : List NativeArgument
launchArguments = [
  PassWord, StringList, PassWord, PassWord, PassWord, PassWord, PassWord,
  PassWord, StringList
]

-- Socket and stdio leaves the LLVM emitter calls and the VM does not bind.  Every
-- argument is one tagged or boxed word and every result a boxed `Result`; the
-- calls that name a host take its grant last.
emitterCallSpecs : List NativeCallSpec
emitterCallSpecs =
  flatMap
      ((arity, names) =>
        map
          (name => nativeSpec name (replicate arity PassWord) ReturnWord)
          names)
      [
        (
          1,
          [
            "stdioOpenRaw", "stdioReleaseRaw", "netListenPort", "netTcpAccept",
            "netClose", "netCloseListener", "netConnectCheck", "netTryAccept"
          ],
        ),
        (
          2,
          [
            "stdioTryReadRaw", "stdioFdRaw", "netSend", "netRecv",
            "netShutdown", "netSetTimeout", "netSetNonblock",
            "netSetNonblockListener", "netTryRecv", "netTryRecvBytes",
            "netTrySend"
          ],
        ),
        (3, ["netSendFrom", "netTrySendFrom"]),
        (4, ["stdioTryWriteRaw", "netSendBytesFrom", "netTrySendBytesFrom"]),
      ]
    ++ (nativeSpec "netResolve" [PassWord, StringList] ReturnWord
      :: map
        (name => nativeSpec name [PassWord, PassWord, StringList] ReturnWord)
        ["netTcpConnect", "netTcpListen", "netConnectStart"])

emitterLeaves : List String
emitterLeaves = map (spec => (spec : NativeCallSpec).key) emitterCallSpecs

-- Leaves of the socket family the VM binds: the owned-child operations, whose
-- handle the adapter asks the process runtime to recognise, the readiness
-- wait and the signal watches.  The sockets themselves are not
-- among them.
hostLeaves : List String
hostLeaves = [
  "processSubmitRaw", "processStartRaw", "processRetryStartRaw",
  "processCheckStartRaw", "processAbortStartRaw", "processPollExitRaw",
  "processCloseStdinRaw", "processDisposeRaw", "processSignalRaw",
  "processTryReadRaw", "processTryWriteRaw", "processStreamFdRaw",
  "processPidRaw", "ioPoll", "ioWatch", "ioWatchEnd", "signalWatchRaw",
  "signalPendingRaw", "signalUnwatchRaw"
]

-- Calls the VM binds but never forwards to the runtime, as the evaluator binds
-- them: a guest program must not rewrite the host's output channel or its abort
-- report.
export
inertCalls : List String
inertCalls = ["setAbortReport", "stashRunStdout", "enableRunStdoutFlush"]

export
nativeArgumentType : NativeArgument -> AbiType
nativeArgumentType UnboxFloat = AbiDouble
nativeArgumentType _ = AbiWord

export
nativeResultType : NativeResult -> AbiType
nativeResultType BoxFloat = AbiDouble
nativeResultType (ReturnUnit | ReturnNever) = AbiVoid
nativeResultType _ = AbiWord

argumentMatches : (NativeArgument, String) -> Bool
argumentMatches (UntagInt | IgnoreSite, head) = head == "Int"
argumentMatches (UntagChar, head) = head == "Char"
argumentMatches (UntagBool, head) = head == "Bool"
argumentMatches (UnboxFloat, head) = head == "Float"
argumentMatches (StringList, head) = head == "List"
argumentMatches (IntArray | CharArray, head) = head == "Array"
argumentMatches (PassWord, head) = head /= ""

resultMatches : NativeResult -> String -> Bool
resultMatches BoxFloat head = head == "Float"
resultMatches ReturnUnit head = head == "Unit"
resultMatches TagInt head = head == "Int" || head == "Bool" || head == "Char"
resultMatches WrapInt head = head == "Int"
resultMatches ReturnWord head = head /= "" && head /= "Unit"
resultMatches ReturnNever head = head /= ""

require : String -> Bool -> String -> Result NativeCallFault Unit
require key valid reason =
  if valid then Ok () else Err (NativeCallFault key reason)

uniqueIndex : String ->
  List (String, a) ->
  Result NativeCallFault (M.Map String a)
uniqueIndex reason pairs = go empty pairs
  where
    go index [] = Ok index
    go index ((key, value) :: rest) =
      if M.has key index then
        Err (NativeCallFault key reason)
      else
        go (M.insert key value index) rest

export
buildNativeCalls : List NativeCallSpec ->
  List ExternRow ->
  List RuntimeAbiRow ->
  List (String, CallableShape) ->
  Result NativeCallFault (List NativeCall)
buildNativeCalls specs catalog prototypes shapes = do
  rows <- uniqueIndex
    "duplicate extern catalog row"
    (map (row => (rowName row, row)) catalog)
  abi <- uniqueIndex
    "duplicate C prototype"
    (map (row => ((row : RuntimeAbiRow).name, row)) prototypes)
  source <- uniqueIndex "duplicate source callable shape" shapes
  checkSpecs rows abi source specs

checkSpecs : M.Map String ExternRow ->
  M.Map String RuntimeAbiRow ->
  M.Map String CallableShape ->
  List NativeCallSpec ->
  Result NativeCallFault (List NativeCall)
checkSpecs rows abi source specs = go empty specs
  where
    go _ [] = Ok []
    go seen (raw :: rest) = do
      let spec : NativeCallSpec = raw
      require spec.key (not (M.has spec.key seen)) "duplicate native call plan"
      row <- match M.get spec.key rows
        Some row => Ok row
        None => Err (NativeCallFault spec.key "missing extern catalog row")
      symbol <- match rowLlvm row
        CSymbol LlvmEnv symbol if spec.key == "args" || spec.key == "getEnv" =>
          Ok symbol
        CSymbol LlvmPerf symbol if spec.key == "wallTimeSec"
          || spec.key == "monotonicSec"
          || spec.key == "sleepMs"
          || spec.key == "allocBytes"
          || spec.key == "regionEnter"
          || spec.key == "regionLeave" => Ok symbol
        CSymbol LlvmAbort symbol if spec.result == ReturnNever => Ok symbol
        CSymbol LlvmNet symbol if elem spec.key hostLeaves
          || elem spec.key emitterLeaves => Ok symbol
        CSymbol (LlvmStr | LlvmNum | LlvmArrLeaf | LlvmChar | LlvmStrChar | LlvmUnicode | LlvmAdt | LlvmFile | LlvmIo | LlvmHash | LlvmDebugLit | LlvmByteBlock | LlvmBit | LlvmRng) symbol =>
          Ok symbol
        _ =>
          Err (NativeCallFault spec.key "extern is not an admitted native leaf")
      shape <- match M.get spec.key source
        Some shape => Ok shape
        None => Err (NativeCallFault spec.key "missing source callable shape")
      prototype <- match M.get symbol abi
        Some prototype => Ok prototype
        None => Err (NativeCallFault spec.key "missing C prototype")
      let grants = runtimePathCount spec.key
      let heads = shape.parameterHeads ++ map (_ => "List") [0..grants]
      require
        spec.key
        (shape.writtenValueArity + grants == shape.loweredCoreArity
          && shape.loweredCoreArity == length spec.arguments
          && length shape.parameterHeads == shape.writtenValueArity)
        "native call arity mismatch"
      require
        spec.key
        (all argumentMatches (zip spec.arguments heads)
          && all
            ((index, argument) =>
              index < shape.writtenValueArity || argument == StringList)
            (zip [0..length spec.arguments] spec.arguments)
          && all
            ((index, argument) =>
              argument /= IgnoreSite
                || index == 0
                  && (spec.key == "panicAt" || spec.key == "indexErrorAtSite"))
            (zip [0..length spec.arguments] spec.arguments)
          && resultMatches spec.result shape.resultHead)
        "native conversion disagrees with source type"
      require
        spec.key
        (prototype.noReturn == (spec.result == ReturnNever)
          && prototype.parameters
            == map nativeArgumentType (filter (/= IgnoreSite) spec.arguments)
          && prototype.result == nativeResultType spec.result)
        "native conversion disagrees with C prototype"
      let call = NativeCall {
        key = spec.key,
        symbol = symbol,
        arguments = spec.arguments,
        result = spec.result,
        shape = shape,
        argumentHeads = heads,
      }
      map (call :: _) (go (M.insert spec.key () seen) rest)

callsOf : List NativeCallSpec -> Result NativeCallFault (List NativeCall)
callsOf specs = do
  prototypes <- match runtimeAbiRows runtimeDecls
    Ok rows => Ok rows
    Err error => Err (NativeCallFault "runtime" (display error))
  buildNativeCalls specs catalogRows prototypes R.runtimeAbiRows

indexOf : Result NativeCallFault (List NativeCall) ->
  Result NativeCallFault (M.Map String NativeCall)
indexOf = map (calls =>
  M.fromList (map (call => ((call : NativeCall).key, call)) calls))

-- The calls the VM binds.
export
nativeCalls : Unit -> Result NativeCallFault (List NativeCall)
nativeCalls _ = callsOf nativeCallSpecs

-- Both indexes are built on first use: a run of a cached program reads neither,
-- and each costs more than the rest of a verb's start.
nativeIndex : Memo (Result NativeCallFault (M.Map String NativeCall))
nativeIndex = memoNew (_ => indexOf (nativeCalls ()))

export
nativeCall : String -> Result NativeCallFault (Option NativeCall)
nativeCall key = map (M.get key) (memoGet nativeIndex)

-- Built from both lists at once, so an extern in both is a duplicate plan.
emitterIndex : Memo (Result NativeCallFault (M.Map String NativeCall))
emitterIndex =
  memoNew (_ => indexOf (callsOf (nativeCallSpecs ++ emitterCallSpecs)))

-- | The call the LLVM emitter makes for an extern: one the VM binds, or a socket
-- leaf it does not.
export
emitterCall : String -> Result NativeCallFault (Option NativeCall)
emitterCall key = map (M.get key) (memoGet emitterIndex)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "ExternRow" false) (mem "Disposition" true) (mem "LlvmFamily" true) (mem "catalogRows" false) (mem "rowName" false) (mem "rowLlvm" false))))
(DUse false (UseGroup ("backend" "llvm_preamble") ((mem "runtimeDecls" false))))
(DUse false (UseGroup ("backend" "runtime_c_abi") ((mem "AbiType" true) (mem "RuntimeAbiRow" false) (mem "runtimeAbiRows" false))))
(DUse false (UseAlias ("types" "runtime_abi_data") "R"))
(DUse false (UseGroup ("types" "runtime_abi_types") ((mem "CallableShape" false))))
(DUse false (UseGroup ("types" "runtime_grants") ((mem "runtimePathCount" false))))
(DUse false (UseGroup ("support" "memo") ((mem "Memo" false) (mem "memoGet" false) (mem "memoNew" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "replicate" false) (mem "zip" false))))
(DData Public "NativeArgument" () ((variant "PassWord" (ConPos)) (variant "StringList" (ConPos)) (variant "CharArray" (ConPos)) (variant "IntArray" (ConPos)) (variant "UntagInt" (ConPos)) (variant "UntagChar" (ConPos)) (variant "UntagBool" (ConPos)) (variant "UnboxFloat" (ConPos)) (variant "IgnoreSite" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NativeArgument")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PassWord") (PCon "PassWord")) () (EVar "True")) (arm (PTuple (PCon "StringList") (PCon "StringList")) () (EVar "True")) (arm (PTuple (PCon "CharArray") (PCon "CharArray")) () (EVar "True")) (arm (PTuple (PCon "IntArray") (PCon "IntArray")) () (EVar "True")) (arm (PTuple (PCon "UntagInt") (PCon "UntagInt")) () (EVar "True")) (arm (PTuple (PCon "UntagChar") (PCon "UntagChar")) () (EVar "True")) (arm (PTuple (PCon "UntagBool") (PCon "UntagBool")) () (EVar "True")) (arm (PTuple (PCon "UnboxFloat") (PCon "UnboxFloat")) () (EVar "True")) (arm (PTuple (PCon "IgnoreSite") (PCon "IgnoreSite")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NativeArgument")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "PassWord") () (ELit (LString "PassWord"))) (arm (PCon "StringList") () (ELit (LString "StringList"))) (arm (PCon "CharArray") () (ELit (LString "CharArray"))) (arm (PCon "IntArray") () (ELit (LString "IntArray"))) (arm (PCon "UntagInt") () (ELit (LString "UntagInt"))) (arm (PCon "UntagChar") () (ELit (LString "UntagChar"))) (arm (PCon "UntagBool") () (ELit (LString "UntagBool"))) (arm (PCon "UnboxFloat") () (ELit (LString "UnboxFloat"))) (arm (PCon "IgnoreSite") () (ELit (LString "IgnoreSite")))))))
(DData Public "NativeResult" () ((variant "ReturnWord" (ConPos)) (variant "TagInt" (ConPos)) (variant "WrapInt" (ConPos)) (variant "BoxFloat" (ConPos)) (variant "ReturnUnit" (ConPos)) (variant "ReturnNever" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NativeResult")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ReturnWord") (PCon "ReturnWord")) () (EVar "True")) (arm (PTuple (PCon "TagInt") (PCon "TagInt")) () (EVar "True")) (arm (PTuple (PCon "WrapInt") (PCon "WrapInt")) () (EVar "True")) (arm (PTuple (PCon "BoxFloat") (PCon "BoxFloat")) () (EVar "True")) (arm (PTuple (PCon "ReturnUnit") (PCon "ReturnUnit")) () (EVar "True")) (arm (PTuple (PCon "ReturnNever") (PCon "ReturnNever")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NativeResult")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ReturnWord") () (ELit (LString "ReturnWord"))) (arm (PCon "TagInt") () (ELit (LString "TagInt"))) (arm (PCon "WrapInt") () (ELit (LString "WrapInt"))) (arm (PCon "BoxFloat") () (ELit (LString "BoxFloat"))) (arm (PCon "ReturnUnit") () (ELit (LString "ReturnUnit"))) (arm (PCon "ReturnNever") () (ELit (LString "ReturnNever")))))))
(DData Public "NativeCallSpec" () ((variant "NativeCallSpec" (ConNamed (field "key" (TyCon "String")) (field "arguments" (TyApp (TyCon "List") (TyCon "NativeArgument"))) (field "result" (TyCon "NativeResult"))))) ())
(DImpl true "Eq" ((TyCon "NativeCallSpec")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "NativeCallSpec" ((rf "key" (PVar "$der$a0")) (rf "arguments" (PVar "$der$a1")) (rf "result" (PVar "$der$a2"))) false) (PRec "NativeCallSpec" ((rf "key" (PVar "$der$b0")) (rf "arguments" (PVar "$der$b1")) (rf "result" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "NativeCallSpec")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "NativeCallSpec" ((rf "key" (PVar "$der$a0")) (rf "arguments" (PVar "$der$a1")) (rf "result" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NativeCallSpec {")) (ELit (LString " key = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", arguments = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", result = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "NativeCall" () ((variant "NativeCall" (ConNamed (field "key" (TyCon "String")) (field "symbol" (TyCon "String")) (field "arguments" (TyApp (TyCon "List") (TyCon "NativeArgument"))) (field "result" (TyCon "NativeResult")) (field "shape" (TyCon "CallableShape")) (field "argumentHeads" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "NativeCall")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "NativeCall" ((rf "key" (PVar "$der$a0")) (rf "symbol" (PVar "$der$a1")) (rf "arguments" (PVar "$der$a2")) (rf "result" (PVar "$der$a3")) (rf "shape" (PVar "$der$a4")) (rf "argumentHeads" (PVar "$der$a5"))) false) (PRec "NativeCall" ((rf "key" (PVar "$der$b0")) (rf "symbol" (PVar "$der$b1")) (rf "arguments" (PVar "$der$b2")) (rf "result" (PVar "$der$b3")) (rf "shape" (PVar "$der$b4")) (rf "argumentHeads" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "NativeCall")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "NativeCall" ((rf "key" (PVar "$der$a0")) (rf "symbol" (PVar "$der$a1")) (rf "arguments" (PVar "$der$a2")) (rf "result" (PVar "$der$a3")) (rf "shape" (PVar "$der$a4")) (rf "argumentHeads" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NativeCall {")) (ELit (LString " key = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", symbol = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", arguments = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", result = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", shape = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", argumentHeads = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
(DData Public "NativeCallFault" () ((variant "NativeCallFault" (ConPos (TyCon "String") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "NativeCallFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NativeCallFault" (PVar "$der$a0") (PVar "$der$a1")) (PCon "NativeCallFault" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "NativeCallFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NativeCallFault" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NativeCallFault ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DImpl true "Display" ((TyCon "NativeCallFault")) () ((im "display" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NativeCallFault" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NativeCallFault ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1")))))))))
(DTypeSig false "nativeSpec" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "NativeArgument")) (TyFun (TyCon "NativeResult") (TyCon "NativeCallSpec")))))
(DFunDef false "nativeSpec" ((PVar "key") (PVar "arguments") (PVar "result")) (ERecordCreate "NativeCallSpec" ((fa "key" (EVar "key")) (fa "arguments" (EVar "arguments")) (fa "result" (EVar "result")))))
(DTypeSig true "nativeCallSpecs" (TyApp (TyCon "List") (TyCon "NativeCallSpec")))
(DFunDef false "nativeCallSpecs" () (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "args"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "getEnv"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "executablePath"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "currentDir"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "environment"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "buildTarget"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processIdRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "hostNameRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "cpuCountRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "isTerminalFd"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "terminalWidthFd"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "terminalHeightFd"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "wallTimeSec"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "monotonicSec"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "sleepMs"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "randomInt"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "randomBool"))) (EListLit (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "randomFloat"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "randomChar"))) (EListLit (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "setSeed"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "randomState"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "osEntropyBytes"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "restoreRandomState"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readLine"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readLineOpt"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readAll"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readAllBytes"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readExactly"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "flushStdout"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "runCommand"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "runCommandBatch"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processSubmitRaw"))) (EVar "launchArguments")) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processStartRaw"))) (EVar "launchArguments")) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processRetryStartRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processCheckStartRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processAbortStartRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processPollExitRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processCloseStdinRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processDisposeRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processSignalRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processTryReadRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processTryWriteRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processStreamFdRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processPidRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "ioPoll"))) (EListLit (EVar "IntArray") (EVar "IntArray") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "ioWatch"))) (EListLit (EVar "PassWord") (EVar "IntArray") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "ioWatchEnd"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "signalWatchRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "signalPendingRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "signalUnwatchRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "panic"))) (EListLit (EVar "PassWord"))) (EVar "ReturnNever")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "panicAt"))) (EListLit (EVar "IgnoreSite") (EVar "PassWord"))) (EVar "ReturnNever")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "indexError"))) (EListLit (EVar "PassWord"))) (EVar "ReturnNever")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "indexErrorAt"))) (EListLit (EVar "UntagInt"))) (EVar "ReturnNever")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "indexErrorAtSite"))) (EListLit (EVar "IgnoreSite") (EVar "UntagInt"))) (EVar "ReturnNever")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "sliceError"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "ReturnNever")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "exit"))) (EListLit (EVar "PassWord"))) (EVar "ReturnNever")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "debugStringLit"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "debugCharLit"))) (EListLit (EVar "UntagChar"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "hashInt"))) (EListLit (EVar "UntagInt"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "hashChar"))) (EListLit (EVar "UntagChar"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "hashBool"))) (EListLit (EVar "UntagBool"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "hashFloat"))) (EListLit (EVar "UnboxFloat"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "hashString"))) (EListLit (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "hashStringHex"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "intToString"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "putStr"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "putStrLn"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "ePutStr"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "ePutStrLn"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readFile"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readFileBytes"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readFileStartRaw"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readFileBlockStartRaw"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readJobTakeRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readJobCancelRaw"))) (EListLit (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readJobWaitRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "poolRoomWaitRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "copyFileRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "writeFileBytes"))) (EListLit (EVar "PassWord") (EVar "IntArray") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileExists"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "pathEntryExists"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "statFile"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "writeFile"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "appendFile"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "rename"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "renameLink"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "removeFile"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "makeDir"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "createPrivateEntryRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "removeDir"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "listDir"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileOpenReadRaw"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileOpenWriteRaw"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileOpenAppendRaw"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileReadRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileWriteRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "IntArray") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileWriteBlockRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileSeekReadRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileSeekWriteRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileCloseReadRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileCloseWriteRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "writeFileMode"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "appendFileExceptStdout"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileMode"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "isSymlink"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "setFileMode"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "makeTempDir"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readLink"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "createSymlink"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "setModifiedTime"))) (EListLit (EVar "PassWord") (EVar "UnboxFloat") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "canonicalizePath"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fsync"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "hashFile"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "buildFingerprint"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "buildCommit"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "buildDate"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "allocBytes"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "regionEnter"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "regionLeave"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stashRunStdout"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "enableRunStdoutFlush"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "setAbortReport"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "charToStr"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "charFromCode"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringToChars"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringFromChars"))) (EListLit (EVar "CharArray"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringToUtf8Bytes"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringFromUtf8Bytes"))) (EListLit (EVar "IntArray"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringSlice"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringSliceBytes"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringCodepointAtByte"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringIndexOf"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringLastIndexOf"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringToInt"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringToFloat"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringCompare"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "charIsAlpha"))) (EListLit (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "charIsSpace"))) (EListLit (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "charIsUpper"))) (EListLit (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "charIsLower"))) (EListLit (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "charIsPunct"))) (EListLit (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "charToUpper"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "charToLower"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringToUpper"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringToLower"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringConcat"))) (EListLit (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringReverse"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringJoin"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringStartsWith"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringEndsWith"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringCountOccurrences"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringFindBytesFrom"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "floatToString"))) (EListLit (EVar "UnboxFloat"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "floatToFixed"))) (EListLit (EVar "UntagInt") (EVar "UnboxFloat"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "floatToSignificant"))) (EListLit (EVar "UntagInt") (EVar "UnboxFloat"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "intBitsToFloat"))) (EListLit (EVar "UntagInt"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "bytesToFloat64"))) (EListLit (EVar "PassWord") (EVar "UntagInt"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "floatToBytes64"))) (EListLit (EVar "UnboxFloat"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "floatRem"))) (EListLit (EVar "UnboxFloat") (EVar "UnboxFloat"))) (EVar "BoxFloat")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "bitAnd"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "bitOr"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "bitXor"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "shiftLeft"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "shiftRight"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "intBitAnd"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "intBitOr"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "intBitXor"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "intShiftLeft"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "intShiftRight"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "bitNot"))) (EListLit (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "intBitNot"))) (EListLit (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockMake"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockLength"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockGetUnsafe"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockSetUnsafe"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockCopyUnsafe"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockBlit"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockFromIntArray"))) (EListLit (EVar "IntArray"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockToIntArray"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockFromString"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockToString"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockWriteStdout"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockWriteStderr"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "sha256Native"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "arrayMake"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "arrayCopy"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "arrayFromList"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "arrayBlit"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "arrayFill"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnUnit"))) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "nativeSpec") (EVar "name")) (EListLit (EVar "UnboxFloat"))) (EVar "BoxFloat")))) (EListLit (ELit (LString "sqrt")) (ELit (LString "cbrt")) (ELit (LString "exp")) (ELit (LString "log")) (ELit (LString "log2")) (ELit (LString "log10")) (ELit (LString "sin")) (ELit (LString "cos")) (ELit (LString "tan")) (ELit (LString "asin")) (ELit (LString "acos")) (ELit (LString "atan")) (ELit (LString "sinh")) (ELit (LString "cosh")) (ELit (LString "tanh")) (ELit (LString "floor")) (ELit (LString "ceil")) (ELit (LString "round")) (ELit (LString "trunc"))))) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "nativeSpec") (EVar "name")) (EListLit (EVar "UnboxFloat") (EVar "UnboxFloat"))) (EVar "BoxFloat")))) (EListLit (ELit (LString "pow")) (ELit (LString "atan2")) (ELit (LString "hypot"))))))
(DTypeSig false "launchArguments" (TyApp (TyCon "List") (TyCon "NativeArgument")))
(DFunDef false "launchArguments" () (EListLit (EVar "PassWord") (EVar "StringList") (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "StringList")))
(DTypeSig false "emitterCallSpecs" (TyApp (TyCon "List") (TyCon "NativeCallSpec")))
(DFunDef false "emitterCallSpecs" () (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "arity") (PVar "names"))) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "nativeSpec") (EVar "name")) (EApp (EApp (EVar "replicate") (EVar "arity")) (EVar "PassWord"))) (EVar "ReturnWord")))) (EVar "names")))) (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LString "stdioOpenRaw")) (ELit (LString "stdioReleaseRaw")) (ELit (LString "netListenPort")) (ELit (LString "netTcpAccept")) (ELit (LString "netClose")) (ELit (LString "netCloseListener")) (ELit (LString "netConnectCheck")) (ELit (LString "netTryAccept")))) (ETuple (ELit (LInt 2)) (EListLit (ELit (LString "stdioTryReadRaw")) (ELit (LString "stdioFdRaw")) (ELit (LString "netSend")) (ELit (LString "netRecv")) (ELit (LString "netShutdown")) (ELit (LString "netSetTimeout")) (ELit (LString "netSetNonblock")) (ELit (LString "netSetNonblockListener")) (ELit (LString "netTryRecv")) (ELit (LString "netTryRecvBytes")) (ELit (LString "netTrySend")))) (ETuple (ELit (LInt 3)) (EListLit (ELit (LString "netSendFrom")) (ELit (LString "netTrySendFrom")))) (ETuple (ELit (LInt 4)) (EListLit (ELit (LString "stdioTryWriteRaw")) (ELit (LString "netSendBytesFrom")) (ELit (LString "netTrySendBytesFrom")))))) (EBinOp "::" (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "netResolve"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "nativeSpec") (EVar "name")) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")))) (EListLit (ELit (LString "netTcpConnect")) (ELit (LString "netTcpListen")) (ELit (LString "netConnectStart")))))))
(DTypeSig false "emitterLeaves" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "emitterLeaves" () (EApp (EApp (EVar "map") (ELam ((PVar "spec")) (EFieldAccess (EAnnot (EVar "spec") (TyCon "NativeCallSpec")) "key"))) (EVar "emitterCallSpecs")))
(DTypeSig false "hostLeaves" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "hostLeaves" () (EListLit (ELit (LString "processSubmitRaw")) (ELit (LString "processStartRaw")) (ELit (LString "processRetryStartRaw")) (ELit (LString "processCheckStartRaw")) (ELit (LString "processAbortStartRaw")) (ELit (LString "processPollExitRaw")) (ELit (LString "processCloseStdinRaw")) (ELit (LString "processDisposeRaw")) (ELit (LString "processSignalRaw")) (ELit (LString "processTryReadRaw")) (ELit (LString "processTryWriteRaw")) (ELit (LString "processStreamFdRaw")) (ELit (LString "processPidRaw")) (ELit (LString "ioPoll")) (ELit (LString "ioWatch")) (ELit (LString "ioWatchEnd")) (ELit (LString "signalWatchRaw")) (ELit (LString "signalPendingRaw")) (ELit (LString "signalUnwatchRaw"))))
(DTypeSig true "inertCalls" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "inertCalls" () (EListLit (ELit (LString "setAbortReport")) (ELit (LString "stashRunStdout")) (ELit (LString "enableRunStdoutFlush"))))
(DTypeSig true "nativeArgumentType" (TyFun (TyCon "NativeArgument") (TyCon "AbiType")))
(DFunDef false "nativeArgumentType" ((PCon "UnboxFloat")) (EVar "AbiDouble"))
(DFunDef false "nativeArgumentType" (PWild) (EVar "AbiWord"))
(DTypeSig true "nativeResultType" (TyFun (TyCon "NativeResult") (TyCon "AbiType")))
(DFunDef false "nativeResultType" ((PCon "BoxFloat")) (EVar "AbiDouble"))
(DFunDef false "nativeResultType" ((POr (PCon "ReturnUnit") (PCon "ReturnNever"))) (EVar "AbiVoid"))
(DFunDef false "nativeResultType" (PWild) (EVar "AbiWord"))
(DTypeSig false "argumentMatches" (TyFun (TyTuple (TyCon "NativeArgument") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "argumentMatches" ((PTuple (POr (PCon "UntagInt") (PCon "IgnoreSite")) (PVar "head"))) (EBinOp "==" (EVar "head") (ELit (LString "Int"))))
(DFunDef false "argumentMatches" ((PTuple (PCon "UntagChar") (PVar "head"))) (EBinOp "==" (EVar "head") (ELit (LString "Char"))))
(DFunDef false "argumentMatches" ((PTuple (PCon "UntagBool") (PVar "head"))) (EBinOp "==" (EVar "head") (ELit (LString "Bool"))))
(DFunDef false "argumentMatches" ((PTuple (PCon "UnboxFloat") (PVar "head"))) (EBinOp "==" (EVar "head") (ELit (LString "Float"))))
(DFunDef false "argumentMatches" ((PTuple (PCon "StringList") (PVar "head"))) (EBinOp "==" (EVar "head") (ELit (LString "List"))))
(DFunDef false "argumentMatches" ((PTuple (POr (PCon "IntArray") (PCon "CharArray")) (PVar "head"))) (EBinOp "==" (EVar "head") (ELit (LString "Array"))))
(DFunDef false "argumentMatches" ((PTuple (PCon "PassWord") (PVar "head"))) (EBinOp "/=" (EVar "head") (ELit (LString ""))))
(DTypeSig false "resultMatches" (TyFun (TyCon "NativeResult") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "resultMatches" ((PCon "BoxFloat") (PVar "head")) (EBinOp "==" (EVar "head") (ELit (LString "Float"))))
(DFunDef false "resultMatches" ((PCon "ReturnUnit") (PVar "head")) (EBinOp "==" (EVar "head") (ELit (LString "Unit"))))
(DFunDef false "resultMatches" ((PCon "TagInt") (PVar "head")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "head") (ELit (LString "Int"))) (EBinOp "==" (EVar "head") (ELit (LString "Bool")))) (EBinOp "==" (EVar "head") (ELit (LString "Char")))))
(DFunDef false "resultMatches" ((PCon "WrapInt") (PVar "head")) (EBinOp "==" (EVar "head") (ELit (LString "Int"))))
(DFunDef false "resultMatches" ((PCon "ReturnWord") (PVar "head")) (EBinOp "&&" (EBinOp "/=" (EVar "head") (ELit (LString ""))) (EBinOp "/=" (EVar "head") (ELit (LString "Unit")))))
(DFunDef false "resultMatches" ((PCon "ReturnNever") (PVar "head")) (EBinOp "/=" (EVar "head") (ELit (LString ""))))
(DTypeSig false "require" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyCon "Unit"))))))
(DFunDef false "require" ((PVar "key") (PVar "valid") (PVar "reason")) (EIf (EVar "valid") (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EVar "NativeCallFault") (EVar "key")) (EVar "reason")))))
(DTypeSig false "uniqueIndex" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyVar "a"))))))
(DFunDef false "uniqueIndex" ((PVar "reason") (PVar "pairs")) (ELetGroup ((lgb "go" (clause ((PVar "index") (PList)) (EApp (EVar "Ok") (EVar "index"))) (clause ((PVar "index") (PCons (PTuple (PVar "key") (PVar "value")) (PVar "rest"))) (EIf (EApp (EApp (EVar "M.has") (EVar "key")) (EVar "index")) (EApp (EVar "Err") (EApp (EApp (EVar "NativeCallFault") (EVar "key")) (EVar "reason"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EVar "value")) (EVar "index"))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "empty")) (EVar "pairs"))))
(DTypeSig true "buildNativeCalls" (TyFun (TyApp (TyCon "List") (TyCon "NativeCallSpec")) (TyFun (TyApp (TyCon "List") (TyCon "ExternRow")) (TyFun (TyApp (TyCon "List") (TyCon "RuntimeAbiRow")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CallableShape"))) (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyCon "List") (TyCon "NativeCall"))))))))
(DFunDef false "buildNativeCalls" ((PVar "specs") (PVar "catalog") (PVar "prototypes") (PVar "shapes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "uniqueIndex") (ELit (LString "duplicate extern catalog row"))) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "rowName") (EVar "row")) (EVar "row")))) (EVar "catalog")))) (ELam ((PVar "rows")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "uniqueIndex") (ELit (LString "duplicate C prototype"))) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EFieldAccess (EAnnot (EVar "row") (TyCon "RuntimeAbiRow")) "name") (EVar "row")))) (EVar "prototypes")))) (ELam ((PVar "abi")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "uniqueIndex") (ELit (LString "duplicate source callable shape"))) (EVar "shapes"))) (ELam ((PVar "source")) (EApp (EApp (EApp (EApp (EVar "checkSpecs") (EVar "rows")) (EVar "abi")) (EVar "source")) (EVar "specs")))))))))
(DTypeSig false "checkSpecs" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "ExternRow")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "RuntimeAbiRow")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "CallableShape")) (TyFun (TyApp (TyCon "List") (TyCon "NativeCallSpec")) (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyCon "List") (TyCon "NativeCall"))))))))
(DFunDef false "checkSpecs" ((PVar "rows") (PVar "abi") (PVar "source") (PVar "specs")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PVar "seen") (PCons (PVar "raw") (PVar "rest"))) (ELet false (PVar "spec") (EAnnot (EVar "raw") (TyCon "NativeCallSpec")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "require") (EFieldAccess (EVar "spec") "key")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EFieldAccess (EVar "spec") "key")) (EVar "seen")))) (ELit (LString "duplicate native call plan")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "spec") "key")) (EVar "rows")) (arm (PCon "Some" (PVar "row")) () (EApp (EVar "Ok") (EVar "row"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "NativeCallFault") (EFieldAccess (EVar "spec") "key")) (ELit (LString "missing extern catalog row"))))))) (ELam ((PVar "row")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "rowLlvm") (EVar "row")) (arm (PCon "CSymbol" (PCon "LlvmEnv") (PVar "symbol")) ((GBool (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "args"))) (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "getEnv")))))) (EApp (EVar "Ok") (EVar "symbol"))) (arm (PCon "CSymbol" (PCon "LlvmPerf") (PVar "symbol")) ((GBool (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "wallTimeSec"))) (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "monotonicSec")))) (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "sleepMs")))) (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "allocBytes")))) (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "regionEnter")))) (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "regionLeave")))))) (EApp (EVar "Ok") (EVar "symbol"))) (arm (PCon "CSymbol" (PCon "LlvmAbort") (PVar "symbol")) ((GBool (EBinOp "==" (EFieldAccess (EVar "spec") "result") (EVar "ReturnNever")))) (EApp (EVar "Ok") (EVar "symbol"))) (arm (PCon "CSymbol" (PCon "LlvmNet") (PVar "symbol")) ((GBool (EBinOp "||" (EApp (EApp (EVar "elem") (EFieldAccess (EVar "spec") "key")) (EVar "hostLeaves")) (EApp (EApp (EVar "elem") (EFieldAccess (EVar "spec") "key")) (EVar "emitterLeaves"))))) (EApp (EVar "Ok") (EVar "symbol"))) (arm (PCon "CSymbol" (POr (PCon "LlvmStr") (PCon "LlvmNum") (PCon "LlvmArrLeaf") (PCon "LlvmChar") (PCon "LlvmStrChar") (PCon "LlvmUnicode") (PCon "LlvmAdt") (PCon "LlvmFile") (PCon "LlvmIo") (PCon "LlvmHash") (PCon "LlvmDebugLit") (PCon "LlvmByteBlock") (PCon "LlvmBit") (PCon "LlvmRng")) (PVar "symbol")) () (EApp (EVar "Ok") (EVar "symbol"))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "NativeCallFault") (EFieldAccess (EVar "spec") "key")) (ELit (LString "extern is not an admitted native leaf"))))))) (ELam ((PVar "symbol")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "spec") "key")) (EVar "source")) (arm (PCon "Some" (PVar "shape")) () (EApp (EVar "Ok") (EVar "shape"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "NativeCallFault") (EFieldAccess (EVar "spec") "key")) (ELit (LString "missing source callable shape"))))))) (ELam ((PVar "shape")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "M.get") (EVar "symbol")) (EVar "abi")) (arm (PCon "Some" (PVar "prototype")) () (EApp (EVar "Ok") (EVar "prototype"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "NativeCallFault") (EFieldAccess (EVar "spec") "key")) (ELit (LString "missing C prototype"))))))) (ELam ((PVar "prototype")) (ELet false (PVar "grants") (EApp (EVar "runtimePathCount") (EFieldAccess (EVar "spec") "key")) (ELet false (PVar "heads") (EBinOp "++" (EFieldAccess (EVar "shape") "parameterHeads") (EApp (EApp (EVar "map") (ELam (PWild) (ELit (LString "List")))) (ERangeList (ELit (LInt 0)) (EVar "grants") false))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "require") (EFieldAccess (EVar "spec") "key")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EBinOp "+" (EFieldAccess (EVar "shape") "writtenValueArity") (EVar "grants")) (EFieldAccess (EVar "shape") "loweredCoreArity")) (EBinOp "==" (EFieldAccess (EVar "shape") "loweredCoreArity") (EApp (EVar "length") (EFieldAccess (EVar "spec") "arguments")))) (EBinOp "==" (EApp (EVar "length") (EFieldAccess (EVar "shape") "parameterHeads")) (EFieldAccess (EVar "shape") "writtenValueArity")))) (ELit (LString "native call arity mismatch")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "require") (EFieldAccess (EVar "spec") "key")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "all") (EVar "argumentMatches")) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "spec") "arguments")) (EVar "heads"))) (EApp (EApp (EVar "all") (ELam ((PTuple (PVar "index") (PVar "argument"))) (EBinOp "||" (EBinOp "<" (EVar "index") (EFieldAccess (EVar "shape") "writtenValueArity")) (EBinOp "==" (EVar "argument") (EVar "StringList"))))) (EApp (EApp (EVar "zip") (ERangeList (ELit (LInt 0)) (EApp (EVar "length") (EFieldAccess (EVar "spec") "arguments")) false)) (EFieldAccess (EVar "spec") "arguments")))) (EApp (EApp (EVar "all") (ELam ((PTuple (PVar "index") (PVar "argument"))) (EBinOp "||" (EBinOp "/=" (EVar "argument") (EVar "IgnoreSite")) (EBinOp "&&" (EBinOp "==" (EVar "index") (ELit (LInt 0))) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "panicAt"))) (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "indexErrorAtSite")))))))) (EApp (EApp (EVar "zip") (ERangeList (ELit (LInt 0)) (EApp (EVar "length") (EFieldAccess (EVar "spec") "arguments")) false)) (EFieldAccess (EVar "spec") "arguments")))) (EApp (EApp (EVar "resultMatches") (EFieldAccess (EVar "spec") "result")) (EFieldAccess (EVar "shape") "resultHead")))) (ELit (LString "native conversion disagrees with source type")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "require") (EFieldAccess (EVar "spec") "key")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "prototype") "noReturn") (EBinOp "==" (EFieldAccess (EVar "spec") "result") (EVar "ReturnNever"))) (EBinOp "==" (EFieldAccess (EVar "prototype") "parameters") (EApp (EApp (EVar "map") (EVar "nativeArgumentType")) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "IgnoreSite")))) (EFieldAccess (EVar "spec") "arguments"))))) (EBinOp "==" (EFieldAccess (EVar "prototype") "result") (EApp (EVar "nativeResultType") (EFieldAccess (EVar "spec") "result"))))) (ELit (LString "native conversion disagrees with C prototype")))) (ELam (PWild) (ELet false (PVar "call") (ERecordCreate "NativeCall" ((fa "key" (EFieldAccess (EVar "spec") "key")) (fa "symbol" (EVar "symbol")) (fa "arguments" (EFieldAccess (EVar "spec") "arguments")) (fa "result" (EFieldAccess (EVar "spec") "result")) (fa "shape" (EVar "shape")) (fa "argumentHeads" (EVar "heads")))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "call") (EVar "$sec$s")))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "spec") "key")) (ELit LUnit)) (EVar "seen"))) (EVar "rest")))))))))))))))))))))))))) (EApp (EApp (EVar "go") (EVar "empty")) (EVar "specs"))))
(DTypeSig false "callsOf" (TyFun (TyApp (TyCon "List") (TyCon "NativeCallSpec")) (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyCon "List") (TyCon "NativeCall")))))
(DFunDef false "callsOf" ((PVar "specs")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "runtimeAbiRows") (EVar "runtimeDecls")) (arm (PCon "Ok" (PVar "rows")) () (EApp (EVar "Ok") (EVar "rows"))) (arm (PCon "Err" (PVar "error")) () (EApp (EVar "Err") (EApp (EApp (EVar "NativeCallFault") (ELit (LString "runtime"))) (EApp (EVar "display") (EVar "error"))))))) (ELam ((PVar "prototypes")) (EApp (EApp (EApp (EApp (EVar "buildNativeCalls") (EVar "specs")) (EVar "catalogRows")) (EVar "prototypes")) (EVar "R.runtimeAbiRows")))))
(DTypeSig false "indexOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyCon "List") (TyCon "NativeCall"))) (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "NativeCall")))))
(DFunDef false "indexOf" () (EApp (EVar "map") (ELam ((PVar "calls")) (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "call")) (ETuple (EFieldAccess (EAnnot (EVar "call") (TyCon "NativeCall")) "key") (EVar "call")))) (EVar "calls"))))))
(DTypeSig true "nativeCalls" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyCon "List") (TyCon "NativeCall")))))
(DFunDef false "nativeCalls" (PWild) (EApp (EVar "callsOf") (EVar "nativeCallSpecs")))
(DTypeSig false "nativeIndex" (TyApp (TyCon "Memo") (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "NativeCall")))))
(DFunDef false "nativeIndex" () (EApp (EVar "memoNew") (ELam (PWild) (EApp (EVar "indexOf") (EApp (EVar "nativeCalls") (ELit LUnit))))))
(DTypeSig true "nativeCall" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyCon "Option") (TyCon "NativeCall")))))
(DFunDef false "nativeCall" ((PVar "key")) (EApp (EApp (EVar "map") (EApp (EVar "M.get") (EVar "key"))) (EApp (EVar "memoGet") (EVar "nativeIndex"))))
(DTypeSig false "emitterIndex" (TyApp (TyCon "Memo") (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "NativeCall")))))
(DFunDef false "emitterIndex" () (EApp (EVar "memoNew") (ELam (PWild) (EApp (EVar "indexOf") (EApp (EVar "callsOf") (EBinOp "++" (EVar "nativeCallSpecs") (EVar "emitterCallSpecs")))))))
(DTypeSig true "emitterCall" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyCon "Option") (TyCon "NativeCall")))))
(DFunDef false "emitterCall" ((PVar "key")) (EApp (EApp (EVar "map") (EApp (EVar "M.get") (EVar "key"))) (EApp (EVar "memoGet") (EVar "emitterIndex"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "ExternRow" false) (mem "Disposition" true) (mem "LlvmFamily" true) (mem "catalogRows" false) (mem "rowName" false) (mem "rowLlvm" false))))
(DUse false (UseGroup ("backend" "llvm_preamble") ((mem "runtimeDecls" false))))
(DUse false (UseGroup ("backend" "runtime_c_abi") ((mem "AbiType" true) (mem "RuntimeAbiRow" false) (mem "runtimeAbiRows" false))))
(DUse false (UseAlias ("types" "runtime_abi_data") "R"))
(DUse false (UseGroup ("types" "runtime_abi_types") ((mem "CallableShape" false))))
(DUse false (UseGroup ("types" "runtime_grants") ((mem "runtimePathCount" false))))
(DUse false (UseGroup ("support" "memo") ((mem "Memo" false) (mem "memoGet" false) (mem "memoNew" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "replicate" false) (mem "zip" false))))
(DData Public "NativeArgument" () ((variant "PassWord" (ConPos)) (variant "StringList" (ConPos)) (variant "CharArray" (ConPos)) (variant "IntArray" (ConPos)) (variant "UntagInt" (ConPos)) (variant "UntagChar" (ConPos)) (variant "UntagBool" (ConPos)) (variant "UnboxFloat" (ConPos)) (variant "IgnoreSite" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NativeArgument")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PassWord") (PCon "PassWord")) () (EVar "True")) (arm (PTuple (PCon "StringList") (PCon "StringList")) () (EVar "True")) (arm (PTuple (PCon "CharArray") (PCon "CharArray")) () (EVar "True")) (arm (PTuple (PCon "IntArray") (PCon "IntArray")) () (EVar "True")) (arm (PTuple (PCon "UntagInt") (PCon "UntagInt")) () (EVar "True")) (arm (PTuple (PCon "UntagChar") (PCon "UntagChar")) () (EVar "True")) (arm (PTuple (PCon "UntagBool") (PCon "UntagBool")) () (EVar "True")) (arm (PTuple (PCon "UnboxFloat") (PCon "UnboxFloat")) () (EVar "True")) (arm (PTuple (PCon "IgnoreSite") (PCon "IgnoreSite")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NativeArgument")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "PassWord") () (ELit (LString "PassWord"))) (arm (PCon "StringList") () (ELit (LString "StringList"))) (arm (PCon "CharArray") () (ELit (LString "CharArray"))) (arm (PCon "IntArray") () (ELit (LString "IntArray"))) (arm (PCon "UntagInt") () (ELit (LString "UntagInt"))) (arm (PCon "UntagChar") () (ELit (LString "UntagChar"))) (arm (PCon "UntagBool") () (ELit (LString "UntagBool"))) (arm (PCon "UnboxFloat") () (ELit (LString "UnboxFloat"))) (arm (PCon "IgnoreSite") () (ELit (LString "IgnoreSite")))))))
(DData Public "NativeResult" () ((variant "ReturnWord" (ConPos)) (variant "TagInt" (ConPos)) (variant "WrapInt" (ConPos)) (variant "BoxFloat" (ConPos)) (variant "ReturnUnit" (ConPos)) (variant "ReturnNever" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NativeResult")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ReturnWord") (PCon "ReturnWord")) () (EVar "True")) (arm (PTuple (PCon "TagInt") (PCon "TagInt")) () (EVar "True")) (arm (PTuple (PCon "WrapInt") (PCon "WrapInt")) () (EVar "True")) (arm (PTuple (PCon "BoxFloat") (PCon "BoxFloat")) () (EVar "True")) (arm (PTuple (PCon "ReturnUnit") (PCon "ReturnUnit")) () (EVar "True")) (arm (PTuple (PCon "ReturnNever") (PCon "ReturnNever")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NativeResult")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ReturnWord") () (ELit (LString "ReturnWord"))) (arm (PCon "TagInt") () (ELit (LString "TagInt"))) (arm (PCon "WrapInt") () (ELit (LString "WrapInt"))) (arm (PCon "BoxFloat") () (ELit (LString "BoxFloat"))) (arm (PCon "ReturnUnit") () (ELit (LString "ReturnUnit"))) (arm (PCon "ReturnNever") () (ELit (LString "ReturnNever")))))))
(DData Public "NativeCallSpec" () ((variant "NativeCallSpec" (ConNamed (field "key" (TyCon "String")) (field "arguments" (TyApp (TyCon "List") (TyCon "NativeArgument"))) (field "result" (TyCon "NativeResult"))))) ())
(DImpl true "Eq" ((TyCon "NativeCallSpec")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "NativeCallSpec" ((rf "key" (PVar "$der$a0")) (rf "arguments" (PVar "$der$a1")) (rf "result" (PVar "$der$a2"))) false) (PRec "NativeCallSpec" ((rf "key" (PVar "$der$b0")) (rf "arguments" (PVar "$der$b1")) (rf "result" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "NativeCallSpec")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "NativeCallSpec" ((rf "key" (PVar "$der$a0")) (rf "arguments" (PVar "$der$a1")) (rf "result" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NativeCallSpec {")) (ELit (LString " key = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", arguments = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", result = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "NativeCall" () ((variant "NativeCall" (ConNamed (field "key" (TyCon "String")) (field "symbol" (TyCon "String")) (field "arguments" (TyApp (TyCon "List") (TyCon "NativeArgument"))) (field "result" (TyCon "NativeResult")) (field "shape" (TyCon "CallableShape")) (field "argumentHeads" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "NativeCall")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "NativeCall" ((rf "key" (PVar "$der$a0")) (rf "symbol" (PVar "$der$a1")) (rf "arguments" (PVar "$der$a2")) (rf "result" (PVar "$der$a3")) (rf "shape" (PVar "$der$a4")) (rf "argumentHeads" (PVar "$der$a5"))) false) (PRec "NativeCall" ((rf "key" (PVar "$der$b0")) (rf "symbol" (PVar "$der$b1")) (rf "arguments" (PVar "$der$b2")) (rf "result" (PVar "$der$b3")) (rf "shape" (PVar "$der$b4")) (rf "argumentHeads" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "NativeCall")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "NativeCall" ((rf "key" (PVar "$der$a0")) (rf "symbol" (PVar "$der$a1")) (rf "arguments" (PVar "$der$a2")) (rf "result" (PVar "$der$a3")) (rf "shape" (PVar "$der$a4")) (rf "argumentHeads" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NativeCall {")) (ELit (LString " key = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", symbol = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", arguments = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", result = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", shape = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", argumentHeads = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
(DData Public "NativeCallFault" () ((variant "NativeCallFault" (ConPos (TyCon "String") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "NativeCallFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NativeCallFault" (PVar "$der$a0") (PVar "$der$a1")) (PCon "NativeCallFault" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "NativeCallFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NativeCallFault" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NativeCallFault ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DImpl true "Display" ((TyCon "NativeCallFault")) () ((im "display" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NativeCallFault" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NativeCallFault ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1")))))))))
(DTypeSig false "nativeSpec" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "NativeArgument")) (TyFun (TyCon "NativeResult") (TyCon "NativeCallSpec")))))
(DFunDef false "nativeSpec" ((PVar "key") (PVar "arguments") (PVar "result")) (ERecordCreate "NativeCallSpec" ((fa "key" (EVar "key")) (fa "arguments" (EVar "arguments")) (fa "result" (EVar "result")))))
(DTypeSig true "nativeCallSpecs" (TyApp (TyCon "List") (TyCon "NativeCallSpec")))
(DFunDef false "nativeCallSpecs" () (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "args"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "getEnv"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "executablePath"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "currentDir"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "environment"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "buildTarget"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processIdRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "hostNameRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "cpuCountRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "isTerminalFd"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "terminalWidthFd"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "terminalHeightFd"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "wallTimeSec"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "monotonicSec"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "sleepMs"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "randomInt"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "randomBool"))) (EListLit (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "randomFloat"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "randomChar"))) (EListLit (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "setSeed"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "randomState"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "osEntropyBytes"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "restoreRandomState"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readLine"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readLineOpt"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readAll"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readAllBytes"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readExactly"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "flushStdout"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "runCommand"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "runCommandBatch"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processSubmitRaw"))) (EVar "launchArguments")) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processStartRaw"))) (EVar "launchArguments")) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processRetryStartRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processCheckStartRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processAbortStartRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processPollExitRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processCloseStdinRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processDisposeRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processSignalRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processTryReadRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processTryWriteRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processStreamFdRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "processPidRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "ioPoll"))) (EListLit (EVar "IntArray") (EVar "IntArray") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "ioWatch"))) (EListLit (EVar "PassWord") (EVar "IntArray") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "ioWatchEnd"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "signalWatchRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "signalPendingRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "signalUnwatchRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "panic"))) (EListLit (EVar "PassWord"))) (EVar "ReturnNever")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "panicAt"))) (EListLit (EVar "IgnoreSite") (EVar "PassWord"))) (EVar "ReturnNever")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "indexError"))) (EListLit (EVar "PassWord"))) (EVar "ReturnNever")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "indexErrorAt"))) (EListLit (EVar "UntagInt"))) (EVar "ReturnNever")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "indexErrorAtSite"))) (EListLit (EVar "IgnoreSite") (EVar "UntagInt"))) (EVar "ReturnNever")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "sliceError"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "ReturnNever")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "exit"))) (EListLit (EVar "PassWord"))) (EVar "ReturnNever")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "debugStringLit"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "debugCharLit"))) (EListLit (EVar "UntagChar"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "hashInt"))) (EListLit (EVar "UntagInt"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "hashChar"))) (EListLit (EVar "UntagChar"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "hashBool"))) (EListLit (EVar "UntagBool"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "hashFloat"))) (EListLit (EVar "UnboxFloat"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "hashString"))) (EListLit (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "hashStringHex"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "intToString"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "putStr"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "putStrLn"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "ePutStr"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "ePutStrLn"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readFile"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readFileBytes"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readFileStartRaw"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readFileBlockStartRaw"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readJobTakeRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readJobCancelRaw"))) (EListLit (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readJobWaitRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "poolRoomWaitRaw"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "copyFileRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "writeFileBytes"))) (EListLit (EVar "PassWord") (EVar "IntArray") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileExists"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "pathEntryExists"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "statFile"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "writeFile"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "appendFile"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "rename"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "renameLink"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "removeFile"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "makeDir"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "createPrivateEntryRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "removeDir"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "listDir"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileOpenReadRaw"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileOpenWriteRaw"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileOpenAppendRaw"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileReadRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileWriteRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "IntArray") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileWriteBlockRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileSeekReadRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileSeekWriteRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileCloseReadRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileCloseWriteRaw"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "writeFileMode"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "appendFileExceptStdout"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fileMode"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "isSymlink"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "setFileMode"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "makeTempDir"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "readLink"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "createSymlink"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "setModifiedTime"))) (EListLit (EVar "PassWord") (EVar "UnboxFloat") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "canonicalizePath"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "fsync"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "hashFile"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "buildFingerprint"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "buildCommit"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "buildDate"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "allocBytes"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "regionEnter"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "regionLeave"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stashRunStdout"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "enableRunStdoutFlush"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "setAbortReport"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "charToStr"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "charFromCode"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringToChars"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringFromChars"))) (EListLit (EVar "CharArray"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringToUtf8Bytes"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringFromUtf8Bytes"))) (EListLit (EVar "IntArray"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringSlice"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringSliceBytes"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringCodepointAtByte"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringIndexOf"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringLastIndexOf"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringToInt"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringToFloat"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringCompare"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "charIsAlpha"))) (EListLit (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "charIsSpace"))) (EListLit (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "charIsUpper"))) (EListLit (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "charIsLower"))) (EListLit (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "charIsPunct"))) (EListLit (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "charToUpper"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "charToLower"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringToUpper"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringToLower"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringConcat"))) (EListLit (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringReverse"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringJoin"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringStartsWith"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringEndsWith"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringCountOccurrences"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "TagInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "stringFindBytesFrom"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "floatToString"))) (EListLit (EVar "UnboxFloat"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "floatToFixed"))) (EListLit (EVar "UntagInt") (EVar "UnboxFloat"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "floatToSignificant"))) (EListLit (EVar "UntagInt") (EVar "UnboxFloat"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "intBitsToFloat"))) (EListLit (EVar "UntagInt"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "bytesToFloat64"))) (EListLit (EVar "PassWord") (EVar "UntagInt"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "floatToBytes64"))) (EListLit (EVar "UnboxFloat"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "floatRem"))) (EListLit (EVar "UnboxFloat") (EVar "UnboxFloat"))) (EVar "BoxFloat")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "bitAnd"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "bitOr"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "bitXor"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "shiftLeft"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "shiftRight"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "intBitAnd"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "intBitOr"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "intBitXor"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "intShiftLeft"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "intShiftRight"))) (EListLit (EVar "UntagInt") (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "bitNot"))) (EListLit (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "intBitNot"))) (EListLit (EVar "UntagInt"))) (EVar "WrapInt")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockMake"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockLength"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockGetUnsafe"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockSetUnsafe"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockCopyUnsafe"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockBlit"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockFromIntArray"))) (EListLit (EVar "IntArray"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockToIntArray"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockFromString"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockToString"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockWriteStdout"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "byteBlockWriteStderr"))) (EListLit (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "sha256Native"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "arrayMake"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "arrayCopy"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "arrayFromList"))) (EListLit (EVar "PassWord"))) (EVar "ReturnWord")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "arrayBlit"))) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnUnit")) (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "arrayFill"))) (EListLit (EVar "PassWord") (EVar "PassWord"))) (EVar "ReturnUnit"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "nativeSpec") (EVar "name")) (EListLit (EVar "UnboxFloat"))) (EVar "BoxFloat")))) (EListLit (ELit (LString "sqrt")) (ELit (LString "cbrt")) (ELit (LString "exp")) (ELit (LString "log")) (ELit (LString "log2")) (ELit (LString "log10")) (ELit (LString "sin")) (ELit (LString "cos")) (ELit (LString "tan")) (ELit (LString "asin")) (ELit (LString "acos")) (ELit (LString "atan")) (ELit (LString "sinh")) (ELit (LString "cosh")) (ELit (LString "tanh")) (ELit (LString "floor")) (ELit (LString "ceil")) (ELit (LString "round")) (ELit (LString "trunc"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "nativeSpec") (EVar "name")) (EListLit (EVar "UnboxFloat") (EVar "UnboxFloat"))) (EVar "BoxFloat")))) (EListLit (ELit (LString "pow")) (ELit (LString "atan2")) (ELit (LString "hypot"))))))
(DTypeSig false "launchArguments" (TyApp (TyCon "List") (TyCon "NativeArgument")))
(DFunDef false "launchArguments" () (EListLit (EVar "PassWord") (EVar "StringList") (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "PassWord") (EVar "StringList")))
(DTypeSig false "emitterCallSpecs" (TyApp (TyCon "List") (TyCon "NativeCallSpec")))
(DFunDef false "emitterCallSpecs" () (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "arity") (PVar "names"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "nativeSpec") (EVar "name")) (EApp (EApp (EVar "replicate") (EVar "arity")) (EVar "PassWord"))) (EVar "ReturnWord")))) (EVar "names")))) (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LString "stdioOpenRaw")) (ELit (LString "stdioReleaseRaw")) (ELit (LString "netListenPort")) (ELit (LString "netTcpAccept")) (ELit (LString "netClose")) (ELit (LString "netCloseListener")) (ELit (LString "netConnectCheck")) (ELit (LString "netTryAccept")))) (ETuple (ELit (LInt 2)) (EListLit (ELit (LString "stdioTryReadRaw")) (ELit (LString "stdioFdRaw")) (ELit (LString "netSend")) (ELit (LString "netRecv")) (ELit (LString "netShutdown")) (ELit (LString "netSetTimeout")) (ELit (LString "netSetNonblock")) (ELit (LString "netSetNonblockListener")) (ELit (LString "netTryRecv")) (ELit (LString "netTryRecvBytes")) (ELit (LString "netTrySend")))) (ETuple (ELit (LInt 3)) (EListLit (ELit (LString "netSendFrom")) (ELit (LString "netTrySendFrom")))) (ETuple (ELit (LInt 4)) (EListLit (ELit (LString "stdioTryWriteRaw")) (ELit (LString "netSendBytesFrom")) (ELit (LString "netTrySendBytesFrom")))))) (EBinOp "::" (EApp (EApp (EApp (EVar "nativeSpec") (ELit (LString "netResolve"))) (EListLit (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "nativeSpec") (EVar "name")) (EListLit (EVar "PassWord") (EVar "PassWord") (EVar "StringList"))) (EVar "ReturnWord")))) (EListLit (ELit (LString "netTcpConnect")) (ELit (LString "netTcpListen")) (ELit (LString "netConnectStart")))))))
(DTypeSig false "emitterLeaves" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "emitterLeaves" () (EApp (EApp (EMethodRef "map") (ELam ((PVar "spec")) (EFieldAccess (EAnnot (EVar "spec") (TyCon "NativeCallSpec")) "key"))) (EVar "emitterCallSpecs")))
(DTypeSig false "hostLeaves" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "hostLeaves" () (EListLit (ELit (LString "processSubmitRaw")) (ELit (LString "processStartRaw")) (ELit (LString "processRetryStartRaw")) (ELit (LString "processCheckStartRaw")) (ELit (LString "processAbortStartRaw")) (ELit (LString "processPollExitRaw")) (ELit (LString "processCloseStdinRaw")) (ELit (LString "processDisposeRaw")) (ELit (LString "processSignalRaw")) (ELit (LString "processTryReadRaw")) (ELit (LString "processTryWriteRaw")) (ELit (LString "processStreamFdRaw")) (ELit (LString "processPidRaw")) (ELit (LString "ioPoll")) (ELit (LString "ioWatch")) (ELit (LString "ioWatchEnd")) (ELit (LString "signalWatchRaw")) (ELit (LString "signalPendingRaw")) (ELit (LString "signalUnwatchRaw"))))
(DTypeSig true "inertCalls" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "inertCalls" () (EListLit (ELit (LString "setAbortReport")) (ELit (LString "stashRunStdout")) (ELit (LString "enableRunStdoutFlush"))))
(DTypeSig true "nativeArgumentType" (TyFun (TyCon "NativeArgument") (TyCon "AbiType")))
(DFunDef false "nativeArgumentType" ((PCon "UnboxFloat")) (EVar "AbiDouble"))
(DFunDef false "nativeArgumentType" (PWild) (EVar "AbiWord"))
(DTypeSig true "nativeResultType" (TyFun (TyCon "NativeResult") (TyCon "AbiType")))
(DFunDef false "nativeResultType" ((PCon "BoxFloat")) (EVar "AbiDouble"))
(DFunDef false "nativeResultType" ((POr (PCon "ReturnUnit") (PCon "ReturnNever"))) (EVar "AbiVoid"))
(DFunDef false "nativeResultType" (PWild) (EVar "AbiWord"))
(DTypeSig false "argumentMatches" (TyFun (TyTuple (TyCon "NativeArgument") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "argumentMatches" ((PTuple (POr (PCon "UntagInt") (PCon "IgnoreSite")) (PVar "head"))) (EBinOp "==" (EVar "head") (ELit (LString "Int"))))
(DFunDef false "argumentMatches" ((PTuple (PCon "UntagChar") (PVar "head"))) (EBinOp "==" (EVar "head") (ELit (LString "Char"))))
(DFunDef false "argumentMatches" ((PTuple (PCon "UntagBool") (PVar "head"))) (EBinOp "==" (EVar "head") (ELit (LString "Bool"))))
(DFunDef false "argumentMatches" ((PTuple (PCon "UnboxFloat") (PVar "head"))) (EBinOp "==" (EVar "head") (ELit (LString "Float"))))
(DFunDef false "argumentMatches" ((PTuple (PCon "StringList") (PVar "head"))) (EBinOp "==" (EVar "head") (ELit (LString "List"))))
(DFunDef false "argumentMatches" ((PTuple (POr (PCon "IntArray") (PCon "CharArray")) (PVar "head"))) (EBinOp "==" (EVar "head") (ELit (LString "Array"))))
(DFunDef false "argumentMatches" ((PTuple (PCon "PassWord") (PVar "head"))) (EBinOp "/=" (EVar "head") (ELit (LString ""))))
(DTypeSig false "resultMatches" (TyFun (TyCon "NativeResult") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "resultMatches" ((PCon "BoxFloat") (PVar "head")) (EBinOp "==" (EVar "head") (ELit (LString "Float"))))
(DFunDef false "resultMatches" ((PCon "ReturnUnit") (PVar "head")) (EBinOp "==" (EVar "head") (ELit (LString "Unit"))))
(DFunDef false "resultMatches" ((PCon "TagInt") (PVar "head")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "head") (ELit (LString "Int"))) (EBinOp "==" (EVar "head") (ELit (LString "Bool")))) (EBinOp "==" (EVar "head") (ELit (LString "Char")))))
(DFunDef false "resultMatches" ((PCon "WrapInt") (PVar "head")) (EBinOp "==" (EVar "head") (ELit (LString "Int"))))
(DFunDef false "resultMatches" ((PCon "ReturnWord") (PVar "head")) (EBinOp "&&" (EBinOp "/=" (EVar "head") (ELit (LString ""))) (EBinOp "/=" (EVar "head") (ELit (LString "Unit")))))
(DFunDef false "resultMatches" ((PCon "ReturnNever") (PVar "head")) (EBinOp "/=" (EVar "head") (ELit (LString ""))))
(DTypeSig false "require" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyCon "Unit"))))))
(DFunDef false "require" ((PVar "key") (PVar "valid") (PVar "reason")) (EIf (EVar "valid") (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EVar "NativeCallFault") (EVar "key")) (EVar "reason")))))
(DTypeSig false "uniqueIndex" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyVar "a"))))))
(DFunDef false "uniqueIndex" ((PVar "reason") (PVar "pairs")) (ELetGroup ((lgb "go" (clause ((PVar "index") (PList)) (EApp (EVar "Ok") (EMethodRef "index"))) (clause ((PVar "index") (PCons (PTuple (PVar "key") (PVar "value")) (PVar "rest"))) (EIf (EApp (EApp (EVar "M.has") (EVar "key")) (EMethodRef "index")) (EApp (EVar "Err") (EApp (EApp (EVar "NativeCallFault") (EVar "key")) (EVar "reason"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EVar "value")) (EMethodRef "index"))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EMethodRef "empty")) (EVar "pairs"))))
(DTypeSig true "buildNativeCalls" (TyFun (TyApp (TyCon "List") (TyCon "NativeCallSpec")) (TyFun (TyApp (TyCon "List") (TyCon "ExternRow")) (TyFun (TyApp (TyCon "List") (TyCon "RuntimeAbiRow")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CallableShape"))) (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyCon "List") (TyCon "NativeCall"))))))))
(DFunDef false "buildNativeCalls" ((PVar "specs") (PVar "catalog") (PVar "prototypes") (PVar "shapes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "uniqueIndex") (ELit (LString "duplicate extern catalog row"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "rowName") (EVar "row")) (EVar "row")))) (EVar "catalog")))) (ELam ((PVar "rows")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "uniqueIndex") (ELit (LString "duplicate C prototype"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EFieldAccess (EAnnot (EVar "row") (TyCon "RuntimeAbiRow")) "name") (EVar "row")))) (EVar "prototypes")))) (ELam ((PVar "abi")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "uniqueIndex") (ELit (LString "duplicate source callable shape"))) (EVar "shapes"))) (ELam ((PVar "source")) (EApp (EApp (EApp (EApp (EVar "checkSpecs") (EVar "rows")) (EVar "abi")) (EVar "source")) (EVar "specs")))))))))
(DTypeSig false "checkSpecs" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "ExternRow")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "RuntimeAbiRow")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "CallableShape")) (TyFun (TyApp (TyCon "List") (TyCon "NativeCallSpec")) (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyCon "List") (TyCon "NativeCall"))))))))
(DFunDef false "checkSpecs" ((PVar "rows") (PVar "abi") (PVar "source") (PVar "specs")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PVar "seen") (PCons (PVar "raw") (PVar "rest"))) (ELet false (PVar "spec") (EAnnot (EVar "raw") (TyCon "NativeCallSpec")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "require") (EFieldAccess (EVar "spec") "key")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EFieldAccess (EVar "spec") "key")) (EVar "seen")))) (ELit (LString "duplicate native call plan")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "spec") "key")) (EVar "rows")) (arm (PCon "Some" (PVar "row")) () (EApp (EVar "Ok") (EVar "row"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "NativeCallFault") (EFieldAccess (EVar "spec") "key")) (ELit (LString "missing extern catalog row"))))))) (ELam ((PVar "row")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "rowLlvm") (EVar "row")) (arm (PCon "CSymbol" (PCon "LlvmEnv") (PVar "symbol")) ((GBool (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "args"))) (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "getEnv")))))) (EApp (EVar "Ok") (EVar "symbol"))) (arm (PCon "CSymbol" (PCon "LlvmPerf") (PVar "symbol")) ((GBool (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "wallTimeSec"))) (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "monotonicSec")))) (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "sleepMs")))) (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "allocBytes")))) (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "regionEnter")))) (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "regionLeave")))))) (EApp (EVar "Ok") (EVar "symbol"))) (arm (PCon "CSymbol" (PCon "LlvmAbort") (PVar "symbol")) ((GBool (EBinOp "==" (EFieldAccess (EVar "spec") "result") (EVar "ReturnNever")))) (EApp (EVar "Ok") (EVar "symbol"))) (arm (PCon "CSymbol" (PCon "LlvmNet") (PVar "symbol")) ((GBool (EBinOp "||" (EApp (EApp (EDictApp "elem") (EFieldAccess (EVar "spec") "key")) (EVar "hostLeaves")) (EApp (EApp (EDictApp "elem") (EFieldAccess (EVar "spec") "key")) (EVar "emitterLeaves"))))) (EApp (EVar "Ok") (EVar "symbol"))) (arm (PCon "CSymbol" (POr (PCon "LlvmStr") (PCon "LlvmNum") (PCon "LlvmArrLeaf") (PCon "LlvmChar") (PCon "LlvmStrChar") (PCon "LlvmUnicode") (PCon "LlvmAdt") (PCon "LlvmFile") (PCon "LlvmIo") (PCon "LlvmHash") (PCon "LlvmDebugLit") (PCon "LlvmByteBlock") (PCon "LlvmBit") (PCon "LlvmRng")) (PVar "symbol")) () (EApp (EVar "Ok") (EVar "symbol"))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "NativeCallFault") (EFieldAccess (EVar "spec") "key")) (ELit (LString "extern is not an admitted native leaf"))))))) (ELam ((PVar "symbol")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "spec") "key")) (EVar "source")) (arm (PCon "Some" (PVar "shape")) () (EApp (EVar "Ok") (EVar "shape"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "NativeCallFault") (EFieldAccess (EVar "spec") "key")) (ELit (LString "missing source callable shape"))))))) (ELam ((PVar "shape")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "M.get") (EVar "symbol")) (EVar "abi")) (arm (PCon "Some" (PVar "prototype")) () (EApp (EVar "Ok") (EVar "prototype"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "NativeCallFault") (EFieldAccess (EVar "spec") "key")) (ELit (LString "missing C prototype"))))))) (ELam ((PVar "prototype")) (ELet false (PVar "grants") (EApp (EVar "runtimePathCount") (EFieldAccess (EVar "spec") "key")) (ELet false (PVar "heads") (EBinOp "++" (EFieldAccess (EVar "shape") "parameterHeads") (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit (LString "List")))) (ERangeList (ELit (LInt 0)) (EVar "grants") false))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "require") (EFieldAccess (EVar "spec") "key")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EBinOp "+" (EFieldAccess (EVar "shape") "writtenValueArity") (EVar "grants")) (EFieldAccess (EVar "shape") "loweredCoreArity")) (EBinOp "==" (EFieldAccess (EVar "shape") "loweredCoreArity") (EApp (EMethodRef "length") (EFieldAccess (EVar "spec") "arguments")))) (EBinOp "==" (EApp (EMethodRef "length") (EFieldAccess (EVar "shape") "parameterHeads")) (EFieldAccess (EVar "shape") "writtenValueArity")))) (ELit (LString "native call arity mismatch")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "require") (EFieldAccess (EVar "spec") "key")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EDictApp "all") (EVar "argumentMatches")) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "spec") "arguments")) (EVar "heads"))) (EApp (EApp (EDictApp "all") (ELam ((PTuple (PVar "index") (PVar "argument"))) (EBinOp "||" (EBinOp "<" (EMethodRef "index") (EFieldAccess (EVar "shape") "writtenValueArity")) (EBinOp "==" (EVar "argument") (EVar "StringList"))))) (EApp (EApp (EVar "zip") (ERangeList (ELit (LInt 0)) (EApp (EMethodRef "length") (EFieldAccess (EVar "spec") "arguments")) false)) (EFieldAccess (EVar "spec") "arguments")))) (EApp (EApp (EDictApp "all") (ELam ((PTuple (PVar "index") (PVar "argument"))) (EBinOp "||" (EBinOp "/=" (EVar "argument") (EVar "IgnoreSite")) (EBinOp "&&" (EBinOp "==" (EMethodRef "index") (ELit (LInt 0))) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "panicAt"))) (EBinOp "==" (EFieldAccess (EVar "spec") "key") (ELit (LString "indexErrorAtSite")))))))) (EApp (EApp (EVar "zip") (ERangeList (ELit (LInt 0)) (EApp (EMethodRef "length") (EFieldAccess (EVar "spec") "arguments")) false)) (EFieldAccess (EVar "spec") "arguments")))) (EApp (EApp (EVar "resultMatches") (EFieldAccess (EVar "spec") "result")) (EFieldAccess (EVar "shape") "resultHead")))) (ELit (LString "native conversion disagrees with source type")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "require") (EFieldAccess (EVar "spec") "key")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "prototype") "noReturn") (EBinOp "==" (EFieldAccess (EVar "spec") "result") (EVar "ReturnNever"))) (EBinOp "==" (EFieldAccess (EVar "prototype") "parameters") (EApp (EApp (EMethodRef "map") (EVar "nativeArgumentType")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "IgnoreSite")))) (EFieldAccess (EVar "spec") "arguments"))))) (EBinOp "==" (EFieldAccess (EVar "prototype") "result") (EApp (EVar "nativeResultType") (EFieldAccess (EVar "spec") "result"))))) (ELit (LString "native conversion disagrees with C prototype")))) (ELam (PWild) (ELet false (PVar "call") (ERecordCreate "NativeCall" ((fa "key" (EFieldAccess (EVar "spec") "key")) (fa "symbol" (EVar "symbol")) (fa "arguments" (EFieldAccess (EVar "spec") "arguments")) (fa "result" (EFieldAccess (EVar "spec") "result")) (fa "shape" (EVar "shape")) (fa "argumentHeads" (EVar "heads")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "call") (EVar "$sec$s")))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "spec") "key")) (ELit LUnit)) (EVar "seen"))) (EVar "rest")))))))))))))))))))))))))) (EApp (EApp (EVar "go") (EMethodRef "empty")) (EVar "specs"))))
(DTypeSig false "callsOf" (TyFun (TyApp (TyCon "List") (TyCon "NativeCallSpec")) (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyCon "List") (TyCon "NativeCall")))))
(DFunDef false "callsOf" ((PVar "specs")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "runtimeAbiRows") (EVar "runtimeDecls")) (arm (PCon "Ok" (PVar "rows")) () (EApp (EVar "Ok") (EVar "rows"))) (arm (PCon "Err" (PVar "error")) () (EApp (EVar "Err") (EApp (EApp (EVar "NativeCallFault") (ELit (LString "runtime"))) (EApp (EMethodRef "display") (EVar "error"))))))) (ELam ((PVar "prototypes")) (EApp (EApp (EApp (EApp (EVar "buildNativeCalls") (EVar "specs")) (EVar "catalogRows")) (EVar "prototypes")) (EVar "R.runtimeAbiRows")))))
(DTypeSig false "indexOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyCon "List") (TyCon "NativeCall"))) (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "NativeCall")))))
(DFunDef false "indexOf" () (EApp (EMethodRef "map") (ELam ((PVar "calls")) (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "call")) (ETuple (EFieldAccess (EAnnot (EVar "call") (TyCon "NativeCall")) "key") (EVar "call")))) (EVar "calls"))))))
(DTypeSig true "nativeCalls" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyCon "List") (TyCon "NativeCall")))))
(DFunDef false "nativeCalls" (PWild) (EApp (EVar "callsOf") (EVar "nativeCallSpecs")))
(DTypeSig false "nativeIndex" (TyApp (TyCon "Memo") (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "NativeCall")))))
(DFunDef false "nativeIndex" () (EApp (EVar "memoNew") (ELam (PWild) (EApp (EVar "indexOf") (EApp (EVar "nativeCalls") (ELit LUnit))))))
(DTypeSig true "nativeCall" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyCon "Option") (TyCon "NativeCall")))))
(DFunDef false "nativeCall" ((PVar "key")) (EApp (EApp (EMethodRef "map") (EApp (EVar "M.get") (EVar "key"))) (EApp (EVar "memoGet") (EVar "nativeIndex"))))
(DTypeSig false "emitterIndex" (TyApp (TyCon "Memo") (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "NativeCall")))))
(DFunDef false "emitterIndex" () (EApp (EVar "memoNew") (ELam (PWild) (EApp (EVar "indexOf") (EApp (EVar "callsOf") (EBinOp "++" (EVar "nativeCallSpecs") (EVar "emitterCallSpecs")))))))
(DTypeSig true "emitterCall" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "NativeCallFault")) (TyApp (TyCon "Option") (TyCon "NativeCall")))))
(DFunDef false "emitterCall" ((PVar "key")) (EApp (EApp (EMethodRef "map") (EApp (EVar "M.get") (EVar "key"))) (EApp (EVar "memoGet") (EVar "emitterIndex"))))
