# META
source_lines=82
stages=DESUGAR,MARK
# SOURCE
import percent as P
import percent.{PercentError(..)}
import bytes as B
import string.{repeat}
import test.{expectAll, expectEqual}

test "encoding follows the URI component unreserved set" = expectAll [
  expectEqual
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    (P.encodeString
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"),
  expectEqual "%20%2B%2F%3F%23%25%3D%26%3A%40" (P.encodeString " +/?#%=&:@"),
  expectEqual "%C3%A9%F0%9F%90%9F" (P.encodeString "é🐟"),
  expectEqual "" (P.encodeString ""),
]

test "decoding recognizes either hex case and leaves plus literal" = expectAll [
  expectEqual (Ok "a+b /é🐟") (P.decodeString "a+b%20%2f%C3%a9%f0%9f%90%9f"),
  expectEqual (Ok "%2F") (P.decodeString "%252F"),
  expectEqual (Ok "é+🐟") (P.decodeString "é+🐟"),
  expectEqual (Ok "") (P.decodeString ""),
]

test "decoding reports the byte offset of a malformed escape" = expectAll [
  expectEqual (Err (MalformedEscape 0)) (P.decode "%"),
  expectEqual (Err (MalformedEscape 0)) (P.decode "%A"),
  expectEqual (Err (MalformedEscape 0)) (P.decode "%GG"),
  expectEqual (Err (MalformedEscape 1)) (P.decode "x%0z"),
  expectEqual (Err (MalformedEscape 2)) (P.decode "é%xx"),
  expectEqual (Err (MalformedEscape 3)) (P.decode "%25%"),
]

test "text decoding rejects malformed UTF-8 while byte decoding preserves it" = expectAll
  [
    expectEqual
      (Ok (B.fromArrayAssumeByteDomain [|0, 128, 255|]))
      (P.decode "%00%80%FF"),
    expectEqual (Err InvalidUtf8) (P.decodeString "%80"),
    expectEqual (Err InvalidUtf8) (P.decodeString "%C0%80"),
    expectEqual (Err InvalidUtf8) (P.decodeString "%ED%A0%80"),
    expectEqual (Err InvalidUtf8) (P.decodeString "%F4%90%80%80"),
    expectEqual (Err InvalidUtf8) (P.decodeString "%E2%82"),
    expectEqual (Ok "\0") (P.decodeString "%00"),
  ]

test "all byte values survive encoding and decoding" =
  let input = B.fromArrayAssumeByteDomain (arrayFromList [0..=255])
  expectEqual (Ok input) (P.decode (P.encode input))

test "byte-range decoding clamps bounds and retains original offsets" =
  let input =
    B.fromArrayAssumeByteDomain [|120, 37, 52, 49, 255, 37, 52, 49, 121|]
  expectAll [
    expectEqual
      (Ok (B.fromArrayAssumeByteDomain [|65, 255|]))
      (P.decodeBytesWithin 1 5 input),
    expectEqual (Err (MalformedEscape 5)) (P.decodeBytesWithin 1 7 input),
    expectEqual
      (Ok (B.fromArrayAssumeByteDomain [|120, 65, 255, 65, 121|]))
      (P.decodeBytesWithin (-10) 100 input),
    expectEqual
      (Ok (B.fromArrayAssumeByteDomain [||]))
      (P.decodeBytesWithin 7 4 input),
  ]

test "long encoded and unescaped inputs survive traversal" =
  let input = repeat 30000 "A+é"
  let encoded = repeat 30000 "A%2B%C3%A9"
  let plain = repeat 30000 "a"
  expectAll [
    expectEqual encoded (P.encodeString input),
    expectEqual (Ok input) (P.decodeString encoded),
    expectEqual (Ok plain) (P.decodeString plain),
  ]

prop "UTF-8 text survives component encoding" (value : String) =
  P.decodeString (P.encodeString value) == Ok value

prop "arbitrary byte values survive component encoding" (values : List Int) =
  let input =
    B.fromArrayAssumeByteDomain (arrayFromList (map (n => bitAnd n 255) values))
  P.decode (P.encode input) == Ok input
# DESUGAR
(DUse false (UseAlias ("percent") "P"))
(DUse false (UseGroup ("percent") ((mem "PercentError" true))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("string") ((mem "repeat" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTest false "encoding follows the URI component unreserved set" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"))) (EApp (EVar "P.encodeString") (ELit (LString "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "%20%2B%2F%3F%23%25%3D%26%3A%40"))) (EApp (EVar "P.encodeString") (ELit (LString " +/?#%=&:@")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "%C3%A9%F0%9F%90%9F"))) (EApp (EVar "P.encodeString") (ELit (LString "é🐟")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "P.encodeString") (ELit (LString "")))))))
(DTest false "decoding recognizes either hex case and leaves plus literal" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "a+b /é🐟")))) (EApp (EVar "P.decodeString") (ELit (LString "a+b%20%2f%C3%a9%f0%9f%90%9f")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "%2F")))) (EApp (EVar "P.decodeString") (ELit (LString "%252F")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "é+🐟")))) (EApp (EVar "P.decodeString") (ELit (LString "é+🐟")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "")))) (EApp (EVar "P.decodeString") (ELit (LString "")))))))
(DTest false "decoding reports the byte offset of a malformed escape" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EVar "MalformedEscape") (ELit (LInt 0))))) (EApp (EVar "P.decode") (ELit (LString "%")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EVar "MalformedEscape") (ELit (LInt 0))))) (EApp (EVar "P.decode") (ELit (LString "%A")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EVar "MalformedEscape") (ELit (LInt 0))))) (EApp (EVar "P.decode") (ELit (LString "%GG")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EVar "MalformedEscape") (ELit (LInt 1))))) (EApp (EVar "P.decode") (ELit (LString "x%0z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EVar "MalformedEscape") (ELit (LInt 2))))) (EApp (EVar "P.decode") (ELit (LString "é%xx")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EVar "MalformedEscape") (ELit (LInt 3))))) (EApp (EVar "P.decode") (ELit (LString "%25%")))))))
(DTest false "text decoding rejects malformed UTF-8 while byte decoding preserves it" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 0)) (ELit (LInt 128)) (ELit (LInt 255)))))) (EApp (EVar "P.decode") (ELit (LString "%00%80%FF")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "InvalidUtf8"))) (EApp (EVar "P.decodeString") (ELit (LString "%80")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "InvalidUtf8"))) (EApp (EVar "P.decodeString") (ELit (LString "%C0%80")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "InvalidUtf8"))) (EApp (EVar "P.decodeString") (ELit (LString "%ED%A0%80")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "InvalidUtf8"))) (EApp (EVar "P.decodeString") (ELit (LString "%F4%90%80%80")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "InvalidUtf8"))) (EApp (EVar "P.decodeString") (ELit (LString "%E2%82")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "\0")))) (EApp (EVar "P.decodeString") (ELit (LString "%00")))))))
(DTest false "all byte values survive encoding and decoding" (EBlock (DoLet false false (PVar "input") (EApp (EVar "B.fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (ERangeList (ELit (LInt 0)) (ELit (LInt 255)) true)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "input"))) (EApp (EVar "P.decode") (EApp (EVar "P.encode") (EVar "input")))))))
(DTest false "byte-range decoding clamps bounds and retains original offsets" (EBlock (DoLet false false (PVar "input") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 120)) (ELit (LInt 37)) (ELit (LInt 52)) (ELit (LInt 49)) (ELit (LInt 255)) (ELit (LInt 37)) (ELit (LInt 52)) (ELit (LInt 49)) (ELit (LInt 121))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 65)) (ELit (LInt 255)))))) (EApp (EApp (EApp (EVar "P.decodeBytesWithin") (ELit (LInt 1))) (ELit (LInt 5))) (EVar "input"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EVar "MalformedEscape") (ELit (LInt 5))))) (EApp (EApp (EApp (EVar "P.decodeBytesWithin") (ELit (LInt 1))) (ELit (LInt 7))) (EVar "input"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 120)) (ELit (LInt 65)) (ELit (LInt 255)) (ELit (LInt 65)) (ELit (LInt 121)))))) (EApp (EApp (EApp (EVar "P.decodeBytesWithin") (EUnOp "-" (ELit (LInt 10)))) (ELit (LInt 100))) (EVar "input"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit)))) (EApp (EApp (EApp (EVar "P.decodeBytesWithin") (ELit (LInt 7))) (ELit (LInt 4))) (EVar "input"))))))))
(DTest false "long encoded and unescaped inputs survive traversal" (EBlock (DoLet false false (PVar "input") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "A+é")))) (DoLet false false (PVar "encoded") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "A%2B%C3%A9")))) (DoLet false false (PVar "plain") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "a")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "encoded")) (EApp (EVar "P.encodeString") (EVar "input"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "input"))) (EApp (EVar "P.decodeString") (EVar "encoded"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "plain"))) (EApp (EVar "P.decodeString") (EVar "plain"))))))))
(DProp false "UTF-8 text survives component encoding" ((pp "value" (TyCon "String"))) (EBinOp "==" (EApp (EVar "P.decodeString") (EApp (EVar "P.encodeString") (EVar "value"))) (EApp (EVar "Ok") (EVar "value"))))
(DProp false "arbitrary byte values survive component encoding" ((pp "values" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "input") (EApp (EVar "B.fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "bitAnd") (EVar "n")) (ELit (LInt 255))))) (EVar "values"))))) (DoExpr (EBinOp "==" (EApp (EVar "P.decode") (EApp (EVar "P.encode") (EVar "input"))) (EApp (EVar "Ok") (EVar "input"))))))
# MARK
(DUse false (UseAlias ("percent") "P"))
(DUse false (UseGroup ("percent") ((mem "PercentError" true))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("string") ((mem "repeat" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTest false "encoding follows the URI component unreserved set" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"))) (EApp (EVar "P.encodeString") (ELit (LString "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "%20%2B%2F%3F%23%25%3D%26%3A%40"))) (EApp (EVar "P.encodeString") (ELit (LString " +/?#%=&:@")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "%C3%A9%F0%9F%90%9F"))) (EApp (EVar "P.encodeString") (ELit (LString "é🐟")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "P.encodeString") (ELit (LString "")))))))
(DTest false "decoding recognizes either hex case and leaves plus literal" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "a+b /é🐟")))) (EApp (EVar "P.decodeString") (ELit (LString "a+b%20%2f%C3%a9%f0%9f%90%9f")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "%2F")))) (EApp (EVar "P.decodeString") (ELit (LString "%252F")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "é+🐟")))) (EApp (EVar "P.decodeString") (ELit (LString "é+🐟")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "")))) (EApp (EVar "P.decodeString") (ELit (LString "")))))))
(DTest false "decoding reports the byte offset of a malformed escape" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EVar "MalformedEscape") (ELit (LInt 0))))) (EApp (EVar "P.decode") (ELit (LString "%")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EVar "MalformedEscape") (ELit (LInt 0))))) (EApp (EVar "P.decode") (ELit (LString "%A")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EVar "MalformedEscape") (ELit (LInt 0))))) (EApp (EVar "P.decode") (ELit (LString "%GG")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EVar "MalformedEscape") (ELit (LInt 1))))) (EApp (EVar "P.decode") (ELit (LString "x%0z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EVar "MalformedEscape") (ELit (LInt 2))))) (EApp (EVar "P.decode") (ELit (LString "é%xx")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EVar "MalformedEscape") (ELit (LInt 3))))) (EApp (EVar "P.decode") (ELit (LString "%25%")))))))
(DTest false "text decoding rejects malformed UTF-8 while byte decoding preserves it" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 0)) (ELit (LInt 128)) (ELit (LInt 255)))))) (EApp (EVar "P.decode") (ELit (LString "%00%80%FF")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "InvalidUtf8"))) (EApp (EVar "P.decodeString") (ELit (LString "%80")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "InvalidUtf8"))) (EApp (EVar "P.decodeString") (ELit (LString "%C0%80")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "InvalidUtf8"))) (EApp (EVar "P.decodeString") (ELit (LString "%ED%A0%80")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "InvalidUtf8"))) (EApp (EVar "P.decodeString") (ELit (LString "%F4%90%80%80")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "InvalidUtf8"))) (EApp (EVar "P.decodeString") (ELit (LString "%E2%82")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "\0")))) (EApp (EVar "P.decodeString") (ELit (LString "%00")))))))
(DTest false "all byte values survive encoding and decoding" (EBlock (DoLet false false (PVar "input") (EApp (EVar "B.fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (ERangeList (ELit (LInt 0)) (ELit (LInt 255)) true)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "input"))) (EApp (EVar "P.decode") (EApp (EVar "P.encode") (EVar "input")))))))
(DTest false "byte-range decoding clamps bounds and retains original offsets" (EBlock (DoLet false false (PVar "input") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 120)) (ELit (LInt 37)) (ELit (LInt 52)) (ELit (LInt 49)) (ELit (LInt 255)) (ELit (LInt 37)) (ELit (LInt 52)) (ELit (LInt 49)) (ELit (LInt 121))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 65)) (ELit (LInt 255)))))) (EApp (EApp (EApp (EVar "P.decodeBytesWithin") (ELit (LInt 1))) (ELit (LInt 5))) (EVar "input"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EVar "MalformedEscape") (ELit (LInt 5))))) (EApp (EApp (EApp (EVar "P.decodeBytesWithin") (ELit (LInt 1))) (ELit (LInt 7))) (EVar "input"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 120)) (ELit (LInt 65)) (ELit (LInt 255)) (ELit (LInt 65)) (ELit (LInt 121)))))) (EApp (EApp (EApp (EVar "P.decodeBytesWithin") (EUnOp "-" (ELit (LInt 10)))) (ELit (LInt 100))) (EVar "input"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit)))) (EApp (EApp (EApp (EVar "P.decodeBytesWithin") (ELit (LInt 7))) (ELit (LInt 4))) (EVar "input"))))))))
(DTest false "long encoded and unescaped inputs survive traversal" (EBlock (DoLet false false (PVar "input") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "A+é")))) (DoLet false false (PVar "encoded") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "A%2B%C3%A9")))) (DoLet false false (PVar "plain") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "a")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "encoded")) (EApp (EVar "P.encodeString") (EVar "input"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "input"))) (EApp (EVar "P.decodeString") (EVar "encoded"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "plain"))) (EApp (EVar "P.decodeString") (EVar "plain"))))))))
(DProp false "UTF-8 text survives component encoding" ((pp "value" (TyCon "String"))) (EBinOp "==" (EApp (EVar "P.decodeString") (EApp (EVar "P.encodeString") (EVar "value"))) (EApp (EVar "Ok") (EVar "value"))))
(DProp false "arbitrary byte values survive component encoding" ((pp "values" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "input") (EApp (EVar "B.fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EVar "bitAnd") (EVar "n")) (ELit (LInt 255))))) (EVar "values"))))) (DoExpr (EBinOp "==" (EApp (EVar "P.decode") (EApp (EVar "P.encode") (EVar "input"))) (EApp (EVar "Ok") (EVar "input"))))))
