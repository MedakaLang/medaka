# META
source_lines=9
stages=DESUGAR,MARK
# SOURCE
import hex.{encodeString}

export
encodeComponent : String -> String
encodeComponent = encodeString

export
encodePair : String -> String -> String
encodePair mid name = "m\{encodeComponent mid}__\{name}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("hex") ((mem "encodeString" false))))
(DTypeSig true "encodeComponent" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "encodeComponent" () (EVar "encodeString"))
(DTypeSig true "encodePair" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "encodePair" ((PVar "mid") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "m")) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "mid")))) (ELit (LString "__"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("hex") ((mem "encodeString" false))))
(DTypeSig true "encodeComponent" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "encodeComponent" () (EVar "encodeString"))
(DTypeSig true "encodePair" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "encodePair" ((PVar "mid") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "m")) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "mid")))) (ELit (LString "__"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
