# META
source_lines=251
stages=DESUGAR,MARK
# SOURCE
{- | Percent encoding for URI components.

   Encoding leaves ASCII letters, digits, `-`, `.`, `_`, and `~` unchanged.
   Every other byte is written as an uppercase percent escape. Text is encoded
   as UTF-8 first. Decoding accepts either case for hex digits, preserves a
   literal `+`, and decodes each escape once. These functions operate on a
   component, so callers should split URI delimiters before decoding. -}

import bytes as B
import bytes.{
  Bytes, encodeUtf8, decodeUtf8, lendByteBlockUnsafe, fromByteBlockPrefix
}

{- | The reason percent decoding failed.

   `MalformedEscape` holds the byte offset of the offending `%` in the input.
   `InvalidUtf8` means the decoded bytes are not well-formed UTF-8. -}
-- Both constructors describe failures and cannot represent Option's success.
-- lint-disable-next-line rule-clone-type
public export data PercentError =
  | MalformedEscape Int
  | InvalidUtf8
  deriving (Eq, Debug)

unreserved : Int -> Bool
unreserved byte =
  byte >= 65 && byte <= 90
    || byte >= 97 && byte <= 122
    || byte >= 48 && byte <= 57
    || byte == 45
    || byte == 46
    || byte == 95
    || byte == 126

-- Range splitting bounds evaluator depth without changing byte order.
encodedSize : ByteBlock -> Int -> Int -> Int
encodedSize source lo hi =
  if hi - lo <= 32 then
    encodedSizeLeaf source lo hi 0
  else
    let middle = lo + (hi - lo) / 2
    encodedSize source lo middle + encodedSize source middle hi

encodedSizeLeaf : ByteBlock -> Int -> Int -> Int -> Int
encodedSizeLeaf source pos0 end size0 = go pos0 size0
  where
    go pos size =
      if pos >= end then
        size
      else
        let width = if unreserved (byteBlockGetUnsafe pos source) then 1 else 3
        go (pos + 1) (size + width)

hexDigit : Int -> Int
hexDigit n = if n < 10 then n + 48 else n + 55

encodeRange : ByteBlock -> ByteBlock -> Int -> Int -> Int -> Int
encodeRange source dest lo0 hi0 output0 = go lo0 hi0 output0
  where
    go lo hi output =
      if hi - lo <= 32 then
        encodeLeaf source dest lo hi output
      else
        let middle = lo + (hi - lo) / 2
        let next = go lo middle output
        go middle hi next

encodeLeaf : ByteBlock -> ByteBlock -> Int -> Int -> Int -> Int
encodeLeaf source dest pos0 end output0 = go pos0 output0
  where
    go pos output =
      if pos >= end then
        output
      else
        let byte = byteBlockGetUnsafe pos source
        if unreserved byte then
          let () = byteBlockSetUnsafe output byte dest
          go (pos + 1) (output + 1)
        else
          let () = byteBlockSetUnsafe output 37 dest
          let () = byteBlockSetUnsafe (output + 1) (hexDigit (byte / 16)) dest
          let () = byteBlockSetUnsafe (output + 2) (hexDigit (byte % 16)) dest
          go (pos + 1) (output + 3)

encodeBlock : ByteBlock -> Int -> String
encodeBlock source size =
  let dest = byteBlockMake size
  let _ = encodeRange source dest 0 (byteBlockLength source) 0
  byteBlockToString dest

-- # Encoding

{- | The bytes encoded for use as one URI component.

   > encode (B.fromArrayAssumeByteDomain [|65, 32, 255|])
   "A%20%FF" -}
export
encode : Bytes -> String
-- URI encoding and base64 use different encodings despite identical signatures.
-- lint-disable-next-line rule-stdlib-reimpl
encode input =
  let source = lendByteBlockUnsafe input
  let size = encodedSize source 0 (byteBlockLength source)
  if size == byteBlockLength source then
    byteBlockToString source
  else
    encodeBlock source size

{- | The UTF-8 bytes of the text encoded for use as one URI component.

   > encodeString "café + tea"
   "caf%C3%A9%20%2B%20tea" -}
export
encodeString : String -> String
-- URI encoding and base64 use different encodings despite identical signatures.
-- lint-disable-next-line rule-stdlib-reimpl
encodeString input =
  let source = byteBlockFromString input
  let size = encodedSize source 0 (byteBlockLength source)
  if size == byteBlockLength source then input else encodeBlock source size

nibble : Int -> Int
nibble c =
  if c >= 48 && c <= 57 then
    c - 48
  else if c >= 65 && c <= 70 then
    c - 55
  else if c >= 97 && c <= 102 then
    c - 87
  else
    -1

