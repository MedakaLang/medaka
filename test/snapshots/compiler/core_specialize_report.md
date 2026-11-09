# META
source_lines=44
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Route}
import ir.core_ir_sexp.{routeSexp, faithfulSexpMode}
import string.{join}
import support.util.{escStr}

public export data SpecializeDecision = SpecializeDecision {
  caller : String,
  target : String,
  dictionaries : List Route,
  reason : String,
  worker : String,
  addedExpressions : Int,
  usedWorkers : Int,
  usedExpressions : Int,
}

-- Events follow the selector's postorder walk of original application sites.
-- Dictionary values outside applications are outside this report's scope.
export
renderSpecializeReport : List Int ->
  Int ->
  Int ->
  List SpecializeDecision ->
  String
renderSpecializeReport limits workers expressions decisions =
  join
    "\n"
    ([
        "[dictionary-specialization v1]",
        "limits body,per-function,workers,added-expressions="
          ++ join "," (map intToString limits),
      ]
      ++ map renderDecision decisions
      ++ [
        "total workers=\{intToString workers} added-expressions=\{intToString expressions}",
        "[/dictionary-specialization]",
      ])

renderDecision : SpecializeDecision -> String
renderDecision d =
  "\{d.reason} caller=\{escStr d.caller} target=\{escStr d.target}"
    ++ " dictionaries=[\{join "," (map (routeSexp faithfulSexpMode) d.dictionaries)}]"
    ++ " worker=\{escStr d.worker} added=\{intToString d.addedExpressions}"
    ++ " used=\{intToString d.usedWorkers},\{intToString d.usedExpressions}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" false))))
(DUse false (UseGroup ("ir" "core_ir_sexp") ((mem "routeSexp" false) (mem "faithfulSexpMode" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("support" "util") ((mem "escStr" false))))
(DData Public "SpecializeDecision" () ((variant "SpecializeDecision" (ConNamed (field "caller" (TyCon "String")) (field "target" (TyCon "String")) (field "dictionaries" (TyApp (TyCon "List") (TyCon "Route"))) (field "reason" (TyCon "String")) (field "worker" (TyCon "String")) (field "addedExpressions" (TyCon "Int")) (field "usedWorkers" (TyCon "Int")) (field "usedExpressions" (TyCon "Int"))))) ())
(DTypeSig true "renderSpecializeReport" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "SpecializeDecision")) (TyCon "String"))))))
(DFunDef false "renderSpecializeReport" ((PVar "limits") (PVar "workers") (PVar "expressions") (PVar "decisions")) (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "[dictionary-specialization v1]")) (EBinOp "++" (ELit (LString "limits body,per-function,workers,added-expressions=")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "intToString")) (EVar "limits"))))) (EApp (EApp (EVar "map") (EVar "renderDecision")) (EVar "decisions"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "total workers=")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "workers")))) (ELit (LString " added-expressions="))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "expressions")))) (ELit (LString ""))) (ELit (LString "[/dictionary-specialization]"))))))
(DTypeSig false "renderDecision" (TyFun (TyCon "SpecializeDecision") (TyCon "String")))
(DFunDef false "renderDecision" ((PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "reason"))) (ELit (LString " caller="))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EFieldAccess (EVar "d") "caller")))) (ELit (LString " target="))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EFieldAccess (EVar "d") "target")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString " dictionaries=[")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "map") (EApp (EVar "routeSexp") (EVar "faithfulSexpMode"))) (EFieldAccess (EVar "d") "dictionaries"))))) (ELit (LString "]")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " worker=")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EFieldAccess (EVar "d") "worker")))) (ELit (LString " added="))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "d") "addedExpressions")))) (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " used=")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "d") "usedWorkers")))) (ELit (LString ","))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "d") "usedExpressions")))) (ELit (LString "")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" false))))
(DUse false (UseGroup ("ir" "core_ir_sexp") ((mem "routeSexp" false) (mem "faithfulSexpMode" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("support" "util") ((mem "escStr" false))))
(DData Public "SpecializeDecision" () ((variant "SpecializeDecision" (ConNamed (field "caller" (TyCon "String")) (field "target" (TyCon "String")) (field "dictionaries" (TyApp (TyCon "List") (TyCon "Route"))) (field "reason" (TyCon "String")) (field "worker" (TyCon "String")) (field "addedExpressions" (TyCon "Int")) (field "usedWorkers" (TyCon "Int")) (field "usedExpressions" (TyCon "Int"))))) ())
(DTypeSig true "renderSpecializeReport" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "SpecializeDecision")) (TyCon "String"))))))
(DFunDef false "renderSpecializeReport" ((PVar "limits") (PVar "workers") (PVar "expressions") (PVar "decisions")) (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "[dictionary-specialization v1]")) (EBinOp "++" (ELit (LString "limits body,per-function,workers,added-expressions=")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EVar "limits"))))) (EApp (EApp (EMethodRef "map") (EVar "renderDecision")) (EVar "decisions"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "total workers=")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "workers")))) (ELit (LString " added-expressions="))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "expressions")))) (ELit (LString ""))) (ELit (LString "[/dictionary-specialization]"))))))
(DTypeSig false "renderDecision" (TyFun (TyCon "SpecializeDecision") (TyCon "String")))
(DFunDef false "renderDecision" ((PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "reason"))) (ELit (LString " caller="))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EFieldAccess (EVar "d") "caller")))) (ELit (LString " target="))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EFieldAccess (EVar "d") "target")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString " dictionaries=[")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EApp (EVar "routeSexp") (EVar "faithfulSexpMode"))) (EFieldAccess (EVar "d") "dictionaries"))))) (ELit (LString "]")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " worker=")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EFieldAccess (EVar "d") "worker")))) (ELit (LString " added="))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "d") "addedExpressions")))) (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " used=")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "d") "usedWorkers")))) (ELit (LString ","))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "d") "usedExpressions")))) (ELit (LString "")))))
