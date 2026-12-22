# META
source_lines=384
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

-- The rows of [groups], one group after another, and where each group starts.
packRows : Int -> List (List (List Int)) -> (Array Int, Array Int)
packRows width groups =
  let total = fold (n g => n + length g) 0 groups
  let rows = arrayMake (total * width) 0
  let starts = arrayMake (length groups + 1) 0
  let at = Ref 0
  let group = Ref 0
  each
    (g =>
      each
        (row =>
          each
            (x =>
              arraySetUnsafe !at x rows
              at := !at + 1)
            row)
        g
      group := !group + 1
      arraySetUnsafe !group (!at / width) starts)
    groups
  (rows, starts)

-- The rows [table] files under [key], oldest first.
filed : HashMap String (Ref (List a)) -> String -> List a
filed table key = match hmGet key table
  Some rows => reverse !rows
  None => []

export
pack : RefIndex -> PackedIndex
pack index =
  let numbers = hmNew ()
  let order = Ref []
  let number text = match hmGet text numbers
    Some n => n
    None =>
      let n = H.size numbers
      hmSet text n numbers
      order := text :: !order
      n
  let files = hmNew ()
  let paths = Ref []
  let file path = match hmGet path files
    Some n => n
    None =>
      let n = H.size files
      hmSet path n files
      paths := path :: !paths
      n
  each (key => ignore (number key)) (H.keys index.defs)
  each (key => ignore (number key)) (H.keys index.refs)
  each (key => ignore (number key)) (H.keys index.imports)
  let siteKeys = reverse !order
  each (path => ignore (file path)) (H.keys index.occ)
  let tokenPaths = reverse !paths
  let siteRow kind (path, loc) = [file path * 4 + kind, startOf loc, endOf loc]
  let (sites, siteStart) =
    packRows
      siteWidth
      (map
        (key =>
          map (siteRow siteDef) (filed index.defs key)
            ++ map (siteRow siteUse) (filed index.refs key)
            ++ map (siteRow siteImport) (filed index.imports key))
        siteKeys)
  let tokenRow (loc, key) = [startOf loc, endOf loc, number key]
  let (tokens, tokenStart) =
    packRows
      tokenWidth
      (map (path => map tokenRow (filed index.occ path)) tokenPaths)
  let looseRow u =
    let (start, end) = match u.luAt
      Some loc => (startOf loc, endOf loc)
      None => (-1, -1)
    [
      number u.luKey,
      number u.luName,
      file u.luUri,
      u.luFirst,
      u.luLast,
      start,
      end,
      if u.luBinder then 1 else 0,
    ]
  let (loose, _) =
    packRows
      looseWidth
      (map
        (path => map looseRow (filed index.looseIn path))
        (H.keys index.looseIn))
  PackedIndex {
    pxTexts = packTexts (reverse !order),
    pxPaths = arrayFromList (reverse !paths),
    pxFiles = files,
    pxSites = sites,
    pxSiteStart = siteStart,
    pxTokens = tokens,
    pxTokenStart = tokenStart,
    pxLoose = loose,
  }

