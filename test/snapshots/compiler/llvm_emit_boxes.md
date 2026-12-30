# META
source_lines=336
stages=DESUGAR,MARK
# SOURCE
-- The words a scalar is held in: tagged integers, boxed doubles and boxed 64-bit
-- cells, their raw forms, and the box a raw double keeps beside its register.

import backend.llvm_emit_calls.{directCallWith, rtLine, i64Ops}
import backend.llvm_emit_state.{TailDefine, Emit, tailDefineRet}
import backend.llvm_emit_text.{
  withProgramScope, freshReg, liftDefine, emit, DefineSite(..), defineHeaderAs,
  emitEntryAlloca
}
import backend.llvm_emit_types.{LTy(..), RawKind(..), rawKindTy, isRawWord}
import backend.llvm_symbol_names as LN
import backend.llvm_symbols.{
  CallConvention(..), LlvmParam(..), LlvmSymbol(..), Prototype(..)
}
import backend.llvm_text_coverage.{CallModifier(..)}
import backend.runtime_layout.{ctorTagShift, reservedTypeBase}
import ir.core_ir.{CExpr(..)}
import list.{zip}
import support.ordmap.{OrdMap, omInsert, omLookup, omHasKey}
import support.util.{startsWith}

-- ── tag / box helpers (the value-representation, made concrete) ──────────────
-- untag an immediate int word -> raw i64 (arithmetic shift, preserves sign).
export
untagInt : Emit -> String -> String
untagInt e v =
  let r = freshReg e
  emit e "  \{r} = ashr i64 \{v}, 1"
  r

-- tag a raw i64 -> immediate int word ((x << 1) | 1).
export
tagInt : Emit -> String -> String
tagInt e v =
  let s = freshReg e
  emit e "  \{s} = shl i64 \{v}, 1"
  let r = freshReg e
  emit e "  \{r} = or i64 \{s}, 1"
  r

-- Normalise a float lexeme so it always contains a decimal point in the mantissa,
-- which LLVM requires to distinguish a floating-point constant from an integer.
-- Examples: "1e-05" → "1.0e-05", "1e+12" → "1.0e+12", "100" → "100.0".
-- Lexemes that already contain "." are returned unchanged.
-- Special values "nan", "inf", "-inf" are returned unchanged (adding ".0" would
-- corrupt them — LLVM accepts these bare).
export
ensureFloatDot : String -> String
ensureFloatDot s =
  if startsWith "nan" s || startsWith "inf" s || startsWith "-inf" s then
    s
  else match stringIndexOf "." s
    Some _ => s
    None => match stringIndexOf "e" s
      Some i =>
        "\{stringSlice 0 i s}.0e\{stringSlice (i + 1) (stringLength s) s}"
      None => match stringIndexOf "E" s
        Some i =>
          "\{stringSlice 0 i s}.0E\{stringSlice (i + 1) (stringLength s) s}"
        None => s ++ ".0"

-- box a double -> a heap cell {i64 header, double}; word = pointer-as-i64.
-- The cell is POINTER-FREE (tag + raw double), so allocate it atomic — Boehm
-- never scans its 8 payload bytes for pointers during mark (sound; no false
-- retention from float bit patterns).
export
boxFloat : Emit -> String -> String
boxFloat e d = boxScalar e 2 "double" d

-- The header of a boxed `U64` cell, `{ i64 header, i64 payload }` in Float's cell
-- shape: reserved type-id 5 (`reservedTypeBase` below), which no constructor tag
-- reaches.  runtime/medaka_rt.c spells the same word as MDK_U64_TAG and pins it to
-- `MDK_TAG(5, 0)` with a _Static_assert.
export
u64CellTag : Int
u64CellTag = (reservedTypeBase + 5) * ctorTagShift

-- The header of a boxed `I64` cell: U64's shape and payload under reserved
-- type-id 6.  runtime/medaka_rt.c spells the same word as MDK_I64_TAG and pins
-- it to `MDK_TAG(6, 0)`.
export
i64CellTag : Int
i64CellTag = (reservedTypeBase + 6) * ctorTagShift

-- box a raw 64-bit payload -> a U64 cell word.  Pointer-free, as boxFloat's is.
export
boxU64 : Emit -> String -> String
boxU64 e x = boxCell64 e u64CellTag x

-- box a raw 64-bit payload -> an I64 cell word.
export
boxI64 : Emit -> String -> String
boxI64 e x = boxCell64 e i64CellTag x

-- box a 64-bit payload under the U64 or I64 header, as `signed` says.
export
boxW64 : Emit -> Bool -> String -> String
boxW64 e signed x = if signed then boxI64 e x else boxU64 e x

-- the LTy of a U64 or I64 cell word.
export
w64LTy : Bool -> LTy
w64LTy signed = if signed then LTI64 else LTU64

boxCell64 : Emit -> Int -> String -> String
boxCell64 e tag x = boxScalar e tag "i64" x

-- Allocate the cell of a scalar of LLVM type [ty]: a header word and the 8 bytes.
boxScalar : Emit -> Int -> String -> String -> String
boxScalar e header ty x =
  let p = freshReg e
  emit e (rtLine e p "ptr" "mdk_alloc_atomic" (i64Ops ["16"]))
  emit e "  store i64 \{intToString header}, ptr \{p}"
  let xp = freshReg e
  emit e "  \{xp} = getelementptr i8, ptr \{p}, i64 8"
  emit e "  store \{ty} \{x}, ptr \{xp}"
  let w = freshReg e
  emit e "  \{w} = ptrtoint ptr \{p} to i64"
  w

