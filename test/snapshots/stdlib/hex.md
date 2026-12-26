# META
source_lines=159
stages=DESUGAR,MARK
# SOURCE
{- | Hexadecimal encoding and decoding.

   `encode`/`decode` take and return `Bytes`. Each byte becomes two hex
   digits, most significant first. Encoding produces lowercase digits and
   decoding accepts either case; `encodeUpper` produces uppercase digits. -}

-- hex/base64 codec wrappers over a module-local decode share identical wrapper bodies by design.
-- lint-disable-file rule-duplicate-body

-- hex and base64 declare matching signatures for encode/encodeString/decode/decodeString (and
-- hex's encodeUpper matches base64's encode) — a signature-only match between two distinct
-- codecs; the rule has no semantic/type-level check to tell them apart, not a real duplicate.
-- lint-disable-file rule-stdlib-reimpl

import array.{fromList, get as arrGet}
import bytes.{
  Bytes, decodeUtf8, encodeUtf8, fromArrayAssumeByteDomain, fromU8Array,
  lendByteBlockUnsafe, length as byteLength, toArray
}
import list.{reverse}
import string.{toChars}
import char as Char

-- In-bounds indexing via the safe `Array.get`, panicking on a miss.  Every
-- call site below only ever indexes within the array's own known length, so
-- the `None` arm is unreachable; this just avoids the internal-only
-- `arrayGetUnsafe` primitive.
charAt : Int -> Array Char -> Char
charAt i arr = optionOrPanic "hex: index out of bounds" (arrGet i arr)

-- # Encoding

encodeAs : Bytes -> Bool -> String
encodeAs bs upper =
  let source = lendByteBlockUnsafe bs
  let length = byteBlockLength source
  let out = byteBlockMake (2 * length)
  let letters = if upper then 65 else 97
  let digit n = if n < 10 then 48 + n else letters + (n - 10)
  let fill i =
    if i < length then
      let byte = byteBlockGetUnsafe i source
      byteBlockSetUnsafe (2 * i) (digit (shiftRight byte 4)) out
      byteBlockSetUnsafe (2 * i + 1) (digit (bitAnd byte 15)) out
      fill (i + 1)
  fill 0
  byteBlockToString out

{- | The bytes as lowercase hex, two digits per byte.

   > encode (fromU8Array [|255, 0, 16|])
   "ff0010" -}
export
encode : Bytes -> String
encode b = encodeAs b False

-- > encode (fromU8Array [||])
-- ""
-- > encode (fromU8Array [|0|])
-- "00"

{- | The bytes as uppercase hex, two digits per byte.

   > encodeUpper (fromU8Array [|255, 0, 16|])
   "FF0010" -}
export
encodeUpper : Bytes -> String
encodeUpper b = encodeAs b True

{- | The UTF-8 bytes of a string as lowercase hex.

   > encodeString "Hello"
   "48656c6c6f" -}
export
encodeString : String -> String
encodeString s = encode (encodeUtf8 s)

-- # Decoding

-- Bytes are consed on and reversed once at the end: appending each byte to
-- the accumulator instead would be linear in the bytes already decoded,
-- making the whole decode quadratic in the input's length.
decodeGo : Array Char -> Int -> Int -> List Int -> Result String (List Int)
decodeGo chars i0 n acc0 = go i0 acc0
  where
    go i acc
      | i >= n = Ok (reverse acc)
      | otherwise = match Char.toDigit (charAt i chars)
        None => Err "hex.decode: invalid hex digit"
        Some hi => match Char.toDigit (charAt (i + 1) chars)
          None => Err "hex.decode: invalid hex digit"
          Some lo => go (i + 2) (hi * 16 + lo :: acc)

{- | The bytes written in a hex string, as a `Bytes`.

   `Err` when the string has an odd length or any character that is not a
   hex digit. Whitespace is not skipped.

   > map toArray (decode "ff0010")
   Ok [|255, 0, 16|]
   > decode "zz"
   Err "hex.decode: invalid hex digit" -}
