# META
source_lines=292
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/index_wire.mdk — values as bytes, for a file one process writes and
-- another reads.
--
-- A writer appends integers, texts and what is built from them; a reader takes them
-- back in the order they were written.  An integer is a variable-length quantity.
-- A text is a number, and the texts themselves follow the numbers as one block, a
-- line each: a reader decodes them all at once.  So a text with a line break in it
-- cannot be written, and `written` gives None for a writer that was given one.
--
-- A reader that runs past its bytes, or meets what no writer wrote, has `failed`,
-- and answers zeros and empty texts from then on.  A caller reads a whole value and
-- asks once at the end; nothing read from a failed reader is to be used.

import byte_builder as Builder
import bytes as Bytes
import hash_map.{HashMap, get as hmGet, insertInPlace as hmSet, new as hmNew}
import list.{reverse}
import string.{contains, join, split}
import u8 as U8

-- # Writing

-- [wrTexts] numbers the texts written so far and [wrOrder] has them, the last
-- first.  [wrPlain] says that none of them has a line break.
export data Writer = Writer {
  wrOut : Builder.Builder,
  wrTexts : HashMap String Int,
  wrOrder : Ref (List String),
  wrCount : Ref Int,
  wrPlain : Ref Bool,
}

export
newWriter : Unit -> Writer
newWriter () = Writer {
  wrOut = Builder.new (),
  wrTexts = hmNew (),
  wrOrder = Ref [],
  wrCount = Ref 0,
  wrPlain = Ref True,
}

-- What was written: how many bytes the numbers take and how many texts there
-- are, the numbers, and the texts.  None when a text had a line break.
export
written : Writer -> Option Bytes.Bytes
written w =
  if not !w.wrPlain then
    None
  else
    let numbers = Builder.buildBytes w.wrOut
    let whole = Builder.new ()
    emitNatural (Bytes.length numbers) whole
    emitNatural !w.wrCount whole
    Builder.emitBytes numbers whole
    Builder.emitBytes (Bytes.encodeUtf8 (join "\n" (reverse !w.wrOrder))) whole
    Some (Builder.buildBytes whole)

-- A number that is not negative: seven bits to a byte, the low ones first, and the
-- high bit of a byte says another follows.
emitNatural : Int -> Builder.Builder -> Unit
emitNatural n out =
  if n < 128 then
    Builder.emitU8 (U8.truncate n) out
  else
    Builder.emitU8 (U8.truncate (bitOr (bitAnd n 127) 128)) out
    emitNatural (shiftRight n 7) out

export
putNatural : Int -> Writer -> Unit
putNatural n w = emitNatural n w.wrOut

-- Any integer whose double is one.
export
putInt : Int -> Writer -> Unit
putInt n w = putNatural (if n < 0 then (0 - n) * 2 - 1 else n * 2) w

export
putBool : Bool -> Writer -> Unit
putBool b w = putNatural (if b then 1 else 0) w

export
putText : String -> Writer -> Unit
putText text w = match hmGet text w.wrTexts
  Some n => putNatural n w
  None =>
    let n = !w.wrCount
    hmSet text n w.wrTexts
    w.wrOrder := text :: !w.wrOrder
    w.wrCount := n + 1
    if contains "\n" text then w.wrPlain := False
    putNatural n w

export
putList : (a -> Writer -> Unit) -> List a -> Writer -> Unit
putList put items w =
  putNatural (length items) w
  each (item => put item w) items

export
putOption : (a -> Writer -> Unit) -> Option a -> Writer -> Unit
putOption _ None w = putBool False w
putOption put (Some item) w =
  putBool True w
  put item w

export
putInts : Array Int -> Writer -> Unit
putInts items w =
  let n = arrayLength items
  putNatural n w
  let go i =
    if i < n then
      putInt (arrayGetUnsafe i items) w
      go (i + 1)
  go 0

export
putTexts : Array String -> Writer -> Unit
putTexts items w =
  let n = arrayLength items
  putNatural n w
  let go i =
    if i < n then
      putText (arrayGetUnsafe i items) w
      go (i + 1)
  go 0

-- # Reading

-- The numbers are the bytes of [rdBytes] from [rdAt] to [rdEnd].
export data Reader = Reader {
  rdBytes : ByteBlock,
  rdAt : Ref Int,
  rdEnd : Ref Int,
  rdFailed : Ref Bool,
  rdTexts : Ref (Array String),
}

-- A reader of what `written` gave.
export
newReader : Bytes.Bytes -> Reader
newReader bytes =
  let whole = Bytes.length bytes
  let r = Reader {
    rdBytes = Bytes.lendByteBlockUnsafe bytes,
    rdAt = Ref 0,
    rdEnd = Ref whole,
    rdFailed = Ref False,
    rdTexts = Ref [||],
  }
  let size = getNatural r
  let count = getNatural r
  let from = !r.rdAt + size
  if failed r || from > whole then
    refuse r
  else match Bytes.decodeUtf8 (Bytes.drop from bytes)
    None => refuse r
    Some block =>
      let texts = if count == 0 then [||] else arrayFromList (split "\n" block)
      if arrayLength texts == count && (count > 0 || block == "") then
        r.rdEnd := from
        r.rdTexts := texts
      else
        refuse r
  r