-- unbox a U64 or I64 cell word -> its raw 64-bit payload.
export
unboxU64 : Emit -> String -> String
unboxU64 e v =
  let p = freshReg e
  emit e "  \{p} = inttoptr i64 \{v} to ptr"
  let xp = freshReg e
  emit e "  \{xp} = getelementptr i8, ptr \{p}, i64 8"
  let x = freshReg e
  emit e "  \{x} = load i64, ptr \{xp}"
  x

-- unbox a float word -> the stored double.
export
unboxFloat : Emit -> String -> String
unboxFloat e v =
  let p = freshReg e
  emit e "  \{p} = inttoptr i64 \{v} to ptr"
  let dp = freshReg e
  emit e "  \{dp} = getelementptr i8, ptr \{p}, i64 8"
  let d = freshReg e
  emit e "  \{d} = load double, ptr \{dp}"
  d

-- an `i32` register of kind `k` -> its tagged word.
export
tagW32 : Emit -> RawKind -> String -> String
tagW32 e RawI32 r = tagI32 e r
tagW32 e _ r = tagU32 e r

-- the locals that keep their box and stand in a position that takes one.
export
boxesHandedOn : OrdMap (String, LTy) ->
  List RawKind ->
  List CExpr ->
  List String
boxesHandedOn env kinds args = flatMap handed (zip kinds args)
  where
    handed (RawF64B, CVar x _) = match omLookup x env
      Some (_, LTFloatS) => [x]
      _ => []
    handed _ = []

export
loadBoxSlot : Emit -> String -> String
loadBoxSlot e reg =
  let w = freshReg e
  emit e "  \{w} = load i64, ptr \{boxSlot reg}"
  w

-- a word as a value of kind `k`: a U64 cell's payload, a U32 word's `i32`.
export
rawOfWord : Emit -> RawKind -> String -> String
rawOfWord e RawU64 w = unboxU64 e w
rawOfWord e RawU32 w = untagU32 e w
rawOfWord e RawI32 w = untagU32 e w
rawOfWord e RawF64 w = unboxFloat e w
rawOfWord e RawF64B w = packFloat e (unboxFloat e w, w)
rawOfWord _ RawWord w = w

-- a value of kind `k` as a word: rawOfWord's inverse.
export
wordOfRaw : Emit -> RawKind -> String -> String
wordOfRaw e RawU64 r = boxU64 e r
wordOfRaw e RawU32 r = tagU32 e r
wordOfRaw e RawI32 r = tagI32 e r
wordOfRaw e RawF64 r = boxFloat e r
wordOfRaw e RawF64B r =
  let (d, w) = unpackFloat e r
  floatBox e d w
wordOfRaw _ RawWord r = r

