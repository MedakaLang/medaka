# META
source_lines=597
stages=DESUGAR,MARK
# SOURCE
import frontend.parse_diagnostic.{ParseDiagnosticKind(..)}
import frontend.lex_token.{Token(..), RawTok(..)}
import frontend.lex_literal.{
  LiteralFlavor(..), LiteralPart(..), LiteralCursor(..), LiteralRead(..),
  LiteralStop(..), LexError(..), readLiteral, readCharacter, readByteLiteral,
  readRawLiteral, hashRun, charAt, identEnd, copyCharRange, dedentSegments,
  dedentTripleInterp
}
import frontend.lex_number.{readNumber, missingWhole}
import list.{reverse}
import support.char.{
  isSp, isTab, isNL, isCR, isQuote, isApos, isBackslash, isBacktick, isSpace,
  isDigit, isLower, isUpper, isAlnum
}

-- ── Keywords ────────────────────────────────────────────────────────────────

-- A word of this table can never name anything; every other lowercase word can.
-- `True` and `False` start uppercase and do not reach it.
--
-- `mut` and `function` are here although no construct uses them: each began a removed
-- one, and without the reserved word that construct reads as ordinary code (`let mut x`
-- applies `mut`), so its writer would get a later and vaguer error.  `record` is a name
-- like any other: the removed declaration has a shape that valid code cannot have,
-- which `recordHead` in parse_prescan.mdk recognises.  To free `mut` or `function`,
-- give its form there such a shape, with the proof that no valid program has it.
keywordOrIdent : String -> Token
keywordOrIdent "let" = TLet
keywordOrIdent "rec" = TRec
keywordOrIdent "with" = TWith
keywordOrIdent "mut" = TMut
keywordOrIdent "in" = TIn
keywordOrIdent "if" = TIf
keywordOrIdent "then" = TThen
keywordOrIdent "else" = TElse
keywordOrIdent "match" = TMatch
keywordOrIdent "data" = TData
keywordOrIdent "interface" = TInterface
keywordOrIdent "default" = TDefault
keywordOrIdent "impl" = TImpl
keywordOrIdent "import" = TImport
keywordOrIdent "export" = TExport
keywordOrIdent "public" = TPublic
keywordOrIdent "where" = TWhere
keywordOrIdent "of" = TOf
keywordOrIdent "do" = TDo
keywordOrIdent "defer" = TDefer
keywordOrIdent "as" = TAs
keywordOrIdent "extern" = TExtern
keywordOrIdent "requires" = TRequires
keywordOrIdent "deriving" = TDeriving
keywordOrIdent "type" = TType
keywordOrIdent "newtype" = TNewtype
keywordOrIdent "prop" = TProp
keywordOrIdent "test" = TTest
keywordOrIdent "bench" = TBench
keywordOrIdent "effect" = TEffect
keywordOrIdent "function" = TFunction
keywordOrIdent s = TIdent s

identToken : Array Char -> Int -> Int -> Token
identToken src pos e
  | charAt src pos == '_' && e - pos == 1 = TUnderscore
  | kwCandidate src pos e = keywordOrIdent (copyCharRange src pos e)
  | otherwise = TIdent (copyCharRange src pos e)

-- Necessary condition for `keywordOrIdent` to match: every keyword spelling is
-- 2 to 9 chars and starts with one of the letters below. Identifiers failing it
-- skip the keyword chain entirely (they still get `TIdent`, as the chain's
-- fall-through would give). Keep in step with the `keywordOrIdent` clauses.
kwCandidate : Array Char -> Int -> Int -> Bool
kwCandidate src pos e =
  let n = e - pos
  n >= 2 && n <= 9 && kwStart (charAt src pos)

kwStart : Char -> Bool
kwStart 'a' = True
kwStart 'b' = True
kwStart 'd' = True
kwStart 'e' = True
kwStart 'f' = True
kwStart 'i' = True
kwStart 'l' = True
kwStart 'm' = True
kwStart 'n' = True
kwStart 'o' = True
kwStart 'p' = True
kwStart 'r' = True
kwStart 't' = True
kwStart 'w' = True
kwStart _ = False

-- ── Cursor ──────────────────────────────────────────────────────────────────

-- `CodeFrame` is ordinary code.  A `HoleFrame` is the inside of a literal's `\{…}`: the
-- flavor of that literal, the offset of its opening quote, the number of braces open
-- in the hole, and the frame the literal was read in, which its end returns to.
data LexFrame = CodeFrame | HoleFrame LiteralFlavor Int Int LexFrame

data ScanCursor = ScanCursor {
  cursorSource : Array Char,
  cursorPos : Ref Int,
  cursorFrame : Ref LexFrame,
}

export
scanRaw : String -> List RawTok
scanRaw s = scanRawChars (stringToChars s)

export
scanRawChars : Array Char -> List RawTok
scanRawChars src = dedentTripleInterp (scanRawUndedentedChars src)

export
scanRawUndedentedChars : Array Char -> List RawTok
scanRawUndedentedChars src = scan ScanCursor {
  cursorSource = src,
  cursorPos = Ref 0,
  cursorFrame = Ref CodeFrame,
}

-- A function of its own, which the Wasm emitter compiles to a loop: a token takes no
-- frame of a browser's stack.
scan : ScanCursor -> List RawTok
scan cursor = match scanOne cursor !cursor.cursorPos
  end@(REnd _) => [end]
  token => token :: scan cursor

moveTo : ScanCursor -> Int -> RawTok -> RawTok
moveTo cursor next token =
  cursor.cursorPos := next
  token

emit : ScanCursor -> Token -> Int -> Int -> RawTok
emit cursor token start end = moveTo cursor end (RTok token start end)

-- An error is the last token before the end of the source.
fail : ScanCursor -> LexError -> RawTok
fail cursor (LexError kind start end) =
  moveTo
    cursor
    (arrayLength cursor.cursorSource)
    (RTok (TLexError kind) start end)

-- The token of a literal that begins at `start`, from what its reader answered.
emitRead : ScanCursor ->
  Int ->
  (a -> Token) ->
  Result LexError (a, Int) ->
  RawTok
emitRead cursor start token (Ok (value, end)) =
  emit cursor (token value) start end
emitRead cursor _ _ (Err problem) = fail cursor problem

-- ── One token ───────────────────────────────────────────────────────────────

-- The token at or after `pos`.
scanOne : ScanCursor -> Int -> RawTok
scanOne cursor pos =
  let src = cursor.cursorSource
  if pos >= arrayLength src then
    REnd (arrayLength src)
  else
    scanAt cursor src pos (arrayGetUnsafe pos src)

scanAt : ScanCursor -> Array Char -> Int -> Char -> RawTok
scanAt cursor src pos c
  | isSpace c = scanOne cursor (pos + 1)
  | isNL c || isCR c = scanNewline cursor src pos
  | isLower c = scanWord cursor src pos
  | isUpper c =
    let end = identEnd src (pos + 1)
    emit cursor (TUpper (copyCharRange src pos end)) pos end
  | isDigit c = emitRead cursor pos identity (readNumber src pos)
  | isQuote c = scanLiteral cursor !cursor.cursorFrame (openingLiteral src pos)
  | isApos c = emitRead cursor pos TChar (readCharacter src pos)
  | isBacktick c = scanBacktick cursor src pos
  | c == '_' =
    let end = identEnd src (pos + 1)
    emit cursor (identToken src pos end) pos end
  | c == '-' && charAt src (pos + 1) == '-' = scanLineComment cursor src pos
  | c == '#' && pos == 0 && charAt src 1 == '!' = scanLineComment cursor src pos
  | c == '{' && charAt src (pos + 1) == '-' = scanBlockComment cursor src pos
  | otherwise = scanOp cursor src pos c

-- A name or a keyword, or the byte or raw literal that a `b` or an `r` opens.
scanWord : ScanCursor -> Array Char -> Int -> RawTok
scanWord cursor src pos
  | opensByteLiteral src pos = scanByte cursor src pos
  -- The token starts at the `r`, so a reader of its source text sees the prefix.
  | opensRawLiteral src pos =
    emitRead cursor pos TString (readRawLiteral src pos)
  | otherwise =
    let end = identEnd src (pos + 1)
    emit cursor (identToken src pos end) pos end

-- With no closing backtick the token ends where the source does.
scanBacktick : ScanCursor -> Array Char -> Int -> RawTok
scanBacktick cursor src pos =
  let close = findFrom isBacktick src (pos + 1)
  emit
    cursor
    (TBacktickIdent (copyCharRange src (pos + 1) close))
    pos
    (min (close + 1) (arrayLength src))

-- The first position from `p0` on whose character is a `wanted` one, or the end.
findFrom : (Char -> Bool) -> Array Char -> Int -> Int
findFrom wanted src p0 = go p0
  where
    go p
      | p >= arrayLength src || wanted (arrayGetUnsafe p src) = p
      | otherwise = go (p + 1)

-- ── Comments and newlines ───────────────────────────────────────────────────

scanLineComment : ScanCursor -> Array Char -> Int -> RawTok
scanLineComment cursor src pos =
  let end = findFrom (c => isNL c || isCR c) src pos
  moveTo cursor end (RComment pos end)

scanBlockComment : ScanCursor -> Array Char -> Int -> RawTok
scanBlockComment cursor src pos = match blockCommentEnd src (pos + 2)
  Some end => moveTo cursor end (RComment pos end)
  None => fail cursor (LexError UnterminatedComment pos (arrayLength src))

-- The position after the `-}` that closes a comment whose text begins at `p0`; block
-- comments nest.
blockCommentEnd : Array Char -> Int -> Option Int
blockCommentEnd src p0 = go p0 1
  where
    go p depth
      | depth == 0 = Some p
      | p >= arrayLength src = None
      | otherwise = match (arrayGetUnsafe p src, charAt src (p + 1))
        ('{', '-') => go (p + 2) (depth + 1)
        ('-', '}') => go (p + 2) (depth - 1)
        _ => go (p + 1) depth

-- A line break and the blank lines after it are one newline, which a comment or an
-- operator at the start of the next line removes.
scanNewline : ScanCursor -> Array Char -> Int -> RawTok
scanNewline cursor src pos =
  let (indent, next) = nextLine src pos
  if startsComment src next then
    scanOne cursor next
  else match leadingOp src next
    Some (token, width) => emit cursor token next (next + width)
    None => moveTo cursor next (RNewline indent pos)

-- The indentation of the next line that holds something, and where it starts.  The
-- end of the source is in column 0 whatever spaces lead to it: a last line of spaces
-- alone is blank, and opens no block.
nextLine : Array Char -> Int -> (Int, Int)
nextLine src p0 = go p0 0
  where
    go p indent
      | p >= arrayLength src = (0, p)
      | otherwise = goAt p indent (arrayGetUnsafe p src)
    goAt p indent c
      | isNL c || isCR c = go (p + 1) 0
      | isSp c = go (p + 1) (indent + 1)
      | isTab c = go (p + 1) ((indent / 8 + 1) * 8)
      | otherwise = (indent, p)

startsComment : Array Char -> Int -> Bool
startsComment src p =
  charAt src (p + 1) == '-' && (charAt src p == '-' || charAt src p == '{')

-- The operator at `p` that goes on with the expression of the line before, and its
-- width.  A `-` does so with a space after it, else it is a negation.
leadingOp : Array Char -> Int -> Option (Token, Int)
leadingOp src p =
  let c = charAt src p
  let next = charAt src (p + 1)
  match pairOp c next
    Some token => if continuesLine token then Some (token, 2) else None
    None => match c
      '-' if isSp next => Some (TMinus, 1)
      '+' => Some (TPlus, 1)
      '*' => Some (TStar, 1)
      '/' => Some (TSlash, 1)
      '%' => Some (TMod, 1)
      '<' => Some (TLt, 1)
      '>' => Some (TGt, 1)
      _ => None

continuesLine : Token -> Bool
continuesLine TPipeRight = True
continuesLine TRCompose = True
continuesLine TLCompose = True
continuesLine TLeq = True
continuesLine TGeq = True
continuesLine TAnd = True
continuesLine TOr = True
continuesLine TPlusPlus = True
continuesLine TCons = True
continuesLine TEqEq = True
continuesLine TNeq = True
continuesLine _ = False

-- ── String literals and their holes ─────────────────────────────────────────

openingLiteral : Array Char -> Int -> LiteralCursor
openingLiteral src quote =
  if isQuote (charAt src (quote + 1)) && isQuote (charAt src (quote + 2)) then
    LiteralCursor (quote + 3) quote TripleLiteral InitialLiteral False
  else
    LiteralCursor (quote + 1) quote PlainLiteral InitialLiteral False

-- The part of a literal from `at` to its end or its next hole.  `outer` is the frame
-- the literal was read in.
scanLiteral : ScanCursor -> LexFrame -> LiteralCursor -> RawTok
scanLiteral cursor outer at = match readLiteral cursor.cursorSource at
  Err problem => fail cursor problem
  Ok (LiteralRead text next LiteralClose leading) =>
    cursor.cursorFrame := outer
    moveTo cursor next (closedLiteral at text next leading)
  Ok (LiteralRead text next LiteralHole _) =>
    cursor.cursorFrame := HoleFrame at.literalFlavor at.literalQuoteOpen 1 outer
    moveTo cursor next (openedHole at text next)

closedLiteral : LiteralCursor -> String -> Int -> Bool -> RawTok
closedLiteral at text next leading = match (at.literalPart, at.literalFlavor)
  (InitialLiteral, TripleLiteral) if leading =>
    RTok (TString (dedentOne text)) at.literalQuoteOpen next
  (InitialLiteral, _) => RTok (TString text) at.literalQuoteOpen next
  (ContinuedLiteral, PlainLiteral) => RTok (TInterpEnd text) (next - 1) next
  (ContinuedLiteral, TripleLiteral) => RTok (TInterpEnd text) (next - 3) next

openedHole : LiteralCursor -> String -> Int -> RawTok
openedHole at text next = match (at.literalPart, at.literalFlavor)
  (InitialLiteral, PlainLiteral) =>
    RTok (TInterpOpen text) at.literalQuoteOpen next
  (InitialLiteral, TripleLiteral) =>
    RTripleInterpOpen text at.literalQuoteOpen next
  (ContinuedLiteral, _) => RTok (TInterpMid text) (next - 2) next

dedentOne : String -> String
-- Dedents one lexed segment; unrelated to string.dedent, which works on whole text.
-- lint-disable-next-line rule-stdlib-reimpl
dedentOne s = match dedentSegments [s]
  [v] => v
  _ => s

openBrace : ScanCursor -> Int -> RawTok
openBrace cursor pos =
  match !cursor.cursorFrame
    CodeFrame => ()
    HoleFrame flavor quote braces outer =>
      cursor.cursorFrame := HoleFrame flavor quote (braces + 1) outer
  emit cursor TLBrace pos (pos + 1)

-- The `}` that closes a hole goes on with its literal.
closeBrace : ScanCursor -> Int -> RawTok
closeBrace cursor pos = match !cursor.cursorFrame
  CodeFrame => emit cursor TRBrace pos (pos + 1)
  HoleFrame flavor quote 1 outer =>
    scanLiteral
      cursor
      outer
      (LiteralCursor (pos + 1) quote flavor ContinuedLiteral False)
  HoleFrame flavor quote braces outer =>
    cursor.cursorFrame := HoleFrame flavor quote (braces - 1) outer
    emit cursor TRBrace pos (pos + 1)

-- ── Byte and raw literals ───────────────────────────────────────────────────

