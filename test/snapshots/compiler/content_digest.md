# META
source_lines=8
stages=DESUGAR,MARK
# SOURCE
import bytes.{encodeUtf8}
import crypto.sha256_fast.{digest}
import hex as Hex

-- Interface and package identities hash the exact UTF-8 bytes of their input.
export
sha256Hex : String -> String
sha256Hex text = Hex.encode (digest (encodeUtf8 text))
# DESUGAR
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false))))
(DUse false (UseGroup ("crypto" "sha256_fast") ((mem "digest" false))))
(DUse false (UseAlias ("hex") "Hex"))
(DTypeSig true "sha256Hex" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "sha256Hex" ((PVar "text")) (EApp (EVar "Hex.encode") (EApp (EVar "digest") (EApp (EVar "encodeUtf8") (EVar "text")))))
# MARK
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false))))
(DUse false (UseGroup ("crypto" "sha256_fast") ((mem "digest" false))))
(DUse false (UseAlias ("hex") "Hex"))
(DTypeSig true "sha256Hex" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "sha256Hex" ((PVar "text")) (EApp (EVar "Hex.encode") (EApp (EVar "digest") (EApp (EVar "encodeUtf8") (EVar "text")))))
