# META
source_lines=198
stages=DESUGAR,MARK
# SOURCE
{- | Base32 encoding and decoding, per RFC 4648.

   `base32Encode` uses the lowercase alphabet and never emits `=` padding.
   `base32Decode` accepts exactly that canonical form: uppercase, `=`
   padding, non-alphabet characters, non-zero residual bits, and
   non-canonical lengths are rejected rather than normalized.

   Under the interpreter (`medaka run`, `medaka test`), `base32Decode`
   overflows the stack on inputs of more than a few kilobytes. Native builds
   have no such limit. -}

-- base32Encode/base32Decode declare the same signatures as base64's
-- encode/decode — a signature-only match between two distinct codecs; the
-- rule has no semantic/type-level check to tell them apart, not a real
-- duplicate.
-- lint-disable-file rule-stdlib-reimpl

-- base32/base64/hex property-test helpers share an identical
-- List Int -> Bytes clamp body by design, same precedent as those two
-- files.
-- lint-disable-file rule-duplicate-body

import bytes as B
import bytes.{Bytes, fromArrayAssumeByteDomain, fromU8Array, toArray}
import string.{toChars}
import list.{reverse}
import math.{floorMod}
import u8 as U8

alphabet : String
alphabet = "abcdefghijklmnopqrstuvwxyz234567"

alphabetChars : Array Char
alphabetChars = toChars alphabet

alphabetAt : Int -> Char
alphabetAt i = alphabetChars[i]

-- The byte at `i` of an `n`-byte input, or `0` past its end: the last
-- character's missing low bits are zero.
byteOrZero : Bytes -> Int -> Int -> Int
byteOrZero bs n i = if i < n then U8.toInt bs[i] else 0

-- Output character `j` holds the five bits that start at bit `5 * j`, most
-- significant first; they lie in byte `5 * j / 8` and possibly the next.
-- `arrayMakeWith` calls it once per character, so an encode builds no list
-- and its recursion depth does not grow with the input, which keeps it inside
-- `medaka run`'s call-depth limit.
encodedChar : Bytes -> Int -> Int -> Char
encodedChar bs n j =
  let bit = 5 * j
  let i = bit / 8
  let pair = bitOr (shiftLeft (byteOrZero bs n i) 8) (byteOrZero bs n (i + 1))
  alphabetAt (bitAnd (shiftRight pair (11 - bit % 8)) 31)

{- | The bytes as lowercase, unpadded base32.

   > base32Encode (fromU8Array [|102, 111, 111|])
   "mzxw6" -}
export
base32Encode : Bytes -> String
base32Encode bs =
  let n = B.length bs
  stringFromChars (arrayMakeWith ((8 * n + 4) / 5) (encodedChar bs n))

-- RFC 4648 test vectors, padding stripped (this module's canonical form has
-- none).
-- > base32Encode (fromU8Array [||])
-- ""
-- > base32Encode (fromU8Array [|102|])
-- "my"
-- > base32Encode (fromU8Array [|102, 111|])
-- "mzxq"
-- > base32Encode (fromU8Array [|102, 111, 111, 98|])
-- "mzxw6yq"
-- > base32Encode (fromU8Array [|102, 111, 111, 98, 97|])
-- "mzxw6ytb"
-- > base32Encode (fromU8Array [|102, 111, 111, 98, 97, 114|])
-- "mzxw6ytboi"

digit : Char -> Result String Int
digit c =
  let n = charCode c
  if c == '=' then
    Err "base32: padding is not allowed"
  else if n >= 65 && n <= 90 then
    Err "base32: uppercase is not canonical"
  else if n >= 97 && n <= 122 then
    if n <= 122 then
      let d = n - 97
      if d < 26 then Ok d else Err "base32: invalid alphabet character"
    else
      Err "base32: invalid alphabet character"
  else if n >= 50 && n <= 55 then
    Ok (n - 24)
  else
    Err "base32: invalid alphabet character"

decodeChars : Array Char ->
  Int ->
  Int ->
  Int ->
  List Int ->
  Result String (List Int, Int, Int)
