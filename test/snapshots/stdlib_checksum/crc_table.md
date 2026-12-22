# META
source_lines=74
stages=DESUGAR,MARK
# SOURCE
{- | Table-driven CRC-32 checksums over any reflected polynomial.

   A `CrcTable` holds the 256 precomputed remainders of one 32-bit
   polynomial. `checksum.crc32` (the gzip, zip and PNG checksum) and
   `checksum.crc32c` (the Castagnoli checksum) are built on it. Use this
   module directly only for a CRC-32 variant those two do not cover.

   The variants this module computes all read bits least significant first,
   start the register at all ones and invert it at the end. That is what
   makes the running value the finished checksum: summing starts from `0`,
   and no separate finishing step exists. -}

-- The register is a `U32`, so every shift and XOR stays within 32 bits and
-- `U32.shiftRight` is the logical shift the reflected algorithm needs.

import array.{makeWith}
import bytes as B
import bytes.{Bytes, encodeUtf8}
import u32 as U32

{- | The remainders of one polynomial, the first argument of `update`.

   Build one with `fromPolynomial`, once, as a top-level value: building
   costs 2048 steps, and a table never changes. -}
export data CrcTable = CrcTable (Array U32)

{- | The table for a polynomial written in reflected form.

   Reflected form puts the coefficient of x^0 in the most significant bit
   and that of x^31 in the least; the coefficient of x^32 is always one and
   is left out. In this form 3988292384 (hexadecimal edb88320) is the IEEE
   802.3 polynomial, and 2197175160 (hexadecimal 82f63b78) is Castagnoli's.

   > update (fromPolynomial 3988292384) (encodeUtf8 "123456789") 0
   3421780262 -}
export
fromPolynomial : U32 -> CrcTable
fromPolynomial poly = CrcTable (makeWith 256 (i => entry poly (fromInt i)))

-- The remainder of one byte value: eight steps of "shift right, XOR the
-- polynomial in when the bit shifted out was set". `makeWith` hands out the
-- indices 0 to 255, which `fromInt` converts without loss.
entry : U32 -> U32 -> U32
entry poly n = go 8 n
  where
    go 0 c = c
    go k c =
      let shifted = U32.shiftRight c 1
      go (k - 1) (if U32.bitAnd c 1 == 1 then
        U32.bitXor poly shifted
      else
        shifted)

{- | The checksum of the bytes already summed into `crc`, followed by `bs`,
   under the polynomial of `table`.

   Start from `0`. Summing a stream piece by piece gives the same result as
   summing the whole in one call.

   > 0 |> update (fromPolynomial 2197175160) (encodeUtf8 "123456789")
   3808858755 -}
export
update : CrcTable -> Bytes -> U32 -> U32
update table bs crc =
  let (CrcTable remainders) = table
  U32.bitNot (B.fold (step remainders) (U32.bitNot crc) bs)

-- One byte into the register. The index is masked to 0..255 and the table
-- has 256 entries, so the panicking index form is always in bounds, and it
-- allocates no `Option` per byte as `array.get` would.
step : Array U32 -> U32 -> U8 -> U32
step remainders reg byte =
  let idx = U32.toInt (U32.bitAnd (U32.bitXor reg (U32.fromU8 byte)) 255)
  U32.bitXor remainders[idx] (U32.shiftRight reg 8)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "makeWith" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "encodeUtf8" false))))
