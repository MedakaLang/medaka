# META
source_lines=287
stages=DESUGAR,MARK
# SOURCE
-- Raw string literals that end, or begin, where their writer did not mean them to.

import frontend.lex_literal.{copyCharRange, hashRun}
import frontend.lex_token.{Token(..), peekTok}
import frontend.lexer.{tokenize}
import frontend.parse_diagnostic.{
  ParseDiagnostic, ParseDiagnosticKind(..), locateParseProblem
}
import frontend.parse_locate.{LexedText(..)}
import support.source_index.{SourceIndex, offsetToSourcePosition}

-- At a `.` glued to a raw string literal (`p.r"x"`), or at that literal, the
-- token index of the literal; the lexer reads `r"` after a `.` as the
-- literal's prefix, never as a field `r` applied to a string.  A parse stops
-- at the `.` when it gives the field access up and at the literal when it
-- reports the field name it wanted there.
export
rawLiteralAfterDot : LexedText -> Int -> Option Int
rawLiteralAfterDot text pos = match rawLiteralAt text pos
  None => rawLiteralAt text (pos - 1)
  found => found

rawLiteralAt : LexedText -> Int -> Option Int
rawLiteralAt (LexedText { src, toks, offs, ... }) pos =
  if pos < 0 || pos + 1 >= arrayLength offs then
    None
  else match (peekTok toks pos, peekTok toks (pos + 1))
    (TDot, TString _) =>
      let at = arrayGetUnsafe (pos + 1) offs
      let chars = stringToChars src
      if at == arrayGetUnsafe pos offs + 1
        && at < arrayLength chars
        && arrayGetUnsafe at chars == 'r' then
        Some (pos + 1)
      else
        None
    _ => None

-- Whether a raw string of `hashes` hashes opens at `p`.
opensHashed : Array Char -> Int -> Int -> Int -> Bool
opensHashed chars len hashes p =
  p + hashes + 1 < len
    && arrayGetUnsafe p chars == 'r'
    && hashRun chars len (p + 1) == hashes
    && arrayGetUnsafe (p + 1 + hashes) chars == '"'

-- Whether a quote that ends a raw string of `hashes` hashes is at `p`.
closesHashed : Array Char -> Int -> Int -> Int -> Bool
closesHashed chars len hashes p =
  p >= 0
    && p < len
    && arrayGetUnsafe p chars == '"'
    && hashRun chars len (p + 1) >= hashes

-- A source's codepoints beside its tokens and the offsets they start at.
data RawScan = {
  rsChars : Array Char,
  rsLen : Int,
  rsToks : Array Token,
  rsOffs : Array Int,
}

-- The count of hashes of the raw string that is token `i`; 0 for any other.
hashesOfToken : RawScan -> Int -> Int
hashesOfToken scan i = match peekTok scan.rsToks i
  TString _ =>
    let at = arrayGetUnsafe i scan.rsOffs
    if at < scan.rsLen && arrayGetUnsafe at scan.rsChars == 'r' then
      hashRun scan.rsChars scan.rsLen (at + 1)
    else
      0
  _ => 0

-- Whether the text in [from, to) holds an opening of `hashes` hashes.
holdsOpener : Array Char -> Int -> Int -> Int -> Int -> Bool
holdsOpener chars len hashes from to = go from
  where
    go p
      | p >= to = False
      | opensHashed chars len hashes p = True
      | otherwise = go (p + 1)

-- The offset of the first closing quote at or after `from` that no opening
-- after `from` has a literal for.
unopenedClose : Array Char -> Int -> Int -> Int -> Option Int
unopenedClose chars len hashes from = go from
  where
    go p
      | p >= len = None
      | closesHashed chars len hashes p = Some p
      | opensHashed chars len hashes p = skip (p + 2 + hashes)
      | otherwise = go (p + 1)
    skip p
      | p >= len = None
      | closesHashed chars len hashes p = go (p + 1 + hashes)
      | otherwise = skip (p + 1)

-- The line of a codepoint offset.
lineOfOffset : SourceIndex -> Int -> Int
lineOfOffset index offset =
  fst (optionOr (1, 0) (offsetToSourcePosition index offset))

-- The index of the first lex error at or after token `i`, or the count of
-- tokens.
lexErrorFrom : Array Token -> Int -> Int
lexErrorFrom toks i
  | i >= arrayLength toks = i
  | otherwise = match peekTok toks i
    TLexError _ => i
    _ => lexErrorFrom toks (i + 1)

isLexError : Token -> Bool
isLexError (TLexError _) = True
isLexError _ = False

-- Whether the source lexes with no error once its text in [open, after) is
-- one empty string.
lexesWithout : Array Char -> Int -> Int -> Int -> Bool
lexesWithout chars len open after =
  let before = copyCharRange chars 0 open
  let rest = copyCharRange chars after len
  not (any isLexError (tokenize "\{before}\"\"\{rest}"))

-- Whether a token of the stream holds the codepoint at `p`.
inToken : Array Int -> Array Int -> Int -> Bool
inToken offs ends p = go 0
  where
    go j
      | j >= arrayLength offs = False
      | arrayGetUnsafe j offs <= p && p < arrayGetUnsafe j ends = True
      | otherwise = go (j + 1)

-- Whether what is at `p` ends the use of a string before it: the end of the
-- line or of the source, a closing bracket or a comma.
endsUse : Array Char -> Int -> Int -> Bool
endsUse chars len p = p >= len || closes (arrayGetUnsafe p chars)
  where
    closes c =
      c == '\n' || c == '\r' || c == ')' || c == ']' || c == '}' || c == ','

