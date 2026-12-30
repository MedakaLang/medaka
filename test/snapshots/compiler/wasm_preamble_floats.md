# META
source_lines=163
stages=DESUGAR,MARK
# SOURCE
-- Floats: conversions, the remainder, and text to and from the host's formatter.

import backend.wasm_preamble_text.{WatCall}

export
floatStrLines : WatCall -> List String
floatStrLines callW = [
  "  ;; stringToFloat : $str -> Option Float (ref eq).",
  "  (func $mdk_string_to_float (param $s (ref $str)) (result (ref eq))",
  "    (local $b (ref $u8arr)) (local $i i32) (local $n i32) (local $d f64)",
  "    (\{callW "mdk_path_reset" 0})",
  "    (local.set $b (struct.get $str $bytes (local.get $s)))",
  "    (local.set $n (array.len (local.get $b)))",
  "    (local.set $i (i32.const 0))",
  "    (block $done (loop $loop",
  "      (br_if $done (i32.ge_s (local.get $i) (local.get $n)))",
  "      (\{callW "mdk_path_push" 1} (array.get_u $u8arr (local.get $b) (local.get $i)))",
  "      (local.set $i (i32.add (local.get $i) (i32.const 1)))",
  "      (br $loop)))",
  "    (local.set $d (\{callW "mdk_str_to_float" 0}))",
  "    ;; #370: the host latched an ok flag during that call; ask it, rather than",
  "    ;; testing $d for NaN — strtod(\"nan\") legitimately yields Some(NaN), and",
  "    ;; strtod(\"\")/strtod(\"1.5 \") legitimately FAIL with a non-NaN value.",
  "    (if (result (ref eq)) (i32.eqz (\{callW "mdk_str_to_float_ok" 0}))",
  "      (then (ref.i31 (i32.const 1)))",
  "      (else (struct.new $C_Some (i32.const 0) (struct.new $float (local.get $d)))))",
  "  )",
]

-- `floatToFixed`: the host formats the Float into a buffer of its own (the digit count
-- first, the Float second, the byte length back), and its bytes are copied into a new
-- `$str`.
export
floatFixedLines : WatCall -> List String
floatFixedLines callW = [
  "  ;; floatToFixed : the host formats exactly (ties to even) into a cache; copy the bytes.",
  "  (func $mdk_float_to_fixed (param $k i32) (param $d f64) (result (ref $str))",
  "    (local $n i32) (local $i i32) (local $buf (ref $u8arr))",
  "    (local.set $n (\{callW "mdk_float_fixed" 2} (local.get $k) (local.get $d)))",
  "    (local.set $buf (array.new $u8arr (i32.const 0) (local.get $n)))",
  "    (local.set $i (i32.const 0))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))",
  "      (array.set $u8arr (local.get $buf) (local.get $i) (\{callW "mdk_float_fixed_byte" 1} (local.get $i)))",
  "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))",
  "    (struct.new $str (local.get $n) (local.get $buf)))",
]

-- `floatToSignificant`: as `floatToFixed`, with the digits C's `%.*g` writes
export
floatSigLines : WatCall -> List String
floatSigLines callW = [
  "  ;; floatToSignificant : the host formats exactly (ties to even) into a cache; copy the bytes.",
  "  (func $mdk_float_to_significant (param $k i32) (param $d f64) (result (ref $str))",
  "    (local $n i32) (local $i i32) (local $buf (ref $u8arr))",
  "    (local.set $n (\{callW "mdk_float_sig" 2} (local.get $k) (local.get $d)))",
  "    (local.set $buf (array.new $u8arr (i32.const 0) (local.get $n)))",
  "    (local.set $i (i32.const 0))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))",
  "      (array.set $u8arr (local.get $buf) (local.get $i) (\{callW "mdk_float_sig_byte" 1} (local.get $i)))",
  "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))",
  "    (struct.new $str (local.get $n) (local.get $buf)))",
]

