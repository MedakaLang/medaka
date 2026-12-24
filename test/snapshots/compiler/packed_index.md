# META
source_lines=621
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/packed_index.mdk — a `RefIndex` as a few flat arrays, to be kept
-- between calls.
--
-- An index of a large project is millions of small cells, and what outlives the build
-- among them holds on to the memory of everything built beside them.  Here a binder
-- key and a file are numbers, a site is three integers, and the texts of the keys are
-- joined in chunks.  The queries answer as `tools/refindex.mdk`'s of the same names do,
-- except that a `Loc` leaves its file empty: the path beside it says it.

import array.{get as arrayAt}
import frontend.ast.{Loc(..)}
import hash_map.{HashMap, get as hmGet, insertInPlace as hmSet, new as hmNew}
import hash_map as H
import list.{reverse, unique}
import string.{join, split}
import tools.index_wire.{
  Reader,
  Writer,
  failed,
  getCount,
  getInt,
  getInts,
  getNatural,
  getTexts,
  putInt,
  putInts,
  putNatural,
  putTexts,
}
import tools.refindex.{LooseUse(..), RefIndex(..)}

-- [pxTexts] are the binder keys and the names of loose uses, each a number.  [pxSites]
-- holds the definitions, uses and import members of key `k` from row `pxSiteStart[k]`;
-- [pxTokens] the located occurrences of file `f` from row `pxTokenStart[f]`.
export data PackedIndex = PackedIndex {
  pxTexts : Texts,
  pxPaths : Array String,
  pxFiles : HashMap String Int,
  pxSites : Array Int,
  pxSiteStart : Array Int,
  pxTokens : Array Int,
  pxTokenStart : Array Int,
  pxLoose : Array Int,
}

-- # Texts

-- Numbered texts: [txChunks] joins them by newlines, `chunkSize` in each, [txHashes]
-- is the hash of each, and [txSlots] an open-addressed table of the numbers.
data Texts = Texts {
  txChunks : Array String,
  txHashes : Array Int,
  txSlots : Array Int,
}

chunkSize : Int
chunkSize = 256

packTexts : List String -> Texts
packTexts texts =
  let hashes = arrayFromList (map hashString texts)
  let slots = arrayMake (slotsFor (arrayLength hashes)) (-1)
  eachIndex (arrayLength hashes) (i =>
    let slot = freeSlot slots (arrayGetUnsafe i hashes)
    arraySetUnsafe slot i slots)
  Texts {
    txChunks = arrayFromList (map (join "\n") (chunksOf texts)),
    txHashes = hashes,
    txSlots = slots,
  }

-- A power of two, at least half of it free.
slotsFor : Int -> Int
slotsFor n = grow 16
  where
    grow size = if size >= 2 * n then size else grow (2 * size)

firstSlot : Array Int -> Int -> Int
firstSlot slots h = bitAnd h (arrayLength slots - 1)

nextSlot : Array Int -> Int -> Int
nextSlot slots slot = bitAnd (slot + 1) (arrayLength slots - 1)

freeSlot : Array Int -> Int -> Int
freeSlot slots h = go (firstSlot slots h)
  where
    go slot =
      if arrayGetUnsafe slot slots < 0 then slot else go (nextSlot slots slot)

chunksOf : List String -> List (List String)
chunksOf texts = go [] 0 texts
  where
    go [] _ [] = []
    go held _ [] = [reverse held]
    go held n (t :: ts) =
      if n == chunkSize then
        reverse held :: go [t] 1 ts
      else
        go (t :: held) (n + 1) ts

textAt : Texts -> Int -> String
textAt texts i =
  let chunk = arrayGetUnsafe (i / chunkSize) texts.txChunks
  optionOr "" (arrayAt (i % chunkSize) (arrayFromList (split "\n" chunk)))

numberOf : Texts -> String -> Option Int
numberOf texts wanted =
  let h = hashString wanted
  let go slot = match arrayGetUnsafe slot texts.txSlots
    i if i < 0 => None
    i if arrayGetUnsafe i texts.txHashes == h && textAt texts i == wanted =>
      Some i
    _ => go (nextSlot texts.txSlots slot)
  go (firstSlot texts.txSlots h)

-- # Packing

eachIndex : Int -> (Int -> Unit) -> Unit
eachIndex n f = go 0
  where
    go i =
      if i < n then
        f i
        go (i + 1)

-- What a site is to its key.
siteDef : Int
siteDef = 0

siteUse : Int
siteUse = 1

siteImport : Int
siteImport = 2

siteWidth : Int
siteWidth = 3

tokenWidth : Int
tokenWidth = 3

looseWidth : Int
looseWidth = 8

-- A line and a column as one number.  A column is biased, because a span the parser
-- synthesised can start before its line.
place : Int -> Int -> Int
place line col = line * columnSpan + col + columnSpan / 2

columnSpan : Int
columnSpan = 16777216

placeLine : Int -> Int
placeLine p = p / columnSpan

placeCol : Int -> Int
placeCol p = p % columnSpan - columnSpan / 2

startOf : Loc -> Int
startOf (Loc _ line col _ _) = place line col

endOf : Loc -> Int
endOf (Loc _ _ _ line col) = place line col

locOf : Int -> Int -> Loc
locOf start end =
  Loc "" (placeLine start) (placeCol start) (placeLine end) (placeCol end)

-- # One file

-- What the index recorded walking one file, [fpTexts] and [fpPaths] being the keys,
-- names and files its rows number.  A row of [fpSites] is a text, a path and what the
-- site is to the key as one number, and the place; one of [fpTokens] a place and a
-- text; one of [fpLoose] as in `pxLoose`.  [fpRuns] says how many rows of [fpTokens]
-- are of which path, in order.
export data FilePack = FilePack {
  fpTexts : Array String,
  fpPaths : Array String,
  fpSites : Array Int,
  fpTokens : Array Int,
  fpRuns : Array Int,
  fpLoose : Array Int,
}

fileSiteWidth : Int
fileSiteWidth = 4

-- Numbers for texts as they are first met, and the texts in that order.
data Numbering = Numbering {
  nmOf : HashMap String Int,
  nmOrder : Ref (List String),
}

newNumbering : Unit -> Numbering
newNumbering () = Numbering { nmOf = hmNew (), nmOrder = Ref [] }

numberIn : Numbering -> String -> Int
numberIn numbering text = match hmGet text numbering.nmOf
  Some n => n
  None =>
    let n = H.size numbering.nmOf
    hmSet text n numbering.nmOf
    numbering.nmOrder := text :: !numbering.nmOrder
    n

numbered : Numbering -> Array String
numbered numbering = arrayFromList (reverse !numbering.nmOrder)

rowCount : HashMap String (Ref (List a)) -> Int
rowCount table = fold (n rows => n + length !rows) 0 (H.values table)

-- The rows of [index], which is what one file recorded, oldest first under each key.
export
packFile : RefIndex -> FilePack
packFile index =
  let texts = newNumbering ()
  let paths = newNumbering ()
  let sites =
    arrayMake
      (fileSiteWidth
        * (rowCount index.defs + rowCount index.refs + rowCount index.imports))
      0
  let at = Ref 0
  let put rows x =
    arraySetUnsafe !at x rows
    at := !at + 1
  let fileSites kind table =
    each
      ((key, rows) =>
        let k = numberIn texts key
        each
          ((path, loc) =>
            put sites k
            put sites (numberIn paths path * 4 + kind)
            put sites (startOf loc)
            put sites (endOf loc))
          (reverse !rows))
      (H.entries table)
  fileSites siteDef index.defs
  fileSites siteUse index.refs
  fileSites siteImport index.imports
  let tokens = arrayMake (tokenWidth * rowCount index.occ) 0
  at := 0
  let runs =
    flatMap
      ((path, rows) =>
        each
          ((loc, key) =>
            put tokens (startOf loc)
            put tokens (endOf loc)
            put tokens (numberIn texts key))
          (reverse !rows)
        [numberIn paths path, length !rows])
      (H.entries index.occ)
  let loose = arrayMake (looseWidth * rowCount index.looseIn) 0
  at := 0
  each
    ((_, rows) =>
      each
        (u =>
          let (start, end) = match u.luAt
            Some loc => (startOf loc, endOf loc)
            None => (-1, -1)
          put loose (numberIn texts u.luKey)
          put loose (numberIn texts u.luName)
          put loose (numberIn paths u.luUri)
          put loose u.luFirst
          put loose u.luLast
          put loose start
          put loose end
          put loose (if u.luBinder then 1 else 0))
        (reverse !rows))
    (H.entries index.looseIn)
  FilePack {
    fpTexts = numbered texts,
    fpPaths = numbered paths,
    fpSites = sites,
    fpTokens = tokens,
    fpRuns = arrayFromList runs,
    fpLoose = loose,
  }

-- # A pack as bytes

export
putPack : FilePack -> Writer -> Unit
putPack pack w =
  putTexts pack.fpTexts w
  putTexts pack.fpPaths w
  putRows fileSiteWidth 2 pack.fpSites w
  putRows tokenWidth 0 pack.fpTokens w
  putInts pack.fpRuns w
  putInts pack.fpLoose w

-- What `putPack` wrote, or None when the bytes are not a pack `assemble` can take:
-- it reads the numbers of a pack without checking them.
export
getPack : Reader -> Option FilePack
getPack r =
  let texts = getTexts r
  let paths = getTexts r
  let sites = getRows fileSiteWidth 2 r
  let tokens = getRows tokenWidth 0 r
  let runs = getInts r
  let loose = getInts r
  let pack = FilePack {
    fpTexts = texts,
    fpPaths = paths,
    fpSites = sites,
    fpTokens = tokens,
    fpRuns = runs,
    fpLoose = loose,
  }
  if not (failed r) && wellFormed pack then Some pack else None

-- Rows of [width] numbers, of which the two from [at] are the places a span starts
-- and ends.  A place is a large number and the two of a span are near each other,
-- so a span is written as a line, a column, and how far the end is from them.
putRows : Int -> Int -> Array Int -> Writer -> Unit
putRows width at rows w =
  let count = arrayLength rows / width
  putNatural count w
  eachIndex count (row => eachIndex width (field =>
    let x = arrayGetUnsafe (row * width + field) rows
    if field == at then
      putInt (placeLine x) w
      putInt (placeCol x) w
    else if field == at + 1 then
      let start = arrayGetUnsafe (row * width + at) rows
      putInt (placeLine x - placeLine start) w
      putInt (placeCol x - placeCol start) w
    else
      putNatural x w))

getRows : Int -> Int -> Reader -> Array Int
getRows width at r =
  let count = getCount r
  let rows = arrayMake (count * width) 0
  eachIndex count (row => eachIndex width (field =>
    let x =
      if field == at then
        let line = getInt r
        place line (getInt r)
      else if field == at + 1 then
        let start = arrayGetUnsafe (row * width + at) rows
        let line = placeLine start + getInt r
        place line (placeCol start + getInt r)
      else
        getNatural r
    arraySetUnsafe (row * width + field) x rows))
  rows

-- Whether each number of [pack] that `assemble` reads as a text, a path or a count
-- of rows is one.
wellFormed : FilePack -> Bool
wellFormed pack =
  let textCount = arrayLength pack.fpTexts
  let pathCount = arrayLength pack.fpPaths
  let isText n = n >= 0 && n < textCount
  let isPath n = n >= 0 && n < pathCount
  let rowsHold rows width holds =
    arrayLength rows % width == 0
      && allIndex (arrayLength rows / width) (row => holds (row * width))
  let tokenRows = Ref 0
  let sitesHold = rowsHold pack.fpSites fileSiteWidth (from =>
    let tag = arrayGetUnsafe (from + 1) pack.fpSites
    isText (arrayGetUnsafe from pack.fpSites) && tag >= 0 && isPath (tag / 4))
  let runsHold = rowsHold pack.fpRuns 2 (from =>
    let rows = arrayGetUnsafe (from + 1) pack.fpRuns
    tokenRows := !tokenRows + max 0 rows
    rows >= 0 && isPath (arrayGetUnsafe from pack.fpRuns))
  let tokensHold = rowsHold pack.fpTokens tokenWidth (from =>
    isText (arrayGetUnsafe (from + 2) pack.fpTokens))
  let looseHold = rowsHold pack.fpLoose looseWidth (from =>
    isText (arrayGetUnsafe from pack.fpLoose)
      && isText (arrayGetUnsafe (from + 1) pack.fpLoose)
      && isPath (arrayGetUnsafe (from + 2) pack.fpLoose))
  sitesHold
    && runsHold
    && tokensHold
    && looseHold
    && !tokenRows * tokenWidth == arrayLength pack.fpTokens

allIndex : Int -> (Int -> Bool) -> Bool
allIndex n holds = go 0
  where
    go i = if i >= n then True else if holds i then go (i + 1) else False

-- # Every file

