# META
source_lines=988
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/parse_types.mdk - the grammar of types: written types and
-- signatures, effect rows and authorities, type parameters and kinds.

import frontend.parse_foreign.{unitTypeMsg}
import frontend.parse_engine.{
  PR(..), PFail(..), ParserE(..), Parser, ParseContext, runPWith, contextTokens,
  contextP, getPos, peekTok, peekP, peek2P, peek3P, advance, emit, expectTok,
  failP, fatalAtP, orElse as parseOrElse, many, sepBy1, mark, rewind, locOfSpan,
  withDepth, unexpectedTokenMsg, reportedFailure, noteDiscarded, renderFail
}
import frontend.ast.{
  TyConOrigin(..), Ty(..), EffAtomTy(..), EffParamTy(..), effAtomAt,
  KindAnn(..), Constraint(..), Expr(..), Loc(..), tyConUnresolved, tyConBuiltin,
  kindAuthorityUnstamped, constraintUnresolved
}
import frontend.lexer.{Token(..)}
import support.util.{escStr, joinWith, reverseL}
import frontend.parse_names.{
  identNameP, optTrailingCommaTuple, skipNewlines, aliasAdvice, maxNestDepth,
  nestTooDeepMsg, upperNameP, stringLitP, lowerNameP, lowerNameFor,
  upperQualTail
}

-- expression type annotation `e : ty` (loosest level)
export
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

-- ── types ───────────────────────────────────────────────────────────────
-- A type is a function or effect type, optionally after a constraint list:
-- `C a => ty`.  The constraint side is parsed as a type and read back by
-- `extractConstraints`, which reads the whole application spine down to its
-- `TyCon`, so a constraint of any number of arguments (`Ix a i`) is kept.
export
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
  Some (TySpine iface args loc) => [constraintUnresolved iface args loc]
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
-- a type application flattened: its head name, arguments and location
data TySpine = TySpine String (List Ty) (Option Loc)

tyAppSpine : Ty -> Option TySpine
tyAppSpine t = tyAppSpineAcc t []

-- descends the spine outermost-first, prepending each argument, so the accumulator
-- arrives in source order at the TyCon head (`Ix a i` -> ("Ix", [a, i])).
tyAppSpineAcc : Ty -> List Ty -> Option TySpine
tyAppSpineAcc (TyCon { tyConName = iface, tyConLoc = loc }) acc =
  Some (TySpine iface acc loc)
tyAppSpineAcc (TyApp f a) acc = tyAppSpineAcc f (a :: acc)
tyAppSpineAcc (TyVar _ | TyFun _ _ | TyTuple _ | TyEffect _ _ _ | TyConstrained _ _ | TyNamed _ _ _ | TyQual _ _ _ | TyRow _ _ _ | TyAuth _ _) _ =
  None

concatMapC : List Ty -> List Constraint
concatMapC tys = flatMap extractConstraints tys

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
  t <- peekP
  p <- atomParamFor l t
  q <- getPos
  deferPure (effAtomAt l p (locOfSpan ctx s q))

atomParamFor : String -> Token -> Parser EffParamTy
atomParamFor label TLParen = effJoinedElements label
atomParamFor _ _ = effParamP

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

-- `FileWrite ("a" | "b")`: a row has no join of elements under one label, as a
-- qualifier has.  Parentheses that hold anything else are left to the row's own end.
effJoinedElements : String -> Parser EffParamTy
effJoinedElements label = defer
  pos <- getPos
  elements <- parseOrElse joinedElementsP (deferPure [])
  match elements
    [] => deferPure EPTop
    _ => fatalAtP (effJoinedElementsMsg label elements) pos

-- The elements between the parentheses, each as the source writes it.
joinedElementsP : Parser (List String)
joinedElementsP = defer
  expectTok TLParen
  elements <- sepBy1 joinedElementP joinedSeparatorP
  expectTok TRParen
  deferPure elements