(DUse false (UseAlias ("u32") "U32"))
(DData Abstract "CrcTable" () ((variant "CrcTable" (ConPos (TyApp (TyCon "Array") (TyCon "U32"))))) ())
(DTypeSig true "fromPolynomial" (TyFun (TyCon "U32") (TyCon "CrcTable")))
(DFunDef false "fromPolynomial" ((PVar "poly")) (EApp (EVar "CrcTable") (EApp (EApp (EVar "makeWith") (ELit (LInt 256))) (ELam ((PVar "i")) (EApp (EApp (EVar "entry") (EVar "poly")) (EApp (EVar "fromInt") (EVar "i")))))))
(DTypeSig false "entry" (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyCon "U32"))))
(DFunDef false "entry" ((PVar "poly") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PLit (LInt 0)) (PVar "c")) (EVar "c")) (clause ((PVar "k") (PVar "c")) (EBlock (DoLet false false (PVar "shifted") (EApp (EApp (EVar "U32.shiftRight") (EVar "c")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EBinOp "==" (EApp (EApp (EVar "U32.bitAnd") (EVar "c")) (ELit (LInt 1))) (ELit (LInt 1))) (EApp (EApp (EVar "U32.bitXor") (EVar "poly")) (EVar "shifted")) (EVar "shifted")))))))) (EApp (EApp (EVar "go") (ELit (LInt 8))) (EVar "n"))))
(DTypeSig true "update" (TyFun (TyCon "CrcTable") (TyFun (TyCon "Bytes") (TyFun (TyCon "U32") (TyCon "U32")))))
(DFunDef false "update" ((PVar "table") (PVar "bs") (PVar "crc")) (EBlock (DoLet false false (PCon "CrcTable" (PVar "remainders")) (EVar "table")) (DoExpr (EApp (EVar "U32.bitNot") (EApp (EApp (EApp (EVar "B.fold") (EApp (EVar "step") (EVar "remainders"))) (EApp (EVar "U32.bitNot") (EVar "crc"))) (EVar "bs"))))))
(DTypeSig false "step" (TyFun (TyApp (TyCon "Array") (TyCon "U32")) (TyFun (TyCon "U32") (TyFun (TyCon "U8") (TyCon "U32")))))
(DFunDef false "step" ((PVar "remainders") (PVar "reg") (PVar "byte")) (EBlock (DoLet false false (PVar "idx") (EApp (EVar "U32.toInt") (EApp (EApp (EVar "U32.bitAnd") (EApp (EApp (EVar "U32.bitXor") (EVar "reg")) (EApp (EVar "U32.fromU8") (EVar "byte")))) (ELit (LInt 255))))) (DoExpr (EApp (EApp (EVar "U32.bitXor") (EApp (EApp (EVar "$core.index") (EVar "remainders")) (EVar "idx"))) (EApp (EApp (EVar "U32.shiftRight") (EVar "reg")) (ELit (LInt 8)))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "makeWith" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "encodeUtf8" false))))
(DUse false (UseAlias ("u32") "U32"))
(DData Abstract "CrcTable" () ((variant "CrcTable" (ConPos (TyApp (TyCon "Array") (TyCon "U32"))))) ())
(DTypeSig true "fromPolynomial" (TyFun (TyCon "U32") (TyCon "CrcTable")))
(DFunDef false "fromPolynomial" ((PVar "poly")) (EApp (EVar "CrcTable") (EApp (EApp (EVar "makeWith") (ELit (LInt 256))) (ELam ((PVar "i")) (EApp (EApp (EVar "entry") (EVar "poly")) (EApp (EMethodRef "fromInt") (EVar "i")))))))
(DTypeSig false "entry" (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyCon "U32"))))
(DFunDef false "entry" ((PVar "poly") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PLit (LInt 0)) (PVar "c")) (EVar "c")) (clause ((PVar "k") (PVar "c")) (EBlock (DoLet false false (PVar "shifted") (EApp (EApp (EVar "U32.shiftRight") (EVar "c")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EBinOp "==" (EApp (EApp (EVar "U32.bitAnd") (EVar "c")) (ELit (LInt 1))) (ELit (LInt 1))) (EApp (EApp (EVar "U32.bitXor") (EVar "poly")) (EVar "shifted")) (EVar "shifted")))))))) (EApp (EApp (EVar "go") (ELit (LInt 8))) (EVar "n"))))
(DTypeSig true "update" (TyFun (TyCon "CrcTable") (TyFun (TyCon "Bytes") (TyFun (TyCon "U32") (TyCon "U32")))))
(DFunDef false "update" ((PVar "table") (PVar "bs") (PVar "crc")) (EBlock (DoLet false false (PCon "CrcTable" (PVar "remainders")) (EVar "table")) (DoExpr (EApp (EVar "U32.bitNot") (EApp (EApp (EApp (EVar "B.fold") (EApp (EVar "step") (EVar "remainders"))) (EApp (EVar "U32.bitNot") (EVar "crc"))) (EVar "bs"))))))
(DTypeSig false "step" (TyFun (TyApp (TyCon "Array") (TyCon "U32")) (TyFun (TyCon "U32") (TyFun (TyCon "U8") (TyCon "U32")))))
(DFunDef false "step" ((PVar "remainders") (PVar "reg") (PVar "byte")) (EBlock (DoLet false false (PVar "idx") (EApp (EVar "U32.toInt") (EApp (EApp (EVar "U32.bitAnd") (EApp (EApp (EVar "U32.bitXor") (EVar "reg")) (EApp (EVar "U32.fromU8") (EVar "byte")))) (ELit (LInt 255))))) (DoExpr (EApp (EApp (EVar "U32.bitXor") (EApp (EApp (EVar "$core.index") (EVar "remainders")) (EVar "idx"))) (EApp (EApp (EVar "U32.shiftRight") (EVar "reg")) (ELit (LInt 8)))))))
