# META
source_lines=125
stages=DESUGAR,MARK
# SOURCE
import frontend.lex_token.{
  Token(..), isCloseDelim, isLayoutTok, isOpenDelim, peekTok
}
import frontend.parse_diagnostic.{ParseDiagnosticKind(..)}
import support.source_index.{offsetToLineColFast}

data HintInput = {
  hintTokens : Array Token,
  hintOffsets : Array (Int, Int),
  hintLines : Array Int,
}

-- Whether the lines from the arm at [armPos] continue the scrutinee of the `match` at
-- [matchPos], by what a token scan can show: the arm's line has no arrow, and a later
-- line, no deeper than it and still under the `match`, is an arm.  A bounded evidence
-- scan for a conditional diagnostic, never a grammar.
export
matchContinuationHint : Array Token ->
  Array (Int, Int) ->
  Array Int ->
  Int ->
  Int ->
  Option ParseDiagnosticKind
matchContinuationHint toks offs lines matchPos armPos =
  if arrayLength lines == 0
    || matchPos < 0
    || armPos < 0
    || matchPos >= arrayLength offs
    || armPos >= arrayLength offs then
    None
  else
    let (line, matchCol) =
      offsetToLineColFast lines (fst (arrayGetUnsafe matchPos offs))
    let lineStart = arrayGetUnsafe (line - 1) lines
    let input =
      HintInput { hintTokens = toks, hintOffsets = offs, hintLines = lines }
    let (header, left) = matchHeaderStart input lineStart matchPos 4088
    let anchor = matchHeaderAnchor input header matchPos matchCol
    let armCol = columnAt input armPos
    if armAfterScrutinee input anchor armCol armPos left then
      Some MatchContinuationHint
    else
      None

columnAt : HintInput -> Int -> Int
columnAt input i =
  arrayGetUnsafe i input.hintOffsets
    |> fst
    |> offsetToLineColFast input.hintLines
    |> snd

matchHeaderStart : HintInput -> Int -> Int -> Int -> (Int, Int)
matchHeaderStart input start i0 left0 = go i0 left0
  where
    go i left
      | left <= 0 || i <= 0 = (i, left)
      | i - 1 >= arrayLength input.hintOffsets = (i, 0)
      | fst (arrayGetUnsafe (i - 1) input.hintOffsets) < start = (i, left)
      | isLayoutTok (peekTok input.hintTokens (i - 1)) = (i, left - 1)
      | otherwise = go (i - 1) (left - 1)

-- The column every arm of the `match` stands right of: that of the name a `let` on
-- its line binds to it, else that of the line.
matchHeaderAnchor : HintInput -> Int -> Int -> Int -> Int
matchHeaderAnchor input header matchPos matchCol
  | header == matchPos = matchCol
  | peekTok input.hintTokens header == TLet =
    optionOrElse
      (_ => columnAt input header)
      (matchHeaderBinding input (header + 1) matchPos)
  | otherwise = columnAt input header

matchHeaderBinding : HintInput -> Int -> Int -> Option Int
matchHeaderBinding input i matchPos =
  let namePos = if peekTok input.hintTokens i == TRec then i + 1 else i
  match peekTok input.hintTokens namePos
    TIdent _ =>
      if namePos + 2 == matchPos
        && peekTok input.hintTokens (namePos + 1) == TEqual then
        Some (columnAt input namePos)
      else
        None
    _ => None

-- Walks the logical lines from [start], [onArm] while it is on the first of them.
-- Layout inside brackets separates no lines of the `match`.
armAfterScrutinee : HintInput -> Int -> Int -> Int -> Int -> Bool
armAfterScrutinee input anchor armCol start left0 = go start left0 [] True
  where
    toks = input.hintTokens
    go i left stack onArm
      | left <= 0
        || i >= arrayLength toks
        || i >= arrayLength input.hintOffsets = False
      | otherwise = match (stack, peekTok toks i)
        (_, TEof | TLexError _) => False
        ([], t) if isLayoutTok t =>
          let next = i + 1
          isLayoutTok (peekTok toks next) && go next (left - 1) [] onArm
            || not (isLayoutTok (peekTok toks next))
              && continuesMatch next
              && go next (left - 1) [] False
        ([], TFatArrow) => not onArm
        ([], TArrow | TEqual | TLArrow) => False
        ([], TPipe) if onArm => False
        (_, t) if isOpenDelim t => go (i + 1) (left - 1) (t :: stack) onArm
        (_, t) if isCloseDelim t => match stack
          open :: rest if closes open t => go (i + 1) (left - 1) rest onArm
          _ => False
        _ => go (i + 1) (left - 1) stack onArm
    -- A line that starts with a guard, an alternative or the arrow belongs to the
    -- pattern above it, which has messages of its own.
    continuesMatch i =
      i < arrayLength input.hintOffsets
        && not (elem (peekTok toks i) [TPipe, TIf, TFatArrow])
        && columnAt input i > anchor
        && columnAt input i <= armCol