-- ── U32 as native i32 (N5) ──────────────────────────────────────────────────
-- A `U32` is Int's tagged word at every boundary (argument, result, array
-- slot, capture).  Inside an expression it is an `i32`: `emitU32Raw` computes a
-- U32-valued expression on `i32` registers, so `+ - *` wrap modulo 2^32 by
-- themselves and need no mask, and the word is untagged and truncated once at a
-- leaf and zero-extended and retagged once at the root (`tagU32`).  A `let`
-- keeps the `i32` (LTU32U).  The `u32` module's operations are Medaka over the
-- kernels (`u32Truncate`, `u32ToInt` and the `int`-prefixed bit primitives), so
-- a small `U32`-returning function is unfolded by the Core pass
-- (`inline-small-calls`) and its body computes on the `i32`s too; a rotate by a
-- constant amount reaches LLVM as the `shl`/`lshr`/`or` it turns into one rotate.
-- An `I32` is computed on the same `i32` registers: the bits of `+ - *` and of
-- every leaf are the same, and the sign shows only in `/` and `%` (read from each
-- node's own stamp) and where a value is retagged (`tagI32`).

-- an `i32` U32 register -> its tagged word.
export
tagU32 : Emit -> String -> String
tagU32 e r =
  let z = freshReg e
  emit e "  \{z} = zext i32 \{r} to i64"
  tagInt e z

-- an `i32` I32 register -> its tagged word.
export
tagI32 : Emit -> String -> String
tagI32 e r =
  let z = freshReg e
  emit e "  \{z} = sext i32 \{r} to i64"
  tagInt e z

-- a tagged U32 or I32 word -> its `i32`.  The payload is in `0 .. 2^32 - 1` or
-- in `-2^31 .. 2^31 - 1`, so the truncation keeps all of it.
export
untagU32 : Emit -> String -> String
untagU32 e w =
  let u = freshReg e
  emit e "  \{u} = lshr i64 \{w}, 1"
  let t = freshReg e
  emit e "  \{t} = trunc i64 \{u} to i32"
  t

-- An Int literal as an `i32` constant: the value is in `0 .. 2^32 - 1`
-- wherever a U32 is expected and in `-2^31 .. 2^31 - 1` wherever an I32 is,
-- spelled in `i32`'s signed range.
export
u32Const : Int -> String
u32Const n =
  let m = bitAnd n 4294967295
  intToString (if m >= 2147483648 then m - 4294967296 else m)

-- a register that holds the constant [d].
export
copyDouble : Emit -> String -> String
copyDouble e d =
  let r = freshReg e
  emit e "  \{r} = bitcast double \{d} to double"
  r

-- Open the slot that keeps the box of the `double` in [reg], holding the box word
-- [w] ("0" for none), and give the type of a local in it.
export
openBoxSlot : Emit -> String -> String -> LTy
openBoxSlot e reg w =
  emitEntryAlloca e "  \{boxSlot reg} = alloca i64"
  emit e "  store i64 \{w}, ptr \{boxSlot reg}"
  LTFloatS

export
boxSlot : String -> String
boxSlot reg = reg ++ ".box"

-- The box of the `double` [d]: the word [w], or a new one when [w] is 0.
export
floatBox : Emit -> String -> String -> String
floatBox e d w =
  let sym = LN.llvmName LN.LFloatBox
  if not (omHasKey sym !e.sharedCallHelpers) then
    e.sharedCallHelpers := omInsert sym () !e.sharedCallHelpers
    withProgramScope e (_ => emitFloatBoxHelper e sym)
  let r = freshReg e
  let call = directCallWith e NoTailCall (Generated sym) "i64" [
    ("double", d),
    ("i64", w),
  ]
  emit e "  \{r} = \{call}"
  r

emitFloatBoxHelper : Emit -> String -> Unit
emitFloatBoxHelper e sym = liftDefine e (_ =>
  defineHeaderAs
    e
    "define internal"
    LiftedDefine
    sym
    (FuncProto
      TailCC
      "i64"
      [LlvmParam "double" "%d", LlvmParam "i64" "%box"]
      " alwaysinline")
  emit e "entry:"
  emit e "  %none = icmp eq i64 %box, 0"
  emit e "  br i1 %none, label %make, label %have"
  emit e "have:"
  emit e "  ret i64 %box"
  emit e "make:"
  let w = boxFloat e "%d"
  emit e "  ret i64 \{w}")

-- the `{ double, i64 }` a Float result travels as (RawF64B), taken apart and put
-- together.
export
unpackFloat : Emit -> String -> (String, String)
unpackFloat e r =
  let d = freshReg e
  emit e "  \{d} = extractvalue \{rawKindTy RawF64B} \{r}, 0"
  let w = freshReg e
  emit e "  \{w} = extractvalue \{rawKindTy RawF64B} \{r}, 1"
  (d, w)

export
packFloat : Emit -> (String, String) -> String
packFloat e (d, w) =
  let ty = rawKindTy RawF64B
  let half = freshReg e
  emit e "  \{half} = insertvalue \{ty} undef, double \{d}, 0"
  let r = freshReg e
  emit e "  \{r} = insertvalue \{ty} \{half}, i64 \{w}, 1"
  r

-- return an already-emitted word in the worker's result kind.
export
emitRawWordRet : Emit -> RawKind -> String -> Unit
emitRawWordRet e k v = emit e "  ret \{rawKindTy k} \{rawOfWord e k v}"

-- Return the word the arms of a tail `match` joined with.  Every arm of a define
-- with a raw result returns for itself, so nothing reaches its join.
export
emitJoinedRet : Emit -> TailDefine -> String -> Unit
emitJoinedRet e self word =
  if isRawWord (tailDefineRet self) then
    emit e ("  ret i64 " ++ word)
  else
    emit e "  unreachable"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "directCallWith" false) (mem "rtLine" false) (mem "i64Ops" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "TailDefine" false) (mem "Emit" false) (mem "tailDefineRet" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "withProgramScope" false) (mem "freshReg" false) (mem "liftDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeaderAs" false) (mem "emitEntryAlloca" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "RawKind" true) (mem "rawKindTy" false) (mem "isRawWord" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "LlvmSymbol" true) (mem "Prototype" true))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallModifier" true))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "ctorTagShift" false) (mem "reservedTypeBase" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true))))
