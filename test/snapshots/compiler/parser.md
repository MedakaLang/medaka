# META
source_lines=6348
stages=DESUGAR,MARK
# SOURCE
import frontend.parse_locate.{locateOffset, locateTokenDiagnostic}
import frontend.parse_hints.{
  prescanDiagnostic, matchContinuationHint, rawLiteralAfterDot,
  rawStringEndedEarly, letMutRemovedMsg, isLineEndTok, isBracketOpenTok,
  isBracketCloseTok
}
import frontend.parse_foreign.{foreignSyntax, recordNeedsCtorMsg}
import frontend.parse_engine.{
  PR(..), PFail(..), ParserE(..), Parser, ParseContext, ParseMark,
  ParseMode(..), newParseContext, newParseContextWith, newParseContextLines,
  runPWith, runP, contextTokens, contextOffsets, contextLineStarts,
  contextHasTab, contextP, getPos, peekTok, peekP, peek2P, peek3P, peek4P,
  advance, emit, expectTok, failP, fatalP, fatalProblemAtP, fatalAtP,
  failProblem, orElse as parseOrElse, orElseFrom, orElseFromMissed, many,
  sepBy1, sepThen, mark, rewind, locOfSpan, spanLoc, depthOf, withDepth,
  recordTrailingComma, recordUnitStart, forgetLatestUnitStart, contextCues,
  unexpectedTokenMsg, forgetDiscarded, discardedBeyond, reportedFailure,
  reportedFatal, noteDiscarded, renderFail
}
import frontend.parse_result.{
  ParsedSource, makeParsedSource, makeParseMetadata, parsedDecls,
  parsedPositions
}
-- Parse the lexer token array into declarations and expressions.
-- ParserE combinators handle grammar productions; binLevel uses the raw
-- representation to avoid per-level allocation in the operator ladder.
-- Syntax precedence and associativity are specified in docs/spec/SYNTAX.md.

export import frontend.parse_result.{
  ParseError(..), parseErrorDiagnostic, parseErrorLine, parseErrorCol,
  parseErrorMessage
}
import frontend.parse_diagnostic.{
  ParseDiagnostic,
  ParseDiagnosticKind(..),
  renderParseProblem,
}
import support.ordmap.{omEmpty, omHasKey, omInsert}
import support.source_index.{
  SourceIndex, indexSource, lineStartsOf, lineStartsOfChars
}
import support.stage_count.{stageBump}
import frontend.ast.{
  guardMiss,
  holdsPlace,
  writtenLoc,
  placedPat,
  OpPlace(..),
  TyConOrigin(..),
  noBinderId,
  unminted,
  negateLiteral,
  DeriveRef(..),
  Lit(..),
  Ty(..),
  EffAtomTy(..),
  EffParamTy(..),
  effAtomAt,
  effectDeclUnstamped,
  KindAnn(..),
  Constraint(..),
  Pat(..),
  RecPatField(..),
  Guard(..),
  Arm(..),
  DoStmt(..),
  InterpPart(..),
  GuardArm(..),
  FieldAssign(..),
  Section(..),
  FunClause(..),
  LetBind(..),
  Expr(..),
  Loc(..),
  noDeclLoc,
  UseMember(..),
  UsePath(..),
  useMemberOrigin,
  useMemberAlias,
  qualifiedLocal,
  tyConUnresolved,
  tyConBuiltin,
  dDataUnresolved,
  externDataUnresolved,
  kindAnnSource,
  kindAuthorityUnstamped,
  dTypeAliasUnresolved,
  dNewtypeUnresolved,
  dInterfaceUnresolved,
  setDataCtorLocs,
  setDeclNameLoc,
  dImplUnresolved,
  constraintUnresolved,
  superUnresolved,
  requireUnresolved,
  PropParam(..),
  MethodDefault(..),
  IfaceMethod(..),
  Super(..),
  Require(..),
  ImplMethod(..),
  DataVis(..),
  Field(..),
  ConPayload(..),
  Variant(..),
  Decl(..),
  ExternDecl(..),
  ExternBind(..),
  Attr(..),
  Route(..),
}
import frontend.lexer.{
  Token(..),
  LexedSource(..),
  lexSource,
  tokenize,
  tokenizeWithOffsetPairs,
  isThenTok,
}
export import frontend.parse_positions.{
  DeclPos(..), Positions(..), positionsDecls, positionsVariantLines,
  positionsLastContentLine, positionsChainLines, declPosLine, declPosEndLine,
  declPosNameLoc, declPosChildLocs
}
import frontend.parse_positions.{positionsFromSpans}
import support.source_index.{lineStartIndex}
import frontend.lex_token.{isDeferTok, isEofTok, isEqualTok, isCloseDelim}
import support.util.{reverseL, joinWith}
import list.{last}
import support.char.{isUpper}

located : Parser Expr -> Parser Expr
located p = defer
  s <- getPos
  e <- p
  q <- getPos
  loc <- spanLoc s q
  deferPure (ELoc loc e)

identNameP : Parser String
identNameP = defer
  t <- peekP
  identNameFor t

identNameFor : Token -> Parser String
identNameFor (TIdent x) = emit x
identNameFor _ = failP "expected an identifier"

-- Consume an OPTIONAL trailing comma that `sepBy1` left positioned at (a
-- trailing comma backtracks the failed element parse, leaving the parser AT the
-- comma).  Additive: a non-comma token is left untouched, so existing
-- (comma-free) input parses identically.  Insert between `sepBy1` and the
-- closing-delimiter `expectTok` to accept the trailing-comma-on-break form the
-- formatter emits.
optTrailingComma : Parser Unit
optTrailingComma = defer
  t <- peekP
  optTrailingCommaFor t

optTrailingCommaFor : Token -> Parser Unit
optTrailingCommaFor TComma = defer
  p <- getPos
  advance
  recordTrailingComma p
optTrailingCommaFor _ = deferPure ()

-- Like `optTrailingComma`, but a no-op for a single-element paren group — a
-- trailing comma after one element (`(x,)`) is NOT accepted, so `(x)` keeps its
-- "parenthesized x" meaning (no 1-tuple ambiguity).
optTrailingCommaTuple : List a -> Parser Unit
optTrailingCommaTuple [_] = deferPure ()
optTrailingCommaTuple _ = optTrailingComma

-- NB: recurse through a do-continuation (lazy), not by passing `skipNewlines`
-- as a strict argument — the latter forces the value while it's being defined
-- (a recursive-value init cycle → CamlinternalLazy.Undefined under strict eval).
skipNewlines : Parser Unit
skipNewlines = defer
  t <- peekP
  skipNlFor t

skipNlFor : Token -> Parser Unit
skipNlFor TNewline = defer
  advance
  skipNewlines
skipNlFor _ = deferPure ()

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

-- The place of the operator that is the next token.
operatorPlace : Parser OpPlace
operatorPlace = ParserE (ctx pos => POk (placeOfToken ctx pos) pos)

placeOfToken : ParseContext -> Int -> OpPlace
placeOfToken ctx pos = OpPlace (locOfSpan ctx pos (pos + 1)) unminted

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

-- expression type annotation `e : ty` (loosest level)
annotTail : Expr -> Parser Expr
annotTail e = defer
  expectTok TColon
  t <- annotTy
  deferPure (EAnnot e t)

-- `parseTy` for an expression's annotation.  A `=>` after the type begins a
-- constrained type, so `x : Int => body` reads `body` as a type, and the
-- failure that follows is reported with the lambda spelling added.  It shows
-- in one of three ways.  The body is no type: the annotation then ends before
-- the `=>`, as in `parseTy`, and the reworded failure is kept for the parse
-- that fails next.  The body fails inside a bracket, for good.  Or the body
-- begins like a type and stops at a token that follows no annotation.
annotTy : Parser Ty
annotTy = ParserE (ctx pos => match runPWith ctx parseTyFun pos
  POk lhs q => annotConstraint ctx pos lhs q (peekTok (contextTokens ctx) q)
  r => r)

annotConstraint : ParseContext -> Int -> Ty -> Int -> Token -> PR Ty
annotConstraint ctx start lhs q TFatArrow =
  let saved = mark ctx
  match runPWith ctx (constraintTail start lhs) q
    PErr f at =>
      rewind saved
      noteDiscarded ctx (annotatedParamFail f) at
      POk lhs q
    PFatal (FailExpect x t) at =>
      rewind saved
      let (said, far) = reportedFailure ctx (FailExpect x t) at
      PFatal (annotatedParamFail said) far
    PFatal (FailMsg msg) _ if msg == notContextMsg =>
      rewind saved
      PFatal (FailMsg (annotatedParamMsg (unexpectedTokenMsg TFatArrow))) q
    PFatal f at =>
      rewind saved
      PFatal f at
    POk t end => annotConstraintEnd t end (peekTok (contextTokens ctx) end)
annotConstraint _ _ lhs q _ = POk lhs q

annotConstraintEnd : Ty -> Int -> Token -> PR Ty
annotConstraintEnd t end next
  | followsNoAnnotation next =
    PFatal (FailMsg (annotatedParamMsg (unexpectedTokenMsg next))) end
  | otherwise = POk t end

-- An operator, a field access, a literal, or a `(` the type did not take as
-- an argument.  An annotation is the loosest expression, so what follows one
-- closes or separates it.  `*`, `<` and `>` are left out: a kind and an effect
-- row are written with them.
followsNoAnnotation : Token -> Bool
followsNoAnnotation (TPlus | TMinus | TSlash | TMod | TEqEq | TNeq | TLeq | TGeq | TAnd | TOr | TPlusPlus | TPipeRight | TDot) =
  True
followsNoAnnotation (TInt _ _ | TFloat _ | TString _ | TChar _ | TLParen) = True
followsNoAnnotation _ = False

annotatedParamFail : PFail -> PFail
annotatedParamFail f = FailMsg (annotatedParamMsg (renderFail f))

annotatedParamMsg : String -> String
annotatedParamMsg said =
  "\{said}. The `=>` after an annotation's type begins a constrained type, so what follows it is read as a type. To annotate a lambda's parameter, put the parameter in parentheses: `(x : T) => body`"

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

-- A lambda's parameters read as patterns.  A constructor name takes the atoms
-- after it as its arguments, as `exprToParams` divides an application.
lamParamPats : Parser (List Pat)
lamParamPats = defer
  first <- parsePat
  rest <- many parseParamPat
  deferPure (first :: rest)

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

-- convert a lambda LHS expression to a parameter-pattern list (mirrors the
-- reference expr_to_pats): a bare EApp spine is a multi-arg lambda (one pattern
-- per spine element), unless its head is a constructor name, which makes it a
-- single constructor pattern; anything else, an application in parentheses
-- included, is a single pattern.
exprToParams : Expr -> Option (List Pat)
exprToParams (EApp f x) = appToParams (EApp f x)
exprToParams e = map (p => [p]) (exprToPat e)

appToParams : Expr -> Option (List Pat)
appToParams app = paramsForHead (spineHead app) app

paramsForHead : Expr -> Expr -> Option (List Pat)
paramsForHead (EVar c) app = paramsForCtor c app
paramsForHead _ app = traverse exprToPat (spineList app)

paramsForCtor : String -> Expr -> Option (List Pat)
paramsForCtor c app
  | isCtorName c = map (p => [p]) (exprToPat app)
  | otherwise = traverse exprToPat (spineList app)

-- head of an EApp spine.  App nodes are un-wrapped (the app level builds bare
-- EApp), but the leaf head is ELoc-wrapped — strip it so callers can match the
-- raw `EVar`/etc. shape.  Only the one ELoc of the atom is stripped: what is left
-- under a second is in parentheses, where an application is a spine of its own and
-- a constructor name takes no argument from outside them.
spineHead : Expr -> Expr
spineHead (EApp f _) = spineHead f
spineHead e = stripLoc1 e

-- flatten an EApp spine into [head, arg1, arg2, …]
spineList : Expr -> List Expr
spineList e = spineOnto e []

spineOnto : Expr -> List Expr -> List Expr
spineOnto (EApp f x) acc = spineOnto f (x :: acc)
spineOnto e acc = e :: acc

exprToPat : Expr -> Option Pat
-- A name read as an expression keeps its token as the binder's.
exprToPat (ELoc loc (EVar x)) = Some (ctorOrVar loc x)
exprToPat (ELoc loc (EAsPat x sub)) =
  map (PAs x (nameAtStart x loc) noBinderId) (exprToPat sub)
exprToPat (ELoc loc e) = map (p => placedPat (headSpan p loc) p) (exprToPat e)
exprToPat (EVar x) = Some (ctorOrVar unplaced x)
exprToPat (ELit l) = Some (PLit l)
-- PLAN.md #11 §0.4: an integer in pattern (binding-LHS) position stays a
-- monomorphic `Int` pattern; only EXPRESSION-position integers go polymorphic.
exprToPat (ENumLit n _ _) = Some (PLit (LInt n))
exprToPat (EWideLit hi lo _ _) = Some (PLit (LU64 hi lo))
exprToPat (ETuple es) = map PTuple (traverse exprToPat es)
exprToPat (EListLit es) = map PList (traverse exprToPat es)
exprToPat (EBinOp "::" a b _) = map2 PCons (exprToPat a) (exprToPat b)
-- `(x :: _)` in a binding LHS: the `_` was eaten by the left-section rewrite
-- (parenResult/leftSectionOrExpr); recover it as a cons pattern (mirrors the
-- reference expr_to_pat's `SecLeft (a, "::")` case).
exprToPat (ESection (SecLeft a "::" _)) = map (p => PCons p PWild) (exprToPat a)
exprToPat (EAsPat x sub) = map (PAs x unplaced noBinderId) (exprToPat sub)
exprToPat (EOrPat es) = map orPatOf (traverse exprToPat es)
exprToPat (EApp f x) = appToPat (EApp f x)
exprToPat (EAnnot e t) = map (p => PAnn p t) (exprToPat e)
exprToPat (ERecordCreate c _ fs) =
  map (rs => PRec c OriginUnresolved rs False) (traverse fieldAssignToPat fs)
exprToPat (ESetLit c es) = setLitToPat c (punLabels es)
exprToPat (ELam _ _ | ELet _ _ _ _ _ | EMatch _ _ | EIf _ _ _ | EBinOp _ _ _ _ | EUnOp _ _ _ | EInfix _ _ _ | EFieldAccess _ _ _ | EArrayLit _ | ERangeList _ _ _ | ERangeArray _ _ _ | ESlice _ _ _ _ | ELetGroup _ _ | ESection _ | EIndex _ _ | EHeadAnnot _ _ | EBlock _ | EDo _ _ | EStringInterp _ | EGuards _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _ | EMapLit _ _ | EMethodRef _ | EDictApp _ | EVarAt _ _ | ERef _ _ | EMethodAt _ _ _ | EDictAt _ _ _ | EDoOrigin _ _) =
  None

-- the position of a name the parse read without one.
unplaced : Loc
unplaced = Loc "" 0 0 0 0

-- the span of [name] where [loc] starts; [loc] when it is no span of the source.
nameAtStart : String -> Loc -> Loc
nameAtStart name (loc@(Loc file line col _ _)) = match writtenLoc loc
  None => loc
  Some _ => Loc file line col line (col + stringLength name)

-- `C { a, b }` and `C {}` are parsed as set literals; as a pattern they are a pun record
-- and an empty record pattern (a constructor test). A non-name item is not a record pattern.
setLitToPat : String -> Option (List (String, Loc)) -> Option Pat
setLitToPat c (Some ns) = Some (PRec c OriginUnresolved (map punField ns) False)
setLitToPat _ _ = None

punLabels : List Expr -> Option (List (String, Loc))
punLabels [] = Some []
punLabels (e :: es) = match (punLabel e, punLabels es)
  (Some x, Some xs) => Some (x :: xs)
  _ => None

punLabel : Expr -> Option (String, Loc)
punLabel (ELoc loc (EVar x)) = Some (x, loc)
punLabel (ELoc _ e) = punLabel e
punLabel (EVar x) = Some (x, unplaced)
punLabel _ = None

punField : (String, Loc) -> RecPatField
punField (n, loc) = RecPatField n loc noBinderId None

-- A pun `{ k }` reaches here as `k = k`; both forms bind `k`, so it maps to the pun field.
fieldAssignToPat : FieldAssign -> Option RecPatField
fieldAssignToPat (FieldAssign n e) = recPatFieldOf n e

recPatFieldOf : String -> Expr -> Option RecPatField
recPatFieldOf n e = match punLabel e
  Some (m, loc) if n == m => Some (punField (n, loc))
  _ => map (p => RecPatField n unplaced noBinderId (Some p)) (exprToPat e)

-- Alternatives joined into one pattern; nested or-patterns are flattened so a
-- POr never sits directly inside a POr.
orPatOf : List Pat -> Pat
orPatOf [p] = p
orPatOf ps = POr (flatMap orAlts ps)

orAlts : Pat -> List Pat
orAlts (POr qs) = qs
orAlts (PLoc _ (POr qs)) = qs
orAlts p = [p]

ctorOrVar : Loc -> String -> Pat
ctorOrVar loc x
  | x == "_" = placedPat loc PWild
  | isCtorName x = placedPat loc (PCon x OriginUnresolved [])
  | otherwise = PVar x loc noBinderId

-- constructor-application pattern: the spine head must be uppercase
appToPat : Expr -> Option Pat
appToPat app = appToPatH (spineHead app) (spineList app)

appToPatH : Expr -> List Expr -> Option Pat
appToPatH (EVar c) spine = appToPatCtor c spine
appToPatH _ _ = None

appToPatCtor : String -> List Expr -> Option Pat
appToPatCtor c spine
  | isCtorName c =
    map
      (args => placedPat (spineHeadLoc spine) (PCon c OriginUnresolved args))
      (traverse exprToPat (dropFirst spine))
  | otherwise = None

spineHeadLoc : List Expr -> Loc
spineHeadLoc ((ELoc loc _) :: _) = loc
spineHeadLoc _ = unplaced

dropFirst : List a -> List a
dropFirst [] = []
dropFirst (_ :: xs) = xs

isCtorName : String -> Bool
isCtorName s = isCtorChars (stringToChars s)

isCtorChars : Array Char -> Bool
isCtorChars cs
  | arrayLength cs == 0 = False
  | otherwise = isUpper (arrayGetUnsafe 0 cs)

-- Peel transparent ELoc wrappers to expose the underlying expr shape.  Mirrors
-- parser.mly's local strip (used before expr_to_pat/section detection): the
-- binding-LHS→pattern conversions and section recovery match on the raw node
-- kind, so they must see through the ELoc the atom level now puts on leaves.
stripLoc : Expr -> Expr
stripLoc (ELoc _ e) = stripLoc e
stripLoc e = e

-- #164: a BOUNDED (single-layer) variant of `stripLoc`, for the one call site
-- (`leftSectionOrExpr`) that would otherwise pay for the full recursive unwind at every
-- paren-nesting level.  `parseAtom = located parseAtomRaw` wraps EVERY atom
-- production in exactly one fresh `ELoc`, including a parenthesised expr read
-- back as an atom by its enclosing parens — so at nesting level k the content
-- handed to `leftSectionOrExpr` already carries k accumulated `ELoc` layers,
-- and the full `stripLoc` walked all k of them, on EVERY one of the N levels:
-- O(N) work summed N times = O(N^2) (confirmed by perf: 44% self-time here).
--
-- A single-layer strip is sufficient here and nowhere else needs to change: an
-- `EBinOp` node is NEVER itself wrapped in `ELoc` (binop levels stay unwrapped
-- — see the comment on `parseAtom` below), so the only way `stripLoc1`'s single
-- peel could miss a genuine left-section is if a real `EBinOp op lhs (EVar
-- "_")` sat under 2+ ELoc layers here. It cannot: the FIRST paren level that
-- ever sees that raw `EBinOp` directly (unwrapped, e.g. literally `(e op _)`)
-- already runs `leftSectionOrExpr` on it right then and converts it to
-- `ESection` before any further `ELoc` wrapping is ever applied — so a plain
-- `EBinOp` can never survive to be re-discovered two-or-more parens further
-- out. (Multiple PLAIN paren layers around a non-section value, e.g.
-- `((((1))))`, is exactly the pathological case this fixes: one strip reveals
-- another `ELoc`, correctly falls through to "not a section" every time,
-- without walking the rest of the stack.)
stripLoc1 : Expr -> Expr
stripLoc1 (ELoc _ e) = e
stripLoc1 e = e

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

-- ── The 2^62 int literal: legal only under a unary `-` (#171) ───────────────
-- `Int` is 63-bit (`word = (n << 1) | 1`), spanning [-2^62, 2^62-1].  The lexer
-- sees only unsigned digits — the `-` is a separate token — so its magnitude
-- guard (`intLitOverflows`) must admit 2^62 to keep the minimum -2^62 writable,
-- and `parseIntFrom` spells that magnitude as `intMinBound` on the spot.  The
-- SIGN only exists here, in the parser, so this is the only place the remaining
-- asymmetry can be resolved: 2^62 is in range as a negative and out of range as
-- a positive.  C, Rust and Haskell all carry the same INT_MIN literal asymmetry.
--
-- A `TInt` carrying exactly `intMinBound` can ONLY have come from the digit
-- string 2^62 (every admissible smaller magnitude parses non-negative), so the
-- value is an exact discriminator and needs no extra token.  In a PATTERN the
-- positive 2^62 is rejected (`intLitTooBigMsg`); in an EXPRESSION it is the wide
-- literal it spells (`intMinAsWide`), which only a `U64` accepts, so at `Int` the
-- typechecker rejects it with the same text.  The negation sites consume the token
-- themselves and keep the value as-is (`negateLiteral` leaves `intMinBound`
-- fixed), which is the wanted number.  Rejection is FATAL: an enclosing
-- `many (appArg …)` would otherwise swallow a recoverable failure and the user
-- would get "unexpected INT" instead.
--
-- Written as arithmetic rather than as the literal `-4611686018427387904` so
-- that the constant does not depend on the very rule it defines.
intMinLit : Int
intMinLit = 0 - 4611686018427387903 - 1

isIntMinLit : Int -> Bool
isIntMinLit n = n == intMinLit

intLitTooBigMsg : ParseDiagnosticKind
intLitTooBigMsg = PositiveIntOverflow

-- A literal above 2^62 (`TWideInt`) is a `U64` or `I64` literal or nothing: no
-- sign makes it fit `Int`, and a literal PATTERN is typed `Int`/`U8`/`U16`/`U32`/
-- `I32` only (INTEGER-TYPES-DESIGN §3.2 item 5; `U64` and `I64` patterns are not
-- built). A negated one is an ordinary `-`
-- applied to it, which the typechecker accepts only at `I64`.
widePatMsg : String -> ParseDiagnosticKind
widePatMsg lx = WidePattern lx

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

-- `parseOrElse asForm plain` for an [asForm] that opens with `identNameP` and
-- `expectTok TAsAt` and changes nothing before them.  Unless an identifier and
-- `@` are next it fails at one of the two, and [plain] is run without it.
asAtOrElse : Parser a -> Parser a -> ParseContext -> Int -> PR a
asAtOrElse asForm plain ctx pos =
  let toks = contextTokens ctx
  match peekTok toks pos
    TIdent _ => match peekTok toks (pos + 1)
      TAsAt => runPWith ctx (parseOrElse asForm plain) pos
      next => orElseFromMissed next TAsAt plain ctx pos
    _ => orElseFrom plain ctx pos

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
applyAll head [] = head
applyAll head (a :: rest) = applyAll (EApp head a) rest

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

aliasAdvice : String -> String -> String
aliasAdvice m n =
  "if `\{m}` is a module, name what it exports through a capitalised alias: `import \{m} as M`, then `M.\{n}`"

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

-- #77: bound recursion depth so a pathologically deep input fails with a
-- clean, located diagnostic instead of exhausting the native call stack (a
-- hang or a SEGFAULT/exit 134). `parseAtom` (below) is the single shared
-- re-entry point for EVERY recursive expression form — parenthesised/tuple
-- exprs, list literals, if/let/match/do, and (through the operand ladder)
-- nested application — so bounding depth here bounds all of them, whichever
-- bracket or keyword does the nesting. Also shared by `parsePatAtom`
-- and `parseTyAtom`'s own wrappers below, closing the pattern- and
-- type-grammar gaps the end-of-sprint review found; an expr-only input still
-- only ever increments here, so `parseAtom`'s own boundary does not move.
-- Comfortably above any depth a hand-written or generated program plausibly
-- needs (this repo's own deepest perf-corpus shape nests a few thousand
-- levels) while staying well inside the 256MB GC-worker stack every `medaka`
-- invocation runs on (AGENTS.md [B-ENV]).
maxNestDepth : Int
maxNestDepth = 20000

nestTooDeepMsg : String
nestTooDeepMsg =
  "expression nesting too deep (limit \{intToString maxNestDepth}); split this expression into named intermediate bindings"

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

-- A parameter list or a pattern stopped by [t], where [expected] was due.
noPatternHere : String -> Token -> Parser a
noPatternHere _ TLBrace = failP recordParamMsg
noPatternHere expected _ = failP expected

recordParamMsg : String
recordParamMsg =
  "a record pattern names its constructor, in parentheses when it is a parameter: `f (Point { x, y }) = …`"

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
  POk pat q => runPWith ctx (parseArmRest pos pat) q
  PFatal f q => PFatal f q
  PErr _ _ =>
    let hint =
      if contextHasTab ctx then
        None
      else
        matchContinuationHint
          (contextTokens ctx)
          (contextOffsets ctx)
          (contextLineStarts ctx)
          matchPos
          pos
    let kind = match peekTok (contextTokens ctx) pos
      TLBrace => GenericParse recordNeedsCtorMsg
      _ => optionOr ExpectedMatchArm hint
    PFatal (FailProblem kind) pos)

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

-- A match-arm pattern: alternatives `p | q | ...` joined by a bare `|`.  A `|`
-- followed by something that is not a pattern ending the alternative (`=>`,
-- `if`, another `|`) is the Haskell guard habit (`pat | cond => ...`) and
-- keeps the targeted `if` message; it is committed (`barSteer`) so the steer
-- survives `armsLoop`'s backtracking (#591).
parseArmPat : Parser Pat
parseArmPat = ParserE (ctx pos =>
  placedAt
    ctx
    pos
    (runPWith
      ctx
      (defer
        p <- parsePat
        t <- peekP
        armPatAlts [p] t)
      pos))

armPatAlts : List Pat -> Token -> Parser Pat
armPatAlts acc TPipe = barSteer (defer
  advance
  q <- parsePat
  t <- peekP
  armAltEnd (q :: acc) t)
armPatAlts acc _ = deferPure (orPatOf (reverseL acc))

armAltEnd : List Pat -> Token -> Parser Pat
armAltEnd acc TPipe = armPatAlts acc TPipe
armAltEnd acc TFatArrow = armPatAlts acc TFatArrow
armAltEnd acc TIf = armPatAlts acc TIf
armAltEnd _ _ = failP "expected `=>` after the alternative"

-- A recoverable failure after a `|` becomes the committed steer, positioned at
-- the `|` so the diagnostic and its `if` fix land on it.  A `|` that ends its
-- line is an or-pattern wrapped onto the next line (the layout opens a block
-- there), not a guard, so that steer carries no `if` fix.
barSteer : Parser a -> Parser a
barSteer p = ParserE (ctx pos => match runPWith ctx p pos
  PErr _ _ => PFatal (FailProblem (barSteerKind (runPWith ctx peek2P pos))) pos
  r => r)

barSteerKind : PR Token -> ParseDiagnosticKind
barSteerKind (POk TIndent _) = MatchGuardBarWrapped
barSteerKind _ = MatchGuardBar

-- ── Patterns ────────────────────────────────────────────────────────────
-- A full pattern is a cons-pattern; the as-pattern `x@p` is a cons HEAD, so `@`
-- binds tighter than `::` (see parsePatCons/parseAsPat below).  AS_AT is the
-- lexer's `@`-adjacent-to-ident token; if it doesn't follow, parseOrElse backtracks.
parsePat : Parser Pat
parsePat = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      parsePatCons)
    pos)

-- `@` binds TIGHTER than `::`: `t@(A _)::rest` is `PCons (PAs t (A _)) rest`,
-- not `PAs t (PCons (A _) rest)` (#812).  So the as-pattern is parsed as a cons
-- HEAD (below), and its sub-pattern is a `parsePatApp` — an application/atom that
-- does NOT swallow a following `::` tail.
parseAsPat : Parser Pat
parseAsPat = defer
  ctx <- contextP
  s <- getPos
  x <- identNameP
  q <- getPos
  expectTok TAsAt
  sub <- parsePatApp
  deferPure (PAs x (locOfSpan ctx s q) noBinderId sub)

parsePatCons : Parser Pat
parsePatCons = ParserE (ctx pos =>
  placedAt
    ctx
    pos
    (runPWith
      ctx
      (defer
        p <- parseOrElse parseAsPat parsePatApp
        parseOrElse (patConsTail p) (deferPure p))
      pos))

-- The pattern read from [pos] with its place (`PLoc`), unless it has one.
placedAt : ParseContext -> Int -> PR Pat -> PR Pat
placedAt ctx pos (POk p q)
  | not (holdsPlace p) = POk (placedPat (headSpan p (locOfSpan ctx pos q)) p) q
placedAt _ _ r = r

-- The span of a constructor's name where [span] starts, or [span] of any other pattern.
headSpan : Pat -> Loc -> Loc
headSpan (PCon c _ _ | PRec c _ _ _) span = nameAtStart c span
headSpan _ span = span

patConsTail : Pat -> Parser Pat
patConsTail p = defer
  expectTok TCons
  q <- parsePatCons
  deferPure (PCons p q)

parsePatApp : Parser Pat
parsePatApp = ParserE (ctx pos =>
  placedAt
    ctx
    pos
    (runPWith
      ctx
      (defer
        t <- peekP
        patAppFor t)
      pos))

patAppFor : Token -> Parser Pat
patAppFor (TUpper c) = defer
  advance
  n <- upperQualTail c
  t <- peekP
  upperPatRest n t
patAppFor _ = parsePatAtom

-- after an uppercase ctor in pattern position: a record pattern `C { … }`,
-- else a constructor application `C p…`
upperPatRest : String -> Token -> Parser Pat
upperPatRest c TLBrace = recordPat c
upperPatRest c _ = defer
  args <- many parsePatAtom
  deferPure (PCon c OriginUnresolved args)

-- record pattern: `C { field, field = pat, … }` with an optional `...` rest
recordPat : String -> Parser Pat
recordPat c = defer
  expectTok TLBrace
  fr <- recordPatFields
  expectTok TRBrace
  deferPure (mkRec c fr)

mkRec : String -> (List RecPatField, Bool) -> Pat
mkRec c (fields, rest) = PRec c OriginUnresolved fields rest

recordPatFields : Parser (List RecPatField, Bool)
recordPatFields = defer
  t <- peekP
  recordPatFieldsFor t

recordPatFieldsFor : Token -> Parser (List RecPatField, Bool)
recordPatFieldsFor TEllipsis = defer
  advance
  deferPure ([], True)
-- trailing comma: a `}` directly after a comma closes the field list (also
-- accepts an empty `C {}` record pattern, which is harmless and additive)
recordPatFieldsFor TRBrace = deferPure ([], False)
recordPatFieldsFor _ = defer
  f <- recordPatField
  t <- peekP
  recordPatFieldsRest f t

recordPatFieldsRest : RecPatField -> Token -> Parser (List RecPatField, Bool)
recordPatFieldsRest f TComma = defer
  advance
  fr <- recordPatFields
  deferPure (consField f fr)
recordPatFieldsRest f _ = deferPure ([f], False)

consField : RecPatField -> (List RecPatField, Bool) -> (List RecPatField, Bool)
consField f (fs, rest) = (f :: fs, rest)

recordPatField : Parser RecPatField
recordPatField = defer
  ctx <- contextP
  s <- getPos
  name <- identNameP
  t <- peekP
  recordPatFieldRest name (locOfSpan ctx s (s + 1)) t

recordPatFieldRest : String -> Loc -> Token -> Parser RecPatField
recordPatFieldRest name nameLoc TEqual = defer
  advance
  p <- parsePatAlts
  deferPure (RecPatField name nameLoc noBinderId (Some p))
recordPatFieldRest name nameLoc _ =
  deferPure (RecPatField name nameLoc noBinderId None)

-- A reserved keyword sitting where a pattern-variable / identifier is expected is
-- ALWAYS an error — no keyword starts a legal pattern — and the generic "expected
-- pattern" (or a downstream layout/`: or =` complaint, once `many`/`parseOrElse` has
-- swallowed the recoverable failure) hides the real cause: the NAME is reserved.
-- `reservedIdentKeyword` returns the SOURCE SPELLING of any lowercase-lexeme
-- keyword token (the full `keywordOrIdent` table in lex_scan.mdk — the identifiers a
-- user would plausibly try as a name), or None for a structural token (`=`, `(`,
-- `,`, …) whose presence is the ordinary end-of-pattern signal that MUST stay a
-- recoverable `failP` so `many parseParamPat` / list-cons parsing terminates.
-- `mut`/`function`/`with` are listed for a complete enumeration of the table but
-- never reach this arm on the loader/user-facing path (`parseResult`/
-- `parseLocatedResult`): a pre-grammar token scan —`letMutRemovedMsg` etc.,
-- ~parser.mdk:4108— preempts them there. The narrower internal `parse`/
-- `parseLocated` entry (self-typecheck tool) runs no such scan, so the arm can
-- fire for them — harmless, since none is ever a legal identifier under any
-- channel. (`record` is NOT in this table any more: it is an ordinary
-- identifier, #62 — see `keywordOrIdent` in lex_scan.mdk for why it was freed and
-- `mut`/`function` were not.)
-- ⚠️ `let`/`if`/`then`/`else`/`rec` are DELIBERATELY absent (→ None → recoverable
-- "expected pattern"): `if` legitimately follows a pattern as a match-arm GUARD
-- (`pat if cond => body`) and `rec` legitimately follows `let` (`let rec go = …`),
-- so `many parsePatAtom` / the let-binder path MUST stay recoverable at them (a
-- fatal here miscompiles the compiler's own guarded arms and every `let rec`).
-- They are still RESERVED — you cannot bind one — so the diagnostic for the
-- unambiguous case is produced POSITIONALLY instead, by the `phCtxKw` rule of
-- `prescanLineStart` (#935), which reuses `ReservedKeyword` so the same
-- `P-RESERVED-KEYWORD` code and `append _` fix reach the user.
reservedIdentKeyword : Token -> Option String
reservedIdentKeyword TWith = Some "with"
reservedIdentKeyword TMut = Some "mut"
reservedIdentKeyword TIn = Some "in"
reservedIdentKeyword TMatch = Some "match"
reservedIdentKeyword TData = Some "data"
reservedIdentKeyword TInterface = Some "interface"
reservedIdentKeyword TDefault = Some "default"
reservedIdentKeyword TImpl = Some "impl"
reservedIdentKeyword TImport = Some "import"
reservedIdentKeyword TExport = Some "export"
reservedIdentKeyword TPublic = Some "public"
reservedIdentKeyword TWhere = Some "where"
reservedIdentKeyword TOf = Some "of"
reservedIdentKeyword TDo = Some "do"
reservedIdentKeyword TDefer = Some "defer"
reservedIdentKeyword TAs = Some "as"
reservedIdentKeyword TExtern = Some "extern"
reservedIdentKeyword TRequires = Some "requires"
reservedIdentKeyword TDeriving = Some "deriving"
reservedIdentKeyword TType = Some "type"
reservedIdentKeyword TNewtype = Some "newtype"
reservedIdentKeyword TProp = Some "prop"
reservedIdentKeyword TTest = Some "test"
reservedIdentKeyword TBench = Some "bench"
reservedIdentKeyword TEffect = Some "effect"
reservedIdentKeyword TFunction = Some "function"
reservedIdentKeyword _ = None

reservedKeywordMsg : String -> ParseDiagnosticKind
reservedKeywordMsg name = ReservedKeyword name

-- Committed (`fatalP`) so the message reaches the user through the enclosing
-- `many`/`parseOrElse` (which discard a recoverable `PErr`) — the same channel
-- `intLitTooBigMsg` uses.  A structural token stays a recoverable `failP`.
reservedOrPatFail : Token -> Parser Pat
reservedOrPatFail t = match reservedIdentKeyword t
  Some name => fatalP (reservedKeywordMsg name)
  None => noPatternHere "expected a pattern" t

-- Shares the invocation depth/`maxNestDepth` with `parseAtom` above — a
-- pattern's own recursive re-entry (`parsePatParen`/`parsePatList` calling back
-- into `parsePat` -> ... -> `parsePatAtom`) was NOT reached by the expression
-- cap, so pathologically deep pattern nesting (e.g. `((((...(x)...))))` in a
-- `match` arm) still exhausted the native stack with an unlocated exit 134.
-- One counter shared across expr/pattern/type mirrors how a single adversarial
-- input can nest through more than one grammar at once, and does not move
-- `parseAtom`'s own already-verified boundary: an expr-only input still only
-- ever increments at `parseAtom`.
parsePatAtom : Parser Pat
parsePatAtom = ParserE (ctx pos =>
  placedAt
    ctx
    pos
    (runPWith
      ctx
      (withDepth maxNestDepth (FailMsg nestTooDeepMsg) parsePatAtomRaw)
      pos))

parsePatAtomRaw : Parser Pat
parsePatAtomRaw = defer
  ctx <- contextP
  t <- peekP
  match t
    TIdent x => defer
      s <- getPos
      advance
      deferPure (PVar x (locOfSpan ctx s (s + 1)) noBinderId)
    TUnderscore => emit PWild
    TInt n _ if isIntMinLit n => fatalP intLitTooBigMsg
    TInt n _ => intPatRest (LInt n)
    TWideInt _ _ lx => fatalP (widePatMsg lx)
    TMinus => negIntPat
    TMinusTight => negIntPat
    TFloat f => emit (PLit (LFloat f))
    TString s => emit (PLit (LString s))
    TChar s => charPatRest (LChar s)
    TByte n => bytePatRest (LByte n)
    TUpper c => defer
      advance
      n <- upperQualTail c
      t2 <- peekP
      upperAtomRest n t2
    TLParen => parsePatParen
    TLBracket => parsePatList
    _ => reservedOrPatFail t

-- atom-level uppercase: a record pattern `C { … }` or a bare nullary ctor `C`
-- (an *applied* ctor `C p…` needs parens at atom level, like the OCaml grammar).
upperAtomRest : String -> Token -> Parser Pat
upperAtomRest c TLBrace = recordPat c
upperAtomRest c _ = deferPure (PCon c OriginUnresolved [])

-- A function-definition parameter: a pat_atom, plus the `@` as-pattern
-- (`x@atom`).  `parseOrElse` backtracks, so a plain-ident / non-`@` param falls
-- through to parsePatAtom.
parseParamPat : Parser Pat
parseParamPat =
  ParserE (ctx pos => asAtOrElse parseParamAsPat parsePatAtom ctx pos)

parseParamAsPat : Parser Pat
parseParamAsPat = defer
  ctx <- contextP
  s <- getPos
  x <- identNameP
  q <- getPos
  expectTok TAsAt
  sub <- parsePatAtom
  deferPure (PAs x (locOfSpan ctx s q) noBinderId sub)

-- an int literal pattern, or a range pattern `lo..hi` / `lo..=hi`
intPatRest : Lit -> Parser Pat
intPatRest lo = litPatRest intBound lo

-- a negative int literal pattern `-N`, or a negative-bound range `-N..hi`
-- Mirrors OCaml grammar: only `MINUS INT` followed by `..` or `..=` is valid;
-- a bare `-1` literal pattern is not accepted (consistent with OCaml parser).
negIntPat : Parser Pat
negIntPat = defer
  advance
  t <- peekP
  match t
    TInt n _ => negIntRng (LInt (negateLiteral n))
    _ => failP "expected an integer after `-`"
-- consume MINUS

-- After parsing MINUS INT, require a `..` or `..=` (range is mandatory).
negIntRng : Lit -> Parser Pat
negIntRng lo = defer
  advance
  t <- peekP
  match t
    TDotDot => defer
      advance
      hi <- intBound
      deferPure (PRng lo hi False)
    TDotDotEq => defer
      advance
      hi <- intBound
      deferPure (PRng lo hi True)
    _ => failP "expected `..` or `..=` after the range bound"
-- consume INT

charPatRest : Lit -> Parser Pat
charPatRest lo = litPatRest charBound lo

bytePatRest : Lit -> Parser Pat
bytePatRest lo = litPatRest byteBound lo

-- a literal pattern of one kind, or a range whose upper bound parses with [bound]
litPatRest : Parser Lit -> Lit -> Parser Pat
litPatRest bound lo = defer
  advance
  t <- peekP
  rngPatRest lo bound t

rngPatRest : Lit -> Parser Lit -> Token -> Parser Pat
rngPatRest lo bound TDotDot = defer
  advance
  hi <- bound
  deferPure (PRng lo hi False)
rngPatRest lo bound TDotDotEq = defer
  advance
  hi <- bound
  deferPure (PRng lo hi True)
rngPatRest lo _ _ = deferPure (PLit lo)

intBound : Parser Lit
intBound = defer
  t <- peekP
  intBoundFor t

intBoundFor : Token -> Parser Lit
intBoundFor (TInt n _)
  | isIntMinLit n = fatalP intLitTooBigMsg
intBoundFor (TInt n _) = emit (LInt n)
intBoundFor (TWideInt _ _ lx) = fatalP (widePatMsg lx)
intBoundFor TMinus = defer
  advance
  t <- peekP
  match t
    TInt n _ => emit (LInt (negateLiteral n))
    _ => failP "expected an integer after `-` in the range bound"
intBoundFor TMinusTight = defer
  advance
  t <- peekP
  match t
    TInt n _ => emit (LInt (negateLiteral n))
    _ => failP "expected an integer after `-` in the range bound"
intBoundFor (TByte _) = fatalP (GenericParse mixedByteBoundMsg)
intBoundFor _ = failP "expected an integer range bound"

charBound : Parser Lit
charBound = defer
  t <- peekP
  charBoundFor t

byteBound : Parser Lit
byteBound = defer
  t <- peekP
  byteBoundFor t

byteBoundFor : Token -> Parser Lit
byteBoundFor (TByte n) = emit (LByte n)
byteBoundFor (TInt _ _) = fatalP (GenericParse mixedByteBoundMsg)
byteBoundFor (TChar _) = fatalP (GenericParse mixedByteBoundMsg)
byteBoundFor _ = failP "expected a byte range bound"

mixedByteBoundMsg : String
mixedByteBoundMsg =
  "a range pattern cannot mix a byte literal bound with an integer or character bound; write both bounds as byte literals (`b'a'..=b'z'`) or neither"

charBoundFor : Token -> Parser Lit
charBoundFor (TChar s) = emit (LChar s)
charBoundFor (TByte _) = fatalP (GenericParse mixedByteBoundMsg)
charBoundFor _ = failP "expected a character range bound"

tuplePatOrSingle : List Pat -> Pat
tuplePatOrSingle [p] = p
tuplePatOrSingle ps = PTuple ps

parsePatParen : Parser Pat
parsePatParen = defer
  expectTok TLParen
  t <- peekP
  patParenFor t

patParenFor : Token -> Parser Pat
patParenFor TRParen = emit (PLit LUnit)
patParenFor _ = defer
  ps <- sepBy1 parsePatAlts (expectTok TComma)
  optTrailingCommaTuple ps
  expectTok TRParen
  deferPure (tuplePatOrSingle ps)

-- `p | q | ...` inside parentheses, a list pattern or a record pattern's field.
parsePatAlts : Parser Pat
parsePatAlts = ParserE (ctx pos =>
  placedAt
    ctx
    pos
    (runPWith
      ctx
      (defer
        p <- parsePat
        rest <- many patAlt
        deferPure (orPatOf (p :: rest)))
      pos))

patAlt : Parser Pat
patAlt = defer
  expectTok TPipe
  parsePat

parsePatList : Parser Pat
parsePatList = defer
  expectTok TLBracket
  t <- peekP
  patListFor t

patListFor : Token -> Parser Pat
patListFor TRBracket = emit (PList [])
patListFor _ = defer
  ps <- sepBy1 parsePatAlts (expectTok TComma)
  optTrailingComma
  expectTok TRBracket
  deferPure (PList ps)

-- ── Types ───────────────────────────────────────────────────────────────
-- a full type is a function/effect type, optionally prefixed by a constraint
-- list: `C a => ty`.  The constraint LHS is itself parsed as a ty_fun and
-- reinterpreted by `extractConstraints` below: a `TyApp` spine bottoming at a
-- `TyCon` head → `Constraint I args` at ANY arity; `TyTuple` → many.
-- ⚠️ It reads the WHOLE spine on purpose.  Matching only one level
-- (`TyApp (TyCon I) a`) silently dropped every >=2-arg constraint — `Ix a i` is
-- `TyApp (TyApp (TyCon Ix) a) i`, whose outer TyApp holds a TyApp, not a TyCon,
-- so it fell through to `_ = []` and the constraint vanished at exit 0 (#604).
parseTy : Parser Ty
parseTy = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      start <- getPos
      lhs <- parseTyFun
      parseOrElse (constraintTail start lhs) (deferPure lhs))
    pos)

constraintTail : Int -> Ty -> Parser Ty
constraintTail start lhs = defer
  expectTok TFatArrow
  t <- peekP
  indented <- tyArrowSkipLayout t
  rhs <- parseTy
  deferWhen indented (defer
    skipNewlines
    expectTok TDedent)
  deferWhen (not (isContext lhs)) (fatalAtP notContextMsg start)
  deferPure (constrainedTy (extractConstraints lhs) rhs)

notContextMsg : String
notContextMsg =
  "only an interface and its arguments go before `=>` in a type, as in `Eq a => a -> Bool`; a function type is written with `->`"

-- Whether every part of [lhs] is a predicate, so that `extractConstraints` loses none.
isContext : Ty -> Bool
isContext (TyTuple parts) = all isContext parts
isContext (TyCon { ... }) = True
isContext (t@(TyApp _ _)) = isSome (tyAppSpine t)
isContext (TyVar _ | TyFun _ _ | TyEffect _ _ _ | TyConstrained _ _ | TyNamed _ _ _ | TyQual _ _ _ | TyRow _ _ _ | TyAuth _ _) =
  False

-- One `TyConstrained` holds a type's whole context: `C a => D b => t` is
-- `(C a, D b) => t`, its constraints in source order.  Consumers read the
-- outermost node only, and the order is the order of the dictionaries.
constrainedTy : List Constraint -> Ty -> Ty
constrainedTy cs (TyConstrained inner t) = TyConstrained (cs ++ inner) t
constrainedTy cs t = TyConstrained cs t

extractConstraints : Ty -> List Constraint
extractConstraints (TyApp f a) = match tyAppSpine (TyApp f a)
  Some (iface, args, loc) => [constraintUnresolved iface args loc]
  None => []
extractConstraints (TyCon { tyConName = iface, tyConLoc = loc }) =
  [constraintUnresolved iface [] loc]
extractConstraints (TyTuple cs) = concatMapC cs
extractConstraints _ = []

-- `Ix a i` parses as a left-nested TyApp spine (TyApp (TyApp (TyCon Ix) a) i),
-- so a constraint head must be FLATTENED, not matched one-arg-deep: matching only
-- `TyApp (TyCon iface _) arg` silently DROPPED every constraint of arity >= 2 (it
-- fell through to the `_ = []` arm), leaving `TyConstrained [] ty` — a signature
-- whose constraints do not exist, which typecheck then never enforced and the
-- printer rendered as `() => ty`, source that does not parse (#604).  Recurse the
-- whole spine rather than adding a 2-arg arm: that is the same trap one width over.
tyAppSpine : Ty -> Option (String, List Ty, Option Loc)
tyAppSpine t = tyAppSpineAcc t []

-- descends the spine outermost-first, prepending each argument, so the accumulator
-- arrives in source order at the TyCon head (`Ix a i` -> ("Ix", [a, i])).
tyAppSpineAcc : Ty -> List Ty -> Option (String, List Ty, Option Loc)
tyAppSpineAcc (TyCon { tyConName = iface, tyConLoc = loc }) acc =
  Some (iface, acc, loc)
tyAppSpineAcc (TyApp f a) acc = tyAppSpineAcc f (a :: acc)
tyAppSpineAcc (TyVar _ | TyFun _ _ | TyTuple _ | TyEffect _ _ _ | TyConstrained _ _ | TyNamed _ _ _ | TyQual _ _ _ | TyRow _ _ _ | TyAuth _ _) _ =
  None

concatMapC : List Ty -> List Constraint
concatMapC [] = []
concatMapC (t :: rest) = extractConstraints t ++ concatMapC rest

parseTyFun : Parser Ty
parseTyFun = defer
  t <- peekP
  tyFor t

tyFor : Token -> Parser Ty
tyFor TLt = parseEffectTy
tyFor _ = defer
  left <- parseTyApp
  tyAfterApp left

-- A named argument `(name : T)` binds an authority for the rest of the
-- signature, so it can only be an arrow's domain: without the arrow there is
-- no "rest" for the name to scope over.
tyAfterApp : Ty -> Parser Ty
tyAfterApp (left@(TyNamed _ _ _)) =
  parseOrElse (tyArrowTail left) (failP namedArgNeedsArrowMsg)
tyAfterApp left = parseOrElse (tyArrowTail left) (deferPure left)

namedArgNeedsArrowMsg : String
namedArgNeedsArrowMsg =
  "a named argument `(name : T)` must be followed by `->`, as in `(path : String) -> <FileRead path> Result String String`"

-- `< labels? (| tail)? > ty` — an effect-annotated type.  A bare lowercase ident
-- inside the angles is the tail var (no labels), e.g. `<e> a`.
parseEffectTy : Parser Ty
parseEffectTy = defer
  expectTok TLt
  body <- effectBody
  expectTok TGt
  inner <- parseTy
  deferPure (mkEffect body inner)

mkEffect : (List EffAtomTy, List String) -> Ty -> Ty
mkEffect (labels, tail) inner = TyEffect labels tail inner

effectBody : Parser (List EffAtomTy, List String)
effectBody = defer
  t <- peekP
  effectBodyFor t

effectBodyFor : Token -> Parser (List EffAtomTy, List String)
effectBodyFor (TUpper _) = defer
  labels <- sepBy1 effAtomP (expectTok TComma)
  tail <- pipeTail
  deferPure (labels, tail)
-- A leading tail var may itself be joined with more (`<e | e2>`, #821), so the
-- rest of the row is the same `| name` loop the labelled form uses.
effectBodyFor (TIdent _) = defer
  v <- identNameP
  rest <- pipeTail
  after <- peekP
  rowVariablesEnd after
  deferPure ([], v :: rest)
effectBodyFor _ = deferPure ([], [])

-- `,` separates a row's labels; its variables are joined with `|`.
rowVariablesEnd : Token -> Parser Unit
rowVariablesEnd TComma =
  failP
    "unexpected `,`; the variables of an effect row are joined with `|`, as in `<a | b>`"
rowVariablesEnd _ = deferPure ()

-- a row atom is a label with an optional parameter: `Foo` (the domain's top),
-- `Net "a.com/*"` (a literal), `Env {"HOME"}` (a set), `Net Host="…" Method={…}`
-- (a product).  The identity is acquired by resolve.
effAtomP : Parser EffAtomTy
effAtomP = defer
  ctx <- contextP
  s <- getPos
  l <- upperNameP
  p <- effParamP
  q <- getPos
  deferPure (effAtomAt l p (locOfSpan ctx s q))

effParamP : Parser EffParamTy
effParamP = defer
  t <- peekP
  t2 <- peek2P
  effParamDispatch t t2

-- WS-4: a `TUpper` axis-name immediately followed by `TEqual` (`Host=`) starts a
-- PRODUCT param (keyword-axes, Option A).  Otherwise fall through to the existing
-- single-domain clauses (string / hole / brace-set / none).  This is the only
-- ambiguity point: a bare `TUpper` with NO following `=` is the next comma-less
-- atom — but atoms are comma-SEPARATED, so a label-juxtaposed upper can only be a
-- product axis; the `= ` lookahead distinguishes it cleanly with zero collision.
effParamDispatch : Token -> Token -> Parser EffParamTy
effParamDispatch (TUpper _) TEqual = productParamP True
effParamDispatch t _ = effParamFor t

-- parse `Host="…" Method={…} …` (space-separated axes; loop while peek is an
-- upper-name followed by `=`).  [named]: an axis may name an argument, which
-- only an effect atom's parameter may do.
productParamP : Bool -> Parser EffParamTy
productParamP named = defer
  axes <- productAxes named
  deferPure (EPProduct axes)

productAxes : Bool -> Parser (List (String, EffParamTy))
productAxes named = defer
  a <- productAxis named
  rest <- productAxesMore named
  deferPure (a :: rest)

productAxesMore : Bool -> Parser (List (String, EffParamTy))
productAxesMore named = defer
  t <- peekP
  t2 <- peek2P
  productAxesMoreFor named t t2

productAxesMoreFor : Bool ->
  Token ->
  Token ->
  Parser (List (String, EffParamTy))
productAxesMoreFor named (TUpper _) TEqual = productAxes named
productAxesMoreFor _ _ _ = deferPure []

-- one `Axis=val` axis: val is `"…"` (Prefix), `{a,b}` (Set), or in an atom an
-- argument's name.
productAxis : Bool -> Parser (String, EffParamTy)
productAxis named = defer
  name <- upperNameP
  expectTok TEqual
  v <- productAxisVal named
  deferPure (name, v)

productAxisVal : Bool -> Parser EffParamTy
productAxisVal named = defer
  t <- peekP
  productAxisValFor named t

productAxisValFor : Bool -> Token -> Parser EffParamTy
productAxisValFor _ (TString s) = defer
  advance
  deferPure (EPLit s)
productAxisValFor _ TLBrace = effSetLiteralP
productAxisValFor True (TIdent n) = defer
  advance
  deferPure (EPName n)
productAxisValFor True _ =
  failP "expected an axis value: a `\"prefix\"`, a `{set}` or an argument name"
productAxisValFor False (TIdent _) =
  failP
    "an axis of an authority term takes a `\"prefix\"` or a `{set}`; an argument name is allowed only in an effect row"
productAxisValFor False _ =
  failP "expected an axis value: a `\"prefix\"` or a `{set}`"

-- A parameter nothing in the signature determines would be an unchecked
-- claim, so `_` (quoted or bare) is rejected with the three admissible forms
-- named: an argument's authority is bound through the arrow that names it.
effParamFor : Token -> Parser EffParamTy
effParamFor (TString s) = defer
  pos <- getPos
  advance
  if s == "_" then fatalAtP effHoleRetiredMsg pos else deferPure (EPLit s)
effParamFor TUnderscore = defer
  pos <- getPos
  fatalAtP effHoleRetiredMsg pos
effParamFor (TIdent n) = defer
  advance
  deferPure (EPName n)
effParamFor TLBrace = effSetLiteralP
effParamFor _ = deferPure EPTop

-- The Set-domain literal `{"a", "b"}`, as an atom's parameter or a product axis.
effSetLiteralP : Parser EffParamTy
effSetLiteralP = defer
  expectTok TLBrace
  elems <- sepBy1 stringLitP (expectTok TComma)
  expectTok TRBrace
  deferPure (EPSet elems)

effHoleRetiredMsg : String
effHoleRetiredMsg =
  "the `_` effect parameter is not accepted; write the bare label `<FileRead>` for any authority, or name the argument that determines it, `<FileRead path>`"

-- Zero or more `| name` tail variables.  Several make the row a JOIN (#821):
-- `<Stdout | e | e2>` is the row of Stdout together with everything e or e2
-- can perform.
pipeTail : Parser (List String)
pipeTail = defer
  t <- peekP
  pipeTailFor t

pipeTailFor : Token -> Parser (List String)
pipeTailFor TPipe = defer
  advance
  v <- identNameP
  rest <- pipeTail
  deferPure (v :: rest)
pipeTailFor _ = deferPure []

-- An effect label.
upperNameP : Parser String
upperNameP = upperNameOr "expected an effect label"

-- An upper-case name.  [wanted] says what the name is of when another token is there.
upperNameOr : String -> Parser String
upperNameOr wanted = defer
  t <- peekP
  upperNameFor wanted t

upperNameFor : String -> Token -> Parser String
upperNameFor _ (TUpper c) = emit c
upperNameFor wanted _ = failP wanted

typeNameWanted : String
typeNameWanted = "expected a type name, which starts with a capital letter"

ifaceNameWanted : String
ifaceNameWanted =
  "expected an interface name, which starts with a capital letter"

constructorWanted : String
constructorWanted = "expected a constructor, as in `data T = A | B`"

-- `D.Leaf` in constructor, `impl`-head and `requires` position: a module alias
-- qualifies a CONSTRUCTOR and an INTERFACE name too, not only a type (#1287).
-- The value-level peer of `tyConQualTail`, and deliberately the same two-token
-- rule: `TDot` followed by `TUpper` folds into ONE dotted name, the flat
-- spelling `qualifiedLocal` gives an alias-qualified value and the one the
-- import machinery enters an aliased module's ctors and interfaces under.
-- Resolve strips the prefix once it has a module identity to check it against
-- (the alias-ctor check, frontend/resolve.mdk), so nothing downstream of
-- resolve sees a dotted ctor or interface name.
--
-- Only `Upper . Upper` folds.  A record FIELD is always lowercase (`TIdent`),
-- and `Upper . Upper` has no other reading in expression, pattern, `impl`-head
-- or `requires` position, so no existing spelling is taken away.
--
-- The caller re-reads the next token AFTER calling this, because `D.Node { … }`
-- is a record literal / record pattern on the folded name — not a plain
-- `EVar`/`PCon` followed by a brace.
upperQualTail : String -> Parser String
upperQualTail head = defer
  t <- peekP
  t2 <- peek2P
  upperQualFor head t t2

upperQualFor : String -> Token -> Token -> Parser String
upperQualFor head TDot (TUpper n) = defer
  advance
  advance
  deferPure (qualifiedLocal head n)
upperQualFor head _ _ = deferPure head

tyArrowTail : Ty -> Parser Ty
tyArrowTail left = defer
  expectTok TArrow
  t <- peekP
  indented <- tyArrowSkipLayout t
  next <- peekP
  wrappedLineFollows next
  right <- parseTy
  deferWhen indented (defer
    skipNewlines
    expectTok TDedent)
  deferPure (TyFun left right)

-- The lines a signature wraps onto form one block, at the indentation of the
-- first of them. A line indented less ends that block, which leaves a
-- line-final `->` before it without its right-hand type.
wrappedLineFollows : Token -> Parser Unit
wrappedLineFollows TDedent =
  failP
    "expected a type after `->`; the next line is indented less than the first wrapped line of this signature, so it does not continue it: indent every wrapped line at least that far"
wrappedLineFollows _ = deferPure ()

-- Skip NEWLINE or INDENT that can follow a trailing `->` in a type signature.
-- Returns True if an INDENT was consumed (caller must then consume the matching DEDENT).
tyArrowSkipLayout : Token -> Parser Bool
tyArrowSkipLayout TNewline = defer
  advance
  deferPure False
tyArrowSkipLayout TIndent = defer
  advance
  deferPure True
tyArrowSkipLayout _ = deferPure False

-- The type of a declaration's signature, after its `:`.  One that begins on
-- the next, deeper line arrives as an implicit block, because `:` cannot end a
-- logical line (docs/spec/LAYOUT-SEMANTICS.md §4, rule I.b); a line-final `->`
-- wraps the same way (`tyArrowTail`).
sigTy : Parser Ty
sigTy = defer
  t <- peekP
  indented <- sigTyLayout t
  ty <- parseTy
  deferWhen indented (defer
    skipNewlines
    expectTok TDedent)
  deferPure ty

sigTyLayout : Token -> Parser Bool
sigTyLayout TIndent = defer
  advance
  deferPure True
sigTyLayout _ = deferPure False

parseTyApp : Parser Ty
parseTyApp = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      head <- parseTyAtom
      args <- many parseTyAtom
      tyQualTail (tyApplyAll head args))
    pos)

-- An explicit authority qualifier `T @p` on a whole type application: `@`
-- after whitespace (the lexer's `TAt`, never the adjacent as-pattern `TAsAt`)
-- followed by the binder's name, or by a parenthesised join of binder names,
-- `T @(a | b)`, the spelling a joined qualifier renders as.  Each name must be
-- bound by a `(p : T)` binder to the left, which resolve checks.
tyQualTail : Ty -> Parser Ty
tyQualTail ty = defer
  t <- peekP
  t2 <- peek2P
  tyQualTailFor ty t t2

tyQualTailFor : Ty -> Token -> Token -> Parser Ty
tyQualTailFor ty TAt (TIdent n) = defer
  ctx <- contextP
  s <- getPos
  advance
  advance
  q <- getPos
  tyQualDone (TyQual ty [EPName n] (Some (locOfSpan ctx s q)))
tyQualTailFor ty TAt (TString _) = defer
  ctx <- contextP
  s <- getPos
  advance
  p <- authTermP
  q <- getPos
  tyQualDone (TyQual ty [p] (Some (locOfSpan ctx s q)))
tyQualTailFor ty TAt TLParen = defer
  ctx <- contextP
  s <- getPos
  advance
  advance
  first <- qualTermP
  rest <- qualJoinTail
  expectTok TRParen
  q <- getPos
  tyQualDone (TyQual ty (first :: rest) (Some (locOfSpan ctx s q)))
-- `T @Label "pattern"`: the literal read in the label's domain.  A label with
-- no literal after it is a binder's domain (`binderDomainP`), not a qualifier.
tyQualTailFor ty TAt (TUpper _) = defer
  t3 <- peek3P
  tyQualLabelled ty t3
tyQualTailFor _ TAsAt (TIdent n) = defer
  pos <- getPos
  fatalAtP
    "an authority qualifier needs a space before `@`; write `String @\{n}`"
    pos
tyQualTailFor _ TAsAt (TString s) = defer
  pos <- getPos
  fatalAtP
    "an authority qualifier needs a space before `@`; write `String @\"\{s}\"`"
    pos
tyQualTailFor _ TAsAt TLParen = defer
  pos <- getPos
  fatalAtP
    "an authority qualifier needs a space before `@`; write `String @(...)`"
    pos
tyQualTailFor ty _ _ = deferPure ty

tyQualLabelled : Ty -> Token -> Parser Ty
tyQualLabelled ty (TString _) = defer
  ctx <- contextP
  s <- getPos
  advance
  p <- labelledTermP
  q <- getPos
  tyQualDone (TyQual ty [p] (Some (locOfSpan ctx s q)))
tyQualLabelled ty _ = deferPure ty

-- `Label "pattern"`, one term of a qualifier.
labelledTermP : Parser EffParamTy
labelledTermP = defer
  l <- upperNameP
  t <- peekP
  labelledLiteralFor l t

labelledLiteralFor : String -> Token -> Parser EffParamTy
labelledLiteralFor l (TString s) = defer
  pos <- getPos
  advance
  if s == "_" then
    fatalAtP effHoleRetiredMsg pos
  else
    deferPure (EPIn l OriginUnresolved s)
labelledLiteralFor l _ =
  failP
    "a label in a qualifier is followed by the pattern it reads, as in `@\{l} \"config/*\"`"

-- One term of a qualifier's join: an authority term, or a literal under the
-- label whose domain it is read in.
qualTermP : Parser EffParamTy
qualTermP = defer
  t <- peekP
  t2 <- peek2P
  qualTermFor t t2

qualTermFor : Token -> Token -> Parser EffParamTy
qualTermFor (t@(TUpper _)) TEqual = authTermFor t TEqual
qualTermFor (TUpper _) _ = labelledTermP
qualTermFor t t2 = authTermFor t t2

qualJoinTail : Parser (List EffParamTy)
qualJoinTail = defer
  t <- peekP
  qualJoinTailFor t

qualJoinTailFor : Token -> Parser (List EffParamTy)
qualJoinTailFor TPipe = defer
  advance
  p <- qualTermP
  rest <- qualJoinTail
  deferPure (p :: rest)
qualJoinTailFor _ = deferPure []

-- A second `@` directly after a qualifier is refused at that `@`.  Left in the
-- stream it would be read as a declaration attribute on the next declaration,
-- and `fmt` would then write it there.  Only a qualifier that was just read is
-- checked, because `(p : T @Label)` is a binder domain, not a qualifier.
tyQualDone : Ty -> Parser Ty
tyQualDone ty = defer
  t <- peekP
  tyQualDoneFor ty t

tyQualDoneFor : Ty -> Token -> Parser Ty
tyQualDoneFor _ TAt = defer
  pos <- getPos
  fatalAtP "a type takes one authority qualifier" pos
tyQualDoneFor ty _ = deferPure ty

-- One term of a written authority join, in a qualifier (`@(a | "b/*")`) or
-- an index (`Handle ("a/*" | p)`): a name, or a domain literal spelled as an
-- atom's parameter is (a pattern, a set, a product's axes).
authTermP : Parser EffParamTy
authTermP = defer
  t <- peekP
  t2 <- peek2P
  authTermFor t t2

authTermFor : Token -> Token -> Parser EffParamTy
authTermFor (TUpper _) TEqual = productParamP False
authTermFor (t@(TString _)) _ = effParamFor t
authTermFor (t@(TIdent _)) _ = effParamFor t
authTermFor TLBrace _ = effSetLiteralP
authTermFor _ _ =
  failP
    "expected an authority term: a name, a `\"pattern\"`, a `{set}` or `Axis=...` axes"

-- The `| term` operands after a join's first term.
authJoinTail : Parser (List EffParamTy)
authJoinTail = defer
  t <- peekP
  authJoinTailFor t

authJoinTailFor : Token -> Parser (List EffParamTy)
authJoinTailFor TPipe = defer
  advance
  p <- authTermP
  rest <- authJoinTail
  deferPure (p :: rest)
authJoinTailFor _ = deferPure []

tyApplyAll : Ty -> List Ty -> Ty
tyApplyAll head [] = head
tyApplyAll head (a :: rest) = tyApplyAll (TyApp head a) rest

-- Shares the invocation depth/`maxNestDepth` with `parseAtom` above — see
-- the comment on `parsePatAtom`'s own wrapper for why a shared counter, and
-- why it can't move `parseAtom`'s already-verified boundary. The type
-- parser's own recursive re-entry (`parseTyParen` calling back into
-- `parseTy` -> ... -> `parseTyAtom`) was NOT reached by the expression cap,
-- so pathologically deep type nesting (e.g. `f : ((((Int)))) -> Int`) still
-- exhausted the native stack with an unlocated exit 134.
parseTyAtom : Parser Ty
parseTyAtom = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      withDepth maxNestDepth (FailMsg nestTooDeepMsg) parseTyAtomRaw)
    pos)

parseTyAtomRaw : Parser Ty
parseTyAtomRaw = defer
  ctx <- contextP
  t <- peekP
  match t
    TUpper c => defer
      s <- getPos
      advance
      n <- tyConQualTail c
      q <- getPos
      deferPure (tyConUnresolved n (Some (locOfSpan ctx s q)))
    TIdent v => defer
      t2 <- peek2P
      t3 <- peek3P
      tyVarFor v t2 t3
    TLParen => parseTyParen
    TLt => parseBareEffectAtom
    TStar => parseTyAuthTop
    TString _ => parseTyAuthLit
    TLBrace => parseTyAuthLit
    _ => failP "expected a type"

-- An authority term in an `Authority`-kinded type-ARGUMENT slot: `Handle *`
-- is the domain's top (a row spells top by omitting the parameter; an index
-- argument cannot be omitted), `Handle "config/*"` a literal, `Handle {"A"}`
-- a set — the atom-parameter grammar (`effParamFor`), so the quoted
-- underscore is refused here exactly as it is in a row.  Which slots are
-- Authority-kinded is the elaborator's knowledge, not the parser's: outside
-- one the node is diagnosed there, as a bare row in a `Type` slot is.
parseTyAuthTop : Parser Ty
parseTyAuthTop = defer
  ctx <- contextP
  s <- getPos
  expectTok TStar
  q <- getPos
  deferPure (TyAuth [EPTop] (Some (locOfSpan ctx s q)))

parseTyAuthLit : Parser Ty
parseTyAuthLit = defer
  ctx <- contextP
  s <- getPos
  p <- effParamP
  q <- getPos
  deferPure (TyAuth [p] (Some (locOfSpan ctx s q)))

-- A parenthesised authority join in an index slot whose first term is a
-- literal: `("a.com/*" | "b.com/*")`, `("cfg/*" | p)`.
parseTyAuthJoin : Int -> Parser Ty
parseTyAuthJoin s = defer
  ctx <- contextP
  first <- authTermP
  rest <- authJoinTail
  expectTok TRParen
  q <- getPos
  deferPure (TyAuth (first :: rest) (Some (locOfSpan ctx s q)))

-- A type variable, or `json.Json`: a lower-case name before `.Upper`, which is
-- how a module's type is named in languages that qualify by the module's own
-- name.
tyVarFor : String -> Token -> Token -> Parser Ty
tyVarFor m TDot (TUpper n) =
  failP "`\{m}.\{n}` is not a type; \{aliasAdvice m n}"
tyVarFor v _ _ = emit (TyVar v)

-- `M.Map` in type position: a module alias qualifies a TYPE name, not only a
-- value (#2412).  The grammar has no notion of a qualified name, so the two
-- tokens are folded into ONE dotted `TyCon` name here — the same flat spelling
-- `qualifiedLocal` gives an alias-qualified value, and the same one the import
-- machinery enters an aliased module's types under.  Resolve strips the prefix
-- once it has the module identity to stamp (`stampTyHead`, frontend/resolve.mdk),
-- so nothing downstream of resolve ever sees a dotted type name.
--
-- Only `Upper . Upper` folds.  A `.` after a type atom is a parse error in every
-- other shape, so no existing reading is taken away, and a lowercase right-hand
-- side stays the error it was (a type name cannot be lowercase).
tyConQualTail : String -> Parser String
tyConQualTail head = defer
  t <- peekP
  t2 <- peek2P
  tyConQualFor head t t2

tyConQualFor : String -> Token -> Token -> Parser String
tyConQualFor head TDot (TUpper n) = defer
  advance
  advance
  deferPure (qualifiedLocal head n)
tyConQualFor head _ _ = deferPure head

-- A row/grade written directly in a type-ARGUMENT slot (#997), e.g.
-- `Async <Stdout> Unit` — unlike the prefix `tyFor TLt` form
-- (`<Stdout> Unit -> Int`), there is no following type for the row to wrap:
-- `Unit` here is `Async`'s *next* argument, parsed separately by the `many
-- parseTyAtom` loop in `parseTyApp`. Reuses `effectBody` — the same
-- row-parsing helper `parseEffectTy` uses — so both spellings agree on what
-- a row means. Produces `TyRow`, NOT a filler-wrapped `TyEffect`: a bare row
-- atom wraps no inner type, and a filler (e.g. `TyCon "Unit"`) would be
-- print-ambiguous with a genuine wrapped type of the same shape (see
-- `TyRow`'s doc comment, ast.mdk).
parseBareEffectAtom : Parser Ty
parseBareEffectAtom = defer
  ctx <- contextP
  s <- getPos
  expectTok TLt
  body <- effectBody
  expectTok TGt
  q <- getPos
  deferPure (mkRow body (locOfSpan ctx s q))

mkRow : (List EffAtomTy, List String) -> Loc -> Ty
mkRow (labels, tail) loc = TyRow labels tail (Some loc)

tyTupleOrSingle : List Ty -> Ty
tyTupleOrSingle [t] = t
tyTupleOrSingle ts = TyTuple ts

parseTyParen : Parser Ty
parseTyParen = defer
  s <- getPos
  expectTok TLParen
  t <- peekP
  t2 <- peek2P
  parseTyParenAt s t t2

-- `(` then a string, a set or `Axis=` starts an authority join; anything
-- else is the type grammar below.
parseTyParenAt : Int -> Token -> Token -> Parser Ty
parseTyParenAt s (TString _) _ = parseTyAuthJoin s
parseTyParenAt s TLBrace _ = parseTyAuthJoin s
parseTyParenAt s (TUpper _) TEqual = parseTyAuthJoin s
parseTyParenAt s t _ = parseTyParenBody s t

-- A leading comma right after `(` can only be the bare tuple type constructor
-- `(,)`/`(,,)`/… (arities 2–5) — a normal parenthesized/tuple type always starts
-- with a type atom.  Everything else is the existing `(a)` / `(a, b)` / `(a -> b)`
-- path.
parseTyParenBody : Int -> Token -> Parser Ty
parseTyParenBody s TComma = parseTupleCtorTail s 0
parseTyParenBody _ TRParen =
  failP "`()` is a value, not a type; its type is written `Unit`"
-- `(e | e2)` in an Effect-kinded type-ARGUMENT slot is a bare row whose tail
-- is a join (#821), the parenthesised spelling of `<e | e2>`: `f (e | e2) b`.
-- Only a `|` right after the ident selects it, so `(e)` and `(e, f)` keep
-- their ordinary parenthesised/tuple readings.
parseTyParenBody _ (TIdent _) = defer
  t2 <- peek2P
  parseTyParenIdent t2
parseTyParenBody _ _ = parseTyParenTuple

parseTyParenIdent : Token -> Parser Ty
-- `(name : T)`: an arrow-domain binder naming the argument's authority, and
-- `(name : T @Label)`, the same binder with its domain written.  A label
-- after the type is not a qualifier on `T` (a qualifier names a binder, and
-- is lowercase); it says which label's domain the binder's authority is in.
parseTyParenIdent TColon = defer
  n <- identNameP
  expectTok TColon
  t <- parseTy
  t1 <- peekP
  t2 <- peek2P
  d <- binderDomainP t1 t2
  expectTok TRParen
  deferPure (TyNamed n t d)
-- `(a | b)` of names only stays a row join, as an `Effect` slot reads it; a
-- literal among the terms makes it an authority join.
parseTyParenIdent TPipe = defer
  ctx <- contextP
  s <- getPos
  v <- identNameP
  rest <- authJoinTail
  expectTok TRParen
  q <- getPos
  deferPure (namesOrAuthJoin v rest (Some (locOfSpan ctx s q)))
parseTyParenIdent _ = parseTyParenTuple

-- A binder's written domain, `@Label` after its type, held as a label-only
-- atom so resolve acquires the label's identity as it does for a row's.
binderDomainP : Token -> Token -> Parser (Option EffAtomTy)
binderDomainP TAt (TUpper _) = defer
  ctx <- contextP
  s <- getPos
  advance
  l <- upperNameP
  pat <- patternMarkP
  q <- getPos
  let atom = effAtomAt l EPTop (locOfSpan ctx s q)
  deferPure (Some EffAtomTy { atom | eatPattern = pat })
binderDomainP TAsAt (TUpper l) = defer
  pos <- getPos
  fatalAtP
    "a binder's domain needs a space before `@`; write `String @\{l}`"
    pos
binderDomainP _ _ = deferPure None

namesOrAuthJoin : String -> List EffParamTy -> Option Loc -> Ty
namesOrAuthJoin v rest loc = match allNames rest []
  Some names => TyRow [] (v :: names) loc
  None => TyAuth (EPName v :: rest) loc

allNames : List EffParamTy -> List String -> Option (List String)
allNames [] acc = Some (reverseL acc)
allNames ((EPName n) :: rest) acc = allNames rest (n :: acc)
allNames _ _ = None

parseTyParenTuple : Parser Ty
parseTyParenTuple = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      ts <- sepBy1 parseTy (expectTok TComma)
      optTrailingCommaTuple ts
      expectTok TRParen
      deferPure (tyTupleOrSingle ts))
    pos)

-- Count the commas of a bare tuple constructor `( , , … )`; arity = commas + 1.
-- Lowers to `TyCon "__tupleN__"`, the same dispatch tag typecheck uses
-- (`tupleHeadTagTc`), so the unsaturated head can bind a higher-kinded class
-- param (`impl Bimappable (,)`).
parseTupleCtorTail : Int -> Int -> Parser Ty
parseTupleCtorTail s commas = defer
  t <- peekP
  tupleCtorTailFor s commas t

tupleCtorTailFor : Int -> Int -> Token -> Parser Ty
tupleCtorTailFor s commas TComma = defer
  advance
  parseTupleCtorTail s (commas + 1)
tupleCtorTailFor s commas TRParen = defer
  advance
  ctx <- contextP
  q <- getPos
  tupleCtorTyOfArity (Some (locOfSpan ctx s q)) (commas + 1)
tupleCtorTailFor _ _ _ =
  failP "expected `,` or `)` in the tuple type constructor"

-- #1110 (was a residual, DRAINED by the stamping PR): this head is a BUILTIN, so
-- `DICT-SEMANTICS.md` §8 I6.2 (a) says its identity is the reserved
-- `OriginBuiltin`, NOT the module the tuple was written in.  Stamping it with the
-- module under elaboration would make every module's `(Int, Int)` a distinct type
-- and the prelude's `impl Bimappable (,)` stop applying — silently.  `tyConBuiltin`
-- is what keeps resolve's stamper off it: the stamper only ever fills in an
-- `OriginUnresolved` head, so this node is immune by construction rather than by
-- a special case the stamper has to remember.
tupleCtorTyOfArity : Option Loc -> Int -> Parser Ty
tupleCtorTyOfArity loc n =
  if n >= 2 && n <= 5 then
    deferPure (tyConBuiltin (tupleCtorTyName n) loc)
  else
    failP "a tuple type constructor has 2 to 5 components"

tupleCtorTyName : Int -> String
tupleCtorTyName 2 = "__tuple2__"
tupleCtorTyName 3 = "__tuple3__"
tupleCtorTyName 4 = "__tuple4__"
tupleCtorTyName 5 = "__tuple5__"
tupleCtorTyName _ = "__tuple0__"

-- ── Declarations + program ──────────────────────────────────────────────
-- top-level dispatch.  `export`/`public export` are prefixes: `export` sets
-- is_pub on a non-data decl (or DataAbstract on data/record); `public export`
-- yields DataPublic.  `import`/`export import` → DUse; `extern` → DExtern.
parseDecl : Parser Decl
parseDecl = defer
  t <- peekP
  match t
    TImport => parseImport False
    TExport => afterExport
    TPublic => afterPublic
    TData => parseData VisPrivate
    TExtern => parseExtern False
    TProp => parseProp False
    TTest => parseTest False
    TBench => parseBench False
    TEffect => parseEffect False
    TInterface => parseInterface False False
    TImpl => parseImpl False
    TDefault => afterDefault False
    TType => parseTypeAlias False
    TNewtype => parseNewtype False
    TLet => parseLetGroupDecl False
    TAt => parseAttrib
    TLParen => fatalP (GenericParse unnamedDefinitionMsg)
    _ => parseFunOrSig False

unnamedDefinitionMsg : String
unnamedDefinitionMsg =
  "a top-level definition starts with its name: Medaka has no user-defined operators, and a top-level binding takes no pattern"

-- `default` prefixes an interface (marks its default methods).  `default impl`
-- has been removed — afterDefaultFor surfaces a located hint for it.
afterDefault : Bool -> Parser Decl
afterDefault pub = defer
  expectTok TDefault
  skipNewlines
  t <- peekP
  afterDefaultFor pub t

afterDefaultFor : Bool -> Token -> Parser Decl
afterDefaultFor pub TInterface = parseInterface pub True
afterDefaultFor _ TImpl = failP defaultImplRemovedMsg
afterDefaultFor _ _ = failP "expected an interface after `default`"

afterExport : Parser Decl
afterExport = defer
  expectTok TExport
  skipNewlines
  t <- peekP
  match t
    TImport => parseImport True
    TPublic => failP "`public` goes before `export`: write `public export data`"
    TData => parseData VisAbstract
    TExtern => parseExtern True
    TProp => parseProp True
    TTest => parseTest True
    TBench => parseBench True
    TEffect => parseEffect True
    TInterface => parseInterface True False
    TImpl => parseImpl True
    TDefault => afterDefault True
    TType => parseTypeAlias True
    TNewtype => parseNewtype True
    TLet => parseLetGroupDecl True
    _ => parseFunOrSig True

afterPublic : Parser Decl
afterPublic = defer
  pubPos <- getPos
  expectTok TPublic
  skipNewlines
  expectTok TExport
  skipNewlines
  t <- peekP
  afterPublicFor pubPos t

-- `public` is meaningful only in front of `data` (it selects `VisPublic`
-- instead of the plain-`export` `VisAbstract`); anything else is a user
-- mistake, not a grammar gap.  The error is reported at `pubPos` — the
-- `public` token itself, captured before it was consumed — rather than at
-- whatever token follows `public export`, so the caret lands on the actual
-- problem and its edit deletes exactly the `public` token at that location.
afterPublicFor : Int -> Token -> Parser Decl
afterPublicFor _ TData = parseData VisPublic
afterPublicFor pubPos TExtern = fatalProblemAtP (PublicDataOnly True) pubPos
afterPublicFor pubPos _ = fatalProblemAtP (PublicDataOnly False) pubPos

parseFunOrSig : Bool -> Parser Decl
parseFunOrSig pub = defer
  ctx <- contextP
  s <- getPos
  name <- identNameP
  let site = locOfSpan ctx s (s + 1)
  params <- many parseParamPat
  t <- peekP
  match t
    TColon => defer
      advance
      ty <- sigTy
      skipNewlines
      deferPure (DTypeSig pub name ty site)
    TEqual => defer
      advance
      body <- parseBody
      skipNewlines
      deferPure (DFunDef pub name params body site noBinderId)
    TIndent => defer
      advance
      arms <- parseGuardArms
      body <- guardArmsWhereOpt arms
      expectTok TDedent
      skipNewlines
      deferPure (DFunDef pub name params body site noBinderId)
    TPipe => defer
      arm <- parseGuardArm
      skipNewlines
      deferPure (DFunDef pub name params (EGuards [arm]) site noBinderId)
    TIf => failP clauseGuardIf
    TRec => fatalP (reservedKeywordMsg "rec")
    TLet => fatalP (reservedKeywordMsg "let")
    _ => noPatternHere noBodyMsg t

noBodyMsg : String
noBodyMsg =
  "expected `:` or `=` after the definition head; a statement goes in an indented block, as under `main =`"

-- An `if` where a clause's `=` was due: the guard of a `match` arm, written on
-- a clause.
clauseGuardIf : String
clauseGuardIf =
  "a clause is guarded with `|`, as in `f x | x > 0 = …`; `if` guards a `match` arm"

-- ── extern + import declarations ─────────────────────────────────────────
parseExtern : Bool -> Parser Decl
parseExtern pub = defer
  expectTok TExtern
  t <- peekP
  parseExternFor pub t

parseExternFor : Bool -> Token -> Parser Decl
parseExternFor pub TData = defer
  expectTok TData
  named <- locatedUpperNameP typeNameWanted
  let name = fst named
  let nameLoc = snd named
  ps <- tyParamsP
  t <- peekP
  d <- externDataEnd pub name ps t
  deferPure (setDeclNameLoc nameLoc d)
parseExternFor pub _ = defer
  ctx <- contextP
  s <- getPos
  name <- externName
  expectTok TColon
  ty <- parseTy
  e <- getPos
  t <- peekP
  u <- peek2P
  _ <- if endsInBindClause ty then failP bindClauseLineMsg else deferPure ()
  binds <- externBindsFor t u
  skipNewlines
  strayBindClauseP
  deferPure
    (DExtern ExternDecl {
      edPub = pub,
      edName = name,
      edTy = ty,
      edLoc = locOfSpan ctx s e,
      edBinds = binds,
    })

bindClauseLineMsg : String
bindClauseLineMsg =
  "each `bind` clause goes on a line of its own under the signature, all at one indentation"

-- `bind c "sym"` on the signature's own line is read as arguments of its result type.
-- Only a foreign signature is asked, whose result is never applied to a variable.
endsInBindClause : Ty -> Bool
endsInBindClause (TyConstrained _ t) = endsInBindClause t
endsInBindClause (TyFun _ t) = endsInBindClause t
endsInBindClause (TyEffect atoms _ t) =
  any isFfiAtom atoms && spineBinds t || endsInBindClause t
endsInBindClause _ = False

isFfiAtom : EffAtomTy -> Bool
isFfiAtom atom = atom.eatLabel == "FFI"

spineBinds : Ty -> Bool
spineBinds (TyApp (TyApp (TyApp _ (TyVar "bind")) (TyVar _)) _) = True
spineBinds (TyApp f _) = spineBinds f
spineBinds _ = False

-- A `bind` clause left over after the signature's block, which ended at a deeper
-- indentation.  A definition named `bind` does not end at its patterns.
strayBindClauseP : Parser Unit
strayBindClauseP = defer
  t <- peekP
  u <- peek2P
  v <- peek3P
  end <- peek4P
  match (t, u, v, end)
    (TIdent "bind", TIdent _, TString _, TNewline | TEof) =>
      failP bindClauseLineMsg
    _ => deferPure ()

-- The indented `bind` clause lines under an extern's signature, which the
-- layout opens as a block of their own (`frontend/lex_layout.mdk`).
externBindsFor : Token -> Token -> Parser (List ExternBind)
externBindsFor TIndent (TIdent "bind") = defer
  advance
  binds <- externBindLines
  expectTok TDedent
  deferPure binds
externBindsFor _ _ = deferPure []

externBindLines : Parser (List ExternBind)
externBindLines = defer
  b <- externBindP
  end <- peekP
  _ <- bindClauseEndP end
  skipNewlines
  t <- peekP
  rest <- if t == TDedent then deferPure [] else externBindLines
  deferPure (b :: rest)

bindClauseEndP : Token -> Parser Unit
bindClauseEndP (TNewline | TDedent | TEof) = deferPure ()
bindClauseEndP TIndent = failP bindClauseLineMsg
bindClauseEndP _ =
  failP "a `bind` clause ends at its symbol; remove what follows it"

-- `bind <host> "<symbol>"`.  Which hosts and symbols are valid is the
-- typechecker's question (`types/ffi_bindings.mdk`), so any lowercase host
-- parses.
externBindP : Parser ExternBind
externBindP = defer
  ctx <- contextP
  s <- getPos
  t <- peekP
  _ <- if t == TIdent "bind" then advance else failP "expected `bind`"
  h <- peekP
  host <- bindHostFor h
  symbol <- stringLitP
  e <- getPos
  deferPure ExternBind {
    ebHost = host,
    ebSymbol = symbol,
    ebLoc = locOfSpan ctx s e,
  }

bindHostFor : Token -> Parser String
bindHostFor (TIdent x) = emit x
bindHostFor _ = failP "expected a host after `bind`, such as `c` or `js`"

-- An extern type has no body: its values come from externs, so a
-- constructor list or a derived instance has nothing to describe.
externDataEnd : Bool ->
  String ->
  List (String, Option KindAnn) ->
  Token ->
  Parser Decl
externDataEnd _ _ _ TEqual =
  failP "an `extern data` type has no constructors; drop the `= ...`"
externDataEnd _ _ _ TDeriving =
  failP
    "an `extern data` type has no constructors to derive from; drop the `deriving` clause"
externDataEnd pub name ps _ = defer
  skipNewlines
  deferPure (externDataUnresolved pub name (map fst ps) (map snd ps))

-- A declaration's upper-case name and its span, which diagnostics about the
-- declaration (a duplicate, a reserved name) are located at.  [wanted] is as
-- `upperNameOr` reads it.
locatedUpperNameP : String -> Parser (String, Loc)
locatedUpperNameP wanted = defer
  ctx <- contextP
  s <- getPos
  name <- upperNameOr wanted
  q <- getPos
  deferPure (name, locOfSpan ctx s q)

-- ── type alias / newtype / top-level let-group / attributes ──────────────
-- `type Name a… = ty`
parseTypeAlias : Bool -> Parser Decl
parseTypeAlias pub = defer
  expectTok TType
  named <- locatedUpperNameP typeNameWanted
  let name = fst named
  let nameLoc = snd named
  ps <- tyParamsP
  expectTok TEqual
  ty <- parseTy
  skipNewlines
  deferPure
    (setDeclNameLoc
      nameLoc
      (dTypeAliasUnresolved pub name (map fst ps) (map snd ps) ty))

-- `newtype Name a… = Con ty [deriving (…)]`
parseNewtype : Bool -> Parser Decl
parseNewtype pub = defer
  expectTok TNewtype
  named <- locatedUpperNameP typeNameWanted
  let name = fst named
  let nameLoc = snd named
  ps <- tyParamsP
  expectTok TEqual
  con <- upperNameOr "expected a constructor, as in `newtype T = T Int`"
  binders <- ctorBindersP
  fty <- parseTy
  t <- peekP
  derives <- newtypeDerives t
  skipNewlines
  deferPure
    (setDeclNameLoc
      nameLoc
      (dNewtypeUnresolved
        pub
        name
        (map fst ps)
        (map snd ps)
        con
        binders
        fty
        derives))

-- top-level `let rec f a… = body` → DLetGroup with a single binding.
-- Mutual-recursion grouping via `with` has been removed — each recursive
-- top-level binding is its own `let rec`.
parseLetGroupDecl : Bool -> Parser Decl
parseLetGroupDecl pub = defer
  expectTok TLet
  expectTok TRec
  c <- letRecDeclClause
  skipNewlines
  deferPure (DLetGroup pub (coalesceClauses [c]))

letRecDeclClause : Parser (String, List Pat, Expr, Loc)
letRecDeclClause = defer
  ctx <- contextP
  s <- getPos
  name <- identNameP
  pats <- many parseParamPat
  expectTok TEqual
  body <- parseBody
  deferPure (name, pats, body, locOfSpan ctx s (s + 1))

-- declaration attribute `@deprecated "msg"` / `@inline` / `@must_use` / `@noinline` wrapping
-- the following decl.  `atPos` is the `@`, where an unknown or ill-formed
-- attribute is reported.
parseAttrib : Parser Decl
parseAttrib = defer
  atPos <- getPos
  expectTok TAt
  label <- peekP
  attribNamed atPos label

-- A label here is what a type left in the stream: `T @Label` with no literal
-- is a binder's domain, and a type outside a binder does not read it.
attribNamed : Int -> Token -> Parser Decl
attribNamed atPos (TUpper l) =
  fatalAtP
    "a label after `@` is followed by the pattern it reads, as in `String @\{l} \"config/*\"`, or is the domain of a binder, `(p : String @\{l})`"
    atPos
attribNamed atPos _ = defer
  name <- identNameP
  t <- peekP
  attr <- attrArg atPos name t
  skipNewlines
  inner <- parseDecl
  deferPure (DAttrib [attr] inner)

attrArg : Int -> String -> Token -> Parser Attr
attrArg atPos name (TString msg) = defer
  advance
  mkAttr atPos name (Some msg)
attrArg atPos name _ = mkAttr atPos name None

-- Every attribute name is listed here, so a name outside the list is a located
-- error.  Mapping it to a default would make `fmt` write that default back over
-- the author's text.  `@deprecated` keeps an absent message as `None`, so it
-- prints back as written.
mkAttr : Int -> String -> Option String -> Parser Attr
mkAttr _ "deprecated" msg = deferPure (AttrDeprecated msg)
mkAttr atPos name msg = match bareAttr name
  None =>
    fatalAtP
      "unknown declaration attribute `@\{name}`; the attributes are `@deprecated \"msg\"`, `@inline`, `@must_use` and `@noinline`"
      atPos
  Some attr => match msg
    None => deferPure attr
    Some _ => fatalAtP "`@\{name}` takes no message" atPos

bareAttr : String -> Option Attr
bareAttr "inline" = Some AttrInline
bareAttr "must_use" = Some AttrMustUse
bareAttr "noinline" = Some AttrNoInline
bareAttr _ = None

externName : Parser String
externName = defer
  t <- peekP
  externNameFor t

externNameFor : Token -> Parser String
externNameFor (TIdent x) = emit x
externNameFor (TUpper x) = emit x
externNameFor _ = failP "expected a name after `extern`"

parseImport : Bool -> Parser Decl
parseImport pub = defer
  ctx <- contextP
  s <- getPos
  expectTok TImport
  quals <- importQuals
  path <- importPathFor quals
  e <- getPos
  noExportedAlias pub path
  skipNewlines
  deferPure (DUse pub path (locOfSpan ctx s e))

-- An `export import` may NOT be aliased, in either form.  Both would re-export a name
-- that does not exist in the module that actually defines it:
--
--   `export import m as A`        binds `A.name` — names meaningful only against OUR
--                                 private alias, which an importer could not write.
--   `export import m.{a as b}`    would re-export `b`, but a module's export table maps
--                                 (name → defining module) and the real symbol is
--                                 rebuilt from that pair — so `b` would rebuild as
--                                 `m__b`, while the symbol is `m__a`.
--
-- Rejecting is the honest option: an alias is FILE-LOCAL.  Re-export the module
-- (`export import m`) or the member under its own name (`export import m.{a}`), and let
-- the importer alias it.
noExportedAlias : Bool -> UsePath -> Parser Unit
noExportedAlias True (UseAlias _ a) =
  failP
    "`export import ... as \{a}` is not allowed; a module alias is file-local, so write `export import m` and let the importer choose its alias"
noExportedAlias True (UseGroup _ members) = failIfAliasedMember members
noExportedAlias _ _ = deferPure ()

failIfAliasedMember : List UseMember -> Parser Unit
failIfAliasedMember [] = deferPure ()
failIfAliasedMember (m :: rest) = match useMemberAlias m
  Some a =>
    failP
      "`export import` cannot rename `\{useMemberOrigin m}` as `\{a}`; re-export it under its own name, `export import m.{\{useMemberOrigin m}}`"
  None => failIfAliasedMember rest

importQuals : Parser (List String)
importQuals = defer
  first <- importIdent
  rest <- importQualRest
  deferPure (first :: rest)

importQualRest : Parser (List String)
importQualRest = defer
  t <- peekP
  importQualRestFor t

importQualRestFor : Token -> Parser (List String)
importQualRestFor TDot = defer
  advance
  x <- importIdent
  rest <- importQualRest
  deferPure (x :: rest)
importQualRestFor _ = deferPure []

importIdent : Parser String
importIdent = defer
  t <- peekP
  importIdentFor t

-- a path component: a lowercase module name, an Uppercase name (e.g.
-- `collections.HashMap`), or a keyword that is legal as a path component
-- (`test`, `data`, `type`).  `record` needs no arm of its own since #62 — it
-- lexes as a plain `TIdent` and the first arm takes it.
importIdentFor : Token -> Parser String
importIdentFor (TIdent x) = emit x
importIdentFor (TUpper x) = emit x
importIdentFor TTest = emit "test"
importIdentFor TData = emit "data"
importIdentFor TType = emit "type"
importIdentFor _ = failP "expected a module name in the import path"

importPathFor : List String -> Parser UsePath
importPathFor quals = defer
  t <- peekP
  importPathForT quals t

importPathForT : List String -> Token -> Parser UsePath
importPathForT quals TDotLBrace = defer
  advance
  ms <- sepBy1 importMember (expectTok TComma)
  optTrailingComma
  expectTok TRBrace
  noTrailingAlias "a selective import"
  deferPure (UseGroup quals ms)
importPathForT quals TDotStar = defer
  advance
  noTrailingAlias "a wildcard import"
  deferPure (UseWild quals)
importPathForT quals TAs = defer
  advance
  a <- aliasName
  deferPure (UseAlias quals a)
importPathForT quals _ = deferPure (UseName quals)

-- `import m.{a, b} as A` / `import m.* as A` are REJECTED, not silently ignored.
-- Both forms are self-contradictory: the group/wildcard says "bind these names
-- unqualified HERE", the alias says "bind them only under `A.`".  A module alias
-- (`import m as A`) already covers everything the module exports, and a member alias
-- (`import m.{a as b}`) covers renaming a single name — so neither form loses power.
noTrailingAlias : String -> Parser Unit
noTrailingAlias what = defer
  t <- peekP
  noTrailingAliasFor what t

noTrailingAliasFor : String -> Token -> Parser Unit
noTrailingAliasFor what TAs =
  failP
    "`as` cannot alias \{what}; write `import m as A` to alias the whole module"
noTrailingAliasFor _ _ = deferPure ()

importMember : Parser UseMember
importMember = defer
  s <- getPos
  t <- peekP
  importMemberFor s t

importMemberFor : Int -> Token -> Parser UseMember
importMemberFor s (TIdent x) = defer
  advance
  memberAliasOrNot s x False
importMemberFor s (TUpper x) = defer
  advance
  withAllOrNot s x
importMemberFor _ _ = failP "expected an imported name"

withAllOrNot : Int -> String -> Parser UseMember
withAllOrNot s x = defer
  t <- peekP
  withAllFor s x t

-- An Uppercase member is a TYPE, CONSTRUCTOR or INTERFACE, and none of those may be
-- aliased.  Impl coherence and constructor identity are resolved on the REAL name
-- globally, so binding one under a local alias would be a silent soundness hole, not a
-- rename.  Reject it here rather than accept-and-ignore.
withAllFor : Int -> String -> Token -> Parser UseMember
withAllFor s x TLParen = defer
  ctx <- contextP
  advance
  expectTok TDotDot
  expectTok TRParen
  q <- getPos
  noMemberAlias x
  deferPure (UseMember x True (locOfSpan ctx s q) None)
withAllFor s x _ = defer
  ctx <- contextP
  q <- getPos
  noMemberAlias x
  deferPure (UseMember x False (locOfSpan ctx s q) None)

noMemberAlias : String -> Parser Unit
noMemberAlias x = defer
  t <- peekP
  noMemberAliasFor x t

noMemberAliasFor : String -> Token -> Parser Unit
noMemberAliasFor x TAs =
  failP
    "`\{x}` is a type or constructor and cannot be aliased; import it under its own name"
noMemberAliasFor _ _ = deferPure ()

-- a value member's optional `as <alias>`: `import m.{a as b}` binds m's `a` under `b`.
memberAliasOrNot : Int -> String -> Bool -> Parser UseMember
memberAliasOrNot s x allCtors = defer
  t <- peekP
  memberAliasFor s x allCtors t

memberAliasFor : Int -> String -> Bool -> Token -> Parser UseMember
memberAliasFor s x allCtors TAs = defer
  ctx <- contextP
  advance
  a <- memberAliasName
  q <- getPos
  deferPure (UseMember x allCtors (locOfSpan ctx s q) (Some a))
memberAliasFor s x allCtors _ = defer
  ctx <- contextP
  q <- getPos
  deferPure (UseMember x allCtors (locOfSpan ctx s q) None)

-- A value member's alias is itself a value name ⇒ lowercase.
memberAliasName : Parser String
memberAliasName = defer
  t <- peekP
  memberAliasNameFor t

memberAliasNameFor : Token -> Parser String
memberAliasNameFor (TIdent x) = emit x
memberAliasNameFor (TUpper x) =
  failP
    "a value member's alias must be lowercase; `as \{x}` names a type or constructor"
memberAliasNameFor _ = failP "expected an alias after `as`"

-- A MODULE alias must be Uppercase.  It is referenced as `A.name`, which parses as a
-- field access on `A`; requiring uppercase keeps it unambiguous against `rec.field` on
-- a lowercase local (record fields are accessed with the same `.`).
aliasName : Parser String
aliasName = defer
  t <- peekP
  aliasNameFor t

aliasNameFor : Token -> Parser String
aliasNameFor (TUpper x) = emit x
aliasNameFor (TIdent x) =
  failP "a module alias must be capitalized; `as \{x}` is lowercase"
aliasNameFor _ = failP "expected an alias after `as`"

-- ── prop / test / bench declarations ─────────────────────────────────────
stringLitP : Parser String
stringLitP = defer
  t <- peekP
  stringLitFor t

stringLitFor : Token -> Parser String
stringLitFor (TString s) = emit s
stringLitFor _ = failP "expected a string literal"

-- A `prop`/`test` name is a static label, so a string with `\{…}` interpolation
-- is rejected at the keyword rather than falling through to a generic failure.
interpolatedNameMsg : String -> String
interpolatedNameMsg kw =
  "a `\{kw}` name must be a plain string literal, not an interpolated string"

propNameFor : Int -> Token -> Parser String
propNameFor propPos (TInterpOpen _) =
  fatalAtP (interpolatedNameMsg "prop") propPos
propNameFor _ t = stringLitFor t

parseProp : Bool -> Parser Decl
parseProp pub = defer
  ctx <- contextP
  propPos <- getPos
  expectTok TProp
  t <- peekP
  name <- propNameFor propPos t
  params <- many propParam
  expectTok TEqual
  body <- parseBody
  skipNewlines
  deferPure (DProp pub name params (locOfSpan ctx propPos (propPos + 1)) body)

propParam : Parser PropParam
propParam = defer
  ctx <- contextP
  expectTok TLParen
  s <- getPos
  name <- identNameP
  expectTok TColon
  ty <- parseTy
  expectTok TRParen
  deferPure (PropParam name (locOfSpan ctx s (s + 1)) noBinderId ty)

-- `TTest` at a decl head is ambiguous between the two things `test` can mean:
-- the start of a `test "…" = …` block, or an ordinary (but reserved, so
-- illegal) declaration name (`test = 2`, #646).  Capture the keyword's own
-- position BEFORE consuming it, then peek: a string literal confirms the
-- block production and we proceed as before; anything else means the user
-- wrote `test` as a plain name, so report it the same way #532/#630 report
-- every other reserved-word collision — `fatalP` (not `failP`) so the
-- message survives the enclosing `many`'s swallow-and-retry recovery, at the
-- captured `testPos` so the caret lands on `test`, not on whatever token
-- (`=`) happened to be where the string label was expected.
parseTest : Bool -> Parser Decl
parseTest pub = defer
  testPos <- getPos
  expectTok TTest
  t <- peekP
  parseTestRest pub testPos t

parseTestRest : Bool -> Int -> Token -> Parser Decl
parseTestRest pub testPos (TString _) = defer
  ctx <- contextP
  name <- stringLitP
  expectTok TEqual
  body <- parseBody
  skipNewlines
  deferPure (DTest pub name (locOfSpan ctx testPos (testPos + 1)) body)
parseTestRest _ testPos (TInterpOpen _) =
  fatalAtP (interpolatedNameMsg "test") testPos
parseTestRest _ testPos _ = fatalProblemAtP (ReservedKeyword "test") testPos

-- `bench "name" = expr` is removed: no verb and no runner ever consumed the
-- declaration, so it typechecked and then did nothing.  `bench` stays a lexer
-- keyword solely so this located message can name the replacement instead of a
-- generic parse failure — the same shape as `let mut` / `record` / `function`.
-- `fatalAtP` (not `failP`) so the message survives `parseProgram`'s enclosing
-- `many` recovery, at the `bench` token's own position.
benchRemovedMsg : String
benchRemovedMsg = "`bench` has been removed; delete the declaration"

parseBench : Bool -> Parser Decl
parseBench _ = defer
  benchPos <- getPos
  fatalAtP benchRemovedMsg benchPos

-- `effect Foo` declares a user/platform effect label (Phase 146 gap 2).
-- `effect Foo` (atomic), `effect Net Prefix` (domain-carrying).  The optional
-- domain is a bare UPPER after the label; only `Prefix` is accepted in v2.
parseEffect : Bool -> Parser Decl
parseEffect pub = defer
  ctx <- contextP
  expectTok TEffect
  s <- getPos
  name <- upperNameP
  q <- getPos
  dom <- effDomainP
  axes <- effAxesP
  skipNewlines
  deferPure (effectDeclUnstamped pub name dom axes (Some (locOfSpan ctx s q)))

-- A Product label's axis schema, `(Host : Prefix, Method : Set)`: each axis
-- named with the domain it is drawn from, in the order written, the first
-- being the primary axis a bare literal lifts into.  Only a Product carries
-- one; the typechecker refuses a schema on any other domain and a Product
-- without one.
effAxesP : Parser (List (String, String))
effAxesP = defer
  t <- peekP
  effAxesFor t

effAxesFor : Token -> Parser (List (String, String))
effAxesFor TLParen = defer
  advance
  axes <- sepBy1 effAxisP (expectTok TComma)
  expectTok TRParen
  deferPure axes
effAxesFor _ = deferPure []

effAxisP : Parser (String, String)
effAxisP = defer
  name <- upperNameOr "expected an axis name, as in `(Host : Prefix)`"
  expectTok TColon
  dom <- upperNameOr "expected a domain, as in `(Host : Prefix)`"
  deferPure (name, dom)

effDomainP : Parser (Option String)
effDomainP = defer
  t <- peekP
  effDomainFor t

effDomainFor : Token -> Parser (Option String)
effDomainFor (TUpper d) = defer
  advance
  deferPure (Some d)
effDomainFor _ = deferPure None

-- ── interface declarations ───────────────────────────────────────────────
parseInterface : Bool -> Bool -> Parser Decl
parseInterface pub isDefault = defer
  kw <- getPos
  expectTok TInterface
  t <- peekP
  deferWhen (t == TLParen) (fatalP ifaceConstraintsFirstMsg)
  named <- locatedUpperNameP ifaceNameWanted
  let name = fst named
  let nameLoc = snd named
  ps <- tyParamsP
  supers <- ifaceSuper
  methods <- ifaceBody kw
  -- #1110: the parser has a token stream, not a module id, so it builds every
  -- type declaration identity-less; resolve acquires it (`stampDeclOrigin`).
  deferPure
    (setDeclNameLoc
      nameLoc
      (dInterfaceUnresolved
        pub
        isDefault
        name
        (map fst ps)
        (map snd ps)
        supers
        methods))

-- optional `requires Iface a, …` superclass list
ifaceSuper : Parser (List Super)
ifaceSuper = defer
  t <- peekP
  ifaceSuperFor t

ifaceSuperFor : Token -> Parser (List Super)
ifaceSuperFor TRequires = defer
  advance
  sepBy1 ifaceSuperEntry (expectTok TComma)
ifaceSuperFor _ = deferPure []

ifaceSuperEntry : Parser Super
ifaceSuperEntry = defer
  (name, loc) <- ifaceNameP
  params <- many lowerNameP
  t <- peekP
  if startsSuperArg t then
    fatalP (superArgNotVariableMsg name)
  else
    deferPure (superUnresolved name params (Some loc))

-- The interface name of a `requires` entry, `Iface` or `M.Iface`, with its span.
ifaceNameP : Parser (String, Loc)
ifaceNameP = defer
  ctx <- contextP
  s <- getPos
  head <- upperNameOr ifaceNameWanted
  name <- upperQualTail head
  q <- getPos
  deferPure (name, locOfSpan ctx s q)

superArgNotVariableMsg : String -> ParseDiagnosticKind
superArgNotVariableMsg name =
  GenericParse
    "an argument of the superinterface `\{name}` must be a type variable of the interface being declared"

-- A token that begins a type other than a variable: an argument no superinterface takes.
startsSuperArg : Token -> Bool
startsSuperArg (TUpper _ | TLParen | TLBracket | TLt) = True
startsSuperArg _ = False

-- `where INDENT members DEDENT` body, or a marker interface (optional where).
-- `kw` is the `interface` keyword's token index, captured before it was
-- consumed, so the missing-`where` diagnostic can be re-attributed to the
-- header line (#1160) instead of to whatever token the parser tripped over.
ifaceBody : Int -> Parser (List IfaceMethod)
ifaceBody kw = defer
  t <- peekP
  ifaceBodyFor kw t

ifaceBodyFor : Int -> Token -> Parser (List IfaceMethod)
ifaceBodyFor _ TWhere = defer
  advance
  t <- peekP
  ifaceWhereBody t
ifaceBodyFor kw t
  | endsDecl t = defer
    skipNewlines
    deferPure []
  | t == TFatArrow = fatalP ifaceConstraintsFirstMsg
  | otherwise = fatalProblemAtP missingWhereIfaceMsg kw

ifaceWhereBody : Token -> Parser (List IfaceMethod)
ifaceWhereBody TIndent = defer
  advance
  ms <- ifaceMembers
  expectTok TDedent
  skipNewlines
  deferPure ms
ifaceWhereBody t
  | endsDecl t = defer
    skipNewlines
    deferPure []
  | otherwise = fatalP sameLineWhereIfaceMsg

-- A token that legitimately ENDS a declaration where a `where` block could
-- otherwise have started: end of line (marker interface / method-less impl),
-- a dedent closing an enclosing block, or end of file.  Anything else after a
-- header — or after its `where` — is a layout mistake, not a body (#1140/#1160);
-- a `_` arm returning an EMPTY member list swallows it, silently discarding
-- the declaration the user actually wrote.
endsDecl : Token -> Bool
endsDecl TNewline = True
endsDecl TDedent = True
endsDecl TEof = True
endsDecl _ = False

-- #1160.  `interface Shape a⏎  area : a -> Float` lexes as ONE logical line:
-- the header ends in `a`, which `canEndExpr` (LAYOUT-SEMANTICS §7.1), so the
-- deeper next line is absorbed as an application continuation rather than
-- heralding a block — the token stream never contains an INDENT to notice.
-- The parser therefore over-consumes `area` as another type parameter and only
-- trips on the `:`, one line past the real defect.  These messages are reported
-- at the HEADER KEYWORD instead (`fatalAtP`), which is the token that is
-- actually missing something.
missingWhereIfaceMsg : ParseDiagnosticKind
missingWhereIfaceMsg = MissingWhere "interface"

missingWhereImplMsg : ParseDiagnosticKind
missingWhereImplMsg = MissingWhere "impl"

-- #1140.  `where` only heralds a block when it ENDS a line (LAYOUT-SEMANTICS
-- §7.1/§9), so `interface Foo a where m : a -> String` opens no block at all and
-- `m` is not a member of anything.  Rejecting it here is deliberate: the old `_`
-- arm returned `[]`, registering an interface with ZERO methods and no
-- diagnostic, and the loss surfaced later as an unlocated "Method 'm' is not
-- part of interface 'Foo'" blaming a correct `impl`.
sameLineWhereIfaceMsg : ParseDiagnosticKind
sameLineWhereIfaceMsg = WhereSameLine "interface"

sameLineWhereImplMsg : ParseDiagnosticKind
sameLineWhereImplMsg = WhereSameLine "impl"

ifaceMembers : Parser (List IfaceMethod)
ifaceMembers = defer
  skipNewlines
  ifaceMembersLoop

ifaceMembersLoop : Parser (List IfaceMethod)
ifaceMembersLoop = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      parseOrElse ifaceMembersCons (deferPure []))
    pos)

ifaceMembersCons : Parser (List IfaceMethod)
ifaceMembersCons = defer
  m <- ifaceMember
  skipNewlines
  rest <- ifaceMembersLoop
  deferPure (m :: rest)

-- a method signature `name : ty`, or a clause of its default, which takes every
-- shape an impl method's clause does (`implMethodRest`)
-- #1499 / D2: the [s, q) token span brackets the method NAME alone, so a
-- declaration-site diagnostic about the method (`W-PRELUDE-METHOD-SHADOW`)
-- lands on the name token rather than on the enclosing `interface` header.
-- Like `located`, this follows the invocation location policy: `parse` uses
-- placeholder spans for method names and expression locations alike.
ifaceMember : Parser IfaceMethod
ifaceMember = defer
  ctx <- contextP
  s <- getPos
  name <- identNameP
  q <- getPos
  pats <- many parseParamPat
  t <- peekP
  ifaceMemberRest name (Some (locOfSpan ctx s q)) pats t

-- The position of the last token consumed that is not a layout token: a type wrapped
-- onto deeper lines ends in the dedents that close them.
lastCodePos : Parser Int
lastCodePos = ParserE (ctx pos => POk (codeBefore (contextTokens ctx) pos) pos)

codeBefore : Array Token -> Int -> Int
codeBefore toks pos = match peekTok toks (pos - 1)
  TNewline | TIndent | TDedent if pos > 1 => codeBefore toks (pos - 1)
  _ => pos - 1

ifaceMemberRest : String ->
  Option Loc ->
  List Pat ->
  Token ->
  Parser IfaceMethod
ifaceMemberRest name nameLoc _ TColon = defer
  advance
  ty <- sigTy
  end <- lastCodePos
  recordUnitStart 6 end
  deferPure (IfaceMethod name ty None nameLoc)
ifaceMemberRest name nameLoc pats t
  | startsClauseBody t = defer
    (ImplMethod _ ps body) <- implMethodRest name pats t
    let clause = FunClause ps body
    deferPure
      (IfaceMethod name (TyVar "_") (Some (MethodDefault [clause])) nameLoc)
  | otherwise = failP "expected `:`, `=` or `|` after the interface member name"

startsClauseBody : Token -> Bool
startsClauseBody TEqual = True
startsClauseBody TPipe = True
startsClauseBody TIndent = True
startsClauseBody _ = False

-- ── impl declarations ────────────────────────────────────────────────────
parseImpl : Bool -> Parser Decl
parseImpl pub = defer
  kw <- getPos
  expectTok TImpl
  t <- peekP
  implHead pub kw t

-- `impl Iface tyargs…`.  (Named impls — `impl name of Iface …` — have been
-- removed; a lowercase head or a stray `of` now yields a clean parse error.)
implHead : Bool -> Int -> Token -> Parser Decl
implHead pub kw (TUpper u) = defer
  ctx <- contextP
  s <- getPos
  advance
  n <- upperQualTail u
  q <- getPos
  d <- implRest pub kw n
  deferPure (setDeclNameLoc (locOfSpan ctx s q) d)
implHead _ _ (TIdent _) = failP namedImplRemovedMsg
implHead _ _ TLParen = fatalP implConstraintsFirstMsg
implHead _ _ _ = failP "expected an interface name after `impl`"

-- `impl Shape for Circle where`, as Rust writes it: without this the `for` is a
-- type variable, and the impl one with a type too many.
implForMsg : ParseDiagnosticKind
implForMsg =
  ForeignForm
    "the type of an `impl` follows its interface with no `for`, as in `impl Eq Point where`"
    None

-- Constraints written before the head, as a signature writes them.
implConstraintsFirstMsg : ParseDiagnosticKind
implConstraintsFirstMsg =
  GenericParse
    "an `impl` names its interface first and states its constraints after `requires`, as in `impl Eq (Box a) requires Eq a where`"

ifaceConstraintsFirstMsg : ParseDiagnosticKind
ifaceConstraintsFirstMsg =
  GenericParse
    "an `interface` is named first and states its superinterfaces after `requires`, as in `interface Ord a requires Eq a where`"

implRest : Bool -> Int -> String -> Parser Decl
implRest pub kw iface = defer
  next <- peekP
  implRestFrom pub kw iface next

implRestFrom : Bool -> Int -> String -> Token -> Parser Decl
implRestFrom _ _ _ (TIdent "for") = fatalP implForMsg
implRestFrom pub kw iface _ = defer
  tyargs <- many parseTyAtom
  reqs <- implRequires
  methods <- implBody kw
  deferPure (dImplUnresolved pub iface tyargs reqs methods)

namedImplRemovedMsg : String
namedImplRemovedMsg =
  "named impls (`impl name of Iface`) have been removed; write a plain `impl Iface`"

defaultImplRemovedMsg : String
defaultImplRemovedMsg = "`default impl` has been removed; write a plain `impl`"

-- optional `requires Iface tyargs…, …`
implRequires : Parser (List Require)
implRequires = defer
  t <- peekP
  implRequiresFor t

implRequiresFor : Token -> Parser (List Require)
implRequiresFor TRequires = defer
  advance
  sepBy1 implRequireEntry (expectTok TComma)
implRequiresFor _ = deferPure []

implRequireEntry : Parser Require
implRequireEntry = defer
  (iface, loc) <- ifaceNameP
  tys <- many parseTyAtom
  deferPure (requireUnresolved iface tys (Some loc))

-- `kw` is the `impl` keyword's token index — see `ifaceBody` for why the
-- missing-`where` diagnostic has to be re-attributed to it (#1160).
implBody : Int -> Parser (List ImplMethod)
implBody kw = defer
  t <- peekP
  implBodyFor kw t

implBodyFor : Int -> Token -> Parser (List ImplMethod)
implBodyFor _ TWhere = defer
  advance
  t <- peekP
  implWhereBody t
implBodyFor kw t
  | endsDecl t = defer
    skipNewlines
    deferPure []
  | t == TFatArrow = fatalP implConstraintsFirstMsg
  | otherwise = fatalProblemAtP missingWhereImplMsg kw

implWhereBody : Token -> Parser (List ImplMethod)
implWhereBody TIndent = defer
  advance
  ms <- implMethods
  expectTok TDedent
  skipNewlines
  deferPure ms
implWhereBody t
  | endsDecl t = defer
    skipNewlines
    deferPure []
  | otherwise = fatalP sameLineWhereImplMsg

implMethods : Parser (List ImplMethod)
implMethods = defer
  skipNewlines
  implMethodsLoop

implMethodsLoop : Parser (List ImplMethod)
implMethodsLoop = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      parseOrElse implMethodsCons (deferPure []))
    pos)

implMethodsCons : Parser (List ImplMethod)
implMethodsCons = defer
  m <- implMethod
  skipNewlines
  rest <- implMethodsLoop
  deferPure (m :: rest)

-- impl methods are `name pats = body` (multi-clause = repeated entries), and,
-- exactly like a top-level `parseFunOrSig` clause, may instead be a guarded
-- clause: a single `| cond = body` on the same line, or an INDENT block of
-- `| cond = body` arms.  An impl method's clause list is multi-clause-aware
-- downstream (`implDictPassMethods`/typecheck's per-name clause grouping),
-- so mirroring `parseFunOrSig`'s TIndent/TPipe arms is enough.
implMethod : Parser ImplMethod
implMethod = defer
  p <- getPos
  name <- identNameP
  pats <- many parseParamPat
  t <- peekP
  m <- implMethodRest name pats t
  recordUnitStart 2 p
  deferPure m

implMethodRest : String -> List Pat -> Token -> Parser ImplMethod
implMethodRest name pats TEqual = defer
  advance
  body <- parseBody
  deferPure (ImplMethod name pats body)
implMethodRest name pats TIndent = defer
  advance
  arms <- parseGuardArms
  body <- guardArmsWhereOpt arms
  expectTok TDedent
  deferPure (ImplMethod name pats body)
implMethodRest name pats TPipe = defer
  arm <- parseGuardArm
  deferPure (ImplMethod name pats (EGuards [arm]))
implMethodRest _ _ t =
  noPatternHere "expected `=` or `|` after the method head" t

-- a Haskell-style `where` scoping over ALL guard arms (it sits at the guards'
-- indentation, inside their INDENT block): `guards WHERE INDENT bindings DEDENT
-- newlines` → ELetGroup wrapping the EGuards.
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

-- ── data / record declarations ──────────────────────────────────────────
lowerNameP : Parser String
lowerNameP = defer
  t <- peekP
  lowerNameFor t

lowerNameFor : Token -> Parser String
lowerNameFor (TIdent x) = emit x
lowerNameFor _ = failP "expected a type parameter"

-- ── declared type-parameter kinds (EFFECTS-SEMANTICS §6.1/§6.2) ─────────
-- `TyParam ::= name | ( name : Kind )`, `Kind ::= Type | Effect | Kind ->
-- Kind | ( Kind )`, arrow right-associative.  `Type`/`Effect` are ordinary
-- capitalised identifiers matched only here, in kind position — they are NOT
-- keywords, so a type or constructor may still be called either of them.
--
-- All four parameterised heads (`data`/`newtype`/`type`/`interface`) bind
-- their parameters through `tyParamsP`, which is exactly the §6.2 table: an
-- `impl` head names types rather than binding parameters and never reaches
-- here, so it takes no annotation without any code saying so.
--
-- A malformed annotation fails with `failP`, so `many` un-consumes the `(`
-- and the head's own `expectTok` reports the position.  That is safe because
-- nothing else in these four heads may follow the parameter list with a `(`.
tyParamsP : Parser (List (String, Option KindAnn))
tyParamsP = many tyParamP

tyParamP : Parser (String, Option KindAnn)
tyParamP = defer
  t <- peekP
  tyParamFor t

tyParamFor : Token -> Parser (String, Option KindAnn)
tyParamFor TLParen = defer
  advance
  n <- lowerNameP
  expectTok TColon
  k <- kindP
  expectTok TRParen
  deferPure (n, Some k)
tyParamFor t = defer
  n <- lowerNameFor t
  deferPure (n, None)

kindP : Parser KindAnn
kindP = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      a <- kindAtomP
      t <- peekP
      kindArrowRest a t)
    pos)

kindArrowRest : KindAnn -> Token -> Parser KindAnn
kindArrowRest a TArrow = defer
  advance
  b <- kindP
  deferPure (KindArrow a b)
kindArrowRest a _ = deferPure a

kindAtomP : Parser KindAnn
kindAtomP = defer
  t <- peekP
  kindAtomFor t

kindAtomFor : Token -> Parser KindAnn
kindAtomFor (TUpper c)
  | c == "Type" = kindAtomEmit KindType
  | c == "Effect" = kindAtomEmit KindEffect
  | c == "Authority" = kindAuthorityP
  | otherwise = failP kindExpectedMsg
kindAtomFor TLParen = defer
  advance
  k <- kindP
  expectTok TRParen
  deferPure k
kindAtomFor _ = failP kindExpectedMsg

kindExpectedMsg : String
kindExpectedMsg =
  "expected a kind: `Type`, `Effect`, `Authority <Label>` or an arrow between them"

-- `Authority FileRead`: the parameter ranges over the declared domain of the
-- named effect label (EFFECTS-SEMANTICS §6.1).
kindAuthorityP : Parser KindAnn
kindAuthorityP = defer
  ctx <- contextP
  advance
  s <- getPos
  l <- upperNameP
  pat <- patternMarkP
  q <- getPos
  deferPure (kindAuthorityUnstamped l pat (Some (locOfSpan ctx s q)))

-- The `*` after a label that makes a binder range over the domain's patterns
-- only: `Authority FileWrite*`, `(dir : String @FileWrite*)`.
patternMarkP : Parser Bool
patternMarkP = defer
  t <- peekP
  patternMarkFor t

patternMarkFor : Token -> Parser Bool
patternMarkFor TStar = defer
  advance
  deferPure True
patternMarkFor _ = deferPure False

kindAtomEmit : KindAnn -> Parser KindAnn
kindAtomEmit k = defer
  advance
  deferPure k

parseData : DataVis -> Parser Decl
parseData vis = defer
  expectTok TData
  named <- locatedUpperNameP typeNameWanted
  let name = fst named
  let nameLoc = snd named
  ps <- tyParamsP
  bodyAndDerives <- dataBody name
  let variants = fst bodyAndDerives
  let blockDerives = snd bodyAndDerives
  outerDerives <- derivingClause
  skipNewlines
  deferPure
    (setDeclNameLoc
      nameLoc
      (setDataCtorLocs
        (map (c => c.pcLoc) variants)
        (dDataUnresolved
          vis
          name
          (map fst ps)
          (map snd ps)
          (map (c => c.pcVariant) variants)
          (map (c => c.pcBinders) variants)
          (combineDerives blockDerives outerDerives))))
-- block form may carry `deriving (…)` INSIDE the INDENT span (own line or
-- trailing the last constructor); that is captured by dataBody.  The inline
-- form leaves derives empty here and the trailing derivingClause picks it up.

-- block-form deriving (inside the INDENT) and inline-form deriving (after the
-- DEDENT) are mutually exclusive in practice; prefer whichever is non-empty.
combineDerives : List DeriveRef -> List DeriveRef -> List DeriveRef
combineDerives [] outer = outer
combineDerives block _ = block

-- inline (`= …`) or block (`INDENT = … DEDENT`) variant list.  Returns the
-- variants paired with any deriving names found INSIDE a block body (empty for
-- the inline form).
dataBody : String -> Parser (List ParsedCtor, List DeriveRef)
dataBody tyName = defer
  t <- peekP
  dataBodyFor tyName t

dataBodyFor : String -> Token -> Parser (List ParsedCtor, List DeriveRef)
dataBodyFor tyName TEqual = defer
  advance
  t <- peekP
  dataAfterEq tyName t
dataBodyFor tyName TIndent = defer
  advance
  expectTok TEqual
  vs <- dataVariantsN tyName
  derives <- derivingClause
  skipNewlines
  expectTok TDedent
  deferPure (vs, derives)
-- `deriving (…)` may sit INSIDE the block (the lexer keeps the indented
-- deriving line within the INDENT/DEDENT), so consume it before the DEDENT.
-- derivingClause stops at the RPAREN; skip its trailing NEWLINE so the DEDENT
-- is the next token.

dataBodyFor _ _ = deferPure ([], [])

-- After a header-line `=` (inline `data Foo = …`) the body is EITHER an inline
-- variant list on the same line, OR — the new multiline form — a line-final `=`
-- followed by an indented block whose variants each carry a leading `|`:
--   data Foo =
--     | Bar
--     | Baz
-- An INDENT here means the latter (the `=` was line-final).  The leading `|`
-- before the first variant is optional (lenient); the formatter always emits it.
-- `deriving (…)` inside the block is consumed before the DEDENT, mirroring the
-- old `TIndent` block form.
dataAfterEq : String -> Token -> Parser (List ParsedCtor, List DeriveRef)
dataAfterEq tyName TIndent = defer
  advance
  skipNewlines
  _ <- optPipe
  vs <- dataVariantsN tyName
  derives <- derivingClause
  skipNewlines
  expectTok TDedent
  deferPure (vs, derives)
dataAfterEq tyName _ = defer
  vs <- dataVariantsN tyName
  t <- peekP
  derives <- inlineTrailingDerives t
  deferPure (vs, derives)

-- A one-line `data X = A | B` may still carry `deriving (…)` on its own,
-- more-indented, next line — the lexer wraps that as an INDENT/DEDENT span
-- (mirroring the block form's own-line deriving) even though the header
-- itself never opened a block.
-- `newtype`: `deriving (…)` inline after the payload type, or on its own
-- more-indented next line, exactly as a one-line `data` accepts it.
newtypeDerives : Token -> Parser (List DeriveRef)
newtypeDerives TIndent = inlineTrailingDerives TIndent
newtypeDerives _ = derivingClause

inlineTrailingDerives : Token -> Parser (List DeriveRef)
inlineTrailingDerives TIndent = defer
  advance
  derives <- derivingClause
  skipNewlines
  expectTok TDedent
  deferPure derives
inlineTrailingDerives _ = deferPure []

-- Consume a leading `|` if present (the new multiline form's per-variant pipe
-- also prefixes the first variant); a no-op otherwise.
optPipe : Parser Unit
optPipe = defer
  t <- peekP
  optPipeFor t

optPipeFor : Token -> Parser Unit
optPipeFor TPipe = defer
  advance
  deferPure ()
optPipeFor _ = deferPure ()

-- Variant list with the tycon name in scope, so the anonymous short form
-- `data X = { … }` (a single brace-group, no ctor name, no `|`) can synthesize
-- a single named constructor whose name is the tycon name (`X`), flagged
-- `nameOmitted = True` so the printer round-trips the short form.  Any other
-- shape falls through to the normal `dataVariants` path.  A leading `{` is the
-- unambiguous trigger — no legal named/positional variant starts with `{`.
-- A constructor's existential binders (EFFECTS-SEMANTICS §4.1): kinded
-- parameters written between its name and its fields, `AnyHandle (p :
-- Authority FileRead) (Handle p)`.  They ride beside the variant until the
-- declaration is built, where they become `dataCtorBinders`.
type CtorBinders = List (String, KindAnn)

-- One constructor as parsed; `pcLoc` spans its name, `None` where the source
-- omits it.
data ParsedCtor = ParsedCtor {
  pcVariant : Variant,
  pcBinders : CtorBinders,
  pcLoc : Option Loc,
}

dataVariantsN : String -> Parser (List ParsedCtor)
dataVariantsN tyName = defer
  t <- peekP
  dataVariantsNFor tyName t

dataVariantsNFor : String -> Token -> Parser (List ParsedCtor)
dataVariantsNFor tyName TLBrace = defer
  fields <- parseNamedFields
  deferPure [
    ParsedCtor {
      pcVariant = Variant tyName (ConNamed fields True),
      pcBinders = [],
      pcLoc = None,
    },
  ]
dataVariantsNFor _ _ = dataVariants

dataVariants : Parser (List ParsedCtor)
dataVariants = defer
  v <- parseVariant
  rest <- variantsRest
  deferPure (v :: rest)

variantsRest : Parser (List ParsedCtor)
variantsRest = defer
  skipNewlines
  t <- peekP
  variantsRestFor t

variantsRestFor : Token -> Parser (List ParsedCtor)
variantsRestFor TPipe = defer
  advance
  v <- parseVariant
  rest <- variantsRest
  deferPure (v :: rest)
variantsRestFor _ = deferPure []

parseVariant : Parser ParsedCtor
parseVariant = defer
  (name, loc) <- locatedUpperNameP constructorWanted
  binders <- ctorBindersP
  payload <- parsePayload
  deferPure ParsedCtor {
    pcVariant = Variant name payload,
    pcBinders = binders,
    pcLoc = Some loc,
  }

-- `(p : Kind)` groups leading a constructor's fields.  Only an `Authority`
-- kind is an existential Medaka can open (a match arm gives it a fresh rigid
-- authority); any other kind here is refused with the reason, so a type or
-- row existential cannot parse as a silent no-op.  A group that is not a
-- kinded binder (`(String @p)`, `(p : String)`) fails softly and is read as
-- the payload it is.
ctorBindersP : Parser CtorBinders
ctorBindersP = many ctorBinderP

ctorBinderP : Parser (String, KindAnn)
ctorBinderP = defer
  t <- peekP
  t2 <- peek2P
  ctorBinderFor t t2

ctorBinderFor : Token -> Token -> Parser (String, KindAnn)
ctorBinderFor TLParen (TIdent _) = defer
  t3 <- peek3P
  ctorBinderColon t3
ctorBinderFor _ _ = failP "expected a constructor binder"

ctorBinderColon : Token -> Parser (String, KindAnn)
ctorBinderColon TColon = defer
  advance
  n <- lowerNameP
  expectTok TColon
  k <- kindP
  expectTok TRParen
  ctorBinderKind n k
ctorBinderColon _ = failP "expected a constructor binder"

ctorBinderKind : String -> KindAnn -> Parser (String, KindAnn)
ctorBinderKind n (k@(KindAuthority _ _ _ _)) = deferPure (n, k)
ctorBinderKind n k = defer
  pos <- getPos
  fatalAtP
    "a constructor may bind only an `Authority` existential, not `(\{n} : \{kindAnnSource k})`; declare `\{n}` on the type's head instead"
    pos

parsePayload : Parser ConPayload
parsePayload = defer
  t <- peekP
  payloadFor t

payloadFor : Token -> Parser ConPayload
payloadFor TLBrace = parseNamedPayload
payloadFor _ = defer
  tys <- many parseTyAtom
  deferPure (ConPos tys)

parseNamedPayload : Parser ConPayload
parseNamedPayload = defer
  fields <- parseNamedFields
  deferPure (ConNamed fields False)

-- The brace-group of a named-field payload: `{ f0 : T0, f1 : T1, … }`.  Shared
-- by the explicit-name form (`parseNamedPayload`) and the anonymous short form
-- (`data X = { … }`).
parseNamedFields : Parser (List Field)
parseNamedFields = defer
  expectTok TLBrace
  fields <- sepBy1 parseField (expectTok TComma)
  optTrailingComma
  expectTok TRBrace
  deferPure fields

parseField : Parser Field
parseField = defer
  name <- identNameP
  expectTok TColon
  t <- parseTy
  deferPure (Field name t)

-- `deriving (Name, …)`, after the variant/field block; optional
derivingClause : Parser (List DeriveRef)
derivingClause = defer
  skipNewlines
  t <- peekP
  derivingFor t

derivingFor : Token -> Parser (List DeriveRef)
derivingFor TDeriving = defer
  advance
  expectTok TLParen
  names <- sepBy1 derivedNameP (expectTok TComma)
  expectTok TRParen
  deferPure names
derivingFor _ = deferPure []

-- One name in a `deriving (…)` list, wrapped with its own token span so a
-- "cannot derive" diagnostic underlines the NAME.  Real only on the
-- `parseLocated` path (`parse` uses placeholder locations), the
-- same convention `TyCon`'s `Option Loc` already follows.
derivedNameP : Parser DeriveRef
derivedNameP = defer
  ctx <- contextP
  s <- getPos
  n <- upperNameOr "expected an interface name, as in `deriving (Eq)`"
  q <- getPos
  deferPure (DeriveRef n (Some (locOfSpan ctx s q)))

-- a decl body is an inline expr, or an INDENT block of statements: a single
-- expression statement unwraps to that expr; anything else becomes an EBlock
parseBody : Parser Expr
parseBody = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      parseOrElse indentedBody parseBodyExpr)
    pos)

-- an inline body expr, optionally followed by a Haskell-style `where` block:
-- `<expr> INDENT where INDENT bindings DEDENT NEWLINE DEDENT` → ELetGroup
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

parseWhereBindings : Parser (List (String, List Pat, Expr, Loc))
parseWhereBindings = defer
  skipNewlines
  whereBindingsLoop

whereBindingsLoop : Parser (List (String, List Pat, Expr, Loc))
whereBindingsLoop = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      parseOrElse whereBindingsCons (deferPure []))
    pos)

whereBindingsCons : Parser (List (String, List Pat, Expr, Loc))
whereBindingsCons = ParserE (ctx pos =>
  runPWith
    ctx
    (defer
      b <- parseWhereBinding
      skipNewlines
      rest <- whereBindingsLoop
      deferPure (b :: rest))
    pos)

parseWhereBinding : Parser (String, List Pat, Expr, Loc)
parseWhereBinding = defer
  ctx <- contextP
  p <- getPos
  name <- identNameP
  pats <- many parseParamPat
  t <- peekP
  b <- whereBindRest name pats t
  recordUnitStart 3 p
  deferPure (withBindSite (locOfSpan ctx p (p + 1)) b)

withBindSite : Loc -> (String, List Pat, Expr) -> (String, List Pat, Expr, Loc)
withBindSite site (name, pats, body) = (name, pats, body, site)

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
coalesceClauses : List (String, List Pat, Expr, Loc) -> List LetBind
coalesceClauses [] = []
coalesceClauses ((name, ps, b, site) :: rest) =
  coalesceGo name site [FunClause ps b] rest

coalesceGo : String ->
  Loc ->
  List FunClause ->
  List (String, List Pat, Expr, Loc) ->
  List LetBind
coalesceGo name site acc [] = [LetBind name (reverseL acc) site noBinderId]
coalesceGo name site acc ((n, ps, b, nsite) :: rest) =
  coalesceStep name site acc n ps b nsite rest

coalesceStep : String ->
  Loc ->
  List FunClause ->
  String ->
  List Pat ->
  Expr ->
  Loc ->
  List (String, List Pat, Expr, Loc) ->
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

-- skip layout noise (NEWLINE/INDENT/DEDENT) between top-level decls; recurse
-- through a do-continuation (see skipNewlines) to avoid a recursive-value cycle
skipNoise : Parser Unit
skipNoise = defer
  t <- peekP
  skipNoiseFor t

skipNoiseFor : Token -> Parser Unit
skipNoiseFor TNewline = afterNoise
skipNoiseFor TIndent = afterNoise
skipNoiseFor TDedent = afterNoise
skipNoiseFor _ = deferPure ()

afterNoise : Parser Unit
afterNoise = defer
  advance
  skipNoise

-- A line that closes a block stands at the column of an enclosing one, and what
-- encloses a declaration's blocks is the column of the [first] declaration.  A
-- deeper one is left over, for `unexpectedLeftoverMsg` to report.
inDeclColumn : Int -> Parser Unit
inDeclColumn first = ParserE (ctx pos =>
  if tokenColumn ctx pos <= tokenColumn ctx first then
    POk () pos
  else
    PErr (FailMsg (unexpectedTokenMsg (peekTok (contextTokens ctx) pos))) pos)

-- 0 for a token without a position: past the last one, or in a parse of tokens alone.
tokenColumn : ParseContext -> Int -> Int
tokenColumn ctx pos =
  let offs = contextOffsets ctx
  if pos < arrayLength offs then
    let off = fst (arrayGetUnsafe pos offs)
    let starts = contextLineStarts ctx
    off - arrayGetUnsafe (lineStartIndex starts off) starts
  else
    0

declThenNoise : Int -> Parser Decl
declThenNoise first = defer
  inDeclColumn first
  d <- parseDecl
  skipNoise
  deferPure d

parseProgram : Parser (List Decl)
parseProgram = defer
  skipNoise
  first <- getPos
  many (declThenNoise first)

-- ── Position side-channel ─────────────────────────────────────────────────
-- Three channels, surfaced for `medaka fmt`'s
-- comment-interleaving engine (`formatParsed`):
--   * decl_positions  — per top-level decl, a (line, end_line) pair, in source
--                        order;
--   * variant_lines   — start line of each `data` variant, flat across the file
--                        in decl order;
--   * last_content_line — the line of the last non-trivia token in the file.
-- These are computed *out of band* from the token/line arrays produced by
-- `tokenizeWithOffsetPairs`: parsing itself is untouched (the AST has no `loc`).  Each
-- decl is parsed with its start/end token index captured via `getPos`; lines
-- come from the parallel line array; variant start lines are re-derived from the
-- decl's token span (the data-body's depth-0 `=`/`|` separators).
-- Third field (#331, increment 1): the decl's NAME-token span, `None` only
-- when the name-finder can't locate one (`DUse` — see `declNameTokIdxAt`;
-- `DImpl`'s head now always resolves, to its head `TyCon` or the `impl`
-- keyword itself — F4/increment 5).  Additive — every existing consumer
-- reads only `declPosLine`/`declPosEndLine` (never a positional match on
-- `DeclPos`), so this is snapshot-invisible (`snapshot.mdk:renderDeclPos`
-- reads accessors only) and requires no change anywhere but this file and the
-- LSP consumers that want the real span.
-- Fourth field (#331, increment 2 — child-name spans, channel-first): the
-- ORDERED list of the decl's document-outline CHILD name-token `Loc`s (variant
-- ctors, record fields, interface/impl methods, the single let-bind), in the
-- EXACT order `syntax_queries.mdk:symbolPartsOfDecl` emits them.  `Some l` per child whose
-- name token was located, `None` where the finder missed (the LSP falls back to
-- the parent decl range for that child).  `[]` for decls with no outline
-- children.  Also additive/accessor-only, so still snapshot-invisible.
-- ⚠️ INVARIANT: this list's order/length must track `symbolPartsOfDecl`'s
-- child traversal exactly — guarded by `test/mcp_fixtures/child_spans.mdk`.
-- Parse one decl, capturing the (startTokIdx, endTokIdx) span around it.
declWithSpan : Parser (Decl, Int, Int)
declWithSpan = defer
  s <- getPos
  d <- parseDecl
  e <- getPos
  deferPure (d, s, e)

-- Program parse that records each decl's token span, mirroring parseProgram's
-- skipNoise + many declThenNoise but threading spans.
spanDeclThenNoise : Int -> Parser (Decl, Int, Int)
spanDeclThenNoise first = defer
  inDeclColumn first
  ds <- declWithSpan
  skipNoise
  deferPure ds

programWithSpans : Parser (List (Decl, Int, Int))
programWithSpans = defer
  skipNoise
  first <- getPos
  many (spanDeclThenNoise first)

-- Parse `src` and return the position side-channel alongside the decls.  The
-- non-panicking `parseWithPositionsOpt` does the work; this wrapper preserves the
-- panic-on-unparseable behaviour the compiler + `medaka fmt` rely on.
export
parseWithPositions : String -> (List Decl, Positions)
parseWithPositions src = optionOrPanic "parse error" (parseWithPositionsOpt src)

-- Backward-compatibility alias kept for callers in `compiler/tools/lint.mdk`'s
-- `lintFileDiagTriple` and `compiler/driver/medaka_cli.mdk`'s lint driver. See
-- docs/design/SOURCE-POSITION-DESIGN.md § "Increment 3 — unify the parse entry points
-- (I6)" for why the dual-tokenize design this replaced existed and was retired.
export
parseWithPositionsLocated : String -> (List Decl, Positions)
parseWithPositionsLocated src = parseWithPositions src

-- Non-panicking positions parse for strict callers. Returns `None` when the source
-- doesn't parse (instead of `panic "parse error"`), so definition
-- / inlayHint use this strict path without crashing the whole server —
-- files are unparseable constantly mid-edit.
export
parseWithPositionsOpt : String -> Option (List Decl, Positions)
parseWithPositionsOpt src =
  stageBump "parse.positions"
  match tokenizeWithOffsetPairs src
    (tokList, offPairList) => parseWithPositionsOptPairs src tokList offPairList

-- `parseWithPositionsOpt` over an ALREADY-tokenized stream: `tokList` and
-- `offPairList` must be `tokenizeWithOffsetPairs src`.  Lets a caller that has
-- lexed the source once (fmt) parse it without a second lexing pass.
export
parseWithPositionsOptPairs : String ->
  List Token ->
  List (Int, Int) ->
  Option (List Decl, Positions)
parseWithPositionsOptPairs src tokList offPairList =
  map
    (parsed => (parsedDecls parsed, parsedPositions parsed))
    (parseSourceSyntaxPairs src tokList offPairList)

export
parseSourceSyntaxPairs : String ->
  List Token ->
  List (Int, Int) ->
  Option ParsedSource
parseSourceSyntaxPairs src tokList offPairList =
  let ctx =
    newParseContextWith
      LocatedSyntax
      src
      (arrayFromList tokList)
      (arrayFromList offPairList)
  match runPWith ctx programWithSpans 0
    POk spans pos if isEofTok (peekTok (contextTokens ctx) pos) =>
      Some (publishSource ctx spans)
    _ => None

publishSource : ParseContext -> List (Decl, Int, Int) -> ParsedSource
publishSource ctx spans =
  let (commas, units) = contextCues ctx
  makeParsedSource
    (map ((d, _s, _e) => d) spans)
    (positionsFromSpans
      (contextLineStarts ctx)
      (contextTokens ctx)
      (contextOffsets ctx)
      spans)
    (makeParseMetadata commas units)

export
parseSource : String -> Result ParseDiagnostic ParsedSource
parseSource src = match tokenizeWithOffsetPairs src
  (toks, pairs) => parseSourcePairs src toks pairs

export
parseSourcePairs : String ->
  List Token ->
  List (Int, Int) ->
  Result ParseDiagnostic ParsedSource
parseSourcePairs src tokList offPairs =
  parseSourcePairsWithIndex src tokList offPairs (() => indexSource src)

export
parseSourcePairsWithIndex : String ->
  List Token ->
  List (Int, Int) ->
  (Unit -> SourceIndex) ->
  Result ParseDiagnostic ParsedSource
parseSourcePairsWithIndex src tokList offPairs index =
  let toks = arrayFromList tokList
  let offs = arrayFromList (map fst offPairs)
  let ends () = arrayFromList (map snd offPairs)
  match prescanErrorWithEnds src index toks offs ends
    Some e => Err (parseErrorDiagnostic e)
    None =>
      let ctx = newParseContext src toks (arrayFromList offPairs)
      match runPWith ctx programWithSpans 0
        POk spans pos if isEofTok (peekTok toks pos) =>
          Ok (publishSource ctx spans)
        POk _ pos =>
          Err
            (parseErrorDiagnostic
              (deepenLeftover
                ctx
                src
                index
                toks
                offs
                (ends ())
                (stringLength src)
                pos))
        PErr f pos =>
          let (said, at) = reportedFailure ctx f pos
          Err
            (parseErrorDiagnostic
              (mkLocated src index toks offs (ends ()) (failProblem said) at))
        PFatal f pos =>
          let (said, at) = reportedFatal ctx f pos
          Err
            (parseErrorDiagnostic
              (mkLocated src index toks offs (ends ()) (failProblem said) at))

export
parseDeclAt : ParseContext -> Int -> PR Decl
parseDeclAt ctx pos =
  let saved = mark ctx
  forgetDiscarded ctx
  match runPWith ctx parseDecl pos
    r@(POk _ _) => r
    r =>
      rewind saved
      r

-- Check that the parse consumed all tokens (no trailing garbage), panic on error.
resultDecls : Array Token -> PR (List Decl) -> List Decl
resultDecls _ (PErr _ _) = panic "parse error"
resultDecls _ (PFatal _ _) = panic "parse error"
resultDecls toks (POk ds pos)
  | isEofTok (peekTok toks pos) = ds
  | otherwise = panic "parse error"

-- A lexer error (unterminated string / block comment, invalid escape, stray
-- character) reaches the token stream as a terminal `TLexError msg` (see
-- `firstLexError` below).  The panicking entry must surface THAT specific
-- message rather than the generic "parse error" the grammar's own failure
-- produces once it runs off the end of a truncated/garbled token stream —
-- otherwise a parser-only caller (no `firstLexError` pre-scan of its own,
-- e.g. `compiler/entries/parse_main.mdk`) degrades every lexer error to the
-- same uninformative string, while `parseResult` (used by the CLI `check`
-- path) already special-cases it.  Shares `firstLexError` with `parseResult`
-- so both entries agree on wording.
export
parse : String -> List Decl
parse src =
  let toks = arrayFromList (tokenize src)
  match firstLexError toks 0
    Some (_, kind) => panic (renderParseProblem kind)
    None => resultDecls toks (runP parseProgram toks 0)

-- Parse with real expression locations and the syntax-only guard policy.
export
parseLocated : String -> List Decl
parseLocated src = match tokenizeWithOffsetPairs src
  (tokList, offPairs) =>
    let toks = arrayFromList tokList
    let ctx =
      newParseContextWith LocatedSyntax src toks (arrayFromList offPairs)
    resultDecls toks (runPWith ctx parseProgram 0)

-- ── Structured parse errors (non-panicking entry) ───────────────────────────
-- The LSP prerequisite (Stage 4 task #24): a parser should yield errors as
-- DATA, not abort.  The combinator already threads errors as values internally
-- (`PR a = POk | PErr PFail Int | PFatal PFail Int`); only the top boundary (`resultDecls`,
-- `parseWithPositions`) panics on `PErr` / leftover tokens.  `parseResult` is a
-- purely-additive non-panicking entry: it returns the same parse on success and
-- a located, structured `ParseError` on failure, leaving `parse` byte-identical.
--
-- Compatibility accessors expose one-based lines and zero-based codepoint columns.
-- The strict result retains diagnostic identity, full ranges and suggested edits.
-- Non-panicking analog of `resultDecls`: turn a finished parse into a structured
-- result.  `PErr msg pos` → located error at `pos`; a `POk` that did not consume
-- through `TEof` → "parse error" at the first leftover token (mirroring the
-- OCaml oracle, which reports the cursor where the grammar got stuck).
resultDeclsResult : ParseContext ->
  String ->
  (Unit -> SourceIndex) ->
  Array Token ->
  Array Int ->
  (Unit -> Array Int) ->
  Int ->
  PR (List Decl) ->
  Result ParseError (List Decl)
resultDeclsResult ctx src index toks offs ends _ (PErr f pos) =
  let (said, at) = reportedFailure ctx f pos
  Err (mkLocated src index toks offs (ends ()) (failProblem said) at)
resultDeclsResult ctx src index toks offs ends _ (PFatal f pos) =
  let (said, at) = reportedFatal ctx f pos
  Err (mkLocated src index toks offs (ends ()) (failProblem said) at)
resultDeclsResult ctx src index toks offs ends srcLen (POk ds pos)
  | isEofTok (peekTok toks pos) = Ok ds
  | otherwise =
    Err (deepenLeftover ctx src index toks offs (ends ()) srcLen pos)

deepenLeftover : ParseContext ->
  String ->
  (Unit -> SourceIndex) ->
  Array Token ->
  Array Int ->
  Array Int ->
  Int ->
  Int ->
  ParseError
deepenLeftover ctx src index toks offs ends srcLen pos =
  -- What the parse that stopped at [pos] gave up on past it: an argument or
  -- a statement that failed further on is why the declaration ended here.
  let before = discardedBeyond ctx pos
  let saved = mark ctx
  forgetDiscarded ctx
  let result = runPWith ctx parseDecl pos
  rewind saved
  let located (f, at) = mkLocated src index toks offs ends (failProblem f) at
  let leftover _ = match before
    Some found => located found
    None =>
      mkLocated
        src
        index
        toks
        offs
        ends
        (GenericParse (unexpectedLeftoverMsg src toks offs srcLen pos))
        pos
  match result
    PFatal f pos2 => located (reportedFatal ctx f pos2)
    PErr f pos2 =>
      let deepest = reportedFailure ctx f pos2
      let further = match before
        Some found => snd found > snd deepest
        None => False
      if snd deepest > pos && not further then located deepest else leftover ()
    POk _ _ => leftover ()

mkLocated : String ->
  (Unit -> SourceIndex) ->
  Array Token ->
  Array Int ->
  Array Int ->
  ParseDiagnosticKind ->
  Int ->
  ParseError
mkLocated src index toks offs ends kind pos =
  let srcLen = stringLength src
  match (
    rawStringEndedEarly src index toks offs (() => ends),
    rawLiteralAfterDot src toks offs pos,
  )
    (Some early, _) => ParseError early
    (None, Some lit) =>
      ParseError
        (locateTokenDiagnostic
          index
          toks
          offs
          ends
          srcLen
          RawStringAfterDot
          lit)
    (None, None) =>
      let (at, said) =
        optionOr
          (pos, leadingColonKind src toks offs srcLen kind pos)
          (foreignSyntax toks offs pos kind)
      ParseError (locateTokenDiagnostic index toks offs ends srcLen said at)

-- A signature whose `:` begins the next line, as Haskell writes `::`, fails
-- wherever the layout ends the name's line; the fix is the line break's
-- place, which no expectation names.
leadingColonKind : String ->
  Array Token ->
  Array Int ->
  Int ->
  ParseDiagnosticKind ->
  Int ->
  ParseDiagnosticKind
leadingColonKind src toks offs srcLen (GenericParse base) pos
  | peekTok toks pos == TColon
    && isSome (leadingIndentAt src (locateOffset toks offs srcLen pos)) =
    let name = optionOr "f" (nameBefore toks (pos - 1))
    GenericParse
      "\{base}; a line cannot start with `:`, so put it at the end of the previous line, as in `\{name} :` then the indented type"
leadingColonKind _ _ _ _ kind _ = kind

-- The name the line before ends with, past the layout tokens between.
nameBefore : Array Token -> Int -> Option String
nameBefore toks i
  | i < 0 = None
  | otherwise = match peekTok toks i
    TIdent n => Some n
    TNewline => nameBefore toks (i - 1)
    TIndent => nameBefore toks (i - 1)
    TDedent => nameBefore toks (i - 1)
    _ => None

-- Is the char at `offset` the first non-whitespace character on its line?  If
-- so, return `Some col` where `col` is its (0-based, tab-not-expanded — same
-- convention as `offsetToLineCol`) column; otherwise `None`.  Used to detect a
-- leftover-token parse error caused by a misindented line (dedented to a
-- column that doesn't match any enclosing block) so the message can hint at
-- the fix instead of just naming the unexpected token.
leadingIndentAt : String -> Int -> Option Int
leadingIndentAt src offset =
  let chars = stringToChars src
  let lineStart = leadingIndentLineStart chars (offset - 1)
  if leadingIndentAllBlank chars lineStart offset then
    Some (offset - lineStart)
  else
    None

leadingIndentLineStart : Array Char -> Int -> Int
leadingIndentLineStart chars i
  | i < 0 = 0
  | arrayGetUnsafe i chars == '\n' || arrayGetUnsafe i chars == '\r' = i + 1
  | otherwise = leadingIndentLineStart chars (i - 1)

leadingIndentAllBlank : Array Char -> Int -> Int -> Bool
leadingIndentAllBlank chars i0 limit = go i0
  where
    go i
      | i >= limit = True
      | otherwise = match arrayGetUnsafe i chars
        ' ' => go (i + 1)
        '\t' => go (i + 1)
        _ => False

-- Build the leftover-token "unexpected `X`" message, appending an
-- indentation-aware hint when the token is the sole content that dedented
-- this line to a column that doesn't line up with the surrounding block.
unexpectedLeftoverMsg : String ->
  Array Token ->
  Array Int ->
  Int ->
  Int ->
  String
unexpectedLeftoverMsg src toks offs srcLen pos =
  let base = unexpectedTokenMsg (peekTok toks pos)
  let offset = locateOffset toks offs srcLen pos
  match leadingIndentAt src offset
    Some col if col > 0 => leadingIndentMsg (peekTok toks pos) base col
    _ => base

-- `->` is deliberately absent from the leading-operator continuation set
-- (LAYOUT-SEMANTICS.md §5 excludes arrows on both the leading and trailing
-- sides). So a line that
-- starts with `->` is rejected at ANY indentation — the generic
-- "indentation doesn't match" message is false here (re-indenting can never
-- fix it) and names the wrong root cause (#66). Name the true one and the
-- real fix: put `->` at the end of the previous line instead, where it
-- heralds the indented continuation the writer wanted.
leadingIndentMsg : Token -> String -> Int -> String
leadingIndentMsg TArrow base _col =
  "\{base}; a line cannot start with `->`, so put it at the end of the previous line, as in `f : Int ->` then an indented `Int`"
leadingIndentMsg _ base col =
  "\{base}; this line is indented to column \{intToString col}, which matches no enclosing block"

-- A lexer error (unterminated string / block comment, invalid escape, stray
-- character) is surfaced as a terminal `TLexError msg` token carrying the
-- offending offset (in the parallel offset array) rather than a raw panic.
-- Detecting it here — before the grammar runs — lets it flow through the SAME
-- located `ParseError` path as a real parse error, so the driver renders it
-- `file:L:C: msg` (identical treatment to `unexpected '/='`).  Returns the token
-- index + message of the first such token, or `None`.
firstLexError : Array Token -> Int -> Option (Int, ParseDiagnosticKind)
firstLexError toks i
  | i >= arrayLength toks = None
  | otherwise = match peekTok toks i
    TLexError msg => Some (i, msg)
    _ => firstLexError toks (i + 1)

-- Parse `src`, returning `Ok decls` or a structured, located `Err ParseError`.
-- Purely additive: does NOT touch the panicking `parse` path the happy-path
-- drivers (check / eval / fmt) rely on.
export
parseResult : String -> Result ParseError (List Decl)
parseResult src = parseLexed UnlocatedChecked src (lexSource src)

-- `parseResult` over an ALREADY-tokenized stream: `tokList` and `offPairs` must
-- be `tokenizeWithOffsetPairs src` (its pair starts are `tokenizeWithOffsets`'s
-- offsets).  Lets a caller that has lexed the source once reuse the tokens.
export
parseResultPairs : String ->
  List Token ->
  List (Int, Int) ->
  Result ParseError (List Decl)
parseResultPairs src tokList offPairs =
  parseResultWith UnlocatedChecked src tokList offPairs

-- Strict parsing with real expression locations and structured errors.
export
parseLocatedResult : String -> Result ParseError (List Decl)
parseLocatedResult src = parseLexed LocatedChecked src (lexSource src)

export
prescanError : String ->
  (Unit -> SourceIndex) ->
  Array Token ->
  Array Int ->
  Array Int ->
  Option ParseError
prescanError src index toks offs ends =
  prescanErrorWithEnds src index toks offs (() => ends)

-- End offsets are needed only when a diagnostic is located, not by the scan.
prescanErrorWithEnds : String ->
  (Unit -> SourceIndex) ->
  Array Token ->
  Array Int ->
  (Unit -> Array Int) ->
  Option ParseError
prescanErrorWithEnds src index toks offs ends =
  stageBump "parse.prescan"
  map ParseError (prescanDiagnostic src index toks offs ends (stringLength src))

-- `prescanError` over the `tokenizeWithOffsetPairs` shape that `fmt` holds.
export
prescanErrorPairs : String -> List Token -> List (Int, Int) -> Option ParseError
prescanErrorPairs src tokList offPairs =
  prescanErrorPairsWithIndex src tokList offPairs (() => indexSource src)

export
prescanErrorPairsWithIndex : String ->
  List Token ->
  List (Int, Int) ->
  (Unit -> SourceIndex) ->
  Option ParseError
prescanErrorPairsWithIndex src tokList offPairs index = prescanErrorWithEnds
  src
  index
  (arrayFromList tokList)
  (arrayFromList (map fst offPairs))
  (() => arrayFromList (map snd offPairs))

-- Shared body of `parseResult` / `parseLocatedResult`: the pre-scans, then the
-- grammar, over an ALREADY-tokenized stream.  Split out so the located entry
-- does not have to tokenize a second time (the loader parses every module in
-- the graph through it).
parseResultWith : ParseMode ->
  String ->
  List Token ->
  List (Int, Int) ->
  Result ParseError (List Decl)
parseResultWith mode src tokList offList =
  parseResultOver
    mode
    src
    (lineStartsOf src)
    (arrayFromList tokList)
    (arrayFromList (map fst offList))
    (arrayFromList offList)

-- `parseResultWith` over the arrays the lexer built, with the line starts read
-- off the characters it holds.
parseLexed : ParseMode -> String -> LexedSource -> Result ParseError (List Decl)
parseLexed mode src lexed =
  parseResultOver
    mode
    src
    (lineStartsOfChars lexed.lexChars)
    lexed.lexTokens
    lexed.lexStarts
    lexed.lexSpans

-- [toks], [offs] and [spans] are the tokens of `src`, their start offsets and
-- their (start, end) offsets; [lineStarts] is `lineStartsOf src`.
parseResultOver : ParseMode ->
  String ->
  Array Int ->
  Array Token ->
  Array Int ->
  Array (Int, Int) ->
  Result ParseError (List Decl)
parseResultOver mode src lineStarts toks offs spans =
  let ends () =
    arrayMakeWith (arrayLength spans) (i => snd (arrayGetUnsafe i spans))
  let index () = indexSource src
  match prescanErrorWithEnds src index toks offs ends
    Some e => Err e
    None =>
      let ctx = newParseContextLines mode src lineStarts toks spans
      resultDeclsResult
        ctx
        src
        index
        toks
        offs
        ends
        (stringLength src)
        (runPWith ctx parseProgram 0)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_locate") ((mem "locateOffset" false) (mem "locateTokenDiagnostic" false))))
(DUse false (UseGroup ("frontend" "parse_hints") ((mem "prescanDiagnostic" false) (mem "matchContinuationHint" false) (mem "rawLiteralAfterDot" false) (mem "rawStringEndedEarly" false) (mem "letMutRemovedMsg" false) (mem "isLineEndTok" false) (mem "isBracketOpenTok" false) (mem "isBracketCloseTok" false))))
(DUse false (UseGroup ("frontend" "parse_foreign") ((mem "foreignSyntax" false) (mem "recordNeedsCtorMsg" false))))
(DUse false (UseGroup ("frontend" "parse_engine") ((mem "PR" true) (mem "PFail" true) (mem "ParserE" true) (mem "Parser" false) (mem "ParseContext" false) (mem "ParseMark" false) (mem "ParseMode" true) (mem "newParseContext" false) (mem "newParseContextWith" false) (mem "newParseContextLines" false) (mem "runPWith" false) (mem "runP" false) (mem "contextTokens" false) (mem "contextOffsets" false) (mem "contextLineStarts" false) (mem "contextHasTab" false) (mem "contextP" false) (mem "getPos" false) (mem "peekTok" false) (mem "peekP" false) (mem "peek2P" false) (mem "peek3P" false) (mem "peek4P" false) (mem "advance" false) (mem "emit" false) (mem "expectTok" false) (mem "failP" false) (mem "fatalP" false) (mem "fatalProblemAtP" false) (mem "fatalAtP" false) (mem "failProblem" false) (mem "orElse" false "parseOrElse") (mem "orElseFrom" false) (mem "orElseFromMissed" false) (mem "many" false) (mem "sepBy1" false) (mem "sepThen" false) (mem "mark" false) (mem "rewind" false) (mem "locOfSpan" false) (mem "spanLoc" false) (mem "depthOf" false) (mem "withDepth" false) (mem "recordTrailingComma" false) (mem "recordUnitStart" false) (mem "forgetLatestUnitStart" false) (mem "contextCues" false) (mem "unexpectedTokenMsg" false) (mem "forgetDiscarded" false) (mem "discardedBeyond" false) (mem "reportedFailure" false) (mem "reportedFatal" false) (mem "noteDiscarded" false) (mem "renderFail" false))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "ParsedSource" false) (mem "makeParsedSource" false) (mem "makeParseMetadata" false) (mem "parsedDecls" false) (mem "parsedPositions" false))))
(DUse true (UseGroup ("frontend" "parse_result") ((mem "ParseError" true) (mem "parseErrorDiagnostic" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "ParseDiagnosticKind" true) (mem "renderParseProblem" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "lineStartsOf" false) (mem "lineStartsOfChars" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "guardMiss" false) (mem "holdsPlace" false) (mem "writtenLoc" false) (mem "placedPat" false) (mem "OpPlace" true) (mem "TyConOrigin" true) (mem "noBinderId" false) (mem "unminted" false) (mem "negateLiteral" false) (mem "DeriveRef" true) (mem "Lit" true) (mem "Ty" true) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "effAtomAt" false) (mem "effectDeclUnstamped" false) (mem "KindAnn" true) (mem "Constraint" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "Loc" true) (mem "noDeclLoc" false) (mem "UseMember" true) (mem "UsePath" true) (mem "useMemberOrigin" false) (mem "useMemberAlias" false) (mem "qualifiedLocal" false) (mem "tyConUnresolved" false) (mem "tyConBuiltin" false) (mem "dDataUnresolved" false) (mem "externDataUnresolved" false) (mem "kindAnnSource" false) (mem "kindAuthorityUnstamped" false) (mem "dTypeAliasUnresolved" false) (mem "dNewtypeUnresolved" false) (mem "dInterfaceUnresolved" false) (mem "setDataCtorLocs" false) (mem "setDeclNameLoc" false) (mem "dImplUnresolved" false) (mem "constraintUnresolved" false) (mem "superUnresolved" false) (mem "requireUnresolved" false) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "ExternBind" true) (mem "Attr" true) (mem "Route" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "LexedSource" true) (mem "lexSource" false) (mem "tokenize" false) (mem "tokenizeWithOffsetPairs" false) (mem "isThenTok" false))))
(DUse true (UseGroup ("frontend" "parse_positions") ((mem "DeclPos" true) (mem "Positions" true) (mem "positionsDecls" false) (mem "positionsVariantLines" false) (mem "positionsLastContentLine" false) (mem "positionsChainLines" false) (mem "declPosLine" false) (mem "declPosEndLine" false) (mem "declPosNameLoc" false) (mem "declPosChildLocs" false))))
(DUse false (UseGroup ("frontend" "parse_positions") ((mem "positionsFromSpans" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "lineStartIndex" false))))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "isDeferTok" false) (mem "isEofTok" false) (mem "isEqualTok" false) (mem "isCloseDelim" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "joinWith" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("support" "char") ((mem "isUpper" false))))
(DTypeSig false "located" (TyFun (TyApp (TyCon "Parser") (TyCon "Expr")) (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "located" ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "p")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "spanLoc") (EVar "s")) (EVar "q"))) (ELam ((PVar "loc")) (EApp (EVar "deferPure") (EApp (EApp (EVar "ELoc") (EVar "loc")) (EVar "e"))))))))))))
(DTypeSig false "identNameP" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "identNameP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "identNameFor") (EVar "t")))))
(DTypeSig false "identNameFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "identNameFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "identNameFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected an identifier"))))
(DTypeSig false "optTrailingComma" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "optTrailingComma" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "optTrailingCommaFor") (EVar "t")))))
(DTypeSig false "optTrailingCommaFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "optTrailingCommaFor" ((PCon "TComma")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "recordTrailingComma") (EVar "p")))))))
(DFunDef false "optTrailingCommaFor" (PWild) (EApp (EVar "deferPure") (ELit LUnit)))
(DTypeSig false "optTrailingCommaTuple" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "optTrailingCommaTuple" ((PList PWild)) (EApp (EVar "deferPure") (ELit LUnit)))
(DFunDef false "optTrailingCommaTuple" (PWild) (EVar "optTrailingComma"))
(DTypeSig false "skipNewlines" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "skipNewlines" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "skipNlFor") (EVar "t")))))
(DTypeSig false "skipNlFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "skipNlFor" ((PCon "TNewline")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EVar "skipNewlines"))))
(DFunDef false "skipNlFor" (PWild) (EApp (EVar "deferPure") (ELit LUnit)))
(DTypeSig false "parseExpr" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseExpr" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseAssign")) (ELam ((PVar "e")) (EApp (EVar "annotOpt") (EVar "e"))))) (EVar "pos")))))
(DTypeSig false "parseAssign" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseAssign" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseLam")) (ELam ((PVar "e")) (EApp (EVar "assignOpt") (EVar "e"))))) (EVar "pos")))))
(DTypeSig false "assignTail" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "assignTail" ((PVar "lhs")) (EApp (EVar "located") (EApp (EVar "assignTailRaw") (EVar "lhs"))))
(DTypeSig false "assignTailRaw" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "assignTailRaw" ((PVar "lhs")) (EApp (EApp (EVar "$core.deferThen") (EVar "operatorPlace")) (ELam ((PVar "op")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColonEq"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseRhsExpr")) (ELam ((PVar "rhs")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "EBinOp") (ELit (LString ":="))) (EVar "lhs")) (EVar "rhs")) (EVar "op"))))))))))
(DTypeSig false "operatorPlace" (TyApp (TyCon "Parser") (TyCon "OpPlace")))
(DFunDef false "operatorPlace" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EApp (EApp (EVar "placeOfToken") (EVar "ctx")) (EVar "pos"))) (EVar "pos")))))
(DTypeSig false "placeOfToken" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyCon "OpPlace"))))
(DFunDef false "placeOfToken" ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "OpPlace") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (EVar "unminted")))
(DTypeSig false "annotOpt" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "annotOpt" ((PVar "e")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos")) (arm (PCon "TColon") () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EApp (EVar "annotTail") (EVar "e"))) (EApp (EVar "deferPure") (EVar "e")))) (EVar "pos"))) (arm PWild () (EApp (EApp (EVar "POk") (EVar "e")) (EVar "pos")))))))
(DTypeSig false "assignOpt" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "assignOpt" ((PVar "e")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos")) (arm (PCon "TColonEq") () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "assignTail") (EVar "e"))) (EVar "pos"))) (arm PWild () (EApp (EApp (EVar "POk") (EVar "e")) (EVar "pos")))))))
(DTypeSig false "annotTail" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "annotTail" ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColon"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "annotTy")) (ELam ((PVar "t")) (EApp (EVar "deferPure") (EApp (EApp (EVar "EAnnot") (EVar "e")) (EVar "t"))))))))
(DTypeSig false "annotTy" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "annotTy" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseTyFun")) (EVar "pos")) (arm (PCon "POk" (PVar "lhs") (PVar "q")) () (EApp (EApp (EApp (EApp (EApp (EVar "annotConstraint") (EVar "ctx")) (EVar "pos")) (EVar "lhs")) (EVar "q")) (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "q")))) (arm (PVar "r") () (EVar "r"))))))
(DTypeSig false "annotConstraint" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyFun (TyCon "Ty") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "PR") (TyCon "Ty"))))))))
(DFunDef false "annotConstraint" ((PVar "ctx") (PVar "start") (PVar "lhs") (PVar "q") (PCon "TFatArrow")) (EBlock (DoLet false false (PVar "saved") (EApp (EVar "mark") (EVar "ctx"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "constraintTail") (EVar "start")) (EVar "lhs"))) (EVar "q")) (arm (PCon "PErr" (PVar "f") (PVar "at")) () (EBlock (DoExpr (EApp (EVar "rewind") (EVar "saved"))) (DoExpr (EApp (EApp (EApp (EVar "noteDiscarded") (EVar "ctx")) (EApp (EVar "annotatedParamFail") (EVar "f"))) (EVar "at"))) (DoExpr (EApp (EApp (EVar "POk") (EVar "lhs")) (EVar "q"))))) (arm (PCon "PFatal" (PCon "FailExpect" (PVar "x") (PVar "t")) (PVar "at")) () (EBlock (DoExpr (EApp (EVar "rewind") (EVar "saved"))) (DoLet false false (PTuple (PVar "said") (PVar "far")) (EApp (EApp (EApp (EVar "reportedFailure") (EVar "ctx")) (EApp (EApp (EVar "FailExpect") (EVar "x")) (EVar "t"))) (EVar "at"))) (DoExpr (EApp (EApp (EVar "PFatal") (EApp (EVar "annotatedParamFail") (EVar "said"))) (EVar "far"))))) (arm (PCon "PFatal" (PCon "FailMsg" (PVar "msg")) PWild) ((GBool (EBinOp "==" (EVar "msg") (EVar "notContextMsg")))) (EBlock (DoExpr (EApp (EVar "rewind") (EVar "saved"))) (DoExpr (EApp (EApp (EVar "PFatal") (EApp (EVar "FailMsg") (EApp (EVar "annotatedParamMsg") (EApp (EVar "unexpectedTokenMsg") (EVar "TFatArrow"))))) (EVar "q"))))) (arm (PCon "PFatal" (PVar "f") (PVar "at")) () (EBlock (DoExpr (EApp (EVar "rewind") (EVar "saved"))) (DoExpr (EApp (EApp (EVar "PFatal") (EVar "f")) (EVar "at"))))) (arm (PCon "POk" (PVar "t") (PVar "end")) () (EApp (EApp (EApp (EVar "annotConstraintEnd") (EVar "t")) (EVar "end")) (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "end"))))))))
(DFunDef false "annotConstraint" (PWild PWild (PVar "lhs") (PVar "q") PWild) (EApp (EApp (EVar "POk") (EVar "lhs")) (EVar "q")))
(DTypeSig false "annotConstraintEnd" (TyFun (TyCon "Ty") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "PR") (TyCon "Ty"))))))
(DFunDef false "annotConstraintEnd" ((PVar "t") (PVar "end") (PVar "next")) (EIf (EApp (EVar "followsNoAnnotation") (EVar "next")) (EApp (EApp (EVar "PFatal") (EApp (EVar "FailMsg") (EApp (EVar "annotatedParamMsg") (EApp (EVar "unexpectedTokenMsg") (EVar "next"))))) (EVar "end")) (EIf (EVar "otherwise") (EApp (EApp (EVar "POk") (EVar "t")) (EVar "end")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "followsNoAnnotation" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "followsNoAnnotation" ((POr (PCon "TPlus") (PCon "TMinus") (PCon "TSlash") (PCon "TMod") (PCon "TEqEq") (PCon "TNeq") (PCon "TLeq") (PCon "TGeq") (PCon "TAnd") (PCon "TOr") (PCon "TPlusPlus") (PCon "TPipeRight") (PCon "TDot"))) (EVar "True"))
(DFunDef false "followsNoAnnotation" ((POr (PCon "TInt" PWild PWild) (PCon "TFloat" PWild) (PCon "TString" PWild) (PCon "TChar" PWild) (PCon "TLParen"))) (EVar "True"))
(DFunDef false "followsNoAnnotation" (PWild) (EVar "False"))
(DTypeSig false "annotatedParamFail" (TyFun (TyCon "PFail") (TyCon "PFail")))
(DFunDef false "annotatedParamFail" ((PVar "f")) (EApp (EVar "FailMsg") (EApp (EVar "annotatedParamMsg") (EApp (EVar "renderFail") (EVar "f")))))
(DTypeSig false "annotatedParamMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "annotatedParamMsg" ((PVar "said")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString ". The `=>` after an annotation's type begins a constrained type, so what follows it is read as a type. To annotate a lambda's parameter, put the parameter in parentheses: `(x : T) => body`"))))
(DTypeSig false "parseLam" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseLam" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "exprThenPat") (EVar "parsePipe")) (EVar "isFatArrowTok")) (EVar "exprToParams")) (EVar "lamParamPats")) (ELam ((PVar "ps")) (EApp (EVar "located") (EApp (EVar "lamBody") (EVar "ps"))))) (EVar "POk")) (EVar "ctx")) (EVar "pos")))))
(DTypeSig false "lamParamPats" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "lamParamPats" () (EApp (EApp (EVar "$core.deferThen") (EVar "parsePat")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "first") (EVar "rest"))))))))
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
(DTypeSig false "exprToParams" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))
(DFunDef false "exprToParams" ((PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EVar "appToParams") (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))))
(DFunDef false "exprToParams" ((PVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EListLit (EVar "p")))) (EApp (EVar "exprToPat") (EVar "e"))))
(DTypeSig false "appToParams" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))
(DFunDef false "appToParams" ((PVar "app")) (EApp (EApp (EVar "paramsForHead") (EApp (EVar "spineHead") (EVar "app"))) (EVar "app")))
(DTypeSig false "paramsForHead" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "paramsForHead" ((PCon "EVar" (PVar "c")) (PVar "app")) (EApp (EApp (EVar "paramsForCtor") (EVar "c")) (EVar "app")))
(DFunDef false "paramsForHead" (PWild (PVar "app")) (EApp (EApp (EVar "traverse") (EVar "exprToPat")) (EApp (EVar "spineList") (EVar "app"))))
(DTypeSig false "paramsForCtor" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "paramsForCtor" ((PVar "c") (PVar "app")) (EIf (EApp (EVar "isCtorName") (EVar "c")) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EListLit (EVar "p")))) (EApp (EVar "exprToPat") (EVar "app"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "traverse") (EVar "exprToPat")) (EApp (EVar "spineList") (EVar "app"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "spineHead" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "spineHead" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "spineHead") (EVar "f")))
(DFunDef false "spineHead" ((PVar "e")) (EApp (EVar "stripLoc1") (EVar "e")))
(DTypeSig false "spineList" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "spineList" ((PVar "e")) (EApp (EApp (EVar "spineOnto") (EVar "e")) (EListLit)))
(DTypeSig false "spineOnto" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "spineOnto" ((PCon "EApp" (PVar "f") (PVar "x")) (PVar "acc")) (EApp (EApp (EVar "spineOnto") (EVar "f")) (EBinOp "::" (EVar "x") (EVar "acc"))))
(DFunDef false "spineOnto" ((PVar "e") (PVar "acc")) (EBinOp "::" (EVar "e") (EVar "acc")))
(DTypeSig false "exprToPat" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Pat"))))
(DFunDef false "exprToPat" ((PCon "ELoc" (PVar "loc") (PCon "EVar" (PVar "x")))) (EApp (EVar "Some") (EApp (EApp (EVar "ctorOrVar") (EVar "loc")) (EVar "x"))))
(DFunDef false "exprToPat" ((PCon "ELoc" (PVar "loc") (PCon "EAsPat" (PVar "x") (PVar "sub")))) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EApp (EApp (EVar "nameAtStart") (EVar "x")) (EVar "loc"))) (EVar "noBinderId"))) (EApp (EVar "exprToPat") (EVar "sub"))))
(DFunDef false "exprToPat" ((PCon "ELoc" (PVar "loc") (PVar "e"))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "placedPat") (EApp (EApp (EVar "headSpan") (EVar "p")) (EVar "loc"))) (EVar "p")))) (EApp (EVar "exprToPat") (EVar "e"))))
(DFunDef false "exprToPat" ((PCon "EVar" (PVar "x"))) (EApp (EVar "Some") (EApp (EApp (EVar "ctorOrVar") (EVar "unplaced")) (EVar "x"))))
(DFunDef false "exprToPat" ((PCon "ELit" (PVar "l"))) (EApp (EVar "Some") (EApp (EVar "PLit") (EVar "l"))))
(DFunDef false "exprToPat" ((PCon "ENumLit" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EApp (EVar "PLit") (EApp (EVar "LInt") (EVar "n")))))
(DFunDef false "exprToPat" ((PCon "EWideLit" (PVar "hi") (PVar "lo") PWild PWild)) (EApp (EVar "Some") (EApp (EVar "PLit") (EApp (EApp (EVar "LU64") (EVar "hi")) (EVar "lo")))))
(DFunDef false "exprToPat" ((PCon "ETuple" (PVar "es"))) (EApp (EApp (EVar "map") (EVar "PTuple")) (EApp (EApp (EVar "traverse") (EVar "exprToPat")) (EVar "es"))))
(DFunDef false "exprToPat" ((PCon "EListLit" (PVar "es"))) (EApp (EApp (EVar "map") (EVar "PList")) (EApp (EApp (EVar "traverse") (EVar "exprToPat")) (EVar "es"))))
(DFunDef false "exprToPat" ((PCon "EBinOp" (PLit (LString "::")) (PVar "a") (PVar "b") PWild)) (EApp (EApp (EApp (EVar "map2") (EVar "PCons")) (EApp (EVar "exprToPat") (EVar "a"))) (EApp (EVar "exprToPat") (EVar "b"))))
(DFunDef false "exprToPat" ((PCon "ESection" (PCon "SecLeft" (PVar "a") (PLit (LString "::")) PWild))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "PCons") (EVar "p")) (EVar "PWild")))) (EApp (EVar "exprToPat") (EVar "a"))))
(DFunDef false "exprToPat" ((PCon "EAsPat" (PVar "x") (PVar "sub"))) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "unplaced")) (EVar "noBinderId"))) (EApp (EVar "exprToPat") (EVar "sub"))))
(DFunDef false "exprToPat" ((PCon "EOrPat" (PVar "es"))) (EApp (EApp (EVar "map") (EVar "orPatOf")) (EApp (EApp (EVar "traverse") (EVar "exprToPat")) (EVar "es"))))
(DFunDef false "exprToPat" ((PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EVar "appToPat") (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))))
(DFunDef false "exprToPat" ((PCon "EAnnot" (PVar "e") (PVar "t"))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "PAnn") (EVar "p")) (EVar "t")))) (EApp (EVar "exprToPat") (EVar "e"))))
(DFunDef false "exprToPat" ((PCon "ERecordCreate" (PVar "c") PWild (PVar "fs"))) (EApp (EApp (EVar "map") (ELam ((PVar "rs")) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "OriginUnresolved")) (EVar "rs")) (EVar "False")))) (EApp (EApp (EVar "traverse") (EVar "fieldAssignToPat")) (EVar "fs"))))
(DFunDef false "exprToPat" ((PCon "ESetLit" (PVar "c") (PVar "es"))) (EApp (EApp (EVar "setLitToPat") (EVar "c")) (EApp (EVar "punLabels") (EVar "es"))))
(DFunDef false "exprToPat" ((POr (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "EDoOrigin" PWild PWild))) (EVar "None"))
(DTypeSig false "unplaced" (TyCon "Loc"))
(DFunDef false "unplaced" () (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig false "nameAtStart" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "nameAtStart" ((PVar "name") (PAs "loc" (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild))) (EMatch (EApp (EVar "writtenLoc") (EVar "loc")) (arm (PCon "None") () (EVar "loc")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "col")) (EVar "line")) (EBinOp "+" (EVar "col") (EApp (EVar "stringLength") (EVar "name")))))))
(DTypeSig false "setLitToPat" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))) (TyApp (TyCon "Option") (TyCon "Pat")))))
(DFunDef false "setLitToPat" ((PVar "c") (PCon "Some" (PVar "ns"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "OriginUnresolved")) (EApp (EApp (EVar "map") (EVar "punField")) (EVar "ns"))) (EVar "False"))))
(DFunDef false "setLitToPat" (PWild PWild) (EVar "None"))
(DTypeSig false "punLabels" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "punLabels" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "punLabels" ((PCons (PVar "e") (PVar "es"))) (EMatch (ETuple (EApp (EVar "punLabel") (EVar "e")) (EApp (EVar "punLabels") (EVar "es"))) (arm (PTuple (PCon "Some" (PVar "x")) (PCon "Some" (PVar "xs"))) () (EApp (EVar "Some") (EBinOp "::" (EVar "x") (EVar "xs")))) (arm PWild () (EVar "None"))))
(DTypeSig false "punLabel" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc")))))
(DFunDef false "punLabel" ((PCon "ELoc" (PVar "loc") (PCon "EVar" (PVar "x")))) (EApp (EVar "Some") (ETuple (EVar "x") (EVar "loc"))))
(DFunDef false "punLabel" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "punLabel") (EVar "e")))
(DFunDef false "punLabel" ((PCon "EVar" (PVar "x"))) (EApp (EVar "Some") (ETuple (EVar "x") (EVar "unplaced"))))
(DFunDef false "punLabel" (PWild) (EVar "None"))
(DTypeSig false "punField" (TyFun (TyTuple (TyCon "String") (TyCon "Loc")) (TyCon "RecPatField")))
(DFunDef false "punField" ((PTuple (PVar "n") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "loc")) (EVar "noBinderId")) (EVar "None")))
(DTypeSig false "fieldAssignToPat" (TyFun (TyCon "FieldAssign") (TyApp (TyCon "Option") (TyCon "RecPatField"))))
(DFunDef false "fieldAssignToPat" ((PCon "FieldAssign" (PVar "n") (PVar "e"))) (EApp (EApp (EVar "recPatFieldOf") (EVar "n")) (EVar "e")))
(DTypeSig false "recPatFieldOf" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "RecPatField")))))
(DFunDef false "recPatFieldOf" ((PVar "n") (PVar "e")) (EMatch (EApp (EVar "punLabel") (EVar "e")) (arm (PCon "Some" (PTuple (PVar "m") (PVar "loc"))) ((GBool (EBinOp "==" (EVar "n") (EVar "m")))) (EApp (EVar "Some") (EApp (EVar "punField") (ETuple (EVar "n") (EVar "loc"))))) (arm PWild () (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "unplaced")) (EVar "noBinderId")) (EApp (EVar "Some") (EVar "p"))))) (EApp (EVar "exprToPat") (EVar "e"))))))
(DTypeSig false "orPatOf" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Pat")))
(DFunDef false "orPatOf" ((PList (PVar "p"))) (EVar "p"))
(DFunDef false "orPatOf" ((PVar "ps")) (EApp (EVar "POr") (EApp (EApp (EVar "flatMap") (EVar "orAlts")) (EVar "ps"))))
(DTypeSig false "orAlts" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "orAlts" ((PCon "POr" (PVar "qs"))) (EVar "qs"))
(DFunDef false "orAlts" ((PCon "PLoc" PWild (PCon "POr" (PVar "qs")))) (EVar "qs"))
(DFunDef false "orAlts" ((PVar "p")) (EListLit (EVar "p")))
(DTypeSig false "ctorOrVar" (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "Pat"))))
(DFunDef false "ctorOrVar" ((PVar "loc") (PVar "x")) (EIf (EBinOp "==" (EVar "x") (ELit (LString "_"))) (EApp (EApp (EVar "placedPat") (EVar "loc")) (EVar "PWild")) (EIf (EApp (EVar "isCtorName") (EVar "x")) (EApp (EApp (EVar "placedPat") (EVar "loc")) (EApp (EApp (EApp (EVar "PCon") (EVar "x")) (EVar "OriginUnresolved")) (EListLit))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "loc")) (EVar "noBinderId")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "appToPat" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Pat"))))
(DFunDef false "appToPat" ((PVar "app")) (EApp (EApp (EVar "appToPatH") (EApp (EVar "spineHead") (EVar "app"))) (EApp (EVar "spineList") (EVar "app"))))
(DTypeSig false "appToPatH" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Option") (TyCon "Pat")))))
(DFunDef false "appToPatH" ((PCon "EVar" (PVar "c")) (PVar "spine")) (EApp (EApp (EVar "appToPatCtor") (EVar "c")) (EVar "spine")))
(DFunDef false "appToPatH" (PWild PWild) (EVar "None"))
(DTypeSig false "appToPatCtor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Option") (TyCon "Pat")))))
(DFunDef false "appToPatCtor" ((PVar "c") (PVar "spine")) (EIf (EApp (EVar "isCtorName") (EVar "c")) (EApp (EApp (EVar "map") (ELam ((PVar "args")) (EApp (EApp (EVar "placedPat") (EApp (EVar "spineHeadLoc") (EVar "spine"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "OriginUnresolved")) (EVar "args"))))) (EApp (EApp (EVar "traverse") (EVar "exprToPat")) (EApp (EVar "dropFirst") (EVar "spine")))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "spineHeadLoc" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Loc")))
(DFunDef false "spineHeadLoc" ((PCons (PCon "ELoc" (PVar "loc") PWild) PWild)) (EVar "loc"))
(DFunDef false "spineHeadLoc" (PWild) (EVar "unplaced"))
(DTypeSig false "dropFirst" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "dropFirst" ((PList)) (EListLit))
(DFunDef false "dropFirst" ((PCons PWild (PVar "xs"))) (EVar "xs"))
(DTypeSig false "isCtorName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCtorName" ((PVar "s")) (EApp (EVar "isCtorChars") (EApp (EVar "stringToChars") (EVar "s"))))
(DTypeSig false "isCtorChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Bool")))
(DFunDef false "isCtorChars" ((PVar "cs")) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EVar "False") (EIf (EVar "otherwise") (EApp (EVar "isUpper") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "stripLoc" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "stripLoc" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "stripLoc") (EVar "e")))
(DFunDef false "stripLoc" ((PVar "e")) (EVar "e"))
(DTypeSig false "stripLoc1" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "stripLoc1" ((PCon "ELoc" PWild (PVar "e"))) (EVar "e"))
(DFunDef false "stripLoc1" ((PVar "e")) (EVar "e"))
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
(DTypeSig false "intMinLit" (TyCon "Int"))
(DFunDef false "intMinLit" () (EBinOp "-" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 4611686018427387903))) (ELit (LInt 1))))
(DTypeSig false "isIntMinLit" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isIntMinLit" ((PVar "n")) (EBinOp "==" (EVar "n") (EVar "intMinLit")))
(DTypeSig false "intLitTooBigMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "intLitTooBigMsg" () (EVar "PositiveIntOverflow"))
(DTypeSig false "widePatMsg" (TyFun (TyCon "String") (TyCon "ParseDiagnosticKind")))
(DFunDef false "widePatMsg" ((PVar "lx")) (EApp (EVar "WidePattern") (EVar "lx")))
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
(DTypeSig false "asAtOrElse" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyVar "a")))))))
(DFunDef false "asAtOrElse" ((PVar "asForm") (PVar "plain") (PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "toks") (EApp (EVar "contextTokens") (EVar "ctx"))) (DoExpr (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (arm (PCon "TIdent" PWild) () (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (arm (PCon "TAsAt") () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "asForm")) (EVar "plain"))) (EVar "pos"))) (arm (PVar "next") () (EApp (EApp (EApp (EApp (EApp (EVar "orElseFromMissed") (EVar "next")) (EVar "TAsAt")) (EVar "plain")) (EVar "ctx")) (EVar "pos"))))) (arm PWild () (EApp (EApp (EApp (EVar "orElseFrom") (EVar "plain")) (EVar "ctx")) (EVar "pos")))))))
(DTypeSig false "parseAspatAt" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseAspatAt" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "located") (EVar "parseAspatAtRaw"))) (EVar "pos")))))
(DTypeSig false "parseAspatAtRaw" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseAspatAtRaw" () (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TAsAt"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePostfix")) (ELam ((PVar "sub")) (EApp (EVar "deferPure") (EApp (EApp (EVar "EAsPat") (EVar "x")) (EVar "sub"))))))))))
(DTypeSig false "applyAll" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr"))))
(DFunDef false "applyAll" ((PVar "head") (PList)) (EVar "head"))
(DFunDef false "applyAll" ((PVar "head") (PCons (PVar "a") (PVar "rest"))) (EApp (EApp (EVar "applyAll") (EApp (EApp (EVar "EApp") (EVar "head")) (EVar "a"))) (EVar "rest")))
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
(DTypeSig false "aliasAdvice" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "aliasAdvice" ((PVar "m") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "if `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` is a module, name what it exports through a capitalised alias: `import "))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString " as M`, then `M."))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DTypeSig false "indexOrSlice" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "indexOrSlice" ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBracket"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "lo")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "indexOrSliceRest") (EVar "e")) (EVar "lo")) (EVar "t")))))))))
(DTypeSig false "indexOrSliceRest" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))))
(DFunDef false "indexOrSliceRest" ((PVar "e") (PVar "lo") (PCon "TDotDot")) (EApp (EApp (EApp (EVar "sliceHi") (EVar "e")) (EVar "lo")) (EVar "False")))
(DFunDef false "indexOrSliceRest" ((PVar "e") (PVar "lo") (PCon "TDotDotEq")) (EApp (EApp (EApp (EVar "sliceHi") (EVar "e")) (EVar "lo")) (EVar "True")))
(DFunDef false "indexOrSliceRest" ((PVar "e") (PVar "lo") (PCon "TRBracket")) (EApp (EApp (EVar "finishBracketIndex") (EVar "e")) (EVar "lo")))
(DFunDef false "indexOrSliceRest" (PWild PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `..`, `..=` or `]` in the index"))))
(DTypeSig false "sliceHi" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Expr"))))))
(DFunDef false "sliceHi" ((PVar "e") (PVar "lo") (PVar "incl")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "rangeHi")) (ELam ((PVar "hi")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBracket"))) (ELam (PWild) (EApp (EVar "postfixTail") (EApp (EApp (EApp (EApp (EVar "ESlice") (EVar "e")) (EVar "lo")) (EVar "hi")) (EVar "incl"))))))))))
(DTypeSig false "maxNestDepth" (TyCon "Int"))
(DFunDef false "maxNestDepth" () (ELit (LInt 20000)))
(DTypeSig false "nestTooDeepMsg" (TyCon "String"))
(DFunDef false "nestTooDeepMsg" () (EBinOp "++" (EBinOp "++" (ELit (LString "expression nesting too deep (limit ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "maxNestDepth")))) (ELit (LString "); split this expression into named intermediate bindings"))))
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
(DTypeSig false "noPatternHere" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyVar "a")))))
(DFunDef false "noPatternHere" (PWild (PCon "TLBrace")) (EApp (EVar "failP") (EVar "recordParamMsg")))
(DFunDef false "noPatternHere" ((PVar "expected") PWild) (EApp (EVar "failP") (EVar "expected")))
(DTypeSig false "recordParamMsg" (TyCon "String"))
(DFunDef false "recordParamMsg" () (ELit (LString "a record pattern names its constructor, in parentheses when it is a parameter: `f (Point { x, y }) = …`")))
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
(DFunDef false "parseArm" ((PVar "matchPos")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseArmPat")) (EVar "pos")) (arm (PCon "POk" (PVar "pat") (PVar "q")) () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseArmRest") (EVar "pos")) (EVar "pat"))) (EVar "q"))) (arm (PCon "PFatal" (PVar "f") (PVar "q")) () (EApp (EApp (EVar "PFatal") (EVar "f")) (EVar "q"))) (arm (PCon "PErr" PWild PWild) () (EBlock (DoLet false false (PVar "hint") (EIf (EApp (EVar "contextHasTab") (EVar "ctx")) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EVar "matchContinuationHint") (EApp (EVar "contextTokens") (EVar "ctx"))) (EApp (EVar "contextOffsets") (EVar "ctx"))) (EApp (EVar "contextLineStarts") (EVar "ctx"))) (EVar "matchPos")) (EVar "pos")))) (DoLet false false (PVar "kind") (EMatch (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos")) (arm (PCon "TLBrace") () (EApp (EVar "GenericParse") (EVar "recordNeedsCtorMsg"))) (arm PWild () (EApp (EApp (EVar "optionOr") (EVar "ExpectedMatchArm")) (EVar "hint"))))) (DoExpr (EApp (EApp (EVar "PFatal") (EApp (EVar "FailProblem") (EVar "kind"))) (EVar "pos")))))))))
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
(DTypeSig false "parseArmPat" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parseArmPat" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "placedAt") (EVar "ctx")) (EVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePat")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "armPatAlts") (EListLit (EVar "p"))) (EVar "t"))))))) (EVar "pos"))))))
(DTypeSig false "armPatAlts" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Pat")))))
(DFunDef false "armPatAlts" ((PVar "acc") (PCon "TPipe")) (EApp (EVar "barSteer") (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePat")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "armAltEnd") (EBinOp "::" (EVar "q") (EVar "acc"))) (EVar "t"))))))))))
(DFunDef false "armPatAlts" ((PVar "acc") PWild) (EApp (EVar "deferPure") (EApp (EVar "orPatOf") (EApp (EVar "reverseL") (EVar "acc")))))
(DTypeSig false "armAltEnd" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Pat")))))
(DFunDef false "armAltEnd" ((PVar "acc") (PCon "TPipe")) (EApp (EApp (EVar "armPatAlts") (EVar "acc")) (EVar "TPipe")))
(DFunDef false "armAltEnd" ((PVar "acc") (PCon "TFatArrow")) (EApp (EApp (EVar "armPatAlts") (EVar "acc")) (EVar "TFatArrow")))
(DFunDef false "armAltEnd" ((PVar "acc") (PCon "TIf")) (EApp (EApp (EVar "armPatAlts") (EVar "acc")) (EVar "TIf")))
(DFunDef false "armAltEnd" (PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `=>` after the alternative"))))
(DTypeSig false "barSteer" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyVar "a"))))
(DFunDef false "barSteer" ((PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "p")) (EVar "pos")) (arm (PCon "PErr" PWild PWild) () (EApp (EApp (EVar "PFatal") (EApp (EVar "FailProblem") (EApp (EVar "barSteerKind") (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "peek2P")) (EVar "pos"))))) (EVar "pos"))) (arm (PVar "r") () (EVar "r"))))))
(DTypeSig false "barSteerKind" (TyFun (TyApp (TyCon "PR") (TyCon "Token")) (TyCon "ParseDiagnosticKind")))
(DFunDef false "barSteerKind" ((PCon "POk" (PCon "TIndent") PWild)) (EVar "MatchGuardBarWrapped"))
(DFunDef false "barSteerKind" (PWild) (EVar "MatchGuardBar"))
(DTypeSig false "parsePat" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parsePat" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parsePatCons")) (EVar "pos")))))
(DTypeSig false "parseAsPat" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parseAsPat" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TAsAt"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePatApp")) (ELam ((PVar "sub")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "noBinderId")) (EVar "sub"))))))))))))))))
(DTypeSig false "parsePatCons" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parsePatCons" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "placedAt") (EVar "ctx")) (EVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "parseOrElse") (EVar "parseAsPat")) (EVar "parsePatApp"))) (ELam ((PVar "p")) (EApp (EApp (EVar "parseOrElse") (EApp (EVar "patConsTail") (EVar "p"))) (EApp (EVar "deferPure") (EVar "p")))))) (EVar "pos"))))))
(DTypeSig false "placedAt" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "PR") (TyCon "Pat")) (TyApp (TyCon "PR") (TyCon "Pat"))))))
(DFunDef false "placedAt" ((PVar "ctx") (PVar "pos") (PCon "POk" (PVar "p") (PVar "q"))) (EIf (EApp (EVar "not") (EApp (EVar "holdsPlace") (EVar "p"))) (EApp (EApp (EVar "POk") (EApp (EApp (EVar "placedPat") (EApp (EApp (EVar "headSpan") (EVar "p")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "pos")) (EVar "q")))) (EVar "p"))) (EVar "q")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "placedAt" (PWild PWild (PVar "r")) (EVar "r"))
(DTypeSig false "headSpan" (TyFun (TyCon "Pat") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "headSpan" ((POr (PCon "PCon" (PVar "c") PWild PWild) (PCon "PRec" (PVar "c") PWild PWild PWild)) (PVar "span")) (EApp (EApp (EVar "nameAtStart") (EVar "c")) (EVar "span")))
(DFunDef false "headSpan" (PWild (PVar "span")) (EVar "span"))
(DTypeSig false "patConsTail" (TyFun (TyCon "Pat") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "patConsTail" ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TCons"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePatCons")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (EApp (EApp (EVar "PCons") (EVar "p")) (EVar "q"))))))))
(DTypeSig false "parsePatApp" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parsePatApp" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "placedAt") (EVar "ctx")) (EVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "patAppFor") (EVar "t"))))) (EVar "pos"))))))
(DTypeSig false "patAppFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "patAppFor" ((PCon "TUpper" (PVar "c"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperQualTail") (EVar "c"))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "upperPatRest") (EVar "n")) (EVar "t")))))))))
(DFunDef false "patAppFor" (PWild) (EVar "parsePatAtom"))
(DTypeSig false "upperPatRest" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Pat")))))
(DFunDef false "upperPatRest" ((PVar "c") (PCon "TLBrace")) (EApp (EVar "recordPat") (EVar "c")))
(DFunDef false "upperPatRest" ((PVar "c") PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parsePatAtom"))) (ELam ((PVar "args")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "OriginUnresolved")) (EVar "args"))))))
(DTypeSig false "recordPat" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "recordPat" ((PVar "c")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBrace"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "recordPatFields")) (ELam ((PVar "fr")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBrace"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "mkRec") (EVar "c")) (EVar "fr"))))))))))
(DTypeSig false "mkRec" (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "RecPatField")) (TyCon "Bool")) (TyCon "Pat"))))
(DFunDef false "mkRec" ((PVar "c") (PTuple (PVar "fields") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "OriginUnresolved")) (EVar "fields")) (EVar "rest")))
(DTypeSig false "recordPatFields" (TyApp (TyCon "Parser") (TyTuple (TyApp (TyCon "List") (TyCon "RecPatField")) (TyCon "Bool"))))
(DFunDef false "recordPatFields" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "recordPatFieldsFor") (EVar "t")))))
(DTypeSig false "recordPatFieldsFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyApp (TyCon "List") (TyCon "RecPatField")) (TyCon "Bool")))))
(DFunDef false "recordPatFieldsFor" ((PCon "TEllipsis")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (ETuple (EListLit) (EVar "True"))))))
(DFunDef false "recordPatFieldsFor" ((PCon "TRBrace")) (EApp (EVar "deferPure") (ETuple (EListLit) (EVar "False"))))
(DFunDef false "recordPatFieldsFor" (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "recordPatField")) (ELam ((PVar "f")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "recordPatFieldsRest") (EVar "f")) (EVar "t")))))))
(DTypeSig false "recordPatFieldsRest" (TyFun (TyCon "RecPatField") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyApp (TyCon "List") (TyCon "RecPatField")) (TyCon "Bool"))))))
(DFunDef false "recordPatFieldsRest" ((PVar "f") (PCon "TComma")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "recordPatFields")) (ELam ((PVar "fr")) (EApp (EVar "deferPure") (EApp (EApp (EVar "consField") (EVar "f")) (EVar "fr"))))))))
(DFunDef false "recordPatFieldsRest" ((PVar "f") PWild) (EApp (EVar "deferPure") (ETuple (EListLit (EVar "f")) (EVar "False"))))
(DTypeSig false "consField" (TyFun (TyCon "RecPatField") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "RecPatField")) (TyCon "Bool")) (TyTuple (TyApp (TyCon "List") (TyCon "RecPatField")) (TyCon "Bool")))))
(DFunDef false "consField" ((PVar "f") (PTuple (PVar "fs") (PVar "rest"))) (ETuple (EBinOp "::" (EVar "f") (EVar "fs")) (EVar "rest")))
(DTypeSig false "recordPatField" (TyApp (TyCon "Parser") (TyCon "RecPatField")))
(DFunDef false "recordPatField" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "recordPatFieldRest") (EVar "name")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1))))) (EVar "t")))))))))))
(DTypeSig false "recordPatFieldRest" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "RecPatField"))))))
(DFunDef false "recordPatFieldRest" ((PVar "name") (PVar "nameLoc") (PCon "TEqual")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePatAlts")) (ELam ((PVar "p")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "name")) (EVar "nameLoc")) (EVar "noBinderId")) (EApp (EVar "Some") (EVar "p")))))))))
(DFunDef false "recordPatFieldRest" ((PVar "name") (PVar "nameLoc") PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "name")) (EVar "nameLoc")) (EVar "noBinderId")) (EVar "None"))))
(DTypeSig false "reservedIdentKeyword" (TyFun (TyCon "Token") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TWith")) (EApp (EVar "Some") (ELit (LString "with"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TMut")) (EApp (EVar "Some") (ELit (LString "mut"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TIn")) (EApp (EVar "Some") (ELit (LString "in"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TMatch")) (EApp (EVar "Some") (ELit (LString "match"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TData")) (EApp (EVar "Some") (ELit (LString "data"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TInterface")) (EApp (EVar "Some") (ELit (LString "interface"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TDefault")) (EApp (EVar "Some") (ELit (LString "default"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TImpl")) (EApp (EVar "Some") (ELit (LString "impl"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TImport")) (EApp (EVar "Some") (ELit (LString "import"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TExport")) (EApp (EVar "Some") (ELit (LString "export"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TPublic")) (EApp (EVar "Some") (ELit (LString "public"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TWhere")) (EApp (EVar "Some") (ELit (LString "where"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TOf")) (EApp (EVar "Some") (ELit (LString "of"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TDo")) (EApp (EVar "Some") (ELit (LString "do"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TDefer")) (EApp (EVar "Some") (ELit (LString "defer"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TAs")) (EApp (EVar "Some") (ELit (LString "as"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TExtern")) (EApp (EVar "Some") (ELit (LString "extern"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TRequires")) (EApp (EVar "Some") (ELit (LString "requires"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TDeriving")) (EApp (EVar "Some") (ELit (LString "deriving"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TType")) (EApp (EVar "Some") (ELit (LString "type"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TNewtype")) (EApp (EVar "Some") (ELit (LString "newtype"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TProp")) (EApp (EVar "Some") (ELit (LString "prop"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TTest")) (EApp (EVar "Some") (ELit (LString "test"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TBench")) (EApp (EVar "Some") (ELit (LString "bench"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TEffect")) (EApp (EVar "Some") (ELit (LString "effect"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TFunction")) (EApp (EVar "Some") (ELit (LString "function"))))
(DFunDef false "reservedIdentKeyword" (PWild) (EVar "None"))
(DTypeSig false "reservedKeywordMsg" (TyFun (TyCon "String") (TyCon "ParseDiagnosticKind")))
(DFunDef false "reservedKeywordMsg" ((PVar "name")) (EApp (EVar "ReservedKeyword") (EVar "name")))
(DTypeSig false "reservedOrPatFail" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "reservedOrPatFail" ((PVar "t")) (EMatch (EApp (EVar "reservedIdentKeyword") (EVar "t")) (arm (PCon "Some" (PVar "name")) () (EApp (EVar "fatalP") (EApp (EVar "reservedKeywordMsg") (EVar "name")))) (arm (PCon "None") () (EApp (EApp (EVar "noPatternHere") (ELit (LString "expected a pattern"))) (EVar "t")))))
(DTypeSig false "parsePatAtom" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parsePatAtom" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "placedAt") (EVar "ctx")) (EVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EApp (EVar "withDepth") (EVar "maxNestDepth")) (EApp (EVar "FailMsg") (EVar "nestTooDeepMsg"))) (EVar "parsePatAtomRaw"))) (EVar "pos"))))))
(DTypeSig false "parsePatAtomRaw" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parsePatAtomRaw" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TIdent" (PVar "x")) () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1))))) (EVar "noBinderId")))))))) (arm (PCon "TUnderscore") () (EApp (EVar "emit") (EVar "PWild"))) (arm (PCon "TInt" (PVar "n") PWild) ((GBool (EApp (EVar "isIntMinLit") (EVar "n")))) (EApp (EVar "fatalP") (EVar "intLitTooBigMsg"))) (arm (PCon "TInt" (PVar "n") PWild) () (EApp (EVar "intPatRest") (EApp (EVar "LInt") (EVar "n")))) (arm (PCon "TWideInt" PWild PWild (PVar "lx")) () (EApp (EVar "fatalP") (EApp (EVar "widePatMsg") (EVar "lx")))) (arm (PCon "TMinus") () (EVar "negIntPat")) (arm (PCon "TMinusTight") () (EVar "negIntPat")) (arm (PCon "TFloat" (PVar "f")) () (EApp (EVar "emit") (EApp (EVar "PLit") (EApp (EVar "LFloat") (EVar "f"))))) (arm (PCon "TString" (PVar "s")) () (EApp (EVar "emit") (EApp (EVar "PLit") (EApp (EVar "LString") (EVar "s"))))) (arm (PCon "TChar" (PVar "s")) () (EApp (EVar "charPatRest") (EApp (EVar "LChar") (EVar "s")))) (arm (PCon "TByte" (PVar "n")) () (EApp (EVar "bytePatRest") (EApp (EVar "LByte") (EVar "n")))) (arm (PCon "TUpper" (PVar "c")) () (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperQualTail") (EVar "c"))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t2")) (EApp (EApp (EVar "upperAtomRest") (EVar "n")) (EVar "t2"))))))))) (arm (PCon "TLParen") () (EVar "parsePatParen")) (arm (PCon "TLBracket") () (EVar "parsePatList")) (arm PWild () (EApp (EVar "reservedOrPatFail") (EVar "t")))))))))
(DTypeSig false "upperAtomRest" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Pat")))))
(DFunDef false "upperAtomRest" ((PVar "c") (PCon "TLBrace")) (EApp (EVar "recordPat") (EVar "c")))
(DFunDef false "upperAtomRest" ((PVar "c") PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "OriginUnresolved")) (EListLit))))
(DTypeSig false "parseParamPat" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parseParamPat" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EApp (EVar "asAtOrElse") (EVar "parseParamAsPat")) (EVar "parsePatAtom")) (EVar "ctx")) (EVar "pos")))))
(DTypeSig false "parseParamAsPat" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parseParamAsPat" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TAsAt"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePatAtom")) (ELam ((PVar "sub")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "noBinderId")) (EVar "sub"))))))))))))))))
(DTypeSig false "intPatRest" (TyFun (TyCon "Lit") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "intPatRest" ((PVar "lo")) (EApp (EApp (EVar "litPatRest") (EVar "intBound")) (EVar "lo")))
(DTypeSig false "negIntPat" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "negIntPat" () (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TInt" (PVar "n") PWild) () (EApp (EVar "negIntRng") (EApp (EVar "LInt") (EApp (EVar "negateLiteral") (EVar "n"))))) (arm PWild () (EApp (EVar "failP") (ELit (LString "expected an integer after `-`"))))))))))
(DTypeSig false "negIntRng" (TyFun (TyCon "Lit") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "negIntRng" ((PVar "lo")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TDotDot") () (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "intBound")) (ELam ((PVar "hi")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "False")))))))) (arm (PCon "TDotDotEq") () (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "intBound")) (ELam ((PVar "hi")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "True")))))))) (arm PWild () (EApp (EVar "failP") (ELit (LString "expected `..` or `..=` after the range bound"))))))))))
(DTypeSig false "charPatRest" (TyFun (TyCon "Lit") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "charPatRest" ((PVar "lo")) (EApp (EApp (EVar "litPatRest") (EVar "charBound")) (EVar "lo")))
(DTypeSig false "bytePatRest" (TyFun (TyCon "Lit") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "bytePatRest" ((PVar "lo")) (EApp (EApp (EVar "litPatRest") (EVar "byteBound")) (EVar "lo")))
(DTypeSig false "litPatRest" (TyFun (TyApp (TyCon "Parser") (TyCon "Lit")) (TyFun (TyCon "Lit") (TyApp (TyCon "Parser") (TyCon "Pat")))))
(DFunDef false "litPatRest" ((PVar "bound") (PVar "lo")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "rngPatRest") (EVar "lo")) (EVar "bound")) (EVar "t")))))))
(DTypeSig false "rngPatRest" (TyFun (TyCon "Lit") (TyFun (TyApp (TyCon "Parser") (TyCon "Lit")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Pat"))))))
(DFunDef false "rngPatRest" ((PVar "lo") (PVar "bound") (PCon "TDotDot")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "bound")) (ELam ((PVar "hi")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "False"))))))))
(DFunDef false "rngPatRest" ((PVar "lo") (PVar "bound") (PCon "TDotDotEq")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "bound")) (ELam ((PVar "hi")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "True"))))))))
(DFunDef false "rngPatRest" ((PVar "lo") PWild PWild) (EApp (EVar "deferPure") (EApp (EVar "PLit") (EVar "lo"))))
(DTypeSig false "intBound" (TyApp (TyCon "Parser") (TyCon "Lit")))
(DFunDef false "intBound" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "intBoundFor") (EVar "t")))))
(DTypeSig false "intBoundFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Lit"))))
(DFunDef false "intBoundFor" ((PCon "TInt" (PVar "n") PWild)) (EIf (EApp (EVar "isIntMinLit") (EVar "n")) (EApp (EVar "fatalP") (EVar "intLitTooBigMsg")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "intBoundFor" ((PCon "TInt" (PVar "n") PWild)) (EApp (EVar "emit") (EApp (EVar "LInt") (EVar "n"))))
(DFunDef false "intBoundFor" ((PCon "TWideInt" PWild PWild (PVar "lx"))) (EApp (EVar "fatalP") (EApp (EVar "widePatMsg") (EVar "lx"))))
(DFunDef false "intBoundFor" ((PCon "TMinus")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TInt" (PVar "n") PWild) () (EApp (EVar "emit") (EApp (EVar "LInt") (EApp (EVar "negateLiteral") (EVar "n"))))) (arm PWild () (EApp (EVar "failP") (ELit (LString "expected an integer after `-` in the range bound"))))))))))
(DFunDef false "intBoundFor" ((PCon "TMinusTight")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TInt" (PVar "n") PWild) () (EApp (EVar "emit") (EApp (EVar "LInt") (EApp (EVar "negateLiteral") (EVar "n"))))) (arm PWild () (EApp (EVar "failP") (ELit (LString "expected an integer after `-` in the range bound"))))))))))
(DFunDef false "intBoundFor" ((PCon "TByte" PWild)) (EApp (EVar "fatalP") (EApp (EVar "GenericParse") (EVar "mixedByteBoundMsg"))))
(DFunDef false "intBoundFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected an integer range bound"))))
(DTypeSig false "charBound" (TyApp (TyCon "Parser") (TyCon "Lit")))
(DFunDef false "charBound" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "charBoundFor") (EVar "t")))))
(DTypeSig false "byteBound" (TyApp (TyCon "Parser") (TyCon "Lit")))
(DFunDef false "byteBound" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "byteBoundFor") (EVar "t")))))
(DTypeSig false "byteBoundFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Lit"))))
(DFunDef false "byteBoundFor" ((PCon "TByte" (PVar "n"))) (EApp (EVar "emit") (EApp (EVar "LByte") (EVar "n"))))
(DFunDef false "byteBoundFor" ((PCon "TInt" PWild PWild)) (EApp (EVar "fatalP") (EApp (EVar "GenericParse") (EVar "mixedByteBoundMsg"))))
(DFunDef false "byteBoundFor" ((PCon "TChar" PWild)) (EApp (EVar "fatalP") (EApp (EVar "GenericParse") (EVar "mixedByteBoundMsg"))))
(DFunDef false "byteBoundFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a byte range bound"))))
(DTypeSig false "mixedByteBoundMsg" (TyCon "String"))
(DFunDef false "mixedByteBoundMsg" () (ELit (LString "a range pattern cannot mix a byte literal bound with an integer or character bound; write both bounds as byte literals (`b'a'..=b'z'`) or neither")))
(DTypeSig false "charBoundFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Lit"))))
(DFunDef false "charBoundFor" ((PCon "TChar" (PVar "s"))) (EApp (EVar "emit") (EApp (EVar "LChar") (EVar "s"))))
(DFunDef false "charBoundFor" ((PCon "TByte" PWild)) (EApp (EVar "fatalP") (EApp (EVar "GenericParse") (EVar "mixedByteBoundMsg"))))
(DFunDef false "charBoundFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a character range bound"))))
(DTypeSig false "tuplePatOrSingle" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Pat")))
(DFunDef false "tuplePatOrSingle" ((PList (PVar "p"))) (EVar "p"))
(DFunDef false "tuplePatOrSingle" ((PVar "ps")) (EApp (EVar "PTuple") (EVar "ps")))
(DTypeSig false "parsePatParen" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parsePatParen" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "patParenFor") (EVar "t")))))))
(DTypeSig false "patParenFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "patParenFor" ((PCon "TRParen")) (EApp (EVar "emit") (EApp (EVar "PLit") (EVar "LUnit"))))
(DFunDef false "patParenFor" (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "parsePatAlts")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "optTrailingCommaTuple") (EVar "ps"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "tuplePatOrSingle") (EVar "ps"))))))))))
(DTypeSig false "parsePatAlts" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parsePatAlts" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "placedAt") (EVar "ctx")) (EVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePat")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "patAlt"))) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EApp (EVar "orPatOf") (EBinOp "::" (EVar "p") (EVar "rest"))))))))) (EVar "pos"))))))
(DTypeSig false "patAlt" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "patAlt" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TPipe"))) (ELam (PWild) (EVar "parsePat"))))
(DTypeSig false "parsePatList" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parsePatList" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBracket"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "patListFor") (EVar "t")))))))
(DTypeSig false "patListFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "patListFor" ((PCon "TRBracket")) (EApp (EVar "emit") (EApp (EVar "PList") (EListLit))))
(DFunDef false "patListFor" (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "parsePatAlts")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.deferThen") (EVar "optTrailingComma")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBracket"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "PList") (EVar "ps"))))))))))
(DTypeSig false "parseTy" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTy" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTyFun")) (ELam ((PVar "lhs")) (EApp (EApp (EVar "parseOrElse") (EApp (EApp (EVar "constraintTail") (EVar "start")) (EVar "lhs"))) (EApp (EVar "deferPure") (EVar "lhs")))))))) (EVar "pos")))))
(DTypeSig false "constraintTail" (TyFun (TyCon "Int") (TyFun (TyCon "Ty") (TyApp (TyCon "Parser") (TyCon "Ty")))))
(DFunDef false "constraintTail" ((PVar "start") (PVar "lhs")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TFatArrow"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "tyArrowSkipLayout") (EVar "t"))) (ELam ((PVar "indented")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "rhs")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "deferWhen") (EVar "indented")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "expectTok") (EVar "TDedent")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "deferWhen") (EApp (EVar "not") (EApp (EVar "isContext") (EVar "lhs")))) (EApp (EApp (EVar "fatalAtP") (EVar "notContextMsg")) (EVar "start")))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "constrainedTy") (EApp (EVar "extractConstraints") (EVar "lhs"))) (EVar "rhs"))))))))))))))))
(DTypeSig false "notContextMsg" (TyCon "String"))
(DFunDef false "notContextMsg" () (ELit (LString "only an interface and its arguments go before `=>` in a type, as in `Eq a => a -> Bool`; a function type is written with `->`")))
(DTypeSig false "isContext" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isContext" ((PCon "TyTuple" (PVar "parts"))) (EApp (EApp (EVar "all") (EVar "isContext")) (EVar "parts")))
(DFunDef false "isContext" ((PRec "TyCon" () true)) (EVar "True"))
(DFunDef false "isContext" ((PAs "t" (PCon "TyApp" PWild PWild))) (EApp (EVar "isSome") (EApp (EVar "tyAppSpine") (EVar "t"))))
(DFunDef false "isContext" ((POr (PCon "TyVar" PWild) (PCon "TyFun" PWild PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EVar "False"))
(DTypeSig false "constrainedTy" (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "constrainedTy" ((PVar "cs") (PCon "TyConstrained" (PVar "inner") (PVar "t"))) (EApp (EApp (EVar "TyConstrained") (EBinOp "++" (EVar "cs") (EVar "inner"))) (EVar "t")))
(DFunDef false "constrainedTy" ((PVar "cs") (PVar "t")) (EApp (EApp (EVar "TyConstrained") (EVar "cs")) (EVar "t")))
(DTypeSig false "extractConstraints" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Constraint"))))
(DFunDef false "extractConstraints" ((PCon "TyApp" (PVar "f") (PVar "a"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "f")) (EVar "a"))) (arm (PCon "Some" (PTuple (PVar "iface") (PVar "args") (PVar "loc"))) () (EListLit (EApp (EApp (EApp (EVar "constraintUnresolved") (EVar "iface")) (EVar "args")) (EVar "loc")))) (arm (PCon "None") () (EListLit))))
(DFunDef false "extractConstraints" ((PRec "TyCon" ((rf "tyConName" (PVar "iface")) (rf "tyConLoc" (PVar "loc"))) false)) (EListLit (EApp (EApp (EApp (EVar "constraintUnresolved") (EVar "iface")) (EListLit)) (EVar "loc"))))
(DFunDef false "extractConstraints" ((PCon "TyTuple" (PVar "cs"))) (EApp (EVar "concatMapC") (EVar "cs")))
(DFunDef false "extractConstraints" (PWild) (EListLit))
(DTypeSig false "tyAppSpine" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "tyAppSpine" ((PVar "t")) (EApp (EApp (EVar "tyAppSpineAcc") (EVar "t")) (EListLit)))
(DTypeSig false "tyAppSpineAcc" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "tyAppSpineAcc" ((PRec "TyCon" ((rf "tyConName" (PVar "iface")) (rf "tyConLoc" (PVar "loc"))) false) (PVar "acc")) (EApp (EVar "Some") (ETuple (EVar "iface") (EVar "acc") (EVar "loc"))))
(DFunDef false "tyAppSpineAcc" ((PCon "TyApp" (PVar "f") (PVar "a")) (PVar "acc")) (EApp (EApp (EVar "tyAppSpineAcc") (EVar "f")) (EBinOp "::" (EVar "a") (EVar "acc"))))
(DFunDef false "tyAppSpineAcc" ((POr (PCon "TyVar" PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)) PWild) (EVar "None"))
(DTypeSig false "concatMapC" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Constraint"))))
(DFunDef false "concatMapC" ((PList)) (EListLit))
(DFunDef false "concatMapC" ((PCons (PVar "t") (PVar "rest"))) (EBinOp "++" (EApp (EVar "extractConstraints") (EVar "t")) (EApp (EVar "concatMapC") (EVar "rest"))))
(DTypeSig false "parseTyFun" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyFun" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "tyFor") (EVar "t")))))
(DTypeSig false "tyFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty"))))
(DFunDef false "tyFor" ((PCon "TLt")) (EVar "parseEffectTy"))
(DFunDef false "tyFor" (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTyApp")) (ELam ((PVar "left")) (EApp (EVar "tyAfterApp") (EVar "left")))))
(DTypeSig false "tyAfterApp" (TyFun (TyCon "Ty") (TyApp (TyCon "Parser") (TyCon "Ty"))))
(DFunDef false "tyAfterApp" ((PAs "left" (PCon "TyNamed" PWild PWild PWild))) (EApp (EApp (EVar "parseOrElse") (EApp (EVar "tyArrowTail") (EVar "left"))) (EApp (EVar "failP") (EVar "namedArgNeedsArrowMsg"))))
(DFunDef false "tyAfterApp" ((PVar "left")) (EApp (EApp (EVar "parseOrElse") (EApp (EVar "tyArrowTail") (EVar "left"))) (EApp (EVar "deferPure") (EVar "left"))))
(DTypeSig false "namedArgNeedsArrowMsg" (TyCon "String"))
(DFunDef false "namedArgNeedsArrowMsg" () (ELit (LString "a named argument `(name : T)` must be followed by `->`, as in `(path : String) -> <FileRead path> Result String String`")))
(DTypeSig false "parseEffectTy" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseEffectTy" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLt"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "effectBody")) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TGt"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "inner")) (EApp (EVar "deferPure") (EApp (EApp (EVar "mkEffect") (EVar "body")) (EVar "inner"))))))))))))
(DTypeSig false "mkEffect" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "mkEffect" ((PTuple (PVar "labels") (PVar "tail")) (PVar "inner")) (EApp (EApp (EApp (EVar "TyEffect") (EVar "labels")) (EVar "tail")) (EVar "inner")))
(DTypeSig false "effectBody" (TyApp (TyCon "Parser") (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "effectBody" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "effectBodyFor") (EVar "t")))))
(DTypeSig false "effectBodyFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "effectBodyFor" ((PCon "TUpper" PWild)) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "effAtomP")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "labels")) (EApp (EApp (EVar "$core.deferThen") (EVar "pipeTail")) (ELam ((PVar "tail")) (EApp (EVar "deferPure") (ETuple (EVar "labels") (EVar "tail"))))))))
(DFunDef false "effectBodyFor" ((PCon "TIdent" PWild)) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "v")) (EApp (EApp (EVar "$core.deferThen") (EVar "pipeTail")) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "after")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "rowVariablesEnd") (EVar "after"))) (ELam (PWild) (EApp (EVar "deferPure") (ETuple (EListLit) (EBinOp "::" (EVar "v") (EVar "rest")))))))))))))
(DFunDef false "effectBodyFor" (PWild) (EApp (EVar "deferPure") (ETuple (EListLit) (EListLit))))
(DTypeSig false "rowVariablesEnd" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "rowVariablesEnd" ((PCon "TComma")) (EApp (EVar "failP") (ELit (LString "unexpected `,`; the variables of an effect row are joined with `|`, as in `<a | b>`"))))
(DFunDef false "rowVariablesEnd" (PWild) (EApp (EVar "deferPure") (ELit LUnit)))
(DTypeSig false "effAtomP" (TyApp (TyCon "Parser") (TyCon "EffAtomTy")))
(DFunDef false "effAtomP" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "upperNameP")) (ELam ((PVar "l")) (EApp (EApp (EVar "$core.deferThen") (EVar "effParamP")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "effAtomAt") (EVar "l")) (EVar "p")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))))))))))))))
(DTypeSig false "effParamP" (TyApp (TyCon "Parser") (TyCon "EffParamTy")))
(DFunDef false "effParamP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EVar "effParamDispatch") (EVar "t")) (EVar "t2")))))))
(DTypeSig false "effParamDispatch" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "EffParamTy")))))
(DFunDef false "effParamDispatch" ((PCon "TUpper" PWild) (PCon "TEqual")) (EApp (EVar "productParamP") (EVar "True")))
(DFunDef false "effParamDispatch" ((PVar "t") PWild) (EApp (EVar "effParamFor") (EVar "t")))
(DTypeSig false "productParamP" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "EffParamTy"))))
(DFunDef false "productParamP" ((PVar "named")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "productAxes") (EVar "named"))) (ELam ((PVar "axes")) (EApp (EVar "deferPure") (EApp (EVar "EPProduct") (EVar "axes"))))))
(DTypeSig false "productAxes" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))))))
(DFunDef false "productAxes" ((PVar "named")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "productAxis") (EVar "named"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "productAxesMore") (EVar "named"))) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "a") (EVar "rest"))))))))
(DTypeSig false "productAxesMore" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))))))
(DFunDef false "productAxesMore" ((PVar "named")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EApp (EVar "productAxesMoreFor") (EVar "named")) (EVar "t")) (EVar "t2")))))))
(DTypeSig false "productAxesMoreFor" (TyFun (TyCon "Bool") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))))))))
(DFunDef false "productAxesMoreFor" ((PVar "named") (PCon "TUpper" PWild) (PCon "TEqual")) (EApp (EVar "productAxes") (EVar "named")))
(DFunDef false "productAxesMoreFor" (PWild PWild PWild) (EApp (EVar "deferPure") (EListLit)))
(DTypeSig false "productAxis" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "EffParamTy")))))
(DFunDef false "productAxis" ((PVar "named")) (EApp (EApp (EVar "$core.deferThen") (EVar "upperNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "productAxisVal") (EVar "named"))) (ELam ((PVar "v")) (EApp (EVar "deferPure") (ETuple (EVar "name") (EVar "v"))))))))))
(DTypeSig false "productAxisVal" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "EffParamTy"))))
(DFunDef false "productAxisVal" ((PVar "named")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "productAxisValFor") (EVar "named")) (EVar "t")))))
(DTypeSig false "productAxisValFor" (TyFun (TyCon "Bool") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "EffParamTy")))))
(DFunDef false "productAxisValFor" (PWild (PCon "TString" (PVar "s"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "EPLit") (EVar "s"))))))
(DFunDef false "productAxisValFor" (PWild (PCon "TLBrace")) (EVar "effSetLiteralP"))
(DFunDef false "productAxisValFor" ((PCon "True") (PCon "TIdent" (PVar "n"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "EPName") (EVar "n"))))))
(DFunDef false "productAxisValFor" ((PCon "True") PWild) (EApp (EVar "failP") (ELit (LString "expected an axis value: a `\"prefix\"`, a `{set}` or an argument name"))))
(DFunDef false "productAxisValFor" ((PCon "False") (PCon "TIdent" PWild)) (EApp (EVar "failP") (ELit (LString "an axis of an authority term takes a `\"prefix\"` or a `{set}`; an argument name is allowed only in an effect row"))))
(DFunDef false "productAxisValFor" ((PCon "False") PWild) (EApp (EVar "failP") (ELit (LString "expected an axis value: a `\"prefix\"` or a `{set}`"))))
(DTypeSig false "effParamFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "EffParamTy"))))
(DFunDef false "effParamFor" ((PCon "TString" (PVar "s"))) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EIf (EBinOp "==" (EVar "s") (ELit (LString "_"))) (EApp (EApp (EVar "fatalAtP") (EVar "effHoleRetiredMsg")) (EVar "pos")) (EApp (EVar "deferPure") (EApp (EVar "EPLit") (EVar "s")))))))))
(DFunDef false "effParamFor" ((PCon "TUnderscore")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "fatalAtP") (EVar "effHoleRetiredMsg")) (EVar "pos")))))
(DFunDef false "effParamFor" ((PCon "TIdent" (PVar "n"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "EPName") (EVar "n"))))))
(DFunDef false "effParamFor" ((PCon "TLBrace")) (EVar "effSetLiteralP"))
(DFunDef false "effParamFor" (PWild) (EApp (EVar "deferPure") (EVar "EPTop")))
(DTypeSig false "effSetLiteralP" (TyApp (TyCon "Parser") (TyCon "EffParamTy")))
(DFunDef false "effSetLiteralP" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBrace"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "stringLitP")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "elems")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBrace"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "EPSet") (EVar "elems"))))))))))
(DTypeSig false "effHoleRetiredMsg" (TyCon "String"))
(DFunDef false "effHoleRetiredMsg" () (ELit (LString "the `_` effect parameter is not accepted; write the bare label `<FileRead>` for any authority, or name the argument that determines it, `<FileRead path>`")))
(DTypeSig false "pipeTail" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "pipeTail" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "pipeTailFor") (EVar "t")))))
(DTypeSig false "pipeTailFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "pipeTailFor" ((PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "v")) (EApp (EApp (EVar "$core.deferThen") (EVar "pipeTail")) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "v") (EVar "rest"))))))))))
(DFunDef false "pipeTailFor" (PWild) (EApp (EVar "deferPure") (EListLit)))
(DTypeSig false "upperNameP" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "upperNameP" () (EApp (EVar "upperNameOr") (ELit (LString "expected an effect label"))))
(DTypeSig false "upperNameOr" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "upperNameOr" ((PVar "wanted")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "upperNameFor") (EVar "wanted")) (EVar "t")))))
(DTypeSig false "upperNameFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String")))))
(DFunDef false "upperNameFor" (PWild (PCon "TUpper" (PVar "c"))) (EApp (EVar "emit") (EVar "c")))
(DFunDef false "upperNameFor" ((PVar "wanted") PWild) (EApp (EVar "failP") (EVar "wanted")))
(DTypeSig false "typeNameWanted" (TyCon "String"))
(DFunDef false "typeNameWanted" () (ELit (LString "expected a type name, which starts with a capital letter")))
(DTypeSig false "ifaceNameWanted" (TyCon "String"))
(DFunDef false "ifaceNameWanted" () (ELit (LString "expected an interface name, which starts with a capital letter")))
(DTypeSig false "constructorWanted" (TyCon "String"))
(DFunDef false "constructorWanted" () (ELit (LString "expected a constructor, as in `data T = A | B`")))
(DTypeSig false "upperQualTail" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "upperQualTail" ((PVar "head")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EApp (EVar "upperQualFor") (EVar "head")) (EVar "t")) (EVar "t2")))))))
(DTypeSig false "upperQualFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))))
(DFunDef false "upperQualFor" ((PVar "head") (PCon "TDot") (PCon "TUpper" (PVar "n"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "qualifiedLocal") (EVar "head")) (EVar "n"))))))))
(DFunDef false "upperQualFor" ((PVar "head") PWild PWild) (EApp (EVar "deferPure") (EVar "head")))
(DTypeSig false "tyArrowTail" (TyFun (TyCon "Ty") (TyApp (TyCon "Parser") (TyCon "Ty"))))
(DFunDef false "tyArrowTail" ((PVar "left")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TArrow"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "tyArrowSkipLayout") (EVar "t"))) (ELam ((PVar "indented")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "next")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "wrappedLineFollows") (EVar "next"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "right")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "deferWhen") (EVar "indented")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "expectTok") (EVar "TDedent")))))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "TyFun") (EVar "left")) (EVar "right"))))))))))))))))))
(DTypeSig false "wrappedLineFollows" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "wrappedLineFollows" ((PCon "TDedent")) (EApp (EVar "failP") (ELit (LString "expected a type after `->`; the next line is indented less than the first wrapped line of this signature, so it does not continue it: indent every wrapped line at least that far"))))
(DFunDef false "wrappedLineFollows" (PWild) (EApp (EVar "deferPure") (ELit LUnit)))
(DTypeSig false "tyArrowSkipLayout" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Bool"))))
(DFunDef false "tyArrowSkipLayout" ((PCon "TNewline")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EVar "False")))))
(DFunDef false "tyArrowSkipLayout" ((PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EVar "True")))))
(DFunDef false "tyArrowSkipLayout" (PWild) (EApp (EVar "deferPure") (EVar "False")))
(DTypeSig false "sigTy" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "sigTy" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sigTyLayout") (EVar "t"))) (ELam ((PVar "indented")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "deferWhen") (EVar "indented")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "expectTok") (EVar "TDedent")))))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "ty")))))))))))
(DTypeSig false "sigTyLayout" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Bool"))))
(DFunDef false "sigTyLayout" ((PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EVar "True")))))
(DFunDef false "sigTyLayout" (PWild) (EApp (EVar "deferPure") (EVar "False")))
(DTypeSig false "parseTyApp" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyApp" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTyAtom")) (ELam ((PVar "head")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseTyAtom"))) (ELam ((PVar "args")) (EApp (EVar "tyQualTail") (EApp (EApp (EVar "tyApplyAll") (EVar "head")) (EVar "args")))))))) (EVar "pos")))))
(DTypeSig false "tyQualTail" (TyFun (TyCon "Ty") (TyApp (TyCon "Parser") (TyCon "Ty"))))
(DFunDef false "tyQualTail" ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EApp (EVar "tyQualTailFor") (EVar "ty")) (EVar "t")) (EVar "t2")))))))
(DTypeSig false "tyQualTailFor" (TyFun (TyCon "Ty") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty"))))))
(DFunDef false "tyQualTailFor" ((PVar "ty") (PCon "TAt") (PCon "TIdent" (PVar "n"))) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "tyQualDone") (EApp (EApp (EApp (EVar "TyQual") (EVar "ty")) (EListLit (EApp (EVar "EPName") (EVar "n")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))))
(DFunDef false "tyQualTailFor" ((PVar "ty") (PCon "TAt") (PCon "TString" PWild)) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "authTermP")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "tyQualDone") (EApp (EApp (EApp (EVar "TyQual") (EVar "ty")) (EListLit (EVar "p"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))))
(DFunDef false "tyQualTailFor" ((PVar "ty") (PCon "TAt") (PCon "TLParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "qualTermP")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EVar "qualJoinTail")) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "tyQualDone") (EApp (EApp (EApp (EVar "TyQual") (EVar "ty")) (EBinOp "::" (EVar "first") (EVar "rest"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))))))))))
(DFunDef false "tyQualTailFor" ((PVar "ty") (PCon "TAt") (PCon "TUpper" PWild)) (EApp (EApp (EVar "$core.deferThen") (EVar "peek3P")) (ELam ((PVar "t3")) (EApp (EApp (EVar "tyQualLabelled") (EVar "ty")) (EVar "t3")))))
(DFunDef false "tyQualTailFor" (PWild (PCon "TAsAt") (PCon "TIdent" (PVar "n"))) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "fatalAtP") (EBinOp "++" (EBinOp "++" (ELit (LString "an authority qualifier needs a space before `@`; write `String @")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`")))) (EVar "pos")))))
(DFunDef false "tyQualTailFor" (PWild (PCon "TAsAt") (PCon "TString" (PVar "s"))) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "fatalAtP") (EBinOp "++" (EBinOp "++" (ELit (LString "an authority qualifier needs a space before `@`; write `String @\"")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "\"`")))) (EVar "pos")))))
(DFunDef false "tyQualTailFor" (PWild (PCon "TAsAt") (PCon "TLParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "fatalAtP") (ELit (LString "an authority qualifier needs a space before `@`; write `String @(...)`"))) (EVar "pos")))))
(DFunDef false "tyQualTailFor" ((PVar "ty") PWild PWild) (EApp (EVar "deferPure") (EVar "ty")))
(DTypeSig false "tyQualLabelled" (TyFun (TyCon "Ty") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty")))))
(DFunDef false "tyQualLabelled" ((PVar "ty") (PCon "TString" PWild)) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "labelledTermP")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "tyQualDone") (EApp (EApp (EApp (EVar "TyQual") (EVar "ty")) (EListLit (EVar "p"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))))
(DFunDef false "tyQualLabelled" ((PVar "ty") PWild) (EApp (EVar "deferPure") (EVar "ty")))
(DTypeSig false "labelledTermP" (TyApp (TyCon "Parser") (TyCon "EffParamTy")))
(DFunDef false "labelledTermP" () (EApp (EApp (EVar "$core.deferThen") (EVar "upperNameP")) (ELam ((PVar "l")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "labelledLiteralFor") (EVar "l")) (EVar "t")))))))
(DTypeSig false "labelledLiteralFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "EffParamTy")))))
(DFunDef false "labelledLiteralFor" ((PVar "l") (PCon "TString" (PVar "s"))) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EIf (EBinOp "==" (EVar "s") (ELit (LString "_"))) (EApp (EApp (EVar "fatalAtP") (EVar "effHoleRetiredMsg")) (EVar "pos")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "EPIn") (EVar "l")) (EVar "OriginUnresolved")) (EVar "s")))))))))
(DFunDef false "labelledLiteralFor" ((PVar "l") PWild) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "a label in a qualifier is followed by the pattern it reads, as in `@")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString " \"config/*\"`")))))
(DTypeSig false "qualTermP" (TyApp (TyCon "Parser") (TyCon "EffParamTy")))
(DFunDef false "qualTermP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EVar "qualTermFor") (EVar "t")) (EVar "t2")))))))
(DTypeSig false "qualTermFor" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "EffParamTy")))))
(DFunDef false "qualTermFor" ((PAs "t" (PCon "TUpper" PWild)) (PCon "TEqual")) (EApp (EApp (EVar "authTermFor") (EVar "t")) (EVar "TEqual")))
(DFunDef false "qualTermFor" ((PCon "TUpper" PWild) PWild) (EVar "labelledTermP"))
(DFunDef false "qualTermFor" ((PVar "t") (PVar "t2")) (EApp (EApp (EVar "authTermFor") (EVar "t")) (EVar "t2")))
(DTypeSig false "qualJoinTail" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "EffParamTy"))))
(DFunDef false "qualJoinTail" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "qualJoinTailFor") (EVar "t")))))
(DTypeSig false "qualJoinTailFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "EffParamTy")))))
(DFunDef false "qualJoinTailFor" ((PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "qualTermP")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "qualJoinTail")) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "p") (EVar "rest"))))))))))
(DFunDef false "qualJoinTailFor" (PWild) (EApp (EVar "deferPure") (EListLit)))
(DTypeSig false "tyQualDone" (TyFun (TyCon "Ty") (TyApp (TyCon "Parser") (TyCon "Ty"))))
(DFunDef false "tyQualDone" ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "tyQualDoneFor") (EVar "ty")) (EVar "t")))))
(DTypeSig false "tyQualDoneFor" (TyFun (TyCon "Ty") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty")))))
(DFunDef false "tyQualDoneFor" (PWild (PCon "TAt")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "fatalAtP") (ELit (LString "a type takes one authority qualifier"))) (EVar "pos")))))
(DFunDef false "tyQualDoneFor" ((PVar "ty") PWild) (EApp (EVar "deferPure") (EVar "ty")))
(DTypeSig false "authTermP" (TyApp (TyCon "Parser") (TyCon "EffParamTy")))
(DFunDef false "authTermP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EVar "authTermFor") (EVar "t")) (EVar "t2")))))))
(DTypeSig false "authTermFor" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "EffParamTy")))))
(DFunDef false "authTermFor" ((PCon "TUpper" PWild) (PCon "TEqual")) (EApp (EVar "productParamP") (EVar "False")))
(DFunDef false "authTermFor" ((PAs "t" (PCon "TString" PWild)) PWild) (EApp (EVar "effParamFor") (EVar "t")))
(DFunDef false "authTermFor" ((PAs "t" (PCon "TIdent" PWild)) PWild) (EApp (EVar "effParamFor") (EVar "t")))
(DFunDef false "authTermFor" ((PCon "TLBrace") PWild) (EVar "effSetLiteralP"))
(DFunDef false "authTermFor" (PWild PWild) (EApp (EVar "failP") (ELit (LString "expected an authority term: a name, a `\"pattern\"`, a `{set}` or `Axis=...` axes"))))
(DTypeSig false "authJoinTail" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "EffParamTy"))))
(DFunDef false "authJoinTail" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "authJoinTailFor") (EVar "t")))))
(DTypeSig false "authJoinTailFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "EffParamTy")))))
(DFunDef false "authJoinTailFor" ((PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "authTermP")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "authJoinTail")) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "p") (EVar "rest"))))))))))
(DFunDef false "authJoinTailFor" (PWild) (EApp (EVar "deferPure") (EListLit)))
(DTypeSig false "tyApplyAll" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Ty"))))
(DFunDef false "tyApplyAll" ((PVar "head") (PList)) (EVar "head"))
(DFunDef false "tyApplyAll" ((PVar "head") (PCons (PVar "a") (PVar "rest"))) (EApp (EApp (EVar "tyApplyAll") (EApp (EApp (EVar "TyApp") (EVar "head")) (EVar "a"))) (EVar "rest")))
(DTypeSig false "parseTyAtom" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyAtom" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EApp (EVar "withDepth") (EVar "maxNestDepth")) (EApp (EVar "FailMsg") (EVar "nestTooDeepMsg"))) (EVar "parseTyAtomRaw"))) (EVar "pos")))))
(DTypeSig false "parseTyAtomRaw" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyAtomRaw" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TUpper" (PVar "c")) () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "tyConQualTail") (EVar "c"))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (EApp (EApp (EVar "tyConUnresolved") (EVar "n")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))))))))))))) (arm (PCon "TIdent" (PVar "v")) () (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek3P")) (ELam ((PVar "t3")) (EApp (EApp (EApp (EVar "tyVarFor") (EVar "v")) (EVar "t2")) (EVar "t3"))))))) (arm (PCon "TLParen") () (EVar "parseTyParen")) (arm (PCon "TLt") () (EVar "parseBareEffectAtom")) (arm (PCon "TStar") () (EVar "parseTyAuthTop")) (arm (PCon "TString" PWild) () (EVar "parseTyAuthLit")) (arm (PCon "TLBrace") () (EVar "parseTyAuthLit")) (arm PWild () (EApp (EVar "failP") (ELit (LString "expected a type"))))))))))
(DTypeSig false "parseTyAuthTop" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyAuthTop" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TStar"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (EApp (EApp (EVar "TyAuth") (EListLit (EVar "EPTop"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))
(DTypeSig false "parseTyAuthLit" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyAuthLit" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "effParamP")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (EApp (EApp (EVar "TyAuth") (EListLit (EVar "p"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))
(DTypeSig false "parseTyAuthJoin" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyCon "Ty"))))
(DFunDef false "parseTyAuthJoin" ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "authTermP")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EVar "authJoinTail")) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (EApp (EApp (EVar "TyAuth") (EBinOp "::" (EVar "first") (EVar "rest"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))))
(DTypeSig false "tyVarFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty"))))))
(DFunDef false "tyVarFor" ((PVar "m") (PCon "TDot") (PCon "TUpper" (PVar "n"))) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is not a type; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "aliasAdvice") (EVar "m")) (EVar "n")))) (ELit (LString "")))))
(DFunDef false "tyVarFor" ((PVar "v") PWild PWild) (EApp (EVar "emit") (EApp (EVar "TyVar") (EVar "v"))))
(DTypeSig false "tyConQualTail" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "tyConQualTail" ((PVar "head")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EApp (EVar "tyConQualFor") (EVar "head")) (EVar "t")) (EVar "t2")))))))
(DTypeSig false "tyConQualFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))))
(DFunDef false "tyConQualFor" ((PVar "head") (PCon "TDot") (PCon "TUpper" (PVar "n"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "qualifiedLocal") (EVar "head")) (EVar "n"))))))))
(DFunDef false "tyConQualFor" ((PVar "head") PWild PWild) (EApp (EVar "deferPure") (EVar "head")))
(DTypeSig false "parseBareEffectAtom" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseBareEffectAtom" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLt"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "effectBody")) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TGt"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (EApp (EApp (EVar "mkRow") (EVar "body")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))))))))))))))))
(DTypeSig false "mkRow" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Loc") (TyCon "Ty"))))
(DFunDef false "mkRow" ((PTuple (PVar "labels") (PVar "tail")) (PVar "loc")) (EApp (EApp (EApp (EVar "TyRow") (EVar "labels")) (EVar "tail")) (EApp (EVar "Some") (EVar "loc"))))
(DTypeSig false "tyTupleOrSingle" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Ty")))
(DFunDef false "tyTupleOrSingle" ((PList (PVar "t"))) (EVar "t"))
(DFunDef false "tyTupleOrSingle" ((PVar "ts")) (EApp (EVar "TyTuple") (EVar "ts")))
(DTypeSig false "parseTyParen" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyParen" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EApp (EVar "parseTyParenAt") (EVar "s")) (EVar "t")) (EVar "t2")))))))))))
(DTypeSig false "parseTyParenAt" (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty"))))))
(DFunDef false "parseTyParenAt" ((PVar "s") (PCon "TString" PWild) PWild) (EApp (EVar "parseTyAuthJoin") (EVar "s")))
(DFunDef false "parseTyParenAt" ((PVar "s") (PCon "TLBrace") PWild) (EApp (EVar "parseTyAuthJoin") (EVar "s")))
(DFunDef false "parseTyParenAt" ((PVar "s") (PCon "TUpper" PWild) (PCon "TEqual")) (EApp (EVar "parseTyAuthJoin") (EVar "s")))
(DFunDef false "parseTyParenAt" ((PVar "s") (PVar "t") PWild) (EApp (EApp (EVar "parseTyParenBody") (EVar "s")) (EVar "t")))
(DTypeSig false "parseTyParenBody" (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty")))))
(DFunDef false "parseTyParenBody" ((PVar "s") (PCon "TComma")) (EApp (EApp (EVar "parseTupleCtorTail") (EVar "s")) (ELit (LInt 0))))
(DFunDef false "parseTyParenBody" (PWild (PCon "TRParen")) (EApp (EVar "failP") (ELit (LString "`()` is a value, not a type; its type is written `Unit`"))))
(DFunDef false "parseTyParenBody" (PWild (PCon "TIdent" PWild)) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EVar "parseTyParenIdent") (EVar "t2")))))
(DFunDef false "parseTyParenBody" (PWild PWild) (EVar "parseTyParenTuple"))
(DTypeSig false "parseTyParenIdent" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty"))))
(DFunDef false "parseTyParenIdent" ((PCon "TColon")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColon"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t1")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "binderDomainP") (EVar "t1")) (EVar "t2"))) (ELam ((PVar "d")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EVar "t")) (EVar "d"))))))))))))))))))
(DFunDef false "parseTyParenIdent" ((PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "v")) (EApp (EApp (EVar "$core.deferThen") (EVar "authJoinTail")) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "namesOrAuthJoin") (EVar "v")) (EVar "rest")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))))))
(DFunDef false "parseTyParenIdent" (PWild) (EVar "parseTyParenTuple"))
(DTypeSig false "binderDomainP" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "Option") (TyCon "EffAtomTy"))))))
(DFunDef false "binderDomainP" ((PCon "TAt") (PCon "TUpper" PWild)) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "upperNameP")) (ELam ((PVar "l")) (EApp (EApp (EVar "$core.deferThen") (EVar "patternMarkP")) (ELam ((PVar "pat")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (ELet false (PVar "atom") (EApp (EApp (EApp (EVar "effAtomAt") (EVar "l")) (EVar "EPTop")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EApp (EVar "deferPure") (EApp (EVar "Some") (EVariantUpdate "EffAtomTy" (EVar "atom") ((fa "eatPattern" (EVar "pat"))))))))))))))))))))
(DFunDef false "binderDomainP" ((PCon "TAsAt") (PCon "TUpper" (PVar "l"))) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "fatalAtP") (EBinOp "++" (EBinOp "++" (ELit (LString "a binder's domain needs a space before `@`; write `String @")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "`")))) (EVar "pos")))))
(DFunDef false "binderDomainP" (PWild PWild) (EApp (EVar "deferPure") (EVar "None")))
(DTypeSig false "namesOrAuthJoin" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Ty")))))
(DFunDef false "namesOrAuthJoin" ((PVar "v") (PVar "rest") (PVar "loc")) (EMatch (EApp (EApp (EVar "allNames") (EVar "rest")) (EListLit)) (arm (PCon "Some" (PVar "names")) () (EApp (EApp (EApp (EVar "TyRow") (EListLit)) (EBinOp "::" (EVar "v") (EVar "names"))) (EVar "loc"))) (arm (PCon "None") () (EApp (EApp (EVar "TyAuth") (EBinOp "::" (EApp (EVar "EPName") (EVar "v")) (EVar "rest"))) (EVar "loc")))))
(DTypeSig false "allNames" (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "allNames" ((PList) (PVar "acc")) (EApp (EVar "Some") (EApp (EVar "reverseL") (EVar "acc"))))
(DFunDef false "allNames" ((PCons (PCon "EPName" (PVar "n")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "allNames") (EVar "rest")) (EBinOp "::" (EVar "n") (EVar "acc"))))
(DFunDef false "allNames" (PWild PWild) (EVar "None"))
(DTypeSig false "parseTyParenTuple" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyParenTuple" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "parseTy")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "ts")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "optTrailingCommaTuple") (EVar "ts"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "tyTupleOrSingle") (EVar "ts")))))))))) (EVar "pos")))))
(DTypeSig false "parseTupleCtorTail" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyCon "Ty")))))
(DFunDef false "parseTupleCtorTail" ((PVar "s") (PVar "commas")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "tupleCtorTailFor") (EVar "s")) (EVar "commas")) (EVar "t")))))
(DTypeSig false "tupleCtorTailFor" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty"))))))
(DFunDef false "tupleCtorTailFor" ((PVar "s") (PVar "commas") (PCon "TComma")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "parseTupleCtorTail") (EVar "s")) (EBinOp "+" (EVar "commas") (ELit (LInt 1)))))))
(DFunDef false "tupleCtorTailFor" ((PVar "s") (PVar "commas") (PCon "TRParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "tupleCtorTyOfArity") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))) (EBinOp "+" (EVar "commas") (ELit (LInt 1)))))))))))
(DFunDef false "tupleCtorTailFor" (PWild PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `,` or `)` in the tuple type constructor"))))
(DTypeSig false "tupleCtorTyOfArity" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyCon "Ty")))))
(DFunDef false "tupleCtorTyOfArity" ((PVar "loc") (PVar "n")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 2))) (EBinOp "<=" (EVar "n") (ELit (LInt 5)))) (EApp (EVar "deferPure") (EApp (EApp (EVar "tyConBuiltin") (EApp (EVar "tupleCtorTyName") (EVar "n"))) (EVar "loc"))) (EApp (EVar "failP") (ELit (LString "a tuple type constructor has 2 to 5 components")))))
(DTypeSig false "tupleCtorTyName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "tupleCtorTyName" ((PLit (LInt 2))) (ELit (LString "__tuple2__")))
(DFunDef false "tupleCtorTyName" ((PLit (LInt 3))) (ELit (LString "__tuple3__")))
(DFunDef false "tupleCtorTyName" ((PLit (LInt 4))) (ELit (LString "__tuple4__")))
(DFunDef false "tupleCtorTyName" ((PLit (LInt 5))) (ELit (LString "__tuple5__")))
(DFunDef false "tupleCtorTyName" (PWild) (ELit (LString "__tuple0__")))
(DTypeSig false "parseDecl" (TyApp (TyCon "Parser") (TyCon "Decl")))
(DFunDef false "parseDecl" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TImport") () (EApp (EVar "parseImport") (EVar "False"))) (arm (PCon "TExport") () (EVar "afterExport")) (arm (PCon "TPublic") () (EVar "afterPublic")) (arm (PCon "TData") () (EApp (EVar "parseData") (EVar "VisPrivate"))) (arm (PCon "TExtern") () (EApp (EVar "parseExtern") (EVar "False"))) (arm (PCon "TProp") () (EApp (EVar "parseProp") (EVar "False"))) (arm (PCon "TTest") () (EApp (EVar "parseTest") (EVar "False"))) (arm (PCon "TBench") () (EApp (EVar "parseBench") (EVar "False"))) (arm (PCon "TEffect") () (EApp (EVar "parseEffect") (EVar "False"))) (arm (PCon "TInterface") () (EApp (EApp (EVar "parseInterface") (EVar "False")) (EVar "False"))) (arm (PCon "TImpl") () (EApp (EVar "parseImpl") (EVar "False"))) (arm (PCon "TDefault") () (EApp (EVar "afterDefault") (EVar "False"))) (arm (PCon "TType") () (EApp (EVar "parseTypeAlias") (EVar "False"))) (arm (PCon "TNewtype") () (EApp (EVar "parseNewtype") (EVar "False"))) (arm (PCon "TLet") () (EApp (EVar "parseLetGroupDecl") (EVar "False"))) (arm (PCon "TAt") () (EVar "parseAttrib")) (arm (PCon "TLParen") () (EApp (EVar "fatalP") (EApp (EVar "GenericParse") (EVar "unnamedDefinitionMsg")))) (arm PWild () (EApp (EVar "parseFunOrSig") (EVar "False")))))))
(DTypeSig false "unnamedDefinitionMsg" (TyCon "String"))
(DFunDef false "unnamedDefinitionMsg" () (ELit (LString "a top-level definition starts with its name: Medaka has no user-defined operators, and a top-level binding takes no pattern")))
(DTypeSig false "afterDefault" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "afterDefault" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDefault"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "afterDefaultFor") (EVar "pub")) (EVar "t")))))))))
(DTypeSig false "afterDefaultFor" (TyFun (TyCon "Bool") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Decl")))))
(DFunDef false "afterDefaultFor" ((PVar "pub") (PCon "TInterface")) (EApp (EApp (EVar "parseInterface") (EVar "pub")) (EVar "True")))
(DFunDef false "afterDefaultFor" (PWild (PCon "TImpl")) (EApp (EVar "failP") (EVar "defaultImplRemovedMsg")))
(DFunDef false "afterDefaultFor" (PWild PWild) (EApp (EVar "failP") (ELit (LString "expected an interface after `default`"))))
(DTypeSig false "afterExport" (TyApp (TyCon "Parser") (TyCon "Decl")))
(DFunDef false "afterExport" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TExport"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TImport") () (EApp (EVar "parseImport") (EVar "True"))) (arm (PCon "TPublic") () (EApp (EVar "failP") (ELit (LString "`public` goes before `export`: write `public export data`")))) (arm (PCon "TData") () (EApp (EVar "parseData") (EVar "VisAbstract"))) (arm (PCon "TExtern") () (EApp (EVar "parseExtern") (EVar "True"))) (arm (PCon "TProp") () (EApp (EVar "parseProp") (EVar "True"))) (arm (PCon "TTest") () (EApp (EVar "parseTest") (EVar "True"))) (arm (PCon "TBench") () (EApp (EVar "parseBench") (EVar "True"))) (arm (PCon "TEffect") () (EApp (EVar "parseEffect") (EVar "True"))) (arm (PCon "TInterface") () (EApp (EApp (EVar "parseInterface") (EVar "True")) (EVar "False"))) (arm (PCon "TImpl") () (EApp (EVar "parseImpl") (EVar "True"))) (arm (PCon "TDefault") () (EApp (EVar "afterDefault") (EVar "True"))) (arm (PCon "TType") () (EApp (EVar "parseTypeAlias") (EVar "True"))) (arm (PCon "TNewtype") () (EApp (EVar "parseNewtype") (EVar "True"))) (arm (PCon "TLet") () (EApp (EVar "parseLetGroupDecl") (EVar "True"))) (arm PWild () (EApp (EVar "parseFunOrSig") (EVar "True")))))))))))
(DTypeSig false "afterPublic" (TyApp (TyCon "Parser") (TyCon "Decl")))
(DFunDef false "afterPublic" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pubPos")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TPublic"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TExport"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "afterPublicFor") (EVar "pubPos")) (EVar "t")))))))))))))))
(DTypeSig false "afterPublicFor" (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Decl")))))
(DFunDef false "afterPublicFor" (PWild (PCon "TData")) (EApp (EVar "parseData") (EVar "VisPublic")))
(DFunDef false "afterPublicFor" ((PVar "pubPos") (PCon "TExtern")) (EApp (EApp (EVar "fatalProblemAtP") (EApp (EVar "PublicDataOnly") (EVar "True"))) (EVar "pubPos")))
(DFunDef false "afterPublicFor" ((PVar "pubPos") PWild) (EApp (EApp (EVar "fatalProblemAtP") (EApp (EVar "PublicDataOnly") (EVar "False"))) (EVar "pubPos")))
(DTypeSig false "parseFunOrSig" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseFunOrSig" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (ELet false (PVar "site") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1)))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "params")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TColon") () (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "sigTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "DTypeSig") (EVar "pub")) (EVar "name")) (EVar "ty")) (EVar "site")))))))))) (arm (PCon "TEqual") () (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBody")) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "name")) (EVar "params")) (EVar "body")) (EVar "site")) (EVar "noBinderId")))))))))) (arm (PCon "TIndent") () (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArms")) (ELam ((PVar "arms")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "guardArmsWhereOpt") (EVar "arms"))) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "name")) (EVar "params")) (EVar "body")) (EVar "site")) (EVar "noBinderId")))))))))))))) (arm (PCon "TPipe") () (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArm")) (ELam ((PVar "arm")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "name")) (EVar "params")) (EApp (EVar "EGuards") (EListLit (EVar "arm")))) (EVar "site")) (EVar "noBinderId")))))))) (arm (PCon "TIf") () (EApp (EVar "failP") (EVar "clauseGuardIf"))) (arm (PCon "TRec") () (EApp (EVar "fatalP") (EApp (EVar "reservedKeywordMsg") (ELit (LString "rec"))))) (arm (PCon "TLet") () (EApp (EVar "fatalP") (EApp (EVar "reservedKeywordMsg") (ELit (LString "let"))))) (arm PWild () (EApp (EApp (EVar "noPatternHere") (EVar "noBodyMsg")) (EVar "t"))))))))))))))))
(DTypeSig false "noBodyMsg" (TyCon "String"))
(DFunDef false "noBodyMsg" () (ELit (LString "expected `:` or `=` after the definition head; a statement goes in an indented block, as under `main =`")))
(DTypeSig false "clauseGuardIf" (TyCon "String"))
(DFunDef false "clauseGuardIf" () (ELit (LString "a clause is guarded with `|`, as in `f x | x > 0 = …`; `if` guards a `match` arm")))
(DTypeSig false "parseExtern" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseExtern" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TExtern"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "parseExternFor") (EVar "pub")) (EVar "t")))))))
(DTypeSig false "parseExternFor" (TyFun (TyCon "Bool") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Decl")))))
(DFunDef false "parseExternFor" ((PVar "pub") (PCon "TData")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TData"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "locatedUpperNameP") (EVar "typeNameWanted"))) (ELam ((PVar "named")) (ELet false (PVar "name") (EApp (EVar "fst") (EVar "named")) (ELet false (PVar "nameLoc") (EApp (EVar "snd") (EVar "named")) (EApp (EApp (EVar "$core.deferThen") (EVar "tyParamsP")) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "externDataEnd") (EVar "pub")) (EVar "name")) (EVar "ps")) (EVar "t"))) (ELam ((PVar "d")) (EApp (EVar "deferPure") (EApp (EApp (EVar "setDeclNameLoc") (EVar "nameLoc")) (EVar "d"))))))))))))))))
(DFunDef false "parseExternFor" ((PVar "pub") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "externName")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColon"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "u")) (EApp (EApp (EVar "$core.deferThen") (EIf (EApp (EVar "endsInBindClause") (EVar "ty")) (EApp (EVar "failP") (EVar "bindClauseLineMsg")) (EApp (EVar "deferPure") (ELit LUnit)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "externBindsFor") (EVar "t")) (EVar "u"))) (ELam ((PVar "binds")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "strayBindClauseP")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "DExtern") (ERecordCreate "ExternDecl" ((fa "edPub" (EVar "pub")) (fa "edName" (EVar "name")) (fa "edTy" (EVar "ty")) (fa "edLoc" (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "e"))) (fa "edBinds" (EVar "binds")))))))))))))))))))))))))))))))
(DTypeSig false "bindClauseLineMsg" (TyCon "String"))
(DFunDef false "bindClauseLineMsg" () (ELit (LString "each `bind` clause goes on a line of its own under the signature, all at one indentation")))
(DTypeSig false "endsInBindClause" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "endsInBindClause" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "endsInBindClause") (EVar "t")))
(DFunDef false "endsInBindClause" ((PCon "TyFun" PWild (PVar "t"))) (EApp (EVar "endsInBindClause") (EVar "t")))
(DFunDef false "endsInBindClause" ((PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "any") (EVar "isFfiAtom")) (EVar "atoms")) (EApp (EVar "spineBinds") (EVar "t"))) (EApp (EVar "endsInBindClause") (EVar "t"))))
(DFunDef false "endsInBindClause" (PWild) (EVar "False"))
(DTypeSig false "isFfiAtom" (TyFun (TyCon "EffAtomTy") (TyCon "Bool")))
(DFunDef false "isFfiAtom" ((PVar "atom")) (EBinOp "==" (EFieldAccess (EVar "atom") "eatLabel") (ELit (LString "FFI"))))
(DTypeSig false "spineBinds" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "spineBinds" ((PCon "TyApp" (PCon "TyApp" (PCon "TyApp" PWild (PCon "TyVar" (PLit (LString "bind")))) (PCon "TyVar" PWild)) PWild)) (EVar "True"))
(DFunDef false "spineBinds" ((PCon "TyApp" (PVar "f") PWild)) (EApp (EVar "spineBinds") (EVar "f")))
(DFunDef false "spineBinds" (PWild) (EVar "False"))
(DTypeSig false "strayBindClauseP" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "strayBindClauseP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "u")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek3P")) (ELam ((PVar "v")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek4P")) (ELam ((PVar "end")) (EMatch (ETuple (EVar "t") (EVar "u") (EVar "v") (EVar "end")) (arm (PTuple (PCon "TIdent" (PLit (LString "bind"))) (PCon "TIdent" PWild) (PCon "TString" PWild) (POr (PCon "TNewline") (PCon "TEof"))) () (EApp (EVar "failP") (EVar "bindClauseLineMsg"))) (arm PWild () (EApp (EVar "deferPure") (ELit LUnit)))))))))))))
(DTypeSig false "externBindsFor" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ExternBind"))))))
(DFunDef false "externBindsFor" ((PCon "TIndent") (PCon "TIdent" (PLit (LString "bind")))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "externBindLines")) (ELam ((PVar "binds")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "binds")))))))))
(DFunDef false "externBindsFor" (PWild PWild) (EApp (EVar "deferPure") (EListLit)))
(DTypeSig false "externBindLines" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ExternBind"))))
(DFunDef false "externBindLines" () (EApp (EApp (EVar "$core.deferThen") (EVar "externBindP")) (ELam ((PVar "b")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "end")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "bindClauseEndP") (EVar "end"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EIf (EBinOp "==" (EVar "t") (EVar "TDedent")) (EApp (EVar "deferPure") (EListLit)) (EVar "externBindLines"))) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "b") (EVar "rest"))))))))))))))))
(DTypeSig false "bindClauseEndP" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "bindClauseEndP" ((POr (PCon "TNewline") (PCon "TDedent") (PCon "TEof"))) (EApp (EVar "deferPure") (ELit LUnit)))
(DFunDef false "bindClauseEndP" ((PCon "TIndent")) (EApp (EVar "failP") (EVar "bindClauseLineMsg")))
(DFunDef false "bindClauseEndP" (PWild) (EApp (EVar "failP") (ELit (LString "a `bind` clause ends at its symbol; remove what follows it"))))
(DTypeSig false "externBindP" (TyApp (TyCon "Parser") (TyCon "ExternBind")))
(DFunDef false "externBindP" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EIf (EBinOp "==" (EVar "t") (EApp (EVar "TIdent") (ELit (LString "bind")))) (EVar "advance") (EApp (EVar "failP") (ELit (LString "expected `bind`"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "h")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "bindHostFor") (EVar "h"))) (ELam ((PVar "host")) (EApp (EApp (EVar "$core.deferThen") (EVar "stringLitP")) (ELam ((PVar "symbol")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "e")) (EApp (EVar "deferPure") (ERecordCreate "ExternBind" ((fa "ebHost" (EVar "host")) (fa "ebSymbol" (EVar "symbol")) (fa "ebLoc" (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "e")))))))))))))))))))))))
(DTypeSig false "bindHostFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "bindHostFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "bindHostFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a host after `bind`, such as `c` or `js`"))))
(DTypeSig false "externDataEnd" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn")))) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Decl")))))))
(DFunDef false "externDataEnd" (PWild PWild PWild (PCon "TEqual")) (EApp (EVar "failP") (ELit (LString "an `extern data` type has no constructors; drop the `= ...`"))))
(DFunDef false "externDataEnd" (PWild PWild PWild (PCon "TDeriving")) (EApp (EVar "failP") (ELit (LString "an `extern data` type has no constructors to derive from; drop the `deriving` clause"))))
(DFunDef false "externDataEnd" ((PVar "pub") (PVar "name") (PVar "ps") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "externDataUnresolved") (EVar "pub")) (EVar "name")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "ps"))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "ps")))))))
(DTypeSig false "locatedUpperNameP" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "Loc")))))
(DFunDef false "locatedUpperNameP" ((PVar "wanted")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperNameOr") (EVar "wanted"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (ETuple (EVar "name") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))))))))))))
(DTypeSig false "parseTypeAlias" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseTypeAlias" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TType"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "locatedUpperNameP") (EVar "typeNameWanted"))) (ELam ((PVar "named")) (ELet false (PVar "name") (EApp (EVar "fst") (EVar "named")) (ELet false (PVar "nameLoc") (EApp (EVar "snd") (EVar "named")) (EApp (EApp (EVar "$core.deferThen") (EVar "tyParamsP")) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "setDeclNameLoc") (EVar "nameLoc")) (EApp (EApp (EApp (EApp (EApp (EVar "dTypeAliasUnresolved") (EVar "pub")) (EVar "name")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "ps"))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "ps"))) (EVar "ty")))))))))))))))))))
(DTypeSig false "parseNewtype" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseNewtype" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TNewtype"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "locatedUpperNameP") (EVar "typeNameWanted"))) (ELam ((PVar "named")) (ELet false (PVar "name") (EApp (EVar "fst") (EVar "named")) (ELet false (PVar "nameLoc") (EApp (EVar "snd") (EVar "named")) (EApp (EApp (EVar "$core.deferThen") (EVar "tyParamsP")) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperNameOr") (ELit (LString "expected a constructor, as in `newtype T = T Int`")))) (ELam ((PVar "con")) (EApp (EApp (EVar "$core.deferThen") (EVar "ctorBindersP")) (ELam ((PVar "binders")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "fty")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newtypeDerives") (EVar "t"))) (ELam ((PVar "derives")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "setDeclNameLoc") (EVar "nameLoc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dNewtypeUnresolved") (EVar "pub")) (EVar "name")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "ps"))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "ps"))) (EVar "con")) (EVar "binders")) (EVar "fty")) (EVar "derives")))))))))))))))))))))))))))
(DTypeSig false "parseLetGroupDecl" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseLetGroupDecl" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLet"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRec"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "letRecDeclClause")) (ELam ((PVar "c")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "DLetGroup") (EVar "pub")) (EApp (EVar "coalesceClauses") (EListLit (EVar "c"))))))))))))))
(DTypeSig false "letRecDeclClause" (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc"))))
(DFunDef false "letRecDeclClause" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "pats")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBody")) (ELam ((PVar "body")) (EApp (EVar "deferPure") (ETuple (EVar "name") (EVar "pats") (EVar "body") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1)))))))))))))))))))
(DTypeSig false "parseAttrib" (TyApp (TyCon "Parser") (TyCon "Decl")))
(DFunDef false "parseAttrib" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "atPos")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TAt"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "label")) (EApp (EApp (EVar "attribNamed") (EVar "atPos")) (EVar "label")))))))))
(DTypeSig false "attribNamed" (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Decl")))))
(DFunDef false "attribNamed" ((PVar "atPos") (PCon "TUpper" (PVar "l"))) (EApp (EApp (EVar "fatalAtP") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a label after `@` is followed by the pattern it reads, as in `String @")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString " \"config/*\"`, or is the domain of a binder, `(p : String @"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ")`")))) (EVar "atPos")))
(DFunDef false "attribNamed" ((PVar "atPos") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "attrArg") (EVar "atPos")) (EVar "name")) (EVar "t"))) (ELam ((PVar "attr")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseDecl")) (ELam ((PVar "inner")) (EApp (EVar "deferPure") (EApp (EApp (EVar "DAttrib") (EListLit (EVar "attr"))) (EVar "inner"))))))))))))))
(DTypeSig false "attrArg" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Attr"))))))
(DFunDef false "attrArg" ((PVar "atPos") (PVar "name") (PCon "TString" (PVar "msg"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EApp (EVar "mkAttr") (EVar "atPos")) (EVar "name")) (EApp (EVar "Some") (EVar "msg"))))))
(DFunDef false "attrArg" ((PVar "atPos") (PVar "name") PWild) (EApp (EApp (EApp (EVar "mkAttr") (EVar "atPos")) (EVar "name")) (EVar "None")))
(DTypeSig false "mkAttr" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Parser") (TyCon "Attr"))))))
(DFunDef false "mkAttr" (PWild (PLit (LString "deprecated")) (PVar "msg")) (EApp (EVar "deferPure") (EApp (EVar "AttrDeprecated") (EVar "msg"))))
(DFunDef false "mkAttr" ((PVar "atPos") (PVar "name") (PVar "msg")) (EMatch (EApp (EVar "bareAttr") (EVar "name")) (arm (PCon "None") () (EApp (EApp (EVar "fatalAtP") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown declaration attribute `@")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`; the attributes are `@deprecated \"msg\"`, `@inline`, `@must_use` and `@noinline`")))) (EVar "atPos"))) (arm (PCon "Some" (PVar "attr")) () (EMatch (EVar "msg") (arm (PCon "None") () (EApp (EVar "deferPure") (EVar "attr"))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "fatalAtP") (EBinOp "++" (EBinOp "++" (ELit (LString "`@")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes no message")))) (EVar "atPos")))))))
(DTypeSig false "bareAttr" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Attr"))))
(DFunDef false "bareAttr" ((PLit (LString "inline"))) (EApp (EVar "Some") (EVar "AttrInline")))
(DFunDef false "bareAttr" ((PLit (LString "must_use"))) (EApp (EVar "Some") (EVar "AttrMustUse")))
(DFunDef false "bareAttr" ((PLit (LString "noinline"))) (EApp (EVar "Some") (EVar "AttrNoInline")))
(DFunDef false "bareAttr" (PWild) (EVar "None"))
(DTypeSig false "externName" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "externName" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "externNameFor") (EVar "t")))))
(DTypeSig false "externNameFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "externNameFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "externNameFor" ((PCon "TUpper" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "externNameFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a name after `extern`"))))
(DTypeSig false "parseImport" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseImport" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TImport"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "importQuals")) (ELam ((PVar "quals")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "importPathFor") (EVar "quals"))) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "noExportedAlias") (EVar "pub")) (EVar "path"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "DUse") (EVar "pub")) (EVar "path")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "e")))))))))))))))))))))
(DTypeSig false "noExportedAlias" (TyFun (TyCon "Bool") (TyFun (TyCon "UsePath") (TyApp (TyCon "Parser") (TyCon "Unit")))))
(DFunDef false "noExportedAlias" ((PCon "True") (PCon "UseAlias" PWild (PVar "a"))) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "`export import ... as ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "` is not allowed; a module alias is file-local, so write `export import m` and let the importer choose its alias")))))
(DFunDef false "noExportedAlias" ((PCon "True") (PCon "UseGroup" PWild (PVar "members"))) (EApp (EVar "failIfAliasedMember") (EVar "members")))
(DFunDef false "noExportedAlias" (PWild PWild) (EApp (EVar "deferPure") (ELit LUnit)))
(DTypeSig false "failIfAliasedMember" (TyFun (TyApp (TyCon "List") (TyCon "UseMember")) (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "failIfAliasedMember" ((PList)) (EApp (EVar "deferPure") (ELit LUnit)))
(DFunDef false "failIfAliasedMember" ((PCons (PVar "m") (PVar "rest"))) (EMatch (EApp (EVar "useMemberAlias") (EVar "m")) (arm (PCon "Some" (PVar "a")) () (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`export import` cannot rename `")) (EApp (EVar "$core.display") (EApp (EVar "useMemberOrigin") (EVar "m")))) (ELit (LString "` as `"))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "`; re-export it under its own name, `export import m.{"))) (EApp (EVar "$core.display") (EApp (EVar "useMemberOrigin") (EVar "m")))) (ELit (LString "}`"))))) (arm (PCon "None") () (EApp (EVar "failIfAliasedMember") (EVar "rest")))))
(DTypeSig false "importQuals" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importQuals" () (EApp (EApp (EVar "$core.deferThen") (EVar "importIdent")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EVar "importQualRest")) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "first") (EVar "rest"))))))))
(DTypeSig false "importQualRest" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importQualRest" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "importQualRestFor") (EVar "t")))))
(DTypeSig false "importQualRestFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importQualRestFor" ((PCon "TDot")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "importIdent")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "importQualRest")) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "x") (EVar "rest"))))))))))
(DFunDef false "importQualRestFor" (PWild) (EApp (EVar "deferPure") (EListLit)))
(DTypeSig false "importIdent" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "importIdent" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "importIdentFor") (EVar "t")))))
(DTypeSig false "importIdentFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "importIdentFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "importIdentFor" ((PCon "TUpper" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "importIdentFor" ((PCon "TTest")) (EApp (EVar "emit") (ELit (LString "test"))))
(DFunDef false "importIdentFor" ((PCon "TData")) (EApp (EVar "emit") (ELit (LString "data"))))
(DFunDef false "importIdentFor" ((PCon "TType")) (EApp (EVar "emit") (ELit (LString "type"))))
(DFunDef false "importIdentFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a module name in the import path"))))
(DTypeSig false "importPathFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Parser") (TyCon "UsePath"))))
(DFunDef false "importPathFor" ((PVar "quals")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "importPathForT") (EVar "quals")) (EVar "t")))))
(DTypeSig false "importPathForT" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "UsePath")))))
(DFunDef false "importPathForT" ((PVar "quals") (PCon "TDotLBrace")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "importMember")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "ms")) (EApp (EApp (EVar "$core.deferThen") (EVar "optTrailingComma")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBrace"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "noTrailingAlias") (ELit (LString "a selective import")))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "UseGroup") (EVar "quals")) (EVar "ms"))))))))))))))
(DFunDef false "importPathForT" ((PVar "quals") (PCon "TDotStar")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "noTrailingAlias") (ELit (LString "a wildcard import")))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "UseWild") (EVar "quals"))))))))
(DFunDef false "importPathForT" ((PVar "quals") (PCon "TAs")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "aliasName")) (ELam ((PVar "a")) (EApp (EVar "deferPure") (EApp (EApp (EVar "UseAlias") (EVar "quals")) (EVar "a"))))))))
(DFunDef false "importPathForT" ((PVar "quals") PWild) (EApp (EVar "deferPure") (EApp (EVar "UseName") (EVar "quals"))))
(DTypeSig false "noTrailingAlias" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "noTrailingAlias" ((PVar "what")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "noTrailingAliasFor") (EVar "what")) (EVar "t")))))
(DTypeSig false "noTrailingAliasFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit")))))
(DFunDef false "noTrailingAliasFor" ((PVar "what") (PCon "TAs")) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "`as` cannot alias ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString "; write `import m as A` to alias the whole module")))))
(DFunDef false "noTrailingAliasFor" (PWild PWild) (EApp (EVar "deferPure") (ELit LUnit)))
(DTypeSig false "importMember" (TyApp (TyCon "Parser") (TyCon "UseMember")))
(DFunDef false "importMember" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "importMemberFor") (EVar "s")) (EVar "t")))))))
(DTypeSig false "importMemberFor" (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "UseMember")))))
(DFunDef false "importMemberFor" ((PVar "s") (PCon "TIdent" (PVar "x"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EApp (EVar "memberAliasOrNot") (EVar "s")) (EVar "x")) (EVar "False")))))
(DFunDef false "importMemberFor" ((PVar "s") (PCon "TUpper" (PVar "x"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "withAllOrNot") (EVar "s")) (EVar "x")))))
(DFunDef false "importMemberFor" (PWild PWild) (EApp (EVar "failP") (ELit (LString "expected an imported name"))))
(DTypeSig false "withAllOrNot" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "UseMember")))))
(DFunDef false "withAllOrNot" ((PVar "s") (PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "withAllFor") (EVar "s")) (EVar "x")) (EVar "t")))))
(DTypeSig false "withAllFor" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "UseMember"))))))
(DFunDef false "withAllFor" ((PVar "s") (PVar "x") (PCon "TLParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDotDot"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "noMemberAlias") (EVar "x"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "x")) (EVar "True")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "None"))))))))))))))))
(DFunDef false "withAllFor" ((PVar "s") (PVar "x") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "noMemberAlias") (EVar "x"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "x")) (EVar "False")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "None"))))))))))
(DTypeSig false "noMemberAlias" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "noMemberAlias" ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "noMemberAliasFor") (EVar "x")) (EVar "t")))))
(DTypeSig false "noMemberAliasFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit")))))
(DFunDef false "noMemberAliasFor" ((PVar "x") (PCon "TAs")) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` is a type or constructor and cannot be aliased; import it under its own name")))))
(DFunDef false "noMemberAliasFor" (PWild PWild) (EApp (EVar "deferPure") (ELit LUnit)))
(DTypeSig false "memberAliasOrNot" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "UseMember"))))))
(DFunDef false "memberAliasOrNot" ((PVar "s") (PVar "x") (PVar "allCtors")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "memberAliasFor") (EVar "s")) (EVar "x")) (EVar "allCtors")) (EVar "t")))))
(DTypeSig false "memberAliasFor" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "UseMember")))))))
(DFunDef false "memberAliasFor" ((PVar "s") (PVar "x") (PVar "allCtors") (PCon "TAs")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "memberAliasName")) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "x")) (EVar "allCtors")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EApp (EVar "Some") (EVar "a")))))))))))))
(DFunDef false "memberAliasFor" ((PVar "s") (PVar "x") (PVar "allCtors") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "x")) (EVar "allCtors")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "None"))))))))
(DTypeSig false "memberAliasName" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "memberAliasName" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "memberAliasNameFor") (EVar "t")))))
(DTypeSig false "memberAliasNameFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "memberAliasNameFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "memberAliasNameFor" ((PCon "TUpper" (PVar "x"))) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "a value member's alias must be lowercase; `as ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` names a type or constructor")))))
(DFunDef false "memberAliasNameFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected an alias after `as`"))))
(DTypeSig false "aliasName" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "aliasName" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "aliasNameFor") (EVar "t")))))
(DTypeSig false "aliasNameFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "aliasNameFor" ((PCon "TUpper" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "aliasNameFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "a module alias must be capitalized; `as ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` is lowercase")))))
(DFunDef false "aliasNameFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected an alias after `as`"))))
(DTypeSig false "stringLitP" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "stringLitP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "stringLitFor") (EVar "t")))))
(DTypeSig false "stringLitFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "stringLitFor" ((PCon "TString" (PVar "s"))) (EApp (EVar "emit") (EVar "s")))
(DFunDef false "stringLitFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a string literal"))))
(DTypeSig false "interpolatedNameMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "interpolatedNameMsg" ((PVar "kw")) (EBinOp "++" (EBinOp "++" (ELit (LString "a `")) (EApp (EVar "$core.display") (EVar "kw"))) (ELit (LString "` name must be a plain string literal, not an interpolated string"))))
(DTypeSig false "propNameFor" (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String")))))
(DFunDef false "propNameFor" ((PVar "propPos") (PCon "TInterpOpen" PWild)) (EApp (EApp (EVar "fatalAtP") (EApp (EVar "interpolatedNameMsg") (ELit (LString "prop")))) (EVar "propPos")))
(DFunDef false "propNameFor" (PWild (PVar "t")) (EApp (EVar "stringLitFor") (EVar "t")))
(DTypeSig false "parseProp" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseProp" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "propPos")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TProp"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "propNameFor") (EVar "propPos")) (EVar "t"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "propParam"))) (ELam ((PVar "params")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBody")) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "DProp") (EVar "pub")) (EVar "name")) (EVar "params")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "propPos")) (EBinOp "+" (EVar "propPos") (ELit (LInt 1))))) (EVar "body"))))))))))))))))))))))
(DTypeSig false "propParam" (TyApp (TyCon "Parser") (TyCon "PropParam")))
(DFunDef false "propParam" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColon"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "PropParam") (EVar "name")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1))))) (EVar "noBinderId")) (EVar "ty"))))))))))))))))))
(DTypeSig false "parseTest" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseTest" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "testPos")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TTest"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "parseTestRest") (EVar "pub")) (EVar "testPos")) (EVar "t")))))))))
(DTypeSig false "parseTestRest" (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Decl"))))))
(DFunDef false "parseTestRest" ((PVar "pub") (PVar "testPos") (PCon "TString" PWild)) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "stringLitP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBody")) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "DTest") (EVar "pub")) (EVar "name")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "testPos")) (EBinOp "+" (EVar "testPos") (ELit (LInt 1))))) (EVar "body"))))))))))))))
(DFunDef false "parseTestRest" (PWild (PVar "testPos") (PCon "TInterpOpen" PWild)) (EApp (EApp (EVar "fatalAtP") (EApp (EVar "interpolatedNameMsg") (ELit (LString "test")))) (EVar "testPos")))
(DFunDef false "parseTestRest" (PWild (PVar "testPos") PWild) (EApp (EApp (EVar "fatalProblemAtP") (EApp (EVar "ReservedKeyword") (ELit (LString "test")))) (EVar "testPos")))
(DTypeSig false "benchRemovedMsg" (TyCon "String"))
(DFunDef false "benchRemovedMsg" () (ELit (LString "`bench` has been removed; delete the declaration")))
(DTypeSig false "parseBench" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseBench" (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "benchPos")) (EApp (EApp (EVar "fatalAtP") (EVar "benchRemovedMsg")) (EVar "benchPos")))))
(DTypeSig false "parseEffect" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseEffect" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEffect"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "upperNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EVar "effDomainP")) (ELam ((PVar "dom")) (EApp (EApp (EVar "$core.deferThen") (EVar "effAxesP")) (ELam ((PVar "axes")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "effectDeclUnstamped") (EVar "pub")) (EVar "name")) (EVar "dom")) (EVar "axes")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))))))))))
(DTypeSig false "effAxesP" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "effAxesP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "effAxesFor") (EVar "t")))))
(DTypeSig false "effAxesFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "effAxesFor" ((PCon "TLParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "effAxisP")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "axes")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "axes")))))))))
(DFunDef false "effAxesFor" (PWild) (EApp (EVar "deferPure") (EListLit)))
(DTypeSig false "effAxisP" (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "effAxisP" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperNameOr") (ELit (LString "expected an axis name, as in `(Host : Prefix)`")))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColon"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperNameOr") (ELit (LString "expected a domain, as in `(Host : Prefix)`")))) (ELam ((PVar "dom")) (EApp (EVar "deferPure") (ETuple (EVar "name") (EVar "dom"))))))))))
(DTypeSig false "effDomainP" (TyApp (TyCon "Parser") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "effDomainP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "effDomainFor") (EVar "t")))))
(DTypeSig false "effDomainFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "effDomainFor" ((PCon "TUpper" (PVar "d"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "Some") (EVar "d"))))))
(DFunDef false "effDomainFor" (PWild) (EApp (EVar "deferPure") (EVar "None")))
(DTypeSig false "parseInterface" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl")))))
(DFunDef false "parseInterface" ((PVar "pub") (PVar "isDefault")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "kw")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TInterface"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "deferWhen") (EBinOp "==" (EVar "t") (EVar "TLParen"))) (EApp (EVar "fatalP") (EVar "ifaceConstraintsFirstMsg")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "locatedUpperNameP") (EVar "ifaceNameWanted"))) (ELam ((PVar "named")) (ELet false (PVar "name") (EApp (EVar "fst") (EVar "named")) (ELet false (PVar "nameLoc") (EApp (EVar "snd") (EVar "named")) (EApp (EApp (EVar "$core.deferThen") (EVar "tyParamsP")) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.deferThen") (EVar "ifaceSuper")) (ELam ((PVar "supers")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "ifaceBody") (EVar "kw"))) (ELam ((PVar "methods")) (EApp (EVar "deferPure") (EApp (EApp (EVar "setDeclNameLoc") (EVar "nameLoc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dInterfaceUnresolved") (EVar "pub")) (EVar "isDefault")) (EVar "name")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "ps"))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "ps"))) (EVar "supers")) (EVar "methods")))))))))))))))))))))))
(DTypeSig false "ifaceSuper" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Super"))))
(DFunDef false "ifaceSuper" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "ifaceSuperFor") (EVar "t")))))
(DTypeSig false "ifaceSuperFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Super")))))
(DFunDef false "ifaceSuperFor" ((PCon "TRequires")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "sepBy1") (EVar "ifaceSuperEntry")) (EApp (EVar "expectTok") (EVar "TComma"))))))
(DFunDef false "ifaceSuperFor" (PWild) (EApp (EVar "deferPure") (EListLit)))
(DTypeSig false "ifaceSuperEntry" (TyApp (TyCon "Parser") (TyCon "Super")))
(DFunDef false "ifaceSuperEntry" () (EApp (EApp (EVar "$core.deferThen") (EVar "ifaceNameP")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "name") (PVar "loc")) () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "lowerNameP"))) (ELam ((PVar "params")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EIf (EApp (EVar "startsSuperArg") (EVar "t")) (EApp (EVar "fatalP") (EApp (EVar "superArgNotVariableMsg") (EVar "name"))) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "superUnresolved") (EVar "name")) (EVar "params")) (EApp (EVar "Some") (EVar "loc"))))))))))))))
(DTypeSig false "ifaceNameP" (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "Loc"))))
(DFunDef false "ifaceNameP" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperNameOr") (EVar "ifaceNameWanted"))) (ELam ((PVar "head")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperQualTail") (EVar "head"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (ETuple (EVar "name") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))))))))))))))
(DTypeSig false "superArgNotVariableMsg" (TyFun (TyCon "String") (TyCon "ParseDiagnosticKind")))
(DFunDef false "superArgNotVariableMsg" ((PVar "name")) (EApp (EVar "GenericParse") (EBinOp "++" (EBinOp "++" (ELit (LString "an argument of the superinterface `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` must be a type variable of the interface being declared")))))
(DTypeSig false "startsSuperArg" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "startsSuperArg" ((POr (PCon "TUpper" PWild) (PCon "TLParen") (PCon "TLBracket") (PCon "TLt"))) (EVar "True"))
(DFunDef false "startsSuperArg" (PWild) (EVar "False"))
(DTypeSig false "ifaceBody" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "IfaceMethod")))))
(DFunDef false "ifaceBody" ((PVar "kw")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "ifaceBodyFor") (EVar "kw")) (EVar "t")))))
(DTypeSig false "ifaceBodyFor" (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "IfaceMethod"))))))
(DFunDef false "ifaceBodyFor" (PWild (PCon "TWhere")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "ifaceWhereBody") (EVar "t")))))))
(DFunDef false "ifaceBodyFor" ((PVar "kw") (PVar "t")) (EIf (EApp (EVar "endsDecl") (EVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EListLit)))) (EIf (EBinOp "==" (EVar "t") (EVar "TFatArrow")) (EApp (EVar "fatalP") (EVar "ifaceConstraintsFirstMsg")) (EIf (EVar "otherwise") (EApp (EApp (EVar "fatalProblemAtP") (EVar "missingWhereIfaceMsg")) (EVar "kw")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "ifaceWhereBody" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "IfaceMethod")))))
(DFunDef false "ifaceWhereBody" ((PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "ifaceMembers")) (ELam ((PVar "ms")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EVar "ms")))))))))))
(DFunDef false "ifaceWhereBody" ((PVar "t")) (EIf (EApp (EVar "endsDecl") (EVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EListLit)))) (EIf (EVar "otherwise") (EApp (EVar "fatalP") (EVar "sameLineWhereIfaceMsg")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "endsDecl" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "endsDecl" ((PCon "TNewline")) (EVar "True"))
(DFunDef false "endsDecl" ((PCon "TDedent")) (EVar "True"))
(DFunDef false "endsDecl" ((PCon "TEof")) (EVar "True"))
(DFunDef false "endsDecl" (PWild) (EVar "False"))
(DTypeSig false "missingWhereIfaceMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "missingWhereIfaceMsg" () (EApp (EVar "MissingWhere") (ELit (LString "interface"))))
(DTypeSig false "missingWhereImplMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "missingWhereImplMsg" () (EApp (EVar "MissingWhere") (ELit (LString "impl"))))
(DTypeSig false "sameLineWhereIfaceMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "sameLineWhereIfaceMsg" () (EApp (EVar "WhereSameLine") (ELit (LString "interface"))))
(DTypeSig false "sameLineWhereImplMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "sameLineWhereImplMsg" () (EApp (EVar "WhereSameLine") (ELit (LString "impl"))))
(DTypeSig false "ifaceMembers" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "IfaceMethod"))))
(DFunDef false "ifaceMembers" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EVar "ifaceMembersLoop"))))
(DTypeSig false "ifaceMembersLoop" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "IfaceMethod"))))
(DFunDef false "ifaceMembersLoop" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "ifaceMembersCons")) (EApp (EVar "deferPure") (EListLit)))) (EVar "pos")))))
(DTypeSig false "ifaceMembersCons" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "IfaceMethod"))))
(DFunDef false "ifaceMembersCons" () (EApp (EApp (EVar "$core.deferThen") (EVar "ifaceMember")) (ELam ((PVar "m")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "ifaceMembersLoop")) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "m") (EVar "rest"))))))))))
(DTypeSig false "ifaceMember" (TyApp (TyCon "Parser") (TyCon "IfaceMethod")))
(DFunDef false "ifaceMember" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "pats")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "ifaceMemberRest") (EVar "name")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))) (EVar "pats")) (EVar "t")))))))))))))))
(DTypeSig false "lastCodePos" (TyApp (TyCon "Parser") (TyCon "Int")))
(DFunDef false "lastCodePos" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EApp (EApp (EVar "codeBefore") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos"))) (EVar "pos")))))
(DTypeSig false "codeBefore" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "codeBefore" ((PVar "toks") (PVar "pos")) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (arm (POr (PCon "TNewline") (PCon "TIndent") (PCon "TDedent")) ((GBool (EBinOp ">" (EVar "pos") (ELit (LInt 1))))) (EApp (EApp (EVar "codeBefore") (EVar "toks")) (EBinOp "-" (EVar "pos") (ELit (LInt 1))))) (arm PWild () (EBinOp "-" (EVar "pos") (ELit (LInt 1))))))
(DTypeSig false "ifaceMemberRest" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "IfaceMethod")))))))
(DFunDef false "ifaceMemberRest" ((PVar "name") (PVar "nameLoc") PWild (PCon "TColon")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "sigTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EVar "lastCodePos")) (ELam ((PVar "end")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 6))) (EVar "end"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "name")) (EVar "ty")) (EVar "None")) (EVar "nameLoc"))))))))))))
(DFunDef false "ifaceMemberRest" ((PVar "name") (PVar "nameLoc") (PVar "pats") (PVar "t")) (EIf (EApp (EVar "startsClauseBody") (EVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "implMethodRest") (EVar "name")) (EVar "pats")) (EVar "t"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "ImplMethod" PWild (PVar "ps") (PVar "body")) () (ELet false (PVar "clause") (EApp (EApp (EVar "FunClause") (EVar "ps")) (EVar "body")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "name")) (EApp (EVar "TyVar") (ELit (LString "_")))) (EApp (EVar "Some") (EApp (EVar "MethodDefault") (EListLit (EVar "clause"))))) (EVar "nameLoc")))))))) (EIf (EVar "otherwise") (EApp (EVar "failP") (ELit (LString "expected `:`, `=` or `|` after the interface member name"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "startsClauseBody" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "startsClauseBody" ((PCon "TEqual")) (EVar "True"))
(DFunDef false "startsClauseBody" ((PCon "TPipe")) (EVar "True"))
(DFunDef false "startsClauseBody" ((PCon "TIndent")) (EVar "True"))
(DFunDef false "startsClauseBody" (PWild) (EVar "False"))
(DTypeSig false "parseImpl" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseImpl" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "kw")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TImpl"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "implHead") (EVar "pub")) (EVar "kw")) (EVar "t")))))))))
(DTypeSig false "implHead" (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Decl"))))))
(DFunDef false "implHead" ((PVar "pub") (PVar "kw") (PCon "TUpper" (PVar "u"))) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperQualTail") (EVar "u"))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "implRest") (EVar "pub")) (EVar "kw")) (EVar "n"))) (ELam ((PVar "d")) (EApp (EVar "deferPure") (EApp (EApp (EVar "setDeclNameLoc") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "d"))))))))))))))))
(DFunDef false "implHead" (PWild PWild (PCon "TIdent" PWild)) (EApp (EVar "failP") (EVar "namedImplRemovedMsg")))
(DFunDef false "implHead" (PWild PWild (PCon "TLParen")) (EApp (EVar "fatalP") (EVar "implConstraintsFirstMsg")))
(DFunDef false "implHead" (PWild PWild PWild) (EApp (EVar "failP") (ELit (LString "expected an interface name after `impl`"))))
(DTypeSig false "implForMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "implForMsg" () (EApp (EApp (EVar "ForeignForm") (ELit (LString "the type of an `impl` follows its interface with no `for`, as in `impl Eq Point where`"))) (EVar "None")))
(DTypeSig false "implConstraintsFirstMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "implConstraintsFirstMsg" () (EApp (EVar "GenericParse") (ELit (LString "an `impl` names its interface first and states its constraints after `requires`, as in `impl Eq (Box a) requires Eq a where`"))))
(DTypeSig false "ifaceConstraintsFirstMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "ifaceConstraintsFirstMsg" () (EApp (EVar "GenericParse") (ELit (LString "an `interface` is named first and states its superinterfaces after `requires`, as in `interface Ord a requires Eq a where`"))))
(DTypeSig false "implRest" (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Decl"))))))
(DFunDef false "implRest" ((PVar "pub") (PVar "kw") (PVar "iface")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "next")) (EApp (EApp (EApp (EApp (EVar "implRestFrom") (EVar "pub")) (EVar "kw")) (EVar "iface")) (EVar "next")))))
(DTypeSig false "implRestFrom" (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Decl")))))))
(DFunDef false "implRestFrom" (PWild PWild PWild (PCon "TIdent" (PLit (LString "for")))) (EApp (EVar "fatalP") (EVar "implForMsg")))
(DFunDef false "implRestFrom" ((PVar "pub") (PVar "kw") (PVar "iface") PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseTyAtom"))) (ELam ((PVar "tyargs")) (EApp (EApp (EVar "$core.deferThen") (EVar "implRequires")) (ELam ((PVar "reqs")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "implBody") (EVar "kw"))) (ELam ((PVar "methods")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "dImplUnresolved") (EVar "pub")) (EVar "iface")) (EVar "tyargs")) (EVar "reqs")) (EVar "methods"))))))))))
(DTypeSig false "namedImplRemovedMsg" (TyCon "String"))
(DFunDef false "namedImplRemovedMsg" () (ELit (LString "named impls (`impl name of Iface`) have been removed; write a plain `impl Iface`")))
(DTypeSig false "defaultImplRemovedMsg" (TyCon "String"))
(DFunDef false "defaultImplRemovedMsg" () (ELit (LString "`default impl` has been removed; write a plain `impl`")))
(DTypeSig false "implRequires" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Require"))))
(DFunDef false "implRequires" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "implRequiresFor") (EVar "t")))))
(DTypeSig false "implRequiresFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Require")))))
(DFunDef false "implRequiresFor" ((PCon "TRequires")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "sepBy1") (EVar "implRequireEntry")) (EApp (EVar "expectTok") (EVar "TComma"))))))
(DFunDef false "implRequiresFor" (PWild) (EApp (EVar "deferPure") (EListLit)))
(DTypeSig false "implRequireEntry" (TyApp (TyCon "Parser") (TyCon "Require")))
(DFunDef false "implRequireEntry" () (EApp (EApp (EVar "$core.deferThen") (EVar "ifaceNameP")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "iface") (PVar "loc")) () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseTyAtom"))) (ELam ((PVar "tys")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "requireUnresolved") (EVar "iface")) (EVar "tys")) (EApp (EVar "Some") (EVar "loc")))))))))))
(DTypeSig false "implBody" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ImplMethod")))))
(DFunDef false "implBody" ((PVar "kw")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "implBodyFor") (EVar "kw")) (EVar "t")))))
(DTypeSig false "implBodyFor" (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ImplMethod"))))))
(DFunDef false "implBodyFor" (PWild (PCon "TWhere")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "implWhereBody") (EVar "t")))))))
(DFunDef false "implBodyFor" ((PVar "kw") (PVar "t")) (EIf (EApp (EVar "endsDecl") (EVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EListLit)))) (EIf (EBinOp "==" (EVar "t") (EVar "TFatArrow")) (EApp (EVar "fatalP") (EVar "implConstraintsFirstMsg")) (EIf (EVar "otherwise") (EApp (EApp (EVar "fatalProblemAtP") (EVar "missingWhereImplMsg")) (EVar "kw")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "implWhereBody" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ImplMethod")))))
(DFunDef false "implWhereBody" ((PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "implMethods")) (ELam ((PVar "ms")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EVar "ms")))))))))))
(DFunDef false "implWhereBody" ((PVar "t")) (EIf (EApp (EVar "endsDecl") (EVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EListLit)))) (EIf (EVar "otherwise") (EApp (EVar "fatalP") (EVar "sameLineWhereImplMsg")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "implMethods" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ImplMethod"))))
(DFunDef false "implMethods" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EVar "implMethodsLoop"))))
(DTypeSig false "implMethodsLoop" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ImplMethod"))))
(DFunDef false "implMethodsLoop" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "implMethodsCons")) (EApp (EVar "deferPure") (EListLit)))) (EVar "pos")))))
(DTypeSig false "implMethodsCons" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ImplMethod"))))
(DFunDef false "implMethodsCons" () (EApp (EApp (EVar "$core.deferThen") (EVar "implMethod")) (ELam ((PVar "m")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "implMethodsLoop")) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "m") (EVar "rest"))))))))))
(DTypeSig false "implMethod" (TyApp (TyCon "Parser") (TyCon "ImplMethod")))
(DFunDef false "implMethod" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "pats")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "implMethodRest") (EVar "name")) (EVar "pats")) (EVar "t"))) (ELam ((PVar "m")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 2))) (EVar "p"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "m")))))))))))))))
(DTypeSig false "implMethodRest" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "ImplMethod"))))))
(DFunDef false "implMethodRest" ((PVar "name") (PVar "pats") (PCon "TEqual")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBody")) (ELam ((PVar "body")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "ImplMethod") (EVar "name")) (EVar "pats")) (EVar "body"))))))))
(DFunDef false "implMethodRest" ((PVar "name") (PVar "pats") (PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArms")) (ELam ((PVar "arms")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "guardArmsWhereOpt") (EVar "arms"))) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "ImplMethod") (EVar "name")) (EVar "pats")) (EVar "body"))))))))))))
(DFunDef false "implMethodRest" ((PVar "name") (PVar "pats") (PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArm")) (ELam ((PVar "arm")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "ImplMethod") (EVar "name")) (EVar "pats")) (EApp (EVar "EGuards") (EListLit (EVar "arm"))))))))
(DFunDef false "implMethodRest" (PWild PWild (PVar "t")) (EApp (EApp (EVar "noPatternHere") (ELit (LString "expected `=` or `|` after the method head"))) (EVar "t")))
(DTypeSig false "guardArmsWhereOpt" (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "guardArmsWhereOpt" ((PVar "arms")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "ownLineWhereFor") (EApp (EVar "EGuards") (EVar "arms"))) (EVar "t")))))
(DTypeSig false "ownLineWhereFor" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "ownLineWhereFor" ((PVar "body") (PCon "TWhere")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 5))) (EVar "p"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TIndent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseWhereBindings")) (ELam ((PVar "binds")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "ELetGroup") (EApp (EVar "coalesceClauses") (EVar "binds"))) (EVar "body"))))))))))))))))))
(DFunDef false "ownLineWhereFor" ((PVar "body") PWild) (EApp (EVar "deferPure") (EVar "body")))
(DTypeSig false "parseGuardArms" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "GuardArm"))))
(DFunDef false "parseGuardArms" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EIf (EBinOp "==" (EVar "t") (EVar "TEqual")) (EApp (EVar "failP") (EVar "equalsLineMsg")) (EVar "guardArmsLoop")))))))
(DTypeSig false "equalsLineMsg" (TyCon "String"))
(DFunDef false "equalsLineMsg" () (ELit (LString "the `=` of a definition goes on the line where its parameters end; move it up, and start the body on the next line")))
(DTypeSig false "guardArmsLoop" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "GuardArm"))))
(DFunDef false "guardArmsLoop" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "guardArmsCons")) (EApp (EVar "deferPure") (EListLit)))) (EVar "pos")))))
(DTypeSig false "guardArmsCons" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "GuardArm"))))
(DFunDef false "guardArmsCons" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArm")) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "guardArmsLoop")) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "a") (EVar "rest")))))))))) (EVar "pos")))))
(DTypeSig false "parseGuardArm" (TyApp (TyCon "Parser") (TyCon "GuardArm")))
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
(DTypeSig false "lowerNameP" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "lowerNameP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "lowerNameFor") (EVar "t")))))
(DTypeSig false "lowerNameFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "lowerNameFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "lowerNameFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a type parameter"))))
(DTypeSig false "tyParamsP" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn"))))))
(DFunDef false "tyParamsP" () (EApp (EVar "many") (EVar "tyParamP")))
(DTypeSig false "tyParamP" (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn")))))
(DFunDef false "tyParamP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "tyParamFor") (EVar "t")))))
(DTypeSig false "tyParamFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn"))))))
(DFunDef false "tyParamFor" ((PCon "TLParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "lowerNameP")) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColon"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "kindP")) (ELam ((PVar "k")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EVar "deferPure") (ETuple (EVar "n") (EApp (EVar "Some") (EVar "k")))))))))))))))
(DFunDef false "tyParamFor" ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "lowerNameFor") (EVar "t"))) (ELam ((PVar "n")) (EApp (EVar "deferPure") (ETuple (EVar "n") (EVar "None"))))))
(DTypeSig false "kindP" (TyApp (TyCon "Parser") (TyCon "KindAnn")))
(DFunDef false "kindP" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "kindAtomP")) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "kindArrowRest") (EVar "a")) (EVar "t"))))))) (EVar "pos")))))
(DTypeSig false "kindArrowRest" (TyFun (TyCon "KindAnn") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "KindAnn")))))
(DFunDef false "kindArrowRest" ((PVar "a") (PCon "TArrow")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "kindP")) (ELam ((PVar "b")) (EApp (EVar "deferPure") (EApp (EApp (EVar "KindArrow") (EVar "a")) (EVar "b"))))))))
(DFunDef false "kindArrowRest" ((PVar "a") PWild) (EApp (EVar "deferPure") (EVar "a")))
(DTypeSig false "kindAtomP" (TyApp (TyCon "Parser") (TyCon "KindAnn")))
(DFunDef false "kindAtomP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "kindAtomFor") (EVar "t")))))
(DTypeSig false "kindAtomFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "KindAnn"))))
(DFunDef false "kindAtomFor" ((PCon "TUpper" (PVar "c"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "Type"))) (EApp (EVar "kindAtomEmit") (EVar "KindType")) (EIf (EBinOp "==" (EVar "c") (ELit (LString "Effect"))) (EApp (EVar "kindAtomEmit") (EVar "KindEffect")) (EIf (EBinOp "==" (EVar "c") (ELit (LString "Authority"))) (EVar "kindAuthorityP") (EIf (EVar "otherwise") (EApp (EVar "failP") (EVar "kindExpectedMsg")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DFunDef false "kindAtomFor" ((PCon "TLParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "kindP")) (ELam ((PVar "k")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "k")))))))))
(DFunDef false "kindAtomFor" (PWild) (EApp (EVar "failP") (EVar "kindExpectedMsg")))
(DTypeSig false "kindExpectedMsg" (TyCon "String"))
(DFunDef false "kindExpectedMsg" () (ELit (LString "expected a kind: `Type`, `Effect`, `Authority <Label>` or an arrow between them")))
(DTypeSig false "kindAuthorityP" (TyApp (TyCon "Parser") (TyCon "KindAnn")))
(DFunDef false "kindAuthorityP" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "upperNameP")) (ELam ((PVar "l")) (EApp (EApp (EVar "$core.deferThen") (EVar "patternMarkP")) (ELam ((PVar "pat")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "kindAuthorityUnstamped") (EVar "l")) (EVar "pat")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))))))
(DTypeSig false "patternMarkP" (TyApp (TyCon "Parser") (TyCon "Bool")))
(DFunDef false "patternMarkP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "patternMarkFor") (EVar "t")))))
(DTypeSig false "patternMarkFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Bool"))))
(DFunDef false "patternMarkFor" ((PCon "TStar")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EVar "True")))))
(DFunDef false "patternMarkFor" (PWild) (EApp (EVar "deferPure") (EVar "False")))
(DTypeSig false "kindAtomEmit" (TyFun (TyCon "KindAnn") (TyApp (TyCon "Parser") (TyCon "KindAnn"))))
(DFunDef false "kindAtomEmit" ((PVar "k")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EVar "k")))))
(DTypeSig false "parseData" (TyFun (TyCon "DataVis") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseData" ((PVar "vis")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TData"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "locatedUpperNameP") (EVar "typeNameWanted"))) (ELam ((PVar "named")) (ELet false (PVar "name") (EApp (EVar "fst") (EVar "named")) (ELet false (PVar "nameLoc") (EApp (EVar "snd") (EVar "named")) (EApp (EApp (EVar "$core.deferThen") (EVar "tyParamsP")) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "dataBody") (EVar "name"))) (ELam ((PVar "bodyAndDerives")) (ELet false (PVar "variants") (EApp (EVar "fst") (EVar "bodyAndDerives")) (ELet false (PVar "blockDerives") (EApp (EVar "snd") (EVar "bodyAndDerives")) (EApp (EApp (EVar "$core.deferThen") (EVar "derivingClause")) (ELam ((PVar "outerDerives")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "setDeclNameLoc") (EVar "nameLoc")) (EApp (EApp (EVar "setDataCtorLocs") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "pcLoc"))) (EVar "variants"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dDataUnresolved") (EVar "vis")) (EVar "name")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "ps"))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "ps"))) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "pcVariant"))) (EVar "variants"))) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "pcBinders"))) (EVar "variants"))) (EApp (EApp (EVar "combineDerives") (EVar "blockDerives")) (EVar "outerDerives")))))))))))))))))))))))
(DTypeSig false "combineDerives" (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyApp (TyCon "List") (TyCon "DeriveRef")))))
(DFunDef false "combineDerives" ((PList) (PVar "outer")) (EVar "outer"))
(DFunDef false "combineDerives" ((PVar "block") PWild) (EVar "block"))
(DTypeSig false "dataBody" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyTuple (TyApp (TyCon "List") (TyCon "ParsedCtor")) (TyApp (TyCon "List") (TyCon "DeriveRef"))))))
(DFunDef false "dataBody" ((PVar "tyName")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "dataBodyFor") (EVar "tyName")) (EVar "t")))))
(DTypeSig false "dataBodyFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyApp (TyCon "List") (TyCon "ParsedCtor")) (TyApp (TyCon "List") (TyCon "DeriveRef")))))))
(DFunDef false "dataBodyFor" ((PVar "tyName") (PCon "TEqual")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "dataAfterEq") (EVar "tyName")) (EVar "t")))))))
(DFunDef false "dataBodyFor" ((PVar "tyName") (PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "dataVariantsN") (EVar "tyName"))) (ELam ((PVar "vs")) (EApp (EApp (EVar "$core.deferThen") (EVar "derivingClause")) (ELam ((PVar "derives")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EVar "deferPure") (ETuple (EVar "vs") (EVar "derives"))))))))))))))))
(DFunDef false "dataBodyFor" (PWild PWild) (EApp (EVar "deferPure") (ETuple (EListLit) (EListLit))))
(DTypeSig false "dataAfterEq" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyApp (TyCon "List") (TyCon "ParsedCtor")) (TyApp (TyCon "List") (TyCon "DeriveRef")))))))
(DFunDef false "dataAfterEq" ((PVar "tyName") (PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "optPipe")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "dataVariantsN") (EVar "tyName"))) (ELam ((PVar "vs")) (EApp (EApp (EVar "$core.deferThen") (EVar "derivingClause")) (ELam ((PVar "derives")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EVar "deferPure") (ETuple (EVar "vs") (EVar "derives"))))))))))))))))))
(DFunDef false "dataAfterEq" ((PVar "tyName") PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "dataVariantsN") (EVar "tyName"))) (ELam ((PVar "vs")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "inlineTrailingDerives") (EVar "t"))) (ELam ((PVar "derives")) (EApp (EVar "deferPure") (ETuple (EVar "vs") (EVar "derives"))))))))))
(DTypeSig false "newtypeDerives" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DeriveRef")))))
(DFunDef false "newtypeDerives" ((PCon "TIndent")) (EApp (EVar "inlineTrailingDerives") (EVar "TIndent")))
(DFunDef false "newtypeDerives" (PWild) (EVar "derivingClause"))
(DTypeSig false "inlineTrailingDerives" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DeriveRef")))))
(DFunDef false "inlineTrailingDerives" ((PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "derivingClause")) (ELam ((PVar "derives")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "derives")))))))))))
(DFunDef false "inlineTrailingDerives" (PWild) (EApp (EVar "deferPure") (EListLit)))
(DTypeSig false "optPipe" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "optPipe" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "optPipeFor") (EVar "t")))))
(DTypeSig false "optPipeFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "optPipeFor" ((PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit)))))
(DFunDef false "optPipeFor" (PWild) (EApp (EVar "deferPure") (ELit LUnit)))
(DTypeAlias false "CtorBinders" () (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))))
(DData Private "ParsedCtor" () ((variant "ParsedCtor" (ConNamed (field "pcVariant" (TyCon "Variant")) (field "pcBinders" (TyCon "CtorBinders")) (field "pcLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DTypeSig false "dataVariantsN" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ParsedCtor")))))
(DFunDef false "dataVariantsN" ((PVar "tyName")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "dataVariantsNFor") (EVar "tyName")) (EVar "t")))))
(DTypeSig false "dataVariantsNFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ParsedCtor"))))))
(DFunDef false "dataVariantsNFor" ((PVar "tyName") (PCon "TLBrace")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseNamedFields")) (ELam ((PVar "fields")) (EApp (EVar "deferPure") (EListLit (ERecordCreate "ParsedCtor" ((fa "pcVariant" (EApp (EApp (EVar "Variant") (EVar "tyName")) (EApp (EApp (EVar "ConNamed") (EVar "fields")) (EVar "True")))) (fa "pcBinders" (EListLit)) (fa "pcLoc" (EVar "None")))))))))
(DFunDef false "dataVariantsNFor" (PWild PWild) (EVar "dataVariants"))
(DTypeSig false "dataVariants" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ParsedCtor"))))
(DFunDef false "dataVariants" () (EApp (EApp (EVar "$core.deferThen") (EVar "parseVariant")) (ELam ((PVar "v")) (EApp (EApp (EVar "$core.deferThen") (EVar "variantsRest")) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "v") (EVar "rest"))))))))
(DTypeSig false "variantsRest" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ParsedCtor"))))
(DFunDef false "variantsRest" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "variantsRestFor") (EVar "t")))))))
(DTypeSig false "variantsRestFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ParsedCtor")))))
(DFunDef false "variantsRestFor" ((PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseVariant")) (ELam ((PVar "v")) (EApp (EApp (EVar "$core.deferThen") (EVar "variantsRest")) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "v") (EVar "rest"))))))))))
(DFunDef false "variantsRestFor" (PWild) (EApp (EVar "deferPure") (EListLit)))
(DTypeSig false "parseVariant" (TyApp (TyCon "Parser") (TyCon "ParsedCtor")))
(DFunDef false "parseVariant" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "locatedUpperNameP") (EVar "constructorWanted"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "name") (PVar "loc")) () (EApp (EApp (EVar "$core.deferThen") (EVar "ctorBindersP")) (ELam ((PVar "binders")) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePayload")) (ELam ((PVar "payload")) (EApp (EVar "deferPure") (ERecordCreate "ParsedCtor" ((fa "pcVariant" (EApp (EApp (EVar "Variant") (EVar "name")) (EVar "payload"))) (fa "pcBinders" (EVar "binders")) (fa "pcLoc" (EApp (EVar "Some") (EVar "loc")))))))))))))))
(DTypeSig false "ctorBindersP" (TyApp (TyCon "Parser") (TyCon "CtorBinders")))
(DFunDef false "ctorBindersP" () (EApp (EVar "many") (EVar "ctorBinderP")))
(DTypeSig false "ctorBinderP" (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "KindAnn"))))
(DFunDef false "ctorBinderP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EVar "ctorBinderFor") (EVar "t")) (EVar "t2")))))))
(DTypeSig false "ctorBinderFor" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "KindAnn"))))))
(DFunDef false "ctorBinderFor" ((PCon "TLParen") (PCon "TIdent" PWild)) (EApp (EApp (EVar "$core.deferThen") (EVar "peek3P")) (ELam ((PVar "t3")) (EApp (EVar "ctorBinderColon") (EVar "t3")))))
(DFunDef false "ctorBinderFor" (PWild PWild) (EApp (EVar "failP") (ELit (LString "expected a constructor binder"))))
(DTypeSig false "ctorBinderColon" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "KindAnn")))))
(DFunDef false "ctorBinderColon" ((PCon "TColon")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "lowerNameP")) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColon"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "kindP")) (ELam ((PVar "k")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EApp (EVar "ctorBinderKind") (EVar "n")) (EVar "k")))))))))))))
(DFunDef false "ctorBinderColon" (PWild) (EApp (EVar "failP") (ELit (LString "expected a constructor binder"))))
(DTypeSig false "ctorBinderKind" (TyFun (TyCon "String") (TyFun (TyCon "KindAnn") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "KindAnn"))))))
(DFunDef false "ctorBinderKind" ((PVar "n") (PAs "k" (PCon "KindAuthority" PWild PWild PWild PWild))) (EApp (EVar "deferPure") (ETuple (EVar "n") (EVar "k"))))
(DFunDef false "ctorBinderKind" ((PVar "n") (PVar "k")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "fatalAtP") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a constructor may bind only an `Authority` existential, not `(")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "kindAnnSource") (EVar "k")))) (ELit (LString ")`; declare `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` on the type's head instead")))) (EVar "pos")))))
(DTypeSig false "parsePayload" (TyApp (TyCon "Parser") (TyCon "ConPayload")))
(DFunDef false "parsePayload" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "payloadFor") (EVar "t")))))
(DTypeSig false "payloadFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "ConPayload"))))
(DFunDef false "payloadFor" ((PCon "TLBrace")) (EVar "parseNamedPayload"))
(DFunDef false "payloadFor" (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseTyAtom"))) (ELam ((PVar "tys")) (EApp (EVar "deferPure") (EApp (EVar "ConPos") (EVar "tys"))))))
(DTypeSig false "parseNamedPayload" (TyApp (TyCon "Parser") (TyCon "ConPayload")))
(DFunDef false "parseNamedPayload" () (EApp (EApp (EVar "$core.deferThen") (EVar "parseNamedFields")) (ELam ((PVar "fields")) (EApp (EVar "deferPure") (EApp (EApp (EVar "ConNamed") (EVar "fields")) (EVar "False"))))))
(DTypeSig false "parseNamedFields" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Field"))))
(DFunDef false "parseNamedFields" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBrace"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "parseField")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "fields")) (EApp (EApp (EVar "$core.deferThen") (EVar "optTrailingComma")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBrace"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "fields")))))))))))
(DTypeSig false "parseField" (TyApp (TyCon "Parser") (TyCon "Field")))
(DFunDef false "parseField" () (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColon"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "t")) (EApp (EVar "deferPure") (EApp (EApp (EVar "Field") (EVar "name")) (EVar "t"))))))))))
(DTypeSig false "derivingClause" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DeriveRef"))))
(DFunDef false "derivingClause" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "derivingFor") (EVar "t")))))))
(DTypeSig false "derivingFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DeriveRef")))))
(DFunDef false "derivingFor" ((PCon "TDeriving")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "derivedNameP")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "names")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "names")))))))))))
(DFunDef false "derivingFor" (PWild) (EApp (EVar "deferPure") (EListLit)))
(DTypeSig false "derivedNameP" (TyApp (TyCon "Parser") (TyCon "DeriveRef")))
(DFunDef false "derivedNameP" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperNameOr") (ELit (LString "expected an interface name, as in `deriving (Eq)`")))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (EApp (EApp (EVar "DeriveRef") (EVar "n")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))
(DTypeSig false "parseBody" (TyApp (TyCon "Parser") (TyCon "Expr")))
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
(DTypeSig false "parseWhereBindings" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc")))))
(DFunDef false "parseWhereBindings" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EVar "whereBindingsLoop"))))
(DTypeSig false "whereBindingsLoop" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc")))))
(DFunDef false "whereBindingsLoop" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "whereBindingsCons")) (EApp (EVar "deferPure") (EListLit)))) (EVar "pos")))))
(DTypeSig false "whereBindingsCons" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc")))))
(DFunDef false "whereBindingsCons" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseWhereBinding")) (ELam ((PVar "b")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "whereBindingsLoop")) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "b") (EVar "rest")))))))))) (EVar "pos")))))
(DTypeSig false "parseWhereBinding" (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc"))))
(DFunDef false "parseWhereBinding" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "pats")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "whereBindRest") (EVar "name")) (EVar "pats")) (EVar "t"))) (ELam ((PVar "b")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 3))) (EVar "p"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "withBindSite") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "p")) (EBinOp "+" (EVar "p") (ELit (LInt 1))))) (EVar "b"))))))))))))))))))
(DTypeSig false "withBindSite" (TyFun (TyCon "Loc") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc")))))
(DFunDef false "withBindSite" ((PVar "site") (PTuple (PVar "name") (PVar "pats") (PVar "body"))) (ETuple (EVar "name") (EVar "pats") (EVar "body") (EVar "site")))
(DTypeSig false "whereBindRest" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))
(DFunDef false "whereBindRest" ((PVar "name") (PList) (PCon "TColon")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EVar "localTypeEquals")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseRhsExpr")) (ELam ((PVar "body")) (EApp (EVar "deferPure") (ETuple (EVar "name") (EListLit) (EApp (EApp (EVar "EAnnot") (EVar "body")) (EVar "ty")))))))))))))
(DFunDef false "whereBindRest" ((PVar "name") (PVar "pats") (PCon "TEqual")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBody")) (ELam ((PVar "body")) (EApp (EVar "deferPure") (ETuple (EVar "name") (EVar "pats") (EVar "body"))))))))
(DFunDef false "whereBindRest" ((PVar "name") (PVar "pats") (PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArms")) (ELam ((PVar "arms")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "guardArmsWhereOpt") (EVar "arms"))) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EVar "deferPure") (ETuple (EVar "name") (EVar "pats") (EVar "body"))))))))))))
(DFunDef false "whereBindRest" ((PVar "name") (PVar "pats") (PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArm")) (ELam ((PVar "arm")) (EApp (EVar "deferPure") (ETuple (EVar "name") (EVar "pats") (EApp (EVar "EGuards") (EListLit (EVar "arm"))))))))
(DFunDef false "whereBindRest" (PWild PWild (PCon "TIf")) (EApp (EVar "failP") (EVar "clauseGuardIf")))
(DFunDef false "whereBindRest" (PWild PWild (PCon "TRec")) (EApp (EVar "fatalP") (EApp (EVar "reservedKeywordMsg") (ELit (LString "rec")))))
(DFunDef false "whereBindRest" (PWild PWild (PCon "TLet")) (EApp (EVar "fatalP") (EApp (EVar "reservedKeywordMsg") (ELit (LString "let")))))
(DFunDef false "whereBindRest" (PWild PWild (PVar "t")) (EApp (EApp (EVar "noPatternHere") (ELit (LString "expected a body for the `where` binding"))) (EVar "t")))
(DTypeSig false "coalesceClauses" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "coalesceClauses" ((PList)) (EListLit))
(DFunDef false "coalesceClauses" ((PCons (PTuple (PVar "name") (PVar "ps") (PVar "b") (PVar "site")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "coalesceGo") (EVar "name")) (EVar "site")) (EListLit (EApp (EApp (EVar "FunClause") (EVar "ps")) (EVar "b")))) (EVar "rest")))
(DTypeSig false "coalesceGo" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "LetBind")))))))
(DFunDef false "coalesceGo" ((PVar "name") (PVar "site") (PVar "acc") (PList)) (EListLit (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "name")) (EApp (EVar "reverseL") (EVar "acc"))) (EVar "site")) (EVar "noBinderId"))))
(DFunDef false "coalesceGo" ((PVar "name") (PVar "site") (PVar "acc") (PCons (PTuple (PVar "n") (PVar "ps") (PVar "b") (PVar "nsite")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "coalesceStep") (EVar "name")) (EVar "site")) (EVar "acc")) (EVar "n")) (EVar "ps")) (EVar "b")) (EVar "nsite")) (EVar "rest")))
(DTypeSig false "coalesceStep" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "LetBind")))))))))))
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
(DTypeSig false "skipNoise" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "skipNoise" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "skipNoiseFor") (EVar "t")))))
(DTypeSig false "skipNoiseFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "skipNoiseFor" ((PCon "TNewline")) (EVar "afterNoise"))
(DFunDef false "skipNoiseFor" ((PCon "TIndent")) (EVar "afterNoise"))
(DFunDef false "skipNoiseFor" ((PCon "TDedent")) (EVar "afterNoise"))
(DFunDef false "skipNoiseFor" (PWild) (EApp (EVar "deferPure") (ELit LUnit)))
(DTypeSig false "afterNoise" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "afterNoise" () (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EVar "skipNoise"))))
(DTypeSig false "inDeclColumn" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "inDeclColumn" ((PVar "first")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EIf (EBinOp "<=" (EApp (EApp (EVar "tokenColumn") (EVar "ctx")) (EVar "pos")) (EApp (EApp (EVar "tokenColumn") (EVar "ctx")) (EVar "first"))) (EApp (EApp (EVar "POk") (ELit LUnit)) (EVar "pos")) (EApp (EApp (EVar "PErr") (EApp (EVar "FailMsg") (EApp (EVar "unexpectedTokenMsg") (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos"))))) (EVar "pos"))))))
(DTypeSig false "tokenColumn" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "tokenColumn" ((PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "offs") (EApp (EVar "contextOffsets") (EVar "ctx"))) (DoExpr (EIf (EBinOp "<" (EVar "pos") (EApp (EVar "arrayLength") (EVar "offs"))) (EBlock (DoLet false false (PVar "off") (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "pos")) (EVar "offs")))) (DoLet false false (PVar "starts") (EApp (EVar "contextLineStarts") (EVar "ctx"))) (DoExpr (EBinOp "-" (EVar "off") (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "lineStartIndex") (EVar "starts")) (EVar "off"))) (EVar "starts"))))) (ELit (LInt 0))))))
(DTypeSig false "declThenNoise" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "declThenNoise" ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "inDeclColumn") (EVar "first"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseDecl")) (ELam ((PVar "d")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNoise")) (ELam (PWild) (EApp (EVar "deferPure") (EVar "d")))))))))
(DTypeSig false "parseProgram" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "parseProgram" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNoise")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "first")) (EApp (EVar "many") (EApp (EVar "declThenNoise") (EVar "first"))))))))
(DTypeSig false "declWithSpan" (TyApp (TyCon "Parser") (TyTuple (TyCon "Decl") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "declWithSpan" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseDecl")) (ELam ((PVar "d")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "e")) (EApp (EVar "deferPure") (ETuple (EVar "d") (EVar "s") (EVar "e"))))))))))
(DTypeSig false "spanDeclThenNoise" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyTuple (TyCon "Decl") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "spanDeclThenNoise" ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "inDeclColumn") (EVar "first"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "declWithSpan")) (ELam ((PVar "ds")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNoise")) (ELam (PWild) (EApp (EVar "deferPure") (EVar "ds")))))))))
(DTypeSig false "programWithSpans" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "programWithSpans" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNoise")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "first")) (EApp (EVar "many") (EApp (EVar "spanDeclThenNoise") (EVar "first"))))))))
(DTypeSig true "parseWithPositions" (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))
(DFunDef false "parseWithPositions" ((PVar "src")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "parse error"))) (EApp (EVar "parseWithPositionsOpt") (EVar "src"))))
(DTypeSig true "parseWithPositionsLocated" (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))
(DFunDef false "parseWithPositionsLocated" ((PVar "src")) (EApp (EVar "parseWithPositions") (EVar "src")))
(DTypeSig true "parseWithPositionsOpt" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))
(DFunDef false "parseWithPositionsOpt" ((PVar "src")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "parse.positions")))) (DoExpr (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "tokList") (PVar "offPairList")) () (EApp (EApp (EApp (EVar "parseWithPositionsOptPairs") (EVar "src")) (EVar "tokList")) (EVar "offPairList")))))))
(DTypeSig true "parseWithPositionsOptPairs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))
(DFunDef false "parseWithPositionsOptPairs" ((PVar "src") (PVar "tokList") (PVar "offPairList")) (EApp (EApp (EVar "map") (ELam ((PVar "parsed")) (ETuple (EApp (EVar "parsedDecls") (EVar "parsed")) (EApp (EVar "parsedPositions") (EVar "parsed"))))) (EApp (EApp (EApp (EVar "parseSourceSyntaxPairs") (EVar "src")) (EVar "tokList")) (EVar "offPairList"))))
(DTypeSig true "parseSourceSyntaxPairs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "ParsedSource"))))))
(DFunDef false "parseSourceSyntaxPairs" ((PVar "src") (PVar "tokList") (PVar "offPairList")) (EBlock (DoLet false false (PVar "ctx") (EApp (EApp (EApp (EApp (EVar "newParseContextWith") (EVar "LocatedSyntax")) (EVar "src")) (EApp (EVar "arrayFromList") (EVar "tokList"))) (EApp (EVar "arrayFromList") (EVar "offPairList")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "programWithSpans")) (ELit (LInt 0))) (arm (PCon "POk" (PVar "spans") (PVar "pos")) ((GBool (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos"))))) (EApp (EVar "Some") (EApp (EApp (EVar "publishSource") (EVar "ctx")) (EVar "spans")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "publishSource" (TyFun (TyCon "ParseContext") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Int") (TyCon "Int"))) (TyCon "ParsedSource"))))
(DFunDef false "publishSource" ((PVar "ctx") (PVar "spans")) (EBlock (DoLet false false (PTuple (PVar "commas") (PVar "units")) (EApp (EVar "contextCues") (EVar "ctx"))) (DoExpr (EApp (EApp (EApp (EVar "makeParsedSource") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "d") (PVar "_s") (PVar "_e"))) (EVar "d"))) (EVar "spans"))) (EApp (EApp (EApp (EApp (EVar "positionsFromSpans") (EApp (EVar "contextLineStarts") (EVar "ctx"))) (EApp (EVar "contextTokens") (EVar "ctx"))) (EApp (EVar "contextOffsets") (EVar "ctx"))) (EVar "spans"))) (EApp (EApp (EVar "makeParseMetadata") (EVar "commas")) (EVar "units"))))))
(DTypeSig true "parseSource" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseDiagnostic")) (TyCon "ParsedSource"))))
(DFunDef false "parseSource" ((PVar "src")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EApp (EApp (EApp (EVar "parseSourcePairs") (EVar "src")) (EVar "toks")) (EVar "pairs")))))
(DTypeSig true "parseSourcePairs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Result") (TyCon "ParseDiagnostic")) (TyCon "ParsedSource"))))))
(DFunDef false "parseSourcePairs" ((PVar "src") (PVar "tokList") (PVar "offPairs")) (EApp (EApp (EApp (EApp (EVar "parseSourcePairsWithIndex") (EVar "src")) (EVar "tokList")) (EVar "offPairs")) (ELam ((PLit LUnit)) (EApp (EVar "indexSource") (EVar "src")))))
(DTypeSig true "parseSourcePairsWithIndex" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyApp (TyApp (TyCon "Result") (TyCon "ParseDiagnostic")) (TyCon "ParsedSource")))))))
(DFunDef false "parseSourcePairsWithIndex" ((PVar "src") (PVar "tokList") (PVar "offPairs") (PVar "index")) (EBlock (DoLet false false (PVar "toks") (EApp (EVar "arrayFromList") (EVar "tokList"))) (DoLet false false (PVar "offs") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "offPairs")))) (DoLet false true (PVar "ends") (ELam ((PLit LUnit)) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "offPairs"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "prescanErrorWithEnds") (EVar "src")) (EVar "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "parseErrorDiagnostic") (EVar "e")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ctx") (EApp (EApp (EApp (EVar "newParseContext") (EVar "src")) (EVar "toks")) (EApp (EVar "arrayFromList") (EVar "offPairs")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "programWithSpans")) (ELit (LInt 0))) (arm (PCon "POk" (PVar "spans") (PVar "pos")) ((GBool (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))))) (EApp (EVar "Ok") (EApp (EApp (EVar "publishSource") (EVar "ctx")) (EVar "spans")))) (arm (PCon "POk" PWild (PVar "pos")) () (EApp (EVar "Err") (EApp (EVar "parseErrorDiagnostic") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "deepenLeftover") (EVar "ctx")) (EVar "src")) (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EApp (EVar "stringLength") (EVar "src"))) (EVar "pos"))))) (arm (PCon "PErr" (PVar "f") (PVar "pos")) () (EBlock (DoLet false false (PTuple (PVar "said") (PVar "at")) (EApp (EApp (EApp (EVar "reportedFailure") (EVar "ctx")) (EVar "f")) (EVar "pos"))) (DoExpr (EApp (EVar "Err") (EApp (EVar "parseErrorDiagnostic") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkLocated") (EVar "src")) (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EApp (EVar "failProblem") (EVar "said"))) (EVar "at"))))))) (arm (PCon "PFatal" (PVar "f") (PVar "pos")) () (EBlock (DoLet false false (PTuple (PVar "said") (PVar "at")) (EApp (EApp (EApp (EVar "reportedFatal") (EVar "ctx")) (EVar "f")) (EVar "pos"))) (DoExpr (EApp (EVar "Err") (EApp (EVar "parseErrorDiagnostic") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkLocated") (EVar "src")) (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EApp (EVar "failProblem") (EVar "said"))) (EVar "at")))))))))))))))
(DTypeSig true "parseDeclAt" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyCon "Decl")))))
(DFunDef false "parseDeclAt" ((PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "saved") (EApp (EVar "mark") (EVar "ctx"))) (DoExpr (EApp (EVar "forgetDiscarded") (EVar "ctx"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseDecl")) (EVar "pos")) (arm (PAs "r" (PCon "POk" PWild PWild)) () (EVar "r")) (arm (PVar "r") () (EBlock (DoExpr (EApp (EVar "rewind") (EVar "saved"))) (DoExpr (EVar "r"))))))))
(DTypeSig false "resultDecls" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "PR") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "resultDecls" (PWild (PCon "PErr" PWild PWild)) (EApp (EVar "panic") (ELit (LString "parse error"))))
(DFunDef false "resultDecls" (PWild (PCon "PFatal" PWild PWild)) (EApp (EVar "panic") (ELit (LString "parse error"))))
(DFunDef false "resultDecls" ((PVar "toks") (PCon "POk" (PVar "ds") (PVar "pos"))) (EIf (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))) (EVar "ds") (EIf (EVar "otherwise") (EApp (EVar "panic") (ELit (LString "parse error"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "parse" ((PVar "src")) (EBlock (DoLet false false (PVar "toks") (EApp (EVar "arrayFromList") (EApp (EVar "tokenize") (EVar "src")))) (DoExpr (EMatch (EApp (EApp (EVar "firstLexError") (EVar "toks")) (ELit (LInt 0))) (arm (PCon "Some" (PTuple PWild (PVar "kind"))) () (EApp (EVar "panic") (EApp (EVar "renderParseProblem") (EVar "kind")))) (arm (PCon "None") () (EApp (EApp (EVar "resultDecls") (EVar "toks")) (EApp (EApp (EApp (EVar "runP") (EVar "parseProgram")) (EVar "toks")) (ELit (LInt 0)))))))))
(DTypeSig true "parseLocated" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "parseLocated" ((PVar "src")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "tokList") (PVar "offPairs")) () (EBlock (DoLet false false (PVar "toks") (EApp (EVar "arrayFromList") (EVar "tokList"))) (DoLet false false (PVar "ctx") (EApp (EApp (EApp (EApp (EVar "newParseContextWith") (EVar "LocatedSyntax")) (EVar "src")) (EVar "toks")) (EApp (EVar "arrayFromList") (EVar "offPairs")))) (DoExpr (EApp (EApp (EVar "resultDecls") (EVar "toks")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseProgram")) (ELit (LInt 0)))))))))
(DTypeSig false "resultDeclsResult" (TyFun (TyCon "ParseContext") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Array") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "PR") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))))))
(DFunDef false "resultDeclsResult" ((PVar "ctx") (PVar "src") (PVar "index") (PVar "toks") (PVar "offs") (PVar "ends") PWild (PCon "PErr" (PVar "f") (PVar "pos"))) (EBlock (DoLet false false (PTuple (PVar "said") (PVar "at")) (EApp (EApp (EApp (EVar "reportedFailure") (EVar "ctx")) (EVar "f")) (EVar "pos"))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkLocated") (EVar "src")) (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EApp (EVar "failProblem") (EVar "said"))) (EVar "at"))))))
(DFunDef false "resultDeclsResult" ((PVar "ctx") (PVar "src") (PVar "index") (PVar "toks") (PVar "offs") (PVar "ends") PWild (PCon "PFatal" (PVar "f") (PVar "pos"))) (EBlock (DoLet false false (PTuple (PVar "said") (PVar "at")) (EApp (EApp (EApp (EVar "reportedFatal") (EVar "ctx")) (EVar "f")) (EVar "pos"))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkLocated") (EVar "src")) (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EApp (EVar "failProblem") (EVar "said"))) (EVar "at"))))))
(DFunDef false "resultDeclsResult" ((PVar "ctx") (PVar "src") (PVar "index") (PVar "toks") (PVar "offs") (PVar "ends") (PVar "srcLen") (PCon "POk" (PVar "ds") (PVar "pos"))) (EIf (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))) (EApp (EVar "Ok") (EVar "ds")) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "deepenLeftover") (EVar "ctx")) (EVar "src")) (EVar "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "pos"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "deepenLeftover" (TyFun (TyCon "ParseContext") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "ParseError"))))))))))
(DFunDef false "deepenLeftover" ((PVar "ctx") (PVar "src") (PVar "index") (PVar "toks") (PVar "offs") (PVar "ends") (PVar "srcLen") (PVar "pos")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "discardedBeyond") (EVar "ctx")) (EVar "pos"))) (DoLet false false (PVar "saved") (EApp (EVar "mark") (EVar "ctx"))) (DoExpr (EApp (EVar "forgetDiscarded") (EVar "ctx"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseDecl")) (EVar "pos"))) (DoExpr (EApp (EVar "rewind") (EVar "saved"))) (DoLet false true (PVar "located") (ELam ((PTuple (PVar "f") (PVar "at"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkLocated") (EVar "src")) (EVar "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (EApp (EVar "failProblem") (EVar "f"))) (EVar "at")))) (DoLet false true (PVar "leftover") (ELam (PWild) (EMatch (EVar "before") (arm (PCon "Some" (PVar "found")) () (EApp (EVar "located") (EVar "found"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkLocated") (EVar "src")) (EVar "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (EApp (EVar "GenericParse") (EApp (EApp (EApp (EApp (EApp (EVar "unexpectedLeftoverMsg") (EVar "src")) (EVar "toks")) (EVar "offs")) (EVar "srcLen")) (EVar "pos")))) (EVar "pos")))))) (DoExpr (EMatch (EVar "result") (arm (PCon "PFatal" (PVar "f") (PVar "pos2")) () (EApp (EVar "located") (EApp (EApp (EApp (EVar "reportedFatal") (EVar "ctx")) (EVar "f")) (EVar "pos2")))) (arm (PCon "PErr" (PVar "f") (PVar "pos2")) () (EBlock (DoLet false false (PVar "deepest") (EApp (EApp (EApp (EVar "reportedFailure") (EVar "ctx")) (EVar "f")) (EVar "pos2"))) (DoLet false false (PVar "further") (EMatch (EVar "before") (arm (PCon "Some" (PVar "found")) () (EBinOp ">" (EApp (EVar "snd") (EVar "found")) (EApp (EVar "snd") (EVar "deepest")))) (arm (PCon "None") () (EVar "False")))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "snd") (EVar "deepest")) (EVar "pos")) (EApp (EVar "not") (EVar "further"))) (EApp (EVar "located") (EVar "deepest")) (EApp (EVar "leftover") (ELit LUnit)))))) (arm (PCon "POk" PWild PWild) () (EApp (EVar "leftover") (ELit LUnit)))))))
(DTypeSig false "mkLocated" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "ParseDiagnosticKind") (TyFun (TyCon "Int") (TyCon "ParseError")))))))))
(DFunDef false "mkLocated" ((PVar "src") (PVar "index") (PVar "toks") (PVar "offs") (PVar "ends") (PVar "kind") (PVar "pos")) (EBlock (DoLet false false (PVar "srcLen") (EApp (EVar "stringLength") (EVar "src"))) (DoExpr (EMatch (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "rawStringEndedEarly") (EVar "src")) (EVar "index")) (EVar "toks")) (EVar "offs")) (ELam ((PLit LUnit)) (EVar "ends"))) (EApp (EApp (EApp (EApp (EVar "rawLiteralAfterDot") (EVar "src")) (EVar "toks")) (EVar "offs")) (EVar "pos"))) (arm (PTuple (PCon "Some" (PVar "early")) PWild) () (EApp (EVar "ParseError") (EVar "early"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "lit"))) () (EApp (EVar "ParseError") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (EVar "srcLen")) (EVar "RawStringAfterDot")) (EVar "lit")))) (arm (PTuple (PCon "None") (PCon "None")) () (EBlock (DoLet false false (PTuple (PVar "at") (PVar "said")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "pos") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "leadingColonKind") (EVar "src")) (EVar "toks")) (EVar "offs")) (EVar "srcLen")) (EVar "kind")) (EVar "pos")))) (EApp (EApp (EApp (EApp (EVar "foreignSyntax") (EVar "toks")) (EVar "offs")) (EVar "pos")) (EVar "kind")))) (DoExpr (EApp (EVar "ParseError") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (EVar "srcLen")) (EVar "said")) (EVar "at"))))))))))
(DTypeSig false "leadingColonKind" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "ParseDiagnosticKind") (TyFun (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))))
(DFunDef false "leadingColonKind" ((PVar "src") (PVar "toks") (PVar "offs") (PVar "srcLen") (PCon "GenericParse" (PVar "base")) (PVar "pos")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (EVar "TColon")) (EApp (EVar "isSome") (EApp (EApp (EVar "leadingIndentAt") (EVar "src")) (EApp (EApp (EApp (EApp (EVar "locateOffset") (EVar "toks")) (EVar "offs")) (EVar "srcLen")) (EVar "pos"))))) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString "f"))) (EApp (EApp (EVar "nameBefore") (EVar "toks")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))))) (DoExpr (EApp (EVar "GenericParse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "; a line cannot start with `:`, so put it at the end of the previous line, as in `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " :` then the indented type")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "leadingColonKind" (PWild PWild PWild PWild (PVar "kind") PWild) (EVar "kind"))
(DTypeSig false "nameBefore" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nameBefore" ((PVar "toks") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TIdent" (PVar "n")) () (EApp (EVar "Some") (EVar "n"))) (arm (PCon "TNewline") () (EApp (EApp (EVar "nameBefore") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (arm (PCon "TIndent") () (EApp (EApp (EVar "nameBefore") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (arm (PCon "TDedent") () (EApp (EApp (EVar "nameBefore") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "leadingIndentAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "leadingIndentAt" ((PVar "src") (PVar "offset")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "src"))) (DoLet false false (PVar "lineStart") (EApp (EApp (EVar "leadingIndentLineStart") (EVar "chars")) (EBinOp "-" (EVar "offset") (ELit (LInt 1))))) (DoExpr (EIf (EApp (EApp (EApp (EVar "leadingIndentAllBlank") (EVar "chars")) (EVar "lineStart")) (EVar "offset")) (EApp (EVar "Some") (EBinOp "-" (EVar "offset") (EVar "lineStart"))) (EVar "None")))))
(DTypeSig false "leadingIndentLineStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "leadingIndentLineStart" ((PVar "chars") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (ELit (LInt 0)) (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")) (ELit (LChar "\n"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")) (ELit (LChar "\r")))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EApp (EVar "leadingIndentLineStart") (EVar "chars")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "leadingIndentAllBlank" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "leadingIndentAllBlank" ((PVar "chars") (PVar "i0") (PVar "limit")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "limit")) (EVar "True") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")) (arm (PLit (LChar " ")) () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm (PLit (LChar "\t")) () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm PWild () (EVar "False"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "unexpectedLeftoverMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))))
(DFunDef false "unexpectedLeftoverMsg" ((PVar "src") (PVar "toks") (PVar "offs") (PVar "srcLen") (PVar "pos")) (EBlock (DoLet false false (PVar "base") (EApp (EVar "unexpectedTokenMsg") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")))) (DoLet false false (PVar "offset") (EApp (EApp (EApp (EApp (EVar "locateOffset") (EVar "toks")) (EVar "offs")) (EVar "srcLen")) (EVar "pos"))) (DoExpr (EMatch (EApp (EApp (EVar "leadingIndentAt") (EVar "src")) (EVar "offset")) (arm (PCon "Some" (PVar "col")) ((GBool (EBinOp ">" (EVar "col") (ELit (LInt 0))))) (EApp (EApp (EApp (EVar "leadingIndentMsg") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))) (EVar "base")) (EVar "col"))) (arm PWild () (EVar "base"))))))
(DTypeSig false "leadingIndentMsg" (TyFun (TyCon "Token") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "leadingIndentMsg" ((PCon "TArrow") (PVar "base") (PVar "_col")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "; a line cannot start with `->`, so put it at the end of the previous line, as in `f : Int ->` then an indented `Int`"))))
(DFunDef false "leadingIndentMsg" (PWild (PVar "base") (PVar "col")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "; this line is indented to column "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString ", which matches no enclosing block"))))
(DTypeSig false "firstLexError" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "firstLexError" ((PVar "toks") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TLexError" (PVar "msg")) () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "msg")))) (arm PWild () (EApp (EApp (EVar "firstLexError") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "parseResult" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "parseResult" ((PVar "src")) (EApp (EApp (EApp (EVar "parseLexed") (EVar "UnlocatedChecked")) (EVar "src")) (EApp (EVar "lexSource") (EVar "src"))))
(DTypeSig true "parseResultPairs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "parseResultPairs" ((PVar "src") (PVar "tokList") (PVar "offPairs")) (EApp (EApp (EApp (EApp (EVar "parseResultWith") (EVar "UnlocatedChecked")) (EVar "src")) (EVar "tokList")) (EVar "offPairs")))
(DTypeSig true "parseLocatedResult" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "parseLocatedResult" ((PVar "src")) (EApp (EApp (EApp (EVar "parseLexed") (EVar "LocatedChecked")) (EVar "src")) (EApp (EVar "lexSource") (EVar "src"))))
(DTypeSig true "prescanError" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "ParseError"))))))))
(DFunDef false "prescanError" ((PVar "src") (PVar "index") (PVar "toks") (PVar "offs") (PVar "ends")) (EApp (EApp (EApp (EApp (EApp (EVar "prescanErrorWithEnds") (EVar "src")) (EVar "index")) (EVar "toks")) (EVar "offs")) (ELam ((PLit LUnit)) (EVar "ends"))))
(DTypeSig false "prescanErrorWithEnds" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Array") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "ParseError"))))))))
(DFunDef false "prescanErrorWithEnds" ((PVar "src") (PVar "index") (PVar "toks") (PVar "offs") (PVar "ends")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "parse.prescan")))) (DoExpr (EApp (EApp (EVar "map") (EVar "ParseError")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prescanDiagnostic") (EVar "src")) (EVar "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (EApp (EVar "stringLength") (EVar "src")))))))
(DTypeSig true "prescanErrorPairs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "ParseError"))))))
(DFunDef false "prescanErrorPairs" ((PVar "src") (PVar "tokList") (PVar "offPairs")) (EApp (EApp (EApp (EApp (EVar "prescanErrorPairsWithIndex") (EVar "src")) (EVar "tokList")) (EVar "offPairs")) (ELam ((PLit LUnit)) (EApp (EVar "indexSource") (EVar "src")))))
(DTypeSig true "prescanErrorPairsWithIndex" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyApp (TyCon "Option") (TyCon "ParseError")))))))
(DFunDef false "prescanErrorPairsWithIndex" ((PVar "src") (PVar "tokList") (PVar "offPairs") (PVar "index")) (EApp (EApp (EApp (EApp (EApp (EVar "prescanErrorWithEnds") (EVar "src")) (EVar "index")) (EApp (EVar "arrayFromList") (EVar "tokList"))) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "offPairs")))) (ELam ((PLit LUnit)) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "offPairs"))))))
(DTypeSig false "parseResultWith" (TyFun (TyCon "ParseMode") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "parseResultWith" ((PVar "mode") (PVar "src") (PVar "tokList") (PVar "offList")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseResultOver") (EVar "mode")) (EVar "src")) (EApp (EVar "lineStartsOf") (EVar "src"))) (EApp (EVar "arrayFromList") (EVar "tokList"))) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "offList")))) (EApp (EVar "arrayFromList") (EVar "offList"))))
(DTypeSig false "parseLexed" (TyFun (TyCon "ParseMode") (TyFun (TyCon "String") (TyFun (TyCon "LexedSource") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "parseLexed" ((PVar "mode") (PVar "src") (PVar "lexed")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseResultOver") (EVar "mode")) (EVar "src")) (EApp (EVar "lineStartsOfChars") (EFieldAccess (EVar "lexed") "lexChars"))) (EFieldAccess (EVar "lexed") "lexTokens")) (EFieldAccess (EVar "lexed") "lexStarts")) (EFieldAccess (EVar "lexed") "lexSpans")))
(DTypeSig false "parseResultOver" (TyFun (TyCon "ParseMode") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))))
(DFunDef false "parseResultOver" ((PVar "mode") (PVar "src") (PVar "lineStarts") (PVar "toks") (PVar "offs") (PVar "spans")) (EBlock (DoLet false true (PVar "ends") (ELam ((PLit LUnit)) (EApp (EApp (EVar "arrayMakeWith") (EApp (EVar "arrayLength") (EVar "spans"))) (ELam ((PVar "i")) (EApp (EVar "snd") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "spans"))))))) (DoLet false true (PVar "index") (ELam ((PLit LUnit)) (EApp (EVar "indexSource") (EVar "src")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "prescanErrorWithEnds") (EVar "src")) (EVar "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ctx") (EApp (EApp (EApp (EApp (EApp (EVar "newParseContextLines") (EVar "mode")) (EVar "src")) (EVar "lineStarts")) (EVar "toks")) (EVar "spans"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "resultDeclsResult") (EVar "ctx")) (EVar "src")) (EVar "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (EApp (EVar "stringLength") (EVar "src"))) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseProgram")) (ELit (LInt 0)))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_locate") ((mem "locateOffset" false) (mem "locateTokenDiagnostic" false))))
(DUse false (UseGroup ("frontend" "parse_hints") ((mem "prescanDiagnostic" false) (mem "matchContinuationHint" false) (mem "rawLiteralAfterDot" false) (mem "rawStringEndedEarly" false) (mem "letMutRemovedMsg" false) (mem "isLineEndTok" false) (mem "isBracketOpenTok" false) (mem "isBracketCloseTok" false))))
(DUse false (UseGroup ("frontend" "parse_foreign") ((mem "foreignSyntax" false) (mem "recordNeedsCtorMsg" false))))
(DUse false (UseGroup ("frontend" "parse_engine") ((mem "PR" true) (mem "PFail" true) (mem "ParserE" true) (mem "Parser" false) (mem "ParseContext" false) (mem "ParseMark" false) (mem "ParseMode" true) (mem "newParseContext" false) (mem "newParseContextWith" false) (mem "newParseContextLines" false) (mem "runPWith" false) (mem "runP" false) (mem "contextTokens" false) (mem "contextOffsets" false) (mem "contextLineStarts" false) (mem "contextHasTab" false) (mem "contextP" false) (mem "getPos" false) (mem "peekTok" false) (mem "peekP" false) (mem "peek2P" false) (mem "peek3P" false) (mem "peek4P" false) (mem "advance" false) (mem "emit" false) (mem "expectTok" false) (mem "failP" false) (mem "fatalP" false) (mem "fatalProblemAtP" false) (mem "fatalAtP" false) (mem "failProblem" false) (mem "orElse" false "parseOrElse") (mem "orElseFrom" false) (mem "orElseFromMissed" false) (mem "many" false) (mem "sepBy1" false) (mem "sepThen" false) (mem "mark" false) (mem "rewind" false) (mem "locOfSpan" false) (mem "spanLoc" false) (mem "depthOf" false) (mem "withDepth" false) (mem "recordTrailingComma" false) (mem "recordUnitStart" false) (mem "forgetLatestUnitStart" false) (mem "contextCues" false) (mem "unexpectedTokenMsg" false) (mem "forgetDiscarded" false) (mem "discardedBeyond" false) (mem "reportedFailure" false) (mem "reportedFatal" false) (mem "noteDiscarded" false) (mem "renderFail" false))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "ParsedSource" false) (mem "makeParsedSource" false) (mem "makeParseMetadata" false) (mem "parsedDecls" false) (mem "parsedPositions" false))))
(DUse true (UseGroup ("frontend" "parse_result") ((mem "ParseError" true) (mem "parseErrorDiagnostic" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "ParseDiagnosticKind" true) (mem "renderParseProblem" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "lineStartsOf" false) (mem "lineStartsOfChars" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "guardMiss" false) (mem "holdsPlace" false) (mem "writtenLoc" false) (mem "placedPat" false) (mem "OpPlace" true) (mem "TyConOrigin" true) (mem "noBinderId" false) (mem "unminted" false) (mem "negateLiteral" false) (mem "DeriveRef" true) (mem "Lit" true) (mem "Ty" true) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "effAtomAt" false) (mem "effectDeclUnstamped" false) (mem "KindAnn" true) (mem "Constraint" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "Loc" true) (mem "noDeclLoc" false) (mem "UseMember" true) (mem "UsePath" true) (mem "useMemberOrigin" false) (mem "useMemberAlias" false) (mem "qualifiedLocal" false) (mem "tyConUnresolved" false) (mem "tyConBuiltin" false) (mem "dDataUnresolved" false) (mem "externDataUnresolved" false) (mem "kindAnnSource" false) (mem "kindAuthorityUnstamped" false) (mem "dTypeAliasUnresolved" false) (mem "dNewtypeUnresolved" false) (mem "dInterfaceUnresolved" false) (mem "setDataCtorLocs" false) (mem "setDeclNameLoc" false) (mem "dImplUnresolved" false) (mem "constraintUnresolved" false) (mem "superUnresolved" false) (mem "requireUnresolved" false) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "ExternBind" true) (mem "Attr" true) (mem "Route" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "LexedSource" true) (mem "lexSource" false) (mem "tokenize" false) (mem "tokenizeWithOffsetPairs" false) (mem "isThenTok" false))))
(DUse true (UseGroup ("frontend" "parse_positions") ((mem "DeclPos" true) (mem "Positions" true) (mem "positionsDecls" false) (mem "positionsVariantLines" false) (mem "positionsLastContentLine" false) (mem "positionsChainLines" false) (mem "declPosLine" false) (mem "declPosEndLine" false) (mem "declPosNameLoc" false) (mem "declPosChildLocs" false))))
(DUse false (UseGroup ("frontend" "parse_positions") ((mem "positionsFromSpans" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "lineStartIndex" false))))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "isDeferTok" false) (mem "isEofTok" false) (mem "isEqualTok" false) (mem "isCloseDelim" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "joinWith" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("support" "char") ((mem "isUpper" false))))
(DTypeSig false "located" (TyFun (TyApp (TyCon "Parser") (TyCon "Expr")) (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "located" ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "p")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "spanLoc") (EVar "s")) (EVar "q"))) (ELam ((PVar "loc")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "ELoc") (EVar "loc")) (EVar "e"))))))))))))
(DTypeSig false "identNameP" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "identNameP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "identNameFor") (EVar "t")))))
(DTypeSig false "identNameFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "identNameFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "identNameFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected an identifier"))))
(DTypeSig false "optTrailingComma" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "optTrailingComma" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "optTrailingCommaFor") (EVar "t")))))
(DTypeSig false "optTrailingCommaFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "optTrailingCommaFor" ((PCon "TComma")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "recordTrailingComma") (EVar "p")))))))
(DFunDef false "optTrailingCommaFor" (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DTypeSig false "optTrailingCommaTuple" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "optTrailingCommaTuple" ((PList PWild)) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DFunDef false "optTrailingCommaTuple" (PWild) (EVar "optTrailingComma"))
(DTypeSig false "skipNewlines" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "skipNewlines" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "skipNlFor") (EVar "t")))))
(DTypeSig false "skipNlFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "skipNlFor" ((PCon "TNewline")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EVar "skipNewlines"))))
(DFunDef false "skipNlFor" (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DTypeSig false "parseExpr" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseExpr" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseAssign")) (ELam ((PVar "e")) (EApp (EVar "annotOpt") (EVar "e"))))) (EVar "pos")))))
(DTypeSig false "parseAssign" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseAssign" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseLam")) (ELam ((PVar "e")) (EApp (EVar "assignOpt") (EVar "e"))))) (EVar "pos")))))
(DTypeSig false "assignTail" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "assignTail" ((PVar "lhs")) (EApp (EVar "located") (EApp (EVar "assignTailRaw") (EVar "lhs"))))
(DTypeSig false "assignTailRaw" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "assignTailRaw" ((PVar "lhs")) (EApp (EApp (EVar "$core.deferThen") (EVar "operatorPlace")) (ELam ((PVar "op")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColonEq"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseRhsExpr")) (ELam ((PVar "rhs")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "EBinOp") (ELit (LString ":="))) (EVar "lhs")) (EVar "rhs")) (EVar "op"))))))))))
(DTypeSig false "operatorPlace" (TyApp (TyCon "Parser") (TyCon "OpPlace")))
(DFunDef false "operatorPlace" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EApp (EApp (EVar "placeOfToken") (EVar "ctx")) (EVar "pos"))) (EVar "pos")))))
(DTypeSig false "placeOfToken" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyCon "OpPlace"))))
(DFunDef false "placeOfToken" ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "OpPlace") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (EVar "unminted")))
(DTypeSig false "annotOpt" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "annotOpt" ((PVar "e")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos")) (arm (PCon "TColon") () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EApp (EVar "annotTail") (EVar "e"))) (EApp (EMethodRef "deferPure") (EVar "e")))) (EVar "pos"))) (arm PWild () (EApp (EApp (EVar "POk") (EVar "e")) (EVar "pos")))))))
(DTypeSig false "assignOpt" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "assignOpt" ((PVar "e")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos")) (arm (PCon "TColonEq") () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "assignTail") (EVar "e"))) (EVar "pos"))) (arm PWild () (EApp (EApp (EVar "POk") (EVar "e")) (EVar "pos")))))))
(DTypeSig false "annotTail" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "annotTail" ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColon"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "annotTy")) (ELam ((PVar "t")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "EAnnot") (EVar "e")) (EVar "t"))))))))
(DTypeSig false "annotTy" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "annotTy" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseTyFun")) (EVar "pos")) (arm (PCon "POk" (PVar "lhs") (PVar "q")) () (EApp (EApp (EApp (EApp (EApp (EVar "annotConstraint") (EVar "ctx")) (EVar "pos")) (EVar "lhs")) (EVar "q")) (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "q")))) (arm (PVar "r") () (EVar "r"))))))
(DTypeSig false "annotConstraint" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyFun (TyCon "Ty") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "PR") (TyCon "Ty"))))))))
(DFunDef false "annotConstraint" ((PVar "ctx") (PVar "start") (PVar "lhs") (PVar "q") (PCon "TFatArrow")) (EBlock (DoLet false false (PVar "saved") (EApp (EVar "mark") (EVar "ctx"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "constraintTail") (EVar "start")) (EVar "lhs"))) (EVar "q")) (arm (PCon "PErr" (PVar "f") (PVar "at")) () (EBlock (DoExpr (EApp (EVar "rewind") (EVar "saved"))) (DoExpr (EApp (EApp (EApp (EVar "noteDiscarded") (EVar "ctx")) (EApp (EVar "annotatedParamFail") (EVar "f"))) (EVar "at"))) (DoExpr (EApp (EApp (EVar "POk") (EVar "lhs")) (EVar "q"))))) (arm (PCon "PFatal" (PCon "FailExpect" (PVar "x") (PVar "t")) (PVar "at")) () (EBlock (DoExpr (EApp (EVar "rewind") (EVar "saved"))) (DoLet false false (PTuple (PVar "said") (PVar "far")) (EApp (EApp (EApp (EVar "reportedFailure") (EVar "ctx")) (EApp (EApp (EVar "FailExpect") (EVar "x")) (EVar "t"))) (EVar "at"))) (DoExpr (EApp (EApp (EVar "PFatal") (EApp (EVar "annotatedParamFail") (EVar "said"))) (EVar "far"))))) (arm (PCon "PFatal" (PCon "FailMsg" (PVar "msg")) PWild) ((GBool (EBinOp "==" (EVar "msg") (EVar "notContextMsg")))) (EBlock (DoExpr (EApp (EVar "rewind") (EVar "saved"))) (DoExpr (EApp (EApp (EVar "PFatal") (EApp (EVar "FailMsg") (EApp (EVar "annotatedParamMsg") (EApp (EVar "unexpectedTokenMsg") (EVar "TFatArrow"))))) (EVar "q"))))) (arm (PCon "PFatal" (PVar "f") (PVar "at")) () (EBlock (DoExpr (EApp (EVar "rewind") (EVar "saved"))) (DoExpr (EApp (EApp (EVar "PFatal") (EVar "f")) (EVar "at"))))) (arm (PCon "POk" (PVar "t") (PVar "end")) () (EApp (EApp (EApp (EVar "annotConstraintEnd") (EVar "t")) (EVar "end")) (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "end"))))))))
(DFunDef false "annotConstraint" (PWild PWild (PVar "lhs") (PVar "q") PWild) (EApp (EApp (EVar "POk") (EVar "lhs")) (EVar "q")))
(DTypeSig false "annotConstraintEnd" (TyFun (TyCon "Ty") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "PR") (TyCon "Ty"))))))
(DFunDef false "annotConstraintEnd" ((PVar "t") (PVar "end") (PVar "next")) (EIf (EApp (EVar "followsNoAnnotation") (EVar "next")) (EApp (EApp (EVar "PFatal") (EApp (EVar "FailMsg") (EApp (EVar "annotatedParamMsg") (EApp (EVar "unexpectedTokenMsg") (EVar "next"))))) (EVar "end")) (EIf (EVar "otherwise") (EApp (EApp (EVar "POk") (EVar "t")) (EVar "end")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "followsNoAnnotation" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "followsNoAnnotation" ((POr (PCon "TPlus") (PCon "TMinus") (PCon "TSlash") (PCon "TMod") (PCon "TEqEq") (PCon "TNeq") (PCon "TLeq") (PCon "TGeq") (PCon "TAnd") (PCon "TOr") (PCon "TPlusPlus") (PCon "TPipeRight") (PCon "TDot"))) (EVar "True"))
(DFunDef false "followsNoAnnotation" ((POr (PCon "TInt" PWild PWild) (PCon "TFloat" PWild) (PCon "TString" PWild) (PCon "TChar" PWild) (PCon "TLParen"))) (EVar "True"))
(DFunDef false "followsNoAnnotation" (PWild) (EVar "False"))
(DTypeSig false "annotatedParamFail" (TyFun (TyCon "PFail") (TyCon "PFail")))
(DFunDef false "annotatedParamFail" ((PVar "f")) (EApp (EVar "FailMsg") (EApp (EVar "annotatedParamMsg") (EApp (EVar "renderFail") (EVar "f")))))
(DTypeSig false "annotatedParamMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "annotatedParamMsg" ((PVar "said")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString ". The `=>` after an annotation's type begins a constrained type, so what follows it is read as a type. To annotate a lambda's parameter, put the parameter in parentheses: `(x : T) => body`"))))
(DTypeSig false "parseLam" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseLam" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "exprThenPat") (EVar "parsePipe")) (EVar "isFatArrowTok")) (EVar "exprToParams")) (EVar "lamParamPats")) (ELam ((PVar "ps")) (EApp (EVar "located") (EApp (EVar "lamBody") (EVar "ps"))))) (EVar "POk")) (EVar "ctx")) (EVar "pos")))))
(DTypeSig false "lamParamPats" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "lamParamPats" () (EApp (EApp (EVar "$core.deferThen") (EVar "parsePat")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "first") (EVar "rest"))))))))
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
(DTypeSig false "exprToParams" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))
(DFunDef false "exprToParams" ((PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EVar "appToParams") (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))))
(DFunDef false "exprToParams" ((PVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EListLit (EVar "p")))) (EApp (EVar "exprToPat") (EVar "e"))))
(DTypeSig false "appToParams" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))
(DFunDef false "appToParams" ((PVar "app")) (EApp (EApp (EVar "paramsForHead") (EApp (EVar "spineHead") (EVar "app"))) (EVar "app")))
(DTypeSig false "paramsForHead" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "paramsForHead" ((PCon "EVar" (PVar "c")) (PVar "app")) (EApp (EApp (EVar "paramsForCtor") (EVar "c")) (EVar "app")))
(DFunDef false "paramsForHead" (PWild (PVar "app")) (EApp (EApp (EMethodRef "traverse") (EVar "exprToPat")) (EApp (EVar "spineList") (EVar "app"))))
(DTypeSig false "paramsForCtor" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "paramsForCtor" ((PVar "c") (PVar "app")) (EIf (EApp (EVar "isCtorName") (EVar "c")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EListLit (EVar "p")))) (EApp (EVar "exprToPat") (EVar "app"))) (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "traverse") (EVar "exprToPat")) (EApp (EVar "spineList") (EVar "app"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "spineHead" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "spineHead" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "spineHead") (EVar "f")))
(DFunDef false "spineHead" ((PVar "e")) (EApp (EVar "stripLoc1") (EVar "e")))
(DTypeSig false "spineList" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "spineList" ((PVar "e")) (EApp (EApp (EVar "spineOnto") (EVar "e")) (EListLit)))
(DTypeSig false "spineOnto" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "spineOnto" ((PCon "EApp" (PVar "f") (PVar "x")) (PVar "acc")) (EApp (EApp (EVar "spineOnto") (EVar "f")) (EBinOp "::" (EVar "x") (EVar "acc"))))
(DFunDef false "spineOnto" ((PVar "e") (PVar "acc")) (EBinOp "::" (EVar "e") (EVar "acc")))
(DTypeSig false "exprToPat" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Pat"))))
(DFunDef false "exprToPat" ((PCon "ELoc" (PVar "loc") (PCon "EVar" (PVar "x")))) (EApp (EVar "Some") (EApp (EApp (EVar "ctorOrVar") (EVar "loc")) (EVar "x"))))
(DFunDef false "exprToPat" ((PCon "ELoc" (PVar "loc") (PCon "EAsPat" (PVar "x") (PVar "sub")))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EApp (EApp (EVar "nameAtStart") (EVar "x")) (EVar "loc"))) (EVar "noBinderId"))) (EApp (EVar "exprToPat") (EMethodRef "sub"))))
(DFunDef false "exprToPat" ((PCon "ELoc" (PVar "loc") (PVar "e"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "placedPat") (EApp (EApp (EVar "headSpan") (EVar "p")) (EVar "loc"))) (EVar "p")))) (EApp (EVar "exprToPat") (EVar "e"))))
(DFunDef false "exprToPat" ((PCon "EVar" (PVar "x"))) (EApp (EVar "Some") (EApp (EApp (EVar "ctorOrVar") (EVar "unplaced")) (EVar "x"))))
(DFunDef false "exprToPat" ((PCon "ELit" (PVar "l"))) (EApp (EVar "Some") (EApp (EVar "PLit") (EVar "l"))))
(DFunDef false "exprToPat" ((PCon "ENumLit" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EApp (EVar "PLit") (EApp (EVar "LInt") (EVar "n")))))
(DFunDef false "exprToPat" ((PCon "EWideLit" (PVar "hi") (PVar "lo") PWild PWild)) (EApp (EVar "Some") (EApp (EVar "PLit") (EApp (EApp (EVar "LU64") (EVar "hi")) (EVar "lo")))))
(DFunDef false "exprToPat" ((PCon "ETuple" (PVar "es"))) (EApp (EApp (EMethodRef "map") (EVar "PTuple")) (EApp (EApp (EMethodRef "traverse") (EVar "exprToPat")) (EVar "es"))))
(DFunDef false "exprToPat" ((PCon "EListLit" (PVar "es"))) (EApp (EApp (EMethodRef "map") (EVar "PList")) (EApp (EApp (EMethodRef "traverse") (EVar "exprToPat")) (EVar "es"))))
(DFunDef false "exprToPat" ((PCon "EBinOp" (PLit (LString "::")) (PVar "a") (PVar "b") PWild)) (EApp (EApp (EApp (EDictApp "map2") (EVar "PCons")) (EApp (EVar "exprToPat") (EVar "a"))) (EApp (EVar "exprToPat") (EVar "b"))))
(DFunDef false "exprToPat" ((PCon "ESection" (PCon "SecLeft" (PVar "a") (PLit (LString "::")) PWild))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "PCons") (EVar "p")) (EVar "PWild")))) (EApp (EVar "exprToPat") (EVar "a"))))
(DFunDef false "exprToPat" ((PCon "EAsPat" (PVar "x") (PVar "sub"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "unplaced")) (EVar "noBinderId"))) (EApp (EVar "exprToPat") (EMethodRef "sub"))))
(DFunDef false "exprToPat" ((PCon "EOrPat" (PVar "es"))) (EApp (EApp (EMethodRef "map") (EVar "orPatOf")) (EApp (EApp (EMethodRef "traverse") (EVar "exprToPat")) (EVar "es"))))
(DFunDef false "exprToPat" ((PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EVar "appToPat") (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))))
(DFunDef false "exprToPat" ((PCon "EAnnot" (PVar "e") (PVar "t"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "PAnn") (EVar "p")) (EVar "t")))) (EApp (EVar "exprToPat") (EVar "e"))))
(DFunDef false "exprToPat" ((PCon "ERecordCreate" (PVar "c") PWild (PVar "fs"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "rs")) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "OriginUnresolved")) (EVar "rs")) (EVar "False")))) (EApp (EApp (EMethodRef "traverse") (EVar "fieldAssignToPat")) (EVar "fs"))))
(DFunDef false "exprToPat" ((PCon "ESetLit" (PVar "c") (PVar "es"))) (EApp (EApp (EVar "setLitToPat") (EVar "c")) (EApp (EVar "punLabels") (EVar "es"))))
(DFunDef false "exprToPat" ((POr (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "EDoOrigin" PWild PWild))) (EVar "None"))
(DTypeSig false "unplaced" (TyCon "Loc"))
(DFunDef false "unplaced" () (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig false "nameAtStart" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "nameAtStart" ((PVar "name") (PAs "loc" (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild))) (EMatch (EApp (EVar "writtenLoc") (EVar "loc")) (arm (PCon "None") () (EVar "loc")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "col")) (EVar "line")) (EBinOp "+" (EVar "col") (EApp (EVar "stringLength") (EVar "name")))))))
(DTypeSig false "setLitToPat" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))) (TyApp (TyCon "Option") (TyCon "Pat")))))
(DFunDef false "setLitToPat" ((PVar "c") (PCon "Some" (PVar "ns"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "OriginUnresolved")) (EApp (EApp (EMethodRef "map") (EVar "punField")) (EVar "ns"))) (EVar "False"))))
(DFunDef false "setLitToPat" (PWild PWild) (EVar "None"))
(DTypeSig false "punLabels" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "punLabels" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "punLabels" ((PCons (PVar "e") (PVar "es"))) (EMatch (ETuple (EApp (EVar "punLabel") (EVar "e")) (EApp (EVar "punLabels") (EVar "es"))) (arm (PTuple (PCon "Some" (PVar "x")) (PCon "Some" (PVar "xs"))) () (EApp (EVar "Some") (EBinOp "::" (EVar "x") (EVar "xs")))) (arm PWild () (EVar "None"))))
(DTypeSig false "punLabel" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc")))))
(DFunDef false "punLabel" ((PCon "ELoc" (PVar "loc") (PCon "EVar" (PVar "x")))) (EApp (EVar "Some") (ETuple (EVar "x") (EVar "loc"))))
(DFunDef false "punLabel" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "punLabel") (EVar "e")))
(DFunDef false "punLabel" ((PCon "EVar" (PVar "x"))) (EApp (EVar "Some") (ETuple (EVar "x") (EVar "unplaced"))))
(DFunDef false "punLabel" (PWild) (EVar "None"))
(DTypeSig false "punField" (TyFun (TyTuple (TyCon "String") (TyCon "Loc")) (TyCon "RecPatField")))
(DFunDef false "punField" ((PTuple (PVar "n") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "loc")) (EVar "noBinderId")) (EVar "None")))
(DTypeSig false "fieldAssignToPat" (TyFun (TyCon "FieldAssign") (TyApp (TyCon "Option") (TyCon "RecPatField"))))
(DFunDef false "fieldAssignToPat" ((PCon "FieldAssign" (PVar "n") (PVar "e"))) (EApp (EApp (EVar "recPatFieldOf") (EVar "n")) (EVar "e")))
(DTypeSig false "recPatFieldOf" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "RecPatField")))))
(DFunDef false "recPatFieldOf" ((PVar "n") (PVar "e")) (EMatch (EApp (EVar "punLabel") (EVar "e")) (arm (PCon "Some" (PTuple (PVar "m") (PVar "loc"))) ((GBool (EBinOp "==" (EVar "n") (EVar "m")))) (EApp (EVar "Some") (EApp (EVar "punField") (ETuple (EVar "n") (EVar "loc"))))) (arm PWild () (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "unplaced")) (EVar "noBinderId")) (EApp (EVar "Some") (EVar "p"))))) (EApp (EVar "exprToPat") (EVar "e"))))))
(DTypeSig false "orPatOf" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Pat")))
(DFunDef false "orPatOf" ((PList (PVar "p"))) (EVar "p"))
(DFunDef false "orPatOf" ((PVar "ps")) (EApp (EVar "POr") (EApp (EApp (EDictApp "flatMap") (EVar "orAlts")) (EVar "ps"))))
(DTypeSig false "orAlts" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "orAlts" ((PCon "POr" (PVar "qs"))) (EVar "qs"))
(DFunDef false "orAlts" ((PCon "PLoc" PWild (PCon "POr" (PVar "qs")))) (EVar "qs"))
(DFunDef false "orAlts" ((PVar "p")) (EListLit (EVar "p")))
(DTypeSig false "ctorOrVar" (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "Pat"))))
(DFunDef false "ctorOrVar" ((PVar "loc") (PVar "x")) (EIf (EBinOp "==" (EVar "x") (ELit (LString "_"))) (EApp (EApp (EVar "placedPat") (EVar "loc")) (EVar "PWild")) (EIf (EApp (EVar "isCtorName") (EVar "x")) (EApp (EApp (EVar "placedPat") (EVar "loc")) (EApp (EApp (EApp (EVar "PCon") (EVar "x")) (EVar "OriginUnresolved")) (EListLit))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "loc")) (EVar "noBinderId")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "appToPat" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Pat"))))
(DFunDef false "appToPat" ((PVar "app")) (EApp (EApp (EVar "appToPatH") (EApp (EVar "spineHead") (EVar "app"))) (EApp (EVar "spineList") (EVar "app"))))
(DTypeSig false "appToPatH" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Option") (TyCon "Pat")))))
(DFunDef false "appToPatH" ((PCon "EVar" (PVar "c")) (PVar "spine")) (EApp (EApp (EVar "appToPatCtor") (EVar "c")) (EVar "spine")))
(DFunDef false "appToPatH" (PWild PWild) (EVar "None"))
(DTypeSig false "appToPatCtor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Option") (TyCon "Pat")))))
(DFunDef false "appToPatCtor" ((PVar "c") (PVar "spine")) (EIf (EApp (EVar "isCtorName") (EVar "c")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "args")) (EApp (EApp (EVar "placedPat") (EApp (EVar "spineHeadLoc") (EVar "spine"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "OriginUnresolved")) (EVar "args"))))) (EApp (EApp (EMethodRef "traverse") (EVar "exprToPat")) (EApp (EVar "dropFirst") (EVar "spine")))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "spineHeadLoc" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Loc")))
(DFunDef false "spineHeadLoc" ((PCons (PCon "ELoc" (PVar "loc") PWild) PWild)) (EVar "loc"))
(DFunDef false "spineHeadLoc" (PWild) (EVar "unplaced"))
(DTypeSig false "dropFirst" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "dropFirst" ((PList)) (EListLit))
(DFunDef false "dropFirst" ((PCons PWild (PVar "xs"))) (EVar "xs"))
(DTypeSig false "isCtorName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCtorName" ((PVar "s")) (EApp (EVar "isCtorChars") (EApp (EVar "stringToChars") (EVar "s"))))
(DTypeSig false "isCtorChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Bool")))
(DFunDef false "isCtorChars" ((PVar "cs")) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EVar "False") (EIf (EVar "otherwise") (EApp (EVar "isUpper") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "stripLoc" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "stripLoc" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "stripLoc") (EVar "e")))
(DFunDef false "stripLoc" ((PVar "e")) (EVar "e"))
(DTypeSig false "stripLoc1" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "stripLoc1" ((PCon "ELoc" PWild (PVar "e"))) (EVar "e"))
(DFunDef false "stripLoc1" ((PVar "e")) (EVar "e"))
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
(DTypeSig false "intMinLit" (TyCon "Int"))
(DFunDef false "intMinLit" () (EBinOp "-" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 4611686018427387903))) (ELit (LInt 1))))
(DTypeSig false "isIntMinLit" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isIntMinLit" ((PVar "n")) (EBinOp "==" (EVar "n") (EVar "intMinLit")))
(DTypeSig false "intLitTooBigMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "intLitTooBigMsg" () (EVar "PositiveIntOverflow"))
(DTypeSig false "widePatMsg" (TyFun (TyCon "String") (TyCon "ParseDiagnosticKind")))
(DFunDef false "widePatMsg" ((PVar "lx")) (EApp (EVar "WidePattern") (EVar "lx")))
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
(DTypeSig false "asAtOrElse" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyVar "a")))))))
(DFunDef false "asAtOrElse" ((PVar "asForm") (PVar "plain") (PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "toks") (EApp (EVar "contextTokens") (EVar "ctx"))) (DoExpr (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (arm (PCon "TIdent" PWild) () (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (arm (PCon "TAsAt") () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "asForm")) (EVar "plain"))) (EVar "pos"))) (arm (PVar "next") () (EApp (EApp (EApp (EApp (EApp (EVar "orElseFromMissed") (EVar "next")) (EVar "TAsAt")) (EVar "plain")) (EVar "ctx")) (EVar "pos"))))) (arm PWild () (EApp (EApp (EApp (EVar "orElseFrom") (EVar "plain")) (EVar "ctx")) (EVar "pos")))))))
(DTypeSig false "parseAspatAt" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseAspatAt" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "located") (EVar "parseAspatAtRaw"))) (EVar "pos")))))
(DTypeSig false "parseAspatAtRaw" (TyApp (TyCon "Parser") (TyCon "Expr")))
(DFunDef false "parseAspatAtRaw" () (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TAsAt"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePostfix")) (ELam ((PVar "sub")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "EAsPat") (EVar "x")) (EMethodRef "sub"))))))))))
(DTypeSig false "applyAll" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr"))))
(DFunDef false "applyAll" ((PVar "head") (PList)) (EVar "head"))
(DFunDef false "applyAll" ((PVar "head") (PCons (PVar "a") (PVar "rest"))) (EApp (EApp (EVar "applyAll") (EApp (EApp (EVar "EApp") (EVar "head")) (EVar "a"))) (EVar "rest")))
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
(DTypeSig false "aliasAdvice" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "aliasAdvice" ((PVar "m") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "if `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` is a module, name what it exports through a capitalised alias: `import "))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString " as M`, then `M."))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DTypeSig false "indexOrSlice" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "indexOrSlice" ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBracket"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseExpr")) (ELam ((PVar "lo")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "indexOrSliceRest") (EVar "e")) (EVar "lo")) (EVar "t")))))))))
(DTypeSig false "indexOrSliceRest" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr"))))))
(DFunDef false "indexOrSliceRest" ((PVar "e") (PVar "lo") (PCon "TDotDot")) (EApp (EApp (EApp (EVar "sliceHi") (EVar "e")) (EVar "lo")) (EVar "False")))
(DFunDef false "indexOrSliceRest" ((PVar "e") (PVar "lo") (PCon "TDotDotEq")) (EApp (EApp (EApp (EVar "sliceHi") (EVar "e")) (EVar "lo")) (EVar "True")))
(DFunDef false "indexOrSliceRest" ((PVar "e") (PVar "lo") (PCon "TRBracket")) (EApp (EApp (EVar "finishBracketIndex") (EVar "e")) (EVar "lo")))
(DFunDef false "indexOrSliceRest" (PWild PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `..`, `..=` or `]` in the index"))))
(DTypeSig false "sliceHi" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Expr"))))))
(DFunDef false "sliceHi" ((PVar "e") (PVar "lo") (PVar "incl")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "rangeHi")) (ELam ((PVar "hi")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBracket"))) (ELam (PWild) (EApp (EVar "postfixTail") (EApp (EApp (EApp (EApp (EVar "ESlice") (EVar "e")) (EVar "lo")) (EVar "hi")) (EVar "incl"))))))))))
(DTypeSig false "maxNestDepth" (TyCon "Int"))
(DFunDef false "maxNestDepth" () (ELit (LInt 20000)))
(DTypeSig false "nestTooDeepMsg" (TyCon "String"))
(DFunDef false "nestTooDeepMsg" () (EBinOp "++" (EBinOp "++" (ELit (LString "expression nesting too deep (limit ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "maxNestDepth")))) (ELit (LString "); split this expression into named intermediate bindings"))))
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
(DTypeSig false "noPatternHere" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyVar "a")))))
(DFunDef false "noPatternHere" (PWild (PCon "TLBrace")) (EApp (EVar "failP") (EVar "recordParamMsg")))
(DFunDef false "noPatternHere" ((PVar "expected") PWild) (EApp (EVar "failP") (EVar "expected")))
(DTypeSig false "recordParamMsg" (TyCon "String"))
(DFunDef false "recordParamMsg" () (ELit (LString "a record pattern names its constructor, in parentheses when it is a parameter: `f (Point { x, y }) = …`")))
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
(DFunDef false "parseArm" ((PVar "matchPos")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseArmPat")) (EVar "pos")) (arm (PCon "POk" (PVar "pat") (PVar "q")) () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseArmRest") (EVar "pos")) (EVar "pat"))) (EVar "q"))) (arm (PCon "PFatal" (PVar "f") (PVar "q")) () (EApp (EApp (EVar "PFatal") (EVar "f")) (EVar "q"))) (arm (PCon "PErr" PWild PWild) () (EBlock (DoLet false false (PVar "hint") (EIf (EApp (EVar "contextHasTab") (EVar "ctx")) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EVar "matchContinuationHint") (EApp (EVar "contextTokens") (EVar "ctx"))) (EApp (EVar "contextOffsets") (EVar "ctx"))) (EApp (EVar "contextLineStarts") (EVar "ctx"))) (EVar "matchPos")) (EVar "pos")))) (DoLet false false (PVar "kind") (EMatch (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos")) (arm (PCon "TLBrace") () (EApp (EVar "GenericParse") (EVar "recordNeedsCtorMsg"))) (arm PWild () (EApp (EApp (EVar "optionOr") (EVar "ExpectedMatchArm")) (EVar "hint"))))) (DoExpr (EApp (EApp (EVar "PFatal") (EApp (EVar "FailProblem") (EVar "kind"))) (EVar "pos")))))))))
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
(DTypeSig false "parseArmPat" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parseArmPat" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "placedAt") (EVar "ctx")) (EVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePat")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "armPatAlts") (EListLit (EVar "p"))) (EVar "t"))))))) (EVar "pos"))))))
(DTypeSig false "armPatAlts" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Pat")))))
(DFunDef false "armPatAlts" ((PVar "acc") (PCon "TPipe")) (EApp (EVar "barSteer") (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePat")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "armAltEnd") (EBinOp "::" (EVar "q") (EVar "acc"))) (EVar "t"))))))))))
(DFunDef false "armPatAlts" ((PVar "acc") PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "orPatOf") (EApp (EVar "reverseL") (EVar "acc")))))
(DTypeSig false "armAltEnd" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Pat")))))
(DFunDef false "armAltEnd" ((PVar "acc") (PCon "TPipe")) (EApp (EApp (EVar "armPatAlts") (EVar "acc")) (EVar "TPipe")))
(DFunDef false "armAltEnd" ((PVar "acc") (PCon "TFatArrow")) (EApp (EApp (EVar "armPatAlts") (EVar "acc")) (EVar "TFatArrow")))
(DFunDef false "armAltEnd" ((PVar "acc") (PCon "TIf")) (EApp (EApp (EVar "armPatAlts") (EVar "acc")) (EVar "TIf")))
(DFunDef false "armAltEnd" (PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `=>` after the alternative"))))
(DTypeSig false "barSteer" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyVar "a"))))
(DFunDef false "barSteer" ((PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "p")) (EVar "pos")) (arm (PCon "PErr" PWild PWild) () (EApp (EApp (EVar "PFatal") (EApp (EVar "FailProblem") (EApp (EVar "barSteerKind") (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "peek2P")) (EVar "pos"))))) (EVar "pos"))) (arm (PVar "r") () (EVar "r"))))))
(DTypeSig false "barSteerKind" (TyFun (TyApp (TyCon "PR") (TyCon "Token")) (TyCon "ParseDiagnosticKind")))
(DFunDef false "barSteerKind" ((PCon "POk" (PCon "TIndent") PWild)) (EVar "MatchGuardBarWrapped"))
(DFunDef false "barSteerKind" (PWild) (EVar "MatchGuardBar"))
(DTypeSig false "parsePat" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parsePat" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parsePatCons")) (EVar "pos")))))
(DTypeSig false "parseAsPat" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parseAsPat" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TAsAt"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePatApp")) (ELam ((PVar "sub")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "noBinderId")) (EMethodRef "sub"))))))))))))))))
(DTypeSig false "parsePatCons" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parsePatCons" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "placedAt") (EVar "ctx")) (EVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "parseOrElse") (EVar "parseAsPat")) (EVar "parsePatApp"))) (ELam ((PVar "p")) (EApp (EApp (EVar "parseOrElse") (EApp (EVar "patConsTail") (EVar "p"))) (EApp (EMethodRef "deferPure") (EVar "p")))))) (EVar "pos"))))))
(DTypeSig false "placedAt" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "PR") (TyCon "Pat")) (TyApp (TyCon "PR") (TyCon "Pat"))))))
(DFunDef false "placedAt" ((PVar "ctx") (PVar "pos") (PCon "POk" (PVar "p") (PVar "q"))) (EIf (EApp (EVar "not") (EApp (EVar "holdsPlace") (EVar "p"))) (EApp (EApp (EVar "POk") (EApp (EApp (EVar "placedPat") (EApp (EApp (EVar "headSpan") (EVar "p")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "pos")) (EVar "q")))) (EVar "p"))) (EVar "q")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "placedAt" (PWild PWild (PVar "r")) (EVar "r"))
(DTypeSig false "headSpan" (TyFun (TyCon "Pat") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "headSpan" ((POr (PCon "PCon" (PVar "c") PWild PWild) (PCon "PRec" (PVar "c") PWild PWild PWild)) (PVar "span")) (EApp (EApp (EVar "nameAtStart") (EVar "c")) (EVar "span")))
(DFunDef false "headSpan" (PWild (PVar "span")) (EVar "span"))
(DTypeSig false "patConsTail" (TyFun (TyCon "Pat") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "patConsTail" ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TCons"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePatCons")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "PCons") (EVar "p")) (EVar "q"))))))))
(DTypeSig false "parsePatApp" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parsePatApp" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "placedAt") (EVar "ctx")) (EVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "patAppFor") (EVar "t"))))) (EVar "pos"))))))
(DTypeSig false "patAppFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "patAppFor" ((PCon "TUpper" (PVar "c"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperQualTail") (EVar "c"))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "upperPatRest") (EVar "n")) (EVar "t")))))))))
(DFunDef false "patAppFor" (PWild) (EVar "parsePatAtom"))
(DTypeSig false "upperPatRest" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Pat")))))
(DFunDef false "upperPatRest" ((PVar "c") (PCon "TLBrace")) (EApp (EVar "recordPat") (EVar "c")))
(DFunDef false "upperPatRest" ((PVar "c") PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parsePatAtom"))) (ELam ((PVar "args")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "OriginUnresolved")) (EVar "args"))))))
(DTypeSig false "recordPat" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "recordPat" ((PVar "c")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBrace"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "recordPatFields")) (ELam ((PVar "fr")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBrace"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "mkRec") (EVar "c")) (EVar "fr"))))))))))
(DTypeSig false "mkRec" (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "RecPatField")) (TyCon "Bool")) (TyCon "Pat"))))
(DFunDef false "mkRec" ((PVar "c") (PTuple (PVar "fields") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "OriginUnresolved")) (EVar "fields")) (EVar "rest")))
(DTypeSig false "recordPatFields" (TyApp (TyCon "Parser") (TyTuple (TyApp (TyCon "List") (TyCon "RecPatField")) (TyCon "Bool"))))
(DFunDef false "recordPatFields" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "recordPatFieldsFor") (EVar "t")))))
(DTypeSig false "recordPatFieldsFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyApp (TyCon "List") (TyCon "RecPatField")) (TyCon "Bool")))))
(DFunDef false "recordPatFieldsFor" ((PCon "TEllipsis")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (ETuple (EListLit) (EVar "True"))))))
(DFunDef false "recordPatFieldsFor" ((PCon "TRBrace")) (EApp (EMethodRef "deferPure") (ETuple (EListLit) (EVar "False"))))
(DFunDef false "recordPatFieldsFor" (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "recordPatField")) (ELam ((PVar "f")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "recordPatFieldsRest") (EVar "f")) (EVar "t")))))))
(DTypeSig false "recordPatFieldsRest" (TyFun (TyCon "RecPatField") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyApp (TyCon "List") (TyCon "RecPatField")) (TyCon "Bool"))))))
(DFunDef false "recordPatFieldsRest" ((PVar "f") (PCon "TComma")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "recordPatFields")) (ELam ((PVar "fr")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "consField") (EVar "f")) (EVar "fr"))))))))
(DFunDef false "recordPatFieldsRest" ((PVar "f") PWild) (EApp (EMethodRef "deferPure") (ETuple (EListLit (EVar "f")) (EVar "False"))))
(DTypeSig false "consField" (TyFun (TyCon "RecPatField") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "RecPatField")) (TyCon "Bool")) (TyTuple (TyApp (TyCon "List") (TyCon "RecPatField")) (TyCon "Bool")))))
(DFunDef false "consField" ((PVar "f") (PTuple (PVar "fs") (PVar "rest"))) (ETuple (EBinOp "::" (EVar "f") (EVar "fs")) (EVar "rest")))
(DTypeSig false "recordPatField" (TyApp (TyCon "Parser") (TyCon "RecPatField")))
(DFunDef false "recordPatField" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "recordPatFieldRest") (EVar "name")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1))))) (EVar "t")))))))))))
(DTypeSig false "recordPatFieldRest" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "RecPatField"))))))
(DFunDef false "recordPatFieldRest" ((PVar "name") (PVar "nameLoc") (PCon "TEqual")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePatAlts")) (ELam ((PVar "p")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "name")) (EVar "nameLoc")) (EVar "noBinderId")) (EApp (EVar "Some") (EVar "p")))))))))
(DFunDef false "recordPatFieldRest" ((PVar "name") (PVar "nameLoc") PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "name")) (EVar "nameLoc")) (EVar "noBinderId")) (EVar "None"))))
(DTypeSig false "reservedIdentKeyword" (TyFun (TyCon "Token") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TWith")) (EApp (EVar "Some") (ELit (LString "with"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TMut")) (EApp (EVar "Some") (ELit (LString "mut"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TIn")) (EApp (EVar "Some") (ELit (LString "in"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TMatch")) (EApp (EVar "Some") (ELit (LString "match"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TData")) (EApp (EVar "Some") (ELit (LString "data"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TInterface")) (EApp (EVar "Some") (ELit (LString "interface"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TDefault")) (EApp (EVar "Some") (ELit (LString "default"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TImpl")) (EApp (EVar "Some") (ELit (LString "impl"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TImport")) (EApp (EVar "Some") (ELit (LString "import"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TExport")) (EApp (EVar "Some") (ELit (LString "export"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TPublic")) (EApp (EVar "Some") (ELit (LString "public"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TWhere")) (EApp (EVar "Some") (ELit (LString "where"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TOf")) (EApp (EVar "Some") (ELit (LString "of"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TDo")) (EApp (EVar "Some") (ELit (LString "do"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TDefer")) (EApp (EVar "Some") (ELit (LString "defer"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TAs")) (EApp (EVar "Some") (ELit (LString "as"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TExtern")) (EApp (EVar "Some") (ELit (LString "extern"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TRequires")) (EApp (EVar "Some") (ELit (LString "requires"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TDeriving")) (EApp (EVar "Some") (ELit (LString "deriving"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TType")) (EApp (EVar "Some") (ELit (LString "type"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TNewtype")) (EApp (EVar "Some") (ELit (LString "newtype"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TProp")) (EApp (EVar "Some") (ELit (LString "prop"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TTest")) (EApp (EVar "Some") (ELit (LString "test"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TBench")) (EApp (EVar "Some") (ELit (LString "bench"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TEffect")) (EApp (EVar "Some") (ELit (LString "effect"))))
(DFunDef false "reservedIdentKeyword" ((PCon "TFunction")) (EApp (EVar "Some") (ELit (LString "function"))))
(DFunDef false "reservedIdentKeyword" (PWild) (EVar "None"))
(DTypeSig false "reservedKeywordMsg" (TyFun (TyCon "String") (TyCon "ParseDiagnosticKind")))
(DFunDef false "reservedKeywordMsg" ((PVar "name")) (EApp (EVar "ReservedKeyword") (EVar "name")))
(DTypeSig false "reservedOrPatFail" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "reservedOrPatFail" ((PVar "t")) (EMatch (EApp (EVar "reservedIdentKeyword") (EVar "t")) (arm (PCon "Some" (PVar "name")) () (EApp (EVar "fatalP") (EApp (EVar "reservedKeywordMsg") (EVar "name")))) (arm (PCon "None") () (EApp (EApp (EVar "noPatternHere") (ELit (LString "expected a pattern"))) (EVar "t")))))
(DTypeSig false "parsePatAtom" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parsePatAtom" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "placedAt") (EVar "ctx")) (EVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EApp (EVar "withDepth") (EVar "maxNestDepth")) (EApp (EVar "FailMsg") (EVar "nestTooDeepMsg"))) (EVar "parsePatAtomRaw"))) (EVar "pos"))))))
(DTypeSig false "parsePatAtomRaw" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parsePatAtomRaw" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TIdent" (PVar "x")) () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1))))) (EVar "noBinderId")))))))) (arm (PCon "TUnderscore") () (EApp (EVar "emit") (EVar "PWild"))) (arm (PCon "TInt" (PVar "n") PWild) ((GBool (EApp (EVar "isIntMinLit") (EVar "n")))) (EApp (EVar "fatalP") (EVar "intLitTooBigMsg"))) (arm (PCon "TInt" (PVar "n") PWild) () (EApp (EVar "intPatRest") (EApp (EVar "LInt") (EVar "n")))) (arm (PCon "TWideInt" PWild PWild (PVar "lx")) () (EApp (EVar "fatalP") (EApp (EVar "widePatMsg") (EVar "lx")))) (arm (PCon "TMinus") () (EVar "negIntPat")) (arm (PCon "TMinusTight") () (EVar "negIntPat")) (arm (PCon "TFloat" (PVar "f")) () (EApp (EVar "emit") (EApp (EVar "PLit") (EApp (EVar "LFloat") (EVar "f"))))) (arm (PCon "TString" (PVar "s")) () (EApp (EVar "emit") (EApp (EVar "PLit") (EApp (EVar "LString") (EVar "s"))))) (arm (PCon "TChar" (PVar "s")) () (EApp (EVar "charPatRest") (EApp (EVar "LChar") (EVar "s")))) (arm (PCon "TByte" (PVar "n")) () (EApp (EVar "bytePatRest") (EApp (EVar "LByte") (EVar "n")))) (arm (PCon "TUpper" (PVar "c")) () (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperQualTail") (EVar "c"))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t2")) (EApp (EApp (EVar "upperAtomRest") (EVar "n")) (EVar "t2"))))))))) (arm (PCon "TLParen") () (EVar "parsePatParen")) (arm (PCon "TLBracket") () (EVar "parsePatList")) (arm PWild () (EApp (EVar "reservedOrPatFail") (EVar "t")))))))))
(DTypeSig false "upperAtomRest" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Pat")))))
(DFunDef false "upperAtomRest" ((PVar "c") (PCon "TLBrace")) (EApp (EVar "recordPat") (EVar "c")))
(DFunDef false "upperAtomRest" ((PVar "c") PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "OriginUnresolved")) (EListLit))))
(DTypeSig false "parseParamPat" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parseParamPat" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EApp (EVar "asAtOrElse") (EVar "parseParamAsPat")) (EVar "parsePatAtom")) (EVar "ctx")) (EVar "pos")))))
(DTypeSig false "parseParamAsPat" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parseParamAsPat" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TAsAt"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePatAtom")) (ELam ((PVar "sub")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "noBinderId")) (EMethodRef "sub"))))))))))))))))
(DTypeSig false "intPatRest" (TyFun (TyCon "Lit") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "intPatRest" ((PVar "lo")) (EApp (EApp (EVar "litPatRest") (EVar "intBound")) (EVar "lo")))
(DTypeSig false "negIntPat" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "negIntPat" () (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TInt" (PVar "n") PWild) () (EApp (EVar "negIntRng") (EApp (EVar "LInt") (EApp (EVar "negateLiteral") (EVar "n"))))) (arm PWild () (EApp (EVar "failP") (ELit (LString "expected an integer after `-`"))))))))))
(DTypeSig false "negIntRng" (TyFun (TyCon "Lit") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "negIntRng" ((PVar "lo")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TDotDot") () (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "intBound")) (ELam ((PVar "hi")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "False")))))))) (arm (PCon "TDotDotEq") () (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "intBound")) (ELam ((PVar "hi")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "True")))))))) (arm PWild () (EApp (EVar "failP") (ELit (LString "expected `..` or `..=` after the range bound"))))))))))
(DTypeSig false "charPatRest" (TyFun (TyCon "Lit") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "charPatRest" ((PVar "lo")) (EApp (EApp (EVar "litPatRest") (EVar "charBound")) (EVar "lo")))
(DTypeSig false "bytePatRest" (TyFun (TyCon "Lit") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "bytePatRest" ((PVar "lo")) (EApp (EApp (EVar "litPatRest") (EVar "byteBound")) (EVar "lo")))
(DTypeSig false "litPatRest" (TyFun (TyApp (TyCon "Parser") (TyCon "Lit")) (TyFun (TyCon "Lit") (TyApp (TyCon "Parser") (TyCon "Pat")))))
(DFunDef false "litPatRest" ((PVar "bound") (PVar "lo")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "rngPatRest") (EVar "lo")) (EVar "bound")) (EVar "t")))))))
(DTypeSig false "rngPatRest" (TyFun (TyCon "Lit") (TyFun (TyApp (TyCon "Parser") (TyCon "Lit")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Pat"))))))
(DFunDef false "rngPatRest" ((PVar "lo") (PVar "bound") (PCon "TDotDot")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "bound")) (ELam ((PVar "hi")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "False"))))))))
(DFunDef false "rngPatRest" ((PVar "lo") (PVar "bound") (PCon "TDotDotEq")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "bound")) (ELam ((PVar "hi")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "True"))))))))
(DFunDef false "rngPatRest" ((PVar "lo") PWild PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "PLit") (EVar "lo"))))
(DTypeSig false "intBound" (TyApp (TyCon "Parser") (TyCon "Lit")))
(DFunDef false "intBound" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "intBoundFor") (EVar "t")))))
(DTypeSig false "intBoundFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Lit"))))
(DFunDef false "intBoundFor" ((PCon "TInt" (PVar "n") PWild)) (EIf (EApp (EVar "isIntMinLit") (EVar "n")) (EApp (EVar "fatalP") (EVar "intLitTooBigMsg")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "intBoundFor" ((PCon "TInt" (PVar "n") PWild)) (EApp (EVar "emit") (EApp (EVar "LInt") (EVar "n"))))
(DFunDef false "intBoundFor" ((PCon "TWideInt" PWild PWild (PVar "lx"))) (EApp (EVar "fatalP") (EApp (EVar "widePatMsg") (EVar "lx"))))
(DFunDef false "intBoundFor" ((PCon "TMinus")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TInt" (PVar "n") PWild) () (EApp (EVar "emit") (EApp (EVar "LInt") (EApp (EVar "negateLiteral") (EVar "n"))))) (arm PWild () (EApp (EVar "failP") (ELit (LString "expected an integer after `-` in the range bound"))))))))))
(DFunDef false "intBoundFor" ((PCon "TMinusTight")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TInt" (PVar "n") PWild) () (EApp (EVar "emit") (EApp (EVar "LInt") (EApp (EVar "negateLiteral") (EVar "n"))))) (arm PWild () (EApp (EVar "failP") (ELit (LString "expected an integer after `-` in the range bound"))))))))))
(DFunDef false "intBoundFor" ((PCon "TByte" PWild)) (EApp (EVar "fatalP") (EApp (EVar "GenericParse") (EVar "mixedByteBoundMsg"))))
(DFunDef false "intBoundFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected an integer range bound"))))
(DTypeSig false "charBound" (TyApp (TyCon "Parser") (TyCon "Lit")))
(DFunDef false "charBound" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "charBoundFor") (EVar "t")))))
(DTypeSig false "byteBound" (TyApp (TyCon "Parser") (TyCon "Lit")))
(DFunDef false "byteBound" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "byteBoundFor") (EVar "t")))))
(DTypeSig false "byteBoundFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Lit"))))
(DFunDef false "byteBoundFor" ((PCon "TByte" (PVar "n"))) (EApp (EVar "emit") (EApp (EVar "LByte") (EVar "n"))))
(DFunDef false "byteBoundFor" ((PCon "TInt" PWild PWild)) (EApp (EVar "fatalP") (EApp (EVar "GenericParse") (EVar "mixedByteBoundMsg"))))
(DFunDef false "byteBoundFor" ((PCon "TChar" PWild)) (EApp (EVar "fatalP") (EApp (EVar "GenericParse") (EVar "mixedByteBoundMsg"))))
(DFunDef false "byteBoundFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a byte range bound"))))
(DTypeSig false "mixedByteBoundMsg" (TyCon "String"))
(DFunDef false "mixedByteBoundMsg" () (ELit (LString "a range pattern cannot mix a byte literal bound with an integer or character bound; write both bounds as byte literals (`b'a'..=b'z'`) or neither")))
(DTypeSig false "charBoundFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Lit"))))
(DFunDef false "charBoundFor" ((PCon "TChar" (PVar "s"))) (EApp (EVar "emit") (EApp (EVar "LChar") (EVar "s"))))
(DFunDef false "charBoundFor" ((PCon "TByte" PWild)) (EApp (EVar "fatalP") (EApp (EVar "GenericParse") (EVar "mixedByteBoundMsg"))))
(DFunDef false "charBoundFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a character range bound"))))
(DTypeSig false "tuplePatOrSingle" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Pat")))
(DFunDef false "tuplePatOrSingle" ((PList (PVar "p"))) (EVar "p"))
(DFunDef false "tuplePatOrSingle" ((PVar "ps")) (EApp (EVar "PTuple") (EVar "ps")))
(DTypeSig false "parsePatParen" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parsePatParen" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "patParenFor") (EVar "t")))))))
(DTypeSig false "patParenFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "patParenFor" ((PCon "TRParen")) (EApp (EVar "emit") (EApp (EVar "PLit") (EVar "LUnit"))))
(DFunDef false "patParenFor" (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "parsePatAlts")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "optTrailingCommaTuple") (EVar "ps"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "tuplePatOrSingle") (EVar "ps"))))))))))
(DTypeSig false "parsePatAlts" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parsePatAlts" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "placedAt") (EVar "ctx")) (EVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePat")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "patAlt"))) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EApp (EVar "orPatOf") (EBinOp "::" (EVar "p") (EVar "rest"))))))))) (EVar "pos"))))))
(DTypeSig false "patAlt" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "patAlt" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TPipe"))) (ELam (PWild) (EVar "parsePat"))))
(DTypeSig false "parsePatList" (TyApp (TyCon "Parser") (TyCon "Pat")))
(DFunDef false "parsePatList" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBracket"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "patListFor") (EVar "t")))))))
(DTypeSig false "patListFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Pat"))))
(DFunDef false "patListFor" ((PCon "TRBracket")) (EApp (EVar "emit") (EApp (EVar "PList") (EListLit))))
(DFunDef false "patListFor" (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "parsePatAlts")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.deferThen") (EVar "optTrailingComma")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBracket"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "PList") (EVar "ps"))))))))))
(DTypeSig false "parseTy" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTy" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTyFun")) (ELam ((PVar "lhs")) (EApp (EApp (EVar "parseOrElse") (EApp (EApp (EVar "constraintTail") (EVar "start")) (EVar "lhs"))) (EApp (EMethodRef "deferPure") (EVar "lhs")))))))) (EVar "pos")))))
(DTypeSig false "constraintTail" (TyFun (TyCon "Int") (TyFun (TyCon "Ty") (TyApp (TyCon "Parser") (TyCon "Ty")))))
(DFunDef false "constraintTail" ((PVar "start") (PVar "lhs")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TFatArrow"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "tyArrowSkipLayout") (EVar "t"))) (ELam ((PVar "indented")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "rhs")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EDictApp "deferWhen") (EVar "indented")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "expectTok") (EVar "TDedent")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EDictApp "deferWhen") (EApp (EVar "not") (EApp (EVar "isContext") (EVar "lhs")))) (EApp (EApp (EVar "fatalAtP") (EVar "notContextMsg")) (EVar "start")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "constrainedTy") (EApp (EVar "extractConstraints") (EVar "lhs"))) (EVar "rhs"))))))))))))))))
(DTypeSig false "notContextMsg" (TyCon "String"))
(DFunDef false "notContextMsg" () (ELit (LString "only an interface and its arguments go before `=>` in a type, as in `Eq a => a -> Bool`; a function type is written with `->`")))
(DTypeSig false "isContext" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isContext" ((PCon "TyTuple" (PVar "parts"))) (EApp (EApp (EDictApp "all") (EVar "isContext")) (EVar "parts")))
(DFunDef false "isContext" ((PRec "TyCon" () true)) (EVar "True"))
(DFunDef false "isContext" ((PAs "t" (PCon "TyApp" PWild PWild))) (EApp (EVar "isSome") (EApp (EVar "tyAppSpine") (EVar "t"))))
(DFunDef false "isContext" ((POr (PCon "TyVar" PWild) (PCon "TyFun" PWild PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EVar "False"))
(DTypeSig false "constrainedTy" (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "constrainedTy" ((PVar "cs") (PCon "TyConstrained" (PVar "inner") (PVar "t"))) (EApp (EApp (EVar "TyConstrained") (EBinOp "++" (EVar "cs") (EVar "inner"))) (EVar "t")))
(DFunDef false "constrainedTy" ((PVar "cs") (PVar "t")) (EApp (EApp (EVar "TyConstrained") (EVar "cs")) (EVar "t")))
(DTypeSig false "extractConstraints" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Constraint"))))
(DFunDef false "extractConstraints" ((PCon "TyApp" (PVar "f") (PVar "a"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "f")) (EVar "a"))) (arm (PCon "Some" (PTuple (PVar "iface") (PVar "args") (PVar "loc"))) () (EListLit (EApp (EApp (EApp (EVar "constraintUnresolved") (EVar "iface")) (EVar "args")) (EVar "loc")))) (arm (PCon "None") () (EListLit))))
(DFunDef false "extractConstraints" ((PRec "TyCon" ((rf "tyConName" (PVar "iface")) (rf "tyConLoc" (PVar "loc"))) false)) (EListLit (EApp (EApp (EApp (EVar "constraintUnresolved") (EVar "iface")) (EListLit)) (EVar "loc"))))
(DFunDef false "extractConstraints" ((PCon "TyTuple" (PVar "cs"))) (EApp (EVar "concatMapC") (EVar "cs")))
(DFunDef false "extractConstraints" (PWild) (EListLit))
(DTypeSig false "tyAppSpine" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "tyAppSpine" ((PVar "t")) (EApp (EApp (EVar "tyAppSpineAcc") (EVar "t")) (EListLit)))
(DTypeSig false "tyAppSpineAcc" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "tyAppSpineAcc" ((PRec "TyCon" ((rf "tyConName" (PVar "iface")) (rf "tyConLoc" (PVar "loc"))) false) (PVar "acc")) (EApp (EVar "Some") (ETuple (EVar "iface") (EVar "acc") (EVar "loc"))))
(DFunDef false "tyAppSpineAcc" ((PCon "TyApp" (PVar "f") (PVar "a")) (PVar "acc")) (EApp (EApp (EVar "tyAppSpineAcc") (EVar "f")) (EBinOp "::" (EVar "a") (EVar "acc"))))
(DFunDef false "tyAppSpineAcc" ((POr (PCon "TyVar" PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)) PWild) (EVar "None"))
(DTypeSig false "concatMapC" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Constraint"))))
(DFunDef false "concatMapC" ((PList)) (EListLit))
(DFunDef false "concatMapC" ((PCons (PVar "t") (PVar "rest"))) (EBinOp "++" (EApp (EVar "extractConstraints") (EVar "t")) (EApp (EVar "concatMapC") (EVar "rest"))))
(DTypeSig false "parseTyFun" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyFun" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "tyFor") (EVar "t")))))
(DTypeSig false "tyFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty"))))
(DFunDef false "tyFor" ((PCon "TLt")) (EVar "parseEffectTy"))
(DFunDef false "tyFor" (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTyApp")) (ELam ((PVar "left")) (EApp (EVar "tyAfterApp") (EVar "left")))))
(DTypeSig false "tyAfterApp" (TyFun (TyCon "Ty") (TyApp (TyCon "Parser") (TyCon "Ty"))))
(DFunDef false "tyAfterApp" ((PAs "left" (PCon "TyNamed" PWild PWild PWild))) (EApp (EApp (EVar "parseOrElse") (EApp (EVar "tyArrowTail") (EVar "left"))) (EApp (EVar "failP") (EVar "namedArgNeedsArrowMsg"))))
(DFunDef false "tyAfterApp" ((PVar "left")) (EApp (EApp (EVar "parseOrElse") (EApp (EVar "tyArrowTail") (EVar "left"))) (EApp (EMethodRef "deferPure") (EVar "left"))))
(DTypeSig false "namedArgNeedsArrowMsg" (TyCon "String"))
(DFunDef false "namedArgNeedsArrowMsg" () (ELit (LString "a named argument `(name : T)` must be followed by `->`, as in `(path : String) -> <FileRead path> Result String String`")))
(DTypeSig false "parseEffectTy" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseEffectTy" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLt"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "effectBody")) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TGt"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "inner")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "mkEffect") (EVar "body")) (EVar "inner"))))))))))))
(DTypeSig false "mkEffect" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "mkEffect" ((PTuple (PVar "labels") (PVar "tail")) (PVar "inner")) (EApp (EApp (EApp (EVar "TyEffect") (EVar "labels")) (EVar "tail")) (EVar "inner")))
(DTypeSig false "effectBody" (TyApp (TyCon "Parser") (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "effectBody" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "effectBodyFor") (EVar "t")))))
(DTypeSig false "effectBodyFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "effectBodyFor" ((PCon "TUpper" PWild)) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "effAtomP")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "labels")) (EApp (EApp (EVar "$core.deferThen") (EVar "pipeTail")) (ELam ((PVar "tail")) (EApp (EMethodRef "deferPure") (ETuple (EVar "labels") (EVar "tail"))))))))
(DFunDef false "effectBodyFor" ((PCon "TIdent" PWild)) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "v")) (EApp (EApp (EVar "$core.deferThen") (EVar "pipeTail")) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "after")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "rowVariablesEnd") (EVar "after"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ETuple (EListLit) (EBinOp "::" (EVar "v") (EVar "rest")))))))))))))
(DFunDef false "effectBodyFor" (PWild) (EApp (EMethodRef "deferPure") (ETuple (EListLit) (EListLit))))
(DTypeSig false "rowVariablesEnd" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "rowVariablesEnd" ((PCon "TComma")) (EApp (EVar "failP") (ELit (LString "unexpected `,`; the variables of an effect row are joined with `|`, as in `<a | b>`"))))
(DFunDef false "rowVariablesEnd" (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DTypeSig false "effAtomP" (TyApp (TyCon "Parser") (TyCon "EffAtomTy")))
(DFunDef false "effAtomP" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "upperNameP")) (ELam ((PVar "l")) (EApp (EApp (EVar "$core.deferThen") (EVar "effParamP")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "effAtomAt") (EVar "l")) (EVar "p")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))))))))))))))
(DTypeSig false "effParamP" (TyApp (TyCon "Parser") (TyCon "EffParamTy")))
(DFunDef false "effParamP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EVar "effParamDispatch") (EVar "t")) (EVar "t2")))))))
(DTypeSig false "effParamDispatch" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "EffParamTy")))))
(DFunDef false "effParamDispatch" ((PCon "TUpper" PWild) (PCon "TEqual")) (EApp (EVar "productParamP") (EVar "True")))
(DFunDef false "effParamDispatch" ((PVar "t") PWild) (EApp (EVar "effParamFor") (EVar "t")))
(DTypeSig false "productParamP" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "EffParamTy"))))
(DFunDef false "productParamP" ((PVar "named")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "productAxes") (EVar "named"))) (ELam ((PVar "axes")) (EApp (EMethodRef "deferPure") (EApp (EVar "EPProduct") (EVar "axes"))))))
(DTypeSig false "productAxes" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))))))
(DFunDef false "productAxes" ((PVar "named")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "productAxis") (EVar "named"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "productAxesMore") (EVar "named"))) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "a") (EVar "rest"))))))))
(DTypeSig false "productAxesMore" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))))))
(DFunDef false "productAxesMore" ((PVar "named")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EApp (EVar "productAxesMoreFor") (EVar "named")) (EVar "t")) (EVar "t2")))))))
(DTypeSig false "productAxesMoreFor" (TyFun (TyCon "Bool") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))))))))
(DFunDef false "productAxesMoreFor" ((PVar "named") (PCon "TUpper" PWild) (PCon "TEqual")) (EApp (EVar "productAxes") (EVar "named")))
(DFunDef false "productAxesMoreFor" (PWild PWild PWild) (EApp (EMethodRef "deferPure") (EListLit)))
(DTypeSig false "productAxis" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "EffParamTy")))))
(DFunDef false "productAxis" ((PVar "named")) (EApp (EApp (EVar "$core.deferThen") (EVar "upperNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "productAxisVal") (EVar "named"))) (ELam ((PVar "v")) (EApp (EMethodRef "deferPure") (ETuple (EVar "name") (EVar "v"))))))))))
(DTypeSig false "productAxisVal" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "EffParamTy"))))
(DFunDef false "productAxisVal" ((PVar "named")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "productAxisValFor") (EVar "named")) (EVar "t")))))
(DTypeSig false "productAxisValFor" (TyFun (TyCon "Bool") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "EffParamTy")))))
(DFunDef false "productAxisValFor" (PWild (PCon "TString" (PVar "s"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "EPLit") (EVar "s"))))))
(DFunDef false "productAxisValFor" (PWild (PCon "TLBrace")) (EVar "effSetLiteralP"))
(DFunDef false "productAxisValFor" ((PCon "True") (PCon "TIdent" (PVar "n"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "EPName") (EVar "n"))))))
(DFunDef false "productAxisValFor" ((PCon "True") PWild) (EApp (EVar "failP") (ELit (LString "expected an axis value: a `\"prefix\"`, a `{set}` or an argument name"))))
(DFunDef false "productAxisValFor" ((PCon "False") (PCon "TIdent" PWild)) (EApp (EVar "failP") (ELit (LString "an axis of an authority term takes a `\"prefix\"` or a `{set}`; an argument name is allowed only in an effect row"))))
(DFunDef false "productAxisValFor" ((PCon "False") PWild) (EApp (EVar "failP") (ELit (LString "expected an axis value: a `\"prefix\"` or a `{set}`"))))
(DTypeSig false "effParamFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "EffParamTy"))))
(DFunDef false "effParamFor" ((PCon "TString" (PVar "s"))) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EIf (EBinOp "==" (EVar "s") (ELit (LString "_"))) (EApp (EApp (EVar "fatalAtP") (EVar "effHoleRetiredMsg")) (EVar "pos")) (EApp (EMethodRef "deferPure") (EApp (EVar "EPLit") (EVar "s")))))))))
(DFunDef false "effParamFor" ((PCon "TUnderscore")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "fatalAtP") (EVar "effHoleRetiredMsg")) (EVar "pos")))))
(DFunDef false "effParamFor" ((PCon "TIdent" (PVar "n"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "EPName") (EVar "n"))))))
(DFunDef false "effParamFor" ((PCon "TLBrace")) (EVar "effSetLiteralP"))
(DFunDef false "effParamFor" (PWild) (EApp (EMethodRef "deferPure") (EVar "EPTop")))
(DTypeSig false "effSetLiteralP" (TyApp (TyCon "Parser") (TyCon "EffParamTy")))
(DFunDef false "effSetLiteralP" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBrace"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "stringLitP")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "elems")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBrace"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "EPSet") (EVar "elems"))))))))))
(DTypeSig false "effHoleRetiredMsg" (TyCon "String"))
(DFunDef false "effHoleRetiredMsg" () (ELit (LString "the `_` effect parameter is not accepted; write the bare label `<FileRead>` for any authority, or name the argument that determines it, `<FileRead path>`")))
(DTypeSig false "pipeTail" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "pipeTail" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "pipeTailFor") (EVar "t")))))
(DTypeSig false "pipeTailFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "pipeTailFor" ((PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "v")) (EApp (EApp (EVar "$core.deferThen") (EVar "pipeTail")) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "v") (EVar "rest"))))))))))
(DFunDef false "pipeTailFor" (PWild) (EApp (EMethodRef "deferPure") (EListLit)))
(DTypeSig false "upperNameP" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "upperNameP" () (EApp (EVar "upperNameOr") (ELit (LString "expected an effect label"))))
(DTypeSig false "upperNameOr" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "upperNameOr" ((PVar "wanted")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "upperNameFor") (EVar "wanted")) (EVar "t")))))
(DTypeSig false "upperNameFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String")))))
(DFunDef false "upperNameFor" (PWild (PCon "TUpper" (PVar "c"))) (EApp (EVar "emit") (EVar "c")))
(DFunDef false "upperNameFor" ((PVar "wanted") PWild) (EApp (EVar "failP") (EVar "wanted")))
(DTypeSig false "typeNameWanted" (TyCon "String"))
(DFunDef false "typeNameWanted" () (ELit (LString "expected a type name, which starts with a capital letter")))
(DTypeSig false "ifaceNameWanted" (TyCon "String"))
(DFunDef false "ifaceNameWanted" () (ELit (LString "expected an interface name, which starts with a capital letter")))
(DTypeSig false "constructorWanted" (TyCon "String"))
(DFunDef false "constructorWanted" () (ELit (LString "expected a constructor, as in `data T = A | B`")))
(DTypeSig false "upperQualTail" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "upperQualTail" ((PVar "head")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EApp (EVar "upperQualFor") (EVar "head")) (EVar "t")) (EVar "t2")))))))
(DTypeSig false "upperQualFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))))
(DFunDef false "upperQualFor" ((PVar "head") (PCon "TDot") (PCon "TUpper" (PVar "n"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "qualifiedLocal") (EVar "head")) (EVar "n"))))))))
(DFunDef false "upperQualFor" ((PVar "head") PWild PWild) (EApp (EMethodRef "deferPure") (EVar "head")))
(DTypeSig false "tyArrowTail" (TyFun (TyCon "Ty") (TyApp (TyCon "Parser") (TyCon "Ty"))))
(DFunDef false "tyArrowTail" ((PVar "left")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TArrow"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "tyArrowSkipLayout") (EVar "t"))) (ELam ((PVar "indented")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "next")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "wrappedLineFollows") (EVar "next"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "right")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EDictApp "deferWhen") (EVar "indented")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "expectTok") (EVar "TDedent")))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "TyFun") (EVar "left")) (EVar "right"))))))))))))))))))
(DTypeSig false "wrappedLineFollows" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "wrappedLineFollows" ((PCon "TDedent")) (EApp (EVar "failP") (ELit (LString "expected a type after `->`; the next line is indented less than the first wrapped line of this signature, so it does not continue it: indent every wrapped line at least that far"))))
(DFunDef false "wrappedLineFollows" (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DTypeSig false "tyArrowSkipLayout" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Bool"))))
(DFunDef false "tyArrowSkipLayout" ((PCon "TNewline")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "False")))))
(DFunDef false "tyArrowSkipLayout" ((PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "True")))))
(DFunDef false "tyArrowSkipLayout" (PWild) (EApp (EMethodRef "deferPure") (EVar "False")))
(DTypeSig false "sigTy" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "sigTy" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sigTyLayout") (EVar "t"))) (ELam ((PVar "indented")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EDictApp "deferWhen") (EVar "indented")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "expectTok") (EVar "TDedent")))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "ty")))))))))))
(DTypeSig false "sigTyLayout" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Bool"))))
(DFunDef false "sigTyLayout" ((PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "True")))))
(DFunDef false "sigTyLayout" (PWild) (EApp (EMethodRef "deferPure") (EVar "False")))
(DTypeSig false "parseTyApp" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyApp" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTyAtom")) (ELam ((PVar "head")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseTyAtom"))) (ELam ((PVar "args")) (EApp (EVar "tyQualTail") (EApp (EApp (EVar "tyApplyAll") (EVar "head")) (EVar "args")))))))) (EVar "pos")))))
(DTypeSig false "tyQualTail" (TyFun (TyCon "Ty") (TyApp (TyCon "Parser") (TyCon "Ty"))))
(DFunDef false "tyQualTail" ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EApp (EVar "tyQualTailFor") (EVar "ty")) (EVar "t")) (EVar "t2")))))))
(DTypeSig false "tyQualTailFor" (TyFun (TyCon "Ty") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty"))))))
(DFunDef false "tyQualTailFor" ((PVar "ty") (PCon "TAt") (PCon "TIdent" (PVar "n"))) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "tyQualDone") (EApp (EApp (EApp (EVar "TyQual") (EVar "ty")) (EListLit (EApp (EVar "EPName") (EVar "n")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))))
(DFunDef false "tyQualTailFor" ((PVar "ty") (PCon "TAt") (PCon "TString" PWild)) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "authTermP")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "tyQualDone") (EApp (EApp (EApp (EVar "TyQual") (EVar "ty")) (EListLit (EVar "p"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))))
(DFunDef false "tyQualTailFor" ((PVar "ty") (PCon "TAt") (PCon "TLParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "qualTermP")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EVar "qualJoinTail")) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "tyQualDone") (EApp (EApp (EApp (EVar "TyQual") (EVar "ty")) (EBinOp "::" (EVar "first") (EVar "rest"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))))))))))
(DFunDef false "tyQualTailFor" ((PVar "ty") (PCon "TAt") (PCon "TUpper" PWild)) (EApp (EApp (EVar "$core.deferThen") (EVar "peek3P")) (ELam ((PVar "t3")) (EApp (EApp (EVar "tyQualLabelled") (EVar "ty")) (EVar "t3")))))
(DFunDef false "tyQualTailFor" (PWild (PCon "TAsAt") (PCon "TIdent" (PVar "n"))) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "fatalAtP") (EBinOp "++" (EBinOp "++" (ELit (LString "an authority qualifier needs a space before `@`; write `String @")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`")))) (EVar "pos")))))
(DFunDef false "tyQualTailFor" (PWild (PCon "TAsAt") (PCon "TString" (PVar "s"))) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "fatalAtP") (EBinOp "++" (EBinOp "++" (ELit (LString "an authority qualifier needs a space before `@`; write `String @\"")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "\"`")))) (EVar "pos")))))
(DFunDef false "tyQualTailFor" (PWild (PCon "TAsAt") (PCon "TLParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "fatalAtP") (ELit (LString "an authority qualifier needs a space before `@`; write `String @(...)`"))) (EVar "pos")))))
(DFunDef false "tyQualTailFor" ((PVar "ty") PWild PWild) (EApp (EMethodRef "deferPure") (EVar "ty")))
(DTypeSig false "tyQualLabelled" (TyFun (TyCon "Ty") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty")))))
(DFunDef false "tyQualLabelled" ((PVar "ty") (PCon "TString" PWild)) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "labelledTermP")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "tyQualDone") (EApp (EApp (EApp (EVar "TyQual") (EVar "ty")) (EListLit (EVar "p"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))))
(DFunDef false "tyQualLabelled" ((PVar "ty") PWild) (EApp (EMethodRef "deferPure") (EVar "ty")))
(DTypeSig false "labelledTermP" (TyApp (TyCon "Parser") (TyCon "EffParamTy")))
(DFunDef false "labelledTermP" () (EApp (EApp (EVar "$core.deferThen") (EVar "upperNameP")) (ELam ((PVar "l")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "labelledLiteralFor") (EVar "l")) (EVar "t")))))))
(DTypeSig false "labelledLiteralFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "EffParamTy")))))
(DFunDef false "labelledLiteralFor" ((PVar "l") (PCon "TString" (PVar "s"))) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EIf (EBinOp "==" (EVar "s") (ELit (LString "_"))) (EApp (EApp (EVar "fatalAtP") (EVar "effHoleRetiredMsg")) (EVar "pos")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "EPIn") (EVar "l")) (EVar "OriginUnresolved")) (EVar "s")))))))))
(DFunDef false "labelledLiteralFor" ((PVar "l") PWild) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "a label in a qualifier is followed by the pattern it reads, as in `@")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString " \"config/*\"`")))))
(DTypeSig false "qualTermP" (TyApp (TyCon "Parser") (TyCon "EffParamTy")))
(DFunDef false "qualTermP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EVar "qualTermFor") (EVar "t")) (EVar "t2")))))))
(DTypeSig false "qualTermFor" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "EffParamTy")))))
(DFunDef false "qualTermFor" ((PAs "t" (PCon "TUpper" PWild)) (PCon "TEqual")) (EApp (EApp (EVar "authTermFor") (EVar "t")) (EVar "TEqual")))
(DFunDef false "qualTermFor" ((PCon "TUpper" PWild) PWild) (EVar "labelledTermP"))
(DFunDef false "qualTermFor" ((PVar "t") (PVar "t2")) (EApp (EApp (EVar "authTermFor") (EVar "t")) (EVar "t2")))
(DTypeSig false "qualJoinTail" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "EffParamTy"))))
(DFunDef false "qualJoinTail" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "qualJoinTailFor") (EVar "t")))))
(DTypeSig false "qualJoinTailFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "EffParamTy")))))
(DFunDef false "qualJoinTailFor" ((PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "qualTermP")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "qualJoinTail")) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "p") (EVar "rest"))))))))))
(DFunDef false "qualJoinTailFor" (PWild) (EApp (EMethodRef "deferPure") (EListLit)))
(DTypeSig false "tyQualDone" (TyFun (TyCon "Ty") (TyApp (TyCon "Parser") (TyCon "Ty"))))
(DFunDef false "tyQualDone" ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "tyQualDoneFor") (EVar "ty")) (EVar "t")))))
(DTypeSig false "tyQualDoneFor" (TyFun (TyCon "Ty") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty")))))
(DFunDef false "tyQualDoneFor" (PWild (PCon "TAt")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "fatalAtP") (ELit (LString "a type takes one authority qualifier"))) (EVar "pos")))))
(DFunDef false "tyQualDoneFor" ((PVar "ty") PWild) (EApp (EMethodRef "deferPure") (EVar "ty")))
(DTypeSig false "authTermP" (TyApp (TyCon "Parser") (TyCon "EffParamTy")))
(DFunDef false "authTermP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EVar "authTermFor") (EVar "t")) (EVar "t2")))))))
(DTypeSig false "authTermFor" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "EffParamTy")))))
(DFunDef false "authTermFor" ((PCon "TUpper" PWild) (PCon "TEqual")) (EApp (EVar "productParamP") (EVar "False")))
(DFunDef false "authTermFor" ((PAs "t" (PCon "TString" PWild)) PWild) (EApp (EVar "effParamFor") (EVar "t")))
(DFunDef false "authTermFor" ((PAs "t" (PCon "TIdent" PWild)) PWild) (EApp (EVar "effParamFor") (EVar "t")))
(DFunDef false "authTermFor" ((PCon "TLBrace") PWild) (EVar "effSetLiteralP"))
(DFunDef false "authTermFor" (PWild PWild) (EApp (EVar "failP") (ELit (LString "expected an authority term: a name, a `\"pattern\"`, a `{set}` or `Axis=...` axes"))))
(DTypeSig false "authJoinTail" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "EffParamTy"))))
(DFunDef false "authJoinTail" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "authJoinTailFor") (EVar "t")))))
(DTypeSig false "authJoinTailFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "EffParamTy")))))
(DFunDef false "authJoinTailFor" ((PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "authTermP")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "authJoinTail")) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "p") (EVar "rest"))))))))))
(DFunDef false "authJoinTailFor" (PWild) (EApp (EMethodRef "deferPure") (EListLit)))
(DTypeSig false "tyApplyAll" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Ty"))))
(DFunDef false "tyApplyAll" ((PVar "head") (PList)) (EVar "head"))
(DFunDef false "tyApplyAll" ((PVar "head") (PCons (PVar "a") (PVar "rest"))) (EApp (EApp (EVar "tyApplyAll") (EApp (EApp (EVar "TyApp") (EVar "head")) (EVar "a"))) (EVar "rest")))
(DTypeSig false "parseTyAtom" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyAtom" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EApp (EVar "withDepth") (EVar "maxNestDepth")) (EApp (EVar "FailMsg") (EVar "nestTooDeepMsg"))) (EVar "parseTyAtomRaw"))) (EVar "pos")))))
(DTypeSig false "parseTyAtomRaw" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyAtomRaw" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TUpper" (PVar "c")) () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "tyConQualTail") (EVar "c"))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "tyConUnresolved") (EVar "n")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))))))))))))) (arm (PCon "TIdent" (PVar "v")) () (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek3P")) (ELam ((PVar "t3")) (EApp (EApp (EApp (EVar "tyVarFor") (EVar "v")) (EVar "t2")) (EVar "t3"))))))) (arm (PCon "TLParen") () (EVar "parseTyParen")) (arm (PCon "TLt") () (EVar "parseBareEffectAtom")) (arm (PCon "TStar") () (EVar "parseTyAuthTop")) (arm (PCon "TString" PWild) () (EVar "parseTyAuthLit")) (arm (PCon "TLBrace") () (EVar "parseTyAuthLit")) (arm PWild () (EApp (EVar "failP") (ELit (LString "expected a type"))))))))))
(DTypeSig false "parseTyAuthTop" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyAuthTop" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TStar"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "TyAuth") (EListLit (EVar "EPTop"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))
(DTypeSig false "parseTyAuthLit" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyAuthLit" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "effParamP")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "TyAuth") (EListLit (EVar "p"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))
(DTypeSig false "parseTyAuthJoin" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyCon "Ty"))))
(DFunDef false "parseTyAuthJoin" ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "authTermP")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EVar "authJoinTail")) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "TyAuth") (EBinOp "::" (EVar "first") (EVar "rest"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))))
(DTypeSig false "tyVarFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty"))))))
(DFunDef false "tyVarFor" ((PVar "m") (PCon "TDot") (PCon "TUpper" (PVar "n"))) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is not a type; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "aliasAdvice") (EVar "m")) (EVar "n")))) (ELit (LString "")))))
(DFunDef false "tyVarFor" ((PVar "v") PWild PWild) (EApp (EVar "emit") (EApp (EVar "TyVar") (EVar "v"))))
(DTypeSig false "tyConQualTail" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "tyConQualTail" ((PVar "head")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EApp (EVar "tyConQualFor") (EVar "head")) (EVar "t")) (EVar "t2")))))))
(DTypeSig false "tyConQualFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))))
(DFunDef false "tyConQualFor" ((PVar "head") (PCon "TDot") (PCon "TUpper" (PVar "n"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "qualifiedLocal") (EVar "head")) (EVar "n"))))))))
(DFunDef false "tyConQualFor" ((PVar "head") PWild PWild) (EApp (EMethodRef "deferPure") (EVar "head")))
(DTypeSig false "parseBareEffectAtom" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseBareEffectAtom" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLt"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "effectBody")) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TGt"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "mkRow") (EVar "body")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))))))))))))))))
(DTypeSig false "mkRow" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Loc") (TyCon "Ty"))))
(DFunDef false "mkRow" ((PTuple (PVar "labels") (PVar "tail")) (PVar "loc")) (EApp (EApp (EApp (EVar "TyRow") (EVar "labels")) (EVar "tail")) (EApp (EVar "Some") (EVar "loc"))))
(DTypeSig false "tyTupleOrSingle" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Ty")))
(DFunDef false "tyTupleOrSingle" ((PList (PVar "t"))) (EVar "t"))
(DFunDef false "tyTupleOrSingle" ((PVar "ts")) (EApp (EVar "TyTuple") (EVar "ts")))
(DTypeSig false "parseTyParen" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyParen" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EApp (EVar "parseTyParenAt") (EVar "s")) (EVar "t")) (EVar "t2")))))))))))
(DTypeSig false "parseTyParenAt" (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty"))))))
(DFunDef false "parseTyParenAt" ((PVar "s") (PCon "TString" PWild) PWild) (EApp (EVar "parseTyAuthJoin") (EVar "s")))
(DFunDef false "parseTyParenAt" ((PVar "s") (PCon "TLBrace") PWild) (EApp (EVar "parseTyAuthJoin") (EVar "s")))
(DFunDef false "parseTyParenAt" ((PVar "s") (PCon "TUpper" PWild) (PCon "TEqual")) (EApp (EVar "parseTyAuthJoin") (EVar "s")))
(DFunDef false "parseTyParenAt" ((PVar "s") (PVar "t") PWild) (EApp (EApp (EVar "parseTyParenBody") (EVar "s")) (EVar "t")))
(DTypeSig false "parseTyParenBody" (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty")))))
(DFunDef false "parseTyParenBody" ((PVar "s") (PCon "TComma")) (EApp (EApp (EVar "parseTupleCtorTail") (EVar "s")) (ELit (LInt 0))))
(DFunDef false "parseTyParenBody" (PWild (PCon "TRParen")) (EApp (EVar "failP") (ELit (LString "`()` is a value, not a type; its type is written `Unit`"))))
(DFunDef false "parseTyParenBody" (PWild (PCon "TIdent" PWild)) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EVar "parseTyParenIdent") (EVar "t2")))))
(DFunDef false "parseTyParenBody" (PWild PWild) (EVar "parseTyParenTuple"))
(DTypeSig false "parseTyParenIdent" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty"))))
(DFunDef false "parseTyParenIdent" ((PCon "TColon")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColon"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t1")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "binderDomainP") (EVar "t1")) (EVar "t2"))) (ELam ((PVar "d")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EVar "t")) (EVar "d"))))))))))))))))))
(DFunDef false "parseTyParenIdent" ((PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "v")) (EApp (EApp (EVar "$core.deferThen") (EVar "authJoinTail")) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "namesOrAuthJoin") (EVar "v")) (EVar "rest")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))))))
(DFunDef false "parseTyParenIdent" (PWild) (EVar "parseTyParenTuple"))
(DTypeSig false "binderDomainP" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "Option") (TyCon "EffAtomTy"))))))
(DFunDef false "binderDomainP" ((PCon "TAt") (PCon "TUpper" PWild)) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "upperNameP")) (ELam ((PVar "l")) (EApp (EApp (EVar "$core.deferThen") (EVar "patternMarkP")) (ELam ((PVar "pat")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (ELet false (PVar "atom") (EApp (EApp (EApp (EVar "effAtomAt") (EVar "l")) (EVar "EPTop")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EApp (EMethodRef "deferPure") (EApp (EVar "Some") (EVariantUpdate "EffAtomTy" (EVar "atom") ((fa "eatPattern" (EVar "pat"))))))))))))))))))))
(DFunDef false "binderDomainP" ((PCon "TAsAt") (PCon "TUpper" (PVar "l"))) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "fatalAtP") (EBinOp "++" (EBinOp "++" (ELit (LString "a binder's domain needs a space before `@`; write `String @")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "`")))) (EVar "pos")))))
(DFunDef false "binderDomainP" (PWild PWild) (EApp (EMethodRef "deferPure") (EVar "None")))
(DTypeSig false "namesOrAuthJoin" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Ty")))))
(DFunDef false "namesOrAuthJoin" ((PVar "v") (PVar "rest") (PVar "loc")) (EMatch (EApp (EApp (EVar "allNames") (EVar "rest")) (EListLit)) (arm (PCon "Some" (PVar "names")) () (EApp (EApp (EApp (EVar "TyRow") (EListLit)) (EBinOp "::" (EVar "v") (EVar "names"))) (EVar "loc"))) (arm (PCon "None") () (EApp (EApp (EVar "TyAuth") (EBinOp "::" (EApp (EVar "EPName") (EVar "v")) (EVar "rest"))) (EVar "loc")))))
(DTypeSig false "allNames" (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "allNames" ((PList) (PVar "acc")) (EApp (EVar "Some") (EApp (EVar "reverseL") (EVar "acc"))))
(DFunDef false "allNames" ((PCons (PCon "EPName" (PVar "n")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "allNames") (EVar "rest")) (EBinOp "::" (EVar "n") (EVar "acc"))))
(DFunDef false "allNames" (PWild PWild) (EVar "None"))
(DTypeSig false "parseTyParenTuple" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyParenTuple" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "parseTy")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "ts")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "optTrailingCommaTuple") (EVar "ts"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "tyTupleOrSingle") (EVar "ts")))))))))) (EVar "pos")))))
(DTypeSig false "parseTupleCtorTail" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyCon "Ty")))))
(DFunDef false "parseTupleCtorTail" ((PVar "s") (PVar "commas")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "tupleCtorTailFor") (EVar "s")) (EVar "commas")) (EVar "t")))))
(DTypeSig false "tupleCtorTailFor" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty"))))))
(DFunDef false "tupleCtorTailFor" ((PVar "s") (PVar "commas") (PCon "TComma")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "parseTupleCtorTail") (EVar "s")) (EBinOp "+" (EVar "commas") (ELit (LInt 1)))))))
(DFunDef false "tupleCtorTailFor" ((PVar "s") (PVar "commas") (PCon "TRParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "tupleCtorTyOfArity") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))) (EBinOp "+" (EVar "commas") (ELit (LInt 1)))))))))))
(DFunDef false "tupleCtorTailFor" (PWild PWild PWild) (EApp (EVar "failP") (ELit (LString "expected `,` or `)` in the tuple type constructor"))))
(DTypeSig false "tupleCtorTyOfArity" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyCon "Ty")))))
(DFunDef false "tupleCtorTyOfArity" ((PVar "loc") (PVar "n")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 2))) (EBinOp "<=" (EVar "n") (ELit (LInt 5)))) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "tyConBuiltin") (EApp (EVar "tupleCtorTyName") (EVar "n"))) (EVar "loc"))) (EApp (EVar "failP") (ELit (LString "a tuple type constructor has 2 to 5 components")))))
(DTypeSig false "tupleCtorTyName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "tupleCtorTyName" ((PLit (LInt 2))) (ELit (LString "__tuple2__")))
(DFunDef false "tupleCtorTyName" ((PLit (LInt 3))) (ELit (LString "__tuple3__")))
(DFunDef false "tupleCtorTyName" ((PLit (LInt 4))) (ELit (LString "__tuple4__")))
(DFunDef false "tupleCtorTyName" ((PLit (LInt 5))) (ELit (LString "__tuple5__")))
(DFunDef false "tupleCtorTyName" (PWild) (ELit (LString "__tuple0__")))
(DTypeSig false "parseDecl" (TyApp (TyCon "Parser") (TyCon "Decl")))
(DFunDef false "parseDecl" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TImport") () (EApp (EVar "parseImport") (EVar "False"))) (arm (PCon "TExport") () (EVar "afterExport")) (arm (PCon "TPublic") () (EVar "afterPublic")) (arm (PCon "TData") () (EApp (EVar "parseData") (EVar "VisPrivate"))) (arm (PCon "TExtern") () (EApp (EVar "parseExtern") (EVar "False"))) (arm (PCon "TProp") () (EApp (EVar "parseProp") (EVar "False"))) (arm (PCon "TTest") () (EApp (EVar "parseTest") (EVar "False"))) (arm (PCon "TBench") () (EApp (EVar "parseBench") (EVar "False"))) (arm (PCon "TEffect") () (EApp (EVar "parseEffect") (EVar "False"))) (arm (PCon "TInterface") () (EApp (EApp (EVar "parseInterface") (EVar "False")) (EVar "False"))) (arm (PCon "TImpl") () (EApp (EVar "parseImpl") (EVar "False"))) (arm (PCon "TDefault") () (EApp (EVar "afterDefault") (EVar "False"))) (arm (PCon "TType") () (EApp (EVar "parseTypeAlias") (EVar "False"))) (arm (PCon "TNewtype") () (EApp (EVar "parseNewtype") (EVar "False"))) (arm (PCon "TLet") () (EApp (EVar "parseLetGroupDecl") (EVar "False"))) (arm (PCon "TAt") () (EVar "parseAttrib")) (arm (PCon "TLParen") () (EApp (EVar "fatalP") (EApp (EVar "GenericParse") (EVar "unnamedDefinitionMsg")))) (arm PWild () (EApp (EVar "parseFunOrSig") (EVar "False")))))))
(DTypeSig false "unnamedDefinitionMsg" (TyCon "String"))
(DFunDef false "unnamedDefinitionMsg" () (ELit (LString "a top-level definition starts with its name: Medaka has no user-defined operators, and a top-level binding takes no pattern")))
(DTypeSig false "afterDefault" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "afterDefault" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDefault"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "afterDefaultFor") (EVar "pub")) (EVar "t")))))))))
(DTypeSig false "afterDefaultFor" (TyFun (TyCon "Bool") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Decl")))))
(DFunDef false "afterDefaultFor" ((PVar "pub") (PCon "TInterface")) (EApp (EApp (EVar "parseInterface") (EVar "pub")) (EVar "True")))
(DFunDef false "afterDefaultFor" (PWild (PCon "TImpl")) (EApp (EVar "failP") (EVar "defaultImplRemovedMsg")))
(DFunDef false "afterDefaultFor" (PWild PWild) (EApp (EVar "failP") (ELit (LString "expected an interface after `default`"))))
(DTypeSig false "afterExport" (TyApp (TyCon "Parser") (TyCon "Decl")))
(DFunDef false "afterExport" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TExport"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TImport") () (EApp (EVar "parseImport") (EVar "True"))) (arm (PCon "TPublic") () (EApp (EVar "failP") (ELit (LString "`public` goes before `export`: write `public export data`")))) (arm (PCon "TData") () (EApp (EVar "parseData") (EVar "VisAbstract"))) (arm (PCon "TExtern") () (EApp (EVar "parseExtern") (EVar "True"))) (arm (PCon "TProp") () (EApp (EVar "parseProp") (EVar "True"))) (arm (PCon "TTest") () (EApp (EVar "parseTest") (EVar "True"))) (arm (PCon "TBench") () (EApp (EVar "parseBench") (EVar "True"))) (arm (PCon "TEffect") () (EApp (EVar "parseEffect") (EVar "True"))) (arm (PCon "TInterface") () (EApp (EApp (EVar "parseInterface") (EVar "True")) (EVar "False"))) (arm (PCon "TImpl") () (EApp (EVar "parseImpl") (EVar "True"))) (arm (PCon "TDefault") () (EApp (EVar "afterDefault") (EVar "True"))) (arm (PCon "TType") () (EApp (EVar "parseTypeAlias") (EVar "True"))) (arm (PCon "TNewtype") () (EApp (EVar "parseNewtype") (EVar "True"))) (arm (PCon "TLet") () (EApp (EVar "parseLetGroupDecl") (EVar "True"))) (arm PWild () (EApp (EVar "parseFunOrSig") (EVar "True")))))))))))
(DTypeSig false "afterPublic" (TyApp (TyCon "Parser") (TyCon "Decl")))
(DFunDef false "afterPublic" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pubPos")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TPublic"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TExport"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "afterPublicFor") (EVar "pubPos")) (EVar "t")))))))))))))))
(DTypeSig false "afterPublicFor" (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Decl")))))
(DFunDef false "afterPublicFor" (PWild (PCon "TData")) (EApp (EVar "parseData") (EVar "VisPublic")))
(DFunDef false "afterPublicFor" ((PVar "pubPos") (PCon "TExtern")) (EApp (EApp (EVar "fatalProblemAtP") (EApp (EVar "PublicDataOnly") (EVar "True"))) (EVar "pubPos")))
(DFunDef false "afterPublicFor" ((PVar "pubPos") PWild) (EApp (EApp (EVar "fatalProblemAtP") (EApp (EVar "PublicDataOnly") (EVar "False"))) (EVar "pubPos")))
(DTypeSig false "parseFunOrSig" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseFunOrSig" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (ELet false (PVar "site") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1)))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "params")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TColon") () (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "sigTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "DTypeSig") (EVar "pub")) (EVar "name")) (EVar "ty")) (EVar "site")))))))))) (arm (PCon "TEqual") () (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBody")) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "name")) (EVar "params")) (EVar "body")) (EVar "site")) (EVar "noBinderId")))))))))) (arm (PCon "TIndent") () (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArms")) (ELam ((PVar "arms")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "guardArmsWhereOpt") (EVar "arms"))) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "name")) (EVar "params")) (EVar "body")) (EVar "site")) (EVar "noBinderId")))))))))))))) (arm (PCon "TPipe") () (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArm")) (ELam ((PVar "arm")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "name")) (EVar "params")) (EApp (EVar "EGuards") (EListLit (EVar "arm")))) (EVar "site")) (EVar "noBinderId")))))))) (arm (PCon "TIf") () (EApp (EVar "failP") (EVar "clauseGuardIf"))) (arm (PCon "TRec") () (EApp (EVar "fatalP") (EApp (EVar "reservedKeywordMsg") (ELit (LString "rec"))))) (arm (PCon "TLet") () (EApp (EVar "fatalP") (EApp (EVar "reservedKeywordMsg") (ELit (LString "let"))))) (arm PWild () (EApp (EApp (EVar "noPatternHere") (EVar "noBodyMsg")) (EVar "t"))))))))))))))))
(DTypeSig false "noBodyMsg" (TyCon "String"))
(DFunDef false "noBodyMsg" () (ELit (LString "expected `:` or `=` after the definition head; a statement goes in an indented block, as under `main =`")))
(DTypeSig false "clauseGuardIf" (TyCon "String"))
(DFunDef false "clauseGuardIf" () (ELit (LString "a clause is guarded with `|`, as in `f x | x > 0 = …`; `if` guards a `match` arm")))
(DTypeSig false "parseExtern" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseExtern" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TExtern"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "parseExternFor") (EVar "pub")) (EVar "t")))))))
(DTypeSig false "parseExternFor" (TyFun (TyCon "Bool") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Decl")))))
(DFunDef false "parseExternFor" ((PVar "pub") (PCon "TData")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TData"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "locatedUpperNameP") (EVar "typeNameWanted"))) (ELam ((PVar "named")) (ELet false (PVar "name") (EApp (EVar "fst") (EVar "named")) (ELet false (PVar "nameLoc") (EApp (EVar "snd") (EVar "named")) (EApp (EApp (EVar "$core.deferThen") (EVar "tyParamsP")) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "externDataEnd") (EVar "pub")) (EVar "name")) (EVar "ps")) (EVar "t"))) (ELam ((PVar "d")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "setDeclNameLoc") (EVar "nameLoc")) (EVar "d"))))))))))))))))
(DFunDef false "parseExternFor" ((PVar "pub") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "externName")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColon"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "u")) (EApp (EApp (EVar "$core.deferThen") (EIf (EApp (EVar "endsInBindClause") (EVar "ty")) (EApp (EVar "failP") (EVar "bindClauseLineMsg")) (EApp (EMethodRef "deferPure") (ELit LUnit)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "externBindsFor") (EVar "t")) (EVar "u"))) (ELam ((PVar "binds")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "strayBindClauseP")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "DExtern") (ERecordCreate "ExternDecl" ((fa "edPub" (EVar "pub")) (fa "edName" (EVar "name")) (fa "edTy" (EVar "ty")) (fa "edLoc" (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "e"))) (fa "edBinds" (EVar "binds")))))))))))))))))))))))))))))))
(DTypeSig false "bindClauseLineMsg" (TyCon "String"))
(DFunDef false "bindClauseLineMsg" () (ELit (LString "each `bind` clause goes on a line of its own under the signature, all at one indentation")))
(DTypeSig false "endsInBindClause" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "endsInBindClause" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "endsInBindClause") (EVar "t")))
(DFunDef false "endsInBindClause" ((PCon "TyFun" PWild (PVar "t"))) (EApp (EVar "endsInBindClause") (EVar "t")))
(DFunDef false "endsInBindClause" ((PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EBinOp "||" (EBinOp "&&" (EApp (EApp (EDictApp "any") (EVar "isFfiAtom")) (EVar "atoms")) (EApp (EVar "spineBinds") (EVar "t"))) (EApp (EVar "endsInBindClause") (EVar "t"))))
(DFunDef false "endsInBindClause" (PWild) (EVar "False"))
(DTypeSig false "isFfiAtom" (TyFun (TyCon "EffAtomTy") (TyCon "Bool")))
(DFunDef false "isFfiAtom" ((PVar "atom")) (EBinOp "==" (EFieldAccess (EVar "atom") "eatLabel") (ELit (LString "FFI"))))
(DTypeSig false "spineBinds" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "spineBinds" ((PCon "TyApp" (PCon "TyApp" (PCon "TyApp" PWild (PCon "TyVar" (PLit (LString "bind")))) (PCon "TyVar" PWild)) PWild)) (EVar "True"))
(DFunDef false "spineBinds" ((PCon "TyApp" (PVar "f") PWild)) (EApp (EVar "spineBinds") (EVar "f")))
(DFunDef false "spineBinds" (PWild) (EVar "False"))
(DTypeSig false "strayBindClauseP" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "strayBindClauseP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "u")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek3P")) (ELam ((PVar "v")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek4P")) (ELam ((PVar "end")) (EMatch (ETuple (EVar "t") (EVar "u") (EVar "v") (EVar "end")) (arm (PTuple (PCon "TIdent" (PLit (LString "bind"))) (PCon "TIdent" PWild) (PCon "TString" PWild) (POr (PCon "TNewline") (PCon "TEof"))) () (EApp (EVar "failP") (EVar "bindClauseLineMsg"))) (arm PWild () (EApp (EMethodRef "deferPure") (ELit LUnit)))))))))))))
(DTypeSig false "externBindsFor" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ExternBind"))))))
(DFunDef false "externBindsFor" ((PCon "TIndent") (PCon "TIdent" (PLit (LString "bind")))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "externBindLines")) (ELam ((PVar "binds")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "binds")))))))))
(DFunDef false "externBindsFor" (PWild PWild) (EApp (EMethodRef "deferPure") (EListLit)))
(DTypeSig false "externBindLines" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ExternBind"))))
(DFunDef false "externBindLines" () (EApp (EApp (EVar "$core.deferThen") (EVar "externBindP")) (ELam ((PVar "b")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "end")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "bindClauseEndP") (EVar "end"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EIf (EBinOp "==" (EVar "t") (EVar "TDedent")) (EApp (EMethodRef "deferPure") (EListLit)) (EVar "externBindLines"))) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "b") (EVar "rest"))))))))))))))))
(DTypeSig false "bindClauseEndP" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "bindClauseEndP" ((POr (PCon "TNewline") (PCon "TDedent") (PCon "TEof"))) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DFunDef false "bindClauseEndP" ((PCon "TIndent")) (EApp (EVar "failP") (EVar "bindClauseLineMsg")))
(DFunDef false "bindClauseEndP" (PWild) (EApp (EVar "failP") (ELit (LString "a `bind` clause ends at its symbol; remove what follows it"))))
(DTypeSig false "externBindP" (TyApp (TyCon "Parser") (TyCon "ExternBind")))
(DFunDef false "externBindP" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EIf (EBinOp "==" (EVar "t") (EApp (EVar "TIdent") (ELit (LString "bind")))) (EVar "advance") (EApp (EVar "failP") (ELit (LString "expected `bind`"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "h")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "bindHostFor") (EVar "h"))) (ELam ((PVar "host")) (EApp (EApp (EVar "$core.deferThen") (EVar "stringLitP")) (ELam ((PVar "symbol")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "e")) (EApp (EMethodRef "deferPure") (ERecordCreate "ExternBind" ((fa "ebHost" (EVar "host")) (fa "ebSymbol" (EVar "symbol")) (fa "ebLoc" (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "e")))))))))))))))))))))))
(DTypeSig false "bindHostFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "bindHostFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "bindHostFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a host after `bind`, such as `c` or `js`"))))
(DTypeSig false "externDataEnd" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn")))) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Decl")))))))
(DFunDef false "externDataEnd" (PWild PWild PWild (PCon "TEqual")) (EApp (EVar "failP") (ELit (LString "an `extern data` type has no constructors; drop the `= ...`"))))
(DFunDef false "externDataEnd" (PWild PWild PWild (PCon "TDeriving")) (EApp (EVar "failP") (ELit (LString "an `extern data` type has no constructors to derive from; drop the `deriving` clause"))))
(DFunDef false "externDataEnd" ((PVar "pub") (PVar "name") (PVar "ps") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "externDataUnresolved") (EVar "pub")) (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "ps"))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "ps")))))))
(DTypeSig false "locatedUpperNameP" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "Loc")))))
(DFunDef false "locatedUpperNameP" ((PVar "wanted")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperNameOr") (EVar "wanted"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (ETuple (EVar "name") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))))))))))))
(DTypeSig false "parseTypeAlias" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseTypeAlias" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TType"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "locatedUpperNameP") (EVar "typeNameWanted"))) (ELam ((PVar "named")) (ELet false (PVar "name") (EApp (EVar "fst") (EVar "named")) (ELet false (PVar "nameLoc") (EApp (EVar "snd") (EVar "named")) (EApp (EApp (EVar "$core.deferThen") (EVar "tyParamsP")) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "setDeclNameLoc") (EVar "nameLoc")) (EApp (EApp (EApp (EApp (EApp (EVar "dTypeAliasUnresolved") (EVar "pub")) (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "ps"))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "ps"))) (EVar "ty")))))))))))))))))))
(DTypeSig false "parseNewtype" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseNewtype" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TNewtype"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "locatedUpperNameP") (EVar "typeNameWanted"))) (ELam ((PVar "named")) (ELet false (PVar "name") (EApp (EVar "fst") (EVar "named")) (ELet false (PVar "nameLoc") (EApp (EVar "snd") (EVar "named")) (EApp (EApp (EVar "$core.deferThen") (EVar "tyParamsP")) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperNameOr") (ELit (LString "expected a constructor, as in `newtype T = T Int`")))) (ELam ((PVar "con")) (EApp (EApp (EVar "$core.deferThen") (EVar "ctorBindersP")) (ELam ((PVar "binders")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "fty")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newtypeDerives") (EVar "t"))) (ELam ((PVar "derives")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "setDeclNameLoc") (EVar "nameLoc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dNewtypeUnresolved") (EVar "pub")) (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "ps"))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "ps"))) (EVar "con")) (EVar "binders")) (EVar "fty")) (EVar "derives")))))))))))))))))))))))))))
(DTypeSig false "parseLetGroupDecl" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseLetGroupDecl" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLet"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRec"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "letRecDeclClause")) (ELam ((PVar "c")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "DLetGroup") (EVar "pub")) (EApp (EVar "coalesceClauses") (EListLit (EVar "c"))))))))))))))
(DTypeSig false "letRecDeclClause" (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc"))))
(DFunDef false "letRecDeclClause" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "pats")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBody")) (ELam ((PVar "body")) (EApp (EMethodRef "deferPure") (ETuple (EVar "name") (EVar "pats") (EVar "body") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1)))))))))))))))))))
(DTypeSig false "parseAttrib" (TyApp (TyCon "Parser") (TyCon "Decl")))
(DFunDef false "parseAttrib" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "atPos")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TAt"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "label")) (EApp (EApp (EVar "attribNamed") (EVar "atPos")) (EVar "label")))))))))
(DTypeSig false "attribNamed" (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Decl")))))
(DFunDef false "attribNamed" ((PVar "atPos") (PCon "TUpper" (PVar "l"))) (EApp (EApp (EVar "fatalAtP") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a label after `@` is followed by the pattern it reads, as in `String @")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString " \"config/*\"`, or is the domain of a binder, `(p : String @"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ")`")))) (EVar "atPos")))
(DFunDef false "attribNamed" ((PVar "atPos") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "attrArg") (EVar "atPos")) (EVar "name")) (EVar "t"))) (ELam ((PVar "attr")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseDecl")) (ELam ((PVar "inner")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "DAttrib") (EListLit (EVar "attr"))) (EVar "inner"))))))))))))))
(DTypeSig false "attrArg" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Attr"))))))
(DFunDef false "attrArg" ((PVar "atPos") (PVar "name") (PCon "TString" (PVar "msg"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EApp (EVar "mkAttr") (EVar "atPos")) (EVar "name")) (EApp (EVar "Some") (EVar "msg"))))))
(DFunDef false "attrArg" ((PVar "atPos") (PVar "name") PWild) (EApp (EApp (EApp (EVar "mkAttr") (EVar "atPos")) (EVar "name")) (EVar "None")))
(DTypeSig false "mkAttr" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Parser") (TyCon "Attr"))))))
(DFunDef false "mkAttr" (PWild (PLit (LString "deprecated")) (PVar "msg")) (EApp (EMethodRef "deferPure") (EApp (EVar "AttrDeprecated") (EVar "msg"))))
(DFunDef false "mkAttr" ((PVar "atPos") (PVar "name") (PVar "msg")) (EMatch (EApp (EVar "bareAttr") (EVar "name")) (arm (PCon "None") () (EApp (EApp (EVar "fatalAtP") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown declaration attribute `@")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`; the attributes are `@deprecated \"msg\"`, `@inline`, `@must_use` and `@noinline`")))) (EVar "atPos"))) (arm (PCon "Some" (PVar "attr")) () (EMatch (EVar "msg") (arm (PCon "None") () (EApp (EMethodRef "deferPure") (EVar "attr"))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "fatalAtP") (EBinOp "++" (EBinOp "++" (ELit (LString "`@")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes no message")))) (EVar "atPos")))))))
(DTypeSig false "bareAttr" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Attr"))))
(DFunDef false "bareAttr" ((PLit (LString "inline"))) (EApp (EVar "Some") (EVar "AttrInline")))
(DFunDef false "bareAttr" ((PLit (LString "must_use"))) (EApp (EVar "Some") (EVar "AttrMustUse")))
(DFunDef false "bareAttr" ((PLit (LString "noinline"))) (EApp (EVar "Some") (EVar "AttrNoInline")))
(DFunDef false "bareAttr" (PWild) (EVar "None"))
(DTypeSig false "externName" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "externName" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "externNameFor") (EVar "t")))))
(DTypeSig false "externNameFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "externNameFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "externNameFor" ((PCon "TUpper" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "externNameFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a name after `extern`"))))
(DTypeSig false "parseImport" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseImport" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TImport"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "importQuals")) (ELam ((PVar "quals")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "importPathFor") (EVar "quals"))) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "noExportedAlias") (EVar "pub")) (EVar "path"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "DUse") (EVar "pub")) (EVar "path")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "e")))))))))))))))))))))
(DTypeSig false "noExportedAlias" (TyFun (TyCon "Bool") (TyFun (TyCon "UsePath") (TyApp (TyCon "Parser") (TyCon "Unit")))))
(DFunDef false "noExportedAlias" ((PCon "True") (PCon "UseAlias" PWild (PVar "a"))) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "`export import ... as ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "` is not allowed; a module alias is file-local, so write `export import m` and let the importer choose its alias")))))
(DFunDef false "noExportedAlias" ((PCon "True") (PCon "UseGroup" PWild (PVar "members"))) (EApp (EVar "failIfAliasedMember") (EVar "members")))
(DFunDef false "noExportedAlias" (PWild PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DTypeSig false "failIfAliasedMember" (TyFun (TyApp (TyCon "List") (TyCon "UseMember")) (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "failIfAliasedMember" ((PList)) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DFunDef false "failIfAliasedMember" ((PCons (PVar "m") (PVar "rest"))) (EMatch (EApp (EVar "useMemberAlias") (EVar "m")) (arm (PCon "Some" (PVar "a")) () (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`export import` cannot rename `")) (EApp (EVar "$core.display") (EApp (EVar "useMemberOrigin") (EVar "m")))) (ELit (LString "` as `"))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "`; re-export it under its own name, `export import m.{"))) (EApp (EVar "$core.display") (EApp (EVar "useMemberOrigin") (EVar "m")))) (ELit (LString "}`"))))) (arm (PCon "None") () (EApp (EVar "failIfAliasedMember") (EVar "rest")))))
(DTypeSig false "importQuals" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importQuals" () (EApp (EApp (EVar "$core.deferThen") (EVar "importIdent")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EVar "importQualRest")) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "first") (EVar "rest"))))))))
(DTypeSig false "importQualRest" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importQualRest" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "importQualRestFor") (EVar "t")))))
(DTypeSig false "importQualRestFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importQualRestFor" ((PCon "TDot")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "importIdent")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "importQualRest")) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "x") (EVar "rest"))))))))))
(DFunDef false "importQualRestFor" (PWild) (EApp (EMethodRef "deferPure") (EListLit)))
(DTypeSig false "importIdent" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "importIdent" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "importIdentFor") (EVar "t")))))
(DTypeSig false "importIdentFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "importIdentFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "importIdentFor" ((PCon "TUpper" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "importIdentFor" ((PCon "TTest")) (EApp (EVar "emit") (ELit (LString "test"))))
(DFunDef false "importIdentFor" ((PCon "TData")) (EApp (EVar "emit") (ELit (LString "data"))))
(DFunDef false "importIdentFor" ((PCon "TType")) (EApp (EVar "emit") (ELit (LString "type"))))
(DFunDef false "importIdentFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a module name in the import path"))))
(DTypeSig false "importPathFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Parser") (TyCon "UsePath"))))
(DFunDef false "importPathFor" ((PVar "quals")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "importPathForT") (EVar "quals")) (EVar "t")))))
(DTypeSig false "importPathForT" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "UsePath")))))
(DFunDef false "importPathForT" ((PVar "quals") (PCon "TDotLBrace")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "importMember")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "ms")) (EApp (EApp (EVar "$core.deferThen") (EVar "optTrailingComma")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBrace"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "noTrailingAlias") (ELit (LString "a selective import")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "UseGroup") (EVar "quals")) (EVar "ms"))))))))))))))
(DFunDef false "importPathForT" ((PVar "quals") (PCon "TDotStar")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "noTrailingAlias") (ELit (LString "a wildcard import")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "UseWild") (EVar "quals"))))))))
(DFunDef false "importPathForT" ((PVar "quals") (PCon "TAs")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "aliasName")) (ELam ((PVar "a")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "UseAlias") (EVar "quals")) (EVar "a"))))))))
(DFunDef false "importPathForT" ((PVar "quals") PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "UseName") (EVar "quals"))))
(DTypeSig false "noTrailingAlias" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "noTrailingAlias" ((PVar "what")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "noTrailingAliasFor") (EVar "what")) (EVar "t")))))
(DTypeSig false "noTrailingAliasFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit")))))
(DFunDef false "noTrailingAliasFor" ((PVar "what") (PCon "TAs")) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "`as` cannot alias ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString "; write `import m as A` to alias the whole module")))))
(DFunDef false "noTrailingAliasFor" (PWild PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DTypeSig false "importMember" (TyApp (TyCon "Parser") (TyCon "UseMember")))
(DFunDef false "importMember" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "importMemberFor") (EVar "s")) (EVar "t")))))))
(DTypeSig false "importMemberFor" (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "UseMember")))))
(DFunDef false "importMemberFor" ((PVar "s") (PCon "TIdent" (PVar "x"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EApp (EVar "memberAliasOrNot") (EVar "s")) (EVar "x")) (EVar "False")))))
(DFunDef false "importMemberFor" ((PVar "s") (PCon "TUpper" (PVar "x"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "withAllOrNot") (EVar "s")) (EVar "x")))))
(DFunDef false "importMemberFor" (PWild PWild) (EApp (EVar "failP") (ELit (LString "expected an imported name"))))
(DTypeSig false "withAllOrNot" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "UseMember")))))
(DFunDef false "withAllOrNot" ((PVar "s") (PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "withAllFor") (EVar "s")) (EVar "x")) (EVar "t")))))
(DTypeSig false "withAllFor" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "UseMember"))))))
(DFunDef false "withAllFor" ((PVar "s") (PVar "x") (PCon "TLParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDotDot"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "noMemberAlias") (EVar "x"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "x")) (EVar "True")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "None"))))))))))))))))
(DFunDef false "withAllFor" ((PVar "s") (PVar "x") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "noMemberAlias") (EVar "x"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "x")) (EVar "False")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "None"))))))))))
(DTypeSig false "noMemberAlias" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "noMemberAlias" ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "noMemberAliasFor") (EVar "x")) (EVar "t")))))
(DTypeSig false "noMemberAliasFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit")))))
(DFunDef false "noMemberAliasFor" ((PVar "x") (PCon "TAs")) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` is a type or constructor and cannot be aliased; import it under its own name")))))
(DFunDef false "noMemberAliasFor" (PWild PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DTypeSig false "memberAliasOrNot" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "UseMember"))))))
(DFunDef false "memberAliasOrNot" ((PVar "s") (PVar "x") (PVar "allCtors")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "memberAliasFor") (EVar "s")) (EVar "x")) (EVar "allCtors")) (EVar "t")))))
(DTypeSig false "memberAliasFor" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "UseMember")))))))
(DFunDef false "memberAliasFor" ((PVar "s") (PVar "x") (PVar "allCtors") (PCon "TAs")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "memberAliasName")) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "x")) (EVar "allCtors")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EApp (EVar "Some") (EVar "a")))))))))))))
(DFunDef false "memberAliasFor" ((PVar "s") (PVar "x") (PVar "allCtors") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "x")) (EVar "allCtors")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "None"))))))))
(DTypeSig false "memberAliasName" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "memberAliasName" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "memberAliasNameFor") (EVar "t")))))
(DTypeSig false "memberAliasNameFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "memberAliasNameFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "memberAliasNameFor" ((PCon "TUpper" (PVar "x"))) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "a value member's alias must be lowercase; `as ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` names a type or constructor")))))
(DFunDef false "memberAliasNameFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected an alias after `as`"))))
(DTypeSig false "aliasName" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "aliasName" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "aliasNameFor") (EVar "t")))))
(DTypeSig false "aliasNameFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "aliasNameFor" ((PCon "TUpper" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "aliasNameFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "a module alias must be capitalized; `as ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` is lowercase")))))
(DFunDef false "aliasNameFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected an alias after `as`"))))
(DTypeSig false "stringLitP" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "stringLitP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "stringLitFor") (EVar "t")))))
(DTypeSig false "stringLitFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "stringLitFor" ((PCon "TString" (PVar "s"))) (EApp (EVar "emit") (EVar "s")))
(DFunDef false "stringLitFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a string literal"))))
(DTypeSig false "interpolatedNameMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "interpolatedNameMsg" ((PVar "kw")) (EBinOp "++" (EBinOp "++" (ELit (LString "a `")) (EApp (EVar "$core.display") (EVar "kw"))) (ELit (LString "` name must be a plain string literal, not an interpolated string"))))
(DTypeSig false "propNameFor" (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String")))))
(DFunDef false "propNameFor" ((PVar "propPos") (PCon "TInterpOpen" PWild)) (EApp (EApp (EVar "fatalAtP") (EApp (EVar "interpolatedNameMsg") (ELit (LString "prop")))) (EVar "propPos")))
(DFunDef false "propNameFor" (PWild (PVar "t")) (EApp (EVar "stringLitFor") (EVar "t")))
(DTypeSig false "parseProp" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseProp" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "propPos")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TProp"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "propNameFor") (EVar "propPos")) (EVar "t"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "propParam"))) (ELam ((PVar "params")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBody")) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "DProp") (EVar "pub")) (EVar "name")) (EVar "params")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "propPos")) (EBinOp "+" (EVar "propPos") (ELit (LInt 1))))) (EVar "body"))))))))))))))))))))))
(DTypeSig false "propParam" (TyApp (TyCon "Parser") (TyCon "PropParam")))
(DFunDef false "propParam" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColon"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "PropParam") (EVar "name")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EBinOp "+" (EVar "s") (ELit (LInt 1))))) (EVar "noBinderId")) (EVar "ty"))))))))))))))))))
(DTypeSig false "parseTest" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseTest" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "testPos")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TTest"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "parseTestRest") (EVar "pub")) (EVar "testPos")) (EVar "t")))))))))
(DTypeSig false "parseTestRest" (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Decl"))))))
(DFunDef false "parseTestRest" ((PVar "pub") (PVar "testPos") (PCon "TString" PWild)) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "stringLitP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBody")) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "DTest") (EVar "pub")) (EVar "name")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "testPos")) (EBinOp "+" (EVar "testPos") (ELit (LInt 1))))) (EVar "body"))))))))))))))
(DFunDef false "parseTestRest" (PWild (PVar "testPos") (PCon "TInterpOpen" PWild)) (EApp (EApp (EVar "fatalAtP") (EApp (EVar "interpolatedNameMsg") (ELit (LString "test")))) (EVar "testPos")))
(DFunDef false "parseTestRest" (PWild (PVar "testPos") PWild) (EApp (EApp (EVar "fatalProblemAtP") (EApp (EVar "ReservedKeyword") (ELit (LString "test")))) (EVar "testPos")))
(DTypeSig false "benchRemovedMsg" (TyCon "String"))
(DFunDef false "benchRemovedMsg" () (ELit (LString "`bench` has been removed; delete the declaration")))
(DTypeSig false "parseBench" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseBench" (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "benchPos")) (EApp (EApp (EVar "fatalAtP") (EVar "benchRemovedMsg")) (EVar "benchPos")))))
(DTypeSig false "parseEffect" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseEffect" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEffect"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "upperNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EVar "effDomainP")) (ELam ((PVar "dom")) (EApp (EApp (EVar "$core.deferThen") (EVar "effAxesP")) (ELam ((PVar "axes")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "effectDeclUnstamped") (EVar "pub")) (EVar "name")) (EVar "dom")) (EVar "axes")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))))))))))
(DTypeSig false "effAxesP" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "effAxesP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "effAxesFor") (EVar "t")))))
(DTypeSig false "effAxesFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "effAxesFor" ((PCon "TLParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "effAxisP")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "axes")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "axes")))))))))
(DFunDef false "effAxesFor" (PWild) (EApp (EMethodRef "deferPure") (EListLit)))
(DTypeSig false "effAxisP" (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "effAxisP" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperNameOr") (ELit (LString "expected an axis name, as in `(Host : Prefix)`")))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColon"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperNameOr") (ELit (LString "expected a domain, as in `(Host : Prefix)`")))) (ELam ((PVar "dom")) (EApp (EMethodRef "deferPure") (ETuple (EVar "name") (EVar "dom"))))))))))
(DTypeSig false "effDomainP" (TyApp (TyCon "Parser") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "effDomainP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "effDomainFor") (EVar "t")))))
(DTypeSig false "effDomainFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "effDomainFor" ((PCon "TUpper" (PVar "d"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "Some") (EVar "d"))))))
(DFunDef false "effDomainFor" (PWild) (EApp (EMethodRef "deferPure") (EVar "None")))
(DTypeSig false "parseInterface" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl")))))
(DFunDef false "parseInterface" ((PVar "pub") (PVar "isDefault")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "kw")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TInterface"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EDictApp "deferWhen") (EBinOp "==" (EVar "t") (EVar "TLParen"))) (EApp (EVar "fatalP") (EVar "ifaceConstraintsFirstMsg")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "locatedUpperNameP") (EVar "ifaceNameWanted"))) (ELam ((PVar "named")) (ELet false (PVar "name") (EApp (EVar "fst") (EVar "named")) (ELet false (PVar "nameLoc") (EApp (EVar "snd") (EVar "named")) (EApp (EApp (EVar "$core.deferThen") (EVar "tyParamsP")) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.deferThen") (EVar "ifaceSuper")) (ELam ((PVar "supers")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "ifaceBody") (EVar "kw"))) (ELam ((PVar "methods")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "setDeclNameLoc") (EVar "nameLoc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dInterfaceUnresolved") (EVar "pub")) (EVar "isDefault")) (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "ps"))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "ps"))) (EVar "supers")) (EVar "methods")))))))))))))))))))))))
(DTypeSig false "ifaceSuper" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Super"))))
(DFunDef false "ifaceSuper" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "ifaceSuperFor") (EVar "t")))))
(DTypeSig false "ifaceSuperFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Super")))))
(DFunDef false "ifaceSuperFor" ((PCon "TRequires")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "sepBy1") (EVar "ifaceSuperEntry")) (EApp (EVar "expectTok") (EVar "TComma"))))))
(DFunDef false "ifaceSuperFor" (PWild) (EApp (EMethodRef "deferPure") (EListLit)))
(DTypeSig false "ifaceSuperEntry" (TyApp (TyCon "Parser") (TyCon "Super")))
(DFunDef false "ifaceSuperEntry" () (EApp (EApp (EVar "$core.deferThen") (EVar "ifaceNameP")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "name") (PVar "loc")) () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "lowerNameP"))) (ELam ((PVar "params")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EIf (EApp (EVar "startsSuperArg") (EVar "t")) (EApp (EVar "fatalP") (EApp (EVar "superArgNotVariableMsg") (EVar "name"))) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "superUnresolved") (EVar "name")) (EVar "params")) (EApp (EVar "Some") (EVar "loc"))))))))))))))
(DTypeSig false "ifaceNameP" (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "Loc"))))
(DFunDef false "ifaceNameP" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperNameOr") (EVar "ifaceNameWanted"))) (ELam ((PVar "head")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperQualTail") (EVar "head"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (ETuple (EVar "name") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))))))))))))))
(DTypeSig false "superArgNotVariableMsg" (TyFun (TyCon "String") (TyCon "ParseDiagnosticKind")))
(DFunDef false "superArgNotVariableMsg" ((PVar "name")) (EApp (EVar "GenericParse") (EBinOp "++" (EBinOp "++" (ELit (LString "an argument of the superinterface `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` must be a type variable of the interface being declared")))))
(DTypeSig false "startsSuperArg" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "startsSuperArg" ((POr (PCon "TUpper" PWild) (PCon "TLParen") (PCon "TLBracket") (PCon "TLt"))) (EVar "True"))
(DFunDef false "startsSuperArg" (PWild) (EVar "False"))
(DTypeSig false "ifaceBody" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "IfaceMethod")))))
(DFunDef false "ifaceBody" ((PVar "kw")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "ifaceBodyFor") (EVar "kw")) (EVar "t")))))
(DTypeSig false "ifaceBodyFor" (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "IfaceMethod"))))))
(DFunDef false "ifaceBodyFor" (PWild (PCon "TWhere")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "ifaceWhereBody") (EVar "t")))))))
(DFunDef false "ifaceBodyFor" ((PVar "kw") (PVar "t")) (EIf (EApp (EVar "endsDecl") (EVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EListLit)))) (EIf (EBinOp "==" (EVar "t") (EVar "TFatArrow")) (EApp (EVar "fatalP") (EVar "ifaceConstraintsFirstMsg")) (EIf (EVar "otherwise") (EApp (EApp (EVar "fatalProblemAtP") (EVar "missingWhereIfaceMsg")) (EVar "kw")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "ifaceWhereBody" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "IfaceMethod")))))
(DFunDef false "ifaceWhereBody" ((PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "ifaceMembers")) (ELam ((PVar "ms")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "ms")))))))))))
(DFunDef false "ifaceWhereBody" ((PVar "t")) (EIf (EApp (EVar "endsDecl") (EVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EListLit)))) (EIf (EVar "otherwise") (EApp (EVar "fatalP") (EVar "sameLineWhereIfaceMsg")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "endsDecl" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "endsDecl" ((PCon "TNewline")) (EVar "True"))
(DFunDef false "endsDecl" ((PCon "TDedent")) (EVar "True"))
(DFunDef false "endsDecl" ((PCon "TEof")) (EVar "True"))
(DFunDef false "endsDecl" (PWild) (EVar "False"))
(DTypeSig false "missingWhereIfaceMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "missingWhereIfaceMsg" () (EApp (EVar "MissingWhere") (ELit (LString "interface"))))
(DTypeSig false "missingWhereImplMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "missingWhereImplMsg" () (EApp (EVar "MissingWhere") (ELit (LString "impl"))))
(DTypeSig false "sameLineWhereIfaceMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "sameLineWhereIfaceMsg" () (EApp (EVar "WhereSameLine") (ELit (LString "interface"))))
(DTypeSig false "sameLineWhereImplMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "sameLineWhereImplMsg" () (EApp (EVar "WhereSameLine") (ELit (LString "impl"))))
(DTypeSig false "ifaceMembers" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "IfaceMethod"))))
(DFunDef false "ifaceMembers" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EVar "ifaceMembersLoop"))))
(DTypeSig false "ifaceMembersLoop" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "IfaceMethod"))))
(DFunDef false "ifaceMembersLoop" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "ifaceMembersCons")) (EApp (EMethodRef "deferPure") (EListLit)))) (EVar "pos")))))
(DTypeSig false "ifaceMembersCons" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "IfaceMethod"))))
(DFunDef false "ifaceMembersCons" () (EApp (EApp (EVar "$core.deferThen") (EVar "ifaceMember")) (ELam ((PVar "m")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "ifaceMembersLoop")) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "m") (EVar "rest"))))))))))
(DTypeSig false "ifaceMember" (TyApp (TyCon "Parser") (TyCon "IfaceMethod")))
(DFunDef false "ifaceMember" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "pats")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "ifaceMemberRest") (EVar "name")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))) (EVar "pats")) (EVar "t")))))))))))))))
(DTypeSig false "lastCodePos" (TyApp (TyCon "Parser") (TyCon "Int")))
(DFunDef false "lastCodePos" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EApp (EApp (EVar "codeBefore") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos"))) (EVar "pos")))))
(DTypeSig false "codeBefore" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "codeBefore" ((PVar "toks") (PVar "pos")) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (arm (POr (PCon "TNewline") (PCon "TIndent") (PCon "TDedent")) ((GBool (EBinOp ">" (EVar "pos") (ELit (LInt 1))))) (EApp (EApp (EVar "codeBefore") (EVar "toks")) (EBinOp "-" (EVar "pos") (ELit (LInt 1))))) (arm PWild () (EBinOp "-" (EVar "pos") (ELit (LInt 1))))))
(DTypeSig false "ifaceMemberRest" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "IfaceMethod")))))))
(DFunDef false "ifaceMemberRest" ((PVar "name") (PVar "nameLoc") PWild (PCon "TColon")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "sigTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EVar "lastCodePos")) (ELam ((PVar "end")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 6))) (EVar "end"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "name")) (EVar "ty")) (EVar "None")) (EVar "nameLoc"))))))))))))
(DFunDef false "ifaceMemberRest" ((PVar "name") (PVar "nameLoc") (PVar "pats") (PVar "t")) (EIf (EApp (EVar "startsClauseBody") (EVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "implMethodRest") (EVar "name")) (EVar "pats")) (EVar "t"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "ImplMethod" PWild (PVar "ps") (PVar "body")) () (ELet false (PVar "clause") (EApp (EApp (EVar "FunClause") (EVar "ps")) (EVar "body")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "name")) (EApp (EVar "TyVar") (ELit (LString "_")))) (EApp (EVar "Some") (EApp (EVar "MethodDefault") (EListLit (EVar "clause"))))) (EVar "nameLoc")))))))) (EIf (EVar "otherwise") (EApp (EVar "failP") (ELit (LString "expected `:`, `=` or `|` after the interface member name"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "startsClauseBody" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "startsClauseBody" ((PCon "TEqual")) (EVar "True"))
(DFunDef false "startsClauseBody" ((PCon "TPipe")) (EVar "True"))
(DFunDef false "startsClauseBody" ((PCon "TIndent")) (EVar "True"))
(DFunDef false "startsClauseBody" (PWild) (EVar "False"))
(DTypeSig false "parseImpl" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseImpl" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "kw")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TImpl"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "implHead") (EVar "pub")) (EVar "kw")) (EVar "t")))))))))
(DTypeSig false "implHead" (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Decl"))))))
(DFunDef false "implHead" ((PVar "pub") (PVar "kw") (PCon "TUpper" (PVar "u"))) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperQualTail") (EVar "u"))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "implRest") (EVar "pub")) (EVar "kw")) (EVar "n"))) (ELam ((PVar "d")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "setDeclNameLoc") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "d"))))))))))))))))
(DFunDef false "implHead" (PWild PWild (PCon "TIdent" PWild)) (EApp (EVar "failP") (EVar "namedImplRemovedMsg")))
(DFunDef false "implHead" (PWild PWild (PCon "TLParen")) (EApp (EVar "fatalP") (EVar "implConstraintsFirstMsg")))
(DFunDef false "implHead" (PWild PWild PWild) (EApp (EVar "failP") (ELit (LString "expected an interface name after `impl`"))))
(DTypeSig false "implForMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "implForMsg" () (EApp (EApp (EVar "ForeignForm") (ELit (LString "the type of an `impl` follows its interface with no `for`, as in `impl Eq Point where`"))) (EVar "None")))
(DTypeSig false "implConstraintsFirstMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "implConstraintsFirstMsg" () (EApp (EVar "GenericParse") (ELit (LString "an `impl` names its interface first and states its constraints after `requires`, as in `impl Eq (Box a) requires Eq a where`"))))
(DTypeSig false "ifaceConstraintsFirstMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "ifaceConstraintsFirstMsg" () (EApp (EVar "GenericParse") (ELit (LString "an `interface` is named first and states its superinterfaces after `requires`, as in `interface Ord a requires Eq a where`"))))
(DTypeSig false "implRest" (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Decl"))))))
(DFunDef false "implRest" ((PVar "pub") (PVar "kw") (PVar "iface")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "next")) (EApp (EApp (EApp (EApp (EVar "implRestFrom") (EVar "pub")) (EVar "kw")) (EVar "iface")) (EVar "next")))))
(DTypeSig false "implRestFrom" (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Decl")))))))
(DFunDef false "implRestFrom" (PWild PWild PWild (PCon "TIdent" (PLit (LString "for")))) (EApp (EVar "fatalP") (EVar "implForMsg")))
(DFunDef false "implRestFrom" ((PVar "pub") (PVar "kw") (PVar "iface") PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseTyAtom"))) (ELam ((PVar "tyargs")) (EApp (EApp (EVar "$core.deferThen") (EVar "implRequires")) (ELam ((PVar "reqs")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "implBody") (EVar "kw"))) (ELam ((PVar "methods")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "dImplUnresolved") (EVar "pub")) (EVar "iface")) (EVar "tyargs")) (EVar "reqs")) (EVar "methods"))))))))))
(DTypeSig false "namedImplRemovedMsg" (TyCon "String"))
(DFunDef false "namedImplRemovedMsg" () (ELit (LString "named impls (`impl name of Iface`) have been removed; write a plain `impl Iface`")))
(DTypeSig false "defaultImplRemovedMsg" (TyCon "String"))
(DFunDef false "defaultImplRemovedMsg" () (ELit (LString "`default impl` has been removed; write a plain `impl`")))
(DTypeSig false "implRequires" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Require"))))
(DFunDef false "implRequires" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "implRequiresFor") (EVar "t")))))
(DTypeSig false "implRequiresFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Require")))))
(DFunDef false "implRequiresFor" ((PCon "TRequires")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "sepBy1") (EVar "implRequireEntry")) (EApp (EVar "expectTok") (EVar "TComma"))))))
(DFunDef false "implRequiresFor" (PWild) (EApp (EMethodRef "deferPure") (EListLit)))
(DTypeSig false "implRequireEntry" (TyApp (TyCon "Parser") (TyCon "Require")))
(DFunDef false "implRequireEntry" () (EApp (EApp (EVar "$core.deferThen") (EVar "ifaceNameP")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "iface") (PVar "loc")) () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseTyAtom"))) (ELam ((PVar "tys")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "requireUnresolved") (EVar "iface")) (EVar "tys")) (EApp (EVar "Some") (EVar "loc")))))))))))
(DTypeSig false "implBody" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ImplMethod")))))
(DFunDef false "implBody" ((PVar "kw")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "implBodyFor") (EVar "kw")) (EVar "t")))))
(DTypeSig false "implBodyFor" (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ImplMethod"))))))
(DFunDef false "implBodyFor" (PWild (PCon "TWhere")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "implWhereBody") (EVar "t")))))))
(DFunDef false "implBodyFor" ((PVar "kw") (PVar "t")) (EIf (EApp (EVar "endsDecl") (EVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EListLit)))) (EIf (EBinOp "==" (EVar "t") (EVar "TFatArrow")) (EApp (EVar "fatalP") (EVar "implConstraintsFirstMsg")) (EIf (EVar "otherwise") (EApp (EApp (EVar "fatalProblemAtP") (EVar "missingWhereImplMsg")) (EVar "kw")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "implWhereBody" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ImplMethod")))))
(DFunDef false "implWhereBody" ((PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "implMethods")) (ELam ((PVar "ms")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "ms")))))))))))
(DFunDef false "implWhereBody" ((PVar "t")) (EIf (EApp (EVar "endsDecl") (EVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EListLit)))) (EIf (EVar "otherwise") (EApp (EVar "fatalP") (EVar "sameLineWhereImplMsg")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "implMethods" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ImplMethod"))))
(DFunDef false "implMethods" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EVar "implMethodsLoop"))))
(DTypeSig false "implMethodsLoop" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ImplMethod"))))
(DFunDef false "implMethodsLoop" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "implMethodsCons")) (EApp (EMethodRef "deferPure") (EListLit)))) (EVar "pos")))))
(DTypeSig false "implMethodsCons" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ImplMethod"))))
(DFunDef false "implMethodsCons" () (EApp (EApp (EVar "$core.deferThen") (EVar "implMethod")) (ELam ((PVar "m")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "implMethodsLoop")) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "m") (EVar "rest"))))))))))
(DTypeSig false "implMethod" (TyApp (TyCon "Parser") (TyCon "ImplMethod")))
(DFunDef false "implMethod" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "pats")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "implMethodRest") (EVar "name")) (EVar "pats")) (EVar "t"))) (ELam ((PVar "m")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 2))) (EVar "p"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "m")))))))))))))))
(DTypeSig false "implMethodRest" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "ImplMethod"))))))
(DFunDef false "implMethodRest" ((PVar "name") (PVar "pats") (PCon "TEqual")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBody")) (ELam ((PVar "body")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "ImplMethod") (EVar "name")) (EVar "pats")) (EVar "body"))))))))
(DFunDef false "implMethodRest" ((PVar "name") (PVar "pats") (PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArms")) (ELam ((PVar "arms")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "guardArmsWhereOpt") (EVar "arms"))) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "ImplMethod") (EVar "name")) (EVar "pats")) (EVar "body"))))))))))))
(DFunDef false "implMethodRest" ((PVar "name") (PVar "pats") (PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArm")) (ELam ((PVar "arm")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "ImplMethod") (EVar "name")) (EVar "pats")) (EApp (EVar "EGuards") (EListLit (EVar "arm"))))))))
(DFunDef false "implMethodRest" (PWild PWild (PVar "t")) (EApp (EApp (EVar "noPatternHere") (ELit (LString "expected `=` or `|` after the method head"))) (EVar "t")))
(DTypeSig false "guardArmsWhereOpt" (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyApp (TyCon "Parser") (TyCon "Expr"))))
(DFunDef false "guardArmsWhereOpt" ((PVar "arms")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "ownLineWhereFor") (EApp (EVar "EGuards") (EVar "arms"))) (EVar "t")))))
(DTypeSig false "ownLineWhereFor" (TyFun (TyCon "Expr") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Expr")))))
(DFunDef false "ownLineWhereFor" ((PVar "body") (PCon "TWhere")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 5))) (EVar "p"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TIndent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseWhereBindings")) (ELam ((PVar "binds")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "ELetGroup") (EApp (EVar "coalesceClauses") (EVar "binds"))) (EVar "body"))))))))))))))))))
(DFunDef false "ownLineWhereFor" ((PVar "body") PWild) (EApp (EMethodRef "deferPure") (EVar "body")))
(DTypeSig false "parseGuardArms" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "GuardArm"))))
(DFunDef false "parseGuardArms" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EIf (EBinOp "==" (EVar "t") (EVar "TEqual")) (EApp (EVar "failP") (EVar "equalsLineMsg")) (EVar "guardArmsLoop")))))))
(DTypeSig false "equalsLineMsg" (TyCon "String"))
(DFunDef false "equalsLineMsg" () (ELit (LString "the `=` of a definition goes on the line where its parameters end; move it up, and start the body on the next line")))
(DTypeSig false "guardArmsLoop" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "GuardArm"))))
(DFunDef false "guardArmsLoop" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "guardArmsCons")) (EApp (EMethodRef "deferPure") (EListLit)))) (EVar "pos")))))
(DTypeSig false "guardArmsCons" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "GuardArm"))))
(DFunDef false "guardArmsCons" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArm")) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "guardArmsLoop")) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "a") (EVar "rest")))))))))) (EVar "pos")))))
(DTypeSig false "parseGuardArm" (TyApp (TyCon "Parser") (TyCon "GuardArm")))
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
(DTypeSig false "lowerNameP" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "lowerNameP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "lowerNameFor") (EVar "t")))))
(DTypeSig false "lowerNameFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "lowerNameFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "lowerNameFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a type parameter"))))
(DTypeSig false "tyParamsP" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn"))))))
(DFunDef false "tyParamsP" () (EApp (EVar "many") (EVar "tyParamP")))
(DTypeSig false "tyParamP" (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn")))))
(DFunDef false "tyParamP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "tyParamFor") (EVar "t")))))
(DTypeSig false "tyParamFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn"))))))
(DFunDef false "tyParamFor" ((PCon "TLParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "lowerNameP")) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColon"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "kindP")) (ELam ((PVar "k")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ETuple (EVar "n") (EApp (EVar "Some") (EVar "k")))))))))))))))
(DFunDef false "tyParamFor" ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "lowerNameFor") (EVar "t"))) (ELam ((PVar "n")) (EApp (EMethodRef "deferPure") (ETuple (EVar "n") (EVar "None"))))))
(DTypeSig false "kindP" (TyApp (TyCon "Parser") (TyCon "KindAnn")))
(DFunDef false "kindP" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "kindAtomP")) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "kindArrowRest") (EVar "a")) (EVar "t"))))))) (EVar "pos")))))
(DTypeSig false "kindArrowRest" (TyFun (TyCon "KindAnn") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "KindAnn")))))
(DFunDef false "kindArrowRest" ((PVar "a") (PCon "TArrow")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "kindP")) (ELam ((PVar "b")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "KindArrow") (EVar "a")) (EVar "b"))))))))
(DFunDef false "kindArrowRest" ((PVar "a") PWild) (EApp (EMethodRef "deferPure") (EVar "a")))
(DTypeSig false "kindAtomP" (TyApp (TyCon "Parser") (TyCon "KindAnn")))
(DFunDef false "kindAtomP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "kindAtomFor") (EVar "t")))))
(DTypeSig false "kindAtomFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "KindAnn"))))
(DFunDef false "kindAtomFor" ((PCon "TUpper" (PVar "c"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "Type"))) (EApp (EVar "kindAtomEmit") (EVar "KindType")) (EIf (EBinOp "==" (EVar "c") (ELit (LString "Effect"))) (EApp (EVar "kindAtomEmit") (EVar "KindEffect")) (EIf (EBinOp "==" (EVar "c") (ELit (LString "Authority"))) (EVar "kindAuthorityP") (EIf (EVar "otherwise") (EApp (EVar "failP") (EVar "kindExpectedMsg")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DFunDef false "kindAtomFor" ((PCon "TLParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "kindP")) (ELam ((PVar "k")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "k")))))))))
(DFunDef false "kindAtomFor" (PWild) (EApp (EVar "failP") (EVar "kindExpectedMsg")))
(DTypeSig false "kindExpectedMsg" (TyCon "String"))
(DFunDef false "kindExpectedMsg" () (ELit (LString "expected a kind: `Type`, `Effect`, `Authority <Label>` or an arrow between them")))
(DTypeSig false "kindAuthorityP" (TyApp (TyCon "Parser") (TyCon "KindAnn")))
(DFunDef false "kindAuthorityP" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "upperNameP")) (ELam ((PVar "l")) (EApp (EApp (EVar "$core.deferThen") (EVar "patternMarkP")) (ELam ((PVar "pat")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "kindAuthorityUnstamped") (EVar "l")) (EVar "pat")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))))))
(DTypeSig false "patternMarkP" (TyApp (TyCon "Parser") (TyCon "Bool")))
(DFunDef false "patternMarkP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "patternMarkFor") (EVar "t")))))
(DTypeSig false "patternMarkFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Bool"))))
(DFunDef false "patternMarkFor" ((PCon "TStar")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "True")))))
(DFunDef false "patternMarkFor" (PWild) (EApp (EMethodRef "deferPure") (EVar "False")))
(DTypeSig false "kindAtomEmit" (TyFun (TyCon "KindAnn") (TyApp (TyCon "Parser") (TyCon "KindAnn"))))
(DFunDef false "kindAtomEmit" ((PVar "k")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "k")))))
(DTypeSig false "parseData" (TyFun (TyCon "DataVis") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseData" ((PVar "vis")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TData"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "locatedUpperNameP") (EVar "typeNameWanted"))) (ELam ((PVar "named")) (ELet false (PVar "name") (EApp (EVar "fst") (EVar "named")) (ELet false (PVar "nameLoc") (EApp (EVar "snd") (EVar "named")) (EApp (EApp (EVar "$core.deferThen") (EVar "tyParamsP")) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "dataBody") (EVar "name"))) (ELam ((PVar "bodyAndDerives")) (ELet false (PVar "variants") (EApp (EVar "fst") (EVar "bodyAndDerives")) (ELet false (PVar "blockDerives") (EApp (EVar "snd") (EVar "bodyAndDerives")) (EApp (EApp (EVar "$core.deferThen") (EVar "derivingClause")) (ELam ((PVar "outerDerives")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "setDeclNameLoc") (EVar "nameLoc")) (EApp (EApp (EVar "setDataCtorLocs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "pcLoc"))) (EVar "variants"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dDataUnresolved") (EVar "vis")) (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "ps"))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "ps"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "pcVariant"))) (EVar "variants"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "pcBinders"))) (EVar "variants"))) (EApp (EApp (EVar "combineDerives") (EVar "blockDerives")) (EVar "outerDerives")))))))))))))))))))))))
(DTypeSig false "combineDerives" (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyApp (TyCon "List") (TyCon "DeriveRef")))))
(DFunDef false "combineDerives" ((PList) (PVar "outer")) (EVar "outer"))
(DFunDef false "combineDerives" ((PVar "block") PWild) (EVar "block"))
(DTypeSig false "dataBody" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyTuple (TyApp (TyCon "List") (TyCon "ParsedCtor")) (TyApp (TyCon "List") (TyCon "DeriveRef"))))))
(DFunDef false "dataBody" ((PVar "tyName")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "dataBodyFor") (EVar "tyName")) (EVar "t")))))
(DTypeSig false "dataBodyFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyApp (TyCon "List") (TyCon "ParsedCtor")) (TyApp (TyCon "List") (TyCon "DeriveRef")))))))
(DFunDef false "dataBodyFor" ((PVar "tyName") (PCon "TEqual")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "dataAfterEq") (EVar "tyName")) (EVar "t")))))))
(DFunDef false "dataBodyFor" ((PVar "tyName") (PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TEqual"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "dataVariantsN") (EVar "tyName"))) (ELam ((PVar "vs")) (EApp (EApp (EVar "$core.deferThen") (EVar "derivingClause")) (ELam ((PVar "derives")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ETuple (EVar "vs") (EVar "derives"))))))))))))))))
(DFunDef false "dataBodyFor" (PWild PWild) (EApp (EMethodRef "deferPure") (ETuple (EListLit) (EListLit))))
(DTypeSig false "dataAfterEq" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyApp (TyCon "List") (TyCon "ParsedCtor")) (TyApp (TyCon "List") (TyCon "DeriveRef")))))))
(DFunDef false "dataAfterEq" ((PVar "tyName") (PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "optPipe")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "dataVariantsN") (EVar "tyName"))) (ELam ((PVar "vs")) (EApp (EApp (EVar "$core.deferThen") (EVar "derivingClause")) (ELam ((PVar "derives")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ETuple (EVar "vs") (EVar "derives"))))))))))))))))))
(DFunDef false "dataAfterEq" ((PVar "tyName") PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "dataVariantsN") (EVar "tyName"))) (ELam ((PVar "vs")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "inlineTrailingDerives") (EVar "t"))) (ELam ((PVar "derives")) (EApp (EMethodRef "deferPure") (ETuple (EVar "vs") (EVar "derives"))))))))))
(DTypeSig false "newtypeDerives" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DeriveRef")))))
(DFunDef false "newtypeDerives" ((PCon "TIndent")) (EApp (EVar "inlineTrailingDerives") (EVar "TIndent")))
(DFunDef false "newtypeDerives" (PWild) (EVar "derivingClause"))
(DTypeSig false "inlineTrailingDerives" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DeriveRef")))))
(DFunDef false "inlineTrailingDerives" ((PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "derivingClause")) (ELam ((PVar "derives")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "derives")))))))))))
(DFunDef false "inlineTrailingDerives" (PWild) (EApp (EMethodRef "deferPure") (EListLit)))
(DTypeSig false "optPipe" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "optPipe" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "optPipeFor") (EVar "t")))))
(DTypeSig false "optPipeFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "optPipeFor" ((PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))))
(DFunDef false "optPipeFor" (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DTypeAlias false "CtorBinders" () (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))))
(DData Private "ParsedCtor" () ((variant "ParsedCtor" (ConNamed (field "pcVariant" (TyCon "Variant")) (field "pcBinders" (TyCon "CtorBinders")) (field "pcLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DTypeSig false "dataVariantsN" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ParsedCtor")))))
(DFunDef false "dataVariantsN" ((PVar "tyName")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "dataVariantsNFor") (EVar "tyName")) (EVar "t")))))
(DTypeSig false "dataVariantsNFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ParsedCtor"))))))
(DFunDef false "dataVariantsNFor" ((PVar "tyName") (PCon "TLBrace")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseNamedFields")) (ELam ((PVar "fields")) (EApp (EMethodRef "deferPure") (EListLit (ERecordCreate "ParsedCtor" ((fa "pcVariant" (EApp (EApp (EVar "Variant") (EVar "tyName")) (EApp (EApp (EVar "ConNamed") (EVar "fields")) (EVar "True")))) (fa "pcBinders" (EListLit)) (fa "pcLoc" (EVar "None")))))))))
(DFunDef false "dataVariantsNFor" (PWild PWild) (EVar "dataVariants"))
(DTypeSig false "dataVariants" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ParsedCtor"))))
(DFunDef false "dataVariants" () (EApp (EApp (EVar "$core.deferThen") (EVar "parseVariant")) (ELam ((PVar "v")) (EApp (EApp (EVar "$core.deferThen") (EVar "variantsRest")) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "v") (EVar "rest"))))))))
(DTypeSig false "variantsRest" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ParsedCtor"))))
(DFunDef false "variantsRest" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "variantsRestFor") (EVar "t")))))))
(DTypeSig false "variantsRestFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "ParsedCtor")))))
(DFunDef false "variantsRestFor" ((PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseVariant")) (ELam ((PVar "v")) (EApp (EApp (EVar "$core.deferThen") (EVar "variantsRest")) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "v") (EVar "rest"))))))))))
(DFunDef false "variantsRestFor" (PWild) (EApp (EMethodRef "deferPure") (EListLit)))
(DTypeSig false "parseVariant" (TyApp (TyCon "Parser") (TyCon "ParsedCtor")))
(DFunDef false "parseVariant" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "locatedUpperNameP") (EVar "constructorWanted"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "name") (PVar "loc")) () (EApp (EApp (EVar "$core.deferThen") (EVar "ctorBindersP")) (ELam ((PVar "binders")) (EApp (EApp (EVar "$core.deferThen") (EVar "parsePayload")) (ELam ((PVar "payload")) (EApp (EMethodRef "deferPure") (ERecordCreate "ParsedCtor" ((fa "pcVariant" (EApp (EApp (EVar "Variant") (EVar "name")) (EVar "payload"))) (fa "pcBinders" (EVar "binders")) (fa "pcLoc" (EApp (EVar "Some") (EVar "loc")))))))))))))))
(DTypeSig false "ctorBindersP" (TyApp (TyCon "Parser") (TyCon "CtorBinders")))
(DFunDef false "ctorBindersP" () (EApp (EVar "many") (EVar "ctorBinderP")))
(DTypeSig false "ctorBinderP" (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "KindAnn"))))
(DFunDef false "ctorBinderP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EVar "ctorBinderFor") (EVar "t")) (EVar "t2")))))))
(DTypeSig false "ctorBinderFor" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "KindAnn"))))))
(DFunDef false "ctorBinderFor" ((PCon "TLParen") (PCon "TIdent" PWild)) (EApp (EApp (EVar "$core.deferThen") (EVar "peek3P")) (ELam ((PVar "t3")) (EApp (EVar "ctorBinderColon") (EVar "t3")))))
(DFunDef false "ctorBinderFor" (PWild PWild) (EApp (EVar "failP") (ELit (LString "expected a constructor binder"))))
(DTypeSig false "ctorBinderColon" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "KindAnn")))))
(DFunDef false "ctorBinderColon" ((PCon "TColon")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "lowerNameP")) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColon"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "kindP")) (ELam ((PVar "k")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EApp (EVar "ctorBinderKind") (EVar "n")) (EVar "k")))))))))))))
(DFunDef false "ctorBinderColon" (PWild) (EApp (EVar "failP") (ELit (LString "expected a constructor binder"))))
(DTypeSig false "ctorBinderKind" (TyFun (TyCon "String") (TyFun (TyCon "KindAnn") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "KindAnn"))))))
(DFunDef false "ctorBinderKind" ((PVar "n") (PAs "k" (PCon "KindAuthority" PWild PWild PWild PWild))) (EApp (EMethodRef "deferPure") (ETuple (EVar "n") (EVar "k"))))
(DFunDef false "ctorBinderKind" ((PVar "n") (PVar "k")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "fatalAtP") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a constructor may bind only an `Authority` existential, not `(")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "kindAnnSource") (EVar "k")))) (ELit (LString ")`; declare `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` on the type's head instead")))) (EVar "pos")))))
(DTypeSig false "parsePayload" (TyApp (TyCon "Parser") (TyCon "ConPayload")))
(DFunDef false "parsePayload" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "payloadFor") (EVar "t")))))
(DTypeSig false "payloadFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "ConPayload"))))
(DFunDef false "payloadFor" ((PCon "TLBrace")) (EVar "parseNamedPayload"))
(DFunDef false "payloadFor" (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseTyAtom"))) (ELam ((PVar "tys")) (EApp (EMethodRef "deferPure") (EApp (EVar "ConPos") (EVar "tys"))))))
(DTypeSig false "parseNamedPayload" (TyApp (TyCon "Parser") (TyCon "ConPayload")))
(DFunDef false "parseNamedPayload" () (EApp (EApp (EVar "$core.deferThen") (EVar "parseNamedFields")) (ELam ((PVar "fields")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "ConNamed") (EVar "fields")) (EVar "False"))))))
(DTypeSig false "parseNamedFields" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Field"))))
(DFunDef false "parseNamedFields" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLBrace"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "parseField")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "fields")) (EApp (EApp (EVar "$core.deferThen") (EVar "optTrailingComma")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBrace"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "fields")))))))))))
(DTypeSig false "parseField" (TyApp (TyCon "Parser") (TyCon "Field")))
(DFunDef false "parseField" () (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColon"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "t")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "Field") (EVar "name")) (EVar "t"))))))))))
(DTypeSig false "derivingClause" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DeriveRef"))))
(DFunDef false "derivingClause" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "derivingFor") (EVar "t")))))))
(DTypeSig false "derivingFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "DeriveRef")))))
(DFunDef false "derivingFor" ((PCon "TDeriving")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "derivedNameP")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "names")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "names")))))))))))
(DFunDef false "derivingFor" (PWild) (EApp (EMethodRef "deferPure") (EListLit)))
(DTypeSig false "derivedNameP" (TyApp (TyCon "Parser") (TyCon "DeriveRef")))
(DFunDef false "derivedNameP" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperNameOr") (ELit (LString "expected an interface name, as in `deriving (Eq)`")))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "DeriveRef") (EVar "n")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))
(DTypeSig false "parseBody" (TyApp (TyCon "Parser") (TyCon "Expr")))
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
(DTypeSig false "parseWhereBindings" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc")))))
(DFunDef false "parseWhereBindings" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EVar "whereBindingsLoop"))))
(DTypeSig false "whereBindingsLoop" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc")))))
(DFunDef false "whereBindingsLoop" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "whereBindingsCons")) (EApp (EMethodRef "deferPure") (EListLit)))) (EVar "pos")))))
(DTypeSig false "whereBindingsCons" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc")))))
(DFunDef false "whereBindingsCons" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseWhereBinding")) (ELam ((PVar "b")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "whereBindingsLoop")) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "b") (EVar "rest")))))))))) (EVar "pos")))))
(DTypeSig false "parseWhereBinding" (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc"))))
(DFunDef false "parseWhereBinding" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "pats")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "whereBindRest") (EVar "name")) (EVar "pats")) (EVar "t"))) (ELam ((PVar "b")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recordUnitStart") (ELit (LInt 3))) (EVar "p"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "withBindSite") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "p")) (EBinOp "+" (EVar "p") (ELit (LInt 1))))) (EVar "b"))))))))))))))))))
(DTypeSig false "withBindSite" (TyFun (TyCon "Loc") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc")))))
(DFunDef false "withBindSite" ((PVar "site") (PTuple (PVar "name") (PVar "pats") (PVar "body"))) (ETuple (EVar "name") (EVar "pats") (EVar "body") (EVar "site")))
(DTypeSig false "whereBindRest" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))
(DFunDef false "whereBindRest" ((PVar "name") (PList) (PCon "TColon")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.deferThen") (EVar "localTypeEquals")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseRhsExpr")) (ELam ((PVar "body")) (EApp (EMethodRef "deferPure") (ETuple (EVar "name") (EListLit) (EApp (EApp (EVar "EAnnot") (EVar "body")) (EVar "ty")))))))))))))
(DFunDef false "whereBindRest" ((PVar "name") (PVar "pats") (PCon "TEqual")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseBody")) (ELam ((PVar "body")) (EApp (EMethodRef "deferPure") (ETuple (EVar "name") (EVar "pats") (EVar "body"))))))))
(DFunDef false "whereBindRest" ((PVar "name") (PVar "pats") (PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArms")) (ELam ((PVar "arms")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "guardArmsWhereOpt") (EVar "arms"))) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDedent"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ETuple (EVar "name") (EVar "pats") (EVar "body"))))))))))))
(DFunDef false "whereBindRest" ((PVar "name") (PVar "pats") (PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseGuardArm")) (ELam ((PVar "arm")) (EApp (EMethodRef "deferPure") (ETuple (EVar "name") (EVar "pats") (EApp (EVar "EGuards") (EListLit (EVar "arm"))))))))
(DFunDef false "whereBindRest" (PWild PWild (PCon "TIf")) (EApp (EVar "failP") (EVar "clauseGuardIf")))
(DFunDef false "whereBindRest" (PWild PWild (PCon "TRec")) (EApp (EVar "fatalP") (EApp (EVar "reservedKeywordMsg") (ELit (LString "rec")))))
(DFunDef false "whereBindRest" (PWild PWild (PCon "TLet")) (EApp (EVar "fatalP") (EApp (EVar "reservedKeywordMsg") (ELit (LString "let")))))
(DFunDef false "whereBindRest" (PWild PWild (PVar "t")) (EApp (EApp (EVar "noPatternHere") (ELit (LString "expected a body for the `where` binding"))) (EVar "t")))
(DTypeSig false "coalesceClauses" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "coalesceClauses" ((PList)) (EListLit))
(DFunDef false "coalesceClauses" ((PCons (PTuple (PVar "name") (PVar "ps") (PVar "b") (PVar "site")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "coalesceGo") (EVar "name")) (EVar "site")) (EListLit (EApp (EApp (EVar "FunClause") (EVar "ps")) (EVar "b")))) (EVar "rest")))
(DTypeSig false "coalesceGo" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "LetBind")))))))
(DFunDef false "coalesceGo" ((PVar "name") (PVar "site") (PVar "acc") (PList)) (EListLit (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "name")) (EApp (EVar "reverseL") (EVar "acc"))) (EVar "site")) (EVar "noBinderId"))))
(DFunDef false "coalesceGo" ((PVar "name") (PVar "site") (PVar "acc") (PCons (PTuple (PVar "n") (PVar "ps") (PVar "b") (PVar "nsite")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "coalesceStep") (EVar "name")) (EVar "site")) (EVar "acc")) (EVar "n")) (EVar "ps")) (EVar "b")) (EVar "nsite")) (EVar "rest")))
(DTypeSig false "coalesceStep" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "LetBind")))))))))))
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
(DTypeSig false "skipNoise" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "skipNoise" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "skipNoiseFor") (EVar "t")))))
(DTypeSig false "skipNoiseFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "skipNoiseFor" ((PCon "TNewline")) (EVar "afterNoise"))
(DFunDef false "skipNoiseFor" ((PCon "TIndent")) (EVar "afterNoise"))
(DFunDef false "skipNoiseFor" ((PCon "TDedent")) (EVar "afterNoise"))
(DFunDef false "skipNoiseFor" (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DTypeSig false "afterNoise" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "afterNoise" () (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EVar "skipNoise"))))
(DTypeSig false "inDeclColumn" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "inDeclColumn" ((PVar "first")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EIf (EBinOp "<=" (EApp (EApp (EVar "tokenColumn") (EVar "ctx")) (EVar "pos")) (EApp (EApp (EVar "tokenColumn") (EVar "ctx")) (EVar "first"))) (EApp (EApp (EVar "POk") (ELit LUnit)) (EVar "pos")) (EApp (EApp (EVar "PErr") (EApp (EVar "FailMsg") (EApp (EVar "unexpectedTokenMsg") (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos"))))) (EVar "pos"))))))
(DTypeSig false "tokenColumn" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "tokenColumn" ((PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "offs") (EApp (EVar "contextOffsets") (EVar "ctx"))) (DoExpr (EIf (EBinOp "<" (EVar "pos") (EApp (EVar "arrayLength") (EVar "offs"))) (EBlock (DoLet false false (PVar "off") (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "pos")) (EVar "offs")))) (DoLet false false (PVar "starts") (EApp (EVar "contextLineStarts") (EVar "ctx"))) (DoExpr (EBinOp "-" (EVar "off") (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "lineStartIndex") (EVar "starts")) (EVar "off"))) (EVar "starts"))))) (ELit (LInt 0))))))
(DTypeSig false "declThenNoise" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "declThenNoise" ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "inDeclColumn") (EVar "first"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseDecl")) (ELam ((PVar "d")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNoise")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "d")))))))))
(DTypeSig false "parseProgram" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "parseProgram" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNoise")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "first")) (EApp (EVar "many") (EApp (EVar "declThenNoise") (EVar "first"))))))))
(DTypeSig false "declWithSpan" (TyApp (TyCon "Parser") (TyTuple (TyCon "Decl") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "declWithSpan" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "parseDecl")) (ELam ((PVar "d")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "e")) (EApp (EMethodRef "deferPure") (ETuple (EVar "d") (EVar "s") (EVar "e"))))))))))
(DTypeSig false "spanDeclThenNoise" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyTuple (TyCon "Decl") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "spanDeclThenNoise" ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "inDeclColumn") (EVar "first"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "declWithSpan")) (ELam ((PVar "ds")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNoise")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "ds")))))))))
(DTypeSig false "programWithSpans" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "programWithSpans" () (EApp (EApp (EVar "$core.deferThen") (EVar "skipNoise")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "first")) (EApp (EVar "many") (EApp (EVar "spanDeclThenNoise") (EVar "first"))))))))
(DTypeSig true "parseWithPositions" (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))
(DFunDef false "parseWithPositions" ((PVar "src")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "parse error"))) (EApp (EVar "parseWithPositionsOpt") (EVar "src"))))
(DTypeSig true "parseWithPositionsLocated" (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))
(DFunDef false "parseWithPositionsLocated" ((PVar "src")) (EApp (EVar "parseWithPositions") (EVar "src")))
(DTypeSig true "parseWithPositionsOpt" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))
(DFunDef false "parseWithPositionsOpt" ((PVar "src")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "parse.positions")))) (DoExpr (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "tokList") (PVar "offPairList")) () (EApp (EApp (EApp (EVar "parseWithPositionsOptPairs") (EVar "src")) (EVar "tokList")) (EVar "offPairList")))))))
(DTypeSig true "parseWithPositionsOptPairs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))
(DFunDef false "parseWithPositionsOptPairs" ((PVar "src") (PVar "tokList") (PVar "offPairList")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "parsed")) (ETuple (EApp (EVar "parsedDecls") (EVar "parsed")) (EApp (EVar "parsedPositions") (EVar "parsed"))))) (EApp (EApp (EApp (EVar "parseSourceSyntaxPairs") (EVar "src")) (EVar "tokList")) (EVar "offPairList"))))
(DTypeSig true "parseSourceSyntaxPairs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "ParsedSource"))))))
(DFunDef false "parseSourceSyntaxPairs" ((PVar "src") (PVar "tokList") (PVar "offPairList")) (EBlock (DoLet false false (PVar "ctx") (EApp (EApp (EApp (EApp (EVar "newParseContextWith") (EVar "LocatedSyntax")) (EVar "src")) (EApp (EVar "arrayFromList") (EVar "tokList"))) (EApp (EVar "arrayFromList") (EVar "offPairList")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "programWithSpans")) (ELit (LInt 0))) (arm (PCon "POk" (PVar "spans") (PVar "pos")) ((GBool (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EApp (EVar "contextTokens") (EVar "ctx"))) (EVar "pos"))))) (EApp (EVar "Some") (EApp (EApp (EVar "publishSource") (EVar "ctx")) (EVar "spans")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "publishSource" (TyFun (TyCon "ParseContext") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Int") (TyCon "Int"))) (TyCon "ParsedSource"))))
(DFunDef false "publishSource" ((PVar "ctx") (PVar "spans")) (EBlock (DoLet false false (PTuple (PVar "commas") (PVar "units")) (EApp (EVar "contextCues") (EVar "ctx"))) (DoExpr (EApp (EApp (EApp (EVar "makeParsedSource") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "d") (PVar "_s") (PVar "_e"))) (EVar "d"))) (EVar "spans"))) (EApp (EApp (EApp (EApp (EVar "positionsFromSpans") (EApp (EVar "contextLineStarts") (EVar "ctx"))) (EApp (EVar "contextTokens") (EVar "ctx"))) (EApp (EVar "contextOffsets") (EVar "ctx"))) (EVar "spans"))) (EApp (EApp (EVar "makeParseMetadata") (EVar "commas")) (EVar "units"))))))
(DTypeSig true "parseSource" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseDiagnostic")) (TyCon "ParsedSource"))))
(DFunDef false "parseSource" ((PVar "src")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EApp (EApp (EApp (EVar "parseSourcePairs") (EVar "src")) (EVar "toks")) (EVar "pairs")))))
(DTypeSig true "parseSourcePairs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Result") (TyCon "ParseDiagnostic")) (TyCon "ParsedSource"))))))
(DFunDef false "parseSourcePairs" ((PVar "src") (PVar "tokList") (PVar "offPairs")) (EApp (EApp (EApp (EApp (EVar "parseSourcePairsWithIndex") (EVar "src")) (EVar "tokList")) (EVar "offPairs")) (ELam ((PLit LUnit)) (EApp (EVar "indexSource") (EVar "src")))))
(DTypeSig true "parseSourcePairsWithIndex" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyApp (TyApp (TyCon "Result") (TyCon "ParseDiagnostic")) (TyCon "ParsedSource")))))))
(DFunDef false "parseSourcePairsWithIndex" ((PVar "src") (PVar "tokList") (PVar "offPairs") (PVar "index")) (EBlock (DoLet false false (PVar "toks") (EApp (EVar "arrayFromList") (EVar "tokList"))) (DoLet false false (PVar "offs") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "offPairs")))) (DoLet false true (PVar "ends") (ELam ((PLit LUnit)) (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "offPairs"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "prescanErrorWithEnds") (EVar "src")) (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "parseErrorDiagnostic") (EVar "e")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ctx") (EApp (EApp (EApp (EVar "newParseContext") (EVar "src")) (EVar "toks")) (EApp (EVar "arrayFromList") (EVar "offPairs")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "programWithSpans")) (ELit (LInt 0))) (arm (PCon "POk" (PVar "spans") (PVar "pos")) ((GBool (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))))) (EApp (EVar "Ok") (EApp (EApp (EVar "publishSource") (EVar "ctx")) (EVar "spans")))) (arm (PCon "POk" PWild (PVar "pos")) () (EApp (EVar "Err") (EApp (EVar "parseErrorDiagnostic") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "deepenLeftover") (EVar "ctx")) (EVar "src")) (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EApp (EVar "stringLength") (EVar "src"))) (EVar "pos"))))) (arm (PCon "PErr" (PVar "f") (PVar "pos")) () (EBlock (DoLet false false (PTuple (PVar "said") (PVar "at")) (EApp (EApp (EApp (EVar "reportedFailure") (EVar "ctx")) (EVar "f")) (EVar "pos"))) (DoExpr (EApp (EVar "Err") (EApp (EVar "parseErrorDiagnostic") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkLocated") (EVar "src")) (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EApp (EVar "failProblem") (EVar "said"))) (EVar "at"))))))) (arm (PCon "PFatal" (PVar "f") (PVar "pos")) () (EBlock (DoLet false false (PTuple (PVar "said") (PVar "at")) (EApp (EApp (EApp (EVar "reportedFatal") (EVar "ctx")) (EVar "f")) (EVar "pos"))) (DoExpr (EApp (EVar "Err") (EApp (EVar "parseErrorDiagnostic") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkLocated") (EVar "src")) (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EApp (EVar "failProblem") (EVar "said"))) (EVar "at")))))))))))))))
(DTypeSig true "parseDeclAt" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyCon "Decl")))))
(DFunDef false "parseDeclAt" ((PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "saved") (EApp (EVar "mark") (EVar "ctx"))) (DoExpr (EApp (EVar "forgetDiscarded") (EVar "ctx"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseDecl")) (EVar "pos")) (arm (PAs "r" (PCon "POk" PWild PWild)) () (EVar "r")) (arm (PVar "r") () (EBlock (DoExpr (EApp (EVar "rewind") (EVar "saved"))) (DoExpr (EVar "r"))))))))
(DTypeSig false "resultDecls" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "PR") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "resultDecls" (PWild (PCon "PErr" PWild PWild)) (EApp (EVar "panic") (ELit (LString "parse error"))))
(DFunDef false "resultDecls" (PWild (PCon "PFatal" PWild PWild)) (EApp (EVar "panic") (ELit (LString "parse error"))))
(DFunDef false "resultDecls" ((PVar "toks") (PCon "POk" (PVar "ds") (PVar "pos"))) (EIf (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))) (EVar "ds") (EIf (EVar "otherwise") (EApp (EVar "panic") (ELit (LString "parse error"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "parse" ((PVar "src")) (EBlock (DoLet false false (PVar "toks") (EApp (EVar "arrayFromList") (EApp (EVar "tokenize") (EVar "src")))) (DoExpr (EMatch (EApp (EApp (EVar "firstLexError") (EVar "toks")) (ELit (LInt 0))) (arm (PCon "Some" (PTuple PWild (PVar "kind"))) () (EApp (EVar "panic") (EApp (EVar "renderParseProblem") (EVar "kind")))) (arm (PCon "None") () (EApp (EApp (EVar "resultDecls") (EVar "toks")) (EApp (EApp (EApp (EVar "runP") (EVar "parseProgram")) (EVar "toks")) (ELit (LInt 0)))))))))
(DTypeSig true "parseLocated" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "parseLocated" ((PVar "src")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "tokList") (PVar "offPairs")) () (EBlock (DoLet false false (PVar "toks") (EApp (EVar "arrayFromList") (EVar "tokList"))) (DoLet false false (PVar "ctx") (EApp (EApp (EApp (EApp (EVar "newParseContextWith") (EVar "LocatedSyntax")) (EVar "src")) (EVar "toks")) (EApp (EVar "arrayFromList") (EVar "offPairs")))) (DoExpr (EApp (EApp (EVar "resultDecls") (EVar "toks")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseProgram")) (ELit (LInt 0)))))))))
(DTypeSig false "resultDeclsResult" (TyFun (TyCon "ParseContext") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Array") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "PR") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))))))
(DFunDef false "resultDeclsResult" ((PVar "ctx") (PVar "src") (PVar "index") (PVar "toks") (PVar "offs") (PVar "ends") PWild (PCon "PErr" (PVar "f") (PVar "pos"))) (EBlock (DoLet false false (PTuple (PVar "said") (PVar "at")) (EApp (EApp (EApp (EVar "reportedFailure") (EVar "ctx")) (EVar "f")) (EVar "pos"))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkLocated") (EVar "src")) (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EApp (EVar "failProblem") (EVar "said"))) (EVar "at"))))))
(DFunDef false "resultDeclsResult" ((PVar "ctx") (PVar "src") (PVar "index") (PVar "toks") (PVar "offs") (PVar "ends") PWild (PCon "PFatal" (PVar "f") (PVar "pos"))) (EBlock (DoLet false false (PTuple (PVar "said") (PVar "at")) (EApp (EApp (EApp (EVar "reportedFatal") (EVar "ctx")) (EVar "f")) (EVar "pos"))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkLocated") (EVar "src")) (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EApp (EVar "failProblem") (EVar "said"))) (EVar "at"))))))
(DFunDef false "resultDeclsResult" ((PVar "ctx") (PVar "src") (PVar "index") (PVar "toks") (PVar "offs") (PVar "ends") (PVar "srcLen") (PCon "POk" (PVar "ds") (PVar "pos"))) (EIf (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))) (EApp (EVar "Ok") (EVar "ds")) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "deepenLeftover") (EVar "ctx")) (EVar "src")) (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EApp (EVar "ends") (ELit LUnit))) (EVar "srcLen")) (EVar "pos"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "deepenLeftover" (TyFun (TyCon "ParseContext") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "ParseError"))))))))))
(DFunDef false "deepenLeftover" ((PVar "ctx") (PVar "src") (PVar "index") (PVar "toks") (PVar "offs") (PVar "ends") (PVar "srcLen") (PVar "pos")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "discardedBeyond") (EVar "ctx")) (EVar "pos"))) (DoLet false false (PVar "saved") (EApp (EVar "mark") (EVar "ctx"))) (DoExpr (EApp (EVar "forgetDiscarded") (EVar "ctx"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseDecl")) (EVar "pos"))) (DoExpr (EApp (EVar "rewind") (EVar "saved"))) (DoLet false true (PVar "located") (ELam ((PTuple (PVar "f") (PVar "at"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkLocated") (EVar "src")) (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (EApp (EVar "failProblem") (EVar "f"))) (EVar "at")))) (DoLet false true (PVar "leftover") (ELam (PWild) (EMatch (EVar "before") (arm (PCon "Some" (PVar "found")) () (EApp (EVar "located") (EVar "found"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkLocated") (EVar "src")) (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (EApp (EVar "GenericParse") (EApp (EApp (EApp (EApp (EApp (EVar "unexpectedLeftoverMsg") (EVar "src")) (EVar "toks")) (EVar "offs")) (EVar "srcLen")) (EVar "pos")))) (EVar "pos")))))) (DoExpr (EMatch (EVar "result") (arm (PCon "PFatal" (PVar "f") (PVar "pos2")) () (EApp (EVar "located") (EApp (EApp (EApp (EVar "reportedFatal") (EVar "ctx")) (EVar "f")) (EVar "pos2")))) (arm (PCon "PErr" (PVar "f") (PVar "pos2")) () (EBlock (DoLet false false (PVar "deepest") (EApp (EApp (EApp (EVar "reportedFailure") (EVar "ctx")) (EVar "f")) (EVar "pos2"))) (DoLet false false (PVar "further") (EMatch (EVar "before") (arm (PCon "Some" (PVar "found")) () (EBinOp ">" (EApp (EVar "snd") (EVar "found")) (EApp (EVar "snd") (EVar "deepest")))) (arm (PCon "None") () (EVar "False")))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "snd") (EVar "deepest")) (EVar "pos")) (EApp (EVar "not") (EVar "further"))) (EApp (EVar "located") (EVar "deepest")) (EApp (EVar "leftover") (ELit LUnit)))))) (arm (PCon "POk" PWild PWild) () (EApp (EVar "leftover") (ELit LUnit)))))))
(DTypeSig false "mkLocated" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "ParseDiagnosticKind") (TyFun (TyCon "Int") (TyCon "ParseError")))))))))
(DFunDef false "mkLocated" ((PVar "src") (PVar "index") (PVar "toks") (PVar "offs") (PVar "ends") (PVar "kind") (PVar "pos")) (EBlock (DoLet false false (PVar "srcLen") (EApp (EVar "stringLength") (EVar "src"))) (DoExpr (EMatch (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "rawStringEndedEarly") (EVar "src")) (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (ELam ((PLit LUnit)) (EVar "ends"))) (EApp (EApp (EApp (EApp (EVar "rawLiteralAfterDot") (EVar "src")) (EVar "toks")) (EVar "offs")) (EVar "pos"))) (arm (PTuple (PCon "Some" (PVar "early")) PWild) () (EApp (EVar "ParseError") (EVar "early"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "lit"))) () (EApp (EVar "ParseError") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (EVar "srcLen")) (EVar "RawStringAfterDot")) (EVar "lit")))) (arm (PTuple (PCon "None") (PCon "None")) () (EBlock (DoLet false false (PTuple (PVar "at") (PVar "said")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "pos") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "leadingColonKind") (EVar "src")) (EVar "toks")) (EVar "offs")) (EVar "srcLen")) (EVar "kind")) (EVar "pos")))) (EApp (EApp (EApp (EApp (EVar "foreignSyntax") (EVar "toks")) (EVar "offs")) (EVar "pos")) (EVar "kind")))) (DoExpr (EApp (EVar "ParseError") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (EVar "srcLen")) (EVar "said")) (EVar "at"))))))))))
(DTypeSig false "leadingColonKind" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "ParseDiagnosticKind") (TyFun (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))))
(DFunDef false "leadingColonKind" ((PVar "src") (PVar "toks") (PVar "offs") (PVar "srcLen") (PCon "GenericParse" (PVar "base")) (PVar "pos")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (EVar "TColon")) (EApp (EVar "isSome") (EApp (EApp (EVar "leadingIndentAt") (EVar "src")) (EApp (EApp (EApp (EApp (EVar "locateOffset") (EVar "toks")) (EVar "offs")) (EVar "srcLen")) (EVar "pos"))))) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString "f"))) (EApp (EApp (EVar "nameBefore") (EVar "toks")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))))) (DoExpr (EApp (EVar "GenericParse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "; a line cannot start with `:`, so put it at the end of the previous line, as in `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " :` then the indented type")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "leadingColonKind" (PWild PWild PWild PWild (PVar "kind") PWild) (EVar "kind"))
(DTypeSig false "nameBefore" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nameBefore" ((PVar "toks") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TIdent" (PVar "n")) () (EApp (EVar "Some") (EVar "n"))) (arm (PCon "TNewline") () (EApp (EApp (EVar "nameBefore") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (arm (PCon "TIndent") () (EApp (EApp (EVar "nameBefore") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (arm (PCon "TDedent") () (EApp (EApp (EVar "nameBefore") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "leadingIndentAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "leadingIndentAt" ((PVar "src") (PVar "offset")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "src"))) (DoLet false false (PVar "lineStart") (EApp (EApp (EVar "leadingIndentLineStart") (EVar "chars")) (EBinOp "-" (EVar "offset") (ELit (LInt 1))))) (DoExpr (EIf (EApp (EApp (EApp (EVar "leadingIndentAllBlank") (EVar "chars")) (EVar "lineStart")) (EVar "offset")) (EApp (EVar "Some") (EBinOp "-" (EVar "offset") (EVar "lineStart"))) (EVar "None")))))
(DTypeSig false "leadingIndentLineStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "leadingIndentLineStart" ((PVar "chars") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (ELit (LInt 0)) (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")) (ELit (LChar "\n"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")) (ELit (LChar "\r")))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EApp (EVar "leadingIndentLineStart") (EVar "chars")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "leadingIndentAllBlank" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "leadingIndentAllBlank" ((PVar "chars") (PVar "i0") (PVar "limit")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "limit")) (EVar "True") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")) (arm (PLit (LChar " ")) () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm (PLit (LChar "\t")) () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm PWild () (EVar "False"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "unexpectedLeftoverMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))))
(DFunDef false "unexpectedLeftoverMsg" ((PVar "src") (PVar "toks") (PVar "offs") (PVar "srcLen") (PVar "pos")) (EBlock (DoLet false false (PVar "base") (EApp (EVar "unexpectedTokenMsg") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")))) (DoLet false false (PVar "offset") (EApp (EApp (EApp (EApp (EVar "locateOffset") (EVar "toks")) (EVar "offs")) (EVar "srcLen")) (EVar "pos"))) (DoExpr (EMatch (EApp (EApp (EVar "leadingIndentAt") (EVar "src")) (EVar "offset")) (arm (PCon "Some" (PVar "col")) ((GBool (EBinOp ">" (EVar "col") (ELit (LInt 0))))) (EApp (EApp (EApp (EVar "leadingIndentMsg") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))) (EVar "base")) (EVar "col"))) (arm PWild () (EVar "base"))))))
(DTypeSig false "leadingIndentMsg" (TyFun (TyCon "Token") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "leadingIndentMsg" ((PCon "TArrow") (PVar "base") (PVar "_col")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "; a line cannot start with `->`, so put it at the end of the previous line, as in `f : Int ->` then an indented `Int`"))))
(DFunDef false "leadingIndentMsg" (PWild (PVar "base") (PVar "col")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "; this line is indented to column "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString ", which matches no enclosing block"))))
(DTypeSig false "firstLexError" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "firstLexError" ((PVar "toks") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TLexError" (PVar "msg")) () (EApp (EVar "Some") (ETuple (EVar "i") (EVar "msg")))) (arm PWild () (EApp (EApp (EVar "firstLexError") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "parseResult" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "parseResult" ((PVar "src")) (EApp (EApp (EApp (EVar "parseLexed") (EVar "UnlocatedChecked")) (EVar "src")) (EApp (EVar "lexSource") (EVar "src"))))
(DTypeSig true "parseResultPairs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "parseResultPairs" ((PVar "src") (PVar "tokList") (PVar "offPairs")) (EApp (EApp (EApp (EApp (EVar "parseResultWith") (EVar "UnlocatedChecked")) (EVar "src")) (EVar "tokList")) (EVar "offPairs")))
(DTypeSig true "parseLocatedResult" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "parseLocatedResult" ((PVar "src")) (EApp (EApp (EApp (EVar "parseLexed") (EVar "LocatedChecked")) (EVar "src")) (EApp (EVar "lexSource") (EVar "src"))))
(DTypeSig true "prescanError" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "ParseError"))))))))
(DFunDef false "prescanError" ((PVar "src") (PVar "index") (PVar "toks") (PVar "offs") (PVar "ends")) (EApp (EApp (EApp (EApp (EApp (EVar "prescanErrorWithEnds") (EVar "src")) (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (ELam ((PLit LUnit)) (EVar "ends"))))
(DTypeSig false "prescanErrorWithEnds" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Array") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "ParseError"))))))))
(DFunDef false "prescanErrorWithEnds" ((PVar "src") (PVar "index") (PVar "toks") (PVar "offs") (PVar "ends")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "parse.prescan")))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "ParseError")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prescanDiagnostic") (EVar "src")) (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (EApp (EVar "stringLength") (EVar "src")))))))
(DTypeSig true "prescanErrorPairs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "ParseError"))))))
(DFunDef false "prescanErrorPairs" ((PVar "src") (PVar "tokList") (PVar "offPairs")) (EApp (EApp (EApp (EApp (EVar "prescanErrorPairsWithIndex") (EVar "src")) (EVar "tokList")) (EVar "offPairs")) (ELam ((PLit LUnit)) (EApp (EVar "indexSource") (EVar "src")))))
(DTypeSig true "prescanErrorPairsWithIndex" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyFun (TyCon "Unit") (TyCon "SourceIndex")) (TyApp (TyCon "Option") (TyCon "ParseError")))))))
(DFunDef false "prescanErrorPairsWithIndex" ((PVar "src") (PVar "tokList") (PVar "offPairs") (PVar "index")) (EApp (EApp (EApp (EApp (EApp (EVar "prescanErrorWithEnds") (EVar "src")) (EMethodRef "index")) (EApp (EVar "arrayFromList") (EVar "tokList"))) (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "offPairs")))) (ELam ((PLit LUnit)) (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "offPairs"))))))
(DTypeSig false "parseResultWith" (TyFun (TyCon "ParseMode") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "parseResultWith" ((PVar "mode") (PVar "src") (PVar "tokList") (PVar "offList")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseResultOver") (EVar "mode")) (EVar "src")) (EApp (EVar "lineStartsOf") (EVar "src"))) (EApp (EVar "arrayFromList") (EVar "tokList"))) (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "offList")))) (EApp (EVar "arrayFromList") (EVar "offList"))))
(DTypeSig false "parseLexed" (TyFun (TyCon "ParseMode") (TyFun (TyCon "String") (TyFun (TyCon "LexedSource") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "parseLexed" ((PVar "mode") (PVar "src") (PVar "lexed")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseResultOver") (EVar "mode")) (EVar "src")) (EApp (EVar "lineStartsOfChars") (EFieldAccess (EVar "lexed") "lexChars"))) (EFieldAccess (EVar "lexed") "lexTokens")) (EFieldAccess (EVar "lexed") "lexStarts")) (EFieldAccess (EVar "lexed") "lexSpans")))
(DTypeSig false "parseResultOver" (TyFun (TyCon "ParseMode") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))))
(DFunDef false "parseResultOver" ((PVar "mode") (PVar "src") (PVar "lineStarts") (PVar "toks") (PVar "offs") (PVar "spans")) (EBlock (DoLet false true (PVar "ends") (ELam ((PLit LUnit)) (EApp (EApp (EVar "arrayMakeWith") (EApp (EVar "arrayLength") (EVar "spans"))) (ELam ((PVar "i")) (EApp (EVar "snd") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "spans"))))))) (DoLet false true (PVar "index") (ELam ((PLit LUnit)) (EApp (EVar "indexSource") (EVar "src")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "prescanErrorWithEnds") (EVar "src")) (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ctx") (EApp (EApp (EApp (EApp (EApp (EVar "newParseContextLines") (EVar "mode")) (EVar "src")) (EVar "lineStarts")) (EVar "toks")) (EVar "spans"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "resultDeclsResult") (EVar "ctx")) (EVar "src")) (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (EApp (EVar "stringLength") (EVar "src"))) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseProgram")) (ELit (LInt 0)))))))))))
