# META
source_lines=98
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/checksum/crc32.mdk`.
--
-- Every fixed expected value comes from Python's `zlib.crc32`, never from this
-- module's own output. The vectors of the `gzip` project's own tests are
-- among them. The properties check the table-driven checksum against an
-- independent bit-serial reference, and check that summing a stream in two
-- pieces equals summing it whole.

import array.{fromList, makeWith}
import bytes as B
import bytes.{Bytes, encodeUtf8, fromArrayAssumeByteDomain}
import checksum.crc32.{digest, update}
import list.{replicate}
import test.{expectEqual}
import u32 as U32
import u8 as U8

-- Each element keeps its low 8 bits, so a generated `Int` list is a byte string.
bytesOf : List Int -> Bytes
bytesOf xs = fromArrayAssumeByteDomain (fromList xs)

-- # Fixed vectors

test "the empty input sums to 0" = expectEqual 0 (digest (bytesOf []))

test "one byte" = expectEqual 3904355907 (digest (encodeUtf8 "a"))

test "the standard check value of \"123456789\" is cbf43926" =
  expectEqual "cbf43926" (U32.toHex (digest (encodeUtf8 "123456789")))

test "bytes at and above 0x80" =
  expectEqual 3512481647 (digest (bytesOf [128, 255, 0, 129, 254]))

test "the gzip trailer of \"hello\"" =
  expectEqual 907060870 (digest (encodeUtf8 "hello"))

test "32 zero bytes" = expectEqual 420107693 (digest (bytesOf (replicate 32 0)))

test "32 bytes of 0xff" =
  expectEqual 4285311755 (digest (bytesOf (replicate 32 255)))

test "update from 0 is digest" =
  expectEqual 907060870 (update (encodeUtf8 "hello") 0)

test "summing in three pieces" =
  expectEqual
    3421780262
    (0
      |> update (encodeUtf8 "123")
      |> update (bytesOf [])
      |> update (encodeUtf8 "456789"))

-- 20000 bytes, byte i holding i mod 251, under the tree evaluator's call-depth
-- limit of 25000. `crc32_stack_test.mdk` sums a mebibyte. Python:
-- `zlib.crc32(bytes(i % 251 for i in range(20000)))`.
test "20000 bytes" =
  expectEqual
    908052199
    (digest (fromArrayAssumeByteDomain (makeWith 20000 (i => i % 251))))

-- # An independent bit-serial reference
--
-- It XORs each whole byte into the register and then shifts eight times,
-- where the module looks the byte up in a table. It carries its own copy of
-- the polynomial and runs on `Int` with an explicit 32-bit mask, so a broken
-- table, polynomial or `U32` operation makes the two sides disagree.

refPoly : Int
refPoly = 3988292384

refMask : Int
refMask = 4294967295

refCrc : Bytes -> Int
refCrc bs = bitXor (B.fold refByte refMask bs) refMask

refByte : Int -> U8 -> Int
refByte crc byte = shifts 8 (bitXor crc (U8.toInt byte))
  where
    shifts 0 c = c
    shifts k c =
      let shifted = shiftRight c 1
      shifts (k - 1) (if bitAnd c 1 == 1 then
        bitXor refPoly shifted
      else
        shifted)

prop "digest agrees with the bit-serial reference" (xs : List Int) =
  let bs = bytesOf xs
  U32.toInt (digest bs) == refCrc bs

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
(DUse false (UseGroup ("checksum" "crc32") ((mem "digest" false) (mem "update" false))))
(DUse false (UseGroup ("list") ((mem "replicate" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DUse false (UseAlias ("u32") "U32"))
(DUse false (UseAlias ("u8") "U8"))
(DTypeSig false "bytesOf" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bytes")))
(DFunDef false "bytesOf" ((PVar "xs")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "fromList") (EVar "xs"))))
(DTest false "the empty input sums to 0" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "digest") (EApp (EVar "bytesOf") (EListLit)))))
(DTest false "one byte" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3904355907))) (EApp (EVar "digest") (EApp (EVar "encodeUtf8") (ELit (LString "a"))))))
(DTest false "the standard check value of \"123456789\" is cbf43926" (EApp (EApp (EVar "expectEqual") (ELit (LString "cbf43926"))) (EApp (EVar "U32.toHex") (EApp (EVar "digest") (EApp (EVar "encodeUtf8") (ELit (LString "123456789")))))))
(DTest false "bytes at and above 0x80" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3512481647))) (EApp (EVar "digest") (EApp (EVar "bytesOf") (EListLit (ELit (LInt 128)) (ELit (LInt 255)) (ELit (LInt 0)) (ELit (LInt 129)) (ELit (LInt 254)))))))
(DTest false "the gzip trailer of \"hello\"" (EApp (EApp (EVar "expectEqual") (ELit (LInt 907060870))) (EApp (EVar "digest") (EApp (EVar "encodeUtf8") (ELit (LString "hello"))))))
(DTest false "32 zero bytes" (EApp (EApp (EVar "expectEqual") (ELit (LInt 420107693))) (EApp (EVar "digest") (EApp (EVar "bytesOf") (EApp (EApp (EVar "replicate") (ELit (LInt 32))) (ELit (LInt 0)))))))
(DTest false "32 bytes of 0xff" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4285311755))) (EApp (EVar "digest") (EApp (EVar "bytesOf") (EApp (EApp (EVar "replicate") (ELit (LInt 32))) (ELit (LInt 255)))))))
(DTest false "update from 0 is digest" (EApp (EApp (EVar "expectEqual") (ELit (LInt 907060870))) (EApp (EApp (EVar "update") (EApp (EVar "encodeUtf8") (ELit (LString "hello")))) (ELit (LInt 0)))))
(DTest false "summing in three pieces" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3421780262))) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (ELit (LInt 0)) (EApp (EVar "update") (EApp (EVar "encodeUtf8") (ELit (LString "123"))))) (EApp (EVar "update") (EApp (EVar "bytesOf") (EListLit)))) (EApp (EVar "update") (EApp (EVar "encodeUtf8") (ELit (LString "456789")))))))
(DTest false "20000 bytes" (EApp (EApp (EVar "expectEqual") (ELit (LInt 908052199))) (EApp (EVar "digest") (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EApp (EVar "makeWith") (ELit (LInt 20000))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 251)))))))))
(DTypeSig false "refPoly" (TyCon "Int"))
(DFunDef false "refPoly" () (ELit (LInt 3988292384)))
(DTypeSig false "refMask" (TyCon "Int"))
(DFunDef false "refMask" () (ELit (LInt 4294967295)))
(DTypeSig false "refCrc" (TyFun (TyCon "Bytes") (TyCon "Int")))
(DFunDef false "refCrc" ((PVar "bs")) (EApp (EApp (EVar "bitXor") (EApp (EApp (EApp (EVar "B.fold") (EVar "refByte")) (EVar "refMask")) (EVar "bs"))) (EVar "refMask")))
(DTypeSig false "refByte" (TyFun (TyCon "Int") (TyFun (TyCon "U8") (TyCon "Int"))))
(DFunDef false "refByte" ((PVar "crc") (PVar "byte")) (ELetGroup ((lgb "shifts" (clause ((PLit (LInt 0)) (PVar "c")) (EVar "c")) (clause ((PVar "k") (PVar "c")) (EBlock (DoLet false false (PVar "shifted") (EApp (EApp (EVar "shiftRight") (EVar "c")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "shifts") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EBinOp "==" (EApp (EApp (EVar "bitAnd") (EVar "c")) (ELit (LInt 1))) (ELit (LInt 1))) (EApp (EApp (EVar "bitXor") (EVar "refPoly")) (EVar "shifted")) (EVar "shifted")))))))) (EApp (EApp (EVar "shifts") (ELit (LInt 8))) (EApp (EApp (EVar "bitXor") (EVar "crc")) (EApp (EVar "U8.toInt") (EVar "byte"))))))
(DProp false "digest agrees with the bit-serial reference" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "bs") (EApp (EVar "bytesOf") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "U32.toInt") (EApp (EVar "digest") (EVar "bs"))) (EApp (EVar "refCrc") (EVar "bs"))))))
(DProp false "summing in two pieces split anywhere equals digest" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "bs") (EApp (EVar "bytesOf") (EVar "xs"))) (DoLet false false (PVar "n") (EBinOp "+" (EApp (EVar "B.length") (EVar "bs")) (ELit (LInt 1)))) (DoLet false false (PTuple (PVar "front") (PVar "back")) (EApp (EApp (EVar "B.splitAt") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "k") (EVar "n")) (EVar "n")) (EVar "n"))) (EVar "bs"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "update") (EVar "back")) (EApp (EApp (EVar "update") (EVar "front")) (ELit (LInt 0)))) (EApp (EVar "digest") (EVar "bs"))))))
# MARK
(DUse false (UseGroup ("array") ((mem "fromList" false) (mem "makeWith" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "encodeUtf8" false) (mem "fromArrayAssumeByteDomain" false))))
(DUse false (UseGroup ("checksum" "crc32") ((mem "digest" false) (mem "update" false))))
(DUse false (UseGroup ("list") ((mem "replicate" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DUse false (UseAlias ("u32") "U32"))
(DUse false (UseAlias ("u8") "U8"))
(DTypeSig false "bytesOf" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bytes")))
(DFunDef false "bytesOf" ((PVar "xs")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "fromList") (EVar "xs"))))
(DTest false "the empty input sums to 0" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "digest") (EApp (EVar "bytesOf") (EListLit)))))
(DTest false "one byte" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3904355907))) (EApp (EVar "digest") (EApp (EVar "encodeUtf8") (ELit (LString "a"))))))
(DTest false "the standard check value of \"123456789\" is cbf43926" (EApp (EApp (EVar "expectEqual") (ELit (LString "cbf43926"))) (EApp (EVar "U32.toHex") (EApp (EVar "digest") (EApp (EVar "encodeUtf8") (ELit (LString "123456789")))))))
(DTest false "bytes at and above 0x80" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3512481647))) (EApp (EVar "digest") (EApp (EVar "bytesOf") (EListLit (ELit (LInt 128)) (ELit (LInt 255)) (ELit (LInt 0)) (ELit (LInt 129)) (ELit (LInt 254)))))))
(DTest false "the gzip trailer of \"hello\"" (EApp (EApp (EVar "expectEqual") (ELit (LInt 907060870))) (EApp (EVar "digest") (EApp (EVar "encodeUtf8") (ELit (LString "hello"))))))
(DTest false "32 zero bytes" (EApp (EApp (EVar "expectEqual") (ELit (LInt 420107693))) (EApp (EVar "digest") (EApp (EVar "bytesOf") (EApp (EApp (EVar "replicate") (ELit (LInt 32))) (ELit (LInt 0)))))))
(DTest false "32 bytes of 0xff" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4285311755))) (EApp (EVar "digest") (EApp (EVar "bytesOf") (EApp (EApp (EVar "replicate") (ELit (LInt 32))) (ELit (LInt 255)))))))
(DTest false "update from 0 is digest" (EApp (EApp (EVar "expectEqual") (ELit (LInt 907060870))) (EApp (EApp (EVar "update") (EApp (EVar "encodeUtf8") (ELit (LString "hello")))) (ELit (LInt 0)))))
(DTest false "summing in three pieces" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3421780262))) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (ELit (LInt 0)) (EApp (EVar "update") (EApp (EVar "encodeUtf8") (ELit (LString "123"))))) (EApp (EVar "update") (EApp (EVar "bytesOf") (EListLit)))) (EApp (EVar "update") (EApp (EVar "encodeUtf8") (ELit (LString "456789")))))))
(DTest false "20000 bytes" (EApp (EApp (EVar "expectEqual") (ELit (LInt 908052199))) (EApp (EVar "digest") (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EApp (EVar "makeWith") (ELit (LInt 20000))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 251)))))))))
(DTypeSig false "refPoly" (TyCon "Int"))
(DFunDef false "refPoly" () (ELit (LInt 3988292384)))
(DTypeSig false "refMask" (TyCon "Int"))
(DFunDef false "refMask" () (ELit (LInt 4294967295)))
(DTypeSig false "refCrc" (TyFun (TyCon "Bytes") (TyCon "Int")))
(DFunDef false "refCrc" ((PVar "bs")) (EApp (EApp (EVar "bitXor") (EApp (EApp (EApp (EVar "B.fold") (EVar "refByte")) (EVar "refMask")) (EVar "bs"))) (EVar "refMask")))
(DTypeSig false "refByte" (TyFun (TyCon "Int") (TyFun (TyCon "U8") (TyCon "Int"))))
(DFunDef false "refByte" ((PVar "crc") (PVar "byte")) (ELetGroup ((lgb "shifts" (clause ((PLit (LInt 0)) (PVar "c")) (EVar "c")) (clause ((PVar "k") (PVar "c")) (EBlock (DoLet false false (PVar "shifted") (EApp (EApp (EVar "shiftRight") (EVar "c")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "shifts") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EBinOp "==" (EApp (EApp (EVar "bitAnd") (EVar "c")) (ELit (LInt 1))) (ELit (LInt 1))) (EApp (EApp (EVar "bitXor") (EVar "refPoly")) (EVar "shifted")) (EVar "shifted")))))))) (EApp (EApp (EVar "shifts") (ELit (LInt 8))) (EApp (EApp (EVar "bitXor") (EVar "crc")) (EApp (EVar "U8.toInt") (EVar "byte"))))))
(DProp false "digest agrees with the bit-serial reference" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "bs") (EApp (EVar "bytesOf") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "U32.toInt") (EApp (EVar "digest") (EVar "bs"))) (EApp (EVar "refCrc") (EVar "bs"))))))
(DProp false "summing in two pieces split anywhere equals digest" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "bs") (EApp (EVar "bytesOf") (EVar "xs"))) (DoLet false false (PVar "n") (EBinOp "+" (EApp (EVar "B.length") (EVar "bs")) (ELit (LInt 1)))) (DoLet false false (PTuple (PVar "front") (PVar "back")) (EApp (EApp (EVar "B.splitAt") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "k") (EVar "n")) (EVar "n")) (EVar "n"))) (EVar "bs"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "update") (EVar "back")) (EApp (EApp (EVar "update") (EVar "front")) (ELit (LInt 0)))) (EApp (EVar "digest") (EVar "bs"))))))
