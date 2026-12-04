# META
source_lines=172
stages=DESUGAR,MARK
# SOURCE
-- Tests for the unpadded URL-safe pair in `stdlib/base64.mdk`, and for every
-- encoder on an input longer than `medaka run`'s call-depth limit.
--
-- The padded `encodeUrlSafe` and `decodeUrlSafe` are the reference: the
-- unpadded encoder is the padded one with its `=` removed, and the unpadded
-- decoder agrees with the padded one on the string with its padding
-- restored. Byte strings compare as arrays, so a prop does not depend on how
-- `Bytes` equality is spelled under each engine.

import base64.{
  decodeUrlSafe,
  decodeUrlSafeUnpadded,
  encode,
  encodeString,
  encodeUrlSafe,
  encodeUrlSafeUnpadded,
}
import bytes.{Bytes, fromArrayAssumeByteDomain, fromU8Array, toArray}
import math.{floorMod}
import string as S
import test.{expectAll, expectEqual}
import u8 as U8

-- # Helpers

-- Each integer reduced to its low byte, so a generated list becomes any byte string.
toBytes : List Int -> Bytes
toBytes xs = fromU8Array (arrayFromList (map U8.truncate xs))

-- The padding `=` that makes an unpadded string a multiple of four long.
repad : String -> String
repad s = s ++ S.repeat ((4 - stringLength s % 4) % 4) "="

asArrays : Result String Bytes -> Result String (Array Int)
asArrays = map toArray

-- The URL-safe alphabet, so a prop can pick a character out of it.
alphabet : String
alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

alphabetChar : Int -> String
alphabetChar k = S.take 1 (S.drop (floorMod k 64) alphabet)

-- # Fixed cases

test "encoding drops the padding of the padded twin" = expectAll [
  expectEqual "" (encodeUrlSafeUnpadded (fromU8Array [||])),
  expectEqual "Zg" (encodeUrlSafeUnpadded (fromU8Array [|102|])),
  expectEqual "Zm8" (encodeUrlSafeUnpadded (fromU8Array [|102, 111|])),
  expectEqual "Zm9v" (encodeUrlSafeUnpadded (fromU8Array [|102, 111, 111|])),
  expectEqual
    "Zm9vYg"
    (encodeUrlSafeUnpadded (fromU8Array [|102, 111, 111, 98|])),
  expectEqual "_-8" (encodeUrlSafeUnpadded (fromU8Array [|255, 239|])),
  expectEqual "_w" (encodeUrlSafeUnpadded (fromU8Array [|255|])),
]

test "decoding reads the unpadded forms back" = expectAll [
  expectEqual (Ok [||]) (asArrays (decodeUrlSafeUnpadded "")),
  expectEqual (Ok [|102|]) (asArrays (decodeUrlSafeUnpadded "Zg")),
  expectEqual (Ok [|102, 111|]) (asArrays (decodeUrlSafeUnpadded "Zm8")),
  expectEqual (Ok [|102, 111, 111|]) (asArrays (decodeUrlSafeUnpadded "Zm9v")),
  expectEqual (Ok [|255, 239|]) (asArrays (decodeUrlSafeUnpadded "_-8")),
]

test "decoding ignores leftover bits in the last character as the padded twin does" = expectAll
  [
    expectEqual (Ok [|102|]) (asArrays (decodeUrlSafeUnpadded "Zh")),
    expectEqual
      (asArrays (decodeUrlSafe "Zh=="))
      (asArrays (decodeUrlSafeUnpadded "Zh")),
    expectEqual (Ok [|102, 111|]) (asArrays (decodeUrlSafeUnpadded "Zm9")),
  ]

test "padding anywhere is refused with its own message" = expectAll [
  expectEqual
    (Err "base64.decode: padding not allowed in unpadded input")
    (asArrays (decodeUrlSafeUnpadded "Zg==")),
  expectEqual
    (Err "base64.decode: padding not allowed in unpadded input")
    (asArrays (decodeUrlSafeUnpadded "Zm9v=")),
  expectEqual
    (Err "base64.decode: padding not allowed in unpadded input")
    (asArrays (decodeUrlSafeUnpadded "Z=g")),
  expectEqual
    (Err "base64.decode: padding not allowed in unpadded input")
    (asArrays (decodeUrlSafeUnpadded "=")),
]

