# META
source_lines=53
stages=DESUGAR,MARK
# SOURCE
-- The IR a build keeps beside its output: whether it is asked to, where it goes, and what
-- the build says of it.

import driver.build_request.{BuildTarget(..)}
import driver.build_output.{writeOutput}
import support.path.{hostTextAt}
import support.diag_codes.{DiagCode(..)}
import support.util.{envOr}
import string.{replaceFirst}
import driver.diagnostics.{Diag, Severity(..), mkDiag}

-- Whether a build keeps its IR: the flag, or the variable for a build something else starts.
-- The kept file is a copy beside the output of IR the build has already read from its own
-- scratch directory, so no build compiles another's IR.  Two builds that share an output path
-- race for the kept file as they do for the output itself.
export
effectiveKeepIr : Bool -> <IO> Bool
effectiveKeepIr cliFlag = cliFlag || envOr "MEDAKA_KEEP_IR" "" /= ""

-- The diagnostic code a failed keep-IR copy reports under.  Registered in
-- compiler/DIAGNOSTIC-CODES-DESIGN.md alongside R-BUILD-FAILED.
export
keepIrFailedCode : DiagCode
keepIrFailedCode = WKeepIrFailed

-- The outcome of keeping [contents] at [path]: the path, or a warning.  A copy that cannot be
-- written does not fail the build, and is data on the report so that `--json` carries it.
export
keepIrOutcome : String -> String -> <IO> (Option String, List Diag)
keepIrOutcome path contents = match writeOutput path contents
  Ok _ => (Some path, [])
  Err e => (
    None,
    [
      mkDiag
        SevWarning
        keepIrFailedCode
        "could not keep IR at \{path}: \{hostTextAt path e}"
        None,
    ],
  )

-- [ir] with [scope] as a comment under its first line, which is the ABI version.
export
labelledIr : Option String -> String -> String
labelledIr None ir = ir
labelledIr (Some scope) ir = replaceFirst "\n" "\n; \{scope}\n" ir

-- Where `--keep-ir` leaves the IR of the program built at [out].
export
keptIrPath : BuildTarget -> String -> String
keptIrPath TNative out = out ++ ".ll"
keptIrPath TWasm out = out ++ ".wat"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildTarget" true))))
(DUse false (UseGroup ("driver" "build_output") ((mem "writeOutput" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("string") ((mem "replaceFirst" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" false) (mem "Severity" true) (mem "mkDiag" false))))
(DTypeSig true "effectiveKeepIr" (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "effectiveKeepIr" ((PVar "cliFlag")) (EBinOp "||" (EVar "cliFlag") (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_KEEP_IR"))) (ELit (LString ""))) (ELit (LString "")))))
(DTypeSig true "keepIrFailedCode" (TyCon "DiagCode"))
(DFunDef false "keepIrFailedCode" () (EVar "WKeepIrFailed"))
(DTypeSig true "keepIrOutcome" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "keepIrOutcome" ((PVar "path") (PVar "contents")) (EMatch (EApp (EApp (EVar "writeOutput") (EVar "path")) (EVar "contents")) (arm (PCon "Ok" PWild) () (ETuple (EApp (EVar "Some") (EVar "path")) (EListLit))) (arm (PCon "Err" (PVar "e")) () (ETuple (EVar "None") (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "keepIrFailedCode")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not keep IR at ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString "")))) (EVar "None")))))))
(DTypeSig true "labelledIr" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "labelledIr" ((PCon "None") (PVar "ir")) (EVar "ir"))
(DFunDef false "labelledIr" ((PCon "Some" (PVar "scope")) (PVar "ir")) (EApp (EApp (EApp (EVar "replaceFirst") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "\n; ")) (EApp (EVar "$core.display") (EVar "scope"))) (ELit (LString "\n")))) (EVar "ir")))
(DTypeSig true "keptIrPath" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "keptIrPath" ((PCon "TNative") (PVar "out")) (EBinOp "++" (EVar "out") (ELit (LString ".ll"))))
(DFunDef false "keptIrPath" ((PCon "TWasm") (PVar "out")) (EBinOp "++" (EVar "out") (ELit (LString ".wat"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildTarget" true))))
(DUse false (UseGroup ("driver" "build_output") ((mem "writeOutput" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("string") ((mem "replaceFirst" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" false) (mem "Severity" true) (mem "mkDiag" false))))
(DTypeSig true "effectiveKeepIr" (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "effectiveKeepIr" ((PVar "cliFlag")) (EBinOp "||" (EVar "cliFlag") (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_KEEP_IR"))) (ELit (LString ""))) (ELit (LString "")))))
(DTypeSig true "keepIrFailedCode" (TyCon "DiagCode"))
(DFunDef false "keepIrFailedCode" () (EVar "WKeepIrFailed"))
(DTypeSig true "keepIrOutcome" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "keepIrOutcome" ((PVar "path") (PVar "contents")) (EMatch (EApp (EApp (EVar "writeOutput") (EVar "path")) (EVar "contents")) (arm (PCon "Ok" PWild) () (ETuple (EApp (EVar "Some") (EVar "path")) (EListLit))) (arm (PCon "Err" (PVar "e")) () (ETuple (EVar "None") (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "keepIrFailedCode")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not keep IR at ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString "")))) (EVar "None")))))))
(DTypeSig true "labelledIr" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "labelledIr" ((PCon "None") (PVar "ir")) (EVar "ir"))
(DFunDef false "labelledIr" ((PCon "Some" (PVar "scope")) (PVar "ir")) (EApp (EApp (EApp (EVar "replaceFirst") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "\n; ")) (EApp (EVar "$core.display") (EVar "scope"))) (ELit (LString "\n")))) (EVar "ir")))
(DTypeSig true "keptIrPath" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "keptIrPath" ((PCon "TNative") (PVar "out")) (EBinOp "++" (EVar "out") (ELit (LString ".ll"))))
(DFunDef false "keptIrPath" ((PCon "TWasm") (PVar "out")) (EBinOp "++" (EVar "out") (ELit (LString ".wat"))))
