# META
source_lines=397
stages=DESUGAR,MARK
# SOURCE
-- Operators whose operands' type is not known until run time: each reads the shape of its
-- left operand.

import support.diag_codes.{DiagCode(..)}
import backend.wasm_preamble_text.{WatCall, asciiTrapBytesW}

-- `++` where the operands' type is not known until run time: `$mdk_append` reads the shape
-- of the left one.  A `$str` is concatenated.  A list is walked into an array, whose
-- elements are then consed onto the right operand from the last.
export
appendRuntimeLines : WatCall -> List String
appendRuntimeLines callW = [
  "  ;; ── W13 runtime-dispatched `++` (String concat OR List append) ──",
  "  ;; List append is ITERATIVE (destination-passing over the mut $C_Cons tail),",
  "  ;; mirroring the native mdk_list_append: walk `a` head-first, struct.new each",
  "  ;; result cell with a placeholder i31 tail, struct.set it into the previous",
  "  ;; cell's mut tail, and after the loop point the final tail at `b`.  O(1) extra",
  "  ;; space, no self-recursion → no wasm-stack growth proportional to length(a).",
  "  (func $mdk_append (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))",
  "    (local $cell (ref $C_Cons))",
  "    (local $result (ref eq))",
  "    (local $dest (ref $C_Cons))",
  "    (local $new (ref $C_Cons))",
  "    ;; String `++`: left is a $str struct → byte concat.",
  "    (if (ref.test (ref $str) (local.get $a))",
  "      (then (return (\{callW "mdk_str_append" 2} (ref.cast (ref $str) (local.get $a)) (ref.cast (ref $str) (local.get $b))))))",
  "    ;; List `++`: a Nil (non-$C_Cons) left → b unchanged.",
  "    (if (i32.eqz (ref.test (ref $C_Cons) (local.get $a)))",
  "      (then (return (local.get $b))))",
  "    ;; First cell: copy head(a), placeholder i31 tail (overwritten before any read).",
  "    (local.set $cell (ref.cast (ref $C_Cons) (local.get $a)))",
  "    (local.set $dest (struct.new $C_Cons (i32.const 0)",
  "      (struct.get $C_Cons 1 (local.get $cell)) (ref.i31 (i32.const 0))))",
  "    (local.set $result (local.get $dest))",
  "    ;; Walk the rest of `a`, appending a fresh cell into the previous mut tail.",
  "    (block $done",
  "      (loop $l",
  "        ;; If tail(cell) is not a Cons (i.e. Nil), we are done.",
  "        (br_if $done (i32.eqz (ref.test (ref $C_Cons)",
  "          (struct.get $C_Cons 2 (local.get $cell)))))",
  "        (local.set $cell (ref.cast (ref $C_Cons)",
  "          (struct.get $C_Cons 2 (local.get $cell))))",
  "        (local.set $new (struct.new $C_Cons (i32.const 0)",
  "          (struct.get $C_Cons 1 (local.get $cell)) (ref.i31 (i32.const 0))))",
  "        (struct.set $C_Cons 2 (local.get $dest) (local.get $new))",
  "        (local.set $dest (local.get $new))",
  "        (br $l)))",
  "    ;; Final tail → b (sharing it, not copying).",
  "    (struct.set $C_Cons 2 (local.get $dest) (local.get $b))",
  "    (local.get $result))",
]

-- `==` and the ordering operators where the operands' type is not known until run time,
-- by the shape of the left one, as medaka_rt.c's mdk_value_eq and mdk_value_cmp_raw do.
--   $mdk_value_eq(a, b)  — two strings by their bytes; else identity, which decides an
--     Int, Bool, Char or Unit.  The result is an i31.
--   $mdk_value_cmp(a, b) — two strings by `$mdk_str_compare`; else the i31s, signed.  The
--     result is a plain i32, -1, 0 or 1.
-- Three ways cannot say that a NaN is unordered, so an ordering operator calls
-- `$mdk_value_lt`, `le`, `gt` or `ge`, which answer two Floats themselves and use
-- `$mdk_value_cmp` for the other shapes.
--
-- Which 64-bit integer types a program uses, `U64` first.  A `U64` is a `$u64` cell and an
-- `I64` an `$i64` cell, distinct from each other and from `$boxint` and `$float`, so no
-- other arm's `ref.test` accepts one.  Each helper that reads a value's shape has an arm
-- for each type in use.  The arm tests the left operand alone: both have one type.
public export data Wide64W = Wide64W Bool Bool

-- the arms for the types in use, `$u64`'s first.
wideArmsW : Wide64W -> (String -> List String) -> List String
wideArmsW (Wide64W u64 i64) arm =
  (if u64 then arm "$u64" else []) ++ (if i64 then arm "$i64" else [])

boxed64GetW : String -> String -> String
boxed64GetW ty v =
  "(struct.get \{ty} 0 (ref.cast (ref \{ty}) (local.get \{v})))"

-- `==` for `$mdk_value_eq` / `$mdk_value_eq_num`: the payloads' bit equality.
wideEqArmsW : Wide64W -> List String
wideEqArmsW w = wideArmsW w eqArmW

eqArmW : String -> List String
eqArmW ty = [
  "    (if (ref.test (ref \{ty}) (local.get $a))",
  "      (then (return (ref.i31 (i64.eq \{boxed64GetW ty "$a"} \{boxed64GetW ty "$b"})))))",
]

-- the 3-way for `$mdk_value_cmp` / `$mdk_value_cmp_num`, into their `$ia`/`$ib`
-- i64 locals: unsigned for `$u64`, signed for `$i64`.  The ordering predicates
-- (`$mdk_value_lt`…) reach it through the 3-way, which is exact for an integer.
wideCmpArmsW : Wide64W -> List String
wideCmpArmsW w = wideArmsW w cmpArmW

cmpArmW : String -> List String
cmpArmW ty =
  let sfx = if ty == "$u64" then "u" else "s"
  [
    "    (if (ref.test (ref \{ty}) (local.get $a))",
    "      (then",
    "        (local.set $ia \{boxed64GetW ty "$a"})",
    "        (local.set $ib \{boxed64GetW ty "$b"})",
    "        (if (i64.lt_\{sfx} (local.get $ia) (local.get $ib)) (then (return (i32.const -1))))",
    "        (if (i64.gt_\{sfx} (local.get $ia) (local.get $ib)) (then (return (i32.const 1))))",
    "        (return (i32.const 0))))",
  ]

-- `+`/`-`/`*` for `$mdk_value_add`/`sub`/`mul`: the i64 op wraps modulo 2^64,
-- which is the answer read either way.
wideArithArmsW : Wide64W -> String -> List String
wideArithArmsW w instr = wideArmsW w (ty => arithArmW ty instr)

arithArmW : String -> String -> List String
arithArmW ty instr = [
  "    (if (ref.test (ref \{ty}) (local.get $a))",
  "      (then (return (struct.new \{ty} (\{instr} \{boxed64GetW ty "$a"} \{boxed64GetW ty "$b"})))))",
]

-- `/`/`%` for `$mdk_value_div`/`mod`, with the divisor guard the Int arm uses,
-- into the helper's `$vdr` local.  `uInstr` is the `$u64` operation and `sInstr`
-- the `$i64` one.
wideDivArmsW : Wide64W -> String -> String -> List String -> List String
wideDivArmsW w uInstr sInstr trap =
  wideArmsW w (ty => divArmW ty (if ty == "$u64" then uInstr else sInstr) trap)

divArmW : String -> String -> List String -> List String
divArmW ty instr trap =
  [
      "    (if (ref.test (ref \{ty}) (local.get $a))",
      "      (then",
      "        (local.set $vdr \{boxed64GetW ty "$b"})",
      "        (if (i64.eqz (local.get $vdr)) (then",
    ]
    ++ trap
    ++ [
      "        ))",
      "        (return (struct.new \{ty} (\{instr} \{boxed64GetW ty "$a"} (local.get $vdr))))))",
    ]

