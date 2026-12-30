# META
source_lines=181
stages=DESUGAR,MARK
# SOURCE
-- The helpers a coded error is written with: text and numbers on standard error, the
-- place it happened, and the checks of a size or an offset that stop with one.

import backend.runtime_layout.{
  siteColumnBits, siteFileShift, siteLineBits, siteLineShift
}
import support.diag_codes.{DiagCode(..)}
import backend.wasm_preamble_text.{WatCall, asciiTrapBytesW, writeTextLines}

-- writes the bytes of a text word, low byte first, up to its first zero byte
export
stderrWordLines : WatCall -> List String
stderrWordLines callW = [
  "  (func $mdk_write_err_word (param $w i64)",
  "    (block $d (loop $l",
  "      (br_if $d (i64.eqz (local.get $w)))",
  "      (\{callW "mdk_write_err_byte" 1} (i32.wrap_i64 (i64.and (local.get $w) (i64.const 255))))",
  "      (local.set $w (i64.shr_u (local.get $w) (i64.const 8))) (br $l))))",
]

-- An i64 in decimal to standard error, with no newline: the number in a coded trap's
-- message.  It needs no `$str`, so a module without strings can stop with one.
export
trapIntRuntimeLines : WatCall -> List String
trapIntRuntimeLines callW = [
  "  ;; -- #1787 numbered-trap decimal runtime (stderr, no newline) --",
  "  ;; write the decimal digits of a NON-NEGATIVE i64 (most-significant first).",
  "  (func $mdk_write_err_digits (param $n i64)",
  "    (if (i64.ge_s (local.get $n) (i64.const 10))",
  "      (then (\{callW "mdk_write_err_digits" 1} (i64.div_s (local.get $n) (i64.const 10)))))",
  "    (\{callW "mdk_write_err_byte" 1}",
  "      (i32.add (i32.const 48)",
  "        (i32.wrap_i64 (i64.rem_s (local.get $n) (i64.const 10))))))",
  "  ;; render an i64 in decimal to stderr, sign included, NO trailing newline.",
  "  (func $mdk_write_err_int (param $n i64)",
  "    (if (i64.lt_s (local.get $n) (i64.const 0))",
  "      (then",
  "        (\{callW "mdk_write_err_byte" 1} (i32.const 45))",
  "        (\{callW "mdk_write_err_digits" 1} (i64.sub (i64.const 0) (local.get $n))))",
  "      (else (\{callW "mdk_write_err_digits" 1} (local.get $n)))))",
]

{- | Where a coded trap happened.  A located trap writes
   `<file>:<line>:<col>: ` before its own line, from one packed i64,
   `(file + 1) << 44 | line << 20 | col`, the word the native backend packs;
   0 writes nothing.  `files` holds each numbered file's path as UTF-8 bytes, in
   number order, so a program pays for each path once and a trap for one i64.
   `nonexh` adds the whole non-exhaustive-match trap as one helper, which is
   what every located match miss calls.  Needs `trapIntRuntimeLines`. -}
export
siteRuntimeLines : WatCall -> List (Int, List Int) -> Bool -> List String
siteRuntimeLines callW files nonexh =
  [
      "  ;; -- located traps: `<file>:<line>:<col>: ` ahead of a trap line --",
      "  (func $mdk_write_err_loc (param $s i64)",
      "    (local $f i32)",
      "    (if (i64.ne (local.get $s) (i64.const 0))",
      "      (then",
      "        (local.set $f (i32.wrap_i64 (i64.shr_u (local.get $s) (i64.const \{intToString siteFileShift}))))",
    ]
    ++ flatMap (siteFileArmW callW) files
    ++ [
      "        (\{callW "mdk_write_err_byte" 1} (i32.const 58))",
      "        (\{callW "mdk_write_err_int" 1} (i64.and (i64.shr_u (local.get $s) (i64.const \{intToString siteLineShift})) (i64.const \{intToString (shiftLeft 1 siteLineBits - 1)})))",
      "        (\{callW "mdk_write_err_byte" 1} (i32.const 58))",
      "        (\{callW "mdk_write_err_int" 1} (i64.and (local.get $s) (i64.const \{intToString (shiftLeft 1 siteColumnBits - 1)})))",
      "        (\{callW "mdk_write_err_byte" 1} (i32.const 58))",
      "        (\{callW "mdk_write_err_byte" 1} (i32.const 32))))",
      "  )",
    ]
    ++ (if nonexh then
      [
          "  (func $mdk_trap_nonexh (param $s i64)",
          "    (\{callW "mdk_write_err_loc" 1} (local.get $s))",
        ]
        ++ asciiTrapBytesW
          callW
          "runtime error [\{ENonexhaustiveMatch}]: non-exhaustive match\n"
        ++ ["    unreachable)"]
    else
      [])