-- Whether the reader has met bytes no writer wrote.
export
failed : Reader -> Bool
failed r = !r.rdFailed

-- Whether every number has been read, and none of them wrongly.
export
finished : Reader -> Bool
finished r = not !r.rdFailed && !r.rdAt == !r.rdEnd

remaining : Reader -> Int
remaining r = !r.rdEnd - !r.rdAt

-- Say that the bytes are not what a writer wrote: a caller read a number that
-- stands for nothing.
export
refuse : Reader -> Unit
refuse r =
  r.rdFailed := True
  r.rdAt := !r.rdEnd

getByte : Reader -> Int
getByte r =
  let at = !r.rdAt
  if at < !r.rdEnd then
    r.rdAt := at + 1
    byteBlockGetUnsafe at r.rdBytes
  else
    refuse r
    0

export
getNatural : Reader -> Int
getNatural r = go 0 0
  where
    go shift acc =
      let b = getByte r
      let total = acc + shiftLeft (bitAnd b 127) shift
      if b < 128 then
        total
      else if shift >= 56 then
        refuse r
        0
      else
        go (shift + 7) total

export
getInt : Reader -> Int
getInt r =
  let n = getNatural r
  if bitAnd n 1 == 0 then n / 2 else 0 - (n + 1) / 2

export
getBool : Reader -> Bool
getBool r = match getNatural r
  0 => False
  1 => True
  _ =>
    refuse r
    False

export
getText : Reader -> String
getText r =
  let n = getNatural r
  if n >= 0 && n < arrayLength !r.rdTexts then
    arrayGetUnsafe n !r.rdTexts
  else
    refuse r
    ""

-- A count the bytes left can hold: each item is a byte at least.
export
getCount : Reader -> Int
getCount r =
  let n = getNatural r
  if n < 0 || n > remaining r then
    refuse r
    0
  else
    n

export
getList : (Reader -> a) -> Reader -> List a
getList get r = go (getCount r) []
  where
    go n held =
      if n <= 0 || failed r then
        reverse held
      else
        let item = get r
        go (n - 1) (item :: held)

export
getOption : (Reader -> a) -> Reader -> Option a
getOption get r =
  if getBool r then
    let item = get r
    Some item
  else
    None

export
getInts : Reader -> Array Int
getInts r =
  let n = getCount r
  let items = arrayMake n 0
  let go i =
    if i < n then
      arraySetUnsafe i (getInt r) items
      go (i + 1)
  go 0
  items

export
getTexts : Reader -> Array String
getTexts r =
  let n = getCount r
  let items = arrayMake n ""
  let go i =
    if i < n then
      arraySetUnsafe i (getText r) items
      go (i + 1)
  go 0
  items