export
decode : String -> Result String Bytes
decode s =
  let chars = toChars s
  let n = arrayLength chars
  if isOdd n then
    Err "hex.decode: odd-length input"
  else
    -- Each decoded byte is `hi * 16 + lo` with both digits in `0` to `15`, so
    -- the byte domain holds by construction and the checked door would only
    -- add a scan.
    map
      (xs => fromArrayAssumeByteDomain (arrayFromList xs))
      (decodeGo chars 0 n [])

-- > let b = fromU8Array [||] in decode (encode b) == Ok b
-- True
-- > let b = fromU8Array [|0|] in decode (encode b) == Ok b
-- True
-- > let b = fromArrayAssumeByteDomain (fromList [0..=255]) in decode (encode b) == Ok b
-- True
-- > map toArray (decode "FF0010")
-- Ok [|255, 0, 16|]
-- > map toArray (decode "")
-- Ok [||]
-- > decode "f"
-- Err "hex.decode: odd-length input"
-- > decode "gg"
-- Err "hex.decode: invalid hex digit"

{- | The string whose UTF-8 bytes are written in a hex string.

   Bytes that are not UTF-8 are an `Err`; read them with `decode`.

   > decodeString "48656c6c6f"
   Ok "Hello"
   > decodeString "fffe"
   Err "hex.decode: the bytes are not UTF-8 text" -}
export
decodeString : String -> Result String String
decodeString s = do
  bytes <- decode s
  okOr "hex.decode: the bytes are not UTF-8 text" (decodeUtf8 bytes)

-- ── Properties ──────────────────────────────────────────────────────────────

toBytes : List Int -> Bytes
toBytes xs =
  fromArrayAssumeByteDomain (arrayFromList (map (b => bitAnd b 255) xs))

prop "hex round-trip: decode (encode b) == Ok b" (xs : List Int) =
  let b = toBytes xs
  decode (encode b) == Ok b

