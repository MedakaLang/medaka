# META
source_lines=67
stages=DESUGAR,MARK
# SOURCE
import driver.diagnostics.{
  Diag, Severity(..), mkDiag, cjFileEntry, cjAllToJsonWith
}
import frontend.ast.{Loc(..)}
import support.diag_codes.{DiagCode(..)}
import json.{Json, render}
import string.{replaceFirst, replaceAll}

public export data VmReportSpec = VmReportSpec {
  target : String,
  warnings : List (String, String, List Diag),
  notices : List (String, Json),
}

public export data VmReport = VmReport {
  entries : Array String,
  fallback : String,
  envelope : String,
  clean : String,
}

-- The message is a word every report prints as it is, and its key tells the
-- member from any other text: the serializer escapes a control character.
entryTemplate : String -> Option Loc -> String
entryTemplate file location =
  render (cjFileEntry file "" [mkDiag SevError EPanic "slot" location])
    |> replaceAll "\"code\":\"E-PANIC\"" "\"code\":\"\u{01}\""
    |> replaceAll "\"message\":\"slot\"" "\"message\":\"\u{02}\""

-- Ask the diagnostic serializer for the field order and coordinate convention.
-- The four distinct numbers occur only in this fixed template.
locatedTemplate : String
locatedTemplate =
  entryTemplate "\u{04}" (Some (Loc "" 10001 20000 30001 40000))
    |> replaceFirst "\\u0004" "\u{04}"
    |> replaceFirst "10000" "\u{05}"
    |> replaceFirst "20000" "\u{06}"
    |> replaceFirst "30000" "\u{07}"
    |> replaceFirst "40000" "\u{08}"

export
prepareVmReport : VmReportSpec -> VmReport
prepareVmReport spec =
  let fallback = entryTemplate spec.target None
  let warnings =
    stringJoin
      ","
      (map
        ((file, source, diags) => render (cjFileEntry file source diags))
        spec.warnings)
  let prefix = if warnings == "" then "" else warnings ++ ","
  -- The serializer places the root files field first. Replace only that field;
  -- notices may themselves contain JSON objects with an empty files member.
  let envelope =
    cjAllToJsonWith spec.notices []
      |> replaceFirst "\"files\":[]" ("\"files\":[" ++ prefix ++ "\u{03}]")
  VmReport {
    entries = [|"\u{01}range-v1", locatedTemplate|],
    fallback = fallback,
    envelope = envelope,
    clean =
      if isEmpty spec.warnings && isEmpty spec.notices then
        -- Native VM ingress admits GC-owned cells, including the empty report.
        stringConcat []
      else
        cjAllToJsonWith spec.notices spec.warnings,
  }
