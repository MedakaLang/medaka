# META
source_lines=1217
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/parse_decls.mdk - the grammar of top-level declarations:
-- `parseDecl` and the form behind each keyword.

import frontend.parse_foreign.{unnamedDefinitionMsg}
import frontend.parse_engine.{
  PR(..), ParserE(..), Parser, runPWith, contextTokens, contextP, getPos,
  peekTok, peekP, peek2P, peek3P, peek4P, advance, emit, expectTok, failP,
  fatalP, fatalProblemAtP, fatalAtP, orElse as parseOrElse, many, sepBy1,
  locOfSpan, recordUnitStart
}
import frontend.parse_diagnostic.{ParseDiagnosticKind(..)}
import frontend.ast.{
  noBinderId, DeriveRef(..), Ty(..), EffAtomTy(..), effectDeclUnstamped,
  KindAnn(..), Pat(..), FunClause(..), Expr(..), Loc(..), dDataUnresolved,
  externDataUnresolved, kindAnnSource, dTypeAliasUnresolved, dNewtypeUnresolved,
  dInterfaceUnresolved, setDataCtorLocs, setDeclNameLoc, dImplUnresolved,
  superUnresolved, requireUnresolved, PropParam(..), MethodDefault(..),
  IfaceMethod(..), Super(..), Require(..), ImplMethod(..), DataVis(..),
  Field(..), ConPayload(..), Variant(..), Decl(..), ExternDecl(..),
  ExternBind(..), Attr(..)
}
import frontend.lexer.{Token(..)}
import frontend.parse_exprs.{
  clauseGuardIf, guardArmsWhereOpt, parseGuardArms, parseGuardArm, parseBody,
  coalesceClauses
}
import frontend.parse_imports.{parseImport}
import frontend.parse_names.{
  identNameP, optTrailingComma, skipNewlines, upperNameP, upperNameOr,
  typeNameWanted, ifaceNameWanted, constructorWanted, upperQualTail,
  locatedUpperNameP, stringLitP, stringLitFor, interpolatedNameMsg, lowerNameP
}
import frontend.parse_patterns.{
  noPatternHere, reservedKeywordMsg, parseParamPat
}
import frontend.parse_types.{parseTy, sigTy, parseTyAtom, tyParamsP, kindP}