-- A `b'` at a token start commits to a byte literal only when a backslash
-- follows (an escape) or one character, optionally with combining marks,
-- closes with `'`.  Anything else (b'', b'ab', b',b', b'+b') is a
-- primed name and lexes as an identifier.
opensByteLiteral : Array Char -> Int -> Bool
opensByteLiteral src pos =
  charAt src pos == 'b'
    && isApos (charAt src (pos + 1))
    && pos + 2 < arrayLength src
    && not (afterIdentChar src pos)
    && (isBackslash (charAt src (pos + 2)) || singleCharBody src (pos + 2))

singleCharBody : Array Char -> Int -> Bool
singleCharBody src p =
  not (isApos (charAt src p))
    && isApos (charAt src (findFrom (not << isCombiningMark) src (p + 1)))

isCombiningMark : Char -> Bool
isCombiningMark c = charCode c >= 768 && charCode c <= 879

-- `r` opens a raw literal when it does not continue an identifier and the
-- `"` follows with no space, straight away or after a run of `#`.
opensRawLiteral : Array Char -> Int -> Bool
opensRawLiteral src pos =
  charAt src pos == 'r'
    && isQuote (charAt src (pos + 1 + hashRun src (arrayLength src) (pos + 1)))
    && not (afterIdentChar src pos)

afterIdentChar : Array Char -> Int -> Bool
afterIdentChar src pos = pos > 0 && isAlnum (charAt src (pos - 1))

-- `b'x'` is a byte literal wherever `opensByteLiteral` commits to one; a
-- malformed committed literal is an error, never an identifier.
scanByte : ScanCursor -> Array Char -> Int -> RawTok
scanByte cursor src pos = match readByteLiteral src pos
  Ok (_, next) if byteLiteralIsName src pos next =>
    let old = copyCharRange src pos next
    fail cursor (LexError (ByteLikeIdent old (byteRename src pos)) pos next)
  read => emitRead cursor pos TByte read

-- A name spelled like a byte literal: glued to more identifier characters, right
-- after a binder keyword, or opening a line (a top-level binding).
byteLiteralIsName : Array Char -> Int -> Int -> Bool
byteLiteralIsName src pos next =
  isAlnum (charAt src next) || atLineStart src pos || afterBinderKeyword src pos

atLineStart : Array Char -> Int -> Bool
atLineStart src pos = pos == 0 || isNL (charAt src (pos - 1))

afterBinderKeyword : Array Char -> Int -> Bool
afterBinderKeyword src pos =
  let end = blanksStart src pos
  wordEndsAt src end "let"
    || wordEndsAt src end "rec"
    || wordEndsAt src end "mut"

-- Where the run of spaces that ends at `p` begins.
blanksStart : Array Char -> Int -> Int
blanksStart src p
  | p > 0 && isSp (charAt src (p - 1)) = blanksStart src (p - 1)
  | otherwise = p

-- Is the text before `end` the three-letter `word`, and no longer identifier's tail?
wordEndsAt : Array Char -> Int -> String -> Bool
wordEndsAt src end word =
  end >= 3
    && copyCharRange src (end - 3) end == word
    && not (afterIdentChar src (end - 3))

byteRename : Array Char -> Int -> String
byteRename src pos =
  let c = charAt src (pos + 2)
  if isLower c || isUpper c || isDigit c then "b_" ++ charToStr c else "b_byte"

-- ── Operators ───────────────────────────────────────────────────────────────

scanOp : ScanCursor -> Array Char -> Int -> Char -> RawTok
scanOp cursor src pos c = match pairOp c (charAt src (pos + 1))
  Some TDotDot => match charAt src (pos + 2)
    '.' => emit cursor TEllipsis pos (pos + 3)
    '=' => emit cursor TDotDotEq pos (pos + 3)
    _ => emit cursor TDotDot pos (pos + 2)
  Some token => emit cursor token pos (pos + 2)
  None => scanSingle cursor src pos c

pairOp : Char -> Char -> Option Token
pairOp '-' '>' = Some TArrow
pairOp '=' '>' = Some TFatArrow
pairOp '=' '=' = Some TEqEq
pairOp '|' '>' = Some TPipeRight
pairOp '|' '|' = Some TOr
pairOp '|' ']' = Some TRArray
pairOp '[' '|' = Some TLArray
pairOp '<' '-' = Some TLArrow
pairOp '<' '=' = Some TLeq
pairOp '<' '<' = Some TLCompose
pairOp '>' '=' = Some TGeq
pairOp '>' '>' = Some TRCompose
pairOp ':' ':' = Some TCons
pairOp ':' '=' = Some TColonEq
pairOp '+' '+' = Some TPlusPlus
pairOp '/' '=' = Some TNeq
pairOp '&' '&' = Some TAnd
pairOp '.' '.' = Some TDotDot
pairOp '.' '{' = Some TDotLBrace
pairOp '.' '*' = Some TDotStar
pairOp '!' '=' = Some TBangEq
pairOp _ _ = None

scanSingle : ScanCursor -> Array Char -> Int -> Char -> RawTok
scanSingle cursor _ pos '{' = openBrace cursor pos
scanSingle cursor _ pos '}' = closeBrace cursor pos
scanSingle cursor src pos '.'
  | isBareFraction src pos = fail cursor (missingWhole src pos)
scanSingle cursor src pos c = match singleOp src pos c
  Some token => emit cursor token pos (pos + 1)
  None if c == '\\' && isQuote (charAt src (pos + 1)) =>
    fail cursor (escapedQuote src pos !cursor.cursorFrame)
  None => fail cursor (notAnOperator src pos c)

singleOp : Array Char -> Int -> Char -> Option Token
singleOp _ _ '(' = Some TLParen
singleOp _ _ ')' = Some TRParen
singleOp src pos '[' = Some (bracketTok src pos)
singleOp _ _ ']' = Some TRBracket
singleOp _ _ ',' = Some TComma
singleOp _ _ '.' = Some TDot
singleOp _ _ ':' = Some TColon
singleOp _ _ '=' = Some TEqual
singleOp _ _ '|' = Some TPipe
singleOp _ _ '+' = Some TPlus
singleOp src pos '-' = Some (minusTok src pos)
singleOp _ _ '*' = Some TStar
singleOp _ _ '/' = Some TSlash
singleOp _ _ '%' = Some TMod
singleOp _ _ '<' = Some TLt
singleOp _ _ '>' = Some TGt
singleOp _ _ '!' = Some TBang
singleOp src pos '@' = Some (atToken src pos)
singleOp _ _ _ = None

-- `xs[i]` is an index, `f [i]` an argument.
bracketTok : Array Char -> Int -> Token
bracketTok src pos
  | afterExpr src pos = TLBracketTight
  | otherwise = TLBracket

-- `n@(Some _)` names a pattern.
atToken : Array Char -> Int -> Token
atToken src pos
  | afterIdentChar src pos = TAsAt
  | otherwise = TAt

-- `f -1` passes a negative number.
minusTok : Array Char -> Int -> Token
minusTok src pos
  | pos > 0
    && isSpace (charAt src (pos - 1))
    && isDigit (charAt src (pos + 1)) = TMinusTight
  | otherwise = TMinus

isBareFraction : Array Char -> Int -> Bool
isBareFraction src pos =
  isDigit (charAt src (pos + 1)) && not (afterExpr src pos)

-- Does the character before `pos` end an expression?
afterExpr : Array Char -> Int -> Bool
afterExpr src pos = pos > 0 && endsExpr (charAt src (pos - 1))

endsExpr : Char -> Bool
endsExpr c = isAlnum c || c == ')' || c == ']' || c == '"'

escapedQuote : Array Char -> Int -> LexFrame -> LexError
escapedQuote src pos frame =
  let problem = match frame
    CodeFrame => EscapedQuote False None
    HoleFrame _ _ _ _ => EscapedQuote True (plainQuoted src pos)
  LexError problem pos (pos + 2)

-- The hole around the `\"` at [pos], as written and with plain quotes, and how far
-- before [pos] it starts.  None where its ends cannot be told: a string or a line
-- break before [pos], or text after it that does not read as strings so quoted.
plainQuoted : Array Char -> Int -> Option (String, String, Int)
plainQuoted src pos = do
  start <- holeStart (pos - 1) 0
  (end, inner) <- unescaped pos 0 False []
  let old = copyCharRange src start end
  let new =
    copyCharRange src start pos
      ++ stringFromChars (arrayFromList (reverse inner))
  pure (old, new, pos - start)
  where
    holeStart i depth = match charAt src i
      _ if i <= 0 => None
      '"' => None
      '\n' => None
      '}' => holeStart (i - 1) (depth + 1)
      '{' if depth > 0 => holeStart (i - 1) (depth - 1)
      '{' => if charAt src (i - 1) == '\\' then Some (i - 1) else None
      _ => holeStart (i - 1) depth
    unescaped i depth inString acc = match charAt src i
      _ if i >= arrayLength src => None
      '\n' => None
      '"' => None
      '\\' if isQuote (charAt src (i + 1)) =>
        unescaped (i + 2) depth (not inString) ('"' :: acc)
      '\\' if not inString || elem (charAt src (i + 1)) ['\\', '{'] => None
      '{' if not inString => unescaped (i + 1) (depth + 1) inString ('{' :: acc)
      '}' if not inString =>
        if depth == 0 then
          Some (i + 1, '}' :: acc)
        else
          unescaped (i + 1) (depth - 1) inString ('}' :: acc)
      c => unescaped (i + 1) depth inString (c :: acc)

-- What to write in place of a character that begins no token.
notAnOperator : Array Char -> Int -> Char -> LexError
notAnOperator _ pos '\\' = LexError HsLambda pos (pos + 1)
-- `<$>` is named whole: the advice for a lone `$` does not fit it.
notAnOperator src pos '$'
  | pos > 0 && charAt src (pos - 1) == '<' && charAt src (pos + 1) == '>' =
    LexError (HsOperator "<$>" "map f xs") pos (pos + 1)
notAnOperator _ pos '$' = LexError HsDollar pos (pos + 1)
notAnOperator _ pos '^' = LexError (HsOperator "^" "pow x y") pos (pos + 1)
notAnOperator src pos '?'
  | charAt src (pos + 1) == '?' =
    LexError (HsOperator "??" "optionOr default x") pos (pos + 2)
notAnOperator _ pos c =
  LexError (UnexpectedCharacter (charToStr c)) pos (pos + 1)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnosticKind" true))))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "Token" true) (mem "RawTok" true))))
