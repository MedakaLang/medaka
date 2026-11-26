# META
source_lines=338
stages=DESUGAR,MARK
# SOURCE
{- | Base64 encoding and decoding, per RFC 4648.

   `encode` and `decode` use the standard alphabet with `=` padding;
   `encodeUrlSafe` and `decodeUrlSafe` use the URL and filename safe
   alphabet, with `-` and `_` in place of `+` and `/`, still padded.
   `encodeUrlSafeUnpadded` and `decodeUrlSafeUnpadded` use that alphabet with
   the trailing `=` left off, as JWS and JWT write it.

   Decoding is strict: the length must be a multiple of four, only the
   alphabet and trailing padding are accepted, and whitespace is not
   skipped. The unpadded decoder instead refuses any `=` and any length that
   no byte string encodes to. -}

-- base64/hex codec wrappers over a module-local decode share identical wrapper bodies by design.
-- lint-disable-file rule-duplicate-body

-- base64 and hex declare matching signatures for encode/encodeString/decode/decodeString (and
-- base64's encodeUrlSafe matches hex's encode) — a signature-only match between two distinct
-- codecs; the rule has no semantic/type-level check to tell them apart, not a real duplicate.
-- lint-disable-file rule-stdlib-reimpl

import array.{get}
import bytes as B
import bytes.{
  Bytes, encodeUtf8, fromArrayAssumeByteDomain, fromU8Array, toArray
}
import list.{reverse}
import string as S
import string.{fromUtf8, toChars}
import u8 as U8

-- In-bounds indexing via the safe `bytes.get`, panicking on a miss.  Every
-- call site below only ever indexes within the byte string's own known
-- length, so the `None` arm is unreachable; this avoids the internal-only
-- unsafe accessor.
byteAt : Int -> Bytes -> Int
byteAt i bs = match B.get i bs
  Some b => U8.toInt b
  None => panic "base64: index out of bounds"

charAt : Int -> Array Char -> Char
charAt i arr = optionOrPanic "base64: index out of bounds" (get i arr)

-- ── Alphabet ──────────────────────────────────────────────────────────────

-- 0..63 → base64 char.  `urlSafe` picks `-`/`_` (RFC 4648 §5) vs `+`/`/`.
b64Char : Int -> Bool -> Char
b64Char n urlSafe
  | n < 26 = charOrFallback (charFromCode (n + 65))
  | n < 52 = charOrFallback (charFromCode (n + 97 - 26))
  | n < 62 = charOrFallback (charFromCode (n + 48 - 52))
  | n == 62 = if urlSafe then '-' else '+'
  | otherwise = if urlSafe then '_' else '/'

charOrFallback : Option Char -> Char
charOrFallback (Some c) = c
charOrFallback None = '?'

-- Base64 char → 0..63, or `None` if not in the (given-variant) alphabet.
b64Val : Char -> Bool -> Option Int
b64Val c urlSafe =
  let n = charCode c
  if n >= 65 && n <= 90 then
    Some (n - 65)  -- 'A'..'Z'
  else if n >= 97 && n <= 122 then
    Some (n - 97 + 26)  -- 'a'..'z'
  else if n >= 48 && n <= 57 then
    Some (n - 48 + 52)  -- '0'..'9'
  else if urlSafe && c == '-' then
    Some 62
  else if urlSafe && c == '_' then
    Some 63
  else if not urlSafe && c == '+' then
    Some 62
  else if not urlSafe && c == '/' then
    Some 63
  else
    None

-- # Encoding

-- Characters are consed on and reversed once at the end: appending each
-- quad to the accumulator instead would be linear in the characters already
-- emitted, making the whole encode quadratic in the input's length.
encodeGo : Bytes -> Int -> Int -> Bool -> List Char -> List Char
encodeGo bs i0 n urlSafe acc0 = go i0 acc0
  where
    go i acc
      | i >= n = reverse acc
      | otherwise =
        let remain = n - i
        let b0 = byteAt i bs
        let b1 = if remain > 1 then byteAt (i + 1) bs else 0
        let b2 = if remain > 2 then byteAt (i + 2) bs else 0
        let c0 = shiftRight b0 2
        let c1 = bitOr (shiftLeft (bitAnd b0 3) 4) (shiftRight b1 4)
        let c2 = bitOr (shiftLeft (bitAnd b1 15) 2) (shiftRight b2 6)
        let c3 = bitAnd b2 63
        let ch0 = b64Char c0 urlSafe
        let ch1 = b64Char c1 urlSafe
        let ch2 = if remain > 1 then b64Char c2 urlSafe else '='
        let ch3 = if remain > 2 then b64Char c3 urlSafe else '='
        go (i + 3) (ch3 :: ch2 :: ch1 :: ch0 :: acc)

{- | The bytes as standard base64, padded with `=`.

   > encode (encodeUtf8 "foobar")
   "Zm9vYmFy"
   > encode (encodeUtf8 "fo")
   "Zm8=" -}
export
encode : Bytes -> String
encode bs =
  stringFromChars (arrayFromList (encodeGo bs 0 (B.length bs) False []))

-- RFC 4648 test vectors.
-- > encode (encodeUtf8 "")
-- ""
-- > encode (encodeUtf8 "f")
-- "Zg=="
-- > encode (encodeUtf8 "foo")
-- "Zm9v"
-- > encode (encodeUtf8 "foob")
-- "Zm9vYg=="
-- > encode (encodeUtf8 "fooba")
-- "Zm9vYmE="