-- The index of the files that recorded [packs], in their order.  Nothing here reads a
-- row's text: a pack's numbers are mapped to the whole's once for each text it has.
export
assemble : List FilePack -> PackedIndex
assemble packs =
  let texts = newNumbering ()
  let paths = newNumbering ()
  let mapped =
    map
      (pack => (
        pack,
        arrayFromList (map (numberIn texts) (toList pack.fpTexts)),
        arrayFromList (map (numberIn paths) (toList pack.fpPaths)),
      ))
      packs
  let textCount = H.size texts.nmOf
  let pathCount = H.size paths.nmOf
  -- how many sites each key has and how many tokens each file, then where each starts
  let siteStart = arrayMake (textCount + 1) 0
  let tokenStart = arrayMake (pathCount + 1) 0
  let looseCount = Ref 0
  each
    ((pack, textOf, pathOf) =>
      eachIndex (arrayLength pack.fpSites / fileSiteWidth) (row =>
        let k =
          arrayGetUnsafe
            (arrayGetUnsafe (row * fileSiteWidth) pack.fpSites)
            textOf
        arraySetUnsafe (k + 1) (arrayGetUnsafe (k + 1) siteStart + 1) siteStart)
      eachIndex (arrayLength pack.fpRuns / 2) (run =>
        let f = arrayGetUnsafe (arrayGetUnsafe (run * 2) pack.fpRuns) pathOf
        arraySetUnsafe
          (f + 1)
          (arrayGetUnsafe (f + 1) tokenStart
            + arrayGetUnsafe (run * 2 + 1) pack.fpRuns)
          tokenStart)
      looseCount := !looseCount + arrayLength pack.fpLoose)
    mapped
  runningSum siteStart
  runningSum tokenStart
  let sites = arrayMake (arrayGetUnsafe textCount siteStart * siteWidth) 0
  let tokens = arrayMake (arrayGetUnsafe pathCount tokenStart * tokenWidth) 0
  let loose = arrayMake !looseCount 0
  let siteNext = arrayMake textCount 0
  let tokenNext = arrayMake pathCount 0
  let looseAt = Ref 0
  each
    ((pack, textOf, pathOf) =>
      eachIndex (arrayLength pack.fpSites / fileSiteWidth) (row =>
        let from = row * fileSiteWidth
        let k = arrayGetUnsafe (arrayGetUnsafe from pack.fpSites) textOf
        let tag = arrayGetUnsafe (from + 1) pack.fpSites
        let to =
          (arrayGetUnsafe k siteStart + arrayGetUnsafe k siteNext) * siteWidth
        arraySetUnsafe k (arrayGetUnsafe k siteNext + 1) siteNext
        arraySetUnsafe to (arrayGetUnsafe (tag / 4) pathOf * 4 + tag % 4) sites
        arraySetUnsafe (to + 1) (arrayGetUnsafe (from + 2) pack.fpSites) sites
        arraySetUnsafe (to + 2) (arrayGetUnsafe (from + 3) pack.fpSites) sites)
      let fromRow = Ref 0
      eachIndex (arrayLength pack.fpRuns / 2) (run =>
        let f = arrayGetUnsafe (arrayGetUnsafe (run * 2) pack.fpRuns) pathOf
        eachIndex (arrayGetUnsafe (run * 2 + 1) pack.fpRuns) (_ =>
          let from = !fromRow * tokenWidth
          let to =
            (arrayGetUnsafe f tokenStart + arrayGetUnsafe f tokenNext)
              * tokenWidth
          arraySetUnsafe f (arrayGetUnsafe f tokenNext + 1) tokenNext
          arraySetUnsafe to (arrayGetUnsafe from pack.fpTokens) tokens
          arraySetUnsafe
            (to + 1)
            (arrayGetUnsafe (from + 1) pack.fpTokens)
            tokens
          arraySetUnsafe
            (to + 2)
            (arrayGetUnsafe (arrayGetUnsafe (from + 2) pack.fpTokens) textOf)
            tokens
          fromRow := !fromRow + 1))
      eachIndex (arrayLength pack.fpLoose) (i =>
        let x = arrayGetUnsafe i pack.fpLoose
        let field = i % looseWidth
        let y =
          if field < 2 then
            arrayGetUnsafe x textOf
          else if field == 2 then
            arrayGetUnsafe x pathOf
          else
            x
        arraySetUnsafe (!looseAt + i) y loose)
      looseAt := !looseAt + arrayLength pack.fpLoose)
    mapped
  PackedIndex {
    pxTexts = packTexts (reverse !texts.nmOrder),
    pxPaths = numbered paths,
    pxFiles = paths.nmOf,
    pxSites = sites,
    pxSiteStart = siteStart,
    pxTokens = tokens,
    pxTokenStart = tokenStart,
    pxLoose = loose,
  }

-- Each element becomes the sum of those up to it.
runningSum : Array Int -> Unit
runningSum xs = eachIndex (arrayLength xs - 1) (i =>
  arraySetUnsafe (i + 1) (arrayGetUnsafe i xs + arrayGetUnsafe (i + 1) xs) xs)

-- # Queries

-- The rows from [first] up to [end] that [read] accepts, in order.
collect : Int -> Int -> (Int -> Option a) -> List a
collect first end read = go (end - 1) []
  where
    go i acc =
      if i < first then
        acc
      else match read i
        Some x => go (i - 1) (x :: acc)
        None => go (i - 1) acc

-- The rows of group [n], for a group that has any.
bounds : Array Int -> Int -> (Int, Int)
bounds starts n =
  if n + 1 < arrayLength starts then
    (arrayGetUnsafe n starts, arrayGetUnsafe (n + 1) starts)
  else
    (0, 0)

sitesOf : Int -> PackedIndex -> String -> List (String, Loc)
sitesOf kind px key = match numberOf px.pxTexts key
  None => []
  Some k =>
    let (first, end) = bounds px.pxSiteStart k
    collect first end (row =>
      let at = row * siteWidth
      let tag = arrayGetUnsafe at px.pxSites
      if tag % 4 == kind then
        Some (
          arrayGetUnsafe (tag / 4) px.pxPaths,
          locOf
            (arrayGetUnsafe (at + 1) px.pxSites)
            (arrayGetUnsafe (at + 2) px.pxSites),
        )
      else
        None)

export
defsOf : PackedIndex -> String -> List (String, Loc)
defsOf = sitesOf siteDef

export
usesOf : PackedIndex -> String -> List (String, Loc)
usesOf = sitesOf siteUse

export
importSitesOf : PackedIndex -> String -> List (String, Loc)
importSitesOf = sitesOf siteImport

tokenRows : PackedIndex -> String -> (Int -> Int -> Int -> Option a) -> List a
tokenRows px path read = match hmGet path px.pxFiles
  None => []
  Some f =>
    let (first, end) = bounds px.pxTokenStart f
    collect first end (row =>
      let at = row * tokenWidth
      read
        (arrayGetUnsafe at px.pxTokens)
        (arrayGetUnsafe (at + 1) px.pxTokens)
        (arrayGetUnsafe (at + 2) px.pxTokens))

-- One located occurrence: its token, and the number of its binder's key in
-- `packedTexts`.
public export data TokenRow = TokenRow Loc Int deriving (Eq)

-- The located occurrences of a file, in the order the index recorded them.
export
tokenRowsIn : PackedIndex -> String -> List TokenRow
tokenRowsIn px path =
  tokenRows px path (s e key => Some (TokenRow (locOf s e) key))

-- The texts the index numbers.
export
packedTexts : PackedIndex -> Array String
packedTexts px =
  arrayFromList (flatMap (split "\n") (toList px.pxTexts.txChunks))

export
bindersAtToken : PackedIndex -> String -> Loc -> List String
bindersAtToken px path loc =
  let start = startOf loc
  let end = endOf loc
  tokenRows px path (s e key =>
      if s == start && e == end then Some key else None)
    |> unique
    |> map (textAt px.pxTexts)

looseWhere : PackedIndex -> (Int -> Int -> Int -> Bool) -> List LooseUse
looseWhere px wanted = collect 0 (arrayLength px.pxLoose / looseWidth) (row =>
  let field i = arrayGetUnsafe (row * looseWidth + i) px.pxLoose
  if wanted (field 0) (field 1) (field 2) then
    Some LooseUse {
      luKey = textAt px.pxTexts (field 0),
      luName = textAt px.pxTexts (field 1),
      luUri = arrayGetUnsafe (field 2) px.pxPaths,
      luFirst = field 3,
      luLast = field 4,
      luAt = if field 5 < 0 then None else Some (locOf (field 5) (field 6)),
      luBinder = field 7 == 1,
    }
  else
    None)

-- The uses of the name [name] in [path] that have no position.
export
looseUsesNamed : PackedIndex -> String -> String -> List LooseUse
looseUsesNamed px path name = match (
  hmGet path px.pxFiles,
  numberOf px.pxTexts name,
)
  (Some f, Some n) => looseWhere px (_ named file => named == n && file == f)
  _ => []

export
looseUsesOf : PackedIndex -> String -> List LooseUse
looseUsesOf px key = match numberOf px.pxTexts key
  Some k => looseWhere px (keyed _ _ => keyed == k)
  None => []

