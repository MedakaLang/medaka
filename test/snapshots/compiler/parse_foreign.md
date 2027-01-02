# META
source_lines=882
stages=DESUGAR,MARK
# SOURCE
import frontend.lex_token.{Token(..), peekTok as tokenAt, isLayoutTok}
import frontend.parse_diagnostic.{ParseDiagnosticKind(..), renderParseProblem}
import list.{findMap}
import support.util.{contains, startsWith}

-- What a program that did not parse wrote in another language's syntax. The
-- grammar's own failure names the token it stopped at, which for a spelling
-- Medaka does not have is often past the mistake and says nothing of what to
-- write. Each rule here reads the tokens around the failure, and answers with
-- the token at fault and the spelling to use. The rules run only once a parse
-- has failed, so a rule needs no proof that no valid program has its shape;
-- it needs the shape to be the cause of a failure at that place.

data Site = {
  siteToks : Array Token,
  siteOffs : Array Int,
  -- The token the parse stopped at, the first token of its line, and the
  -- first token of the top-level declaration that line is in.
  sitePos : Int,
  siteLine : Int,
  siteHead : Int,
}

-- The token at fault and the diagnosis, when the failure [kind] at token [pos]
-- is of a spelling another language has. A failure whose message was written for
-- it knows more than a rule that reads tokens, so only a declaration's opening
-- word is read there.
export
foreignSyntax : Array Token ->
  Array Int ->
  Int ->
  ParseDiagnosticKind ->
  Option (Int, ParseDiagnosticKind)
foreignSyntax toks offs pos kind =
  let site = Site {
    siteToks = toks,
    siteOffs = offs,
    sitePos = pos,
    siteLine = lineStart toks pos,
    siteHead = headStart toks pos,
  }
  let message = renderParseProblem kind
  let rules =
    if startsWith "expected " message || startsWith "unexpected " message then
      [
        headRule, typeRule, lineRule, operatorRule, spellingRule, bracketRule,
        layoutRule
      ]
    else if message == recordNeedsCtorMsg then
      [headRule, bracketRule]
    else if message == recordParamMsg then
      [headRule, bodyBraceRule]
    else if message == unnamedDefinitionMsg then
      [headRule, typeRule]
    else
      [headRule]
  findMap (rule => rule site) rules

-- `{ x, y }` without a constructor, the record pattern and the punned record
-- of other languages.
export
recordNeedsCtorMsg : String
recordNeedsCtorMsg =
  "a record is written with its constructor, as in `Point { x, y }`, in a pattern as in an expression"

-- A `{` where a parameter or the `=` after the last goes.
export
recordParamMsg : String
recordParamMsg =
  "a record pattern names its constructor, in parentheses when it is a parameter: `f (Point { x, y }) = …`"

-- `()` where a type goes.
export
unitTypeMsg : String
unitTypeMsg =
  "`()` is a value, not a type; its type is written `Unit`, and what a function performs goes before its result, as in `main : <Stdout> Unit`"

-- What follows a complete definition on its line and opens with a `(`.
export
unnamedDefinitionMsg : String
unnamedDefinitionMsg =
  "a top-level definition starts with its name: Medaka has no user-defined operators, and a top-level binding takes no pattern"

-- The diagnosis of a declaration that opens with another language's keyword,
-- for a lexical error at token [pos] of it.
export
foreignHead : Array Token -> Int -> Option (Int, ParseDiagnosticKind)
foreignHead toks pos =
  let head = headStart toks pos
  map (kind => (head, kind)) (headWordKind toks head pos)

-- The token at [i]; before the first one there is nothing, as after the last.
peekTok : Array Token -> Int -> Token
peekTok toks i = if i < 0 then TEof else tokenAt toks i

lineStart : Array Token -> Int -> Int
lineStart toks pos = go pos
  where
    go i
      | i <= 0 = 0
      | isLayoutTok (peekTok toks (i - 1)) = i
      | otherwise = go (i - 1)

headStart : Array Token -> Int -> Int
headStart toks pos = go 0 0 0
  where
    go i depth head
      | i >= pos || i >= arrayLength toks = head
      | otherwise = match peekTok toks i
        TIndent => go (i + 1) (depth + 1) head
        TDedent => go (i + 1) (depth - 1) (if depth <= 1 then i + 1 else head)
        TNewline => go (i + 1) depth (if depth <= 0 then i + 1 else head)
        _ => go (i + 1) depth head

said : String -> ParseDiagnosticKind
said message = ForeignForm message None

-- Whether the token [i] follows the one before it with nothing between: [width]
-- is that token's length.
glued : Site -> Int -> Int -> Bool
glued site i width =
  i > 0
    && i < arrayLength site.siteOffs
    && arrayGetUnsafe i site.siteOffs
      == arrayGetUnsafe (i - 1) site.siteOffs + width

-- Whether [t] is among the tokens in [from, to), outside any bracket opened
-- there.
between : Array Token -> Int -> Int -> Token -> Bool
between toks from to t = isSome (firstIn toks from to t)

firstIn : Array Token -> Int -> Int -> Token -> Option Int
firstIn toks from to t = go from 0
  where
    go i depth
      | i >= to || i >= arrayLength toks = None
      | depth == 0 && peekTok toks i == t = Some i
      | opens (peekTok toks i) = go (i + 1) (depth + 1)
      | closes (peekTok toks i) = go (i + 1) (depth - 1)
      | otherwise = go (i + 1) depth

opens : Token -> Bool
opens TLParen = True
opens TLBracket = True
opens TLBracketTight = True
opens TLArray = True
opens TLBrace = True
opens _ = False

closes : Token -> Bool
closes TRParen = True
closes TRBracket = True
closes TRArray = True
closes TRBrace = True
closes _ = False

isNameTok : Token -> Bool
isNameTok (TIdent _) = True
isNameTok _ = False

isUpperName : Token -> Bool
isUpperName (TUpper _) = True
isUpperName _ = False

-- The innermost bracket open at [pos], no further back than [from].
openBracket : Array Token -> Int -> Int -> Option Int
openBracket toks from pos = go (pos - 1) 0
  where
    go i depth
      | i < from || i < 0 = None
      | closes (peekTok toks i) = go (i - 1) (depth + 1)
      | opens (peekTok toks i) =
        if depth == 0 then Some i else go (i - 1) (depth - 1)
      | otherwise = go (i - 1) depth

-- ── The word a declaration opens with ───────────────────────────────────────

headRule : Site -> Option (Int, ParseDiagnosticKind)
headRule site =
  let head = skipExport site.siteToks site.siteHead
  match peekTok site.siteToks head
    TData =>
      map (kind => (site.sitePos, kind)) (dataKind site.siteToks site.sitePos)
    _ =>
      map (kind => (head, kind)) (headWordKind site.siteToks head site.sitePos)

skipExport : Array Token -> Int -> Int
skipExport toks i = match peekTok toks i
  TExport => i + 1
  _ => i

headWordKind : Array Token -> Int -> Int -> Option ParseDiagnosticKind
headWordKind toks head pos = match peekTok toks head
  TLet if peekTok toks (head + 1) /= TRec =>
    Some
      (said
        "a top-level definition takes no `let`; write `x = ...`, or `f x = ...` for a function")
  TImport => importKind toks head pos
  TType => typeKind toks head pos
  TFunction if isNameTok (peekTok toks (head + 1)) =>
    Some (functionWord "function")
  TDefault if pos > head && not (followsDefault (peekTok toks (head + 1))) =>
    Some
      (said
        "Medaka has no default export; write `export` on the line above the definition")
  TIdent word if pos > head && not (between toks head pos TEqual) =>
    foreignWordKind word (peekTok toks (head + 1)) (peekTok toks (head + 2))
  _ => None

-- A token after `default` that the grammar has its own answer for: an interface, or
-- the removed `default impl`.  A capitalised name is a mistyped interface.
followsDefault : Token -> Bool
followsDefault TInterface = True
followsDefault TImpl = True
followsDefault t = isUpperName t

functionWord : String -> ParseDiagnosticKind
functionWord word = said "Medaka has no `\{word}`; write `f x = ...`"

foreignWordKind : String -> Token -> Token -> Option ParseDiagnosticKind
foreignWordKind word (TIdent _) after
  | contains word ["fn", "fun", "func", "def", "sub"] = Some (functionWord word)
  | contains word ["const", "var", "val"] && after == TColon =
    Some
      (said
        "Medaka has no `\{word}`; write the type on a line of its own, `x : T`, and then `x = ...`")
foreignWordKind "class" (TUpper _) _ = Some (ForeignKeyword "class")
foreignWordKind "instance" (TUpper _) _ =
  Some
    (said
      "Medaka has no `instance`; write `impl Eq T where` with the methods indented below it")
foreignWordKind "trait" (TUpper _) _ =
  Some
    (said
      "Medaka has no `trait`; write `interface Shape a where` with the method signatures indented below it")
foreignWordKind "struct" (TUpper _) _ =
  Some
    (said
      "Medaka has no `struct`; write `data Person = { name : String, age : Int }`")
foreignWordKind "enum" (TUpper _) _ =
  Some
    (said
      "Medaka has no `enum`; write `data Shape = Circle Float | Square Float`")
foreignWordKind "module" _ _ =
  Some
    (said
      "Medaka has no `module` header; a file is the module of its own name, so delete this line")
foreignWordKind word _ _
  | contains word ["from", "open", "use", "using", "include", "require"] =
    Some
      (said
        "Medaka has no `\{word}`; write `import list.{sort}` for names of a module, or `import list.*` for all of them")
  | otherwise = None

importKind : Array Token -> Int -> Int -> Option ParseDiagnosticKind
importKind toks head pos = match (peekTok toks (head + 1), peekTok toks pos)
  (TIdent "qualified", _) =>
    Some
      (said "Medaka has no `qualified`; write `import map as M` for an alias")
  (TIdent _, TLParen) => Some namesInBraces
  (TUpper _, TLParen) => Some namesInBraces
  (TIdent _, TComma) =>
    Some (said "an `import` names one module; write each on a line of its own")
  (TIdent _, _) => None
  (TUpper _, _) => None
  _ =>
    Some
      (said
        "an import names its module without quotes or a path, and its names after it, as in `import math.{sqrt}`")

namesInBraces : ParseDiagnosticKind
namesInBraces =
  said
    "the names of an import are listed in braces after a dot, as in `import list.{sort}`"

typeKind : Array Token -> Int -> Int -> Option ParseDiagnosticKind
typeKind toks head pos = match (peekTok toks (head + 1), peekTok toks pos)
  (TIdent "alias", _) =>
    Some
      (said
        "Medaka has no `type alias`; write `type Name = T`, or `data Name = { field : T }` for a record")
  (_, TPipe) => Some useData
  _ => match openBracket toks head (pos + 1)
    Some open if peekTok toks open == TLBrace
      && peekTok toks (open - 1) == TEqual => Some useData
    _ => None

useData : ParseDiagnosticKind
useData =
  ForeignForm
    "`type` only renames a type; declare one with constructors or fields as `data`"
    (Some ("type", "data"))

dataKind : Array Token -> Int -> Option ParseDiagnosticKind
dataKind toks pos = match (peekTok toks pos, peekTok toks (pos - 1))
  (TOf, _) =>
    Some
      (said
        "a constructor's fields follow its name with no `of`, as in `Circle Float`")
  (TNewline, TPipe) => Some constructorWanted
  (TNewline, TEqual) => Some constructorWanted
  (TEof, TPipe) => Some constructorWanted
  (TEof, TEqual) => Some constructorWanted
  (TIdent _, TEqual) => Some capitalConstructor
  (TIdent _, TPipe) => Some capitalConstructor
  _ => None

constructorWanted : ParseDiagnosticKind
constructorWanted = said "expected a constructor, as in `data T = A | B`"

capitalConstructor : ParseDiagnosticKind
capitalConstructor =
  said
    "a constructor's name starts with a capital letter, as in `data T = A | B`"

-- ── Types ───────────────────────────────────────────────────────────────────

-- Another language's type at the failure, in a signature or a `data`.
typeRule : Site -> Option (Int, ParseDiagnosticKind)
typeRule site =
  let toks = site.siteToks
  let pos = site.sitePos
  let head = skipPublic toks site.siteHead
  let signature =
    isNameTok (peekTok toks head)
      && peekTok toks (head + 1) == TColon
      && pos > head + 1
  let isData = elem (peekTok toks head) [TData, TNewtype]
  let at = peekTok toks pos
  if (signature || isData) && elem at [TLBracket, TLBracketTight] then
    Some (
      pos,
      said "a list's type is written `List Int`, and an array's `Array Int`",
    )
  else if signature && at == TLParen && peekTok toks (pos + 1) == TRParen then
    Some (
      pos,
      said unitTypeMsg,
    )
  else if signature && at == TPipe then
    Some (
      pos,
      said
        "a type has no `|`; declare a `data` type with a constructor for each case, as in `data T = A Int | B String`",
    )
  else if signature
    && at == TDot
    && peekTok toks (head + 2) == TIdent "forall" then
    Some (
      head + 2,
      said
        "Medaka has no `forall`; a lowercase name in a type is a type variable",
    )
  else if signature && peekTok toks (pos - 1) == TLBrace then
    Some (
      pos - 1,
      said
        "a record type is declared, as in `data Point = { x : Int }`, and written by its name",
    )
  else if peekTok toks head == TImpl
    && at == TColon
    && pos == site.siteLine + 1 then
    Some (
      pos,
      said
        "a method in an `impl` takes no signature; its `interface` gives the type",
    )
  else
    None

-- ── The word a line opens with ──────────────────────────────────────────────

lineRule : Site -> Option (Int, ParseDiagnosticKind)
lineRule site = match peekTok site.siteToks site.siteLine
  TIdent "elif" if site.sitePos > site.siteLine =>
    Some (site.siteLine, ForeignKeyword "elif")
  TIf => ifRule site site.siteLine
  TElse if peekTok site.siteToks (site.siteLine + 1) == TIf =>
    ifRule site (site.siteLine + 1)
  TLet if peekTok site.siteToks site.sitePos == TLArrow => Some (
    site.siteLine,
    said
      "a line that binds with `<-` takes no `let`; in a `do` block write `x <- e`",
  )
  _ => andThen (openIf site) (ifRule site)

-- An `if` on the failing line before the failure.
openIf : Site -> Option Int
openIf site = go (site.sitePos - 1)
  where
    go i
      | i < site.siteLine = None
      | peekTok site.siteToks i == TIf = Some i
      | otherwise = go (i - 1)

ifRule : Site -> Int -> Option (Int, ParseDiagnosticKind)
ifRule site at
  | between site.siteToks at site.sitePos TThen = None
  | peekTok site.siteToks site.sitePos == TEqual && not (inGuard site) = Some (
    site.sitePos,
    ForeignForm
      "`=` defines a name; compare two values with `==`"
      (Some ("=", "==")),
  )
  | isLayoutTok (peekTok site.siteToks site.sitePos)
    || peekTok site.siteToks site.sitePos == TElse = Some (
    at,
    said
      "this `if` has no `then`; write `if cond then a else b`, with no `:` or braces",
  )
  | otherwise = None

-- An `if` after a match arm's pattern, whose condition an arrow ends.
inGuard : Site -> Bool
inGuard site = between site.siteToks site.siteLine site.sitePos TFatArrow

-- ── Operators and other spellings at the failure ────────────────────────────

-- An operator of two tokens that Medaka does not have, the failure at one of the two: a
-- parse that takes the first for an operator stops at the second, where its operand
-- should be.
operatorRule : Site -> Option (Int, ParseDiagnosticKind)
operatorRule site =
  findMap
    (row => foreignOperator site row)
    [
      (TEqEq, TEqual, 2, "Medaka has no `===`; write `==`"),
      (TLt, TGt, 1, "Medaka has no `<>`; write `++`"),
      (TLt, TPipe, 1, "Medaka has no `<|`; write `f (g x)`"),
      (
        TSlash,
        TSlash,
        1,
        if site.sitePos == site.siteLine then
          "Medaka has no `//` comments; write `--`"
        else
          "Medaka has no `//`; `/` between two `Int`s drops the remainder, and a comment starts with `--`",
      ),
    ]

