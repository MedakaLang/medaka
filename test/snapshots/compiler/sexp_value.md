# META
source_lines=553
stages=DESUGAR,MARK
# SOURCE
-- S-expression values with one canonical rendering and a fail-closed reader.
-- Offsets are UTF-8 byte offsets into the input. `sePath` is empty when the
-- reader itself fails; codecs fill it when a node has the wrong shape.
-- The renderer and the reader agree on the quoting set: an atom is bare
-- unless it is empty or holds whitespace, parens, `"`, `;` or `\`.

import list.{reverse}

-- The two constructors coincide with `Result` by shape only; this is a value tree.
-- lint-disable-next-line rule-clone-type
public export data SExp = SAtom String | SList (List SExp) deriving (Eq, Debug)

public export data SexpError = SexpError {
  seOffset : Int,
  sePath : String,
  seWhat : String,
} deriving (Eq, Debug)

-- The bytes the grammar gives a meaning. Each is a predicate rather than a
-- constant: a top-level `Int` is a global read on every use, where a
-- comparison inlines to an immediate (compiler/PERF-RESULTS.md, "Decoder
-- hot-path shapes").
export
isOpenByte : Int -> Bool
isOpenByte b = b == 40

export
isCloseByte : Int -> Bool
isCloseByte b = b == 41

isQuoteByte : Int -> Bool
isQuoteByte b = b == 34

isSemiByte : Int -> Bool
isSemiByte b = b == 59

isBackslashByte : Int -> Bool
isBackslashByte b = b == 92

isWsByte : Int -> Bool
isWsByte b = b == 32 || b == 10 || b == 9

-- Bytes that end a bare atom or force quoting.
isSpecialByte : Int -> Bool
isSpecialByte b = isWsByte b || isOpenByte b || isCloseByte b || isStrayByte b

-- Copy a quoted atom, escaping the bytes whose printed form needs it.
escapeInto : ByteBlock -> Int -> ByteBlock -> Int
escapeInto input n output = go 0 1
  where
    go i j
      | i >= n = j
      | otherwise =
        let b = byteBlockGetUnsafe i input
        let escaped = match b
          34 => 34
          92 => 92
          10 => 110
          13 => 114
          9 => 116
          _ => 0
        if escaped == 0 then
          byteBlockSetUnsafe j b output
          go (i + 1) (j + 1)
        else
          byteBlockSetUnsafe j 92 output
          byteBlockSetUnsafe (j + 1) escaped output
          go (i + 1) (j + 2)

renderAtom : String -> String
renderAtom s =
  let bytes = byteBlockFromString s
  let n = byteBlockLength bytes
  if n > 0 && bareEnd bytes n 0 == n then
    s
  else
    let out = byteBlockMake (n * 2 + 2)
    byteBlockSetUnsafe 0 34 out
    let end = escapeInto bytes n out
    byteBlockSetUnsafe end 34 out
    byteBlockToString (byteBlockCopyUnsafe (end + 1) out)

-- One atom as the writer spells it: bare when it can be, quoted otherwise.
export
atomText : String -> String
atomText s = renderAtom s

export
renderSExp : SExp -> String
renderSExp (SAtom s) = renderAtom s
renderSExp node = stringConcat (reverse (renderPieces node []))

-- The rendering's pieces onto [acc], last first.  One concatenation at the root
-- copies each byte once, where joining at every list copies it once per level.
renderPieces : SExp -> List String -> List String
renderPieces (SAtom s) acc = renderAtom s :: acc
renderPieces (SList items) acc = ")" :: renderItems items ("(" :: acc)

renderItems : List SExp -> List String -> List String
renderItems [] acc = acc
renderItems [x] acc = renderPieces x acc
renderItems (x :: rest) acc = renderItems rest (" " :: renderPieces x acc)

failAt : Int -> String -> Result SexpError a
failAt off what = Err SexpError { seOffset = off, sePath = "", seWhat = what }

-- ── scanning ────────────────────────────────────────────────────────────────
-- Both the tree reader and the cursor scan a `ByteBlock` by index, so an atom
-- costs one slice and no per-character value.

skipWsAt : ByteBlock -> Int -> Int -> Int
skipWsAt b n p0 = go p0
  where
    go p
      | p < n && isWsByte (byteBlockGetUnsafe p b) = go (p + 1)
      | otherwise = p

bareEnd : ByteBlock -> Int -> Int -> Int
bareEnd b n p0 = go p0
  where
    go p
      | p < n && not (isSpecialByte (byteBlockGetUnsafe p b)) = go (p + 1)
      | otherwise = p

-- A bare atom may not run into a quote, `;`, `\` or a carriage return, which the
-- renderer writes only escaped.
isStrayByte : Int -> Bool
isStrayByte b = isQuoteByte b || isSemiByte b || isBackslashByte b || b == 13

-- From just after an opening quote: the index of the closing quote and whether
-- an escape occurred, or `(-1, _)` when the string never closes, or
-- `(-2 - i, _)` when the escape at index `i` is not one the renderer writes.
scanQuote : ByteBlock -> Int -> Int -> Bool -> (Int, Bool)
scanQuote b n p0 esc0 = go p0 esc0
  where
    go p esc
      | p >= n = (-1, esc)
      | otherwise =
        let c = byteBlockGetUnsafe p b
        if isQuoteByte c then
          (p, esc)
        else if isBackslashByte c then
          if p + 1 >= n then
            (-1, esc)
          else if isNone (unescapeByte (byteBlockGetUnsafe (p + 1) b)) then
            (-2 - p, esc)
          else
            go (p + 2) True
        else
          go (p + 1) esc

-- The byte an escape letter stands for, if the renderer writes one.
unescapeByte : Int -> Option Int
unescapeByte 34 = Some 34
unescapeByte 92 = Some 92
unescapeByte 110 = Some 10
unescapeByte 116 = Some 9
unescapeByte 114 = Some 13
unescapeByte _ = None

unescapeGo : ByteBlock -> Int -> Int -> ByteBlock -> Int -> Int
unescapeGo b i0 j out k0 = go i0 k0
  where
    go i k
      | i >= j = k
      | otherwise =
        let c = byteBlockGetUnsafe i b
        if isBackslashByte c then
          let letter = byteBlockGetUnsafe (i + 1) b
          byteBlockSetUnsafe k (optionOr letter (unescapeByte letter)) out
          go (i + 2) (k + 1)
        else
          byteBlockSetUnsafe k c out
          go (i + 1) (k + 1)

-- The text of the quoted atom whose body is the bytes `i` up to `j`.
quotedText : String -> ByteBlock -> Int -> Int -> Bool -> String
quotedText text b i j esc
  | esc =
    let out = byteBlockMake (j - i)
    let k = unescapeGo b i j out 0
    byteBlockToString (byteBlockCopyUnsafe k out)
  | otherwise = stringSliceBytes i j text

-- ── the tree reader ─────────────────────────────────────────────────────────

data SexpInput = SexpInput { text : String, bytes : ByteBlock, size : Int }

data OpenLists = Root | Parent Int (List SExp) OpenLists

-- Each open list keeps its opening byte and its children in reverse order.
-- The root has opening offset -1. Nested lists retain their parent on the stack.
readNodes : SexpInput ->
  Int ->
  Int ->
  List SExp ->
  OpenLists ->
  Result SexpError SExp
readNodes input pos open items parents =
  let bytes = input.bytes
  let n = input.size
  let p = skipWsAt bytes n pos
  if p >= n then
    if open < 0 then
      failAt p "empty input"
    else
      failAt open "unbalanced open paren"
  else
    let c = byteBlockGetUnsafe p bytes
    if isOpenByte c then
      if p + 1 < n && isCloseByte (byteBlockGetUnsafe (p + 1) bytes) then
        keepNode input (p + 2) open items parents (SList [])
      else
        readNodes input (p + 1) p [] (Parent open items parents)
    else if isCloseByte c then match parents
      Root => failAt p "unbalanced close paren"
      Parent outer before rest =>
        keepNode input (p + 1) outer before rest (SList (reverse items))
    else if isQuoteByte c then match scanQuote bytes n (p + 1) False
      (e, esc) =>
        if e >= 0 then
          keepNode
            input
            (e + 1)
            open
            items
            parents
            (SAtom (quotedText input.text bytes (p + 1) e esc))
        else if e == -1 then
          failAt p "unterminated string"
        else
          failAt (-2 - e) "bad escape"
    else if isSemiByte c || isBackslashByte c then
      failAt p "unexpected character outside a quoted atom"
    else
      let e = bareEnd bytes n p
      if e < n && isStrayByte (byteBlockGetUnsafe e bytes) then
        failAt e "unexpected character inside a bare atom"
      else
        keepNode
          input
          e
          open
          items
          parents
          (SAtom (stringSliceBytes p e input.text))

keepNode : SexpInput ->
  Int ->
  Int ->
  List SExp ->
  OpenLists ->
  SExp ->
  Result SexpError SExp
keepNode input pos open items parents item =
  if open >= 0 then
    readNodes input pos open (item :: items) parents
  else
    let next = skipWsAt input.bytes input.size pos
    if next >= input.size then
      Ok item
    else
      failAt next "trailing text after the first node"

export
parseSExp : String -> Result SexpError SExp
parseSExp text =
  let bytes = byteBlockFromString text
  readNodes (SexpInput text bytes (byteBlockLength bytes)) 0 (-1) [] Root

-- ── the cursor ──────────────────────────────────────────────────────────────
-- A decoder reads values straight off the bytes, with no `SExp` in between.
-- The first refusal records its offset and moves the cursor to the end of the
-- input, so every later primitive finds nothing and returns a neutral value; a
-- decoder checks `cursorFailed` once at the end and never acts on a
-- half-read value.

export data SexpCursor = SexpCursor {
  scText : String,
  scBytes : ByteBlock,
  scLen : Int,
  scPos : Ref Int,
  scFailAt : Ref Int,
}

export
cursorOf : String -> SexpCursor
cursorOf text =
  let b = byteBlockFromString text
  SexpCursor {
    scText = text,
    scBytes = b,
    scLen = byteBlockLength b,
    scPos = Ref 0,
    scFailAt = Ref (-1),
  }

export
cursorFailed : SexpCursor -> Bool
cursorFailed cur = cur.scFailAt.value >= 0

-- The byte offset the next primitive reads from, or where the first refusal
-- happened.
export
cursorOffset : SexpCursor -> Int
cursorOffset cur =
  if cursorFailed cur then cur.scFailAt.value else cur.scPos.value

-- Marks the cursor failed and returns [v], for a decoder that finds a value
-- the grammar admits but its type does not.
export
cursorFail : SexpCursor -> a -> a
cursorFail cur v =
  if cursorFailed cur then
    v
  else
    let at = cur.scFailAt
    let r = cur.scPos
    at := r.value
    r := cur.scLen
    v

cursorStep : SexpCursor -> Int -> Unit
cursorStep cur to =
  let r = cur.scPos
  r := to

-- Steps over the byte `cursorPeek` landed on.
export
cursorAdvance : SexpCursor -> Unit
cursorAdvance cur = cursorStep cur (cur.scPos.value + 1)

-- The next significant byte, with the cursor moved onto it; -1 at the end of
-- the input and after a refusal.
export
cursorPeek : SexpCursor -> Int
cursorPeek cur =
  let p = skipWsAt cur.scBytes cur.scLen cur.scPos.value
  cursorStep cur p
  if p < cur.scLen then byteBlockGetUnsafe p cur.scBytes else -1

-- True once nothing but whitespace is left, and the cursor has not failed.
export
cursorAtEnd : SexpCursor -> Bool
cursorAtEnd cur =
  not (cursorFailed cur)
    && skipWsAt cur.scBytes cur.scLen cur.scPos.value >= cur.scLen

-- Steps over the byte just peeked when [matched], else fails the cursor.  First
-- order on purpose: the readers call this on the decode hot path.
stepIfMatched : Bool -> SexpCursor -> Unit
stepIfMatched matched cur =
  if matched then cursorAdvance cur else cursorFail cur ()

export
cursorOpen : SexpCursor -> Unit
cursorOpen cur = stepIfMatched (isOpenByte (cursorPeek cur)) cur

export
cursorClose : SexpCursor -> Unit
cursorClose cur = stepIfMatched (isCloseByte (cursorPeek cur)) cur

-- [v], with the cursor left at [p].
stopAt : SexpCursor -> Int -> a -> a
stopAt cur p v =
  cursorStep cur p
  v

-- Accumulate below zero so the least Int is representable. At its quotient
-- by ten, the final digit may be at most the magnitude of its remainder.
digitsInto : SexpCursor -> Int -> Int -> Bool -> Int
-- Bound: the top-level loop keeps the cursor and sign out of per-digit closures.
-- lint-disable-next-line rule-threaded-invariant
digitsInto cur p acc neg =
  let b = if p < cur.scLen then byteBlockGetUnsafe p cur.scBytes else -1
  if b >= 48 && b <= 57 then
    let d = b - 48
    if acc < intMinBound / 10
      || acc == intMinBound / 10 && d > 0 - intMinBound % 10 then
      cursorFail cur 0
    else
      digitsInto cur (p + 1) (acc * 10 - d) neg
  else
    cursorStep cur p
    if b >= 0 && not (isSpecialByte b) || not neg && acc == intMinBound then
      cursorFail cur 0
    else if neg then
      acc
    else
      0 - acc

-- An optionally negative decimal integer atom.
export
cursorInt : SexpCursor -> Int
cursorInt cur =
  let c = cursorPeek cur
  let neg = c == 45
  let p = if neg then cur.scPos.value + 1 else cur.scPos.value
  let first =
    if neg && p < cur.scLen then byteBlockGetUnsafe p cur.scBytes else c
  if first < 48 || first > 57 then
    cursorStep cur p
    cursorFail cur 0
  else
    digitsInto cur (p + 1) (48 - first) neg

-- A grammar delimiter ends the slice on a codepoint boundary. An explicit
-- byte advance can start it inside a codepoint, where decoding is lossy.
cursorSlice : SexpCursor -> Int -> Int -> Int -> String
cursorSlice cur first start end
  | first >= 128 && first < 192 =
    let bytes = byteBlockMake (end - start)
    byteBlockBlit cur.scBytes start bytes 0 (end - start)
    byteBlockToString bytes
  | otherwise = stringSliceBytes start end cur.scText

-- A bare or quoted atom, escapes resolved.
export
cursorAtom : SexpCursor -> String
cursorAtom cur =
  let c = cursorPeek cur
  let p = cur.scPos.value
  if isQuoteByte c then match scanQuote cur.scBytes cur.scLen (p + 1) False
    (e, esc) =>
      if e < 0 then
        cursorFail cur ""
      else
        cursorStep cur (e + 1)
        quotedText cur.scText cur.scBytes (p + 1) e esc
  else if c < 0 || isSpecialByte c then
    cursorFail cur ""
  else
    let e = bareEnd cur.scBytes cur.scLen p
    if e < cur.scLen && isStrayByte (byteBlockGetUnsafe e cur.scBytes) then
      cursorFail cur ""
    else
      cursorStep cur e
      cursorSlice cur c p e

-- A bare atom of exactly one byte, as that byte: the compact tag a codec can
-- read without building a string.
export
cursorChar : SexpCursor -> Int
cursorChar cur =
  let c = cursorPeek cur
  let p = cur.scPos.value
  if c < 0 || isSpecialByte c then
    cursorFail cur 0
  else if p + 1 < cur.scLen
    && not (isSpecialByte (byteBlockGetUnsafe (p + 1) cur.scBytes)) then
    cursorFail cur 0
  else
    stopAt cur (p + 1) c

-- `( item ... )`, each item read by [f].
export
cursorList : (SexpCursor -> a) -> SexpCursor -> List a
cursorList f cur =
  cursorOpen cur
  cursorItems f cur []

cursorItems : (SexpCursor -> a) -> SexpCursor -> List a -> List a
cursorItems f cur acc0 = go acc0
  where
    go acc =
      let c = cursorPeek cur
      if isCloseByte c then
        cursorAdvance cur
        reverse acc
      else if c < 0 then
        cursorFail cur (reverse acc)
      else
        go (f cur :: acc)

shapeError : String -> String -> Result SexpError a
shapeError path what =
  Err SexpError { seOffset = 0, sePath = path, seWhat = what }

export
expectAtom : String -> SExp -> Result SexpError String
expectAtom _ (SAtom s) = Ok s
expectAtom path _ = shapeError path "expected an atom"

-- An integer in the one spelling the encoders write (`intToString`).
export
atomInt : String -> SExp -> Result SexpError Int
atomInt path node = do
  s <- expectAtom path node
  match stringToInt s
    Some n if intToString n == s => Ok n
    _ => shapeError path "expected an integer"

export
atomBool : String -> SExp -> Result SexpError Bool
atomBool path node = match expectAtom path node
  Err e => Err e
  Ok "true" => Ok True
  Ok "false" => Ok False
  Ok _ => shapeError path "expected true or false"

-- ── skipping ────────────────────────────────────────────────────────────────

-- Steps over one node without building it.  A decoder that stores a sub-tree
-- for later decoding keeps its text with `cursorSkipText`.
export
cursorSkip : SexpCursor -> Unit
cursorSkip cur =
  let p = skipWsAt cur.scBytes cur.scLen cur.scPos.value
  cursorStep cur (skipNodeAt cur.scBytes cur.scLen p 0 False)

-- The text of the next node, which the cursor steps over.  The node is checked
-- for bracket balance only: decoding the text is what checks the rest.
export
cursorSkipText : SexpCursor -> String
cursorSkipText cur =
  let p = skipWsAt cur.scBytes cur.scLen cur.scPos.value
  let e = skipNodeAt cur.scBytes cur.scLen p 0 False
  cursorStep cur e
  if p >= cur.scLen || e <= p then
    cursorFail cur ""
  else
    cursorSlice cur (byteBlockGetUnsafe p cur.scBytes) p e

skipNodeAt : ByteBlock -> Int -> Int -> Int -> Bool -> Int
-- Bound: a where-local go over this signature is let-generalised and dictionary-passes the loop (#4921, MonoLocalBinds).
-- lint-disable-next-line rule-threaded-invariant
skipNodeAt b n p depth inQ
  | p >= n = n
  | inQ =
    let c = byteBlockGetUnsafe p b
    if isBackslashByte c then
      skipNodeAt b n (p + 2) depth True
    else if isQuoteByte c then
      if depth == 0 then p + 1 else skipNodeAt b n (p + 1) depth False
    else
      skipNodeAt b n (p + 1) depth True
  | otherwise =
    let c = byteBlockGetUnsafe p b
    if isOpenByte c then
      skipNodeAt b n (p + 1) (depth + 1) False
    else if isCloseByte c then
      if depth == 0 then
        p
      else if depth == 1 then
        p + 1
      else
        skipNodeAt b n (p + 1) (depth - 1) False
    else if isQuoteByte c then
      skipNodeAt b n (p + 1) depth True
    else if depth == 0 && isWsByte c then
      p
    else
      skipNodeAt b n (p + 1) depth False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "SExp" () ((variant "SAtom" (ConPos (TyCon "String"))) (variant "SList" (ConPos (TyApp (TyCon "List") (TyCon "SExp"))))) ())
(DImpl true "Eq" ((TyCon "SExp")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SAtom" (PVar "$der$a0")) (PCon "SAtom" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "SList" (PVar "$der$a0")) (PCon "SList" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SExp")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SAtom" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "SAtom ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "SList" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "SList ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "SexpError" () ((variant "SexpError" (ConNamed (field "seOffset" (TyCon "Int")) (field "sePath" (TyCon "String")) (field "seWhat" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "SexpError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "SexpError" ((rf "seOffset" (PVar "$der$a0")) (rf "sePath" (PVar "$der$a1")) (rf "seWhat" (PVar "$der$a2"))) false) (PRec "SexpError" ((rf "seOffset" (PVar "$der$b0")) (rf "sePath" (PVar "$der$b1")) (rf "seWhat" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "SexpError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "SexpError" ((rf "seOffset" (PVar "$der$a0")) (rf "sePath" (PVar "$der$a1")) (rf "seWhat" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SexpError {")) (ELit (LString " seOffset = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", sePath = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", seWhat = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "isOpenByte" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isOpenByte" ((PVar "b")) (EBinOp "==" (EVar "b") (ELit (LInt 40))))
(DTypeSig true "isCloseByte" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isCloseByte" ((PVar "b")) (EBinOp "==" (EVar "b") (ELit (LInt 41))))
(DTypeSig false "isQuoteByte" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isQuoteByte" ((PVar "b")) (EBinOp "==" (EVar "b") (ELit (LInt 34))))
(DTypeSig false "isSemiByte" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isSemiByte" ((PVar "b")) (EBinOp "==" (EVar "b") (ELit (LInt 59))))
(DTypeSig false "isBackslashByte" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isBackslashByte" ((PVar "b")) (EBinOp "==" (EVar "b") (ELit (LInt 92))))
(DTypeSig false "isWsByte" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isWsByte" ((PVar "b")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "b") (ELit (LInt 32))) (EBinOp "==" (EVar "b") (ELit (LInt 10)))) (EBinOp "==" (EVar "b") (ELit (LInt 9)))))
(DTypeSig false "isSpecialByte" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isSpecialByte" ((PVar "b")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isWsByte") (EVar "b")) (EApp (EVar "isOpenByte") (EVar "b"))) (EApp (EVar "isCloseByte") (EVar "b"))) (EApp (EVar "isStrayByte") (EVar "b"))))
(DTypeSig false "escapeInto" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "ByteBlock") (TyCon "Int")))))
(DFunDef false "escapeInto" ((PVar "input") (PVar "n") (PVar "output")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "j")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "j") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "b") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "input"))) (DoLet false false (PVar "escaped") (EMatch (EVar "b") (arm (PLit (LInt 34)) () (ELit (LInt 34))) (arm (PLit (LInt 92)) () (ELit (LInt 92))) (arm (PLit (LInt 10)) () (ELit (LInt 110))) (arm (PLit (LInt 13)) () (ELit (LInt 114))) (arm (PLit (LInt 9)) () (ELit (LInt 116))) (arm PWild () (ELit (LInt 0))))) (DoExpr (EIf (EBinOp "==" (EVar "escaped") (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "j")) (EVar "b")) (EVar "output"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "j") (ELit (LInt 1)))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "j")) (ELit (LInt 92))) (EVar "output"))) (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EVar "escaped")) (EVar "output"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "j") (ELit (LInt 2))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 1)))))
(DTypeSig false "renderAtom" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "renderAtom" ((PVar "s")) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "byteBlockFromString") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "byteBlockLength") (EVar "bytes"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "bareEnd") (EVar "bytes")) (EVar "n")) (ELit (LInt 0))) (EVar "n"))) (EVar "s") (EBlock (DoLet false false (PVar "out") (EApp (EVar "byteBlockMake") (EBinOp "+" (EBinOp "*" (EVar "n") (ELit (LInt 2))) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (ELit (LInt 0))) (ELit (LInt 34))) (EVar "out"))) (DoLet false false (PVar "end") (EApp (EApp (EApp (EVar "escapeInto") (EVar "bytes")) (EVar "n")) (EVar "out"))) (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "end")) (ELit (LInt 34))) (EVar "out"))) (DoExpr (EApp (EVar "byteBlockToString") (EApp (EApp (EVar "byteBlockCopyUnsafe") (EBinOp "+" (EVar "end") (ELit (LInt 1)))) (EVar "out")))))))))
(DTypeSig true "atomText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "atomText" ((PVar "s")) (EApp (EVar "renderAtom") (EVar "s")))
(DTypeSig true "renderSExp" (TyFun (TyCon "SExp") (TyCon "String")))
(DFunDef false "renderSExp" ((PCon "SAtom" (PVar "s"))) (EApp (EVar "renderAtom") (EVar "s")))
(DFunDef false "renderSExp" ((PVar "node")) (EApp (EVar "stringConcat") (EApp (EVar "reverse") (EApp (EApp (EVar "renderPieces") (EVar "node")) (EListLit)))))
(DTypeSig false "renderPieces" (TyFun (TyCon "SExp") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "renderPieces" ((PCon "SAtom" (PVar "s")) (PVar "acc")) (EBinOp "::" (EApp (EVar "renderAtom") (EVar "s")) (EVar "acc")))
(DFunDef false "renderPieces" ((PCon "SList" (PVar "items")) (PVar "acc")) (EBinOp "::" (ELit (LString ")")) (EApp (EApp (EVar "renderItems") (EVar "items")) (EBinOp "::" (ELit (LString "(")) (EVar "acc")))))
(DTypeSig false "renderItems" (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "renderItems" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "renderItems" ((PList (PVar "x")) (PVar "acc")) (EApp (EApp (EVar "renderPieces") (EVar "x")) (EVar "acc")))
(DFunDef false "renderItems" ((PCons (PVar "x") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "renderItems") (EVar "rest")) (EBinOp "::" (ELit (LString " ")) (EApp (EApp (EVar "renderPieces") (EVar "x")) (EVar "acc")))))
(DTypeSig false "failAt" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyVar "a")))))
(DFunDef false "failAt" ((PVar "off") (PVar "what")) (EApp (EVar "Err") (ERecordCreate "SexpError" ((fa "seOffset" (EVar "off")) (fa "sePath" (ELit (LString ""))) (fa "seWhat" (EVar "what"))))))
(DTypeSig false "skipWsAt" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipWsAt" ((PVar "b") (PVar "n") (PVar "p0")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "p") (EVar "n")) (EApp (EVar "isWsByte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EVar "b")))) (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "p") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "p0"))))
(DTypeSig false "bareEnd" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "bareEnd" ((PVar "b") (PVar "n") (PVar "p0")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "p") (EVar "n")) (EApp (EVar "not") (EApp (EVar "isSpecialByte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EVar "b"))))) (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "p") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "p0"))))
(DTypeSig false "isStrayByte" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isStrayByte" ((PVar "b")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isQuoteByte") (EVar "b")) (EApp (EVar "isSemiByte") (EVar "b"))) (EApp (EVar "isBackslashByte") (EVar "b"))) (EBinOp "==" (EVar "b") (ELit (LInt 13)))))
(DTypeSig false "scanQuote" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyTuple (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "scanQuote" ((PVar "b") (PVar "n") (PVar "p0") (PVar "esc0")) (ELetGroup ((lgb "go" (clause ((PVar "p") (PVar "esc")) (EIf (EBinOp ">=" (EVar "p") (EVar "n")) (ETuple (EUnOp "-" (ELit (LInt 1))) (EVar "esc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EVar "b"))) (DoExpr (EIf (EApp (EVar "isQuoteByte") (EVar "c")) (ETuple (EVar "p") (EVar "esc")) (EIf (EApp (EVar "isBackslashByte") (EVar "c")) (EIf (EBinOp ">=" (EBinOp "+" (EVar "p") (ELit (LInt 1))) (EVar "n")) (ETuple (EUnOp "-" (ELit (LInt 1))) (EVar "esc")) (EIf (EApp (EVar "isNone") (EApp (EVar "unescapeByte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "b")))) (ETuple (EBinOp "-" (EUnOp "-" (ELit (LInt 2))) (EVar "p")) (EVar "esc")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 2)))) (EVar "True")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "esc")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "p0")) (EVar "esc0"))))
(DTypeSig false "unescapeByte" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "unescapeByte" ((PLit (LInt 34))) (EApp (EVar "Some") (ELit (LInt 34))))
(DFunDef false "unescapeByte" ((PLit (LInt 92))) (EApp (EVar "Some") (ELit (LInt 92))))
(DFunDef false "unescapeByte" ((PLit (LInt 110))) (EApp (EVar "Some") (ELit (LInt 10))))
(DFunDef false "unescapeByte" ((PLit (LInt 116))) (EApp (EVar "Some") (ELit (LInt 9))))
(DFunDef false "unescapeByte" ((PLit (LInt 114))) (EApp (EVar "Some") (ELit (LInt 13))))
(DFunDef false "unescapeByte" (PWild) (EVar "None"))
(DTypeSig false "unescapeGo" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "unescapeGo" ((PVar "b") (PVar "i0") (PVar "j") (PVar "out") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "j")) (EVar "k") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "b"))) (DoExpr (EIf (EApp (EVar "isBackslashByte") (EVar "c")) (EBlock (DoLet false false (PVar "letter") (EApp (EApp (EVar "byteBlockGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "k")) (EApp (EApp (EVar "optionOr") (EVar "letter")) (EApp (EVar "unescapeByte") (EVar "letter")))) (EVar "out"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "k")) (EVar "c")) (EVar "out"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "k0"))))
(DTypeSig false "quotedText" (TyFun (TyCon "String") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "String")))))))
(DFunDef false "quotedText" ((PVar "text") (PVar "b") (PVar "i") (PVar "j") (PVar "esc")) (EIf (EVar "esc") (EBlock (DoLet false false (PVar "out") (EApp (EVar "byteBlockMake") (EBinOp "-" (EVar "j") (EVar "i")))) (DoLet false false (PVar "k") (EApp (EApp (EApp (EApp (EApp (EVar "unescapeGo") (EVar "b")) (EVar "i")) (EVar "j")) (EVar "out")) (ELit (LInt 0)))) (DoExpr (EApp (EVar "byteBlockToString") (EApp (EApp (EVar "byteBlockCopyUnsafe") (EVar "k")) (EVar "out"))))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "i")) (EVar "j")) (EVar "text")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Private "SexpInput" () ((variant "SexpInput" (ConNamed (field "text" (TyCon "String")) (field "bytes" (TyCon "ByteBlock")) (field "size" (TyCon "Int"))))) ())
(DData Private "OpenLists" () ((variant "Root" (ConPos)) (variant "Parent" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyCon "SExp")) (TyCon "OpenLists")))) ())
(DTypeSig false "readNodes" (TyFun (TyCon "SexpInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyCon "OpenLists") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyCon "SExp"))))))))
(DFunDef false "readNodes" ((PVar "input") (PVar "pos") (PVar "open") (PVar "items") (PVar "parents")) (EBlock (DoLet false false (PVar "bytes") (EFieldAccess (EVar "input") "bytes")) (DoLet false false (PVar "n") (EFieldAccess (EVar "input") "size")) (DoLet false false (PVar "p") (EApp (EApp (EApp (EVar "skipWsAt") (EVar "bytes")) (EVar "n")) (EVar "pos"))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (EVar "n")) (EIf (EBinOp "<" (EVar "open") (ELit (LInt 0))) (EApp (EApp (EVar "failAt") (EVar "p")) (ELit (LString "empty input"))) (EApp (EApp (EVar "failAt") (EVar "open")) (ELit (LString "unbalanced open paren")))) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EVar "bytes"))) (DoExpr (EIf (EApp (EVar "isOpenByte") (EVar "c")) (EIf (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EVar "p") (ELit (LInt 1))) (EVar "n")) (EApp (EVar "isCloseByte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "bytes")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepNode") (EVar "input")) (EBinOp "+" (EVar "p") (ELit (LInt 2)))) (EVar "open")) (EVar "items")) (EVar "parents")) (EApp (EVar "SList") (EListLit))) (EApp (EApp (EApp (EApp (EApp (EVar "readNodes") (EVar "input")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "p")) (EListLit)) (EApp (EApp (EApp (EVar "Parent") (EVar "open")) (EVar "items")) (EVar "parents")))) (EIf (EApp (EVar "isCloseByte") (EVar "c")) (EMatch (EVar "parents") (arm (PCon "Root") () (EApp (EApp (EVar "failAt") (EVar "p")) (ELit (LString "unbalanced close paren")))) (arm (PCon "Parent" (PVar "outer") (PVar "before") (PVar "rest")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepNode") (EVar "input")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "outer")) (EVar "before")) (EVar "rest")) (EApp (EVar "SList") (EApp (EVar "reverse") (EVar "items")))))) (EIf (EApp (EVar "isQuoteByte") (EVar "c")) (EMatch (EApp (EApp (EApp (EApp (EVar "scanQuote") (EVar "bytes")) (EVar "n")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "False")) (arm (PTuple (PVar "e") (PVar "esc")) () (EIf (EBinOp ">=" (EVar "e") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepNode") (EVar "input")) (EBinOp "+" (EVar "e") (ELit (LInt 1)))) (EVar "open")) (EVar "items")) (EVar "parents")) (EApp (EVar "SAtom") (EApp (EApp (EApp (EApp (EApp (EVar "quotedText") (EFieldAccess (EVar "input") "text")) (EVar "bytes")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "e")) (EVar "esc")))) (EIf (EBinOp "==" (EVar "e") (EUnOp "-" (ELit (LInt 1)))) (EApp (EApp (EVar "failAt") (EVar "p")) (ELit (LString "unterminated string"))) (EApp (EApp (EVar "failAt") (EBinOp "-" (EUnOp "-" (ELit (LInt 2))) (EVar "e"))) (ELit (LString "bad escape"))))))) (EIf (EBinOp "||" (EApp (EVar "isSemiByte") (EVar "c")) (EApp (EVar "isBackslashByte") (EVar "c"))) (EApp (EApp (EVar "failAt") (EVar "p")) (ELit (LString "unexpected character outside a quoted atom"))) (EBlock (DoLet false false (PVar "e") (EApp (EApp (EApp (EVar "bareEnd") (EVar "bytes")) (EVar "n")) (EVar "p"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EVar "e") (EVar "n")) (EApp (EVar "isStrayByte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "e")) (EVar "bytes")))) (EApp (EApp (EVar "failAt") (EVar "e")) (ELit (LString "unexpected character inside a bare atom"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepNode") (EVar "input")) (EVar "e")) (EVar "open")) (EVar "items")) (EVar "parents")) (EApp (EVar "SAtom") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "p")) (EVar "e")) (EFieldAccess (EVar "input") "text")))))))))))))))))
(DTypeSig false "keepNode" (TyFun (TyCon "SexpInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyCon "OpenLists") (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyCon "SExp")))))))))
(DFunDef false "keepNode" ((PVar "input") (PVar "pos") (PVar "open") (PVar "items") (PVar "parents") (PVar "item")) (EIf (EBinOp ">=" (EVar "open") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EVar "readNodes") (EVar "input")) (EVar "pos")) (EVar "open")) (EBinOp "::" (EVar "item") (EVar "items"))) (EVar "parents")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "skipWsAt") (EFieldAccess (EVar "input") "bytes")) (EFieldAccess (EVar "input") "size")) (EVar "pos"))) (DoExpr (EIf (EBinOp ">=" (EVar "next") (EFieldAccess (EVar "input") "size")) (EApp (EVar "Ok") (EVar "item")) (EApp (EApp (EVar "failAt") (EVar "next")) (ELit (LString "trailing text after the first node"))))))))
(DTypeSig true "parseSExp" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyCon "SExp"))))
(DFunDef false "parseSExp" ((PVar "text")) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "byteBlockFromString") (EVar "text"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "readNodes") (EApp (EApp (EApp (EVar "SexpInput") (EVar "text")) (EVar "bytes")) (EApp (EVar "byteBlockLength") (EVar "bytes")))) (ELit (LInt 0))) (EUnOp "-" (ELit (LInt 1)))) (EListLit)) (EVar "Root")))))
(DData Abstract "SexpCursor" () ((variant "SexpCursor" (ConNamed (field "scText" (TyCon "String")) (field "scBytes" (TyCon "ByteBlock")) (field "scLen" (TyCon "Int")) (field "scPos" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "scFailAt" (TyApp (TyCon "Ref") (TyCon "Int")))))) ())
(DTypeSig true "cursorOf" (TyFun (TyCon "String") (TyCon "SexpCursor")))
(DFunDef false "cursorOf" ((PVar "text")) (EBlock (DoLet false false (PVar "b") (EApp (EVar "byteBlockFromString") (EVar "text"))) (DoExpr (ERecordCreate "SexpCursor" ((fa "scText" (EVar "text")) (fa "scBytes" (EVar "b")) (fa "scLen" (EApp (EVar "byteBlockLength") (EVar "b"))) (fa "scPos" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "scFailAt" (EApp (EVar "Ref") (EUnOp "-" (ELit (LInt 1))))))))))
(DTypeSig true "cursorFailed" (TyFun (TyCon "SexpCursor") (TyCon "Bool")))
(DFunDef false "cursorFailed" ((PVar "cur")) (EBinOp ">=" (EFieldAccess (EFieldAccess (EVar "cur") "scFailAt") "value") (ELit (LInt 0))))
(DTypeSig true "cursorOffset" (TyFun (TyCon "SexpCursor") (TyCon "Int")))
(DFunDef false "cursorOffset" ((PVar "cur")) (EIf (EApp (EVar "cursorFailed") (EVar "cur")) (EFieldAccess (EFieldAccess (EVar "cur") "scFailAt") "value") (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value")))
(DTypeSig true "cursorFail" (TyFun (TyCon "SexpCursor") (TyFun (TyVar "a") (TyVar "a"))))
(DFunDef false "cursorFail" ((PVar "cur") (PVar "v")) (EIf (EApp (EVar "cursorFailed") (EVar "cur")) (EVar "v") (EBlock (DoLet false false (PVar "at") (EFieldAccess (EVar "cur") "scFailAt")) (DoLet false false (PVar "r") (EFieldAccess (EVar "cur") "scPos")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "at")) (EFieldAccess (EVar "r") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EFieldAccess (EVar "cur") "scLen"))) (DoExpr (EVar "v")))))
(DTypeSig false "cursorStep" (TyFun (TyCon "SexpCursor") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "cursorStep" ((PVar "cur") (PVar "to")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "cur") "scPos")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EVar "to")))))
(DTypeSig true "cursorAdvance" (TyFun (TyCon "SexpCursor") (TyCon "Unit")))
(DFunDef false "cursorAdvance" ((PVar "cur")) (EApp (EApp (EVar "cursorStep") (EVar "cur")) (EBinOp "+" (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value") (ELit (LInt 1)))))
(DTypeSig true "cursorPeek" (TyFun (TyCon "SexpCursor") (TyCon "Int")))
(DFunDef false "cursorPeek" ((PVar "cur")) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EApp (EVar "skipWsAt") (EFieldAccess (EVar "cur") "scBytes")) (EFieldAccess (EVar "cur") "scLen")) (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value"))) (DoExpr (EApp (EApp (EVar "cursorStep") (EVar "cur")) (EVar "p"))) (DoExpr (EIf (EBinOp "<" (EVar "p") (EFieldAccess (EVar "cur") "scLen")) (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EFieldAccess (EVar "cur") "scBytes")) (EUnOp "-" (ELit (LInt 1)))))))
(DTypeSig true "cursorAtEnd" (TyFun (TyCon "SexpCursor") (TyCon "Bool")))
(DFunDef false "cursorAtEnd" ((PVar "cur")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "cursorFailed") (EVar "cur"))) (EBinOp ">=" (EApp (EApp (EApp (EVar "skipWsAt") (EFieldAccess (EVar "cur") "scBytes")) (EFieldAccess (EVar "cur") "scLen")) (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value")) (EFieldAccess (EVar "cur") "scLen"))))
(DTypeSig false "stepIfMatched" (TyFun (TyCon "Bool") (TyFun (TyCon "SexpCursor") (TyCon "Unit"))))
(DFunDef false "stepIfMatched" ((PVar "matched") (PVar "cur")) (EIf (EVar "matched") (EApp (EVar "cursorAdvance") (EVar "cur")) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit LUnit))))
(DTypeSig true "cursorOpen" (TyFun (TyCon "SexpCursor") (TyCon "Unit")))
(DFunDef false "cursorOpen" ((PVar "cur")) (EApp (EApp (EVar "stepIfMatched") (EApp (EVar "isOpenByte") (EApp (EVar "cursorPeek") (EVar "cur")))) (EVar "cur")))
(DTypeSig true "cursorClose" (TyFun (TyCon "SexpCursor") (TyCon "Unit")))
(DFunDef false "cursorClose" ((PVar "cur")) (EApp (EApp (EVar "stepIfMatched") (EApp (EVar "isCloseByte") (EApp (EVar "cursorPeek") (EVar "cur")))) (EVar "cur")))
(DTypeSig false "stopAt" (TyFun (TyCon "SexpCursor") (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "stopAt" ((PVar "cur") (PVar "p") (PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "cursorStep") (EVar "cur")) (EVar "p"))) (DoExpr (EVar "v"))))
(DTypeSig false "digitsInto" (TyFun (TyCon "SexpCursor") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Int"))))))
(DFunDef false "digitsInto" ((PVar "cur") (PVar "p") (PVar "acc") (PVar "neg")) (EBlock (DoLet false false (PVar "b") (EIf (EBinOp "<" (EVar "p") (EFieldAccess (EVar "cur") "scLen")) (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EFieldAccess (EVar "cur") "scBytes")) (EUnOp "-" (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "b") (ELit (LInt 48))) (EBinOp "<=" (EVar "b") (ELit (LInt 57)))) (EBlock (DoLet false false (PVar "d") (EBinOp "-" (EVar "b") (ELit (LInt 48)))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "acc") (EBinOp "/" (EVar "intMinBound") (ELit (LInt 10)))) (EBinOp "&&" (EBinOp "==" (EVar "acc") (EBinOp "/" (EVar "intMinBound") (ELit (LInt 10)))) (EBinOp ">" (EVar "d") (EBinOp "-" (ELit (LInt 0)) (EBinOp "%" (EVar "intMinBound") (ELit (LInt 10))))))) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "digitsInto") (EVar "cur")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EVar "d"))) (EVar "neg"))))) (EBlock (DoExpr (EApp (EApp (EVar "cursorStep") (EVar "cur")) (EVar "p"))) (DoExpr (EIf (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "b") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "isSpecialByte") (EVar "b")))) (EBinOp "&&" (EApp (EVar "not") (EVar "neg")) (EBinOp "==" (EVar "acc") (EVar "intMinBound")))) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit (LInt 0))) (EIf (EVar "neg") (EVar "acc") (EBinOp "-" (ELit (LInt 0)) (EVar "acc"))))))))))
(DTypeSig true "cursorInt" (TyFun (TyCon "SexpCursor") (TyCon "Int")))
(DFunDef false "cursorInt" ((PVar "cur")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "cursorPeek") (EVar "cur"))) (DoLet false false (PVar "neg") (EBinOp "==" (EVar "c") (ELit (LInt 45)))) (DoLet false false (PVar "p") (EIf (EVar "neg") (EBinOp "+" (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value") (ELit (LInt 1))) (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value"))) (DoLet false false (PVar "first") (EIf (EBinOp "&&" (EVar "neg") (EBinOp "<" (EVar "p") (EFieldAccess (EVar "cur") "scLen"))) (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EFieldAccess (EVar "cur") "scBytes")) (EVar "c"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "first") (ELit (LInt 48))) (EBinOp ">" (EVar "first") (ELit (LInt 57)))) (EBlock (DoExpr (EApp (EApp (EVar "cursorStep") (EVar "cur")) (EVar "p"))) (DoExpr (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit (LInt 0))))) (EApp (EApp (EApp (EApp (EVar "digitsInto") (EVar "cur")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EBinOp "-" (ELit (LInt 48)) (EVar "first"))) (EVar "neg"))))))
(DTypeSig false "cursorSlice" (TyFun (TyCon "SexpCursor") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "cursorSlice" ((PVar "cur") (PVar "first") (PVar "start") (PVar "end")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "first") (ELit (LInt 128))) (EBinOp "<" (EVar "first") (ELit (LInt 192)))) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "byteBlockMake") (EBinOp "-" (EVar "end") (EVar "start")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "byteBlockBlit") (EFieldAccess (EVar "cur") "scBytes")) (EVar "start")) (EVar "bytes")) (ELit (LInt 0))) (EBinOp "-" (EVar "end") (EVar "start")))) (DoExpr (EApp (EVar "byteBlockToString") (EVar "bytes")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "end")) (EFieldAccess (EVar "cur") "scText")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "cursorAtom" (TyFun (TyCon "SexpCursor") (TyCon "String")))
(DFunDef false "cursorAtom" ((PVar "cur")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "cursorPeek") (EVar "cur"))) (DoLet false false (PVar "p") (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value")) (DoExpr (EIf (EApp (EVar "isQuoteByte") (EVar "c")) (EMatch (EApp (EApp (EApp (EApp (EVar "scanQuote") (EFieldAccess (EVar "cur") "scBytes")) (EFieldAccess (EVar "cur") "scLen")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "False")) (arm (PTuple (PVar "e") (PVar "esc")) () (EIf (EBinOp "<" (EVar "e") (ELit (LInt 0))) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit (LString ""))) (EBlock (DoExpr (EApp (EApp (EVar "cursorStep") (EVar "cur")) (EBinOp "+" (EVar "e") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "quotedText") (EFieldAccess (EVar "cur") "scText")) (EFieldAccess (EVar "cur") "scBytes")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "e")) (EVar "esc"))))))) (EIf (EBinOp "||" (EBinOp "<" (EVar "c") (ELit (LInt 0))) (EApp (EVar "isSpecialByte") (EVar "c"))) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit (LString ""))) (EBlock (DoLet false false (PVar "e") (EApp (EApp (EApp (EVar "bareEnd") (EFieldAccess (EVar "cur") "scBytes")) (EFieldAccess (EVar "cur") "scLen")) (EVar "p"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EVar "e") (EFieldAccess (EVar "cur") "scLen")) (EApp (EVar "isStrayByte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "e")) (EFieldAccess (EVar "cur") "scBytes")))) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit (LString ""))) (EBlock (DoExpr (EApp (EApp (EVar "cursorStep") (EVar "cur")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "cursorSlice") (EVar "cur")) (EVar "c")) (EVar "p")) (EVar "e"))))))))))))
(DTypeSig true "cursorChar" (TyFun (TyCon "SexpCursor") (TyCon "Int")))
(DFunDef false "cursorChar" ((PVar "cur")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "cursorPeek") (EVar "cur"))) (DoLet false false (PVar "p") (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value")) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "c") (ELit (LInt 0))) (EApp (EVar "isSpecialByte") (EVar "c"))) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit (LInt 0))) (EIf (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EVar "p") (ELit (LInt 1))) (EFieldAccess (EVar "cur") "scLen")) (EApp (EVar "not") (EApp (EVar "isSpecialByte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EFieldAccess (EVar "cur") "scBytes"))))) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "stopAt") (EVar "cur")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "c")))))))
(DTypeSig true "cursorList" (TyFun (TyFun (TyCon "SexpCursor") (TyVar "a")) (TyFun (TyCon "SexpCursor") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "cursorList" ((PVar "f") (PVar "cur")) (EBlock (DoExpr (EApp (EVar "cursorOpen") (EVar "cur"))) (DoExpr (EApp (EApp (EApp (EVar "cursorItems") (EVar "f")) (EVar "cur")) (EListLit)))))
(DTypeSig false "cursorItems" (TyFun (TyFun (TyCon "SexpCursor") (TyVar "a")) (TyFun (TyCon "SexpCursor") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "cursorItems" ((PVar "f") (PVar "cur") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "acc")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "cursorPeek") (EVar "cur"))) (DoExpr (EIf (EApp (EVar "isCloseByte") (EVar "c")) (EBlock (DoExpr (EApp (EVar "cursorAdvance") (EVar "cur"))) (DoExpr (EApp (EVar "reverse") (EVar "acc")))) (EIf (EBinOp "<" (EVar "c") (ELit (LInt 0))) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (EApp (EVar "reverse") (EVar "acc"))) (EApp (EVar "go") (EBinOp "::" (EApp (EVar "f") (EVar "cur")) (EVar "acc")))))))))) (EApp (EVar "go") (EVar "acc0"))))
(DTypeSig false "shapeError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyVar "a")))))
(DFunDef false "shapeError" ((PVar "path") (PVar "what")) (EApp (EVar "Err") (ERecordCreate "SexpError" ((fa "seOffset" (ELit (LInt 0))) (fa "sePath" (EVar "path")) (fa "seWhat" (EVar "what"))))))
(DTypeSig true "expectAtom" (TyFun (TyCon "String") (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyCon "String")))))
(DFunDef false "expectAtom" (PWild (PCon "SAtom" (PVar "s"))) (EApp (EVar "Ok") (EVar "s")))
(DFunDef false "expectAtom" ((PVar "path") PWild) (EApp (EApp (EVar "shapeError") (EVar "path")) (ELit (LString "expected an atom"))))
(DTypeSig true "atomInt" (TyFun (TyCon "String") (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyCon "Int")))))
(DFunDef false "atomInt" ((PVar "path") (PVar "node")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EVar "path")) (EVar "node"))) (ELam ((PVar "s")) (EMatch (EApp (EVar "stringToInt") (EVar "s")) (arm (PCon "Some" (PVar "n")) ((GBool (EBinOp "==" (EApp (EVar "intToString") (EVar "n")) (EVar "s")))) (EApp (EVar "Ok") (EVar "n"))) (arm PWild () (EApp (EApp (EVar "shapeError") (EVar "path")) (ELit (LString "expected an integer"))))))))
(DTypeSig true "atomBool" (TyFun (TyCon "String") (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyCon "Bool")))))
(DFunDef false "atomBool" ((PVar "path") (PVar "node")) (EMatch (EApp (EApp (EVar "expectAtom") (EVar "path")) (EVar "node")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PLit (LString "true"))) () (EApp (EVar "Ok") (EVar "True"))) (arm (PCon "Ok" (PLit (LString "false"))) () (EApp (EVar "Ok") (EVar "False"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "shapeError") (EVar "path")) (ELit (LString "expected true or false"))))))
(DTypeSig true "cursorSkip" (TyFun (TyCon "SexpCursor") (TyCon "Unit")))
(DFunDef false "cursorSkip" ((PVar "cur")) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EApp (EVar "skipWsAt") (EFieldAccess (EVar "cur") "scBytes")) (EFieldAccess (EVar "cur") "scLen")) (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value"))) (DoExpr (EApp (EApp (EVar "cursorStep") (EVar "cur")) (EApp (EApp (EApp (EApp (EApp (EVar "skipNodeAt") (EFieldAccess (EVar "cur") "scBytes")) (EFieldAccess (EVar "cur") "scLen")) (EVar "p")) (ELit (LInt 0))) (EVar "False"))))))
(DTypeSig true "cursorSkipText" (TyFun (TyCon "SexpCursor") (TyCon "String")))
(DFunDef false "cursorSkipText" ((PVar "cur")) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EApp (EVar "skipWsAt") (EFieldAccess (EVar "cur") "scBytes")) (EFieldAccess (EVar "cur") "scLen")) (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value"))) (DoLet false false (PVar "e") (EApp (EApp (EApp (EApp (EApp (EVar "skipNodeAt") (EFieldAccess (EVar "cur") "scBytes")) (EFieldAccess (EVar "cur") "scLen")) (EVar "p")) (ELit (LInt 0))) (EVar "False"))) (DoExpr (EApp (EApp (EVar "cursorStep") (EVar "cur")) (EVar "e"))) (DoExpr (EIf (EBinOp "||" (EBinOp ">=" (EVar "p") (EFieldAccess (EVar "cur") "scLen")) (EBinOp "<=" (EVar "e") (EVar "p"))) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit (LString ""))) (EApp (EApp (EApp (EApp (EVar "cursorSlice") (EVar "cur")) (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EFieldAccess (EVar "cur") "scBytes"))) (EVar "p")) (EVar "e"))))))
(DTypeSig false "skipNodeAt" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Int")))))))
(DFunDef false "skipNodeAt" ((PVar "b") (PVar "n") (PVar "p") (PVar "depth") (PVar "inQ")) (EIf (EBinOp ">=" (EVar "p") (EVar "n")) (EVar "n") (EIf (EVar "inQ") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EVar "b"))) (DoExpr (EIf (EApp (EVar "isBackslashByte") (EVar "c")) (EApp (EApp (EApp (EApp (EApp (EVar "skipNodeAt") (EVar "b")) (EVar "n")) (EBinOp "+" (EVar "p") (ELit (LInt 2)))) (EVar "depth")) (EVar "True")) (EIf (EApp (EVar "isQuoteByte") (EVar "c")) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "+" (EVar "p") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EApp (EVar "skipNodeAt") (EVar "b")) (EVar "n")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "depth")) (EVar "False"))) (EApp (EApp (EApp (EApp (EApp (EVar "skipNodeAt") (EVar "b")) (EVar "n")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "depth")) (EVar "True")))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EVar "b"))) (DoExpr (EIf (EApp (EVar "isOpenByte") (EVar "c")) (EApp (EApp (EApp (EApp (EApp (EVar "skipNodeAt") (EVar "b")) (EVar "n")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "False")) (EIf (EApp (EVar "isCloseByte") (EVar "c")) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EVar "p") (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 1))) (EBinOp "+" (EVar "p") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EApp (EVar "skipNodeAt") (EVar "b")) (EVar "n")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "False")))) (EIf (EApp (EVar "isQuoteByte") (EVar "c")) (EApp (EApp (EApp (EApp (EApp (EVar "skipNodeAt") (EVar "b")) (EVar "n")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "depth")) (EVar "True")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isWsByte") (EVar "c"))) (EVar "p") (EApp (EApp (EApp (EApp (EApp (EVar "skipNodeAt") (EVar "b")) (EVar "n")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "depth")) (EVar "False")))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "SExp" () ((variant "SAtom" (ConPos (TyCon "String"))) (variant "SList" (ConPos (TyApp (TyCon "List") (TyCon "SExp"))))) ())
(DImpl true "Eq" ((TyCon "SExp")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SAtom" (PVar "$der$a0")) (PCon "SAtom" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "SList" (PVar "$der$a0")) (PCon "SList" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SExp")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SAtom" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "SAtom ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "SList" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "SList ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "SexpError" () ((variant "SexpError" (ConNamed (field "seOffset" (TyCon "Int")) (field "sePath" (TyCon "String")) (field "seWhat" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "SexpError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "SexpError" ((rf "seOffset" (PVar "$der$a0")) (rf "sePath" (PVar "$der$a1")) (rf "seWhat" (PVar "$der$a2"))) false) (PRec "SexpError" ((rf "seOffset" (PVar "$der$b0")) (rf "sePath" (PVar "$der$b1")) (rf "seWhat" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "SexpError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "SexpError" ((rf "seOffset" (PVar "$der$a0")) (rf "sePath" (PVar "$der$a1")) (rf "seWhat" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SexpError {")) (ELit (LString " seOffset = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", sePath = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", seWhat = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "isOpenByte" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isOpenByte" ((PVar "b")) (EBinOp "==" (EVar "b") (ELit (LInt 40))))
(DTypeSig true "isCloseByte" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isCloseByte" ((PVar "b")) (EBinOp "==" (EVar "b") (ELit (LInt 41))))
(DTypeSig false "isQuoteByte" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isQuoteByte" ((PVar "b")) (EBinOp "==" (EVar "b") (ELit (LInt 34))))
(DTypeSig false "isSemiByte" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isSemiByte" ((PVar "b")) (EBinOp "==" (EVar "b") (ELit (LInt 59))))
(DTypeSig false "isBackslashByte" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isBackslashByte" ((PVar "b")) (EBinOp "==" (EVar "b") (ELit (LInt 92))))
(DTypeSig false "isWsByte" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isWsByte" ((PVar "b")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "b") (ELit (LInt 32))) (EBinOp "==" (EVar "b") (ELit (LInt 10)))) (EBinOp "==" (EVar "b") (ELit (LInt 9)))))
(DTypeSig false "isSpecialByte" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isSpecialByte" ((PVar "b")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isWsByte") (EVar "b")) (EApp (EVar "isOpenByte") (EVar "b"))) (EApp (EVar "isCloseByte") (EVar "b"))) (EApp (EVar "isStrayByte") (EVar "b"))))
(DTypeSig false "escapeInto" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "ByteBlock") (TyCon "Int")))))
(DFunDef false "escapeInto" ((PVar "input") (PVar "n") (PVar "output")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "j")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "j") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "b") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "input"))) (DoLet false false (PVar "escaped") (EMatch (EVar "b") (arm (PLit (LInt 34)) () (ELit (LInt 34))) (arm (PLit (LInt 92)) () (ELit (LInt 92))) (arm (PLit (LInt 10)) () (ELit (LInt 110))) (arm (PLit (LInt 13)) () (ELit (LInt 114))) (arm (PLit (LInt 9)) () (ELit (LInt 116))) (arm PWild () (ELit (LInt 0))))) (DoExpr (EIf (EBinOp "==" (EVar "escaped") (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "j")) (EVar "b")) (EVar "output"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "j") (ELit (LInt 1)))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "j")) (ELit (LInt 92))) (EVar "output"))) (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EVar "escaped")) (EVar "output"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "j") (ELit (LInt 2))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 1)))))
(DTypeSig false "renderAtom" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "renderAtom" ((PVar "s")) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "byteBlockFromString") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "byteBlockLength") (EVar "bytes"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "bareEnd") (EVar "bytes")) (EVar "n")) (ELit (LInt 0))) (EVar "n"))) (EVar "s") (EBlock (DoLet false false (PVar "out") (EApp (EVar "byteBlockMake") (EBinOp "+" (EBinOp "*" (EVar "n") (ELit (LInt 2))) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (ELit (LInt 0))) (ELit (LInt 34))) (EVar "out"))) (DoLet false false (PVar "end") (EApp (EApp (EApp (EVar "escapeInto") (EVar "bytes")) (EVar "n")) (EVar "out"))) (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "end")) (ELit (LInt 34))) (EVar "out"))) (DoExpr (EApp (EVar "byteBlockToString") (EApp (EApp (EVar "byteBlockCopyUnsafe") (EBinOp "+" (EVar "end") (ELit (LInt 1)))) (EVar "out")))))))))
(DTypeSig true "atomText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "atomText" ((PVar "s")) (EApp (EVar "renderAtom") (EVar "s")))
(DTypeSig true "renderSExp" (TyFun (TyCon "SExp") (TyCon "String")))
(DFunDef false "renderSExp" ((PCon "SAtom" (PVar "s"))) (EApp (EVar "renderAtom") (EVar "s")))
(DFunDef false "renderSExp" ((PVar "node")) (EApp (EVar "stringConcat") (EApp (EVar "reverse") (EApp (EApp (EVar "renderPieces") (EVar "node")) (EListLit)))))
(DTypeSig false "renderPieces" (TyFun (TyCon "SExp") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "renderPieces" ((PCon "SAtom" (PVar "s")) (PVar "acc")) (EBinOp "::" (EApp (EVar "renderAtom") (EVar "s")) (EVar "acc")))
(DFunDef false "renderPieces" ((PCon "SList" (PVar "items")) (PVar "acc")) (EBinOp "::" (ELit (LString ")")) (EApp (EApp (EVar "renderItems") (EVar "items")) (EBinOp "::" (ELit (LString "(")) (EVar "acc")))))
(DTypeSig false "renderItems" (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "renderItems" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "renderItems" ((PList (PVar "x")) (PVar "acc")) (EApp (EApp (EVar "renderPieces") (EVar "x")) (EVar "acc")))
(DFunDef false "renderItems" ((PCons (PVar "x") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "renderItems") (EVar "rest")) (EBinOp "::" (ELit (LString " ")) (EApp (EApp (EVar "renderPieces") (EVar "x")) (EVar "acc")))))
(DTypeSig false "failAt" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyVar "a")))))
(DFunDef false "failAt" ((PVar "off") (PVar "what")) (EApp (EVar "Err") (ERecordCreate "SexpError" ((fa "seOffset" (EVar "off")) (fa "sePath" (ELit (LString ""))) (fa "seWhat" (EVar "what"))))))
(DTypeSig false "skipWsAt" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipWsAt" ((PVar "b") (PVar "n") (PVar "p0")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "p") (EVar "n")) (EApp (EVar "isWsByte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EVar "b")))) (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "p") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "p0"))))
(DTypeSig false "bareEnd" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "bareEnd" ((PVar "b") (PVar "n") (PVar "p0")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "p") (EVar "n")) (EApp (EVar "not") (EApp (EVar "isSpecialByte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EVar "b"))))) (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "p") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "p0"))))
(DTypeSig false "isStrayByte" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isStrayByte" ((PVar "b")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isQuoteByte") (EVar "b")) (EApp (EVar "isSemiByte") (EVar "b"))) (EApp (EVar "isBackslashByte") (EVar "b"))) (EBinOp "==" (EVar "b") (ELit (LInt 13)))))
(DTypeSig false "scanQuote" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyTuple (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "scanQuote" ((PVar "b") (PVar "n") (PVar "p0") (PVar "esc0")) (ELetGroup ((lgb "go" (clause ((PVar "p") (PVar "esc")) (EIf (EBinOp ">=" (EVar "p") (EVar "n")) (ETuple (EUnOp "-" (ELit (LInt 1))) (EVar "esc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EVar "b"))) (DoExpr (EIf (EApp (EVar "isQuoteByte") (EVar "c")) (ETuple (EVar "p") (EVar "esc")) (EIf (EApp (EVar "isBackslashByte") (EVar "c")) (EIf (EBinOp ">=" (EBinOp "+" (EVar "p") (ELit (LInt 1))) (EVar "n")) (ETuple (EUnOp "-" (ELit (LInt 1))) (EVar "esc")) (EIf (EApp (EVar "isNone") (EApp (EVar "unescapeByte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "b")))) (ETuple (EBinOp "-" (EUnOp "-" (ELit (LInt 2))) (EVar "p")) (EVar "esc")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 2)))) (EVar "True")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "esc")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "p0")) (EVar "esc0"))))
(DTypeSig false "unescapeByte" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "unescapeByte" ((PLit (LInt 34))) (EApp (EVar "Some") (ELit (LInt 34))))
(DFunDef false "unescapeByte" ((PLit (LInt 92))) (EApp (EVar "Some") (ELit (LInt 92))))
(DFunDef false "unescapeByte" ((PLit (LInt 110))) (EApp (EVar "Some") (ELit (LInt 10))))
(DFunDef false "unescapeByte" ((PLit (LInt 116))) (EApp (EVar "Some") (ELit (LInt 9))))
(DFunDef false "unescapeByte" ((PLit (LInt 114))) (EApp (EVar "Some") (ELit (LInt 13))))
(DFunDef false "unescapeByte" (PWild) (EVar "None"))
(DTypeSig false "unescapeGo" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "unescapeGo" ((PVar "b") (PVar "i0") (PVar "j") (PVar "out") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "j")) (EVar "k") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "b"))) (DoExpr (EIf (EApp (EVar "isBackslashByte") (EVar "c")) (EBlock (DoLet false false (PVar "letter") (EApp (EApp (EVar "byteBlockGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "k")) (EApp (EApp (EVar "optionOr") (EVar "letter")) (EApp (EVar "unescapeByte") (EVar "letter")))) (EVar "out"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "k")) (EVar "c")) (EVar "out"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "k0"))))
(DTypeSig false "quotedText" (TyFun (TyCon "String") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "String")))))))
(DFunDef false "quotedText" ((PVar "text") (PVar "b") (PVar "i") (PVar "j") (PVar "esc")) (EIf (EVar "esc") (EBlock (DoLet false false (PVar "out") (EApp (EVar "byteBlockMake") (EBinOp "-" (EVar "j") (EVar "i")))) (DoLet false false (PVar "k") (EApp (EApp (EApp (EApp (EApp (EVar "unescapeGo") (EVar "b")) (EVar "i")) (EVar "j")) (EVar "out")) (ELit (LInt 0)))) (DoExpr (EApp (EVar "byteBlockToString") (EApp (EApp (EVar "byteBlockCopyUnsafe") (EVar "k")) (EVar "out"))))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "i")) (EVar "j")) (EVar "text")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Private "SexpInput" () ((variant "SexpInput" (ConNamed (field "text" (TyCon "String")) (field "bytes" (TyCon "ByteBlock")) (field "size" (TyCon "Int"))))) ())
(DData Private "OpenLists" () ((variant "Root" (ConPos)) (variant "Parent" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyCon "SExp")) (TyCon "OpenLists")))) ())
(DTypeSig false "readNodes" (TyFun (TyCon "SexpInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyCon "OpenLists") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyCon "SExp"))))))))
(DFunDef false "readNodes" ((PVar "input") (PVar "pos") (PVar "open") (PVar "items") (PVar "parents")) (EBlock (DoLet false false (PVar "bytes") (EFieldAccess (EVar "input") "bytes")) (DoLet false false (PVar "n") (EFieldAccess (EVar "input") "size")) (DoLet false false (PVar "p") (EApp (EApp (EApp (EVar "skipWsAt") (EVar "bytes")) (EVar "n")) (EVar "pos"))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (EVar "n")) (EIf (EBinOp "<" (EVar "open") (ELit (LInt 0))) (EApp (EApp (EVar "failAt") (EVar "p")) (ELit (LString "empty input"))) (EApp (EApp (EVar "failAt") (EVar "open")) (ELit (LString "unbalanced open paren")))) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EVar "bytes"))) (DoExpr (EIf (EApp (EVar "isOpenByte") (EVar "c")) (EIf (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EVar "p") (ELit (LInt 1))) (EVar "n")) (EApp (EVar "isCloseByte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "bytes")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepNode") (EVar "input")) (EBinOp "+" (EVar "p") (ELit (LInt 2)))) (EVar "open")) (EVar "items")) (EVar "parents")) (EApp (EVar "SList") (EListLit))) (EApp (EApp (EApp (EApp (EApp (EVar "readNodes") (EVar "input")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "p")) (EListLit)) (EApp (EApp (EApp (EVar "Parent") (EVar "open")) (EVar "items")) (EVar "parents")))) (EIf (EApp (EVar "isCloseByte") (EVar "c")) (EMatch (EVar "parents") (arm (PCon "Root") () (EApp (EApp (EVar "failAt") (EVar "p")) (ELit (LString "unbalanced close paren")))) (arm (PCon "Parent" (PVar "outer") (PVar "before") (PVar "rest")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepNode") (EVar "input")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "outer")) (EVar "before")) (EVar "rest")) (EApp (EVar "SList") (EApp (EVar "reverse") (EVar "items")))))) (EIf (EApp (EVar "isQuoteByte") (EVar "c")) (EMatch (EApp (EApp (EApp (EApp (EVar "scanQuote") (EVar "bytes")) (EVar "n")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "False")) (arm (PTuple (PVar "e") (PVar "esc")) () (EIf (EBinOp ">=" (EVar "e") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepNode") (EVar "input")) (EBinOp "+" (EVar "e") (ELit (LInt 1)))) (EVar "open")) (EVar "items")) (EVar "parents")) (EApp (EVar "SAtom") (EApp (EApp (EApp (EApp (EApp (EVar "quotedText") (EFieldAccess (EVar "input") "text")) (EVar "bytes")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "e")) (EVar "esc")))) (EIf (EBinOp "==" (EVar "e") (EUnOp "-" (ELit (LInt 1)))) (EApp (EApp (EVar "failAt") (EVar "p")) (ELit (LString "unterminated string"))) (EApp (EApp (EVar "failAt") (EBinOp "-" (EUnOp "-" (ELit (LInt 2))) (EVar "e"))) (ELit (LString "bad escape"))))))) (EIf (EBinOp "||" (EApp (EVar "isSemiByte") (EVar "c")) (EApp (EVar "isBackslashByte") (EVar "c"))) (EApp (EApp (EVar "failAt") (EVar "p")) (ELit (LString "unexpected character outside a quoted atom"))) (EBlock (DoLet false false (PVar "e") (EApp (EApp (EApp (EVar "bareEnd") (EVar "bytes")) (EVar "n")) (EVar "p"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EVar "e") (EVar "n")) (EApp (EVar "isStrayByte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "e")) (EVar "bytes")))) (EApp (EApp (EVar "failAt") (EVar "e")) (ELit (LString "unexpected character inside a bare atom"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepNode") (EVar "input")) (EVar "e")) (EVar "open")) (EVar "items")) (EVar "parents")) (EApp (EVar "SAtom") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "p")) (EVar "e")) (EFieldAccess (EVar "input") "text")))))))))))))))))
(DTypeSig false "keepNode" (TyFun (TyCon "SexpInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyCon "OpenLists") (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyCon "SExp")))))))))
(DFunDef false "keepNode" ((PVar "input") (PVar "pos") (PVar "open") (PVar "items") (PVar "parents") (PVar "item")) (EIf (EBinOp ">=" (EVar "open") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EVar "readNodes") (EVar "input")) (EVar "pos")) (EVar "open")) (EBinOp "::" (EVar "item") (EVar "items"))) (EVar "parents")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "skipWsAt") (EFieldAccess (EVar "input") "bytes")) (EFieldAccess (EVar "input") "size")) (EVar "pos"))) (DoExpr (EIf (EBinOp ">=" (EVar "next") (EFieldAccess (EVar "input") "size")) (EApp (EVar "Ok") (EVar "item")) (EApp (EApp (EVar "failAt") (EVar "next")) (ELit (LString "trailing text after the first node"))))))))
(DTypeSig true "parseSExp" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyCon "SExp"))))
(DFunDef false "parseSExp" ((PVar "text")) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "byteBlockFromString") (EVar "text"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "readNodes") (EApp (EApp (EApp (EVar "SexpInput") (EVar "text")) (EVar "bytes")) (EApp (EVar "byteBlockLength") (EVar "bytes")))) (ELit (LInt 0))) (EUnOp "-" (ELit (LInt 1)))) (EListLit)) (EVar "Root")))))
(DData Abstract "SexpCursor" () ((variant "SexpCursor" (ConNamed (field "scText" (TyCon "String")) (field "scBytes" (TyCon "ByteBlock")) (field "scLen" (TyCon "Int")) (field "scPos" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "scFailAt" (TyApp (TyCon "Ref") (TyCon "Int")))))) ())
(DTypeSig true "cursorOf" (TyFun (TyCon "String") (TyCon "SexpCursor")))
(DFunDef false "cursorOf" ((PVar "text")) (EBlock (DoLet false false (PVar "b") (EApp (EVar "byteBlockFromString") (EVar "text"))) (DoExpr (ERecordCreate "SexpCursor" ((fa "scText" (EVar "text")) (fa "scBytes" (EVar "b")) (fa "scLen" (EApp (EVar "byteBlockLength") (EVar "b"))) (fa "scPos" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "scFailAt" (EApp (EVar "Ref") (EUnOp "-" (ELit (LInt 1))))))))))
(DTypeSig true "cursorFailed" (TyFun (TyCon "SexpCursor") (TyCon "Bool")))
(DFunDef false "cursorFailed" ((PVar "cur")) (EBinOp ">=" (EFieldAccess (EFieldAccess (EVar "cur") "scFailAt") "value") (ELit (LInt 0))))
(DTypeSig true "cursorOffset" (TyFun (TyCon "SexpCursor") (TyCon "Int")))
(DFunDef false "cursorOffset" ((PVar "cur")) (EIf (EApp (EVar "cursorFailed") (EVar "cur")) (EFieldAccess (EFieldAccess (EVar "cur") "scFailAt") "value") (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value")))
(DTypeSig true "cursorFail" (TyFun (TyCon "SexpCursor") (TyFun (TyVar "a") (TyVar "a"))))
(DFunDef false "cursorFail" ((PVar "cur") (PVar "v")) (EIf (EApp (EVar "cursorFailed") (EVar "cur")) (EVar "v") (EBlock (DoLet false false (PVar "at") (EFieldAccess (EVar "cur") "scFailAt")) (DoLet false false (PVar "r") (EFieldAccess (EVar "cur") "scPos")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "at")) (EFieldAccess (EVar "r") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EFieldAccess (EVar "cur") "scLen"))) (DoExpr (EVar "v")))))
(DTypeSig false "cursorStep" (TyFun (TyCon "SexpCursor") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "cursorStep" ((PVar "cur") (PVar "to")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "cur") "scPos")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EVar "to")))))
(DTypeSig true "cursorAdvance" (TyFun (TyCon "SexpCursor") (TyCon "Unit")))
(DFunDef false "cursorAdvance" ((PVar "cur")) (EApp (EApp (EVar "cursorStep") (EVar "cur")) (EBinOp "+" (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value") (ELit (LInt 1)))))
(DTypeSig true "cursorPeek" (TyFun (TyCon "SexpCursor") (TyCon "Int")))
(DFunDef false "cursorPeek" ((PVar "cur")) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EApp (EVar "skipWsAt") (EFieldAccess (EVar "cur") "scBytes")) (EFieldAccess (EVar "cur") "scLen")) (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value"))) (DoExpr (EApp (EApp (EVar "cursorStep") (EVar "cur")) (EVar "p"))) (DoExpr (EIf (EBinOp "<" (EVar "p") (EFieldAccess (EVar "cur") "scLen")) (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EFieldAccess (EVar "cur") "scBytes")) (EUnOp "-" (ELit (LInt 1)))))))
(DTypeSig true "cursorAtEnd" (TyFun (TyCon "SexpCursor") (TyCon "Bool")))
(DFunDef false "cursorAtEnd" ((PVar "cur")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "cursorFailed") (EVar "cur"))) (EBinOp ">=" (EApp (EApp (EApp (EVar "skipWsAt") (EFieldAccess (EVar "cur") "scBytes")) (EFieldAccess (EVar "cur") "scLen")) (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value")) (EFieldAccess (EVar "cur") "scLen"))))
(DTypeSig false "stepIfMatched" (TyFun (TyCon "Bool") (TyFun (TyCon "SexpCursor") (TyCon "Unit"))))
(DFunDef false "stepIfMatched" ((PVar "matched") (PVar "cur")) (EIf (EVar "matched") (EApp (EVar "cursorAdvance") (EVar "cur")) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit LUnit))))
(DTypeSig true "cursorOpen" (TyFun (TyCon "SexpCursor") (TyCon "Unit")))
(DFunDef false "cursorOpen" ((PVar "cur")) (EApp (EApp (EVar "stepIfMatched") (EApp (EVar "isOpenByte") (EApp (EVar "cursorPeek") (EVar "cur")))) (EVar "cur")))
(DTypeSig true "cursorClose" (TyFun (TyCon "SexpCursor") (TyCon "Unit")))
(DFunDef false "cursorClose" ((PVar "cur")) (EApp (EApp (EVar "stepIfMatched") (EApp (EVar "isCloseByte") (EApp (EVar "cursorPeek") (EVar "cur")))) (EVar "cur")))
(DTypeSig false "stopAt" (TyFun (TyCon "SexpCursor") (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "stopAt" ((PVar "cur") (PVar "p") (PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "cursorStep") (EVar "cur")) (EVar "p"))) (DoExpr (EVar "v"))))
(DTypeSig false "digitsInto" (TyFun (TyCon "SexpCursor") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Int"))))))
(DFunDef false "digitsInto" ((PVar "cur") (PVar "p") (PVar "acc") (PVar "neg")) (EBlock (DoLet false false (PVar "b") (EIf (EBinOp "<" (EVar "p") (EFieldAccess (EVar "cur") "scLen")) (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EFieldAccess (EVar "cur") "scBytes")) (EUnOp "-" (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "b") (ELit (LInt 48))) (EBinOp "<=" (EVar "b") (ELit (LInt 57)))) (EBlock (DoLet false false (PVar "d") (EBinOp "-" (EVar "b") (ELit (LInt 48)))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "acc") (EBinOp "/" (EVar "intMinBound") (ELit (LInt 10)))) (EBinOp "&&" (EBinOp "==" (EVar "acc") (EBinOp "/" (EVar "intMinBound") (ELit (LInt 10)))) (EBinOp ">" (EVar "d") (EBinOp "-" (ELit (LInt 0)) (EBinOp "%" (EVar "intMinBound") (ELit (LInt 10))))))) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "digitsInto") (EVar "cur")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EVar "d"))) (EVar "neg"))))) (EBlock (DoExpr (EApp (EApp (EVar "cursorStep") (EVar "cur")) (EVar "p"))) (DoExpr (EIf (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "b") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "isSpecialByte") (EVar "b")))) (EBinOp "&&" (EApp (EVar "not") (EVar "neg")) (EBinOp "==" (EVar "acc") (EVar "intMinBound")))) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit (LInt 0))) (EIf (EVar "neg") (EVar "acc") (EBinOp "-" (ELit (LInt 0)) (EVar "acc"))))))))))
(DTypeSig true "cursorInt" (TyFun (TyCon "SexpCursor") (TyCon "Int")))
(DFunDef false "cursorInt" ((PVar "cur")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "cursorPeek") (EVar "cur"))) (DoLet false false (PVar "neg") (EBinOp "==" (EVar "c") (ELit (LInt 45)))) (DoLet false false (PVar "p") (EIf (EVar "neg") (EBinOp "+" (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value") (ELit (LInt 1))) (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value"))) (DoLet false false (PVar "first") (EIf (EBinOp "&&" (EVar "neg") (EBinOp "<" (EVar "p") (EFieldAccess (EVar "cur") "scLen"))) (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EFieldAccess (EVar "cur") "scBytes")) (EVar "c"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "first") (ELit (LInt 48))) (EBinOp ">" (EVar "first") (ELit (LInt 57)))) (EBlock (DoExpr (EApp (EApp (EVar "cursorStep") (EVar "cur")) (EVar "p"))) (DoExpr (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit (LInt 0))))) (EApp (EApp (EApp (EApp (EVar "digitsInto") (EVar "cur")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EBinOp "-" (ELit (LInt 48)) (EVar "first"))) (EVar "neg"))))))
(DTypeSig false "cursorSlice" (TyFun (TyCon "SexpCursor") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "cursorSlice" ((PVar "cur") (PVar "first") (PVar "start") (PVar "end")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "first") (ELit (LInt 128))) (EBinOp "<" (EVar "first") (ELit (LInt 192)))) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "byteBlockMake") (EBinOp "-" (EVar "end") (EVar "start")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "byteBlockBlit") (EFieldAccess (EVar "cur") "scBytes")) (EVar "start")) (EVar "bytes")) (ELit (LInt 0))) (EBinOp "-" (EVar "end") (EVar "start")))) (DoExpr (EApp (EVar "byteBlockToString") (EVar "bytes")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "end")) (EFieldAccess (EVar "cur") "scText")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "cursorAtom" (TyFun (TyCon "SexpCursor") (TyCon "String")))
(DFunDef false "cursorAtom" ((PVar "cur")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "cursorPeek") (EVar "cur"))) (DoLet false false (PVar "p") (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value")) (DoExpr (EIf (EApp (EVar "isQuoteByte") (EVar "c")) (EMatch (EApp (EApp (EApp (EApp (EVar "scanQuote") (EFieldAccess (EVar "cur") "scBytes")) (EFieldAccess (EVar "cur") "scLen")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "False")) (arm (PTuple (PVar "e") (PVar "esc")) () (EIf (EBinOp "<" (EVar "e") (ELit (LInt 0))) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit (LString ""))) (EBlock (DoExpr (EApp (EApp (EVar "cursorStep") (EVar "cur")) (EBinOp "+" (EVar "e") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "quotedText") (EFieldAccess (EVar "cur") "scText")) (EFieldAccess (EVar "cur") "scBytes")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "e")) (EVar "esc"))))))) (EIf (EBinOp "||" (EBinOp "<" (EVar "c") (ELit (LInt 0))) (EApp (EVar "isSpecialByte") (EVar "c"))) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit (LString ""))) (EBlock (DoLet false false (PVar "e") (EApp (EApp (EApp (EVar "bareEnd") (EFieldAccess (EVar "cur") "scBytes")) (EFieldAccess (EVar "cur") "scLen")) (EVar "p"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EVar "e") (EFieldAccess (EVar "cur") "scLen")) (EApp (EVar "isStrayByte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "e")) (EFieldAccess (EVar "cur") "scBytes")))) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit (LString ""))) (EBlock (DoExpr (EApp (EApp (EVar "cursorStep") (EVar "cur")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "cursorSlice") (EVar "cur")) (EVar "c")) (EVar "p")) (EVar "e"))))))))))))
(DTypeSig true "cursorChar" (TyFun (TyCon "SexpCursor") (TyCon "Int")))
(DFunDef false "cursorChar" ((PVar "cur")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "cursorPeek") (EVar "cur"))) (DoLet false false (PVar "p") (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value")) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "c") (ELit (LInt 0))) (EApp (EVar "isSpecialByte") (EVar "c"))) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit (LInt 0))) (EIf (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EVar "p") (ELit (LInt 1))) (EFieldAccess (EVar "cur") "scLen")) (EApp (EVar "not") (EApp (EVar "isSpecialByte") (EApp (EApp (EVar "byteBlockGetUnsafe") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EFieldAccess (EVar "cur") "scBytes"))))) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "stopAt") (EVar "cur")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "c")))))))
(DTypeSig true "cursorList" (TyFun (TyFun (TyCon "SexpCursor") (TyVar "a")) (TyFun (TyCon "SexpCursor") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "cursorList" ((PVar "f") (PVar "cur")) (EBlock (DoExpr (EApp (EVar "cursorOpen") (EVar "cur"))) (DoExpr (EApp (EApp (EApp (EVar "cursorItems") (EVar "f")) (EVar "cur")) (EListLit)))))
(DTypeSig false "cursorItems" (TyFun (TyFun (TyCon "SexpCursor") (TyVar "a")) (TyFun (TyCon "SexpCursor") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "cursorItems" ((PVar "f") (PVar "cur") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "acc")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "cursorPeek") (EVar "cur"))) (DoExpr (EIf (EApp (EVar "isCloseByte") (EVar "c")) (EBlock (DoExpr (EApp (EVar "cursorAdvance") (EVar "cur"))) (DoExpr (EApp (EVar "reverse") (EVar "acc")))) (EIf (EBinOp "<" (EVar "c") (ELit (LInt 0))) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (EApp (EVar "reverse") (EVar "acc"))) (EApp (EVar "go") (EBinOp "::" (EApp (EVar "f") (EVar "cur")) (EVar "acc")))))))))) (EApp (EVar "go") (EVar "acc0"))))
(DTypeSig false "shapeError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyVar "a")))))
(DFunDef false "shapeError" ((PVar "path") (PVar "what")) (EApp (EVar "Err") (ERecordCreate "SexpError" ((fa "seOffset" (ELit (LInt 0))) (fa "sePath" (EVar "path")) (fa "seWhat" (EVar "what"))))))
(DTypeSig true "expectAtom" (TyFun (TyCon "String") (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyCon "String")))))
(DFunDef false "expectAtom" (PWild (PCon "SAtom" (PVar "s"))) (EApp (EVar "Ok") (EVar "s")))
(DFunDef false "expectAtom" ((PVar "path") PWild) (EApp (EApp (EVar "shapeError") (EVar "path")) (ELit (LString "expected an atom"))))
(DTypeSig true "atomInt" (TyFun (TyCon "String") (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyCon "Int")))))
(DFunDef false "atomInt" ((PVar "path") (PVar "node")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EVar "path")) (EVar "node"))) (ELam ((PVar "s")) (EMatch (EApp (EVar "stringToInt") (EVar "s")) (arm (PCon "Some" (PVar "n")) ((GBool (EBinOp "==" (EApp (EVar "intToString") (EVar "n")) (EVar "s")))) (EApp (EVar "Ok") (EVar "n"))) (arm PWild () (EApp (EApp (EVar "shapeError") (EVar "path")) (ELit (LString "expected an integer"))))))))
(DTypeSig true "atomBool" (TyFun (TyCon "String") (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyCon "Bool")))))
(DFunDef false "atomBool" ((PVar "path") (PVar "node")) (EMatch (EApp (EApp (EVar "expectAtom") (EVar "path")) (EVar "node")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PLit (LString "true"))) () (EApp (EVar "Ok") (EVar "True"))) (arm (PCon "Ok" (PLit (LString "false"))) () (EApp (EVar "Ok") (EVar "False"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "shapeError") (EVar "path")) (ELit (LString "expected true or false"))))))
(DTypeSig true "cursorSkip" (TyFun (TyCon "SexpCursor") (TyCon "Unit")))
(DFunDef false "cursorSkip" ((PVar "cur")) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EApp (EVar "skipWsAt") (EFieldAccess (EVar "cur") "scBytes")) (EFieldAccess (EVar "cur") "scLen")) (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value"))) (DoExpr (EApp (EApp (EVar "cursorStep") (EVar "cur")) (EApp (EApp (EApp (EApp (EApp (EVar "skipNodeAt") (EFieldAccess (EVar "cur") "scBytes")) (EFieldAccess (EVar "cur") "scLen")) (EVar "p")) (ELit (LInt 0))) (EVar "False"))))))
(DTypeSig true "cursorSkipText" (TyFun (TyCon "SexpCursor") (TyCon "String")))
(DFunDef false "cursorSkipText" ((PVar "cur")) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EApp (EVar "skipWsAt") (EFieldAccess (EVar "cur") "scBytes")) (EFieldAccess (EVar "cur") "scLen")) (EFieldAccess (EFieldAccess (EVar "cur") "scPos") "value"))) (DoLet false false (PVar "e") (EApp (EApp (EApp (EApp (EApp (EVar "skipNodeAt") (EFieldAccess (EVar "cur") "scBytes")) (EFieldAccess (EVar "cur") "scLen")) (EVar "p")) (ELit (LInt 0))) (EVar "False"))) (DoExpr (EApp (EApp (EVar "cursorStep") (EVar "cur")) (EVar "e"))) (DoExpr (EIf (EBinOp "||" (EBinOp ">=" (EVar "p") (EFieldAccess (EVar "cur") "scLen")) (EBinOp "<=" (EVar "e") (EVar "p"))) (EApp (EApp (EVar "cursorFail") (EVar "cur")) (ELit (LString ""))) (EApp (EApp (EApp (EApp (EVar "cursorSlice") (EVar "cur")) (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EFieldAccess (EVar "cur") "scBytes"))) (EVar "p")) (EVar "e"))))))
(DTypeSig false "skipNodeAt" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Int")))))))
(DFunDef false "skipNodeAt" ((PVar "b") (PVar "n") (PVar "p") (PVar "depth") (PVar "inQ")) (EIf (EBinOp ">=" (EVar "p") (EVar "n")) (EVar "n") (EIf (EVar "inQ") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EVar "b"))) (DoExpr (EIf (EApp (EVar "isBackslashByte") (EVar "c")) (EApp (EApp (EApp (EApp (EApp (EVar "skipNodeAt") (EVar "b")) (EVar "n")) (EBinOp "+" (EVar "p") (ELit (LInt 2)))) (EVar "depth")) (EVar "True")) (EIf (EApp (EVar "isQuoteByte") (EVar "c")) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "+" (EVar "p") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EApp (EVar "skipNodeAt") (EVar "b")) (EVar "n")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "depth")) (EVar "False"))) (EApp (EApp (EApp (EApp (EApp (EVar "skipNodeAt") (EVar "b")) (EVar "n")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "depth")) (EVar "True")))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EVar "b"))) (DoExpr (EIf (EApp (EVar "isOpenByte") (EVar "c")) (EApp (EApp (EApp (EApp (EApp (EVar "skipNodeAt") (EVar "b")) (EVar "n")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "False")) (EIf (EApp (EVar "isCloseByte") (EVar "c")) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EVar "p") (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 1))) (EBinOp "+" (EVar "p") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EApp (EVar "skipNodeAt") (EVar "b")) (EVar "n")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "False")))) (EIf (EApp (EVar "isQuoteByte") (EVar "c")) (EApp (EApp (EApp (EApp (EApp (EVar "skipNodeAt") (EVar "b")) (EVar "n")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "depth")) (EVar "True")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isWsByte") (EVar "c"))) (EVar "p") (EApp (EApp (EApp (EApp (EApp (EVar "skipNodeAt") (EVar "b")) (EVar "n")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "depth")) (EVar "False")))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
