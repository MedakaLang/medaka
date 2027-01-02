# META
source_lines=102
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_seed.mdk — the one seed of a `medaka test` invocation: how
-- it is drawn, and how a failed or aborted run reports it.

import support.diag_codes.{DiagCode(..)}
import eval.abort.{currentEvalFile, runJsonMode}
import eval.random_externs.{seedRunRng}
import tools.doctest.{Engine}
import tools.probe_transcript.{testSeedRef}
import driver.diagnostic_value.{FileDiags(..), mkDiag, Severity(..)}
import driver.diag_json.{cjAllToJsonWith}
import driver.run_envelope.{abortEnvelopeFields}
import string.{replaceAll}
import list.{take}
import tools.test_options.{hasInterpEngine}
import int as Int

-- One seed per `medaka test` invocation: MEDAKA_SEED when set, else OS entropy.
-- The in-process eval engine draws from it (`seedRunRng`) and every spawned
-- native probe, props worker and per-file child gets it as MEDAKA_SEED
-- (`seedAssignments`). Entropy seeds are 56-bit so the printed value is a plain
-- decimal Int on every engine.
export
initTestSeed : Unit -> <IO> Result String Unit
initTestSeed _ = match getEnv "MEDAKA_SEED"
  Some text => match Int.parse text
    Some n => Ok (adoptTestSeed n)
    None => Err "MEDAKA_SEED must be a decimal integer, got \{debug text}"
  None => Ok (adoptTestSeed (entropySeed (osEntropyBytes 8)))

-- The first seven of the entropy bytes, big-endian: 56 bits, always a
-- non-negative Int.
entropySeed : Array Int -> Int
entropySeed bytes = fold (acc b => acc * 256 + b) 0 (take 7 (toList bytes))

adoptTestSeed : Int -> Unit
adoptTestSeed n =
  testSeedRef := Some n
  seedRunRng n

testSeedLine : Int -> String
testSeedLine n =
  "seed: \{intToString n} (rerun with MEDAKA_SEED=\{intToString n})"

-- Called where a driver is about to run the target's phases, after its gate
-- passed: from here an abort of this process that the runtime reports prints the
-- seed, under `--json` inside the envelope.  The target's own code runs in the
-- interpreter's child (`tools/test_worker.mdk`), whose aborts are rows.  It arms nothing outside the CLI `test` verb,
-- which alone adopts a seed, or for a run with no eval engine.
export
armAbortReport : List Engine -> Unit
armAbortReport engines = match !testSeedRef
  Some n if hasInterpEngine engines =>
    if !runJsonMode then
      setAbortReport "" (abortEnvelopeTemplate ())
    else
      setAbortReport (testSeedLine n) ""
  _ => ()

-- The envelope `runtimePanic` writes under `--json`, for a diagnostic of no
-- location, with its code text replaced by byte 0x01 and its message by byte
-- 0x02: the runtime writes the code there and the message JSON-escaped.  Each
-- replaced member is matched with its key, which only the structure can spell
-- unescaped.
abortEnvelopeTemplate : Unit -> String
abortEnvelopeTemplate _ =
  let diag = mkDiag SevError EPanic "\u{02}" None
  cjAllToJsonWith (abortEnvelopeFields ()) [
      FileDiags { path = !currentEvalFile, source = "", diags = [diag] },
    ]
    |> replaceAll "\"code\":\"E-PANIC\"" "\"code\":\"\u{01}\""
    |> replaceAll "\"message\":\"\\u0002\"" "\"message\":\"\u{02}\""

-- Printed once in a run in which something failed; a green run prints nothing.
export
printTestSeedLine : Unit -> <IO> Unit
printTestSeedLine _ = match !testSeedRef
  Some n => putStrLn (testSeedLine n)
  None => ()

-- Whether this process has printed its seed line.
seedToldRef : Ref Bool
seedToldRef = Ref False

-- The seed line of a file's report, ahead of the summary of the first of its
-- sections in which [failures] is not zero, so that the verdict stays the last line.
export
seedBeforeSummary : Int -> <IO> Unit
seedBeforeSummary failures =
  if failures > 0 && not !seedToldRef then
    seedToldRef := True
    printTestSeedLine ()

-- A per-file child prints its own seed line when its tests ran and failed; the
-- parent strips them and prints the one line itself. The Bool says whether the
-- child printed one.
export
dropSeedLine : String -> (String, Bool)
dropSeedLine out = match !testSeedRef
  Some n =>
    let shown = replaceAll (testSeedLine n ++ "\n") "" out
    (shown, shown /= out)
  None => (out, False)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("eval" "abort") ((mem "currentEvalFile" false) (mem "runJsonMode" false))))