-- The first half may consume bytes past its partition boundary when an escape
-- crosses it. Threading the source position keeps each byte visited once.
decodeRange : ByteBlock ->
  ByteBlock ->
  Int ->
  Int ->
  Int ->
  Int ->
  Result PercentError (Int, Int)
decodeRange source dest pos0 boundary0 end output0 = go pos0 boundary0 output0
  where
    go pos boundary output =
      if boundary - pos <= 32 then
        decodeLeaf source dest pos boundary end output
      else
        let middle = pos + (boundary - pos) / 2
        do
          (next, written) <- go pos middle output
          go next boundary written

decodeLeaf : ByteBlock ->
  ByteBlock ->
  Int ->
  Int ->
  Int ->
  Int ->
  Result PercentError (Int, Int)
decodeLeaf source dest pos0 boundary end output0 = go pos0 output0
  where
    go pos output =
      if pos >= boundary then
        Ok (pos, output)
      else
        let byte = byteBlockGetUnsafe pos source
        if byte /= 37 then
          let () = byteBlockSetUnsafe output byte dest
          go (pos + 1) (output + 1)
        else if end - pos < 3 then
          Err (MalformedEscape pos)
        else
          let high = nibble (byteBlockGetUnsafe (pos + 1) source)
          let low = nibble (byteBlockGetUnsafe (pos + 2) source)
          if high < 0 || low < 0 then
            Err (MalformedEscape pos)
          else
            let () = byteBlockSetUnsafe output (high * 16 + low) dest
            go (pos + 3) (output + 1)

-- # Decoding

{- | Decodes percent escapes in the byte range `[lo, hi)`.

   Bounds are clamped to the input. An invalid or
   incomplete escape returns `MalformedEscape` with the byte offset in the
   original input. All other bytes, including `+`, pass through unchanged.

   > map B.toArray (decodeBytesWithin 1 6 (B.encodeUtf8 "xA%2Fb!"))
   Ok [|65, 47, 98|]
   > decodeBytesWithin 1 4 (B.encodeUtf8 "x%Q0")
   Err (MalformedEscape 1) -}
export
decodeBytesWithin : Int -> Int -> Bytes -> Result PercentError Bytes
decodeBytesWithin lo hi input =
  let source = lendByteBlockUnsafe input
  let size = byteBlockLength source
  let start = if lo < 0 then 0 else min lo size
  let end = if hi < start then start else min hi size
  match B.elemIndexWithin start end 37 input
    None =>
      if start == 0 && end == size then
        Ok input
      else
        Ok (B.sliceClamped start end input)
    Some first => decodeFrom source start end first

decodeFrom : ByteBlock -> Int -> Int -> Int -> Result PercentError Bytes
decodeFrom source start end first =
  let dest = byteBlockMake (end - start)
  let prefix = first - start
  let () = byteBlockBlit source start dest 0 prefix
  map
    ((_, written) => fromByteBlockPrefix written dest)
    (decodeRange source dest first end end prefix)

{- | Decodes percent escapes into bytes.

   A malformed escape returns its input byte offset. The input may also
   contain literal UTF-8 text or reserved characters.

   > map B.toArray (decode "a%2Fb+%FF")
   Ok [|97, 47, 98, 43, 255|]
   > decode "a%2"
   Err (MalformedEscape 1) -}
export
decode : String -> Result PercentError Bytes
decode input =
  let source = encodeUtf8 input
  decodeBytesWithin 0 (B.length source) source

{- | Decodes percent escapes and interprets the resulting bytes as UTF-8.

   `InvalidUtf8` is returned when the decoded bytes are not UTF-8 text.

   > decodeString "caf%C3%A9%20%2B"
   Ok "café +"
   > decodeString "%FF"
   Err InvalidUtf8 -}
