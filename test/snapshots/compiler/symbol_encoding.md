# META
source_lines=55
stages=DESUGAR,MARK
# SOURCE
import hex.{encodeString}
import string.{startsWith}
import u64 as U64

export
encodeComponent : String -> String
encodeComponent = encodeString

export
encodePair : String -> String -> String
encodePair mid name = "m\{encodeComponent mid}__\{name}"

-- Whether [name] can be an `encodePair`.  Some source identifiers answer yes too
-- (`max__x`), since a symbol is spelled as an identifier.
--
-- > map isSymbolSpelling [encodePair "a.b" "f", "m61__f", "map", "a__f"]
-- [True, True, False, False]
export
isSymbolSpelling : String -> Bool
isSymbolSpelling name = startsWith "m" name && isSome (stringIndexOf "__" name)

-- The djb2 hash of a name (seed 5381).  Both backends take it as the identity
-- word in a dictionary's header and as the header of the built-in cells, and the
-- emitted code carries it as a decimal constant.  Nothing dispatches on a
-- dictionary's header (a call loads a method-table slot), so two instance keys
-- hashing alike are harmless there.
--
-- `hashName` is not injective: djb2 is the radix-33 polynomial `5381*33^n +
-- Σ c_i*33^i` over an identifier alphabet of 74 code points, wider than the radix,
-- so `Δ_{i+1} = +1, Δ_i = −33` at two adjacent positions is an exact zero:
-- `hashName "Az" == hashName "BY" == 5862176`, `hashName "Mzone" == hashName
-- "NYone" == 210683374574`.  Do not use it as a key where equality must mean
-- identity.
--
-- Each step is computed in `U64`, which wraps by definition, and narrowed to its
-- low 63 bits: the value the tags have always had, when `Int` itself wrapped.
export
hashName : String -> Int
hashName s = hashChars (stringToChars s) 0 5381

hashChars : Array Char -> Int -> Int -> Int
hashChars cs i acc
  | i >= arrayLength cs = acc
  | otherwise =
    hashChars
      cs
      (i + 1)
      (U64.toIntTruncating
        (U64.truncate acc * 33 + U64.truncate (charCode (arrayGetUnsafe i cs))))

-- The non-negative remainder of [n] by [m]: `%` is negative for a negative
-- dividend, and a `hashName` can be negative.
export
posMod : Int -> Int -> Int
posMod n m = (n % m + m) % m
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("hex") ((mem "encodeString" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DUse false (UseAlias ("u64") "U64"))
(DTypeSig true "encodeComponent" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "encodeComponent" () (EVar "encodeString"))
(DTypeSig true "encodePair" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "encodePair" ((PVar "mid") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "m")) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "mid")))) (ELit (LString "__"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DTypeSig true "isSymbolSpelling" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSymbolSpelling" ((PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "m"))) (EVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "__"))) (EVar "name")))))
(DTypeSig true "hashName" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "hashName" ((PVar "s")) (EApp (EApp (EApp (EVar "hashChars") (EApp (EVar "stringToChars") (EVar "s"))) (ELit (LInt 0))) (ELit (LInt 5381))))
(DTypeSig false "hashChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "hashChars" ((PVar "cs") (PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "hashChars") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "U64.toIntTruncating") (EBinOp "+" (EBinOp "*" (EApp (EVar "U64.truncate") (EVar "acc")) (ELit (LInt 33))) (EApp (EVar "U64.truncate") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "posMod" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "posMod" ((PVar "n") (PVar "m")) (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "n") (EVar "m")) (EVar "m")) (EVar "m")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("hex") ((mem "encodeString" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DUse false (UseAlias ("u64") "U64"))
(DTypeSig true "encodeComponent" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "encodeComponent" () (EVar "encodeString"))
(DTypeSig true "encodePair" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "encodePair" ((PVar "mid") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "m")) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "mid")))) (ELit (LString "__"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DTypeSig true "isSymbolSpelling" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSymbolSpelling" ((PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "m"))) (EVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "__"))) (EVar "name")))))
(DTypeSig true "hashName" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "hashName" ((PVar "s")) (EApp (EApp (EApp (EVar "hashChars") (EApp (EVar "stringToChars") (EVar "s"))) (ELit (LInt 0))) (ELit (LInt 5381))))
(DTypeSig false "hashChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "hashChars" ((PVar "cs") (PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "hashChars") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "U64.toIntTruncating") (EBinOp "+" (EBinOp "*" (EApp (EVar "U64.truncate") (EVar "acc")) (ELit (LInt 33))) (EApp (EVar "U64.truncate") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "posMod" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "posMod" ((PVar "n") (PVar "m")) (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "n") (EVar "m")) (EVar "m")) (EVar "m")))
