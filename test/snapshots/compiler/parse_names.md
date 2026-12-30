# META
source_lines=202
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/parse_names.mdk - the small productions every grammar module
-- reads: names and literals of one token, separators, and the nesting limit.

import frontend.parse_engine.{
  PR(..), ParserE(..), Parser, ParseContext, contextP, getPos, peekP, peek2P,
  advance, emit, failP, locOfSpan, recordTrailingComma
}
import frontend.ast.{OpPlace(..), unminted, Loc(..), qualifiedLocal}
import frontend.lexer.{Token(..)}
import support.char.{isUpper}

export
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
export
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
export
optTrailingCommaTuple : List a -> Parser Unit
optTrailingCommaTuple [_] = deferPure ()
optTrailingCommaTuple _ = optTrailingComma

-- NB: recurse through a do-continuation (lazy), not by passing `skipNewlines`
-- as a strict argument — the latter forces the value while it's being defined
-- (a recursive-value init cycle → CamlinternalLazy.Undefined under strict eval).
export
skipNewlines : Parser Unit
skipNewlines = defer
  t <- peekP
  skipNlFor t

skipNlFor : Token -> Parser Unit
skipNlFor TNewline = defer
  advance
  skipNewlines
skipNlFor _ = deferPure ()

-- The place of the operator that is the next token.
export
operatorPlace : Parser OpPlace
operatorPlace = ParserE (ctx pos => POk (placeOfToken ctx pos) pos)

export
placeOfToken : ParseContext -> Int -> OpPlace
placeOfToken ctx pos = OpPlace (locOfSpan ctx pos (pos + 1)) unminted

export
isCtorName : String -> Bool
isCtorName s = isCtorChars (stringToChars s)

isCtorChars : Array Char -> Bool
isCtorChars cs
  | arrayLength cs == 0 = False
  | otherwise = isUpper (arrayGetUnsafe 0 cs)

export
aliasAdvice : String -> String -> String
aliasAdvice m n =
  "if `\{m}` is a module, name what it exports through a capitalised alias: `import \{m} as M`, then `M.\{n}`"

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
export
maxNestDepth : Int
maxNestDepth = 20000

export
nestTooDeepMsg : String
nestTooDeepMsg =
  "expression nesting too deep (limit \{intToString maxNestDepth}); split this expression into named intermediate bindings"

-- An effect label.
export
upperNameP : Parser String
upperNameP = upperNameOr "expected an effect label"

-- An upper-case name.  [wanted] says what the name is of when another token is there.
export
upperNameOr : String -> Parser String
upperNameOr wanted = defer
  t <- peekP
  upperNameFor wanted t

upperNameFor : String -> Token -> Parser String
upperNameFor _ (TUpper c) = emit c
upperNameFor wanted _ = failP wanted

export
typeNameWanted : String
typeNameWanted = "expected a type name, which starts with a capital letter"

export
ifaceNameWanted : String
ifaceNameWanted =
  "expected an interface name, which starts with a capital letter"

export
constructorWanted : String
constructorWanted = "expected a constructor, as in `data T = A | B`"

-- `head`, or the one dotted name `head.Upper` when the next two tokens are `.` and an
-- upper-case name: a module alias before a type, a constructor or an interface.  The
-- dotted spelling is the one the import machinery enters an aliased module's names
-- under (`qualifiedLocal`), and resolve strips the alias once it knows the module.
--
-- `Upper . Upper` has no other reading where a caller asks: a field is lower-case, and
-- no type is followed by a dot.  A caller that asks what follows the name must read the
-- token again after this, as in `D.Node { … }`.
export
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

-- A declaration's upper-case name and its span, which diagnostics about the
-- declaration (a duplicate, a reserved name) are located at.  [wanted] is as
-- `upperNameOr` reads it.
export
locatedUpperNameP : String -> Parser (String, Loc)
locatedUpperNameP wanted = defer
  ctx <- contextP
  s <- getPos
  name <- upperNameOr wanted
  q <- getPos
  deferPure (name, locOfSpan ctx s q)

-- ── prop / test / bench declarations ─────────────────────────────────────
export
stringLitP : Parser String
stringLitP = defer
  t <- peekP
  stringLitFor t

