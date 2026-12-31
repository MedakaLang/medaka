# META
source_lines=220
stages=DESUGAR,MARK
# SOURCE
-- The instructions of the primitive operators over raw operands, and the seams
-- between a boxed value and the raw one it holds.

import backend.wasm_repr.{WasmRepr(..)}
import backend.wasm_scope.{Env}
import backend.wasm_static_types.{WasmBin, selectWasmBin}
import frontend.ast.{Lit(..), fixedWidthMask}
import ir.core_ir.{CExpr(..)}
import support.util.{contains, reverseL}
import backend.wasm_emit_state.{emitDemandW}
import backend.wasm_emit_prog.{
  Prog(..), WasmProgramIndex(..), progEmit, progIndex
}
import backend.wasm_emit_gaps.{gapOr}
import backend.wasm_emit_calls.{rtCallW}

-- The low 63 bits of the i64 on the stack, bit 62 the sign: the `Int` it is.
export
lowIntBitsW : List String
lowIntBitsW = ["i64.const 1", "i64.shl", "i64.const 1", "i64.shr_s"]

-- An i31-boxed integer's own i32; any other reference through [unbox].
export
i32OrW : List String -> List String -> List String
i32OrW = unboxedW ((box, _) => if box == "ref.i31" then Some [] else None)

-- [lines], which leave a reference, as the value it holds.  Where [isBox] answers
-- for their last instruction (and the one before it), that instruction boxed the
-- value: it is replaced by the answer.  Otherwise [unbox] follows.
export
unboxedW : ((String, String) -> Option (List String)) ->
  List String ->
  List String ->
  List String
unboxedW isBox unbox lines = match reverseL lines
  last :: rest => match isBox (last, firstLineW rest)
    Some instead => reverseL rest ++ instead
    None => lines ++ unbox
  [] => unbox

firstLineW : List String -> String
firstLineW [] = ""
firstLineW (line :: _) = line

-- The i64 on the stack with bit 62 as its sign, which is an Int's own width.  Only
-- fixed-width sites wrap this way: an `Int` site stops on overflow (`intChkCall`).
export
normInt64 : List String
normInt64 = ["i64.const 1", "i64.shl", "i64.const 1", "i64.shr_s"]

-- The `Int` operators whose exact result can leave the 63-bit range, given operands
-- already in it: `+ - *`, and `/` only at intMinBound / -1.  `%` and the
-- comparisons cannot.
export
intOpCanOverflow : String -> Bool
intOpCanOverflow op = contains op ["+", "-", "*", "/"]

-- A call to the checked `Int` operator for `op` (`$mdk_int_add`… in
-- `intRuntimeLines`): it leaves the exact result on the stack, or stops the
-- program with E-INT-OVERFLOW.  Operands and result are raw 63-bit i64s, so the
-- same call serves scalar and ref mode (ref mode reboxes after it).  The plan
-- selects the helper (`intHelpers`); the registry refuses the call otherwise.
export
intChkCall : Prog -> String -> Int -> List String
intChkCall prog op site = [
  "i64.const " ++ intToString site,
  rtCallW prog ("mdk_int_" ++ intChkName op) 3,
]

-- `Int` negation, checked the same way (`$mdk_int_neg`).
export
intChkNegCall : Prog -> Int -> List String
intChkNegCall prog site =
  ["i64.const " ++ intToString site, rtCallW prog "mdk_int_neg" 2]

-- An `Int` shift (`$mdk_shift_left`/`$mdk_shift_right`, "left"/"right"): raw i64
-- value and amount in, raw i64 out.  Its negative-amount panic streams the amount
-- through the decimal trap seam.
export
intShiftCall : Prog -> String -> List String
intShiftCall prog dir = [rtCallW prog ("mdk_shift_" ++ dir) 2]

intChkName : String -> String
intChkName "+" = "add"
intChkName "-" = "sub"
intChkName "*" = "mul"
intChkName "/" = "div"
intChkName op = panic ("wasm: no checked Int operator '" ++ op ++ "'")

