# META
source_lines=1455
stages=DESUGAR,MARK
# SOURCE
import frontend.lex_token.{
  Token(..), peekTok, isColonTok, isConsTok, isDedentTok, isEofTok, isEqualTok,
  isExportTok, isImplTok, isInTok, isIndentTok, isLBraceTok, isLetTok,
  isNewlineTok, isOfTok, isPipeTok, isPublicTok, isRBraceTok, isStarTok,
  isTUpperTok, isLayoutTok
}
import frontend.parse_foreign.{foreignHead}
import frontend.parse_locate.{locateTokenDiagnostic}
import frontend.lex_literal.{copyCharRange, hashRun}
import frontend.lexer.{tokenize}
import frontend.parse_diagnostic.{
  ParseDiagnostic, ParseDiagnosticKind(..), locateParseProblem
}
import support.source_index.{
  SourceIndex, offsetToLineColFast, offsetToSourcePosition
}

data HintInput = {
  hintTokens : Array Token,
  hintOffsets : Array (Int, Int),
  hintLines : Array Int,
}
data HintEnv = { hintInput : HintInput, hintAnchor : Int, hintColumn : Int }
data IslandEvidence = NoIsland | IslandNoArrow | IslandArrow

-- A bounded evidence scan for a conditional diagnostic, never a grammar.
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
    do
      col <- anchor
      matchCandidate input armPos col left

-- At a `.` glued to a raw string literal (`p.r"x"`), or at that literal, the
-- token index of the literal; the lexer reads `r"` after a `.` as the
-- literal's prefix, never as a field `r` applied to a string.  A parse stops
-- at the `.` when it gives the field access up and at the literal when it
-- reports the field name it wanted there.
export
rawLiteralAfterDot : String -> Array Token -> Array Int -> Int -> Option Int
rawLiteralAfterDot src toks offs pos = match rawLiteralAt src toks offs pos
  None => rawLiteralAt src toks offs (pos - 1)
  found => found

rawLiteralAt : String -> Array Token -> Array Int -> Int -> Option Int
rawLiteralAt src toks offs pos =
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

matchHeaderStart : HintInput -> Int -> Int -> Int -> (Int, Int)
matchHeaderStart input start i0 left0 = go i0 left0
  where
    go i left
      | left <= 0 || i <= 0 = (i, left)
      | i - 1 >= arrayLength input.hintOffsets = (i, 0)
      | fst (arrayGetUnsafe (i - 1) input.hintOffsets) < start = (i, left)
      | isLayoutTok (peekTok input.hintTokens (i - 1)) = (i, left - 1)
      | otherwise = go (i - 1) (left - 1)

matchHeaderAnchor : HintInput -> Int -> Int -> Int -> Option Int
matchHeaderAnchor input header matchPos matchCol =
  if header == matchPos then
    Some matchCol
  else match peekTok input.hintTokens header
    TLet => matchHeaderBinding input (header + 1) matchPos
    _ => None

matchHeaderBinding : HintInput -> Int -> Int -> Option Int
matchHeaderBinding input i matchPos =
  let namePos = if peekTok input.hintTokens i == TRec then i + 1 else i
  match peekTok input.hintTokens namePos
    TIdent _ =>
      if namePos + 2 == matchPos
        && peekTok input.hintTokens (namePos + 1) == TEqual then
        arrayGetUnsafe namePos input.hintOffsets
          |> fst
          |> offsetToLineColFast input.hintLines
          |> snd
          |> Some
      else
        None
    _ => None

matchCandidate : HintInput -> Int -> Int -> Int -> Option ParseDiagnosticKind
matchCandidate input i anchor left =
  let (_, col) =
    offsetToLineColFast
      input.hintLines
      (fst (arrayGetUnsafe i input.hintOffsets))
  let env = HintEnv { hintInput = input, hintAnchor = anchor, hintColumn = col }
  matchCandidateGo env i left [] 0 NoIsland

matchCandidateGo : HintEnv ->
  Int ->
  Int ->
  List Token ->
  Int ->
  IslandEvidence ->
  Option ParseDiagnosticKind
matchCandidateGo env i left stack depth evidence
  | left <= 0 || i >= arrayLength env.hintInput.hintTokens = None
  | otherwise =
    let raw = peekTok env.hintInput.hintTokens i
    let t = if raw == TLBracketTight then TLBracket else raw
    match (stack, t)
      ([], TDedent) =>
        if depth == 0
          && (match evidence
            IslandArrow => True
            _ => False) then
          matchFollowing env (i + 1) (left - 1)
        else
          None
      ([], TLParen) =>
        let next = match evidence
          NoIsland => IslandNoArrow
          _ => evidence
        matchCandidateGo env (i + 1) (left - 1) [TRParen] depth next
      ([], TNewline) =>
        matchCandidateGo env (i + 1) (left - 1) [] depth evidence
      ([], _) => None
      (_, TEof) => None
      (_, TLexError _) => None
      (_, TLArray) => None
      (_, TRArray) => None
      (_, TDotLBrace) => None
      (_, TIndent) =>
        matchCandidateGo env (i + 1) (left - 1) stack (depth + 1) evidence
      (_, TDedent) =>
        if depth <= 0 then
          None
        else
          matchCandidateGo env (i + 1) (left - 1) stack (depth - 1) evidence
      (_, TLParen) =>
        matchCandidateGo
          env
          (i + 1)
          (left - 1)
          (TRParen :: stack)
          depth
          evidence
      (_, TLBracket) =>
        matchCandidateGo
          env
          (i + 1)
          (left - 1)
          (TRBracket :: stack)
          depth
          evidence
      (_, TLBrace) =>
        matchCandidateGo
          env
          (i + 1)
          (left - 1)
          (TRBrace :: stack)
          depth
          evidence
      (top :: rest, _) if isBracketCloseTok t =>
        if top == t then
          matchCandidateGo env (i + 1) (left - 1) rest depth evidence
        else
          None
      (_, _) =>
        let next =
          if t == TFatArrow || t == TArrow then IslandArrow else evidence
        matchCandidateGo env (i + 1) (left - 1) stack depth next

matchFollowing : HintEnv -> Int -> Int -> Option ParseDiagnosticKind
matchFollowing env i left =
  let input = env.hintInput
  if left <= 0
    || i >= arrayLength input.hintTokens
    || i >= arrayLength input.hintOffsets then
    None
  else if peekTok input.hintTokens i == TNewline then
    matchFollowing env (i + 1) (left - 1)
  else
    let (_, nextCol) =
      offsetToLineColFast
        input.hintLines
        (fst (arrayGetUnsafe i input.hintOffsets))
    if nextCol <= env.hintAnchor
      || nextCol >= env.hintColumn
      || peekTok input.hintTokens i == TFatArrow then
      None
    else
      matchFollowingGo input.hintTokens i left []

matchFollowingGo : Array Token ->
  Int ->
  Int ->
  List Token ->
  Option ParseDiagnosticKind
matchFollowingGo toks i left stack =
  if left <= 0 || i >= arrayLength toks then
    None
  else
    let raw = peekTok toks i
    let t = if raw == TLBracketTight then TLBracket else raw
    match (stack, t)
      ([], TFatArrow) => Some MatchContinuationHint
      ([], TEqual) => None
      ([], TLArrow) => None
      ([], TArrow) => None
      ([], TNewline) => None
      ([], TDedent) => None
      ([], TIndent) => None
      (_, TEof) => None
      (_, TLexError _) => None
      (_, TLArray) => None
      (_, TRArray) => None
      (_, TDotLBrace) => None
      (_, TLParen) =>
        matchFollowingGo toks (i + 1) (left - 1) (TRParen :: stack)
      (_, TLBracket) =>
        matchFollowingGo toks (i + 1) (left - 1) (TRBracket :: stack)
      (_, TLBrace) =>
        matchFollowingGo toks (i + 1) (left - 1) (TRBrace :: stack)
      (top :: rest, _) if isBracketCloseTok t =>
        if top == t then matchFollowingGo toks (i + 1) (left - 1) rest else None
      ([], _) if isBracketCloseTok t => None
      (_, _) => matchFollowingGo toks (i + 1) (left - 1) stack

-- The single parser rejection message for `let mut` (used at both the
-- expression-level and statement-level `let` productions). Points at `Ref`/`:=`.
export
letMutRemovedMsg : String
letMutRemovedMsg =
  "`let mut` has been removed; bindings are immutable, so use a `Ref` cell: `let x = Ref 0`, then `x := v` and `!x`"

-- `record` is no longer a keyword: a single-constructor named-field product is
-- the degenerate case of `data`, so declare a record with the `data X = { … }`
-- short form.  A pre-grammar token scan surfaces a clean, located hint (pointing
-- at `record`) for users arriving from other languages.
recordRemovedMsg : String
recordRemovedMsg =
  "`record` is not a keyword; declare a record as `data X = { field : T }`"

-- `function` is no longer a keyword: the point-free one-arg match it wrote
-- (`function\n  pat => body`) is redundant with `x => match x { pat => body }`
-- and with multi-clause definitions. A pre-grammar token scan surfaces a
-- clean, located hint (pointing at `function`).
functionRemovedMsg : String
functionRemovedMsg =
  "`function` is not a keyword; write `x => match x` with the arms indented below it"

-- `function f(a, b)` is a definition in JavaScript's form, and any other use
-- of the word the removed match.
functionKind : Array Token -> Int -> ParseDiagnosticKind
functionKind toks i = match (peekTok toks (i + 1), peekTok toks (i + 2))
  (TIdent _, TLParen) =>
    GenericParse "Medaka has no `function`; write `f x = ...`"
  _ => GenericParse functionRemovedMsg

-- A token that ends the current logical line for a token scan.
export
isLineEndTok : Token -> Bool
isLineEndTok TNewline = True
isLineEndTok TIndent = True
isLineEndTok TDedent = True
isLineEndTok TEof = True
isLineEndTok _ = False

