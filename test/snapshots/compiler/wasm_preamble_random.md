# META
source_lines=163
stages=DESUGAR,MARK
# SOURCE
-- The random generator and the hashes, which mix with one function.

import backend.wasm_preamble_text.{WatCall}

-- The random generator: medaka_rt.c's SplitMix64, so a seed gives the same stream.  Until
-- `setSeed` or `restoreRandomState` sets `$mdk_rng_seeded`, the first draw takes its seed
-- from the host's `mdk_rng_seed`: MEDAKA_SEED where the host has an environment, else
-- random bytes.  `randomInt lo hi` includes both ends, `randomBool` is the low bit and
-- `randomChar` is one of the ASCII codes 32 to 126.
export
rngStateGlobalLines : List String
rngStateGlobalLines = [
  "  (global $mdk_rng_state (mut i64) (i64.const 0))",
  "  (global $mdk_rng_seeded (mut i32) (i32.const 0))",
]

export
rngRuntimeLines : WatCall -> List String
rngRuntimeLines callW = [
  "  ;; ── W8 SplitMix64 RNG (byte-identical to medaka_rt.c) ──",
  "  (func $mdk_rng_ensure",
  "    (if (i32.eqz (global.get $mdk_rng_seeded))",
  "      (then",
  "        (global.set $mdk_rng_state (\{callW "mdk_rng_seed" 0}))",
  "        (global.set $mdk_rng_seeded (i32.const 1)))))",
  "  (func $mdk_next_u64 (result i64)",
  "    (local $z i64)",
  "    (\{callW "mdk_rng_ensure" 0})",
  "    (global.set $mdk_rng_state (i64.add (global.get $mdk_rng_state) (i64.const 0x9E3779B97F4A7C15)))",
  "    (local.set $z (global.get $mdk_rng_state))",
  "    (local.set $z (i64.mul (i64.xor (local.get $z) (i64.shr_u (local.get $z) (i64.const 30))) (i64.const 0xBF58476D1CE4E5B9)))",
  "    (local.set $z (i64.mul (i64.xor (local.get $z) (i64.shr_u (local.get $z) (i64.const 27))) (i64.const 0x94D049BB133111EB)))",
  "    (i64.xor (local.get $z) (i64.shr_u (local.get $z) (i64.const 31))))",
  "  ;; #179 randomInt lo hi : i64 lo/hi -> i64 in [lo,hi] (INCLUSIVE).  lo > hi -> lo.",
  "  ;; i64 (not i32): a range > 2^30 (e.g. randomInt 0 1000000000000000) overflows i32 —",
  "  ;; and a draw can exceed i31, so the result is an i64, not an i31 box.",
  "  ;; Byte-identical to native mdk_random_int (runtime/medaka_rt.c) and to pRandomInt",
  "  ;; (compiler/eval/eval.mdk): the span hi-lo+1 is read UNSIGNED, so the full Int",
  "  ;; range's 2^63 draws too; it is never 0 for 63-bit bounds.",
  "  ;; Exactly uniform: mask each draw to the smallest 2^k-1 covering span-1",
  "  ;; (smear the top bit down) and redraw while it is >= span.",
  "  (func $mdk_random_int (param $lo i64) (param $hi i64) (result i64)",
  "    (local $span i64) (local $mask i64) (local $v i64)",
  "    (if (result i64) (i64.lt_s (local.get $hi) (local.get $lo))",
  "      (then (local.get $lo))",
  "      (else",
  "        (local.set $span (i64.add (i64.sub (local.get $hi) (local.get $lo)) (i64.const 1)))",
  "        (local.set $mask (i64.sub (local.get $span) (i64.const 1)))",
  "        (local.set $mask (i64.or (local.get $mask) (i64.shr_u (local.get $mask) (i64.const 1))))",
  "        (local.set $mask (i64.or (local.get $mask) (i64.shr_u (local.get $mask) (i64.const 2))))",
  "        (local.set $mask (i64.or (local.get $mask) (i64.shr_u (local.get $mask) (i64.const 4))))",
  "        (local.set $mask (i64.or (local.get $mask) (i64.shr_u (local.get $mask) (i64.const 8))))",
  "        (local.set $mask (i64.or (local.get $mask) (i64.shr_u (local.get $mask) (i64.const 16))))",
  "        (local.set $mask (i64.or (local.get $mask) (i64.shr_u (local.get $mask) (i64.const 32))))",
  "        (loop $again",
  "          (local.set $v (i64.and (\{callW "mdk_next_u64" 0}) (local.get $mask)))",
  "          (br_if $again (i64.ge_u (local.get $v) (local.get $span))))",
  "        (i64.add (local.get $lo) (local.get $v)))))",
  "  (func $mdk_random_bool (result i32)",
  "    (i32.wrap_i64 (i64.and (\{callW "mdk_next_u64" 0}) (i64.const 1))))",
  "  ;; randomChar: the same mask-and-reject over 95 values (mask 127); mirrors",
  "  ;; mdk_random_char (runtime/medaka_rt.c) and pRandomChar (compiler/eval/eval.mdk).",
  "  (func $mdk_random_char (result i32)",
  "    (local $v i64)",
  "    (loop $again",
  "      (local.set $v (i64.and (\{callW "mdk_next_u64" 0}) (i64.const 127)))",
  "      (br_if $again (i64.ge_u (local.get $v) (i64.const 95))))",
  "    (i32.add (i32.const 32) (i32.wrap_i64 (local.get $v))))",
]