-- A `U8`/`U16`/`U32` arithmetic site (`CBinPrim`'s tag names the head) computes the
-- Int op and then keeps the low `n` bits, so `+ - *` wrap modulo 2^n
-- (`docs/design/INTEGER-TYPES-DESIGN.md` §4).  The mask is applied to the raw i64
-- result, whose low 32 bits are exact even when the Int product overflowed 64 bits.
-- `/` and `%` of in-range operands are already in range and take the Int path as is.
-- An `I32` site sign-extends the low 32 bits instead, which also wraps
-- `minBound / -1` (2^31 in the i64) back to `minBound`; its `%` cannot leave range.
export
fixedWidthWrapW : String -> String -> List String
fixedWidthWrapW tag op = match fixedWidthMask tag
  Some mask =>
    if contains op ["+", "-", "*"] then
      ["i64.const " ++ intToString mask, "i64.and"]
    else
      []
  None =>
    if tag == "I32" && contains op ["+", "-", "*", "/"] then
      ["i64.extend32_s"]
    else
      []

export
binBranchW : Prog -> Env -> String -> CExpr -> CExpr -> String -> WasmBin
binBranchW prog env op l r tag =
  selectWasmBin
    (progIndex prog).typeContext
    (emitDemandW (progEmit prog)).stringOps
    env
    op
    l
    r
    tag

-- The signed i32 predicate of an ordering operator.
export
wasmBinOp32 : String -> String
wasmBinOp32 "<" = "i32.lt_s"
wasmBinOp32 ">" = "i32.gt_s"
wasmBinOp32 "<=" = "i32.le_s"
wasmBinOp32 ">=" = "i32.ge_s"
wasmBinOp32 op = panic ("wasm: not an ordering operator '" ++ op ++ "'")

-- a literal divisor whose quotient always exists and is in range
export
safeDivisorW : CExpr -> Bool
safeDivisorW (CLit (LInt n)) = n /= 0 && n /= -1
safeDivisorW _ = False

export
unboxU64W : List String
unboxU64W = ["ref.cast (ref $u64)", "struct.get $u64 0"]

export
unboxI64W : List String
unboxI64W = ["ref.cast (ref $i64)", "struct.get $i64 0"]

export
wasmU64Op : String -> String
wasmU64Op "+" = "i64.add"
wasmU64Op "-" = "i64.sub"
wasmU64Op "*" = "i64.mul"
wasmU64Op "/" = "i64.div_u"
wasmU64Op "%" = "i64.rem_u"
wasmU64Op "==" = "i64.eq"
wasmU64Op "/=" = "i64.ne"
wasmU64Op "<" = "i64.lt_u"
wasmU64Op ">" = "i64.gt_u"
wasmU64Op "<=" = "i64.le_u"
wasmU64Op ">=" = "i64.ge_u"
wasmU64Op op = panic ("wasm: not a U64 op '" ++ op ++ "'")

-- A0: arithmetic op → the $mdk_value_<name> helper suffix.
export
valueArithName : String -> String
valueArithName "+" = "add"
valueArithName "-" = "sub"
valueArithName "*" = "mul"
valueArithName "/" = "div"
valueArithName "%" = "mod"
valueArithName op = panic ("wasm A0: not a value-arith op '" ++ op ++ "'")

-- the `$mdk_value_*` helper of an ordering operator; `==` and `/=` have their own
export
valueRelName : String -> String
valueRelName "<" = "lt"
valueRelName ">" = "gt"
valueRelName "<=" = "le"
valueRelName ">=" = "ge"
valueRelName op = panic ("wasm: unsupported value ordering op " ++ op)

export
wasmFloatArith : String -> String
wasmFloatArith "+" = "f64.add"
wasmFloatArith "-" = "f64.sub"
wasmFloatArith "*" = "f64.mul"
wasmFloatArith "/" = "f64.div"
wasmFloatArith op = panic ("wasm W8b: not a Float arith op '" ++ op ++ "'")

export
wasmFloatCmp : String -> String
wasmFloatCmp "==" = "f64.eq"
wasmFloatCmp "/=" = "f64.ne"
wasmFloatCmp "<" = "f64.lt"
wasmFloatCmp ">" = "f64.gt"
wasmFloatCmp "<=" = "f64.le"
wasmFloatCmp ">=" = "f64.ge"
wasmFloatCmp op = panic ("wasm W8b: not a Float compare op '" ++ op ++ "'")

-- The i64 instruction of an Int operator.  Division truncates toward zero and the
-- remainder has the dividend's sign, as native's do.
export
wasmBinOp64 : Prog -> String -> String
wasmBinOp64 _ "+" = "i64.add"
wasmBinOp64 _ "-" = "i64.sub"
wasmBinOp64 _ "*" = "i64.mul"
wasmBinOp64 _ "/" = "i64.div_s"
wasmBinOp64 _ "%" = "i64.rem_s"
wasmBinOp64 _ "==" = "i64.eq"
wasmBinOp64 _ "/=" = "i64.ne"
wasmBinOp64 _ "<" = "i64.lt_s"
wasmBinOp64 _ ">" = "i64.gt_s"
wasmBinOp64 _ "<=" = "i64.le_s"
wasmBinOp64 _ ">=" = "i64.ge_s"
wasmBinOp64 prog op =
  gapOr prog ("unsupported i64 binary operator '" ++ op ++ "'") "0"

-- the representation of an operator's result in a scalar program
export
binOpReprW : String -> WasmRepr
binOpReprW op =
  if contains op ["==", "/=", "<", ">", "<=", ">="] then WBool64 else WInt63
# DESUGAR
(DUse false (UseGroup ("backend" "wasm_repr") ((mem "WasmRepr" true))))
(DUse false (UseGroup ("backend" "wasm_scope") ((mem "Env" false))))
(DUse false (UseGroup ("backend" "wasm_static_types") ((mem "WasmBin" false) (mem "selectWasmBin" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "fixedWidthMask" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "reverseL" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "emitDemandW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "WasmProgramIndex" true) (mem "progEmit" false) (mem "progIndex" false))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "gapOr" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "rtCallW" false))))
(DTypeSig true "lowIntBitsW" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "lowIntBitsW" () (EListLit (ELit (LString "i64.const 1")) (ELit (LString "i64.shl")) (ELit (LString "i64.const 1")) (ELit (LString "i64.shr_s"))))
(DTypeSig true "i32OrW" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "i32OrW" () (EApp (EVar "unboxedW") (ELam ((PTuple (PVar "box") PWild)) (EIf (EBinOp "==" (EVar "box") (ELit (LString "ref.i31"))) (EApp (EVar "Some") (EListLit)) (EVar "None")))))
(DTypeSig true "unboxedW" (TyFun (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unboxedW" ((PVar "isBox") (PVar "unbox") (PVar "lines")) (EMatch (EApp (EVar "reverseL") (EVar "lines")) (arm (PCons (PVar "last") (PVar "rest")) () (EMatch (EApp (EVar "isBox") (ETuple (EVar "last") (EApp (EVar "firstLineW") (EVar "rest")))) (arm (PCon "Some" (PVar "instead")) () (EBinOp "++" (EApp (EVar "reverseL") (EVar "rest")) (EVar "instead"))) (arm (PCon "None") () (EBinOp "++" (EVar "lines") (EVar "unbox"))))) (arm (PList) () (EVar "unbox"))))
(DTypeSig false "firstLineW" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "firstLineW" ((PList)) (ELit (LString "")))
(DFunDef false "firstLineW" ((PCons (PVar "line") PWild)) (EVar "line"))
(DTypeSig true "normInt64" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "normInt64" () (EListLit (ELit (LString "i64.const 1")) (ELit (LString "i64.shl")) (ELit (LString "i64.const 1")) (ELit (LString "i64.shr_s"))))
(DTypeSig true "intOpCanOverflow" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "intOpCanOverflow" ((PVar "op")) (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")) (ELit (LString "/")))))
(DTypeSig true "intChkCall" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "intChkCall" ((PVar "prog") (PVar "op") (PVar "site")) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "site"))) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (EBinOp "++" (ELit (LString "mdk_int_")) (EApp (EVar "intChkName") (EVar "op")))) (ELit (LInt 3)))))
(DTypeSig true "intChkNegCall" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "intChkNegCall" ((PVar "prog") (PVar "site")) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "site"))) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_int_neg"))) (ELit (LInt 2)))))
(DTypeSig true "intShiftCall" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "intShiftCall" ((PVar "prog") (PVar "dir")) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (EBinOp "++" (ELit (LString "mdk_shift_")) (EVar "dir"))) (ELit (LInt 2)))))
(DTypeSig false "intChkName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "intChkName" ((PLit (LString "+"))) (ELit (LString "add")))
(DFunDef false "intChkName" ((PLit (LString "-"))) (ELit (LString "sub")))
(DFunDef false "intChkName" ((PLit (LString "*"))) (ELit (LString "mul")))
(DFunDef false "intChkName" ((PLit (LString "/"))) (ELit (LString "div")))
(DFunDef false "intChkName" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: no checked Int operator '")) (EVar "op")) (ELit (LString "'")))))
(DTypeSig true "fixedWidthWrapW" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "fixedWidthWrapW" ((PVar "tag") (PVar "op")) (EMatch (EApp (EVar "fixedWidthMask") (EVar "tag")) (arm (PCon "Some" (PVar "mask")) () (EIf (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")))) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "mask"))) (ELit (LString "i64.and"))) (EListLit))) (arm (PCon "None") () (EIf (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "I32"))) (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")) (ELit (LString "/"))))) (EListLit (ELit (LString "i64.extend32_s"))) (EListLit)))))
(DTypeSig true "binBranchW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyCon "WasmBin"))))))))
(DFunDef false "binBranchW" ((PVar "prog") (PVar "env") (PVar "op") (PVar "l") (PVar "r") (PVar "tag")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectWasmBin") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "typeContext")) (EFieldAccess (EApp (EVar "emitDemandW") (EApp (EVar "progEmit") (EVar "prog"))) "stringOps")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")))
(DTypeSig true "wasmBinOp32" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmBinOp32" ((PLit (LString "<"))) (ELit (LString "i32.lt_s")))
(DFunDef false "wasmBinOp32" ((PLit (LString ">"))) (ELit (LString "i32.gt_s")))
(DFunDef false "wasmBinOp32" ((PLit (LString "<="))) (ELit (LString "i32.le_s")))
(DFunDef false "wasmBinOp32" ((PLit (LString ">="))) (ELit (LString "i32.ge_s")))
(DFunDef false "wasmBinOp32" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: not an ordering operator '")) (EVar "op")) (ELit (LString "'")))))
(DTypeSig true "safeDivisorW" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "safeDivisorW" ((PCon "CLit" (PCon "LInt" (PVar "n")))) (EBinOp "&&" (EBinOp "/=" (EVar "n") (ELit (LInt 0))) (EBinOp "/=" (EVar "n") (EUnOp "-" (ELit (LInt 1))))))
(DFunDef false "safeDivisorW" (PWild) (EVar "False"))
(DTypeSig true "unboxU64W" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "unboxU64W" () (EListLit (ELit (LString "ref.cast (ref $u64)")) (ELit (LString "struct.get $u64 0"))))
(DTypeSig true "unboxI64W" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "unboxI64W" () (EListLit (ELit (LString "ref.cast (ref $i64)")) (ELit (LString "struct.get $i64 0"))))
(DTypeSig true "wasmU64Op" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmU64Op" ((PLit (LString "+"))) (ELit (LString "i64.add")))
(DFunDef false "wasmU64Op" ((PLit (LString "-"))) (ELit (LString "i64.sub")))
(DFunDef false "wasmU64Op" ((PLit (LString "*"))) (ELit (LString "i64.mul")))
(DFunDef false "wasmU64Op" ((PLit (LString "/"))) (ELit (LString "i64.div_u")))
(DFunDef false "wasmU64Op" ((PLit (LString "%"))) (ELit (LString "i64.rem_u")))
(DFunDef false "wasmU64Op" ((PLit (LString "=="))) (ELit (LString "i64.eq")))
(DFunDef false "wasmU64Op" ((PLit (LString "/="))) (ELit (LString "i64.ne")))
(DFunDef false "wasmU64Op" ((PLit (LString "<"))) (ELit (LString "i64.lt_u")))
(DFunDef false "wasmU64Op" ((PLit (LString ">"))) (ELit (LString "i64.gt_u")))
(DFunDef false "wasmU64Op" ((PLit (LString "<="))) (ELit (LString "i64.le_u")))
(DFunDef false "wasmU64Op" ((PLit (LString ">="))) (ELit (LString "i64.ge_u")))
(DFunDef false "wasmU64Op" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: not a U64 op '")) (EVar "op")) (ELit (LString "'")))))
(DTypeSig true "valueArithName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "valueArithName" ((PLit (LString "+"))) (ELit (LString "add")))
(DFunDef false "valueArithName" ((PLit (LString "-"))) (ELit (LString "sub")))
(DFunDef false "valueArithName" ((PLit (LString "*"))) (ELit (LString "mul")))
(DFunDef false "valueArithName" ((PLit (LString "/"))) (ELit (LString "div")))
(DFunDef false "valueArithName" ((PLit (LString "%"))) (ELit (LString "mod")))
(DFunDef false "valueArithName" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "wasm A0: not a value-arith op '")) (EVar "op")) (ELit (LString "'")))))
(DTypeSig true "valueRelName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "valueRelName" ((PLit (LString "<"))) (ELit (LString "lt")))
(DFunDef false "valueRelName" ((PLit (LString ">"))) (ELit (LString "gt")))
(DFunDef false "valueRelName" ((PLit (LString "<="))) (ELit (LString "le")))
(DFunDef false "valueRelName" ((PLit (LString ">="))) (ELit (LString "ge")))
(DFunDef false "valueRelName" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "wasm: unsupported value ordering op ")) (EVar "op"))))
(DTypeSig true "wasmFloatArith" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmFloatArith" ((PLit (LString "+"))) (ELit (LString "f64.add")))
(DFunDef false "wasmFloatArith" ((PLit (LString "-"))) (ELit (LString "f64.sub")))
(DFunDef false "wasmFloatArith" ((PLit (LString "*"))) (ELit (LString "f64.mul")))
(DFunDef false "wasmFloatArith" ((PLit (LString "/"))) (ELit (LString "f64.div")))
(DFunDef false "wasmFloatArith" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "wasm W8b: not a Float arith op '")) (EVar "op")) (ELit (LString "'")))))
(DTypeSig true "wasmFloatCmp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmFloatCmp" ((PLit (LString "=="))) (ELit (LString "f64.eq")))
(DFunDef false "wasmFloatCmp" ((PLit (LString "/="))) (ELit (LString "f64.ne")))
(DFunDef false "wasmFloatCmp" ((PLit (LString "<"))) (ELit (LString "f64.lt")))
(DFunDef false "wasmFloatCmp" ((PLit (LString ">"))) (ELit (LString "f64.gt")))
(DFunDef false "wasmFloatCmp" ((PLit (LString "<="))) (ELit (LString "f64.le")))
(DFunDef false "wasmFloatCmp" ((PLit (LString ">="))) (ELit (LString "f64.ge")))
(DFunDef false "wasmFloatCmp" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "wasm W8b: not a Float compare op '")) (EVar "op")) (ELit (LString "'")))))
(DTypeSig true "wasmBinOp64" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString "+"))) (ELit (LString "i64.add")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString "-"))) (ELit (LString "i64.sub")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString "*"))) (ELit (LString "i64.mul")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString "/"))) (ELit (LString "i64.div_s")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString "%"))) (ELit (LString "i64.rem_s")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString "=="))) (ELit (LString "i64.eq")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString "/="))) (ELit (LString "i64.ne")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString "<"))) (ELit (LString "i64.lt_s")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString ">"))) (ELit (LString "i64.gt_s")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString "<="))) (ELit (LString "i64.le_s")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString ">="))) (ELit (LString "i64.ge_s")))
(DFunDef false "wasmBinOp64" ((PVar "prog") (PVar "op")) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "unsupported i64 binary operator '")) (EVar "op")) (ELit (LString "'")))) (ELit (LString "0"))))
(DTypeSig true "binOpReprW" (TyFun (TyCon "String") (TyCon "WasmRepr")))
(DFunDef false "binOpReprW" ((PVar "op")) (EIf (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "==")) (ELit (LString "/=")) (ELit (LString "<")) (ELit (LString ">")) (ELit (LString "<=")) (ELit (LString ">=")))) (EVar "WBool64") (EVar "WInt63")))
# MARK
(DUse false (UseGroup ("backend" "wasm_repr") ((mem "WasmRepr" true))))
(DUse false (UseGroup ("backend" "wasm_scope") ((mem "Env" false))))
(DUse false (UseGroup ("backend" "wasm_static_types") ((mem "WasmBin" false) (mem "selectWasmBin" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "fixedWidthMask" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "reverseL" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "emitDemandW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "WasmProgramIndex" true) (mem "progEmit" false) (mem "progIndex" false))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "gapOr" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "rtCallW" false))))
(DTypeSig true "lowIntBitsW" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "lowIntBitsW" () (EListLit (ELit (LString "i64.const 1")) (ELit (LString "i64.shl")) (ELit (LString "i64.const 1")) (ELit (LString "i64.shr_s"))))
(DTypeSig true "i32OrW" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "i32OrW" () (EApp (EVar "unboxedW") (ELam ((PTuple (PVar "box") PWild)) (EIf (EBinOp "==" (EVar "box") (ELit (LString "ref.i31"))) (EApp (EVar "Some") (EListLit)) (EVar "None")))))
(DTypeSig true "unboxedW" (TyFun (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unboxedW" ((PVar "isBox") (PVar "unbox") (PVar "lines")) (EMatch (EApp (EVar "reverseL") (EVar "lines")) (arm (PCons (PVar "last") (PVar "rest")) () (EMatch (EApp (EVar "isBox") (ETuple (EVar "last") (EApp (EVar "firstLineW") (EVar "rest")))) (arm (PCon "Some" (PVar "instead")) () (EBinOp "++" (EApp (EVar "reverseL") (EVar "rest")) (EVar "instead"))) (arm (PCon "None") () (EBinOp "++" (EVar "lines") (EVar "unbox"))))) (arm (PList) () (EVar "unbox"))))
(DTypeSig false "firstLineW" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "firstLineW" ((PList)) (ELit (LString "")))
(DFunDef false "firstLineW" ((PCons (PVar "line") PWild)) (EVar "line"))
(DTypeSig true "normInt64" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "normInt64" () (EListLit (ELit (LString "i64.const 1")) (ELit (LString "i64.shl")) (ELit (LString "i64.const 1")) (ELit (LString "i64.shr_s"))))
(DTypeSig true "intOpCanOverflow" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "intOpCanOverflow" ((PVar "op")) (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")) (ELit (LString "/")))))
(DTypeSig true "intChkCall" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "intChkCall" ((PVar "prog") (PVar "op") (PVar "site")) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "site"))) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (EBinOp "++" (ELit (LString "mdk_int_")) (EApp (EVar "intChkName") (EVar "op")))) (ELit (LInt 3)))))
(DTypeSig true "intChkNegCall" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "intChkNegCall" ((PVar "prog") (PVar "site")) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "site"))) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_int_neg"))) (ELit (LInt 2)))))
(DTypeSig true "intShiftCall" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "intShiftCall" ((PVar "prog") (PVar "dir")) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (EBinOp "++" (ELit (LString "mdk_shift_")) (EVar "dir"))) (ELit (LInt 2)))))
(DTypeSig false "intChkName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "intChkName" ((PLit (LString "+"))) (ELit (LString "add")))
(DFunDef false "intChkName" ((PLit (LString "-"))) (ELit (LString "sub")))
(DFunDef false "intChkName" ((PLit (LString "*"))) (ELit (LString "mul")))
(DFunDef false "intChkName" ((PLit (LString "/"))) (ELit (LString "div")))
(DFunDef false "intChkName" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: no checked Int operator '")) (EVar "op")) (ELit (LString "'")))))
(DTypeSig true "fixedWidthWrapW" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "fixedWidthWrapW" ((PVar "tag") (PVar "op")) (EMatch (EApp (EVar "fixedWidthMask") (EVar "tag")) (arm (PCon "Some" (PVar "mask")) () (EIf (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")))) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "mask"))) (ELit (LString "i64.and"))) (EListLit))) (arm (PCon "None") () (EIf (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "I32"))) (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")) (ELit (LString "/"))))) (EListLit (ELit (LString "i64.extend32_s"))) (EListLit)))))
(DTypeSig true "binBranchW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyCon "WasmBin"))))))))
(DFunDef false "binBranchW" ((PVar "prog") (PVar "env") (PVar "op") (PVar "l") (PVar "r") (PVar "tag")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectWasmBin") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "typeContext")) (EFieldAccess (EApp (EVar "emitDemandW") (EApp (EVar "progEmit") (EVar "prog"))) "stringOps")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")))
(DTypeSig true "wasmBinOp32" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmBinOp32" ((PLit (LString "<"))) (ELit (LString "i32.lt_s")))
(DFunDef false "wasmBinOp32" ((PLit (LString ">"))) (ELit (LString "i32.gt_s")))
(DFunDef false "wasmBinOp32" ((PLit (LString "<="))) (ELit (LString "i32.le_s")))
(DFunDef false "wasmBinOp32" ((PLit (LString ">="))) (ELit (LString "i32.ge_s")))
(DFunDef false "wasmBinOp32" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: not an ordering operator '")) (EVar "op")) (ELit (LString "'")))))
(DTypeSig true "safeDivisorW" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "safeDivisorW" ((PCon "CLit" (PCon "LInt" (PVar "n")))) (EBinOp "&&" (EBinOp "/=" (EVar "n") (ELit (LInt 0))) (EBinOp "/=" (EVar "n") (EUnOp "-" (ELit (LInt 1))))))
(DFunDef false "safeDivisorW" (PWild) (EVar "False"))
(DTypeSig true "unboxU64W" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "unboxU64W" () (EListLit (ELit (LString "ref.cast (ref $u64)")) (ELit (LString "struct.get $u64 0"))))
(DTypeSig true "unboxI64W" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "unboxI64W" () (EListLit (ELit (LString "ref.cast (ref $i64)")) (ELit (LString "struct.get $i64 0"))))
(DTypeSig true "wasmU64Op" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmU64Op" ((PLit (LString "+"))) (ELit (LString "i64.add")))
(DFunDef false "wasmU64Op" ((PLit (LString "-"))) (ELit (LString "i64.sub")))
(DFunDef false "wasmU64Op" ((PLit (LString "*"))) (ELit (LString "i64.mul")))
(DFunDef false "wasmU64Op" ((PLit (LString "/"))) (ELit (LString "i64.div_u")))
(DFunDef false "wasmU64Op" ((PLit (LString "%"))) (ELit (LString "i64.rem_u")))
(DFunDef false "wasmU64Op" ((PLit (LString "=="))) (ELit (LString "i64.eq")))
(DFunDef false "wasmU64Op" ((PLit (LString "/="))) (ELit (LString "i64.ne")))
(DFunDef false "wasmU64Op" ((PLit (LString "<"))) (ELit (LString "i64.lt_u")))
(DFunDef false "wasmU64Op" ((PLit (LString ">"))) (ELit (LString "i64.gt_u")))
(DFunDef false "wasmU64Op" ((PLit (LString "<="))) (ELit (LString "i64.le_u")))
(DFunDef false "wasmU64Op" ((PLit (LString ">="))) (ELit (LString "i64.ge_u")))
(DFunDef false "wasmU64Op" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: not a U64 op '")) (EVar "op")) (ELit (LString "'")))))
(DTypeSig true "valueArithName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "valueArithName" ((PLit (LString "+"))) (ELit (LString "add")))
(DFunDef false "valueArithName" ((PLit (LString "-"))) (ELit (LString "sub")))
(DFunDef false "valueArithName" ((PLit (LString "*"))) (ELit (LString "mul")))
(DFunDef false "valueArithName" ((PLit (LString "/"))) (ELit (LString "div")))
(DFunDef false "valueArithName" ((PLit (LString "%"))) (ELit (LString "mod")))
(DFunDef false "valueArithName" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "wasm A0: not a value-arith op '")) (EVar "op")) (ELit (LString "'")))))
(DTypeSig true "valueRelName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "valueRelName" ((PLit (LString "<"))) (ELit (LString "lt")))
(DFunDef false "valueRelName" ((PLit (LString ">"))) (ELit (LString "gt")))
(DFunDef false "valueRelName" ((PLit (LString "<="))) (ELit (LString "le")))
(DFunDef false "valueRelName" ((PLit (LString ">="))) (ELit (LString "ge")))
(DFunDef false "valueRelName" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "wasm: unsupported value ordering op ")) (EVar "op"))))
(DTypeSig true "wasmFloatArith" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmFloatArith" ((PLit (LString "+"))) (ELit (LString "f64.add")))
(DFunDef false "wasmFloatArith" ((PLit (LString "-"))) (ELit (LString "f64.sub")))
(DFunDef false "wasmFloatArith" ((PLit (LString "*"))) (ELit (LString "f64.mul")))
(DFunDef false "wasmFloatArith" ((PLit (LString "/"))) (ELit (LString "f64.div")))
(DFunDef false "wasmFloatArith" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "wasm W8b: not a Float arith op '")) (EVar "op")) (ELit (LString "'")))))
(DTypeSig true "wasmFloatCmp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmFloatCmp" ((PLit (LString "=="))) (ELit (LString "f64.eq")))
(DFunDef false "wasmFloatCmp" ((PLit (LString "/="))) (ELit (LString "f64.ne")))
(DFunDef false "wasmFloatCmp" ((PLit (LString "<"))) (ELit (LString "f64.lt")))
(DFunDef false "wasmFloatCmp" ((PLit (LString ">"))) (ELit (LString "f64.gt")))
(DFunDef false "wasmFloatCmp" ((PLit (LString "<="))) (ELit (LString "f64.le")))
(DFunDef false "wasmFloatCmp" ((PLit (LString ">="))) (ELit (LString "f64.ge")))
(DFunDef false "wasmFloatCmp" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "wasm W8b: not a Float compare op '")) (EVar "op")) (ELit (LString "'")))))
(DTypeSig true "wasmBinOp64" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString "+"))) (ELit (LString "i64.add")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString "-"))) (ELit (LString "i64.sub")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString "*"))) (ELit (LString "i64.mul")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString "/"))) (ELit (LString "i64.div_s")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString "%"))) (ELit (LString "i64.rem_s")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString "=="))) (ELit (LString "i64.eq")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString "/="))) (ELit (LString "i64.ne")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString "<"))) (ELit (LString "i64.lt_s")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString ">"))) (ELit (LString "i64.gt_s")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString "<="))) (ELit (LString "i64.le_s")))
(DFunDef false "wasmBinOp64" (PWild (PLit (LString ">="))) (ELit (LString "i64.ge_s")))
(DFunDef false "wasmBinOp64" ((PVar "prog") (PVar "op")) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "unsupported i64 binary operator '")) (EVar "op")) (ELit (LString "'")))) (ELit (LString "0"))))
(DTypeSig true "binOpReprW" (TyFun (TyCon "String") (TyCon "WasmRepr")))
(DFunDef false "binOpReprW" ((PVar "op")) (EIf (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "==")) (ELit (LString "/=")) (ELit (LString "<")) (ELit (LString ">")) (ELit (LString "<=")) (ELit (LString ">=")))) (EVar "WBool64") (EVar "WInt63")))