(DUse false (UseGroup ("frontend" "lex_literal") ((mem "LiteralFlavor" true) (mem "LiteralPart" true) (mem "LiteralCursor" true) (mem "LiteralRead" true) (mem "LiteralStop" true) (mem "LexError" true) (mem "readLiteral" false) (mem "readCharacter" false) (mem "readByteLiteral" false) (mem "readRawLiteral" false) (mem "hashRun" false) (mem "charAt" false) (mem "identEnd" false) (mem "copyCharRange" false) (mem "dedentSegments" false) (mem "dedentTripleInterp" false))))
(DUse false (UseGroup ("frontend" "lex_number") ((mem "readNumber" false) (mem "missingWhole" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("support" "char") ((mem "isSp" false) (mem "isTab" false) (mem "isNL" false) (mem "isCR" false) (mem "isQuote" false) (mem "isApos" false) (mem "isBackslash" false) (mem "isBacktick" false) (mem "isSpace" false) (mem "isDigit" false) (mem "isLower" false) (mem "isUpper" false) (mem "isAlnum" false))))
(DTypeSig false "keywordOrIdent" (TyFun (TyCon "String") (TyCon "Token")))
(DFunDef false "keywordOrIdent" ((PLit (LString "let"))) (EVar "TLet"))
(DFunDef false "keywordOrIdent" ((PLit (LString "rec"))) (EVar "TRec"))
(DFunDef false "keywordOrIdent" ((PLit (LString "with"))) (EVar "TWith"))
(DFunDef false "keywordOrIdent" ((PLit (LString "mut"))) (EVar "TMut"))
(DFunDef false "keywordOrIdent" ((PLit (LString "in"))) (EVar "TIn"))
(DFunDef false "keywordOrIdent" ((PLit (LString "if"))) (EVar "TIf"))
(DFunDef false "keywordOrIdent" ((PLit (LString "then"))) (EVar "TThen"))
(DFunDef false "keywordOrIdent" ((PLit (LString "else"))) (EVar "TElse"))
(DFunDef false "keywordOrIdent" ((PLit (LString "match"))) (EVar "TMatch"))
(DFunDef false "keywordOrIdent" ((PLit (LString "data"))) (EVar "TData"))
(DFunDef false "keywordOrIdent" ((PLit (LString "interface"))) (EVar "TInterface"))
(DFunDef false "keywordOrIdent" ((PLit (LString "default"))) (EVar "TDefault"))
(DFunDef false "keywordOrIdent" ((PLit (LString "impl"))) (EVar "TImpl"))
(DFunDef false "keywordOrIdent" ((PLit (LString "import"))) (EVar "TImport"))
(DFunDef false "keywordOrIdent" ((PLit (LString "export"))) (EVar "TExport"))
(DFunDef false "keywordOrIdent" ((PLit (LString "public"))) (EVar "TPublic"))
(DFunDef false "keywordOrIdent" ((PLit (LString "where"))) (EVar "TWhere"))
(DFunDef false "keywordOrIdent" ((PLit (LString "of"))) (EVar "TOf"))
(DFunDef false "keywordOrIdent" ((PLit (LString "do"))) (EVar "TDo"))
(DFunDef false "keywordOrIdent" ((PLit (LString "defer"))) (EVar "TDefer"))
(DFunDef false "keywordOrIdent" ((PLit (LString "as"))) (EVar "TAs"))
(DFunDef false "keywordOrIdent" ((PLit (LString "extern"))) (EVar "TExtern"))
(DFunDef false "keywordOrIdent" ((PLit (LString "requires"))) (EVar "TRequires"))
(DFunDef false "keywordOrIdent" ((PLit (LString "deriving"))) (EVar "TDeriving"))
(DFunDef false "keywordOrIdent" ((PLit (LString "type"))) (EVar "TType"))
(DFunDef false "keywordOrIdent" ((PLit (LString "newtype"))) (EVar "TNewtype"))
(DFunDef false "keywordOrIdent" ((PLit (LString "prop"))) (EVar "TProp"))
(DFunDef false "keywordOrIdent" ((PLit (LString "test"))) (EVar "TTest"))
(DFunDef false "keywordOrIdent" ((PLit (LString "bench"))) (EVar "TBench"))
(DFunDef false "keywordOrIdent" ((PLit (LString "effect"))) (EVar "TEffect"))
(DFunDef false "keywordOrIdent" ((PLit (LString "function"))) (EVar "TFunction"))
(DFunDef false "keywordOrIdent" ((PVar "s")) (EApp (EVar "TIdent") (EVar "s")))
(DTypeSig false "identToken" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Token")))))
(DFunDef false "identToken" ((PVar "src") (PVar "pos") (PVar "e")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "pos")) (ELit (LChar "_"))) (EBinOp "==" (EBinOp "-" (EVar "e") (EVar "pos")) (ELit (LInt 1)))) (EVar "TUnderscore") (EIf (EApp (EApp (EApp (EVar "kwCandidate") (EVar "src")) (EVar "pos")) (EVar "e")) (EApp (EVar "keywordOrIdent") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "e"))) (EIf (EVar "otherwise") (EApp (EVar "TIdent") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "kwCandidate" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "kwCandidate" ((PVar "src") (PVar "pos") (PVar "e")) (EBlock (DoLet false false (PVar "n") (EBinOp "-" (EVar "e") (EVar "pos"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 2))) (EBinOp "<=" (EVar "n") (ELit (LInt 9)))) (EApp (EVar "kwStart") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "pos")))))))
(DTypeSig false "kwStart" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "kwStart" ((PLit (LChar "a"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "b"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "d"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "e"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "f"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "i"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "l"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "m"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "n"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "o"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "p"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "r"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "t"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "w"))) (EVar "True"))
(DFunDef false "kwStart" (PWild) (EVar "False"))
(DData Private "LexFrame" () ((variant "CodeFrame" (ConPos)) (variant "HoleFrame" (ConPos (TyCon "LiteralFlavor") (TyCon "Int") (TyCon "Int") (TyCon "LexFrame")))) ())
(DData Private "ScanCursor" () ((variant "ScanCursor" (ConNamed (field "cursorSource" (TyApp (TyCon "Array") (TyCon "Char"))) (field "cursorPos" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "cursorFrame" (TyApp (TyCon "Ref") (TyCon "LexFrame")))))) ())
(DTypeSig true "scanRaw" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "RawTok"))))
(DFunDef false "scanRaw" ((PVar "s")) (EApp (EVar "scanRawChars") (EApp (EVar "stringToChars") (EVar "s"))))
(DTypeSig true "scanRawChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "RawTok"))))
(DFunDef false "scanRawChars" ((PVar "src")) (EApp (EVar "dedentTripleInterp") (EApp (EVar "scanRawUndedentedChars") (EVar "src"))))
(DTypeSig true "scanRawUndedentedChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "RawTok"))))
(DFunDef false "scanRawUndedentedChars" ((PVar "src")) (EApp (EVar "scan") (ERecordCreate "ScanCursor" ((fa "cursorSource" (EVar "src")) (fa "cursorPos" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "cursorFrame" (EApp (EVar "Ref") (EVar "CodeFrame")))))))
(DTypeSig false "scan" (TyFun (TyCon "ScanCursor") (TyApp (TyCon "List") (TyCon "RawTok"))))
(DFunDef false "scan" ((PVar "cursor")) (EMatch (EApp (EApp (EVar "scanOne") (EVar "cursor")) (EUnOp "!" (EFieldAccess (EVar "cursor") "cursorPos"))) (arm (PAs "end" (PCon "REnd" PWild)) () (EListLit (EVar "end"))) (arm (PVar "token") () (EBinOp "::" (EVar "token") (EApp (EVar "scan") (EVar "cursor"))))))
(DTypeSig false "moveTo" (TyFun (TyCon "ScanCursor") (TyFun (TyCon "Int") (TyFun (TyCon "RawTok") (TyCon "RawTok")))))
(DFunDef false "moveTo" ((PVar "cursor") (PVar "next") (PVar "token")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cursor") "cursorPos")) (EVar "next"))) (DoExpr (EVar "token"))))
(DTypeSig false "emit" (TyFun (TyCon "ScanCursor") (TyFun (TyCon "Token") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "RawTok"))))))
(DFunDef false "emit" ((PVar "cursor") (PVar "token") (PVar "start") (PVar "end")) (EApp (EApp (EApp (EVar "moveTo") (EVar "cursor")) (EVar "end")) (EApp (EApp (EApp (EVar "RTok") (EVar "token")) (EVar "start")) (EVar "end"))))
(DTypeSig false "fail" (TyFun (TyCon "ScanCursor") (TyFun (TyCon "LexError") (TyCon "RawTok"))))
(DFunDef false "fail" ((PVar "cursor") (PCon "LexError" (PVar "kind") (PVar "start") (PVar "end"))) (EApp (EApp (EApp (EVar "moveTo") (EVar "cursor")) (EApp (EVar "arrayLength") (EFieldAccess (EVar "cursor") "cursorSource"))) (EApp (EApp (EApp (EVar "RTok") (EApp (EVar "TLexError") (EVar "kind"))) (EVar "start")) (EVar "end"))))
(DTypeSig false "emitRead" (TyFun (TyCon "ScanCursor") (TyFun (TyCon "Int") (TyFun (TyFun (TyVar "a") (TyCon "Token")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LexError")) (TyTuple (TyVar "a") (TyCon "Int"))) (TyCon "RawTok"))))))
(DFunDef false "emitRead" ((PVar "cursor") (PVar "start") (PVar "token") (PCon "Ok" (PTuple (PVar "value") (PVar "end")))) (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EApp (EVar "token") (EVar "value"))) (EVar "start")) (EVar "end")))
(DFunDef false "emitRead" ((PVar "cursor") PWild PWild (PCon "Err" (PVar "problem"))) (EApp (EApp (EVar "fail") (EVar "cursor")) (EVar "problem")))
(DTypeSig false "scanOne" (TyFun (TyCon "ScanCursor") (TyFun (TyCon "Int") (TyCon "RawTok"))))
(DFunDef false "scanOne" ((PVar "cursor") (PVar "pos")) (EBlock (DoLet false false (PVar "src") (EFieldAccess (EVar "cursor") "cursorSource")) (DoExpr (EIf (EBinOp ">=" (EVar "pos") (EApp (EVar "arrayLength") (EVar "src"))) (EApp (EVar "REnd") (EApp (EVar "arrayLength") (EVar "src"))) (EApp (EApp (EApp (EApp (EVar "scanAt") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "pos")) (EVar "src")))))))
(DTypeSig false "scanAt" (TyFun (TyCon "ScanCursor") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyCon "RawTok"))))))
(DFunDef false "scanAt" ((PVar "cursor") (PVar "src") (PVar "pos") (PVar "c")) (EIf (EApp (EVar "isSpace") (EVar "c")) (EApp (EApp (EVar "scanOne") (EVar "cursor")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EIf (EBinOp "||" (EApp (EVar "isNL") (EVar "c")) (EApp (EVar "isCR") (EVar "c"))) (EApp (EApp (EApp (EVar "scanNewline") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EIf (EApp (EVar "isLower") (EVar "c")) (EApp (EApp (EApp (EVar "scanWord") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EIf (EApp (EVar "isUpper") (EVar "c")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "identEnd") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EApp (EVar "TUpper") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "end")))) (EVar "pos")) (EVar "end")))) (EIf (EApp (EVar "isDigit") (EVar "c")) (EApp (EApp (EApp (EApp (EVar "emitRead") (EVar "cursor")) (EVar "pos")) (EVar "identity")) (EApp (EApp (EVar "readNumber") (EVar "src")) (EVar "pos"))) (EIf (EApp (EVar "isQuote") (EVar "c")) (EApp (EApp (EApp (EVar "scanLiteral") (EVar "cursor")) (EUnOp "!" (EFieldAccess (EVar "cursor") "cursorFrame"))) (EApp (EApp (EVar "openingLiteral") (EVar "src")) (EVar "pos"))) (EIf (EApp (EVar "isApos") (EVar "c")) (EApp (EApp (EApp (EApp (EVar "emitRead") (EVar "cursor")) (EVar "pos")) (EVar "TChar")) (EApp (EApp (EVar "readCharacter") (EVar "src")) (EVar "pos"))) (EIf (EApp (EVar "isBacktick") (EVar "c")) (EApp (EApp (EApp (EVar "scanBacktick") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "_"))) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "identEnd") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EApp (EApp (EApp (EVar "identToken") (EVar "src")) (EVar "pos")) (EVar "end"))) (EVar "pos")) (EVar "end")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "-"))) (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (ELit (LChar "-")))) (EApp (EApp (EApp (EVar "scanLineComment") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "#"))) (EBinOp "==" (EVar "pos") (ELit (LInt 0)))) (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (ELit (LInt 1))) (ELit (LChar "!")))) (EApp (EApp (EApp (EVar "scanLineComment") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "{"))) (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (ELit (LChar "-")))) (EApp (EApp (EApp (EVar "scanBlockComment") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "scanOp") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EVar "c")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))))))))
(DTypeSig false "scanWord" (TyFun (TyCon "ScanCursor") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "RawTok")))))
(DFunDef false "scanWord" ((PVar "cursor") (PVar "src") (PVar "pos")) (EIf (EApp (EApp (EVar "opensByteLiteral") (EVar "src")) (EVar "pos")) (EApp (EApp (EApp (EVar "scanByte") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EIf (EApp (EApp (EVar "opensRawLiteral") (EVar "src")) (EVar "pos")) (EApp (EApp (EApp (EApp (EVar "emitRead") (EVar "cursor")) (EVar "pos")) (EVar "TString")) (EApp (EApp (EVar "readRawLiteral") (EVar "src")) (EVar "pos"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "identEnd") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EApp (EApp (EApp (EVar "identToken") (EVar "src")) (EVar "pos")) (EVar "end"))) (EVar "pos")) (EVar "end")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "scanBacktick" (TyFun (TyCon "ScanCursor") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "RawTok")))))
(DFunDef false "scanBacktick" ((PVar "cursor") (PVar "src") (PVar "pos")) (EBlock (DoLet false false (PVar "close") (EApp (EApp (EApp (EVar "findFrom") (EVar "isBacktick")) (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EApp (EVar "TBacktickIdent") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "close")))) (EVar "pos")) (EApp (EApp (EVar "min") (EBinOp "+" (EVar "close") (ELit (LInt 1)))) (EApp (EVar "arrayLength") (EVar "src")))))))
(DTypeSig false "findFrom" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "findFrom" ((PVar "wanted") (PVar "src") (PVar "p0")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "p") (EApp (EVar "arrayLength") (EVar "src"))) (EApp (EVar "wanted") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "p")) (EVar "src")))) (EVar "p") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "p0"))))
(DTypeSig false "scanLineComment" (TyFun (TyCon "ScanCursor") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "RawTok")))))
(DFunDef false "scanLineComment" ((PVar "cursor") (PVar "src") (PVar "pos")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EApp (EVar "findFrom") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "isNL") (EVar "c")) (EApp (EVar "isCR") (EVar "c"))))) (EVar "src")) (EVar "pos"))) (DoExpr (EApp (EApp (EApp (EVar "moveTo") (EVar "cursor")) (EVar "end")) (EApp (EApp (EVar "RComment") (EVar "pos")) (EVar "end"))))))
(DTypeSig false "scanBlockComment" (TyFun (TyCon "ScanCursor") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "RawTok")))))
(DFunDef false "scanBlockComment" ((PVar "cursor") (PVar "src") (PVar "pos")) (EMatch (EApp (EApp (EVar "blockCommentEnd") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (arm (PCon "Some" (PVar "end")) () (EApp (EApp (EApp (EVar "moveTo") (EVar "cursor")) (EVar "end")) (EApp (EApp (EVar "RComment") (EVar "pos")) (EVar "end")))) (arm (PCon "None") () (EApp (EApp (EVar "fail") (EVar "cursor")) (EApp (EApp (EApp (EVar "LexError") (EVar "UnterminatedComment")) (EVar "pos")) (EApp (EVar "arrayLength") (EVar "src")))))))
(DTypeSig false "blockCommentEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "blockCommentEnd" ((PVar "src") (PVar "p0")) (ELetGroup ((lgb "go" (clause ((PVar "p") (PVar "depth")) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "Some") (EVar "p")) (EIf (EBinOp ">=" (EVar "p") (EApp (EVar "arrayLength") (EVar "src"))) (EVar "None") (EIf (EVar "otherwise") (EMatch (ETuple (EApp (EApp (EVar "arrayGetUnsafe") (EVar "p")) (EVar "src")) (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "p") (ELit (LInt 1))))) (arm (PTuple (PLit (LChar "{")) (PLit (LChar "-"))) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 2)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1))))) (arm (PTuple (PLit (LChar "-")) (PLit (LChar "}"))) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 2)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (arm PWild () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "depth")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "p0")) (ELit (LInt 1)))))
(DTypeSig false "scanNewline" (TyFun (TyCon "ScanCursor") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "RawTok")))))
(DFunDef false "scanNewline" ((PVar "cursor") (PVar "src") (PVar "pos")) (EBlock (DoLet false false (PTuple (PVar "indent") (PVar "next")) (EApp (EApp (EVar "nextLine") (EVar "src")) (EVar "pos"))) (DoExpr (EIf (EApp (EApp (EVar "startsComment") (EVar "src")) (EVar "next")) (EApp (EApp (EVar "scanOne") (EVar "cursor")) (EVar "next")) (EMatch (EApp (EApp (EVar "leadingOp") (EVar "src")) (EVar "next")) (arm (PCon "Some" (PTuple (PVar "token") (PVar "width"))) () (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EVar "token")) (EVar "next")) (EBinOp "+" (EVar "next") (EVar "width")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "moveTo") (EVar "cursor")) (EVar "next")) (EApp (EApp (EVar "RNewline") (EVar "indent")) (EVar "pos")))))))))
(DTypeSig false "nextLine" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "nextLine" ((PVar "src") (PVar "p0")) (ELetGroup ((lgb "go" (clause ((PVar "p") (PVar "indent")) (EIf (EBinOp ">=" (EVar "p") (EApp (EVar "arrayLength") (EVar "src"))) (ETuple (ELit (LInt 0)) (EVar "p")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "goAt") (EVar "p")) (EVar "indent")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "p")) (EVar "src"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "goAt" (clause ((PVar "p") (PVar "indent") (PVar "c")) (EIf (EBinOp "||" (EApp (EVar "isNL") (EVar "c")) (EApp (EVar "isCR") (EVar "c"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (ELit (LInt 0))) (EIf (EApp (EVar "isSp") (EVar "c")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EBinOp "+" (EVar "indent") (ELit (LInt 1)))) (EIf (EApp (EVar "isTab") (EVar "c")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EBinOp "*" (EBinOp "+" (EBinOp "/" (EVar "indent") (ELit (LInt 8))) (ELit (LInt 1))) (ELit (LInt 8)))) (EIf (EVar "otherwise") (ETuple (EVar "indent") (EVar "p")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "go") (EVar "p0")) (ELit (LInt 0)))))
(DTypeSig false "startsComment" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "startsComment" ((PVar "src") (PVar "p")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (ELit (LChar "-"))) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p")) (ELit (LChar "-"))) (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p")) (ELit (LChar "{"))))))
(DTypeSig false "leadingOp" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Token") (TyCon "Int"))))))
(DFunDef false "leadingOp" ((PVar "src") (PVar "p")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p"))) (DoLet false false (PVar "next") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "p") (ELit (LInt 1))))) (DoExpr (EMatch (EApp (EApp (EVar "pairOp") (EVar "c")) (EVar "next")) (arm (PCon "Some" (PVar "token")) () (EIf (EApp (EVar "continuesLine") (EVar "token")) (EApp (EVar "Some") (ETuple (EVar "token") (ELit (LInt 2)))) (EVar "None"))) (arm (PCon "None") () (EMatch (EVar "c") (arm (PLit (LChar "-")) ((GBool (EApp (EVar "isSp") (EVar "next")))) (EApp (EVar "Some") (ETuple (EVar "TMinus") (ELit (LInt 1))))) (arm (PLit (LChar "+")) () (EApp (EVar "Some") (ETuple (EVar "TPlus") (ELit (LInt 1))))) (arm (PLit (LChar "*")) () (EApp (EVar "Some") (ETuple (EVar "TStar") (ELit (LInt 1))))) (arm (PLit (LChar "/")) () (EApp (EVar "Some") (ETuple (EVar "TSlash") (ELit (LInt 1))))) (arm (PLit (LChar "%")) () (EApp (EVar "Some") (ETuple (EVar "TMod") (ELit (LInt 1))))) (arm (PLit (LChar "<")) () (EApp (EVar "Some") (ETuple (EVar "TLt") (ELit (LInt 1))))) (arm (PLit (LChar ">")) () (EApp (EVar "Some") (ETuple (EVar "TGt") (ELit (LInt 1))))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "continuesLine" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "continuesLine" ((PCon "TPipeRight")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TRCompose")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TLCompose")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TLeq")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TGeq")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TAnd")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TOr")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TPlusPlus")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TCons")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TEqEq")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TNeq")) (EVar "True"))
(DFunDef false "continuesLine" (PWild) (EVar "False"))
(DTypeSig false "openingLiteral" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "LiteralCursor"))))
(DFunDef false "openingLiteral" ((PVar "src") (PVar "quote")) (EIf (EBinOp "&&" (EApp (EVar "isQuote") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "quote") (ELit (LInt 1))))) (EApp (EVar "isQuote") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "quote") (ELit (LInt 2)))))) (EApp (EApp (EApp (EApp (EApp (EVar "LiteralCursor") (EBinOp "+" (EVar "quote") (ELit (LInt 3)))) (EVar "quote")) (EVar "TripleLiteral")) (EVar "InitialLiteral")) (EVar "False")) (EApp (EApp (EApp (EApp (EApp (EVar "LiteralCursor") (EBinOp "+" (EVar "quote") (ELit (LInt 1)))) (EVar "quote")) (EVar "PlainLiteral")) (EVar "InitialLiteral")) (EVar "False"))))
(DTypeSig false "scanLiteral" (TyFun (TyCon "ScanCursor") (TyFun (TyCon "LexFrame") (TyFun (TyCon "LiteralCursor") (TyCon "RawTok")))))
(DFunDef false "scanLiteral" ((PVar "cursor") (PVar "outer") (PVar "at")) (EMatch (EApp (EApp (EVar "readLiteral") (EFieldAccess (EVar "cursor") "cursorSource")) (EVar "at")) (arm (PCon "Err" (PVar "problem")) () (EApp (EApp (EVar "fail") (EVar "cursor")) (EVar "problem"))) (arm (PCon "Ok" (PCon "LiteralRead" (PVar "text") (PVar "next") (PCon "LiteralClose") (PVar "leading"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cursor") "cursorFrame")) (EVar "outer"))) (DoExpr (EApp (EApp (EApp (EVar "moveTo") (EVar "cursor")) (EVar "next")) (EApp (EApp (EApp (EApp (EVar "closedLiteral") (EVar "at")) (EVar "text")) (EVar "next")) (EVar "leading")))))) (arm (PCon "Ok" (PCon "LiteralRead" (PVar "text") (PVar "next") (PCon "LiteralHole") PWild)) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cursor") "cursorFrame")) (EApp (EApp (EApp (EApp (EVar "HoleFrame") (EFieldAccess (EVar "at") "literalFlavor")) (EFieldAccess (EVar "at") "literalQuoteOpen")) (ELit (LInt 1))) (EVar "outer")))) (DoExpr (EApp (EApp (EApp (EVar "moveTo") (EVar "cursor")) (EVar "next")) (EApp (EApp (EApp (EVar "openedHole") (EVar "at")) (EVar "text")) (EVar "next"))))))))
(DTypeSig false "closedLiteral" (TyFun (TyCon "LiteralCursor") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "RawTok"))))))
(DFunDef false "closedLiteral" ((PVar "at") (PVar "text") (PVar "next") (PVar "leading")) (EMatch (ETuple (EFieldAccess (EVar "at") "literalPart") (EFieldAccess (EVar "at") "literalFlavor")) (arm (PTuple (PCon "InitialLiteral") (PCon "TripleLiteral")) ((GBool (EVar "leading"))) (EApp (EApp (EApp (EVar "RTok") (EApp (EVar "TString") (EApp (EVar "dedentOne") (EVar "text")))) (EFieldAccess (EVar "at") "literalQuoteOpen")) (EVar "next"))) (arm (PTuple (PCon "InitialLiteral") PWild) () (EApp (EApp (EApp (EVar "RTok") (EApp (EVar "TString") (EVar "text"))) (EFieldAccess (EVar "at") "literalQuoteOpen")) (EVar "next"))) (arm (PTuple (PCon "ContinuedLiteral") (PCon "PlainLiteral")) () (EApp (EApp (EApp (EVar "RTok") (EApp (EVar "TInterpEnd") (EVar "text"))) (EBinOp "-" (EVar "next") (ELit (LInt 1)))) (EVar "next"))) (arm (PTuple (PCon "ContinuedLiteral") (PCon "TripleLiteral")) () (EApp (EApp (EApp (EVar "RTok") (EApp (EVar "TInterpEnd") (EVar "text"))) (EBinOp "-" (EVar "next") (ELit (LInt 3)))) (EVar "next")))))
(DTypeSig false "openedHole" (TyFun (TyCon "LiteralCursor") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "RawTok")))))
(DFunDef false "openedHole" ((PVar "at") (PVar "text") (PVar "next")) (EMatch (ETuple (EFieldAccess (EVar "at") "literalPart") (EFieldAccess (EVar "at") "literalFlavor")) (arm (PTuple (PCon "InitialLiteral") (PCon "PlainLiteral")) () (EApp (EApp (EApp (EVar "RTok") (EApp (EVar "TInterpOpen") (EVar "text"))) (EFieldAccess (EVar "at") "literalQuoteOpen")) (EVar "next"))) (arm (PTuple (PCon "InitialLiteral") (PCon "TripleLiteral")) () (EApp (EApp (EApp (EVar "RTripleInterpOpen") (EVar "text")) (EFieldAccess (EVar "at") "literalQuoteOpen")) (EVar "next"))) (arm (PTuple (PCon "ContinuedLiteral") PWild) () (EApp (EApp (EApp (EVar "RTok") (EApp (EVar "TInterpMid") (EVar "text"))) (EBinOp "-" (EVar "next") (ELit (LInt 2)))) (EVar "next")))))
(DTypeSig false "dedentOne" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dedentOne" ((PVar "s")) (EMatch (EApp (EVar "dedentSegments") (EListLit (EVar "s"))) (arm (PList (PVar "v")) () (EVar "v")) (arm PWild () (EVar "s"))))
(DTypeSig false "openBrace" (TyFun (TyCon "ScanCursor") (TyFun (TyCon "Int") (TyCon "RawTok"))))
(DFunDef false "openBrace" ((PVar "cursor") (PVar "pos")) (EBlock (DoExpr (EMatch (EUnOp "!" (EFieldAccess (EVar "cursor") "cursorFrame")) (arm (PCon "CodeFrame") () (ELit LUnit)) (arm (PCon "HoleFrame" (PVar "flavor") (PVar "quote") (PVar "braces") (PVar "outer")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cursor") "cursorFrame")) (EApp (EApp (EApp (EApp (EVar "HoleFrame") (EVar "flavor")) (EVar "quote")) (EBinOp "+" (EVar "braces") (ELit (LInt 1)))) (EVar "outer")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EVar "TLBrace")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))))
(DTypeSig false "closeBrace" (TyFun (TyCon "ScanCursor") (TyFun (TyCon "Int") (TyCon "RawTok"))))
(DFunDef false "closeBrace" ((PVar "cursor") (PVar "pos")) (EMatch (EUnOp "!" (EFieldAccess (EVar "cursor") "cursorFrame")) (arm (PCon "CodeFrame") () (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EVar "TRBrace")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (arm (PCon "HoleFrame" (PVar "flavor") (PVar "quote") (PLit (LInt 1)) (PVar "outer")) () (EApp (EApp (EApp (EVar "scanLiteral") (EVar "cursor")) (EVar "outer")) (EApp (EApp (EApp (EApp (EApp (EVar "LiteralCursor") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "quote")) (EVar "flavor")) (EVar "ContinuedLiteral")) (EVar "False")))) (arm (PCon "HoleFrame" (PVar "flavor") (PVar "quote") (PVar "braces") (PVar "outer")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cursor") "cursorFrame")) (EApp (EApp (EApp (EApp (EVar "HoleFrame") (EVar "flavor")) (EVar "quote")) (EBinOp "-" (EVar "braces") (ELit (LInt 1)))) (EVar "outer")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EVar "TRBrace")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))))))
(DTypeSig false "opensByteLiteral" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "opensByteLiteral" ((PVar "src") (PVar "pos")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "pos")) (ELit (LChar "b"))) (EApp (EVar "isApos") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))) (EBinOp "<" (EBinOp "+" (EVar "pos") (ELit (LInt 2))) (EApp (EVar "arrayLength") (EVar "src")))) (EApp (EVar "not") (EApp (EApp (EVar "afterIdentChar") (EVar "src")) (EVar "pos")))) (EBinOp "||" (EApp (EVar "isBackslash") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2))))) (EApp (EApp (EVar "singleCharBody") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))))))
(DTypeSig false "singleCharBody" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "singleCharBody" ((PVar "src") (PVar "p")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isApos") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p")))) (EApp (EVar "isApos") (EApp (EApp (EVar "charAt") (EVar "src")) (EApp (EApp (EApp (EVar "findFrom") (EBinOp "<<" (EVar "not") (EVar "isCombiningMark"))) (EVar "src")) (EBinOp "+" (EVar "p") (ELit (LInt 1))))))))
(DTypeSig false "isCombiningMark" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isCombiningMark" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 768))) (EBinOp "<=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 879)))))
(DTypeSig false "opensRawLiteral" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "opensRawLiteral" ((PVar "src") (PVar "pos")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "pos")) (ELit (LChar "r"))) (EApp (EVar "isQuote") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EBinOp "+" (EVar "pos") (ELit (LInt 1))) (EApp (EApp (EApp (EVar "hashRun") (EVar "src")) (EApp (EVar "arrayLength") (EVar "src"))) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))))) (EApp (EVar "not") (EApp (EApp (EVar "afterIdentChar") (EVar "src")) (EVar "pos")))))
(DTypeSig false "afterIdentChar" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "afterIdentChar" ((PVar "src") (PVar "pos")) (EBinOp "&&" (EBinOp ">" (EVar "pos") (ELit (LInt 0))) (EApp (EVar "isAlnum") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))))))
(DTypeSig false "scanByte" (TyFun (TyCon "ScanCursor") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "RawTok")))))
(DFunDef false "scanByte" ((PVar "cursor") (PVar "src") (PVar "pos")) (EMatch (EApp (EApp (EVar "readByteLiteral") (EVar "src")) (EVar "pos")) (arm (PCon "Ok" (PTuple PWild (PVar "next"))) ((GBool (EApp (EApp (EApp (EVar "byteLiteralIsName") (EVar "src")) (EVar "pos")) (EVar "next")))) (EBlock (DoLet false false (PVar "old") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "next"))) (DoExpr (EApp (EApp (EVar "fail") (EVar "cursor")) (EApp (EApp (EApp (EVar "LexError") (EApp (EApp (EVar "ByteLikeIdent") (EVar "old")) (EApp (EApp (EVar "byteRename") (EVar "src")) (EVar "pos")))) (EVar "pos")) (EVar "next")))))) (arm (PVar "read") () (EApp (EApp (EApp (EApp (EVar "emitRead") (EVar "cursor")) (EVar "pos")) (EVar "TByte")) (EVar "read")))))
(DTypeSig false "byteLiteralIsName" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "byteLiteralIsName" ((PVar "src") (PVar "pos") (PVar "next")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isAlnum") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "next"))) (EApp (EApp (EVar "atLineStart") (EVar "src")) (EVar "pos"))) (EApp (EApp (EVar "afterBinderKeyword") (EVar "src")) (EVar "pos"))))
(DTypeSig false "atLineStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "atLineStart" ((PVar "src") (PVar "pos")) (EBinOp "||" (EBinOp "==" (EVar "pos") (ELit (LInt 0))) (EApp (EVar "isNL") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))))))
(DTypeSig false "afterBinderKeyword" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "afterBinderKeyword" ((PVar "src") (PVar "pos")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "blanksStart") (EVar "src")) (EVar "pos"))) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EApp (EApp (EVar "wordEndsAt") (EVar "src")) (EVar "end")) (ELit (LString "let"))) (EApp (EApp (EApp (EVar "wordEndsAt") (EVar "src")) (EVar "end")) (ELit (LString "rec")))) (EApp (EApp (EApp (EVar "wordEndsAt") (EVar "src")) (EVar "end")) (ELit (LString "mut")))))))
(DTypeSig false "blanksStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "blanksStart" ((PVar "src") (PVar "p")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "p") (ELit (LInt 0))) (EApp (EVar "isSp") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "-" (EVar "p") (ELit (LInt 1)))))) (EApp (EApp (EVar "blanksStart") (EVar "src")) (EBinOp "-" (EVar "p") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "p") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "wordEndsAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "wordEndsAt" ((PVar "src") (PVar "end") (PVar "word")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "end") (ELit (LInt 3))) (EBinOp "==" (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EBinOp "-" (EVar "end") (ELit (LInt 3)))) (EVar "end")) (EVar "word"))) (EApp (EVar "not") (EApp (EApp (EVar "afterIdentChar") (EVar "src")) (EBinOp "-" (EVar "end") (ELit (LInt 3)))))))
(DTypeSig false "byteRename" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "byteRename" ((PVar "src") (PVar "pos")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2))))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isLower") (EVar "c")) (EApp (EVar "isUpper") (EVar "c"))) (EApp (EVar "isDigit") (EVar "c"))) (EBinOp "++" (ELit (LString "b_")) (EApp (EVar "charToStr") (EVar "c"))) (ELit (LString "b_byte"))))))
(DTypeSig false "scanOp" (TyFun (TyCon "ScanCursor") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyCon "RawTok"))))))
(DFunDef false "scanOp" ((PVar "cursor") (PVar "src") (PVar "pos") (PVar "c")) (EMatch (EApp (EApp (EVar "pairOp") (EVar "c")) (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (arm (PCon "Some" (PCon "TDotDot")) () (EMatch (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (arm (PLit (LChar ".")) () (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EVar "TEllipsis")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 3))))) (arm (PLit (LChar "=")) () (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EVar "TDotDotEq")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 3))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EVar "TDotDot")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 2))))))) (arm (PCon "Some" (PVar "token")) () (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EVar "token")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 2))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "scanSingle") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EVar "c")))))
(DTypeSig false "pairOp" (TyFun (TyCon "Char") (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Token")))))
(DFunDef false "pairOp" ((PLit (LChar "-")) (PLit (LChar ">"))) (EApp (EVar "Some") (EVar "TArrow")))
(DFunDef false "pairOp" ((PLit (LChar "=")) (PLit (LChar ">"))) (EApp (EVar "Some") (EVar "TFatArrow")))
(DFunDef false "pairOp" ((PLit (LChar "=")) (PLit (LChar "="))) (EApp (EVar "Some") (EVar "TEqEq")))
(DFunDef false "pairOp" ((PLit (LChar "|")) (PLit (LChar ">"))) (EApp (EVar "Some") (EVar "TPipeRight")))
(DFunDef false "pairOp" ((PLit (LChar "|")) (PLit (LChar "|"))) (EApp (EVar "Some") (EVar "TOr")))
(DFunDef false "pairOp" ((PLit (LChar "|")) (PLit (LChar "]"))) (EApp (EVar "Some") (EVar "TRArray")))
(DFunDef false "pairOp" ((PLit (LChar "[")) (PLit (LChar "|"))) (EApp (EVar "Some") (EVar "TLArray")))
(DFunDef false "pairOp" ((PLit (LChar "<")) (PLit (LChar "-"))) (EApp (EVar "Some") (EVar "TLArrow")))
(DFunDef false "pairOp" ((PLit (LChar "<")) (PLit (LChar "="))) (EApp (EVar "Some") (EVar "TLeq")))
(DFunDef false "pairOp" ((PLit (LChar "<")) (PLit (LChar "<"))) (EApp (EVar "Some") (EVar "TLCompose")))
(DFunDef false "pairOp" ((PLit (LChar ">")) (PLit (LChar "="))) (EApp (EVar "Some") (EVar "TGeq")))
(DFunDef false "pairOp" ((PLit (LChar ">")) (PLit (LChar ">"))) (EApp (EVar "Some") (EVar "TRCompose")))
(DFunDef false "pairOp" ((PLit (LChar ":")) (PLit (LChar ":"))) (EApp (EVar "Some") (EVar "TCons")))
(DFunDef false "pairOp" ((PLit (LChar ":")) (PLit (LChar "="))) (EApp (EVar "Some") (EVar "TColonEq")))
(DFunDef false "pairOp" ((PLit (LChar "+")) (PLit (LChar "+"))) (EApp (EVar "Some") (EVar "TPlusPlus")))
(DFunDef false "pairOp" ((PLit (LChar "/")) (PLit (LChar "="))) (EApp (EVar "Some") (EVar "TNeq")))
(DFunDef false "pairOp" ((PLit (LChar "&")) (PLit (LChar "&"))) (EApp (EVar "Some") (EVar "TAnd")))
(DFunDef false "pairOp" ((PLit (LChar ".")) (PLit (LChar "."))) (EApp (EVar "Some") (EVar "TDotDot")))
(DFunDef false "pairOp" ((PLit (LChar ".")) (PLit (LChar "{"))) (EApp (EVar "Some") (EVar "TDotLBrace")))
(DFunDef false "pairOp" ((PLit (LChar ".")) (PLit (LChar "*"))) (EApp (EVar "Some") (EVar "TDotStar")))
(DFunDef false "pairOp" ((PLit (LChar "!")) (PLit (LChar "="))) (EApp (EVar "Some") (EVar "TBangEq")))
(DFunDef false "pairOp" (PWild PWild) (EVar "None"))
(DTypeSig false "scanSingle" (TyFun (TyCon "ScanCursor") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyCon "RawTok"))))))
(DFunDef false "scanSingle" ((PVar "cursor") PWild (PVar "pos") (PLit (LChar "{"))) (EApp (EApp (EVar "openBrace") (EVar "cursor")) (EVar "pos")))
(DFunDef false "scanSingle" ((PVar "cursor") PWild (PVar "pos") (PLit (LChar "}"))) (EApp (EApp (EVar "closeBrace") (EVar "cursor")) (EVar "pos")))
(DFunDef false "scanSingle" ((PVar "cursor") (PVar "src") (PVar "pos") (PLit (LChar "."))) (EIf (EApp (EApp (EVar "isBareFraction") (EVar "src")) (EVar "pos")) (EApp (EApp (EVar "fail") (EVar "cursor")) (EApp (EApp (EVar "missingWhole") (EVar "src")) (EVar "pos"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "scanSingle" ((PVar "cursor") (PVar "src") (PVar "pos") (PVar "c")) (EMatch (EApp (EApp (EApp (EVar "singleOp") (EVar "src")) (EVar "pos")) (EVar "c")) (arm (PCon "Some" (PVar "token")) () (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EVar "token")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (arm (PCon "None") ((GBool (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EApp (EVar "isQuote") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))))) (EApp (EApp (EVar "fail") (EVar "cursor")) (EApp (EApp (EApp (EVar "escapedQuote") (EVar "src")) (EVar "pos")) (EUnOp "!" (EFieldAccess (EVar "cursor") "cursorFrame"))))) (arm (PCon "None") () (EApp (EApp (EVar "fail") (EVar "cursor")) (EApp (EApp (EApp (EVar "notAnOperator") (EVar "src")) (EVar "pos")) (EVar "c"))))))
(DTypeSig false "singleOp" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Token"))))))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "("))) (EApp (EVar "Some") (EVar "TLParen")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar ")"))) (EApp (EVar "Some") (EVar "TRParen")))
(DFunDef false "singleOp" ((PVar "src") (PVar "pos") (PLit (LChar "["))) (EApp (EVar "Some") (EApp (EApp (EVar "bracketTok") (EVar "src")) (EVar "pos"))))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "]"))) (EApp (EVar "Some") (EVar "TRBracket")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar ","))) (EApp (EVar "Some") (EVar "TComma")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "."))) (EApp (EVar "Some") (EVar "TDot")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar ":"))) (EApp (EVar "Some") (EVar "TColon")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "="))) (EApp (EVar "Some") (EVar "TEqual")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "|"))) (EApp (EVar "Some") (EVar "TPipe")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "+"))) (EApp (EVar "Some") (EVar "TPlus")))
(DFunDef false "singleOp" ((PVar "src") (PVar "pos") (PLit (LChar "-"))) (EApp (EVar "Some") (EApp (EApp (EVar "minusTok") (EVar "src")) (EVar "pos"))))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "*"))) (EApp (EVar "Some") (EVar "TStar")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "/"))) (EApp (EVar "Some") (EVar "TSlash")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "%"))) (EApp (EVar "Some") (EVar "TMod")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "<"))) (EApp (EVar "Some") (EVar "TLt")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar ">"))) (EApp (EVar "Some") (EVar "TGt")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "!"))) (EApp (EVar "Some") (EVar "TBang")))
(DFunDef false "singleOp" ((PVar "src") (PVar "pos") (PLit (LChar "@"))) (EApp (EVar "Some") (EApp (EApp (EVar "atToken") (EVar "src")) (EVar "pos"))))
(DFunDef false "singleOp" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "bracketTok" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Token"))))
(DFunDef false "bracketTok" ((PVar "src") (PVar "pos")) (EIf (EApp (EApp (EVar "afterExpr") (EVar "src")) (EVar "pos")) (EVar "TLBracketTight") (EIf (EVar "otherwise") (EVar "TLBracket") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "atToken" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Token"))))
(DFunDef false "atToken" ((PVar "src") (PVar "pos")) (EIf (EApp (EApp (EVar "afterIdentChar") (EVar "src")) (EVar "pos")) (EVar "TAsAt") (EIf (EVar "otherwise") (EVar "TAt") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "minusTok" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Token"))))
(DFunDef false "minusTok" ((PVar "src") (PVar "pos")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "pos") (ELit (LInt 0))) (EApp (EVar "isSpace") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))))) (EApp (EVar "isDigit") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))) (EVar "TMinusTight") (EIf (EVar "otherwise") (EVar "TMinus") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isBareFraction" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isBareFraction" ((PVar "src") (PVar "pos")) (EBinOp "&&" (EApp (EVar "isDigit") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (EApp (EVar "not") (EApp (EApp (EVar "afterExpr") (EVar "src")) (EVar "pos")))))
(DTypeSig false "afterExpr" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "afterExpr" ((PVar "src") (PVar "pos")) (EBinOp "&&" (EBinOp ">" (EVar "pos") (ELit (LInt 0))) (EApp (EVar "endsExpr") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))))))
(DTypeSig false "endsExpr" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "endsExpr" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isAlnum") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar ")")))) (EBinOp "==" (EVar "c") (ELit (LChar "]")))) (EBinOp "==" (EVar "c") (ELit (LChar "\"")))))
(DTypeSig false "escapedQuote" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "LexFrame") (TyCon "LexError")))))
(DFunDef false "escapedQuote" ((PVar "src") (PVar "pos") (PVar "frame")) (EBlock (DoLet false false (PVar "problem") (EMatch (EVar "frame") (arm (PCon "CodeFrame") () (EApp (EApp (EVar "EscapedQuote") (EVar "False")) (EVar "None"))) (arm (PCon "HoleFrame" PWild PWild PWild PWild) () (EApp (EApp (EVar "EscapedQuote") (EVar "True")) (EApp (EApp (EVar "plainQuoted") (EVar "src")) (EVar "pos")))))) (DoExpr (EApp (EApp (EApp (EVar "LexError") (EVar "problem")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))))))
(DTypeSig false "plainQuoted" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int"))))))
(DFunDef false "plainQuoted" ((PVar "src") (PVar "pos")) (ELetGroup ((lgb "holeStart" (clause ((PVar "i") (PVar "depth")) (EMatch (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "i")) (arm PWild ((GBool (EBinOp "<=" (EVar "i") (ELit (LInt 0))))) (EVar "None")) (arm (PLit (LChar "\"")) () (EVar "None")) (arm (PLit (LChar "\n")) () (EVar "None")) (arm (PLit (LChar "}")) () (EApp (EApp (EVar "holeStart") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1))))) (arm (PLit (LChar "{")) ((GBool (EBinOp ">" (EVar "depth") (ELit (LInt 0))))) (EApp (EApp (EVar "holeStart") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (arm (PLit (LChar "{")) () (EIf (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (ELit (LChar "\\"))) (EApp (EVar "Some") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "None"))) (arm PWild () (EApp (EApp (EVar "holeStart") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "depth")))))) (lgb "unescaped" (clause ((PVar "i") (PVar "depth") (PVar "inString") (PVar "acc")) (EMatch (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "i")) (arm PWild ((GBool (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "src"))))) (EVar "None")) (arm (PLit (LChar "\n")) () (EVar "None")) (arm (PLit (LChar "\"")) () (EVar "None")) (arm (PLit (LChar "\\")) ((GBool (EApp (EVar "isQuote") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EApp (EApp (EApp (EVar "unescaped") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "depth")) (EApp (EVar "not") (EVar "inString"))) (EBinOp "::" (ELit (LChar "\"")) (EVar "acc")))) (arm (PLit (LChar "\\")) ((GBool (EBinOp "||" (EApp (EVar "not") (EVar "inString")) (EApp (EApp (EVar "elem") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EListLit (ELit (LChar "\\")) (ELit (LChar "{"))))))) (EVar "None")) (arm (PLit (LChar "{")) ((GBool (EApp (EVar "not") (EVar "inString")))) (EApp (EApp (EApp (EApp (EVar "unescaped") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "inString")) (EBinOp "::" (ELit (LChar "{")) (EVar "acc")))) (arm (PLit (LChar "}")) ((GBool (EApp (EVar "not") (EVar "inString")))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "Some") (ETuple (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EBinOp "::" (ELit (LChar "}")) (EVar "acc")))) (EApp (EApp (EApp (EApp (EVar "unescaped") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "inString")) (EBinOp "::" (ELit (LChar "}")) (EVar "acc"))))) (arm (PVar "c") () (EApp (EApp (EApp (EApp (EVar "unescaped") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "inString")) (EBinOp "::" (EVar "c") (EVar "acc")))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "holeStart") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (ELit (LInt 0)))) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "unescaped") (EVar "pos")) (ELit (LInt 0))) (EVar "False")) (EListLit))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "end") (PVar "inner")) () (ELet false (PVar "old") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "start")) (EVar "end")) (ELet false (PVar "new") (EBinOp "++" (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "start")) (EVar "pos")) (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EVar "inner"))))) (EApp (EVar "pure") (ETuple (EVar "old") (EVar "new") (EBinOp "-" (EVar "pos") (EVar "start"))))))))))))))
(DTypeSig false "notAnOperator" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyCon "LexError")))))
(DFunDef false "notAnOperator" (PWild (PVar "pos") (PLit (LChar "\\"))) (EApp (EApp (EApp (EVar "LexError") (EVar "HsLambda")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))
(DFunDef false "notAnOperator" ((PVar "src") (PVar "pos") (PLit (LChar "$"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "pos") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (ELit (LChar "<")))) (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (ELit (LChar ">")))) (EApp (EApp (EApp (EVar "LexError") (EApp (EApp (EVar "HsOperator") (ELit (LString "<$>"))) (ELit (LString "map f xs")))) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "notAnOperator" (PWild (PVar "pos") (PLit (LChar "$"))) (EApp (EApp (EApp (EVar "LexError") (EVar "HsDollar")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))
(DFunDef false "notAnOperator" (PWild (PVar "pos") (PLit (LChar "^"))) (EApp (EApp (EApp (EVar "LexError") (EApp (EApp (EVar "HsOperator") (ELit (LString "^"))) (ELit (LString "pow x y")))) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))
(DFunDef false "notAnOperator" ((PVar "src") (PVar "pos") (PLit (LChar "?"))) (EIf (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (ELit (LChar "?"))) (EApp (EApp (EApp (EVar "LexError") (EApp (EApp (EVar "HsOperator") (ELit (LString "??"))) (ELit (LString "optionOr default x")))) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "notAnOperator" (PWild (PVar "pos") (PVar "c")) (EApp (EApp (EApp (EVar "LexError") (EApp (EVar "UnexpectedCharacter") (EApp (EVar "charToStr") (EVar "c")))) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnosticKind" true))))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "Token" true) (mem "RawTok" true))))
(DUse false (UseGroup ("frontend" "lex_literal") ((mem "LiteralFlavor" true) (mem "LiteralPart" true) (mem "LiteralCursor" true) (mem "LiteralRead" true) (mem "LiteralStop" true) (mem "LexError" true) (mem "readLiteral" false) (mem "readCharacter" false) (mem "readByteLiteral" false) (mem "readRawLiteral" false) (mem "hashRun" false) (mem "charAt" false) (mem "identEnd" false) (mem "copyCharRange" false) (mem "dedentSegments" false) (mem "dedentTripleInterp" false))))
(DUse false (UseGroup ("frontend" "lex_number") ((mem "readNumber" false) (mem "missingWhole" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("support" "char") ((mem "isSp" false) (mem "isTab" false) (mem "isNL" false) (mem "isCR" false) (mem "isQuote" false) (mem "isApos" false) (mem "isBackslash" false) (mem "isBacktick" false) (mem "isSpace" false) (mem "isDigit" false) (mem "isLower" false) (mem "isUpper" false) (mem "isAlnum" false))))
(DTypeSig false "keywordOrIdent" (TyFun (TyCon "String") (TyCon "Token")))
(DFunDef false "keywordOrIdent" ((PLit (LString "let"))) (EVar "TLet"))
(DFunDef false "keywordOrIdent" ((PLit (LString "rec"))) (EVar "TRec"))
(DFunDef false "keywordOrIdent" ((PLit (LString "with"))) (EVar "TWith"))
(DFunDef false "keywordOrIdent" ((PLit (LString "mut"))) (EVar "TMut"))
(DFunDef false "keywordOrIdent" ((PLit (LString "in"))) (EVar "TIn"))
(DFunDef false "keywordOrIdent" ((PLit (LString "if"))) (EVar "TIf"))
(DFunDef false "keywordOrIdent" ((PLit (LString "then"))) (EVar "TThen"))
(DFunDef false "keywordOrIdent" ((PLit (LString "else"))) (EVar "TElse"))
(DFunDef false "keywordOrIdent" ((PLit (LString "match"))) (EVar "TMatch"))
(DFunDef false "keywordOrIdent" ((PLit (LString "data"))) (EVar "TData"))
(DFunDef false "keywordOrIdent" ((PLit (LString "interface"))) (EVar "TInterface"))
(DFunDef false "keywordOrIdent" ((PLit (LString "default"))) (EVar "TDefault"))
(DFunDef false "keywordOrIdent" ((PLit (LString "impl"))) (EVar "TImpl"))
(DFunDef false "keywordOrIdent" ((PLit (LString "import"))) (EVar "TImport"))
(DFunDef false "keywordOrIdent" ((PLit (LString "export"))) (EVar "TExport"))
(DFunDef false "keywordOrIdent" ((PLit (LString "public"))) (EVar "TPublic"))
(DFunDef false "keywordOrIdent" ((PLit (LString "where"))) (EVar "TWhere"))
(DFunDef false "keywordOrIdent" ((PLit (LString "of"))) (EVar "TOf"))
(DFunDef false "keywordOrIdent" ((PLit (LString "do"))) (EVar "TDo"))
(DFunDef false "keywordOrIdent" ((PLit (LString "defer"))) (EVar "TDefer"))
(DFunDef false "keywordOrIdent" ((PLit (LString "as"))) (EVar "TAs"))
(DFunDef false "keywordOrIdent" ((PLit (LString "extern"))) (EVar "TExtern"))
(DFunDef false "keywordOrIdent" ((PLit (LString "requires"))) (EVar "TRequires"))
(DFunDef false "keywordOrIdent" ((PLit (LString "deriving"))) (EVar "TDeriving"))
(DFunDef false "keywordOrIdent" ((PLit (LString "type"))) (EVar "TType"))
(DFunDef false "keywordOrIdent" ((PLit (LString "newtype"))) (EVar "TNewtype"))
(DFunDef false "keywordOrIdent" ((PLit (LString "prop"))) (EVar "TProp"))
(DFunDef false "keywordOrIdent" ((PLit (LString "test"))) (EVar "TTest"))
(DFunDef false "keywordOrIdent" ((PLit (LString "bench"))) (EVar "TBench"))
(DFunDef false "keywordOrIdent" ((PLit (LString "effect"))) (EVar "TEffect"))
(DFunDef false "keywordOrIdent" ((PLit (LString "function"))) (EVar "TFunction"))
(DFunDef false "keywordOrIdent" ((PVar "s")) (EApp (EVar "TIdent") (EVar "s")))
(DTypeSig false "identToken" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Token")))))
(DFunDef false "identToken" ((PVar "src") (PVar "pos") (PVar "e")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "pos")) (ELit (LChar "_"))) (EBinOp "==" (EBinOp "-" (EVar "e") (EVar "pos")) (ELit (LInt 1)))) (EVar "TUnderscore") (EIf (EApp (EApp (EApp (EVar "kwCandidate") (EVar "src")) (EVar "pos")) (EVar "e")) (EApp (EVar "keywordOrIdent") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "e"))) (EIf (EVar "otherwise") (EApp (EVar "TIdent") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "kwCandidate" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "kwCandidate" ((PVar "src") (PVar "pos") (PVar "e")) (EBlock (DoLet false false (PVar "n") (EBinOp "-" (EVar "e") (EVar "pos"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 2))) (EBinOp "<=" (EVar "n") (ELit (LInt 9)))) (EApp (EVar "kwStart") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "pos")))))))
(DTypeSig false "kwStart" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "kwStart" ((PLit (LChar "a"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "b"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "d"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "e"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "f"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "i"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "l"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "m"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "n"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "o"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "p"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "r"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "t"))) (EVar "True"))
(DFunDef false "kwStart" ((PLit (LChar "w"))) (EVar "True"))
(DFunDef false "kwStart" (PWild) (EVar "False"))
(DData Private "LexFrame" () ((variant "CodeFrame" (ConPos)) (variant "HoleFrame" (ConPos (TyCon "LiteralFlavor") (TyCon "Int") (TyCon "Int") (TyCon "LexFrame")))) ())
(DData Private "ScanCursor" () ((variant "ScanCursor" (ConNamed (field "cursorSource" (TyApp (TyCon "Array") (TyCon "Char"))) (field "cursorPos" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "cursorFrame" (TyApp (TyCon "Ref") (TyCon "LexFrame")))))) ())
(DTypeSig true "scanRaw" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "RawTok"))))
(DFunDef false "scanRaw" ((PVar "s")) (EApp (EVar "scanRawChars") (EApp (EVar "stringToChars") (EVar "s"))))
(DTypeSig true "scanRawChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "RawTok"))))
(DFunDef false "scanRawChars" ((PVar "src")) (EApp (EVar "dedentTripleInterp") (EApp (EVar "scanRawUndedentedChars") (EVar "src"))))
(DTypeSig true "scanRawUndedentedChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "RawTok"))))
(DFunDef false "scanRawUndedentedChars" ((PVar "src")) (EApp (EVar "scan") (ERecordCreate "ScanCursor" ((fa "cursorSource" (EVar "src")) (fa "cursorPos" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "cursorFrame" (EApp (EVar "Ref") (EVar "CodeFrame")))))))
(DTypeSig false "scan" (TyFun (TyCon "ScanCursor") (TyApp (TyCon "List") (TyCon "RawTok"))))
(DFunDef false "scan" ((PVar "cursor")) (EMatch (EApp (EApp (EVar "scanOne") (EVar "cursor")) (EUnOp "!" (EFieldAccess (EVar "cursor") "cursorPos"))) (arm (PAs "end" (PCon "REnd" PWild)) () (EListLit (EVar "end"))) (arm (PVar "token") () (EBinOp "::" (EVar "token") (EApp (EVar "scan") (EVar "cursor"))))))
(DTypeSig false "moveTo" (TyFun (TyCon "ScanCursor") (TyFun (TyCon "Int") (TyFun (TyCon "RawTok") (TyCon "RawTok")))))
(DFunDef false "moveTo" ((PVar "cursor") (PVar "next") (PVar "token")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cursor") "cursorPos")) (EVar "next"))) (DoExpr (EVar "token"))))
(DTypeSig false "emit" (TyFun (TyCon "ScanCursor") (TyFun (TyCon "Token") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "RawTok"))))))
(DFunDef false "emit" ((PVar "cursor") (PVar "token") (PVar "start") (PVar "end")) (EApp (EApp (EApp (EVar "moveTo") (EVar "cursor")) (EVar "end")) (EApp (EApp (EApp (EVar "RTok") (EVar "token")) (EVar "start")) (EVar "end"))))
(DTypeSig false "fail" (TyFun (TyCon "ScanCursor") (TyFun (TyCon "LexError") (TyCon "RawTok"))))
(DFunDef false "fail" ((PVar "cursor") (PCon "LexError" (PVar "kind") (PVar "start") (PVar "end"))) (EApp (EApp (EApp (EVar "moveTo") (EVar "cursor")) (EApp (EVar "arrayLength") (EFieldAccess (EVar "cursor") "cursorSource"))) (EApp (EApp (EApp (EVar "RTok") (EApp (EVar "TLexError") (EVar "kind"))) (EVar "start")) (EVar "end"))))
(DTypeSig false "emitRead" (TyFun (TyCon "ScanCursor") (TyFun (TyCon "Int") (TyFun (TyFun (TyVar "a") (TyCon "Token")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LexError")) (TyTuple (TyVar "a") (TyCon "Int"))) (TyCon "RawTok"))))))
(DFunDef false "emitRead" ((PVar "cursor") (PVar "start") (PVar "token") (PCon "Ok" (PTuple (PVar "value") (PVar "end")))) (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EApp (EVar "token") (EVar "value"))) (EVar "start")) (EVar "end")))
(DFunDef false "emitRead" ((PVar "cursor") PWild PWild (PCon "Err" (PVar "problem"))) (EApp (EApp (EVar "fail") (EVar "cursor")) (EVar "problem")))
(DTypeSig false "scanOne" (TyFun (TyCon "ScanCursor") (TyFun (TyCon "Int") (TyCon "RawTok"))))
(DFunDef false "scanOne" ((PVar "cursor") (PVar "pos")) (EBlock (DoLet false false (PVar "src") (EFieldAccess (EVar "cursor") "cursorSource")) (DoExpr (EIf (EBinOp ">=" (EVar "pos") (EApp (EVar "arrayLength") (EVar "src"))) (EApp (EVar "REnd") (EApp (EVar "arrayLength") (EVar "src"))) (EApp (EApp (EApp (EApp (EVar "scanAt") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "pos")) (EVar "src")))))))
(DTypeSig false "scanAt" (TyFun (TyCon "ScanCursor") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyCon "RawTok"))))))
(DFunDef false "scanAt" ((PVar "cursor") (PVar "src") (PVar "pos") (PVar "c")) (EIf (EApp (EVar "isSpace") (EVar "c")) (EApp (EApp (EVar "scanOne") (EVar "cursor")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EIf (EBinOp "||" (EApp (EVar "isNL") (EVar "c")) (EApp (EVar "isCR") (EVar "c"))) (EApp (EApp (EApp (EVar "scanNewline") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EIf (EApp (EVar "isLower") (EVar "c")) (EApp (EApp (EApp (EVar "scanWord") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EIf (EApp (EVar "isUpper") (EVar "c")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "identEnd") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EApp (EVar "TUpper") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "end")))) (EVar "pos")) (EVar "end")))) (EIf (EApp (EVar "isDigit") (EVar "c")) (EApp (EApp (EApp (EApp (EVar "emitRead") (EVar "cursor")) (EVar "pos")) (EVar "identity")) (EApp (EApp (EVar "readNumber") (EVar "src")) (EVar "pos"))) (EIf (EApp (EVar "isQuote") (EVar "c")) (EApp (EApp (EApp (EVar "scanLiteral") (EVar "cursor")) (EUnOp "!" (EFieldAccess (EVar "cursor") "cursorFrame"))) (EApp (EApp (EVar "openingLiteral") (EVar "src")) (EVar "pos"))) (EIf (EApp (EVar "isApos") (EVar "c")) (EApp (EApp (EApp (EApp (EVar "emitRead") (EVar "cursor")) (EVar "pos")) (EVar "TChar")) (EApp (EApp (EVar "readCharacter") (EVar "src")) (EVar "pos"))) (EIf (EApp (EVar "isBacktick") (EVar "c")) (EApp (EApp (EApp (EVar "scanBacktick") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "_"))) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "identEnd") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EApp (EApp (EApp (EVar "identToken") (EVar "src")) (EVar "pos")) (EVar "end"))) (EVar "pos")) (EVar "end")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "-"))) (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (ELit (LChar "-")))) (EApp (EApp (EApp (EVar "scanLineComment") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "#"))) (EBinOp "==" (EVar "pos") (ELit (LInt 0)))) (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (ELit (LInt 1))) (ELit (LChar "!")))) (EApp (EApp (EApp (EVar "scanLineComment") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "{"))) (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (ELit (LChar "-")))) (EApp (EApp (EApp (EVar "scanBlockComment") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "scanOp") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EVar "c")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))))))))
(DTypeSig false "scanWord" (TyFun (TyCon "ScanCursor") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "RawTok")))))
(DFunDef false "scanWord" ((PVar "cursor") (PVar "src") (PVar "pos")) (EIf (EApp (EApp (EVar "opensByteLiteral") (EVar "src")) (EVar "pos")) (EApp (EApp (EApp (EVar "scanByte") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EIf (EApp (EApp (EVar "opensRawLiteral") (EVar "src")) (EVar "pos")) (EApp (EApp (EApp (EApp (EVar "emitRead") (EVar "cursor")) (EVar "pos")) (EVar "TString")) (EApp (EApp (EVar "readRawLiteral") (EVar "src")) (EVar "pos"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "identEnd") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EApp (EApp (EApp (EVar "identToken") (EVar "src")) (EVar "pos")) (EVar "end"))) (EVar "pos")) (EVar "end")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "scanBacktick" (TyFun (TyCon "ScanCursor") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "RawTok")))))
(DFunDef false "scanBacktick" ((PVar "cursor") (PVar "src") (PVar "pos")) (EBlock (DoLet false false (PVar "close") (EApp (EApp (EApp (EVar "findFrom") (EVar "isBacktick")) (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EApp (EVar "TBacktickIdent") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "close")))) (EVar "pos")) (EApp (EApp (EMethodRef "min") (EBinOp "+" (EVar "close") (ELit (LInt 1)))) (EApp (EVar "arrayLength") (EVar "src")))))))
(DTypeSig false "findFrom" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "findFrom" ((PVar "wanted") (PVar "src") (PVar "p0")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "p") (EApp (EVar "arrayLength") (EVar "src"))) (EApp (EVar "wanted") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "p")) (EVar "src")))) (EVar "p") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "p0"))))
(DTypeSig false "scanLineComment" (TyFun (TyCon "ScanCursor") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "RawTok")))))
(DFunDef false "scanLineComment" ((PVar "cursor") (PVar "src") (PVar "pos")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EApp (EVar "findFrom") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "isNL") (EVar "c")) (EApp (EVar "isCR") (EVar "c"))))) (EVar "src")) (EVar "pos"))) (DoExpr (EApp (EApp (EApp (EVar "moveTo") (EVar "cursor")) (EVar "end")) (EApp (EApp (EVar "RComment") (EVar "pos")) (EVar "end"))))))
(DTypeSig false "scanBlockComment" (TyFun (TyCon "ScanCursor") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "RawTok")))))
(DFunDef false "scanBlockComment" ((PVar "cursor") (PVar "src") (PVar "pos")) (EMatch (EApp (EApp (EVar "blockCommentEnd") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (arm (PCon "Some" (PVar "end")) () (EApp (EApp (EApp (EVar "moveTo") (EVar "cursor")) (EVar "end")) (EApp (EApp (EVar "RComment") (EVar "pos")) (EVar "end")))) (arm (PCon "None") () (EApp (EApp (EVar "fail") (EVar "cursor")) (EApp (EApp (EApp (EVar "LexError") (EVar "UnterminatedComment")) (EVar "pos")) (EApp (EVar "arrayLength") (EVar "src")))))))
(DTypeSig false "blockCommentEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "blockCommentEnd" ((PVar "src") (PVar "p0")) (ELetGroup ((lgb "go" (clause ((PVar "p") (PVar "depth")) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "Some") (EVar "p")) (EIf (EBinOp ">=" (EVar "p") (EApp (EVar "arrayLength") (EVar "src"))) (EVar "None") (EIf (EVar "otherwise") (EMatch (ETuple (EApp (EApp (EVar "arrayGetUnsafe") (EVar "p")) (EVar "src")) (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "p") (ELit (LInt 1))))) (arm (PTuple (PLit (LChar "{")) (PLit (LChar "-"))) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 2)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1))))) (arm (PTuple (PLit (LChar "-")) (PLit (LChar "}"))) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 2)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (arm PWild () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "depth")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "p0")) (ELit (LInt 1)))))
(DTypeSig false "scanNewline" (TyFun (TyCon "ScanCursor") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "RawTok")))))
(DFunDef false "scanNewline" ((PVar "cursor") (PVar "src") (PVar "pos")) (EBlock (DoLet false false (PTuple (PVar "indent") (PVar "next")) (EApp (EApp (EVar "nextLine") (EVar "src")) (EVar "pos"))) (DoExpr (EIf (EApp (EApp (EVar "startsComment") (EVar "src")) (EVar "next")) (EApp (EApp (EVar "scanOne") (EVar "cursor")) (EVar "next")) (EMatch (EApp (EApp (EVar "leadingOp") (EVar "src")) (EVar "next")) (arm (PCon "Some" (PTuple (PVar "token") (PVar "width"))) () (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EVar "token")) (EVar "next")) (EBinOp "+" (EVar "next") (EVar "width")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "moveTo") (EVar "cursor")) (EVar "next")) (EApp (EApp (EVar "RNewline") (EVar "indent")) (EVar "pos")))))))))
(DTypeSig false "nextLine" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "nextLine" ((PVar "src") (PVar "p0")) (ELetGroup ((lgb "go" (clause ((PVar "p") (PVar "indent")) (EIf (EBinOp ">=" (EVar "p") (EApp (EVar "arrayLength") (EVar "src"))) (ETuple (ELit (LInt 0)) (EVar "p")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "goAt") (EVar "p")) (EVar "indent")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "p")) (EVar "src"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "goAt" (clause ((PVar "p") (PVar "indent") (PVar "c")) (EIf (EBinOp "||" (EApp (EVar "isNL") (EVar "c")) (EApp (EVar "isCR") (EVar "c"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (ELit (LInt 0))) (EIf (EApp (EVar "isSp") (EVar "c")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EBinOp "+" (EVar "indent") (ELit (LInt 1)))) (EIf (EApp (EVar "isTab") (EVar "c")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EBinOp "*" (EBinOp "+" (EBinOp "/" (EVar "indent") (ELit (LInt 8))) (ELit (LInt 1))) (ELit (LInt 8)))) (EIf (EVar "otherwise") (ETuple (EVar "indent") (EVar "p")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "go") (EVar "p0")) (ELit (LInt 0)))))
(DTypeSig false "startsComment" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "startsComment" ((PVar "src") (PVar "p")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (ELit (LChar "-"))) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p")) (ELit (LChar "-"))) (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p")) (ELit (LChar "{"))))))
(DTypeSig false "leadingOp" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Token") (TyCon "Int"))))))
(DFunDef false "leadingOp" ((PVar "src") (PVar "p")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p"))) (DoLet false false (PVar "next") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "p") (ELit (LInt 1))))) (DoExpr (EMatch (EApp (EApp (EVar "pairOp") (EVar "c")) (EVar "next")) (arm (PCon "Some" (PVar "token")) () (EIf (EApp (EVar "continuesLine") (EVar "token")) (EApp (EVar "Some") (ETuple (EVar "token") (ELit (LInt 2)))) (EVar "None"))) (arm (PCon "None") () (EMatch (EVar "c") (arm (PLit (LChar "-")) ((GBool (EApp (EVar "isSp") (EVar "next")))) (EApp (EVar "Some") (ETuple (EVar "TMinus") (ELit (LInt 1))))) (arm (PLit (LChar "+")) () (EApp (EVar "Some") (ETuple (EVar "TPlus") (ELit (LInt 1))))) (arm (PLit (LChar "*")) () (EApp (EVar "Some") (ETuple (EVar "TStar") (ELit (LInt 1))))) (arm (PLit (LChar "/")) () (EApp (EVar "Some") (ETuple (EVar "TSlash") (ELit (LInt 1))))) (arm (PLit (LChar "%")) () (EApp (EVar "Some") (ETuple (EVar "TMod") (ELit (LInt 1))))) (arm (PLit (LChar "<")) () (EApp (EVar "Some") (ETuple (EVar "TLt") (ELit (LInt 1))))) (arm (PLit (LChar ">")) () (EApp (EVar "Some") (ETuple (EVar "TGt") (ELit (LInt 1))))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "continuesLine" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "continuesLine" ((PCon "TPipeRight")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TRCompose")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TLCompose")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TLeq")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TGeq")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TAnd")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TOr")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TPlusPlus")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TCons")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TEqEq")) (EVar "True"))
(DFunDef false "continuesLine" ((PCon "TNeq")) (EVar "True"))
(DFunDef false "continuesLine" (PWild) (EVar "False"))
(DTypeSig false "openingLiteral" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "LiteralCursor"))))
(DFunDef false "openingLiteral" ((PVar "src") (PVar "quote")) (EIf (EBinOp "&&" (EApp (EVar "isQuote") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "quote") (ELit (LInt 1))))) (EApp (EVar "isQuote") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "quote") (ELit (LInt 2)))))) (EApp (EApp (EApp (EApp (EApp (EVar "LiteralCursor") (EBinOp "+" (EVar "quote") (ELit (LInt 3)))) (EVar "quote")) (EVar "TripleLiteral")) (EVar "InitialLiteral")) (EVar "False")) (EApp (EApp (EApp (EApp (EApp (EVar "LiteralCursor") (EBinOp "+" (EVar "quote") (ELit (LInt 1)))) (EVar "quote")) (EVar "PlainLiteral")) (EVar "InitialLiteral")) (EVar "False"))))
(DTypeSig false "scanLiteral" (TyFun (TyCon "ScanCursor") (TyFun (TyCon "LexFrame") (TyFun (TyCon "LiteralCursor") (TyCon "RawTok")))))
(DFunDef false "scanLiteral" ((PVar "cursor") (PVar "outer") (PVar "at")) (EMatch (EApp (EApp (EVar "readLiteral") (EFieldAccess (EVar "cursor") "cursorSource")) (EVar "at")) (arm (PCon "Err" (PVar "problem")) () (EApp (EApp (EVar "fail") (EVar "cursor")) (EVar "problem"))) (arm (PCon "Ok" (PCon "LiteralRead" (PVar "text") (PVar "next") (PCon "LiteralClose") (PVar "leading"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cursor") "cursorFrame")) (EVar "outer"))) (DoExpr (EApp (EApp (EApp (EVar "moveTo") (EVar "cursor")) (EVar "next")) (EApp (EApp (EApp (EApp (EVar "closedLiteral") (EVar "at")) (EVar "text")) (EVar "next")) (EVar "leading")))))) (arm (PCon "Ok" (PCon "LiteralRead" (PVar "text") (PVar "next") (PCon "LiteralHole") PWild)) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cursor") "cursorFrame")) (EApp (EApp (EApp (EApp (EVar "HoleFrame") (EFieldAccess (EVar "at") "literalFlavor")) (EFieldAccess (EVar "at") "literalQuoteOpen")) (ELit (LInt 1))) (EVar "outer")))) (DoExpr (EApp (EApp (EApp (EVar "moveTo") (EVar "cursor")) (EVar "next")) (EApp (EApp (EApp (EVar "openedHole") (EVar "at")) (EVar "text")) (EVar "next"))))))))
(DTypeSig false "closedLiteral" (TyFun (TyCon "LiteralCursor") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "RawTok"))))))
(DFunDef false "closedLiteral" ((PVar "at") (PVar "text") (PVar "next") (PVar "leading")) (EMatch (ETuple (EFieldAccess (EVar "at") "literalPart") (EFieldAccess (EVar "at") "literalFlavor")) (arm (PTuple (PCon "InitialLiteral") (PCon "TripleLiteral")) ((GBool (EVar "leading"))) (EApp (EApp (EApp (EVar "RTok") (EApp (EVar "TString") (EApp (EVar "dedentOne") (EVar "text")))) (EFieldAccess (EVar "at") "literalQuoteOpen")) (EVar "next"))) (arm (PTuple (PCon "InitialLiteral") PWild) () (EApp (EApp (EApp (EVar "RTok") (EApp (EVar "TString") (EVar "text"))) (EFieldAccess (EVar "at") "literalQuoteOpen")) (EVar "next"))) (arm (PTuple (PCon "ContinuedLiteral") (PCon "PlainLiteral")) () (EApp (EApp (EApp (EVar "RTok") (EApp (EVar "TInterpEnd") (EVar "text"))) (EBinOp "-" (EVar "next") (ELit (LInt 1)))) (EVar "next"))) (arm (PTuple (PCon "ContinuedLiteral") (PCon "TripleLiteral")) () (EApp (EApp (EApp (EVar "RTok") (EApp (EVar "TInterpEnd") (EVar "text"))) (EBinOp "-" (EVar "next") (ELit (LInt 3)))) (EVar "next")))))
(DTypeSig false "openedHole" (TyFun (TyCon "LiteralCursor") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "RawTok")))))
(DFunDef false "openedHole" ((PVar "at") (PVar "text") (PVar "next")) (EMatch (ETuple (EFieldAccess (EVar "at") "literalPart") (EFieldAccess (EVar "at") "literalFlavor")) (arm (PTuple (PCon "InitialLiteral") (PCon "PlainLiteral")) () (EApp (EApp (EApp (EVar "RTok") (EApp (EVar "TInterpOpen") (EVar "text"))) (EFieldAccess (EVar "at") "literalQuoteOpen")) (EVar "next"))) (arm (PTuple (PCon "InitialLiteral") (PCon "TripleLiteral")) () (EApp (EApp (EApp (EVar "RTripleInterpOpen") (EVar "text")) (EFieldAccess (EVar "at") "literalQuoteOpen")) (EVar "next"))) (arm (PTuple (PCon "ContinuedLiteral") PWild) () (EApp (EApp (EApp (EVar "RTok") (EApp (EVar "TInterpMid") (EVar "text"))) (EBinOp "-" (EVar "next") (ELit (LInt 2)))) (EVar "next")))))
(DTypeSig false "dedentOne" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dedentOne" ((PVar "s")) (EMatch (EApp (EVar "dedentSegments") (EListLit (EVar "s"))) (arm (PList (PVar "v")) () (EVar "v")) (arm PWild () (EVar "s"))))
(DTypeSig false "openBrace" (TyFun (TyCon "ScanCursor") (TyFun (TyCon "Int") (TyCon "RawTok"))))
(DFunDef false "openBrace" ((PVar "cursor") (PVar "pos")) (EBlock (DoExpr (EMatch (EUnOp "!" (EFieldAccess (EVar "cursor") "cursorFrame")) (arm (PCon "CodeFrame") () (ELit LUnit)) (arm (PCon "HoleFrame" (PVar "flavor") (PVar "quote") (PVar "braces") (PVar "outer")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cursor") "cursorFrame")) (EApp (EApp (EApp (EApp (EVar "HoleFrame") (EVar "flavor")) (EVar "quote")) (EBinOp "+" (EVar "braces") (ELit (LInt 1)))) (EVar "outer")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EVar "TLBrace")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))))
(DTypeSig false "closeBrace" (TyFun (TyCon "ScanCursor") (TyFun (TyCon "Int") (TyCon "RawTok"))))
(DFunDef false "closeBrace" ((PVar "cursor") (PVar "pos")) (EMatch (EUnOp "!" (EFieldAccess (EVar "cursor") "cursorFrame")) (arm (PCon "CodeFrame") () (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EVar "TRBrace")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (arm (PCon "HoleFrame" (PVar "flavor") (PVar "quote") (PLit (LInt 1)) (PVar "outer")) () (EApp (EApp (EApp (EVar "scanLiteral") (EVar "cursor")) (EVar "outer")) (EApp (EApp (EApp (EApp (EApp (EVar "LiteralCursor") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "quote")) (EVar "flavor")) (EVar "ContinuedLiteral")) (EVar "False")))) (arm (PCon "HoleFrame" (PVar "flavor") (PVar "quote") (PVar "braces") (PVar "outer")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cursor") "cursorFrame")) (EApp (EApp (EApp (EApp (EVar "HoleFrame") (EVar "flavor")) (EVar "quote")) (EBinOp "-" (EVar "braces") (ELit (LInt 1)))) (EVar "outer")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EVar "TRBrace")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))))))
(DTypeSig false "opensByteLiteral" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "opensByteLiteral" ((PVar "src") (PVar "pos")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "pos")) (ELit (LChar "b"))) (EApp (EVar "isApos") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))) (EBinOp "<" (EBinOp "+" (EVar "pos") (ELit (LInt 2))) (EApp (EVar "arrayLength") (EVar "src")))) (EApp (EVar "not") (EApp (EApp (EVar "afterIdentChar") (EVar "src")) (EVar "pos")))) (EBinOp "||" (EApp (EVar "isBackslash") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2))))) (EApp (EApp (EVar "singleCharBody") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))))))
(DTypeSig false "singleCharBody" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "singleCharBody" ((PVar "src") (PVar "p")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isApos") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p")))) (EApp (EVar "isApos") (EApp (EApp (EVar "charAt") (EVar "src")) (EApp (EApp (EApp (EVar "findFrom") (EBinOp "<<" (EVar "not") (EVar "isCombiningMark"))) (EVar "src")) (EBinOp "+" (EVar "p") (ELit (LInt 1))))))))
(DTypeSig false "isCombiningMark" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isCombiningMark" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 768))) (EBinOp "<=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 879)))))
(DTypeSig false "opensRawLiteral" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "opensRawLiteral" ((PVar "src") (PVar "pos")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "pos")) (ELit (LChar "r"))) (EApp (EVar "isQuote") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EBinOp "+" (EVar "pos") (ELit (LInt 1))) (EApp (EApp (EApp (EVar "hashRun") (EVar "src")) (EApp (EVar "arrayLength") (EVar "src"))) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))))) (EApp (EVar "not") (EApp (EApp (EVar "afterIdentChar") (EVar "src")) (EVar "pos")))))
(DTypeSig false "afterIdentChar" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "afterIdentChar" ((PVar "src") (PVar "pos")) (EBinOp "&&" (EBinOp ">" (EVar "pos") (ELit (LInt 0))) (EApp (EVar "isAlnum") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))))))
(DTypeSig false "scanByte" (TyFun (TyCon "ScanCursor") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "RawTok")))))
(DFunDef false "scanByte" ((PVar "cursor") (PVar "src") (PVar "pos")) (EMatch (EApp (EApp (EVar "readByteLiteral") (EVar "src")) (EVar "pos")) (arm (PCon "Ok" (PTuple PWild (PVar "next"))) ((GBool (EApp (EApp (EApp (EVar "byteLiteralIsName") (EVar "src")) (EVar "pos")) (EVar "next")))) (EBlock (DoLet false false (PVar "old") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "next"))) (DoExpr (EApp (EApp (EVar "fail") (EVar "cursor")) (EApp (EApp (EApp (EVar "LexError") (EApp (EApp (EVar "ByteLikeIdent") (EVar "old")) (EApp (EApp (EVar "byteRename") (EVar "src")) (EVar "pos")))) (EVar "pos")) (EVar "next")))))) (arm (PVar "read") () (EApp (EApp (EApp (EApp (EVar "emitRead") (EVar "cursor")) (EVar "pos")) (EVar "TByte")) (EVar "read")))))
(DTypeSig false "byteLiteralIsName" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "byteLiteralIsName" ((PVar "src") (PVar "pos") (PVar "next")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isAlnum") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "next"))) (EApp (EApp (EVar "atLineStart") (EVar "src")) (EVar "pos"))) (EApp (EApp (EVar "afterBinderKeyword") (EVar "src")) (EVar "pos"))))
(DTypeSig false "atLineStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "atLineStart" ((PVar "src") (PVar "pos")) (EBinOp "||" (EBinOp "==" (EVar "pos") (ELit (LInt 0))) (EApp (EVar "isNL") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))))))
(DTypeSig false "afterBinderKeyword" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "afterBinderKeyword" ((PVar "src") (PVar "pos")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "blanksStart") (EVar "src")) (EVar "pos"))) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EApp (EApp (EVar "wordEndsAt") (EVar "src")) (EVar "end")) (ELit (LString "let"))) (EApp (EApp (EApp (EVar "wordEndsAt") (EVar "src")) (EVar "end")) (ELit (LString "rec")))) (EApp (EApp (EApp (EVar "wordEndsAt") (EVar "src")) (EVar "end")) (ELit (LString "mut")))))))
(DTypeSig false "blanksStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "blanksStart" ((PVar "src") (PVar "p")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "p") (ELit (LInt 0))) (EApp (EVar "isSp") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "-" (EVar "p") (ELit (LInt 1)))))) (EApp (EApp (EVar "blanksStart") (EVar "src")) (EBinOp "-" (EVar "p") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "p") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "wordEndsAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "wordEndsAt" ((PVar "src") (PVar "end") (PVar "word")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "end") (ELit (LInt 3))) (EBinOp "==" (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EBinOp "-" (EVar "end") (ELit (LInt 3)))) (EVar "end")) (EVar "word"))) (EApp (EVar "not") (EApp (EApp (EVar "afterIdentChar") (EVar "src")) (EBinOp "-" (EVar "end") (ELit (LInt 3)))))))
(DTypeSig false "byteRename" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "byteRename" ((PVar "src") (PVar "pos")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2))))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isLower") (EVar "c")) (EApp (EVar "isUpper") (EVar "c"))) (EApp (EVar "isDigit") (EVar "c"))) (EBinOp "++" (ELit (LString "b_")) (EApp (EVar "charToStr") (EVar "c"))) (ELit (LString "b_byte"))))))
(DTypeSig false "scanOp" (TyFun (TyCon "ScanCursor") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyCon "RawTok"))))))
(DFunDef false "scanOp" ((PVar "cursor") (PVar "src") (PVar "pos") (PVar "c")) (EMatch (EApp (EApp (EVar "pairOp") (EVar "c")) (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (arm (PCon "Some" (PCon "TDotDot")) () (EMatch (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (arm (PLit (LChar ".")) () (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EVar "TEllipsis")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 3))))) (arm (PLit (LChar "=")) () (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EVar "TDotDotEq")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 3))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EVar "TDotDot")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 2))))))) (arm (PCon "Some" (PVar "token")) () (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EVar "token")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 2))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "scanSingle") (EVar "cursor")) (EVar "src")) (EVar "pos")) (EVar "c")))))
(DTypeSig false "pairOp" (TyFun (TyCon "Char") (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Token")))))
(DFunDef false "pairOp" ((PLit (LChar "-")) (PLit (LChar ">"))) (EApp (EVar "Some") (EVar "TArrow")))
(DFunDef false "pairOp" ((PLit (LChar "=")) (PLit (LChar ">"))) (EApp (EVar "Some") (EVar "TFatArrow")))
(DFunDef false "pairOp" ((PLit (LChar "=")) (PLit (LChar "="))) (EApp (EVar "Some") (EVar "TEqEq")))
(DFunDef false "pairOp" ((PLit (LChar "|")) (PLit (LChar ">"))) (EApp (EVar "Some") (EVar "TPipeRight")))
(DFunDef false "pairOp" ((PLit (LChar "|")) (PLit (LChar "|"))) (EApp (EVar "Some") (EVar "TOr")))
(DFunDef false "pairOp" ((PLit (LChar "|")) (PLit (LChar "]"))) (EApp (EVar "Some") (EVar "TRArray")))
(DFunDef false "pairOp" ((PLit (LChar "[")) (PLit (LChar "|"))) (EApp (EVar "Some") (EVar "TLArray")))
(DFunDef false "pairOp" ((PLit (LChar "<")) (PLit (LChar "-"))) (EApp (EVar "Some") (EVar "TLArrow")))
(DFunDef false "pairOp" ((PLit (LChar "<")) (PLit (LChar "="))) (EApp (EVar "Some") (EVar "TLeq")))
(DFunDef false "pairOp" ((PLit (LChar "<")) (PLit (LChar "<"))) (EApp (EVar "Some") (EVar "TLCompose")))
(DFunDef false "pairOp" ((PLit (LChar ">")) (PLit (LChar "="))) (EApp (EVar "Some") (EVar "TGeq")))
(DFunDef false "pairOp" ((PLit (LChar ">")) (PLit (LChar ">"))) (EApp (EVar "Some") (EVar "TRCompose")))
(DFunDef false "pairOp" ((PLit (LChar ":")) (PLit (LChar ":"))) (EApp (EVar "Some") (EVar "TCons")))
(DFunDef false "pairOp" ((PLit (LChar ":")) (PLit (LChar "="))) (EApp (EVar "Some") (EVar "TColonEq")))
(DFunDef false "pairOp" ((PLit (LChar "+")) (PLit (LChar "+"))) (EApp (EVar "Some") (EVar "TPlusPlus")))
(DFunDef false "pairOp" ((PLit (LChar "/")) (PLit (LChar "="))) (EApp (EVar "Some") (EVar "TNeq")))
(DFunDef false "pairOp" ((PLit (LChar "&")) (PLit (LChar "&"))) (EApp (EVar "Some") (EVar "TAnd")))
(DFunDef false "pairOp" ((PLit (LChar ".")) (PLit (LChar "."))) (EApp (EVar "Some") (EVar "TDotDot")))
(DFunDef false "pairOp" ((PLit (LChar ".")) (PLit (LChar "{"))) (EApp (EVar "Some") (EVar "TDotLBrace")))
(DFunDef false "pairOp" ((PLit (LChar ".")) (PLit (LChar "*"))) (EApp (EVar "Some") (EVar "TDotStar")))
(DFunDef false "pairOp" ((PLit (LChar "!")) (PLit (LChar "="))) (EApp (EVar "Some") (EVar "TBangEq")))
(DFunDef false "pairOp" (PWild PWild) (EVar "None"))
(DTypeSig false "scanSingle" (TyFun (TyCon "ScanCursor") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyCon "RawTok"))))))
(DFunDef false "scanSingle" ((PVar "cursor") PWild (PVar "pos") (PLit (LChar "{"))) (EApp (EApp (EVar "openBrace") (EVar "cursor")) (EVar "pos")))
(DFunDef false "scanSingle" ((PVar "cursor") PWild (PVar "pos") (PLit (LChar "}"))) (EApp (EApp (EVar "closeBrace") (EVar "cursor")) (EVar "pos")))
(DFunDef false "scanSingle" ((PVar "cursor") (PVar "src") (PVar "pos") (PLit (LChar "."))) (EIf (EApp (EApp (EVar "isBareFraction") (EVar "src")) (EVar "pos")) (EApp (EApp (EVar "fail") (EVar "cursor")) (EApp (EApp (EVar "missingWhole") (EVar "src")) (EVar "pos"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "scanSingle" ((PVar "cursor") (PVar "src") (PVar "pos") (PVar "c")) (EMatch (EApp (EApp (EApp (EVar "singleOp") (EVar "src")) (EVar "pos")) (EVar "c")) (arm (PCon "Some" (PVar "token")) () (EApp (EApp (EApp (EApp (EVar "emit") (EVar "cursor")) (EVar "token")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (arm (PCon "None") ((GBool (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EApp (EVar "isQuote") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))))) (EApp (EApp (EVar "fail") (EVar "cursor")) (EApp (EApp (EApp (EVar "escapedQuote") (EVar "src")) (EVar "pos")) (EUnOp "!" (EFieldAccess (EVar "cursor") "cursorFrame"))))) (arm (PCon "None") () (EApp (EApp (EVar "fail") (EVar "cursor")) (EApp (EApp (EApp (EVar "notAnOperator") (EVar "src")) (EVar "pos")) (EVar "c"))))))
(DTypeSig false "singleOp" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Token"))))))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "("))) (EApp (EVar "Some") (EVar "TLParen")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar ")"))) (EApp (EVar "Some") (EVar "TRParen")))
(DFunDef false "singleOp" ((PVar "src") (PVar "pos") (PLit (LChar "["))) (EApp (EVar "Some") (EApp (EApp (EVar "bracketTok") (EVar "src")) (EVar "pos"))))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "]"))) (EApp (EVar "Some") (EVar "TRBracket")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar ","))) (EApp (EVar "Some") (EVar "TComma")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "."))) (EApp (EVar "Some") (EVar "TDot")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar ":"))) (EApp (EVar "Some") (EVar "TColon")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "="))) (EApp (EVar "Some") (EVar "TEqual")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "|"))) (EApp (EVar "Some") (EVar "TPipe")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "+"))) (EApp (EVar "Some") (EVar "TPlus")))
(DFunDef false "singleOp" ((PVar "src") (PVar "pos") (PLit (LChar "-"))) (EApp (EVar "Some") (EApp (EApp (EVar "minusTok") (EVar "src")) (EVar "pos"))))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "*"))) (EApp (EVar "Some") (EVar "TStar")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "/"))) (EApp (EVar "Some") (EVar "TSlash")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "%"))) (EApp (EVar "Some") (EVar "TMod")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "<"))) (EApp (EVar "Some") (EVar "TLt")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar ">"))) (EApp (EVar "Some") (EVar "TGt")))
(DFunDef false "singleOp" (PWild PWild (PLit (LChar "!"))) (EApp (EVar "Some") (EVar "TBang")))
(DFunDef false "singleOp" ((PVar "src") (PVar "pos") (PLit (LChar "@"))) (EApp (EVar "Some") (EApp (EApp (EVar "atToken") (EVar "src")) (EVar "pos"))))
(DFunDef false "singleOp" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "bracketTok" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Token"))))
(DFunDef false "bracketTok" ((PVar "src") (PVar "pos")) (EIf (EApp (EApp (EVar "afterExpr") (EVar "src")) (EVar "pos")) (EVar "TLBracketTight") (EIf (EVar "otherwise") (EVar "TLBracket") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "atToken" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Token"))))
(DFunDef false "atToken" ((PVar "src") (PVar "pos")) (EIf (EApp (EApp (EVar "afterIdentChar") (EVar "src")) (EVar "pos")) (EVar "TAsAt") (EIf (EVar "otherwise") (EVar "TAt") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "minusTok" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Token"))))
(DFunDef false "minusTok" ((PVar "src") (PVar "pos")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "pos") (ELit (LInt 0))) (EApp (EVar "isSpace") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))))) (EApp (EVar "isDigit") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))) (EVar "TMinusTight") (EIf (EVar "otherwise") (EVar "TMinus") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isBareFraction" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isBareFraction" ((PVar "src") (PVar "pos")) (EBinOp "&&" (EApp (EVar "isDigit") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (EApp (EVar "not") (EApp (EApp (EVar "afterExpr") (EVar "src")) (EVar "pos")))))
(DTypeSig false "afterExpr" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "afterExpr" ((PVar "src") (PVar "pos")) (EBinOp "&&" (EBinOp ">" (EVar "pos") (ELit (LInt 0))) (EApp (EVar "endsExpr") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))))))
(DTypeSig false "endsExpr" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "endsExpr" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isAlnum") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar ")")))) (EBinOp "==" (EVar "c") (ELit (LChar "]")))) (EBinOp "==" (EVar "c") (ELit (LChar "\"")))))
(DTypeSig false "escapedQuote" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "LexFrame") (TyCon "LexError")))))
(DFunDef false "escapedQuote" ((PVar "src") (PVar "pos") (PVar "frame")) (EBlock (DoLet false false (PVar "problem") (EMatch (EVar "frame") (arm (PCon "CodeFrame") () (EApp (EApp (EVar "EscapedQuote") (EVar "False")) (EVar "None"))) (arm (PCon "HoleFrame" PWild PWild PWild PWild) () (EApp (EApp (EVar "EscapedQuote") (EVar "True")) (EApp (EApp (EVar "plainQuoted") (EVar "src")) (EVar "pos")))))) (DoExpr (EApp (EApp (EApp (EVar "LexError") (EVar "problem")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))))))
(DTypeSig false "plainQuoted" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int"))))))
(DFunDef false "plainQuoted" ((PVar "src") (PVar "pos")) (ELetGroup ((lgb "holeStart" (clause ((PVar "i") (PVar "depth")) (EMatch (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "i")) (arm PWild ((GBool (EBinOp "<=" (EVar "i") (ELit (LInt 0))))) (EVar "None")) (arm (PLit (LChar "\"")) () (EVar "None")) (arm (PLit (LChar "\n")) () (EVar "None")) (arm (PLit (LChar "}")) () (EApp (EApp (EVar "holeStart") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1))))) (arm (PLit (LChar "{")) ((GBool (EBinOp ">" (EVar "depth") (ELit (LInt 0))))) (EApp (EApp (EVar "holeStart") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (arm (PLit (LChar "{")) () (EIf (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (ELit (LChar "\\"))) (EApp (EVar "Some") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "None"))) (arm PWild () (EApp (EApp (EVar "holeStart") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "depth")))))) (lgb "unescaped" (clause ((PVar "i") (PVar "depth") (PVar "inString") (PVar "acc")) (EMatch (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "i")) (arm PWild ((GBool (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "src"))))) (EVar "None")) (arm (PLit (LChar "\n")) () (EVar "None")) (arm (PLit (LChar "\"")) () (EVar "None")) (arm (PLit (LChar "\\")) ((GBool (EApp (EVar "isQuote") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EApp (EApp (EApp (EVar "unescaped") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "depth")) (EApp (EVar "not") (EVar "inString"))) (EBinOp "::" (ELit (LChar "\"")) (EVar "acc")))) (arm (PLit (LChar "\\")) ((GBool (EBinOp "||" (EApp (EVar "not") (EVar "inString")) (EApp (EApp (EDictApp "elem") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EListLit (ELit (LChar "\\")) (ELit (LChar "{"))))))) (EVar "None")) (arm (PLit (LChar "{")) ((GBool (EApp (EVar "not") (EVar "inString")))) (EApp (EApp (EApp (EApp (EVar "unescaped") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "inString")) (EBinOp "::" (ELit (LChar "{")) (EVar "acc")))) (arm (PLit (LChar "}")) ((GBool (EApp (EVar "not") (EVar "inString")))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "Some") (ETuple (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EBinOp "::" (ELit (LChar "}")) (EVar "acc")))) (EApp (EApp (EApp (EApp (EVar "unescaped") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "inString")) (EBinOp "::" (ELit (LChar "}")) (EVar "acc"))))) (arm (PVar "c") () (EApp (EApp (EApp (EApp (EVar "unescaped") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "inString")) (EBinOp "::" (EVar "c") (EVar "acc")))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "holeStart") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (ELit (LInt 0)))) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "unescaped") (EVar "pos")) (ELit (LInt 0))) (EVar "False")) (EListLit))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "end") (PVar "inner")) () (ELet false (PVar "old") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "start")) (EVar "end")) (ELet false (PVar "new") (EBinOp "++" (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "start")) (EVar "pos")) (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EVar "inner"))))) (EApp (EMethodRef "pure") (ETuple (EVar "old") (EVar "new") (EBinOp "-" (EVar "pos") (EVar "start"))))))))))))))
(DTypeSig false "notAnOperator" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyCon "LexError")))))
(DFunDef false "notAnOperator" (PWild (PVar "pos") (PLit (LChar "\\"))) (EApp (EApp (EApp (EVar "LexError") (EVar "HsLambda")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))
(DFunDef false "notAnOperator" ((PVar "src") (PVar "pos") (PLit (LChar "$"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "pos") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (ELit (LChar "<")))) (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (ELit (LChar ">")))) (EApp (EApp (EApp (EVar "LexError") (EApp (EApp (EVar "HsOperator") (ELit (LString "<$>"))) (ELit (LString "map f xs")))) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "notAnOperator" (PWild (PVar "pos") (PLit (LChar "$"))) (EApp (EApp (EApp (EVar "LexError") (EVar "HsDollar")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))
(DFunDef false "notAnOperator" (PWild (PVar "pos") (PLit (LChar "^"))) (EApp (EApp (EApp (EVar "LexError") (EApp (EApp (EVar "HsOperator") (ELit (LString "^"))) (ELit (LString "pow x y")))) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))
(DFunDef false "notAnOperator" ((PVar "src") (PVar "pos") (PLit (LChar "?"))) (EIf (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (ELit (LChar "?"))) (EApp (EApp (EApp (EVar "LexError") (EApp (EApp (EVar "HsOperator") (ELit (LString "??"))) (ELit (LString "optionOr default x")))) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "notAnOperator" (PWild (PVar "pos") (PVar "c")) (EApp (EApp (EApp (EVar "LexError") (EApp (EVar "UnexpectedCharacter") (EApp (EVar "charToStr") (EVar "c")))) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))
