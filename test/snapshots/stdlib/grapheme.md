# META
source_lines=397
stages=DESUGAR,MARK
# SOURCE
{- | Unicode extended grapheme clusters.

   A grapheme is a user-perceived character, which can contain several
   Unicode codepoints. Segmentation follows Unicode 17.0.0 UAX #29.

   `boundaries` returns codepoint offsets, including the start and end of
   the string. `split` returns all clusters as a list. `toSeq`
   produces clusters on demand and retains the original string.
   Traversing the whole string takes O(n) time in its number of codepoints.
   `length` handles
   ASCII directly and otherwise decodes the input into an array of
   codepoints. `fold`, `boundaries`, and `split` each decode the input into
   an array. `length` allocates no list of clusters, while `fold` constructs
   one string per cluster.

   `width` measures the terminal columns a string takes, and `padLeft` and
   `padRight` pad to a number of columns rather than codepoints. -}

import grapheme_data.{eastAsianWide, properties}
import array as A
import seq as Seq
import string.{repeat, toChars}

-- ASCII has only three control classes and needs no Unicode table lookup.
propertyOf : Int -> Int
propertyOf code =
  if code >= 128 then
    properties code
  else if code == 13 then
    1
  else if code == 10 then
    2
  else if code < 32 || code == 127 then
    3
  else
    0

-- State after a codepoint: its grapheme property, the parity of the
-- consecutive regional-indicator run, the emoji prefix state, and the
-- Indic conjunct prefix state.
data SegmentState = SegmentState Int Int Int Int

isControl : Int -> Bool
isControl property = property == 1 || property == 2 || property == 3

hangulJoins : Int -> Int -> Bool
hangulJoins left right =
  left == 8 && (right == 8 || right == 9 || right == 11 || right == 12)
    || (left == 9 || left == 11) && (right == 9 || right == 10)
    || (left == 10 || left == 12) && right == 10

-- State 1 is an extended pictograph followed by zero or more Extend
-- characters. State 2 is that sequence followed by ZWJ.
nextEmoji : Int -> Int -> Bool -> Int
nextEmoji previous property pictographic =
  if pictographic then
    1
  else if property == 4 && previous == 1 then
    1
  else if property == 13 && previous == 1 then
    2
  else
    0

-- State 1 has seen a consonant and state 2 has also seen a linker.
nextConjunct : Int -> Int -> Int
nextConjunct previous property =
  if property == 1 then
    1
  else if property == 2 then
    previous
  else if property == 3 && previous /= 0 then
    2
  else
    0

breakBefore : SegmentState -> Int -> Bool -> Int -> Bool
breakBefore (SegmentState left regional emoji conjunct) right pictographic incb =
  if left == 1 && right == 2 then
    False
  else if isControl left || isControl right then
    True
  else if hangulJoins left right then
    False
  else if right == 4 || right == 13 || right == 7 || left == 6 then
    False
  else if conjunct == 2 && incb == 1 then
    False
  else if emoji == 2 && pictographic then
    False
  else
    not (left == 5 && right == 5 && regional == 1)

advance : SegmentState -> Int -> Bool -> Int -> SegmentState
advance (SegmentState left regional emoji conjunct) property pictographic incb =
  let nextRegional =
    if property /= 5 then 0 else if left == 5 then 1 - regional else 1
  SegmentState
    property
    nextRegional
    (nextEmoji emoji property pictographic)
    (nextConjunct conjunct incb)

-- Calls f once at the start of every grapheme, in increasing offset order.
foldStarts : (Int -> a -> <e> a) -> a -> Array Char -> <e> a
foldStarts f initial chars =
  let size = arrayLength chars
  if size == 0 then
    initial
  else
    let cp = charCode chars[0]
    let props = propertyOf cp
    let initialState =
      advance
        (SegmentState 0 0 0 0)
        (props % 16)
        (props / 16 % 2 == 1)
        (props / 32 % 4)
    foldStartsFrom f chars size 1 initialState (f 0 initial)

foldStartsFrom : (Int -> a -> <e> a) ->
  Array Char ->
  Int ->
  Int ->
  SegmentState ->
  a ->
  <e> a
foldStartsFrom f chars size i0 state0 acc0 = snd (walk i0 size state0 acc0)
  where
    walk lo hi state acc =
      if hi - lo <= 16 then
        leaf lo hi state acc
      else
        let middle = lo + (hi - lo) / 2
        let (nextState, nextAcc) = walk lo middle state acc
        walk middle hi nextState nextAcc

    leaf i end state acc =
      if i >= end then
        (state, acc)
      else
        let cp = charCode chars[i]
        let props = propertyOf cp
        let property = props % 16
        let pictographic = props / 16 % 2 == 1
        let incb = props / 32 % 4
        let next = advance state property pictographic incb
        let updated =
          if breakBefore state property pictographic incb then f i acc else acc
        leaf (i + 1) end next updated

{- | The number of extended grapheme clusters in a string.

   > length "á🇺🇸"
   2 -}
export
length : String -> Int
-- Clusters, not codepoints: `string.length` counts codepoints, and
-- `rule-stdlib-reimpl` matches the signature alone.
-- lint-disable-next-line rule-stdlib-reimpl
length text =
  let size = stringLength text
  if stringByteLength text == size then
    size - stringCountOccurrences "\r\n" text
  else
    foldStarts (_ n => n + 1) 0 (toChars text)

{- | The number of terminal columns a string takes.

   Each grapheme cluster takes the columns of its first character: two when
   that character's East Asian Width is Wide or Fullwidth, none for a control
   character or a cluster that starts with a combining mark, and one
   otherwise. A cluster holding the emoji variation selector U+FE0F, or a
   pair of regional indicators (a flag), takes two. Ambiguous characters
   take one, and so does the soft hyphen U+00AD, which a terminal draws as
   a hyphen. A tab is a control character, so expand tabs first where
   they matter.

   > width "abc"
   3
   > width "日本"
   4
   > width "e\u{0301}"
   1
   > width "co\u{AD}op"
   5
   > width "🇺🇸 ❤\u{FE0F}"
   5 -}
export
width : String -> Int
width text =
  if stringByteLength text == stringLength text then
    asciiWidth (toChars text) 0 0
  else
    fold (n part => n + clusterWidth part) 0 text

-- The columns of an ASCII string: one for each character that is not a control.
asciiWidth : Array Char -> Int -> Int -> Int
asciiWidth chars i n
  | i >= arrayLength chars = n
  | otherwise =
    let code = charCode chars[i]
    asciiWidth chars (i + 1) (if code < 32 || code == 127 then n else n + 1)

-- The columns of one grapheme cluster.
clusterWidth : String -> Int
clusterWidth part =
  let chars = toChars part
  let first = charCode chars[0]
  let property = propertyOf first % 16
  if first == 0xAD then
    1
  else if isControl property then
    0
  else if isSome (stringIndexOf "\u{FE0F}" part) || eastAsianWide first then
    2
  else if property == 5 then
    min 2 (arrayLength chars)
  else if property == 4 || property == 13 then
    0
  else
    1