{- | `$mdk_str_slice_bytes` for a call at the packed site `$at`: a range that
   does not bound a slice stops the program with the message
   `mdk_string_slice_bytes_at` (runtime/medaka_rt.c) writes, behind no location
   when `$at` is 0. -}
export
strSliceAtRuntimeLines : WatCall -> List String
strSliceAtRuntimeLines callW =
  [
      "  (func $mdk_str_slice_bytes_at (param $lo i32) (param $hi i32) (param $s (ref $str)) (param $at i64) (result (ref $str))",
      "    (local $b (ref $u8arr)) (local $n i32)",
      "    (local.set $b (struct.get $str $bytes (local.get $s)))",
      "    (local.set $n (array.len (local.get $b)))",
      "    (block $bad",
      "      (br_if $bad (i32.lt_s (local.get $lo) (i32.const 0)))",
      "      (br_if $bad (i32.gt_s (local.get $hi) (local.get $n)))",
      "      (br_if $bad (i32.gt_s (local.get $lo) (local.get $hi)))",
      "      (if (i32.lt_s (local.get $lo) (local.get $n))",
      "        (then (br_if $bad (i32.eq (i32.and (array.get_u $u8arr (local.get $b) (local.get $lo)) (i32.const 192)) (i32.const 128)))))",
      "      (if (i32.lt_s (local.get $hi) (local.get $n))",
      "        (then (br_if $bad (i32.eq (i32.and (array.get_u $u8arr (local.get $b) (local.get $hi)) (i32.const 192)) (i32.const 128)))))",
      "      (return (\{callW "mdk_str_slice_bytes" 3} (local.get $lo) (local.get $hi) (local.get $s))))",
      "    (\{callW "mdk_write_err_loc" 1} (local.get $at))",
    ]
    ++ asciiTrapBytesW
      callW
      "runtime error [\{EPanic}]: stdlib/string.mdk sliceBetween: the cursors do not bound a slice of one string (offset out of range, reversed, or inside a character)\n"
    ++ ["    unreachable)"]

{- | What an extern does with an `Int` that must be a size or an offset, as
   medaka_rt.c's allocators and `mdk_bytes_to_float64` do: the i32 when it can be
   one, else their coded line and a trap.  An array is indexed by i32, so a size
   past i32 is out of memory, reported with the bytes the native cell would take.
   `overflow` holds the lines that refuse a size whose byte count passes 63 bits. -}
export
argCheckRuntimeLines : WatCall -> List String
argCheckRuntimeLines callW =
  sizeCheckW
      callW
      "mdk_array_size"
      "arrayMake: invalid array length"
      ([
          "    (if (i64.gt_s (local.get $n) (i64.const 1152921504606846974)) (then",
        ]
        ++ asciiTrapBytesW
          callW
          "runtime error [\{EPanic}]: arrayMake: array size overflow\n"
        ++ ["      unreachable))"])
      "134217724"
      "(i64.shl (i64.add (local.get $n) (i64.const 1)) (i64.const 3))"
    ++ sizeCheckW
      callW
      "mdk_bb_size"
      "byteBlockMake: invalid buffer length"
      []
      "1073741799"
      "(i64.and (i64.add (local.get $n) (i64.const 23)) (i64.const -8))"
    ++ [
      "  (func $mdk_float64_offset (param $v (ref eq)) (param $len i32) (result i32) (local $n i64)",
      "    (local.set $n (\{callW "mdk_unbox_int" 1} (local.get $v)))",
      "    (if (i64.le_u (local.get $n) (i64.extend_i32_s (i32.sub (local.get $len) (i32.const 8))))",
      "      (then (if (i32.ge_s (local.get $len) (i32.const 8)) (then (return (i32.wrap_i64 (local.get $n)))))))",
    ]
    ++ asciiTrapBytesW
      callW
      "runtime error [\{EIndexOob}]: index out of bounds\n"
    ++ ["    unreachable)"]

