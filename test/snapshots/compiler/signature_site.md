# META
source_lines=282
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/signature_site.mdk — which application the cursor is in, and at which
-- argument, from the tokens before it, so that a call in the middle of being written is
-- one too.

import frontend.lexer.{
  Token(..), collectComments, commentCol, commentLine, commentText,
  tokenizeWithOffsetPairs
}
import list.{drop, dropWhile, head, last, takeWhile, zip}
import string.{contains, split}
import support.source_index.{indexSource, offsetToSourcePosition}
import tools.name_places.{NamePlace(..), placeAt}

{- | What is applied, from one offset up to another, and the number of the argument the
   cursor is at, from 0. -}
public export data CallSite = {
  caFrom : Int,
  caTo : Int,
  caArgument : Int,
} deriving (Eq, Debug)

-- What is being read between two brackets, or at one indentation: the operands of the
-- application that is open there, the last first.
data Frame = {
  frOperands : List Operand,
  -- whether what comes next is more of the last operand
  frJoins : Bool,
  -- whether the bracket is more of the operand before it: the fields of a constructor, an
  -- index
  frInside : Bool,
  -- whether a line below that is further in goes on with the application
  frGoesOn : Bool,
  -- where the bracket opens
  frAt : Int,
  frKind : FrameKind,
}

data FrameKind = Whole | Bracket | Below | Continued deriving (Eq)

type Lexeme = (Token, (Int, Int))

data Operand = { opFrom : Int, opTo : Int, opNames : Bool, opUpper : Bool }

{- | The innermost application the offset [cursor] of [src] is among the arguments of.

   > callSiteAt "a = f x (g y )\n" 13
   Some (CallSite { caFrom = 9, caTo = 10, caArgument = 1 })

   > callSiteAt "a = f x (g y )\n" 10
   Some (CallSite { caFrom = 4, caTo = 5, caArgument = 1 })

   > callSiteAt "a = f x + \n" 10
   None -}
export
callSiteAt : String -> Int -> Option CallSite
callSiteAt src cursor =
  if inComment src cursor then
    None
  else
    let text = withName src cursor
    let (tokens, offsets) = tokenizeWithOffsetPairs text
    let lexemes = piecesOf (stringToChars text) (zip tokens offsets)
    let last = if text == src then cursor - 1 else cursor
    let before = takeWhile ((_, (start, _)) => start <= last) lexemes
    let frames = fold step [frameOf Whole 0 False] before
    let isUse call =
      placeAt call.caFrom tokens offsets == PlaceValue
        && not (any (isDefined lexemes) (headsOf frames))
    match siteIn cursor frames
      Some call if isUse call => Some call
      _ => None

-- [src] with a name at the cursor where a space or an opening bracket is before it, so
-- that the layout there is that of the argument to come.
withName : String -> Int -> String
withName src cursor =
  let before = stringSlice (max 0 (cursor - 1)) cursor src
  if contains before " \t\n([,{" then
    stringConcat [
      stringSlice 0 cursor src,
      "x",
      stringSlice cursor (stringLength src) src,
    ]
  else
    src

-- The lexemes with each text after an interpolation from its `}` on: the lexer gives
-- the place of what ends it alone.
piecesOf : Array Char -> List Lexeme -> List Lexeme
piecesOf chars lexemes = go 0 lexemes
  where
    go _ [] = []
    go from ((token, (start, end)) :: rest) = match token
      TInterpMid _ | TInterpEnd _ =>
        (token, (min start (1 + braceFrom from), end)) :: go end rest
      _ => (token, (start, end)) :: go end rest
    braceFrom i =
      if i >= arrayLength chars || arrayGetUnsafe i chars == '}' then
        i
      else
        braceFrom (i + 1)

-- Where the application of each open frame starts.
headsOf : List Frame -> List Int
headsOf = filterMap (frame => map (o => o.opFrom) (last frame.frOperands))

frameOf : FrameKind -> Int -> Bool -> Frame
frameOf kind at inside = Frame {
  frOperands = [],
  frJoins = False,
  frInside = inside,
  frGoesOn = True,
  frAt = at,
  frKind = kind,
}

siteIn : Int -> List Frame -> Option CallSite
siteIn _ [] = None
siteIn cursor (frame :: outer) =
  let touched = match frame.frOperands
    operand :: _ => frame.frJoins || cursor <= operand.opTo
    [] => False
  let done = if touched then 1 else 0
  orElse (callOf (drop done frame.frOperands)) (if frame.frKind == Whole then
    None
  else
    around frame outer)

-- The call that the bracket [frame] is of is an argument of.
around : Frame -> List Frame -> Option CallSite
around _ [] = None
around frame (parent :: outer) =
  let done = if frame.frInside then 1 else 0
  orElse (callOf (drop done parent.frOperands)) (if parent.frKind == Whole then
    None
  else
    around parent outer)

-- The call whose head is the first of [operands], which are the last first.
callOf : List Operand -> Option CallSite
callOf operands = do
  head <- last operands
  if head.opNames then
    Some CallSite {
      caFrom = head.opFrom,
      caTo = head.opTo,
      caArgument = length operands - 1,
    }
  else
    None

-- The frames after one more token, the innermost first.
step : List Frame -> Lexeme -> List Frame
step [] _ = []
step (frames@(frame :: outer)) (token, (start, end)) = match token
  TIdent _ => operand frame outer start end LowerName
  TUpper _ => operand frame outer start end UpperName
  TInt _ _ | TWideInt _ _ _ | TFloat _ | TString _ | TChar _ | TByte _ | TBool _ | TUnderscore =>
    operand frame outer start end NotName
  TDot => { frame | frJoins = not (isEmpty frame.frOperands) } :: outer
  TLParen | TLBracket | TLArray => opened start frames False
  TLBracketTight | TDotLBrace => opened start frames True
  TLBrace => match frame.frOperands
    (Operand { opUpper = True, ... }) :: _ => opened start frames True
    _ => opened start frames False
  TInterpOpen _ => opened start frames False
  TInterpMid _ => cleared frame :: outer
  TRParen | TRBracket | TRBrace | TRArray | TInterpEnd _ => closed end frames
  -- what a dereference or a tight minus is of is an operand all the same
  TBang | TMinusTight => frames
  TIndent =>
    if isEmpty frame.frOperands || not frame.frGoesOn then
      frameOf Below start False :: frames
    else
      frameOf Continued start False :: frames
  TDedent => match outer
    parent :: rest if frame.frKind == Below || frame.frKind == Continued =>
      cleared parent :: rest
    _ => frames
  TNewline => cleared frame :: outer
  TMatch => { cleared frame | frGoesOn = False } :: outer
  _ => cleared frame :: outer

cleared : Frame -> Frame
cleared frame = { frame | frOperands = [], frJoins = False, frGoesOn = True }

-- What the token an operand ends in is.
data OperandKind = NotName | LowerName | UpperName deriving (Eq)

-- The frame with one more operand, or more of its last.
operand : Frame -> List Frame -> Int -> Int -> OperandKind -> List Frame
operand frame outer start end kind = match frame.frOperands
  before :: rest if frame.frJoins =>
    { frame |
        frOperands =
          { before | opTo = end, opUpper = kind == UpperName } :: rest,
        frJoins = False,
      }
      :: outer
  before =>
    let made = Operand {
      opFrom = start,
      opTo = end,
      opNames = kind /= NotName,
      opUpper = kind == UpperName,
    }
    { frame | frOperands = made :: before, frJoins = False } :: outer

