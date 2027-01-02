# META
source_lines=879
stages=DESUGAR,MARK
# SOURCE
-- Self-hosted doctest extraction + running.
--
-- `medaka test <file>` runs the examples authored in comments:
--
--   -- > expr          an input line (the expression to evaluate)
--   -- >   more        a further line of it, indented under the first
--   -- result          the expected rendering of `debug (expr)`
--
-- Block comments `{- … > expr … -}` are expanded to the same line form first.
-- For each example with an expected line we synthesize one
-- `example () = debug (expr)` unit function (`debug` is the prelude's, whatever
-- the file declares), run the file (single-file or
-- multi-module, mirroring Phase 92's two paths), call it, render the result, and
-- compare against the expected text.  Examples without an expected line are
-- "smoke" examples: synthesized raw (`example () = expr`) and only checked to
-- evaluate without error.  The synth is a function, not a value, because a
-- top-level value must have an empty effect row (T-TOPLEVEL-EFFECT) and an
-- example may perform effects.
--
-- This module is pure extraction + the run plumbing (Example/RunResult types,
-- buildDetailsFrom, hasUseDecls); the comment side channel comes from
-- compiler/frontend/lexer.mdk (`collectComments`), the run drivers (single/multi) from
-- compiler/tools/test_cmd.mdk.

import list.{findMap, zipWith}
import frontend.lexer.{Comment, commentLine, commentText}
import frontend.ast.{
  Decl(..), Expr(..), UsePath(..), preludeAlias, preludeQualified
}
import frontend.parser.{parseLocatedResult, parseErrorMessage}
import frontend.desugar.{desugarStamped, moduleAliases, qualifyAliasRefsWith}
import frontend.import_qualifier.{qualifierAliases}
import support.util.{
  listLen, reverseL, joinNl, startsWith, splitNl, isEmptyL, preludeModuleId
}
import support.ordmap.{OrdMap, omLookup}
import json.{Json(..)}
import regex.{Regex, compileOrPanic, isMatch, find}
import int.{toStringRadix}
import char.{isAlphaAscii, isSpace}
import string.{
  contains, padLeft, repeat, replaceAll, stripPrefix, toUpper, trimAscii
}
import list.{dropWhileEnd, partition, takeWhile, uniqueBy}

-- ── Data ──────────────────────────────────────────────────────────────────

-- An extracted example: the input expression text, the optional expected
-- rendering, and the 1-based source line of the input line (for `loc`).
public export data Example = Example String (Option String) Int

export
exampleInput : Example -> String
exampleInput (Example i _ _) = i

-- Exported for the native execution engine (compiler/tools/native_doctest.mdk),
-- which must know whether an example carries an expected block:
-- `synthSrcNamed` renders one as `debug (…)` (a String, printable) and a smoke example raw (an
-- arbitrary, not-necessarily-printable type), and the synthesized `main` has to
-- treat the two differently.
export
exampleExpected : Example -> Option String
exampleExpected (Example _ e _) = e

export
exampleLine : Example -> Int
exampleLine (Example _ _ l) = l

-- The text an example is reported under: its first line, marked when more
-- follow.
export
exampleLabel : Example -> String
exampleLabel ex = match splitNl (exampleInput ex)
  first :: _ :: _ => first ++ " ..."
  _ => exampleInput ex

severalLines : Example -> Bool
severalLines ex = listLen (splitNl (exampleInput ex)) > 1

-- The outcome of running one example.
public export data ExResult =
  | Pass String String
  -- expected, actual
  | Fail String String String
  -- message, expected, actual
  | Errored String  -- message
  -- why the program that holds it did not build
  | Unbuilt String
  -- why it did not run
  | Unrun String
  deriving (Eq, Debug)

-- The outcome of one `test` or example, with its name and the line it is on.
public export data TestRow = TestRow {
  name : String,
  line : Int,
  result : ExResult,
}

-- [result] with what its test wrote to standard output ([out]) and standard
-- error ([err]) under its message.  A pass carries neither: the report of a
-- passing test is its one line.
export
withPrinted : String -> String -> ExResult -> ExResult
withPrinted _ _ (Pass expected actual) = Pass expected actual
withPrinted out err (Fail msg expected actual) =
  Fail (printedUnder msg out err) expected actual
withPrinted out err (Errored msg) = Errored (printedUnder msg out err)
withPrinted out err (Unrun why) = Unrun (printedUnder why out err)
withPrinted _ _ (Unbuilt why) = Unbuilt why

-- [msg] with [out] and [err] under it, each stream under its heading.
export
printedUnder : String -> String -> String -> String
printedUnder msg out err =
  joinNl
    ([msg]
      ++ printedBlock "standard output" out
      ++ printedBlock "standard error" err)

-- A stream's lines under a heading, or nothing when it holds no text.  The
-- blank lines that end it are dropped: a probe ends each stream's part with
-- one of its own.
printedBlock : String -> String -> List String
printedBlock stream text = match dropWhileEnd (== "") (splitNl text)
  [] => []
  lines => printedHeading stream :: map ("  " ++ _) lines

printedHeading : String -> String
printedHeading stream = "printed on \{stream}:"

-- [msg] without what `withPrinted` put under it.  A pin records a test's
-- verdict, and what the test printed on the way is not part of it.  A message
-- that holds a heading line of its own is cut at that line.
export
withoutPrinted : String -> String
withoutPrinted msg = joinNl (takeWhile (not << isPrintedHeading) (splitNl msg))

isPrintedHeading : String -> Bool
isPrintedHeading line =
  line == printedHeading "standard output"
    || line == printedHeading "standard error"

public export data RunResult =
  RunResult Int Int Int Int (List (Example, ExResult))
-- total passed failed errors details

export
runPassed : RunResult -> Int
runPassed (RunResult _ p _ _ _) = p

export
runFailed : RunResult -> Int
runFailed (RunResult _ _ f _ _) = f

export
runErrors : RunResult -> Int
runErrors (RunResult _ _ _ e _) = e

-- How many of the errors of [result] are examples that did not run.
export
runUnrun : RunResult -> Int
runUnrun (RunResult _ _ _ _ d) = countResult didNotRun d

export
runDetails : RunResult -> List (Example, ExResult)
runDetails (RunResult _ _ _ _ d) = d

-- ── engine selection (#81 Stage 3) ──────────────────────────────────────────
-- Which execution engine renders an example's actual value. `EngInterp` is
-- today's tree-walking interpreter (compiler/eval/eval.mdk); `EngNative`
-- compiles the module under test to a real native binary and runs it (Stage 2,
-- `compiler/tools/native_doctest.mdk`); `EngWasm` builds the same probe for
-- `wasmgc/node` and runs it under Node (`compiler/tools/probe_backend.mdk`).
-- A `RunResult` itself doesn't carry which engine produced it — this type
-- exists purely to SELECT the engine at a call site and to name it when
-- reporting, so callers can derive labels/JSON fields from the engine(s)
-- actually run instead of hardcoding a string that would start lying the day a
-- second engine ships.
public export data Engine = EngInterp | EngNative | EngWasm | EngVm

export
engineName : Engine -> String
engineName EngInterp = "eval"
engineName EngNative = "native"
engineName EngWasm = "wasm"
engineName EngVm = "vm"

-- ── reporting ────────────────────────────────────────────────────────────
-- The per-example `ok`/`FAIL`/`ERROR` lines and the `(F failed, E errors)`
-- summary suffix.  These live HERE, beside `RunResult`, rather than in a driver:
-- a `RunResult` is engine-agnostic (Stage 1 raised `buildDetailsFrom` above the
-- interpreter), so every engine's report must look identical or the two engines'
-- output could not be compared.  `compiler/tools/test_report.mdk` (`medaka test`) and
-- `compiler/entries/native_doctest_probe_main.mdk` (native) both render through
-- these — they were three duplicated bodies until #81 Stage 2.

export
doctestFailSuffix : RunResult -> String
doctestFailSuffix result
  | runFailed result > 0 || runErrors result > 0 =
    let unrun = runUnrun result
    " (\{intToString (runFailed result)} failed, \{intToString (runErrors result - unrun)} errors\{notRunPart unrun})"
  | otherwise = ""

-- The part of a summary's suffix that counts what did not run: empty for none,
-- so that a run in which everything ran reads as it would without it.
export
notRunPart : Int -> String
notRunPart 0 = ""
notRunPart n = ", \{intToString n} not run"

export
printDoctestDetails : String -> List (Example, ExResult) -> <IO> Unit
printDoctestDetails target details =
  each ((ex, res) => printDoctestOne target ex res) details

printDoctestOne : String -> Example -> ExResult -> <IO> Unit
printDoctestOne target ex res =
  let loc = "\{target}:\{intToString (exampleLine ex)}"
  match res
    Pass _ _ => putStrLn "  ok   \{loc}: \{exampleLabel ex}"
    Fail _ expected actual =>
      putStrLn "  FAIL \{loc}: \{exampleLabel ex}"
      putStrLn ("       expected: " ++ expected)
      putStrLn ("         actual: " ++ actual)
      putStrLn ("     differs at: " ++ firstDifference expected actual)
    Errored msg =>
      putStrLn "  ERROR \{loc}: \{exampleLabel ex}"
      putStrLn ("        " ++ msg)
    Unbuilt why => printExampleNotRun loc ex why
    Unrun why => printExampleNotRun loc ex why

printExampleNotRun : String -> Example -> String -> <IO> Unit
printExampleNotRun loc ex why =
  putStrLn "  NOT RUN \{loc}: \{exampleLabel ex}"
  putStrLn ("        " ++ why)

-- Names each comment line that looks like an example and was not run.
export
printNotRun : String -> List NotRun -> <IO> Unit
printNotRun _ [] = ()
printNotRun target lines =
  each
    ((NotRun line text) =>
      putStrLn "  NOT RUN \{target}:\{intToString line}: \{text}")
    lines
  putStrLn
    "        an example's line is `-- > expr`, or `> expr` on a line of its own in a block comment; where the line is prose, an empty comment line under it says so"

-- Where the expected and the actual text first part, with the code point each
-- has there: two texts can print alike, as a combining mark after a letter
-- does beside the letter written whole, or a space at the end of a line.
firstDifference : String -> String -> String
firstDifference expected actual =
  let e = stringToChars expected
  let a = stringToChars actual
  let k = commonPrefix e a
  "character \{intToString (k + 1)}, \{codePointAt e k} expected and \{codePointAt a k} actual"

commonPrefix : Array Char -> Array Char -> Int
commonPrefix e a = go 0
  where
    go i
      | i < arrayLength e
        && i < arrayLength a
        && arrayGetUnsafe i e == arrayGetUnsafe i a = go (i + 1)
      | otherwise = i

codePointAt : Array Char -> Int -> String
codePointAt cs k
  | k >= arrayLength cs = "the end"
  | otherwise =
    let digits = optionOr "" (toStringRadix 16 (charCode (arrayGetUnsafe k cs)))
    "U+" ++ padLeft 4 '0' (toUpper digits)

-- ── small string helpers (compiler avoids the stdlib) ──────────────────────

-- length of a string
slen : String -> Int
slen s = stringLength s

-- startsWith → support/util.mdk (imported above).
-- trim → string.trimAscii (imported above).

-- splitNl → support/util.mdk (imported above; #242 dedup of the splitNl cluster).

-- ── Comment classification ──────────────────────────────────────────────
-- We work over (line, text) pairs rather than the lexer's `Comment` type:
-- the lexer exports `Comment` abstractly (no constructor), and block-comment
-- expansion must synthesize new per-line entries.  `text` carries the FULL
-- lexeme incl. the `--` delimiter, so an input line reads `-- > expr` and an
-- expected line `-- result`.

clText : (Int, String) -> String
clText (_, t) = t

clLine : (Int, String) -> Int
clLine (l, _) = l

-- Compiled once: the two comment-lexeme prefixes doctest input/expected lines
-- key on. The slice offset that follows each prefix check is the MATCH'S OWN
-- end position, not a re-typed literal 5 / 3.
inputLineRe : Regex
inputLineRe = compileOrPanic "^-- > "

expectedLineRe : Regex
expectedLineRe = compileOrPanic "^-- "

isInputLine : (Int, String) -> Bool
isInputLine c = isMatch inputLineRe (clText c)

inputBody : (Int, String) -> String
inputBody c =
  let t = clText c
  match find inputLineRe t
    Some m => stringSlice m.end (slen t) t
    None => ""

isExpectedLine : (Int, String) -> Bool
isExpectedLine c =
  let t = clText c
  isMatch expectedLineRe t && not (isInputLine c)

expectedBody : (Int, String) -> String
expectedBody c =
  let t = clText c
  match find expectedLineRe t
    Some m => stringSlice m.end (slen t) t
    None => ""

isBlankComment : (Int, String) -> Bool
isBlankComment c = clText c == "--"

isBlockComment : (Int, String) -> Bool
isBlockComment c = startsWith "{-" (clText c)

-- A lint directive is an instruction to a tool about the code under it and no
-- line of an example.
isLintDirective : (Int, String) -> Bool
isLintDirective c = startsWith "-- lint-disable-" (clText c)

-- ── Block-comment expansion ────────────────────────────────────────────────
-- A `{- … -}` lexeme is one entry with embedded newlines.  Re-shape each inner
-- line into the line-comment form the extractor understands:
--   blank inner line  → "--"
--   other inner line  → "-- <trimmed>"
-- so an inner `> expr` becomes "-- > expr".  Line numbers stay accurate: inner
-- line i sits on the opener line + i.
expandBlock : (Int, String) -> List (Int, String)
expandBlock c =
  let t = clText c
  let n = slen t
  let inner = if n >= 4 then stringSlice 2 (n - 2) t else ""
  expandLines (clLine c) 0 (splitNl inner)

expandLines : Int -> Int -> List String -> List (Int, String)
expandLines _ _ [] = []
expandLines baseLine i (line :: rest) =
  let trimmed = trimAscii line
  let text = if trimmed == "" then "--" else "-- " ++ trimmed
  (baseLine + i, text) :: expandLines baseLine (i + 1) rest

-- ── Phase 1: split into adjacent blocks ─────────────────────────────────────
-- A `--` bare comment, a lint directive or a gap in line numbers ends the
-- current block.

splitIntoBlocks : List (Int, String) -> List (List (Int, String))
splitIntoBlocks comments = reverseL (blocksGo [] [] 0 comments)

blocksGo : List (List (Int, String)) ->
  List (Int, String) ->
  Int ->
  List (Int, String) ->
  List (List (Int, String))
blocksGo acc current _ [] =
  if isEmptyL current then acc else reverseL current :: acc
blocksGo acc current lastLine (c :: rest)
  | isBlankComment c || isLintDirective c =
    let acc2 = if isEmptyL current then acc else reverseL current :: acc
    blocksGo acc2 [] (clLine c) rest
  | isEmptyL current || clLine c == lastLine + 1 =
    blocksGo acc (c :: current) (clLine c) rest
  | otherwise = blocksGo (reverseL current :: acc) [c] (clLine c) rest

-- ── Phase 2: extract examples from one adjacent block ───────────────────────

-- Carry the in-progress example: optional (input, line) and the reversed list
-- of expected lines accumulated so far.
sealExample : Option (String, Int) -> List String -> Option Example
sealExample None _ = None
sealExample (Some (inp, ln)) expectedRev =
  let exp = match reverseL expectedRev
    [] => None
    lines => Some (joinNl lines)
  Some (Example inp exp ln)

-- An input line indented under the input line above it is a further line of
-- that example, as an indented line continues an expression in code. Once the
-- example has a result line, an input line starts the next one.
continued : Option (String, Int) ->
  List String ->
  String ->
  Option (String, Int)
continued (Some (inp, ln)) [] body
  | startsWith " " body || startsWith "\t" body = Some ("\{inp}\n\{body}", ln)
continued _ _ _ = None

extractFromBlock : List (Int, String) -> List Example
extractFromBlock block = reverseL (extractGo [] None [] block)

extractGo : List Example ->
  Option (String, Int) ->
  List String ->
  List (Int, String) ->
  List Example
extractGo examples curInput expectedRev [] =
  match sealExample curInput expectedRev
    None => examples
    Some ex => ex :: examples
extractGo examples curInput expectedRev (c :: rest)
  | isInputLine c = match continued curInput expectedRev (inputBody c)
    Some longer => extractGo examples (Some longer) [] rest
    None =>
      let examples2 = match sealExample curInput expectedRev
        None => examples
        Some ex => ex :: examples
      extractGo examples2 (Some (inputBody c, clLine c)) [] rest
  | isExpectedLine c = match curInput
    None => extractGo examples None [] rest
    Some _ => extractGo examples curInput (expectedBody c :: expectedRev) rest
  | otherwise =
    let examples2 = match sealExample curInput expectedRev
      None => examples
      Some ex => ex :: examples
    extractGo examples2 None [] rest

-- ── Public extraction ───────────────────────────────────────────────────────

export
extractExamples : List Comment -> List Example
extractExamples comments =
  let pairs = map commentToPair comments
  let expanded = expandBlockComments pairs
  flatMap extractFromBlock (splitIntoBlocks expanded)

-- A comment line that has an example's shape and is not one: its source line and
-- its text.
public export data NotRun = NotRun Int String deriving (Eq, Debug)

-- The lines of [comments] that read as an example with its result and are none, since
-- the `>` does not stand where an example's does: `--  > e`, `--> e`, `-- | > e` or
-- `-- >e`, with a line of text under it.  Such a line under an example is a line of
-- that example's result, which the run compares.
export
notRunExamples : List Comment -> List NotRun
notRunExamples comments =
  flatMap
    (notRunIn False)
    (splitIntoBlocks (expandBlockComments (map commentToPair comments)))

notRunIn : Bool -> List (Int, String) -> List NotRun
notRunIn inExample0 block = go inExample0 block
  where
    go _ [] = []
    go inExample (c :: rest)
      | isInputLine c = go True rest
      | not inExample && readsAsInput c && resultFollows rest =
        NotRun (clLine c) (inputText c) :: go False rest
      | otherwise = go (inExample && isExpectedLine c) rest

resultFollows : List (Int, String) -> Bool
resultFollows [] = False
resultFollows (c :: _) =
  let text = commentLineText c
  text /= "" && not (startsWith ">" text)

commentLineText : (Int, String) -> String
commentLineText c = trimAscii (stringSlice 2 (slen (clText c)) (clText c))

-- [c]'s text without a doc comment's `| `; a line of code may begin with `|>`.
inputText : (Int, String) -> String
inputText c =
  let text = commentLineText c
  if startsWith "| " text then
    trimAscii (stringSlice 1 (slen text) text)
  else
    text

-- `> e` with any blank after the `>`, or `>e` where `e` begins as a name, a literal in
-- quotes or a bracket: prose writes `>6` and `>=`.
readsAsInput : (Int, String) -> Bool
readsAsInput c = match stringToChars (inputText c)
  cs if arrayLength cs > 1 && arrayGetUnsafe 0 cs == '>' =>
    let next = arrayGetUnsafe 1 cs
    isSpace next || isAlphaAscii next || contains (charToStr next) "_([{\"'"
  _ => False

commentToPair : Comment -> (Int, String)
commentToPair c = (commentLine c, commentText c)

expandBlockComments : List (Int, String) -> List (Int, String)
expandBlockComments comments =
  flatMap (c => if isBlockComment c then blockWithFences c else [c]) comments

-- A block comment ends on its own line, so an adjacent `--` comment would
-- otherwise read as a continuation of the block's last expected line. Bare `--`
-- fences on both sides keep the block's examples self-contained.
blockWithFences : (Int, String) -> List (Int, String)
blockWithFences c = (clLine c, "--") :: expandBlock c ++ [(clLine c, "--")]

-- ── Synthesizing the per-example binding ────────────────────────────────────
-- An example with an expected line is rendered through the user-facing `debug`
-- (so the comparison is against the language's own Debug contract, matching
-- ppValue (VString s) = s); a smoke example stays raw.  Either way the binding
-- is a unit function, written `example () = rhs` and given the binder
-- `synthBinderName i` once parsed, and every engine calls it under that binder.

-- The source of one example's binding in a compiled probe.  [name] is the
-- binding's and [shown] is how the probe spells the prelude's `debug`: both are
-- names the target's source cannot hold, so it neither captures the binding nor
-- shadows the rendering.  The evaluator reads the parsed binding instead
-- (`buildSynthResults`).
export
synthSrcNamed : String -> String -> Example -> String
synthSrcNamed shown name ex = match exampleExpected ex
  Some _ =>
    if severalLines ex then
      "\{rawSynth (valueBinder name) ex}\n\{name} () = \{shown} (\{valueBinder name} ())"
    else
      "\{name} () = \{shown} (\{exampleInput ex})"
  None => rawSynth name ex

-- The example as the body of a function, where its later lines read by the
-- layout rule. Between the brackets of `debug (…)` no line break ends a
-- `match` arm or a statement, so an example of several lines is not written
-- there.
rawSynth : String -> Example -> String
rawSynth name ex = "\{name} () = \{exampleInput ex}"

-- Per-example synth outcome (issue #55): the compiler's panicking `parse`
-- would abort every doctest in the file the moment ONE example is malformed
-- (a Markdown blockquote in a doc comment, for instance, extracts as a
-- "smoke" example and then fails to parse as Medaka source).  Route each
-- example through `parseResult` (the LSP's non-panicking parse entry,
-- `frontend/parser.mdk`) individually, so one bad example becomes a single
-- located `Errored` result (see the per-example result builder below) instead of zeroing the
-- whole file's coverage.
--
-- Each example is parsed located, on its own doctest line (the source is padded to
-- it), so a diagnostic the typechecker raises on the example's binding names the
-- example (`exampleDiagLines`, tools/test_trees.mdk).
--
-- `targetDecls` is the tested file's own decls (the user decls at the call
-- site) — each example is parsed and desugared as its own tiny standalone
-- program (`example () = (<expr>)`, no `import … as A` decl of its own), so a
-- reference like `H.foo` would otherwise never see the target file's alias
-- table (#3206) and reach eval as a bare, unbound `H`.  `moduleAliases`
-- reads that table from `targetDecls`; `qualifyAliasRefsWith` applies it to
-- the synth decl the same way `desugar` applies a module's own aliases to
-- itself.
--
-- The parsed binder of example i is replaced by `synthBinderName i`, a name no
-- module can declare, so no declaration of a module collides with an example or
-- is read for it, by resolve or by the interpreter.
buildSynthResults : String ->
  List Decl ->
  List Example ->
  List (Result String (List Decl))
buildSynthResults targetId targetDecls examples = go 0 examples
  where
    aliases = moduleAliases targetDecls
    rendering = renderingOf targetId
    go _ [] = []
    go i (ex :: rest) =
      synthOne targetId targetDecls aliases rendering i ex :: go (i + 1) rest

-- The function the result of an example of the module [targetId] is rendered by: the
-- prelude's `debug`, under the reserved alias desugar reaches the prelude
-- through, which no declaration of the file shadows.  The prelude cannot import
-- itself, so its own examples name its own `debug`.
renderingOf : String -> Expr
renderingOf targetId
  | targetId == preludeModuleId = EVar "debug"
  | otherwise = EVar (preludeQualified "debug")

-- The examples one run selected, each beside the binding made for it or the
-- error that kept it from having one.  The two lists align.
public export data DoctestBatch = DoctestBatch {
  examples : List Example,
  bindings : List (Result String (List Decl)),
}

-- [examples] of the module [targetId], which declares [targetDecls], with their
-- bindings.
export
doctestBatch : String -> List Decl -> List Example -> DoctestBatch
doctestBatch targetId targetDecls examples = DoctestBatch {
  examples = examples,
  bindings = buildSynthResults targetId targetDecls examples,
}

-- A qualifier the module's imports derive and only the example writes is bound
-- by an `import m as Q` carried with the example (`qualifierAliases`); desugar
-- reads that import as it reads a module's own.
--
-- The binding is parsed from the example alone and its rendering is put on the
-- parse, so no source text has to spell the renderer.
synthOne : String ->
  List Decl ->
  List String ->
  Expr ->
  Int ->
  Example ->
  Result String (List Decl)
synthOne targetId targetDecls aliases rendering i ex =
  let pad = repeat (exampleLine ex - 1) "\n"
  let judged = isSome (exampleExpected ex)
  let src =
    if judged && not (severalLines ex) then
      "example () = (\{exampleInput ex})"
    else
      rawSynth "example" ex
  match parseLocatedResult (pad ++ src)
    Ok ds =>
      let shown = bindExample i (if judged then EApp rendering else identity) ds
      let bound = shown ++ qualifierAliases shown targetDecls
      Ok (desugarStamped targetId "" (qualifyAliasRefsWith aliases bound))
    Err e => Err ("parse error: " ++ parseErrorMessage e)

-- Example [i]'s parsed function under its own binder, with [shown] around its
-- body.
bindExample : Int -> (Expr -> Expr) -> List Decl -> List Decl
bindExample i shown ((DFunDef pub _ ps body loc bid) :: rest) =
  DFunDef pub (synthBinderName i) ps (shown body) loc bid :: rest
bindExample _ _ ds = ds

-- The `$` puts it out of every module's reach, as for desugar's generated
-- binders.
export
synthBinderName : Int -> String
synthBinderName i = "$dt$" ++ intToString i

-- [text] with [binder], the name a runner gave an example's binding, written as
-- the reader knows it.  A diagnostic names the binding it is in, and the reader
-- wrote none.  An example of several lines has a second binding, for its value
-- (`synthSrcNamed`).
export
exampleNamed : String -> String -> String
exampleNamed binder text =
  replaceAll
    "`\{binder}`"
    "this example"
    (replaceAll "`\{valueBinder binder}`" "this example" text)

-- The binding of the value of an example of several lines whose binding is
-- [binder].
export
valueBinder : String -> String
valueBinder binder = binder ++ "v"

-- The lines of the source an example's input is on, from its first.
export
exampleLines : Example -> List Int
exampleLines ex =
  let first = exampleLine ex
  [first..=first + listLen (splitNl (exampleInput ex)) - 1]

-- An example with a message in [lineErrors] for one of its lines fails with the
-- first instead of running: its binding is dropped from the decls every
-- engine elaborates, and it is reported from its synth result.  An example
-- that already failed to parse keeps its parse error.
export
withLineErrors : OrdMap String ->
  List Example ->
  List (Result String (List Decl)) ->
  List (Result String (List Decl))
withLineErrors _ [] _ = []
withLineErrors _ _ [] = []
withLineErrors lineErrors (ex :: rest) (sr :: srRest) =
  let here = match sr
    Ok _ =>
      let messageAt line = omLookup (intToString line) lineErrors
      match findMap messageAt (exampleLines ex)
        Some msg => Err msg
        None => sr
    Err _ => sr
  here :: withLineErrors lineErrors rest srRest

-- The decls to resolve and elaborate: every example that parsed, concatenated
-- in order.  A failed example contributes NO decl (and so no binding) — its
-- outcome is reported straight from `synthResults` in the per-example result
-- builder, without ever reaching `lookupBinding`.
--
-- Each example brings the alias imports it is written with, and the module binds
-- each of them once: an import costs resolve and the typechecker its module's
-- whole surface.
export
buildSynthDecls : List (Result String (List Decl)) -> List Decl
buildSynthDecls synthResults =
  let (imports, bindings) =
    partition (d => isSome (importedAs d)) (concatOkDecls synthResults)
  uniqueBy (a b => importedAs a == importedAs b) imports ++ bindings

-- The module an alias import names, and the alias.
importedAs : Decl -> Option (List String, String)
importedAs (DUse _ (UseAlias path alias) _) = Some (path, alias)
importedAs _ = None

concatOkDecls : List (Result String (List Decl)) -> List Decl
concatOkDecls [] = []
concatOkDecls ((Ok ds) :: rest) = ds ++ concatOkDecls rest
concatOkDecls ((Err _) :: rest) = concatOkDecls rest

-- ── Compare rendered results against expected ────────────────────────────────
-- Stage 1 (make `medaka test` run natively): this seam must not take the raw
-- interpreter env (Result String (List (String, Value e))) — a shape only the
-- tree-walking evaluator can produce. It is raised one level: an execution
-- engine's whole obligation is now "one rendered actual per example, or one
-- whole-file error" — renderedResult is either a single whole-program error
-- (Err msg, e.g. a multi-module load failure) applying to every example, or
-- (Ok) one Result String String per example, positionally aligned with
-- `examples`: Ok (the debug-rendered actual) or Err (that example's own
-- run/lookup failure, e.g. "could not evaluate: <expr>"). A native engine
-- implements this contract directly; the interpreter's child (test_worker.mdk)
-- judges one example at a time (`judgeExample`) from `renderOneExample`.

export
buildDetailsFrom : Result ExResult (List (Result String String)) ->
  DoctestBatch ->
  RunResult
buildDetailsFrom renderedResult batch =
  let DoctestBatch { examples, bindings } = batch
  runResultOf (detailsGoFrom renderedResult bindings examples)

-- The result of a run whose examples came to [details].
export
runResultOf : List (Example, ExResult) -> RunResult
runResultOf details =
  let passed = countResult isPass details
  let failed = countResult isFail details
  let errors = countResult isErrored details
  RunResult (listLen details) passed failed errors details

detailsGoFrom : Result ExResult (List (Result String String)) ->
  List (Result String (List Decl)) ->
  List Example ->
  List (Example, ExResult)
-- Whole-file error: every example has that result, unless its own
-- synth failed (a parse error, or a name error `withLineErrors` folded in): that
-- failure is reported at its own location, never as the whole-file failure.
detailsGoFrom (Err whole) synthResults examples =
  zipWith (ex sr => (ex, oneResultErr whole sr)) examples synthResults
detailsGoFrom (Ok rendered) synthResults examples =
  detailsGoOk rendered synthResults examples

oneResultErr : ExResult -> Result String (List Decl) -> ExResult
oneResultErr _ (Err synthMsg) = Errored synthMsg
oneResultErr whole (Ok _) = whole

-- Successful run: one rendered Result per example, positionally aligned (a
-- per-example synth failure still wins — it never reaches the rendered
-- result, so it can't be conflated with "ran but produced no/bad output").
detailsGoOk : List (Result String String) ->
  List (Result String (List Decl)) ->
  List Example ->
  List (Example, ExResult)
detailsGoOk (r :: rRest) (sr :: srRest) (ex :: rest) =
  (ex, judgeExample r sr ex) :: detailsGoOk rRest srRest rest
detailsGoOk _ _ [] = []
detailsGoOk [] _ (_ :: _) = []
detailsGoOk _ [] (_ :: _) = []

-- The verdict on one example, from what an engine rendered: a synth
-- failure is the verdict whatever the engine says.
export
judgeExample : Result String String ->
  Result String (List Decl) ->
  Example ->
  ExResult
judgeExample _ (Err synthMsg) _ex = Errored synthMsg
judgeExample (Err msg) (Ok _) _ex = erroredOr msg
judgeExample (Ok actual) (Ok _) ex = compareValue ex actual

-- The result that [msg] tells of: that the thing it is about did not run, when
-- the message opens with the words a `test` says so with, else an error.
erroredOr : String -> ExResult
erroredOr msg = match stripPrefix unrunLead msg
  Some why => Unrun why
  None => Errored msg

-- What a message opens with when what it is about did not run.
unrunLead : String
unrunLead = "not run: "

-- The message of a result that is no verdict, as `--json` carries it: one that did
-- not run opens with `not run: `.  Empty for a verdict.
export
noVerdictText : ExResult -> String
noVerdictText (Errored msg) = msg
noVerdictText (Unbuilt why) = unrunLead ++ why
noVerdictText (Unrun why) = unrunLead ++ why
noVerdictText _ = ""

-- [result], read as not run when it is a failure whose message says so: a test
-- that cannot run where it is fails with `not run: ` and the reason.
export
unrunWhenSaid : ExResult -> ExResult
unrunWhenSaid (result@(Fail msg _ _)) = match stripPrefix unrunLead msg
  Some why => Unrun why
  None => result
unrunWhenSaid result = result

-- The doctest arm has no message of its own: the two operands ARE the
-- report, so `Fail`'s message slot stays empty here and the `test` arm
-- (`tools/test_runner.mdk`) is the one that fills it.
compareValue : Example -> String -> ExResult
compareValue ex actual = match exampleExpected ex
  None => Pass "" actual
  Some exp => if actual == exp then Pass exp actual else Fail "" exp actual

-- The `--json` fields for one result, keyed by outcome.  BOTH `medaka test
-- --json` (tools/test_json.mdk) and `medaka mcp`'s medaka_test render an
-- `ExResult` through this one function, so the two envelopes cannot drift.
-- Both outcomes carry the rendered operands, so a passing example reports the
-- value it produced and a smoke example (no expected line) reports an empty
-- `expected`.  A `Fail` message — which only the `test` arm sets — rides under
-- the same `detail` key an `Errored` uses.
export
exResultJsonFields : ExResult -> List (String, Json)
exResultJsonFields (Pass expected actual) = [
  ("status", JString "pass"),
  ("expected", JString expected),
  ("actual", JString actual),
]
exResultJsonFields (Fail msg expected actual) =
  let detail = if msg == "" then [] else [("detail", JString msg)]
  [
      ("status", JString "fail"),
      ("expected", JString expected),
      ("actual", JString actual),
    ]
    ++ detail
exResultJsonFields result =
  [("status", JString "error"), ("detail", JString (noVerdictText result))]

isPass : ExResult -> Bool
isPass (Pass _ _) = True
isPass _ = False

isFail : ExResult -> Bool
isFail (Fail _ _ _) = True
isFail _ = False

-- An example that did not run is counted with the errors, so that no count of
-- failures leaves it out (`runUnrun` tells how many they are).
isErrored : ExResult -> Bool
isErrored (Errored _) = True
isErrored result = didNotRun result

export
didNotRun : ExResult -> Bool
didNotRun (Unbuilt _) = True
didNotRun (Unrun _) = True
didNotRun _ = False

countResult : (ExResult -> Bool) -> List (Example, ExResult) -> Int
countResult p details = count ((_, r) => p r) details

export
hasUseDecls : List Decl -> Bool
hasUseDecls decls = any isUse decls

-- Desugar's `import core as $core` binds the prelude every program already
-- has, so it brings no module graph; only an import the source wrote does.
isUse : Decl -> Bool
isUse (DUse _ (UseAlias _ alias) _) = alias /= preludeAlias
isUse (DUse _ _ _) = True
isUse _ = False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "zipWith" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "commentLine" false) (mem "commentText" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "UsePath" true) (mem "preludeAlias" false) (mem "preludeQualified" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarStamped" false) (mem "moduleAliases" false) (mem "qualifyAliasRefsWith" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "qualifierAliases" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "reverseL" false) (mem "joinNl" false) (mem "startsWith" false) (mem "splitNl" false) (mem "isEmptyL" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false))))
(DUse false (UseGroup ("json") ((mem "Json" true))))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "compileOrPanic" false) (mem "isMatch" false) (mem "find" false))))
(DUse false (UseGroup ("int") ((mem "toStringRadix" false))))
(DUse false (UseGroup ("char") ((mem "isAlphaAscii" false) (mem "isSpace" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "padLeft" false) (mem "repeat" false) (mem "replaceAll" false) (mem "stripPrefix" false) (mem "toUpper" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("list") ((mem "dropWhileEnd" false) (mem "partition" false) (mem "takeWhile" false) (mem "uniqueBy" false))))
(DData Public "Example" () ((variant "Example" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Int")))) ())
(DTypeSig true "exampleInput" (TyFun (TyCon "Example") (TyCon "String")))
(DFunDef false "exampleInput" ((PCon "Example" (PVar "i") PWild PWild)) (EVar "i"))
(DTypeSig true "exampleExpected" (TyFun (TyCon "Example") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "exampleExpected" ((PCon "Example" PWild (PVar "e") PWild)) (EVar "e"))
(DTypeSig true "exampleLine" (TyFun (TyCon "Example") (TyCon "Int")))
(DFunDef false "exampleLine" ((PCon "Example" PWild PWild (PVar "l"))) (EVar "l"))
(DTypeSig true "exampleLabel" (TyFun (TyCon "Example") (TyCon "String")))
(DFunDef false "exampleLabel" ((PVar "ex")) (EMatch (EApp (EVar "splitNl") (EApp (EVar "exampleInput") (EVar "ex"))) (arm (PCons (PVar "first") (PCons PWild PWild)) () (EBinOp "++" (EVar "first") (ELit (LString " ...")))) (arm PWild () (EApp (EVar "exampleInput") (EVar "ex")))))
(DTypeSig false "severalLines" (TyFun (TyCon "Example") (TyCon "Bool")))
(DFunDef false "severalLines" ((PVar "ex")) (EBinOp ">" (EApp (EVar "listLen") (EApp (EVar "splitNl") (EApp (EVar "exampleInput") (EVar "ex")))) (ELit (LInt 1))))
(DData Public "ExResult" () ((variant "Pass" (ConPos (TyCon "String") (TyCon "String"))) (variant "Fail" (ConPos (TyCon "String") (TyCon "String") (TyCon "String"))) (variant "Errored" (ConPos (TyCon "String"))) (variant "Unbuilt" (ConPos (TyCon "String"))) (variant "Unrun" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "ExResult")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Pass" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Pass" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "Fail" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "Fail" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "Errored" (PVar "$der$a0")) (PCon "Errored" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Unbuilt" (PVar "$der$a0")) (PCon "Unbuilt" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Unrun" (PVar "$der$a0")) (PCon "Unrun" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ExResult")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Pass" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Pass ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "Fail" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Fail ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "Errored" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Errored ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Unbuilt" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Unbuilt ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Unrun" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Unrun ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "TestRow" () ((variant "TestRow" (ConNamed (field "name" (TyCon "String")) (field "line" (TyCon "Int")) (field "result" (TyCon "ExResult"))))) ())
(DTypeSig true "withPrinted" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ExResult") (TyCon "ExResult")))))
(DFunDef false "withPrinted" (PWild PWild (PCon "Pass" (PVar "expected") (PVar "actual"))) (EApp (EApp (EVar "Pass") (EVar "expected")) (EVar "actual")))
(DFunDef false "withPrinted" ((PVar "out") (PVar "err") (PCon "Fail" (PVar "msg") (PVar "expected") (PVar "actual"))) (EApp (EApp (EApp (EVar "Fail") (EApp (EApp (EApp (EVar "printedUnder") (EVar "msg")) (EVar "out")) (EVar "err"))) (EVar "expected")) (EVar "actual")))
(DFunDef false "withPrinted" ((PVar "out") (PVar "err") (PCon "Errored" (PVar "msg"))) (EApp (EVar "Errored") (EApp (EApp (EApp (EVar "printedUnder") (EVar "msg")) (EVar "out")) (EVar "err"))))
(DFunDef false "withPrinted" ((PVar "out") (PVar "err") (PCon "Unrun" (PVar "why"))) (EApp (EVar "Unrun") (EApp (EApp (EApp (EVar "printedUnder") (EVar "why")) (EVar "out")) (EVar "err"))))
(DFunDef false "withPrinted" (PWild PWild (PCon "Unbuilt" (PVar "why"))) (EApp (EVar "Unbuilt") (EVar "why")))
(DTypeSig true "printedUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "printedUnder" ((PVar "msg") (PVar "out") (PVar "err")) (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (EVar "msg")) (EApp (EApp (EVar "printedBlock") (ELit (LString "standard output"))) (EVar "out"))) (EApp (EApp (EVar "printedBlock") (ELit (LString "standard error"))) (EVar "err")))))
(DTypeSig false "printedBlock" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "printedBlock" ((PVar "stream") (PVar "text")) (EMatch (EApp (EApp (EVar "dropWhileEnd") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "splitNl") (EVar "text"))) (arm (PList) () (EListLit)) (arm (PVar "lines") () (EBinOp "::" (EApp (EVar "printedHeading") (EVar "stream")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EVar "lines"))))))
(DTypeSig false "printedHeading" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "printedHeading" ((PVar "stream")) (EBinOp "++" (EBinOp "++" (ELit (LString "printed on ")) (EApp (EVar "$core.display") (EVar "stream"))) (ELit (LString ":"))))
(DTypeSig true "withoutPrinted" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "withoutPrinted" ((PVar "msg")) (EApp (EVar "joinNl") (EApp (EApp (EVar "takeWhile") (EBinOp "<<" (EVar "not") (EVar "isPrintedHeading"))) (EApp (EVar "splitNl") (EVar "msg")))))
(DTypeSig false "isPrintedHeading" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isPrintedHeading" ((PVar "line")) (EBinOp "||" (EBinOp "==" (EVar "line") (EApp (EVar "printedHeading") (ELit (LString "standard output")))) (EBinOp "==" (EVar "line") (EApp (EVar "printedHeading") (ELit (LString "standard error"))))))
(DData Public "RunResult" () ((variant "RunResult" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult")))))) ())
(DTypeSig true "runPassed" (TyFun (TyCon "RunResult") (TyCon "Int")))
(DFunDef false "runPassed" ((PCon "RunResult" PWild (PVar "p") PWild PWild PWild)) (EVar "p"))
(DTypeSig true "runFailed" (TyFun (TyCon "RunResult") (TyCon "Int")))
(DFunDef false "runFailed" ((PCon "RunResult" PWild PWild (PVar "f") PWild PWild)) (EVar "f"))
(DTypeSig true "runErrors" (TyFun (TyCon "RunResult") (TyCon "Int")))
(DFunDef false "runErrors" ((PCon "RunResult" PWild PWild PWild (PVar "e") PWild)) (EVar "e"))
(DTypeSig true "runUnrun" (TyFun (TyCon "RunResult") (TyCon "Int")))
(DFunDef false "runUnrun" ((PCon "RunResult" PWild PWild PWild PWild (PVar "d"))) (EApp (EApp (EVar "countResult") (EVar "didNotRun")) (EVar "d")))
(DTypeSig true "runDetails" (TyFun (TyCon "RunResult") (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult")))))
(DFunDef false "runDetails" ((PCon "RunResult" PWild PWild PWild PWild (PVar "d"))) (EVar "d"))
(DData Public "Engine" () ((variant "EngInterp" (ConPos)) (variant "EngNative" (ConPos)) (variant "EngWasm" (ConPos)) (variant "EngVm" (ConPos))) ())
(DTypeSig true "engineName" (TyFun (TyCon "Engine") (TyCon "String")))
(DFunDef false "engineName" ((PCon "EngInterp")) (ELit (LString "eval")))
(DFunDef false "engineName" ((PCon "EngNative")) (ELit (LString "native")))
(DFunDef false "engineName" ((PCon "EngWasm")) (ELit (LString "wasm")))
(DFunDef false "engineName" ((PCon "EngVm")) (ELit (LString "vm")))
(DTypeSig true "doctestFailSuffix" (TyFun (TyCon "RunResult") (TyCon "String")))
(DFunDef false "doctestFailSuffix" ((PVar "result")) (EIf (EBinOp "||" (EBinOp ">" (EApp (EVar "runFailed") (EVar "result")) (ELit (LInt 0))) (EBinOp ">" (EApp (EVar "runErrors") (EVar "result")) (ELit (LInt 0)))) (EBlock (DoLet false false (PVar "unrun") (EApp (EVar "runUnrun") (EVar "result"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "runFailed") (EVar "result"))))) (ELit (LString " failed, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EVar "runErrors") (EVar "result")) (EVar "unrun"))))) (ELit (LString " errors"))) (EApp (EVar "$core.display") (EApp (EVar "notRunPart") (EVar "unrun")))) (ELit (LString ")"))))) (EIf (EVar "otherwise") (ELit (LString "")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "notRunPart" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "notRunPart" ((PLit (LInt 0))) (ELit (LString "")))
(DFunDef false "notRunPart" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " not run"))))
(DTypeSig true "printDoctestDetails" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult"))) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printDoctestDetails" ((PVar "target") (PVar "details")) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "ex") (PVar "res"))) (EApp (EApp (EApp (EVar "printDoctestOne") (EVar "target")) (EVar "ex")) (EVar "res")))) (EVar "details")))
(DTypeSig false "printDoctestOne" (TyFun (TyCon "String") (TyFun (TyCon "Example") (TyFun (TyCon "ExResult") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "printDoctestOne" ((PVar "target") (PVar "ex") (PVar "res")) (EBlock (DoLet false false (PVar "loc") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "exampleLine") (EVar "ex"))))) (ELit (LString "")))) (DoExpr (EMatch (EVar "res") (arm (PCon "Pass" PWild PWild) () (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ok   ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "exampleLabel") (EVar "ex")))) (ELit (LString ""))))) (arm (PCon "Fail" PWild (PVar "expected") (PVar "actual")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  FAIL ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "exampleLabel") (EVar "ex")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "       expected: ")) (EVar "expected")))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "         actual: ")) (EVar "actual")))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "     differs at: ")) (EApp (EApp (EVar "firstDifference") (EVar "expected")) (EVar "actual"))))))) (arm (PCon "Errored" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ERROR ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "exampleLabel") (EVar "ex")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "        ")) (EVar "msg")))))) (arm (PCon "Unbuilt" (PVar "why")) () (EApp (EApp (EApp (EVar "printExampleNotRun") (EVar "loc")) (EVar "ex")) (EVar "why"))) (arm (PCon "Unrun" (PVar "why")) () (EApp (EApp (EApp (EVar "printExampleNotRun") (EVar "loc")) (EVar "ex")) (EVar "why")))))))
(DTypeSig false "printExampleNotRun" (TyFun (TyCon "String") (TyFun (TyCon "Example") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "printExampleNotRun" ((PVar "loc") (PVar "ex") (PVar "why")) (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  NOT RUN ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "exampleLabel") (EVar "ex")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "        ")) (EVar "why"))))))
(DTypeSig true "printNotRun" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "NotRun")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printNotRun" (PWild (PList)) (ELit LUnit))
(DFunDef false "printNotRun" ((PVar "target") (PVar "lines")) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PCon "NotRun" (PVar "line") (PVar "text"))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  NOT RUN ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))))) (EVar "lines"))) (DoExpr (EApp (EVar "putStrLn") (ELit (LString "        an example's line is `-- > expr`, or `> expr` on a line of its own in a block comment; where the line is prose, an empty comment line under it says so"))))))
(DTypeSig false "firstDifference" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "firstDifference" ((PVar "expected") (PVar "actual")) (EBlock (DoLet false false (PVar "e") (EApp (EVar "stringToChars") (EVar "expected"))) (DoLet false false (PVar "a") (EApp (EVar "stringToChars") (EVar "actual"))) (DoLet false false (PVar "k") (EApp (EApp (EVar "commonPrefix") (EVar "e")) (EVar "a"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "character ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "codePointAt") (EVar "e")) (EVar "k")))) (ELit (LString " expected and "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "codePointAt") (EVar "a")) (EVar "k")))) (ELit (LString " actual"))))))
(DTypeSig false "commonPrefix" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Int"))))
(DFunDef false "commonPrefix" ((PVar "e") (PVar "a")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "e"))) (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "a")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "e")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "codePointAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "codePointAt" ((PVar "cs") (PVar "k")) (EIf (EBinOp ">=" (EVar "k") (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LString "the end")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "digits") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "toStringRadix") (ELit (LInt 16))) (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "cs")))))) (DoExpr (EBinOp "++" (ELit (LString "U+")) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 4))) (ELit (LChar "0"))) (EApp (EVar "toUpper") (EVar "digits")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "slen" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "slen" ((PVar "s")) (EApp (EVar "stringLength") (EVar "s")))
(DTypeSig false "clText" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "String")))
(DFunDef false "clText" ((PTuple PWild (PVar "t"))) (EVar "t"))
(DTypeSig false "clLine" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Int")))
(DFunDef false "clLine" ((PTuple (PVar "l") PWild)) (EVar "l"))
(DTypeSig false "inputLineRe" (TyCon "Regex"))
(DFunDef false "inputLineRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^-- > "))))
(DTypeSig false "expectedLineRe" (TyCon "Regex"))
(DFunDef false "expectedLineRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^-- "))))
(DTypeSig false "isInputLine" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isInputLine" ((PVar "c")) (EApp (EApp (EVar "isMatch") (EVar "inputLineRe")) (EApp (EVar "clText") (EVar "c"))))
(DTypeSig false "inputBody" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "String")))
(DFunDef false "inputBody" ((PVar "c")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "clText") (EVar "c"))) (DoExpr (EMatch (EApp (EApp (EVar "find") (EVar "inputLineRe")) (EVar "t")) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EApp (EVar "stringSlice") (EFieldAccess (EVar "m") "end")) (EApp (EVar "slen") (EVar "t"))) (EVar "t"))) (arm (PCon "None") () (ELit (LString "")))))))
(DTypeSig false "isExpectedLine" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isExpectedLine" ((PVar "c")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "clText") (EVar "c"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "isMatch") (EVar "expectedLineRe")) (EVar "t")) (EApp (EVar "not") (EApp (EVar "isInputLine") (EVar "c")))))))
(DTypeSig false "expectedBody" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "String")))
(DFunDef false "expectedBody" ((PVar "c")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "clText") (EVar "c"))) (DoExpr (EMatch (EApp (EApp (EVar "find") (EVar "expectedLineRe")) (EVar "t")) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EApp (EVar "stringSlice") (EFieldAccess (EVar "m") "end")) (EApp (EVar "slen") (EVar "t"))) (EVar "t"))) (arm (PCon "None") () (ELit (LString "")))))))
(DTypeSig false "isBlankComment" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isBlankComment" ((PVar "c")) (EBinOp "==" (EApp (EVar "clText") (EVar "c")) (ELit (LString "--"))))
(DTypeSig false "isBlockComment" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isBlockComment" ((PVar "c")) (EApp (EApp (EVar "startsWith") (ELit (LString "{-"))) (EApp (EVar "clText") (EVar "c"))))
(DTypeSig false "isLintDirective" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isLintDirective" ((PVar "c")) (EApp (EApp (EVar "startsWith") (ELit (LString "-- lint-disable-"))) (EApp (EVar "clText") (EVar "c"))))
(DTypeSig false "expandBlock" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "expandBlock" ((PVar "c")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "clText") (EVar "c"))) (DoLet false false (PVar "n") (EApp (EVar "slen") (EVar "t"))) (DoLet false false (PVar "inner") (EIf (EBinOp ">=" (EVar "n") (ELit (LInt 4))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EBinOp "-" (EVar "n") (ELit (LInt 2)))) (EVar "t")) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EVar "expandLines") (EApp (EVar "clLine") (EVar "c"))) (ELit (LInt 0))) (EApp (EVar "splitNl") (EVar "inner"))))))
(DTypeSig false "expandLines" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))))
(DFunDef false "expandLines" (PWild PWild (PList)) (EListLit))
(DFunDef false "expandLines" ((PVar "baseLine") (PVar "i") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "trimmed") (EApp (EVar "trimAscii") (EVar "line"))) (DoLet false false (PVar "text") (EIf (EBinOp "==" (EVar "trimmed") (ELit (LString ""))) (ELit (LString "--")) (EBinOp "++" (ELit (LString "-- ")) (EVar "trimmed")))) (DoExpr (EBinOp "::" (ETuple (EBinOp "+" (EVar "baseLine") (EVar "i")) (EVar "text")) (EApp (EApp (EApp (EVar "expandLines") (EVar "baseLine")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))))
(DTypeSig false "splitIntoBlocks" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))))))
(DFunDef false "splitIntoBlocks" ((PVar "comments")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EVar "blocksGo") (EListLit)) (EListLit)) (ELit (LInt 0))) (EVar "comments"))))
(DTypeSig false "blocksGo" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))))))
(DFunDef false "blocksGo" ((PVar "acc") (PVar "current") PWild (PList)) (EIf (EApp (EVar "isEmptyL") (EVar "current")) (EVar "acc") (EBinOp "::" (EApp (EVar "reverseL") (EVar "current")) (EVar "acc"))))
(DFunDef false "blocksGo" ((PVar "acc") (PVar "current") (PVar "lastLine") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "||" (EApp (EVar "isBlankComment") (EVar "c")) (EApp (EVar "isLintDirective") (EVar "c"))) (EBlock (DoLet false false (PVar "acc2") (EIf (EApp (EVar "isEmptyL") (EVar "current")) (EVar "acc") (EBinOp "::" (EApp (EVar "reverseL") (EVar "current")) (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "blocksGo") (EVar "acc2")) (EListLit)) (EApp (EVar "clLine") (EVar "c"))) (EVar "rest")))) (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "current")) (EBinOp "==" (EApp (EVar "clLine") (EVar "c")) (EBinOp "+" (EVar "lastLine") (ELit (LInt 1))))) (EApp (EApp (EApp (EApp (EVar "blocksGo") (EVar "acc")) (EBinOp "::" (EVar "c") (EVar "current"))) (EApp (EVar "clLine") (EVar "c"))) (EVar "rest")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "blocksGo") (EBinOp "::" (EApp (EVar "reverseL") (EVar "current")) (EVar "acc"))) (EListLit (EVar "c"))) (EApp (EVar "clLine") (EVar "c"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "sealExample" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Example")))))
(DFunDef false "sealExample" ((PCon "None") PWild) (EVar "None"))
(DFunDef false "sealExample" ((PCon "Some" (PTuple (PVar "inp") (PVar "ln"))) (PVar "expectedRev")) (EBlock (DoLet false false (PVar "exp") (EMatch (EApp (EVar "reverseL") (EVar "expectedRev")) (arm (PList) () (EVar "None")) (arm (PVar "lines") () (EApp (EVar "Some") (EApp (EVar "joinNl") (EVar "lines")))))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Example") (EVar "inp")) (EVar "exp")) (EVar "ln"))))))
(DTypeSig false "continued" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "continued" ((PCon "Some" (PTuple (PVar "inp") (PVar "ln"))) (PList) (PVar "body")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString " "))) (EVar "body")) (EApp (EApp (EVar "startsWith") (ELit (LString "\t"))) (EVar "body"))) (EApp (EVar "Some") (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "inp"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString ""))) (EVar "ln"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "continued" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "extractFromBlock" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "Example"))))
(DFunDef false "extractFromBlock" ((PVar "block")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EVar "extractGo") (EListLit)) (EVar "None")) (EListLit)) (EVar "block"))))
(DTypeSig false "extractGo" (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "Example")))))))
(DFunDef false "extractGo" ((PVar "examples") (PVar "curInput") (PVar "expectedRev") (PList)) (EMatch (EApp (EApp (EVar "sealExample") (EVar "curInput")) (EVar "expectedRev")) (arm (PCon "None") () (EVar "examples")) (arm (PCon "Some" (PVar "ex")) () (EBinOp "::" (EVar "ex") (EVar "examples")))))
(DFunDef false "extractGo" ((PVar "examples") (PVar "curInput") (PVar "expectedRev") (PCons (PVar "c") (PVar "rest"))) (EIf (EApp (EVar "isInputLine") (EVar "c")) (EMatch (EApp (EApp (EApp (EVar "continued") (EVar "curInput")) (EVar "expectedRev")) (EApp (EVar "inputBody") (EVar "c"))) (arm (PCon "Some" (PVar "longer")) () (EApp (EApp (EApp (EApp (EVar "extractGo") (EVar "examples")) (EApp (EVar "Some") (EVar "longer"))) (EListLit)) (EVar "rest"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "examples2") (EMatch (EApp (EApp (EVar "sealExample") (EVar "curInput")) (EVar "expectedRev")) (arm (PCon "None") () (EVar "examples")) (arm (PCon "Some" (PVar "ex")) () (EBinOp "::" (EVar "ex") (EVar "examples"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "extractGo") (EVar "examples2")) (EApp (EVar "Some") (ETuple (EApp (EVar "inputBody") (EVar "c")) (EApp (EVar "clLine") (EVar "c"))))) (EListLit)) (EVar "rest")))))) (EIf (EApp (EVar "isExpectedLine") (EVar "c")) (EMatch (EVar "curInput") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "extractGo") (EVar "examples")) (EVar "None")) (EListLit)) (EVar "rest"))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "extractGo") (EVar "examples")) (EVar "curInput")) (EBinOp "::" (EApp (EVar "expectedBody") (EVar "c")) (EVar "expectedRev"))) (EVar "rest")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "examples2") (EMatch (EApp (EApp (EVar "sealExample") (EVar "curInput")) (EVar "expectedRev")) (arm (PCon "None") () (EVar "examples")) (arm (PCon "Some" (PVar "ex")) () (EBinOp "::" (EVar "ex") (EVar "examples"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "extractGo") (EVar "examples2")) (EVar "None")) (EListLit)) (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "extractExamples" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "Example"))))
(DFunDef false "extractExamples" ((PVar "comments")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EVar "map") (EVar "commentToPair")) (EVar "comments"))) (DoLet false false (PVar "expanded") (EApp (EVar "expandBlockComments") (EVar "pairs"))) (DoExpr (EApp (EApp (EVar "flatMap") (EVar "extractFromBlock")) (EApp (EVar "splitIntoBlocks") (EVar "expanded"))))))
(DData Public "NotRun" () ((variant "NotRun" (ConPos (TyCon "Int") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "NotRun")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NotRun" (PVar "$der$a0") (PVar "$der$a1")) (PCon "NotRun" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "NotRun")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NotRun" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NotRun ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DTypeSig true "notRunExamples" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "NotRun"))))
(DFunDef false "notRunExamples" ((PVar "comments")) (EApp (EApp (EVar "flatMap") (EApp (EVar "notRunIn") (EVar "False"))) (EApp (EVar "splitIntoBlocks") (EApp (EVar "expandBlockComments") (EApp (EApp (EVar "map") (EVar "commentToPair")) (EVar "comments"))))))
(DTypeSig false "notRunIn" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "NotRun")))))
(DFunDef false "notRunIn" ((PVar "inExample0") (PVar "block")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "inExample") (PCons (PVar "c") (PVar "rest"))) (EIf (EApp (EVar "isInputLine") (EVar "c")) (EApp (EApp (EVar "go") (EVar "True")) (EVar "rest")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "inExample")) (EApp (EVar "readsAsInput") (EVar "c"))) (EApp (EVar "resultFollows") (EVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "NotRun") (EApp (EVar "clLine") (EVar "c"))) (EApp (EVar "inputText") (EVar "c"))) (EApp (EApp (EVar "go") (EVar "False")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "&&" (EVar "inExample") (EApp (EVar "isExpectedLine") (EVar "c")))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "inExample0")) (EVar "block"))))
(DTypeSig false "resultFollows" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Bool")))
(DFunDef false "resultFollows" ((PList)) (EVar "False"))
(DFunDef false "resultFollows" ((PCons (PVar "c") PWild)) (EBlock (DoLet false false (PVar "text") (EApp (EVar "commentLineText") (EVar "c"))) (DoExpr (EBinOp "&&" (EBinOp "/=" (EVar "text") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString ">"))) (EVar "text")))))))
(DTypeSig false "commentLineText" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "String")))
(DFunDef false "commentLineText" ((PVar "c")) (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "slen") (EApp (EVar "clText") (EVar "c")))) (EApp (EVar "clText") (EVar "c")))))
(DTypeSig false "inputText" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "String")))
(DFunDef false "inputText" ((PVar "c")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "commentLineText") (EVar "c"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "| "))) (EVar "text")) (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "slen") (EVar "text"))) (EVar "text"))) (EVar "text")))))
(DTypeSig false "readsAsInput" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "readsAsInput" ((PVar "c")) (EMatch (EApp (EVar "stringToChars") (EApp (EVar "inputText") (EVar "c"))) (arm (PVar "cs") ((GBool (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")) (ELit (LChar ">")))))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 1))) (EVar "cs"))) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EVar "isSpace") (EVar "next")) (EApp (EVar "isAlphaAscii") (EVar "next"))) (EApp (EApp (EVar "contains") (EApp (EVar "charToStr") (EVar "next"))) (ELit (LString "_([{\"'"))))))) (arm PWild () (EVar "False"))))
(DTypeSig false "commentToPair" (TyFun (TyCon "Comment") (TyTuple (TyCon "Int") (TyCon "String"))))
(DFunDef false "commentToPair" ((PVar "c")) (ETuple (EApp (EVar "commentLine") (EVar "c")) (EApp (EVar "commentText") (EVar "c"))))
(DTypeSig false "expandBlockComments" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "expandBlockComments" ((PVar "comments")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EIf (EApp (EVar "isBlockComment") (EVar "c")) (EApp (EVar "blockWithFences") (EVar "c")) (EListLit (EVar "c"))))) (EVar "comments")))
(DTypeSig false "blockWithFences" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "blockWithFences" ((PVar "c")) (EBinOp "::" (ETuple (EApp (EVar "clLine") (EVar "c")) (ELit (LString "--"))) (EBinOp "++" (EApp (EVar "expandBlock") (EVar "c")) (EListLit (ETuple (EApp (EVar "clLine") (EVar "c")) (ELit (LString "--")))))))
(DTypeSig true "synthSrcNamed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Example") (TyCon "String")))))
(DFunDef false "synthSrcNamed" ((PVar "shown") (PVar "name") (PVar "ex")) (EMatch (EApp (EVar "exampleExpected") (EVar "ex")) (arm (PCon "Some" PWild) () (EIf (EApp (EVar "severalLines") (EVar "ex")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "rawSynth") (EApp (EVar "valueBinder") (EVar "name"))) (EVar "ex")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " () = "))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "valueBinder") (EVar "name")))) (ELit (LString " ())"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " () = "))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "exampleInput") (EVar "ex")))) (ELit (LString ")"))))) (arm (PCon "None") () (EApp (EApp (EVar "rawSynth") (EVar "name")) (EVar "ex")))))
(DTypeSig false "rawSynth" (TyFun (TyCon "String") (TyFun (TyCon "Example") (TyCon "String"))))
(DFunDef false "rawSynth" ((PVar "name") (PVar "ex")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " () = "))) (EApp (EVar "$core.display") (EApp (EVar "exampleInput") (EVar "ex")))) (ELit (LString ""))))
(DTypeSig false "buildSynthResults" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "buildSynthResults" ((PVar "targetId") (PVar "targetDecls") (PVar "examples")) (ELetGroup ((lgb "aliases" (clause () (EApp (EVar "moduleAliases") (EVar "targetDecls")))) (lgb "rendering" (clause () (EApp (EVar "renderingOf") (EVar "targetId")))) (lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons (PVar "ex") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "synthOne") (EVar "targetId")) (EVar "targetDecls")) (EVar "aliases")) (EVar "rendering")) (EVar "i")) (EVar "ex")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "examples"))))
(DTypeSig false "renderingOf" (TyFun (TyCon "String") (TyCon "Expr")))
(DFunDef false "renderingOf" ((PVar "targetId")) (EIf (EBinOp "==" (EVar "targetId") (EVar "preludeModuleId")) (EApp (EVar "EVar") (ELit (LString "debug"))) (EIf (EVar "otherwise") (EApp (EVar "EVar") (EApp (EVar "preludeQualified") (ELit (LString "debug")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Public "DoctestBatch" () ((variant "DoctestBatch" (ConNamed (field "examples" (TyApp (TyCon "List") (TyCon "Example"))) (field "bindings" (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))))))) ())
(DTypeSig true "doctestBatch" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyCon "DoctestBatch")))))
(DFunDef false "doctestBatch" ((PVar "targetId") (PVar "targetDecls") (PVar "examples")) (ERecordCreate "DoctestBatch" ((fa "examples" (EVar "examples")) (fa "bindings" (EApp (EApp (EApp (EVar "buildSynthResults") (EVar "targetId")) (EVar "targetDecls")) (EVar "examples"))))))
(DTypeSig false "synthOne" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))))))))))
(DFunDef false "synthOne" ((PVar "targetId") (PVar "targetDecls") (PVar "aliases") (PVar "rendering") (PVar "i") (PVar "ex")) (EBlock (DoLet false false (PVar "pad") (EApp (EApp (EVar "repeat") (EBinOp "-" (EApp (EVar "exampleLine") (EVar "ex")) (ELit (LInt 1)))) (ELit (LString "\n")))) (DoLet false false (PVar "judged") (EApp (EVar "isSome") (EApp (EVar "exampleExpected") (EVar "ex")))) (DoLet false false (PVar "src") (EIf (EBinOp "&&" (EVar "judged") (EApp (EVar "not") (EApp (EVar "severalLines") (EVar "ex")))) (EBinOp "++" (EBinOp "++" (ELit (LString "example () = (")) (EApp (EVar "$core.display") (EApp (EVar "exampleInput") (EVar "ex")))) (ELit (LString ")"))) (EApp (EApp (EVar "rawSynth") (ELit (LString "example"))) (EVar "ex")))) (DoExpr (EMatch (EApp (EVar "parseLocatedResult") (EBinOp "++" (EVar "pad") (EVar "src"))) (arm (PCon "Ok" (PVar "ds")) () (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EApp (EVar "bindExample") (EVar "i")) (EIf (EVar "judged") (EApp (EVar "EApp") (EVar "rendering")) (EVar "identity"))) (EVar "ds"))) (DoLet false false (PVar "bound") (EBinOp "++" (EVar "shown") (EApp (EApp (EVar "qualifierAliases") (EVar "shown")) (EVar "targetDecls")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "desugarStamped") (EVar "targetId")) (ELit (LString ""))) (EApp (EApp (EVar "qualifyAliasRefsWith") (EVar "aliases")) (EVar "bound"))))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "parse error: ")) (EApp (EVar "parseErrorMessage") (EVar "e")))))))))
(DTypeSig false "bindExample" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "bindExample" ((PVar "i") (PVar "shown") (PCons (PCon "DFunDef" (PVar "pub") PWild (PVar "ps") (PVar "body") (PVar "loc") (PVar "bid")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EApp (EVar "synthBinderName") (EVar "i"))) (EVar "ps")) (EApp (EVar "shown") (EVar "body"))) (EVar "loc")) (EVar "bid")) (EVar "rest")))
(DFunDef false "bindExample" (PWild PWild (PVar "ds")) (EVar "ds"))
(DTypeSig true "synthBinderName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "synthBinderName" ((PVar "i")) (EBinOp "++" (ELit (LString "$dt$")) (EApp (EVar "intToString") (EVar "i"))))
(DTypeSig true "exampleNamed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "exampleNamed" ((PVar "binder") (PVar "text")) (EApp (EApp (EApp (EVar "replaceAll") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "binder"))) (ELit (LString "`")))) (ELit (LString "this example"))) (EApp (EApp (EApp (EVar "replaceAll") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "valueBinder") (EVar "binder")))) (ELit (LString "`")))) (ELit (LString "this example"))) (EVar "text"))))
(DTypeSig true "valueBinder" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "valueBinder" ((PVar "binder")) (EBinOp "++" (EVar "binder") (ELit (LString "v"))))
(DTypeSig true "exampleLines" (TyFun (TyCon "Example") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "exampleLines" ((PVar "ex")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "exampleLine") (EVar "ex"))) (DoExpr (ERangeList (EVar "first") (EBinOp "-" (EBinOp "+" (EVar "first") (EApp (EVar "listLen") (EApp (EVar "splitNl") (EApp (EVar "exampleInput") (EVar "ex"))))) (ELit (LInt 1))) true))))
(DTypeSig true "withLineErrors" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "withLineErrors" (PWild (PList) PWild) (EListLit))
(DFunDef false "withLineErrors" (PWild PWild (PList)) (EListLit))
(DFunDef false "withLineErrors" ((PVar "lineErrors") (PCons (PVar "ex") (PVar "rest")) (PCons (PVar "sr") (PVar "srRest"))) (EBlock (DoLet false false (PVar "here") (EMatch (EVar "sr") (arm (PCon "Ok" PWild) () (EBlock (DoLet false true (PVar "messageAt") (ELam ((PVar "line")) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "line"))) (EVar "lineErrors")))) (DoExpr (EMatch (EApp (EApp (EVar "findMap") (EVar "messageAt")) (EApp (EVar "exampleLines") (EVar "ex"))) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "None") () (EVar "sr")))))) (arm (PCon "Err" PWild) () (EVar "sr")))) (DoExpr (EBinOp "::" (EVar "here") (EApp (EApp (EApp (EVar "withLineErrors") (EVar "lineErrors")) (EVar "rest")) (EVar "srRest"))))))
(DTypeSig true "buildSynthDecls" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "buildSynthDecls" ((PVar "synthResults")) (EBlock (DoLet false false (PTuple (PVar "imports") (PVar "bindings")) (EApp (EApp (EVar "partition") (ELam ((PVar "d")) (EApp (EVar "isSome") (EApp (EVar "importedAs") (EVar "d"))))) (EApp (EVar "concatOkDecls") (EVar "synthResults")))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "uniqueBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EApp (EVar "importedAs") (EVar "a")) (EApp (EVar "importedAs") (EVar "b"))))) (EVar "imports")) (EVar "bindings")))))
(DTypeSig false "importedAs" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "importedAs" ((PCon "DUse" PWild (PCon "UseAlias" (PVar "path") (PVar "alias")) PWild)) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "alias"))))
(DFunDef false "importedAs" (PWild) (EVar "None"))
(DTypeSig false "concatOkDecls" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "concatOkDecls" ((PList)) (EListLit))
(DFunDef false "concatOkDecls" ((PCons (PCon "Ok" (PVar "ds")) (PVar "rest"))) (EBinOp "++" (EVar "ds") (EApp (EVar "concatOkDecls") (EVar "rest"))))
(DFunDef false "concatOkDecls" ((PCons (PCon "Err" PWild) (PVar "rest"))) (EApp (EVar "concatOkDecls") (EVar "rest")))
(DTypeSig true "buildDetailsFrom" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "ExResult")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))) (TyFun (TyCon "DoctestBatch") (TyCon "RunResult"))))
(DFunDef false "buildDetailsFrom" ((PVar "renderedResult") (PVar "batch")) (EBlock (DoLet false false (PRec "DoctestBatch" ((rf "examples" None) (rf "bindings" None)) false) (EVar "batch")) (DoExpr (EApp (EVar "runResultOf") (EApp (EApp (EApp (EVar "detailsGoFrom") (EVar "renderedResult")) (EVar "bindings")) (EVar "examples"))))))
(DTypeSig true "runResultOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult"))) (TyCon "RunResult")))
(DFunDef false "runResultOf" ((PVar "details")) (EBlock (DoLet false false (PVar "passed") (EApp (EApp (EVar "countResult") (EVar "isPass")) (EVar "details"))) (DoLet false false (PVar "failed") (EApp (EApp (EVar "countResult") (EVar "isFail")) (EVar "details"))) (DoLet false false (PVar "errors") (EApp (EApp (EVar "countResult") (EVar "isErrored")) (EVar "details"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (EApp (EVar "listLen") (EVar "details"))) (EVar "passed")) (EVar "failed")) (EVar "errors")) (EVar "details")))))
(DTypeSig false "detailsGoFrom" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "ExResult")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult")))))))
(DFunDef false "detailsGoFrom" ((PCon "Err" (PVar "whole")) (PVar "synthResults") (PVar "examples")) (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "ex") (PVar "sr")) (ETuple (EVar "ex") (EApp (EApp (EVar "oneResultErr") (EVar "whole")) (EVar "sr"))))) (EVar "examples")) (EVar "synthResults")))
(DFunDef false "detailsGoFrom" ((PCon "Ok" (PVar "rendered")) (PVar "synthResults") (PVar "examples")) (EApp (EApp (EApp (EVar "detailsGoOk") (EVar "rendered")) (EVar "synthResults")) (EVar "examples")))
(DTypeSig false "oneResultErr" (TyFun (TyCon "ExResult") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyCon "ExResult"))))
(DFunDef false "oneResultErr" (PWild (PCon "Err" (PVar "synthMsg"))) (EApp (EVar "Errored") (EVar "synthMsg")))
(DFunDef false "oneResultErr" ((PVar "whole") (PCon "Ok" PWild)) (EVar "whole"))
(DTypeSig false "detailsGoOk" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult")))))))
(DFunDef false "detailsGoOk" ((PCons (PVar "r") (PVar "rRest")) (PCons (PVar "sr") (PVar "srRest")) (PCons (PVar "ex") (PVar "rest"))) (EBinOp "::" (ETuple (EVar "ex") (EApp (EApp (EApp (EVar "judgeExample") (EVar "r")) (EVar "sr")) (EVar "ex"))) (EApp (EApp (EApp (EVar "detailsGoOk") (EVar "rRest")) (EVar "srRest")) (EVar "rest"))))
(DFunDef false "detailsGoOk" (PWild PWild (PList)) (EListLit))
(DFunDef false "detailsGoOk" ((PList) PWild (PCons PWild PWild)) (EListLit))
(DFunDef false "detailsGoOk" (PWild (PList) (PCons PWild PWild)) (EListLit))
(DTypeSig true "judgeExample" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyCon "Example") (TyCon "ExResult")))))
(DFunDef false "judgeExample" (PWild (PCon "Err" (PVar "synthMsg")) (PVar "_ex")) (EApp (EVar "Errored") (EVar "synthMsg")))
(DFunDef false "judgeExample" ((PCon "Err" (PVar "msg")) (PCon "Ok" PWild) (PVar "_ex")) (EApp (EVar "erroredOr") (EVar "msg")))
(DFunDef false "judgeExample" ((PCon "Ok" (PVar "actual")) (PCon "Ok" PWild) (PVar "ex")) (EApp (EApp (EVar "compareValue") (EVar "ex")) (EVar "actual")))
(DTypeSig false "erroredOr" (TyFun (TyCon "String") (TyCon "ExResult")))
(DFunDef false "erroredOr" ((PVar "msg")) (EMatch (EApp (EApp (EVar "stripPrefix") (EVar "unrunLead")) (EVar "msg")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Unrun") (EVar "why"))) (arm (PCon "None") () (EApp (EVar "Errored") (EVar "msg")))))
(DTypeSig false "unrunLead" (TyCon "String"))
(DFunDef false "unrunLead" () (ELit (LString "not run: ")))
(DTypeSig true "noVerdictText" (TyFun (TyCon "ExResult") (TyCon "String")))
(DFunDef false "noVerdictText" ((PCon "Errored" (PVar "msg"))) (EVar "msg"))
(DFunDef false "noVerdictText" ((PCon "Unbuilt" (PVar "why"))) (EBinOp "++" (EVar "unrunLead") (EVar "why")))
(DFunDef false "noVerdictText" ((PCon "Unrun" (PVar "why"))) (EBinOp "++" (EVar "unrunLead") (EVar "why")))
(DFunDef false "noVerdictText" (PWild) (ELit (LString "")))
(DTypeSig true "unrunWhenSaid" (TyFun (TyCon "ExResult") (TyCon "ExResult")))
(DFunDef false "unrunWhenSaid" ((PAs "result" (PCon "Fail" (PVar "msg") PWild PWild))) (EMatch (EApp (EApp (EVar "stripPrefix") (EVar "unrunLead")) (EVar "msg")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Unrun") (EVar "why"))) (arm (PCon "None") () (EVar "result"))))
(DFunDef false "unrunWhenSaid" ((PVar "result")) (EVar "result"))
(DTypeSig false "compareValue" (TyFun (TyCon "Example") (TyFun (TyCon "String") (TyCon "ExResult"))))
(DFunDef false "compareValue" ((PVar "ex") (PVar "actual")) (EMatch (EApp (EVar "exampleExpected") (EVar "ex")) (arm (PCon "None") () (EApp (EApp (EVar "Pass") (ELit (LString ""))) (EVar "actual"))) (arm (PCon "Some" (PVar "exp")) () (EIf (EBinOp "==" (EVar "actual") (EVar "exp")) (EApp (EApp (EVar "Pass") (EVar "exp")) (EVar "actual")) (EApp (EApp (EApp (EVar "Fail") (ELit (LString ""))) (EVar "exp")) (EVar "actual"))))))
(DTypeSig true "exResultJsonFields" (TyFun (TyCon "ExResult") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "exResultJsonFields" ((PCon "Pass" (PVar "expected") (PVar "actual"))) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (ELit (LString "pass")))) (ETuple (ELit (LString "expected")) (EApp (EVar "JString") (EVar "expected"))) (ETuple (ELit (LString "actual")) (EApp (EVar "JString") (EVar "actual")))))
(DFunDef false "exResultJsonFields" ((PCon "Fail" (PVar "msg") (PVar "expected") (PVar "actual"))) (EBlock (DoLet false false (PVar "detail") (EIf (EBinOp "==" (EVar "msg") (ELit (LString ""))) (EListLit) (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "msg")))))) (DoExpr (EBinOp "++" (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (ELit (LString "fail")))) (ETuple (ELit (LString "expected")) (EApp (EVar "JString") (EVar "expected"))) (ETuple (ELit (LString "actual")) (EApp (EVar "JString") (EVar "actual")))) (EVar "detail")))))
(DFunDef false "exResultJsonFields" ((PVar "result")) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (ELit (LString "error")))) (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EApp (EVar "noVerdictText") (EVar "result"))))))
(DTypeSig false "isPass" (TyFun (TyCon "ExResult") (TyCon "Bool")))
(DFunDef false "isPass" ((PCon "Pass" PWild PWild)) (EVar "True"))
(DFunDef false "isPass" (PWild) (EVar "False"))
(DTypeSig false "isFail" (TyFun (TyCon "ExResult") (TyCon "Bool")))
(DFunDef false "isFail" ((PCon "Fail" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isFail" (PWild) (EVar "False"))
(DTypeSig false "isErrored" (TyFun (TyCon "ExResult") (TyCon "Bool")))
(DFunDef false "isErrored" ((PCon "Errored" PWild)) (EVar "True"))
(DFunDef false "isErrored" ((PVar "result")) (EApp (EVar "didNotRun") (EVar "result")))
(DTypeSig true "didNotRun" (TyFun (TyCon "ExResult") (TyCon "Bool")))
(DFunDef false "didNotRun" ((PCon "Unbuilt" PWild)) (EVar "True"))
(DFunDef false "didNotRun" ((PCon "Unrun" PWild)) (EVar "True"))
(DFunDef false "didNotRun" (PWild) (EVar "False"))
(DTypeSig false "countResult" (TyFun (TyFun (TyCon "ExResult") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult"))) (TyCon "Int"))))
(DFunDef false "countResult" ((PVar "p") (PVar "details")) (EApp (EApp (EVar "count") (ELam ((PTuple PWild (PVar "r"))) (EApp (EVar "p") (EVar "r")))) (EVar "details")))
(DTypeSig true "hasUseDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "hasUseDecls" ((PVar "decls")) (EApp (EApp (EVar "any") (EVar "isUse")) (EVar "decls")))
(DTypeSig false "isUse" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isUse" ((PCon "DUse" PWild (PCon "UseAlias" PWild (PVar "alias")) PWild)) (EBinOp "/=" (EVar "alias") (EVar "preludeAlias")))
(DFunDef false "isUse" ((PCon "DUse" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isUse" (PWild) (EVar "False"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "zipWith" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "commentLine" false) (mem "commentText" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "UsePath" true) (mem "preludeAlias" false) (mem "preludeQualified" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarStamped" false) (mem "moduleAliases" false) (mem "qualifyAliasRefsWith" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "qualifierAliases" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "reverseL" false) (mem "joinNl" false) (mem "startsWith" false) (mem "splitNl" false) (mem "isEmptyL" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false))))
(DUse false (UseGroup ("json") ((mem "Json" true))))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "compileOrPanic" false) (mem "isMatch" false) (mem "find" false))))
(DUse false (UseGroup ("int") ((mem "toStringRadix" false))))
(DUse false (UseGroup ("char") ((mem "isAlphaAscii" false) (mem "isSpace" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "padLeft" false) (mem "repeat" false) (mem "replaceAll" false) (mem "stripPrefix" false) (mem "toUpper" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("list") ((mem "dropWhileEnd" false) (mem "partition" false) (mem "takeWhile" false) (mem "uniqueBy" false))))
(DData Public "Example" () ((variant "Example" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Int")))) ())
(DTypeSig true "exampleInput" (TyFun (TyCon "Example") (TyCon "String")))
(DFunDef false "exampleInput" ((PCon "Example" (PVar "i") PWild PWild)) (EVar "i"))
(DTypeSig true "exampleExpected" (TyFun (TyCon "Example") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "exampleExpected" ((PCon "Example" PWild (PVar "e") PWild)) (EVar "e"))
(DTypeSig true "exampleLine" (TyFun (TyCon "Example") (TyCon "Int")))
(DFunDef false "exampleLine" ((PCon "Example" PWild PWild (PVar "l"))) (EVar "l"))
(DTypeSig true "exampleLabel" (TyFun (TyCon "Example") (TyCon "String")))
(DFunDef false "exampleLabel" ((PVar "ex")) (EMatch (EApp (EVar "splitNl") (EApp (EVar "exampleInput") (EVar "ex"))) (arm (PCons (PVar "first") (PCons PWild PWild)) () (EBinOp "++" (EVar "first") (ELit (LString " ...")))) (arm PWild () (EApp (EVar "exampleInput") (EVar "ex")))))
(DTypeSig false "severalLines" (TyFun (TyCon "Example") (TyCon "Bool")))
(DFunDef false "severalLines" ((PVar "ex")) (EBinOp ">" (EApp (EVar "listLen") (EApp (EVar "splitNl") (EApp (EVar "exampleInput") (EVar "ex")))) (ELit (LInt 1))))
(DData Public "ExResult" () ((variant "Pass" (ConPos (TyCon "String") (TyCon "String"))) (variant "Fail" (ConPos (TyCon "String") (TyCon "String") (TyCon "String"))) (variant "Errored" (ConPos (TyCon "String"))) (variant "Unbuilt" (ConPos (TyCon "String"))) (variant "Unrun" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "ExResult")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Pass" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Pass" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "Fail" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "Fail" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "Errored" (PVar "$der$a0")) (PCon "Errored" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Unbuilt" (PVar "$der$a0")) (PCon "Unbuilt" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Unrun" (PVar "$der$a0")) (PCon "Unrun" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ExResult")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Pass" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Pass ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "Fail" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Fail ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "Errored" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Errored ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Unbuilt" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Unbuilt ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Unrun" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Unrun ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "TestRow" () ((variant "TestRow" (ConNamed (field "name" (TyCon "String")) (field "line" (TyCon "Int")) (field "result" (TyCon "ExResult"))))) ())
(DTypeSig true "withPrinted" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ExResult") (TyCon "ExResult")))))
(DFunDef false "withPrinted" (PWild PWild (PCon "Pass" (PVar "expected") (PVar "actual"))) (EApp (EApp (EVar "Pass") (EVar "expected")) (EVar "actual")))
(DFunDef false "withPrinted" ((PVar "out") (PVar "err") (PCon "Fail" (PVar "msg") (PVar "expected") (PVar "actual"))) (EApp (EApp (EApp (EVar "Fail") (EApp (EApp (EApp (EVar "printedUnder") (EVar "msg")) (EVar "out")) (EVar "err"))) (EVar "expected")) (EVar "actual")))
(DFunDef false "withPrinted" ((PVar "out") (PVar "err") (PCon "Errored" (PVar "msg"))) (EApp (EVar "Errored") (EApp (EApp (EApp (EVar "printedUnder") (EVar "msg")) (EVar "out")) (EVar "err"))))
(DFunDef false "withPrinted" ((PVar "out") (PVar "err") (PCon "Unrun" (PVar "why"))) (EApp (EVar "Unrun") (EApp (EApp (EApp (EVar "printedUnder") (EVar "why")) (EVar "out")) (EVar "err"))))
(DFunDef false "withPrinted" (PWild PWild (PCon "Unbuilt" (PVar "why"))) (EApp (EVar "Unbuilt") (EVar "why")))
(DTypeSig true "printedUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "printedUnder" ((PVar "msg") (PVar "out") (PVar "err")) (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (EVar "msg")) (EApp (EApp (EVar "printedBlock") (ELit (LString "standard output"))) (EVar "out"))) (EApp (EApp (EVar "printedBlock") (ELit (LString "standard error"))) (EVar "err")))))
(DTypeSig false "printedBlock" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "printedBlock" ((PVar "stream") (PVar "text")) (EMatch (EApp (EApp (EVar "dropWhileEnd") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "splitNl") (EVar "text"))) (arm (PList) () (EListLit)) (arm (PVar "lines") () (EBinOp "::" (EApp (EVar "printedHeading") (EVar "stream")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EVar "lines"))))))
(DTypeSig false "printedHeading" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "printedHeading" ((PVar "stream")) (EBinOp "++" (EBinOp "++" (ELit (LString "printed on ")) (EApp (EVar "$core.display") (EVar "stream"))) (ELit (LString ":"))))
(DTypeSig true "withoutPrinted" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "withoutPrinted" ((PVar "msg")) (EApp (EVar "joinNl") (EApp (EApp (EVar "takeWhile") (EBinOp "<<" (EVar "not") (EVar "isPrintedHeading"))) (EApp (EVar "splitNl") (EVar "msg")))))
(DTypeSig false "isPrintedHeading" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isPrintedHeading" ((PVar "line")) (EBinOp "||" (EBinOp "==" (EVar "line") (EApp (EVar "printedHeading") (ELit (LString "standard output")))) (EBinOp "==" (EVar "line") (EApp (EVar "printedHeading") (ELit (LString "standard error"))))))
(DData Public "RunResult" () ((variant "RunResult" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult")))))) ())
(DTypeSig true "runPassed" (TyFun (TyCon "RunResult") (TyCon "Int")))
(DFunDef false "runPassed" ((PCon "RunResult" PWild (PVar "p") PWild PWild PWild)) (EVar "p"))
(DTypeSig true "runFailed" (TyFun (TyCon "RunResult") (TyCon "Int")))
(DFunDef false "runFailed" ((PCon "RunResult" PWild PWild (PVar "f") PWild PWild)) (EVar "f"))
(DTypeSig true "runErrors" (TyFun (TyCon "RunResult") (TyCon "Int")))
(DFunDef false "runErrors" ((PCon "RunResult" PWild PWild PWild (PVar "e") PWild)) (EVar "e"))
(DTypeSig true "runUnrun" (TyFun (TyCon "RunResult") (TyCon "Int")))
(DFunDef false "runUnrun" ((PCon "RunResult" PWild PWild PWild PWild (PVar "d"))) (EApp (EApp (EVar "countResult") (EVar "didNotRun")) (EVar "d")))
(DTypeSig true "runDetails" (TyFun (TyCon "RunResult") (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult")))))
(DFunDef false "runDetails" ((PCon "RunResult" PWild PWild PWild PWild (PVar "d"))) (EVar "d"))
(DData Public "Engine" () ((variant "EngInterp" (ConPos)) (variant "EngNative" (ConPos)) (variant "EngWasm" (ConPos)) (variant "EngVm" (ConPos))) ())
(DTypeSig true "engineName" (TyFun (TyCon "Engine") (TyCon "String")))
(DFunDef false "engineName" ((PCon "EngInterp")) (ELit (LString "eval")))
(DFunDef false "engineName" ((PCon "EngNative")) (ELit (LString "native")))
(DFunDef false "engineName" ((PCon "EngWasm")) (ELit (LString "wasm")))
(DFunDef false "engineName" ((PCon "EngVm")) (ELit (LString "vm")))
(DTypeSig true "doctestFailSuffix" (TyFun (TyCon "RunResult") (TyCon "String")))
(DFunDef false "doctestFailSuffix" ((PVar "result")) (EIf (EBinOp "||" (EBinOp ">" (EApp (EVar "runFailed") (EVar "result")) (ELit (LInt 0))) (EBinOp ">" (EApp (EVar "runErrors") (EVar "result")) (ELit (LInt 0)))) (EBlock (DoLet false false (PVar "unrun") (EApp (EVar "runUnrun") (EVar "result"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "runFailed") (EVar "result"))))) (ELit (LString " failed, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EVar "runErrors") (EVar "result")) (EVar "unrun"))))) (ELit (LString " errors"))) (EApp (EVar "$core.display") (EApp (EVar "notRunPart") (EVar "unrun")))) (ELit (LString ")"))))) (EIf (EVar "otherwise") (ELit (LString "")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "notRunPart" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "notRunPart" ((PLit (LInt 0))) (ELit (LString "")))
(DFunDef false "notRunPart" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " not run"))))
(DTypeSig true "printDoctestDetails" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult"))) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printDoctestDetails" ((PVar "target") (PVar "details")) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "ex") (PVar "res"))) (EApp (EApp (EApp (EVar "printDoctestOne") (EVar "target")) (EVar "ex")) (EVar "res")))) (EVar "details")))
(DTypeSig false "printDoctestOne" (TyFun (TyCon "String") (TyFun (TyCon "Example") (TyFun (TyCon "ExResult") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "printDoctestOne" ((PVar "target") (PVar "ex") (PVar "res")) (EBlock (DoLet false false (PVar "loc") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "exampleLine") (EVar "ex"))))) (ELit (LString "")))) (DoExpr (EMatch (EVar "res") (arm (PCon "Pass" PWild PWild) () (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ok   ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "exampleLabel") (EVar "ex")))) (ELit (LString ""))))) (arm (PCon "Fail" PWild (PVar "expected") (PVar "actual")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  FAIL ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "exampleLabel") (EVar "ex")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "       expected: ")) (EVar "expected")))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "         actual: ")) (EVar "actual")))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "     differs at: ")) (EApp (EApp (EVar "firstDifference") (EVar "expected")) (EVar "actual"))))))) (arm (PCon "Errored" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ERROR ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "exampleLabel") (EVar "ex")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "        ")) (EVar "msg")))))) (arm (PCon "Unbuilt" (PVar "why")) () (EApp (EApp (EApp (EVar "printExampleNotRun") (EVar "loc")) (EVar "ex")) (EVar "why"))) (arm (PCon "Unrun" (PVar "why")) () (EApp (EApp (EApp (EVar "printExampleNotRun") (EVar "loc")) (EVar "ex")) (EVar "why")))))))
(DTypeSig false "printExampleNotRun" (TyFun (TyCon "String") (TyFun (TyCon "Example") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "printExampleNotRun" ((PVar "loc") (PVar "ex") (PVar "why")) (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  NOT RUN ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "exampleLabel") (EVar "ex")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "        ")) (EVar "why"))))))
(DTypeSig true "printNotRun" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "NotRun")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printNotRun" (PWild (PList)) (ELit LUnit))
(DFunDef false "printNotRun" ((PVar "target") (PVar "lines")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PCon "NotRun" (PVar "line") (PVar "text"))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  NOT RUN ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))))) (EVar "lines"))) (DoExpr (EApp (EVar "putStrLn") (ELit (LString "        an example's line is `-- > expr`, or `> expr` on a line of its own in a block comment; where the line is prose, an empty comment line under it says so"))))))
(DTypeSig false "firstDifference" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "firstDifference" ((PVar "expected") (PVar "actual")) (EBlock (DoLet false false (PVar "e") (EApp (EVar "stringToChars") (EVar "expected"))) (DoLet false false (PVar "a") (EApp (EVar "stringToChars") (EVar "actual"))) (DoLet false false (PVar "k") (EApp (EApp (EVar "commonPrefix") (EVar "e")) (EVar "a"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "character ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "codePointAt") (EVar "e")) (EVar "k")))) (ELit (LString " expected and "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "codePointAt") (EVar "a")) (EVar "k")))) (ELit (LString " actual"))))))
(DTypeSig false "commonPrefix" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Int"))))
(DFunDef false "commonPrefix" ((PVar "e") (PVar "a")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "e"))) (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "a")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "e")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "codePointAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "codePointAt" ((PVar "cs") (PVar "k")) (EIf (EBinOp ">=" (EVar "k") (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LString "the end")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "digits") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "toStringRadix") (ELit (LInt 16))) (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "cs")))))) (DoExpr (EBinOp "++" (ELit (LString "U+")) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 4))) (ELit (LChar "0"))) (EApp (EVar "toUpper") (EVar "digits")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "slen" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "slen" ((PVar "s")) (EApp (EVar "stringLength") (EVar "s")))
(DTypeSig false "clText" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "String")))
(DFunDef false "clText" ((PTuple PWild (PVar "t"))) (EVar "t"))
(DTypeSig false "clLine" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Int")))
(DFunDef false "clLine" ((PTuple (PVar "l") PWild)) (EVar "l"))
(DTypeSig false "inputLineRe" (TyCon "Regex"))
(DFunDef false "inputLineRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^-- > "))))
(DTypeSig false "expectedLineRe" (TyCon "Regex"))
(DFunDef false "expectedLineRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^-- "))))
(DTypeSig false "isInputLine" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isInputLine" ((PVar "c")) (EApp (EApp (EVar "isMatch") (EVar "inputLineRe")) (EApp (EVar "clText") (EVar "c"))))
(DTypeSig false "inputBody" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "String")))
(DFunDef false "inputBody" ((PVar "c")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "clText") (EVar "c"))) (DoExpr (EMatch (EApp (EApp (EDictApp "find") (EVar "inputLineRe")) (EVar "t")) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EApp (EVar "stringSlice") (EFieldAccess (EVar "m") "end")) (EApp (EVar "slen") (EVar "t"))) (EVar "t"))) (arm (PCon "None") () (ELit (LString "")))))))
(DTypeSig false "isExpectedLine" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isExpectedLine" ((PVar "c")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "clText") (EVar "c"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "isMatch") (EVar "expectedLineRe")) (EVar "t")) (EApp (EVar "not") (EApp (EVar "isInputLine") (EVar "c")))))))
(DTypeSig false "expectedBody" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "String")))
(DFunDef false "expectedBody" ((PVar "c")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "clText") (EVar "c"))) (DoExpr (EMatch (EApp (EApp (EDictApp "find") (EVar "expectedLineRe")) (EVar "t")) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EApp (EVar "stringSlice") (EFieldAccess (EVar "m") "end")) (EApp (EVar "slen") (EVar "t"))) (EVar "t"))) (arm (PCon "None") () (ELit (LString "")))))))
(DTypeSig false "isBlankComment" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isBlankComment" ((PVar "c")) (EBinOp "==" (EApp (EVar "clText") (EVar "c")) (ELit (LString "--"))))
(DTypeSig false "isBlockComment" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isBlockComment" ((PVar "c")) (EApp (EApp (EVar "startsWith") (ELit (LString "{-"))) (EApp (EVar "clText") (EVar "c"))))
(DTypeSig false "isLintDirective" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isLintDirective" ((PVar "c")) (EApp (EApp (EVar "startsWith") (ELit (LString "-- lint-disable-"))) (EApp (EVar "clText") (EVar "c"))))
(DTypeSig false "expandBlock" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "expandBlock" ((PVar "c")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "clText") (EVar "c"))) (DoLet false false (PVar "n") (EApp (EVar "slen") (EVar "t"))) (DoLet false false (PVar "inner") (EIf (EBinOp ">=" (EVar "n") (ELit (LInt 4))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EBinOp "-" (EVar "n") (ELit (LInt 2)))) (EVar "t")) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EVar "expandLines") (EApp (EVar "clLine") (EVar "c"))) (ELit (LInt 0))) (EApp (EVar "splitNl") (EVar "inner"))))))
(DTypeSig false "expandLines" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))))
(DFunDef false "expandLines" (PWild PWild (PList)) (EListLit))
(DFunDef false "expandLines" ((PVar "baseLine") (PVar "i") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "trimmed") (EApp (EVar "trimAscii") (EVar "line"))) (DoLet false false (PVar "text") (EIf (EBinOp "==" (EVar "trimmed") (ELit (LString ""))) (ELit (LString "--")) (EBinOp "++" (ELit (LString "-- ")) (EVar "trimmed")))) (DoExpr (EBinOp "::" (ETuple (EBinOp "+" (EVar "baseLine") (EVar "i")) (EVar "text")) (EApp (EApp (EApp (EVar "expandLines") (EVar "baseLine")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))))
(DTypeSig false "splitIntoBlocks" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))))))
(DFunDef false "splitIntoBlocks" ((PVar "comments")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EVar "blocksGo") (EListLit)) (EListLit)) (ELit (LInt 0))) (EVar "comments"))))
(DTypeSig false "blocksGo" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))))))
(DFunDef false "blocksGo" ((PVar "acc") (PVar "current") PWild (PList)) (EIf (EApp (EVar "isEmptyL") (EVar "current")) (EVar "acc") (EBinOp "::" (EApp (EVar "reverseL") (EVar "current")) (EVar "acc"))))
(DFunDef false "blocksGo" ((PVar "acc") (PVar "current") (PVar "lastLine") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "||" (EApp (EVar "isBlankComment") (EVar "c")) (EApp (EVar "isLintDirective") (EVar "c"))) (EBlock (DoLet false false (PVar "acc2") (EIf (EApp (EVar "isEmptyL") (EVar "current")) (EVar "acc") (EBinOp "::" (EApp (EVar "reverseL") (EVar "current")) (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "blocksGo") (EVar "acc2")) (EListLit)) (EApp (EVar "clLine") (EVar "c"))) (EVar "rest")))) (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "current")) (EBinOp "==" (EApp (EVar "clLine") (EVar "c")) (EBinOp "+" (EVar "lastLine") (ELit (LInt 1))))) (EApp (EApp (EApp (EApp (EVar "blocksGo") (EVar "acc")) (EBinOp "::" (EVar "c") (EVar "current"))) (EApp (EVar "clLine") (EVar "c"))) (EVar "rest")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "blocksGo") (EBinOp "::" (EApp (EVar "reverseL") (EVar "current")) (EVar "acc"))) (EListLit (EVar "c"))) (EApp (EVar "clLine") (EVar "c"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "sealExample" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Example")))))
(DFunDef false "sealExample" ((PCon "None") PWild) (EVar "None"))
(DFunDef false "sealExample" ((PCon "Some" (PTuple (PVar "inp") (PVar "ln"))) (PVar "expectedRev")) (EBlock (DoLet false false (PVar "exp") (EMatch (EApp (EVar "reverseL") (EVar "expectedRev")) (arm (PList) () (EVar "None")) (arm (PVar "lines") () (EApp (EVar "Some") (EApp (EVar "joinNl") (EVar "lines")))))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Example") (EVar "inp")) (EVar "exp")) (EVar "ln"))))))
(DTypeSig false "continued" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "continued" ((PCon "Some" (PTuple (PVar "inp") (PVar "ln"))) (PList) (PVar "body")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString " "))) (EVar "body")) (EApp (EApp (EVar "startsWith") (ELit (LString "\t"))) (EVar "body"))) (EApp (EVar "Some") (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "inp"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString ""))) (EVar "ln"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "continued" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "extractFromBlock" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "Example"))))
(DFunDef false "extractFromBlock" ((PVar "block")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EVar "extractGo") (EListLit)) (EVar "None")) (EListLit)) (EVar "block"))))
(DTypeSig false "extractGo" (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "Example")))))))
(DFunDef false "extractGo" ((PVar "examples") (PVar "curInput") (PVar "expectedRev") (PList)) (EMatch (EApp (EApp (EVar "sealExample") (EVar "curInput")) (EVar "expectedRev")) (arm (PCon "None") () (EVar "examples")) (arm (PCon "Some" (PVar "ex")) () (EBinOp "::" (EVar "ex") (EVar "examples")))))
(DFunDef false "extractGo" ((PVar "examples") (PVar "curInput") (PVar "expectedRev") (PCons (PVar "c") (PVar "rest"))) (EIf (EApp (EVar "isInputLine") (EVar "c")) (EMatch (EApp (EApp (EApp (EVar "continued") (EVar "curInput")) (EVar "expectedRev")) (EApp (EVar "inputBody") (EVar "c"))) (arm (PCon "Some" (PVar "longer")) () (EApp (EApp (EApp (EApp (EVar "extractGo") (EVar "examples")) (EApp (EVar "Some") (EVar "longer"))) (EListLit)) (EVar "rest"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "examples2") (EMatch (EApp (EApp (EVar "sealExample") (EVar "curInput")) (EVar "expectedRev")) (arm (PCon "None") () (EVar "examples")) (arm (PCon "Some" (PVar "ex")) () (EBinOp "::" (EVar "ex") (EVar "examples"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "extractGo") (EVar "examples2")) (EApp (EVar "Some") (ETuple (EApp (EVar "inputBody") (EVar "c")) (EApp (EVar "clLine") (EVar "c"))))) (EListLit)) (EVar "rest")))))) (EIf (EApp (EVar "isExpectedLine") (EVar "c")) (EMatch (EVar "curInput") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "extractGo") (EVar "examples")) (EVar "None")) (EListLit)) (EVar "rest"))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "extractGo") (EVar "examples")) (EVar "curInput")) (EBinOp "::" (EApp (EVar "expectedBody") (EVar "c")) (EVar "expectedRev"))) (EVar "rest")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "examples2") (EMatch (EApp (EApp (EVar "sealExample") (EVar "curInput")) (EVar "expectedRev")) (arm (PCon "None") () (EVar "examples")) (arm (PCon "Some" (PVar "ex")) () (EBinOp "::" (EVar "ex") (EVar "examples"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "extractGo") (EVar "examples2")) (EVar "None")) (EListLit)) (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "extractExamples" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "Example"))))
(DFunDef false "extractExamples" ((PVar "comments")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EMethodRef "map") (EVar "commentToPair")) (EVar "comments"))) (DoLet false false (PVar "expanded") (EApp (EVar "expandBlockComments") (EVar "pairs"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EVar "extractFromBlock")) (EApp (EVar "splitIntoBlocks") (EVar "expanded"))))))
(DData Public "NotRun" () ((variant "NotRun" (ConPos (TyCon "Int") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "NotRun")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NotRun" (PVar "$der$a0") (PVar "$der$a1")) (PCon "NotRun" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "NotRun")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NotRun" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NotRun ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DTypeSig true "notRunExamples" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "NotRun"))))
(DFunDef false "notRunExamples" ((PVar "comments")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "notRunIn") (EVar "False"))) (EApp (EVar "splitIntoBlocks") (EApp (EVar "expandBlockComments") (EApp (EApp (EMethodRef "map") (EVar "commentToPair")) (EVar "comments"))))))
(DTypeSig false "notRunIn" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "NotRun")))))
(DFunDef false "notRunIn" ((PVar "inExample0") (PVar "block")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "inExample") (PCons (PVar "c") (PVar "rest"))) (EIf (EApp (EVar "isInputLine") (EVar "c")) (EApp (EApp (EVar "go") (EVar "True")) (EVar "rest")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "inExample")) (EApp (EVar "readsAsInput") (EVar "c"))) (EApp (EVar "resultFollows") (EVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "NotRun") (EApp (EVar "clLine") (EVar "c"))) (EApp (EVar "inputText") (EVar "c"))) (EApp (EApp (EVar "go") (EVar "False")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "&&" (EVar "inExample") (EApp (EVar "isExpectedLine") (EVar "c")))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "inExample0")) (EVar "block"))))
(DTypeSig false "resultFollows" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Bool")))
(DFunDef false "resultFollows" ((PList)) (EVar "False"))
(DFunDef false "resultFollows" ((PCons (PVar "c") PWild)) (EBlock (DoLet false false (PVar "text") (EApp (EVar "commentLineText") (EVar "c"))) (DoExpr (EBinOp "&&" (EBinOp "/=" (EVar "text") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString ">"))) (EVar "text")))))))
(DTypeSig false "commentLineText" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "String")))
(DFunDef false "commentLineText" ((PVar "c")) (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "slen") (EApp (EVar "clText") (EVar "c")))) (EApp (EVar "clText") (EVar "c")))))
(DTypeSig false "inputText" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "String")))
(DFunDef false "inputText" ((PVar "c")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "commentLineText") (EVar "c"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "| "))) (EVar "text")) (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "slen") (EVar "text"))) (EVar "text"))) (EVar "text")))))
(DTypeSig false "readsAsInput" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "readsAsInput" ((PVar "c")) (EMatch (EApp (EVar "stringToChars") (EApp (EVar "inputText") (EVar "c"))) (arm (PVar "cs") ((GBool (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")) (ELit (LChar ">")))))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 1))) (EVar "cs"))) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EVar "isSpace") (EVar "next")) (EApp (EVar "isAlphaAscii") (EVar "next"))) (EApp (EApp (EVar "contains") (EApp (EVar "charToStr") (EVar "next"))) (ELit (LString "_([{\"'"))))))) (arm PWild () (EVar "False"))))
(DTypeSig false "commentToPair" (TyFun (TyCon "Comment") (TyTuple (TyCon "Int") (TyCon "String"))))
(DFunDef false "commentToPair" ((PVar "c")) (ETuple (EApp (EVar "commentLine") (EVar "c")) (EApp (EVar "commentText") (EVar "c"))))
(DTypeSig false "expandBlockComments" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "expandBlockComments" ((PVar "comments")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EIf (EApp (EVar "isBlockComment") (EVar "c")) (EApp (EVar "blockWithFences") (EVar "c")) (EListLit (EVar "c"))))) (EVar "comments")))
(DTypeSig false "blockWithFences" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "blockWithFences" ((PVar "c")) (EBinOp "::" (ETuple (EApp (EVar "clLine") (EVar "c")) (ELit (LString "--"))) (EBinOp "++" (EApp (EVar "expandBlock") (EVar "c")) (EListLit (ETuple (EApp (EVar "clLine") (EVar "c")) (ELit (LString "--")))))))
(DTypeSig true "synthSrcNamed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Example") (TyCon "String")))))
(DFunDef false "synthSrcNamed" ((PVar "shown") (PVar "name") (PVar "ex")) (EMatch (EApp (EVar "exampleExpected") (EVar "ex")) (arm (PCon "Some" PWild) () (EIf (EApp (EVar "severalLines") (EVar "ex")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "rawSynth") (EApp (EVar "valueBinder") (EVar "name"))) (EVar "ex")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " () = "))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "valueBinder") (EVar "name")))) (ELit (LString " ())"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " () = "))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "exampleInput") (EVar "ex")))) (ELit (LString ")"))))) (arm (PCon "None") () (EApp (EApp (EVar "rawSynth") (EVar "name")) (EVar "ex")))))
(DTypeSig false "rawSynth" (TyFun (TyCon "String") (TyFun (TyCon "Example") (TyCon "String"))))
(DFunDef false "rawSynth" ((PVar "name") (PVar "ex")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " () = "))) (EApp (EVar "$core.display") (EApp (EVar "exampleInput") (EVar "ex")))) (ELit (LString ""))))
(DTypeSig false "buildSynthResults" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "buildSynthResults" ((PVar "targetId") (PVar "targetDecls") (PVar "examples")) (ELetGroup ((lgb "aliases" (clause () (EApp (EVar "moduleAliases") (EVar "targetDecls")))) (lgb "rendering" (clause () (EApp (EVar "renderingOf") (EVar "targetId")))) (lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons (PVar "ex") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "synthOne") (EVar "targetId")) (EVar "targetDecls")) (EVar "aliases")) (EVar "rendering")) (EVar "i")) (EVar "ex")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "examples"))))
(DTypeSig false "renderingOf" (TyFun (TyCon "String") (TyCon "Expr")))
(DFunDef false "renderingOf" ((PVar "targetId")) (EIf (EBinOp "==" (EVar "targetId") (EVar "preludeModuleId")) (EApp (EVar "EVar") (ELit (LString "debug"))) (EIf (EVar "otherwise") (EApp (EVar "EVar") (EApp (EVar "preludeQualified") (ELit (LString "debug")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Public "DoctestBatch" () ((variant "DoctestBatch" (ConNamed (field "examples" (TyApp (TyCon "List") (TyCon "Example"))) (field "bindings" (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))))))) ())
(DTypeSig true "doctestBatch" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyCon "DoctestBatch")))))
(DFunDef false "doctestBatch" ((PVar "targetId") (PVar "targetDecls") (PVar "examples")) (ERecordCreate "DoctestBatch" ((fa "examples" (EVar "examples")) (fa "bindings" (EApp (EApp (EApp (EVar "buildSynthResults") (EVar "targetId")) (EVar "targetDecls")) (EVar "examples"))))))
(DTypeSig false "synthOne" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))))))))))
(DFunDef false "synthOne" ((PVar "targetId") (PVar "targetDecls") (PVar "aliases") (PVar "rendering") (PVar "i") (PVar "ex")) (EBlock (DoLet false false (PVar "pad") (EApp (EApp (EVar "repeat") (EBinOp "-" (EApp (EVar "exampleLine") (EVar "ex")) (ELit (LInt 1)))) (ELit (LString "\n")))) (DoLet false false (PVar "judged") (EApp (EVar "isSome") (EApp (EVar "exampleExpected") (EVar "ex")))) (DoLet false false (PVar "src") (EIf (EBinOp "&&" (EVar "judged") (EApp (EVar "not") (EApp (EVar "severalLines") (EVar "ex")))) (EBinOp "++" (EBinOp "++" (ELit (LString "example () = (")) (EApp (EVar "$core.display") (EApp (EVar "exampleInput") (EVar "ex")))) (ELit (LString ")"))) (EApp (EApp (EVar "rawSynth") (ELit (LString "example"))) (EVar "ex")))) (DoExpr (EMatch (EApp (EVar "parseLocatedResult") (EBinOp "++" (EVar "pad") (EVar "src"))) (arm (PCon "Ok" (PVar "ds")) () (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EApp (EVar "bindExample") (EVar "i")) (EIf (EVar "judged") (EApp (EVar "EApp") (EVar "rendering")) (EVar "identity"))) (EVar "ds"))) (DoLet false false (PVar "bound") (EBinOp "++" (EVar "shown") (EApp (EApp (EVar "qualifierAliases") (EVar "shown")) (EVar "targetDecls")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "desugarStamped") (EVar "targetId")) (ELit (LString ""))) (EApp (EApp (EVar "qualifyAliasRefsWith") (EVar "aliases")) (EVar "bound"))))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "parse error: ")) (EApp (EVar "parseErrorMessage") (EVar "e")))))))))
(DTypeSig false "bindExample" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "bindExample" ((PVar "i") (PVar "shown") (PCons (PCon "DFunDef" (PVar "pub") PWild (PVar "ps") (PVar "body") (PVar "loc") (PVar "bid")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EApp (EVar "synthBinderName") (EVar "i"))) (EVar "ps")) (EApp (EVar "shown") (EVar "body"))) (EVar "loc")) (EVar "bid")) (EVar "rest")))
(DFunDef false "bindExample" (PWild PWild (PVar "ds")) (EVar "ds"))
(DTypeSig true "synthBinderName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "synthBinderName" ((PVar "i")) (EBinOp "++" (ELit (LString "$dt$")) (EApp (EVar "intToString") (EVar "i"))))
(DTypeSig true "exampleNamed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "exampleNamed" ((PVar "binder") (PVar "text")) (EApp (EApp (EApp (EVar "replaceAll") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "binder"))) (ELit (LString "`")))) (ELit (LString "this example"))) (EApp (EApp (EApp (EVar "replaceAll") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "valueBinder") (EVar "binder")))) (ELit (LString "`")))) (ELit (LString "this example"))) (EVar "text"))))
(DTypeSig true "valueBinder" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "valueBinder" ((PVar "binder")) (EBinOp "++" (EVar "binder") (ELit (LString "v"))))
(DTypeSig true "exampleLines" (TyFun (TyCon "Example") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "exampleLines" ((PVar "ex")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "exampleLine") (EVar "ex"))) (DoExpr (ERangeList (EVar "first") (EBinOp "-" (EBinOp "+" (EVar "first") (EApp (EVar "listLen") (EApp (EVar "splitNl") (EApp (EVar "exampleInput") (EVar "ex"))))) (ELit (LInt 1))) true))))
(DTypeSig true "withLineErrors" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "withLineErrors" (PWild (PList) PWild) (EListLit))
(DFunDef false "withLineErrors" (PWild PWild (PList)) (EListLit))
(DFunDef false "withLineErrors" ((PVar "lineErrors") (PCons (PVar "ex") (PVar "rest")) (PCons (PVar "sr") (PVar "srRest"))) (EBlock (DoLet false false (PVar "here") (EMatch (EVar "sr") (arm (PCon "Ok" PWild) () (EBlock (DoLet false true (PVar "messageAt") (ELam ((PVar "line")) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "line"))) (EVar "lineErrors")))) (DoExpr (EMatch (EApp (EApp (EVar "findMap") (EVar "messageAt")) (EApp (EVar "exampleLines") (EVar "ex"))) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "None") () (EVar "sr")))))) (arm (PCon "Err" PWild) () (EVar "sr")))) (DoExpr (EBinOp "::" (EVar "here") (EApp (EApp (EApp (EVar "withLineErrors") (EVar "lineErrors")) (EVar "rest")) (EVar "srRest"))))))
(DTypeSig true "buildSynthDecls" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "buildSynthDecls" ((PVar "synthResults")) (EBlock (DoLet false false (PTuple (PVar "imports") (PVar "bindings")) (EApp (EApp (EVar "partition") (ELam ((PVar "d")) (EApp (EVar "isSome") (EApp (EVar "importedAs") (EVar "d"))))) (EApp (EVar "concatOkDecls") (EVar "synthResults")))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "uniqueBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EApp (EVar "importedAs") (EVar "a")) (EApp (EVar "importedAs") (EVar "b"))))) (EVar "imports")) (EVar "bindings")))))
(DTypeSig false "importedAs" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "importedAs" ((PCon "DUse" PWild (PCon "UseAlias" (PVar "path") (PVar "alias")) PWild)) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "alias"))))
(DFunDef false "importedAs" (PWild) (EVar "None"))
(DTypeSig false "concatOkDecls" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "concatOkDecls" ((PList)) (EListLit))
(DFunDef false "concatOkDecls" ((PCons (PCon "Ok" (PVar "ds")) (PVar "rest"))) (EBinOp "++" (EVar "ds") (EApp (EVar "concatOkDecls") (EVar "rest"))))
(DFunDef false "concatOkDecls" ((PCons (PCon "Err" PWild) (PVar "rest"))) (EApp (EVar "concatOkDecls") (EVar "rest")))
(DTypeSig true "buildDetailsFrom" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "ExResult")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))) (TyFun (TyCon "DoctestBatch") (TyCon "RunResult"))))
(DFunDef false "buildDetailsFrom" ((PVar "renderedResult") (PVar "batch")) (EBlock (DoLet false false (PRec "DoctestBatch" ((rf "examples" None) (rf "bindings" None)) false) (EVar "batch")) (DoExpr (EApp (EVar "runResultOf") (EApp (EApp (EApp (EVar "detailsGoFrom") (EVar "renderedResult")) (EVar "bindings")) (EVar "examples"))))))
(DTypeSig true "runResultOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult"))) (TyCon "RunResult")))
(DFunDef false "runResultOf" ((PVar "details")) (EBlock (DoLet false false (PVar "passed") (EApp (EApp (EVar "countResult") (EVar "isPass")) (EVar "details"))) (DoLet false false (PVar "failed") (EApp (EApp (EVar "countResult") (EVar "isFail")) (EVar "details"))) (DoLet false false (PVar "errors") (EApp (EApp (EVar "countResult") (EVar "isErrored")) (EVar "details"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (EApp (EVar "listLen") (EVar "details"))) (EVar "passed")) (EVar "failed")) (EVar "errors")) (EVar "details")))))
(DTypeSig false "detailsGoFrom" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "ExResult")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult")))))))
(DFunDef false "detailsGoFrom" ((PCon "Err" (PVar "whole")) (PVar "synthResults") (PVar "examples")) (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "ex") (PVar "sr")) (ETuple (EVar "ex") (EApp (EApp (EVar "oneResultErr") (EVar "whole")) (EVar "sr"))))) (EVar "examples")) (EVar "synthResults")))
(DFunDef false "detailsGoFrom" ((PCon "Ok" (PVar "rendered")) (PVar "synthResults") (PVar "examples")) (EApp (EApp (EApp (EVar "detailsGoOk") (EVar "rendered")) (EVar "synthResults")) (EVar "examples")))
(DTypeSig false "oneResultErr" (TyFun (TyCon "ExResult") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyCon "ExResult"))))
(DFunDef false "oneResultErr" (PWild (PCon "Err" (PVar "synthMsg"))) (EApp (EVar "Errored") (EVar "synthMsg")))
(DFunDef false "oneResultErr" ((PVar "whole") (PCon "Ok" PWild)) (EVar "whole"))
(DTypeSig false "detailsGoOk" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult")))))))
(DFunDef false "detailsGoOk" ((PCons (PVar "r") (PVar "rRest")) (PCons (PVar "sr") (PVar "srRest")) (PCons (PVar "ex") (PVar "rest"))) (EBinOp "::" (ETuple (EVar "ex") (EApp (EApp (EApp (EVar "judgeExample") (EVar "r")) (EVar "sr")) (EVar "ex"))) (EApp (EApp (EApp (EVar "detailsGoOk") (EVar "rRest")) (EVar "srRest")) (EVar "rest"))))
(DFunDef false "detailsGoOk" (PWild PWild (PList)) (EListLit))
(DFunDef false "detailsGoOk" ((PList) PWild (PCons PWild PWild)) (EListLit))
(DFunDef false "detailsGoOk" (PWild (PList) (PCons PWild PWild)) (EListLit))
(DTypeSig true "judgeExample" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyCon "Example") (TyCon "ExResult")))))
(DFunDef false "judgeExample" (PWild (PCon "Err" (PVar "synthMsg")) (PVar "_ex")) (EApp (EVar "Errored") (EVar "synthMsg")))
(DFunDef false "judgeExample" ((PCon "Err" (PVar "msg")) (PCon "Ok" PWild) (PVar "_ex")) (EApp (EVar "erroredOr") (EVar "msg")))
(DFunDef false "judgeExample" ((PCon "Ok" (PVar "actual")) (PCon "Ok" PWild) (PVar "ex")) (EApp (EApp (EVar "compareValue") (EVar "ex")) (EVar "actual")))
(DTypeSig false "erroredOr" (TyFun (TyCon "String") (TyCon "ExResult")))
(DFunDef false "erroredOr" ((PVar "msg")) (EMatch (EApp (EApp (EVar "stripPrefix") (EVar "unrunLead")) (EVar "msg")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Unrun") (EVar "why"))) (arm (PCon "None") () (EApp (EVar "Errored") (EVar "msg")))))
(DTypeSig false "unrunLead" (TyCon "String"))
(DFunDef false "unrunLead" () (ELit (LString "not run: ")))
(DTypeSig true "noVerdictText" (TyFun (TyCon "ExResult") (TyCon "String")))
(DFunDef false "noVerdictText" ((PCon "Errored" (PVar "msg"))) (EVar "msg"))
(DFunDef false "noVerdictText" ((PCon "Unbuilt" (PVar "why"))) (EBinOp "++" (EVar "unrunLead") (EVar "why")))
(DFunDef false "noVerdictText" ((PCon "Unrun" (PVar "why"))) (EBinOp "++" (EVar "unrunLead") (EVar "why")))
(DFunDef false "noVerdictText" (PWild) (ELit (LString "")))
(DTypeSig true "unrunWhenSaid" (TyFun (TyCon "ExResult") (TyCon "ExResult")))
(DFunDef false "unrunWhenSaid" ((PAs "result" (PCon "Fail" (PVar "msg") PWild PWild))) (EMatch (EApp (EApp (EVar "stripPrefix") (EVar "unrunLead")) (EVar "msg")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Unrun") (EVar "why"))) (arm (PCon "None") () (EVar "result"))))
(DFunDef false "unrunWhenSaid" ((PVar "result")) (EVar "result"))
(DTypeSig false "compareValue" (TyFun (TyCon "Example") (TyFun (TyCon "String") (TyCon "ExResult"))))
(DFunDef false "compareValue" ((PVar "ex") (PVar "actual")) (EMatch (EApp (EVar "exampleExpected") (EVar "ex")) (arm (PCon "None") () (EApp (EApp (EVar "Pass") (ELit (LString ""))) (EVar "actual"))) (arm (PCon "Some" (PVar "exp")) () (EIf (EBinOp "==" (EVar "actual") (EVar "exp")) (EApp (EApp (EVar "Pass") (EVar "exp")) (EVar "actual")) (EApp (EApp (EApp (EVar "Fail") (ELit (LString ""))) (EVar "exp")) (EVar "actual"))))))
(DTypeSig true "exResultJsonFields" (TyFun (TyCon "ExResult") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "exResultJsonFields" ((PCon "Pass" (PVar "expected") (PVar "actual"))) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (ELit (LString "pass")))) (ETuple (ELit (LString "expected")) (EApp (EVar "JString") (EVar "expected"))) (ETuple (ELit (LString "actual")) (EApp (EVar "JString") (EVar "actual")))))
(DFunDef false "exResultJsonFields" ((PCon "Fail" (PVar "msg") (PVar "expected") (PVar "actual"))) (EBlock (DoLet false false (PVar "detail") (EIf (EBinOp "==" (EVar "msg") (ELit (LString ""))) (EListLit) (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "msg")))))) (DoExpr (EBinOp "++" (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (ELit (LString "fail")))) (ETuple (ELit (LString "expected")) (EApp (EVar "JString") (EVar "expected"))) (ETuple (ELit (LString "actual")) (EApp (EVar "JString") (EVar "actual")))) (EVar "detail")))))
(DFunDef false "exResultJsonFields" ((PVar "result")) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (ELit (LString "error")))) (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EApp (EVar "noVerdictText") (EVar "result"))))))
(DTypeSig false "isPass" (TyFun (TyCon "ExResult") (TyCon "Bool")))
(DFunDef false "isPass" ((PCon "Pass" PWild PWild)) (EVar "True"))
(DFunDef false "isPass" (PWild) (EVar "False"))
(DTypeSig false "isFail" (TyFun (TyCon "ExResult") (TyCon "Bool")))
(DFunDef false "isFail" ((PCon "Fail" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isFail" (PWild) (EVar "False"))
(DTypeSig false "isErrored" (TyFun (TyCon "ExResult") (TyCon "Bool")))
(DFunDef false "isErrored" ((PCon "Errored" PWild)) (EVar "True"))
(DFunDef false "isErrored" ((PVar "result")) (EApp (EVar "didNotRun") (EVar "result")))
(DTypeSig true "didNotRun" (TyFun (TyCon "ExResult") (TyCon "Bool")))
(DFunDef false "didNotRun" ((PCon "Unbuilt" PWild)) (EVar "True"))
(DFunDef false "didNotRun" ((PCon "Unrun" PWild)) (EVar "True"))
(DFunDef false "didNotRun" (PWild) (EVar "False"))
(DTypeSig false "countResult" (TyFun (TyFun (TyCon "ExResult") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult"))) (TyCon "Int"))))
(DFunDef false "countResult" ((PVar "p") (PVar "details")) (EApp (EApp (EDictApp "count") (ELam ((PTuple PWild (PVar "r"))) (EApp (EVar "p") (EVar "r")))) (EVar "details")))
(DTypeSig true "hasUseDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "hasUseDecls" ((PVar "decls")) (EApp (EApp (EDictApp "any") (EVar "isUse")) (EVar "decls")))
(DTypeSig false "isUse" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isUse" ((PCon "DUse" PWild (PCon "UseAlias" PWild (PVar "alias")) PWild)) (EBinOp "/=" (EVar "alias") (EVar "preludeAlias")))
(DFunDef false "isUse" ((PCon "DUse" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isUse" (PWild) (EVar "False"))
