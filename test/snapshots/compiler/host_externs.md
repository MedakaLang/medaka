# META
source_lines=152
stages=DESUGAR,MARK
# SOURCE
-- What a program asks of the process around it: the clock, its arguments and
-- environment, the terminal, standard input and entropy.

import eval.marshal.{resultToValue, vStringList, vIntArray, vOptionString}
import eval.value.{Value(..)}

-- The oracle's clock and allocation count stand still, so its output is the same on
-- every run.
export
pWallTimeSec : Value e -> <e> Value e
pWallTimeSec _ = VFloat 1700000000.0

export
pMonotonicSec : Value e -> <e> Value e
pMonotonicSec _ = VFloat 1000.0

export
pSleepMs : Value e -> <e> Value e
pSleepMs (VInt _) = VUnit
pSleepMs _ = panic "sleepMs: expected Int"

export
pAllocBytes : Value e -> <e> Value e
pAllocBytes _ = VFloat 0.0

-- The tree evaluator opens no region: `regionEnter` answers -1, which
-- `regionLeave` does not read, and `regionLeave` its second argument.
export
pRegionEnter : Value e -> <e> Value e
pRegionEnter _ = VInt (-1)

export
pRegionLeave : Value e -> Value e -> <e> Value e
pRegionLeave _ x = x

export
pWallTimeSecIO : Value e -> <Clock | e> Value e
pWallTimeSecIO _ = VFloat (wallTimeSec ())

export
pMonotonicSecIO : Value e -> <Clock | e> Value e
pMonotonicSecIO _ = VFloat (monotonicSec ())

export
pSleepMsIO : Value e -> <Clock | e> Value e
pSleepMsIO (VInt n) =
  sleepMs n
  VUnit
pSleepMsIO _ = panic "sleepMs: expected Int"

export
pAllocBytesIO : Value e -> <IO | e> Value e
pAllocBytesIO _ = VFloat (allocBytes ())

-- The program's own arguments, which are not the `medaka` process's.  The run driver
-- sets them, for it knows where its own flags end; elsewhere there are none.
export
progArgsRef : Ref (List String)
progArgsRef = Ref []

export
pArgs : Value e -> Value e
pArgs _ = vStringList !progArgsRef

export
pGetEnv : Value e -> <Env | e> Value e
pGetEnv (VString name) = vOptionString (getEnv name)
pGetEnv _ = panic "getEnv: not a String"

export
pExecutablePath : Value e -> <Env | e> Value e
pExecutablePath _ = VString (executablePath ())

export
pCurrentDir : Value e -> <Env | e> Value e
pCurrentDir _ = resultToValue (map VString (currentDir ()))

export
pEnvironment : Value e -> <Env | e> Value e
pEnvironment _ =
  VList (map ((n, v) => VTuple [VString n, VString v]) (environment ()))

export
pBuildTarget : Value e -> Value e
pBuildTarget _ = VString (buildTarget ())

export
pProcessId : Value e -> <Env | e> Value e
pProcessId _ = VInt (processIdRaw ())

export
pHostName : Value e -> <Env | e> Value e
pHostName _ = VString (hostNameRaw ())

export
pCpuCount : Value e -> <Env | e> Value e
pCpuCount _ = VInt (cpuCountRaw ())

export
pIsTerminalFd : Value e -> <e> Value e
pIsTerminalFd (VInt fd) = VBool (isTerminalFd fd)
pIsTerminalFd _ = panic "isTerminalFd: expected Int"

export
pTerminalWidthFd : Value e -> <e> Value e
pTerminalWidthFd (VInt fd) = VInt (terminalWidthFd fd)
pTerminalWidthFd _ = panic "terminalWidthFd: expected Int"

export
pTerminalHeightFd : Value e -> <e> Value e
pTerminalHeightFd (VInt fd) = VInt (terminalHeightFd fd)
pTerminalHeightFd _ = panic "terminalHeightFd: expected Int"

export
pBuildFingerprint : Value e -> Value e
pBuildFingerprint _ = VString (buildFingerprint ())