decodeChars chars i bits buffer acc =
  if i >= arrayLength chars then
    Ok (reverse acc, bits, buffer)
  else match digit chars[i]
    Err message => Err message
    Ok d =>
      let next = bitOr (shiftLeft buffer 5) d
      let nextBits = bits + 5
      if nextBits >= 8 then
        let remaining = nextBits - 8
        let b = bitAnd (shiftRight next remaining) 255
        decodeChars
          chars
          (i + 1)
          remaining
          (bitAnd next (shiftLeft 1 remaining - 1))
          (b :: acc)
      else
        decodeChars chars (i + 1) nextBits next acc

{- | The bytes written in canonical (lowercase, unpadded) base32, as a
   `Bytes`.

   `Err` when the input carries padding, an uppercase letter, a character
   outside the alphabet, non-zero trailing bits, or a length that no byte
   sequence encodes to.

   > map toArray (base32Decode "mzxw6")
   Ok [|102, 111, 111|]
   > base32Decode "MZXW6"
   Err "base32: uppercase is not canonical" -}
export
base32Decode : String -> Result String Bytes
base32Decode text = do
  (decoded, bits, residual) <- decodeChars (toChars text) 0 0 0 []
  if residual /= 0 then
    Err "base32: non-zero trailing bits"
  else
    -- Each decoded byte is `bitAnd (shiftRight next remaining) 255`, so
    -- the byte domain holds by construction and the checked door would
    -- only add a scan.
    let bytes = fromArrayAssumeByteDomain (arrayFromList decoded)
    if base32Encode bytes /= text then
      Err "base32: non-canonical length"
    else
      Ok bytes

-- > map toArray (base32Decode "")
-- Ok [||]
-- > map toArray (base32Decode "my")
-- Ok [|102|]
-- > map toArray (base32Decode "mzxq")
-- Ok [|102, 111|]
-- > map toArray (base32Decode "mzxw6yq")
-- Ok [|102, 111, 111, 98|]
-- > map toArray (base32Decode "mzxw6ytb")
-- Ok [|102, 111, 111, 98, 97|]
-- > map toArray (base32Decode "mzxw6ytboi")
-- Ok [|102, 111, 111, 98, 97, 114|]
-- > base32Decode "a1"
-- Err "base32: invalid alphabet character"

-- Every RFC 4648 vector, rejected in its uppercase and (where the RFC pads
-- it) padded forms.
-- > base32Decode "MY"
-- Err "base32: uppercase is not canonical"
-- > base32Decode "MZXQ"
-- Err "base32: uppercase is not canonical"
-- > base32Decode "MZXW6"
-- Err "base32: uppercase is not canonical"
-- > base32Decode "MZXW6YQ"
-- Err "base32: uppercase is not canonical"
-- > base32Decode "MZXW6YTB"
-- Err "base32: uppercase is not canonical"
-- > base32Decode "MZXW6YTBOI"
-- Err "base32: uppercase is not canonical"
-- > base32Decode "my======"
-- Err "base32: padding is not allowed"
-- > base32Decode "mzxq===="
-- Err "base32: padding is not allowed"
-- > base32Decode "mzxw6==="
-- Err "base32: padding is not allowed"
-- > base32Decode "mzxw6yq="
-- Err "base32: padding is not allowed"
-- > base32Decode "mzxw6ytboi======"
-- Err "base32: padding is not allowed"

toBytes : List Int -> Bytes
toBytes xs =
  fromArrayAssumeByteDomain (arrayFromList (map (b => floorMod b 256) xs))