-- ── Declarations + program ──────────────────────────────────────────────
-- top-level dispatch.  `export`/`public export` are prefixes: `export` sets
-- is_pub on a non-data decl (or DataAbstract on data/record); `public export`
-- yields DataPublic.  `import`/`export import` → DUse; `extern` → DExtern.
export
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
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_foreign") ((mem "unnamedDefinitionMsg" false))))
(DUse false (UseGroup ("frontend" "parse_engine") ((mem "PR" true) (mem "ParserE" true) (mem "Parser" false) (mem "runPWith" false) (mem "contextTokens" false) (mem "contextP" false) (mem "getPos" false) (mem "peekTok" false) (mem "peekP" false) (mem "peek2P" false) (mem "peek3P" false) (mem "peek4P" false) (mem "advance" false) (mem "emit" false) (mem "expectTok" false) (mem "failP" false) (mem "fatalP" false) (mem "fatalProblemAtP" false) (mem "fatalAtP" false) (mem "orElse" false "parseOrElse") (mem "many" false) (mem "sepBy1" false) (mem "locOfSpan" false) (mem "recordUnitStart" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnosticKind" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "noBinderId" false) (mem "DeriveRef" true) (mem "Ty" true) (mem "EffAtomTy" true) (mem "effectDeclUnstamped" false) (mem "KindAnn" true) (mem "Pat" true) (mem "FunClause" true) (mem "Expr" true) (mem "Loc" true) (mem "dDataUnresolved" false) (mem "externDataUnresolved" false) (mem "kindAnnSource" false) (mem "dTypeAliasUnresolved" false) (mem "dNewtypeUnresolved" false) (mem "dInterfaceUnresolved" false) (mem "setDataCtorLocs" false) (mem "setDeclNameLoc" false) (mem "dImplUnresolved" false) (mem "superUnresolved" false) (mem "requireUnresolved" false) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "ExternBind" true) (mem "Attr" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true))))
(DUse false (UseGroup ("frontend" "parse_exprs") ((mem "clauseGuardIf" false) (mem "guardArmsWhereOpt" false) (mem "parseGuardArms" false) (mem "parseGuardArm" false) (mem "parseBody" false) (mem "coalesceClauses" false))))
(DUse false (UseGroup ("frontend" "parse_imports") ((mem "parseImport" false))))
(DUse false (UseGroup ("frontend" "parse_names") ((mem "identNameP" false) (mem "optTrailingComma" false) (mem "skipNewlines" false) (mem "upperNameP" false) (mem "upperNameOr" false) (mem "typeNameWanted" false) (mem "ifaceNameWanted" false) (mem "constructorWanted" false) (mem "upperQualTail" false) (mem "locatedUpperNameP" false) (mem "stringLitP" false) (mem "stringLitFor" false) (mem "interpolatedNameMsg" false) (mem "lowerNameP" false))))
(DUse false (UseGroup ("frontend" "parse_patterns") ((mem "noPatternHere" false) (mem "reservedKeywordMsg" false) (mem "parseParamPat" false))))
(DUse false (UseGroup ("frontend" "parse_types") ((mem "parseTy" false) (mem "sigTy" false) (mem "parseTyAtom" false) (mem "tyParamsP" false) (mem "kindP" false))))
(DTypeSig true "parseDecl" (TyApp (TyCon "Parser") (TyCon "Decl")))
(DFunDef false "parseDecl" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TImport") () (EApp (EVar "parseImport") (EVar "False"))) (arm (PCon "TExport") () (EVar "afterExport")) (arm (PCon "TPublic") () (EVar "afterPublic")) (arm (PCon "TData") () (EApp (EVar "parseData") (EVar "VisPrivate"))) (arm (PCon "TExtern") () (EApp (EVar "parseExtern") (EVar "False"))) (arm (PCon "TProp") () (EApp (EVar "parseProp") (EVar "False"))) (arm (PCon "TTest") () (EApp (EVar "parseTest") (EVar "False"))) (arm (PCon "TBench") () (EApp (EVar "parseBench") (EVar "False"))) (arm (PCon "TEffect") () (EApp (EVar "parseEffect") (EVar "False"))) (arm (PCon "TInterface") () (EApp (EApp (EVar "parseInterface") (EVar "False")) (EVar "False"))) (arm (PCon "TImpl") () (EApp (EVar "parseImpl") (EVar "False"))) (arm (PCon "TDefault") () (EApp (EVar "afterDefault") (EVar "False"))) (arm (PCon "TType") () (EApp (EVar "parseTypeAlias") (EVar "False"))) (arm (PCon "TNewtype") () (EApp (EVar "parseNewtype") (EVar "False"))) (arm (PCon "TLet") () (EApp (EVar "parseLetGroupDecl") (EVar "False"))) (arm (PCon "TAt") () (EVar "parseAttrib")) (arm (PCon "TLParen") () (EApp (EVar "fatalP") (EApp (EVar "GenericParse") (EVar "unnamedDefinitionMsg")))) (arm PWild () (EApp (EVar "parseFunOrSig") (EVar "False")))))))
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
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_foreign") ((mem "unnamedDefinitionMsg" false))))
(DUse false (UseGroup ("frontend" "parse_engine") ((mem "PR" true) (mem "ParserE" true) (mem "Parser" false) (mem "runPWith" false) (mem "contextTokens" false) (mem "contextP" false) (mem "getPos" false) (mem "peekTok" false) (mem "peekP" false) (mem "peek2P" false) (mem "peek3P" false) (mem "peek4P" false) (mem "advance" false) (mem "emit" false) (mem "expectTok" false) (mem "failP" false) (mem "fatalP" false) (mem "fatalProblemAtP" false) (mem "fatalAtP" false) (mem "orElse" false "parseOrElse") (mem "many" false) (mem "sepBy1" false) (mem "locOfSpan" false) (mem "recordUnitStart" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnosticKind" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "noBinderId" false) (mem "DeriveRef" true) (mem "Ty" true) (mem "EffAtomTy" true) (mem "effectDeclUnstamped" false) (mem "KindAnn" true) (mem "Pat" true) (mem "FunClause" true) (mem "Expr" true) (mem "Loc" true) (mem "dDataUnresolved" false) (mem "externDataUnresolved" false) (mem "kindAnnSource" false) (mem "dTypeAliasUnresolved" false) (mem "dNewtypeUnresolved" false) (mem "dInterfaceUnresolved" false) (mem "setDataCtorLocs" false) (mem "setDeclNameLoc" false) (mem "dImplUnresolved" false) (mem "superUnresolved" false) (mem "requireUnresolved" false) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "ExternBind" true) (mem "Attr" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true))))
(DUse false (UseGroup ("frontend" "parse_exprs") ((mem "clauseGuardIf" false) (mem "guardArmsWhereOpt" false) (mem "parseGuardArms" false) (mem "parseGuardArm" false) (mem "parseBody" false) (mem "coalesceClauses" false))))
(DUse false (UseGroup ("frontend" "parse_imports") ((mem "parseImport" false))))
(DUse false (UseGroup ("frontend" "parse_names") ((mem "identNameP" false) (mem "optTrailingComma" false) (mem "skipNewlines" false) (mem "upperNameP" false) (mem "upperNameOr" false) (mem "typeNameWanted" false) (mem "ifaceNameWanted" false) (mem "constructorWanted" false) (mem "upperQualTail" false) (mem "locatedUpperNameP" false) (mem "stringLitP" false) (mem "stringLitFor" false) (mem "interpolatedNameMsg" false) (mem "lowerNameP" false))))
(DUse false (UseGroup ("frontend" "parse_patterns") ((mem "noPatternHere" false) (mem "reservedKeywordMsg" false) (mem "parseParamPat" false))))
(DUse false (UseGroup ("frontend" "parse_types") ((mem "parseTy" false) (mem "sigTy" false) (mem "parseTyAtom" false) (mem "tyParamsP" false) (mem "kindP" false))))
(DTypeSig true "parseDecl" (TyApp (TyCon "Parser") (TyCon "Decl")))
(DFunDef false "parseDecl" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "TImport") () (EApp (EVar "parseImport") (EVar "False"))) (arm (PCon "TExport") () (EVar "afterExport")) (arm (PCon "TPublic") () (EVar "afterPublic")) (arm (PCon "TData") () (EApp (EVar "parseData") (EVar "VisPrivate"))) (arm (PCon "TExtern") () (EApp (EVar "parseExtern") (EVar "False"))) (arm (PCon "TProp") () (EApp (EVar "parseProp") (EVar "False"))) (arm (PCon "TTest") () (EApp (EVar "parseTest") (EVar "False"))) (arm (PCon "TBench") () (EApp (EVar "parseBench") (EVar "False"))) (arm (PCon "TEffect") () (EApp (EVar "parseEffect") (EVar "False"))) (arm (PCon "TInterface") () (EApp (EApp (EVar "parseInterface") (EVar "False")) (EVar "False"))) (arm (PCon "TImpl") () (EApp (EVar "parseImpl") (EVar "False"))) (arm (PCon "TDefault") () (EApp (EVar "afterDefault") (EVar "False"))) (arm (PCon "TType") () (EApp (EVar "parseTypeAlias") (EVar "False"))) (arm (PCon "TNewtype") () (EApp (EVar "parseNewtype") (EVar "False"))) (arm (PCon "TLet") () (EApp (EVar "parseLetGroupDecl") (EVar "False"))) (arm (PCon "TAt") () (EVar "parseAttrib")) (arm (PCon "TLParen") () (EApp (EVar "fatalP") (EApp (EVar "GenericParse") (EVar "unnamedDefinitionMsg")))) (arm PWild () (EApp (EVar "parseFunOrSig") (EVar "False")))))))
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