-- Whether the line of the codepoint at `p` is a line comment from its
-- indentation on.
onCommentLine : Array Char -> Int -> Bool
onCommentLine chars p = dashes (lineStart (p - 1))
  where
    lineStart q
      | q < 0 = 0
      | arrayGetUnsafe q chars == '\n' = q + 1
      | otherwise = lineStart (q - 1)
    dashes q
      | q + 1 >= p = False
      | arrayGetUnsafe q chars == ' ' || arrayGetUnsafe q chars == '\t' =
        dashes (q + 1)
      | otherwise =
        arrayGetUnsafe q chars == '-' && arrayGetUnsafe (q + 1) chars == '-'

-- The offset of the closing quote that the raw string opened at `open` and
-- ended before `close` was written to end at: the first quote after
-- `close` with no opening of its own that leaves the source lexing with no
-- error when the string runs on to it. A quote in a comment is passed over:
-- before `errorAt`, where the stream's first lex error is, one that no token
-- holds, and from there on, where there are no tokens, one on a comment
-- line. So is every quote after the first eight.
intendedClose : Array Char ->
  Int ->
  Int ->
  Array Int ->
  Array Int ->
  Int ->
  Int ->
  Int ->
  Option Int
intendedClose chars len hashes offs ends errorAt open close = go close 8
  where
    go from tries = match unopenedClose chars len hashes from
      Some stray if tries > 0 =>
        let next = stray + 1 + hashes
        if isInCode stray && lexesWithout chars len open next then
          Some stray
        else
          go next (tries - 1)
      _ => None
    isInCode stray =
      if stray >= errorAt then
        not (onCommentLine chars stray)
      else
        inToken offs ends stray

-- a hashed raw string that ended early: its count of hashes and the offsets of
-- its opening, its end and the quote it was written to end at
data EarlyEnd = EarlyEnd { hashes : Int, open : Int, close : Int, stray : Int }

-- Whether hashed raw string token `i` ended before its writer meant it to,
-- as its count of hashes and the offsets of its opening, of its end and of
-- the closing quote it was written to end at. One of three signs is asked
-- for beside that quote: the string's text holds an opening of its own count
-- of hashes, as the text of a quoted literal does; the line goes on past the
-- string with something that does not end its use; or the quote is followed
-- by something that does. With `needsOpener` only the first sign counts.
earlyEndOf : RawScan -> Array Int -> Int -> Bool -> Int -> Option EarlyEnd
earlyEndOf scan ends errorAt needsOpener i =
  let chars = scan.rsChars
  let len = scan.rsLen
  let hashes = hashesOfToken scan i
  let open = arrayGetUnsafe i scan.rsOffs
  let close = arrayGetUnsafe i ends
  let held =
    hashes > 0
      && holdsOpener chars len hashes (open + 2 + hashes) (close - 1 - hashes)
  if hashes == 0 || needsOpener && not held then
    None
  else match intendedClose chars len hashes scan.rsOffs ends errorAt open close
    Some stray if held
      || not (endsUse chars len close)
      || endsUse chars len (stray + 1 + hashes) =>
      Some EarlyEnd { hashes, open, close, stray }
    _ => None

-- The raw string of a stream that ended early: the first whose text holds an
-- opening of its own count, else the last before the stream's first lex
-- error, at token `firstError`.
earlyEndIn : RawScan -> Array Int -> Int -> Int -> Option EarlyEnd
earlyEndIn scan ends firstError errorAt = match holder 0
  Some found => Some found
  None => andThen (lastHashed (firstError - 1)) (early False)
  where
    early needsOpener i = earlyEndOf scan ends errorAt needsOpener i
    holder i
      | i >= arrayLength scan.rsToks = None
      | otherwise = match early True i
        Some found => Some found
        None => holder (i + 1)
    lastHashed i
      | i < 0 = None
      | hashesOfToken scan i > 0 = Some i
      | otherwise = lastHashed (i - 1)

-- For a source that did not parse, the hashed raw string that ended before
-- its writer meant it to, because its text holds a quote followed by its
-- count of hashes: what follows such a string is read as code, so the first
-- error of that code is far from its cause. The diagnostic is at the quote
-- and hashes the string ended at. The ends of the tokens are asked for only
-- when one of them is a hashed raw string.
export
rawStringEndedEarly : LexedText -> Option ParseDiagnostic
rawStringEndedEarly text =
  let chars = stringToChars text.src
  let scan = RawScan {
    rsChars = chars,
    rsLen = arrayLength chars,
    rsToks = text.toks,
    rsOffs = text.offs,
  }
  if hashedFrom scan 0 then
    earlyEndDiagnostic scan text.index (text.ends ())
  else
    None

-- Whether a token at or after `i` is a hashed raw string.
hashedFrom : RawScan -> Int -> Bool
hashedFrom scan i
  | i >= arrayLength scan.rsToks = False
  | hashesOfToken scan i > 0 = True
  | otherwise = hashedFrom scan (i + 1)

earlyEndDiagnostic : RawScan ->
  (Unit -> SourceIndex) ->
  Array Int ->
  Option ParseDiagnostic
earlyEndDiagnostic scan index ends =
  let firstError = lexErrorFrom scan.rsToks 0
  let errorAt =
    if firstError < arrayLength scan.rsToks then
      arrayGetUnsafe firstError scan.rsOffs
    else
      scan.rsLen
  map
    ((EarlyEnd { hashes, open, close, stray }) =>
      locateParseProblem
        (index ())
        (close - 1 - hashes)
        close
        (RawStringEndsEarly
          hashes
          (lineOfOffset (index ()) open)
          (lineOfOffset (index ()) stray)))
    (earlyEndIn scan ends firstError errorAt)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lex_literal") ((mem "copyCharRange" false) (mem "hashRun" false))))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "Token" true) (mem "peekTok" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenize" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "ParseDiagnosticKind" true) (mem "locateParseProblem" false))))