-- The frames in a bracket that opens at [start].
opened : Int -> List Frame -> Bool -> List Frame
opened start frames inside =
  let holds = any (frame => not (isEmpty frame.frOperands)) (head frames)
  frameOf Bracket start (inside && holds) :: frames

-- The frames after the bracket that closes at [end].  The indentations it holds end
-- with it.
closed : Int -> List Frame -> List Frame
closed end frames =
  match dropWhile (f => f.frKind /= Bracket && f.frKind /= Whole) frames
    (Frame { frKind = Bracket, frAt = start, frInside = inside, ... }) :: parent :: outer =>
      match parent.frOperands
        before :: rest if inside =>
          { parent | frOperands = { before | opTo = end } :: rest } :: outer
        operands =>
          operand { parent | frJoins = False } outer start end LowerName
    rest => rest

-- Whether what stands at the offset [at] is the head of a definition or among the
-- parameters of a lambda or an arm: an `=` or a `=>` follows its application.  After a
-- guard's `|` or `if`, or an operator, it is a condition.
isDefined : List Lexeme -> Int -> Bool
isDefined lexemes at =
  let (before, after) = splitAtOffset at lexemes
  let isCondition = match before
    (t, _) :: _ => startsCondition t
    [] => False
  not isCondition && leadsToBody 0 (map fst after)

splitAtOffset : Int -> List Lexeme -> (List Lexeme, List Lexeme)
splitAtOffset at lexemes = go [] lexemes
  where
    go before ((lexeme@(_, (start, _))) :: rest)
      | start < at = go (lexeme :: before) rest
    go before rest = (before, rest)

startsCondition : Token -> Bool
startsCondition (TPipe | TIf | TLArrow | TAnd | TOr | TPlusPlus) = True
startsCondition (TEqEq | TNeq | TBangEq | TLt | TGt | TLeq | TGeq) = True
startsCondition (TPlus | TMinus | TStar | TSlash | TMod) = True
startsCondition _ = False

leadsToBody : Int -> List Token -> Bool
leadsToBody _ [] = False
leadsToBody depth (t :: rest) = match t
  TLParen | TLBracket | TLBracketTight | TLBrace | TLArray =>
    leadsToBody (depth + 1) rest
  TRParen | TRBracket | TRBrace | TRArray =>
    depth > 0 && leadsToBody (depth - 1) rest
  _ if depth > 0 => leadsToBody depth rest
  TEqual | TFatArrow => True
  TNewline | TIndent | TDedent | TComma | TPipeRight => False
  TInterpMid _ | TInterpEnd _ => False
  _ => leadsToBody depth rest

inComment : String -> Int -> Bool
inComment src cursor = match offsetToSourcePosition (indexSource src) cursor
  None => False
  Some (line, col) =>
    any
      (c =>
        let text = commentText c
        let rows = split "\n" text
        let first = commentLine c
        let end = first + length rows - 1
        let endCol =
          (if end == first then commentCol c else 0)
            + stringLength (optionOr "" (last rows))
        let isLine = stringSlice 0 2 text == "--"
        (line > first || line == first && col > commentCol c)
          && (line < end
            || line == end && (col < endCol || isLine && col <= endCol)))
      (collectComments src)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "collectComments" false) (mem "commentCol" false) (mem "commentLine" false) (mem "commentText" false) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "dropWhile" false) (mem "head" false) (mem "last" false) (mem "takeWhile" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "split" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false) (mem "offsetToSourcePosition" false))))
