# META
source_lines=368
stages=DESUGAR,MARK
# SOURCE
-- The array and byte-block externs.  An `Array` is an `$arr`, whose elements are
-- `(ref eq)`; a byte block is a bare `$u8arr`.
--
-- A call moves its operands into scratch locals only once all of them are on the stack:
-- an operand is emitted at the call's own depth, so a call nested in it uses the same
-- locals.  Operands are in the order of `stdlib/runtime.mdk`, which has the index or the
-- size first and the container last; the instructions want them the other way round.

import backend.wasm_emit_calls.{
  CallEndW(..), applyW, boxIntW, rtCallW, unboxIntW
}
import backend.wasm_emit_extern_call.{
  ExternCallW(..), OperandW(..), asArray, asBlock, asRef, asStoredFloat, asStr,
  inlineW, runtimeW, unitW
}
import backend.wasm_emit_lines.{labelName}
import backend.wasm_emit_locals.{scratchLocal}
import backend.wasm_emit_prog.{Prog(..)}
import backend.wasm_symbol_names as WN

export
arrayExternW : Prog -> Int -> String -> Option ExternCallW
arrayExternW prog d = row
  where
    row "arrayLength" = inlineW [asArray] (_ => ["array.len", "ref.i31"])
    row "arrayGetUnsafe" = inlineW [AsIndex, asArray] (_ => arrayGetW prog d)
    row "arraySetUnsafe" =
      inlineW [AsIndex, asRef, asArray] (_ => arraySetW prog d)
    row "arrayMake" = inlineW [asRef, asRef] (_ => arrayMakeW prog d)
    row "arrayMakeWith" = inlineW [asRef, asRef] (_ => arrayMakeWithW prog d)
    row "arrayFromList" = inlineW [asRef] (_ => arrayFromListW prog d)
    row "arrayCopy" = inlineW [asArray] (_ => arrayCopyW prog d)
    row "arrayBlit" =
      inlineW
        [asRef, asRef, asRef, asRef, Converted unboxI31W]
        (_ => arrayBlitW prog d)
    row "arrayFill" = inlineW [asRef, asArray] (_ => arrayFillW prog d)
    row "floatToBytes64" = inlineW [asStoredFloat] (_ => floatToBytesW prog d)
    row "bytesToFloat64" = inlineW [asRef, asRef] (_ => bytesToFloatW prog d)
    row _ = None

export
byteBlockExternW : Prog -> Int -> String -> Option ExternCallW
byteBlockExternW prog d = row
  where
    row "byteBlockMake" =
      inlineW
        [Constant ["i32.const 0"], asRef]
        (_ => [rtCallW prog "mdk_bb_size" 1, "array.new $u8arr"])
    row "byteBlockLength" = inlineW [asBlock] (_ => ["array.len", "ref.i31"])
    row "byteBlockGetUnsafe" = inlineW [AsI32, asRef] (_ => blockGetW prog d)
    row "byteBlockSetUnsafe" =
      inlineW [AsI32, AsLowI32, asRef] (_ => blockSetW prog d)
    row "byteBlockCopyUnsafe" = inlineW [asRef, asRef] (_ => blockCopyW prog d)
    row "byteBlockBlit" =
      inlineW [asRef, asRef, asRef, AsI32, AsI32] (_ => blockBlitW prog d)
    row "byteBlockFromIntArray" =
      runtimeW prog [asArray] "mdk_bb_from_int_array" []
    row "byteBlockToIntArray" = runtimeW prog [asBlock] "mdk_bb_to_int_array" []
    row "byteBlockFromString" = runtimeW prog [asStr] "mdk_bb_from_string" []
    row "byteBlockToString" = runtimeW prog [asBlock] "mdk_bb_to_string" []
    row "byteBlockWriteStdout" =
      runtimeW prog [asBlock] "mdk_bb_write_stdout" unitW
    row "byteBlockWriteStderr" =
      runtimeW prog [asBlock] "mdk_eprint_bytes" unitW
    row "sha256Native" = runtimeW prog [asBlock] "mdk_sha256" []
    row _ = None

unboxI31W : List String
unboxI31W = ["ref.cast (ref i31)", "i31.get_s"]

get : String -> String
get local = "local.get " ++ local

set : String -> String
set local = "local.set " ++ local

arrayGetW : Prog -> Int -> List String
arrayGetW prog d =
  let arr = scratchLocal prog WN.W7Aexarr d
  let i = scratchLocal prog WN.W7Aexi d
  [set arr, set i, get arr, get i, "array.get $arr", "ref.as_non_null"]

arraySetW : Prog -> Int -> List String
arraySetW prog d =
  let arr = scratchLocal prog WN.W7Aexarr d
  let i = scratchLocal prog WN.W7Aexi d
  let v = scratchLocal prog WN.W7Aexv d
  [set arr, set v, set i, get arr, get i, get v, "array.set $arr"] ++ unitW

-- the size is checked once the initial value is computed too
arrayMakeW : Prog -> Int -> List String
arrayMakeW prog d =
  let n = scratchLocal prog WN.W7Aexn d
  let v = scratchLocal prog WN.W7Aexv d
  [
    set v,
    rtCallW prog "mdk_array_size" 1,
    set n,
    get v,
    get n,
    "array.new $arr",
  ]

-- [arr] holds a new array of [n] elements, each to be written over
newArrayW : List String -> String -> List String
newArrayW n arr = ["i32.const 0", "ref.i31"] ++ n ++ ["array.new $arr", set arr]

addOneW : String -> List String
addOneW i = [get i, "i32.const 1", "i32.add", set i]

arrayMakeWithW : Prog -> Int -> List String
arrayMakeWithW prog d =
  let arr = scratchLocal prog WN.W7Aexarr d
  let i = scratchLocal prog WN.W7Aexi d
  let n = scratchLocal prog WN.W7Aexn d
  let f = scratchLocal prog WN.W7Aexf d
  [set f, rtCallW prog "mdk_array_size" 1, set n]
    ++ newArrayW [get n] arr
    ++ ["i32.const 0", set i]
    ++ loopW
      WN.WLabelAexd
      WN.WLabelAexl
      d
      [get i, get n, "i32.ge_s"]
      ([get arr, "ref.as_non_null", get i, get f, get i, "ref.i31"]
        ++ applyW prog CallValueW 1
        ++ ["array.set $arr"]
        ++ addOneW i)
    ++ [get arr, "ref.as_non_null"]

-- [body] again and again until [done] leaves a true i32
loopW : WN.WasmGeneratedFamily ->
  WN.WasmGeneratedFamily ->
  Int ->
  List String ->
  List String ->
  List String
loopW exit again d done body =
  ["block " ++ labelName exit d, "loop " ++ labelName again d]
    ++ done
    ++ ["br_if " ++ labelName exit d]
    ++ body
    ++ ["br " ++ labelName again d, "end", "end"]