-- [first] and [second] are the tokens of an operator, and [width] the first one's length.
foreignOperator : Site ->
  (Token, Token, Int, String) ->
  Option (Int, ParseDiagnosticKind)
foreignOperator site (first, second, width, message) = map (i => (i, said message)) (find startsAt [site.sitePos, site.sitePos - 1])
  where
    startsAt i =
      peekTok site.siteToks i == first
        && peekTok site.siteToks (i + 1) == second
        && glued site (i + 1) width

spellingRule : Site -> Option (Int, ParseDiagnosticKind)
spellingRule site =
  let toks = site.siteToks
  let pos = site.sitePos
  let at i = peekTok toks i
  if at pos == TEqEq && at (pos - 1) == TEqual && glued site pos 1 then
    Some (pos, said "Medaka has no `===`; write `==`")
  else if isArith (at pos)
    && at (pos + 1) == TEqual
    && glued site (pos + 1) 1 then
    Some (pos, assignOperator (at pos))
  else if at pos == TEqual && isArith (at (pos - 1)) && glued site pos 1 then
    Some (pos - 1, assignOperator (at (pos - 1)))
  else if at (pos - 1) == TDot && isIntTok (at pos) then
    Some (
      pos,
      said
        "a tuple has no numbered fields; take it apart with `let (a, b) = t`, or use `fst` and `snd`",
    )
  else if at pos == TArrow then
    arrowRule site
  else if (at pos == TDotDot || at pos == TDotDotEq)
    && isSome (openParen site) then
    Some (pos, said "a range is written in brackets, as in `[1..=5]`")
  else if at pos == TIdent "when"
    && between toks site.siteLine (arrayLength toks) TFatArrow then
    Some (
      pos,
      ForeignForm
        "a match-arm guard uses `if`, not `when`; write `pat if cond => body`"
        (Some ("when", "if")),
    )
  else
    None

-- The parenthesis that is the innermost bracket open at the failure.
openParen : Site -> Option Int
openParen site = match openBracket site.siteToks site.siteHead site.sitePos
  Some open if peekTok site.siteToks open == TLParen => Some open
  _ => None

isArith : Token -> Bool
isArith TPlus = True
isArith TMinus = True
isArith TMinusTight = True
isArith TStar = True
isArith TSlash = True
isArith _ = False

isIntTok : Token -> Bool
isIntTok (TInt _ _) = True
isIntTok _ = False

assignOperator : Token -> ParseDiagnosticKind
assignOperator t =
  let op = match t
    TPlus => "+"
    TStar => "*"
    TSlash => "/"
    _ => "-"
  said "Medaka has no `\{op}=`; make `x` a `Ref` and write `x := !x \{op} n`"

-- `x -> e` where an expression stands: an arrow after nothing but names,
-- inside a bracket or after `=`.
arrowRule : Site -> Option (Int, ParseDiagnosticKind)
arrowRule site =
  let toks = site.siteToks
  let first = parametersStart toks (site.sitePos - 1)
  if first < site.sitePos
    && not (between toks site.siteHead site.sitePos TColon)
    && (peekTok toks (first - 1) == TLParen
      || peekTok toks (first - 1) == TEqual) then
    Some (
      site.sitePos,
      match peekTok toks first
        TIdent word if contains word ["fun", "fn"]
          && first + 1 < site.sitePos =>
          said "Medaka has no `\{word}`; write a lambda as `x => e`"
        bound if first + 1 == site.sitePos
          && isSome (firstInAny toks site.siteHead (first - 1) bound) =>
          ForeignForm "a field is read with `.`, as in `p.x`" (Some ("->", "."))
        _ =>
          ForeignForm
            "a lambda is written `x => e`, with `=>`"
            (Some ("->", "=>")),
    )
  else
    None

-- The first of the names and tuple patterns that end at token [last].
parametersStart : Array Token -> Int -> Int
parametersStart toks last = go last
  where
    go i = match peekTok toks i
      TIdent _ => go (i - 1)
      TUnderscore => go (i - 1)
      TRParen => match openBracket toks 0 i
        Some open => go (open - 1)
        None => i + 1
      _ => i + 1

-- ── Inside a bracket ────────────────────────────────────────────────────────

bracketRule : Site -> Option (Int, ParseDiagnosticKind)
bracketRule site = do
  open <- openBracket site.siteToks site.siteHead site.sitePos
  match peekTok site.siteToks open
    TLParen if peekTok site.siteToks (skipPublic site.siteToks site.siteHead)
        == TProp
      && peekTok site.siteToks site.sitePos == TComma => Some (
      site.sitePos,
      said
        "each parameter of a property has parentheses of its own, as in `prop \"name\" (x : Int) (y : Int) = ...`",
    )
    TLBrace => braceRule site open
    TLParen => parenRule site open
    TLBracket => listRule site
    TLBracketTight => listRule site
    _ => None

listRule : Site -> Option (Int, ParseDiagnosticKind)
listRule site
  | (Some i) <- find openEnded [site.sitePos, site.sitePos - 1] = Some (
    i,
    said "a slice is written `xs.[lo..hi]`, with both ends",
  )
  | isRangeTok (peekTok site.siteToks site.sitePos)
      && isListOpener (peekTok site.siteToks (site.sitePos - 1))
    || peekTok site.siteToks site.sitePos == TRBracket
      && isRangeTok (peekTok site.siteToks (site.sitePos - 1)) = Some (
    site.sitePos,
    said
      "a range has both ends, as in `[1..=9]`, and so does a slice, as in `xs.[1..9]`",
  )
  | peekTok site.siteToks site.sitePos == TIdent "for"
    || between site.siteToks site.siteLine site.sitePos (TIdent "for") = Some (
    optionOr
      site.sitePos
      (firstInAny site.siteToks site.siteLine site.sitePos (TIdent "for")),
    said
      "Medaka has no list comprehensions; write `map (x => ...) xs`, and `filter` for a condition",
  )
  | otherwise = None
  where
    -- the `:` of `xs[1:]`
    openEnded i =
      peekTok site.siteToks i == TColon
        && peekTok site.siteToks (i + 1) == TRBracket

isRangeTok : Token -> Bool
isRangeTok TDotDot = True
isRangeTok TDotDotEq = True
isRangeTok _ = False

isListOpener : Token -> Bool
isListOpener TLBracket = True
isListOpener TLBracketTight = True
isListOpener _ = False

firstInAny : Array Token -> Int -> Int -> Token -> Option Int
firstInAny toks from to t = go from
  where
    go i
      | i > to || i >= arrayLength toks = None
      | peekTok toks i == t = Some i
      | otherwise = go (i + 1)

parenRule : Site -> Int -> Option (Int, ParseDiagnosticKind)
parenRule site open =
  let toks = site.siteToks
  let pos = site.sitePos
  let first = peekTok toks (open + 1)
  if first == TIdent "lambda"
    && isSome (firstInAny toks open (pos + 1) TColon) then
    Some (open + 1, pythonLambda)
  else if first == TPipe && pos == open + 1 then
    Some (pos, said "a lambda is written `x => e`, with no bars around `x`")
  else if peekTok toks pos == TColon
    && open == site.siteHead + 1
    && isNameTok (peekTok toks site.siteHead) then
    Some (pos, parameterType)
  else if peekTok toks pos == TColon
    && peekTok toks (site.siteHead + 1) == TLParen
    && isNameTok (peekTok toks site.siteHead) then
    Some (pos, parameterType)
  else if peekTok toks pos == TEqual
    && isSome (firstInAny toks open pos TFatArrow) then
    Some (
      pos,
      said
        "`=` defines a name and cannot stand in a lambda's body; to change a variable, make it a `Ref` and write `n := !n + 1`",
    )
  else if peekTok toks (pos - 1) == TColon
    && (peekTok toks pos == TLBracket
      || peekTok toks pos == TLBracketTight) then
    Some (pos - 1, consOperator)
  else
    None

pythonLambda : ParseDiagnosticKind
pythonLambda = said "Medaka has no `lambda`; write `x => e`"

parameterType : ParseDiagnosticKind
parameterType =
  said
    "a definition's parameters carry no types; write a signature above it, as in `add : Int -> Int -> Int`"

consOperator : ParseDiagnosticKind
consOperator =
  ForeignForm
    "`:` annotates a type; the list with `x` in front of `xs` is `x :: xs`"
    (Some (":", "::"))

braceRule : Site -> Int -> Option (Int, ParseDiagnosticKind)
braceRule site open =
  let toks = site.siteToks
  let pos = site.sitePos
  let declares = match peekTok toks (skipPublic toks site.siteHead)
    TData => True
    TNewtype => True
    TInterface => True
    _ => False
  if declares then
    None
  else if peekTok toks (open + 1) == TEllipsis then
    Some (
      open + 1,
      said
        "a copy of the record `r` with a field changed is written `{ r | field = value }`",
    )
  else if isMatchHeader toks open then
    Some (
      open,
      said
        "a `match` has no braces; write each `pattern => body` arm on a line of its own, indented below it",
    )
  else if opensBlock toks open then
    Some (
      open,
      said
        "a block has no braces; write its lines indented below the line that opens it",
    )
  else
    fieldColon toks (open + 1) (pos + 1)
      |> map (colon => (colon, colonInBraces (peekTok toks (colon - 1))))

-- What a `:` in braces was to be, by the key before it.
colonInBraces : Token -> ParseDiagnosticKind
colonInBraces key
  | isNameTok key =
    ForeignForm
      "a record's field is given its value with `=`, as in `Point { x = 1 }`"
      (Some (":", "="))
  | otherwise =
    said "a map is written `Map { key => value }`, with `import map.{Map}`"

skipPublic : Array Token -> Int -> Int
skipPublic toks i = match peekTok toks i
  TPublic => skipPublic toks (i + 1)
  TExport => skipPublic toks (i + 1)
  _ => i

-- `main() {`: braces around a definition's body, where its `=` was due.  Those of a
-- pattern have the `=` or another parameter after them.
bodyBraceRule : Site -> Option (Int, ParseDiagnosticKind)
bodyBraceRule site =
  let toks = site.siteToks
  let open = site.sitePos
  let named = peekTok toks site.siteHead
  if peekTok toks open == TLBrace
    && site.siteLine == site.siteHead
    && isNameTok named
    && isNone (firstIn toks site.siteHead open TEqual)
    && endsDefinition toks (closing toks (open + 1)) then
    Some (
      open,
      said (if named == TIdent "main" then
        "a definition has no braces; write `main =`, with its lines indented below it"
      else
        "a definition has no braces; write `=` in place of the `{`, with its lines indented below"),
    )
  else
    None

-- The token after the bracket that closes the one open before [from].
closing : Array Token -> Int -> Int
closing toks from = go from 1
  where
    go i depth
      | depth == 0 || i >= arrayLength toks = i
      | opens (peekTok toks i) = go (i + 1) (depth + 1)
      | closes (peekTok toks i) = go (i + 1) (depth - 1)
      | otherwise = go (i + 1) depth

-- Whether a definition ends before the token [i]: the next line does not go on with its
-- `=` or its guards.
endsDefinition : Array Token -> Int -> Bool
endsDefinition toks i = peekTok toks i == TEof || isLayoutTok (peekTok toks i) && next i
  where
    next j
      | isLayoutTok (peekTok toks j) = next (j + 1)
      | otherwise = not (elem (peekTok toks j) [TEqual, TPipe])

-- Whether the `{` at [open] follows the subject of a `match` on its line; one
-- that follows the `match` itself opens the subject.
isMatchHeader : Array Token -> Int -> Bool
isMatchHeader toks open =
  peekTok toks (open - 1) /= TMatch
    && between toks (lineStart toks open) open TMatch

-- Whether the `{` at [open] stands where a body does and opens on a statement:
-- a record, a map or an update has a name and then one of the marks below.
opensBlock : Array Token -> Int -> Bool
opensBlock toks open =
  elem (peekTok toks (open - 1)) [TEqual, TThen, TElse, TFatArrow]
    && not (elem (peekTok toks (open + 1)) [TRBrace, TPipe])
    && (peekTok toks (open + 1) == TLet
      || isNameTok (peekTok toks (open + 1))
        && not
          (elem (peekTok toks (open + 2)) [
            TEqual, TPipe, TColon, TDot, TComma, TRBrace, TFatArrow, TWith
          ]))

-- The `:` after the first field of the braces that has one.
fieldColon : Array Token -> Int -> Int -> Option Int
fieldColon toks from to = go from
  where
    go i
      | i + 1 >= to || i >= arrayLength toks = None
      | peekTok toks (i + 1) == TColon && isFieldKey (peekTok toks i) =
        Some (i + 1)
      | otherwise =
        firstIn toks i to TComma |> flatMap (comma => go (comma + 1))

isFieldKey : Token -> Bool
isFieldKey (TIdent _) = True
isFieldKey (TString _) = True
isFieldKey _ = False

-- ── Line breaks and blocks ──────────────────────────────────────────────────

layoutRule : Site -> Option (Int, ParseDiagnosticKind)
layoutRule site =
  let toks = site.siteToks
  let pos = site.sitePos
  let at i = peekTok toks i
  if isLayoutTok (at pos) && at (pos - 1) == TColon then
    Some (
      pos - 1,
      ForeignForm
        "a block is opened by its indentation alone; delete this `:`"
        (Some (":", "")),
    )
  else if isLayoutTok (at pos) && at (pos - 1) == TIn then
    Some (
      pos - 1,
      said
        "a `let` on a line of its own takes no `in`; delete it, and the binding is visible in the lines below",
    )
  else if at pos == TIn && isLayoutTok (at (pos - 1)) then
    Some (
      pos,
      said
        "a `let` with its definition on lines of its own takes no `in`; delete it, and indent the body as far as the `let`",
    )
  else if at pos == TIndent && at (pos - 1) == TLet then
    Some (
      pos - 1,
      said
        "each binding has its own `let`, on the same line; write `let a = 1` and then `let b = 2`",
    )
  else if at (pos - 1) == TWhere
    && not (isLayoutTok (at pos))
    && not
      (hasMembers (at site.siteHead) && site.siteLine == site.siteHead) then
    Some (
      pos,
      said "the definitions of a `where` start on the line below it, indented",
    )
  else if at pos == TPipe
    && pos == site.siteLine
    && at (pos - 1) == TIndent
    && at (pos - 2) == TEqual then
    Some (
      pos - 2,
      said
        "guards follow the parameters directly: delete this `=`, as in `f x` and then `| x > 0 = ...` below it",
    )
  else if at pos == TPipe
    && isLayoutTok (at (pos - 1))
    && at (skipPublic toks site.siteHead) == TData then
    Some (
      pos,
      said
        "the cases of a `data` type that take several lines start on the line below its `=`, each with a `|` before it",
    )
  else if at pos == TPipe
    && at (pos - 1) == TIndent
    && isSome (firstInAny toks site.siteHead pos TMatch) then
    Some (
      pos,
      said
        "the arms of a `match` have no `|` before them; delete it, as in `Some x => ...`",
    )
  else
    consPattern site

-- A header whose `where` holds methods, which has a diagnosis of its own.
hasMembers : Token -> Bool
hasMembers TInterface = True
hasMembers TImpl = True
hasMembers _ = False

-- `(x:xs) => …` as a match arm: the arm's failure is at its first token.
consPattern : Site -> Option (Int, ParseDiagnosticKind)
consPattern site =
  let toks = site.siteToks
  let at i = peekTok toks (site.sitePos + i)
  if at 0 == TLParen
    && isPatternAtom (at 1)
    && at 2 == TColon
    && isPatternAtom (at 3)
    && at 4 == TRParen then
    Some (site.sitePos + 2, consOperator)
  else
    None