-- `record` has been removed as a declaration keyword (records are now the
-- `data X = { … }` short form), but — unlike `mut`/`function` above — the WORD
-- is an ordinary identifier again (#62; `keywordOrIdent`, lex_scan.mdk, carries the
-- reasoning for the split).  So the rule cannot key on the token: `recordHeadIdx`
-- (run at line starts by `prescanLineStart`) keys on the removed CONSTRUCT'S
-- SHAPE, the same way the `for`/`while`/`def` rule keys (also plain `TIdent`s).
--
-- Shape: a TOP-LEVEL logical line that starts `record Upper` (after any
-- `export`/`public` modifier) and then either
--   (a) has a depth-0 `=` followed by `{` — allowing ONE `INDENT`/`NEWLINE`
--       between them, which is how the multi-line form lexes — with no `|` at
--       that brace's own depth before its `}`; or
--   (b) reaches the end of its logical line with NO depth-0 `=` at all, having
--       seen a depth-0 `:` or such a `{`.
--
-- Arm (b) is not an extra: it is the form
-- `docs/spec/language-design.md` still documents as THE product-type syntax —
--     record Person
--       name : String
--       age  : Int
-- — which lexes as ONE logical line (`Person` `canEndExpr`, so the deeper lines
-- are absorbed as application continuations and no INDENT is ever emitted), and
-- is therefore the shape a reader migrating from that doc actually types.
--
-- SAFETY (why this can never fire on valid Medaka).  Two independent proofs,
-- one per arm.
--
-- (a) A `{` that STARTS an expression has exactly one production in this
-- grammar — `parseRecordUpdate` (`parseAtomRaw`'s `TLBrace =>
-- parseRecordUpdate`), which is `{ expr | field = val, … }` and therefore
-- ALWAYS contains a `|` at the brace's own depth (it `expectTok TPipe`
-- unconditionally).  A constructor record literal (`P { x = 1 }`) has no `|`,
-- but it is `TUpper`-led (`upperAtomRest c TLBrace`), so its `{` is never the
-- token right after `=`.  Hence `= {` with no depth-1 `|` is not a parseable
-- expression under any arm.  Verified on the binary: `f Point = { x : Int, y :
-- Int }` fails with `unexpected ','; expected '|'`, while `f Pat = { r | x = 1
-- }` and `f Pat = P { x = 1 }` both compile — and neither matches this shape,
-- one-line or multi-line (the `|` is inside the braces either way).
--
-- (b) A top-level declaration line ALWAYS contains a depth-0 `=`, unless it is
-- a type signature — and a signature's LHS is a single lowercase name, so it
-- cannot be `record Upper …`.  Every other decl form starts with its own
-- keyword (`data`/`interface`/`impl`/`import`/…), not with an identifier.  So
-- "starts `record Upper` and has no depth-0 `=` on the whole logical line" is
-- already never-valid on its own; the `:`/`{` evidence is required on top of
-- that only to keep the RECORD message off unrelated broken lines.
--
-- The `Upper` requirement keeps the scan off ordinary code that merely binds
-- the name (`record = 1`, `record r = { r | x = 1 }`, `record : Int`): the
-- removed construct always named an uppercase type.  Located at `record`, not
-- at the modifier — that is the word the message is about.

-- Is there a `|` at THIS brace's own depth before it closes?  `i` points just
-- past the `{`; `depth` counts nested brackets opened since.  True also on a
-- malformed/unclosed brace (fail safe: don't claim the construct).
braceHasBarAtTop : Array Token -> Int -> Int -> Bool
braceHasBarAtTop toks i depth
  | i >= arrayLength toks = True
  | isEofTok (peekTok toks i) = True
  | isPipeTok (peekTok toks i) && depth == 0 = True
  | isRBraceTok (peekTok toks i) && depth == 0 = False
  | isBracketOpenTok (peekTok toks i) =
    braceHasBarAtTop toks (i + 1) (depth + 1)
  | isBracketCloseTok (peekTok toks i) =
    braceHasBarAtTop toks (i + 1) (depth - 1)
  | otherwise = braceHasBarAtTop toks (i + 1) depth

-- Index of the `{` a depth-0 `=` at `i` introduces, tolerating ONE layout token
-- between them (`record Person =⏎  { … }` lexes as `= INDENT {`), or -1.
braceAfterEq : Array Token -> Int -> Int
braceAfterEq toks i
  | isLBraceTok (peekTok toks (i + 1)) = i + 1
  | isLineEndTok (peekTok toks (i + 1)) && isLBraceTok (peekTok toks (i + 2)) =
    i + 2
  | otherwise = 0 - 1

-- Walk the logical line from `i`.  Arm (a) commits at the first depth-0 `=`;
-- arm (b) commits at the line's end, having seen no such `=`.  `sawField` is
-- the (b) evidence: a depth-0 `:` or a depth-0 brace with no top-level `|`.
lineIsRecordBody : Array Token -> Int -> Int -> Bool -> Bool
lineIsRecordBody toks i depth sawField
  | i >= arrayLength toks = sawField
  | depth == 0 && isLineEndTok (peekTok toks i) = sawField
  | depth == 0 && isEqualTok (peekTok toks i) =
    let b = braceAfterEq toks i
    if b < 0 then False else not (braceHasBarAtTop toks (b + 1) 0)
  | depth == 0 && isColonTok (peekTok toks i) =
    lineIsRecordBody toks (i + 1) depth True
  | depth == 0 && isLBraceTok (peekTok toks i) =
    lineIsRecordBody
      toks
      (i + 1)
      (depth + 1)
      (not (braceHasBarAtTop toks (i + 1) 0))
  | isBracketOpenTok (peekTok toks i) =
    lineIsRecordBody toks (i + 1) (depth + 1) sawField
  | isBracketCloseTok (peekTok toks i) =
    lineIsRecordBody toks (i + 1) (depth - 1) sawField
  | otherwise = lineIsRecordBody toks (i + 1) depth sawField

-- `record` may be preceded by an export modifier (`export record X = { … }` was
-- as writable as the bare form).  Index of the `record` token at a decl head
-- starting at `i`, or -1 if this head does not start one.
recordHeadIdx : Array Token -> Int -> Int
recordHeadIdx toks i
  | isExportTok (peekTok toks i) || isPublicTok (peekTok toks i) =
    recordHeadIdx toks (i + 1)
  | peekTok toks i == TIdent "record"
    && isTUpperTok (peekTok toks (i + 1))
    && lineIsRecordBody toks (i + 2) 0 False = i
  | otherwise = 0 - 1

-- #935.  `let`/`rec`/`if`/`then`/`else` are reserved, but they are deliberately
-- absent from `reservedIdentKeyword` (see its comment: a fatal there would
-- break match-arm guards and every `let rec`), so binding one would otherwise produce a
-- grammar-internal error that never names the real problem — `let = 5` reports
-- ``unexpected `=`; expected `rec` ``, and `if = 5` reports ``unexpected `if` ``.
--
-- A TOP-LEVEL logical line whose FIRST token is one of these five and whose
-- SECOND is `=` or `:` is unambiguously an attempted top-level binding or type
-- signature named by a keyword — the position issue #935 asks for.
--
-- SAFETY.  Depth 0 excludes every position where these words are legal: a
-- match-arm guard (`pat if cond => body`) and an `if`/`then`/`else` statement
-- both live inside an INDENT, and `rec` only ever follows `let`, never starting
-- a line.  Requiring `=`/`:` as the very next token excludes the remaining
-- top-level shapes outright — no valid Medaka has `if =`, `then :`, `let =`,
-- `rec =` or `else :`, because each of these keywords must be followed by an
-- expression or a binder.  Located at the keyword, and worded with
-- `ReservedKeyword` so the driver maps it to `P-RESERVED-KEYWORD` and offers
-- the same machine-applicable `append _` fix the 22 fully-reserved words get.
contextualKwName : Token -> String
contextualKwName TLet = "let"
contextualKwName TRec = "rec"
contextualKwName TIf = "if"
contextualKwName TThen = "then"
contextualKwName TElse = "else"
contextualKwName _ = ""

isContextualKw : Token -> Bool
isContextualKw t = contextualKwName t /= ""

isBinderTok : Token -> Bool
isBinderTok TEqual = True
isBinderTok TColon = True
isBinderTok _ = False

-- Scan forward from token index `i` (depth=accumulated INDENT/DEDENT) looking
-- for `TIn` at depth=0 before the enclosing block exits (a `TDedent` that would
-- take depth below 0, or `TEof`).  Returns True if the inline `let` is
-- well-formed (has a matching `in`), False if it is missing one.
scanForLetIn : Array Token -> Int -> Int -> Bool
scanForLetIn toks i depth
  | i >= arrayLength toks = False
  | isInTok (peekTok toks i) && depth == 0 = True
  | isIndentTok (peekTok toks i) = scanForLetIn toks (i + 1) (depth + 1)
  | isDedentTok (peekTok toks i) && depth == 0 = False
  | isDedentTok (peekTok toks i) = scanForLetIn toks (i + 1) (depth - 1)
  | isEofTok (peekTok toks i) = False
  | otherwise = scanForLetIn toks (i + 1) depth

inlineLetMissingInMsg : String
inlineLetMissingInMsg =
  "inline `let` requires `in`, as in `else let x = e in body`; for a multi-line body put `else` on its own line and indent the block"

-- `case … of` is a Haskell-ism: Medaka spells pattern matching `match e` with
-- indented `pattern => body` arms and has no `of` keyword after a bare `case`
-- ident (`case` itself is not reserved — it lexes as a plain `TIdent`).
-- Discriminator: a `TIdent "case"` followed by a `TOf` before the enclosing
-- block exits, with NO intervening `TImpl` — `of` is otherwise only valid
-- right after `impl X Y of …`, so if an `impl`/`TImpl` appears first, the
-- `TOf` we'd find belongs to THAT construct, not this `case`, and we must not
-- match. Depth-tracked the same way `scanForLetIn` bounds its search.
caseHasOfBeforeBoundary : Array Token -> Int -> Int -> Bool
caseHasOfBeforeBoundary toks i depth
  | i >= arrayLength toks = False
  | isOfTok (peekTok toks i) = True
  | isImplTok (peekTok toks i) = False
  | isIndentTok (peekTok toks i) =
    caseHasOfBeforeBoundary toks (i + 1) (depth + 1)
  | isDedentTok (peekTok toks i) && depth == 0 = False
  | isDedentTok (peekTok toks i) =
    caseHasOfBeforeBoundary toks (i + 1) (depth - 1)
  | isEofTok (peekTok toks i) = False
  | otherwise = caseHasOfBeforeBoundary toks (i + 1) depth

hsCaseOfMsg : ParseDiagnosticKind
hsCaseOfMsg = HsCase

-- `case e` with `pattern => body` arms on the lines under it, as Scala spells a
-- match.  `case` is not reserved and the arms' lines continue the `case` line,
-- so the whole is read as one lambda whose first parameter is named `case`,
-- and the error that follows is about that lambda.  The evidence is the first
-- `=>` at bracket depth 0 of the logical line, with at least a scrutinee and a
-- pattern before it; the result is that arrow's index, or -1.
-- `caseArmsOnLaterLine` then holds it to an arrow on a later line than `case`,
-- which no parameter list of a lambda is written across.
caseArmArrow : Array Token -> Int -> Int -> Int -> Int
caseArmArrow toks i depth between
  | i >= arrayLength toks = 0 - 1
  | depth == 0 && peekTok toks i == TFatArrow =
    if between >= 2 then i else 0 - 1
  | depth == 0 && endsCaseLine (peekTok toks i) = 0 - 1
  | isBracketOpenTok (peekTok toks i) =
    caseArmArrow toks (i + 1) (depth + 1) (between + 1)
  | isBracketCloseTok (peekTok toks i) =
    if depth == 0 then
      0 - 1
    else
      caseArmArrow toks (i + 1) (depth - 1) (between + 1)
  | otherwise = caseArmArrow toks (i + 1) depth (between + 1)

-- A token that ends the logical line a `case` is on, or makes it a binding.
endsCaseLine : Token -> Bool
endsCaseLine t =
  isNewlineTok t || isEofTok t || isIndentTok t || isDedentTok t || isEqualTok t

caseArmsOnLaterLine : SourceIndex -> Array Token -> Array Int -> Int -> Bool
caseArmsOnLaterLine index toks offs caseIdx =
  let arrow = caseArmArrow toks (caseIdx + 1) 0 0
  arrow >= 0 && lineOfToken index offs caseIdx < lineOfToken index offs arrow

lineOfToken : SourceIndex -> Array Int -> Int -> Int
lineOfToken index offs i =
  match offsetToSourcePosition index (arrayGetUnsafe i offs)
    Some (line, _) => line
    None => 0 - 1

caseArmsMsg : String
caseArmsMsg =
  "Medaka has no `case`; write `match e` with indented `pattern => body` arms"

-- Backtick infix application (``x `f` y``) has been removed.  `TBacktickIdent`
-- is a sentinel with no remaining valid use, so its presence is always the
-- removed construct.  A pre-grammar token scan surfaces a located hint.
backtickInfixMsg : String
backtickInfixMsg = "Medaka has no infix backticks; write `f x y`"

-- `let rec … with …` mutual-recursion grouping has been removed: each
-- recursive binding is its own `let rec`.  `with` (TWith) has no live use in
-- the grammar, but OCaml's `match e with` also spells it, so a `with` is
-- classified by whether a `match` opened earlier on the same logical line.
-- The match flag is set at `TMatch` and cleared by any layout token.
matchWithMsg : ParseDiagnosticKind
matchWithMsg = MatchWith

-- `**` is two adjacent `TStar` tokens (the lexer has no power operator).
-- Adjacency is checked on source offsets, so `* *` and `(*)` are untouched.
starStarMsg : ParseDiagnosticKind
starStarMsg = NoPow

-- A Haskell operator Medaka spells another way, in a shape no grammar rule
-- accepts. `>>` wants an operand where `>>=` has `=`. A `!` in argument position
-- takes one atom (`derefArg` in the parser), so `xs !! i` is not `xs` applied to
-- a deref; a `!!` that begins an operand, as in `a + !!r`, is a deref of a deref
-- and no hit.
hsOperatorAt : Array Token -> Array Int -> Int -> Token -> Bool
hsOperatorAt toks offs i TBang =
  i > 0
    && endsAtomTok (peekTok toks (i - 1))
    && isBangTok (peekTok toks (i + 1))
    && arrayGetUnsafe (i + 1) offs == arrayGetUnsafe i offs + 1
hsOperatorAt toks offs i TRCompose =
  isEqualTok (peekTok toks (i + 1))
    && arrayGetUnsafe (i + 1) offs == arrayGetUnsafe i offs + 2
hsOperatorAt _ _ _ _ = False

hsOperatorMsg : Token -> ParseDiagnosticKind
hsOperatorMsg TRCompose = HsOperator ">>=" "andThen m f"
hsOperatorMsg _ = HsOperator "!!" "xs[i]"

isBangTok : Token -> Bool
isBangTok TBang = True
isBangTok _ = False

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

-- `for` is a plain identifier, so a `for <pattern> in …` loop is recognised only
-- when `for` starts a line and the same line continues with pattern tokens
-- (idents, `_`, tuple punctuation) and then `in`, with no `=` before it.
forLoopHeadTail : Array Token -> Int -> Bool -> Bool
forLoopHeadTail toks i sawPat
  | i >= arrayLength toks = False
  | isInTok (peekTok toks i) = sawPat
  | isForPatTok (peekTok toks i) = forLoopHeadTail toks (i + 1) True
  | otherwise = False

isForPatTok : Token -> Bool
isForPatTok (TIdent _) = True
isForPatTok TUnderscore = True
isForPatTok TComma = True
isForPatTok TLParen = True
isForPatTok TRParen = True
isForPatTok _ = False

forLoopMsg : ParseDiagnosticKind
forLoopMsg = ForeignKeyword "for"

-- A `with` inside braces is another language's record update; one outside them
-- is a removed `let rec` group.
withKind : Array Token -> Int -> ParseDiagnosticKind
withKind toks i = if inBraces (i - 1) 0 then ForeignForm "a copy of the record `r` with a field changed is written `{ r | field = value }`, with `|`" (Some ("with", "|")) else GenericParse letRecWithRemovedMsg
  where
    inBraces j depth
      | j < 0 || isLayoutTok (peekTok toks j) = False
      | isBracketCloseTok (peekTok toks j) = inBraces (j - 1) (depth + 1)
      | isLBraceTok (peekTok toks j) && depth == 0 = True
      | isBracketOpenTok (peekTok toks j) = inBraces (j - 1) (depth - 1)
      | otherwise = inBraces (j - 1) depth

letRecWithRemovedMsg : String
letRecWithRemovedMsg =
  "`let rec ... with` has been removed; define each binding as its own `let rec`"

-- Haskell type signature (`f :: T`) vs Medaka's single-colon `f : T`: `::` is
-- Medaka's CONS operator (`x :: xs`), a legitimate infix op that appears all
-- over real bodies/guards (`f = 1 :: [2,3]`, `f x | y :: z = …`) AND in match-
-- arm cons patterns (`x :: rest => …`), which sit right after the INDENT that
-- opens the match body — so "immediately after any INDENT" is NOT a safe
-- boundary (that regressed on exactly this shape). The only position that is
-- NEVER legal Medaka is a TOP-LEVEL decl-head ident (depth 0 — outside every
-- block) IMMEDIATELY followed by `::`: no valid grammar production puts `::`
-- right after a fresh top-level decl head. Discriminator: `depth == 0` AND
-- `boundary` (true at the very start of the stream, right after a NEWLINE
-- seen at depth 0, or right after a DEDENT that returns to depth 0 — i.e. the
-- position a new top-level decl can start) AND `TIdent` immediately followed
-- by `TCons`. `depth` is the same INDENT/DEDENT counter `scanForLetIn` uses.
hsSigMsg : ParseDiagnosticKind
hsSigMsg = HsSignature

-- ── Stage-2 foreign-syntax pre-scans (PARSE-ERROR-LOCATION-DESIGN §3) ─────────
-- Each mirrors the existing `/=`/`case…of`/`::` hints: a pure token scan that
-- fires ONLY on shapes that are never valid Medaka, returning the offending token
-- index so the located `ParseError` dodges the `1:0` collapse.  The risk is a
-- false positive on VALID code (esp. records vs braces — see `braceBlockFrom`);
-- each rule's safety argument sits beside its helper or its `prescanTokHit` arm.

-- A bracket opener / closer (paren, bracket, brace) tracks nesting so a
-- scan only reasons about tokens at its own bracket level.
export
isBracketOpenTok : Token -> Bool
isBracketOpenTok TLParen = True
isBracketOpenTok TLBracket = True
isBracketOpenTok TLBracketTight = True
isBracketOpenTok TLBrace = True
isBracketOpenTok _ = False

export
isBracketCloseTok : Token -> Bool
isBracketCloseTok TRParen = True
isBracketCloseTok TRBracket = True
isBracketCloseTok TRBrace = True
isBracketCloseTok _ = False

-- `/* … */`: Medaka's block comments are `{- … -}` and its line comments `--`.
-- The lexer tags `/` `*` as two ordinary operator tokens (`TSlash`, `TStar`);
-- an adjacent `TSlash TStar` (`/*`) is NEVER valid Medaka — `/` is binary divide
-- and `*` has no prefix form, so `1 / *x` cannot parse.  Located at the `/`.
blockCommentMsg : ParseDiagnosticKind
blockCommentMsg = BlockComment

-- Brace-block `if` (`if cond { … } else { … }`) uses C-style bodies.
-- A top-level fat arrow may end a match guard or a lambda, so it is not
-- safe to infer that a preceding `if` needs a `then` past that boundary.
-- A `then` at the same bracket level also exempts record conditions, and an
-- `=` before the brace makes it an equation's body.
braceBlockFrom : Array Token -> Int -> Int -> Int -> Int
braceBlockFrom toks i depth cand
  | i >= arrayLength toks = if depth == 0 then cand else 0 - 1
  | (peekTok toks i == TThen || peekTok toks i == TFatArrow) && depth == 0 =
    0 - 1
  | peekTok toks i == TElse && depth == 0 = cand
  | peekTok toks i == TEqual && depth == 0 && cand < 0 = 0 - 1
  | (isNewlineTok (peekTok toks i) || isEofTok (peekTok toks i)) && depth == 0 =
    cand
  | isLBraceTok (peekTok toks i) && depth == 0 && cand < 0 =
    braceBlockFrom toks (i + 1) (depth + 1) i
  | isBracketOpenTok (peekTok toks i) =
    braceBlockFrom toks (i + 1) (depth + 1) cand
  | isBracketCloseTok (peekTok toks i) =
    braceBlockFrom toks (i + 1) (depth - 1) cand
  | otherwise = braceBlockFrom toks (i + 1) depth cand
braceBlockMsg : ParseDiagnosticKind
braceBlockMsg = BraceBlock

-- `for`/`while` loops and `def`/`function`-style headers: these lex as plain
-- `TIdent`s (`for`, `while`, `def` are NOT reserved).  A foreign loop/def is
-- recognised by a line that STARTS with one of these words and ENDS in a trailing
-- `:` (C/Python statement colon) with NO `=` on that line.  SAFETY: a valid decl
-- named `for`/`while`/`def` is a binding or function head — it ALWAYS has `=`
-- (`for = e`, `for x = e`), so `sawEq` excludes it; a valid TYPE SIGNATURE
-- (`for : Int`) has its type AFTER the colon, so the colon is not trailing
-- (`lastColon` is False at the line break).  A trailing `:` with no `=` is never
-- valid Medaka.  Located at the keyword.
isForeignKwTok : Token -> Bool
isForeignKwTok (TIdent "for") = True
isForeignKwTok (TIdent "while") = True
isForeignKwTok (TIdent "def") = True
isForeignKwTok (TIdent "elif") = True
isForeignKwTok (TIdent "class") = True
isForeignKwTok (TIdent "try") = True
isForeignKwTok (TIdent "except") = True
isForeignKwTok (TIdent "finally") = True
isForeignKwTok _ = False

lineTrailingColonNoEq : Array Token -> Int -> Int -> Bool -> Bool -> Bool
lineTrailingColonNoEq toks i depth lastColon sawEq
  | i >= arrayLength toks = lastColon && not sawEq
  | depth == 0
    && (isNewlineTok (peekTok toks i)
      || isEofTok (peekTok toks i)
      || isIndentTok (peekTok toks i)
      || isDedentTok (peekTok toks i)) = lastColon && not sawEq
  | isEqualTok (peekTok toks i) && depth == 0 =
    lineTrailingColonNoEq toks (i + 1) depth False True
  | isColonTok (peekTok toks i) && depth == 0 =
    lineTrailingColonNoEq toks (i + 1) depth True sawEq
  | isBracketOpenTok (peekTok toks i) =
    lineTrailingColonNoEq toks (i + 1) (depth + 1) False sawEq
  | isBracketCloseTok (peekTok toks i) =
    lineTrailingColonNoEq toks (i + 1) (depth - 1) False sawEq
  | otherwise = lineTrailingColonNoEq toks (i + 1) depth False sawEq

foreignKwMsg : Token -> ParseDiagnosticKind
foreignKwMsg token = ForeignKeyword (foreignKwName token)

-- A stray semicolon has its own hint; selection inspects the lexer kind.
semicolonMsg : ParseDiagnosticKind
semicolonMsg = Semicolon

foreignKwName : Token -> String
foreignKwName (TIdent word) = word
foreignKwName _ = "for"
-- First-hit index per pre-scan rule (-1 = not hit), filled by one walk over the
-- token stream.  `phWith` / `phMatchWith` split `with` by whether a `match`
-- opened earlier on the same logical line.
data PrescanHits = {
  phLex : Int,
  phBangEq : Int,
  phMut : Int,
  phRecord : Int,
  phCtxKw : Int,
  phFunction : Int,
  phInlineLet : Int,
  phCaseOf : Int,
  phCaseArms : Int,
  phBacktick : Int,
  phWith : Int,
  phMatchWith : Int,
  phStarStar : Int,
  phHsOperator : Int,
  phForLoop : Int,
  phHsSig : Int,
  phBlockComment : Int,
  phBraceBlock : Int,
  phForeignKw : Int,
}

prescanLexError : Array Token -> Int -> Option (Int, ParseDiagnosticKind)
prescanLexError toks i
  | i < 0 = None
  | otherwise = match peekTok toks i
    TLexError msg => Some (i, msg)
    _ => None

prescanNoHits : PrescanHits
prescanNoHits = PrescanHits {
  phLex = 0 - 1,
  phBangEq = 0 - 1,
  phMut = 0 - 1,
  phRecord = 0 - 1,
  phCtxKw = 0 - 1,
  phFunction = 0 - 1,
  phInlineLet = 0 - 1,
  phCaseOf = 0 - 1,
  phCaseArms = 0 - 1,
  phBacktick = 0 - 1,
  phWith = 0 - 1,
  phMatchWith = 0 - 1,
  phStarStar = 0 - 1,
  phHsOperator = 0 - 1,
  phForLoop = 0 - 1,
  phHsSig = 0 - 1,
  phBlockComment = 0 - 1,
  phBraceBlock = 0 - 1,
  phForeignKw = 0 - 1,
}

-- Rules keyed on the start of a logical line; `depth` is the INDENT nesting,
-- so the declaration-position rules fire only at depth 0.
prescanLineStart : Array Token ->
  Int ->
  Token ->
  Int ->
  PrescanHits ->
  PrescanHits
prescanLineStart toks i t depth h0 =
  let h1 =
    if depth == 0 && h0.phRecord < 0 && recordHeadIdx toks i >= 0 then
      { h0 | phRecord = recordHeadIdx toks i }
    else
      h0
  let h2 =
    if depth == 0
      && h1.phCtxKw < 0
      && isContextualKw t
      && isBinderTok (peekTok toks (i + 1)) then
      { h1 | phCtxKw = i }
    else
      h1
  let h3 =
    if h2.phForLoop < 0
      && t == TIdent "for"
      && forLoopHeadTail toks (i + 1) False then
      { h2 | phForLoop = i }
    else
      h2
  if h3.phForeignKw < 0
    && isForeignKwTok t
    && lineTrailingColonNoEq toks i 0 False False then
    { h3 | phForeignKw = i }
  else
    h3

-- Rules keyed on the token itself (or a short lookahead from it).  `sb` is the
-- top-level declaration boundary for the Haskell-signature rule and `im` says a
-- `match` opened earlier on this logical line.
--
-- Tokens that are always the removed construct, so presence alone is the hit:
-- `TBangEq` (`!=`; once `!` means Ref-dereference nothing in the negation family
-- is spelled with `!`, and the lexer tags it so it is located precisely rather
-- than split into `!` `=`), `TMut` (`let mut`: `mut` has no remaining valid use,
-- and the grammar's own fallback swallows the failed statement's error, so only
-- a pre-grammar hit gives a located message), `TFunction` (a point-free match is
-- `x => match x { … }`), `TBacktickIdent`.
prescanTokHit : Array Token ->
  Array Int ->
  Int ->
  Token ->
  Int ->
  Bool ->
  Bool ->
  PrescanHits ->
  PrescanHits
-- lint-disable-next-line rule-match-on-param -- the arms need all eight arguments; `t` is matched, not a parameter pattern
prescanTokHit toks offs i t depth sb im h = match t
  TLexError _ => if h.phLex < 0 then { h | phLex = i } else h
  TBangEq => if h.phBangEq < 0 then { h | phBangEq = i } else h
  TMut => if h.phMut < 0 then { h | phMut = i } else h
  TFunction => if h.phFunction < 0 then { h | phFunction = i } else h
  TBacktickIdent _ => if h.phBacktick < 0 then { h | phBacktick = i } else h
  TSlash =>
    if h.phBlockComment < 0 && isStarTok (peekTok toks (i + 1)) then
      { h | phBlockComment = i }
    else
      h
  TStar =>
    if h.phStarStar < 0
      && isStarTok (peekTok toks (i + 1))
      && arrayGetUnsafe (i + 1) offs == arrayGetUnsafe i offs + 1 then
      { h | phStarStar = i }
    else
      h
  TBang => prescanHsOperator toks offs i t h
  TRCompose => prescanHsOperator toks offs i t h
  TWith =>
    if im then
      if h.phMatchWith < 0 then { h | phMatchWith = i } else h
    else if h.phWith < 0 then
      { h | phWith = i }
    else
      h
  TIf =>
    if h.phBraceBlock < 0 && braceBlockFrom toks (i + 1) 0 (0 - 1) >= 0 then
      { h | phBraceBlock = braceBlockFrom toks (i + 1) 0 (0 - 1) }
    else
      h
  TThen => prescanInlineLet toks i h
  TElse => prescanInlineLet toks i h
  TIdent s => prescanIdentHit toks i s depth sb h
  _ => h

prescanHsOperator : Array Token ->
  Array Int ->
  Int ->
  Token ->
  PrescanHits ->
  PrescanHits
prescanHsOperator toks offs i t h =
  if h.phHsOperator < 0 && hsOperatorAt toks offs i t then
    { h | phHsOperator = i }
  else
    h

prescanInlineLet : Array Token -> Int -> PrescanHits -> PrescanHits
prescanInlineLet toks i h =
  if h.phInlineLet < 0
    && isLetTok (peekTok toks (i + 1))
    && not (scanForLetIn toks (i + 2) 0) then
    { h | phInlineLet = i + 1 }
  else
    h

prescanIdentHit : Array Token ->
  Int ->
  String ->
  Int ->
  Bool ->
  PrescanHits ->
  PrescanHits
prescanIdentHit toks i s depth sb h0 =
  let h1 =
    if s == "case"
      && h0.phCaseOf < 0
      && caseHasOfBeforeBoundary toks (i + 1) 0 then
      { h0 | phCaseOf = i }
    else if s == "case"
      && h0.phCaseArms < 0
      && caseArmArrow toks (i + 1) 0 0 >= 0 then
      { h0 | phCaseArms = i }
    else
      h0
  if sb && depth == 0 && h1.phHsSig < 0 && isConsTok (peekTok toks (i + 1)) then
    { h1 | phHsSig = i + 1 }
  else
    h1

-- One walk over the token stream, recording each pre-scan rule's first hit.
-- `depth`, `ls` (line start), `sb` (signature boundary) and `im` (a `match`
-- opened on this line) are the states the rules share; a hit never changes them.
prescanWalk : Array Token ->
  Array Int ->
  Int ->
  Int ->
  Int ->
  Bool ->
  Bool ->
  Bool ->
  PrescanHits ->
  PrescanHits
prescanWalk toks offs n i0 depth0 ls0 sb0 im0 h0 = go i0 depth0 ls0 sb0 im0 h0
  where
    go i depth ls sb im h
      | i >= n = h
      | otherwise =
        let t = peekTok toks i
        let h1 = if ls then prescanLineStart toks i t depth h else h
        let h2 = prescanTokHit toks offs i t depth sb im h1
        match t
          TIndent => go (i + 1) (depth + 1) True False False h2
          TDedent => go (i + 1) (depth - 1) True (depth == 1) False h2
          TNewline => go (i + 1) depth True (depth == 0) False h2
          TMatch => go (i + 1) depth False False True h2
          TWith => go (i + 1) depth False False False h2
          _ => go (i + 1) depth False False im h2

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
-- after `from` has a literal for, or -1.
unopenedClose : Array Char -> Int -> Int -> Int -> Int
unopenedClose chars len hashes from = go from
  where
    go p
      | p >= len = 0 - 1
      | closesHashed chars len hashes p = p
      | opensHashed chars len hashes p = skip (p + 2 + hashes)
      | otherwise = go (p + 1)
    skip p
      | p >= len = 0 - 1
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
-- ended before `close` was written to end at, or -1: the first quote after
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
  Int
intendedClose chars len hashes offs ends errorAt open close = go close 8
  where
    go from tries =
      let stray = unopenedClose chars len hashes from
      let next = stray + 1 + hashes
      let inCode =
        if stray >= errorAt then
          not (onCommentLine chars stray)
        else
          inToken offs ends stray
      if stray < 0 || tries <= 0 then
        0 - 1
      else if inCode && lexesWithout chars len open next then
        stray
      else
        go next (tries - 1)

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
  else
    let stray =
      intendedClose chars len hashes scan.rsOffs ends errorAt open close
    let signed =
      held
        || not (endsUse chars len close)
        || endsUse chars len (stray + 1 + hashes)
    if stray >= 0 && signed then
      Some EarlyEnd { hashes, open, close, stray }
    else
      None

-- The raw string of a stream that ended early: the first whose text holds an
-- opening of its own count, else the last before the stream's first lex
-- error, at token `firstError`.
earlyEndIn : RawScan -> Array Int -> Int -> Int -> Option EarlyEnd
earlyEndIn scan ends firstError errorAt = match holder 0
  Some found => Some found
  None =>
    let last = lastHashed (firstError - 1)
    if last < 0 then None else early False last
  where
    early needsOpener i = earlyEndOf scan ends errorAt needsOpener i
    holder i
      | i >= arrayLength scan.rsToks = None
      | otherwise = match early True i
        Some found => Some found
        None => holder (i + 1)
    lastHashed i
      | i < 0 = 0 - 1
      | hashesOfToken scan i > 0 = i
      | otherwise = lastHashed (i - 1)

-- For a source that did not parse, the hashed raw string that ended before
-- its writer meant it to, because its text holds a quote followed by its
-- count of hashes: what follows such a string is read as code, so the first
-- error of that code is far from its cause. The diagnostic is at the quote
-- and hashes the string ended at. The ends of the tokens are asked for only
-- when one of them is a hashed raw string.
export
rawStringEndedEarly : String ->
  (Unit -> SourceIndex) ->
  Array Token ->
  Array Int ->
  (Unit -> Array Int) ->
  Option ParseDiagnostic
rawStringEndedEarly src index toks offs ends =
  let chars = stringToChars src
  let scan = RawScan {
    rsChars = chars,
    rsLen = arrayLength chars,
    rsToks = toks,
    rsOffs = offs,
  }
  if hashedFrom scan 0 then earlyEndDiagnostic scan index (ends ()) else None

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

-- The pre-scans of `prescanRules`, and over any diagnostic of theirs the
-- report of a raw string that ended early.
-- Exported so `medaka fmt` can run the same pre-scans without the separate
-- grammar pass of `parseResultWith` (see `formatSourceChecked`).
export
prescanDiagnostic : String ->
  (Unit -> SourceIndex) ->
  Array Token ->
  Array Int ->
  (Unit -> Array Int) ->
  Int ->
  Option ParseDiagnostic
prescanDiagnostic src index toks offs ends srcLen =
  map
    (found => optionOr found (rawStringEndedEarly src index toks offs ends))
    (prescanRules index toks offs ends srcLen)

-- The removed-construct and lex-error pre-scans over an ALREADY-tokenized
-- stream, in the order the diagnostics take precedence: the first one that
-- fires is the error.  `None` means no pre-scan fired and the grammar decides.
prescanRules : (Unit -> SourceIndex) ->
  Array Token ->
  Array Int ->
  (Unit -> Array Int) ->
  Int ->
  Option ParseDiagnostic
prescanRules index toks offs ends srcLen =
  let hits =
    prescanWalk toks offs (arrayLength toks) 0 0 True True False prescanNoHits
  let beIdx = hits.phBangEq
  let lmIdx = hits.phMut
  let recIdx = hits.phRecord
  let ckIdx = hits.phCtxKw
  let fnIdx = hits.phFunction
  let ilIdx = hits.phInlineLet
  let coIdx = hits.phCaseOf
  let caIdx = hits.phCaseArms
  let btIdx = hits.phBacktick
  let wiIdx = hits.phWith
  let mwIdx = hits.phMatchWith
  let ssIdx = hits.phStarStar
  let forIdx = hits.phForLoop
  let sigIdx = hits.phHsSig
  let bcIdx = hits.phBlockComment
  let bbIdx = hits.phBraceBlock
  let fkwIdx = hits.phForeignKw
  match prescanLexError toks hits.phLex
    Some (leIdx, leMsg) =>
      let (at, said) = match leMsg
        UnexpectedCharacter ";" =>
          optionOr (leIdx, semicolonMsg) (foreignHead toks leIdx)
        _ => (leIdx, leMsg)
      Some (locateTokenDiagnostic index toks offs (ends ()) srcLen said at)
    None =>
      if beIdx >= 0 then
        Some
          (locateTokenDiagnostic index toks offs (ends ()) srcLen BadNeq beIdx)
      else if lmIdx >= 0 then
        Some
          (locateTokenDiagnostic
            index
            toks
            offs
            (ends ())
            srcLen
            (GenericParse letMutRemovedMsg)
            lmIdx)
      else if recIdx >= 0 then
        Some
          (locateTokenDiagnostic
            index
            toks
            offs
            (ends ())
            srcLen
            (GenericParse recordRemovedMsg)
            recIdx)
      else if ckIdx >= 0 then
        Some
          (locateTokenDiagnostic
            index
            toks
            offs
            (ends ())
            srcLen
            (ReservedKeyword (contextualKwName (peekTok toks ckIdx)))
            ckIdx)
      else if fnIdx >= 0 then
        Some
          (locateTokenDiagnostic
            index
            toks
            offs
            (ends ())
            srcLen
            (functionKind toks fnIdx)
            fnIdx)
      else if ilIdx >= 0 then
        Some
          (locateTokenDiagnostic
            index
            toks
            offs
            (ends ())
            srcLen
            (GenericParse inlineLetMissingInMsg)
            ilIdx)
      else if coIdx >= 0 then
        Some
          (locateTokenDiagnostic
            index
            toks
            offs
            (ends ())
            srcLen
            hsCaseOfMsg
            coIdx)
      else if caIdx >= 0 && caseArmsOnLaterLine (index ()) toks offs caIdx then
        Some
          (locateTokenDiagnostic
            index
            toks
            offs
            (ends ())
            srcLen
            (GenericParse caseArmsMsg)
            caIdx)
      else if btIdx >= 0 then
        Some
          (locateTokenDiagnostic
            index
            toks
            offs
            (ends ())
            srcLen
            (GenericParse backtickInfixMsg)
            btIdx)
      else if mwIdx >= 0 then
        Some
          (locateTokenDiagnostic
            index
            toks
            offs
            (ends ())
            srcLen
            matchWithMsg
            mwIdx)
      else if wiIdx >= 0 then
        Some
          (locateTokenDiagnostic
            index
            toks
            offs
            (ends ())
            srcLen
            (withKind toks wiIdx)
            wiIdx)
      else if bcIdx >= 0 then
        -- Before the `**` hint: a `/**` or `(**` comment opener lexes as a
        -- `**` token, and the comment diagnosis is the true one.
        Some
          (locateTokenDiagnostic
            index
            toks
            offs
            (ends ())
            srcLen
            blockCommentMsg
            bcIdx)
      else if ssIdx >= 0 then
        Some
          (locateTokenDiagnostic
            index
            toks
            offs
            (ends ())
            srcLen
            starStarMsg
            ssIdx)
      else if hits.phHsOperator >= 0 then
        Some
          (locateTokenDiagnostic
            index
            toks
            offs
            (ends ())
            srcLen
            (hsOperatorMsg (peekTok toks hits.phHsOperator))
            hits.phHsOperator)
      else if sigIdx >= 0 then
        Some
          (locateTokenDiagnostic
            index
            toks
            offs
            (ends ())
            srcLen
            hsSigMsg
            sigIdx)
      else if bbIdx >= 0 then
        Some
          (locateTokenDiagnostic
            index
            toks
            offs
            (ends ())
            srcLen
            braceBlockMsg
            bbIdx)
      else if fkwIdx >= 0 then
        Some
          (locateTokenDiagnostic
            index
            toks
            offs
            (ends ())
            srcLen
            (foreignKwMsg (peekTok toks fkwIdx))
            fkwIdx)
      else if forIdx >= 0 then
        Some
          (locateTokenDiagnostic
            index
            toks
            offs
            (ends ())
            srcLen
            forLoopMsg
            forIdx)
      else
        None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "Token" true) (mem "peekTok" false) (mem "isColonTok" false) (mem "isConsTok" false) (mem "isDedentTok" false) (mem "isEofTok" false) (mem "isEqualTok" false) (mem "isExportTok" false) (mem "isImplTok" false) (mem "isInTok" false) (mem "isIndentTok" false) (mem "isLBraceTok" false) (mem "isLetTok" false) (mem "isNewlineTok" false) (mem "isOfTok" false) (mem "isPipeTok" false) (mem "isPublicTok" false) (mem "isRBraceTok" false) (mem "isStarTok" false) (mem "isTUpperTok" false) (mem "isLayoutTok" false))))
(DUse false (UseGroup ("frontend" "parse_foreign") ((mem "foreignHead" false))))
(DUse false (UseGroup ("frontend" "parse_locate") ((mem "locateTokenDiagnostic" false))))
(DUse false (UseGroup ("frontend" "lex_literal") ((mem "copyCharRange" false) (mem "hashRun" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenize" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "ParseDiagnosticKind" true) (mem "locateParseProblem" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "offsetToLineColFast" false) (mem "offsetToSourcePosition" false))))
(DData Private "HintInput" () ((variant "HintInput" (ConNamed (field "hintTokens" (TyApp (TyCon "Array") (TyCon "Token"))) (field "hintOffsets" (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "hintLines" (TyApp (TyCon "Array") (TyCon "Int")))))) ())
(DData Private "HintEnv" () ((variant "HintEnv" (ConNamed (field "hintInput" (TyCon "HintInput")) (field "hintAnchor" (TyCon "Int")) (field "hintColumn" (TyCon "Int"))))) ())
(DData Private "IslandEvidence" () ((variant "NoIsland" (ConPos)) (variant "IslandNoArrow" (ConPos)) (variant "IslandArrow" (ConPos))) ())
(DTypeSig true "matchContinuationHint" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind"))))))))
(DFunDef false "matchContinuationHint" ((PVar "toks") (PVar "offs") (PVar "lines") (PVar "matchPos") (PVar "armPos")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "lines")) (ELit (LInt 0))) (EBinOp "<" (EVar "matchPos") (ELit (LInt 0)))) (EBinOp "<" (EVar "armPos") (ELit (LInt 0)))) (EBinOp ">=" (EVar "matchPos") (EApp (EVar "arrayLength") (EVar "offs")))) (EBinOp ">=" (EVar "armPos") (EApp (EVar "arrayLength") (EVar "offs")))) (EVar "None") (EBlock (DoLet false false (PTuple (PVar "line") (PVar "matchCol")) (EApp (EApp (EVar "offsetToLineColFast") (EVar "lines")) (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "matchPos")) (EVar "offs"))))) (DoLet false false (PVar "lineStart") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "lines"))) (DoLet false false (PVar "input") (ERecordCreate "HintInput" ((fa "hintTokens" (EVar "toks")) (fa "hintOffsets" (EVar "offs")) (fa "hintLines" (EVar "lines"))))) (DoLet false false (PTuple (PVar "header") (PVar "left")) (EApp (EApp (EApp (EApp (EVar "matchHeaderStart") (EVar "input")) (EVar "lineStart")) (EVar "matchPos")) (ELit (LInt 4088)))) (DoLet false false (PVar "anchor") (EApp (EApp (EApp (EApp (EVar "matchHeaderAnchor") (EVar "input")) (EVar "header")) (EVar "matchPos")) (EVar "matchCol"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EVar "anchor")) (ELam ((PVar "col")) (EApp (EApp (EApp (EApp (EVar "matchCandidate") (EVar "input")) (EVar "armPos")) (EVar "col")) (EVar "left"))))))))
(DTypeSig true "rawLiteralAfterDot" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "rawLiteralAfterDot" ((PVar "src") (PVar "toks") (PVar "offs") (PVar "pos")) (EMatch (EApp (EApp (EApp (EApp (EVar "rawLiteralAt") (EVar "src")) (EVar "toks")) (EVar "offs")) (EVar "pos")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "rawLiteralAt") (EVar "src")) (EVar "toks")) (EVar "offs")) (EBinOp "-" (EVar "pos") (ELit (LInt 1))))) (arm (PVar "found") () (EVar "found"))))
(DTypeSig false "rawLiteralAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "rawLiteralAt" ((PVar "src") (PVar "toks") (PVar "offs") (PVar "pos")) (EIf (EBinOp "||" (EBinOp "<" (EVar "pos") (ELit (LInt 0))) (EBinOp ">=" (EBinOp "+" (EVar "pos") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EVar "offs")))) (EVar "None") (EMatch (ETuple (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (arm (PTuple (PCon "TDot") (PCon "TString" PWild)) () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "offs"))) (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "src"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "at") (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "pos")) (EVar "offs")) (ELit (LInt 1)))) (EBinOp "<" (EVar "at") (EApp (EVar "arrayLength") (EVar "chars")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EVar "chars")) (ELit (LChar "r")))) (EApp (EVar "Some") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "None"))))) (arm PWild () (EVar "None")))))
(DTypeSig false "matchHeaderStart" (TyFun (TyCon "HintInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "matchHeaderStart" ((PVar "input") (PVar "start") (PVar "i0") (PVar "left0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "left")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "left") (ELit (LInt 0))) (EBinOp "<=" (EVar "i") (ELit (LInt 0)))) (ETuple (EVar "i") (EVar "left")) (EIf (EBinOp ">=" (EBinOp "-" (EVar "i") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EFieldAccess (EVar "input") "hintOffsets"))) (ETuple (EVar "i") (ELit (LInt 0))) (EIf (EBinOp "<" (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EFieldAccess (EVar "input") "hintOffsets"))) (EVar "start")) (ETuple (EVar "i") (EVar "left")) (EIf (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (ETuple (EVar "i") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "left0"))))
(DTypeSig false "matchHeaderAnchor" (TyFun (TyCon "HintInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "matchHeaderAnchor" ((PVar "input") (PVar "header") (PVar "matchPos") (PVar "matchCol")) (EIf (EBinOp "==" (EVar "header") (EVar "matchPos")) (EApp (EVar "Some") (EVar "matchCol")) (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EVar "header")) (arm (PCon "TLet") () (EApp (EApp (EApp (EVar "matchHeaderBinding") (EVar "input")) (EBinOp "+" (EVar "header") (ELit (LInt 1)))) (EVar "matchPos"))) (arm PWild () (EVar "None")))))
(DTypeSig false "matchHeaderBinding" (TyFun (TyCon "HintInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "matchHeaderBinding" ((PVar "input") (PVar "i") (PVar "matchPos")) (EBlock (DoLet false false (PVar "namePos") (EIf (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EVar "i")) (EVar "TRec")) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "i"))) (DoExpr (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EVar "namePos")) (arm (PCon "TIdent" PWild) () (EIf (EBinOp "&&" (EBinOp "==" (EBinOp "+" (EVar "namePos") (ELit (LInt 2))) (EVar "matchPos")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EBinOp "+" (EVar "namePos") (ELit (LInt 1)))) (EVar "TEqual"))) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "namePos")) (EFieldAccess (EVar "input") "hintOffsets")) (EVar "fst")) (EApp (EVar "offsetToLineColFast") (EFieldAccess (EVar "input") "hintLines"))) (EVar "snd")) (EVar "Some")) (EVar "None"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "matchCandidate" (TyFun (TyCon "HintInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind")))))))
(DFunDef false "matchCandidate" ((PVar "input") (PVar "i") (PVar "anchor") (PVar "left")) (EBlock (DoLet false false (PTuple PWild (PVar "col")) (EApp (EApp (EVar "offsetToLineColFast") (EFieldAccess (EVar "input") "hintLines")) (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "input") "hintOffsets"))))) (DoLet false false (PVar "env") (ERecordCreate "HintEnv" ((fa "hintInput" (EVar "input")) (fa "hintAnchor" (EVar "anchor")) (fa "hintColumn" (EVar "col"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EVar "i")) (EVar "left")) (EListLit)) (ELit (LInt 0))) (EVar "NoIsland")))))
(DTypeSig false "matchCandidateGo" (TyFun (TyCon "HintEnv") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "IslandEvidence") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind")))))))))
(DFunDef false "matchCandidateGo" ((PVar "env") (PVar "i") (PVar "left") (PVar "stack") (PVar "depth") (PVar "evidence")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "left") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EFieldAccess (EVar "env") "hintInput") "hintTokens")))) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "raw") (EApp (EApp (EVar "peekTok") (EFieldAccess (EFieldAccess (EVar "env") "hintInput") "hintTokens")) (EVar "i"))) (DoLet false false (PVar "t") (EIf (EBinOp "==" (EVar "raw") (EVar "TLBracketTight")) (EVar "TLBracket") (EVar "raw"))) (DoExpr (EMatch (ETuple (EVar "stack") (EVar "t")) (arm (PTuple (PList) (PCon "TDedent")) () (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EMatch (EVar "evidence") (arm (PCon "IslandArrow") () (EVar "True")) (arm PWild () (EVar "False")))) (EApp (EApp (EApp (EVar "matchFollowing") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "None"))) (arm (PTuple (PList) (PCon "TLParen")) () (EBlock (DoLet false false (PVar "next") (EMatch (EVar "evidence") (arm (PCon "NoIsland") () (EVar "IslandNoArrow")) (arm PWild () (EVar "evidence")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EListLit (EVar "TRParen"))) (EVar "depth")) (EVar "next"))))) (arm (PTuple (PList) (PCon "TNewline")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EListLit)) (EVar "depth")) (EVar "evidence"))) (arm (PTuple (PList) PWild) () (EVar "None")) (arm (PTuple PWild (PCon "TEof")) () (EVar "None")) (arm (PTuple PWild (PCon "TLexError" PWild)) () (EVar "None")) (arm (PTuple PWild (PCon "TLArray")) () (EVar "None")) (arm (PTuple PWild (PCon "TRArray")) () (EVar "None")) (arm (PTuple PWild (PCon "TDotLBrace")) () (EVar "None")) (arm (PTuple PWild (PCon "TIndent")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "stack")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "evidence"))) (arm (PTuple PWild (PCon "TDedent")) () (EIf (EBinOp "<=" (EVar "depth") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "stack")) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "evidence")))) (arm (PTuple PWild (PCon "TLParen")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBinOp "::" (EVar "TRParen") (EVar "stack"))) (EVar "depth")) (EVar "evidence"))) (arm (PTuple PWild (PCon "TLBracket")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBinOp "::" (EVar "TRBracket") (EVar "stack"))) (EVar "depth")) (EVar "evidence"))) (arm (PTuple PWild (PCon "TLBrace")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBinOp "::" (EVar "TRBrace") (EVar "stack"))) (EVar "depth")) (EVar "evidence"))) (arm (PTuple (PCons (PVar "top") (PVar "rest")) PWild) ((GBool (EApp (EVar "isBracketCloseTok") (EVar "t")))) (EIf (EBinOp "==" (EVar "top") (EVar "t")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "rest")) (EVar "depth")) (EVar "evidence")) (EVar "None"))) (arm (PTuple PWild PWild) () (EBlock (DoLet false false (PVar "next") (EIf (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "TFatArrow")) (EBinOp "==" (EVar "t") (EVar "TArrow"))) (EVar "IslandArrow") (EVar "evidence"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "stack")) (EVar "depth")) (EVar "next")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "matchFollowing" (TyFun (TyCon "HintEnv") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "matchFollowing" ((PVar "env") (PVar "i") (PVar "left")) (EBlock (DoLet false false (PVar "input") (EFieldAccess (EVar "env") "hintInput")) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<=" (EVar "left") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "input") "hintTokens")))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "input") "hintOffsets")))) (EVar "None") (EIf (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EVar "i")) (EVar "TNewline")) (EApp (EApp (EApp (EVar "matchFollowing") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBlock (DoLet false false (PTuple PWild (PVar "nextCol")) (EApp (EApp (EVar "offsetToLineColFast") (EFieldAccess (EVar "input") "hintLines")) (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "input") "hintOffsets"))))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<=" (EVar "nextCol") (EFieldAccess (EVar "env") "hintAnchor")) (EBinOp ">=" (EVar "nextCol") (EFieldAccess (EVar "env") "hintColumn"))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EVar "i")) (EVar "TFatArrow"))) (EVar "None") (EApp (EApp (EApp (EApp (EVar "matchFollowingGo") (EFieldAccess (EVar "input") "hintTokens")) (EVar "i")) (EVar "left")) (EListLit))))))))))
(DTypeSig false "matchFollowingGo" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind")))))))
(DFunDef false "matchFollowingGo" ((PVar "toks") (PVar "i") (PVar "left") (PVar "stack")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "left") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks")))) (EVar "None") (EBlock (DoLet false false (PVar "raw") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (DoLet false false (PVar "t") (EIf (EBinOp "==" (EVar "raw") (EVar "TLBracketTight")) (EVar "TLBracket") (EVar "raw"))) (DoExpr (EMatch (ETuple (EVar "stack") (EVar "t")) (arm (PTuple (PList) (PCon "TFatArrow")) () (EApp (EVar "Some") (EVar "MatchContinuationHint"))) (arm (PTuple (PList) (PCon "TEqual")) () (EVar "None")) (arm (PTuple (PList) (PCon "TLArrow")) () (EVar "None")) (arm (PTuple (PList) (PCon "TArrow")) () (EVar "None")) (arm (PTuple (PList) (PCon "TNewline")) () (EVar "None")) (arm (PTuple (PList) (PCon "TDedent")) () (EVar "None")) (arm (PTuple (PList) (PCon "TIndent")) () (EVar "None")) (arm (PTuple PWild (PCon "TEof")) () (EVar "None")) (arm (PTuple PWild (PCon "TLexError" PWild)) () (EVar "None")) (arm (PTuple PWild (PCon "TLArray")) () (EVar "None")) (arm (PTuple PWild (PCon "TRArray")) () (EVar "None")) (arm (PTuple PWild (PCon "TDotLBrace")) () (EVar "None")) (arm (PTuple PWild (PCon "TLParen")) () (EApp (EApp (EApp (EApp (EVar "matchFollowingGo") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBinOp "::" (EVar "TRParen") (EVar "stack")))) (arm (PTuple PWild (PCon "TLBracket")) () (EApp (EApp (EApp (EApp (EVar "matchFollowingGo") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBinOp "::" (EVar "TRBracket") (EVar "stack")))) (arm (PTuple PWild (PCon "TLBrace")) () (EApp (EApp (EApp (EApp (EVar "matchFollowingGo") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBinOp "::" (EVar "TRBrace") (EVar "stack")))) (arm (PTuple (PCons (PVar "top") (PVar "rest")) PWild) ((GBool (EApp (EVar "isBracketCloseTok") (EVar "t")))) (EIf (EBinOp "==" (EVar "top") (EVar "t")) (EApp (EApp (EApp (EApp (EVar "matchFollowingGo") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "rest")) (EVar "None"))) (arm (PTuple (PList) PWild) ((GBool (EApp (EVar "isBracketCloseTok") (EVar "t")))) (EVar "None")) (arm (PTuple PWild PWild) () (EApp (EApp (EApp (EApp (EVar "matchFollowingGo") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "stack"))))))))
(DTypeSig true "letMutRemovedMsg" (TyCon "String"))
(DFunDef false "letMutRemovedMsg" () (ELit (LString "`let mut` has been removed; bindings are immutable, so use a `Ref` cell: `let x = Ref 0`, then `x := v` and `!x`")))
(DTypeSig false "recordRemovedMsg" (TyCon "String"))
(DFunDef false "recordRemovedMsg" () (ELit (LString "`record` is not a keyword; declare a record as `data X = { field : T }`")))
(DTypeSig false "functionRemovedMsg" (TyCon "String"))
(DFunDef false "functionRemovedMsg" () (ELit (LString "`function` is not a keyword; write `x => match x` with the arms indented below it")))
(DTypeSig false "functionKind" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "ParseDiagnosticKind"))))
(DFunDef false "functionKind" ((PVar "toks") (PVar "i")) (EMatch (ETuple (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (arm (PTuple (PCon "TIdent" PWild) (PCon "TLParen")) () (EApp (EVar "GenericParse") (ELit (LString "Medaka has no `function`; write `f x = ...`")))) (arm PWild () (EApp (EVar "GenericParse") (EVar "functionRemovedMsg")))))
(DTypeSig true "isLineEndTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isLineEndTok" ((PCon "TNewline")) (EVar "True"))
(DFunDef false "isLineEndTok" ((PCon "TIndent")) (EVar "True"))
(DFunDef false "isLineEndTok" ((PCon "TDedent")) (EVar "True"))
(DFunDef false "isLineEndTok" ((PCon "TEof")) (EVar "True"))
(DFunDef false "isLineEndTok" (PWild) (EVar "False"))
(DTypeSig false "braceHasBarAtTop" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "braceHasBarAtTop" ((PVar "toks") (PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "True") (EIf (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EVar "True") (EIf (EBinOp "&&" (EApp (EVar "isPipeTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "True") (EIf (EBinOp "&&" (EApp (EVar "isRBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "False") (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EVar "braceHasBarAtTop") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EVar "braceHasBarAtTop") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "braceHasBarAtTop") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig false "braceAfterEq" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "braceAfterEq" ((PVar "toks") (PVar "i")) (EIf (EApp (EVar "isLBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EBinOp "&&" (EApp (EVar "isLineEndTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "isLBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))))) (EBinOp "+" (EVar "i") (ELit (LInt 2))) (EIf (EVar "otherwise") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "lineIsRecordBody" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "lineIsRecordBody" ((PVar "toks") (PVar "i") (PVar "depth") (PVar "sawField")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "sawField") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isLineEndTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "sawField") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isEqualTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EBlock (DoLet false false (PVar "b") (EApp (EApp (EVar "braceAfterEq") (EVar "toks")) (EVar "i"))) (DoExpr (EIf (EBinOp "<" (EVar "b") (ELit (LInt 0))) (EVar "False") (EApp (EVar "not") (EApp (EApp (EApp (EVar "braceHasBarAtTop") (EVar "toks")) (EBinOp "+" (EVar "b") (ELit (LInt 1)))) (ELit (LInt 0))))))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isColonTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "True")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isLBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "braceHasBarAtTop") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0))))) (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "sawField")) (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "sawField")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "sawField")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))
(DTypeSig false "recordHeadIdx" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "recordHeadIdx" ((PVar "toks") (PVar "i")) (EIf (EBinOp "||" (EApp (EVar "isExportTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "isPublicTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EApp (EVar "recordHeadIdx") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EApp (EVar "TIdent") (ELit (LString "record")))) (EApp (EVar "isTUpperTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (ELit (LInt 0))) (EVar "False"))) (EVar "i") (EIf (EVar "otherwise") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "contextualKwName" (TyFun (TyCon "Token") (TyCon "String")))
(DFunDef false "contextualKwName" ((PCon "TLet")) (ELit (LString "let")))
(DFunDef false "contextualKwName" ((PCon "TRec")) (ELit (LString "rec")))
(DFunDef false "contextualKwName" ((PCon "TIf")) (ELit (LString "if")))
(DFunDef false "contextualKwName" ((PCon "TThen")) (ELit (LString "then")))
(DFunDef false "contextualKwName" ((PCon "TElse")) (ELit (LString "else")))
(DFunDef false "contextualKwName" (PWild) (ELit (LString "")))
(DTypeSig false "isContextualKw" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isContextualKw" ((PVar "t")) (EBinOp "/=" (EApp (EVar "contextualKwName") (EVar "t")) (ELit (LString ""))))
(DTypeSig false "isBinderTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isBinderTok" ((PCon "TEqual")) (EVar "True"))
(DFunDef false "isBinderTok" ((PCon "TColon")) (EVar "True"))
(DFunDef false "isBinderTok" (PWild) (EVar "False"))
(DTypeSig false "scanForLetIn" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "scanForLetIn" ((PVar "toks") (PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "False") (EIf (EBinOp "&&" (EApp (EVar "isInTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "True") (EIf (EApp (EVar "isIndentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EVar "scanForLetIn") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EApp (EVar "isDedentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "False") (EIf (EApp (EVar "isDedentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EVar "scanForLetIn") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EVar "False") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "scanForLetIn") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig false "inlineLetMissingInMsg" (TyCon "String"))
(DFunDef false "inlineLetMissingInMsg" () (ELit (LString "inline `let` requires `in`, as in `else let x = e in body`; for a multi-line body put `else` on its own line and indent the block")))
(DTypeSig false "caseHasOfBeforeBoundary" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "caseHasOfBeforeBoundary" ((PVar "toks") (PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "False") (EIf (EApp (EVar "isOfTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EVar "True") (EIf (EApp (EVar "isImplTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EVar "False") (EIf (EApp (EVar "isIndentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EVar "caseHasOfBeforeBoundary") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EApp (EVar "isDedentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "False") (EIf (EApp (EVar "isDedentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EVar "caseHasOfBeforeBoundary") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EVar "False") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "caseHasOfBeforeBoundary") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))
(DTypeSig false "hsCaseOfMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "hsCaseOfMsg" () (EVar "HsCase"))
(DTypeSig false "caseArmArrow" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "caseArmArrow" ((PVar "toks") (PVar "i") (PVar "depth") (PVar "between")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EVar "TFatArrow"))) (EIf (EBinOp ">=" (EVar "between") (ELit (LInt 2))) (EVar "i") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "endsCaseLine") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EApp (EVar "caseArmArrow") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EBinOp "+" (EVar "between") (ELit (LInt 1)))) (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "caseArmArrow") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EBinOp "+" (EVar "between") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "caseArmArrow") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EBinOp "+" (EVar "between") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "endsCaseLine" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "endsCaseLine" ((PVar "t")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isNewlineTok") (EVar "t")) (EApp (EVar "isEofTok") (EVar "t"))) (EApp (EVar "isIndentTok") (EVar "t"))) (EApp (EVar "isDedentTok") (EVar "t"))) (EApp (EVar "isEqualTok") (EVar "t"))))
(DTypeSig false "caseArmsOnLaterLine" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "caseArmsOnLaterLine" ((PVar "index") (PVar "toks") (PVar "offs") (PVar "caseIdx")) (EBlock (DoLet false false (PVar "arrow") (EApp (EApp (EApp (EApp (EVar "caseArmArrow") (EVar "toks")) (EBinOp "+" (EVar "caseIdx") (ELit (LInt 1)))) (ELit (LInt 0))) (ELit (LInt 0)))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "arrow") (ELit (LInt 0))) (EBinOp "<" (EApp (EApp (EApp (EVar "lineOfToken") (EVar "index")) (EVar "offs")) (EVar "caseIdx")) (EApp (EApp (EApp (EVar "lineOfToken") (EVar "index")) (EVar "offs")) (EVar "arrow")))))))
(DTypeSig false "lineOfToken" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lineOfToken" ((PVar "index") (PVar "offs") (PVar "i")) (EMatch (EApp (EApp (EVar "offsetToSourcePosition") (EVar "index")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "offs"))) (arm (PCon "Some" (PTuple (PVar "line") PWild)) () (EVar "line")) (arm (PCon "None") () (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))))
(DTypeSig false "caseArmsMsg" (TyCon "String"))
(DFunDef false "caseArmsMsg" () (ELit (LString "Medaka has no `case`; write `match e` with indented `pattern => body` arms")))
(DTypeSig false "backtickInfixMsg" (TyCon "String"))
(DFunDef false "backtickInfixMsg" () (ELit (LString "Medaka has no infix backticks; write `f x y`")))
(DTypeSig false "matchWithMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "matchWithMsg" () (EVar "MatchWith"))
(DTypeSig false "starStarMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "starStarMsg" () (EVar "NoPow"))
(DTypeSig false "hsOperatorAt" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyCon "Bool"))))))
(DFunDef false "hsOperatorAt" ((PVar "toks") (PVar "offs") (PVar "i") (PCon "TBang")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EApp (EVar "endsAtomTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "isBangTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "offs")) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "offs")) (ELit (LInt 1))))))
(DFunDef false "hsOperatorAt" ((PVar "toks") (PVar "offs") (PVar "i") (PCon "TRCompose")) (EBinOp "&&" (EApp (EVar "isEqualTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "offs")) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "offs")) (ELit (LInt 2))))))
(DFunDef false "hsOperatorAt" (PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "hsOperatorMsg" (TyFun (TyCon "Token") (TyCon "ParseDiagnosticKind")))
(DFunDef false "hsOperatorMsg" ((PCon "TRCompose")) (EApp (EApp (EVar "HsOperator") (ELit (LString ">>="))) (ELit (LString "andThen m f"))))
(DFunDef false "hsOperatorMsg" (PWild) (EApp (EApp (EVar "HsOperator") (ELit (LString "!!"))) (ELit (LString "xs[i]"))))
(DTypeSig false "isBangTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isBangTok" ((PCon "TBang")) (EVar "True"))
(DFunDef false "isBangTok" (PWild) (EVar "False"))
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
(DTypeSig false "forLoopHeadTail" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Bool")))))
(DFunDef false "forLoopHeadTail" ((PVar "toks") (PVar "i") (PVar "sawPat")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "False") (EIf (EApp (EVar "isInTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EVar "sawPat") (EIf (EApp (EVar "isForPatTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EVar "forLoopHeadTail") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "True")) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "isForPatTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isForPatTok" ((PCon "TIdent" PWild)) (EVar "True"))
(DFunDef false "isForPatTok" ((PCon "TUnderscore")) (EVar "True"))
(DFunDef false "isForPatTok" ((PCon "TComma")) (EVar "True"))
(DFunDef false "isForPatTok" ((PCon "TLParen")) (EVar "True"))
(DFunDef false "isForPatTok" ((PCon "TRParen")) (EVar "True"))
(DFunDef false "isForPatTok" (PWild) (EVar "False"))
(DTypeSig false "forLoopMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "forLoopMsg" () (EApp (EVar "ForeignKeyword") (ELit (LString "for"))))
(DTypeSig false "withKind" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "ParseDiagnosticKind"))))
(DFunDef false "withKind" ((PVar "toks") (PVar "i")) (ELetGroup ((lgb "inBraces" (clause ((PVar "j") (PVar "depth")) (EIf (EBinOp "||" (EBinOp "<" (EVar "j") (ELit (LInt 0))) (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j")))) (EVar "False") (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j"))) (EApp (EApp (EVar "inBraces") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EApp (EVar "isLBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "True") (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j"))) (EApp (EApp (EVar "inBraces") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "inBraces") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))) (EIf (EApp (EApp (EVar "inBraces") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0))) (EApp (EApp (EVar "ForeignForm") (ELit (LString "a copy of the record `r` with a field changed is written `{ r | field = value }`, with `|`"))) (EApp (EVar "Some") (ETuple (ELit (LString "with")) (ELit (LString "|"))))) (EApp (EVar "GenericParse") (EVar "letRecWithRemovedMsg")))))
(DTypeSig false "letRecWithRemovedMsg" (TyCon "String"))
(DFunDef false "letRecWithRemovedMsg" () (ELit (LString "`let rec ... with` has been removed; define each binding as its own `let rec`")))
(DTypeSig false "hsSigMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "hsSigMsg" () (EVar "HsSignature"))
(DTypeSig true "isBracketOpenTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isBracketOpenTok" ((PCon "TLParen")) (EVar "True"))
(DFunDef false "isBracketOpenTok" ((PCon "TLBracket")) (EVar "True"))
(DFunDef false "isBracketOpenTok" ((PCon "TLBracketTight")) (EVar "True"))
(DFunDef false "isBracketOpenTok" ((PCon "TLBrace")) (EVar "True"))
(DFunDef false "isBracketOpenTok" (PWild) (EVar "False"))
(DTypeSig true "isBracketCloseTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isBracketCloseTok" ((PCon "TRParen")) (EVar "True"))
(DFunDef false "isBracketCloseTok" ((PCon "TRBracket")) (EVar "True"))
(DFunDef false "isBracketCloseTok" ((PCon "TRBrace")) (EVar "True"))
(DFunDef false "isBracketCloseTok" (PWild) (EVar "False"))
(DTypeSig false "blockCommentMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "blockCommentMsg" () (EVar "BlockComment"))
(DTypeSig false "braceBlockFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "braceBlockFrom" ((PVar "toks") (PVar "i") (PVar "depth") (PVar "cand")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EVar "cand") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EVar "TThen")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EVar "TFatArrow"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EVar "TElse")) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "cand") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EVar "TEqual")) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EBinOp "<" (EVar "cand") (ELit (LInt 0)))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EIf (EBinOp "&&" (EBinOp "||" (EApp (EVar "isNewlineTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "cand") (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isLBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EBinOp "<" (EVar "cand") (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "braceBlockFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "i")) (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EApp (EVar "braceBlockFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "cand")) (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EApp (EVar "braceBlockFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "cand")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "braceBlockFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "cand")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))))
(DTypeSig false "braceBlockMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "braceBlockMsg" () (EVar "BraceBlock"))
(DTypeSig false "isForeignKwTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isForeignKwTok" ((PCon "TIdent" (PLit (LString "for")))) (EVar "True"))
(DFunDef false "isForeignKwTok" ((PCon "TIdent" (PLit (LString "while")))) (EVar "True"))
(DFunDef false "isForeignKwTok" ((PCon "TIdent" (PLit (LString "def")))) (EVar "True"))
(DFunDef false "isForeignKwTok" ((PCon "TIdent" (PLit (LString "elif")))) (EVar "True"))
(DFunDef false "isForeignKwTok" ((PCon "TIdent" (PLit (LString "class")))) (EVar "True"))
(DFunDef false "isForeignKwTok" ((PCon "TIdent" (PLit (LString "try")))) (EVar "True"))
(DFunDef false "isForeignKwTok" ((PCon "TIdent" (PLit (LString "except")))) (EVar "True"))
(DFunDef false "isForeignKwTok" ((PCon "TIdent" (PLit (LString "finally")))) (EVar "True"))
(DFunDef false "isForeignKwTok" (PWild) (EVar "False"))
(DTypeSig false "lineTrailingColonNoEq" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyCon "Bool")))))))
(DFunDef false "lineTrailingColonNoEq" ((PVar "toks") (PVar "i") (PVar "depth") (PVar "lastColon") (PVar "sawEq")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EBinOp "&&" (EVar "lastColon") (EApp (EVar "not") (EVar "sawEq"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isNewlineTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EVar "isIndentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EVar "isDedentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))))) (EBinOp "&&" (EVar "lastColon") (EApp (EVar "not") (EVar "sawEq"))) (EIf (EBinOp "&&" (EApp (EVar "isEqualTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EApp (EVar "lineTrailingColonNoEq") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "False")) (EVar "True")) (EIf (EBinOp "&&" (EApp (EVar "isColonTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EApp (EVar "lineTrailingColonNoEq") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "True")) (EVar "sawEq")) (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EApp (EApp (EVar "lineTrailingColonNoEq") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "False")) (EVar "sawEq")) (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EApp (EApp (EVar "lineTrailingColonNoEq") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "False")) (EVar "sawEq")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "lineTrailingColonNoEq") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "False")) (EVar "sawEq")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig false "foreignKwMsg" (TyFun (TyCon "Token") (TyCon "ParseDiagnosticKind")))
(DFunDef false "foreignKwMsg" ((PVar "token")) (EApp (EVar "ForeignKeyword") (EApp (EVar "foreignKwName") (EVar "token"))))
(DTypeSig false "semicolonMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "semicolonMsg" () (EVar "Semicolon"))
(DTypeSig false "foreignKwName" (TyFun (TyCon "Token") (TyCon "String")))
(DFunDef false "foreignKwName" ((PCon "TIdent" (PVar "word"))) (EVar "word"))
(DFunDef false "foreignKwName" (PWild) (ELit (LString "for")))
(DData Private "PrescanHits" () ((variant "PrescanHits" (ConNamed (field "phLex" (TyCon "Int")) (field "phBangEq" (TyCon "Int")) (field "phMut" (TyCon "Int")) (field "phRecord" (TyCon "Int")) (field "phCtxKw" (TyCon "Int")) (field "phFunction" (TyCon "Int")) (field "phInlineLet" (TyCon "Int")) (field "phCaseOf" (TyCon "Int")) (field "phCaseArms" (TyCon "Int")) (field "phBacktick" (TyCon "Int")) (field "phWith" (TyCon "Int")) (field "phMatchWith" (TyCon "Int")) (field "phStarStar" (TyCon "Int")) (field "phHsOperator" (TyCon "Int")) (field "phForLoop" (TyCon "Int")) (field "phHsSig" (TyCon "Int")) (field "phBlockComment" (TyCon "Int")) (field "phBraceBlock" (TyCon "Int")) (field "phForeignKw" (TyCon "Int"))))) ())
(DTypeSig false "prescanLexError" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "prescanLexError" ((PVar "toks") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TLexError" (PVar "msg")) () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "msg")))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "prescanNoHits" (TyCon "PrescanHits"))
(DFunDef false "prescanNoHits" () (ERecordCreate "PrescanHits" ((fa "phLex" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phBangEq" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phMut" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phRecord" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phCtxKw" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phFunction" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phInlineLet" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phCaseOf" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phCaseArms" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phBacktick" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phWith" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phMatchWith" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phStarStar" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phHsOperator" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phForLoop" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phHsSig" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phBlockComment" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phBraceBlock" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phForeignKw" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))))
(DTypeSig false "prescanLineStart" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyFun (TyCon "Int") (TyFun (TyCon "PrescanHits") (TyCon "PrescanHits")))))))
(DFunDef false "prescanLineStart" ((PVar "toks") (PVar "i") (PVar "t") (PVar "depth") (PVar "h0")) (EBlock (DoLet false false (PVar "h1") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "<" (EFieldAccess (EVar "h0") "phRecord") (ELit (LInt 0)))) (EBinOp ">=" (EApp (EApp (EVar "recordHeadIdx") (EVar "toks")) (EVar "i")) (ELit (LInt 0)))) (ERecordUpdate (EVar "h0") ((fa "phRecord" (EApp (EApp (EVar "recordHeadIdx") (EVar "toks")) (EVar "i"))))) (EVar "h0"))) (DoLet false false (PVar "h2") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "<" (EFieldAccess (EVar "h1") "phCtxKw") (ELit (LInt 0)))) (EApp (EVar "isContextualKw") (EVar "t"))) (EApp (EVar "isBinderTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ERecordUpdate (EVar "h1") ((fa "phCtxKw" (EVar "i")))) (EVar "h1"))) (DoLet false false (PVar "h3") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EFieldAccess (EVar "h2") "phForLoop") (ELit (LInt 0))) (EBinOp "==" (EVar "t") (EApp (EVar "TIdent") (ELit (LString "for"))))) (EApp (EApp (EApp (EVar "forLoopHeadTail") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "False"))) (ERecordUpdate (EVar "h2") ((fa "phForLoop" (EVar "i")))) (EVar "h2"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EFieldAccess (EVar "h3") "phForeignKw") (ELit (LInt 0))) (EApp (EVar "isForeignKwTok") (EVar "t"))) (EApp (EApp (EApp (EApp (EApp (EVar "lineTrailingColonNoEq") (EVar "toks")) (EVar "i")) (ELit (LInt 0))) (EVar "False")) (EVar "False"))) (ERecordUpdate (EVar "h3") ((fa "phForeignKw" (EVar "i")))) (EVar "h3")))))
(DTypeSig false "prescanTokHit" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "PrescanHits") (TyCon "PrescanHits"))))))))))
(DFunDef false "prescanTokHit" ((PVar "toks") (PVar "offs") (PVar "i") (PVar "t") (PVar "depth") (PVar "sb") (PVar "im") (PVar "h")) (EMatch (EVar "t") (arm (PCon "TLexError" PWild) () (EIf (EBinOp "<" (EFieldAccess (EVar "h") "phLex") (ELit (LInt 0))) (ERecordUpdate (EVar "h") ((fa "phLex" (EVar "i")))) (EVar "h"))) (arm (PCon "TBangEq") () (EIf (EBinOp "<" (EFieldAccess (EVar "h") "phBangEq") (ELit (LInt 0))) (ERecordUpdate (EVar "h") ((fa "phBangEq" (EVar "i")))) (EVar "h"))) (arm (PCon "TMut") () (EIf (EBinOp "<" (EFieldAccess (EVar "h") "phMut") (ELit (LInt 0))) (ERecordUpdate (EVar "h") ((fa "phMut" (EVar "i")))) (EVar "h"))) (arm (PCon "TFunction") () (EIf (EBinOp "<" (EFieldAccess (EVar "h") "phFunction") (ELit (LInt 0))) (ERecordUpdate (EVar "h") ((fa "phFunction" (EVar "i")))) (EVar "h"))) (arm (PCon "TBacktickIdent" PWild) () (EIf (EBinOp "<" (EFieldAccess (EVar "h") "phBacktick") (ELit (LInt 0))) (ERecordUpdate (EVar "h") ((fa "phBacktick" (EVar "i")))) (EVar "h"))) (arm (PCon "TSlash") () (EIf (EBinOp "&&" (EBinOp "<" (EFieldAccess (EVar "h") "phBlockComment") (ELit (LInt 0))) (EApp (EVar "isStarTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ERecordUpdate (EVar "h") ((fa "phBlockComment" (EVar "i")))) (EVar "h"))) (arm (PCon "TStar") () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EFieldAccess (EVar "h") "phStarStar") (ELit (LInt 0))) (EApp (EVar "isStarTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "offs")) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "offs")) (ELit (LInt 1))))) (ERecordUpdate (EVar "h") ((fa "phStarStar" (EVar "i")))) (EVar "h"))) (arm (PCon "TBang") () (EApp (EApp (EApp (EApp (EApp (EVar "prescanHsOperator") (EVar "toks")) (EVar "offs")) (EVar "i")) (EVar "t")) (EVar "h"))) (arm (PCon "TRCompose") () (EApp (EApp (EApp (EApp (EApp (EVar "prescanHsOperator") (EVar "toks")) (EVar "offs")) (EVar "i")) (EVar "t")) (EVar "h"))) (arm (PCon "TWith") () (EIf (EVar "im") (EIf (EBinOp "<" (EFieldAccess (EVar "h") "phMatchWith") (ELit (LInt 0))) (ERecordUpdate (EVar "h") ((fa "phMatchWith" (EVar "i")))) (EVar "h")) (EIf (EBinOp "<" (EFieldAccess (EVar "h") "phWith") (ELit (LInt 0))) (ERecordUpdate (EVar "h") ((fa "phWith" (EVar "i")))) (EVar "h")))) (arm (PCon "TIf") () (EIf (EBinOp "&&" (EBinOp "<" (EFieldAccess (EVar "h") "phBraceBlock") (ELit (LInt 0))) (EBinOp ">=" (EApp (EApp (EApp (EApp (EVar "braceBlockFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (ELit (LInt 0)))) (ERecordUpdate (EVar "h") ((fa "phBraceBlock" (EApp (EApp (EApp (EApp (EVar "braceBlockFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))))) (EVar "h"))) (arm (PCon "TThen") () (EApp (EApp (EApp (EVar "prescanInlineLet") (EVar "toks")) (EVar "i")) (EVar "h"))) (arm (PCon "TElse") () (EApp (EApp (EApp (EVar "prescanInlineLet") (EVar "toks")) (EVar "i")) (EVar "h"))) (arm (PCon "TIdent" (PVar "s")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prescanIdentHit") (EVar "toks")) (EVar "i")) (EVar "s")) (EVar "depth")) (EVar "sb")) (EVar "h"))) (arm PWild () (EVar "h"))))
(DTypeSig false "prescanHsOperator" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyFun (TyCon "PrescanHits") (TyCon "PrescanHits")))))))
(DFunDef false "prescanHsOperator" ((PVar "toks") (PVar "offs") (PVar "i") (PVar "t") (PVar "h")) (EIf (EBinOp "&&" (EBinOp "<" (EFieldAccess (EVar "h") "phHsOperator") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "hsOperatorAt") (EVar "toks")) (EVar "offs")) (EVar "i")) (EVar "t"))) (ERecordUpdate (EVar "h") ((fa "phHsOperator" (EVar "i")))) (EVar "h")))
(DTypeSig false "prescanInlineLet" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "PrescanHits") (TyCon "PrescanHits")))))
(DFunDef false "prescanInlineLet" ((PVar "toks") (PVar "i") (PVar "h")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EFieldAccess (EVar "h") "phInlineLet") (ELit (LInt 0))) (EApp (EVar "isLetTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "scanForLetIn") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (ELit (LInt 0))))) (ERecordUpdate (EVar "h") ((fa "phInlineLet" (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EVar "h")))
(DTypeSig false "prescanIdentHit" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "PrescanHits") (TyCon "PrescanHits"))))))))
(DFunDef false "prescanIdentHit" ((PVar "toks") (PVar "i") (PVar "s") (PVar "depth") (PVar "sb") (PVar "h0")) (EBlock (DoLet false false (PVar "h1") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "s") (ELit (LString "case"))) (EBinOp "<" (EFieldAccess (EVar "h0") "phCaseOf") (ELit (LInt 0)))) (EApp (EApp (EApp (EVar "caseHasOfBeforeBoundary") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0)))) (ERecordUpdate (EVar "h0") ((fa "phCaseOf" (EVar "i")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "s") (ELit (LString "case"))) (EBinOp "<" (EFieldAccess (EVar "h0") "phCaseArms") (ELit (LInt 0)))) (EBinOp ">=" (EApp (EApp (EApp (EApp (EVar "caseArmArrow") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (ERecordUpdate (EVar "h0") ((fa "phCaseArms" (EVar "i")))) (EVar "h0")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EVar "sb") (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EBinOp "<" (EFieldAccess (EVar "h1") "phHsSig") (ELit (LInt 0)))) (EApp (EVar "isConsTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ERecordUpdate (EVar "h1") ((fa "phHsSig" (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EVar "h1")))))
(DTypeSig false "prescanWalk" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "PrescanHits") (TyCon "PrescanHits")))))))))))
(DFunDef false "prescanWalk" ((PVar "toks") (PVar "offs") (PVar "n") (PVar "i0") (PVar "depth0") (PVar "ls0") (PVar "sb0") (PVar "im0") (PVar "h0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth") (PVar "ls") (PVar "sb") (PVar "im") (PVar "h")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "h") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (DoLet false false (PVar "h1") (EIf (EVar "ls") (EApp (EApp (EApp (EApp (EApp (EVar "prescanLineStart") (EVar "toks")) (EVar "i")) (EVar "t")) (EVar "depth")) (EVar "h")) (EVar "h"))) (DoLet false false (PVar "h2") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prescanTokHit") (EVar "toks")) (EVar "offs")) (EVar "i")) (EVar "t")) (EVar "depth")) (EVar "sb")) (EVar "im")) (EVar "h1"))) (DoExpr (EMatch (EVar "t") (arm (PCon "TIndent") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "True")) (EVar "False")) (EVar "False")) (EVar "h2"))) (arm (PCon "TDedent") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "True")) (EBinOp "==" (EVar "depth") (ELit (LInt 1)))) (EVar "False")) (EVar "h2"))) (arm (PCon "TNewline") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "True")) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "False")) (EVar "h2"))) (arm (PCon "TMatch") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "False")) (EVar "False")) (EVar "True")) (EVar "h2"))) (arm (PCon "TWith") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "False")) (EVar "False")) (EVar "False")) (EVar "h2"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "False")) (EVar "False")) (EVar "im")) (EVar "h2")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "i0")) (EVar "depth0")) (EVar "ls0")) (EVar "sb0")) (EVar "im0")) (EVar "h0"))))
(DTypeSig false "opensHashed" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "opensHashed" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EBinOp "+" (EVar "p") (EVar "hashes")) (ELit (LInt 1))) (EVar "len")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "p")) (EVar "chars")) (ELit (LChar "r")))) (EBinOp "==" (EApp (EApp (EApp (EVar "hashRun") (EVar "chars")) (EVar "len")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "hashes"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "+" (EVar "p") (ELit (LInt 1))) (EVar "hashes"))) (EVar "chars")) (ELit (LChar "\"")))))
(DTypeSig false "closesHashed" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "closesHashed" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "p") (ELit (LInt 0))) (EBinOp "<" (EVar "p") (EVar "len"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "p")) (EVar "chars")) (ELit (LChar "\"")))) (EBinOp ">=" (EApp (EApp (EApp (EVar "hashRun") (EVar "chars")) (EVar "len")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "hashes"))))
(DData Private "RawScan" () ((variant "RawScan" (ConNamed (field "rsChars" (TyApp (TyCon "Array") (TyCon "Char"))) (field "rsLen" (TyCon "Int")) (field "rsToks" (TyApp (TyCon "Array") (TyCon "Token"))) (field "rsOffs" (TyApp (TyCon "Array") (TyCon "Int")))))) ())
(DTypeSig false "hashesOfToken" (TyFun (TyCon "RawScan") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "hashesOfToken" ((PVar "scan") (PVar "i")) (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "scan") "rsToks")) (EVar "i")) (arm (PCon "TString" PWild) () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "scan") "rsOffs"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EVar "at") (EFieldAccess (EVar "scan") "rsLen")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EFieldAccess (EVar "scan") "rsChars")) (ELit (LChar "r")))) (EApp (EApp (EApp (EVar "hashRun") (EFieldAccess (EVar "scan") "rsChars")) (EFieldAccess (EVar "scan") "rsLen")) (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (ELit (LInt 0)))))) (arm PWild () (ELit (LInt 0)))))
(DTypeSig false "holdsOpener" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "holdsOpener" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "from") (PVar "to")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EIf (EBinOp ">=" (EVar "p") (EVar "to")) (EVar "False") (EIf (EApp (EApp (EApp (EApp (EVar "opensHashed") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "p")) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "from"))))
(DTypeSig false "unopenedClose" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "unopenedClose" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EIf (EBinOp ">=" (EVar "p") (EVar "len")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EIf (EApp (EApp (EApp (EApp (EVar "closesHashed") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "p")) (EVar "p") (EIf (EApp (EApp (EApp (EApp (EVar "opensHashed") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "p")) (EApp (EVar "skip") (EBinOp "+" (EBinOp "+" (EVar "p") (ELit (LInt 2))) (EVar "hashes"))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (lgb "skip" (clause ((PVar "p")) (EIf (EBinOp ">=" (EVar "p") (EVar "len")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EIf (EApp (EApp (EApp (EApp (EVar "closesHashed") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "p")) (EApp (EVar "go") (EBinOp "+" (EBinOp "+" (EVar "p") (ELit (LInt 1))) (EVar "hashes"))) (EIf (EVar "otherwise") (EApp (EVar "skip") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "from"))))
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
(DTypeSig false "intendedClose" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))))))
(DFunDef false "intendedClose" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "offs") (PVar "ends") (PVar "errorAt") (PVar "open") (PVar "close")) (ELetGroup ((lgb "go" (clause ((PVar "from") (PVar "tries")) (EBlock (DoLet false false (PVar "stray") (EApp (EApp (EApp (EApp (EVar "unopenedClose") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "from"))) (DoLet false false (PVar "next") (EBinOp "+" (EBinOp "+" (EVar "stray") (ELit (LInt 1))) (EVar "hashes"))) (DoLet false false (PVar "inCode") (EIf (EBinOp ">=" (EVar "stray") (EVar "errorAt")) (EApp (EVar "not") (EApp (EApp (EVar "onCommentLine") (EVar "chars")) (EVar "stray"))) (EApp (EApp (EApp (EVar "inToken") (EVar "offs")) (EVar "ends")) (EVar "stray")))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "stray") (ELit (LInt 0))) (EBinOp "<=" (EVar "tries") (ELit (LInt 0)))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EIf (EBinOp "&&" (EVar "inCode") (EApp (EApp (EApp (EApp (EVar "lexesWithout") (EVar "chars")) (EVar "len")) (EVar "open")) (EVar "next"))) (EVar "stray") (EApp (EApp (EVar "go") (EVar "next")) (EBinOp "-" (EVar "tries") (ELit (LInt 1))))))))))) (EApp (EApp (EVar "go") (EVar "close")) (ELit (LInt 8)))))
(DData Private "EarlyEnd" () ((variant "EarlyEnd" (ConNamed (field "hashes" (TyCon "Int")) (field "open" (TyCon "Int")) (field "close" (TyCon "Int")) (field "stray" (TyCon "Int"))))) ())
(DTypeSig false "earlyEndOf" (TyFun (TyCon "RawScan") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "EarlyEnd"))))))))
(DFunDef false "earlyEndOf" ((PVar "scan") (PVar "ends") (PVar "errorAt") (PVar "needsOpener") (PVar "i")) (EBlock (DoLet false false (PVar "chars") (EFieldAccess (EVar "scan") "rsChars")) (DoLet false false (PVar "len") (EFieldAccess (EVar "scan") "rsLen")) (DoLet false false (PVar "hashes") (EApp (EApp (EVar "hashesOfToken") (EVar "scan")) (EVar "i"))) (DoLet false false (PVar "open") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "scan") "rsOffs"))) (DoLet false false (PVar "close") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "ends"))) (DoLet false false (PVar "held") (EBinOp "&&" (EBinOp ">" (EVar "hashes") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EVar "holdsOpener") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EBinOp "+" (EBinOp "+" (EVar "open") (ELit (LInt 2))) (EVar "hashes"))) (EBinOp "-" (EBinOp "-" (EVar "close") (ELit (LInt 1))) (EVar "hashes"))))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "hashes") (ELit (LInt 0))) (EBinOp "&&" (EVar "needsOpener") (EApp (EVar "not") (EVar "held")))) (EVar "None") (EBlock (DoLet false false (PVar "stray") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "intendedClose") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EFieldAccess (EVar "scan") "rsOffs")) (EVar "ends")) (EVar "errorAt")) (EVar "open")) (EVar "close"))) (DoLet false false (PVar "signed") (EBinOp "||" (EBinOp "||" (EVar "held") (EApp (EVar "not") (EApp (EApp (EApp (EVar "endsUse") (EVar "chars")) (EVar "len")) (EVar "close")))) (EApp (EApp (EApp (EVar "endsUse") (EVar "chars")) (EVar "len")) (EBinOp "+" (EBinOp "+" (EVar "stray") (ELit (LInt 1))) (EVar "hashes"))))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "stray") (ELit (LInt 0))) (EVar "signed")) (EApp (EVar "Some") (ERecordCreate "EarlyEnd" ((fa "hashes" (EVar "hashes")) (fa "open" (EVar "open")) (fa "close" (EVar "close")) (fa "stray" (EVar "stray"))))) (EVar "None"))))))))
(DTypeSig false "earlyEndIn" (TyFun (TyCon "RawScan") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "EarlyEnd")))))))
(DFunDef false "earlyEndIn" ((PVar "scan") (PVar "ends") (PVar "firstError") (PVar "errorAt")) (ELetGroup ((lgb "early" (clause ((PVar "needsOpener") (PVar "i")) (EApp (EApp (EApp (EApp (EApp (EVar "earlyEndOf") (EVar "scan")) (EVar "ends")) (EVar "errorAt")) (EVar "needsOpener")) (EVar "i")))) (lgb "holder" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "scan") "rsToks"))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "early") (EVar "True")) (EVar "i")) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EVar "found"))) (arm (PCon "None") () (EApp (EVar "holder") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "lastHashed" (clause ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EIf (EBinOp ">" (EApp (EApp (EVar "hashesOfToken") (EVar "scan")) (EVar "i")) (ELit (LInt 0))) (EVar "i") (EIf (EVar "otherwise") (EApp (EVar "lastHashed") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EMatch (EApp (EVar "holder") (ELit (LInt 0))) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EVar "found"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "last") (EApp (EVar "lastHashed") (EBinOp "-" (EVar "firstError") (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "<" (EVar "last") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EVar "early") (EVar "False")) (EVar "last")))))))))
(DTypeSig true "rawStringEndedEarly" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Array") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "ParseDiagnostic"))))))))
(DFunDef false "rawStringEndedEarly" ((PVar "src") (PVar "index") (PVar "toks") (PVar "offs") (PVar "ends")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "src"))) (DoLet false false (PVar "scan") (ERecordCreate "RawScan" ((fa "rsChars" (EVar "chars")) (fa "rsLen" (EApp (EVar "arrayLength") (EVar "chars"))) (fa "rsToks" (EVar "toks")) (fa "rsOffs" (EVar "offs"))))) (DoExpr (EIf (EApp (EApp (EVar "hashedFrom") (EVar "scan")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "earlyEndDiagnostic") (EVar "scan")) (EVar "index")) (EApp (EVar "ends") (ELit LUnit))) (EVar "None")))))
(DTypeSig false "hashedFrom" (TyFun (TyCon "RawScan") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "hashedFrom" ((PVar "scan") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "scan") "rsToks"))) (EVar "False") (EIf (EBinOp ">" (EApp (EApp (EVar "hashesOfToken") (EVar "scan")) (EVar "i")) (ELit (LInt 0))) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "hashedFrom") (EVar "scan")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "earlyEndDiagnostic" (TyFun (TyCon "RawScan") (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "ParseDiagnostic"))))))
(DFunDef false "earlyEndDiagnostic" ((PVar "scan") (PVar "index") (PVar "ends")) (EBlock (DoLet false false (PVar "firstError") (EApp (EApp (EVar "lexErrorFrom") (EFieldAccess (EVar "scan") "rsToks")) (ELit (LInt 0)))) (DoLet false false (PVar "errorAt") (EIf (EBinOp "<" (EVar "firstError") (EApp (EVar "arrayLength") (EFieldAccess (EVar "scan") "rsToks"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "firstError")) (EFieldAccess (EVar "scan") "rsOffs")) (EFieldAccess (EVar "scan") "rsLen"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PRec "EarlyEnd" ((rf "hashes" None) (rf "open" None) (rf "close" None) (rf "stray" None)) false)) (EApp (EApp (EApp (EApp (EVar "locateParseProblem") (EApp (EVar "index") (ELit LUnit))) (EBinOp "-" (EBinOp "-" (EVar "close") (ELit (LInt 1))) (EVar "hashes"))) (EVar "close")) (EApp (EApp (EApp (EVar "RawStringEndsEarly") (EVar "hashes")) (EApp (EApp (EVar "lineOfOffset") (EApp (EVar "index") (ELit LUnit))) (EVar "open"))) (EApp (EApp (EVar "lineOfOffset") (EApp (EVar "index") (ELit LUnit))) (EVar "stray")))))) (EApp (EApp (EApp (EApp (EVar "earlyEndIn") (EVar "scan")) (EVar "ends")) (EVar "firstError")) (EVar "errorAt"))))))
(DTypeSig true "prescanDiagnostic" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Array") (TyCon "Int"))) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnostic")))))))))
(DFunDef false "prescanDiagnostic" ((PVar "src") (PVar "index") (PVar "toks") (PVar "offs") (PVar "ends") (PVar "srcLen")) (EApp (EApp (EVar "map") (ELam ((PVar "found")) (EApp (EApp (EVar "optionOr") (EVar "found")) (EApp (EApp (EApp (EApp (EApp (EVar "rawStringEndedEarly") (EVar "src")) (EVar "index")) (EVar "toks")) (EVar "offs")) (EVar "ends"))))) (EApp (EApp (EApp (EApp (EApp (EVar "prescanRules") (EVar "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (EVar "srcLen"))))
(DTypeSig false "prescanRules" (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Array") (TyCon "Int"))) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnostic"))))))))
(DFunDef false "prescanRules" ((PVar "index") (PVar "toks") (PVar "offs") (PVar "ends") (PVar "srcLen")) (EBlock (DoLet false false (PVar "hits") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prescanWalk") (EVar "toks")) (EVar "offs")) (EApp (EVar "arrayLength") (EVar "toks"))) (ELit (LInt 0))) (ELit (LInt 0))) (EVar "True")) (EVar "True")) (EVar "False")) (EVar "prescanNoHits"))) (DoLet false false (PVar "beIdx") (EFieldAccess (EVar "hits") "phBangEq")) (DoLet false false (PVar "lmIdx") (EFieldAccess (EVar "hits") "phMut")) (DoLet false false (PVar "recIdx") (EFieldAccess (EVar "hits") "phRecord")) (DoLet false false (PVar "ckIdx") (EFieldAccess (EVar "hits") "phCtxKw")) (DoLet false false (PVar "fnIdx") (EFieldAccess (EVar "hits") "phFunction")) (DoLet false false (PVar "ilIdx") (EFieldAccess (EVar "hits") "phInlineLet")) (DoLet false false (PVar "coIdx") (EFieldAccess (EVar "hits") "phCaseOf")) (DoLet false false (PVar "caIdx") (EFieldAccess (EVar "hits") "phCaseArms")) (DoLet false false (PVar "btIdx") (EFieldAccess (EVar "hits") "phBacktick")) (DoLet false false (PVar "wiIdx") (EFieldAccess (EVar "hits") "phWith")) (DoLet false false (PVar "mwIdx") (EFieldAccess (EVar "hits") "phMatchWith")) (DoLet false false (PVar "ssIdx") (EFieldAccess (EVar "hits") "phStarStar")) (DoLet false false (PVar "forIdx") (EFieldAccess (EVar "hits") "phForLoop")) (DoLet false false (PVar "sigIdx") (EFieldAccess (EVar "hits") "phHsSig")) (DoLet false false (PVar "bcIdx") (EFieldAccess (EVar "hits") "phBlockComment")) (DoLet false false (PVar "bbIdx") (EFieldAccess (EVar "hits") "phBraceBlock")) (DoLet false false (PVar "fkwIdx") (EFieldAccess (EVar "hits") "phForeignKw")) (DoExpr (EMatch (EApp (EApp (EVar "prescanLexError") (EVar "toks")) (EFieldAccess (EVar "hits") "phLex")) (arm (PCon "Some" (PTuple (PVar "leIdx") (PVar "leMsg"))) () (EBlock (DoLet false false (PTuple (PVar "at") (PVar "said")) (EMatch (EVar "leMsg") (arm (PCon "UnexpectedCharacter" (PLit (LString ";"))) () (EApp (EApp (EVar "optionOr") (ETuple (EVar "leIdx") (EVar "semicolonMsg"))) (EApp (EApp (EVar "foreignHead") (EVar "toks")) (EVar "leIdx")))) (arm PWild () (ETuple (EVar "leIdx") (EVar "leMsg"))))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "said")) (EVar "at")))))) (arm (PCon "None") () (EIf (EBinOp ">=" (EVar "beIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "BadNeq")) (EVar "beIdx"))) (EIf (EBinOp ">=" (EVar "lmIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EVar "GenericParse") (EVar "letMutRemovedMsg"))) (EVar "lmIdx"))) (EIf (EBinOp ">=" (EVar "recIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EVar "GenericParse") (EVar "recordRemovedMsg"))) (EVar "recIdx"))) (EIf (EBinOp ">=" (EVar "ckIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EVar "ReservedKeyword") (EApp (EVar "contextualKwName") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "ckIdx"))))) (EVar "ckIdx"))) (EIf (EBinOp ">=" (EVar "fnIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EApp (EVar "functionKind") (EVar "toks")) (EVar "fnIdx"))) (EVar "fnIdx"))) (EIf (EBinOp ">=" (EVar "ilIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EVar "GenericParse") (EVar "inlineLetMissingInMsg"))) (EVar "ilIdx"))) (EIf (EBinOp ">=" (EVar "coIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "hsCaseOfMsg")) (EVar "coIdx"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "caIdx") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "caseArmsOnLaterLine") (EApp (EVar "index") (ELit LUnit))) (EVar "toks")) (EVar "offs")) (EVar "caIdx"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EVar "GenericParse") (EVar "caseArmsMsg"))) (EVar "caIdx"))) (EIf (EBinOp ">=" (EVar "btIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EVar "GenericParse") (EVar "backtickInfixMsg"))) (EVar "btIdx"))) (EIf (EBinOp ">=" (EVar "mwIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "matchWithMsg")) (EVar "mwIdx"))) (EIf (EBinOp ">=" (EVar "wiIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EApp (EVar "withKind") (EVar "toks")) (EVar "wiIdx"))) (EVar "wiIdx"))) (EIf (EBinOp ">=" (EVar "bcIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "blockCommentMsg")) (EVar "bcIdx"))) (EIf (EBinOp ">=" (EVar "ssIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "starStarMsg")) (EVar "ssIdx"))) (EIf (EBinOp ">=" (EFieldAccess (EVar "hits") "phHsOperator") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EVar "hsOperatorMsg") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EFieldAccess (EVar "hits") "phHsOperator")))) (EFieldAccess (EVar "hits") "phHsOperator"))) (EIf (EBinOp ">=" (EVar "sigIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "hsSigMsg")) (EVar "sigIdx"))) (EIf (EBinOp ">=" (EVar "bbIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "braceBlockMsg")) (EVar "bbIdx"))) (EIf (EBinOp ">=" (EVar "fkwIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EVar "foreignKwMsg") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "fkwIdx")))) (EVar "fkwIdx"))) (EIf (EBinOp ">=" (EVar "forIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "forLoopMsg")) (EVar "forIdx"))) (EVar "None"))))))))))))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "Token" true) (mem "peekTok" false) (mem "isColonTok" false) (mem "isConsTok" false) (mem "isDedentTok" false) (mem "isEofTok" false) (mem "isEqualTok" false) (mem "isExportTok" false) (mem "isImplTok" false) (mem "isInTok" false) (mem "isIndentTok" false) (mem "isLBraceTok" false) (mem "isLetTok" false) (mem "isNewlineTok" false) (mem "isOfTok" false) (mem "isPipeTok" false) (mem "isPublicTok" false) (mem "isRBraceTok" false) (mem "isStarTok" false) (mem "isTUpperTok" false) (mem "isLayoutTok" false))))
(DUse false (UseGroup ("frontend" "parse_foreign") ((mem "foreignHead" false))))
(DUse false (UseGroup ("frontend" "parse_locate") ((mem "locateTokenDiagnostic" false))))
(DUse false (UseGroup ("frontend" "lex_literal") ((mem "copyCharRange" false) (mem "hashRun" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenize" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "ParseDiagnosticKind" true) (mem "locateParseProblem" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "offsetToLineColFast" false) (mem "offsetToSourcePosition" false))))
(DData Private "HintInput" () ((variant "HintInput" (ConNamed (field "hintTokens" (TyApp (TyCon "Array") (TyCon "Token"))) (field "hintOffsets" (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "hintLines" (TyApp (TyCon "Array") (TyCon "Int")))))) ())
(DData Private "HintEnv" () ((variant "HintEnv" (ConNamed (field "hintInput" (TyCon "HintInput")) (field "hintAnchor" (TyCon "Int")) (field "hintColumn" (TyCon "Int"))))) ())
(DData Private "IslandEvidence" () ((variant "NoIsland" (ConPos)) (variant "IslandNoArrow" (ConPos)) (variant "IslandArrow" (ConPos))) ())
(DTypeSig true "matchContinuationHint" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind"))))))))
(DFunDef false "matchContinuationHint" ((PVar "toks") (PVar "offs") (PVar "lines") (PVar "matchPos") (PVar "armPos")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "lines")) (ELit (LInt 0))) (EBinOp "<" (EVar "matchPos") (ELit (LInt 0)))) (EBinOp "<" (EVar "armPos") (ELit (LInt 0)))) (EBinOp ">=" (EVar "matchPos") (EApp (EVar "arrayLength") (EVar "offs")))) (EBinOp ">=" (EVar "armPos") (EApp (EVar "arrayLength") (EVar "offs")))) (EVar "None") (EBlock (DoLet false false (PTuple (PVar "line") (PVar "matchCol")) (EApp (EApp (EVar "offsetToLineColFast") (EVar "lines")) (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "matchPos")) (EVar "offs"))))) (DoLet false false (PVar "lineStart") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "lines"))) (DoLet false false (PVar "input") (ERecordCreate "HintInput" ((fa "hintTokens" (EVar "toks")) (fa "hintOffsets" (EVar "offs")) (fa "hintLines" (EVar "lines"))))) (DoLet false false (PTuple (PVar "header") (PVar "left")) (EApp (EApp (EApp (EApp (EVar "matchHeaderStart") (EVar "input")) (EVar "lineStart")) (EVar "matchPos")) (ELit (LInt 4088)))) (DoLet false false (PVar "anchor") (EApp (EApp (EApp (EApp (EVar "matchHeaderAnchor") (EVar "input")) (EVar "header")) (EVar "matchPos")) (EVar "matchCol"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EVar "anchor")) (ELam ((PVar "col")) (EApp (EApp (EApp (EApp (EVar "matchCandidate") (EVar "input")) (EVar "armPos")) (EVar "col")) (EVar "left"))))))))
(DTypeSig true "rawLiteralAfterDot" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "rawLiteralAfterDot" ((PVar "src") (PVar "toks") (PVar "offs") (PVar "pos")) (EMatch (EApp (EApp (EApp (EApp (EVar "rawLiteralAt") (EVar "src")) (EVar "toks")) (EVar "offs")) (EVar "pos")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "rawLiteralAt") (EVar "src")) (EVar "toks")) (EVar "offs")) (EBinOp "-" (EVar "pos") (ELit (LInt 1))))) (arm (PVar "found") () (EVar "found"))))
(DTypeSig false "rawLiteralAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "rawLiteralAt" ((PVar "src") (PVar "toks") (PVar "offs") (PVar "pos")) (EIf (EBinOp "||" (EBinOp "<" (EVar "pos") (ELit (LInt 0))) (EBinOp ">=" (EBinOp "+" (EVar "pos") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EVar "offs")))) (EVar "None") (EMatch (ETuple (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (arm (PTuple (PCon "TDot") (PCon "TString" PWild)) () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "offs"))) (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "src"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "at") (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "pos")) (EVar "offs")) (ELit (LInt 1)))) (EBinOp "<" (EVar "at") (EApp (EVar "arrayLength") (EVar "chars")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EVar "chars")) (ELit (LChar "r")))) (EApp (EVar "Some") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "None"))))) (arm PWild () (EVar "None")))))
(DTypeSig false "matchHeaderStart" (TyFun (TyCon "HintInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "matchHeaderStart" ((PVar "input") (PVar "start") (PVar "i0") (PVar "left0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "left")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "left") (ELit (LInt 0))) (EBinOp "<=" (EVar "i") (ELit (LInt 0)))) (ETuple (EVar "i") (EVar "left")) (EIf (EBinOp ">=" (EBinOp "-" (EVar "i") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EFieldAccess (EVar "input") "hintOffsets"))) (ETuple (EVar "i") (ELit (LInt 0))) (EIf (EBinOp "<" (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EFieldAccess (EVar "input") "hintOffsets"))) (EVar "start")) (ETuple (EVar "i") (EVar "left")) (EIf (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (ETuple (EVar "i") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "left0"))))
(DTypeSig false "matchHeaderAnchor" (TyFun (TyCon "HintInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "matchHeaderAnchor" ((PVar "input") (PVar "header") (PVar "matchPos") (PVar "matchCol")) (EIf (EBinOp "==" (EVar "header") (EVar "matchPos")) (EApp (EVar "Some") (EVar "matchCol")) (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EVar "header")) (arm (PCon "TLet") () (EApp (EApp (EApp (EVar "matchHeaderBinding") (EVar "input")) (EBinOp "+" (EVar "header") (ELit (LInt 1)))) (EVar "matchPos"))) (arm PWild () (EVar "None")))))
(DTypeSig false "matchHeaderBinding" (TyFun (TyCon "HintInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "matchHeaderBinding" ((PVar "input") (PVar "i") (PVar "matchPos")) (EBlock (DoLet false false (PVar "namePos") (EIf (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EVar "i")) (EVar "TRec")) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "i"))) (DoExpr (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EVar "namePos")) (arm (PCon "TIdent" PWild) () (EIf (EBinOp "&&" (EBinOp "==" (EBinOp "+" (EVar "namePos") (ELit (LInt 2))) (EVar "matchPos")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EBinOp "+" (EVar "namePos") (ELit (LInt 1)))) (EVar "TEqual"))) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "namePos")) (EFieldAccess (EVar "input") "hintOffsets")) (EVar "fst")) (EApp (EVar "offsetToLineColFast") (EFieldAccess (EVar "input") "hintLines"))) (EVar "snd")) (EVar "Some")) (EVar "None"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "matchCandidate" (TyFun (TyCon "HintInput") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind")))))))
(DFunDef false "matchCandidate" ((PVar "input") (PVar "i") (PVar "anchor") (PVar "left")) (EBlock (DoLet false false (PTuple PWild (PVar "col")) (EApp (EApp (EVar "offsetToLineColFast") (EFieldAccess (EVar "input") "hintLines")) (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "input") "hintOffsets"))))) (DoLet false false (PVar "env") (ERecordCreate "HintEnv" ((fa "hintInput" (EVar "input")) (fa "hintAnchor" (EVar "anchor")) (fa "hintColumn" (EVar "col"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EVar "i")) (EVar "left")) (EListLit)) (ELit (LInt 0))) (EVar "NoIsland")))))
(DTypeSig false "matchCandidateGo" (TyFun (TyCon "HintEnv") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "IslandEvidence") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind")))))))))
(DFunDef false "matchCandidateGo" ((PVar "env") (PVar "i") (PVar "left") (PVar "stack") (PVar "depth") (PVar "evidence")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "left") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EFieldAccess (EVar "env") "hintInput") "hintTokens")))) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "raw") (EApp (EApp (EVar "peekTok") (EFieldAccess (EFieldAccess (EVar "env") "hintInput") "hintTokens")) (EVar "i"))) (DoLet false false (PVar "t") (EIf (EBinOp "==" (EVar "raw") (EVar "TLBracketTight")) (EVar "TLBracket") (EVar "raw"))) (DoExpr (EMatch (ETuple (EVar "stack") (EVar "t")) (arm (PTuple (PList) (PCon "TDedent")) () (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EMatch (EVar "evidence") (arm (PCon "IslandArrow") () (EVar "True")) (arm PWild () (EVar "False")))) (EApp (EApp (EApp (EVar "matchFollowing") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "None"))) (arm (PTuple (PList) (PCon "TLParen")) () (EBlock (DoLet false false (PVar "next") (EMatch (EVar "evidence") (arm (PCon "NoIsland") () (EVar "IslandNoArrow")) (arm PWild () (EVar "evidence")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EListLit (EVar "TRParen"))) (EVar "depth")) (EVar "next"))))) (arm (PTuple (PList) (PCon "TNewline")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EListLit)) (EVar "depth")) (EVar "evidence"))) (arm (PTuple (PList) PWild) () (EVar "None")) (arm (PTuple PWild (PCon "TEof")) () (EVar "None")) (arm (PTuple PWild (PCon "TLexError" PWild)) () (EVar "None")) (arm (PTuple PWild (PCon "TLArray")) () (EVar "None")) (arm (PTuple PWild (PCon "TRArray")) () (EVar "None")) (arm (PTuple PWild (PCon "TDotLBrace")) () (EVar "None")) (arm (PTuple PWild (PCon "TIndent")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "stack")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "evidence"))) (arm (PTuple PWild (PCon "TDedent")) () (EIf (EBinOp "<=" (EVar "depth") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "stack")) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "evidence")))) (arm (PTuple PWild (PCon "TLParen")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBinOp "::" (EVar "TRParen") (EVar "stack"))) (EVar "depth")) (EVar "evidence"))) (arm (PTuple PWild (PCon "TLBracket")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBinOp "::" (EVar "TRBracket") (EVar "stack"))) (EVar "depth")) (EVar "evidence"))) (arm (PTuple PWild (PCon "TLBrace")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBinOp "::" (EVar "TRBrace") (EVar "stack"))) (EVar "depth")) (EVar "evidence"))) (arm (PTuple (PCons (PVar "top") (PVar "rest")) PWild) ((GBool (EApp (EVar "isBracketCloseTok") (EVar "t")))) (EIf (EBinOp "==" (EVar "top") (EVar "t")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "rest")) (EVar "depth")) (EVar "evidence")) (EVar "None"))) (arm (PTuple PWild PWild) () (EBlock (DoLet false false (PVar "next") (EIf (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "TFatArrow")) (EBinOp "==" (EVar "t") (EVar "TArrow"))) (EVar "IslandArrow") (EVar "evidence"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "matchCandidateGo") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "stack")) (EVar "depth")) (EVar "next")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "matchFollowing" (TyFun (TyCon "HintEnv") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "matchFollowing" ((PVar "env") (PVar "i") (PVar "left")) (EBlock (DoLet false false (PVar "input") (EFieldAccess (EVar "env") "hintInput")) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<=" (EVar "left") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "input") "hintTokens")))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "input") "hintOffsets")))) (EVar "None") (EIf (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EVar "i")) (EVar "TNewline")) (EApp (EApp (EApp (EVar "matchFollowing") (EVar "env")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBlock (DoLet false false (PTuple PWild (PVar "nextCol")) (EApp (EApp (EVar "offsetToLineColFast") (EFieldAccess (EVar "input") "hintLines")) (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "input") "hintOffsets"))))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<=" (EVar "nextCol") (EFieldAccess (EVar "env") "hintAnchor")) (EBinOp ">=" (EVar "nextCol") (EFieldAccess (EVar "env") "hintColumn"))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "input") "hintTokens")) (EVar "i")) (EVar "TFatArrow"))) (EVar "None") (EApp (EApp (EApp (EApp (EVar "matchFollowingGo") (EFieldAccess (EVar "input") "hintTokens")) (EVar "i")) (EVar "left")) (EListLit))))))))))
(DTypeSig false "matchFollowingGo" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind")))))))
(DFunDef false "matchFollowingGo" ((PVar "toks") (PVar "i") (PVar "left") (PVar "stack")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "left") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks")))) (EVar "None") (EBlock (DoLet false false (PVar "raw") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (DoLet false false (PVar "t") (EIf (EBinOp "==" (EVar "raw") (EVar "TLBracketTight")) (EVar "TLBracket") (EVar "raw"))) (DoExpr (EMatch (ETuple (EVar "stack") (EVar "t")) (arm (PTuple (PList) (PCon "TFatArrow")) () (EApp (EVar "Some") (EVar "MatchContinuationHint"))) (arm (PTuple (PList) (PCon "TEqual")) () (EVar "None")) (arm (PTuple (PList) (PCon "TLArrow")) () (EVar "None")) (arm (PTuple (PList) (PCon "TArrow")) () (EVar "None")) (arm (PTuple (PList) (PCon "TNewline")) () (EVar "None")) (arm (PTuple (PList) (PCon "TDedent")) () (EVar "None")) (arm (PTuple (PList) (PCon "TIndent")) () (EVar "None")) (arm (PTuple PWild (PCon "TEof")) () (EVar "None")) (arm (PTuple PWild (PCon "TLexError" PWild)) () (EVar "None")) (arm (PTuple PWild (PCon "TLArray")) () (EVar "None")) (arm (PTuple PWild (PCon "TRArray")) () (EVar "None")) (arm (PTuple PWild (PCon "TDotLBrace")) () (EVar "None")) (arm (PTuple PWild (PCon "TLParen")) () (EApp (EApp (EApp (EApp (EVar "matchFollowingGo") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBinOp "::" (EVar "TRParen") (EVar "stack")))) (arm (PTuple PWild (PCon "TLBracket")) () (EApp (EApp (EApp (EApp (EVar "matchFollowingGo") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBinOp "::" (EVar "TRBracket") (EVar "stack")))) (arm (PTuple PWild (PCon "TLBrace")) () (EApp (EApp (EApp (EApp (EVar "matchFollowingGo") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBinOp "::" (EVar "TRBrace") (EVar "stack")))) (arm (PTuple (PCons (PVar "top") (PVar "rest")) PWild) ((GBool (EApp (EVar "isBracketCloseTok") (EVar "t")))) (EIf (EBinOp "==" (EVar "top") (EVar "t")) (EApp (EApp (EApp (EApp (EVar "matchFollowingGo") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "rest")) (EVar "None"))) (arm (PTuple (PList) PWild) ((GBool (EApp (EVar "isBracketCloseTok") (EVar "t")))) (EVar "None")) (arm (PTuple PWild PWild) () (EApp (EApp (EApp (EApp (EVar "matchFollowingGo") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "stack"))))))))
(DTypeSig true "letMutRemovedMsg" (TyCon "String"))
(DFunDef false "letMutRemovedMsg" () (ELit (LString "`let mut` has been removed; bindings are immutable, so use a `Ref` cell: `let x = Ref 0`, then `x := v` and `!x`")))
(DTypeSig false "recordRemovedMsg" (TyCon "String"))
(DFunDef false "recordRemovedMsg" () (ELit (LString "`record` is not a keyword; declare a record as `data X = { field : T }`")))
(DTypeSig false "functionRemovedMsg" (TyCon "String"))
(DFunDef false "functionRemovedMsg" () (ELit (LString "`function` is not a keyword; write `x => match x` with the arms indented below it")))
(DTypeSig false "functionKind" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "ParseDiagnosticKind"))))
(DFunDef false "functionKind" ((PVar "toks") (PVar "i")) (EMatch (ETuple (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (arm (PTuple (PCon "TIdent" PWild) (PCon "TLParen")) () (EApp (EVar "GenericParse") (ELit (LString "Medaka has no `function`; write `f x = ...`")))) (arm PWild () (EApp (EVar "GenericParse") (EVar "functionRemovedMsg")))))
(DTypeSig true "isLineEndTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isLineEndTok" ((PCon "TNewline")) (EVar "True"))
(DFunDef false "isLineEndTok" ((PCon "TIndent")) (EVar "True"))
(DFunDef false "isLineEndTok" ((PCon "TDedent")) (EVar "True"))
(DFunDef false "isLineEndTok" ((PCon "TEof")) (EVar "True"))
(DFunDef false "isLineEndTok" (PWild) (EVar "False"))
(DTypeSig false "braceHasBarAtTop" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "braceHasBarAtTop" ((PVar "toks") (PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "True") (EIf (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EVar "True") (EIf (EBinOp "&&" (EApp (EVar "isPipeTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "True") (EIf (EBinOp "&&" (EApp (EVar "isRBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "False") (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EVar "braceHasBarAtTop") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EVar "braceHasBarAtTop") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "braceHasBarAtTop") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig false "braceAfterEq" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "braceAfterEq" ((PVar "toks") (PVar "i")) (EIf (EApp (EVar "isLBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EBinOp "&&" (EApp (EVar "isLineEndTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "isLBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))))) (EBinOp "+" (EVar "i") (ELit (LInt 2))) (EIf (EVar "otherwise") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "lineIsRecordBody" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "lineIsRecordBody" ((PVar "toks") (PVar "i") (PVar "depth") (PVar "sawField")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "sawField") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isLineEndTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "sawField") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isEqualTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EBlock (DoLet false false (PVar "b") (EApp (EApp (EVar "braceAfterEq") (EVar "toks")) (EVar "i"))) (DoExpr (EIf (EBinOp "<" (EVar "b") (ELit (LInt 0))) (EVar "False") (EApp (EVar "not") (EApp (EApp (EApp (EVar "braceHasBarAtTop") (EVar "toks")) (EBinOp "+" (EVar "b") (ELit (LInt 1)))) (ELit (LInt 0))))))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isColonTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "True")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isLBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "braceHasBarAtTop") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0))))) (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "sawField")) (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "sawField")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "sawField")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))
(DTypeSig false "recordHeadIdx" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "recordHeadIdx" ((PVar "toks") (PVar "i")) (EIf (EBinOp "||" (EApp (EVar "isExportTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "isPublicTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EApp (EVar "recordHeadIdx") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EApp (EVar "TIdent") (ELit (LString "record")))) (EApp (EVar "isTUpperTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EApp (EApp (EApp (EVar "lineIsRecordBody") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (ELit (LInt 0))) (EVar "False"))) (EVar "i") (EIf (EVar "otherwise") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "contextualKwName" (TyFun (TyCon "Token") (TyCon "String")))
(DFunDef false "contextualKwName" ((PCon "TLet")) (ELit (LString "let")))
(DFunDef false "contextualKwName" ((PCon "TRec")) (ELit (LString "rec")))
(DFunDef false "contextualKwName" ((PCon "TIf")) (ELit (LString "if")))
(DFunDef false "contextualKwName" ((PCon "TThen")) (ELit (LString "then")))
(DFunDef false "contextualKwName" ((PCon "TElse")) (ELit (LString "else")))
(DFunDef false "contextualKwName" (PWild) (ELit (LString "")))
(DTypeSig false "isContextualKw" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isContextualKw" ((PVar "t")) (EBinOp "/=" (EApp (EVar "contextualKwName") (EVar "t")) (ELit (LString ""))))
(DTypeSig false "isBinderTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isBinderTok" ((PCon "TEqual")) (EVar "True"))
(DFunDef false "isBinderTok" ((PCon "TColon")) (EVar "True"))
(DFunDef false "isBinderTok" (PWild) (EVar "False"))
(DTypeSig false "scanForLetIn" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "scanForLetIn" ((PVar "toks") (PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "False") (EIf (EBinOp "&&" (EApp (EVar "isInTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "True") (EIf (EApp (EVar "isIndentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EVar "scanForLetIn") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EApp (EVar "isDedentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "False") (EIf (EApp (EVar "isDedentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EVar "scanForLetIn") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EVar "False") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "scanForLetIn") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig false "inlineLetMissingInMsg" (TyCon "String"))
(DFunDef false "inlineLetMissingInMsg" () (ELit (LString "inline `let` requires `in`, as in `else let x = e in body`; for a multi-line body put `else` on its own line and indent the block")))
(DTypeSig false "caseHasOfBeforeBoundary" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "caseHasOfBeforeBoundary" ((PVar "toks") (PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "False") (EIf (EApp (EVar "isOfTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EVar "True") (EIf (EApp (EVar "isImplTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EVar "False") (EIf (EApp (EVar "isIndentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EVar "caseHasOfBeforeBoundary") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EApp (EVar "isDedentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "False") (EIf (EApp (EVar "isDedentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EVar "caseHasOfBeforeBoundary") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EVar "False") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "caseHasOfBeforeBoundary") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))
(DTypeSig false "hsCaseOfMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "hsCaseOfMsg" () (EVar "HsCase"))
(DTypeSig false "caseArmArrow" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "caseArmArrow" ((PVar "toks") (PVar "i") (PVar "depth") (PVar "between")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EVar "TFatArrow"))) (EIf (EBinOp ">=" (EVar "between") (ELit (LInt 2))) (EVar "i") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "endsCaseLine") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EApp (EVar "caseArmArrow") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EBinOp "+" (EVar "between") (ELit (LInt 1)))) (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "caseArmArrow") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EBinOp "+" (EVar "between") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "caseArmArrow") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EBinOp "+" (EVar "between") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "endsCaseLine" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "endsCaseLine" ((PVar "t")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isNewlineTok") (EVar "t")) (EApp (EVar "isEofTok") (EVar "t"))) (EApp (EVar "isIndentTok") (EVar "t"))) (EApp (EVar "isDedentTok") (EVar "t"))) (EApp (EVar "isEqualTok") (EVar "t"))))
(DTypeSig false "caseArmsOnLaterLine" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "caseArmsOnLaterLine" ((PVar "index") (PVar "toks") (PVar "offs") (PVar "caseIdx")) (EBlock (DoLet false false (PVar "arrow") (EApp (EApp (EApp (EApp (EVar "caseArmArrow") (EVar "toks")) (EBinOp "+" (EVar "caseIdx") (ELit (LInt 1)))) (ELit (LInt 0))) (ELit (LInt 0)))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "arrow") (ELit (LInt 0))) (EBinOp "<" (EApp (EApp (EApp (EVar "lineOfToken") (EMethodRef "index")) (EVar "offs")) (EVar "caseIdx")) (EApp (EApp (EApp (EVar "lineOfToken") (EMethodRef "index")) (EVar "offs")) (EVar "arrow")))))))
(DTypeSig false "lineOfToken" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lineOfToken" ((PVar "index") (PVar "offs") (PVar "i")) (EMatch (EApp (EApp (EVar "offsetToSourcePosition") (EMethodRef "index")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "offs"))) (arm (PCon "Some" (PTuple (PVar "line") PWild)) () (EVar "line")) (arm (PCon "None") () (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))))
(DTypeSig false "caseArmsMsg" (TyCon "String"))
(DFunDef false "caseArmsMsg" () (ELit (LString "Medaka has no `case`; write `match e` with indented `pattern => body` arms")))
(DTypeSig false "backtickInfixMsg" (TyCon "String"))
(DFunDef false "backtickInfixMsg" () (ELit (LString "Medaka has no infix backticks; write `f x y`")))
(DTypeSig false "matchWithMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "matchWithMsg" () (EVar "MatchWith"))
(DTypeSig false "starStarMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "starStarMsg" () (EVar "NoPow"))
(DTypeSig false "hsOperatorAt" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyCon "Bool"))))))
(DFunDef false "hsOperatorAt" ((PVar "toks") (PVar "offs") (PVar "i") (PCon "TBang")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EApp (EVar "endsAtomTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "isBangTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "offs")) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "offs")) (ELit (LInt 1))))))
(DFunDef false "hsOperatorAt" ((PVar "toks") (PVar "offs") (PVar "i") (PCon "TRCompose")) (EBinOp "&&" (EApp (EVar "isEqualTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "offs")) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "offs")) (ELit (LInt 2))))))
(DFunDef false "hsOperatorAt" (PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "hsOperatorMsg" (TyFun (TyCon "Token") (TyCon "ParseDiagnosticKind")))
(DFunDef false "hsOperatorMsg" ((PCon "TRCompose")) (EApp (EApp (EVar "HsOperator") (ELit (LString ">>="))) (ELit (LString "andThen m f"))))
(DFunDef false "hsOperatorMsg" (PWild) (EApp (EApp (EVar "HsOperator") (ELit (LString "!!"))) (ELit (LString "xs[i]"))))
(DTypeSig false "isBangTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isBangTok" ((PCon "TBang")) (EVar "True"))
(DFunDef false "isBangTok" (PWild) (EVar "False"))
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
(DTypeSig false "forLoopHeadTail" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Bool")))))
(DFunDef false "forLoopHeadTail" ((PVar "toks") (PVar "i") (PVar "sawPat")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "False") (EIf (EApp (EVar "isInTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EVar "sawPat") (EIf (EApp (EVar "isForPatTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EVar "forLoopHeadTail") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "True")) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "isForPatTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isForPatTok" ((PCon "TIdent" PWild)) (EVar "True"))
(DFunDef false "isForPatTok" ((PCon "TUnderscore")) (EVar "True"))
(DFunDef false "isForPatTok" ((PCon "TComma")) (EVar "True"))
(DFunDef false "isForPatTok" ((PCon "TLParen")) (EVar "True"))
(DFunDef false "isForPatTok" ((PCon "TRParen")) (EVar "True"))
(DFunDef false "isForPatTok" (PWild) (EVar "False"))
(DTypeSig false "forLoopMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "forLoopMsg" () (EApp (EVar "ForeignKeyword") (ELit (LString "for"))))
(DTypeSig false "withKind" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "ParseDiagnosticKind"))))
(DFunDef false "withKind" ((PVar "toks") (PVar "i")) (ELetGroup ((lgb "inBraces" (clause ((PVar "j") (PVar "depth")) (EIf (EBinOp "||" (EBinOp "<" (EVar "j") (ELit (LInt 0))) (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j")))) (EVar "False") (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j"))) (EApp (EApp (EVar "inBraces") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EApp (EVar "isLBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "True") (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j"))) (EApp (EApp (EVar "inBraces") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "inBraces") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))) (EIf (EApp (EApp (EVar "inBraces") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0))) (EApp (EApp (EVar "ForeignForm") (ELit (LString "a copy of the record `r` with a field changed is written `{ r | field = value }`, with `|`"))) (EApp (EVar "Some") (ETuple (ELit (LString "with")) (ELit (LString "|"))))) (EApp (EVar "GenericParse") (EVar "letRecWithRemovedMsg")))))
(DTypeSig false "letRecWithRemovedMsg" (TyCon "String"))
(DFunDef false "letRecWithRemovedMsg" () (ELit (LString "`let rec ... with` has been removed; define each binding as its own `let rec`")))
(DTypeSig false "hsSigMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "hsSigMsg" () (EVar "HsSignature"))
(DTypeSig true "isBracketOpenTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isBracketOpenTok" ((PCon "TLParen")) (EVar "True"))
(DFunDef false "isBracketOpenTok" ((PCon "TLBracket")) (EVar "True"))
(DFunDef false "isBracketOpenTok" ((PCon "TLBracketTight")) (EVar "True"))
(DFunDef false "isBracketOpenTok" ((PCon "TLBrace")) (EVar "True"))
(DFunDef false "isBracketOpenTok" (PWild) (EVar "False"))
(DTypeSig true "isBracketCloseTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isBracketCloseTok" ((PCon "TRParen")) (EVar "True"))
(DFunDef false "isBracketCloseTok" ((PCon "TRBracket")) (EVar "True"))
(DFunDef false "isBracketCloseTok" ((PCon "TRBrace")) (EVar "True"))
(DFunDef false "isBracketCloseTok" (PWild) (EVar "False"))
(DTypeSig false "blockCommentMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "blockCommentMsg" () (EVar "BlockComment"))
(DTypeSig false "braceBlockFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "braceBlockFrom" ((PVar "toks") (PVar "i") (PVar "depth") (PVar "cand")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EVar "cand") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EVar "TThen")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EVar "TFatArrow"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EVar "TElse")) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "cand") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EVar "TEqual")) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EBinOp "<" (EVar "cand") (ELit (LInt 0)))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EIf (EBinOp "&&" (EBinOp "||" (EApp (EVar "isNewlineTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "cand") (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isLBraceTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EBinOp "<" (EVar "cand") (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "braceBlockFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "i")) (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EApp (EVar "braceBlockFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "cand")) (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EApp (EVar "braceBlockFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "cand")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "braceBlockFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "cand")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))))
(DTypeSig false "braceBlockMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "braceBlockMsg" () (EVar "BraceBlock"))
(DTypeSig false "isForeignKwTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isForeignKwTok" ((PCon "TIdent" (PLit (LString "for")))) (EVar "True"))
(DFunDef false "isForeignKwTok" ((PCon "TIdent" (PLit (LString "while")))) (EVar "True"))
(DFunDef false "isForeignKwTok" ((PCon "TIdent" (PLit (LString "def")))) (EVar "True"))
(DFunDef false "isForeignKwTok" ((PCon "TIdent" (PLit (LString "elif")))) (EVar "True"))
(DFunDef false "isForeignKwTok" ((PCon "TIdent" (PLit (LString "class")))) (EVar "True"))
(DFunDef false "isForeignKwTok" ((PCon "TIdent" (PLit (LString "try")))) (EVar "True"))
(DFunDef false "isForeignKwTok" ((PCon "TIdent" (PLit (LString "except")))) (EVar "True"))
(DFunDef false "isForeignKwTok" ((PCon "TIdent" (PLit (LString "finally")))) (EVar "True"))
(DFunDef false "isForeignKwTok" (PWild) (EVar "False"))
(DTypeSig false "lineTrailingColonNoEq" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyCon "Bool")))))))
(DFunDef false "lineTrailingColonNoEq" ((PVar "toks") (PVar "i") (PVar "depth") (PVar "lastColon") (PVar "sawEq")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EBinOp "&&" (EVar "lastColon") (EApp (EVar "not") (EVar "sawEq"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isNewlineTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EVar "isIndentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EVar "isDedentTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))))) (EBinOp "&&" (EVar "lastColon") (EApp (EVar "not") (EVar "sawEq"))) (EIf (EBinOp "&&" (EApp (EVar "isEqualTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EApp (EVar "lineTrailingColonNoEq") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "False")) (EVar "True")) (EIf (EBinOp "&&" (EApp (EVar "isColonTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EApp (EVar "lineTrailingColonNoEq") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "True")) (EVar "sawEq")) (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EApp (EApp (EVar "lineTrailingColonNoEq") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "False")) (EVar "sawEq")) (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EApp (EApp (EVar "lineTrailingColonNoEq") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "False")) (EVar "sawEq")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "lineTrailingColonNoEq") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "False")) (EVar "sawEq")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig false "foreignKwMsg" (TyFun (TyCon "Token") (TyCon "ParseDiagnosticKind")))
(DFunDef false "foreignKwMsg" ((PVar "token")) (EApp (EVar "ForeignKeyword") (EApp (EVar "foreignKwName") (EVar "token"))))
(DTypeSig false "semicolonMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "semicolonMsg" () (EVar "Semicolon"))
(DTypeSig false "foreignKwName" (TyFun (TyCon "Token") (TyCon "String")))
(DFunDef false "foreignKwName" ((PCon "TIdent" (PVar "word"))) (EVar "word"))
(DFunDef false "foreignKwName" (PWild) (ELit (LString "for")))
(DData Private "PrescanHits" () ((variant "PrescanHits" (ConNamed (field "phLex" (TyCon "Int")) (field "phBangEq" (TyCon "Int")) (field "phMut" (TyCon "Int")) (field "phRecord" (TyCon "Int")) (field "phCtxKw" (TyCon "Int")) (field "phFunction" (TyCon "Int")) (field "phInlineLet" (TyCon "Int")) (field "phCaseOf" (TyCon "Int")) (field "phCaseArms" (TyCon "Int")) (field "phBacktick" (TyCon "Int")) (field "phWith" (TyCon "Int")) (field "phMatchWith" (TyCon "Int")) (field "phStarStar" (TyCon "Int")) (field "phHsOperator" (TyCon "Int")) (field "phForLoop" (TyCon "Int")) (field "phHsSig" (TyCon "Int")) (field "phBlockComment" (TyCon "Int")) (field "phBraceBlock" (TyCon "Int")) (field "phForeignKw" (TyCon "Int"))))) ())
(DTypeSig false "prescanLexError" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "prescanLexError" ((PVar "toks") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TLexError" (PVar "msg")) () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "msg")))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "prescanNoHits" (TyCon "PrescanHits"))
(DFunDef false "prescanNoHits" () (ERecordCreate "PrescanHits" ((fa "phLex" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phBangEq" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phMut" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phRecord" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phCtxKw" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phFunction" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phInlineLet" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phCaseOf" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phCaseArms" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phBacktick" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phWith" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phMatchWith" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phStarStar" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phHsOperator" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phForLoop" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phHsSig" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phBlockComment" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phBraceBlock" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (fa "phForeignKw" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))))
(DTypeSig false "prescanLineStart" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyFun (TyCon "Int") (TyFun (TyCon "PrescanHits") (TyCon "PrescanHits")))))))
(DFunDef false "prescanLineStart" ((PVar "toks") (PVar "i") (PVar "t") (PVar "depth") (PVar "h0")) (EBlock (DoLet false false (PVar "h1") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "<" (EFieldAccess (EVar "h0") "phRecord") (ELit (LInt 0)))) (EBinOp ">=" (EApp (EApp (EVar "recordHeadIdx") (EVar "toks")) (EVar "i")) (ELit (LInt 0)))) (ERecordUpdate (EVar "h0") ((fa "phRecord" (EApp (EApp (EVar "recordHeadIdx") (EVar "toks")) (EVar "i"))))) (EVar "h0"))) (DoLet false false (PVar "h2") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "<" (EFieldAccess (EVar "h1") "phCtxKw") (ELit (LInt 0)))) (EApp (EVar "isContextualKw") (EVar "t"))) (EApp (EVar "isBinderTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ERecordUpdate (EVar "h1") ((fa "phCtxKw" (EVar "i")))) (EVar "h1"))) (DoLet false false (PVar "h3") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EFieldAccess (EVar "h2") "phForLoop") (ELit (LInt 0))) (EBinOp "==" (EVar "t") (EApp (EVar "TIdent") (ELit (LString "for"))))) (EApp (EApp (EApp (EVar "forLoopHeadTail") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "False"))) (ERecordUpdate (EVar "h2") ((fa "phForLoop" (EVar "i")))) (EVar "h2"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EFieldAccess (EVar "h3") "phForeignKw") (ELit (LInt 0))) (EApp (EVar "isForeignKwTok") (EVar "t"))) (EApp (EApp (EApp (EApp (EApp (EVar "lineTrailingColonNoEq") (EVar "toks")) (EVar "i")) (ELit (LInt 0))) (EVar "False")) (EVar "False"))) (ERecordUpdate (EVar "h3") ((fa "phForeignKw" (EVar "i")))) (EVar "h3")))))
(DTypeSig false "prescanTokHit" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "PrescanHits") (TyCon "PrescanHits"))))))))))
(DFunDef false "prescanTokHit" ((PVar "toks") (PVar "offs") (PVar "i") (PVar "t") (PVar "depth") (PVar "sb") (PVar "im") (PVar "h")) (EMatch (EVar "t") (arm (PCon "TLexError" PWild) () (EIf (EBinOp "<" (EFieldAccess (EVar "h") "phLex") (ELit (LInt 0))) (ERecordUpdate (EVar "h") ((fa "phLex" (EVar "i")))) (EVar "h"))) (arm (PCon "TBangEq") () (EIf (EBinOp "<" (EFieldAccess (EVar "h") "phBangEq") (ELit (LInt 0))) (ERecordUpdate (EVar "h") ((fa "phBangEq" (EVar "i")))) (EVar "h"))) (arm (PCon "TMut") () (EIf (EBinOp "<" (EFieldAccess (EVar "h") "phMut") (ELit (LInt 0))) (ERecordUpdate (EVar "h") ((fa "phMut" (EVar "i")))) (EVar "h"))) (arm (PCon "TFunction") () (EIf (EBinOp "<" (EFieldAccess (EVar "h") "phFunction") (ELit (LInt 0))) (ERecordUpdate (EVar "h") ((fa "phFunction" (EVar "i")))) (EVar "h"))) (arm (PCon "TBacktickIdent" PWild) () (EIf (EBinOp "<" (EFieldAccess (EVar "h") "phBacktick") (ELit (LInt 0))) (ERecordUpdate (EVar "h") ((fa "phBacktick" (EVar "i")))) (EVar "h"))) (arm (PCon "TSlash") () (EIf (EBinOp "&&" (EBinOp "<" (EFieldAccess (EVar "h") "phBlockComment") (ELit (LInt 0))) (EApp (EVar "isStarTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ERecordUpdate (EVar "h") ((fa "phBlockComment" (EVar "i")))) (EVar "h"))) (arm (PCon "TStar") () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EFieldAccess (EVar "h") "phStarStar") (ELit (LInt 0))) (EApp (EVar "isStarTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "offs")) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "offs")) (ELit (LInt 1))))) (ERecordUpdate (EVar "h") ((fa "phStarStar" (EVar "i")))) (EVar "h"))) (arm (PCon "TBang") () (EApp (EApp (EApp (EApp (EApp (EVar "prescanHsOperator") (EVar "toks")) (EVar "offs")) (EVar "i")) (EVar "t")) (EVar "h"))) (arm (PCon "TRCompose") () (EApp (EApp (EApp (EApp (EApp (EVar "prescanHsOperator") (EVar "toks")) (EVar "offs")) (EVar "i")) (EVar "t")) (EVar "h"))) (arm (PCon "TWith") () (EIf (EVar "im") (EIf (EBinOp "<" (EFieldAccess (EVar "h") "phMatchWith") (ELit (LInt 0))) (ERecordUpdate (EVar "h") ((fa "phMatchWith" (EVar "i")))) (EVar "h")) (EIf (EBinOp "<" (EFieldAccess (EVar "h") "phWith") (ELit (LInt 0))) (ERecordUpdate (EVar "h") ((fa "phWith" (EVar "i")))) (EVar "h")))) (arm (PCon "TIf") () (EIf (EBinOp "&&" (EBinOp "<" (EFieldAccess (EVar "h") "phBraceBlock") (ELit (LInt 0))) (EBinOp ">=" (EApp (EApp (EApp (EApp (EVar "braceBlockFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (ELit (LInt 0)))) (ERecordUpdate (EVar "h") ((fa "phBraceBlock" (EApp (EApp (EApp (EApp (EVar "braceBlockFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))))) (EVar "h"))) (arm (PCon "TThen") () (EApp (EApp (EApp (EVar "prescanInlineLet") (EVar "toks")) (EVar "i")) (EVar "h"))) (arm (PCon "TElse") () (EApp (EApp (EApp (EVar "prescanInlineLet") (EVar "toks")) (EVar "i")) (EVar "h"))) (arm (PCon "TIdent" (PVar "s")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prescanIdentHit") (EVar "toks")) (EVar "i")) (EVar "s")) (EVar "depth")) (EVar "sb")) (EVar "h"))) (arm PWild () (EVar "h"))))
(DTypeSig false "prescanHsOperator" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyFun (TyCon "PrescanHits") (TyCon "PrescanHits")))))))
(DFunDef false "prescanHsOperator" ((PVar "toks") (PVar "offs") (PVar "i") (PVar "t") (PVar "h")) (EIf (EBinOp "&&" (EBinOp "<" (EFieldAccess (EVar "h") "phHsOperator") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "hsOperatorAt") (EVar "toks")) (EVar "offs")) (EVar "i")) (EVar "t"))) (ERecordUpdate (EVar "h") ((fa "phHsOperator" (EVar "i")))) (EVar "h")))
(DTypeSig false "prescanInlineLet" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "PrescanHits") (TyCon "PrescanHits")))))
(DFunDef false "prescanInlineLet" ((PVar "toks") (PVar "i") (PVar "h")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EFieldAccess (EVar "h") "phInlineLet") (ELit (LInt 0))) (EApp (EVar "isLetTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "scanForLetIn") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (ELit (LInt 0))))) (ERecordUpdate (EVar "h") ((fa "phInlineLet" (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EVar "h")))
(DTypeSig false "prescanIdentHit" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "PrescanHits") (TyCon "PrescanHits"))))))))
(DFunDef false "prescanIdentHit" ((PVar "toks") (PVar "i") (PVar "s") (PVar "depth") (PVar "sb") (PVar "h0")) (EBlock (DoLet false false (PVar "h1") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "s") (ELit (LString "case"))) (EBinOp "<" (EFieldAccess (EVar "h0") "phCaseOf") (ELit (LInt 0)))) (EApp (EApp (EApp (EVar "caseHasOfBeforeBoundary") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0)))) (ERecordUpdate (EVar "h0") ((fa "phCaseOf" (EVar "i")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "s") (ELit (LString "case"))) (EBinOp "<" (EFieldAccess (EVar "h0") "phCaseArms") (ELit (LInt 0)))) (EBinOp ">=" (EApp (EApp (EApp (EApp (EVar "caseArmArrow") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (ERecordUpdate (EVar "h0") ((fa "phCaseArms" (EVar "i")))) (EVar "h0")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EVar "sb") (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EBinOp "<" (EFieldAccess (EVar "h1") "phHsSig") (ELit (LInt 0)))) (EApp (EVar "isConsTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ERecordUpdate (EVar "h1") ((fa "phHsSig" (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EVar "h1")))))
(DTypeSig false "prescanWalk" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "PrescanHits") (TyCon "PrescanHits")))))))))))
(DFunDef false "prescanWalk" ((PVar "toks") (PVar "offs") (PVar "n") (PVar "i0") (PVar "depth0") (PVar "ls0") (PVar "sb0") (PVar "im0") (PVar "h0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth") (PVar "ls") (PVar "sb") (PVar "im") (PVar "h")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "h") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (DoLet false false (PVar "h1") (EIf (EVar "ls") (EApp (EApp (EApp (EApp (EApp (EVar "prescanLineStart") (EVar "toks")) (EVar "i")) (EVar "t")) (EVar "depth")) (EVar "h")) (EVar "h"))) (DoLet false false (PVar "h2") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prescanTokHit") (EVar "toks")) (EVar "offs")) (EVar "i")) (EVar "t")) (EVar "depth")) (EVar "sb")) (EVar "im")) (EVar "h1"))) (DoExpr (EMatch (EVar "t") (arm (PCon "TIndent") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "True")) (EVar "False")) (EVar "False")) (EVar "h2"))) (arm (PCon "TDedent") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "True")) (EBinOp "==" (EVar "depth") (ELit (LInt 1)))) (EVar "False")) (EVar "h2"))) (arm (PCon "TNewline") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "True")) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "False")) (EVar "h2"))) (arm (PCon "TMatch") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "False")) (EVar "False")) (EVar "True")) (EVar "h2"))) (arm (PCon "TWith") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "False")) (EVar "False")) (EVar "False")) (EVar "h2"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "False")) (EVar "False")) (EVar "im")) (EVar "h2")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "i0")) (EVar "depth0")) (EVar "ls0")) (EVar "sb0")) (EVar "im0")) (EVar "h0"))))
(DTypeSig false "opensHashed" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "opensHashed" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EBinOp "+" (EVar "p") (EVar "hashes")) (ELit (LInt 1))) (EVar "len")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "p")) (EVar "chars")) (ELit (LChar "r")))) (EBinOp "==" (EApp (EApp (EApp (EVar "hashRun") (EVar "chars")) (EVar "len")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "hashes"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "+" (EVar "p") (ELit (LInt 1))) (EVar "hashes"))) (EVar "chars")) (ELit (LChar "\"")))))
(DTypeSig false "closesHashed" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "closesHashed" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "p") (ELit (LInt 0))) (EBinOp "<" (EVar "p") (EVar "len"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "p")) (EVar "chars")) (ELit (LChar "\"")))) (EBinOp ">=" (EApp (EApp (EApp (EVar "hashRun") (EVar "chars")) (EVar "len")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "hashes"))))
(DData Private "RawScan" () ((variant "RawScan" (ConNamed (field "rsChars" (TyApp (TyCon "Array") (TyCon "Char"))) (field "rsLen" (TyCon "Int")) (field "rsToks" (TyApp (TyCon "Array") (TyCon "Token"))) (field "rsOffs" (TyApp (TyCon "Array") (TyCon "Int")))))) ())
(DTypeSig false "hashesOfToken" (TyFun (TyCon "RawScan") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "hashesOfToken" ((PVar "scan") (PVar "i")) (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "scan") "rsToks")) (EVar "i")) (arm (PCon "TString" PWild) () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "scan") "rsOffs"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EVar "at") (EFieldAccess (EVar "scan") "rsLen")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EFieldAccess (EVar "scan") "rsChars")) (ELit (LChar "r")))) (EApp (EApp (EApp (EVar "hashRun") (EFieldAccess (EVar "scan") "rsChars")) (EFieldAccess (EVar "scan") "rsLen")) (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (ELit (LInt 0)))))) (arm PWild () (ELit (LInt 0)))))
(DTypeSig false "holdsOpener" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "holdsOpener" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "from") (PVar "to")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EIf (EBinOp ">=" (EVar "p") (EVar "to")) (EVar "False") (EIf (EApp (EApp (EApp (EApp (EVar "opensHashed") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "p")) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "from"))))
(DTypeSig false "unopenedClose" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "unopenedClose" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EIf (EBinOp ">=" (EVar "p") (EVar "len")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EIf (EApp (EApp (EApp (EApp (EVar "closesHashed") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "p")) (EVar "p") (EIf (EApp (EApp (EApp (EApp (EVar "opensHashed") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "p")) (EApp (EVar "skip") (EBinOp "+" (EBinOp "+" (EVar "p") (ELit (LInt 2))) (EVar "hashes"))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (lgb "skip" (clause ((PVar "p")) (EIf (EBinOp ">=" (EVar "p") (EVar "len")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EIf (EApp (EApp (EApp (EApp (EVar "closesHashed") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "p")) (EApp (EVar "go") (EBinOp "+" (EBinOp "+" (EVar "p") (ELit (LInt 1))) (EVar "hashes"))) (EIf (EVar "otherwise") (EApp (EVar "skip") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "from"))))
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
(DTypeSig false "intendedClose" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))))))
(DFunDef false "intendedClose" ((PVar "chars") (PVar "len") (PVar "hashes") (PVar "offs") (PVar "ends") (PVar "errorAt") (PVar "open") (PVar "close")) (ELetGroup ((lgb "go" (clause ((PVar "from") (PVar "tries")) (EBlock (DoLet false false (PVar "stray") (EApp (EApp (EApp (EApp (EVar "unopenedClose") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EVar "from"))) (DoLet false false (PVar "next") (EBinOp "+" (EBinOp "+" (EVar "stray") (ELit (LInt 1))) (EVar "hashes"))) (DoLet false false (PVar "inCode") (EIf (EBinOp ">=" (EVar "stray") (EVar "errorAt")) (EApp (EVar "not") (EApp (EApp (EVar "onCommentLine") (EVar "chars")) (EVar "stray"))) (EApp (EApp (EApp (EVar "inToken") (EVar "offs")) (EVar "ends")) (EVar "stray")))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "stray") (ELit (LInt 0))) (EBinOp "<=" (EVar "tries") (ELit (LInt 0)))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EIf (EBinOp "&&" (EVar "inCode") (EApp (EApp (EApp (EApp (EVar "lexesWithout") (EVar "chars")) (EVar "len")) (EVar "open")) (EVar "next"))) (EVar "stray") (EApp (EApp (EVar "go") (EVar "next")) (EBinOp "-" (EVar "tries") (ELit (LInt 1))))))))))) (EApp (EApp (EVar "go") (EVar "close")) (ELit (LInt 8)))))
(DData Private "EarlyEnd" () ((variant "EarlyEnd" (ConNamed (field "hashes" (TyCon "Int")) (field "open" (TyCon "Int")) (field "close" (TyCon "Int")) (field "stray" (TyCon "Int"))))) ())
(DTypeSig false "earlyEndOf" (TyFun (TyCon "RawScan") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "EarlyEnd"))))))))
(DFunDef false "earlyEndOf" ((PVar "scan") (PVar "ends") (PVar "errorAt") (PVar "needsOpener") (PVar "i")) (EBlock (DoLet false false (PVar "chars") (EFieldAccess (EVar "scan") "rsChars")) (DoLet false false (PVar "len") (EFieldAccess (EVar "scan") "rsLen")) (DoLet false false (PVar "hashes") (EApp (EApp (EVar "hashesOfToken") (EVar "scan")) (EVar "i"))) (DoLet false false (PVar "open") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "scan") "rsOffs"))) (DoLet false false (PVar "close") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "ends"))) (DoLet false false (PVar "held") (EBinOp "&&" (EBinOp ">" (EVar "hashes") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EVar "holdsOpener") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EBinOp "+" (EBinOp "+" (EVar "open") (ELit (LInt 2))) (EVar "hashes"))) (EBinOp "-" (EBinOp "-" (EVar "close") (ELit (LInt 1))) (EVar "hashes"))))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "hashes") (ELit (LInt 0))) (EBinOp "&&" (EVar "needsOpener") (EApp (EVar "not") (EVar "held")))) (EVar "None") (EBlock (DoLet false false (PVar "stray") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "intendedClose") (EVar "chars")) (EVar "len")) (EVar "hashes")) (EFieldAccess (EVar "scan") "rsOffs")) (EVar "ends")) (EVar "errorAt")) (EVar "open")) (EVar "close"))) (DoLet false false (PVar "signed") (EBinOp "||" (EBinOp "||" (EVar "held") (EApp (EVar "not") (EApp (EApp (EApp (EVar "endsUse") (EVar "chars")) (EVar "len")) (EVar "close")))) (EApp (EApp (EApp (EVar "endsUse") (EVar "chars")) (EVar "len")) (EBinOp "+" (EBinOp "+" (EVar "stray") (ELit (LInt 1))) (EVar "hashes"))))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "stray") (ELit (LInt 0))) (EVar "signed")) (EApp (EVar "Some") (ERecordCreate "EarlyEnd" ((fa "hashes" (EVar "hashes")) (fa "open" (EVar "open")) (fa "close" (EVar "close")) (fa "stray" (EVar "stray"))))) (EVar "None"))))))))
(DTypeSig false "earlyEndIn" (TyFun (TyCon "RawScan") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "EarlyEnd")))))))
(DFunDef false "earlyEndIn" ((PVar "scan") (PVar "ends") (PVar "firstError") (PVar "errorAt")) (ELetGroup ((lgb "early" (clause ((PVar "needsOpener") (PVar "i")) (EApp (EApp (EApp (EApp (EApp (EVar "earlyEndOf") (EVar "scan")) (EVar "ends")) (EVar "errorAt")) (EVar "needsOpener")) (EVar "i")))) (lgb "holder" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "scan") "rsToks"))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "early") (EVar "True")) (EVar "i")) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EVar "found"))) (arm (PCon "None") () (EApp (EVar "holder") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "lastHashed" (clause ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EIf (EBinOp ">" (EApp (EApp (EVar "hashesOfToken") (EVar "scan")) (EVar "i")) (ELit (LInt 0))) (EVar "i") (EIf (EVar "otherwise") (EApp (EVar "lastHashed") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EMatch (EApp (EVar "holder") (ELit (LInt 0))) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EVar "found"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "last") (EApp (EVar "lastHashed") (EBinOp "-" (EVar "firstError") (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "<" (EVar "last") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EVar "early") (EVar "False")) (EVar "last")))))))))
(DTypeSig true "rawStringEndedEarly" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Array") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "ParseDiagnostic"))))))))
(DFunDef false "rawStringEndedEarly" ((PVar "src") (PVar "index") (PVar "toks") (PVar "offs") (PVar "ends")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "src"))) (DoLet false false (PVar "scan") (ERecordCreate "RawScan" ((fa "rsChars" (EVar "chars")) (fa "rsLen" (EApp (EVar "arrayLength") (EVar "chars"))) (fa "rsToks" (EVar "toks")) (fa "rsOffs" (EVar "offs"))))) (DoExpr (EIf (EApp (EApp (EVar "hashedFrom") (EVar "scan")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "earlyEndDiagnostic") (EVar "scan")) (EMethodRef "index")) (EApp (EVar "ends") (ELit LUnit))) (EVar "None")))))
(DTypeSig false "hashedFrom" (TyFun (TyCon "RawScan") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "hashedFrom" ((PVar "scan") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "scan") "rsToks"))) (EVar "False") (EIf (EBinOp ">" (EApp (EApp (EVar "hashesOfToken") (EVar "scan")) (EVar "i")) (ELit (LInt 0))) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "hashedFrom") (EVar "scan")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "earlyEndDiagnostic" (TyFun (TyCon "RawScan") (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "ParseDiagnostic"))))))
(DFunDef false "earlyEndDiagnostic" ((PVar "scan") (PVar "index") (PVar "ends")) (EBlock (DoLet false false (PVar "firstError") (EApp (EApp (EVar "lexErrorFrom") (EFieldAccess (EVar "scan") "rsToks")) (ELit (LInt 0)))) (DoLet false false (PVar "errorAt") (EIf (EBinOp "<" (EVar "firstError") (EApp (EVar "arrayLength") (EFieldAccess (EVar "scan") "rsToks"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "firstError")) (EFieldAccess (EVar "scan") "rsOffs")) (EFieldAccess (EVar "scan") "rsLen"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PRec "EarlyEnd" ((rf "hashes" None) (rf "open" None) (rf "close" None) (rf "stray" None)) false)) (EApp (EApp (EApp (EApp (EVar "locateParseProblem") (EApp (EMethodRef "index") (ELit LUnit))) (EBinOp "-" (EBinOp "-" (EVar "close") (ELit (LInt 1))) (EVar "hashes"))) (EVar "close")) (EApp (EApp (EApp (EVar "RawStringEndsEarly") (EVar "hashes")) (EApp (EApp (EVar "lineOfOffset") (EApp (EMethodRef "index") (ELit LUnit))) (EVar "open"))) (EApp (EApp (EVar "lineOfOffset") (EApp (EMethodRef "index") (ELit LUnit))) (EVar "stray")))))) (EApp (EApp (EApp (EApp (EVar "earlyEndIn") (EVar "scan")) (EVar "ends")) (EVar "firstError")) (EVar "errorAt"))))))
(DTypeSig true "prescanDiagnostic" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Array") (TyCon "Int"))) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnostic")))))))))
(DFunDef false "prescanDiagnostic" ((PVar "src") (PVar "index") (PVar "toks") (PVar "offs") (PVar "ends") (PVar "srcLen")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "found")) (EApp (EApp (EVar "optionOr") (EVar "found")) (EApp (EApp (EApp (EApp (EApp (EVar "rawStringEndedEarly") (EVar "src")) (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EVar "ends"))))) (EApp (EApp (EApp (EApp (EApp (EVar "prescanRules") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (EVar "srcLen"))))
(DTypeSig false "prescanRules" (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Array") (TyCon "Int"))) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnostic"))))))))
(DFunDef false "prescanRules" ((PVar "index") (PVar "toks") (PVar "offs") (PVar "ends") (PVar "srcLen")) (EBlock (DoLet false false (PVar "hits") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prescanWalk") (EVar "toks")) (EVar "offs")) (EApp (EVar "arrayLength") (EVar "toks"))) (ELit (LInt 0))) (ELit (LInt 0))) (EVar "True")) (EVar "True")) (EVar "False")) (EVar "prescanNoHits"))) (DoLet false false (PVar "beIdx") (EFieldAccess (EVar "hits") "phBangEq")) (DoLet false false (PVar "lmIdx") (EFieldAccess (EVar "hits") "phMut")) (DoLet false false (PVar "recIdx") (EFieldAccess (EVar "hits") "phRecord")) (DoLet false false (PVar "ckIdx") (EFieldAccess (EVar "hits") "phCtxKw")) (DoLet false false (PVar "fnIdx") (EFieldAccess (EVar "hits") "phFunction")) (DoLet false false (PVar "ilIdx") (EFieldAccess (EVar "hits") "phInlineLet")) (DoLet false false (PVar "coIdx") (EFieldAccess (EVar "hits") "phCaseOf")) (DoLet false false (PVar "caIdx") (EFieldAccess (EVar "hits") "phCaseArms")) (DoLet false false (PVar "btIdx") (EFieldAccess (EVar "hits") "phBacktick")) (DoLet false false (PVar "wiIdx") (EFieldAccess (EVar "hits") "phWith")) (DoLet false false (PVar "mwIdx") (EFieldAccess (EVar "hits") "phMatchWith")) (DoLet false false (PVar "ssIdx") (EFieldAccess (EVar "hits") "phStarStar")) (DoLet false false (PVar "forIdx") (EFieldAccess (EVar "hits") "phForLoop")) (DoLet false false (PVar "sigIdx") (EFieldAccess (EVar "hits") "phHsSig")) (DoLet false false (PVar "bcIdx") (EFieldAccess (EVar "hits") "phBlockComment")) (DoLet false false (PVar "bbIdx") (EFieldAccess (EVar "hits") "phBraceBlock")) (DoLet false false (PVar "fkwIdx") (EFieldAccess (EVar "hits") "phForeignKw")) (DoExpr (EMatch (EApp (EApp (EVar "prescanLexError") (EVar "toks")) (EFieldAccess (EVar "hits") "phLex")) (arm (PCon "Some" (PTuple (PVar "leIdx") (PVar "leMsg"))) () (EBlock (DoLet false false (PTuple (PVar "at") (PVar "said")) (EMatch (EVar "leMsg") (arm (PCon "UnexpectedCharacter" (PLit (LString ";"))) () (EApp (EApp (EVar "optionOr") (ETuple (EVar "leIdx") (EVar "semicolonMsg"))) (EApp (EApp (EVar "foreignHead") (EVar "toks")) (EVar "leIdx")))) (arm PWild () (ETuple (EVar "leIdx") (EVar "leMsg"))))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "said")) (EVar "at")))))) (arm (PCon "None") () (EIf (EBinOp ">=" (EVar "beIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "BadNeq")) (EVar "beIdx"))) (EIf (EBinOp ">=" (EVar "lmIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EVar "GenericParse") (EVar "letMutRemovedMsg"))) (EVar "lmIdx"))) (EIf (EBinOp ">=" (EVar "recIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EVar "GenericParse") (EVar "recordRemovedMsg"))) (EVar "recIdx"))) (EIf (EBinOp ">=" (EVar "ckIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EVar "ReservedKeyword") (EApp (EVar "contextualKwName") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "ckIdx"))))) (EVar "ckIdx"))) (EIf (EBinOp ">=" (EVar "fnIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EApp (EVar "functionKind") (EVar "toks")) (EVar "fnIdx"))) (EVar "fnIdx"))) (EIf (EBinOp ">=" (EVar "ilIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EVar "GenericParse") (EVar "inlineLetMissingInMsg"))) (EVar "ilIdx"))) (EIf (EBinOp ">=" (EVar "coIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "hsCaseOfMsg")) (EVar "coIdx"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "caIdx") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "caseArmsOnLaterLine") (EApp (EMethodRef "index") (ELit LUnit))) (EVar "toks")) (EVar "offs")) (EVar "caIdx"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EVar "GenericParse") (EVar "caseArmsMsg"))) (EVar "caIdx"))) (EIf (EBinOp ">=" (EVar "btIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EVar "GenericParse") (EVar "backtickInfixMsg"))) (EVar "btIdx"))) (EIf (EBinOp ">=" (EVar "mwIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "matchWithMsg")) (EVar "mwIdx"))) (EIf (EBinOp ">=" (EVar "wiIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EApp (EVar "withKind") (EVar "toks")) (EVar "wiIdx"))) (EVar "wiIdx"))) (EIf (EBinOp ">=" (EVar "bcIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "blockCommentMsg")) (EVar "bcIdx"))) (EIf (EBinOp ">=" (EVar "ssIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "starStarMsg")) (EVar "ssIdx"))) (EIf (EBinOp ">=" (EFieldAccess (EVar "hits") "phHsOperator") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EVar "hsOperatorMsg") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EFieldAccess (EVar "hits") "phHsOperator")))) (EFieldAccess (EVar "hits") "phHsOperator"))) (EIf (EBinOp ">=" (EVar "sigIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "hsSigMsg")) (EVar "sigIdx"))) (EIf (EBinOp ">=" (EVar "bbIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "braceBlockMsg")) (EVar "bbIdx"))) (EIf (EBinOp ">=" (EVar "fkwIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EApp (EVar "foreignKwMsg") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "fkwIdx")))) (EVar "fkwIdx"))) (EIf (EBinOp ">=" (EVar "forIdx") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "forLoopMsg")) (EVar "forIdx"))) (EVar "None"))))))))))))))))))))))))
