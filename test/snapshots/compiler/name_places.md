# META
source_lines=133
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/name_places.mdk — what kind of name each place of a source calls for,
-- read from its tokens alone, so a text in the middle of an edit has an answer.  A type
-- and a constructor are spelled alike, and only the place tells `R` in `f : R -> Int`
-- from `R` in `f R = 1`.

import array.{get as arrayGet}
import frontend.lexer.{Token(..), tokenizeWithOffsetPairs}
import list.{findMap, reverse, zip}
import tools.source_tokens.{Tok, identifiersAmong}

public export data NamePlace =
  -- An expression or a pattern: a value or a constructor.
  | PlaceValue
  -- A type: a type, an interface or an effect label.
  | PlaceType
  -- The name of a type a `data`, `newtype` or `type` declares.
  | PlaceTypeHead
  -- A constructor where its type declares it.
  | PlaceConstructor
  -- A label of a record declaration.
  | PlaceField
  -- An import's path or member list.
  | PlaceImport
  deriving (Eq, Debug)

-- One open bracket or indented block: the place each item of it starts with, the place
-- reached in the item being read, the place an `=` leads to there, and whether it is a
-- brace.
data Frame = {
  frStart : NamePlace,
  frNow : NamePlace,
  frEqual : NamePlace,
  frBrace : Bool,
}

-- The place of the token that starts at offset [at], which [offsets] gives for each of
-- [tokens]; a value's when no token does.
export
placeAt : Int -> List Token -> List (Int, Int) -> NamePlace
placeAt at tokens offsets =
  zip offsets (namePlaces tokens)
    |> findMap (((start, end), place) =>
      if start == at && end > start then Some place else None)
    |> optionOr PlaceValue

-- The place of each of [tokens].
export
namePlaces : List Token -> List NamePlace
namePlaces tokens = go statement [] TNewline [] tokens
  where
    go _ _ _ places [] = reverse places
    go frame outer before places (t :: ts) =
      let place =
        if frame.frBrace && isLabel before ts then PlaceField else frame.frNow
      let (frame2, outer2) = after t frame outer
      go frame2 outer2 t (place :: places) ts

-- Whether the token between [before] and [rest], in a brace, is the label of a record
-- expression or pattern.
isLabel : Token -> List Token -> Bool
isLabel (TLBrace | TDotLBrace | TComma | TPipe) (TEqual :: _) = True
isLabel _ _ = False

-- The identifiers of [src] in order, each with its place.
export
placedIdentifiers : String -> List (Tok, NamePlace)
placedIdentifiers src =
  let (tokens, offsets) = tokenizeWithOffsetPairs src
  let places =
    filterMap
      ((t, place) => if isIdentifier t then Some place else None)
      (zip tokens (namePlaces tokens))
  zip (identifiersAmong src tokens offsets) places

-- Whether an identifier is written with a capital, as a type, a constructor and a
-- qualifier are.
export
isUpperName : String -> Bool
isUpperName name = option False charIsUpper (stringToChars name |> arrayGet 0)

isIdentifier : Token -> Bool
isIdentifier (TIdent _ | TUpper _) = True
isIdentifier _ = False

-- The start of a declaration or a statement.
statement : Frame
statement = insideOf PlaceValue

insideOf : NamePlace -> Frame
insideOf place = Frame {
  frStart = place,
  frNow = place,
  frEqual = PlaceValue,
  frBrace = False,
}

-- The innermost open frame and those around it once [t] is read.
after : Token -> Frame -> List Frame -> (Frame, List Frame)
after t frame outer =
  let start = frame.frStart
  let now = frame.frNow
  let equal = frame.frEqual
  let reach place = ({ frame | frNow = place }, outer)
  let declare leads =
    ({ frame | frNow = PlaceTypeHead, frEqual = leads }, outer)
  match t
    TLParen | TLBracket | TLBracketTight | TLArray =>
      (insideOf now, frame :: outer)
    TInterpOpen _ => (statement, frame :: outer)
    TLBrace | TDotLBrace =>
      ({ insideOf (bracedPlace now) | frBrace = True }, frame :: outer)
    TIndent => ({ insideOf now | frEqual = equal }, frame :: outer)
    TRParen | TRBracket | TRArray | TRBrace | TInterpEnd _ | TDedent =>
      match outer
        enclosing :: rest => (enclosing, rest)
        [] => (statement, [])
    TNewline if isEmpty outer => (statement, [])
    TNewline | TComma => reach start
    TData | TNewtype => declare PlaceConstructor
    TType => declare PlaceType
    TInterface | TImpl | TRequires | TDeriving | TEffect | TColon =>
      reach PlaceType
    TImport => reach PlaceImport
    TWhere | TLArrow => reach PlaceValue
    TEqual => ({ insideOf equal | frBrace = frame.frBrace }, outer)
    TUpper _ if now == PlaceConstructor => reach PlaceType
    TPipe if start == PlaceConstructor => reach PlaceConstructor
    _ => (frame, outer)