export
valueEqRuntimeLines : WatCall -> Wide64W -> List String
valueEqRuntimeLines callW w =
  [
      "  ;; -- layer-9 runtime-shape-dispatched `==`/`/=` (String byte-equal OR immediate identity) --",
      "  (func $mdk_value_eq (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))",
      "    ;; both operands are $str structs -> byte equality.",
      "    (if (i32.and (ref.test (ref $str) (local.get $a)) (ref.test (ref $str) (local.get $b)))",
      "      (then (return (ref.i31 (\{callW "mdk_str_eq" 2} (ref.cast (ref $str) (local.get $a)) (ref.cast (ref $str) (local.get $b)))))))",
    ]
    ++ wideEqArmsW w
    ++ [
      "    ;; A2 (poly-Eq-on-Float): two boxed $float cells have distinct identities, so the",
      "    ;; `ref.eq` fallback would report equal floats as unequal — compare f64 values.",
      "    (if (i32.and (ref.test (ref $float) (local.get $a)) (ref.test (ref $float) (local.get $b)))",
      "      (then (return (ref.i31 (f64.eq",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))",
      "    ;; otherwise immediate/struct identity (i31 Int/Bool/Char/Unit, or ctor cells).",
      "    ;; layer-17 §2.1: a >2^30 Int is a $boxint struct, so two equal large Ints have",
      "    ;; distinct identities — when either side is a $boxint compare the unboxed i64.",
      "    (if (i32.or (ref.test (ref $boxint) (local.get $a)) (ref.test (ref $boxint) (local.get $b)))",
      "      (then (return (ref.i31 (i64.eq (\{callW "mdk_unbox_int" 1} (local.get $a)) (\{callW "mdk_unbox_int" 1} (local.get $b)))))))",
      "    (ref.i31 (i32.eqz (i32.eqz (ref.eq (local.get $a) (local.get $b))))))",
      "  ;; -- layer-9 runtime-shape-dispatched ordering (String byte-order OR i31 signed) -> i32 -1/0/1 --",
      "  (func $mdk_value_cmp (param $a (ref eq)) (param $b (ref eq)) (result i32)",
      "    (local $ia i64) (local $ib i64) (local $fa f64) (local $fb f64)",
      "    (if (i32.and (ref.test (ref $str) (local.get $a)) (ref.test (ref $str) (local.get $b)))",
      "      (then (return (\{callW "mdk_str_cmp" 2} (ref.cast (ref $str) (local.get $a)) (ref.cast (ref $str) (local.get $b))))))",
      "    ;; A2 (poly-Ord-on-Float): a boxed $float operand -> f64 compare -> -1/0/1.",
      "    ;; Mirrors the arith helpers' left-operand $float discriminant.  A poly `Ord`",
      "    ;; compare (`a > b` on a Num/Ord type-var param) reaches here with $float cells;",
      "    ;; without this arm $mdk_unbox_int would ref.cast the $float to $boxint -> trap.",
      "    (if (ref.test (ref $float) (local.get $a))",
      "      (then",
      "        (local.set $fa (struct.get $float 0 (ref.cast (ref $float) (local.get $a))))",
      "        (local.set $fb (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))",
      "        (if (f64.lt (local.get $fa) (local.get $fb)) (then (return (i32.const -1))))",
      "        (if (f64.gt (local.get $fa) (local.get $fb)) (then (return (i32.const 1))))",
      "        (return (i32.const 0))))",
    ]
    ++ wideCmpArmsW w
    ++ [
      "    ;; layer-17 §2.1: Int compare over the i64 box/unbox seam (handles >2^30 boxed).",
      "    (local.set $ia (\{callW "mdk_unbox_int" 1} (local.get $a)))",
      "    (local.set $ib (\{callW "mdk_unbox_int" 1} (local.get $b)))",
      "    (if (i64.lt_s (local.get $ia) (local.get $ib)) (then (return (i32.const -1))))",
      "    (if (i64.gt_s (local.get $ia) (local.get $ib)) (then (return (i32.const 1))))",
      "    (i32.const 0))",
      -- #305 (S0): per-op IEEE relational predicates — the WasmGC peers of native's
      -- mdk_value_lt/le/gt/ge.  $mdk_value_cmp's 3-way -1/0/1 STRUCTURALLY CANNOT
      -- express NaN's unorderedness (its $float arm returns 0/EQ for an unordered
      -- pair), so lowering `<=` as `cmp <= 0` read `nan <= nan` as True.  These take
      -- the $float arm as a direct f64 predicate (f64.lt/le/gt/ge are IEEE — all
      -- FALSE at NaN, matching the monomorphic emitFloatBinRef path) and delegate
      -- every other shape to the 3-way, exact for $str/int.  Return an i31 Bool.
      "  ;; -- #305 per-op IEEE relational predicates (Float f64 pred; else 3-way) --",
      "  (func $mdk_value_lt (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))",
      "    (if (ref.test (ref $float) (local.get $a))",
      "      (then (return (ref.i31 (f64.lt",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))",
      "    (ref.i31 (i32.lt_s (\{callW "mdk_value_cmp" 2} (local.get $a) (local.get $b)) (i32.const 0))))",
      "  (func $mdk_value_le (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))",
      "    (if (ref.test (ref $float) (local.get $a))",
      "      (then (return (ref.i31 (f64.le",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))",
      "    (ref.i31 (i32.le_s (\{callW "mdk_value_cmp" 2} (local.get $a) (local.get $b)) (i32.const 0))))",
      "  (func $mdk_value_gt (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))",
      "    (if (ref.test (ref $float) (local.get $a))",
      "      (then (return (ref.i31 (f64.gt",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))",
      "    (ref.i31 (i32.gt_s (\{callW "mdk_value_cmp" 2} (local.get $a) (local.get $b)) (i32.const 0))))",
      "  (func $mdk_value_ge (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))",
      "    (if (ref.test (ref $float) (local.get $a))",
      "      (then (return (ref.i31 (f64.ge",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))",
      "    (ref.i31 (i32.ge_s (\{callW "mdk_value_cmp" 2} (local.get $a) (local.get $b)) (i32.const 0))))",
    ]

-- the lines medaka_rt.c's mdk_num_div and mdk_num_mod write
valueDivZeroTrapW : WatCall -> List String
valueDivZeroTrapW callW =
  asciiTrapBytesW callW "runtime error [\{EDivZero}]: division by zero\n"
    ++ ["        unreachable"]

valueModZeroTrapW : WatCall -> List String
valueModZeroTrapW callW =
  asciiTrapBytesW callW "runtime error [\{EModZero}]: modulo by zero\n"
    ++ ["        unreachable"]

-- Arithmetic where the operands' type is not known until run time (a `Num a`), as
-- medaka_rt.c's mdk_num_add and its peers do it: the left operand's shape chooses f64
-- arithmetic on a `$float`, or the checked Int operator the monomorphic lowering calls.
-- Each operator is a block of its own, so a program has those it uses.  `/` truncates
-- toward zero; the sign of `%` is the dividend's.
export
valueAddRuntimeLines : WatCall -> Wide64W -> List String
valueAddRuntimeLines callW w =
  [
      "  ;; -- A0 runtime value-tag-dispatched arithmetic (poly-`Num`: Int i31/$boxint OR $float) --",
      "  (func $mdk_value_add (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))",
    ]
    ++ wideArithArmsW w "i64.add"
    ++ [
      "    (if (result (ref eq)) (ref.test (ref $float) (local.get $a))",
      "      (then (struct.new $float (f64.add",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))",
      "      (else (\{callW "mdk_box_int" 1} (\{callW "mdk_int_add" 3} (\{callW "mdk_unbox_int" 1} (local.get $a)) (\{callW "mdk_unbox_int" 1} (local.get $b)) (i64.const 0))))))",
    ]

export
valueSubRuntimeLines : WatCall -> Wide64W -> List String
valueSubRuntimeLines callW w =
  [
      "  (func $mdk_value_sub (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))",
    ]
    ++ wideArithArmsW w "i64.sub"
    ++ [
      "    (if (result (ref eq)) (ref.test (ref $float) (local.get $a))",
      "      (then (struct.new $float (f64.sub",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))",
      "      (else (\{callW "mdk_box_int" 1} (\{callW "mdk_int_sub" 3} (\{callW "mdk_unbox_int" 1} (local.get $a)) (\{callW "mdk_unbox_int" 1} (local.get $b)) (i64.const 0))))))",
    ]