export
stringLitFor : Token -> Parser String
stringLitFor (TString s) = emit s
stringLitFor _ = failP "expected a string literal"

-- A `prop`/`test` name is a static label, so a string with `\{…}` interpolation
-- is rejected at the keyword rather than falling through to a generic failure.
export
interpolatedNameMsg : String -> String
interpolatedNameMsg kw =
  "a `\{kw}` name must be a plain string literal, not an interpolated string"

-- ── data / record declarations ──────────────────────────────────────────
export
lowerNameP : Parser String
lowerNameP = defer
  t <- peekP
  lowerNameFor t

export
lowerNameFor : Token -> Parser String
lowerNameFor (TIdent x) = emit x
lowerNameFor _ = failP "expected a type parameter"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_engine") ((mem "PR" true) (mem "ParserE" true) (mem "Parser" false) (mem "ParseContext" false) (mem "contextP" false) (mem "getPos" false) (mem "peekP" false) (mem "peek2P" false) (mem "advance" false) (mem "emit" false) (mem "failP" false) (mem "locOfSpan" false) (mem "recordTrailingComma" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "OpPlace" true) (mem "unminted" false) (mem "Loc" true) (mem "qualifiedLocal" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true))))
(DUse false (UseGroup ("support" "char") ((mem "isUpper" false))))
(DTypeSig true "identNameP" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "identNameP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "identNameFor") (EVar "t")))))
(DTypeSig false "identNameFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "identNameFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "identNameFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected an identifier"))))
(DTypeSig true "optTrailingComma" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "optTrailingComma" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "optTrailingCommaFor") (EVar "t")))))
(DTypeSig false "optTrailingCommaFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "optTrailingCommaFor" ((PCon "TComma")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "recordTrailingComma") (EVar "p")))))))
(DFunDef false "optTrailingCommaFor" (PWild) (EApp (EVar "deferPure") (ELit LUnit)))
(DTypeSig true "optTrailingCommaTuple" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "optTrailingCommaTuple" ((PList PWild)) (EApp (EVar "deferPure") (ELit LUnit)))
(DFunDef false "optTrailingCommaTuple" (PWild) (EVar "optTrailingComma"))
(DTypeSig true "skipNewlines" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "skipNewlines" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "skipNlFor") (EVar "t")))))
(DTypeSig false "skipNlFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "skipNlFor" ((PCon "TNewline")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EVar "skipNewlines"))))
(DFunDef false "skipNlFor" (PWild) (EApp (EVar "deferPure") (ELit LUnit)))
(DTypeSig true "operatorPlace" (TyApp (TyCon "Parser") (TyCon "OpPlace")))
(DFunDef false "operatorPlace" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EApp (EApp (EVar "placeOfToken") (EVar "ctx")) (EVar "pos"))) (EVar "pos")))))
(DTypeSig true "placeOfToken" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyCon "OpPlace"))))
(DFunDef false "placeOfToken" ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "OpPlace") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (EVar "unminted")))
(DTypeSig true "isCtorName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCtorName" ((PVar "s")) (EApp (EVar "isCtorChars") (EApp (EVar "stringToChars") (EVar "s"))))
(DTypeSig false "isCtorChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Bool")))
(DFunDef false "isCtorChars" ((PVar "cs")) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EVar "False") (EIf (EVar "otherwise") (EApp (EVar "isUpper") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "aliasAdvice" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "aliasAdvice" ((PVar "m") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "if `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` is a module, name what it exports through a capitalised alias: `import "))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString " as M`, then `M."))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DTypeSig true "maxNestDepth" (TyCon "Int"))
(DFunDef false "maxNestDepth" () (ELit (LInt 20000)))
(DTypeSig true "nestTooDeepMsg" (TyCon "String"))
(DFunDef false "nestTooDeepMsg" () (EBinOp "++" (EBinOp "++" (ELit (LString "expression nesting too deep (limit ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "maxNestDepth")))) (ELit (LString "); split this expression into named intermediate bindings"))))
(DTypeSig true "upperNameP" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "upperNameP" () (EApp (EVar "upperNameOr") (ELit (LString "expected an effect label"))))
(DTypeSig true "upperNameOr" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "upperNameOr" ((PVar "wanted")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "upperNameFor") (EVar "wanted")) (EVar "t")))))
(DTypeSig false "upperNameFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String")))))
(DFunDef false "upperNameFor" (PWild (PCon "TUpper" (PVar "c"))) (EApp (EVar "emit") (EVar "c")))
(DFunDef false "upperNameFor" ((PVar "wanted") PWild) (EApp (EVar "failP") (EVar "wanted")))
(DTypeSig true "typeNameWanted" (TyCon "String"))
(DFunDef false "typeNameWanted" () (ELit (LString "expected a type name, which starts with a capital letter")))
(DTypeSig true "ifaceNameWanted" (TyCon "String"))
(DFunDef false "ifaceNameWanted" () (ELit (LString "expected an interface name, which starts with a capital letter")))
(DTypeSig true "constructorWanted" (TyCon "String"))
(DFunDef false "constructorWanted" () (ELit (LString "expected a constructor, as in `data T = A | B`")))
(DTypeSig true "upperQualTail" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "upperQualTail" ((PVar "head")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EApp (EVar "upperQualFor") (EVar "head")) (EVar "t")) (EVar "t2")))))))
(DTypeSig false "upperQualFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))))
(DFunDef false "upperQualFor" ((PVar "head") (PCon "TDot") (PCon "TUpper" (PVar "n"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "qualifiedLocal") (EVar "head")) (EVar "n"))))))))
(DFunDef false "upperQualFor" ((PVar "head") PWild PWild) (EApp (EVar "deferPure") (EVar "head")))
(DTypeSig true "locatedUpperNameP" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "Loc")))))
(DFunDef false "locatedUpperNameP" ((PVar "wanted")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperNameOr") (EVar "wanted"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (ETuple (EVar "name") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))))))))))))
(DTypeSig true "stringLitP" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "stringLitP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "stringLitFor") (EVar "t")))))
(DTypeSig true "stringLitFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "stringLitFor" ((PCon "TString" (PVar "s"))) (EApp (EVar "emit") (EVar "s")))
(DFunDef false "stringLitFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a string literal"))))
(DTypeSig true "interpolatedNameMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "interpolatedNameMsg" ((PVar "kw")) (EBinOp "++" (EBinOp "++" (ELit (LString "a `")) (EApp (EVar "$core.display") (EVar "kw"))) (ELit (LString "` name must be a plain string literal, not an interpolated string"))))
(DTypeSig true "lowerNameP" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "lowerNameP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "lowerNameFor") (EVar "t")))))
(DTypeSig true "lowerNameFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "lowerNameFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "lowerNameFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a type parameter"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_engine") ((mem "PR" true) (mem "ParserE" true) (mem "Parser" false) (mem "ParseContext" false) (mem "contextP" false) (mem "getPos" false) (mem "peekP" false) (mem "peek2P" false) (mem "advance" false) (mem "emit" false) (mem "failP" false) (mem "locOfSpan" false) (mem "recordTrailingComma" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "OpPlace" true) (mem "unminted" false) (mem "Loc" true) (mem "qualifiedLocal" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true))))
(DUse false (UseGroup ("support" "char") ((mem "isUpper" false))))
(DTypeSig true "identNameP" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "identNameP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "identNameFor") (EVar "t")))))
(DTypeSig false "identNameFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "identNameFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "identNameFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected an identifier"))))
(DTypeSig true "optTrailingComma" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "optTrailingComma" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "optTrailingCommaFor") (EVar "t")))))
(DTypeSig false "optTrailingCommaFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "optTrailingCommaFor" ((PCon "TComma")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EVar "recordTrailingComma") (EVar "p")))))))
(DFunDef false "optTrailingCommaFor" (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DTypeSig true "optTrailingCommaTuple" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "optTrailingCommaTuple" ((PList PWild)) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DFunDef false "optTrailingCommaTuple" (PWild) (EVar "optTrailingComma"))
(DTypeSig true "skipNewlines" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "skipNewlines" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "skipNlFor") (EVar "t")))))
(DTypeSig false "skipNlFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "skipNlFor" ((PCon "TNewline")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EVar "skipNewlines"))))
(DFunDef false "skipNlFor" (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DTypeSig true "operatorPlace" (TyApp (TyCon "Parser") (TyCon "OpPlace")))
(DFunDef false "operatorPlace" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EApp (EApp (EVar "placeOfToken") (EVar "ctx")) (EVar "pos"))) (EVar "pos")))))
(DTypeSig true "placeOfToken" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyCon "OpPlace"))))
(DFunDef false "placeOfToken" ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "OpPlace") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (EVar "unminted")))
(DTypeSig true "isCtorName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCtorName" ((PVar "s")) (EApp (EVar "isCtorChars") (EApp (EVar "stringToChars") (EVar "s"))))
(DTypeSig false "isCtorChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Bool")))
(DFunDef false "isCtorChars" ((PVar "cs")) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EVar "False") (EIf (EVar "otherwise") (EApp (EVar "isUpper") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "aliasAdvice" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "aliasAdvice" ((PVar "m") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "if `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` is a module, name what it exports through a capitalised alias: `import "))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString " as M`, then `M."))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DTypeSig true "maxNestDepth" (TyCon "Int"))
(DFunDef false "maxNestDepth" () (ELit (LInt 20000)))
(DTypeSig true "nestTooDeepMsg" (TyCon "String"))
(DFunDef false "nestTooDeepMsg" () (EBinOp "++" (EBinOp "++" (ELit (LString "expression nesting too deep (limit ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "maxNestDepth")))) (ELit (LString "); split this expression into named intermediate bindings"))))
(DTypeSig true "upperNameP" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "upperNameP" () (EApp (EVar "upperNameOr") (ELit (LString "expected an effect label"))))
(DTypeSig true "upperNameOr" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "upperNameOr" ((PVar "wanted")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "upperNameFor") (EVar "wanted")) (EVar "t")))))
(DTypeSig false "upperNameFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String")))))
(DFunDef false "upperNameFor" (PWild (PCon "TUpper" (PVar "c"))) (EApp (EVar "emit") (EVar "c")))
(DFunDef false "upperNameFor" ((PVar "wanted") PWild) (EApp (EVar "failP") (EVar "wanted")))
(DTypeSig true "typeNameWanted" (TyCon "String"))
(DFunDef false "typeNameWanted" () (ELit (LString "expected a type name, which starts with a capital letter")))
(DTypeSig true "ifaceNameWanted" (TyCon "String"))
(DFunDef false "ifaceNameWanted" () (ELit (LString "expected an interface name, which starts with a capital letter")))
(DTypeSig true "constructorWanted" (TyCon "String"))
(DFunDef false "constructorWanted" () (ELit (LString "expected a constructor, as in `data T = A | B`")))
(DTypeSig true "upperQualTail" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "upperQualTail" ((PVar "head")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EVar "peek2P")) (ELam ((PVar "t2")) (EApp (EApp (EApp (EVar "upperQualFor") (EVar "head")) (EVar "t")) (EVar "t2")))))))
(DTypeSig false "upperQualFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))))
(DFunDef false "upperQualFor" ((PVar "head") (PCon "TDot") (PCon "TUpper" (PVar "n"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "qualifiedLocal") (EVar "head")) (EVar "n"))))))))
(DFunDef false "upperQualFor" ((PVar "head") PWild PWild) (EApp (EMethodRef "deferPure") (EVar "head")))
(DTypeSig true "locatedUpperNameP" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "Loc")))))
(DFunDef false "locatedUpperNameP" ((PVar "wanted")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "upperNameOr") (EVar "wanted"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (ETuple (EVar "name") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q")))))))))))))
(DTypeSig true "stringLitP" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "stringLitP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "stringLitFor") (EVar "t")))))
(DTypeSig true "stringLitFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "stringLitFor" ((PCon "TString" (PVar "s"))) (EApp (EVar "emit") (EVar "s")))
(DFunDef false "stringLitFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a string literal"))))
(DTypeSig true "interpolatedNameMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "interpolatedNameMsg" ((PVar "kw")) (EBinOp "++" (EBinOp "++" (ELit (LString "a `")) (EApp (EVar "$core.display") (EVar "kw"))) (ELit (LString "` name must be a plain string literal, not an interpolated string"))))
(DTypeSig true "lowerNameP" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "lowerNameP" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "lowerNameFor") (EVar "t")))))
(DTypeSig true "lowerNameFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "lowerNameFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "lowerNameFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a type parameter"))))
