# META
source_lines=287
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/bytes.mdk`'s UTF-8 decoding, and for `string.fromUtf8`,
-- which is the same runtime conversion.
--
-- A `String` is well-formed UTF-8 whichever route built it: the runtime reads
-- bytes that are not UTF-8 with one U+FFFD per maximal ill-formed subpart.
-- The reference reading below is written out here, apart from the runtime, so
-- the grid and the property compare two independent implementations of that
-- rule.

import bytes as B
import bytes.{
  decodeUtf8, decodeUtf8Lossy, elemIndexWithin, encodeUtf8,
  equalsIgnoreCaseAscii, fromArrayAssumeByteDomain
}
import list.{intersperse, replicate}
import int.{floorMod}
import string.{fromUtf8, indexOf, join, lastIndexOf, repeat, split, toChars}
import test.{expectAll, expectEqual, expectFalse, expectTrue}

-- # The reference reading

-- The low eight bits of an element, as `fromUtf8` reads it.
refByte : Array Int -> Int -> Int
refByte raw i = floorMod raw[i] 256

refCont : Array Int -> Int -> Bool
refCont raw i =
  let b = refByte raw i
  b >= 0x80 && b <= 0xbf

-- The width (1 to 4) of the well-formed sequence at `i`, or the negated width
-- of its maximal ill-formed subpart: the bytes accepted before it failed, or
-- one when it failed on its lead.
refStep : Array Int -> Int -> Int -> Int
refStep raw i n =
  let b0 = refByte raw i
  if b0 <= 0x7f then
    1
  else if b0 >= 0xc2 && b0 <= 0xdf then
    if i + 1 < n && refCont raw (i + 1) then 2 else -1
  else if b0 >= 0xe0 && b0 <= 0xf4 then
    refStepLong raw i n b0
  else
    -1

refStepLong : Array Int -> Int -> Int -> Int -> Int
refStepLong raw i n b0 =
  let lo = if b0 == 0xe0 then 0xa0 else if b0 == 0xf0 then 0x90 else 0x80
  let hi = if b0 == 0xed then 0x9f else if b0 == 0xf4 then 0x8f else 0xbf
  let width = if b0 >= 0xf0 then 4 else 3
  if i + 1 >= n || refByte raw (i + 1) < lo || refByte raw (i + 1) > hi then
    -1
  else if i + 2 >= n || not (refCont raw (i + 2)) then
    -2
  else if width == 3 then
    3
  else if i + 3 >= n || not (refCont raw (i + 3)) then
    -3
  else
    4

-- The codepoint of the well-formed `width`-byte sequence at `i`.
refCodepoint : Array Int -> Int -> Int -> Int
refCodepoint raw i width =
  let b0 = refByte raw i
  let lead =
    if width == 1 then
      b0
    else if width == 2 then
      b0 % 32
    else if width == 3 then
      b0 % 16
    else
      b0 % 8
  refFold raw (i + 1) (i + width) lead

refFold : Array Int -> Int -> Int -> Int -> Int
refFold raw i0 end acc0 = go i0 acc0
  where
    go i acc =
      if i >= end then acc else go (i + 1) (acc * 64 + refByte raw i % 64)

refChar : Int -> Char
refChar cp = optionOr '\u{fffd}' (charFromCode cp)

-- The characters `raw` reads as.
refChars : Array Int -> List Char
refChars raw = refCharsFrom raw 0 (arrayLength raw)

refCharsFrom : Array Int -> Int -> Int -> List Char
refCharsFrom raw i0 n = go i0
  where
    go i =
      if i >= n then
        []
      else
        let step = refStep raw i n
        if step > 0 then
          refChar (refCodepoint raw i step) :: go (i + step)
        else
          '\u{fffd}' :: go (i - step)

-- Both runtime conversions of `raw` agree with the reference reading.
lossyAgrees : Array Int -> Bool
lossyAgrees raw =
  let want = arrayFromList (refChars raw)
  toChars (fromUtf8 raw) == want
    && toChars (decodeUtf8Lossy (fromArrayAssumeByteDomain raw)) == want

-- # The grid

-- Second bytes either side of every lead's bound, and ASCII / lead / 0xFF.
lossyEdgeBytes : List Int
lossyEdgeBytes =
  [0x00, 0x41, 0x7f, 0x80, 0x8f, 0x90, 0x9f, 0xa0, 0xbf, 0xc0, 0xff]

-- Every non-ASCII first byte against `lossyEdgeBytes`, then every three- and
-- four-byte lead class against them with a good, bad or missing tail.
lossyGrid : List (Array Int)
lossyGrid =
  flatMap (b0 => flatMap (b1 => [[|b0, b1|]]) lossyEdgeBytes) [0x80..=0xff]
    ++ flatMap
      (b0 =>
        flatMap
          (b1 =>
            flatMap (b2 => lossyTails [b0, b1, b2]) [0x41, 0x80, 0xbf, 0xc0])
          lossyEdgeBytes)
      [0xe0, 0xe1, 0xed, 0xef, 0xf0, 0xf1, 0xf4, 0xf5]

lossyTails : List Int -> List (Array Int)
lossyTails front = [
  arrayFromList front,
  arrayFromList (front ++ [0x41]),
  arrayFromList (front ++ [0x80]),
]

test "fromUtf8 and decodeUtf8Lossy read every lead against edge bytes as the reference does" =
  expectEqual [] (filter (raw => not (lossyAgrees raw)) lossyGrid)

prop "fromUtf8 and decodeUtf8Lossy agree with the reference reading" (raw : Array Int) =
  lossyAgrees raw

-- # Fixed cases

test "strict UTF-8 decoding carries whole scalars across scan boundaries" =
  let text = repeat 30001 "x🐟"
  let input = encodeUtf8 text
  let truncated = fromArrayAssumeByteDomain [|0xf0, 0x9f, 0x90|]
  expectAll [
    expectEqual (Some text) (decodeUtf8 input),
    expectEqual None (decodeUtf8 (input ++ truncated)),
  ]

test "bounded byte search returns the first offset in a long window" =
  let raw = encodeUtf8 (repeat 50000 "x" ++ "%%")
  expectAll [
    expectEqual None (elemIndexWithin 0 50000 37 raw),
    expectEqual (Some 50000) (elemIndexWithin 1 50002 37 raw),
  ]

-- 4000 stray continuation bytes are 4000 maximal subparts; `toChars` sizes
-- its result from the count the string caches, so the two must agree.
test "fromUtf8 of stray continuation bytes gives one U+FFFD each" =
  expectEqual
    (arrayMake 4000 '\u{fffd}')
    (toChars (fromUtf8 (arrayMake 4000 0x80)))

test "an overlong encoding is U+FFFD, never the ASCII it spells" =
  expectEqual [|'\u{fffd}', '\u{fffd}'|] (toChars (fromUtf8 [|0xc0, 0xae|]))

-- A 0xFF lead is one ill-formed byte, so the comma after it survives:
-- 64 of them alternating with commas split into 65 parts, 64 U+FFFD and the
-- empty part after the last comma.
test "split sees U+FFFD, not a 0xFF lead swallowing the comma after it" =
  let raw = arrayMakeWith 128 (i => if isEven i then 255 else 44)
  expectEqual (replicate 64 "\u{fffd}" ++ [""]) (split "," (fromUtf8 raw))

-- # Case-insensitive ASCII comparison

test "equalsIgnoreCaseAscii ignores the case of ASCII letters" = expectAll [
  expectTrue
    (equalsIgnoreCaseAscii
      (encodeUtf8 "Content-Length")
      (encodeUtf8 "content-length")),
  expectTrue (equalsIgnoreCaseAscii (encodeUtf8 "aBc-1") (encodeUtf8 "AbC-1")),
  expectTrue (equalsIgnoreCaseAscii (encodeUtf8 "") (encodeUtf8 "")),
]

test "equalsIgnoreCaseAscii is False for different lengths and letters" = expectAll
  [
    expectFalse (equalsIgnoreCaseAscii (encodeUtf8 "a") (encodeUtf8 "ab")),
    expectFalse (equalsIgnoreCaseAscii (encodeUtf8 "") (encodeUtf8 "a")),
    expectFalse (equalsIgnoreCaseAscii (encodeUtf8 "abc") (encodeUtf8 "abd")),
  ]

test "equalsIgnoreCaseAscii folds only the letters, not the bytes beside them" = expectAll
  [
    expectFalse (equalsIgnoreCaseAscii (encodeUtf8 "@") (encodeUtf8 "`")),
    expectFalse (equalsIgnoreCaseAscii (encodeUtf8 "[") (encodeUtf8 "{")),
  ]

