# META
source_lines=120
stages=DESUGAR,MARK
# SOURCE
-- The program's standard output and standard error.  Output is held in memory until
-- the driver prints it; standard error is written at once.

import eval.value.{Value(..)}
import support.util.{reverseL}

-- What the program has printed, newest chunk first, so a print is O(1); `readOutput`
-- joins it.
outputChunks : Ref (List String)
outputChunks = Ref []

export
readOutput : Unit -> <e> String
readOutput _ = stringConcat (reverseL !outputChunks)

export
resetOutput : Unit -> <e> Unit
resetOutput _ =
  outputChunks := []
  stashRunStdout ""
  ()

appendOutput : String -> <e> Value e
appendOutput s =
  outputChunks := s :: !outputChunks
  -- The runtime's chunk list lets an abort flush what was printed.  An empty
  -- chunk is never stashed: the runtime reads it as "clear", and only
  -- resetOutput may clear.  Inert unless `enableRunStdoutFlush` was called.
  match s
    "" => VUnit
    _ =>
      stashRunStdout s
      VUnit

export
pPutStr : Value e -> <e> Value e
pPutStr (VString s) = appendOutput s
pPutStr _ = panic "putStr: not a String"

export
pPutStrLn : Value e -> <e> Value e
pPutStrLn (VString s) = appendOutput (s ++ "\n")
pPutStrLn _ = panic "putStrLn: not a String"

-- The three run-driver hooks are inert for a guest program: it must not rewrite
-- the host's output channel or its abort report, so none calls the C function.
-- `backend.native_call_plan.inertCalls` names them for the VM.
export
pStashRunStdout : Value e -> <e> Value e
pStashRunStdout (VString _) = VUnit
pStashRunStdout _ = panic "stashRunStdout: not a String"

export
pSetAbortReport : Value e -> Value e -> <e> Value e
pSetAbortReport (VString _) (VString _) = VUnit
pSetAbortReport _ _ = panic "setAbortReport: not a String"

export
pEnableRunStdoutFlush : Value e -> <e> Value e
pEnableRunStdoutFlush VUnit = VUnit
pEnableRunStdoutFlush _ = panic "enableRunStdoutFlush: expected Unit"

export
pDiscard : Value e -> <e> Value e
pDiscard _ = VUnit

-- Standard output is printed after `main` returns, so there is nothing to flush.
export
pFlushStdout : Value e -> <e> Value e
pFlushStdout VUnit = VUnit
pFlushStdout _ = panic "flushStdout: expected Unit"

-- The oracle's `byteBlockWriteStdout`, which adds to the captured text.  A String holds
-- only well-formed UTF-8, so U+FFFD stands for each ill-formed subpart of the block;
-- `pByteBlockWriteStdoutIO` writes the bytes as they are.
export
pByteBlockWriteStdout : Value e -> <e> Value e
pByteBlockWriteStdout (VByteBlock b) = appendOutput (stringFromUtf8Bytes b)
pByteBlockWriteStdout _ = panic "byteBlockWriteStdout: not a ByteBlock"

-- The bytes go to the host's standard error as they are, at once.
export
pByteBlockWriteStderr : Value e -> <Stderr | e> Value e
pByteBlockWriteStderr (VByteBlock b) =
  byteBlockWriteStderr (byteBlockFromIntArray b)
  VUnit
pByteBlockWriteStderr _ = panic "byteBlockWriteStderr: not a ByteBlock"

export
pEPutStr : Value e -> <Stderr | e> Value e
pEPutStr (VString s) =
  ePutStr s
  VUnit
pEPutStr _ = panic "ePutStr: not a String"

export
pEPutStrLn : Value e -> <Stderr | e> Value e
pEPutStrLn (VString s) =
  ePutStrLn s
  VUnit
pEPutStrLn _ = panic "ePutStrLn: not a String"

-- The captured output is a String, which holds only well-formed UTF-8, so a block that
-- is not UTF-8 cannot pass through it byte for byte.  `medaka run` writes the text
-- buffered so far, then the block's own bytes, to the host's stdout and flushes it.
-- The flush is what keeps program order: every abort path writes the stash with
-- write(2) before exit() flushes stdio, so any stdio byte still buffered then would
-- land after text printed later.  Flushing here leaves stdio empty whenever the stash
-- holds anything.  The text leaves the stash before it goes to stdio: a signal that
-- ends the process writes both, and text in both would be written twice.
export
pByteBlockWriteStdoutIO : Value e -> <Stdout | e> Value e
pByteBlockWriteStdoutIO (VByteBlock b) =
  let text = readOutput ()
  resetOutput ()
  putStr text
  byteBlockWriteStdout (byteBlockFromIntArray b)
  flushStdout ()
  VUnit
