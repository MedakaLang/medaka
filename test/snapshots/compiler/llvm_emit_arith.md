# META
source_lines=371
stages=DESUGAR,MARK
# SOURCE
-- Arithmetic and comparison on operands already computed: overflow and zero checks,
-- fixed-width wrapping, value comparison, and folding of double constants.

import backend.llvm_emit_boxes.{untagInt, tagInt, boxW64, w64LTy, unboxU64}
import backend.llvm_emit_calls.{rtLine, i64Ops}
import backend.llvm_emit_literals.{floatBitsHex}
import backend.llvm_emit_ops.{isArithOp, intOp, intPred}
import backend.llvm_emit_sites.{siteImm, emitTrapCall}
import backend.llvm_emit_state.{Emit}
import backend.llvm_emit_text.{freshLocal, freshReg, emit}
import backend.llvm_emit_types.{LTy(..)}
import frontend.ast.{Lit(..), Loc}
import ir.core_ir.{CExpr(..)}

-- `/` or `%` on two raw values of LLVM type `ty` whose divisor is known nonzero.
-- Signed, a divisor of -1 is taken aside: `sdiv`/`srem` of the minimum by -1 is
-- undefined (and traps on x86), and the wrapped answers are `0 - a` and 0, so
-- the instruction divides by 1 there and a `select` gives the answer.
export
emitDivRem : Emit -> Bool -> String -> String -> String -> String -> String
emitDivRem e signed ty op a b =
  if signed then
    let m1 = freshReg e
    emit e "  \{m1} = icmp eq \{ty} \{b}, -1"
    let safe = freshReg e
    emit e "  \{safe} = select i1 \{m1}, \{ty} 1, \{ty} \{b}"
    let q = freshReg e
    let instr = if op == "%" then "srem" else "sdiv"
    emit e "  \{q} = \{instr} \{ty} \{a}, \{safe}"
    let alt =
      if op == "%" then
        "0"
      else
        let n = freshReg e
        emit e "  \{n} = sub \{ty} 0, \{a}"
        n
    let res = freshReg e
    emit e "  \{res} = select i1 \{m1}, \{ty} \{alt}, \{ty} \{q}"
    res
  else
    let res = freshReg e
    emit e "  \{res} = \{u64Op op} \{ty} \{a}, \{b}"
    res

export
intRawBitOp : String -> Option String
intRawBitOp "intBitAnd" = Some "and"
intRawBitOp "intBitOr" = Some "or"
intRawBitOp "intBitXor" = Some "xor"
intRawBitOp _ = None

-- the U64 or I64 operator on two payloads; [site] is a zero divisor's trap site.
export
emitW64Op : Emit -> Bool -> String -> String -> String -> Loc -> String
emitW64Op e signed op a b site =
  if op == "/" || op == "%" then
    emitDivZeroGuard e op b site
    emitDivRem e signed "i64" op a b
  else
    let res = freshReg e
    emit e "  \{res} = \{u64Op op} i64 \{a}, \{b}"
    res