prop "base32 round-trip: decode (encode b) == Ok b" (xs : List Int) =
  let b = toBytes xs
  base32Decode (base32Encode b) == Ok b
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "fromArrayAssumeByteDomain" false) (mem "fromU8Array" false) (mem "toArray" false))))
(DUse false (UseGroup ("string") ((mem "toChars" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("math") ((mem "floorMod" false))))
(DUse false (UseAlias ("u8") "U8"))
(DTypeSig false "alphabet" (TyCon "String"))
(DFunDef false "alphabet" () (ELit (LString "abcdefghijklmnopqrstuvwxyz234567")))
(DTypeSig false "alphabetChars" (TyApp (TyCon "Array") (TyCon "Char")))
(DFunDef false "alphabetChars" () (EApp (EVar "toChars") (EVar "alphabet")))
(DTypeSig false "alphabetAt" (TyFun (TyCon "Int") (TyCon "Char")))
(DFunDef false "alphabetAt" ((PVar "i")) (EApp (EApp (EVar "$core.index") (EVar "alphabetChars")) (EVar "i")))
(DTypeSig false "byteOrZero" (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "byteOrZero" ((PVar "bs") (PVar "n") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EVar "U8.toInt") (EApp (EApp (EVar "$core.index") (EVar "bs")) (EVar "i"))) (ELit (LInt 0))))
(DTypeSig false "encodedChar" (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Char")))))
(DFunDef false "encodedChar" ((PVar "bs") (PVar "n") (PVar "j")) (EBlock (DoLet false false (PVar "bit") (EBinOp "*" (ELit (LInt 5)) (EVar "j"))) (DoLet false false (PVar "i") (EBinOp "/" (EVar "bit") (ELit (LInt 8)))) (DoLet false false (PVar "pair") (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EApp (EApp (EApp (EVar "byteOrZero") (EVar "bs")) (EVar "n")) (EVar "i"))) (ELit (LInt 8)))) (EApp (EApp (EApp (EVar "byteOrZero") (EVar "bs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (DoExpr (EApp (EVar "alphabetAt") (EApp (EApp (EVar "bitAnd") (EApp (EApp (EVar "shiftRight") (EVar "pair")) (EBinOp "-" (ELit (LInt 11)) (EBinOp "%" (EVar "bit") (ELit (LInt 8)))))) (ELit (LInt 31)))))))
(DTypeSig true "base32Encode" (TyFun (TyCon "Bytes") (TyCon "String")))
(DFunDef false "base32Encode" ((PVar "bs")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "B.length") (EVar "bs"))) (DoExpr (EApp (EVar "stringFromChars") (EApp (EApp (EVar "arrayMakeWith") (EBinOp "/" (EBinOp "+" (EBinOp "*" (ELit (LInt 8)) (EVar "n")) (ELit (LInt 4))) (ELit (LInt 5)))) (EApp (EApp (EVar "encodedChar") (EVar "bs")) (EVar "n")))))))
(DTypeSig false "digit" (TyFun (TyCon "Char") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "digit" ((PVar "c")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "charCode") (EVar "c"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (ELit (LChar "="))) (EApp (EVar "Err") (ELit (LString "base32: padding is not allowed"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 65))) (EBinOp "<=" (EVar "n") (ELit (LInt 90)))) (EApp (EVar "Err") (ELit (LString "base32: uppercase is not canonical"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 97))) (EBinOp "<=" (EVar "n") (ELit (LInt 122)))) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 122))) (EBlock (DoLet false false (PVar "d") (EBinOp "-" (EVar "n") (ELit (LInt 97)))) (DoExpr (EIf (EBinOp "<" (EVar "d") (ELit (LInt 26))) (EApp (EVar "Ok") (EVar "d")) (EApp (EVar "Err") (ELit (LString "base32: invalid alphabet character")))))) (EApp (EVar "Err") (ELit (LString "base32: invalid alphabet character")))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 50))) (EBinOp "<=" (EVar "n") (ELit (LInt 55)))) (EApp (EVar "Ok") (EBinOp "-" (EVar "n") (ELit (LInt 24)))) (EApp (EVar "Err") (ELit (LString "base32: invalid alphabet character"))))))))))
(DTypeSig false "decodeChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyCon "Int")))))))))
(DFunDef false "decodeChars" ((PVar "chars") (PVar "i") (PVar "bits") (PVar "buffer") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "reverse") (EVar "acc")) (EVar "bits") (EVar "buffer"))) (EMatch (EApp (EVar "digit") (EApp (EApp (EVar "$core.index") (EVar "chars")) (EVar "i"))) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "Err") (EVar "message"))) (arm (PCon "Ok" (PVar "d")) () (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EVar "buffer")) (ELit (LInt 5)))) (EVar "d"))) (DoLet false false (PVar "nextBits") (EBinOp "+" (EVar "bits") (ELit (LInt 5)))) (DoExpr (EIf (EBinOp ">=" (EVar "nextBits") (ELit (LInt 8))) (EBlock (DoLet false false (PVar "remaining") (EBinOp "-" (EVar "nextBits") (ELit (LInt 8)))) (DoLet false false (PVar "b") (EApp (EApp (EVar "bitAnd") (EApp (EApp (EVar "shiftRight") (EVar "next")) (EVar "remaining"))) (ELit (LInt 255)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "decodeChars") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "remaining")) (EApp (EApp (EVar "bitAnd") (EVar "next")) (EBinOp "-" (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "remaining")) (ELit (LInt 1))))) (EBinOp "::" (EVar "b") (EVar "acc"))))) (EApp (EApp (EApp (EApp (EApp (EVar "decodeChars") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "nextBits")) (EVar "next")) (EVar "acc")))))))))
(DTypeSig true "base32Decode" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bytes"))))
(DFunDef false "base32Decode" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "decodeChars") (EApp (EVar "toChars") (EVar "text"))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "decoded") (PVar "bits") (PVar "residual")) () (EIf (EBinOp "/=" (EVar "residual") (ELit (LInt 0))) (EApp (EVar "Err") (ELit (LString "base32: non-zero trailing bits"))) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EVar "decoded")))) (DoExpr (EIf (EBinOp "/=" (EApp (EVar "base32Encode") (EVar "bytes")) (EVar "text")) (EApp (EVar "Err") (ELit (LString "base32: non-canonical length"))) (EApp (EVar "Ok") (EVar "bytes")))))))))))
(DTypeSig false "toBytes" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bytes")))
(DFunDef false "toBytes" ((PVar "xs")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EApp (EVar "floorMod") (EVar "b")) (ELit (LInt 256))))) (EVar "xs")))))
(DProp false "base32 round-trip: decode (encode b) == Ok b" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "base32Decode") (EApp (EVar "base32Encode") (EVar "b"))) (EApp (EVar "Ok") (EVar "b"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "fromArrayAssumeByteDomain" false) (mem "fromU8Array" false) (mem "toArray" false))))
(DUse false (UseGroup ("string") ((mem "toChars" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("math") ((mem "floorMod" false))))
(DUse false (UseAlias ("u8") "U8"))
(DTypeSig false "alphabet" (TyCon "String"))
(DFunDef false "alphabet" () (ELit (LString "abcdefghijklmnopqrstuvwxyz234567")))
(DTypeSig false "alphabetChars" (TyApp (TyCon "Array") (TyCon "Char")))
(DFunDef false "alphabetChars" () (EApp (EVar "toChars") (EVar "alphabet")))
(DTypeSig false "alphabetAt" (TyFun (TyCon "Int") (TyCon "Char")))
(DFunDef false "alphabetAt" ((PVar "i")) (EApp (EApp (EVar "$core.index") (EVar "alphabetChars")) (EVar "i")))
(DTypeSig false "byteOrZero" (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "byteOrZero" ((PVar "bs") (PVar "n") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EVar "U8.toInt") (EApp (EApp (EVar "$core.index") (EVar "bs")) (EVar "i"))) (ELit (LInt 0))))
(DTypeSig false "encodedChar" (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Char")))))
(DFunDef false "encodedChar" ((PVar "bs") (PVar "n") (PVar "j")) (EBlock (DoLet false false (PVar "bit") (EBinOp "*" (ELit (LInt 5)) (EVar "j"))) (DoLet false false (PVar "i") (EBinOp "/" (EVar "bit") (ELit (LInt 8)))) (DoLet false false (PVar "pair") (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EApp (EApp (EApp (EVar "byteOrZero") (EVar "bs")) (EVar "n")) (EVar "i"))) (ELit (LInt 8)))) (EApp (EApp (EApp (EVar "byteOrZero") (EVar "bs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (DoExpr (EApp (EVar "alphabetAt") (EApp (EApp (EVar "bitAnd") (EApp (EApp (EVar "shiftRight") (EVar "pair")) (EBinOp "-" (ELit (LInt 11)) (EBinOp "%" (EVar "bit") (ELit (LInt 8)))))) (ELit (LInt 31)))))))
(DTypeSig true "base32Encode" (TyFun (TyCon "Bytes") (TyCon "String")))
(DFunDef false "base32Encode" ((PVar "bs")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "B.length") (EVar "bs"))) (DoExpr (EApp (EVar "stringFromChars") (EApp (EApp (EVar "arrayMakeWith") (EBinOp "/" (EBinOp "+" (EBinOp "*" (ELit (LInt 8)) (EVar "n")) (ELit (LInt 4))) (ELit (LInt 5)))) (EApp (EApp (EVar "encodedChar") (EVar "bs")) (EVar "n")))))))
(DTypeSig false "digit" (TyFun (TyCon "Char") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "digit" ((PVar "c")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "charCode") (EVar "c"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (ELit (LChar "="))) (EApp (EVar "Err") (ELit (LString "base32: padding is not allowed"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 65))) (EBinOp "<=" (EVar "n") (ELit (LInt 90)))) (EApp (EVar "Err") (ELit (LString "base32: uppercase is not canonical"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 97))) (EBinOp "<=" (EVar "n") (ELit (LInt 122)))) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 122))) (EBlock (DoLet false false (PVar "d") (EBinOp "-" (EVar "n") (ELit (LInt 97)))) (DoExpr (EIf (EBinOp "<" (EVar "d") (ELit (LInt 26))) (EApp (EVar "Ok") (EVar "d")) (EApp (EVar "Err") (ELit (LString "base32: invalid alphabet character")))))) (EApp (EVar "Err") (ELit (LString "base32: invalid alphabet character")))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 50))) (EBinOp "<=" (EVar "n") (ELit (LInt 55)))) (EApp (EVar "Ok") (EBinOp "-" (EVar "n") (ELit (LInt 24)))) (EApp (EVar "Err") (ELit (LString "base32: invalid alphabet character"))))))))))
(DTypeSig false "decodeChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyCon "Int")))))))))
(DFunDef false "decodeChars" ((PVar "chars") (PVar "i") (PVar "bits") (PVar "buffer") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "reverse") (EVar "acc")) (EVar "bits") (EVar "buffer"))) (EMatch (EApp (EVar "digit") (EApp (EApp (EVar "$core.index") (EVar "chars")) (EVar "i"))) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "Err") (EVar "message"))) (arm (PCon "Ok" (PVar "d")) () (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EVar "buffer")) (ELit (LInt 5)))) (EVar "d"))) (DoLet false false (PVar "nextBits") (EBinOp "+" (EVar "bits") (ELit (LInt 5)))) (DoExpr (EIf (EBinOp ">=" (EVar "nextBits") (ELit (LInt 8))) (EBlock (DoLet false false (PVar "remaining") (EBinOp "-" (EVar "nextBits") (ELit (LInt 8)))) (DoLet false false (PVar "b") (EApp (EApp (EVar "bitAnd") (EApp (EApp (EVar "shiftRight") (EVar "next")) (EVar "remaining"))) (ELit (LInt 255)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "decodeChars") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "remaining")) (EApp (EApp (EVar "bitAnd") (EVar "next")) (EBinOp "-" (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "remaining")) (ELit (LInt 1))))) (EBinOp "::" (EVar "b") (EVar "acc"))))) (EApp (EApp (EApp (EApp (EApp (EVar "decodeChars") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "nextBits")) (EVar "next")) (EVar "acc")))))))))
(DTypeSig true "base32Decode" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bytes"))))
(DFunDef false "base32Decode" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "decodeChars") (EApp (EVar "toChars") (EVar "text"))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "decoded") (PVar "bits") (PVar "residual")) () (EIf (EBinOp "/=" (EVar "residual") (ELit (LInt 0))) (EApp (EVar "Err") (ELit (LString "base32: non-zero trailing bits"))) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EVar "decoded")))) (DoExpr (EIf (EBinOp "/=" (EApp (EVar "base32Encode") (EVar "bytes")) (EVar "text")) (EApp (EVar "Err") (ELit (LString "base32: non-canonical length"))) (EApp (EVar "Ok") (EVar "bytes")))))))))))
(DTypeSig false "toBytes" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bytes")))
(DFunDef false "toBytes" ((PVar "xs")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EApp (EVar "floorMod") (EVar "b")) (ELit (LInt 256))))) (EVar "xs")))))
(DProp false "base32 round-trip: decode (encode b) == Ok b" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "base32Decode") (EApp (EVar "base32Encode") (EVar "b"))) (EApp (EVar "Ok") (EVar "b"))))))
