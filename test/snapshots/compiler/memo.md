# META
source_lines=28
stages=DESUGAR,MARK
# SOURCE
-- A write-once cell holding a derived value, forced on first demand. A cell
-- follows its input's lifetime: one file's facts or visitor state, or a table
-- of the process that not every verb reads. Readers share one computation
-- without any table keyed by source text.
export data Memo a = Memo (Ref (Option a)) (Unit -> a)

export
memoNew : (Unit -> a) -> Memo a
memoNew f = Memo (Ref None) f

export
memoGet : Memo a -> a
memoGet (Memo cell f) = match !cell
  Some v => v
  None =>
    let v = f ()
    cell := Some v
    v

-- A cell already holding `v`.
export
memoReady : a -> Memo a
memoReady v = Memo (Ref (Some v)) (_ => v)

-- A cell holding `f` of what `m` holds, forcing `m` only when it is forced.
export
memoMap : (a -> b) -> Memo a -> Memo b
memoMap f m = memoNew (_ => f (memoGet m))
# DESUGAR
(DData Abstract "Memo" ("a") ((variant "Memo" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyCon "Unit") (TyVar "a"))))) ())
(DTypeSig true "memoNew" (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyApp (TyCon "Memo") (TyVar "a"))))
(DFunDef false "memoNew" ((PVar "f")) (EApp (EApp (EVar "Memo") (EApp (EVar "Ref") (EVar "None"))) (EVar "f")))
(DTypeSig true "memoGet" (TyFun (TyApp (TyCon "Memo") (TyVar "a")) (TyVar "a")))
(DFunDef false "memoGet" ((PCon "Memo" (PVar "cell") (PVar "f"))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Some" (PVar "v")) () (EVar "v")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "v") (EApp (EVar "f") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "v")))) (DoExpr (EVar "v"))))))
(DTypeSig true "memoReady" (TyFun (TyVar "a") (TyApp (TyCon "Memo") (TyVar "a"))))
(DFunDef false "memoReady" ((PVar "v")) (EApp (EApp (EVar "Memo") (EApp (EVar "Ref") (EApp (EVar "Some") (EVar "v")))) (ELam (PWild) (EVar "v"))))
(DTypeSig true "memoMap" (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyApp (TyCon "Memo") (TyVar "a")) (TyApp (TyCon "Memo") (TyVar "b")))))
(DFunDef false "memoMap" ((PVar "f") (PVar "m")) (EApp (EVar "memoNew") (ELam (PWild) (EApp (EVar "f") (EApp (EVar "memoGet") (EVar "m"))))))
# MARK
(DData Abstract "Memo" ("a") ((variant "Memo" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyCon "Unit") (TyVar "a"))))) ())
(DTypeSig true "memoNew" (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyApp (TyCon "Memo") (TyVar "a"))))
(DFunDef false "memoNew" ((PVar "f")) (EApp (EApp (EVar "Memo") (EApp (EVar "Ref") (EVar "None"))) (EVar "f")))
(DTypeSig true "memoGet" (TyFun (TyApp (TyCon "Memo") (TyVar "a")) (TyVar "a")))
(DFunDef false "memoGet" ((PCon "Memo" (PVar "cell") (PVar "f"))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Some" (PVar "v")) () (EVar "v")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "v") (EApp (EVar "f") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "v")))) (DoExpr (EVar "v"))))))
(DTypeSig true "memoReady" (TyFun (TyVar "a") (TyApp (TyCon "Memo") (TyVar "a"))))
(DFunDef false "memoReady" ((PVar "v")) (EApp (EApp (EVar "Memo") (EApp (EVar "Ref") (EApp (EVar "Some") (EVar "v")))) (ELam (PWild) (EVar "v"))))
(DTypeSig true "memoMap" (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyApp (TyCon "Memo") (TyVar "a")) (TyApp (TyCon "Memo") (TyVar "b")))))
(DFunDef false "memoMap" ((PVar "f") (PVar "m")) (EApp (EVar "memoNew") (ELam (PWild) (EApp (EVar "f") (EApp (EVar "memoGet") (EVar "m"))))))