(DUse false (UseGroup ("frontend" "parse_locate") ((mem "LexedText" true))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "offsetToSourcePosition" false))))
(DTypeSig true "rawLiteralAfterDot" (TyFun (TyCon "LexedText") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "rawLiteralAfterDot" ((PVar "text") (PVar "pos")) (EMatch (EApp (EApp (EVar "rawLiteralAt") (EVar "text")) (EVar "pos")) (arm (PCon "None") () (EApp (EApp (EVar "rawLiteralAt") (EVar "text")) (EBinOp "-" (EVar "pos") (ELit (LInt 1))))) (arm (PVar "found") () (EVar "found"))))
(DTypeSig false "rawLiteralAt" (TyFun (TyCon "LexedText") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "rawLiteralAt" ((PRec "LexedText" ((rf "src" None) (rf "toks" None) (rf "offs" None)) true) (PVar "pos")) (EIf (EBinOp "||" (EBinOp "<" (EVar "pos") (ELit (LInt 0))) (EBinOp ">=" (EBinOp "+" (EVar "pos") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EVar "offs")))) (EVar "None") (EMatch (ETuple (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (arm (PTuple (PCon "TDot") (PCon "TString" PWild)) () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "offs"))) (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "src"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "at") (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "pos")) (EVar "offs")) (ELit (LInt 1)))) (EBinOp "<" (EVar "at") (EApp (EVar "arrayLength") (EVar "chars")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EVar "chars")) (ELit (LChar "r")))) (EApp (EVar "Some") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "None"))))) (arm PWild () (EVar "None")))))
(DTypeSig false "opensHashed" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "opensHashed" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EBinOp "+" (EVar "p") (EVar "hashes")) (ELit (LInt 1))) (EVar "len")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "p")) (EVar "chars")) (ELit (LChar "r")))) (EBinOp "==" (EApp (EApp (EApp (EVar "hashRun") (EVar "chars")) (EVar "len")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "hashes"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "+" (EVar "p") (ELit (LInt 1))) (EVar "hashes"))) (EVar "chars")) (ELit (LChar "\"")))))
(DTypeSig false "closesHashed" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "closesHashed" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "p") (ELit (LInt 0))) (EBinOp "<" (EVar "p") (EVar "len"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "p")) (EVar "chars")) (ELit (LChar "\"")))) (EBinOp ">=" (EApp (EApp (EApp (EVar "hashRun") (EVar "chars")) (EVar "len")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "hashes"))))
(DData Private "RawScan" () ((variant "RawScan" (ConNamed (field "rsChars" (TyApp (TyCon "Array") (TyCon "Char"))) (field "rsLen" (TyCon "Int")) (field "rsToks" (TyApp (TyCon "Array") (TyCon "Token"))) (field "rsOffs" (TyApp (TyCon "Array") (TyCon "Int")))))) ())
(DTypeSig false "hashesOfToken" (TyFun (TyCon "RawScan") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "hashesOfToken" ((PVar "scan") (PVar "i")) (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "scan") "rsToks")) (EVar "i")) (arm (PCon "TString" PWild) () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "scan") "rsOffs"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EVar "at") (EFieldAccess (EVar "scan") "rsLen")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EFieldAccess (EVar "scan") "rsChars")) (ELit (LChar "r")))) (EApp (EApp (EApp (EVar "hashRun") (EFieldAccess (EVar "scan") "rsChars")) (EFieldAccess (EVar "scan") "rsLen")) (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (ELit (LInt 0)))))) (arm PWild () (ELit (LInt 0)))))
(DTypeSig false "holdsOpener" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "holdsOpener" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "from") (PVar "to")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EIf (EBinOp ">=" (EVar "p") (EVar "to")) (EVar "False") (EIf (EApp (EApp (EApp (EApp (EVar "opensHashed") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "p")) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "from"))))
(DTypeSig false "unopenedClose" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "unopenedClose" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EIf (EBinOp ">=" (EVar "p") (EVar "len")) (EVar "None") (EIf (EApp (EApp (EApp (EApp (EVar "closesHashed") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "p")) (EApp (EVar "Some") (EVar "p")) (EIf (EApp (EApp (EApp (EApp (EVar "opensHashed") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "p")) (EApp (EVar "skip") (EBinOp "+" (EBinOp "+" (EVar "p") (ELit (LInt 2))) (EVar "hashes"))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (lgb "skip" (clause ((PVar "p")) (EIf (EBinOp ">=" (EVar "p") (EVar "len")) (EVar "None") (EIf (EApp (EApp (EApp (EApp (EVar "closesHashed") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "p")) (EApp (EVar "go") (EBinOp "+" (EBinOp "+" (EVar "p") (ELit (LInt 1))) (EVar "hashes"))) (EIf (EVar "otherwise") (EApp (EVar "skip") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "from"))))
(DTypeSig false "lineOfOffset" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineOfOffset" ((PVar "index") (PVar "offset")) (EApp (EVar "fst") (EApp (EApp (EVar "optionOr") (ETuple (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EApp (EVar "offsetToSourcePosition") (EVar "index")) (EVar "offset")))))
(DTypeSig false "lexErrorFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lexErrorFrom" ((PVar "toks") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "i") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TLexError" PWild) () (EVar "i")) (arm PWild () (EApp (EApp (EVar "lexErrorFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isLexError" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isLexError" ((PCon "TLexError" PWild)) (EVar "True"))
(DFunDef false "isLexError" (PWild) (EVar "False"))
(DTypeSig false "lexesWithout" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "lexesWithout" ((PVar "chars") (PVar "len") (PVar "open") (PVar "after")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "chars")) (ELit (LInt 0))) (EVar "open"))) (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "chars")) (EVar "after")) (EVar "len"))) (DoExpr (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "isLexError")) (EApp (EVar "tokenize") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString "\"\""))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "")))))))))
(DTypeSig false "inToken" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "inToken" ((PVar "offs") (PVar "ends") (PVar "p")) (ELetGroup ((lgb "go" (clause ((PVar "j")) (EIf (EBinOp ">=" (EVar "j") (EApp (EVar "arrayLength") (EVar "offs"))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "<=" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "offs")) (EVar "p")) (EBinOp "<" (EVar "p") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "ends")))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "endsUse" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "endsUse" ((PVar "chars") (PVar "len") (PVar "p")) (ELetGroup ((lgb "closes" (clause ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "\n"))) (EBinOp "==" (EVar "c") (ELit (LChar "\r")))) (EBinOp "==" (EVar "c") (ELit (LChar ")")))) (EBinOp "==" (EVar "c") (ELit (LChar "]")))) (EBinOp "==" (EVar "c") (ELit (LChar "}")))) (EBinOp "==" (EVar "c") (ELit (LChar ","))))))) (EBinOp "||" (EBinOp ">=" (EVar "p") (EVar "len")) (EApp (EVar "closes") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "p")) (EVar "chars"))))))
(DTypeSig false "onCommentLine" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "onCommentLine" ((PVar "chars") (PVar "p")) (ELetGroup ((lgb "lineStart" (clause ((PVar "q")) (EIf (EBinOp "<" (EVar "q") (ELit (LInt 0))) (ELit (LInt 0)) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "q")) (EVar "chars")) (ELit (LChar "\n"))) (EBinOp "+" (EVar "q") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EVar "lineStart") (EBinOp "-" (EVar "q") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "dashes" (clause ((PVar "q")) (EIf (EBinOp ">=" (EBinOp "+" (EVar "q") (ELit (LInt 1))) (EVar "p")) (EVar "False") (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "q")) (EVar "chars")) (ELit (LChar " "))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "q")) (EVar "chars")) (ELit (LChar "\t")))) (EApp (EVar "dashes") (EBinOp "+" (EVar "q") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "q")) (EVar "chars")) (ELit (LChar "-"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "q") (ELit (LInt 1)))) (EVar "chars")) (ELit (LChar "-")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "dashes") (EApp (EVar "lineStart") (EBinOp "-" (EVar "p") (ELit (LInt 1)))))))
(DTypeSig false "intendedClose" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))))))))
(DFunDef false "intendedClose" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "offs") (PVar "ends") (PVar "errorAt") (PVar "open") (PVar "close")) (ELetGroup ((lgb "go" (clause ((PVar "from") (PVar "tries")) (EMatch (EApp (EApp (EApp (EApp (EVar "unopenedClose") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "from")) (arm (PCon "Some" (PVar "stray")) ((GBool (EBinOp ">" (EVar "tries") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "next") (EBinOp "+" (EBinOp "+" (EVar "stray") (ELit (LInt 1))) (EVar "hashes"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isInCode") (EVar "stray")) (EApp (EApp (EApp (EApp (EVar "lexesWithout") (EVar "chars")) (EVar "len")) (EVar "open")) (EVar "next"))) (EApp (EVar "Some") (EVar "stray")) (EApp (EApp (EVar "go") (EVar "next")) (EBinOp "-" (EVar "tries") (ELit (LInt 1)))))))) (arm PWild () (EVar "None"))))) (lgb "isInCode" (clause ((PVar "stray")) (EIf (EBinOp ">=" (EVar "stray") (EVar "errorAt")) (EApp (EVar "not") (EApp (EApp (EVar "onCommentLine") (EVar "chars")) (EVar "stray"))) (EApp (EApp (EApp (EVar "inToken") (EVar "offs")) (EVar "ends")) (EVar "stray")))))) (EApp (EApp (EVar "go") (EVar "close")) (ELit (LInt 8)))))
(DData Private "EarlyEnd" () ((variant "EarlyEnd" (ConNamed (field "hashes" (TyCon "Int")) (field "open" (TyCon "Int")) (field "close" (TyCon "Int")) (field "stray" (TyCon "Int"))))) ())
(DTypeSig false "earlyEndOf" (TyFun (TyCon "RawScan") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "EarlyEnd"))))))))
(DFunDef false "earlyEndOf" ((PVar "scan") (PVar "ends") (PVar "errorAt") (PVar "needsOpener") (PVar "i")) (EBlock (DoLet false false (PVar "chars") (EFieldAccess (EVar "scan") "rsChars")) (DoLet false false (PVar "len") (EFieldAccess (EVar "scan") "rsLen")) (DoLet false false (PVar "hashes") (EApp (EApp (EVar "hashesOfToken") (EVar "scan")) (EVar "i"))) (DoLet false false (PVar "open") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "scan") "rsOffs"))) (DoLet false false (PVar "close") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "ends"))) (DoLet false false (PVar "held") (EBinOp "&&" (EBinOp ">" (EVar "hashes") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EVar "holdsOpener") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EBinOp "+" (EBinOp "+" (EVar "open") (ELit (LInt 2))) (EVar "hashes"))) (EBinOp "-" (EBinOp "-" (EVar "close") (ELit (LInt 1))) (EVar "hashes"))))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "hashes") (ELit (LInt 0))) (EBinOp "&&" (EVar "needsOpener") (EApp (EVar "not") (EVar "held")))) (EVar "None") (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "intendedClose") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EFieldAccess (EVar "scan") "rsOffs")) (EVar "ends")) (EVar "errorAt")) (EVar "open")) (EVar "close")) (arm (PCon "Some" (PVar "stray")) ((GBool (EBinOp "||" (EBinOp "||" (EVar "held") (EApp (EVar "not") (EApp (EApp (EApp (EVar "endsUse") (EVar "chars")) (EVar "len")) (EVar "close")))) (EApp (EApp (EApp (EVar "endsUse") (EVar "chars")) (EVar "len")) (EBinOp "+" (EBinOp "+" (EVar "stray") (ELit (LInt 1))) (EVar "hashes")))))) (EApp (EVar "Some") (ERecordCreate "EarlyEnd" ((fa "hashes" (EVar "hashes")) (fa "open" (EVar "open")) (fa "close" (EVar "close")) (fa "stray" (EVar "stray")))))) (arm PWild () (EVar "None")))))))
(DTypeSig false "earlyEndIn" (TyFun (TyCon "RawScan") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "EarlyEnd")))))))
(DFunDef false "earlyEndIn" ((PVar "scan") (PVar "ends") (PVar "firstError") (PVar "errorAt")) (ELetGroup ((lgb "early" (clause ((PVar "needsOpener") (PVar "i")) (EApp (EApp (EApp (EApp (EApp (EVar "earlyEndOf") (EVar "scan")) (EVar "ends")) (EVar "errorAt")) (EVar "needsOpener")) (EVar "i")))) (lgb "holder" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "scan") "rsToks"))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "early") (EVar "True")) (EVar "i")) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EVar "found"))) (arm (PCon "None") () (EApp (EVar "holder") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "lastHashed" (clause ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "None") (EIf (EBinOp ">" (EApp (EApp (EVar "hashesOfToken") (EVar "scan")) (EVar "i")) (ELit (LInt 0))) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EVar "lastHashed") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EMatch (EApp (EVar "holder") (ELit (LInt 0))) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EVar "found"))) (arm (PCon "None") () (EApp (EApp (EVar "andThen") (EApp (EVar "lastHashed") (EBinOp "-" (EVar "firstError") (ELit (LInt 1))))) (EApp (EVar "early") (EVar "False")))))))
(DTypeSig true "rawStringEndedEarly" (TyFun (TyCon "LexedText") (TyApp (TyCon "Option") (TyCon "ParseDiagnostic"))))
(DFunDef false "rawStringEndedEarly" ((PVar "text")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EFieldAccess (EVar "text") "src"))) (DoLet false false (PVar "scan") (ERecordCreate "RawScan" ((fa "rsChars" (EVar "chars")) (fa "rsLen" (EApp (EVar "arrayLength") (EVar "chars"))) (fa "rsToks" (EFieldAccess (EVar "text") "toks")) (fa "rsOffs" (EFieldAccess (EVar "text") "offs"))))) (DoExpr (EIf (EApp (EApp (EVar "hashedFrom") (EVar "scan")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "earlyEndDiagnostic") (EVar "scan")) (EFieldAccess (EVar "text") "index")) (EApp (EFieldAccess (EVar "text") "ends") (ELit LUnit))) (EVar "None")))))
(DTypeSig false "hashedFrom" (TyFun (TyCon "RawScan") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "hashedFrom" ((PVar "scan") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "scan") "rsToks"))) (EVar "False") (EIf (EBinOp ">" (EApp (EApp (EVar "hashesOfToken") (EVar "scan")) (EVar "i")) (ELit (LInt 0))) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "hashedFrom") (EVar "scan")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "earlyEndDiagnostic" (TyFun (TyCon "RawScan") (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "ParseDiagnostic"))))))
(DFunDef false "earlyEndDiagnostic" ((PVar "scan") (PVar "index") (PVar "ends")) (EBlock (DoLet false false (PVar "firstError") (EApp (EApp (EVar "lexErrorFrom") (EFieldAccess (EVar "scan") "rsToks")) (ELit (LInt 0)))) (DoLet false false (PVar "errorAt") (EIf (EBinOp "<" (EVar "firstError") (EApp (EVar "arrayLength") (EFieldAccess (EVar "scan") "rsToks"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "firstError")) (EFieldAccess (EVar "scan") "rsOffs")) (EFieldAccess (EVar "scan") "rsLen"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PRec "EarlyEnd" ((rf "hashes" None) (rf "open" None) (rf "close" None) (rf "stray" None)) false)) (EApp (EApp (EApp (EApp (EVar "locateParseProblem") (EApp (EVar "index") (ELit LUnit))) (EBinOp "-" (EBinOp "-" (EVar "close") (ELit (LInt 1))) (EVar "hashes"))) (EVar "close")) (EApp (EApp (EApp (EVar "RawStringEndsEarly") (EVar "hashes")) (EApp (EApp (EVar "lineOfOffset") (EApp (EVar "index") (ELit LUnit))) (EVar "open"))) (EApp (EApp (EVar "lineOfOffset") (EApp (EVar "index") (ELit LUnit))) (EVar "stray")))))) (EApp (EApp (EApp (EApp (EVar "earlyEndIn") (EVar "scan")) (EVar "ends")) (EVar "firstError")) (EVar "errorAt"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lex_literal") ((mem "copyCharRange" false) (mem "hashRun" false))))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "Token" true) (mem "peekTok" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenize" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "ParseDiagnosticKind" true) (mem "locateParseProblem" false))))
(DUse false (UseGroup ("frontend" "parse_locate") ((mem "LexedText" true))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "offsetToSourcePosition" false))))
(DTypeSig true "rawLiteralAfterDot" (TyFun (TyCon "LexedText") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "rawLiteralAfterDot" ((PVar "text") (PVar "pos")) (EMatch (EApp (EApp (EVar "rawLiteralAt") (EVar "text")) (EVar "pos")) (arm (PCon "None") () (EApp (EApp (EVar "rawLiteralAt") (EVar "text")) (EBinOp "-" (EVar "pos") (ELit (LInt 1))))) (arm (PVar "found") () (EVar "found"))))
(DTypeSig false "rawLiteralAt" (TyFun (TyCon "LexedText") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "rawLiteralAt" ((PRec "LexedText" ((rf "src" None) (rf "toks" None) (rf "offs" None)) true) (PVar "pos")) (EIf (EBinOp "||" (EBinOp "<" (EVar "pos") (ELit (LInt 0))) (EBinOp ">=" (EBinOp "+" (EVar "pos") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EVar "offs")))) (EVar "None") (EMatch (ETuple (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (arm (PTuple (PCon "TDot") (PCon "TString" PWild)) () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "offs"))) (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "src"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "at") (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "pos")) (EVar "offs")) (ELit (LInt 1)))) (EBinOp "<" (EVar "at") (EApp (EVar "arrayLength") (EVar "chars")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EVar "chars")) (ELit (LChar "r")))) (EApp (EVar "Some") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "None"))))) (arm PWild () (EVar "None")))))
(DTypeSig false "opensHashed" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "opensHashed" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EBinOp "+" (EVar "p") (EVar "hashes")) (ELit (LInt 1))) (EVar "len")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "p")) (EVar "chars")) (ELit (LChar "r")))) (EBinOp "==" (EApp (EApp (EApp (EVar "hashRun") (EVar "chars")) (EVar "len")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "hashes"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "+" (EVar "p") (ELit (LInt 1))) (EVar "hashes"))) (EVar "chars")) (ELit (LChar "\"")))))
(DTypeSig false "closesHashed" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "closesHashed" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "p") (ELit (LInt 0))) (EBinOp "<" (EVar "p") (EVar "len"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "p")) (EVar "chars")) (ELit (LChar "\"")))) (EBinOp ">=" (EApp (EApp (EApp (EVar "hashRun") (EVar "chars")) (EVar "len")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "hashes"))))
(DData Private "RawScan" () ((variant "RawScan" (ConNamed (field "rsChars" (TyApp (TyCon "Array") (TyCon "Char"))) (field "rsLen" (TyCon "Int")) (field "rsToks" (TyApp (TyCon "Array") (TyCon "Token"))) (field "rsOffs" (TyApp (TyCon "Array") (TyCon "Int")))))) ())
(DTypeSig false "hashesOfToken" (TyFun (TyCon "RawScan") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "hashesOfToken" ((PVar "scan") (PVar "i")) (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "scan") "rsToks")) (EVar "i")) (arm (PCon "TString" PWild) () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "scan") "rsOffs"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EVar "at") (EFieldAccess (EVar "scan") "rsLen")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EFieldAccess (EVar "scan") "rsChars")) (ELit (LChar "r")))) (EApp (EApp (EApp (EVar "hashRun") (EFieldAccess (EVar "scan") "rsChars")) (EFieldAccess (EVar "scan") "rsLen")) (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (ELit (LInt 0)))))) (arm PWild () (ELit (LInt 0)))))
(DTypeSig false "holdsOpener" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "holdsOpener" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "from") (PVar "to")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EIf (EBinOp ">=" (EVar "p") (EVar "to")) (EVar "False") (EIf (EApp (EApp (EApp (EApp (EVar "opensHashed") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "p")) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "from"))))
(DTypeSig false "unopenedClose" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "unopenedClose" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EIf (EBinOp ">=" (EVar "p") (EVar "len")) (EVar "None") (EIf (EApp (EApp (EApp (EApp (EVar "closesHashed") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "p")) (EApp (EVar "Some") (EVar "p")) (EIf (EApp (EApp (EApp (EApp (EVar "opensHashed") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "p")) (EApp (EVar "skip") (EBinOp "+" (EBinOp "+" (EVar "p") (ELit (LInt 2))) (EVar "hashes"))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (lgb "skip" (clause ((PVar "p")) (EIf (EBinOp ">=" (EVar "p") (EVar "len")) (EVar "None") (EIf (EApp (EApp (EApp (EApp (EVar "closesHashed") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "p")) (EApp (EVar "go") (EBinOp "+" (EBinOp "+" (EVar "p") (ELit (LInt 1))) (EVar "hashes"))) (EIf (EVar "otherwise") (EApp (EVar "skip") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "from"))))
(DTypeSig false "lineOfOffset" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineOfOffset" ((PVar "index") (PVar "offset")) (EApp (EVar "fst") (EApp (EApp (EVar "optionOr") (ETuple (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EApp (EVar "offsetToSourcePosition") (EMethodRef "index")) (EVar "offset")))))
(DTypeSig false "lexErrorFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lexErrorFrom" ((PVar "toks") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "i") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TLexError" PWild) () (EVar "i")) (arm PWild () (EApp (EApp (EVar "lexErrorFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isLexError" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isLexError" ((PCon "TLexError" PWild)) (EVar "True"))
(DFunDef false "isLexError" (PWild) (EVar "False"))
(DTypeSig false "lexesWithout" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "lexesWithout" ((PVar "chars") (PVar "len") (PVar "open") (PVar "after")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "chars")) (ELit (LInt 0))) (EVar "open"))) (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "chars")) (EVar "after")) (EVar "len"))) (DoExpr (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "isLexError")) (EApp (EVar "tokenize") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString "\"\""))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "")))))))))
(DTypeSig false "inToken" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "inToken" ((PVar "offs") (PVar "ends") (PVar "p")) (ELetGroup ((lgb "go" (clause ((PVar "j")) (EIf (EBinOp ">=" (EVar "j") (EApp (EVar "arrayLength") (EVar "offs"))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "<=" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "offs")) (EVar "p")) (EBinOp "<" (EVar "p") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "ends")))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "endsUse" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "endsUse" ((PVar "chars") (PVar "len") (PVar "p")) (ELetGroup ((lgb "closes" (clause ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "\n"))) (EBinOp "==" (EVar "c") (ELit (LChar "\r")))) (EBinOp "==" (EVar "c") (ELit (LChar ")")))) (EBinOp "==" (EVar "c") (ELit (LChar "]")))) (EBinOp "==" (EVar "c") (ELit (LChar "}")))) (EBinOp "==" (EVar "c") (ELit (LChar ","))))))) (EBinOp "||" (EBinOp ">=" (EVar "p") (EVar "len")) (EApp (EVar "closes") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "p")) (EVar "chars"))))))
(DTypeSig false "onCommentLine" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "onCommentLine" ((PVar "chars") (PVar "p")) (ELetGroup ((lgb "lineStart" (clause ((PVar "q")) (EIf (EBinOp "<" (EVar "q") (ELit (LInt 0))) (ELit (LInt 0)) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "q")) (EVar "chars")) (ELit (LChar "\n"))) (EBinOp "+" (EVar "q") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EVar "lineStart") (EBinOp "-" (EVar "q") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "dashes" (clause ((PVar "q")) (EIf (EBinOp ">=" (EBinOp "+" (EVar "q") (ELit (LInt 1))) (EVar "p")) (EVar "False") (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "q")) (EVar "chars")) (ELit (LChar " "))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "q")) (EVar "chars")) (ELit (LChar "\t")))) (EApp (EVar "dashes") (EBinOp "+" (EVar "q") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "q")) (EVar "chars")) (ELit (LChar "-"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "q") (ELit (LInt 1)))) (EVar "chars")) (ELit (LChar "-")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "dashes") (EApp (EVar "lineStart") (EBinOp "-" (EVar "p") (ELit (LInt 1)))))))
(DTypeSig false "intendedClose" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))))))))
(DFunDef false "intendedClose" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "offs") (PVar "ends") (PVar "errorAt") (PVar "open") (PVar "close")) (ELetGroup ((lgb "go" (clause ((PVar "from") (PVar "tries")) (EMatch (EApp (EApp (EApp (EApp (EVar "unopenedClose") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "from")) (arm (PCon "Some" (PVar "stray")) ((GBool (EBinOp ">" (EVar "tries") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "next") (EBinOp "+" (EBinOp "+" (EVar "stray") (ELit (LInt 1))) (EVar "hashes"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isInCode") (EVar "stray")) (EApp (EApp (EApp (EApp (EVar "lexesWithout") (EVar "chars")) (EVar "len")) (EVar "open")) (EVar "next"))) (EApp (EVar "Some") (EVar "stray")) (EApp (EApp (EVar "go") (EVar "next")) (EBinOp "-" (EVar "tries") (ELit (LInt 1)))))))) (arm PWild () (EVar "None"))))) (lgb "isInCode" (clause ((PVar "stray")) (EIf (EBinOp ">=" (EVar "stray") (EVar "errorAt")) (EApp (EVar "not") (EApp (EApp (EVar "onCommentLine") (EVar "chars")) (EVar "stray"))) (EApp (EApp (EApp (EVar "inToken") (EVar "offs")) (EVar "ends")) (EVar "stray")))))) (EApp (EApp (EVar "go") (EVar "close")) (ELit (LInt 8)))))
(DData Private "EarlyEnd" () ((variant "EarlyEnd" (ConNamed (field "hashes" (TyCon "Int")) (field "open" (TyCon "Int")) (field "close" (TyCon "Int")) (field "stray" (TyCon "Int"))))) ())
(DTypeSig false "earlyEndOf" (TyFun (TyCon "RawScan") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "EarlyEnd"))))))))
(DFunDef false "earlyEndOf" ((PVar "scan") (PVar "ends") (PVar "errorAt") (PVar "needsOpener") (PVar "i")) (EBlock (DoLet false false (PVar "chars") (EFieldAccess (EVar "scan") "rsChars")) (DoLet false false (PVar "len") (EFieldAccess (EVar "scan") "rsLen")) (DoLet false false (PVar "hashes") (EApp (EApp (EVar "hashesOfToken") (EVar "scan")) (EVar "i"))) (DoLet false false (PVar "open") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "scan") "rsOffs"))) (DoLet false false (PVar "close") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "ends"))) (DoLet false false (PVar "held") (EBinOp "&&" (EBinOp ">" (EVar "hashes") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EVar "holdsOpener") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EBinOp "+" (EBinOp "+" (EVar "open") (ELit (LInt 2))) (EVar "hashes"))) (EBinOp "-" (EBinOp "-" (EVar "close") (ELit (LInt 1))) (EVar "hashes"))))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "hashes") (ELit (LInt 0))) (EBinOp "&&" (EVar "needsOpener") (EApp (EVar "not") (EVar "held")))) (EVar "None") (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "intendedClose") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EFieldAccess (EVar "scan") "rsOffs")) (EVar "ends")) (EVar "errorAt")) (EVar "open")) (EVar "close")) (arm (PCon "Some" (PVar "stray")) ((GBool (EBinOp "||" (EBinOp "||" (EVar "held") (EApp (EVar "not") (EApp (EApp (EApp (EVar "endsUse") (EVar "chars")) (EVar "len")) (EVar "close")))) (EApp (EApp (EApp (EVar "endsUse") (EVar "chars")) (EVar "len")) (EBinOp "+" (EBinOp "+" (EVar "stray") (ELit (LInt 1))) (EVar "hashes")))))) (EApp (EVar "Some") (ERecordCreate "EarlyEnd" ((fa "hashes" (EVar "hashes")) (fa "open" (EVar "open")) (fa "close" (EVar "close")) (fa "stray" (EVar "stray")))))) (arm PWild () (EVar "None")))))))
(DTypeSig false "earlyEndIn" (TyFun (TyCon "RawScan") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "EarlyEnd")))))))
(DFunDef false "earlyEndIn" ((PVar "scan") (PVar "ends") (PVar "firstError") (PVar "errorAt")) (ELetGroup ((lgb "early" (clause ((PVar "needsOpener") (PVar "i")) (EApp (EApp (EApp (EApp (EApp (EVar "earlyEndOf") (EVar "scan")) (EVar "ends")) (EVar "errorAt")) (EVar "needsOpener")) (EVar "i")))) (lgb "holder" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "scan") "rsToks"))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "early") (EVar "True")) (EVar "i")) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EVar "found"))) (arm (PCon "None") () (EApp (EVar "holder") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "lastHashed" (clause ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "None") (EIf (EBinOp ">" (EApp (EApp (EVar "hashesOfToken") (EVar "scan")) (EVar "i")) (ELit (LInt 0))) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EVar "lastHashed") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EMatch (EApp (EVar "holder") (ELit (LInt 0))) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EVar "found"))) (arm (PCon "None") () (EApp (EApp (EMethodRef "andThen") (EApp (EVar "lastHashed") (EBinOp "-" (EVar "firstError") (ELit (LInt 1))))) (EApp (EVar "early") (EVar "False")))))))
(DTypeSig true "rawStringEndedEarly" (TyFun (TyCon "LexedText") (TyApp (TyCon "Option") (TyCon "ParseDiagnostic"))))
(DFunDef false "rawStringEndedEarly" ((PVar "text")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EFieldAccess (EVar "text") "src"))) (DoLet false false (PVar "scan") (ERecordCreate "RawScan" ((fa "rsChars" (EVar "chars")) (fa "rsLen" (EApp (EVar "arrayLength") (EVar "chars"))) (fa "rsToks" (EFieldAccess (EVar "text") "toks")) (fa "rsOffs" (EFieldAccess (EVar "text") "offs"))))) (DoExpr (EIf (EApp (EApp (EVar "hashedFrom") (EVar "scan")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "earlyEndDiagnostic") (EVar "scan")) (EFieldAccess (EVar "text") "index")) (EApp (EFieldAccess (EVar "text") "ends") (ELit LUnit))) (EVar "None")))))
(DTypeSig false "hashedFrom" (TyFun (TyCon "RawScan") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "hashedFrom" ((PVar "scan") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "scan") "rsToks"))) (EVar "False") (EIf (EBinOp ">" (EApp (EApp (EVar "hashesOfToken") (EVar "scan")) (EVar "i")) (ELit (LInt 0))) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "hashedFrom") (EVar "scan")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "earlyEndDiagnostic" (TyFun (TyCon "RawScan") (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "ParseDiagnostic"))))))
(DFunDef false "earlyEndDiagnostic" ((PVar "scan") (PVar "index") (PVar "ends")) (EBlock (DoLet false false (PVar "firstError") (EApp (EApp (EVar "lexErrorFrom") (EFieldAccess (EVar "scan") "rsToks")) (ELit (LInt 0)))) (DoLet false false (PVar "errorAt") (EIf (EBinOp "<" (EVar "firstError") (EApp (EVar "arrayLength") (EFieldAccess (EVar "scan") "rsToks"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "firstError")) (EFieldAccess (EVar "scan") "rsOffs")) (EFieldAccess (EVar "scan") "rsLen"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PRec "EarlyEnd" ((rf "hashes" None) (rf "open" None) (rf "close" None) (rf "stray" None)) false)) (EApp (EApp (EApp (EApp (EVar "locateParseProblem") (EApp (EMethodRef "index") (ELit LUnit))) (EBinOp "-" (EBinOp "-" (EVar "close") (ELit (LInt 1))) (EVar "hashes"))) (EVar "close")) (EApp (EApp (EApp (EVar "RawStringEndsEarly") (EVar "hashes")) (EApp (EApp (EVar "lineOfOffset") (EApp (EMethodRef "index") (ELit LUnit))) (EVar "open"))) (EApp (EApp (EVar "lineOfOffset") (EApp (EMethodRef "index") (ELit LUnit))) (EVar "stray")))))) (EApp (EApp (EApp (EApp (EVar "earlyEndIn") (EVar "scan")) (EVar "ends")) (EVar "firstError")) (EVar "errorAt"))))))