test "a length one more than a multiple of four is refused with its own message" = expectAll
  [
    expectEqual
      (Err "base64.decode: impossible unpadded length")
      (asArrays (decodeUrlSafeUnpadded "Z")),
    expectEqual
      (Err "base64.decode: impossible unpadded length")
      (asArrays (decodeUrlSafeUnpadded "Zm9vY")),
    expectEqual
      (Err "base64.decode: impossible unpadded length")
      (asArrays (decodeUrlSafeUnpadded "Zm9vYmFyZ")),
  ]

test "a character outside the URL-safe alphabet keeps the padded decoder's message" = expectAll
  [
    expectEqual
      (Err "base64.decode: invalid character or padding")
      (asArrays (decodeUrlSafeUnpadded "Z@")),
    expectEqual
      (Err "base64.decode: invalid character or padding")
      (asArrays (decodeUrlSafeUnpadded "+/8")),
    expectEqual
      (Err "base64.decode: invalid character or padding")
      (asArrays (decodeUrlSafeUnpadded "Zm9 ")),
  ]

test "the padded decoder's messages are unchanged" = expectAll [
  expectEqual
    (Err "base64.decode: length not a multiple of 4")
    (asArrays (decodeUrlSafe "Zg")),
  expectEqual
    (Err "base64.decode: invalid character or padding")
    (asArrays (decodeUrlSafe "Z@==")),
]

-- # One hundred thousand bytes

-- Every encoder returns on an input four times as long as the 25,000 frames
-- `medaka run` allows a call chain. By RFC 4648, three `A` bytes encode as
-- `QUFB` and the one byte left over as `QQ==`.
big : Int
big = 100000

manyA : Bytes
manyA = fromArrayAssumeByteDomain (arrayMakeWith big (_ => 65))

test "each encoder returns on 100000 bytes" = expectAll [
  expectEqual (S.repeat 33333 "QUFB" ++ "QQ==") (encode manyA),
  expectEqual (S.repeat 33333 "QUFB" ++ "QQ==") (encodeUrlSafe manyA),
  expectEqual (S.repeat 33333 "QUFB" ++ "QQ") (encodeUrlSafeUnpadded manyA),
  expectEqual
    (S.repeat 33333 "QUFB" ++ "QQ==")
    (encodeString (S.repeat big "A")),
]

-- # Properties

prop "unpadded round trip: decodeUrlSafeUnpadded (encodeUrlSafeUnpadded b) == Ok b" (xs : List Int) =
  let b = toBytes xs
  asArrays (decodeUrlSafeUnpadded (encodeUrlSafeUnpadded b)) == Ok (toArray b)

prop "the unpadded encoding is the padded one with its = removed" (xs : List Int) =
  let b = toBytes xs
  let padded = encodeUrlSafe b
  let unpadded = encodeUrlSafeUnpadded b
  repad unpadded == padded && not (S.contains "=" unpadded)

prop "the unpadded encoding has a length no byte string refuses" (xs : List Int) =
  stringLength (encodeUrlSafeUnpadded (toBytes xs)) % 4 /= 1

prop "unpadded decoding agrees with the padded decoder on the re-padded string" (xs : List Int) =
  let s = encodeUrlSafeUnpadded (toBytes xs)
  asArrays (decodeUrlSafeUnpadded s) == asArrays (decodeUrlSafe (repad s))

prop "unpadded decoding agrees with the padded decoder after the last character changes" (xs : List Int) (k : Int) =
  let s = encodeUrlSafeUnpadded (toBytes xs)
  let n = stringLength s
  if n == 0 then
    True
  else
    let changed = S.take (n - 1) s ++ alphabetChar k
    asArrays (decodeUrlSafeUnpadded changed)
      == asArrays (decodeUrlSafe (repad changed))