(DUse false (UseGroup ("eval" "random_externs") ((mem "seedRunRng" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Engine" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "testSeedRef" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "FileDiags" true) (mem "mkDiag" false) (mem "Severity" true))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjAllToJsonWith" false))))
(DUse false (UseGroup ("driver" "run_envelope") ((mem "abortEnvelopeFields" false))))
(DUse false (UseGroup ("string") ((mem "replaceAll" false))))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "hasInterpEngine" false))))
(DUse false (UseAlias ("int") "Int"))
(DTypeSig true "initTestSeed" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "initTestSeed" (PWild) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SEED"))) (arm (PCon "Some" (PVar "text")) () (EMatch (EApp (EVar "Int.parse") (EVar "text")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (EApp (EVar "adoptTestSeed") (EVar "n")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_SEED must be a decimal integer, got ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "text")))) (ELit (LString ""))))))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "adoptTestSeed") (EApp (EVar "entropySeed") (EApp (EVar "osEntropyBytes") (ELit (LInt 8)))))))))
(DTypeSig false "entropySeed" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "entropySeed" ((PVar "bytes")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 256))) (EVar "b")))) (ELit (LInt 0))) (EApp (EApp (EVar "take") (ELit (LInt 7))) (EApp (EVar "toList") (EVar "bytes")))))
(DTypeSig false "adoptTestSeed" (TyFun (TyCon "Int") (TyCon "Unit")))
(DFunDef false "adoptTestSeed" ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "testSeedRef")) (EApp (EVar "Some") (EVar "n")))) (DoExpr (EApp (EVar "seedRunRng") (EVar "n")))))
(DTypeSig false "testSeedLine" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "testSeedLine" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "seed: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " (rerun with MEDAKA_SEED="))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ")"))))
(DTypeSig true "armAbortReport" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Unit")))
(DFunDef false "armAbortReport" ((PVar "engines")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" (PVar "n")) ((GBool (EApp (EVar "hasInterpEngine") (EVar "engines")))) (EIf (EUnOp "!" (EVar "runJsonMode")) (EApp (EApp (EVar "setAbortReport") (ELit (LString ""))) (EApp (EVar "abortEnvelopeTemplate") (ELit LUnit))) (EApp (EApp (EVar "setAbortReport") (EApp (EVar "testSeedLine") (EVar "n"))) (ELit (LString ""))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "abortEnvelopeTemplate" (TyFun (TyCon "Unit") (TyCon "String")))
(DFunDef false "abortEnvelopeTemplate" (PWild) (EBlock (DoLet false false (PVar "diag") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "EPanic")) (ELit (LString "\u{02}"))) (EVar "None"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "cjAllToJsonWith") (EApp (EVar "abortEnvelopeFields") (ELit LUnit))) (EListLit (ERecordCreate "FileDiags" ((fa "path" (EUnOp "!" (EVar "currentEvalFile"))) (fa "source" (ELit (LString ""))) (fa "diags" (EListLit (EVar "diag"))))))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\"code\":\"E-PANIC\""))) (ELit (LString "\"code\":\"\u{01}\"")))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\"message\":\"\\u0002\""))) (ELit (LString "\"message\":\"\u{02}\"")))))))
(DTypeSig true "printTestSeedLine" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printTestSeedLine" (PWild) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "putStrLn") (EApp (EVar "testSeedLine") (EVar "n")))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "seedToldRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "seedToldRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "seedBeforeSummary" (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "seedBeforeSummary" ((PVar "failures")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "failures") (ELit (LInt 0))) (EApp (EVar "not") (EUnOp "!" (EVar "seedToldRef")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seedToldRef")) (EVar "True"))) (DoExpr (EApp (EVar "printTestSeedLine") (ELit LUnit)))) (ELit LUnit)))
(DTypeSig true "dropSeedLine" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Bool"))))
(DFunDef false "dropSeedLine" ((PVar "out")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" (PVar "n")) () (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EApp (EVar "replaceAll") (EBinOp "++" (EApp (EVar "testSeedLine") (EVar "n")) (ELit (LString "\n")))) (ELit (LString ""))) (EVar "out"))) (DoExpr (ETuple (EVar "shown") (EBinOp "/=" (EVar "shown") (EVar "out")))))) (arm (PCon "None") () (ETuple (EVar "out") (EVar "False")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("eval" "abort") ((mem "currentEvalFile" false) (mem "runJsonMode" false))))
(DUse false (UseGroup ("eval" "random_externs") ((mem "seedRunRng" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Engine" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "testSeedRef" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "FileDiags" true) (mem "mkDiag" false) (mem "Severity" true))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjAllToJsonWith" false))))
(DUse false (UseGroup ("driver" "run_envelope") ((mem "abortEnvelopeFields" false))))
(DUse false (UseGroup ("string") ((mem "replaceAll" false))))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "hasInterpEngine" false))))
(DUse false (UseAlias ("int") "Int"))
(DTypeSig true "initTestSeed" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "initTestSeed" (PWild) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SEED"))) (arm (PCon "Some" (PVar "text")) () (EMatch (EApp (EVar "Int.parse") (EVar "text")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (EApp (EVar "adoptTestSeed") (EVar "n")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_SEED must be a decimal integer, got ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "text")))) (ELit (LString ""))))))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "adoptTestSeed") (EApp (EVar "entropySeed") (EApp (EVar "osEntropyBytes") (ELit (LInt 8)))))))))
(DTypeSig false "entropySeed" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "entropySeed" ((PVar "bytes")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 256))) (EVar "b")))) (ELit (LInt 0))) (EApp (EApp (EVar "take") (ELit (LInt 7))) (EApp (EMethodRef "toList") (EVar "bytes")))))
(DTypeSig false "adoptTestSeed" (TyFun (TyCon "Int") (TyCon "Unit")))
(DFunDef false "adoptTestSeed" ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "testSeedRef")) (EApp (EVar "Some") (EVar "n")))) (DoExpr (EApp (EVar "seedRunRng") (EVar "n")))))
(DTypeSig false "testSeedLine" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "testSeedLine" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "seed: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " (rerun with MEDAKA_SEED="))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ")"))))
(DTypeSig true "armAbortReport" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Unit")))
(DFunDef false "armAbortReport" ((PVar "engines")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" (PVar "n")) ((GBool (EApp (EVar "hasInterpEngine") (EVar "engines")))) (EIf (EUnOp "!" (EVar "runJsonMode")) (EApp (EApp (EVar "setAbortReport") (ELit (LString ""))) (EApp (EVar "abortEnvelopeTemplate") (ELit LUnit))) (EApp (EApp (EVar "setAbortReport") (EApp (EVar "testSeedLine") (EVar "n"))) (ELit (LString ""))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "abortEnvelopeTemplate" (TyFun (TyCon "Unit") (TyCon "String")))
(DFunDef false "abortEnvelopeTemplate" (PWild) (EBlock (DoLet false false (PVar "diag") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "EPanic")) (ELit (LString "\u{02}"))) (EVar "None"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "cjAllToJsonWith") (EApp (EVar "abortEnvelopeFields") (ELit LUnit))) (EListLit (ERecordCreate "FileDiags" ((fa "path" (EUnOp "!" (EVar "currentEvalFile"))) (fa "source" (ELit (LString ""))) (fa "diags" (EListLit (EVar "diag"))))))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\"code\":\"E-PANIC\""))) (ELit (LString "\"code\":\"\u{01}\"")))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\"message\":\"\\u0002\""))) (ELit (LString "\"message\":\"\u{02}\"")))))))
(DTypeSig true "printTestSeedLine" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printTestSeedLine" (PWild) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "putStrLn") (EApp (EVar "testSeedLine") (EVar "n")))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "seedToldRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "seedToldRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "seedBeforeSummary" (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "seedBeforeSummary" ((PVar "failures")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "failures") (ELit (LInt 0))) (EApp (EVar "not") (EUnOp "!" (EVar "seedToldRef")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seedToldRef")) (EVar "True"))) (DoExpr (EApp (EVar "printTestSeedLine") (ELit LUnit)))) (ELit LUnit)))
(DTypeSig true "dropSeedLine" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Bool"))))
(DFunDef false "dropSeedLine" ((PVar "out")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" (PVar "n")) () (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EApp (EVar "replaceAll") (EBinOp "++" (EApp (EVar "testSeedLine") (EVar "n")) (ELit (LString "\n")))) (ELit (LString ""))) (EVar "out"))) (DoExpr (ETuple (EVar "shown") (EBinOp "/=" (EVar "shown") (EVar "out")))))) (arm (PCon "None") () (ETuple (EVar "out") (EVar "False")))))