-- `hashInt` and `hashChar`, as medaka_rt.c has them: the last step of SplitMix64, cut to
-- the low 30 bits, which an i31 holds.  `hashBool` is 0 or 1.
export
hashRuntimeLines : WatCall -> List String
hashRuntimeLines callW = [
  "  ;; ── W8 per-type hashers (byte-identical to medaka_rt.c) ──",
  "  ;; SplitMix64 finalizer as a pure mixer (no state update).",
  "  (func $mdk_hash_mix64 (param $x i64) (result i64)",
  "    (local $z i64)",
  "    (local.set $z (i64.add (local.get $x) (i64.const 0x9E3779B97F4A7C15)))",
  "    (local.set $z (i64.mul (i64.xor (local.get $z) (i64.shr_u (local.get $z) (i64.const 30))) (i64.const 0xBF58476D1CE4E5B9)))",
  "    (local.set $z (i64.mul (i64.xor (local.get $z) (i64.shr_u (local.get $z) (i64.const 27))) (i64.const 0x94D049BB133111EB)))",
  "    (i64.xor (local.get $z) (i64.shr_u (local.get $z) (i64.const 31))))",
  "  ;; hashInt / hashChar : mix64(value) & 0x3FFFFFFF.  #199: `n` is the FULL-WIDTH i64",
  "  ;; value (hashInt unboxes via $mdk_unbox_int; hashChar sign-extends its i31 codepoint),",
  "  ;; matching medaka_rt.c's signed `tagged>>1` over the whole 63-bit int — so an Int key",
  "  ;; outside +-2^30 (e.g. a HashMap Int) hashes correctly instead of trapping the i31 cast.",
  "  (func $mdk_hash_int (param $n i64) (result i32)",
  "    (i32.wrap_i64 (i64.and (\{callW "mdk_hash_mix64" 1} (local.get $n)) (i64.const 0x3FFFFFFF))))",
  "  (func $mdk_hash_bool (param $b i32) (result i32)",
  "    (if (result i32) (local.get $b) (then (i32.const 1)) (else (i32.const 0))))",
]

-- `hashString`, as medaka_rt.c's mdk_hash_string: the state starts as the seed XOR the
-- byte count and takes 64-bit little-endian words by h = (rotl(h, 5) XOR w) * K.  Each
-- turn of the outer loop takes one word, the bytes [$at, $at + $k): a whole word from $i
-- while one is left, then the last eight bytes, or every byte of a string under eight.
-- The last step of `$mdk_hash_mix64` is written out, so that this block needs no other.
export
hashStringRuntimeLines : List String
hashStringRuntimeLines = [
  "  ;; hashString : the UTF-8 bytes eight at a time, then the mix64 finalizer and the mask.",
  "  (func $mdk_hash_string (param $s (ref $str)) (result i32)",
  "    (local $b (ref $u8arr)) (local $n i32) (local $i i32) (local $at i32) (local $k i32)",
  "    (local $h i64) (local $w i64)",
  "    (local.set $b (struct.get $str $bytes (local.get $s)))",
  "    (local.set $n (array.len (local.get $b)))",
  "    (local.set $h (i64.xor (i64.const 0x9E3779B97F4A7C15) (i64.extend_i32_u (local.get $n))))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.ge_u (local.get $i) (local.get $n)))",
  "      (if (i32.le_u (i32.add (local.get $i) (i32.const 8)) (local.get $n))",
  "        (then (local.set $at (local.get $i)) (local.set $k (i32.const 8))",
  "          (local.set $i (i32.add (local.get $i) (i32.const 8))))",
  "        (else", "          (if (i32.ge_u (local.get $n) (i32.const 8))",
  "            (then (local.set $at (i32.sub (local.get $n) (i32.const 8))) (local.set $k (i32.const 8)))",
  "            (else (local.set $at (i32.const 0)) (local.set $k (local.get $n))))",
  "          (local.set $i (local.get $n))))",
  "      (local.set $w (i64.const 0))", "      (block $wd (loop $wl",
  "        (br_if $wd (i32.eqz (local.get $k)))",
  "        (local.set $k (i32.sub (local.get $k) (i32.const 1)))",
  "        (local.set $w (i64.or (i64.shl (local.get $w) (i64.const 8)) (i64.extend_i32_u (array.get_u $u8arr (local.get $b) (i32.add (local.get $at) (local.get $k))))))",
  "        (br $wl)))",
  "      (local.set $h (i64.mul (i64.xor (i64.rotl (local.get $h) (i64.const 5)) (local.get $w)) (i64.const 0x517CC1B727220A95)))",
  "      (br $l)))",
  "    (local.set $h (i64.add (local.get $h) (i64.const 0x9E3779B97F4A7C15)))",
  "    (local.set $h (i64.mul (i64.xor (local.get $h) (i64.shr_u (local.get $h) (i64.const 30))) (i64.const 0xBF58476D1CE4E5B9)))",
  "    (local.set $h (i64.mul (i64.xor (local.get $h) (i64.shr_u (local.get $h) (i64.const 27))) (i64.const 0x94D049BB133111EB)))",
  "    (i32.wrap_i64 (i64.and (i64.xor (local.get $h) (i64.shr_u (local.get $h) (i64.const 31))) (i64.const 0x3FFFFFFF))))"
]