{- | The string padded on the left with `c` until it takes `n` columns.

   The padding character counts at its own width, and no copy is added that
   would pass `n`. Unchanged when it already takes at least `n` columns.

   > padLeft 6 '.' "日本"
   "..日本" -}
export
padLeft : Int -> Char -> String -> String
-- Counts columns where `string.padLeft` counts codepoints; the shared name
-- is how a reader of either finds the other.
-- lint-disable-next-line rule-stdlib-reimpl
padLeft n c text = padding n c text ++ text

{- | The string padded on the right with `c` until it takes `n` columns.

   The padding character counts at its own width, and no copy is added that
   would pass `n`. Unchanged when it already takes at least `n` columns.

   > padRight 6 '.' "日本"
   "日本.." -}
export
padRight : Int -> Char -> String -> String
-- Counts columns where `string.padRight` counts codepoints; the shared name
-- is how a reader of either finds the other.
-- lint-disable-next-line rule-stdlib-reimpl
padRight n c text = text ++ padding n c text

-- The copies of `c` that bring `text` closest to `n` columns without passing it.
padding : Int -> Char -> String -> String
padding n c text =
  let piece = charToStr c
  let each = width piece
  let used = width text
  if each <= 0 || n <= used then "" else repeat ((n - used) / each) piece

-- List.reverse uses linear evaluator call depth. Building the result from
-- an array in bounded ranges keeps the same order without that stack limit.
reverseStackSafe : List a -> List a
-- lint-disable-next-line rule-stdlib-reimpl
reverseStackSafe input = walk 0 (arrayLength values) []
  where
    values = arrayFromList input
    walk lo hi acc =
      if hi - lo <= 16 then
        leaf lo hi acc
      else
        let middle = lo + (hi - lo) / 2
        walk middle hi (walk lo middle acc)
    leaf i end acc =
      if i >= end then acc else leaf (i + 1) end (values[i] :: acc)

{- | Codepoint offsets at every grapheme boundary, including both endpoints.

   The empty string has one boundary, at offset zero.

   > boundaries "áb"
   [0, 2, 3] -}
export
boundaries : String -> List Int
boundaries text =
  reverseStackSafe (stringLength text :: foldStarts (::) [] (toChars text))

cluster : Array Char -> Int -> Int -> String
cluster chars start end = stringFromChars (A.sliceClamped start end chars)

{- | Folds over extended grapheme clusters in order.

   > fold (acc part => acc ++ "[" ++ part ++ "]") "" "áb"
   "[á][b]" -}
export
fold : (a -> String -> <e> a) -> a -> String -> <e> a
fold step initial text =
  let chars = toChars text
  let size = arrayLength chars
  let (start, acc) =
    foldStarts
      (offset (start, acc) =>
        if offset == 0 then
          (0, acc)
        else
          (offset, step acc (cluster chars start offset)))
      (0, initial)
      chars
  if size == 0 then acc else step acc (cluster chars start size)

{- | The extended grapheme clusters of a string, in order.

   > split "áb"
   ["á", "b"] -}
export
split : String -> List String
split text = reverseStackSafe (fold (acc part => part :: acc) [] text)

-- Each scan range is bounded in byte offsets. A decoded codepoint may cross a
-- range endpoint, so the following range resumes at the returned offset.
nextBreak : String -> Int -> Int
nextBreak text start =
  let size = stringByteLength text
  let packed = stringCodepointAtByte text start
  let props = propertyOf (packed / 8)
  let initial =
    advance
      (SegmentState 0 0 0 0)
      (props % 16)
      (props / 16 % 2 == 1)
      (props / 32 % 4)
  scanWindows text (start + packed % 8) size initial 16

scanWindows : String -> Int -> Int -> SegmentState -> Int -> Int
scanWindows text offset size state window = go offset state window
  where
    go current currentState currentWindow =
      if current >= size then
        size
      else
        let remaining = size - current
        let width = min currentWindow remaining
        let (next, nextState, found) =
          scanCluster text current (current + width) currentState
        if found then
          next
        else
          go next nextState (if currentWindow >= remaining - currentWindow then
            remaining
          else
            currentWindow * 2)

scanCluster : String -> Int -> Int -> SegmentState -> (Int, SegmentState, Bool)
scanCluster text start end initial = walk start end initial
  where
    walk lo hi state =
      if hi - lo <= 16 then
        leaf lo hi state
      else
        let middle = lo + (hi - lo) / 2
        let (offset, next, found) = walk lo middle state
        if found then (offset, next, found) else walk offset hi next

    leaf offset end state =
      if offset >= end then
        (offset, state, False)
      else
        let packed = stringCodepointAtByte text offset
        let props = propertyOf (packed / 8)
        let property = props % 16
        let pictographic = props / 16 % 2 == 1
        let incb = props / 32 % 4
        if breakBefore state property pictographic incb then
          (offset, state, True)
        else
          leaf
            (offset + packed % 8)
            end
            (advance state property pictographic incb)

{- | Produces the extended grapheme clusters of a string on demand.

   Each step examines only the next cluster and the first codepoint following
   it. The sequence retains the source string and recomputes a step when it is
   requested again.

   > Seq.toList (toSeq "áb")
   ["á", "b"] -}
export
toSeq : String -> Seq.Seq String
toSeq text = Seq.unfold step 0
  where
    step start =
      if start >= stringByteLength text then
        None
      else
        let end = nextBreak text start
        Some (stringSliceBytes start end text, end)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("grapheme_data") ((mem "eastAsianWide" false) (mem "properties" false))))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("seq") "Seq"))
