# META
source_lines=186
stages=DESUGAR,MARK
# SOURCE
{- | Unicode extended grapheme clusters.

   A grapheme is a user-perceived character, which can contain several
   Unicode codepoints. Segmentation follows Unicode 17.0.0 UAX #29.

   `boundaries` returns codepoint offsets, including the start and end of
   the string. `split` returns the text of each grapheme. -}

import grapheme_data.{conjunctProperty, extendedPictographic, graphemeProperty}
import array as A
import list.{reverse}
import string.{toChars}

-- ASCII has only three control classes and needs no Unicode table lookup.
propertyOf : Int -> Int
propertyOf code =
  if code >= 128 then
    graphemeProperty code
  else if code == 13 then
    1
  else if code == 10 then
    2
  else if code < 32 || code == 127 then
    3
  else
    0

pictographicOf : Int -> Bool
pictographicOf code = code >= 128 && extendedPictographic code

conjunctOf : Int -> Int
conjunctOf code = if code < 128 then 0 else conjunctProperty code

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
    let initialState =
      advance
        (SegmentState 0 0 0 0)
        (propertyOf cp)
        (pictographicOf cp)
        (conjunctOf cp)
    foldStartsFrom f chars size 1 initialState (f 0 initial)

foldStartsFrom : (Int -> a -> <e> a) ->
  Array Char ->
  Int ->
  Int ->
  SegmentState ->
  a ->
  <e> a
foldStartsFrom f chars size i0 state0 acc0 = go i0 state0 acc0
  where
    go i state acc =
      if i >= size then
        acc
      else
        let cp = charCode chars[i]
        let property = propertyOf cp
        let pictographic = pictographicOf cp
        let incb = conjunctOf cp
        let next = advance state property pictographic incb
        let updated =
          if breakBefore state property pictographic incb then f i acc else acc
        go (i + 1) next updated

{- | The number of extended grapheme clusters in a string.

   > count "á🇺🇸"
   2 -}
export
count : String -> Int
count text = foldStarts (_ n => n + 1) 0 (toChars text)

{- | Codepoint offsets at every grapheme boundary, including both endpoints.

   The empty string has one boundary, at offset zero.

   > boundaries "áb"
   [0, 2, 3] -}
