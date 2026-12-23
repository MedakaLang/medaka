# META
source_lines=224
stages=DESUGAR,MARK
# SOURCE
-- Tests for `byte_parser.uvarint` and `byte_builder.emitUvarint`.
--
-- The round trip lives here rather than in `byte_parser.mdk` because
-- `byte_builder` imports `byte_parser`. Byte strings compare as arrays, so a
-- test does not depend on how `Bytes` equality is spelled under each engine.
--
-- The varint examples are the ones in the multiformats unsigned-varint
-- README (1 -> 01, 127 -> 7f, 128 -> 8001, 255 -> ff01, 300 -> ac02,
-- 16384 -> 808001), from
-- https://raw.githubusercontent.com/multiformats/unsigned-varint/dd184f1ce89c81808503bb719b5fcb13844d08f3/README.md
-- which also gives `81 00` as the non-minimal encoding of 1.

import byte_parser.{
  anyByte,
  many,
  run,
  runWithin,
  uvarint,
}
-- `orElse` is read qualified: the prelude's `Alternative` method has the same
-- name, and the unqualified import does not take precedence over it.
import byte_parser as BP
import byte_builder.{buildBytes, emitBeUint, emitLeUint, emitUvarint, new}
import bytes.{
  Bytes,
  fromArrayAssumeByteDomain,
  fromU8Array,
  length as bytesLength,
  toArray,
}
import list.{drop, take}
import int.{floorMod}
import test.{expectAll, expectEqual}
import u64 as U64

-- # Helpers

-- The encoding of `v`, as the bytes `emitUvarint` writes.
encode : U64 -> Bytes
encode v =
  let buf = new ()
  emitUvarint v buf
  buildBytes buf

encodedArray : U64 -> Array Int
encodedArray v = toArray (encode v)

decodeArray : Array U8 -> Result String U64
decodeArray xs = run uvarint (fromU8Array xs)

-- `v` written and read back.
roundTrip : U64 -> Result String U64
roundTrip v = run uvarint (encode v)

-- Ten bytes, each `0xff` but the last, which is `last`.
tenBytes : U8 -> Array U8
tenBytes last = [|255, 255, 255, 255, 255, 255, 255, 255, 255, last|]

-- A value spanning all 64 bits, from an `Int` the generator picks.
wide : Int -> U64
wide v = U64.bitXor (U64.truncate v) (U64.shiftLeft (U64.truncate v) 33)

-- # Encoding

test "the multiformats examples encode to their published bytes" = expectAll [
  expectEqual [|1|] (encodedArray 1),
  expectEqual [|127|] (encodedArray 127),
  expectEqual [|128, 1|] (encodedArray 128),
  expectEqual [|255, 1|] (encodedArray 255),
  expectEqual [|172, 2|] (encodedArray 300),
  expectEqual [|128, 128, 1|] (encodedArray 16384),
]

test "the multiformats examples decode from their published bytes" = expectAll [
  expectEqual (Ok 1) (decodeArray [|1|]),
  expectEqual (Ok 127) (decodeArray [|127|]),
  expectEqual (Ok 128) (decodeArray [|128, 1|]),
  expectEqual (Ok 255) (decodeArray [|255, 1|]),
  expectEqual (Ok 300) (decodeArray [|172, 2|]),
  expectEqual (Ok 16384) (decodeArray [|128, 128, 1|]),
]

test "zero is one byte and the largest U64 is ten" = expectAll [
  expectEqual [|0|] (encodedArray 0),
  expectEqual
    [|255, 255, 255, 255, 255, 255, 255, 255, 255, 1|]
    (encodedArray 0xFFFFFFFFFFFFFFFF),
  expectEqual
    [|128, 128, 128, 128, 128, 128, 128, 128, 128, 1|]
    (encodedArray 0x8000000000000000),
]

test "the boundary values round trip" = expectAll [
  expectEqual (Ok 0) (roundTrip 0),
  expectEqual (Ok 127) (roundTrip 127),
  expectEqual (Ok 128) (roundTrip 128),
  expectEqual (Ok 16383) (roundTrip 16383),
  expectEqual (Ok 16384) (roundTrip 16384),
  expectEqual (Ok 0x8000000000000000) (roundTrip 0x8000000000000000),
  expectEqual (Ok 0xFFFFFFFFFFFFFFFF) (roundTrip 0xFFFFFFFFFFFFFFFF),
]

