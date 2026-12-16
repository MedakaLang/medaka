# META
source_lines=25
stages=DESUGAR,MARK
# SOURCE
import bytes as B
import string.{toInt}
import tools.vm_run.{PreparedVm}

-- Probe files live in the test runner's private scratch directory. Publish the
-- entry index after the object so the selector can only run a completed build.
export
writeVmProbe : String -> PreparedVm -> <FileWrite> Result String Unit
writeVmProbe path prepared = do
  _ <- writeFileBytes (path ++ ".bco") (B.toArray prepared.bytes)
  writeFile path (intToString prepared.entry)

-- A fresh process per section isolates program exits, output and globals.
-- The object's main wrapper returns Unit; [arguments] are what its `args` reads.
export
executeVmProbe : String -> List String -> <IO> Result String Unit
executeVmProbe path arguments = do
  text <- readFile path
  entry <- match toInt text
    Some n if n >= 0 => Ok n
    _ => Err "invalid VM test probe entry in \{path}"
  dataBytes <- readFileBytes (path ++ ".bco")
  program <- vmLoadObject (byteBlockFromIntArray dataBytes) arguments
  _ <- vmRunScalar program entry 11
  Ok ()
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("string") ((mem "toInt" false))))
(DUse false (UseGroup ("tools" "vm_run") ((mem "PreparedVm" false))))
(DTypeSig true "writeVmProbe" (TyFun (TyCon "String") (TyFun (TyCon "PreparedVm") (TyEffect ("FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeVmProbe" ((PVar "path") (PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EBinOp "++" (EVar "path") (ELit (LString ".bco")))) (EApp (EVar "B.toArray") (EFieldAccess (EVar "prepared") "bytes")))) (ELam (PWild) (EApp (EApp (EVar "writeFile") (EVar "path")) (EApp (EVar "intToString") (EFieldAccess (EVar "prepared") "entry"))))))
(DTypeSig true "executeVmProbe" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "executeVmProbe" ((PVar "path") (PVar "arguments")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "path"))) (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "toInt") (EVar "text")) (arm (PCon "Some" (PVar "n")) ((GBool (EBinOp ">=" (EVar "n") (ELit (LInt 0))))) (EApp (EVar "Ok") (EVar "n"))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "invalid VM test probe entry in ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))))) (ELam ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EBinOp "++" (EVar "path") (ELit (LString ".bco"))))) (ELam ((PVar "dataBytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmLoadObject") (EApp (EVar "byteBlockFromIntArray") (EVar "dataBytes"))) (EVar "arguments"))) (ELam ((PVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "vmRunScalar") (EVar "program")) (EVar "entry")) (ELit (LInt 11)))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("string") ((mem "toInt" false))))
(DUse false (UseGroup ("tools" "vm_run") ((mem "PreparedVm" false))))
(DTypeSig true "writeVmProbe" (TyFun (TyCon "String") (TyFun (TyCon "PreparedVm") (TyEffect ("FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeVmProbe" ((PVar "path") (PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EBinOp "++" (EVar "path") (ELit (LString ".bco")))) (EApp (EVar "B.toArray") (EFieldAccess (EVar "prepared") "bytes")))) (ELam (PWild) (EApp (EApp (EVar "writeFile") (EVar "path")) (EApp (EVar "intToString") (EFieldAccess (EVar "prepared") "entry"))))))
(DTypeSig true "executeVmProbe" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "executeVmProbe" ((PVar "path") (PVar "arguments")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "path"))) (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "toInt") (EVar "text")) (arm (PCon "Some" (PVar "n")) ((GBool (EBinOp ">=" (EVar "n") (ELit (LInt 0))))) (EApp (EVar "Ok") (EVar "n"))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "invalid VM test probe entry in ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))))) (ELam ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EBinOp "++" (EVar "path") (ELit (LString ".bco"))))) (ELam ((PVar "dataBytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmLoadObject") (EApp (EVar "byteBlockFromIntArray") (EVar "dataBytes"))) (EVar "arguments"))) (ELam ((PVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "vmRunScalar") (EVar "program")) (EVar "entry")) (ELit (LInt 11)))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))))))))