# DESUGAR
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" false) (mem "Severity" true) (mem "mkDiag" false) (mem "cjFileEntry" false) (mem "cjAllToJsonWith" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("json") ((mem "Json" false) (mem "render" false))))
(DUse false (UseGroup ("string") ((mem "replaceFirst" false) (mem "replaceAll" false))))
(DData Public "VmReportSpec" () ((variant "VmReportSpec" (ConNamed (field "target" (TyCon "String")) (field "warnings" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))) (field "notices" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))) ())
(DData Public "VmReport" () ((variant "VmReport" (ConNamed (field "entries" (TyApp (TyCon "Array") (TyCon "String"))) (field "fallback" (TyCon "String")) (field "envelope" (TyCon "String")) (field "clean" (TyCon "String"))))) ())
(DTypeSig false "entryTemplate" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String"))))
(DFunDef false "entryTemplate" ((PVar "file") (PVar "location")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "render") (EApp (EApp (EApp (EVar "cjFileEntry") (EVar "file")) (ELit (LString ""))) (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "EPanic")) (ELit (LString "slot"))) (EVar "location"))))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\"code\":\"E-PANIC\""))) (ELit (LString "\"code\":\"\u{01}\"")))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\"message\":\"slot\""))) (ELit (LString "\"message\":\"\u{02}\"")))))
(DTypeSig false "locatedTemplate" (TyCon "String"))
(DFunDef false "locatedTemplate" () (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "entryTemplate") (ELit (LString "\u{04}"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 10001))) (ELit (LInt 20000))) (ELit (LInt 30001))) (ELit (LInt 40000))))) (EApp (EApp (EVar "replaceFirst") (ELit (LString "\\u0004"))) (ELit (LString "\u{04}")))) (EApp (EApp (EVar "replaceFirst") (ELit (LString "10000"))) (ELit (LString "\u{05}")))) (EApp (EApp (EVar "replaceFirst") (ELit (LString "20000"))) (ELit (LString "\u{06}")))) (EApp (EApp (EVar "replaceFirst") (ELit (LString "30000"))) (ELit (LString "\u{07}")))) (EApp (EApp (EVar "replaceFirst") (ELit (LString "40000"))) (ELit (LString "\u{08}")))))
(DTypeSig true "prepareVmReport" (TyFun (TyCon "VmReportSpec") (TyCon "VmReport")))
(DFunDef false "prepareVmReport" ((PVar "spec")) (EBlock (DoLet false false (PVar "fallback") (EApp (EApp (EVar "entryTemplate") (EFieldAccess (EVar "spec") "target")) (EVar "None"))) (DoLet false false (PVar "warnings") (EApp (EApp (EVar "stringJoin") (ELit (LString ","))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "file") (PVar "source") (PVar "diags"))) (EApp (EVar "render") (EApp (EApp (EApp (EVar "cjFileEntry") (EVar "file")) (EVar "source")) (EVar "diags"))))) (EFieldAccess (EVar "spec") "warnings")))) (DoLet false false (PVar "prefix") (EIf (EBinOp "==" (EVar "warnings") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EVar "warnings") (ELit (LString ","))))) (DoLet false false (PVar "envelope") (EBinOp "|>" (EApp (EApp (EVar "cjAllToJsonWith") (EFieldAccess (EVar "spec") "notices")) (EListLit)) (EApp (EApp (EVar "replaceFirst") (ELit (LString "\"files\":[]"))) (EBinOp "++" (EBinOp "++" (ELit (LString "\"files\":[")) (EVar "prefix")) (ELit (LString "\u{03}]")))))) (DoExpr (ERecordCreate "VmReport" ((fa "entries" (EArrayLit (ELit (LString "\u{01}range-v1")) (EVar "locatedTemplate"))) (fa "fallback" (EVar "fallback")) (fa "envelope" (EVar "envelope")) (fa "clean" (EIf (EBinOp "&&" (EApp (EVar "isEmpty") (EFieldAccess (EVar "spec") "warnings")) (EApp (EVar "isEmpty") (EFieldAccess (EVar "spec") "notices"))) (EApp (EVar "stringConcat") (EListLit)) (EApp (EApp (EVar "cjAllToJsonWith") (EFieldAccess (EVar "spec") "notices")) (EFieldAccess (EVar "spec") "warnings")))))))))
# MARK
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" false) (mem "Severity" true) (mem "mkDiag" false) (mem "cjFileEntry" false) (mem "cjAllToJsonWith" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("json") ((mem "Json" false) (mem "render" false))))
(DUse false (UseGroup ("string") ((mem "replaceFirst" false) (mem "replaceAll" false))))
(DData Public "VmReportSpec" () ((variant "VmReportSpec" (ConNamed (field "target" (TyCon "String")) (field "warnings" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))) (field "notices" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))) ())
(DData Public "VmReport" () ((variant "VmReport" (ConNamed (field "entries" (TyApp (TyCon "Array") (TyCon "String"))) (field "fallback" (TyCon "String")) (field "envelope" (TyCon "String")) (field "clean" (TyCon "String"))))) ())
(DTypeSig false "entryTemplate" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String"))))
(DFunDef false "entryTemplate" ((PVar "file") (PVar "location")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "render") (EApp (EApp (EApp (EVar "cjFileEntry") (EVar "file")) (ELit (LString ""))) (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "EPanic")) (ELit (LString "slot"))) (EVar "location"))))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\"code\":\"E-PANIC\""))) (ELit (LString "\"code\":\"\u{01}\"")))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\"message\":\"slot\""))) (ELit (LString "\"message\":\"\u{02}\"")))))
(DTypeSig false "locatedTemplate" (TyCon "String"))
(DFunDef false "locatedTemplate" () (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "entryTemplate") (ELit (LString "\u{04}"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 10001))) (ELit (LInt 20000))) (ELit (LInt 30001))) (ELit (LInt 40000))))) (EApp (EApp (EVar "replaceFirst") (ELit (LString "\\u0004"))) (ELit (LString "\u{04}")))) (EApp (EApp (EVar "replaceFirst") (ELit (LString "10000"))) (ELit (LString "\u{05}")))) (EApp (EApp (EVar "replaceFirst") (ELit (LString "20000"))) (ELit (LString "\u{06}")))) (EApp (EApp (EVar "replaceFirst") (ELit (LString "30000"))) (ELit (LString "\u{07}")))) (EApp (EApp (EVar "replaceFirst") (ELit (LString "40000"))) (ELit (LString "\u{08}")))))
(DTypeSig true "prepareVmReport" (TyFun (TyCon "VmReportSpec") (TyCon "VmReport")))
(DFunDef false "prepareVmReport" ((PVar "spec")) (EBlock (DoLet false false (PVar "fallback") (EApp (EApp (EVar "entryTemplate") (EFieldAccess (EVar "spec") "target")) (EVar "None"))) (DoLet false false (PVar "warnings") (EApp (EApp (EVar "stringJoin") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "file") (PVar "source") (PVar "diags"))) (EApp (EVar "render") (EApp (EApp (EApp (EVar "cjFileEntry") (EVar "file")) (EVar "source")) (EVar "diags"))))) (EFieldAccess (EVar "spec") "warnings")))) (DoLet false false (PVar "prefix") (EIf (EBinOp "==" (EVar "warnings") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EVar "warnings") (ELit (LString ","))))) (DoLet false false (PVar "envelope") (EBinOp "|>" (EApp (EApp (EVar "cjAllToJsonWith") (EFieldAccess (EVar "spec") "notices")) (EListLit)) (EApp (EApp (EVar "replaceFirst") (ELit (LString "\"files\":[]"))) (EBinOp "++" (EBinOp "++" (ELit (LString "\"files\":[")) (EVar "prefix")) (ELit (LString "\u{03}]")))))) (DoExpr (ERecordCreate "VmReport" ((fa "entries" (EArrayLit (ELit (LString "\u{01}range-v1")) (EVar "locatedTemplate"))) (fa "fallback" (EVar "fallback")) (fa "envelope" (EVar "envelope")) (fa "clean" (EIf (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "spec") "warnings")) (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "spec") "notices"))) (EApp (EVar "stringConcat") (EListLit)) (EApp (EApp (EVar "cjAllToJsonWith") (EFieldAccess (EVar "spec") "notices")) (EFieldAccess (EVar "spec") "warnings")))))))))