(DUse false (UseGroup ("string") ((mem "repeat" false) (mem "toChars" false))))
(DTypeSig false "propertyOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "propertyOf" ((PVar "code")) (EIf (EBinOp ">=" (EVar "code") (ELit (LInt 128))) (EApp (EVar "properties") (EVar "code")) (EIf (EBinOp "==" (EVar "code") (ELit (LInt 13))) (ELit (LInt 1)) (EIf (EBinOp "==" (EVar "code") (ELit (LInt 10))) (ELit (LInt 2)) (EIf (EBinOp "||" (EBinOp "<" (EVar "code") (ELit (LInt 32))) (EBinOp "==" (EVar "code") (ELit (LInt 127)))) (ELit (LInt 3)) (ELit (LInt 0)))))))
(DData Private "SegmentState" () ((variant "SegmentState" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))) ())
(DTypeSig false "isControl" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isControl" ((PVar "property")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "property") (ELit (LInt 1))) (EBinOp "==" (EVar "property") (ELit (LInt 2)))) (EBinOp "==" (EVar "property") (ELit (LInt 3)))))
(DTypeSig false "hangulJoins" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "hangulJoins" ((PVar "left") (PVar "right")) (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "left") (ELit (LInt 8))) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "right") (ELit (LInt 8))) (EBinOp "==" (EVar "right") (ELit (LInt 9)))) (EBinOp "==" (EVar "right") (ELit (LInt 11)))) (EBinOp "==" (EVar "right") (ELit (LInt 12))))) (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "left") (ELit (LInt 9))) (EBinOp "==" (EVar "left") (ELit (LInt 11)))) (EBinOp "||" (EBinOp "==" (EVar "right") (ELit (LInt 9))) (EBinOp "==" (EVar "right") (ELit (LInt 10)))))) (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "left") (ELit (LInt 10))) (EBinOp "==" (EVar "left") (ELit (LInt 12)))) (EBinOp "==" (EVar "right") (ELit (LInt 10))))))
(DTypeSig false "nextEmoji" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Int")))))
(DFunDef false "nextEmoji" ((PVar "previous") (PVar "property") (PVar "pictographic")) (EIf (EVar "pictographic") (ELit (LInt 1)) (EIf (EBinOp "&&" (EBinOp "==" (EVar "property") (ELit (LInt 4))) (EBinOp "==" (EVar "previous") (ELit (LInt 1)))) (ELit (LInt 1)) (EIf (EBinOp "&&" (EBinOp "==" (EVar "property") (ELit (LInt 13))) (EBinOp "==" (EVar "previous") (ELit (LInt 1)))) (ELit (LInt 2)) (ELit (LInt 0))))))
(DTypeSig false "nextConjunct" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "nextConjunct" ((PVar "previous") (PVar "property")) (EIf (EBinOp "==" (EVar "property") (ELit (LInt 1))) (ELit (LInt 1)) (EIf (EBinOp "==" (EVar "property") (ELit (LInt 2))) (EVar "previous") (EIf (EBinOp "&&" (EBinOp "==" (EVar "property") (ELit (LInt 3))) (EBinOp "/=" (EVar "previous") (ELit (LInt 0)))) (ELit (LInt 2)) (ELit (LInt 0))))))
(DTypeSig false "breakBefore" (TyFun (TyCon "SegmentState") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "breakBefore" ((PCon "SegmentState" (PVar "left") (PVar "regional") (PVar "emoji") (PVar "conjunct")) (PVar "right") (PVar "pictographic") (PVar "incb")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "left") (ELit (LInt 1))) (EBinOp "==" (EVar "right") (ELit (LInt 2)))) (EVar "False") (EIf (EBinOp "||" (EApp (EVar "isControl") (EVar "left")) (EApp (EVar "isControl") (EVar "right"))) (EVar "True") (EIf (EApp (EApp (EVar "hangulJoins") (EVar "left")) (EVar "right")) (EVar "False") (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "right") (ELit (LInt 4))) (EBinOp "==" (EVar "right") (ELit (LInt 13)))) (EBinOp "==" (EVar "right") (ELit (LInt 7)))) (EBinOp "==" (EVar "left") (ELit (LInt 6)))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EVar "conjunct") (ELit (LInt 2))) (EBinOp "==" (EVar "incb") (ELit (LInt 1)))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EVar "emoji") (ELit (LInt 2))) (EVar "pictographic")) (EVar "False") (EApp (EVar "not") (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "left") (ELit (LInt 5))) (EBinOp "==" (EVar "right") (ELit (LInt 5)))) (EBinOp "==" (EVar "regional") (ELit (LInt 1))))))))))))
(DTypeSig false "advance" (TyFun (TyCon "SegmentState") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyCon "SegmentState"))))))
(DFunDef false "advance" ((PCon "SegmentState" (PVar "left") (PVar "regional") (PVar "emoji") (PVar "conjunct")) (PVar "property") (PVar "pictographic") (PVar "incb")) (EBlock (DoLet false false (PVar "nextRegional") (EIf (EBinOp "/=" (EVar "property") (ELit (LInt 5))) (ELit (LInt 0)) (EIf (EBinOp "==" (EVar "left") (ELit (LInt 5))) (EBinOp "-" (ELit (LInt 1)) (EVar "regional")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "SegmentState") (EVar "property")) (EVar "nextRegional")) (EApp (EApp (EApp (EVar "nextEmoji") (EVar "emoji")) (EVar "property")) (EVar "pictographic"))) (EApp (EApp (EVar "nextConjunct") (EVar "conjunct")) (EVar "incb"))))))
(DTypeSig false "foldStarts" (TyFun (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a")))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyEffect () (Some "e") (TyVar "a"))))))
(DFunDef false "foldStarts" ((PVar "f") (PVar "initial") (PVar "chars")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "arrayLength") (EVar "chars"))) (DoExpr (EIf (EBinOp "==" (EVar "size") (ELit (LInt 0))) (EVar "initial") (EBlock (DoLet false false (PVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "$core.index") (EVar "chars")) (ELit (LInt 0))))) (DoLet false false (PVar "props") (EApp (EVar "propertyOf") (EVar "cp"))) (DoLet false false (PVar "initialState") (EApp (EApp (EApp (EApp (EVar "advance") (EApp (EApp (EApp (EApp (EVar "SegmentState") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EBinOp "%" (EVar "props") (ELit (LInt 16)))) (EBinOp "==" (EBinOp "%" (EBinOp "/" (EVar "props") (ELit (LInt 16))) (ELit (LInt 2))) (ELit (LInt 1)))) (EBinOp "%" (EBinOp "/" (EVar "props") (ELit (LInt 32))) (ELit (LInt 4))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "foldStartsFrom") (EVar "f")) (EVar "chars")) (EVar "size")) (ELit (LInt 1))) (EVar "initialState")) (EApp (EApp (EVar "f") (ELit (LInt 0))) (EVar "initial")))))))))
(DTypeSig false "foldStartsFrom" (TyFun (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a")))) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "SegmentState") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a")))))))))
(DFunDef false "foldStartsFrom" ((PVar "f") (PVar "chars") (PVar "size") (PVar "i0") (PVar "state0") (PVar "acc0")) (ELetGroup ((lgb "walk" (clause ((PVar "lo") (PVar "hi") (PVar "state") (PVar "acc")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 16))) (EApp (EApp (EApp (EApp (EVar "leaf") (EVar "lo")) (EVar "hi")) (EVar "state")) (EVar "acc")) (EBlock (DoLet false false (PVar "middle") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoLet false false (PTuple (PVar "nextState") (PVar "nextAcc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "lo")) (EVar "middle")) (EVar "state")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "middle")) (EVar "hi")) (EVar "nextState")) (EVar "nextAcc"))))))) (lgb "leaf" (clause ((PVar "i") (PVar "end") (PVar "state") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "end")) (ETuple (EVar "state") (EVar "acc")) (EBlock (DoLet false false (PVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "$core.index") (EVar "chars")) (EVar "i")))) (DoLet false false (PVar "props") (EApp (EVar "propertyOf") (EVar "cp"))) (DoLet false false (PVar "property") (EBinOp "%" (EVar "props") (ELit (LInt 16)))) (DoLet false false (PVar "pictographic") (EBinOp "==" (EBinOp "%" (EBinOp "/" (EVar "props") (ELit (LInt 16))) (ELit (LInt 2))) (ELit (LInt 1)))) (DoLet false false (PVar "incb") (EBinOp "%" (EBinOp "/" (EVar "props") (ELit (LInt 32))) (ELit (LInt 4)))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EVar "advance") (EVar "state")) (EVar "property")) (EVar "pictographic")) (EVar "incb"))) (DoLet false false (PVar "updated") (EIf (EApp (EApp (EApp (EApp (EVar "breakBefore") (EVar "state")) (EVar "property")) (EVar "pictographic")) (EVar "incb")) (EApp (EApp (EVar "f") (EVar "i")) (EVar "acc")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "leaf") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "end")) (EVar "next")) (EVar "updated")))))))) (EApp (EVar "snd") (EApp (EApp (EApp (EApp (EVar "walk") (EVar "i0")) (EVar "size")) (EVar "state0")) (EVar "acc0")))))
(DTypeSig true "length" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "length" ((PVar "text")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "stringLength") (EVar "text"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringByteLength") (EVar "text")) (EVar "size")) (EBinOp "-" (EVar "size") (EApp (EApp (EVar "stringCountOccurrences") (ELit (LString "\r\n"))) (EVar "text"))) (EApp (EApp (EApp (EVar "foldStarts") (ELam (PWild (PVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (ELit (LInt 0))) (EApp (EVar "toChars") (EVar "text")))))))
(DTypeSig true "width" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "width" ((PVar "text")) (EIf (EBinOp "==" (EApp (EVar "stringByteLength") (EVar "text")) (EApp (EVar "stringLength") (EVar "text"))) (EApp (EApp (EApp (EVar "asciiWidth") (EApp (EVar "toChars") (EVar "text"))) (ELit (LInt 0))) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PVar "part")) (EBinOp "+" (EVar "n") (EApp (EVar "clusterWidth") (EVar "part"))))) (ELit (LInt 0))) (EVar "text"))))
(DTypeSig false "asciiWidth" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "asciiWidth" ((PVar "chars") (PVar "i") (PVar "n")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EVar "n") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "code") (EApp (EVar "charCode") (EApp (EApp (EVar "$core.index") (EVar "chars")) (EVar "i")))) (DoExpr (EApp (EApp (EApp (EVar "asciiWidth") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "||" (EBinOp "<" (EVar "code") (ELit (LInt 32))) (EBinOp "==" (EVar "code") (ELit (LInt 127)))) (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "clusterWidth" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "clusterWidth" ((PVar "part")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "toChars") (EVar "part"))) (DoLet false false (PVar "first") (EApp (EVar "charCode") (EApp (EApp (EVar "$core.index") (EVar "chars")) (ELit (LInt 0))))) (DoLet false false (PVar "property") (EBinOp "%" (EApp (EVar "propertyOf") (EVar "first")) (ELit (LInt 16)))) (DoExpr (EIf (EBinOp "==" (EVar "first") (ELit (LInt 173))) (ELit (LInt 1)) (EIf (EApp (EVar "isControl") (EVar "property")) (ELit (LInt 0)) (EIf (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "️"))) (EVar "part"))) (EApp (EVar "eastAsianWide") (EVar "first"))) (ELit (LInt 2)) (EIf (EBinOp "==" (EVar "property") (ELit (LInt 5))) (EApp (EApp (EVar "min") (ELit (LInt 2))) (EApp (EVar "arrayLength") (EVar "chars"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "property") (ELit (LInt 4))) (EBinOp "==" (EVar "property") (ELit (LInt 13)))) (ELit (LInt 0)) (ELit (LInt 1))))))))))
(DTypeSig true "padLeft" (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "padLeft" ((PVar "n") (PVar "c") (PVar "text")) (EBinOp "++" (EApp (EApp (EApp (EVar "padding") (EVar "n")) (EVar "c")) (EVar "text")) (EVar "text")))
(DTypeSig true "padRight" (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "padRight" ((PVar "n") (PVar "c") (PVar "text")) (EBinOp "++" (EVar "text") (EApp (EApp (EApp (EVar "padding") (EVar "n")) (EVar "c")) (EVar "text"))))
(DTypeSig false "padding" (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "padding" ((PVar "n") (PVar "c") (PVar "text")) (EBlock (DoLet false false (PVar "piece") (EApp (EVar "charToStr") (EVar "c"))) (DoLet false false (PVar "each") (EApp (EVar "width") (EVar "piece"))) (DoLet false false (PVar "used") (EApp (EVar "width") (EVar "text"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<=" (EVar "each") (ELit (LInt 0))) (EBinOp "<=" (EVar "n") (EVar "used"))) (ELit (LString "")) (EApp (EApp (EVar "repeat") (EBinOp "/" (EBinOp "-" (EVar "n") (EVar "used")) (EVar "each"))) (EVar "piece"))))))
(DTypeSig false "reverseStackSafe" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "reverseStackSafe" ((PVar "input")) (ELetGroup ((lgb "values" (clause () (EApp (EVar "arrayFromList") (EVar "input")))) (lgb "walk" (clause ((PVar "lo") (PVar "hi") (PVar "acc")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 16))) (EApp (EApp (EApp (EVar "leaf") (EVar "lo")) (EVar "hi")) (EVar "acc")) (EBlock (DoLet false false (PVar "middle") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "middle")) (EVar "hi")) (EApp (EApp (EApp (EVar "walk") (EVar "lo")) (EVar "middle")) (EVar "acc")))))))) (lgb "leaf" (clause ((PVar "i") (PVar "end") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "end")) (EVar "acc") (EApp (EApp (EApp (EVar "leaf") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "end")) (EBinOp "::" (EApp (EApp (EVar "$core.index") (EVar "values")) (EVar "i")) (EVar "acc"))))))) (EApp (EApp (EApp (EVar "walk") (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "values"))) (EListLit))))
(DTypeSig true "boundaries" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "boundaries" ((PVar "text")) (EApp (EVar "reverseStackSafe") (EBinOp "::" (EApp (EVar "stringLength") (EVar "text")) (EApp (EApp (EApp (EVar "foldStarts") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (EApp (EVar "toChars") (EVar "text"))))))
(DTypeSig false "cluster" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "cluster" ((PVar "chars") (PVar "start") (PVar "end")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "A.sliceClamped") (EVar "start")) (EVar "end")) (EVar "chars"))))
(DTypeSig true "fold" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "String") (TyEffect () (Some "e") (TyVar "a")))) (TyFun (TyVar "a") (TyFun (TyCon "String") (TyEffect () (Some "e") (TyVar "a"))))))
(DFunDef false "fold" ((PVar "step") (PVar "initial") (PVar "text")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "toChars") (EVar "text"))) (DoLet false false (PVar "size") (EApp (EVar "arrayLength") (EVar "chars"))) (DoLet false false (PTuple (PVar "start") (PVar "acc")) (EApp (EApp (EApp (EVar "foldStarts") (ELam ((PVar "offset") (PTuple (PVar "start") (PVar "acc"))) (EIf (EBinOp "==" (EVar "offset") (ELit (LInt 0))) (ETuple (ELit (LInt 0)) (EVar "acc")) (ETuple (EVar "offset") (EApp (EApp (EVar "step") (EVar "acc")) (EApp (EApp (EApp (EVar "cluster") (EVar "chars")) (EVar "start")) (EVar "offset"))))))) (ETuple (ELit (LInt 0)) (EVar "initial"))) (EVar "chars"))) (DoExpr (EIf (EBinOp "==" (EVar "size") (ELit (LInt 0))) (EVar "acc") (EApp (EApp (EVar "step") (EVar "acc")) (EApp (EApp (EApp (EVar "cluster") (EVar "chars")) (EVar "start")) (EVar "size")))))))
(DTypeSig true "split" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "split" ((PVar "text")) (EApp (EVar "reverseStackSafe") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "part")) (EBinOp "::" (EVar "part") (EVar "acc")))) (EListLit)) (EVar "text"))))
(DTypeSig false "nextBreak" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "nextBreak" ((PVar "text") (PVar "start")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "stringByteLength") (EVar "text"))) (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "text")) (EVar "start"))) (DoLet false false (PVar "props") (EApp (EVar "propertyOf") (EBinOp "/" (EVar "packed") (ELit (LInt 8))))) (DoLet false false (PVar "initial") (EApp (EApp (EApp (EApp (EVar "advance") (EApp (EApp (EApp (EApp (EVar "SegmentState") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EBinOp "%" (EVar "props") (ELit (LInt 16)))) (EBinOp "==" (EBinOp "%" (EBinOp "/" (EVar "props") (ELit (LInt 16))) (ELit (LInt 2))) (ELit (LInt 1)))) (EBinOp "%" (EBinOp "/" (EVar "props") (ELit (LInt 32))) (ELit (LInt 4))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "scanWindows") (EVar "text")) (EBinOp "+" (EVar "start") (EBinOp "%" (EVar "packed") (ELit (LInt 8))))) (EVar "size")) (EVar "initial")) (ELit (LInt 16))))))
(DTypeSig false "scanWindows" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "SegmentState") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "scanWindows" ((PVar "text") (PVar "offset") (PVar "size") (PVar "state") (PVar "window")) (ELetGroup ((lgb "go" (clause ((PVar "current") (PVar "currentState") (PVar "currentWindow")) (EIf (EBinOp ">=" (EVar "current") (EVar "size")) (EVar "size") (EBlock (DoLet false false (PVar "remaining") (EBinOp "-" (EVar "size") (EVar "current"))) (DoLet false false (PVar "width") (EApp (EApp (EVar "min") (EVar "currentWindow")) (EVar "remaining"))) (DoLet false false (PTuple (PVar "next") (PVar "nextState") (PVar "found")) (EApp (EApp (EApp (EApp (EVar "scanCluster") (EVar "text")) (EVar "current")) (EBinOp "+" (EVar "current") (EVar "width"))) (EVar "currentState"))) (DoExpr (EIf (EVar "found") (EVar "next") (EApp (EApp (EApp (EVar "go") (EVar "next")) (EVar "nextState")) (EIf (EBinOp ">=" (EVar "currentWindow") (EBinOp "-" (EVar "remaining") (EVar "currentWindow"))) (EVar "remaining") (EBinOp "*" (EVar "currentWindow") (ELit (LInt 2)))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "offset")) (EVar "state")) (EVar "window"))))
(DTypeSig false "scanCluster" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "SegmentState") (TyTuple (TyCon "Int") (TyCon "SegmentState") (TyCon "Bool")))))))
(DFunDef false "scanCluster" ((PVar "text") (PVar "start") (PVar "end") (PVar "initial")) (ELetGroup ((lgb "walk" (clause ((PVar "lo") (PVar "hi") (PVar "state")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 16))) (EApp (EApp (EApp (EVar "leaf") (EVar "lo")) (EVar "hi")) (EVar "state")) (EBlock (DoLet false false (PVar "middle") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoLet false false (PTuple (PVar "offset") (PVar "next") (PVar "found")) (EApp (EApp (EApp (EVar "walk") (EVar "lo")) (EVar "middle")) (EVar "state"))) (DoExpr (EIf (EVar "found") (ETuple (EVar "offset") (EVar "next") (EVar "found")) (EApp (EApp (EApp (EVar "walk") (EVar "offset")) (EVar "hi")) (EVar "next")))))))) (lgb "leaf" (clause ((PVar "offset") (PVar "end") (PVar "state")) (EIf (EBinOp ">=" (EVar "offset") (EVar "end")) (ETuple (EVar "offset") (EVar "state") (EVar "False")) (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "text")) (EVar "offset"))) (DoLet false false (PVar "props") (EApp (EVar "propertyOf") (EBinOp "/" (EVar "packed") (ELit (LInt 8))))) (DoLet false false (PVar "property") (EBinOp "%" (EVar "props") (ELit (LInt 16)))) (DoLet false false (PVar "pictographic") (EBinOp "==" (EBinOp "%" (EBinOp "/" (EVar "props") (ELit (LInt 16))) (ELit (LInt 2))) (ELit (LInt 1)))) (DoLet false false (PVar "incb") (EBinOp "%" (EBinOp "/" (EVar "props") (ELit (LInt 32))) (ELit (LInt 4)))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "breakBefore") (EVar "state")) (EVar "property")) (EVar "pictographic")) (EVar "incb")) (ETuple (EVar "offset") (EVar "state") (EVar "True")) (EApp (EApp (EApp (EVar "leaf") (EBinOp "+" (EVar "offset") (EBinOp "%" (EVar "packed") (ELit (LInt 8))))) (EVar "end")) (EApp (EApp (EApp (EApp (EVar "advance") (EVar "state")) (EVar "property")) (EVar "pictographic")) (EVar "incb")))))))))) (EApp (EApp (EApp (EVar "walk") (EVar "start")) (EVar "end")) (EVar "initial"))))
(DTypeSig true "toSeq" (TyFun (TyCon "String") (TyApp (TyCon "Seq.Seq") (TyCon "String"))))
(DFunDef false "toSeq" ((PVar "text")) (ELetGroup ((lgb "step" (clause ((PVar "start")) (EIf (EBinOp ">=" (EVar "start") (EApp (EVar "stringByteLength") (EVar "text"))) (EVar "None") (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "nextBreak") (EVar "text")) (EVar "start"))) (DoExpr (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "end")) (EVar "text")) (EVar "end"))))))))) (EApp (EApp (EVar "Seq.unfold") (EVar "step")) (ELit (LInt 0)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("grapheme_data") ((mem "eastAsianWide" false) (mem "properties" false))))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("seq") "Seq"))
(DUse false (UseGroup ("string") ((mem "repeat" false) (mem "toChars" false))))
(DTypeSig false "propertyOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "propertyOf" ((PVar "code")) (EIf (EBinOp ">=" (EVar "code") (ELit (LInt 128))) (EApp (EVar "properties") (EVar "code")) (EIf (EBinOp "==" (EVar "code") (ELit (LInt 13))) (ELit (LInt 1)) (EIf (EBinOp "==" (EVar "code") (ELit (LInt 10))) (ELit (LInt 2)) (EIf (EBinOp "||" (EBinOp "<" (EVar "code") (ELit (LInt 32))) (EBinOp "==" (EVar "code") (ELit (LInt 127)))) (ELit (LInt 3)) (ELit (LInt 0)))))))
(DData Private "SegmentState" () ((variant "SegmentState" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))) ())
(DTypeSig false "isControl" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isControl" ((PVar "property")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "property") (ELit (LInt 1))) (EBinOp "==" (EVar "property") (ELit (LInt 2)))) (EBinOp "==" (EVar "property") (ELit (LInt 3)))))
(DTypeSig false "hangulJoins" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "hangulJoins" ((PVar "left") (PVar "right")) (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "left") (ELit (LInt 8))) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "right") (ELit (LInt 8))) (EBinOp "==" (EVar "right") (ELit (LInt 9)))) (EBinOp "==" (EVar "right") (ELit (LInt 11)))) (EBinOp "==" (EVar "right") (ELit (LInt 12))))) (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "left") (ELit (LInt 9))) (EBinOp "==" (EVar "left") (ELit (LInt 11)))) (EBinOp "||" (EBinOp "==" (EVar "right") (ELit (LInt 9))) (EBinOp "==" (EVar "right") (ELit (LInt 10)))))) (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "left") (ELit (LInt 10))) (EBinOp "==" (EVar "left") (ELit (LInt 12)))) (EBinOp "==" (EVar "right") (ELit (LInt 10))))))
(DTypeSig false "nextEmoji" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Int")))))
(DFunDef false "nextEmoji" ((PVar "previous") (PVar "property") (PVar "pictographic")) (EIf (EVar "pictographic") (ELit (LInt 1)) (EIf (EBinOp "&&" (EBinOp "==" (EVar "property") (ELit (LInt 4))) (EBinOp "==" (EVar "previous") (ELit (LInt 1)))) (ELit (LInt 1)) (EIf (EBinOp "&&" (EBinOp "==" (EVar "property") (ELit (LInt 13))) (EBinOp "==" (EVar "previous") (ELit (LInt 1)))) (ELit (LInt 2)) (ELit (LInt 0))))))
(DTypeSig false "nextConjunct" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "nextConjunct" ((PVar "previous") (PVar "property")) (EIf (EBinOp "==" (EVar "property") (ELit (LInt 1))) (ELit (LInt 1)) (EIf (EBinOp "==" (EVar "property") (ELit (LInt 2))) (EVar "previous") (EIf (EBinOp "&&" (EBinOp "==" (EVar "property") (ELit (LInt 3))) (EBinOp "/=" (EVar "previous") (ELit (LInt 0)))) (ELit (LInt 2)) (ELit (LInt 0))))))
(DTypeSig false "breakBefore" (TyFun (TyCon "SegmentState") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "breakBefore" ((PCon "SegmentState" (PVar "left") (PVar "regional") (PVar "emoji") (PVar "conjunct")) (PVar "right") (PVar "pictographic") (PVar "incb")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "left") (ELit (LInt 1))) (EBinOp "==" (EVar "right") (ELit (LInt 2)))) (EVar "False") (EIf (EBinOp "||" (EApp (EVar "isControl") (EVar "left")) (EApp (EVar "isControl") (EVar "right"))) (EVar "True") (EIf (EApp (EApp (EVar "hangulJoins") (EVar "left")) (EVar "right")) (EVar "False") (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "right") (ELit (LInt 4))) (EBinOp "==" (EVar "right") (ELit (LInt 13)))) (EBinOp "==" (EVar "right") (ELit (LInt 7)))) (EBinOp "==" (EVar "left") (ELit (LInt 6)))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EVar "conjunct") (ELit (LInt 2))) (EBinOp "==" (EVar "incb") (ELit (LInt 1)))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EVar "emoji") (ELit (LInt 2))) (EVar "pictographic")) (EVar "False") (EApp (EVar "not") (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "left") (ELit (LInt 5))) (EBinOp "==" (EVar "right") (ELit (LInt 5)))) (EBinOp "==" (EVar "regional") (ELit (LInt 1))))))))))))
(DTypeSig false "advance" (TyFun (TyCon "SegmentState") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyCon "SegmentState"))))))
(DFunDef false "advance" ((PCon "SegmentState" (PVar "left") (PVar "regional") (PVar "emoji") (PVar "conjunct")) (PVar "property") (PVar "pictographic") (PVar "incb")) (EBlock (DoLet false false (PVar "nextRegional") (EIf (EBinOp "/=" (EVar "property") (ELit (LInt 5))) (ELit (LInt 0)) (EIf (EBinOp "==" (EVar "left") (ELit (LInt 5))) (EBinOp "-" (ELit (LInt 1)) (EVar "regional")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "SegmentState") (EVar "property")) (EVar "nextRegional")) (EApp (EApp (EApp (EVar "nextEmoji") (EVar "emoji")) (EVar "property")) (EVar "pictographic"))) (EApp (EApp (EVar "nextConjunct") (EVar "conjunct")) (EVar "incb"))))))
(DTypeSig false "foldStarts" (TyFun (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a")))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyEffect () (Some "e") (TyVar "a"))))))
(DFunDef false "foldStarts" ((PVar "f") (PVar "initial") (PVar "chars")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "arrayLength") (EVar "chars"))) (DoExpr (EIf (EBinOp "==" (EVar "size") (ELit (LInt 0))) (EVar "initial") (EBlock (DoLet false false (PVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "$core.index") (EVar "chars")) (ELit (LInt 0))))) (DoLet false false (PVar "props") (EApp (EVar "propertyOf") (EVar "cp"))) (DoLet false false (PVar "initialState") (EApp (EApp (EApp (EApp (EVar "advance") (EApp (EApp (EApp (EApp (EVar "SegmentState") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EBinOp "%" (EVar "props") (ELit (LInt 16)))) (EBinOp "==" (EBinOp "%" (EBinOp "/" (EVar "props") (ELit (LInt 16))) (ELit (LInt 2))) (ELit (LInt 1)))) (EBinOp "%" (EBinOp "/" (EVar "props") (ELit (LInt 32))) (ELit (LInt 4))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "foldStartsFrom") (EVar "f")) (EVar "chars")) (EVar "size")) (ELit (LInt 1))) (EVar "initialState")) (EApp (EApp (EVar "f") (ELit (LInt 0))) (EVar "initial")))))))))
(DTypeSig false "foldStartsFrom" (TyFun (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a")))) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "SegmentState") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a")))))))))
(DFunDef false "foldStartsFrom" ((PVar "f") (PVar "chars") (PVar "size") (PVar "i0") (PVar "state0") (PVar "acc0")) (ELetGroup ((lgb "walk" (clause ((PVar "lo") (PVar "hi") (PVar "state") (PVar "acc")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 16))) (EApp (EApp (EApp (EApp (EVar "leaf") (EVar "lo")) (EVar "hi")) (EVar "state")) (EVar "acc")) (EBlock (DoLet false false (PVar "middle") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoLet false false (PTuple (PVar "nextState") (PVar "nextAcc")) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "lo")) (EVar "middle")) (EVar "state")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "walk") (EVar "middle")) (EVar "hi")) (EVar "nextState")) (EVar "nextAcc"))))))) (lgb "leaf" (clause ((PVar "i") (PVar "end") (PVar "state") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "end")) (ETuple (EVar "state") (EVar "acc")) (EBlock (DoLet false false (PVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "$core.index") (EVar "chars")) (EVar "i")))) (DoLet false false (PVar "props") (EApp (EVar "propertyOf") (EVar "cp"))) (DoLet false false (PVar "property") (EBinOp "%" (EVar "props") (ELit (LInt 16)))) (DoLet false false (PVar "pictographic") (EBinOp "==" (EBinOp "%" (EBinOp "/" (EVar "props") (ELit (LInt 16))) (ELit (LInt 2))) (ELit (LInt 1)))) (DoLet false false (PVar "incb") (EBinOp "%" (EBinOp "/" (EVar "props") (ELit (LInt 32))) (ELit (LInt 4)))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EVar "advance") (EVar "state")) (EVar "property")) (EVar "pictographic")) (EVar "incb"))) (DoLet false false (PVar "updated") (EIf (EApp (EApp (EApp (EApp (EVar "breakBefore") (EVar "state")) (EVar "property")) (EVar "pictographic")) (EVar "incb")) (EApp (EApp (EVar "f") (EVar "i")) (EVar "acc")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "leaf") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "end")) (EVar "next")) (EVar "updated")))))))) (EApp (EVar "snd") (EApp (EApp (EApp (EApp (EVar "walk") (EVar "i0")) (EVar "size")) (EVar "state0")) (EVar "acc0")))))
(DTypeSig true "length#shadow" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "length#shadow" ((PVar "text")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "stringLength") (EVar "text"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringByteLength") (EVar "text")) (EVar "size")) (EBinOp "-" (EVar "size") (EApp (EApp (EVar "stringCountOccurrences") (ELit (LString "\r\n"))) (EVar "text"))) (EApp (EApp (EApp (EVar "foldStarts") (ELam (PWild (PVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (ELit (LInt 0))) (EApp (EVar "toChars") (EVar "text")))))))
(DTypeSig true "width" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "width" ((PVar "text")) (EIf (EBinOp "==" (EApp (EVar "stringByteLength") (EVar "text")) (EApp (EVar "stringLength") (EVar "text"))) (EApp (EApp (EApp (EVar "asciiWidth") (EApp (EVar "toChars") (EVar "text"))) (ELit (LInt 0))) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "fold#shadow") (ELam ((PVar "n") (PVar "part")) (EBinOp "+" (EVar "n") (EApp (EVar "clusterWidth") (EVar "part"))))) (ELit (LInt 0))) (EVar "text"))))
(DTypeSig false "asciiWidth" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "asciiWidth" ((PVar "chars") (PVar "i") (PVar "n")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EVar "n") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "code") (EApp (EVar "charCode") (EApp (EApp (EVar "$core.index") (EVar "chars")) (EVar "i")))) (DoExpr (EApp (EApp (EApp (EVar "asciiWidth") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "||" (EBinOp "<" (EVar "code") (ELit (LInt 32))) (EBinOp "==" (EVar "code") (ELit (LInt 127)))) (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "clusterWidth" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "clusterWidth" ((PVar "part")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "toChars") (EVar "part"))) (DoLet false false (PVar "first") (EApp (EVar "charCode") (EApp (EApp (EVar "$core.index") (EVar "chars")) (ELit (LInt 0))))) (DoLet false false (PVar "property") (EBinOp "%" (EApp (EVar "propertyOf") (EVar "first")) (ELit (LInt 16)))) (DoExpr (EIf (EBinOp "==" (EVar "first") (ELit (LInt 173))) (ELit (LInt 1)) (EIf (EApp (EVar "isControl") (EVar "property")) (ELit (LInt 0)) (EIf (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "️"))) (EVar "part"))) (EApp (EVar "eastAsianWide") (EVar "first"))) (ELit (LInt 2)) (EIf (EBinOp "==" (EVar "property") (ELit (LInt 5))) (EApp (EApp (EMethodRef "min") (ELit (LInt 2))) (EApp (EVar "arrayLength") (EVar "chars"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "property") (ELit (LInt 4))) (EBinOp "==" (EVar "property") (ELit (LInt 13)))) (ELit (LInt 0)) (ELit (LInt 1))))))))))
(DTypeSig true "padLeft" (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "padLeft" ((PVar "n") (PVar "c") (PVar "text")) (EBinOp "++" (EApp (EApp (EApp (EVar "padding") (EVar "n")) (EVar "c")) (EVar "text")) (EVar "text")))
(DTypeSig true "padRight" (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "padRight" ((PVar "n") (PVar "c") (PVar "text")) (EBinOp "++" (EVar "text") (EApp (EApp (EApp (EVar "padding") (EVar "n")) (EVar "c")) (EVar "text"))))
(DTypeSig false "padding" (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "padding" ((PVar "n") (PVar "c") (PVar "text")) (EBlock (DoLet false false (PVar "piece") (EApp (EVar "charToStr") (EVar "c"))) (DoLet false false (PVar "each") (EApp (EVar "width") (EVar "piece"))) (DoLet false false (PVar "used") (EApp (EVar "width") (EVar "text"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<=" (EDictApp "each") (ELit (LInt 0))) (EBinOp "<=" (EVar "n") (EVar "used"))) (ELit (LString "")) (EApp (EApp (EVar "repeat") (EBinOp "/" (EBinOp "-" (EVar "n") (EVar "used")) (EDictApp "each"))) (EVar "piece"))))))
(DTypeSig false "reverseStackSafe" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "reverseStackSafe" ((PVar "input")) (ELetGroup ((lgb "values" (clause () (EApp (EVar "arrayFromList") (EVar "input")))) (lgb "walk" (clause ((PVar "lo") (PVar "hi") (PVar "acc")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 16))) (EApp (EApp (EApp (EVar "leaf") (EVar "lo")) (EVar "hi")) (EVar "acc")) (EBlock (DoLet false false (PVar "middle") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "middle")) (EVar "hi")) (EApp (EApp (EApp (EVar "walk") (EVar "lo")) (EVar "middle")) (EVar "acc")))))))) (lgb "leaf" (clause ((PVar "i") (PVar "end") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "end")) (EVar "acc") (EApp (EApp (EApp (EVar "leaf") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "end")) (EBinOp "::" (EApp (EApp (EVar "$core.index") (EVar "values")) (EVar "i")) (EVar "acc"))))))) (EApp (EApp (EApp (EVar "walk") (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "values"))) (EListLit))))
(DTypeSig true "boundaries" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "boundaries" ((PVar "text")) (EApp (EVar "reverseStackSafe") (EBinOp "::" (EApp (EVar "stringLength") (EVar "text")) (EApp (EApp (EApp (EVar "foldStarts") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (EApp (EVar "toChars") (EVar "text"))))))
(DTypeSig false "cluster" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "cluster" ((PVar "chars") (PVar "start") (PVar "end")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "A.sliceClamped") (EVar "start")) (EVar "end")) (EVar "chars"))))
(DTypeSig true "fold#shadow" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "String") (TyEffect () (Some "e") (TyVar "a")))) (TyFun (TyVar "a") (TyFun (TyCon "String") (TyEffect () (Some "e") (TyVar "a"))))))
(DFunDef false "fold#shadow" ((PVar "step") (PVar "initial") (PVar "text")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "toChars") (EVar "text"))) (DoLet false false (PVar "size") (EApp (EVar "arrayLength") (EVar "chars"))) (DoLet false false (PTuple (PVar "start") (PVar "acc")) (EApp (EApp (EApp (EVar "foldStarts") (ELam ((PVar "offset") (PTuple (PVar "start") (PVar "acc"))) (EIf (EBinOp "==" (EVar "offset") (ELit (LInt 0))) (ETuple (ELit (LInt 0)) (EVar "acc")) (ETuple (EVar "offset") (EApp (EApp (EVar "step") (EVar "acc")) (EApp (EApp (EApp (EVar "cluster") (EVar "chars")) (EVar "start")) (EVar "offset"))))))) (ETuple (ELit (LInt 0)) (EVar "initial"))) (EVar "chars"))) (DoExpr (EIf (EBinOp "==" (EVar "size") (ELit (LInt 0))) (EVar "acc") (EApp (EApp (EVar "step") (EVar "acc")) (EApp (EApp (EApp (EVar "cluster") (EVar "chars")) (EVar "start")) (EVar "size")))))))
(DTypeSig true "split" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "split" ((PVar "text")) (EApp (EVar "reverseStackSafe") (EApp (EApp (EApp (EVar "fold#shadow") (ELam ((PVar "acc") (PVar "part")) (EBinOp "::" (EVar "part") (EVar "acc")))) (EListLit)) (EVar "text"))))
(DTypeSig false "nextBreak" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "nextBreak" ((PVar "text") (PVar "start")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "stringByteLength") (EVar "text"))) (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "text")) (EVar "start"))) (DoLet false false (PVar "props") (EApp (EVar "propertyOf") (EBinOp "/" (EVar "packed") (ELit (LInt 8))))) (DoLet false false (PVar "initial") (EApp (EApp (EApp (EApp (EVar "advance") (EApp (EApp (EApp (EApp (EVar "SegmentState") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EBinOp "%" (EVar "props") (ELit (LInt 16)))) (EBinOp "==" (EBinOp "%" (EBinOp "/" (EVar "props") (ELit (LInt 16))) (ELit (LInt 2))) (ELit (LInt 1)))) (EBinOp "%" (EBinOp "/" (EVar "props") (ELit (LInt 32))) (ELit (LInt 4))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "scanWindows") (EVar "text")) (EBinOp "+" (EVar "start") (EBinOp "%" (EVar "packed") (ELit (LInt 8))))) (EVar "size")) (EVar "initial")) (ELit (LInt 16))))))
(DTypeSig false "scanWindows" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "SegmentState") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "scanWindows" ((PVar "text") (PVar "offset") (PVar "size") (PVar "state") (PVar "window")) (ELetGroup ((lgb "go" (clause ((PVar "current") (PVar "currentState") (PVar "currentWindow")) (EIf (EBinOp ">=" (EVar "current") (EVar "size")) (EVar "size") (EBlock (DoLet false false (PVar "remaining") (EBinOp "-" (EVar "size") (EVar "current"))) (DoLet false false (PVar "width") (EApp (EApp (EMethodRef "min") (EVar "currentWindow")) (EVar "remaining"))) (DoLet false false (PTuple (PVar "next") (PVar "nextState") (PVar "found")) (EApp (EApp (EApp (EApp (EVar "scanCluster") (EVar "text")) (EVar "current")) (EBinOp "+" (EVar "current") (EVar "width"))) (EVar "currentState"))) (DoExpr (EIf (EVar "found") (EVar "next") (EApp (EApp (EApp (EVar "go") (EVar "next")) (EVar "nextState")) (EIf (EBinOp ">=" (EVar "currentWindow") (EBinOp "-" (EVar "remaining") (EVar "currentWindow"))) (EVar "remaining") (EBinOp "*" (EVar "currentWindow") (ELit (LInt 2)))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "offset")) (EVar "state")) (EVar "window"))))
(DTypeSig false "scanCluster" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "SegmentState") (TyTuple (TyCon "Int") (TyCon "SegmentState") (TyCon "Bool")))))))
(DFunDef false "scanCluster" ((PVar "text") (PVar "start") (PVar "end") (PVar "initial")) (ELetGroup ((lgb "walk" (clause ((PVar "lo") (PVar "hi") (PVar "state")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 16))) (EApp (EApp (EApp (EVar "leaf") (EVar "lo")) (EVar "hi")) (EVar "state")) (EBlock (DoLet false false (PVar "middle") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoLet false false (PTuple (PVar "offset") (PVar "next") (PVar "found")) (EApp (EApp (EApp (EVar "walk") (EVar "lo")) (EVar "middle")) (EVar "state"))) (DoExpr (EIf (EVar "found") (ETuple (EVar "offset") (EVar "next") (EVar "found")) (EApp (EApp (EApp (EVar "walk") (EVar "offset")) (EVar "hi")) (EVar "next")))))))) (lgb "leaf" (clause ((PVar "offset") (PVar "end") (PVar "state")) (EIf (EBinOp ">=" (EVar "offset") (EVar "end")) (ETuple (EVar "offset") (EVar "state") (EVar "False")) (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "text")) (EVar "offset"))) (DoLet false false (PVar "props") (EApp (EVar "propertyOf") (EBinOp "/" (EVar "packed") (ELit (LInt 8))))) (DoLet false false (PVar "property") (EBinOp "%" (EVar "props") (ELit (LInt 16)))) (DoLet false false (PVar "pictographic") (EBinOp "==" (EBinOp "%" (EBinOp "/" (EVar "props") (ELit (LInt 16))) (ELit (LInt 2))) (ELit (LInt 1)))) (DoLet false false (PVar "incb") (EBinOp "%" (EBinOp "/" (EVar "props") (ELit (LInt 32))) (ELit (LInt 4)))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "breakBefore") (EVar "state")) (EVar "property")) (EVar "pictographic")) (EVar "incb")) (ETuple (EVar "offset") (EVar "state") (EVar "True")) (EApp (EApp (EApp (EVar "leaf") (EBinOp "+" (EVar "offset") (EBinOp "%" (EVar "packed") (ELit (LInt 8))))) (EVar "end")) (EApp (EApp (EApp (EApp (EVar "advance") (EVar "state")) (EVar "property")) (EVar "pictographic")) (EVar "incb")))))))))) (EApp (EApp (EApp (EVar "walk") (EVar "start")) (EVar "end")) (EVar "initial"))))
(DTypeSig true "toSeq" (TyFun (TyCon "String") (TyApp (TyCon "Seq.Seq") (TyCon "String"))))
(DFunDef false "toSeq" ((PVar "text")) (ELetGroup ((lgb "step" (clause ((PVar "start")) (EIf (EBinOp ">=" (EVar "start") (EApp (EVar "stringByteLength") (EVar "text"))) (EVar "None") (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "nextBreak") (EVar "text")) (EVar "start"))) (DoExpr (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "end")) (EVar "text")) (EVar "end"))))))))) (EApp (EApp (EVar "Seq.unfold") (EVar "step")) (ELit (LInt 0)))))