ignore : a -> Unit
ignore _ = ()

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
(DTypeSig false "packRows" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (TyTuple (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "Array") (TyCon "Int"))))))
(DFunDef false "packRows" ((PVar "width") (PVar "groups")) (EBlock (DoLet false false (PVar "total") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PVar "g")) (EBinOp "+" (EVar "n") (EApp (EVar "length") (EVar "g"))))) (ELit (LInt 0))) (EVar "groups"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EVar "total") (EVar "width"))) (ELit (LInt 0)))) (DoLet false false (PVar "starts") (EApp (EApp (EVar "arrayMake") (EBinOp "+" (EApp (EVar "length") (EVar "groups")) (ELit (LInt 1)))) (ELit (LInt 0)))) (DoLet false false (PVar "at") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "group") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "g")) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "row")) (EApp (EApp (EVar "each") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EUnOp "!" (EVar "at"))) (EVar "x")) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "at")) (EBinOp "+" (EUnOp "!" (EVar "at")) (ELit (LInt 1)))))))) (EVar "row")))) (EVar "g"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "group")) (EBinOp "+" (EUnOp "!" (EVar "group")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EUnOp "!" (EVar "group"))) (EBinOp "/" (EUnOp "!" (EVar "at")) (EVar "width"))) (EVar "starts")))))) (EVar "groups"))) (DoExpr (ETuple (EVar "rows") (EVar "starts")))))
(DTypeSig false "filed" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a")))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "filed" ((PVar "table") (PVar "key")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "table")) (arm (PCon "Some" (PVar "rows")) () (EApp (EVar "reverse") (EUnOp "!" (EVar "rows")))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "pack" (TyFun (TyCon "RefIndex") (TyCon "PackedIndex")))
(DFunDef false "pack" ((PVar "index")) (EBlock (DoLet false false (PVar "numbers") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "number") (ELam ((PVar "text")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "text")) (EVar "numbers")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "n") (EApp (EVar "H.size") (EVar "numbers"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "text")) (EVar "n")) (EVar "numbers"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "text") (EUnOp "!" (EVar "order"))))) (DoExpr (EVar "n"))))))) (DoLet false false (PVar "files") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "paths") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "file") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "files")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "n") (EApp (EVar "H.size") (EVar "files"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "n")) (EVar "files"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "paths")) (EBinOp "::" (EVar "path") (EUnOp "!" (EVar "paths"))))) (DoExpr (EVar "n"))))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "key")) (EApp (EVar "ignore") (EApp (EVar "number") (EVar "key"))))) (EApp (EVar "H.keys") (EFieldAccess (EVar "index") "defs")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "key")) (EApp (EVar "ignore") (EApp (EVar "number") (EVar "key"))))) (EApp (EVar "H.keys") (EFieldAccess (EVar "index") "refs")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "key")) (EApp (EVar "ignore") (EApp (EVar "number") (EVar "key"))))) (EApp (EVar "H.keys") (EFieldAccess (EVar "index") "imports")))) (DoLet false false (PVar "siteKeys") (EApp (EVar "reverse") (EUnOp "!" (EVar "order")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "path")) (EApp (EVar "ignore") (EApp (EVar "file") (EVar "path"))))) (EApp (EVar "H.keys") (EFieldAccess (EVar "index") "occ")))) (DoLet false false (PVar "tokenPaths") (EApp (EVar "reverse") (EUnOp "!" (EVar "paths")))) (DoLet false true (PVar "siteRow") (ELam ((PVar "kind")) (ELam ((PTuple (PVar "path") (PVar "loc"))) (EListLit (EBinOp "+" (EBinOp "*" (EApp (EVar "file") (EVar "path")) (ELit (LInt 4))) (EVar "kind")) (EApp (EVar "startOf") (EVar "loc")) (EApp (EVar "endOf") (EVar "loc")))))) (DoLet false false (PTuple (PVar "sites") (PVar "siteStart")) (EApp (EApp (EVar "packRows") (EVar "siteWidth")) (EApp (EApp (EVar "map") (ELam ((PVar "key")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EVar "siteRow") (EVar "siteDef"))) (EApp (EApp (EVar "filed") (EFieldAccess (EVar "index") "defs")) (EVar "key"))) (EApp (EApp (EVar "map") (EApp (EVar "siteRow") (EVar "siteUse"))) (EApp (EApp (EVar "filed") (EFieldAccess (EVar "index") "refs")) (EVar "key")))) (EApp (EApp (EVar "map") (EApp (EVar "siteRow") (EVar "siteImport"))) (EApp (EApp (EVar "filed") (EFieldAccess (EVar "index") "imports")) (EVar "key")))))) (EVar "siteKeys")))) (DoLet false true (PVar "tokenRow") (ELam ((PTuple (PVar "loc") (PVar "key"))) (EListLit (EApp (EVar "startOf") (EVar "loc")) (EApp (EVar "endOf") (EVar "loc")) (EApp (EVar "number") (EVar "key"))))) (DoLet false false (PTuple (PVar "tokens") (PVar "tokenStart")) (EApp (EApp (EVar "packRows") (EVar "tokenWidth")) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EApp (EApp (EVar "map") (EVar "tokenRow")) (EApp (EApp (EVar "filed") (EFieldAccess (EVar "index") "occ")) (EVar "path"))))) (EVar "tokenPaths")))) (DoLet false true (PVar "looseRow") (ELam ((PVar "u")) (EBlock (DoLet false false (PTuple (PVar "start") (PVar "end")) (EMatch (EFieldAccess (EVar "u") "luAt") (arm (PCon "Some" (PVar "loc")) () (ETuple (EApp (EVar "startOf") (EVar "loc")) (EApp (EVar "endOf") (EVar "loc")))) (arm (PCon "None") () (ETuple (EUnOp "-" (ELit (LInt 1))) (EUnOp "-" (ELit (LInt 1))))))) (DoExpr (EListLit (EApp (EVar "number") (EFieldAccess (EVar "u") "luKey")) (EApp (EVar "number") (EFieldAccess (EVar "u") "luName")) (EApp (EVar "file") (EFieldAccess (EVar "u") "luUri")) (EFieldAccess (EVar "u") "luFirst") (EFieldAccess (EVar "u") "luLast") (EVar "start") (EVar "end") (EIf (EFieldAccess (EVar "u") "luBinder") (ELit (LInt 1)) (ELit (LInt 0)))))))) (DoLet false false (PTuple (PVar "loose") PWild) (EApp (EApp (EVar "packRows") (EVar "looseWidth")) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EApp (EApp (EVar "map") (EVar "looseRow")) (EApp (EApp (EVar "filed") (EFieldAccess (EVar "index") "looseIn")) (EVar "path"))))) (EApp (EVar "H.keys") (EFieldAccess (EVar "index") "looseIn"))))) (DoExpr (ERecordCreate "PackedIndex" ((fa "pxTexts" (EApp (EVar "packTexts") (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))))) (fa "pxPaths" (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EUnOp "!" (EVar "paths"))))) (fa "pxFiles" (EVar "files")) (fa "pxSites" (EVar "sites")) (fa "pxSiteStart" (EVar "siteStart")) (fa "pxTokens" (EVar "tokens")) (fa "pxTokenStart" (EVar "tokenStart")) (fa "pxLoose" (EVar "loose")))))))
(DTypeSig false "ignore" (TyFun (TyVar "a") (TyCon "Unit")))
(DFunDef false "ignore" (PWild) (ELit LUnit))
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
(DTypeSig false "packRows" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (TyTuple (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "Array") (TyCon "Int"))))))
(DFunDef false "packRows" ((PVar "width") (PVar "groups")) (EBlock (DoLet false false (PVar "total") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PVar "g")) (EBinOp "+" (EVar "n") (EApp (EMethodRef "length") (EVar "g"))))) (ELit (LInt 0))) (EVar "groups"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EVar "total") (EVar "width"))) (ELit (LInt 0)))) (DoLet false false (PVar "starts") (EApp (EApp (EVar "arrayMake") (EBinOp "+" (EApp (EMethodRef "length") (EVar "groups")) (ELit (LInt 1)))) (ELit (LInt 0)))) (DoLet false false (PVar "at") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "group") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "g")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "row")) (EApp (EApp (EDictApp "each") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EUnOp "!" (EVar "at"))) (EVar "x")) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "at")) (EBinOp "+" (EUnOp "!" (EVar "at")) (ELit (LInt 1)))))))) (EVar "row")))) (EVar "g"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "group")) (EBinOp "+" (EUnOp "!" (EVar "group")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EUnOp "!" (EVar "group"))) (EBinOp "/" (EUnOp "!" (EVar "at")) (EVar "width"))) (EVar "starts")))))) (EVar "groups"))) (DoExpr (ETuple (EVar "rows") (EVar "starts")))))
(DTypeSig false "filed" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a")))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "filed" ((PVar "table") (PVar "key")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "table")) (arm (PCon "Some" (PVar "rows")) () (EApp (EVar "reverse") (EUnOp "!" (EVar "rows")))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "pack" (TyFun (TyCon "RefIndex") (TyCon "PackedIndex")))
(DFunDef false "pack" ((PVar "index")) (EBlock (DoLet false false (PVar "numbers") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "number") (ELam ((PVar "text")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "text")) (EVar "numbers")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "n") (EApp (EVar "H.size") (EVar "numbers"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "text")) (EVar "n")) (EVar "numbers"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "text") (EUnOp "!" (EVar "order"))))) (DoExpr (EVar "n"))))))) (DoLet false false (PVar "files") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "paths") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "file") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "files")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "n") (EApp (EVar "H.size") (EVar "files"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "n")) (EVar "files"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "paths")) (EBinOp "::" (EVar "path") (EUnOp "!" (EVar "paths"))))) (DoExpr (EVar "n"))))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "key")) (EApp (EVar "ignore") (EApp (EVar "number") (EVar "key"))))) (EApp (EVar "H.keys") (EFieldAccess (EMethodRef "index") "defs")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "key")) (EApp (EVar "ignore") (EApp (EVar "number") (EVar "key"))))) (EApp (EVar "H.keys") (EFieldAccess (EMethodRef "index") "refs")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "key")) (EApp (EVar "ignore") (EApp (EVar "number") (EVar "key"))))) (EApp (EVar "H.keys") (EFieldAccess (EMethodRef "index") "imports")))) (DoLet false false (PVar "siteKeys") (EApp (EVar "reverse") (EUnOp "!" (EVar "order")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "path")) (EApp (EVar "ignore") (EApp (EVar "file") (EVar "path"))))) (EApp (EVar "H.keys") (EFieldAccess (EMethodRef "index") "occ")))) (DoLet false false (PVar "tokenPaths") (EApp (EVar "reverse") (EUnOp "!" (EVar "paths")))) (DoLet false true (PVar "siteRow") (ELam ((PVar "kind")) (ELam ((PTuple (PVar "path") (PVar "loc"))) (EListLit (EBinOp "+" (EBinOp "*" (EApp (EVar "file") (EVar "path")) (ELit (LInt 4))) (EVar "kind")) (EApp (EVar "startOf") (EVar "loc")) (EApp (EVar "endOf") (EVar "loc")))))) (DoLet false false (PTuple (PVar "sites") (PVar "siteStart")) (EApp (EApp (EVar "packRows") (EVar "siteWidth")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "key")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EVar "siteRow") (EVar "siteDef"))) (EApp (EApp (EVar "filed") (EFieldAccess (EMethodRef "index") "defs")) (EVar "key"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "siteRow") (EVar "siteUse"))) (EApp (EApp (EVar "filed") (EFieldAccess (EMethodRef "index") "refs")) (EVar "key")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "siteRow") (EVar "siteImport"))) (EApp (EApp (EVar "filed") (EFieldAccess (EMethodRef "index") "imports")) (EVar "key")))))) (EVar "siteKeys")))) (DoLet false true (PVar "tokenRow") (ELam ((PTuple (PVar "loc") (PVar "key"))) (EListLit (EApp (EVar "startOf") (EVar "loc")) (EApp (EVar "endOf") (EVar "loc")) (EApp (EVar "number") (EVar "key"))))) (DoLet false false (PTuple (PVar "tokens") (PVar "tokenStart")) (EApp (EApp (EVar "packRows") (EVar "tokenWidth")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EApp (EApp (EMethodRef "map") (EVar "tokenRow")) (EApp (EApp (EVar "filed") (EFieldAccess (EMethodRef "index") "occ")) (EVar "path"))))) (EVar "tokenPaths")))) (DoLet false true (PVar "looseRow") (ELam ((PVar "u")) (EBlock (DoLet false false (PTuple (PVar "start") (PVar "end")) (EMatch (EFieldAccess (EVar "u") "luAt") (arm (PCon "Some" (PVar "loc")) () (ETuple (EApp (EVar "startOf") (EVar "loc")) (EApp (EVar "endOf") (EVar "loc")))) (arm (PCon "None") () (ETuple (EUnOp "-" (ELit (LInt 1))) (EUnOp "-" (ELit (LInt 1))))))) (DoExpr (EListLit (EApp (EVar "number") (EFieldAccess (EVar "u") "luKey")) (EApp (EVar "number") (EFieldAccess (EVar "u") "luName")) (EApp (EVar "file") (EFieldAccess (EVar "u") "luUri")) (EFieldAccess (EVar "u") "luFirst") (EFieldAccess (EVar "u") "luLast") (EVar "start") (EVar "end") (EIf (EFieldAccess (EVar "u") "luBinder") (ELit (LInt 1)) (ELit (LInt 0)))))))) (DoLet false false (PTuple (PVar "loose") PWild) (EApp (EApp (EVar "packRows") (EVar "looseWidth")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EApp (EApp (EMethodRef "map") (EVar "looseRow")) (EApp (EApp (EVar "filed") (EFieldAccess (EMethodRef "index") "looseIn")) (EVar "path"))))) (EApp (EVar "H.keys") (EFieldAccess (EMethodRef "index") "looseIn"))))) (DoExpr (ERecordCreate "PackedIndex" ((fa "pxTexts" (EApp (EVar "packTexts") (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))))) (fa "pxPaths" (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EUnOp "!" (EVar "paths"))))) (fa "pxFiles" (EVar "files")) (fa "pxSites" (EVar "sites")) (fa "pxSiteStart" (EVar "siteStart")) (fa "pxTokens" (EVar "tokens")) (fa "pxTokenStart" (EVar "tokenStart")) (fa "pxLoose" (EVar "loose")))))))
(DTypeSig false "ignore" (TyFun (TyVar "a") (TyCon "Unit")))
(DFunDef false "ignore" (PWild) (ELit LUnit))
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