isPatternAtom : Token -> Bool
isPatternAtom (TIdent _) = True
isPatternAtom TUnderscore = True
isPatternAtom _ = False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "Token" true) (mem "peekTok" false "tokenAt") (mem "isLayoutTok" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnosticKind" true) (mem "renderParseProblem" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "startsWith" false))))
(DData Private "Site" () ((variant "Site" (ConNamed (field "siteToks" (TyApp (TyCon "Array") (TyCon "Token"))) (field "siteOffs" (TyApp (TyCon "Array") (TyCon "Int"))) (field "sitePos" (TyCon "Int")) (field "siteLine" (TyCon "Int")) (field "siteHead" (TyCon "Int"))))) ())
(DTypeSig true "foreignSyntax" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "ParseDiagnosticKind") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))))
(DFunDef false "foreignSyntax" ((PVar "toks") (PVar "offs") (PVar "pos") (PVar "kind")) (EBlock (DoLet false false (PVar "site") (ERecordCreate "Site" ((fa "siteToks" (EVar "toks")) (fa "siteOffs" (EVar "offs")) (fa "sitePos" (EVar "pos")) (fa "siteLine" (EApp (EApp (EVar "lineStart") (EVar "toks")) (EVar "pos"))) (fa "siteHead" (EApp (EApp (EVar "headStart") (EVar "toks")) (EVar "pos")))))) (DoLet false false (PVar "message") (EApp (EVar "renderParseProblem") (EVar "kind"))) (DoLet false false (PVar "rules") (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "expected "))) (EVar "message")) (EApp (EApp (EVar "startsWith") (ELit (LString "unexpected "))) (EVar "message"))) (EListLit (EVar "headRule") (EVar "typeRule") (EVar "lineRule") (EVar "operatorRule") (EVar "spellingRule") (EVar "bracketRule") (EVar "layoutRule")) (EIf (EBinOp "==" (EVar "message") (EVar "recordNeedsCtorMsg")) (EListLit (EVar "headRule") (EVar "bracketRule")) (EIf (EBinOp "==" (EVar "message") (EVar "recordParamMsg")) (EListLit (EVar "headRule") (EVar "bodyBraceRule")) (EIf (EBinOp "==" (EVar "message") (EVar "unnamedDefinitionMsg")) (EListLit (EVar "headRule") (EVar "typeRule")) (EListLit (EVar "headRule"))))))) (DoExpr (EApp (EApp (EVar "findMap") (ELam ((PVar "rule")) (EApp (EVar "rule") (EVar "site")))) (EVar "rules")))))
(DTypeSig true "recordNeedsCtorMsg" (TyCon "String"))
(DFunDef false "recordNeedsCtorMsg" () (ELit (LString "a record is written with its constructor, as in `Point { x, y }`, in a pattern as in an expression")))
(DTypeSig true "recordParamMsg" (TyCon "String"))
(DFunDef false "recordParamMsg" () (ELit (LString "a record pattern names its constructor, in parentheses when it is a parameter: `f (Point { x, y }) = …`")))
(DTypeSig true "unitTypeMsg" (TyCon "String"))
(DFunDef false "unitTypeMsg" () (ELit (LString "`()` is a value, not a type; its type is written `Unit`, and what a function performs goes before its result, as in `main : <Stdout> Unit`")))
(DTypeSig true "unnamedDefinitionMsg" (TyCon "String"))
(DFunDef false "unnamedDefinitionMsg" () (ELit (LString "a top-level definition starts with its name: Medaka has no user-defined operators, and a top-level binding takes no pattern")))
(DTypeSig true "foreignHead" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "foreignHead" ((PVar "toks") (PVar "pos")) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "headStart") (EVar "toks")) (EVar "pos"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "kind")) (ETuple (EVar "head") (EVar "kind")))) (EApp (EApp (EApp (EVar "headWordKind") (EVar "toks")) (EVar "head")) (EVar "pos"))))))
(DTypeSig false "peekTok" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Token"))))
(DFunDef false "peekTok" ((PVar "toks") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "TEof") (EApp (EApp (EVar "tokenAt") (EVar "toks")) (EVar "i"))))
(DTypeSig false "lineStart" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineStart" ((PVar "toks") (PVar "pos")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (ELit (LInt 0)) (EIf (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (EVar "i") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "pos"))))
(DTypeSig false "headStart" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "headStart" ((PVar "toks") (PVar "pos")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth") (PVar "head")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EVar "pos")) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks")))) (EVar "head") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TIndent") () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "head"))) (arm (PCon "TDedent") () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "<=" (EVar "depth") (ELit (LInt 1))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "head")))) (arm (PCon "TNewline") () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EIf (EBinOp "<=" (EVar "depth") (ELit (LInt 0))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "head")))) (arm PWild () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "head")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "said" (TyFun (TyCon "String") (TyCon "ParseDiagnosticKind")))
(DFunDef false "said" ((PVar "message")) (EApp (EApp (EVar "ForeignForm") (EVar "message")) (EVar "None")))
(DTypeSig false "glued" (TyFun (TyCon "Site") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "glued" ((PVar "site") (PVar "i") (PVar "width")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "site") "siteOffs")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "site") "siteOffs")) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EFieldAccess (EVar "site") "siteOffs")) (EVar "width")))))
(DTypeSig false "between" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyCon "Bool"))))))
(DFunDef false "between" ((PVar "toks") (PVar "from") (PVar "to") (PVar "t")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "firstIn") (EVar "toks")) (EVar "from")) (EVar "to")) (EVar "t"))))
(DTypeSig false "firstIn" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "firstIn" ((PVar "toks") (PVar "from") (PVar "to") (PVar "t")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EVar "to")) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks")))) (EVar "None") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EVar "t"))) (EApp (EVar "Some") (EVar "i")) (EIf (EApp (EVar "opens") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "closes") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))) (EApp (EApp (EVar "go") (EVar "from")) (ELit (LInt 0)))))
(DTypeSig false "opens" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "opens" ((PCon "TLParen")) (EVar "True"))
(DFunDef false "opens" ((PCon "TLBracket")) (EVar "True"))
(DFunDef false "opens" ((PCon "TLBracketTight")) (EVar "True"))
(DFunDef false "opens" ((PCon "TLArray")) (EVar "True"))
(DFunDef false "opens" ((PCon "TLBrace")) (EVar "True"))
(DFunDef false "opens" (PWild) (EVar "False"))
(DTypeSig false "closes" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "closes" ((PCon "TRParen")) (EVar "True"))
(DFunDef false "closes" ((PCon "TRBracket")) (EVar "True"))
(DFunDef false "closes" ((PCon "TRArray")) (EVar "True"))
(DFunDef false "closes" ((PCon "TRBrace")) (EVar "True"))
(DFunDef false "closes" (PWild) (EVar "False"))
(DTypeSig false "isNameTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isNameTok" ((PCon "TIdent" PWild)) (EVar "True"))
(DFunDef false "isNameTok" (PWild) (EVar "False"))
(DTypeSig false "isUpperName" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isUpperName" ((PCon "TUpper" PWild)) (EVar "True"))
(DFunDef false "isUpperName" (PWild) (EVar "False"))
(DTypeSig false "openBracket" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "openBracket" ((PVar "toks") (PVar "from") (PVar "pos")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (EVar "from")) (EBinOp "<" (EVar "i") (ELit (LInt 0)))) (EVar "None") (EIf (EApp (EVar "closes") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "opens") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "Some") (EVar "i")) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (ELit (LInt 0)))))
(DTypeSig false "headRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "headRule" ((PVar "site")) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "skipExport") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "siteHead"))) (DoExpr (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EVar "head")) (arm (PCon "TData") () (EApp (EApp (EVar "map") (ELam ((PVar "kind")) (ETuple (EFieldAccess (EVar "site") "sitePos") (EVar "kind")))) (EApp (EApp (EVar "dataKind") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "sitePos")))) (arm PWild () (EApp (EApp (EVar "map") (ELam ((PVar "kind")) (ETuple (EVar "head") (EVar "kind")))) (EApp (EApp (EApp (EVar "headWordKind") (EFieldAccess (EVar "site") "siteToks")) (EVar "head")) (EFieldAccess (EVar "site") "sitePos"))))))))
(DTypeSig false "skipExport" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipExport" ((PVar "toks") (PVar "i")) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TExport") () (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (arm PWild () (EVar "i"))))
(DTypeSig false "headWordKind" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "headWordKind" ((PVar "toks") (PVar "head") (PVar "pos")) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "head")) (arm (PCon "TLet") ((GBool (EBinOp "/=" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "head") (ELit (LInt 1)))) (EVar "TRec")))) (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "a top-level definition takes no `let`; write `x = ...`, or `f x = ...` for a function"))))) (arm (PCon "TImport") () (EApp (EApp (EApp (EVar "importKind") (EVar "toks")) (EVar "head")) (EVar "pos"))) (arm (PCon "TType") () (EApp (EApp (EApp (EVar "typeKind") (EVar "toks")) (EVar "head")) (EVar "pos"))) (arm (PCon "TFunction") ((GBool (EApp (EVar "isNameTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "head") (ELit (LInt 1))))))) (EApp (EVar "Some") (EApp (EVar "functionWord") (ELit (LString "function"))))) (arm (PCon "TDefault") ((GBool (EBinOp "&&" (EBinOp ">" (EVar "pos") (EVar "head")) (EApp (EVar "not") (EApp (EVar "followsDefault") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "head") (ELit (LInt 1))))))))) (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "Medaka has no default export; write `export` on the line above the definition"))))) (arm (PCon "TIdent" (PVar "word")) ((GBool (EBinOp "&&" (EBinOp ">" (EVar "pos") (EVar "head")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "between") (EVar "toks")) (EVar "head")) (EVar "pos")) (EVar "TEqual")))))) (EApp (EApp (EApp (EVar "foreignWordKind") (EVar "word")) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "head") (ELit (LInt 1))))) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "head") (ELit (LInt 2)))))) (arm PWild () (EVar "None"))))
(DTypeSig false "followsDefault" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "followsDefault" ((PCon "TInterface")) (EVar "True"))
(DFunDef false "followsDefault" ((PCon "TImpl")) (EVar "True"))
(DFunDef false "followsDefault" ((PVar "t")) (EApp (EVar "isUpperName") (EVar "t")))
(DTypeSig false "functionWord" (TyFun (TyCon "String") (TyCon "ParseDiagnosticKind")))
(DFunDef false "functionWord" ((PVar "word")) (EApp (EVar "said") (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka has no `")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString "`; write `f x = ...`")))))
(DTypeSig false "foreignWordKind" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "foreignWordKind" ((PVar "word") (PCon "TIdent" PWild) (PVar "after")) (EIf (EApp (EApp (EVar "contains") (EVar "word")) (EListLit (ELit (LString "fn")) (ELit (LString "fun")) (ELit (LString "func")) (ELit (LString "def")) (ELit (LString "sub")))) (EApp (EVar "Some") (EApp (EVar "functionWord") (EVar "word"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "word")) (EListLit (ELit (LString "const")) (ELit (LString "var")) (ELit (LString "val")))) (EBinOp "==" (EVar "after") (EVar "TColon"))) (EApp (EVar "Some") (EApp (EVar "said") (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka has no `")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString "`; write the type on a line of its own, `x : T`, and then `x = ...`"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "foreignWordKind" ((PLit (LString "class")) (PCon "TUpper" PWild) PWild) (EApp (EVar "Some") (EApp (EVar "ForeignKeyword") (ELit (LString "class")))))
(DFunDef false "foreignWordKind" ((PLit (LString "instance")) (PCon "TUpper" PWild) PWild) (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "Medaka has no `instance`; write `impl Eq T where` with the methods indented below it")))))
(DFunDef false "foreignWordKind" ((PLit (LString "trait")) (PCon "TUpper" PWild) PWild) (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "Medaka has no `trait`; write `interface Shape a where` with the method signatures indented below it")))))
(DFunDef false "foreignWordKind" ((PLit (LString "struct")) (PCon "TUpper" PWild) PWild) (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "Medaka has no `struct`; write `data Person = { name : String, age : Int }`")))))
(DFunDef false "foreignWordKind" ((PLit (LString "enum")) (PCon "TUpper" PWild) PWild) (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "Medaka has no `enum`; write `data Shape = Circle Float | Square Float`")))))
(DFunDef false "foreignWordKind" ((PLit (LString "module")) PWild PWild) (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "Medaka has no `module` header; a file is the module of its own name, so delete this line")))))
(DFunDef false "foreignWordKind" ((PVar "word") PWild PWild) (EIf (EApp (EApp (EVar "contains") (EVar "word")) (EListLit (ELit (LString "from")) (ELit (LString "open")) (ELit (LString "use")) (ELit (LString "using")) (ELit (LString "include")) (ELit (LString "require")))) (EApp (EVar "Some") (EApp (EVar "said") (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka has no `")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString "`; write `import list.{sort}` for names of a module, or `import list.*` for all of them"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "importKind" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "importKind" ((PVar "toks") (PVar "head") (PVar "pos")) (EMatch (ETuple (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "head") (ELit (LInt 1)))) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))) (arm (PTuple (PCon "TIdent" (PLit (LString "qualified"))) PWild) () (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "Medaka has no `qualified`; write `import map as M` for an alias"))))) (arm (PTuple (PCon "TIdent" PWild) (PCon "TLParen")) () (EApp (EVar "Some") (EVar "namesInBraces"))) (arm (PTuple (PCon "TUpper" PWild) (PCon "TLParen")) () (EApp (EVar "Some") (EVar "namesInBraces"))) (arm (PTuple (PCon "TIdent" PWild) (PCon "TComma")) () (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "an `import` names one module; write each on a line of its own"))))) (arm (PTuple (PCon "TIdent" PWild) PWild) () (EVar "None")) (arm (PTuple (PCon "TUpper" PWild) PWild) () (EVar "None")) (arm PWild () (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "an import names its module without quotes or a path, and its names after it, as in `import math.{sqrt}`")))))))
(DTypeSig false "namesInBraces" (TyCon "ParseDiagnosticKind"))
(DFunDef false "namesInBraces" () (EApp (EVar "said") (ELit (LString "the names of an import are listed in braces after a dot, as in `import list.{sort}`"))))
(DTypeSig false "typeKind" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "typeKind" ((PVar "toks") (PVar "head") (PVar "pos")) (EMatch (ETuple (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "head") (ELit (LInt 1)))) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))) (arm (PTuple (PCon "TIdent" (PLit (LString "alias"))) PWild) () (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "Medaka has no `type alias`; write `type Name = T`, or `data Name = { field : T }` for a record"))))) (arm (PTuple PWild (PCon "TPipe")) () (EApp (EVar "Some") (EVar "useData"))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "openBracket") (EVar "toks")) (EVar "head")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (arm (PCon "Some" (PVar "open")) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "open")) (EVar "TLBrace")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "open") (ELit (LInt 1)))) (EVar "TEqual"))))) (EApp (EVar "Some") (EVar "useData"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "useData" (TyCon "ParseDiagnosticKind"))
(DFunDef false "useData" () (EApp (EApp (EVar "ForeignForm") (ELit (LString "`type` only renames a type; declare one with constructors or fields as `data`"))) (EApp (EVar "Some") (ETuple (ELit (LString "type")) (ELit (LString "data"))))))
(DTypeSig false "dataKind" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "dataKind" ((PVar "toks") (PVar "pos")) (EMatch (ETuple (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "pos") (ELit (LInt 1))))) (arm (PTuple (PCon "TOf") PWild) () (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "a constructor's fields follow its name with no `of`, as in `Circle Float`"))))) (arm (PTuple (PCon "TNewline") (PCon "TPipe")) () (EApp (EVar "Some") (EVar "constructorWanted"))) (arm (PTuple (PCon "TNewline") (PCon "TEqual")) () (EApp (EVar "Some") (EVar "constructorWanted"))) (arm (PTuple (PCon "TEof") (PCon "TPipe")) () (EApp (EVar "Some") (EVar "constructorWanted"))) (arm (PTuple (PCon "TEof") (PCon "TEqual")) () (EApp (EVar "Some") (EVar "constructorWanted"))) (arm (PTuple (PCon "TIdent" PWild) (PCon "TEqual")) () (EApp (EVar "Some") (EVar "capitalConstructor"))) (arm (PTuple (PCon "TIdent" PWild) (PCon "TPipe")) () (EApp (EVar "Some") (EVar "capitalConstructor"))) (arm PWild () (EVar "None"))))
(DTypeSig false "constructorWanted" (TyCon "ParseDiagnosticKind"))
(DFunDef false "constructorWanted" () (EApp (EVar "said") (ELit (LString "expected a constructor, as in `data T = A | B`"))))
(DTypeSig false "capitalConstructor" (TyCon "ParseDiagnosticKind"))
(DFunDef false "capitalConstructor" () (EApp (EVar "said") (ELit (LString "a constructor's name starts with a capital letter, as in `data T = A | B`"))))
(DTypeSig false "typeRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "typeRule" ((PVar "site")) (EBlock (DoLet false false (PVar "toks") (EFieldAccess (EVar "site") "siteToks")) (DoLet false false (PVar "pos") (EFieldAccess (EVar "site") "sitePos")) (DoLet false false (PVar "head") (EApp (EApp (EVar "skipPublic") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead"))) (DoLet false false (PVar "signature") (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNameTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "head"))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "head") (ELit (LInt 1)))) (EVar "TColon"))) (EBinOp ">" (EVar "pos") (EBinOp "+" (EVar "head") (ELit (LInt 1)))))) (DoLet false false (PVar "isData") (EApp (EApp (EVar "elem") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "head"))) (EListLit (EVar "TData") (EVar "TNewtype")))) (DoLet false false (PVar "at") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "||" (EVar "signature") (EVar "isData")) (EApp (EApp (EVar "elem") (EVar "at")) (EListLit (EVar "TLBracket") (EVar "TLBracketTight")))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "a list's type is written `List Int`, and an array's `Array Int`"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EVar "signature") (EBinOp "==" (EVar "at") (EVar "TLParen"))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "TRParen"))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (EVar "unitTypeMsg")))) (EIf (EBinOp "&&" (EVar "signature") (EBinOp "==" (EVar "at") (EVar "TPipe"))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "a type has no `|`; declare a `data` type with a constructor for each case, as in `data T = A Int | B String`"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EVar "signature") (EBinOp "==" (EVar "at") (EVar "TDot"))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "head") (ELit (LInt 2)))) (EApp (EVar "TIdent") (ELit (LString "forall"))))) (EApp (EVar "Some") (ETuple (EBinOp "+" (EVar "head") (ELit (LInt 2))) (EApp (EVar "said") (ELit (LString "Medaka has no `forall`; a lowercase name in a type is a type variable"))))) (EIf (EBinOp "&&" (EVar "signature") (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TLBrace"))) (EApp (EVar "Some") (ETuple (EBinOp "-" (EVar "pos") (ELit (LInt 1))) (EApp (EVar "said") (ELit (LString "a record type is declared, as in `data Point = { x : Int }`, and written by its name"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "head")) (EVar "TImpl")) (EBinOp "==" (EVar "at") (EVar "TColon"))) (EBinOp "==" (EVar "pos") (EBinOp "+" (EFieldAccess (EVar "site") "siteLine") (ELit (LInt 1))))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "a method in an `impl` takes no signature; its `interface` gives the type"))))) (EVar "None"))))))))))
(DTypeSig false "lineRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "lineRule" ((PVar "site")) (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "siteLine")) (arm (PCon "TIdent" (PLit (LString "elif"))) ((GBool (EBinOp ">" (EFieldAccess (EVar "site") "sitePos") (EFieldAccess (EVar "site") "siteLine")))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "site") "siteLine") (EApp (EVar "ForeignKeyword") (ELit (LString "elif")))))) (arm (PCon "TIf") () (EApp (EApp (EVar "ifRule") (EVar "site")) (EFieldAccess (EVar "site") "siteLine"))) (arm (PCon "TElse") ((GBool (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EBinOp "+" (EFieldAccess (EVar "site") "siteLine") (ELit (LInt 1)))) (EVar "TIf")))) (EApp (EApp (EVar "ifRule") (EVar "site")) (EBinOp "+" (EFieldAccess (EVar "site") "siteLine") (ELit (LInt 1))))) (arm (PCon "TLet") ((GBool (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "sitePos")) (EVar "TLArrow")))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "site") "siteLine") (EApp (EVar "said") (ELit (LString "a line that binds with `<-` takes no `let`; in a `do` block write `x <- e`")))))) (arm PWild () (EApp (EApp (EVar "andThen") (EApp (EVar "openIf") (EVar "site"))) (EApp (EVar "ifRule") (EVar "site"))))))
(DTypeSig false "openIf" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "openIf" ((PVar "site")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EFieldAccess (EVar "site") "siteLine")) (EVar "None") (EIf (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EVar "i")) (EVar "TIf")) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EBinOp "-" (EFieldAccess (EVar "site") "sitePos") (ELit (LInt 1))))))
(DTypeSig false "ifRule" (TyFun (TyCon "Site") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "ifRule" ((PVar "site") (PVar "at")) (EIf (EApp (EApp (EApp (EApp (EVar "between") (EFieldAccess (EVar "site") "siteToks")) (EVar "at")) (EFieldAccess (EVar "site") "sitePos")) (EVar "TThen")) (EVar "None") (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "sitePos")) (EVar "TEqual")) (EApp (EVar "not") (EApp (EVar "inGuard") (EVar "site")))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "site") "sitePos") (EApp (EApp (EVar "ForeignForm") (ELit (LString "`=` defines a name; compare two values with `==`"))) (EApp (EVar "Some") (ETuple (ELit (LString "=")) (ELit (LString "=="))))))) (EIf (EBinOp "||" (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "sitePos"))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "sitePos")) (EVar "TElse"))) (EApp (EVar "Some") (ETuple (EVar "at") (EApp (EVar "said") (ELit (LString "this `if` has no `then`; write `if cond then a else b`, with no `:` or braces"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "inGuard" (TyFun (TyCon "Site") (TyCon "Bool")))
(DFunDef false "inGuard" ((PVar "site")) (EApp (EApp (EApp (EApp (EVar "between") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "siteLine")) (EFieldAccess (EVar "site") "sitePos")) (EVar "TFatArrow")))
(DTypeSig false "operatorRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "operatorRule" ((PVar "site")) (EApp (EApp (EVar "findMap") (ELam ((PVar "row")) (EApp (EApp (EVar "foreignOperator") (EVar "site")) (EVar "row")))) (EListLit (ETuple (EVar "TEqEq") (EVar "TEqual") (ELit (LInt 2)) (ELit (LString "Medaka has no `===`; write `==`"))) (ETuple (EVar "TLt") (EVar "TGt") (ELit (LInt 1)) (ELit (LString "Medaka has no `<>`; write `++`"))) (ETuple (EVar "TLt") (EVar "TPipe") (ELit (LInt 1)) (ELit (LString "Medaka has no `<|`; write `f (g x)`"))) (ETuple (EVar "TSlash") (EVar "TSlash") (ELit (LInt 1)) (EIf (EBinOp "==" (EFieldAccess (EVar "site") "sitePos") (EFieldAccess (EVar "site") "siteLine")) (ELit (LString "Medaka has no `//` comments; write `--`")) (ELit (LString "Medaka has no `//`; `/` between two `Int`s drops the remainder, and a comment starts with `--`")))))))
(DTypeSig false "foreignOperator" (TyFun (TyCon "Site") (TyFun (TyTuple (TyCon "Token") (TyCon "Token") (TyCon "Int") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "foreignOperator" ((PVar "site") (PTuple (PVar "first") (PVar "second") (PVar "width") (PVar "message"))) (ELetGroup ((lgb "startsAt" (clause ((PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EVar "i")) (EVar "first")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "second"))) (EApp (EApp (EApp (EVar "glued") (EVar "site")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "width")))))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EApp (EVar "said") (EVar "message"))))) (EApp (EApp (EVar "find") (EVar "startsAt")) (EListLit (EFieldAccess (EVar "site") "sitePos") (EBinOp "-" (EFieldAccess (EVar "site") "sitePos") (ELit (LInt 1))))))))
(DTypeSig false "spellingRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "spellingRule" ((PVar "site")) (EBlock (DoLet false false (PVar "toks") (EFieldAccess (EVar "site") "siteToks")) (DoLet false false (PVar "pos") (EFieldAccess (EVar "site") "sitePos")) (DoLet false true (PVar "at") (ELam ((PVar "i")) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TEqEq")) (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TEqual"))) (EApp (EApp (EApp (EVar "glued") (EVar "site")) (EVar "pos")) (ELit (LInt 1)))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "Medaka has no `===`; write `==`"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isArith") (EApp (EVar "at") (EVar "pos"))) (EBinOp "==" (EApp (EVar "at") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "TEqual"))) (EApp (EApp (EApp (EVar "glued") (EVar "site")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (ELit (LInt 1)))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "assignOperator") (EApp (EVar "at") (EVar "pos"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TEqual")) (EApp (EVar "isArith") (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))))) (EApp (EApp (EApp (EVar "glued") (EVar "site")) (EVar "pos")) (ELit (LInt 1)))) (EApp (EVar "Some") (ETuple (EBinOp "-" (EVar "pos") (ELit (LInt 1))) (EApp (EVar "assignOperator") (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1))))))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TDot")) (EApp (EVar "isIntTok") (EApp (EVar "at") (EVar "pos")))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "a tuple has no numbered fields; take it apart with `let (a, b) = t`, or use `fst` and `snd`"))))) (EIf (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TArrow")) (EApp (EVar "arrowRule") (EVar "site")) (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TDotDot")) (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TDotDotEq"))) (EApp (EVar "isSome") (EApp (EVar "openParen") (EVar "site")))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "a range is written in brackets, as in `[1..=5]`"))))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EApp (EVar "TIdent") (ELit (LString "when")))) (EApp (EApp (EApp (EApp (EVar "between") (EVar "toks")) (EFieldAccess (EVar "site") "siteLine")) (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "TFatArrow"))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EApp (EVar "ForeignForm") (ELit (LString "a match-arm guard uses `if`, not `when`; write `pat if cond => body`"))) (EApp (EVar "Some") (ETuple (ELit (LString "when")) (ELit (LString "if"))))))) (EVar "None")))))))))))
(DTypeSig false "openParen" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "openParen" ((PVar "site")) (EMatch (EApp (EApp (EApp (EVar "openBracket") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "siteHead")) (EFieldAccess (EVar "site") "sitePos")) (arm (PCon "Some" (PVar "open")) ((GBool (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EVar "open")) (EVar "TLParen")))) (EApp (EVar "Some") (EVar "open"))) (arm PWild () (EVar "None"))))
(DTypeSig false "isArith" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isArith" ((PCon "TPlus")) (EVar "True"))
(DFunDef false "isArith" ((PCon "TMinus")) (EVar "True"))
(DFunDef false "isArith" ((PCon "TMinusTight")) (EVar "True"))
(DFunDef false "isArith" ((PCon "TStar")) (EVar "True"))
(DFunDef false "isArith" ((PCon "TSlash")) (EVar "True"))
(DFunDef false "isArith" (PWild) (EVar "False"))
(DTypeSig false "isIntTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isIntTok" ((PCon "TInt" PWild PWild)) (EVar "True"))
(DFunDef false "isIntTok" (PWild) (EVar "False"))
(DTypeSig false "assignOperator" (TyFun (TyCon "Token") (TyCon "ParseDiagnosticKind")))
(DFunDef false "assignOperator" ((PVar "t")) (EBlock (DoLet false false (PVar "op") (EMatch (EVar "t") (arm (PCon "TPlus") () (ELit (LString "+"))) (arm (PCon "TStar") () (ELit (LString "*"))) (arm (PCon "TSlash") () (ELit (LString "/"))) (arm PWild () (ELit (LString "-"))))) (DoExpr (EApp (EVar "said") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka has no `")) (EApp (EVar "$core.display") (EVar "op"))) (ELit (LString "=`; make `x` a `Ref` and write `x := !x "))) (EApp (EVar "$core.display") (EVar "op"))) (ELit (LString " n`")))))))
(DTypeSig false "arrowRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "arrowRule" ((PVar "site")) (EBlock (DoLet false false (PVar "toks") (EFieldAccess (EVar "site") "siteToks")) (DoLet false false (PVar "first") (EApp (EApp (EVar "parametersStart") (EVar "toks")) (EBinOp "-" (EFieldAccess (EVar "site") "sitePos") (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "first") (EFieldAccess (EVar "site") "sitePos")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "between") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead")) (EFieldAccess (EVar "site") "sitePos")) (EVar "TColon")))) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EVar "TLParen")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EVar "TEqual")))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "site") "sitePos") (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "first")) (arm (PCon "TIdent" (PVar "word")) ((GBool (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "word")) (EListLit (ELit (LString "fun")) (ELit (LString "fn")))) (EBinOp "<" (EBinOp "+" (EVar "first") (ELit (LInt 1))) (EFieldAccess (EVar "site") "sitePos"))))) (EApp (EVar "said") (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka has no `")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString "`; write a lambda as `x => e`"))))) (arm (PVar "bound") ((GBool (EBinOp "&&" (EBinOp "==" (EBinOp "+" (EVar "first") (ELit (LInt 1))) (EFieldAccess (EVar "site") "sitePos")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "firstInAny") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead")) (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EVar "bound")))))) (EApp (EApp (EVar "ForeignForm") (ELit (LString "a field is read with `.`, as in `p.x`"))) (EApp (EVar "Some") (ETuple (ELit (LString "->")) (ELit (LString ".")))))) (arm PWild () (EApp (EApp (EVar "ForeignForm") (ELit (LString "a lambda is written `x => e`, with `=>`"))) (EApp (EVar "Some") (ETuple (ELit (LString "->")) (ELit (LString "=>"))))))))) (EVar "None")))))
(DTypeSig false "parametersStart" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "parametersStart" ((PVar "toks") (PVar "last")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TIdent" PWild) () (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (arm (PCon "TUnderscore") () (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (arm (PCon "TRParen") () (EMatch (EApp (EApp (EApp (EVar "openBracket") (EVar "toks")) (ELit (LInt 0))) (EVar "i")) (arm (PCon "Some" (PVar "open")) () (EApp (EVar "go") (EBinOp "-" (EVar "open") (ELit (LInt 1))))) (arm (PCon "None") () (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (arm PWild () (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))) (EApp (EVar "go") (EVar "last"))))
(DTypeSig false "bracketRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "bracketRule" ((PVar "site")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "openBracket") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "siteHead")) (EFieldAccess (EVar "site") "sitePos"))) (ELam ((PVar "open")) (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EVar "open")) (arm (PCon "TLParen") ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EApp (EApp (EVar "skipPublic") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "siteHead"))) (EVar "TProp")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "sitePos")) (EVar "TComma"))))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "site") "sitePos") (EApp (EVar "said") (ELit (LString "each parameter of a property has parentheses of its own, as in `prop \"name\" (x : Int) (y : Int) = ...`")))))) (arm (PCon "TLBrace") () (EApp (EApp (EVar "braceRule") (EVar "site")) (EVar "open"))) (arm (PCon "TLParen") () (EApp (EApp (EVar "parenRule") (EVar "site")) (EVar "open"))) (arm (PCon "TLBracket") () (EApp (EVar "listRule") (EVar "site"))) (arm (PCon "TLBracketTight") () (EApp (EVar "listRule") (EVar "site"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "listRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "listRule" ((PVar "site")) (ELetGroup ((lgb "openEnded" (clause ((PVar "i")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EVar "i")) (EVar "TColon")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "TRBracket")))))) (EMatch (EApp (EApp (EVar "find") (EVar "openEnded")) (EListLit (EFieldAccess (EVar "site") "sitePos") (EBinOp "-" (EFieldAccess (EVar "site") "sitePos") (ELit (LInt 1))))) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EVar "said") (ELit (LString "a slice is written `xs.[lo..hi]`, with both ends")))))) (arm (PVar "$guard$miss") () (EIf (EBinOp "||" (EBinOp "&&" (EApp (EVar "isRangeTok") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "sitePos"))) (EApp (EVar "isListOpener") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EBinOp "-" (EFieldAccess (EVar "site") "sitePos") (ELit (LInt 1)))))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "sitePos")) (EVar "TRBracket")) (EApp (EVar "isRangeTok") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EBinOp "-" (EFieldAccess (EVar "site") "sitePos") (ELit (LInt 1))))))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "site") "sitePos") (EApp (EVar "said") (ELit (LString "a range has both ends, as in `[1..=9]`, and so does a slice, as in `xs.[1..9]`"))))) (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "sitePos")) (EApp (EVar "TIdent") (ELit (LString "for")))) (EApp (EApp (EApp (EApp (EVar "between") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "siteLine")) (EFieldAccess (EVar "site") "sitePos")) (EApp (EVar "TIdent") (ELit (LString "for"))))) (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "site") "sitePos")) (EApp (EApp (EApp (EApp (EVar "firstInAny") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "siteLine")) (EFieldAccess (EVar "site") "sitePos")) (EApp (EVar "TIdent") (ELit (LString "for"))))) (EApp (EVar "said") (ELit (LString "Medaka has no list comprehensions; write `map (x => ...) xs`, and `filter` for a condition"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "isRangeTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isRangeTok" ((PCon "TDotDot")) (EVar "True"))
(DFunDef false "isRangeTok" ((PCon "TDotDotEq")) (EVar "True"))
(DFunDef false "isRangeTok" (PWild) (EVar "False"))
(DTypeSig false "isListOpener" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isListOpener" ((PCon "TLBracket")) (EVar "True"))
(DFunDef false "isListOpener" ((PCon "TLBracketTight")) (EVar "True"))
(DFunDef false "isListOpener" (PWild) (EVar "False"))
(DTypeSig false "firstInAny" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "firstInAny" ((PVar "toks") (PVar "from") (PVar "to") (PVar "t")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "||" (EBinOp ">" (EVar "i") (EVar "to")) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks")))) (EVar "None") (EIf (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EVar "t")) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "from"))))
(DTypeSig false "parenRule" (TyFun (TyCon "Site") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "parenRule" ((PVar "site") (PVar "open")) (EBlock (DoLet false false (PVar "toks") (EFieldAccess (EVar "site") "siteToks")) (DoLet false false (PVar "pos") (EFieldAccess (EVar "site") "sitePos")) (DoLet false false (PVar "first") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "open") (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "first") (EApp (EVar "TIdent") (ELit (LString "lambda")))) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "firstInAny") (EVar "toks")) (EVar "open")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "TColon")))) (EApp (EVar "Some") (ETuple (EBinOp "+" (EVar "open") (ELit (LInt 1))) (EVar "pythonLambda"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "first") (EVar "TPipe")) (EBinOp "==" (EVar "pos") (EBinOp "+" (EVar "open") (ELit (LInt 1))))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "a lambda is written `x => e`, with no bars around `x`"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (EVar "TColon")) (EBinOp "==" (EVar "open") (EBinOp "+" (EFieldAccess (EVar "site") "siteHead") (ELit (LInt 1))))) (EApp (EVar "isNameTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead")))) (EApp (EVar "Some") (ETuple (EVar "pos") (EVar "parameterType"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (EVar "TColon")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EFieldAccess (EVar "site") "siteHead") (ELit (LInt 1)))) (EVar "TLParen"))) (EApp (EVar "isNameTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead")))) (EApp (EVar "Some") (ETuple (EVar "pos") (EVar "parameterType"))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (EVar "TEqual")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "firstInAny") (EVar "toks")) (EVar "open")) (EVar "pos")) (EVar "TFatArrow")))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "`=` defines a name and cannot stand in a lambda's body; to change a variable, make it a `Ref` and write `n := !n + 1`"))))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TColon")) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (EVar "TLBracket")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (EVar "TLBracketTight")))) (EApp (EVar "Some") (ETuple (EBinOp "-" (EVar "pos") (ELit (LInt 1))) (EVar "consOperator"))) (EVar "None"))))))))))
(DTypeSig false "pythonLambda" (TyCon "ParseDiagnosticKind"))
(DFunDef false "pythonLambda" () (EApp (EVar "said") (ELit (LString "Medaka has no `lambda`; write `x => e`"))))
(DTypeSig false "parameterType" (TyCon "ParseDiagnosticKind"))
(DFunDef false "parameterType" () (EApp (EVar "said") (ELit (LString "a definition's parameters carry no types; write a signature above it, as in `add : Int -> Int -> Int`"))))
(DTypeSig false "consOperator" (TyCon "ParseDiagnosticKind"))
(DFunDef false "consOperator" () (EApp (EApp (EVar "ForeignForm") (ELit (LString "`:` annotates a type; the list with `x` in front of `xs` is `x :: xs`"))) (EApp (EVar "Some") (ETuple (ELit (LString ":")) (ELit (LString "::"))))))
(DTypeSig false "braceRule" (TyFun (TyCon "Site") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "braceRule" ((PVar "site") (PVar "open")) (EBlock (DoLet false false (PVar "toks") (EFieldAccess (EVar "site") "siteToks")) (DoLet false false (PVar "pos") (EFieldAccess (EVar "site") "sitePos")) (DoLet false false (PVar "declares") (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EApp (EApp (EVar "skipPublic") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead"))) (arm (PCon "TData") () (EVar "True")) (arm (PCon "TNewtype") () (EVar "True")) (arm (PCon "TInterface") () (EVar "True")) (arm PWild () (EVar "False")))) (DoExpr (EIf (EVar "declares") (EVar "None") (EIf (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "open") (ELit (LInt 1)))) (EVar "TEllipsis")) (EApp (EVar "Some") (ETuple (EBinOp "+" (EVar "open") (ELit (LInt 1))) (EApp (EVar "said") (ELit (LString "a copy of the record `r` with a field changed is written `{ r | field = value }`"))))) (EIf (EApp (EApp (EVar "isMatchHeader") (EVar "toks")) (EVar "open")) (EApp (EVar "Some") (ETuple (EVar "open") (EApp (EVar "said") (ELit (LString "a `match` has no braces; write each `pattern => body` arm on a line of its own, indented below it"))))) (EIf (EApp (EApp (EVar "opensBlock") (EVar "toks")) (EVar "open")) (EApp (EVar "Some") (ETuple (EVar "open") (EApp (EVar "said") (ELit (LString "a block has no braces; write its lines indented below the line that opens it"))))) (EBinOp "|>" (EApp (EApp (EApp (EVar "fieldColon") (EVar "toks")) (EBinOp "+" (EVar "open") (ELit (LInt 1)))) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EApp (EVar "map") (ELam ((PVar "colon")) (ETuple (EVar "colon") (EApp (EVar "colonInBraces") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "colon") (ELit (LInt 1))))))))))))))))
(DTypeSig false "colonInBraces" (TyFun (TyCon "Token") (TyCon "ParseDiagnosticKind")))
(DFunDef false "colonInBraces" ((PVar "key")) (EIf (EApp (EVar "isNameTok") (EVar "key")) (EApp (EApp (EVar "ForeignForm") (ELit (LString "a record's field is given its value with `=`, as in `Point { x = 1 }`"))) (EApp (EVar "Some") (ETuple (ELit (LString ":")) (ELit (LString "="))))) (EIf (EVar "otherwise") (EApp (EVar "said") (ELit (LString "a map is written `Map { key => value }`, with `import map.{Map}`"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipPublic" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipPublic" ((PVar "toks") (PVar "i")) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TPublic") () (EApp (EApp (EVar "skipPublic") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm (PCon "TExport") () (EApp (EApp (EVar "skipPublic") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm PWild () (EVar "i"))))
(DTypeSig false "bodyBraceRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "bodyBraceRule" ((PVar "site")) (EBlock (DoLet false false (PVar "toks") (EFieldAccess (EVar "site") "siteToks")) (DoLet false false (PVar "open") (EFieldAccess (EVar "site") "sitePos")) (DoLet false false (PVar "named") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "open")) (EVar "TLBrace")) (EBinOp "==" (EFieldAccess (EVar "site") "siteLine") (EFieldAccess (EVar "site") "siteHead"))) (EApp (EVar "isNameTok") (EVar "named"))) (EApp (EVar "isNone") (EApp (EApp (EApp (EApp (EVar "firstIn") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead")) (EVar "open")) (EVar "TEqual")))) (EApp (EApp (EVar "endsDefinition") (EVar "toks")) (EApp (EApp (EVar "closing") (EVar "toks")) (EBinOp "+" (EVar "open") (ELit (LInt 1)))))) (EApp (EVar "Some") (ETuple (EVar "open") (EApp (EVar "said") (EIf (EBinOp "==" (EVar "named") (EApp (EVar "TIdent") (ELit (LString "main")))) (ELit (LString "a definition has no braces; write `main =`, with its lines indented below it")) (ELit (LString "a definition has no braces; write `=` in place of the `{`, with its lines indented below")))))) (EVar "None")))))
(DTypeSig false "closing" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "closing" ((PVar "toks") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth")) (EIf (EBinOp "||" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks")))) (EVar "i") (EIf (EApp (EVar "opens") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "closes") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "go") (EVar "from")) (ELit (LInt 1)))))
(DTypeSig false "endsDefinition" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "endsDefinition" ((PVar "toks") (PVar "i")) (ELetGroup ((lgb "next" (clause ((PVar "j")) (EIf (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j"))) (EApp (EVar "next") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EVar "not") (EApp (EApp (EVar "elem") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j"))) (EListLit (EVar "TEqual") (EVar "TPipe")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EVar "TEof")) (EBinOp "&&" (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "next") (EVar "i"))))))
(DTypeSig false "isMatchHeader" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isMatchHeader" ((PVar "toks") (PVar "open")) (EBinOp "&&" (EBinOp "/=" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "open") (ELit (LInt 1)))) (EVar "TMatch")) (EApp (EApp (EApp (EApp (EVar "between") (EVar "toks")) (EApp (EApp (EVar "lineStart") (EVar "toks")) (EVar "open"))) (EVar "open")) (EVar "TMatch"))))
(DTypeSig false "opensBlock" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "opensBlock" ((PVar "toks") (PVar "open")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "elem") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "open") (ELit (LInt 1))))) (EListLit (EVar "TEqual") (EVar "TThen") (EVar "TElse") (EVar "TFatArrow"))) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "open") (ELit (LInt 1))))) (EListLit (EVar "TRBrace") (EVar "TPipe"))))) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "open") (ELit (LInt 1)))) (EVar "TLet")) (EBinOp "&&" (EApp (EVar "isNameTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "open") (ELit (LInt 1))))) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "open") (ELit (LInt 2))))) (EListLit (EVar "TEqual") (EVar "TPipe") (EVar "TColon") (EVar "TDot") (EVar "TComma") (EVar "TRBrace") (EVar "TFatArrow") (EVar "TWith"))))))))
(DTypeSig false "fieldColon" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "fieldColon" ((PVar "toks") (PVar "from") (PVar "to")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "||" (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "to")) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks")))) (EVar "None") (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "TColon")) (EApp (EVar "isFieldKey") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EVar "Some") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "firstIn") (EVar "toks")) (EVar "i")) (EVar "to")) (EVar "TComma")) (EApp (EVar "flatMap") (ELam ((PVar "comma")) (EApp (EVar "go") (EBinOp "+" (EVar "comma") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "from"))))
(DTypeSig false "isFieldKey" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isFieldKey" ((PCon "TIdent" PWild)) (EVar "True"))
(DFunDef false "isFieldKey" ((PCon "TString" PWild)) (EVar "True"))
(DFunDef false "isFieldKey" (PWild) (EVar "False"))
(DTypeSig false "layoutRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "layoutRule" ((PVar "site")) (EBlock (DoLet false false (PVar "toks") (EFieldAccess (EVar "site") "siteToks")) (DoLet false false (PVar "pos") (EFieldAccess (EVar "site") "sitePos")) (DoLet false true (PVar "at") (ELam ((PVar "i")) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isLayoutTok") (EApp (EVar "at") (EVar "pos"))) (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TColon"))) (EApp (EVar "Some") (ETuple (EBinOp "-" (EVar "pos") (ELit (LInt 1))) (EApp (EApp (EVar "ForeignForm") (ELit (LString "a block is opened by its indentation alone; delete this `:`"))) (EApp (EVar "Some") (ETuple (ELit (LString ":")) (ELit (LString ""))))))) (EIf (EBinOp "&&" (EApp (EVar "isLayoutTok") (EApp (EVar "at") (EVar "pos"))) (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TIn"))) (EApp (EVar "Some") (ETuple (EBinOp "-" (EVar "pos") (ELit (LInt 1))) (EApp (EVar "said") (ELit (LString "a `let` on a line of its own takes no `in`; delete it, and the binding is visible in the lines below"))))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TIn")) (EApp (EVar "isLayoutTok") (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "a `let` with its definition on lines of its own takes no `in`; delete it, and indent the body as far as the `let`"))))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TIndent")) (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TLet"))) (EApp (EVar "Some") (ETuple (EBinOp "-" (EVar "pos") (ELit (LInt 1))) (EApp (EVar "said") (ELit (LString "each binding has its own `let`, on the same line; write `let a = 1` and then `let b = 2`"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TWhere")) (EApp (EVar "not") (EApp (EVar "isLayoutTok") (EApp (EVar "at") (EVar "pos"))))) (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "hasMembers") (EApp (EVar "at") (EFieldAccess (EVar "site") "siteHead"))) (EBinOp "==" (EFieldAccess (EVar "site") "siteLine") (EFieldAccess (EVar "site") "siteHead"))))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "the definitions of a `where` start on the line below it, indented"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TPipe")) (EBinOp "==" (EVar "pos") (EFieldAccess (EVar "site") "siteLine"))) (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TIndent"))) (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 2)))) (EVar "TEqual"))) (EApp (EVar "Some") (ETuple (EBinOp "-" (EVar "pos") (ELit (LInt 2))) (EApp (EVar "said") (ELit (LString "guards follow the parameters directly: delete this `=`, as in `f x` and then `| x > 0 = ...` below it"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TPipe")) (EApp (EVar "isLayoutTok") (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))))) (EBinOp "==" (EApp (EVar "at") (EApp (EApp (EVar "skipPublic") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead"))) (EVar "TData"))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "the cases of a `data` type that take several lines start on the line below its `=`, each with a `|` before it"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TPipe")) (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TIndent"))) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "firstInAny") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead")) (EVar "pos")) (EVar "TMatch")))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "the arms of a `match` have no `|` before them; delete it, as in `Some x => ...`"))))) (EApp (EVar "consPattern") (EVar "site")))))))))))))
(DTypeSig false "hasMembers" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "hasMembers" ((PCon "TInterface")) (EVar "True"))
(DFunDef false "hasMembers" ((PCon "TImpl")) (EVar "True"))
(DFunDef false "hasMembers" (PWild) (EVar "False"))
(DTypeSig false "consPattern" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "consPattern" ((PVar "site")) (EBlock (DoLet false false (PVar "toks") (EFieldAccess (EVar "site") "siteToks")) (DoLet false true (PVar "at") (ELam ((PVar "i")) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EFieldAccess (EVar "site") "sitePos") (EVar "i"))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (ELit (LInt 0))) (EVar "TLParen")) (EApp (EVar "isPatternAtom") (EApp (EVar "at") (ELit (LInt 1))))) (EBinOp "==" (EApp (EVar "at") (ELit (LInt 2))) (EVar "TColon"))) (EApp (EVar "isPatternAtom") (EApp (EVar "at") (ELit (LInt 3))))) (EBinOp "==" (EApp (EVar "at") (ELit (LInt 4))) (EVar "TRParen"))) (EApp (EVar "Some") (ETuple (EBinOp "+" (EFieldAccess (EVar "site") "sitePos") (ELit (LInt 2))) (EVar "consOperator"))) (EVar "None")))))
(DTypeSig false "isPatternAtom" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isPatternAtom" ((PCon "TIdent" PWild)) (EVar "True"))
(DFunDef false "isPatternAtom" ((PCon "TUnderscore")) (EVar "True"))
(DFunDef false "isPatternAtom" (PWild) (EVar "False"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "Token" true) (mem "peekTok" false "tokenAt") (mem "isLayoutTok" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnosticKind" true) (mem "renderParseProblem" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "startsWith" false))))
(DData Private "Site" () ((variant "Site" (ConNamed (field "siteToks" (TyApp (TyCon "Array") (TyCon "Token"))) (field "siteOffs" (TyApp (TyCon "Array") (TyCon "Int"))) (field "sitePos" (TyCon "Int")) (field "siteLine" (TyCon "Int")) (field "siteHead" (TyCon "Int"))))) ())
(DTypeSig true "foreignSyntax" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "ParseDiagnosticKind") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))))
(DFunDef false "foreignSyntax" ((PVar "toks") (PVar "offs") (PVar "pos") (PVar "kind")) (EBlock (DoLet false false (PVar "site") (ERecordCreate "Site" ((fa "siteToks" (EVar "toks")) (fa "siteOffs" (EVar "offs")) (fa "sitePos" (EVar "pos")) (fa "siteLine" (EApp (EApp (EVar "lineStart") (EVar "toks")) (EVar "pos"))) (fa "siteHead" (EApp (EApp (EVar "headStart") (EVar "toks")) (EVar "pos")))))) (DoLet false false (PVar "message") (EApp (EVar "renderParseProblem") (EVar "kind"))) (DoLet false false (PVar "rules") (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "expected "))) (EVar "message")) (EApp (EApp (EVar "startsWith") (ELit (LString "unexpected "))) (EVar "message"))) (EListLit (EVar "headRule") (EVar "typeRule") (EVar "lineRule") (EVar "operatorRule") (EVar "spellingRule") (EVar "bracketRule") (EVar "layoutRule")) (EIf (EBinOp "==" (EVar "message") (EVar "recordNeedsCtorMsg")) (EListLit (EVar "headRule") (EVar "bracketRule")) (EIf (EBinOp "==" (EVar "message") (EVar "recordParamMsg")) (EListLit (EVar "headRule") (EVar "bodyBraceRule")) (EIf (EBinOp "==" (EVar "message") (EVar "unnamedDefinitionMsg")) (EListLit (EVar "headRule") (EVar "typeRule")) (EListLit (EVar "headRule"))))))) (DoExpr (EApp (EApp (EVar "findMap") (ELam ((PVar "rule")) (EApp (EVar "rule") (EVar "site")))) (EVar "rules")))))
(DTypeSig true "recordNeedsCtorMsg" (TyCon "String"))
(DFunDef false "recordNeedsCtorMsg" () (ELit (LString "a record is written with its constructor, as in `Point { x, y }`, in a pattern as in an expression")))
(DTypeSig true "recordParamMsg" (TyCon "String"))
(DFunDef false "recordParamMsg" () (ELit (LString "a record pattern names its constructor, in parentheses when it is a parameter: `f (Point { x, y }) = …`")))
(DTypeSig true "unitTypeMsg" (TyCon "String"))
(DFunDef false "unitTypeMsg" () (ELit (LString "`()` is a value, not a type; its type is written `Unit`, and what a function performs goes before its result, as in `main : <Stdout> Unit`")))
(DTypeSig true "unnamedDefinitionMsg" (TyCon "String"))
(DFunDef false "unnamedDefinitionMsg" () (ELit (LString "a top-level definition starts with its name: Medaka has no user-defined operators, and a top-level binding takes no pattern")))
(DTypeSig true "foreignHead" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "foreignHead" ((PVar "toks") (PVar "pos")) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "headStart") (EVar "toks")) (EVar "pos"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "kind")) (ETuple (EVar "head") (EVar "kind")))) (EApp (EApp (EApp (EVar "headWordKind") (EVar "toks")) (EVar "head")) (EVar "pos"))))))
(DTypeSig false "peekTok" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Token"))))
(DFunDef false "peekTok" ((PVar "toks") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "TEof") (EApp (EApp (EVar "tokenAt") (EVar "toks")) (EVar "i"))))
(DTypeSig false "lineStart" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineStart" ((PVar "toks") (PVar "pos")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (ELit (LInt 0)) (EIf (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (EVar "i") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "pos"))))
(DTypeSig false "headStart" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "headStart" ((PVar "toks") (PVar "pos")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth") (PVar "head")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EVar "pos")) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks")))) (EVar "head") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TIndent") () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "head"))) (arm (PCon "TDedent") () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "<=" (EVar "depth") (ELit (LInt 1))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "head")))) (arm (PCon "TNewline") () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EIf (EBinOp "<=" (EVar "depth") (ELit (LInt 0))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "head")))) (arm PWild () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "head")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "said" (TyFun (TyCon "String") (TyCon "ParseDiagnosticKind")))
(DFunDef false "said" ((PVar "message")) (EApp (EApp (EVar "ForeignForm") (EVar "message")) (EVar "None")))
(DTypeSig false "glued" (TyFun (TyCon "Site") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "glued" ((PVar "site") (PVar "i") (PVar "width")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "site") "siteOffs")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "site") "siteOffs")) (EBinOp "+" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EFieldAccess (EVar "site") "siteOffs")) (EVar "width")))))
(DTypeSig false "between" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyCon "Bool"))))))
(DFunDef false "between" ((PVar "toks") (PVar "from") (PVar "to") (PVar "t")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "firstIn") (EVar "toks")) (EVar "from")) (EVar "to")) (EVar "t"))))
(DTypeSig false "firstIn" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "firstIn" ((PVar "toks") (PVar "from") (PVar "to") (PVar "t")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EVar "to")) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks")))) (EVar "None") (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EVar "t"))) (EApp (EVar "Some") (EVar "i")) (EIf (EApp (EVar "opens") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "closes") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))) (EApp (EApp (EVar "go") (EVar "from")) (ELit (LInt 0)))))
(DTypeSig false "opens" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "opens" ((PCon "TLParen")) (EVar "True"))
(DFunDef false "opens" ((PCon "TLBracket")) (EVar "True"))
(DFunDef false "opens" ((PCon "TLBracketTight")) (EVar "True"))
(DFunDef false "opens" ((PCon "TLArray")) (EVar "True"))
(DFunDef false "opens" ((PCon "TLBrace")) (EVar "True"))
(DFunDef false "opens" (PWild) (EVar "False"))
(DTypeSig false "closes" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "closes" ((PCon "TRParen")) (EVar "True"))
(DFunDef false "closes" ((PCon "TRBracket")) (EVar "True"))
(DFunDef false "closes" ((PCon "TRArray")) (EVar "True"))
(DFunDef false "closes" ((PCon "TRBrace")) (EVar "True"))
(DFunDef false "closes" (PWild) (EVar "False"))
(DTypeSig false "isNameTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isNameTok" ((PCon "TIdent" PWild)) (EVar "True"))
(DFunDef false "isNameTok" (PWild) (EVar "False"))
(DTypeSig false "isUpperName" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isUpperName" ((PCon "TUpper" PWild)) (EVar "True"))
(DFunDef false "isUpperName" (PWild) (EVar "False"))
(DTypeSig false "openBracket" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "openBracket" ((PVar "toks") (PVar "from") (PVar "pos")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (EVar "from")) (EBinOp "<" (EVar "i") (ELit (LInt 0)))) (EVar "None") (EIf (EApp (EVar "closes") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "opens") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "Some") (EVar "i")) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (ELit (LInt 0)))))
(DTypeSig false "headRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "headRule" ((PVar "site")) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "skipExport") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "siteHead"))) (DoExpr (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EVar "head")) (arm (PCon "TData") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "kind")) (ETuple (EFieldAccess (EVar "site") "sitePos") (EVar "kind")))) (EApp (EApp (EVar "dataKind") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "sitePos")))) (arm PWild () (EApp (EApp (EMethodRef "map") (ELam ((PVar "kind")) (ETuple (EVar "head") (EVar "kind")))) (EApp (EApp (EApp (EVar "headWordKind") (EFieldAccess (EVar "site") "siteToks")) (EVar "head")) (EFieldAccess (EVar "site") "sitePos"))))))))
(DTypeSig false "skipExport" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipExport" ((PVar "toks") (PVar "i")) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TExport") () (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (arm PWild () (EVar "i"))))
(DTypeSig false "headWordKind" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "headWordKind" ((PVar "toks") (PVar "head") (PVar "pos")) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "head")) (arm (PCon "TLet") ((GBool (EBinOp "/=" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "head") (ELit (LInt 1)))) (EVar "TRec")))) (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "a top-level definition takes no `let`; write `x = ...`, or `f x = ...` for a function"))))) (arm (PCon "TImport") () (EApp (EApp (EApp (EVar "importKind") (EVar "toks")) (EVar "head")) (EVar "pos"))) (arm (PCon "TType") () (EApp (EApp (EApp (EVar "typeKind") (EVar "toks")) (EVar "head")) (EVar "pos"))) (arm (PCon "TFunction") ((GBool (EApp (EVar "isNameTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "head") (ELit (LInt 1))))))) (EApp (EVar "Some") (EApp (EVar "functionWord") (ELit (LString "function"))))) (arm (PCon "TDefault") ((GBool (EBinOp "&&" (EBinOp ">" (EVar "pos") (EVar "head")) (EApp (EVar "not") (EApp (EVar "followsDefault") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "head") (ELit (LInt 1))))))))) (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "Medaka has no default export; write `export` on the line above the definition"))))) (arm (PCon "TIdent" (PVar "word")) ((GBool (EBinOp "&&" (EBinOp ">" (EVar "pos") (EVar "head")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "between") (EVar "toks")) (EVar "head")) (EVar "pos")) (EVar "TEqual")))))) (EApp (EApp (EApp (EVar "foreignWordKind") (EVar "word")) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "head") (ELit (LInt 1))))) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "head") (ELit (LInt 2)))))) (arm PWild () (EVar "None"))))
(DTypeSig false "followsDefault" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "followsDefault" ((PCon "TInterface")) (EVar "True"))
(DFunDef false "followsDefault" ((PCon "TImpl")) (EVar "True"))
(DFunDef false "followsDefault" ((PVar "t")) (EApp (EVar "isUpperName") (EVar "t")))
(DTypeSig false "functionWord" (TyFun (TyCon "String") (TyCon "ParseDiagnosticKind")))
(DFunDef false "functionWord" ((PVar "word")) (EApp (EVar "said") (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka has no `")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString "`; write `f x = ...`")))))
(DTypeSig false "foreignWordKind" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "foreignWordKind" ((PVar "word") (PCon "TIdent" PWild) (PVar "after")) (EIf (EApp (EApp (EVar "contains") (EVar "word")) (EListLit (ELit (LString "fn")) (ELit (LString "fun")) (ELit (LString "func")) (ELit (LString "def")) (ELit (LString "sub")))) (EApp (EVar "Some") (EApp (EVar "functionWord") (EVar "word"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "word")) (EListLit (ELit (LString "const")) (ELit (LString "var")) (ELit (LString "val")))) (EBinOp "==" (EVar "after") (EVar "TColon"))) (EApp (EVar "Some") (EApp (EVar "said") (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka has no `")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString "`; write the type on a line of its own, `x : T`, and then `x = ...`"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "foreignWordKind" ((PLit (LString "class")) (PCon "TUpper" PWild) PWild) (EApp (EVar "Some") (EApp (EVar "ForeignKeyword") (ELit (LString "class")))))
(DFunDef false "foreignWordKind" ((PLit (LString "instance")) (PCon "TUpper" PWild) PWild) (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "Medaka has no `instance`; write `impl Eq T where` with the methods indented below it")))))
(DFunDef false "foreignWordKind" ((PLit (LString "trait")) (PCon "TUpper" PWild) PWild) (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "Medaka has no `trait`; write `interface Shape a where` with the method signatures indented below it")))))
(DFunDef false "foreignWordKind" ((PLit (LString "struct")) (PCon "TUpper" PWild) PWild) (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "Medaka has no `struct`; write `data Person = { name : String, age : Int }`")))))
(DFunDef false "foreignWordKind" ((PLit (LString "enum")) (PCon "TUpper" PWild) PWild) (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "Medaka has no `enum`; write `data Shape = Circle Float | Square Float`")))))
(DFunDef false "foreignWordKind" ((PLit (LString "module")) PWild PWild) (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "Medaka has no `module` header; a file is the module of its own name, so delete this line")))))
(DFunDef false "foreignWordKind" ((PVar "word") PWild PWild) (EIf (EApp (EApp (EVar "contains") (EVar "word")) (EListLit (ELit (LString "from")) (ELit (LString "open")) (ELit (LString "use")) (ELit (LString "using")) (ELit (LString "include")) (ELit (LString "require")))) (EApp (EVar "Some") (EApp (EVar "said") (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka has no `")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString "`; write `import list.{sort}` for names of a module, or `import list.*` for all of them"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "importKind" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "importKind" ((PVar "toks") (PVar "head") (PVar "pos")) (EMatch (ETuple (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "head") (ELit (LInt 1)))) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))) (arm (PTuple (PCon "TIdent" (PLit (LString "qualified"))) PWild) () (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "Medaka has no `qualified`; write `import map as M` for an alias"))))) (arm (PTuple (PCon "TIdent" PWild) (PCon "TLParen")) () (EApp (EVar "Some") (EVar "namesInBraces"))) (arm (PTuple (PCon "TUpper" PWild) (PCon "TLParen")) () (EApp (EVar "Some") (EVar "namesInBraces"))) (arm (PTuple (PCon "TIdent" PWild) (PCon "TComma")) () (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "an `import` names one module; write each on a line of its own"))))) (arm (PTuple (PCon "TIdent" PWild) PWild) () (EVar "None")) (arm (PTuple (PCon "TUpper" PWild) PWild) () (EVar "None")) (arm PWild () (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "an import names its module without quotes or a path, and its names after it, as in `import math.{sqrt}`")))))))
(DTypeSig false "namesInBraces" (TyCon "ParseDiagnosticKind"))
(DFunDef false "namesInBraces" () (EApp (EVar "said") (ELit (LString "the names of an import are listed in braces after a dot, as in `import list.{sort}`"))))
(DTypeSig false "typeKind" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "typeKind" ((PVar "toks") (PVar "head") (PVar "pos")) (EMatch (ETuple (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "head") (ELit (LInt 1)))) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))) (arm (PTuple (PCon "TIdent" (PLit (LString "alias"))) PWild) () (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "Medaka has no `type alias`; write `type Name = T`, or `data Name = { field : T }` for a record"))))) (arm (PTuple PWild (PCon "TPipe")) () (EApp (EVar "Some") (EVar "useData"))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "openBracket") (EVar "toks")) (EVar "head")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (arm (PCon "Some" (PVar "open")) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "open")) (EVar "TLBrace")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "open") (ELit (LInt 1)))) (EVar "TEqual"))))) (EApp (EVar "Some") (EVar "useData"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "useData" (TyCon "ParseDiagnosticKind"))
(DFunDef false "useData" () (EApp (EApp (EVar "ForeignForm") (ELit (LString "`type` only renames a type; declare one with constructors or fields as `data`"))) (EApp (EVar "Some") (ETuple (ELit (LString "type")) (ELit (LString "data"))))))
(DTypeSig false "dataKind" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "dataKind" ((PVar "toks") (PVar "pos")) (EMatch (ETuple (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "pos") (ELit (LInt 1))))) (arm (PTuple (PCon "TOf") PWild) () (EApp (EVar "Some") (EApp (EVar "said") (ELit (LString "a constructor's fields follow its name with no `of`, as in `Circle Float`"))))) (arm (PTuple (PCon "TNewline") (PCon "TPipe")) () (EApp (EVar "Some") (EVar "constructorWanted"))) (arm (PTuple (PCon "TNewline") (PCon "TEqual")) () (EApp (EVar "Some") (EVar "constructorWanted"))) (arm (PTuple (PCon "TEof") (PCon "TPipe")) () (EApp (EVar "Some") (EVar "constructorWanted"))) (arm (PTuple (PCon "TEof") (PCon "TEqual")) () (EApp (EVar "Some") (EVar "constructorWanted"))) (arm (PTuple (PCon "TIdent" PWild) (PCon "TEqual")) () (EApp (EVar "Some") (EVar "capitalConstructor"))) (arm (PTuple (PCon "TIdent" PWild) (PCon "TPipe")) () (EApp (EVar "Some") (EVar "capitalConstructor"))) (arm PWild () (EVar "None"))))
(DTypeSig false "constructorWanted" (TyCon "ParseDiagnosticKind"))
(DFunDef false "constructorWanted" () (EApp (EVar "said") (ELit (LString "expected a constructor, as in `data T = A | B`"))))
(DTypeSig false "capitalConstructor" (TyCon "ParseDiagnosticKind"))
(DFunDef false "capitalConstructor" () (EApp (EVar "said") (ELit (LString "a constructor's name starts with a capital letter, as in `data T = A | B`"))))
(DTypeSig false "typeRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "typeRule" ((PVar "site")) (EBlock (DoLet false false (PVar "toks") (EFieldAccess (EVar "site") "siteToks")) (DoLet false false (PVar "pos") (EFieldAccess (EVar "site") "sitePos")) (DoLet false false (PVar "head") (EApp (EApp (EVar "skipPublic") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead"))) (DoLet false false (PVar "signature") (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNameTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "head"))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "head") (ELit (LInt 1)))) (EVar "TColon"))) (EBinOp ">" (EVar "pos") (EBinOp "+" (EVar "head") (ELit (LInt 1)))))) (DoLet false false (PVar "isData") (EApp (EApp (EDictApp "elem") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "head"))) (EListLit (EVar "TData") (EVar "TNewtype")))) (DoLet false false (PVar "at") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "||" (EVar "signature") (EVar "isData")) (EApp (EApp (EDictApp "elem") (EVar "at")) (EListLit (EVar "TLBracket") (EVar "TLBracketTight")))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "a list's type is written `List Int`, and an array's `Array Int`"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EVar "signature") (EBinOp "==" (EVar "at") (EVar "TLParen"))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "TRParen"))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (EVar "unitTypeMsg")))) (EIf (EBinOp "&&" (EVar "signature") (EBinOp "==" (EVar "at") (EVar "TPipe"))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "a type has no `|`; declare a `data` type with a constructor for each case, as in `data T = A Int | B String`"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EVar "signature") (EBinOp "==" (EVar "at") (EVar "TDot"))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "head") (ELit (LInt 2)))) (EApp (EVar "TIdent") (ELit (LString "forall"))))) (EApp (EVar "Some") (ETuple (EBinOp "+" (EVar "head") (ELit (LInt 2))) (EApp (EVar "said") (ELit (LString "Medaka has no `forall`; a lowercase name in a type is a type variable"))))) (EIf (EBinOp "&&" (EVar "signature") (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TLBrace"))) (EApp (EVar "Some") (ETuple (EBinOp "-" (EVar "pos") (ELit (LInt 1))) (EApp (EVar "said") (ELit (LString "a record type is declared, as in `data Point = { x : Int }`, and written by its name"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "head")) (EVar "TImpl")) (EBinOp "==" (EVar "at") (EVar "TColon"))) (EBinOp "==" (EVar "pos") (EBinOp "+" (EFieldAccess (EVar "site") "siteLine") (ELit (LInt 1))))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "a method in an `impl` takes no signature; its `interface` gives the type"))))) (EVar "None"))))))))))
(DTypeSig false "lineRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "lineRule" ((PVar "site")) (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "siteLine")) (arm (PCon "TIdent" (PLit (LString "elif"))) ((GBool (EBinOp ">" (EFieldAccess (EVar "site") "sitePos") (EFieldAccess (EVar "site") "siteLine")))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "site") "siteLine") (EApp (EVar "ForeignKeyword") (ELit (LString "elif")))))) (arm (PCon "TIf") () (EApp (EApp (EVar "ifRule") (EVar "site")) (EFieldAccess (EVar "site") "siteLine"))) (arm (PCon "TElse") ((GBool (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EBinOp "+" (EFieldAccess (EVar "site") "siteLine") (ELit (LInt 1)))) (EVar "TIf")))) (EApp (EApp (EVar "ifRule") (EVar "site")) (EBinOp "+" (EFieldAccess (EVar "site") "siteLine") (ELit (LInt 1))))) (arm (PCon "TLet") ((GBool (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "sitePos")) (EVar "TLArrow")))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "site") "siteLine") (EApp (EVar "said") (ELit (LString "a line that binds with `<-` takes no `let`; in a `do` block write `x <- e`")))))) (arm PWild () (EApp (EApp (EMethodRef "andThen") (EApp (EVar "openIf") (EVar "site"))) (EApp (EVar "ifRule") (EVar "site"))))))
(DTypeSig false "openIf" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "openIf" ((PVar "site")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EFieldAccess (EVar "site") "siteLine")) (EVar "None") (EIf (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EVar "i")) (EVar "TIf")) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EBinOp "-" (EFieldAccess (EVar "site") "sitePos") (ELit (LInt 1))))))
(DTypeSig false "ifRule" (TyFun (TyCon "Site") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "ifRule" ((PVar "site") (PVar "at")) (EIf (EApp (EApp (EApp (EApp (EVar "between") (EFieldAccess (EVar "site") "siteToks")) (EVar "at")) (EFieldAccess (EVar "site") "sitePos")) (EVar "TThen")) (EVar "None") (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "sitePos")) (EVar "TEqual")) (EApp (EVar "not") (EApp (EVar "inGuard") (EVar "site")))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "site") "sitePos") (EApp (EApp (EVar "ForeignForm") (ELit (LString "`=` defines a name; compare two values with `==`"))) (EApp (EVar "Some") (ETuple (ELit (LString "=")) (ELit (LString "=="))))))) (EIf (EBinOp "||" (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "sitePos"))) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "sitePos")) (EVar "TElse"))) (EApp (EVar "Some") (ETuple (EVar "at") (EApp (EVar "said") (ELit (LString "this `if` has no `then`; write `if cond then a else b`, with no `:` or braces"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "inGuard" (TyFun (TyCon "Site") (TyCon "Bool")))
(DFunDef false "inGuard" ((PVar "site")) (EApp (EApp (EApp (EApp (EVar "between") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "siteLine")) (EFieldAccess (EVar "site") "sitePos")) (EVar "TFatArrow")))
(DTypeSig false "operatorRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "operatorRule" ((PVar "site")) (EApp (EApp (EVar "findMap") (ELam ((PVar "row")) (EApp (EApp (EVar "foreignOperator") (EVar "site")) (EVar "row")))) (EListLit (ETuple (EVar "TEqEq") (EVar "TEqual") (ELit (LInt 2)) (ELit (LString "Medaka has no `===`; write `==`"))) (ETuple (EVar "TLt") (EVar "TGt") (ELit (LInt 1)) (ELit (LString "Medaka has no `<>`; write `++`"))) (ETuple (EVar "TLt") (EVar "TPipe") (ELit (LInt 1)) (ELit (LString "Medaka has no `<|`; write `f (g x)`"))) (ETuple (EVar "TSlash") (EVar "TSlash") (ELit (LInt 1)) (EIf (EBinOp "==" (EFieldAccess (EVar "site") "sitePos") (EFieldAccess (EVar "site") "siteLine")) (ELit (LString "Medaka has no `//` comments; write `--`")) (ELit (LString "Medaka has no `//`; `/` between two `Int`s drops the remainder, and a comment starts with `--`")))))))
(DTypeSig false "foreignOperator" (TyFun (TyCon "Site") (TyFun (TyTuple (TyCon "Token") (TyCon "Token") (TyCon "Int") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "foreignOperator" ((PVar "site") (PTuple (PVar "first") (PVar "second") (PVar "width") (PVar "message"))) (ELetGroup ((lgb "startsAt" (clause ((PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EVar "i")) (EVar "first")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "second"))) (EApp (EApp (EApp (EVar "glued") (EVar "site")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "width")))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EApp (EVar "said") (EVar "message"))))) (EApp (EApp (EDictApp "find") (EVar "startsAt")) (EListLit (EFieldAccess (EVar "site") "sitePos") (EBinOp "-" (EFieldAccess (EVar "site") "sitePos") (ELit (LInt 1))))))))
(DTypeSig false "spellingRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "spellingRule" ((PVar "site")) (EBlock (DoLet false false (PVar "toks") (EFieldAccess (EVar "site") "siteToks")) (DoLet false false (PVar "pos") (EFieldAccess (EVar "site") "sitePos")) (DoLet false true (PVar "at") (ELam ((PVar "i")) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TEqEq")) (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TEqual"))) (EApp (EApp (EApp (EVar "glued") (EVar "site")) (EVar "pos")) (ELit (LInt 1)))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "Medaka has no `===`; write `==`"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isArith") (EApp (EVar "at") (EVar "pos"))) (EBinOp "==" (EApp (EVar "at") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "TEqual"))) (EApp (EApp (EApp (EVar "glued") (EVar "site")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (ELit (LInt 1)))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "assignOperator") (EApp (EVar "at") (EVar "pos"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TEqual")) (EApp (EVar "isArith") (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))))) (EApp (EApp (EApp (EVar "glued") (EVar "site")) (EVar "pos")) (ELit (LInt 1)))) (EApp (EVar "Some") (ETuple (EBinOp "-" (EVar "pos") (ELit (LInt 1))) (EApp (EVar "assignOperator") (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1))))))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TDot")) (EApp (EVar "isIntTok") (EApp (EVar "at") (EVar "pos")))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "a tuple has no numbered fields; take it apart with `let (a, b) = t`, or use `fst` and `snd`"))))) (EIf (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TArrow")) (EApp (EVar "arrowRule") (EVar "site")) (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TDotDot")) (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TDotDotEq"))) (EApp (EVar "isSome") (EApp (EVar "openParen") (EVar "site")))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "a range is written in brackets, as in `[1..=5]`"))))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EApp (EVar "TIdent") (ELit (LString "when")))) (EApp (EApp (EApp (EApp (EVar "between") (EVar "toks")) (EFieldAccess (EVar "site") "siteLine")) (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "TFatArrow"))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EApp (EVar "ForeignForm") (ELit (LString "a match-arm guard uses `if`, not `when`; write `pat if cond => body`"))) (EApp (EVar "Some") (ETuple (ELit (LString "when")) (ELit (LString "if"))))))) (EVar "None")))))))))))
(DTypeSig false "openParen" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "openParen" ((PVar "site")) (EMatch (EApp (EApp (EApp (EVar "openBracket") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "siteHead")) (EFieldAccess (EVar "site") "sitePos")) (arm (PCon "Some" (PVar "open")) ((GBool (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EVar "open")) (EVar "TLParen")))) (EApp (EVar "Some") (EVar "open"))) (arm PWild () (EVar "None"))))
(DTypeSig false "isArith" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isArith" ((PCon "TPlus")) (EVar "True"))
(DFunDef false "isArith" ((PCon "TMinus")) (EVar "True"))
(DFunDef false "isArith" ((PCon "TMinusTight")) (EVar "True"))
(DFunDef false "isArith" ((PCon "TStar")) (EVar "True"))
(DFunDef false "isArith" ((PCon "TSlash")) (EVar "True"))
(DFunDef false "isArith" (PWild) (EVar "False"))
(DTypeSig false "isIntTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isIntTok" ((PCon "TInt" PWild PWild)) (EVar "True"))
(DFunDef false "isIntTok" (PWild) (EVar "False"))
(DTypeSig false "assignOperator" (TyFun (TyCon "Token") (TyCon "ParseDiagnosticKind")))
(DFunDef false "assignOperator" ((PVar "t")) (EBlock (DoLet false false (PVar "op") (EMatch (EVar "t") (arm (PCon "TPlus") () (ELit (LString "+"))) (arm (PCon "TStar") () (ELit (LString "*"))) (arm (PCon "TSlash") () (ELit (LString "/"))) (arm PWild () (ELit (LString "-"))))) (DoExpr (EApp (EVar "said") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka has no `")) (EApp (EVar "$core.display") (EVar "op"))) (ELit (LString "=`; make `x` a `Ref` and write `x := !x "))) (EApp (EVar "$core.display") (EVar "op"))) (ELit (LString " n`")))))))
(DTypeSig false "arrowRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "arrowRule" ((PVar "site")) (EBlock (DoLet false false (PVar "toks") (EFieldAccess (EVar "site") "siteToks")) (DoLet false false (PVar "first") (EApp (EApp (EVar "parametersStart") (EVar "toks")) (EBinOp "-" (EFieldAccess (EVar "site") "sitePos") (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "first") (EFieldAccess (EVar "site") "sitePos")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "between") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead")) (EFieldAccess (EVar "site") "sitePos")) (EVar "TColon")))) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EVar "TLParen")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EVar "TEqual")))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "site") "sitePos") (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "first")) (arm (PCon "TIdent" (PVar "word")) ((GBool (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "word")) (EListLit (ELit (LString "fun")) (ELit (LString "fn")))) (EBinOp "<" (EBinOp "+" (EVar "first") (ELit (LInt 1))) (EFieldAccess (EVar "site") "sitePos"))))) (EApp (EVar "said") (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka has no `")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString "`; write a lambda as `x => e`"))))) (arm (PVar "bound") ((GBool (EBinOp "&&" (EBinOp "==" (EBinOp "+" (EVar "first") (ELit (LInt 1))) (EFieldAccess (EVar "site") "sitePos")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "firstInAny") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead")) (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EVar "bound")))))) (EApp (EApp (EVar "ForeignForm") (ELit (LString "a field is read with `.`, as in `p.x`"))) (EApp (EVar "Some") (ETuple (ELit (LString "->")) (ELit (LString ".")))))) (arm PWild () (EApp (EApp (EVar "ForeignForm") (ELit (LString "a lambda is written `x => e`, with `=>`"))) (EApp (EVar "Some") (ETuple (ELit (LString "->")) (ELit (LString "=>"))))))))) (EVar "None")))))
(DTypeSig false "parametersStart" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "parametersStart" ((PVar "toks") (PVar "last")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TIdent" PWild) () (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (arm (PCon "TUnderscore") () (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (arm (PCon "TRParen") () (EMatch (EApp (EApp (EApp (EVar "openBracket") (EVar "toks")) (ELit (LInt 0))) (EVar "i")) (arm (PCon "Some" (PVar "open")) () (EApp (EVar "go") (EBinOp "-" (EVar "open") (ELit (LInt 1))))) (arm (PCon "None") () (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (arm PWild () (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))) (EApp (EVar "go") (EVar "last"))))
(DTypeSig false "bracketRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "bracketRule" ((PVar "site")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "openBracket") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "siteHead")) (EFieldAccess (EVar "site") "sitePos"))) (ELam ((PVar "open")) (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EVar "open")) (arm (PCon "TLParen") ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EApp (EApp (EVar "skipPublic") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "siteHead"))) (EVar "TProp")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "sitePos")) (EVar "TComma"))))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "site") "sitePos") (EApp (EVar "said") (ELit (LString "each parameter of a property has parentheses of its own, as in `prop \"name\" (x : Int) (y : Int) = ...`")))))) (arm (PCon "TLBrace") () (EApp (EApp (EVar "braceRule") (EVar "site")) (EVar "open"))) (arm (PCon "TLParen") () (EApp (EApp (EVar "parenRule") (EVar "site")) (EVar "open"))) (arm (PCon "TLBracket") () (EApp (EVar "listRule") (EVar "site"))) (arm (PCon "TLBracketTight") () (EApp (EVar "listRule") (EVar "site"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "listRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "listRule" ((PVar "site")) (ELetGroup ((lgb "openEnded" (clause ((PVar "i")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EVar "i")) (EVar "TColon")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "TRBracket")))))) (EMatch (EApp (EApp (EDictApp "find") (EVar "openEnded")) (EListLit (EFieldAccess (EVar "site") "sitePos") (EBinOp "-" (EFieldAccess (EVar "site") "sitePos") (ELit (LInt 1))))) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EVar "said") (ELit (LString "a slice is written `xs.[lo..hi]`, with both ends")))))) (arm (PVar "$guard$miss") () (EIf (EBinOp "||" (EBinOp "&&" (EApp (EVar "isRangeTok") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "sitePos"))) (EApp (EVar "isListOpener") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EBinOp "-" (EFieldAccess (EVar "site") "sitePos") (ELit (LInt 1)))))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "sitePos")) (EVar "TRBracket")) (EApp (EVar "isRangeTok") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EBinOp "-" (EFieldAccess (EVar "site") "sitePos") (ELit (LInt 1))))))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "site") "sitePos") (EApp (EVar "said") (ELit (LString "a range has both ends, as in `[1..=9]`, and so does a slice, as in `xs.[1..9]`"))))) (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "sitePos")) (EApp (EVar "TIdent") (ELit (LString "for")))) (EApp (EApp (EApp (EApp (EVar "between") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "siteLine")) (EFieldAccess (EVar "site") "sitePos")) (EApp (EVar "TIdent") (ELit (LString "for"))))) (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "site") "sitePos")) (EApp (EApp (EApp (EApp (EVar "firstInAny") (EFieldAccess (EVar "site") "siteToks")) (EFieldAccess (EVar "site") "siteLine")) (EFieldAccess (EVar "site") "sitePos")) (EApp (EVar "TIdent") (ELit (LString "for"))))) (EApp (EVar "said") (ELit (LString "Medaka has no list comprehensions; write `map (x => ...) xs`, and `filter` for a condition"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "isRangeTok" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isRangeTok" ((PCon "TDotDot")) (EVar "True"))
(DFunDef false "isRangeTok" ((PCon "TDotDotEq")) (EVar "True"))
(DFunDef false "isRangeTok" (PWild) (EVar "False"))
(DTypeSig false "isListOpener" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isListOpener" ((PCon "TLBracket")) (EVar "True"))
(DFunDef false "isListOpener" ((PCon "TLBracketTight")) (EVar "True"))
(DFunDef false "isListOpener" (PWild) (EVar "False"))
(DTypeSig false "firstInAny" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "firstInAny" ((PVar "toks") (PVar "from") (PVar "to") (PVar "t")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "||" (EBinOp ">" (EVar "i") (EVar "to")) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks")))) (EVar "None") (EIf (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EVar "t")) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "from"))))
(DTypeSig false "parenRule" (TyFun (TyCon "Site") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "parenRule" ((PVar "site") (PVar "open")) (EBlock (DoLet false false (PVar "toks") (EFieldAccess (EVar "site") "siteToks")) (DoLet false false (PVar "pos") (EFieldAccess (EVar "site") "sitePos")) (DoLet false false (PVar "first") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "open") (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "first") (EApp (EVar "TIdent") (ELit (LString "lambda")))) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "firstInAny") (EVar "toks")) (EVar "open")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "TColon")))) (EApp (EVar "Some") (ETuple (EBinOp "+" (EVar "open") (ELit (LInt 1))) (EVar "pythonLambda"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "first") (EVar "TPipe")) (EBinOp "==" (EVar "pos") (EBinOp "+" (EVar "open") (ELit (LInt 1))))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "a lambda is written `x => e`, with no bars around `x`"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (EVar "TColon")) (EBinOp "==" (EVar "open") (EBinOp "+" (EFieldAccess (EVar "site") "siteHead") (ELit (LInt 1))))) (EApp (EVar "isNameTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead")))) (EApp (EVar "Some") (ETuple (EVar "pos") (EVar "parameterType"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (EVar "TColon")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EFieldAccess (EVar "site") "siteHead") (ELit (LInt 1)))) (EVar "TLParen"))) (EApp (EVar "isNameTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead")))) (EApp (EVar "Some") (ETuple (EVar "pos") (EVar "parameterType"))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (EVar "TEqual")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "firstInAny") (EVar "toks")) (EVar "open")) (EVar "pos")) (EVar "TFatArrow")))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "`=` defines a name and cannot stand in a lambda's body; to change a variable, make it a `Ref` and write `n := !n + 1`"))))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TColon")) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (EVar "TLBracket")) (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")) (EVar "TLBracketTight")))) (EApp (EVar "Some") (ETuple (EBinOp "-" (EVar "pos") (ELit (LInt 1))) (EVar "consOperator"))) (EVar "None"))))))))))
(DTypeSig false "pythonLambda" (TyCon "ParseDiagnosticKind"))
(DFunDef false "pythonLambda" () (EApp (EVar "said") (ELit (LString "Medaka has no `lambda`; write `x => e`"))))
(DTypeSig false "parameterType" (TyCon "ParseDiagnosticKind"))
(DFunDef false "parameterType" () (EApp (EVar "said") (ELit (LString "a definition's parameters carry no types; write a signature above it, as in `add : Int -> Int -> Int`"))))
(DTypeSig false "consOperator" (TyCon "ParseDiagnosticKind"))
(DFunDef false "consOperator" () (EApp (EApp (EVar "ForeignForm") (ELit (LString "`:` annotates a type; the list with `x` in front of `xs` is `x :: xs`"))) (EApp (EVar "Some") (ETuple (ELit (LString ":")) (ELit (LString "::"))))))
(DTypeSig false "braceRule" (TyFun (TyCon "Site") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind"))))))
(DFunDef false "braceRule" ((PVar "site") (PVar "open")) (EBlock (DoLet false false (PVar "toks") (EFieldAccess (EVar "site") "siteToks")) (DoLet false false (PVar "pos") (EFieldAccess (EVar "site") "sitePos")) (DoLet false false (PVar "declares") (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EApp (EApp (EVar "skipPublic") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead"))) (arm (PCon "TData") () (EVar "True")) (arm (PCon "TNewtype") () (EVar "True")) (arm (PCon "TInterface") () (EVar "True")) (arm PWild () (EVar "False")))) (DoExpr (EIf (EVar "declares") (EVar "None") (EIf (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "open") (ELit (LInt 1)))) (EVar "TEllipsis")) (EApp (EVar "Some") (ETuple (EBinOp "+" (EVar "open") (ELit (LInt 1))) (EApp (EVar "said") (ELit (LString "a copy of the record `r` with a field changed is written `{ r | field = value }`"))))) (EIf (EApp (EApp (EVar "isMatchHeader") (EVar "toks")) (EVar "open")) (EApp (EVar "Some") (ETuple (EVar "open") (EApp (EVar "said") (ELit (LString "a `match` has no braces; write each `pattern => body` arm on a line of its own, indented below it"))))) (EIf (EApp (EApp (EVar "opensBlock") (EVar "toks")) (EVar "open")) (EApp (EVar "Some") (ETuple (EVar "open") (EApp (EVar "said") (ELit (LString "a block has no braces; write its lines indented below the line that opens it"))))) (EBinOp "|>" (EApp (EApp (EApp (EVar "fieldColon") (EVar "toks")) (EBinOp "+" (EVar "open") (ELit (LInt 1)))) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EApp (EMethodRef "map") (ELam ((PVar "colon")) (ETuple (EVar "colon") (EApp (EVar "colonInBraces") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "colon") (ELit (LInt 1))))))))))))))))
(DTypeSig false "colonInBraces" (TyFun (TyCon "Token") (TyCon "ParseDiagnosticKind")))
(DFunDef false "colonInBraces" ((PVar "key")) (EIf (EApp (EVar "isNameTok") (EVar "key")) (EApp (EApp (EVar "ForeignForm") (ELit (LString "a record's field is given its value with `=`, as in `Point { x = 1 }`"))) (EApp (EVar "Some") (ETuple (ELit (LString ":")) (ELit (LString "="))))) (EIf (EVar "otherwise") (EApp (EVar "said") (ELit (LString "a map is written `Map { key => value }`, with `import map.{Map}`"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipPublic" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipPublic" ((PVar "toks") (PVar "i")) (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TPublic") () (EApp (EApp (EVar "skipPublic") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm (PCon "TExport") () (EApp (EApp (EVar "skipPublic") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm PWild () (EVar "i"))))
(DTypeSig false "bodyBraceRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "bodyBraceRule" ((PVar "site")) (EBlock (DoLet false false (PVar "toks") (EFieldAccess (EVar "site") "siteToks")) (DoLet false false (PVar "open") (EFieldAccess (EVar "site") "sitePos")) (DoLet false false (PVar "named") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "open")) (EVar "TLBrace")) (EBinOp "==" (EFieldAccess (EVar "site") "siteLine") (EFieldAccess (EVar "site") "siteHead"))) (EApp (EVar "isNameTok") (EVar "named"))) (EApp (EVar "isNone") (EApp (EApp (EApp (EApp (EVar "firstIn") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead")) (EVar "open")) (EVar "TEqual")))) (EApp (EApp (EVar "endsDefinition") (EVar "toks")) (EApp (EApp (EVar "closing") (EVar "toks")) (EBinOp "+" (EVar "open") (ELit (LInt 1)))))) (EApp (EVar "Some") (ETuple (EVar "open") (EApp (EVar "said") (EIf (EBinOp "==" (EVar "named") (EApp (EVar "TIdent") (ELit (LString "main")))) (ELit (LString "a definition has no braces; write `main =`, with its lines indented below it")) (ELit (LString "a definition has no braces; write `=` in place of the `{`, with its lines indented below")))))) (EVar "None")))))
(DTypeSig false "closing" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "closing" ((PVar "toks") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth")) (EIf (EBinOp "||" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks")))) (EVar "i") (EIf (EApp (EVar "opens") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EApp (EVar "closes") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "go") (EVar "from")) (ELit (LInt 1)))))
(DTypeSig false "endsDefinition" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "endsDefinition" ((PVar "toks") (PVar "i")) (ELetGroup ((lgb "next" (clause ((PVar "j")) (EIf (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j"))) (EApp (EVar "next") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "j"))) (EListLit (EVar "TEqual") (EVar "TPipe")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (EVar "TEof")) (EBinOp "&&" (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "next") (EVar "i"))))))
(DTypeSig false "isMatchHeader" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isMatchHeader" ((PVar "toks") (PVar "open")) (EBinOp "&&" (EBinOp "/=" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "open") (ELit (LInt 1)))) (EVar "TMatch")) (EApp (EApp (EApp (EApp (EVar "between") (EVar "toks")) (EApp (EApp (EVar "lineStart") (EVar "toks")) (EVar "open"))) (EVar "open")) (EVar "TMatch"))))
(DTypeSig false "opensBlock" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "opensBlock" ((PVar "toks") (PVar "open")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EDictApp "elem") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "-" (EVar "open") (ELit (LInt 1))))) (EListLit (EVar "TEqual") (EVar "TThen") (EVar "TElse") (EVar "TFatArrow"))) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "open") (ELit (LInt 1))))) (EListLit (EVar "TRBrace") (EVar "TPipe"))))) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "open") (ELit (LInt 1)))) (EVar "TLet")) (EBinOp "&&" (EApp (EVar "isNameTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "open") (ELit (LInt 1))))) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "open") (ELit (LInt 2))))) (EListLit (EVar "TEqual") (EVar "TPipe") (EVar "TColon") (EVar "TDot") (EVar "TComma") (EVar "TRBrace") (EVar "TFatArrow") (EVar "TWith"))))))))
(DTypeSig false "fieldColon" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "fieldColon" ((PVar "toks") (PVar "from") (PVar "to")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "||" (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "to")) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks")))) (EVar "None") (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "TColon")) (EApp (EVar "isFieldKey") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EVar "Some") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "firstIn") (EVar "toks")) (EVar "i")) (EVar "to")) (EVar "TComma")) (EApp (EDictApp "flatMap") (ELam ((PVar "comma")) (EApp (EVar "go") (EBinOp "+" (EVar "comma") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "from"))))
(DTypeSig false "isFieldKey" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isFieldKey" ((PCon "TIdent" PWild)) (EVar "True"))
(DFunDef false "isFieldKey" ((PCon "TString" PWild)) (EVar "True"))
(DFunDef false "isFieldKey" (PWild) (EVar "False"))
(DTypeSig false "layoutRule" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "layoutRule" ((PVar "site")) (EBlock (DoLet false false (PVar "toks") (EFieldAccess (EVar "site") "siteToks")) (DoLet false false (PVar "pos") (EFieldAccess (EVar "site") "sitePos")) (DoLet false true (PVar "at") (ELam ((PVar "i")) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isLayoutTok") (EApp (EVar "at") (EVar "pos"))) (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TColon"))) (EApp (EVar "Some") (ETuple (EBinOp "-" (EVar "pos") (ELit (LInt 1))) (EApp (EApp (EVar "ForeignForm") (ELit (LString "a block is opened by its indentation alone; delete this `:`"))) (EApp (EVar "Some") (ETuple (ELit (LString ":")) (ELit (LString ""))))))) (EIf (EBinOp "&&" (EApp (EVar "isLayoutTok") (EApp (EVar "at") (EVar "pos"))) (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TIn"))) (EApp (EVar "Some") (ETuple (EBinOp "-" (EVar "pos") (ELit (LInt 1))) (EApp (EVar "said") (ELit (LString "a `let` on a line of its own takes no `in`; delete it, and the binding is visible in the lines below"))))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TIn")) (EApp (EVar "isLayoutTok") (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "a `let` with its definition on lines of its own takes no `in`; delete it, and indent the body as far as the `let`"))))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TIndent")) (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TLet"))) (EApp (EVar "Some") (ETuple (EBinOp "-" (EVar "pos") (ELit (LInt 1))) (EApp (EVar "said") (ELit (LString "each binding has its own `let`, on the same line; write `let a = 1` and then `let b = 2`"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TWhere")) (EApp (EVar "not") (EApp (EVar "isLayoutTok") (EApp (EVar "at") (EVar "pos"))))) (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "hasMembers") (EApp (EVar "at") (EFieldAccess (EVar "site") "siteHead"))) (EBinOp "==" (EFieldAccess (EVar "site") "siteLine") (EFieldAccess (EVar "site") "siteHead"))))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "the definitions of a `where` start on the line below it, indented"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TPipe")) (EBinOp "==" (EVar "pos") (EFieldAccess (EVar "site") "siteLine"))) (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TIndent"))) (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 2)))) (EVar "TEqual"))) (EApp (EVar "Some") (ETuple (EBinOp "-" (EVar "pos") (ELit (LInt 2))) (EApp (EVar "said") (ELit (LString "guards follow the parameters directly: delete this `=`, as in `f x` and then `| x > 0 = ...` below it"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TPipe")) (EApp (EVar "isLayoutTok") (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))))) (EBinOp "==" (EApp (EVar "at") (EApp (EApp (EVar "skipPublic") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead"))) (EVar "TData"))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "the cases of a `data` type that take several lines start on the line below its `=`, each with a `|` before it"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (EVar "pos")) (EVar "TPipe")) (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "pos") (ELit (LInt 1)))) (EVar "TIndent"))) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "firstInAny") (EVar "toks")) (EFieldAccess (EVar "site") "siteHead")) (EVar "pos")) (EVar "TMatch")))) (EApp (EVar "Some") (ETuple (EVar "pos") (EApp (EVar "said") (ELit (LString "the arms of a `match` have no `|` before them; delete it, as in `Some x => ...`"))))) (EApp (EVar "consPattern") (EVar "site")))))))))))))
(DTypeSig false "hasMembers" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "hasMembers" ((PCon "TInterface")) (EVar "True"))
(DFunDef false "hasMembers" ((PCon "TImpl")) (EVar "True"))
(DFunDef false "hasMembers" (PWild) (EVar "False"))
(DTypeSig false "consPattern" (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "consPattern" ((PVar "site")) (EBlock (DoLet false false (PVar "toks") (EFieldAccess (EVar "site") "siteToks")) (DoLet false true (PVar "at") (ELam ((PVar "i")) (EApp (EApp (EVar "peekTok") (EVar "toks")) (EBinOp "+" (EFieldAccess (EVar "site") "sitePos") (EVar "i"))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "at") (ELit (LInt 0))) (EVar "TLParen")) (EApp (EVar "isPatternAtom") (EApp (EVar "at") (ELit (LInt 1))))) (EBinOp "==" (EApp (EVar "at") (ELit (LInt 2))) (EVar "TColon"))) (EApp (EVar "isPatternAtom") (EApp (EVar "at") (ELit (LInt 3))))) (EBinOp "==" (EApp (EVar "at") (ELit (LInt 4))) (EVar "TRParen"))) (EApp (EVar "Some") (ETuple (EBinOp "+" (EFieldAccess (EVar "site") "sitePos") (ELit (LInt 2))) (EVar "consOperator"))) (EVar "None")))))
(DTypeSig false "isPatternAtom" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isPatternAtom" ((PCon "TIdent" PWild)) (EVar "True"))
(DFunDef false "isPatternAtom" ((PCon "TUnderscore")) (EVar "True"))
(DFunDef false "isPatternAtom" (PWild) (EVar "False"))