-- Every use that has no position, or has another binder's.
export
allLooseUses : PackedIndex -> List LooseUse
allLooseUses px = looseWhere px (_ _ _ => True)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "get" false "arrayAt"))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "split" false))))
(DUse false (UseGroup ("tools" "index_wire") ((mem "Reader" false) (mem "Writer" false) (mem "failed" false) (mem "getCount" false) (mem "getInt" false) (mem "getInts" false) (mem "getNatural" false) (mem "getTexts" false) (mem "putInt" false) (mem "putInts" false) (mem "putNatural" false) (mem "putTexts" false))))
(DUse false (UseGroup ("tools" "refindex") ((mem "LooseUse" true) (mem "RefIndex" true))))
(DData Abstract "PackedIndex" () ((variant "PackedIndex" (ConNamed (field "pxTexts" (TyCon "Texts")) (field "pxPaths" (TyApp (TyCon "Array") (TyCon "String"))) (field "pxFiles" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Int"))) (field "pxSites" (TyApp (TyCon "Array") (TyCon "Int"))) (field "pxSiteStart" (TyApp (TyCon "Array") (TyCon "Int"))) (field "pxTokens" (TyApp (TyCon "Array") (TyCon "Int"))) (field "pxTokenStart" (TyApp (TyCon "Array") (TyCon "Int"))) (field "pxLoose" (TyApp (TyCon "Array") (TyCon "Int")))))) ())
(DData Private "Texts" () ((variant "Texts" (ConNamed (field "txChunks" (TyApp (TyCon "Array") (TyCon "String"))) (field "txHashes" (TyApp (TyCon "Array") (TyCon "Int"))) (field "txSlots" (TyApp (TyCon "Array") (TyCon "Int")))))) ())
(DTypeSig false "chunkSize" (TyCon "Int"))
(DFunDef false "chunkSize" () (ELit (LInt 256)))
(DTypeSig false "packTexts" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Texts")))
(DFunDef false "packTexts" ((PVar "texts")) (EBlock (DoLet false false (PVar "hashes") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "hashString")) (EVar "texts")))) (DoLet false false (PVar "slots") (EApp (EApp (EVar "arrayMake") (EApp (EVar "slotsFor") (EApp (EVar "arrayLength") (EVar "hashes")))) (EUnOp "-" (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "eachIndex") (EApp (EVar "arrayLength") (EVar "hashes"))) (ELam ((PVar "i")) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EVar "freeSlot") (EVar "slots")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "hashes")))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "slot")) (EVar "i")) (EVar "slots"))))))) (DoExpr (ERecordCreate "Texts" ((fa "txChunks" (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EApp (EVar "join") (ELit (LString "\n")))) (EApp (EVar "chunksOf") (EVar "texts"))))) (fa "txHashes" (EVar "hashes")) (fa "txSlots" (EVar "slots")))))))
(DTypeSig false "slotsFor" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "slotsFor" ((PVar "n")) (ELetGroup ((lgb "grow" (clause ((PVar "size")) (EIf (EBinOp ">=" (EVar "size") (EBinOp "*" (ELit (LInt 2)) (EVar "n"))) (EVar "size") (EApp (EVar "grow") (EBinOp "*" (ELit (LInt 2)) (EVar "size"))))))) (EApp (EVar "grow") (ELit (LInt 16)))))
(DTypeSig false "firstSlot" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "firstSlot" ((PVar "slots") (PVar "h")) (EApp (EApp (EVar "bitAnd") (EVar "h")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "slots")) (ELit (LInt 1)))))
(DTypeSig false "nextSlot" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "nextSlot" ((PVar "slots") (PVar "slot")) (EApp (EApp (EVar "bitAnd") (EBinOp "+" (EVar "slot") (ELit (LInt 1)))) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "slots")) (ELit (LInt 1)))))
(DTypeSig false "freeSlot" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "freeSlot" ((PVar "slots") (PVar "h")) (ELetGroup ((lgb "go" (clause ((PVar "slot")) (EIf (EBinOp "<" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "slot")) (EVar "slots")) (ELit (LInt 0))) (EVar "slot") (EApp (EVar "go") (EApp (EApp (EVar "nextSlot") (EVar "slots")) (EVar "slot"))))))) (EApp (EVar "go") (EApp (EApp (EVar "firstSlot") (EVar "slots")) (EVar "h")))))
(DTypeSig false "chunksOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "chunksOf" ((PVar "texts")) (ELetGroup ((lgb "go" (clause ((PList) PWild (PList)) (EListLit)) (clause ((PVar "held") PWild (PList)) (EListLit (EApp (EVar "reverse") (EVar "held")))) (clause ((PVar "held") (PVar "n") (PCons (PVar "t") (PVar "ts"))) (EIf (EBinOp "==" (EVar "n") (EVar "chunkSize")) (EBinOp "::" (EApp (EVar "reverse") (EVar "held")) (EApp (EApp (EApp (EVar "go") (EListLit (EVar "t"))) (ELit (LInt 1))) (EVar "ts"))) (EApp (EApp (EApp (EVar "go") (EBinOp "::" (EVar "t") (EVar "held"))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "ts")))))) (EApp (EApp (EApp (EVar "go") (EListLit)) (ELit (LInt 0))) (EVar "texts"))))
(DTypeSig false "textAt" (TyFun (TyCon "Texts") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "textAt" ((PVar "texts") (PVar "i")) (EBlock (DoLet false false (PVar "chunk") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "/" (EVar "i") (EVar "chunkSize"))) (EFieldAccess (EVar "texts") "txChunks"))) (DoExpr (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "arrayAt") (EBinOp "%" (EVar "i") (EVar "chunkSize"))) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "chunk"))))))))
(DTypeSig false "numberOf" (TyFun (TyCon "Texts") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "numberOf" ((PVar "texts") (PVar "wanted")) (EBlock (DoLet false false (PVar "h") (EApp (EVar "hashString") (EVar "wanted"))) (DoLet false true (PVar "go") (ELam ((PVar "slot")) (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "slot")) (EFieldAccess (EVar "texts") "txSlots")) (arm (PVar "i") ((GBool (EBinOp "<" (EVar "i") (ELit (LInt 0))))) (EVar "None")) (arm (PVar "i") ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "texts") "txHashes")) (EVar "h")) (EBinOp "==" (EApp (EApp (EVar "textAt") (EVar "texts")) (EVar "i")) (EVar "wanted"))))) (EApp (EVar "Some") (EVar "i"))) (arm PWild () (EApp (EVar "go") (EApp (EApp (EVar "nextSlot") (EFieldAccess (EVar "texts") "txSlots")) (EVar "slot"))))))) (DoExpr (EApp (EVar "go") (EApp (EApp (EVar "firstSlot") (EFieldAccess (EVar "texts") "txSlots")) (EVar "h"))))))
(DTypeSig false "eachIndex" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "eachIndex" ((PVar "n") (PVar "f")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "n")) (EBlock (DoExpr (EApp (EVar "f") (EVar "i"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit LUnit))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "siteDef" (TyCon "Int"))
(DFunDef false "siteDef" () (ELit (LInt 0)))
(DTypeSig false "siteUse" (TyCon "Int"))
(DFunDef false "siteUse" () (ELit (LInt 1)))
(DTypeSig false "siteImport" (TyCon "Int"))
(DFunDef false "siteImport" () (ELit (LInt 2)))
(DTypeSig false "siteWidth" (TyCon "Int"))
(DFunDef false "siteWidth" () (ELit (LInt 3)))
(DTypeSig false "tokenWidth" (TyCon "Int"))
(DFunDef false "tokenWidth" () (ELit (LInt 3)))
(DTypeSig false "looseWidth" (TyCon "Int"))
(DFunDef false "looseWidth" () (ELit (LInt 8)))
(DTypeSig false "place" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "place" ((PVar "line") (PVar "col")) (EBinOp "+" (EBinOp "+" (EBinOp "*" (EVar "line") (EVar "columnSpan")) (EVar "col")) (EBinOp "/" (EVar "columnSpan") (ELit (LInt 2)))))
(DTypeSig false "columnSpan" (TyCon "Int"))
(DFunDef false "columnSpan" () (ELit (LInt 16777216)))
(DTypeSig false "placeLine" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "placeLine" ((PVar "p")) (EBinOp "/" (EVar "p") (EVar "columnSpan")))
(DTypeSig false "placeCol" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "placeCol" ((PVar "p")) (EBinOp "-" (EBinOp "%" (EVar "p") (EVar "columnSpan")) (EBinOp "/" (EVar "columnSpan") (ELit (LInt 2)))))
(DTypeSig false "startOf" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "startOf" ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (EApp (EApp (EVar "place") (EVar "line")) (EVar "col")))
(DTypeSig false "endOf" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "endOf" ((PCon "Loc" PWild PWild PWild (PVar "line") (PVar "col"))) (EApp (EApp (EVar "place") (EVar "line")) (EVar "col")))
(DTypeSig false "locOf" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Loc"))))
(DFunDef false "locOf" ((PVar "start") (PVar "end")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EApp (EVar "placeLine") (EVar "start"))) (EApp (EVar "placeCol") (EVar "start"))) (EApp (EVar "placeLine") (EVar "end"))) (EApp (EVar "placeCol") (EVar "end"))))
(DData Abstract "FilePack" () ((variant "FilePack" (ConNamed (field "fpTexts" (TyApp (TyCon "Array") (TyCon "String"))) (field "fpPaths" (TyApp (TyCon "Array") (TyCon "String"))) (field "fpSites" (TyApp (TyCon "Array") (TyCon "Int"))) (field "fpTokens" (TyApp (TyCon "Array") (TyCon "Int"))) (field "fpRuns" (TyApp (TyCon "Array") (TyCon "Int"))) (field "fpLoose" (TyApp (TyCon "Array") (TyCon "Int")))))) ())
(DTypeSig false "fileSiteWidth" (TyCon "Int"))
(DFunDef false "fileSiteWidth" () (ELit (LInt 4)))
(DData Private "Numbering" () ((variant "Numbering" (ConNamed (field "nmOf" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Int"))) (field "nmOrder" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "newNumbering" (TyFun (TyCon "Unit") (TyCon "Numbering")))
(DFunDef false "newNumbering" ((PLit LUnit)) (ERecordCreate "Numbering" ((fa "nmOf" (EApp (EVar "hmNew") (ELit LUnit))) (fa "nmOrder" (EApp (EVar "Ref") (EListLit))))))
(DTypeSig false "numberIn" (TyFun (TyCon "Numbering") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "numberIn" ((PVar "numbering") (PVar "text")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "text")) (EFieldAccess (EVar "numbering") "nmOf")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "n") (EApp (EVar "H.size") (EFieldAccess (EVar "numbering") "nmOf"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "text")) (EVar "n")) (EFieldAccess (EVar "numbering") "nmOf"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "numbering") "nmOrder")) (EBinOp "::" (EVar "text") (EUnOp "!" (EFieldAccess (EVar "numbering") "nmOrder"))))) (DoExpr (EVar "n"))))))
(DTypeSig false "numbered" (TyFun (TyCon "Numbering") (TyApp (TyCon "Array") (TyCon "String"))))
(DFunDef false "numbered" ((PVar "numbering")) (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "numbering") "nmOrder")))))
(DTypeSig false "rowCount" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a")))) (TyCon "Int")))
(DFunDef false "rowCount" ((PVar "table")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PVar "rows")) (EBinOp "+" (EVar "n") (EApp (EVar "length") (EUnOp "!" (EVar "rows")))))) (ELit (LInt 0))) (EApp (EVar "H.values") (EVar "table"))))
(DTypeSig true "packFile" (TyFun (TyCon "RefIndex") (TyCon "FilePack")))
(DFunDef false "packFile" ((PVar "index")) (EBlock (DoLet false false (PVar "texts") (EApp (EVar "newNumbering") (ELit LUnit))) (DoLet false false (PVar "paths") (EApp (EVar "newNumbering") (ELit LUnit))) (DoLet false false (PVar "sites") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EVar "fileSiteWidth") (EBinOp "+" (EBinOp "+" (EApp (EVar "rowCount") (EFieldAccess (EVar "index") "defs")) (EApp (EVar "rowCount") (EFieldAccess (EVar "index") "refs"))) (EApp (EVar "rowCount") (EFieldAccess (EVar "index") "imports"))))) (ELit (LInt 0)))) (DoLet false false (PVar "at") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false true (PVar "put") (ELam ((PVar "rows")) (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EUnOp "!" (EVar "at"))) (EVar "x")) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "at")) (EBinOp "+" (EUnOp "!" (EVar "at")) (ELit (LInt 1))))))))) (DoLet false true (PVar "fileSites") (ELam ((PVar "kind")) (ELam ((PVar "table")) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "key") (PVar "rows"))) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "numberIn") (EVar "texts")) (EVar "key"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "path") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "put") (EVar "sites")) (EVar "k"))) (DoExpr (EApp (EApp (EVar "put") (EVar "sites")) (EBinOp "+" (EBinOp "*" (EApp (EApp (EVar "numberIn") (EVar "paths")) (EVar "path")) (ELit (LInt 4))) (EVar "kind")))) (DoExpr (EApp (EApp (EVar "put") (EVar "sites")) (EApp (EVar "startOf") (EVar "loc")))) (DoExpr (EApp (EApp (EVar "put") (EVar "sites")) (EApp (EVar "endOf") (EVar "loc"))))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "rows")))))))) (EApp (EVar "H.entries") (EVar "table")))))) (DoExpr (EApp (EApp (EVar "fileSites") (EVar "siteDef")) (EFieldAccess (EVar "index") "defs"))) (DoExpr (EApp (EApp (EVar "fileSites") (EVar "siteUse")) (EFieldAccess (EVar "index") "refs"))) (DoExpr (EApp (EApp (EVar "fileSites") (EVar "siteImport")) (EFieldAccess (EVar "index") "imports"))) (DoLet false false (PVar "tokens") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EVar "tokenWidth") (EApp (EVar "rowCount") (EFieldAccess (EVar "index") "occ")))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "at")) (ELit (LInt 0)))) (DoLet false false (PVar "runs") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "path") (PVar "rows"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "loc") (PVar "key"))) (EBlock (DoExpr (EApp (EApp (EVar "put") (EVar "tokens")) (EApp (EVar "startOf") (EVar "loc")))) (DoExpr (EApp (EApp (EVar "put") (EVar "tokens")) (EApp (EVar "endOf") (EVar "loc")))) (DoExpr (EApp (EApp (EVar "put") (EVar "tokens")) (EApp (EApp (EVar "numberIn") (EVar "texts")) (EVar "key"))))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "rows"))))) (DoExpr (EListLit (EApp (EApp (EVar "numberIn") (EVar "paths")) (EVar "path")) (EApp (EVar "length") (EUnOp "!" (EVar "rows")))))))) (EApp (EVar "H.entries") (EFieldAccess (EVar "index") "occ")))) (DoLet false false (PVar "loose") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EVar "looseWidth") (EApp (EVar "rowCount") (EFieldAccess (EVar "index") "looseIn")))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "at")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple PWild (PVar "rows"))) (EApp (EApp (EVar "each") (ELam ((PVar "u")) (EBlock (DoLet false false (PTuple (PVar "start") (PVar "end")) (EMatch (EFieldAccess (EVar "u") "luAt") (arm (PCon "Some" (PVar "loc")) () (ETuple (EApp (EVar "startOf") (EVar "loc")) (EApp (EVar "endOf") (EVar "loc")))) (arm (PCon "None") () (ETuple (EUnOp "-" (ELit (LInt 1))) (EUnOp "-" (ELit (LInt 1))))))) (DoExpr (EApp (EApp (EVar "put") (EVar "loose")) (EApp (EApp (EVar "numberIn") (EVar "texts")) (EFieldAccess (EVar "u") "luKey")))) (DoExpr (EApp (EApp (EVar "put") (EVar "loose")) (EApp (EApp (EVar "numberIn") (EVar "texts")) (EFieldAccess (EVar "u") "luName")))) (DoExpr (EApp (EApp (EVar "put") (EVar "loose")) (EApp (EApp (EVar "numberIn") (EVar "paths")) (EFieldAccess (EVar "u") "luUri")))) (DoExpr (EApp (EApp (EVar "put") (EVar "loose")) (EFieldAccess (EVar "u") "luFirst"))) (DoExpr (EApp (EApp (EVar "put") (EVar "loose")) (EFieldAccess (EVar "u") "luLast"))) (DoExpr (EApp (EApp (EVar "put") (EVar "loose")) (EVar "start"))) (DoExpr (EApp (EApp (EVar "put") (EVar "loose")) (EVar "end"))) (DoExpr (EApp (EApp (EVar "put") (EVar "loose")) (EIf (EFieldAccess (EVar "u") "luBinder") (ELit (LInt 1)) (ELit (LInt 0)))))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "rows")))))) (EApp (EVar "H.entries") (EFieldAccess (EVar "index") "looseIn")))) (DoExpr (ERecordCreate "FilePack" ((fa "fpTexts" (EApp (EVar "numbered") (EVar "texts"))) (fa "fpPaths" (EApp (EVar "numbered") (EVar "paths"))) (fa "fpSites" (EVar "sites")) (fa "fpTokens" (EVar "tokens")) (fa "fpRuns" (EApp (EVar "arrayFromList") (EVar "runs"))) (fa "fpLoose" (EVar "loose")))))))
(DTypeSig true "putPack" (TyFun (TyCon "FilePack") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putPack" ((PVar "pack") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putTexts") (EFieldAccess (EVar "pack") "fpTexts")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putTexts") (EFieldAccess (EVar "pack") "fpPaths")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "putRows") (EVar "fileSiteWidth")) (ELit (LInt 2))) (EFieldAccess (EVar "pack") "fpSites")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "putRows") (EVar "tokenWidth")) (ELit (LInt 0))) (EFieldAccess (EVar "pack") "fpTokens")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInts") (EFieldAccess (EVar "pack") "fpRuns")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInts") (EFieldAccess (EVar "pack") "fpLoose")) (EVar "w")))))
(DTypeSig true "getPack" (TyFun (TyCon "Reader") (TyApp (TyCon "Option") (TyCon "FilePack"))))
(DFunDef false "getPack" ((PVar "r")) (EBlock (DoLet false false (PVar "texts") (EApp (EVar "getTexts") (EVar "r"))) (DoLet false false (PVar "paths") (EApp (EVar "getTexts") (EVar "r"))) (DoLet false false (PVar "sites") (EApp (EApp (EApp (EVar "getRows") (EVar "fileSiteWidth")) (ELit (LInt 2))) (EVar "r"))) (DoLet false false (PVar "tokens") (EApp (EApp (EApp (EVar "getRows") (EVar "tokenWidth")) (ELit (LInt 0))) (EVar "r"))) (DoLet false false (PVar "runs") (EApp (EVar "getInts") (EVar "r"))) (DoLet false false (PVar "loose") (EApp (EVar "getInts") (EVar "r"))) (DoLet false false (PVar "pack") (ERecordCreate "FilePack" ((fa "fpTexts" (EVar "texts")) (fa "fpPaths" (EVar "paths")) (fa "fpSites" (EVar "sites")) (fa "fpTokens" (EVar "tokens")) (fa "fpRuns" (EVar "runs")) (fa "fpLoose" (EVar "loose"))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "failed") (EVar "r"))) (EApp (EVar "wellFormed") (EVar "pack"))) (EApp (EVar "Some") (EVar "pack")) (EVar "None")))))
(DTypeSig false "putRows" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Writer") (TyCon "Unit"))))))
(DFunDef false "putRows" ((PVar "width") (PVar "at") (PVar "rows") (PVar "w")) (EBlock (DoLet false false (PVar "count") (EBinOp "/" (EApp (EVar "arrayLength") (EVar "rows")) (EVar "width"))) (DoExpr (EApp (EApp (EVar "putNatural") (EVar "count")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "eachIndex") (EVar "count")) (ELam ((PVar "row")) (EApp (EApp (EVar "eachIndex") (EVar "width")) (ELam ((PVar "field")) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "*" (EVar "row") (EVar "width")) (EVar "field"))) (EVar "rows"))) (DoExpr (EIf (EBinOp "==" (EVar "field") (EVar "at")) (EBlock (DoExpr (EApp (EApp (EVar "putInt") (EApp (EVar "placeLine") (EVar "x"))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EApp (EVar "placeCol") (EVar "x"))) (EVar "w")))) (EIf (EBinOp "==" (EVar "field") (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "*" (EVar "row") (EVar "width")) (EVar "at"))) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "putInt") (EBinOp "-" (EApp (EVar "placeLine") (EVar "x")) (EApp (EVar "placeLine") (EVar "start")))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EBinOp "-" (EApp (EVar "placeCol") (EVar "x")) (EApp (EVar "placeCol") (EVar "start")))) (EVar "w")))) (EApp (EApp (EVar "putNatural") (EVar "x")) (EVar "w")))))))))))))
(DTypeSig false "getRows" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Reader") (TyApp (TyCon "Array") (TyCon "Int"))))))
(DFunDef false "getRows" ((PVar "width") (PVar "at") (PVar "r")) (EBlock (DoLet false false (PVar "count") (EApp (EVar "getCount") (EVar "r"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EVar "count") (EVar "width"))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "eachIndex") (EVar "count")) (ELam ((PVar "row")) (EApp (EApp (EVar "eachIndex") (EVar "width")) (ELam ((PVar "field")) (EBlock (DoLet false false (PVar "x") (EIf (EBinOp "==" (EVar "field") (EVar "at")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "getInt") (EVar "r"))) (DoExpr (EApp (EApp (EVar "place") (EVar "line")) (EApp (EVar "getInt") (EVar "r"))))) (EIf (EBinOp "==" (EVar "field") (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "*" (EVar "row") (EVar "width")) (EVar "at"))) (EVar "rows"))) (DoLet false false (PVar "line") (EBinOp "+" (EApp (EVar "placeLine") (EVar "start")) (EApp (EVar "getInt") (EVar "r")))) (DoExpr (EApp (EApp (EVar "place") (EVar "line")) (EBinOp "+" (EApp (EVar "placeCol") (EVar "start")) (EApp (EVar "getInt") (EVar "r")))))) (EApp (EVar "getNatural") (EVar "r"))))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EBinOp "*" (EVar "row") (EVar "width")) (EVar "field"))) (EVar "x")) (EVar "rows"))))))))) (DoExpr (EVar "rows"))))
(DTypeSig false "wellFormed" (TyFun (TyCon "FilePack") (TyCon "Bool")))
(DFunDef false "wellFormed" ((PVar "pack")) (EBlock (DoLet false false (PVar "textCount") (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpTexts"))) (DoLet false false (PVar "pathCount") (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpPaths"))) (DoLet false true (PVar "isText") (ELam ((PVar "n")) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (EVar "textCount"))))) (DoLet false true (PVar "isPath") (ELam ((PVar "n")) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (EVar "pathCount"))))) (DoLet false true (PVar "rowsHold") (ELam ((PVar "rows")) (ELam ((PVar "width")) (ELam ((PVar "holds")) (EBinOp "&&" (EBinOp "==" (EBinOp "%" (EApp (EVar "arrayLength") (EVar "rows")) (EVar "width")) (ELit (LInt 0))) (EApp (EApp (EVar "allIndex") (EBinOp "/" (EApp (EVar "arrayLength") (EVar "rows")) (EVar "width"))) (ELam ((PVar "row")) (EApp (EVar "holds") (EBinOp "*" (EVar "row") (EVar "width")))))))))) (DoLet false false (PVar "tokenRows") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "sitesHold") (EApp (EApp (EApp (EVar "rowsHold") (EFieldAccess (EVar "pack") "fpSites")) (EVar "fileSiteWidth")) (ELam ((PVar "from")) (EBlock (DoLet false false (PVar "tag") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 1)))) (EFieldAccess (EVar "pack") "fpSites"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isText") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "from")) (EFieldAccess (EVar "pack") "fpSites"))) (EBinOp ">=" (EVar "tag") (ELit (LInt 0)))) (EApp (EVar "isPath") (EBinOp "/" (EVar "tag") (ELit (LInt 4)))))))))) (DoLet false false (PVar "runsHold") (EApp (EApp (EApp (EVar "rowsHold") (EFieldAccess (EVar "pack") "fpRuns")) (ELit (LInt 2))) (ELam ((PVar "from")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 1)))) (EFieldAccess (EVar "pack") "fpRuns"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tokenRows")) (EBinOp "+" (EUnOp "!" (EVar "tokenRows")) (EApp (EApp (EVar "max") (ELit (LInt 0))) (EVar "rows"))))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "rows") (ELit (LInt 0))) (EApp (EVar "isPath") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "from")) (EFieldAccess (EVar "pack") "fpRuns"))))))))) (DoLet false false (PVar "tokensHold") (EApp (EApp (EApp (EVar "rowsHold") (EFieldAccess (EVar "pack") "fpTokens")) (EVar "tokenWidth")) (ELam ((PVar "from")) (EApp (EVar "isText") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 2)))) (EFieldAccess (EVar "pack") "fpTokens")))))) (DoLet false false (PVar "looseHold") (EApp (EApp (EApp (EVar "rowsHold") (EFieldAccess (EVar "pack") "fpLoose")) (EVar "looseWidth")) (ELam ((PVar "from")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isText") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "from")) (EFieldAccess (EVar "pack") "fpLoose"))) (EApp (EVar "isText") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 1)))) (EFieldAccess (EVar "pack") "fpLoose")))) (EApp (EVar "isPath") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 2)))) (EFieldAccess (EVar "pack") "fpLoose"))))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EVar "sitesHold") (EVar "runsHold")) (EVar "tokensHold")) (EVar "looseHold")) (EBinOp "==" (EBinOp "*" (EUnOp "!" (EVar "tokenRows")) (EVar "tokenWidth")) (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpTokens")))))))
(DTypeSig false "allIndex" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyCon "Bool"))))
(DFunDef false "allIndex" ((PVar "n") (PVar "holds")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "True") (EIf (EApp (EVar "holds") (EVar "i")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "False")))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig true "assemble" (TyFun (TyApp (TyCon "List") (TyCon "FilePack")) (TyCon "PackedIndex")))
(DFunDef false "assemble" ((PVar "packs")) (EBlock (DoLet false false (PVar "texts") (EApp (EVar "newNumbering") (ELit LUnit))) (DoLet false false (PVar "paths") (EApp (EVar "newNumbering") (ELit LUnit))) (DoLet false false (PVar "mapped") (EApp (EApp (EVar "map") (ELam ((PVar "pack")) (ETuple (EVar "pack") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EApp (EVar "numberIn") (EVar "texts"))) (EApp (EVar "toList") (EFieldAccess (EVar "pack") "fpTexts")))) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EApp (EVar "numberIn") (EVar "paths"))) (EApp (EVar "toList") (EFieldAccess (EVar "pack") "fpPaths"))))))) (EVar "packs"))) (DoLet false false (PVar "textCount") (EApp (EVar "H.size") (EFieldAccess (EVar "texts") "nmOf"))) (DoLet false false (PVar "pathCount") (EApp (EVar "H.size") (EFieldAccess (EVar "paths") "nmOf"))) (DoLet false false (PVar "siteStart") (EApp (EApp (EVar "arrayMake") (EBinOp "+" (EVar "textCount") (ELit (LInt 1)))) (ELit (LInt 0)))) (DoLet false false (PVar "tokenStart") (EApp (EApp (EVar "arrayMake") (EBinOp "+" (EVar "pathCount") (ELit (LInt 1)))) (ELit (LInt 0)))) (DoLet false false (PVar "looseCount") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "pack") (PVar "textOf") (PVar "pathOf"))) (EBlock (DoExpr (EApp (EApp (EVar "eachIndex") (EBinOp "/" (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpSites")) (EVar "fileSiteWidth"))) (ELam ((PVar "row")) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "*" (EVar "row") (EVar "fileSiteWidth"))) (EFieldAccess (EVar "pack") "fpSites"))) (EVar "textOf"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "siteStart")) (ELit (LInt 1)))) (EVar "siteStart"))))))) (DoExpr (EApp (EApp (EVar "eachIndex") (EBinOp "/" (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpRuns")) (ELit (LInt 2)))) (ELam ((PVar "run")) (EBlock (DoLet false false (PVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "*" (EVar "run") (ELit (LInt 2)))) (EFieldAccess (EVar "pack") "fpRuns"))) (EVar "pathOf"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "f") (ELit (LInt 1)))) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "f") (ELit (LInt 1)))) (EVar "tokenStart")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "*" (EVar "run") (ELit (LInt 2))) (ELit (LInt 1)))) (EFieldAccess (EVar "pack") "fpRuns")))) (EVar "tokenStart"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "looseCount")) (EBinOp "+" (EUnOp "!" (EVar "looseCount")) (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpLoose")))))))) (EVar "mapped"))) (DoExpr (EApp (EVar "runningSum") (EVar "siteStart"))) (DoExpr (EApp (EVar "runningSum") (EVar "tokenStart"))) (DoLet false false (PVar "sites") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "textCount")) (EVar "siteStart")) (EVar "siteWidth"))) (ELit (LInt 0)))) (DoLet false false (PVar "tokens") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "pathCount")) (EVar "tokenStart")) (EVar "tokenWidth"))) (ELit (LInt 0)))) (DoLet false false (PVar "loose") (EApp (EApp (EVar "arrayMake") (EUnOp "!" (EVar "looseCount"))) (ELit (LInt 0)))) (DoLet false false (PVar "siteNext") (EApp (EApp (EVar "arrayMake") (EVar "textCount")) (ELit (LInt 0)))) (DoLet false false (PVar "tokenNext") (EApp (EApp (EVar "arrayMake") (EVar "pathCount")) (ELit (LInt 0)))) (DoLet false false (PVar "looseAt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "pack") (PVar "textOf") (PVar "pathOf"))) (EBlock (DoExpr (EApp (EApp (EVar "eachIndex") (EBinOp "/" (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpSites")) (EVar "fileSiteWidth"))) (ELam ((PVar "row")) (EBlock (DoLet false false (PVar "from") (EBinOp "*" (EVar "row") (EVar "fileSiteWidth"))) (DoLet false false (PVar "k") (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "from")) (EFieldAccess (EVar "pack") "fpSites"))) (EVar "textOf"))) (DoLet false false (PVar "tag") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 1)))) (EFieldAccess (EVar "pack") "fpSites"))) (DoLet false false (PVar "to") (EBinOp "*" (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "siteStart")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "siteNext"))) (EVar "siteWidth"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "siteNext")) (ELit (LInt 1)))) (EVar "siteNext"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "to")) (EBinOp "+" (EBinOp "*" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "/" (EVar "tag") (ELit (LInt 4)))) (EVar "pathOf")) (ELit (LInt 4))) (EBinOp "%" (EVar "tag") (ELit (LInt 4))))) (EVar "sites"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "to") (ELit (LInt 1)))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 2)))) (EFieldAccess (EVar "pack") "fpSites"))) (EVar "sites"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "to") (ELit (LInt 2)))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 3)))) (EFieldAccess (EVar "pack") "fpSites"))) (EVar "sites"))))))) (DoLet false false (PVar "fromRow") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "eachIndex") (EBinOp "/" (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpRuns")) (ELit (LInt 2)))) (ELam ((PVar "run")) (EBlock (DoLet false false (PVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "*" (EVar "run") (ELit (LInt 2)))) (EFieldAccess (EVar "pack") "fpRuns"))) (EVar "pathOf"))) (DoExpr (EApp (EApp (EVar "eachIndex") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "*" (EVar "run") (ELit (LInt 2))) (ELit (LInt 1)))) (EFieldAccess (EVar "pack") "fpRuns"))) (ELam (PWild) (EBlock (DoLet false false (PVar "from") (EBinOp "*" (EUnOp "!" (EVar "fromRow")) (EVar "tokenWidth"))) (DoLet false false (PVar "to") (EBinOp "*" (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "f")) (EVar "tokenStart")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "f")) (EVar "tokenNext"))) (EVar "tokenWidth"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "f")) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "f")) (EVar "tokenNext")) (ELit (LInt 1)))) (EVar "tokenNext"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "to")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "from")) (EFieldAccess (EVar "pack") "fpTokens"))) (EVar "tokens"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "to") (ELit (LInt 1)))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 1)))) (EFieldAccess (EVar "pack") "fpTokens"))) (EVar "tokens"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "to") (ELit (LInt 2)))) (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 2)))) (EFieldAccess (EVar "pack") "fpTokens"))) (EVar "textOf"))) (EVar "tokens"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fromRow")) (EBinOp "+" (EUnOp "!" (EVar "fromRow")) (ELit (LInt 1))))))))))))) (DoExpr (EApp (EApp (EVar "eachIndex") (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpLoose"))) (ELam ((PVar "i")) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "pack") "fpLoose"))) (DoLet false false (PVar "field") (EBinOp "%" (EVar "i") (EVar "looseWidth"))) (DoLet false false (PVar "y") (EIf (EBinOp "<" (EVar "field") (ELit (LInt 2))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "x")) (EVar "textOf")) (EIf (EBinOp "==" (EVar "field") (ELit (LInt 2))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "x")) (EVar "pathOf")) (EVar "x")))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EUnOp "!" (EVar "looseAt")) (EVar "i"))) (EVar "y")) (EVar "loose"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "looseAt")) (EBinOp "+" (EUnOp "!" (EVar "looseAt")) (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpLoose")))))))) (EVar "mapped"))) (DoExpr (ERecordCreate "PackedIndex" ((fa "pxTexts" (EApp (EVar "packTexts") (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "texts") "nmOrder"))))) (fa "pxPaths" (EApp (EVar "numbered") (EVar "paths"))) (fa "pxFiles" (EFieldAccess (EVar "paths") "nmOf")) (fa "pxSites" (EVar "sites")) (fa "pxSiteStart" (EVar "siteStart")) (fa "pxTokens" (EVar "tokens")) (fa "pxTokenStart" (EVar "tokenStart")) (fa "pxLoose" (EVar "loose")))))))
(DTypeSig false "runningSum" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "Unit")))
(DFunDef false "runningSum" ((PVar "xs")) (EApp (EApp (EVar "eachIndex") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "xs")) (ELit (LInt 1)))) (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "xs")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "xs")))) (EVar "xs")))))
(DTypeSig false "collect" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "collect" ((PVar "first") (PVar "end") (PVar "read")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp "<" (EVar "i") (EVar "first")) (EVar "acc") (EMatch (EApp (EVar "read") (EVar "i")) (arm (PCon "Some" (PVar "x")) () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "x") (EVar "acc")))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "acc")))))))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "end") (ELit (LInt 1)))) (EListLit))))
(DTypeSig false "bounds" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "bounds" ((PVar "starts") (PVar "n")) (EIf (EBinOp "<" (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EVar "starts"))) (ETuple (EApp (EApp (EVar "arrayGetUnsafe") (EVar "n")) (EVar "starts")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "starts"))) (ETuple (ELit (LInt 0)) (ELit (LInt 0)))))
(DTypeSig false "sitesOf" (TyFun (TyCon "Int") (TyFun (TyCon "PackedIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))))
(DFunDef false "sitesOf" ((PVar "kind") (PVar "px") (PVar "key")) (EMatch (EApp (EApp (EVar "numberOf") (EFieldAccess (EVar "px") "pxTexts")) (EVar "key")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "k")) () (EBlock (DoLet false false (PTuple (PVar "first") (PVar "end")) (EApp (EApp (EVar "bounds") (EFieldAccess (EVar "px") "pxSiteStart")) (EVar "k"))) (DoExpr (EApp (EApp (EApp (EVar "collect") (EVar "first")) (EVar "end")) (ELam ((PVar "row")) (EBlock (DoLet false false (PVar "at") (EBinOp "*" (EVar "row") (EVar "siteWidth"))) (DoLet false false (PVar "tag") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EFieldAccess (EVar "px") "pxSites"))) (DoExpr (EIf (EBinOp "==" (EBinOp "%" (EVar "tag") (ELit (LInt 4))) (EVar "kind")) (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "/" (EVar "tag") (ELit (LInt 4)))) (EFieldAccess (EVar "px") "pxPaths")) (EApp (EApp (EVar "locOf") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EFieldAccess (EVar "px") "pxSites"))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "at") (ELit (LInt 2)))) (EFieldAccess (EVar "px") "pxSites"))))) (EVar "None")))))))))))
(DTypeSig true "defsOf" (TyFun (TyCon "PackedIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "defsOf" () (EApp (EVar "sitesOf") (EVar "siteDef")))
(DTypeSig true "usesOf" (TyFun (TyCon "PackedIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "usesOf" () (EApp (EVar "sitesOf") (EVar "siteUse")))
(DTypeSig true "importSitesOf" (TyFun (TyCon "PackedIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "importSitesOf" () (EApp (EVar "sitesOf") (EVar "siteImport")))
(DTypeSig false "tokenRows" (TyFun (TyCon "PackedIndex") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyVar "a"))))) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "tokenRows" ((PVar "px") (PVar "path") (PVar "read")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "px") "pxFiles")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "f")) () (EBlock (DoLet false false (PTuple (PVar "first") (PVar "end")) (EApp (EApp (EVar "bounds") (EFieldAccess (EVar "px") "pxTokenStart")) (EVar "f"))) (DoExpr (EApp (EApp (EApp (EVar "collect") (EVar "first")) (EVar "end")) (ELam ((PVar "row")) (EBlock (DoLet false false (PVar "at") (EBinOp "*" (EVar "row") (EVar "tokenWidth"))) (DoExpr (EApp (EApp (EApp (EVar "read") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EFieldAccess (EVar "px") "pxTokens"))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EFieldAccess (EVar "px") "pxTokens"))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "at") (ELit (LInt 2)))) (EFieldAccess (EVar "px") "pxTokens"))))))))))))
(DData Public "TokenRow" () ((variant "TokenRow" (ConPos (TyCon "Loc") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "TokenRow")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TokenRow" (PVar "$der$a0") (PVar "$der$a1")) (PCon "TokenRow" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DTypeSig true "tokenRowsIn" (TyFun (TyCon "PackedIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "TokenRow")))))
(DFunDef false "tokenRowsIn" ((PVar "px") (PVar "path")) (EApp (EApp (EApp (EVar "tokenRows") (EVar "px")) (EVar "path")) (ELam ((PVar "s") (PVar "e") (PVar "key")) (EApp (EVar "Some") (EApp (EApp (EVar "TokenRow") (EApp (EApp (EVar "locOf") (EVar "s")) (EVar "e"))) (EVar "key"))))))
(DTypeSig true "packedTexts" (TyFun (TyCon "PackedIndex") (TyApp (TyCon "Array") (TyCon "String"))))
(DFunDef false "packedTexts" ((PVar "px")) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "flatMap") (EApp (EVar "split") (ELit (LString "\n")))) (EApp (EVar "toList") (EFieldAccess (EFieldAccess (EVar "px") "pxTexts") "txChunks")))))
(DTypeSig true "bindersAtToken" (TyFun (TyCon "PackedIndex") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "bindersAtToken" ((PVar "px") (PVar "path") (PVar "loc")) (EBlock (DoLet false false (PVar "start") (EApp (EVar "startOf") (EVar "loc"))) (DoLet false false (PVar "end") (EApp (EVar "endOf") (EVar "loc"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "tokenRows") (EVar "px")) (EVar "path")) (ELam ((PVar "s") (PVar "e") (PVar "key")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "s") (EVar "start")) (EBinOp "==" (EVar "e") (EVar "end"))) (EApp (EVar "Some") (EVar "key")) (EVar "None")))) (EVar "unique")) (EApp (EVar "map") (EApp (EVar "textAt") (EFieldAccess (EVar "px") "pxTexts")))))))
(DTypeSig false "looseWhere" (TyFun (TyCon "PackedIndex") (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))) (TyApp (TyCon "List") (TyCon "LooseUse")))))
(DFunDef false "looseWhere" ((PVar "px") (PVar "wanted")) (EApp (EApp (EApp (EVar "collect") (ELit (LInt 0))) (EBinOp "/" (EApp (EVar "arrayLength") (EFieldAccess (EVar "px") "pxLoose")) (EVar "looseWidth"))) (ELam ((PVar "row")) (EBlock (DoLet false true (PVar "field") (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "*" (EVar "row") (EVar "looseWidth")) (EVar "i"))) (EFieldAccess (EVar "px") "pxLoose")))) (DoExpr (EIf (EApp (EApp (EApp (EVar "wanted") (EApp (EVar "field") (ELit (LInt 0)))) (EApp (EVar "field") (ELit (LInt 1)))) (EApp (EVar "field") (ELit (LInt 2)))) (EApp (EVar "Some") (ERecordCreate "LooseUse" ((fa "luKey" (EApp (EApp (EVar "textAt") (EFieldAccess (EVar "px") "pxTexts")) (EApp (EVar "field") (ELit (LInt 0))))) (fa "luName" (EApp (EApp (EVar "textAt") (EFieldAccess (EVar "px") "pxTexts")) (EApp (EVar "field") (ELit (LInt 1))))) (fa "luUri" (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EVar "field") (ELit (LInt 2)))) (EFieldAccess (EVar "px") "pxPaths"))) (fa "luFirst" (EApp (EVar "field") (ELit (LInt 3)))) (fa "luLast" (EApp (EVar "field") (ELit (LInt 4)))) (fa "luAt" (EIf (EBinOp "<" (EApp (EVar "field") (ELit (LInt 5))) (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "locOf") (EApp (EVar "field") (ELit (LInt 5)))) (EApp (EVar "field") (ELit (LInt 6))))))) (fa "luBinder" (EBinOp "==" (EApp (EVar "field") (ELit (LInt 7))) (ELit (LInt 1))))))) (EVar "None")))))))
(DTypeSig true "looseUsesNamed" (TyFun (TyCon "PackedIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "LooseUse"))))))
(DFunDef false "looseUsesNamed" ((PVar "px") (PVar "path") (PVar "name")) (EMatch (ETuple (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "px") "pxFiles")) (EApp (EApp (EVar "numberOf") (EFieldAccess (EVar "px") "pxTexts")) (EVar "name"))) (arm (PTuple (PCon "Some" (PVar "f")) (PCon "Some" (PVar "n"))) () (EApp (EApp (EVar "looseWhere") (EVar "px")) (ELam (PWild (PVar "named") (PVar "file")) (EBinOp "&&" (EBinOp "==" (EVar "named") (EVar "n")) (EBinOp "==" (EVar "file") (EVar "f")))))) (arm PWild () (EListLit))))
(DTypeSig true "looseUsesOf" (TyFun (TyCon "PackedIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "LooseUse")))))
(DFunDef false "looseUsesOf" ((PVar "px") (PVar "key")) (EMatch (EApp (EApp (EVar "numberOf") (EFieldAccess (EVar "px") "pxTexts")) (EVar "key")) (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EVar "looseWhere") (EVar "px")) (ELam ((PVar "keyed") PWild PWild) (EBinOp "==" (EVar "keyed") (EVar "k"))))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "allLooseUses" (TyFun (TyCon "PackedIndex") (TyApp (TyCon "List") (TyCon "LooseUse"))))
(DFunDef false "allLooseUses" ((PVar "px")) (EApp (EApp (EVar "looseWhere") (EVar "px")) (ELam (PWild PWild PWild) (EVar "True"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "get" false "arrayAt"))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "split" false))))
(DUse false (UseGroup ("tools" "index_wire") ((mem "Reader" false) (mem "Writer" false) (mem "failed" false) (mem "getCount" false) (mem "getInt" false) (mem "getInts" false) (mem "getNatural" false) (mem "getTexts" false) (mem "putInt" false) (mem "putInts" false) (mem "putNatural" false) (mem "putTexts" false))))
(DUse false (UseGroup ("tools" "refindex") ((mem "LooseUse" true) (mem "RefIndex" true))))
(DData Abstract "PackedIndex" () ((variant "PackedIndex" (ConNamed (field "pxTexts" (TyCon "Texts")) (field "pxPaths" (TyApp (TyCon "Array") (TyCon "String"))) (field "pxFiles" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Int"))) (field "pxSites" (TyApp (TyCon "Array") (TyCon "Int"))) (field "pxSiteStart" (TyApp (TyCon "Array") (TyCon "Int"))) (field "pxTokens" (TyApp (TyCon "Array") (TyCon "Int"))) (field "pxTokenStart" (TyApp (TyCon "Array") (TyCon "Int"))) (field "pxLoose" (TyApp (TyCon "Array") (TyCon "Int")))))) ())
(DData Private "Texts" () ((variant "Texts" (ConNamed (field "txChunks" (TyApp (TyCon "Array") (TyCon "String"))) (field "txHashes" (TyApp (TyCon "Array") (TyCon "Int"))) (field "txSlots" (TyApp (TyCon "Array") (TyCon "Int")))))) ())
(DTypeSig false "chunkSize" (TyCon "Int"))
(DFunDef false "chunkSize" () (ELit (LInt 256)))
(DTypeSig false "packTexts" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Texts")))
(DFunDef false "packTexts" ((PVar "texts")) (EBlock (DoLet false false (PVar "hashes") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "hashString")) (EVar "texts")))) (DoLet false false (PVar "slots") (EApp (EApp (EVar "arrayMake") (EApp (EVar "slotsFor") (EApp (EVar "arrayLength") (EVar "hashes")))) (EUnOp "-" (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "eachIndex") (EApp (EVar "arrayLength") (EVar "hashes"))) (ELam ((PVar "i")) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EVar "freeSlot") (EVar "slots")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "hashes")))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "slot")) (EVar "i")) (EVar "slots"))))))) (DoExpr (ERecordCreate "Texts" ((fa "txChunks" (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EApp (EVar "join") (ELit (LString "\n")))) (EApp (EVar "chunksOf") (EVar "texts"))))) (fa "txHashes" (EVar "hashes")) (fa "txSlots" (EVar "slots")))))))
(DTypeSig false "slotsFor" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "slotsFor" ((PVar "n")) (ELetGroup ((lgb "grow" (clause ((PVar "size")) (EIf (EBinOp ">=" (EVar "size") (EBinOp "*" (ELit (LInt 2)) (EVar "n"))) (EVar "size") (EApp (EVar "grow") (EBinOp "*" (ELit (LInt 2)) (EVar "size"))))))) (EApp (EVar "grow") (ELit (LInt 16)))))
(DTypeSig false "firstSlot" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "firstSlot" ((PVar "slots") (PVar "h")) (EApp (EApp (EVar "bitAnd") (EVar "h")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "slots")) (ELit (LInt 1)))))
(DTypeSig false "nextSlot" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "nextSlot" ((PVar "slots") (PVar "slot")) (EApp (EApp (EVar "bitAnd") (EBinOp "+" (EVar "slot") (ELit (LInt 1)))) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "slots")) (ELit (LInt 1)))))
(DTypeSig false "freeSlot" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "freeSlot" ((PVar "slots") (PVar "h")) (ELetGroup ((lgb "go" (clause ((PVar "slot")) (EIf (EBinOp "<" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "slot")) (EVar "slots")) (ELit (LInt 0))) (EVar "slot") (EApp (EVar "go") (EApp (EApp (EVar "nextSlot") (EVar "slots")) (EVar "slot"))))))) (EApp (EVar "go") (EApp (EApp (EVar "firstSlot") (EVar "slots")) (EVar "h")))))
(DTypeSig false "chunksOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "chunksOf" ((PVar "texts")) (ELetGroup ((lgb "go" (clause ((PList) PWild (PList)) (EListLit)) (clause ((PVar "held") PWild (PList)) (EListLit (EApp (EVar "reverse") (EVar "held")))) (clause ((PVar "held") (PVar "n") (PCons (PVar "t") (PVar "ts"))) (EIf (EBinOp "==" (EVar "n") (EVar "chunkSize")) (EBinOp "::" (EApp (EVar "reverse") (EVar "held")) (EApp (EApp (EApp (EVar "go") (EListLit (EVar "t"))) (ELit (LInt 1))) (EVar "ts"))) (EApp (EApp (EApp (EVar "go") (EBinOp "::" (EVar "t") (EVar "held"))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "ts")))))) (EApp (EApp (EApp (EVar "go") (EListLit)) (ELit (LInt 0))) (EVar "texts"))))
(DTypeSig false "textAt" (TyFun (TyCon "Texts") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "textAt" ((PVar "texts") (PVar "i")) (EBlock (DoLet false false (PVar "chunk") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "/" (EVar "i") (EVar "chunkSize"))) (EFieldAccess (EVar "texts") "txChunks"))) (DoExpr (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "arrayAt") (EBinOp "%" (EVar "i") (EVar "chunkSize"))) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "chunk"))))))))
(DTypeSig false "numberOf" (TyFun (TyCon "Texts") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "numberOf" ((PVar "texts") (PVar "wanted")) (EBlock (DoLet false false (PVar "h") (EApp (EVar "hashString") (EVar "wanted"))) (DoLet false true (PVar "go") (ELam ((PVar "slot")) (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "slot")) (EFieldAccess (EVar "texts") "txSlots")) (arm (PVar "i") ((GBool (EBinOp "<" (EVar "i") (ELit (LInt 0))))) (EVar "None")) (arm (PVar "i") ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "texts") "txHashes")) (EVar "h")) (EBinOp "==" (EApp (EApp (EVar "textAt") (EVar "texts")) (EVar "i")) (EVar "wanted"))))) (EApp (EVar "Some") (EVar "i"))) (arm PWild () (EApp (EVar "go") (EApp (EApp (EVar "nextSlot") (EFieldAccess (EVar "texts") "txSlots")) (EVar "slot"))))))) (DoExpr (EApp (EVar "go") (EApp (EApp (EVar "firstSlot") (EFieldAccess (EVar "texts") "txSlots")) (EVar "h"))))))
(DTypeSig false "eachIndex" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "eachIndex" ((PVar "n") (PVar "f")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "n")) (EBlock (DoExpr (EApp (EVar "f") (EVar "i"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit LUnit))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "siteDef" (TyCon "Int"))
(DFunDef false "siteDef" () (ELit (LInt 0)))
(DTypeSig false "siteUse" (TyCon "Int"))
(DFunDef false "siteUse" () (ELit (LInt 1)))
(DTypeSig false "siteImport" (TyCon "Int"))
(DFunDef false "siteImport" () (ELit (LInt 2)))
(DTypeSig false "siteWidth" (TyCon "Int"))
(DFunDef false "siteWidth" () (ELit (LInt 3)))
(DTypeSig false "tokenWidth" (TyCon "Int"))
(DFunDef false "tokenWidth" () (ELit (LInt 3)))
(DTypeSig false "looseWidth" (TyCon "Int"))
(DFunDef false "looseWidth" () (ELit (LInt 8)))
(DTypeSig false "place" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "place" ((PVar "line") (PVar "col")) (EBinOp "+" (EBinOp "+" (EBinOp "*" (EVar "line") (EVar "columnSpan")) (EVar "col")) (EBinOp "/" (EVar "columnSpan") (ELit (LInt 2)))))
(DTypeSig false "columnSpan" (TyCon "Int"))
(DFunDef false "columnSpan" () (ELit (LInt 16777216)))
(DTypeSig false "placeLine" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "placeLine" ((PVar "p")) (EBinOp "/" (EVar "p") (EVar "columnSpan")))
(DTypeSig false "placeCol" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "placeCol" ((PVar "p")) (EBinOp "-" (EBinOp "%" (EVar "p") (EVar "columnSpan")) (EBinOp "/" (EVar "columnSpan") (ELit (LInt 2)))))
(DTypeSig false "startOf" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "startOf" ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (EApp (EApp (EVar "place") (EVar "line")) (EVar "col")))
(DTypeSig false "endOf" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "endOf" ((PCon "Loc" PWild PWild PWild (PVar "line") (PVar "col"))) (EApp (EApp (EVar "place") (EVar "line")) (EVar "col")))
(DTypeSig false "locOf" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Loc"))))
(DFunDef false "locOf" ((PVar "start") (PVar "end")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EApp (EVar "placeLine") (EVar "start"))) (EApp (EVar "placeCol") (EVar "start"))) (EApp (EVar "placeLine") (EVar "end"))) (EApp (EVar "placeCol") (EVar "end"))))
(DData Abstract "FilePack" () ((variant "FilePack" (ConNamed (field "fpTexts" (TyApp (TyCon "Array") (TyCon "String"))) (field "fpPaths" (TyApp (TyCon "Array") (TyCon "String"))) (field "fpSites" (TyApp (TyCon "Array") (TyCon "Int"))) (field "fpTokens" (TyApp (TyCon "Array") (TyCon "Int"))) (field "fpRuns" (TyApp (TyCon "Array") (TyCon "Int"))) (field "fpLoose" (TyApp (TyCon "Array") (TyCon "Int")))))) ())
(DTypeSig false "fileSiteWidth" (TyCon "Int"))
(DFunDef false "fileSiteWidth" () (ELit (LInt 4)))
(DData Private "Numbering" () ((variant "Numbering" (ConNamed (field "nmOf" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Int"))) (field "nmOrder" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "newNumbering" (TyFun (TyCon "Unit") (TyCon "Numbering")))
(DFunDef false "newNumbering" ((PLit LUnit)) (ERecordCreate "Numbering" ((fa "nmOf" (EApp (EVar "hmNew") (ELit LUnit))) (fa "nmOrder" (EApp (EVar "Ref") (EListLit))))))
(DTypeSig false "numberIn" (TyFun (TyCon "Numbering") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "numberIn" ((PVar "numbering") (PVar "text")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "text")) (EFieldAccess (EVar "numbering") "nmOf")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "n") (EApp (EVar "H.size") (EFieldAccess (EVar "numbering") "nmOf"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "text")) (EVar "n")) (EFieldAccess (EVar "numbering") "nmOf"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "numbering") "nmOrder")) (EBinOp "::" (EVar "text") (EUnOp "!" (EFieldAccess (EVar "numbering") "nmOrder"))))) (DoExpr (EVar "n"))))))
(DTypeSig false "numbered" (TyFun (TyCon "Numbering") (TyApp (TyCon "Array") (TyCon "String"))))
(DFunDef false "numbered" ((PVar "numbering")) (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "numbering") "nmOrder")))))
(DTypeSig false "rowCount" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a")))) (TyCon "Int")))
(DFunDef false "rowCount" ((PVar "table")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PVar "rows")) (EBinOp "+" (EVar "n") (EApp (EMethodRef "length") (EUnOp "!" (EVar "rows")))))) (ELit (LInt 0))) (EApp (EVar "H.values") (EVar "table"))))
(DTypeSig true "packFile" (TyFun (TyCon "RefIndex") (TyCon "FilePack")))
(DFunDef false "packFile" ((PVar "index")) (EBlock (DoLet false false (PVar "texts") (EApp (EVar "newNumbering") (ELit LUnit))) (DoLet false false (PVar "paths") (EApp (EVar "newNumbering") (ELit LUnit))) (DoLet false false (PVar "sites") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EVar "fileSiteWidth") (EBinOp "+" (EBinOp "+" (EApp (EVar "rowCount") (EFieldAccess (EMethodRef "index") "defs")) (EApp (EVar "rowCount") (EFieldAccess (EMethodRef "index") "refs"))) (EApp (EVar "rowCount") (EFieldAccess (EMethodRef "index") "imports"))))) (ELit (LInt 0)))) (DoLet false false (PVar "at") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false true (PVar "put") (ELam ((PVar "rows")) (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EUnOp "!" (EVar "at"))) (EVar "x")) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "at")) (EBinOp "+" (EUnOp "!" (EVar "at")) (ELit (LInt 1))))))))) (DoLet false true (PVar "fileSites") (ELam ((PVar "kind")) (ELam ((PVar "table")) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "key") (PVar "rows"))) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "numberIn") (EVar "texts")) (EVar "key"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "path") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "put") (EVar "sites")) (EVar "k"))) (DoExpr (EApp (EApp (EVar "put") (EVar "sites")) (EBinOp "+" (EBinOp "*" (EApp (EApp (EVar "numberIn") (EVar "paths")) (EVar "path")) (ELit (LInt 4))) (EVar "kind")))) (DoExpr (EApp (EApp (EVar "put") (EVar "sites")) (EApp (EVar "startOf") (EVar "loc")))) (DoExpr (EApp (EApp (EVar "put") (EVar "sites")) (EApp (EVar "endOf") (EVar "loc"))))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "rows")))))))) (EApp (EVar "H.entries") (EVar "table")))))) (DoExpr (EApp (EApp (EVar "fileSites") (EVar "siteDef")) (EFieldAccess (EMethodRef "index") "defs"))) (DoExpr (EApp (EApp (EVar "fileSites") (EVar "siteUse")) (EFieldAccess (EMethodRef "index") "refs"))) (DoExpr (EApp (EApp (EVar "fileSites") (EVar "siteImport")) (EFieldAccess (EMethodRef "index") "imports"))) (DoLet false false (PVar "tokens") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EVar "tokenWidth") (EApp (EVar "rowCount") (EFieldAccess (EMethodRef "index") "occ")))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "at")) (ELit (LInt 0)))) (DoLet false false (PVar "runs") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "path") (PVar "rows"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "loc") (PVar "key"))) (EBlock (DoExpr (EApp (EApp (EVar "put") (EVar "tokens")) (EApp (EVar "startOf") (EVar "loc")))) (DoExpr (EApp (EApp (EVar "put") (EVar "tokens")) (EApp (EVar "endOf") (EVar "loc")))) (DoExpr (EApp (EApp (EVar "put") (EVar "tokens")) (EApp (EApp (EVar "numberIn") (EVar "texts")) (EVar "key"))))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "rows"))))) (DoExpr (EListLit (EApp (EApp (EVar "numberIn") (EVar "paths")) (EVar "path")) (EApp (EMethodRef "length") (EUnOp "!" (EVar "rows")))))))) (EApp (EVar "H.entries") (EFieldAccess (EMethodRef "index") "occ")))) (DoLet false false (PVar "loose") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EVar "looseWidth") (EApp (EVar "rowCount") (EFieldAccess (EMethodRef "index") "looseIn")))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "at")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple PWild (PVar "rows"))) (EApp (EApp (EDictApp "each") (ELam ((PVar "u")) (EBlock (DoLet false false (PTuple (PVar "start") (PVar "end")) (EMatch (EFieldAccess (EVar "u") "luAt") (arm (PCon "Some" (PVar "loc")) () (ETuple (EApp (EVar "startOf") (EVar "loc")) (EApp (EVar "endOf") (EVar "loc")))) (arm (PCon "None") () (ETuple (EUnOp "-" (ELit (LInt 1))) (EUnOp "-" (ELit (LInt 1))))))) (DoExpr (EApp (EApp (EVar "put") (EVar "loose")) (EApp (EApp (EVar "numberIn") (EVar "texts")) (EFieldAccess (EVar "u") "luKey")))) (DoExpr (EApp (EApp (EVar "put") (EVar "loose")) (EApp (EApp (EVar "numberIn") (EVar "texts")) (EFieldAccess (EVar "u") "luName")))) (DoExpr (EApp (EApp (EVar "put") (EVar "loose")) (EApp (EApp (EVar "numberIn") (EVar "paths")) (EFieldAccess (EVar "u") "luUri")))) (DoExpr (EApp (EApp (EVar "put") (EVar "loose")) (EFieldAccess (EVar "u") "luFirst"))) (DoExpr (EApp (EApp (EVar "put") (EVar "loose")) (EFieldAccess (EVar "u") "luLast"))) (DoExpr (EApp (EApp (EVar "put") (EVar "loose")) (EVar "start"))) (DoExpr (EApp (EApp (EVar "put") (EVar "loose")) (EVar "end"))) (DoExpr (EApp (EApp (EVar "put") (EVar "loose")) (EIf (EFieldAccess (EVar "u") "luBinder") (ELit (LInt 1)) (ELit (LInt 0)))))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "rows")))))) (EApp (EVar "H.entries") (EFieldAccess (EMethodRef "index") "looseIn")))) (DoExpr (ERecordCreate "FilePack" ((fa "fpTexts" (EApp (EVar "numbered") (EVar "texts"))) (fa "fpPaths" (EApp (EVar "numbered") (EVar "paths"))) (fa "fpSites" (EVar "sites")) (fa "fpTokens" (EVar "tokens")) (fa "fpRuns" (EApp (EVar "arrayFromList") (EVar "runs"))) (fa "fpLoose" (EVar "loose")))))))
(DTypeSig true "putPack" (TyFun (TyCon "FilePack") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putPack" ((PVar "pack") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putTexts") (EFieldAccess (EVar "pack") "fpTexts")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putTexts") (EFieldAccess (EVar "pack") "fpPaths")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "putRows") (EVar "fileSiteWidth")) (ELit (LInt 2))) (EFieldAccess (EVar "pack") "fpSites")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "putRows") (EVar "tokenWidth")) (ELit (LInt 0))) (EFieldAccess (EVar "pack") "fpTokens")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInts") (EFieldAccess (EVar "pack") "fpRuns")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInts") (EFieldAccess (EVar "pack") "fpLoose")) (EVar "w")))))
(DTypeSig true "getPack" (TyFun (TyCon "Reader") (TyApp (TyCon "Option") (TyCon "FilePack"))))
(DFunDef false "getPack" ((PVar "r")) (EBlock (DoLet false false (PVar "texts") (EApp (EVar "getTexts") (EVar "r"))) (DoLet false false (PVar "paths") (EApp (EVar "getTexts") (EVar "r"))) (DoLet false false (PVar "sites") (EApp (EApp (EApp (EVar "getRows") (EVar "fileSiteWidth")) (ELit (LInt 2))) (EVar "r"))) (DoLet false false (PVar "tokens") (EApp (EApp (EApp (EVar "getRows") (EVar "tokenWidth")) (ELit (LInt 0))) (EVar "r"))) (DoLet false false (PVar "runs") (EApp (EVar "getInts") (EVar "r"))) (DoLet false false (PVar "loose") (EApp (EVar "getInts") (EVar "r"))) (DoLet false false (PVar "pack") (ERecordCreate "FilePack" ((fa "fpTexts" (EVar "texts")) (fa "fpPaths" (EVar "paths")) (fa "fpSites" (EVar "sites")) (fa "fpTokens" (EVar "tokens")) (fa "fpRuns" (EVar "runs")) (fa "fpLoose" (EVar "loose"))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "failed") (EVar "r"))) (EApp (EVar "wellFormed") (EVar "pack"))) (EApp (EVar "Some") (EVar "pack")) (EVar "None")))))
(DTypeSig false "putRows" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Writer") (TyCon "Unit"))))))
(DFunDef false "putRows" ((PVar "width") (PVar "at") (PVar "rows") (PVar "w")) (EBlock (DoLet false false (PVar "count") (EBinOp "/" (EApp (EVar "arrayLength") (EVar "rows")) (EVar "width"))) (DoExpr (EApp (EApp (EVar "putNatural") (EDictApp "count")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "eachIndex") (EDictApp "count")) (ELam ((PVar "row")) (EApp (EApp (EVar "eachIndex") (EVar "width")) (ELam ((PVar "field")) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "*" (EVar "row") (EVar "width")) (EVar "field"))) (EVar "rows"))) (DoExpr (EIf (EBinOp "==" (EVar "field") (EVar "at")) (EBlock (DoExpr (EApp (EApp (EVar "putInt") (EApp (EVar "placeLine") (EVar "x"))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EApp (EVar "placeCol") (EVar "x"))) (EVar "w")))) (EIf (EBinOp "==" (EVar "field") (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "*" (EVar "row") (EVar "width")) (EVar "at"))) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "putInt") (EBinOp "-" (EApp (EVar "placeLine") (EVar "x")) (EApp (EVar "placeLine") (EVar "start")))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EBinOp "-" (EApp (EVar "placeCol") (EVar "x")) (EApp (EVar "placeCol") (EVar "start")))) (EVar "w")))) (EApp (EApp (EVar "putNatural") (EVar "x")) (EVar "w")))))))))))))
(DTypeSig false "getRows" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Reader") (TyApp (TyCon "Array") (TyCon "Int"))))))
(DFunDef false "getRows" ((PVar "width") (PVar "at") (PVar "r")) (EBlock (DoLet false false (PVar "count") (EApp (EVar "getCount") (EVar "r"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EDictApp "count") (EVar "width"))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "eachIndex") (EDictApp "count")) (ELam ((PVar "row")) (EApp (EApp (EVar "eachIndex") (EVar "width")) (ELam ((PVar "field")) (EBlock (DoLet false false (PVar "x") (EIf (EBinOp "==" (EVar "field") (EVar "at")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "getInt") (EVar "r"))) (DoExpr (EApp (EApp (EVar "place") (EVar "line")) (EApp (EVar "getInt") (EVar "r"))))) (EIf (EBinOp "==" (EVar "field") (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "*" (EVar "row") (EVar "width")) (EVar "at"))) (EVar "rows"))) (DoLet false false (PVar "line") (EBinOp "+" (EApp (EVar "placeLine") (EVar "start")) (EApp (EVar "getInt") (EVar "r")))) (DoExpr (EApp (EApp (EVar "place") (EVar "line")) (EBinOp "+" (EApp (EVar "placeCol") (EVar "start")) (EApp (EVar "getInt") (EVar "r")))))) (EApp (EVar "getNatural") (EVar "r"))))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EBinOp "*" (EVar "row") (EVar "width")) (EVar "field"))) (EVar "x")) (EVar "rows"))))))))) (DoExpr (EVar "rows"))))
(DTypeSig false "wellFormed" (TyFun (TyCon "FilePack") (TyCon "Bool")))
(DFunDef false "wellFormed" ((PVar "pack")) (EBlock (DoLet false false (PVar "textCount") (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpTexts"))) (DoLet false false (PVar "pathCount") (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpPaths"))) (DoLet false true (PVar "isText") (ELam ((PVar "n")) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (EVar "textCount"))))) (DoLet false true (PVar "isPath") (ELam ((PVar "n")) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (EVar "pathCount"))))) (DoLet false true (PVar "rowsHold") (ELam ((PVar "rows")) (ELam ((PVar "width")) (ELam ((PVar "holds")) (EBinOp "&&" (EBinOp "==" (EBinOp "%" (EApp (EVar "arrayLength") (EVar "rows")) (EVar "width")) (ELit (LInt 0))) (EApp (EApp (EVar "allIndex") (EBinOp "/" (EApp (EVar "arrayLength") (EVar "rows")) (EVar "width"))) (ELam ((PVar "row")) (EApp (EVar "holds") (EBinOp "*" (EVar "row") (EVar "width")))))))))) (DoLet false false (PVar "tokenRows") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "sitesHold") (EApp (EApp (EApp (EVar "rowsHold") (EFieldAccess (EVar "pack") "fpSites")) (EVar "fileSiteWidth")) (ELam ((PVar "from")) (EBlock (DoLet false false (PVar "tag") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 1)))) (EFieldAccess (EVar "pack") "fpSites"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isText") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "from")) (EFieldAccess (EVar "pack") "fpSites"))) (EBinOp ">=" (EVar "tag") (ELit (LInt 0)))) (EApp (EVar "isPath") (EBinOp "/" (EVar "tag") (ELit (LInt 4)))))))))) (DoLet false false (PVar "runsHold") (EApp (EApp (EApp (EVar "rowsHold") (EFieldAccess (EVar "pack") "fpRuns")) (ELit (LInt 2))) (ELam ((PVar "from")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 1)))) (EFieldAccess (EVar "pack") "fpRuns"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tokenRows")) (EBinOp "+" (EUnOp "!" (EVar "tokenRows")) (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EVar "rows"))))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "rows") (ELit (LInt 0))) (EApp (EVar "isPath") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "from")) (EFieldAccess (EVar "pack") "fpRuns"))))))))) (DoLet false false (PVar "tokensHold") (EApp (EApp (EApp (EVar "rowsHold") (EFieldAccess (EVar "pack") "fpTokens")) (EVar "tokenWidth")) (ELam ((PVar "from")) (EApp (EVar "isText") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 2)))) (EFieldAccess (EVar "pack") "fpTokens")))))) (DoLet false false (PVar "looseHold") (EApp (EApp (EApp (EVar "rowsHold") (EFieldAccess (EVar "pack") "fpLoose")) (EVar "looseWidth")) (ELam ((PVar "from")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isText") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "from")) (EFieldAccess (EVar "pack") "fpLoose"))) (EApp (EVar "isText") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 1)))) (EFieldAccess (EVar "pack") "fpLoose")))) (EApp (EVar "isPath") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 2)))) (EFieldAccess (EVar "pack") "fpLoose"))))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EVar "sitesHold") (EVar "runsHold")) (EVar "tokensHold")) (EVar "looseHold")) (EBinOp "==" (EBinOp "*" (EUnOp "!" (EVar "tokenRows")) (EVar "tokenWidth")) (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpTokens")))))))
(DTypeSig false "allIndex" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyCon "Bool"))))
(DFunDef false "allIndex" ((PVar "n") (PVar "holds")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "True") (EIf (EApp (EVar "holds") (EVar "i")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "False")))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig true "assemble" (TyFun (TyApp (TyCon "List") (TyCon "FilePack")) (TyCon "PackedIndex")))
(DFunDef false "assemble" ((PVar "packs")) (EBlock (DoLet false false (PVar "texts") (EApp (EVar "newNumbering") (ELit LUnit))) (DoLet false false (PVar "paths") (EApp (EVar "newNumbering") (ELit LUnit))) (DoLet false false (PVar "mapped") (EApp (EApp (EMethodRef "map") (ELam ((PVar "pack")) (ETuple (EVar "pack") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EApp (EVar "numberIn") (EVar "texts"))) (EApp (EMethodRef "toList") (EFieldAccess (EVar "pack") "fpTexts")))) (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EApp (EVar "numberIn") (EVar "paths"))) (EApp (EMethodRef "toList") (EFieldAccess (EVar "pack") "fpPaths"))))))) (EVar "packs"))) (DoLet false false (PVar "textCount") (EApp (EVar "H.size") (EFieldAccess (EVar "texts") "nmOf"))) (DoLet false false (PVar "pathCount") (EApp (EVar "H.size") (EFieldAccess (EVar "paths") "nmOf"))) (DoLet false false (PVar "siteStart") (EApp (EApp (EVar "arrayMake") (EBinOp "+" (EVar "textCount") (ELit (LInt 1)))) (ELit (LInt 0)))) (DoLet false false (PVar "tokenStart") (EApp (EApp (EVar "arrayMake") (EBinOp "+" (EVar "pathCount") (ELit (LInt 1)))) (ELit (LInt 0)))) (DoLet false false (PVar "looseCount") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "pack") (PVar "textOf") (PVar "pathOf"))) (EBlock (DoExpr (EApp (EApp (EVar "eachIndex") (EBinOp "/" (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpSites")) (EVar "fileSiteWidth"))) (ELam ((PVar "row")) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "*" (EVar "row") (EVar "fileSiteWidth"))) (EFieldAccess (EVar "pack") "fpSites"))) (EVar "textOf"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "siteStart")) (ELit (LInt 1)))) (EVar "siteStart"))))))) (DoExpr (EApp (EApp (EVar "eachIndex") (EBinOp "/" (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpRuns")) (ELit (LInt 2)))) (ELam ((PVar "run")) (EBlock (DoLet false false (PVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "*" (EVar "run") (ELit (LInt 2)))) (EFieldAccess (EVar "pack") "fpRuns"))) (EVar "pathOf"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "f") (ELit (LInt 1)))) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "f") (ELit (LInt 1)))) (EVar "tokenStart")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "*" (EVar "run") (ELit (LInt 2))) (ELit (LInt 1)))) (EFieldAccess (EVar "pack") "fpRuns")))) (EVar "tokenStart"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "looseCount")) (EBinOp "+" (EUnOp "!" (EVar "looseCount")) (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpLoose")))))))) (EVar "mapped"))) (DoExpr (EApp (EVar "runningSum") (EVar "siteStart"))) (DoExpr (EApp (EVar "runningSum") (EVar "tokenStart"))) (DoLet false false (PVar "sites") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "textCount")) (EVar "siteStart")) (EVar "siteWidth"))) (ELit (LInt 0)))) (DoLet false false (PVar "tokens") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "pathCount")) (EVar "tokenStart")) (EVar "tokenWidth"))) (ELit (LInt 0)))) (DoLet false false (PVar "loose") (EApp (EApp (EVar "arrayMake") (EUnOp "!" (EVar "looseCount"))) (ELit (LInt 0)))) (DoLet false false (PVar "siteNext") (EApp (EApp (EVar "arrayMake") (EVar "textCount")) (ELit (LInt 0)))) (DoLet false false (PVar "tokenNext") (EApp (EApp (EVar "arrayMake") (EVar "pathCount")) (ELit (LInt 0)))) (DoLet false false (PVar "looseAt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "pack") (PVar "textOf") (PVar "pathOf"))) (EBlock (DoExpr (EApp (EApp (EVar "eachIndex") (EBinOp "/" (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpSites")) (EVar "fileSiteWidth"))) (ELam ((PVar "row")) (EBlock (DoLet false false (PVar "from") (EBinOp "*" (EVar "row") (EVar "fileSiteWidth"))) (DoLet false false (PVar "k") (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "from")) (EFieldAccess (EVar "pack") "fpSites"))) (EVar "textOf"))) (DoLet false false (PVar "tag") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 1)))) (EFieldAccess (EVar "pack") "fpSites"))) (DoLet false false (PVar "to") (EBinOp "*" (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "siteStart")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "siteNext"))) (EVar "siteWidth"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "siteNext")) (ELit (LInt 1)))) (EVar "siteNext"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "to")) (EBinOp "+" (EBinOp "*" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "/" (EVar "tag") (ELit (LInt 4)))) (EVar "pathOf")) (ELit (LInt 4))) (EBinOp "%" (EVar "tag") (ELit (LInt 4))))) (EVar "sites"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "to") (ELit (LInt 1)))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 2)))) (EFieldAccess (EVar "pack") "fpSites"))) (EVar "sites"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "to") (ELit (LInt 2)))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 3)))) (EFieldAccess (EVar "pack") "fpSites"))) (EVar "sites"))))))) (DoLet false false (PVar "fromRow") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "eachIndex") (EBinOp "/" (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpRuns")) (ELit (LInt 2)))) (ELam ((PVar "run")) (EBlock (DoLet false false (PVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "*" (EVar "run") (ELit (LInt 2)))) (EFieldAccess (EVar "pack") "fpRuns"))) (EVar "pathOf"))) (DoExpr (EApp (EApp (EVar "eachIndex") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "*" (EVar "run") (ELit (LInt 2))) (ELit (LInt 1)))) (EFieldAccess (EVar "pack") "fpRuns"))) (ELam (PWild) (EBlock (DoLet false false (PVar "from") (EBinOp "*" (EUnOp "!" (EVar "fromRow")) (EVar "tokenWidth"))) (DoLet false false (PVar "to") (EBinOp "*" (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "f")) (EVar "tokenStart")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "f")) (EVar "tokenNext"))) (EVar "tokenWidth"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "f")) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "f")) (EVar "tokenNext")) (ELit (LInt 1)))) (EVar "tokenNext"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "to")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "from")) (EFieldAccess (EVar "pack") "fpTokens"))) (EVar "tokens"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "to") (ELit (LInt 1)))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 1)))) (EFieldAccess (EVar "pack") "fpTokens"))) (EVar "tokens"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "to") (ELit (LInt 2)))) (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "from") (ELit (LInt 2)))) (EFieldAccess (EVar "pack") "fpTokens"))) (EVar "textOf"))) (EVar "tokens"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fromRow")) (EBinOp "+" (EUnOp "!" (EVar "fromRow")) (ELit (LInt 1))))))))))))) (DoExpr (EApp (EApp (EVar "eachIndex") (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpLoose"))) (ELam ((PVar "i")) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "pack") "fpLoose"))) (DoLet false false (PVar "field") (EBinOp "%" (EVar "i") (EVar "looseWidth"))) (DoLet false false (PVar "y") (EIf (EBinOp "<" (EVar "field") (ELit (LInt 2))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "x")) (EVar "textOf")) (EIf (EBinOp "==" (EVar "field") (ELit (LInt 2))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "x")) (EVar "pathOf")) (EVar "x")))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EUnOp "!" (EVar "looseAt")) (EVar "i"))) (EVar "y")) (EVar "loose"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "looseAt")) (EBinOp "+" (EUnOp "!" (EVar "looseAt")) (EApp (EVar "arrayLength") (EFieldAccess (EVar "pack") "fpLoose")))))))) (EVar "mapped"))) (DoExpr (ERecordCreate "PackedIndex" ((fa "pxTexts" (EApp (EVar "packTexts") (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "texts") "nmOrder"))))) (fa "pxPaths" (EApp (EVar "numbered") (EVar "paths"))) (fa "pxFiles" (EFieldAccess (EVar "paths") "nmOf")) (fa "pxSites" (EVar "sites")) (fa "pxSiteStart" (EVar "siteStart")) (fa "pxTokens" (EVar "tokens")) (fa "pxTokenStart" (EVar "tokenStart")) (fa "pxLoose" (EVar "loose")))))))
(DTypeSig false "runningSum" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "Unit")))
(DFunDef false "runningSum" ((PVar "xs")) (EApp (EApp (EVar "eachIndex") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "xs")) (ELit (LInt 1)))) (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "xs")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "xs")))) (EVar "xs")))))
(DTypeSig false "collect" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "collect" ((PVar "first") (PVar "end") (PVar "read")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp "<" (EVar "i") (EVar "first")) (EVar "acc") (EMatch (EApp (EVar "read") (EVar "i")) (arm (PCon "Some" (PVar "x")) () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "x") (EVar "acc")))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "acc")))))))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "end") (ELit (LInt 1)))) (EListLit))))
(DTypeSig false "bounds" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "bounds" ((PVar "starts") (PVar "n")) (EIf (EBinOp "<" (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EVar "starts"))) (ETuple (EApp (EApp (EVar "arrayGetUnsafe") (EVar "n")) (EVar "starts")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "starts"))) (ETuple (ELit (LInt 0)) (ELit (LInt 0)))))
(DTypeSig false "sitesOf" (TyFun (TyCon "Int") (TyFun (TyCon "PackedIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))))
(DFunDef false "sitesOf" ((PVar "kind") (PVar "px") (PVar "key")) (EMatch (EApp (EApp (EVar "numberOf") (EFieldAccess (EVar "px") "pxTexts")) (EVar "key")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "k")) () (EBlock (DoLet false false (PTuple (PVar "first") (PVar "end")) (EApp (EApp (EVar "bounds") (EFieldAccess (EVar "px") "pxSiteStart")) (EVar "k"))) (DoExpr (EApp (EApp (EApp (EVar "collect") (EVar "first")) (EVar "end")) (ELam ((PVar "row")) (EBlock (DoLet false false (PVar "at") (EBinOp "*" (EVar "row") (EVar "siteWidth"))) (DoLet false false (PVar "tag") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EFieldAccess (EVar "px") "pxSites"))) (DoExpr (EIf (EBinOp "==" (EBinOp "%" (EVar "tag") (ELit (LInt 4))) (EVar "kind")) (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "/" (EVar "tag") (ELit (LInt 4)))) (EFieldAccess (EVar "px") "pxPaths")) (EApp (EApp (EVar "locOf") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EFieldAccess (EVar "px") "pxSites"))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "at") (ELit (LInt 2)))) (EFieldAccess (EVar "px") "pxSites"))))) (EVar "None")))))))))))
(DTypeSig true "defsOf" (TyFun (TyCon "PackedIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "defsOf" () (EApp (EVar "sitesOf") (EVar "siteDef")))
(DTypeSig true "usesOf" (TyFun (TyCon "PackedIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "usesOf" () (EApp (EVar "sitesOf") (EVar "siteUse")))
(DTypeSig true "importSitesOf" (TyFun (TyCon "PackedIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "importSitesOf" () (EApp (EVar "sitesOf") (EVar "siteImport")))
(DTypeSig false "tokenRows" (TyFun (TyCon "PackedIndex") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyVar "a"))))) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "tokenRows" ((PVar "px") (PVar "path") (PVar "read")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "px") "pxFiles")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "f")) () (EBlock (DoLet false false (PTuple (PVar "first") (PVar "end")) (EApp (EApp (EVar "bounds") (EFieldAccess (EVar "px") "pxTokenStart")) (EVar "f"))) (DoExpr (EApp (EApp (EApp (EVar "collect") (EVar "first")) (EVar "end")) (ELam ((PVar "row")) (EBlock (DoLet false false (PVar "at") (EBinOp "*" (EVar "row") (EVar "tokenWidth"))) (DoExpr (EApp (EApp (EApp (EVar "read") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EFieldAccess (EVar "px") "pxTokens"))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EFieldAccess (EVar "px") "pxTokens"))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "at") (ELit (LInt 2)))) (EFieldAccess (EVar "px") "pxTokens"))))))))))))
(DData Public "TokenRow" () ((variant "TokenRow" (ConPos (TyCon "Loc") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "TokenRow")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TokenRow" (PVar "$der$a0") (PVar "$der$a1")) (PCon "TokenRow" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DTypeSig true "tokenRowsIn" (TyFun (TyCon "PackedIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "TokenRow")))))
(DFunDef false "tokenRowsIn" ((PVar "px") (PVar "path")) (EApp (EApp (EApp (EVar "tokenRows") (EVar "px")) (EVar "path")) (ELam ((PVar "s") (PVar "e") (PVar "key")) (EApp (EVar "Some") (EApp (EApp (EVar "TokenRow") (EApp (EApp (EVar "locOf") (EVar "s")) (EVar "e"))) (EVar "key"))))))
(DTypeSig true "packedTexts" (TyFun (TyCon "PackedIndex") (TyApp (TyCon "Array") (TyCon "String"))))
(DFunDef false "packedTexts" ((PVar "px")) (EApp (EVar "arrayFromList") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "split") (ELit (LString "\n")))) (EApp (EMethodRef "toList") (EFieldAccess (EFieldAccess (EVar "px") "pxTexts") "txChunks")))))
(DTypeSig true "bindersAtToken" (TyFun (TyCon "PackedIndex") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "bindersAtToken" ((PVar "px") (PVar "path") (PVar "loc")) (EBlock (DoLet false false (PVar "start") (EApp (EVar "startOf") (EVar "loc"))) (DoLet false false (PVar "end") (EApp (EVar "endOf") (EVar "loc"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "tokenRows") (EVar "px")) (EVar "path")) (ELam ((PVar "s") (PVar "e") (PVar "key")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "s") (EVar "start")) (EBinOp "==" (EVar "e") (EVar "end"))) (EApp (EVar "Some") (EVar "key")) (EVar "None")))) (EVar "unique")) (EApp (EMethodRef "map") (EApp (EVar "textAt") (EFieldAccess (EVar "px") "pxTexts")))))))
(DTypeSig false "looseWhere" (TyFun (TyCon "PackedIndex") (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))) (TyApp (TyCon "List") (TyCon "LooseUse")))))
(DFunDef false "looseWhere" ((PVar "px") (PVar "wanted")) (EApp (EApp (EApp (EVar "collect") (ELit (LInt 0))) (EBinOp "/" (EApp (EVar "arrayLength") (EFieldAccess (EVar "px") "pxLoose")) (EVar "looseWidth"))) (ELam ((PVar "row")) (EBlock (DoLet false true (PVar "field") (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "*" (EVar "row") (EVar "looseWidth")) (EVar "i"))) (EFieldAccess (EVar "px") "pxLoose")))) (DoExpr (EIf (EApp (EApp (EApp (EVar "wanted") (EApp (EVar "field") (ELit (LInt 0)))) (EApp (EVar "field") (ELit (LInt 1)))) (EApp (EVar "field") (ELit (LInt 2)))) (EApp (EVar "Some") (ERecordCreate "LooseUse" ((fa "luKey" (EApp (EApp (EVar "textAt") (EFieldAccess (EVar "px") "pxTexts")) (EApp (EVar "field") (ELit (LInt 0))))) (fa "luName" (EApp (EApp (EVar "textAt") (EFieldAccess (EVar "px") "pxTexts")) (EApp (EVar "field") (ELit (LInt 1))))) (fa "luUri" (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EVar "field") (ELit (LInt 2)))) (EFieldAccess (EVar "px") "pxPaths"))) (fa "luFirst" (EApp (EVar "field") (ELit (LInt 3)))) (fa "luLast" (EApp (EVar "field") (ELit (LInt 4)))) (fa "luAt" (EIf (EBinOp "<" (EApp (EVar "field") (ELit (LInt 5))) (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "locOf") (EApp (EVar "field") (ELit (LInt 5)))) (EApp (EVar "field") (ELit (LInt 6))))))) (fa "luBinder" (EBinOp "==" (EApp (EVar "field") (ELit (LInt 7))) (ELit (LInt 1))))))) (EVar "None")))))))
(DTypeSig true "looseUsesNamed" (TyFun (TyCon "PackedIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "LooseUse"))))))
(DFunDef false "looseUsesNamed" ((PVar "px") (PVar "path") (PVar "name")) (EMatch (ETuple (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "px") "pxFiles")) (EApp (EApp (EVar "numberOf") (EFieldAccess (EVar "px") "pxTexts")) (EVar "name"))) (arm (PTuple (PCon "Some" (PVar "f")) (PCon "Some" (PVar "n"))) () (EApp (EApp (EVar "looseWhere") (EVar "px")) (ELam (PWild (PVar "named") (PVar "file")) (EBinOp "&&" (EBinOp "==" (EVar "named") (EVar "n")) (EBinOp "==" (EVar "file") (EVar "f")))))) (arm PWild () (EListLit))))
(DTypeSig true "looseUsesOf" (TyFun (TyCon "PackedIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "LooseUse")))))
(DFunDef false "looseUsesOf" ((PVar "px") (PVar "key")) (EMatch (EApp (EApp (EVar "numberOf") (EFieldAccess (EVar "px") "pxTexts")) (EVar "key")) (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EVar "looseWhere") (EVar "px")) (ELam ((PVar "keyed") PWild PWild) (EBinOp "==" (EVar "keyed") (EVar "k"))))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "allLooseUses" (TyFun (TyCon "PackedIndex") (TyApp (TyCon "List") (TyCon "LooseUse"))))
(DFunDef false "allLooseUses" ((PVar "px")) (EApp (EApp (EVar "looseWhere") (EVar "px")) (ELam (PWild PWild PWild) (EVar "True"))))