-- A float operation that yields a NaN must yield the NaN the machine's own
-- instruction does, sign included, because `compare` orders NaNs by sign (#672,
-- #762).  clang folds an operation on constants to +NaN, while x86's `divsd` and the
-- evaluator give -NaN, so a fold it makes can change what a program prints.  Two
-- rules prevent it:
--   * both operands constant in the source: the emitter computes the result on its
--     own host and, for a NaN, writes its exact bits (`constNanFold`).  Another
--     result is left to clang, whose fold is bit-identical.
--   * otherwise one operand passes through `llvm.arithmetic.fence.f64`
--     (`fenceFloatOperand`), so an operand that inlining makes constant is not
--     folded.  It lowers to no instruction.
-- The bits are the emitting host's, so a cross-built program carries that host's
-- NaN sign (#509).

-- Host value of a fully-constant float-arith subtree, or None if any leaf is
-- non-constant.  Uses the host's own hardware float ops (bit-identical to runtime).
constFoldFloat : CExpr -> Option Float
constFoldFloat (CLit (LFloat f)) = Some f
constFoldFloat (CBinPrim op l r _ _) = match (
  constFoldFloat l,
  constFoldFloat r,
)
  (Some a, Some b) => hostFloatOp op a b
  _ => None
constFoldFloat (CLit _ | CVar _ _ | CApp _ _ _ | CLam _ _ | CLet _ _ _ _ | CLetGroup _ _ | CMatch _ _ | CDecision _ _ _ | CIf _ _ _ | CUnOp _ _ _ _ | CTuple _ | CList _ | CRecord _ _ | CFieldAccess _ _ _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CArray _ | CRangeList _ _ _ | CRangeArray _ _ _ | CBlock _ | CMethod _ _ | CDict _ _ | CStatic _) =
  None

-- The host's own operation for each float operator, which is what the built program
-- runs: `%` is libm's `fmod` on both sides.  None for any other operator.
hostFloatOp : String -> Float -> Float -> Option Float
hostFloatOp "+" a b = Some (a + b)
hostFloatOp "-" a b = Some (a - b)
hostFloatOp "*" a b = Some (a * b)
hostFloatOp "/" a b = Some (a / b)
hostFloatOp "%" a b = Some (floatRem a b)
hostFloatOp _ _ _ = None

-- If `op l r` is a constant float-arith subtree evaluating to a NaN, that host NaN's
-- exact bits as an LLVM `double` hex constant (`0x…`); else None.  `v /= v` is IEEE
-- NaN-ness (true only for a NaN) and runs on the emitter host, so it observes the
-- host's real NaN, sign included.
export
constNanFold : String -> CExpr -> CExpr -> Option String
constNanFold op l r =
  if isArithOp op then match (constFoldFloat l, constFoldFloat r)
    (Some a, Some b) => do
      v <- hostFloatOp op a b
      if v /= v then Some (floatBitsHex v) else None
    _ => None
  else
    None

-- [ld], the left operand of a float operation, behind a fence unless both operands
-- are constants of the source (`constNanFold` has handled those).
export
fenceFloatOperand : Emit -> CExpr -> CExpr -> String -> String
fenceFloatOperand e l r ld = match (constFoldFloat l, constFoldFloat r)
  (Some _, Some _) => ld
  _ =>
    let fr = freshReg e
    emit e (rtLine e fr "double" "llvm.arithmetic.fence.f64" [("double", ld)])
    fr

-- the U64 or I64 operator on two already-emitted cell words.
export
emitU64ArithW : Emit ->
  Bool ->
  String ->
  String ->
  String ->
  Loc ->
  (String, LTy)
emitU64ArithW e signed op lv rv site =
  let a = unboxU64 e lv
  let b = unboxU64 e rv
  (boxW64 e signed (emitW64Op e signed op a b site), w64LTy signed)

-- the LLVM instruction for a U64 arithmetic operator: Int's for the ring
-- operations, the unsigned forms for division and remainder.
export
u64Op : String -> String
u64Op "/" = "udiv"
u64Op "%" = "urem"
u64Op op = intOp op

-- `Int` arithmetic traps: a result outside -2^62 .. 2^62 - 1 calls
-- @mdk_int_overflow (E-INT-OVERFLOW) instead of wrapping.  `+` and `-` work on
-- the tagged words: (2a+1) + 2b = 2(a+b)+1, so the 64-bit add overflows exactly
-- when the 63-bit sum does and its result is already tagged; `*` multiplies the
-- untagged a by 2b and sets the tag bit.  `/` overflows only at intMinBound / -1,
-- caught by retagging the quotient with an overflow-checked add; `%` never does.
export
emitIntArithChecked : Emit -> String -> String -> String -> Loc -> (String, LTy)
emitIntArithChecked e op lv rv site =
  if op == "/" || op == "%" then
    let li = untagInt e lv
    let ri = untagInt e rv
    emitDivZeroGuard e op ri site
    let q = freshReg e
    emit e "  \{q} = \{intOp op} i64 \{li}, \{ri}"
    if op == "%" then
      (tagInt e q, LTInt)
    else
      (setTagBit e (emitOverflowChecked e "sadd" q q "3" lv rv site), LTInt)
  else
    let r2 = freshReg e
    emit e "  \{r2} = sub i64 \{rv}, 1"
    match op
      "*" =>
        let li = untagInt e lv
        (setTagBit e (emitOverflowChecked e "smul" li r2 "2" lv rv site), LTInt)
      "+" => (emitOverflowChecked e "sadd" lv r2 "0" lv rv site, LTInt)
      _ => (emitOverflowChecked e "ssub" lv r2 "1" lv rv site, LTInt)

-- an even word with the Int tag bit set: the product 2ab, or the doubled
-- quotient, becomes the tagged 2ab+1.
setTagBit : Emit -> String -> String
setTagBit e w =
  let res = freshReg e
  emit e "  \{res} = or i64 \{w}, 1"
  res

-- `a <op> b` through llvm.<intrinsic>.with.overflow.i64, yielding the result on
-- the ok label.  On overflow the cold block calls @mdk_int_overflow with the
-- operator code (0 `+`, 1 `-`, 2 `*`, 3 `/`, 4 negation) and the operands,
-- untagged there from the TAGGED words `ta`/`tb` so the hot path pays nothing.
-- [site] reaches only the cold block, as an immediate argument.
export
emitOverflowChecked : Emit ->
  String ->
  String ->
  String ->
  String ->
  String ->
  String ->
  Loc ->
  String
emitOverflowChecked e intrinsic a b code ta tb site =
  let pair = freshReg e
  emit
    e
    (rtLine
      e
      pair
      "{ i64, i1 }"
      "llvm.\{intrinsic}.with.overflow.i64"
      (i64Ops [a, b]))
  let v = freshReg e
  emit e "  \{v} = extractvalue { i64, i1 } \{pair}, 0"
  let o = freshReg e
  emit e "  \{o} = extractvalue { i64, i1 } \{pair}, 1"
  let n = intToString (freshLocal e)
  let ovfL = "intovf" ++ n
  let okL = "intok" ++ n
  emit e "  br i1 \{o}, label %\{ovfL}, label %\{okL}"
  emit e (ovfL ++ ":")
  let ua = untagInt e ta
  let ub = untagInt e tb
  emitTrapCall e "mdk_int_overflow" [code, ua, ub] (siteImm e site)
  emit e "  unreachable"
  emit e (okL ++ ":")
  v

-- Integer `/` or `%`: guard the divisor against zero before the hardware
-- sdiv/srem.  A zero divisor is UB in LLVM (the div is elided / yields garbage
-- and the program silently exits 0), so branch to a runtime abort
-- (@mdk_div_zero / @mdk_mod_zero: prints `runtime error [E-DIV-ZERO]` /
-- `[E-MOD-ZERO]` to stderr, exits nonzero), matching the interpreter's evalArith
-- guard, located at the node's trap site (`emitTrapCall`).  On a nonzero divisor the ok-branch runs the original sdiv/srem
-- unchanged, so valid-division output is byte-identical.  The fixed-width types'
-- `/` and `%` use it as is: two non-negative in-range operands never overflow.
export
emitIntDivZeroChecked : Emit ->
  String ->
  String ->
  String ->
  Loc ->
  (String, LTy)
emitIntDivZeroChecked e op li ri site =
  emitDivZeroGuard e op ri site
  let res = freshReg e
  emit e "  \{res} = \{intOp op} i64 \{li}, \{ri}"
  (tagInt e res, LTInt)

-- The zero-divisor branch of `/` or `%` on the raw divisor `ri`: the abort block,
-- then the ok label the caller's instruction is emitted under.  Shared by Int's
-- `sdiv`/`srem` and U64's `udiv`/`urem`, so both abort with the same message.
export
emitDivZeroGuard : Emit -> String -> String -> Loc -> Unit
emitDivZeroGuard e op ri site =
  let z = freshReg e
  emit e "  \{z} = icmp eq i64 \{ri}, 0"
  let n = intToString (freshLocal e)
  let zeroL = "divzero" ++ n
  let okL = "divok" ++ n
  emit e "  br i1 \{z}, label %\{zeroL}, label %\{okL}"
  emit e (zeroL ++ ":")
  let abortFn = if op == "%" then "mdk_mod_zero" else "mdk_div_zero"
  emitTrapCall e abortFn [] (siteImm e site)
  emit e "  unreachable"
  emit e (okL ++ ":")

-- the U64 or I64 comparison on two already-emitted cell words.
export
emitU64CmpW : Emit -> Bool -> String -> String -> String -> (String, LTy)
emitU64CmpW e signed op lv rv =
  let a = unboxU64 e lv
  let b = unboxU64 e rv
  let c = freshReg e
  emit e "  \{c} = icmp \{w64Pred signed op} i64 \{a}, \{b}"
  boolFromI1 e c

-- the `icmp` predicate of a comparison operator, signed or unsigned.
export
w64Pred : Bool -> String -> String
w64Pred signed op = if signed then intPred op else u64Pred op

-- the unsigned `icmp` predicate for a comparison operator.
export
u64Pred : String -> String
u64Pred "==" = "eq"
u64Pred "/=" = "ne"
u64Pred "<" = "ult"
u64Pred "<=" = "ule"
u64Pred ">" = "ugt"
u64Pred ">=" = "uge"
u64Pred op = panic ("llvm: unsupported U64 comparison " ++ op)

-- An ordering of two operands of unknown static type: the runtime predicate for the
-- operator, which returns a tagged Bool.  It is not derived from the three-way
-- compare, which cannot express that a NaN is unordered (#305).
export
emitValueCmp : Emit -> String -> String -> String -> (String, LTy)
emitValueCmp e op lv rv =
  let r = freshReg e
  emit e (rtLine e r "i64" ("mdk_value_" ++ valueRelName op) (i64Ops [lv, rv]))
  (r, LTBool)

-- The @mdk_value_* suffix for an ordering op.  Only `<`/`>`/`<=`/`>=` reach
-- emitValueCmp — emitCmpW routes `==`/`/=` to emitValueEq before it.
valueRelName : String -> String
valueRelName "<" = "lt"
valueRelName ">" = "gt"
valueRelName "<=" = "le"
valueRelName ">=" = "ge"
valueRelName op = panic ("llvm: unsupported value ordering op " ++ op)

-- equality of two operands of statically-unknown kind via the runtime
-- discriminator (note at `emitCmpW`).  `==` returns @mdk_value_eq's tagged Bool
-- directly; `/=` flips 3<->1 with `xor … 2` (same shape as emitStrCmp).
export
emitValueEq : Emit -> String -> String -> String -> (String, LTy)
emitValueEq e op lv rv
  | op == "==" =
    let r = freshReg e
    emit e (rtLine e r "i64" "mdk_value_eq" (i64Ops [lv, rv]))
    (r, LTBool)
  | otherwise =
    let r = freshReg e
    emit e (rtLine e r "i64" "mdk_value_eq" (i64Ops [lv, rv]))
    let n = freshReg e
    emit e "  \{n} = xor i64 \{r}, 2"
    (n, LTBool)

-- String `==`/`/=`: pointer identity is WRONG for boxed string cells, so route
-- content equality through @mdk_string_eq (the same helper the pattern-match
-- literal path uses, returning a TAGGED Bool word 3/1).  `==` returns it directly;
-- `/=` flips 3<->1 via `xor … 2`.  Ordering ops (`<`/`>`/`<=`/`>=`) on strings
-- route through @mdk_string_compare_raw, which returns a PLAIN -1/0/1 i64; the
-- operator then becomes `icmp <intPred op> raw, 0` (e.g. `a < b` ⟺ `cmp < 0`),
-- reusing intPred's slt/sgt/sle/sge and boolFromI1.  (Self-compile C2 exercises
-- this: the native emitter's own sanitizeId/safeChar do String `<`/`<=` at emit
-- time; a pointer `icmp` there mis-mangled module names.)
export
emitStrCmp : Emit -> String -> String -> String -> (String, LTy)
emitStrCmp e op lv rv
  | op == "==" =
    let r = freshReg e
    emit e (rtLine e r "i64" "mdk_string_eq" (i64Ops [lv, rv]))
    (r, LTBool)
  | op == "/=" =
    let r = freshReg e
    emit e (rtLine e r "i64" "mdk_string_eq" (i64Ops [lv, rv]))
    let n = freshReg e
    emit e "  \{n} = xor i64 \{r}, 2"
    (n, LTBool)
  | otherwise =
    let cmp = freshReg e
    emit e (rtLine e cmp "i64" "mdk_string_compare_raw" (i64Ops [lv, rv]))
    let c = freshReg e
    emit e "  \{c} = icmp \{intPred op} i64 \{cmp}, 0"
    boolFromI1 e c

-- an i1 (from icmp/fcmp) -> a Bool word (zext to i64, then tag as immediate int).
export
boolFromI1 : Emit -> String -> (String, LTy)
boolFromI1 e c =
  let z = freshReg e
  emit e "  \{z} = zext i1 \{c} to i64"
  (tagInt e z, LTBool)

export
emitW64Neg : Emit -> Bool -> String -> (String, LTy)
emitW64Neg e signed v =
  let x = unboxU64 e v
  let r = freshReg e
  emit e "  \{r} = sub i64 0, \{x}"
  (boxW64 e signed r, w64LTy signed)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "untagInt" false) (mem "tagInt" false) (mem "boxW64" false) (mem "w64LTy" false) (mem "unboxU64" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "rtLine" false) (mem "i64Ops" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "floatBitsHex" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ops") ((mem "isArithOp" false) (mem "intOp" false) (mem "intPred" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sites") ((mem "siteImm" false) (mem "emitTrapCall" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshLocal" false) (mem "freshReg" false) (mem "emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Loc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true))))
