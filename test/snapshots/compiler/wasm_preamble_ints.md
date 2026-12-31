# META
source_lines=293
stages=DESUGAR,MARK
# SOURCE
-- Integers: the two forms of an `Int`, its checked arithmetic, and the operations of a
-- `U64` and an `I64` that no one instruction does.

import support.diag_codes.{DiagCode(..)}
import support.util.{contains, filterList}
import backend.wasm_preamble_text.{WatCall, asciiTrapBytesW}

-- The helpers of a module's Ints, and what prints a `main` whose value is a scalar.  They
-- call the host for nothing but `$mdk_write_byte`.
--   $mdk_print_int  — an i64 in decimal and a newline, as medaka_rt.c's mdk_print_int
--   $mdk_print_bool — "True" or "False" and a newline
export
ioRuntimeLines : WatCall -> List String
ioRuntimeLines callW = [
  "  ;; ── §2.1 Int representation seam: i31 fast path / $boxint i64 box ──",
  "  ;; layer-17 SOUNDNESS: Ints in [-2^30, 2^30) are i31ref immediates; outside that",
  "  ;; range they box into (struct (field i64)) ($boxint).  ALL Int arithmetic unboxes",
  "  ;; both operands to i64 via $mdk_unbox_int, computes in i64, and re-boxes via",
  "  ;; $mdk_box_int — so >2^30 values no longer truncate to 31 bits.",
  "  (func $mdk_unbox_int (param $v (ref eq)) (result i64)",
  "    (if (result i64) (ref.test (ref i31) (local.get $v))",
  "      (then (i64.extend_i32_s (i31.get_s (ref.cast (ref i31) (local.get $v)))))",
  "      (else (struct.get $boxint 0 (ref.cast (ref $boxint) (local.get $v))))))",
  "  ;; box an i64 Int: in [-2^30, 2^30) -> i31 immediate; else -> $boxint struct.",
  "  ;; An Int is 63-bit.  The sign-extend from bit 62 (the `(x << 1) >> 1` pair, which",
  "  ;; mirrors native's tag/untag and is a no-op on any 63-bit value) makes `every",
  "  ;; (ref eq) Int holds a 63-bit value` a representation invariant, so INT64_MIN is",
  "  ;; unreachable.  Arithmetic does not lean on it: `+ - * /` and negation are checked",
  "  ;; before they box ($mdk_int_add...).  It is the defined result only for the",
  "  ;; operations that discard high bits: shiftLeft drops the bits past bit 62, as",
  "  ;; native's retag does, and u64TruncateToInt keeps the low 63.  This is the SOLE",
  "  ;; producer of $boxint.",
  "  (func $mdk_box_int (param $n i64) (result (ref eq))",
  "    (if (result (ref eq))",
  "        (i64.lt_u (i64.add (local.get $n) (i64.const 1073741824)) (i64.const 2147483648))",
  "      (then (ref.i31 (i32.wrap_i64 (local.get $n))))",
  "      (else (\{callW "mdk_box_wide_int" 1} (local.get $n)))))",
  "  (func $mdk_box_wide_int (param $n i64) (result (ref eq))",
  "    (local.set $n (i64.shr_s (i64.shl (local.get $n) (i64.const 1)) (i64.const 1)))",
  "    (if (result (ref eq))",
  "        (i32.and (i64.ge_s (local.get $n) (i64.const -1073741824))",
  "                 (i64.lt_s (local.get $n) (i64.const 1073741824)))",
  "      (then (ref.i31 (i32.wrap_i64 (local.get $n))))",
  "      (else (struct.new $boxint (local.get $n)))))",
  "  ;; ── §6 byte-write print runtime (decimal int / bool text) ──",
  "  ;; write the decimal digits of a NON-NEGATIVE i64 (most-significant first).",
  "  (func $mdk_write_digits (param $n i64)",
  "    (if (i64.ge_s (local.get $n) (i64.const 10))",
  "      (then (\{callW "mdk_write_digits" 1} (i64.div_s (local.get $n) (i64.const 10)))))",
  "    (\{callW "mdk_write_byte" 1}",
  "      (i32.add (i32.const 48)",
  "        (i32.wrap_i64 (i64.rem_s (local.get $n) (i64.const 10))))))",
  "  ;; render an i64 in decimal to stdout + a trailing newline (value-main Int).",
  "  (func $mdk_print_int (param $n i64)",
  "    (if (i64.lt_s (local.get $n) (i64.const 0))",
  "      (then",
  "        (\{callW "mdk_write_byte" 1} (i32.const 45))",
  "        (\{callW "mdk_write_digits" 1} (i64.sub (i64.const 0) (local.get $n))))",
  "      (else (\{callW "mdk_write_digits" 1} (local.get $n))))",
  "    (\{callW "mdk_write_byte" 1} (i32.const 10)))",
  "  (func $mdk_print_bool (param $b i32)",
  "    (if (local.get $b)",
  "      (then",
  "        (\{callW "mdk_write_byte" 1} (i32.const 84)) (\{callW "mdk_write_byte" 1} (i32.const 114))",
  "        (\{callW "mdk_write_byte" 1} (i32.const 117)) (\{callW "mdk_write_byte" 1} (i32.const 101)))",
  "      (else",
  "        (\{callW "mdk_write_byte" 1} (i32.const 70)) (\{callW "mdk_write_byte" 1} (i32.const 97))",
  "        (\{callW "mdk_write_byte" 1} (i32.const 108)) (\{callW "mdk_write_byte" 1} (i32.const 115))",
  "        (\{callW "mdk_write_byte" 1} (i32.const 101))))",
  "    (\{callW "mdk_write_byte" 1} (i32.const 10)))",
]

export
intI32RuntimeLines : WatCall -> List String
intI32RuntimeLines callW = [
  "  ;; an Int as an i32, saturating: an index or bound past either end of i32 is that end,",
  "  ;; so it is out of range wherever the Int was.",
  "  (func $mdk_int_i32 (param $v (ref eq)) (result i32) (local $n i64)",
  "    (if (ref.test (ref i31) (local.get $v))",
  "      (then (return (i31.get_s (ref.cast (ref i31) (local.get $v))))))",
  "    (local.set $n (\{callW "mdk_unbox_int" 1} (local.get $v)))",
  "    (if (i64.lt_s (local.get $n) (i64.const -2147483648)) (then (return (i32.const -2147483648))))",
  "    (if (i64.gt_s (local.get $n) (i64.const 2147483647)) (then (return (i32.const 2147483647))))",
  "    (i32.wrap_i64 (local.get $n)))",
]