-- `$mdk_float_rem`, C's fmod, for a `%` of two Floats and for `$mdk_value_mod`.
-- `a - b * trunc (a / b)` is not it: the division rounds, so 1e300 % 7 would be 0.  This
-- is libm's reduction: y = |b| is scaled up to the largest y * 2^k that x = |a| reaches,
-- then halved back down to y, subtracted wherever it fits.  Each subtraction is exact
-- (t <= x < 2t) and so is each halving, so the remainder is.  A zero [b], an infinite [a]
-- and a NaN give NaN; an infinite [b] gives [a].
export
floatRemRuntimeLines : List String
floatRemRuntimeLines = [
  "  (func $mdk_float_rem (param $a f64) (param $b f64) (result f64)",
  "    (local $x f64) (local $y f64) (local $t f64)",
  "    (local.set $y (f64.abs (local.get $b)))", "    (if (result f64)",
  "      (i32.or (i32.or",
  "        (f64.ne (f64.sub (local.get $a) (local.get $a)) (f64.const 0))",
  "        (f64.ne (local.get $b) (local.get $b)))",
  "        (f64.eq (local.get $y) (f64.const 0)))",
  "      ;; #672: the NaN result must carry the HOST's NaN SIGN, not WAT `nan`.  WAT",
  "      ;; `(f64.const nan)` is the FIXED canonical +NaN (0x7FF8..), but eval",
  "      ;; (`floatRem`=fmod) and native (`mdk_float_rem`=fmod) yield the host's NaN",
  "      ;; -- -NaN (0xFFF8..) on x86 -- and under the sign-dependent totalOrder (N6)",
  "      ;; a +NaN sorts/compares/hashes OPPOSITELY, so a fixed +NaN here made every",
  "      ;; `%`-NaN (e.g. `x % 0.0`) disagree with the other two engines on x86.",
  "      ;; `f64.div 0/0` is computed at RUNTIME by V8 (same as the `/` path), so it",
  "      ;; yields whatever NaN this box's hardware does -- matching eval/native and",
  "      ;; the wasm `f64.div` NaN on every platform (#509-safe: host-following, not",
  "      ;; a baked sign).",
  "      (then (f64.div (f64.const 0) (f64.const 0)))", "      (else",
  "        (local.set $x (f64.abs (local.get $a)))",
  "        (local.set $t (local.get $y))", "        (block $up (loop $ul",
  "          (br_if $up (f64.gt (f64.add (local.get $t) (local.get $t)) (local.get $x)))",
  "          (local.set $t (f64.add (local.get $t) (local.get $t)))",
  "          (br $ul)))", "        (block $dn (loop $dl",
  "          (if (f64.ge (local.get $x) (local.get $t))",
  "            (then (local.set $x (f64.sub (local.get $x) (local.get $t)))))",
  "          (br_if $dn (f64.eq (local.get $t) (local.get $y)))",
  "          (local.set $t (f64.mul (local.get $t) (f64.const 0.5)))",
  "          (br $dl)))",
  "        (f64.copysign (local.get $x) (local.get $a)))))"
]