{- | The bytes as URL and filename safe base64, padded with `=`.

   > encodeUrlSafe (fromU8Array [|255, 239, 191|])
   "_--_" -}
export
encodeUrlSafe : Bytes -> String
encodeUrlSafe bs =
  stringFromChars (arrayFromList (encodeGo bs 0 (B.length bs) True []))

{- | The bytes as URL and filename safe base64, with no `=` padding.

   This is `encodeUrlSafe` with its trailing `=` removed; `decodeUrlSafeUnpadded`
   is its inverse.

   > encodeUrlSafeUnpadded (fromU8Array [|255, 239|])
   "_-8"
   > encodeUrlSafeUnpadded (fromU8Array [|255|])
   "_w" -}
export
encodeUrlSafeUnpadded : Bytes -> String
encodeUrlSafeUnpadded bs =
  let n = B.length bs
  S.take (4 * ((n + 2) / 3) - (3 - n % 3) % 3) (encodeUrlSafe bs)

{- | The UTF-8 bytes of a string as standard base64.

   > encodeString "foo"
   "Zm9v" -}
export
encodeString : String -> String
encodeString s = encode (encodeUtf8 s)

-- # Decoding

-- Ternary classification of a char in the two trailing group positions: a
-- real alphabet char (`TokVal code`), literal `=` padding (`TokPad`), or
-- anything else (`TokBad`, e.g. a stray non-alphabet character), kept
-- distinct from `TokPad` so a bad char is never mistaken for padding.
data Tok = TokVal Int | TokPad | TokBad

tok : Char -> Bool -> Tok
tok c urlSafe =
  if c == '=' then
    TokPad
  else match b64Val c urlSafe
    Some v => TokVal v
    None => TokBad

-- Decode one 4-char group.  `isLast` gates whether `=` padding is legal here
-- (only the final group of a well-formed input may be padded).
decodeQuad : Char ->
  Char ->
  Char ->
  Char ->
  Bool ->
  Bool ->
  Result String (List Int)
decodeQuad c0 c1 c2 c3 urlSafe isLast = match (
  b64Val c0 urlSafe,
  b64Val c1 urlSafe,
  tok c2 urlSafe,
  tok c3 urlSafe,
)
  (Some a, Some b, TokVal c, TokVal d) => Ok [
    bitOr (shiftLeft a 2) (shiftRight b 4),
    bitOr (shiftLeft (bitAnd b 15) 4) (shiftRight c 2),
    bitOr (shiftLeft (bitAnd c 3) 6) d,
  ]
  (Some a, Some b, TokVal c, TokPad) =>
    if isLast then
      Ok [
        bitOr (shiftLeft a 2) (shiftRight b 4),
        bitOr (shiftLeft (bitAnd b 15) 4) (shiftRight c 2),
      ]
    else
      Err "base64.decode: misplaced padding"
  (Some a, Some b, TokPad, TokPad) =>
    if isLast then
      Ok [bitOr (shiftLeft a 2) (shiftRight b 4)]
    else
      Err "base64.decode: misplaced padding"
  _ => Err "base64.decode: invalid character or padding"

-- Bytes are consed on and reversed once at the end: appending each quad's
-- bytes to the accumulator instead would be linear in the bytes already
-- decoded, making the whole decode quadratic in the input's length.  The
-- per-quad `reverse bytes ++ acc` is bounded work, since `decodeQuad` yields
-- at most three bytes.
decodeGo : Array Char ->
  Int ->
  Int ->
  Bool ->
  List Int ->
  Result String (List Int)
decodeGo chars i0 n urlSafe acc0 = go i0 acc0
  where
    go i acc
      | i >= n = Ok (reverse acc)
      | otherwise =
        let isLast = i + 4 == n
        match (decodeQuad
          (charAt i chars)
          (charAt (i + 1) chars)
          (charAt (i + 2) chars)
          (charAt (i + 3) chars)
          urlSafe
          isLast)
          Err e => Err e
          Ok bytes => go (i + 4) (reverse bytes ++ acc)

decodeWith : String -> Bool -> Result String Bytes
decodeWith s urlSafe =
  let chars = toChars s
  let n = arrayLength chars
  if n % 4 /= 0 then
    Err "base64.decode: length not a multiple of 4"
  else
    -- Each decoded byte is built from bit-shifts of the 6-bit alphabet
    -- values, so the byte domain holds by construction and the checked door
    -- would only add a scan.
    map
      (xs => fromArrayAssumeByteDomain (arrayFromList xs))
      (decodeGo chars 0 n urlSafe [])

{- | The bytes written in standard base64, as a `Bytes`.

   `Err` when the length is not a multiple of four, a character is outside
   the alphabet, or padding appears anywhere but the end.

   > map toArray (decode "Zm9vYmFy")
   Ok [|102, 111, 111, 98, 97, 114|]
   > decode "Zg="
   Err "base64.decode: length not a multiple of 4" -}
export
decode : String -> Result String Bytes
decode s = decodeWith s False

-- > map toArray (decode "")
-- Ok [||]
-- > map toArray (decode "Zg==")
-- Ok [|102|]
-- > map toArray (decode "Zm8=")
-- Ok [|102, 111|]
-- > map toArray (decode "Zm9v")
-- Ok [|102, 111, 111|]
-- > decode "Z@=="
-- Err "base64.decode: invalid character or padding"

{- | The bytes written in URL and filename safe base64, as a `Bytes`.

   > map toArray (decodeUrlSafe "_--_")
   Ok [|255, 239, 191|] -}