test "each width boundary changes the byte count" = expectAll [
  expectEqual 1 (bytesLength (encode 127)),
  expectEqual 2 (bytesLength (encode 128)),
  expectEqual 2 (bytesLength (encode 16383)),
  expectEqual 3 (bytesLength (encode 16384)),
  expectEqual 9 (bytesLength (encode 0x7FFFFFFFFFFFFFFF)),
  expectEqual 10 (bytesLength (encode 0x8000000000000000)),
]

-- # Reading

test "bytes after the encoding are left alone" =
  expectEqual (Ok 300) (run uvarint (fromU8Array [|172, 2, 99|]))

test "a sequence of varints reads in order and stops at a refusal" =
  expectEqual
    (Ok [1, 300, 128])
    (run (many uvarint) (fromU8Array [|1, 172, 2, 128, 1, 128|]))

test "uvarint reads from a sub-range, with positions absolute" = expectAll [
  expectEqual (Ok 300) (runWithin 1 3 uvarint (fromU8Array [|9, 172, 2, 9|])),
  expectEqual
    (Err "uvarint: truncated at byte 2")
    (runWithin 1 2 uvarint (fromU8Array [|9, 172, 2, 9|])),
  expectEqual
    (Err "uvarint: non-minimal at byte 2")
    (runWithin 1 3 uvarint (fromU8Array [|9, 129, 0, 9|])),
]

-- # Refusals

test "input that ends on a continuation byte is truncated, at the end" = expectAll
  [
    expectEqual (Err "uvarint: truncated at byte 0") (decodeArray [||]),
    expectEqual (Err "uvarint: truncated at byte 1") (decodeArray [|128|]),
    expectEqual (Err "uvarint: truncated at byte 2") (decodeArray [|255, 255|]),
    expectEqual
      (Err "uvarint: truncated at byte 9")
      (decodeArray [|255, 255, 255, 255, 255, 255, 255, 255, 255|]),
  ]

test "a final zero byte after another byte is non-minimal, at that byte" = expectAll
  [
    expectEqual (Err "uvarint: non-minimal at byte 1") (decodeArray [|129, 0|]),
    expectEqual
      (Err "uvarint: non-minimal at byte 2")
      (decodeArray [|128, 128, 0|]),
    expectEqual (Err "uvarint: non-minimal at byte 1") (decodeArray [|128, 0|]),
    expectEqual
      (Err "uvarint: non-minimal at byte 9")
      (decodeArray (tenBytes 0)),
  ]

test "a lone zero byte is the encoding of zero, not a refusal" =
  expectEqual (Ok 0) (decodeArray [|0|])

test "a tenth byte above one is over-long, at that byte" = expectAll [
  expectEqual (Err "uvarint: over-long at byte 9") (decodeArray (tenBytes 2)),
  expectEqual (Err "uvarint: over-long at byte 9") (decodeArray (tenBytes 127)),
  expectEqual (Err "uvarint: over-long at byte 9") (decodeArray (tenBytes 128)),
  expectEqual
    (Err "uvarint: over-long at byte 9")
    (decodeArray [|255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 1|]),
  expectEqual
    (Err "uvarint: over-long at byte 9")
    (decodeArray [|128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128|]),
  expectEqual (Ok 0xFFFFFFFFFFFFFFFF) (decodeArray (tenBytes 1)),
]

test "a failed uvarint inside orElse leaves the position unmoved" =
  let fallback = deferMap U64.fromU8 anyByte
  expectAll [
    expectEqual
      (Ok 128)
      (run (BP.orElse uvarint fallback) (fromU8Array [|128|])),
    expectEqual
      (Ok 129)
      (run (BP.orElse uvarint fallback) (fromU8Array [|129, 0|])),
    expectEqual
      (Ok 255)
      (run (BP.orElse uvarint fallback) (fromU8Array (tenBytes 2))),
  ]

-- # Fixed widths

