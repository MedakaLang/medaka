# META
source_lines=142
stages=DESUGAR,MARK
# SOURCE
-- Ending an evaluated program early: the source position a runtime error names, the
-- located and coded report every such error goes through, and the externs that end a
-- program.

import driver.diag_json.{cjAllToJsonWith}
import driver.diagnostic_value.{
  FileDiags(..), Diag(..), Places(..), DiagId(..), Severity(..)
}
import driver.run_envelope.{flushRunEnvelope, runEnvelopeFields}
import eval.marshal.{unString}
import eval.value.{Value(..)}
import frontend.ast.{Loc(..), Expr}
import support.diag_codes.{DiagCode(..)}
import types.expr_loc.{isNoLoc, exprStartLoc}

-- The position and the file a runtime error names
-- (archive/design/RUNTIME-DIAGNOSTIC-CHANNEL-DESIGN.md).  `ELoc` nodes set the first and a
-- driver the second, which is needed because the parser leaves a location's file empty.
export
currentEvalLoc : Ref Loc
currentEvalLoc = Ref (Loc "" 0 0 0 0)

export
currentEvalFile : Ref String
currentEvalFile = Ref ""

-- Whether `runtimePanic` writes its error as the JSON envelope of `medaka check --json`
-- instead of text.  `run --json` and `test --json` set it.
export
runJsonMode : Ref Bool
runJsonMode = Ref False

-- The diagnostics the driver found before evaluation, as (path, source, diagnostics).
-- `run --json` writes one JSON document to standard error, so `runtimePanic` puts these
-- in its own envelope, and the driver writes them itself when the program ends without
-- a panic.  Empty without `--json`.
export
pendingRunDiags : Ref (List FileDiags)
pendingRunDiags = Ref []

-- Records a location, unless it is the placeholder `Loc "" 1 0 1 0` that an unlocated
-- parse gives every token.  The prelude is parsed that way, so an error reached
-- through a prelude function names the program's expression.
export
updateEvalLoc : Loc -> Unit
updateEvalLoc l = if isNoLoc l then () else currentEvalLoc := l

-- Point currentEvalLoc at the start of a trapping expression (convention: a
-- runtime error names the expression that trapped, not the last atom entered).
-- Called after the expression's operands are evaluated, immediately before the
-- operation that may raise.
export
markTrapSite : Expr -> Unit
markTrapSite e = updateEvalLoc (exprStartLoc e)

-- Every coded runtime error ends the program here.  `panic` does not return, so the
-- whole report is formatted into its text: `file:L:C:`, with a 0-based column, then
-- the banner.  There is no caret, because the source text is not at hand
-- (`modulePathMap` holds paths).
--
-- Under `runJsonMode` the report is one `cjAllToJsonWith` document, as
-- `medaka check --json` writes.
export
runtimePanic : DiagCode -> String -> a
runtimePanic code msg = match !currentEvalLoc
  Loc f sl sc el ec =>
    let ff = if f == "" then !currentEvalFile else f
    -- The text is a whole diagnostic, so it is marked for `panic` to print as it is.
    if !runJsonMode then
      let diag =
        Diag
          SevError
          (Coded code)
          msg
          (Some (Loc ff sl sc el ec))
          None
          None
          Alone
      panic
        "\{fmtSentinel}\{cjAllToJsonWith (runEnvelopeFields ()) (!pendingRunDiags ++ [FileDiags { path = ff, source = "", diags = [diag] }])}"
    else
      panic
        "\{fmtSentinel}\{ff}:\{intToString sl}:\{intToString sc}: runtime error [\{code}]: \{msg}"

-- The first character of a text the runtime's `mdk_panic` prints as it is, without its
-- own `[E-PANIC]` banner.
export
fmtSentinel : String
fmtSentinel = "\u{01}"

-- The program's own `panic`, which is a coded, located error as the evaluator's are.
export
pPanic : Value e -> <e> a
pPanic v = runtimePanic EPanic (unString v)

-- The E-INDEX-OOB error an `Index` or `IndexMut` impl raises for the index it was given.
export
pIndexErrorAt : Value e -> <e> Value e
pIndexErrorAt (VInt i) =
  runtimePanic EIndexOob "index \{intToString i} out of bounds"