pByteBlockWriteStdoutIO _ = panic "byteBlockWriteStdout: not a ByteBlock"
# DESUGAR
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DTypeSig false "outputChunks" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "outputChunks" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "readOutput" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "String"))))
(DFunDef false "readOutput" (PWild) (EApp (EVar "stringConcat") (EApp (EVar "reverseL") (EUnOp "!" (EVar "outputChunks")))))
(DTypeSig true "resetOutput" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "resetOutput" (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "outputChunks")) (EListLit))) (DoExpr (EApp (EVar "stashRunStdout") (ELit (LString "")))) (DoExpr (ELit LUnit))))
(DTypeSig false "appendOutput" (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "appendOutput" ((PVar "s")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "outputChunks")) (EBinOp "::" (EVar "s") (EUnOp "!" (EVar "outputChunks"))))) (DoExpr (EMatch (EVar "s") (arm (PLit (LString "")) () (EVar "VUnit")) (arm PWild () (EBlock (DoExpr (EApp (EVar "stashRunStdout") (EVar "s"))) (DoExpr (EVar "VUnit"))))))))
(DTypeSig true "pPutStr" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pPutStr" ((PCon "VString" (PVar "s"))) (EApp (EVar "appendOutput") (EVar "s")))
(DFunDef false "pPutStr" (PWild) (EApp (EVar "panic") (ELit (LString "putStr: not a String"))))
(DTypeSig true "pPutStrLn" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pPutStrLn" ((PCon "VString" (PVar "s"))) (EApp (EVar "appendOutput") (EBinOp "++" (EVar "s") (ELit (LString "\n")))))
(DFunDef false "pPutStrLn" (PWild) (EApp (EVar "panic") (ELit (LString "putStrLn: not a String"))))
(DTypeSig true "pStashRunStdout" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStashRunStdout" ((PCon "VString" PWild)) (EVar "VUnit"))
(DFunDef false "pStashRunStdout" (PWild) (EApp (EVar "panic") (ELit (LString "stashRunStdout: not a String"))))
(DTypeSig true "pSetAbortReport" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pSetAbortReport" ((PCon "VString" PWild) (PCon "VString" PWild)) (EVar "VUnit"))
(DFunDef false "pSetAbortReport" (PWild PWild) (EApp (EVar "panic") (ELit (LString "setAbortReport: not a String"))))
(DTypeSig true "pEnableRunStdoutFlush" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pEnableRunStdoutFlush" ((PCon "VUnit")) (EVar "VUnit"))
(DFunDef false "pEnableRunStdoutFlush" (PWild) (EApp (EVar "panic") (ELit (LString "enableRunStdoutFlush: expected Unit"))))
(DTypeSig true "pDiscard" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pDiscard" (PWild) (EVar "VUnit"))
(DTypeSig true "pFlushStdout" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFlushStdout" ((PCon "VUnit")) (EVar "VUnit"))
(DFunDef false "pFlushStdout" (PWild) (EApp (EVar "panic") (ELit (LString "flushStdout: expected Unit"))))
(DTypeSig true "pByteBlockWriteStdout" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pByteBlockWriteStdout" ((PCon "VByteBlock" (PVar "b"))) (EApp (EVar "appendOutput") (EApp (EVar "stringFromUtf8Bytes") (EVar "b"))))
(DFunDef false "pByteBlockWriteStdout" (PWild) (EApp (EVar "panic") (ELit (LString "byteBlockWriteStdout: not a ByteBlock"))))
(DTypeSig true "pByteBlockWriteStderr" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stderr") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pByteBlockWriteStderr" ((PCon "VByteBlock" (PVar "b"))) (EBlock (DoExpr (EApp (EVar "byteBlockWriteStderr") (EApp (EVar "byteBlockFromIntArray") (EVar "b")))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pByteBlockWriteStderr" (PWild) (EApp (EVar "panic") (ELit (LString "byteBlockWriteStderr: not a ByteBlock"))))
(DTypeSig true "pEPutStr" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stderr") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pEPutStr" ((PCon "VString" (PVar "s"))) (EBlock (DoExpr (EApp (EVar "ePutStr") (EVar "s"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pEPutStr" (PWild) (EApp (EVar "panic") (ELit (LString "ePutStr: not a String"))))
(DTypeSig true "pEPutStrLn" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stderr") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pEPutStrLn" ((PCon "VString" (PVar "s"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "s"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pEPutStrLn" (PWild) (EApp (EVar "panic") (ELit (LString "ePutStrLn: not a String"))))
(DTypeSig true "pByteBlockWriteStdoutIO" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stdout") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pByteBlockWriteStdoutIO" ((PCon "VByteBlock" (PVar "b"))) (EBlock (DoLet false false (PVar "text") (EApp (EVar "readOutput") (ELit LUnit))) (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoExpr (EApp (EVar "putStr") (EVar "text"))) (DoExpr (EApp (EVar "byteBlockWriteStdout") (EApp (EVar "byteBlockFromIntArray") (EVar "b")))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pByteBlockWriteStdoutIO" (PWild) (EApp (EVar "panic") (ELit (LString "byteBlockWriteStdout: not a ByteBlock"))))
# MARK
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DTypeSig false "outputChunks" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "outputChunks" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "readOutput" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "String"))))
(DFunDef false "readOutput" (PWild) (EApp (EVar "stringConcat") (EApp (EVar "reverseL") (EUnOp "!" (EVar "outputChunks")))))
(DTypeSig true "resetOutput" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "resetOutput" (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "outputChunks")) (EListLit))) (DoExpr (EApp (EVar "stashRunStdout") (ELit (LString "")))) (DoExpr (ELit LUnit))))
(DTypeSig false "appendOutput" (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "appendOutput" ((PVar "s")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "outputChunks")) (EBinOp "::" (EVar "s") (EUnOp "!" (EVar "outputChunks"))))) (DoExpr (EMatch (EVar "s") (arm (PLit (LString "")) () (EVar "VUnit")) (arm PWild () (EBlock (DoExpr (EApp (EVar "stashRunStdout") (EVar "s"))) (DoExpr (EVar "VUnit"))))))))
(DTypeSig true "pPutStr" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pPutStr" ((PCon "VString" (PVar "s"))) (EApp (EVar "appendOutput") (EVar "s")))
(DFunDef false "pPutStr" (PWild) (EApp (EVar "panic") (ELit (LString "putStr: not a String"))))
(DTypeSig true "pPutStrLn" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pPutStrLn" ((PCon "VString" (PVar "s"))) (EApp (EVar "appendOutput") (EBinOp "++" (EVar "s") (ELit (LString "\n")))))
(DFunDef false "pPutStrLn" (PWild) (EApp (EVar "panic") (ELit (LString "putStrLn: not a String"))))
(DTypeSig true "pStashRunStdout" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStashRunStdout" ((PCon "VString" PWild)) (EVar "VUnit"))
(DFunDef false "pStashRunStdout" (PWild) (EApp (EVar "panic") (ELit (LString "stashRunStdout: not a String"))))
(DTypeSig true "pSetAbortReport" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pSetAbortReport" ((PCon "VString" PWild) (PCon "VString" PWild)) (EVar "VUnit"))
(DFunDef false "pSetAbortReport" (PWild PWild) (EApp (EVar "panic") (ELit (LString "setAbortReport: not a String"))))
(DTypeSig true "pEnableRunStdoutFlush" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pEnableRunStdoutFlush" ((PCon "VUnit")) (EVar "VUnit"))
(DFunDef false "pEnableRunStdoutFlush" (PWild) (EApp (EVar "panic") (ELit (LString "enableRunStdoutFlush: expected Unit"))))
(DTypeSig true "pDiscard" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pDiscard" (PWild) (EVar "VUnit"))
(DTypeSig true "pFlushStdout" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFlushStdout" ((PCon "VUnit")) (EVar "VUnit"))
(DFunDef false "pFlushStdout" (PWild) (EApp (EVar "panic") (ELit (LString "flushStdout: expected Unit"))))
(DTypeSig true "pByteBlockWriteStdout" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pByteBlockWriteStdout" ((PCon "VByteBlock" (PVar "b"))) (EApp (EVar "appendOutput") (EApp (EVar "stringFromUtf8Bytes") (EVar "b"))))
(DFunDef false "pByteBlockWriteStdout" (PWild) (EApp (EVar "panic") (ELit (LString "byteBlockWriteStdout: not a ByteBlock"))))
(DTypeSig true "pByteBlockWriteStderr" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stderr") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pByteBlockWriteStderr" ((PCon "VByteBlock" (PVar "b"))) (EBlock (DoExpr (EApp (EVar "byteBlockWriteStderr") (EApp (EVar "byteBlockFromIntArray") (EVar "b")))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pByteBlockWriteStderr" (PWild) (EApp (EVar "panic") (ELit (LString "byteBlockWriteStderr: not a ByteBlock"))))
(DTypeSig true "pEPutStr" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stderr") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pEPutStr" ((PCon "VString" (PVar "s"))) (EBlock (DoExpr (EApp (EVar "ePutStr") (EVar "s"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pEPutStr" (PWild) (EApp (EVar "panic") (ELit (LString "ePutStr: not a String"))))
(DTypeSig true "pEPutStrLn" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stderr") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pEPutStrLn" ((PCon "VString" (PVar "s"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "s"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pEPutStrLn" (PWild) (EApp (EVar "panic") (ELit (LString "ePutStrLn: not a String"))))
(DTypeSig true "pByteBlockWriteStdoutIO" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stdout") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pByteBlockWriteStdoutIO" ((PCon "VByteBlock" (PVar "b"))) (EBlock (DoLet false false (PVar "text") (EApp (EVar "readOutput") (ELit LUnit))) (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoExpr (EApp (EVar "putStr") (EVar "text"))) (DoExpr (EApp (EVar "byteBlockWriteStdout") (EApp (EVar "byteBlockFromIntArray") (EVar "b")))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pByteBlockWriteStdoutIO" (PWild) (EApp (EVar "panic") (ELit (LString "byteBlockWriteStdout: not a ByteBlock"))))