-- `hashFloat`: the bits of the Float through `$mdk_hash_mix64`, cut to 30 bits
export
hashFloatRuntimeLines : WatCall -> List String
hashFloatRuntimeLines callW = [
  "  ;; hashFloat (#758): normalise -0.0 -> +0.0 and every NaN -> one qNaN bit",
  "  ;; pattern, then reinterpret bits as i64 -> mix64 -> mask [0,2^30).  Matches",
  "  ;; mdk_hash_float (native) and pHashFloat (eval), or run /= build reappears.",
  "  (func $mdk_hash_float (param $f (ref $float)) (result i32)",
  "    (local $d f64) (local $bits i64)",
  "    (local.set $d (struct.get $float 0 (local.get $f)))",
  "    (if (f64.eq (local.get $d) (f64.const 0))",
  "      (then (local.set $bits (i64.const 0)))",
  "      (else",
  "        (if (f64.ne (local.get $d) (local.get $d))",
  "          (then (local.set $bits (i64.const 0x7FF8000000000000)))",
  "          (else (local.set $bits (i64.reinterpret_f64 (local.get $d)))))))",
  "    (i32.wrap_i64 (i64.and (\{callW "mdk_hash_mix64" 1} (local.get $bits)) (i64.const 0x3FFFFFFF))))",
]