sizeCheckW : WatCall ->
  String ->
  String ->
  List String ->
  String ->
  String ->
  List String
sizeCheckW callW name negative overflow longest nativeBytes =
  [
      "  (func $\{name} (param $v (ref eq)) (result i32) (local $n i64)",
      "    (local.set $n (\{callW "mdk_unbox_int" 1} (local.get $v)))",
      "    (if (i64.lt_s (local.get $n) (i64.const 0)) (then",
    ]
    ++ asciiTrapBytesW callW "runtime error [\{EPanic}]: \{negative}\n"
    ++ ["      unreachable))"]
    ++ overflow
    ++ ["    (if (i64.gt_s (local.get $n) (i64.const \{longest})) (then"]
    ++ asciiTrapBytesW
      callW
      "runtime error [E-OUT-OF-MEMORY]: out of memory (could not allocate "
    ++ ["      (\{callW "mdk_write_err_int" 1} \{nativeBytes})"]
    ++ asciiTrapBytesW callW " bytes)\n"
    ++ ["      unreachable))", "    (i32.wrap_i64 (local.get $n)))"]

siteFileArmW : WatCall -> (Int, List Int) -> List String
siteFileArmW callW (n, bytes) =
  [
      "        (if (i32.eq (local.get $f) (i32.const \{intToString n}))",
      "          (then",
    ]
    ++ writeTextLines callW "            " bytes
    ++ ["          ))"]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "siteColumnBits" false) (mem "siteFileShift" false) (mem "siteLineBits" false) (mem "siteLineShift" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "WatCall" false) (mem "asciiTrapBytesW" false) (mem "writeTextLines" false))))