-- What a `{` opened at [now] starts each item with: a constructor's holds its fields.
bracedPlace : NamePlace -> NamePlace
bracedPlace (PlaceConstructor | PlaceType) = PlaceField
bracedPlace now = now
# DESUGAR
(DUse false (UseGroup ("array") ((mem "get" false "arrayGet"))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "reverse" false) (mem "zip" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" false) (mem "identifiersAmong" false))))
(DData Public "NamePlace" () ((variant "PlaceValue" (ConPos)) (variant "PlaceType" (ConPos)) (variant "PlaceTypeHead" (ConPos)) (variant "PlaceConstructor" (ConPos)) (variant "PlaceField" (ConPos)) (variant "PlaceImport" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NamePlace")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PlaceValue") (PCon "PlaceValue")) () (EVar "True")) (arm (PTuple (PCon "PlaceType") (PCon "PlaceType")) () (EVar "True")) (arm (PTuple (PCon "PlaceTypeHead") (PCon "PlaceTypeHead")) () (EVar "True")) (arm (PTuple (PCon "PlaceConstructor") (PCon "PlaceConstructor")) () (EVar "True")) (arm (PTuple (PCon "PlaceField") (PCon "PlaceField")) () (EVar "True")) (arm (PTuple (PCon "PlaceImport") (PCon "PlaceImport")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NamePlace")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "PlaceValue") () (ELit (LString "PlaceValue"))) (arm (PCon "PlaceType") () (ELit (LString "PlaceType"))) (arm (PCon "PlaceTypeHead") () (ELit (LString "PlaceTypeHead"))) (arm (PCon "PlaceConstructor") () (ELit (LString "PlaceConstructor"))) (arm (PCon "PlaceField") () (ELit (LString "PlaceField"))) (arm (PCon "PlaceImport") () (ELit (LString "PlaceImport")))))))
(DData Private "Frame" () ((variant "Frame" (ConNamed (field "frStart" (TyCon "NamePlace")) (field "frNow" (TyCon "NamePlace")) (field "frEqual" (TyCon "NamePlace")) (field "frBrace" (TyCon "Bool"))))) ())
(DTypeSig true "placeAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "NamePlace")))))
(DFunDef false "placeAt" ((PVar "at") (PVar "tokens") (PVar "offsets")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "zip") (EVar "offsets")) (EApp (EVar "namePlaces") (EVar "tokens"))) (EApp (EVar "findMap") (ELam ((PTuple (PTuple (PVar "start") (PVar "end")) (PVar "place"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "start") (EVar "at")) (EBinOp ">" (EVar "end") (EVar "start"))) (EApp (EVar "Some") (EVar "place")) (EVar "None"))))) (EApp (EVar "optionOr") (EVar "PlaceValue"))))
(DTypeSig true "namePlaces" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyCon "NamePlace"))))
(DFunDef false "namePlaces" ((PVar "tokens")) (ELetGroup ((lgb "go" (clause (PWild PWild PWild (PVar "places") (PList)) (EApp (EVar "reverse") (EVar "places"))) (clause ((PVar "frame") (PVar "outer") (PVar "before") (PVar "places") (PCons (PVar "t") (PVar "ts"))) (EBlock (DoLet false false (PVar "place") (EIf (EBinOp "&&" (EFieldAccess (EVar "frame") "frBrace") (EApp (EApp (EVar "isLabel") (EVar "before")) (EVar "ts"))) (EVar "PlaceField") (EFieldAccess (EVar "frame") "frNow"))) (DoLet false false (PTuple (PVar "frame2") (PVar "outer2")) (EApp (EApp (EApp (EVar "after") (EVar "t")) (EVar "frame")) (EVar "outer"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "frame2")) (EVar "outer2")) (EVar "t")) (EBinOp "::" (EVar "place") (EVar "places"))) (EVar "ts"))))))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "statement")) (EListLit)) (EVar "TNewline")) (EListLit)) (EVar "tokens"))))
(DTypeSig false "isLabel" (TyFun (TyCon "Token") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyCon "Bool"))))
(DFunDef false "isLabel" ((POr (PCon "TLBrace") (PCon "TDotLBrace") (PCon "TComma") (PCon "TPipe")) (PCons (PCon "TEqual") PWild)) (EVar "True"))
(DFunDef false "isLabel" (PWild PWild) (EVar "False"))
(DTypeSig true "placedIdentifiers" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Tok") (TyCon "NamePlace")))))
(DFunDef false "placedIdentifiers" ((PVar "src")) (EBlock (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoLet false false (PVar "places") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "t") (PVar "place"))) (EIf (EApp (EVar "isIdentifier") (EVar "t")) (EApp (EVar "Some") (EVar "place")) (EVar "None")))) (EApp (EApp (EVar "zip") (EVar "tokens")) (EApp (EVar "namePlaces") (EVar "tokens"))))) (DoExpr (EApp (EApp (EVar "zip") (EApp (EApp (EApp (EVar "identifiersAmong") (EVar "src")) (EVar "tokens")) (EVar "offsets"))) (EVar "places")))))
(DTypeSig true "isUpperName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isUpperName" ((PVar "name")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "charIsUpper")) (EBinOp "|>" (EApp (EVar "stringToChars") (EVar "name")) (EApp (EVar "arrayGet") (ELit (LInt 0))))))
(DTypeSig false "isIdentifier" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isIdentifier" ((POr (PCon "TIdent" PWild) (PCon "TUpper" PWild))) (EVar "True"))
(DFunDef false "isIdentifier" (PWild) (EVar "False"))
(DTypeSig false "statement" (TyCon "Frame"))
(DFunDef false "statement" () (EApp (EVar "insideOf") (EVar "PlaceValue")))
(DTypeSig false "insideOf" (TyFun (TyCon "NamePlace") (TyCon "Frame")))
(DFunDef false "insideOf" ((PVar "place")) (ERecordCreate "Frame" ((fa "frStart" (EVar "place")) (fa "frNow" (EVar "place")) (fa "frEqual" (EVar "PlaceValue")) (fa "frBrace" (EVar "False")))))
(DTypeSig false "after" (TyFun (TyCon "Token") (TyFun (TyCon "Frame") (TyFun (TyApp (TyCon "List") (TyCon "Frame")) (TyTuple (TyCon "Frame") (TyApp (TyCon "List") (TyCon "Frame")))))))
(DFunDef false "after" ((PVar "t") (PVar "frame") (PVar "outer")) (EBlock (DoLet false false (PVar "start") (EFieldAccess (EVar "frame") "frStart")) (DoLet false false (PVar "now") (EFieldAccess (EVar "frame") "frNow")) (DoLet false false (PVar "equal") (EFieldAccess (EVar "frame") "frEqual")) (DoLet false true (PVar "reach") (ELam ((PVar "place")) (ETuple (ERecordUpdate (EVar "frame") ((fa "frNow" (EVar "place")))) (EVar "outer")))) (DoLet false true (PVar "declare") (ELam ((PVar "leads")) (ETuple (ERecordUpdate (EVar "frame") ((fa "frNow" (EVar "PlaceTypeHead")) (fa "frEqual" (EVar "leads")))) (EVar "outer")))) (DoExpr (EMatch (EVar "t") (arm (POr (PCon "TLParen") (PCon "TLBracket") (PCon "TLBracketTight") (PCon "TLArray")) () (ETuple (EApp (EVar "insideOf") (EVar "now")) (EBinOp "::" (EVar "frame") (EVar "outer")))) (arm (PCon "TInterpOpen" PWild) () (ETuple (EVar "statement") (EBinOp "::" (EVar "frame") (EVar "outer")))) (arm (POr (PCon "TLBrace") (PCon "TDotLBrace")) () (ETuple (ERecordUpdate (EApp (EVar "insideOf") (EApp (EVar "bracedPlace") (EVar "now"))) ((fa "frBrace" (EVar "True")))) (EBinOp "::" (EVar "frame") (EVar "outer")))) (arm (PCon "TIndent") () (ETuple (ERecordUpdate (EApp (EVar "insideOf") (EVar "now")) ((fa "frEqual" (EVar "equal")))) (EBinOp "::" (EVar "frame") (EVar "outer")))) (arm (POr (PCon "TRParen") (PCon "TRBracket") (PCon "TRArray") (PCon "TRBrace") (PCon "TInterpEnd" PWild) (PCon "TDedent")) () (EMatch (EVar "outer") (arm (PCons (PVar "enclosing") (PVar "rest")) () (ETuple (EVar "enclosing") (EVar "rest"))) (arm (PList) () (ETuple (EVar "statement") (EListLit))))) (arm (PCon "TNewline") ((GBool (EApp (EVar "isEmpty") (EVar "outer")))) (ETuple (EVar "statement") (EListLit))) (arm (POr (PCon "TNewline") (PCon "TComma")) () (EApp (EVar "reach") (EVar "start"))) (arm (POr (PCon "TData") (PCon "TNewtype")) () (EApp (EVar "declare") (EVar "PlaceConstructor"))) (arm (PCon "TType") () (EApp (EVar "declare") (EVar "PlaceType"))) (arm (POr (PCon "TInterface") (PCon "TImpl") (PCon "TRequires") (PCon "TDeriving") (PCon "TEffect") (PCon "TColon")) () (EApp (EVar "reach") (EVar "PlaceType"))) (arm (PCon "TImport") () (EApp (EVar "reach") (EVar "PlaceImport"))) (arm (POr (PCon "TWhere") (PCon "TLArrow")) () (EApp (EVar "reach") (EVar "PlaceValue"))) (arm (PCon "TEqual") () (ETuple (ERecordUpdate (EApp (EVar "insideOf") (EVar "equal")) ((fa "frBrace" (EFieldAccess (EVar "frame") "frBrace")))) (EVar "outer"))) (arm (PCon "TUpper" PWild) ((GBool (EBinOp "==" (EVar "now") (EVar "PlaceConstructor")))) (EApp (EVar "reach") (EVar "PlaceType"))) (arm (PCon "TPipe") ((GBool (EBinOp "==" (EVar "start") (EVar "PlaceConstructor")))) (EApp (EVar "reach") (EVar "PlaceConstructor"))) (arm PWild () (ETuple (EVar "frame") (EVar "outer")))))))
(DTypeSig false "bracedPlace" (TyFun (TyCon "NamePlace") (TyCon "NamePlace")))
(DFunDef false "bracedPlace" ((POr (PCon "PlaceConstructor") (PCon "PlaceType"))) (EVar "PlaceField"))
(DFunDef false "bracedPlace" ((PVar "now")) (EVar "now"))
# MARK
(DUse false (UseGroup ("array") ((mem "get" false "arrayGet"))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "reverse" false) (mem "zip" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" false) (mem "identifiersAmong" false))))
(DData Public "NamePlace" () ((variant "PlaceValue" (ConPos)) (variant "PlaceType" (ConPos)) (variant "PlaceTypeHead" (ConPos)) (variant "PlaceConstructor" (ConPos)) (variant "PlaceField" (ConPos)) (variant "PlaceImport" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NamePlace")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PlaceValue") (PCon "PlaceValue")) () (EVar "True")) (arm (PTuple (PCon "PlaceType") (PCon "PlaceType")) () (EVar "True")) (arm (PTuple (PCon "PlaceTypeHead") (PCon "PlaceTypeHead")) () (EVar "True")) (arm (PTuple (PCon "PlaceConstructor") (PCon "PlaceConstructor")) () (EVar "True")) (arm (PTuple (PCon "PlaceField") (PCon "PlaceField")) () (EVar "True")) (arm (PTuple (PCon "PlaceImport") (PCon "PlaceImport")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NamePlace")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "PlaceValue") () (ELit (LString "PlaceValue"))) (arm (PCon "PlaceType") () (ELit (LString "PlaceType"))) (arm (PCon "PlaceTypeHead") () (ELit (LString "PlaceTypeHead"))) (arm (PCon "PlaceConstructor") () (ELit (LString "PlaceConstructor"))) (arm (PCon "PlaceField") () (ELit (LString "PlaceField"))) (arm (PCon "PlaceImport") () (ELit (LString "PlaceImport")))))))
(DData Private "Frame" () ((variant "Frame" (ConNamed (field "frStart" (TyCon "NamePlace")) (field "frNow" (TyCon "NamePlace")) (field "frEqual" (TyCon "NamePlace")) (field "frBrace" (TyCon "Bool"))))) ())
(DTypeSig true "placeAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "NamePlace")))))
(DFunDef false "placeAt" ((PVar "at") (PVar "tokens") (PVar "offsets")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "zip") (EVar "offsets")) (EApp (EVar "namePlaces") (EVar "tokens"))) (EApp (EVar "findMap") (ELam ((PTuple (PTuple (PVar "start") (PVar "end")) (PVar "place"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "start") (EVar "at")) (EBinOp ">" (EVar "end") (EVar "start"))) (EApp (EVar "Some") (EVar "place")) (EVar "None"))))) (EApp (EVar "optionOr") (EVar "PlaceValue"))))
(DTypeSig true "namePlaces" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyCon "NamePlace"))))
(DFunDef false "namePlaces" ((PVar "tokens")) (ELetGroup ((lgb "go" (clause (PWild PWild PWild (PVar "places") (PList)) (EApp (EVar "reverse") (EVar "places"))) (clause ((PVar "frame") (PVar "outer") (PVar "before") (PVar "places") (PCons (PVar "t") (PVar "ts"))) (EBlock (DoLet false false (PVar "place") (EIf (EBinOp "&&" (EFieldAccess (EVar "frame") "frBrace") (EApp (EApp (EVar "isLabel") (EVar "before")) (EVar "ts"))) (EVar "PlaceField") (EFieldAccess (EVar "frame") "frNow"))) (DoLet false false (PTuple (PVar "frame2") (PVar "outer2")) (EApp (EApp (EApp (EVar "after") (EVar "t")) (EVar "frame")) (EVar "outer"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "frame2")) (EVar "outer2")) (EVar "t")) (EBinOp "::" (EVar "place") (EVar "places"))) (EVar "ts"))))))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "statement")) (EListLit)) (EVar "TNewline")) (EListLit)) (EVar "tokens"))))
(DTypeSig false "isLabel" (TyFun (TyCon "Token") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyCon "Bool"))))
(DFunDef false "isLabel" ((POr (PCon "TLBrace") (PCon "TDotLBrace") (PCon "TComma") (PCon "TPipe")) (PCons (PCon "TEqual") PWild)) (EVar "True"))
(DFunDef false "isLabel" (PWild PWild) (EVar "False"))
(DTypeSig true "placedIdentifiers" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Tok") (TyCon "NamePlace")))))
(DFunDef false "placedIdentifiers" ((PVar "src")) (EBlock (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoLet false false (PVar "places") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "t") (PVar "place"))) (EIf (EApp (EVar "isIdentifier") (EVar "t")) (EApp (EVar "Some") (EVar "place")) (EVar "None")))) (EApp (EApp (EVar "zip") (EVar "tokens")) (EApp (EVar "namePlaces") (EVar "tokens"))))) (DoExpr (EApp (EApp (EVar "zip") (EApp (EApp (EApp (EVar "identifiersAmong") (EVar "src")) (EVar "tokens")) (EVar "offsets"))) (EVar "places")))))
(DTypeSig true "isUpperName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isUpperName" ((PVar "name")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "charIsUpper")) (EBinOp "|>" (EApp (EVar "stringToChars") (EVar "name")) (EApp (EVar "arrayGet") (ELit (LInt 0))))))
(DTypeSig false "isIdentifier" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isIdentifier" ((POr (PCon "TIdent" PWild) (PCon "TUpper" PWild))) (EVar "True"))
(DFunDef false "isIdentifier" (PWild) (EVar "False"))
(DTypeSig false "statement" (TyCon "Frame"))
(DFunDef false "statement" () (EApp (EVar "insideOf") (EVar "PlaceValue")))
(DTypeSig false "insideOf" (TyFun (TyCon "NamePlace") (TyCon "Frame")))
(DFunDef false "insideOf" ((PVar "place")) (ERecordCreate "Frame" ((fa "frStart" (EVar "place")) (fa "frNow" (EVar "place")) (fa "frEqual" (EVar "PlaceValue")) (fa "frBrace" (EVar "False")))))
(DTypeSig false "after" (TyFun (TyCon "Token") (TyFun (TyCon "Frame") (TyFun (TyApp (TyCon "List") (TyCon "Frame")) (TyTuple (TyCon "Frame") (TyApp (TyCon "List") (TyCon "Frame")))))))
(DFunDef false "after" ((PVar "t") (PVar "frame") (PVar "outer")) (EBlock (DoLet false false (PVar "start") (EFieldAccess (EVar "frame") "frStart")) (DoLet false false (PVar "now") (EFieldAccess (EVar "frame") "frNow")) (DoLet false false (PVar "equal") (EFieldAccess (EVar "frame") "frEqual")) (DoLet false true (PVar "reach") (ELam ((PVar "place")) (ETuple (ERecordUpdate (EVar "frame") ((fa "frNow" (EVar "place")))) (EVar "outer")))) (DoLet false true (PVar "declare") (ELam ((PVar "leads")) (ETuple (ERecordUpdate (EVar "frame") ((fa "frNow" (EVar "PlaceTypeHead")) (fa "frEqual" (EVar "leads")))) (EVar "outer")))) (DoExpr (EMatch (EVar "t") (arm (POr (PCon "TLParen") (PCon "TLBracket") (PCon "TLBracketTight") (PCon "TLArray")) () (ETuple (EApp (EVar "insideOf") (EVar "now")) (EBinOp "::" (EVar "frame") (EVar "outer")))) (arm (PCon "TInterpOpen" PWild) () (ETuple (EVar "statement") (EBinOp "::" (EVar "frame") (EVar "outer")))) (arm (POr (PCon "TLBrace") (PCon "TDotLBrace")) () (ETuple (ERecordUpdate (EApp (EVar "insideOf") (EApp (EVar "bracedPlace") (EVar "now"))) ((fa "frBrace" (EVar "True")))) (EBinOp "::" (EVar "frame") (EVar "outer")))) (arm (PCon "TIndent") () (ETuple (ERecordUpdate (EApp (EVar "insideOf") (EVar "now")) ((fa "frEqual" (EVar "equal")))) (EBinOp "::" (EVar "frame") (EVar "outer")))) (arm (POr (PCon "TRParen") (PCon "TRBracket") (PCon "TRArray") (PCon "TRBrace") (PCon "TInterpEnd" PWild) (PCon "TDedent")) () (EMatch (EVar "outer") (arm (PCons (PVar "enclosing") (PVar "rest")) () (ETuple (EVar "enclosing") (EVar "rest"))) (arm (PList) () (ETuple (EVar "statement") (EListLit))))) (arm (PCon "TNewline") ((GBool (EApp (EMethodRef "isEmpty") (EVar "outer")))) (ETuple (EVar "statement") (EListLit))) (arm (POr (PCon "TNewline") (PCon "TComma")) () (EApp (EVar "reach") (EVar "start"))) (arm (POr (PCon "TData") (PCon "TNewtype")) () (EApp (EVar "declare") (EVar "PlaceConstructor"))) (arm (PCon "TType") () (EApp (EVar "declare") (EVar "PlaceType"))) (arm (POr (PCon "TInterface") (PCon "TImpl") (PCon "TRequires") (PCon "TDeriving") (PCon "TEffect") (PCon "TColon")) () (EApp (EVar "reach") (EVar "PlaceType"))) (arm (PCon "TImport") () (EApp (EVar "reach") (EVar "PlaceImport"))) (arm (POr (PCon "TWhere") (PCon "TLArrow")) () (EApp (EVar "reach") (EVar "PlaceValue"))) (arm (PCon "TEqual") () (ETuple (ERecordUpdate (EApp (EVar "insideOf") (EVar "equal")) ((fa "frBrace" (EFieldAccess (EVar "frame") "frBrace")))) (EVar "outer"))) (arm (PCon "TUpper" PWild) ((GBool (EBinOp "==" (EVar "now") (EVar "PlaceConstructor")))) (EApp (EVar "reach") (EVar "PlaceType"))) (arm (PCon "TPipe") ((GBool (EBinOp "==" (EVar "start") (EVar "PlaceConstructor")))) (EApp (EVar "reach") (EVar "PlaceConstructor"))) (arm PWild () (ETuple (EVar "frame") (EVar "outer")))))))
(DTypeSig false "bracedPlace" (TyFun (TyCon "NamePlace") (TyCon "NamePlace")))
(DFunDef false "bracedPlace" ((POr (PCon "PlaceConstructor") (PCon "PlaceType"))) (EVar "PlaceField"))
(DFunDef false "bracedPlace" ((PVar "now")) (EVar "now"))