export
valueMulRuntimeLines : WatCall -> Wide64W -> List String
valueMulRuntimeLines callW w =
  [
      "  (func $mdk_value_mul (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))",
    ]
    ++ wideArithArmsW w "i64.mul"
    ++ [
      "    (if (result (ref eq)) (ref.test (ref $float) (local.get $a))",
      "      (then (struct.new $float (f64.mul",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))",
      "      (else (\{callW "mdk_box_int" 1} (\{callW "mdk_int_mul" 3} (\{callW "mdk_unbox_int" 1} (local.get $a)) (\{callW "mdk_unbox_int" 1} (local.get $b)) (i64.const 0))))))",
    ]

export
valueDivRuntimeLines : WatCall -> Wide64W -> List String
valueDivRuntimeLines callW w =
  let (Wide64W _ useI64) = w
  let signedDiv = if useI64 then callW "mdk_i64_div" 2 else ""
  [
      "  ;; #371: int arm guards the divisor (mirrors emitDivZeroGuard's concrete-Int",
      "  ;; guard) — stash $b's unboxed value in $vdr, trap the coded [E-DIV-ZERO] line",
      "  ;; if zero, else the checked $mdk_int_div on the stashed value (unbox once, not twice).",
      "  (func $mdk_value_div (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))",
      "    (local $vdr i64)",
    ]
    ++ wideDivArmsW w "i64.div_u" signedDiv (valueDivZeroTrapW callW)
    ++ [
      "    (if (result (ref eq)) (ref.test (ref $float) (local.get $a))",
      "      (then (struct.new $float (f64.div",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))",
      "      (else",
      "        (local.set $vdr (\{callW "mdk_unbox_int" 1} (local.get $b)))",
      "        (if (i64.eqz (local.get $vdr)) (then",
    ]
    ++ valueDivZeroTrapW callW
    ++ [
      "        ))",
      "        (\{callW "mdk_box_int" 1} (\{callW "mdk_int_div" 3} (\{callW "mdk_unbox_int" 1} (local.get $a)) (local.get $vdr) (i64.const 0))))))",
    ]

export
valueModRuntimeLines : WatCall -> Wide64W -> List String
valueModRuntimeLines callW w =
  [
      "  ;; #345 Float arm is fmod ($mdk_float_rem), NOT the old inline `a - b*trunc(a/b)`",
      "  ;; (which lost precision for large |a/b|, e.g. 1e300 % 7 -> 1e300).  Mirrors native",
      "  ;; mdk_num_mod's fmod and the monomorphic Float `%` path (emitFloatBinRef).",
      "  ;; #371: int arm guards the divisor the same way as $mdk_value_div above.",
      "  (func $mdk_value_mod (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))",
      "    (local $vdr i64)",
    ]
    ++ wideDivArmsW w "i64.rem_u" "i64.rem_s" (valueModZeroTrapW callW)
    ++ [
      "    (if (result (ref eq)) (ref.test (ref $float) (local.get $a))",
      "      (then (struct.new $float (\{callW "mdk_float_rem" 2}",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))",
      "      (else",
      "        (local.set $vdr (\{callW "mdk_unbox_int" 1} (local.get $b)))",
      "        (if (i64.eqz (local.get $vdr)) (then",
    ]
    ++ valueModZeroTrapW callW
    ++ [
      "        ))",
      "        (\{callW "mdk_box_int" 1} (i64.rem_s (\{callW "mdk_unbox_int" 1} (local.get $a)) (local.get $vdr))))))",
    ]

-- `==` and the ordering operators over a `Num a`: `$float` or Int, and never a string
export
valueCmpNumRuntimeLines : WatCall -> Wide64W -> List String
valueCmpNumRuntimeLines callW w =
  [
      "  ;; -- A1 poly-`Ord`/`Eq`-on-Float, NUM-ONLY (no $str): $float f64-eq/cmp else i64 --",
      "  (func $mdk_value_eq_num (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))",
    ]
    ++ wideEqArmsW w
    ++ [
      "    (if (ref.test (ref $float) (local.get $a))",
      "      (then (return (ref.i31 (f64.eq",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))",
      "    (ref.i31 (i64.eq (\{callW "mdk_unbox_int" 1} (local.get $a)) (\{callW "mdk_unbox_int" 1} (local.get $b)))))",
      "  (func $mdk_value_cmp_num (param $a (ref eq)) (param $b (ref eq)) (result i32)",
      "    (local $fa f64) (local $fb f64) (local $ia i64) (local $ib i64)",
      "    (if (ref.test (ref $float) (local.get $a))",
      "      (then",
      "        (local.set $fa (struct.get $float 0 (ref.cast (ref $float) (local.get $a))))",
      "        (local.set $fb (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))",
      "        (if (f64.lt (local.get $fa) (local.get $fb)) (then (return (i32.const -1))))",
      "        (if (f64.gt (local.get $fa) (local.get $fb)) (then (return (i32.const 1))))",
      "        (return (i32.const 0))))",
    ]
    ++ wideCmpArmsW w
    ++ [
      "    (local.set $ia (\{callW "mdk_unbox_int" 1} (local.get $a)))",
      "    (local.set $ib (\{callW "mdk_unbox_int" 1} (local.get $b)))",
      "    (if (i64.lt_s (local.get $ia) (local.get $ib)) (then (return (i32.const -1))))",
      "    (if (i64.gt_s (local.get $ia) (local.get $ib)) (then (return (i32.const 1))))",
      "    (i32.const 0))",
      -- #305: the num-only peers of $mdk_value_lt/le/gt/ge (same law, no $str) —
      -- IEEE f64 predicate on a $float operand, else the exact int 3-way.
      "  (func $mdk_value_lt_num (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))",
      "    (if (ref.test (ref $float) (local.get $a))",
      "      (then (return (ref.i31 (f64.lt",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))",
      "    (ref.i31 (i32.lt_s (\{callW "mdk_value_cmp_num" 2} (local.get $a) (local.get $b)) (i32.const 0))))",
      "  (func $mdk_value_le_num (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))",
      "    (if (ref.test (ref $float) (local.get $a))",
      "      (then (return (ref.i31 (f64.le",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))",
      "    (ref.i31 (i32.le_s (\{callW "mdk_value_cmp_num" 2} (local.get $a) (local.get $b)) (i32.const 0))))",
      "  (func $mdk_value_gt_num (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))",
      "    (if (ref.test (ref $float) (local.get $a))",
      "      (then (return (ref.i31 (f64.gt",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))",
      "    (ref.i31 (i32.gt_s (\{callW "mdk_value_cmp_num" 2} (local.get $a) (local.get $b)) (i32.const 0))))",
      "  (func $mdk_value_ge_num (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))",
      "    (if (ref.test (ref $float) (local.get $a))",
      "      (then (return (ref.i31 (f64.ge",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))",
      "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))",
      "    (ref.i31 (i32.ge_s (\{callW "mdk_value_cmp_num" 2} (local.get $a) (local.get $b)) (i32.const 0))))",
    ]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "WatCall" false) (mem "asciiTrapBytesW" false))))