# DESUGAR
(DUse false (UseAlias ("byte_builder") "Builder"))
(DUse false (UseAlias ("bytes") "Bytes"))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "join" false) (mem "split" false))))
(DUse false (UseAlias ("u8") "U8"))
(DData Abstract "Writer" () ((variant "Writer" (ConNamed (field "wrOut" (TyCon "Builder.Builder")) (field "wrTexts" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Int"))) (field "wrOrder" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "wrCount" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "wrPlain" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DTypeSig true "newWriter" (TyFun (TyCon "Unit") (TyCon "Writer")))
(DFunDef false "newWriter" ((PLit LUnit)) (ERecordCreate "Writer" ((fa "wrOut" (EApp (EVar "Builder.new") (ELit LUnit))) (fa "wrTexts" (EApp (EVar "hmNew") (ELit LUnit))) (fa "wrOrder" (EApp (EVar "Ref") (EListLit))) (fa "wrCount" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "wrPlain" (EApp (EVar "Ref") (EVar "True"))))))
(DTypeSig true "written" (TyFun (TyCon "Writer") (TyApp (TyCon "Option") (TyCon "Bytes.Bytes"))))
(DFunDef false "written" ((PVar "w")) (EIf (EApp (EVar "not") (EUnOp "!" (EFieldAccess (EVar "w") "wrPlain"))) (EVar "None") (EBlock (DoLet false false (PVar "numbers") (EApp (EVar "Builder.buildBytes") (EFieldAccess (EVar "w") "wrOut"))) (DoLet false false (PVar "whole") (EApp (EVar "Builder.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "emitNatural") (EApp (EVar "Bytes.length") (EVar "numbers"))) (EVar "whole"))) (DoExpr (EApp (EApp (EVar "emitNatural") (EUnOp "!" (EFieldAccess (EVar "w") "wrCount"))) (EVar "whole"))) (DoExpr (EApp (EApp (EVar "Builder.emitBytes") (EVar "numbers")) (EVar "whole"))) (DoExpr (EApp (EApp (EVar "Builder.emitBytes") (EApp (EVar "Bytes.encodeUtf8") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "w") "wrOrder")))))) (EVar "whole"))) (DoExpr (EApp (EVar "Some") (EApp (EVar "Builder.buildBytes") (EVar "whole")))))))
(DTypeSig false "emitNatural" (TyFun (TyCon "Int") (TyFun (TyCon "Builder.Builder") (TyCon "Unit"))))
(DFunDef false "emitNatural" ((PVar "n") (PVar "out")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 128))) (EApp (EApp (EVar "Builder.emitU8") (EApp (EVar "U8.truncate") (EVar "n"))) (EVar "out")) (EBlock (DoExpr (EApp (EApp (EVar "Builder.emitU8") (EApp (EVar "U8.truncate") (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "bitAnd") (EVar "n")) (ELit (LInt 127)))) (ELit (LInt 128))))) (EVar "out"))) (DoExpr (EApp (EApp (EVar "emitNatural") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 7)))) (EVar "out"))))))
(DTypeSig true "putNatural" (TyFun (TyCon "Int") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putNatural" ((PVar "n") (PVar "w")) (EApp (EApp (EVar "emitNatural") (EVar "n")) (EFieldAccess (EVar "w") "wrOut")))
(DTypeSig true "putInt" (TyFun (TyCon "Int") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putInt" ((PVar "n") (PVar "w")) (EApp (EApp (EVar "putNatural") (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (EBinOp "*" (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (ELit (LInt 2))) (ELit (LInt 1))) (EBinOp "*" (EVar "n") (ELit (LInt 2))))) (EVar "w")))
(DTypeSig true "putBool" (TyFun (TyCon "Bool") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putBool" ((PVar "b") (PVar "w")) (EApp (EApp (EVar "putNatural") (EIf (EVar "b") (ELit (LInt 1)) (ELit (LInt 0)))) (EVar "w")))
(DTypeSig true "putText" (TyFun (TyCon "String") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putText" ((PVar "text") (PVar "w")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "text")) (EFieldAccess (EVar "w") "wrTexts")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EVar "putNatural") (EVar "n")) (EVar "w"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "n") (EUnOp "!" (EFieldAccess (EVar "w") "wrCount"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "text")) (EVar "n")) (EFieldAccess (EVar "w") "wrTexts"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "wrOrder")) (EBinOp "::" (EVar "text") (EUnOp "!" (EFieldAccess (EVar "w") "wrOrder"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "wrCount")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoExpr (EIf (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "text")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "wrPlain")) (EVar "False")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "putNatural") (EVar "n")) (EVar "w")))))))
(DTypeSig true "putList" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "Writer") (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Writer") (TyCon "Unit")))))
(DFunDef false "putList" ((PVar "put") (PVar "items") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (EApp (EVar "length") (EVar "items"))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "item")) (EApp (EApp (EVar "put") (EVar "item")) (EVar "w")))) (EVar "items")))))
(DTypeSig true "putOption" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "Writer") (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyFun (TyCon "Writer") (TyCon "Unit")))))
(DFunDef false "putOption" (PWild (PCon "None") (PVar "w")) (EApp (EApp (EVar "putBool") (EVar "False")) (EVar "w")))
(DFunDef false "putOption" ((PVar "put") (PCon "Some" (PVar "item")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putBool") (EVar "True")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "put") (EVar "item")) (EVar "w")))))
(DTypeSig true "putInts" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putInts" ((PVar "items") (PVar "w")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "items"))) (DoExpr (EApp (EApp (EVar "putNatural") (EVar "n")) (EVar "w"))) (DoLet false true (PVar "go") (ELam ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "putInt") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "items"))) (EVar "w"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit LUnit)))) (DoExpr (EApp (EVar "go") (ELit (LInt 0))))))
(DTypeSig true "putTexts" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putTexts" ((PVar "items") (PVar "w")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "items"))) (DoExpr (EApp (EApp (EVar "putNatural") (EVar "n")) (EVar "w"))) (DoLet false true (PVar "go") (ELam ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "items"))) (EVar "w"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit LUnit)))) (DoExpr (EApp (EVar "go") (ELit (LInt 0))))))
(DData Abstract "Reader" () ((variant "Reader" (ConNamed (field "rdBytes" (TyCon "ByteBlock")) (field "rdAt" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "rdEnd" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "rdFailed" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "rdTexts" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyCon "String"))))))) ())
(DTypeSig true "newReader" (TyFun (TyCon "Bytes.Bytes") (TyCon "Reader")))
(DFunDef false "newReader" ((PVar "bytes")) (EBlock (DoLet false false (PVar "whole") (EApp (EVar "Bytes.length") (EVar "bytes"))) (DoLet false false (PVar "r") (ERecordCreate "Reader" ((fa "rdBytes" (EApp (EVar "Bytes.lendByteBlockUnsafe") (EVar "bytes"))) (fa "rdAt" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "rdEnd" (EApp (EVar "Ref") (EVar "whole"))) (fa "rdFailed" (EApp (EVar "Ref") (EVar "False"))) (fa "rdTexts" (EApp (EVar "Ref") (EArrayLit)))))) (DoLet false false (PVar "size") (EApp (EVar "getNatural") (EVar "r"))) (DoLet false false (PVar "count") (EApp (EVar "getNatural") (EVar "r"))) (DoLet false false (PVar "from") (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "r") "rdAt")) (EVar "size"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "failed") (EVar "r")) (EBinOp ">" (EVar "from") (EVar "whole"))) (EApp (EVar "refuse") (EVar "r")) (EMatch (EApp (EVar "Bytes.decodeUtf8") (EApp (EApp (EVar "Bytes.drop") (EVar "from")) (EVar "bytes"))) (arm (PCon "None") () (EApp (EVar "refuse") (EVar "r"))) (arm (PCon "Some" (PVar "block")) () (EBlock (DoLet false false (PVar "texts") (EIf (EBinOp "==" (EVar "count") (ELit (LInt 0))) (EArrayLit) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "block"))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "texts")) (EVar "count")) (EBinOp "||" (EBinOp ">" (EVar "count") (ELit (LInt 0))) (EBinOp "==" (EVar "block") (ELit (LString ""))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "rdEnd")) (EVar "from"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "rdTexts")) (EVar "texts")))) (EApp (EVar "refuse") (EVar "r"))))))))) (DoExpr (EVar "r"))))
(DTypeSig true "failed" (TyFun (TyCon "Reader") (TyCon "Bool")))
(DFunDef false "failed" ((PVar "r")) (EUnOp "!" (EFieldAccess (EVar "r") "rdFailed")))
(DTypeSig true "finished" (TyFun (TyCon "Reader") (TyCon "Bool")))
(DFunDef false "finished" ((PVar "r")) (EBinOp "&&" (EApp (EVar "not") (EUnOp "!" (EFieldAccess (EVar "r") "rdFailed"))) (EBinOp "==" (EUnOp "!" (EFieldAccess (EVar "r") "rdAt")) (EUnOp "!" (EFieldAccess (EVar "r") "rdEnd")))))
(DTypeSig false "remaining" (TyFun (TyCon "Reader") (TyCon "Int")))
(DFunDef false "remaining" ((PVar "r")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "r") "rdEnd")) (EUnOp "!" (EFieldAccess (EVar "r") "rdAt"))))
(DTypeSig true "refuse" (TyFun (TyCon "Reader") (TyCon "Unit")))
(DFunDef false "refuse" ((PVar "r")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "rdFailed")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "rdAt")) (EUnOp "!" (EFieldAccess (EVar "r") "rdEnd"))))))
(DTypeSig false "getByte" (TyFun (TyCon "Reader") (TyCon "Int")))
(DFunDef false "getByte" ((PVar "r")) (EBlock (DoLet false false (PVar "at") (EUnOp "!" (EFieldAccess (EVar "r") "rdAt"))) (DoExpr (EIf (EBinOp "<" (EVar "at") (EUnOp "!" (EFieldAccess (EVar "r") "rdEnd"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "rdAt")) (EBinOp "+" (EVar "at") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "at")) (EFieldAccess (EVar "r") "rdBytes")))) (EBlock (DoExpr (EApp (EVar "refuse") (EVar "r"))) (DoExpr (ELit (LInt 0))))))))
(DTypeSig true "getNatural" (TyFun (TyCon "Reader") (TyCon "Int")))
(DFunDef false "getNatural" ((PVar "r")) (ELetGroup ((lgb "go" (clause ((PVar "shift") (PVar "acc")) (EBlock (DoLet false false (PVar "b") (EApp (EVar "getByte") (EVar "r"))) (DoLet false false (PVar "total") (EBinOp "+" (EVar "acc") (EApp (EApp (EVar "shiftLeft") (EApp (EApp (EVar "bitAnd") (EVar "b")) (ELit (LInt 127)))) (EVar "shift")))) (DoExpr (EIf (EBinOp "<" (EVar "b") (ELit (LInt 128))) (EVar "total") (EIf (EBinOp ">=" (EVar "shift") (ELit (LInt 56))) (EBlock (DoExpr (EApp (EVar "refuse") (EVar "r"))) (DoExpr (ELit (LInt 0)))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "shift") (ELit (LInt 7)))) (EVar "total"))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig true "getInt" (TyFun (TyCon "Reader") (TyCon "Int")))
(DFunDef false "getInt" ((PVar "r")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "getNatural") (EVar "r"))) (DoExpr (EIf (EBinOp "==" (EApp (EApp (EVar "bitAnd") (EVar "n")) (ELit (LInt 1))) (ELit (LInt 0))) (EBinOp "/" (EVar "n") (ELit (LInt 2))) (EBinOp "-" (ELit (LInt 0)) (EBinOp "/" (EBinOp "+" (EVar "n") (ELit (LInt 1))) (ELit (LInt 2))))))))
(DTypeSig true "getBool" (TyFun (TyCon "Reader") (TyCon "Bool")))
(DFunDef false "getBool" ((PVar "r")) (EMatch (EApp (EVar "getNatural") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "False")) (arm (PLit (LInt 1)) () (EVar "True")) (arm PWild () (EBlock (DoExpr (EApp (EVar "refuse") (EVar "r"))) (DoExpr (EVar "False"))))))
(DTypeSig true "getText" (TyFun (TyCon "Reader") (TyCon "String")))
(DFunDef false "getText" ((PVar "r")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "getNatural") (EVar "r"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (EApp (EVar "arrayLength") (EUnOp "!" (EFieldAccess (EVar "r") "rdTexts"))))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "n")) (EUnOp "!" (EFieldAccess (EVar "r") "rdTexts"))) (EBlock (DoExpr (EApp (EVar "refuse") (EVar "r"))) (DoExpr (ELit (LString ""))))))))
(DTypeSig true "getCount" (TyFun (TyCon "Reader") (TyCon "Int")))
(DFunDef false "getCount" ((PVar "r")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "getNatural") (EVar "r"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp ">" (EVar "n") (EApp (EVar "remaining") (EVar "r")))) (EBlock (DoExpr (EApp (EVar "refuse") (EVar "r"))) (DoExpr (ELit (LInt 0)))) (EVar "n")))))
(DTypeSig true "getList" (TyFun (TyFun (TyCon "Reader") (TyVar "a")) (TyFun (TyCon "Reader") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "getList" ((PVar "get") (PVar "r")) (ELetGroup ((lgb "go" (clause ((PVar "n") (PVar "held")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "failed") (EVar "r"))) (EApp (EVar "reverse") (EVar "held")) (EBlock (DoLet false false (PVar "item") (EApp (EVar "get") (EVar "r"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EBinOp "::" (EVar "item") (EVar "held"))))))))) (EApp (EApp (EVar "go") (EApp (EVar "getCount") (EVar "r"))) (EListLit))))
(DTypeSig true "getOption" (TyFun (TyFun (TyCon "Reader") (TyVar "a")) (TyFun (TyCon "Reader") (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "getOption" ((PVar "get") (PVar "r")) (EIf (EApp (EVar "getBool") (EVar "r")) (EBlock (DoLet false false (PVar "item") (EApp (EVar "get") (EVar "r"))) (DoExpr (EApp (EVar "Some") (EVar "item")))) (EVar "None")))
(DTypeSig true "getInts" (TyFun (TyCon "Reader") (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "getInts" ((PVar "r")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "getCount") (EVar "r"))) (DoLet false false (PVar "items") (EApp (EApp (EVar "arrayMake") (EVar "n")) (ELit (LInt 0)))) (DoLet false true (PVar "go") (ELam ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "n")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EVar "getInt") (EVar "r"))) (EVar "items"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit LUnit)))) (DoExpr (EApp (EVar "go") (ELit (LInt 0)))) (DoExpr (EVar "items"))))
(DTypeSig true "getTexts" (TyFun (TyCon "Reader") (TyApp (TyCon "Array") (TyCon "String"))))
(DFunDef false "getTexts" ((PVar "r")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "getCount") (EVar "r"))) (DoLet false false (PVar "items") (EApp (EApp (EVar "arrayMake") (EVar "n")) (ELit (LString "")))) (DoLet false true (PVar "go") (ELam ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "n")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EVar "getText") (EVar "r"))) (EVar "items"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit LUnit)))) (DoExpr (EApp (EVar "go") (ELit (LInt 0)))) (DoExpr (EVar "items"))))
# MARK
(DUse false (UseAlias ("byte_builder") "Builder"))
(DUse false (UseAlias ("bytes") "Bytes"))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "join" false) (mem "split" false))))
(DUse false (UseAlias ("u8") "U8"))
(DData Abstract "Writer" () ((variant "Writer" (ConNamed (field "wrOut" (TyCon "Builder.Builder")) (field "wrTexts" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Int"))) (field "wrOrder" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "wrCount" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "wrPlain" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DTypeSig true "newWriter" (TyFun (TyCon "Unit") (TyCon "Writer")))
(DFunDef false "newWriter" ((PLit LUnit)) (ERecordCreate "Writer" ((fa "wrOut" (EApp (EVar "Builder.new") (ELit LUnit))) (fa "wrTexts" (EApp (EVar "hmNew") (ELit LUnit))) (fa "wrOrder" (EApp (EVar "Ref") (EListLit))) (fa "wrCount" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "wrPlain" (EApp (EVar "Ref") (EVar "True"))))))
(DTypeSig true "written" (TyFun (TyCon "Writer") (TyApp (TyCon "Option") (TyCon "Bytes.Bytes"))))
(DFunDef false "written" ((PVar "w")) (EIf (EApp (EVar "not") (EUnOp "!" (EFieldAccess (EVar "w") "wrPlain"))) (EVar "None") (EBlock (DoLet false false (PVar "numbers") (EApp (EVar "Builder.buildBytes") (EFieldAccess (EVar "w") "wrOut"))) (DoLet false false (PVar "whole") (EApp (EVar "Builder.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "emitNatural") (EApp (EVar "Bytes.length") (EVar "numbers"))) (EVar "whole"))) (DoExpr (EApp (EApp (EVar "emitNatural") (EUnOp "!" (EFieldAccess (EVar "w") "wrCount"))) (EVar "whole"))) (DoExpr (EApp (EApp (EVar "Builder.emitBytes") (EVar "numbers")) (EVar "whole"))) (DoExpr (EApp (EApp (EVar "Builder.emitBytes") (EApp (EVar "Bytes.encodeUtf8") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "w") "wrOrder")))))) (EVar "whole"))) (DoExpr (EApp (EVar "Some") (EApp (EVar "Builder.buildBytes") (EVar "whole")))))))
(DTypeSig false "emitNatural" (TyFun (TyCon "Int") (TyFun (TyCon "Builder.Builder") (TyCon "Unit"))))
(DFunDef false "emitNatural" ((PVar "n") (PVar "out")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 128))) (EApp (EApp (EVar "Builder.emitU8") (EApp (EVar "U8.truncate") (EVar "n"))) (EVar "out")) (EBlock (DoExpr (EApp (EApp (EVar "Builder.emitU8") (EApp (EVar "U8.truncate") (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "bitAnd") (EVar "n")) (ELit (LInt 127)))) (ELit (LInt 128))))) (EVar "out"))) (DoExpr (EApp (EApp (EVar "emitNatural") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 7)))) (EVar "out"))))))
(DTypeSig true "putNatural" (TyFun (TyCon "Int") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putNatural" ((PVar "n") (PVar "w")) (EApp (EApp (EVar "emitNatural") (EVar "n")) (EFieldAccess (EVar "w") "wrOut")))
(DTypeSig true "putInt" (TyFun (TyCon "Int") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putInt" ((PVar "n") (PVar "w")) (EApp (EApp (EVar "putNatural") (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (EBinOp "*" (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (ELit (LInt 2))) (ELit (LInt 1))) (EBinOp "*" (EVar "n") (ELit (LInt 2))))) (EVar "w")))
(DTypeSig true "putBool" (TyFun (TyCon "Bool") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putBool" ((PVar "b") (PVar "w")) (EApp (EApp (EVar "putNatural") (EIf (EVar "b") (ELit (LInt 1)) (ELit (LInt 0)))) (EVar "w")))
(DTypeSig true "putText" (TyFun (TyCon "String") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putText" ((PVar "text") (PVar "w")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "text")) (EFieldAccess (EVar "w") "wrTexts")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EVar "putNatural") (EVar "n")) (EVar "w"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "n") (EUnOp "!" (EFieldAccess (EVar "w") "wrCount"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "text")) (EVar "n")) (EFieldAccess (EVar "w") "wrTexts"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "wrOrder")) (EBinOp "::" (EVar "text") (EUnOp "!" (EFieldAccess (EVar "w") "wrOrder"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "wrCount")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoExpr (EIf (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "text")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "wrPlain")) (EVar "False")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "putNatural") (EVar "n")) (EVar "w")))))))
(DTypeSig true "putList" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "Writer") (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Writer") (TyCon "Unit")))))
(DFunDef false "putList" ((PVar "put") (PVar "items") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (EApp (EMethodRef "length") (EVar "items"))) (EVar "w"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "item")) (EApp (EApp (EVar "put") (EVar "item")) (EVar "w")))) (EVar "items")))))
(DTypeSig true "putOption" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "Writer") (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyFun (TyCon "Writer") (TyCon "Unit")))))
(DFunDef false "putOption" (PWild (PCon "None") (PVar "w")) (EApp (EApp (EVar "putBool") (EVar "False")) (EVar "w")))
(DFunDef false "putOption" ((PVar "put") (PCon "Some" (PVar "item")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putBool") (EVar "True")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "put") (EVar "item")) (EVar "w")))))
(DTypeSig true "putInts" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putInts" ((PVar "items") (PVar "w")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "items"))) (DoExpr (EApp (EApp (EVar "putNatural") (EVar "n")) (EVar "w"))) (DoLet false true (PVar "go") (ELam ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "putInt") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "items"))) (EVar "w"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit LUnit)))) (DoExpr (EApp (EVar "go") (ELit (LInt 0))))))
(DTypeSig true "putTexts" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putTexts" ((PVar "items") (PVar "w")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "items"))) (DoExpr (EApp (EApp (EVar "putNatural") (EVar "n")) (EVar "w"))) (DoLet false true (PVar "go") (ELam ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "items"))) (EVar "w"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit LUnit)))) (DoExpr (EApp (EVar "go") (ELit (LInt 0))))))
(DData Abstract "Reader" () ((variant "Reader" (ConNamed (field "rdBytes" (TyCon "ByteBlock")) (field "rdAt" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "rdEnd" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "rdFailed" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "rdTexts" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyCon "String"))))))) ())
(DTypeSig true "newReader" (TyFun (TyCon "Bytes.Bytes") (TyCon "Reader")))
(DFunDef false "newReader" ((PVar "bytes")) (EBlock (DoLet false false (PVar "whole") (EApp (EVar "Bytes.length") (EVar "bytes"))) (DoLet false false (PVar "r") (ERecordCreate "Reader" ((fa "rdBytes" (EApp (EVar "Bytes.lendByteBlockUnsafe") (EVar "bytes"))) (fa "rdAt" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "rdEnd" (EApp (EVar "Ref") (EVar "whole"))) (fa "rdFailed" (EApp (EVar "Ref") (EVar "False"))) (fa "rdTexts" (EApp (EVar "Ref") (EArrayLit)))))) (DoLet false false (PVar "size") (EApp (EVar "getNatural") (EVar "r"))) (DoLet false false (PVar "count") (EApp (EVar "getNatural") (EVar "r"))) (DoLet false false (PVar "from") (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "r") "rdAt")) (EVar "size"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "failed") (EVar "r")) (EBinOp ">" (EVar "from") (EVar "whole"))) (EApp (EVar "refuse") (EVar "r")) (EMatch (EApp (EVar "Bytes.decodeUtf8") (EApp (EApp (EVar "Bytes.drop") (EVar "from")) (EVar "bytes"))) (arm (PCon "None") () (EApp (EVar "refuse") (EVar "r"))) (arm (PCon "Some" (PVar "block")) () (EBlock (DoLet false false (PVar "texts") (EIf (EBinOp "==" (EDictApp "count") (ELit (LInt 0))) (EArrayLit) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "block"))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "texts")) (EDictApp "count")) (EBinOp "||" (EBinOp ">" (EDictApp "count") (ELit (LInt 0))) (EBinOp "==" (EVar "block") (ELit (LString ""))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "rdEnd")) (EVar "from"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "rdTexts")) (EVar "texts")))) (EApp (EVar "refuse") (EVar "r"))))))))) (DoExpr (EVar "r"))))
(DTypeSig true "failed" (TyFun (TyCon "Reader") (TyCon "Bool")))
(DFunDef false "failed" ((PVar "r")) (EUnOp "!" (EFieldAccess (EVar "r") "rdFailed")))
(DTypeSig true "finished" (TyFun (TyCon "Reader") (TyCon "Bool")))
(DFunDef false "finished" ((PVar "r")) (EBinOp "&&" (EApp (EVar "not") (EUnOp "!" (EFieldAccess (EVar "r") "rdFailed"))) (EBinOp "==" (EUnOp "!" (EFieldAccess (EVar "r") "rdAt")) (EUnOp "!" (EFieldAccess (EVar "r") "rdEnd")))))
(DTypeSig false "remaining" (TyFun (TyCon "Reader") (TyCon "Int")))
(DFunDef false "remaining" ((PVar "r")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "r") "rdEnd")) (EUnOp "!" (EFieldAccess (EVar "r") "rdAt"))))
(DTypeSig true "refuse" (TyFun (TyCon "Reader") (TyCon "Unit")))
(DFunDef false "refuse" ((PVar "r")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "rdFailed")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "rdAt")) (EUnOp "!" (EFieldAccess (EVar "r") "rdEnd"))))))
(DTypeSig false "getByte" (TyFun (TyCon "Reader") (TyCon "Int")))
(DFunDef false "getByte" ((PVar "r")) (EBlock (DoLet false false (PVar "at") (EUnOp "!" (EFieldAccess (EVar "r") "rdAt"))) (DoExpr (EIf (EBinOp "<" (EVar "at") (EUnOp "!" (EFieldAccess (EVar "r") "rdEnd"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "rdAt")) (EBinOp "+" (EVar "at") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "at")) (EFieldAccess (EVar "r") "rdBytes")))) (EBlock (DoExpr (EApp (EVar "refuse") (EVar "r"))) (DoExpr (ELit (LInt 0))))))))
(DTypeSig true "getNatural" (TyFun (TyCon "Reader") (TyCon "Int")))
(DFunDef false "getNatural" ((PVar "r")) (ELetGroup ((lgb "go" (clause ((PVar "shift") (PVar "acc")) (EBlock (DoLet false false (PVar "b") (EApp (EVar "getByte") (EVar "r"))) (DoLet false false (PVar "total") (EBinOp "+" (EVar "acc") (EApp (EApp (EVar "shiftLeft") (EApp (EApp (EVar "bitAnd") (EVar "b")) (ELit (LInt 127)))) (EVar "shift")))) (DoExpr (EIf (EBinOp "<" (EVar "b") (ELit (LInt 128))) (EVar "total") (EIf (EBinOp ">=" (EVar "shift") (ELit (LInt 56))) (EBlock (DoExpr (EApp (EVar "refuse") (EVar "r"))) (DoExpr (ELit (LInt 0)))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "shift") (ELit (LInt 7)))) (EVar "total"))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig true "getInt" (TyFun (TyCon "Reader") (TyCon "Int")))
(DFunDef false "getInt" ((PVar "r")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "getNatural") (EVar "r"))) (DoExpr (EIf (EBinOp "==" (EApp (EApp (EVar "bitAnd") (EVar "n")) (ELit (LInt 1))) (ELit (LInt 0))) (EBinOp "/" (EVar "n") (ELit (LInt 2))) (EBinOp "-" (ELit (LInt 0)) (EBinOp "/" (EBinOp "+" (EVar "n") (ELit (LInt 1))) (ELit (LInt 2))))))))
(DTypeSig true "getBool" (TyFun (TyCon "Reader") (TyCon "Bool")))
(DFunDef false "getBool" ((PVar "r")) (EMatch (EApp (EVar "getNatural") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "False")) (arm (PLit (LInt 1)) () (EVar "True")) (arm PWild () (EBlock (DoExpr (EApp (EVar "refuse") (EVar "r"))) (DoExpr (EVar "False"))))))
(DTypeSig true "getText" (TyFun (TyCon "Reader") (TyCon "String")))
(DFunDef false "getText" ((PVar "r")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "getNatural") (EVar "r"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (EApp (EVar "arrayLength") (EUnOp "!" (EFieldAccess (EVar "r") "rdTexts"))))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "n")) (EUnOp "!" (EFieldAccess (EVar "r") "rdTexts"))) (EBlock (DoExpr (EApp (EVar "refuse") (EVar "r"))) (DoExpr (ELit (LString ""))))))))
(DTypeSig true "getCount" (TyFun (TyCon "Reader") (TyCon "Int")))
(DFunDef false "getCount" ((PVar "r")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "getNatural") (EVar "r"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp ">" (EVar "n") (EApp (EVar "remaining") (EVar "r")))) (EBlock (DoExpr (EApp (EVar "refuse") (EVar "r"))) (DoExpr (ELit (LInt 0)))) (EVar "n")))))
(DTypeSig true "getList" (TyFun (TyFun (TyCon "Reader") (TyVar "a")) (TyFun (TyCon "Reader") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "getList" ((PVar "get") (PVar "r")) (ELetGroup ((lgb "go" (clause ((PVar "n") (PVar "held")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "failed") (EVar "r"))) (EApp (EVar "reverse") (EVar "held")) (EBlock (DoLet false false (PVar "item") (EApp (EVar "get") (EVar "r"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EBinOp "::" (EVar "item") (EVar "held"))))))))) (EApp (EApp (EVar "go") (EApp (EVar "getCount") (EVar "r"))) (EListLit))))
(DTypeSig true "getOption" (TyFun (TyFun (TyCon "Reader") (TyVar "a")) (TyFun (TyCon "Reader") (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "getOption" ((PVar "get") (PVar "r")) (EIf (EApp (EVar "getBool") (EVar "r")) (EBlock (DoLet false false (PVar "item") (EApp (EVar "get") (EVar "r"))) (DoExpr (EApp (EVar "Some") (EVar "item")))) (EVar "None")))
(DTypeSig true "getInts" (TyFun (TyCon "Reader") (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "getInts" ((PVar "r")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "getCount") (EVar "r"))) (DoLet false false (PVar "items") (EApp (EApp (EVar "arrayMake") (EVar "n")) (ELit (LInt 0)))) (DoLet false true (PVar "go") (ELam ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "n")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EVar "getInt") (EVar "r"))) (EVar "items"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit LUnit)))) (DoExpr (EApp (EVar "go") (ELit (LInt 0)))) (DoExpr (EVar "items"))))
(DTypeSig true "getTexts" (TyFun (TyCon "Reader") (TyApp (TyCon "Array") (TyCon "String"))))
(DFunDef false "getTexts" ((PVar "r")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "getCount") (EVar "r"))) (DoLet false false (PVar "items") (EApp (EApp (EVar "arrayMake") (EVar "n")) (ELit (LString "")))) (DoLet false true (PVar "go") (ELam ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "n")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EVar "getText") (EVar "r"))) (EVar "items"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit LUnit)))) (DoExpr (EApp (EVar "go") (ELit (LInt 0)))) (DoExpr (EVar "items"))))
