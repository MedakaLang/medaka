# META
source_lines=57
stages=DESUGAR,MARK
# SOURCE
import bytes as B
import hex as Hex
import int as Int
import crypto.sha256_fast as Sha256Fast
import string.{splitOnce}
import tools.vm_run.{PreparedVm}
import tools.probe_transcript.{builtLine}

-- A probe's object lies in the test runner's scratch directory, which a held
-- test may be granted to write (`FileWrite = ["/tmp/*"]`), and a run after an
-- abort reads it again.  So a run is not told where the entry is by a file: it
-- is handed a token by the runner, which had it from the build over a pipe,
-- and runs only the object the token names.

-- The entry index and the object, by digest.
export
probeToken : PreparedVm -> String
probeToken prepared =
  "\{intToString prepared.entry}-\{Hex.encode (Sha256Fast.digest prepared.bytes)}"

-- Write the object, and say on standard output which one it is.
export
saveVmProbe : String -> PreparedVm -> <FileWrite, Stdout> Result String Unit
saveVmProbe path prepared = andThen (writeFileBytes
  (path ++ ".bco")
  (B.toArray prepared.bytes)) (_ =>
  sayBuilt prepared)

sayBuilt : PreparedVm -> <Stdout> Result String Unit
sayBuilt prepared =
  println (builtLine (probeToken prepared))
  Ok ()

-- A fresh process per section isolates program exits, output and globals.
-- The object's main wrapper returns Unit; [arguments] are what its `args` reads.
-- The bytes read are loaded only when they are the ones [token] names.
export
executeVmProbe : String -> String -> List String -> <IO> Result String Unit
executeVmProbe path token arguments = do
  (entry, digest) <- match tokenParts token
    Some parts => Ok parts
    None => Err "invalid VM test probe token"
  raw <- readFileBytes (path ++ ".bco")
  let object = B.fromArrayAssumeByteDomain raw
  if Hex.encode (Sha256Fast.digest object) /= digest then
    Err
      "the object at \{path}.bco is not the one this run built; nothing of it was run"
  else do
    program <- vmLoadObject (byteBlockFromIntArray raw) arguments
    _ <- vmRunScalar program entry 11
    Ok ()

tokenParts : String -> Option (Int, String)
tokenParts token = do
  (entryText, digest) <- splitOnce "-" token
  entry <- Int.parse entryText
  if entry >= 0 then Some (entry, digest) else None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseAlias ("crypto" "sha256_fast") "Sha256Fast"))