export
floatRuntimeLines : WatCall -> List String
floatRuntimeLines callW = [
  "  ;; -- W8b Float runtime (byte-identical to medaka_rt.c) --",
  "  ;; intToFloat : i64 (full-width unboxed Int) -> boxed (struct $float).  #199: reads",
  "  ;; the arg through the $mdk_unbox_int seam so Ints outside +-2^30 no longer trap the",
  "  ;; i31 cast (e.g. intToFloat 4503599627370497).",
  "  (func $mdk_int_to_float (param $n i64) (result (ref $float))",
  "    (struct.new $float (f64.convert_i64_s (local.get $n))))",
  "  ;; floatToInt : boxed $float -> i64 (truncate toward zero).  #199: the i64 result",
  "  ;; reboxes via $mdk_box_int so a large truncation (|x| > 2^30, up to 2^53) no longer",
  "  ;; overflows i32 (`float unrepresentable in integer range`) nor traps ref.i31.",
  "  ;; #346/#372 (S0): SATURATES — NaN -> 0, +inf/over -> intMaxBound, -inf/under ->",
  "  ;; intMinBound.  The old bare i64.trunc_f64_s TRAPPED on NaN/inf/out-of-range (an",
  "  ;; uncoded engine trap: `float unrepresentable in integer range`, exit 1, no E-code),",
  "  ;; where native's fptosi was silent poison — so the three engines disagreed on exactly",
  "  ;; the inputs N7 says must be pinned.  trunc_sat alone is NOT enough: it saturates to",
  "  ;; *i64* bounds (+-2^63), which are OUTSIDE Medaka's 63-bit Int domain, and $mdk_box_int",
  "  ;; would renormalize that to -1/0 rather than the bound.  So clamp to the Int bounds",
  "  ;; ([-2^62, 2^62-1]) BEFORE returning to the box seam.  Matches llvm_emit's arm.",
  "  (func $mdk_float_to_int (param $f (ref $float)) (result i64)",
  "    (local $r i64)",
  "    (local.set $r (i64.trunc_sat_f64_s (struct.get $float 0 (local.get $f))))",
  "    (if (result i64) (i64.gt_s (local.get $r) (i64.const 4611686018427387903))",
  "      (then (i64.const 4611686018427387903))",
  "      (else (if (result i64) (i64.lt_s (local.get $r) (i64.const -4611686018427387904))",
  "        (then (i64.const -4611686018427387904))",
  "        (else (local.get $r))))))",
  "  ;; #101 round : C round() — round to nearest, HALVES AWAY FROM ZERO (NOT f64.nearest,",
  "  ;; which is round-half-to-even).  Branch-based so there is NO intermediate `x+0.5`:",
  "  ;; the naive `floor(abs(x)+0.5)` double-rounds — `x+0.5` itself rounds (IEEE) before",
  "  ;; the floor, so round(0.49999999999999994)->1 (should be 0) and every odd-integer",
  "  ;; double in [2^52,2^53) (an exact `x+0.5` tie -> half-to-even picks x+1) came back",
  "  ;; off-by-one.  Here we floor/ceil FIRST, then compare the exact fractional distance",
  "  ;; to 0.5.  Byte-identical to native mdk_round (== C round(), medaka_rt.c) for all",
  "  ;; finite inputs (an already-integral x has fraction 0 < 0.5 -> returned unchanged).",
  "  (func $mdk_round (param $x f64) (result f64)",
  "    (local $t f64)",
  "    (if (result f64) (f64.ge (local.get $x) (f64.const 0.0))",
  "      (then (local.set $t (f64.floor (local.get $x)))",
  "        (if (result f64) (f64.ge (f64.sub (local.get $x) (local.get $t)) (f64.const 0.5))",
  "          (then (f64.add (local.get $t) (f64.const 1.0))) (else (local.get $t))))",
  "      (else (local.set $t (f64.ceil (local.get $x)))",
  "        (if (result f64) (f64.ge (f64.sub (local.get $t) (local.get $x)) (f64.const 0.5))",
  "          (then (f64.sub (local.get $t) (f64.const 1.0))) (else (local.get $t))))))",
  "  ;; floatToString : the host formats (shortest-round-trip since #57, + .0 rule)",
  "  ;; into a cache; copy the bytes into a fresh $str.  cp_count == byte_len (ASCII).",
  "  (func $mdk_float_to_str (param $d f64) (result (ref $str))",
  "    (local $n i32) (local $i i32) (local $buf (ref $u8arr))",
  "    (local.set $n (\{callW "mdk_float_fmt" 1} (local.get $d)))",
  "    (local.set $buf (array.new $u8arr (i32.const 0) (local.get $n)))",
  "    (local.set $i (i32.const 0))",
  "    (block $d (loop $l",
  "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))",
  "      (array.set $u8arr (local.get $buf) (local.get $i) (\{callW "mdk_float_fmt_byte" 1} (local.get $i)))",
  "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))",
  "    (struct.new $str (local.get $n) (local.get $buf)))",
]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "WatCall" false))))
(DTypeSig true "floatStrLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "floatStrLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; stringToFloat : $str -> Option Float (ref eq).")) (ELit (LString "  (func $mdk_string_to_float (param $s (ref $str)) (result (ref eq))")) (ELit (LString "    (local $b (ref $u8arr)) (local $i i32) (local $n i32) (local $d f64)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_path_reset"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "    (local.set $b (struct.get $str $bytes (local.get $s)))")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $done (loop $loop")) (ELit (LString "      (br_if $done (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_path_push"))) (ELit (LInt 1))))) (ELit (LString " (array.get_u $u8arr (local.get $b) (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1)))")) (ELit (LString "      (br $loop)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $d (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_str_to_float"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "    ;; #370: the host latched an ok flag during that call; ask it, rather than")) (ELit (LString "    ;; testing $d for NaN — strtod(\"nan\") legitimately yields Some(NaN), and")) (ELit (LString "    ;; strtod(\"\")/strtod(\"1.5 \") legitimately FAIL with a non-NaN value.")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (i32.eqz (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_str_to_float_ok"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "      (then (ref.i31 (i32.const 1)))")) (ELit (LString "      (else (struct.new $C_Some (i32.const 0) (struct.new $float (local.get $d)))))")) (ELit (LString "  )"))))
(DTypeSig true "floatFixedLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "floatFixedLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; floatToFixed : the host formats exactly (ties to even) into a cache; copy the bytes.")) (ELit (LString "  (func $mdk_float_to_fixed (param $k i32) (param $d f64) (result (ref $str))")) (ELit (LString "    (local $n i32) (local $i i32) (local $buf (ref $u8arr))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $n (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_float_fixed"))) (ELit (LInt 2))))) (ELit (LString " (local.get $k) (local.get $d)))"))) (ELit (LString "    (local.set $buf (array.new $u8arr (i32.const 0) (local.get $n)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (array.set $u8arr (local.get $buf) (local.get $i) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_float_fixed_byte"))) (ELit (LInt 1))))) (ELit (LString " (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    (struct.new $str (local.get $n) (local.get $buf)))"))))
(DTypeSig true "floatSigLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "floatSigLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; floatToSignificant : the host formats exactly (ties to even) into a cache; copy the bytes.")) (ELit (LString "  (func $mdk_float_to_significant (param $k i32) (param $d f64) (result (ref $str))")) (ELit (LString "    (local $n i32) (local $i i32) (local $buf (ref $u8arr))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $n (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_float_sig"))) (ELit (LInt 2))))) (ELit (LString " (local.get $k) (local.get $d)))"))) (ELit (LString "    (local.set $buf (array.new $u8arr (i32.const 0) (local.get $n)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (array.set $u8arr (local.get $buf) (local.get $i) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_float_sig_byte"))) (ELit (LInt 1))))) (ELit (LString " (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    (struct.new $str (local.get $n) (local.get $buf)))"))))
(DTypeSig true "floatRemRuntimeLines" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "floatRemRuntimeLines" () (EListLit (ELit (LString "  (func $mdk_float_rem (param $a f64) (param $b f64) (result f64)")) (ELit (LString "    (local $x f64) (local $y f64) (local $t f64)")) (ELit (LString "    (local.set $y (f64.abs (local.get $b)))")) (ELit (LString "    (if (result f64)")) (ELit (LString "      (i32.or (i32.or")) (ELit (LString "        (f64.ne (f64.sub (local.get $a) (local.get $a)) (f64.const 0))")) (ELit (LString "        (f64.ne (local.get $b) (local.get $b)))")) (ELit (LString "        (f64.eq (local.get $y) (f64.const 0)))")) (ELit (LString "      ;; #672: the NaN result must carry the HOST's NaN SIGN, not WAT `nan`.  WAT")) (ELit (LString "      ;; `(f64.const nan)` is the FIXED canonical +NaN (0x7FF8..), but eval")) (ELit (LString "      ;; (`floatRem`=fmod) and native (`mdk_float_rem`=fmod) yield the host's NaN")) (ELit (LString "      ;; -- -NaN (0xFFF8..) on x86 -- and under the sign-dependent totalOrder (N6)")) (ELit (LString "      ;; a +NaN sorts/compares/hashes OPPOSITELY, so a fixed +NaN here made every")) (ELit (LString "      ;; `%`-NaN (e.g. `x % 0.0`) disagree with the other two engines on x86.")) (ELit (LString "      ;; `f64.div 0/0` is computed at RUNTIME by V8 (same as the `/` path), so it")) (ELit (LString "      ;; yields whatever NaN this box's hardware does -- matching eval/native and")) (ELit (LString "      ;; the wasm `f64.div` NaN on every platform (#509-safe: host-following, not")) (ELit (LString "      ;; a baked sign).")) (ELit (LString "      (then (f64.div (f64.const 0) (f64.const 0)))")) (ELit (LString "      (else")) (ELit (LString "        (local.set $x (f64.abs (local.get $a)))")) (ELit (LString "        (local.set $t (local.get $y))")) (ELit (LString "        (block $up (loop $ul")) (ELit (LString "          (br_if $up (f64.gt (f64.add (local.get $t) (local.get $t)) (local.get $x)))")) (ELit (LString "          (local.set $t (f64.add (local.get $t) (local.get $t)))")) (ELit (LString "          (br $ul)))")) (ELit (LString "        (block $dn (loop $dl")) (ELit (LString "          (if (f64.ge (local.get $x) (local.get $t))")) (ELit (LString "            (then (local.set $x (f64.sub (local.get $x) (local.get $t)))))")) (ELit (LString "          (br_if $dn (f64.eq (local.get $t) (local.get $y)))")) (ELit (LString "          (local.set $t (f64.mul (local.get $t) (f64.const 0.5)))")) (ELit (LString "          (br $dl)))")) (ELit (LString "        (f64.copysign (local.get $x) (local.get $a)))))"))))
(DTypeSig true "floatRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "floatRuntimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; -- W8b Float runtime (byte-identical to medaka_rt.c) --")) (ELit (LString "  ;; intToFloat : i64 (full-width unboxed Int) -> boxed (struct $float).  #199: reads")) (ELit (LString "  ;; the arg through the $mdk_unbox_int seam so Ints outside +-2^30 no longer trap the")) (ELit (LString "  ;; i31 cast (e.g. intToFloat 4503599627370497).")) (ELit (LString "  (func $mdk_int_to_float (param $n i64) (result (ref $float))")) (ELit (LString "    (struct.new $float (f64.convert_i64_s (local.get $n))))")) (ELit (LString "  ;; floatToInt : boxed $float -> i64 (truncate toward zero).  #199: the i64 result")) (ELit (LString "  ;; reboxes via $mdk_box_int so a large truncation (|x| > 2^30, up to 2^53) no longer")) (ELit (LString "  ;; overflows i32 (`float unrepresentable in integer range`) nor traps ref.i31.")) (ELit (LString "  ;; #346/#372 (S0): SATURATES — NaN -> 0, +inf/over -> intMaxBound, -inf/under ->")) (ELit (LString "  ;; intMinBound.  The old bare i64.trunc_f64_s TRAPPED on NaN/inf/out-of-range (an")) (ELit (LString "  ;; uncoded engine trap: `float unrepresentable in integer range`, exit 1, no E-code),")) (ELit (LString "  ;; where native's fptosi was silent poison — so the three engines disagreed on exactly")) (ELit (LString "  ;; the inputs N7 says must be pinned.  trunc_sat alone is NOT enough: it saturates to")) (ELit (LString "  ;; *i64* bounds (+-2^63), which are OUTSIDE Medaka's 63-bit Int domain, and $mdk_box_int")) (ELit (LString "  ;; would renormalize that to -1/0 rather than the bound.  So clamp to the Int bounds")) (ELit (LString "  ;; ([-2^62, 2^62-1]) BEFORE returning to the box seam.  Matches llvm_emit's arm.")) (ELit (LString "  (func $mdk_float_to_int (param $f (ref $float)) (result i64)")) (ELit (LString "    (local $r i64)")) (ELit (LString "    (local.set $r (i64.trunc_sat_f64_s (struct.get $float 0 (local.get $f))))")) (ELit (LString "    (if (result i64) (i64.gt_s (local.get $r) (i64.const 4611686018427387903))")) (ELit (LString "      (then (i64.const 4611686018427387903))")) (ELit (LString "      (else (if (result i64) (i64.lt_s (local.get $r) (i64.const -4611686018427387904))")) (ELit (LString "        (then (i64.const -4611686018427387904))")) (ELit (LString "        (else (local.get $r))))))")) (ELit (LString "  ;; #101 round : C round() — round to nearest, HALVES AWAY FROM ZERO (NOT f64.nearest,")) (ELit (LString "  ;; which is round-half-to-even).  Branch-based so there is NO intermediate `x+0.5`:")) (ELit (LString "  ;; the naive `floor(abs(x)+0.5)` double-rounds — `x+0.5` itself rounds (IEEE) before")) (ELit (LString "  ;; the floor, so round(0.49999999999999994)->1 (should be 0) and every odd-integer")) (ELit (LString "  ;; double in [2^52,2^53) (an exact `x+0.5` tie -> half-to-even picks x+1) came back")) (ELit (LString "  ;; off-by-one.  Here we floor/ceil FIRST, then compare the exact fractional distance")) (ELit (LString "  ;; to 0.5.  Byte-identical to native mdk_round (== C round(), medaka_rt.c) for all")) (ELit (LString "  ;; finite inputs (an already-integral x has fraction 0 < 0.5 -> returned unchanged).")) (ELit (LString "  (func $mdk_round (param $x f64) (result f64)")) (ELit (LString "    (local $t f64)")) (ELit (LString "    (if (result f64) (f64.ge (local.get $x) (f64.const 0.0))")) (ELit (LString "      (then (local.set $t (f64.floor (local.get $x)))")) (ELit (LString "        (if (result f64) (f64.ge (f64.sub (local.get $x) (local.get $t)) (f64.const 0.5))")) (ELit (LString "          (then (f64.add (local.get $t) (f64.const 1.0))) (else (local.get $t))))")) (ELit (LString "      (else (local.set $t (f64.ceil (local.get $x)))")) (ELit (LString "        (if (result f64) (f64.ge (f64.sub (local.get $t) (local.get $x)) (f64.const 0.5))")) (ELit (LString "          (then (f64.sub (local.get $t) (f64.const 1.0))) (else (local.get $t))))))")) (ELit (LString "  ;; floatToString : the host formats (shortest-round-trip since #57, + .0 rule)")) (ELit (LString "  ;; into a cache; copy the bytes into a fresh $str.  cp_count == byte_len (ASCII).")) (ELit (LString "  (func $mdk_float_to_str (param $d f64) (result (ref $str))")) (ELit (LString "    (local $n i32) (local $i i32) (local $buf (ref $u8arr))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $n (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_float_fmt"))) (ELit (LInt 1))))) (ELit (LString " (local.get $d)))"))) (ELit (LString "    (local.set $buf (array.new $u8arr (i32.const 0) (local.get $n)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (array.set $u8arr (local.get $buf) (local.get $i) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_float_fmt_byte"))) (ELit (LInt 1))))) (ELit (LString " (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    (struct.new $str (local.get $n) (local.get $buf)))"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "WatCall" false))))
(DTypeSig true "floatStrLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "floatStrLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; stringToFloat : $str -> Option Float (ref eq).")) (ELit (LString "  (func $mdk_string_to_float (param $s (ref $str)) (result (ref eq))")) (ELit (LString "    (local $b (ref $u8arr)) (local $i i32) (local $n i32) (local $d f64)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_path_reset"))) (ELit (LInt 0))))) (ELit (LString ")"))) (ELit (LString "    (local.set $b (struct.get $str $bytes (local.get $s)))")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $done (loop $loop")) (ELit (LString "      (br_if $done (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_path_push"))) (ELit (LInt 1))))) (ELit (LString " (array.get_u $u8arr (local.get $b) (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1)))")) (ELit (LString "      (br $loop)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $d (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_str_to_float"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "    ;; #370: the host latched an ok flag during that call; ask it, rather than")) (ELit (LString "    ;; testing $d for NaN — strtod(\"nan\") legitimately yields Some(NaN), and")) (ELit (LString "    ;; strtod(\"\")/strtod(\"1.5 \") legitimately FAIL with a non-NaN value.")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (result (ref eq)) (i32.eqz (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_str_to_float_ok"))) (ELit (LInt 0))))) (ELit (LString "))"))) (ELit (LString "      (then (ref.i31 (i32.const 1)))")) (ELit (LString "      (else (struct.new $C_Some (i32.const 0) (struct.new $float (local.get $d)))))")) (ELit (LString "  )"))))
(DTypeSig true "floatFixedLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "floatFixedLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; floatToFixed : the host formats exactly (ties to even) into a cache; copy the bytes.")) (ELit (LString "  (func $mdk_float_to_fixed (param $k i32) (param $d f64) (result (ref $str))")) (ELit (LString "    (local $n i32) (local $i i32) (local $buf (ref $u8arr))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $n (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_float_fixed"))) (ELit (LInt 2))))) (ELit (LString " (local.get $k) (local.get $d)))"))) (ELit (LString "    (local.set $buf (array.new $u8arr (i32.const 0) (local.get $n)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (array.set $u8arr (local.get $buf) (local.get $i) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_float_fixed_byte"))) (ELit (LInt 1))))) (ELit (LString " (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    (struct.new $str (local.get $n) (local.get $buf)))"))))
(DTypeSig true "floatSigLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "floatSigLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; floatToSignificant : the host formats exactly (ties to even) into a cache; copy the bytes.")) (ELit (LString "  (func $mdk_float_to_significant (param $k i32) (param $d f64) (result (ref $str))")) (ELit (LString "    (local $n i32) (local $i i32) (local $buf (ref $u8arr))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $n (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_float_sig"))) (ELit (LInt 2))))) (ELit (LString " (local.get $k) (local.get $d)))"))) (ELit (LString "    (local.set $buf (array.new $u8arr (i32.const 0) (local.get $n)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (array.set $u8arr (local.get $buf) (local.get $i) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_float_sig_byte"))) (ELit (LInt 1))))) (ELit (LString " (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    (struct.new $str (local.get $n) (local.get $buf)))"))))
(DTypeSig true "floatRemRuntimeLines" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "floatRemRuntimeLines" () (EListLit (ELit (LString "  (func $mdk_float_rem (param $a f64) (param $b f64) (result f64)")) (ELit (LString "    (local $x f64) (local $y f64) (local $t f64)")) (ELit (LString "    (local.set $y (f64.abs (local.get $b)))")) (ELit (LString "    (if (result f64)")) (ELit (LString "      (i32.or (i32.or")) (ELit (LString "        (f64.ne (f64.sub (local.get $a) (local.get $a)) (f64.const 0))")) (ELit (LString "        (f64.ne (local.get $b) (local.get $b)))")) (ELit (LString "        (f64.eq (local.get $y) (f64.const 0)))")) (ELit (LString "      ;; #672: the NaN result must carry the HOST's NaN SIGN, not WAT `nan`.  WAT")) (ELit (LString "      ;; `(f64.const nan)` is the FIXED canonical +NaN (0x7FF8..), but eval")) (ELit (LString "      ;; (`floatRem`=fmod) and native (`mdk_float_rem`=fmod) yield the host's NaN")) (ELit (LString "      ;; -- -NaN (0xFFF8..) on x86 -- and under the sign-dependent totalOrder (N6)")) (ELit (LString "      ;; a +NaN sorts/compares/hashes OPPOSITELY, so a fixed +NaN here made every")) (ELit (LString "      ;; `%`-NaN (e.g. `x % 0.0`) disagree with the other two engines on x86.")) (ELit (LString "      ;; `f64.div 0/0` is computed at RUNTIME by V8 (same as the `/` path), so it")) (ELit (LString "      ;; yields whatever NaN this box's hardware does -- matching eval/native and")) (ELit (LString "      ;; the wasm `f64.div` NaN on every platform (#509-safe: host-following, not")) (ELit (LString "      ;; a baked sign).")) (ELit (LString "      (then (f64.div (f64.const 0) (f64.const 0)))")) (ELit (LString "      (else")) (ELit (LString "        (local.set $x (f64.abs (local.get $a)))")) (ELit (LString "        (local.set $t (local.get $y))")) (ELit (LString "        (block $up (loop $ul")) (ELit (LString "          (br_if $up (f64.gt (f64.add (local.get $t) (local.get $t)) (local.get $x)))")) (ELit (LString "          (local.set $t (f64.add (local.get $t) (local.get $t)))")) (ELit (LString "          (br $ul)))")) (ELit (LString "        (block $dn (loop $dl")) (ELit (LString "          (if (f64.ge (local.get $x) (local.get $t))")) (ELit (LString "            (then (local.set $x (f64.sub (local.get $x) (local.get $t)))))")) (ELit (LString "          (br_if $dn (f64.eq (local.get $t) (local.get $y)))")) (ELit (LString "          (local.set $t (f64.mul (local.get $t) (f64.const 0.5)))")) (ELit (LString "          (br $dl)))")) (ELit (LString "        (f64.copysign (local.get $x) (local.get $a)))))"))))
(DTypeSig true "floatRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "floatRuntimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; -- W8b Float runtime (byte-identical to medaka_rt.c) --")) (ELit (LString "  ;; intToFloat : i64 (full-width unboxed Int) -> boxed (struct $float).  #199: reads")) (ELit (LString "  ;; the arg through the $mdk_unbox_int seam so Ints outside +-2^30 no longer trap the")) (ELit (LString "  ;; i31 cast (e.g. intToFloat 4503599627370497).")) (ELit (LString "  (func $mdk_int_to_float (param $n i64) (result (ref $float))")) (ELit (LString "    (struct.new $float (f64.convert_i64_s (local.get $n))))")) (ELit (LString "  ;; floatToInt : boxed $float -> i64 (truncate toward zero).  #199: the i64 result")) (ELit (LString "  ;; reboxes via $mdk_box_int so a large truncation (|x| > 2^30, up to 2^53) no longer")) (ELit (LString "  ;; overflows i32 (`float unrepresentable in integer range`) nor traps ref.i31.")) (ELit (LString "  ;; #346/#372 (S0): SATURATES — NaN -> 0, +inf/over -> intMaxBound, -inf/under ->")) (ELit (LString "  ;; intMinBound.  The old bare i64.trunc_f64_s TRAPPED on NaN/inf/out-of-range (an")) (ELit (LString "  ;; uncoded engine trap: `float unrepresentable in integer range`, exit 1, no E-code),")) (ELit (LString "  ;; where native's fptosi was silent poison — so the three engines disagreed on exactly")) (ELit (LString "  ;; the inputs N7 says must be pinned.  trunc_sat alone is NOT enough: it saturates to")) (ELit (LString "  ;; *i64* bounds (+-2^63), which are OUTSIDE Medaka's 63-bit Int domain, and $mdk_box_int")) (ELit (LString "  ;; would renormalize that to -1/0 rather than the bound.  So clamp to the Int bounds")) (ELit (LString "  ;; ([-2^62, 2^62-1]) BEFORE returning to the box seam.  Matches llvm_emit's arm.")) (ELit (LString "  (func $mdk_float_to_int (param $f (ref $float)) (result i64)")) (ELit (LString "    (local $r i64)")) (ELit (LString "    (local.set $r (i64.trunc_sat_f64_s (struct.get $float 0 (local.get $f))))")) (ELit (LString "    (if (result i64) (i64.gt_s (local.get $r) (i64.const 4611686018427387903))")) (ELit (LString "      (then (i64.const 4611686018427387903))")) (ELit (LString "      (else (if (result i64) (i64.lt_s (local.get $r) (i64.const -4611686018427387904))")) (ELit (LString "        (then (i64.const -4611686018427387904))")) (ELit (LString "        (else (local.get $r))))))")) (ELit (LString "  ;; #101 round : C round() — round to nearest, HALVES AWAY FROM ZERO (NOT f64.nearest,")) (ELit (LString "  ;; which is round-half-to-even).  Branch-based so there is NO intermediate `x+0.5`:")) (ELit (LString "  ;; the naive `floor(abs(x)+0.5)` double-rounds — `x+0.5` itself rounds (IEEE) before")) (ELit (LString "  ;; the floor, so round(0.49999999999999994)->1 (should be 0) and every odd-integer")) (ELit (LString "  ;; double in [2^52,2^53) (an exact `x+0.5` tie -> half-to-even picks x+1) came back")) (ELit (LString "  ;; off-by-one.  Here we floor/ceil FIRST, then compare the exact fractional distance")) (ELit (LString "  ;; to 0.5.  Byte-identical to native mdk_round (== C round(), medaka_rt.c) for all")) (ELit (LString "  ;; finite inputs (an already-integral x has fraction 0 < 0.5 -> returned unchanged).")) (ELit (LString "  (func $mdk_round (param $x f64) (result f64)")) (ELit (LString "    (local $t f64)")) (ELit (LString "    (if (result f64) (f64.ge (local.get $x) (f64.const 0.0))")) (ELit (LString "      (then (local.set $t (f64.floor (local.get $x)))")) (ELit (LString "        (if (result f64) (f64.ge (f64.sub (local.get $x) (local.get $t)) (f64.const 0.5))")) (ELit (LString "          (then (f64.add (local.get $t) (f64.const 1.0))) (else (local.get $t))))")) (ELit (LString "      (else (local.set $t (f64.ceil (local.get $x)))")) (ELit (LString "        (if (result f64) (f64.ge (f64.sub (local.get $t) (local.get $x)) (f64.const 0.5))")) (ELit (LString "          (then (f64.sub (local.get $t) (f64.const 1.0))) (else (local.get $t))))))")) (ELit (LString "  ;; floatToString : the host formats (shortest-round-trip since #57, + .0 rule)")) (ELit (LString "  ;; into a cache; copy the bytes into a fresh $str.  cp_count == byte_len (ASCII).")) (ELit (LString "  (func $mdk_float_to_str (param $d f64) (result (ref $str))")) (ELit (LString "    (local $n i32) (local $i i32) (local $buf (ref $u8arr))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $n (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_float_fmt"))) (ELit (LInt 1))))) (ELit (LString " (local.get $d)))"))) (ELit (LString "    (local.set $buf (array.new $u8arr (i32.const 0) (local.get $n)))")) (ELit (LString "    (local.set $i (i32.const 0))")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i32.ge_s (local.get $i) (local.get $n)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (array.set $u8arr (local.get $buf) (local.get $i) (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_float_fmt_byte"))) (ELit (LInt 1))))) (ELit (LString " (local.get $i)))"))) (ELit (LString "      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $l)))")) (ELit (LString "    (struct.new $str (local.get $n) (local.get $buf)))"))))