test "equalsIgnoreCaseAscii gives a byte of 0x80 or above only itself" = expectAll
  [
    expectFalse (equalsIgnoreCaseAscii (encodeUtf8 "É") (encodeUtf8 "é")),
    expectTrue (equalsIgnoreCaseAscii (encodeUtf8 "aÉ") (encodeUtf8 "AÉ")),
    expectFalse
      (equalsIgnoreCaseAscii
        (fromArrayAssumeByteDomain [|0x61, 0xc3, 0x89|])
        (fromArrayAssumeByteDomain [|0x41, 0xc3, 0xa9|])),
    expectFalse
      (equalsIgnoreCaseAscii
        (fromArrayAssumeByteDomain [|0xff|])
        (fromArrayAssumeByteDomain [|0x7f|])),
  ]

-- # split

newline : B.Bytes
newline = encodeUtf8 "\n"

test "split cuts at each separator and keeps the empty pieces" = expectAll [
  expectEqual
    [encodeUtf8 "one", encodeUtf8 "two", encodeUtf8 ""]
    (B.split newline (encodeUtf8 "one\ntwo\n")),
  expectEqual
    [encodeUtf8 "", encodeUtf8 "", encodeUtf8 "x"]
    (B.split newline (encodeUtf8 "\n\nx")),
  expectEqual [encodeUtf8 ""] (B.split newline (encodeUtf8 "")),
  expectEqual [encodeUtf8 "a\nb"] (B.split (encodeUtf8 "") (encodeUtf8 "a\nb")),
  expectEqual
    [encodeUtf8 "a", encodeUtf8 "b--"]
    (B.split (encodeUtf8 "---") (encodeUtf8 "a---b--")),
]

test "split leaves bytes that are not UTF-8 as they are" =
  expectEqual
    [fromArrayAssumeByteDomain [|255, 254|], fromArrayAssumeByteDomain [|128|]]
    (B.split newline (fromArrayAssumeByteDomain [|255, 254, 10, 128|]))

prop "joining the pieces with the separator gives the byte string back" (parts : List String) =
  let text = encodeUtf8 (join "\n" parts)
  B.concat (intersperse newline (B.split newline text)) == text

-- # Searches whose candidates nearly match

-- Whether each search of `text` for `needle` finds what the search of the same
-- ASCII text as a `String` finds.
searchesAgree : String -> String -> Bool
searchesAgree needle text =
  let n = encodeUtf8 needle
  let t = encodeUtf8 text
  B.indexOf n t == indexOf needle text
    && B.lastIndexOf n t == lastIndexOf needle text
    && map B.decodeUtf8Lossy (B.split n t) == split needle text

-- A word of the letters `a` and `b`, one for each number.
abWord : List Int -> String
abWord ns = join "" (map (k => if floorMod k 5 == 0 then "b" else "a") ns)

prop "a search over two letters agrees with the text search" (needle : List Int) (text : List Int) (k : Int) =
  let word = repeat (1 + floorMod k 8) (abWord needle)
  isEmpty needle
    || searchesAgree word (abWord text ++ repeat 9 word ++ abWord text)