test "an unsigned integer in a width below one writes nothing" =
  let buf = new ()
  emitBeUint 0 7 buf
  emitBeUint (-1) 7 buf
  emitLeUint 0 7 buf
  emitLeUint (-1) 7 buf
  expectEqual 0 (bytesLength (buildBytes buf))

-- # Properties

prop "emitUvarint then uvarint returns the value" (v : Int) =
  roundTrip (wide v) == Ok (wide v)

prop "an encoding is one to ten bytes" (v : Int) =
  let n = bytesLength (encode (wide v))
  n >= 1 && n <= 10

prop "an encoding has the continuation bit on every byte but the last" (v : Int) =
  let xs = toList (encodedArray (wide v))
  let continuing = take (length xs - 1) xs
  all (>= 128) continuing && all (< 128) (drop (length xs - 1) xs)

prop "an encoding of more than one byte does not end in a zero byte" (v : Int) =
  let xs = encodedArray (wide v)
  arrayLength xs == 1 || xs[arrayLength xs - 1] /= 0

prop "a small value is its own single byte" (v : Int) =
  let n = floorMod v 128
  encodedArray (U64.truncate n) == [|n|]

prop "every byte string either decodes to a prefix of itself or is refused" (xs : List Int) =
  let bytes = map (b => floorMod b 256) xs
  match run uvarint (fromArrayAssumeByteDomain (arrayFromList bytes))
    Ok v =>
      let minimal = toList (encodedArray v)
      take (length minimal) bytes == minimal
    Err _ => True
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("byte_parser") ((mem "anyByte" false) (mem "many" false) (mem "run" false) (mem "runWithin" false) (mem "uvarint" false))))
(DUse false (UseAlias ("byte_parser") "BP"))
(DUse false (UseGroup ("byte_builder") ((mem "buildBytes" false) (mem "emitBeUint" false) (mem "emitLeUint" false) (mem "emitUvarint" false) (mem "new" false))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "fromArrayAssumeByteDomain" false) (mem "fromU8Array" false) (mem "length" false "bytesLength") (mem "toArray" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false))))
(DUse false (UseGroup ("int") ((mem "floorMod" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DUse false (UseAlias ("u64") "U64"))
(DTypeSig false "encode" (TyFun (TyCon "U64") (TyCon "Bytes")))
(DFunDef false "encode" ((PVar "v")) (EBlock (DoLet false false (PVar "buf") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "emitUvarint") (EVar "v")) (EVar "buf"))) (DoExpr (EApp (EVar "buildBytes") (EVar "buf")))))
(DTypeSig false "encodedArray" (TyFun (TyCon "U64") (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "encodedArray" ((PVar "v")) (EApp (EVar "toArray") (EApp (EVar "encode") (EVar "v"))))
(DTypeSig false "decodeArray" (TyFun (TyApp (TyCon "Array") (TyCon "U8")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "U64"))))
(DFunDef false "decodeArray" ((PVar "xs")) (EApp (EApp (EVar "run") (EVar "uvarint")) (EApp (EVar "fromU8Array") (EVar "xs"))))
(DTypeSig false "roundTrip" (TyFun (TyCon "U64") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "U64"))))
(DFunDef false "roundTrip" ((PVar "v")) (EApp (EApp (EVar "run") (EVar "uvarint")) (EApp (EVar "encode") (EVar "v"))))
(DTypeSig false "tenBytes" (TyFun (TyCon "U8") (TyApp (TyCon "Array") (TyCon "U8"))))
(DFunDef false "tenBytes" ((PVar "last")) (EArrayLit (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (EVar "last")))
(DTypeSig false "wide" (TyFun (TyCon "Int") (TyCon "U64")))
(DFunDef false "wide" ((PVar "v")) (EApp (EApp (EVar "U64.bitXor") (EApp (EVar "U64.truncate") (EVar "v"))) (EApp (EApp (EVar "U64.shiftLeft") (EApp (EVar "U64.truncate") (EVar "v"))) (ELit (LInt 33)))))
(DTest false "the multiformats examples encode to their published bytes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 1)))) (EApp (EVar "encodedArray") (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 127)))) (EApp (EVar "encodedArray") (ELit (LInt 127)))) (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 128)) (ELit (LInt 1)))) (EApp (EVar "encodedArray") (ELit (LInt 128)))) (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 255)) (ELit (LInt 1)))) (EApp (EVar "encodedArray") (ELit (LInt 255)))) (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 172)) (ELit (LInt 2)))) (EApp (EVar "encodedArray") (ELit (LInt 300)))) (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 1)))) (EApp (EVar "encodedArray") (ELit (LInt 16384)))))))
(DTest false "the multiformats examples decode from their published bytes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 1)))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 127)))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 127))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 128)))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 128)) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 255)))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 255)) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 300)))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 172)) (ELit (LInt 2))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 16384)))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 1))))))))
(DTest false "zero is one byte and the largest U64 is ten" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 0)))) (EApp (EVar "encodedArray") (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 1)))) (EApp (EVar "encodedArray") (ELit (LU64 4294967295 4294967295)))) (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 1)))) (EApp (EVar "encodedArray") (ELit (LU64 2147483648 0)))))))
(DTest false "the boundary values round trip" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EVar "roundTrip") (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 127)))) (EApp (EVar "roundTrip") (ELit (LInt 127)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 128)))) (EApp (EVar "roundTrip") (ELit (LInt 128)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 16383)))) (EApp (EVar "roundTrip") (ELit (LInt 16383)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 16384)))) (EApp (EVar "roundTrip") (ELit (LInt 16384)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LU64 2147483648 0)))) (EApp (EVar "roundTrip") (ELit (LU64 2147483648 0)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LU64 4294967295 4294967295)))) (EApp (EVar "roundTrip") (ELit (LU64 4294967295 4294967295)))))))
(DTest false "each width boundary changes the byte count" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "bytesLength") (EApp (EVar "encode") (ELit (LInt 127))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "bytesLength") (EApp (EVar "encode") (ELit (LInt 128))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "bytesLength") (EApp (EVar "encode") (ELit (LInt 16383))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EVar "bytesLength") (EApp (EVar "encode") (ELit (LInt 16384))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 9))) (EApp (EVar "bytesLength") (EApp (EVar "encode") (ELit (LU64 2147483647 4294967295))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 10))) (EApp (EVar "bytesLength") (EApp (EVar "encode") (ELit (LU64 2147483648 0))))))))
(DTest false "bytes after the encoding are left alone" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 300)))) (EApp (EApp (EVar "run") (EVar "uvarint")) (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 172)) (ELit (LInt 2)) (ELit (LInt 99)))))))
(DTest false "a sequence of varints reads in order and stops at a refusal" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LInt 1)) (ELit (LInt 300)) (ELit (LInt 128))))) (EApp (EApp (EVar "run") (EApp (EVar "many") (EVar "uvarint"))) (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 1)) (ELit (LInt 172)) (ELit (LInt 2)) (ELit (LInt 128)) (ELit (LInt 1)) (ELit (LInt 128)))))))
(DTest false "uvarint reads from a sub-range, with positions absolute" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 300)))) (EApp (EApp (EApp (EApp (EVar "runWithin") (ELit (LInt 1))) (ELit (LInt 3))) (EVar "uvarint")) (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 9)) (ELit (LInt 172)) (ELit (LInt 2)) (ELit (LInt 9)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: truncated at byte 2")))) (EApp (EApp (EApp (EApp (EVar "runWithin") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "uvarint")) (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 9)) (ELit (LInt 172)) (ELit (LInt 2)) (ELit (LInt 9)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: non-minimal at byte 2")))) (EApp (EApp (EApp (EApp (EVar "runWithin") (ELit (LInt 1))) (ELit (LInt 3))) (EVar "uvarint")) (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 9)) (ELit (LInt 129)) (ELit (LInt 0)) (ELit (LInt 9)))))))))
(DTest false "input that ends on a continuation byte is truncated, at the end" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: truncated at byte 0")))) (EApp (EVar "decodeArray") (EArrayLit))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: truncated at byte 1")))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 128))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: truncated at byte 2")))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 255)) (ELit (LInt 255))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: truncated at byte 9")))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255))))))))
(DTest false "a final zero byte after another byte is non-minimal, at that byte" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: non-minimal at byte 1")))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 129)) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: non-minimal at byte 2")))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: non-minimal at byte 1")))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 128)) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: non-minimal at byte 9")))) (EApp (EVar "decodeArray") (EApp (EVar "tenBytes") (ELit (LInt 0))))))))
(DTest false "a lone zero byte is the encoding of zero, not a refusal" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 0))))))
(DTest false "a tenth byte above one is over-long, at that byte" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: over-long at byte 9")))) (EApp (EVar "decodeArray") (EApp (EVar "tenBytes") (ELit (LInt 2))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: over-long at byte 9")))) (EApp (EVar "decodeArray") (EApp (EVar "tenBytes") (ELit (LInt 127))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: over-long at byte 9")))) (EApp (EVar "decodeArray") (EApp (EVar "tenBytes") (ELit (LInt 128))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: over-long at byte 9")))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: over-long at byte 9")))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LU64 4294967295 4294967295)))) (EApp (EVar "decodeArray") (EApp (EVar "tenBytes") (ELit (LInt 1))))))))
(DTest false "a failed uvarint inside orElse leaves the position unmoved" (EBlock (DoLet false false (PVar "fallback") (EApp (EApp (EVar "deferMap") (EVar "U64.fromU8")) (EVar "anyByte"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 128)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "BP.orElse") (EVar "uvarint")) (EVar "fallback"))) (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 128)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 129)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "BP.orElse") (EVar "uvarint")) (EVar "fallback"))) (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 129)) (ELit (LInt 0)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 255)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "BP.orElse") (EVar "uvarint")) (EVar "fallback"))) (EApp (EVar "fromU8Array") (EApp (EVar "tenBytes") (ELit (LInt 2)))))))))))
(DTest false "an unsigned integer in a width below one writes nothing" (EBlock (DoLet false false (PVar "buf") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "emitBeUint") (ELit (LInt 0))) (ELit (LInt 7))) (EVar "buf"))) (DoExpr (EApp (EApp (EApp (EVar "emitBeUint") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 7))) (EVar "buf"))) (DoExpr (EApp (EApp (EApp (EVar "emitLeUint") (ELit (LInt 0))) (ELit (LInt 7))) (EVar "buf"))) (DoExpr (EApp (EApp (EApp (EVar "emitLeUint") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 7))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "bytesLength") (EApp (EVar "buildBytes") (EVar "buf")))))))
(DProp false "emitUvarint then uvarint returns the value" ((pp "v" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "roundTrip") (EApp (EVar "wide") (EVar "v"))) (EApp (EVar "Ok") (EApp (EVar "wide") (EVar "v")))))
(DProp false "an encoding is one to ten bytes" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "n") (EApp (EVar "bytesLength") (EApp (EVar "encode") (EApp (EVar "wide") (EVar "v"))))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 1))) (EBinOp "<=" (EVar "n") (ELit (LInt 10)))))))
(DProp false "an encoding has the continuation bit on every byte but the last" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "xs") (EApp (EVar "toList") (EApp (EVar "encodedArray") (EApp (EVar "wide") (EVar "v"))))) (DoLet false false (PVar "continuing") (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EVar "length") (EVar "xs")) (ELit (LInt 1)))) (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (ELit (LInt 128))))) (EVar "continuing")) (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 128))))) (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EVar "length") (EVar "xs")) (ELit (LInt 1)))) (EVar "xs")))))))
(DProp false "an encoding of more than one byte does not end in a zero byte" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "xs") (EApp (EVar "encodedArray") (EApp (EVar "wide") (EVar "v")))) (DoExpr (EBinOp "||" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "xs")) (ELit (LInt 1))) (EBinOp "/=" (EApp (EApp (EVar "$core.index") (EVar "xs")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "xs")) (ELit (LInt 1)))) (ELit (LInt 0)))))))
(DProp false "a small value is its own single byte" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EVar "floorMod") (EVar "v")) (ELit (LInt 128)))) (DoExpr (EBinOp "==" (EApp (EVar "encodedArray") (EApp (EVar "U64.truncate") (EVar "n"))) (EArrayLit (EVar "n"))))))
(DProp false "every byte string either decodes to a prefix of itself or is refused" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "bytes") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EApp (EVar "floorMod") (EVar "b")) (ELit (LInt 256))))) (EVar "xs"))) (DoExpr (EMatch (EApp (EApp (EVar "run") (EVar "uvarint")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EVar "bytes")))) (arm (PCon "Ok" (PVar "v")) () (EBlock (DoLet false false (PVar "minimal") (EApp (EVar "toList") (EApp (EVar "encodedArray") (EVar "v")))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "take") (EApp (EVar "length") (EVar "minimal"))) (EVar "bytes")) (EVar "minimal"))))) (arm (PCon "Err" PWild) () (EVar "True"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("byte_parser") ((mem "anyByte" false) (mem "many" false) (mem "run" false) (mem "runWithin" false) (mem "uvarint" false))))
(DUse false (UseAlias ("byte_parser") "BP"))
(DUse false (UseGroup ("byte_builder") ((mem "buildBytes" false) (mem "emitBeUint" false) (mem "emitLeUint" false) (mem "emitUvarint" false) (mem "new" false))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "fromArrayAssumeByteDomain" false) (mem "fromU8Array" false) (mem "length" false "bytesLength") (mem "toArray" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false))))
(DUse false (UseGroup ("int") ((mem "floorMod" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DUse false (UseAlias ("u64") "U64"))
(DTypeSig false "encode" (TyFun (TyCon "U64") (TyCon "Bytes")))
(DFunDef false "encode" ((PVar "v")) (EBlock (DoLet false false (PVar "buf") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "emitUvarint") (EVar "v")) (EVar "buf"))) (DoExpr (EApp (EVar "buildBytes") (EVar "buf")))))
(DTypeSig false "encodedArray" (TyFun (TyCon "U64") (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "encodedArray" ((PVar "v")) (EApp (EVar "toArray") (EApp (EVar "encode") (EVar "v"))))
(DTypeSig false "decodeArray" (TyFun (TyApp (TyCon "Array") (TyCon "U8")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "U64"))))
(DFunDef false "decodeArray" ((PVar "xs")) (EApp (EApp (EVar "run") (EVar "uvarint")) (EApp (EVar "fromU8Array") (EVar "xs"))))
(DTypeSig false "roundTrip" (TyFun (TyCon "U64") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "U64"))))
(DFunDef false "roundTrip" ((PVar "v")) (EApp (EApp (EVar "run") (EVar "uvarint")) (EApp (EVar "encode") (EVar "v"))))
(DTypeSig false "tenBytes" (TyFun (TyCon "U8") (TyApp (TyCon "Array") (TyCon "U8"))))
(DFunDef false "tenBytes" ((PVar "last")) (EArrayLit (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (EVar "last")))
(DTypeSig false "wide" (TyFun (TyCon "Int") (TyCon "U64")))
(DFunDef false "wide" ((PVar "v")) (EApp (EApp (EVar "U64.bitXor") (EApp (EVar "U64.truncate") (EVar "v"))) (EApp (EApp (EVar "U64.shiftLeft") (EApp (EVar "U64.truncate") (EVar "v"))) (ELit (LInt 33)))))
(DTest false "the multiformats examples encode to their published bytes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 1)))) (EApp (EVar "encodedArray") (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 127)))) (EApp (EVar "encodedArray") (ELit (LInt 127)))) (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 128)) (ELit (LInt 1)))) (EApp (EVar "encodedArray") (ELit (LInt 128)))) (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 255)) (ELit (LInt 1)))) (EApp (EVar "encodedArray") (ELit (LInt 255)))) (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 172)) (ELit (LInt 2)))) (EApp (EVar "encodedArray") (ELit (LInt 300)))) (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 1)))) (EApp (EVar "encodedArray") (ELit (LInt 16384)))))))
(DTest false "the multiformats examples decode from their published bytes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 1)))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 127)))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 127))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 128)))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 128)) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 255)))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 255)) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 300)))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 172)) (ELit (LInt 2))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 16384)))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 1))))))))
(DTest false "zero is one byte and the largest U64 is ten" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 0)))) (EApp (EVar "encodedArray") (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 1)))) (EApp (EVar "encodedArray") (ELit (LU64 4294967295 4294967295)))) (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 1)))) (EApp (EVar "encodedArray") (ELit (LU64 2147483648 0)))))))
(DTest false "the boundary values round trip" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EVar "roundTrip") (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 127)))) (EApp (EVar "roundTrip") (ELit (LInt 127)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 128)))) (EApp (EVar "roundTrip") (ELit (LInt 128)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 16383)))) (EApp (EVar "roundTrip") (ELit (LInt 16383)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 16384)))) (EApp (EVar "roundTrip") (ELit (LInt 16384)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LU64 2147483648 0)))) (EApp (EVar "roundTrip") (ELit (LU64 2147483648 0)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LU64 4294967295 4294967295)))) (EApp (EVar "roundTrip") (ELit (LU64 4294967295 4294967295)))))))
(DTest false "each width boundary changes the byte count" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "bytesLength") (EApp (EVar "encode") (ELit (LInt 127))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "bytesLength") (EApp (EVar "encode") (ELit (LInt 128))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "bytesLength") (EApp (EVar "encode") (ELit (LInt 16383))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EVar "bytesLength") (EApp (EVar "encode") (ELit (LInt 16384))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 9))) (EApp (EVar "bytesLength") (EApp (EVar "encode") (ELit (LU64 2147483647 4294967295))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 10))) (EApp (EVar "bytesLength") (EApp (EVar "encode") (ELit (LU64 2147483648 0))))))))
(DTest false "bytes after the encoding are left alone" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 300)))) (EApp (EApp (EVar "run") (EVar "uvarint")) (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 172)) (ELit (LInt 2)) (ELit (LInt 99)))))))
(DTest false "a sequence of varints reads in order and stops at a refusal" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LInt 1)) (ELit (LInt 300)) (ELit (LInt 128))))) (EApp (EApp (EVar "run") (EApp (EVar "many") (EVar "uvarint"))) (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 1)) (ELit (LInt 172)) (ELit (LInt 2)) (ELit (LInt 128)) (ELit (LInt 1)) (ELit (LInt 128)))))))
(DTest false "uvarint reads from a sub-range, with positions absolute" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 300)))) (EApp (EApp (EApp (EApp (EVar "runWithin") (ELit (LInt 1))) (ELit (LInt 3))) (EVar "uvarint")) (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 9)) (ELit (LInt 172)) (ELit (LInt 2)) (ELit (LInt 9)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: truncated at byte 2")))) (EApp (EApp (EApp (EApp (EVar "runWithin") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "uvarint")) (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 9)) (ELit (LInt 172)) (ELit (LInt 2)) (ELit (LInt 9)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: non-minimal at byte 2")))) (EApp (EApp (EApp (EApp (EVar "runWithin") (ELit (LInt 1))) (ELit (LInt 3))) (EVar "uvarint")) (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 9)) (ELit (LInt 129)) (ELit (LInt 0)) (ELit (LInt 9)))))))))
(DTest false "input that ends on a continuation byte is truncated, at the end" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: truncated at byte 0")))) (EApp (EVar "decodeArray") (EArrayLit))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: truncated at byte 1")))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 128))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: truncated at byte 2")))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 255)) (ELit (LInt 255))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: truncated at byte 9")))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255))))))))
(DTest false "a final zero byte after another byte is non-minimal, at that byte" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: non-minimal at byte 1")))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 129)) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: non-minimal at byte 2")))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: non-minimal at byte 1")))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 128)) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: non-minimal at byte 9")))) (EApp (EVar "decodeArray") (EApp (EVar "tenBytes") (ELit (LInt 0))))))))
(DTest false "a lone zero byte is the encoding of zero, not a refusal" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 0))))))
(DTest false "a tenth byte above one is over-long, at that byte" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: over-long at byte 9")))) (EApp (EVar "decodeArray") (EApp (EVar "tenBytes") (ELit (LInt 2))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: over-long at byte 9")))) (EApp (EVar "decodeArray") (EApp (EVar "tenBytes") (ELit (LInt 127))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: over-long at byte 9")))) (EApp (EVar "decodeArray") (EApp (EVar "tenBytes") (ELit (LInt 128))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: over-long at byte 9")))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "uvarint: over-long at byte 9")))) (EApp (EVar "decodeArray") (EArrayLit (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128)) (ELit (LInt 128))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LU64 4294967295 4294967295)))) (EApp (EVar "decodeArray") (EApp (EVar "tenBytes") (ELit (LInt 1))))))))
(DTest false "a failed uvarint inside orElse leaves the position unmoved" (EBlock (DoLet false false (PVar "fallback") (EApp (EApp (EMethodRef "deferMap") (EVar "U64.fromU8")) (EVar "anyByte"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 128)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "BP.orElse") (EVar "uvarint")) (EVar "fallback"))) (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 128)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 129)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "BP.orElse") (EVar "uvarint")) (EVar "fallback"))) (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 129)) (ELit (LInt 0)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 255)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "BP.orElse") (EVar "uvarint")) (EVar "fallback"))) (EApp (EVar "fromU8Array") (EApp (EVar "tenBytes") (ELit (LInt 2)))))))))))
(DTest false "an unsigned integer in a width below one writes nothing" (EBlock (DoLet false false (PVar "buf") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "emitBeUint") (ELit (LInt 0))) (ELit (LInt 7))) (EVar "buf"))) (DoExpr (EApp (EApp (EApp (EVar "emitBeUint") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 7))) (EVar "buf"))) (DoExpr (EApp (EApp (EApp (EVar "emitLeUint") (ELit (LInt 0))) (ELit (LInt 7))) (EVar "buf"))) (DoExpr (EApp (EApp (EApp (EVar "emitLeUint") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 7))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "bytesLength") (EApp (EVar "buildBytes") (EVar "buf")))))))
(DProp false "emitUvarint then uvarint returns the value" ((pp "v" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "roundTrip") (EApp (EVar "wide") (EVar "v"))) (EApp (EVar "Ok") (EApp (EVar "wide") (EVar "v")))))
(DProp false "an encoding is one to ten bytes" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "n") (EApp (EVar "bytesLength") (EApp (EVar "encode") (EApp (EVar "wide") (EVar "v"))))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 1))) (EBinOp "<=" (EVar "n") (ELit (LInt 10)))))))
(DProp false "an encoding has the continuation bit on every byte but the last" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "xs") (EApp (EMethodRef "toList") (EApp (EVar "encodedArray") (EApp (EVar "wide") (EVar "v"))))) (DoLet false false (PVar "continuing") (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EMethodRef "length") (EVar "xs")) (ELit (LInt 1)))) (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (ELit (LInt 128))))) (EVar "continuing")) (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 128))))) (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EMethodRef "length") (EVar "xs")) (ELit (LInt 1)))) (EVar "xs")))))))
(DProp false "an encoding of more than one byte does not end in a zero byte" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "xs") (EApp (EVar "encodedArray") (EApp (EVar "wide") (EVar "v")))) (DoExpr (EBinOp "||" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "xs")) (ELit (LInt 1))) (EBinOp "/=" (EApp (EApp (EVar "$core.index") (EVar "xs")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "xs")) (ELit (LInt 1)))) (ELit (LInt 0)))))))
(DProp false "a small value is its own single byte" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EVar "floorMod") (EVar "v")) (ELit (LInt 128)))) (DoExpr (EBinOp "==" (EApp (EVar "encodedArray") (EApp (EVar "U64.truncate") (EVar "n"))) (EArrayLit (EVar "n"))))))
(DProp false "every byte string either decodes to a prefix of itself or is refused" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "bytes") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EApp (EVar "floorMod") (EVar "b")) (ELit (LInt 256))))) (EVar "xs"))) (DoExpr (EMatch (EApp (EApp (EVar "run") (EVar "uvarint")) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EVar "bytes")))) (arm (PCon "Ok" (PVar "v")) () (EBlock (DoLet false false (PVar "minimal") (EApp (EMethodRef "toList") (EApp (EVar "encodedArray") (EVar "v")))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "take") (EApp (EMethodRef "length") (EVar "minimal"))) (EVar "bytes")) (EVar "minimal"))))) (arm (PCon "Err" PWild) () (EVar "True"))))))
