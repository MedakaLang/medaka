# META
source_lines=584
stages=DESUGAR,MARK
# SOURCE
-- The pre-scan: forms Medaka does not have, found in the token stream before the
-- grammar reads it.  Many are habits from another language or a removed construct,
-- which the grammar would report far from the cause or as something else.  A form is
-- looked for only in a shape that no valid program has; the reason it is safe
-- stands beside its helper or its constructor.

import frontend.lex_token.{
  Token(..), isLineEndTok, isBracketCloseTok, isBracketOpenTok, isColonTok,
  isConsTok, isDedentTok, isEofTok, isEqualTok, isExportTok, isImplTok, isInTok,
  isIndentTok, isLBraceTok, isLayoutTok, isLetTok, isOfTok, isPipeTok,
  isPublicTok, isRBraceTok, isStarTok, isTUpperTok, peekTok
}
import frontend.parse_diagnostic.{ParseDiagnostic, ParseDiagnosticKind(..)}
import frontend.parse_foreign.{foreignHead}
import frontend.parse_locate.{LexedText(..), locateTokenDiagnostic}
import frontend.parse_raw_string.{rawStringEndedEarly}
import list.{findMap, sortOn}
import support.source_index.{offsetToSourcePosition}

-- The forms, in the order their diagnostics take precedence: a program that holds
-- several is told of the first one here, wherever in the text they are.
data Form =
  -- A character or literal the lexer refused.
  | Unlexed
  -- `!=`.  The lexer has a token for it, which the grammar has no use for.
  | BangEqual
  -- `let mut`.  `mut` is reserved and has no use.  The grammar gives up on the
  -- statement and reports what follows it, so only a hit here is at the `mut`.
  | LetMut
  -- `record Point = { ... }` (`recordHead`).
  | RecordHead
  -- `let = 5` (`contextualKeyword`).
  | BoundKeyword
  -- `function`, which is reserved and has no use.
  | FunctionWord
  -- `else let x = e` with no `in` (`letHasIn`).
  | LetWithoutIn
  -- `case e of` (`caseHasOf`).
  | CaseOf
  -- `case e` with arms below it (`caseArmArrow`).
  | CaseArms
  -- A name in backticks, for which the lexer has a token and the grammar no use.
  | Backticks
  -- `match e with`.  `with` is reserved and has no use; what its writer meant is
  -- told by whether a `match` stands before it on the logical line.
  | MatchWithArms
  -- Any other `with` (`withKind`).
  | OtherWith
  -- `/*`.  `/` is binary and `*` has no prefix form, so the two never meet.  Before
  -- `StarStar`, since `/**` holds a `**` too.
  | SlashStar
  -- `**`, two adjacent stars; `* *` and `(*)` are something else.
  | StarStar
  -- `!!` (`isIndexOperator`) or `>>=` (`isBindOperator`).
  | HaskellOperator
  -- `f :: T`.  `::` is cons, so it stands after a name in many a body, pattern and
  -- guard; but no declaration begins with a name and `::`.
  | DoubleColon
  -- `if c { ... }` (`braceBlock`).
  | BracedIf
  -- `while c:` and the like (`isColonHeader`).
  | ColonHeader
  -- `for x in xs` (`isForInHeader`).
  | ForInHeader
  deriving (Eq, Ord)

-- The first place of each form found, as a token index.  A valid program has next to
-- none, so a list serves.
type Hits = List (Form, Int)

noteIf : Form -> Bool -> Int -> Hits -> Hits
noteIf form isHere at hits
  | isHere && not (any ((found, _) => found == form) hits) = (form, at) :: hits
  | otherwise = hits

note : Form -> Option Int -> Hits -> Hits
note _ None hits = hits
note form (Some at) hits = noteIf form True at hits

-- ── the walk ───────────────────────────────────────────────────────────────

-- Where on its logical line a token stands.  A declaration starts where a line does
-- outside every block.
data Place = DeclStart | LineStart | WithinLine | AfterMatch deriving (Eq)

lineStartAt : Int -> Place
lineStartAt depth = if depth == 0 then DeclStart else LineStart

-- One walk over the tokens.  `depth` counts the blocks a token is in.
scan : Array Token -> Array Int -> Hits
scan toks offs = go 0 0 DeclStart []
  where
    n = arrayLength toks
    go i depth place hits
      | i >= n = hits
      | otherwise =
        let t = peekTok toks i
        let next = scanToken toks offs i place (scanLine toks i place hits)
        match t
          TIndent => go (i + 1) (depth + 1) LineStart next
          TDedent => go (i + 1) (depth - 1) (lineStartAt (depth - 1)) next
          TNewline => go (i + 1) depth (lineStartAt depth) next
          TMatch => go (i + 1) depth AfterMatch next
          TWith => go (i + 1) depth WithinLine next
          _ =>
            go
              (i + 1)
              depth
              (if place == AfterMatch then AfterMatch else WithinLine)
              next

-- The forms that a logical line begins with.
scanLine : Array Token -> Int -> Place -> Hits -> Hits
scanLine toks i DeclStart hits =
  scanHeader toks i hits
    |> note RecordHead (recordHead toks i)
    |> noteIf BoundKeyword (bindsKeyword toks i) i
scanLine toks i LineStart hits = scanHeader toks i hits
scanLine _ _ _ hits = hits

scanHeader : Array Token -> Int -> Hits -> Hits
scanHeader toks i hits =
  let t = peekTok toks i
  hits
    |> noteIf ForInHeader (t == TIdent "for" && isForInHeader toks (i + 1)) i
    |> noteIf ColonHeader (isSome (headerWord t) && isColonHeader toks i) i

-- The forms that a token shows, alone or with those next to it.
scanToken : Array Token -> Array Int -> Int -> Place -> Hits -> Hits
scanToken toks offs i place hits = match peekTok toks i
  TLexError _ => noteIf Unlexed True i hits
  TBangEq => noteIf BangEqual True i hits
  TMut => noteIf LetMut True i hits
  TFunction => noteIf FunctionWord True i hits
  TBacktickIdent _ => noteIf Backticks True i hits
  TSlash => noteIf SlashStar (isStarTok (peekTok toks (i + 1))) i hits
  TStar =>
    noteIf
      StarStar
      (isStarTok (peekTok toks (i + 1)) && isGlued offs i 1)
      i
      hits
  TBang => noteIf HaskellOperator (isIndexOperator toks offs i) i hits
  TRCompose => noteIf HaskellOperator (isBindOperator toks offs i) i hits
  TWith =>
    noteIf
      (if place == AfterMatch then MatchWithArms else OtherWith)
      True
      i
      hits
  TIf => note BracedIf (braceBlock toks (i + 1)) hits
  TThen => scanBranch toks i hits
  TElse => scanBranch toks i hits
  TIdent word => noteIf
    DoubleColon
    (place == DeclStart && isConsTok (peekTok toks (i + 1)))
    (i + 1)
    (if word == "case" then scanCase toks i hits else hits)
  _ => hits

scanBranch : Array Token -> Int -> Hits -> Hits
scanBranch toks i =
  noteIf
    LetWithoutIn
    (isLetTok (peekTok toks (i + 1)) && not (letHasIn toks (i + 2)))
    (i + 1)

scanCase : Array Token -> Int -> Hits -> Hits
scanCase toks i hits
  | caseHasOf toks (i + 1) = noteIf CaseOf True i hits
  | otherwise = noteIf CaseArms (isSome (caseArmArrow toks (i + 1))) i hits

-- Whether token `i + 1` begins `width` characters after token `i` does.
isGlued : Array Int -> Int -> Int -> Bool
isGlued offs i width =
  arrayGetUnsafe (i + 1) offs == arrayGetUnsafe i offs + width

-- ── the diagnostics ────────────────────────────────────────────────────────

-- The refusal of a token stream before it is parsed, or `None` where the grammar
-- decides.  A raw string that ended early is reported over any form found, which may
-- be the text after it.  `medaka fmt` asks this without a parse.
export
prescanDiagnostic : LexedText -> Option ParseDiagnostic
prescanDiagnostic text = do
  (at, kind) <- findMap (refusal text) (sortOn fst (scan text.toks text.offs))
  let found = locateTokenDiagnostic text kind at
  Some (optionOr found (rawStringEndedEarly text))

-- What a hit is reported as, and at which token.
refusal : LexedText -> (Form, Int) -> Option (Int, ParseDiagnosticKind)
refusal text (form, i) = match form
  Unlexed => unlexedRefusal text.toks i
  BangEqual => Some (i, BadNeq)
  LetMut => Some (i, GenericParse letMutRemovedMsg)
  RecordHead => Some (i, GenericParse recordRemovedMsg)
  BoundKeyword => map (word => (i, ReservedKeyword word)) (contextualKeyword t)
  FunctionWord => Some (i, GenericParse (functionMsg text.toks i))
  -- No block ends inside a bracket, so in one that is never closed the `let` has
  -- what follows the missing bracket around it, and that bracket is the mistake.
  LetWithoutIn if inUnclosedBracket text.toks i => None
  LetWithoutIn => Some (i, GenericParse inlineLetMissingInMsg)
  CaseOf => Some (i, HsCase)
  CaseArms if areArmsBelow text i => Some (i, GenericParse caseArmsMsg)
  CaseArms => None
  Backticks => Some (i, GenericParse backtickInfixMsg)
  MatchWithArms if tokenBefore text.toks i == TMatch =>
    Some (i, ReservedKeyword "with")
  MatchWithArms => Some (i, MatchWith)
  OtherWith => Some (i, withKind text.toks i)
  SlashStar => Some (i, BlockComment)
  StarStar => Some (i, NoPow)
  HaskellOperator if t == TRCompose => Some (i, HsOperator ">>=" "andThen m f")
  HaskellOperator => Some (i, HsOperator "!!" "xs[i]")
  DoubleColon => Some (i, HsSignature)
  BracedIf => Some (i, BraceBlock)
  ColonHeader => map (word => (i, ForeignKeyword word)) (headerWord t)
  ForInHeader => Some (i, ForeignKeyword "for")
  where
    t = peekTok text.toks i

unlexedRefusal : Array Token -> Int -> Option (Int, ParseDiagnosticKind)
unlexedRefusal toks i = match peekTok toks i
  TLexError (UnexpectedCharacter ";") =>
    Some (optionOr (i, Semicolon) (foreignHead toks i))
  TLexError problem => Some (i, problem)
  _ => None

-- The grammar has productions that refuse `let mut` too.
export
letMutRemovedMsg : String
letMutRemovedMsg =
  "`let mut` has been removed; bindings are immutable, so use a `Ref` cell: `let x = Ref 0`, then `x := v` and `!x`"

recordRemovedMsg : String
recordRemovedMsg =
  "`record` is not a keyword; declare a record as `data X = { field : T }`"

-- `function f(a, b)` is a definition in JavaScript's form, and any other use of the
-- word the removed match on an argument without a name.
functionMsg : Array Token -> Int -> String
functionMsg toks i = match (peekTok toks (i + 1), peekTok toks (i + 2))
  (TIdent _, TLParen) => "Medaka has no `function`; write `f x = ...`"
  _ =>
    "`function` is not a keyword; write `x => match x` with the arms indented below it"

inlineLetMissingInMsg : String
inlineLetMissingInMsg =
  "inline `let` requires `in`, as in `else let x = e in body`; for a multi-line body put `else` on its own line and indent the block"

caseArmsMsg : String
caseArmsMsg =
  "Medaka has no `case`; write `match e` with indented `pattern => body` arms"

backtickInfixMsg : String
backtickInfixMsg = "Medaka has no infix backticks; write `f x y`"

letRecWithRemovedMsg : String
letRecWithRemovedMsg =
  "`let rec ... with` has been removed; define each binding as its own `let rec`"

recordCopyMsg : String
recordCopyMsg =
  "a copy of the record `r` with a field changed is written `{ r | field = value }`, with `|`"

-- A `with` after the record in braces is another language's record update, and one
-- between two bindings of a `let rec` the removed group.  Anywhere else it is a name.
withKind : Array Token -> Int -> ParseDiagnosticKind
withKind toks i
  | copiesRecord && inBraces (i - 1) 0 =
    ForeignForm recordCopyMsg (Some ("with", "|"))
  | startsBinding toks (i + 1) && followsRecBinding toks i =
    GenericParse letRecWithRemovedMsg
  | otherwise = ReservedKeyword "with"
  where
    copiesRecord =
      not (elem (tokenBefore toks i) [TLBrace, TComma, TEqual, TPipe])
        && (match peekTok toks (i + 1)
          TIdent _ => True
          _ => False)
    inBraces j depth
      | j < 0 || isLayoutTok (peekTok toks j) = False
      | isBracketCloseTok (peekTok toks j) = inBraces (j - 1) (depth + 1)
      | isLBraceTok (peekTok toks j) && depth == 0 = True
      | isBracketOpenTok (peekTok toks j) = inBraces (j - 1) (depth - 1)
      | otherwise = inBraces (j - 1) depth

tokenBefore : Array Token -> Int -> Token
tokenBefore toks i = if i > 0 then peekTok toks (i - 1) else TEof

