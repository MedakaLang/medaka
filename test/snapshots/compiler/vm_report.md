# META
source_lines=60
stages=DESUGAR,MARK
# SOURCE
import backend.bc_object.{SourceSite(..)}
import driver.diagnostics.{
  Diag, Severity(..), mkDiag, cjFileEntry, cjAllToJsonWith
}
import frontend.ast.{Loc(..)}
import support.diag_codes.{DiagCode(..)}
import json.{Json, stringify}
import string.{replace, replaceAll}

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

entryTemplate : String -> Option Loc -> String
entryTemplate file location =
  stringify (cjFileEntry file "" [mkDiag SevError EPanic "\u{02}" location])
    |> replaceAll "\"code\":\"E-PANIC\"" "\"code\":\"\u{01}\""
    |> replaceAll "\"message\":\"\\u0002\"" "\"message\":\"\u{02}\""

siteTemplate : String -> SourceSite -> String
siteTemplate fallback NoSourceSite = fallback
siteTemplate _ (SourceSite file line column endLine endColumn) =
  entryTemplate file (Some (Loc file line column endLine endColumn))

export
prepareVmReport : VmReportSpec -> List SourceSite -> VmReport
prepareVmReport spec sites =
  let fallback = entryTemplate spec.target None
  let warnings =
    stringJoin
      ","
      (map
        ((file, source, diags) => stringify (cjFileEntry file source diags))
        spec.warnings)
  let prefix = if warnings == "" then "" else warnings ++ ","
  -- The serializer places the root files field first. Replace only that field;
  -- notices may themselves contain JSON objects with an empty files member.
  let envelope =
    cjAllToJsonWith spec.notices []
      |> replace "\"files\":[]" ("\"files\":[" ++ prefix ++ "\u{03}]")
  VmReport {
    entries = arrayFromList (map (siteTemplate fallback) sites),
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
(DUse false (UseGroup ("backend" "bc_object") ((mem "SourceSite" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" false) (mem "Severity" true) (mem "mkDiag" false) (mem "cjFileEntry" false) (mem "cjAllToJsonWith" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("json") ((mem "Json" false) (mem "stringify" false))))
(DUse false (UseGroup ("string") ((mem "replace" false) (mem "replaceAll" false))))
(DData Public "VmReportSpec" () ((variant "VmReportSpec" (ConNamed (field "target" (TyCon "String")) (field "warnings" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))) (field "notices" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))) ())
(DData Public "VmReport" () ((variant "VmReport" (ConNamed (field "entries" (TyApp (TyCon "Array") (TyCon "String"))) (field "fallback" (TyCon "String")) (field "envelope" (TyCon "String")) (field "clean" (TyCon "String"))))) ())
(DTypeSig false "entryTemplate" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String"))))
(DFunDef false "entryTemplate" ((PVar "file") (PVar "location")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "stringify") (EApp (EApp (EApp (EVar "cjFileEntry") (EVar "file")) (ELit (LString ""))) (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "EPanic")) (ELit (LString "\u{02}"))) (EVar "location"))))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\"code\":\"E-PANIC\""))) (ELit (LString "\"code\":\"\u{01}\"")))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\"message\":\"\\u0002\""))) (ELit (LString "\"message\":\"\u{02}\"")))))
(DTypeSig false "siteTemplate" (TyFun (TyCon "String") (TyFun (TyCon "SourceSite") (TyCon "String"))))
(DFunDef false "siteTemplate" ((PVar "fallback") (PCon "NoSourceSite")) (EVar "fallback"))
(DFunDef false "siteTemplate" (PWild (PCon "SourceSite" (PVar "file") (PVar "line") (PVar "column") (PVar "endLine") (PVar "endColumn"))) (EApp (EApp (EVar "entryTemplate") (EVar "file")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "column")) (EVar "endLine")) (EVar "endColumn")))))
(DTypeSig true "prepareVmReport" (TyFun (TyCon "VmReportSpec") (TyFun (TyApp (TyCon "List") (TyCon "SourceSite")) (TyCon "VmReport"))))
(DFunDef false "prepareVmReport" ((PVar "spec") (PVar "sites")) (EBlock (DoLet false false (PVar "fallback") (EApp (EApp (EVar "entryTemplate") (EFieldAccess (EVar "spec") "target")) (EVar "None"))) (DoLet false false (PVar "warnings") (EApp (EApp (EVar "stringJoin") (ELit (LString ","))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "file") (PVar "source") (PVar "diags"))) (EApp (EVar "stringify") (EApp (EApp (EApp (EVar "cjFileEntry") (EVar "file")) (EVar "source")) (EVar "diags"))))) (EFieldAccess (EVar "spec") "warnings")))) (DoLet false false (PVar "prefix") (EIf (EBinOp "==" (EVar "warnings") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EVar "warnings") (ELit (LString ","))))) (DoLet false false (PVar "envelope") (EBinOp "|>" (EApp (EApp (EVar "cjAllToJsonWith") (EFieldAccess (EVar "spec") "notices")) (EListLit)) (EApp (EApp (EVar "replace") (ELit (LString "\"files\":[]"))) (EBinOp "++" (EBinOp "++" (ELit (LString "\"files\":[")) (EVar "prefix")) (ELit (LString "\u{03}]")))))) (DoExpr (ERecordCreate "VmReport" ((fa "entries" (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EApp (EVar "siteTemplate") (EVar "fallback"))) (EVar "sites")))) (fa "fallback" (EVar "fallback")) (fa "envelope" (EVar "envelope")) (fa "clean" (EIf (EBinOp "&&" (EApp (EVar "isEmpty") (EFieldAccess (EVar "spec") "warnings")) (EApp (EVar "isEmpty") (EFieldAccess (EVar "spec") "notices"))) (EApp (EVar "stringConcat") (EListLit)) (EApp (EApp (EVar "cjAllToJsonWith") (EFieldAccess (EVar "spec") "notices")) (EFieldAccess (EVar "spec") "warnings")))))))))
# MARK
(DUse false (UseGroup ("backend" "bc_object") ((mem "SourceSite" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" false) (mem "Severity" true) (mem "mkDiag" false) (mem "cjFileEntry" false) (mem "cjAllToJsonWith" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("json") ((mem "Json" false) (mem "stringify" false))))
(DUse false (UseGroup ("string") ((mem "replace" false) (mem "replaceAll" false))))
(DData Public "VmReportSpec" () ((variant "VmReportSpec" (ConNamed (field "target" (TyCon "String")) (field "warnings" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))) (field "notices" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))) ())
(DData Public "VmReport" () ((variant "VmReport" (ConNamed (field "entries" (TyApp (TyCon "Array") (TyCon "String"))) (field "fallback" (TyCon "String")) (field "envelope" (TyCon "String")) (field "clean" (TyCon "String"))))) ())
(DTypeSig false "entryTemplate" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String"))))
(DFunDef false "entryTemplate" ((PVar "file") (PVar "location")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "stringify") (EApp (EApp (EApp (EVar "cjFileEntry") (EVar "file")) (ELit (LString ""))) (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "EPanic")) (ELit (LString "\u{02}"))) (EVar "location"))))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\"code\":\"E-PANIC\""))) (ELit (LString "\"code\":\"\u{01}\"")))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\"message\":\"\\u0002\""))) (ELit (LString "\"message\":\"\u{02}\"")))))
(DTypeSig false "siteTemplate" (TyFun (TyCon "String") (TyFun (TyCon "SourceSite") (TyCon "String"))))
(DFunDef false "siteTemplate" ((PVar "fallback") (PCon "NoSourceSite")) (EVar "fallback"))
(DFunDef false "siteTemplate" (PWild (PCon "SourceSite" (PVar "file") (PVar "line") (PVar "column") (PVar "endLine") (PVar "endColumn"))) (EApp (EApp (EVar "entryTemplate") (EVar "file")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "column")) (EVar "endLine")) (EVar "endColumn")))))
(DTypeSig true "prepareVmReport" (TyFun (TyCon "VmReportSpec") (TyFun (TyApp (TyCon "List") (TyCon "SourceSite")) (TyCon "VmReport"))))
(DFunDef false "prepareVmReport" ((PVar "spec") (PVar "sites")) (EBlock (DoLet false false (PVar "fallback") (EApp (EApp (EVar "entryTemplate") (EFieldAccess (EVar "spec") "target")) (EVar "None"))) (DoLet false false (PVar "warnings") (EApp (EApp (EVar "stringJoin") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "file") (PVar "source") (PVar "diags"))) (EApp (EVar "stringify") (EApp (EApp (EApp (EVar "cjFileEntry") (EVar "file")) (EVar "source")) (EVar "diags"))))) (EFieldAccess (EVar "spec") "warnings")))) (DoLet false false (PVar "prefix") (EIf (EBinOp "==" (EVar "warnings") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EVar "warnings") (ELit (LString ","))))) (DoLet false false (PVar "envelope") (EBinOp "|>" (EApp (EApp (EVar "cjAllToJsonWith") (EFieldAccess (EVar "spec") "notices")) (EListLit)) (EApp (EApp (EVar "replace") (ELit (LString "\"files\":[]"))) (EBinOp "++" (EBinOp "++" (ELit (LString "\"files\":[")) (EVar "prefix")) (ELit (LString "\u{03}]")))))) (DoExpr (ERecordCreate "VmReport" ((fa "entries" (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EApp (EVar "siteTemplate") (EVar "fallback"))) (EVar "sites")))) (fa "fallback" (EVar "fallback")) (fa "envelope" (EVar "envelope")) (fa "clean" (EIf (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "spec") "warnings")) (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "spec") "notices"))) (EApp (EVar "stringConcat") (EListLit)) (EApp (EApp (EVar "cjAllToJsonWith") (EFieldAccess (EVar "spec") "notices")) (EFieldAccess (EVar "spec") "warnings")))))))))