export
decodeUrlSafe : String -> Result String Bytes
decodeUrlSafe s = decodeWith s True

{- | The bytes written in URL and filename safe base64 with no padding, as a
   `Bytes`.

   Accepts what `decodeUrlSafe` accepts once the padding is restored, so
   non-zero bits left over in the last character are ignored as they are
   there. `Err` when the string contains `=` (padding is not part of this
   form), or when its length is one more than a multiple of four, which no
   byte string encodes to, or when a character is outside the alphabet. The
   checks run in that order.

   > map toArray (decodeUrlSafeUnpadded "_-8")
   Ok [|255, 239|]
   > decodeUrlSafeUnpadded "_w=="
   Err "base64.decode: padding not allowed in unpadded input"
   > decodeUrlSafeUnpadded "Zm9vY"
   Err "base64.decode: impossible unpadded length"
   > decodeUrlSafeUnpadded "Z@"
   Err "base64.decode: invalid character or padding" -}
export
decodeUrlSafeUnpadded : String -> Result String Bytes
decodeUrlSafeUnpadded s =
  let n = arrayLength (toChars s)
  if S.contains "=" s then
    Err "base64.decode: padding not allowed in unpadded input"
  else if n % 4 == 1 then
    Err "base64.decode: impossible unpadded length"
  else
    decodeWith (s ++ S.repeat ((4 - n % 4) % 4) "=") True

{- | The string whose UTF-8 bytes are written in standard base64.

   > decodeString "Zm9v"
   Ok "foo" -}
export
decodeString : String -> Result String String
decodeString s = map (bs => fromUtf8 (toArray bs)) (decode s)

-- ── Properties ──────────────────────────────────────────────────────────────

toBytes : List Int -> Bytes
toBytes xs =
  fromArrayAssumeByteDomain
    (arrayFromList (map (b => (b % 256 + 256) % 256) xs))

prop "base64 round-trip: decode (encode b) == Ok b" (xs : List Int) =
  let b = toBytes xs
  decode (encode b) == Ok b

prop "base64 url-safe round-trip: decodeUrlSafe (encodeUrlSafe b) == Ok b" (xs : List Int) =
  let b = toBytes xs
  decodeUrlSafe (encodeUrlSafe b) == Ok b

prop "base64 encoded length is a multiple of 4" (xs : List Int) =
  let b = toBytes xs
  stringLength (encode b) % 4 == 0