{- | Checked `Int` arithmetic and `Int` shifts (#3377), one function per helper
   a program demands.  `used` names them: `add`, `sub`, `mul`, `div`, `neg` for
   `$mdk_int_<name>`, and `left`, `right` for `$mdk_shift_<name>`.  Operands and
   results are raw i64s; ref mode unboxes before and reboxes after.  Every helper
   traps through the stderr writers and `trapIntRuntimeLines`, which the
   plan selects along with it (`needInt`, wasm_helper_demand.mdk).

   `Int` is 63-bit, and an operator whose exact result falls outside
   -2^62 .. 2^62 - 1 stops the program with
   `runtime error [E-INT-OVERFLOW]: <a> <op> <b> overflows Int` (a negative
   operand parenthesized; negation prints `-<a>`), the text of native's
   `mdk_int_overflow` (runtime/medaka_rt.c).  Wasm has no overflow flag, so:

   - `+`/`-`: two 63-bit operands never overflow i64, so the i64 result is
     exact, and it is in range iff sign-extending it from bit 62 leaves it
     unchanged.
   - `*`: the i64 product can itself wrap.  It is exact and in range iff it
     fits 63 bits and, for a nonzero `a`, `p / a == b`: a wrapped product
     differs from the true one by a nonzero multiple of 2^64, which truncating
     division by `|a| <= 2^62` cannot hide.  The division cannot engine-trap:
     `p` fits 63 bits by then, so it is not INT64_MIN.
   - `/` (divisor already checked nonzero): 63-bit operands are never INT64_MIN,
     so `i64.div_s` cannot trap, and its quotient leaves the range only at
     intMinBound / -1.
   - negation leaves the range only at intMinBound.

   The shifts define every amount as native's `mdk_shift_left`/`mdk_shift_right`
   do: a negative amount panics (`E-PANIC`, the amount in the message); an amount
   of 63 or more shifts every bit out, where `i64.shl`/`i64.shr_s` alone would
   take it modulo 64; `shiftRight` is arithmetic.  `shiftLeft` never traps: the
   caller's `$mdk_box_int` drops the bits past bit 62. -}
export
intRuntimeLines : WatCall -> List String -> List String
intRuntimeLines callW used =
  -- in this order, whatever order the program demanded them in
  let arith =
    filterList (n => contains n used) ["add", "sub", "mul", "div", "neg"]
  let shifts = filterList (n => contains n used) ["left", "right"]
  let core = match arith
    [] => []
    _ => intOverflowLines callW
  core
    ++ flatMap (checkedIntOpW callW) arith
    ++ flatMap (intShiftW callW) shifts

-- the E-INT-OVERFLOW writer every checked operator calls: `$op` is the
-- operator's ASCII byte, or 0 for negation.
intOverflowLines : WatCall -> List String
intOverflowLines callW =
  [
      "  ;; -- #3377 checked Int arithmetic: E-INT-OVERFLOW instead of a wrap --",
      "  (func $mdk_int_operand (param $v i64)",
      "    (if (i64.lt_s (local.get $v) (i64.const 0))",
      "      (then",
      "        (\{callW "mdk_write_err_byte" 1} (i32.const 40))",
      "        (\{callW "mdk_write_err_int" 1} (local.get $v))",
      "        (\{callW "mdk_write_err_byte" 1} (i32.const 41)))",
      "      (else (\{callW "mdk_write_err_int" 1} (local.get $v)))))",
      "  (func $mdk_int_overflow (param $op i32) (param $a i64) (param $b i64) (param $s i64)",
      "    (\{callW "mdk_write_err_loc" 1} (local.get $s))",
    ]
    ++ asciiTrapBytesW callW "runtime error [\{EIntOverflow}]: "
    ++ [
      "    (if (i32.eqz (local.get $op))",
      "      (then",
      "        (\{callW "mdk_write_err_byte" 1} (i32.const 45))",
      "        (\{callW "mdk_int_operand" 1} (local.get $a)))",
      "      (else",
      "        (\{callW "mdk_int_operand" 1} (local.get $a))",
      "        (\{callW "mdk_write_err_byte" 1} (i32.const 32))",
      "        (\{callW "mdk_write_err_byte" 1} (local.get $op))",
      "        (\{callW "mdk_write_err_byte" 1} (i32.const 32))",
      "        (\{callW "mdk_int_operand" 1} (local.get $b))))",
    ]
    ++ asciiTrapBytesW callW " overflows Int\n"
    ++ ["        unreachable)"]

-- `$r` does not survive a sign-extend from bit 62: it is outside the Int range.
outOfIntRangeW : String
outOfIntRangeW =
  "(i64.ne (i64.shr_s (i64.shl (local.get $r) (i64.const 1)) (i64.const 1)) (local.get $r))"

-- the call that reports `a <op> b` (op byte `code`) as an overflow.
overflowCallW : WatCall -> String -> String
overflowCallW callW code =
  "(\{callW "mdk_int_overflow" 4} (i32.const \{code}) (local.get $a) (local.get $b) (local.get $s))"

checkedIntOpW : WatCall -> String -> List String
checkedIntOpW callW "neg" = [
  "  (func $mdk_int_neg (param $a i64) (param $s i64) (result i64)",
  "    (local $r i64)",
  "    (local.set $r (i64.sub (i64.const 0) (local.get $a)))",
  "    (if \{outOfIntRangeW}",
  "      (then (\{callW "mdk_int_overflow" 4} (i32.const 0) (local.get $a) (i64.const 0) (local.get $s))))",
  "    (local.get $r))",
]
checkedIntOpW callW "mul" = [
  "  (func $mdk_int_mul (param $a i64) (param $b i64) (param $s i64) (result i64)",
  "    (local $r i64)",
  "    (local.set $r (i64.mul (local.get $a) (local.get $b)))",
  "    (if \{outOfIntRangeW} (then \{overflowCallW callW "42"}))",
  "    ;; a product of two i32 values is exact in an i64: only a wider one can have wrapped",
  "    (if (i32.eqz (i32.and (i64.eq (i64.extend32_s (local.get $a)) (local.get $a)) (i64.eq (i64.extend32_s (local.get $b)) (local.get $b))))",
  "      (then",
  "        (if (i64.ne (local.get $a) (i64.const 0))",
  "          (then",
  "            (if (i64.ne (i64.div_s (local.get $r) (local.get $a)) (local.get $b))",
  "              (then \{overflowCallW callW "42"}))))))",
  "    (local.get $r))",
]
checkedIntOpW callW "add" = checkedBinOpLinesW callW "add" "i64.add" "43"
checkedIntOpW callW "sub" = checkedBinOpLinesW callW "sub" "i64.sub" "45"
checkedIntOpW callW "div" = checkedBinOpLinesW callW "div" "i64.div_s" "47"
checkedIntOpW _callW op = panic ("wasm: no checked Int operator '" ++ op ++ "'")

-- a checked operator whose i64 instruction is exact on 63-bit operands, so the
-- range test on its result is the whole check.
checkedBinOpLinesW : WatCall -> String -> String -> String -> List String
checkedBinOpLinesW callW name instr code = [
  "  (func $mdk_int_\{name} (param $a i64) (param $b i64) (param $s i64) (result i64)",
  "    (local $r i64)",
  "    (local.set $r (\{instr} (local.get $a) (local.get $b)))",
  "    (if \{outOfIntRangeW} (then \{overflowCallW callW code}))",
  "    (local.get $r))",
]

intShiftW : WatCall -> String -> List String
intShiftW callW "left" =
  intShiftHeadW callW "left" "shiftLeft"
    ++ [
      "    (select (i64.shl (local.get $x) (local.get $k)) (i64.const 0)",
      "      (i64.lt_s (local.get $k) (i64.const 63))))",
    ]
intShiftW callW "right" =
  intShiftHeadW callW "right" "shiftRight"
    ++ [
      "    (i64.shr_s (local.get $x)",
      "      (select (local.get $k) (i64.const 63) (i64.lt_s (local.get $k) (i64.const 63)))))",
    ]
intShiftW _callW dir = panic ("wasm: no Int shift '" ++ dir ++ "'")

-- a shift helper's signature and its negative-amount panic.
intShiftHeadW : WatCall -> String -> String -> List String
intShiftHeadW callW dir name =
  [
      "  (func $mdk_shift_\{dir} (param $x i64) (param $k i64) (result i64)",
      "    (if (i64.lt_s (local.get $k) (i64.const 0))",
      "      (then",
    ]
    ++ asciiTrapBytesW
      callW
      "runtime error [\{EPanic}]: \{name}: negative shift "
    ++ [
      "        (\{callW "mdk_write_err_int" 1} (local.get $k))",
      "        (\{callW "mdk_write_err_byte" 1} (i32.const 10))",
      "        unreachable))",
    ]

-- The one `I64` operation no single instruction covers.  `i64.div_s` traps on
-- `minBound / -1`, whose two's complement answer is `minBound`: a divisor of -1
-- is negation, which wraps there.  `i64.rem_s` is already 0 for that pair.  The
-- divisor is nonzero here: the caller's guard has run.
export
i64RuntimeLines : List String
i64RuntimeLines = [
  "  ;; -- I64 kernel: signed division that wraps at minBound / -1 --",
  "  (func $mdk_i64_div (param $a i64) (param $b i64) (result i64)",
  "    (if (i64.eq (local.get $b) (i64.const -1))",
  "      (then (return (i64.sub (i64.const 0) (local.get $a)))))",
  "    (i64.div_s (local.get $a) (local.get $b)))",
]

-- The `U64` kernels no single instruction covers.  A shift amount is an `Int`;
-- read unsigned, every amount outside 0..63 (a negative one included) gives 0,
-- where `i64.shl`/`i64.shr_u` alone would take it modulo 64.  `$mdk_u64_mulhi` is
-- the high half of the 128-bit product from the four 32x32 partial products,
-- each of which fits an i64: the middle column sums three values below 2^32, so
-- its carry is `mid >> 32`.
export
u64RuntimeLines : List String
u64RuntimeLines = [
  "  ;; -- U64 kernels: range-checked shifts and the high half of the product --",
  "  (func $mdk_u64_shl (param $x i64) (param $k i64) (result i64)",
  "    (select (i64.shl (local.get $x) (local.get $k)) (i64.const 0)",
  "      (i64.lt_u (local.get $k) (i64.const 64))))",
  "  (func $mdk_u64_shr (param $x i64) (param $k i64) (result i64)",
  "    (select (i64.shr_u (local.get $x) (local.get $k)) (i64.const 0)",
  "      (i64.lt_u (local.get $k) (i64.const 64))))",
  "  (func $mdk_u64_mulhi (param $a i64) (param $b i64) (result i64)",
  "    (local $al i64) (local $ah i64) (local $bl i64) (local $bh i64)",
  "    (local $lh i64) (local $hl i64) (local $mid i64)",
  "    (local.set $al (i64.and (local.get $a) (i64.const 0xFFFFFFFF)))",
  "    (local.set $ah (i64.shr_u (local.get $a) (i64.const 32)))",
  "    (local.set $bl (i64.and (local.get $b) (i64.const 0xFFFFFFFF)))",
  "    (local.set $bh (i64.shr_u (local.get $b) (i64.const 32)))",
  "    (local.set $lh (i64.mul (local.get $al) (local.get $bh)))",
  "    (local.set $hl (i64.mul (local.get $ah) (local.get $bl)))",
  "    (local.set $mid (i64.add (i64.add",
  "      (i64.shr_u (i64.mul (local.get $al) (local.get $bl)) (i64.const 32))",
  "      (i64.and (local.get $lh) (i64.const 0xFFFFFFFF)))",
  "      (i64.and (local.get $hl) (i64.const 0xFFFFFFFF))))",
  "    (i64.add (i64.add (i64.add",
  "      (i64.mul (local.get $ah) (local.get $bh))",
  "      (i64.shr_u (local.get $lh) (i64.const 32)))",
  "      (i64.shr_u (local.get $hl) (i64.const 32)))",
  "      (i64.shr_u (local.get $mid) (i64.const 32))))",
]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "filterList" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "WatCall" false) (mem "asciiTrapBytesW" false))))
(DTypeSig true "ioRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioRuntimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; ── §2.1 Int representation seam: i31 fast path / $boxint i64 box ──")) (ELit (LString "  ;; layer-17 SOUNDNESS: Ints in [-2^30, 2^30) are i31ref immediates; outside that")) (ELit (LString "  ;; range they box into (struct (field i64)) ($boxint).  ALL Int arithmetic unboxes")) (ELit (LString "  ;; both operands to i64 via $mdk_unbox_int, computes in i64, and re-boxes via")) (ELit (LString "  ;; $mdk_box_int — so >2^30 values no longer truncate to 31 bits.")) (ELit (LString "  (func $mdk_unbox_int (param $v (ref eq)) (result i64)")) (ELit (LString "    (if (result i64) (ref.test (ref i31) (local.get $v))")) (ELit (LString "      (then (i64.extend_i32_s (i31.get_s (ref.cast (ref i31) (local.get $v)))))")) (ELit (LString "      (else (struct.get $boxint 0 (ref.cast (ref $boxint) (local.get $v))))))")) (ELit (LString "  ;; box an i64 Int: in [-2^30, 2^30) -> i31 immediate; else -> $boxint struct.")) (ELit (LString "  ;; An Int is 63-bit.  The sign-extend from bit 62 (the `(x << 1) >> 1` pair, which")) (ELit (LString "  ;; mirrors native's tag/untag and is a no-op on any 63-bit value) makes `every")) (ELit (LString "  ;; (ref eq) Int holds a 63-bit value` a representation invariant, so INT64_MIN is")) (ELit (LString "  ;; unreachable.  Arithmetic does not lean on it: `+ - * /` and negation are checked")) (ELit (LString "  ;; before they box ($mdk_int_add...).  It is the defined result only for the")) (ELit (LString "  ;; operations that discard high bits: shiftLeft drops the bits past bit 62, as")) (ELit (LString "  ;; native's retag does, and u64TruncateToInt keeps the low 63.  This is the SOLE")) (ELit (LString "  ;; producer of $boxint.")) (ELit (LString "  (func $mdk_box_int (param $n i64) (result (ref eq))")) (ELit (LString "    (if (result (ref eq))")) (ELit (LString "        (i64.lt_u (i64.add (local.get $n) (i64.const 1073741824)) (i64.const 2147483648))")) (ELit (LString "      (then (ref.i31 (i32.wrap_i64 (local.get $n))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_wide_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $n)))))"))) (ELit (LString "  (func $mdk_box_wide_int (param $n i64) (result (ref eq))")) (ELit (LString "    (local.set $n (i64.shr_s (i64.shl (local.get $n) (i64.const 1)) (i64.const 1)))")) (ELit (LString "    (if (result (ref eq))")) (ELit (LString "        (i32.and (i64.ge_s (local.get $n) (i64.const -1073741824))")) (ELit (LString "                 (i64.lt_s (local.get $n) (i64.const 1073741824)))")) (ELit (LString "      (then (ref.i31 (i32.wrap_i64 (local.get $n))))")) (ELit (LString "      (else (struct.new $boxint (local.get $n)))))")) (ELit (LString "  ;; ── §6 byte-write print runtime (decimal int / bool text) ──")) (ELit (LString "  ;; write the decimal digits of a NON-NEGATIVE i64 (most-significant first).")) (ELit (LString "  (func $mdk_write_digits (param $n i64)")) (ELit (LString "    (if (i64.ge_s (local.get $n) (i64.const 10))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_digits"))) (ELit (LInt 1))))) (ELit (LString " (i64.div_s (local.get $n) (i64.const 10)))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString ""))) (ELit (LString "      (i32.add (i32.const 48)")) (ELit (LString "        (i32.wrap_i64 (i64.rem_s (local.get $n) (i64.const 10))))))")) (ELit (LString "  ;; render an i64 in decimal to stdout + a trailing newline (value-main Int).")) (ELit (LString "  (func $mdk_print_int (param $n i64)")) (ELit (LString "    (if (i64.lt_s (local.get $n) (i64.const 0))")) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 45))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_digits"))) (ELit (LInt 1))))) (ELit (LString " (i64.sub (i64.const 0) (local.get $n))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_digits"))) (ELit (LInt 1))))) (ELit (LString " (local.get $n))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 10)))"))) (ELit (LString "  (func $mdk_print_bool (param $b i32)")) (ELit (LString "    (if (local.get $b)")) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 84)) ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 114))"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 117)) ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 101)))"))) (ELit (LString "      (else")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 70)) ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 97))"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 108)) ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 115))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 101))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 10)))")))))
(DTypeSig true "intI32RuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "intI32RuntimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; an Int as an i32, saturating: an index or bound past either end of i32 is that end,")) (ELit (LString "  ;; so it is out of range wherever the Int was.")) (ELit (LString "  (func $mdk_int_i32 (param $v (ref eq)) (result i32) (local $n i64)")) (ELit (LString "    (if (ref.test (ref i31) (local.get $v))")) (ELit (LString "      (then (return (i31.get_s (ref.cast (ref i31) (local.get $v))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $n (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $v)))"))) (ELit (LString "    (if (i64.lt_s (local.get $n) (i64.const -2147483648)) (then (return (i32.const -2147483648))))")) (ELit (LString "    (if (i64.gt_s (local.get $n) (i64.const 2147483647)) (then (return (i32.const 2147483647))))")) (ELit (LString "    (i32.wrap_i64 (local.get $n)))"))))
(DTypeSig true "intRuntimeLines" (TyFun (TyCon "WatCall") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "intRuntimeLines" ((PVar "callW") (PVar "used")) (EBlock (DoLet false false (PVar "arith") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "used")))) (EListLit (ELit (LString "add")) (ELit (LString "sub")) (ELit (LString "mul")) (ELit (LString "div")) (ELit (LString "neg"))))) (DoLet false false (PVar "shifts") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "used")))) (EListLit (ELit (LString "left")) (ELit (LString "right"))))) (DoLet false false (PVar "core") (EMatch (EVar "arith") (arm (PList) () (EListLit)) (arm PWild () (EApp (EVar "intOverflowLines") (EVar "callW"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "core") (EApp (EApp (EVar "flatMap") (EApp (EVar "checkedIntOpW") (EVar "callW"))) (EVar "arith"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "intShiftW") (EVar "callW"))) (EVar "shifts"))))))
(DTypeSig false "intOverflowLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "intOverflowLines" ((PVar "callW")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  ;; -- #3377 checked Int arithmetic: E-INT-OVERFLOW instead of a wrap --")) (ELit (LString "  (func $mdk_int_operand (param $v i64)")) (ELit (LString "    (if (i64.lt_s (local.get $v) (i64.const 0))")) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 40))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $v))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 41)))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $v)))))"))) (ELit (LString "  (func $mdk_int_overflow (param $op i32) (param $a i64) (param $b i64) (param $s i64)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_loc"))) (ELit (LInt 1))))) (ELit (LString " (local.get $s))")))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "EIntOverflow"))) (ELit (LString "]: "))))) (EListLit (ELit (LString "    (if (i32.eqz (local.get $op))")) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 45))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_int_operand"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)))"))) (ELit (LString "      (else")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_int_operand"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 32))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (local.get $op))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 32))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_int_operand"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b))))"))))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (ELit (LString " overflows Int\n")))) (EListLit (ELit (LString "        unreachable)")))))
(DTypeSig false "outOfIntRangeW" (TyCon "String"))
(DFunDef false "outOfIntRangeW" () (ELit (LString "(i64.ne (i64.shr_s (i64.shl (local.get $r) (i64.const 1)) (i64.const 1)) (local.get $r))")))
(DTypeSig false "overflowCallW" (TyFun (TyCon "WatCall") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "overflowCallW" ((PVar "callW") (PVar "code")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_int_overflow"))) (ELit (LInt 4))))) (ELit (LString " (i32.const "))) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString ") (local.get $a) (local.get $b) (local.get $s))"))))
(DTypeSig false "checkedIntOpW" (TyFun (TyCon "WatCall") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "checkedIntOpW" ((PVar "callW") (PLit (LString "neg"))) (EListLit (ELit (LString "  (func $mdk_int_neg (param $a i64) (param $s i64) (result i64)")) (ELit (LString "    (local $r i64)")) (ELit (LString "    (local.set $r (i64.sub (i64.const 0) (local.get $a)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if ")) (EApp (EVar "$core.display") (EVar "outOfIntRangeW"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_int_overflow"))) (ELit (LInt 4))))) (ELit (LString " (i32.const 0) (local.get $a) (i64.const 0) (local.get $s))))"))) (ELit (LString "    (local.get $r))"))))
(DFunDef false "checkedIntOpW" ((PVar "callW") (PLit (LString "mul"))) (EListLit (ELit (LString "  (func $mdk_int_mul (param $a i64) (param $b i64) (param $s i64) (result i64)")) (ELit (LString "    (local $r i64)")) (ELit (LString "    (local.set $r (i64.mul (local.get $a) (local.get $b)))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (if ")) (EApp (EVar "$core.display") (EVar "outOfIntRangeW"))) (ELit (LString " (then "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "overflowCallW") (EVar "callW")) (ELit (LString "42"))))) (ELit (LString "))"))) (ELit (LString "    ;; a product of two i32 values is exact in an i64: only a wider one can have wrapped")) (ELit (LString "    (if (i32.eqz (i32.and (i64.eq (i64.extend32_s (local.get $a)) (local.get $a)) (i64.eq (i64.extend32_s (local.get $b)) (local.get $b))))")) (ELit (LString "      (then")) (ELit (LString "        (if (i64.ne (local.get $a) (i64.const 0))")) (ELit (LString "          (then")) (ELit (LString "            (if (i64.ne (i64.div_s (local.get $r) (local.get $a)) (local.get $b))")) (EBinOp "++" (EBinOp "++" (ELit (LString "              (then ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "overflowCallW") (EVar "callW")) (ELit (LString "42"))))) (ELit (LString "))))))"))) (ELit (LString "    (local.get $r))"))))
(DFunDef false "checkedIntOpW" ((PVar "callW") (PLit (LString "add"))) (EApp (EApp (EApp (EApp (EVar "checkedBinOpLinesW") (EVar "callW")) (ELit (LString "add"))) (ELit (LString "i64.add"))) (ELit (LString "43"))))
(DFunDef false "checkedIntOpW" ((PVar "callW") (PLit (LString "sub"))) (EApp (EApp (EApp (EApp (EVar "checkedBinOpLinesW") (EVar "callW")) (ELit (LString "sub"))) (ELit (LString "i64.sub"))) (ELit (LString "45"))))
(DFunDef false "checkedIntOpW" ((PVar "callW") (PLit (LString "div"))) (EApp (EApp (EApp (EApp (EVar "checkedBinOpLinesW") (EVar "callW")) (ELit (LString "div"))) (ELit (LString "i64.div_s"))) (ELit (LString "47"))))
(DFunDef false "checkedIntOpW" ((PVar "_callW") (PVar "op")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: no checked Int operator '")) (EVar "op")) (ELit (LString "'")))))
(DTypeSig false "checkedBinOpLinesW" (TyFun (TyCon "WatCall") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "checkedBinOpLinesW" ((PVar "callW") (PVar "name") (PVar "instr") (PVar "code")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $mdk_int_")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " (param $a i64) (param $b i64) (param $s i64) (result i64)"))) (ELit (LString "    (local $r i64)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $r (")) (EApp (EVar "$core.display") (EVar "instr"))) (ELit (LString " (local.get $a) (local.get $b)))"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (if ")) (EApp (EVar "$core.display") (EVar "outOfIntRangeW"))) (ELit (LString " (then "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "overflowCallW") (EVar "callW")) (EVar "code")))) (ELit (LString "))"))) (ELit (LString "    (local.get $r))"))))
(DTypeSig false "intShiftW" (TyFun (TyCon "WatCall") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "intShiftW" ((PVar "callW") (PLit (LString "left"))) (EBinOp "++" (EApp (EApp (EApp (EVar "intShiftHeadW") (EVar "callW")) (ELit (LString "left"))) (ELit (LString "shiftLeft"))) (EListLit (ELit (LString "    (select (i64.shl (local.get $x) (local.get $k)) (i64.const 0)")) (ELit (LString "      (i64.lt_s (local.get $k) (i64.const 63))))")))))
(DFunDef false "intShiftW" ((PVar "callW") (PLit (LString "right"))) (EBinOp "++" (EApp (EApp (EApp (EVar "intShiftHeadW") (EVar "callW")) (ELit (LString "right"))) (ELit (LString "shiftRight"))) (EListLit (ELit (LString "    (i64.shr_s (local.get $x)")) (ELit (LString "      (select (local.get $k) (i64.const 63) (i64.lt_s (local.get $k) (i64.const 63)))))")))))
(DFunDef false "intShiftW" ((PVar "_callW") (PVar "dir")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: no Int shift '")) (EVar "dir")) (ELit (LString "'")))))
(DTypeSig false "intShiftHeadW" (TyFun (TyCon "WatCall") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "intShiftHeadW" ((PVar "callW") (PVar "dir") (PVar "name")) (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $mdk_shift_")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString " (param $x i64) (param $k i64) (result i64)"))) (ELit (LString "    (if (i64.lt_s (local.get $k) (i64.const 0))")) (ELit (LString "      (then"))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "EPanic"))) (ELit (LString "]: "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": negative shift "))))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $k))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 10))"))) (ELit (LString "        unreachable))")))))
(DTypeSig true "i64RuntimeLines" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "i64RuntimeLines" () (EListLit (ELit (LString "  ;; -- I64 kernel: signed division that wraps at minBound / -1 --")) (ELit (LString "  (func $mdk_i64_div (param $a i64) (param $b i64) (result i64)")) (ELit (LString "    (if (i64.eq (local.get $b) (i64.const -1))")) (ELit (LString "      (then (return (i64.sub (i64.const 0) (local.get $a)))))")) (ELit (LString "    (i64.div_s (local.get $a) (local.get $b)))"))))
(DTypeSig true "u64RuntimeLines" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "u64RuntimeLines" () (EListLit (ELit (LString "  ;; -- U64 kernels: range-checked shifts and the high half of the product --")) (ELit (LString "  (func $mdk_u64_shl (param $x i64) (param $k i64) (result i64)")) (ELit (LString "    (select (i64.shl (local.get $x) (local.get $k)) (i64.const 0)")) (ELit (LString "      (i64.lt_u (local.get $k) (i64.const 64))))")) (ELit (LString "  (func $mdk_u64_shr (param $x i64) (param $k i64) (result i64)")) (ELit (LString "    (select (i64.shr_u (local.get $x) (local.get $k)) (i64.const 0)")) (ELit (LString "      (i64.lt_u (local.get $k) (i64.const 64))))")) (ELit (LString "  (func $mdk_u64_mulhi (param $a i64) (param $b i64) (result i64)")) (ELit (LString "    (local $al i64) (local $ah i64) (local $bl i64) (local $bh i64)")) (ELit (LString "    (local $lh i64) (local $hl i64) (local $mid i64)")) (ELit (LString "    (local.set $al (i64.and (local.get $a) (i64.const 0xFFFFFFFF)))")) (ELit (LString "    (local.set $ah (i64.shr_u (local.get $a) (i64.const 32)))")) (ELit (LString "    (local.set $bl (i64.and (local.get $b) (i64.const 0xFFFFFFFF)))")) (ELit (LString "    (local.set $bh (i64.shr_u (local.get $b) (i64.const 32)))")) (ELit (LString "    (local.set $lh (i64.mul (local.get $al) (local.get $bh)))")) (ELit (LString "    (local.set $hl (i64.mul (local.get $ah) (local.get $bl)))")) (ELit (LString "    (local.set $mid (i64.add (i64.add")) (ELit (LString "      (i64.shr_u (i64.mul (local.get $al) (local.get $bl)) (i64.const 32))")) (ELit (LString "      (i64.and (local.get $lh) (i64.const 0xFFFFFFFF)))")) (ELit (LString "      (i64.and (local.get $hl) (i64.const 0xFFFFFFFF))))")) (ELit (LString "    (i64.add (i64.add (i64.add")) (ELit (LString "      (i64.mul (local.get $ah) (local.get $bh))")) (ELit (LString "      (i64.shr_u (local.get $lh) (i64.const 32)))")) (ELit (LString "      (i64.shr_u (local.get $hl) (i64.const 32)))")) (ELit (LString "      (i64.shr_u (local.get $mid) (i64.const 32))))"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "filterList" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "WatCall" false) (mem "asciiTrapBytesW" false))))
(DTypeSig true "ioRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ioRuntimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; ── §2.1 Int representation seam: i31 fast path / $boxint i64 box ──")) (ELit (LString "  ;; layer-17 SOUNDNESS: Ints in [-2^30, 2^30) are i31ref immediates; outside that")) (ELit (LString "  ;; range they box into (struct (field i64)) ($boxint).  ALL Int arithmetic unboxes")) (ELit (LString "  ;; both operands to i64 via $mdk_unbox_int, computes in i64, and re-boxes via")) (ELit (LString "  ;; $mdk_box_int — so >2^30 values no longer truncate to 31 bits.")) (ELit (LString "  (func $mdk_unbox_int (param $v (ref eq)) (result i64)")) (ELit (LString "    (if (result i64) (ref.test (ref i31) (local.get $v))")) (ELit (LString "      (then (i64.extend_i32_s (i31.get_s (ref.cast (ref i31) (local.get $v)))))")) (ELit (LString "      (else (struct.get $boxint 0 (ref.cast (ref $boxint) (local.get $v))))))")) (ELit (LString "  ;; box an i64 Int: in [-2^30, 2^30) -> i31 immediate; else -> $boxint struct.")) (ELit (LString "  ;; An Int is 63-bit.  The sign-extend from bit 62 (the `(x << 1) >> 1` pair, which")) (ELit (LString "  ;; mirrors native's tag/untag and is a no-op on any 63-bit value) makes `every")) (ELit (LString "  ;; (ref eq) Int holds a 63-bit value` a representation invariant, so INT64_MIN is")) (ELit (LString "  ;; unreachable.  Arithmetic does not lean on it: `+ - * /` and negation are checked")) (ELit (LString "  ;; before they box ($mdk_int_add...).  It is the defined result only for the")) (ELit (LString "  ;; operations that discard high bits: shiftLeft drops the bits past bit 62, as")) (ELit (LString "  ;; native's retag does, and u64TruncateToInt keeps the low 63.  This is the SOLE")) (ELit (LString "  ;; producer of $boxint.")) (ELit (LString "  (func $mdk_box_int (param $n i64) (result (ref eq))")) (ELit (LString "    (if (result (ref eq))")) (ELit (LString "        (i64.lt_u (i64.add (local.get $n) (i64.const 1073741824)) (i64.const 2147483648))")) (ELit (LString "      (then (ref.i31 (i32.wrap_i64 (local.get $n))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_wide_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $n)))))"))) (ELit (LString "  (func $mdk_box_wide_int (param $n i64) (result (ref eq))")) (ELit (LString "    (local.set $n (i64.shr_s (i64.shl (local.get $n) (i64.const 1)) (i64.const 1)))")) (ELit (LString "    (if (result (ref eq))")) (ELit (LString "        (i32.and (i64.ge_s (local.get $n) (i64.const -1073741824))")) (ELit (LString "                 (i64.lt_s (local.get $n) (i64.const 1073741824)))")) (ELit (LString "      (then (ref.i31 (i32.wrap_i64 (local.get $n))))")) (ELit (LString "      (else (struct.new $boxint (local.get $n)))))")) (ELit (LString "  ;; ── §6 byte-write print runtime (decimal int / bool text) ──")) (ELit (LString "  ;; write the decimal digits of a NON-NEGATIVE i64 (most-significant first).")) (ELit (LString "  (func $mdk_write_digits (param $n i64)")) (ELit (LString "    (if (i64.ge_s (local.get $n) (i64.const 10))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_digits"))) (ELit (LInt 1))))) (ELit (LString " (i64.div_s (local.get $n) (i64.const 10)))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString ""))) (ELit (LString "      (i32.add (i32.const 48)")) (ELit (LString "        (i32.wrap_i64 (i64.rem_s (local.get $n) (i64.const 10))))))")) (ELit (LString "  ;; render an i64 in decimal to stdout + a trailing newline (value-main Int).")) (ELit (LString "  (func $mdk_print_int (param $n i64)")) (ELit (LString "    (if (i64.lt_s (local.get $n) (i64.const 0))")) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 45))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_digits"))) (ELit (LInt 1))))) (ELit (LString " (i64.sub (i64.const 0) (local.get $n))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_digits"))) (ELit (LInt 1))))) (ELit (LString " (local.get $n))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 10)))"))) (ELit (LString "  (func $mdk_print_bool (param $b i32)")) (ELit (LString "    (if (local.get $b)")) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 84)) ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 114))"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 117)) ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 101)))"))) (ELit (LString "      (else")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 70)) ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 97))"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 108)) ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 115))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 101))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 10)))")))))
(DTypeSig true "intI32RuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "intI32RuntimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; an Int as an i32, saturating: an index or bound past either end of i32 is that end,")) (ELit (LString "  ;; so it is out of range wherever the Int was.")) (ELit (LString "  (func $mdk_int_i32 (param $v (ref eq)) (result i32) (local $n i64)")) (ELit (LString "    (if (ref.test (ref i31) (local.get $v))")) (ELit (LString "      (then (return (i31.get_s (ref.cast (ref i31) (local.get $v))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $n (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $v)))"))) (ELit (LString "    (if (i64.lt_s (local.get $n) (i64.const -2147483648)) (then (return (i32.const -2147483648))))")) (ELit (LString "    (if (i64.gt_s (local.get $n) (i64.const 2147483647)) (then (return (i32.const 2147483647))))")) (ELit (LString "    (i32.wrap_i64 (local.get $n)))"))))
(DTypeSig true "intRuntimeLines" (TyFun (TyCon "WatCall") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "intRuntimeLines" ((PVar "callW") (PVar "used")) (EBlock (DoLet false false (PVar "arith") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "used")))) (EListLit (ELit (LString "add")) (ELit (LString "sub")) (ELit (LString "mul")) (ELit (LString "div")) (ELit (LString "neg"))))) (DoLet false false (PVar "shifts") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "used")))) (EListLit (ELit (LString "left")) (ELit (LString "right"))))) (DoLet false false (PVar "core") (EMatch (EVar "arith") (arm (PList) () (EListLit)) (arm PWild () (EApp (EVar "intOverflowLines") (EVar "callW"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "core") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "checkedIntOpW") (EVar "callW"))) (EVar "arith"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "intShiftW") (EVar "callW"))) (EVar "shifts"))))))
(DTypeSig false "intOverflowLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "intOverflowLines" ((PVar "callW")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  ;; -- #3377 checked Int arithmetic: E-INT-OVERFLOW instead of a wrap --")) (ELit (LString "  (func $mdk_int_operand (param $v i64)")) (ELit (LString "    (if (i64.lt_s (local.get $v) (i64.const 0))")) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 40))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $v))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 41)))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $v)))))"))) (ELit (LString "  (func $mdk_int_overflow (param $op i32) (param $a i64) (param $b i64) (param $s i64)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_loc"))) (ELit (LInt 1))))) (ELit (LString " (local.get $s))")))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "EIntOverflow"))) (ELit (LString "]: "))))) (EListLit (ELit (LString "    (if (i32.eqz (local.get $op))")) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 45))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_int_operand"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)))"))) (ELit (LString "      (else")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_int_operand"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 32))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (local.get $op))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 32))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_int_operand"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b))))"))))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (ELit (LString " overflows Int\n")))) (EListLit (ELit (LString "        unreachable)")))))
(DTypeSig false "outOfIntRangeW" (TyCon "String"))
(DFunDef false "outOfIntRangeW" () (ELit (LString "(i64.ne (i64.shr_s (i64.shl (local.get $r) (i64.const 1)) (i64.const 1)) (local.get $r))")))
(DTypeSig false "overflowCallW" (TyFun (TyCon "WatCall") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "overflowCallW" ((PVar "callW") (PVar "code")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_int_overflow"))) (ELit (LInt 4))))) (ELit (LString " (i32.const "))) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString ") (local.get $a) (local.get $b) (local.get $s))"))))
(DTypeSig false "checkedIntOpW" (TyFun (TyCon "WatCall") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "checkedIntOpW" ((PVar "callW") (PLit (LString "neg"))) (EListLit (ELit (LString "  (func $mdk_int_neg (param $a i64) (param $s i64) (result i64)")) (ELit (LString "    (local $r i64)")) (ELit (LString "    (local.set $r (i64.sub (i64.const 0) (local.get $a)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (if ")) (EApp (EVar "$core.display") (EVar "outOfIntRangeW"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_int_overflow"))) (ELit (LInt 4))))) (ELit (LString " (i32.const 0) (local.get $a) (i64.const 0) (local.get $s))))"))) (ELit (LString "    (local.get $r))"))))
(DFunDef false "checkedIntOpW" ((PVar "callW") (PLit (LString "mul"))) (EListLit (ELit (LString "  (func $mdk_int_mul (param $a i64) (param $b i64) (param $s i64) (result i64)")) (ELit (LString "    (local $r i64)")) (ELit (LString "    (local.set $r (i64.mul (local.get $a) (local.get $b)))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (if ")) (EApp (EVar "$core.display") (EVar "outOfIntRangeW"))) (ELit (LString " (then "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "overflowCallW") (EVar "callW")) (ELit (LString "42"))))) (ELit (LString "))"))) (ELit (LString "    ;; a product of two i32 values is exact in an i64: only a wider one can have wrapped")) (ELit (LString "    (if (i32.eqz (i32.and (i64.eq (i64.extend32_s (local.get $a)) (local.get $a)) (i64.eq (i64.extend32_s (local.get $b)) (local.get $b))))")) (ELit (LString "      (then")) (ELit (LString "        (if (i64.ne (local.get $a) (i64.const 0))")) (ELit (LString "          (then")) (ELit (LString "            (if (i64.ne (i64.div_s (local.get $r) (local.get $a)) (local.get $b))")) (EBinOp "++" (EBinOp "++" (ELit (LString "              (then ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "overflowCallW") (EVar "callW")) (ELit (LString "42"))))) (ELit (LString "))))))"))) (ELit (LString "    (local.get $r))"))))
(DFunDef false "checkedIntOpW" ((PVar "callW") (PLit (LString "add"))) (EApp (EApp (EApp (EApp (EVar "checkedBinOpLinesW") (EVar "callW")) (ELit (LString "add"))) (ELit (LString "i64.add"))) (ELit (LString "43"))))
(DFunDef false "checkedIntOpW" ((PVar "callW") (PLit (LString "sub"))) (EApp (EApp (EApp (EApp (EVar "checkedBinOpLinesW") (EVar "callW")) (ELit (LString "sub"))) (ELit (LString "i64.sub"))) (ELit (LString "45"))))
(DFunDef false "checkedIntOpW" ((PVar "callW") (PLit (LString "div"))) (EApp (EApp (EApp (EApp (EVar "checkedBinOpLinesW") (EVar "callW")) (ELit (LString "div"))) (ELit (LString "i64.div_s"))) (ELit (LString "47"))))
(DFunDef false "checkedIntOpW" ((PVar "_callW") (PVar "op")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: no checked Int operator '")) (EVar "op")) (ELit (LString "'")))))
(DTypeSig false "checkedBinOpLinesW" (TyFun (TyCon "WatCall") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "checkedBinOpLinesW" ((PVar "callW") (PVar "name") (PVar "instr") (PVar "code")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $mdk_int_")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " (param $a i64) (param $b i64) (param $s i64) (result i64)"))) (ELit (LString "    (local $r i64)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $r (")) (EApp (EVar "$core.display") (EVar "instr"))) (ELit (LString " (local.get $a) (local.get $b)))"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (if ")) (EApp (EVar "$core.display") (EVar "outOfIntRangeW"))) (ELit (LString " (then "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "overflowCallW") (EVar "callW")) (EVar "code")))) (ELit (LString "))"))) (ELit (LString "    (local.get $r))"))))
(DTypeSig false "intShiftW" (TyFun (TyCon "WatCall") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "intShiftW" ((PVar "callW") (PLit (LString "left"))) (EBinOp "++" (EApp (EApp (EApp (EVar "intShiftHeadW") (EVar "callW")) (ELit (LString "left"))) (ELit (LString "shiftLeft"))) (EListLit (ELit (LString "    (select (i64.shl (local.get $x) (local.get $k)) (i64.const 0)")) (ELit (LString "      (i64.lt_s (local.get $k) (i64.const 63))))")))))
(DFunDef false "intShiftW" ((PVar "callW") (PLit (LString "right"))) (EBinOp "++" (EApp (EApp (EApp (EVar "intShiftHeadW") (EVar "callW")) (ELit (LString "right"))) (ELit (LString "shiftRight"))) (EListLit (ELit (LString "    (i64.shr_s (local.get $x)")) (ELit (LString "      (select (local.get $k) (i64.const 63) (i64.lt_s (local.get $k) (i64.const 63)))))")))))
(DFunDef false "intShiftW" ((PVar "_callW") (PVar "dir")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: no Int shift '")) (EVar "dir")) (ELit (LString "'")))))
(DTypeSig false "intShiftHeadW" (TyFun (TyCon "WatCall") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "intShiftHeadW" ((PVar "callW") (PVar "dir") (PVar "name")) (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $mdk_shift_")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString " (param $x i64) (param $k i64) (result i64)"))) (ELit (LString "    (if (i64.lt_s (local.get $k) (i64.const 0))")) (ELit (LString "      (then"))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "EPanic"))) (ELit (LString "]: "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": negative shift "))))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $k))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 10))"))) (ELit (LString "        unreachable))")))))
(DTypeSig true "i64RuntimeLines" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "i64RuntimeLines" () (EListLit (ELit (LString "  ;; -- I64 kernel: signed division that wraps at minBound / -1 --")) (ELit (LString "  (func $mdk_i64_div (param $a i64) (param $b i64) (result i64)")) (ELit (LString "    (if (i64.eq (local.get $b) (i64.const -1))")) (ELit (LString "      (then (return (i64.sub (i64.const 0) (local.get $a)))))")) (ELit (LString "    (i64.div_s (local.get $a) (local.get $b)))"))))
(DTypeSig true "u64RuntimeLines" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "u64RuntimeLines" () (EListLit (ELit (LString "  ;; -- U64 kernels: range-checked shifts and the high half of the product --")) (ELit (LString "  (func $mdk_u64_shl (param $x i64) (param $k i64) (result i64)")) (ELit (LString "    (select (i64.shl (local.get $x) (local.get $k)) (i64.const 0)")) (ELit (LString "      (i64.lt_u (local.get $k) (i64.const 64))))")) (ELit (LString "  (func $mdk_u64_shr (param $x i64) (param $k i64) (result i64)")) (ELit (LString "    (select (i64.shr_u (local.get $x) (local.get $k)) (i64.const 0)")) (ELit (LString "      (i64.lt_u (local.get $k) (i64.const 64))))")) (ELit (LString "  (func $mdk_u64_mulhi (param $a i64) (param $b i64) (result i64)")) (ELit (LString "    (local $al i64) (local $ah i64) (local $bl i64) (local $bh i64)")) (ELit (LString "    (local $lh i64) (local $hl i64) (local $mid i64)")) (ELit (LString "    (local.set $al (i64.and (local.get $a) (i64.const 0xFFFFFFFF)))")) (ELit (LString "    (local.set $ah (i64.shr_u (local.get $a) (i64.const 32)))")) (ELit (LString "    (local.set $bl (i64.and (local.get $b) (i64.const 0xFFFFFFFF)))")) (ELit (LString "    (local.set $bh (i64.shr_u (local.get $b) (i64.const 32)))")) (ELit (LString "    (local.set $lh (i64.mul (local.get $al) (local.get $bh)))")) (ELit (LString "    (local.set $hl (i64.mul (local.get $ah) (local.get $bl)))")) (ELit (LString "    (local.set $mid (i64.add (i64.add")) (ELit (LString "      (i64.shr_u (i64.mul (local.get $al) (local.get $bl)) (i64.const 32))")) (ELit (LString "      (i64.and (local.get $lh) (i64.const 0xFFFFFFFF)))")) (ELit (LString "      (i64.and (local.get $hl) (i64.const 0xFFFFFFFF))))")) (ELit (LString "    (i64.add (i64.add (i64.add")) (ELit (LString "      (i64.mul (local.get $ah) (local.get $bh))")) (ELit (LString "      (i64.shr_u (local.get $lh) (i64.const 32)))")) (ELit (LString "      (i64.shr_u (local.get $hl) (i64.const 32)))")) (ELit (LString "      (i64.shr_u (local.get $mid) (i64.const 32))))"))))