(DUse false (UseGroup ("list") ((mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DTypeSig true "untagInt" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "untagInt" ((PVar "e") (PVar "v")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = ashr i64 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ", 1"))))) (DoExpr (EVar "r"))))
(DTypeSig true "tagInt" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "tagInt" ((PVar "e") (PVar "v")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString " = shl i64 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ", 1"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = or i64 "))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ", 1"))))) (DoExpr (EVar "r"))))
(DTypeSig true "ensureFloatDot" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ensureFloatDot" ((PVar "s")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "nan"))) (EVar "s")) (EApp (EApp (EVar "startsWith") (ELit (LString "inf"))) (EVar "s"))) (EApp (EApp (EVar "startsWith") (ELit (LString "-inf"))) (EVar "s"))) (EVar "s") (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "."))) (EVar "s")) (arm (PCon "Some" PWild) () (EVar "s")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "e"))) (EVar "s")) (arm (PCon "Some" (PVar "i")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "s")))) (ELit (LString ".0e"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))) (ELit (LString "")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "E"))) (EVar "s")) (arm (PCon "Some" (PVar "i")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "s")))) (ELit (LString ".0E"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EVar "s") (ELit (LString ".0")))))))))))
(DTypeSig true "boxFloat" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "boxFloat" ((PVar "e") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "boxScalar") (EVar "e")) (ELit (LInt 2))) (ELit (LString "double"))) (EVar "d")))
(DTypeSig true "u64CellTag" (TyCon "Int"))
(DFunDef false "u64CellTag" () (EBinOp "*" (EBinOp "+" (EVar "reservedTypeBase") (ELit (LInt 5))) (EVar "ctorTagShift")))
(DTypeSig true "i64CellTag" (TyCon "Int"))
(DFunDef false "i64CellTag" () (EBinOp "*" (EBinOp "+" (EVar "reservedTypeBase") (ELit (LInt 6))) (EVar "ctorTagShift")))
(DTypeSig true "boxU64" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "boxU64" ((PVar "e") (PVar "x")) (EApp (EApp (EApp (EVar "boxCell64") (EVar "e")) (EVar "u64CellTag")) (EVar "x")))
(DTypeSig true "boxI64" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "boxI64" ((PVar "e") (PVar "x")) (EApp (EApp (EApp (EVar "boxCell64") (EVar "e")) (EVar "i64CellTag")) (EVar "x")))
(DTypeSig true "boxW64" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "boxW64" ((PVar "e") (PVar "signed") (PVar "x")) (EIf (EVar "signed") (EApp (EApp (EVar "boxI64") (EVar "e")) (EVar "x")) (EApp (EApp (EVar "boxU64") (EVar "e")) (EVar "x"))))
(DTypeSig true "w64LTy" (TyFun (TyCon "Bool") (TyCon "LTy")))
(DFunDef false "w64LTy" ((PVar "signed")) (EIf (EVar "signed") (EVar "LTI64") (EVar "LTU64")))
(DTypeSig false "boxCell64" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "boxCell64" ((PVar "e") (PVar "tag") (PVar "x")) (EApp (EApp (EApp (EApp (EVar "boxScalar") (EVar "e")) (EVar "tag")) (ELit (LString "i64"))) (EVar "x")))
(DTypeSig false "boxScalar" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "boxScalar" ((PVar "e") (PVar "header") (PVar "ty") (PVar "x")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "p")) (ELit (LString "ptr"))) (ELit (LString "mdk_alloc_atomic"))) (EApp (EVar "i64Ops") (EListLit (ELit (LString "16"))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "header")))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))))) (DoLet false false (PVar "xp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "xp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 8"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "xp"))) (ELit (LString ""))))) (DoLet false false (PVar "w") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString " = ptrtoint ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " to i64"))))) (DoExpr (EVar "w"))))
(DTypeSig true "unboxU64" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unboxU64" ((PVar "e") (PVar "v")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "xp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "xp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 8"))))) (DoLet false false (PVar "x") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "xp"))) (ELit (LString ""))))) (DoExpr (EVar "x"))))
(DTypeSig true "unboxFloat" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unboxFloat" ((PVar "e") (PVar "v")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "dp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "dp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 8"))))) (DoLet false false (PVar "d") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString " = load double, ptr "))) (EApp (EVar "$core.display") (EVar "dp"))) (ELit (LString ""))))) (DoExpr (EVar "d"))))
(DTypeSig true "tagW32" (TyFun (TyCon "Emit") (TyFun (TyCon "RawKind") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "tagW32" ((PVar "e") (PCon "RawI32") (PVar "r")) (EApp (EApp (EVar "tagI32") (EVar "e")) (EVar "r")))
(DFunDef false "tagW32" ((PVar "e") PWild (PVar "r")) (EApp (EApp (EVar "tagU32") (EVar "e")) (EVar "r")))
(DTypeSig true "boxesHandedOn" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "boxesHandedOn" ((PVar "env") (PVar "kinds") (PVar "args")) (ELetGroup ((lgb "handed" (clause ((PTuple (PCon "RawF64B") (PCon "CVar" (PVar "x") PWild))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple PWild (PCon "LTFloatS"))) () (EListLit (EVar "x"))) (arm PWild () (EListLit)))) (clause (PWild) (EListLit)))) (EApp (EApp (EVar "flatMap") (EVar "handed")) (EApp (EApp (EVar "zip") (EVar "kinds")) (EVar "args")))))
(DTypeSig true "loadBoxSlot" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "loadBoxSlot" ((PVar "e") (PVar "reg")) (EBlock (DoLet false false (PVar "w") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EApp (EVar "boxSlot") (EVar "reg")))) (ELit (LString ""))))) (DoExpr (EVar "w"))))
(DTypeSig true "rawOfWord" (TyFun (TyCon "Emit") (TyFun (TyCon "RawKind") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "rawOfWord" ((PVar "e") (PCon "RawU64") (PVar "w")) (EApp (EApp (EVar "unboxU64") (EVar "e")) (EVar "w")))
(DFunDef false "rawOfWord" ((PVar "e") (PCon "RawU32") (PVar "w")) (EApp (EApp (EVar "untagU32") (EVar "e")) (EVar "w")))
(DFunDef false "rawOfWord" ((PVar "e") (PCon "RawI32") (PVar "w")) (EApp (EApp (EVar "untagU32") (EVar "e")) (EVar "w")))
(DFunDef false "rawOfWord" ((PVar "e") (PCon "RawF64") (PVar "w")) (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "w")))
(DFunDef false "rawOfWord" ((PVar "e") (PCon "RawF64B") (PVar "w")) (EApp (EApp (EVar "packFloat") (EVar "e")) (ETuple (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "w")) (EVar "w"))))
(DFunDef false "rawOfWord" (PWild (PCon "RawWord") (PVar "w")) (EVar "w"))
(DTypeSig true "wordOfRaw" (TyFun (TyCon "Emit") (TyFun (TyCon "RawKind") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "wordOfRaw" ((PVar "e") (PCon "RawU64") (PVar "r")) (EApp (EApp (EVar "boxU64") (EVar "e")) (EVar "r")))
(DFunDef false "wordOfRaw" ((PVar "e") (PCon "RawU32") (PVar "r")) (EApp (EApp (EVar "tagU32") (EVar "e")) (EVar "r")))
(DFunDef false "wordOfRaw" ((PVar "e") (PCon "RawI32") (PVar "r")) (EApp (EApp (EVar "tagI32") (EVar "e")) (EVar "r")))
(DFunDef false "wordOfRaw" ((PVar "e") (PCon "RawF64") (PVar "r")) (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "r")))
(DFunDef false "wordOfRaw" ((PVar "e") (PCon "RawF64B") (PVar "r")) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "w")) (EApp (EApp (EVar "unpackFloat") (EVar "e")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "floatBox") (EVar "e")) (EVar "d")) (EVar "w")))))
(DFunDef false "wordOfRaw" (PWild (PCon "RawWord") (PVar "r")) (EVar "r"))
(DTypeSig true "tagU32" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "tagU32" ((PVar "e") (PVar "r")) (EBlock (DoLet false false (PVar "z") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "z"))) (ELit (LString " = zext i32 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " to i64"))))) (DoExpr (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "z")))))
(DTypeSig true "tagI32" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "tagI32" ((PVar "e") (PVar "r")) (EBlock (DoLet false false (PVar "z") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "z"))) (ELit (LString " = sext i32 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " to i64"))))) (DoExpr (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "z")))))
(DTypeSig true "untagU32" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "untagU32" ((PVar "e") (PVar "w")) (EBlock (DoLet false false (PVar "u") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "u"))) (ELit (LString " = lshr i64 "))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ", 1"))))) (DoLet false false (PVar "t") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString " = trunc i64 "))) (EApp (EVar "$core.display") (EVar "u"))) (ELit (LString " to i32"))))) (DoExpr (EVar "t"))))
(DTypeSig true "u32Const" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "u32Const" ((PVar "n")) (EBlock (DoLet false false (PVar "m") (EApp (EApp (EVar "bitAnd") (EVar "n")) (ELit (LInt 4294967295)))) (DoExpr (EApp (EVar "intToString") (EIf (EBinOp ">=" (EVar "m") (ELit (LInt 2147483648))) (EBinOp "-" (EVar "m") (ELit (LInt 4294967296))) (EVar "m"))))))
(DTypeSig true "copyDouble" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "copyDouble" ((PVar "e") (PVar "d")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = bitcast double "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString " to double"))))) (DoExpr (EVar "r"))))
(DTypeSig true "openBoxSlot" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "LTy")))))
(DFunDef false "openBoxSlot" ((PVar "e") (PVar "reg") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "emitEntryAlloca") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "boxSlot") (EVar "reg")))) (ELit (LString " = alloca i64"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EApp (EVar "boxSlot") (EVar "reg")))) (ELit (LString ""))))) (DoExpr (EVar "LTFloatS"))))
(DTypeSig true "boxSlot" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "boxSlot" ((PVar "reg")) (EBinOp "++" (EVar "reg") (ELit (LString ".box"))))
(DTypeSig true "floatBox" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "floatBox" ((PVar "e") (PVar "d") (PVar "w")) (EBlock (DoLet false false (PVar "sym") (EApp (EVar "LN.llvmName") (EVar "LN.LFloatBox"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "sym")) (EUnOp "!" (EFieldAccess (EVar "e") "sharedCallHelpers")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "sharedCallHelpers")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (ELit LUnit)) (EUnOp "!" (EFieldAccess (EVar "e") "sharedCallHelpers"))))) (DoExpr (EApp (EApp (EVar "withProgramScope") (EVar "e")) (ELam (PWild) (EApp (EApp (EVar "emitFloatBoxHelper") (EVar "e")) (EVar "sym")))))) (ELit LUnit))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "directCallWith") (EVar "e")) (EVar "NoTailCall")) (EApp (EVar "Generated") (EVar "sym"))) (ELit (LString "i64"))) (EListLit (ETuple (ELit (LString "double")) (EVar "d")) (ETuple (ELit (LString "i64")) (EVar "w"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
(DTypeSig false "emitFloatBoxHelper" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "emitFloatBoxHelper" ((PVar "e") (PVar "sym")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "LiftedDefine")) (EVar "sym")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (ELit (LString "i64"))) (EListLit (EApp (EApp (EVar "LlvmParam") (ELit (LString "double"))) (ELit (LString "%d"))) (EApp (EApp (EVar "LlvmParam") (ELit (LString "i64"))) (ELit (LString "%box"))))) (ELit (LString " alwaysinline"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %none = icmp eq i64 %box, 0")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  br i1 %none, label %make, label %have")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "have:")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret i64 %box")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "make:")))) (DoLet false false (PVar "w") (EApp (EApp (EVar "boxFloat") (EVar "e")) (ELit (LString "%d")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ret i64 ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "")))))))))
(DTypeSig true "unpackFloat" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "unpackFloat" ((PVar "e") (PVar "r")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString " = extractvalue "))) (EApp (EVar "$core.display") (EApp (EVar "rawKindTy") (EVar "RawF64B")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "w") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString " = extractvalue "))) (EApp (EVar "$core.display") (EApp (EVar "rawKindTy") (EVar "RawF64B")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 1"))))) (DoExpr (ETuple (EVar "d") (EVar "w")))))
(DTypeSig true "packFloat" (TyFun (TyCon "Emit") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String"))))
(DFunDef false "packFloat" ((PVar "e") (PTuple (PVar "d") (PVar "w"))) (EBlock (DoLet false false (PVar "ty") (EApp (EVar "rawKindTy") (EVar "RawF64B"))) (DoLet false false (PVar "half") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "half"))) (ELit (LString " = insertvalue "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " undef, double "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = insertvalue "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "half"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ", 1"))))) (DoExpr (EVar "r"))))
(DTypeSig true "emitRawWordRet" (TyFun (TyCon "Emit") (TyFun (TyCon "RawKind") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "emitRawWordRet" ((PVar "e") (PVar "k") (PVar "v")) (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ret ")) (EApp (EVar "$core.display") (EApp (EVar "rawKindTy") (EVar "k")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "rawOfWord") (EVar "e")) (EVar "k")) (EVar "v")))) (ELit (LString "")))))
(DTypeSig true "emitJoinedRet" (TyFun (TyCon "Emit") (TyFun (TyCon "TailDefine") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "emitJoinedRet" ((PVar "e") (PVar "self") (PVar "word")) (EIf (EApp (EVar "isRawWord") (EApp (EVar "tailDefineRet") (EVar "self"))) (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "word"))) (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "directCallWith" false) (mem "rtLine" false) (mem "i64Ops" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "TailDefine" false) (mem "Emit" false) (mem "tailDefineRet" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "withProgramScope" false) (mem "freshReg" false) (mem "liftDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeaderAs" false) (mem "emitEntryAlloca" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "RawKind" true) (mem "rawKindTy" false) (mem "isRawWord" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "LlvmSymbol" true) (mem "Prototype" true))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallModifier" true))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "ctorTagShift" false) (mem "reservedTypeBase" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true))))
(DUse false (UseGroup ("list") ((mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DTypeSig true "untagInt" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "untagInt" ((PVar "e") (PVar "v")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = ashr i64 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ", 1"))))) (DoExpr (EVar "r"))))
(DTypeSig true "tagInt" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "tagInt" ((PVar "e") (PVar "v")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString " = shl i64 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ", 1"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = or i64 "))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ", 1"))))) (DoExpr (EVar "r"))))
(DTypeSig true "ensureFloatDot" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ensureFloatDot" ((PVar "s")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "nan"))) (EVar "s")) (EApp (EApp (EVar "startsWith") (ELit (LString "inf"))) (EVar "s"))) (EApp (EApp (EVar "startsWith") (ELit (LString "-inf"))) (EVar "s"))) (EVar "s") (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "."))) (EVar "s")) (arm (PCon "Some" PWild) () (EVar "s")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "e"))) (EVar "s")) (arm (PCon "Some" (PVar "i")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "s")))) (ELit (LString ".0e"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))) (ELit (LString "")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "E"))) (EVar "s")) (arm (PCon "Some" (PVar "i")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "s")))) (ELit (LString ".0E"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EVar "s") (ELit (LString ".0")))))))))))
(DTypeSig true "boxFloat" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "boxFloat" ((PVar "e") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "boxScalar") (EVar "e")) (ELit (LInt 2))) (ELit (LString "double"))) (EVar "d")))
(DTypeSig true "u64CellTag" (TyCon "Int"))
(DFunDef false "u64CellTag" () (EBinOp "*" (EBinOp "+" (EVar "reservedTypeBase") (ELit (LInt 5))) (EVar "ctorTagShift")))
(DTypeSig true "i64CellTag" (TyCon "Int"))
(DFunDef false "i64CellTag" () (EBinOp "*" (EBinOp "+" (EVar "reservedTypeBase") (ELit (LInt 6))) (EVar "ctorTagShift")))
(DTypeSig true "boxU64" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "boxU64" ((PVar "e") (PVar "x")) (EApp (EApp (EApp (EVar "boxCell64") (EVar "e")) (EVar "u64CellTag")) (EVar "x")))
(DTypeSig true "boxI64" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "boxI64" ((PVar "e") (PVar "x")) (EApp (EApp (EApp (EVar "boxCell64") (EVar "e")) (EVar "i64CellTag")) (EVar "x")))
(DTypeSig true "boxW64" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "boxW64" ((PVar "e") (PVar "signed") (PVar "x")) (EIf (EVar "signed") (EApp (EApp (EVar "boxI64") (EVar "e")) (EVar "x")) (EApp (EApp (EVar "boxU64") (EVar "e")) (EVar "x"))))
(DTypeSig true "w64LTy" (TyFun (TyCon "Bool") (TyCon "LTy")))
(DFunDef false "w64LTy" ((PVar "signed")) (EIf (EVar "signed") (EVar "LTI64") (EVar "LTU64")))
(DTypeSig false "boxCell64" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "boxCell64" ((PVar "e") (PVar "tag") (PVar "x")) (EApp (EApp (EApp (EApp (EVar "boxScalar") (EVar "e")) (EVar "tag")) (ELit (LString "i64"))) (EVar "x")))
(DTypeSig false "boxScalar" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "boxScalar" ((PVar "e") (PVar "header") (PVar "ty") (PVar "x")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "p")) (ELit (LString "ptr"))) (ELit (LString "mdk_alloc_atomic"))) (EApp (EVar "i64Ops") (EListLit (ELit (LString "16"))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "header")))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))))) (DoLet false false (PVar "xp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "xp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 8"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "xp"))) (ELit (LString ""))))) (DoLet false false (PVar "w") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString " = ptrtoint ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " to i64"))))) (DoExpr (EVar "w"))))
(DTypeSig true "unboxU64" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unboxU64" ((PVar "e") (PVar "v")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "xp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "xp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 8"))))) (DoLet false false (PVar "x") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "xp"))) (ELit (LString ""))))) (DoExpr (EVar "x"))))
(DTypeSig true "unboxFloat" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unboxFloat" ((PVar "e") (PVar "v")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "dp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "dp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 8"))))) (DoLet false false (PVar "d") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString " = load double, ptr "))) (EApp (EVar "$core.display") (EVar "dp"))) (ELit (LString ""))))) (DoExpr (EVar "d"))))
(DTypeSig true "tagW32" (TyFun (TyCon "Emit") (TyFun (TyCon "RawKind") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "tagW32" ((PVar "e") (PCon "RawI32") (PVar "r")) (EApp (EApp (EVar "tagI32") (EVar "e")) (EVar "r")))
(DFunDef false "tagW32" ((PVar "e") PWild (PVar "r")) (EApp (EApp (EVar "tagU32") (EVar "e")) (EVar "r")))
(DTypeSig true "boxesHandedOn" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "boxesHandedOn" ((PVar "env") (PVar "kinds") (PVar "args")) (ELetGroup ((lgb "handed" (clause ((PTuple (PCon "RawF64B") (PCon "CVar" (PVar "x") PWild))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple PWild (PCon "LTFloatS"))) () (EListLit (EVar "x"))) (arm PWild () (EListLit)))) (clause (PWild) (EListLit)))) (EApp (EApp (EDictApp "flatMap") (EVar "handed")) (EApp (EApp (EVar "zip") (EVar "kinds")) (EVar "args")))))
(DTypeSig true "loadBoxSlot" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "loadBoxSlot" ((PVar "e") (PVar "reg")) (EBlock (DoLet false false (PVar "w") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EApp (EVar "boxSlot") (EVar "reg")))) (ELit (LString ""))))) (DoExpr (EVar "w"))))
(DTypeSig true "rawOfWord" (TyFun (TyCon "Emit") (TyFun (TyCon "RawKind") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "rawOfWord" ((PVar "e") (PCon "RawU64") (PVar "w")) (EApp (EApp (EVar "unboxU64") (EVar "e")) (EVar "w")))
(DFunDef false "rawOfWord" ((PVar "e") (PCon "RawU32") (PVar "w")) (EApp (EApp (EVar "untagU32") (EVar "e")) (EVar "w")))
(DFunDef false "rawOfWord" ((PVar "e") (PCon "RawI32") (PVar "w")) (EApp (EApp (EVar "untagU32") (EVar "e")) (EVar "w")))
(DFunDef false "rawOfWord" ((PVar "e") (PCon "RawF64") (PVar "w")) (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "w")))
(DFunDef false "rawOfWord" ((PVar "e") (PCon "RawF64B") (PVar "w")) (EApp (EApp (EVar "packFloat") (EVar "e")) (ETuple (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "w")) (EVar "w"))))
(DFunDef false "rawOfWord" (PWild (PCon "RawWord") (PVar "w")) (EVar "w"))
(DTypeSig true "wordOfRaw" (TyFun (TyCon "Emit") (TyFun (TyCon "RawKind") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "wordOfRaw" ((PVar "e") (PCon "RawU64") (PVar "r")) (EApp (EApp (EVar "boxU64") (EVar "e")) (EVar "r")))
(DFunDef false "wordOfRaw" ((PVar "e") (PCon "RawU32") (PVar "r")) (EApp (EApp (EVar "tagU32") (EVar "e")) (EVar "r")))
(DFunDef false "wordOfRaw" ((PVar "e") (PCon "RawI32") (PVar "r")) (EApp (EApp (EVar "tagI32") (EVar "e")) (EVar "r")))
(DFunDef false "wordOfRaw" ((PVar "e") (PCon "RawF64") (PVar "r")) (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "r")))
(DFunDef false "wordOfRaw" ((PVar "e") (PCon "RawF64B") (PVar "r")) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "w")) (EApp (EApp (EVar "unpackFloat") (EVar "e")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "floatBox") (EVar "e")) (EVar "d")) (EVar "w")))))
(DFunDef false "wordOfRaw" (PWild (PCon "RawWord") (PVar "r")) (EVar "r"))
(DTypeSig true "tagU32" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "tagU32" ((PVar "e") (PVar "r")) (EBlock (DoLet false false (PVar "z") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "z"))) (ELit (LString " = zext i32 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " to i64"))))) (DoExpr (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "z")))))
(DTypeSig true "tagI32" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "tagI32" ((PVar "e") (PVar "r")) (EBlock (DoLet false false (PVar "z") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "z"))) (ELit (LString " = sext i32 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " to i64"))))) (DoExpr (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "z")))))
(DTypeSig true "untagU32" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "untagU32" ((PVar "e") (PVar "w")) (EBlock (DoLet false false (PVar "u") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "u"))) (ELit (LString " = lshr i64 "))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ", 1"))))) (DoLet false false (PVar "t") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString " = trunc i64 "))) (EApp (EVar "$core.display") (EVar "u"))) (ELit (LString " to i32"))))) (DoExpr (EVar "t"))))
(DTypeSig true "u32Const" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "u32Const" ((PVar "n")) (EBlock (DoLet false false (PVar "m") (EApp (EApp (EVar "bitAnd") (EVar "n")) (ELit (LInt 4294967295)))) (DoExpr (EApp (EVar "intToString") (EIf (EBinOp ">=" (EVar "m") (ELit (LInt 2147483648))) (EBinOp "-" (EVar "m") (ELit (LInt 4294967296))) (EVar "m"))))))
(DTypeSig true "copyDouble" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "copyDouble" ((PVar "e") (PVar "d")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = bitcast double "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString " to double"))))) (DoExpr (EVar "r"))))
(DTypeSig true "openBoxSlot" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "LTy")))))
(DFunDef false "openBoxSlot" ((PVar "e") (PVar "reg") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "emitEntryAlloca") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "boxSlot") (EVar "reg")))) (ELit (LString " = alloca i64"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EApp (EVar "boxSlot") (EVar "reg")))) (ELit (LString ""))))) (DoExpr (EVar "LTFloatS"))))
(DTypeSig true "boxSlot" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "boxSlot" ((PVar "reg")) (EBinOp "++" (EVar "reg") (ELit (LString ".box"))))
(DTypeSig true "floatBox" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "floatBox" ((PVar "e") (PVar "d") (PVar "w")) (EBlock (DoLet false false (PVar "sym") (EApp (EVar "LN.llvmName") (EVar "LN.LFloatBox"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "sym")) (EUnOp "!" (EFieldAccess (EVar "e") "sharedCallHelpers")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "sharedCallHelpers")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (ELit LUnit)) (EUnOp "!" (EFieldAccess (EVar "e") "sharedCallHelpers"))))) (DoExpr (EApp (EApp (EVar "withProgramScope") (EVar "e")) (ELam (PWild) (EApp (EApp (EVar "emitFloatBoxHelper") (EVar "e")) (EVar "sym")))))) (ELit LUnit))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "directCallWith") (EVar "e")) (EVar "NoTailCall")) (EApp (EVar "Generated") (EVar "sym"))) (ELit (LString "i64"))) (EListLit (ETuple (ELit (LString "double")) (EVar "d")) (ETuple (ELit (LString "i64")) (EVar "w"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
(DTypeSig false "emitFloatBoxHelper" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "emitFloatBoxHelper" ((PVar "e") (PVar "sym")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "LiftedDefine")) (EVar "sym")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (ELit (LString "i64"))) (EListLit (EApp (EApp (EVar "LlvmParam") (ELit (LString "double"))) (ELit (LString "%d"))) (EApp (EApp (EVar "LlvmParam") (ELit (LString "i64"))) (ELit (LString "%box"))))) (ELit (LString " alwaysinline"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %none = icmp eq i64 %box, 0")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  br i1 %none, label %make, label %have")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "have:")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret i64 %box")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "make:")))) (DoLet false false (PVar "w") (EApp (EApp (EVar "boxFloat") (EVar "e")) (ELit (LString "%d")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ret i64 ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "")))))))))
(DTypeSig true "unpackFloat" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "unpackFloat" ((PVar "e") (PVar "r")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString " = extractvalue "))) (EApp (EVar "$core.display") (EApp (EVar "rawKindTy") (EVar "RawF64B")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "w") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString " = extractvalue "))) (EApp (EVar "$core.display") (EApp (EVar "rawKindTy") (EVar "RawF64B")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 1"))))) (DoExpr (ETuple (EVar "d") (EVar "w")))))
(DTypeSig true "packFloat" (TyFun (TyCon "Emit") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String"))))
(DFunDef false "packFloat" ((PVar "e") (PTuple (PVar "d") (PVar "w"))) (EBlock (DoLet false false (PVar "ty") (EApp (EVar "rawKindTy") (EVar "RawF64B"))) (DoLet false false (PVar "half") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "half"))) (ELit (LString " = insertvalue "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " undef, double "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = insertvalue "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "half"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ", 1"))))) (DoExpr (EVar "r"))))
(DTypeSig true "emitRawWordRet" (TyFun (TyCon "Emit") (TyFun (TyCon "RawKind") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "emitRawWordRet" ((PVar "e") (PVar "k") (PVar "v")) (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ret ")) (EApp (EVar "$core.display") (EApp (EVar "rawKindTy") (EVar "k")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "rawOfWord") (EVar "e")) (EVar "k")) (EVar "v")))) (ELit (LString "")))))
(DTypeSig true "emitJoinedRet" (TyFun (TyCon "Emit") (TyFun (TyCon "TailDefine") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "emitJoinedRet" ((PVar "e") (PVar "self") (PVar "word")) (EIf (EApp (EVar "isRawWord") (EApp (EVar "tailDefineRet") (EVar "self"))) (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "word"))) (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable")))))
