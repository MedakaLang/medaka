# META
source_lines=2442
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/parse_exprs.mdk - the grammar of expressions, statements,
-- guards and `where` groups.  The operator ladder (`binLevel`), the blocks and the
-- bracketed forms call one another, so they are one recursive family.
-- `binLevel` reads the raw `ParserE` representation, which allocates nothing at a
-- level that has no operator.

import frontend.parse_hints.{matchContinuationHint}
import frontend.parse_prescan.{letMutRemovedMsg}
import frontend.parse_foreign.{recordNeedsCtorMsg, recordParamMsg}
import frontend.parse_engine.{
  PR(..), PFail(..), ParserE(..), Parser, ParseContext, ParseMark, runPWith,
  contextTokens, contextOffsets, contextLineStarts, contextHasTab, contextP,
  getPos, peekTok, peekP, peek2P, advance, emit, expectTok, failP, fatalP,
  fatalProblemAtP, fatalAtP, orElse as parseOrElse, orElseFrom, many, sepBy1,
  sepThen, mark, rewind, locOfSpan, spanLoc, depthOf, withDepth,
  recordUnitStart, forgetLatestUnitStart, unexpectedTokenMsg, forgetDiscarded,
  discardedBeyond, noteDiscarded
}
import frontend.parse_diagnostic.{ParseDiagnosticKind(..)}
import support.ordmap.{omEmpty, omHasKey, omInsert}
import frontend.ast.{
  unplaced, guardMiss, OpPlace(..), TyConOrigin(..), noBinderId, unminted,
  negateLiteral, Lit(..), Ty(..), Pat(..), Guard(..), Arm(..), DoStmt(..),
  InterpPart(..), GuardArm(..), FieldAssign(..), Section(..), FunClause(..),
  LetBind(..), Expr(..), Loc(..), noDeclLoc
}
import frontend.lexer.{Token(..), isThenTok}
import frontend.lex_token.{
  isBracketCloseTok, isBracketOpenTok, isCloseDelim, isDeferTok, isEqualTok,
  isLayoutTok, isLineEndTok, isTUpperTok
}
import support.util.{reverseL, joinWith}
import list.{last}
import frontend.parse_names.{
  identNameP, optTrailingComma, optTrailingCommaTuple, skipNewlines,
  operatorPlace, placeOfToken, isCtorName, aliasAdvice, maxNestDepth,
  nestTooDeepMsg, upperQualTail
}
import frontend.parse_patterns.{
  lamParamPats, exprToParams, exprToPat, punLabel, stripLoc, stripLoc1,
  isIntMinLit, asAtOrElse, noPatternHere, parseArmPat, parsePat,
  reservedKeywordMsg, parseParamPat
}
import frontend.parse_types.{annotTail, parseTy}

located : Parser Expr -> Parser Expr
located p = defer
  s <- getPos
  e <- p
  q <- getPos
  loc <- spanLoc s q
  deferPure (ELoc loc e)

-- ── Expressions ─────────────────────────────────────────────────────────
-- ladder: lam → or → and → cmp → cons → append → add → mul → app → postfix → atom
--
-- A recursive production is wrapped in `ParserE` (here and below) rather than built by
-- chaining binds: a value that reads itself while it initialises is rejected as
-- `T-CYCLIC-VALUE` (I3), and the lambda held by the constructor is read only when called.
parseExpr : Parser Expr
parseExpr = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      e <- parseAssign
      annotOpt e)
    pos)

-- `:=` reference assignment (mutation). Looser than lambda so the RHS may be a
-- full lambda (`r := x => x`), right-associative (`a := b := c` ⇒ `a := (b := c)`)
-- like OCaml. `desugar.mdk` lowers it to a call of the runtime's ref write, so an
-- `EBinOp ":="` node survives resolve/typecheck only up to that lowering.
parseAssign : Parser Expr
parseAssign = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      e <- parseLam
      assignOpt e)
    pos)

assignTail : Expr -> Parser Expr
assignTail lhs = located (assignTailRaw lhs)

-- The RHS reads via `parseRhsExpr`, not a bare `parseAssign`: `:=` is a layout
-- herald (LAYOUT-SEMANTICS.md §7.1) exactly as `=>` is — it is absent from the
-- lexer's `canEndExpr`, so `r :=⏎  rhs` opens a bare-INDENT block that
-- `parseAssign` has no TIndent case to read.  The same production the decl body
-- (`parseBody`), a let/where RHS, and `lamBody` already use.
--
-- Before this, an indented RHS died on the generic *"unexpected `:=`; expected a
-- dedent"* — §12 item 5's "the lexer heralds it correctly but the parser cannot
-- consume it" ⇒ a PARSER bug, not a lexer one.  It also made `medaka lint --fix`
-- DESTROY SOURCE: a fix reprints the whole decl through `tools/printer.mdk`, whose
-- the printer's hang-after-separator layout legitimately drops a wide def-body below its separator, so any decl
-- whose body was a `:=` with a wide RHS came back unparseable while `--fix`
-- reported success and exited 0.
--
-- Right-associativity is preserved: `parseRhsExpr` falls back to `parseExpr`,
-- which routes to `parseAssign`, so `a := b := c` still nests right.  (It also
-- admits a trailing annotation on the RHS — `r := e : T` — which bare
-- `parseAssign` did not; that matches every other RHS position.)
assignTailRaw : Expr -> Parser Expr
assignTailRaw lhs = defer
  op <- operatorPlace
  expectTok TColonEq
  rhs <- parseRhsExpr
  deferPure (EBinOp ":=" lhs rhs op)

-- Each optional tail is taken only when its introducing token is next.  Nothing but
-- an assignment follows an expression with `:=`, so a failure after it is final.
annotOpt : Expr -> Parser Expr
annotOpt e = ParserE (ctx pos => match peekTok (contextTokens ctx) pos
  TColon => runPWith ctx (parseOrElse (annotTail e) (deferPure e)) pos
  _ => POk e pos)

assignOpt : Expr -> Parser Expr
assignOpt e = ParserE (ctx pos => match peekTok (contextTokens ctx) pos
  TColonEq => runPWith ctx (assignTail e) pos
  _ => POk e pos)

parseLam : Parser Expr
parseLam = ParserE (ctx pos =>
  exprThenPat
    parsePipe
    isFatArrowTok
    exprToParams
    lamParamPats
    (ps => located (lamBody ps))
    POk
    ctx
    pos)

-- The left side of what may be a binding is read as an expression, [asExpr],
-- because only the [arrow] after it says that it is a binding, and [toPat] turns
-- it into a pattern.  The expression grammar lacks some of what a pattern has: a
-- record pattern's `...`, a range outside brackets, a list with a range among its
-- elements.  When the expression reading gives up on something, or reaches the
-- arrow with an expression that is no pattern, the text is read again as a
-- pattern, [asPat].  [onPat] goes on from the arrow.  When neither reading gives a
-- pattern with the arrow after it, what the expression made of the text stands,
-- its failure included, and [onExpr] goes on from it.
exprThenPat : Parser Expr ->
  (Token -> Bool) ->
  (Expr -> Option a) ->
  Parser a ->
  (a -> Parser b) ->
  (Expr -> Int -> PR b) ->
  ParseContext ->
  Int ->
  PR b
exprThenPat asExpr arrow toPat asPat onPat onExpr ctx pos =
  let atStart = mark ctx
  match runPWith ctx asExpr pos
    POk e q if arrow (peekTok (contextTokens ctx) q) => match toPat e
      Some p => runPWith ctx (onPat p) q
      None => match patBefore ctx atStart arrow asPat pos
        Ok (p, end) => runPWith ctx (onPat p) end
        Err stop => PFatal (FailMsg "expected a pattern") stop
    read if gaveUp ctx pos read => match patBefore ctx atStart arrow asPat pos
      Ok (p, end) => runPWith ctx (onPat p) end
      Err _ => thenPR read onExpr
    read => thenPR read onExpr

-- [asPat] read at [pos], when [arrow] comes after it.  Otherwise the context is
-- left as it was found, and [Err stop] is the furthest token the reading reached:
-- the one no pattern has there.
patBefore : ParseContext ->
  ParseMark ->
  (Token -> Bool) ->
  Parser a ->
  Int ->
  Result Int (a, Int)
patBefore ctx atStart arrow asPat pos =
  let found = mark ctx
  let discarded = discardedBeyond ctx (-1)
  rewind atStart
  match runPWith ctx asPat pos
    POk p q if arrow (peekTok (contextTokens ctx) q) => Ok (p, q)
    read =>
      let q = stopOf read
      let stop = option q snd (discardedBeyond ctx q)
      rewind found
      forgetDiscarded ctx
      each ((f, at) => noteDiscarded ctx f at) discarded
      Err stop

-- The token a reading stopped at.
stopOf : PR a -> Int
stopOf (POk _ q) = q
stopOf (PErr _ q) = q
stopOf (PFatal _ q) = q

thenPR : PR a -> (a -> Int -> PR b) -> PR b
thenPR (POk x q) k = k x q
thenPR (PErr f q) _ = PErr f q
thenPR (PFatal f q) _ = PFatal f q

-- Did an expression reading that began at [start] fail past its first token, drop
-- an item that failed further on (`many`), or stop at a token that only a pattern
-- has there?  Text that begins no expression begins no pattern, and text nested past
-- the cap is past it as a pattern too, as text that runs to the end of the source
-- holds no arrow outside its brackets: without those cases each of the enclosing
-- brackets would read the whole text again.
gaveUp : ParseContext -> Int -> PR a -> Bool
gaveUp ctx _ (POk _ q) = match discardedBeyond ctx q
  Some (_, far) => not (atSourceEnd ctx far)
  None => isPatOnlyTok (peekTok (contextTokens ctx) q)
gaveUp ctx start (PErr _ q) =
  let far = option q snd (discardedBeyond ctx q)
  far > start && not (atSourceEnd ctx far)
gaveUp ctx _ (PFatal f q) =
  let far = option q snd (discardedBeyond ctx q)
  not (atSourceEnd ctx far) && not (isNestTooDeep f)

isNestTooDeep : PFail -> Bool
isNestTooDeep (FailMsg msg) = msg == nestTooDeepMsg
isNestTooDeep _ = False

-- Whether nothing but the end of the last line follows token [q].
atSourceEnd : ParseContext -> Int -> Bool
atSourceEnd ctx q =
  let toks = contextTokens ctx
  match peekTok toks q
    TEof => True
    TNewline => peekTok toks (q + 1) == TEof
    _ => False

isPatOnlyTok : Token -> Bool
isPatOnlyTok (TEllipsis | TDotDot | TDotDotEq) = True
isPatOnlyTok _ = False

isFatArrowTok : Token -> Bool
isFatArrowTok TFatArrow = True
isFatArrowTok _ = False

isLArrowTok : Token -> Bool
isLArrowTok TLArrow = True
isLArrowTok _ = False

-- The body reads via `parseRhsExpr`, not a bare `parseExpr`: `=>` is a layout
-- herald (LAYOUT-SEMANTICS.md §7.1) — it is absent from the lexer's
-- `canEndExpr`, so `g x =>⏎  body` opens a bare-INDENT block, and a bare
-- `parseExpr` has no TIndent case to read it.  Same production the decl body
-- (`parseBody`) and a let/where RHS (`parseRhsExpr`) already use.
lamBody : List Pat -> Parser Expr
lamBody ps = defer
  expectTok TFatArrow
  body <- parseRhsExpr
  deferPure (ELam ps body)

-- ── The binary-operator ladder ──────────────────────────────────────────
-- Levels, loosest first: 1 `|>`, 2 `>>` `<<`, 3 `||`, 4 `&&`, 5 the
-- comparisons, 6 `::`, 7 `++`, 8 `+` `-`, 9 `*` `/` `%`.  Every level is
-- left-associative except `::`, which is right-associative.  The operands of
-- level 9 are `parseUnary`.  0 means "not a binary operator".
binLevelOf : Token -> Int
binLevelOf TPipeRight = 1
binLevelOf TRCompose = 2
binLevelOf TLCompose = 2
binLevelOf TOr = 3
binLevelOf TAnd = 4
binLevelOf TEqEq = 5
binLevelOf TNeq = 5
binLevelOf TLt = 5
binLevelOf TGt = 5
binLevelOf TLeq = 5
binLevelOf TGeq = 5
binLevelOf TCons = 6
binLevelOf TPlusPlus = 7
binLevelOf TPlus = 8
binLevelOf TMinus = 8
binLevelOf TMinusTight = 8
binLevelOf TStar = 9
binLevelOf TSlash = 9
binLevelOf TMod = 9
binLevelOf _ = 0

binOpName : Token -> String
binOpName TPipeRight = "|>"
binOpName TRCompose = ">>"
binOpName TLCompose = "<<"
binOpName TOr = "||"
binOpName TAnd = "&&"
binOpName TEqEq = "=="
binOpName TNeq = "/="
binOpName TLt = "<"
binOpName TGt = ">"
binOpName TLeq = "<="
binOpName TGeq = ">="
binOpName TCons = "::"
binOpName TPlusPlus = "++"
binOpName TStar = "*"
binOpName TSlash = "/"
binOpName TMod = "%"
binOpName TPlus = "+"
binOpName TMinus = "-"
binOpName TMinusTight = "-"
binOpName _ = panic "binOpName: not a binary operator"

pipeLevel : Int
pipeLevel = 1

consLevel : Int
consLevel = 6

mulLevel : Int
mulLevel = 9

parsePipe : Parser Expr
parsePipe = ParserE (binLevel pipeLevel)

-- One level of the ladder, over the raw `ParserE` representation rather than
-- `defer`-notation: an operand that no operator of this level follows passes
-- up as the very `PR` its level returned, so a descent through all nine levels
-- allocates nothing of its own.
binLevel : Int -> ParseContext -> Int -> PR Expr
binLevel lvl0 ctx pos = go lvl0
  where
    go lvl
      | lvl > mulLevel = runPWith ctx parseUnary pos
      | otherwise = binLevelRest lvl ctx (go (lvl + 1))

binLevelRest : Int -> ParseContext -> PR Expr -> PR Expr
binLevelRest lvl ctx (r@(POk x pos)) =
  binTry lvl ctx r x pos (peekTok (contextTokens ctx) pos)
binLevelRest _ _ r = r

-- `r` is `POk x pos`, handed back unchanged when `t` is not this level's.
binTry : Int -> ParseContext -> PR Expr -> Expr -> Int -> Token -> PR Expr
binTry lvl ctx r x pos t
  | binLevelOf t == lvl =
    let saved = mark ctx
    binRhs saved lvl ctx x pos t (binLevel (binRhsLevel lvl) ctx (pos + 1))
  | otherwise = r

binRhsLevel : Int -> Int
binRhsLevel lvl
  | lvl == consLevel = lvl
  | otherwise = lvl + 1

-- A right operand that fails is the failure of the whole: no rule reads an operator
-- after an expression but this one, so the left operand alone would only be refused
-- at the operator, which is not where the mistake is.  `::` stops after one operator
-- because its right operand already took the rest of the chain.
binRhs : ParseMark ->
  Int ->
  ParseContext ->
  Expr ->
  Int ->
  Token ->
  PR Expr ->
  PR Expr
binRhs _ lvl ctx x pos t (POk y q) =
  binNext lvl ctx (POk (EBinOp (binOpName t) x y (placeOfToken ctx pos)) q)
binRhs saved _ ctx _ pos t (PErr _ q)
  | q == pos + 1 =
    rewind saved
    PFatal
      (FailMsg (missingOperandMsg t (peekTok (contextTokens ctx) q)))
      (committedErrorPos ctx q)
binRhs saved _ _ _ _ _ ry =
  rewind saved
  ry

-- What to say when no operand follows the binary operator [op], given the token that
-- stands where it should. Before a `)` the writer most likely meant a section, which
-- other languages write by leaving the operand out.
missingOperandMsg : Token -> Token -> String
missingOperandMsg _ TRParen =
  "expected an expression after the binary operator; a section that leaves out its right operand puts `_` there, as in `(1 + _)`"
missingOperandMsg op found
  | isLineEndTok found || isCloseDelim found || found == TComma =
    "expected an expression after the binary operator"
  | otherwise =
    "\{unexpectedTokenMsg found}; expected an expression after `\{binOpName op}`"

binNext : Int -> ParseContext -> PR Expr -> PR Expr
binNext lvl ctx r
  | lvl == consLevel = r
  | otherwise = binLevelRest lvl ctx r

-- 2^62 written without a sign is the one `TInt` that is really a wide literal:
-- the lexer admits it for `-4611686018427387904`'s sake and it has wrapped to
-- `intMinLit`, so the positive position rebuilds it as the halves of 2^62.
intMinAsWide : String -> Expr
intMinAsWide lx = EWideLit 1073741824 0 unminted lx

-- unary minus, tighter than `*` (a leading `-` in operand position)
parseUnary : Parser Expr
parseUnary = defer
  t <- peekP
  unaryFor t

unaryFor : Token -> Parser Expr
unaryFor TMinus = negUnary
unaryFor TMinusTight = negUnary
unaryFor TBang = defer
  op <- operatorPlace
  advance
  e <- parseUnary
  deferPure (EUnOp "!" e op)
unaryFor _ = parseInfix

-- `-` in operand position.  A directly-following 2^62 literal is FUSED into a
-- single negative `ENumLit` (the token already carries `intMinBound`), which is
-- both the value `EUnOp "-"` would have computed and the only shape that keeps
-- `-4611686018427387904` writable now that the bare literal is rejected.  Same
-- fusion `negLitArgFor` already does for a tight negative argument.  Anything
-- else keeps the ordinary `EUnOp "-"` shape.
negUnary : Parser Expr
negUnary = defer
  t2 <- peek2P
  negUnaryFor t2

negUnaryFor : Token -> Parser Expr
negUnaryFor (TInt n lx)
  | isIntMinLit n = located (defer
    advance
    advance
    deferPure (ENumLit n unminted ("-" ++ lx)))
negUnaryFor _ = located (defer
  op <- operatorPlace
  advance
  e <- parseUnary
  deferPure (EUnOp "-" e op))

-- backtick infix application (``a `div` b``) has been removed.  The lexer still
-- produces `TBacktickIdent` as a sentinel; a pre-grammar scan surfaces a located
-- hint pointing at the backtick operator.
parseInfix : Parser Expr
parseInfix = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      parseApp)
    pos)

parseApp : Parser Expr
parseApp = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      head <- parseAspat
      args <- many (appArg head)
      deferPure (applyAll head args))
    pos)

-- One application argument.  Normally an aspat, but a TIGHT negative literal
-- (`f -1` / `f -1.5`, lexed as TMinusTight INT/FLOAT) is grabbed as a
-- negative-numeric argument when the application HEAD is non-numeric.  A numeric
-- head (`5 -1`) never grabs, so the TMinusTight falls through to the
-- binary-minus level (`binLevel`) and stays subtraction (Rule C, head-gated).
appArg : Expr -> Parser Expr
appArg head = ParserE (ctx pos => appArgR head ctx pos)

-- End-of-arguments fast path.  `many (appArg …)` ends every application with a
-- failing attempt whose error it discards, so for a token that cannot start an
-- argument the whole chain is a PErr at `pos`.  The one exception is the nesting
-- cap: the nesting-capped atom parser returns PFatal before it looks at the token, so the
-- chain runs whenever the depth counter is at the cap.
appArgR : Expr -> ParseContext -> Int -> PR Expr
appArgR head ctx pos =
  if appArgStops (peekTok (contextTokens ctx) pos)
    && depthOf ctx < maxNestDepth then
    PErr (FailMsg "expected an application argument") pos
  else
    appArgFor head (peekTok (contextTokens ctx) pos) ctx pos

-- `negLitArg` reads on only at a tight minus and `derefArg` only at `!`: at any
-- other token both fail where they stand, and the chain's answer is `parseAspat`'s.
appArgFor : Expr -> Token -> ParseContext -> Int -> PR Expr
appArgFor head TMinusTight ctx pos = runPWith ctx (appArgChain head) pos
appArgFor head TBang ctx pos = runPWith ctx (appArgChain head) pos
appArgFor _ _ ctx pos = orElseFrom parseAspat ctx pos

appArgChain : Expr -> Parser Expr
appArgChain head =
  parseOrElse (negLitArg head) (parseOrElse derefArg parseAspat)

-- Tokens that no argument alternative accepts without a fatal outcome.
appArgStops : Token -> Bool
appArgStops TEof = True
appArgStops TNewline = True
appArgStops TDedent = True
appArgStops TRParen = True
appArgStops TRBracket = True
appArgStops TRBrace = True
appArgStops TComma = True
appArgStops _ = False

-- #1739 half A: `!` (Ref-dereference) binds TIGHTER than application, so `f !r`
-- is `f (!r)` — the OCaml-standard Ref ergonomics this bite exists to deliver.
-- Without this arm `!` sits at `parseUnary`, BELOW application, and every
-- argument-position read needs parens (`f (!r)`) where `.value` needed none
-- (`f r.value`) — which would make the spelling this bite introduces clumsier
-- than the one it replaces, at ~a third of the Ref reads in the tree.
--
-- Unambiguous, and only because half B already ran: `!=` is now its own `TBangEq`
-- token, so a `TBang` in argument position can ONLY begin a unary deref. There is
-- no binary `!`, so no `a ! b` reading competes for it.
--
-- The operand is an ASPAT, not a `parseUnary` — `!` takes exactly one atom, the
-- same shape the tight-negative-literal arm above takes. `!!r` (deref of a deref)
-- therefore needs parens; that is deliberate, since `!` chains are vanishingly
-- rare and the alternative re-opens the greedy-operand ambiguity `-` had.
derefArg : Parser Expr
derefArg = defer
  t <- peekP
  derefArgFor t

derefArgFor : Token -> Parser Expr
derefArgFor TBang = defer
  op <- operatorPlace
  advance
  e <- parseAspat
  deferPure (EUnOp "!" e op)
derefArgFor _ = failP "not a tight deref argument"

-- The numeric-head test (`headIsNumeric`) walks the head's ELoc chain, so it runs
-- only once the next token is TMinusTight, the one token it can change the answer for.
negLitArg : Expr -> Parser Expr
negLitArg head = defer
  t <- peekP
  negLitArgGate head t

negLitArgGate : Expr -> Token -> Parser Expr
negLitArgGate head TMinusTight =
  if headIsNumeric head then
    failP "numeric head: tight minus stays subtraction"
  else
    negLitArgTight
negLitArgGate _ _ = failP "not a tight negative literal argument"

negLitArgTight : Parser Expr
negLitArgTight = defer
  t2 <- peek2P
  negLitArgFor TMinusTight t2

negLitArgFor : Token -> Token -> Parser Expr
negLitArgFor TMinusTight (TInt n lx) = defer
  advance
  advance
  deferPure (ENumLit (negateLiteral n) unminted ("-" ++ lx))
negLitArgFor TMinusTight (TWideInt hi lo lx) = located (defer
  op <- operatorPlace
  advance
  advance
  deferPure (EUnOp "-" (EWideLit hi lo unminted lx) op))
negLitArgFor TMinusTight (TFloat f) = defer
  advance
  advance
  deferPure (ELit (LFloat (negate f)))
negLitArgFor _ _ = failP "not a tight negative literal argument"

-- Is the application head a numeric literal (so a following `-N` is subtraction,
-- not a negative argument)?  Strip the transparent ELoc wrapper first.
headIsNumeric : Expr -> Bool
headIsNumeric (ELoc _ e) = headIsNumeric e
headIsNumeric (ENumLit _ _ _) = True
headIsNumeric (EWideLit _ _ _ _) = True
headIsNumeric (ELit (LInt _)) = True
headIsNumeric (ELit (LFloat _)) = True
headIsNumeric _ = False

-- the as-pattern operator level (expr_aspat): `IDENT AS_AT postfix` → EAsPat
-- (a binding-LHS as-pattern, e.g. a lambda param `xs@rest =>`); else a postfix.
-- AS_AT is only emitted by the lexer when `@` directly follows an identifier.
parseAspat : Parser Expr
parseAspat = ParserE (ctx pos => asAtOrElse parseAspatAt parsePostfix ctx pos)

parseAspatAt : Parser Expr
parseAspatAt = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      located parseAspatAtRaw)
    pos)

parseAspatAtRaw : Parser Expr
parseAspatAtRaw = defer
  x <- identNameP
  expectTok TAsAt
  sub <- parsePostfix
  deferPure (EAsPat x sub)

applyAll : Expr -> List Expr -> Expr
applyAll head args = fold EApp head args

parsePostfix : Parser Expr
parsePostfix = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      e <- parseAtom
      postfixTail e)
    pos)

postfixTail : Expr -> Parser Expr
postfixTail e = ParserE (ctx pos => postfixTailR e ctx pos)

-- Only `[`-tight and `.` continue a postfix chain, and nothing else follows an
-- expression with either: a tail that fails is the failure of the whole.  Were [e]
-- the answer there, each expression that ends in [e] (an `else` branch, the body of
-- a `let ... in`) would read the tail again as its own.
postfixTailR : Expr -> ParseContext -> Int -> PR Expr
postfixTailR e ctx pos = match peekTok (contextTokens ctx) pos
  TLBracketTight => runPWith ctx (bracketIndexTail e) pos
  TDot => runPWith ctx (dotTail e) pos
  _ => POk e pos

-- bare `a[i]` postfix indexing (no dot) — fires only on the adjacency-lexed
-- TLBracketTight token, so a spaced `a [i]` (application to a list literal)
-- is untouched. Builds the SAME EIndex node dotTail's `.[i]` produces. Bare
-- slice `a[i..j]`/`a[i..=j]` is deferred (#17) — clean error, not ESlice.
bracketIndexTail : Expr -> Parser Expr
bracketIndexTail e = defer
  expectTok TLBracketTight
  lo <- parseExpr
  t <- peekP
  bracketIndexRest e lo t

bracketIndexRest : Expr -> Expr -> Token -> Parser Expr
bracketIndexRest _ _ TDotDot =
  failP "bare slice `a[i..j]` is not supported; write `a.[i..j]`"
bracketIndexRest _ _ TDotDotEq =
  failP "bare slice `a[i..=j]` is not supported; write `a.[i..=j]`"
bracketIndexRest e lo TRBracket = finishBracketIndex e lo
bracketIndexRest _ _ _ = failP "expected `]` to close the index"

-- shared by `bracketIndexRest`/`indexOrSliceRest`'s closing-`]` clause (#602):
-- both readers land here once the index expression is complete.
finishBracketIndex : Expr -> Expr -> Parser Expr
finishBracketIndex e lo = defer
  advance
  postfixTail (EIndex e lo)

-- after a `.`: a field access `.field`, an index `.[i]`, or a slice `.[lo..hi]`
dotTail : Expr -> Parser Expr
dotTail e = defer
  expectTok TDot
  t <- peekP
  dotFor e t

dotFor : Expr -> Token -> Parser Expr
dotFor e TLBracket = indexOrSlice e
dotFor e (TUpper n) = failP (capitalAfterDotMsg (plainName e) n)
dotFor e _ = defer
  f <- identNameP
  postfixTail (EFieldAccess e f unminted)

plainName : Expr -> Option String
plainName (ELoc _ e) = plainName e
plainName (EVar x) = Some x
plainName _ = None

-- `process.Null`: a capitalised name after a `.` that follows an expression.
-- Only a capitalised module alias is followed by one (`P.Null`), so the message
-- says how to get an alias.
capitalAfterDotMsg : Option String -> String -> String
capitalAfterDotMsg (Some m) n =
  "`\{m}.\{n}` is not a field access, because a field name starts with a lower-case letter; \{aliasAdvice m n}"
capitalAfterDotMsg None n =
  "expected a field name after `.`, which starts with a lower-case letter, and found `\{n}`"

indexOrSlice : Expr -> Parser Expr
indexOrSlice e = defer
  expectTok TLBracket
  lo <- parseExpr
  t <- peekP
  indexOrSliceRest e lo t

indexOrSliceRest : Expr -> Expr -> Token -> Parser Expr
indexOrSliceRest e lo TDotDot = sliceHi e lo False
indexOrSliceRest e lo TDotDotEq = sliceHi e lo True
indexOrSliceRest e lo TRBracket = finishBracketIndex e lo
indexOrSliceRest _ _ _ = failP "expected `..`, `..=` or `]` in the index"

sliceHi : Expr -> Expr -> Bool -> Parser Expr
sliceHi e lo incl = defer
  advance
  hi <- rangeHi
  expectTok TRBracket
  postfixTail (ESlice e lo hi incl)

-- Atom level (expr_atom + the statement-form productions in parser.mly).
-- Wrapped in a transparent ELoc capturing the atom's token span, mirroring
-- parser.mly where every atom and every let/if/match/function/do production is
-- `ELoc (of_pos $startpos $endpos, …)`.  Binop/app/unary/postfix levels stay
-- un-wrapped (exactly like parser.mly's mkbin/`EApp` rules), so their span is
-- implicit from their wrapped leaf operands.
--
-- The engine restores the shared invocation depth on success and both failure
-- constructors; a decrement sequenced through a bind would miss failures.
parseAtom : Parser Expr
parseAtom = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      withDepth maxNestDepth (FailMsg nestTooDeepMsg) (ParserE atomRawLocated))
    pos)

atomRawLocated : ParseContext -> Int -> PR Expr
atomRawLocated ctx pos = match runPWith ctx parseAtomRaw pos
  POk e q => POk (ELoc (locOfSpan ctx pos q) e) q
  PErr f q => PErr f q
  PFatal f q => PFatal f q

parseAtomRaw : Parser Expr
parseAtomRaw = defer
  t <- peekP
  match t
    TInt n lx if isIntMinLit n => emit (intMinAsWide lx)
    TInt n lx => emit (ENumLit n unminted lx)
    TWideInt hi lo lx => emit (EWideLit hi lo unminted lx)
    TFloat f => emit (ELit (LFloat f))
    TString s => emit (ELit (LString s))
    TChar s => emit (ELit (LChar s))
    TByte n => emit (ELit (LByte n))
    TIdent x => emit (EVar x)
    TUpper x => parseUpperAtom x
    TUnderscore => emit (EVar "_")
    TLParen => parseParen
    TLBracket => parseListE
    TLArray => parseArray
    TLBrace => parseRecordUpdate
    TIf => parseIf
    TLet => parseLet
    TMatch => parseMatch
    TDo => parseDo
    TDefer => parseDefer
    TInterpOpen _ => parseInterp
    _ => failP "expected an expression"

-- a constructor (`Upper`) atom, or a record literal `Upper { field = e, … }`
parseUpperAtom : String -> Parser Expr
parseUpperAtom x = defer
  advance
  n <- upperQualTail x
  t <- peekP
  upperTail n t

upperTail : String -> Token -> Parser Expr
upperTail x TLBrace = upperBrace x
upperTail x _ = deferPure (EVar x)

-- After `Con {`: a constructor-tagged variant update `Con { e | f = v, … }`
-- (a `|` follows the leading expr), or the unified `Con { kv_or_e, … }` form,
-- which classifies into a record create (`f = v`
-- fields + puns), a map literal (`k => v` entries), or a set literal (bare
-- elements).  The first expression belongs to either form and is read once, since a
-- second reading at each of nested braces doubles the work per level.
upperBrace : String -> Parser Expr
upperBrace x = defer
  expectTok TLBrace
  t <- peekP
  u <- peek2P
  braceFor x t u

-- By the first two tokens after the brace: no items, a first item that cannot be an
-- update's base, or an expression whose next token decides.  The expression stops at a
-- `=>`: as a lambda, a map's first key that is not a pattern would fail for good, and
-- the brace would never be read as a map.
braceFor : String -> Token -> Token -> Parser Expr
braceFor x TRBrace _ = defer
  advance
  deferPure (ESetLit x [])
braceFor x TIndent _ = braceItems x parseBraceItem
braceFor x (TIdent _) TEqual = braceItems x parseBraceItem
braceFor x _ _ = defer
  start <- getPos
  head <- parsePipe
  t <- peekP
  if t == TPipe || t == TColon then
    variantUpdateTail x (updateBaseFrom start (annotOpt head))
  else
    braceItems x (deferMap (item => (start, item)) (kvKVorElemFor head t))

variantUpdateTail : String -> Parser Expr -> Parser Expr
variantUpdateTail x base = defer
  e <- base
  expectTok TPipe
  fields <- sepBy1 recordFieldExpr (expectTok TComma)
  optTrailingComma
  expectTok TRBrace
  assigns <- updateAssigns e fields
  deferPure (EVariantUpdate x OriginUnresolved e assigns)

-- a kv_or_e item: a record field `f = v`, a map entry `k => v`, or a bare
-- element/pun.  The classification of the whole brace picks the node kind.
data KvItem = KvField String Expr | KvKV Expr Expr | KvElem Expr

-- The items of a brace, the first read by [firstItem].
braceItems : String -> Parser (Int, KvItem) -> Parser Expr
braceItems x firstItem = defer
  first <- firstItem
  rest <- many (sepThen (expectTok TComma) parseBraceItem)
  optTrailingComma
  expectTok TRBrace
  classifyBrace x (first :: rest)

-- An item paired with the token it starts at, where a misplaced one is reported.
parseBraceItem : Parser (Int, KvItem)
parseBraceItem = defer
  p <- getPos
  item <- parseKvOrE
  deferPure (p, item)

-- `IDENT = expr` → field; `key => expr` → map entry; else a bare element.  The
-- key is parsed at the pipe level (like the reference expr_pipe) so a `=>`
-- ends the key rather than starting a lambda.
parseKvOrE : Parser KvItem
parseKvOrE = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      parseOrElse parseKvField (parseOrElse parseKvBlockElem parseKvKVorElem))
    pos)

-- Gate B: a bare-INDENT block as a record-field / set-element value.
parseKvBlockElem : Parser KvItem
parseKvBlockElem = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      e <- parseBracketBlock
      deferPure (KvElem e))
    pos)

parseKvField : Parser KvItem
parseKvField = defer
  p <- getPos
  name <- identNameP
  expectTok TEqual
  e <- committedExpr "expected a record field value after `=`" parseBracketElem
  recordUnitStart 4 p
  deferPure (KvField name e)

parseKvKVorElem : Parser KvItem
parseKvKVorElem = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      e <- parsePipe
      t <- peekP
      kvKVorElemFor e t)
    pos)

kvKVorElemFor : Expr -> Token -> Parser KvItem
kvKVorElemFor e TFatArrow = defer
  advance
  v <- parseExpr
  deferPure (KvKV e v)
kvKVorElemFor e _ = deferPure (KvElem e)

data BraceKind = BraceRecord | BraceMap | BraceSet

-- The first item that is not a bare name decides the kind, since a name is a
-- pun in a record and an element in a set; a brace of names is a set literal,
-- which resolve reads as a record when the head is a constructor.  An item of
-- another kind is reported where it stands, and the failure is fatal because
-- the closing brace is already consumed: no other reading of the text is left.
classifyBrace : String -> List (Int, KvItem) -> Parser Expr
classifyBrace name items = match braceKind (map snd items)
  BraceRecord =>
    braceOf
      name
      BraceRecord
      (ERecordCreate name OriginUnresolved)
      itemField
      items
  BraceMap => braceOf name BraceMap (EMapLit name) itemEntry items
  BraceSet => braceOf name BraceSet (ESetLit name) itemElem items

braceKind : List KvItem -> BraceKind
braceKind [] = BraceSet
braceKind ((KvField _ _) :: _) = BraceRecord
braceKind ((KvKV _ _) :: _) = BraceMap
braceKind ((KvElem e) :: rest) =
  if isSome (punName e) then braceKind rest else BraceSet

-- The literal [build] makes of the items when [fit] takes every one.
braceOf : String ->
  BraceKind ->
  (List a -> Expr) ->
  (KvItem -> Option a) ->
  List (Int, KvItem) ->
  Parser Expr
braceOf name kind build fit items =
  match traverse ((p, item) => okOr (p, item) (fit item)) items
    Ok fitted => deferPure (build fitted)
    Err (p, item) => fatalAtP (misplacedItemMsg name kind item) p

itemField : KvItem -> Option FieldAssign
itemField (KvField n e) = Some (FieldAssign n e)
-- A pun's value keeps the element's span: it is the expression the field holds.
itemField (KvElem e) = map (n => FieldAssign n e) (punName e)
itemField (KvKV _ _) = None

itemEntry : KvItem -> Option (Expr, Expr)
itemEntry (KvKV k v) = Some (k, v)
itemEntry (KvField _ _ | KvElem _) = None

itemElem : KvItem -> Option Expr
itemElem (KvElem e) = Some e
itemElem (KvField _ _ | KvKV _ _) = None

-- The name of a bare element that can be a record pun `{ x }`, for `{ x = x }`.
punName : Expr -> Option String
punName e = match stripLoc e
  EVar n if n /= "_" && not (isCtorName n) => Some n
  _ => None

misplacedItemMsg : String -> BraceKind -> KvItem -> String
misplacedItemMsg name kind item =
  let (what, expected) = match kind
    BraceRecord => ("record", "`field = value`")
    BraceMap => ("map", "`key => value`")
    BraceSet => ("set", "a single element")
  let found = match item
    KvField n _ => "the field `\{n} = ...`"
    KvKV _ _ => "a `key => value` entry"
    KvElem _ => "a single element"
  "`\{name} { ... }` is a \{what} literal here and cannot hold \{found}; write \{expected}"

-- An update's base with its span: a dotted path copies the base, and desugar
-- tells the copies by their position.
updateBase : Parser Expr -> Parser Expr
updateBase p = defer
  start <- getPos
  updateBaseFrom start p

-- [updateBase] for a base that begins at [start] and that [p] ends.
updateBaseFrom : Int -> Parser Expr -> Parser Expr
updateBaseFrom start p = defer
  ctx <- contextP
  e <- p
  end <- getPos
  deferPure (match e
    ELoc _ _ => e
    _ => ELoc (locOfSpan ctx start end) e)

-- record update `{ e | field = e, … }`, including nested dotted-path fields
-- `{ p | a.b.c = v }` desugared to nested ERecordUpdates.
parseRecordUpdate : Parser Expr
parseRecordUpdate = defer
  expectTok TLBrace
  e <- updateBase parseExpr
  t <- peekP
  recordUpdateBar t
  fields <- sepBy1 recordFieldExpr (expectTok TComma)
  optTrailingComma
  expectTok TRBrace
  assigns <- updateAssigns e fields
  deferPure (ERecordUpdate e assigns unminted)

-- The `|` of a record update.  `{ name = value }` is another language's record
-- literal, and "expected `|`" does not say that a record names its constructor.
recordUpdateBar : Token -> Parser Unit
recordUpdateBar TEqual =
  failP
    "a record is built with its constructor, as in `Name { field = value }`; `{ r | field = value }` updates the record `r`"
recordUpdateBar (TComma | TRBrace) = failP recordNeedsCtorMsg
recordUpdateBar _ = expectTok TPipe

-- One assignment of a record update, `written = value`.  `field` and `inner`
-- are the part of the written path still to expand, `field.inner`.
data PathAssign = PathAssign {
  start : Int,
  written : String,
  field : String,
  inner : List String,
  value : Expr,
}

-- a record-update field `path = expr` (dotted path) or a pun `name`
-- (a dotted-path update field).
recordFieldExpr : Parser PathAssign
recordFieldExpr = defer
  start <- getPos
  field <- identNameP
  inner <- many innerFieldName
  stop <- getPos
  loc <- spanLoc start stop
  t <- peekP
  value <- recordFieldValue loc field inner t
  deferPure PathAssign {
    start = start,
    written = joinWith "." (field :: inner),
    field = field,
    inner = inner,
    value = value,
  }

innerFieldName : Parser String
innerFieldName = defer
  expectTok TDot
  identNameP

-- [loc] spans the path: a pun's value is the name written there.
recordFieldValue : Loc -> String -> List String -> Token -> Parser Expr
recordFieldValue _ _ _ TEqual = defer
  advance
  committedExpr "expected a record field value after `=`" parseBracketElem
recordFieldValue loc field [] _ = deferPure (ELoc loc (EVar field))
recordFieldValue _ _ _ _ =
  failP "expected `=` after the field name in a record update"

-- An update's assignments, dotted paths expanded against the update base:
-- `{ base | a.b = v, a.c = w }` → `a = { base.a | b = v, c = w }`.
updateAssigns : Expr -> List PathAssign -> Parser (List FieldAssign)
updateAssigns base items = match expandPaths base items
  Ok assigns => deferPure assigns
  Err repeated => fatalAtP (repeatedFieldMsg repeated.written) repeated.start

repeatedFieldMsg : String -> String
repeatedFieldMsg written =
  "`\{written}` assigns to a field this update already assigns; give each field one value, and write the paths through one field next to each other, as in `{ r | a.b = 1, a.c = 2 }`"

-- The paths through one field share one nested update; a nested update each
-- would build every one from the base's old value of the field.  They must be
-- adjacent, because values are evaluated in written order and a nested update
-- evaluates its values together.  `Err` is the first assignment to a field
-- that is already assigned.
expandPaths : Expr -> List PathAssign -> Result PathAssign (List FieldAssign)
expandPaths base items0 = go omEmpty items0
  where
    go _ [] = Ok []
    go seen (item :: rest) =
      let field = item.field
      let seen2 = omInsert field () seen
      if omHasKey field seen then
        Err item
      else if isEmpty item.inner then
        map (FieldAssign field item.value :: _) (go seen2 rest)
      else do
        let access = EFieldAccess base field unminted
        let (through, others) = pathsThrough field (item :: rest)
        nested <- expandPaths access through
        assigns <- go seen2 others
        Ok (FieldAssign field (ERecordUpdate access nested unminted) :: assigns)

-- The leading assignments whose path goes through `field`, each with that
-- step taken, and the assignments after them.
pathsThrough : String -> List PathAssign -> (List PathAssign, List PathAssign)
pathsThrough _ [] = ([], [])
pathsThrough field (items@(item :: rest)) = match item.inner
  next :: inner if item.field == field =>
    let (through, others) = pathsThrough field rest
    ({ item | field = next, inner = inner } :: through, others)
  _ => ([], items)

-- interpolated string: INTERP_OPEN <expr> (INTERP_MID <expr>)* INTERP_END,
-- assembled into alternating InterpStr / InterpExpr parts
parseInterp : Parser Expr
parseInterp = defer
  s0 <- interpOpenStr
  rest <- interpRest
  deferPure (EStringInterp (InterpStr s0 :: rest))

interpOpenStr : Parser String
interpOpenStr = defer
  t <- peekP
  interpOpenFor t

interpOpenFor : Token -> Parser String
interpOpenFor (TInterpOpen s) = emit s
interpOpenFor _ = failP "expected interpolation open"

interpRest : Parser (List InterpPart)
interpRest = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      e <- parseExpr
      t <- peekP
      interpRestFor e t)
    pos)

interpRestFor : Expr -> Token -> Parser (List InterpPart)
interpRestFor e (TInterpMid s) = defer
  advance
  rest <- interpRest
  deferPure (InterpExpr e :: InterpStr s :: rest)
interpRestFor e (TInterpEnd s) = defer
  advance
  deferPure [InterpExpr e, InterpStr s]
interpRestFor _ _ =
  failP "expected `}` after the expression of this interpolation"

-- Bracket block-expressions (LAYOUT-BRACKETS-DESIGN.md, Gate B).  The locked
-- herald set is match/do/record/bare-INDENT block.  All of those
-- EXCEPT the bare-INDENT block already reach bracket element positions because
-- parseAtomRaw dispatches TMatch/TDo/TDefer (and records via TUpper/TLBrace)
-- as atoms, so parseExpr reaches them.  The one herald NOT reachable from the
-- expression chain is the bare-INDENT block (it lives only in the decl-body
-- `indentedBody`).  parseBracketBlock is the dedicated, contained reader for it;
-- parseBracketElem admits it in bracket element positions WITHOUT folding the
-- bare-INDENT block into parseAtom/parseExpr generally (mirrors parser.mly's
-- bracket_block/bracket_elem).
-- NOTE (staging): the LEXER does not yet emit INDENT/NEWLINE/DEDENT inside
-- brackets (Stage 3, pending), so these readers are not reachable on real input
-- yet — they exist so the grammar has a target the future lexer tokens land on.
parseBracketBlock : Parser Expr
parseBracketBlock = defer
  expectTok TIndent
  stmts <- parseStmts
  expectTok TDedent
  unrecordSoleStmt stmts
  deferPure (blockOrExpr stmts)

-- A one-expression block is unwrapped to that expression (`blockOrExpr`), so
-- it is not a statement of its own: forget the unit start `parseStmt` recorded
-- for it, or the formatter would take a hung body's first line for the start
-- of the statement that owns it.
unrecordSoleStmt : List DoStmt -> Parser Unit
unrecordSoleStmt [DoExpr _] = forgetLatestUnitStart
unrecordSoleStmt _ = deferPure ()

-- a bracket element: a bare-INDENT block, or an ordinary expression.
parseBracketElem : Parser Expr
parseBracketElem = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      parseOrElse parseBracketBlock parseExpr)
    pos)

parseParen : Parser Expr
parseParen = defer
  expectTok TLParen
  t <- peekP
  committedExpr "expected a complete parenthesized expression" (parenFor t)

committedExpr : String -> Parser Expr -> Parser Expr
committedExpr msg p = ParserE (ctx pos => match runPWith ctx p pos
  PErr f q =>
    let loc = committedErrorPos ctx q
    let reason = match f
      FailExpect TNewline TRParen =>
        if loc > q then FailMsg "unexpected end of input; expected `)`" else f
      _ => if q > pos then f else FailMsg msg
    PFatal reason loc
  r => r)

committedErrorPos : ParseContext -> Int -> Int
committedErrorPos ctx q =
  let toks = contextTokens ctx
  if q + 1 < arrayLength toks
    && peekTok toks q == TNewline
    && peekTok toks (q + 1) == TEof then
    q + 1
  else
    q

-- inside parens: `()` unit, an operator section `(op)`/`(op e)`/`(e op _)`,
-- a tuple, or a plain parenthesised expression
parenFor : Token -> Parser Expr
parenFor TRParen = emit (ELit LUnit)
parenFor TMinus = parseOrElse bareMinusSection parseParenExpr
parenFor TMinusTight = parseOrElse bareMinusSection parseParenExpr
parenFor TDot =
  fatalP
    (GenericParse
      "a field has no section of its own; write a lambda, such as `r => r.name`")
parenFor t = parenSectionOr t

parenSectionOr : Token -> Parser Expr
parenSectionOr t = match sectionOpStr t
  Some op => parseSectionOp op
  None => parseParenExpr

-- `(-)` is a bare section; `(-e)` is a parenthesised unary minus (parseOrElse falls
-- through). MINUS is excluded from the SecRight form, matching the grammar.
bareMinusSection : Parser Expr
bareMinusSection = defer
  op <- operatorPlace
  expectMinus
  expectTok TRParen
  deferPure (ESection (SecBare "-" (operatorToken op)))

-- Accept either spacing of bare minus (TMinus or the asymmetric-spaced
-- TMinusTight) wherever a `-` operator token is required.
expectMinus : Parser Unit
expectMinus = defer
  t <- peekP
  expectMinusGo t

expectMinusGo : Token -> Parser Unit
expectMinusGo TMinus = emit ()
expectMinusGo TMinusTight = emit ()
expectMinusGo _ = failP "expected `-`"

parseSectionOp : String -> Parser Expr
parseSectionOp op = defer
  place <- operatorPlace
  advance
  t <- peekP
  sectionTail op (operatorToken place) t

operatorToken : OpPlace -> Loc
operatorToken (OpPlace at _) = at

sectionTail : String -> Loc -> Token -> Parser Expr
sectionTail op at TRParen = defer
  advance
  deferPure (ESection (SecBare op at))
sectionTail op at _ = defer
  e <- parseExpr
  expectTok TRParen
  deferPure (ESection (SecRight op e at))

parseParenExpr : Parser Expr
parseParenExpr = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      es <- sepBy1 parseOrAltsExpr (expectTok TComma)
      optTrailingCommaTuple es
      expectTok TRParen
      deferPure (parenResult es))
    pos)

-- `e1 | e2 | ...` inside parentheses: the expression twin of an or-pattern.
-- `|` has no other meaning in a parenthesized expression.
parseOrAltsExpr : Parser Expr
parseOrAltsExpr = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      e <- parseBracketElem
      rest <- many orAltExpr
      deferPure (orExprOf e rest))
    pos)

orAltExpr : Parser Expr
orAltExpr = defer
  expectTok TPipe
  parseBracketElem

orExprOf : Expr -> List Expr -> Expr
orExprOf e [] = e
orExprOf e rest = EOrPat (e :: rest)

parenResult : List Expr -> Expr
parenResult [e] = leftSectionOrExpr e
parenResult es = ETuple es

-- a single `(e op _)` becomes a left section; otherwise just the inner expr.
-- The `_` placeholder is a wrapped atom (`ELoc (EVar "_")`), so strip the RHS
-- operand before matching (mirrors parser.mly's local strip in this rule).
-- On no match we return the ORIGINAL expr untouched (keeping its wrappers).
-- Both strips are the BOUNDED `stripLoc1` (see its comment) — `e` is where the
-- O(N^2) lived (its `ELoc` depth grows with paren-nesting level); `rhs` is
-- always the immediate right operand of a directly-unwrapped `EBinOp`, so its
-- depth is O(1) regardless of N either way.
leftSectionOrExpr : Expr -> Expr
leftSectionOrExpr e = leftSectionGo e (stripLoc1 e)

leftSectionGo : Expr -> Expr -> Expr
leftSectionGo orig (EBinOp op lhs rhs place) =
  leftSectionRhs orig op lhs (operatorToken place) (stripLoc1 rhs)
leftSectionGo orig _ = orig

leftSectionRhs : Expr -> String -> Expr -> Loc -> Expr -> Expr
leftSectionRhs _ op lhs at (EVar "_") = ESection (SecLeft lhs op at)
leftSectionRhs orig _ _ _ _ = orig

-- section_op (no MINUS): tokens that can head an operator section
sectionOpStr : Token -> Option String
sectionOpStr TPlus = Some "+"
sectionOpStr TStar = Some "*"
sectionOpStr TSlash = Some "/"
sectionOpStr TMod = Some "%"
sectionOpStr TEqEq = Some "=="
sectionOpStr TNeq = Some "/="
sectionOpStr TLt = Some "<"
sectionOpStr TGt = Some ">"
sectionOpStr TLeq = Some "<="
sectionOpStr TGeq = Some ">="
sectionOpStr TAnd = Some "&&"
sectionOpStr TOr = Some "||"
sectionOpStr TCons = Some "::"
sectionOpStr TPlusPlus = Some "++"
sectionOpStr TPipeRight = Some "|>"
sectionOpStr TRCompose = Some ">>"
sectionOpStr TLCompose = Some "<<"
sectionOpStr _ = None

parseListE : Parser Expr
parseListE = defer
  expectTok TLBracket
  t <- peekP
  listFor t

listFor : Token -> Parser Expr
listFor TRBracket = emit (EListLit [])
listFor _ = defer
  first <- parseBracketElem
  t <- peekP
  listRest first t

-- after the first element: `..`/`..=` range, `,` more elements, or `]` close
listRest : Expr -> Token -> Parser Expr
listRest first TDotDot = rangeAfter first False
listRest first TDotDotEq = rangeAfter first True
listRest first TComma = defer
  advance
  t <- peekP
  listAfterComma first t
listRest first TRBracket = finishSingletonList first
listRest _ TPipe =
  fatalP
    (GenericParse
      "Medaka has no list comprehensions; write `map (x => …) xs`, `filter` for a condition, and `flatMap` for a second generator")
listRest _ _ = failP "expected `,`, `..`, `..=` or `]` in the list"

-- shared by `listRest`/`listAfterComma`'s closing-`]` clause (#602): both a
-- bare single-element list (`[x]`) and a single-element list with a trailing
-- comma (`[x,]`) land here once the closing bracket is seen.
finishSingletonList : Expr -> Parser Expr
finishSingletonList first = defer
  advance
  deferPure (EListLit [first])

-- after the first element and a comma: a `]` here is a trailing comma on a
-- single-element list (`[x,]`); otherwise parse the remaining elements (and
-- accept a trailing comma after them too).
listAfterComma : Expr -> Token -> Parser Expr
listAfterComma first TRBracket = finishSingletonList first
listAfterComma first _ = defer
  rest <- sepBy1 parseBracketElem (expectTok TComma)
  optTrailingComma
  t <- peekP
  deferWhen (t == TDotDot || t == TDotDotEq) (fatalP steppedRangeMsg)
  expectTok TRBracket
  deferPure (EListLit (first :: rest))

steppedRangeMsg : ParseDiagnosticKind
steppedRangeMsg =
  GenericParse
    "a range counts up by one and takes no step; map over one instead, as in `map (i => lo + i * step) [0..n]`"

rangeAfter : Expr -> Bool -> Parser Expr
rangeAfter lo incl = defer
  advance
  hi <- rangeHi
  expectTok TRBracket
  deferPure (ERangeList lo hi incl)

-- The upper bound of a range or a slice.  `..<` is how other languages spell
-- the range `..` is here.
rangeHi : Parser Expr
rangeHi = defer
  t <- peekP
  rangeHiFor t

rangeHiFor : Token -> Parser Expr
rangeHiFor TLt =
  failP
    "`..` already stops before its upper bound: write `lo..hi`, or `lo..=hi` to include it"
rangeHiFor _ = parseExpr

-- array literal `[| e, … |]`
parseArray : Parser Expr
parseArray = defer
  expectTok TLArray
  t <- peekP
  arrayFor t

arrayFor : Token -> Parser Expr
arrayFor TRArray = emit (EArrayLit [])
arrayFor _ = defer
  first <- parseBracketElem
  t <- peekP
  arrayRest first t

-- after the first element: `..`/`..=` array range, `,` more elements, or `|]`
arrayRest : Expr -> Token -> Parser Expr
arrayRest first TDotDot = arrayRangeAfter first False
arrayRest first TDotDotEq = arrayRangeAfter first True
arrayRest first TComma = defer
  advance
  t <- peekP
  arrayAfterComma first t
arrayRest first TRArray = finishSingletonArray first
arrayRest _ _ = failP "expected `,`, `..`, `..=` or `|]` in the array"

-- shared by `arrayRest`/`arrayAfterComma`'s closing-`|]` clause (#602): both a
-- bare single-element array (`[|x|]`) and one with a trailing comma
-- (`[|x,|]`) land here once the closing delimiter is seen.
finishSingletonArray : Expr -> Parser Expr
finishSingletonArray first = defer
  advance
  deferPure (EArrayLit [first])

-- single-element trailing comma `[|x,|]`: a `|]` after the comma closes it.
arrayAfterComma : Expr -> Token -> Parser Expr
arrayAfterComma first TRArray = finishSingletonArray first
arrayAfterComma first _ = defer
  rest <- sepBy1 parseBracketElem (expectTok TComma)
  optTrailingComma
  expectTok TRArray
  deferPure (EArrayLit (first :: rest))

arrayRangeAfter : Expr -> Bool -> Parser Expr
arrayRangeAfter lo incl = defer
  advance
  hi <- rangeHi
  expectTok TRArray
  deferPure (ERangeArray lo hi incl)

parseIf : Parser Expr
parseIf = defer
  expectTok TIf
  t <- peekP
  ifKind t

ifKind : Token -> Parser Expr
ifKind TLet = ifLet
ifKind TIndent = failP ifConditionOnItsLine
ifKind _ = ifPlain

-- `if` cannot end an expression, so a condition on the next, deeper line opens
-- a block there (docs/spec/LAYOUT-SEMANTICS.md, I.b), which no condition is.
ifConditionOnItsLine : String
ifConditionOnItsLine =
  "the condition of an `if` begins on the `if` line, as in `if a > b then …`; a long condition continues onto the next line after a trailing operator such as `&&`"

-- `if let pat = e then t else f` desugars (at parse) to a two-arm match, to
-- `match e { pat => t; _ => f }` with `guardMiss` for the `_`, so a pattern that
-- always matches does not make `f` an unreachable arm.  Always has an else.
ifLet : Parser Expr
ifLet = defer
  expectTok TLet
  pat <- parsePat
  expectTok TEqual
  scrut <- parseExpr
  expectTok TThen
  thenE <- parseExpr
  expectTok TElse
  elseE <- parseExpr
  deferPure (EMatch scrut [Arm pat [] thenE, Arm guardMiss [] elseE])

ifPlain : Parser Expr
ifPlain = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      cond <- parseExpr
      expectTok TThen
      thenE <- parseBranch
      elseE <- elseBranch
      deferPure (EIf cond thenE elseE))
    pos)

-- `else` is optional; an else-less `if` defaults the else branch to unit, left
-- without an `ELoc` so the typechecker can tell it from a written `()`
-- (`isOmittedElse`, `compiler/types/typecheck.mdk`)
elseBranch : Parser Expr
elseBranch = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      parseOrElse elsePresent (deferPure (ELit LUnit)))
    pos)

elsePresent : Parser Expr
elsePresent = defer
  expectTok TElse
  parseBranch

-- a then/else branch is either an inline expr or an indented statement block
parseBranch : Parser Expr
parseBranch = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      parseOrElse branchBlock parseExpr)
    pos)

-- Same offside-block production as `parseBracketBlock` (#602).
branchBlock : Parser Expr
branchBlock = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      parseBracketBlock)
    pos)

-- expression-level `let`: `let [mut] pat = e in e2`, function-let
-- `let f a… = e in e2`, annotated `let [mut] x : ty = e in e2`, and
-- `let rec f a… = e in e2`.
parseLet : Parser Expr
parseLet = defer
  ctx <- contextP
  s <- getPos
  expectTok TLet
  t <- peekP
  e <- letExprKind t
  deferPure (atLetSite (locOfSpan ctx s (s + 1)) e)

letExprKind : Token -> Parser Expr
-- beta mutability model: `let mut` has been removed (bindings are immutable).
-- It is rejected here at the parser so the `mut` flag is never constructed
-- anywhere downstream. See `letMutRemovedMsg`.
letExprKind TMut = failP letMutRemovedMsg
letExprKind TRec = letRecExpr
letExprKind (TIdent name) = letIdentExpr name
letExprKind _ = letPatExpr

-- The `in` between the binding and the body of a `let` in expression position.  Where
-- the text ends instead, the `let` has no body; at any other token the mistake is in
-- the binding's value, and the `in` it needs is no remedy.
expectLetIn : Parser Unit
expectLetIn = defer
  t <- peekP
  letInFor t

letInFor : Token -> Parser Unit
letInFor t = match letWithoutBody t
  Some why => failP "\{unexpectedTokenMsg t}; \{why}"
  None => expectTok TIn

-- What a `let` in the middle of a line that ends at [t] lacks.  A closing bracket or a
-- comma says that it sits between brackets, where the lexer emits no line breaks: the
-- block form, which ends each binding at one, cannot be written there.
letWithoutBody : Token -> Option String
letWithoutBody (TRParen | TRBracket | TRBrace | TRArray | TComma) =
  Some
    "a `let` between brackets needs `in` and a value after its binding, as in `let x = 1 in x + 2`, because a line break does not end a binding there"
letWithoutBody (TNewline | TIndent | TDedent | TThen | TElse) =
  Some
    "a `let` in the middle of a line needs `in` and a value after its binding, as in `let x = 1 in x + 2`; one that starts a line of a block does not"
letWithoutBody _ = None

-- IDENT-led: function-let `let f a… = e` (params present), annotated
-- `let x : ty = e`, or plain `let x = e`, each followed by `in e2`
letIdentExpr : String -> Parser Expr
letIdentExpr name = defer
  ctx <- contextP
  s <- getPos
  advance
  params <- many parseParamPat
  t <- peekP
  letIdentExprRest name (locOfSpan ctx s (s + 1)) params t

letIdentExprRest : String -> Loc -> List Pat -> Token -> Parser Expr
letIdentExprRest name nameLoc [] TColon = defer
  advance
  ty <- parseTy
  expectTok TEqual
  e1 <- parseExpr
  expectLetIn
  e2 <- parseExpr
  deferPure
    (ELet noDeclLoc False (PVar name nameLoc noBinderId) (EAnnot e1 ty) e2)
letIdentExprRest name nameLoc [] TEqual = defer
  advance
  e1 <- parseExpr
  expectLetIn
  e2 <- parseExpr
  deferPure (ELet noDeclLoc False (PVar name nameLoc noBinderId) e1 e2)
letIdentExprRest name nameLoc params TEqual = defer
  advance
  e1 <- parseExpr
  expectLetIn
  e2 <- parseExpr
  deferPure
    (ELet noDeclLoc True (PVar name nameLoc noBinderId) (curryLam params e1) e2)
letIdentExprRest _ _ _ _ = failP "expected `:` or `=` after the `let` name"

-- non-IDENT pattern: `let (a, b) = e in e2`, `let Some x = e in e2`, …
letPatExpr : Parser Expr
letPatExpr = defer
  pat <- parsePat
  expectTok TEqual
  e1 <- parseExpr
  expectLetIn
  e2 <- parseExpr
  deferPure (ELet noDeclLoc False pat e1 e2)

-- `let rec f a… = e in e2`, the node `letRecStmt` builds for the block form, so
-- one rule asks both for a function on the right.  Each recursive binding is its
-- own `let rec`.
letRecExpr : Parser Expr
letRecExpr = defer
  ctx <- contextP
  expectTok TRec
  s <- getPos
  name <- identNameP
  pats <- many parseParamPat
  expectTok TEqual
  e1 <- parseExpr
  expectLetIn
  e2 <- parseExpr
  let binder = PVar name (locOfSpan ctx s (s + 1)) noBinderId
  deferPure (ELet noDeclLoc True binder (curryLam pats e1) e2)

parseMatch : Parser Expr
parseMatch = defer
  matchPos <- getPos
  expectTok TMatch
  scrut <- parseExpr
  expectTok TIndent
  arms <- parseArms matchPos
  t <- peekP
  e <- ownLineWhereFor (EMatch scrut arms) t
  expectTok TDedent
  deferPure e

parseArms : Int -> Parser (List Arm)
parseArms matchPos = defer
  skipNewlines
  armsLoop matchPos

armsLoop : Int -> Parser (List Arm)
armsLoop matchPos = defer
  t <- peekP
  if t == TDedent then deferPure [] else armsCons matchPos

armsCons : Int -> Parser (List Arm)
armsCons matchPos = defer
  a <- parseArm matchPos
  skipNewlines
  rest <- armsAfterFirst matchPos
  deferPure (a :: rest)

-- After an arm, a `where` at the arms' column ends them: no pattern starts
-- with it, and it scopes over the whole match (`ownLineWhereFor`).  This is
-- the shape `fmt` gives a `where` under a body that is one match.
armsAfterFirst : Int -> Parser (List Arm)
armsAfterFirst matchPos = defer
  t <- peekP
  if t == TWhere then deferPure [] else armsLoop matchPos

parseArm : Int -> Parser Arm
parseArm matchPos = ParserE (ctx pos => match runPWith ctx parseArmPat pos
  POk pat q => match runPWith ctx (parseArmRest pos pat) q
    PFatal (FailProblem ExpectedMatchArrow) at =>
      let hint =
        if isAppliedCtorAt (contextTokens ctx) pos then
          None
        else
          scrutineeHint ctx matchPos pos
      match hint
        Some kind => PFatal (FailProblem kind) pos
        None => PFatal (FailProblem ExpectedMatchArrow) at
    r => r
  PFatal f q => PFatal f q
  PErr _ _ =>
    let kind = match peekTok (contextTokens ctx) pos
      TLBrace => GenericParse recordNeedsCtorMsg
      _ => optionOr ExpectedMatchArm (scrutineeHint ctx matchPos pos)
    PFatal (FailProblem kind) pos)

scrutineeHint : ParseContext -> Int -> Int -> Option ParseDiagnosticKind
scrutineeHint ctx matchPos pos =
  if contextHasTab ctx then
    None
  else
    matchContinuationHint
      (contextTokens ctx)
      (contextOffsets ctx)
      (contextLineStarts ctx)
      matchPos
      pos

-- `Some n` with no arrow after it is an arm that lacks one.  As an argument of the
-- scrutinee it would be in parentheses.
isAppliedCtorAt : Array Token -> Int -> Bool
isAppliedCtorAt toks pos =
  isTUpperTok (peekTok toks pos) && not (isLayoutTok (peekTok toks (pos + 1)))

parseArmRest : Int -> Pat -> Parser Arm
parseArmRest p pat = defer
  guards <- armGuardOpt
  matchArrow
  body <- matchBody
  recordUnitStart 0 p
  deferPure (Arm pat guards body)

matchArrow : Parser Unit
matchArrow = ParserE (ctx pos => match runPWith ctx (expectTok TFatArrow) pos
  PErr _ q => PFatal (FailProblem (arrowMissingKind ctx pos)) q
  r => r)

-- A pattern whose next line starts with `|` is a clause's guard column
-- written under a match arm.
arrowMissingKind : ParseContext -> Int -> ParseDiagnosticKind
arrowMissingKind ctx pos = match (
  runPWith ctx peekP pos,
  runPWith ctx peek2P pos,
)
  (POk TIndent _, POk TPipe _) => MatchGuardLines
  (POk TIndent _, POk TIf _) => GenericParse guardLineMsg
  (POk TIndent _, POk TFatArrow _) => GenericParse arrowLineMsg
  _ => ExpectedMatchArrow

guardLineMsg : String
guardLineMsg =
  "the guard of a match arm starts on its pattern's line, as in `Some n if n > 0 => …`; move the `if` up, and wrap a long condition inside parentheses"

arrowLineMsg : String
arrowLineMsg =
  "the `=>` of a match arm goes on the line where its pattern or guard ends; move it up, and start the body on the next line"

matchBody : Parser Expr
matchBody = ParserE
  (ctx pos => match runPWith ctx (parseOrElse branchBlock parseBodyExpr) pos
    PErr f q => PFatal f q
    r => r)

-- optional match-arm guard: `if g, g…` (NB: uses `if`, not `|`)
armGuardOpt : Parser (List Guard)
armGuardOpt = defer
  t <- peekP
  armGuardFor t

-- A `|` after a match-arm pattern joins alternatives (`parseArmPat`), so by the
-- time a guard is read, no `|` can remain.  Match-arm guards use `if`; the
-- equation (function-clause) guards use `|`.
armGuardFor : Token -> Parser (List Guard)
armGuardFor TIf = defer
  advance
  sepBy1 parseGuard (expectTok TComma)
armGuardFor _ = deferPure []

-- An `if` where a clause's `=` was due: the guard of a `match` arm, written on
-- a clause.
export
clauseGuardIf : String
clauseGuardIf =
  "a clause is guarded with `|`, as in `f x | x > 0 = …`; `if` guards a `match` arm"

-- a Haskell-style `where` scoping over ALL guard arms (it sits at the guards'
-- indentation, inside their INDENT block): `guards WHERE INDENT bindings DEDENT
-- newlines` → ELetGroup wrapping the EGuards.
export
guardArmsWhereOpt : List GuardArm -> Parser Expr
guardArmsWhereOpt arms = defer
  t <- peekP
  ownLineWhereFor (EGuards arms) t

-- A `where` on its own line at the indentation of the block it closes (the
-- guard arms, or a body's statements), scoping over all of it.
ownLineWhereFor : Expr -> Token -> Parser Expr
ownLineWhereFor body TWhere = defer
  p <- getPos
  advance
  recordUnitStart 5 p
  expectTok TIndent
  binds <- parseWhereBindings
  expectTok TDedent
  skipNewlines
  deferPure (ELetGroup (coalesceClauses binds) body)
ownLineWhereFor body _ = deferPure body

-- function guards: an INDENT block of `| guard, … = body` arms
export
parseGuardArms : Parser (List GuardArm)
parseGuardArms = defer
  skipNewlines
  t <- peekP
  if t == TEqual then failP equalsLineMsg else guardArmsLoop

equalsLineMsg : String
equalsLineMsg =
  "the `=` of a definition goes on the line where its parameters end; move it up, and start the body on the next line"

guardArmsLoop : Parser (List GuardArm)
guardArmsLoop = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      parseOrElse guardArmsCons (deferPure []))
    pos)

guardArmsCons : Parser (List GuardArm)
guardArmsCons = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      a <- parseGuardArm
      skipNewlines
      rest <- guardArmsLoop
      deferPure (a :: rest))
    pos)

-- The inverse of the match-arm case (#591): an equation (function-clause) guard
-- uses `|`, but a user with the match-arm `if` habit writes `if cond = body`.
-- Only commit (`fatalP` at the `if`) when the line has the guard SHAPE — a
-- top-level `=` before any `then`/end-of-line — so a genuine, if malformed,
-- `if … then …` body isn't mis-blamed as a guard; otherwise fall through to the
-- ordinary `expectTok TPipe` failure.
export
parseGuardArm : Parser GuardArm
parseGuardArm = defer
  t <- peekP
  parseGuardArmFor t

parseGuardArmFor : Token -> Parser GuardArm
parseGuardArmFor TIf = defer
  looksGuard <- eqGuardShapeP
  parseGuardArmIf looksGuard
parseGuardArmFor _ = parseGuardArmBody

parseGuardArmIf : Bool -> Parser GuardArm
parseGuardArmIf True = fatalP eqGuardIfMsg
parseGuardArmIf False = parseGuardArmBody

parseGuardArmBody : Parser GuardArm
parseGuardArmBody = defer
  expectTok TPipe
  guards <- sepBy1 parseGuard (expectTok TComma)
  expectTok TEqual
  body <- parseBody
  deferPure (GuardArm guards body)
eqGuardIfMsg : ParseDiagnosticKind
eqGuardIfMsg = EquationGuardIf

-- true when, from token `i` at bracket depth 0, a top-level `=` appears before
-- any `then` / end-of-line: the `if …` heads an equation guard (`if cond = body`),
-- not an `if … then … else …` expression.  Bracket depth keeps a `then`/`=`
-- inside a parenthesised condition from being counted (mirrors the depth-tracked
-- line scanners below).
eqGuardShapeFrom : Array Token -> Int -> Int -> Bool
eqGuardShapeFrom toks i depth
  | i >= arrayLength toks = False
  | depth == 0 && isLineEndTok (peekTok toks i) = False
  | depth == 0 && isThenTok (peekTok toks i) = False
  | depth == 0 && isEqualTok (peekTok toks i) = True
  | isBracketOpenTok (peekTok toks i) =
    eqGuardShapeFrom toks (i + 1) (depth + 1)
  | isBracketCloseTok (peekTok toks i) =
    eqGuardShapeFrom toks (i + 1) (depth - 1)
  | otherwise = eqGuardShapeFrom toks (i + 1) depth

eqGuardShapeP : Parser Bool
eqGuardShapeP =
  ParserE (ctx pos => POk (eqGuardShapeFrom (contextTokens ctx) pos 0) pos)

-- A guard qualifier parses at the pipe level, the loosest binary operator: not
-- full `parseExpr`, so a trailing `=>` in a match-arm guard is not swallowed as a
-- lambda, and `<-`/`,` stay as the bind/separator tokens.
parseGuard : Parser Guard
parseGuard = defer
  t <- peekP
  if endsLine t then fatalP guardQualLineMsg else guardQual

-- A guard is read to its `=` or `=>`, so a line that ends inside one ended after
-- its opening word or after a comma.
guardQualLineMsg : ParseDiagnosticKind
guardQualLineMsg =
  GenericParse
    "the qualifiers of a guard stay on one line; join the next line to this one, or move part of the condition into a function"

endsLine : Token -> Bool
endsLine (TNewline | TIndent | TDedent) = True
endsLine _ = False

guardQual : Parser Guard
guardQual = ParserE (ctx pos =>
  exprThenPat
    parsePipe
    isLArrowTok
    exprToPat
    parsePat
    guardBind
    (e q => POk (GBool e) q)
    ctx
    pos)

guardBind : Pat -> Parser Guard
guardBind p = defer
  expectTok TLArrow
  rhs <- parsePipe
  deferPure (GBind p rhs)

-- a decl body is an inline expr, or an INDENT block of statements: a single
-- expression statement unwraps to that expr; anything else becomes an EBlock
export
parseBody : Parser Expr
parseBody = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      parseOrElse indentedBody parseBodyExpr)
    pos)

-- An inline body expression, optionally followed by a `where` block on its own
-- indented line, which gives an `ELetGroup`.
parseBodyExpr : Parser Expr
parseBodyExpr = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      e <- parseExpr
      parseOrElse (whereEol e) (parseOrElse (whereTail e) (deferPure e)))
    pos)

-- end-of-line `where` (the `where` sits on the body line):
-- `<expr> WHERE INDENT bindings DEDENT` → ELetGroup
whereEol : Expr -> Parser Expr
whereEol e = defer
  p <- getPos
  expectTok TWhere
  recordUnitStart 5 p
  expectWhereIndent
  binds <- parseWhereBindings
  expectTok TDedent
  deferPure (ELetGroup (coalesceClauses binds) e)

whereTail : Expr -> Parser Expr
whereTail e = defer
  expectTok TIndent
  p <- getPos
  expectTok TWhere
  recordUnitStart 5 p
  expectWhereIndent
  binds <- parseWhereBindings
  expectTok TDedent
  skipNewlines
  expectTok TDedent
  deferPure (ELetGroup (coalesceClauses binds) e)

-- The definitions of a `where` go on the lines after it, indented deeper than
-- the `where` itself. Haskell also takes them at the column of `where`, so a
-- line break or a dedent here says so rather than only naming the token.
expectWhereIndent : Parser Unit
expectWhereIndent = defer
  t <- peekP
  whereIndentFor t

whereIndentFor : Token -> Parser Unit
whereIndentFor (t@(TNewline | TDedent)) =
  failP
    "\{unexpectedTokenMsg t} after `where`: the definitions of a `where` go on the lines after it, indented deeper than the `where`"
whereIndentFor _ = expectTok TIndent

-- one clause of a `where` or `let rec` binding, at its name token
public export data BindClause = BindClause String (List Pat) Expr Loc

parseWhereBindings : Parser (List BindClause)
parseWhereBindings = defer
  skipNewlines
  whereBindingsLoop

whereBindingsLoop : Parser (List BindClause)
whereBindingsLoop = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      parseOrElse whereBindingsCons (deferPure []))
    pos)

whereBindingsCons : Parser (List BindClause)
whereBindingsCons = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      b <- parseWhereBinding
      skipNewlines
      rest <- whereBindingsLoop
      deferPure (b :: rest))
    pos)

parseWhereBinding : Parser BindClause
parseWhereBinding = defer
  ctx <- contextP
  p <- getPos
  name <- identNameP
  pats <- many parseParamPat
  t <- peekP
  b <- whereBindRest name pats t
  recordUnitStart 3 p
  deferPure (withBindSite (locOfSpan ctx p (p + 1)) b)

withBindSite : Loc -> (String, List Pat, Expr) -> BindClause
withBindSite site (name, pats, body) = BindClause name pats body site

whereBindRest : String -> List Pat -> Token -> Parser (String, List Pat, Expr)
-- annotated binding `go : ty = body` (no params only, mirrors let-in / block-let)
whereBindRest name [] TColon = defer
  advance
  ty <- parseTy
  localTypeEquals
  body <- parseRhsExpr
  deferPure (name, [], EAnnot body ty)
whereBindRest name pats TEqual = defer
  advance
  body <- parseBody
  deferPure (name, pats, body)
whereBindRest name pats TIndent = defer
  advance
  arms <- parseGuardArms
  body <- guardArmsWhereOpt arms
  expectTok TDedent
  deferPure (name, pats, body)
whereBindRest name pats TPipe = defer
  arm <- parseGuardArm
  deferPure (name, pats, EGuards [arm])
whereBindRest _ _ TIf = failP clauseGuardIf
whereBindRest _ _ TRec = fatalP (reservedKeywordMsg "rec")
whereBindRest _ _ TLet = fatalP (reservedKeywordMsg "let")
whereBindRest _ _ t = noPatternHere "expected a body for the `where` binding" t

-- group CONSECUTIVE same-name bindings into one LetBind (mirrors the reference
-- coalesce_clauses), so `go … = …` over several lines becomes one entry,
-- sited at its first clause
export
coalesceClauses : List BindClause -> List LetBind
coalesceClauses [] = []
coalesceClauses ((BindClause name ps b site) :: rest) =
  coalesceGo name site [FunClause ps b] rest

coalesceGo : String -> Loc -> List FunClause -> List BindClause -> List LetBind
coalesceGo name site acc [] = [LetBind name (reverseL acc) site noBinderId]
coalesceGo name site acc ((BindClause n ps b nsite) :: rest) =
  coalesceStep name site acc n ps b nsite rest

coalesceStep : String ->
  Loc ->
  List FunClause ->
  String ->
  List Pat ->
  Expr ->
  Loc ->
  List BindClause ->
  List LetBind
coalesceStep name site acc n ps b nsite rest
  | n == name = coalesceGo name site (FunClause ps b :: acc) rest
  | otherwise =
    LetBind name (reverseL acc) site noBinderId
      :: coalesceGo n nsite [FunClause ps b] rest

-- A decl body on the lines below its `=`: the offside block
-- `parseBracketBlock` reads for a let/where RHS and a lambda body, which here
-- a `where` on its own line may close.
indentedBody : Parser Expr
indentedBody = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      expectTok TIndent
      stmts <- parseStmts
      unrecordSoleStmt stmts
      t <- peekP
      body <- ownLineWhereFor (blockOrExpr stmts) t
      expectTok TDedent
      deferPure body)
    pos)

blockOrExpr : List DoStmt -> Expr
blockOrExpr [DoExpr e] = e
blockOrExpr stmts = EBlock stmts

-- `do <INDENT stmt block DEDENT>` → a monadic do-block
parseDo : Parser Expr
parseDo = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      parseDoBlock TDo False)
    pos)

-- `defer <INDENT stmt block DEDENT>` → a deferred do-block (#824).  Identical
-- grammar to `do`; only the EDo flag differs, which routes desugar to
-- `deferThen`/`deferPure` instead of `andThen`/`pure`.
parseDefer : Parser Expr
parseDefer = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      parseDoBlock TDefer True)
    pos)

parseDoBlock : Token -> Bool -> Parser Expr
parseDoBlock herald _deferred = defer
  expectTok herald
  expectTok TIndent
  p0 <- getPos
  r <- doStmtsFrom p0
  t <- peekP
  doBlockClose herald (fst r) (snd r) t

-- After a statement, a `where` at the statements' column ends them: no
-- statement starts with it, and it scopes over the whole block
-- (`ownLineWhereFor`).  This is the shape `fmt` gives a `where` under a body
-- that is one `do` or `defer`.
doBlockClose : Token -> Int -> List DoStmt -> Token -> Parser Expr
doBlockClose herald lastStart (stmts@(_ :: _)) TWhere = defer
  block <- doBlockResult herald lastStart stmts
  e <- ownLineWhereFor block TWhere
  expectTok TDedent
  deferPure e
doBlockClose herald lastStart stmts _ = defer
  expectTok TDedent
  doBlockResult herald lastStart stmts

-- The statements of a `do`/`defer` block, paired with the token index where the
-- LAST source statement starts (`p0` for an empty block).
doStmtsFrom : Int -> Parser (Int, List DoStmt)
doStmtsFrom p0 = defer
  skipNewlines
  doStmtsLoop p0

doStmtsLoop : Int -> Parser (Int, List DoStmt)
doStmtsLoop lastStart = parseOrElse doStmtsCons (deferPure (lastStart, []))

doStmtsCons : Parser (Int, List DoStmt)
doStmtsCons = defer
  p <- getPos
  ss <- parseStmt
  skipNewlines
  r <- doStmtsLoop p
  deferPure (fst r, ss ++ snd r)

-- A do block's value is its last expression, so a trailing `let` or `x <- e`
-- has nothing to yield; reported at that statement.
doBlockResult : Token -> Int -> List DoStmt -> Parser Expr
doBlockResult herald lastStart stmts = match last stmts
  Some (DoLet _ _ _ _ _) =>
    fatalProblemAtP (doEndsInBindingMsg herald) lastStart
  Some (DoBind _ _) => fatalProblemAtP (doEndsInBindingMsg herald) lastStart
  _ => deferPure (EDo (isDeferTok herald) stmts)
doEndsInBindingMsg : Token -> ParseDiagnosticKind
doEndsInBindingMsg herald = BlockEndsBinding (blockWord herald)

blockWord : Token -> String
blockWord TDefer = "defer"
blockWord _ = "do"

-- statements, NEWLINE-separated, until the block's DEDENT
-- A statement-let / where RHS, or a lambda body (`lamBody`): a bare-INDENT
-- block (the RHS sits on its own indented line, e.g. `let n =\n    length pairs`
-- or `g x =>\n  g + x`), or an ordinary expression.  Every herald that opens
-- such a block is one `canEndExpr` omits — see LAYOUT-SEMANTICS.md §7.1.
-- Mirrors parser.mly's expr_no_block including the
-- `INDENT nonempty_list(stmt) DEDENT` production, which lets a let binding's RHS
-- be an indented block.  Without this the lexer's (correct, oracle-identical)
-- `LET n EQUAL INDENT … DEDENT` stream had no parser rule and failed to parse.
parseRhsExpr : Parser Expr
parseRhsExpr = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      parseOrElse parseBracketBlock parseExpr)
    pos)

parseStmts : Parser (List DoStmt)
parseStmts = defer
  skipNewlines
  stmtsLoop

stmtsLoop : Parser (List DoStmt)
stmtsLoop = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      parseOrElse stmtsCons (deferPure []))
    pos)

stmtsCons : Parser (List DoStmt)
stmtsCons = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      ss <- parseStmt
      skipNewlines
      rest <- stmtsLoop
      deferPure (ss ++ rest))
    pos)

-- one surface statement → one OR MORE DoStmts (an annotated do-bind
-- `x : ty <- e` expands to two: the bind + a shadowing annotated let)
parseStmt : Parser (List DoStmt)
parseStmt = defer
  p <- getPos
  t <- peekP
  ss <- stmtFor t
  recordUnitStart 1 p
  deferPure ss

stmtFor : Token -> Parser (List DoStmt)
stmtFor TLet = defer
  s <- parseLetStmt
  deferPure [s]
stmtFor _ = parseExprStmt

-- a `let` statement: `let mut p = e`, function-let `let f a… = e`, plain
-- `let p = e`, let-in (→ DoExpr), or let-else `let p = e else alt`
parseLetStmt : Parser DoStmt
parseLetStmt = defer
  ctx <- contextP
  s <- getPos
  expectTok TLet
  t <- peekP
  stmt <- letKind t
  deferPure (letStmtAt (locOfSpan ctx s (s + 1)) stmt)

-- `letKind`'s productions build a statement `DoLet` or a `let … in` with
-- `noDeclLoc`; the site of either is the `let` keyword, which only
-- `parseLetStmt` has seen.
letStmtAt : Loc -> DoStmt -> DoStmt
letStmtAt site (DoLet m r p e _) = DoLet m r p e site
letStmtAt site (DoExpr e) = DoExpr (atLetSite site e)
letStmtAt _ stmt = stmt

-- [e] with [site] as its `let` keyword's span when it is a `let … in`.
atLetSite : Loc -> Expr -> Expr
atLetSite site (ELet _ r p e1 e2) = ELet site r p e1 e2
atLetSite _ e = e

letKind : Token -> Parser DoStmt
-- beta mutability model: `let mut` has been removed — rejected at the parser
-- (see `letMutRemovedMsg`), so no `mut` flag is ever built downstream.
letKind TMut = failP letMutRemovedMsg
letKind TRec = letRecStmt
letKind (TIdent name) = letIdent name
letKind _ = letPat

-- REC-led: block-level `let rec f a… = e [in/else]` (#645). A plain
-- function-let is already self-recursive (`letFunTailFor` always builds an
-- `isRec=True` node), so `rec` here only matters for the zero-param value
-- form (`let rec x = …`, otherwise non-recursive) — but both shapes are
-- accepted, mirroring top-level `let rec`/expr-level `letRecExpr`. Reuses
-- `letFunTailFor` rather than duplicating its `in`/no-`in` tail dispatch.
letRecStmt : Parser DoStmt
letRecStmt = defer
  ctx <- contextP
  expectTok TRec
  s <- getPos
  name <- identNameP
  q <- getPos
  pats <- many parseParamPat
  expectTok TEqual
  e1 <- letValue
  t <- peekP
  letFunTailFor name (locOfSpan ctx s q) pats e1 t

-- IDENT-led: function-let `let f a… = e` (params present), annotated
-- `let x : ty = e`, or plain `let x = e [in/else]`
letIdent : String -> Parser DoStmt
letIdent name = defer
  ctx <- contextP
  s <- getPos
  advance
  pats <- many parseParamPat
  t <- peekP
  letIdentBody name (locOfSpan ctx s (s + 1)) pats t

-- annotation (`: ty`) only on the no-params case, mirroring the let-in path
letIdentBody : String -> Loc -> List Pat -> Token -> Parser DoStmt
letIdentBody name nameLoc [] TColon = defer
  advance
  ty <- parseTy
  localTypeEquals
  e1 <- letValue
  letIdentRest name nameLoc [] (EAnnot e1 ty)
letIdentBody _ _ _ TPipe = failP letGuardMsg
letIdentBody _ _ _ TLBrace = failP recordParamMsg
letIdentBody name nameLoc pats t = defer
  u <- peek2P
  deferWhen (t == TIndent && u == TPipe) (failP letGuardMsg)
  deferWhen (t == TIndent && u == TEqual) (failP equalsLineMsg)
  expectTok TEqual
  e1 <- letValue
  letIdentRest name nameLoc pats e1

-- The right side of a `let` statement.
letValue : Parser Expr
letValue = defer
  t <- peekP
  if t == TNewline || t == TDedent || t == TEof then
    failP
      "expected a value after the `=` of this `let`; it stands on the same line, or on the next one indented deeper than the `let`"
  else
    parseRhsExpr

-- The `=` after a local binding's type.
localTypeEquals : Parser Unit
localTypeEquals = defer
  t <- peekP
  if t == TNewline || t == TDedent then
    failP localSignatureMsg
  else
    expectTok TEqual

localSignatureMsg : String
localSignatureMsg =
  "a local binding has no signature line of its own; write its type and value together, as in `double : Int -> Int = x => x * 2`, or define the function at the top level"

letGuardMsg : String
letGuardMsg =
  "a `let` binding takes no `|` guards; write `if … then … else …` after its `=`, or define the function in a `where`, whose clauses do"

letIdentRest : String -> Loc -> List Pat -> Expr -> Parser DoStmt
letIdentRest name nameLoc [] e1 = defer
  t <- peekP
  letTailFor (PVar name nameLoc noBinderId) e1 t
letIdentRest name nameLoc pats e1 = defer
  t <- peekP
  letFunTailFor name nameLoc pats e1 t

-- `let f params = e1 in e2` → DoExpr (ELet); without `in` → DoLet (stmt)
letFunTailFor : String -> Loc -> List Pat -> Expr -> Token -> Parser DoStmt
letFunTailFor name nameLoc pats e1 TIn = defer
  advance
  e2 <- parseExpr
  deferPure
    (DoExpr
      (ELet
        noDeclLoc
        True
        (PVar name nameLoc noBinderId)
        (curryLam pats e1)
        e2))
letFunTailFor name nameLoc pats e1 _ =
  deferPure
    (DoLet
      False
      True
      (PVar name nameLoc noBinderId)
      (curryLam pats e1)
      noDeclLoc)

-- non-IDENT-led pattern: `let (a, b) = e`, `let Some v = e`, …
letPat : Parser DoStmt
letPat = defer
  pat <- parsePat
  expectTok TEqual
  e1 <- letValue
  t <- peekP
  letTailFor pat e1 t

letTailFor : Pat -> Expr -> Token -> Parser DoStmt
letTailFor pat e1 TIn = defer
  advance
  e2 <- parseExpr
  deferPure (DoExpr (ELet noDeclLoc False pat e1 e2))
letTailFor pat e1 _ = deferPure (DoLet False False pat e1 noDeclLoc)

-- mirror the reference curry_lam: one single-arg ELam per param
curryLam : List Pat -> Expr -> Expr
curryLam [] body = body
curryLam (p :: ps) body = ELam [p] (curryLam ps body)

-- `pat <- e` is a DoBind (LHS parsed as an expr, reinterpreted); `lhs = e` is
-- a `DoAssign`; a field-path assignment is rejected (`fieldAssignRemovedMsg`);
-- else a bare DoExpr
parseExprStmt : Parser (List DoStmt)
parseExprStmt = ParserE (ctx pos =>
  exprThenPat
    parseExpr
    isLArrowTok
    bindStmts
    (deferMap bindTo parsePat)
    bindStmt
    (e q => runPWith ctx (exprStmtFor pos e (peekTok (contextTokens ctx) q)) q)
    ctx
    pos)

bindStmt : (Expr -> List DoStmt) -> Parser (List DoStmt)
bindStmt stmtsOf = defer
  expectTok TLArrow
  rhs <- parseRhsExpr
  deferPure (stmtsOf rhs)

bindTo : Pat -> Expr -> List DoStmt
bindTo p rhs = [DoBind p rhs]

exprStmtFor : Int -> Expr -> Token -> Parser (List DoStmt)
exprStmtFor startPos e TEqual = defer
  advance
  rhs <- parseExpr
  s <- assignFromLhs startPos e rhs
  deferPure [s]
exprStmtFor _ e _ = deferPure [DoExpr e]

-- `pat <- e` → one DoBind; an annotated var LHS `x : ty <- e` → the bind PLUS a
-- shadowing `let x = (x : ty)` so x is bound AND its declared type is enforced;
-- any other annotated LHS keeps its type on the pattern (`PAnn`).  The
-- statements wait for the bound expression.
bindStmts : Expr -> Option (Expr -> List DoStmt)
bindStmts lhs = match stripLoc lhs
  EAnnot inner ty => bindAnnot inner ty
  _ => map bindTo (exprToPat lhs)

bindAnnot : Expr -> Ty -> Option (Expr -> List DoStmt)
bindAnnot inner ty = match punLabel inner
  Some (x, loc) if not (x == "_" || isCtorName x) => Some (rhs => [
    DoBind (PVar x unplaced noBinderId) rhs,
    DoLet False False (PVar x loc noBinderId) (EAnnot (EVar x) ty) noDeclLoc,
  ])
  _ => map (p => bindTo (PAnn p ty)) (exprToPat inner)

-- a `lhs = rhs` statement: bare var → DoAssign; a field path is rejected at the
-- statement's start (`fatalAtP`, so the message survives `many` recovery)
assignFromLhs : Int -> Expr -> Expr -> Parser DoStmt
assignFromLhs startPos lhs rhs = match flattenFieldPath lhs
  Some (x, []) => deferPure (DoAssign x rhs)
  Some (x, fs) => fatalAtP (fieldAssignRemovedMsg x fs) startPos
  None =>
    failP
      "only a name stands left of `=` in a block; write `let x = ...`, or `let f x = ...` for a function"

-- Block field assignment (`v.x = e`, `a.b.c = e`) is removed: bindings are
-- immutable and it never typechecked.  A lowercase head is a record variable,
-- so the hint names its record-update form.  A capitalised head is a module
-- alias (lowercase aliases do not parse) or a constructor, so it gets the generic hint.
fieldAssignRemovedMsg : String -> List String -> String
fieldAssignRemovedMsg x fs =
  let path = joinWith "." (x :: fs)
  if isCtorName x then
    "field assignment `\{path} = e` has been removed; bindings are immutable, so bind the new value to a new name"
  else
    "field assignment `\{path} = e` has been removed; build an updated record instead, `\{recordUpdateText x fs}`"

-- `a`, [b, c] → `{ a | b = { a.b | c = e } }`
recordUpdateText : String -> List String -> String
recordUpdateText _ [] = "e"
recordUpdateText base [f] = "{ \{base} | \{f} = e }"
recordUpdateText base (f :: fs) =
  let inner = recordUpdateText "\{base}.\{f}" fs
  "{ \{base} | \{f} = \{inner} }"

-- `a` → Some (a, []); `a.b.c` → Some (a, [b, c]); anything else → None.
-- Strips ELoc wrappers (the base var and any sub-access are wrapped atoms).
flattenFieldPath : Expr -> Option (String, List String)
flattenFieldPath (ELoc _ e) = flattenFieldPath e
flattenFieldPath (EVar x) = Some (x, [])
flattenFieldPath (EFieldAccess inner f _) =
  fieldPathExtend (flattenFieldPath inner) f
flattenFieldPath (ELit _ | EApp _ _ | ELam _ _ | ELet _ _ _ _ _ | EMatch _ _ | EIf _ _ _ | EBinOp _ _ _ _ | EUnOp _ _ _ | EInfix _ _ _ | ETuple _ | EListLit _ | EArrayLit _ | ERangeList _ _ _ | ERangeArray _ _ _ | ESlice _ _ _ _ | ELetGroup _ _ | ESection _ | EIndex _ _ | EAnnot _ _ | EHeadAnnot _ _ | EBlock _ | EDo _ _ | EStringInterp _ | EGuards _ | ERecordCreate _ _ _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _ | EMapLit _ _ | ESetLit _ _ | EAsPat _ _ | EOrPat _ | EMethodRef _ | EDictApp _ | EVarAt _ _ | ERef _ _ | EMethodAt _ _ _ | EDictAt _ _ _ | EDoOrigin _ _ | ENumLit _ _ _ | EWideLit _ _ _ _) =
  None

fieldPathExtend : Option (String, List String) ->
  String ->
  Option (String, List String)
fieldPathExtend (Some (x, fs)) f = Some (x, fs ++ [f])
fieldPathExtend None _ = None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_hints") ((mem "matchContinuationHint" false))))
(DUse false (UseGroup ("frontend" "parse_prescan") ((mem "letMutRemovedMsg" false))))
(DUse false (UseGroup ("frontend" "parse_foreign") ((mem "recordNeedsCtorMsg" false) (mem "recordParamMsg" false))))
(DUse false (UseGroup ("frontend" "parse_engine") ((mem "PR" true) (mem "PFail" true) (mem "ParserE" true) (mem "Parser" false) (mem "ParseContext" false) (mem "ParseMark" false) (mem "runPWith" false) (mem "contextTokens" false) (mem "contextOffsets" false) (mem "contextLineStarts" false) (mem "contextHasTab" false) (mem "contextP" false) (mem "getPos" false) (mem "peekTok" false) (mem "peekP" false) (mem "peek2P" false) (mem "advance" false) (mem "emit" false) (mem "expectTok" false) (mem "failP" false) (mem "fatalP" false) (mem "fatalProblemAtP" false) (mem "fatalAtP" false) (mem "orElse" false "parseOrElse") (mem "orElseFrom" false) (mem "many" false) (mem "sepBy1" false) (mem "sepThen" false) (mem "mark" false) (mem "rewind" false) (mem "locOfSpan" false) (mem "spanLoc" false) (mem "depthOf" false) (mem "withDepth" false) (mem "recordUnitStart" false) (mem "forgetLatestUnitStart" false) (mem "unexpectedTokenMsg" false) (mem "forgetDiscarded" false) (mem "discardedBeyond" false) (mem "noteDiscarded" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnosticKind" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "unplaced" false) (mem "guardMiss" false) (mem "OpPlace" true) (mem "TyConOrigin" true) (mem "noBinderId" false) (mem "unminted" false) (mem "negateLiteral" false) (mem "Lit" true) (mem "Ty" true) (mem "Pat" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "Loc" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "isThenTok" false))))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "isBracketCloseTok" false) (mem "isBracketOpenTok" false) (mem "isCloseDelim" false) (mem "isDeferTok" false) (mem "isEqualTok" false) (mem "isLayoutTok" false) (mem "isLineEndTok" false) (mem "isTUpperTok" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "joinWith" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("frontend" "parse_names") ((mem "identNameP" false) (mem "optTrailingComma" false) (mem "optTrailingCommaTuple" false) (mem "skipNewlines" false) (mem "operatorPlace" false) (mem "placeOfToken" false) (mem "isCtorName" false) (mem "aliasAdvice" false) (mem "maxNestDepth" false) (mem "nestTooDeepMsg" false) (mem "upperQualTail" false))))
(DUse false (UseGroup ("frontend" "parse_patterns") ((mem "lamParamPats" false) (mem "exprToParams" false) (mem "exprToPat" false) (mem "punLabel" false) (mem "stripLoc" false) (mem "stripLoc1" false) (mem "isIntMinLit" false) (mem "asAtOrElse" false) (mem "noPatternHere" false) (mem "parseArmPat" false) (mem "parsePat" false) (mem "reservedKeywordMsg" false) (mem "parseParamPat" false))))
(DUse false (UseGroup ("frontend" "parse_types") ((mem "annotTail" false) (mem "parseTy" false))))
(DTypeSig false "located" (TyFun (TyApp (TyCon "Parser") (TyCon "Expr")) (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "located" ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "p")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "spanLoc") (EVar "s")) (EVar "q"))) (ELam ((PVar "loc")) (EApp (EVar "deferPure") (EApp (EApp (EVar "ELoc") (EVar "loc")) (EVar "e"))))))))))))
(DTypeSig false "parseExpr" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseExpr" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseAssign")) (ELam ((PVar "e")) (EApp (EVar "annotOpt") (EVar "e"))))) (EVar "pos")))))
(DTypeSig false "parseAssign" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseAssign" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseLam")) (ELam ((PVar "e")) (EApp (EVar "assignOpt") (EVar "e"))))) (EVar "pos")))))
(DTypeSig false "assignTail" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "assignTail" ((PVar "lhs")) (EApp (EVar "located") (EApp (EVar "assignTailRaw") (EVar "lhs"))))
(DTypeSig false "assignTailRaw" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "assignTailRaw" ((PVar "lhs")) (EApp (EApp (EVar "$core.deferThen") (EVar "operatorPlace")) (ELam ((PVar "op")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColonEq"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseRhsExpr")) (ELam ((PVar "rhs")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "EBinOp") (ELit (LString ":="))) (EVar "lhs")) (EVar "rhs")) (EVar "op"))))))))))
(DTypeSig false "annotOpt" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "annotOpt" ((PVar "e")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos")) (arm (PCon "TColon") () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EApp (EVar "annotTail") (EVar "e"))) (EApp (EVar "deferPure") (EVar "e")))) (EVar "pos"))) (arm PWild () (EApp (EApp (EVar "POk") (EVar "e")) (EVar "pos")))))))
(DTypeSig false "assignOpt" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "assignOpt" ((PVar "e")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos")) (arm (PCon "TColonEq") () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "assignTail") (EVar "e"))) (EVar "pos"))) (arm PWild () (EApp (EApp (EVar "POk") (EVar "e")) (EVar "pos")))))))
(DTypeSig false "parseLam" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseLam" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "exprThenPat") (EVar "parsePipe")) (EVar "isFatArrowTok")) (EVar "exprToParams")) (EVar "lamParamPats")) (ELam ((PVar "ps")) (EApp (EVar "located") (EApp (EVar "lamBody") (EVar "ps"))))) (EVar "POk")) (EVar "ctx")) (EVar "pos")))))
(DTypeSig false "exprThenPat" (TyFun (TyApp (TyCon "Parser") (TyCon "Expr")) (TyFun (TyFun (TyCon "Token") (TyCon "Bool")) (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyFun (TyVar "a") (TyApp (TyCon "Parser") (TyVar "b"))) (TyFun (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyVar "b")))) (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyVar "b")))))))))))
(DFunDef false "exprThenPat" ((PVar "asExpr") (PVar "arrow") (PVar "toPat") (PVar "asPat") (PVar "onPat") (PVar "onExpr") (PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "atStart") (EApp (EVar "mark") (EVar "ctx"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "asExpr")) (EVar "pos")) (arm (PCon "POk" (PVar "e") (PVar "q")) ((GBool (EApp (EVar "arrow") (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "q"))))) (EMatch (EApp (EVar "toPat") (EVar "e")) (arm (PCon "Some" (PVar "p")) () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "onPat") (EVar "p"))) (EVar "q"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "patBefore") (EVar "ctx")) (EVar "atStart")) (EVar "arrow")) (EVar "asPat")) (EVar "pos")) (arm (PCon "Ok" (PTuple (PVar "p") (PVar "end"))) () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "onPat") (EVar "p"))) (EVar "end"))) (arm (PCon "Err" (PVar "stop")) () (EApp (EApp (EVar "PFatal") (EApp (EVar "FailMsg") (ELit (LString "expected a pattern")))) (EVar "stop"))))))) (arm (PVar "read") ((GBool (EApp (EApp (EApp (EVar "gaveUp") (EVar "ctx")) (EVar "pos")) (EVar "read")))) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "patBefore") (EVar "ctx")) (EVar "atStart")) (EVar "arrow")) (EVar "asPat")) (EVar "pos")) (arm (PCon "Ok" (PTuple (PVar "p") (PVar "end"))) () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "onPat") (EVar "p"))) (EVar "end"))) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "thenPR") (EVar "read")) (EVar "onExpr"))))) (arm (PVar "read") () (EApp (EApp (EVar "thenPR") (EVar "read")) (EVar "onExpr")))))))
(DTypeSig false "patBefore" (TyFun (TyCon "ParseContext") (TyFun (TyCon "ParseMark") (TyFun (TyFun (TyCon "Token") (TyCon "Bool")) (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyTuple (TyVar "a") (TyCon "Int")))))))))
(DFunDef false "patBefore" ((PVar "ctx") (PVar "atStart") (PVar "arrow") (PVar "asPat") (PVar "pos")) (EBlock (DoLet false false (PVar "found") (EApp (EVar "mark") (EVar "ctx"))) (DoLet false false (PVar "discarded") (EApp (EApp (EVar "discardedBeyond") (EVar "ctx")) (EUnOp "-" (ELit (LInt 1))))) (DoExpr (EApp (EVar "rewind") (EVar "atStart"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "asPat")) (EVar "pos")) (arm (PCon "POk" (PVar "p") (PVar "q")) ((GBool (EApp (EVar "arrow") (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "q"))))) (EApp (EVar "Ok") (ETuple (EVar "p") (EVar "q")))) (arm (PVar "read") () (EBlock (DoLet false false (PVar "q") (EApp (EVar "stopOf") (EVar "read"))) (DoLet false false (PVar "stop") (EApp (EApp (EApp (EVar "option") (EVar "q")) (EVar "snd")) (EApp (EApp (EVar "discardedBeyond") (EVar "ctx")) (EVar "q")))) (DoExpr (EApp (EVar "rewind") (EVar "found"))) (DoExpr (EApp (EVar "forgetDiscarded") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "f") (PVar "at"))) (EApp (EApp (EApp (EVar "noteDiscarded") (EVar "ctx")) (EVar "f")) (EVar "at")))) (EVar "discarded"))) (DoExpr (EApp (EVar "Err") (EVar "stop")))))))))
(DTypeSig false "stopOf" (TyFun (TyApp (TyCon "PR") (TyVar "a")) (TyCon "Int")))
(DFunDef false "stopOf" ((PCon "POk" PWild (PVar "q"))) (EVar "q"))
(DFunDef false "stopOf" ((PCon "PErr" PWild (PVar "q"))) (EVar "q"))
(DFunDef false "stopOf" ((PCon "PFatal" PWild (PVar "q"))) (EVar "q"))
(DTypeSig false "thenPR" (TyFun (TyApp (TyCon "PR") (TyVar "a")) (TyFun (TyFun (TyVar "a") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyVar "b")))) (TyApp (TyCon "PR") (TyVar "b")))))
(DFunDef false "thenPR" ((PCon "POk" (PVar "x") (PVar "q")) (PVar "k")) (EApp (EApp (EVar "k") (EVar "x")) (EVar "q")))
(DFunDef false "thenPR" ((PCon "PErr" (PVar "f") (PVar "q")) PWild) (EApp (EApp (EVar "PErr") (EVar "f")) (EVar "q")))
(DFunDef false "thenPR" ((PCon "PFatal" (PVar "f") (PVar "q")) PWild) (EApp (EApp (EVar "PFatal") (EVar "f")) (EVar "q")))
(DTypeSig false "gaveUp" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "PR") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "gaveUp" ((PVar "ctx") PWild (PCon "POk" PWild (PVar "q"))) (EMatch (EApp (EApp (EVar "discardedBeyond") (EVar "ctx")) (EVar "q")) (arm (PCon "Some" (PTuple PWild (PVar "far"))) () (EApp (EVar "not") (EApp (EApp (EVar "atSourceEnd") (EVar "ctx")) (EVar "far")))) (arm (PCon "None") () (EApp (EVar "isPatOnlyTok") (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "q"))))))
(DFunDef false "gaveUp" ((PVar "ctx") (PVar "start") (PCon "PErr" PWild (PVar "q"))) (EBlock (DoLet false false (PVar "far") (EApp (EApp (EApp (EVar "option") (EVar "q")) (EVar "snd")) (EApp (EApp (EVar "discardedBeyond") (EVar "ctx")) (EVar "q")))) (DoExpr (EBinOp "&&" (EBinOp ">" (EVar "far") (EVar "start")) (EApp (EVar "not") (EApp (EApp (EVar "atSourceEnd") (EVar "ctx")) (EVar "far")))))))
(DFunDef false "gaveUp" ((PVar "ctx") PWild (PCon "PFatal" (PVar "f") (PVar "q"))) (EBlock (DoLet false false (PVar "far") (EApp (EApp (EApp (EVar "option") (EVar "q")) (EVar "snd")) (EApp (EApp (EVar "discardedBeyond") (EVar "ctx")) (EVar "q")))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "atSourceEnd") (EVar "ctx")) (EVar "far"))) (EApp (EVar "not") (EApp (EVar "isNestTooDeep") (EVar "f")))))))
(DTypeSig false "isNestTooDeep" (TyFun (TyCon "PFail") (TyCon "Bool")))
(DFunDef false "isNestTooDeep" ((PCon "FailMsg" (PVar "msg"))) (EBinOp "==" (EVar "msg") (EVar "nestTooDeepMsg")))
(DFunDef false "isNestTooDeep" (PWild) (EVar "False"))
(DTypeSig false "atSourceEnd" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "atSourceEnd" ((PVar "ctx") (PVar "q")) (EBlock (DoLet false false (PVar "toks") (EApp (EVar "contextTokens") (EVar "ctx"))) (DoExpr (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "q")) (arm (PCon "TEof") () (EVar "True")) (arm (PCon "TNewline") () (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "q") (ELit (LInt 1)))) (EVar "TEof"))) (arm PWild () (EVar "False"))))))
(DTypeSig false "isPatOnlyTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isPatOnlyTok" ((POr (PCon "TEllipsis") (PCon "TDotDot") (PCon "TDotDotEq"))) (EVar "True"))
(DFunDef false "isPatOnlyTok" (PWild) (EVar "False"))
(DTypeSig false "isFatArrowTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isFatArrowTok" ((PCon "TFatArrow")) (EVar "True"))
(DFunDef false "isFatArrowTok" (PWild) (EVar "False"))
(DTypeSig false "isLArrowTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isLArrowTok" ((PCon "TLArrow")) (EVar "True"))
(DFunDef false "isLArrowTok" (PWild) (EVar "False"))
(DTypeSig false "lamBody" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "lamBody" ((PVar "ps")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TFatArrow"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseRhsExpr")) (ELam ((PVar "body")) (EApp (EVar "deferPure") (EApp (EApp (EVar "ELam") (EVar "ps")) (EVar "body"))))))))
(DTypeSig false "binLevelOf" (TyFun (TyCon "Token") (TyCon "Int")))
(DFunDef false "binLevelOf" ((PCon "TPipeRight")) (ELit (LInt 1)))
(DFunDef false "binLevelOf" ((PCon "TRCompose")) (ELit (LInt 2)))
(DFunDef false "binLevelOf" ((PCon "TLCompose")) (ELit (LInt 2)))
(DFunDef false "binLevelOf" ((PCon "TOr")) (ELit (LInt 3)))
(DFunDef false "binLevelOf" ((PCon "TAnd")) (ELit (LInt 4)))
(DFunDef false "binLevelOf" ((PCon "TEqEq")) (ELit (LInt 5)))
(DFunDef false "binLevelOf" ((PCon "TNeq")) (ELit (LInt 5)))
(DFunDef false "binLevelOf" ((PCon "TLt")) (ELit (LInt 5)))
(DFunDef false "binLevelOf" ((PCon "TGt")) (ELit (LInt 5)))
(DFunDef false "binLevelOf" ((PCon "TLeq")) (ELit (LInt 5)))
(DFunDef false "binLevelOf" ((PCon "TGeq")) (ELit (LInt 5)))
(DFunDef false "binLevelOf" ((PCon "TCons")) (ELit (LInt 6)))
(DFunDef false "binLevelOf" ((PCon "TPlusPlus")) (ELit (LInt 7)))
(DFunDef false "binLevelOf" ((PCon "TPlus")) (ELit (LInt 8)))
(DFunDef false "binLevelOf" ((PCon "TMinus")) (ELit (LInt 8)))
(DFunDef false "binLevelOf" ((PCon "TMinusTight")) (ELit (LInt 8)))
(DFunDef false "binLevelOf" ((PCon "TStar")) (ELit (LInt 9)))
(DFunDef false "binLevelOf" ((PCon "TSlash")) (ELit (LInt 9)))
(DFunDef false "binLevelOf" ((PCon "TMod")) (ELit (LInt 9)))
(DFunDef false "binLevelOf" (PWild) (ELit (LInt 0)))
(DTypeSig false "binOpName" (TyFun (TyCon "Token") (TyCon "String")))
(DFunDef false "binOpName" ((PCon "TPipeRight")) (ELit (LString "|>")))
(DFunDef false "binOpName" ((PCon "TRCompose")) (ELit (LString ">>")))
(DFunDef false "binOpName" ((PCon "TLCompose")) (ELit (LString "<<")))
(DFunDef false "binOpName" ((PCon "TOr")) (ELit (LString "||")))
(DFunDef false "binOpName" ((PCon "TAnd")) (ELit (LString "&&")))
(DFunDef false "binOpName" ((PCon "TEqEq")) (ELit (LString "==")))
(DFunDef false "binOpName" ((PCon "TNeq")) (ELit (LString "/=")))
(DFunDef false "binOpName" ((PCon "TLt")) (ELit (LString "<")))
(DFunDef false "binOpName" ((PCon "TGt")) (ELit (LString ">")))
(DFunDef false "binOpName" ((PCon "TLeq")) (ELit (LString "<=")))
(DFunDef false "binOpName" ((PCon "TGeq")) (ELit (LString ">=")))
(DFunDef false "binOpName" ((PCon "TCons")) (ELit (LString "::")))
(DFunDef false "binOpName" ((PCon "TPlusPlus")) (ELit (LString "++")))
(DFunDef false "binOpName" ((PCon "TStar")) (ELit (LString "*")))
(DFunDef false "binOpName" ((PCon "TSlash")) (ELit (LString "/")))
(DFunDef false "binOpName" ((PCon "TMod")) (ELit (LString "%")))
(DFunDef false "binOpName" ((PCon "TPlus")) (ELit (LString "+")))
(DFunDef false "binOpName" ((PCon "TMinus")) (ELit (LString "-")))
(DFunDef false "binOpName" ((PCon "TMinusTight")) (ELit (LString "-")))
(DFunDef false "binOpName" (PWild) (EApp (EVar "panic") (ELit (LString "binOpName: not a binary operator"))))
(DTypeSig false "pipeLevel" (TyCon "Int"))
(DFunDef false "pipeLevel" () (ELit (LInt 1)))
(DTypeSig false "consLevel" (TyCon "Int"))
(DFunDef false "consLevel" () (ELit (LInt 6)))
(DTypeSig false "mulLevel" (TyCon "Int"))
(DFunDef false "mulLevel" () (ELit (LInt 9)))
(DTypeSig false "parsePipe" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parsePipe" () (EApp (EVar "ParserE") (EApp (EVar "binLevel") (EVar "pipeLevel"))))
(DTypeSig false "binLevel" (TyFun (TyCon "Int") (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyCon "Expr"))))))
(DFunDef false "binLevel" ((PVar "lvl0") (PVar "ctx") (PVar "pos")) (ELetGroup ((lgb "go" (clause ((PVar "lvl")) (EIf (EBinOp ">" (EVar "lvl") (EVar "mulLevel")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseUnary")) (EVar "pos")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "binLevelRest") (EVar "lvl")) (EVar "ctx")) (EApp (EVar "go") (EBinOp "+" (EVar "lvl") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "lvl0"))))
(DTypeSig false "binLevelRest" (TyFun (TyCon "Int") (TyFun (TyCon "ParseContext") (TyFun (TyApp (TyCon "PR") (TyCon "Expr")) (TyApp (TyCon "PR") (TyCon "Expr"))))))
(DFunDef false "binLevelRest" ((PVar "lvl") (PVar "ctx") (PAs "r" (PCon "POk" (PVar "x") (PVar "pos")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "binTry") (EVar "lvl")) (EVar "ctx")) (EVar "r")) (EVar "x")) (EVar "pos")) (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos"))))
(DFunDef false "binLevelRest" (PWild PWild (PVar "r")) (EVar "r"))
(DTypeSig false "binTry" (TyFun (TyCon "Int") (TyFun (TyCon "ParseContext") (TyFun (TyApp (TyCon "PR") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "PR") (TyCon "Expr")))))))))
(DFunDef false "binTry" ((PVar "lvl") (PVar "ctx") (PVar "r") (PVar "x") (PVar "pos") (PVar "t")) (EIf (EBinOp "==" (EApp (EVar "binLevelOf") (EVar "t")) (EVar "lvl")) (EBlock (DoLet false false (PVar "saved") (EApp (EVar "mark") (EVar "ctx"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "binRhs") (EVar "saved")) (EVar "lvl")) (EVar "ctx")) (EVar "x")) (EVar "pos")) (EVar "t")) (EApp (EApp (EApp (EVar "binLevel") (EApp (EVar "binRhsLevel") (EVar "lvl"))) (EVar "ctx")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))))) (EIf (EVar "otherwise") (EVar "r") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "binRhsLevel" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "binRhsLevel" ((PVar "lvl")) (EIf (EBinOp "==" (EVar "lvl") (EVar "consLevel")) (EVar "lvl") (EIf (EVar "otherwise") (EBinOp "+" (EVar "lvl") (ELit (LInt 1))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "binRhs" (TyFun (TyCon "ParseMark") (TyFun (TyCon "Int") (TyFun (TyCon "ParseContext") (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyFun (TyApp (TyCon "PR") (TyCon "Expr")) (TyApp (TyCon "PR") (TyCon "Expr"))))))))))
(DFunDef false "binRhs" (PWild (PVar "lvl") (PVar "ctx") (PVar "x") (PVar "pos") (PVar "t") (PCon "POk" (PVar "y") (PVar "q"))) (EApp (EApp (EApp (EVar "binNext") (EVar "lvl")) (EVar "ctx")) (EApp (EApp (EVar "POk") (EApp (EApp (EApp (EApp (EVar "EBinOp") (EApp (EVar "binOpName") (EVar "t"))) (EVar "x")) (EVar "y")) (EApp (EApp (EVar "placeOfToken") (EVar "ctx")) (EVar "pos")))) (EVar "q"))))
(DFunDef false "binRhs" ((PVar "saved") PWild (PVar "ctx") PWild (PVar "pos") (PVar "t") (PCon "PErr" PWild (PVar "q"))) (EIf (EBinOp "==" (EVar "q") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EBlock (DoExpr (EApp (EVar "rewind") (EVar "saved"))) (DoExpr (EApp (EApp (EVar "PFatal") (EApp (EVar "FailMsg") (EApp (EApp (EVar "missingOperandMsg") (EVar "t")) (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "q"))))) (EApp (EApp (EVar "committedErrorPos") (EVar "ctx")) (EVar "q"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "binRhs" ((PVar "saved") PWild PWild PWild PWild PWild (PVar "ry")) (EBlock (DoExpr (EApp (EVar "rewind") (EVar "saved"))) (DoExpr (EVar "ry"))))
(DTypeSig false "missingOperandMsg" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyCon "String"))))
(DFunDef false "missingOperandMsg" (PWild (PCon "TRParen")) (ELit (LString "expected an expression after the binary operator; a section that leaves out its right operand puts `_` there, as in `(1 + _)`")))
(DFunDef false "missingOperandMsg" ((PVar "op") (PVar "found")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isLineEndTok") (EVar "found")) (EApp (EVar "isCloseDelim") (EVar "found"))) (EBinOp "==" (EVar "found") (EVar "TComma"))) (ELit (LString "expected an expression after the binary operator")) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "unexpectedTokenMsg") (EVar "found")))) (ELit (LString "; expected an expression after `"))) (EApp (EVar "$core.display") (EApp (EVar "binOpName") (EVar "op")))) (ELit (LString "`"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "binNext" (TyFun (TyCon "Int") (TyFun (TyCon "ParseContext") (TyFun (TyApp (TyCon "PR") (TyCon "Expr")) (TyApp (TyCon "PR") (TyCon "Expr"))))))
(DFunDef false "binNext" ((PVar "lvl") (PVar "ctx") (PVar "r")) (EIf (EBinOp "==" (EVar "lvl") (EVar "consLevel")) (EVar "r") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "binLevelRest") (EVar "lvl")) (EVar "ctx")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "intMinAsWide" (TyFun (TyCon "String") (TyCon "Expr")))
(DFunDef false "intMinAsWide" ((PVar "lx")) (EApp (EApp (EApp (EApp (EVar "EWideLit") (ELit (LInt 1073741824))) (ELit (LInt 0))) (EVar "unminted")) (EVar "lx")))
(DTypeSig false "parseUnary" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseUnary" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "unaryFor") (EVar "t")))))
(DTypeSig false "unaryFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "unaryFor" ((PCon "TMinus")) (EVar "negUnary"))
(DFunDef false "unaryFor" ((PCon "TMinusTight")) (EVar "negUnary"))
(DFunDef false "unaryFor" ((PCon "TBang")) (EApp (EApp (EVar "$core.deferThen") (EVar "operatorPlace")) (ELam ((PVar "op")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseUnary")) (ELam ((PVar "e")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "EUnOp") (ELit (LString "!"))) (EVar "e")) (EVar "op"))))))))))
(DFunDef false "unaryFor" (PWild) (EVar "parseInfix"))
(DTypeSig false "negUnary" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "negUnary" () (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EVar "negUnaryFor") (EVar "t2")))))
(DTypeSig false "negUnaryFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "negUnaryFor" ((PCon "TInt" (PVar "n") (PVar "lx"))) (EIf (EApp (EVar "isIntMinLit") (EVar "n")) (EApp (EVar "located") (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "ENumLit") (EVar "n")) (EVar "unminted")) (EBinOp "++" (ELit (LString "-")) (EVar "lx"))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "negUnaryFor" (PWild) (EApp (EVar "located") (EApp (EApp (EVar "$core.deferThen") (EVar "operatorPlace")) (ELam ((PVar "op")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseUnary")) (ELam ((PVar "e")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "EUnOp") (ELit (LString "-"))) (EVar "e")) (EVar "op")))))))))))
(DTypeSig false "parseInfix" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseInfix" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseApp")) (EVar "pos")))))
(DTypeSig false "parseApp" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseApp" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseAspat")) (ELam ((PVar "head")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EApp (EVar "appArg") (EVar "head")))) (ELam ((PVar "args")) (EApp (EVar "deferPure") (EApp (EApp (EVar "applyAll") (EVar "head")) (EVar "args")))))))) (EVar "pos")))))
(DTypeSig false "appArg" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "appArg" ((PVar "head")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "appArgR") (EVar "head")) (EVar "ctx")) (EVar "pos")))))
(DTypeSig false "appArgR" (TyFun (TyCon "Expr") (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyCon "Expr"))))))
(DFunDef false "appArgR" ((PVar "head") (PVar "ctx") (PVar "pos")) (EIf (EBinOp "&&" (EApp (EVar "appArgStops") (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos"))) (EBinOp "<" (EApp (EVar "depthOf") (EVar "ctx")) (EVar "maxNestDepth"))) (EApp (EApp (EVar "PErr") (EApp (EVar "FailMsg") (ELit (LString "expected an application argument")))) (EVar "pos")) (EApp (EApp (EApp (EApp (EVar "appArgFor") (EVar "head")) (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos"))) (EVar "ctx")) (EVar "pos"))))
(DTypeSig false "appArgFor" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyCon "Expr")))))))
(DFunDef false "appArgFor" ((PVar "head") (PCon "TMinusTight") (PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "appArgChain") (EVar "head"))) (EVar "pos")))
(DFunDef false "appArgFor" ((PVar "head") (PCon "TBang") (PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "appArgChain") (EVar "head"))) (EVar "pos")))
(DFunDef false "appArgFor" (PWild PWild (PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "orElseFrom") (EVar "parseAspat")) (EVar "ctx")) (EVar "pos")))
(DTypeSig false "appArgChain" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "appArgChain" ((PVar "head")) (EApp (EApp (EVar "parseOrElse") (EApp (EVar "negLitArg") (EVar "head"))) (EApp (EApp (EVar "parseOrElse") (EVar "derefArg")) (EVar "parseAspat"))))
(DTypeSig false "appArgStops" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "appArgStops" ((PCon "TEof")) (EVar "True"))
(DFunDef false "appArgStops" ((PCon "TNewline")) (EVar "True"))
(DFunDef false "appArgStops" ((PCon "TDedent")) (EVar "True"))
(DFunDef false "appArgStops" ((PCon "TRParen")) (EVar "True"))
(DFunDef false "appArgStops" ((PCon "TRBracket")) (EVar "True"))
(DFunDef false "appArgStops" ((PCon "TRBrace")) (EVar "True"))
(DFunDef false "appArgStops" ((PCon "TComma")) (EVar "True"))
(DFunDef false "appArgStops" (PWild) (EVar "False"))
(DTypeSig false "derefArg" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "derefArg" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "derefArgFor") (EVar "t")))))
(DTypeSig false "derefArgFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "derefArgFor" ((PCon "TBang")) (EApp (EApp (EVar "$core.deferThen") (EVar "operatorPlace")) (ELam ((PVar "op")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseAspat")) (ELam ((PVar "e")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "EUnOp") (ELit (LString "!"))) (EVar "e")) (EVar "op"))))))))))
(DFunDef false "derefArgFor" (PWild) (EApp (EVar "failP") (ELit (LString "not a tight deref argument"))))
(DTypeSig false "negLitArg" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "negLitArg" ((PVar "head")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "negLitArgGate") (EVar "head")) (EVar "t")))))
(DTypeSig false "negLitArgGate" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "negLitArgGate" ((PVar "head") (PCon "TMinusTight")) (EIf (EApp (EVar "headIsNumeric") (EVar "head")) (EApp (EVar "failP") (ELit (LString "numeric head: tight minus stays subtraction"))) (EVar "negLitArgTight")))
(DFunDef false "negLitArgGate" (PWild PWild) (EApp (EVar "failP") (ELit (LString "not a tight negative literal argument"))))
(DTypeSig false "negLitArgTight" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "negLitArgTight" () (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EVar "negLitArgFor") (EVar "TMinusTight")) (EVar "t2")))))
(DTypeSig false "negLitArgFor" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "negLitArgFor" ((PCon "TMinusTight") (PCon "TInt" (PVar "n") (PVar "lx"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "ENumLit") (EApp (EVar "negateLiteral") (EVar "n"))) (EVar "unminted")) (EBinOp "++" (ELit (LString "-")) (EVar "lx")))))))))
(DFunDef false "negLitArgFor" ((PCon "TMinusTight") (PCon "TWideInt" (PVar "hi") (PVar "lo") (PVar "lx"))) (EApp (EVar "located") (EApp (EApp (EVar "$core.deferThen") (EVar "operatorPlace")) (ELam ((PVar "op")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "EUnOp") (ELit (LString "-"))) (EApp (EApp (EApp (EApp (EVar "EWideLit") (EVar "hi")) (EVar "lo")) (EVar "unminted")) (EVar "lx"))) (EVar "op")))))))))))
(DFunDef false "negLitArgFor" ((PCon "TMinusTight") (PCon "TFloat" (PVar "f"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "ELit") (EApp (EVar "LFloat") (EApp (EVar "negate") (EVar "f"))))))))))
(DFunDef false "negLitArgFor" (PWild PWild) (EApp (EVar "failP") (ELit (LString "not a tight negative literal argument"))))
(DTypeSig false "headIsNumeric" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "headIsNumeric" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "headIsNumeric") (EVar "e")))
(DFunDef false "headIsNumeric" ((PCon "ENumLit" PWild PWild PWild)) (EVar "True"))
(DFunDef false "headIsNumeric" ((PCon "EWideLit" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "headIsNumeric" ((PCon "ELit" (PCon "LInt" PWild))) (EVar "True"))
(DFunDef false "headIsNumeric" ((PCon "ELit" (PCon "LFloat" PWild))) (EVar "True"))
(DFunDef false "headIsNumeric" (PWild) (EVar "False"))
(DTypeSig false "parseAspat" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseAspat" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EApp (EVar "asAtOrElse") (EVar "parseAspatAt")) (EVar "parsePostfix")) (EVar "ctx")) (EVar "pos")))))
(DTypeSig false "parseAspatAt" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseAspatAt" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "located") (EVar "parseAspatAtRaw"))) (EVar "pos")))))
(DTypeSig false "parseAspatAtRaw" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseAspatAtRaw" () (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TAsAt"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePostfix")) (ELam ((PVar "sub")) (EApp (EVar "deferPure") (EApp (EApp (EVar "EAsPat") (EVar "x")) (EVar "sub"))))))))))
(DTypeSig false "applyAll" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr"))))
(DFunDef false "applyAll" ((PVar "head") (PVar "args")) (EApp (EApp (EApp (EVar "fold") (EVar "EApp")) (EVar "head")) (EVar "args")))
(DTypeSig false "parsePostfix" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parsePostfix" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseAtom")) (ELam ((PVar "e")) (EApp (EVar "postfixTail") (EVar "e"))))) (EVar "pos")))))
(DTypeSig false "postfixTail" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "postfixTail" ((PVar "e")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "postfixTailR") (EVar "e")) (EVar "ctx")) (EVar "pos")))))
(DTypeSig false "postfixTailR" (TyFun (TyCon "Expr") (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyCon "Expr"))))))
(DFunDef false "postfixTailR" ((PVar "e") (PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos")) (arm (PCon "TLBracketTight") () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "bracketIndexTail") (EVar "e"))) (EVar "pos"))) (arm (PCon "TDot") () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "dotTail") (EVar "e"))) (EVar "pos"))) (arm PWild () (EApp (EApp (EVar "POk") (EVar "e")) (EVar "pos")))))
(DTypeSig false "bracketIndexTail" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "bracketIndexTail" ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBracketTight"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "lo")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "bracketIndexRest") (EVar "e")) (EVar "lo")) (EVar "t")))))))))
(DTypeSig false "bracketIndexRest" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))))
(DFunDef false "bracketIndexRest" (PWild PWild (PCon "TDotDot")) (EApp (EVar "failP") (ELit (LString "bare slice `a[i..j]` is not supported; write `a.[i..j]`"))))
(DFunDef false "bracketIndexRest" (PWild PWild (PCon "TDotDotEq")) (EApp (EVar "failP") (ELit (LString "bare slice `a[i..=j]` is not supported; write `a.[i..=j]`"))))
(DFunDef false "bracketIndexRest" ((PVar "e") (PVar "lo") (PCon "TRBracket")) (EApp (EApp (EVar "finishBracketIndex") (EVar "e")) (EVar "lo")))
(DFunDef false "bracketIndexRest" (PWild PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `]` to close the index"))))
(DTypeSig false "finishBracketIndex" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "finishBracketIndex" ((PVar "e") (PVar "lo")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "postfixTail") (EApp (EApp (EVar "EIndex") (EVar "e")) (EVar "lo"))))))
(DTypeSig false "dotTail" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "dotTail" ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDot"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "dotFor") (EVar "e")) (EVar "t")))))))
(DTypeSig false "dotFor" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "dotFor" ((PVar "e") (PCon "TLBracket")) (EApp (EVar "indexOrSlice") (EVar "e")))
(DFunDef false "dotFor" ((PVar "e") (PCon "TUpper" (PVar "n"))) (EApp (EVar "failP") (EApp (EApp (EVar "capitalAfterDotMsg") (EApp (EVar "plainName") (EVar "e"))) (EVar "n"))))
(DFunDef false "dotFor" ((PVar "e") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "f")) (EApp (EVar "postfixTail") (EApp (EApp (EApp (EVar "EFieldAccess") (EVar "e")) (EVar "f")) (EVar "unminted"))))))
(DTypeSig false "plainName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "plainName" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "plainName") (EVar "e")))
(DFunDef false "plainName" ((PCon "EVar" (PVar "x"))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "plainName" (PWild) (EVar "None"))
(DTypeSig false "capitalAfterDotMsg" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "capitalAfterDotMsg" ((PCon "Some" (PVar "m")) (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is not a field access, because a field name starts with a lower-case letter; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "aliasAdvice") (EVar "m")) (EVar "n")))) (ELit (LString ""))))
(DFunDef false "capitalAfterDotMsg" ((PCon "None") (PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "expected a field name after `.`, which starts with a lower-case letter, and found `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DTypeSig false "indexOrSlice" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "indexOrSlice" ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBracket"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "lo")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "indexOrSliceRest") (EVar "e")) (EVar "lo")) (EVar "t")))))))))
(DTypeSig false "indexOrSliceRest" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))))
(DFunDef false "indexOrSliceRest" ((PVar "e") (PVar "lo") (PCon "TDotDot")) (EApp (EApp (EApp (EVar "sliceHi") (EVar "e")) (EVar "lo")) (EVar "False")))
(DFunDef false "indexOrSliceRest" ((PVar "e") (PVar "lo") (PCon "TDotDotEq")) (EApp (EApp (EApp (EVar "sliceHi") (EVar "e")) (EVar "lo")) (EVar "True")))
(DFunDef false "indexOrSliceRest" ((PVar "e") (PVar "lo") (PCon "TRBracket")) (EApp (EApp (EVar "finishBracketIndex") (EVar "e")) (EVar "lo")))
(DFunDef false "indexOrSliceRest" (PWild PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `..`, `..=` or `]` in the index"))))
(DTypeSig false "sliceHi" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Expr"))))))
(DFunDef false "sliceHi" ((PVar "e") (PVar "lo") (PVar "incl")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "rangeHi")) (ELam ((PVar "hi")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBracket"))) (ELam (PWild) (EApp (EVar "postfixTail") (EApp (EApp (EApp (EApp (EVar "ESlice") (EVar "e")) (EVar "lo")) (EVar "hi")) (EVar "incl"))))))))))
(DTypeSig false "parseAtom" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseAtom" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EApp (EVar "withDepth") (EVar "maxNestDepth")) (EApp (EVar "FailMsg") (EVar "nestTooDeepMsg"))) (EApp (EVar "ParserE") (EVar "atomRawLocated")))) (EVar "pos")))))
(DTypeSig false "atomRawLocated" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyCon "Expr")))))
(DFunDef false "atomRawLocated" ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseAtomRaw")) (EVar "pos")) (arm (PCon "POk" (PVar "e") (PVar "q")) () (EApp (EApp (EVar "POk") (EApp (EApp (EVar "ELoc") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "pos")) (EVar "q"))) (EVar "e"))) (EVar "q"))) (arm (PCon "PErr" (PVar "f") (PVar "q")) () (EApp (EApp (EVar "PErr") (EVar "f")) (EVar "q"))) (arm (PCon "PFatal" (PVar "f") (PVar "q")) () (EApp (EApp (EVar "PFatal") (EVar "f")) (EVar "q")))))
(DTypeSig false "parseAtomRaw" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseAtomRaw" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TInt" (PVar "n") (PVar "lx")) ((GBool (EApp (EVar "isIntMinLit") (EVar "n")))) (EApp (EVar "emit") (EApp (EVar "intMinAsWide") (EVar "lx")))) (arm (PCon "TInt" (PVar "n") (PVar "lx")) () (EApp (EVar "emit") (EApp (EApp (EApp (EVar "ENumLit") (EVar "n")) (EVar "unminted")) (EVar "lx")))) (arm (PCon "TWideInt" (PVar "hi") (PVar "lo") (PVar "lx")) () (EApp (EVar "emit") (EApp (EApp (EApp (EApp (EVar "EWideLit") (EVar "hi")) (EVar "lo")) (EVar "unminted")) (EVar "lx")))) (arm (PCon "TFloat" (PVar "f")) () (EApp (EVar "emit") (EApp (EVar "ELit") (EApp (EVar "LFloat") (EVar "f"))))) (arm (PCon "TString" (PVar "s")) () (EApp (EVar "emit") (EApp (EVar "ELit") (EApp (EVar "LString") (EVar "s"))))) (arm (PCon "TChar" (PVar "s")) () (EApp (EVar "emit") (EApp (EVar "ELit") (EApp (EVar "LChar") (EVar "s"))))) (arm (PCon "TByte" (PVar "n")) () (EApp (EVar "emit") (EApp (EVar "ELit") (EApp (EVar "LByte") (EVar "n"))))) (arm (PCon "TIdent" (PVar "x")) () (EApp (EVar "emit") (EApp (EVar "EVar") (EVar "x")))) (arm (PCon "TUpper" (PVar "x")) () (EApp (EVar "parseUpperAtom") (EVar "x"))) (arm (PCon "TUnderscore") () (EApp (EVar "emit") (EApp (EVar "EVar") (ELit (LString "_"))))) (arm (PCon "TLParen") () (EVar "parseParen")) (arm (PCon "TLBracket") () (EVar "parseListE")) (arm (PCon "TLArray") () (EVar "parseArray")) (arm (PCon "TLBrace") () (EVar "parseRecordUpdate")) (arm (PCon "TIf") () (EVar "parseIf")) (arm (PCon "TLet") () (EVar "parseLet")) (arm (PCon "TMatch") () (EVar "parseMatch")) (arm (PCon "TDo") () (EVar "parseDo")) (arm (PCon "TDefer") () (EVar "parseDefer")) (arm (PCon "TInterpOpen" PWild) () (EVar "parseInterp")) (arm PWild () (EApp (EVar "failP") (ELit (LString "expected an expression"))))))))
(DTypeSig false "parseUpperAtom" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "parseUpperAtom" ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperQualTail") (EVar "x"))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "upperTail") (EVar "n")) (EVar "t")))))))))
(DTypeSig false "upperTail" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "upperTail" ((PVar "x") (PCon "TLBrace")) (EApp (EVar "upperBrace") (EVar "x")))
(DFunDef false "upperTail" ((PVar "x") PWild) (EApp (EVar "deferPure") (EApp (EVar "EVar") (EVar "x"))))
(DTypeSig false "upperBrace" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "upperBrace" ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBrace"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "braceFor") (EVar "x")) (EVar "t")) (EVar "u")))))))))
(DTypeSig false "braceFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))))
(DFunDef false "braceFor" ((PVar "x") (PCon "TRBrace") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "ESetLit") (EVar "x")) (EListLit))))))
(DFunDef false "braceFor" ((PVar "x") (PCon "TIndent") PWild) (EApp (EApp (EVar "braceItems") (EVar "x")) (EVar "parseBraceItem")))
(DFunDef false "braceFor" ((PVar "x") (PCon "TIdent" PWild) (PCon "TEqual")) (EApp (EApp (EVar "braceItems") (EVar "x")) (EVar "parseBraceItem")))
(DFunDef false "braceFor" ((PVar "x") PWild PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePipe")) (ELam ((PVar "head")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EIf (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "TPipe")) (EBinOp "==" (EVar "t") (EVar "TColon"))) (EApp (EApp (EVar "variantUpdateTail") (EVar "x")) (EApp (EApp (EVar "updateBaseFrom") (EVar "start")) (EApp (EVar "annotOpt") (EVar "head")))) (EApp (EApp (EVar "braceItems") (EVar "x")) (EApp (EApp (EVar "deferMap") (ELam ((PVar "item")) (ETuple (EVar "start") (EVar "item")))) (EApp (EApp (EVar "kvKVorElemFor") (EVar "head")) (EVar "t"))))))))))))
(DTypeSig false "variantUpdateTail" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Parser") (TyCon "Expr")) (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "variantUpdateTail" ((PVar "x") (PVar "base")) (EApp (EApp (EVar "$core.deferThen") (EVar "base")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TPipe"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "recordFieldExpr")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "fields")) (EApp (EApp (EVar "$core.deferThen") (EVar "optTrailingComma")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBrace"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "updateAssigns") (EVar "e")) (EVar "fields"))) (ELam ((PVar "assigns")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "EVariantUpdate") (EVar "x")) (EVar "OriginUnresolved")) (EVar "e")) (EVar "assigns"))))))))))))))))
(DData Private "KvItem" () ((variant "KvField" (ConPos (TyCon "String") (TyCon "Expr"))) (variant "KvKV" (ConPos (TyCon "Expr") (TyCon "Expr"))) (variant "KvElem" (ConPos (TyCon "Expr")))) ())
(DTypeSig false "braceItems" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Parser") (TyTuple (TyCon "Int") (TyCon "KvItem"))) (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "braceItems" ((PVar "x") (PVar "firstItem")) (EApp (EApp (EVar "$core.deferThen") (EVar "firstItem")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EApp (EApp (EVar "sepThen") (EApp (EVar "expectTok") (EVar "TComma"))) (EVar "parseBraceItem")))) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.deferThen") (EVar "optTrailingComma")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBrace"))) (ELam (PWild) (EApp (EApp (EVar "classifyBrace") (EVar "x")) (EBinOp "::" (EVar "first") (EVar "rest"))))))))))))
(DTypeSig false "parseBraceItem" (TyApp (TyCon "Parser") (TyTuple (TyCon "Int") (TyCon "KvItem"))))
(DFunDef false "parseBraceItem" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseKvOrE")) (ELam ((PVar "item")) (EApp (EVar "deferPure") (ETuple (EVar "p") (EVar "item"))))))))
(DTypeSig false "parseKvOrE" (TyApp (TyCon "Parser") (TyCon "KvItem")))
(DFunDef false "parseKvOrE" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "parseKvField")) (EApp (EApp (EVar "parseOrElse") (EVar "parseKvBlockElem")) (EVar "parseKvKVorElem")))) (EVar "pos")))))
(DTypeSig false "parseKvBlockElem" (TyApp (TyCon "Parser") (TyCon "KvItem")))
(DFunDef false "parseKvBlockElem" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBracketBlock")) (ELam ((PVar "e")) (EApp (EVar "deferPure") (EApp (EVar "KvElem") (EVar "e")))))) (EVar "pos")))))
(DTypeSig false "parseKvField" (TyApp (TyCon "Parser") (TyCon "KvItem")))
(DFunDef false "parseKvField" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "committedExpr") (ELit (LString "expected a record field value after `=`"))) (EVar "parseBracketElem"))) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 4))) (EVar "p"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "KvField") (EVar "name")) (EVar "e"))))))))))))))
(DTypeSig false "parseKvKVorElem" (TyApp (TyCon "Parser") (TyCon "KvItem")))
(DFunDef false "parseKvKVorElem" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePipe")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "kvKVorElemFor") (EVar "e")) (EVar "t"))))))) (EVar "pos")))))
(DTypeSig false "kvKVorElemFor" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "KvItem")))))
(DFunDef false "kvKVorElemFor" ((PVar "e") (PCon "TFatArrow")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "v")) (EApp (EVar "deferPure") (EApp (EApp (EVar "KvKV") (EVar "e")) (EVar "v"))))))))
(DFunDef false "kvKVorElemFor" ((PVar "e") PWild) (EApp (EVar "deferPure") (EApp (EVar "KvElem") (EVar "e"))))
(DData Private "BraceKind" () ((variant "BraceRecord" (ConPos)) (variant "BraceMap" (ConPos)) (variant "BraceSet" (ConPos))) ())
(DTypeSig false "classifyBrace" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "KvItem"))) (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "classifyBrace" ((PVar "name") (PVar "items")) (EMatch (EApp (EVar "braceKind") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "items"))) (arm (PCon "BraceRecord") () (EApp (EApp (EApp (EApp (EApp (EVar "braceOf") (EVar "name")) (EVar "BraceRecord")) (EApp (EApp (EVar "ERecordCreate") (EVar "name")) (EVar "OriginUnresolved"))) (EVar "itemField")) (EVar "items"))) (arm (PCon "BraceMap") () (EApp (EApp (EApp (EApp (EApp (EVar "braceOf") (EVar "name")) (EVar "BraceMap")) (EApp (EVar "EMapLit") (EVar "name"))) (EVar "itemEntry")) (EVar "items"))) (arm (PCon "BraceSet") () (EApp (EApp (EApp (EApp (EApp (EVar "braceOf") (EVar "name")) (EVar "BraceSet")) (EApp (EVar "ESetLit") (EVar "name"))) (EVar "itemElem")) (EVar "items")))))
(DTypeSig false "braceKind" (TyFun (TyApp (TyCon "List") (TyCon "KvItem")) (TyCon "BraceKind")))
(DFunDef false "braceKind" ((PList)) (EVar "BraceSet"))
(DFunDef false "braceKind" ((PCons (PCon "KvField" PWild PWild) PWild)) (EVar "BraceRecord"))
(DFunDef false "braceKind" ((PCons (PCon "KvKV" PWild PWild) PWild)) (EVar "BraceMap"))
(DFunDef false "braceKind" ((PCons (PCon "KvElem" (PVar "e")) (PVar "rest"))) (EIf (EApp (EVar "isSome") (EApp (EVar "punName") (EVar "e"))) (EApp (EVar "braceKind") (EVar "rest")) (EVar "BraceSet")))
(DTypeSig false "braceOf" (TyFun (TyCon "String") (TyFun (TyCon "BraceKind") (TyFun (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Expr")) (TyFun (TyFun (TyCon "KvItem") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "KvItem"))) (TyApp (TyCon "Parser") (TyCon "Expr"))))))))
(DFunDef false "braceOf" ((PVar "name") (PVar "kind") (PVar "build") (PVar "fit") (PVar "items")) (EMatch (EApp (EApp (EVar "traverse") (ELam ((PTuple (PVar "p") (PVar "item"))) (EApp (EApp (EVar "okOr") (ETuple (EVar "p") (EVar "item"))) (EApp (EVar "fit") (EVar "item"))))) (EVar "items")) (arm (PCon "Ok" (PVar "fitted")) () (EApp (EVar "deferPure") (EApp (EVar "build") (EVar "fitted")))) (arm (PCon "Err" (PTuple (PVar "p") (PVar "item"))) () (EApp (EApp (EVar "fatalAtP") (EApp (EApp (EApp (EVar "misplacedItemMsg") (EVar "name")) (EVar "kind")) (EVar "item"))) (EVar "p")))))
(DTypeSig false "itemField" (TyFun (TyCon "KvItem") (TyApp (TyCon "Option") (TyCon "FieldAssign"))))
(DFunDef false "itemField" ((PCon "KvField" (PVar "n") (PVar "e"))) (EApp (EVar "Some") (EApp (EApp (EVar "FieldAssign") (EVar "n")) (EVar "e"))))
(DFunDef false "itemField" ((PCon "KvElem" (PVar "e"))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "FieldAssign") (EVar "n")) (EVar "e")))) (EApp (EVar "punName") (EVar "e"))))
(DFunDef false "itemField" ((PCon "KvKV" PWild PWild)) (EVar "None"))
(DTypeSig false "itemEntry" (TyFun (TyCon "KvItem") (TyApp (TyCon "Option") (TyTuple (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "itemEntry" ((PCon "KvKV" (PVar "k") (PVar "v"))) (EApp (EVar "Some") (ETuple (EVar "k") (EVar "v"))))
(DFunDef false "itemEntry" ((POr (PCon "KvField" PWild PWild) (PCon "KvElem" PWild))) (EVar "None"))
(DTypeSig false "itemElem" (TyFun (TyCon "KvItem") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "itemElem" ((PCon "KvElem" (PVar "e"))) (EApp (EVar "Some") (EVar "e")))
(DFunDef false "itemElem" ((POr (PCon "KvField" PWild PWild) (PCon "KvKV" PWild PWild))) (EVar "None"))
(DTypeSig false "punName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "punName" ((PVar "e")) (EMatch (EApp (EVar "stripLoc") (EVar "e")) (arm (PCon "EVar" (PVar "n")) ((GBool (EBinOp "&&" (EBinOp "/=" (EVar "n") (ELit (LString "_"))) (EApp (EVar "not") (EApp (EVar "isCtorName") (EVar "n")))))) (EApp (EVar "Some") (EVar "n"))) (arm PWild () (EVar "None"))))
(DTypeSig false "misplacedItemMsg" (TyFun (TyCon "String") (TyFun (TyCon "BraceKind") (TyFun (TyCon "KvItem") (TyCon "String")))))
(DFunDef false "misplacedItemMsg" ((PVar "name") (PVar "kind") (PVar "item")) (EBlock (DoLet false false (PTuple (PVar "what") (PVar "expected")) (EMatch (EVar "kind") (arm (PCon "BraceRecord") () (ETuple (ELit (LString "record")) (ELit (LString "`field = value`")))) (arm (PCon "BraceMap") () (ETuple (ELit (LString "map")) (ELit (LString "`key => value`")))) (arm (PCon "BraceSet") () (ETuple (ELit (LString "set")) (ELit (LString "a single element")))))) (DoLet false false (PVar "found") (EMatch (EVar "item") (arm (PCon "KvField" (PVar "n") PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "the field `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = ...`")))) (arm (PCon "KvKV" PWild PWild) () (ELit (LString "a `key => value` entry"))) (arm (PCon "KvElem" PWild) () (ELit (LString "a single element"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " { ... }` is a "))) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " literal here and cannot hold "))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString "; write "))) (EApp (EVar "$core.display") (EVar "expected"))) (ELit (LString ""))))))
(DTypeSig false "updateBase" (TyFun (TyApp (TyCon "Parser") (TyCon "Expr")) (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "updateBase" ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "start")) (EApp (EApp (EVar "updateBaseFrom") (EVar "start")) (EVar "p")))))
(DTypeSig false "updateBaseFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Parser") (TyCon "Expr")) (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "updateBaseFrom" ((PVar "start") (PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "p")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "end")) (EApp (EVar "deferPure") (EMatch (EVar "e") (arm (PCon "ELoc" PWild PWild) () (EVar "e")) (arm PWild () (EApp (EApp (EVar "ELoc") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "start")) (EVar "end"))) (EVar "e"))))))))))))
(DTypeSig false "parseRecordUpdate" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseRecordUpdate" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBrace"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "updateBase") (EVar "parseExpr"))) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "recordUpdateBar") (EVar "t"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "recordFieldExpr")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "fields")) (EApp (EApp (EVar "$core.deferThen") (EVar "optTrailingComma")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBrace"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "updateAssigns") (EVar "e")) (EVar "fields"))) (ELam ((PVar "assigns")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "ERecordUpdate") (EVar "e")) (EVar "assigns")) (EVar "unminted"))))))))))))))))))))
(DTypeSig false "recordUpdateBar" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "recordUpdateBar" ((PCon "TEqual")) (EApp (EVar "failP") (ELit (LString "a record is built with its constructor, as in `Name { field = value }`; `{ r | field = value }` updates the record `r`"))))
(DFunDef false "recordUpdateBar" ((POr (PCon "TComma") (PCon "TRBrace"))) (EApp (EVar "failP") (EVar "recordNeedsCtorMsg")))
(DFunDef false "recordUpdateBar" (PWild) (EApp (EVar "expectTok") (EVar "TPipe")))
(DData Private "PathAssign" () ((variant "PathAssign" (ConNamed (field "start" (TyCon "Int")) (field "written" (TyCon "String")) (field "field" (TyCon "String")) (field "inner" (TyApp (TyCon "List") (TyCon "String"))) (field "value" (TyCon "Expr"))))) ())
(DTypeSig false "recordFieldExpr" (TyApp (TyCon "Parser") (TyCon "PathAssign")))
(DFunDef false "recordFieldExpr" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "field")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "innerFieldName"))) (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "spanLoc") (EVar "start")) (EVar "stop"))) (ELam ((PVar "loc")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "recordFieldValue") (EVar "loc")) (EVar "field")) (EVar "inner")) (EVar "t"))) (ELam ((PVar "value")) (EApp (EVar "deferPure") (ERecordCreate "PathAssign" ((fa "start" (EVar "start")) (fa "written" (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EBinOp "::" (EVar "field") (EVar "inner")))) (fa "field" (EVar "field")) (fa "inner" (EVar "inner")) (fa "value" (EVar "value"))))))))))))))))))))
(DTypeSig false "innerFieldName" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "innerFieldName" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDot"))) (ELam (PWild) (EVar "identNameP"))))
(DTypeSig false "recordFieldValue" (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))))
(DFunDef false "recordFieldValue" (PWild PWild PWild (PCon "TEqual")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "committedExpr") (ELit (LString "expected a record field value after `=`"))) (EVar "parseBracketElem")))))
(DFunDef false "recordFieldValue" ((PVar "loc") (PVar "field") (PList) PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "ELoc") (EVar "loc")) (EApp (EVar "EVar") (EVar "field")))))
(DFunDef false "recordFieldValue" (PWild PWild PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `=` after the field name in a record update"))))
(DTypeSig false "updateAssigns" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "PathAssign")) (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "FieldAssign"))))))
(DFunDef false "updateAssigns" ((PVar "base") (PVar "items")) (EMatch (EApp (EApp (EVar "expandPaths") (EVar "base")) (EVar "items")) (arm (PCon "Ok" (PVar "assigns")) () (EApp (EVar "deferPure") (EVar "assigns"))) (arm (PCon "Err" (PVar "repeated")) () (EApp (EApp (EVar "fatalAtP") (EApp (EVar "repeatedFieldMsg") (EFieldAccess (EVar "repeated") "written"))) (EFieldAccess (EVar "repeated") "start")))))
(DTypeSig false "repeatedFieldMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "repeatedFieldMsg" ((PVar "written")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` assigns to a field this update already assigns; give each field one value, and write the paths through one field next to each other, as in `{ r | a.b = 1, a.c = 2 }`"))))
(DTypeSig false "expandPaths" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "PathAssign")) (TyApp (TyApp (TyCon "Result") (TyCon "PathAssign")) (TyApp (TyCon "List") (TyCon "FieldAssign"))))))
(DFunDef false "expandPaths" ((PVar "base") (PVar "items0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PVar "seen") (PCons (PVar "item") (PVar "rest"))) (EBlock (DoLet false false (PVar "field") (EFieldAccess (EVar "item") "field")) (DoLet false false (PVar "seen2") (EApp (EApp (EApp (EVar "omInsert") (EVar "field")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "field")) (EVar "seen")) (EApp (EVar "Err") (EVar "item")) (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "item") "inner")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EApp (EVar "FieldAssign") (EVar "field")) (EFieldAccess (EVar "item") "value")) (EVar "$sec$s")))) (EApp (EApp (EVar "go") (EVar "seen2")) (EVar "rest"))) (ELet false (PVar "access") (EApp (EApp (EApp (EVar "EFieldAccess") (EVar "base")) (EVar "field")) (EVar "unminted")) (ELet false (PTuple (PVar "through") (PVar "others")) (EApp (EApp (EVar "pathsThrough") (EVar "field")) (EBinOp "::" (EVar "item") (EVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expandPaths") (EVar "access")) (EVar "through"))) (ELam ((PVar "nested")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "go") (EVar "seen2")) (EVar "others"))) (ELam ((PVar "assigns")) (EApp (EVar "Ok") (EBinOp "::" (EApp (EApp (EVar "FieldAssign") (EVar "field")) (EApp (EApp (EApp (EVar "ERecordUpdate") (EVar "access")) (EVar "nested")) (EVar "unminted"))) (EVar "assigns")))))))))))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "items0"))))
(DTypeSig false "pathsThrough" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PathAssign")) (TyTuple (TyApp (TyCon "List") (TyCon "PathAssign")) (TyApp (TyCon "List") (TyCon "PathAssign"))))))
(DFunDef false "pathsThrough" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "pathsThrough" ((PVar "field") (PAs "items" (PCons (PVar "item") (PVar "rest")))) (EMatch (EFieldAccess (EVar "item") "inner") (arm (PCons (PVar "next") (PVar "inner")) ((GBool (EBinOp "==" (EFieldAccess (EVar "item") "field") (EVar "field")))) (EBlock (DoLet false false (PTuple (PVar "through") (PVar "others")) (EApp (EApp (EVar "pathsThrough") (EVar "field")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (ERecordUpdate (EVar "item") ((fa "field" (EVar "next")) (fa "inner" (EVar "inner")))) (EVar "through")) (EVar "others"))))) (arm PWild () (ETuple (EListLit) (EVar "items")))))
(DTypeSig false "parseInterp" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseInterp" () (EApp (EApp (EVar "$core.deferThen") (EVar "interpOpenStr")) (ELam ((PVar "s0")) (EApp (EApp (EVar "$core.deferThen") (EVar "interpRest")) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EApp (EVar "EStringInterp") (EBinOp "::" (EApp (EVar "InterpStr") (EVar "s0")) (EVar "rest")))))))))
(DTypeSig false "interpOpenStr" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "interpOpenStr" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "interpOpenFor") (EVar "t")))))
(DTypeSig false "interpOpenFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "interpOpenFor" ((PCon "TInterpOpen" (PVar "s"))) (EApp (EVar "emit") (EVar "s")))
(DFunDef false "interpOpenFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected interpolation open"))))
(DTypeSig false "interpRest" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "InterpPart"))))
(DFunDef false "interpRest" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "interpRestFor") (EVar "e")) (EVar "t"))))))) (EVar "pos")))))
(DTypeSig false "interpRestFor" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "InterpPart"))))))
(DFunDef false "interpRestFor" ((PVar "e") (PCon "TInterpMid" (PVar "s"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "interpRest")) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EApp (EVar "InterpExpr") (EVar "e")) (EBinOp "::" (EApp (EVar "InterpStr") (EVar "s")) (EVar "rest")))))))))
(DFunDef false "interpRestFor" ((PVar "e") (PCon "TInterpEnd" (PVar "s"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EListLit (EApp (EVar "InterpExpr") (EVar "e")) (EApp (EVar "InterpStr") (EVar "s")))))))
(DFunDef false "interpRestFor" (PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `}` after the expression of this interpolation"))))
(DTypeSig false "parseBracketBlock" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseBracketBlock" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TIndent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseStmts")) (ELam ((PVar "stmts")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "unrecordSoleStmt") (EVar "stmts"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "blockOrExpr") (EVar "stmts"))))))))))))
(DTypeSig false "unrecordSoleStmt" (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "unrecordSoleStmt" ((PList (PCon "DoExpr" PWild))) (EVar "forgetLatestUnitStart"))
(DFunDef false "unrecordSoleStmt" (PWild) (EApp (EVar "deferPure") (ELit LUnit)))
(DTypeSig false "parseBracketElem" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseBracketElem" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "parseBracketBlock")) (EVar "parseExpr"))) (EVar "pos")))))
(DTypeSig false "parseParen" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseParen" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "committedExpr") (ELit (LString "expected a complete parenthesized expression"))) (EApp (EVar "parenFor") (EVar "t"))))))))
(DTypeSig false "committedExpr" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Parser") (TyCon "Expr")) (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "committedExpr" ((PVar "msg") (PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "p")) (EVar "pos")) (arm (PCon "PErr" (PVar "f") (PVar "q")) () (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EVar "committedErrorPos") (EVar "ctx")) (EVar "q"))) (DoLet false false (PVar "reason") (EMatch (EVar "f") (arm (PCon "FailExpect" (PCon "TNewline") (PCon "TRParen")) () (EIf (EBinOp ">" (EVar "loc") (EVar "q")) (EApp (EVar "FailMsg") (ELit (LString "unexpected end of input; expected `)`"))) (EVar "f"))) (arm PWild () (EIf (EBinOp ">" (EVar "q") (EVar "pos")) (EVar "f") (EApp (EVar "FailMsg") (EVar "msg")))))) (DoExpr (EApp (EApp (EVar "PFatal") (EVar "reason")) (EVar "loc"))))) (arm (PVar "r") () (EVar "r"))))))
(DTypeSig false "committedErrorPos" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "committedErrorPos" ((PVar "ctx") (PVar "q")) (EBlock (DoLet false false (PVar "toks") (EApp (EVar "contextTokens") (EVar "ctx"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EVar "q") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EVar "toks"))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "q")) (EVar "TNewline"))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "q") (ELit (LInt 1)))) (EVar "TEof"))) (EBinOp "+" (EVar "q") (ELit (LInt 1))) (EVar "q")))))
(DTypeSig false "parenFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "parenFor" ((PCon "TRParen")) (EApp (EVar "emit") (EApp (EVar "ELit") (EVar "LUnit"))))
(DFunDef false "parenFor" ((PCon "TMinus")) (EApp (EApp (EVar "parseOrElse") (EVar "bareMinusSection")) (EVar "parseParenExpr")))
(DFunDef false "parenFor" ((PCon "TMinusTight")) (EApp (EApp (EVar "parseOrElse") (EVar "bareMinusSection")) (EVar "parseParenExpr")))
(DFunDef false "parenFor" ((PCon "TDot")) (EApp (EVar "fatalP") (EApp (EVar "GenericParse") (ELit (LString "a field has no section of its own; write a lambda, such as `r => r.name`")))))
(DFunDef false "parenFor" ((PVar "t")) (EApp (EVar "parenSectionOr") (EVar "t")))
(DTypeSig false "parenSectionOr" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "parenSectionOr" ((PVar "t")) (EMatch (EApp (EVar "sectionOpStr") (EVar "t")) (arm (PCon "Some" (PVar "op")) () (EApp (EVar "parseSectionOp") (EVar "op"))) (arm (PCon "None") () (EVar "parseParenExpr"))))
(DTypeSig false "bareMinusSection" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "bareMinusSection" () (EApp (EApp (EVar "$core.deferThen") (EVar "operatorPlace")) (ELam ((PVar "op")) (EApp (EApp (EVar "$core.deferThen") (EVar "expectMinus")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "ESection") (EApp (EApp (EVar "SecBare") (ELit (LString "-"))) (EApp (EVar "operatorToken") (EVar "op"))))))))))))
(DTypeSig false "expectMinus" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "expectMinus" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "expectMinusGo") (EVar "t")))))
(DTypeSig false "expectMinusGo" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "expectMinusGo" ((PCon "TMinus")) (EApp (EVar "emit") (ELit LUnit)))
(DFunDef false "expectMinusGo" ((PCon "TMinusTight")) (EApp (EVar "emit") (ELit LUnit)))
(DFunDef false "expectMinusGo" (PWild) (EApp (EVar "failP") (ELit (LString "expected `-`"))))
(DTypeSig false "parseSectionOp" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "parseSectionOp" ((PVar "op")) (EApp (EApp (EVar "$core.deferThen") (EVar "operatorPlace")) (ELam ((PVar "place")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "sectionTail") (EVar "op")) (EApp (EVar "operatorToken") (EVar "place"))) (EVar "t")))))))))
(DTypeSig false "operatorToken" (TyFun (TyCon "OpPlace") (TyCon "Loc")))
(DFunDef false "operatorToken" ((PCon "OpPlace" (PVar "at") PWild)) (EVar "at"))
(DTypeSig false "sectionTail" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))))
(DFunDef false "sectionTail" ((PVar "op") (PVar "at") (PCon "TRParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "ESection") (EApp (EApp (EVar "SecBare") (EVar "op")) (EVar "at")))))))
(DFunDef false "sectionTail" ((PVar "op") (PVar "at") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "ESection") (EApp (EApp (EApp (EVar "SecRight") (EVar "op")) (EVar "e")) (EVar "at")))))))))
(DTypeSig false "parseParenExpr" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseParenExpr" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "parseOrAltsExpr")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "es")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "optTrailingCommaTuple") (EVar "es"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "parenResult") (EVar "es")))))))))) (EVar "pos")))))
(DTypeSig false "parseOrAltsExpr" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseOrAltsExpr" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBracketElem")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "orAltExpr"))) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EApp (EApp (EVar "orExprOf") (EVar "e")) (EVar "rest")))))))) (EVar "pos")))))
(DTypeSig false "orAltExpr" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "orAltExpr" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TPipe"))) (ELam (PWild) (EVar "parseBracketElem"))))
(DTypeSig false "orExprOf" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr"))))
(DFunDef false "orExprOf" ((PVar "e") (PList)) (EVar "e"))
(DFunDef false "orExprOf" ((PVar "e") (PVar "rest")) (EApp (EVar "EOrPat") (EBinOp "::" (EVar "e") (EVar "rest"))))
(DTypeSig false "parenResult" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr")))
(DFunDef false "parenResult" ((PList (PVar "e"))) (EApp (EVar "leftSectionOrExpr") (EVar "e")))
(DFunDef false "parenResult" ((PVar "es")) (EApp (EVar "ETuple") (EVar "es")))
(DTypeSig false "leftSectionOrExpr" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "leftSectionOrExpr" ((PVar "e")) (EApp (EApp (EVar "leftSectionGo") (EVar "e")) (EApp (EVar "stripLoc1") (EVar "e"))))
(DTypeSig false "leftSectionGo" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "leftSectionGo" ((PVar "orig") (PCon "EBinOp" (PVar "op") (PVar "lhs") (PVar "rhs") (PVar "place"))) (EApp (EApp (EApp (EApp (EApp (EVar "leftSectionRhs") (EVar "orig")) (EVar "op")) (EVar "lhs")) (EApp (EVar "operatorToken") (EVar "place"))) (EApp (EVar "stripLoc1") (EVar "rhs"))))
(DFunDef false "leftSectionGo" ((PVar "orig") PWild) (EVar "orig"))
(DTypeSig false "leftSectionRhs" (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyCon "Expr")))))))
(DFunDef false "leftSectionRhs" (PWild (PVar "op") (PVar "lhs") (PVar "at") (PCon "EVar" (PLit (LString "_")))) (EApp (EVar "ESection") (EApp (EApp (EApp (EVar "SecLeft") (EVar "lhs")) (EVar "op")) (EVar "at"))))
(DFunDef false "leftSectionRhs" ((PVar "orig") PWild PWild PWild PWild) (EVar "orig"))
(DTypeSig false "sectionOpStr" (TyFun (TyCon "Token") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "sectionOpStr" ((PCon "TPlus")) (EApp (EVar "Some") (ELit (LString "+"))))
(DFunDef false "sectionOpStr" ((PCon "TStar")) (EApp (EVar "Some") (ELit (LString "*"))))
(DFunDef false "sectionOpStr" ((PCon "TSlash")) (EApp (EVar "Some") (ELit (LString "/"))))
(DFunDef false "sectionOpStr" ((PCon "TMod")) (EApp (EVar "Some") (ELit (LString "%"))))
(DFunDef false "sectionOpStr" ((PCon "TEqEq")) (EApp (EVar "Some") (ELit (LString "=="))))
(DFunDef false "sectionOpStr" ((PCon "TNeq")) (EApp (EVar "Some") (ELit (LString "/="))))
(DFunDef false "sectionOpStr" ((PCon "TLt")) (EApp (EVar "Some") (ELit (LString "<"))))
(DFunDef false "sectionOpStr" ((PCon "TGt")) (EApp (EVar "Some") (ELit (LString ">"))))
(DFunDef false "sectionOpStr" ((PCon "TLeq")) (EApp (EVar "Some") (ELit (LString "<="))))
(DFunDef false "sectionOpStr" ((PCon "TGeq")) (EApp (EVar "Some") (ELit (LString ">="))))
(DFunDef false "sectionOpStr" ((PCon "TAnd")) (EApp (EVar "Some") (ELit (LString "&&"))))
(DFunDef false "sectionOpStr" ((PCon "TOr")) (EApp (EVar "Some") (ELit (LString "||"))))
(DFunDef false "sectionOpStr" ((PCon "TCons")) (EApp (EVar "Some") (ELit (LString "::"))))
(DFunDef false "sectionOpStr" ((PCon "TPlusPlus")) (EApp (EVar "Some") (ELit (LString "++"))))
(DFunDef false "sectionOpStr" ((PCon "TPipeRight")) (EApp (EVar "Some") (ELit (LString "|>"))))
(DFunDef false "sectionOpStr" ((PCon "TRCompose")) (EApp (EVar "Some") (ELit (LString ">>"))))
(DFunDef false "sectionOpStr" ((PCon "TLCompose")) (EApp (EVar "Some") (ELit (LString "<<"))))
(DFunDef false "sectionOpStr" (PWild) (EVar "None"))
(DTypeSig false "parseListE" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseListE" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBracket"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "listFor") (EVar "t")))))))
(DTypeSig false "listFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "listFor" ((PCon "TRBracket")) (EApp (EVar "emit") (EApp (EVar "EListLit") (EListLit))))
(DFunDef false "listFor" (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBracketElem")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "listRest") (EVar "first")) (EVar "t")))))))
(DTypeSig false "listRest" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "listRest" ((PVar "first") (PCon "TDotDot")) (EApp (EApp (EVar "rangeAfter") (EVar "first")) (EVar "False")))
(DFunDef false "listRest" ((PVar "first") (PCon "TDotDotEq")) (EApp (EApp (EVar "rangeAfter") (EVar "first")) (EVar "True")))
(DFunDef false "listRest" ((PVar "first") (PCon "TComma")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "listAfterComma") (EVar "first")) (EVar "t")))))))
(DFunDef false "listRest" ((PVar "first") (PCon "TRBracket")) (EApp (EVar "finishSingletonList") (EVar "first")))
(DFunDef false "listRest" (PWild (PCon "TPipe")) (EApp (EVar "fatalP") (EApp (EVar "GenericParse") (ELit (LString "Medaka has no list comprehensions; write `map (x => …) xs`, `filter` for a condition, and `flatMap` for a second generator")))))
(DFunDef false "listRest" (PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `,`, `..`, `..=` or `]` in the list"))))
(DTypeSig false "finishSingletonList" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "finishSingletonList" ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "EListLit") (EListLit (EVar "first")))))))
(DTypeSig false "listAfterComma" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "listAfterComma" ((PVar "first") (PCon "TRBracket")) (EApp (EVar "finishSingletonList") (EVar "first")))
(DFunDef false "listAfterComma" ((PVar "first") PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "parseBracketElem")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.deferThen") (EVar "optTrailingComma")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "deferWhen") (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "TDotDot")) (EBinOp "==" (EVar "t") (EVar "TDotDotEq")))) (EApp (EVar "fatalP") (EVar "steppedRangeMsg")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBracket"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "EListLit") (EBinOp "::" (EVar "first") (EVar "rest")))))))))))))))
(DTypeSig false "steppedRangeMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "steppedRangeMsg" () (EApp (EVar "GenericParse") (ELit (LString "a range counts up by one and takes no step; map over one instead, as in `map (i => lo + i * step) [0..n]`"))))
(DTypeSig false "rangeAfter" (TyFun (TyCon "Expr") (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "rangeAfter" ((PVar "lo") (PVar "incl")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "rangeHi")) (ELam ((PVar "hi")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBracket"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "ERangeList") (EVar "lo")) (EVar "hi")) (EVar "incl"))))))))))
(DTypeSig false "rangeHi" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "rangeHi" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "rangeHiFor") (EVar "t")))))
(DTypeSig false "rangeHiFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "rangeHiFor" ((PCon "TLt")) (EApp (EVar "failP") (ELit (LString "`..` already stops before its upper bound: write `lo..hi`, or `lo..=hi` to include it"))))
(DFunDef false "rangeHiFor" (PWild) (EVar "parseExpr"))
(DTypeSig false "parseArray" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseArray" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLArray"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "arrayFor") (EVar "t")))))))
(DTypeSig false "arrayFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "arrayFor" ((PCon "TRArray")) (EApp (EVar "emit") (EApp (EVar "EArrayLit") (EListLit))))
(DFunDef false "arrayFor" (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBracketElem")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "arrayRest") (EVar "first")) (EVar "t")))))))
(DTypeSig false "arrayRest" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "arrayRest" ((PVar "first") (PCon "TDotDot")) (EApp (EApp (EVar "arrayRangeAfter") (EVar "first")) (EVar "False")))
(DFunDef false "arrayRest" ((PVar "first") (PCon "TDotDotEq")) (EApp (EApp (EVar "arrayRangeAfter") (EVar "first")) (EVar "True")))
(DFunDef false "arrayRest" ((PVar "first") (PCon "TComma")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "arrayAfterComma") (EVar "first")) (EVar "t")))))))
(DFunDef false "arrayRest" ((PVar "first") (PCon "TRArray")) (EApp (EVar "finishSingletonArray") (EVar "first")))
(DFunDef false "arrayRest" (PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `,`, `..`, `..=` or `|]` in the array"))))
(DTypeSig false "finishSingletonArray" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "finishSingletonArray" ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "EArrayLit") (EListLit (EVar "first")))))))
(DTypeSig false "arrayAfterComma" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "arrayAfterComma" ((PVar "first") (PCon "TRArray")) (EApp (EVar "finishSingletonArray") (EVar "first")))
(DFunDef false "arrayAfterComma" ((PVar "first") PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "parseBracketElem")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.deferThen") (EVar "optTrailingComma")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRArray"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "EArrayLit") (EBinOp "::" (EVar "first") (EVar "rest")))))))))))
(DTypeSig false "arrayRangeAfter" (TyFun (TyCon "Expr") (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "arrayRangeAfter" ((PVar "lo") (PVar "incl")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "rangeHi")) (ELam ((PVar "hi")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRArray"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "ERangeArray") (EVar "lo")) (EVar "hi")) (EVar "incl"))))))))))
(DTypeSig false "parseIf" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseIf" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TIf"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "ifKind") (EVar "t")))))))
(DTypeSig false "ifKind" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "ifKind" ((PCon "TLet")) (EVar "ifLet"))
(DFunDef false "ifKind" ((PCon "TIndent")) (EApp (EVar "failP") (EVar "ifConditionOnItsLine")))
(DFunDef false "ifKind" (PWild) (EVar "ifPlain"))
(DTypeSig false "ifConditionOnItsLine" (TyCon "String"))
(DFunDef false "ifConditionOnItsLine" () (ELit (LString "the condition of an `if` begins on the `if` line, as in `if a > b then …`; a long condition continues onto the next line after a trailing operator such as `&&`")))
(DTypeSig false "ifLet" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "ifLet" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLet"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePat")) (ELam ((PVar "pat")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "scrut")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TThen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "thenE")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TElse"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "elseE")) (EApp (EVar "deferPure") (EApp (EApp (EVar "EMatch") (EVar "scrut")) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "pat")) (EListLit)) (EVar "thenE")) (EApp (EApp (EApp (EVar "Arm") (EVar "guardMiss")) (EListLit)) (EVar "elseE"))))))))))))))))))))))
(DTypeSig false "ifPlain" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "ifPlain" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "cond")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TThen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBranch")) (ELam ((PVar "thenE")) (EApp (EApp (EVar "$core.deferThen") (EVar "elseBranch")) (ELam ((PVar "elseE")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "EIf") (EVar "cond")) (EVar "thenE")) (EVar "elseE")))))))))))) (EVar "pos")))))
(DTypeSig false "elseBranch" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "elseBranch" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "elsePresent")) (EApp (EVar "deferPure") (EApp (EVar "ELit") (EVar "LUnit"))))) (EVar "pos")))))
(DTypeSig false "elsePresent" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "elsePresent" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TElse"))) (ELam (PWild) (EVar "parseBranch"))))
(DTypeSig false "parseBranch" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseBranch" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "branchBlock")) (EVar "parseExpr"))) (EVar "pos")))))
(DTypeSig false "branchBlock" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "branchBlock" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseBracketBlock")) (EVar "pos")))))
(DTypeSig false "parseLet" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseLet" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLet"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "letExprKind") (EVar "t"))) (ELam ((PVar "e")) (EApp (EVar "deferPure") (EApp (EApp (EVar "atLetSite") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1))))) (EVar "e"))))))))))))))
(DTypeSig false "letExprKind" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "letExprKind" ((PCon "TMut")) (EApp (EVar "failP") (EVar "letMutRemovedMsg")))
(DFunDef false "letExprKind" ((PCon "TRec")) (EVar "letRecExpr"))
(DFunDef false "letExprKind" ((PCon "TIdent" (PVar "name"))) (EApp (EVar "letIdentExpr") (EVar "name")))
(DFunDef false "letExprKind" (PWild) (EVar "letPatExpr"))
(DTypeSig false "expectLetIn" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "expectLetIn" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "letInFor") (EVar "t")))))
(DTypeSig false "letInFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "letInFor" ((PVar "t")) (EMatch (EApp (EVar "letWithoutBody") (EVar "t")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "unexpectedTokenMsg") (EVar "t")))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "None") () (EApp (EVar "expectTok") (EVar "TIn")))))
(DTypeSig false "letWithoutBody" (TyFun (TyCon "Token") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "letWithoutBody" ((POr (PCon "TRParen") (PCon "TRBracket") (PCon "TRBrace") (PCon "TRArray") (PCon "TComma"))) (EApp (EVar "Some") (ELit (LString "a `let` between brackets needs `in` and a value after its binding, as in `let x = 1 in x + 2`, because a line break does not end a binding there"))))
(DFunDef false "letWithoutBody" ((POr (PCon "TNewline") (PCon "TIndent") (PCon "TDedent") (PCon "TThen") (PCon "TElse"))) (EApp (EVar "Some") (ELit (LString "a `let` in the middle of a line needs `in` and a value after its binding, as in `let x = 1 in x + 2`; one that starts a line of a block does not"))))
(DFunDef false "letWithoutBody" (PWild) (EVar "None"))
(DTypeSig false "letIdentExpr" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "letIdentExpr" ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "params")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "letIdentExprRest") (EVar "name")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1))))) (EVar "params")) (EVar "t")))))))))))))
(DTypeSig false "letIdentExprRest" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))))
(DFunDef false "letIdentExprRest" ((PVar "name") (PVar "nameLoc") (PList) (PCon "TColon")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e1")) (EApp (EApp (EVar "$core.deferThen") (EVar "expectLetIn")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e2")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "nameLoc")) (EVar "noBinderId"))) (EApp (EApp (EVar "EAnnot") (EVar "e1")) (EVar "ty"))) (EVar "e2"))))))))))))))))
(DFunDef false "letIdentExprRest" ((PVar "name") (PVar "nameLoc") (PList) (PCon "TEqual")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e1")) (EApp (EApp (EVar "$core.deferThen") (EVar "expectLetIn")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e2")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "nameLoc")) (EVar "noBinderId"))) (EVar "e1")) (EVar "e2"))))))))))))
(DFunDef false "letIdentExprRest" ((PVar "name") (PVar "nameLoc") (PVar "params") (PCon "TEqual")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e1")) (EApp (EApp (EVar "$core.deferThen") (EVar "expectLetIn")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e2")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "True")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "nameLoc")) (EVar "noBinderId"))) (EApp (EApp (EVar "curryLam") (EVar "params")) (EVar "e1"))) (EVar "e2"))))))))))))
(DFunDef false "letIdentExprRest" (PWild PWild PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `:` or `=` after the `let` name"))))
(DTypeSig false "letPatExpr" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "letPatExpr" () (EApp (EApp (EVar "$core.deferThen") (EVar "parsePat")) (ELam ((PVar "pat")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e1")) (EApp (EApp (EVar "$core.deferThen") (EVar "expectLetIn")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e2")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "False")) (EVar "pat")) (EVar "e1")) (EVar "e2"))))))))))))))
(DTypeSig false "letRecExpr" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "letRecExpr" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRec"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "pats")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e1")) (EApp (EApp (EVar "$core.deferThen") (EVar "expectLetIn")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e2")) (ELet false (PVar "binder") (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1))))) (EVar "noBinderId")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "True")) (EVar "binder")) (EApp (EApp (EVar "curryLam") (EVar "pats")) (EVar "e1"))) (EVar "e2")))))))))))))))))))))))
(DTypeSig false "parseMatch" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseMatch" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "matchPos")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TMatch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "scrut")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TIndent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "parseArms") (EVar "matchPos"))) (ELam ((PVar "arms")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "ownLineWhereFor") (EApp (EApp (EVar "EMatch") (EVar "scrut")) (EVar "arms"))) (EVar "t"))) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "e")))))))))))))))))))
(DTypeSig false "parseArms" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Arm")))))
(DFunDef false "parseArms" ((PVar "matchPos")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "armsLoop") (EVar "matchPos")))))
(DTypeSig false "armsLoop" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Arm")))))
(DFunDef false "armsLoop" ((PVar "matchPos")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EIf (EBinOp "==" (EVar "t") (EVar "TDedent")) (EApp (EVar "deferPure") (EListLit)) (EApp (EVar "armsCons") (EVar "matchPos"))))))
(DTypeSig false "armsCons" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Arm")))))
(DFunDef false "armsCons" ((PVar "matchPos")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "parseArm") (EVar "matchPos"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "armsAfterFirst") (EVar "matchPos"))) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "a") (EVar "rest"))))))))))
(DTypeSig false "armsAfterFirst" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Arm")))))
(DFunDef false "armsAfterFirst" ((PVar "matchPos")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EIf (EBinOp "==" (EVar "t") (EVar "TWhere")) (EApp (EVar "deferPure") (EListLit)) (EApp (EVar "armsLoop") (EVar "matchPos"))))))
(DTypeSig false "parseArm" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyCon "Arm"))))
(DFunDef false "parseArm" ((PVar "matchPos")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseArmPat")) (EVar "pos")) (arm (PCon "POk" (PVar "pat") (PVar "q")) () (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseArmRest") (EVar "pos")) (EVar "pat"))) (EVar "q")) (arm (PCon "PFatal" (PCon "FailProblem" (PCon "ExpectedMatchArrow")) (PVar "at")) () (EBlock (DoLet false false (PVar "hint") (EIf (EApp (EApp (EVar "isAppliedCtorAt") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos")) (EVar "None") (EApp (EApp (EApp (EVar "scrutineeHint") (EVar "ctx")) (EVar "matchPos")) (EVar "pos")))) (DoExpr (EMatch (EVar "hint") (arm (PCon "Some" (PVar "kind")) () (EApp (EApp (EVar "PFatal") (EApp (EVar "FailProblem") (EVar "kind"))) (EVar "pos"))) (arm (PCon "None") () (EApp (EApp (EVar "PFatal") (EApp (EVar "FailProblem") (EVar "ExpectedMatchArrow"))) (EVar "at"))))))) (arm (PVar "r") () (EVar "r")))) (arm (PCon "PFatal" (PVar "f") (PVar "q")) () (EApp (EApp (EVar "PFatal") (EVar "f")) (EVar "q"))) (arm (PCon "PErr" PWild PWild) () (EBlock (DoLet false false (PVar "kind") (EMatch (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos")) (arm (PCon "TLBrace") () (EApp (EVar "GenericParse") (EVar "recordNeedsCtorMsg"))) (arm PWild () (EApp (EApp (EVar "optionOr") (EVar "ExpectedMatchArm")) (EApp (EApp (EApp (EVar "scrutineeHint") (EVar "ctx")) (EVar "matchPos")) (EVar "pos")))))) (DoExpr (EApp (EApp (EVar "PFatal") (EApp (EVar "FailProblem") (EVar "kind"))) (EVar "pos")))))))))
(DTypeSig false "scrutineeHint" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "scrutineeHint" ((PVar "ctx") (PVar "matchPos") (PVar "pos")) (EIf (EApp (EVar "contextHasTab") (EVar "ctx")) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EVar "matchContinuationHint") (EApp (EVar "contextTokens") (EVar "ctx"))) (EApp (EVar "contextOffsets") (EVar "ctx"))) (EApp (EVar "contextLineStarts") (EVar "ctx"))) (EVar "matchPos")) (EVar "pos"))))
(DTypeSig false "isAppliedCtorAt" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isAppliedCtorAt" ((PVar "toks") (PVar "pos")) (EBinOp "&&" (EApp (EVar "isTUpperTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))) (EApp (EVar "not") (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))))))
(DTypeSig false "parseArmRest" (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyApp (TyCon "Parser") (TyCon "Arm")))))
(DFunDef false "parseArmRest" ((PVar "p") (PVar "pat")) (EApp (EApp (EVar "$core.deferThen") (EVar "armGuardOpt")) (ELam ((PVar "guards")) (EApp (EApp (EVar "$core.deferThen") (EVar "matchArrow")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "matchBody")) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 0))) (EVar "p"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "Arm") (EVar "pat")) (EVar "guards")) (EVar "body"))))))))))))
(DTypeSig false "matchArrow" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "matchArrow" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "expectTok") (EVar "TFatArrow"))) (EVar "pos")) (arm (PCon "PErr" PWild (PVar "q")) () (EApp (EApp (EVar "PFatal") (EApp (EVar "FailProblem") (EApp (EApp (EVar "arrowMissingKind") (EVar "ctx")) (EVar "pos")))) (EVar "q"))) (arm (PVar "r") () (EVar "r"))))))
(DTypeSig false "arrowMissingKind" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyCon "ParseDiagnosticKind"))))
(DFunDef false "arrowMissingKind" ((PVar "ctx") (PVar "pos")) (EMatch (ETuple (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "peekP")) (EVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "peek2P")) (EVar "pos"))) (arm (PTuple (PCon "POk" (PCon "TIndent") PWild) (PCon "POk" (PCon "TPipe") PWild)) () (EVar "MatchGuardLines")) (arm (PTuple (PCon "POk" (PCon "TIndent") PWild) (PCon "POk" (PCon "TIf") PWild)) () (EApp (EVar "GenericParse") (EVar "guardLineMsg"))) (arm (PTuple (PCon "POk" (PCon "TIndent") PWild) (PCon "POk" (PCon "TFatArrow") PWild)) () (EApp (EVar "GenericParse") (EVar "arrowLineMsg"))) (arm PWild () (EVar "ExpectedMatchArrow"))))
(DTypeSig false "guardLineMsg" (TyCon "String"))
(DFunDef false "guardLineMsg" () (ELit (LString "the guard of a match arm starts on its pattern's line, as in `Some n if n > 0 => …`; move the `if` up, and wrap a long condition inside parentheses")))
(DTypeSig false "arrowLineMsg" (TyCon "String"))
(DFunDef false "arrowLineMsg" () (ELit (LString "the `=>` of a match arm goes on the line where its pattern or guard ends; move it up, and start the body on the next line")))
(DTypeSig false "matchBody" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "matchBody" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "branchBlock")) (EVar "parseBodyExpr"))) (EVar "pos")) (arm (PCon "PErr" (PVar "f") (PVar "q")) () (EApp (EApp (EVar "PFatal") (EVar "f")) (EVar "q"))) (arm (PVar "r") () (EVar "r"))))))
(DTypeSig false "armGuardOpt" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Guard"))))
(DFunDef false "armGuardOpt" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "armGuardFor") (EVar "t")))))
(DTypeSig false "armGuardFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Guard")))))
(DFunDef false "armGuardFor" ((PCon "TIf")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "sepBy1") (EVar "parseGuard")) (EApp (EVar "expectTok") (EVar "TComma"))))))
(DFunDef false "armGuardFor" (PWild) (EApp (EVar "deferPure") (EListLit)))
(DTypeSig true "clauseGuardIf" (TyCon "String"))
(DFunDef false "clauseGuardIf" () (ELit (LString "a clause is guarded with `|`, as in `f x | x > 0 = …`; `if` guards a `match` arm")))
(DTypeSig true "guardArmsWhereOpt" (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "guardArmsWhereOpt" ((PVar "arms")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "ownLineWhereFor") (EApp (EVar "EGuards") (EVar "arms"))) (EVar "t")))))
(DTypeSig false "ownLineWhereFor" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "ownLineWhereFor" ((PVar "body") (PCon "TWhere")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 5))) (EVar "p"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TIndent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseWhereBindings")) (ELam ((PVar "binds")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "ELetGroup") (EApp (EVar "coalesceClauses") (EVar "binds"))) (EVar "body"))))))))))))))))))
(DFunDef false "ownLineWhereFor" ((PVar "body") PWild) (EApp (EVar "deferPure") (EVar "body")))
(DTypeSig true "parseGuardArms" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "GuardArm"))))
(DFunDef false "parseGuardArms" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EIf (EBinOp "==" (EVar "t") (EVar "TEqual")) (EApp (EVar "failP") (EVar "equalsLineMsg")) (EVar "guardArmsLoop")))))))
(DTypeSig false "equalsLineMsg" (TyCon "String"))
(DFunDef false "equalsLineMsg" () (ELit (LString "the `=` of a definition goes on the line where its parameters end; move it up, and start the body on the next line")))
(DTypeSig false "guardArmsLoop" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "GuardArm"))))
(DFunDef false "guardArmsLoop" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "guardArmsCons")) (EApp (EVar "deferPure") (EListLit)))) (EVar "pos")))))
(DTypeSig false "guardArmsCons" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "GuardArm"))))
(DFunDef false "guardArmsCons" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArm")) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "guardArmsLoop")) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "a") (EVar "rest")))))))))) (EVar "pos")))))
(DTypeSig true "parseGuardArm" (TyApp (TyCon "Parser") (TyCon "GuardArm")))
(DFunDef false "parseGuardArm" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "parseGuardArmFor") (EVar "t")))))
(DTypeSig false "parseGuardArmFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "GuardArm"))))
(DFunDef false "parseGuardArmFor" ((PCon "TIf")) (EApp (EApp (EVar "$core.deferThen") (EVar "eqGuardShapeP")) (ELam ((PVar "looksGuard")) (EApp (EVar "parseGuardArmIf") (EVar "looksGuard")))))
(DFunDef false "parseGuardArmFor" (PWild) (EVar "parseGuardArmBody"))
(DTypeSig false "parseGuardArmIf" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "GuardArm"))))
(DFunDef false "parseGuardArmIf" ((PCon "True")) (EApp (EVar "fatalP") (EVar "eqGuardIfMsg")))
(DFunDef false "parseGuardArmIf" ((PCon "False")) (EVar "parseGuardArmBody"))
(DTypeSig false "parseGuardArmBody" (TyApp (TyCon "Parser") (TyCon "GuardArm")))
(DFunDef false "parseGuardArmBody" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TPipe"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "parseGuard")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "guards")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBody")) (ELam ((PVar "body")) (EApp (EVar "deferPure") (EApp (EApp (EVar "GuardArm") (EVar "guards")) (EVar "body"))))))))))))
(DTypeSig false "eqGuardIfMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "eqGuardIfMsg" () (EVar "EquationGuardIf"))
(DTypeSig false "eqGuardShapeFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "eqGuardShapeFrom" ((PVar "toks") (PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isLineEndTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isThenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isEqualTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "True") (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EVar "eqGuardShapeFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EVar "eqGuardShapeFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "eqGuardShapeFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig false "eqGuardShapeP" (TyApp (TyCon "Parser") (TyCon "Bool")))
(DFunDef false "eqGuardShapeP" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EApp (EApp (EApp (EVar "eqGuardShapeFrom") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos")) (ELit (LInt 0)))) (EVar "pos")))))
(DTypeSig false "parseGuard" (TyApp (TyCon "Parser") (TyCon "Guard")))
(DFunDef false "parseGuard" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EIf (EApp (EVar "endsLine") (EVar "t")) (EApp (EVar "fatalP") (EVar "guardQualLineMsg")) (EVar "guardQual")))))
(DTypeSig false "guardQualLineMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "guardQualLineMsg" () (EApp (EVar "GenericParse") (ELit (LString "the qualifiers of a guard stay on one line; join the next line to this one, or move part of the condition into a function"))))
(DTypeSig false "endsLine" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "endsLine" ((POr (PCon "TNewline") (PCon "TIndent") (PCon "TDedent"))) (EVar "True"))
(DFunDef false "endsLine" (PWild) (EVar "False"))
(DTypeSig false "guardQual" (TyApp (TyCon "Parser") (TyCon "Guard")))
(DFunDef false "guardQual" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "exprThenPat") (EVar "parsePipe")) (EVar "isLArrowTok")) (EVar "exprToPat")) (EVar "parsePat")) (EVar "guardBind")) (ELam ((PVar "e") (PVar "q")) (EApp (EApp (EVar "POk") (EApp (EVar "GBool") (EVar "e"))) (EVar "q")))) (EVar "ctx")) (EVar "pos")))))
(DTypeSig false "guardBind" (TyFun (TyCon "Pat") (TyApp (TyCon "Parser") (TyCon "Guard"))))
(DFunDef false "guardBind" ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLArrow"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePipe")) (ELam ((PVar "rhs")) (EApp (EVar "deferPure") (EApp (EApp (EVar "GBind") (EVar "p")) (EVar "rhs"))))))))
(DTypeSig true "parseBody" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseBody" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "indentedBody")) (EVar "parseBodyExpr"))) (EVar "pos")))))
(DTypeSig false "parseBodyExpr" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseBodyExpr" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e")) (EApp (EApp (EVar "parseOrElse") (EApp (EVar "whereEol") (EVar "e"))) (EApp (EApp (EVar "parseOrElse") (EApp (EVar "whereTail") (EVar "e"))) (EApp (EVar "deferPure") (EVar "e"))))))) (EVar "pos")))))
(DTypeSig false "whereEol" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "whereEol" ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TWhere"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 5))) (EVar "p"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "expectWhereIndent")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseWhereBindings")) (ELam ((PVar "binds")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "ELetGroup") (EApp (EVar "coalesceClauses") (EVar "binds"))) (EVar "e"))))))))))))))))
(DTypeSig false "whereTail" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "whereTail" ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TIndent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TWhere"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 5))) (EVar "p"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "expectWhereIndent")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseWhereBindings")) (ELam ((PVar "binds")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "ELetGroup") (EApp (EVar "coalesceClauses") (EVar "binds"))) (EVar "e"))))))))))))))))))))))
(DTypeSig false "expectWhereIndent" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "expectWhereIndent" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "whereIndentFor") (EVar "t")))))
(DTypeSig false "whereIndentFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "whereIndentFor" ((PAs "t" (POr (PCon "TNewline") (PCon "TDedent")))) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "unexpectedTokenMsg") (EVar "t")))) (ELit (LString " after `where`: the definitions of a `where` go on the lines after it, indented deeper than the `where`")))))
(DFunDef false "whereIndentFor" (PWild) (EApp (EVar "expectTok") (EVar "TIndent")))
(DData Public "BindClause" () ((variant "BindClause" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc")))) ())
(DTypeSig false "parseWhereBindings" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "BindClause"))))
(DFunDef false "parseWhereBindings" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EVar "whereBindingsLoop"))))
(DTypeSig false "whereBindingsLoop" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "BindClause"))))
(DFunDef false "whereBindingsLoop" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "whereBindingsCons")) (EApp (EVar "deferPure") (EListLit)))) (EVar "pos")))))
(DTypeSig false "whereBindingsCons" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "BindClause"))))
(DFunDef false "whereBindingsCons" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseWhereBinding")) (ELam ((PVar "b")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "whereBindingsLoop")) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "b") (EVar "rest")))))))))) (EVar "pos")))))
(DTypeSig false "parseWhereBinding" (TyApp (TyCon "Parser") (TyCon "BindClause")))
(DFunDef false "parseWhereBinding" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "pats")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "whereBindRest") (EVar "name")) (EVar "pats")) (EVar "t"))) (ELam ((PVar "b")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 3))) (EVar "p"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "withBindSite") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "p")) (EBinOp "+" (EVar "p") (ELit (LInt 1))))) (EVar "b"))))))))))))))))))
(DTypeSig false "withBindSite" (TyFun (TyCon "Loc") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyCon "BindClause"))))
(DFunDef false "withBindSite" ((PVar "site") (PTuple (PVar "name") (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "BindClause") (EVar "name")) (EVar "pats")) (EVar "body")) (EVar "site")))
(DTypeSig false "whereBindRest" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))
(DFunDef false "whereBindRest" ((PVar "name") (PList) (PCon "TColon")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EVar "localTypeEquals")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseRhsExpr")) (ELam ((PVar "body")) (EApp (EVar "deferPure") (ETuple (EVar "name") (EListLit) (EApp (EApp (EVar "EAnnot") (EVar "body")) (EVar "ty")))))))))))))
(DFunDef false "whereBindRest" ((PVar "name") (PVar "pats") (PCon "TEqual")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBody")) (ELam ((PVar "body")) (EApp (EVar "deferPure") (ETuple (EVar "name") (EVar "pats") (EVar "body"))))))))
(DFunDef false "whereBindRest" ((PVar "name") (PVar "pats") (PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArms")) (ELam ((PVar "arms")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "guardArmsWhereOpt") (EVar "arms"))) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EVar "deferPure") (ETuple (EVar "name") (EVar "pats") (EVar "body"))))))))))))
(DFunDef false "whereBindRest" ((PVar "name") (PVar "pats") (PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArm")) (ELam ((PVar "arm")) (EApp (EVar "deferPure") (ETuple (EVar "name") (EVar "pats") (EApp (EVar "EGuards") (EListLit (EVar "arm"))))))))
(DFunDef false "whereBindRest" (PWild PWild (PCon "TIf")) (EApp (EVar "failP") (EVar "clauseGuardIf")))
(DFunDef false "whereBindRest" (PWild PWild (PCon "TRec")) (EApp (EVar "fatalP") (EApp (EVar "reservedKeywordMsg") (ELit (LString "rec")))))
(DFunDef false "whereBindRest" (PWild PWild (PCon "TLet")) (EApp (EVar "fatalP") (EApp (EVar "reservedKeywordMsg") (ELit (LString "let")))))
(DFunDef false "whereBindRest" (PWild PWild (PVar "t")) (EApp (EApp (EVar "noPatternHere") (ELit (LString "expected a body for the `where` binding"))) (EVar "t")))
(DTypeSig true "coalesceClauses" (TyFun (TyApp (TyCon "List") (TyCon "BindClause")) (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "coalesceClauses" ((PList)) (EListLit))
(DFunDef false "coalesceClauses" ((PCons (PCon "BindClause" (PVar "name") (PVar "ps") (PVar "b") (PVar "site")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "coalesceGo") (EVar "name")) (EVar "site")) (EListLit (EApp (EApp (EVar "FunClause") (EVar "ps")) (EVar "b")))) (EVar "rest")))
(DTypeSig false "coalesceGo" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyFun (TyApp (TyCon "List") (TyCon "BindClause")) (TyApp (TyCon "List") (TyCon "LetBind")))))))
(DFunDef false "coalesceGo" ((PVar "name") (PVar "site") (PVar "acc") (PList)) (EListLit (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "name")) (EApp (EVar "reverseL") (EVar "acc"))) (EVar "site")) (EVar "noBinderId"))))
(DFunDef false "coalesceGo" ((PVar "name") (PVar "site") (PVar "acc") (PCons (PCon "BindClause" (PVar "n") (PVar "ps") (PVar "b") (PVar "nsite")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "coalesceStep") (EVar "name")) (EVar "site")) (EVar "acc")) (EVar "n")) (EVar "ps")) (EVar "b")) (EVar "nsite")) (EVar "rest")))
(DTypeSig false "coalesceStep" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "BindClause")) (TyApp (TyCon "List") (TyCon "LetBind")))))))))))
(DFunDef false "coalesceStep" ((PVar "name") (PVar "site") (PVar "acc") (PVar "n") (PVar "ps") (PVar "b") (PVar "nsite") (PVar "rest")) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EApp (EApp (EApp (EVar "coalesceGo") (EVar "name")) (EVar "site")) (EBinOp "::" (EApp (EApp (EVar "FunClause") (EVar "ps")) (EVar "b")) (EVar "acc"))) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "name")) (EApp (EVar "reverseL") (EVar "acc"))) (EVar "site")) (EVar "noBinderId")) (EApp (EApp (EApp (EApp (EVar "coalesceGo") (EVar "n")) (EVar "nsite")) (EListLit (EApp (EApp (EVar "FunClause") (EVar "ps")) (EVar "b")))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "indentedBody" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "indentedBody" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TIndent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseStmts")) (ELam ((PVar "stmts")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "unrecordSoleStmt") (EVar "stmts"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "ownLineWhereFor") (EApp (EVar "blockOrExpr") (EVar "stmts"))) (EVar "t"))) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "body"))))))))))))))) (EVar "pos")))))
(DTypeSig false "blockOrExpr" (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Expr")))
(DFunDef false "blockOrExpr" ((PList (PCon "DoExpr" (PVar "e")))) (EVar "e"))
(DFunDef false "blockOrExpr" ((PVar "stmts")) (EApp (EVar "EBlock") (EVar "stmts")))
(DTypeSig false "parseDo" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseDo" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseDoBlock") (EVar "TDo")) (EVar "False"))) (EVar "pos")))))
(DTypeSig false "parseDefer" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseDefer" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseDoBlock") (EVar "TDefer")) (EVar "True"))) (EVar "pos")))))
(DTypeSig false "parseDoBlock" (TyFun (TyCon "Token") (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "parseDoBlock" ((PVar "herald") (PVar "_deferred")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "herald"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TIndent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p0")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "doStmtsFrom") (EVar "p0"))) (ELam ((PVar "r")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "doBlockClose") (EVar "herald")) (EApp (EVar "fst") (EVar "r"))) (EApp (EVar "snd") (EVar "r"))) (EVar "t")))))))))))))
(DTypeSig false "doBlockClose" (TyFun (TyCon "Token") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))))
(DFunDef false "doBlockClose" ((PVar "herald") (PVar "lastStart") (PAs "stmts" (PCons PWild PWild)) (PCon "TWhere")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "doBlockResult") (EVar "herald")) (EVar "lastStart")) (EVar "stmts"))) (ELam ((PVar "block")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "ownLineWhereFor") (EVar "block")) (EVar "TWhere"))) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "e")))))))))
(DFunDef false "doBlockClose" ((PVar "herald") (PVar "lastStart") (PVar "stmts") PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EApp (EApp (EVar "doBlockResult") (EVar "herald")) (EVar "lastStart")) (EVar "stmts")))))
(DTypeSig false "doStmtsFrom" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "DoStmt"))))))
(DFunDef false "doStmtsFrom" ((PVar "p0")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "doStmtsLoop") (EVar "p0")))))
(DTypeSig false "doStmtsLoop" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "DoStmt"))))))
(DFunDef false "doStmtsLoop" ((PVar "lastStart")) (EApp (EApp (EVar "parseOrElse") (EVar "doStmtsCons")) (EApp (EVar "deferPure") (ETuple (EVar "lastStart") (EListLit)))))
(DTypeSig false "doStmtsCons" (TyApp (TyCon "Parser") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "DoStmt")))))
(DFunDef false "doStmtsCons" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseStmt")) (ELam ((PVar "ss")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "doStmtsLoop") (EVar "p"))) (ELam ((PVar "r")) (EApp (EVar "deferPure") (ETuple (EApp (EVar "fst") (EVar "r")) (EBinOp "++" (EVar "ss") (EApp (EVar "snd") (EVar "r"))))))))))))))
(DTypeSig false "doBlockResult" (TyFun (TyCon "Token") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "Parser") (TyCon "Expr"))))))
(DFunDef false "doBlockResult" ((PVar "herald") (PVar "lastStart") (PVar "stmts")) (EMatch (EApp (EVar "last") (EVar "stmts")) (arm (PCon "Some" (PCon "DoLet" PWild PWild PWild PWild PWild)) () (EApp (EApp (EVar "fatalProblemAtP") (EApp (EVar "doEndsInBindingMsg") (EVar "herald"))) (EVar "lastStart"))) (arm (PCon "Some" (PCon "DoBind" PWild PWild)) () (EApp (EApp (EVar "fatalProblemAtP") (EApp (EVar "doEndsInBindingMsg") (EVar "herald"))) (EVar "lastStart"))) (arm PWild () (EApp (EVar "deferPure") (EApp (EApp (EVar "EDo") (EApp (EVar "isDeferTok") (EVar "herald"))) (EVar "stmts"))))))
(DTypeSig false "doEndsInBindingMsg" (TyFun (TyCon "Token") (TyCon "ParseDiagnosticKind")))
(DFunDef false "doEndsInBindingMsg" ((PVar "herald")) (EApp (EVar "BlockEndsBinding") (EApp (EVar "blockWord") (EVar "herald"))))
(DTypeSig false "blockWord" (TyFun (TyCon "Token") (TyCon "String")))
(DFunDef false "blockWord" ((PCon "TDefer")) (ELit (LString "defer")))
(DFunDef false "blockWord" (PWild) (ELit (LString "do")))
(DTypeSig false "parseRhsExpr" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseRhsExpr" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "parseBracketBlock")) (EVar "parseExpr"))) (EVar "pos")))))
(DTypeSig false "parseStmts" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DoStmt"))))
(DFunDef false "parseStmts" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EVar "stmtsLoop"))))
(DTypeSig false "stmtsLoop" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DoStmt"))))
(DFunDef false "stmtsLoop" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "stmtsCons")) (EApp (EVar "deferPure") (EListLit)))) (EVar "pos")))))
(DTypeSig false "stmtsCons" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DoStmt"))))
(DFunDef false "stmtsCons" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseStmt")) (ELam ((PVar "ss")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "stmtsLoop")) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "++" (EVar "ss") (EVar "rest")))))))))) (EVar "pos")))))
(DTypeSig false "parseStmt" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DoStmt"))))
(DFunDef false "parseStmt" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "stmtFor") (EVar "t"))) (ELam ((PVar "ss")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 1))) (EVar "p"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "ss")))))))))))
(DTypeSig false "stmtFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DoStmt")))))
(DFunDef false "stmtFor" ((PCon "TLet")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseLetStmt")) (ELam ((PVar "s")) (EApp (EVar "deferPure") (EListLit (EVar "s"))))))
(DFunDef false "stmtFor" (PWild) (EVar "parseExprStmt"))
(DTypeSig false "parseLetStmt" (TyApp (TyCon "Parser") (TyCon "DoStmt")))
(DFunDef false "parseLetStmt" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLet"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "letKind") (EVar "t"))) (ELam ((PVar "stmt")) (EApp (EVar "deferPure") (EApp (EApp (EVar "letStmtAt") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1))))) (EVar "stmt"))))))))))))))
(DTypeSig false "letStmtAt" (TyFun (TyCon "Loc") (TyFun (TyCon "DoStmt") (TyCon "DoStmt"))))
(DFunDef false "letStmtAt" ((PVar "site") (PCon "DoLet" (PVar "m") (PVar "r") (PVar "p") (PVar "e") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "m")) (EVar "r")) (EVar "p")) (EVar "e")) (EVar "site")))
(DFunDef false "letStmtAt" ((PVar "site") (PCon "DoExpr" (PVar "e"))) (EApp (EVar "DoExpr") (EApp (EApp (EVar "atLetSite") (EVar "site")) (EVar "e"))))
(DFunDef false "letStmtAt" (PWild (PVar "stmt")) (EVar "stmt"))
(DTypeSig false "atLetSite" (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "atLetSite" ((PVar "site") (PCon "ELet" PWild (PVar "r") (PVar "p") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "site")) (EVar "r")) (EVar "p")) (EVar "e1")) (EVar "e2")))
(DFunDef false "atLetSite" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "letKind" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "DoStmt"))))
(DFunDef false "letKind" ((PCon "TMut")) (EApp (EVar "failP") (EVar "letMutRemovedMsg")))
(DFunDef false "letKind" ((PCon "TRec")) (EVar "letRecStmt"))
(DFunDef false "letKind" ((PCon "TIdent" (PVar "name"))) (EApp (EVar "letIdent") (EVar "name")))
(DFunDef false "letKind" (PWild) (EVar "letPat"))
(DTypeSig false "letRecStmt" (TyApp (TyCon "Parser") (TyCon "DoStmt")))
(DFunDef false "letRecStmt" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRec"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "pats")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "letValue")) (ELam ((PVar "e1")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EApp (EVar "letFunTailFor") (EVar "name")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "pats")) (EVar "e1")) (EVar "t")))))))))))))))))))))
(DTypeSig false "letIdent" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "DoStmt"))))
(DFunDef false "letIdent" ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "pats")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "letIdentBody") (EVar "name")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1))))) (EVar "pats")) (EVar "t")))))))))))))
(DTypeSig false "letIdentBody" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "DoStmt")))))))
(DFunDef false "letIdentBody" ((PVar "name") (PVar "nameLoc") (PList) (PCon "TColon")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EVar "localTypeEquals")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "letValue")) (ELam ((PVar "e1")) (EApp (EApp (EApp (EApp (EVar "letIdentRest") (EVar "name")) (EVar "nameLoc")) (EListLit)) (EApp (EApp (EVar "EAnnot") (EVar "e1")) (EVar "ty"))))))))))))
(DFunDef false "letIdentBody" (PWild PWild PWild (PCon "TPipe")) (EApp (EVar "failP") (EVar "letGuardMsg")))
(DFunDef false "letIdentBody" (PWild PWild PWild (PCon "TLBrace")) (EApp (EVar "failP") (EVar "recordParamMsg")))
(DFunDef false "letIdentBody" ((PVar "name") (PVar "nameLoc") (PVar "pats") (PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "u")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "deferWhen") (EBinOp "&&" (EBinOp "==" (EVar "t") (EVar "TIndent")) (EBinOp "==" (EVar "u") (EVar "TPipe")))) (EApp (EVar "failP") (EVar "letGuardMsg")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "deferWhen") (EBinOp "&&" (EBinOp "==" (EVar "t") (EVar "TIndent")) (EBinOp "==" (EVar "u") (EVar "TEqual")))) (EApp (EVar "failP") (EVar "equalsLineMsg")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "letValue")) (ELam ((PVar "e1")) (EApp (EApp (EApp (EApp (EVar "letIdentRest") (EVar "name")) (EVar "nameLoc")) (EVar "pats")) (EVar "e1")))))))))))))
(DTypeSig false "letValue" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "letValue" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "TNewline")) (EBinOp "==" (EVar "t") (EVar "TDedent"))) (EBinOp "==" (EVar "t") (EVar "TEof"))) (EApp (EVar "failP") (ELit (LString "expected a value after the `=` of this `let`; it stands on the same line, or on the next one indented deeper than the `let`"))) (EVar "parseRhsExpr")))))
(DTypeSig false "localTypeEquals" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "localTypeEquals" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EIf (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "TNewline")) (EBinOp "==" (EVar "t") (EVar "TDedent"))) (EApp (EVar "failP") (EVar "localSignatureMsg")) (EApp (EVar "expectTok") (EVar "TEqual"))))))
(DTypeSig false "localSignatureMsg" (TyCon "String"))
(DFunDef false "localSignatureMsg" () (ELit (LString "a local binding has no signature line of its own; write its type and value together, as in `double : Int -> Int = x => x * 2`, or define the function at the top level")))
(DTypeSig false "letGuardMsg" (TyCon "String"))
(DFunDef false "letGuardMsg" () (ELit (LString "a `let` binding takes no `|` guards; write `if … then … else …` after its `=`, or define the function in a `where`, whose clauses do")))
(DTypeSig false "letIdentRest" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "DoStmt")))))))
(DFunDef false "letIdentRest" ((PVar "name") (PVar "nameLoc") (PList) (PVar "e1")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "letTailFor") (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "nameLoc")) (EVar "noBinderId"))) (EVar "e1")) (EVar "t")))))
(DFunDef false "letIdentRest" ((PVar "name") (PVar "nameLoc") (PVar "pats") (PVar "e1")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EApp (EVar "letFunTailFor") (EVar "name")) (EVar "nameLoc")) (EVar "pats")) (EVar "e1")) (EVar "t")))))
(DTypeSig false "letFunTailFor" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "DoStmt"))))))))
(DFunDef false "letFunTailFor" ((PVar "name") (PVar "nameLoc") (PVar "pats") (PVar "e1") (PCon "TIn")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e2")) (EApp (EVar "deferPure") (EApp (EVar "DoExpr") (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "True")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "nameLoc")) (EVar "noBinderId"))) (EApp (EApp (EVar "curryLam") (EVar "pats")) (EVar "e1"))) (EVar "e2")))))))))
(DFunDef false "letFunTailFor" ((PVar "name") (PVar "nameLoc") (PVar "pats") (PVar "e1") PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "False")) (EVar "True")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "nameLoc")) (EVar "noBinderId"))) (EApp (EApp (EVar "curryLam") (EVar "pats")) (EVar "e1"))) (EVar "noDeclLoc"))))
(DTypeSig false "letPat" (TyApp (TyCon "Parser") (TyCon "DoStmt")))
(DFunDef false "letPat" () (EApp (EApp (EVar "$core.deferThen") (EVar "parsePat")) (ELam ((PVar "pat")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "letValue")) (ELam ((PVar "e1")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "letTailFor") (EVar "pat")) (EVar "e1")) (EVar "t")))))))))))
(DTypeSig false "letTailFor" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "DoStmt"))))))
(DFunDef false "letTailFor" ((PVar "pat") (PVar "e1") (PCon "TIn")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e2")) (EApp (EVar "deferPure") (EApp (EVar "DoExpr") (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "False")) (EVar "pat")) (EVar "e1")) (EVar "e2")))))))))
(DFunDef false "letTailFor" ((PVar "pat") (PVar "e1") PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "False")) (EVar "False")) (EVar "pat")) (EVar "e1")) (EVar "noDeclLoc"))))
(DTypeSig false "curryLam" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "curryLam" ((PList) (PVar "body")) (EVar "body"))
(DFunDef false "curryLam" ((PCons (PVar "p") (PVar "ps")) (PVar "body")) (EApp (EApp (EVar "ELam") (EListLit (EVar "p"))) (EApp (EApp (EVar "curryLam") (EVar "ps")) (EVar "body"))))
(DTypeSig false "parseExprStmt" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DoStmt"))))
(DFunDef false "parseExprStmt" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "exprThenPat") (EVar "parseExpr")) (EVar "isLArrowTok")) (EVar "bindStmts")) (EApp (EApp (EVar "deferMap") (EVar "bindTo")) (EVar "parsePat"))) (EVar "bindStmt")) (ELam ((PVar "e") (PVar "q")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EApp (EVar "exprStmtFor") (EVar "pos")) (EVar "e")) (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "q")))) (EVar "q")))) (EVar "ctx")) (EVar "pos")))))
(DTypeSig false "bindStmt" (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "DoStmt"))) (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DoStmt")))))
(DFunDef false "bindStmt" ((PVar "stmtsOf")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLArrow"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseRhsExpr")) (ELam ((PVar "rhs")) (EApp (EVar "deferPure") (EApp (EVar "stmtsOf") (EVar "rhs"))))))))
(DTypeSig false "bindTo" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "DoStmt")))))
(DFunDef false "bindTo" ((PVar "p") (PVar "rhs")) (EListLit (EApp (EApp (EVar "DoBind") (EVar "p")) (EVar "rhs"))))
(DTypeSig false "exprStmtFor" (TyFun (TyCon "Int") (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DoStmt")))))))
(DFunDef false "exprStmtFor" ((PVar "startPos") (PVar "e") (PCon "TEqual")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "rhs")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "assignFromLhs") (EVar "startPos")) (EVar "e")) (EVar "rhs"))) (ELam ((PVar "s")) (EApp (EVar "deferPure") (EListLit (EVar "s"))))))))))
(DFunDef false "exprStmtFor" (PWild (PVar "e") PWild) (EApp (EVar "deferPure") (EListLit (EApp (EVar "DoExpr") (EVar "e")))))
(DTypeSig false "bindStmts" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "DoStmt"))))))
(DFunDef false "bindStmts" ((PVar "lhs")) (EMatch (EApp (EVar "stripLoc") (EVar "lhs")) (arm (PCon "EAnnot" (PVar "inner") (PVar "ty")) () (EApp (EApp (EVar "bindAnnot") (EVar "inner")) (EVar "ty"))) (arm PWild () (EApp (EApp (EVar "map") (EVar "bindTo")) (EApp (EVar "exprToPat") (EVar "lhs"))))))
(DTypeSig false "bindAnnot" (TyFun (TyCon "Expr") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "DoStmt")))))))
(DFunDef false "bindAnnot" ((PVar "inner") (PVar "ty")) (EMatch (EApp (EVar "punLabel") (EVar "inner")) (arm (PCon "Some" (PTuple (PVar "x") (PVar "loc"))) ((GBool (EApp (EVar "not") (EBinOp "||" (EBinOp "==" (EVar "x") (ELit (LString "_"))) (EApp (EVar "isCtorName") (EVar "x")))))) (EApp (EVar "Some") (ELam ((PVar "rhs")) (EListLit (EApp (EApp (EVar "DoBind") (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "unplaced")) (EVar "noBinderId"))) (EVar "rhs")) (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "False")) (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "loc")) (EVar "noBinderId"))) (EApp (EApp (EVar "EAnnot") (EApp (EVar "EVar") (EVar "x"))) (EVar "ty"))) (EVar "noDeclLoc")))))) (arm PWild () (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EVar "bindTo") (EApp (EApp (EVar "PAnn") (EVar "p")) (EVar "ty"))))) (EApp (EVar "exprToPat") (EVar "inner"))))))
(DTypeSig false "assignFromLhs" (TyFun (TyCon "Int") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "DoStmt"))))))
(DFunDef false "assignFromLhs" ((PVar "startPos") (PVar "lhs") (PVar "rhs")) (EMatch (EApp (EVar "flattenFieldPath") (EVar "lhs")) (arm (PCon "Some" (PTuple (PVar "x") (PList))) () (EApp (EVar "deferPure") (EApp (EApp (EVar "DoAssign") (EVar "x")) (EVar "rhs")))) (arm (PCon "Some" (PTuple (PVar "x") (PVar "fs"))) () (EApp (EApp (EVar "fatalAtP") (EApp (EApp (EVar "fieldAssignRemovedMsg") (EVar "x")) (EVar "fs"))) (EVar "startPos"))) (arm (PCon "None") () (EApp (EVar "failP") (ELit (LString "only a name stands left of `=` in a block; write `let x = ...`, or `let f x = ...` for a function"))))))
(DTypeSig false "fieldAssignRemovedMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "fieldAssignRemovedMsg" ((PVar "x") (PVar "fs")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EBinOp "::" (EVar "x") (EVar "fs")))) (DoExpr (EIf (EApp (EVar "isCtorName") (EVar "x")) (EBinOp "++" (EBinOp "++" (ELit (LString "field assignment `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " = e` has been removed; bindings are immutable, so bind the new value to a new name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "field assignment `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " = e` has been removed; build an updated record instead, `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "recordUpdateText") (EVar "x")) (EVar "fs")))) (ELit (LString "`")))))))
(DTypeSig false "recordUpdateText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "recordUpdateText" (PWild (PList)) (ELit (LString "e")))
(DFunDef false "recordUpdateText" ((PVar "base") (PList (PVar "f"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "{ ")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " = e }"))))
(DFunDef false "recordUpdateText" ((PVar "base") (PCons (PVar "f") (PVar "fs"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "recordUpdateText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "")))) (EVar "fs"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "{ ")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "inner"))) (ELit (LString " }"))))))
(DTypeSig false "flattenFieldPath" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "flattenFieldPath" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "flattenFieldPath") (EVar "e")))
(DFunDef false "flattenFieldPath" ((PCon "EVar" (PVar "x"))) (EApp (EVar "Some") (ETuple (EVar "x") (EListLit))))
(DFunDef false "flattenFieldPath" ((PCon "EFieldAccess" (PVar "inner") (PVar "f") PWild)) (EApp (EApp (EVar "fieldPathExtend") (EApp (EVar "flattenFieldPath") (EVar "inner"))) (EVar "f")))
(DFunDef false "flattenFieldPath" ((POr (PCon "ELit" PWild) (PCon "EApp" PWild PWild) (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EAnnot" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EVar "None"))
(DTypeSig false "fieldPathExtend" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "fieldPathExtend" ((PCon "Some" (PTuple (PVar "x") (PVar "fs"))) (PVar "f")) (EApp (EVar "Some") (ETuple (EVar "x") (EBinOp "++" (EVar "fs") (EListLit (EVar "f"))))))
(DFunDef false "fieldPathExtend" ((PCon "None") PWild) (EVar "None"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_hints") ((mem "matchContinuationHint" false))))
(DUse false (UseGroup ("frontend" "parse_prescan") ((mem "letMutRemovedMsg" false))))
(DUse false (UseGroup ("frontend" "parse_foreign") ((mem "recordNeedsCtorMsg" false) (mem "recordParamMsg" false))))
(DUse false (UseGroup ("frontend" "parse_engine") ((mem "PR" true) (mem "PFail" true) (mem "ParserE" true) (mem "Parser" false) (mem "ParseContext" false) (mem "ParseMark" false) (mem "runPWith" false) (mem "contextTokens" false) (mem "contextOffsets" false) (mem "contextLineStarts" false) (mem "contextHasTab" false) (mem "contextP" false) (mem "getPos" false) (mem "peekTok" false) (mem "peekP" false) (mem "peek2P" false) (mem "advance" false) (mem "emit" false) (mem "expectTok" false) (mem "failP" false) (mem "fatalP" false) (mem "fatalProblemAtP" false) (mem "fatalAtP" false) (mem "orElse" false "parseOrElse") (mem "orElseFrom" false) (mem "many" false) (mem "sepBy1" false) (mem "sepThen" false) (mem "mark" false) (mem "rewind" false) (mem "locOfSpan" false) (mem "spanLoc" false) (mem "depthOf" false) (mem "withDepth" false) (mem "recordUnitStart" false) (mem "forgetLatestUnitStart" false) (mem "unexpectedTokenMsg" false) (mem "forgetDiscarded" false) (mem "discardedBeyond" false) (mem "noteDiscarded" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnosticKind" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "unplaced" false) (mem "guardMiss" false) (mem "OpPlace" true) (mem "TyConOrigin" true) (mem "noBinderId" false) (mem "unminted" false) (mem "negateLiteral" false) (mem "Lit" true) (mem "Ty" true) (mem "Pat" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "Loc" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "isThenTok" false))))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "isBracketCloseTok" false) (mem "isBracketOpenTok" false) (mem "isCloseDelim" false) (mem "isDeferTok" false) (mem "isEqualTok" false) (mem "isLayoutTok" false) (mem "isLineEndTok" false) (mem "isTUpperTok" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "joinWith" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("frontend" "parse_names") ((mem "identNameP" false) (mem "optTrailingComma" false) (mem "optTrailingCommaTuple" false) (mem "skipNewlines" false) (mem "operatorPlace" false) (mem "placeOfToken" false) (mem "isCtorName" false) (mem "aliasAdvice" false) (mem "maxNestDepth" false) (mem "nestTooDeepMsg" false) (mem "upperQualTail" false))))
(DUse false (UseGroup ("frontend" "parse_patterns") ((mem "lamParamPats" false) (mem "exprToParams" false) (mem "exprToPat" false) (mem "punLabel" false) (mem "stripLoc" false) (mem "stripLoc1" false) (mem "isIntMinLit" false) (mem "asAtOrElse" false) (mem "noPatternHere" false) (mem "parseArmPat" false) (mem "parsePat" false) (mem "reservedKeywordMsg" false) (mem "parseParamPat" false))))
(DUse false (UseGroup ("frontend" "parse_types") ((mem "annotTail" false) (mem "parseTy" false))))
(DTypeSig false "located" (TyFun (TyApp (TyCon "Parser") (TyCon "Expr")) (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "located" ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "p")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "spanLoc") (EVar "s")) (EVar "q"))) (ELam ((PVar "loc")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "ELoc") (EVar "loc")) (EVar "e"))))))))))))
(DTypeSig false "parseExpr" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseExpr" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseAssign")) (ELam ((PVar "e")) (EApp (EVar "annotOpt") (EVar "e"))))) (EVar "pos")))))
(DTypeSig false "parseAssign" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseAssign" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseLam")) (ELam ((PVar "e")) (EApp (EVar "assignOpt") (EVar "e"))))) (EVar "pos")))))
(DTypeSig false "assignTail" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "assignTail" ((PVar "lhs")) (EApp (EVar "located") (EApp (EVar "assignTailRaw") (EVar "lhs"))))
(DTypeSig false "assignTailRaw" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "assignTailRaw" ((PVar "lhs")) (EApp (EApp (EVar "$core.deferThen") (EVar "operatorPlace")) (ELam ((PVar "op")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColonEq"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseRhsExpr")) (ELam ((PVar "rhs")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "EBinOp") (ELit (LString ":="))) (EVar "lhs")) (EVar "rhs")) (EVar "op"))))))))))
(DTypeSig false "annotOpt" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "annotOpt" ((PVar "e")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos")) (arm (PCon "TColon") () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EApp (EVar "annotTail") (EVar "e"))) (EApp (EMethodRef "deferPure") (EVar "e")))) (EVar "pos"))) (arm PWild () (EApp (EApp (EVar "POk") (EVar "e")) (EVar "pos")))))))
(DTypeSig false "assignOpt" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "assignOpt" ((PVar "e")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos")) (arm (PCon "TColonEq") () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "assignTail") (EVar "e"))) (EVar "pos"))) (arm PWild () (EApp (EApp (EVar "POk") (EVar "e")) (EVar "pos")))))))
(DTypeSig false "parseLam" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseLam" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "exprThenPat") (EVar "parsePipe")) (EVar "isFatArrowTok")) (EVar "exprToParams")) (EVar "lamParamPats")) (ELam ((PVar "ps")) (EApp (EVar "located") (EApp (EVar "lamBody") (EVar "ps"))))) (EVar "POk")) (EVar "ctx")) (EVar "pos")))))
(DTypeSig false "exprThenPat" (TyFun (TyApp (TyCon "Parser") (TyCon "Expr")) (TyFun (TyFun (TyCon "Token") (TyCon "Bool")) (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyFun (TyVar "a") (TyApp (TyCon "Parser") (TyVar "b"))) (TyFun (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyVar "b")))) (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyVar "b")))))))))))
(DFunDef false "exprThenPat" ((PVar "asExpr") (PVar "arrow") (PVar "toPat") (PVar "asPat") (PVar "onPat") (PVar "onExpr") (PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "atStart") (EApp (EVar "mark") (EVar "ctx"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "asExpr")) (EVar "pos")) (arm (PCon "POk" (PVar "e") (PVar "q")) ((GBool (EApp (EVar "arrow") (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "q"))))) (EMatch (EApp (EVar "toPat") (EVar "e")) (arm (PCon "Some" (PVar "p")) () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "onPat") (EVar "p"))) (EVar "q"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "patBefore") (EVar "ctx")) (EVar "atStart")) (EVar "arrow")) (EVar "asPat")) (EVar "pos")) (arm (PCon "Ok" (PTuple (PVar "p") (PVar "end"))) () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "onPat") (EVar "p"))) (EVar "end"))) (arm (PCon "Err" (PVar "stop")) () (EApp (EApp (EVar "PFatal") (EApp (EVar "FailMsg") (ELit (LString "expected a pattern")))) (EVar "stop"))))))) (arm (PVar "read") ((GBool (EApp (EApp (EApp (EVar "gaveUp") (EVar "ctx")) (EVar "pos")) (EVar "read")))) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "patBefore") (EVar "ctx")) (EVar "atStart")) (EVar "arrow")) (EVar "asPat")) (EVar "pos")) (arm (PCon "Ok" (PTuple (PVar "p") (PVar "end"))) () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "onPat") (EVar "p"))) (EVar "end"))) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "thenPR") (EVar "read")) (EVar "onExpr"))))) (arm (PVar "read") () (EApp (EApp (EVar "thenPR") (EVar "read")) (EVar "onExpr")))))))
(DTypeSig false "patBefore" (TyFun (TyCon "ParseContext") (TyFun (TyCon "ParseMark") (TyFun (TyFun (TyCon "Token") (TyCon "Bool")) (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyTuple (TyVar "a") (TyCon "Int")))))))))
(DFunDef false "patBefore" ((PVar "ctx") (PVar "atStart") (PVar "arrow") (PVar "asPat") (PVar "pos")) (EBlock (DoLet false false (PVar "found") (EApp (EVar "mark") (EVar "ctx"))) (DoLet false false (PVar "discarded") (EApp (EApp (EVar "discardedBeyond") (EVar "ctx")) (EUnOp "-" (ELit (LInt 1))))) (DoExpr (EApp (EVar "rewind") (EVar "atStart"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "asPat")) (EVar "pos")) (arm (PCon "POk" (PVar "p") (PVar "q")) ((GBool (EApp (EVar "arrow") (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "q"))))) (EApp (EVar "Ok") (ETuple (EVar "p") (EVar "q")))) (arm (PVar "read") () (EBlock (DoLet false false (PVar "q") (EApp (EVar "stopOf") (EVar "read"))) (DoLet false false (PVar "stop") (EApp (EApp (EApp (EVar "option") (EVar "q")) (EVar "snd")) (EApp (EApp (EVar "discardedBeyond") (EVar "ctx")) (EVar "q")))) (DoExpr (EApp (EVar "rewind") (EVar "found"))) (DoExpr (EApp (EVar "forgetDiscarded") (EVar "ctx"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "f") (PVar "at"))) (EApp (EApp (EApp (EVar "noteDiscarded") (EVar "ctx")) (EVar "f")) (EVar "at")))) (EVar "discarded"))) (DoExpr (EApp (EVar "Err") (EVar "stop")))))))))
(DTypeSig false "stopOf" (TyFun (TyApp (TyCon "PR") (TyVar "a")) (TyCon "Int")))
(DFunDef false "stopOf" ((PCon "POk" PWild (PVar "q"))) (EVar "q"))
(DFunDef false "stopOf" ((PCon "PErr" PWild (PVar "q"))) (EVar "q"))
(DFunDef false "stopOf" ((PCon "PFatal" PWild (PVar "q"))) (EVar "q"))
(DTypeSig false "thenPR" (TyFun (TyApp (TyCon "PR") (TyVar "a")) (TyFun (TyFun (TyVar "a") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyVar "b")))) (TyApp (TyCon "PR") (TyVar "b")))))
(DFunDef false "thenPR" ((PCon "POk" (PVar "x") (PVar "q")) (PVar "k")) (EApp (EApp (EVar "k") (EVar "x")) (EVar "q")))
(DFunDef false "thenPR" ((PCon "PErr" (PVar "f") (PVar "q")) PWild) (EApp (EApp (EVar "PErr") (EVar "f")) (EVar "q")))
(DFunDef false "thenPR" ((PCon "PFatal" (PVar "f") (PVar "q")) PWild) (EApp (EApp (EVar "PFatal") (EVar "f")) (EVar "q")))
(DTypeSig false "gaveUp" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "PR") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "gaveUp" ((PVar "ctx") PWild (PCon "POk" PWild (PVar "q"))) (EMatch (EApp (EApp (EVar "discardedBeyond") (EVar "ctx")) (EVar "q")) (arm (PCon "Some" (PTuple PWild (PVar "far"))) () (EApp (EVar "not") (EApp (EApp (EVar "atSourceEnd") (EVar "ctx")) (EVar "far")))) (arm (PCon "None") () (EApp (EVar "isPatOnlyTok") (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "q"))))))
(DFunDef false "gaveUp" ((PVar "ctx") (PVar "start") (PCon "PErr" PWild (PVar "q"))) (EBlock (DoLet false false (PVar "far") (EApp (EApp (EApp (EVar "option") (EVar "q")) (EVar "snd")) (EApp (EApp (EVar "discardedBeyond") (EVar "ctx")) (EVar "q")))) (DoExpr (EBinOp "&&" (EBinOp ">" (EVar "far") (EVar "start")) (EApp (EVar "not") (EApp (EApp (EVar "atSourceEnd") (EVar "ctx")) (EVar "far")))))))
(DFunDef false "gaveUp" ((PVar "ctx") PWild (PCon "PFatal" (PVar "f") (PVar "q"))) (EBlock (DoLet false false (PVar "far") (EApp (EApp (EApp (EVar "option") (EVar "q")) (EVar "snd")) (EApp (EApp (EVar "discardedBeyond") (EVar "ctx")) (EVar "q")))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "atSourceEnd") (EVar "ctx")) (EVar "far"))) (EApp (EVar "not") (EApp (EVar "isNestTooDeep") (EVar "f")))))))
(DTypeSig false "isNestTooDeep" (TyFun (TyCon "PFail") (TyCon "Bool")))
(DFunDef false "isNestTooDeep" ((PCon "FailMsg" (PVar "msg"))) (EBinOp "==" (EVar "msg") (EVar "nestTooDeepMsg")))
(DFunDef false "isNestTooDeep" (PWild) (EVar "False"))
(DTypeSig false "atSourceEnd" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "atSourceEnd" ((PVar "ctx") (PVar "q")) (EBlock (DoLet false false (PVar "toks") (EApp (EVar "contextTokens") (EVar "ctx"))) (DoExpr (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "q")) (arm (PCon "TEof") () (EVar "True")) (arm (PCon "TNewline") () (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "q") (ELit (LInt 1)))) (EVar "TEof"))) (arm PWild () (EVar "False"))))))
(DTypeSig false "isPatOnlyTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isPatOnlyTok" ((POr (PCon "TEllipsis") (PCon "TDotDot") (PCon "TDotDotEq"))) (EVar "True"))
(DFunDef false "isPatOnlyTok" (PWild) (EVar "False"))
(DTypeSig false "isFatArrowTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isFatArrowTok" ((PCon "TFatArrow")) (EVar "True"))
(DFunDef false "isFatArrowTok" (PWild) (EVar "False"))
(DTypeSig false "isLArrowTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isLArrowTok" ((PCon "TLArrow")) (EVar "True"))
(DFunDef false "isLArrowTok" (PWild) (EVar "False"))
(DTypeSig false "lamBody" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "lamBody" ((PVar "ps")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TFatArrow"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseRhsExpr")) (ELam ((PVar "body")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "ELam") (EVar "ps")) (EVar "body"))))))))
(DTypeSig false "binLevelOf" (TyFun (TyCon "Token") (TyCon "Int")))
(DFunDef false "binLevelOf" ((PCon "TPipeRight")) (ELit (LInt 1)))
(DFunDef false "binLevelOf" ((PCon "TRCompose")) (ELit (LInt 2)))
(DFunDef false "binLevelOf" ((PCon "TLCompose")) (ELit (LInt 2)))
(DFunDef false "binLevelOf" ((PCon "TOr")) (ELit (LInt 3)))
(DFunDef false "binLevelOf" ((PCon "TAnd")) (ELit (LInt 4)))
(DFunDef false "binLevelOf" ((PCon "TEqEq")) (ELit (LInt 5)))
(DFunDef false "binLevelOf" ((PCon "TNeq")) (ELit (LInt 5)))
(DFunDef false "binLevelOf" ((PCon "TLt")) (ELit (LInt 5)))
(DFunDef false "binLevelOf" ((PCon "TGt")) (ELit (LInt 5)))
(DFunDef false "binLevelOf" ((PCon "TLeq")) (ELit (LInt 5)))
(DFunDef false "binLevelOf" ((PCon "TGeq")) (ELit (LInt 5)))
(DFunDef false "binLevelOf" ((PCon "TCons")) (ELit (LInt 6)))
(DFunDef false "binLevelOf" ((PCon "TPlusPlus")) (ELit (LInt 7)))
(DFunDef false "binLevelOf" ((PCon "TPlus")) (ELit (LInt 8)))
(DFunDef false "binLevelOf" ((PCon "TMinus")) (ELit (LInt 8)))
(DFunDef false "binLevelOf" ((PCon "TMinusTight")) (ELit (LInt 8)))
(DFunDef false "binLevelOf" ((PCon "TStar")) (ELit (LInt 9)))
(DFunDef false "binLevelOf" ((PCon "TSlash")) (ELit (LInt 9)))
(DFunDef false "binLevelOf" ((PCon "TMod")) (ELit (LInt 9)))
(DFunDef false "binLevelOf" (PWild) (ELit (LInt 0)))
(DTypeSig false "binOpName" (TyFun (TyCon "Token") (TyCon "String")))
(DFunDef false "binOpName" ((PCon "TPipeRight")) (ELit (LString "|>")))
(DFunDef false "binOpName" ((PCon "TRCompose")) (ELit (LString ">>")))
(DFunDef false "binOpName" ((PCon "TLCompose")) (ELit (LString "<<")))
(DFunDef false "binOpName" ((PCon "TOr")) (ELit (LString "||")))
(DFunDef false "binOpName" ((PCon "TAnd")) (ELit (LString "&&")))
(DFunDef false "binOpName" ((PCon "TEqEq")) (ELit (LString "==")))
(DFunDef false "binOpName" ((PCon "TNeq")) (ELit (LString "/=")))
(DFunDef false "binOpName" ((PCon "TLt")) (ELit (LString "<")))
(DFunDef false "binOpName" ((PCon "TGt")) (ELit (LString ">")))
(DFunDef false "binOpName" ((PCon "TLeq")) (ELit (LString "<=")))
(DFunDef false "binOpName" ((PCon "TGeq")) (ELit (LString ">=")))
(DFunDef false "binOpName" ((PCon "TCons")) (ELit (LString "::")))
(DFunDef false "binOpName" ((PCon "TPlusPlus")) (ELit (LString "++")))
(DFunDef false "binOpName" ((PCon "TStar")) (ELit (LString "*")))
(DFunDef false "binOpName" ((PCon "TSlash")) (ELit (LString "/")))
(DFunDef false "binOpName" ((PCon "TMod")) (ELit (LString "%")))
(DFunDef false "binOpName" ((PCon "TPlus")) (ELit (LString "+")))
(DFunDef false "binOpName" ((PCon "TMinus")) (ELit (LString "-")))
(DFunDef false "binOpName" ((PCon "TMinusTight")) (ELit (LString "-")))
(DFunDef false "binOpName" (PWild) (EApp (EVar "panic") (ELit (LString "binOpName: not a binary operator"))))
(DTypeSig false "pipeLevel" (TyCon "Int"))
(DFunDef false "pipeLevel" () (ELit (LInt 1)))
(DTypeSig false "consLevel" (TyCon "Int"))
(DFunDef false "consLevel" () (ELit (LInt 6)))
(DTypeSig false "mulLevel" (TyCon "Int"))
(DFunDef false "mulLevel" () (ELit (LInt 9)))
(DTypeSig false "parsePipe" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parsePipe" () (EApp (EVar "ParserE") (EApp (EVar "binLevel") (EVar "pipeLevel"))))
(DTypeSig false "binLevel" (TyFun (TyCon "Int") (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyCon "Expr"))))))
(DFunDef false "binLevel" ((PVar "lvl0") (PVar "ctx") (PVar "pos")) (ELetGroup ((lgb "go" (clause ((PVar "lvl")) (EIf (EBinOp ">" (EVar "lvl") (EVar "mulLevel")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseUnary")) (EVar "pos")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "binLevelRest") (EVar "lvl")) (EVar "ctx")) (EApp (EVar "go") (EBinOp "+" (EVar "lvl") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "lvl0"))))
(DTypeSig false "binLevelRest" (TyFun (TyCon "Int") (TyFun (TyCon "ParseContext") (TyFun (TyApp (TyCon "PR") (TyCon "Expr")) (TyApp (TyCon "PR") (TyCon "Expr"))))))
(DFunDef false "binLevelRest" ((PVar "lvl") (PVar "ctx") (PAs "r" (PCon "POk" (PVar "x") (PVar "pos")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "binTry") (EVar "lvl")) (EVar "ctx")) (EVar "r")) (EVar "x")) (EVar "pos")) (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos"))))
(DFunDef false "binLevelRest" (PWild PWild (PVar "r")) (EVar "r"))
(DTypeSig false "binTry" (TyFun (TyCon "Int") (TyFun (TyCon "ParseContext") (TyFun (TyApp (TyCon "PR") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "PR") (TyCon "Expr")))))))))
(DFunDef false "binTry" ((PVar "lvl") (PVar "ctx") (PVar "r") (PVar "x") (PVar "pos") (PVar "t")) (EIf (EBinOp "==" (EApp (EVar "binLevelOf") (EVar "t")) (EVar "lvl")) (EBlock (DoLet false false (PVar "saved") (EApp (EVar "mark") (EVar "ctx"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "binRhs") (EVar "saved")) (EVar "lvl")) (EVar "ctx")) (EVar "x")) (EVar "pos")) (EVar "t")) (EApp (EApp (EApp (EVar "binLevel") (EApp (EVar "binRhsLevel") (EVar "lvl"))) (EVar "ctx")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))))) (EIf (EVar "otherwise") (EVar "r") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "binRhsLevel" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "binRhsLevel" ((PVar "lvl")) (EIf (EBinOp "==" (EVar "lvl") (EVar "consLevel")) (EVar "lvl") (EIf (EVar "otherwise") (EBinOp "+" (EVar "lvl") (ELit (LInt 1))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "binRhs" (TyFun (TyCon "ParseMark") (TyFun (TyCon "Int") (TyFun (TyCon "ParseContext") (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyFun (TyApp (TyCon "PR") (TyCon "Expr")) (TyApp (TyCon "PR") (TyCon "Expr"))))))))))
(DFunDef false "binRhs" (PWild (PVar "lvl") (PVar "ctx") (PVar "x") (PVar "pos") (PVar "t") (PCon "POk" (PVar "y") (PVar "q"))) (EApp (EApp (EApp (EVar "binNext") (EVar "lvl")) (EVar "ctx")) (EApp (EApp (EVar "POk") (EApp (EApp (EApp (EApp (EVar "EBinOp") (EApp (EVar "binOpName") (EVar "t"))) (EVar "x")) (EVar "y")) (EApp (EApp (EVar "placeOfToken") (EVar "ctx")) (EVar "pos")))) (EVar "q"))))
(DFunDef false "binRhs" ((PVar "saved") PWild (PVar "ctx") PWild (PVar "pos") (PVar "t") (PCon "PErr" PWild (PVar "q"))) (EIf (EBinOp "==" (EVar "q") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EBlock (DoExpr (EApp (EVar "rewind") (EVar "saved"))) (DoExpr (EApp (EApp (EVar "PFatal") (EApp (EVar "FailMsg") (EApp (EApp (EVar "missingOperandMsg") (EVar "t")) (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "q"))))) (EApp (EApp (EVar "committedErrorPos") (EVar "ctx")) (EVar "q"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "binRhs" ((PVar "saved") PWild PWild PWild PWild PWild (PVar "ry")) (EBlock (DoExpr (EApp (EVar "rewind") (EVar "saved"))) (DoExpr (EVar "ry"))))
(DTypeSig false "missingOperandMsg" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyCon "String"))))
(DFunDef false "missingOperandMsg" (PWild (PCon "TRParen")) (ELit (LString "expected an expression after the binary operator; a section that leaves out its right operand puts `_` there, as in `(1 + _)`")))
(DFunDef false "missingOperandMsg" ((PVar "op") (PVar "found")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isLineEndTok") (EVar "found")) (EApp (EVar "isCloseDelim") (EVar "found"))) (EBinOp "==" (EVar "found") (EVar "TComma"))) (ELit (LString "expected an expression after the binary operator")) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "unexpectedTokenMsg") (EVar "found")))) (ELit (LString "; expected an expression after `"))) (EApp (EVar "$core.display") (EApp (EVar "binOpName") (EVar "op")))) (ELit (LString "`"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "binNext" (TyFun (TyCon "Int") (TyFun (TyCon "ParseContext") (TyFun (TyApp (TyCon "PR") (TyCon "Expr")) (TyApp (TyCon "PR") (TyCon "Expr"))))))
(DFunDef false "binNext" ((PVar "lvl") (PVar "ctx") (PVar "r")) (EIf (EBinOp "==" (EVar "lvl") (EVar "consLevel")) (EVar "r") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "binLevelRest") (EVar "lvl")) (EVar "ctx")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "intMinAsWide" (TyFun (TyCon "String") (TyCon "Expr")))
(DFunDef false "intMinAsWide" ((PVar "lx")) (EApp (EApp (EApp (EApp (EVar "EWideLit") (ELit (LInt 1073741824))) (ELit (LInt 0))) (EVar "unminted")) (EVar "lx")))
(DTypeSig false "parseUnary" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseUnary" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "unaryFor") (EVar "t")))))
(DTypeSig false "unaryFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "unaryFor" ((PCon "TMinus")) (EVar "negUnary"))
(DFunDef false "unaryFor" ((PCon "TMinusTight")) (EVar "negUnary"))
(DFunDef false "unaryFor" ((PCon "TBang")) (EApp (EApp (EVar "$core.deferThen") (EVar "operatorPlace")) (ELam ((PVar "op")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseUnary")) (ELam ((PVar "e")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "EUnOp") (ELit (LString "!"))) (EVar "e")) (EVar "op"))))))))))
(DFunDef false "unaryFor" (PWild) (EVar "parseInfix"))
(DTypeSig false "negUnary" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "negUnary" () (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EVar "negUnaryFor") (EVar "t2")))))
(DTypeSig false "negUnaryFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "negUnaryFor" ((PCon "TInt" (PVar "n") (PVar "lx"))) (EIf (EApp (EVar "isIntMinLit") (EVar "n")) (EApp (EVar "located") (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "ENumLit") (EVar "n")) (EVar "unminted")) (EBinOp "++" (ELit (LString "-")) (EVar "lx"))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "negUnaryFor" (PWild) (EApp (EVar "located") (EApp (EApp (EVar "$core.deferThen") (EVar "operatorPlace")) (ELam ((PVar "op")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseUnary")) (ELam ((PVar "e")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "EUnOp") (ELit (LString "-"))) (EVar "e")) (EVar "op")))))))))))
(DTypeSig false "parseInfix" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseInfix" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseApp")) (EVar "pos")))))
(DTypeSig false "parseApp" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseApp" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseAspat")) (ELam ((PVar "head")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EApp (EVar "appArg") (EVar "head")))) (ELam ((PVar "args")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "applyAll") (EVar "head")) (EVar "args")))))))) (EVar "pos")))))
(DTypeSig false "appArg" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "appArg" ((PVar "head")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "appArgR") (EVar "head")) (EVar "ctx")) (EVar "pos")))))
(DTypeSig false "appArgR" (TyFun (TyCon "Expr") (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyCon "Expr"))))))
(DFunDef false "appArgR" ((PVar "head") (PVar "ctx") (PVar "pos")) (EIf (EBinOp "&&" (EApp (EVar "appArgStops") (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos"))) (EBinOp "<" (EApp (EVar "depthOf") (EVar "ctx")) (EVar "maxNestDepth"))) (EApp (EApp (EVar "PErr") (EApp (EVar "FailMsg") (ELit (LString "expected an application argument")))) (EVar "pos")) (EApp (EApp (EApp (EApp (EVar "appArgFor") (EVar "head")) (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos"))) (EVar "ctx")) (EVar "pos"))))
(DTypeSig false "appArgFor" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyCon "Expr")))))))
(DFunDef false "appArgFor" ((PVar "head") (PCon "TMinusTight") (PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "appArgChain") (EVar "head"))) (EVar "pos")))
(DFunDef false "appArgFor" ((PVar "head") (PCon "TBang") (PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "appArgChain") (EVar "head"))) (EVar "pos")))
(DFunDef false "appArgFor" (PWild PWild (PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "orElseFrom") (EVar "parseAspat")) (EVar "ctx")) (EVar "pos")))
(DTypeSig false "appArgChain" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "appArgChain" ((PVar "head")) (EApp (EApp (EVar "parseOrElse") (EApp (EVar "negLitArg") (EVar "head"))) (EApp (EApp (EVar "parseOrElse") (EVar "derefArg")) (EVar "parseAspat"))))
(DTypeSig false "appArgStops" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "appArgStops" ((PCon "TEof")) (EVar "True"))
(DFunDef false "appArgStops" ((PCon "TNewline")) (EVar "True"))
(DFunDef false "appArgStops" ((PCon "TDedent")) (EVar "True"))
(DFunDef false "appArgStops" ((PCon "TRParen")) (EVar "True"))
(DFunDef false "appArgStops" ((PCon "TRBracket")) (EVar "True"))
(DFunDef false "appArgStops" ((PCon "TRBrace")) (EVar "True"))
(DFunDef false "appArgStops" ((PCon "TComma")) (EVar "True"))
(DFunDef false "appArgStops" (PWild) (EVar "False"))
(DTypeSig false "derefArg" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "derefArg" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "derefArgFor") (EVar "t")))))
(DTypeSig false "derefArgFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "derefArgFor" ((PCon "TBang")) (EApp (EApp (EVar "$core.deferThen") (EVar "operatorPlace")) (ELam ((PVar "op")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseAspat")) (ELam ((PVar "e")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "EUnOp") (ELit (LString "!"))) (EVar "e")) (EVar "op"))))))))))
(DFunDef false "derefArgFor" (PWild) (EApp (EVar "failP") (ELit (LString "not a tight deref argument"))))
(DTypeSig false "negLitArg" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "negLitArg" ((PVar "head")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "negLitArgGate") (EVar "head")) (EVar "t")))))
(DTypeSig false "negLitArgGate" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "negLitArgGate" ((PVar "head") (PCon "TMinusTight")) (EIf (EApp (EVar "headIsNumeric") (EVar "head")) (EApp (EVar "failP") (ELit (LString "numeric head: tight minus stays subtraction"))) (EVar "negLitArgTight")))
(DFunDef false "negLitArgGate" (PWild PWild) (EApp (EVar "failP") (ELit (LString "not a tight negative literal argument"))))
(DTypeSig false "negLitArgTight" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "negLitArgTight" () (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EVar "negLitArgFor") (EVar "TMinusTight")) (EVar "t2")))))
(DTypeSig false "negLitArgFor" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "negLitArgFor" ((PCon "TMinusTight") (PCon "TInt" (PVar "n") (PVar "lx"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "ENumLit") (EApp (EVar "negateLiteral") (EVar "n"))) (EVar "unminted")) (EBinOp "++" (ELit (LString "-")) (EVar "lx")))))))))
(DFunDef false "negLitArgFor" ((PCon "TMinusTight") (PCon "TWideInt" (PVar "hi") (PVar "lo") (PVar "lx"))) (EApp (EVar "located") (EApp (EApp (EVar "$core.deferThen") (EVar "operatorPlace")) (ELam ((PVar "op")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "EUnOp") (ELit (LString "-"))) (EApp (EApp (EApp (EApp (EVar "EWideLit") (EVar "hi")) (EVar "lo")) (EVar "unminted")) (EVar "lx"))) (EVar "op")))))))))))
(DFunDef false "negLitArgFor" ((PCon "TMinusTight") (PCon "TFloat" (PVar "f"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "ELit") (EApp (EVar "LFloat") (EApp (EMethodRef "negate") (EVar "f"))))))))))
(DFunDef false "negLitArgFor" (PWild PWild) (EApp (EVar "failP") (ELit (LString "not a tight negative literal argument"))))
(DTypeSig false "headIsNumeric" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "headIsNumeric" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "headIsNumeric") (EVar "e")))
(DFunDef false "headIsNumeric" ((PCon "ENumLit" PWild PWild PWild)) (EVar "True"))
(DFunDef false "headIsNumeric" ((PCon "EWideLit" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "headIsNumeric" ((PCon "ELit" (PCon "LInt" PWild))) (EVar "True"))
(DFunDef false "headIsNumeric" ((PCon "ELit" (PCon "LFloat" PWild))) (EVar "True"))
(DFunDef false "headIsNumeric" (PWild) (EVar "False"))
(DTypeSig false "parseAspat" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseAspat" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EApp (EVar "asAtOrElse") (EVar "parseAspatAt")) (EVar "parsePostfix")) (EVar "ctx")) (EVar "pos")))))
(DTypeSig false "parseAspatAt" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseAspatAt" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "located") (EVar "parseAspatAtRaw"))) (EVar "pos")))))
(DTypeSig false "parseAspatAtRaw" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseAspatAtRaw" () (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TAsAt"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePostfix")) (ELam ((PVar "sub")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "EAsPat") (EVar "x")) (EMethodRef "sub"))))))))))
(DTypeSig false "applyAll" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr"))))
(DFunDef false "applyAll" ((PVar "head") (PVar "args")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "EApp")) (EVar "head")) (EVar "args")))
(DTypeSig false "parsePostfix" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parsePostfix" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseAtom")) (ELam ((PVar "e")) (EApp (EVar "postfixTail") (EVar "e"))))) (EVar "pos")))))
(DTypeSig false "postfixTail" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "postfixTail" ((PVar "e")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "postfixTailR") (EVar "e")) (EVar "ctx")) (EVar "pos")))))
(DTypeSig false "postfixTailR" (TyFun (TyCon "Expr") (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyCon "Expr"))))))
(DFunDef false "postfixTailR" ((PVar "e") (PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos")) (arm (PCon "TLBracketTight") () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "bracketIndexTail") (EVar "e"))) (EVar "pos"))) (arm (PCon "TDot") () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "dotTail") (EVar "e"))) (EVar "pos"))) (arm PWild () (EApp (EApp (EVar "POk") (EVar "e")) (EVar "pos")))))
(DTypeSig false "bracketIndexTail" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "bracketIndexTail" ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBracketTight"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "lo")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "bracketIndexRest") (EVar "e")) (EVar "lo")) (EVar "t")))))))))
(DTypeSig false "bracketIndexRest" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))))
(DFunDef false "bracketIndexRest" (PWild PWild (PCon "TDotDot")) (EApp (EVar "failP") (ELit (LString "bare slice `a[i..j]` is not supported; write `a.[i..j]`"))))
(DFunDef false "bracketIndexRest" (PWild PWild (PCon "TDotDotEq")) (EApp (EVar "failP") (ELit (LString "bare slice `a[i..=j]` is not supported; write `a.[i..=j]`"))))
(DFunDef false "bracketIndexRest" ((PVar "e") (PVar "lo") (PCon "TRBracket")) (EApp (EApp (EVar "finishBracketIndex") (EVar "e")) (EVar "lo")))
(DFunDef false "bracketIndexRest" (PWild PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `]` to close the index"))))
(DTypeSig false "finishBracketIndex" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "finishBracketIndex" ((PVar "e") (PVar "lo")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "postfixTail") (EApp (EApp (EVar "EIndex") (EVar "e")) (EVar "lo"))))))
(DTypeSig false "dotTail" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "dotTail" ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDot"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "dotFor") (EVar "e")) (EVar "t")))))))
(DTypeSig false "dotFor" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "dotFor" ((PVar "e") (PCon "TLBracket")) (EApp (EVar "indexOrSlice") (EVar "e")))
(DFunDef false "dotFor" ((PVar "e") (PCon "TUpper" (PVar "n"))) (EApp (EVar "failP") (EApp (EApp (EVar "capitalAfterDotMsg") (EApp (EVar "plainName") (EVar "e"))) (EVar "n"))))
(DFunDef false "dotFor" ((PVar "e") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "f")) (EApp (EVar "postfixTail") (EApp (EApp (EApp (EVar "EFieldAccess") (EVar "e")) (EVar "f")) (EVar "unminted"))))))
(DTypeSig false "plainName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "plainName" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "plainName") (EVar "e")))
(DFunDef false "plainName" ((PCon "EVar" (PVar "x"))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "plainName" (PWild) (EVar "None"))
(DTypeSig false "capitalAfterDotMsg" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "capitalAfterDotMsg" ((PCon "Some" (PVar "m")) (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is not a field access, because a field name starts with a lower-case letter; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "aliasAdvice") (EVar "m")) (EVar "n")))) (ELit (LString ""))))
(DFunDef false "capitalAfterDotMsg" ((PCon "None") (PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "expected a field name after `.`, which starts with a lower-case letter, and found `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DTypeSig false "indexOrSlice" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "indexOrSlice" ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBracket"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "lo")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "indexOrSliceRest") (EVar "e")) (EVar "lo")) (EVar "t")))))))))
(DTypeSig false "indexOrSliceRest" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))))
(DFunDef false "indexOrSliceRest" ((PVar "e") (PVar "lo") (PCon "TDotDot")) (EApp (EApp (EApp (EVar "sliceHi") (EVar "e")) (EVar "lo")) (EVar "False")))
(DFunDef false "indexOrSliceRest" ((PVar "e") (PVar "lo") (PCon "TDotDotEq")) (EApp (EApp (EApp (EVar "sliceHi") (EVar "e")) (EVar "lo")) (EVar "True")))
(DFunDef false "indexOrSliceRest" ((PVar "e") (PVar "lo") (PCon "TRBracket")) (EApp (EApp (EVar "finishBracketIndex") (EVar "e")) (EVar "lo")))
(DFunDef false "indexOrSliceRest" (PWild PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `..`, `..=` or `]` in the index"))))
(DTypeSig false "sliceHi" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Expr"))))))
(DFunDef false "sliceHi" ((PVar "e") (PVar "lo") (PVar "incl")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "rangeHi")) (ELam ((PVar "hi")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBracket"))) (ELam (PWild) (EApp (EVar "postfixTail") (EApp (EApp (EApp (EApp (EVar "ESlice") (EVar "e")) (EVar "lo")) (EVar "hi")) (EVar "incl"))))))))))
(DTypeSig false "parseAtom" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseAtom" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EApp (EVar "withDepth") (EVar "maxNestDepth")) (EApp (EVar "FailMsg") (EVar "nestTooDeepMsg"))) (EApp (EVar "ParserE") (EVar "atomRawLocated")))) (EVar "pos")))))
(DTypeSig false "atomRawLocated" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyCon "Expr")))))
(DFunDef false "atomRawLocated" ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseAtomRaw")) (EVar "pos")) (arm (PCon "POk" (PVar "e") (PVar "q")) () (EApp (EApp (EVar "POk") (EApp (EApp (EVar "ELoc") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "pos")) (EVar "q"))) (EVar "e"))) (EVar "q"))) (arm (PCon "PErr" (PVar "f") (PVar "q")) () (EApp (EApp (EVar "PErr") (EVar "f")) (EVar "q"))) (arm (PCon "PFatal" (PVar "f") (PVar "q")) () (EApp (EApp (EVar "PFatal") (EVar "f")) (EVar "q")))))
(DTypeSig false "parseAtomRaw" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseAtomRaw" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TInt" (PVar "n") (PVar "lx")) ((GBool (EApp (EVar "isIntMinLit") (EVar "n")))) (EApp (EVar "emit") (EApp (EVar "intMinAsWide") (EVar "lx")))) (arm (PCon "TInt" (PVar "n") (PVar "lx")) () (EApp (EVar "emit") (EApp (EApp (EApp (EVar "ENumLit") (EVar "n")) (EVar "unminted")) (EVar "lx")))) (arm (PCon "TWideInt" (PVar "hi") (PVar "lo") (PVar "lx")) () (EApp (EVar "emit") (EApp (EApp (EApp (EApp (EVar "EWideLit") (EVar "hi")) (EVar "lo")) (EVar "unminted")) (EVar "lx")))) (arm (PCon "TFloat" (PVar "f")) () (EApp (EVar "emit") (EApp (EVar "ELit") (EApp (EVar "LFloat") (EVar "f"))))) (arm (PCon "TString" (PVar "s")) () (EApp (EVar "emit") (EApp (EVar "ELit") (EApp (EVar "LString") (EVar "s"))))) (arm (PCon "TChar" (PVar "s")) () (EApp (EVar "emit") (EApp (EVar "ELit") (EApp (EVar "LChar") (EVar "s"))))) (arm (PCon "TByte" (PVar "n")) () (EApp (EVar "emit") (EApp (EVar "ELit") (EApp (EVar "LByte") (EVar "n"))))) (arm (PCon "TIdent" (PVar "x")) () (EApp (EVar "emit") (EApp (EVar "EVar") (EVar "x")))) (arm (PCon "TUpper" (PVar "x")) () (EApp (EVar "parseUpperAtom") (EVar "x"))) (arm (PCon "TUnderscore") () (EApp (EVar "emit") (EApp (EVar "EVar") (ELit (LString "_"))))) (arm (PCon "TLParen") () (EVar "parseParen")) (arm (PCon "TLBracket") () (EVar "parseListE")) (arm (PCon "TLArray") () (EVar "parseArray")) (arm (PCon "TLBrace") () (EVar "parseRecordUpdate")) (arm (PCon "TIf") () (EVar "parseIf")) (arm (PCon "TLet") () (EVar "parseLet")) (arm (PCon "TMatch") () (EVar "parseMatch")) (arm (PCon "TDo") () (EVar "parseDo")) (arm (PCon "TDefer") () (EVar "parseDefer")) (arm (PCon "TInterpOpen" PWild) () (EVar "parseInterp")) (arm PWild () (EApp (EVar "failP") (ELit (LString "expected an expression"))))))))
(DTypeSig false "parseUpperAtom" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "parseUpperAtom" ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperQualTail") (EVar "x"))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "upperTail") (EVar "n")) (EVar "t")))))))))
(DTypeSig false "upperTail" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "upperTail" ((PVar "x") (PCon "TLBrace")) (EApp (EVar "upperBrace") (EVar "x")))
(DFunDef false "upperTail" ((PVar "x") PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "EVar") (EVar "x"))))
(DTypeSig false "upperBrace" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "upperBrace" ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBrace"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "braceFor") (EVar "x")) (EVar "t")) (EVar "u")))))))))
(DTypeSig false "braceFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))))
(DFunDef false "braceFor" ((PVar "x") (PCon "TRBrace") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "ESetLit") (EVar "x")) (EListLit))))))
(DFunDef false "braceFor" ((PVar "x") (PCon "TIndent") PWild) (EApp (EApp (EVar "braceItems") (EVar "x")) (EVar "parseBraceItem")))
(DFunDef false "braceFor" ((PVar "x") (PCon "TIdent" PWild) (PCon "TEqual")) (EApp (EApp (EVar "braceItems") (EVar "x")) (EVar "parseBraceItem")))
(DFunDef false "braceFor" ((PVar "x") PWild PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePipe")) (ELam ((PVar "head")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EIf (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "TPipe")) (EBinOp "==" (EVar "t") (EVar "TColon"))) (EApp (EApp (EVar "variantUpdateTail") (EVar "x")) (EApp (EApp (EVar "updateBaseFrom") (EVar "start")) (EApp (EVar "annotOpt") (EVar "head")))) (EApp (EApp (EVar "braceItems") (EVar "x")) (EApp (EApp (EMethodRef "deferMap") (ELam ((PVar "item")) (ETuple (EVar "start") (EVar "item")))) (EApp (EApp (EVar "kvKVorElemFor") (EVar "head")) (EVar "t"))))))))))))
(DTypeSig false "variantUpdateTail" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Parser") (TyCon "Expr")) (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "variantUpdateTail" ((PVar "x") (PVar "base")) (EApp (EApp (EVar "$core.deferThen") (EVar "base")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TPipe"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "recordFieldExpr")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "fields")) (EApp (EApp (EVar "$core.deferThen") (EVar "optTrailingComma")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBrace"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "updateAssigns") (EVar "e")) (EVar "fields"))) (ELam ((PVar "assigns")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "EVariantUpdate") (EVar "x")) (EVar "OriginUnresolved")) (EVar "e")) (EVar "assigns"))))))))))))))))
(DData Private "KvItem" () ((variant "KvField" (ConPos (TyCon "String") (TyCon "Expr"))) (variant "KvKV" (ConPos (TyCon "Expr") (TyCon "Expr"))) (variant "KvElem" (ConPos (TyCon "Expr")))) ())
(DTypeSig false "braceItems" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Parser") (TyTuple (TyCon "Int") (TyCon "KvItem"))) (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "braceItems" ((PVar "x") (PVar "firstItem")) (EApp (EApp (EVar "$core.deferThen") (EVar "firstItem")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EApp (EApp (EVar "sepThen") (EApp (EVar "expectTok") (EVar "TComma"))) (EVar "parseBraceItem")))) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.deferThen") (EVar "optTrailingComma")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBrace"))) (ELam (PWild) (EApp (EApp (EVar "classifyBrace") (EVar "x")) (EBinOp "::" (EVar "first") (EVar "rest"))))))))))))
(DTypeSig false "parseBraceItem" (TyApp (TyCon "Parser") (TyTuple (TyCon "Int") (TyCon "KvItem"))))
(DFunDef false "parseBraceItem" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseKvOrE")) (ELam ((PVar "item")) (EApp (EMethodRef "deferPure") (ETuple (EVar "p") (EVar "item"))))))))
(DTypeSig false "parseKvOrE" (TyApp (TyCon "Parser") (TyCon "KvItem")))
(DFunDef false "parseKvOrE" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "parseKvField")) (EApp (EApp (EVar "parseOrElse") (EVar "parseKvBlockElem")) (EVar "parseKvKVorElem")))) (EVar "pos")))))
(DTypeSig false "parseKvBlockElem" (TyApp (TyCon "Parser") (TyCon "KvItem")))
(DFunDef false "parseKvBlockElem" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBracketBlock")) (ELam ((PVar "e")) (EApp (EMethodRef "deferPure") (EApp (EVar "KvElem") (EVar "e")))))) (EVar "pos")))))
(DTypeSig false "parseKvField" (TyApp (TyCon "Parser") (TyCon "KvItem")))
(DFunDef false "parseKvField" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "committedExpr") (ELit (LString "expected a record field value after `=`"))) (EVar "parseBracketElem"))) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 4))) (EVar "p"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "KvField") (EVar "name")) (EVar "e"))))))))))))))
(DTypeSig false "parseKvKVorElem" (TyApp (TyCon "Parser") (TyCon "KvItem")))
(DFunDef false "parseKvKVorElem" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePipe")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "kvKVorElemFor") (EVar "e")) (EVar "t"))))))) (EVar "pos")))))
(DTypeSig false "kvKVorElemFor" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "KvItem")))))
(DFunDef false "kvKVorElemFor" ((PVar "e") (PCon "TFatArrow")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "v")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "KvKV") (EVar "e")) (EVar "v"))))))))
(DFunDef false "kvKVorElemFor" ((PVar "e") PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "KvElem") (EVar "e"))))
(DData Private "BraceKind" () ((variant "BraceRecord" (ConPos)) (variant "BraceMap" (ConPos)) (variant "BraceSet" (ConPos))) ())
(DTypeSig false "classifyBrace" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "KvItem"))) (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "classifyBrace" ((PVar "name") (PVar "items")) (EMatch (EApp (EVar "braceKind") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "items"))) (arm (PCon "BraceRecord") () (EApp (EApp (EApp (EApp (EApp (EVar "braceOf") (EVar "name")) (EVar "BraceRecord")) (EApp (EApp (EVar "ERecordCreate") (EVar "name")) (EVar "OriginUnresolved"))) (EVar "itemField")) (EVar "items"))) (arm (PCon "BraceMap") () (EApp (EApp (EApp (EApp (EApp (EVar "braceOf") (EVar "name")) (EVar "BraceMap")) (EApp (EVar "EMapLit") (EVar "name"))) (EVar "itemEntry")) (EVar "items"))) (arm (PCon "BraceSet") () (EApp (EApp (EApp (EApp (EApp (EVar "braceOf") (EVar "name")) (EVar "BraceSet")) (EApp (EVar "ESetLit") (EVar "name"))) (EVar "itemElem")) (EVar "items")))))
(DTypeSig false "braceKind" (TyFun (TyApp (TyCon "List") (TyCon "KvItem")) (TyCon "BraceKind")))
(DFunDef false "braceKind" ((PList)) (EVar "BraceSet"))
(DFunDef false "braceKind" ((PCons (PCon "KvField" PWild PWild) PWild)) (EVar "BraceRecord"))
(DFunDef false "braceKind" ((PCons (PCon "KvKV" PWild PWild) PWild)) (EVar "BraceMap"))
(DFunDef false "braceKind" ((PCons (PCon "KvElem" (PVar "e")) (PVar "rest"))) (EIf (EApp (EVar "isSome") (EApp (EVar "punName") (EVar "e"))) (EApp (EVar "braceKind") (EVar "rest")) (EVar "BraceSet")))
(DTypeSig false "braceOf" (TyFun (TyCon "String") (TyFun (TyCon "BraceKind") (TyFun (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Expr")) (TyFun (TyFun (TyCon "KvItem") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "KvItem"))) (TyApp (TyCon "Parser") (TyCon "Expr"))))))))
(DFunDef false "braceOf" ((PVar "name") (PVar "kind") (PVar "build") (PVar "fit") (PVar "items")) (EMatch (EApp (EApp (EMethodRef "traverse") (ELam ((PTuple (PVar "p") (PVar "item"))) (EApp (EApp (EVar "okOr") (ETuple (EVar "p") (EVar "item"))) (EApp (EVar "fit") (EVar "item"))))) (EVar "items")) (arm (PCon "Ok" (PVar "fitted")) () (EApp (EMethodRef "deferPure") (EApp (EVar "build") (EVar "fitted")))) (arm (PCon "Err" (PTuple (PVar "p") (PVar "item"))) () (EApp (EApp (EVar "fatalAtP") (EApp (EApp (EApp (EVar "misplacedItemMsg") (EVar "name")) (EVar "kind")) (EVar "item"))) (EVar "p")))))
(DTypeSig false "itemField" (TyFun (TyCon "KvItem") (TyApp (TyCon "Option") (TyCon "FieldAssign"))))
(DFunDef false "itemField" ((PCon "KvField" (PVar "n") (PVar "e"))) (EApp (EVar "Some") (EApp (EApp (EVar "FieldAssign") (EVar "n")) (EVar "e"))))
(DFunDef false "itemField" ((PCon "KvElem" (PVar "e"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EVar "FieldAssign") (EVar "n")) (EVar "e")))) (EApp (EVar "punName") (EVar "e"))))
(DFunDef false "itemField" ((PCon "KvKV" PWild PWild)) (EVar "None"))
(DTypeSig false "itemEntry" (TyFun (TyCon "KvItem") (TyApp (TyCon "Option") (TyTuple (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "itemEntry" ((PCon "KvKV" (PVar "k") (PVar "v"))) (EApp (EVar "Some") (ETuple (EVar "k") (EVar "v"))))
(DFunDef false "itemEntry" ((POr (PCon "KvField" PWild PWild) (PCon "KvElem" PWild))) (EVar "None"))
(DTypeSig false "itemElem" (TyFun (TyCon "KvItem") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "itemElem" ((PCon "KvElem" (PVar "e"))) (EApp (EVar "Some") (EVar "e")))
(DFunDef false "itemElem" ((POr (PCon "KvField" PWild PWild) (PCon "KvKV" PWild PWild))) (EVar "None"))
(DTypeSig false "punName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "punName" ((PVar "e")) (EMatch (EApp (EVar "stripLoc") (EVar "e")) (arm (PCon "EVar" (PVar "n")) ((GBool (EBinOp "&&" (EBinOp "/=" (EVar "n") (ELit (LString "_"))) (EApp (EVar "not") (EApp (EVar "isCtorName") (EVar "n")))))) (EApp (EVar "Some") (EVar "n"))) (arm PWild () (EVar "None"))))
(DTypeSig false "misplacedItemMsg" (TyFun (TyCon "String") (TyFun (TyCon "BraceKind") (TyFun (TyCon "KvItem") (TyCon "String")))))
(DFunDef false "misplacedItemMsg" ((PVar "name") (PVar "kind") (PVar "item")) (EBlock (DoLet false false (PTuple (PVar "what") (PVar "expected")) (EMatch (EVar "kind") (arm (PCon "BraceRecord") () (ETuple (ELit (LString "record")) (ELit (LString "`field = value`")))) (arm (PCon "BraceMap") () (ETuple (ELit (LString "map")) (ELit (LString "`key => value`")))) (arm (PCon "BraceSet") () (ETuple (ELit (LString "set")) (ELit (LString "a single element")))))) (DoLet false false (PVar "found") (EMatch (EVar "item") (arm (PCon "KvField" (PVar "n") PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "the field `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = ...`")))) (arm (PCon "KvKV" PWild PWild) () (ELit (LString "a `key => value` entry"))) (arm (PCon "KvElem" PWild) () (ELit (LString "a single element"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " { ... }` is a "))) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " literal here and cannot hold "))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString "; write "))) (EApp (EVar "$core.display") (EVar "expected"))) (ELit (LString ""))))))
(DTypeSig false "updateBase" (TyFun (TyApp (TyCon "Parser") (TyCon "Expr")) (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "updateBase" ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "start")) (EApp (EApp (EVar "updateBaseFrom") (EVar "start")) (EVar "p")))))
(DTypeSig false "updateBaseFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Parser") (TyCon "Expr")) (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "updateBaseFrom" ((PVar "start") (PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "p")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "end")) (EApp (EMethodRef "deferPure") (EMatch (EVar "e") (arm (PCon "ELoc" PWild PWild) () (EVar "e")) (arm PWild () (EApp (EApp (EVar "ELoc") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "start")) (EVar "end"))) (EVar "e"))))))))))))
(DTypeSig false "parseRecordUpdate" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseRecordUpdate" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBrace"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "updateBase") (EVar "parseExpr"))) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "recordUpdateBar") (EVar "t"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "recordFieldExpr")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "fields")) (EApp (EApp (EVar "$core.deferThen") (EVar "optTrailingComma")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBrace"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "updateAssigns") (EVar "e")) (EVar "fields"))) (ELam ((PVar "assigns")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "ERecordUpdate") (EVar "e")) (EVar "assigns")) (EVar "unminted"))))))))))))))))))))
(DTypeSig false "recordUpdateBar" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "recordUpdateBar" ((PCon "TEqual")) (EApp (EVar "failP") (ELit (LString "a record is built with its constructor, as in `Name { field = value }`; `{ r | field = value }` updates the record `r`"))))
(DFunDef false "recordUpdateBar" ((POr (PCon "TComma") (PCon "TRBrace"))) (EApp (EVar "failP") (EVar "recordNeedsCtorMsg")))
(DFunDef false "recordUpdateBar" (PWild) (EApp (EVar "expectTok") (EVar "TPipe")))
(DData Private "PathAssign" () ((variant "PathAssign" (ConNamed (field "start" (TyCon "Int")) (field "written" (TyCon "String")) (field "field" (TyCon "String")) (field "inner" (TyApp (TyCon "List") (TyCon "String"))) (field "value" (TyCon "Expr"))))) ())
(DTypeSig false "recordFieldExpr" (TyApp (TyCon "Parser") (TyCon "PathAssign")))
(DFunDef false "recordFieldExpr" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "field")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "innerFieldName"))) (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "spanLoc") (EVar "start")) (EVar "stop"))) (ELam ((PVar "loc")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "recordFieldValue") (EVar "loc")) (EVar "field")) (EVar "inner")) (EVar "t"))) (ELam ((PVar "value")) (EApp (EMethodRef "deferPure") (ERecordCreate "PathAssign" ((fa "start" (EVar "start")) (fa "written" (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EBinOp "::" (EVar "field") (EVar "inner")))) (fa "field" (EVar "field")) (fa "inner" (EVar "inner")) (fa "value" (EVar "value"))))))))))))))))))))
(DTypeSig false "innerFieldName" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "innerFieldName" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDot"))) (ELam (PWild) (EVar "identNameP"))))
(DTypeSig false "recordFieldValue" (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))))
(DFunDef false "recordFieldValue" (PWild PWild PWild (PCon "TEqual")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "committedExpr") (ELit (LString "expected a record field value after `=`"))) (EVar "parseBracketElem")))))
(DFunDef false "recordFieldValue" ((PVar "loc") (PVar "field") (PList) PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "ELoc") (EVar "loc")) (EApp (EVar "EVar") (EVar "field")))))
(DFunDef false "recordFieldValue" (PWild PWild PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `=` after the field name in a record update"))))
(DTypeSig false "updateAssigns" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "PathAssign")) (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "FieldAssign"))))))
(DFunDef false "updateAssigns" ((PVar "base") (PVar "items")) (EMatch (EApp (EApp (EVar "expandPaths") (EVar "base")) (EVar "items")) (arm (PCon "Ok" (PVar "assigns")) () (EApp (EMethodRef "deferPure") (EVar "assigns"))) (arm (PCon "Err" (PVar "repeated")) () (EApp (EApp (EVar "fatalAtP") (EApp (EVar "repeatedFieldMsg") (EFieldAccess (EVar "repeated") "written"))) (EFieldAccess (EVar "repeated") "start")))))
(DTypeSig false "repeatedFieldMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "repeatedFieldMsg" ((PVar "written")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` assigns to a field this update already assigns; give each field one value, and write the paths through one field next to each other, as in `{ r | a.b = 1, a.c = 2 }`"))))
(DTypeSig false "expandPaths" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "PathAssign")) (TyApp (TyApp (TyCon "Result") (TyCon "PathAssign")) (TyApp (TyCon "List") (TyCon "FieldAssign"))))))
(DFunDef false "expandPaths" ((PVar "base") (PVar "items0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PVar "seen") (PCons (PVar "item") (PVar "rest"))) (EBlock (DoLet false false (PVar "field") (EFieldAccess (EVar "item") "field")) (DoLet false false (PVar "seen2") (EApp (EApp (EApp (EVar "omInsert") (EVar "field")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "field")) (EVar "seen")) (EApp (EVar "Err") (EVar "item")) (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "item") "inner")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EApp (EVar "FieldAssign") (EVar "field")) (EFieldAccess (EVar "item") "value")) (EVar "$sec$s")))) (EApp (EApp (EVar "go") (EVar "seen2")) (EVar "rest"))) (ELet false (PVar "access") (EApp (EApp (EApp (EVar "EFieldAccess") (EVar "base")) (EVar "field")) (EVar "unminted")) (ELet false (PTuple (PVar "through") (PVar "others")) (EApp (EApp (EVar "pathsThrough") (EVar "field")) (EBinOp "::" (EVar "item") (EVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expandPaths") (EVar "access")) (EVar "through"))) (ELam ((PVar "nested")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "go") (EVar "seen2")) (EVar "others"))) (ELam ((PVar "assigns")) (EApp (EVar "Ok") (EBinOp "::" (EApp (EApp (EVar "FieldAssign") (EVar "field")) (EApp (EApp (EApp (EVar "ERecordUpdate") (EVar "access")) (EVar "nested")) (EVar "unminted"))) (EVar "assigns")))))))))))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "items0"))))
(DTypeSig false "pathsThrough" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PathAssign")) (TyTuple (TyApp (TyCon "List") (TyCon "PathAssign")) (TyApp (TyCon "List") (TyCon "PathAssign"))))))
(DFunDef false "pathsThrough" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "pathsThrough" ((PVar "field") (PAs "items" (PCons (PVar "item") (PVar "rest")))) (EMatch (EFieldAccess (EVar "item") "inner") (arm (PCons (PVar "next") (PVar "inner")) ((GBool (EBinOp "==" (EFieldAccess (EVar "item") "field") (EVar "field")))) (EBlock (DoLet false false (PTuple (PVar "through") (PVar "others")) (EApp (EApp (EVar "pathsThrough") (EVar "field")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (ERecordUpdate (EVar "item") ((fa "field" (EVar "next")) (fa "inner" (EVar "inner")))) (EVar "through")) (EVar "others"))))) (arm PWild () (ETuple (EListLit) (EVar "items")))))
(DTypeSig false "parseInterp" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseInterp" () (EApp (EApp (EVar "$core.deferThen") (EVar "interpOpenStr")) (ELam ((PVar "s0")) (EApp (EApp (EVar "$core.deferThen") (EVar "interpRest")) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EApp (EVar "EStringInterp") (EBinOp "::" (EApp (EVar "InterpStr") (EVar "s0")) (EVar "rest")))))))))
(DTypeSig false "interpOpenStr" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "interpOpenStr" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "interpOpenFor") (EVar "t")))))
(DTypeSig false "interpOpenFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "interpOpenFor" ((PCon "TInterpOpen" (PVar "s"))) (EApp (EVar "emit") (EVar "s")))
(DFunDef false "interpOpenFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected interpolation open"))))
(DTypeSig false "interpRest" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "InterpPart"))))
(DFunDef false "interpRest" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "interpRestFor") (EVar "e")) (EVar "t"))))))) (EVar "pos")))))
(DTypeSig false "interpRestFor" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "InterpPart"))))))
(DFunDef false "interpRestFor" ((PVar "e") (PCon "TInterpMid" (PVar "s"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "interpRest")) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EApp (EVar "InterpExpr") (EVar "e")) (EBinOp "::" (EApp (EVar "InterpStr") (EVar "s")) (EVar "rest")))))))))
(DFunDef false "interpRestFor" ((PVar "e") (PCon "TInterpEnd" (PVar "s"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EListLit (EApp (EVar "InterpExpr") (EVar "e")) (EApp (EVar "InterpStr") (EVar "s")))))))
(DFunDef false "interpRestFor" (PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `}` after the expression of this interpolation"))))
(DTypeSig false "parseBracketBlock" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseBracketBlock" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TIndent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseStmts")) (ELam ((PVar "stmts")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "unrecordSoleStmt") (EVar "stmts"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "blockOrExpr") (EVar "stmts"))))))))))))
(DTypeSig false "unrecordSoleStmt" (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "unrecordSoleStmt" ((PList (PCon "DoExpr" PWild))) (EVar "forgetLatestUnitStart"))
(DFunDef false "unrecordSoleStmt" (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DTypeSig false "parseBracketElem" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseBracketElem" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "parseBracketBlock")) (EVar "parseExpr"))) (EVar "pos")))))
(DTypeSig false "parseParen" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseParen" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "committedExpr") (ELit (LString "expected a complete parenthesized expression"))) (EApp (EVar "parenFor") (EVar "t"))))))))
(DTypeSig false "committedExpr" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Parser") (TyCon "Expr")) (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "committedExpr" ((PVar "msg") (PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "p")) (EVar "pos")) (arm (PCon "PErr" (PVar "f") (PVar "q")) () (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EVar "committedErrorPos") (EVar "ctx")) (EVar "q"))) (DoLet false false (PVar "reason") (EMatch (EVar "f") (arm (PCon "FailExpect" (PCon "TNewline") (PCon "TRParen")) () (EIf (EBinOp ">" (EVar "loc") (EVar "q")) (EApp (EVar "FailMsg") (ELit (LString "unexpected end of input; expected `)`"))) (EVar "f"))) (arm PWild () (EIf (EBinOp ">" (EVar "q") (EVar "pos")) (EVar "f") (EApp (EVar "FailMsg") (EVar "msg")))))) (DoExpr (EApp (EApp (EVar "PFatal") (EVar "reason")) (EVar "loc"))))) (arm (PVar "r") () (EVar "r"))))))
(DTypeSig false "committedErrorPos" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "committedErrorPos" ((PVar "ctx") (PVar "q")) (EBlock (DoLet false false (PVar "toks") (EApp (EVar "contextTokens") (EVar "ctx"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EVar "q") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EVar "toks"))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "q")) (EVar "TNewline"))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "q") (ELit (LInt 1)))) (EVar "TEof"))) (EBinOp "+" (EVar "q") (ELit (LInt 1))) (EVar "q")))))
(DTypeSig false "parenFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "parenFor" ((PCon "TRParen")) (EApp (EVar "emit") (EApp (EVar "ELit") (EVar "LUnit"))))
(DFunDef false "parenFor" ((PCon "TMinus")) (EApp (EApp (EVar "parseOrElse") (EVar "bareMinusSection")) (EVar "parseParenExpr")))
(DFunDef false "parenFor" ((PCon "TMinusTight")) (EApp (EApp (EVar "parseOrElse") (EVar "bareMinusSection")) (EVar "parseParenExpr")))
(DFunDef false "parenFor" ((PCon "TDot")) (EApp (EVar "fatalP") (EApp (EVar "GenericParse") (ELit (LString "a field has no section of its own; write a lambda, such as `r => r.name`")))))
(DFunDef false "parenFor" ((PVar "t")) (EApp (EVar "parenSectionOr") (EVar "t")))
(DTypeSig false "parenSectionOr" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "parenSectionOr" ((PVar "t")) (EMatch (EApp (EVar "sectionOpStr") (EVar "t")) (arm (PCon "Some" (PVar "op")) () (EApp (EVar "parseSectionOp") (EVar "op"))) (arm (PCon "None") () (EVar "parseParenExpr"))))
(DTypeSig false "bareMinusSection" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "bareMinusSection" () (EApp (EApp (EVar "$core.deferThen") (EVar "operatorPlace")) (ELam ((PVar "op")) (EApp (EApp (EVar "$core.deferThen") (EVar "expectMinus")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "ESection") (EApp (EApp (EVar "SecBare") (ELit (LString "-"))) (EApp (EVar "operatorToken") (EVar "op"))))))))))))
(DTypeSig false "expectMinus" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "expectMinus" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "expectMinusGo") (EVar "t")))))
(DTypeSig false "expectMinusGo" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "expectMinusGo" ((PCon "TMinus")) (EApp (EVar "emit") (ELit LUnit)))
(DFunDef false "expectMinusGo" ((PCon "TMinusTight")) (EApp (EVar "emit") (ELit LUnit)))
(DFunDef false "expectMinusGo" (PWild) (EApp (EVar "failP") (ELit (LString "expected `-`"))))
(DTypeSig false "parseSectionOp" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "parseSectionOp" ((PVar "op")) (EApp (EApp (EVar "$core.deferThen") (EVar "operatorPlace")) (ELam ((PVar "place")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "sectionTail") (EVar "op")) (EApp (EVar "operatorToken") (EVar "place"))) (EVar "t")))))))))
(DTypeSig false "operatorToken" (TyFun (TyCon "OpPlace") (TyCon "Loc")))
(DFunDef false "operatorToken" ((PCon "OpPlace" (PVar "at") PWild)) (EVar "at"))
(DTypeSig false "sectionTail" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))))
(DFunDef false "sectionTail" ((PVar "op") (PVar "at") (PCon "TRParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "ESection") (EApp (EApp (EVar "SecBare") (EVar "op")) (EVar "at")))))))
(DFunDef false "sectionTail" ((PVar "op") (PVar "at") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "ESection") (EApp (EApp (EApp (EVar "SecRight") (EVar "op")) (EVar "e")) (EVar "at")))))))))
(DTypeSig false "parseParenExpr" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseParenExpr" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "parseOrAltsExpr")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "es")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "optTrailingCommaTuple") (EVar "es"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "parenResult") (EVar "es")))))))))) (EVar "pos")))))
(DTypeSig false "parseOrAltsExpr" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseOrAltsExpr" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBracketElem")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "orAltExpr"))) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "orExprOf") (EVar "e")) (EVar "rest")))))))) (EVar "pos")))))
(DTypeSig false "orAltExpr" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "orAltExpr" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TPipe"))) (ELam (PWild) (EVar "parseBracketElem"))))
(DTypeSig false "orExprOf" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr"))))
(DFunDef false "orExprOf" ((PVar "e") (PList)) (EVar "e"))
(DFunDef false "orExprOf" ((PVar "e") (PVar "rest")) (EApp (EVar "EOrPat") (EBinOp "::" (EVar "e") (EVar "rest"))))
(DTypeSig false "parenResult" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr")))
(DFunDef false "parenResult" ((PList (PVar "e"))) (EApp (EVar "leftSectionOrExpr") (EVar "e")))
(DFunDef false "parenResult" ((PVar "es")) (EApp (EVar "ETuple") (EVar "es")))
(DTypeSig false "leftSectionOrExpr" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "leftSectionOrExpr" ((PVar "e")) (EApp (EApp (EVar "leftSectionGo") (EVar "e")) (EApp (EVar "stripLoc1") (EVar "e"))))
(DTypeSig false "leftSectionGo" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "leftSectionGo" ((PVar "orig") (PCon "EBinOp" (PVar "op") (PVar "lhs") (PVar "rhs") (PVar "place"))) (EApp (EApp (EApp (EApp (EApp (EVar "leftSectionRhs") (EVar "orig")) (EVar "op")) (EVar "lhs")) (EApp (EVar "operatorToken") (EVar "place"))) (EApp (EVar "stripLoc1") (EVar "rhs"))))
(DFunDef false "leftSectionGo" ((PVar "orig") PWild) (EVar "orig"))
(DTypeSig false "leftSectionRhs" (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyCon "Expr")))))))
(DFunDef false "leftSectionRhs" (PWild (PVar "op") (PVar "lhs") (PVar "at") (PCon "EVar" (PLit (LString "_")))) (EApp (EVar "ESection") (EApp (EApp (EApp (EVar "SecLeft") (EVar "lhs")) (EVar "op")) (EVar "at"))))
(DFunDef false "leftSectionRhs" ((PVar "orig") PWild PWild PWild PWild) (EVar "orig"))
(DTypeSig false "sectionOpStr" (TyFun (TyCon "Token") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "sectionOpStr" ((PCon "TPlus")) (EApp (EVar "Some") (ELit (LString "+"))))
(DFunDef false "sectionOpStr" ((PCon "TStar")) (EApp (EVar "Some") (ELit (LString "*"))))
(DFunDef false "sectionOpStr" ((PCon "TSlash")) (EApp (EVar "Some") (ELit (LString "/"))))
(DFunDef false "sectionOpStr" ((PCon "TMod")) (EApp (EVar "Some") (ELit (LString "%"))))
(DFunDef false "sectionOpStr" ((PCon "TEqEq")) (EApp (EVar "Some") (ELit (LString "=="))))
(DFunDef false "sectionOpStr" ((PCon "TNeq")) (EApp (EVar "Some") (ELit (LString "/="))))
(DFunDef false "sectionOpStr" ((PCon "TLt")) (EApp (EVar "Some") (ELit (LString "<"))))
(DFunDef false "sectionOpStr" ((PCon "TGt")) (EApp (EVar "Some") (ELit (LString ">"))))
(DFunDef false "sectionOpStr" ((PCon "TLeq")) (EApp (EVar "Some") (ELit (LString "<="))))
(DFunDef false "sectionOpStr" ((PCon "TGeq")) (EApp (EVar "Some") (ELit (LString ">="))))
(DFunDef false "sectionOpStr" ((PCon "TAnd")) (EApp (EVar "Some") (ELit (LString "&&"))))
(DFunDef false "sectionOpStr" ((PCon "TOr")) (EApp (EVar "Some") (ELit (LString "||"))))
(DFunDef false "sectionOpStr" ((PCon "TCons")) (EApp (EVar "Some") (ELit (LString "::"))))
(DFunDef false "sectionOpStr" ((PCon "TPlusPlus")) (EApp (EVar "Some") (ELit (LString "++"))))
(DFunDef false "sectionOpStr" ((PCon "TPipeRight")) (EApp (EVar "Some") (ELit (LString "|>"))))
(DFunDef false "sectionOpStr" ((PCon "TRCompose")) (EApp (EVar "Some") (ELit (LString ">>"))))
(DFunDef false "sectionOpStr" ((PCon "TLCompose")) (EApp (EVar "Some") (ELit (LString "<<"))))
(DFunDef false "sectionOpStr" (PWild) (EVar "None"))
(DTypeSig false "parseListE" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseListE" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBracket"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "listFor") (EVar "t")))))))
(DTypeSig false "listFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "listFor" ((PCon "TRBracket")) (EApp (EVar "emit") (EApp (EVar "EListLit") (EListLit))))
(DFunDef false "listFor" (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBracketElem")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "listRest") (EVar "first")) (EVar "t")))))))
(DTypeSig false "listRest" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "listRest" ((PVar "first") (PCon "TDotDot")) (EApp (EApp (EVar "rangeAfter") (EVar "first")) (EVar "False")))
(DFunDef false "listRest" ((PVar "first") (PCon "TDotDotEq")) (EApp (EApp (EVar "rangeAfter") (EVar "first")) (EVar "True")))
(DFunDef false "listRest" ((PVar "first") (PCon "TComma")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "listAfterComma") (EVar "first")) (EVar "t")))))))
(DFunDef false "listRest" ((PVar "first") (PCon "TRBracket")) (EApp (EVar "finishSingletonList") (EVar "first")))
(DFunDef false "listRest" (PWild (PCon "TPipe")) (EApp (EVar "fatalP") (EApp (EVar "GenericParse") (ELit (LString "Medaka has no list comprehensions; write `map (x => …) xs`, `filter` for a condition, and `flatMap` for a second generator")))))
(DFunDef false "listRest" (PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `,`, `..`, `..=` or `]` in the list"))))
(DTypeSig false "finishSingletonList" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "finishSingletonList" ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "EListLit") (EListLit (EVar "first")))))))
(DTypeSig false "listAfterComma" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "listAfterComma" ((PVar "first") (PCon "TRBracket")) (EApp (EVar "finishSingletonList") (EVar "first")))
(DFunDef false "listAfterComma" ((PVar "first") PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "parseBracketElem")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.deferThen") (EVar "optTrailingComma")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EDictApp "deferWhen") (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "TDotDot")) (EBinOp "==" (EVar "t") (EVar "TDotDotEq")))) (EApp (EVar "fatalP") (EVar "steppedRangeMsg")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBracket"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "EListLit") (EBinOp "::" (EVar "first") (EVar "rest")))))))))))))))
(DTypeSig false "steppedRangeMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "steppedRangeMsg" () (EApp (EVar "GenericParse") (ELit (LString "a range counts up by one and takes no step; map over one instead, as in `map (i => lo + i * step) [0..n]`"))))
(DTypeSig false "rangeAfter" (TyFun (TyCon "Expr") (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "rangeAfter" ((PVar "lo") (PVar "incl")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "rangeHi")) (ELam ((PVar "hi")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBracket"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "ERangeList") (EVar "lo")) (EVar "hi")) (EVar "incl"))))))))))
(DTypeSig false "rangeHi" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "rangeHi" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "rangeHiFor") (EVar "t")))))
(DTypeSig false "rangeHiFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "rangeHiFor" ((PCon "TLt")) (EApp (EVar "failP") (ELit (LString "`..` already stops before its upper bound: write `lo..hi`, or `lo..=hi` to include it"))))
(DFunDef false "rangeHiFor" (PWild) (EVar "parseExpr"))
(DTypeSig false "parseArray" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseArray" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLArray"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "arrayFor") (EVar "t")))))))
(DTypeSig false "arrayFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "arrayFor" ((PCon "TRArray")) (EApp (EVar "emit") (EApp (EVar "EArrayLit") (EListLit))))
(DFunDef false "arrayFor" (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBracketElem")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "arrayRest") (EVar "first")) (EVar "t")))))))
(DTypeSig false "arrayRest" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "arrayRest" ((PVar "first") (PCon "TDotDot")) (EApp (EApp (EVar "arrayRangeAfter") (EVar "first")) (EVar "False")))
(DFunDef false "arrayRest" ((PVar "first") (PCon "TDotDotEq")) (EApp (EApp (EVar "arrayRangeAfter") (EVar "first")) (EVar "True")))
(DFunDef false "arrayRest" ((PVar "first") (PCon "TComma")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "arrayAfterComma") (EVar "first")) (EVar "t")))))))
(DFunDef false "arrayRest" ((PVar "first") (PCon "TRArray")) (EApp (EVar "finishSingletonArray") (EVar "first")))
(DFunDef false "arrayRest" (PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `,`, `..`, `..=` or `|]` in the array"))))
(DTypeSig false "finishSingletonArray" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "finishSingletonArray" ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "EArrayLit") (EListLit (EVar "first")))))))
(DTypeSig false "arrayAfterComma" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "arrayAfterComma" ((PVar "first") (PCon "TRArray")) (EApp (EVar "finishSingletonArray") (EVar "first")))
(DFunDef false "arrayAfterComma" ((PVar "first") PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "parseBracketElem")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.deferThen") (EVar "optTrailingComma")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRArray"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "EArrayLit") (EBinOp "::" (EVar "first") (EVar "rest")))))))))))
(DTypeSig false "arrayRangeAfter" (TyFun (TyCon "Expr") (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "arrayRangeAfter" ((PVar "lo") (PVar "incl")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "rangeHi")) (ELam ((PVar "hi")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRArray"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "ERangeArray") (EVar "lo")) (EVar "hi")) (EVar "incl"))))))))))
(DTypeSig false "parseIf" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseIf" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TIf"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "ifKind") (EVar "t")))))))
(DTypeSig false "ifKind" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "ifKind" ((PCon "TLet")) (EVar "ifLet"))
(DFunDef false "ifKind" ((PCon "TIndent")) (EApp (EVar "failP") (EVar "ifConditionOnItsLine")))
(DFunDef false "ifKind" (PWild) (EVar "ifPlain"))
(DTypeSig false "ifConditionOnItsLine" (TyCon "String"))
(DFunDef false "ifConditionOnItsLine" () (ELit (LString "the condition of an `if` begins on the `if` line, as in `if a > b then …`; a long condition continues onto the next line after a trailing operator such as `&&`")))
(DTypeSig false "ifLet" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "ifLet" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLet"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePat")) (ELam ((PVar "pat")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "scrut")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TThen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "thenE")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TElse"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "elseE")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "EMatch") (EVar "scrut")) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "pat")) (EListLit)) (EVar "thenE")) (EApp (EApp (EApp (EVar "Arm") (EVar "guardMiss")) (EListLit)) (EVar "elseE"))))))))))))))))))))))
(DTypeSig false "ifPlain" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "ifPlain" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "cond")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TThen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBranch")) (ELam ((PVar "thenE")) (EApp (EApp (EVar "$core.deferThen") (EVar "elseBranch")) (ELam ((PVar "elseE")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "EIf") (EVar "cond")) (EVar "thenE")) (EVar "elseE")))))))))))) (EVar "pos")))))
(DTypeSig false "elseBranch" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "elseBranch" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "elsePresent")) (EApp (EMethodRef "deferPure") (EApp (EVar "ELit") (EVar "LUnit"))))) (EVar "pos")))))
(DTypeSig false "elsePresent" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "elsePresent" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TElse"))) (ELam (PWild) (EVar "parseBranch"))))
(DTypeSig false "parseBranch" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseBranch" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "branchBlock")) (EVar "parseExpr"))) (EVar "pos")))))
(DTypeSig false "branchBlock" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "branchBlock" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseBracketBlock")) (EVar "pos")))))
(DTypeSig false "parseLet" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseLet" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLet"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "letExprKind") (EVar "t"))) (ELam ((PVar "e")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "atLetSite") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1))))) (EVar "e"))))))))))))))
(DTypeSig false "letExprKind" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "letExprKind" ((PCon "TMut")) (EApp (EVar "failP") (EVar "letMutRemovedMsg")))
(DFunDef false "letExprKind" ((PCon "TRec")) (EVar "letRecExpr"))
(DFunDef false "letExprKind" ((PCon "TIdent" (PVar "name"))) (EApp (EVar "letIdentExpr") (EVar "name")))
(DFunDef false "letExprKind" (PWild) (EVar "letPatExpr"))
(DTypeSig false "expectLetIn" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "expectLetIn" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "letInFor") (EVar "t")))))
(DTypeSig false "letInFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "letInFor" ((PVar "t")) (EMatch (EApp (EVar "letWithoutBody") (EVar "t")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "unexpectedTokenMsg") (EVar "t")))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "None") () (EApp (EVar "expectTok") (EVar "TIn")))))
(DTypeSig false "letWithoutBody" (TyFun (TyCon "Token") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "letWithoutBody" ((POr (PCon "TRParen") (PCon "TRBracket") (PCon "TRBrace") (PCon "TRArray") (PCon "TComma"))) (EApp (EVar "Some") (ELit (LString "a `let` between brackets needs `in` and a value after its binding, as in `let x = 1 in x + 2`, because a line break does not end a binding there"))))
(DFunDef false "letWithoutBody" ((POr (PCon "TNewline") (PCon "TIndent") (PCon "TDedent") (PCon "TThen") (PCon "TElse"))) (EApp (EVar "Some") (ELit (LString "a `let` in the middle of a line needs `in` and a value after its binding, as in `let x = 1 in x + 2`; one that starts a line of a block does not"))))
(DFunDef false "letWithoutBody" (PWild) (EVar "None"))
(DTypeSig false "letIdentExpr" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "letIdentExpr" ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "params")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "letIdentExprRest") (EVar "name")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1))))) (EVar "params")) (EVar "t")))))))))))))
(DTypeSig false "letIdentExprRest" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))))
(DFunDef false "letIdentExprRest" ((PVar "name") (PVar "nameLoc") (PList) (PCon "TColon")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e1")) (EApp (EApp (EVar "$core.deferThen") (EVar "expectLetIn")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e2")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "nameLoc")) (EVar "noBinderId"))) (EApp (EApp (EVar "EAnnot") (EVar "e1")) (EVar "ty"))) (EVar "e2"))))))))))))))))
(DFunDef false "letIdentExprRest" ((PVar "name") (PVar "nameLoc") (PList) (PCon "TEqual")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e1")) (EApp (EApp (EVar "$core.deferThen") (EVar "expectLetIn")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e2")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "nameLoc")) (EVar "noBinderId"))) (EVar "e1")) (EVar "e2"))))))))))))
(DFunDef false "letIdentExprRest" ((PVar "name") (PVar "nameLoc") (PVar "params") (PCon "TEqual")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e1")) (EApp (EApp (EVar "$core.deferThen") (EVar "expectLetIn")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e2")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "True")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "nameLoc")) (EVar "noBinderId"))) (EApp (EApp (EVar "curryLam") (EVar "params")) (EVar "e1"))) (EVar "e2"))))))))))))
(DFunDef false "letIdentExprRest" (PWild PWild PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `:` or `=` after the `let` name"))))
(DTypeSig false "letPatExpr" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "letPatExpr" () (EApp (EApp (EVar "$core.deferThen") (EVar "parsePat")) (ELam ((PVar "pat")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e1")) (EApp (EApp (EVar "$core.deferThen") (EVar "expectLetIn")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e2")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "False")) (EVar "pat")) (EVar "e1")) (EVar "e2"))))))))))))))
(DTypeSig false "letRecExpr" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "letRecExpr" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRec"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "pats")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e1")) (EApp (EApp (EVar "$core.deferThen") (EVar "expectLetIn")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e2")) (ELet false (PVar "binder") (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1))))) (EVar "noBinderId")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "True")) (EVar "binder")) (EApp (EApp (EVar "curryLam") (EVar "pats")) (EVar "e1"))) (EVar "e2")))))))))))))))))))))))
(DTypeSig false "parseMatch" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseMatch" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "matchPos")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TMatch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "scrut")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TIndent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "parseArms") (EVar "matchPos"))) (ELam ((PVar "arms")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "ownLineWhereFor") (EApp (EApp (EVar "EMatch") (EVar "scrut")) (EVar "arms"))) (EVar "t"))) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "e")))))))))))))))))))
(DTypeSig false "parseArms" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Arm")))))
(DFunDef false "parseArms" ((PVar "matchPos")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "armsLoop") (EVar "matchPos")))))
(DTypeSig false "armsLoop" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Arm")))))
(DFunDef false "armsLoop" ((PVar "matchPos")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EIf (EBinOp "==" (EVar "t") (EVar "TDedent")) (EApp (EMethodRef "deferPure") (EListLit)) (EApp (EVar "armsCons") (EVar "matchPos"))))))
(DTypeSig false "armsCons" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Arm")))))
(DFunDef false "armsCons" ((PVar "matchPos")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "parseArm") (EVar "matchPos"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "armsAfterFirst") (EVar "matchPos"))) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "a") (EVar "rest"))))))))))
(DTypeSig false "armsAfterFirst" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Arm")))))
(DFunDef false "armsAfterFirst" ((PVar "matchPos")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EIf (EBinOp "==" (EVar "t") (EVar "TWhere")) (EApp (EMethodRef "deferPure") (EListLit)) (EApp (EVar "armsLoop") (EVar "matchPos"))))))
(DTypeSig false "parseArm" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyCon "Arm"))))
(DFunDef false "parseArm" ((PVar "matchPos")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseArmPat")) (EVar "pos")) (arm (PCon "POk" (PVar "pat") (PVar "q")) () (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseArmRest") (EVar "pos")) (EVar "pat"))) (EVar "q")) (arm (PCon "PFatal" (PCon "FailProblem" (PCon "ExpectedMatchArrow")) (PVar "at")) () (EBlock (DoLet false false (PVar "hint") (EIf (EApp (EApp (EVar "isAppliedCtorAt") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos")) (EVar "None") (EApp (EApp (EApp (EVar "scrutineeHint") (EVar "ctx")) (EVar "matchPos")) (EVar "pos")))) (DoExpr (EMatch (EVar "hint") (arm (PCon "Some" (PVar "kind")) () (EApp (EApp (EVar "PFatal") (EApp (EVar "FailProblem") (EVar "kind"))) (EVar "pos"))) (arm (PCon "None") () (EApp (EApp (EVar "PFatal") (EApp (EVar "FailProblem") (EVar "ExpectedMatchArrow"))) (EVar "at"))))))) (arm (PVar "r") () (EVar "r")))) (arm (PCon "PFatal" (PVar "f") (PVar "q")) () (EApp (EApp (EVar "PFatal") (EVar "f")) (EVar "q"))) (arm (PCon "PErr" PWild PWild) () (EBlock (DoLet false false (PVar "kind") (EMatch (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos")) (arm (PCon "TLBrace") () (EApp (EVar "GenericParse") (EVar "recordNeedsCtorMsg"))) (arm PWild () (EApp (EApp (EVar "optionOr") (EVar "ExpectedMatchArm")) (EApp (EApp (EApp (EVar "scrutineeHint") (EVar "ctx")) (EVar "matchPos")) (EVar "pos")))))) (DoExpr (EApp (EApp (EVar "PFatal") (EApp (EVar "FailProblem") (EVar "kind"))) (EVar "pos")))))))))
(DTypeSig false "scrutineeHint" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "scrutineeHint" ((PVar "ctx") (PVar "matchPos") (PVar "pos")) (EIf (EApp (EVar "contextHasTab") (EVar "ctx")) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EVar "matchContinuationHint") (EApp (EVar "contextTokens") (EVar "ctx"))) (EApp (EVar "contextOffsets") (EVar "ctx"))) (EApp (EVar "contextLineStarts") (EVar "ctx"))) (EVar "matchPos")) (EVar "pos"))))
(DTypeSig false "isAppliedCtorAt" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isAppliedCtorAt" ((PVar "toks") (PVar "pos")) (EBinOp "&&" (EApp (EVar "isTUpperTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))) (EApp (EVar "not") (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))))))
(DTypeSig false "parseArmRest" (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyApp (TyCon "Parser") (TyCon "Arm")))))
(DFunDef false "parseArmRest" ((PVar "p") (PVar "pat")) (EApp (EApp (EVar "$core.deferThen") (EVar "armGuardOpt")) (ELam ((PVar "guards")) (EApp (EApp (EVar "$core.deferThen") (EVar "matchArrow")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "matchBody")) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 0))) (EVar "p"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "Arm") (EVar "pat")) (EVar "guards")) (EVar "body"))))))))))))
(DTypeSig false "matchArrow" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "matchArrow" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "expectTok") (EVar "TFatArrow"))) (EVar "pos")) (arm (PCon "PErr" PWild (PVar "q")) () (EApp (EApp (EVar "PFatal") (EApp (EVar "FailProblem") (EApp (EApp (EVar "arrowMissingKind") (EVar "ctx")) (EVar "pos")))) (EVar "q"))) (arm (PVar "r") () (EVar "r"))))))
(DTypeSig false "arrowMissingKind" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyCon "ParseDiagnosticKind"))))
(DFunDef false "arrowMissingKind" ((PVar "ctx") (PVar "pos")) (EMatch (ETuple (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "peekP")) (EVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "peek2P")) (EVar "pos"))) (arm (PTuple (PCon "POk" (PCon "TIndent") PWild) (PCon "POk" (PCon "TPipe") PWild)) () (EVar "MatchGuardLines")) (arm (PTuple (PCon "POk" (PCon "TIndent") PWild) (PCon "POk" (PCon "TIf") PWild)) () (EApp (EVar "GenericParse") (EVar "guardLineMsg"))) (arm (PTuple (PCon "POk" (PCon "TIndent") PWild) (PCon "POk" (PCon "TFatArrow") PWild)) () (EApp (EVar "GenericParse") (EVar "arrowLineMsg"))) (arm PWild () (EVar "ExpectedMatchArrow"))))
(DTypeSig false "guardLineMsg" (TyCon "String"))
(DFunDef false "guardLineMsg" () (ELit (LString "the guard of a match arm starts on its pattern's line, as in `Some n if n > 0 => …`; move the `if` up, and wrap a long condition inside parentheses")))
(DTypeSig false "arrowLineMsg" (TyCon "String"))
(DFunDef false "arrowLineMsg" () (ELit (LString "the `=>` of a match arm goes on the line where its pattern or guard ends; move it up, and start the body on the next line")))
(DTypeSig false "matchBody" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "matchBody" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "branchBlock")) (EVar "parseBodyExpr"))) (EVar "pos")) (arm (PCon "PErr" (PVar "f") (PVar "q")) () (EApp (EApp (EVar "PFatal") (EVar "f")) (EVar "q"))) (arm (PVar "r") () (EVar "r"))))))
(DTypeSig false "armGuardOpt" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Guard"))))
(DFunDef false "armGuardOpt" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "armGuardFor") (EVar "t")))))
(DTypeSig false "armGuardFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Guard")))))
(DFunDef false "armGuardFor" ((PCon "TIf")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "sepBy1") (EVar "parseGuard")) (EApp (EVar "expectTok") (EVar "TComma"))))))
(DFunDef false "armGuardFor" (PWild) (EApp (EMethodRef "deferPure") (EListLit)))
(DTypeSig true "clauseGuardIf" (TyCon "String"))
(DFunDef false "clauseGuardIf" () (ELit (LString "a clause is guarded with `|`, as in `f x | x > 0 = …`; `if` guards a `match` arm")))
(DTypeSig true "guardArmsWhereOpt" (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "guardArmsWhereOpt" ((PVar "arms")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "ownLineWhereFor") (EApp (EVar "EGuards") (EVar "arms"))) (EVar "t")))))
(DTypeSig false "ownLineWhereFor" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "ownLineWhereFor" ((PVar "body") (PCon "TWhere")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 5))) (EVar "p"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TIndent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseWhereBindings")) (ELam ((PVar "binds")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "ELetGroup") (EApp (EVar "coalesceClauses") (EVar "binds"))) (EVar "body"))))))))))))))))))
(DFunDef false "ownLineWhereFor" ((PVar "body") PWild) (EApp (EMethodRef "deferPure") (EVar "body")))
(DTypeSig true "parseGuardArms" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "GuardArm"))))
(DFunDef false "parseGuardArms" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EIf (EBinOp "==" (EVar "t") (EVar "TEqual")) (EApp (EVar "failP") (EVar "equalsLineMsg")) (EVar "guardArmsLoop")))))))
(DTypeSig false "equalsLineMsg" (TyCon "String"))
(DFunDef false "equalsLineMsg" () (ELit (LString "the `=` of a definition goes on the line where its parameters end; move it up, and start the body on the next line")))
(DTypeSig false "guardArmsLoop" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "GuardArm"))))
(DFunDef false "guardArmsLoop" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "guardArmsCons")) (EApp (EMethodRef "deferPure") (EListLit)))) (EVar "pos")))))
(DTypeSig false "guardArmsCons" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "GuardArm"))))
(DFunDef false "guardArmsCons" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArm")) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "guardArmsLoop")) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "a") (EVar "rest")))))))))) (EVar "pos")))))
(DTypeSig true "parseGuardArm" (TyApp (TyCon "Parser") (TyCon "GuardArm")))
(DFunDef false "parseGuardArm" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "parseGuardArmFor") (EVar "t")))))
(DTypeSig false "parseGuardArmFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "GuardArm"))))
(DFunDef false "parseGuardArmFor" ((PCon "TIf")) (EApp (EApp (EVar "$core.deferThen") (EVar "eqGuardShapeP")) (ELam ((PVar "looksGuard")) (EApp (EVar "parseGuardArmIf") (EVar "looksGuard")))))
(DFunDef false "parseGuardArmFor" (PWild) (EVar "parseGuardArmBody"))
(DTypeSig false "parseGuardArmIf" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "GuardArm"))))
(DFunDef false "parseGuardArmIf" ((PCon "True")) (EApp (EVar "fatalP") (EVar "eqGuardIfMsg")))
(DFunDef false "parseGuardArmIf" ((PCon "False")) (EVar "parseGuardArmBody"))
(DTypeSig false "parseGuardArmBody" (TyApp (TyCon "Parser") (TyCon "GuardArm")))
(DFunDef false "parseGuardArmBody" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TPipe"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "parseGuard")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "guards")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBody")) (ELam ((PVar "body")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "GuardArm") (EVar "guards")) (EVar "body"))))))))))))
(DTypeSig false "eqGuardIfMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "eqGuardIfMsg" () (EVar "EquationGuardIf"))
(DTypeSig false "eqGuardShapeFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "eqGuardShapeFrom" ((PVar "toks") (PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isLineEndTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isThenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "isEqualTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EVar "True") (EIf (EApp (EVar "isBracketOpenTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EVar "eqGuardShapeFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "isBracketCloseTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EApp (EVar "eqGuardShapeFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "eqGuardShapeFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig false "eqGuardShapeP" (TyApp (TyCon "Parser") (TyCon "Bool")))
(DFunDef false "eqGuardShapeP" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EApp (EApp (EApp (EVar "eqGuardShapeFrom") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos")) (ELit (LInt 0)))) (EVar "pos")))))
(DTypeSig false "parseGuard" (TyApp (TyCon "Parser") (TyCon "Guard")))
(DFunDef false "parseGuard" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EIf (EApp (EVar "endsLine") (EVar "t")) (EApp (EVar "fatalP") (EVar "guardQualLineMsg")) (EVar "guardQual")))))
(DTypeSig false "guardQualLineMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "guardQualLineMsg" () (EApp (EVar "GenericParse") (ELit (LString "the qualifiers of a guard stay on one line; join the next line to this one, or move part of the condition into a function"))))
(DTypeSig false "endsLine" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "endsLine" ((POr (PCon "TNewline") (PCon "TIndent") (PCon "TDedent"))) (EVar "True"))
(DFunDef false "endsLine" (PWild) (EVar "False"))
(DTypeSig false "guardQual" (TyApp (TyCon "Parser") (TyCon "Guard")))
(DFunDef false "guardQual" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "exprThenPat") (EVar "parsePipe")) (EVar "isLArrowTok")) (EVar "exprToPat")) (EVar "parsePat")) (EVar "guardBind")) (ELam ((PVar "e") (PVar "q")) (EApp (EApp (EVar "POk") (EApp (EVar "GBool") (EVar "e"))) (EVar "q")))) (EVar "ctx")) (EVar "pos")))))
(DTypeSig false "guardBind" (TyFun (TyCon "Pat") (TyApp (TyCon "Parser") (TyCon "Guard"))))
(DFunDef false "guardBind" ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLArrow"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePipe")) (ELam ((PVar "rhs")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "GBind") (EVar "p")) (EVar "rhs"))))))))
(DTypeSig true "parseBody" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseBody" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "indentedBody")) (EVar "parseBodyExpr"))) (EVar "pos")))))
(DTypeSig false "parseBodyExpr" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseBodyExpr" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e")) (EApp (EApp (EVar "parseOrElse") (EApp (EVar "whereEol") (EVar "e"))) (EApp (EApp (EVar "parseOrElse") (EApp (EVar "whereTail") (EVar "e"))) (EApp (EMethodRef "deferPure") (EVar "e"))))))) (EVar "pos")))))
(DTypeSig false "whereEol" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "whereEol" ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TWhere"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 5))) (EVar "p"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "expectWhereIndent")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseWhereBindings")) (ELam ((PVar "binds")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "ELetGroup") (EApp (EVar "coalesceClauses") (EVar "binds"))) (EVar "e"))))))))))))))))
(DTypeSig false "whereTail" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "whereTail" ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TIndent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TWhere"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 5))) (EVar "p"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "expectWhereIndent")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseWhereBindings")) (ELam ((PVar "binds")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "ELetGroup") (EApp (EVar "coalesceClauses") (EVar "binds"))) (EVar "e"))))))))))))))))))))))
(DTypeSig false "expectWhereIndent" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "expectWhereIndent" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "whereIndentFor") (EVar "t")))))
(DTypeSig false "whereIndentFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "whereIndentFor" ((PAs "t" (POr (PCon "TNewline") (PCon "TDedent")))) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "unexpectedTokenMsg") (EVar "t")))) (ELit (LString " after `where`: the definitions of a `where` go on the lines after it, indented deeper than the `where`")))))
(DFunDef false "whereIndentFor" (PWild) (EApp (EVar "expectTok") (EVar "TIndent")))
(DData Public "BindClause" () ((variant "BindClause" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc")))) ())
(DTypeSig false "parseWhereBindings" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "BindClause"))))
(DFunDef false "parseWhereBindings" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EVar "whereBindingsLoop"))))
(DTypeSig false "whereBindingsLoop" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "BindClause"))))
(DFunDef false "whereBindingsLoop" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "whereBindingsCons")) (EApp (EMethodRef "deferPure") (EListLit)))) (EVar "pos")))))
(DTypeSig false "whereBindingsCons" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "BindClause"))))
(DFunDef false "whereBindingsCons" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseWhereBinding")) (ELam ((PVar "b")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "whereBindingsLoop")) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "b") (EVar "rest")))))))))) (EVar "pos")))))
(DTypeSig false "parseWhereBinding" (TyApp (TyCon "Parser") (TyCon "BindClause")))
(DFunDef false "parseWhereBinding" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "pats")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "whereBindRest") (EVar "name")) (EVar "pats")) (EVar "t"))) (ELam ((PVar "b")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 3))) (EVar "p"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "withBindSite") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "p")) (EBinOp "+" (EVar "p") (ELit (LInt 1))))) (EVar "b"))))))))))))))))))
(DTypeSig false "withBindSite" (TyFun (TyCon "Loc") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyCon "BindClause"))))
(DFunDef false "withBindSite" ((PVar "site") (PTuple (PVar "name") (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "BindClause") (EVar "name")) (EVar "pats")) (EVar "body")) (EVar "site")))
(DTypeSig false "whereBindRest" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))
(DFunDef false "whereBindRest" ((PVar "name") (PList) (PCon "TColon")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EVar "localTypeEquals")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseRhsExpr")) (ELam ((PVar "body")) (EApp (EMethodRef "deferPure") (ETuple (EVar "name") (EListLit) (EApp (EApp (EVar "EAnnot") (EVar "body")) (EVar "ty")))))))))))))
(DFunDef false "whereBindRest" ((PVar "name") (PVar "pats") (PCon "TEqual")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBody")) (ELam ((PVar "body")) (EApp (EMethodRef "deferPure") (ETuple (EVar "name") (EVar "pats") (EVar "body"))))))))
(DFunDef false "whereBindRest" ((PVar "name") (PVar "pats") (PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArms")) (ELam ((PVar "arms")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "guardArmsWhereOpt") (EVar "arms"))) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ETuple (EVar "name") (EVar "pats") (EVar "body"))))))))))))
(DFunDef false "whereBindRest" ((PVar "name") (PVar "pats") (PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArm")) (ELam ((PVar "arm")) (EApp (EMethodRef "deferPure") (ETuple (EVar "name") (EVar "pats") (EApp (EVar "EGuards") (EListLit (EVar "arm"))))))))
(DFunDef false "whereBindRest" (PWild PWild (PCon "TIf")) (EApp (EVar "failP") (EVar "clauseGuardIf")))
(DFunDef false "whereBindRest" (PWild PWild (PCon "TRec")) (EApp (EVar "fatalP") (EApp (EVar "reservedKeywordMsg") (ELit (LString "rec")))))
(DFunDef false "whereBindRest" (PWild PWild (PCon "TLet")) (EApp (EVar "fatalP") (EApp (EVar "reservedKeywordMsg") (ELit (LString "let")))))
(DFunDef false "whereBindRest" (PWild PWild (PVar "t")) (EApp (EApp (EVar "noPatternHere") (ELit (LString "expected a body for the `where` binding"))) (EVar "t")))
(DTypeSig true "coalesceClauses" (TyFun (TyApp (TyCon "List") (TyCon "BindClause")) (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "coalesceClauses" ((PList)) (EListLit))
(DFunDef false "coalesceClauses" ((PCons (PCon "BindClause" (PVar "name") (PVar "ps") (PVar "b") (PVar "site")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "coalesceGo") (EVar "name")) (EVar "site")) (EListLit (EApp (EApp (EVar "FunClause") (EVar "ps")) (EVar "b")))) (EVar "rest")))
(DTypeSig false "coalesceGo" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyFun (TyApp (TyCon "List") (TyCon "BindClause")) (TyApp (TyCon "List") (TyCon "LetBind")))))))
(DFunDef false "coalesceGo" ((PVar "name") (PVar "site") (PVar "acc") (PList)) (EListLit (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "name")) (EApp (EVar "reverseL") (EVar "acc"))) (EVar "site")) (EVar "noBinderId"))))
(DFunDef false "coalesceGo" ((PVar "name") (PVar "site") (PVar "acc") (PCons (PCon "BindClause" (PVar "n") (PVar "ps") (PVar "b") (PVar "nsite")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "coalesceStep") (EVar "name")) (EVar "site")) (EVar "acc")) (EVar "n")) (EVar "ps")) (EVar "b")) (EVar "nsite")) (EVar "rest")))
(DTypeSig false "coalesceStep" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "BindClause")) (TyApp (TyCon "List") (TyCon "LetBind")))))))))))
(DFunDef false "coalesceStep" ((PVar "name") (PVar "site") (PVar "acc") (PVar "n") (PVar "ps") (PVar "b") (PVar "nsite") (PVar "rest")) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EApp (EApp (EApp (EVar "coalesceGo") (EVar "name")) (EVar "site")) (EBinOp "::" (EApp (EApp (EVar "FunClause") (EVar "ps")) (EVar "b")) (EVar "acc"))) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "name")) (EApp (EVar "reverseL") (EVar "acc"))) (EVar "site")) (EVar "noBinderId")) (EApp (EApp (EApp (EApp (EVar "coalesceGo") (EVar "n")) (EVar "nsite")) (EListLit (EApp (EApp (EVar "FunClause") (EVar "ps")) (EVar "b")))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "indentedBody" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "indentedBody" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TIndent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseStmts")) (ELam ((PVar "stmts")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "unrecordSoleStmt") (EVar "stmts"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "ownLineWhereFor") (EApp (EVar "blockOrExpr") (EVar "stmts"))) (EVar "t"))) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "body"))))))))))))))) (EVar "pos")))))
(DTypeSig false "blockOrExpr" (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Expr")))
(DFunDef false "blockOrExpr" ((PList (PCon "DoExpr" (PVar "e")))) (EVar "e"))
(DFunDef false "blockOrExpr" ((PVar "stmts")) (EApp (EVar "EBlock") (EVar "stmts")))
(DTypeSig false "parseDo" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseDo" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseDoBlock") (EVar "TDo")) (EVar "False"))) (EVar "pos")))))
(DTypeSig false "parseDefer" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseDefer" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseDoBlock") (EVar "TDefer")) (EVar "True"))) (EVar "pos")))))
(DTypeSig false "parseDoBlock" (TyFun (TyCon "Token") (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "parseDoBlock" ((PVar "herald") (PVar "_deferred")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "herald"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TIndent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p0")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "doStmtsFrom") (EVar "p0"))) (ELam ((PVar "r")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "doBlockClose") (EVar "herald")) (EApp (EVar "fst") (EVar "r"))) (EApp (EVar "snd") (EVar "r"))) (EVar "t")))))))))))))
(DTypeSig false "doBlockClose" (TyFun (TyCon "Token") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))))
(DFunDef false "doBlockClose" ((PVar "herald") (PVar "lastStart") (PAs "stmts" (PCons PWild PWild)) (PCon "TWhere")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "doBlockResult") (EVar "herald")) (EVar "lastStart")) (EVar "stmts"))) (ELam ((PVar "block")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "ownLineWhereFor") (EVar "block")) (EVar "TWhere"))) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "e")))))))))
(DFunDef false "doBlockClose" ((PVar "herald") (PVar "lastStart") (PVar "stmts") PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EApp (EApp (EVar "doBlockResult") (EVar "herald")) (EVar "lastStart")) (EVar "stmts")))))
(DTypeSig false "doStmtsFrom" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "DoStmt"))))))
(DFunDef false "doStmtsFrom" ((PVar "p0")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "doStmtsLoop") (EVar "p0")))))
(DTypeSig false "doStmtsLoop" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "DoStmt"))))))
(DFunDef false "doStmtsLoop" ((PVar "lastStart")) (EApp (EApp (EVar "parseOrElse") (EVar "doStmtsCons")) (EApp (EMethodRef "deferPure") (ETuple (EVar "lastStart") (EListLit)))))
(DTypeSig false "doStmtsCons" (TyApp (TyCon "Parser") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "DoStmt")))))
(DFunDef false "doStmtsCons" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseStmt")) (ELam ((PVar "ss")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "doStmtsLoop") (EVar "p"))) (ELam ((PVar "r")) (EApp (EMethodRef "deferPure") (ETuple (EApp (EVar "fst") (EVar "r")) (EBinOp "++" (EVar "ss") (EApp (EVar "snd") (EVar "r"))))))))))))))
(DTypeSig false "doBlockResult" (TyFun (TyCon "Token") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "Parser") (TyCon "Expr"))))))
(DFunDef false "doBlockResult" ((PVar "herald") (PVar "lastStart") (PVar "stmts")) (EMatch (EApp (EVar "last") (EVar "stmts")) (arm (PCon "Some" (PCon "DoLet" PWild PWild PWild PWild PWild)) () (EApp (EApp (EVar "fatalProblemAtP") (EApp (EVar "doEndsInBindingMsg") (EVar "herald"))) (EVar "lastStart"))) (arm (PCon "Some" (PCon "DoBind" PWild PWild)) () (EApp (EApp (EVar "fatalProblemAtP") (EApp (EVar "doEndsInBindingMsg") (EVar "herald"))) (EVar "lastStart"))) (arm PWild () (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "EDo") (EApp (EVar "isDeferTok") (EVar "herald"))) (EVar "stmts"))))))
(DTypeSig false "doEndsInBindingMsg" (TyFun (TyCon "Token") (TyCon "ParseDiagnosticKind")))
(DFunDef false "doEndsInBindingMsg" ((PVar "herald")) (EApp (EVar "BlockEndsBinding") (EApp (EVar "blockWord") (EVar "herald"))))
(DTypeSig false "blockWord" (TyFun (TyCon "Token") (TyCon "String")))
(DFunDef false "blockWord" ((PCon "TDefer")) (ELit (LString "defer")))
(DFunDef false "blockWord" (PWild) (ELit (LString "do")))
(DTypeSig false "parseRhsExpr" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseRhsExpr" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "parseBracketBlock")) (EVar "parseExpr"))) (EVar "pos")))))
(DTypeSig false "parseStmts" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DoStmt"))))
(DFunDef false "parseStmts" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EVar "stmtsLoop"))))
(DTypeSig false "stmtsLoop" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DoStmt"))))
(DFunDef false "stmtsLoop" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "stmtsCons")) (EApp (EMethodRef "deferPure") (EListLit)))) (EVar "pos")))))
(DTypeSig false "stmtsCons" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DoStmt"))))
(DFunDef false "stmtsCons" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseStmt")) (ELam ((PVar "ss")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "stmtsLoop")) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "++" (EVar "ss") (EVar "rest")))))))))) (EVar "pos")))))
(DTypeSig false "parseStmt" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DoStmt"))))
(DFunDef false "parseStmt" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "stmtFor") (EVar "t"))) (ELam ((PVar "ss")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 1))) (EVar "p"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "ss")))))))))))
(DTypeSig false "stmtFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DoStmt")))))
(DFunDef false "stmtFor" ((PCon "TLet")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseLetStmt")) (ELam ((PVar "s")) (EApp (EMethodRef "deferPure") (EListLit (EVar "s"))))))
(DFunDef false "stmtFor" (PWild) (EVar "parseExprStmt"))
(DTypeSig false "parseLetStmt" (TyApp (TyCon "Parser") (TyCon "DoStmt")))
(DFunDef false "parseLetStmt" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLet"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "letKind") (EVar "t"))) (ELam ((PVar "stmt")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "letStmtAt") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1))))) (EVar "stmt"))))))))))))))
(DTypeSig false "letStmtAt" (TyFun (TyCon "Loc") (TyFun (TyCon "DoStmt") (TyCon "DoStmt"))))
(DFunDef false "letStmtAt" ((PVar "site") (PCon "DoLet" (PVar "m") (PVar "r") (PVar "p") (PVar "e") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "m")) (EVar "r")) (EVar "p")) (EVar "e")) (EVar "site")))
(DFunDef false "letStmtAt" ((PVar "site") (PCon "DoExpr" (PVar "e"))) (EApp (EVar "DoExpr") (EApp (EApp (EVar "atLetSite") (EVar "site")) (EVar "e"))))
(DFunDef false "letStmtAt" (PWild (PVar "stmt")) (EVar "stmt"))
(DTypeSig false "atLetSite" (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "atLetSite" ((PVar "site") (PCon "ELet" PWild (PVar "r") (PVar "p") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "site")) (EVar "r")) (EVar "p")) (EVar "e1")) (EVar "e2")))
(DFunDef false "atLetSite" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "letKind" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "DoStmt"))))
(DFunDef false "letKind" ((PCon "TMut")) (EApp (EVar "failP") (EVar "letMutRemovedMsg")))
(DFunDef false "letKind" ((PCon "TRec")) (EVar "letRecStmt"))
(DFunDef false "letKind" ((PCon "TIdent" (PVar "name"))) (EApp (EVar "letIdent") (EVar "name")))
(DFunDef false "letKind" (PWild) (EVar "letPat"))
(DTypeSig false "letRecStmt" (TyApp (TyCon "Parser") (TyCon "DoStmt")))
(DFunDef false "letRecStmt" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRec"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "pats")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "letValue")) (ELam ((PVar "e1")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EApp (EVar "letFunTailFor") (EVar "name")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "pats")) (EVar "e1")) (EVar "t")))))))))))))))))))))
(DTypeSig false "letIdent" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "DoStmt"))))
(DFunDef false "letIdent" ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "pats")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "letIdentBody") (EVar "name")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1))))) (EVar "pats")) (EVar "t")))))))))))))
(DTypeSig false "letIdentBody" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "DoStmt")))))))
(DFunDef false "letIdentBody" ((PVar "name") (PVar "nameLoc") (PList) (PCon "TColon")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EVar "localTypeEquals")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "letValue")) (ELam ((PVar "e1")) (EApp (EApp (EApp (EApp (EVar "letIdentRest") (EVar "name")) (EVar "nameLoc")) (EListLit)) (EApp (EApp (EVar "EAnnot") (EVar "e1")) (EVar "ty"))))))))))))
(DFunDef false "letIdentBody" (PWild PWild PWild (PCon "TPipe")) (EApp (EVar "failP") (EVar "letGuardMsg")))
(DFunDef false "letIdentBody" (PWild PWild PWild (PCon "TLBrace")) (EApp (EVar "failP") (EVar "recordParamMsg")))
(DFunDef false "letIdentBody" ((PVar "name") (PVar "nameLoc") (PVar "pats") (PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "u")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EDictApp "deferWhen") (EBinOp "&&" (EBinOp "==" (EVar "t") (EVar "TIndent")) (EBinOp "==" (EVar "u") (EVar "TPipe")))) (EApp (EVar "failP") (EVar "letGuardMsg")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EDictApp "deferWhen") (EBinOp "&&" (EBinOp "==" (EVar "t") (EVar "TIndent")) (EBinOp "==" (EVar "u") (EVar "TEqual")))) (EApp (EVar "failP") (EVar "equalsLineMsg")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "letValue")) (ELam ((PVar "e1")) (EApp (EApp (EApp (EApp (EVar "letIdentRest") (EVar "name")) (EVar "nameLoc")) (EVar "pats")) (EVar "e1")))))))))))))
(DTypeSig false "letValue" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "letValue" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "TNewline")) (EBinOp "==" (EVar "t") (EVar "TDedent"))) (EBinOp "==" (EVar "t") (EVar "TEof"))) (EApp (EVar "failP") (ELit (LString "expected a value after the `=` of this `let`; it stands on the same line, or on the next one indented deeper than the `let`"))) (EVar "parseRhsExpr")))))
(DTypeSig false "localTypeEquals" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "localTypeEquals" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EIf (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "TNewline")) (EBinOp "==" (EVar "t") (EVar "TDedent"))) (EApp (EVar "failP") (EVar "localSignatureMsg")) (EApp (EVar "expectTok") (EVar "TEqual"))))))
(DTypeSig false "localSignatureMsg" (TyCon "String"))
(DFunDef false "localSignatureMsg" () (ELit (LString "a local binding has no signature line of its own; write its type and value together, as in `double : Int -> Int = x => x * 2`, or define the function at the top level")))
(DTypeSig false "letGuardMsg" (TyCon "String"))
(DFunDef false "letGuardMsg" () (ELit (LString "a `let` binding takes no `|` guards; write `if … then … else …` after its `=`, or define the function in a `where`, whose clauses do")))
(DTypeSig false "letIdentRest" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "DoStmt")))))))
(DFunDef false "letIdentRest" ((PVar "name") (PVar "nameLoc") (PList) (PVar "e1")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "letTailFor") (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "nameLoc")) (EVar "noBinderId"))) (EVar "e1")) (EVar "t")))))
(DFunDef false "letIdentRest" ((PVar "name") (PVar "nameLoc") (PVar "pats") (PVar "e1")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EApp (EVar "letFunTailFor") (EVar "name")) (EVar "nameLoc")) (EVar "pats")) (EVar "e1")) (EVar "t")))))
(DTypeSig false "letFunTailFor" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "DoStmt"))))))))
(DFunDef false "letFunTailFor" ((PVar "name") (PVar "nameLoc") (PVar "pats") (PVar "e1") (PCon "TIn")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e2")) (EApp (EMethodRef "deferPure") (EApp (EVar "DoExpr") (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "True")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "nameLoc")) (EVar "noBinderId"))) (EApp (EApp (EVar "curryLam") (EVar "pats")) (EVar "e1"))) (EVar "e2")))))))))
(DFunDef false "letFunTailFor" ((PVar "name") (PVar "nameLoc") (PVar "pats") (PVar "e1") PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "False")) (EVar "True")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "nameLoc")) (EVar "noBinderId"))) (EApp (EApp (EVar "curryLam") (EVar "pats")) (EVar "e1"))) (EVar "noDeclLoc"))))
(DTypeSig false "letPat" (TyApp (TyCon "Parser") (TyCon "DoStmt")))
(DFunDef false "letPat" () (EApp (EApp (EVar "$core.deferThen") (EVar "parsePat")) (ELam ((PVar "pat")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "letValue")) (ELam ((PVar "e1")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "letTailFor") (EVar "pat")) (EVar "e1")) (EVar "t")))))))))))
(DTypeSig false "letTailFor" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "DoStmt"))))))
(DFunDef false "letTailFor" ((PVar "pat") (PVar "e1") (PCon "TIn")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "e2")) (EApp (EMethodRef "deferPure") (EApp (EVar "DoExpr") (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "False")) (EVar "pat")) (EVar "e1")) (EVar "e2")))))))))
(DFunDef false "letTailFor" ((PVar "pat") (PVar "e1") PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "False")) (EVar "False")) (EVar "pat")) (EVar "e1")) (EVar "noDeclLoc"))))
(DTypeSig false "curryLam" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "curryLam" ((PList) (PVar "body")) (EVar "body"))
(DFunDef false "curryLam" ((PCons (PVar "p") (PVar "ps")) (PVar "body")) (EApp (EApp (EVar "ELam") (EListLit (EVar "p"))) (EApp (EApp (EVar "curryLam") (EVar "ps")) (EVar "body"))))
(DTypeSig false "parseExprStmt" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DoStmt"))))
(DFunDef false "parseExprStmt" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "exprThenPat") (EVar "parseExpr")) (EVar "isLArrowTok")) (EVar "bindStmts")) (EApp (EApp (EMethodRef "deferMap") (EVar "bindTo")) (EVar "parsePat"))) (EVar "bindStmt")) (ELam ((PVar "e") (PVar "q")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EApp (EVar "exprStmtFor") (EVar "pos")) (EVar "e")) (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "q")))) (EVar "q")))) (EVar "ctx")) (EVar "pos")))))
(DTypeSig false "bindStmt" (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "DoStmt"))) (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DoStmt")))))
(DFunDef false "bindStmt" ((PVar "stmtsOf")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLArrow"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseRhsExpr")) (ELam ((PVar "rhs")) (EApp (EMethodRef "deferPure") (EApp (EVar "stmtsOf") (EVar "rhs"))))))))
(DTypeSig false "bindTo" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "DoStmt")))))
(DFunDef false "bindTo" ((PVar "p") (PVar "rhs")) (EListLit (EApp (EApp (EVar "DoBind") (EVar "p")) (EVar "rhs"))))
(DTypeSig false "exprStmtFor" (TyFun (TyCon "Int") (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DoStmt")))))))
(DFunDef false "exprStmtFor" ((PVar "startPos") (PVar "e") (PCon "TEqual")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "rhs")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "assignFromLhs") (EVar "startPos")) (EVar "e")) (EVar "rhs"))) (ELam ((PVar "s")) (EApp (EMethodRef "deferPure") (EListLit (EVar "s"))))))))))
(DFunDef false "exprStmtFor" (PWild (PVar "e") PWild) (EApp (EMethodRef "deferPure") (EListLit (EApp (EVar "DoExpr") (EVar "e")))))
(DTypeSig false "bindStmts" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "DoStmt"))))))
(DFunDef false "bindStmts" ((PVar "lhs")) (EMatch (EApp (EVar "stripLoc") (EVar "lhs")) (arm (PCon "EAnnot" (PVar "inner") (PVar "ty")) () (EApp (EApp (EVar "bindAnnot") (EVar "inner")) (EVar "ty"))) (arm PWild () (EApp (EApp (EMethodRef "map") (EVar "bindTo")) (EApp (EVar "exprToPat") (EVar "lhs"))))))
(DTypeSig false "bindAnnot" (TyFun (TyCon "Expr") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "DoStmt")))))))
(DFunDef false "bindAnnot" ((PVar "inner") (PVar "ty")) (EMatch (EApp (EVar "punLabel") (EVar "inner")) (arm (PCon "Some" (PTuple (PVar "x") (PVar "loc"))) ((GBool (EApp (EVar "not") (EBinOp "||" (EBinOp "==" (EVar "x") (ELit (LString "_"))) (EApp (EVar "isCtorName") (EVar "x")))))) (EApp (EVar "Some") (ELam ((PVar "rhs")) (EListLit (EApp (EApp (EVar "DoBind") (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "unplaced")) (EVar "noBinderId"))) (EVar "rhs")) (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "False")) (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "loc")) (EVar "noBinderId"))) (EApp (EApp (EVar "EAnnot") (EApp (EVar "EVar") (EVar "x"))) (EVar "ty"))) (EVar "noDeclLoc")))))) (arm PWild () (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EVar "bindTo") (EApp (EApp (EVar "PAnn") (EVar "p")) (EVar "ty"))))) (EApp (EVar "exprToPat") (EVar "inner"))))))
(DTypeSig false "assignFromLhs" (TyFun (TyCon "Int") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "DoStmt"))))))
(DFunDef false "assignFromLhs" ((PVar "startPos") (PVar "lhs") (PVar "rhs")) (EMatch (EApp (EVar "flattenFieldPath") (EVar "lhs")) (arm (PCon "Some" (PTuple (PVar "x") (PList))) () (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "DoAssign") (EVar "x")) (EVar "rhs")))) (arm (PCon "Some" (PTuple (PVar "x") (PVar "fs"))) () (EApp (EApp (EVar "fatalAtP") (EApp (EApp (EVar "fieldAssignRemovedMsg") (EVar "x")) (EVar "fs"))) (EVar "startPos"))) (arm (PCon "None") () (EApp (EVar "failP") (ELit (LString "only a name stands left of `=` in a block; write `let x = ...`, or `let f x = ...` for a function"))))))
(DTypeSig false "fieldAssignRemovedMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "fieldAssignRemovedMsg" ((PVar "x") (PVar "fs")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EBinOp "::" (EVar "x") (EVar "fs")))) (DoExpr (EIf (EApp (EVar "isCtorName") (EVar "x")) (EBinOp "++" (EBinOp "++" (ELit (LString "field assignment `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " = e` has been removed; bindings are immutable, so bind the new value to a new name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "field assignment `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " = e` has been removed; build an updated record instead, `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "recordUpdateText") (EVar "x")) (EVar "fs")))) (ELit (LString "`")))))))
(DTypeSig false "recordUpdateText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "recordUpdateText" (PWild (PList)) (ELit (LString "e")))
(DFunDef false "recordUpdateText" ((PVar "base") (PList (PVar "f"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "{ ")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " = e }"))))
(DFunDef false "recordUpdateText" ((PVar "base") (PCons (PVar "f") (PVar "fs"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "recordUpdateText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "")))) (EVar "fs"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "{ ")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "inner"))) (ELit (LString " }"))))))
(DTypeSig false "flattenFieldPath" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "flattenFieldPath" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "flattenFieldPath") (EVar "e")))
(DFunDef false "flattenFieldPath" ((PCon "EVar" (PVar "x"))) (EApp (EVar "Some") (ETuple (EVar "x") (EListLit))))
(DFunDef false "flattenFieldPath" ((PCon "EFieldAccess" (PVar "inner") (PVar "f") PWild)) (EApp (EApp (EVar "fieldPathExtend") (EApp (EVar "flattenFieldPath") (EVar "inner"))) (EVar "f")))
(DFunDef false "flattenFieldPath" ((POr (PCon "ELit" PWild) (PCon "EApp" PWild PWild) (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EAnnot" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EVar "None"))
(DTypeSig false "fieldPathExtend" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "fieldPathExtend" ((PCon "Some" (PTuple (PVar "x") (PVar "fs"))) (PVar "f")) (EApp (EVar "Some") (ETuple (EVar "x") (EBinOp "++" (EVar "fs") (EListLit (EVar "f"))))))
(DFunDef false "fieldPathExtend" ((PCon "None") PWild) (EVar "None"))