(DTypeSig true "emitDivRem" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))))
(DFunDef false "emitDivRem" ((PVar "e") (PVar "signed") (PVar "ty") (PVar "op") (PVar "a") (PVar "b")) (EIf (EVar "signed") (EBlock (DoLet false false (PVar "m1") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "m1"))) (ELit (LString " = icmp eq "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ", -1"))))) (DoLet false false (PVar "safe") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "safe"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "m1"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " 1, "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))) (DoLet false false (PVar "q") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "instr") (EIf (EBinOp "==" (EVar "op") (ELit (LString "%"))) (ELit (LString "srem")) (ELit (LString "sdiv")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "instr"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "safe"))) (ELit (LString ""))))) (DoLet false false (PVar "alt") (EIf (EBinOp "==" (EVar "op") (ELit (LString "%"))) (ELit (LString "0")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = sub "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " 0, "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ""))))) (DoExpr (EVar "n"))))) (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "m1"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "alt"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString ""))))) (DoExpr (EVar "res"))) (EBlock (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "u64Op") (EVar "op")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))) (DoExpr (EVar "res")))))
(DTypeSig true "intRawBitOp" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "intRawBitOp" ((PLit (LString "intBitAnd"))) (EApp (EVar "Some") (ELit (LString "and"))))
(DFunDef false "intRawBitOp" ((PLit (LString "intBitOr"))) (EApp (EVar "Some") (ELit (LString "or"))))
(DFunDef false "intRawBitOp" ((PLit (LString "intBitXor"))) (EApp (EVar "Some") (ELit (LString "xor"))))
(DFunDef false "intRawBitOp" (PWild) (EVar "None"))
(DTypeSig true "emitW64Op" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "String"))))))))
(DFunDef false "emitW64Op" ((PVar "e") (PVar "signed") (PVar "op") (PVar "a") (PVar "b") (PVar "site")) (EIf (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EBinOp "==" (EVar "op") (ELit (LString "%")))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "emitDivZeroGuard") (EVar "e")) (EVar "op")) (EVar "b")) (EVar "site"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDivRem") (EVar "e")) (EVar "signed")) (ELit (LString "i64"))) (EVar "op")) (EVar "a")) (EVar "b")))) (EBlock (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "u64Op") (EVar "op")))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))) (DoExpr (EVar "res")))))
(DTypeSig false "constFoldFloat" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Float"))))
(DFunDef false "constFoldFloat" ((PCon "CLit" (PCon "LFloat" (PVar "f")))) (EApp (EVar "Some") (EVar "f")))
(DFunDef false "constFoldFloat" ((PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") PWild PWild)) (EMatch (ETuple (EApp (EVar "constFoldFloat") (EVar "l")) (EApp (EVar "constFoldFloat") (EVar "r"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EApp (EApp (EApp (EVar "hostFloatOp") (EVar "op")) (EVar "a")) (EVar "b"))) (arm PWild () (EVar "None"))))
(DFunDef false "constFoldFloat" ((POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CApp" PWild PWild PWild) (PCon "CLam" PWild PWild) (PCon "CLet" PWild PWild PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CDecision" PWild PWild PWild) (PCon "CIf" PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CBlock" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild) (PCon "CStatic" PWild))) (EVar "None"))
(DTypeSig false "hostFloatOp" (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyApp (TyCon "Option") (TyCon "Float"))))))
(DFunDef false "hostFloatOp" ((PLit (LString "+")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "+" (EVar "a") (EVar "b"))))
(DFunDef false "hostFloatOp" ((PLit (LString "-")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "-" (EVar "a") (EVar "b"))))
(DFunDef false "hostFloatOp" ((PLit (LString "*")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "*" (EVar "a") (EVar "b"))))
(DFunDef false "hostFloatOp" ((PLit (LString "/")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "/" (EVar "a") (EVar "b"))))
(DFunDef false "hostFloatOp" ((PLit (LString "%")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EApp (EApp (EVar "floatRem") (EVar "a")) (EVar "b"))))
(DFunDef false "hostFloatOp" (PWild PWild PWild) (EVar "None"))
(DTypeSig true "constNanFold" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "constNanFold" ((PVar "op") (PVar "l") (PVar "r")) (EIf (EApp (EVar "isArithOp") (EVar "op")) (EMatch (ETuple (EApp (EVar "constFoldFloat") (EVar "l")) (EApp (EVar "constFoldFloat") (EVar "r"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "hostFloatOp") (EVar "op")) (EVar "a")) (EVar "b"))) (ELam ((PVar "v")) (EIf (EBinOp "/=" (EVar "v") (EVar "v")) (EApp (EVar "Some") (EApp (EVar "floatBitsHex") (EVar "v"))) (EVar "None"))))) (arm PWild () (EVar "None"))) (EVar "None")))
(DTypeSig true "fenceFloatOperand" (TyFun (TyCon "Emit") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "fenceFloatOperand" ((PVar "e") (PVar "l") (PVar "r") (PVar "ld")) (EMatch (ETuple (EApp (EVar "constFoldFloat") (EVar "l")) (EApp (EVar "constFoldFloat") (EVar "r"))) (arm (PTuple (PCon "Some" PWild) (PCon "Some" PWild)) () (EVar "ld")) (arm PWild () (EBlock (DoLet false false (PVar "fr") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "fr")) (ELit (LString "double"))) (ELit (LString "llvm.arithmetic.fence.f64"))) (EListLit (ETuple (ELit (LString "double")) (EVar "ld")))))) (DoExpr (EVar "fr"))))))
(DTypeSig true "emitU64ArithW" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitU64ArithW" ((PVar "e") (PVar "signed") (PVar "op") (PVar "lv") (PVar "rv") (PVar "site")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "unboxU64") (EVar "e")) (EVar "lv"))) (DoLet false false (PVar "b") (EApp (EApp (EVar "unboxU64") (EVar "e")) (EVar "rv"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "boxW64") (EVar "e")) (EVar "signed")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitW64Op") (EVar "e")) (EVar "signed")) (EVar "op")) (EVar "a")) (EVar "b")) (EVar "site"))) (EApp (EVar "w64LTy") (EVar "signed"))))))
(DTypeSig true "u64Op" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "u64Op" ((PLit (LString "/"))) (ELit (LString "udiv")))
(DFunDef false "u64Op" ((PLit (LString "%"))) (ELit (LString "urem")))
(DFunDef false "u64Op" ((PVar "op")) (EApp (EVar "intOp") (EVar "op")))
(DTypeSig true "emitIntArithChecked" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitIntArithChecked" ((PVar "e") (PVar "op") (PVar "lv") (PVar "rv") (PVar "site")) (EIf (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EBinOp "==" (EVar "op") (ELit (LString "%")))) (EBlock (DoLet false false (PVar "li") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "lv"))) (DoLet false false (PVar "ri") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "rv"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitDivZeroGuard") (EVar "e")) (EVar "op")) (EVar "ri")) (EVar "site"))) (DoLet false false (PVar "q") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "intOp") (EVar "op")))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "li"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "ri"))) (ELit (LString ""))))) (DoExpr (EIf (EBinOp "==" (EVar "op") (ELit (LString "%"))) (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "q")) (EVar "LTInt")) (ETuple (EApp (EApp (EVar "setTagBit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitOverflowChecked") (EVar "e")) (ELit (LString "sadd"))) (EVar "q")) (EVar "q")) (ELit (LString "3"))) (EVar "lv")) (EVar "rv")) (EVar "site"))) (EVar "LTInt"))))) (EBlock (DoLet false false (PVar "r2") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r2"))) (ELit (LString " = sub i64 "))) (EApp (EVar "$core.display") (EVar "rv"))) (ELit (LString ", 1"))))) (DoExpr (EMatch (EVar "op") (arm (PLit (LString "*")) () (EBlock (DoLet false false (PVar "li") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "lv"))) (DoExpr (ETuple (EApp (EApp (EVar "setTagBit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitOverflowChecked") (EVar "e")) (ELit (LString "smul"))) (EVar "li")) (EVar "r2")) (ELit (LString "2"))) (EVar "lv")) (EVar "rv")) (EVar "site"))) (EVar "LTInt"))))) (arm (PLit (LString "+")) () (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitOverflowChecked") (EVar "e")) (ELit (LString "sadd"))) (EVar "lv")) (EVar "r2")) (ELit (LString "0"))) (EVar "lv")) (EVar "rv")) (EVar "site")) (EVar "LTInt"))) (arm PWild () (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitOverflowChecked") (EVar "e")) (ELit (LString "ssub"))) (EVar "lv")) (EVar "r2")) (ELit (LString "1"))) (EVar "lv")) (EVar "rv")) (EVar "site")) (EVar "LTInt"))))))))
(DTypeSig false "setTagBit" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "setTagBit" ((PVar "e") (PVar "w")) (EBlock (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = or i64 "))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ", 1"))))) (DoExpr (EVar "res"))))
(DTypeSig true "emitOverflowChecked" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "String"))))))))))
(DFunDef false "emitOverflowChecked" ((PVar "e") (PVar "intrinsic") (PVar "a") (PVar "b") (PVar "code") (PVar "ta") (PVar "tb") (PVar "site")) (EBlock (DoLet false false (PVar "pair") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "pair")) (ELit (LString "{ i64, i1 }"))) (EBinOp "++" (EBinOp "++" (ELit (LString "llvm.")) (EApp (EVar "$core.display") (EVar "intrinsic"))) (ELit (LString ".with.overflow.i64")))) (EApp (EVar "i64Ops") (EListLit (EVar "a") (EVar "b")))))) (DoLet false false (PVar "v") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString " = extractvalue { i64, i1 } "))) (EApp (EVar "$core.display") (EVar "pair"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "o") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString " = extractvalue { i64, i1 } "))) (EApp (EVar "$core.display") (EVar "pair"))) (ELit (LString ", 1"))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "ovfL") (EBinOp "++" (ELit (LString "intovf")) (EVar "n"))) (DoLet false false (PVar "okL") (EBinOp "++" (ELit (LString "intok")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "ovfL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "okL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "ovfL") (ELit (LString ":"))))) (DoLet false false (PVar "ua") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "ta"))) (DoLet false false (PVar "ub") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "tb"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_int_overflow"))) (EListLit (EVar "code") (EVar "ua") (EVar "ub"))) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "site")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "okL") (ELit (LString ":"))))) (DoExpr (EVar "v"))))
(DTypeSig true "emitIntDivZeroChecked" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitIntDivZeroChecked" ((PVar "e") (PVar "op") (PVar "li") (PVar "ri") (PVar "site")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "emitDivZeroGuard") (EVar "e")) (EVar "op")) (EVar "ri")) (EVar "site"))) (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "intOp") (EVar "op")))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "li"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "ri"))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "res")) (EVar "LTInt")))))
(DTypeSig true "emitDivZeroGuard" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "emitDivZeroGuard" ((PVar "e") (PVar "op") (PVar "ri") (PVar "site")) (EBlock (DoLet false false (PVar "z") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "z"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "ri"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "zeroL") (EBinOp "++" (ELit (LString "divzero")) (EVar "n"))) (DoLet false false (PVar "okL") (EBinOp "++" (ELit (LString "divok")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "z"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "zeroL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "okL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "zeroL") (ELit (LString ":"))))) (DoLet false false (PVar "abortFn") (EIf (EBinOp "==" (EVar "op") (ELit (LString "%"))) (ELit (LString "mdk_mod_zero")) (ELit (LString "mdk_div_zero")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (EVar "abortFn")) (EListLit)) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "site")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "okL") (ELit (LString ":")))))))
(DTypeSig true "emitU64CmpW" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitU64CmpW" ((PVar "e") (PVar "signed") (PVar "op") (PVar "lv") (PVar "rv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "unboxU64") (EVar "e")) (EVar "lv"))) (DoLet false false (PVar "b") (EApp (EApp (EVar "unboxU64") (EVar "e")) (EVar "rv"))) (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = icmp "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "w64Pred") (EVar "signed")) (EVar "op")))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "boolFromI1") (EVar "e")) (EVar "c")))))
(DTypeSig true "w64Pred" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "w64Pred" ((PVar "signed") (PVar "op")) (EIf (EVar "signed") (EApp (EVar "intPred") (EVar "op")) (EApp (EVar "u64Pred") (EVar "op"))))
(DTypeSig true "u64Pred" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "u64Pred" ((PLit (LString "=="))) (ELit (LString "eq")))
(DFunDef false "u64Pred" ((PLit (LString "/="))) (ELit (LString "ne")))
(DFunDef false "u64Pred" ((PLit (LString "<"))) (ELit (LString "ult")))
(DFunDef false "u64Pred" ((PLit (LString "<="))) (ELit (LString "ule")))
(DFunDef false "u64Pred" ((PLit (LString ">"))) (ELit (LString "ugt")))
(DFunDef false "u64Pred" ((PLit (LString ">="))) (ELit (LString "uge")))
(DFunDef false "u64Pred" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: unsupported U64 comparison ")) (EVar "op"))))
(DTypeSig true "emitValueCmp" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitValueCmp" ((PVar "e") (PVar "op") (PVar "lv") (PVar "rv")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (EBinOp "++" (ELit (LString "mdk_value_")) (EApp (EVar "valueRelName") (EVar "op")))) (EApp (EVar "i64Ops") (EListLit (EVar "lv") (EVar "rv")))))) (DoExpr (ETuple (EVar "r") (EVar "LTBool")))))
(DTypeSig false "valueRelName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "valueRelName" ((PLit (LString "<"))) (ELit (LString "lt")))
(DFunDef false "valueRelName" ((PLit (LString ">"))) (ELit (LString "gt")))
(DFunDef false "valueRelName" ((PLit (LString "<="))) (ELit (LString "le")))
(DFunDef false "valueRelName" ((PLit (LString ">="))) (ELit (LString "ge")))
(DFunDef false "valueRelName" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: unsupported value ordering op ")) (EVar "op"))))
(DTypeSig true "emitValueEq" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitValueEq" ((PVar "e") (PVar "op") (PVar "lv") (PVar "rv")) (EIf (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_value_eq"))) (EApp (EVar "i64Ops") (EListLit (EVar "lv") (EVar "rv")))))) (DoExpr (ETuple (EVar "r") (EVar "LTBool")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_value_eq"))) (EApp (EVar "i64Ops") (EListLit (EVar "lv") (EVar "rv")))))) (DoLet false false (PVar "n") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = xor i64 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 2"))))) (DoExpr (ETuple (EVar "n") (EVar "LTBool")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "emitStrCmp" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitStrCmp" ((PVar "e") (PVar "op") (PVar "lv") (PVar "rv")) (EIf (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_string_eq"))) (EApp (EVar "i64Ops") (EListLit (EVar "lv") (EVar "rv")))))) (DoExpr (ETuple (EVar "r") (EVar "LTBool")))) (EIf (EBinOp "==" (EVar "op") (ELit (LString "/="))) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_string_eq"))) (EApp (EVar "i64Ops") (EListLit (EVar "lv") (EVar "rv")))))) (DoLet false false (PVar "n") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = xor i64 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 2"))))) (DoExpr (ETuple (EVar "n") (EVar "LTBool")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "cmp")) (ELit (LString "i64"))) (ELit (LString "mdk_string_compare_raw"))) (EApp (EVar "i64Ops") (EListLit (EVar "lv") (EVar "rv")))))) (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = icmp "))) (EApp (EVar "$core.display") (EApp (EVar "intPred") (EVar "op")))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", 0"))))) (DoExpr (EApp (EApp (EVar "boolFromI1") (EVar "e")) (EVar "c")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "boolFromI1" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "boolFromI1" ((PVar "e") (PVar "c")) (EBlock (DoLet false false (PVar "z") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "z"))) (ELit (LString " = zext i1 "))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " to i64"))))) (DoExpr (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "z")) (EVar "LTBool")))))
(DTypeSig true "emitW64Neg" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitW64Neg" ((PVar "e") (PVar "signed") (PVar "v")) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "unboxU64") (EVar "e")) (EVar "v"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = sub i64 0, "))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "boxW64") (EVar "e")) (EVar "signed")) (EVar "r")) (EApp (EVar "w64LTy") (EVar "signed"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "untagInt" false) (mem "tagInt" false) (mem "boxW64" false) (mem "w64LTy" false) (mem "unboxU64" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "rtLine" false) (mem "i64Ops" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "floatBitsHex" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ops") ((mem "isArithOp" false) (mem "intOp" false) (mem "intPred" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sites") ((mem "siteImm" false) (mem "emitTrapCall" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshLocal" false) (mem "freshReg" false) (mem "emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Loc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true))))
(DTypeSig true "emitDivRem" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))))
(DFunDef false "emitDivRem" ((PVar "e") (PVar "signed") (PVar "ty") (PVar "op") (PVar "a") (PVar "b")) (EIf (EVar "signed") (EBlock (DoLet false false (PVar "m1") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "m1"))) (ELit (LString " = icmp eq "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ", -1"))))) (DoLet false false (PVar "safe") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "safe"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "m1"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " 1, "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))) (DoLet false false (PVar "q") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "instr") (EIf (EBinOp "==" (EVar "op") (ELit (LString "%"))) (ELit (LString "srem")) (ELit (LString "sdiv")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "instr"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "safe"))) (ELit (LString ""))))) (DoLet false false (PVar "alt") (EIf (EBinOp "==" (EVar "op") (ELit (LString "%"))) (ELit (LString "0")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = sub "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " 0, "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ""))))) (DoExpr (EVar "n"))))) (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "m1"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "alt"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString ""))))) (DoExpr (EVar "res"))) (EBlock (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "u64Op") (EVar "op")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))) (DoExpr (EVar "res")))))
(DTypeSig true "intRawBitOp" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "intRawBitOp" ((PLit (LString "intBitAnd"))) (EApp (EVar "Some") (ELit (LString "and"))))
(DFunDef false "intRawBitOp" ((PLit (LString "intBitOr"))) (EApp (EVar "Some") (ELit (LString "or"))))
(DFunDef false "intRawBitOp" ((PLit (LString "intBitXor"))) (EApp (EVar "Some") (ELit (LString "xor"))))
(DFunDef false "intRawBitOp" (PWild) (EVar "None"))
(DTypeSig true "emitW64Op" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "String"))))))))
(DFunDef false "emitW64Op" ((PVar "e") (PVar "signed") (PVar "op") (PVar "a") (PVar "b") (PVar "site")) (EIf (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EBinOp "==" (EVar "op") (ELit (LString "%")))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "emitDivZeroGuard") (EVar "e")) (EVar "op")) (EVar "b")) (EVar "site"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDivRem") (EVar "e")) (EVar "signed")) (ELit (LString "i64"))) (EVar "op")) (EVar "a")) (EVar "b")))) (EBlock (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "u64Op") (EVar "op")))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))) (DoExpr (EVar "res")))))
(DTypeSig false "constFoldFloat" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Float"))))
(DFunDef false "constFoldFloat" ((PCon "CLit" (PCon "LFloat" (PVar "f")))) (EApp (EVar "Some") (EVar "f")))
(DFunDef false "constFoldFloat" ((PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") PWild PWild)) (EMatch (ETuple (EApp (EVar "constFoldFloat") (EVar "l")) (EApp (EVar "constFoldFloat") (EVar "r"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EApp (EApp (EApp (EVar "hostFloatOp") (EVar "op")) (EVar "a")) (EVar "b"))) (arm PWild () (EVar "None"))))
(DFunDef false "constFoldFloat" ((POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CApp" PWild PWild PWild) (PCon "CLam" PWild PWild) (PCon "CLet" PWild PWild PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CDecision" PWild PWild PWild) (PCon "CIf" PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CBlock" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild) (PCon "CStatic" PWild))) (EVar "None"))
(DTypeSig false "hostFloatOp" (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyApp (TyCon "Option") (TyCon "Float"))))))
(DFunDef false "hostFloatOp" ((PLit (LString "+")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "+" (EVar "a") (EVar "b"))))
(DFunDef false "hostFloatOp" ((PLit (LString "-")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "-" (EVar "a") (EVar "b"))))
(DFunDef false "hostFloatOp" ((PLit (LString "*")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "*" (EVar "a") (EVar "b"))))
(DFunDef false "hostFloatOp" ((PLit (LString "/")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EBinOp "/" (EVar "a") (EVar "b"))))
(DFunDef false "hostFloatOp" ((PLit (LString "%")) (PVar "a") (PVar "b")) (EApp (EVar "Some") (EApp (EApp (EVar "floatRem") (EVar "a")) (EVar "b"))))
(DFunDef false "hostFloatOp" (PWild PWild PWild) (EVar "None"))
(DTypeSig true "constNanFold" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "constNanFold" ((PVar "op") (PVar "l") (PVar "r")) (EIf (EApp (EVar "isArithOp") (EVar "op")) (EMatch (ETuple (EApp (EVar "constFoldFloat") (EVar "l")) (EApp (EVar "constFoldFloat") (EVar "r"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "hostFloatOp") (EVar "op")) (EVar "a")) (EVar "b"))) (ELam ((PVar "v")) (EIf (EBinOp "/=" (EVar "v") (EVar "v")) (EApp (EVar "Some") (EApp (EVar "floatBitsHex") (EVar "v"))) (EVar "None"))))) (arm PWild () (EVar "None"))) (EVar "None")))
(DTypeSig true "fenceFloatOperand" (TyFun (TyCon "Emit") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "fenceFloatOperand" ((PVar "e") (PVar "l") (PVar "r") (PVar "ld")) (EMatch (ETuple (EApp (EVar "constFoldFloat") (EVar "l")) (EApp (EVar "constFoldFloat") (EVar "r"))) (arm (PTuple (PCon "Some" PWild) (PCon "Some" PWild)) () (EVar "ld")) (arm PWild () (EBlock (DoLet false false (PVar "fr") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "fr")) (ELit (LString "double"))) (ELit (LString "llvm.arithmetic.fence.f64"))) (EListLit (ETuple (ELit (LString "double")) (EVar "ld")))))) (DoExpr (EVar "fr"))))))
(DTypeSig true "emitU64ArithW" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitU64ArithW" ((PVar "e") (PVar "signed") (PVar "op") (PVar "lv") (PVar "rv") (PVar "site")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "unboxU64") (EVar "e")) (EVar "lv"))) (DoLet false false (PVar "b") (EApp (EApp (EVar "unboxU64") (EVar "e")) (EVar "rv"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "boxW64") (EVar "e")) (EVar "signed")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitW64Op") (EVar "e")) (EVar "signed")) (EVar "op")) (EVar "a")) (EVar "b")) (EVar "site"))) (EApp (EVar "w64LTy") (EVar "signed"))))))
(DTypeSig true "u64Op" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "u64Op" ((PLit (LString "/"))) (ELit (LString "udiv")))
(DFunDef false "u64Op" ((PLit (LString "%"))) (ELit (LString "urem")))
(DFunDef false "u64Op" ((PVar "op")) (EApp (EVar "intOp") (EVar "op")))
(DTypeSig true "emitIntArithChecked" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitIntArithChecked" ((PVar "e") (PVar "op") (PVar "lv") (PVar "rv") (PVar "site")) (EIf (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EBinOp "==" (EVar "op") (ELit (LString "%")))) (EBlock (DoLet false false (PVar "li") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "lv"))) (DoLet false false (PVar "ri") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "rv"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitDivZeroGuard") (EVar "e")) (EVar "op")) (EVar "ri")) (EVar "site"))) (DoLet false false (PVar "q") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "intOp") (EVar "op")))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "li"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "ri"))) (ELit (LString ""))))) (DoExpr (EIf (EBinOp "==" (EVar "op") (ELit (LString "%"))) (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "q")) (EVar "LTInt")) (ETuple (EApp (EApp (EVar "setTagBit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitOverflowChecked") (EVar "e")) (ELit (LString "sadd"))) (EVar "q")) (EVar "q")) (ELit (LString "3"))) (EVar "lv")) (EVar "rv")) (EVar "site"))) (EVar "LTInt"))))) (EBlock (DoLet false false (PVar "r2") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r2"))) (ELit (LString " = sub i64 "))) (EApp (EVar "$core.display") (EVar "rv"))) (ELit (LString ", 1"))))) (DoExpr (EMatch (EVar "op") (arm (PLit (LString "*")) () (EBlock (DoLet false false (PVar "li") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "lv"))) (DoExpr (ETuple (EApp (EApp (EVar "setTagBit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitOverflowChecked") (EVar "e")) (ELit (LString "smul"))) (EVar "li")) (EVar "r2")) (ELit (LString "2"))) (EVar "lv")) (EVar "rv")) (EVar "site"))) (EVar "LTInt"))))) (arm (PLit (LString "+")) () (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitOverflowChecked") (EVar "e")) (ELit (LString "sadd"))) (EVar "lv")) (EVar "r2")) (ELit (LString "0"))) (EVar "lv")) (EVar "rv")) (EVar "site")) (EVar "LTInt"))) (arm PWild () (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitOverflowChecked") (EVar "e")) (ELit (LString "ssub"))) (EVar "lv")) (EVar "r2")) (ELit (LString "1"))) (EVar "lv")) (EVar "rv")) (EVar "site")) (EVar "LTInt"))))))))
(DTypeSig false "setTagBit" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "setTagBit" ((PVar "e") (PVar "w")) (EBlock (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = or i64 "))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ", 1"))))) (DoExpr (EVar "res"))))
(DTypeSig true "emitOverflowChecked" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "String"))))))))))
(DFunDef false "emitOverflowChecked" ((PVar "e") (PVar "intrinsic") (PVar "a") (PVar "b") (PVar "code") (PVar "ta") (PVar "tb") (PVar "site")) (EBlock (DoLet false false (PVar "pair") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "pair")) (ELit (LString "{ i64, i1 }"))) (EBinOp "++" (EBinOp "++" (ELit (LString "llvm.")) (EApp (EVar "$core.display") (EVar "intrinsic"))) (ELit (LString ".with.overflow.i64")))) (EApp (EVar "i64Ops") (EListLit (EVar "a") (EVar "b")))))) (DoLet false false (PVar "v") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString " = extractvalue { i64, i1 } "))) (EApp (EVar "$core.display") (EVar "pair"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "o") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString " = extractvalue { i64, i1 } "))) (EApp (EVar "$core.display") (EVar "pair"))) (ELit (LString ", 1"))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "ovfL") (EBinOp "++" (ELit (LString "intovf")) (EVar "n"))) (DoLet false false (PVar "okL") (EBinOp "++" (ELit (LString "intok")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "ovfL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "okL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "ovfL") (ELit (LString ":"))))) (DoLet false false (PVar "ua") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "ta"))) (DoLet false false (PVar "ub") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "tb"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_int_overflow"))) (EListLit (EVar "code") (EVar "ua") (EVar "ub"))) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "site")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "okL") (ELit (LString ":"))))) (DoExpr (EVar "v"))))
(DTypeSig true "emitIntDivZeroChecked" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitIntDivZeroChecked" ((PVar "e") (PVar "op") (PVar "li") (PVar "ri") (PVar "site")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "emitDivZeroGuard") (EVar "e")) (EVar "op")) (EVar "ri")) (EVar "site"))) (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "intOp") (EVar "op")))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "li"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "ri"))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "res")) (EVar "LTInt")))))
(DTypeSig true "emitDivZeroGuard" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "emitDivZeroGuard" ((PVar "e") (PVar "op") (PVar "ri") (PVar "site")) (EBlock (DoLet false false (PVar "z") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "z"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "ri"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "zeroL") (EBinOp "++" (ELit (LString "divzero")) (EVar "n"))) (DoLet false false (PVar "okL") (EBinOp "++" (ELit (LString "divok")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "z"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "zeroL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "okL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "zeroL") (ELit (LString ":"))))) (DoLet false false (PVar "abortFn") (EIf (EBinOp "==" (EVar "op") (ELit (LString "%"))) (ELit (LString "mdk_mod_zero")) (ELit (LString "mdk_div_zero")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (EVar "abortFn")) (EListLit)) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "site")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "okL") (ELit (LString ":")))))))
(DTypeSig true "emitU64CmpW" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitU64CmpW" ((PVar "e") (PVar "signed") (PVar "op") (PVar "lv") (PVar "rv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "unboxU64") (EVar "e")) (EVar "lv"))) (DoLet false false (PVar "b") (EApp (EApp (EVar "unboxU64") (EVar "e")) (EVar "rv"))) (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = icmp "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "w64Pred") (EVar "signed")) (EVar "op")))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "boolFromI1") (EVar "e")) (EVar "c")))))
(DTypeSig true "w64Pred" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "w64Pred" ((PVar "signed") (PVar "op")) (EIf (EVar "signed") (EApp (EVar "intPred") (EVar "op")) (EApp (EVar "u64Pred") (EVar "op"))))
(DTypeSig true "u64Pred" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "u64Pred" ((PLit (LString "=="))) (ELit (LString "eq")))
(DFunDef false "u64Pred" ((PLit (LString "/="))) (ELit (LString "ne")))
(DFunDef false "u64Pred" ((PLit (LString "<"))) (ELit (LString "ult")))
(DFunDef false "u64Pred" ((PLit (LString "<="))) (ELit (LString "ule")))
(DFunDef false "u64Pred" ((PLit (LString ">"))) (ELit (LString "ugt")))
(DFunDef false "u64Pred" ((PLit (LString ">="))) (ELit (LString "uge")))
(DFunDef false "u64Pred" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: unsupported U64 comparison ")) (EVar "op"))))
(DTypeSig true "emitValueCmp" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitValueCmp" ((PVar "e") (PVar "op") (PVar "lv") (PVar "rv")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (EBinOp "++" (ELit (LString "mdk_value_")) (EApp (EVar "valueRelName") (EVar "op")))) (EApp (EVar "i64Ops") (EListLit (EVar "lv") (EVar "rv")))))) (DoExpr (ETuple (EVar "r") (EVar "LTBool")))))
(DTypeSig false "valueRelName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "valueRelName" ((PLit (LString "<"))) (ELit (LString "lt")))
(DFunDef false "valueRelName" ((PLit (LString ">"))) (ELit (LString "gt")))
(DFunDef false "valueRelName" ((PLit (LString "<="))) (ELit (LString "le")))
(DFunDef false "valueRelName" ((PLit (LString ">="))) (ELit (LString "ge")))
(DFunDef false "valueRelName" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: unsupported value ordering op ")) (EVar "op"))))
(DTypeSig true "emitValueEq" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitValueEq" ((PVar "e") (PVar "op") (PVar "lv") (PVar "rv")) (EIf (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_value_eq"))) (EApp (EVar "i64Ops") (EListLit (EVar "lv") (EVar "rv")))))) (DoExpr (ETuple (EVar "r") (EVar "LTBool")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_value_eq"))) (EApp (EVar "i64Ops") (EListLit (EVar "lv") (EVar "rv")))))) (DoLet false false (PVar "n") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = xor i64 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 2"))))) (DoExpr (ETuple (EVar "n") (EVar "LTBool")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "emitStrCmp" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitStrCmp" ((PVar "e") (PVar "op") (PVar "lv") (PVar "rv")) (EIf (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_string_eq"))) (EApp (EVar "i64Ops") (EListLit (EVar "lv") (EVar "rv")))))) (DoExpr (ETuple (EVar "r") (EVar "LTBool")))) (EIf (EBinOp "==" (EVar "op") (ELit (LString "/="))) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_string_eq"))) (EApp (EVar "i64Ops") (EListLit (EVar "lv") (EVar "rv")))))) (DoLet false false (PVar "n") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = xor i64 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 2"))))) (DoExpr (ETuple (EVar "n") (EVar "LTBool")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "cmp")) (ELit (LString "i64"))) (ELit (LString "mdk_string_compare_raw"))) (EApp (EVar "i64Ops") (EListLit (EVar "lv") (EVar "rv")))))) (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = icmp "))) (EApp (EVar "$core.display") (EApp (EVar "intPred") (EVar "op")))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", 0"))))) (DoExpr (EApp (EApp (EVar "boolFromI1") (EVar "e")) (EVar "c")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "boolFromI1" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "boolFromI1" ((PVar "e") (PVar "c")) (EBlock (DoLet false false (PVar "z") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "z"))) (ELit (LString " = zext i1 "))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " to i64"))))) (DoExpr (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "z")) (EVar "LTBool")))))
(DTypeSig true "emitW64Neg" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitW64Neg" ((PVar "e") (PVar "signed") (PVar "v")) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "unboxU64") (EVar "e")) (EVar "v"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = sub i64 0, "))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "boxW64") (EVar "e")) (EVar "signed")) (EVar "r")) (EApp (EVar "w64LTy") (EVar "signed"))))))