pIndexErrorAt _ = panic "indexErrorAt: bad operand"

-- `pIndexErrorAt` for a native build's located read.  The evaluator reports its own
-- position, so the packed one is ignored.
export
pIndexErrorAtSite : Value e -> Value e -> <e> Value e
pIndexErrorAtSite _ i = pIndexErrorAt i

-- `panic` with a native build's packed site, ignored for the same reason.
export
pPanicAt : Value e -> Value e -> <e> a
pPanicAt _ v = pPanic v

-- The E-SLICE-OOB error the `Slice` impl raises.  The bound given is inclusive and the
-- one printed exclusive, as `..` reads in a program.
export
pSliceError : Value e -> Value e -> <e> Value e
pSliceError (VInt lo) (VInt hi) =
  runtimePanic
    ESliceOob
    "slice [\{intToString lo}..\{pastText hi}] out of bounds"
pSliceError _ _ = panic "sliceError: bad operands"

-- The number after [n], which for the last `Int` is no `Int`.
pastText : Int -> String
pastText n
  | n == maxBound = "4611686018427387904"
  | otherwise = intToString (n + 1)

-- `exit` ends the process at once with the code given, and is no diagnostic, so it does
-- not go through `runtimePanic`.  It is bound here and not in `externBindings`, which
-- `medaka test` and `medaka repl` install to run many programs in one process: there an
-- `exit 0` in one doctest would end the run as a success.
export
pExit : Value e -> <Stderr | e> Value e
pExit (VInt n) =
  -- An explicit exit bypasses the return and panic paths. Flush any
  -- staged JSON diagnostics while the process can still write them.
  let _ = if !runJsonMode then flushRunEnvelope !pendingRunDiags
  exit n
  VUnit