(DUse false (UseGroup ("tools" "name_places") ((mem "NamePlace" true) (mem "placeAt" false))))
(DData Public "CallSite" () ((variant "CallSite" (ConNamed (field "caFrom" (TyCon "Int")) (field "caTo" (TyCon "Int")) (field "caArgument" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "CallSite")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "CallSite" ((rf "caFrom" (PVar "$der$a0")) (rf "caTo" (PVar "$der$a1")) (rf "caArgument" (PVar "$der$a2"))) false) (PRec "CallSite" ((rf "caFrom" (PVar "$der$b0")) (rf "caTo" (PVar "$der$b1")) (rf "caArgument" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "CallSite")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "CallSite" ((rf "caFrom" (PVar "$der$a0")) (rf "caTo" (PVar "$der$a1")) (rf "caArgument" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "CallSite {")) (ELit (LString " caFrom = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", caTo = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", caArgument = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Private "Frame" () ((variant "Frame" (ConNamed (field "frOperands" (TyApp (TyCon "List") (TyCon "Operand"))) (field "frJoins" (TyCon "Bool")) (field "frInside" (TyCon "Bool")) (field "frGoesOn" (TyCon "Bool")) (field "frAt" (TyCon "Int")) (field "frKind" (TyCon "FrameKind"))))) ())
(DData Private "FrameKind" () ((variant "Whole" (ConPos)) (variant "Bracket" (ConPos)) (variant "Below" (ConPos)) (variant "Continued" (ConPos))) ())
(DImpl true "Eq" ((TyCon "FrameKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Whole") (PCon "Whole")) () (EVar "True")) (arm (PTuple (PCon "Bracket") (PCon "Bracket")) () (EVar "True")) (arm (PTuple (PCon "Below") (PCon "Below")) () (EVar "True")) (arm (PTuple (PCon "Continued") (PCon "Continued")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeAlias false "Lexeme" () (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DData Private "Operand" () ((variant "Operand" (ConNamed (field "opFrom" (TyCon "Int")) (field "opTo" (TyCon "Int")) (field "opNames" (TyCon "Bool")) (field "opUpper" (TyCon "Bool"))))) ())
(DTypeSig true "callSiteAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "CallSite")))))
(DFunDef false "callSiteAt" ((PVar "src") (PVar "cursor")) (EIf (EApp (EApp (EVar "inComment") (EVar "src")) (EVar "cursor")) (EVar "None") (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "withName") (EVar "src")) (EVar "cursor"))) (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "text"))) (DoLet false false (PVar "lexemes") (EApp (EApp (EVar "piecesOf") (EApp (EVar "stringToChars") (EVar "text"))) (EApp (EApp (EVar "zip") (EVar "tokens")) (EVar "offsets")))) (DoLet false false (PVar "last") (EIf (EBinOp "==" (EVar "text") (EVar "src")) (EBinOp "-" (EVar "cursor") (ELit (LInt 1))) (EVar "cursor"))) (DoLet false false (PVar "before") (EApp (EApp (EVar "takeWhile") (ELam ((PTuple PWild (PTuple (PVar "start") PWild))) (EBinOp "<=" (EVar "start") (EVar "last")))) (EVar "lexemes"))) (DoLet false false (PVar "frames") (EApp (EApp (EApp (EVar "fold") (EVar "step")) (EListLit (EApp (EApp (EApp (EVar "frameOf") (EVar "Whole")) (ELit (LInt 0))) (EVar "False")))) (EVar "before"))) (DoLet false true (PVar "isUse") (ELam ((PVar "call")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EApp (EVar "placeAt") (EFieldAccess (EVar "call") "caFrom")) (EVar "tokens")) (EVar "offsets")) (EVar "PlaceValue")) (EApp (EVar "not") (EApp (EApp (EVar "any") (EApp (EVar "isDefined") (EVar "lexemes"))) (EApp (EVar "headsOf") (EVar "frames"))))))) (DoExpr (EMatch (EApp (EApp (EVar "siteIn") (EVar "cursor")) (EVar "frames")) (arm (PCon "Some" (PVar "call")) ((GBool (EApp (EVar "isUse") (EVar "call")))) (EApp (EVar "Some") (EVar "call"))) (arm PWild () (EVar "None")))))))
(DTypeSig false "withName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "withName" ((PVar "src") (PVar "cursor")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EApp (EVar "max") (ELit (LInt 0))) (EBinOp "-" (EVar "cursor") (ELit (LInt 1))))) (EVar "cursor")) (EVar "src"))) (DoExpr (EIf (EApp (EApp (EVar "contains") (EVar "before")) (ELit (LString " \t\n([,{"))) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "cursor")) (EVar "src")) (ELit (LString "x")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "cursor")) (EApp (EVar "stringLength") (EVar "src"))) (EVar "src")))) (EVar "src")))))
(DTypeSig false "piecesOf" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Lexeme")) (TyApp (TyCon "List") (TyCon "Lexeme")))))
(DFunDef false "piecesOf" ((PVar "chars") (PVar "lexemes")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "from") (PCons (PTuple (PVar "token") (PTuple (PVar "start") (PVar "end"))) (PVar "rest"))) (EMatch (EVar "token") (arm (POr (PCon "TInterpMid" PWild) (PCon "TInterpEnd" PWild)) () (EBinOp "::" (ETuple (EVar "token") (ETuple (EApp (EApp (EVar "min") (EVar "start")) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "braceFrom") (EVar "from")))) (EVar "end"))) (EApp (EApp (EVar "go") (EVar "end")) (EVar "rest")))) (arm PWild () (EBinOp "::" (ETuple (EVar "token") (ETuple (EVar "start") (EVar "end"))) (EApp (EApp (EVar "go") (EVar "end")) (EVar "rest"))))))) (lgb "braceFrom" (clause ((PVar "i")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")) (ELit (LChar "}")))) (EVar "i") (EApp (EVar "braceFrom") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "lexemes"))))
(DTypeSig false "headsOf" (TyFun (TyApp (TyCon "List") (TyCon "Frame")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "headsOf" () (EApp (EVar "filterMap") (ELam ((PVar "frame")) (EApp (EApp (EVar "map") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "opFrom"))) (EApp (EVar "last") (EFieldAccess (EVar "frame") "frOperands"))))))
(DTypeSig false "frameOf" (TyFun (TyCon "FrameKind") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Frame")))))
(DFunDef false "frameOf" ((PVar "kind") (PVar "at") (PVar "inside")) (ERecordCreate "Frame" ((fa "frOperands" (EListLit)) (fa "frJoins" (EVar "False")) (fa "frInside" (EVar "inside")) (fa "frGoesOn" (EVar "True")) (fa "frAt" (EVar "at")) (fa "frKind" (EVar "kind")))))
(DTypeSig false "siteIn" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Frame")) (TyApp (TyCon "Option") (TyCon "CallSite")))))
(DFunDef false "siteIn" (PWild (PList)) (EVar "None"))
(DFunDef false "siteIn" ((PVar "cursor") (PCons (PVar "frame") (PVar "outer"))) (EBlock (DoLet false false (PVar "touched") (EMatch (EFieldAccess (EVar "frame") "frOperands") (arm (PCons (PVar "operand") PWild) () (EBinOp "||" (EFieldAccess (EVar "frame") "frJoins") (EBinOp "<=" (EVar "cursor") (EFieldAccess (EVar "operand") "opTo")))) (arm (PList) () (EVar "False")))) (DoLet false false (PVar "done") (EIf (EVar "touched") (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "orElse") (EApp (EVar "callOf") (EApp (EApp (EVar "drop") (EVar "done")) (EFieldAccess (EVar "frame") "frOperands")))) (EIf (EBinOp "==" (EFieldAccess (EVar "frame") "frKind") (EVar "Whole")) (EVar "None") (EApp (EApp (EVar "around") (EVar "frame")) (EVar "outer")))))))
(DTypeSig false "around" (TyFun (TyCon "Frame") (TyFun (TyApp (TyCon "List") (TyCon "Frame")) (TyApp (TyCon "Option") (TyCon "CallSite")))))
(DFunDef false "around" (PWild (PList)) (EVar "None"))
(DFunDef false "around" ((PVar "frame") (PCons (PVar "parent") (PVar "outer"))) (EBlock (DoLet false false (PVar "done") (EIf (EFieldAccess (EVar "frame") "frInside") (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "orElse") (EApp (EVar "callOf") (EApp (EApp (EVar "drop") (EVar "done")) (EFieldAccess (EVar "parent") "frOperands")))) (EIf (EBinOp "==" (EFieldAccess (EVar "parent") "frKind") (EVar "Whole")) (EVar "None") (EApp (EApp (EVar "around") (EVar "parent")) (EVar "outer")))))))
(DTypeSig false "callOf" (TyFun (TyApp (TyCon "List") (TyCon "Operand")) (TyApp (TyCon "Option") (TyCon "CallSite"))))
(DFunDef false "callOf" ((PVar "operands")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "last") (EVar "operands"))) (ELam ((PVar "head")) (EIf (EFieldAccess (EVar "head") "opNames") (EApp (EVar "Some") (ERecordCreate "CallSite" ((fa "caFrom" (EFieldAccess (EVar "head") "opFrom")) (fa "caTo" (EFieldAccess (EVar "head") "opTo")) (fa "caArgument" (EBinOp "-" (EApp (EVar "length") (EVar "operands")) (ELit (LInt 1))))))) (EVar "None")))))
(DTypeSig false "step" (TyFun (TyApp (TyCon "List") (TyCon "Frame")) (TyFun (TyCon "Lexeme") (TyApp (TyCon "List") (TyCon "Frame")))))
(DFunDef false "step" ((PList) PWild) (EListLit))
(DFunDef false "step" ((PAs "frames" (PCons (PVar "frame") (PVar "outer"))) (PTuple (PVar "token") (PTuple (PVar "start") (PVar "end")))) (EMatch (EVar "token") (arm (PCon "TIdent" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "operand") (EVar "frame")) (EVar "outer")) (EVar "start")) (EVar "end")) (EVar "LowerName"))) (arm (PCon "TUpper" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "operand") (EVar "frame")) (EVar "outer")) (EVar "start")) (EVar "end")) (EVar "UpperName"))) (arm (POr (PCon "TInt" PWild PWild) (PCon "TWideInt" PWild PWild PWild) (PCon "TFloat" PWild) (PCon "TString" PWild) (PCon "TChar" PWild) (PCon "TByte" PWild) (PCon "TBool" PWild) (PCon "TUnderscore")) () (EApp (EApp (EApp (EApp (EApp (EVar "operand") (EVar "frame")) (EVar "outer")) (EVar "start")) (EVar "end")) (EVar "NotName"))) (arm (PCon "TDot") () (EBinOp "::" (ERecordUpdate (EVar "frame") ((fa "frJoins" (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "frame") "frOperands")))))) (EVar "outer"))) (arm (POr (PCon "TLParen") (PCon "TLBracket") (PCon "TLArray")) () (EApp (EApp (EApp (EVar "opened") (EVar "start")) (EVar "frames")) (EVar "False"))) (arm (POr (PCon "TLBracketTight") (PCon "TDotLBrace")) () (EApp (EApp (EApp (EVar "opened") (EVar "start")) (EVar "frames")) (EVar "True"))) (arm (PCon "TLBrace") () (EMatch (EFieldAccess (EVar "frame") "frOperands") (arm (PCons (PRec "Operand" ((rf "opUpper" (PCon "True"))) true) PWild) () (EApp (EApp (EApp (EVar "opened") (EVar "start")) (EVar "frames")) (EVar "True"))) (arm PWild () (EApp (EApp (EApp (EVar "opened") (EVar "start")) (EVar "frames")) (EVar "False"))))) (arm (PCon "TInterpOpen" PWild) () (EApp (EApp (EApp (EVar "opened") (EVar "start")) (EVar "frames")) (EVar "False"))) (arm (PCon "TInterpMid" PWild) () (EBinOp "::" (EApp (EVar "cleared") (EVar "frame")) (EVar "outer"))) (arm (POr (PCon "TRParen") (PCon "TRBracket") (PCon "TRBrace") (PCon "TRArray") (PCon "TInterpEnd" PWild)) () (EApp (EApp (EVar "closed") (EVar "end")) (EVar "frames"))) (arm (POr (PCon "TBang") (PCon "TMinusTight")) () (EVar "frames")) (arm (PCon "TIndent") () (EIf (EBinOp "||" (EApp (EVar "isEmpty") (EFieldAccess (EVar "frame") "frOperands")) (EApp (EVar "not") (EFieldAccess (EVar "frame") "frGoesOn"))) (EBinOp "::" (EApp (EApp (EApp (EVar "frameOf") (EVar "Below")) (EVar "start")) (EVar "False")) (EVar "frames")) (EBinOp "::" (EApp (EApp (EApp (EVar "frameOf") (EVar "Continued")) (EVar "start")) (EVar "False")) (EVar "frames")))) (arm (PCon "TDedent") () (EMatch (EVar "outer") (arm (PCons (PVar "parent") (PVar "rest")) ((GBool (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "frame") "frKind") (EVar "Below")) (EBinOp "==" (EFieldAccess (EVar "frame") "frKind") (EVar "Continued"))))) (EBinOp "::" (EApp (EVar "cleared") (EVar "parent")) (EVar "rest"))) (arm PWild () (EVar "frames")))) (arm (PCon "TNewline") () (EBinOp "::" (EApp (EVar "cleared") (EVar "frame")) (EVar "outer"))) (arm (PCon "TMatch") () (EBinOp "::" (ERecordUpdate (EApp (EVar "cleared") (EVar "frame")) ((fa "frGoesOn" (EVar "False")))) (EVar "outer"))) (arm PWild () (EBinOp "::" (EApp (EVar "cleared") (EVar "frame")) (EVar "outer")))))
(DTypeSig false "cleared" (TyFun (TyCon "Frame") (TyCon "Frame")))
(DFunDef false "cleared" ((PVar "frame")) (ERecordUpdate (EVar "frame") ((fa "frOperands" (EListLit)) (fa "frJoins" (EVar "False")) (fa "frGoesOn" (EVar "True")))))
(DData Private "OperandKind" () ((variant "NotName" (ConPos)) (variant "LowerName" (ConPos)) (variant "UpperName" (ConPos))) ())
(DImpl true "Eq" ((TyCon "OperandKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NotName") (PCon "NotName")) () (EVar "True")) (arm (PTuple (PCon "LowerName") (PCon "LowerName")) () (EVar "True")) (arm (PTuple (PCon "UpperName") (PCon "UpperName")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "operand" (TyFun (TyCon "Frame") (TyFun (TyApp (TyCon "List") (TyCon "Frame")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "OperandKind") (TyApp (TyCon "List") (TyCon "Frame"))))))))
(DFunDef false "operand" ((PVar "frame") (PVar "outer") (PVar "start") (PVar "end") (PVar "kind")) (EMatch (EFieldAccess (EVar "frame") "frOperands") (arm (PCons (PVar "before") (PVar "rest")) ((GBool (EFieldAccess (EVar "frame") "frJoins"))) (EBinOp "::" (ERecordUpdate (EVar "frame") ((fa "frOperands" (EBinOp "::" (ERecordUpdate (EVar "before") ((fa "opTo" (EVar "end")) (fa "opUpper" (EBinOp "==" (EVar "kind") (EVar "UpperName"))))) (EVar "rest"))) (fa "frJoins" (EVar "False")))) (EVar "outer"))) (arm (PVar "before") () (EBlock (DoLet false false (PVar "made") (ERecordCreate "Operand" ((fa "opFrom" (EVar "start")) (fa "opTo" (EVar "end")) (fa "opNames" (EBinOp "/=" (EVar "kind") (EVar "NotName"))) (fa "opUpper" (EBinOp "==" (EVar "kind") (EVar "UpperName")))))) (DoExpr (EBinOp "::" (ERecordUpdate (EVar "frame") ((fa "frOperands" (EBinOp "::" (EVar "made") (EVar "before"))) (fa "frJoins" (EVar "False")))) (EVar "outer")))))))
(DTypeSig false "opened" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Frame")) (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "Frame"))))))
(DFunDef false "opened" ((PVar "start") (PVar "frames") (PVar "inside")) (EBlock (DoLet false false (PVar "holds") (EApp (EApp (EVar "any") (ELam ((PVar "frame")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "frame") "frOperands"))))) (EApp (EVar "head") (EVar "frames")))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "frameOf") (EVar "Bracket")) (EVar "start")) (EBinOp "&&" (EVar "inside") (EVar "holds"))) (EVar "frames")))))
(DTypeSig false "closed" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Frame")) (TyApp (TyCon "List") (TyCon "Frame")))))
(DFunDef false "closed" ((PVar "end") (PVar "frames")) (EMatch (EApp (EApp (EVar "dropWhile") (ELam ((PVar "f")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "f") "frKind") (EVar "Bracket")) (EBinOp "/=" (EFieldAccess (EVar "f") "frKind") (EVar "Whole"))))) (EVar "frames")) (arm (PCons (PRec "Frame" ((rf "frKind" (PCon "Bracket")) (rf "frAt" (PVar "start")) (rf "frInside" (PVar "inside"))) true) (PCons (PVar "parent") (PVar "outer"))) () (EMatch (EFieldAccess (EVar "parent") "frOperands") (arm (PCons (PVar "before") (PVar "rest")) ((GBool (EVar "inside"))) (EBinOp "::" (ERecordUpdate (EVar "parent") ((fa "frOperands" (EBinOp "::" (ERecordUpdate (EVar "before") ((fa "opTo" (EVar "end")))) (EVar "rest"))))) (EVar "outer"))) (arm (PVar "operands") () (EApp (EApp (EApp (EApp (EApp (EVar "operand") (ERecordUpdate (EVar "parent") ((fa "frJoins" (EVar "False"))))) (EVar "outer")) (EVar "start")) (EVar "end")) (EVar "LowerName"))))) (arm (PVar "rest") () (EVar "rest"))))
(DTypeSig false "isDefined" (TyFun (TyApp (TyCon "List") (TyCon "Lexeme")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isDefined" ((PVar "lexemes") (PVar "at")) (EBlock (DoLet false false (PTuple (PVar "before") (PVar "after")) (EApp (EApp (EVar "splitAtOffset") (EVar "at")) (EVar "lexemes"))) (DoLet false false (PVar "isCondition") (EMatch (EVar "before") (arm (PCons (PTuple (PVar "t") PWild) PWild) () (EApp (EVar "startsCondition") (EVar "t"))) (arm (PList) () (EVar "False")))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EVar "isCondition")) (EApp (EApp (EVar "leadsToBody") (ELit (LInt 0))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "after")))))))
(DTypeSig false "splitAtOffset" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Lexeme")) (TyTuple (TyApp (TyCon "List") (TyCon "Lexeme")) (TyApp (TyCon "List") (TyCon "Lexeme"))))))
(DFunDef false "splitAtOffset" ((PVar "at") (PVar "lexemes")) (ELetGroup ((lgb "go" (clause ((PVar "before") (PCons (PAs "lexeme" (PTuple PWild (PTuple (PVar "start") PWild))) (PVar "rest"))) (EIf (EBinOp "<" (EVar "start") (EVar "at")) (EApp (EApp (EVar "go") (EBinOp "::" (EVar "lexeme") (EVar "before"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "before") (PVar "rest")) (ETuple (EVar "before") (EVar "rest"))))) (EApp (EApp (EVar "go") (EListLit)) (EVar "lexemes"))))
(DTypeSig false "startsCondition" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "startsCondition" ((POr (PCon "TPipe") (PCon "TIf") (PCon "TLArrow") (PCon "TAnd") (PCon "TOr") (PCon "TPlusPlus"))) (EVar "True"))
(DFunDef false "startsCondition" ((POr (PCon "TEqEq") (PCon "TNeq") (PCon "TBangEq") (PCon "TLt") (PCon "TGt") (PCon "TLeq") (PCon "TGeq"))) (EVar "True"))
(DFunDef false "startsCondition" ((POr (PCon "TPlus") (PCon "TMinus") (PCon "TStar") (PCon "TSlash") (PCon "TMod"))) (EVar "True"))
(DFunDef false "startsCondition" (PWild) (EVar "False"))
(DTypeSig false "leadsToBody" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyCon "Bool"))))
(DFunDef false "leadsToBody" (PWild (PList)) (EVar "False"))
(DFunDef false "leadsToBody" ((PVar "depth") (PCons (PVar "t") (PVar "rest"))) (EMatch (EVar "t") (arm (POr (PCon "TLParen") (PCon "TLBracket") (PCon "TLBracketTight") (PCon "TLBrace") (PCon "TLArray")) () (EApp (EApp (EVar "leadsToBody") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "rest"))) (arm (POr (PCon "TRParen") (PCon "TRBracket") (PCon "TRBrace") (PCon "TRArray")) () (EBinOp "&&" (EBinOp ">" (EVar "depth") (ELit (LInt 0))) (EApp (EApp (EVar "leadsToBody") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "rest")))) (arm PWild ((GBool (EBinOp ">" (EVar "depth") (ELit (LInt 0))))) (EApp (EApp (EVar "leadsToBody") (EVar "depth")) (EVar "rest"))) (arm (POr (PCon "TEqual") (PCon "TFatArrow")) () (EVar "True")) (arm (POr (PCon "TNewline") (PCon "TIndent") (PCon "TDedent") (PCon "TComma") (PCon "TPipeRight")) () (EVar "False")) (arm (POr (PCon "TInterpMid" PWild) (PCon "TInterpEnd" PWild)) () (EVar "False")) (arm PWild () (EApp (EApp (EVar "leadsToBody") (EVar "depth")) (EVar "rest")))))
(DTypeSig false "inComment" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "inComment" ((PVar "src") (PVar "cursor")) (EMatch (EApp (EApp (EVar "offsetToSourcePosition") (EApp (EVar "indexSource") (EVar "src"))) (EVar "cursor")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "commentText") (EVar "c"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "text"))) (DoLet false false (PVar "first") (EApp (EVar "commentLine") (EVar "c"))) (DoLet false false (PVar "end") (EBinOp "-" (EBinOp "+" (EVar "first") (EApp (EVar "length") (EVar "rows"))) (ELit (LInt 1)))) (DoLet false false (PVar "endCol") (EBinOp "+" (EIf (EBinOp "==" (EVar "end") (EVar "first")) (EApp (EVar "commentCol") (EVar "c")) (ELit (LInt 0))) (EApp (EVar "stringLength") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "rows")))))) (DoLet false false (PVar "isLine") (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 2))) (EVar "text")) (ELit (LString "--")))) (DoExpr (EBinOp "&&" (EBinOp "||" (EBinOp ">" (EVar "line") (EVar "first")) (EBinOp "&&" (EBinOp "==" (EVar "line") (EVar "first")) (EBinOp ">" (EVar "col") (EApp (EVar "commentCol") (EVar "c"))))) (EBinOp "||" (EBinOp "<" (EVar "line") (EVar "end")) (EBinOp "&&" (EBinOp "==" (EVar "line") (EVar "end")) (EBinOp "||" (EBinOp "<" (EVar "col") (EVar "endCol")) (EBinOp "&&" (EVar "isLine") (EBinOp "<=" (EVar "col") (EVar "endCol"))))))))))) (EApp (EVar "collectComments") (EVar "src"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "collectComments" false) (mem "commentCol" false) (mem "commentLine" false) (mem "commentText" false) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "dropWhile" false) (mem "head" false) (mem "last" false) (mem "takeWhile" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "split" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false) (mem "offsetToSourcePosition" false))))
(DUse false (UseGroup ("tools" "name_places") ((mem "NamePlace" true) (mem "placeAt" false))))
(DData Public "CallSite" () ((variant "CallSite" (ConNamed (field "caFrom" (TyCon "Int")) (field "caTo" (TyCon "Int")) (field "caArgument" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "CallSite")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "CallSite" ((rf "caFrom" (PVar "$der$a0")) (rf "caTo" (PVar "$der$a1")) (rf "caArgument" (PVar "$der$a2"))) false) (PRec "CallSite" ((rf "caFrom" (PVar "$der$b0")) (rf "caTo" (PVar "$der$b1")) (rf "caArgument" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "CallSite")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "CallSite" ((rf "caFrom" (PVar "$der$a0")) (rf "caTo" (PVar "$der$a1")) (rf "caArgument" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "CallSite {")) (ELit (LString " caFrom = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", caTo = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", caArgument = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Private "Frame" () ((variant "Frame" (ConNamed (field "frOperands" (TyApp (TyCon "List") (TyCon "Operand"))) (field "frJoins" (TyCon "Bool")) (field "frInside" (TyCon "Bool")) (field "frGoesOn" (TyCon "Bool")) (field "frAt" (TyCon "Int")) (field "frKind" (TyCon "FrameKind"))))) ())
(DData Private "FrameKind" () ((variant "Whole" (ConPos)) (variant "Bracket" (ConPos)) (variant "Below" (ConPos)) (variant "Continued" (ConPos))) ())
(DImpl true "Eq" ((TyCon "FrameKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Whole") (PCon "Whole")) () (EVar "True")) (arm (PTuple (PCon "Bracket") (PCon "Bracket")) () (EVar "True")) (arm (PTuple (PCon "Below") (PCon "Below")) () (EVar "True")) (arm (PTuple (PCon "Continued") (PCon "Continued")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeAlias false "Lexeme" () (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DData Private "Operand" () ((variant "Operand" (ConNamed (field "opFrom" (TyCon "Int")) (field "opTo" (TyCon "Int")) (field "opNames" (TyCon "Bool")) (field "opUpper" (TyCon "Bool"))))) ())
(DTypeSig true "callSiteAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "CallSite")))))
(DFunDef false "callSiteAt" ((PVar "src") (PVar "cursor")) (EIf (EApp (EApp (EVar "inComment") (EVar "src")) (EVar "cursor")) (EVar "None") (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "withName") (EVar "src")) (EVar "cursor"))) (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "text"))) (DoLet false false (PVar "lexemes") (EApp (EApp (EVar "piecesOf") (EApp (EVar "stringToChars") (EVar "text"))) (EApp (EApp (EVar "zip") (EVar "tokens")) (EVar "offsets")))) (DoLet false false (PVar "last") (EIf (EBinOp "==" (EVar "text") (EVar "src")) (EBinOp "-" (EVar "cursor") (ELit (LInt 1))) (EVar "cursor"))) (DoLet false false (PVar "before") (EApp (EApp (EVar "takeWhile") (ELam ((PTuple PWild (PTuple (PVar "start") PWild))) (EBinOp "<=" (EVar "start") (EVar "last")))) (EVar "lexemes"))) (DoLet false false (PVar "frames") (EApp (EApp (EApp (EMethodRef "fold") (EVar "step")) (EListLit (EApp (EApp (EApp (EVar "frameOf") (EVar "Whole")) (ELit (LInt 0))) (EVar "False")))) (EVar "before"))) (DoLet false true (PVar "isUse") (ELam ((PVar "call")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EApp (EVar "placeAt") (EFieldAccess (EVar "call") "caFrom")) (EVar "tokens")) (EVar "offsets")) (EVar "PlaceValue")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EApp (EVar "isDefined") (EVar "lexemes"))) (EApp (EVar "headsOf") (EVar "frames"))))))) (DoExpr (EMatch (EApp (EApp (EVar "siteIn") (EVar "cursor")) (EVar "frames")) (arm (PCon "Some" (PVar "call")) ((GBool (EApp (EVar "isUse") (EVar "call")))) (EApp (EVar "Some") (EVar "call"))) (arm PWild () (EVar "None")))))))
(DTypeSig false "withName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "withName" ((PVar "src") (PVar "cursor")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EBinOp "-" (EVar "cursor") (ELit (LInt 1))))) (EVar "cursor")) (EVar "src"))) (DoExpr (EIf (EApp (EApp (EVar "contains") (EVar "before")) (ELit (LString " \t\n([,{"))) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "cursor")) (EVar "src")) (ELit (LString "x")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "cursor")) (EApp (EVar "stringLength") (EVar "src"))) (EVar "src")))) (EVar "src")))))
(DTypeSig false "piecesOf" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Lexeme")) (TyApp (TyCon "List") (TyCon "Lexeme")))))
(DFunDef false "piecesOf" ((PVar "chars") (PVar "lexemes")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "from") (PCons (PTuple (PVar "token") (PTuple (PVar "start") (PVar "end"))) (PVar "rest"))) (EMatch (EVar "token") (arm (POr (PCon "TInterpMid" PWild) (PCon "TInterpEnd" PWild)) () (EBinOp "::" (ETuple (EVar "token") (ETuple (EApp (EApp (EMethodRef "min") (EVar "start")) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "braceFrom") (EVar "from")))) (EVar "end"))) (EApp (EApp (EVar "go") (EVar "end")) (EVar "rest")))) (arm PWild () (EBinOp "::" (ETuple (EVar "token") (ETuple (EVar "start") (EVar "end"))) (EApp (EApp (EVar "go") (EVar "end")) (EVar "rest"))))))) (lgb "braceFrom" (clause ((PVar "i")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")) (ELit (LChar "}")))) (EVar "i") (EApp (EVar "braceFrom") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "lexemes"))))
(DTypeSig false "headsOf" (TyFun (TyApp (TyCon "List") (TyCon "Frame")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "headsOf" () (EApp (EMethodRef "filterMap") (ELam ((PVar "frame")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "opFrom"))) (EApp (EVar "last") (EFieldAccess (EVar "frame") "frOperands"))))))
(DTypeSig false "frameOf" (TyFun (TyCon "FrameKind") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Frame")))))
(DFunDef false "frameOf" ((PVar "kind") (PVar "at") (PVar "inside")) (ERecordCreate "Frame" ((fa "frOperands" (EListLit)) (fa "frJoins" (EVar "False")) (fa "frInside" (EVar "inside")) (fa "frGoesOn" (EVar "True")) (fa "frAt" (EVar "at")) (fa "frKind" (EVar "kind")))))
(DTypeSig false "siteIn" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Frame")) (TyApp (TyCon "Option") (TyCon "CallSite")))))
(DFunDef false "siteIn" (PWild (PList)) (EVar "None"))
(DFunDef false "siteIn" ((PVar "cursor") (PCons (PVar "frame") (PVar "outer"))) (EBlock (DoLet false false (PVar "touched") (EMatch (EFieldAccess (EVar "frame") "frOperands") (arm (PCons (PVar "operand") PWild) () (EBinOp "||" (EFieldAccess (EVar "frame") "frJoins") (EBinOp "<=" (EVar "cursor") (EFieldAccess (EVar "operand") "opTo")))) (arm (PList) () (EVar "False")))) (DoLet false false (PVar "done") (EIf (EVar "touched") (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EMethodRef "orElse") (EApp (EVar "callOf") (EApp (EApp (EVar "drop") (EVar "done")) (EFieldAccess (EVar "frame") "frOperands")))) (EIf (EBinOp "==" (EFieldAccess (EVar "frame") "frKind") (EVar "Whole")) (EVar "None") (EApp (EApp (EVar "around") (EVar "frame")) (EVar "outer")))))))
(DTypeSig false "around" (TyFun (TyCon "Frame") (TyFun (TyApp (TyCon "List") (TyCon "Frame")) (TyApp (TyCon "Option") (TyCon "CallSite")))))
(DFunDef false "around" (PWild (PList)) (EVar "None"))
(DFunDef false "around" ((PVar "frame") (PCons (PVar "parent") (PVar "outer"))) (EBlock (DoLet false false (PVar "done") (EIf (EFieldAccess (EVar "frame") "frInside") (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EMethodRef "orElse") (EApp (EVar "callOf") (EApp (EApp (EVar "drop") (EVar "done")) (EFieldAccess (EVar "parent") "frOperands")))) (EIf (EBinOp "==" (EFieldAccess (EVar "parent") "frKind") (EVar "Whole")) (EVar "None") (EApp (EApp (EVar "around") (EVar "parent")) (EVar "outer")))))))
(DTypeSig false "callOf" (TyFun (TyApp (TyCon "List") (TyCon "Operand")) (TyApp (TyCon "Option") (TyCon "CallSite"))))
(DFunDef false "callOf" ((PVar "operands")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "last") (EVar "operands"))) (ELam ((PVar "head")) (EIf (EFieldAccess (EVar "head") "opNames") (EApp (EVar "Some") (ERecordCreate "CallSite" ((fa "caFrom" (EFieldAccess (EVar "head") "opFrom")) (fa "caTo" (EFieldAccess (EVar "head") "opTo")) (fa "caArgument" (EBinOp "-" (EApp (EMethodRef "length") (EVar "operands")) (ELit (LInt 1))))))) (EVar "None")))))
(DTypeSig false "step" (TyFun (TyApp (TyCon "List") (TyCon "Frame")) (TyFun (TyCon "Lexeme") (TyApp (TyCon "List") (TyCon "Frame")))))
(DFunDef false "step" ((PList) PWild) (EListLit))
(DFunDef false "step" ((PAs "frames" (PCons (PVar "frame") (PVar "outer"))) (PTuple (PVar "token") (PTuple (PVar "start") (PVar "end")))) (EMatch (EVar "token") (arm (PCon "TIdent" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "operand") (EVar "frame")) (EVar "outer")) (EVar "start")) (EVar "end")) (EVar "LowerName"))) (arm (PCon "TUpper" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "operand") (EVar "frame")) (EVar "outer")) (EVar "start")) (EVar "end")) (EVar "UpperName"))) (arm (POr (PCon "TInt" PWild PWild) (PCon "TWideInt" PWild PWild PWild) (PCon "TFloat" PWild) (PCon "TString" PWild) (PCon "TChar" PWild) (PCon "TByte" PWild) (PCon "TBool" PWild) (PCon "TUnderscore")) () (EApp (EApp (EApp (EApp (EApp (EVar "operand") (EVar "frame")) (EVar "outer")) (EVar "start")) (EVar "end")) (EVar "NotName"))) (arm (PCon "TDot") () (EBinOp "::" (ERecordUpdate (EVar "frame") ((fa "frJoins" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "frame") "frOperands")))))) (EVar "outer"))) (arm (POr (PCon "TLParen") (PCon "TLBracket") (PCon "TLArray")) () (EApp (EApp (EApp (EVar "opened") (EVar "start")) (EVar "frames")) (EVar "False"))) (arm (POr (PCon "TLBracketTight") (PCon "TDotLBrace")) () (EApp (EApp (EApp (EVar "opened") (EVar "start")) (EVar "frames")) (EVar "True"))) (arm (PCon "TLBrace") () (EMatch (EFieldAccess (EVar "frame") "frOperands") (arm (PCons (PRec "Operand" ((rf "opUpper" (PCon "True"))) true) PWild) () (EApp (EApp (EApp (EVar "opened") (EVar "start")) (EVar "frames")) (EVar "True"))) (arm PWild () (EApp (EApp (EApp (EVar "opened") (EVar "start")) (EVar "frames")) (EVar "False"))))) (arm (PCon "TInterpOpen" PWild) () (EApp (EApp (EApp (EVar "opened") (EVar "start")) (EVar "frames")) (EVar "False"))) (arm (PCon "TInterpMid" PWild) () (EBinOp "::" (EApp (EVar "cleared") (EVar "frame")) (EVar "outer"))) (arm (POr (PCon "TRParen") (PCon "TRBracket") (PCon "TRBrace") (PCon "TRArray") (PCon "TInterpEnd" PWild)) () (EApp (EApp (EVar "closed") (EVar "end")) (EVar "frames"))) (arm (POr (PCon "TBang") (PCon "TMinusTight")) () (EVar "frames")) (arm (PCon "TIndent") () (EIf (EBinOp "||" (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "frame") "frOperands")) (EApp (EVar "not") (EFieldAccess (EVar "frame") "frGoesOn"))) (EBinOp "::" (EApp (EApp (EApp (EVar "frameOf") (EVar "Below")) (EVar "start")) (EVar "False")) (EVar "frames")) (EBinOp "::" (EApp (EApp (EApp (EVar "frameOf") (EVar "Continued")) (EVar "start")) (EVar "False")) (EVar "frames")))) (arm (PCon "TDedent") () (EMatch (EVar "outer") (arm (PCons (PVar "parent") (PVar "rest")) ((GBool (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "frame") "frKind") (EVar "Below")) (EBinOp "==" (EFieldAccess (EVar "frame") "frKind") (EVar "Continued"))))) (EBinOp "::" (EApp (EVar "cleared") (EVar "parent")) (EVar "rest"))) (arm PWild () (EVar "frames")))) (arm (PCon "TNewline") () (EBinOp "::" (EApp (EVar "cleared") (EVar "frame")) (EVar "outer"))) (arm (PCon "TMatch") () (EBinOp "::" (ERecordUpdate (EApp (EVar "cleared") (EVar "frame")) ((fa "frGoesOn" (EVar "False")))) (EVar "outer"))) (arm PWild () (EBinOp "::" (EApp (EVar "cleared") (EVar "frame")) (EVar "outer")))))
(DTypeSig false "cleared" (TyFun (TyCon "Frame") (TyCon "Frame")))
(DFunDef false "cleared" ((PVar "frame")) (ERecordUpdate (EVar "frame") ((fa "frOperands" (EListLit)) (fa "frJoins" (EVar "False")) (fa "frGoesOn" (EVar "True")))))
(DData Private "OperandKind" () ((variant "NotName" (ConPos)) (variant "LowerName" (ConPos)) (variant "UpperName" (ConPos))) ())
(DImpl true "Eq" ((TyCon "OperandKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NotName") (PCon "NotName")) () (EVar "True")) (arm (PTuple (PCon "LowerName") (PCon "LowerName")) () (EVar "True")) (arm (PTuple (PCon "UpperName") (PCon "UpperName")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "operand" (TyFun (TyCon "Frame") (TyFun (TyApp (TyCon "List") (TyCon "Frame")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "OperandKind") (TyApp (TyCon "List") (TyCon "Frame"))))))))
(DFunDef false "operand" ((PVar "frame") (PVar "outer") (PVar "start") (PVar "end") (PVar "kind")) (EMatch (EFieldAccess (EVar "frame") "frOperands") (arm (PCons (PVar "before") (PVar "rest")) ((GBool (EFieldAccess (EVar "frame") "frJoins"))) (EBinOp "::" (ERecordUpdate (EVar "frame") ((fa "frOperands" (EBinOp "::" (ERecordUpdate (EVar "before") ((fa "opTo" (EVar "end")) (fa "opUpper" (EBinOp "==" (EVar "kind") (EVar "UpperName"))))) (EVar "rest"))) (fa "frJoins" (EVar "False")))) (EVar "outer"))) (arm (PVar "before") () (EBlock (DoLet false false (PVar "made") (ERecordCreate "Operand" ((fa "opFrom" (EVar "start")) (fa "opTo" (EVar "end")) (fa "opNames" (EBinOp "/=" (EVar "kind") (EVar "NotName"))) (fa "opUpper" (EBinOp "==" (EVar "kind") (EVar "UpperName")))))) (DoExpr (EBinOp "::" (ERecordUpdate (EVar "frame") ((fa "frOperands" (EBinOp "::" (EVar "made") (EVar "before"))) (fa "frJoins" (EVar "False")))) (EVar "outer")))))))
(DTypeSig false "opened" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Frame")) (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "Frame"))))))
(DFunDef false "opened" ((PVar "start") (PVar "frames") (PVar "inside")) (EBlock (DoLet false false (PVar "holds") (EApp (EApp (EDictApp "any") (ELam ((PVar "frame")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "frame") "frOperands"))))) (EApp (EVar "head") (EVar "frames")))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "frameOf") (EVar "Bracket")) (EVar "start")) (EBinOp "&&" (EVar "inside") (EVar "holds"))) (EVar "frames")))))
(DTypeSig false "closed" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Frame")) (TyApp (TyCon "List") (TyCon "Frame")))))
(DFunDef false "closed" ((PVar "end") (PVar "frames")) (EMatch (EApp (EApp (EVar "dropWhile") (ELam ((PVar "f")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "f") "frKind") (EVar "Bracket")) (EBinOp "/=" (EFieldAccess (EVar "f") "frKind") (EVar "Whole"))))) (EVar "frames")) (arm (PCons (PRec "Frame" ((rf "frKind" (PCon "Bracket")) (rf "frAt" (PVar "start")) (rf "frInside" (PVar "inside"))) true) (PCons (PVar "parent") (PVar "outer"))) () (EMatch (EFieldAccess (EVar "parent") "frOperands") (arm (PCons (PVar "before") (PVar "rest")) ((GBool (EVar "inside"))) (EBinOp "::" (ERecordUpdate (EVar "parent") ((fa "frOperands" (EBinOp "::" (ERecordUpdate (EVar "before") ((fa "opTo" (EVar "end")))) (EVar "rest"))))) (EVar "outer"))) (arm (PVar "operands") () (EApp (EApp (EApp (EApp (EApp (EVar "operand") (ERecordUpdate (EVar "parent") ((fa "frJoins" (EVar "False"))))) (EVar "outer")) (EVar "start")) (EVar "end")) (EVar "LowerName"))))) (arm (PVar "rest") () (EVar "rest"))))
(DTypeSig false "isDefined" (TyFun (TyApp (TyCon "List") (TyCon "Lexeme")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isDefined" ((PVar "lexemes") (PVar "at")) (EBlock (DoLet false false (PTuple (PVar "before") (PVar "after")) (EApp (EApp (EVar "splitAtOffset") (EVar "at")) (EVar "lexemes"))) (DoLet false false (PVar "isCondition") (EMatch (EVar "before") (arm (PCons (PTuple (PVar "t") PWild) PWild) () (EApp (EVar "startsCondition") (EVar "t"))) (arm (PList) () (EVar "False")))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EVar "isCondition")) (EApp (EApp (EVar "leadsToBody") (ELit (LInt 0))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "after")))))))
(DTypeSig false "splitAtOffset" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Lexeme")) (TyTuple (TyApp (TyCon "List") (TyCon "Lexeme")) (TyApp (TyCon "List") (TyCon "Lexeme"))))))
(DFunDef false "splitAtOffset" ((PVar "at") (PVar "lexemes")) (ELetGroup ((lgb "go" (clause ((PVar "before") (PCons (PAs "lexeme" (PTuple PWild (PTuple (PVar "start") PWild))) (PVar "rest"))) (EIf (EBinOp "<" (EVar "start") (EVar "at")) (EApp (EApp (EVar "go") (EBinOp "::" (EVar "lexeme") (EVar "before"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "before") (PVar "rest")) (ETuple (EVar "before") (EVar "rest"))))) (EApp (EApp (EVar "go") (EListLit)) (EVar "lexemes"))))
(DTypeSig false "startsCondition" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "startsCondition" ((POr (PCon "TPipe") (PCon "TIf") (PCon "TLArrow") (PCon "TAnd") (PCon "TOr") (PCon "TPlusPlus"))) (EVar "True"))
(DFunDef false "startsCondition" ((POr (PCon "TEqEq") (PCon "TNeq") (PCon "TBangEq") (PCon "TLt") (PCon "TGt") (PCon "TLeq") (PCon "TGeq"))) (EVar "True"))
(DFunDef false "startsCondition" ((POr (PCon "TPlus") (PCon "TMinus") (PCon "TStar") (PCon "TSlash") (PCon "TMod"))) (EVar "True"))
(DFunDef false "startsCondition" (PWild) (EVar "False"))
(DTypeSig false "leadsToBody" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyCon "Bool"))))
(DFunDef false "leadsToBody" (PWild (PList)) (EVar "False"))
(DFunDef false "leadsToBody" ((PVar "depth") (PCons (PVar "t") (PVar "rest"))) (EMatch (EVar "t") (arm (POr (PCon "TLParen") (PCon "TLBracket") (PCon "TLBracketTight") (PCon "TLBrace") (PCon "TLArray")) () (EApp (EApp (EVar "leadsToBody") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "rest"))) (arm (POr (PCon "TRParen") (PCon "TRBracket") (PCon "TRBrace") (PCon "TRArray")) () (EBinOp "&&" (EBinOp ">" (EVar "depth") (ELit (LInt 0))) (EApp (EApp (EVar "leadsToBody") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "rest")))) (arm PWild ((GBool (EBinOp ">" (EVar "depth") (ELit (LInt 0))))) (EApp (EApp (EVar "leadsToBody") (EVar "depth")) (EVar "rest"))) (arm (POr (PCon "TEqual") (PCon "TFatArrow")) () (EVar "True")) (arm (POr (PCon "TNewline") (PCon "TIndent") (PCon "TDedent") (PCon "TComma") (PCon "TPipeRight")) () (EVar "False")) (arm (POr (PCon "TInterpMid" PWild) (PCon "TInterpEnd" PWild)) () (EVar "False")) (arm PWild () (EApp (EApp (EVar "leadsToBody") (EVar "depth")) (EVar "rest")))))
(DTypeSig false "inComment" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "inComment" ((PVar "src") (PVar "cursor")) (EMatch (EApp (EApp (EVar "offsetToSourcePosition") (EApp (EVar "indexSource") (EVar "src"))) (EVar "cursor")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "commentText") (EVar "c"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "text"))) (DoLet false false (PVar "first") (EApp (EVar "commentLine") (EVar "c"))) (DoLet false false (PVar "end") (EBinOp "-" (EBinOp "+" (EVar "first") (EApp (EMethodRef "length") (EVar "rows"))) (ELit (LInt 1)))) (DoLet false false (PVar "endCol") (EBinOp "+" (EIf (EBinOp "==" (EVar "end") (EVar "first")) (EApp (EVar "commentCol") (EVar "c")) (ELit (LInt 0))) (EApp (EVar "stringLength") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "rows")))))) (DoLet false false (PVar "isLine") (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 2))) (EVar "text")) (ELit (LString "--")))) (DoExpr (EBinOp "&&" (EBinOp "||" (EBinOp ">" (EVar "line") (EVar "first")) (EBinOp "&&" (EBinOp "==" (EVar "line") (EVar "first")) (EBinOp ">" (EVar "col") (EApp (EVar "commentCol") (EVar "c"))))) (EBinOp "||" (EBinOp "<" (EVar "line") (EVar "end")) (EBinOp "&&" (EBinOp "==" (EVar "line") (EVar "end")) (EBinOp "||" (EBinOp "<" (EVar "col") (EVar "endCol")) (EBinOp "&&" (EVar "isLine") (EBinOp "<=" (EVar "col") (EVar "endCol"))))))))))) (EApp (EVar "collectComments") (EVar "src"))))))
