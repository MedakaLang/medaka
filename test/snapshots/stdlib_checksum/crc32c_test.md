# META
source_lines=101
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/checksum/crc32c.mdk`.
--
-- The check value and the four 32-byte vectors are those of RFC 3720
-- appendix B.4, recomputed with an independent bit-serial Python function;
-- the other fixed values come from that same function, never from this
-- module's own output. The properties check the table-driven checksum
-- against a bit-at-a-time reference, and check that summing a stream in two
-- pieces equals summing it whole.

import array.{fromList, makeWith}
import bytes as B
import bytes.{Bytes, encodeUtf8, fromArrayAssumeByteDomain}
import checksum.crc32c.{digest, update}
import list.{replicate}
import test.{expectEqual}
import u32 as U32
import u8 as U8

-- Each element keeps its low 8 bits, so a generated `Int` list is a byte string.
bytesOf : List Int -> Bytes
bytesOf xs = fromArrayAssumeByteDomain (fromList xs)

-- # Fixed vectors

test "the empty input sums to 0" = expectEqual 0 (digest (bytesOf []))

test "the standard check value of \"123456789\" is e3069283" =
  expectEqual "e3069283" (U32.toHex (digest (encodeUtf8 "123456789")))

test "RFC 3720: 32 zero bytes" =
  expectEqual "8a9136aa" (U32.toHex (digest (bytesOf (replicate 32 0))))

test "RFC 3720: 32 bytes of 0xff" =
  expectEqual "62a8ab43" (U32.toHex (digest (bytesOf (replicate 32 255))))

test "RFC 3720: bytes 0 to 31 ascending" =
  expectEqual "46dd794e" (U32.toHex (digest (bytesOf [0..=31])))

test "RFC 3720: bytes 31 down to 0" =
  expectEqual "113fdb5c" (U32.toHex (digest (bytesOf (map (31 - _) [0..=31]))))

test "bytes at and above 0x80" =
  expectEqual 3030710775 (digest (bytesOf [128, 255, 0, 129, 254]))

test "the bytes of \"hello\"" =
  expectEqual 2591144780 (digest (encodeUtf8 "hello"))

test "summing in three pieces" =
  expectEqual
    3808858755
    (0
      |> update (encodeUtf8 "123")
      |> update (bytesOf [])
      |> update (encodeUtf8 "456789"))

-- 20000 bytes, byte i holding i mod 251, under the tree evaluator's call-depth
-- limit of 25000.
test "20000 bytes" =
  expectEqual
    2048148961
    (digest (fromArrayAssumeByteDomain (makeWith 20000 (i => i % 251))))

-- # An independent bit-at-a-time reference
--
-- It feeds the message in one bit at a time, least significant bit of each
-- byte first, where the module looks whole bytes up in a table. It carries
-- its own copy of the polynomial and runs on `Int` with an explicit 32-bit
-- mask, so a broken table, polynomial or `U32` operation makes the two sides
-- disagree.

castagnoli : Int
castagnoli = 2197175160

allOnes : Int
allOnes = 4294967295

-- One message bit into the register.
feedBit : Int -> Int -> Int
feedBit reg bit =
  let shifted = shiftRight reg 1
  if bitXor (bitAnd reg 1) bit == 1 then bitXor shifted castagnoli else shifted

feedByte : Int -> U8 -> Int
feedByte reg byte =
  let b = U8.toInt byte
  fold (r i => feedBit r (bitAnd (shiftRight b i) 1)) reg [0..=7]

bitwiseCrc : Bytes -> Int
bitwiseCrc bs = bitXor (B.fold feedByte allOnes bs) allOnes

prop "digest agrees with the bit-at-a-time reference" (xs : List Int) =
  let bs = bytesOf xs
  U32.toInt (digest bs) == bitwiseCrc bs

-- A wrong inversion at the start or end of `update` breaks this; a plain fold
-- split in two would not.
prop "summing in two pieces split anywhere equals digest" (xs : List Int) (k : Int) =
  let bs = bytesOf xs
  let n = B.length bs + 1
  let (front, back) = B.splitAt ((k % n + n) % n) bs
  update back (update front 0) == digest bs
# DESUGAR
(DUse false (UseGroup ("array") ((mem "fromList" false) (mem "makeWith" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "encodeUtf8" false) (mem "fromArrayAssumeByteDomain" false))))
(DUse false (UseGroup ("checksum" "crc32c") ((mem "digest" false) (mem "update" false))))
(DUse false (UseGroup ("list") ((mem "replicate" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DUse false (UseAlias ("u32") "U32"))
(DUse false (UseAlias ("u8") "U8"))
(DTypeSig false "bytesOf" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bytes")))
(DFunDef false "bytesOf" ((PVar "xs")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "fromList") (EVar "xs"))))
(DTest false "the empty input sums to 0" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "digest") (EApp (EVar "bytesOf") (EListLit)))))
(DTest false "the standard check value of \"123456789\" is e3069283" (EApp (EApp (EVar "expectEqual") (ELit (LString "e3069283"))) (EApp (EVar "U32.toHex") (EApp (EVar "digest") (EApp (EVar "encodeUtf8") (ELit (LString "123456789")))))))
(DTest false "RFC 3720: 32 zero bytes" (EApp (EApp (EVar "expectEqual") (ELit (LString "8a9136aa"))) (EApp (EVar "U32.toHex") (EApp (EVar "digest") (EApp (EVar "bytesOf") (EApp (EApp (EVar "replicate") (ELit (LInt 32))) (ELit (LInt 0))))))))
(DTest false "RFC 3720: 32 bytes of 0xff" (EApp (EApp (EVar "expectEqual") (ELit (LString "62a8ab43"))) (EApp (EVar "U32.toHex") (EApp (EVar "digest") (EApp (EVar "bytesOf") (EApp (EApp (EVar "replicate") (ELit (LInt 32))) (ELit (LInt 255))))))))
(DTest false "RFC 3720: bytes 0 to 31 ascending" (EApp (EApp (EVar "expectEqual") (ELit (LString "46dd794e"))) (EApp (EVar "U32.toHex") (EApp (EVar "digest") (EApp (EVar "bytesOf") (ERangeList (ELit (LInt 0)) (ELit (LInt 31)) true))))))
(DTest false "RFC 3720: bytes 31 down to 0" (EApp (EApp (EVar "expectEqual") (ELit (LString "113fdb5c"))) (EApp (EVar "U32.toHex") (EApp (EVar "digest") (EApp (EVar "bytesOf") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "-" (ELit (LInt 31)) (EVar "$sec$s")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 31)) true)))))))
(DTest false "bytes at and above 0x80" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3030710775))) (EApp (EVar "digest") (EApp (EVar "bytesOf") (EListLit (ELit (LInt 128)) (ELit (LInt 255)) (ELit (LInt 0)) (ELit (LInt 129)) (ELit (LInt 254)))))))
(DTest false "the bytes of \"hello\"" (EApp (EApp (EVar "expectEqual") (ELit (LInt 2591144780))) (EApp (EVar "digest") (EApp (EVar "encodeUtf8") (ELit (LString "hello"))))))
(DTest false "summing in three pieces" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3808858755))) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (ELit (LInt 0)) (EApp (EVar "update") (EApp (EVar "encodeUtf8") (ELit (LString "123"))))) (EApp (EVar "update") (EApp (EVar "bytesOf") (EListLit)))) (EApp (EVar "update") (EApp (EVar "encodeUtf8") (ELit (LString "456789")))))))
(DTest false "20000 bytes" (EApp (EApp (EVar "expectEqual") (ELit (LInt 2048148961))) (EApp (EVar "digest") (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EApp (EVar "makeWith") (ELit (LInt 20000))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 251)))))))))
(DTypeSig false "castagnoli" (TyCon "Int"))
(DFunDef false "castagnoli" () (ELit (LInt 2197175160)))
(DTypeSig false "allOnes" (TyCon "Int"))
(DFunDef false "allOnes" () (ELit (LInt 4294967295)))
(DTypeSig false "feedBit" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "feedBit" ((PVar "reg") (PVar "bit")) (EBlock (DoLet false false (PVar "shifted") (EApp (EApp (EVar "shiftRight") (EVar "reg")) (ELit (LInt 1)))) (DoExpr (EIf (EBinOp "==" (EApp (EApp (EVar "bitXor") (EApp (EApp (EVar "bitAnd") (EVar "reg")) (ELit (LInt 1)))) (EVar "bit")) (ELit (LInt 1))) (EApp (EApp (EVar "bitXor") (EVar "shifted")) (EVar "castagnoli")) (EVar "shifted")))))
(DTypeSig false "feedByte" (TyFun (TyCon "Int") (TyFun (TyCon "U8") (TyCon "Int"))))
(DFunDef false "feedByte" ((PVar "reg") (PVar "byte")) (EBlock (DoLet false false (PVar "b") (EApp (EVar "U8.toInt") (EVar "byte"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "r") (PVar "i")) (EApp (EApp (EVar "feedBit") (EVar "r")) (EApp (EApp (EVar "bitAnd") (EApp (EApp (EVar "shiftRight") (EVar "b")) (EVar "i"))) (ELit (LInt 1)))))) (EVar "reg")) (ERangeList (ELit (LInt 0)) (ELit (LInt 7)) true)))))
(DTypeSig false "bitwiseCrc" (TyFun (TyCon "Bytes") (TyCon "Int")))
(DFunDef false "bitwiseCrc" ((PVar "bs")) (EApp (EApp (EVar "bitXor") (EApp (EApp (EApp (EVar "B.fold") (EVar "feedByte")) (EVar "allOnes")) (EVar "bs"))) (EVar "allOnes")))
(DProp false "digest agrees with the bit-at-a-time reference" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "bs") (EApp (EVar "bytesOf") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "U32.toInt") (EApp (EVar "digest") (EVar "bs"))) (EApp (EVar "bitwiseCrc") (EVar "bs"))))))
(DProp false "summing in two pieces split anywhere equals digest" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "bs") (EApp (EVar "bytesOf") (EVar "xs"))) (DoLet false false (PVar "n") (EBinOp "+" (EApp (EVar "B.length") (EVar "bs")) (ELit (LInt 1)))) (DoLet false false (PTuple (PVar "front") (PVar "back")) (EApp (EApp (EVar "B.splitAt") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "k") (EVar "n")) (EVar "n")) (EVar "n"))) (EVar "bs"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "update") (EVar "back")) (EApp (EApp (EVar "update") (EVar "front")) (ELit (LInt 0)))) (EApp (EVar "digest") (EVar "bs"))))))
# MARK
(DUse false (UseGroup ("array") ((mem "fromList" false) (mem "makeWith" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "encodeUtf8" false) (mem "fromArrayAssumeByteDomain" false))))
(DUse false (UseGroup ("checksum" "crc32c") ((mem "digest" false) (mem "update" false))))
(DUse false (UseGroup ("list") ((mem "replicate" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DUse false (UseAlias ("u32") "U32"))
(DUse false (UseAlias ("u8") "U8"))
(DTypeSig false "bytesOf" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bytes")))
(DFunDef false "bytesOf" ((PVar "xs")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "fromList") (EVar "xs"))))
(DTest false "the empty input sums to 0" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "digest") (EApp (EVar "bytesOf") (EListLit)))))
(DTest false "the standard check value of \"123456789\" is e3069283" (EApp (EApp (EVar "expectEqual") (ELit (LString "e3069283"))) (EApp (EVar "U32.toHex") (EApp (EVar "digest") (EApp (EVar "encodeUtf8") (ELit (LString "123456789")))))))
(DTest false "RFC 3720: 32 zero bytes" (EApp (EApp (EVar "expectEqual") (ELit (LString "8a9136aa"))) (EApp (EVar "U32.toHex") (EApp (EVar "digest") (EApp (EVar "bytesOf") (EApp (EApp (EVar "replicate") (ELit (LInt 32))) (ELit (LInt 0))))))))
(DTest false "RFC 3720: 32 bytes of 0xff" (EApp (EApp (EVar "expectEqual") (ELit (LString "62a8ab43"))) (EApp (EVar "U32.toHex") (EApp (EVar "digest") (EApp (EVar "bytesOf") (EApp (EApp (EVar "replicate") (ELit (LInt 32))) (ELit (LInt 255))))))))
(DTest false "RFC 3720: bytes 0 to 31 ascending" (EApp (EApp (EVar "expectEqual") (ELit (LString "46dd794e"))) (EApp (EVar "U32.toHex") (EApp (EVar "digest") (EApp (EVar "bytesOf") (ERangeList (ELit (LInt 0)) (ELit (LInt 31)) true))))))
(DTest false "RFC 3720: bytes 31 down to 0" (EApp (EApp (EVar "expectEqual") (ELit (LString "113fdb5c"))) (EApp (EVar "U32.toHex") (EApp (EVar "digest") (EApp (EVar "bytesOf") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "-" (ELit (LInt 31)) (EVar "$sec$s")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 31)) true)))))))
(DTest false "bytes at and above 0x80" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3030710775))) (EApp (EVar "digest") (EApp (EVar "bytesOf") (EListLit (ELit (LInt 128)) (ELit (LInt 255)) (ELit (LInt 0)) (ELit (LInt 129)) (ELit (LInt 254)))))))
(DTest false "the bytes of \"hello\"" (EApp (EApp (EVar "expectEqual") (ELit (LInt 2591144780))) (EApp (EVar "digest") (EApp (EVar "encodeUtf8") (ELit (LString "hello"))))))
(DTest false "summing in three pieces" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3808858755))) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (ELit (LInt 0)) (EApp (EVar "update") (EApp (EVar "encodeUtf8") (ELit (LString "123"))))) (EApp (EVar "update") (EApp (EVar "bytesOf") (EListLit)))) (EApp (EVar "update") (EApp (EVar "encodeUtf8") (ELit (LString "456789")))))))
(DTest false "20000 bytes" (EApp (EApp (EVar "expectEqual") (ELit (LInt 2048148961))) (EApp (EVar "digest") (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EApp (EVar "makeWith") (ELit (LInt 20000))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 251)))))))))
(DTypeSig false "castagnoli" (TyCon "Int"))
(DFunDef false "castagnoli" () (ELit (LInt 2197175160)))
(DTypeSig false "allOnes" (TyCon "Int"))
(DFunDef false "allOnes" () (ELit (LInt 4294967295)))
(DTypeSig false "feedBit" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "feedBit" ((PVar "reg") (PVar "bit")) (EBlock (DoLet false false (PVar "shifted") (EApp (EApp (EVar "shiftRight") (EVar "reg")) (ELit (LInt 1)))) (DoExpr (EIf (EBinOp "==" (EApp (EApp (EVar "bitXor") (EApp (EApp (EVar "bitAnd") (EVar "reg")) (ELit (LInt 1)))) (EVar "bit")) (ELit (LInt 1))) (EApp (EApp (EVar "bitXor") (EVar "shifted")) (EVar "castagnoli")) (EVar "shifted")))))
(DTypeSig false "feedByte" (TyFun (TyCon "Int") (TyFun (TyCon "U8") (TyCon "Int"))))
(DFunDef false "feedByte" ((PVar "reg") (PVar "byte")) (EBlock (DoLet false false (PVar "b") (EApp (EVar "U8.toInt") (EVar "byte"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "r") (PVar "i")) (EApp (EApp (EVar "feedBit") (EVar "r")) (EApp (EApp (EVar "bitAnd") (EApp (EApp (EVar "shiftRight") (EVar "b")) (EVar "i"))) (ELit (LInt 1)))))) (EVar "reg")) (ERangeList (ELit (LInt 0)) (ELit (LInt 7)) true)))))
(DTypeSig false "bitwiseCrc" (TyFun (TyCon "Bytes") (TyCon "Int")))
(DFunDef false "bitwiseCrc" ((PVar "bs")) (EApp (EApp (EVar "bitXor") (EApp (EApp (EApp (EVar "B.fold") (EVar "feedByte")) (EVar "allOnes")) (EVar "bs"))) (EVar "allOnes")))
(DProp false "digest agrees with the bit-at-a-time reference" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "bs") (EApp (EVar "bytesOf") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "U32.toInt") (EApp (EVar "digest") (EVar "bs"))) (EApp (EVar "bitwiseCrc") (EVar "bs"))))))
(DProp false "summing in two pieces split anywhere equals digest" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "bs") (EApp (EVar "bytesOf") (EVar "xs"))) (DoLet false false (PVar "n") (EBinOp "+" (EApp (EVar "B.length") (EVar "bs")) (ELit (LInt 1)))) (DoLet false false (PTuple (PVar "front") (PVar "back")) (EApp (EApp (EVar "B.splitAt") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "k") (EVar "n")) (EVar "n")) (EVar "n"))) (EVar "bs"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "update") (EVar "back")) (EApp (EApp (EVar "update") (EVar "front")) (ELit (LInt 0)))) (EApp (EVar "digest") (EVar "bs"))))))
