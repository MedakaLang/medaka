# META
source_lines=166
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
import bytes as B
import bytes.{
  Bytes, encodeUtf8, fromArrayAssumeByteDomain, fromU8Array, toArray
}
import list.{reverse}
import string.{fromDigit, toDigit, fromUtf8, toChars}
import u8 as U8

-- In-bounds indexing via the safe `Array.get`, panicking on a miss.  Every
-- call site below only ever indexes within the array's own known length, so
-- the `None` arm is unreachable; this just avoids the internal-only
-- `arrayGetUnsafe` primitive.
charAt : Int -> Array Char -> Char
charAt i arr = optionOrPanic "hex: index out of bounds" (arrGet i arr)

-- # Encoding

digitChar : Int -> Bool -> Char
digitChar n upper =
  if upper then match toDigit n
    Some c => charToUpper c
    None => '?'
  else
    optionOr '?' (toDigit n)

byteToHexChars : Int -> Bool -> (Char, Char)
byteToHexChars b upper =
  let masked = bitAnd b 255
  let hi = shiftRight masked 4
  let lo = bitAnd masked 15
  (digitChar hi upper, digitChar lo upper)

encodeGo : Bytes -> Int -> Bool -> List Char -> List Char
-- Bound: a where-local go over this signature is let-generalised and dictionary-passes the loop (#4921, MonoLocalBinds).
-- lint-disable-next-line rule-threaded-invariant
encodeGo bs i upper acc
  | i < 0 = acc
  | otherwise =
    let (hi, lo) = byteToHexChars (U8.toInt bs[i]) upper
    encodeGo bs (i - 1) upper (hi :: lo :: acc)

encodeAs : Bytes -> Bool -> String
encodeAs bs upper =
  stringFromChars (arrayFromList (encodeGo bs (B.length bs - 1) upper []))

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
      | otherwise = match fromDigit (charAt i chars)
        None => Err "hex.decode: invalid hex digit"
        Some hi => match fromDigit (charAt (i + 1) chars)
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

-- > let b = fromU8Array [||] in decode (encode b)
-- Ok (Bytes "")
-- > let b = fromU8Array [|0|] in decode (encode b)
-- Ok (Bytes "00")
-- > let b = fromArrayAssumeByteDomain (fromList [0..=255]) in map (x => x == b) (decode (encode b))
-- Ok True
-- > map toArray (decode "FF0010")
-- Ok [|255, 0, 16|]
-- > map toArray (decode "")
-- Ok [||]
-- > decode "f"
-- Err "hex.decode: odd-length input"
-- > decode "gg"
-- Err "hex.decode: invalid hex digit"

{- | The string whose UTF-8 bytes are written in a hex string.

   > decodeString "48656c6c6f"
   Ok "Hello" -}
export
decodeString : String -> Result String String
decodeString s = map (bs => fromUtf8 (toArray bs)) (decode s)

-- ── Properties ──────────────────────────────────────────────────────────────

toBytes : List Int -> Bytes
toBytes xs =
  fromArrayAssumeByteDomain
    (arrayFromList (map (b => (b % 256 + 256) % 256) xs))

prop "hex round-trip: decode (encode b) == Ok b" (xs : List Int) =
  let b = toBytes xs
  decode (encode b) == Ok b

prop "hex encode length is 2x byte length" (xs : List Int) =
  let b = toBytes xs
  stringLength (encode b) == 2 * B.length b
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "fromList" false) (mem "get" false "arrGet"))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "encodeUtf8" false) (mem "fromArrayAssumeByteDomain" false) (mem "fromU8Array" false) (mem "toArray" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "fromDigit" false) (mem "toDigit" false) (mem "fromUtf8" false) (mem "toChars" false))))
(DUse false (UseAlias ("u8") "U8"))
(DTypeSig false "charAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Char"))))
(DFunDef false "charAt" ((PVar "i") (PVar "arr")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "hex: index out of bounds"))) (EApp (EApp (EVar "arrGet") (EVar "i")) (EVar "arr"))))
(DTypeSig false "digitChar" (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Char"))))
(DFunDef false "digitChar" ((PVar "n") (PVar "upper")) (EIf (EVar "upper") (EMatch (EApp (EVar "toDigit") (EVar "n")) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "charToUpper") (EVar "c"))) (arm (PCon "None") () (ELit (LChar "?")))) (EApp (EApp (EVar "optionOr") (ELit (LChar "?"))) (EApp (EVar "toDigit") (EVar "n")))))
(DTypeSig false "byteToHexChars" (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyTuple (TyCon "Char") (TyCon "Char")))))
(DFunDef false "byteToHexChars" ((PVar "b") (PVar "upper")) (EBlock (DoLet false false (PVar "masked") (EApp (EApp (EVar "bitAnd") (EVar "b")) (ELit (LInt 255)))) (DoLet false false (PVar "hi") (EApp (EApp (EVar "shiftRight") (EVar "masked")) (ELit (LInt 4)))) (DoLet false false (PVar "lo") (EApp (EApp (EVar "bitAnd") (EVar "masked")) (ELit (LInt 15)))) (DoExpr (ETuple (EApp (EApp (EVar "digitChar") (EVar "hi")) (EVar "upper")) (EApp (EApp (EVar "digitChar") (EVar "lo")) (EVar "upper"))))))
(DTypeSig false "encodeGo" (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "Char")))))))
(DFunDef false "encodeGo" ((PVar "bs") (PVar "i") (PVar "upper") (PVar "acc")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EIf (EVar "otherwise") (EBlock (DoLet false false (PTuple (PVar "hi") (PVar "lo")) (EApp (EApp (EVar "byteToHexChars") (EApp (EVar "U8.toInt") (EApp (EApp (EVar "$core.index") (EVar "bs")) (EVar "i")))) (EVar "upper"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "encodeGo") (EVar "bs")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "upper")) (EBinOp "::" (EVar "hi") (EBinOp "::" (EVar "lo") (EVar "acc")))))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "encodeAs" (TyFun (TyCon "Bytes") (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "encodeAs" ((PVar "bs") (PVar "upper")) (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EApp (EApp (EApp (EVar "encodeGo") (EVar "bs")) (EBinOp "-" (EApp (EVar "B.length") (EVar "bs")) (ELit (LInt 1)))) (EVar "upper")) (EListLit)))))
(DTypeSig true "encode" (TyFun (TyCon "Bytes") (TyCon "String")))
(DFunDef false "encode" ((PVar "b")) (EApp (EApp (EVar "encodeAs") (EVar "b")) (EVar "False")))
(DTypeSig true "encodeUpper" (TyFun (TyCon "Bytes") (TyCon "String")))
(DFunDef false "encodeUpper" ((PVar "b")) (EApp (EApp (EVar "encodeAs") (EVar "b")) (EVar "True")))
(DTypeSig true "encodeString" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "encodeString" ((PVar "s")) (EApp (EVar "encode") (EApp (EVar "encodeUtf8") (EVar "s"))))
(DTypeSig false "decodeGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "decodeGo" ((PVar "chars") (PVar "i0") (PVar "n") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "acc"))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "fromDigit") (EApp (EApp (EVar "charAt") (EVar "i")) (EVar "chars"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "hex.decode: invalid hex digit")))) (arm (PCon "Some" (PVar "hi")) () (EMatch (EApp (EVar "fromDigit") (EApp (EApp (EVar "charAt") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "chars"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "hex.decode: invalid hex digit")))) (arm (PCon "Some" (PVar "lo")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "::" (EBinOp "+" (EBinOp "*" (EVar "hi") (ELit (LInt 16))) (EVar "lo")) (EVar "acc"))))))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig true "decode" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bytes"))))
(DFunDef false "decode" ((PVar "s")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "toChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "chars"))) (DoExpr (EIf (EApp (EVar "isOdd") (EVar "n")) (EApp (EVar "Err") (ELit (LString "hex.decode: odd-length input"))) (EApp (EApp (EVar "map") (ELam ((PVar "xs")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EVar "xs"))))) (EApp (EApp (EApp (EApp (EVar "decodeGo") (EVar "chars")) (ELit (LInt 0))) (EVar "n")) (EListLit)))))))
(DTypeSig true "decodeString" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "decodeString" ((PVar "s")) (EApp (EApp (EVar "map") (ELam ((PVar "bs")) (EApp (EVar "fromUtf8") (EApp (EVar "toArray") (EVar "bs"))))) (EApp (EVar "decode") (EVar "s"))))
(DTypeSig false "toBytes" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bytes")))
(DFunDef false "toBytes" ((PVar "xs")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "b") (ELit (LInt 256))) (ELit (LInt 256))) (ELit (LInt 256))))) (EVar "xs")))))
(DProp false "hex round-trip: decode (encode b) == Ok b" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "decode") (EApp (EVar "encode") (EVar "b"))) (EApp (EVar "Ok") (EVar "b"))))))
(DProp false "hex encode length is 2x byte length" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "stringLength") (EApp (EVar "encode") (EVar "b"))) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "B.length") (EVar "b")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "fromList" false) (mem "get" false "arrGet"))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "encodeUtf8" false) (mem "fromArrayAssumeByteDomain" false) (mem "fromU8Array" false) (mem "toArray" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "fromDigit" false) (mem "toDigit" false) (mem "fromUtf8" false) (mem "toChars" false))))
(DUse false (UseAlias ("u8") "U8"))
(DTypeSig false "charAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Char"))))
(DFunDef false "charAt" ((PVar "i") (PVar "arr")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "hex: index out of bounds"))) (EApp (EApp (EVar "arrGet") (EVar "i")) (EVar "arr"))))
(DTypeSig false "digitChar" (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Char"))))
(DFunDef false "digitChar" ((PVar "n") (PVar "upper")) (EIf (EVar "upper") (EMatch (EApp (EVar "toDigit") (EVar "n")) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "charToUpper") (EVar "c"))) (arm (PCon "None") () (ELit (LChar "?")))) (EApp (EApp (EVar "optionOr") (ELit (LChar "?"))) (EApp (EVar "toDigit") (EVar "n")))))
(DTypeSig false "byteToHexChars" (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyTuple (TyCon "Char") (TyCon "Char")))))
(DFunDef false "byteToHexChars" ((PVar "b") (PVar "upper")) (EBlock (DoLet false false (PVar "masked") (EApp (EApp (EVar "bitAnd") (EVar "b")) (ELit (LInt 255)))) (DoLet false false (PVar "hi") (EApp (EApp (EVar "shiftRight") (EVar "masked")) (ELit (LInt 4)))) (DoLet false false (PVar "lo") (EApp (EApp (EVar "bitAnd") (EVar "masked")) (ELit (LInt 15)))) (DoExpr (ETuple (EApp (EApp (EVar "digitChar") (EVar "hi")) (EVar "upper")) (EApp (EApp (EVar "digitChar") (EVar "lo")) (EVar "upper"))))))
(DTypeSig false "encodeGo" (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "Char")))))))
(DFunDef false "encodeGo" ((PVar "bs") (PVar "i") (PVar "upper") (PVar "acc")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EIf (EVar "otherwise") (EBlock (DoLet false false (PTuple (PVar "hi") (PVar "lo")) (EApp (EApp (EVar "byteToHexChars") (EApp (EVar "U8.toInt") (EApp (EApp (EVar "$core.index") (EVar "bs")) (EVar "i")))) (EVar "upper"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "encodeGo") (EVar "bs")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "upper")) (EBinOp "::" (EVar "hi") (EBinOp "::" (EVar "lo") (EVar "acc")))))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "encodeAs" (TyFun (TyCon "Bytes") (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "encodeAs" ((PVar "bs") (PVar "upper")) (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EApp (EApp (EApp (EVar "encodeGo") (EVar "bs")) (EBinOp "-" (EApp (EVar "B.length") (EVar "bs")) (ELit (LInt 1)))) (EVar "upper")) (EListLit)))))
(DTypeSig true "encode" (TyFun (TyCon "Bytes") (TyCon "String")))
(DFunDef false "encode" ((PVar "b")) (EApp (EApp (EVar "encodeAs") (EVar "b")) (EVar "False")))
(DTypeSig true "encodeUpper" (TyFun (TyCon "Bytes") (TyCon "String")))
(DFunDef false "encodeUpper" ((PVar "b")) (EApp (EApp (EVar "encodeAs") (EVar "b")) (EVar "True")))
(DTypeSig true "encodeString" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "encodeString" ((PVar "s")) (EApp (EVar "encode") (EApp (EVar "encodeUtf8") (EVar "s"))))
(DTypeSig false "decodeGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "decodeGo" ((PVar "chars") (PVar "i0") (PVar "n") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "acc"))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "fromDigit") (EApp (EApp (EVar "charAt") (EVar "i")) (EVar "chars"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "hex.decode: invalid hex digit")))) (arm (PCon "Some" (PVar "hi")) () (EMatch (EApp (EVar "fromDigit") (EApp (EApp (EVar "charAt") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "chars"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "hex.decode: invalid hex digit")))) (arm (PCon "Some" (PVar "lo")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "::" (EBinOp "+" (EBinOp "*" (EVar "hi") (ELit (LInt 16))) (EVar "lo")) (EVar "acc"))))))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig true "decode" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bytes"))))
(DFunDef false "decode" ((PVar "s")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "toChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "chars"))) (DoExpr (EIf (EApp (EVar "isOdd") (EVar "n")) (EApp (EVar "Err") (ELit (LString "hex.decode: odd-length input"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "xs")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EVar "xs"))))) (EApp (EApp (EApp (EApp (EVar "decodeGo") (EVar "chars")) (ELit (LInt 0))) (EVar "n")) (EListLit)))))))
(DTypeSig true "decodeString" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "decodeString" ((PVar "s")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "bs")) (EApp (EVar "fromUtf8") (EApp (EVar "toArray") (EVar "bs"))))) (EApp (EVar "decode") (EVar "s"))))
(DTypeSig false "toBytes" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bytes")))
(DFunDef false "toBytes" ((PVar "xs")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "b") (ELit (LInt 256))) (ELit (LInt 256))) (ELit (LInt 256))))) (EVar "xs")))))
(DProp false "hex round-trip: decode (encode b) == Ok b" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "decode") (EApp (EVar "encode") (EVar "b"))) (EApp (EVar "Ok") (EVar "b"))))))
(DProp false "hex encode length is 2x byte length" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "stringLength") (EApp (EVar "encode") (EVar "b"))) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "B.length") (EVar "b")))))))
