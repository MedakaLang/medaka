# META
source_lines=740
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/parse_patterns.mdk - the grammar of patterns, and the reading
-- of an expression already parsed as the pattern it turned out to be.

import frontend.parse_engine.{
  PR(..), PFail(..), ParserE(..), Parser, ParseContext, runPWith, contextTokens,
  contextP, getPos, peekTok, peekP, peek2P, advance, emit, expectTok, failP,
  fatalP, orElse as parseOrElse, orElseFrom, orElseFromMissed, many, sepBy1,
  locOfSpan, withDepth
}
import frontend.parse_diagnostic.{ParseDiagnosticKind(..)}
import frontend.ast.{
  unplaced, holdsPlace, writtenLoc, placedPat, TyConOrigin(..), noBinderId,
  negateLiteral, Lit(..), Pat(..), RecPatField(..), FieldAssign(..),
  Section(..), Expr(..), Loc(..)
}
import frontend.lexer.{Token(..)}
import support.util.{reverseL}
import frontend.parse_names.{
  identNameP, optTrailingComma, optTrailingCommaTuple, isCtorName, maxNestDepth,
  nestTooDeepMsg, upperQualTail
}

-- A lambda's parameters read as patterns.  A constructor name takes the atoms
-- after it as its arguments, as `exprToParams` divides an application.
export
lamParamPats : Parser (List Pat)
lamParamPats = defer
  first <- parsePat
  rest <- many parseParamPat
  deferPure (first :: rest)

-- convert a lambda LHS expression to a parameter-pattern list (mirrors the
-- reference expr_to_pats): a bare EApp spine is a multi-arg lambda (one pattern
-- per spine element), unless its head is a constructor name, which makes it a
-- single constructor pattern; anything else, an application in parentheses
-- included, is a single pattern.
export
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

export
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

export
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

-- Peel transparent ELoc wrappers to expose the underlying expr shape.  Mirrors
-- parser.mly's local strip (used before expr_to_pat/section detection): the
-- binding-LHS→pattern conversions and section recovery match on the raw node
-- kind, so they must see through the ELoc the atom level now puts on leaves.
export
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
export
stripLoc1 : Expr -> Expr
stripLoc1 (ELoc _ e) = e
stripLoc1 e = e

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

export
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

-- `parseOrElse asForm plain` for an [asForm] that opens with `identNameP` and
-- `expectTok TAsAt` and changes nothing before them.  Unless an identifier and
-- `@` are next it fails at one of the two, and [plain] is run without it.
export
asAtOrElse : Parser a -> Parser a -> ParseContext -> Int -> PR a
asAtOrElse asForm plain ctx pos =
  let toks = contextTokens ctx
  match peekTok toks pos
    TIdent _ => match peekTok toks (pos + 1)
      TAsAt => runPWith ctx (parseOrElse asForm plain) pos
      next => orElseFromMissed next TAsAt plain ctx pos
    _ => orElseFrom plain ctx pos

-- A parameter list or a pattern stopped by [t], where [expected] was due.
export
noPatternHere : String -> Token -> Parser a
noPatternHere _ TLBrace = failP recordParamMsg
noPatternHere expected _ = failP expected

export
recordParamMsg : String
recordParamMsg =
  "a record pattern names its constructor, in parentheses when it is a parameter: `f (Point { x, y }) = …`"

-- A match-arm pattern: alternatives `p | q | ...` joined by a bare `|`.  A `|`
-- followed by something that is not a pattern ending the alternative (`=>`,
-- `if`, another `|`) is the Haskell guard habit (`pat | cond => ...`) and
-- keeps the targeted `if` message; it is committed (`barSteer`) so the steer
-- survives `armsLoop`'s backtracking (#591).
export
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
export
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

-- The spelling of a keyword that stands where a pattern or an identifier is wanted,
-- or None for any other token.  No keyword starts a pattern, so the parse is refused
-- there with the reserved name; None keeps the failure recoverable, which is how
-- `many parseParamPat` and a list pattern end.
--
-- `let`, `if`, `then`, `else` and `rec` answer None: `if` follows a match arm's
-- pattern as its guard and `rec` follows `let`, so a fatal answer would refuse
-- `pat if cond => body` and `let rec go = ...`.  They are reserved all the same, and
-- the prescan (`parse_hints.prescanLineStart`) reports one that is bound.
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

