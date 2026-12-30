# META
source_lines=570
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/parser.mdk - from source text to declarations: the entry points
-- of the parse, declaration positions, and the diagnostic of the token a parse
-- stopped at.  The grammar is `parse_decls`, `parse_exprs`, `parse_patterns` and
-- `parse_types`, each importing the ones after it.  Precedence and associativity are
-- specified in docs/spec/SYNTAX.md.

import frontend.parse_locate.{locateOffset, locateTokenDiagnostic}
import frontend.parse_hints.{
  prescanDiagnostic, rawLiteralAfterDot, rawStringEndedEarly
}
import frontend.parse_foreign.{foreignSyntax}
import frontend.parse_engine.{
  PR(..), PFail(..), ParserE(..), Parser, ParseContext, ParseMode(..),
  newParseContext, newParseContextWith, newParseContextLines, runPWith, runP,
  contextTokens, contextOffsets, contextLineStarts, getPos, peekTok, peekP,
  advance, failProblem, many, mark, rewind, contextCues, unexpectedTokenMsg,
  forgetDiscarded, discardedBeyond, reportedFailure, reportedFatal
}
import frontend.parse_result.{
  ParsedSource, makeParsedSource, makeParseMetadata, parsedDecls,
  parsedPositions
}
export import frontend.parse_result.{
  ParseError(..), parseErrorDiagnostic, parseErrorLine, parseErrorCol,
  parseErrorMessage
}
import frontend.parse_diagnostic.{
  ParseDiagnostic, ParseDiagnosticKind(..), renderParseProblem
}
import support.source_index.{
  SourceIndex, indexSource, lineStartsOf, lineStartsOfChars, lineStartIndex
}
import support.stage_count.{stageBump}
import frontend.ast.{Decl(..)}
import frontend.lexer.{
  Token(..), LexedSource(..), lexSource, tokenize, tokenizeWithOffsetPairs
}
export import frontend.parse_positions.{
  DeclPos(..), Positions(..), positionsDecls, positionsVariantLines,
  positionsLastContentLine, positionsChainLines, declPosLine, declPosEndLine,
  declPosNameLoc, declPosChildLocs
}
import frontend.parse_positions.{positionsFromSpans}
import frontend.lex_token.{isEofTok}
import frontend.parse_decls.{parseDecl}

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

-- ── declaration positions ─────────────────────────────────────────────────
-- `Positions` (`parse_positions`) is built beside the parse from the token spans of
-- its declarations, and the declarations themselves are the ones `parse` gives.

-- One declaration with the indexes of its first token and of the token after it.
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
-- `lintFileDiagTripleParsed` and `compiler/driver/medaka_cli.mdk`'s lint driver. See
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
  let text = LexedText { src, index, toks, offs, ends }
  match prescanErrorWithEnds src index toks offs ends
    Some e => Err (parseErrorDiagnostic e)
    None =>
      let ctx = newParseContext src toks (arrayFromList offPairs)
      match runPWith ctx programWithSpans 0
        POk spans pos if isEofTok (peekTok toks pos) =>
          Ok (publishSource ctx spans)
        POk _ pos => Err (parseErrorDiagnostic (deepenLeftover ctx text pos))
        PErr f pos =>
          let (said, at) = reportedFailure ctx f pos
          Err (parseErrorDiagnostic (mkLocated text (failProblem said) at))
        PFatal f pos =>
          let (said, at) = reportedFatal ctx f pos
          Err (parseErrorDiagnostic (mkLocated text (failProblem said) at))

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

-- ── located parse errors ──────────────────────────────────────────────────

-- A source and its tokens, from which the place of a failure is read.  [offs] holds
-- each token's start offset; [index] and [ends], the end offsets, are built only for
-- an error.
data LexedText = LexedText {
  src : String,
  index : Unit -> SourceIndex,
  toks : Array Token,
  offs : Array Int,
  ends : Unit -> Array Int,
}

offsetOf : LexedText -> Int -> Int
offsetOf text pos = locateOffset text.toks text.offs (stringLength text.src) pos

-- `resultDecls` with the failure as a value: a failed parse is an error where it
-- failed, and one that stopped before `TEof` an error at the first token left.
resultDeclsResult : ParseContext ->
  LexedText ->
  PR (List Decl) ->
  Result ParseError (List Decl)
resultDeclsResult ctx text (PErr f pos) =
  let (said, at) = reportedFailure ctx f pos
  Err (mkLocated text (failProblem said) at)
resultDeclsResult ctx text (PFatal f pos) =
  let (said, at) = reportedFatal ctx f pos
  Err (mkLocated text (failProblem said) at)
resultDeclsResult ctx text (POk ds pos)
  | isEofTok (peekTok text.toks pos) = Ok ds
  | otherwise = Err (deepenLeftover ctx text pos)