closes : Token -> Token -> Bool
closes TLParen TRParen = True
closes TLBracket TRBracket = True
closes TLBracketTight TRBracket = True
closes TLArray TRArray = True
closes TLBrace TRBrace = True
closes _ _ = False
# DESUGAR
(DUse false (UseGroup ("frontend" "lex_token") ((mem "Token" true) (mem "isCloseDelim" false) (mem "isLayoutTok" false) (mem "isOpenDelim" false) (mem "peekTok" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnosticKind" true))))
(DUse false (UseGroup ("support" "source_index") ((mem "offsetToLineColFast" false))))
(DData Private "HintInput" () ((variant "HintInput" (ConNamed (field "hintTokens" (TyApp (TyCon "Array") (TyCon "Token"))) (field "hintOffsets" (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "hintLines" (TyApp (TyCon "Array") (TyCon "Int")))))) ())
(DTypeSig true "matchContinuationHint" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind"))))))))
(DFunDef false "matchContinuationHint" ((PVar "toks") (PVar "offs") (PVar "lines") (PVar "matchPos") (PVar "armPos")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "lines")) (ELit (LInt 0))) (EBinOp "<" (EVar "matchPos") (ELit (LInt 0)))) (EBinOp "<" (EVar "armPos") (ELit (LInt 0)))) (EBinOp ">=" (EVar "matchPos") (EApp (EVar "arrayLength") (EVar "offs")))) (EBinOp ">=" (EVar "armPos") (EApp (EVar "arrayLength") (EVar "offs")))) (EVar "None") (EBlock (DoLet false false (PTuple (PVar "line") (PVar "matchCol")) (EApp (EApp (EVar "offsetToLineColFast") (EVar "lines")) (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "matchPos")) (EVar "offs"))))) (DoLet false false (PVar "lineStart") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "lines"))) (DoLet false false (PVar "input") (ERecordCreate "HintInput" ((fa "hintTokens" (EVar "toks")) (fa "hintOffsets" (EVar "offs")) (fa "hintLines" (EVar "lines"))))) (DoLet false false (PTuple (PVar "header") (PVar "left")) (EApp (EApp (EApp (EApp (EVar "matchHeaderStart") (EVar "input")) (EVar "lineStart")) (EVar "matchPos")) (ELit (LInt 4088)))) (DoLet false false (PVar "anchor") (EApp (EApp (EApp (EApp (EVar "matchHeaderAnchor") (EVar "input")) (EVar "header")) (EVar "matchPos")) (EVar "matchCol"))) (DoLet false false (PVar "armCol") (EApp (EApp (EVar "columnAt") (EVar "input")) (EVar "armPos"))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EApp (EVar "armAfterScrutinee") (EVar "input")) (EVar "anchor")) (EVar "armCol")) (EVar "armPos")) (EVar "left")) (EApp (EVar "Some") (EVar "MatchContinuationHint")) (EVar "None"))))))
(DTypeSig false "columnAt" (TyFun (TyCon "HintInput") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "columnAt" ((PVar "input") (PVar "i")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "input") "hintOffsets")) (EVar "fst")) (EApp (EVar "offsetToLineColFast") (EFieldAccess (EVar "input") "hintLines"))) (EVar "snd")))
(DTypeSig false "matchHeaderStart" (TyFun (TyCon "HintInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "matchHeaderStart" ((PVar "input") (PVar "start") (PVar "i0") (PVar "left0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "left")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "left") (ELit (LInt 0))) (EBinOp "<=" (EVar "i") (ELit (LInt 0)))) (ETuple (EVar "i") (EVar "left")) (EIf (EBinOp ">=" (EBinOp "-" (EVar "i") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EFieldAccess (EVar "input") "hintOffsets"))) (ETuple (EVar "i") (ELit (LInt 0))) (EIf (EBinOp "<" (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EFieldAccess (EVar "input") "hintOffsets"))) (EVar "start")) (ETuple (EVar "i") (EVar "left")) (EIf (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (ETuple (EVar "i") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "left0"))))
(DTypeSig false "matchHeaderAnchor" (TyFun (TyCon "HintInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "matchHeaderAnchor" ((PVar "input") (PVar "header") (PVar "matchPos") (PVar "matchCol")) (EIf (EBinOp "==" (EVar "header") (EVar "matchPos")) (EVar "matchCol") (EIf (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EVar "header")) (EVar "TLet")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EVar "columnAt") (EVar "input")) (EVar "header")))) (EApp (EApp (EApp (EVar "matchHeaderBinding") (EVar "input")) (EBinOp "+" (EVar "header") (ELit (LInt 1)))) (EVar "matchPos"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "columnAt") (EVar "input")) (EVar "header")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "matchHeaderBinding" (TyFun (TyCon "HintInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "matchHeaderBinding" ((PVar "input") (PVar "i") (PVar "matchPos")) (EBlock (DoLet false false (PVar "namePos") (EIf (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EVar "i")) (EVar "TRec")) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "i"))) (DoExpr (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EVar "namePos")) (arm (PCon "TIdent" PWild) () (EIf (EBinOp "&&" (EBinOp "==" (EBinOp "+" (EVar "namePos") (ELit (LInt 2))) (EVar "matchPos")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EBinOp "+" (EVar "namePos") (ELit (LInt 1)))) (EVar "TEqual"))) (EApp (EVar "Some") (EApp (EApp (EVar "columnAt") (EVar "input")) (EVar "namePos"))) (EVar "None"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "armAfterScrutinee" (TyFun (TyCon "HintInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "armAfterScrutinee" ((PVar "input") (PVar "anchor") (PVar "armCol") (PVar "start") (PVar "left0")) (ELetGroup ((lgb "toks" (clause () (EFieldAccess (EVar "input") "hintTokens"))) (lgb "go" (clause ((PVar "i") (PVar "left") (PVar "stack") (PVar "onArm")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<=" (EVar "left") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks")))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "input") "hintOffsets")))) (EVar "False") (EIf (EVar "otherwise") (EMatch (ETuple (EVar "stack") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (arm (PTuple PWild (POr (PCon "TEof") (PCon "TLexError" PWild))) () (EVar "False")) (arm (PTuple (PList) (PVar "t")) ((GBool (EApp (EVar "isLayoutTok") (EVar "t")))) (EBlock (DoLet false false (PVar "next") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (DoExpr (EBinOp "||" (EBinOp "&&" (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "next"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "next")) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EListLit)) (EVar "onArm"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "next")))) (EApp (EVar "continuesMatch") (EVar "next"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "next")) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EListLit)) (EVar "False"))))))) (arm (PTuple (PList) (PCon "TFatArrow")) () (EApp (EVar "not") (EVar "onArm"))) (arm (PTuple (PList) (POr (PCon "TArrow") (PCon "TEqual") (PCon "TLArrow"))) () (EVar "False")) (arm (PTuple (PList) (PCon "TPipe")) ((GBool (EVar "onArm"))) (EVar "False")) (arm (PTuple PWild (PVar "t")) ((GBool (EApp (EVar "isOpenDelim") (EVar "t")))) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBinOp "::" (EVar "t") (EVar "stack"))) (EVar "onArm"))) (arm (PTuple PWild (PVar "t")) ((GBool (EApp (EVar "isCloseDelim") (EVar "t")))) (EMatch (EVar "stack") (arm (PCons (PVar "open") (PVar "rest")) ((GBool (EApp (EApp (EVar "closes") (EVar "open")) (EVar "t")))) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "rest")) (EVar "onArm"))) (arm PWild () (EVar "False")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "stack")) (EVar "onArm")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "continuesMatch" (clause ((PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "input") "hintOffsets"))) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EListLit (EVar "TPipe") (EVar "TIf") (EVar "TFatArrow"))))) (EBinOp ">" (EApp (EApp (EVar "columnAt") (EVar "input")) (EVar "i")) (EVar "anchor"))) (EBinOp "<=" (EApp (EApp (EVar "columnAt") (EVar "input")) (EVar "i")) (EVar "armCol")))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "start")) (EVar "left0")) (EListLit)) (EVar "True"))))
(DTypeSig false "closes" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyCon "Bool"))))
(DFunDef false "closes" ((PCon "TLParen") (PCon "TRParen")) (EVar "True"))
(DFunDef false "closes" ((PCon "TLBracket") (PCon "TRBracket")) (EVar "True"))
(DFunDef false "closes" ((PCon "TLBracketTight") (PCon "TRBracket")) (EVar "True"))
(DFunDef false "closes" ((PCon "TLArray") (PCon "TRArray")) (EVar "True"))
(DFunDef false "closes" ((PCon "TLBrace") (PCon "TRBrace")) (EVar "True"))
(DFunDef false "closes" (PWild PWild) (EVar "False"))
# MARK
(DUse false (UseGroup ("frontend" "lex_token") ((mem "Token" true) (mem "isCloseDelim" false) (mem "isLayoutTok" false) (mem "isOpenDelim" false) (mem "peekTok" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnosticKind" true))))
(DUse false (UseGroup ("support" "source_index") ((mem "offsetToLineColFast" false))))
(DData Private "HintInput" () ((variant "HintInput" (ConNamed (field "hintTokens" (TyApp (TyCon "Array") (TyCon "Token"))) (field "hintOffsets" (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "hintLines" (TyApp (TyCon "Array") (TyCon "Int")))))) ())
(DTypeSig true "matchContinuationHint" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind"))))))))
(DFunDef false "matchContinuationHint" ((PVar "toks") (PVar "offs") (PVar "lines") (PVar "matchPos") (PVar "armPos")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "lines")) (ELit (LInt 0))) (EBinOp "<" (EVar "matchPos") (ELit (LInt 0)))) (EBinOp "<" (EVar "armPos") (ELit (LInt 0)))) (EBinOp ">=" (EVar "matchPos") (EApp (EVar "arrayLength") (EVar "offs")))) (EBinOp ">=" (EVar "armPos") (EApp (EVar "arrayLength") (EVar "offs")))) (EVar "None") (EBlock (DoLet false false (PTuple (PVar "line") (PVar "matchCol")) (EApp (EApp (EVar "offsetToLineColFast") (EVar "lines")) (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "matchPos")) (EVar "offs"))))) (DoLet false false (PVar "lineStart") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "lines"))) (DoLet false false (PVar "input") (ERecordCreate "HintInput" ((fa "hintTokens" (EVar "toks")) (fa "hintOffsets" (EVar "offs")) (fa "hintLines" (EVar "lines"))))) (DoLet false false (PTuple (PVar "header") (PVar "left")) (EApp (EApp (EApp (EApp (EVar "matchHeaderStart") (EVar "input")) (EVar "lineStart")) (EVar "matchPos")) (ELit (LInt 4088)))) (DoLet false false (PVar "anchor") (EApp (EApp (EApp (EApp (EVar "matchHeaderAnchor") (EVar "input")) (EVar "header")) (EVar "matchPos")) (EVar "matchCol"))) (DoLet false false (PVar "armCol") (EApp (EApp (EVar "columnAt") (EVar "input")) (EVar "armPos"))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EApp (EVar "armAfterScrutinee") (EVar "input")) (EVar "anchor")) (EVar "armCol")) (EVar "armPos")) (EVar "left")) (EApp (EVar "Some") (EVar "MatchContinuationHint")) (EVar "None"))))))
(DTypeSig false "columnAt" (TyFun (TyCon "HintInput") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "columnAt" ((PVar "input") (PVar "i")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "input") "hintOffsets")) (EVar "fst")) (EApp (EVar "offsetToLineColFast") (EFieldAccess (EVar "input") "hintLines"))) (EVar "snd")))
(DTypeSig false "matchHeaderStart" (TyFun (TyCon "HintInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "matchHeaderStart" ((PVar "input") (PVar "start") (PVar "i0") (PVar "left0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "left")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "left") (ELit (LInt 0))) (EBinOp "<=" (EVar "i") (ELit (LInt 0)))) (ETuple (EVar "i") (EVar "left")) (EIf (EBinOp ">=" (EBinOp "-" (EVar "i") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EFieldAccess (EVar "input") "hintOffsets"))) (ETuple (EVar "i") (ELit (LInt 0))) (EIf (EBinOp "<" (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EFieldAccess (EVar "input") "hintOffsets"))) (EVar "start")) (ETuple (EVar "i") (EVar "left")) (EIf (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (ETuple (EVar "i") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "left0"))))
(DTypeSig false "matchHeaderAnchor" (TyFun (TyCon "HintInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "matchHeaderAnchor" ((PVar "input") (PVar "header") (PVar "matchPos") (PVar "matchCol")) (EIf (EBinOp "==" (EVar "header") (EVar "matchPos")) (EVar "matchCol") (EIf (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EVar "header")) (EVar "TLet")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EVar "columnAt") (EVar "input")) (EVar "header")))) (EApp (EApp (EApp (EVar "matchHeaderBinding") (EVar "input")) (EBinOp "+" (EVar "header") (ELit (LInt 1)))) (EVar "matchPos"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "columnAt") (EVar "input")) (EVar "header")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "matchHeaderBinding" (TyFun (TyCon "HintInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "matchHeaderBinding" ((PVar "input") (PVar "i") (PVar "matchPos")) (EBlock (DoLet false false (PVar "namePos") (EIf (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EVar "i")) (EVar "TRec")) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "i"))) (DoExpr (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EVar "namePos")) (arm (PCon "TIdent" PWild) () (EIf (EBinOp "&&" (EBinOp "==" (EBinOp "+" (EVar "namePos") (ELit (LInt 2))) (EVar "matchPos")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EBinOp "+" (EVar "namePos") (ELit (LInt 1)))) (EVar "TEqual"))) (EApp (EVar "Some") (EApp (EApp (EVar "columnAt") (EVar "input")) (EVar "namePos"))) (EVar "None"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "armAfterScrutinee" (TyFun (TyCon "HintInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "armAfterScrutinee" ((PVar "input") (PVar "anchor") (PVar "armCol") (PVar "start") (PVar "left0")) (ELetGroup ((lgb "toks" (clause () (EFieldAccess (EVar "input") "hintTokens"))) (lgb "go" (clause ((PVar "i") (PVar "left") (PVar "stack") (PVar "onArm")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<=" (EVar "left") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks")))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "input") "hintOffsets")))) (EVar "False") (EIf (EVar "otherwise") (EMatch (ETuple (EVar "stack") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (arm (PTuple PWild (POr (PCon "TEof") (PCon "TLexError" PWild))) () (EVar "False")) (arm (PTuple (PList) (PVar "t")) ((GBool (EApp (EVar "isLayoutTok") (EVar "t")))) (EBlock (DoLet false false (PVar "next") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (DoExpr (EBinOp "||" (EBinOp "&&" (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "next"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "next")) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EListLit)) (EVar "onArm"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "next")))) (EApp (EVar "continuesMatch") (EVar "next"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "next")) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EListLit)) (EVar "False"))))))) (arm (PTuple (PList) (PCon "TFatArrow")) () (EApp (EVar "not") (EVar "onArm"))) (arm (PTuple (PList) (POr (PCon "TArrow") (PCon "TEqual") (PCon "TLArrow"))) () (EVar "False")) (arm (PTuple (PList) (PCon "TPipe")) ((GBool (EVar "onArm"))) (EVar "False")) (arm (PTuple PWild (PVar "t")) ((GBool (EApp (EVar "isOpenDelim") (EVar "t")))) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBinOp "::" (EVar "t") (EVar "stack"))) (EVar "onArm"))) (arm (PTuple PWild (PVar "t")) ((GBool (EApp (EVar "isCloseDelim") (EVar "t")))) (EMatch (EVar "stack") (arm (PCons (PVar "open") (PVar "rest")) ((GBool (EApp (EApp (EVar "closes") (EVar "open")) (EVar "t")))) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "rest")) (EVar "onArm"))) (arm PWild () (EVar "False")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "stack")) (EVar "onArm")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "continuesMatch" (clause ((PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "input") "hintOffsets"))) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EListLit (EVar "TPipe") (EVar "TIf") (EVar "TFatArrow"))))) (EBinOp ">" (EApp (EApp (EVar "columnAt") (EVar "input")) (EVar "i")) (EVar "anchor"))) (EBinOp "<=" (EApp (EApp (EVar "columnAt") (EVar "input")) (EVar "i")) (EVar "armCol")))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "start")) (EVar "left0")) (EListLit)) (EVar "True"))))
(DTypeSig false "closes" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyCon "Bool"))))
(DFunDef false "closes" ((PCon "TLParen") (PCon "TRParen")) (EVar "True"))
(DFunDef false "closes" ((PCon "TLBracket") (PCon "TRBracket")) (EVar "True"))
(DFunDef false "closes" ((PCon "TLBracketTight") (PCon "TRBracket")) (EVar "True"))
(DFunDef false "closes" ((PCon "TLArray") (PCon "TRArray")) (EVar "True"))
(DFunDef false "closes" ((PCon "TLBrace") (PCon "TRBrace")) (EVar "True"))
(DFunDef false "closes" (PWild PWild) (EVar "False"))