-- `randomFloat`: the top 53 bits of a draw, scaled to [0, 1) and then to [-1, 1)
export
randomFloatRuntimeLines : WatCall -> List String
randomFloatRuntimeLines callW = [
  "  ;; randomFloat : SplitMix64 -> f64 in [-1,1) (NOTE the -1 offset — see medaka_rt.c).",
  "  (func $mdk_random_float (result (ref $float))",
  "    (struct.new $float",
  "      (f64.sub",
  "        (f64.mul",
  "          (f64.mul (f64.convert_i64_u (i64.shr_u (\{callW "mdk_next_u64" 0}) (i64.const 11)))",
  "                   (f64.const 1.1102230246251565e-16))",
  "          (f64.const 2.0))",
  "        (f64.const 1.0))))",
]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "WatCall" false))))
(DTypeSig true "rngStateGlobalLines" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "rngStateGlobalLines" () (EListLit (ELit (LString "  (global $mdk_rng_state (mut i64) (i64.const 0))")) (ELit (LString "  (global $mdk_rng_seeded (mut i32) (i32.const 0))"))))
(DTypeSig true "rngRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rngRuntimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; ── W8 SplitMix64 RNG (byte-identical to medaka_rt.c) ──")) (ELit (LString "  (func $mdk_rng_ensure")) (ELit (LString "    (if (i32.eqz (global.get $mdk_rng_seeded))")) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (global.set $mdk_rng_state (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_rng_seed"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "        (global.set $mdk_rng_seeded (i32.const 1)))))")) (ELit (LString "  (func $mdk_next_u64 (result i64)")) (ELit (LString "    (local $z i64)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_rng_ensure"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "    (global.set $mdk_rng_state (i64.add (global.get $mdk_rng_state) (i64.const 0x9E3779B97F4A7C15)))")) (ELit (LString "    (local.set $z (global.get $mdk_rng_state))")) (ELit (LString "    (local.set $z (i64.mul (i64.xor (local.get $z) (i64.shr_u (local.get $z) (i64.const 30))) (i64.const 0xBF58476D1CE4E5B9)))")) (ELit (LString "    (local.set $z (i64.mul (i64.xor (local.get $z) (i64.shr_u (local.get $z) (i64.const 27))) (i64.const 0x94D049BB133111EB)))")) (ELit (LString "    (i64.xor (local.get $z) (i64.shr_u (local.get $z) (i64.const 31))))")) (ELit (LString "  ;; #179 randomInt lo hi : i64 lo/hi -> i64 in [lo,hi] (INCLUSIVE).  lo > hi -> lo.")) (ELit (LString "  ;; i64 (not i32): a range > 2^30 (e.g. randomInt 0 1000000000000000) overflows i32 —")) (ELit (LString "  ;; and a draw can exceed i31, so the result is an i64, not an i31 box.")) (ELit (LString "  ;; Byte-identical to native mdk_random_int (runtime/medaka_rt.c) and to pRandomInt")) (ELit (LString "  ;; (compiler/eval/eval.mdk): the span hi-lo+1 is read UNSIGNED, so the full Int")) (ELit (LString "  ;; range's 2^63 draws too; it is never 0 for 63-bit bounds.")) (ELit (LString "  ;; Exactly uniform: mask each draw to the smallest 2^k-1 covering span-1")) (ELit (LString "  ;; (smear the top bit down) and redraw while it is >= span.")) (ELit (LString "  (func $mdk_random_int (param $lo i64) (param $hi i64) (result i64)")) (ELit (LString "    (local $span i64) (local $mask i64) (local $v i64)")) (ELit (LString "    (if (result i64) (i64.lt_s (local.get $hi) (local.get $lo))")) (ELit (LString "      (then (local.get $lo))")) (ELit (LString "      (else")) (ELit (LString "        (local.set $span (i64.add (i64.sub (local.get $hi) (local.get $lo)) (i64.const 1)))")) (ELit (LString "        (local.set $mask (i64.sub (local.get $span) (i64.const 1)))")) (ELit (LString "        (local.set $mask (i64.or (local.get $mask) (i64.shr_u (local.get $mask) (i64.const 1))))")) (ELit (LString "        (local.set $mask (i64.or (local.get $mask) (i64.shr_u (local.get $mask) (i64.const 2))))")) (ELit (LString "        (local.set $mask (i64.or (local.get $mask) (i64.shr_u (local.get $mask) (i64.const 4))))")) (ELit (LString "        (local.set $mask (i64.or (local.get $mask) (i64.shr_u (local.get $mask) (i64.const 8))))")) (ELit (LString "        (local.set $mask (i64.or (local.get $mask) (i64.shr_u (local.get $mask) (i64.const 16))))")) (ELit (LString "        (local.set $mask (i64.or (local.get $mask) (i64.shr_u (local.get $mask) (i64.const 32))))")) (ELit (LString "        (loop $again")) (EBinOp "++" (EBinOp "++" (ELit (LString "          (local.set $v (i64.and (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_next_u64"))) (ELit (LInt 0))))) (ELit (LString ") (local.get $mask)))"))) (ELit (LString "          (br_if $again (i64.ge_u (local.get $v) (local.get $span))))")) (ELit (LString "        (i64.add (local.get $lo) (local.get $v)))))")) (ELit (LString "  (func $mdk_random_bool (result i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (i32.wrap_i64 (i64.and (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_next_u64"))) (ELit (LInt 0))))) (ELit (LString ") (i64.const 1))))"))) (ELit (LString "  ;; randomChar: the same mask-and-reject over 95 values (mask 127); mirrors")) (ELit (LString "  ;; mdk_random_char (runtime/medaka_rt.c) and pRandomChar (compiler/eval/eval.mdk).")) (ELit (LString "  (func $mdk_random_char (result i32)")) (ELit (LString "    (local $v i64)")) (ELit (LString "    (loop $again")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (local.set $v (i64.and (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_next_u64"))) (ELit (LInt 0))))) (ELit (LString ") (i64.const 127)))"))) (ELit (LString "      (br_if $again (i64.ge_u (local.get $v) (i64.const 95))))")) (ELit (LString "    (i32.add (i32.const 32) (i32.wrap_i64 (local.get $v))))"))))
(DTypeSig true "hashRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "hashRuntimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; ── W8 per-type hashers (byte-identical to medaka_rt.c) ──")) (ELit (LString "  ;; SplitMix64 finalizer as a pure mixer (no state update).")) (ELit (LString "  (func $mdk_hash_mix64 (param $x i64) (result i64)")) (ELit (LString "    (local $z i64)")) (ELit (LString "    (local.set $z (i64.add (local.get $x) (i64.const 0x9E3779B97F4A7C15)))")) (ELit (LString "    (local.set $z (i64.mul (i64.xor (local.get $z) (i64.shr_u (local.get $z) (i64.const 30))) (i64.const 0xBF58476D1CE4E5B9)))")) (ELit (LString "    (local.set $z (i64.mul (i64.xor (local.get $z) (i64.shr_u (local.get $z) (i64.const 27))) (i64.const 0x94D049BB133111EB)))")) (ELit (LString "    (i64.xor (local.get $z) (i64.shr_u (local.get $z) (i64.const 31))))")) (ELit (LString "  ;; hashInt / hashChar : mix64(value) & 0x3FFFFFFF.  #199: `n` is the FULL-WIDTH i64")) (ELit (LString "  ;; value (hashInt unboxes via $mdk_unbox_int; hashChar sign-extends its i31 codepoint),")) (ELit (LString "  ;; matching medaka_rt.c's signed `tagged>>1` over the whole 63-bit int — so an Int key")) (ELit (LString "  ;; outside +-2^30 (e.g. a HashMap Int) hashes correctly instead of trapping the i31 cast.")) (ELit (LString "  (func $mdk_hash_int (param $n i64) (result i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (i32.wrap_i64 (i64.and (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_hash_mix64"))) (ELit (LInt 1))))) (ELit (LString " (local.get $n)) (i64.const 0x3FFFFFFF))))"))) (ELit (LString "  (func $mdk_hash_bool (param $b i32) (result i32)")) (ELit (LString "    (if (result i32) (local.get $b) (then (i32.const 1)) (else (i32.const 0))))"))))
(DTypeSig true "hashStringRuntimeLines" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "hashStringRuntimeLines" () (EListLit (ELit (LString "  ;; hashString : the UTF-8 bytes eight at a time, then the mix64 finalizer and the mask.")) (ELit (LString "  (func $mdk_hash_string (param $s (ref $str)) (result i32)")) (ELit (LString "    (local $b (ref $u8arr)) (local $n i32) (local $i i32) (local $at i32) (local $k i32)")) (ELit (LString "    (local $h i64) (local $w i64)")) (ELit (LString "    (local.set $b (struct.get $str $bytes (local.get $s)))")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (local.set $h (i64.xor (i64.const 0x9E3779B97F4A7C15) (i64.extend_i32_u (local.get $n))))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_u (local.get $i) (local.get $n)))")) (ELit (LString "      (if (i32.le_u (i32.add (local.get $i) (i32.const 8)) (local.get $n))")) (ELit (LString "        (then (local.set $at (local.get $i)) (local.set $k (i32.const 8))")) (ELit (LString "          (local.set $i (i32.add (local.get $i) (i32.const 8))))")) (ELit (LString "        (else")) (ELit (LString "          (if (i32.ge_u (local.get $n) (i32.const 8))")) (ELit (LString "            (then (local.set $at (i32.sub (local.get $n) (i32.const 8))) (local.set $k (i32.const 8)))")) (ELit (LString "            (else (local.set $at (i32.const 0)) (local.set $k (local.get $n))))")) (ELit (LString "          (local.set $i (local.get $n))))")) (ELit (LString "      (local.set $w (i64.const 0))")) (ELit (LString "      (block $wd (loop $wl")) (ELit (LString "        (br_if $wd (i32.eqz (local.get $k)))")) (ELit (LString "        (local.set $k (i32.sub (local.get $k) (i32.const 1)))")) (ELit (LString "        (local.set $w (i64.or (i64.shl (local.get $w) (i64.const 8)) (i64.extend_i32_u (array.get_u $u8arr (local.get $b) (i32.add (local.get $at) (local.get $k))))))")) (ELit (LString "        (br $wl)))")) (ELit (LString "      (local.set $h (i64.mul (i64.xor (i64.rotl (local.get $h) (i64.const 5)) (local.get $w)) (i64.const 0x517CC1B727220A95)))")) (ELit (LString "      (br $l)))")) (ELit (LString "    (local.set $h (i64.add (local.get $h) (i64.const 0x9E3779B97F4A7C15)))")) (ELit (LString "    (local.set $h (i64.mul (i64.xor (local.get $h) (i64.shr_u (local.get $h) (i64.const 30))) (i64.const 0xBF58476D1CE4E5B9)))")) (ELit (LString "    (local.set $h (i64.mul (i64.xor (local.get $h) (i64.shr_u (local.get $h) (i64.const 27))) (i64.const 0x94D049BB133111EB)))")) (ELit (LString "    (i32.wrap_i64 (i64.and (i64.xor (local.get $h) (i64.shr_u (local.get $h) (i64.const 31))) (i64.const 0x3FFFFFFF))))"))))
(DTypeSig true "hashFloatRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "hashFloatRuntimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; hashFloat (#758): normalise -0.0 -> +0.0 and every NaN -> one qNaN bit")) (ELit (LString "  ;; pattern, then reinterpret bits as i64 -> mix64 -> mask [0,2^30).  Matches")) (ELit (LString "  ;; mdk_hash_float (native) and pHashFloat (eval), or run /= build reappears.")) (ELit (LString "  (func $mdk_hash_float (param $f (ref $float)) (result i32)")) (ELit (LString "    (local $d f64) (local $bits i64)")) (ELit (LString "    (local.set $d (struct.get $float 0 (local.get $f)))")) (ELit (LString "    (if (f64.eq (local.get $d) (f64.const 0))")) (ELit (LString "      (then (local.set $bits (i64.const 0)))")) (ELit (LString "      (else")) (ELit (LString "        (if (f64.ne (local.get $d) (local.get $d))")) (ELit (LString "          (then (local.set $bits (i64.const 0x7FF8000000000000)))")) (ELit (LString "          (else (local.set $bits (i64.reinterpret_f64 (local.get $d)))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (i32.wrap_i64 (i64.and (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_hash_mix64"))) (ELit (LInt 1))))) (ELit (LString " (local.get $bits)) (i64.const 0x3FFFFFFF))))")))))
(DTypeSig true "randomFloatRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "randomFloatRuntimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; randomFloat : SplitMix64 -> f64 in [-1,1) (NOTE the -1 offset — see medaka_rt.c).")) (ELit (LString "  (func $mdk_random_float (result (ref $float))")) (ELit (LString "    (struct.new $float")) (ELit (LString "      (f64.sub")) (ELit (LString "        (f64.mul")) (EBinOp "++" (EBinOp "++" (ELit (LString "          (f64.mul (f64.convert_i64_u (i64.shr_u (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_next_u64"))) (ELit (LInt 0))))) (ELit (LString ") (i64.const 11)))"))) (ELit (LString "                   (f64.const 1.1102230246251565e-16))")) (ELit (LString "          (f64.const 2.0))")) (ELit (LString "        (f64.const 1.0))))"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "WatCall" false))))
(DTypeSig true "rngStateGlobalLines" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "rngStateGlobalLines" () (EListLit (ELit (LString "  (global $mdk_rng_state (mut i64) (i64.const 0))")) (ELit (LString "  (global $mdk_rng_seeded (mut i32) (i32.const 0))"))))
(DTypeSig true "rngRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rngRuntimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; ── W8 SplitMix64 RNG (byte-identical to medaka_rt.c) ──")) (ELit (LString "  (func $mdk_rng_ensure")) (ELit (LString "    (if (i32.eqz (global.get $mdk_rng_seeded))")) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (global.set $mdk_rng_state (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_rng_seed"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "        (global.set $mdk_rng_seeded (i32.const 1)))))")) (ELit (LString "  (func $mdk_next_u64 (result i64)")) (ELit (LString "    (local $z i64)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_rng_ensure"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "    (global.set $mdk_rng_state (i64.add (global.get $mdk_rng_state) (i64.const 0x9E3779B97F4A7C15)))")) (ELit (LString "    (local.set $z (global.get $mdk_rng_state))")) (ELit (LString "    (local.set $z (i64.mul (i64.xor (local.get $z) (i64.shr_u (local.get $z) (i64.const 30))) (i64.const 0xBF58476D1CE4E5B9)))")) (ELit (LString "    (local.set $z (i64.mul (i64.xor (local.get $z) (i64.shr_u (local.get $z) (i64.const 27))) (i64.const 0x94D049BB133111EB)))")) (ELit (LString "    (i64.xor (local.get $z) (i64.shr_u (local.get $z) (i64.const 31))))")) (ELit (LString "  ;; #179 randomInt lo hi : i64 lo/hi -> i64 in [lo,hi] (INCLUSIVE).  lo > hi -> lo.")) (ELit (LString "  ;; i64 (not i32): a range > 2^30 (e.g. randomInt 0 1000000000000000) overflows i32 —")) (ELit (LString "  ;; and a draw can exceed i31, so the result is an i64, not an i31 box.")) (ELit (LString "  ;; Byte-identical to native mdk_random_int (runtime/medaka_rt.c) and to pRandomInt")) (ELit (LString "  ;; (compiler/eval/eval.mdk): the span hi-lo+1 is read UNSIGNED, so the full Int")) (ELit (LString "  ;; range's 2^63 draws too; it is never 0 for 63-bit bounds.")) (ELit (LString "  ;; Exactly uniform: mask each draw to the smallest 2^k-1 covering span-1")) (ELit (LString "  ;; (smear the top bit down) and redraw while it is >= span.")) (ELit (LString "  (func $mdk_random_int (param $lo i64) (param $hi i64) (result i64)")) (ELit (LString "    (local $span i64) (local $mask i64) (local $v i64)")) (ELit (LString "    (if (result i64) (i64.lt_s (local.get $hi) (local.get $lo))")) (ELit (LString "      (then (local.get $lo))")) (ELit (LString "      (else")) (ELit (LString "        (local.set $span (i64.add (i64.sub (local.get $hi) (local.get $lo)) (i64.const 1)))")) (ELit (LString "        (local.set $mask (i64.sub (local.get $span) (i64.const 1)))")) (ELit (LString "        (local.set $mask (i64.or (local.get $mask) (i64.shr_u (local.get $mask) (i64.const 1))))")) (ELit (LString "        (local.set $mask (i64.or (local.get $mask) (i64.shr_u (local.get $mask) (i64.const 2))))")) (ELit (LString "        (local.set $mask (i64.or (local.get $mask) (i64.shr_u (local.get $mask) (i64.const 4))))")) (ELit (LString "        (local.set $mask (i64.or (local.get $mask) (i64.shr_u (local.get $mask) (i64.const 8))))")) (ELit (LString "        (local.set $mask (i64.or (local.get $mask) (i64.shr_u (local.get $mask) (i64.const 16))))")) (ELit (LString "        (local.set $mask (i64.or (local.get $mask) (i64.shr_u (local.get $mask) (i64.const 32))))")) (ELit (LString "        (loop $again")) (EBinOp "++" (EBinOp "++" (ELit (LString "          (local.set $v (i64.and (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_next_u64"))) (ELit (LInt 0))))) (ELit (LString ") (local.get $mask)))"))) (ELit (LString "          (br_if $again (i64.ge_u (local.get $v) (local.get $span))))")) (ELit (LString "        (i64.add (local.get $lo) (local.get $v)))))")) (ELit (LString "  (func $mdk_random_bool (result i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (i32.wrap_i64 (i64.and (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_next_u64"))) (ELit (LInt 0))))) (ELit (LString ") (i64.const 1))))"))) (ELit (LString "  ;; randomChar: the same mask-and-reject over 95 values (mask 127); mirrors")) (ELit (LString "  ;; mdk_random_char (runtime/medaka_rt.c) and pRandomChar (compiler/eval/eval.mdk).")) (ELit (LString "  (func $mdk_random_char (result i32)")) (ELit (LString "    (local $v i64)")) (ELit (LString "    (loop $again")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (local.set $v (i64.and (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_next_u64"))) (ELit (LInt 0))))) (ELit (LString ") (i64.const 127)))"))) (ELit (LString "      (br_if $again (i64.ge_u (local.get $v) (i64.const 95))))")) (ELit (LString "    (i32.add (i32.const 32) (i32.wrap_i64 (local.get $v))))"))))
(DTypeSig true "hashRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "hashRuntimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; ── W8 per-type hashers (byte-identical to medaka_rt.c) ──")) (ELit (LString "  ;; SplitMix64 finalizer as a pure mixer (no state update).")) (ELit (LString "  (func $mdk_hash_mix64 (param $x i64) (result i64)")) (ELit (LString "    (local $z i64)")) (ELit (LString "    (local.set $z (i64.add (local.get $x) (i64.const 0x9E3779B97F4A7C15)))")) (ELit (LString "    (local.set $z (i64.mul (i64.xor (local.get $z) (i64.shr_u (local.get $z) (i64.const 30))) (i64.const 0xBF58476D1CE4E5B9)))")) (ELit (LString "    (local.set $z (i64.mul (i64.xor (local.get $z) (i64.shr_u (local.get $z) (i64.const 27))) (i64.const 0x94D049BB133111EB)))")) (ELit (LString "    (i64.xor (local.get $z) (i64.shr_u (local.get $z) (i64.const 31))))")) (ELit (LString "  ;; hashInt / hashChar : mix64(value) & 0x3FFFFFFF.  #199: `n` is the FULL-WIDTH i64")) (ELit (LString "  ;; value (hashInt unboxes via $mdk_unbox_int; hashChar sign-extends its i31 codepoint),")) (ELit (LString "  ;; matching medaka_rt.c's signed `tagged>>1` over the whole 63-bit int — so an Int key")) (ELit (LString "  ;; outside +-2^30 (e.g. a HashMap Int) hashes correctly instead of trapping the i31 cast.")) (ELit (LString "  (func $mdk_hash_int (param $n i64) (result i32)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (i32.wrap_i64 (i64.and (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_hash_mix64"))) (ELit (LInt 1))))) (ELit (LString " (local.get $n)) (i64.const 0x3FFFFFFF))))"))) (ELit (LString "  (func $mdk_hash_bool (param $b i32) (result i32)")) (ELit (LString "    (if (result i32) (local.get $b) (then (i32.const 1)) (else (i32.const 0))))"))))
(DTypeSig true "hashStringRuntimeLines" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "hashStringRuntimeLines" () (EListLit (ELit (LString "  ;; hashString : the UTF-8 bytes eight at a time, then the mix64 finalizer and the mask.")) (ELit (LString "  (func $mdk_hash_string (param $s (ref $str)) (result i32)")) (ELit (LString "    (local $b (ref $u8arr)) (local $n i32) (local $i i32) (local $at i32) (local $k i32)")) (ELit (LString "    (local $h i64) (local $w i64)")) (ELit (LString "    (local.set $b (struct.get $str $bytes (local.get $s)))")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (local.set $h (i64.xor (i64.const 0x9E3779B97F4A7C15) (i64.extend_i32_u (local.get $n))))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_u (local.get $i) (local.get $n)))")) (ELit (LString "      (if (i32.le_u (i32.add (local.get $i) (i32.const 8)) (local.get $n))")) (ELit (LString "        (then (local.set $at (local.get $i)) (local.set $k (i32.const 8))")) (ELit (LString "          (local.set $i (i32.add (local.get $i) (i32.const 8))))")) (ELit (LString "        (else")) (ELit (LString "          (if (i32.ge_u (local.get $n) (i32.const 8))")) (ELit (LString "            (then (local.set $at (i32.sub (local.get $n) (i32.const 8))) (local.set $k (i32.const 8)))")) (ELit (LString "            (else (local.set $at (i32.const 0)) (local.set $k (local.get $n))))")) (ELit (LString "          (local.set $i (local.get $n))))")) (ELit (LString "      (local.set $w (i64.const 0))")) (ELit (LString "      (block $wd (loop $wl")) (ELit (LString "        (br_if $wd (i32.eqz (local.get $k)))")) (ELit (LString "        (local.set $k (i32.sub (local.get $k) (i32.const 1)))")) (ELit (LString "        (local.set $w (i64.or (i64.shl (local.get $w) (i64.const 8)) (i64.extend_i32_u (array.get_u $u8arr (local.get $b) (i32.add (local.get $at) (local.get $k))))))")) (ELit (LString "        (br $wl)))")) (ELit (LString "      (local.set $h (i64.mul (i64.xor (i64.rotl (local.get $h) (i64.const 5)) (local.get $w)) (i64.const 0x517CC1B727220A95)))")) (ELit (LString "      (br $l)))")) (ELit (LString "    (local.set $h (i64.add (local.get $h) (i64.const 0x9E3779B97F4A7C15)))")) (ELit (LString "    (local.set $h (i64.mul (i64.xor (local.get $h) (i64.shr_u (local.get $h) (i64.const 30))) (i64.const 0xBF58476D1CE4E5B9)))")) (ELit (LString "    (local.set $h (i64.mul (i64.xor (local.get $h) (i64.shr_u (local.get $h) (i64.const 27))) (i64.const 0x94D049BB133111EB)))")) (ELit (LString "    (i32.wrap_i64 (i64.and (i64.xor (local.get $h) (i64.shr_u (local.get $h) (i64.const 31))) (i64.const 0x3FFFFFFF))))"))))
(DTypeSig true "hashFloatRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "hashFloatRuntimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; hashFloat (#758): normalise -0.0 -> +0.0 and every NaN -> one qNaN bit")) (ELit (LString "  ;; pattern, then reinterpret bits as i64 -> mix64 -> mask [0,2^30).  Matches")) (ELit (LString "  ;; mdk_hash_float (native) and pHashFloat (eval), or run /= build reappears.")) (ELit (LString "  (func $mdk_hash_float (param $f (ref $float)) (result i32)")) (ELit (LString "    (local $d f64) (local $bits i64)")) (ELit (LString "    (local.set $d (struct.get $float 0 (local.get $f)))")) (ELit (LString "    (if (f64.eq (local.get $d) (f64.const 0))")) (ELit (LString "      (then (local.set $bits (i64.const 0)))")) (ELit (LString "      (else")) (ELit (LString "        (if (f64.ne (local.get $d) (local.get $d))")) (ELit (LString "          (then (local.set $bits (i64.const 0x7FF8000000000000)))")) (ELit (LString "          (else (local.set $bits (i64.reinterpret_f64 (local.get $d)))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (i32.wrap_i64 (i64.and (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_hash_mix64"))) (ELit (LInt 1))))) (ELit (LString " (local.get $bits)) (i64.const 0x3FFFFFFF))))")))))
(DTypeSig true "randomFloatRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "randomFloatRuntimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; randomFloat : SplitMix64 -> f64 in [-1,1) (NOTE the -1 offset — see medaka_rt.c).")) (ELit (LString "  (func $mdk_random_float (result (ref $float))")) (ELit (LString "    (struct.new $float")) (ELit (LString "      (f64.sub")) (ELit (LString "        (f64.mul")) (EBinOp "++" (EBinOp "++" (ELit (LString "          (f64.mul (f64.convert_i64_u (i64.shr_u (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_next_u64"))) (ELit (LInt 0))))) (ELit (LString ") (i64.const 11)))"))) (ELit (LString "                   (f64.const 1.1102230246251565e-16))")) (ELit (LString "          (f64.const 2.0))")) (ELit (LString "        (f64.const 1.0))))"))))
