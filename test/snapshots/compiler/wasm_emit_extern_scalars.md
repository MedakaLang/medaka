# META
source_lines=135
stages=DESUGAR,MARK
# SOURCE
-- The externs over one word: the bit operations, the fixed-width conversions, the
-- Float functions, the character classes, hashing and the random generator.

import backend.wasm_emit_calls.{rtCallW}
import backend.wasm_emit_extern_call.{
  ExternCallW(..), OperandW(..), asChar, asFloatCell, asI64, asRef, asU64,
  inlineW, intW, runtimeW, unitW
}
import backend.wasm_emit_prim.{intShiftCall, lowIntBitsW}
import backend.wasm_emit_prog.{Prog(..)}
import backend.wasm_emit_registry.{globalW}
import frontend.ast.{fixedWidthMask}

-- the state of the generator, the global `rngStateGlobalLines` declares
export
rngStateW : String
rngStateW = "$mdk_rng_state"

-- 1 once `setSeed` / `restoreRandomState` or the first draw has set the state
export
rngSeededW : String
rngSeededW = "$mdk_rng_seeded"

export
scalarExternW : Prog -> String -> Option ExternCallW
scalarExternW prog = row
  where
    -- ── bits ──
    -- The `int`-prefixed bit externs are the originals under names no program shadows.
    row ("bitAnd" | "intBitAnd") = intW prog [AsInt, AsInt] (_ => ["i64.and"])
    row ("bitOr" | "intBitOr") = intW prog [AsInt, AsInt] (_ => ["i64.or"])
    row ("bitXor" | "intBitXor") = intW prog [AsInt, AsInt] (_ => ["i64.xor"])
    row ("bitNot" | "intBitNot") =
      intW prog [AsInt] (_ => ["i64.const -1", "i64.xor"])
    -- a negative amount panics and 63 or more shifts every bit out, as in native's
    -- `mdk_shift_left` and `mdk_shift_right`; bits shifted past bit 62 are dropped
    row ("shiftLeft" | "intShiftLeft") =
      intW prog [AsInt, AsInt] (_ => intShiftCall prog "left" ++ lowIntBitsW)
    row ("shiftRight" | "intShiftRight") =
      intW prog [AsInt, AsInt] (_ => intShiftCall prog "right")
    -- ── fixed widths ──
    row "u8Truncate" = truncateW prog "U8"
    row "u16Truncate" = truncateW prog "U16"
    row "u32Truncate" = truncateW prog "U32"
    row "i32Truncate" = intW prog [AsInt] (_ => ["i64.extend32_s"])
    -- these are an Int's own word
    row ("u8ToInt" | "u16ToInt" | "u32ToInt" | "i32ToInt") =
      inlineW [asRef] (_ => [])
    -- the same 64 bits, in the other type's cell
    row "i64FromBits" = inlineW [asU64] (_ => ["struct.new $i64"])
    row "i64ToBits" = inlineW [asI64] (_ => ["struct.new $u64"])
    -- the sign-extended word is the Int's value modulo 2^64
    row "u64Truncate" = inlineW [AsInt] (_ => ["struct.new $u64"])
    -- the low 63 bits, bit 62 the sign
    row "u64TruncateToInt" = intW prog [asU64] (_ => lowIntBitsW)
    row "u64BitAnd" = u64W "i64.and"
    row "u64BitOr" = u64W "i64.or"
    row "u64BitXor" = u64W "i64.xor"
    row "u64MulHigh" =
      runtimeW prog [asU64, asU64] "mdk_u64_mulhi" ["struct.new $u64"]
    row "u64ShiftLeft" =
      runtimeW prog [asU64, AsInt] "mdk_u64_shl" ["struct.new $u64"]
    row "u64ShiftRight" =
      runtimeW prog [asU64, AsInt] "mdk_u64_shr" ["struct.new $u64"]
    -- ── Float ──
    row "intToFloat" = runtimeW prog [AsInt] "mdk_int_to_float" []
    row "floatToInt" =
      intW prog [asFloatCell] (_ => [rtCallW prog "mdk_float_to_int" 1])
    row "intBitsToFloat" =
      inlineW [AsInt] (_ => ["f64.reinterpret_i64", "struct.new $float"])
    row (name@("sqrt" | "floor" | "ceil" | "trunc")) =
      inlineW [AsFloat] (_ => ["f64." ++ name, "struct.new $float"])
    row (name@("round" | "cbrt" | "exp" | "log" | "log2" | "log10" | "sin" | "cos" | "tan" | "asin" | "acos" | "atan" | "sinh" | "cosh" | "tanh")) =
      runtimeW prog [AsFloat] ("mdk_" ++ name) ["struct.new $float"]
    row (name@("pow" | "atan2" | "hypot")) =
      runtimeW prog [AsFloat, AsFloat] ("mdk_" ++ name) ["struct.new $float"]
    row "floatRem" =
      runtimeW prog [AsFloat, AsFloat] "mdk_float_rem" ["struct.new $float"]
    -- ── characters ──
    row "charCode" = inlineW [asChar] (_ => ["ref.i31"])
    row "charIsAlpha" = charW prog "mdk_char_is_alpha"
    row "charIsSpace" = charW prog "mdk_char_is_space"
    row "charIsUpper" = charW prog "mdk_char_is_upper"
    row "charIsLower" = charW prog "mdk_char_is_lower"
    row "charIsPunct" = charW prog "mdk_char_is_punct"
    row "charToUpper" = charW prog "mdk_char_to_upper"
    row "charToLower" = charW prog "mdk_char_to_lower"
    -- ── hashing ──
    row "hashInt" = runtimeW prog [AsInt] "mdk_hash_int" ["ref.i31"]
    row "hashChar" =
      inlineW
        [asChar]
        (_ => ["i64.extend_i32_s", rtCallW prog "mdk_hash_int" 1, "ref.i31"])
    row "hashBool" = charW prog "mdk_hash_bool"
    row "hashFloat" = runtimeW prog [asFloatCell] "mdk_hash_float" ["ref.i31"]
    -- ── random ──
    row "randomInt" =
      intW prog [AsInt, AsInt] (_ => [rtCallW prog "mdk_random_int" 2])
    row "randomBool" = runtimeW prog [Discarded] "mdk_random_bool" ["ref.i31"]
    row "randomChar" = runtimeW prog [Discarded] "mdk_random_char" ["ref.i31"]
    row "randomFloat" = runtimeW prog [Discarded] "mdk_random_float" []
    row "setSeed" = inlineW [AsInt] (_ => setStateW prog)
    row "restoreRandomState" = inlineW [asU64] (_ => setStateW prog)
    row "randomState" =
      inlineW
        [Discarded]
        (_ => [
          rtCallW prog "mdk_rng_ensure" 0,
          globalW prog "global.get" rngStateW,
          "struct.new $u64",
        ])
    row _ = None