test "a needle that almost matches everywhere is found or refused" = expectAll [
  expectTrue (searchesAgree (repeat 40 "a" ++ "b") (repeat 400 "a")),
  expectTrue (searchesAgree ("b" ++ repeat 40 "a") (repeat 400 "a")),
  expectTrue
    (searchesAgree (repeat 40 "a" ++ "b") "\{repeat 400 "a"}b\{repeat 90 "a"}"),
  expectTrue
    (searchesAgree ("b" ++ repeat 40 "a") "\{repeat 90 "a"}b\{repeat 400 "a"}"),
  expectTrue (searchesAgree (repeat 9 "ab" ++ "c") (repeat 99 "ab" ++ "c")),
  expectEqual
    (Some 60)
    (B.indexOfWithin
      0
      81
      (encodeUtf8 (repeat 20 "a" ++ "b"))
      (encodeUtf8 (repeat 80 "a" ++ "b"))),
  expectEqual
    None
    (B.indexOfWithin
      0
      80
      (encodeUtf8 (repeat 20 "a" ++ "b"))
      (encodeUtf8 (repeat 80 "a" ++ "b"))),
]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "decodeUtf8" false) (mem "decodeUtf8Lossy" false) (mem "elemIndexWithin" false) (mem "encodeUtf8" false) (mem "equalsIgnoreCaseAscii" false) (mem "fromArrayAssumeByteDomain" false))))
(DUse false (UseGroup ("list") ((mem "intersperse" false) (mem "replicate" false))))
(DUse false (UseGroup ("int") ((mem "floorMod" false))))
(DUse false (UseGroup ("string") ((mem "fromUtf8" false) (mem "indexOf" false) (mem "join" false) (mem "lastIndexOf" false) (mem "repeat" false) (mem "split" false) (mem "toChars" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false))))
(DTypeSig false "refByte" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "refByte" ((PVar "raw") (PVar "i")) (EApp (EApp (EVar "floorMod") (EApp (EApp (EVar "$core.index") (EVar "raw")) (EVar "i"))) (ELit (LInt 256))))
(DTypeSig false "refCont" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "refCont" ((PVar "raw") (PVar "i")) (EBlock (DoLet false false (PVar "b") (EApp (EApp (EVar "refByte") (EVar "raw")) (EVar "i"))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "b") (ELit (LInt 128))) (EBinOp "<=" (EVar "b") (ELit (LInt 191)))))))
(DTypeSig false "refStep" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "refStep" ((PVar "raw") (PVar "i") (PVar "n")) (EBlock (DoLet false false (PVar "b0") (EApp (EApp (EVar "refByte") (EVar "raw")) (EVar "i"))) (DoExpr (EIf (EBinOp "<=" (EVar "b0") (ELit (LInt 127))) (ELit (LInt 1)) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "b0") (ELit (LInt 194))) (EBinOp "<=" (EVar "b0") (ELit (LInt 223)))) (EIf (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n")) (EApp (EApp (EVar "refCont") (EVar "raw")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (ELit (LInt 2)) (EUnOp "-" (ELit (LInt 1)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "b0") (ELit (LInt 224))) (EBinOp "<=" (EVar "b0") (ELit (LInt 244)))) (EApp (EApp (EApp (EApp (EVar "refStepLong") (EVar "raw")) (EVar "i")) (EVar "n")) (EVar "b0")) (EUnOp "-" (ELit (LInt 1)))))))))
(DTypeSig false "refStepLong" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "refStepLong" ((PVar "raw") (PVar "i") (PVar "n") (PVar "b0")) (EBlock (DoLet false false (PVar "lo") (EIf (EBinOp "==" (EVar "b0") (ELit (LInt 224))) (ELit (LInt 160)) (EIf (EBinOp "==" (EVar "b0") (ELit (LInt 240))) (ELit (LInt 144)) (ELit (LInt 128))))) (DoLet false false (PVar "hi") (EIf (EBinOp "==" (EVar "b0") (ELit (LInt 237))) (ELit (LInt 159)) (EIf (EBinOp "==" (EVar "b0") (ELit (LInt 244))) (ELit (LInt 143)) (ELit (LInt 191))))) (DoLet false false (PVar "width") (EIf (EBinOp ">=" (EVar "b0") (ELit (LInt 240))) (ELit (LInt 4)) (ELit (LInt 3)))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n")) (EBinOp "<" (EApp (EApp (EVar "refByte") (EVar "raw")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "lo"))) (EBinOp ">" (EApp (EApp (EVar "refByte") (EVar "raw")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "hi"))) (EUnOp "-" (ELit (LInt 1))) (EIf (EBinOp "||" (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 2))) (EVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "refCont") (EVar "raw")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))))) (EUnOp "-" (ELit (LInt 2))) (EIf (EBinOp "==" (EVar "width") (ELit (LInt 3))) (ELit (LInt 3)) (EIf (EBinOp "||" (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 3))) (EVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "refCont") (EVar "raw")) (EBinOp "+" (EVar "i") (ELit (LInt 3)))))) (EUnOp "-" (ELit (LInt 3))) (ELit (LInt 4)))))))))
(DTypeSig false "refCodepoint" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "refCodepoint" ((PVar "raw") (PVar "i") (PVar "width")) (EBlock (DoLet false false (PVar "b0") (EApp (EApp (EVar "refByte") (EVar "raw")) (EVar "i"))) (DoLet false false (PVar "lead") (EIf (EBinOp "==" (EVar "width") (ELit (LInt 1))) (EVar "b0") (EIf (EBinOp "==" (EVar "width") (ELit (LInt 2))) (EBinOp "%" (EVar "b0") (ELit (LInt 32))) (EIf (EBinOp "==" (EVar "width") (ELit (LInt 3))) (EBinOp "%" (EVar "b0") (ELit (LInt 16))) (EBinOp "%" (EVar "b0") (ELit (LInt 8))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refFold") (EVar "raw")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "i") (EVar "width"))) (EVar "lead")))))
(DTypeSig false "refFold" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "refFold" ((PVar "raw") (PVar "i0") (PVar "end") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "end")) (EVar "acc") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 64))) (EBinOp "%" (EApp (EApp (EVar "refByte") (EVar "raw")) (EVar "i")) (ELit (LInt 64))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "refChar" (TyFun (TyCon "Int") (TyCon "Char")))
(DFunDef false "refChar" ((PVar "cp")) (EApp (EApp (EVar "optionOr") (ELit (LChar "�"))) (EApp (EVar "charFromCode") (EVar "cp"))))
(DTypeSig false "refChars" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Char"))))
(DFunDef false "refChars" ((PVar "raw")) (EApp (EApp (EApp (EVar "refCharsFrom") (EVar "raw")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "raw"))))
(DTypeSig false "refCharsFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char"))))))
(DFunDef false "refCharsFrom" ((PVar "raw") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EBlock (DoLet false false (PVar "step") (EApp (EApp (EApp (EVar "refStep") (EVar "raw")) (EVar "i")) (EVar "n"))) (DoExpr (EIf (EBinOp ">" (EVar "step") (ELit (LInt 0))) (EBinOp "::" (EApp (EVar "refChar") (EApp (EApp (EApp (EVar "refCodepoint") (EVar "raw")) (EVar "i")) (EVar "step"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (EVar "step")))) (EBinOp "::" (ELit (LChar "�")) (EApp (EVar "go") (EBinOp "-" (EVar "i") (EVar "step"))))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "lossyAgrees" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "lossyAgrees" ((PVar "raw")) (EBlock (DoLet false false (PVar "want") (EApp (EVar "arrayFromList") (EApp (EVar "refChars") (EVar "raw")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "toChars") (EApp (EVar "fromUtf8") (EVar "raw"))) (EVar "want")) (EBinOp "==" (EApp (EVar "toChars") (EApp (EVar "decodeUtf8Lossy") (EApp (EVar "fromArrayAssumeByteDomain") (EVar "raw")))) (EVar "want"))))))
(DTypeSig false "lossyEdgeBytes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "lossyEdgeBytes" () (EListLit (ELit (LInt 0)) (ELit (LInt 65)) (ELit (LInt 127)) (ELit (LInt 128)) (ELit (LInt 143)) (ELit (LInt 144)) (ELit (LInt 159)) (ELit (LInt 160)) (ELit (LInt 191)) (ELit (LInt 192)) (ELit (LInt 255))))
(DTypeSig false "lossyGrid" (TyApp (TyCon "List") (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "lossyGrid" () (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "b0")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "b1")) (EListLit (EArrayLit (EVar "b0") (EVar "b1"))))) (EVar "lossyEdgeBytes")))) (ERangeList (ELit (LInt 128)) (ELit (LInt 255)) true)) (EApp (EApp (EVar "flatMap") (ELam ((PVar "b0")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "b1")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "b2")) (EApp (EVar "lossyTails") (EListLit (EVar "b0") (EVar "b1") (EVar "b2"))))) (EListLit (ELit (LInt 65)) (ELit (LInt 128)) (ELit (LInt 191)) (ELit (LInt 192)))))) (EVar "lossyEdgeBytes")))) (EListLit (ELit (LInt 224)) (ELit (LInt 225)) (ELit (LInt 237)) (ELit (LInt 239)) (ELit (LInt 240)) (ELit (LInt 241)) (ELit (LInt 244)) (ELit (LInt 245))))))
(DTypeSig false "lossyTails" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyApp (TyCon "Array") (TyCon "Int")))))
(DFunDef false "lossyTails" ((PVar "front")) (EListLit (EApp (EVar "arrayFromList") (EVar "front")) (EApp (EVar "arrayFromList") (EBinOp "++" (EVar "front") (EListLit (ELit (LInt 65))))) (EApp (EVar "arrayFromList") (EBinOp "++" (EVar "front") (EListLit (ELit (LInt 128)))))))
(DTest false "fromUtf8 and decodeUtf8Lossy read every lead against edge bytes as the reference does" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "filter") (ELam ((PVar "raw")) (EApp (EVar "not") (EApp (EVar "lossyAgrees") (EVar "raw"))))) (EVar "lossyGrid"))))
(DProp false "fromUtf8 and decodeUtf8Lossy agree with the reference reading" ((pp "raw" (TyApp (TyCon "Array") (TyCon "Int")))) (EApp (EVar "lossyAgrees") (EVar "raw")))
(DTest false "strict UTF-8 decoding carries whole scalars across scan boundaries" (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "repeat") (ELit (LInt 30001))) (ELit (LString "x🐟")))) (DoLet false false (PVar "input") (EApp (EVar "encodeUtf8") (EVar "text"))) (DoLet false false (PVar "truncated") (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 240)) (ELit (LInt 159)) (ELit (LInt 144))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "text"))) (EApp (EVar "decodeUtf8") (EVar "input"))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "decodeUtf8") (EBinOp "++" (EVar "input") (EVar "truncated")))))))))
(DTest false "bounded byte search returns the first offset in a long window" (EBlock (DoLet false false (PVar "raw") (EApp (EVar "encodeUtf8") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 50000))) (ELit (LString "x"))) (ELit (LString "%%"))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "elemIndexWithin") (ELit (LInt 0))) (ELit (LInt 50000))) (ELit (LInt 37))) (EVar "raw"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 50000)))) (EApp (EApp (EApp (EApp (EVar "elemIndexWithin") (ELit (LInt 1))) (ELit (LInt 50002))) (ELit (LInt 37))) (EVar "raw"))))))))
(DTest false "fromUtf8 of stray continuation bytes gives one U+FFFD each" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "arrayMake") (ELit (LInt 4000))) (ELit (LChar "�")))) (EApp (EVar "toChars") (EApp (EVar "fromUtf8") (EApp (EApp (EVar "arrayMake") (ELit (LInt 4000))) (ELit (LInt 128)))))))
(DTest false "an overlong encoding is U+FFFD, never the ASCII it spells" (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LChar "�")) (ELit (LChar "�")))) (EApp (EVar "toChars") (EApp (EVar "fromUtf8") (EArrayLit (ELit (LInt 192)) (ELit (LInt 174)))))))
(DTest false "split sees U+FFFD, not a 0xFF lead swallowing the comma after it" (EBlock (DoLet false false (PVar "raw") (EApp (EApp (EVar "arrayMakeWith") (ELit (LInt 128))) (ELam ((PVar "i")) (EIf (EApp (EVar "isEven") (EVar "i")) (ELit (LInt 255)) (ELit (LInt 44)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EApp (EApp (EVar "replicate") (ELit (LInt 64))) (ELit (LString "�"))) (EListLit (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString ","))) (EApp (EVar "fromUtf8") (EVar "raw")))))))
(DTest false "equalsIgnoreCaseAscii ignores the case of ASCII letters" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "Content-Length")))) (EApp (EVar "encodeUtf8") (ELit (LString "content-length"))))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "aBc-1")))) (EApp (EVar "encodeUtf8") (ELit (LString "AbC-1"))))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "")))) (EApp (EVar "encodeUtf8") (ELit (LString ""))))))))
(DTest false "equalsIgnoreCaseAscii is False for different lengths and letters" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "a")))) (EApp (EVar "encodeUtf8") (ELit (LString "ab"))))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "")))) (EApp (EVar "encodeUtf8") (ELit (LString "a"))))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "abc")))) (EApp (EVar "encodeUtf8") (ELit (LString "abd"))))))))
(DTest false "equalsIgnoreCaseAscii folds only the letters, not the bytes beside them" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "@")))) (EApp (EVar "encodeUtf8") (ELit (LString "`"))))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "[")))) (EApp (EVar "encodeUtf8") (ELit (LString "{"))))))))
(DTest false "equalsIgnoreCaseAscii gives a byte of 0x80 or above only itself" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "É")))) (EApp (EVar "encodeUtf8") (ELit (LString "é"))))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "aÉ")))) (EApp (EVar "encodeUtf8") (ELit (LString "AÉ"))))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 97)) (ELit (LInt 195)) (ELit (LInt 137))))) (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 65)) (ELit (LInt 195)) (ELit (LInt 169)))))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 255))))) (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 127)))))))))
(DTypeSig false "newline" (TyCon "B.Bytes"))
(DFunDef false "newline" () (EApp (EVar "encodeUtf8") (ELit (LString "\n"))))
(DTest false "split cuts at each separator and keeps the empty pieces" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "encodeUtf8") (ELit (LString "one"))) (EApp (EVar "encodeUtf8") (ELit (LString "two"))) (EApp (EVar "encodeUtf8") (ELit (LString ""))))) (EApp (EApp (EVar "B.split") (EVar "newline")) (EApp (EVar "encodeUtf8") (ELit (LString "one\ntwo\n"))))) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "encodeUtf8") (ELit (LString ""))) (EApp (EVar "encodeUtf8") (ELit (LString ""))) (EApp (EVar "encodeUtf8") (ELit (LString "x"))))) (EApp (EApp (EVar "B.split") (EVar "newline")) (EApp (EVar "encodeUtf8") (ELit (LString "\n\nx"))))) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "encodeUtf8") (ELit (LString ""))))) (EApp (EApp (EVar "B.split") (EVar "newline")) (EApp (EVar "encodeUtf8") (ELit (LString ""))))) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "encodeUtf8") (ELit (LString "a\nb"))))) (EApp (EApp (EVar "B.split") (EApp (EVar "encodeUtf8") (ELit (LString "")))) (EApp (EVar "encodeUtf8") (ELit (LString "a\nb"))))) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "encodeUtf8") (ELit (LString "a"))) (EApp (EVar "encodeUtf8") (ELit (LString "b--"))))) (EApp (EApp (EVar "B.split") (EApp (EVar "encodeUtf8") (ELit (LString "---")))) (EApp (EVar "encodeUtf8") (ELit (LString "a---b--"))))))))
(DTest false "split leaves bytes that are not UTF-8 as they are" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 255)) (ELit (LInt 254)))) (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 128)))))) (EApp (EApp (EVar "B.split") (EVar "newline")) (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 255)) (ELit (LInt 254)) (ELit (LInt 10)) (ELit (LInt 128)))))))
(DProp false "joining the pieces with the separator gives the byte string back" ((pp "parts" (TyApp (TyCon "List") (TyCon "String")))) (EBlock (DoLet false false (PVar "text") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "parts")))) (DoExpr (EBinOp "==" (EApp (EVar "B.concat") (EApp (EApp (EVar "intersperse") (EVar "newline")) (EApp (EApp (EVar "B.split") (EVar "newline")) (EVar "text")))) (EVar "text")))))
(DTypeSig false "searchesAgree" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "searchesAgree" ((PVar "needle") (PVar "text")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "encodeUtf8") (EVar "needle"))) (DoLet false false (PVar "t") (EApp (EVar "encodeUtf8") (EVar "text"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "B.indexOf") (EVar "n")) (EVar "t")) (EApp (EApp (EVar "indexOf") (EVar "needle")) (EVar "text"))) (EBinOp "==" (EApp (EApp (EVar "B.lastIndexOf") (EVar "n")) (EVar "t")) (EApp (EApp (EVar "lastIndexOf") (EVar "needle")) (EVar "text")))) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "B.decodeUtf8Lossy")) (EApp (EApp (EVar "B.split") (EVar "n")) (EVar "t"))) (EApp (EApp (EVar "split") (EVar "needle")) (EVar "text")))))))
(DTypeSig false "abWord" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "abWord" ((PVar "ns")) (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EIf (EBinOp "==" (EApp (EApp (EVar "floorMod") (EVar "k")) (ELit (LInt 5))) (ELit (LInt 0))) (ELit (LString "b")) (ELit (LString "a"))))) (EVar "ns"))))
(DProp false "a search over two letters agrees with the text search" ((pp "needle" (TyApp (TyCon "List") (TyCon "Int"))) (pp "text" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "word") (EApp (EApp (EVar "repeat") (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "floorMod") (EVar "k")) (ELit (LInt 8))))) (EApp (EVar "abWord") (EVar "needle")))) (DoExpr (EBinOp "||" (EApp (EVar "isEmpty") (EVar "needle")) (EApp (EApp (EVar "searchesAgree") (EVar "word")) (EBinOp "++" (EBinOp "++" (EApp (EVar "abWord") (EVar "text")) (EApp (EApp (EVar "repeat") (ELit (LInt 9))) (EVar "word"))) (EApp (EVar "abWord") (EVar "text"))))))))
(DTest false "a needle that almost matches everywhere is found or refused" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "searchesAgree") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 40))) (ELit (LString "a"))) (ELit (LString "b")))) (EApp (EApp (EVar "repeat") (ELit (LInt 400))) (ELit (LString "a"))))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "searchesAgree") (EBinOp "++" (ELit (LString "b")) (EApp (EApp (EVar "repeat") (ELit (LInt 40))) (ELit (LString "a"))))) (EApp (EApp (EVar "repeat") (ELit (LInt 400))) (ELit (LString "a"))))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "searchesAgree") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 40))) (ELit (LString "a"))) (ELit (LString "b")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "repeat") (ELit (LInt 400))) (ELit (LString "a"))))) (ELit (LString "b"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "repeat") (ELit (LInt 90))) (ELit (LString "a"))))) (ELit (LString ""))))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "searchesAgree") (EBinOp "++" (ELit (LString "b")) (EApp (EApp (EVar "repeat") (ELit (LInt 40))) (ELit (LString "a"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "repeat") (ELit (LInt 90))) (ELit (LString "a"))))) (ELit (LString "b"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "repeat") (ELit (LInt 400))) (ELit (LString "a"))))) (ELit (LString ""))))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "searchesAgree") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 9))) (ELit (LString "ab"))) (ELit (LString "c")))) (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 99))) (ELit (LString "ab"))) (ELit (LString "c"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 60)))) (EApp (EApp (EApp (EApp (EVar "B.indexOfWithin") (ELit (LInt 0))) (ELit (LInt 81))) (EApp (EVar "encodeUtf8") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 20))) (ELit (LString "a"))) (ELit (LString "b"))))) (EApp (EVar "encodeUtf8") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 80))) (ELit (LString "a"))) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "B.indexOfWithin") (ELit (LInt 0))) (ELit (LInt 80))) (EApp (EVar "encodeUtf8") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 20))) (ELit (LString "a"))) (ELit (LString "b"))))) (EApp (EVar "encodeUtf8") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 80))) (ELit (LString "a"))) (ELit (LString "b")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "decodeUtf8" false) (mem "decodeUtf8Lossy" false) (mem "elemIndexWithin" false) (mem "encodeUtf8" false) (mem "equalsIgnoreCaseAscii" false) (mem "fromArrayAssumeByteDomain" false))))
(DUse false (UseGroup ("list") ((mem "intersperse" false) (mem "replicate" false))))
(DUse false (UseGroup ("int") ((mem "floorMod" false))))
(DUse false (UseGroup ("string") ((mem "fromUtf8" false) (mem "indexOf" false) (mem "join" false) (mem "lastIndexOf" false) (mem "repeat" false) (mem "split" false) (mem "toChars" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false))))
(DTypeSig false "refByte" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "refByte" ((PVar "raw") (PVar "i")) (EApp (EApp (EVar "floorMod") (EApp (EApp (EVar "$core.index") (EVar "raw")) (EVar "i"))) (ELit (LInt 256))))
(DTypeSig false "refCont" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "refCont" ((PVar "raw") (PVar "i")) (EBlock (DoLet false false (PVar "b") (EApp (EApp (EVar "refByte") (EVar "raw")) (EVar "i"))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "b") (ELit (LInt 128))) (EBinOp "<=" (EVar "b") (ELit (LInt 191)))))))
(DTypeSig false "refStep" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "refStep" ((PVar "raw") (PVar "i") (PVar "n")) (EBlock (DoLet false false (PVar "b0") (EApp (EApp (EVar "refByte") (EVar "raw")) (EVar "i"))) (DoExpr (EIf (EBinOp "<=" (EVar "b0") (ELit (LInt 127))) (ELit (LInt 1)) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "b0") (ELit (LInt 194))) (EBinOp "<=" (EVar "b0") (ELit (LInt 223)))) (EIf (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n")) (EApp (EApp (EVar "refCont") (EVar "raw")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (ELit (LInt 2)) (EUnOp "-" (ELit (LInt 1)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "b0") (ELit (LInt 224))) (EBinOp "<=" (EVar "b0") (ELit (LInt 244)))) (EApp (EApp (EApp (EApp (EVar "refStepLong") (EVar "raw")) (EVar "i")) (EVar "n")) (EVar "b0")) (EUnOp "-" (ELit (LInt 1)))))))))
(DTypeSig false "refStepLong" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "refStepLong" ((PVar "raw") (PVar "i") (PVar "n") (PVar "b0")) (EBlock (DoLet false false (PVar "lo") (EIf (EBinOp "==" (EVar "b0") (ELit (LInt 224))) (ELit (LInt 160)) (EIf (EBinOp "==" (EVar "b0") (ELit (LInt 240))) (ELit (LInt 144)) (ELit (LInt 128))))) (DoLet false false (PVar "hi") (EIf (EBinOp "==" (EVar "b0") (ELit (LInt 237))) (ELit (LInt 159)) (EIf (EBinOp "==" (EVar "b0") (ELit (LInt 244))) (ELit (LInt 143)) (ELit (LInt 191))))) (DoLet false false (PVar "width") (EIf (EBinOp ">=" (EVar "b0") (ELit (LInt 240))) (ELit (LInt 4)) (ELit (LInt 3)))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n")) (EBinOp "<" (EApp (EApp (EVar "refByte") (EVar "raw")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "lo"))) (EBinOp ">" (EApp (EApp (EVar "refByte") (EVar "raw")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "hi"))) (EUnOp "-" (ELit (LInt 1))) (EIf (EBinOp "||" (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 2))) (EVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "refCont") (EVar "raw")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))))) (EUnOp "-" (ELit (LInt 2))) (EIf (EBinOp "==" (EVar "width") (ELit (LInt 3))) (ELit (LInt 3)) (EIf (EBinOp "||" (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 3))) (EVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "refCont") (EVar "raw")) (EBinOp "+" (EVar "i") (ELit (LInt 3)))))) (EUnOp "-" (ELit (LInt 3))) (ELit (LInt 4)))))))))
(DTypeSig false "refCodepoint" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "refCodepoint" ((PVar "raw") (PVar "i") (PVar "width")) (EBlock (DoLet false false (PVar "b0") (EApp (EApp (EVar "refByte") (EVar "raw")) (EVar "i"))) (DoLet false false (PVar "lead") (EIf (EBinOp "==" (EVar "width") (ELit (LInt 1))) (EVar "b0") (EIf (EBinOp "==" (EVar "width") (ELit (LInt 2))) (EBinOp "%" (EVar "b0") (ELit (LInt 32))) (EIf (EBinOp "==" (EVar "width") (ELit (LInt 3))) (EBinOp "%" (EVar "b0") (ELit (LInt 16))) (EBinOp "%" (EVar "b0") (ELit (LInt 8))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refFold") (EVar "raw")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "i") (EVar "width"))) (EVar "lead")))))
(DTypeSig false "refFold" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "refFold" ((PVar "raw") (PVar "i0") (PVar "end") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "end")) (EVar "acc") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 64))) (EBinOp "%" (EApp (EApp (EVar "refByte") (EVar "raw")) (EVar "i")) (ELit (LInt 64))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "refChar" (TyFun (TyCon "Int") (TyCon "Char")))
(DFunDef false "refChar" ((PVar "cp")) (EApp (EApp (EVar "optionOr") (ELit (LChar "�"))) (EApp (EVar "charFromCode") (EVar "cp"))))
(DTypeSig false "refChars" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Char"))))
(DFunDef false "refChars" ((PVar "raw")) (EApp (EApp (EApp (EVar "refCharsFrom") (EVar "raw")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "raw"))))
(DTypeSig false "refCharsFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char"))))))
(DFunDef false "refCharsFrom" ((PVar "raw") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EBlock (DoLet false false (PVar "step") (EApp (EApp (EApp (EVar "refStep") (EVar "raw")) (EVar "i")) (EVar "n"))) (DoExpr (EIf (EBinOp ">" (EVar "step") (ELit (LInt 0))) (EBinOp "::" (EApp (EVar "refChar") (EApp (EApp (EApp (EVar "refCodepoint") (EVar "raw")) (EVar "i")) (EVar "step"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (EVar "step")))) (EBinOp "::" (ELit (LChar "�")) (EApp (EVar "go") (EBinOp "-" (EVar "i") (EVar "step"))))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "lossyAgrees" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "lossyAgrees" ((PVar "raw")) (EBlock (DoLet false false (PVar "want") (EApp (EVar "arrayFromList") (EApp (EVar "refChars") (EVar "raw")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "toChars") (EApp (EVar "fromUtf8") (EVar "raw"))) (EVar "want")) (EBinOp "==" (EApp (EVar "toChars") (EApp (EVar "decodeUtf8Lossy") (EApp (EVar "fromArrayAssumeByteDomain") (EVar "raw")))) (EVar "want"))))))
(DTypeSig false "lossyEdgeBytes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "lossyEdgeBytes" () (EListLit (ELit (LInt 0)) (ELit (LInt 65)) (ELit (LInt 127)) (ELit (LInt 128)) (ELit (LInt 143)) (ELit (LInt 144)) (ELit (LInt 159)) (ELit (LInt 160)) (ELit (LInt 191)) (ELit (LInt 192)) (ELit (LInt 255))))
(DTypeSig false "lossyGrid" (TyApp (TyCon "List") (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "lossyGrid" () (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b0")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b1")) (EListLit (EArrayLit (EVar "b0") (EVar "b1"))))) (EVar "lossyEdgeBytes")))) (ERangeList (ELit (LInt 128)) (ELit (LInt 255)) true)) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b0")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b1")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b2")) (EApp (EVar "lossyTails") (EListLit (EVar "b0") (EVar "b1") (EVar "b2"))))) (EListLit (ELit (LInt 65)) (ELit (LInt 128)) (ELit (LInt 191)) (ELit (LInt 192)))))) (EVar "lossyEdgeBytes")))) (EListLit (ELit (LInt 224)) (ELit (LInt 225)) (ELit (LInt 237)) (ELit (LInt 239)) (ELit (LInt 240)) (ELit (LInt 241)) (ELit (LInt 244)) (ELit (LInt 245))))))
(DTypeSig false "lossyTails" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyApp (TyCon "Array") (TyCon "Int")))))
(DFunDef false "lossyTails" ((PVar "front")) (EListLit (EApp (EVar "arrayFromList") (EVar "front")) (EApp (EVar "arrayFromList") (EBinOp "++" (EVar "front") (EListLit (ELit (LInt 65))))) (EApp (EVar "arrayFromList") (EBinOp "++" (EVar "front") (EListLit (ELit (LInt 128)))))))
(DTest false "fromUtf8 and decodeUtf8Lossy read every lead against edge bytes as the reference does" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "raw")) (EApp (EVar "not") (EApp (EVar "lossyAgrees") (EVar "raw"))))) (EVar "lossyGrid"))))
(DProp false "fromUtf8 and decodeUtf8Lossy agree with the reference reading" ((pp "raw" (TyApp (TyCon "Array") (TyCon "Int")))) (EApp (EVar "lossyAgrees") (EVar "raw")))
(DTest false "strict UTF-8 decoding carries whole scalars across scan boundaries" (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "repeat") (ELit (LInt 30001))) (ELit (LString "x🐟")))) (DoLet false false (PVar "input") (EApp (EVar "encodeUtf8") (EVar "text"))) (DoLet false false (PVar "truncated") (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 240)) (ELit (LInt 159)) (ELit (LInt 144))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "text"))) (EApp (EVar "decodeUtf8") (EVar "input"))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "decodeUtf8") (EBinOp "++" (EVar "input") (EVar "truncated")))))))))
(DTest false "bounded byte search returns the first offset in a long window" (EBlock (DoLet false false (PVar "raw") (EApp (EVar "encodeUtf8") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 50000))) (ELit (LString "x"))) (ELit (LString "%%"))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "elemIndexWithin") (ELit (LInt 0))) (ELit (LInt 50000))) (ELit (LInt 37))) (EVar "raw"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 50000)))) (EApp (EApp (EApp (EApp (EVar "elemIndexWithin") (ELit (LInt 1))) (ELit (LInt 50002))) (ELit (LInt 37))) (EVar "raw"))))))))
(DTest false "fromUtf8 of stray continuation bytes gives one U+FFFD each" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "arrayMake") (ELit (LInt 4000))) (ELit (LChar "�")))) (EApp (EVar "toChars") (EApp (EVar "fromUtf8") (EApp (EApp (EVar "arrayMake") (ELit (LInt 4000))) (ELit (LInt 128)))))))
(DTest false "an overlong encoding is U+FFFD, never the ASCII it spells" (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LChar "�")) (ELit (LChar "�")))) (EApp (EVar "toChars") (EApp (EVar "fromUtf8") (EArrayLit (ELit (LInt 192)) (ELit (LInt 174)))))))
(DTest false "split sees U+FFFD, not a 0xFF lead swallowing the comma after it" (EBlock (DoLet false false (PVar "raw") (EApp (EApp (EVar "arrayMakeWith") (ELit (LInt 128))) (ELam ((PVar "i")) (EIf (EApp (EVar "isEven") (EVar "i")) (ELit (LInt 255)) (ELit (LInt 44)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EApp (EApp (EVar "replicate") (ELit (LInt 64))) (ELit (LString "�"))) (EListLit (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString ","))) (EApp (EVar "fromUtf8") (EVar "raw")))))))
(DTest false "equalsIgnoreCaseAscii ignores the case of ASCII letters" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "Content-Length")))) (EApp (EVar "encodeUtf8") (ELit (LString "content-length"))))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "aBc-1")))) (EApp (EVar "encodeUtf8") (ELit (LString "AbC-1"))))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "")))) (EApp (EVar "encodeUtf8") (ELit (LString ""))))))))
(DTest false "equalsIgnoreCaseAscii is False for different lengths and letters" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "a")))) (EApp (EVar "encodeUtf8") (ELit (LString "ab"))))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "")))) (EApp (EVar "encodeUtf8") (ELit (LString "a"))))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "abc")))) (EApp (EVar "encodeUtf8") (ELit (LString "abd"))))))))
(DTest false "equalsIgnoreCaseAscii folds only the letters, not the bytes beside them" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "@")))) (EApp (EVar "encodeUtf8") (ELit (LString "`"))))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "[")))) (EApp (EVar "encodeUtf8") (ELit (LString "{"))))))))
(DTest false "equalsIgnoreCaseAscii gives a byte of 0x80 or above only itself" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "É")))) (EApp (EVar "encodeUtf8") (ELit (LString "é"))))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "encodeUtf8") (ELit (LString "aÉ")))) (EApp (EVar "encodeUtf8") (ELit (LString "AÉ"))))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 97)) (ELit (LInt 195)) (ELit (LInt 137))))) (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 65)) (ELit (LInt 195)) (ELit (LInt 169)))))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 255))))) (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 127)))))))))
(DTypeSig false "newline" (TyCon "B.Bytes"))
(DFunDef false "newline" () (EApp (EVar "encodeUtf8") (ELit (LString "\n"))))
(DTest false "split cuts at each separator and keeps the empty pieces" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "encodeUtf8") (ELit (LString "one"))) (EApp (EVar "encodeUtf8") (ELit (LString "two"))) (EApp (EVar "encodeUtf8") (ELit (LString ""))))) (EApp (EApp (EVar "B.split") (EVar "newline")) (EApp (EVar "encodeUtf8") (ELit (LString "one\ntwo\n"))))) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "encodeUtf8") (ELit (LString ""))) (EApp (EVar "encodeUtf8") (ELit (LString ""))) (EApp (EVar "encodeUtf8") (ELit (LString "x"))))) (EApp (EApp (EVar "B.split") (EVar "newline")) (EApp (EVar "encodeUtf8") (ELit (LString "\n\nx"))))) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "encodeUtf8") (ELit (LString ""))))) (EApp (EApp (EVar "B.split") (EVar "newline")) (EApp (EVar "encodeUtf8") (ELit (LString ""))))) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "encodeUtf8") (ELit (LString "a\nb"))))) (EApp (EApp (EVar "B.split") (EApp (EVar "encodeUtf8") (ELit (LString "")))) (EApp (EVar "encodeUtf8") (ELit (LString "a\nb"))))) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "encodeUtf8") (ELit (LString "a"))) (EApp (EVar "encodeUtf8") (ELit (LString "b--"))))) (EApp (EApp (EVar "B.split") (EApp (EVar "encodeUtf8") (ELit (LString "---")))) (EApp (EVar "encodeUtf8") (ELit (LString "a---b--"))))))))
(DTest false "split leaves bytes that are not UTF-8 as they are" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 255)) (ELit (LInt 254)))) (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 128)))))) (EApp (EApp (EVar "B.split") (EVar "newline")) (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 255)) (ELit (LInt 254)) (ELit (LInt 10)) (ELit (LInt 128)))))))
(DProp false "joining the pieces with the separator gives the byte string back" ((pp "parts" (TyApp (TyCon "List") (TyCon "String")))) (EBlock (DoLet false false (PVar "text") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "parts")))) (DoExpr (EBinOp "==" (EApp (EVar "B.concat") (EApp (EApp (EVar "intersperse") (EVar "newline")) (EApp (EApp (EVar "B.split") (EVar "newline")) (EVar "text")))) (EVar "text")))))
(DTypeSig false "searchesAgree" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "searchesAgree" ((PVar "needle") (PVar "text")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "encodeUtf8") (EVar "needle"))) (DoLet false false (PVar "t") (EApp (EVar "encodeUtf8") (EVar "text"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "B.indexOf") (EVar "n")) (EVar "t")) (EApp (EApp (EVar "indexOf") (EVar "needle")) (EVar "text"))) (EBinOp "==" (EApp (EApp (EVar "B.lastIndexOf") (EVar "n")) (EVar "t")) (EApp (EApp (EVar "lastIndexOf") (EVar "needle")) (EVar "text")))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "B.decodeUtf8Lossy")) (EApp (EApp (EVar "B.split") (EVar "n")) (EVar "t"))) (EApp (EApp (EVar "split") (EVar "needle")) (EVar "text")))))))
(DTypeSig false "abWord" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "abWord" ((PVar "ns")) (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EIf (EBinOp "==" (EApp (EApp (EVar "floorMod") (EVar "k")) (ELit (LInt 5))) (ELit (LInt 0))) (ELit (LString "b")) (ELit (LString "a"))))) (EVar "ns"))))
(DProp false "a search over two letters agrees with the text search" ((pp "needle" (TyApp (TyCon "List") (TyCon "Int"))) (pp "text" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "word") (EApp (EApp (EVar "repeat") (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "floorMod") (EVar "k")) (ELit (LInt 8))))) (EApp (EVar "abWord") (EVar "needle")))) (DoExpr (EBinOp "||" (EApp (EMethodRef "isEmpty") (EVar "needle")) (EApp (EApp (EVar "searchesAgree") (EVar "word")) (EBinOp "++" (EBinOp "++" (EApp (EVar "abWord") (EVar "text")) (EApp (EApp (EVar "repeat") (ELit (LInt 9))) (EVar "word"))) (EApp (EVar "abWord") (EVar "text"))))))))
(DTest false "a needle that almost matches everywhere is found or refused" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "searchesAgree") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 40))) (ELit (LString "a"))) (ELit (LString "b")))) (EApp (EApp (EVar "repeat") (ELit (LInt 400))) (ELit (LString "a"))))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "searchesAgree") (EBinOp "++" (ELit (LString "b")) (EApp (EApp (EVar "repeat") (ELit (LInt 40))) (ELit (LString "a"))))) (EApp (EApp (EVar "repeat") (ELit (LInt 400))) (ELit (LString "a"))))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "searchesAgree") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 40))) (ELit (LString "a"))) (ELit (LString "b")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "repeat") (ELit (LInt 400))) (ELit (LString "a"))))) (ELit (LString "b"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "repeat") (ELit (LInt 90))) (ELit (LString "a"))))) (ELit (LString ""))))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "searchesAgree") (EBinOp "++" (ELit (LString "b")) (EApp (EApp (EVar "repeat") (ELit (LInt 40))) (ELit (LString "a"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "repeat") (ELit (LInt 90))) (ELit (LString "a"))))) (ELit (LString "b"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "repeat") (ELit (LInt 400))) (ELit (LString "a"))))) (ELit (LString ""))))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "searchesAgree") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 9))) (ELit (LString "ab"))) (ELit (LString "c")))) (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 99))) (ELit (LString "ab"))) (ELit (LString "c"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 60)))) (EApp (EApp (EApp (EApp (EVar "B.indexOfWithin") (ELit (LInt 0))) (ELit (LInt 81))) (EApp (EVar "encodeUtf8") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 20))) (ELit (LString "a"))) (ELit (LString "b"))))) (EApp (EVar "encodeUtf8") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 80))) (ELit (LString "a"))) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "B.indexOfWithin") (ELit (LInt 0))) (ELit (LInt 80))) (EApp (EVar "encodeUtf8") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 20))) (ELit (LString "a"))) (ELit (LString "b"))))) (EApp (EVar "encodeUtf8") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 80))) (ELit (LString "a"))) (ELit (LString "b")))))))))