prop "hex encode length is 2x byte length" (xs : List Int) =
  let b = toBytes xs
  stringLength (encode b) == 2 * byteLength b
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "fromList" false) (mem "get" false "arrGet"))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "decodeUtf8" false) (mem "encodeUtf8" false) (mem "fromArrayAssumeByteDomain" false) (mem "fromU8Array" false) (mem "lendByteBlockUnsafe" false) (mem "length" false "byteLength") (mem "toArray" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "toChars" false))))
(DUse false (UseAlias ("char") "Char"))
(DTypeSig false "charAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Char"))))
(DFunDef false "charAt" ((PVar "i") (PVar "arr")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "hex: index out of bounds"))) (EApp (EApp (EVar "arrGet") (EVar "i")) (EVar "arr"))))
(DTypeSig false "encodeAs" (TyFun (TyCon "Bytes") (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "encodeAs" ((PVar "bs") (PVar "upper")) (EBlock (DoLet false false (PVar "source") (EApp (EVar "lendByteBlockUnsafe") (EVar "bs"))) (DoLet false false (PVar "length") (EApp (EVar "byteBlockLength") (EVar "source"))) (DoLet false false (PVar "out") (EApp (EVar "byteBlockMake") (EBinOp "*" (ELit (LInt 2)) (EVar "length")))) (DoLet false false (PVar "letters") (EIf (EVar "upper") (ELit (LInt 65)) (ELit (LInt 97)))) (DoLet false true (PVar "digit") (ELam ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 10))) (EBinOp "+" (ELit (LInt 48)) (EVar "n")) (EBinOp "+" (EVar "letters") (EBinOp "-" (EVar "n") (ELit (LInt 10))))))) (DoLet false true (PVar "fill") (ELam ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "length")) (EBlock (DoLet false false (PVar "byte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "source"))) (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EBinOp "*" (ELit (LInt 2)) (EVar "i"))) (EApp (EVar "digit") (EApp (EApp (EVar "shiftRight") (EVar "byte")) (ELit (LInt 4))))) (EVar "out"))) (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "i")) (ELit (LInt 1)))) (EApp (EVar "digit") (EApp (EApp (EVar "bitAnd") (EVar "byte")) (ELit (LInt 15))))) (EVar "out"))) (DoExpr (EApp (EVar "fill") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit LUnit)))) (DoExpr (EApp (EVar "fill") (ELit (LInt 0)))) (DoExpr (EApp (EVar "byteBlockToString") (EVar "out")))))
(DTypeSig true "encode" (TyFun (TyCon "Bytes") (TyCon "String")))
(DFunDef false "encode" ((PVar "b")) (EApp (EApp (EVar "encodeAs") (EVar "b")) (EVar "False")))
(DTypeSig true "encodeUpper" (TyFun (TyCon "Bytes") (TyCon "String")))
(DFunDef false "encodeUpper" ((PVar "b")) (EApp (EApp (EVar "encodeAs") (EVar "b")) (EVar "True")))
(DTypeSig true "encodeString" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "encodeString" ((PVar "s")) (EApp (EVar "encode") (EApp (EVar "encodeUtf8") (EVar "s"))))
(DTypeSig false "decodeGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "decodeGo" ((PVar "chars") (PVar "i0") (PVar "n") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "acc"))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "Char.toDigit") (EApp (EApp (EVar "charAt") (EVar "i")) (EVar "chars"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "hex.decode: invalid hex digit")))) (arm (PCon "Some" (PVar "hi")) () (EMatch (EApp (EVar "Char.toDigit") (EApp (EApp (EVar "charAt") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "chars"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "hex.decode: invalid hex digit")))) (arm (PCon "Some" (PVar "lo")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "::" (EBinOp "+" (EBinOp "*" (EVar "hi") (ELit (LInt 16))) (EVar "lo")) (EVar "acc"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig true "decode" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bytes"))))
(DFunDef false "decode" ((PVar "s")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "toChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "chars"))) (DoExpr (EIf (EApp (EVar "isOdd") (EVar "n")) (EApp (EVar "Err") (ELit (LString "hex.decode: odd-length input"))) (EApp (EApp (EVar "map") (ELam ((PVar "xs")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EVar "xs"))))) (EApp (EApp (EApp (EApp (EVar "decodeGo") (EVar "chars")) (ELit (LInt 0))) (EVar "n")) (EListLit)))))))
(DTypeSig true "decodeString" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "decodeString" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decode") (EVar "s"))) (ELam ((PVar "bytes")) (EApp (EApp (EVar "okOr") (ELit (LString "hex.decode: the bytes are not UTF-8 text"))) (EApp (EVar "decodeUtf8") (EVar "bytes"))))))
(DTypeSig false "toBytes" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bytes")))
(DFunDef false "toBytes" ((PVar "xs")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EApp (EVar "bitAnd") (EVar "b")) (ELit (LInt 255))))) (EVar "xs")))))
(DProp false "hex round-trip: decode (encode b) == Ok b" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "decode") (EApp (EVar "encode") (EVar "b"))) (EApp (EVar "Ok") (EVar "b"))))))
(DProp false "hex encode length is 2x byte length" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "stringLength") (EApp (EVar "encode") (EVar "b"))) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "byteLength") (EVar "b")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "fromList" false) (mem "get" false "arrGet"))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "decodeUtf8" false) (mem "encodeUtf8" false) (mem "fromArrayAssumeByteDomain" false) (mem "fromU8Array" false) (mem "lendByteBlockUnsafe" false) (mem "length" false "byteLength") (mem "toArray" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "toChars" false))))
(DUse false (UseAlias ("char") "Char"))
(DTypeSig false "charAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Char"))))
(DFunDef false "charAt" ((PVar "i") (PVar "arr")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "hex: index out of bounds"))) (EApp (EApp (EVar "arrGet") (EVar "i")) (EVar "arr"))))
(DTypeSig false "encodeAs" (TyFun (TyCon "Bytes") (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "encodeAs" ((PVar "bs") (PVar "upper")) (EBlock (DoLet false false (PVar "source") (EApp (EVar "lendByteBlockUnsafe") (EVar "bs"))) (DoLet false false (PVar "length") (EApp (EVar "byteBlockLength") (EVar "source"))) (DoLet false false (PVar "out") (EApp (EVar "byteBlockMake") (EBinOp "*" (ELit (LInt 2)) (EMethodRef "length")))) (DoLet false false (PVar "letters") (EIf (EVar "upper") (ELit (LInt 65)) (ELit (LInt 97)))) (DoLet false true (PVar "digit") (ELam ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 10))) (EBinOp "+" (ELit (LInt 48)) (EVar "n")) (EBinOp "+" (EVar "letters") (EBinOp "-" (EVar "n") (ELit (LInt 10))))))) (DoLet false true (PVar "fill") (ELam ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EMethodRef "length")) (EBlock (DoLet false false (PVar "byte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "source"))) (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EBinOp "*" (ELit (LInt 2)) (EVar "i"))) (EApp (EVar "digit") (EApp (EApp (EVar "shiftRight") (EVar "byte")) (ELit (LInt 4))))) (EVar "out"))) (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "i")) (ELit (LInt 1)))) (EApp (EVar "digit") (EApp (EApp (EVar "bitAnd") (EVar "byte")) (ELit (LInt 15))))) (EVar "out"))) (DoExpr (EApp (EVar "fill") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit LUnit)))) (DoExpr (EApp (EVar "fill") (ELit (LInt 0)))) (DoExpr (EApp (EVar "byteBlockToString") (EVar "out")))))
(DTypeSig true "encode" (TyFun (TyCon "Bytes") (TyCon "String")))
(DFunDef false "encode" ((PVar "b")) (EApp (EApp (EVar "encodeAs") (EVar "b")) (EVar "False")))
(DTypeSig true "encodeUpper" (TyFun (TyCon "Bytes") (TyCon "String")))
(DFunDef false "encodeUpper" ((PVar "b")) (EApp (EApp (EVar "encodeAs") (EVar "b")) (EVar "True")))
(DTypeSig true "encodeString" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "encodeString" ((PVar "s")) (EApp (EVar "encode") (EApp (EVar "encodeUtf8") (EVar "s"))))
(DTypeSig false "decodeGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "decodeGo" ((PVar "chars") (PVar "i0") (PVar "n") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "acc"))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "Char.toDigit") (EApp (EApp (EVar "charAt") (EVar "i")) (EVar "chars"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "hex.decode: invalid hex digit")))) (arm (PCon "Some" (PVar "hi")) () (EMatch (EApp (EVar "Char.toDigit") (EApp (EApp (EVar "charAt") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "chars"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "hex.decode: invalid hex digit")))) (arm (PCon "Some" (PVar "lo")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "::" (EBinOp "+" (EBinOp "*" (EVar "hi") (ELit (LInt 16))) (EVar "lo")) (EVar "acc"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig true "decode" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bytes"))))
(DFunDef false "decode" ((PVar "s")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "toChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "chars"))) (DoExpr (EIf (EApp (EVar "isOdd") (EVar "n")) (EApp (EVar "Err") (ELit (LString "hex.decode: odd-length input"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "xs")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EVar "xs"))))) (EApp (EApp (EApp (EApp (EVar "decodeGo") (EVar "chars")) (ELit (LInt 0))) (EVar "n")) (EListLit)))))))
(DTypeSig true "decodeString" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "decodeString" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decode") (EVar "s"))) (ELam ((PVar "bytes")) (EApp (EApp (EVar "okOr") (ELit (LString "hex.decode: the bytes are not UTF-8 text"))) (EApp (EVar "decodeUtf8") (EVar "bytes"))))))
(DTypeSig false "toBytes" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bytes")))
(DFunDef false "toBytes" ((PVar "xs")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EApp (EVar "bitAnd") (EVar "b")) (ELit (LInt 255))))) (EVar "xs")))))
(DProp false "hex round-trip: decode (encode b) == Ok b" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "decode") (EApp (EVar "encode") (EVar "b"))) (EApp (EVar "Ok") (EVar "b"))))))
(DProp false "hex encode length is 2x byte length" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "stringLength") (EApp (EVar "encode") (EVar "b"))) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "byteLength") (EVar "b")))))))