export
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
export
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
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_engine") ((mem "PR" true) (mem "PFail" true) (mem "ParserE" true) (mem "Parser" false) (mem "ParseContext" false) (mem "runPWith" false) (mem "contextTokens" false) (mem "contextP" false) (mem "getPos" false) (mem "peekTok" false) (mem "peekP" false) (mem "peek2P" false) (mem "advance" false) (mem "emit" false) (mem "expectTok" false) (mem "failP" false) (mem "fatalP" false) (mem "orElse" false "parseOrElse") (mem "orElseFrom" false) (mem "orElseFromMissed" false) (mem "many" false) (mem "sepBy1" false) (mem "locOfSpan" false) (mem "withDepth" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnosticKind" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "unplaced" false) (mem "holdsPlace" false) (mem "writtenLoc" false) (mem "placedPat" false) (mem "TyConOrigin" true) (mem "noBinderId" false) (mem "negateLiteral" false) (mem "Lit" true) (mem "Pat" true) (mem "RecPatField" true) (mem "FieldAssign" true) (mem "Section" true) (mem "Expr" true) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("frontend" "parse_names") ((mem "identNameP" false) (mem "optTrailingComma" false) (mem "optTrailingCommaTuple" false) (mem "isCtorName" false) (mem "maxNestDepth" false) (mem "nestTooDeepMsg" false) (mem "upperQualTail" false))))
(DTypeSig true "lamParamPats" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "lamParamPats" () (EApp (EApp (EVar "$core.deferThen") (EVar "parsePat")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "first") (EVar "rest"))))))))
(DTypeSig true "exprToParams" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))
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
(DTypeSig true "exprToPat" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Pat"))))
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
(DTypeSig false "nameAtStart" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "nameAtStart" ((PVar "name") (PAs "loc" (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild))) (EMatch (EApp (EVar "writtenLoc") (EVar "loc")) (arm (PCon "None") () (EVar "loc")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "col")) (EVar "line")) (EBinOp "+" (EVar "col") (EApp (EVar "stringLength") (EVar "name")))))))
(DTypeSig false "setLitToPat" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))) (TyApp (TyCon "Option") (TyCon "Pat")))))
(DFunDef false "setLitToPat" ((PVar "c") (PCon "Some" (PVar "ns"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "OriginUnresolved")) (EApp (EApp (EVar "map") (EVar "punField")) (EVar "ns"))) (EVar "False"))))
(DFunDef false "setLitToPat" (PWild PWild) (EVar "None"))
(DTypeSig false "punLabels" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "punLabels" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "punLabels" ((PCons (PVar "e") (PVar "es"))) (EMatch (ETuple (EApp (EVar "punLabel") (EVar "e")) (EApp (EVar "punLabels") (EVar "es"))) (arm (PTuple (PCon "Some" (PVar "x")) (PCon "Some" (PVar "xs"))) () (EApp (EVar "Some") (EBinOp "::" (EVar "x") (EVar "xs")))) (arm PWild () (EVar "None"))))
(DTypeSig true "punLabel" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc")))))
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
(DTypeSig true "stripLoc" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "stripLoc" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "stripLoc") (EVar "e")))
(DFunDef false "stripLoc" ((PVar "e")) (EVar "e"))
(DTypeSig true "stripLoc1" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "stripLoc1" ((PCon "ELoc" PWild (PVar "e"))) (EVar "e"))
(DFunDef false "stripLoc1" ((PVar "e")) (EVar "e"))
(DTypeSig false "intMinLit" (TyCon "Int"))
(DFunDef false "intMinLit" () (EBinOp "-" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 4611686018427387903))) (ELit (LInt 1))))
(DTypeSig true "isIntMinLit" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isIntMinLit" ((PVar "n")) (EBinOp "==" (EVar "n") (EVar "intMinLit")))
(DTypeSig false "intLitTooBigMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "intLitTooBigMsg" () (EVar "PositiveIntOverflow"))
(DTypeSig false "widePatMsg" (TyFun (TyCon "String") (TyCon "ParseDiagnosticKind")))
(DFunDef false "widePatMsg" ((PVar "lx")) (EApp (EVar "WidePattern") (EVar "lx")))
(DTypeSig true "asAtOrElse" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyVar "a")))))))
(DFunDef false "asAtOrElse" ((PVar "asForm") (PVar "plain") (PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "toks") (EApp (EVar "contextTokens") (EVar "ctx"))) (DoExpr (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (arm (PCon "TIdent" PWild) () (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (arm (PCon "TAsAt") () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "asForm")) (EVar "plain"))) (EVar "pos"))) (arm (PVar "next") () (EApp (EApp (EApp (EApp (EApp (EVar "orElseFromMissed") (EVar "next")) (EVar "TAsAt")) (EVar "plain")) (EVar "ctx")) (EVar "pos"))))) (arm PWild () (EApp (EApp (EApp (EVar "orElseFrom") (EVar "plain")) (EVar "ctx")) (EVar "pos")))))))
(DTypeSig true "noPatternHere" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyVar "a")))))
(DFunDef false "noPatternHere" (PWild (PCon "TLBrace")) (EApp (EVar "failP") (EVar "recordParamMsg")))
(DFunDef false "noPatternHere" ((PVar "expected") PWild) (EApp (EVar "failP") (EVar "expected")))
(DTypeSig true "recordParamMsg" (TyCon "String"))
(DFunDef false "recordParamMsg" () (ELit (LString "a record pattern names its constructor, in parentheses when it is a parameter: `f (Point { x, y }) = …`")))
(DTypeSig true "parseArmPat" (TyApp (TyCon "Parser") (TyCon "Pat")))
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
(DTypeSig true "parsePat" (TyApp (TyCon "Parser") (TyCon "Pat")))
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
(DTypeSig true "reservedKeywordMsg" (TyFun (TyCon "String") (TyCon "ParseDiagnosticKind")))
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
(DTypeSig true "parseParamPat" (TyApp (TyCon "Parser") (TyCon "Pat")))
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
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_engine") ((mem "PR" true) (mem "PFail" true) (mem "ParserE" true) (mem "Parser" false) (mem "ParseContext" false) (mem "runPWith" false) (mem "contextTokens" false) (mem "contextP" false) (mem "getPos" false) (mem "peekTok" false) (mem "peekP" false) (mem "peek2P" false) (mem "advance" false) (mem "emit" false) (mem "expectTok" false) (mem "failP" false) (mem "fatalP" false) (mem "orElse" false "parseOrElse") (mem "orElseFrom" false) (mem "orElseFromMissed" false) (mem "many" false) (mem "sepBy1" false) (mem "locOfSpan" false) (mem "withDepth" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnosticKind" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "unplaced" false) (mem "holdsPlace" false) (mem "writtenLoc" false) (mem "placedPat" false) (mem "TyConOrigin" true) (mem "noBinderId" false) (mem "negateLiteral" false) (mem "Lit" true) (mem "Pat" true) (mem "RecPatField" true) (mem "FieldAssign" true) (mem "Section" true) (mem "Expr" true) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("frontend" "parse_names") ((mem "identNameP" false) (mem "optTrailingComma" false) (mem "optTrailingCommaTuple" false) (mem "isCtorName" false) (mem "maxNestDepth" false) (mem "nestTooDeepMsg" false) (mem "upperQualTail" false))))
(DTypeSig true "lamParamPats" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "lamParamPats" () (EApp (EApp (EVar "$core.deferThen") (EVar "parsePat")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "parseParamPat"))) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "first") (EVar "rest"))))))))
(DTypeSig true "exprToParams" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Pat")))))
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
(DTypeSig true "exprToPat" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Pat"))))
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
(DTypeSig false "nameAtStart" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "nameAtStart" ((PVar "name") (PAs "loc" (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild))) (EMatch (EApp (EVar "writtenLoc") (EVar "loc")) (arm (PCon "None") () (EVar "loc")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "col")) (EVar "line")) (EBinOp "+" (EVar "col") (EApp (EVar "stringLength") (EVar "name")))))))
(DTypeSig false "setLitToPat" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))) (TyApp (TyCon "Option") (TyCon "Pat")))))
(DFunDef false "setLitToPat" ((PVar "c") (PCon "Some" (PVar "ns"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "OriginUnresolved")) (EApp (EApp (EMethodRef "map") (EVar "punField")) (EVar "ns"))) (EVar "False"))))
(DFunDef false "setLitToPat" (PWild PWild) (EVar "None"))
(DTypeSig false "punLabels" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "punLabels" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "punLabels" ((PCons (PVar "e") (PVar "es"))) (EMatch (ETuple (EApp (EVar "punLabel") (EVar "e")) (EApp (EVar "punLabels") (EVar "es"))) (arm (PTuple (PCon "Some" (PVar "x")) (PCon "Some" (PVar "xs"))) () (EApp (EVar "Some") (EBinOp "::" (EVar "x") (EVar "xs")))) (arm PWild () (EVar "None"))))
(DTypeSig true "punLabel" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc")))))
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
(DTypeSig true "stripLoc" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "stripLoc" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "stripLoc") (EVar "e")))
(DFunDef false "stripLoc" ((PVar "e")) (EVar "e"))
(DTypeSig true "stripLoc1" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "stripLoc1" ((PCon "ELoc" PWild (PVar "e"))) (EVar "e"))
(DFunDef false "stripLoc1" ((PVar "e")) (EVar "e"))
(DTypeSig false "intMinLit" (TyCon "Int"))
(DFunDef false "intMinLit" () (EBinOp "-" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 4611686018427387903))) (ELit (LInt 1))))
(DTypeSig true "isIntMinLit" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isIntMinLit" ((PVar "n")) (EBinOp "==" (EVar "n") (EVar "intMinLit")))
(DTypeSig false "intLitTooBigMsg" (TyCon "ParseDiagnosticKind"))
(DFunDef false "intLitTooBigMsg" () (EVar "PositiveIntOverflow"))
(DTypeSig false "widePatMsg" (TyFun (TyCon "String") (TyCon "ParseDiagnosticKind")))
(DFunDef false "widePatMsg" ((PVar "lx")) (EApp (EVar "WidePattern") (EVar "lx")))
(DTypeSig true "asAtOrElse" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "PR") (TyVar "a")))))))
(DFunDef false "asAtOrElse" ((PVar "asForm") (PVar "plain") (PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "toks") (EApp (EVar "contextTokens") (EVar "ctx"))) (DoExpr (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (arm (PCon "TIdent" PWild) () (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (arm (PCon "TAsAt") () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EVar "parseOrElse") (EVar "asForm")) (EVar "plain"))) (EVar "pos"))) (arm (PVar "next") () (EApp (EApp (EApp (EApp (EApp (EVar "orElseFromMissed") (EVar "next")) (EVar "TAsAt")) (EVar "plain")) (EVar "ctx")) (EVar "pos"))))) (arm PWild () (EApp (EApp (EApp (EVar "orElseFrom") (EVar "plain")) (EVar "ctx")) (EVar "pos")))))))
(DTypeSig true "noPatternHere" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyVar "a")))))
(DFunDef false "noPatternHere" (PWild (PCon "TLBrace")) (EApp (EVar "failP") (EVar "recordParamMsg")))
(DFunDef false "noPatternHere" ((PVar "expected") PWild) (EApp (EVar "failP") (EVar "expected")))
(DTypeSig true "recordParamMsg" (TyCon "String"))
(DFunDef false "recordParamMsg" () (ELit (LString "a record pattern names its constructor, in parentheses when it is a parameter: `f (Point { x, y }) = …`")))
(DTypeSig true "parseArmPat" (TyApp (TyCon "Parser") (TyCon "Pat")))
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
(DTypeSig true "parsePat" (TyApp (TyCon "Parser") (TyCon "Pat")))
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
(DTypeSig true "reservedKeywordMsg" (TyFun (TyCon "String") (TyCon "ParseDiagnosticKind")))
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
(DTypeSig true "parseParamPat" (TyApp (TyCon "Parser") (TyCon "Pat")))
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