# DESUGAR
(DUse false (UseGroup ("array") ((mem "get" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "encodeUtf8" false) (mem "fromArrayAssumeByteDomain" false) (mem "fromU8Array" false) (mem "toArray" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("string") ((mem "fromUtf8" false) (mem "toChars" false))))
(DUse false (UseAlias ("u8") "U8"))
(DTypeSig false "byteAt" (TyFun (TyCon "Int") (TyFun (TyCon "Bytes") (TyCon "Int"))))
(DFunDef false "byteAt" ((PVar "i") (PVar "bs")) (EMatch (EApp (EApp (EVar "B.get") (EVar "i")) (EVar "bs")) (arm (PCon "Some" (PVar "b")) () (EApp (EVar "U8.toInt") (EVar "b"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "base64: index out of bounds"))))))
(DTypeSig false "charAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Char"))))
(DFunDef false "charAt" ((PVar "i") (PVar "arr")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "base64: index out of bounds"))) (EApp (EApp (EVar "get") (EVar "i")) (EVar "arr"))))
(DTypeSig false "b64Char" (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Char"))))
(DFunDef false "b64Char" ((PVar "n") (PVar "urlSafe")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 26))) (EApp (EVar "charOrFallback") (EApp (EVar "charFromCode") (EBinOp "+" (EVar "n") (ELit (LInt 65))))) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 52))) (EApp (EVar "charOrFallback") (EApp (EVar "charFromCode") (EBinOp "-" (EBinOp "+" (EVar "n") (ELit (LInt 97))) (ELit (LInt 26))))) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 62))) (EApp (EVar "charOrFallback") (EApp (EVar "charFromCode") (EBinOp "-" (EBinOp "+" (EVar "n") (ELit (LInt 48))) (ELit (LInt 52))))) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 62))) (EIf (EVar "urlSafe") (ELit (LChar "-")) (ELit (LChar "+"))) (EIf (EVar "otherwise") (EIf (EVar "urlSafe") (ELit (LChar "_")) (ELit (LChar "/"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "charOrFallback" (TyFun (TyApp (TyCon "Option") (TyCon "Char")) (TyCon "Char")))
(DFunDef false "charOrFallback" ((PCon "Some" (PVar "c"))) (EVar "c"))
(DFunDef false "charOrFallback" ((PCon "None")) (ELit (LChar "?")))
(DTypeSig false "b64Val" (TyFun (TyCon "Char") (TyFun (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "b64Val" ((PVar "c") (PVar "urlSafe")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "charCode") (EVar "c"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 65))) (EBinOp "<=" (EVar "n") (ELit (LInt 90)))) (EApp (EVar "Some") (EBinOp "-" (EVar "n") (ELit (LInt 65)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 97))) (EBinOp "<=" (EVar "n") (ELit (LInt 122)))) (EApp (EVar "Some") (EBinOp "+" (EBinOp "-" (EVar "n") (ELit (LInt 97))) (ELit (LInt 26)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 48))) (EBinOp "<=" (EVar "n") (ELit (LInt 57)))) (EApp (EVar "Some") (EBinOp "+" (EBinOp "-" (EVar "n") (ELit (LInt 48))) (ELit (LInt 52)))) (EIf (EBinOp "&&" (EVar "urlSafe") (EBinOp "==" (EVar "c") (ELit (LChar "-")))) (EApp (EVar "Some") (ELit (LInt 62))) (EIf (EBinOp "&&" (EVar "urlSafe") (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EApp (EVar "Some") (ELit (LInt 63))) (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "urlSafe")) (EBinOp "==" (EVar "c") (ELit (LChar "+")))) (EApp (EVar "Some") (ELit (LInt 62))) (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "urlSafe")) (EBinOp "==" (EVar "c") (ELit (LChar "/")))) (EApp (EVar "Some") (ELit (LInt 63))) (EVar "None")))))))))))
(DTypeSig false "encodeGo" (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "Char"))))))))
(DFunDef false "encodeGo" ((PVar "bs") (PVar "i0") (PVar "n") (PVar "urlSafe") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "reverse") (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "remain") (EBinOp "-" (EVar "n") (EVar "i"))) (DoLet false false (PVar "b0") (EApp (EApp (EVar "byteAt") (EVar "i")) (EVar "bs"))) (DoLet false false (PVar "b1") (EIf (EBinOp ">" (EVar "remain") (ELit (LInt 1))) (EApp (EApp (EVar "byteAt") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "bs")) (ELit (LInt 0)))) (DoLet false false (PVar "b2") (EIf (EBinOp ">" (EVar "remain") (ELit (LInt 2))) (EApp (EApp (EVar "byteAt") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "bs")) (ELit (LInt 0)))) (DoLet false false (PVar "c0") (EApp (EApp (EVar "shiftRight") (EVar "b0")) (ELit (LInt 2)))) (DoLet false false (PVar "c1") (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EApp (EApp (EVar "bitAnd") (EVar "b0")) (ELit (LInt 3)))) (ELit (LInt 4)))) (EApp (EApp (EVar "shiftRight") (EVar "b1")) (ELit (LInt 4))))) (DoLet false false (PVar "c2") (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EApp (EApp (EVar "bitAnd") (EVar "b1")) (ELit (LInt 15)))) (ELit (LInt 2)))) (EApp (EApp (EVar "shiftRight") (EVar "b2")) (ELit (LInt 6))))) (DoLet false false (PVar "c3") (EApp (EApp (EVar "bitAnd") (EVar "b2")) (ELit (LInt 63)))) (DoLet false false (PVar "ch0") (EApp (EApp (EVar "b64Char") (EVar "c0")) (EVar "urlSafe"))) (DoLet false false (PVar "ch1") (EApp (EApp (EVar "b64Char") (EVar "c1")) (EVar "urlSafe"))) (DoLet false false (PVar "ch2") (EIf (EBinOp ">" (EVar "remain") (ELit (LInt 1))) (EApp (EApp (EVar "b64Char") (EVar "c2")) (EVar "urlSafe")) (ELit (LChar "=")))) (DoLet false false (PVar "ch3") (EIf (EBinOp ">" (EVar "remain") (ELit (LInt 2))) (EApp (EApp (EVar "b64Char") (EVar "c3")) (EVar "urlSafe")) (ELit (LChar "=")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EBinOp "::" (EVar "ch3") (EBinOp "::" (EVar "ch2") (EBinOp "::" (EVar "ch1") (EBinOp "::" (EVar "ch0") (EVar "acc")))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig true "encode" (TyFun (TyCon "Bytes") (TyCon "String")))
(DFunDef false "encode" ((PVar "bs")) (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EApp (EApp (EApp (EApp (EVar "encodeGo") (EVar "bs")) (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bs"))) (EVar "False")) (EListLit)))))
(DTypeSig true "encodeUrlSafe" (TyFun (TyCon "Bytes") (TyCon "String")))
(DFunDef false "encodeUrlSafe" ((PVar "bs")) (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EApp (EApp (EApp (EApp (EVar "encodeGo") (EVar "bs")) (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bs"))) (EVar "True")) (EListLit)))))
(DTypeSig true "encodeUrlSafeUnpadded" (TyFun (TyCon "Bytes") (TyCon "String")))
(DFunDef false "encodeUrlSafeUnpadded" ((PVar "bs")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "B.length") (EVar "bs"))) (DoExpr (EApp (EApp (EVar "S.take") (EBinOp "-" (EBinOp "*" (ELit (LInt 4)) (EBinOp "/" (EBinOp "+" (EVar "n") (ELit (LInt 2))) (ELit (LInt 3)))) (EBinOp "%" (EBinOp "-" (ELit (LInt 3)) (EBinOp "%" (EVar "n") (ELit (LInt 3)))) (ELit (LInt 3))))) (EApp (EVar "encodeUrlSafe") (EVar "bs"))))))
(DTypeSig true "encodeString" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "encodeString" ((PVar "s")) (EApp (EVar "encode") (EApp (EVar "encodeUtf8") (EVar "s"))))
(DData Private "Tok" () ((variant "TokVal" (ConPos (TyCon "Int"))) (variant "TokPad" (ConPos)) (variant "TokBad" (ConPos))) ())
(DTypeSig false "tok" (TyFun (TyCon "Char") (TyFun (TyCon "Bool") (TyCon "Tok"))))
(DFunDef false "tok" ((PVar "c") (PVar "urlSafe")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "="))) (EVar "TokPad") (EMatch (EApp (EApp (EVar "b64Val") (EVar "c")) (EVar "urlSafe")) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "TokVal") (EVar "v"))) (arm (PCon "None") () (EVar "TokBad")))))
(DTypeSig false "decodeQuad" (TyFun (TyCon "Char") (TyFun (TyCon "Char") (TyFun (TyCon "Char") (TyFun (TyCon "Char") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int"))))))))))
(DFunDef false "decodeQuad" ((PVar "c0") (PVar "c1") (PVar "c2") (PVar "c3") (PVar "urlSafe") (PVar "isLast")) (EMatch (ETuple (EApp (EApp (EVar "b64Val") (EVar "c0")) (EVar "urlSafe")) (EApp (EApp (EVar "b64Val") (EVar "c1")) (EVar "urlSafe")) (EApp (EApp (EVar "tok") (EVar "c2")) (EVar "urlSafe")) (EApp (EApp (EVar "tok") (EVar "c3")) (EVar "urlSafe"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b")) (PCon "TokVal" (PVar "c")) (PCon "TokVal" (PVar "d"))) () (EApp (EVar "Ok") (EListLit (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EVar "a")) (ELit (LInt 2)))) (EApp (EApp (EVar "shiftRight") (EVar "b")) (ELit (LInt 4)))) (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EApp (EApp (EVar "bitAnd") (EVar "b")) (ELit (LInt 15)))) (ELit (LInt 4)))) (EApp (EApp (EVar "shiftRight") (EVar "c")) (ELit (LInt 2)))) (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EApp (EApp (EVar "bitAnd") (EVar "c")) (ELit (LInt 3)))) (ELit (LInt 6)))) (EVar "d"))))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b")) (PCon "TokVal" (PVar "c")) (PCon "TokPad")) () (EIf (EVar "isLast") (EApp (EVar "Ok") (EListLit (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EVar "a")) (ELit (LInt 2)))) (EApp (EApp (EVar "shiftRight") (EVar "b")) (ELit (LInt 4)))) (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EApp (EApp (EVar "bitAnd") (EVar "b")) (ELit (LInt 15)))) (ELit (LInt 4)))) (EApp (EApp (EVar "shiftRight") (EVar "c")) (ELit (LInt 2)))))) (EApp (EVar "Err") (ELit (LString "base64.decode: misplaced padding"))))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b")) (PCon "TokPad") (PCon "TokPad")) () (EIf (EVar "isLast") (EApp (EVar "Ok") (EListLit (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EVar "a")) (ELit (LInt 2)))) (EApp (EApp (EVar "shiftRight") (EVar "b")) (ELit (LInt 4)))))) (EApp (EVar "Err") (ELit (LString "base64.decode: misplaced padding"))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "base64.decode: invalid character or padding"))))))
(DTypeSig false "decodeGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))))))))
(DFunDef false "decodeGo" ((PVar "chars") (PVar "i0") (PVar "n") (PVar "urlSafe") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "acc"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "isLast") (EBinOp "==" (EBinOp "+" (EVar "i") (ELit (LInt 4))) (EVar "n"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "decodeQuad") (EApp (EApp (EVar "charAt") (EVar "i")) (EVar "chars"))) (EApp (EApp (EVar "charAt") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "chars"))) (EApp (EApp (EVar "charAt") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "chars"))) (EApp (EApp (EVar "charAt") (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EVar "chars"))) (EVar "urlSafe")) (EVar "isLast")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "bytes")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 4)))) (EBinOp "++" (EApp (EVar "reverse") (EVar "bytes")) (EVar "acc"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "decodeWith" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bytes")))))
(DFunDef false "decodeWith" ((PVar "s") (PVar "urlSafe")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "toChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "chars"))) (DoExpr (EIf (EBinOp "/=" (EBinOp "%" (EVar "n") (ELit (LInt 4))) (ELit (LInt 0))) (EApp (EVar "Err") (ELit (LString "base64.decode: length not a multiple of 4"))) (EApp (EApp (EVar "map") (ELam ((PVar "xs")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EVar "xs"))))) (EApp (EApp (EApp (EApp (EApp (EVar "decodeGo") (EVar "chars")) (ELit (LInt 0))) (EVar "n")) (EVar "urlSafe")) (EListLit)))))))
(DTypeSig true "decode" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bytes"))))
(DFunDef false "decode" ((PVar "s")) (EApp (EApp (EVar "decodeWith") (EVar "s")) (EVar "False")))
(DTypeSig true "decodeUrlSafe" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bytes"))))
(DFunDef false "decodeUrlSafe" ((PVar "s")) (EApp (EApp (EVar "decodeWith") (EVar "s")) (EVar "True")))
(DTypeSig true "decodeUrlSafeUnpadded" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bytes"))))
(DFunDef false "decodeUrlSafeUnpadded" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EApp (EVar "toChars") (EVar "s")))) (DoExpr (EIf (EApp (EApp (EVar "S.contains") (ELit (LString "="))) (EVar "s")) (EApp (EVar "Err") (ELit (LString "base64.decode: padding not allowed in unpadded input"))) (EIf (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 4))) (ELit (LInt 1))) (EApp (EVar "Err") (ELit (LString "base64.decode: impossible unpadded length"))) (EApp (EApp (EVar "decodeWith") (EBinOp "++" (EVar "s") (EApp (EApp (EVar "S.repeat") (EBinOp "%" (EBinOp "-" (ELit (LInt 4)) (EBinOp "%" (EVar "n") (ELit (LInt 4)))) (ELit (LInt 4)))) (ELit (LString "="))))) (EVar "True")))))))
(DTypeSig true "decodeString" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "decodeString" ((PVar "s")) (EApp (EApp (EVar "map") (ELam ((PVar "bs")) (EApp (EVar "fromUtf8") (EApp (EVar "toArray") (EVar "bs"))))) (EApp (EVar "decode") (EVar "s"))))
(DTypeSig false "toBytes" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bytes")))
(DFunDef false "toBytes" ((PVar "xs")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "b") (ELit (LInt 256))) (ELit (LInt 256))) (ELit (LInt 256))))) (EVar "xs")))))
(DProp false "base64 round-trip: decode (encode b) == Ok b" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "decode") (EApp (EVar "encode") (EVar "b"))) (EApp (EVar "Ok") (EVar "b"))))))
(DProp false "base64 url-safe round-trip: decodeUrlSafe (encodeUrlSafe b) == Ok b" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "decodeUrlSafe") (EApp (EVar "encodeUrlSafe") (EVar "b"))) (EApp (EVar "Ok") (EVar "b"))))))
(DProp false "base64 encoded length is a multiple of 4" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoExpr (EBinOp "==" (EBinOp "%" (EApp (EVar "stringLength") (EApp (EVar "encode") (EVar "b"))) (ELit (LInt 4))) (ELit (LInt 0))))))
# MARK
(DUse false (UseGroup ("array") ((mem "get" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "encodeUtf8" false) (mem "fromArrayAssumeByteDomain" false) (mem "fromU8Array" false) (mem "toArray" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("string") ((mem "fromUtf8" false) (mem "toChars" false))))
(DUse false (UseAlias ("u8") "U8"))
(DTypeSig false "byteAt" (TyFun (TyCon "Int") (TyFun (TyCon "Bytes") (TyCon "Int"))))
(DFunDef false "byteAt" ((PVar "i") (PVar "bs")) (EMatch (EApp (EApp (EVar "B.get") (EVar "i")) (EVar "bs")) (arm (PCon "Some" (PVar "b")) () (EApp (EVar "U8.toInt") (EVar "b"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "base64: index out of bounds"))))))
(DTypeSig false "charAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Char"))))
(DFunDef false "charAt" ((PVar "i") (PVar "arr")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "base64: index out of bounds"))) (EApp (EApp (EVar "get") (EVar "i")) (EVar "arr"))))
(DTypeSig false "b64Char" (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Char"))))
(DFunDef false "b64Char" ((PVar "n") (PVar "urlSafe")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 26))) (EApp (EVar "charOrFallback") (EApp (EVar "charFromCode") (EBinOp "+" (EVar "n") (ELit (LInt 65))))) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 52))) (EApp (EVar "charOrFallback") (EApp (EVar "charFromCode") (EBinOp "-" (EBinOp "+" (EVar "n") (ELit (LInt 97))) (ELit (LInt 26))))) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 62))) (EApp (EVar "charOrFallback") (EApp (EVar "charFromCode") (EBinOp "-" (EBinOp "+" (EVar "n") (ELit (LInt 48))) (ELit (LInt 52))))) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 62))) (EIf (EVar "urlSafe") (ELit (LChar "-")) (ELit (LChar "+"))) (EIf (EVar "otherwise") (EIf (EVar "urlSafe") (ELit (LChar "_")) (ELit (LChar "/"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "charOrFallback" (TyFun (TyApp (TyCon "Option") (TyCon "Char")) (TyCon "Char")))
(DFunDef false "charOrFallback" ((PCon "Some" (PVar "c"))) (EVar "c"))
(DFunDef false "charOrFallback" ((PCon "None")) (ELit (LChar "?")))
(DTypeSig false "b64Val" (TyFun (TyCon "Char") (TyFun (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "b64Val" ((PVar "c") (PVar "urlSafe")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "charCode") (EVar "c"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 65))) (EBinOp "<=" (EVar "n") (ELit (LInt 90)))) (EApp (EVar "Some") (EBinOp "-" (EVar "n") (ELit (LInt 65)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 97))) (EBinOp "<=" (EVar "n") (ELit (LInt 122)))) (EApp (EVar "Some") (EBinOp "+" (EBinOp "-" (EVar "n") (ELit (LInt 97))) (ELit (LInt 26)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 48))) (EBinOp "<=" (EVar "n") (ELit (LInt 57)))) (EApp (EVar "Some") (EBinOp "+" (EBinOp "-" (EVar "n") (ELit (LInt 48))) (ELit (LInt 52)))) (EIf (EBinOp "&&" (EVar "urlSafe") (EBinOp "==" (EVar "c") (ELit (LChar "-")))) (EApp (EVar "Some") (ELit (LInt 62))) (EIf (EBinOp "&&" (EVar "urlSafe") (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EApp (EVar "Some") (ELit (LInt 63))) (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "urlSafe")) (EBinOp "==" (EVar "c") (ELit (LChar "+")))) (EApp (EVar "Some") (ELit (LInt 62))) (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "urlSafe")) (EBinOp "==" (EVar "c") (ELit (LChar "/")))) (EApp (EVar "Some") (ELit (LInt 63))) (EVar "None")))))))))))
(DTypeSig false "encodeGo" (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "Char"))))))))
(DFunDef false "encodeGo" ((PVar "bs") (PVar "i0") (PVar "n") (PVar "urlSafe") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "reverse") (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "remain") (EBinOp "-" (EVar "n") (EVar "i"))) (DoLet false false (PVar "b0") (EApp (EApp (EVar "byteAt") (EVar "i")) (EVar "bs"))) (DoLet false false (PVar "b1") (EIf (EBinOp ">" (EVar "remain") (ELit (LInt 1))) (EApp (EApp (EVar "byteAt") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "bs")) (ELit (LInt 0)))) (DoLet false false (PVar "b2") (EIf (EBinOp ">" (EVar "remain") (ELit (LInt 2))) (EApp (EApp (EVar "byteAt") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "bs")) (ELit (LInt 0)))) (DoLet false false (PVar "c0") (EApp (EApp (EVar "shiftRight") (EVar "b0")) (ELit (LInt 2)))) (DoLet false false (PVar "c1") (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EApp (EApp (EVar "bitAnd") (EVar "b0")) (ELit (LInt 3)))) (ELit (LInt 4)))) (EApp (EApp (EVar "shiftRight") (EVar "b1")) (ELit (LInt 4))))) (DoLet false false (PVar "c2") (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EApp (EApp (EVar "bitAnd") (EVar "b1")) (ELit (LInt 15)))) (ELit (LInt 2)))) (EApp (EApp (EVar "shiftRight") (EVar "b2")) (ELit (LInt 6))))) (DoLet false false (PVar "c3") (EApp (EApp (EVar "bitAnd") (EVar "b2")) (ELit (LInt 63)))) (DoLet false false (PVar "ch0") (EApp (EApp (EVar "b64Char") (EVar "c0")) (EVar "urlSafe"))) (DoLet false false (PVar "ch1") (EApp (EApp (EVar "b64Char") (EVar "c1")) (EVar "urlSafe"))) (DoLet false false (PVar "ch2") (EIf (EBinOp ">" (EVar "remain") (ELit (LInt 1))) (EApp (EApp (EVar "b64Char") (EVar "c2")) (EVar "urlSafe")) (ELit (LChar "=")))) (DoLet false false (PVar "ch3") (EIf (EBinOp ">" (EVar "remain") (ELit (LInt 2))) (EApp (EApp (EVar "b64Char") (EVar "c3")) (EVar "urlSafe")) (ELit (LChar "=")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EBinOp "::" (EVar "ch3") (EBinOp "::" (EVar "ch2") (EBinOp "::" (EVar "ch1") (EBinOp "::" (EVar "ch0") (EVar "acc")))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig true "encode" (TyFun (TyCon "Bytes") (TyCon "String")))
(DFunDef false "encode" ((PVar "bs")) (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EApp (EApp (EApp (EApp (EVar "encodeGo") (EVar "bs")) (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bs"))) (EVar "False")) (EListLit)))))
(DTypeSig true "encodeUrlSafe" (TyFun (TyCon "Bytes") (TyCon "String")))
(DFunDef false "encodeUrlSafe" ((PVar "bs")) (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EApp (EApp (EApp (EApp (EVar "encodeGo") (EVar "bs")) (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bs"))) (EVar "True")) (EListLit)))))
(DTypeSig true "encodeUrlSafeUnpadded" (TyFun (TyCon "Bytes") (TyCon "String")))
(DFunDef false "encodeUrlSafeUnpadded" ((PVar "bs")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "B.length") (EVar "bs"))) (DoExpr (EApp (EApp (EVar "S.take") (EBinOp "-" (EBinOp "*" (ELit (LInt 4)) (EBinOp "/" (EBinOp "+" (EVar "n") (ELit (LInt 2))) (ELit (LInt 3)))) (EBinOp "%" (EBinOp "-" (ELit (LInt 3)) (EBinOp "%" (EVar "n") (ELit (LInt 3)))) (ELit (LInt 3))))) (EApp (EVar "encodeUrlSafe") (EVar "bs"))))))
(DTypeSig true "encodeString" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "encodeString" ((PVar "s")) (EApp (EVar "encode") (EApp (EVar "encodeUtf8") (EVar "s"))))
(DData Private "Tok" () ((variant "TokVal" (ConPos (TyCon "Int"))) (variant "TokPad" (ConPos)) (variant "TokBad" (ConPos))) ())
(DTypeSig false "tok" (TyFun (TyCon "Char") (TyFun (TyCon "Bool") (TyCon "Tok"))))
(DFunDef false "tok" ((PVar "c") (PVar "urlSafe")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "="))) (EVar "TokPad") (EMatch (EApp (EApp (EVar "b64Val") (EVar "c")) (EVar "urlSafe")) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "TokVal") (EVar "v"))) (arm (PCon "None") () (EVar "TokBad")))))
(DTypeSig false "decodeQuad" (TyFun (TyCon "Char") (TyFun (TyCon "Char") (TyFun (TyCon "Char") (TyFun (TyCon "Char") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int"))))))))))
(DFunDef false "decodeQuad" ((PVar "c0") (PVar "c1") (PVar "c2") (PVar "c3") (PVar "urlSafe") (PVar "isLast")) (EMatch (ETuple (EApp (EApp (EVar "b64Val") (EVar "c0")) (EVar "urlSafe")) (EApp (EApp (EVar "b64Val") (EVar "c1")) (EVar "urlSafe")) (EApp (EApp (EVar "tok") (EVar "c2")) (EVar "urlSafe")) (EApp (EApp (EVar "tok") (EVar "c3")) (EVar "urlSafe"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b")) (PCon "TokVal" (PVar "c")) (PCon "TokVal" (PVar "d"))) () (EApp (EVar "Ok") (EListLit (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EVar "a")) (ELit (LInt 2)))) (EApp (EApp (EVar "shiftRight") (EVar "b")) (ELit (LInt 4)))) (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EApp (EApp (EVar "bitAnd") (EVar "b")) (ELit (LInt 15)))) (ELit (LInt 4)))) (EApp (EApp (EVar "shiftRight") (EVar "c")) (ELit (LInt 2)))) (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EApp (EApp (EVar "bitAnd") (EVar "c")) (ELit (LInt 3)))) (ELit (LInt 6)))) (EVar "d"))))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b")) (PCon "TokVal" (PVar "c")) (PCon "TokPad")) () (EIf (EVar "isLast") (EApp (EVar "Ok") (EListLit (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EVar "a")) (ELit (LInt 2)))) (EApp (EApp (EVar "shiftRight") (EVar "b")) (ELit (LInt 4)))) (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EApp (EApp (EVar "bitAnd") (EVar "b")) (ELit (LInt 15)))) (ELit (LInt 4)))) (EApp (EApp (EVar "shiftRight") (EVar "c")) (ELit (LInt 2)))))) (EApp (EVar "Err") (ELit (LString "base64.decode: misplaced padding"))))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b")) (PCon "TokPad") (PCon "TokPad")) () (EIf (EVar "isLast") (EApp (EVar "Ok") (EListLit (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EVar "a")) (ELit (LInt 2)))) (EApp (EApp (EVar "shiftRight") (EVar "b")) (ELit (LInt 4)))))) (EApp (EVar "Err") (ELit (LString "base64.decode: misplaced padding"))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "base64.decode: invalid character or padding"))))))
(DTypeSig false "decodeGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))))))))
(DFunDef false "decodeGo" ((PVar "chars") (PVar "i0") (PVar "n") (PVar "urlSafe") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "acc"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "isLast") (EBinOp "==" (EBinOp "+" (EVar "i") (ELit (LInt 4))) (EVar "n"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "decodeQuad") (EApp (EApp (EVar "charAt") (EVar "i")) (EVar "chars"))) (EApp (EApp (EVar "charAt") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "chars"))) (EApp (EApp (EVar "charAt") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "chars"))) (EApp (EApp (EVar "charAt") (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EVar "chars"))) (EVar "urlSafe")) (EVar "isLast")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "bytes")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 4)))) (EBinOp "++" (EApp (EVar "reverse") (EVar "bytes")) (EVar "acc"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "decodeWith" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bytes")))))
(DFunDef false "decodeWith" ((PVar "s") (PVar "urlSafe")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "toChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "chars"))) (DoExpr (EIf (EBinOp "/=" (EBinOp "%" (EVar "n") (ELit (LInt 4))) (ELit (LInt 0))) (EApp (EVar "Err") (ELit (LString "base64.decode: length not a multiple of 4"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "xs")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EVar "xs"))))) (EApp (EApp (EApp (EApp (EApp (EVar "decodeGo") (EVar "chars")) (ELit (LInt 0))) (EVar "n")) (EVar "urlSafe")) (EListLit)))))))
(DTypeSig true "decode" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bytes"))))
(DFunDef false "decode" ((PVar "s")) (EApp (EApp (EVar "decodeWith") (EVar "s")) (EVar "False")))
(DTypeSig true "decodeUrlSafe" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bytes"))))
(DFunDef false "decodeUrlSafe" ((PVar "s")) (EApp (EApp (EVar "decodeWith") (EVar "s")) (EVar "True")))
(DTypeSig true "decodeUrlSafeUnpadded" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bytes"))))
(DFunDef false "decodeUrlSafeUnpadded" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EApp (EVar "toChars") (EVar "s")))) (DoExpr (EIf (EApp (EApp (EVar "S.contains") (ELit (LString "="))) (EVar "s")) (EApp (EVar "Err") (ELit (LString "base64.decode: padding not allowed in unpadded input"))) (EIf (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 4))) (ELit (LInt 1))) (EApp (EVar "Err") (ELit (LString "base64.decode: impossible unpadded length"))) (EApp (EApp (EVar "decodeWith") (EBinOp "++" (EVar "s") (EApp (EApp (EVar "S.repeat") (EBinOp "%" (EBinOp "-" (ELit (LInt 4)) (EBinOp "%" (EVar "n") (ELit (LInt 4)))) (ELit (LInt 4)))) (ELit (LString "="))))) (EVar "True")))))))
(DTypeSig true "decodeString" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "decodeString" ((PVar "s")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "bs")) (EApp (EVar "fromUtf8") (EApp (EVar "toArray") (EVar "bs"))))) (EApp (EVar "decode") (EVar "s"))))
(DTypeSig false "toBytes" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bytes")))
(DFunDef false "toBytes" ((PVar "xs")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "b") (ELit (LInt 256))) (ELit (LInt 256))) (ELit (LInt 256))))) (EVar "xs")))))
(DProp false "base64 round-trip: decode (encode b) == Ok b" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "decode") (EApp (EVar "encode") (EVar "b"))) (EApp (EVar "Ok") (EVar "b"))))))
(DProp false "base64 url-safe round-trip: decodeUrlSafe (encodeUrlSafe b) == Ok b" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "decodeUrlSafe") (EApp (EVar "encodeUrlSafe") (EVar "b"))) (EApp (EVar "Ok") (EVar "b"))))))
(DProp false "base64 encoded length is a multiple of 4" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoExpr (EBinOp "==" (EBinOp "%" (EApp (EVar "stringLength") (EApp (EVar "encode") (EVar "b"))) (ELit (LInt 4))) (ELit (LInt 0))))))