pExit _ = panic "exit: not an Int"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjAllToJsonWith" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "FileDiags" true) (mem "Diag" true) (mem "Places" true) (mem "DiagId" true) (mem "Severity" true))))
(DUse false (UseGroup ("driver" "run_envelope") ((mem "flushRunEnvelope" false) (mem "runEnvelopeFields" false))))
(DUse false (UseGroup ("eval" "marshal") ((mem "unString" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Expr" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "isNoLoc" false) (mem "exprStartLoc" false))))
(DTypeSig true "currentEvalLoc" (TyApp (TyCon "Ref") (TyCon "Loc")))
(DFunDef false "currentEvalLoc" () (EApp (EVar "Ref") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig true "currentEvalFile" (TyApp (TyCon "Ref") (TyCon "String")))
(DFunDef false "currentEvalFile" () (EApp (EVar "Ref") (ELit (LString ""))))
(DTypeSig true "runJsonMode" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "runJsonMode" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "pendingRunDiags" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "FileDiags"))))
(DFunDef false "pendingRunDiags" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "updateEvalLoc" (TyFun (TyCon "Loc") (TyCon "Unit")))
(DFunDef false "updateEvalLoc" ((PVar "l")) (EIf (EApp (EVar "isNoLoc") (EVar "l")) (ELit LUnit) (EApp (EApp (EVar "$setRef") (EVar "currentEvalLoc")) (EVar "l"))))
(DTypeSig true "markTrapSite" (TyFun (TyCon "Expr") (TyCon "Unit")))
(DFunDef false "markTrapSite" ((PVar "e")) (EApp (EVar "updateEvalLoc") (EApp (EVar "exprStartLoc") (EVar "e"))))
(DTypeSig true "runtimePanic" (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyVar "a"))))
(DFunDef false "runtimePanic" ((PVar "code") (PVar "msg")) (EMatch (EUnOp "!" (EVar "currentEvalLoc")) (arm (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")) () (EBlock (DoLet false false (PVar "ff") (EIf (EBinOp "==" (EVar "f") (ELit (LString ""))) (EUnOp "!" (EVar "currentEvalFile")) (EVar "f"))) (DoExpr (EIf (EUnOp "!" (EVar "runJsonMode")) (EBlock (DoLet false false (PVar "diag") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EVar "code"))) (EVar "msg")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "ff")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))) (EVar "None")) (EVar "None")) (EVar "Alone"))) (DoExpr (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fmtSentinel"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "cjAllToJsonWith") (EApp (EVar "runEnvelopeFields") (ELit LUnit))) (EBinOp "++" (EUnOp "!" (EVar "pendingRunDiags")) (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "ff")) (fa "source" (ELit (LString ""))) (fa "diags" (EListLit (EVar "diag")))))))))) (ELit (LString "")))))) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fmtSentinel"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "ff"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sl")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString ": runtime error ["))) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "]: "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))))))))
(DTypeSig true "fmtSentinel" (TyCon "String"))
(DFunDef false "fmtSentinel" () (ELit (LString "\u{01}")))
(DTypeSig true "pPanic" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyVar "a"))))
(DFunDef false "pPanic" ((PVar "v")) (EApp (EApp (EVar "runtimePanic") (EVar "EPanic")) (EApp (EVar "unString") (EVar "v"))))
(DTypeSig true "pIndexErrorAt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pIndexErrorAt" ((PCon "VInt" (PVar "i"))) (EApp (EApp (EVar "runtimePanic") (EVar "EIndexOob")) (EBinOp "++" (EBinOp "++" (ELit (LString "index ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " out of bounds")))))
(DFunDef false "pIndexErrorAt" (PWild) (EApp (EVar "panic") (ELit (LString "indexErrorAt: bad operand"))))
(DTypeSig true "pIndexErrorAtSite" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pIndexErrorAtSite" (PWild (PVar "i")) (EApp (EVar "pIndexErrorAt") (EVar "i")))
(DTypeSig true "pPanicAt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyVar "a")))))
(DFunDef false "pPanicAt" (PWild (PVar "v")) (EApp (EVar "pPanic") (EVar "v")))
(DTypeSig true "pSliceError" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pSliceError" ((PCon "VInt" (PVar "lo")) (PCon "VInt" (PVar "hi"))) (EApp (EApp (EVar "runtimePanic") (EVar "ESliceOob")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "slice [")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "lo")))) (ELit (LString ".."))) (EApp (EVar "$core.display") (EApp (EVar "pastText") (EVar "hi")))) (ELit (LString "] out of bounds")))))
(DFunDef false "pSliceError" (PWild PWild) (EApp (EVar "panic") (ELit (LString "sliceError: bad operands"))))
(DTypeSig false "pastText" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "pastText" ((PVar "n")) (EIf (EBinOp "==" (EVar "n") (EVar "maxBound")) (ELit (LString "4611686018427387904")) (EIf (EVar "otherwise") (EApp (EVar "intToString") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "pExit" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stderr") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pExit" ((PCon "VInt" (PVar "n"))) (EBlock (DoLet false false PWild (EIf (EUnOp "!" (EVar "runJsonMode")) (EApp (EVar "flushRunEnvelope") (EUnOp "!" (EVar "pendingRunDiags"))) (ELit LUnit))) (DoExpr (EApp (EVar "exit") (EVar "n"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pExit" (PWild) (EApp (EVar "panic") (ELit (LString "exit: not an Int"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjAllToJsonWith" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "FileDiags" true) (mem "Diag" true) (mem "Places" true) (mem "DiagId" true) (mem "Severity" true))))
(DUse false (UseGroup ("driver" "run_envelope") ((mem "flushRunEnvelope" false) (mem "runEnvelopeFields" false))))
(DUse false (UseGroup ("eval" "marshal") ((mem "unString" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Expr" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "isNoLoc" false) (mem "exprStartLoc" false))))
(DTypeSig true "currentEvalLoc" (TyApp (TyCon "Ref") (TyCon "Loc")))
(DFunDef false "currentEvalLoc" () (EApp (EVar "Ref") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig true "currentEvalFile" (TyApp (TyCon "Ref") (TyCon "String")))
(DFunDef false "currentEvalFile" () (EApp (EVar "Ref") (ELit (LString ""))))
(DTypeSig true "runJsonMode" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "runJsonMode" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "pendingRunDiags" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "FileDiags"))))
(DFunDef false "pendingRunDiags" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "updateEvalLoc" (TyFun (TyCon "Loc") (TyCon "Unit")))
(DFunDef false "updateEvalLoc" ((PVar "l")) (EIf (EApp (EVar "isNoLoc") (EVar "l")) (ELit LUnit) (EApp (EApp (EVar "$setRef") (EVar "currentEvalLoc")) (EVar "l"))))
(DTypeSig true "markTrapSite" (TyFun (TyCon "Expr") (TyCon "Unit")))
(DFunDef false "markTrapSite" ((PVar "e")) (EApp (EVar "updateEvalLoc") (EApp (EVar "exprStartLoc") (EVar "e"))))
(DTypeSig true "runtimePanic" (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyVar "a"))))
(DFunDef false "runtimePanic" ((PVar "code") (PVar "msg")) (EMatch (EUnOp "!" (EVar "currentEvalLoc")) (arm (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")) () (EBlock (DoLet false false (PVar "ff") (EIf (EBinOp "==" (EVar "f") (ELit (LString ""))) (EUnOp "!" (EVar "currentEvalFile")) (EVar "f"))) (DoExpr (EIf (EUnOp "!" (EVar "runJsonMode")) (EBlock (DoLet false false (PVar "diag") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EVar "code"))) (EVar "msg")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "ff")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))) (EVar "None")) (EVar "None")) (EVar "Alone"))) (DoExpr (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fmtSentinel"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "cjAllToJsonWith") (EApp (EVar "runEnvelopeFields") (ELit LUnit))) (EBinOp "++" (EUnOp "!" (EVar "pendingRunDiags")) (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "ff")) (fa "source" (ELit (LString ""))) (fa "diags" (EListLit (EVar "diag")))))))))) (ELit (LString "")))))) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fmtSentinel"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "ff"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sl")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString ": runtime error ["))) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "]: "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))))))))
(DTypeSig true "fmtSentinel" (TyCon "String"))
(DFunDef false "fmtSentinel" () (ELit (LString "\u{01}")))
(DTypeSig true "pPanic" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyVar "a"))))
(DFunDef false "pPanic" ((PVar "v")) (EApp (EApp (EVar "runtimePanic") (EVar "EPanic")) (EApp (EVar "unString") (EVar "v"))))
(DTypeSig true "pIndexErrorAt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pIndexErrorAt" ((PCon "VInt" (PVar "i"))) (EApp (EApp (EVar "runtimePanic") (EVar "EIndexOob")) (EBinOp "++" (EBinOp "++" (ELit (LString "index ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " out of bounds")))))
(DFunDef false "pIndexErrorAt" (PWild) (EApp (EVar "panic") (ELit (LString "indexErrorAt: bad operand"))))
(DTypeSig true "pIndexErrorAtSite" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pIndexErrorAtSite" (PWild (PVar "i")) (EApp (EVar "pIndexErrorAt") (EVar "i")))
(DTypeSig true "pPanicAt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyVar "a")))))
(DFunDef false "pPanicAt" (PWild (PVar "v")) (EApp (EVar "pPanic") (EVar "v")))
(DTypeSig true "pSliceError" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pSliceError" ((PCon "VInt" (PVar "lo")) (PCon "VInt" (PVar "hi"))) (EApp (EApp (EVar "runtimePanic") (EVar "ESliceOob")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "slice [")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "lo")))) (ELit (LString ".."))) (EApp (EVar "$core.display") (EApp (EVar "pastText") (EVar "hi")))) (ELit (LString "] out of bounds")))))
(DFunDef false "pSliceError" (PWild PWild) (EApp (EVar "panic") (ELit (LString "sliceError: bad operands"))))
(DTypeSig false "pastText" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "pastText" ((PVar "n")) (EIf (EBinOp "==" (EVar "n") (EMethodRef "maxBound")) (ELit (LString "4611686018427387904")) (EIf (EVar "otherwise") (EApp (EVar "intToString") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "pExit" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Stderr") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pExit" ((PCon "VInt" (PVar "n"))) (EBlock (DoLet false false PWild (EIf (EUnOp "!" (EVar "runJsonMode")) (EApp (EVar "flushRunEnvelope") (EUnOp "!" (EVar "pendingRunDiags"))) (ELit LUnit))) (DoExpr (EApp (EVar "exit") (EVar "n"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pExit" (PWild) (EApp (EVar "panic") (ELit (LString "exit: not an Int"))))