(DTypeSig true "stderrWordLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stderrWordLines" ((PVar "callW")) (EListLit (ELit (LString "  (func $mdk_write_err_word (param $w i64)")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i64.eqz (local.get $w)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.wrap_i64 (i64.and (local.get $w) (i64.const 255))))"))) (ELit (LString "      (local.set $w (i64.shr_u (local.get $w) (i64.const 8))) (br $l))))"))))
(DTypeSig true "trapIntRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "trapIntRuntimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; -- #1787 numbered-trap decimal runtime (stderr, no newline) --")) (ELit (LString "  ;; write the decimal digits of a NON-NEGATIVE i64 (most-significant first).")) (ELit (LString "  (func $mdk_write_err_digits (param $n i64)")) (ELit (LString "    (if (i64.ge_s (local.get $n) (i64.const 10))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_digits"))) (ELit (LInt 1))))) (ELit (LString " (i64.div_s (local.get $n) (i64.const 10)))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString ""))) (ELit (LString "      (i32.add (i32.const 48)")) (ELit (LString "        (i32.wrap_i64 (i64.rem_s (local.get $n) (i64.const 10))))))")) (ELit (LString "  ;; render an i64 in decimal to stderr, sign included, NO trailing newline.")) (ELit (LString "  (func $mdk_write_err_int (param $n i64)")) (ELit (LString "    (if (i64.lt_s (local.get $n) (i64.const 0))")) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 45))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_digits"))) (ELit (LInt 1))))) (ELit (LString " (i64.sub (i64.const 0) (local.get $n))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_digits"))) (ELit (LInt 1))))) (ELit (LString " (local.get $n)))))")))))
(DTypeSig true "siteRuntimeLines" (TyFun (TyCon "WatCall") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "siteRuntimeLines" ((PVar "callW") (PVar "files") (PVar "nonexh")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  ;; -- located traps: `<file>:<line>:<col>: ` ahead of a trap line --")) (ELit (LString "  (func $mdk_write_err_loc (param $s i64)")) (ELit (LString "    (local $f i32)")) (ELit (LString "    (if (i64.ne (local.get $s) (i64.const 0))")) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (local.set $f (i32.wrap_i64 (i64.shr_u (local.get $s) (i64.const ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "siteFileShift")))) (ELit (LString "))))")))) (EApp (EApp (EVar "flatMap") (EApp (EVar "siteFileArmW") (EVar "callW"))) (EVar "files"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 58))"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_int"))) (ELit (LInt 1))))) (ELit (LString " (i64.and (i64.shr_u (local.get $s) (i64.const "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "siteLineShift")))) (ELit (LString ")) (i64.const "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteLineBits")) (ELit (LInt 1)))))) (ELit (LString ")))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 58))"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_int"))) (ELit (LInt 1))))) (ELit (LString " (i64.and (local.get $s) (i64.const "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteColumnBits")) (ELit (LInt 1)))))) (ELit (LString ")))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 58))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 32))))"))) (ELit (LString "  )")))) (EIf (EVar "nonexh") (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  (func $mdk_trap_nonexh (param $s i64)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_loc"))) (ELit (LInt 1))))) (ELit (LString " (local.get $s))")))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "ENonexhaustiveMatch"))) (ELit (LString "]: non-exhaustive match\n"))))) (EListLit (ELit (LString "    unreachable)")))) (EListLit))))
(DTypeSig true "strSliceAtRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "strSliceAtRuntimeLines" ((PVar "callW")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  (func $mdk_str_slice_bytes_at (param $lo i32) (param $hi i32) (param $s (ref $str)) (param $at i64) (result (ref $str))")) (ELit (LString "    (local $b (ref $u8arr)) (local $n i32)")) (ELit (LString "    (local.set $b (struct.get $str $bytes (local.get $s)))")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (block $bad")) (ELit (LString "      (br_if $bad (i32.lt_s (local.get $lo) (i32.const 0)))")) (ELit (LString "      (br_if $bad (i32.gt_s (local.get $hi) (local.get $n)))")) (ELit (LString "      (br_if $bad (i32.gt_s (local.get $lo) (local.get $hi)))")) (ELit (LString "      (if (i32.lt_s (local.get $lo) (local.get $n))")) (ELit (LString "        (then (br_if $bad (i32.eq (i32.and (array.get_u $u8arr (local.get $b) (local.get $lo)) (i32.const 192)) (i32.const 128)))))")) (ELit (LString "      (if (i32.lt_s (local.get $hi) (local.get $n))")) (ELit (LString "        (then (br_if $bad (i32.eq (i32.and (array.get_u $u8arr (local.get $b) (local.get $hi)) (i32.const 192)) (i32.const 128)))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (return (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_str_slice_bytes"))) (ELit (LInt 3))))) (ELit (LString " (local.get $lo) (local.get $hi) (local.get $s))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_loc"))) (ELit (LInt 1))))) (ELit (LString " (local.get $at))")))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "EPanic"))) (ELit (LString "]: stdlib/string.mdk sliceBetween: the cursors do not bound a slice of one string (offset out of range, reversed, or inside a character)\n"))))) (EListLit (ELit (LString "    unreachable)")))))
(DTypeSig true "argCheckRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "argCheckRuntimeLines" ((PVar "callW")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sizeCheckW") (EVar "callW")) (ELit (LString "mdk_array_size"))) (ELit (LString "arrayMake: invalid array length"))) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "    (if (i64.gt_s (local.get $n) (i64.const 1152921504606846974)) (then"))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "EPanic"))) (ELit (LString "]: arrayMake: array size overflow\n"))))) (EListLit (ELit (LString "      unreachable))"))))) (ELit (LString "134217724"))) (ELit (LString "(i64.shl (i64.add (local.get $n) (i64.const 1)) (i64.const 3))"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sizeCheckW") (EVar "callW")) (ELit (LString "mdk_bb_size"))) (ELit (LString "byteBlockMake: invalid buffer length"))) (EListLit)) (ELit (LString "1073741799"))) (ELit (LString "(i64.and (i64.add (local.get $n) (i64.const 23)) (i64.const -8))")))) (EListLit (ELit (LString "  (func $mdk_float64_offset (param $v (ref eq)) (param $len i32) (result i32) (local $n i64)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $n (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $v)))"))) (ELit (LString "    (if (i64.le_u (local.get $n) (i64.extend_i32_s (i32.sub (local.get $len) (i32.const 8))))")) (ELit (LString "      (then (if (i32.ge_s (local.get $len) (i32.const 8)) (then (return (i32.wrap_i64 (local.get $n)))))))")))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "EIndexOob"))) (ELit (LString "]: index out of bounds\n"))))) (EListLit (ELit (LString "    unreachable)")))))
(DTypeSig false "sizeCheckW" (TyFun (TyCon "WatCall") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "sizeCheckW" ((PVar "callW") (PVar "name") (PVar "negative") (PVar "overflow") (PVar "longest") (PVar "nativeBytes")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " (param $v (ref eq)) (result i32) (local $n i64)"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $n (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $v)))"))) (ELit (LString "    (if (i64.lt_s (local.get $n) (i64.const 0)) (then"))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "EPanic"))) (ELit (LString "]: "))) (EApp (EVar "$core.display") (EVar "negative"))) (ELit (LString "\n"))))) (EListLit (ELit (LString "      unreachable))")))) (EVar "overflow")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (i64.gt_s (local.get $n) (i64.const ")) (EApp (EVar "$core.display") (EVar "longest"))) (ELit (LString ")) (then"))))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (ELit (LString "runtime error [E-OUT-OF-MEMORY]: out of memory (could not allocate ")))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_int"))) (ELit (LInt 1))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "nativeBytes"))) (ELit (LString ")"))))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (ELit (LString " bytes)\n")))) (EListLit (ELit (LString "      unreachable))")) (ELit (LString "    (i32.wrap_i64 (local.get $n)))")))))
(DTypeSig false "siteFileArmW" (TyFun (TyCon "WatCall") (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "siteFileArmW" ((PVar "callW") (PTuple (PVar "n") (PVar "bytes"))) (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "        (if (i32.eq (local.get $f) (i32.const ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "))"))) (ELit (LString "          (then"))) (EApp (EApp (EApp (EVar "writeTextLines") (EVar "callW")) (ELit (LString "            "))) (EVar "bytes"))) (EListLit (ELit (LString "          ))")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "siteColumnBits" false) (mem "siteFileShift" false) (mem "siteLineBits" false) (mem "siteLineShift" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "WatCall" false) (mem "asciiTrapBytesW" false) (mem "writeTextLines" false))))
(DTypeSig true "stderrWordLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stderrWordLines" ((PVar "callW")) (EListLit (ELit (LString "  (func $mdk_write_err_word (param $w i64)")) (ELit (LString "    (block $d (loop $l")) (ELit (LString "      (br_if $d (i64.eqz (local.get $w)))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.wrap_i64 (i64.and (local.get $w) (i64.const 255))))"))) (ELit (LString "      (local.set $w (i64.shr_u (local.get $w) (i64.const 8))) (br $l))))"))))
(DTypeSig true "trapIntRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "trapIntRuntimeLines" ((PVar "callW")) (EListLit (ELit (LString "  ;; -- #1787 numbered-trap decimal runtime (stderr, no newline) --")) (ELit (LString "  ;; write the decimal digits of a NON-NEGATIVE i64 (most-significant first).")) (ELit (LString "  (func $mdk_write_err_digits (param $n i64)")) (ELit (LString "    (if (i64.ge_s (local.get $n) (i64.const 10))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (then (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_digits"))) (ELit (LInt 1))))) (ELit (LString " (i64.div_s (local.get $n) (i64.const 10)))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString ""))) (ELit (LString "      (i32.add (i32.const 48)")) (ELit (LString "        (i32.wrap_i64 (i64.rem_s (local.get $n) (i64.const 10))))))")) (ELit (LString "  ;; render an i64 in decimal to stderr, sign included, NO trailing newline.")) (ELit (LString "  (func $mdk_write_err_int (param $n i64)")) (ELit (LString "    (if (i64.lt_s (local.get $n) (i64.const 0))")) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 45))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_digits"))) (ELit (LInt 1))))) (ELit (LString " (i64.sub (i64.const 0) (local.get $n))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "      (else (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_digits"))) (ELit (LInt 1))))) (ELit (LString " (local.get $n)))))")))))
(DTypeSig true "siteRuntimeLines" (TyFun (TyCon "WatCall") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "siteRuntimeLines" ((PVar "callW") (PVar "files") (PVar "nonexh")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  ;; -- located traps: `<file>:<line>:<col>: ` ahead of a trap line --")) (ELit (LString "  (func $mdk_write_err_loc (param $s i64)")) (ELit (LString "    (local $f i32)")) (ELit (LString "    (if (i64.ne (local.get $s) (i64.const 0))")) (ELit (LString "      (then")) (EBinOp "++" (EBinOp "++" (ELit (LString "        (local.set $f (i32.wrap_i64 (i64.shr_u (local.get $s) (i64.const ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "siteFileShift")))) (ELit (LString "))))")))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "siteFileArmW") (EVar "callW"))) (EVar "files"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 58))"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_int"))) (ELit (LInt 1))))) (ELit (LString " (i64.and (i64.shr_u (local.get $s) (i64.const "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "siteLineShift")))) (ELit (LString ")) (i64.const "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteLineBits")) (ELit (LInt 1)))))) (ELit (LString ")))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 58))"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_int"))) (ELit (LInt 1))))) (ELit (LString " (i64.and (local.get $s) (i64.const "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteColumnBits")) (ELit (LInt 1)))))) (ELit (LString ")))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 58))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "        (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_byte"))) (ELit (LInt 1))))) (ELit (LString " (i32.const 32))))"))) (ELit (LString "  )")))) (EIf (EVar "nonexh") (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  (func $mdk_trap_nonexh (param $s i64)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_loc"))) (ELit (LInt 1))))) (ELit (LString " (local.get $s))")))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "ENonexhaustiveMatch"))) (ELit (LString "]: non-exhaustive match\n"))))) (EListLit (ELit (LString "    unreachable)")))) (EListLit))))
(DTypeSig true "strSliceAtRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "strSliceAtRuntimeLines" ((PVar "callW")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  (func $mdk_str_slice_bytes_at (param $lo i32) (param $hi i32) (param $s (ref $str)) (param $at i64) (result (ref $str))")) (ELit (LString "    (local $b (ref $u8arr)) (local $n i32)")) (ELit (LString "    (local.set $b (struct.get $str $bytes (local.get $s)))")) (ELit (LString "    (local.set $n (array.len (local.get $b)))")) (ELit (LString "    (block $bad")) (ELit (LString "      (br_if $bad (i32.lt_s (local.get $lo) (i32.const 0)))")) (ELit (LString "      (br_if $bad (i32.gt_s (local.get $hi) (local.get $n)))")) (ELit (LString "      (br_if $bad (i32.gt_s (local.get $lo) (local.get $hi)))")) (ELit (LString "      (if (i32.lt_s (local.get $lo) (local.get $n))")) (ELit (LString "        (then (br_if $bad (i32.eq (i32.and (array.get_u $u8arr (local.get $b) (local.get $lo)) (i32.const 192)) (i32.const 128)))))")) (ELit (LString "      (if (i32.lt_s (local.get $hi) (local.get $n))")) (ELit (LString "        (then (br_if $bad (i32.eq (i32.and (array.get_u $u8arr (local.get $b) (local.get $hi)) (i32.const 192)) (i32.const 128)))))")) (EBinOp "++" (EBinOp "++" (ELit (LString "      (return (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_str_slice_bytes"))) (ELit (LInt 3))))) (ELit (LString " (local.get $lo) (local.get $hi) (local.get $s))))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_loc"))) (ELit (LInt 1))))) (ELit (LString " (local.get $at))")))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "EPanic"))) (ELit (LString "]: stdlib/string.mdk sliceBetween: the cursors do not bound a slice of one string (offset out of range, reversed, or inside a character)\n"))))) (EListLit (ELit (LString "    unreachable)")))))
(DTypeSig true "argCheckRuntimeLines" (TyFun (TyCon "WatCall") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "argCheckRuntimeLines" ((PVar "callW")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sizeCheckW") (EVar "callW")) (ELit (LString "mdk_array_size"))) (ELit (LString "arrayMake: invalid array length"))) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "    (if (i64.gt_s (local.get $n) (i64.const 1152921504606846974)) (then"))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "EPanic"))) (ELit (LString "]: arrayMake: array size overflow\n"))))) (EListLit (ELit (LString "      unreachable))"))))) (ELit (LString "134217724"))) (ELit (LString "(i64.shl (i64.add (local.get $n) (i64.const 1)) (i64.const 3))"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sizeCheckW") (EVar "callW")) (ELit (LString "mdk_bb_size"))) (ELit (LString "byteBlockMake: invalid buffer length"))) (EListLit)) (ELit (LString "1073741799"))) (ELit (LString "(i64.and (i64.add (local.get $n) (i64.const 23)) (i64.const -8))")))) (EListLit (ELit (LString "  (func $mdk_float64_offset (param $v (ref eq)) (param $len i32) (result i32) (local $n i64)")) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $n (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $v)))"))) (ELit (LString "    (if (i64.le_u (local.get $n) (i64.extend_i32_s (i32.sub (local.get $len) (i32.const 8))))")) (ELit (LString "      (then (if (i32.ge_s (local.get $len) (i32.const 8)) (then (return (i32.wrap_i64 (local.get $n)))))))")))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "EIndexOob"))) (ELit (LString "]: index out of bounds\n"))))) (EListLit (ELit (LString "    unreachable)")))))
(DTypeSig false "sizeCheckW" (TyFun (TyCon "WatCall") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "sizeCheckW" ((PVar "callW") (PVar "name") (PVar "negative") (PVar "overflow") (PVar "longest") (PVar "nativeBytes")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " (param $v (ref eq)) (result i32) (local $n i64)"))) (EBinOp "++" (EBinOp "++" (ELit (LString "    (local.set $n (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))))) (ELit (LString " (local.get $v)))"))) (ELit (LString "    (if (i64.lt_s (local.get $n) (i64.const 0)) (then"))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "EPanic"))) (ELit (LString "]: "))) (EApp (EVar "$core.display") (EVar "negative"))) (ELit (LString "\n"))))) (EListLit (ELit (LString "      unreachable))")))) (EVar "overflow")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    (if (i64.gt_s (local.get $n) (i64.const ")) (EApp (EVar "$core.display") (EVar "longest"))) (ELit (LString ")) (then"))))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (ELit (LString "runtime error [E-OUT-OF-MEMORY]: out of memory (could not allocate ")))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "      (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_int"))) (ELit (LInt 1))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "nativeBytes"))) (ELit (LString ")"))))) (EApp (EApp (EVar "asciiTrapBytesW") (EVar "callW")) (ELit (LString " bytes)\n")))) (EListLit (ELit (LString "      unreachable))")) (ELit (LString "    (i32.wrap_i64 (local.get $n)))")))))
(DTypeSig false "siteFileArmW" (TyFun (TyCon "WatCall") (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "siteFileArmW" ((PVar "callW") (PTuple (PVar "n") (PVar "bytes"))) (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "        (if (i32.eq (local.get $f) (i32.const ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "))"))) (ELit (LString "          (then"))) (EApp (EApp (EApp (EVar "writeTextLines") (EVar "callW")) (ELit (LString "            "))) (EVar "bytes"))) (EListLit (ELit (LString "          ))")))))