export
pBuildCommit : Value e -> Value e
pBuildCommit _ = VString (buildCommit ())

export
pBuildDate : Value e -> Value e
pBuildDate _ = VString (buildDate ())

export
pReadLine : Value e -> <Stdin | e> Value e
pReadLine _ = VString (readLine ())

export
pReadLineOpt : Value e -> <Stdin | e> Value e
pReadLineOpt _ = vOptionString (readLineOpt ())

export
pReadAll : Value e -> <Stdin | e> Value e
pReadAll _ = VString (readAll ())

export
pReadAllBytes : Value e -> <Stdin | e> Value e
pReadAllBytes _ = vIntArray (readAllBytes ())

export
pReadExactly : Value e -> <Stdin | e> Value e
pReadExactly (VInt n) = vOptionString (readExactly n)
pReadExactly _ = panic "readExactly: expected Int"

-- Only a running program has this one: `medaka test` and the REPL draw from the seeded
-- stream (`runRngRef`), so that a seed repeats the run.
export
pOsEntropyBytes : Value e -> <Rand | e> Value e
pOsEntropyBytes (VInt n) = vIntArray (osEntropyBytes n)
pOsEntropyBytes _ = panic "osEntropyBytes: expected Int"
# DESUGAR
(DUse false (UseGroup ("eval" "marshal") ((mem "resultToValue" false) (mem "vStringList" false) (mem "vIntArray" false) (mem "vOptionString" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DTypeSig true "pWallTimeSec" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pWallTimeSec" (PWild) (EApp (EVar "VFloat") (ELit (LFloat 1700000000.0))))
(DTypeSig true "pMonotonicSec" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pMonotonicSec" (PWild) (EApp (EVar "VFloat") (ELit (LFloat 1000.0))))
(DTypeSig true "pSleepMs" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pSleepMs" ((PCon "VInt" PWild)) (EVar "VUnit"))
(DFunDef false "pSleepMs" (PWild) (EApp (EVar "panic") (ELit (LString "sleepMs: expected Int"))))
(DTypeSig true "pAllocBytes" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pAllocBytes" (PWild) (EApp (EVar "VFloat") (ELit (LFloat 0.0))))
(DTypeSig true "pRegionEnter" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pRegionEnter" (PWild) (EApp (EVar "VInt") (EUnOp "-" (ELit (LInt 1)))))
(DTypeSig true "pRegionLeave" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pRegionLeave" (PWild (PVar "x")) (EVar "x"))
(DTypeSig true "pWallTimeSecIO" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Clock") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pWallTimeSecIO" (PWild) (EApp (EVar "VFloat") (EApp (EVar "wallTimeSec") (ELit LUnit))))
(DTypeSig true "pMonotonicSecIO" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Clock") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pMonotonicSecIO" (PWild) (EApp (EVar "VFloat") (EApp (EVar "monotonicSec") (ELit LUnit))))
(DTypeSig true "pSleepMsIO" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Clock") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pSleepMsIO" ((PCon "VInt" (PVar "n"))) (EBlock (DoExpr (EApp (EVar "sleepMs") (EVar "n"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pSleepMsIO" (PWild) (EApp (EVar "panic") (ELit (LString "sleepMs: expected Int"))))
(DTypeSig true "pAllocBytesIO" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("IO") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pAllocBytesIO" (PWild) (EApp (EVar "VFloat") (EApp (EVar "allocBytes") (ELit LUnit))))
(DTypeSig true "progArgsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "progArgsRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "pArgs" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "pArgs" (PWild) (EApp (EVar "vStringList") (EUnOp "!" (EVar "progArgsRef"))))
(DTypeSig true "pGetEnv" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Env") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pGetEnv" ((PCon "VString" (PVar "name"))) (EApp (EVar "vOptionString") (EApp (EVar "getEnv") (EVar "name"))))
(DFunDef false "pGetEnv" (PWild) (EApp (EVar "panic") (ELit (LString "getEnv: not a String"))))
(DTypeSig true "pExecutablePath" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Env") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pExecutablePath" (PWild) (EApp (EVar "VString") (EApp (EVar "executablePath") (ELit LUnit))))
(DTypeSig true "pCurrentDir" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Env") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pCurrentDir" (PWild) (EApp (EVar "resultToValue") (EApp (EApp (EVar "map") (EVar "VString")) (EApp (EVar "currentDir") (ELit LUnit)))))
(DTypeSig true "pEnvironment" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Env") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pEnvironment" (PWild) (EApp (EVar "VList") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "v"))) (EApp (EVar "VTuple") (EListLit (EApp (EVar "VString") (EVar "n")) (EApp (EVar "VString") (EVar "v")))))) (EApp (EVar "environment") (ELit LUnit)))))
(DTypeSig true "pBuildTarget" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "pBuildTarget" (PWild) (EApp (EVar "VString") (EApp (EVar "buildTarget") (ELit LUnit))))
(DTypeSig true "pProcessId" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Env") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pProcessId" (PWild) (EApp (EVar "VInt") (EApp (EVar "processIdRaw") (ELit LUnit))))
(DTypeSig true "pHostName" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Env") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pHostName" (PWild) (EApp (EVar "VString") (EApp (EVar "hostNameRaw") (ELit LUnit))))
(DTypeSig true "pCpuCount" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Env") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pCpuCount" (PWild) (EApp (EVar "VInt") (EApp (EVar "cpuCountRaw") (ELit LUnit))))
(DTypeSig true "pIsTerminalFd" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pIsTerminalFd" ((PCon "VInt" (PVar "fd"))) (EApp (EVar "VBool") (EApp (EVar "isTerminalFd") (EVar "fd"))))
(DFunDef false "pIsTerminalFd" (PWild) (EApp (EVar "panic") (ELit (LString "isTerminalFd: expected Int"))))
(DTypeSig true "pTerminalWidthFd" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pTerminalWidthFd" ((PCon "VInt" (PVar "fd"))) (EApp (EVar "VInt") (EApp (EVar "terminalWidthFd") (EVar "fd"))))
(DFunDef false "pTerminalWidthFd" (PWild) (EApp (EVar "panic") (ELit (LString "terminalWidthFd: expected Int"))))
(DTypeSig true "pTerminalHeightFd" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pTerminalHeightFd" ((PCon "VInt" (PVar "fd"))) (EApp (EVar "VInt") (EApp (EVar "terminalHeightFd") (EVar "fd"))))
(DFunDef false "pTerminalHeightFd" (PWild) (EApp (EVar "panic") (ELit (LString "terminalHeightFd: expected Int"))))
(DTypeSig true "pBuildFingerprint" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "pBuildFingerprint" (PWild) (EApp (EVar "VString") (EApp (EVar "buildFingerprint") (ELit LUnit))))
(DTypeSig true "pBuildCommit" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "pBuildCommit" (PWild) (EApp (EVar "VString") (EApp (EVar "buildCommit") (ELit LUnit))))
(DTypeSig true "pBuildDate" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "pBuildDate" (PWild) (EApp (EVar "VString") (EApp (EVar "buildDate") (ELit LUnit))))
(DTypeSig true "pReadLine" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stdin") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadLine" (PWild) (EApp (EVar "VString") (EApp (EVar "readLine") (ELit LUnit))))
(DTypeSig true "pReadLineOpt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stdin") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadLineOpt" (PWild) (EApp (EVar "vOptionString") (EApp (EVar "readLineOpt") (ELit LUnit))))
(DTypeSig true "pReadAll" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stdin") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadAll" (PWild) (EApp (EVar "VString") (EApp (EVar "readAll") (ELit LUnit))))
(DTypeSig true "pReadAllBytes" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stdin") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadAllBytes" (PWild) (EApp (EVar "vIntArray") (EApp (EVar "readAllBytes") (ELit LUnit))))
(DTypeSig true "pReadExactly" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stdin") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadExactly" ((PCon "VInt" (PVar "n"))) (EApp (EVar "vOptionString") (EApp (EVar "readExactly") (EVar "n"))))
(DFunDef false "pReadExactly" (PWild) (EApp (EVar "panic") (ELit (LString "readExactly: expected Int"))))
(DTypeSig true "pOsEntropyBytes" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Rand") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pOsEntropyBytes" ((PCon "VInt" (PVar "n"))) (EApp (EVar "vIntArray") (EApp (EVar "osEntropyBytes") (EVar "n"))))
(DFunDef false "pOsEntropyBytes" (PWild) (EApp (EVar "panic") (ELit (LString "osEntropyBytes: expected Int"))))
# MARK
(DUse false (UseGroup ("eval" "marshal") ((mem "resultToValue" false) (mem "vStringList" false) (mem "vIntArray" false) (mem "vOptionString" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DTypeSig true "pWallTimeSec" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pWallTimeSec" (PWild) (EApp (EVar "VFloat") (ELit (LFloat 1700000000.0))))
(DTypeSig true "pMonotonicSec" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pMonotonicSec" (PWild) (EApp (EVar "VFloat") (ELit (LFloat 1000.0))))
(DTypeSig true "pSleepMs" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pSleepMs" ((PCon "VInt" PWild)) (EVar "VUnit"))
(DFunDef false "pSleepMs" (PWild) (EApp (EVar "panic") (ELit (LString "sleepMs: expected Int"))))
(DTypeSig true "pAllocBytes" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pAllocBytes" (PWild) (EApp (EVar "VFloat") (ELit (LFloat 0.0))))
(DTypeSig true "pRegionEnter" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pRegionEnter" (PWild) (EApp (EVar "VInt") (EUnOp "-" (ELit (LInt 1)))))
(DTypeSig true "pRegionLeave" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pRegionLeave" (PWild (PVar "x")) (EVar "x"))
(DTypeSig true "pWallTimeSecIO" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Clock") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pWallTimeSecIO" (PWild) (EApp (EVar "VFloat") (EApp (EVar "wallTimeSec") (ELit LUnit))))
(DTypeSig true "pMonotonicSecIO" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Clock") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pMonotonicSecIO" (PWild) (EApp (EVar "VFloat") (EApp (EVar "monotonicSec") (ELit LUnit))))
(DTypeSig true "pSleepMsIO" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Clock") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pSleepMsIO" ((PCon "VInt" (PVar "n"))) (EBlock (DoExpr (EApp (EVar "sleepMs") (EVar "n"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pSleepMsIO" (PWild) (EApp (EVar "panic") (ELit (LString "sleepMs: expected Int"))))
(DTypeSig true "pAllocBytesIO" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("IO") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pAllocBytesIO" (PWild) (EApp (EVar "VFloat") (EApp (EVar "allocBytes") (ELit LUnit))))
(DTypeSig true "progArgsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "progArgsRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "pArgs" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "pArgs" (PWild) (EApp (EVar "vStringList") (EUnOp "!" (EVar "progArgsRef"))))
(DTypeSig true "pGetEnv" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Env") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pGetEnv" ((PCon "VString" (PVar "name"))) (EApp (EVar "vOptionString") (EApp (EVar "getEnv") (EVar "name"))))
(DFunDef false "pGetEnv" (PWild) (EApp (EVar "panic") (ELit (LString "getEnv: not a String"))))
(DTypeSig true "pExecutablePath" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Env") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pExecutablePath" (PWild) (EApp (EVar "VString") (EApp (EVar "executablePath") (ELit LUnit))))
(DTypeSig true "pCurrentDir" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Env") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pCurrentDir" (PWild) (EApp (EVar "resultToValue") (EApp (EApp (EMethodRef "map") (EVar "VString")) (EApp (EVar "currentDir") (ELit LUnit)))))
(DTypeSig true "pEnvironment" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Env") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pEnvironment" (PWild) (EApp (EVar "VList") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "v"))) (EApp (EVar "VTuple") (EListLit (EApp (EVar "VString") (EVar "n")) (EApp (EVar "VString") (EVar "v")))))) (EApp (EVar "environment") (ELit LUnit)))))
(DTypeSig true "pBuildTarget" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "pBuildTarget" (PWild) (EApp (EVar "VString") (EApp (EVar "buildTarget") (ELit LUnit))))
(DTypeSig true "pProcessId" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Env") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pProcessId" (PWild) (EApp (EVar "VInt") (EApp (EVar "processIdRaw") (ELit LUnit))))
(DTypeSig true "pHostName" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Env") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pHostName" (PWild) (EApp (EVar "VString") (EApp (EVar "hostNameRaw") (ELit LUnit))))
(DTypeSig true "pCpuCount" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Env") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pCpuCount" (PWild) (EApp (EVar "VInt") (EApp (EVar "cpuCountRaw") (ELit LUnit))))
(DTypeSig true "pIsTerminalFd" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pIsTerminalFd" ((PCon "VInt" (PVar "fd"))) (EApp (EVar "VBool") (EApp (EVar "isTerminalFd") (EVar "fd"))))
(DFunDef false "pIsTerminalFd" (PWild) (EApp (EVar "panic") (ELit (LString "isTerminalFd: expected Int"))))
(DTypeSig true "pTerminalWidthFd" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pTerminalWidthFd" ((PCon "VInt" (PVar "fd"))) (EApp (EVar "VInt") (EApp (EVar "terminalWidthFd") (EVar "fd"))))
(DFunDef false "pTerminalWidthFd" (PWild) (EApp (EVar "panic") (ELit (LString "terminalWidthFd: expected Int"))))
(DTypeSig true "pTerminalHeightFd" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pTerminalHeightFd" ((PCon "VInt" (PVar "fd"))) (EApp (EVar "VInt") (EApp (EVar "terminalHeightFd") (EVar "fd"))))
(DFunDef false "pTerminalHeightFd" (PWild) (EApp (EVar "panic") (ELit (LString "terminalHeightFd: expected Int"))))
(DTypeSig true "pBuildFingerprint" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "pBuildFingerprint" (PWild) (EApp (EVar "VString") (EApp (EVar "buildFingerprint") (ELit LUnit))))
(DTypeSig true "pBuildCommit" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "pBuildCommit" (PWild) (EApp (EVar "VString") (EApp (EVar "buildCommit") (ELit LUnit))))
(DTypeSig true "pBuildDate" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "pBuildDate" (PWild) (EApp (EVar "VString") (EApp (EVar "buildDate") (ELit LUnit))))
(DTypeSig true "pReadLine" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stdin") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadLine" (PWild) (EApp (EVar "VString") (EApp (EVar "readLine") (ELit LUnit))))
(DTypeSig true "pReadLineOpt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stdin") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadLineOpt" (PWild) (EApp (EVar "vOptionString") (EApp (EVar "readLineOpt") (ELit LUnit))))
(DTypeSig true "pReadAll" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stdin") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadAll" (PWild) (EApp (EVar "VString") (EApp (EVar "readAll") (ELit LUnit))))
(DTypeSig true "pReadAllBytes" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stdin") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadAllBytes" (PWild) (EApp (EVar "vIntArray") (EApp (EVar "readAllBytes") (ELit LUnit))))
(DTypeSig true "pReadExactly" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stdin") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadExactly" ((PCon "VInt" (PVar "n"))) (EApp (EVar "vOptionString") (EApp (EVar "readExactly") (EVar "n"))))
(DFunDef false "pReadExactly" (PWild) (EApp (EVar "panic") (ELit (LString "readExactly: expected Int"))))
(DTypeSig true "pOsEntropyBytes" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Rand") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pOsEntropyBytes" ((PCon "VInt" (PVar "n"))) (EApp (EVar "vIntArray") (EApp (EVar "osEntropyBytes") (EVar "n"))))
(DFunDef false "pOsEntropyBytes" (PWild) (EApp (EVar "panic") (ELit (LString "osEntropyBytes: expected Int"))))