joinedElementP : Parser String
joinedElementP = defer
  t <- peekP
  joinedElementFor t

joinedElementFor : Token -> Parser String
joinedElementFor (TString s) = defer
  advance
  deferPure (escStr s)
joinedElementFor (TIdent n) = defer
  advance
  deferPure n
joinedElementFor _ = failP "expected an element of an effect row's label"

joinedSeparatorP : Parser Unit
joinedSeparatorP = parseOrElse (expectTok TPipe) (expectTok TComma)

effJoinedElementsMsg : String -> List String -> String
effJoinedElementsMsg label elements =
  let atoms = joinWith ", " (map (element => "\{label} \{element}") elements)
  let remedy = match elements
    [_] => "write the element without parentheses"
    _ => "write one element each"
  "unexpected `(`; \{remedy}: `<\{atoms}>`"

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
export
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
tyApplyAll head args = fold TyApp head args

-- Shares the invocation depth/`maxNestDepth` with `parseAtom` above — see
-- the comment on `parsePatAtom`'s own wrapper for why a shared counter, and
-- why it can't move `parseAtom`'s already-verified boundary. The type
-- parser's own recursive re-entry (`parseTyParen` calling back into
-- `parseTy` -> ... -> `parseTyAtom`) was NOT reached by the expression cap,
-- so pathologically deep type nesting (e.g. `f : ((((Int)))) -> Int`) still
-- exhausted the native stack with an unlocated exit 134.
export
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
      n <- upperQualTail c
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
parseTyParenBody _ TRParen = failP unitTypeMsg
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
export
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