-- one pass over the list to size the array, and one to fill it
arrayFromListW : Prog -> Int -> List String
arrayFromListW prog d =
  let arr = scratchLocal prog WN.W7Aexarr d
  let i = scratchLocal prog WN.W7Aexi d
  let n = scratchLocal prog WN.W7Aexn d
  let rest = scratchLocal prog WN.W7Aexlst d
  let list = scratchLocal prog WN.W7Aexv d
  let atEnd = [get rest, "ref.test (ref i31)"]
  let consField k =
    [get rest, "ref.cast (ref $C_Cons)", "struct.get $C_Cons " ++ k]
  let next = consField "2" ++ [set rest]
  ["local.tee " ++ list, set rest, "i32.const 0", set n]
    ++ loopW WN.WLabelAexcd WN.WLabelAexcl d atEnd (addOneW n ++ next)
    ++ newArrayW [get n] arr
    ++ [get list, set rest, "i32.const 0", set i]
    ++ loopW
      WN.WLabelAexfd
      WN.WLabelAexfl
      d
      atEnd
      ([get arr, "ref.as_non_null", get i]
        ++ consField "1"
        ++ ["array.set $arr"]
        ++ addOneW i
        ++ next)
    ++ [get arr, "ref.as_non_null"]

arrayCopyW : Prog -> Int -> List String
arrayCopyW prog d =
  let src = scratchLocal prog WN.W7Aexarr d
  let dst = scratchLocal prog WN.W7Raarr d
  let n = scratchLocal prog WN.W7Aexn d
  [set src, get src, "ref.as_non_null", "array.len", set n]
    ++ newArrayW [get n] dst
    ++ [
      get dst,
      "ref.as_non_null",
      "i32.const 0",
      get src,
      "ref.as_non_null",
      "i32.const 0",
      get n,
      "array.copy $arr $arr",
      get dst,
      "ref.as_non_null",
    ]

arrayBlitW : Prog -> Int -> List String
arrayBlitW prog d =
  let src = scratchLocal prog WN.W7Aexarr d
  let dst = scratchLocal prog WN.W7Raarr d
  let srcOff = scratchLocal prog WN.W7Aexf d
  let dstOff = scratchLocal prog WN.W7Aexv d
  let n = scratchLocal prog WN.W7Aexn d
  [set n, set dstOff]
    ++ ["ref.cast (ref $arr)", set dst, set srcOff]
    ++ ["ref.cast (ref $arr)", set src]
    ++ [get dst, get dstOff]
    ++ unboxI31W
    ++ [get src, get srcOff]
    ++ unboxI31W
    ++ [get n, "array.copy $arr $arr"]
    ++ unitW

arrayFillW : Prog -> Int -> List String
arrayFillW prog d =
  let arr = scratchLocal prog WN.W7Aexarr d
  let v = scratchLocal prog WN.W7Aexv d
  [
      set arr,
      set v,
      get arr,
      "i32.const 0",
      get v,
      get arr,
      "array.len",
      "array.fill $arr",
    ]
    ++ unitW

-- An f64's eight bytes, the most significant first.
floatByteIndexes : List Int
floatByteIndexes = [0, 1, 2, 3, 4, 5, 6, 7]

floatToBytesW : Prog -> Int -> List String
floatToBytesW prog d =
  let arr = scratchLocal prog WN.W7Aexarr d
  let bits = scratchLocal prog WN.W7Aexbits d
  ["i64.reinterpret_f64", set bits]
    ++ newArrayW ["i32.const 8"] arr
    ++ flatMap (storeByteW prog arr bits) floatByteIndexes
    ++ [get arr, "ref.as_non_null"]

-- `arr[i]` is byte [i] of [bits]
storeByteW : Prog -> String -> String -> Int -> List String
storeByteW prog arr bits i = [
  get arr,
  "ref.as_non_null",
  "i32.const " ++ intToString i,
  get bits,
  "i64.const " ++ intToString (8 * (7 - i)),
  "i64.shr_u",
  "i64.const 255",
  "i64.and",
  boxIntW prog,
  "array.set $arr",
]

bytesToFloatW : Prog -> Int -> List String
bytesToFloatW prog d =
  let arr = scratchLocal prog WN.W7Aexarr d
  let off = scratchLocal prog WN.W7Aexi d
  let bits = scratchLocal prog WN.W7Aexbits d
  let boxedOff = scratchLocal prog WN.W7Aexv d
  [
      set boxedOff,
      "ref.cast (ref $arr)",
      set arr,
      get boxedOff,
      get arr,
      "ref.as_non_null",
      "array.len",
      rtCallW prog "mdk_float64_offset" 2,
      set off,
      "i64.const 0",
      set bits,
    ]
    ++ flatMap (loadByteW prog arr off bits) floatByteIndexes
    ++ [get bits, "f64.reinterpret_i64", "struct.new $float"]

-- `arr[off + i]` becomes byte [i] of [bits]
loadByteW : Prog -> String -> String -> String -> Int -> List String
loadByteW prog arr off bits i = [
  get arr,
  "ref.as_non_null",
  get off,
  "i32.const " ++ intToString i,
  "i32.add",
  "array.get $arr",
  "ref.as_non_null",
  unboxIntW prog,
  "i64.const 255",
  "i64.and",
  "i64.const " ++ intToString (8 * (7 - i)),
  "i64.shl",
  get bits,
  "i64.or",
  set bits,
]

blockGetW : Prog -> Int -> List String
blockGetW prog d =
  let i = scratchLocal prog WN.W7Aexi d
  let b = scratchLocal prog WN.W7Aexv d
  [
    set b,
    set i,
    get b,
    "ref.cast (ref $u8arr)",
    get i,
    "array.get_u $u8arr",
    "ref.i31",
  ]

-- An i8 element keeps the low eight bits of what is stored, so the mask changes
-- nothing: it states what the element is.
blockSetW : Prog -> Int -> List String
blockSetW prog d =
  let i = scratchLocal prog WN.W7Aexi d
  let v = scratchLocal prog WN.W7Aexn d
  let b = scratchLocal prog WN.W7Aexv d
  [
      set b,
      set v,
      set i,
      get b,
      "ref.cast (ref $u8arr)",
      get i,
      get v,
      "i32.const 255",
      "i32.and",
      "array.set $u8arr",
    ]
    ++ unitW

blockCopyW : Prog -> Int -> List String
blockCopyW prog d =
  let b = scratchLocal prog WN.W7Aexv d
  [
    set b,
    rtCallW prog "mdk_bb_size" 1,
    get b,
    "ref.cast (ref $u8arr)",
    rtCallW prog "mdk_bb_copy" 2,
  ]

-- The source offset stays boxed until it is read back, since a call has two i32
-- scratch locals and not three.  `array.copy` answers for blocks that overlap.
blockBlitW : Prog -> Int -> List String
blockBlitW prog d =
  let src = scratchLocal prog WN.W7Aexv d
  let dst = scratchLocal prog WN.W7Aexf d
  let srcOff = scratchLocal prog WN.W7Aexlst d
  let dstOff = scratchLocal prog WN.W7Aexi d
  let n = scratchLocal prog WN.W7Aexn d
  [
      set n,
      set dstOff,
      set dst,
      set srcOff,
      set src,
      get dst,
      "ref.cast (ref $u8arr)",
      get dstOff,
      get src,
      "ref.cast (ref $u8arr)",
      get srcOff,
      rtCallW prog "mdk_int_i32" 1,
      get n,
      "array.copy $u8arr $u8arr",
    ]
    ++ unitW