(DTypeSig true "appendRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "appendRuntimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; ── W13 runtime-dispatched `++` (String concat OR List append) ──")) (ELit (LString "  ;; List append is ITERATIVE (destination-passing over the mut $C_Cons tail),")) (ELit (LString "  ;; mirroring the native mdk_list_append: walk `a` head-first, struct.new each")) (ELit (LString "  ;; result cell with a placeholder i31 tail, struct.set it into the previous")) (ELit (LString "  ;; cell's mut tail, and after the loop point the final tail at `b`.  O(1) extra")) (ELit (LString "  ;; space, no self-recursion → no wasm-stack growth proportional to length(a).")) (ELit (LString "  (func $mdk_append (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (local $cell (ref $C_Cons))")) (ELit (LString "    (local $result (ref eq))")) (ELit (LString "    (local $dest (ref $C_Cons))")) (ELit (LString "    (local $new (ref $C_Cons))")) (ELit (LString "    ;; String `++`: left is a $str struct → byte concat.")) (ELit (LString "    (if (ref.test (ref $str) (local.get $a))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (return (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_str_append"))) (ELit (LInt 2))))) (ELit (LString " (ref.cast (ref $str) (local.get $a)) (ref.cast (ref $str) (local.get $b))))))"))) (ELit (LString "    ;; List `++`: a Nil (non-$C_Cons) left → b unchanged.")) (ELit (LString "    (if (i32.eqz (ref.test (ref $C_Cons) (local.get $a)))")) (ELit (LString "      (then (return (local.get $b))))")) (ELit (LString "    ;; First cell: copy head(a), placeholder i31 tail (overwritten before any read).")) (ELit (LString "    (local.set $cell (ref.cast (ref $C_Cons) (local.get $a)))")) (ELit (LString "    (local.set $dest (struct.new $C_Cons (i32.const 0)")) (ELit (LString "      (struct.get $C_Cons 1 (local.get $cell)) (ref.i31 (i32.const 0))))")) (ELit (LString "    (local.set $result (local.get $dest))")) (ELit (LString "    ;; Walk the rest of `a`, appending a fresh cell into the previous mut tail.")) (ELit (LString "    (block $done")) (ELit (LString "      (loop $l")) (ELit (LString "        ;; If tail(cell) is not a Cons (i.e. Nil), we are done.")) (ELit (LString "        (br_if $done (i32.eqz (ref.test (ref $C_Cons)")) (ELit (LString "          (struct.get $C_Cons 2 (local.get $cell)))))")) (ELit (LString "        (local.set $cell (ref.cast (ref $C_Cons)")) (ELit (LString "          (struct.get $C_Cons 2 (local.get $cell))))")) (ELit (LString "        (local.set $new (struct.new $C_Cons (i32.const 0)")) (ELit (LString "          (struct.get $C_Cons 1 (local.get $cell)) (ref.i31 (i32.const 0))))")) (ELit (LString "        (struct.set $C_Cons 2 (local.get $dest) (local.get $new))")) (ELit (LString "        (local.set $dest (local.get $new))")) (ELit (LString "        (br $l)))")) (ELit (LString "    ;; Final tail → b (sharing it, not copying).")) (ELit (LString "    (struct.set $C_Cons 2 (local.get $dest) (local.get $b))")) (ELit (LString "    (local.get $result))"))))
(DData Public "Wide64W" () ((variant "Wide64W" (ConPos (TyCon "Bool") (TyCon "Bool")))) ())
(DTypeSig false "wideArmsW" (TyFun (TyCon "Wide64W") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wideArmsW" ((PCon "Wide64W" (PVar "u64") (PVar "i64")) (PVar "arm")) (EBinOp "++" (EIf (EVar "u64") (EApp (EVar "arm") (ELit (LString "$u64"))) (EListLit)) (EIf (EVar "i64") (EApp (EVar "arm") (ELit (LString "$i64"))) (EListLit))))
(DTypeSig false "boxed64GetW" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "boxed64GetW" ((PVar "ty") (PVar "v")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(struct.get ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " 0 (ref.cast (ref "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ") (local.get "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ")))"))))
(DTypeSig false "wideEqArmsW" (TyFun (TyCon "Wide64W") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "wideEqArmsW" ((PVar "w")) (EApp (EApp (EVar "wideArmsW") (EVar "w")) (EVar "eqArmW")))
(DTypeSig false "eqArmW" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "eqArmW" ((PVar "ty")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (ref.test (ref ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ") (local.get $a))"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (return (ref.i31 (i64.eq ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "boxed64GetW") (EVar "ty")) (ELit (LString "$a"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "boxed64GetW") (EVar "ty")) (ELit (LString "$b"))))) (ELit (LString ")))))")))))
(DTypeSig false "wideCmpArmsW" (TyFun (TyCon "Wide64W") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "wideCmpArmsW" ((PVar "w")) (EApp (EApp (EVar "wideArmsW") (EVar "w")) (EVar "cmpArmW")))
(DTypeSig false "cmpArmW" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "cmpArmW" ((PVar "ty")) (EBlock (DoLet false false (PVar "sfx") (EIf (EBinOp "==" (EVar "ty") (ELit (LString "$u64"))) (ELit (LString "u")) (ELit (LString "s")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (ref.test (ref ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ") (local.get $a))"))) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (local.set $ia ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "boxed64GetW") (EVar "ty")) (ELit (LString "$a"))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (local.set $ib ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "boxed64GetW") (EVar "ty")) (ELit (LString "$b"))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (if (i64.lt_")) (EApp (EVar "$core.display") (EVar "sfx"))) (ELit (LString " (local.get $ia) (local.get $ib)) (then (return (i32.const -1))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (if (i64.gt_")) (EApp (EVar "$core.display") (EVar "sfx"))) (ELit (LString " (local.get $ia) (local.get $ib)) (then (return (i32.const 1))))"))) (ELit (LString "        (return (i32.const 0))))"))))))
(DTypeSig false "wideArithArmsW" (TyFun (TyCon "Wide64W") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wideArithArmsW" ((PVar "w") (PVar "instr")) (EApp (EApp (EVar "wideArmsW") (EVar "w")) (ELam ((PVar "ty")) (EApp (EApp (EVar "arithArmW") (EVar "ty")) (EVar "instr")))))
(DTypeSig false "arithArmW" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "arithArmW" ((PVar "ty") (PVar "instr")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (ref.test (ref ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ") (local.get $a))"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (return (struct.new ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "instr"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "boxed64GetW") (EVar "ty")) (ELit (LString "$a"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "boxed64GetW") (EVar "ty")) (ELit (LString "$b"))))) (ELit (LString ")))))")))))
(DTypeSig false "wideDivArmsW" (TyFun (TyCon "Wide64W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "wideDivArmsW" ((PVar "w") (PVar "uInstr") (PVar "sInstr") (PVar "trap")) (EApp (EApp (EVar "wideArmsW") (EVar "w")) (ELam ((PVar "ty")) (EApp (EApp (EApp (EVar "divArmW") (EVar "ty")) (EIf (EBinOp "==" (EVar "ty") (ELit (LString "$u64"))) (EVar "uInstr") (EVar "sInstr"))) (EVar "trap")))))
(DTypeSig false "divArmW" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "divArmW" ((PVar "ty") (PVar "instr") (PVar "trap")) (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (ref.test (ref ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ") (local.get $a))"))) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (local.set $vdr ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "boxed64GetW") (EVar "ty")) (ELit (LString "$b"))))) (ELit (LString ")"))) (ELit (LString "        (if (i64.eqz (local.get $vdr)) (then"))) (EVar "trap")) (EListLit (ELit (LString "        ))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (return (struct.new ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "instr"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "boxed64GetW") (EVar "ty")) (ELit (LString "$a"))))) (ELit (LString " (local.get $vdr))))))"))))))
(DTypeSig true "valueEqRuntimeLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "Wide64W") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "valueEqRuntimeLines" ((PVar "callW") (PVar "w")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  ;; -- layer-9 runtime-shape-dispatched `==`/`/=` (String byte-equal OR immediate identity) --")) (ELit (LString "  (func $mdk_value_eq (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    ;; both operands are $str structs -> byte equality.")) (ELit (LString "    (if (i32.and (ref.test (ref $str) (local.get $a)) (ref.test (ref $str) (local.get $b)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (return (ref.i31 (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_str_eq"))) (ELit (LInt 2))))) (ELit (LString " (ref.cast (ref $str) (local.get $a)) (ref.cast (ref $str) (local.get $b)))))))")))) (EApp (EVar "wideEqArmsW") (EVar "w"))) (EListLit (ELit (LString "    ;; A2 (poly-Eq-on-Float): two boxed $float cells have distinct identities, so the")) (ELit (LString "    ;; `ref.eq` fallback would report equal floats as unequal — compare f64 values.")) (ELit (LString "    (if (i32.and (ref.test (ref $float) (local.get $a)) (ref.test (ref $float) (local.get $b)))")) (ELit (LString "      (then (return (ref.i31 (f64.eq")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (ELit (LString "    ;; otherwise immediate/struct identity (i31 Int/Bool/Char/Unit, or ctor cells).")) (ELit (LString "    ;; layer-17 §2.1: a >2^30 Int is a $boxint struct, so two equal large Ints have")) (ELit (LString "    ;; distinct identities — when either side is a $boxint compare the unboxed i64.")) (ELit (LString "    (if (i32.or (ref.test (ref $boxint) (local.get $a)) (ref.test (ref $boxint) (local.get $b)))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (return (ref.i31 (i64.eq (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)) ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b)))))))"))) (ELit (LString "    (ref.i31 (i32.eqz (i32.eqz (ref.eq (local.get $a) (local.get $b))))))")) (ELit (LString "  ;; -- layer-9 runtime-shape-dispatched ordering (String byte-order OR i31 signed) -> i32 -1/0/1 --")) (ELit (LString "  (func $mdk_value_cmp (param $a (ref eq)) (param $b (ref eq)) (result i32)")) (ELit (LString "    (local $ia i64) (local $ib i64) (local $fa f64) (local $fb f64)")) (ELit (LString "    (if (i32.and (ref.test (ref $str) (local.get $a)) (ref.test (ref $str) (local.get $b)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (return (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_str_cmp"))) (ELit (LInt 2))))) (ELit (LString " (ref.cast (ref $str) (local.get $a)) (ref.cast (ref $str) (local.get $b))))))"))) (ELit (LString "    ;; A2 (poly-Ord-on-Float): a boxed $float operand -> f64 compare -> -1/0/1.")) (ELit (LString "    ;; Mirrors the arith helpers' left-operand $float discriminant.  A poly `Ord`")) (ELit (LString "    ;; compare (`a > b` on a Num/Ord type-var param) reaches here with $float cells;")) (ELit (LString "    ;; without this arm $mdk_unbox_int would ref.cast the $float to $boxint -> trap.")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then")) (ELit (LString "        (local.set $fa (struct.get $float 0 (ref.cast (ref $float) (local.get $a))))")) (ELit (LString "        (local.set $fb (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))")) (ELit (LString "        (if (f64.lt (local.get $fa) (local.get $fb)) (then (return (i32.const -1))))")) (ELit (LString "        (if (f64.gt (local.get $fa) (local.get $fb)) (then (return (i32.const 1))))")) (ELit (LString "        (return (i32.const 0))))")))) (EApp (EVar "wideCmpArmsW") (EVar "w"))) (EListLit (ELit (LString "    ;; layer-17 §2.1: Int compare over the i64 box/unbox seam (handles >2^30 boxed).")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $ia (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $ib (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b)))"))) (ELit (LString "    (if (i64.lt_s (local.get $ia) (local.get $ib)) (then (return (i32.const -1))))")) (ELit (LString "    (if (i64.gt_s (local.get $ia) (local.get $ib)) (then (return (i32.const 1))))")) (ELit (LString "    (i32.const 0))")) (ELit (LString "  ;; -- #305 per-op IEEE relational predicates (Float f64 pred; else 3-way) --")) (ELit (LString "  (func $mdk_value_lt (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (return (ref.i31 (f64.lt")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (ref.i31 (i32.lt_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_value_cmp"))) (ELit (LInt 2))))) (ELit (LString " (local.get $a) (local.get $b)) (i32.const 0))))"))) (ELit (LString "  (func $mdk_value_le (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (return (ref.i31 (f64.le")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (ref.i31 (i32.le_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_value_cmp"))) (ELit (LInt 2))))) (ELit (LString " (local.get $a) (local.get $b)) (i32.const 0))))"))) (ELit (LString "  (func $mdk_value_gt (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (return (ref.i31 (f64.gt")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (ref.i31 (i32.gt_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_value_cmp"))) (ELit (LInt 2))))) (ELit (LString " (local.get $a) (local.get $b)) (i32.const 0))))"))) (ELit (LString "  (func $mdk_value_ge (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (return (ref.i31 (f64.ge")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (ref.i31 (i32.ge_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_value_cmp"))) (ELit (LInt 2))))) (ELit (LString " (local.get $a) (local.get $b)) (i32.const 0))))"))))))
(DTypeSig false "valueDivZeroTrapW" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "valueDivZeroTrapW" ((PVar "callW")) (EBinOp "++" (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "EDivZero"))) (ELit (LString "]: division by zero\n")))) (EListLit (ELit (LString "        unreachable")))))
(DTypeSig false "valueModZeroTrapW" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "valueModZeroTrapW" ((PVar "callW")) (EBinOp "++" (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "EModZero"))) (ELit (LString "]: modulo by zero\n")))) (EListLit (ELit (LString "        unreachable")))))
(DTypeSig true "valueAddRuntimeLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "Wide64W") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "valueAddRuntimeLines" ((PVar "callW") (PVar "w")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  ;; -- A0 runtime value-tag-dispatched arithmetic (poly-`Num`: Int i31/$boxint OR $float) --")) (ELit (LString "  (func $mdk_value_add (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))"))) (EApp (EApp (EVar "wideArithArmsW") (EVar "w")) (ELit (LString "i64.add")))) (EListLit (ELit (LString "    (if (result (ref eq)) (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (struct.new $float (f64.add")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_int_add"))) (ELit (LInt 3))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)) ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b)) (i64.const 0))))))"))))))
(DTypeSig true "valueSubRuntimeLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "Wide64W") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "valueSubRuntimeLines" ((PVar "callW") (PVar "w")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  (func $mdk_value_sub (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))"))) (EApp (EApp (EVar "wideArithArmsW") (EVar "w")) (ELit (LString "i64.sub")))) (EListLit (ELit (LString "    (if (result (ref eq)) (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (struct.new $float (f64.sub")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_int_sub"))) (ELit (LInt 3))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)) ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b)) (i64.const 0))))))"))))))
(DTypeSig true "valueMulRuntimeLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "Wide64W") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "valueMulRuntimeLines" ((PVar "callW") (PVar "w")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  (func $mdk_value_mul (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))"))) (EApp (EApp (EVar "wideArithArmsW") (EVar "w")) (ELit (LString "i64.mul")))) (EListLit (ELit (LString "    (if (result (ref eq)) (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (struct.new $float (f64.mul")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_int_mul"))) (ELit (LInt 3))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)) ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b)) (i64.const 0))))))"))))))
(DTypeSig true "valueDivRuntimeLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "Wide64W") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "valueDivRuntimeLines" ((PVar "callW") (PVar "w")) (EBlock (DoLet false false (PCon "Wide64W" PWild (PVar "useI64")) (EVar "w")) (DoLet false false (PVar "signedDiv") (EIf (EVar "useI64") (EApp (EApp (EVar "callW") (ELit (LString "mdk_i64_div"))) (ELit (LInt 2))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  ;; #371: int arm guards the divisor (mirrors emitDivZeroGuard's concrete-Int")) (ELit (LString "  ;; guard) — stash $b's unboxed value in $vdr, trap the coded [E-DIV-ZERO] line")) (ELit (LString "  ;; if zero, else the checked $mdk_int_div on the stashed value (unbox once, not twice).")) (ELit (LString "  (func $mdk_value_div (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (local $vdr i64)"))) (EApp (EApp (EApp (EApp (EVar "wideDivArmsW") (EVar "w")) (ELit (LString "i64.div_u"))) (EVar "signedDiv")) (EApp (EVar "valueDivZeroTrapW") (EVar "callW")))) (EListLit (ELit (LString "    (if (result (ref eq)) (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (struct.new $float (f64.div")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))")) (ELit (LString "      (else")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (local.set $vdr (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b)))"))) (ELit (LString "        (if (i64.eqz (local.get $vdr)) (then")))) (EApp (EVar "valueDivZeroTrapW") (EVar "callW"))) (EListLit (ELit (LString "        ))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_int_div"))) (ELit (LInt 3))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)) (local.get $vdr) (i64.const 0))))))"))))))))
(DTypeSig true "valueModRuntimeLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "Wide64W") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "valueModRuntimeLines" ((PVar "callW") (PVar "w")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  ;; #345 Float arm is fmod ($mdk_float_rem), NOT the old inline `a - b*trunc(a/b)`")) (ELit (LString "  ;; (which lost precision for large |a/b|, e.g. 1e300 % 7 -> 1e300).  Mirrors native")) (ELit (LString "  ;; mdk_num_mod's fmod and the monomorphic Float `%` path (emitFloatBinRef).")) (ELit (LString "  ;; #371: int arm guards the divisor the same way as $mdk_value_div above.")) (ELit (LString "  (func $mdk_value_mod (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (local $vdr i64)"))) (EApp (EApp (EApp (EApp (EVar "wideDivArmsW") (EVar "w")) (ELit (LString "i64.rem_u"))) (ELit (LString "i64.rem_s"))) (EApp (EVar "valueModZeroTrapW") (EVar "callW")))) (EListLit (ELit (LString "    (if (result (ref eq)) (ref.test (ref $float) (local.get $a))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $float (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_float_rem"))) (ELit (LInt 2))))) (ELit (LString ""))) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))")) (ELit (LString "      (else")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (local.set $vdr (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b)))"))) (ELit (LString "        (if (i64.eqz (local.get $vdr)) (then")))) (EApp (EVar "valueModZeroTrapW") (EVar "callW"))) (EListLit (ELit (LString "        ))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " (i64.rem_s ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)) (local.get $vdr))))))"))))))
(DTypeSig true "valueCmpNumRuntimeLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "Wide64W") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "valueCmpNumRuntimeLines" ((PVar "callW") (PVar "w")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  ;; -- A1 poly-`Ord`/`Eq`-on-Float, NUM-ONLY (no $str): $float f64-eq/cmp else i64 --")) (ELit (LString "  (func $mdk_value_eq_num (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))"))) (EApp (EVar "wideEqArmsW") (EVar "w"))) (EListLit (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (return (ref.i31 (f64.eq")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (ref.i31 (i64.eq (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)) ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b)))))"))) (ELit (LString "  (func $mdk_value_cmp_num (param $a (ref eq)) (param $b (ref eq)) (result i32)")) (ELit (LString "    (local $fa f64) (local $fb f64) (local $ia i64) (local $ib i64)")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then")) (ELit (LString "        (local.set $fa (struct.get $float 0 (ref.cast (ref $float) (local.get $a))))")) (ELit (LString "        (local.set $fb (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))")) (ELit (LString "        (if (f64.lt (local.get $fa) (local.get $fb)) (then (return (i32.const -1))))")) (ELit (LString "        (if (f64.gt (local.get $fa) (local.get $fb)) (then (return (i32.const 1))))")) (ELit (LString "        (return (i32.const 0))))")))) (EApp (EVar "wideCmpArmsW") (EVar "w"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $ia (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $ib (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b)))"))) (ELit (LString "    (if (i64.lt_s (local.get $ia) (local.get $ib)) (then (return (i32.const -1))))")) (ELit (LString "    (if (i64.gt_s (local.get $ia) (local.get $ib)) (then (return (i32.const 1))))")) (ELit (LString "    (i32.const 0))")) (ELit (LString "  (func $mdk_value_lt_num (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (return (ref.i31 (f64.lt")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (ref.i31 (i32.lt_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_value_cmp_num"))) (ELit (LInt 2))))) (ELit (LString " (local.get $a) (local.get $b)) (i32.const 0))))"))) (ELit (LString "  (func $mdk_value_le_num (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (return (ref.i31 (f64.le")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (ref.i31 (i32.le_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_value_cmp_num"))) (ELit (LInt 2))))) (ELit (LString " (local.get $a) (local.get $b)) (i32.const 0))))"))) (ELit (LString "  (func $mdk_value_gt_num (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (return (ref.i31 (f64.gt")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (ref.i31 (i32.gt_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_value_cmp_num"))) (ELit (LInt 2))))) (ELit (LString " (local.get $a) (local.get $b)) (i32.const 0))))"))) (ELit (LString "  (func $mdk_value_ge_num (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (return (ref.i31 (f64.ge")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (ref.i31 (i32.ge_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_value_cmp_num"))) (ELit (LInt 2))))) (ELit (LString " (local.get $a) (local.get $b)) (i32.const 0))))"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "WatCall" false) (mem "asciiTrapBytesW" false))))
(DTypeSig true "appendRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "appendRuntimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; ── W13 runtime-dispatched `++` (String concat OR List append) ──")) (ELit (LString "  ;; List append is ITERATIVE (destination-passing over the mut $C_Cons tail),")) (ELit (LString "  ;; mirroring the native mdk_list_append: walk `a` head-first, struct.new each")) (ELit (LString "  ;; result cell with a placeholder i31 tail, struct.set it into the previous")) (ELit (LString "  ;; cell's mut tail, and after the loop point the final tail at `b`.  O(1) extra")) (ELit (LString "  ;; space, no self-recursion → no wasm-stack growth proportional to length(a).")) (ELit (LString "  (func $mdk_append (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (local $cell (ref $C_Cons))")) (ELit (LString "    (local $result (ref eq))")) (ELit (LString "    (local $dest (ref $C_Cons))")) (ELit (LString "    (local $new (ref $C_Cons))")) (ELit (LString "    ;; String `++`: left is a $str struct → byte concat.")) (ELit (LString "    (if (ref.test (ref $str) (local.get $a))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (return (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_str_append"))) (ELit (LInt 2))))) (ELit (LString " (ref.cast (ref $str) (local.get $a)) (ref.cast (ref $str) (local.get $b))))))"))) (ELit (LString "    ;; List `++`: a Nil (non-$C_Cons) left → b unchanged.")) (ELit (LString "    (if (i32.eqz (ref.test (ref $C_Cons) (local.get $a)))")) (ELit (LString "      (then (return (local.get $b))))")) (ELit (LString "    ;; First cell: copy head(a), placeholder i31 tail (overwritten before any read).")) (ELit (LString "    (local.set $cell (ref.cast (ref $C_Cons) (local.get $a)))")) (ELit (LString "    (local.set $dest (struct.new $C_Cons (i32.const 0)")) (ELit (LString "      (struct.get $C_Cons 1 (local.get $cell)) (ref.i31 (i32.const 0))))")) (ELit (LString "    (local.set $result (local.get $dest))")) (ELit (LString "    ;; Walk the rest of `a`, appending a fresh cell into the previous mut tail.")) (ELit (LString "    (block $done")) (ELit (LString "      (loop $l")) (ELit (LString "        ;; If tail(cell) is not a Cons (i.e. Nil), we are done.")) (ELit (LString "        (br_if $done (i32.eqz (ref.test (ref $C_Cons)")) (ELit (LString "          (struct.get $C_Cons 2 (local.get $cell)))))")) (ELit (LString "        (local.set $cell (ref.cast (ref $C_Cons)")) (ELit (LString "          (struct.get $C_Cons 2 (local.get $cell))))")) (ELit (LString "        (local.set $new (struct.new $C_Cons (i32.const 0)")) (ELit (LString "          (struct.get $C_Cons 1 (local.get $cell)) (ref.i31 (i32.const 0))))")) (ELit (LString "        (struct.set $C_Cons 2 (local.get $dest) (local.get $new))")) (ELit (LString "        (local.set $dest (local.get $new))")) (ELit (LString "        (br $l)))")) (ELit (LString "    ;; Final tail → b (sharing it, not copying).")) (ELit (LString "    (struct.set $C_Cons 2 (local.get $dest) (local.get $b))")) (ELit (LString "    (local.get $result))"))))
(DData Public "Wide64W" () ((variant "Wide64W" (ConPos (TyCon "Bool") (TyCon "Bool")))) ())
(DTypeSig false "wideArmsW" (TyFun (TyCon "Wide64W") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wideArmsW" ((PCon "Wide64W" (PVar "u64") (PVar "i64")) (PVar "arm")) (EBinOp "++" (EIf (EVar "u64") (EApp (EVar "arm") (ELit (LString "$u64"))) (EListLit)) (EIf (EVar "i64") (EApp (EVar "arm") (ELit (LString "$i64"))) (EListLit))))
(DTypeSig false "boxed64GetW" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "boxed64GetW" ((PVar "ty") (PVar "v")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(struct.get ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " 0 (ref.cast (ref "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ") (local.get "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ")))"))))
(DTypeSig false "wideEqArmsW" (TyFun (TyCon "Wide64W") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "wideEqArmsW" ((PVar "w")) (EApp (EApp (EVar "wideArmsW") (EVar "w")) (EVar "eqArmW")))
(DTypeSig false "eqArmW" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "eqArmW" ((PVar "ty")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (ref.test (ref ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ") (local.get $a))"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (return (ref.i31 (i64.eq ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "boxed64GetW") (EVar "ty")) (ELit (LString "$a"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "boxed64GetW") (EVar "ty")) (ELit (LString "$b"))))) (ELit (LString ")))))")))))
(DTypeSig false "wideCmpArmsW" (TyFun (TyCon "Wide64W") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "wideCmpArmsW" ((PVar "w")) (EApp (EApp (EVar "wideArmsW") (EVar "w")) (EVar "cmpArmW")))
(DTypeSig false "cmpArmW" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "cmpArmW" ((PVar "ty")) (EBlock (DoLet false false (PVar "sfx") (EIf (EBinOp "==" (EVar "ty") (ELit (LString "$u64"))) (ELit (LString "u")) (ELit (LString "s")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (ref.test (ref ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ") (local.get $a))"))) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (local.set $ia ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "boxed64GetW") (EVar "ty")) (ELit (LString "$a"))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (local.set $ib ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "boxed64GetW") (EVar "ty")) (ELit (LString "$b"))))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (if (i64.lt_")) (EApp (EVar "$core.display") (EVar "sfx"))) (ELit (LString " (local.get $ia) (local.get $ib)) (then (return (i32.const -1))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (if (i64.gt_")) (EApp (EVar "$core.display") (EVar "sfx"))) (ELit (LString " (local.get $ia) (local.get $ib)) (then (return (i32.const 1))))"))) (ELit (LString "        (return (i32.const 0))))"))))))
(DTypeSig false "wideArithArmsW" (TyFun (TyCon "Wide64W") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wideArithArmsW" ((PVar "w") (PVar "instr")) (EApp (EApp (EVar "wideArmsW") (EVar "w")) (ELam ((PVar "ty")) (EApp (EApp (EVar "arithArmW") (EVar "ty")) (EVar "instr")))))
(DTypeSig false "arithArmW" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "arithArmW" ((PVar "ty") (PVar "instr")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (ref.test (ref ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ") (local.get $a))"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (return (struct.new ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "instr"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "boxed64GetW") (EVar "ty")) (ELit (LString "$a"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "boxed64GetW") (EVar "ty")) (ELit (LString "$b"))))) (ELit (LString ")))))")))))
(DTypeSig false "wideDivArmsW" (TyFun (TyCon "Wide64W") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "wideDivArmsW" ((PVar "w") (PVar "uInstr") (PVar "sInstr") (PVar "trap")) (EApp (EApp (EVar "wideArmsW") (EVar "w")) (ELam ((PVar "ty")) (EApp (EApp (EApp (EVar "divArmW") (EVar "ty")) (EIf (EBinOp "==" (EVar "ty") (ELit (LString "$u64"))) (EVar "uInstr") (EVar "sInstr"))) (EVar "trap")))))
(DTypeSig false "divArmW" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "divArmW" ((PVar "ty") (PVar "instr") (PVar "trap")) (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (ref.test (ref ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ") (local.get $a))"))) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (local.set $vdr ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "boxed64GetW") (EVar "ty")) (ELit (LString "$b"))))) (ELit (LString ")"))) (ELit (LString "        (if (i64.eqz (local.get $vdr)) (then"))) (EVar "trap")) (EListLit (ELit (LString "        ))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (return (struct.new ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "instr"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "boxed64GetW") (EVar "ty")) (ELit (LString "$a"))))) (ELit (LString " (local.get $vdr))))))"))))))
(DTypeSig true "valueEqRuntimeLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "Wide64W") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "valueEqRuntimeLines" ((PVar "callW") (PVar "w")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  ;; -- layer-9 runtime-shape-dispatched `==`/`/=` (String byte-equal OR immediate identity) --")) (ELit (LString "  (func $mdk_value_eq (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    ;; both operands are $str structs -> byte equality.")) (ELit (LString "    (if (i32.and (ref.test (ref $str) (local.get $a)) (ref.test (ref $str) (local.get $b)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (return (ref.i31 (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_str_eq"))) (ELit (LInt 2))))) (ELit (LString " (ref.cast (ref $str) (local.get $a)) (ref.cast (ref $str) (local.get $b)))))))")))) (EApp (EVar "wideEqArmsW") (EVar "w"))) (EListLit (ELit (LString "    ;; A2 (poly-Eq-on-Float): two boxed $float cells have distinct identities, so the")) (ELit (LString "    ;; `ref.eq` fallback would report equal floats as unequal — compare f64 values.")) (ELit (LString "    (if (i32.and (ref.test (ref $float) (local.get $a)) (ref.test (ref $float) (local.get $b)))")) (ELit (LString "      (then (return (ref.i31 (f64.eq")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (ELit (LString "    ;; otherwise immediate/struct identity (i31 Int/Bool/Char/Unit, or ctor cells).")) (ELit (LString "    ;; layer-17 §2.1: a >2^30 Int is a $boxint struct, so two equal large Ints have")) (ELit (LString "    ;; distinct identities — when either side is a $boxint compare the unboxed i64.")) (ELit (LString "    (if (i32.or (ref.test (ref $boxint) (local.get $a)) (ref.test (ref $boxint) (local.get $b)))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (return (ref.i31 (i64.eq (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)) ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b)))))))"))) (ELit (LString "    (ref.i31 (i32.eqz (i32.eqz (ref.eq (local.get $a) (local.get $b))))))")) (ELit (LString "  ;; -- layer-9 runtime-shape-dispatched ordering (String byte-order OR i31 signed) -> i32 -1/0/1 --")) (ELit (LString "  (func $mdk_value_cmp (param $a (ref eq)) (param $b (ref eq)) (result i32)")) (ELit (LString "    (local $ia i64) (local $ib i64) (local $fa f64) (local $fb f64)")) (ELit (LString "    (if (i32.and (ref.test (ref $str) (local.get $a)) (ref.test (ref $str) (local.get $b)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (return (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_str_cmp"))) (ELit (LInt 2))))) (ELit (LString " (ref.cast (ref $str) (local.get $a)) (ref.cast (ref $str) (local.get $b))))))"))) (ELit (LString "    ;; A2 (poly-Ord-on-Float): a boxed $float operand -> f64 compare -> -1/0/1.")) (ELit (LString "    ;; Mirrors the arith helpers' left-operand $float discriminant.  A poly `Ord`")) (ELit (LString "    ;; compare (`a > b` on a Num/Ord type-var param) reaches here with $float cells;")) (ELit (LString "    ;; without this arm $mdk_unbox_int would ref.cast the $float to $boxint -> trap.")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then")) (ELit (LString "        (local.set $fa (struct.get $float 0 (ref.cast (ref $float) (local.get $a))))")) (ELit (LString "        (local.set $fb (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))")) (ELit (LString "        (if (f64.lt (local.get $fa) (local.get $fb)) (then (return (i32.const -1))))")) (ELit (LString "        (if (f64.gt (local.get $fa) (local.get $fb)) (then (return (i32.const 1))))")) (ELit (LString "        (return (i32.const 0))))")))) (EApp (EVar "wideCmpArmsW") (EVar "w"))) (EListLit (ELit (LString "    ;; layer-17 §2.1: Int compare over the i64 box/unbox seam (handles >2^30 boxed).")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $ia (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $ib (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b)))"))) (ELit (LString "    (if (i64.lt_s (local.get $ia) (local.get $ib)) (then (return (i32.const -1))))")) (ELit (LString "    (if (i64.gt_s (local.get $ia) (local.get $ib)) (then (return (i32.const 1))))")) (ELit (LString "    (i32.const 0))")) (ELit (LString "  ;; -- #305 per-op IEEE relational predicates (Float f64 pred; else 3-way) --")) (ELit (LString "  (func $mdk_value_lt (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (return (ref.i31 (f64.lt")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (ref.i31 (i32.lt_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_value_cmp"))) (ELit (LInt 2))))) (ELit (LString " (local.get $a) (local.get $b)) (i32.const 0))))"))) (ELit (LString "  (func $mdk_value_le (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (return (ref.i31 (f64.le")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (ref.i31 (i32.le_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_value_cmp"))) (ELit (LInt 2))))) (ELit (LString " (local.get $a) (local.get $b)) (i32.const 0))))"))) (ELit (LString "  (func $mdk_value_gt (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (return (ref.i31 (f64.gt")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (ref.i31 (i32.gt_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_value_cmp"))) (ELit (LInt 2))))) (ELit (LString " (local.get $a) (local.get $b)) (i32.const 0))))"))) (ELit (LString "  (func $mdk_value_ge (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (return (ref.i31 (f64.ge")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (ref.i31 (i32.ge_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_value_cmp"))) (ELit (LInt 2))))) (ELit (LString " (local.get $a) (local.get $b)) (i32.const 0))))"))))))
(DTypeSig false "valueDivZeroTrapW" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "valueDivZeroTrapW" ((PVar "callW")) (EBinOp "++" (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "EDivZero"))) (ELit (LString "]: division by zero\n")))) (EListLit (ELit (LString "        unreachable")))))
(DTypeSig false "valueModZeroTrapW" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "valueModZeroTrapW" ((PVar "callW")) (EBinOp "++" (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "EModZero"))) (ELit (LString "]: modulo by zero\n")))) (EListLit (ELit (LString "        unreachable")))))
(DTypeSig true "valueAddRuntimeLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "Wide64W") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "valueAddRuntimeLines" ((PVar "callW") (PVar "w")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  ;; -- A0 runtime value-tag-dispatched arithmetic (poly-`Num`: Int i31/$boxint OR $float) --")) (ELit (LString "  (func $mdk_value_add (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))"))) (EApp (EApp (EVar "wideArithArmsW") (EVar "w")) (ELit (LString "i64.add")))) (EListLit (ELit (LString "    (if (result (ref eq)) (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (struct.new $float (f64.add")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_int_add"))) (ELit (LInt 3))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)) ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b)) (i64.const 0))))))"))))))
(DTypeSig true "valueSubRuntimeLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "Wide64W") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "valueSubRuntimeLines" ((PVar "callW") (PVar "w")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  (func $mdk_value_sub (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))"))) (EApp (EApp (EVar "wideArithArmsW") (EVar "w")) (ELit (LString "i64.sub")))) (EListLit (ELit (LString "    (if (result (ref eq)) (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (struct.new $float (f64.sub")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_int_sub"))) (ELit (LInt 3))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)) ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b)) (i64.const 0))))))"))))))
(DTypeSig true "valueMulRuntimeLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "Wide64W") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "valueMulRuntimeLines" ((PVar "callW") (PVar "w")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  (func $mdk_value_mul (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))"))) (EApp (EApp (EVar "wideArithArmsW") (EVar "w")) (ELit (LString "i64.mul")))) (EListLit (ELit (LString "    (if (result (ref eq)) (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (struct.new $float (f64.mul")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_int_mul"))) (ELit (LInt 3))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)) ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b)) (i64.const 0))))))"))))))
(DTypeSig true "valueDivRuntimeLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "Wide64W") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "valueDivRuntimeLines" ((PVar "callW") (PVar "w")) (EBlock (DoLet false false (PCon "Wide64W" PWild (PVar "useI64")) (EVar "w")) (DoLet false false (PVar "signedDiv") (EIf (EVar "useI64") (EApp (EApp (EVar "callW") (ELit (LString "mdk_i64_div"))) (ELit (LInt 2))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  ;; #371: int arm guards the divisor (mirrors emitDivZeroGuard's concrete-Int")) (ELit (LString "  ;; guard) — stash $b's unboxed value in $vdr, trap the coded [E-DIV-ZERO] line")) (ELit (LString "  ;; if zero, else the checked $mdk_int_div on the stashed value (unbox once, not twice).")) (ELit (LString "  (func $mdk_value_div (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (local $vdr i64)"))) (EApp (EApp (EApp (EApp (EVar "wideDivArmsW") (EVar "w")) (ELit (LString "i64.div_u"))) (EVar "signedDiv")) (EApp (EVar "valueDivZeroTrapW") (EVar "callW")))) (EListLit (ELit (LString "    (if (result (ref eq)) (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (struct.new $float (f64.div")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))")) (ELit (LString "      (else")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (local.set $vdr (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b)))"))) (ELit (LString "        (if (i64.eqz (local.get $vdr)) (then")))) (EApp (EVar "valueDivZeroTrapW") (EVar "callW"))) (EListLit (ELit (LString "        ))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_int_div"))) (ELit (LInt 3))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)) (local.get $vdr) (i64.const 0))))))"))))))))
(DTypeSig true "valueModRuntimeLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "Wide64W") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "valueModRuntimeLines" ((PVar "callW") (PVar "w")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  ;; #345 Float arm is fmod ($mdk_float_rem), NOT the old inline `a - b*trunc(a/b)`")) (ELit (LString "  ;; (which lost precision for large |a/b|, e.g. 1e300 % 7 -> 1e300).  Mirrors native")) (ELit (LString "  ;; mdk_num_mod's fmod and the monomorphic Float `%` path (emitFloatBinRef).")) (ELit (LString "  ;; #371: int arm guards the divisor the same way as $mdk_value_div above.")) (ELit (LString "  (func $mdk_value_mod (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (local $vdr i64)"))) (EApp (EApp (EApp (EApp (EVar "wideDivArmsW") (EVar "w")) (ELit (LString "i64.rem_u"))) (ELit (LString "i64.rem_s"))) (EApp (EVar "valueModZeroTrapW") (EVar "callW")))) (EListLit (ELit (LString "    (if (result (ref eq)) (ref.test (ref $float) (local.get $a))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (struct.new $float (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_float_rem"))) (ELit (LInt 2))))) (ELit (LString ""))) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))")) (ELit (LString "      (else")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (local.set $vdr (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b)))"))) (ELit (LString "        (if (i64.eqz (local.get $vdr)) (then")))) (EApp (EVar "valueModZeroTrapW") (EVar "callW"))) (EListLit (ELit (LString "        ))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_box_int"))) (ELit (LInt 1))))) (ELit (LString " (i64.rem_s ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)) (local.get $vdr))))))"))))))
(DTypeSig true "valueCmpNumRuntimeLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "Wide64W") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "valueCmpNumRuntimeLines" ((PVar "callW") (PVar "w")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  ;; -- A1 poly-`Ord`/`Eq`-on-Float, NUM-ONLY (no $str): $float f64-eq/cmp else i64 --")) (ELit (LString "  (func $mdk_value_eq_num (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))"))) (EApp (EVar "wideEqArmsW") (EVar "w"))) (EListLit (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (return (ref.i31 (f64.eq")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    (ref.i31 (i64.eq (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)) ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b)))))"))) (ELit (LString "  (func $mdk_value_cmp_num (param $a (ref eq)) (param $b (ref eq)) (result i32)")) (ELit (LString "    (local $fa f64) (local $fb f64) (local $ia i64) (local $ib i64)")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then")) (ELit (LString "        (local.set $fa (struct.get $float 0 (ref.cast (ref $float) (local.get $a))))")) (ELit (LString "        (local.set $fb (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))")) (ELit (LString "        (if (f64.lt (local.get $fa) (local.get $fb)) (then (return (i32.const -1))))")) (ELit (LString "        (if (f64.gt (local.get $fa) (local.get $fb)) (then (return (i32.const 1))))")) (ELit (LString "        (return (i32.const 0))))")))) (EApp (EVar "wideCmpArmsW") (EVar "w"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $ia (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $a)))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $ib (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $b)))"))) (ELit (LString "    (if (i64.lt_s (local.get $ia) (local.get $ib)) (then (return (i32.const -1))))")) (ELit (LString "    (if (i64.gt_s (local.get $ia) (local.get $ib)) (then (return (i32.const 1))))")) (ELit (LString "    (i32.const 0))")) (ELit (LString "  (func $mdk_value_lt_num (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (return (ref.i31 (f64.lt")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (ref.i31 (i32.lt_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_value_cmp_num"))) (ELit (LInt 2))))) (ELit (LString " (local.get $a) (local.get $b)) (i32.const 0))))"))) (ELit (LString "  (func $mdk_value_le_num (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (return (ref.i31 (f64.le")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (ref.i31 (i32.le_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_value_cmp_num"))) (ELit (LInt 2))))) (ELit (LString " (local.get $a) (local.get $b)) (i32.const 0))))"))) (ELit (LString "  (func $mdk_value_gt_num (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (return (ref.i31 (f64.gt")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (ref.i31 (i32.gt_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_value_cmp_num"))) (ELit (LInt 2))))) (ELit (LString " (local.get $a) (local.get $b)) (i32.const 0))))"))) (ELit (LString "  (func $mdk_value_ge_num (param $a (ref eq)) (param $b (ref eq)) (result (ref eq))")) (ELit (LString "    (if (ref.test (ref $float) (local.get $a))")) (ELit (LString "      (then (return (ref.i31 (f64.ge")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $a)))")) (ELit (LString "        (struct.get $float 0 (ref.cast (ref $float) (local.get $b))))))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (ref.i31 (i32.ge_s (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_value_cmp_num"))) (ELit (LInt 2))))) (ELit (LString " (local.get $a) (local.get $b)) (i32.const 0))))"))))))