export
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
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_foreign") ((mem "unitTypeMsg" false))))
(DUse false (UseGroup ("frontend" "parse_engine") ((mem "PR" true) (mem "PFail" true) (mem "ParserE" true) (mem "Parser" false) (mem "ParseContext" false) (mem "runPWith" false) (mem "contextTokens" false) (mem "contextP" false) (mem "getPos" false) (mem "peekTok" false) (mem "peekP" false) (mem "peek2P" false) (mem "peek3P" false) (mem "advance" false) (mem "emit" false) (mem "expectTok" false) (mem "failP" false) (mem "fatalAtP" false) (mem "orElse" false "parseOrElse") (mem "many" false) (mem "sepBy1" false) (mem "mark" false) (mem "rewind" false) (mem "locOfSpan" false) (mem "withDepth" false) (mem "unexpectedTokenMsg" false) (mem "reportedFailure" false) (mem "noteDiscarded" false) (mem "renderFail" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TyConOrigin" true) (mem "Ty" true) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "effAtomAt" false) (mem "KindAnn" true) (mem "Constraint" true) (mem "Expr" true) (mem "Loc" true) (mem "tyConUnresolved" false) (mem "tyConBuiltin" false) (mem "kindAuthorityUnstamped" false) (mem "constraintUnresolved" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true))))
(DUse false (UseGroup ("support" "util") ((mem "escStr" false) (mem "joinWith" false) (mem "reverseL" false))))
(DUse false (UseGroup ("frontend" "parse_names") ((mem "identNameP" false) (mem "optTrailingCommaTuple" false) (mem "skipNewlines" false) (mem "aliasAdvice" false) (mem "maxNestDepth" false) (mem "nestTooDeepMsg" false) (mem "upperNameP" false) (mem "stringLitP" false) (mem "lowerNameP" false) (mem "lowerNameFor" false) (mem "upperQualTail" false))))
(DTypeSig true "annotTail" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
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
(DTypeSig true "parseTy" (TyApp (TyCon "Parser") (TyCon "Ty")))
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
(DFunDef false "extractConstraints" ((PCon "TyApp" (PVar "f") (PVar "a"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "f")) (EVar "a"))) (arm (PCon "Some" (PCon "TySpine" (PVar "iface") (PVar "args") (PVar "loc"))) () (EListLit (EApp (EApp (EApp (EVar "constraintUnresolved") (EVar "iface")) (EVar "args")) (EVar "loc")))) (arm (PCon "None") () (EListLit))))
(DFunDef false "extractConstraints" ((PRec "TyCon" ((rf "tyConName" (PVar "iface")) (rf "tyConLoc" (PVar "loc"))) false)) (EListLit (EApp (EApp (EApp (EVar "constraintUnresolved") (EVar "iface")) (EListLit)) (EVar "loc"))))
(DFunDef false "extractConstraints" ((PCon "TyTuple" (PVar "cs"))) (EApp (EVar "concatMapC") (EVar "cs")))
(DFunDef false "extractConstraints" (PWild) (EListLit))
(DData Private "TySpine" () ((variant "TySpine" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DTypeSig false "tyAppSpine" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "TySpine"))))
(DFunDef false "tyAppSpine" ((PVar "t")) (EApp (EApp (EVar "tyAppSpineAcc") (EVar "t")) (EListLit)))
(DTypeSig false "tyAppSpineAcc" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "TySpine")))))
(DFunDef false "tyAppSpineAcc" ((PRec "TyCon" ((rf "tyConName" (PVar "iface")) (rf "tyConLoc" (PVar "loc"))) false) (PVar "acc")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "TySpine") (EVar "iface")) (EVar "acc")) (EVar "loc"))))
(DFunDef false "tyAppSpineAcc" ((PCon "TyApp" (PVar "f") (PVar "a")) (PVar "acc")) (EApp (EApp (EVar "tyAppSpineAcc") (EVar "f")) (EBinOp "::" (EVar "a") (EVar "acc"))))
(DFunDef false "tyAppSpineAcc" ((POr (PCon "TyVar" PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)) PWild) (EVar "None"))
(DTypeSig false "concatMapC" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Constraint"))))
(DFunDef false "concatMapC" ((PVar "tys")) (EApp (EApp (EVar "flatMap") (EVar "extractConstraints")) (EVar "tys")))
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
(DFunDef false "effAtomP" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "upperNameP")) (ELam ((PVar "l")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "atomParamFor") (EVar "l")) (EVar "t"))) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "effAtomAt") (EVar "l")) (EVar "p")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))))))))))))))))
(DTypeSig false "atomParamFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "EffParamTy")))))
(DFunDef false "atomParamFor" ((PVar "label") (PCon "TLParen")) (EApp (EVar "effJoinedElements") (EVar "label")))
(DFunDef false "atomParamFor" (PWild PWild) (EVar "effParamP"))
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
(DTypeSig false "effJoinedElements" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "EffParamTy"))))
(DFunDef false "effJoinedElements" ((PVar "label")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "parseOrElse") (EVar "joinedElementsP")) (EApp (EVar "deferPure") (EListLit)))) (ELam ((PVar "elements")) (EMatch (EVar "elements") (arm (PList) () (EApp (EVar "deferPure") (EVar "EPTop"))) (arm PWild () (EApp (EApp (EVar "fatalAtP") (EApp (EApp (EVar "effJoinedElementsMsg") (EVar "label")) (EVar "elements"))) (EVar "pos")))))))))
(DTypeSig false "joinedElementsP" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "joinedElementsP" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "joinedElementP")) (EVar "joinedSeparatorP"))) (ELam ((PVar "elements")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "elements")))))))))
(DTypeSig false "joinedElementP" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "joinedElementP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "joinedElementFor") (EVar "t")))))
(DTypeSig false "joinedElementFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "joinedElementFor" ((PCon "TString" (PVar "s"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "escStr") (EVar "s"))))))
(DFunDef false "joinedElementFor" ((PCon "TIdent" (PVar "n"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EVar "n")))))
(DFunDef false "joinedElementFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected an element of an effect row's label"))))
(DTypeSig false "joinedSeparatorP" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "joinedSeparatorP" () (EApp (EApp (EVar "parseOrElse") (EApp (EVar "expectTok") (EVar "TPipe"))) (EApp (EVar "expectTok") (EVar "TComma"))))
(DTypeSig false "effJoinedElementsMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "effJoinedElementsMsg" ((PVar "label") (PVar "elements")) (EBlock (DoLet false false (PVar "atoms") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "element")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "element"))) (ELit (LString ""))))) (EVar "elements")))) (DoLet false false (PVar "remedy") (EMatch (EVar "elements") (arm (PList PWild) () (ELit (LString "write the element without parentheses"))) (arm PWild () (ELit (LString "write one element each"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unexpected `(`; ")) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ": `<"))) (EApp (EVar "$core.display") (EVar "atoms"))) (ELit (LString ">`"))))))
(DTypeSig false "effHoleRetiredMsg" (TyCon "String"))
(DFunDef false "effHoleRetiredMsg" () (ELit (LString "the `_` effect parameter is not accepted; write the bare label `<FileRead>` for any authority, or name the argument that determines it, `<FileRead path>`")))
(DTypeSig false "pipeTail" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "pipeTail" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "pipeTailFor") (EVar "t")))))
(DTypeSig false "pipeTailFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "pipeTailFor" ((PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "v")) (EApp (EApp (EVar "$core.deferThen") (EVar "pipeTail")) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "v") (EVar "rest"))))))))))
(DFunDef false "pipeTailFor" (PWild) (EApp (EVar "deferPure") (EListLit)))
(DTypeSig false "tyArrowTail" (TyFun (TyCon "Ty") (TyApp (TyCon "Parser") (TyCon "Ty"))))
(DFunDef false "tyArrowTail" ((PVar "left")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TArrow"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "tyArrowSkipLayout") (EVar "t"))) (ELam ((PVar "indented")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "next")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "wrappedLineFollows") (EVar "next"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "right")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "deferWhen") (EVar "indented")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "expectTok") (EVar "TDedent")))))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "TyFun") (EVar "left")) (EVar "right"))))))))))))))))))
(DTypeSig false "wrappedLineFollows" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "wrappedLineFollows" ((PCon "TDedent")) (EApp (EVar "failP") (ELit (LString "expected a type after `->`; the next line is indented less than the first wrapped line of this signature, so it does not continue it: indent every wrapped line at least that far"))))
(DFunDef false "wrappedLineFollows" (PWild) (EApp (EVar "deferPure") (ELit LUnit)))
(DTypeSig false "tyArrowSkipLayout" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Bool"))))
(DFunDef false "tyArrowSkipLayout" ((PCon "TNewline")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EVar "False")))))
(DFunDef false "tyArrowSkipLayout" ((PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EVar "True")))))
(DFunDef false "tyArrowSkipLayout" (PWild) (EApp (EVar "deferPure") (EVar "False")))
(DTypeSig true "sigTy" (TyApp (TyCon "Parser") (TyCon "Ty")))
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
(DFunDef false "tyApplyAll" ((PVar "head") (PVar "args")) (EApp (EApp (EApp (EVar "fold") (EVar "TyApp")) (EVar "head")) (EVar "args")))
(DTypeSig true "parseTyAtom" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyAtom" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EApp (EVar "withDepth") (EVar "maxNestDepth")) (EApp (EVar "FailMsg") (EVar "nestTooDeepMsg"))) (EVar "parseTyAtomRaw"))) (EVar "pos")))))
(DTypeSig false "parseTyAtomRaw" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyAtomRaw" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TUpper" (PVar "c")) () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperQualTail") (EVar "c"))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (EApp (EApp (EVar "tyConUnresolved") (EVar "n")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))))))))))))) (arm (PCon "TIdent" (PVar "v")) () (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek3P")) (ELam ((PVar "t3")) (EApp (EApp (EApp (EVar "tyVarFor") (EVar "v")) (EVar "t2")) (EVar "t3"))))))) (arm (PCon "TLParen") () (EVar "parseTyParen")) (arm (PCon "TLt") () (EVar "parseBareEffectAtom")) (arm (PCon "TStar") () (EVar "parseTyAuthTop")) (arm (PCon "TString" PWild) () (EVar "parseTyAuthLit")) (arm (PCon "TLBrace") () (EVar "parseTyAuthLit")) (arm PWild () (EApp (EVar "failP") (ELit (LString "expected a type"))))))))))
(DTypeSig false "parseTyAuthTop" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyAuthTop" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TStar"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (EApp (EApp (EVar "TyAuth") (EListLit (EVar "EPTop"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))
(DTypeSig false "parseTyAuthLit" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyAuthLit" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "effParamP")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (EApp (EApp (EVar "TyAuth") (EListLit (EVar "p"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))
(DTypeSig false "parseTyAuthJoin" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyCon "Ty"))))
(DFunDef false "parseTyAuthJoin" ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "authTermP")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EVar "authJoinTail")) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (EApp (EApp (EVar "TyAuth") (EBinOp "::" (EVar "first") (EVar "rest"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))))
(DTypeSig false "tyVarFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty"))))))
(DFunDef false "tyVarFor" ((PVar "m") (PCon "TDot") (PCon "TUpper" (PVar "n"))) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is not a type; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "aliasAdvice") (EVar "m")) (EVar "n")))) (ELit (LString "")))))
(DFunDef false "tyVarFor" ((PVar "v") PWild PWild) (EApp (EVar "emit") (EApp (EVar "TyVar") (EVar "v"))))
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
(DFunDef false "parseTyParenBody" (PWild (PCon "TRParen")) (EApp (EVar "failP") (EVar "unitTypeMsg")))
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
(DTypeSig true "tyParamsP" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn"))))))
(DFunDef false "tyParamsP" () (EApp (EVar "many") (EVar "tyParamP")))
(DTypeSig false "tyParamP" (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn")))))
(DFunDef false "tyParamP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "tyParamFor") (EVar "t")))))
(DTypeSig false "tyParamFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn"))))))
(DFunDef false "tyParamFor" ((PCon "TLParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "lowerNameP")) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColon"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "kindP")) (ELam ((PVar "k")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EVar "deferPure") (ETuple (EVar "n") (EApp (EVar "Some") (EVar "k")))))))))))))))
(DFunDef false "tyParamFor" ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "lowerNameFor") (EVar "t"))) (ELam ((PVar "n")) (EApp (EVar "deferPure") (ETuple (EVar "n") (EVar "None"))))))
(DTypeSig true "kindP" (TyApp (TyCon "Parser") (TyCon "KindAnn")))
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
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_foreign") ((mem "unitTypeMsg" false))))
(DUse false (UseGroup ("frontend" "parse_engine") ((mem "PR" true) (mem "PFail" true) (mem "ParserE" true) (mem "Parser" false) (mem "ParseContext" false) (mem "runPWith" false) (mem "contextTokens" false) (mem "contextP" false) (mem "getPos" false) (mem "peekTok" false) (mem "peekP" false) (mem "peek2P" false) (mem "peek3P" false) (mem "advance" false) (mem "emit" false) (mem "expectTok" false) (mem "failP" false) (mem "fatalAtP" false) (mem "orElse" false "parseOrElse") (mem "many" false) (mem "sepBy1" false) (mem "mark" false) (mem "rewind" false) (mem "locOfSpan" false) (mem "withDepth" false) (mem "unexpectedTokenMsg" false) (mem "reportedFailure" false) (mem "noteDiscarded" false) (mem "renderFail" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TyConOrigin" true) (mem "Ty" true) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "effAtomAt" false) (mem "KindAnn" true) (mem "Constraint" true) (mem "Expr" true) (mem "Loc" true) (mem "tyConUnresolved" false) (mem "tyConBuiltin" false) (mem "kindAuthorityUnstamped" false) (mem "constraintUnresolved" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true))))
(DUse false (UseGroup ("support" "util") ((mem "escStr" false) (mem "joinWith" false) (mem "reverseL" false))))
(DUse false (UseGroup ("frontend" "parse_names") ((mem "identNameP" false) (mem "optTrailingCommaTuple" false) (mem "skipNewlines" false) (mem "aliasAdvice" false) (mem "maxNestDepth" false) (mem "nestTooDeepMsg" false) (mem "upperNameP" false) (mem "stringLitP" false) (mem "lowerNameP" false) (mem "lowerNameFor" false) (mem "upperQualTail" false))))
(DTypeSig true "annotTail" (TyFun (TyCon "Expr") (TyApp (TyCon "Parser") (TyCon "Expr"))))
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
(DTypeSig true "parseTy" (TyApp (TyCon "Parser") (TyCon "Ty")))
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
(DFunDef false "extractConstraints" ((PCon "TyApp" (PVar "f") (PVar "a"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "f")) (EVar "a"))) (arm (PCon "Some" (PCon "TySpine" (PVar "iface") (PVar "args") (PVar "loc"))) () (EListLit (EApp (EApp (EApp (EVar "constraintUnresolved") (EVar "iface")) (EVar "args")) (EVar "loc")))) (arm (PCon "None") () (EListLit))))
(DFunDef false "extractConstraints" ((PRec "TyCon" ((rf "tyConName" (PVar "iface")) (rf "tyConLoc" (PVar "loc"))) false)) (EListLit (EApp (EApp (EApp (EVar "constraintUnresolved") (EVar "iface")) (EListLit)) (EVar "loc"))))
(DFunDef false "extractConstraints" ((PCon "TyTuple" (PVar "cs"))) (EApp (EVar "concatMapC") (EVar "cs")))
(DFunDef false "extractConstraints" (PWild) (EListLit))
(DData Private "TySpine" () ((variant "TySpine" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DTypeSig false "tyAppSpine" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "TySpine"))))
(DFunDef false "tyAppSpine" ((PVar "t")) (EApp (EApp (EVar "tyAppSpineAcc") (EVar "t")) (EListLit)))
(DTypeSig false "tyAppSpineAcc" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "TySpine")))))
(DFunDef false "tyAppSpineAcc" ((PRec "TyCon" ((rf "tyConName" (PVar "iface")) (rf "tyConLoc" (PVar "loc"))) false) (PVar "acc")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "TySpine") (EVar "iface")) (EVar "acc")) (EVar "loc"))))
(DFunDef false "tyAppSpineAcc" ((PCon "TyApp" (PVar "f") (PVar "a")) (PVar "acc")) (EApp (EApp (EVar "tyAppSpineAcc") (EVar "f")) (EBinOp "::" (EVar "a") (EVar "acc"))))
(DFunDef false "tyAppSpineAcc" ((POr (PCon "TyVar" PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)) PWild) (EVar "None"))
(DTypeSig false "concatMapC" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Constraint"))))
(DFunDef false "concatMapC" ((PVar "tys")) (EApp (EApp (EDictApp "flatMap") (EVar "extractConstraints")) (EVar "tys")))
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
(DFunDef false "effAtomP" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "upperNameP")) (ELam ((PVar "l")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "atomParamFor") (EVar "l")) (EVar "t"))) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "effAtomAt") (EVar "l")) (EVar "p")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))))))))))))))))
(DTypeSig false "atomParamFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "EffParamTy")))))
(DFunDef false "atomParamFor" ((PVar "label") (PCon "TLParen")) (EApp (EVar "effJoinedElements") (EVar "label")))
(DFunDef false "atomParamFor" (PWild PWild) (EVar "effParamP"))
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
(DTypeSig false "effJoinedElements" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "EffParamTy"))))
(DFunDef false "effJoinedElements" ((PVar "label")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "pos")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "parseOrElse") (EVar "joinedElementsP")) (EApp (EMethodRef "deferPure") (EListLit)))) (ELam ((PVar "elements")) (EMatch (EVar "elements") (arm (PList) () (EApp (EMethodRef "deferPure") (EVar "EPTop"))) (arm PWild () (EApp (EApp (EVar "fatalAtP") (EApp (EApp (EVar "effJoinedElementsMsg") (EVar "label")) (EVar "elements"))) (EVar "pos")))))))))
(DTypeSig false "joinedElementsP" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "joinedElementsP" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TLParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "joinedElementP")) (EVar "joinedSeparatorP"))) (ELam ((PVar "elements")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "elements")))))))))
(DTypeSig false "joinedElementP" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "joinedElementP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "joinedElementFor") (EVar "t")))))
(DTypeSig false "joinedElementFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "joinedElementFor" ((PCon "TString" (PVar "s"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "escStr") (EVar "s"))))))
(DFunDef false "joinedElementFor" ((PCon "TIdent" (PVar "n"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "n")))))
(DFunDef false "joinedElementFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected an element of an effect row's label"))))
(DTypeSig false "joinedSeparatorP" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "joinedSeparatorP" () (EApp (EApp (EVar "parseOrElse") (EApp (EVar "expectTok") (EVar "TPipe"))) (EApp (EVar "expectTok") (EVar "TComma"))))
(DTypeSig false "effJoinedElementsMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "effJoinedElementsMsg" ((PVar "label") (PVar "elements")) (EBlock (DoLet false false (PVar "atoms") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "element")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "element"))) (ELit (LString ""))))) (EVar "elements")))) (DoLet false false (PVar "remedy") (EMatch (EVar "elements") (arm (PList PWild) () (ELit (LString "write the element without parentheses"))) (arm PWild () (ELit (LString "write one element each"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unexpected `(`; ")) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ": `<"))) (EApp (EVar "$core.display") (EVar "atoms"))) (ELit (LString ">`"))))))
(DTypeSig false "effHoleRetiredMsg" (TyCon "String"))
(DFunDef false "effHoleRetiredMsg" () (ELit (LString "the `_` effect parameter is not accepted; write the bare label `<FileRead>` for any authority, or name the argument that determines it, `<FileRead path>`")))
(DTypeSig false "pipeTail" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "pipeTail" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "pipeTailFor") (EVar "t")))))
(DTypeSig false "pipeTailFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "pipeTailFor" ((PCon "TPipe")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "identNameP")) (ELam ((PVar "v")) (EApp (EApp (EVar "$core.deferThen") (EVar "pipeTail")) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "v") (EVar "rest"))))))))))
(DFunDef false "pipeTailFor" (PWild) (EApp (EMethodRef "deferPure") (EListLit)))
(DTypeSig false "tyArrowTail" (TyFun (TyCon "Ty") (TyApp (TyCon "Parser") (TyCon "Ty"))))
(DFunDef false "tyArrowTail" ((PVar "left")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TArrow"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "tyArrowSkipLayout") (EVar "t"))) (ELam ((PVar "indented")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "next")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "wrappedLineFollows") (EVar "next"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "parseTy")) (ELam ((PVar "right")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EDictApp "deferWhen") (EVar "indented")) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "expectTok") (EVar "TDedent")))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "TyFun") (EVar "left")) (EVar "right"))))))))))))))))))
(DTypeSig false "wrappedLineFollows" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "wrappedLineFollows" ((PCon "TDedent")) (EApp (EVar "failP") (ELit (LString "expected a type after `->`; the next line is indented less than the first wrapped line of this signature, so it does not continue it: indent every wrapped line at least that far"))))
(DFunDef false "wrappedLineFollows" (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DTypeSig false "tyArrowSkipLayout" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Bool"))))
(DFunDef false "tyArrowSkipLayout" ((PCon "TNewline")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "False")))))
(DFunDef false "tyArrowSkipLayout" ((PCon "TIndent")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "True")))))
(DFunDef false "tyArrowSkipLayout" (PWild) (EApp (EMethodRef "deferPure") (EVar "False")))
(DTypeSig true "sigTy" (TyApp (TyCon "Parser") (TyCon "Ty")))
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
(DFunDef false "tyApplyAll" ((PVar "head") (PVar "args")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "TyApp")) (EVar "head")) (EVar "args")))
(DTypeSig true "parseTyAtom" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyAtom" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EApp (EApp (EVar "withDepth") (EVar "maxNestDepth")) (EApp (EVar "FailMsg") (EVar "nestTooDeepMsg"))) (EVar "parseTyAtomRaw"))) (EVar "pos")))))
(DTypeSig false "parseTyAtomRaw" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyAtomRaw" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TUpper" (PVar "c")) () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperQualTail") (EVar "c"))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "tyConUnresolved") (EVar "n")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))))))))))))) (arm (PCon "TIdent" (PVar "v")) () (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek3P")) (ELam ((PVar "t3")) (EApp (EApp (EApp (EVar "tyVarFor") (EVar "v")) (EVar "t2")) (EVar "t3"))))))) (arm (PCon "TLParen") () (EVar "parseTyParen")) (arm (PCon "TLt") () (EVar "parseBareEffectAtom")) (arm (PCon "TStar") () (EVar "parseTyAuthTop")) (arm (PCon "TString" PWild) () (EVar "parseTyAuthLit")) (arm (PCon "TLBrace") () (EVar "parseTyAuthLit")) (arm PWild () (EApp (EVar "failP") (ELit (LString "expected a type"))))))))))
(DTypeSig false "parseTyAuthTop" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyAuthTop" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TStar"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "TyAuth") (EListLit (EVar "EPTop"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))
(DTypeSig false "parseTyAuthLit" (TyApp (TyCon "Parser") (TyCon "Ty")))
(DFunDef false "parseTyAuthLit" () (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "effParamP")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "TyAuth") (EListLit (EVar "p"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))
(DTypeSig false "parseTyAuthJoin" (TyFun (TyCon "Int") (TyApp (TyCon "Parser") (TyCon "Ty"))))
(DFunDef false "parseTyAuthJoin" ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "authTermP")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EVar "authJoinTail")) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "TyAuth") (EBinOp "::" (EVar "first") (EVar "rest"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))))))))))))))))
(DTypeSig false "tyVarFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Ty"))))))
(DFunDef false "tyVarFor" ((PVar "m") (PCon "TDot") (PCon "TUpper" (PVar "n"))) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is not a type; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "aliasAdvice") (EVar "m")) (EVar "n")))) (ELit (LString "")))))
(DFunDef false "tyVarFor" ((PVar "v") PWild PWild) (EApp (EVar "emit") (EApp (EVar "TyVar") (EVar "v"))))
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
(DFunDef false "parseTyParenBody" (PWild (PCon "TRParen")) (EApp (EVar "failP") (EVar "unitTypeMsg")))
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
(DTypeSig true "tyParamsP" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn"))))))
(DFunDef false "tyParamsP" () (EApp (EVar "many") (EVar "tyParamP")))
(DTypeSig false "tyParamP" (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn")))))
(DFunDef false "tyParamP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "tyParamFor") (EVar "t")))))
(DTypeSig false "tyParamFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn"))))))
(DFunDef false "tyParamFor" ((PCon "TLParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "lowerNameP")) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TColon"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "kindP")) (ELam ((PVar "k")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ETuple (EVar "n") (EApp (EVar "Some") (EVar "k")))))))))))))))
(DFunDef false "tyParamFor" ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "lowerNameFor") (EVar "t"))) (ELam ((PVar "n")) (EApp (EMethodRef "deferPure") (ETuple (EVar "n") (EVar "None"))))))
(DTypeSig true "kindP" (TyApp (TyCon "Parser") (TyCon "KindAnn")))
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