# DESUGAR
(DUse false (UseGroup ("base64") ((mem "decodeUrlSafe" false) (mem "decodeUrlSafeUnpadded" false) (mem "encode" false) (mem "encodeString" false) (mem "encodeUrlSafe" false) (mem "encodeUrlSafeUnpadded" false))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "fromArrayAssumeByteDomain" false) (mem "fromU8Array" false) (mem "toArray" false))))
(DUse false (UseGroup ("math") ((mem "floorMod" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DUse false (UseAlias ("u8") "U8"))
(DTypeSig false "toBytes" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bytes")))
(DFunDef false "toBytes" ((PVar "xs")) (EApp (EVar "fromU8Array") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "U8.truncate")) (EVar "xs")))))
(DTypeSig false "repad" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "repad" ((PVar "s")) (EBinOp "++" (EVar "s") (EApp (EApp (EVar "S.repeat") (EBinOp "%" (EBinOp "-" (ELit (LInt 4)) (EBinOp "%" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 4)))) (ELit (LInt 4)))) (ELit (LString "=")))))
(DTypeSig false "asArrays" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bytes")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Array") (TyCon "Int")))))
(DFunDef false "asArrays" () (EApp (EVar "map") (EVar "toArray")))
(DTypeSig false "alphabet" (TyCon "String"))
(DFunDef false "alphabet" () (ELit (LString "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")))
(DTypeSig false "alphabetChar" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "alphabetChar" ((PVar "k")) (EApp (EApp (EVar "S.take") (ELit (LInt 1))) (EApp (EApp (EVar "S.drop") (EApp (EApp (EVar "floorMod") (EVar "k")) (ELit (LInt 64)))) (EVar "alphabet"))))
(DTest false "encoding drops the padding of the padded twin" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "fromU8Array") (EArrayLit)))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Zg"))) (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 102)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Zm8"))) (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 102)) (ELit (LInt 111)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Zm9v"))) (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 102)) (ELit (LInt 111)) (ELit (LInt 111)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Zm9vYg"))) (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 102)) (ELit (LInt 111)) (ELit (LInt 111)) (ELit (LInt 98)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "_-8"))) (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 255)) (ELit (LInt 239)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "_w"))) (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 255)))))))))
(DTest false "decoding reads the unpadded forms back" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString ""))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 102))))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zg"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 102)) (ELit (LInt 111))))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zm8"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 102)) (ELit (LInt 111)) (ELit (LInt 111))))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zm9v"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 255)) (ELit (LInt 239))))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "_-8"))))))))
(DTest false "decoding ignores leftover bits in the last character as the padded twin does" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 102))))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zh"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafe") (ELit (LString "Zh=="))))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zh"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 102)) (ELit (LInt 111))))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zm9"))))))))
(DTest false "padding anywhere is refused with its own message" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: padding not allowed in unpadded input")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zg=="))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: padding not allowed in unpadded input")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zm9v="))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: padding not allowed in unpadded input")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Z=g"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: padding not allowed in unpadded input")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "="))))))))
(DTest false "a length one more than a multiple of four is refused with its own message" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: impossible unpadded length")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Z"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: impossible unpadded length")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zm9vY"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: impossible unpadded length")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zm9vYmFyZ"))))))))
(DTest false "a character outside the URL-safe alphabet keeps the padded decoder's message" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: invalid character or padding")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Z@"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: invalid character or padding")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "+/8"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: invalid character or padding")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zm9 "))))))))
(DTest false "the padded decoder's messages are unchanged" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: length not a multiple of 4")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafe") (ELit (LString "Zg"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: invalid character or padding")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafe") (ELit (LString "Z@=="))))))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTypeSig false "manyA" (TyCon "Bytes"))
(DFunDef false "manyA" () (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EApp (EVar "arrayMakeWith") (EVar "big")) (ELam (PWild) (ELit (LInt 65))))))
(DTest false "each encoder returns on 100000 bytes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EApp (EApp (EVar "S.repeat") (ELit (LInt 33333))) (ELit (LString "QUFB"))) (ELit (LString "QQ==")))) (EApp (EVar "encode") (EVar "manyA"))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EApp (EApp (EVar "S.repeat") (ELit (LInt 33333))) (ELit (LString "QUFB"))) (ELit (LString "QQ==")))) (EApp (EVar "encodeUrlSafe") (EVar "manyA"))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EApp (EApp (EVar "S.repeat") (ELit (LInt 33333))) (ELit (LString "QUFB"))) (ELit (LString "QQ")))) (EApp (EVar "encodeUrlSafeUnpadded") (EVar "manyA"))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EApp (EApp (EVar "S.repeat") (ELit (LInt 33333))) (ELit (LString "QUFB"))) (ELit (LString "QQ==")))) (EApp (EVar "encodeString") (EApp (EApp (EVar "S.repeat") (EVar "big")) (ELit (LString "A"))))))))
(DProp false "unpadded round trip: decodeUrlSafeUnpadded (encodeUrlSafeUnpadded b) == Ok b" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (EApp (EVar "encodeUrlSafeUnpadded") (EVar "b")))) (EApp (EVar "Ok") (EApp (EVar "toArray") (EVar "b")))))))
(DProp false "the unpadded encoding is the padded one with its = removed" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoLet false false (PVar "padded") (EApp (EVar "encodeUrlSafe") (EVar "b"))) (DoLet false false (PVar "unpadded") (EApp (EVar "encodeUrlSafeUnpadded") (EVar "b"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "repad") (EVar "unpadded")) (EVar "padded")) (EApp (EVar "not") (EApp (EApp (EVar "S.contains") (ELit (LString "="))) (EVar "unpadded")))))))
(DProp false "the unpadded encoding has a length no byte string refuses" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "/=" (EBinOp "%" (EApp (EVar "stringLength") (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "toBytes") (EVar "xs")))) (ELit (LInt 4))) (ELit (LInt 1))))
(DProp false "unpadded decoding agrees with the padded decoder on the re-padded string" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "toBytes") (EVar "xs")))) (DoExpr (EBinOp "==" (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (EVar "s"))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafe") (EApp (EVar "repad") (EVar "s"))))))))
(DProp false "unpadded decoding agrees with the padded decoder after the last character changes" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "toBytes") (EVar "xs")))) (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EVar "True") (EBlock (DoLet false false (PVar "changed") (EBinOp "++" (EApp (EApp (EVar "S.take") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EApp (EVar "alphabetChar") (EVar "k")))) (DoExpr (EBinOp "==" (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (EVar "changed"))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafe") (EApp (EVar "repad") (EVar "changed")))))))))))
# MARK
(DUse false (UseGroup ("base64") ((mem "decodeUrlSafe" false) (mem "decodeUrlSafeUnpadded" false) (mem "encode" false) (mem "encodeString" false) (mem "encodeUrlSafe" false) (mem "encodeUrlSafeUnpadded" false))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "fromArrayAssumeByteDomain" false) (mem "fromU8Array" false) (mem "toArray" false))))
(DUse false (UseGroup ("math") ((mem "floorMod" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DUse false (UseAlias ("u8") "U8"))
(DTypeSig false "toBytes" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bytes")))
(DFunDef false "toBytes" ((PVar "xs")) (EApp (EVar "fromU8Array") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "U8.truncate")) (EVar "xs")))))
(DTypeSig false "repad" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "repad" ((PVar "s")) (EBinOp "++" (EVar "s") (EApp (EApp (EVar "S.repeat") (EBinOp "%" (EBinOp "-" (ELit (LInt 4)) (EBinOp "%" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 4)))) (ELit (LInt 4)))) (ELit (LString "=")))))
(DTypeSig false "asArrays" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bytes")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Array") (TyCon "Int")))))
(DFunDef false "asArrays" () (EApp (EMethodRef "map") (EVar "toArray")))
(DTypeSig false "alphabet" (TyCon "String"))
(DFunDef false "alphabet" () (ELit (LString "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")))
(DTypeSig false "alphabetChar" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "alphabetChar" ((PVar "k")) (EApp (EApp (EVar "S.take") (ELit (LInt 1))) (EApp (EApp (EVar "S.drop") (EApp (EApp (EVar "floorMod") (EVar "k")) (ELit (LInt 64)))) (EVar "alphabet"))))
(DTest false "encoding drops the padding of the padded twin" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "fromU8Array") (EArrayLit)))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Zg"))) (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 102)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Zm8"))) (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 102)) (ELit (LInt 111)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Zm9v"))) (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 102)) (ELit (LInt 111)) (ELit (LInt 111)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Zm9vYg"))) (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 102)) (ELit (LInt 111)) (ELit (LInt 111)) (ELit (LInt 98)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "_-8"))) (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 255)) (ELit (LInt 239)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "_w"))) (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 255)))))))))
(DTest false "decoding reads the unpadded forms back" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString ""))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 102))))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zg"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 102)) (ELit (LInt 111))))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zm8"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 102)) (ELit (LInt 111)) (ELit (LInt 111))))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zm9v"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 255)) (ELit (LInt 239))))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "_-8"))))))))
(DTest false "decoding ignores leftover bits in the last character as the padded twin does" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 102))))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zh"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafe") (ELit (LString "Zh=="))))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zh"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 102)) (ELit (LInt 111))))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zm9"))))))))
(DTest false "padding anywhere is refused with its own message" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: padding not allowed in unpadded input")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zg=="))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: padding not allowed in unpadded input")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zm9v="))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: padding not allowed in unpadded input")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Z=g"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: padding not allowed in unpadded input")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "="))))))))
(DTest false "a length one more than a multiple of four is refused with its own message" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: impossible unpadded length")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Z"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: impossible unpadded length")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zm9vY"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: impossible unpadded length")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zm9vYmFyZ"))))))))
(DTest false "a character outside the URL-safe alphabet keeps the padded decoder's message" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: invalid character or padding")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Z@"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: invalid character or padding")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "+/8"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: invalid character or padding")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (ELit (LString "Zm9 "))))))))
(DTest false "the padded decoder's messages are unchanged" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: length not a multiple of 4")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafe") (ELit (LString "Zg"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "base64.decode: invalid character or padding")))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafe") (ELit (LString "Z@=="))))))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTypeSig false "manyA" (TyCon "Bytes"))
(DFunDef false "manyA" () (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EApp (EVar "arrayMakeWith") (EVar "big")) (ELam (PWild) (ELit (LInt 65))))))
(DTest false "each encoder returns on 100000 bytes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EApp (EApp (EVar "S.repeat") (ELit (LInt 33333))) (ELit (LString "QUFB"))) (ELit (LString "QQ==")))) (EApp (EVar "encode") (EVar "manyA"))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EApp (EApp (EVar "S.repeat") (ELit (LInt 33333))) (ELit (LString "QUFB"))) (ELit (LString "QQ==")))) (EApp (EVar "encodeUrlSafe") (EVar "manyA"))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EApp (EApp (EVar "S.repeat") (ELit (LInt 33333))) (ELit (LString "QUFB"))) (ELit (LString "QQ")))) (EApp (EVar "encodeUrlSafeUnpadded") (EVar "manyA"))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EApp (EApp (EVar "S.repeat") (ELit (LInt 33333))) (ELit (LString "QUFB"))) (ELit (LString "QQ==")))) (EApp (EVar "encodeString") (EApp (EApp (EVar "S.repeat") (EVar "big")) (ELit (LString "A"))))))))
(DProp false "unpadded round trip: decodeUrlSafeUnpadded (encodeUrlSafeUnpadded b) == Ok b" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (EApp (EVar "encodeUrlSafeUnpadded") (EVar "b")))) (EApp (EVar "Ok") (EApp (EVar "toArray") (EVar "b")))))))
(DProp false "the unpadded encoding is the padded one with its = removed" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "toBytes") (EVar "xs"))) (DoLet false false (PVar "padded") (EApp (EVar "encodeUrlSafe") (EVar "b"))) (DoLet false false (PVar "unpadded") (EApp (EVar "encodeUrlSafeUnpadded") (EVar "b"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "repad") (EVar "unpadded")) (EVar "padded")) (EApp (EVar "not") (EApp (EApp (EVar "S.contains") (ELit (LString "="))) (EVar "unpadded")))))))
(DProp false "the unpadded encoding has a length no byte string refuses" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "/=" (EBinOp "%" (EApp (EVar "stringLength") (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "toBytes") (EVar "xs")))) (ELit (LInt 4))) (ELit (LInt 1))))
(DProp false "unpadded decoding agrees with the padded decoder on the re-padded string" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "toBytes") (EVar "xs")))) (DoExpr (EBinOp "==" (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (EVar "s"))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafe") (EApp (EVar "repad") (EVar "s"))))))))
(DProp false "unpadded decoding agrees with the padded decoder after the last character changes" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "toBytes") (EVar "xs")))) (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EVar "True") (EBlock (DoLet false false (PVar "changed") (EBinOp "++" (EApp (EApp (EVar "S.take") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EApp (EVar "alphabetChar") (EVar "k")))) (DoExpr (EBinOp "==" (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafeUnpadded") (EVar "changed"))) (EApp (EVar "asArrays") (EApp (EVar "decodeUrlSafe") (EApp (EVar "repad") (EVar "changed")))))))))))