deepenLeftover : ParseContext -> LexedText -> Int -> ParseError
deepenLeftover ctx text pos =
  -- What the parse that stopped at [pos] gave up on past it: an argument or
  -- a statement that failed further on is why the declaration ended here.
  let before = discardedBeyond ctx pos
  let saved = mark ctx
  forgetDiscarded ctx
  let result = runPWith ctx parseDecl pos
  rewind saved
  let located (f, at) = mkLocated text (failProblem f) at
  let leftover _ = match before
    Some found => located found
    None => mkLocated text (GenericParse (unexpectedLeftoverMsg text pos)) pos
  match result
    PFatal f pos2 => located (reportedFatal ctx f pos2)
    PErr f pos2 =>
      let deepest = reportedFailure ctx f pos2
      let further = match before
        Some found => snd found > snd deepest
        None => False
      if snd deepest > pos && not further then located deepest else leftover ()
    POk _ _ => leftover ()

mkLocated : LexedText -> ParseDiagnosticKind -> Int -> ParseError
mkLocated (text@(LexedText { src, index, toks, offs, ... })) kind pos =
  let srcLen = stringLength src
  let ends = text.ends ()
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
          (pos, leadingColonKind text kind pos)
          (foreignSyntax toks offs pos kind)
      ParseError (locateTokenDiagnostic index toks offs ends srcLen said at)

-- A signature whose `:` begins the next line, as Haskell writes `::`, fails
-- wherever the layout ends the name's line; the fix is the line break's
-- place, which no expectation names.
leadingColonKind : LexedText ->
  ParseDiagnosticKind ->
  Int ->
  ParseDiagnosticKind
leadingColonKind text (GenericParse base) pos
  | peekTok text.toks pos == TColon
    && isSome (leadingIndentAt text.src (offsetOf text pos)) =
    let name = optionOr "f" (nameBefore text.toks (pos - 1))
    GenericParse
      "\{base}; a line cannot start with `:`, so put it at the end of the previous line, as in `\{name} :` then the indented type"
leadingColonKind _ kind _ = kind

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
unexpectedLeftoverMsg : LexedText -> Int -> String
unexpectedLeftoverMsg text pos =
  let token = peekTok text.toks pos
  let base = unexpectedTokenMsg token
  match leadingIndentAt text.src (offsetOf text pos)
    Some col if col > 0 => leadingIndentMsg token base col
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
        LexedText { src, index, toks, offs, ends }
        (runPWith ctx parseProgram 0)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_locate") ((mem "locateOffset" false) (mem "locateTokenDiagnostic" false))))