(DUse false (UseGroup ("string") ((mem "splitOnce" false))))
(DUse false (UseGroup ("tools" "vm_run") ((mem "PreparedVm" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "builtLine" false))))
(DTypeSig true "probeToken" (TyFun (TyCon "PreparedVm") (TyCon "String")))
(DFunDef false "probeToken" ((PVar "prepared")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "prepared") "entry")))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EVar "Hex.encode") (EApp (EVar "Sha256Fast.digest") (EFieldAccess (EVar "prepared") "bytes"))))) (ELit (LString ""))))
(DTypeSig true "saveVmProbe" (TyFun (TyCon "String") (TyFun (TyCon "PreparedVm") (TyEffect ("FileWrite" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "saveVmProbe" ((PVar "path") (PVar "prepared")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "writeFileBytes") (EBinOp "++" (EVar "path") (ELit (LString ".bco")))) (EApp (EVar "B.toArray") (EFieldAccess (EVar "prepared") "bytes")))) (ELam (PWild) (EApp (EVar "sayBuilt") (EVar "prepared")))))
(DTypeSig false "sayBuilt" (TyFun (TyCon "PreparedVm") (TyEffect ("Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "sayBuilt" ((PVar "prepared")) (EBlock (DoExpr (EApp (EVar "println") (EApp (EVar "builtLine") (EApp (EVar "probeToken") (EVar "prepared"))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig true "executeVmProbe" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "executeVmProbe" ((PVar "path") (PVar "token") (PVar "arguments")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "tokenParts") (EVar "token")) (arm (PCon "Some" (PVar "parts")) () (EApp (EVar "Ok") (EVar "parts"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "invalid VM test probe token")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "entry") (PVar "digest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EBinOp "++" (EVar "path") (ELit (LString ".bco"))))) (ELam ((PVar "raw")) (ELet false (PVar "object") (EApp (EVar "B.fromArrayAssumeByteDomain") (EVar "raw")) (EIf (EBinOp "/=" (EApp (EVar "Hex.encode") (EApp (EVar "Sha256Fast.digest") (EVar "object"))) (EVar "digest")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the object at ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ".bco is not the one this run built; nothing of it was run")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmLoadObject") (EApp (EVar "byteBlockFromIntArray") (EVar "raw"))) (EVar "arguments"))) (ELam ((PVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "vmRunScalar") (EVar "program")) (EVar "entry")) (ELit (LInt 11)))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))))))))))
(DTypeSig false "tokenParts" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "tokenParts" ((PVar "token")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "-"))) (EVar "token"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "entryText") (PVar "digest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EVar "entryText"))) (ELam ((PVar "entry")) (EIf (EBinOp ">=" (EVar "entry") (ELit (LInt 0))) (EApp (EVar "Some") (ETuple (EVar "entry") (EVar "digest"))) (EVar "None")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseAlias ("crypto" "sha256_fast") "Sha256Fast"))
(DUse false (UseGroup ("string") ((mem "splitOnce" false))))
(DUse false (UseGroup ("tools" "vm_run") ((mem "PreparedVm" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "builtLine" false))))
(DTypeSig true "probeToken" (TyFun (TyCon "PreparedVm") (TyCon "String")))
(DFunDef false "probeToken" ((PVar "prepared")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "prepared") "entry")))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EVar "Hex.encode") (EApp (EVar "Sha256Fast.digest") (EFieldAccess (EVar "prepared") "bytes"))))) (ELit (LString ""))))
(DTypeSig true "saveVmProbe" (TyFun (TyCon "String") (TyFun (TyCon "PreparedVm") (TyEffect ("FileWrite" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "saveVmProbe" ((PVar "path") (PVar "prepared")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "writeFileBytes") (EBinOp "++" (EVar "path") (ELit (LString ".bco")))) (EApp (EVar "B.toArray") (EFieldAccess (EVar "prepared") "bytes")))) (ELam (PWild) (EApp (EVar "sayBuilt") (EVar "prepared")))))
(DTypeSig false "sayBuilt" (TyFun (TyCon "PreparedVm") (TyEffect ("Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "sayBuilt" ((PVar "prepared")) (EBlock (DoExpr (EApp (EDictApp "println") (EApp (EVar "builtLine") (EApp (EVar "probeToken") (EVar "prepared"))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig true "executeVmProbe" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "executeVmProbe" ((PVar "path") (PVar "token") (PVar "arguments")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "tokenParts") (EVar "token")) (arm (PCon "Some" (PVar "parts")) () (EApp (EVar "Ok") (EVar "parts"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "invalid VM test probe token")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "entry") (PVar "digest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EBinOp "++" (EVar "path") (ELit (LString ".bco"))))) (ELam ((PVar "raw")) (ELet false (PVar "object") (EApp (EVar "B.fromArrayAssumeByteDomain") (EVar "raw")) (EIf (EBinOp "/=" (EApp (EVar "Hex.encode") (EApp (EVar "Sha256Fast.digest") (EVar "object"))) (EVar "digest")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the object at ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ".bco is not the one this run built; nothing of it was run")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmLoadObject") (EApp (EVar "byteBlockFromIntArray") (EVar "raw"))) (EVar "arguments"))) (ELam ((PVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "vmRunScalar") (EVar "program")) (EVar "entry")) (ELit (LInt 11)))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))))))))))
(DTypeSig false "tokenParts" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "tokenParts" ((PVar "token")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "-"))) (EVar "token"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "entryText") (PVar "digest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EVar "entryText"))) (ELam ((PVar "entry")) (EIf (EBinOp ">=" (EVar "entry") (ELit (LInt 0))) (EApp (EVar "Some") (ETuple (EVar "entry") (EVar "digest"))) (EVar "None")))))))))