# DESUGAR
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "CallEndW" true) (mem "applyW" false) (mem "boxIntW" false) (mem "rtCallW" false) (mem "unboxIntW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_extern_call") ((mem "ExternCallW" true) (mem "OperandW" true) (mem "asArray" false) (mem "asBlock" false) (mem "asRef" false) (mem "asStoredFloat" false) (mem "asStr" false) (mem "inlineW" false) (mem "runtimeW" false) (mem "unitW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "labelName" false))))
(DUse false (UseGroup ("backend" "wasm_emit_locals") ((mem "scratchLocal" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true))))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DTypeSig true "arrayExternW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ExternCallW"))))))
(DFunDef false "arrayExternW" ((PVar "prog") (PVar "d")) (ELetGroup ((lgb "row" (clause ((PLit (LString "arrayLength"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asArray"))) (ELam (PWild) (EListLit (ELit (LString "array.len")) (ELit (LString "ref.i31")))))) (clause ((PLit (LString "arrayGetUnsafe"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "AsIndex") (EVar "asArray"))) (ELam (PWild) (EApp (EApp (EVar "arrayGetW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "arraySetUnsafe"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "AsIndex") (EVar "asRef") (EVar "asArray"))) (ELam (PWild) (EApp (EApp (EVar "arraySetW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "arrayMake"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef") (EVar "asRef"))) (ELam (PWild) (EApp (EApp (EVar "arrayMakeW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "arrayMakeWith"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef") (EVar "asRef"))) (ELam (PWild) (EApp (EApp (EVar "arrayMakeWithW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "arrayFromList"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef"))) (ELam (PWild) (EApp (EApp (EVar "arrayFromListW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "arrayCopy"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asArray"))) (ELam (PWild) (EApp (EApp (EVar "arrayCopyW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "arrayBlit"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef") (EVar "asRef") (EVar "asRef") (EVar "asRef") (EApp (EVar "Converted") (EVar "unboxI31W")))) (ELam (PWild) (EApp (EApp (EVar "arrayBlitW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "arrayFill"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef") (EVar "asArray"))) (ELam (PWild) (EApp (EApp (EVar "arrayFillW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "floatToBytes64"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asStoredFloat"))) (ELam (PWild) (EApp (EApp (EVar "floatToBytesW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "bytesToFloat64"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef") (EVar "asRef"))) (ELam (PWild) (EApp (EApp (EVar "bytesToFloatW") (EVar "prog")) (EVar "d"))))) (clause (PWild) (EVar "None")))) (EVar "row")))
(DTypeSig true "byteBlockExternW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ExternCallW"))))))
(DFunDef false "byteBlockExternW" ((PVar "prog") (PVar "d")) (ELetGroup ((lgb "row" (clause ((PLit (LString "byteBlockMake"))) (EApp (EApp (EVar "inlineW") (EListLit (EApp (EVar "Constant") (EListLit (ELit (LString "i32.const 0")))) (EVar "asRef"))) (ELam (PWild) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_bb_size"))) (ELit (LInt 1))) (ELit (LString "array.new $u8arr")))))) (clause ((PLit (LString "byteBlockLength"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asBlock"))) (ELam (PWild) (EListLit (ELit (LString "array.len")) (ELit (LString "ref.i31")))))) (clause ((PLit (LString "byteBlockGetUnsafe"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "AsI32") (EVar "asRef"))) (ELam (PWild) (EApp (EApp (EVar "blockGetW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "byteBlockSetUnsafe"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "AsI32") (EVar "AsLowI32") (EVar "asRef"))) (ELam (PWild) (EApp (EApp (EVar "blockSetW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "byteBlockCopyUnsafe"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef") (EVar "asRef"))) (ELam (PWild) (EApp (EApp (EVar "blockCopyW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "byteBlockBlit"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef") (EVar "asRef") (EVar "asRef") (EVar "AsI32") (EVar "AsI32"))) (ELam (PWild) (EApp (EApp (EVar "blockBlitW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "byteBlockFromIntArray"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asArray"))) (ELit (LString "mdk_bb_from_int_array"))) (EListLit))) (clause ((PLit (LString "byteBlockToIntArray"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asBlock"))) (ELit (LString "mdk_bb_to_int_array"))) (EListLit))) (clause ((PLit (LString "byteBlockFromString"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr"))) (ELit (LString "mdk_bb_from_string"))) (EListLit))) (clause ((PLit (LString "byteBlockToString"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asBlock"))) (ELit (LString "mdk_bb_to_string"))) (EListLit))) (clause ((PLit (LString "byteBlockWriteStdout"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asBlock"))) (ELit (LString "mdk_bb_write_stdout"))) (EVar "unitW"))) (clause ((PLit (LString "byteBlockWriteStderr"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asBlock"))) (ELit (LString "mdk_eprint_bytes"))) (EVar "unitW"))) (clause ((PLit (LString "sha256Native"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asBlock"))) (ELit (LString "mdk_sha256"))) (EListLit))) (clause (PWild) (EVar "None")))) (EVar "row")))
(DTypeSig false "unboxI31W" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "unboxI31W" () (EListLit (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_s"))))
(DTypeSig false "get" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "get" ((PVar "local")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "local")))
(DTypeSig false "set" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "set" ((PVar "local")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "local")))
(DTypeSig false "arrayGetW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "arrayGetW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "arr") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexarr")) (EVar "d"))) (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexi")) (EVar "d"))) (DoExpr (EListLit (EApp (EVar "set") (EVar "arr")) (EApp (EVar "set") (EVar "i")) (EApp (EVar "get") (EVar "arr")) (EApp (EVar "get") (EVar "i")) (ELit (LString "array.get $arr")) (ELit (LString "ref.as_non_null"))))))
(DTypeSig false "arraySetW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "arraySetW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "arr") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexarr")) (EVar "d"))) (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexi")) (EVar "d"))) (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoExpr (EBinOp "++" (EListLit (EApp (EVar "set") (EVar "arr")) (EApp (EVar "set") (EVar "v")) (EApp (EVar "set") (EVar "i")) (EApp (EVar "get") (EVar "arr")) (EApp (EVar "get") (EVar "i")) (EApp (EVar "get") (EVar "v")) (ELit (LString "array.set $arr"))) (EVar "unitW")))))
(DTypeSig false "arrayMakeW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "arrayMakeW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexn")) (EVar "d"))) (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoExpr (EListLit (EApp (EVar "set") (EVar "v")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_array_size"))) (ELit (LInt 1))) (EApp (EVar "set") (EVar "n")) (EApp (EVar "get") (EVar "v")) (EApp (EVar "get") (EVar "n")) (ELit (LString "array.new $arr"))))))
(DTypeSig false "newArrayW" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "newArrayW" ((PVar "n") (PVar "arr")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "i32.const 0")) (ELit (LString "ref.i31"))) (EVar "n")) (EListLit (ELit (LString "array.new $arr")) (EApp (EVar "set") (EVar "arr")))))
(DTypeSig false "addOneW" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "addOneW" ((PVar "i")) (EListLit (EApp (EVar "get") (EVar "i")) (ELit (LString "i32.const 1")) (ELit (LString "i32.add")) (EApp (EVar "set") (EVar "i"))))
(DTypeSig false "arrayMakeWithW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "arrayMakeWithW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "arr") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexarr")) (EVar "d"))) (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexi")) (EVar "d"))) (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexn")) (EVar "d"))) (DoLet false false (PVar "f") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexf")) (EVar "d"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "set") (EVar "f")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_array_size"))) (ELit (LInt 1))) (EApp (EVar "set") (EVar "n"))) (EApp (EApp (EVar "newArrayW") (EListLit (EApp (EVar "get") (EVar "n")))) (EVar "arr"))) (EListLit (ELit (LString "i32.const 0")) (EApp (EVar "set") (EVar "i")))) (EApp (EApp (EApp (EApp (EApp (EVar "loopW") (EVar "WN.WLabelAexd")) (EVar "WN.WLabelAexl")) (EVar "d")) (EListLit (EApp (EVar "get") (EVar "i")) (EApp (EVar "get") (EVar "n")) (ELit (LString "i32.ge_s")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "get") (EVar "arr")) (ELit (LString "ref.as_non_null")) (EApp (EVar "get") (EVar "i")) (EApp (EVar "get") (EVar "f")) (EApp (EVar "get") (EVar "i")) (ELit (LString "ref.i31"))) (EApp (EApp (EApp (EVar "applyW") (EVar "prog")) (EVar "CallValueW")) (ELit (LInt 1)))) (EListLit (ELit (LString "array.set $arr")))) (EApp (EVar "addOneW") (EVar "i"))))) (EListLit (EApp (EVar "get") (EVar "arr")) (ELit (LString "ref.as_non_null")))))))
(DTypeSig false "loopW" (TyFun (TyCon "WN.WasmGeneratedFamily") (TyFun (TyCon "WN.WasmGeneratedFamily") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "loopW" ((PVar "exit") (PVar "again") (PVar "d") (PVar "done") (PVar "body")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "block ")) (EApp (EApp (EVar "labelName") (EVar "exit")) (EVar "d"))) (EBinOp "++" (ELit (LString "loop ")) (EApp (EApp (EVar "labelName") (EVar "again")) (EVar "d")))) (EVar "done")) (EListLit (EBinOp "++" (ELit (LString "br_if ")) (EApp (EApp (EVar "labelName") (EVar "exit")) (EVar "d"))))) (EVar "body")) (EListLit (EBinOp "++" (ELit (LString "br ")) (EApp (EApp (EVar "labelName") (EVar "again")) (EVar "d"))) (ELit (LString "end")) (ELit (LString "end")))))
(DTypeSig false "arrayFromListW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "arrayFromListW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "arr") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexarr")) (EVar "d"))) (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexi")) (EVar "d"))) (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexn")) (EVar "d"))) (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexlst")) (EVar "d"))) (DoLet false false (PVar "list") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoLet false false (PVar "atEnd") (EListLit (EApp (EVar "get") (EVar "rest")) (ELit (LString "ref.test (ref i31)")))) (DoLet false true (PVar "consField") (ELam ((PVar "k")) (EListLit (EApp (EVar "get") (EVar "rest")) (ELit (LString "ref.cast (ref $C_Cons)")) (EBinOp "++" (ELit (LString "struct.get $C_Cons ")) (EVar "k"))))) (DoLet false false (PVar "next") (EBinOp "++" (EApp (EVar "consField") (ELit (LString "2"))) (EListLit (EApp (EVar "set") (EVar "rest"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.tee ")) (EVar "list")) (EApp (EVar "set") (EVar "rest")) (ELit (LString "i32.const 0")) (EApp (EVar "set") (EVar "n"))) (EApp (EApp (EApp (EApp (EApp (EVar "loopW") (EVar "WN.WLabelAexcd")) (EVar "WN.WLabelAexcl")) (EVar "d")) (EVar "atEnd")) (EBinOp "++" (EApp (EVar "addOneW") (EVar "n")) (EVar "next")))) (EApp (EApp (EVar "newArrayW") (EListLit (EApp (EVar "get") (EVar "n")))) (EVar "arr"))) (EListLit (EApp (EVar "get") (EVar "list")) (EApp (EVar "set") (EVar "rest")) (ELit (LString "i32.const 0")) (EApp (EVar "set") (EVar "i")))) (EApp (EApp (EApp (EApp (EApp (EVar "loopW") (EVar "WN.WLabelAexfd")) (EVar "WN.WLabelAexfl")) (EVar "d")) (EVar "atEnd")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "get") (EVar "arr")) (ELit (LString "ref.as_non_null")) (EApp (EVar "get") (EVar "i"))) (EApp (EVar "consField") (ELit (LString "1")))) (EListLit (ELit (LString "array.set $arr")))) (EApp (EVar "addOneW") (EVar "i"))) (EVar "next")))) (EListLit (EApp (EVar "get") (EVar "arr")) (ELit (LString "ref.as_non_null")))))))
(DTypeSig false "arrayCopyW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "arrayCopyW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexarr")) (EVar "d"))) (DoLet false false (PVar "dst") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Raarr")) (EVar "d"))) (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexn")) (EVar "d"))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "set") (EVar "src")) (EApp (EVar "get") (EVar "src")) (ELit (LString "ref.as_non_null")) (ELit (LString "array.len")) (EApp (EVar "set") (EVar "n"))) (EApp (EApp (EVar "newArrayW") (EListLit (EApp (EVar "get") (EVar "n")))) (EVar "dst"))) (EListLit (EApp (EVar "get") (EVar "dst")) (ELit (LString "ref.as_non_null")) (ELit (LString "i32.const 0")) (EApp (EVar "get") (EVar "src")) (ELit (LString "ref.as_non_null")) (ELit (LString "i32.const 0")) (EApp (EVar "get") (EVar "n")) (ELit (LString "array.copy $arr $arr")) (EApp (EVar "get") (EVar "dst")) (ELit (LString "ref.as_non_null")))))))
(DTypeSig false "arrayBlitW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "arrayBlitW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexarr")) (EVar "d"))) (DoLet false false (PVar "dst") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Raarr")) (EVar "d"))) (DoLet false false (PVar "srcOff") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexf")) (EVar "d"))) (DoLet false false (PVar "dstOff") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexn")) (EVar "d"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "set") (EVar "n")) (EApp (EVar "set") (EVar "dstOff"))) (EListLit (ELit (LString "ref.cast (ref $arr)")) (EApp (EVar "set") (EVar "dst")) (EApp (EVar "set") (EVar "srcOff")))) (EListLit (ELit (LString "ref.cast (ref $arr)")) (EApp (EVar "set") (EVar "src")))) (EListLit (EApp (EVar "get") (EVar "dst")) (EApp (EVar "get") (EVar "dstOff")))) (EVar "unboxI31W")) (EListLit (EApp (EVar "get") (EVar "src")) (EApp (EVar "get") (EVar "srcOff")))) (EVar "unboxI31W")) (EListLit (EApp (EVar "get") (EVar "n")) (ELit (LString "array.copy $arr $arr")))) (EVar "unitW")))))
(DTypeSig false "arrayFillW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "arrayFillW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "arr") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexarr")) (EVar "d"))) (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoExpr (EBinOp "++" (EListLit (EApp (EVar "set") (EVar "arr")) (EApp (EVar "set") (EVar "v")) (EApp (EVar "get") (EVar "arr")) (ELit (LString "i32.const 0")) (EApp (EVar "get") (EVar "v")) (EApp (EVar "get") (EVar "arr")) (ELit (LString "array.len")) (ELit (LString "array.fill $arr"))) (EVar "unitW")))))
(DTypeSig false "floatByteIndexes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "floatByteIndexes" () (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7))))
(DTypeSig false "floatToBytesW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "floatToBytesW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "arr") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexarr")) (EVar "d"))) (DoLet false false (PVar "bits") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexbits")) (EVar "d"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "i64.reinterpret_f64")) (EApp (EVar "set") (EVar "bits"))) (EApp (EApp (EVar "newArrayW") (EListLit (ELit (LString "i32.const 8")))) (EVar "arr"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "storeByteW") (EVar "prog")) (EVar "arr")) (EVar "bits"))) (EVar "floatByteIndexes"))) (EListLit (EApp (EVar "get") (EVar "arr")) (ELit (LString "ref.as_non_null")))))))
(DTypeSig false "storeByteW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "storeByteW" ((PVar "prog") (PVar "arr") (PVar "bits") (PVar "i")) (EListLit (EApp (EVar "get") (EVar "arr")) (ELit (LString "ref.as_non_null")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "i"))) (EApp (EVar "get") (EVar "bits")) (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EBinOp "*" (ELit (LInt 8)) (EBinOp "-" (ELit (LInt 7)) (EVar "i"))))) (ELit (LString "i64.shr_u")) (ELit (LString "i64.const 255")) (ELit (LString "i64.and")) (EApp (EVar "boxIntW") (EVar "prog")) (ELit (LString "array.set $arr"))))
(DTypeSig false "bytesToFloatW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "bytesToFloatW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "arr") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexarr")) (EVar "d"))) (DoLet false false (PVar "off") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexi")) (EVar "d"))) (DoLet false false (PVar "bits") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexbits")) (EVar "d"))) (DoLet false false (PVar "boxedOff") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "set") (EVar "boxedOff")) (ELit (LString "ref.cast (ref $arr)")) (EApp (EVar "set") (EVar "arr")) (EApp (EVar "get") (EVar "boxedOff")) (EApp (EVar "get") (EVar "arr")) (ELit (LString "ref.as_non_null")) (ELit (LString "array.len")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_float64_offset"))) (ELit (LInt 2))) (EApp (EVar "set") (EVar "off")) (ELit (LString "i64.const 0")) (EApp (EVar "set") (EVar "bits"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EVar "loadByteW") (EVar "prog")) (EVar "arr")) (EVar "off")) (EVar "bits"))) (EVar "floatByteIndexes"))) (EListLit (EApp (EVar "get") (EVar "bits")) (ELit (LString "f64.reinterpret_i64")) (ELit (LString "struct.new $float")))))))
(DTypeSig false "loadByteW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "loadByteW" ((PVar "prog") (PVar "arr") (PVar "off") (PVar "bits") (PVar "i")) (EListLit (EApp (EVar "get") (EVar "arr")) (ELit (LString "ref.as_non_null")) (EApp (EVar "get") (EVar "off")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "i"))) (ELit (LString "i32.add")) (ELit (LString "array.get $arr")) (ELit (LString "ref.as_non_null")) (EApp (EVar "unboxIntW") (EVar "prog")) (ELit (LString "i64.const 255")) (ELit (LString "i64.and")) (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EBinOp "*" (ELit (LInt 8)) (EBinOp "-" (ELit (LInt 7)) (EVar "i"))))) (ELit (LString "i64.shl")) (EApp (EVar "get") (EVar "bits")) (ELit (LString "i64.or")) (EApp (EVar "set") (EVar "bits"))))
(DTypeSig false "blockGetW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "blockGetW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexi")) (EVar "d"))) (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoExpr (EListLit (EApp (EVar "set") (EVar "b")) (EApp (EVar "set") (EVar "i")) (EApp (EVar "get") (EVar "b")) (ELit (LString "ref.cast (ref $u8arr)")) (EApp (EVar "get") (EVar "i")) (ELit (LString "array.get_u $u8arr")) (ELit (LString "ref.i31"))))))
(DTypeSig false "blockSetW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "blockSetW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexi")) (EVar "d"))) (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexn")) (EVar "d"))) (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoExpr (EBinOp "++" (EListLit (EApp (EVar "set") (EVar "b")) (EApp (EVar "set") (EVar "v")) (EApp (EVar "set") (EVar "i")) (EApp (EVar "get") (EVar "b")) (ELit (LString "ref.cast (ref $u8arr)")) (EApp (EVar "get") (EVar "i")) (EApp (EVar "get") (EVar "v")) (ELit (LString "i32.const 255")) (ELit (LString "i32.and")) (ELit (LString "array.set $u8arr"))) (EVar "unitW")))))
(DTypeSig false "blockCopyW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "blockCopyW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoExpr (EListLit (EApp (EVar "set") (EVar "b")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_bb_size"))) (ELit (LInt 1))) (EApp (EVar "get") (EVar "b")) (ELit (LString "ref.cast (ref $u8arr)")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_bb_copy"))) (ELit (LInt 2)))))))
(DTypeSig false "blockBlitW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "blockBlitW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoLet false false (PVar "dst") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexf")) (EVar "d"))) (DoLet false false (PVar "srcOff") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexlst")) (EVar "d"))) (DoLet false false (PVar "dstOff") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexi")) (EVar "d"))) (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexn")) (EVar "d"))) (DoExpr (EBinOp "++" (EListLit (EApp (EVar "set") (EVar "n")) (EApp (EVar "set") (EVar "dstOff")) (EApp (EVar "set") (EVar "dst")) (EApp (EVar "set") (EVar "srcOff")) (EApp (EVar "set") (EVar "src")) (EApp (EVar "get") (EVar "dst")) (ELit (LString "ref.cast (ref $u8arr)")) (EApp (EVar "get") (EVar "dstOff")) (EApp (EVar "get") (EVar "src")) (ELit (LString "ref.cast (ref $u8arr)")) (EApp (EVar "get") (EVar "srcOff")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_int_i32"))) (ELit (LInt 1))) (EApp (EVar "get") (EVar "n")) (ELit (LString "array.copy $u8arr $u8arr"))) (EVar "unitW")))))
# MARK
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "CallEndW" true) (mem "applyW" false) (mem "boxIntW" false) (mem "rtCallW" false) (mem "unboxIntW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_extern_call") ((mem "ExternCallW" true) (mem "OperandW" true) (mem "asArray" false) (mem "asBlock" false) (mem "asRef" false) (mem "asStoredFloat" false) (mem "asStr" false) (mem "inlineW" false) (mem "runtimeW" false) (mem "unitW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "labelName" false))))
(DUse false (UseGroup ("backend" "wasm_emit_locals") ((mem "scratchLocal" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true))))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DTypeSig true "arrayExternW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ExternCallW"))))))
(DFunDef false "arrayExternW" ((PVar "prog") (PVar "d")) (ELetGroup ((lgb "row" (clause ((PLit (LString "arrayLength"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asArray"))) (ELam (PWild) (EListLit (ELit (LString "array.len")) (ELit (LString "ref.i31")))))) (clause ((PLit (LString "arrayGetUnsafe"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "AsIndex") (EVar "asArray"))) (ELam (PWild) (EApp (EApp (EVar "arrayGetW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "arraySetUnsafe"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "AsIndex") (EVar "asRef") (EVar "asArray"))) (ELam (PWild) (EApp (EApp (EVar "arraySetW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "arrayMake"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef") (EVar "asRef"))) (ELam (PWild) (EApp (EApp (EVar "arrayMakeW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "arrayMakeWith"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef") (EVar "asRef"))) (ELam (PWild) (EApp (EApp (EVar "arrayMakeWithW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "arrayFromList"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef"))) (ELam (PWild) (EApp (EApp (EVar "arrayFromListW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "arrayCopy"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asArray"))) (ELam (PWild) (EApp (EApp (EVar "arrayCopyW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "arrayBlit"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef") (EVar "asRef") (EVar "asRef") (EVar "asRef") (EApp (EVar "Converted") (EVar "unboxI31W")))) (ELam (PWild) (EApp (EApp (EVar "arrayBlitW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "arrayFill"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef") (EVar "asArray"))) (ELam (PWild) (EApp (EApp (EVar "arrayFillW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "floatToBytes64"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asStoredFloat"))) (ELam (PWild) (EApp (EApp (EVar "floatToBytesW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "bytesToFloat64"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef") (EVar "asRef"))) (ELam (PWild) (EApp (EApp (EVar "bytesToFloatW") (EVar "prog")) (EVar "d"))))) (clause (PWild) (EVar "None")))) (EVar "row")))
(DTypeSig true "byteBlockExternW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ExternCallW"))))))
(DFunDef false "byteBlockExternW" ((PVar "prog") (PVar "d")) (ELetGroup ((lgb "row" (clause ((PLit (LString "byteBlockMake"))) (EApp (EApp (EVar "inlineW") (EListLit (EApp (EVar "Constant") (EListLit (ELit (LString "i32.const 0")))) (EVar "asRef"))) (ELam (PWild) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_bb_size"))) (ELit (LInt 1))) (ELit (LString "array.new $u8arr")))))) (clause ((PLit (LString "byteBlockLength"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asBlock"))) (ELam (PWild) (EListLit (ELit (LString "array.len")) (ELit (LString "ref.i31")))))) (clause ((PLit (LString "byteBlockGetUnsafe"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "AsI32") (EVar "asRef"))) (ELam (PWild) (EApp (EApp (EVar "blockGetW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "byteBlockSetUnsafe"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "AsI32") (EVar "AsLowI32") (EVar "asRef"))) (ELam (PWild) (EApp (EApp (EVar "blockSetW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "byteBlockCopyUnsafe"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef") (EVar "asRef"))) (ELam (PWild) (EApp (EApp (EVar "blockCopyW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "byteBlockBlit"))) (EApp (EApp (EVar "inlineW") (EListLit (EVar "asRef") (EVar "asRef") (EVar "asRef") (EVar "AsI32") (EVar "AsI32"))) (ELam (PWild) (EApp (EApp (EVar "blockBlitW") (EVar "prog")) (EVar "d"))))) (clause ((PLit (LString "byteBlockFromIntArray"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asArray"))) (ELit (LString "mdk_bb_from_int_array"))) (EListLit))) (clause ((PLit (LString "byteBlockToIntArray"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asBlock"))) (ELit (LString "mdk_bb_to_int_array"))) (EListLit))) (clause ((PLit (LString "byteBlockFromString"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asStr"))) (ELit (LString "mdk_bb_from_string"))) (EListLit))) (clause ((PLit (LString "byteBlockToString"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asBlock"))) (ELit (LString "mdk_bb_to_string"))) (EListLit))) (clause ((PLit (LString "byteBlockWriteStdout"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asBlock"))) (ELit (LString "mdk_bb_write_stdout"))) (EVar "unitW"))) (clause ((PLit (LString "byteBlockWriteStderr"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asBlock"))) (ELit (LString "mdk_eprint_bytes"))) (EVar "unitW"))) (clause ((PLit (LString "sha256Native"))) (EApp (EApp (EApp (EApp (EVar "runtimeW") (EVar "prog")) (EListLit (EVar "asBlock"))) (ELit (LString "mdk_sha256"))) (EListLit))) (clause (PWild) (EVar "None")))) (EVar "row")))
(DTypeSig false "unboxI31W" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "unboxI31W" () (EListLit (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_s"))))
(DTypeSig false "get" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "get" ((PVar "local")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "local")))
(DTypeSig false "set" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "set" ((PVar "local")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "local")))
(DTypeSig false "arrayGetW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "arrayGetW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "arr") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexarr")) (EVar "d"))) (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexi")) (EVar "d"))) (DoExpr (EListLit (EApp (EVar "set") (EVar "arr")) (EApp (EVar "set") (EVar "i")) (EApp (EVar "get") (EVar "arr")) (EApp (EVar "get") (EVar "i")) (ELit (LString "array.get $arr")) (ELit (LString "ref.as_non_null"))))))
(DTypeSig false "arraySetW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "arraySetW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "arr") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexarr")) (EVar "d"))) (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexi")) (EVar "d"))) (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoExpr (EBinOp "++" (EListLit (EApp (EVar "set") (EVar "arr")) (EApp (EVar "set") (EVar "v")) (EApp (EVar "set") (EVar "i")) (EApp (EVar "get") (EVar "arr")) (EApp (EVar "get") (EVar "i")) (EApp (EVar "get") (EVar "v")) (ELit (LString "array.set $arr"))) (EVar "unitW")))))
(DTypeSig false "arrayMakeW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "arrayMakeW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexn")) (EVar "d"))) (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoExpr (EListLit (EApp (EVar "set") (EVar "v")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_array_size"))) (ELit (LInt 1))) (EApp (EVar "set") (EVar "n")) (EApp (EVar "get") (EVar "v")) (EApp (EVar "get") (EVar "n")) (ELit (LString "array.new $arr"))))))
(DTypeSig false "newArrayW" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "newArrayW" ((PVar "n") (PVar "arr")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "i32.const 0")) (ELit (LString "ref.i31"))) (EVar "n")) (EListLit (ELit (LString "array.new $arr")) (EApp (EVar "set") (EVar "arr")))))
(DTypeSig false "addOneW" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "addOneW" ((PVar "i")) (EListLit (EApp (EVar "get") (EVar "i")) (ELit (LString "i32.const 1")) (ELit (LString "i32.add")) (EApp (EVar "set") (EVar "i"))))
(DTypeSig false "arrayMakeWithW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "arrayMakeWithW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "arr") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexarr")) (EVar "d"))) (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexi")) (EVar "d"))) (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexn")) (EVar "d"))) (DoLet false false (PVar "f") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexf")) (EVar "d"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "set") (EVar "f")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_array_size"))) (ELit (LInt 1))) (EApp (EVar "set") (EVar "n"))) (EApp (EApp (EVar "newArrayW") (EListLit (EApp (EVar "get") (EVar "n")))) (EVar "arr"))) (EListLit (ELit (LString "i32.const 0")) (EApp (EVar "set") (EVar "i")))) (EApp (EApp (EApp (EApp (EApp (EVar "loopW") (EVar "WN.WLabelAexd")) (EVar "WN.WLabelAexl")) (EVar "d")) (EListLit (EApp (EVar "get") (EVar "i")) (EApp (EVar "get") (EVar "n")) (ELit (LString "i32.ge_s")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "get") (EVar "arr")) (ELit (LString "ref.as_non_null")) (EApp (EVar "get") (EVar "i")) (EApp (EVar "get") (EVar "f")) (EApp (EVar "get") (EVar "i")) (ELit (LString "ref.i31"))) (EApp (EApp (EApp (EVar "applyW") (EVar "prog")) (EVar "CallValueW")) (ELit (LInt 1)))) (EListLit (ELit (LString "array.set $arr")))) (EApp (EVar "addOneW") (EVar "i"))))) (EListLit (EApp (EVar "get") (EVar "arr")) (ELit (LString "ref.as_non_null")))))))
(DTypeSig false "loopW" (TyFun (TyCon "WN.WasmGeneratedFamily") (TyFun (TyCon "WN.WasmGeneratedFamily") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "loopW" ((PVar "exit") (PVar "again") (PVar "d") (PVar "done") (PVar "body")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "block ")) (EApp (EApp (EVar "labelName") (EVar "exit")) (EVar "d"))) (EBinOp "++" (ELit (LString "loop ")) (EApp (EApp (EVar "labelName") (EVar "again")) (EVar "d")))) (EVar "done")) (EListLit (EBinOp "++" (ELit (LString "br_if ")) (EApp (EApp (EVar "labelName") (EVar "exit")) (EVar "d"))))) (EVar "body")) (EListLit (EBinOp "++" (ELit (LString "br ")) (EApp (EApp (EVar "labelName") (EVar "again")) (EVar "d"))) (ELit (LString "end")) (ELit (LString "end")))))
(DTypeSig false "arrayFromListW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "arrayFromListW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "arr") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexarr")) (EVar "d"))) (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexi")) (EVar "d"))) (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexn")) (EVar "d"))) (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexlst")) (EVar "d"))) (DoLet false false (PVar "list") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoLet false false (PVar "atEnd") (EListLit (EApp (EVar "get") (EVar "rest")) (ELit (LString "ref.test (ref i31)")))) (DoLet false true (PVar "consField") (ELam ((PVar "k")) (EListLit (EApp (EVar "get") (EVar "rest")) (ELit (LString "ref.cast (ref $C_Cons)")) (EBinOp "++" (ELit (LString "struct.get $C_Cons ")) (EVar "k"))))) (DoLet false false (PVar "next") (EBinOp "++" (EApp (EVar "consField") (ELit (LString "2"))) (EListLit (EApp (EVar "set") (EVar "rest"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.tee ")) (EVar "list")) (EApp (EVar "set") (EVar "rest")) (ELit (LString "i32.const 0")) (EApp (EVar "set") (EVar "n"))) (EApp (EApp (EApp (EApp (EApp (EVar "loopW") (EVar "WN.WLabelAexcd")) (EVar "WN.WLabelAexcl")) (EVar "d")) (EVar "atEnd")) (EBinOp "++" (EApp (EVar "addOneW") (EVar "n")) (EVar "next")))) (EApp (EApp (EVar "newArrayW") (EListLit (EApp (EVar "get") (EVar "n")))) (EVar "arr"))) (EListLit (EApp (EVar "get") (EVar "list")) (EApp (EVar "set") (EVar "rest")) (ELit (LString "i32.const 0")) (EApp (EVar "set") (EVar "i")))) (EApp (EApp (EApp (EApp (EApp (EVar "loopW") (EVar "WN.WLabelAexfd")) (EVar "WN.WLabelAexfl")) (EVar "d")) (EVar "atEnd")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "get") (EVar "arr")) (ELit (LString "ref.as_non_null")) (EApp (EVar "get") (EVar "i"))) (EApp (EVar "consField") (ELit (LString "1")))) (EListLit (ELit (LString "array.set $arr")))) (EApp (EVar "addOneW") (EVar "i"))) (EVar "next")))) (EListLit (EApp (EVar "get") (EVar "arr")) (ELit (LString "ref.as_non_null")))))))
(DTypeSig false "arrayCopyW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "arrayCopyW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexarr")) (EVar "d"))) (DoLet false false (PVar "dst") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Raarr")) (EVar "d"))) (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexn")) (EVar "d"))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "set") (EVar "src")) (EApp (EVar "get") (EVar "src")) (ELit (LString "ref.as_non_null")) (ELit (LString "array.len")) (EApp (EVar "set") (EVar "n"))) (EApp (EApp (EVar "newArrayW") (EListLit (EApp (EVar "get") (EVar "n")))) (EVar "dst"))) (EListLit (EApp (EVar "get") (EVar "dst")) (ELit (LString "ref.as_non_null")) (ELit (LString "i32.const 0")) (EApp (EVar "get") (EVar "src")) (ELit (LString "ref.as_non_null")) (ELit (LString "i32.const 0")) (EApp (EVar "get") (EVar "n")) (ELit (LString "array.copy $arr $arr")) (EApp (EVar "get") (EVar "dst")) (ELit (LString "ref.as_non_null")))))))
(DTypeSig false "arrayBlitW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "arrayBlitW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexarr")) (EVar "d"))) (DoLet false false (PVar "dst") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Raarr")) (EVar "d"))) (DoLet false false (PVar "srcOff") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexf")) (EVar "d"))) (DoLet false false (PVar "dstOff") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexn")) (EVar "d"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "set") (EVar "n")) (EApp (EVar "set") (EVar "dstOff"))) (EListLit (ELit (LString "ref.cast (ref $arr)")) (EApp (EVar "set") (EVar "dst")) (EApp (EVar "set") (EVar "srcOff")))) (EListLit (ELit (LString "ref.cast (ref $arr)")) (EApp (EVar "set") (EVar "src")))) (EListLit (EApp (EVar "get") (EVar "dst")) (EApp (EVar "get") (EVar "dstOff")))) (EVar "unboxI31W")) (EListLit (EApp (EVar "get") (EVar "src")) (EApp (EVar "get") (EVar "srcOff")))) (EVar "unboxI31W")) (EListLit (EApp (EVar "get") (EVar "n")) (ELit (LString "array.copy $arr $arr")))) (EVar "unitW")))))
(DTypeSig false "arrayFillW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "arrayFillW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "arr") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexarr")) (EVar "d"))) (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoExpr (EBinOp "++" (EListLit (EApp (EVar "set") (EVar "arr")) (EApp (EVar "set") (EVar "v")) (EApp (EVar "get") (EVar "arr")) (ELit (LString "i32.const 0")) (EApp (EVar "get") (EVar "v")) (EApp (EVar "get") (EVar "arr")) (ELit (LString "array.len")) (ELit (LString "array.fill $arr"))) (EVar "unitW")))))
(DTypeSig false "floatByteIndexes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "floatByteIndexes" () (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7))))
(DTypeSig false "floatToBytesW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "floatToBytesW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "arr") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexarr")) (EVar "d"))) (DoLet false false (PVar "bits") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexbits")) (EVar "d"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "i64.reinterpret_f64")) (EApp (EVar "set") (EVar "bits"))) (EApp (EApp (EVar "newArrayW") (EListLit (ELit (LString "i32.const 8")))) (EVar "arr"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "storeByteW") (EVar "prog")) (EVar "arr")) (EVar "bits"))) (EVar "floatByteIndexes"))) (EListLit (EApp (EVar "get") (EVar "arr")) (ELit (LString "ref.as_non_null")))))))
(DTypeSig false "storeByteW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "storeByteW" ((PVar "prog") (PVar "arr") (PVar "bits") (PVar "i")) (EListLit (EApp (EVar "get") (EVar "arr")) (ELit (LString "ref.as_non_null")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "i"))) (EApp (EVar "get") (EVar "bits")) (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EBinOp "*" (ELit (LInt 8)) (EBinOp "-" (ELit (LInt 7)) (EVar "i"))))) (ELit (LString "i64.shr_u")) (ELit (LString "i64.const 255")) (ELit (LString "i64.and")) (EApp (EVar "boxIntW") (EVar "prog")) (ELit (LString "array.set $arr"))))
(DTypeSig false "bytesToFloatW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "bytesToFloatW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "arr") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexarr")) (EVar "d"))) (DoLet false false (PVar "off") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexi")) (EVar "d"))) (DoLet false false (PVar "bits") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexbits")) (EVar "d"))) (DoLet false false (PVar "boxedOff") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "set") (EVar "boxedOff")) (ELit (LString "ref.cast (ref $arr)")) (EApp (EVar "set") (EVar "arr")) (EApp (EVar "get") (EVar "boxedOff")) (EApp (EVar "get") (EVar "arr")) (ELit (LString "ref.as_non_null")) (ELit (LString "array.len")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_float64_offset"))) (ELit (LInt 2))) (EApp (EVar "set") (EVar "off")) (ELit (LString "i64.const 0")) (EApp (EVar "set") (EVar "bits"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EVar "loadByteW") (EVar "prog")) (EVar "arr")) (EVar "off")) (EVar "bits"))) (EVar "floatByteIndexes"))) (EListLit (EApp (EVar "get") (EVar "bits")) (ELit (LString "f64.reinterpret_i64")) (ELit (LString "struct.new $float")))))))
(DTypeSig false "loadByteW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "loadByteW" ((PVar "prog") (PVar "arr") (PVar "off") (PVar "bits") (PVar "i")) (EListLit (EApp (EVar "get") (EVar "arr")) (ELit (LString "ref.as_non_null")) (EApp (EVar "get") (EVar "off")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "i"))) (ELit (LString "i32.add")) (ELit (LString "array.get $arr")) (ELit (LString "ref.as_non_null")) (EApp (EVar "unboxIntW") (EVar "prog")) (ELit (LString "i64.const 255")) (ELit (LString "i64.and")) (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EBinOp "*" (ELit (LInt 8)) (EBinOp "-" (ELit (LInt 7)) (EVar "i"))))) (ELit (LString "i64.shl")) (EApp (EVar "get") (EVar "bits")) (ELit (LString "i64.or")) (EApp (EVar "set") (EVar "bits"))))
(DTypeSig false "blockGetW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "blockGetW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexi")) (EVar "d"))) (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoExpr (EListLit (EApp (EVar "set") (EVar "b")) (EApp (EVar "set") (EVar "i")) (EApp (EVar "get") (EVar "b")) (ELit (LString "ref.cast (ref $u8arr)")) (EApp (EVar "get") (EVar "i")) (ELit (LString "array.get_u $u8arr")) (ELit (LString "ref.i31"))))))
(DTypeSig false "blockSetW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "blockSetW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexi")) (EVar "d"))) (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexn")) (EVar "d"))) (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoExpr (EBinOp "++" (EListLit (EApp (EVar "set") (EVar "b")) (EApp (EVar "set") (EVar "v")) (EApp (EVar "set") (EVar "i")) (EApp (EVar "get") (EVar "b")) (ELit (LString "ref.cast (ref $u8arr)")) (EApp (EVar "get") (EVar "i")) (EApp (EVar "get") (EVar "v")) (ELit (LString "i32.const 255")) (ELit (LString "i32.and")) (ELit (LString "array.set $u8arr"))) (EVar "unitW")))))
(DTypeSig false "blockCopyW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "blockCopyW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoExpr (EListLit (EApp (EVar "set") (EVar "b")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_bb_size"))) (ELit (LInt 1))) (EApp (EVar "get") (EVar "b")) (ELit (LString "ref.cast (ref $u8arr)")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_bb_copy"))) (ELit (LInt 2)))))))
(DTypeSig false "blockBlitW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "blockBlitW" ((PVar "prog") (PVar "d")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexv")) (EVar "d"))) (DoLet false false (PVar "dst") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexf")) (EVar "d"))) (DoLet false false (PVar "srcOff") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexlst")) (EVar "d"))) (DoLet false false (PVar "dstOff") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexi")) (EVar "d"))) (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Aexn")) (EVar "d"))) (DoExpr (EBinOp "++" (EListLit (EApp (EVar "set") (EVar "n")) (EApp (EVar "set") (EVar "dstOff")) (EApp (EVar "set") (EVar "dst")) (EApp (EVar "set") (EVar "srcOff")) (EApp (EVar "set") (EVar "src")) (EApp (EVar "get") (EVar "dst")) (ELit (LString "ref.cast (ref $u8arr)")) (EApp (EVar "get") (EVar "dstOff")) (EApp (EVar "get") (EVar "src")) (ELit (LString "ref.cast (ref $u8arr)")) (EApp (EVar "get") (EVar "srcOff")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_int_i32"))) (ELit (LInt 1))) (EApp (EVar "get") (EVar "n")) (ELit (LString "array.copy $u8arr $u8arr"))) (EVar "unitW")))))