export
boundaries : String -> List Int
boundaries text =
  reverse (stringLength text :: foldStarts (::) [] (toChars text))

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
split text = reverse (fold (acc part => part :: acc) [] text)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("grapheme_data") ((mem "conjunctProperty" false) (mem "extendedPictographic" false) (mem "graphemeProperty" false))))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "toChars" false))))
(DTypeSig false "propertyOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "propertyOf" ((PVar "code")) (EIf (EBinOp ">=" (EVar "code") (ELit (LInt 128))) (EApp (EVar "graphemeProperty") (EVar "code")) (EIf (EBinOp "==" (EVar "code") (ELit (LInt 13))) (ELit (LInt 1)) (EIf (EBinOp "==" (EVar "code") (ELit (LInt 10))) (ELit (LInt 2)) (EIf (EBinOp "||" (EBinOp "<" (EVar "code") (ELit (LInt 32))) (EBinOp "==" (EVar "code") (ELit (LInt 127)))) (ELit (LInt 3)) (ELit (LInt 0)))))))
(DTypeSig false "pictographicOf" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "pictographicOf" ((PVar "code")) (EBinOp "&&" (EBinOp ">=" (EVar "code") (ELit (LInt 128))) (EApp (EVar "extendedPictographic") (EVar "code"))))
(DTypeSig false "conjunctOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "conjunctOf" ((PVar "code")) (EIf (EBinOp "<" (EVar "code") (ELit (LInt 128))) (ELit (LInt 0)) (EApp (EVar "conjunctProperty") (EVar "code"))))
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
(DFunDef false "foldStarts" ((PVar "f") (PVar "initial") (PVar "chars")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "arrayLength") (EVar "chars"))) (DoExpr (EIf (EBinOp "==" (EVar "size") (ELit (LInt 0))) (EVar "initial") (EBlock (DoLet false false (PVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "$core.index") (EVar "chars")) (ELit (LInt 0))))) (DoLet false false (PVar "initialState") (EApp (EApp (EApp (EApp (EVar "advance") (EApp (EApp (EApp (EApp (EVar "SegmentState") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EVar "propertyOf") (EVar "cp"))) (EApp (EVar "pictographicOf") (EVar "cp"))) (EApp (EVar "conjunctOf") (EVar "cp")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "foldStartsFrom") (EVar "f")) (EVar "chars")) (EVar "size")) (ELit (LInt 1))) (EVar "initialState")) (EApp (EApp (EVar "f") (ELit (LInt 0))) (EVar "initial")))))))))
(DTypeSig false "foldStartsFrom" (TyFun (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a")))) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "SegmentState") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a")))))))))
(DFunDef false "foldStartsFrom" ((PVar "f") (PVar "chars") (PVar "size") (PVar "i0") (PVar "state0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "state") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "size")) (EVar "acc") (EBlock (DoLet false false (PVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "$core.index") (EVar "chars")) (EVar "i")))) (DoLet false false (PVar "property") (EApp (EVar "propertyOf") (EVar "cp"))) (DoLet false false (PVar "pictographic") (EApp (EVar "pictographicOf") (EVar "cp"))) (DoLet false false (PVar "incb") (EApp (EVar "conjunctOf") (EVar "cp"))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EVar "advance") (EVar "state")) (EVar "property")) (EVar "pictographic")) (EVar "incb"))) (DoLet false false (PVar "updated") (EIf (EApp (EApp (EApp (EApp (EVar "breakBefore") (EVar "state")) (EVar "property")) (EVar "pictographic")) (EVar "incb")) (EApp (EApp (EVar "f") (EVar "i")) (EVar "acc")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "next")) (EVar "updated")))))))) (EApp (EApp (EApp (EVar "go") (EVar "i0")) (EVar "state0")) (EVar "acc0"))))
(DTypeSig true "count" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "count" ((PVar "text")) (EApp (EApp (EApp (EVar "foldStarts") (ELam (PWild (PVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (ELit (LInt 0))) (EApp (EVar "toChars") (EVar "text"))))
(DTypeSig true "boundaries" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "boundaries" ((PVar "text")) (EApp (EVar "reverse") (EBinOp "::" (EApp (EVar "stringLength") (EVar "text")) (EApp (EApp (EApp (EVar "foldStarts") (ELam ((PVar "_a") (PVar "_b")) (EBinOp "::" (EVar "_a") (EVar "_b")))) (EListLit)) (EApp (EVar "toChars") (EVar "text"))))))
(DTypeSig false "cluster" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "cluster" ((PVar "chars") (PVar "start") (PVar "end")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "A.sliceClamped") (EVar "start")) (EVar "end")) (EVar "chars"))))
(DTypeSig true "fold" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "String") (TyEffect () (Some "e") (TyVar "a")))) (TyFun (TyVar "a") (TyFun (TyCon "String") (TyEffect () (Some "e") (TyVar "a"))))))
(DFunDef false "fold" ((PVar "step") (PVar "initial") (PVar "text")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "toChars") (EVar "text"))) (DoLet false false (PVar "size") (EApp (EVar "arrayLength") (EVar "chars"))) (DoLet false false (PTuple (PVar "start") (PVar "acc")) (EApp (EApp (EApp (EVar "foldStarts") (ELam ((PVar "offset") (PTuple (PVar "start") (PVar "acc"))) (EIf (EBinOp "==" (EVar "offset") (ELit (LInt 0))) (ETuple (ELit (LInt 0)) (EVar "acc")) (ETuple (EVar "offset") (EApp (EApp (EVar "step") (EVar "acc")) (EApp (EApp (EApp (EVar "cluster") (EVar "chars")) (EVar "start")) (EVar "offset"))))))) (ETuple (ELit (LInt 0)) (EVar "initial"))) (EVar "chars"))) (DoExpr (EIf (EBinOp "==" (EVar "size") (ELit (LInt 0))) (EVar "acc") (EApp (EApp (EVar "step") (EVar "acc")) (EApp (EApp (EApp (EVar "cluster") (EVar "chars")) (EVar "start")) (EVar "size")))))))
(DTypeSig true "split" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "split" ((PVar "text")) (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "part")) (EBinOp "::" (EVar "part") (EVar "acc")))) (EListLit)) (EVar "text"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("grapheme_data") ((mem "conjunctProperty" false) (mem "extendedPictographic" false) (mem "graphemeProperty" false))))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "toChars" false))))
(DTypeSig false "propertyOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "propertyOf" ((PVar "code")) (EIf (EBinOp ">=" (EVar "code") (ELit (LInt 128))) (EApp (EVar "graphemeProperty") (EVar "code")) (EIf (EBinOp "==" (EVar "code") (ELit (LInt 13))) (ELit (LInt 1)) (EIf (EBinOp "==" (EVar "code") (ELit (LInt 10))) (ELit (LInt 2)) (EIf (EBinOp "||" (EBinOp "<" (EVar "code") (ELit (LInt 32))) (EBinOp "==" (EVar "code") (ELit (LInt 127)))) (ELit (LInt 3)) (ELit (LInt 0)))))))
(DTypeSig false "pictographicOf" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "pictographicOf" ((PVar "code")) (EBinOp "&&" (EBinOp ">=" (EVar "code") (ELit (LInt 128))) (EApp (EVar "extendedPictographic") (EVar "code"))))
(DTypeSig false "conjunctOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "conjunctOf" ((PVar "code")) (EIf (EBinOp "<" (EVar "code") (ELit (LInt 128))) (ELit (LInt 0)) (EApp (EVar "conjunctProperty") (EVar "code"))))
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
(DFunDef false "foldStarts" ((PVar "f") (PVar "initial") (PVar "chars")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "arrayLength") (EVar "chars"))) (DoExpr (EIf (EBinOp "==" (EVar "size") (ELit (LInt 0))) (EVar "initial") (EBlock (DoLet false false (PVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "$core.index") (EVar "chars")) (ELit (LInt 0))))) (DoLet false false (PVar "initialState") (EApp (EApp (EApp (EApp (EVar "advance") (EApp (EApp (EApp (EApp (EVar "SegmentState") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EVar "propertyOf") (EVar "cp"))) (EApp (EVar "pictographicOf") (EVar "cp"))) (EApp (EVar "conjunctOf") (EVar "cp")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "foldStartsFrom") (EVar "f")) (EVar "chars")) (EVar "size")) (ELit (LInt 1))) (EVar "initialState")) (EApp (EApp (EVar "f") (ELit (LInt 0))) (EVar "initial")))))))))
(DTypeSig false "foldStartsFrom" (TyFun (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a")))) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "SegmentState") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a")))))))))
(DFunDef false "foldStartsFrom" ((PVar "f") (PVar "chars") (PVar "size") (PVar "i0") (PVar "state0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "state") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "size")) (EVar "acc") (EBlock (DoLet false false (PVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "$core.index") (EVar "chars")) (EVar "i")))) (DoLet false false (PVar "property") (EApp (EVar "propertyOf") (EVar "cp"))) (DoLet false false (PVar "pictographic") (EApp (EVar "pictographicOf") (EVar "cp"))) (DoLet false false (PVar "incb") (EApp (EVar "conjunctOf") (EVar "cp"))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EVar "advance") (EVar "state")) (EVar "property")) (EVar "pictographic")) (EVar "incb"))) (DoLet false false (PVar "updated") (EIf (EApp (EApp (EApp (EApp (EVar "breakBefore") (EVar "state")) (EVar "property")) (EVar "pictographic")) (EVar "incb")) (EApp (EApp (EVar "f") (EVar "i")) (EVar "acc")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "next")) (EVar "updated")))))))) (EApp (EApp (EApp (EVar "go") (EVar "i0")) (EVar "state0")) (EVar "acc0"))))
(DTypeSig true "count" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "count" ((PVar "text")) (EApp (EApp (EApp (EVar "foldStarts") (ELam (PWild (PVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (ELit (LInt 0))) (EApp (EVar "toChars") (EVar "text"))))
(DTypeSig true "boundaries" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "boundaries" ((PVar "text")) (EApp (EVar "reverse") (EBinOp "::" (EApp (EVar "stringLength") (EVar "text")) (EApp (EApp (EApp (EVar "foldStarts") (ELam ((PVar "_a") (PVar "_b")) (EBinOp "::" (EVar "_a") (EVar "_b")))) (EListLit)) (EApp (EVar "toChars") (EVar "text"))))))
(DTypeSig false "cluster" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "cluster" ((PVar "chars") (PVar "start") (PVar "end")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "A.sliceClamped") (EVar "start")) (EVar "end")) (EVar "chars"))))
(DTypeSig true "fold#shadow" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "String") (TyEffect () (Some "e") (TyVar "a")))) (TyFun (TyVar "a") (TyFun (TyCon "String") (TyEffect () (Some "e") (TyVar "a"))))))
(DFunDef false "fold#shadow" ((PVar "step") (PVar "initial") (PVar "text")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "toChars") (EVar "text"))) (DoLet false false (PVar "size") (EApp (EVar "arrayLength") (EVar "chars"))) (DoLet false false (PTuple (PVar "start") (PVar "acc")) (EApp (EApp (EApp (EVar "foldStarts") (ELam ((PVar "offset") (PTuple (PVar "start") (PVar "acc"))) (EIf (EBinOp "==" (EVar "offset") (ELit (LInt 0))) (ETuple (ELit (LInt 0)) (EVar "acc")) (ETuple (EVar "offset") (EApp (EApp (EVar "step") (EVar "acc")) (EApp (EApp (EApp (EVar "cluster") (EVar "chars")) (EVar "start")) (EVar "offset"))))))) (ETuple (ELit (LInt 0)) (EVar "initial"))) (EVar "chars"))) (DoExpr (EIf (EBinOp "==" (EVar "size") (ELit (LInt 0))) (EVar "acc") (EApp (EApp (EVar "step") (EVar "acc")) (EApp (EApp (EApp (EVar "cluster") (EVar "chars")) (EVar "start")) (EVar "size")))))))
(DTypeSig true "split" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "split" ((PVar "text")) (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "fold#shadow") (ELam ((PVar "acc") (PVar "part")) (EBinOp "::" (EVar "part") (EVar "acc")))) (EListLit)) (EVar "text"))))
