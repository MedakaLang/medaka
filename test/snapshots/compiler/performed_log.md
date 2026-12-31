# META
source_lines=30
stages=DESUGAR,MARK
# SOURCE
-- The log of extern calls MEDAKA_PERFORMED_LOG names, and the marks that tell the
-- program's calls from the evaluator's own.

-- The file `MEDAKA_PERFORMED_LOG` names during `medaka run`, else "".  The
-- runtime logs every effectful extern call of this process, the evaluator's own
-- as well as those it makes for the program, so the evaluator writes the `begin`
-- and `end` that tell a reader which are the program's
-- (`compiler/tools/containment_gate_test.mdk` states the format).
export
performedLog : Ref String
performedLog = Ref ""

-- Appends [text] to the performed log, if there is one.  The append is an extern
-- call too, so its own line, which names the log, comes before [text].
export
markPerformed : String -> <FileWrite | e> Unit
markPerformed text = match !performedLog
  "" => ()
  path => match appendFile path "\{text}\n"
    Ok _ => ()
    Err reason => panic "cannot write MEDAKA_PERFORMED_LOG \{path}: \{reason}"

-- [work]'s answer, its extern calls marked as the evaluator's own.
export
asEvaluator : (Unit -> <e> a) -> <FileWrite | e> a
asEvaluator work =
  markPerformed "end"
  let result = work ()
  markPerformed "begin"
  result
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DTypeSig true "performedLog" (TyApp (TyCon "Ref") (TyCon "String")))
(DFunDef false "performedLog" () (EApp (EVar "Ref") (ELit (LString ""))))
(DTypeSig true "markPerformed" (TyFun (TyCon "String") (TyEffect ("FileWrite") (Some "e") (TyCon "Unit"))))
(DFunDef false "markPerformed" ((PVar "text")) (EMatch (EUnOp "!" (EVar "performedLog")) (arm (PLit (LString "")) () (ELit LUnit)) (arm (PVar "path") () (EMatch (EApp (EApp (EVar "appendFile") (EVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\n")))) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot write MEDAKA_PERFORMED_LOG ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString "")))))))))
(DTypeSig true "asEvaluator" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect ("FileWrite") (Some "e") (TyVar "a"))))
(DFunDef false "asEvaluator" ((PVar "work")) (EBlock (DoExpr (EApp (EVar "markPerformed") (ELit (LString "end")))) (DoLet false false (PVar "result") (EApp (EVar "work") (ELit LUnit))) (DoExpr (EApp (EVar "markPerformed") (ELit (LString "begin")))) (DoExpr (EVar "result"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DTypeSig true "performedLog" (TyApp (TyCon "Ref") (TyCon "String")))
(DFunDef false "performedLog" () (EApp (EVar "Ref") (ELit (LString ""))))
(DTypeSig true "markPerformed" (TyFun (TyCon "String") (TyEffect ("FileWrite") (Some "e") (TyCon "Unit"))))
(DFunDef false "markPerformed" ((PVar "text")) (EMatch (EUnOp "!" (EVar "performedLog")) (arm (PLit (LString "")) () (ELit LUnit)) (arm (PVar "path") () (EMatch (EApp (EApp (EVar "appendFile") (EVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\n")))) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot write MEDAKA_PERFORMED_LOG ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString "")))))))))
(DTypeSig true "asEvaluator" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect ("FileWrite") (Some "e") (TyVar "a"))))
(DFunDef false "asEvaluator" ((PVar "work")) (EBlock (DoExpr (EApp (EVar "markPerformed") (ELit (LString "end")))) (DoLet false false (PVar "result") (EApp (EVar "work") (ELit LUnit))) (DoExpr (EApp (EVar "markPerformed") (ELit (LString "begin")))) (DoExpr (EVar "result"))))