-- Whether a name, its parameters and an `=` stand from [from] on.
startsBinding : Array Token -> Int -> Bool
startsBinding toks from = match peekTok toks from
  TIdent _ => go (from + 1) 0
  _ => False
  where
    go i depth
      | depth == 0 && isEqualTok (peekTok toks i) = True
      | isLineEndTok (peekTok toks i) || isInTok (peekTok toks i) = False
      | otherwise = go (i + 1) (depth + bracketStep (peekTok toks i))

-- Whether the statement that ends before [at], a line break after it aside, is a
-- `let rec` binding with its body begun.
followsRecBinding : Array Token -> Int -> Bool
followsRecBinding toks at = go (if tokenBefore toks at == TNewline then at - 2 else at - 1) 0 False
  where
    go i depth sawEq
      | i < 1 || depth < 0 = False
      | otherwise = match peekTok toks i
        TRec if depth == 0 => sawEq && isLetTok (peekTok toks (i - 1))
        TNewline if depth == 0 => False
        TEqual if depth == 0 => go (i - 1) depth True
        TDedent => go (i - 1) (depth + 1) sawEq
        TIndent => go (i - 1) (depth - 1) sawEq
        t => go (i - 1) (depth - bracketStep t) sawEq

-- ── `record` ───────────────────────────────────────────────────────────────

-- The index of `record` in a declaration that begins at `i`, after any `export` or
-- `public`, and declares a record as another language does.
--
-- `record` is an ordinary name, so the shape is what counts: `record Upper`, then
--   (a) an `=` outside brackets with a `{` after it, on that line or the next, and
--       no `|` directly in those braces; or
--   (b) the end of the logical line with no `=` outside brackets, after a `:` or
--       such a `{`.  A field on each line below `record Person` is this one: those
--       lines continue the application `record Person`.
--
-- No valid program has either.  (a) An expression that begins with `{` is a record
-- update, which has a `|`; a record literal begins with its constructor.  (b) Every
-- declaration without a keyword of its own has an `=` outside brackets, but for a
-- signature, whose name is lowercase and is followed by `:`.  The `:` or `{` asked
-- for in (b) only keeps this message off other mistakes.
recordHead : Array Token -> Int -> Option Int
recordHead toks i
  | isExportTok (peekTok toks i) || isPublicTok (peekTok toks i) =
    recordHead toks (i + 1)
  | peekTok toks i == TIdent "record"
    && isTUpperTok (peekTok toks (i + 1))
    && lineIsRecordBody toks (i + 2) 0 False = Some i
  | otherwise = None

-- Walks the logical line from `i`.  (a) is decided at the first `=` outside
-- brackets, (b) at the line's end, where `sawField` is its evidence.
lineIsRecordBody : Array Token -> Int -> Int -> Bool -> Bool
lineIsRecordBody toks i depth sawField
  | i >= arrayLength toks = sawField
  | depth == 0 && isLineEndTok (peekTok toks i) = sawField
  | depth == 0 && isEqualTok (peekTok toks i) = match braceAfterEq toks i
    Some brace => not (braceHasBar toks (brace + 1))
    None => False
  | depth == 0 && isColonTok (peekTok toks i) =
    lineIsRecordBody toks (i + 1) depth True
  | depth == 0 && isLBraceTok (peekTok toks i) =
    lineIsRecordBody toks (i + 1) 1 (not (braceHasBar toks (i + 1)))
  | isBracketOpenTok (peekTok toks i) =
    lineIsRecordBody toks (i + 1) (depth + 1) sawField
  | isBracketCloseTok (peekTok toks i) =
    lineIsRecordBody toks (i + 1) (depth - 1) sawField
  | otherwise = lineIsRecordBody toks (i + 1) depth sawField

-- The `{` after the `=` at `i`, next to it or on the line below.
braceAfterEq : Array Token -> Int -> Option Int
braceAfterEq toks i
  | isLBraceTok (peekTok toks (i + 1)) = Some (i + 1)
  | isLineEndTok (peekTok toks (i + 1)) && isLBraceTok (peekTok toks (i + 2)) =
    Some (i + 2)
  | otherwise = None

-- Whether a `|` stands directly in the braces whose `{` is before `from`.  Braces
-- that never close count as having one: nothing is known of them.
braceHasBar : Array Token -> Int -> Bool
braceHasBar toks from = go from 0
  where
    go i depth
      | i >= arrayLength toks || isEofTok (peekTok toks i) = True
      | isPipeTok (peekTok toks i) && depth == 0 = True
      | isRBraceTok (peekTok toks i) && depth == 0 = False
      | isBracketOpenTok (peekTok toks i) = go (i + 1) (depth + 1)
      | isBracketCloseTok (peekTok toks i) = go (i + 1) (depth - 1)
      | otherwise = go (i + 1) depth

-- ── keywords bound as names ────────────────────────────────────────────────

-- The reserved words the lexer lets through (`reservedIdentKeyword` leaves them
-- out).  A declaration that begins with one and has `=` or `:` next binds it as a
-- name.  In a valid program each is followed by an expression, a pattern or a name,
-- and none but `let` begins a declaration.
contextualKeyword : Token -> Option String
contextualKeyword TLet = Some "let"
contextualKeyword TRec = Some "rec"
contextualKeyword TIf = Some "if"
contextualKeyword TThen = Some "then"
contextualKeyword TElse = Some "else"
contextualKeyword _ = None

bindsKeyword : Array Token -> Int -> Bool
bindsKeyword toks i =
  isSome (contextualKeyword (peekTok toks i))
    && isBinderTok (peekTok toks (i + 1))

isBinderTok : Token -> Bool
isBinderTok TEqual = True
isBinderTok TColon = True
isBinderTok _ = False

-- ── `let` in a branch ──────────────────────────────────────────────────────

-- Whether the `let` before `from` has its `in` before the block around it ends.
letHasIn : Array Token -> Int -> Bool
letHasIn toks from = go from 0
  where
    go i depth = match peekTok toks i
      TIn if depth == 0 => True
      TIndent => go (i + 1) (depth + 1)
      TDedent => depth > 0 && go (i + 1) (depth - 1)
      TEof => False
      _ => go (i + 1) depth

-- Whether a bracket opened before token [at] is still open at the end of the text.
inUnclosedBracket : Array Token -> Int -> Bool
inUnclosedBracket toks at = closes at 0 < opens 0 0
  where
    -- The brackets open at [at].
    opens i depth
      | i >= at = depth
      | otherwise = opens (i + 1) (max 0 (depth + bracketStep (peekTok toks i)))
    -- How many of them the rest closes, `depth` being the count of open brackets
    -- since [at].
    closes i depth
      | i >= arrayLength toks = 0
      | isBracketCloseTok (peekTok toks i) && depth == 0 = 1 + closes (i + 1) 0
      | otherwise = closes (i + 1) (depth + bracketStep (peekTok toks i))

-- ── `case` ─────────────────────────────────────────────────────────────────

-- Whether an `of` follows the name `case` before the block around it ends.  Only an
-- `impl` has an `of` in a valid program, so one after an `impl` is not this one's.
caseHasOf : Array Token -> Int -> Bool
caseHasOf toks from = go from 0
  where
    go i depth
      | isOfTok (peekTok toks i) = True
      | isImplTok (peekTok toks i) || isEofTok (peekTok toks i) = False
      | isIndentTok (peekTok toks i) = go (i + 1) (depth + 1)
      | isDedentTok (peekTok toks i) = depth > 0 && go (i + 1) (depth - 1)
      | otherwise = go (i + 1) depth

-- `case e` with `pattern => body` arms on the lines under it, as Scala spells a
-- match.  The arms' lines continue the `case` line, so the whole reads as a lambda
-- whose first parameter is named `case`.  The evidence is the first `=>` outside
-- brackets on the logical line, with a scrutinee and a pattern at the least before
-- it; the result is that arrow.  `areArmsBelow` holds it to an arrow on a later line
-- than `case`, which no parameter list of a lambda is written across.
caseArmArrow : Array Token -> Int -> Option Int
caseArmArrow toks from = go from 0
  where
    go i depth
      | i >= arrayLength toks = None
      | depth == 0 && peekTok toks i == TFatArrow =
        if i - from >= 2 then Some i else None
      | depth == 0 && endsCaseLine (peekTok toks i) = None
      | isBracketOpenTok (peekTok toks i) = go (i + 1) (depth + 1)
      | isBracketCloseTok (peekTok toks i) =
        if depth == 0 then None else go (i + 1) (depth - 1)
      | otherwise = go (i + 1) depth

-- A token that ends the logical line a `case` is on, or makes it a binding.
endsCaseLine : Token -> Bool
endsCaseLine t = isLineEndTok t || isEqualTok t

areArmsBelow : LexedText -> Int -> Bool
areArmsBelow text at = match caseArmArrow text.toks (at + 1)
  Some arrow => lineOf at /= lineOf arrow
  None => False
  where
    index = text.index ()
    lineOf i =
      map fst (offsetToSourcePosition index (arrayGetUnsafe i text.offs))

-- ── operators ──────────────────────────────────────────────────────────────

-- `!!`, Haskell's list index, at `i`.  A `!` in argument position takes one atom
-- (`derefArg` in the parser), so `xs !! i` is not `xs` applied to a deref; a `!!` that
-- begins an operand, as in `a + !!r`, is a deref of a deref and no hit.
isIndexOperator : Array Token -> Array Int -> Int -> Bool
isIndexOperator toks offs i =
  i > 0
    && endsAtomTok (peekTok toks (i - 1))
    && peekTok toks (i + 1) == TBang
    && isGlued offs i 1

-- `>>=`, Haskell's bind, at `i`: `>>` wants an operand where `=` is.
isBindOperator : Array Token -> Array Int -> Int -> Bool
isBindOperator toks offs i =
  isEqualTok (peekTok toks (i + 1)) && isGlued offs i 2

-- A token an atom can end with, so that what follows is in argument position.
endsAtomTok : Token -> Bool
endsAtomTok (TIdent _) = True
endsAtomTok (TUpper _) = True
endsAtomTok (TInt _ _) = True
endsAtomTok (TWideInt _ _ _) = True
endsAtomTok (TFloat _) = True
endsAtomTok (TString _) = True
endsAtomTok (TChar _) = True
endsAtomTok (TByte _) = True
endsAtomTok (TBool _) = True
endsAtomTok (TInterpEnd _) = True
endsAtomTok TRParen = True
endsAtomTok TRBracket = True
endsAtomTok TRBrace = True
endsAtomTok _ = False

-- ── headers of other languages ─────────────────────────────────────────────

-- The `{` of `if cond { ... }`, for the `if` before `from`.  A `then` outside
-- brackets exempts a record in the condition, and an `=` before the brace makes it
-- an equation's body.  A `=>` may end a match guard or a lambda, so past one nothing
-- says that this `if` needs a `then`.
braceBlock : Array Token -> Int -> Option Int
braceBlock toks from = go from 0 None
  where
    go i depth brace
      | depth == 0 = match peekTok toks i
        TThen => None
        TFatArrow => None
        TElse => brace
        TEqual if isNone brace => None
        TNewline => brace
        TEof => brace
        TLBrace => go (i + 1) 1 (if isNone brace then Some i else brace)
        t => go (i + 1) (depth + bracketStep t) brace
      | i >= arrayLength toks = None
      | otherwise = go (i + 1) (depth + bracketStep (peekTok toks i)) brace

-- What a token adds to the count of open brackets.
bracketStep : Token -> Int
bracketStep t
  | isBracketOpenTok t = 1
  | isBracketCloseTok t = 0 - 1
  | otherwise = 0

-- The words that begin a loop, a definition or a handler in C or Python, all of them
-- ordinary names here.
headerWord : Token -> Option String
headerWord (TIdent word)
  | elem word headerWords = Some word
headerWord _ = None

headerWords : List String
headerWords =
  ["for", "while", "def", "elif", "class", "try", "except", "finally"]

-- Whether the line from `from` ends in a `:` and has no `=`, both outside brackets.
-- A binding of a name such as `for` has an `=`, and a signature has its type after
-- the `:`.
isColonHeader : Array Token -> Int -> Bool
isColonHeader toks from = go from 0 False
  where
    go i depth afterColon
      | i >= arrayLength toks = afterColon
      | depth == 0 && isLineEndTok (peekTok toks i) = afterColon
      | depth == 0 && isEqualTok (peekTok toks i) = False
      | depth == 0 && isColonTok (peekTok toks i) = go (i + 1) depth True
      | otherwise = go (i + 1) (depth + bracketStep (peekTok toks i)) False

-- Whether pattern tokens and then `in` follow the `for` before `from`.  `for` is an
-- ordinary name, and no valid line has an `in` with neither `let` nor `=` before it.
isForInHeader : Array Token -> Int -> Bool
isForInHeader toks from = go from
  where
    go i
      | isInTok (peekTok toks i) = i > from
      | isForPatTok (peekTok toks i) = go (i + 1)
      | otherwise = False