export
decodeString : String -> Result PercentError String
decodeString input =
  let bytes = encodeUtf8 input
  let size = B.length bytes
  match B.elemIndexWithin 0 size 37 bytes
    None => Ok input
    Some first => do
      decoded <- decodeFrom (lendByteBlockUnsafe bytes) 0 size first
      match decodeUtf8 decoded
        None => Err InvalidUtf8
        Some result => Ok result
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "encodeUtf8" false) (mem "decodeUtf8" false) (mem "lendByteBlockUnsafe" false) (mem "fromByteBlockPrefix" false))))
(DData Public "PercentError" () ((variant "MalformedEscape" (ConPos (TyCon "Int"))) (variant "InvalidUtf8" (ConPos))) ())
(DImpl true "Eq" ((TyCon "PercentError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "MalformedEscape" (PVar "$der$a0")) (PCon "MalformedEscape" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "InvalidUtf8") (PCon "InvalidUtf8")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "PercentError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "MalformedEscape" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MalformedEscape ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "InvalidUtf8") () (ELit (LString "InvalidUtf8")))))))
(DTypeSig false "unreserved" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "unreserved" ((PVar "byte")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "byte") (ELit (LInt 65))) (EBinOp "<=" (EVar "byte") (ELit (LInt 90)))) (EBinOp "&&" (EBinOp ">=" (EVar "byte") (ELit (LInt 97))) (EBinOp "<=" (EVar "byte") (ELit (LInt 122))))) (EBinOp "&&" (EBinOp ">=" (EVar "byte") (ELit (LInt 48))) (EBinOp "<=" (EVar "byte") (ELit (LInt 57))))) (EBinOp "==" (EVar "byte") (ELit (LInt 45)))) (EBinOp "==" (EVar "byte") (ELit (LInt 46)))) (EBinOp "==" (EVar "byte") (ELit (LInt 95)))) (EBinOp "==" (EVar "byte") (ELit (LInt 126)))))
(DTypeSig false "encodedSize" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "encodedSize" ((PVar "source") (PVar "lo") (PVar "hi")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 32))) (EApp (EApp (EApp (EApp (EVar "encodedSizeLeaf") (EVar "source")) (EVar "lo")) (EVar "hi")) (ELit (LInt 0))) (EBlock (DoLet false false (PVar "middle") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EBinOp "+" (EApp (EApp (EApp (EVar "encodedSize") (EVar "source")) (EVar "lo")) (EVar "middle")) (EApp (EApp (EApp (EVar "encodedSize") (EVar "source")) (EVar "middle")) (EVar "hi")))))))
(DTypeSig false "encodedSizeLeaf" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "encodedSizeLeaf" ((PVar "source") (PVar "pos0") (PVar "end") (PVar "size0")) (ELetGroup ((lgb "go" (clause ((PVar "pos") (PVar "size")) (EIf (EBinOp ">=" (EVar "pos") (EVar "end")) (EVar "size") (EBlock (DoLet false false (PVar "width") (EIf (EApp (EVar "unreserved") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "pos")) (EVar "source"))) (ELit (LInt 1)) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EBinOp "+" (EVar "size") (EVar "width"))))))))) (EApp (EApp (EVar "go") (EVar "pos0")) (EVar "size0"))))
(DTypeSig false "hexDigit" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "hexDigit" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 10))) (EBinOp "+" (EVar "n") (ELit (LInt 48))) (EBinOp "+" (EVar "n") (ELit (LInt 55)))))
(DTypeSig false "encodeRange" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "encodeRange" ((PVar "source") (PVar "dest") (PVar "lo0") (PVar "hi0") (PVar "output0")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi") (PVar "output")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 32))) (EApp (EApp (EApp (EApp (EApp (EVar "encodeLeaf") (EVar "source")) (EVar "dest")) (EVar "lo")) (EVar "hi")) (EVar "output")) (EBlock (DoLet false false (PVar "middle") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "go") (EVar "lo")) (EVar "middle")) (EVar "output"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "middle")) (EVar "hi")) (EVar "next")))))))) (EApp (EApp (EApp (EVar "go") (EVar "lo0")) (EVar "hi0")) (EVar "output0"))))
(DTypeSig false "encodeLeaf" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "encodeLeaf" ((PVar "source") (PVar "dest") (PVar "pos0") (PVar "end") (PVar "output0")) (ELetGroup ((lgb "go" (clause ((PVar "pos") (PVar "output")) (EIf (EBinOp ">=" (EVar "pos") (EVar "end")) (EVar "output") (EBlock (DoLet false false (PVar "byte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "pos")) (EVar "source"))) (DoExpr (EIf (EApp (EVar "unreserved") (EVar "byte")) (EBlock (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "output")) (EVar "byte")) (EVar "dest"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EBinOp "+" (EVar "output") (ELit (LInt 1)))))) (EBlock (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "output")) (ELit (LInt 37))) (EVar "dest"))) (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EBinOp "+" (EVar "output") (ELit (LInt 1)))) (EApp (EVar "hexDigit") (EBinOp "/" (EVar "byte") (ELit (LInt 16))))) (EVar "dest"))) (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EBinOp "+" (EVar "output") (ELit (LInt 2)))) (EApp (EVar "hexDigit") (EBinOp "%" (EVar "byte") (ELit (LInt 16))))) (EVar "dest"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EBinOp "+" (EVar "output") (ELit (LInt 3))))))))))))) (EApp (EApp (EVar "go") (EVar "pos0")) (EVar "output0"))))
(DTypeSig false "encodeBlock" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "encodeBlock" ((PVar "source") (PVar "size")) (EBlock (DoLet false false (PVar "dest") (EApp (EVar "byteBlockMake") (EVar "size"))) (DoLet false false PWild (EApp (EApp (EApp (EApp (EApp (EVar "encodeRange") (EVar "source")) (EVar "dest")) (ELit (LInt 0))) (EApp (EVar "byteBlockLength") (EVar "source"))) (ELit (LInt 0)))) (DoExpr (EApp (EVar "byteBlockToString") (EVar "dest")))))
(DTypeSig true "encode" (TyFun (TyCon "Bytes") (TyCon "String")))
(DFunDef false "encode" ((PVar "input")) (EBlock (DoLet false false (PVar "source") (EApp (EVar "lendByteBlockUnsafe") (EVar "input"))) (DoLet false false (PVar "size") (EApp (EApp (EApp (EVar "encodedSize") (EVar "source")) (ELit (LInt 0))) (EApp (EVar "byteBlockLength") (EVar "source")))) (DoExpr (EIf (EBinOp "==" (EVar "size") (EApp (EVar "byteBlockLength") (EVar "source"))) (EApp (EVar "byteBlockToString") (EVar "source")) (EApp (EApp (EVar "encodeBlock") (EVar "source")) (EVar "size"))))))
(DTypeSig true "encodeString" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "encodeString" ((PVar "input")) (EBlock (DoLet false false (PVar "source") (EApp (EVar "byteBlockFromString") (EVar "input"))) (DoLet false false (PVar "size") (EApp (EApp (EApp (EVar "encodedSize") (EVar "source")) (ELit (LInt 0))) (EApp (EVar "byteBlockLength") (EVar "source")))) (DoExpr (EIf (EBinOp "==" (EVar "size") (EApp (EVar "byteBlockLength") (EVar "source"))) (EVar "input") (EApp (EApp (EVar "encodeBlock") (EVar "source")) (EVar "size"))))))
(DTypeSig false "nibble" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "nibble" ((PVar "c")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 48))) (EBinOp "<=" (EVar "c") (ELit (LInt 57)))) (EBinOp "-" (EVar "c") (ELit (LInt 48))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 65))) (EBinOp "<=" (EVar "c") (ELit (LInt 70)))) (EBinOp "-" (EVar "c") (ELit (LInt 55))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 97))) (EBinOp "<=" (EVar "c") (ELit (LInt 102)))) (EBinOp "-" (EVar "c") (ELit (LInt 87))) (EUnOp "-" (ELit (LInt 1)))))))
(DTypeSig false "decodeRange" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "PercentError")) (TyTuple (TyCon "Int") (TyCon "Int"))))))))))
(DFunDef false "decodeRange" ((PVar "source") (PVar "dest") (PVar "pos0") (PVar "boundary0") (PVar "end") (PVar "output0")) (ELetGroup ((lgb "go" (clause ((PVar "pos") (PVar "boundary") (PVar "output")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "boundary") (EVar "pos")) (ELit (LInt 32))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "decodeLeaf") (EVar "source")) (EVar "dest")) (EVar "pos")) (EVar "boundary")) (EVar "end")) (EVar "output")) (EBlock (DoLet false false (PVar "middle") (EBinOp "+" (EVar "pos") (EBinOp "/" (EBinOp "-" (EVar "boundary") (EVar "pos")) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "go") (EVar "pos")) (EVar "middle")) (EVar "output"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "next") (PVar "written")) () (EApp (EApp (EApp (EVar "go") (EVar "next")) (EVar "boundary")) (EVar "written")))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "pos0")) (EVar "boundary0")) (EVar "output0"))))
(DTypeSig false "decodeLeaf" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "PercentError")) (TyTuple (TyCon "Int") (TyCon "Int"))))))))))
(DFunDef false "decodeLeaf" ((PVar "source") (PVar "dest") (PVar "pos0") (PVar "boundary") (PVar "end") (PVar "output0")) (ELetGroup ((lgb "go" (clause ((PVar "pos") (PVar "output")) (EIf (EBinOp ">=" (EVar "pos") (EVar "boundary")) (EApp (EVar "Ok") (ETuple (EVar "pos") (EVar "output"))) (EBlock (DoLet false false (PVar "byte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "pos")) (EVar "source"))) (DoExpr (EIf (EBinOp "/=" (EVar "byte") (ELit (LInt 37))) (EBlock (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "output")) (EVar "byte")) (EVar "dest"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EBinOp "+" (EVar "output") (ELit (LInt 1)))))) (EIf (EBinOp "<" (EBinOp "-" (EVar "end") (EVar "pos")) (ELit (LInt 3))) (EApp (EVar "Err") (EApp (EVar "MalformedEscape") (EVar "pos"))) (EBlock (DoLet false false (PVar "high") (EApp (EVar "nibble") (EApp (EApp (EVar "byteBlockGetUnsafe") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "source")))) (DoLet false false (PVar "low") (EApp (EVar "nibble") (EApp (EApp (EVar "byteBlockGetUnsafe") (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (EVar "source")))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "high") (ELit (LInt 0))) (EBinOp "<" (EVar "low") (ELit (LInt 0)))) (EApp (EVar "Err") (EApp (EVar "MalformedEscape") (EVar "pos"))) (EBlock (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "output")) (EBinOp "+" (EBinOp "*" (EVar "high") (ELit (LInt 16))) (EVar "low"))) (EVar "dest"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "pos") (ELit (LInt 3)))) (EBinOp "+" (EVar "output") (ELit (LInt 1))))))))))))))))) (EApp (EApp (EVar "go") (EVar "pos0")) (EVar "output0"))))
(DTypeSig true "decodeBytesWithin" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Result") (TyCon "PercentError")) (TyCon "Bytes"))))))
(DFunDef false "decodeBytesWithin" ((PVar "lo") (PVar "hi") (PVar "input")) (EBlock (DoLet false false (PVar "source") (EApp (EVar "lendByteBlockUnsafe") (EVar "input"))) (DoLet false false (PVar "size") (EApp (EVar "byteBlockLength") (EVar "source"))) (DoLet false false (PVar "start") (EIf (EBinOp "<" (EVar "lo") (ELit (LInt 0))) (ELit (LInt 0)) (EApp (EApp (EVar "min") (EVar "lo")) (EVar "size")))) (DoLet false false (PVar "end") (EIf (EBinOp "<" (EVar "hi") (EVar "start")) (EVar "start") (EApp (EApp (EVar "min") (EVar "hi")) (EVar "size")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "B.elemIndexWithin") (EVar "start")) (EVar "end")) (ELit (LInt 37))) (EVar "input")) (arm (PCon "None") () (EIf (EBinOp "&&" (EBinOp "==" (EVar "start") (ELit (LInt 0))) (EBinOp "==" (EVar "end") (EVar "size"))) (EApp (EVar "Ok") (EVar "input")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "B.sliceClamped") (EVar "start")) (EVar "end")) (EVar "input"))))) (arm (PCon "Some" (PVar "first")) () (EApp (EApp (EApp (EApp (EVar "decodeFrom") (EVar "source")) (EVar "start")) (EVar "end")) (EVar "first")))))))
(DTypeSig false "decodeFrom" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "PercentError")) (TyCon "Bytes")))))))
(DFunDef false "decodeFrom" ((PVar "source") (PVar "start") (PVar "end") (PVar "first")) (EBlock (DoLet false false (PVar "dest") (EApp (EVar "byteBlockMake") (EBinOp "-" (EVar "end") (EVar "start")))) (DoLet false false (PVar "prefix") (EBinOp "-" (EVar "first") (EVar "start"))) (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EApp (EApp (EVar "byteBlockBlit") (EVar "source")) (EVar "start")) (EVar "dest")) (ELit (LInt 0))) (EVar "prefix"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "written"))) (EApp (EApp (EVar "fromByteBlockPrefix") (EVar "written")) (EVar "dest")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "decodeRange") (EVar "source")) (EVar "dest")) (EVar "first")) (EVar "end")) (EVar "end")) (EVar "prefix"))))))
(DTypeSig true "decode" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "PercentError")) (TyCon "Bytes"))))
(DFunDef false "decode" ((PVar "input")) (EBlock (DoLet false false (PVar "source") (EApp (EVar "encodeUtf8") (EVar "input"))) (DoExpr (EApp (EApp (EApp (EVar "decodeBytesWithin") (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "source"))) (EVar "source")))))
(DTypeSig true "decodeString" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "PercentError")) (TyCon "String"))))
(DFunDef false "decodeString" ((PVar "input")) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EVar "input"))) (DoLet false false (PVar "size") (EApp (EVar "B.length") (EVar "bytes"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "B.elemIndexWithin") (ELit (LInt 0))) (EVar "size")) (ELit (LInt 37))) (EVar "bytes")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "input"))) (arm (PCon "Some" (PVar "first")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "decodeFrom") (EApp (EVar "lendByteBlockUnsafe") (EVar "bytes"))) (ELit (LInt 0))) (EVar "size")) (EVar "first"))) (ELam ((PVar "decoded")) (EMatch (EApp (EVar "decodeUtf8") (EVar "decoded")) (arm (PCon "None") () (EApp (EVar "Err") (EVar "InvalidUtf8"))) (arm (PCon "Some" (PVar "result")) () (EApp (EVar "Ok") (EVar "result")))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "encodeUtf8" false) (mem "decodeUtf8" false) (mem "lendByteBlockUnsafe" false) (mem "fromByteBlockPrefix" false))))
(DData Public "PercentError" () ((variant "MalformedEscape" (ConPos (TyCon "Int"))) (variant "InvalidUtf8" (ConPos))) ())
(DImpl true "Eq" ((TyCon "PercentError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "MalformedEscape" (PVar "$der$a0")) (PCon "MalformedEscape" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "InvalidUtf8") (PCon "InvalidUtf8")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "PercentError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "MalformedEscape" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MalformedEscape ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "InvalidUtf8") () (ELit (LString "InvalidUtf8")))))))
(DTypeSig false "unreserved" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "unreserved" ((PVar "byte")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "byte") (ELit (LInt 65))) (EBinOp "<=" (EVar "byte") (ELit (LInt 90)))) (EBinOp "&&" (EBinOp ">=" (EVar "byte") (ELit (LInt 97))) (EBinOp "<=" (EVar "byte") (ELit (LInt 122))))) (EBinOp "&&" (EBinOp ">=" (EVar "byte") (ELit (LInt 48))) (EBinOp "<=" (EVar "byte") (ELit (LInt 57))))) (EBinOp "==" (EVar "byte") (ELit (LInt 45)))) (EBinOp "==" (EVar "byte") (ELit (LInt 46)))) (EBinOp "==" (EVar "byte") (ELit (LInt 95)))) (EBinOp "==" (EVar "byte") (ELit (LInt 126)))))
(DTypeSig false "encodedSize" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "encodedSize" ((PVar "source") (PVar "lo") (PVar "hi")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 32))) (EApp (EApp (EApp (EApp (EVar "encodedSizeLeaf") (EVar "source")) (EVar "lo")) (EVar "hi")) (ELit (LInt 0))) (EBlock (DoLet false false (PVar "middle") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EBinOp "+" (EApp (EApp (EApp (EVar "encodedSize") (EVar "source")) (EVar "lo")) (EVar "middle")) (EApp (EApp (EApp (EVar "encodedSize") (EVar "source")) (EVar "middle")) (EVar "hi")))))))
(DTypeSig false "encodedSizeLeaf" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "encodedSizeLeaf" ((PVar "source") (PVar "pos0") (PVar "end") (PVar "size0")) (ELetGroup ((lgb "go" (clause ((PVar "pos") (PVar "size")) (EIf (EBinOp ">=" (EVar "pos") (EVar "end")) (EVar "size") (EBlock (DoLet false false (PVar "width") (EIf (EApp (EVar "unreserved") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "pos")) (EVar "source"))) (ELit (LInt 1)) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EBinOp "+" (EVar "size") (EVar "width"))))))))) (EApp (EApp (EVar "go") (EVar "pos0")) (EVar "size0"))))
(DTypeSig false "hexDigit" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "hexDigit" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 10))) (EBinOp "+" (EVar "n") (ELit (LInt 48))) (EBinOp "+" (EVar "n") (ELit (LInt 55)))))
(DTypeSig false "encodeRange" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "encodeRange" ((PVar "source") (PVar "dest") (PVar "lo0") (PVar "hi0") (PVar "output0")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi") (PVar "output")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 32))) (EApp (EApp (EApp (EApp (EApp (EVar "encodeLeaf") (EVar "source")) (EVar "dest")) (EVar "lo")) (EVar "hi")) (EVar "output")) (EBlock (DoLet false false (PVar "middle") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "go") (EVar "lo")) (EVar "middle")) (EVar "output"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "middle")) (EVar "hi")) (EVar "next")))))))) (EApp (EApp (EApp (EVar "go") (EVar "lo0")) (EVar "hi0")) (EVar "output0"))))
(DTypeSig false "encodeLeaf" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "encodeLeaf" ((PVar "source") (PVar "dest") (PVar "pos0") (PVar "end") (PVar "output0")) (ELetGroup ((lgb "go" (clause ((PVar "pos") (PVar "output")) (EIf (EBinOp ">=" (EVar "pos") (EVar "end")) (EVar "output") (EBlock (DoLet false false (PVar "byte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "pos")) (EVar "source"))) (DoExpr (EIf (EApp (EVar "unreserved") (EVar "byte")) (EBlock (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "output")) (EVar "byte")) (EVar "dest"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EBinOp "+" (EVar "output") (ELit (LInt 1)))))) (EBlock (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "output")) (ELit (LInt 37))) (EVar "dest"))) (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EBinOp "+" (EVar "output") (ELit (LInt 1)))) (EApp (EVar "hexDigit") (EBinOp "/" (EVar "byte") (ELit (LInt 16))))) (EVar "dest"))) (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EBinOp "+" (EVar "output") (ELit (LInt 2)))) (EApp (EVar "hexDigit") (EBinOp "%" (EVar "byte") (ELit (LInt 16))))) (EVar "dest"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EBinOp "+" (EVar "output") (ELit (LInt 3))))))))))))) (EApp (EApp (EVar "go") (EVar "pos0")) (EVar "output0"))))
(DTypeSig false "encodeBlock" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "encodeBlock" ((PVar "source") (PVar "size")) (EBlock (DoLet false false (PVar "dest") (EApp (EVar "byteBlockMake") (EVar "size"))) (DoLet false false PWild (EApp (EApp (EApp (EApp (EApp (EVar "encodeRange") (EVar "source")) (EVar "dest")) (ELit (LInt 0))) (EApp (EVar "byteBlockLength") (EVar "source"))) (ELit (LInt 0)))) (DoExpr (EApp (EVar "byteBlockToString") (EVar "dest")))))
(DTypeSig true "encode" (TyFun (TyCon "Bytes") (TyCon "String")))
(DFunDef false "encode" ((PVar "input")) (EBlock (DoLet false false (PVar "source") (EApp (EVar "lendByteBlockUnsafe") (EVar "input"))) (DoLet false false (PVar "size") (EApp (EApp (EApp (EVar "encodedSize") (EVar "source")) (ELit (LInt 0))) (EApp (EVar "byteBlockLength") (EVar "source")))) (DoExpr (EIf (EBinOp "==" (EVar "size") (EApp (EVar "byteBlockLength") (EVar "source"))) (EApp (EVar "byteBlockToString") (EVar "source")) (EApp (EApp (EVar "encodeBlock") (EVar "source")) (EVar "size"))))))
(DTypeSig true "encodeString" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "encodeString" ((PVar "input")) (EBlock (DoLet false false (PVar "source") (EApp (EVar "byteBlockFromString") (EVar "input"))) (DoLet false false (PVar "size") (EApp (EApp (EApp (EVar "encodedSize") (EVar "source")) (ELit (LInt 0))) (EApp (EVar "byteBlockLength") (EVar "source")))) (DoExpr (EIf (EBinOp "==" (EVar "size") (EApp (EVar "byteBlockLength") (EVar "source"))) (EVar "input") (EApp (EApp (EVar "encodeBlock") (EVar "source")) (EVar "size"))))))
(DTypeSig false "nibble" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "nibble" ((PVar "c")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 48))) (EBinOp "<=" (EVar "c") (ELit (LInt 57)))) (EBinOp "-" (EVar "c") (ELit (LInt 48))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 65))) (EBinOp "<=" (EVar "c") (ELit (LInt 70)))) (EBinOp "-" (EVar "c") (ELit (LInt 55))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 97))) (EBinOp "<=" (EVar "c") (ELit (LInt 102)))) (EBinOp "-" (EVar "c") (ELit (LInt 87))) (EUnOp "-" (ELit (LInt 1)))))))
(DTypeSig false "decodeRange" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "PercentError")) (TyTuple (TyCon "Int") (TyCon "Int"))))))))))
(DFunDef false "decodeRange" ((PVar "source") (PVar "dest") (PVar "pos0") (PVar "boundary0") (PVar "end") (PVar "output0")) (ELetGroup ((lgb "go" (clause ((PVar "pos") (PVar "boundary") (PVar "output")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "boundary") (EVar "pos")) (ELit (LInt 32))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "decodeLeaf") (EVar "source")) (EVar "dest")) (EVar "pos")) (EVar "boundary")) (EVar "end")) (EVar "output")) (EBlock (DoLet false false (PVar "middle") (EBinOp "+" (EVar "pos") (EBinOp "/" (EBinOp "-" (EVar "boundary") (EVar "pos")) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "go") (EVar "pos")) (EVar "middle")) (EVar "output"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "next") (PVar "written")) () (EApp (EApp (EApp (EVar "go") (EVar "next")) (EVar "boundary")) (EVar "written")))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "pos0")) (EVar "boundary0")) (EVar "output0"))))
(DTypeSig false "decodeLeaf" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "PercentError")) (TyTuple (TyCon "Int") (TyCon "Int"))))))))))
(DFunDef false "decodeLeaf" ((PVar "source") (PVar "dest") (PVar "pos0") (PVar "boundary") (PVar "end") (PVar "output0")) (ELetGroup ((lgb "go" (clause ((PVar "pos") (PVar "output")) (EIf (EBinOp ">=" (EVar "pos") (EVar "boundary")) (EApp (EVar "Ok") (ETuple (EVar "pos") (EVar "output"))) (EBlock (DoLet false false (PVar "byte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "pos")) (EVar "source"))) (DoExpr (EIf (EBinOp "/=" (EVar "byte") (ELit (LInt 37))) (EBlock (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "output")) (EVar "byte")) (EVar "dest"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EBinOp "+" (EVar "output") (ELit (LInt 1)))))) (EIf (EBinOp "<" (EBinOp "-" (EVar "end") (EVar "pos")) (ELit (LInt 3))) (EApp (EVar "Err") (EApp (EVar "MalformedEscape") (EVar "pos"))) (EBlock (DoLet false false (PVar "high") (EApp (EVar "nibble") (EApp (EApp (EVar "byteBlockGetUnsafe") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "source")))) (DoLet false false (PVar "low") (EApp (EVar "nibble") (EApp (EApp (EVar "byteBlockGetUnsafe") (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (EVar "source")))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "high") (ELit (LInt 0))) (EBinOp "<" (EVar "low") (ELit (LInt 0)))) (EApp (EVar "Err") (EApp (EVar "MalformedEscape") (EVar "pos"))) (EBlock (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "output")) (EBinOp "+" (EBinOp "*" (EVar "high") (ELit (LInt 16))) (EVar "low"))) (EVar "dest"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "pos") (ELit (LInt 3)))) (EBinOp "+" (EVar "output") (ELit (LInt 1))))))))))))))))) (EApp (EApp (EVar "go") (EVar "pos0")) (EVar "output0"))))
(DTypeSig true "decodeBytesWithin" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Result") (TyCon "PercentError")) (TyCon "Bytes"))))))
(DFunDef false "decodeBytesWithin" ((PVar "lo") (PVar "hi") (PVar "input")) (EBlock (DoLet false false (PVar "source") (EApp (EVar "lendByteBlockUnsafe") (EVar "input"))) (DoLet false false (PVar "size") (EApp (EVar "byteBlockLength") (EVar "source"))) (DoLet false false (PVar "start") (EIf (EBinOp "<" (EVar "lo") (ELit (LInt 0))) (ELit (LInt 0)) (EApp (EApp (EMethodRef "min") (EVar "lo")) (EVar "size")))) (DoLet false false (PVar "end") (EIf (EBinOp "<" (EVar "hi") (EVar "start")) (EVar "start") (EApp (EApp (EMethodRef "min") (EVar "hi")) (EVar "size")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "B.elemIndexWithin") (EVar "start")) (EVar "end")) (ELit (LInt 37))) (EVar "input")) (arm (PCon "None") () (EIf (EBinOp "&&" (EBinOp "==" (EVar "start") (ELit (LInt 0))) (EBinOp "==" (EVar "end") (EVar "size"))) (EApp (EVar "Ok") (EVar "input")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "B.sliceClamped") (EVar "start")) (EVar "end")) (EVar "input"))))) (arm (PCon "Some" (PVar "first")) () (EApp (EApp (EApp (EApp (EVar "decodeFrom") (EVar "source")) (EVar "start")) (EVar "end")) (EVar "first")))))))
(DTypeSig false "decodeFrom" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "PercentError")) (TyCon "Bytes")))))))
(DFunDef false "decodeFrom" ((PVar "source") (PVar "start") (PVar "end") (PVar "first")) (EBlock (DoLet false false (PVar "dest") (EApp (EVar "byteBlockMake") (EBinOp "-" (EVar "end") (EVar "start")))) (DoLet false false (PVar "prefix") (EBinOp "-" (EVar "first") (EVar "start"))) (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EApp (EApp (EVar "byteBlockBlit") (EVar "source")) (EVar "start")) (EVar "dest")) (ELit (LInt 0))) (EVar "prefix"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "written"))) (EApp (EApp (EVar "fromByteBlockPrefix") (EVar "written")) (EVar "dest")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "decodeRange") (EVar "source")) (EVar "dest")) (EVar "first")) (EVar "end")) (EVar "end")) (EVar "prefix"))))))
(DTypeSig true "decode" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "PercentError")) (TyCon "Bytes"))))
(DFunDef false "decode" ((PVar "input")) (EBlock (DoLet false false (PVar "source") (EApp (EVar "encodeUtf8") (EVar "input"))) (DoExpr (EApp (EApp (EApp (EVar "decodeBytesWithin") (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "source"))) (EVar "source")))))
(DTypeSig true "decodeString" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "PercentError")) (TyCon "String"))))
(DFunDef false "decodeString" ((PVar "input")) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EVar "input"))) (DoLet false false (PVar "size") (EApp (EVar "B.length") (EVar "bytes"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "B.elemIndexWithin") (ELit (LInt 0))) (EVar "size")) (ELit (LInt 37))) (EVar "bytes")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "input"))) (arm (PCon "Some" (PVar "first")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "decodeFrom") (EApp (EVar "lendByteBlockUnsafe") (EVar "bytes"))) (ELit (LInt 0))) (EVar "size")) (EVar "first"))) (ELam ((PVar "decoded")) (EMatch (EApp (EVar "decodeUtf8") (EVar "decoded")) (arm (PCon "None") () (EApp (EVar "Err") (EVar "InvalidUtf8"))) (arm (PCon "Some" (PVar "result")) () (EApp (EVar "Ok") (EVar "result")))))))))))