-- a call on a character, or a Bool, that answers another word of 31 bits
charW : Prog -> String -> Option ExternCallW
charW prog fn = runtimeW prog [asChar] fn ["ref.i31"]

u64W : String -> Option ExternCallW
u64W op = inlineW [asU64, asU64] (_ => [op, "struct.new $u64"])

-- an Int's low bits, as many as [head] holds
truncateW : Prog -> String -> Option ExternCallW
truncateW prog head = do
  mask <- fixedWidthMask head
  intW prog [AsInt] (_ => ["i64.const " ++ intToString mask, "i64.and"])

-- the state on the stack as the generator's, which no seed is then drawn for
setStateW : Prog -> List String
setStateW prog =
  [
      globalW prog "global.set" rngStateW,
      "i32.const 1",
      globalW prog "global.set" rngSeededW,
    ]
    ++ unitW
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "rtCallW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_extern_call") ((mem "ExternCallW" true) (mem "OperandW" true) (mem "asChar" false) (mem "asFloatCell" false) (mem "asI64" false) (mem "asRef" false) (mem "asU64" false) (mem "inlineW" false) (mem "intW" false) (mem "runtimeW" false) (mem "unitW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prim") ((mem "intShiftCall" false) (mem "lowIntBitsW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "globalW" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "fixedWidthMask" false))))
(DTypeSig true "rngStateW" (TyCon "String"))
(DFunDef false "rngStateW" () (ELit (LString "$mdk_rng_state")))
(DTypeSig true "rngSeededW" (TyCon "String"))
(DFunDef false "rngSeededW" () (ELit (LString "$mdk_rng_seeded")))
(DTypeSig true "scalarExternW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ExternCallW")))))
(DFunDef false "scalarExternW" ((PVar "prog")) (ELetGroup ((lgb "row" (clause ((POr (PLit (LString "bitAnd")) (PLit (LString "intBitAnd")))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "AsInt") (EVar "AsInt"))) (ELam (PWild) (EListLit (ELit (LString "i64.and")))))) (clause ((POr (PLit (LString "bitOr")) (PLit (LString "intBitOr")))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "AsInt") (EVar "AsInt"))) (ELam (PWild) (EListLit (ELit (LString "i64.or")))))) (clause ((POr (PLit (LString "bitXor")) (PLit (LString "intBitXor")))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "AsInt") (EVar "AsInt"))) (ELam (PWild) (EListLit (ELit (LString "i64.xor")))))) (clause ((POr (PLit (LString "bitNot")) (PLit (LString "intBitNot")))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "AsInt"))) (ELam (PWild) (EListLit (ELit (LString "i64.const -1")) (ELit (LString "i64.xor")))))) (clause ((POr (PLit (LString "shiftLeft")) (PLit (LString "intShiftLeft")))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "AsInt") (EVar "AsInt"))) (ELam (PWild) (EBinOp "++" (EApp (EApp (EVar "intShiftCall") (EVar "prog")) (ELit (LString "left"))) (EVar "lowIntBitsW"))))) (clause ((POr (PLit (LString "shiftRight")) (PLit (LString "intShiftRight")))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "AsInt") (EVar "AsInt"))) (ELam (PWild) (EApp (EApp (EVar "intShiftCall") (EVar "prog")) (ELit (LString "right")))))) (clause ((PLit (LString "u8Truncate"))) (EApp (EApp (EVar "truncateW") (EVar "prog")) (ELit (LString "U8")))) (clause ((PLit (LString "u16Truncate"))) (EApp (EApp (EVar "truncateW") (EVar "prog")) (ELit (LString "U16")))) (clause ((PLit (LString "u32Truncate"))) (EApp (EApp (EVar "truncateW") (EVar "prog")) (ELit (LString "U32")))) (clause ((PLit (LString "i32Truncate"))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "AsInt"))) (ELam (PWild) (EListLit (ELit (LString "i64.extend32_s")))))) (clause ((POr (PLit (LString "u8ToInt")) (PLit (LString "u16ToInt")) (PLit (LString "u32ToInt")) (PLit (LString "i32ToInt")))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef"))) (ELam (PWild) (EListLit)))) (clause ((PLit (LString "i64FromBits"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asU64"))) (ELam (PWild) (EListLit (ELit (LString "struct.new $i64")))))) (clause ((PLit (LString "i64ToBits"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asI64"))) (ELam (PWild) (EListLit (ELit (LString "struct.new $u64")))))) (clause ((PLit (LString "u64Truncate"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "AsInt"))) (ELam (PWild) (EListLit (ELit (LString "struct.new $u64")))))) (clause ((PLit (LString "u64TruncateToInt"))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "asU64"))) (ELam (PWild) (EVar "lowIntBitsW")))) (clause ((PLit (LString "u64BitAnd"))) (EApp (EVar "u64W") (ELit (LString "i64.and")))) (clause ((PLit (LString "u64BitOr"))) (EApp (EVar "u64W") (ELit (LString "i64.or")))) (clause ((PLit (LString "u64BitXor"))) (EApp (EVar "u64W") (ELit (LString "i64.xor")))) (clause ((PLit (LString "u64MulHigh"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asU64") (EVar "asU64"))) (ELit (LString "mdk_u64_mulhi"))) (EListLit (ELit (LString "struct.new $u64"))))) (clause ((PLit (LString "u64ShiftLeft"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asU64") (EVar "AsInt"))) (ELit (LString "mdk_u64_shl"))) (EListLit (ELit (LString "struct.new $u64"))))) (clause ((PLit (LString "u64ShiftRight"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asU64") (EVar "AsInt"))) (ELit (LString "mdk_u64_shr"))) (EListLit (ELit (LString "struct.new $u64"))))) (clause ((PLit (LString "intToFloat"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "AsInt"))) (ELit (LString "mdk_int_to_float"))) (EListLit))) (clause ((PLit (LString "floatToInt"))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "asFloatCell"))) (ELam (PWild) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_float_to_int"))) (ELit (LInt 1))))))) (clause ((PLit (LString "intBitsToFloat"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "AsInt"))) (ELam (PWild) (EListLit (ELit (LString "f64.reinterpret_i64")) (ELit (LString "struct.new $float")))))) (clause ((PAs "name" (POr (PLit (LString "sqrt")) (PLit (LString "floor")) (PLit (LString "ceil")) (PLit (LString "trunc"))))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "AsFloat"))) (ELam (PWild) (EListLit (EBinOp "++" (ELit (LString "f64.")) (EVar "name")) (ELit (LString "struct.new $float")))))) (clause ((PAs "name" (POr (PLit (LString "round")) (PLit (LString "cbrt")) (PLit (LString "exp")) (PLit (LString "log")) (PLit (LString "log2")) (PLit (LString "log10")) (PLit (LString "sin")) (PLit (LString "cos")) (PLit (LString "tan")) (PLit (LString "asin")) (PLit (LString "acos")) (PLit (LString "atan")) (PLit (LString "sinh")) (PLit (LString "cosh")) (PLit (LString "tanh"))))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "AsFloat"))) (EBinOp "++" (ELit (LString "mdk_")) (EVar "name"))) (EListLit (ELit (LString "struct.new $float"))))) (clause ((PAs "name" (POr (PLit (LString "pow")) (PLit (LString "atan2")) (PLit (LString "hypot"))))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "AsFloat") (EVar "AsFloat"))) (EBinOp "++" (ELit (LString "mdk_")) (EVar "name"))) (EListLit (ELit (LString "struct.new $float"))))) (clause ((PLit (LString "floatRem"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "AsFloat") (EVar "AsFloat"))) (ELit (LString "mdk_float_rem"))) (EListLit (ELit (LString "struct.new $float"))))) (clause ((PLit (LString "charCode"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asChar"))) (ELam (PWild) (EListLit (ELit (LString "ref.i31")))))) (clause ((PLit (LString "charIsAlpha"))) (EApp (EApp (EVar "charW") (EVar "prog")) (ELit (LString "mdk_char_is_alpha")))) (clause ((PLit (LString "charIsSpace"))) (EApp (EApp (EVar "charW") (EVar "prog")) (ELit (LString "mdk_char_is_space")))) (clause ((PLit (LString "charIsUpper"))) (EApp (EApp (EVar "charW") (EVar "prog")) (ELit (LString "mdk_char_is_upper")))) (clause ((PLit (LString "charIsLower"))) (EApp (EApp (EVar "charW") (EVar "prog")) (ELit (LString "mdk_char_is_lower")))) (clause ((PLit (LString "charIsPunct"))) (EApp (EApp (EVar "charW") (EVar "prog")) (ELit (LString "mdk_char_is_punct")))) (clause ((PLit (LString "charToUpper"))) (EApp (EApp (EVar "charW") (EVar "prog")) (ELit (LString "mdk_char_to_upper")))) (clause ((PLit (LString "charToLower"))) (EApp (EApp (EVar "charW") (EVar "prog")) (ELit (LString "mdk_char_to_lower")))) (clause ((PLit (LString "hashInt"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "AsInt"))) (ELit (LString "mdk_hash_int"))) (EListLit (ELit (LString "ref.i31"))))) (clause ((PLit (LString "hashChar"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asChar"))) (ELam (PWild) (EListLit (ELit (LString "i64.extend_i32_s")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_hash_int"))) (ELit (LInt 1))) (ELit (LString "ref.i31")))))) (clause ((PLit (LString "hashBool"))) (EApp (EApp (EVar "charW") (EVar "prog")) (ELit (LString "mdk_hash_bool")))) (clause ((PLit (LString "hashFloat"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asFloatCell"))) (ELit (LString "mdk_hash_float"))) (EListLit (ELit (LString "ref.i31"))))) (clause ((PLit (LString "randomInt"))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "AsInt") (EVar "AsInt"))) (ELam (PWild) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_random_int"))) (ELit (LInt 2))))))) (clause ((PLit (LString "randomBool"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_random_bool"))) (EListLit (ELit (LString "ref.i31"))))) (clause ((PLit (LString "randomChar"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_random_char"))) (EListLit (ELit (LString "ref.i31"))))) (clause ((PLit (LString "randomFloat"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_random_float"))) (EListLit))) (clause ((PLit (LString "setSeed"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "AsInt"))) (ELam (PWild) (EApp (EVar "setStateW") (EVar "prog"))))) (clause ((PLit (LString "restoreRandomState"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asU64"))) (ELam (PWild) (EApp (EVar "setStateW") (EVar "prog"))))) (clause ((PLit (LString "randomState"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "Discarded"))) (ELam (PWild) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_rng_ensure"))) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EVar "rngStateW")) (ELit (LString "struct.new $u64")))))) (clause (PWild) (EVar "None")))) (EVar "row")))
(DTypeSig false "charW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ExternCallW")))))
(DFunDef false "charW" ((PVar "prog") (PVar "fn")) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asChar"))) (EVar "fn")) (EListLit (ELit (LString "ref.i31")))))
(DTypeSig false "u64W" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ExternCallW"))))
(DFunDef false "u64W" ((PVar "op")) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asU64") (EVar "asU64"))) (ELam (PWild) (EListLit (EVar "op") (ELit (LString "struct.new $u64"))))))
(DTypeSig false "truncateW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ExternCallW")))))
(DFunDef false "truncateW" ((PVar "prog") (PVar "head")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fixedWidthMask") (EVar "head"))) (ELam ((PVar "mask")) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "AsInt"))) (ELam (PWild) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "mask"))) (ELit (LString "i64.and"))))))))
(DTypeSig false "setStateW" (TyFun (TyCon "Prog") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "setStateW" ((PVar "prog")) (EBinOp "++" (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.set"))) (EVar "rngStateW")) (ELit (LString "i32.const 1")) (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.set"))) (EVar "rngSeededW"))) (EVar "unitW")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "rtCallW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_extern_call") ((mem "ExternCallW" true) (mem "OperandW" true) (mem "asChar" false) (mem "asFloatCell" false) (mem "asI64" false) (mem "asRef" false) (mem "asU64" false) (mem "inlineW" false) (mem "intW" false) (mem "runtimeW" false) (mem "unitW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prim") ((mem "intShiftCall" false) (mem "lowIntBitsW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "globalW" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "fixedWidthMask" false))))
(DTypeSig true "rngStateW" (TyCon "String"))
(DFunDef false "rngStateW" () (ELit (LString "$mdk_rng_state")))
(DTypeSig true "rngSeededW" (TyCon "String"))
(DFunDef false "rngSeededW" () (ELit (LString "$mdk_rng_seeded")))
(DTypeSig true "scalarExternW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ExternCallW")))))
(DFunDef false "scalarExternW" ((PVar "prog")) (ELetGroup ((lgb "row" (clause ((POr (PLit (LString "bitAnd")) (PLit (LString "intBitAnd")))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "AsInt") (EVar "AsInt"))) (ELam (PWild) (EListLit (ELit (LString "i64.and")))))) (clause ((POr (PLit (LString "bitOr")) (PLit (LString "intBitOr")))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "AsInt") (EVar "AsInt"))) (ELam (PWild) (EListLit (ELit (LString "i64.or")))))) (clause ((POr (PLit (LString "bitXor")) (PLit (LString "intBitXor")))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "AsInt") (EVar "AsInt"))) (ELam (PWild) (EListLit (ELit (LString "i64.xor")))))) (clause ((POr (PLit (LString "bitNot")) (PLit (LString "intBitNot")))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "AsInt"))) (ELam (PWild) (EListLit (ELit (LString "i64.const -1")) (ELit (LString "i64.xor")))))) (clause ((POr (PLit (LString "shiftLeft")) (PLit (LString "intShiftLeft")))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "AsInt") (EVar "AsInt"))) (ELam (PWild) (EBinOp "++" (EApp (EApp (EVar "intShiftCall") (EVar "prog")) (ELit (LString "left"))) (EVar "lowIntBitsW"))))) (clause ((POr (PLit (LString "shiftRight")) (PLit (LString "intShiftRight")))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "AsInt") (EVar "AsInt"))) (ELam (PWild) (EApp (EApp (EVar "intShiftCall") (EVar "prog")) (ELit (LString "right")))))) (clause ((PLit (LString "u8Truncate"))) (EApp (EApp (EVar "truncateW") (EVar "prog")) (ELit (LString "U8")))) (clause ((PLit (LString "u16Truncate"))) (EApp (EApp (EVar "truncateW") (EVar "prog")) (ELit (LString "U16")))) (clause ((PLit (LString "u32Truncate"))) (EApp (EApp (EVar "truncateW") (EVar "prog")) (ELit (LString "U32")))) (clause ((PLit (LString "i32Truncate"))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "AsInt"))) (ELam (PWild) (EListLit (ELit (LString "i64.extend32_s")))))) (clause ((POr (PLit (LString "u8ToInt")) (PLit (LString "u16ToInt")) (PLit (LString "u32ToInt")) (PLit (LString "i32ToInt")))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef"))) (ELam (PWild) (EListLit)))) (clause ((PLit (LString "i64FromBits"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asU64"))) (ELam (PWild) (EListLit (ELit (LString "struct.new $i64")))))) (clause ((PLit (LString "i64ToBits"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asI64"))) (ELam (PWild) (EListLit (ELit (LString "struct.new $u64")))))) (clause ((PLit (LString "u64Truncate"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "AsInt"))) (ELam (PWild) (EListLit (ELit (LString "struct.new $u64")))))) (clause ((PLit (LString "u64TruncateToInt"))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "asU64"))) (ELam (PWild) (EVar "lowIntBitsW")))) (clause ((PLit (LString "u64BitAnd"))) (EApp (EVar "u64W") (ELit (LString "i64.and")))) (clause ((PLit (LString "u64BitOr"))) (EApp (EVar "u64W") (ELit (LString "i64.or")))) (clause ((PLit (LString "u64BitXor"))) (EApp (EVar "u64W") (ELit (LString "i64.xor")))) (clause ((PLit (LString "u64MulHigh"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asU64") (EVar "asU64"))) (ELit (LString "mdk_u64_mulhi"))) (EListLit (ELit (LString "struct.new $u64"))))) (clause ((PLit (LString "u64ShiftLeft"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asU64") (EVar "AsInt"))) (ELit (LString "mdk_u64_shl"))) (EListLit (ELit (LString "struct.new $u64"))))) (clause ((PLit (LString "u64ShiftRight"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asU64") (EVar "AsInt"))) (ELit (LString "mdk_u64_shr"))) (EListLit (ELit (LString "struct.new $u64"))))) (clause ((PLit (LString "intToFloat"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "AsInt"))) (ELit (LString "mdk_int_to_float"))) (EListLit))) (clause ((PLit (LString "floatToInt"))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "asFloatCell"))) (ELam (PWild) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_float_to_int"))) (ELit (LInt 1))))))) (clause ((PLit (LString "intBitsToFloat"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "AsInt"))) (ELam (PWild) (EListLit (ELit (LString "f64.reinterpret_i64")) (ELit (LString "struct.new $float")))))) (clause ((PAs "name" (POr (PLit (LString "sqrt")) (PLit (LString "floor")) (PLit (LString "ceil")) (PLit (LString "trunc"))))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "AsFloat"))) (ELam (PWild) (EListLit (EBinOp "++" (ELit (LString "f64.")) (EVar "name")) (ELit (LString "struct.new $float")))))) (clause ((PAs "name" (POr (PLit (LString "round")) (PLit (LString "cbrt")) (PLit (LString "exp")) (PLit (LString "log")) (PLit (LString "log2")) (PLit (LString "log10")) (PLit (LString "sin")) (PLit (LString "cos")) (PLit (LString "tan")) (PLit (LString "asin")) (PLit (LString "acos")) (PLit (LString "atan")) (PLit (LString "sinh")) (PLit (LString "cosh")) (PLit (LString "tanh"))))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "AsFloat"))) (EBinOp "++" (ELit (LString "mdk_")) (EVar "name"))) (EListLit (ELit (LString "struct.new $float"))))) (clause ((PAs "name" (POr (PLit (LString "pow")) (PLit (LString "atan2")) (PLit (LString "hypot"))))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "AsFloat") (EVar "AsFloat"))) (EBinOp "++" (ELit (LString "mdk_")) (EVar "name"))) (EListLit (ELit (LString "struct.new $float"))))) (clause ((PLit (LString "floatRem"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "AsFloat") (EVar "AsFloat"))) (ELit (LString "mdk_float_rem"))) (EListLit (ELit (LString "struct.new $float"))))) (clause ((PLit (LString "charCode"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asChar"))) (ELam (PWild) (EListLit (ELit (LString "ref.i31")))))) (clause ((PLit (LString "charIsAlpha"))) (EApp (EApp (EVar "charW") (EVar "prog")) (ELit (LString "mdk_char_is_alpha")))) (clause ((PLit (LString "charIsSpace"))) (EApp (EApp (EVar "charW") (EVar "prog")) (ELit (LString "mdk_char_is_space")))) (clause ((PLit (LString "charIsUpper"))) (EApp (EApp (EVar "charW") (EVar "prog")) (ELit (LString "mdk_char_is_upper")))) (clause ((PLit (LString "charIsLower"))) (EApp (EApp (EVar "charW") (EVar "prog")) (ELit (LString "mdk_char_is_lower")))) (clause ((PLit (LString "charIsPunct"))) (EApp (EApp (EVar "charW") (EVar "prog")) (ELit (LString "mdk_char_is_punct")))) (clause ((PLit (LString "charToUpper"))) (EApp (EApp (EVar "charW") (EVar "prog")) (ELit (LString "mdk_char_to_upper")))) (clause ((PLit (LString "charToLower"))) (EApp (EApp (EVar "charW") (EVar "prog")) (ELit (LString "mdk_char_to_lower")))) (clause ((PLit (LString "hashInt"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "AsInt"))) (ELit (LString "mdk_hash_int"))) (EListLit (ELit (LString "ref.i31"))))) (clause ((PLit (LString "hashChar"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asChar"))) (ELam (PWild) (EListLit (ELit (LString "i64.extend_i32_s")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_hash_int"))) (ELit (LInt 1))) (ELit (LString "ref.i31")))))) (clause ((PLit (LString "hashBool"))) (EApp (EApp (EVar "charW") (EVar "prog")) (ELit (LString "mdk_hash_bool")))) (clause ((PLit (LString "hashFloat"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asFloatCell"))) (ELit (LString "mdk_hash_float"))) (EListLit (ELit (LString "ref.i31"))))) (clause ((PLit (LString "randomInt"))) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "AsInt") (EVar "AsInt"))) (ELam (PWild) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_random_int"))) (ELit (LInt 2))))))) (clause ((PLit (LString "randomBool"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_random_bool"))) (EListLit (ELit (LString "ref.i31"))))) (clause ((PLit (LString "randomChar"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_random_char"))) (EListLit (ELit (LString "ref.i31"))))) (clause ((PLit (LString "randomFloat"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "Discarded"))) (ELit (LString "mdk_random_float"))) (EListLit))) (clause ((PLit (LString "setSeed"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "AsInt"))) (ELam (PWild) (EApp (EVar "setStateW") (EVar "prog"))))) (clause ((PLit (LString "restoreRandomState"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asU64"))) (ELam (PWild) (EApp (EVar "setStateW") (EVar "prog"))))) (clause ((PLit (LString "randomState"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "Discarded"))) (ELam (PWild) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_rng_ensure"))) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EVar "rngStateW")) (ELit (LString "struct.new $u64")))))) (clause (PWild) (EVar "None")))) (EVar "row")))
(DTypeSig false "charW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ExternCallW")))))
(DFunDef false "charW" ((PVar "prog") (PVar "fn")) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asChar"))) (EVar "fn")) (EListLit (ELit (LString "ref.i31")))))
(DTypeSig false "u64W" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ExternCallW"))))
(DFunDef false "u64W" ((PVar "op")) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asU64") (EVar "asU64"))) (ELam (PWild) (EListLit (EVar "op") (ELit (LString "struct.new $u64"))))))
(DTypeSig false "truncateW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ExternCallW")))))
(DFunDef false "truncateW" ((PVar "prog") (PVar "head")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fixedWidthMask") (EVar "head"))) (ELam ((PVar "mask")) (EApp (EApp (EApp (EVar "intW") (EVar "prog")) (EListLit (EVar "AsInt"))) (ELam (PWild) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "mask"))) (ELit (LString "i64.and"))))))))
(DTypeSig false "setStateW" (TyFun (TyCon "Prog") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "setStateW" ((PVar "prog")) (EBinOp "++" (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.set"))) (EVar "rngStateW")) (ELit (LString "i32.const 1")) (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.set"))) (EVar "rngSeededW"))) (EVar "unitW")))