isForPatTok : Token -> Bool
isForPatTok (TIdent _) = True
isForPatTok TUnderscore = True
isForPatTok TComma = True
isForPatTok TLParen = True
isForPatTok TRParen = True
isForPatTok _ = False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "Token" true) (mem "isLineEndTok" false) (mem "isBracketCloseTok" false) (mem "isBracketOpenTok" false) (mem "isColonTok" false) (mem "isConsTok" false) (mem "isDedentTok" false) (mem "isEofTok" false) (mem "isEqualTok" false) (mem "isExportTok" false) (mem "isImplTok" false) (mem "isInTok" false) (mem "isIndentTok" false) (mem "isLBraceTok" false) (mem "isLayoutTok" false) (mem "isLetTok" false) (mem "isOfTok" false) (mem "isPipeTok" false) (mem "isPublicTok" false) (mem "isRBraceTok" false) (mem "isStarTok" false) (mem "isTUpperTok" false) (mem "peekTok" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "ParseDiagnosticKind" true))))
(DUse false (UseGroup ("frontend" "parse_foreign") ((mem "foreignHead" false))))
(DUse false (UseGroup ("frontend" "parse_locate") ((mem "LexedText" true) (mem "locateTokenDiagnostic" false))))
(DUse false (UseGroup ("frontend" "parse_raw_string") ((mem "rawStringEndedEarly" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "sortOn" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "offsetToSourcePosition" false))))
(DData Private "Form" () ((variant "Unlexed" (ConPos)) (variant "BangEqual" (ConPos)) (variant "LetMut" (ConPos)) (variant "RecordHead" (ConPos)) (variant "BoundKeyword" (ConPos)) (variant "FunctionWord" (ConPos)) (variant "LetWithoutIn" (ConPos)) (variant "CaseOf" (ConPos)) (variant "CaseArms" (ConPos)) (variant "Backticks" (ConPos)) (variant "MatchWithArms" (ConPos)) (variant "OtherWith" (ConPos)) (variant "SlashStar" (ConPos)) (variant "StarStar" (ConPos)) (variant "HaskellOperator" (ConPos)) (variant "DoubleColon" (ConPos)) (variant "BracedIf" (ConPos)) (variant "ColonHeader" (ConPos)) (variant "ForInHeader" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Form")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Unlexed") (PCon "Unlexed")) () (EVar "True")) (arm (PTuple (PCon "BangEqual") (PCon "BangEqual")) () (EVar "True")) (arm (PTuple (PCon "LetMut") (PCon "LetMut")) () (EVar "True")) (arm (PTuple (PCon "RecordHead") (PCon "RecordHead")) () (EVar "True")) (arm (PTuple (PCon "BoundKeyword") (PCon "BoundKeyword")) () (EVar "True")) (arm (PTuple (PCon "FunctionWord") (PCon "FunctionWord")) () (EVar "True")) (arm (PTuple (PCon "LetWithoutIn") (PCon "LetWithoutIn")) () (EVar "True")) (arm (PTuple (PCon "CaseOf") (PCon "CaseOf")) () (EVar "True")) (arm (PTuple (PCon "CaseArms") (PCon "CaseArms")) () (EVar "True")) (arm (PTuple (PCon "Backticks") (PCon "Backticks")) () (EVar "True")) (arm (PTuple (PCon "MatchWithArms") (PCon "MatchWithArms")) () (EVar "True")) (arm (PTuple (PCon "OtherWith") (PCon "OtherWith")) () (EVar "True")) (arm (PTuple (PCon "SlashStar") (PCon "SlashStar")) () (EVar "True")) (arm (PTuple (PCon "StarStar") (PCon "StarStar")) () (EVar "True")) (arm (PTuple (PCon "HaskellOperator") (PCon "HaskellOperator")) () (EVar "True")) (arm (PTuple (PCon "DoubleColon") (PCon "DoubleColon")) () (EVar "True")) (arm (PTuple (PCon "BracedIf") (PCon "BracedIf")) () (EVar "True")) (arm (PTuple (PCon "ColonHeader") (PCon "ColonHeader")) () (EVar "True")) (arm (PTuple (PCon "ForInHeader") (PCon "ForInHeader")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Form")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Unlexed") (PCon "Unlexed")) () (EVar "Eq")) (arm (PTuple (PCon "Unlexed") (PCon "BangEqual")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "LetMut")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "RecordHead")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "BoundKeyword")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "FunctionWord")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "LetWithoutIn")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "CaseOf")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "CaseArms")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "Backticks")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "BangEqual") (PCon "BangEqual")) () (EVar "Eq")) (arm (PTuple (PCon "BangEqual") (PCon "LetMut")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "RecordHead")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "BoundKeyword")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "FunctionWord")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "LetWithoutIn")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "CaseOf")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "CaseArms")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "Backticks")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "LetMut") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "LetMut") (PCon "LetMut")) () (EVar "Eq")) (arm (PTuple (PCon "LetMut") (PCon "RecordHead")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "BoundKeyword")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "FunctionWord")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "LetWithoutIn")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "CaseOf")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "CaseArms")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "Backticks")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "RecordHead") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "RecordHead") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "RecordHead") (PCon "RecordHead")) () (EVar "Eq")) (arm (PTuple (PCon "RecordHead") (PCon "BoundKeyword")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "FunctionWord")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "LetWithoutIn")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "CaseOf")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "CaseArms")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "Backticks")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "BoundKeyword") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "BoundKeyword") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "BoundKeyword") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "BoundKeyword") (PCon "BoundKeyword")) () (EVar "Eq")) (arm (PTuple (PCon "BoundKeyword") (PCon "FunctionWord")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "LetWithoutIn")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "CaseOf")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "CaseArms")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "Backticks")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "FunctionWord") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "FunctionWord") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "FunctionWord") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "FunctionWord") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "FunctionWord") (PCon "FunctionWord")) () (EVar "Eq")) (arm (PTuple (PCon "FunctionWord") (PCon "LetWithoutIn")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "CaseOf")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "CaseArms")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "Backticks")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "LetWithoutIn")) () (EVar "Eq")) (arm (PTuple (PCon "LetWithoutIn") (PCon "CaseOf")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "CaseArms")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "Backticks")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "CaseOf") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "CaseOf") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "CaseOf") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "CaseOf") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "CaseOf") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "CaseOf") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "CaseOf") (PCon "CaseOf")) () (EVar "Eq")) (arm (PTuple (PCon "CaseOf") (PCon "CaseArms")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "Backticks")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "CaseArms") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "CaseArms") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "CaseArms") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "CaseArms") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "CaseArms") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "CaseArms") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "CaseArms") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "CaseArms") (PCon "CaseArms")) () (EVar "Eq")) (arm (PTuple (PCon "CaseArms") (PCon "Backticks")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "Backticks") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "Backticks") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "Backticks") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "Backticks") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "Backticks") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "Backticks") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "Backticks") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "Backticks") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "Backticks") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "Backticks") (PCon "Backticks")) () (EVar "Eq")) (arm (PTuple (PCon "Backticks") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "Backticks") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "Backticks") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "Backticks") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "Backticks") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "Backticks") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "Backticks") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "Backticks") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "Backticks") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "MatchWithArms") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "Backticks")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "MatchWithArms")) () (EVar "Eq")) (arm (PTuple (PCon "MatchWithArms") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "MatchWithArms") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "MatchWithArms") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "MatchWithArms") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "MatchWithArms") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "MatchWithArms") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "MatchWithArms") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "MatchWithArms") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "OtherWith") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "Backticks")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "MatchWithArms")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "OtherWith")) () (EVar "Eq")) (arm (PTuple (PCon "OtherWith") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "OtherWith") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "OtherWith") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "OtherWith") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "OtherWith") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "OtherWith") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "OtherWith") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "SlashStar") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "Backticks")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "MatchWithArms")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "OtherWith")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "SlashStar")) () (EVar "Eq")) (arm (PTuple (PCon "SlashStar") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "SlashStar") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "SlashStar") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "SlashStar") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "SlashStar") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "SlashStar") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "StarStar") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "Backticks")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "MatchWithArms")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "OtherWith")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "SlashStar")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "StarStar")) () (EVar "Eq")) (arm (PTuple (PCon "StarStar") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "StarStar") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "StarStar") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "StarStar") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "StarStar") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "HaskellOperator") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "Backticks")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "MatchWithArms")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "OtherWith")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "SlashStar")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "StarStar")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "HaskellOperator")) () (EVar "Eq")) (arm (PTuple (PCon "HaskellOperator") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "HaskellOperator") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "HaskellOperator") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "HaskellOperator") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "DoubleColon") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "Backticks")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "MatchWithArms")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "OtherWith")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "SlashStar")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "StarStar")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "HaskellOperator")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "DoubleColon")) () (EVar "Eq")) (arm (PTuple (PCon "DoubleColon") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "DoubleColon") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "DoubleColon") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "BracedIf") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "Backticks")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "MatchWithArms")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "OtherWith")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "SlashStar")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "StarStar")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "HaskellOperator")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "DoubleColon")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "BracedIf")) () (EVar "Eq")) (arm (PTuple (PCon "BracedIf") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "BracedIf") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "ColonHeader") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "Backticks")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "MatchWithArms")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "OtherWith")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "SlashStar")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "StarStar")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "HaskellOperator")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "DoubleColon")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "BracedIf")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "ColonHeader")) () (EVar "Eq")) (arm (PTuple (PCon "ColonHeader") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "ForInHeader") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "Backticks")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "MatchWithArms")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "OtherWith")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "SlashStar")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "StarStar")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "HaskellOperator")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "DoubleColon")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "BracedIf")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "ColonHeader")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "ForInHeader")) () (EVar "Eq"))))))
(DTypeAlias false "Hits" () (TyApp (TyCon "List") (TyTuple (TyCon "Form") (TyCon "Int"))))
(DTypeSig false "noteIf" (TyFun (TyCon "Form") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "Hits") (TyCon "Hits"))))))
(DFunDef false "noteIf" ((PVar "form") (PVar "isHere") (PVar "at") (PVar "hits")) (EIf (EBinOp "&&" (EVar "isHere") (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "found") PWild)) (EBinOp "==" (EVar "found") (EVar "form")))) (EVar "hits")))) (EBinOp "::" (ETuple (EVar "form") (EVar "at")) (EVar "hits")) (EIf (EVar "otherwise") (EVar "hits") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "note" (TyFun (TyCon "Form") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Hits") (TyCon "Hits")))))
(DFunDef false "note" (PWild (PCon "None") (PVar "hits")) (EVar "hits"))
(DFunDef false "note" ((PVar "form") (PCon "Some" (PVar "at")) (PVar "hits")) (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "form")) (EVar "True")) (EVar "at")) (EVar "hits")))
(DData Private "Place" () ((variant "DeclStart" (ConPos)) (variant "LineStart" (ConPos)) (variant "WithinLine" (ConPos)) (variant "AfterMatch" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Place")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DeclStart") (PCon "DeclStart")) () (EVar "True")) (arm (PTuple (PCon "LineStart") (PCon "LineStart")) () (EVar "True")) (arm (PTuple (PCon "WithinLine") (PCon "WithinLine")) () (EVar "True")) (arm (PTuple (PCon "AfterMatch") (PCon "AfterMatch")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "lineStartAt" (TyFun (TyCon "Int") (TyCon "Place")))
(DFunDef false "lineStartAt" ((PVar "depth")) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EVar "DeclStart") (EVar "LineStart")))
(DTypeSig false "scan" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "Hits"))))
(DFunDef false "scan" ((PVar "toks") (PVar "offs")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "toks")))) (lgb "go" (clause ((PVar "i") (PVar "depth") (PVar "place") (PVar "hits")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "hits") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EApp (EVar "scanToken") (EVar "toks")) (EVar "offs")) (EVar "i")) (EVar "place")) (EApp (EApp (EApp (EApp (EVar "scanLine") (EVar "toks")) (EVar "i")) (EVar "place")) (EVar "hits")))) (DoExpr (EMatch (EVar "t") (arm (PCon "TIndent") () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "LineStart")) (EVar "next"))) (arm (PCon "TDedent") () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EApp (EVar "lineStartAt") (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (EVar "next"))) (arm (PCon "TNewline") () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "lineStartAt") (EVar "depth"))) (EVar "next"))) (arm (PCon "TMatch") () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "AfterMatch")) (EVar "next"))) (arm (PCon "TWith") () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "WithinLine")) (EVar "next"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EIf (EBinOp "==" (EVar "place") (EVar "AfterMatch")) (EVar "AfterMatch") (EVar "WithinLine"))) (EVar "next")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0))) (EVar "DeclStart")) (EListLit))))
(DTypeSig false "scanLine" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Place") (TyFun (TyCon "Hits") (TyCon "Hits"))))))
(DFunDef false "scanLine" ((PVar "toks") (PVar "i") (PCon "DeclStart") (PVar "hits")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "scanHeader") (EVar "toks")) (EVar "i")) (EVar "hits")) (EApp (EApp (EVar "note") (EVar "RecordHead")) (EApp (EApp (EVar "recordHead") (EVar "toks")) (EVar "i")))) (EApp (EApp (EApp (EVar "noteIf") (EVar "BoundKeyword")) (EApp (EApp (EVar "bindsKeyword") (EVar "toks")) (EVar "i"))) (EVar "i"))))
(DFunDef false "scanLine" ((PVar "toks") (PVar "i") (PCon "LineStart") (PVar "hits")) (EApp (EApp (EApp (EVar "scanHeader") (EVar "toks")) (EVar "i")) (EVar "hits")))
(DFunDef false "scanLine" (PWild PWild PWild (PVar "hits")) (EVar "hits"))
(DTypeSig false "scanHeader" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Hits") (TyCon "Hits")))))
(DFunDef false "scanHeader" ((PVar "toks") (PVar "i") (PVar "hits")) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EVar "hits") (EApp (EApp (EApp (EVar "noteIf") (EVar "ForInHeader")) (EBinOp "&&" (EBinOp "==" (EVar "t") (EApp (EVar "TIdent") (ELit (LString "for")))) (EApp (EApp (EVar "isForInHeader") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EVar "i"))) (EApp (EApp (EApp (EVar "noteIf") (EVar "ColonHeader")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "headerWord") (EVar "t"))) (EApp (EApp (EVar "isColonHeader") (EVar "toks")) (EVar "i")))) (EVar "i"))))))
(DTypeSig false "scanToken" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Place") (TyFun (TyCon "Hits") (TyCon "Hits")))))))
(DFunDef false "scanToken" ((PVar "toks") (PVar "offs") (PVar "i") (PVar "place") (PVar "hits")) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TLexError" PWild) () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "Unlexed")) (EVar "True")) (EVar "i")) (EVar "hits"))) (arm (PCon "TBangEq") () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "BangEqual")) (EVar "True")) (EVar "i")) (EVar "hits"))) (arm (PCon "TMut") () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "LetMut")) (EVar "True")) (EVar "i")) (EVar "hits"))) (arm (PCon "TFunction") () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "FunctionWord")) (EVar "True")) (EVar "i")) (EVar "hits"))) (arm (PCon "TBacktickIdent" PWild) () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "Backticks")) (EVar "True")) (EVar "i")) (EVar "hits"))) (arm (PCon "TSlash") () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "SlashStar")) (EApp (EVar "isStarTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EVar "i")) (EVar "hits"))) (arm (PCon "TStar") () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "StarStar")) (EBinOp "&&" (EApp (EVar "isStarTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "isGlued") (EVar "offs")) (EVar "i")) (ELit (LInt 1))))) (EVar "i")) (EVar "hits"))) (arm (PCon "TBang") () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "HaskellOperator")) (EApp (EApp (EApp (EVar "isIndexOperator") (EVar "toks")) (EVar "offs")) (EVar "i"))) (EVar "i")) (EVar "hits"))) (arm (PCon "TRCompose") () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "HaskellOperator")) (EApp (EApp (EApp (EVar "isBindOperator") (EVar "toks")) (EVar "offs")) (EVar "i"))) (EVar "i")) (EVar "hits"))) (arm (PCon "TWith") () (EApp (EApp (EApp (EApp (EVar "noteIf") (EIf (EBinOp "==" (EVar "place") (EVar "AfterMatch")) (EVar "MatchWithArms") (EVar "OtherWith"))) (EVar "True")) (EVar "i")) (EVar "hits"))) (arm (PCon "TIf") () (EApp (EApp (EApp (EVar "note") (EVar "BracedIf")) (EApp (EApp (EVar "braceBlock") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "hits"))) (arm (PCon "TThen") () (EApp (EApp (EApp (EVar "scanBranch") (EVar "toks")) (EVar "i")) (EVar "hits"))) (arm (PCon "TElse") () (EApp (EApp (EApp (EVar "scanBranch") (EVar "toks")) (EVar "i")) (EVar "hits"))) (arm (PCon "TIdent" (PVar "word")) () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "DoubleColon")) (EBinOp "&&" (EBinOp "==" (EVar "place") (EVar "DeclStart")) (EApp (EVar "isConsTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "==" (EVar "word") (ELit (LString "case"))) (EApp (EApp (EApp (EVar "scanCase") (EVar "toks")) (EVar "i")) (EVar "hits")) (EVar "hits")))) (arm PWild () (EVar "hits"))))
(DTypeSig false "scanBranch" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Hits") (TyCon "Hits")))))
(DFunDef false "scanBranch" ((PVar "toks") (PVar "i")) (EApp (EApp (EApp (EVar "noteIf") (EVar "LetWithoutIn")) (EBinOp "&&" (EApp (EVar "isLetTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "not") (EApp (EApp (EVar "letHasIn") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 2))))))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))
(DTypeSig false "scanCase" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Hits") (TyCon "Hits")))))
(DFunDef false "scanCase" ((PVar "toks") (PVar "i") (PVar "hits")) (EIf (EApp (EApp (EVar "caseHasOf") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "CaseOf")) (EVar "True")) (EVar "i")) (EVar "hits")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "CaseArms")) (EApp (EVar "isSome") (EApp (EApp (EVar "caseArmArrow") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EVar "i")) (EVar "hits")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isGlued" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "isGlued" ((PVar "offs") (PVar "i") (PVar "width")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "offs")) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "offs")) (EVar "width"))))
(DTypeSig true "prescanDiagnostic" (TyFun (TyCon "LexedText") (TyApp (TyCon "Option") (TyCon "ParseDiagnostic"))))
(DFunDef false "prescanDiagnostic" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "findMap") (EApp (EVar "refusal") (EVar "text"))) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EApp (EVar "scan") (EFieldAccess (EVar "text") "toks")) (EFieldAccess (EVar "text") "offs"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "at") (PVar "kind")) () (ELet false (PVar "found") (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "text")) (EVar "kind")) (EVar "at")) (EApp (EVar "Some") (EApp (EApp (EVar "optionOr") (EVar "found")) (EApp (EVar "rawStringEndedEarly") (EVar "text"))))))))))
(DTypeSig false "refusal" (TyFun (TyCon "LexedText") (TyFun (TyTuple (TyCon "Form") (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "refusal" ((PVar "text") (PTuple (PVar "form") (PVar "i"))) (ELetGroup ((lgb "t" (clause () (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "text") "toks")) (EVar "i"))))) (EMatch (EVar "form") (arm (PCon "Unlexed") () (EApp (EApp (EVar "unlexedRefusal") (EFieldAccess (EVar "text") "toks")) (EVar "i"))) (arm (PCon "BangEqual") () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "BadNeq")))) (arm (PCon "LetMut") () (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EVar "GenericParse") (EVar "letMutRemovedMsg"))))) (arm (PCon "RecordHead") () (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EVar "GenericParse") (EVar "recordRemovedMsg"))))) (arm (PCon "BoundKeyword") () (EApp (EApp (EVar "map") (ELam ((PVar "word")) (ETuple (EVar "i") (EApp (EVar "ReservedKeyword") (EVar "word"))))) (EApp (EVar "contextualKeyword") (EVar "t")))) (arm (PCon "FunctionWord") () (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EVar "GenericParse") (EApp (EApp (EVar "functionMsg") (EFieldAccess (EVar "text") "toks")) (EVar "i")))))) (arm (PCon "LetWithoutIn") ((GBool (EApp (EApp (EVar "inUnclosedBracket") (EFieldAccess (EVar "text") "toks")) (EVar "i")))) (EVar "None")) (arm (PCon "LetWithoutIn") () (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EVar "GenericParse") (EVar "inlineLetMissingInMsg"))))) (arm (PCon "CaseOf") () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "HsCase")))) (arm (PCon "CaseArms") ((GBool (EApp (EApp (EVar "areArmsBelow") (EVar "text")) (EVar "i")))) (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EVar "GenericParse") (EVar "caseArmsMsg"))))) (arm (PCon "CaseArms") () (EVar "None")) (arm (PCon "Backticks") () (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EVar "GenericParse") (EVar "backtickInfixMsg"))))) (arm (PCon "MatchWithArms") ((GBool (EBinOp "==" (EApp (EApp (EVar "tokenBefore") (EFieldAccess (EVar "text") "toks")) (EVar "i")) (EVar "TMatch")))) (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EVar "ReservedKeyword") (ELit (LString "with")))))) (arm (PCon "MatchWithArms") () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "MatchWith")))) (arm (PCon "OtherWith") () (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EApp (EVar "withKind") (EFieldAccess (EVar "text") "toks")) (EVar "i"))))) (arm (PCon "SlashStar") () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "BlockComment")))) (arm (PCon "StarStar") () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "NoPow")))) (arm (PCon "HaskellOperator") ((GBool (EBinOp "==" (EVar "t") (EVar "TRCompose")))) (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EApp (EVar "HsOperator") (ELit (LString ">>="))) (ELit (LString "andThen m f")))))) (arm (PCon "HaskellOperator") () (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EApp (EVar "HsOperator") (ELit (LString "!!"))) (ELit (LString "xs[i]")))))) (arm (PCon "DoubleColon") () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "HsSignature")))) (arm (PCon "BracedIf") () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "BraceBlock")))) (arm (PCon "ColonHeader") () (EApp (EApp (EVar "map") (ELam ((PVar "word")) (ETuple (EVar "i") (EApp (EVar "ForeignKeyword") (EVar "word"))))) (EApp (EVar "headerWord") (EVar "t")))) (arm (PCon "ForInHeader") () (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EVar "ForeignKeyword") (ELit (LString "for")))))))))
(DTypeSig false "unlexedRefusal" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "unlexedRefusal" ((PVar "toks") (PVar "i")) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TLexError" (PCon "UnexpectedCharacter" (PLit (LString ";")))) () (EApp (EVar "Some") (EApp (EApp (EVar "optionOr") (ETuple (EVar "i") (EVar "Semicolon"))) (EApp (EApp (EVar "foreignHead") (EVar "toks")) (EVar "i"))))) (arm (PCon "TLexError" (PVar "problem")) () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "problem")))) (arm PWild () (EVar "None"))))
(DTypeSig true "letMutRemovedMsg" (TyCon "String"))
(DFunDef false "letMutRemovedMsg" () (ELit (LString "`let mut` has been removed; bindings are immutable, so use a `Ref` cell: `let x = Ref 0`, then `x := v` and `!x`")))
(DTypeSig false "recordRemovedMsg" (TyCon "String"))
(DFunDef false "recordRemovedMsg" () (ELit (LString "`record` is not a keyword; declare a record as `data X = { field : T }`")))
(DTypeSig false "functionMsg" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "functionMsg" ((PVar "toks") (PVar "i")) (EMatch (ETuple (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (arm (PTuple (PCon "TIdent" PWild) (PCon "TLParen")) () (ELit (LString "Medaka has no `function`; write `f x = ...`"))) (arm PWild () (ELit (LString "`function` is not a keyword; write `x => match x` with the arms indented below it")))))
(DTypeSig false "inlineLetMissingInMsg" (TyCon "String"))
(DFunDef false "inlineLetMissingInMsg" () (ELit (LString "inline `let` requires `in`, as in `else let x = e in body`; for a multi-line body put `else` on its own line and indent the block")))
(DTypeSig false "caseArmsMsg" (TyCon "String"))
(DFunDef false "caseArmsMsg" () (ELit (LString "Medaka has no `case`; write `match e` with indented `pattern => body` arms")))
(DTypeSig false "backtickInfixMsg" (TyCon "String"))
(DFunDef false "backtickInfixMsg" () (ELit (LString "Medaka has no infix backticks; write `f x y`")))
(DTypeSig false "letRecWithRemovedMsg" (TyCon "String"))
(DFunDef false "letRecWithRemovedMsg" () (ELit (LString "`let rec ... with` has been removed; define each binding as its own `let rec`")))
(DTypeSig false "recordCopyMsg" (TyCon "String"))
(DFunDef false "recordCopyMsg" () (ELit (LString "a copy of the record `r` with a field changed is written `{ r | field = value }`, with `|`")))
(DTypeSig false "withKind" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "ParseDiagnosticKind"))))
(DFunDef false "withKind" ((PVar "toks") (PVar "i")) (ELetGroup ((lgb "copiesRecord" (clause () (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "elem") (EApp (EApp (EVar "tokenBefore") (EVar "toks")) (EVar "i"))) (EListLit (EVar "TLBrace") (EVar "TComma") (EVar "TEqual") (EVar "TPipe")))) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (arm (PCon "TIdent" PWild) () (EVar "True")) (arm PWild () (EVar "False")))))) (lgb "inBraces" (clause ((PVar "j") (PVar "depth")) (EIf (EBinOp "||" (EBinOp "<" (EVar "j") (ELit (LInt 0))) (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j")))) (EVar "False") (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j"))) (EApp (EApp (EVar "inBraces") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EApp (EVar "isLBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "True") (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j"))) (EApp (EApp (EVar "inBraces") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "inBraces") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))) (EIf (EBinOp "&&" (EVar "copiesRecord") (EApp (EApp (EVar "inBraces") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0)))) (EApp (EApp (EVar "ForeignForm") (EVar "recordCopyMsg")) (EApp (EVar "Some") (ETuple (ELit (LString "with")) (ELit (LString "|"))))) (EIf (EBinOp "&&" (EApp (EApp (EVar "startsBinding") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "followsRecBinding") (EVar "toks")) (EVar "i"))) (EApp (EVar "GenericParse") (EVar "letRecWithRemovedMsg")) (EIf (EVar "otherwise") (EApp (EVar "ReservedKeyword") (ELit (LString "with"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "tokenBefore" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Token"))))
(DFunDef false "tokenBefore" ((PVar "toks") (PVar "i")) (EIf (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "TEof")))
(DTypeSig false "startsBinding" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "startsBinding" ((PVar "toks") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isEqualTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "True") (EIf (EBinOp "||" (EApp (EVar "isLineEndTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "isInTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "False") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (EApp (EVar "bracketStep") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "from")) (arm (PCon "TIdent" PWild) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "from") (ELit (LInt 1)))) (ELit (LInt 0)))) (arm PWild () (EVar "False")))))
(DTypeSig false "followsRecBinding" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "followsRecBinding" ((PVar "toks") (PVar "at")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth") (PVar "sawEq")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 1))) (EBinOp "<" (EVar "depth") (ELit (LInt 0)))) (EVar "False") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TRec") ((GBool (EBinOp "==" (EVar "depth") (ELit (LInt 0))))) (EBinOp "&&" (EVar "sawEq") (EApp (EVar "isLetTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))))) (arm (PCon "TNewline") ((GBool (EBinOp "==" (EVar "depth") (ELit (LInt 0))))) (EVar "False")) (arm (PCon "TEqual") ((GBool (EBinOp "==" (EVar "depth") (ELit (LInt 0))))) (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "True"))) (arm (PCon "TDedent") () (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "sawEq"))) (arm (PCon "TIndent") () (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "sawEq"))) (arm (PVar "t") () (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (EApp (EVar "bracketStep") (EVar "t")))) (EVar "sawEq")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (EIf (EBinOp "==" (EApp (EApp (EVar "tokenBefore") (EVar "toks")) (EVar "at")) (EVar "TNewline")) (EBinOp "-" (EVar "at") (ELit (LInt 2))) (EBinOp "-" (EVar "at") (ELit (LInt 1))))) (ELit (LInt 0))) (EVar "False"))))
(DTypeSig false "recordHead" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "recordHead" ((PVar "toks") (PVar "i")) (EIf (EBinOp "||" (EApp (EVar "isExportTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "isPublicTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EApp (EVar "recordHead") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EApp (EVar "TIdent") (ELit (LString "record")))) (EApp (EVar "isTUpperTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (ELit (LInt 0))) (EVar "False"))) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "lineIsRecordBody" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "lineIsRecordBody" ((PVar "toks") (PVar "i") (PVar "depth") (PVar "sawField")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "sawField") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isLineEndTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "sawField") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isEqualTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EMatch (EApp (EApp (EVar "braceAfterEq") (EVar "toks")) (EVar "i")) (arm (PCon "Some" (PVar "brace")) () (EApp (EVar "not") (EApp (EApp (EVar "braceHasBar") (EVar "toks")) (EBinOp "+" (EVar "brace") (ELit (LInt 1)))))) (arm (PCon "None") () (EVar "False"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isColonTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "True")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isLBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 1))) (EApp (EVar "not") (EApp (EApp (EVar "braceHasBar") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "sawField")) (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "sawField")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "sawField")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))
(DTypeSig false "braceAfterEq" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "braceAfterEq" ((PVar "toks") (PVar "i")) (EIf (EApp (EVar "isLBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "Some") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EApp (EVar "isLineEndTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "isLBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))))) (EApp (EVar "Some") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "braceHasBar" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "braceHasBar" ((PVar "toks") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "True") (EIf (EBinOp "&&" (EApp (EVar "isPipeTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "True") (EIf (EBinOp "&&" (EApp (EVar "isRBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "False") (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))) (EApp (EApp (EVar "go") (EVar "from")) (ELit (LInt 0)))))
(DTypeSig false "contextualKeyword" (TyFun (TyCon "Token") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "contextualKeyword" ((PCon "TLet")) (EApp (EVar "Some") (ELit (LString "let"))))
(DFunDef false "contextualKeyword" ((PCon "TRec")) (EApp (EVar "Some") (ELit (LString "rec"))))
(DFunDef false "contextualKeyword" ((PCon "TIf")) (EApp (EVar "Some") (ELit (LString "if"))))
(DFunDef false "contextualKeyword" ((PCon "TThen")) (EApp (EVar "Some") (ELit (LString "then"))))
(DFunDef false "contextualKeyword" ((PCon "TElse")) (EApp (EVar "Some") (ELit (LString "else"))))
(DFunDef false "contextualKeyword" (PWild) (EVar "None"))
(DTypeSig false "bindsKeyword" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "bindsKeyword" ((PVar "toks") (PVar "i")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "contextualKeyword") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EVar "isBinderTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig false "isBinderTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isBinderTok" ((PCon "TEqual")) (EVar "True"))
(DFunDef false "isBinderTok" ((PCon "TColon")) (EVar "True"))
(DFunDef false "isBinderTok" (PWild) (EVar "False"))
(DTypeSig false "letHasIn" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "letHasIn" ((PVar "toks") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth")) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TIn") ((GBool (EBinOp "==" (EVar "depth") (ELit (LInt 0))))) (EVar "True")) (arm (PCon "TIndent") () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1))))) (arm (PCon "TDedent") () (EBinOp "&&" (EBinOp ">" (EVar "depth") (ELit (LInt 0))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))))) (arm (PCon "TEof") () (EVar "False")) (arm PWild () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth"))))))) (EApp (EApp (EVar "go") (EVar "from")) (ELit (LInt 0)))))
(DTypeSig false "inUnclosedBracket" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "inUnclosedBracket" ((PVar "toks") (PVar "at")) (ELetGroup ((lgb "opens" (clause ((PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EVar "at")) (EVar "depth") (EIf (EVar "otherwise") (EApp (EApp (EVar "opens") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "max") (ELit (LInt 0))) (EBinOp "+" (EVar "depth") (EApp (EVar "bracketStep") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "closes" (clause ((PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (ELit (LInt 0)) (EIf (EBinOp "&&" (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "closes") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "closes") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (EApp (EVar "bracketStep") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EBinOp "<" (EApp (EApp (EVar "closes") (EVar "at")) (ELit (LInt 0))) (EApp (EApp (EVar "opens") (ELit (LInt 0))) (ELit (LInt 0))))))
(DTypeSig false "caseHasOf" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "caseHasOf" ((PVar "toks") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth")) (EIf (EApp (EVar "isOfTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EVar "True") (EIf (EBinOp "||" (EApp (EVar "isImplTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "False") (EIf (EApp (EVar "isIndentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "isDedentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "&&" (EBinOp ">" (EVar "depth") (ELit (LInt 0))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))) (EApp (EApp (EVar "go") (EVar "from")) (ELit (LInt 0)))))
(DTypeSig false "caseArmArrow" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "caseArmArrow" ((PVar "toks") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "None") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EVar "TFatArrow"))) (EIf (EBinOp ">=" (EBinOp "-" (EVar "i") (EVar "from")) (ELit (LInt 2))) (EApp (EVar "Some") (EVar "i")) (EVar "None")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "endsCaseLine") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "None") (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))) (EApp (EApp (EVar "go") (EVar "from")) (ELit (LInt 0)))))
(DTypeSig false "endsCaseLine" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "endsCaseLine" ((PVar "t")) (EBinOp "||" (EApp (EVar "isLineEndTok") (EVar "t")) (EApp (EVar "isEqualTok") (EVar "t"))))
(DTypeSig false "areArmsBelow" (TyFun (TyCon "LexedText") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "areArmsBelow" ((PVar "text") (PVar "at")) (ELetGroup ((lgb "index" (clause () (EApp (EFieldAccess (EVar "text") "index") (ELit LUnit)))) (lgb "lineOf" (clause ((PVar "i")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "offsetToSourcePosition") (EVar "index")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "text") "offs"))))))) (EMatch (EApp (EApp (EVar "caseArmArrow") (EFieldAccess (EVar "text") "toks")) (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (arm (PCon "Some" (PVar "arrow")) () (EBinOp "/=" (EApp (EVar "lineOf") (EVar "at")) (EApp (EVar "lineOf") (EVar "arrow")))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig false "isIndexOperator" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "isIndexOperator" ((PVar "toks") (PVar "offs") (PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EApp (EVar "endsAtomTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "TBang"))) (EApp (EApp (EApp (EVar "isGlued") (EVar "offs")) (EVar "i")) (ELit (LInt 1)))))
(DTypeSig false "isBindOperator" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "isBindOperator" ((PVar "toks") (PVar "offs") (PVar "i")) (EBinOp "&&" (EApp (EVar "isEqualTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "isGlued") (EVar "offs")) (EVar "i")) (ELit (LInt 2)))))
(DTypeSig false "endsAtomTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "endsAtomTok" ((PCon "TIdent" PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TUpper" PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TInt" PWild PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TWideInt" PWild PWild PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TFloat" PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TString" PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TChar" PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TByte" PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TBool" PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TInterpEnd" PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TRParen")) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TRBracket")) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TRBrace")) (EVar "True"))
(DFunDef false "endsAtomTok" (PWild) (EVar "False"))
(DTypeSig false "braceBlock" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "braceBlock" ((PVar "toks") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth") (PVar "brace")) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TThen") () (EVar "None")) (arm (PCon "TFatArrow") () (EVar "None")) (arm (PCon "TElse") () (EVar "brace")) (arm (PCon "TEqual") ((GBool (EApp (EVar "isNone") (EVar "brace")))) (EVar "None")) (arm (PCon "TNewline") () (EVar "brace")) (arm (PCon "TEof") () (EVar "brace")) (arm (PCon "TLBrace") () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 1))) (EIf (EApp (EVar "isNone") (EVar "brace")) (EApp (EVar "Some") (EVar "i")) (EVar "brace")))) (arm (PVar "t") () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (EApp (EVar "bracketStep") (EVar "t")))) (EVar "brace")))) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (EApp (EVar "bracketStep") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))))) (EVar "brace")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EApp (EVar "go") (EVar "from")) (ELit (LInt 0))) (EVar "None"))))
(DTypeSig false "bracketStep" (TyFun (TyCon "Token") (TyCon "Int")))
(DFunDef false "bracketStep" ((PVar "t")) (EIf (EApp (EVar "isBracketOpenTok") (EVar "t")) (ELit (LInt 1)) (EIf (EApp (EVar "isBracketCloseTok") (EVar "t")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EIf (EVar "otherwise") (ELit (LInt 0)) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "headerWord" (TyFun (TyCon "Token") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "headerWord" ((PCon "TIdent" (PVar "word"))) (EIf (EApp (EApp (EVar "elem") (EVar "word")) (EVar "headerWords")) (EApp (EVar "Some") (EVar "word")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "headerWord" (PWild) (EVar "None"))
(DTypeSig false "headerWords" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "headerWords" () (EListLit (ELit (LString "for")) (ELit (LString "while")) (ELit (LString "def")) (ELit (LString "elif")) (ELit (LString "class")) (ELit (LString "try")) (ELit (LString "except")) (ELit (LString "finally"))))
(DTypeSig false "isColonHeader" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isColonHeader" ((PVar "toks") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth") (PVar "afterColon")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "afterColon") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isLineEndTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "afterColon") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isEqualTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isColonTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "True")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (EApp (EVar "bracketStep") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))))) (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))) (EApp (EApp (EApp (EVar "go") (EVar "from")) (ELit (LInt 0))) (EVar "False"))))
(DTypeSig false "isForInHeader" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isForInHeader" ((PVar "toks") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EApp (EVar "isInTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp ">" (EVar "i") (EVar "from")) (EIf (EApp (EVar "isForPatTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "from"))))
(DTypeSig false "isForPatTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isForPatTok" ((PCon "TIdent" PWild)) (EVar "True"))
(DFunDef false "isForPatTok" ((PCon "TUnderscore")) (EVar "True"))
(DFunDef false "isForPatTok" ((PCon "TComma")) (EVar "True"))
(DFunDef false "isForPatTok" ((PCon "TLParen")) (EVar "True"))
(DFunDef false "isForPatTok" ((PCon "TRParen")) (EVar "True"))
(DFunDef false "isForPatTok" (PWild) (EVar "False"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "Token" true) (mem "isLineEndTok" false) (mem "isBracketCloseTok" false) (mem "isBracketOpenTok" false) (mem "isColonTok" false) (mem "isConsTok" false) (mem "isDedentTok" false) (mem "isEofTok" false) (mem "isEqualTok" false) (mem "isExportTok" false) (mem "isImplTok" false) (mem "isInTok" false) (mem "isIndentTok" false) (mem "isLBraceTok" false) (mem "isLayoutTok" false) (mem "isLetTok" false) (mem "isOfTok" false) (mem "isPipeTok" false) (mem "isPublicTok" false) (mem "isRBraceTok" false) (mem "isStarTok" false) (mem "isTUpperTok" false) (mem "peekTok" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "ParseDiagnosticKind" true))))
(DUse false (UseGroup ("frontend" "parse_foreign") ((mem "foreignHead" false))))
(DUse false (UseGroup ("frontend" "parse_locate") ((mem "LexedText" true) (mem "locateTokenDiagnostic" false))))
(DUse false (UseGroup ("frontend" "parse_raw_string") ((mem "rawStringEndedEarly" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "sortOn" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "offsetToSourcePosition" false))))
(DData Private "Form" () ((variant "Unlexed" (ConPos)) (variant "BangEqual" (ConPos)) (variant "LetMut" (ConPos)) (variant "RecordHead" (ConPos)) (variant "BoundKeyword" (ConPos)) (variant "FunctionWord" (ConPos)) (variant "LetWithoutIn" (ConPos)) (variant "CaseOf" (ConPos)) (variant "CaseArms" (ConPos)) (variant "Backticks" (ConPos)) (variant "MatchWithArms" (ConPos)) (variant "OtherWith" (ConPos)) (variant "SlashStar" (ConPos)) (variant "StarStar" (ConPos)) (variant "HaskellOperator" (ConPos)) (variant "DoubleColon" (ConPos)) (variant "BracedIf" (ConPos)) (variant "ColonHeader" (ConPos)) (variant "ForInHeader" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Form")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Unlexed") (PCon "Unlexed")) () (EVar "True")) (arm (PTuple (PCon "BangEqual") (PCon "BangEqual")) () (EVar "True")) (arm (PTuple (PCon "LetMut") (PCon "LetMut")) () (EVar "True")) (arm (PTuple (PCon "RecordHead") (PCon "RecordHead")) () (EVar "True")) (arm (PTuple (PCon "BoundKeyword") (PCon "BoundKeyword")) () (EVar "True")) (arm (PTuple (PCon "FunctionWord") (PCon "FunctionWord")) () (EVar "True")) (arm (PTuple (PCon "LetWithoutIn") (PCon "LetWithoutIn")) () (EVar "True")) (arm (PTuple (PCon "CaseOf") (PCon "CaseOf")) () (EVar "True")) (arm (PTuple (PCon "CaseArms") (PCon "CaseArms")) () (EVar "True")) (arm (PTuple (PCon "Backticks") (PCon "Backticks")) () (EVar "True")) (arm (PTuple (PCon "MatchWithArms") (PCon "MatchWithArms")) () (EVar "True")) (arm (PTuple (PCon "OtherWith") (PCon "OtherWith")) () (EVar "True")) (arm (PTuple (PCon "SlashStar") (PCon "SlashStar")) () (EVar "True")) (arm (PTuple (PCon "StarStar") (PCon "StarStar")) () (EVar "True")) (arm (PTuple (PCon "HaskellOperator") (PCon "HaskellOperator")) () (EVar "True")) (arm (PTuple (PCon "DoubleColon") (PCon "DoubleColon")) () (EVar "True")) (arm (PTuple (PCon "BracedIf") (PCon "BracedIf")) () (EVar "True")) (arm (PTuple (PCon "ColonHeader") (PCon "ColonHeader")) () (EVar "True")) (arm (PTuple (PCon "ForInHeader") (PCon "ForInHeader")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Form")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Unlexed") (PCon "Unlexed")) () (EVar "Eq")) (arm (PTuple (PCon "Unlexed") (PCon "BangEqual")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "LetMut")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "RecordHead")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "BoundKeyword")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "FunctionWord")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "LetWithoutIn")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "CaseOf")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "CaseArms")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "Backticks")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "Unlexed") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "BangEqual") (PCon "BangEqual")) () (EVar "Eq")) (arm (PTuple (PCon "BangEqual") (PCon "LetMut")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "RecordHead")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "BoundKeyword")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "FunctionWord")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "LetWithoutIn")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "CaseOf")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "CaseArms")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "Backticks")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "BangEqual") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "LetMut") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "LetMut") (PCon "LetMut")) () (EVar "Eq")) (arm (PTuple (PCon "LetMut") (PCon "RecordHead")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "BoundKeyword")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "FunctionWord")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "LetWithoutIn")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "CaseOf")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "CaseArms")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "Backticks")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "LetMut") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "RecordHead") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "RecordHead") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "RecordHead") (PCon "RecordHead")) () (EVar "Eq")) (arm (PTuple (PCon "RecordHead") (PCon "BoundKeyword")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "FunctionWord")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "LetWithoutIn")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "CaseOf")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "CaseArms")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "Backticks")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "RecordHead") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "BoundKeyword") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "BoundKeyword") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "BoundKeyword") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "BoundKeyword") (PCon "BoundKeyword")) () (EVar "Eq")) (arm (PTuple (PCon "BoundKeyword") (PCon "FunctionWord")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "LetWithoutIn")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "CaseOf")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "CaseArms")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "Backticks")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "BoundKeyword") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "FunctionWord") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "FunctionWord") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "FunctionWord") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "FunctionWord") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "FunctionWord") (PCon "FunctionWord")) () (EVar "Eq")) (arm (PTuple (PCon "FunctionWord") (PCon "LetWithoutIn")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "CaseOf")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "CaseArms")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "Backticks")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "FunctionWord") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "LetWithoutIn")) () (EVar "Eq")) (arm (PTuple (PCon "LetWithoutIn") (PCon "CaseOf")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "CaseArms")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "Backticks")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "LetWithoutIn") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "CaseOf") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "CaseOf") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "CaseOf") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "CaseOf") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "CaseOf") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "CaseOf") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "CaseOf") (PCon "CaseOf")) () (EVar "Eq")) (arm (PTuple (PCon "CaseOf") (PCon "CaseArms")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "Backticks")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "CaseOf") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "CaseArms") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "CaseArms") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "CaseArms") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "CaseArms") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "CaseArms") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "CaseArms") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "CaseArms") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "CaseArms") (PCon "CaseArms")) () (EVar "Eq")) (arm (PTuple (PCon "CaseArms") (PCon "Backticks")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "CaseArms") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "Backticks") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "Backticks") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "Backticks") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "Backticks") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "Backticks") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "Backticks") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "Backticks") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "Backticks") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "Backticks") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "Backticks") (PCon "Backticks")) () (EVar "Eq")) (arm (PTuple (PCon "Backticks") (PCon "MatchWithArms")) () (EVar "Lt")) (arm (PTuple (PCon "Backticks") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "Backticks") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "Backticks") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "Backticks") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "Backticks") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "Backticks") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "Backticks") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "Backticks") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "MatchWithArms") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "Backticks")) () (EVar "Gt")) (arm (PTuple (PCon "MatchWithArms") (PCon "MatchWithArms")) () (EVar "Eq")) (arm (PTuple (PCon "MatchWithArms") (PCon "OtherWith")) () (EVar "Lt")) (arm (PTuple (PCon "MatchWithArms") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "MatchWithArms") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "MatchWithArms") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "MatchWithArms") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "MatchWithArms") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "MatchWithArms") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "MatchWithArms") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "OtherWith") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "Backticks")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "MatchWithArms")) () (EVar "Gt")) (arm (PTuple (PCon "OtherWith") (PCon "OtherWith")) () (EVar "Eq")) (arm (PTuple (PCon "OtherWith") (PCon "SlashStar")) () (EVar "Lt")) (arm (PTuple (PCon "OtherWith") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "OtherWith") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "OtherWith") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "OtherWith") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "OtherWith") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "OtherWith") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "SlashStar") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "Backticks")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "MatchWithArms")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "OtherWith")) () (EVar "Gt")) (arm (PTuple (PCon "SlashStar") (PCon "SlashStar")) () (EVar "Eq")) (arm (PTuple (PCon "SlashStar") (PCon "StarStar")) () (EVar "Lt")) (arm (PTuple (PCon "SlashStar") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "SlashStar") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "SlashStar") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "SlashStar") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "SlashStar") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "StarStar") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "Backticks")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "MatchWithArms")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "OtherWith")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "SlashStar")) () (EVar "Gt")) (arm (PTuple (PCon "StarStar") (PCon "StarStar")) () (EVar "Eq")) (arm (PTuple (PCon "StarStar") (PCon "HaskellOperator")) () (EVar "Lt")) (arm (PTuple (PCon "StarStar") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "StarStar") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "StarStar") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "StarStar") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "HaskellOperator") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "Backticks")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "MatchWithArms")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "OtherWith")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "SlashStar")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "StarStar")) () (EVar "Gt")) (arm (PTuple (PCon "HaskellOperator") (PCon "HaskellOperator")) () (EVar "Eq")) (arm (PTuple (PCon "HaskellOperator") (PCon "DoubleColon")) () (EVar "Lt")) (arm (PTuple (PCon "HaskellOperator") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "HaskellOperator") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "HaskellOperator") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "DoubleColon") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "Backticks")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "MatchWithArms")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "OtherWith")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "SlashStar")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "StarStar")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "HaskellOperator")) () (EVar "Gt")) (arm (PTuple (PCon "DoubleColon") (PCon "DoubleColon")) () (EVar "Eq")) (arm (PTuple (PCon "DoubleColon") (PCon "BracedIf")) () (EVar "Lt")) (arm (PTuple (PCon "DoubleColon") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "DoubleColon") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "BracedIf") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "Backticks")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "MatchWithArms")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "OtherWith")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "SlashStar")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "StarStar")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "HaskellOperator")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "DoubleColon")) () (EVar "Gt")) (arm (PTuple (PCon "BracedIf") (PCon "BracedIf")) () (EVar "Eq")) (arm (PTuple (PCon "BracedIf") (PCon "ColonHeader")) () (EVar "Lt")) (arm (PTuple (PCon "BracedIf") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "ColonHeader") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "Backticks")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "MatchWithArms")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "OtherWith")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "SlashStar")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "StarStar")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "HaskellOperator")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "DoubleColon")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "BracedIf")) () (EVar "Gt")) (arm (PTuple (PCon "ColonHeader") (PCon "ColonHeader")) () (EVar "Eq")) (arm (PTuple (PCon "ColonHeader") (PCon "ForInHeader")) () (EVar "Lt")) (arm (PTuple (PCon "ForInHeader") (PCon "Unlexed")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "BangEqual")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "LetMut")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "RecordHead")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "BoundKeyword")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "FunctionWord")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "LetWithoutIn")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "CaseOf")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "CaseArms")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "Backticks")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "MatchWithArms")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "OtherWith")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "SlashStar")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "StarStar")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "HaskellOperator")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "DoubleColon")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "BracedIf")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "ColonHeader")) () (EVar "Gt")) (arm (PTuple (PCon "ForInHeader") (PCon "ForInHeader")) () (EVar "Eq"))))))
(DTypeAlias false "Hits" () (TyApp (TyCon "List") (TyTuple (TyCon "Form") (TyCon "Int"))))
(DTypeSig false "noteIf" (TyFun (TyCon "Form") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "Hits") (TyCon "Hits"))))))
(DFunDef false "noteIf" ((PVar "form") (PVar "isHere") (PVar "at") (PVar "hits")) (EIf (EBinOp "&&" (EVar "isHere") (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "found") PWild)) (EBinOp "==" (EVar "found") (EVar "form")))) (EVar "hits")))) (EBinOp "::" (ETuple (EVar "form") (EVar "at")) (EVar "hits")) (EIf (EVar "otherwise") (EVar "hits") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "note" (TyFun (TyCon "Form") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Hits") (TyCon "Hits")))))
(DFunDef false "note" (PWild (PCon "None") (PVar "hits")) (EVar "hits"))
(DFunDef false "note" ((PVar "form") (PCon "Some" (PVar "at")) (PVar "hits")) (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "form")) (EVar "True")) (EVar "at")) (EVar "hits")))
(DData Private "Place" () ((variant "DeclStart" (ConPos)) (variant "LineStart" (ConPos)) (variant "WithinLine" (ConPos)) (variant "AfterMatch" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Place")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DeclStart") (PCon "DeclStart")) () (EVar "True")) (arm (PTuple (PCon "LineStart") (PCon "LineStart")) () (EVar "True")) (arm (PTuple (PCon "WithinLine") (PCon "WithinLine")) () (EVar "True")) (arm (PTuple (PCon "AfterMatch") (PCon "AfterMatch")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "lineStartAt" (TyFun (TyCon "Int") (TyCon "Place")))
(DFunDef false "lineStartAt" ((PVar "depth")) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EVar "DeclStart") (EVar "LineStart")))
(DTypeSig false "scan" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "Hits"))))
(DFunDef false "scan" ((PVar "toks") (PVar "offs")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "toks")))) (lgb "go" (clause ((PVar "i") (PVar "depth") (PVar "place") (PVar "hits")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "hits") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EApp (EVar "scanToken") (EVar "toks")) (EVar "offs")) (EVar "i")) (EVar "place")) (EApp (EApp (EApp (EApp (EVar "scanLine") (EVar "toks")) (EVar "i")) (EVar "place")) (EVar "hits")))) (DoExpr (EMatch (EVar "t") (arm (PCon "TIndent") () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "LineStart")) (EVar "next"))) (arm (PCon "TDedent") () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EApp (EVar "lineStartAt") (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (EVar "next"))) (arm (PCon "TNewline") () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "lineStartAt") (EVar "depth"))) (EVar "next"))) (arm (PCon "TMatch") () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "AfterMatch")) (EVar "next"))) (arm (PCon "TWith") () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "WithinLine")) (EVar "next"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EIf (EBinOp "==" (EVar "place") (EVar "AfterMatch")) (EVar "AfterMatch") (EVar "WithinLine"))) (EVar "next")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0))) (EVar "DeclStart")) (EListLit))))
(DTypeSig false "scanLine" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Place") (TyFun (TyCon "Hits") (TyCon "Hits"))))))
(DFunDef false "scanLine" ((PVar "toks") (PVar "i") (PCon "DeclStart") (PVar "hits")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "scanHeader") (EVar "toks")) (EVar "i")) (EVar "hits")) (EApp (EApp (EVar "note") (EVar "RecordHead")) (EApp (EApp (EVar "recordHead") (EVar "toks")) (EVar "i")))) (EApp (EApp (EApp (EVar "noteIf") (EVar "BoundKeyword")) (EApp (EApp (EVar "bindsKeyword") (EVar "toks")) (EVar "i"))) (EVar "i"))))
(DFunDef false "scanLine" ((PVar "toks") (PVar "i") (PCon "LineStart") (PVar "hits")) (EApp (EApp (EApp (EVar "scanHeader") (EVar "toks")) (EVar "i")) (EVar "hits")))
(DFunDef false "scanLine" (PWild PWild PWild (PVar "hits")) (EVar "hits"))
(DTypeSig false "scanHeader" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Hits") (TyCon "Hits")))))
(DFunDef false "scanHeader" ((PVar "toks") (PVar "i") (PVar "hits")) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EVar "hits") (EApp (EApp (EApp (EVar "noteIf") (EVar "ForInHeader")) (EBinOp "&&" (EBinOp "==" (EVar "t") (EApp (EVar "TIdent") (ELit (LString "for")))) (EApp (EApp (EVar "isForInHeader") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EVar "i"))) (EApp (EApp (EApp (EVar "noteIf") (EVar "ColonHeader")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "headerWord") (EVar "t"))) (EApp (EApp (EVar "isColonHeader") (EVar "toks")) (EVar "i")))) (EVar "i"))))))
(DTypeSig false "scanToken" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Place") (TyFun (TyCon "Hits") (TyCon "Hits")))))))
(DFunDef false "scanToken" ((PVar "toks") (PVar "offs") (PVar "i") (PVar "place") (PVar "hits")) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TLexError" PWild) () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "Unlexed")) (EVar "True")) (EVar "i")) (EVar "hits"))) (arm (PCon "TBangEq") () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "BangEqual")) (EVar "True")) (EVar "i")) (EVar "hits"))) (arm (PCon "TMut") () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "LetMut")) (EVar "True")) (EVar "i")) (EVar "hits"))) (arm (PCon "TFunction") () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "FunctionWord")) (EVar "True")) (EVar "i")) (EVar "hits"))) (arm (PCon "TBacktickIdent" PWild) () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "Backticks")) (EVar "True")) (EVar "i")) (EVar "hits"))) (arm (PCon "TSlash") () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "SlashStar")) (EApp (EVar "isStarTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EVar "i")) (EVar "hits"))) (arm (PCon "TStar") () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "StarStar")) (EBinOp "&&" (EApp (EVar "isStarTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "isGlued") (EVar "offs")) (EVar "i")) (ELit (LInt 1))))) (EVar "i")) (EVar "hits"))) (arm (PCon "TBang") () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "HaskellOperator")) (EApp (EApp (EApp (EVar "isIndexOperator") (EVar "toks")) (EVar "offs")) (EVar "i"))) (EVar "i")) (EVar "hits"))) (arm (PCon "TRCompose") () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "HaskellOperator")) (EApp (EApp (EApp (EVar "isBindOperator") (EVar "toks")) (EVar "offs")) (EVar "i"))) (EVar "i")) (EVar "hits"))) (arm (PCon "TWith") () (EApp (EApp (EApp (EApp (EVar "noteIf") (EIf (EBinOp "==" (EVar "place") (EVar "AfterMatch")) (EVar "MatchWithArms") (EVar "OtherWith"))) (EVar "True")) (EVar "i")) (EVar "hits"))) (arm (PCon "TIf") () (EApp (EApp (EApp (EVar "note") (EVar "BracedIf")) (EApp (EApp (EVar "braceBlock") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "hits"))) (arm (PCon "TThen") () (EApp (EApp (EApp (EVar "scanBranch") (EVar "toks")) (EVar "i")) (EVar "hits"))) (arm (PCon "TElse") () (EApp (EApp (EApp (EVar "scanBranch") (EVar "toks")) (EVar "i")) (EVar "hits"))) (arm (PCon "TIdent" (PVar "word")) () (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "DoubleColon")) (EBinOp "&&" (EBinOp "==" (EVar "place") (EVar "DeclStart")) (EApp (EVar "isConsTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "==" (EVar "word") (ELit (LString "case"))) (EApp (EApp (EApp (EVar "scanCase") (EVar "toks")) (EVar "i")) (EVar "hits")) (EVar "hits")))) (arm PWild () (EVar "hits"))))
(DTypeSig false "scanBranch" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Hits") (TyCon "Hits")))))
(DFunDef false "scanBranch" ((PVar "toks") (PVar "i")) (EApp (EApp (EApp (EVar "noteIf") (EVar "LetWithoutIn")) (EBinOp "&&" (EApp (EVar "isLetTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "not") (EApp (EApp (EVar "letHasIn") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 2))))))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))
(DTypeSig false "scanCase" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Hits") (TyCon "Hits")))))
(DFunDef false "scanCase" ((PVar "toks") (PVar "i") (PVar "hits")) (EIf (EApp (EApp (EVar "caseHasOf") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "CaseOf")) (EVar "True")) (EVar "i")) (EVar "hits")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "noteIf") (EVar "CaseArms")) (EApp (EVar "isSome") (EApp (EApp (EVar "caseArmArrow") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EVar "i")) (EVar "hits")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isGlued" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "isGlued" ((PVar "offs") (PVar "i") (PVar "width")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "offs")) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "offs")) (EVar "width"))))
(DTypeSig true "prescanDiagnostic" (TyFun (TyCon "LexedText") (TyApp (TyCon "Option") (TyCon "ParseDiagnostic"))))
(DFunDef false "prescanDiagnostic" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "findMap") (EApp (EVar "refusal") (EVar "text"))) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EApp (EVar "scan") (EFieldAccess (EVar "text") "toks")) (EFieldAccess (EVar "text") "offs"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "at") (PVar "kind")) () (ELet false (PVar "found") (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "text")) (EVar "kind")) (EVar "at")) (EApp (EVar "Some") (EApp (EApp (EVar "optionOr") (EVar "found")) (EApp (EVar "rawStringEndedEarly") (EVar "text"))))))))))
(DTypeSig false "refusal" (TyFun (TyCon "LexedText") (TyFun (TyTuple (TyCon "Form") (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "refusal" ((PVar "text") (PTuple (PVar "form") (PVar "i"))) (ELetGroup ((lgb "t" (clause () (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "text") "toks")) (EVar "i"))))) (EMatch (EVar "form") (arm (PCon "Unlexed") () (EApp (EApp (EVar "unlexedRefusal") (EFieldAccess (EVar "text") "toks")) (EVar "i"))) (arm (PCon "BangEqual") () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "BadNeq")))) (arm (PCon "LetMut") () (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EVar "GenericParse") (EVar "letMutRemovedMsg"))))) (arm (PCon "RecordHead") () (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EVar "GenericParse") (EVar "recordRemovedMsg"))))) (arm (PCon "BoundKeyword") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "word")) (ETuple (EVar "i") (EApp (EVar "ReservedKeyword") (EVar "word"))))) (EApp (EVar "contextualKeyword") (EVar "t")))) (arm (PCon "FunctionWord") () (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EVar "GenericParse") (EApp (EApp (EVar "functionMsg") (EFieldAccess (EVar "text") "toks")) (EVar "i")))))) (arm (PCon "LetWithoutIn") ((GBool (EApp (EApp (EVar "inUnclosedBracket") (EFieldAccess (EVar "text") "toks")) (EVar "i")))) (EVar "None")) (arm (PCon "LetWithoutIn") () (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EVar "GenericParse") (EVar "inlineLetMissingInMsg"))))) (arm (PCon "CaseOf") () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "HsCase")))) (arm (PCon "CaseArms") ((GBool (EApp (EApp (EVar "areArmsBelow") (EVar "text")) (EVar "i")))) (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EVar "GenericParse") (EVar "caseArmsMsg"))))) (arm (PCon "CaseArms") () (EVar "None")) (arm (PCon "Backticks") () (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EVar "GenericParse") (EVar "backtickInfixMsg"))))) (arm (PCon "MatchWithArms") ((GBool (EBinOp "==" (EApp (EApp (EVar "tokenBefore") (EFieldAccess (EVar "text") "toks")) (EVar "i")) (EVar "TMatch")))) (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EVar "ReservedKeyword") (ELit (LString "with")))))) (arm (PCon "MatchWithArms") () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "MatchWith")))) (arm (PCon "OtherWith") () (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EApp (EVar "withKind") (EFieldAccess (EVar "text") "toks")) (EVar "i"))))) (arm (PCon "SlashStar") () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "BlockComment")))) (arm (PCon "StarStar") () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "NoPow")))) (arm (PCon "HaskellOperator") ((GBool (EBinOp "==" (EVar "t") (EVar "TRCompose")))) (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EApp (EVar "HsOperator") (ELit (LString ">>="))) (ELit (LString "andThen m f")))))) (arm (PCon "HaskellOperator") () (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EApp (EVar "HsOperator") (ELit (LString "!!"))) (ELit (LString "xs[i]")))))) (arm (PCon "DoubleColon") () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "HsSignature")))) (arm (PCon "BracedIf") () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "BraceBlock")))) (arm (PCon "ColonHeader") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "word")) (ETuple (EVar "i") (EApp (EVar "ForeignKeyword") (EVar "word"))))) (EApp (EVar "headerWord") (EVar "t")))) (arm (PCon "ForInHeader") () (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EVar "ForeignKeyword") (ELit (LString "for")))))))))
(DTypeSig false "unlexedRefusal" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "unlexedRefusal" ((PVar "toks") (PVar "i")) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TLexError" (PCon "UnexpectedCharacter" (PLit (LString ";")))) () (EApp (EVar "Some") (EApp (EApp (EVar "optionOr") (ETuple (EVar "i") (EVar "Semicolon"))) (EApp (EApp (EVar "foreignHead") (EVar "toks")) (EVar "i"))))) (arm (PCon "TLexError" (PVar "problem")) () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "problem")))) (arm PWild () (EVar "None"))))
(DTypeSig true "letMutRemovedMsg" (TyCon "String"))
(DFunDef false "letMutRemovedMsg" () (ELit (LString "`let mut` has been removed; bindings are immutable, so use a `Ref` cell: `let x = Ref 0`, then `x := v` and `!x`")))
(DTypeSig false "recordRemovedMsg" (TyCon "String"))
(DFunDef false "recordRemovedMsg" () (ELit (LString "`record` is not a keyword; declare a record as `data X = { field : T }`")))
(DTypeSig false "functionMsg" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "functionMsg" ((PVar "toks") (PVar "i")) (EMatch (ETuple (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (arm (PTuple (PCon "TIdent" PWild) (PCon "TLParen")) () (ELit (LString "Medaka has no `function`; write `f x = ...`"))) (arm PWild () (ELit (LString "`function` is not a keyword; write `x => match x` with the arms indented below it")))))
(DTypeSig false "inlineLetMissingInMsg" (TyCon "String"))
(DFunDef false "inlineLetMissingInMsg" () (ELit (LString "inline `let` requires `in`, as in `else let x = e in body`; for a multi-line body put `else` on its own line and indent the block")))
(DTypeSig false "caseArmsMsg" (TyCon "String"))
(DFunDef false "caseArmsMsg" () (ELit (LString "Medaka has no `case`; write `match e` with indented `pattern => body` arms")))
(DTypeSig false "backtickInfixMsg" (TyCon "String"))
(DFunDef false "backtickInfixMsg" () (ELit (LString "Medaka has no infix backticks; write `f x y`")))
(DTypeSig false "letRecWithRemovedMsg" (TyCon "String"))
(DFunDef false "letRecWithRemovedMsg" () (ELit (LString "`let rec ... with` has been removed; define each binding as its own `let rec`")))
(DTypeSig false "recordCopyMsg" (TyCon "String"))
(DFunDef false "recordCopyMsg" () (ELit (LString "a copy of the record `r` with a field changed is written `{ r | field = value }`, with `|`")))
(DTypeSig false "withKind" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "ParseDiagnosticKind"))))
(DFunDef false "withKind" ((PVar "toks") (PVar "i")) (ELetGroup ((lgb "copiesRecord" (clause () (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EApp (EApp (EVar "tokenBefore") (EVar "toks")) (EVar "i"))) (EListLit (EVar "TLBrace") (EVar "TComma") (EVar "TEqual") (EVar "TPipe")))) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (arm (PCon "TIdent" PWild) () (EVar "True")) (arm PWild () (EVar "False")))))) (lgb "inBraces" (clause ((PVar "j") (PVar "depth")) (EIf (EBinOp "||" (EBinOp "<" (EVar "j") (ELit (LInt 0))) (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j")))) (EVar "False") (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j"))) (EApp (EApp (EVar "inBraces") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EApp (EVar "isLBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "True") (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j"))) (EApp (EApp (EVar "inBraces") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "inBraces") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))) (EIf (EBinOp "&&" (EVar "copiesRecord") (EApp (EApp (EVar "inBraces") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0)))) (EApp (EApp (EVar "ForeignForm") (EVar "recordCopyMsg")) (EApp (EVar "Some") (ETuple (ELit (LString "with")) (ELit (LString "|"))))) (EIf (EBinOp "&&" (EApp (EApp (EVar "startsBinding") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "followsRecBinding") (EVar "toks")) (EVar "i"))) (EApp (EVar "GenericParse") (EVar "letRecWithRemovedMsg")) (EIf (EVar "otherwise") (EApp (EVar "ReservedKeyword") (ELit (LString "with"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "tokenBefore" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Token"))))
(DFunDef false "tokenBefore" ((PVar "toks") (PVar "i")) (EIf (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "TEof")))
(DTypeSig false "startsBinding" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "startsBinding" ((PVar "toks") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isEqualTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "True") (EIf (EBinOp "||" (EApp (EVar "isLineEndTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "isInTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "False") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (EApp (EVar "bracketStep") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "from")) (arm (PCon "TIdent" PWild) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "from") (ELit (LInt 1)))) (ELit (LInt 0)))) (arm PWild () (EVar "False")))))
(DTypeSig false "followsRecBinding" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "followsRecBinding" ((PVar "toks") (PVar "at")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth") (PVar "sawEq")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 1))) (EBinOp "<" (EVar "depth") (ELit (LInt 0)))) (EVar "False") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TRec") ((GBool (EBinOp "==" (EVar "depth") (ELit (LInt 0))))) (EBinOp "&&" (EVar "sawEq") (EApp (EVar "isLetTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))))) (arm (PCon "TNewline") ((GBool (EBinOp "==" (EVar "depth") (ELit (LInt 0))))) (EVar "False")) (arm (PCon "TEqual") ((GBool (EBinOp "==" (EVar "depth") (ELit (LInt 0))))) (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "True"))) (arm (PCon "TDedent") () (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "sawEq"))) (arm (PCon "TIndent") () (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "sawEq"))) (arm (PVar "t") () (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (EApp (EVar "bracketStep") (EVar "t")))) (EVar "sawEq")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (EIf (EBinOp "==" (EApp (EApp (EVar "tokenBefore") (EVar "toks")) (EVar "at")) (EVar "TNewline")) (EBinOp "-" (EVar "at") (ELit (LInt 2))) (EBinOp "-" (EVar "at") (ELit (LInt 1))))) (ELit (LInt 0))) (EVar "False"))))
(DTypeSig false "recordHead" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "recordHead" ((PVar "toks") (PVar "i")) (EIf (EBinOp "||" (EApp (EVar "isExportTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "isPublicTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EApp (EVar "recordHead") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EApp (EVar "TIdent") (ELit (LString "record")))) (EApp (EVar "isTUpperTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (ELit (LInt 0))) (EVar "False"))) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "lineIsRecordBody" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "lineIsRecordBody" ((PVar "toks") (PVar "i") (PVar "depth") (PVar "sawField")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "sawField") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isLineEndTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "sawField") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isEqualTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EMatch (EApp (EApp (EVar "braceAfterEq") (EVar "toks")) (EVar "i")) (arm (PCon "Some" (PVar "brace")) () (EApp (EVar "not") (EApp (EApp (EVar "braceHasBar") (EVar "toks")) (EBinOp "+" (EVar "brace") (ELit (LInt 1)))))) (arm (PCon "None") () (EVar "False"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isColonTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "True")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isLBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 1))) (EApp (EVar "not") (EApp (EApp (EVar "braceHasBar") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "sawField")) (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "sawField")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "sawField")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))
(DTypeSig false "braceAfterEq" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "braceAfterEq" ((PVar "toks") (PVar "i")) (EIf (EApp (EVar "isLBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "Some") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EApp (EVar "isLineEndTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "isLBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))))) (EApp (EVar "Some") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "braceHasBar" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "braceHasBar" ((PVar "toks") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "True") (EIf (EBinOp "&&" (EApp (EVar "isPipeTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "True") (EIf (EBinOp "&&" (EApp (EVar "isRBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "False") (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))) (EApp (EApp (EVar "go") (EVar "from")) (ELit (LInt 0)))))
(DTypeSig false "contextualKeyword" (TyFun (TyCon "Token") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "contextualKeyword" ((PCon "TLet")) (EApp (EVar "Some") (ELit (LString "let"))))
(DFunDef false "contextualKeyword" ((PCon "TRec")) (EApp (EVar "Some") (ELit (LString "rec"))))
(DFunDef false "contextualKeyword" ((PCon "TIf")) (EApp (EVar "Some") (ELit (LString "if"))))
(DFunDef false "contextualKeyword" ((PCon "TThen")) (EApp (EVar "Some") (ELit (LString "then"))))
(DFunDef false "contextualKeyword" ((PCon "TElse")) (EApp (EVar "Some") (ELit (LString "else"))))
(DFunDef false "contextualKeyword" (PWild) (EVar "None"))
(DTypeSig false "bindsKeyword" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "bindsKeyword" ((PVar "toks") (PVar "i")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "contextualKeyword") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EVar "isBinderTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig false "isBinderTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isBinderTok" ((PCon "TEqual")) (EVar "True"))
(DFunDef false "isBinderTok" ((PCon "TColon")) (EVar "True"))
(DFunDef false "isBinderTok" (PWild) (EVar "False"))
(DTypeSig false "letHasIn" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "letHasIn" ((PVar "toks") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth")) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TIn") ((GBool (EBinOp "==" (EVar "depth") (ELit (LInt 0))))) (EVar "True")) (arm (PCon "TIndent") () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1))))) (arm (PCon "TDedent") () (EBinOp "&&" (EBinOp ">" (EVar "depth") (ELit (LInt 0))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))))) (arm (PCon "TEof") () (EVar "False")) (arm PWild () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth"))))))) (EApp (EApp (EVar "go") (EVar "from")) (ELit (LInt 0)))))
(DTypeSig false "inUnclosedBracket" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "inUnclosedBracket" ((PVar "toks") (PVar "at")) (ELetGroup ((lgb "opens" (clause ((PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EVar "at")) (EVar "depth") (EIf (EVar "otherwise") (EApp (EApp (EVar "opens") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EBinOp "+" (EVar "depth") (EApp (EVar "bracketStep") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "closes" (clause ((PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (ELit (LInt 0)) (EIf (EBinOp "&&" (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "closes") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "closes") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (EApp (EVar "bracketStep") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EBinOp "<" (EApp (EApp (EVar "closes") (EVar "at")) (ELit (LInt 0))) (EApp (EApp (EVar "opens") (ELit (LInt 0))) (ELit (LInt 0))))))
(DTypeSig false "caseHasOf" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "caseHasOf" ((PVar "toks") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth")) (EIf (EApp (EVar "isOfTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EVar "True") (EIf (EBinOp "||" (EApp (EVar "isImplTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "False") (EIf (EApp (EVar "isIndentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "isDedentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "&&" (EBinOp ">" (EVar "depth") (ELit (LInt 0))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))) (EApp (EApp (EVar "go") (EVar "from")) (ELit (LInt 0)))))
(DTypeSig false "caseArmArrow" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "caseArmArrow" ((PVar "toks") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "None") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EVar "TFatArrow"))) (EIf (EBinOp ">=" (EBinOp "-" (EVar "i") (EVar "from")) (ELit (LInt 2))) (EApp (EVar "Some") (EVar "i")) (EVar "None")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "endsCaseLine") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "None") (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))) (EApp (EApp (EVar "go") (EVar "from")) (ELit (LInt 0)))))
(DTypeSig false "endsCaseLine" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "endsCaseLine" ((PVar "t")) (EBinOp "||" (EApp (EVar "isLineEndTok") (EVar "t")) (EApp (EVar "isEqualTok") (EVar "t"))))
(DTypeSig false "areArmsBelow" (TyFun (TyCon "LexedText") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "areArmsBelow" ((PVar "text") (PVar "at")) (ELetGroup ((lgb "index" (clause () (EApp (EFieldAccess (EVar "text") "index") (ELit LUnit)))) (lgb "lineOf" (clause ((PVar "i")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "offsetToSourcePosition") (EMethodRef "index")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "text") "offs"))))))) (EMatch (EApp (EApp (EVar "caseArmArrow") (EFieldAccess (EVar "text") "toks")) (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (arm (PCon "Some" (PVar "arrow")) () (EBinOp "/=" (EApp (EVar "lineOf") (EVar "at")) (EApp (EVar "lineOf") (EVar "arrow")))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig false "isIndexOperator" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "isIndexOperator" ((PVar "toks") (PVar "offs") (PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EApp (EVar "endsAtomTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "TBang"))) (EApp (EApp (EApp (EVar "isGlued") (EVar "offs")) (EVar "i")) (ELit (LInt 1)))))
(DTypeSig false "isBindOperator" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "isBindOperator" ((PVar "toks") (PVar "offs") (PVar "i")) (EBinOp "&&" (EApp (EVar "isEqualTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "isGlued") (EVar "offs")) (EVar "i")) (ELit (LInt 2)))))
(DTypeSig false "endsAtomTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "endsAtomTok" ((PCon "TIdent" PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TUpper" PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TInt" PWild PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TWideInt" PWild PWild PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TFloat" PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TString" PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TChar" PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TByte" PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TBool" PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TInterpEnd" PWild)) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TRParen")) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TRBracket")) (EVar "True"))
(DFunDef false "endsAtomTok" ((PCon "TRBrace")) (EVar "True"))
(DFunDef false "endsAtomTok" (PWild) (EVar "False"))
(DTypeSig false "braceBlock" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "braceBlock" ((PVar "toks") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth") (PVar "brace")) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TThen") () (EVar "None")) (arm (PCon "TFatArrow") () (EVar "None")) (arm (PCon "TElse") () (EVar "brace")) (arm (PCon "TEqual") ((GBool (EApp (EVar "isNone") (EVar "brace")))) (EVar "None")) (arm (PCon "TNewline") () (EVar "brace")) (arm (PCon "TEof") () (EVar "brace")) (arm (PCon "TLBrace") () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 1))) (EIf (EApp (EVar "isNone") (EVar "brace")) (EApp (EVar "Some") (EVar "i")) (EVar "brace")))) (arm (PVar "t") () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (EApp (EVar "bracketStep") (EVar "t")))) (EVar "brace")))) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (EApp (EVar "bracketStep") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))))) (EVar "brace")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EApp (EVar "go") (EVar "from")) (ELit (LInt 0))) (EVar "None"))))
(DTypeSig false "bracketStep" (TyFun (TyCon "Token") (TyCon "Int")))
(DFunDef false "bracketStep" ((PVar "t")) (EIf (EApp (EVar "isBracketOpenTok") (EVar "t")) (ELit (LInt 1)) (EIf (EApp (EVar "isBracketCloseTok") (EVar "t")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EIf (EVar "otherwise") (ELit (LInt 0)) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "headerWord" (TyFun (TyCon "Token") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "headerWord" ((PCon "TIdent" (PVar "word"))) (EIf (EApp (EApp (EDictApp "elem") (EVar "word")) (EVar "headerWords")) (EApp (EVar "Some") (EVar "word")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "headerWord" (PWild) (EVar "None"))
(DTypeSig false "headerWords" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "headerWords" () (EListLit (ELit (LString "for")) (ELit (LString "while")) (ELit (LString "def")) (ELit (LString "elif")) (ELit (LString "class")) (ELit (LString "try")) (ELit (LString "except")) (ELit (LString "finally"))))
(DTypeSig false "isColonHeader" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isColonHeader" ((PVar "toks") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth") (PVar "afterColon")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "afterColon") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isLineEndTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "afterColon") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isEqualTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isColonTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "True")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (EApp (EVar "bracketStep") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))))) (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))) (EApp (EApp (EApp (EVar "go") (EVar "from")) (ELit (LInt 0))) (EVar "False"))))
(DTypeSig false "isForInHeader" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isForInHeader" ((PVar "toks") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EApp (EVar "isInTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp ">" (EVar "i") (EVar "from")) (EIf (EApp (EVar "isForPatTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "from"))))
(DTypeSig false "isForPatTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isForPatTok" ((PCon "TIdent" PWild)) (EVar "True"))
(DFunDef false "isForPatTok" ((PCon "TUnderscore")) (EVar "True"))
(DFunDef false "isForPatTok" ((PCon "TComma")) (EVar "True"))
(DFunDef false "isForPatTok" ((PCon "TLParen")) (EVar "True"))
(DFunDef false "isForPatTok" ((PCon "TRParen")) (EVar "True"))
(DFunDef false "isForPatTok" (PWild) (EVar "False"))
