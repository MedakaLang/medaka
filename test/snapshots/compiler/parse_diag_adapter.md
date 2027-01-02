# META
source_lines=40
stages=DESUGAR,MARK
# SOURCE
import list.{findMap}
import frontend.ast.{Loc(..)}
import frontend.parse_result.{ParseError, parseErrorDiagnostic}
import frontend.parse_diagnostic.{
  ParseDiagnostic, ParseEdit(..), EditApplicability(..), diagnosticCode,
  diagnosticLoc, diagnosticHelp, diagnosticEdits, renderParseDiagnostic
}
import driver.diagnostic_value.{
  Diag(..), Places(..), DiagId(..), Fix(..), Severity(..), withCode
}

withPath : String -> Loc -> Loc
withPath path (Loc _ sl sc el ec) = Loc path sl sc el ec

machineFix : String -> List ParseEdit -> Option Fix
machineFix path edits =
  findMap
    (edit => match edit
      ParseEdit loc _ replacement MachineApplicable =>
        Some (Fix (withPath path loc) replacement)
      _ => None)
    edits

export
parseDiagnosticToDiag : String -> ParseDiagnostic -> Diag
parseDiagnosticToDiag path diagnostic =
  Diag
    SevError
    (Coded (diagnosticCode diagnostic))
    (renderParseDiagnostic diagnostic)
    (Some (withPath path (diagnosticLoc diagnostic)))
    (diagnosticHelp diagnostic)
    (machineFix path (diagnosticEdits diagnostic))
    Alone

-- [text], the wording of [e] for a surface that prints no caret block, with the code of [e].
export
codedParseError : ParseError -> String -> String
codedParseError e text =
  withCode (Coded (diagnosticCode (parseErrorDiagnostic e))) text
# DESUGAR
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "ParseError" false) (mem "parseErrorDiagnostic" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "ParseEdit" true) (mem "EditApplicability" true) (mem "diagnosticCode" false) (mem "diagnosticLoc" false) (mem "diagnosticHelp" false) (mem "diagnosticEdits" false) (mem "renderParseDiagnostic" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "Places" true) (mem "DiagId" true) (mem "Fix" true) (mem "Severity" true) (mem "withCode" false))))
(DTypeSig false "withPath" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "withPath" ((PVar "path") (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "path")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))
(DTypeSig false "machineFix" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ParseEdit")) (TyApp (TyCon "Option") (TyCon "Fix")))))
(DFunDef false "machineFix" ((PVar "path") (PVar "edits")) (EApp (EApp (EVar "findMap") (ELam ((PVar "edit")) (EMatch (EVar "edit") (arm (PCon "ParseEdit" (PVar "loc") PWild (PVar "replacement") (PCon "MachineApplicable")) () (EApp (EVar "Some") (EApp (EApp (EVar "Fix") (EApp (EApp (EVar "withPath") (EVar "path")) (EVar "loc"))) (EVar "replacement")))) (arm PWild () (EVar "None"))))) (EVar "edits")))
(DTypeSig true "parseDiagnosticToDiag" (TyFun (TyCon "String") (TyFun (TyCon "ParseDiagnostic") (TyCon "Diag"))))
(DFunDef false "parseDiagnosticToDiag" ((PVar "path") (PVar "diagnostic")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EApp (EVar "diagnosticCode") (EVar "diagnostic")))) (EApp (EVar "renderParseDiagnostic") (EVar "diagnostic"))) (EApp (EVar "Some") (EApp (EApp (EVar "withPath") (EVar "path")) (EApp (EVar "diagnosticLoc") (EVar "diagnostic"))))) (EApp (EVar "diagnosticHelp") (EVar "diagnostic"))) (EApp (EApp (EVar "machineFix") (EVar "path")) (EApp (EVar "diagnosticEdits") (EVar "diagnostic")))) (EVar "Alone")))
(DTypeSig true "codedParseError" (TyFun (TyCon "ParseError") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "codedParseError" ((PVar "e") (PVar "text")) (EApp (EApp (EVar "withCode") (EApp (EVar "Coded") (EApp (EVar "diagnosticCode") (EApp (EVar "parseErrorDiagnostic") (EVar "e"))))) (EVar "text")))
# MARK
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "ParseError" false) (mem "parseErrorDiagnostic" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "ParseEdit" true) (mem "EditApplicability" true) (mem "diagnosticCode" false) (mem "diagnosticLoc" false) (mem "diagnosticHelp" false) (mem "diagnosticEdits" false) (mem "renderParseDiagnostic" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "Places" true) (mem "DiagId" true) (mem "Fix" true) (mem "Severity" true) (mem "withCode" false))))
(DTypeSig false "withPath" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "withPath" ((PVar "path") (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "path")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))
(DTypeSig false "machineFix" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ParseEdit")) (TyApp (TyCon "Option") (TyCon "Fix")))))
(DFunDef false "machineFix" ((PVar "path") (PVar "edits")) (EApp (EApp (EVar "findMap") (ELam ((PVar "edit")) (EMatch (EVar "edit") (arm (PCon "ParseEdit" (PVar "loc") PWild (PVar "replacement") (PCon "MachineApplicable")) () (EApp (EVar "Some") (EApp (EApp (EVar "Fix") (EApp (EApp (EVar "withPath") (EVar "path")) (EVar "loc"))) (EVar "replacement")))) (arm PWild () (EVar "None"))))) (EVar "edits")))
(DTypeSig true "parseDiagnosticToDiag" (TyFun (TyCon "String") (TyFun (TyCon "ParseDiagnostic") (TyCon "Diag"))))
(DFunDef false "parseDiagnosticToDiag" ((PVar "path") (PVar "diagnostic")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EApp (EVar "diagnosticCode") (EVar "diagnostic")))) (EApp (EVar "renderParseDiagnostic") (EVar "diagnostic"))) (EApp (EVar "Some") (EApp (EApp (EVar "withPath") (EVar "path")) (EApp (EVar "diagnosticLoc") (EVar "diagnostic"))))) (EApp (EVar "diagnosticHelp") (EVar "diagnostic"))) (EApp (EApp (EVar "machineFix") (EVar "path")) (EApp (EVar "diagnosticEdits") (EVar "diagnostic")))) (EVar "Alone")))
(DTypeSig true "codedParseError" (TyFun (TyCon "ParseError") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "codedParseError" ((PVar "e") (PVar "text")) (EApp (EApp (EVar "withCode") (EApp (EVar "Coded") (EApp (EVar "diagnosticCode") (EApp (EVar "parseErrorDiagnostic") (EVar "e"))))) (EVar "text")))