(DUse false (UseGroup ("frontend" "parse_hints") ((mem "prescanDiagnostic" false) (mem "rawLiteralAfterDot" false) (mem "rawStringEndedEarly" false))))
(DUse false (UseGroup ("frontend" "parse_foreign") ((mem "foreignSyntax" false))))
(DUse false (UseGroup ("frontend" "parse_engine") ((mem "PR" true) (mem "PFail" true) (mem "ParserE" true) (mem "Parser" false) (mem "ParseContext" false) (mem "ParseMode" true) (mem "newParseContext" false) (mem "newParseContextWith" false) (mem "newParseContextLines" false) (mem "runPWith" false) (mem "runP" false) (mem "contextTokens" false) (mem "contextOffsets" false) (mem "contextLineStarts" false) (mem "getPos" false) (mem "peekTok" false) (mem "peekP" false) (mem "advance" false) (mem "failProblem" false) (mem "many" false) (mem "mark" false) (mem "rewind" false) (mem "contextCues" false) (mem "unexpectedTokenMsg" false) (mem "forgetDiscarded" false) (mem "discardedBeyond" false) (mem "reportedFailure" false) (mem "reportedFatal" false))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "ParsedSource" false) (mem "makeParsedSource" false) (mem "makeParseMetadata" false) (mem "parsedDecls" false) (mem "parsedPositions" false))))
(DUse true (UseGroup ("frontend" "parse_result") ((mem "ParseError" true) (mem "parseErrorDiagnostic" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "ParseDiagnosticKind" true) (mem "renderParseProblem" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "lineStartsOf" false) (mem "lineStartsOfChars" false) (mem "lineStartIndex" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "LexedSource" true) (mem "lexSource" false) (mem "tokenize" false) (mem "tokenizeWithOffsetPairs" false))))
(DUse true (UseGroup ("frontend" "parse_positions") ((mem "DeclPos" true) (mem "Positions" true) (mem "positionsDecls" false) (mem "positionsVariantLines" false) (mem "positionsLastContentLine" false) (mem "positionsChainLines" false) (mem "declPosLine" false) (mem "declPosEndLine" false) (mem "declPosNameLoc" false) (mem "declPosChildLocs" false))))
(DUse false (UseGroup ("frontend" "parse_positions") ((mem "positionsFromSpans" false))))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "isEofTok" false))))
(DUse false (UseGroup ("frontend" "parse_decls") ((mem "parseDecl" false))))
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
(DFunDef false "parseSourcePairsWithIndex" ((PVar "src") (PVar "tokList") (PVar "offPairs") (PVar "index")) (EBlock (DoLet false false (PVar "toks") (EApp (EVar "arrayFromList") (EVar "tokList"))) (DoLet false false (PVar "offs") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "offPairs")))) (DoLet false true (PVar "ends") (ELam ((PLit LUnit)) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "offPairs"))))) (DoLet false false (PVar "text") (ERecordCreate "LexedText" ((fa "src" (EVar "src")) (fa "index" (EVar "index")) (fa "toks" (EVar "toks")) (fa "offs" (EVar "offs")) (fa "ends" (EVar "ends"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "prescanErrorWithEnds") (EVar "src")) (EVar "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "parseErrorDiagnostic") (EVar "e")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ctx") (EApp (EApp (EApp (EVar "newParseContext") (EVar "src")) (EVar "toks")) (EApp (EVar "arrayFromList") (EVar "offPairs")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "programWithSpans")) (ELit (LInt 0))) (arm (PCon "POk" (PVar "spans") (PVar "pos")) ((GBool (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))))) (EApp (EVar "Ok") (EApp (EApp (EVar "publishSource") (EVar "ctx")) (EVar "spans")))) (arm (PCon "POk" PWild (PVar "pos")) () (EApp (EVar "Err") (EApp (EVar "parseErrorDiagnostic") (EApp (EApp (EApp (EVar "deepenLeftover") (EVar "ctx")) (EVar "text")) (EVar "pos"))))) (arm (PCon "PErr" (PVar "f") (PVar "pos")) () (EBlock (DoLet false false (PTuple (PVar "said") (PVar "at")) (EApp (EApp (EApp (EVar "reportedFailure") (EVar "ctx")) (EVar "f")) (EVar "pos"))) (DoExpr (EApp (EVar "Err") (EApp (EVar "parseErrorDiagnostic") (EApp (EApp (EApp (EVar "mkLocated") (EVar "text")) (EApp (EVar "failProblem") (EVar "said"))) (EVar "at"))))))) (arm (PCon "PFatal" (PVar "f") (PVar "pos")) () (EBlock (DoLet false false (PTuple (PVar "said") (PVar "at")) (EApp (EApp (EApp (EVar "reportedFatal") (EVar "ctx")) (EVar "f")) (EVar "pos"))) (DoExpr (EApp (EVar "Err") (EApp (EVar "parseErrorDiagnostic") (EApp (EApp (EApp (EVar "mkLocated") (EVar "text")) (EApp (EVar "failProblem") (EVar "said"))) (EVar "at")))))))))))))))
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
(DData Private "LexedText" () ((variant "LexedText" (ConNamed (field "src" (TyCon "String")) (field "index" (TyFun (TyCon "Unit") (TyCon "SourceIndex"))) (field "toks" (TyApp (TyCon "Array") (TyCon "Token"))) (field "offs" (TyApp (TyCon "Array") (TyCon "Int"))) (field "ends" (TyFun (TyCon "Unit") (TyApp (TyCon "Array") (TyCon "Int"))))))) ())
(DTypeSig false "offsetOf" (TyFun (TyCon "LexedText") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "offsetOf" ((PVar "text") (PVar "pos")) (EApp (EApp (EApp (EApp (EVar "locateOffset") (EFieldAccess (EVar "text") "toks")) (EFieldAccess (EVar "text") "offs")) (EApp (EVar "stringLength") (EFieldAccess (EVar "text") "src"))) (EVar "pos")))
(DTypeSig false "resultDeclsResult" (TyFun (TyCon "ParseContext") (TyFun (TyCon "LexedText") (TyFun (TyApp (TyCon "PR") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "resultDeclsResult" ((PVar "ctx") (PVar "text") (PCon "PErr" (PVar "f") (PVar "pos"))) (EBlock (DoLet false false (PTuple (PVar "said") (PVar "at")) (EApp (EApp (EApp (EVar "reportedFailure") (EVar "ctx")) (EVar "f")) (EVar "pos"))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EApp (EVar "mkLocated") (EVar "text")) (EApp (EVar "failProblem") (EVar "said"))) (EVar "at"))))))
(DFunDef false "resultDeclsResult" ((PVar "ctx") (PVar "text") (PCon "PFatal" (PVar "f") (PVar "pos"))) (EBlock (DoLet false false (PTuple (PVar "said") (PVar "at")) (EApp (EApp (EApp (EVar "reportedFatal") (EVar "ctx")) (EVar "f")) (EVar "pos"))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EApp (EVar "mkLocated") (EVar "text")) (EApp (EVar "failProblem") (EVar "said"))) (EVar "at"))))))
(DFunDef false "resultDeclsResult" ((PVar "ctx") (PVar "text") (PCon "POk" (PVar "ds") (PVar "pos"))) (EIf (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "text") "toks")) (EVar "pos"))) (EApp (EVar "Ok") (EVar "ds")) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EApp (EApp (EVar "deepenLeftover") (EVar "ctx")) (EVar "text")) (EVar "pos"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "deepenLeftover" (TyFun (TyCon "ParseContext") (TyFun (TyCon "LexedText") (TyFun (TyCon "Int") (TyCon "ParseError")))))
(DFunDef false "deepenLeftover" ((PVar "ctx") (PVar "text") (PVar "pos")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "discardedBeyond") (EVar "ctx")) (EVar "pos"))) (DoLet false false (PVar "saved") (EApp (EVar "mark") (EVar "ctx"))) (DoExpr (EApp (EVar "forgetDiscarded") (EVar "ctx"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseDecl")) (EVar "pos"))) (DoExpr (EApp (EVar "rewind") (EVar "saved"))) (DoLet false true (PVar "located") (ELam ((PTuple (PVar "f") (PVar "at"))) (EApp (EApp (EApp (EVar "mkLocated") (EVar "text")) (EApp (EVar "failProblem") (EVar "f"))) (EVar "at")))) (DoLet false true (PVar "leftover") (ELam (PWild) (EMatch (EVar "before") (arm (PCon "Some" (PVar "found")) () (EApp (EVar "located") (EVar "found"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "mkLocated") (EVar "text")) (EApp (EVar "GenericParse") (EApp (EApp (EVar "unexpectedLeftoverMsg") (EVar "text")) (EVar "pos")))) (EVar "pos")))))) (DoExpr (EMatch (EVar "result") (arm (PCon "PFatal" (PVar "f") (PVar "pos2")) () (EApp (EVar "located") (EApp (EApp (EApp (EVar "reportedFatal") (EVar "ctx")) (EVar "f")) (EVar "pos2")))) (arm (PCon "PErr" (PVar "f") (PVar "pos2")) () (EBlock (DoLet false false (PVar "deepest") (EApp (EApp (EApp (EVar "reportedFailure") (EVar "ctx")) (EVar "f")) (EVar "pos2"))) (DoLet false false (PVar "further") (EMatch (EVar "before") (arm (PCon "Some" (PVar "found")) () (EBinOp ">" (EApp (EVar "snd") (EVar "found")) (EApp (EVar "snd") (EVar "deepest")))) (arm (PCon "None") () (EVar "False")))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "snd") (EVar "deepest")) (EVar "pos")) (EApp (EVar "not") (EVar "further"))) (EApp (EVar "located") (EVar "deepest")) (EApp (EVar "leftover") (ELit LUnit)))))) (arm (PCon "POk" PWild PWild) () (EApp (EVar "leftover") (ELit LUnit)))))))
(DTypeSig false "mkLocated" (TyFun (TyCon "LexedText") (TyFun (TyCon "ParseDiagnosticKind") (TyFun (TyCon "Int") (TyCon "ParseError")))))
(DFunDef false "mkLocated" ((PAs "text" (PRec "LexedText" ((rf "src" None) (rf "index" None) (rf "toks" None) (rf "offs" None)) true)) (PVar "kind") (PVar "pos")) (EBlock (DoLet false false (PVar "srcLen") (EApp (EVar "stringLength") (EVar "src"))) (DoLet false false (PVar "ends") (EApp (EFieldAccess (EVar "text") "ends") (ELit LUnit))) (DoExpr (EMatch (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "rawStringEndedEarly") (EVar "src")) (EVar "index")) (EVar "toks")) (EVar "offs")) (ELam ((PLit LUnit)) (EVar "ends"))) (EApp (EApp (EApp (EApp (EVar "rawLiteralAfterDot") (EVar "src")) (EVar "toks")) (EVar "offs")) (EVar "pos"))) (arm (PTuple (PCon "Some" (PVar "early")) PWild) () (EApp (EVar "ParseError") (EVar "early"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "lit"))) () (EApp (EVar "ParseError") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (EVar "srcLen")) (EVar "RawStringAfterDot")) (EVar "lit")))) (arm (PTuple (PCon "None") (PCon "None")) () (EBlock (DoLet false false (PTuple (PVar "at") (PVar "said")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "pos") (EApp (EApp (EApp (EVar "leadingColonKind") (EVar "text")) (EVar "kind")) (EVar "pos")))) (EApp (EApp (EApp (EApp (EVar "foreignSyntax") (EVar "toks")) (EVar "offs")) (EVar "pos")) (EVar "kind")))) (DoExpr (EApp (EVar "ParseError") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EVar "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (EVar "srcLen")) (EVar "said")) (EVar "at"))))))))))
(DTypeSig false "leadingColonKind" (TyFun (TyCon "LexedText") (TyFun (TyCon "ParseDiagnosticKind") (TyFun (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "leadingColonKind" ((PVar "text") (PCon "GenericParse" (PVar "base")) (PVar "pos")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "text") "toks")) (EVar "pos")) (EVar "TColon")) (EApp (EVar "isSome") (EApp (EApp (EVar "leadingIndentAt") (EFieldAccess (EVar "text") "src")) (EApp (EApp (EVar "offsetOf") (EVar "text")) (EVar "pos"))))) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString "f"))) (EApp (EApp (EVar "nameBefore") (EFieldAccess (EVar "text") "toks")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))))) (DoExpr (EApp (EVar "GenericParse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "; a line cannot start with `:`, so put it at the end of the previous line, as in `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " :` then the indented type")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "leadingColonKind" (PWild (PVar "kind") PWild) (EVar "kind"))
(DTypeSig false "nameBefore" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nameBefore" ((PVar "toks") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TIdent" (PVar "n")) () (EApp (EVar "Some") (EVar "n"))) (arm (PCon "TNewline") () (EApp (EApp (EVar "nameBefore") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (arm (PCon "TIndent") () (EApp (EApp (EVar "nameBefore") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (arm (PCon "TDedent") () (EApp (EApp (EVar "nameBefore") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "leadingIndentAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "leadingIndentAt" ((PVar "src") (PVar "offset")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "src"))) (DoLet false false (PVar "lineStart") (EApp (EApp (EVar "leadingIndentLineStart") (EVar "chars")) (EBinOp "-" (EVar "offset") (ELit (LInt 1))))) (DoExpr (EIf (EApp (EApp (EApp (EVar "leadingIndentAllBlank") (EVar "chars")) (EVar "lineStart")) (EVar "offset")) (EApp (EVar "Some") (EBinOp "-" (EVar "offset") (EVar "lineStart"))) (EVar "None")))))
(DTypeSig false "leadingIndentLineStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "leadingIndentLineStart" ((PVar "chars") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (ELit (LInt 0)) (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")) (ELit (LChar "\n"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")) (ELit (LChar "\r")))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EApp (EVar "leadingIndentLineStart") (EVar "chars")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "leadingIndentAllBlank" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "leadingIndentAllBlank" ((PVar "chars") (PVar "i0") (PVar "limit")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "limit")) (EVar "True") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")) (arm (PLit (LChar " ")) () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm (PLit (LChar "\t")) () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm PWild () (EVar "False"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "unexpectedLeftoverMsg" (TyFun (TyCon "LexedText") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "unexpectedLeftoverMsg" ((PVar "text") (PVar "pos")) (EBlock (DoLet false false (PVar "token") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "text") "toks")) (EVar "pos"))) (DoLet false false (PVar "base") (EApp (EVar "unexpectedTokenMsg") (EVar "token"))) (DoExpr (EMatch (EApp (EApp (EVar "leadingIndentAt") (EFieldAccess (EVar "text") "src")) (EApp (EApp (EVar "offsetOf") (EVar "text")) (EVar "pos"))) (arm (PCon "Some" (PVar "col")) ((GBool (EBinOp ">" (EVar "col") (ELit (LInt 0))))) (EApp (EApp (EApp (EVar "leadingIndentMsg") (EVar "token")) (EVar "base")) (EVar "col"))) (arm PWild () (EVar "base"))))))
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
(DFunDef false "parseResultOver" ((PVar "mode") (PVar "src") (PVar "lineStarts") (PVar "toks") (PVar "offs") (PVar "spans")) (EBlock (DoLet false true (PVar "ends") (ELam ((PLit LUnit)) (EApp (EApp (EVar "arrayMakeWith") (EApp (EVar "arrayLength") (EVar "spans"))) (ELam ((PVar "i")) (EApp (EVar "snd") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "spans"))))))) (DoLet false true (PVar "index") (ELam ((PLit LUnit)) (EApp (EVar "indexSource") (EVar "src")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "prescanErrorWithEnds") (EVar "src")) (EVar "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ctx") (EApp (EApp (EApp (EApp (EApp (EVar "newParseContextLines") (EVar "mode")) (EVar "src")) (EVar "lineStarts")) (EVar "toks")) (EVar "spans"))) (DoExpr (EApp (EApp (EApp (EVar "resultDeclsResult") (EVar "ctx")) (ERecordCreate "LexedText" ((fa "src" (EVar "src")) (fa "index" (EVar "index")) (fa "toks" (EVar "toks")) (fa "offs" (EVar "offs")) (fa "ends" (EVar "ends"))))) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseProgram")) (ELit (LInt 0)))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_locate") ((mem "locateOffset" false) (mem "locateTokenDiagnostic" false))))
(DUse false (UseGroup ("frontend" "parse_hints") ((mem "prescanDiagnostic" false) (mem "rawLiteralAfterDot" false) (mem "rawStringEndedEarly" false))))
(DUse false (UseGroup ("frontend" "parse_foreign") ((mem "foreignSyntax" false))))
(DUse false (UseGroup ("frontend" "parse_engine") ((mem "PR" true) (mem "PFail" true) (mem "ParserE" true) (mem "Parser" false) (mem "ParseContext" false) (mem "ParseMode" true) (mem "newParseContext" false) (mem "newParseContextWith" false) (mem "newParseContextLines" false) (mem "runPWith" false) (mem "runP" false) (mem "contextTokens" false) (mem "contextOffsets" false) (mem "contextLineStarts" false) (mem "getPos" false) (mem "peekTok" false) (mem "peekP" false) (mem "advance" false) (mem "failProblem" false) (mem "many" false) (mem "mark" false) (mem "rewind" false) (mem "contextCues" false) (mem "unexpectedTokenMsg" false) (mem "forgetDiscarded" false) (mem "discardedBeyond" false) (mem "reportedFailure" false) (mem "reportedFatal" false))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "ParsedSource" false) (mem "makeParsedSource" false) (mem "makeParseMetadata" false) (mem "parsedDecls" false) (mem "parsedPositions" false))))
(DUse true (UseGroup ("frontend" "parse_result") ((mem "ParseError" true) (mem "parseErrorDiagnostic" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "ParseDiagnosticKind" true) (mem "renderParseProblem" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "lineStartsOf" false) (mem "lineStartsOfChars" false) (mem "lineStartIndex" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "LexedSource" true) (mem "lexSource" false) (mem "tokenize" false) (mem "tokenizeWithOffsetPairs" false))))
(DUse true (UseGroup ("frontend" "parse_positions") ((mem "DeclPos" true) (mem "Positions" true) (mem "positionsDecls" false) (mem "positionsVariantLines" false) (mem "positionsLastContentLine" false) (mem "positionsChainLines" false) (mem "declPosLine" false) (mem "declPosEndLine" false) (mem "declPosNameLoc" false) (mem "declPosChildLocs" false))))
(DUse false (UseGroup ("frontend" "parse_positions") ((mem "positionsFromSpans" false))))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "isEofTok" false))))
(DUse false (UseGroup ("frontend" "parse_decls") ((mem "parseDecl" false))))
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
(DFunDef false "parseSourcePairsWithIndex" ((PVar "src") (PVar "tokList") (PVar "offPairs") (PVar "index")) (EBlock (DoLet false false (PVar "toks") (EApp (EVar "arrayFromList") (EVar "tokList"))) (DoLet false false (PVar "offs") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "offPairs")))) (DoLet false true (PVar "ends") (ELam ((PLit LUnit)) (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "offPairs"))))) (DoLet false false (PVar "text") (ERecordCreate "LexedText" ((fa "src" (EVar "src")) (fa "index" (EMethodRef "index")) (fa "toks" (EVar "toks")) (fa "offs" (EVar "offs")) (fa "ends" (EVar "ends"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "prescanErrorWithEnds") (EVar "src")) (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "parseErrorDiagnostic") (EVar "e")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ctx") (EApp (EApp (EApp (EVar "newParseContext") (EVar "src")) (EVar "toks")) (EApp (EVar "arrayFromList") (EVar "offPairs")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "programWithSpans")) (ELit (LInt 0))) (arm (PCon "POk" (PVar "spans") (PVar "pos")) ((GBool (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))))) (EApp (EVar "Ok") (EApp (EApp (EVar "publishSource") (EVar "ctx")) (EVar "spans")))) (arm (PCon "POk" PWild (PVar "pos")) () (EApp (EVar "Err") (EApp (EVar "parseErrorDiagnostic") (EApp (EApp (EApp (EVar "deepenLeftover") (EVar "ctx")) (EVar "text")) (EVar "pos"))))) (arm (PCon "PErr" (PVar "f") (PVar "pos")) () (EBlock (DoLet false false (PTuple (PVar "said") (PVar "at")) (EApp (EApp (EApp (EVar "reportedFailure") (EVar "ctx")) (EVar "f")) (EVar "pos"))) (DoExpr (EApp (EVar "Err") (EApp (EVar "parseErrorDiagnostic") (EApp (EApp (EApp (EVar "mkLocated") (EVar "text")) (EApp (EVar "failProblem") (EVar "said"))) (EVar "at"))))))) (arm (PCon "PFatal" (PVar "f") (PVar "pos")) () (EBlock (DoLet false false (PTuple (PVar "said") (PVar "at")) (EApp (EApp (EApp (EVar "reportedFatal") (EVar "ctx")) (EVar "f")) (EVar "pos"))) (DoExpr (EApp (EVar "Err") (EApp (EVar "parseErrorDiagnostic") (EApp (EApp (EApp (EVar "mkLocated") (EVar "text")) (EApp (EVar "failProblem") (EVar "said"))) (EVar "at")))))))))))))))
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
(DData Private "LexedText" () ((variant "LexedText" (ConNamed (field "src" (TyCon "String")) (field "index" (TyFun (TyCon "Unit") (TyCon "SourceIndex"))) (field "toks" (TyApp (TyCon "Array") (TyCon "Token"))) (field "offs" (TyApp (TyCon "Array") (TyCon "Int"))) (field "ends" (TyFun (TyCon "Unit") (TyApp (TyCon "Array") (TyCon "Int"))))))) ())
(DTypeSig false "offsetOf" (TyFun (TyCon "LexedText") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "offsetOf" ((PVar "text") (PVar "pos")) (EApp (EApp (EApp (EApp (EVar "locateOffset") (EFieldAccess (EVar "text") "toks")) (EFieldAccess (EVar "text") "offs")) (EApp (EVar "stringLength") (EFieldAccess (EVar "text") "src"))) (EVar "pos")))
(DTypeSig false "resultDeclsResult" (TyFun (TyCon "ParseContext") (TyFun (TyCon "LexedText") (TyFun (TyApp (TyCon "PR") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "resultDeclsResult" ((PVar "ctx") (PVar "text") (PCon "PErr" (PVar "f") (PVar "pos"))) (EBlock (DoLet false false (PTuple (PVar "said") (PVar "at")) (EApp (EApp (EApp (EVar "reportedFailure") (EVar "ctx")) (EVar "f")) (EVar "pos"))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EApp (EVar "mkLocated") (EVar "text")) (EApp (EVar "failProblem") (EVar "said"))) (EVar "at"))))))
(DFunDef false "resultDeclsResult" ((PVar "ctx") (PVar "text") (PCon "PFatal" (PVar "f") (PVar "pos"))) (EBlock (DoLet false false (PTuple (PVar "said") (PVar "at")) (EApp (EApp (EApp (EVar "reportedFatal") (EVar "ctx")) (EVar "f")) (EVar "pos"))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EApp (EVar "mkLocated") (EVar "text")) (EApp (EVar "failProblem") (EVar "said"))) (EVar "at"))))))
(DFunDef false "resultDeclsResult" ((PVar "ctx") (PVar "text") (PCon "POk" (PVar "ds") (PVar "pos"))) (EIf (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "text") "toks")) (EVar "pos"))) (EApp (EVar "Ok") (EVar "ds")) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EApp (EApp (EVar "deepenLeftover") (EVar "ctx")) (EVar "text")) (EVar "pos"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "deepenLeftover" (TyFun (TyCon "ParseContext") (TyFun (TyCon "LexedText") (TyFun (TyCon "Int") (TyCon "ParseError")))))
(DFunDef false "deepenLeftover" ((PVar "ctx") (PVar "text") (PVar "pos")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "discardedBeyond") (EVar "ctx")) (EVar "pos"))) (DoLet false false (PVar "saved") (EApp (EVar "mark") (EVar "ctx"))) (DoExpr (EApp (EVar "forgetDiscarded") (EVar "ctx"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseDecl")) (EVar "pos"))) (DoExpr (EApp (EVar "rewind") (EVar "saved"))) (DoLet false true (PVar "located") (ELam ((PTuple (PVar "f") (PVar "at"))) (EApp (EApp (EApp (EVar "mkLocated") (EVar "text")) (EApp (EVar "failProblem") (EVar "f"))) (EVar "at")))) (DoLet false true (PVar "leftover") (ELam (PWild) (EMatch (EVar "before") (arm (PCon "Some" (PVar "found")) () (EApp (EVar "located") (EVar "found"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "mkLocated") (EVar "text")) (EApp (EVar "GenericParse") (EApp (EApp (EVar "unexpectedLeftoverMsg") (EVar "text")) (EVar "pos")))) (EVar "pos")))))) (DoExpr (EMatch (EVar "result") (arm (PCon "PFatal" (PVar "f") (PVar "pos2")) () (EApp (EVar "located") (EApp (EApp (EApp (EVar "reportedFatal") (EVar "ctx")) (EVar "f")) (EVar "pos2")))) (arm (PCon "PErr" (PVar "f") (PVar "pos2")) () (EBlock (DoLet false false (PVar "deepest") (EApp (EApp (EApp (EVar "reportedFailure") (EVar "ctx")) (EVar "f")) (EVar "pos2"))) (DoLet false false (PVar "further") (EMatch (EVar "before") (arm (PCon "Some" (PVar "found")) () (EBinOp ">" (EApp (EVar "snd") (EVar "found")) (EApp (EVar "snd") (EVar "deepest")))) (arm (PCon "None") () (EVar "False")))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "snd") (EVar "deepest")) (EVar "pos")) (EApp (EVar "not") (EVar "further"))) (EApp (EVar "located") (EVar "deepest")) (EApp (EVar "leftover") (ELit LUnit)))))) (arm (PCon "POk" PWild PWild) () (EApp (EVar "leftover") (ELit LUnit)))))))
(DTypeSig false "mkLocated" (TyFun (TyCon "LexedText") (TyFun (TyCon "ParseDiagnosticKind") (TyFun (TyCon "Int") (TyCon "ParseError")))))
(DFunDef false "mkLocated" ((PAs "text" (PRec "LexedText" ((rf "src" None) (rf "index" None) (rf "toks" None) (rf "offs" None)) true)) (PVar "kind") (PVar "pos")) (EBlock (DoLet false false (PVar "srcLen") (EApp (EVar "stringLength") (EVar "src"))) (DoLet false false (PVar "ends") (EApp (EFieldAccess (EVar "text") "ends") (ELit LUnit))) (DoExpr (EMatch (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "rawStringEndedEarly") (EVar "src")) (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (ELam ((PLit LUnit)) (EVar "ends"))) (EApp (EApp (EApp (EApp (EVar "rawLiteralAfterDot") (EVar "src")) (EVar "toks")) (EVar "offs")) (EVar "pos"))) (arm (PTuple (PCon "Some" (PVar "early")) PWild) () (EApp (EVar "ParseError") (EVar "early"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "lit"))) () (EApp (EVar "ParseError") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (EVar "srcLen")) (EVar "RawStringAfterDot")) (EVar "lit")))) (arm (PTuple (PCon "None") (PCon "None")) () (EBlock (DoLet false false (PTuple (PVar "at") (PVar "said")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "pos") (EApp (EApp (EApp (EVar "leadingColonKind") (EVar "text")) (EVar "kind")) (EVar "pos")))) (EApp (EApp (EApp (EApp (EVar "foreignSyntax") (EVar "toks")) (EVar "offs")) (EVar "pos")) (EVar "kind")))) (DoExpr (EApp (EVar "ParseError") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "locateTokenDiagnostic") (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (EVar "srcLen")) (EVar "said")) (EVar "at"))))))))))
(DTypeSig false "leadingColonKind" (TyFun (TyCon "LexedText") (TyFun (TyCon "ParseDiagnosticKind") (TyFun (TyCon "Int") (TyCon "ParseDiagnosticKind")))))
(DFunDef false "leadingColonKind" ((PVar "text") (PCon "GenericParse" (PVar "base")) (PVar "pos")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "text") "toks")) (EVar "pos")) (EVar "TColon")) (EApp (EVar "isSome") (EApp (EApp (EVar "leadingIndentAt") (EFieldAccess (EVar "text") "src")) (EApp (EApp (EVar "offsetOf") (EVar "text")) (EVar "pos"))))) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString "f"))) (EApp (EApp (EVar "nameBefore") (EFieldAccess (EVar "text") "toks")) (EBinOp "-" (EVar "pos") (ELit (LInt 1)))))) (DoExpr (EApp (EVar "GenericParse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "; a line cannot start with `:`, so put it at the end of the previous line, as in `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " :` then the indented type")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "leadingColonKind" (PWild (PVar "kind") PWild) (EVar "kind"))
(DTypeSig false "nameBefore" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nameBefore" ((PVar "toks") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")) (arm (PCon "TIdent" (PVar "n")) () (EApp (EVar "Some") (EVar "n"))) (arm (PCon "TNewline") () (EApp (EApp (EVar "nameBefore") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (arm (PCon "TIndent") () (EApp (EApp (EVar "nameBefore") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (arm (PCon "TDedent") () (EApp (EApp (EVar "nameBefore") (EVar "toks")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "leadingIndentAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "leadingIndentAt" ((PVar "src") (PVar "offset")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "src"))) (DoLet false false (PVar "lineStart") (EApp (EApp (EVar "leadingIndentLineStart") (EVar "chars")) (EBinOp "-" (EVar "offset") (ELit (LInt 1))))) (DoExpr (EIf (EApp (EApp (EApp (EVar "leadingIndentAllBlank") (EVar "chars")) (EVar "lineStart")) (EVar "offset")) (EApp (EVar "Some") (EBinOp "-" (EVar "offset") (EVar "lineStart"))) (EVar "None")))))
(DTypeSig false "leadingIndentLineStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "leadingIndentLineStart" ((PVar "chars") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (ELit (LInt 0)) (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")) (ELit (LChar "\n"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")) (ELit (LChar "\r")))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EApp (EVar "leadingIndentLineStart") (EVar "chars")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "leadingIndentAllBlank" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "leadingIndentAllBlank" ((PVar "chars") (PVar "i0") (PVar "limit")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "limit")) (EVar "True") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")) (arm (PLit (LChar " ")) () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm (PLit (LChar "\t")) () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm PWild () (EVar "False"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "unexpectedLeftoverMsg" (TyFun (TyCon "LexedText") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "unexpectedLeftoverMsg" ((PVar "text") (PVar "pos")) (EBlock (DoLet false false (PVar "token") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "text") "toks")) (EVar "pos"))) (DoLet false false (PVar "base") (EApp (EVar "unexpectedTokenMsg") (EVar "token"))) (DoExpr (EMatch (EApp (EApp (EVar "leadingIndentAt") (EFieldAccess (EVar "text") "src")) (EApp (EApp (EVar "offsetOf") (EVar "text")) (EVar "pos"))) (arm (PCon "Some" (PVar "col")) ((GBool (EBinOp ">" (EVar "col") (ELit (LInt 0))))) (EApp (EApp (EApp (EVar "leadingIndentMsg") (EVar "token")) (EVar "base")) (EVar "col"))) (arm PWild () (EVar "base"))))))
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
(DFunDef false "parseResultOver" ((PVar "mode") (PVar "src") (PVar "lineStarts") (PVar "toks") (PVar "offs") (PVar "spans")) (EBlock (DoLet false true (PVar "ends") (ELam ((PLit LUnit)) (EApp (EApp (EVar "arrayMakeWith") (EApp (EVar "arrayLength") (EVar "spans"))) (ELam ((PVar "i")) (EApp (EVar "snd") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "spans"))))))) (DoLet false true (PVar "index") (ELam ((PLit LUnit)) (EApp (EVar "indexSource") (EVar "src")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "prescanErrorWithEnds") (EVar "src")) (EMethodRef "index")) (EVar "toks")) (EVar "offs")) (EVar "ends")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ctx") (EApp (EApp (EApp (EApp (EApp (EVar "newParseContextLines") (EVar "mode")) (EVar "src")) (EVar "lineStarts")) (EVar "toks")) (EVar "spans"))) (DoExpr (EApp (EApp (EApp (EVar "resultDeclsResult") (EVar "ctx")) (ERecordCreate "LexedText" ((fa "src" (EVar "src")) (fa "index" (EMethodRef "index")) (fa "toks" (EVar "toks")) (fa "offs" (EVar "offs")) (fa "ends" (EVar "ends"))))) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "parseProgram")) (ELit (LInt 0)))))))))))
