# META
source_lines=31
stages=DESUGAR,MARK
# SOURCE
-- The SplitMix64 step on `U64`, which the random and the hash externs share.  Its
-- results are those of runtime/medaka_rt.c, bit for bit.

import u64 as U64

-- `U64` arithmetic wraps modulo 2^64, as C's `unsigned long long` does.  From state 42
-- `u64Mix` gives 803958421 under the mask, and the first draw modulo 6, plus one, is 2.
-- The interpreted program's own `U64` values are a separate matter: `VU64` carries two
-- halves.

export
u64Golden : U64
u64Golden = 0x9E3779B97F4A7C15

-- One step of the generator adds `u64Golden` to the state and finalizes it, and
-- `u64Mix`, the runtime's `mdk_hash_mix64`, does the same to its argument.
export
u64Finalize : U64 -> U64
u64Finalize z =
  let z1 = U64.bitXor z (U64.shiftRight z 30) * 0xBF58476D1CE4E5B9
  let z2 = U64.bitXor z1 (U64.shiftRight z1 27) * 0x94D049BB133111EB
  U64.bitXor z2 (U64.shiftRight z2 31)

export
u64Mix : U64 -> U64
u64Mix x = u64Finalize (x + u64Golden)

-- Low 30 bits (the native MDK_HASH_MASK = 2^30 - 1) as a non-negative Int.
export
u64Low30 : U64 -> Int
u64Low30 x = U64.toIntTruncating (U64.bitAnd x 0x3FFFFFFF)
# DESUGAR
(DUse false (UseAlias ("u64") "U64"))
(DTypeSig true "u64Golden" (TyCon "U64"))
(DFunDef false "u64Golden" () (ELit (LU64 2654435769 2135587861)))
(DTypeSig true "u64Finalize" (TyFun (TyCon "U64") (TyCon "U64")))
(DFunDef false "u64Finalize" ((PVar "z")) (EBlock (DoLet false false (PVar "z1") (EBinOp "*" (EApp (EApp (EVar "U64.bitXor") (EVar "z")) (EApp (EApp (EVar "U64.shiftRight") (EVar "z")) (ELit (LInt 30)))) (ELit (LU64 3210233709 484763065)))) (DoLet false false (PVar "z2") (EBinOp "*" (EApp (EApp (EVar "U64.bitXor") (EVar "z1")) (EApp (EApp (EVar "U64.shiftRight") (EVar "z1")) (ELit (LInt 27)))) (ELit (LU64 2496678331 321982955)))) (DoExpr (EApp (EApp (EVar "U64.bitXor") (EVar "z2")) (EApp (EApp (EVar "U64.shiftRight") (EVar "z2")) (ELit (LInt 31)))))))
(DTypeSig true "u64Mix" (TyFun (TyCon "U64") (TyCon "U64")))
(DFunDef false "u64Mix" ((PVar "x")) (EApp (EVar "u64Finalize") (EBinOp "+" (EVar "x") (EVar "u64Golden"))))
(DTypeSig true "u64Low30" (TyFun (TyCon "U64") (TyCon "Int")))
(DFunDef false "u64Low30" ((PVar "x")) (EApp (EVar "U64.toIntTruncating") (EApp (EApp (EVar "U64.bitAnd") (EVar "x")) (ELit (LInt 1073741823)))))
# MARK
(DUse false (UseAlias ("u64") "U64"))
(DTypeSig true "u64Golden" (TyCon "U64"))
(DFunDef false "u64Golden" () (ELit (LU64 2654435769 2135587861)))
(DTypeSig true "u64Finalize" (TyFun (TyCon "U64") (TyCon "U64")))
(DFunDef false "u64Finalize" ((PVar "z")) (EBlock (DoLet false false (PVar "z1") (EBinOp "*" (EApp (EApp (EVar "U64.bitXor") (EVar "z")) (EApp (EApp (EVar "U64.shiftRight") (EVar "z")) (ELit (LInt 30)))) (ELit (LU64 3210233709 484763065)))) (DoLet false false (PVar "z2") (EBinOp "*" (EApp (EApp (EVar "U64.bitXor") (EVar "z1")) (EApp (EApp (EVar "U64.shiftRight") (EVar "z1")) (ELit (LInt 27)))) (ELit (LU64 2496678331 321982955)))) (DoExpr (EApp (EApp (EVar "U64.bitXor") (EVar "z2")) (EApp (EApp (EVar "U64.shiftRight") (EVar "z2")) (ELit (LInt 31)))))))
(DTypeSig true "u64Mix" (TyFun (TyCon "U64") (TyCon "U64")))
(DFunDef false "u64Mix" ((PVar "x")) (EApp (EVar "u64Finalize") (EBinOp "+" (EVar "x") (EVar "u64Golden"))))
(DTypeSig true "u64Low30" (TyFun (TyCon "U64") (TyCon "Int")))
(DFunDef false "u64Low30" ((PVar "x")) (EApp (EVar "U64.toIntTruncating") (EApp (EApp (EVar "U64.bitAnd") (EVar "x")) (ELit (LInt 1073741823)))))
