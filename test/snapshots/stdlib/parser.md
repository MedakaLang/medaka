# META
source_lines=667
stages=DESUGAR,MARK
# SOURCE
{- | Building a parser for a text format out of smaller parsers.

   A `Parser a` reads characters from a string and produces a value. Small
   parsers that read one character, a fixed word or a run of characters are
   combined into larger ones: a `defer` block runs parsers one after another,
   `orElse` and `choice` try alternatives, and `many`, `sepBy` and `chain`
   repeat. `run` applies a parser to a whole string.

   A reader for `key = value` lines:

   ```medaka
   import parser.{Parser, char, run, sepBy, takeWhile, takeWhile1}
   import char as Char

   blanks : Parser String
   blanks = takeWhile (== ' ')

   entry : Parser (String, String)
   entry = defer
     key <- takeWhile1 Char.isAlphaNumAscii
     _ <- blanks
     _ <- char '='
     _ <- blanks
     value <- takeWhile (/= '\n')
     deferPure (key, value)

   config : Parser (List (String, String))
   config = sepBy entry (char '\n')
   ```

   Then `run config "name = medaka\nlevel = 3"` is
   `Ok [("name", "medaka"), ("level", "3")]`, and
   `run config "name = medaka\nlevel 3"` fails with an error that displays
   as `line 2, column 7: unexpected '3', expected '='`.

   A parser backtracks: when an alternative fails, the next one starts from
   the position where the failed one began, whatever the failed one read.
   When a parse fails, the error is the failure that got farthest into the
   input, including failures inside alternatives that were then abandoned,
   and it lists everything that was expected at that position. `label`
   names what a parser expects, and `attempt` reports a partly read token's
   failure at its start.

   A grammar that refers to itself is built with `recursive`. Parsers
   perform no effects, so running one twice on the same input gives the
   same result. -}

-- Representation: the input is decoded once, in `run`, to an `Array Char`,
-- so a position is an index into it and counts characters. Every parser
-- threads the farthest failure seen so far (`Far`) through success as well
-- as failure, so a failure inside an abandoned alternative, or the one that
-- stopped a `many`, still competes for the reported error. `run` turns the
-- farthest failure into a `ParseError` once, at the end.

import array.{sliceClamped}
import char as Char
import list.{reverse}
import set as Set
import string.{join, toChars}

-- # Errors

{- | Where a parse failed and why.

   `offset` counts characters from the start of the input, as
   `string.indexOf` does. `line` and `column` count from 1, and a column
   counts characters, so a tab is one column. `found` is the character at
   the error, or `None` at the end of the input. `expected` lists what the
   grammar would have accepted there, in the order first met and without
   repeats. `messages` holds the `failWith` messages raised there. -}
public export data ParseError = ParseError {
  offset : Int,
  line : Int,
  column : Int,
  found : Option Char,
  expected : List String,
  messages : List String,
} deriving (Eq, Debug)

{- | `display` renders the error on one line: its line and column, then
   the character found and what was expected there.

   At the end of the input the character found reads as end of input. When
   `messages` is not empty, the messages, joined by semicolons, replace the
   character found and the expectations.

   > display (ParseError { offset = 3, line = 1, column = 4, found = Some 'x', expected = ["digit", "']'"], messages = [] })
   "line 1, column 4: unexpected 'x', expected digit or ']'" -}
export impl Display ParseError where
  display e = "line \{e.line}, column \{e.column}: \{reason e}"

-- > display (ParseError { offset = 0, line = 1, column = 1, found = None, expected = [], messages = [] })
-- "line 1, column 1: unexpected end of input"
-- > display (ParseError { offset = 8, line = 1, column = 9, found = Some '9', expected = ["digit"], messages = ["integer out of range"] })
-- "line 1, column 9: integer out of range"

reason : ParseError -> String
reason e = match e.messages
  [] => unexpected e.found ++ expectedText e.expected
  ms => join "; " ms

unexpected : Option Char -> String
unexpected None = "unexpected end of input"
unexpected (Some c) = "unexpected \{debug c}"

expectedText : List String -> String
expectedText [] = ""
expectedText names = ", expected " ++ orList names

orList : List String -> String
orList [] = ""
orList [x] = x
orList [x, y] = "\{x} or \{y}"
orList (x :: rest) = "\{x}, \{orList rest}"

-- # Parsers

-- The expectations, or the `failWith` messages, recorded at one position.
-- A tree rather than a list, so that merging two of them costs one node;
-- `flatten` reads it in order and drops repeats once, in `run`.
data Notes = NoNotes | Note String | Both Notes Notes

both : Notes -> Notes -> Notes
both NoNotes b = b
both a NoNotes = a
both a b = Both a b

-- The farthest failure so far: its position (-1 before any failure), and
-- the expectations and the messages of every failure recorded there.
data Far = Far Int Notes Notes

noFar : Far
noFar = Far (-1) NoNotes NoNotes

-- `older` was recorded first, so its notes come first when the positions tie.
merge : Far -> Far -> Far
merge (older@(Far at1 ex1 ms1)) (newer@(Far at2 ex2 ms2))
  | at2 > at1 = newer
  | at2 < at1 = older
  | otherwise = Far at1 (both ex1 ex2) (both ms1 ms2)

-- A failure at `pos` with the given expectations, after those in `far`.
failAt : Int -> Notes -> Far -> Step a
failAt pos ex far = Stop (merge far (Far pos ex NoNotes))

-- One parser's outcome: the value, the position after it and the farthest
-- failure, or only the farthest failure.
data Step a = Done a Int Far | Stop Far

{- | A parser indexed by the effect row its steps perform.

   `Parser` fixes the row to the empty one, and every parser in this module
   has that type. The type exists so that a `defer` block can run parsers in
   sequence. -}
export data ParserE (e : Effect) a =
  ParserE (Array Char -> Int -> Far -> <e> Step a)

-- The type stores its function rather than applying it, so the container is
-- indexed by the row the stored arrow performs (the `Deferred*` family), which
-- is what lets a `defer` block sequence parsers. Every parser this module
-- exports fixes the row to `<>` through `Parser`.

-- | A parser that reads a string and produces a value. Every parser this
-- module exports has this type.
export type Parser a = ParserE <> a

runP : ParserE e a -> Array Char -> Int -> Far -> <e> Step a
runP (ParserE f) input pos far = f input pos far

-- Every body stores its callback inside the `ParserE` arrow rather than
-- applying it, which is what lets the callback's row ride the index.

export impl DeferredMappable ParserE where
  deferMap g p = ParserE (input pos far => match runP p input pos far
    Done a pos2 far2 => Done (g a) pos2 far2
    Stop far2 => Stop far2)

export impl DeferredApplicative ParserE where
  deferPure a = ParserE (_ pos far => Done a pos far)
  deferAp pf pa = ParserE (input pos far => match runP pf input pos far
    Stop far2 => Stop far2
    Done f pos2 far2 => match runP pa input pos2 far2
      Done a pos3 far3 => Done (f a) pos3 far3
      Stop far3 => Stop far3)

export impl DeferredThenable ParserE where
  deferThen p k = ParserE (input pos far => match runP p input pos far
    Stop far2 => Stop far2
    Done a pos2 far2 => runP (k a) input pos2 far2)

-- # Running

{- | The value `p` produces from the whole of `text`, or where and why it
   failed.

   The parser must read all of `text`: input left over after it succeeds is
   an error at the first unread character, expecting the end of the input.

   > run (sepBy (takeWhile1 Char.isDigit) (char ',')) "1,22,333"
   Ok ["1", "22", "333"]
   > mapErr display (run digit "x")
   Err "line 1, column 1: unexpected 'x', expected digit" -}
export
run : Parser a -> String -> Result ParseError a
run p text =
  let input = toChars text
  match runP p input 0 noFar
    Done a pos far =>
      if pos >= arrayLength input then
        Ok a
      else
        Err (errorOf input (merge far (Far pos (Note "end of input") NoNotes)))
    Stop far => Err (errorOf input far)

-- > mapErr display (run (many digit) "12x")
-- Err "line 1, column 3: unexpected 'x', expected digit or end of input"

errorOf : Array Char -> Far -> ParseError
errorOf input (Far at0 ex ms) =
  let at = if at0 < 0 then 0 else at0
  let (line, column) = lineColumn input at
  ParseError {
    offset = at,
    line = line,
    column = column,
    found = if at < arrayLength input then Some input[at] else None,
    expected = flatten ex,
    messages = flatten ms,
  }

lineColumn : Array Char -> Int -> (Int, Int)
lineColumn input at = go 0 1 0
  where
    go i line start
      | i >= at = (line, at - start + 1)
      | input[i] == '\n' = go (i + 1) (line + 1) (i + 1)
      | otherwise = go (i + 1) line start

-- The notes in the order they were recorded, each once.
flatten : Notes -> List String
flatten notes = go [notes] Set.empty []
  where
    go stack seen acc = match stack
      [] => reverse acc
      NoNotes :: rest => go rest seen acc
      (Both a b) :: rest => go (a :: b :: rest) seen acc
      (Note s) :: rest =>
        if Set.has s seen then
          go rest seen acc
        else
          go rest (Set.insert s seen) (s :: acc)

-- # Reading characters

{- | One character for which `pred` holds.

   It names nothing as expected: wrap it in `label` to say what it reads.

   > run (satisfy Char.isUpperAscii) "Q"
   Ok 'Q' -}
export
satisfy : (Char -> Bool) -> Parser Char
satisfy pred = ParserE (satisfyStep NoNotes pred)

satisfyStep : Notes -> (Char -> Bool) -> Array Char -> Int -> Far -> Step Char
satisfyStep name pred input pos far
  | pos < arrayLength input && pred input[pos] = Done input[pos] (pos + 1) far
  | otherwise = failAt pos name far

{- | Exactly the character `c`.

   It expects `c`, written in single quotes.

   > mapErr display (run (char 'a') "b")
   Err "line 1, column 1: unexpected 'b', expected 'a'" -}
export
char : Char -> Parser Char
char c = ParserE (satisfyStep (Note (debug c)) (== c))

{- | Any one character. Fails only at the end of the input.

   > run (some anyChar) "héllo"
   Ok ['h', 'é', 'l', 'l', 'o'] -}
export
anyChar : Parser Char
anyChar = ParserE (satisfyStep NoNotes (_ => True))

{- | One ASCII digit, `0` to `9`, expecting a digit.

   > run (some digit) "2026"
   Ok ['2', '0', '2', '6'] -}
export
digit : Parser Char
digit = ParserE (satisfyStep (Note "digit") Char.isDigit)

{- | Exactly the text `s`, read as one unit, returning it.

   When the input does not start with `s`, the failure is at the first
   character, expecting `s` in double quotes, however much of `s` matched.

   > run (string "let") "let"
   Ok "let"
   > mapErr display (run (string "let") "lex")
   Err "line 1, column 1: unexpected 'l', expected \"let\"" -}
export
string : String -> Parser String
string s = ParserE (stringStep s (Note (debug s)) (toChars s))

stringStep : String ->
  Notes ->
  Array Char ->
  Array Char ->
  Int ->
  Far ->
  Step String
stringStep s name want input pos far =
  if matchesAt want input pos then
    Done s (pos + arrayLength want) far
  else
    failAt pos name far

matchesAt : Array Char -> Array Char -> Int -> Bool
matchesAt want input pos = pos + arrayLength want <= arrayLength input && go 0
  where
    go i = i >= arrayLength want || input[pos + i] == want[i] && go (i + 1)

{- | The longest run of characters for which `pred` holds, possibly empty.

   > run (takeWhile Char.isDigit) "123"
   Ok "123" -}
export
takeWhile : (Char -> Bool) -> Parser String
takeWhile pred = ParserE (input pos far =>
  let stop = scanWhile pred input pos
  Done (textBetween input pos stop) stop far)

{- | The longest run of characters for which `pred` holds, at least one.

   Like `satisfy`, it names nothing as expected.

   > run (takeWhile1 Char.isAlphaAscii) "abc"
   Ok "abc" -}
export
takeWhile1 : (Char -> Bool) -> Parser String
takeWhile1 pred = ParserE (takeWhile1Step pred)

takeWhile1Step : (Char -> Bool) -> Array Char -> Int -> Far -> Step String
takeWhile1Step pred input pos far =
  let stop = scanWhile pred input pos
  if stop == pos then
    failAt pos NoNotes far
  else
    Done (textBetween input pos stop) stop far

-- The first position at or after `pos0` where `pred` fails, or the end.
scanWhile : (Char -> Bool) -> Array Char -> Int -> Int
scanWhile pred input pos0 = go pos0
  where
    go i = if i < arrayLength input && pred input[i] then go (i + 1) else i

textBetween : Array Char -> Int -> Int -> String
textBetween input lo hi = stringFromChars (sliceClamped lo hi input)

{- | Skips zero or more whitespace characters, as `char.isSpace` decides
   them. Never fails.

   > run (deferThen spaces (_ => digit)) " \n 7"
   Ok '7' -}
export
spaces : Parser Unit
spaces =
  ParserE (input pos far => Done () (scanWhile Char.isSpace input pos) far)

{- | Succeeds, reading nothing, at the end of the input, and otherwise fails
   expecting the end of the input.

   Use it inside a grammar, where a line ends either in a newline or at the
   end of the input. `run` already requires the whole input to be read.

   > run (orElse (deferThen (char '\n') (_ => deferPure ())) eof) ""
   Ok () -}
export
eof : Parser Unit
eof = ParserE eofStep

eofStep : Array Char -> Int -> Far -> Step Unit
eofStep input pos far =
  if pos >= arrayLength input then
    Done () pos far
  else
    failAt pos (Note "end of input") far

{- | Fails at the current position with the message `msg`.

   A message replaces the expectations when the error is displayed.

   > mapErr display (run (failWith "no input allowed" : Parser Unit) "")
   Err "line 1, column 1: no input allowed" -}
export
failWith : String -> Parser a
failWith msg =
  ParserE (_ pos far => Stop (merge far (Far pos NoNotes (Note msg))))

-- # Combining parsers

{- | The result of `p`, or, when `p` fails, the result of `q` run from the
   position where `p` started.

   > run (orElse (string "yes") (string "no")) "no"
   Ok "no"
   > mapErr display (run (orElse (char 'a') digit) "z")
   Err "line 1, column 1: unexpected 'z', expected 'a' or digit" -}
export
orElse : Parser a -> Parser a -> Parser a
orElse p q = ParserE (input pos far => match runP p input pos far
  Done a pos2 far2 => Done a pos2 far2
  Stop far2 => runP q input pos far2)

{- | The result of the first parser in `ps` that succeeds, each tried from
   the same position. Fails when `ps` is empty or every parser fails.

   > run (choice [string "red", string "green", string "blue"]) "green"
   Ok "green" -}
export
choice : List (Parser a) -> Parser a
choice ps = ParserE (choiceStep ps)

choiceStep : List (Parser a) -> Array Char -> Int -> Far -> Step a
choiceStep ps0 input pos far0 = go ps0 far0
  where
    go ps far = match ps
      [] => failAt pos NoNotes far
      q :: rest => match runP q input pos far
        Done a pos2 far2 => Done a pos2 far2
        Stop far2 => go rest far2

{- | `Some` the result of `p`, or `None`, reading nothing, when `p` fails.

   > run (optional (char '-')) "-"
   Ok (Some '-')
   > run (optional (char '-')) ""
   Ok None -}
export
optional : Parser a -> Parser (Option a)
-- `byte_parser` has the same combinator over its own abstract parser type.
-- lint-disable-next-line rule-duplicate-body
optional p = orElse (deferMap Some p) (deferPure None)

{- | Zero or more results of `p`, until it fails.

   It also stops when `p` succeeds without reading anything, so it always
   terminates. It uses constant stack, however many items it reads.

   > run (many digit) "42"
   Ok ['4', '2']
   > run (many digit) ""
   Ok [] -}
export
many : Parser a -> Parser (List a)
many p = ParserE (manyStep p)

manyStep : Parser a -> Array Char -> Int -> Far -> Step (List a)
manyStep p input pos0 far0 = go pos0 far0 []
  where
    go pos far acc = match runP p input pos far
      Stop far2 => Done (reverse acc) pos far2
      Done a pos2 far2 =>
        if pos2 == pos then
          Done (reverse acc) pos far2
        else
          go pos2 far2 (a :: acc)

{- | One or more results of `p`.

   > run (some (char 'a')) "aaa"
   Ok ['a', 'a', 'a'] -}
export
some : Parser a -> Parser (List a)
-- `byte_parser` has the same combinator over its own abstract parser type.
-- lint-disable-next-line rule-duplicate-body
some p = defer
  x <- p
  xs <- many p
  deferPure (x :: xs)

{- | Zero or more results of `p`, separated by `sep`.

   A separator is read only when an item follows it, so a trailing
   separator is left unread.

   > run (sepBy digit (char ',')) "1,2,3"
   Ok ['1', '2', '3'] -}
export
sepBy : Parser a -> Parser s -> Parser (List a)
-- `byte_parser` has the same combinator over its own abstract parser type.
-- lint-disable-next-line rule-duplicate-body
sepBy p sep = orElse (sepBy1 p sep) (deferPure [])

{- | One or more results of `p`, separated by `sep`.

   > mapErr display (run (sepBy1 digit (char ',')) "1,")
   Err "line 1, column 3: unexpected end of input, expected digit" -}
export
sepBy1 : Parser a -> Parser s -> Parser (List a)
-- `byte_parser` has the same combinator over its own abstract parser type.
-- lint-disable-next-line rule-duplicate-body
sepBy1 p sep = defer
  x <- p
  xs <- many (defer
    _ <- sep
    p)
  deferPure (x :: xs)

{- | The result of `p`, read between `open` and `close`.

   > run (between (char '(') (char ')') (takeWhile Char.isAlphaAscii)) "(abc)"
   Ok "abc" -}
export
between : Parser open -> Parser close -> Parser a -> Parser a
-- `byte_parser` has the same combinator over its own abstract parser type.
-- lint-disable-next-line rule-duplicate-body
between open close p = defer
  _ <- open
  x <- p
  _ <- close
  deferPure x

{- | One or more results of `p` separated by operators, combined from the
   left.

   `op` reads an operator and returns the function that combines the value
   so far with the next operand, so `1-2-3` means `(1-2)-3`. An operator
   must be followed by an operand. It uses constant stack, however many
   operators it reads.

   > run (chain (deferMap (c => Char.code c - 48) digit) (deferMap (_ => (-)) (char '-'))) "9-2-3"
   Ok 4 -}
export
chain : Parser a -> Parser (a -> a -> a) -> Parser a
chain p op = ParserE (input pos far => match runP p input pos far
  Stop far2 => Stop far2
  Done x pos2 far2 => chainStep p op input x pos2 far2)

-- Once an operator is read, its operand is required: a failure there is the
-- chain's failure rather than the end of the chain.
chainStep : Parser a ->
  Parser (a -> a -> a) ->
  Array Char ->
  a ->
  Int ->
  Far ->
  Step a
chainStep p op input acc0 pos0 far0 = go acc0 pos0 far0
  where
    go acc pos far = match runP op input pos far
      Stop far2 => Done acc pos far2
      Done f pos2 far2 => match runP p input pos2 far2
        Stop far3 => Stop far3
        Done y pos3 far3 =>
          if pos3 == pos then
            Done (f acc y) pos3 far3
          else
            go (f acc y) pos3 far3

{- | The result of `p`, reading no input.

   When `p` fails, its failure is reported as it is.

   > run (deferThen (lookAhead (char 'a')) (_ => anyChar)) "a"
   Ok 'a' -}
export
lookAhead : Parser a -> Parser a
lookAhead p = ParserE (input pos far => match runP p input pos far
  Done a _ _ => Done a pos far
  Stop far2 => Stop far2)

{- | Succeeds, reading nothing, when `p` fails, and fails when `p` succeeds.

   It ends a keyword that must not run on into a longer word.

   > run (deferThen (string "if") (_ => notFollowedBy (satisfy Char.isAlphaAscii))) "if"
   Ok () -}
export
notFollowedBy : Parser a -> Parser Unit
notFollowedBy p = ParserE (input pos far => match runP p input pos far
  Done _ _ _ => failAt pos NoNotes far
  Stop _ => Done () pos far)

{- | The text `p` read, instead of its result.

   > run (capture (some digit)) "123"
   Ok "123" -}
export
capture : Parser a -> Parser String
capture p = ParserE (input pos far => match runP p input pos far
  Done _ pos2 far2 => Done (textBetween input pos pos2) pos2 far2
  Stop far2 => Stop far2)

{- | `p`, expecting `name`.

   A failure at the position where `p` started lists `name` as expected in
   place of the expectations inside `p`. A failure deeper inside `p` is
   left as it is.

   > mapErr display (run (label "number" (takeWhile1 Char.isDigit)) "x")
   Err "line 1, column 1: unexpected 'x', expected number" -}
export
label : String -> Parser a -> Parser a
label name p = ParserE (input pos far => match runP p input pos noFar
  Done a pos2 inner => Done a pos2 (merge far (relabel name pos inner))
  Stop inner => Stop (merge far (relabel name pos inner)))

relabel : String -> Int -> Far -> Far
relabel name pos (inner@(Far at _ ms)) =
  if at == pos then Far at (Note name) ms else inner

{- | `p`, with its failure reported at the position where `p` started.

   A partly read `p` then fails as one that read nothing, so its failure no
   longer outranks a failure of the alternative tried after it. What `p`
   expected and the messages it raised move with the failure. Wrap it in
   `label` to name the whole token instead.

   > mapErr display (run (attempt (deferThen (char '<') (_ => char '='))) "<x")
   Err "line 1, column 1: unexpected '<', expected '='" -}
export
attempt : Parser a -> Parser a
attempt p = ParserE (input pos far => match runP p input pos noFar
  Done a pos2 inner => Done a pos2 (merge far inner)
  Stop (Far _ ex ms) => Stop (merge far (Far pos ex ms)))

{- | A parser that refers to itself: `f` receives the parser being defined.

   Several parsers that refer to each other are written as local
   definitions inside one `recursive`. Every path from the parser back to
   itself must read a character first, or the parse does not terminate. A
   grammar that nests uses stack in proportion to the depth of the nesting;
   write a repetition with `many` or `sepBy`, which use constant stack.

   > run (recursive (self => orElse (between (char '(') (char ')') self) (string "x"))) "((x))"
   Ok "x"

   A grammar of several rules is a function of the parser being defined,
   and the rules that use it stand in its `where`:

   ```medaka
   import parser.{Parser, between, char, choice, many, recursive, run}

   -- The number of `x` in a nested list, such as `[x[xx]]`.
   count : Parser Int
   count = recursive grammar

   grammar : Parser Int -> Parser Int
   grammar item = choice [leaf, items]
     where
       leaf = deferMap (_ => 1) (char 'x')
       items = deferMap sum (between (char '[') (char ']') (many item))

   main = println (debug (run count "[x[xx]]"))
   ``` -}
export
recursive : (Parser a -> Parser a) -> Parser a
recursive f =
  let cell = Ref (failWith "recursive: the parser ran before it was built")
  let self = ParserE (input pos far => runP cell.value input pos far)
  cell := f self
  self
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "sliceClamped" false))))
(DUse false (UseAlias ("char") "Char"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseAlias ("set") "Set"))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "toChars" false))))
(DData Public "ParseError" () ((variant "ParseError" (ConNamed (field "offset" (TyCon "Int")) (field "line" (TyCon "Int")) (field "column" (TyCon "Int")) (field "found" (TyApp (TyCon "Option") (TyCon "Char"))) (field "expected" (TyApp (TyCon "List") (TyCon "String"))) (field "messages" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "ParseError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ParseError" ((rf "offset" (PVar "$der$a0")) (rf "line" (PVar "$der$a1")) (rf "column" (PVar "$der$a2")) (rf "found" (PVar "$der$a3")) (rf "expected" (PVar "$der$a4")) (rf "messages" (PVar "$der$a5"))) false) (PRec "ParseError" ((rf "offset" (PVar "$der$b0")) (rf "line" (PVar "$der$b1")) (rf "column" (PVar "$der$b2")) (rf "found" (PVar "$der$b3")) (rf "expected" (PVar "$der$b4")) (rf "messages" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "ParseError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "ParseError" ((rf "offset" (PVar "$der$a0")) (rf "line" (PVar "$der$a1")) (rf "column" (PVar "$der$a2")) (rf "found" (PVar "$der$a3")) (rf "expected" (PVar "$der$a4")) (rf "messages" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ParseError {")) (ELit (LString " offset = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", line = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", column = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", found = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", expected = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", messages = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
(DImpl true "Display" ((TyCon "ParseError")) () ((im "display" ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "line"))) (ELit (LString ", column "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "column"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "reason") (EVar "e")))) (ELit (LString ""))))))
(DTypeSig false "reason" (TyFun (TyCon "ParseError") (TyCon "String")))
(DFunDef false "reason" ((PVar "e")) (EMatch (EFieldAccess (EVar "e") "messages") (arm (PList) () (EBinOp "++" (EApp (EVar "unexpected") (EFieldAccess (EVar "e") "found")) (EApp (EVar "expectedText") (EFieldAccess (EVar "e") "expected")))) (arm (PVar "ms") () (EApp (EApp (EVar "join") (ELit (LString "; "))) (EVar "ms")))))
(DTypeSig false "unexpected" (TyFun (TyApp (TyCon "Option") (TyCon "Char")) (TyCon "String")))
(DFunDef false "unexpected" ((PCon "None")) (ELit (LString "unexpected end of input")))
(DFunDef false "unexpected" ((PCon "Some" (PVar "c"))) (EBinOp "++" (EBinOp "++" (ELit (LString "unexpected ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "c")))) (ELit (LString ""))))
(DTypeSig false "expectedText" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "expectedText" ((PList)) (ELit (LString "")))
(DFunDef false "expectedText" ((PVar "names")) (EBinOp "++" (ELit (LString ", expected ")) (EApp (EVar "orList") (EVar "names"))))
(DTypeSig false "orList" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "orList" ((PList)) (ELit (LString "")))
(DFunDef false "orList" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "orList" ((PList (PVar "x") (PVar "y"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " or "))) (EApp (EVar "$core.display") (EVar "y"))) (ELit (LString ""))))
(DFunDef false "orList" ((PCons (PVar "x") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "orList") (EVar "rest")))) (ELit (LString ""))))
(DData Private "Notes" () ((variant "NoNotes" (ConPos)) (variant "Note" (ConPos (TyCon "String"))) (variant "Both" (ConPos (TyCon "Notes") (TyCon "Notes")))) ())
(DTypeSig false "both" (TyFun (TyCon "Notes") (TyFun (TyCon "Notes") (TyCon "Notes"))))
(DFunDef false "both" ((PCon "NoNotes") (PVar "b")) (EVar "b"))
(DFunDef false "both" ((PVar "a") (PCon "NoNotes")) (EVar "a"))
(DFunDef false "both" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "Both") (EVar "a")) (EVar "b")))
(DData Private "Far" () ((variant "Far" (ConPos (TyCon "Int") (TyCon "Notes") (TyCon "Notes")))) ())
(DTypeSig false "noFar" (TyCon "Far"))
(DFunDef false "noFar" () (EApp (EApp (EApp (EVar "Far") (EUnOp "-" (ELit (LInt 1)))) (EVar "NoNotes")) (EVar "NoNotes")))
(DTypeSig false "merge" (TyFun (TyCon "Far") (TyFun (TyCon "Far") (TyCon "Far"))))
(DFunDef false "merge" ((PAs "older" (PCon "Far" (PVar "at1") (PVar "ex1") (PVar "ms1"))) (PAs "newer" (PCon "Far" (PVar "at2") (PVar "ex2") (PVar "ms2")))) (EIf (EBinOp ">" (EVar "at2") (EVar "at1")) (EVar "newer") (EIf (EBinOp "<" (EVar "at2") (EVar "at1")) (EVar "older") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "Far") (EVar "at1")) (EApp (EApp (EVar "both") (EVar "ex1")) (EVar "ex2"))) (EApp (EApp (EVar "both") (EVar "ms1")) (EVar "ms2"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "failAt" (TyFun (TyCon "Int") (TyFun (TyCon "Notes") (TyFun (TyCon "Far") (TyApp (TyCon "Step") (TyVar "a"))))))
(DFunDef false "failAt" ((PVar "pos") (PVar "ex") (PVar "far")) (EApp (EVar "Stop") (EApp (EApp (EVar "merge") (EVar "far")) (EApp (EApp (EApp (EVar "Far") (EVar "pos")) (EVar "ex")) (EVar "NoNotes")))))
(DData Private "Step" ("a") ((variant "Done" (ConPos (TyVar "a") (TyCon "Int") (TyCon "Far"))) (variant "Stop" (ConPos (TyCon "Far")))) ())
(DData Abstract "ParserE" ("e" "a") ((variant "ParserE" (ConPos (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "a"))))))))) ())
(DTypeAlias true "Parser" ("a") (TyApp (TyApp (TyCon "ParserE") (TyRow () None)) (TyVar "a")))
(DTypeSig false "runP" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "a"))))))))
(DFunDef false "runP" ((PCon "ParserE" (PVar "f")) (PVar "input") (PVar "pos") (PVar "far")) (EApp (EApp (EApp (EVar "f") (EVar "input")) (EVar "pos")) (EVar "far")))
(DImpl true "DeferredMappable" ((TyCon "ParserE")) () ((im "deferMap" ((PVar "g") (PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Done" (PVar "a") (PVar "pos2") (PVar "far2")) () (EApp (EApp (EApp (EVar "Done") (EApp (EVar "g") (EVar "a"))) (EVar "pos2")) (EVar "far2"))) (arm (PCon "Stop" (PVar "far2")) () (EApp (EVar "Stop") (EVar "far2")))))))))
(DImpl true "DeferredApplicative" ((TyCon "ParserE")) () ((im "deferPure" ((PVar "a")) (EApp (EVar "ParserE") (ELam (PWild (PVar "pos") (PVar "far")) (EApp (EApp (EApp (EVar "Done") (EVar "a")) (EVar "pos")) (EVar "far"))))) (im "deferAp" ((PVar "pf") (PVar "pa")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "pf")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Stop" (PVar "far2")) () (EApp (EVar "Stop") (EVar "far2"))) (arm (PCon "Done" (PVar "f") (PVar "pos2") (PVar "far2")) () (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "pa")) (EVar "input")) (EVar "pos2")) (EVar "far2")) (arm (PCon "Done" (PVar "a") (PVar "pos3") (PVar "far3")) () (EApp (EApp (EApp (EVar "Done") (EApp (EVar "f") (EVar "a"))) (EVar "pos3")) (EVar "far3"))) (arm (PCon "Stop" (PVar "far3")) () (EApp (EVar "Stop") (EVar "far3")))))))))))
(DImpl true "DeferredThenable" ((TyCon "ParserE")) () ((im "deferThen" ((PVar "p") (PVar "k")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Stop" (PVar "far2")) () (EApp (EVar "Stop") (EVar "far2"))) (arm (PCon "Done" (PVar "a") (PVar "pos2") (PVar "far2")) () (EApp (EApp (EApp (EApp (EVar "runP") (EApp (EVar "k") (EVar "a"))) (EVar "input")) (EVar "pos2")) (EVar "far2")))))))))
(DTypeSig true "run" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyVar "a")))))
(DFunDef false "run" ((PVar "p") (PVar "text")) (EBlock (DoLet false false (PVar "input") (EApp (EVar "toChars") (EVar "text"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (ELit (LInt 0))) (EVar "noFar")) (arm (PCon "Done" (PVar "a") (PVar "pos") (PVar "far")) () (EIf (EBinOp ">=" (EVar "pos") (EApp (EVar "arrayLength") (EVar "input"))) (EApp (EVar "Ok") (EVar "a")) (EApp (EVar "Err") (EApp (EApp (EVar "errorOf") (EVar "input")) (EApp (EApp (EVar "merge") (EVar "far")) (EApp (EApp (EApp (EVar "Far") (EVar "pos")) (EApp (EVar "Note") (ELit (LString "end of input")))) (EVar "NoNotes"))))))) (arm (PCon "Stop" (PVar "far")) () (EApp (EVar "Err") (EApp (EApp (EVar "errorOf") (EVar "input")) (EVar "far"))))))))
(DTypeSig false "errorOf" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Far") (TyCon "ParseError"))))
(DFunDef false "errorOf" ((PVar "input") (PCon "Far" (PVar "at0") (PVar "ex") (PVar "ms"))) (EBlock (DoLet false false (PVar "at") (EIf (EBinOp "<" (EVar "at0") (ELit (LInt 0))) (ELit (LInt 0)) (EVar "at0"))) (DoLet false false (PTuple (PVar "line") (PVar "column")) (EApp (EApp (EVar "lineColumn") (EVar "input")) (EVar "at"))) (DoExpr (ERecordCreate "ParseError" ((fa "offset" (EVar "at")) (fa "line" (EVar "line")) (fa "column" (EVar "column")) (fa "found" (EIf (EBinOp "<" (EVar "at") (EApp (EVar "arrayLength") (EVar "input"))) (EApp (EVar "Some") (EApp (EApp (EVar "$core.index") (EVar "input")) (EVar "at"))) (EVar "None"))) (fa "expected" (EApp (EVar "flatten") (EVar "ex"))) (fa "messages" (EApp (EVar "flatten") (EVar "ms"))))))))
(DTypeSig false "lineColumn" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lineColumn" ((PVar "input") (PVar "at")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "line") (PVar "start")) (EIf (EBinOp ">=" (EVar "i") (EVar "at")) (ETuple (EVar "line") (EBinOp "+" (EBinOp "-" (EVar "at") (EVar "start")) (ELit (LInt 1)))) (EIf (EBinOp "==" (EApp (EApp (EVar "$core.index") (EVar "input")) (EVar "i")) (ELit (LChar "\n"))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "line")) (EVar "start")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0)))))
(DTypeSig false "flatten" (TyFun (TyCon "Notes") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "flatten" ((PVar "notes")) (ELetGroup ((lgb "go" (clause ((PVar "stack") (PVar "seen") (PVar "acc")) (EMatch (EVar "stack") (arm (PList) () (EApp (EVar "reverse") (EVar "acc"))) (arm (PCons (PCon "NoNotes") (PVar "rest")) () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "acc"))) (arm (PCons (PCon "Both" (PVar "a") (PVar "b")) (PVar "rest")) () (EApp (EApp (EApp (EVar "go") (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "rest")))) (EVar "seen")) (EVar "acc"))) (arm (PCons (PCon "Note" (PVar "s")) (PVar "rest")) () (EIf (EApp (EApp (EVar "Set.has") (EVar "s")) (EVar "seen")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "acc")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "Set.insert") (EVar "s")) (EVar "seen"))) (EBinOp "::" (EVar "s") (EVar "acc"))))))))) (EApp (EApp (EApp (EVar "go") (EListLit (EVar "notes"))) (EVar "Set.empty")) (EListLit))))
(DTypeSig true "satisfy" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyApp (TyCon "Parser") (TyCon "Char"))))
(DFunDef false "satisfy" ((PVar "pred")) (EApp (EVar "ParserE") (EApp (EApp (EVar "satisfyStep") (EVar "NoNotes")) (EVar "pred"))))
(DTypeSig false "satisfyStep" (TyFun (TyCon "Notes") (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyApp (TyCon "Step") (TyCon "Char"))))))))
(DFunDef false "satisfyStep" ((PVar "name") (PVar "pred") (PVar "input") (PVar "pos") (PVar "far")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "pos") (EApp (EVar "arrayLength") (EVar "input"))) (EApp (EVar "pred") (EApp (EApp (EVar "$core.index") (EVar "input")) (EVar "pos")))) (EApp (EApp (EApp (EVar "Done") (EApp (EApp (EVar "$core.index") (EVar "input")) (EVar "pos"))) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "far")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "failAt") (EVar "pos")) (EVar "name")) (EVar "far")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "char" (TyFun (TyCon "Char") (TyApp (TyCon "Parser") (TyCon "Char"))))
(DFunDef false "char" ((PVar "c")) (EApp (EVar "ParserE") (EApp (EApp (EVar "satisfyStep") (EApp (EVar "Note") (EApp (EVar "debug") (EVar "c")))) (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "c"))))))
(DTypeSig true "anyChar" (TyApp (TyCon "Parser") (TyCon "Char")))
(DFunDef false "anyChar" () (EApp (EVar "ParserE") (EApp (EApp (EVar "satisfyStep") (EVar "NoNotes")) (ELam (PWild) (EVar "True")))))
(DTypeSig true "digit" (TyApp (TyCon "Parser") (TyCon "Char")))
(DFunDef false "digit" () (EApp (EVar "ParserE") (EApp (EApp (EVar "satisfyStep") (EApp (EVar "Note") (ELit (LString "digit")))) (EVar "Char.isDigit"))))
(DTypeSig true "string" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "string" ((PVar "s")) (EApp (EVar "ParserE") (EApp (EApp (EApp (EVar "stringStep") (EVar "s")) (EApp (EVar "Note") (EApp (EVar "debug") (EVar "s")))) (EApp (EVar "toChars") (EVar "s")))))
(DTypeSig false "stringStep" (TyFun (TyCon "String") (TyFun (TyCon "Notes") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyApp (TyCon "Step") (TyCon "String")))))))))
(DFunDef false "stringStep" ((PVar "s") (PVar "name") (PVar "want") (PVar "input") (PVar "pos") (PVar "far")) (EIf (EApp (EApp (EApp (EVar "matchesAt") (EVar "want")) (EVar "input")) (EVar "pos")) (EApp (EApp (EApp (EVar "Done") (EVar "s")) (EBinOp "+" (EVar "pos") (EApp (EVar "arrayLength") (EVar "want")))) (EVar "far")) (EApp (EApp (EApp (EVar "failAt") (EVar "pos")) (EVar "name")) (EVar "far"))))
(DTypeSig false "matchesAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "matchesAt" ((PVar "want") (PVar "input") (PVar "pos")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EBinOp "||" (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "want"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "$core.index") (EVar "input")) (EBinOp "+" (EVar "pos") (EVar "i"))) (EApp (EApp (EVar "$core.index") (EVar "want")) (EVar "i"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EBinOp "&&" (EBinOp "<=" (EBinOp "+" (EVar "pos") (EApp (EVar "arrayLength") (EVar "want"))) (EApp (EVar "arrayLength") (EVar "input"))) (EApp (EVar "go") (ELit (LInt 0))))))
(DTypeSig true "takeWhile" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "takeWhile" ((PVar "pred")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EBlock (DoLet false false (PVar "stop") (EApp (EApp (EApp (EVar "scanWhile") (EVar "pred")) (EVar "input")) (EVar "pos"))) (DoExpr (EApp (EApp (EApp (EVar "Done") (EApp (EApp (EApp (EVar "textBetween") (EVar "input")) (EVar "pos")) (EVar "stop"))) (EVar "stop")) (EVar "far")))))))
(DTypeSig true "takeWhile1" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "takeWhile1" ((PVar "pred")) (EApp (EVar "ParserE") (EApp (EVar "takeWhile1Step") (EVar "pred"))))
(DTypeSig false "takeWhile1Step" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyApp (TyCon "Step") (TyCon "String")))))))
(DFunDef false "takeWhile1Step" ((PVar "pred") (PVar "input") (PVar "pos") (PVar "far")) (EBlock (DoLet false false (PVar "stop") (EApp (EApp (EApp (EVar "scanWhile") (EVar "pred")) (EVar "input")) (EVar "pos"))) (DoExpr (EIf (EBinOp "==" (EVar "stop") (EVar "pos")) (EApp (EApp (EApp (EVar "failAt") (EVar "pos")) (EVar "NoNotes")) (EVar "far")) (EApp (EApp (EApp (EVar "Done") (EApp (EApp (EApp (EVar "textBetween") (EVar "input")) (EVar "pos")) (EVar "stop"))) (EVar "stop")) (EVar "far"))))))
(DTypeSig false "scanWhile" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "scanWhile" ((PVar "pred") (PVar "input") (PVar "pos0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "input"))) (EApp (EVar "pred") (EApp (EApp (EVar "$core.index") (EVar "input")) (EVar "i")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i"))))) (EApp (EVar "go") (EVar "pos0"))))
(DTypeSig false "textBetween" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "textBetween" ((PVar "input") (PVar "lo") (PVar "hi")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceClamped") (EVar "lo")) (EVar "hi")) (EVar "input"))))
(DTypeSig true "spaces" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "spaces" () (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EApp (EApp (EApp (EVar "Done") (ELit LUnit)) (EApp (EApp (EApp (EVar "scanWhile") (EVar "Char.isSpace")) (EVar "input")) (EVar "pos"))) (EVar "far")))))
(DTypeSig true "eof" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "eof" () (EApp (EVar "ParserE") (EVar "eofStep")))
(DTypeSig false "eofStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyApp (TyCon "Step") (TyCon "Unit"))))))
(DFunDef false "eofStep" ((PVar "input") (PVar "pos") (PVar "far")) (EIf (EBinOp ">=" (EVar "pos") (EApp (EVar "arrayLength") (EVar "input"))) (EApp (EApp (EApp (EVar "Done") (ELit LUnit)) (EVar "pos")) (EVar "far")) (EApp (EApp (EApp (EVar "failAt") (EVar "pos")) (EApp (EVar "Note") (ELit (LString "end of input")))) (EVar "far"))))
(DTypeSig true "failWith" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyVar "a"))))
(DFunDef false "failWith" ((PVar "msg")) (EApp (EVar "ParserE") (ELam (PWild (PVar "pos") (PVar "far")) (EApp (EVar "Stop") (EApp (EApp (EVar "merge") (EVar "far")) (EApp (EApp (EApp (EVar "Far") (EVar "pos")) (EVar "NoNotes")) (EApp (EVar "Note") (EVar "msg"))))))))
(DTypeSig true "orElse" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyVar "a")))))
(DFunDef false "orElse" ((PVar "p") (PVar "q")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Done" (PVar "a") (PVar "pos2") (PVar "far2")) () (EApp (EApp (EApp (EVar "Done") (EVar "a")) (EVar "pos2")) (EVar "far2"))) (arm (PCon "Stop" (PVar "far2")) () (EApp (EApp (EApp (EApp (EVar "runP") (EVar "q")) (EVar "input")) (EVar "pos")) (EVar "far2")))))))
(DTypeSig true "choice" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parser") (TyVar "a"))) (TyApp (TyCon "Parser") (TyVar "a"))))
(DFunDef false "choice" ((PVar "ps")) (EApp (EVar "ParserE") (EApp (EVar "choiceStep") (EVar "ps"))))
(DTypeSig false "choiceStep" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parser") (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyApp (TyCon "Step") (TyVar "a")))))))
(DFunDef false "choiceStep" ((PVar "ps0") (PVar "input") (PVar "pos") (PVar "far0")) (ELetGroup ((lgb "go" (clause ((PVar "ps") (PVar "far")) (EMatch (EVar "ps") (arm (PList) () (EApp (EApp (EApp (EVar "failAt") (EVar "pos")) (EVar "NoNotes")) (EVar "far"))) (arm (PCons (PVar "q") (PVar "rest")) () (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "q")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Done" (PVar "a") (PVar "pos2") (PVar "far2")) () (EApp (EApp (EApp (EVar "Done") (EVar "a")) (EVar "pos2")) (EVar "far2"))) (arm (PCon "Stop" (PVar "far2")) () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "far2"))))))))) (EApp (EApp (EVar "go") (EVar "ps0")) (EVar "far0"))))
(DTypeSig true "optional" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "optional" ((PVar "p")) (EApp (EApp (EVar "orElse") (EApp (EApp (EVar "deferMap") (EVar "Some")) (EVar "p"))) (EApp (EVar "deferPure") (EVar "None"))))
(DTypeSig true "many" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "many" ((PVar "p")) (EApp (EVar "ParserE") (EApp (EVar "manyStep") (EVar "p"))))
(DTypeSig false "manyStep" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyApp (TyCon "Step") (TyApp (TyCon "List") (TyVar "a"))))))))
(DFunDef false "manyStep" ((PVar "p") (PVar "input") (PVar "pos0") (PVar "far0")) (ELetGroup ((lgb "go" (clause ((PVar "pos") (PVar "far") (PVar "acc")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Stop" (PVar "far2")) () (EApp (EApp (EApp (EVar "Done") (EApp (EVar "reverse") (EVar "acc"))) (EVar "pos")) (EVar "far2"))) (arm (PCon "Done" (PVar "a") (PVar "pos2") (PVar "far2")) () (EIf (EBinOp "==" (EVar "pos2") (EVar "pos")) (EApp (EApp (EApp (EVar "Done") (EApp (EVar "reverse") (EVar "acc"))) (EVar "pos")) (EVar "far2")) (EApp (EApp (EApp (EVar "go") (EVar "pos2")) (EVar "far2")) (EBinOp "::" (EVar "a") (EVar "acc"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "pos0")) (EVar "far0")) (EListLit))))
(DTypeSig true "some" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "some" ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "p")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "p"))) (ELam ((PVar "xs")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "x") (EVar "xs"))))))))
(DTypeSig true "sepBy" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyApp (TyCon "Parser") (TyVar "s")) (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "sepBy" ((PVar "p") (PVar "sep")) (EApp (EApp (EVar "orElse") (EApp (EApp (EVar "sepBy1") (EVar "p")) (EVar "sep"))) (EApp (EVar "deferPure") (EListLit))))
(DTypeSig true "sepBy1" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyApp (TyCon "Parser") (TyVar "s")) (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "sepBy1" ((PVar "p") (PVar "sep")) (EApp (EApp (EVar "$core.deferThen") (EVar "p")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EApp (EApp (EVar "$core.deferThen") (EVar "sep")) (ELam (PWild) (EVar "p"))))) (ELam ((PVar "xs")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "x") (EVar "xs"))))))))
(DTypeSig true "between" (TyFun (TyApp (TyCon "Parser") (TyVar "open")) (TyFun (TyApp (TyCon "Parser") (TyVar "close")) (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyVar "a"))))))
(DFunDef false "between" ((PVar "open") (PVar "close") (PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "open")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "p")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "close")) (ELam (PWild) (EApp (EVar "deferPure") (EVar "x")))))))))
(DTypeSig true "chain" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyApp (TyCon "Parser") (TyFun (TyVar "a") (TyFun (TyVar "a") (TyVar "a")))) (TyApp (TyCon "Parser") (TyVar "a")))))
(DFunDef false "chain" ((PVar "p") (PVar "op")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Stop" (PVar "far2")) () (EApp (EVar "Stop") (EVar "far2"))) (arm (PCon "Done" (PVar "x") (PVar "pos2") (PVar "far2")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "chainStep") (EVar "p")) (EVar "op")) (EVar "input")) (EVar "x")) (EVar "pos2")) (EVar "far2")))))))
(DTypeSig false "chainStep" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyApp (TyCon "Parser") (TyFun (TyVar "a") (TyFun (TyVar "a") (TyVar "a")))) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyVar "a") (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyApp (TyCon "Step") (TyVar "a")))))))))
(DFunDef false "chainStep" ((PVar "p") (PVar "op") (PVar "input") (PVar "acc0") (PVar "pos0") (PVar "far0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "op")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Stop" (PVar "far2")) () (EApp (EApp (EApp (EVar "Done") (EVar "acc")) (EVar "pos")) (EVar "far2"))) (arm (PCon "Done" (PVar "f") (PVar "pos2") (PVar "far2")) () (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos2")) (EVar "far2")) (arm (PCon "Stop" (PVar "far3")) () (EApp (EVar "Stop") (EVar "far3"))) (arm (PCon "Done" (PVar "y") (PVar "pos3") (PVar "far3")) () (EIf (EBinOp "==" (EVar "pos3") (EVar "pos")) (EApp (EApp (EApp (EVar "Done") (EApp (EApp (EVar "f") (EVar "acc")) (EVar "y"))) (EVar "pos3")) (EVar "far3")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "f") (EVar "acc")) (EVar "y"))) (EVar "pos3")) (EVar "far3")))))))))) (EApp (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "pos0")) (EVar "far0"))))
(DTypeSig true "lookAhead" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyVar "a"))))
(DFunDef false "lookAhead" ((PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Done" (PVar "a") PWild PWild) () (EApp (EApp (EApp (EVar "Done") (EVar "a")) (EVar "pos")) (EVar "far"))) (arm (PCon "Stop" (PVar "far2")) () (EApp (EVar "Stop") (EVar "far2")))))))
(DTypeSig true "notFollowedBy" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "notFollowedBy" ((PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Done" PWild PWild PWild) () (EApp (EApp (EApp (EVar "failAt") (EVar "pos")) (EVar "NoNotes")) (EVar "far"))) (arm (PCon "Stop" PWild) () (EApp (EApp (EApp (EVar "Done") (ELit LUnit)) (EVar "pos")) (EVar "far")))))))
(DTypeSig true "capture" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "capture" ((PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Done" PWild (PVar "pos2") (PVar "far2")) () (EApp (EApp (EApp (EVar "Done") (EApp (EApp (EApp (EVar "textBetween") (EVar "input")) (EVar "pos")) (EVar "pos2"))) (EVar "pos2")) (EVar "far2"))) (arm (PCon "Stop" (PVar "far2")) () (EApp (EVar "Stop") (EVar "far2")))))))
(DTypeSig true "label" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyVar "a")))))
(DFunDef false "label" ((PVar "name") (PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "noFar")) (arm (PCon "Done" (PVar "a") (PVar "pos2") (PVar "inner")) () (EApp (EApp (EApp (EVar "Done") (EVar "a")) (EVar "pos2")) (EApp (EApp (EVar "merge") (EVar "far")) (EApp (EApp (EApp (EVar "relabel") (EVar "name")) (EVar "pos")) (EVar "inner"))))) (arm (PCon "Stop" (PVar "inner")) () (EApp (EVar "Stop") (EApp (EApp (EVar "merge") (EVar "far")) (EApp (EApp (EApp (EVar "relabel") (EVar "name")) (EVar "pos")) (EVar "inner")))))))))
(DTypeSig false "relabel" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyCon "Far")))))
(DFunDef false "relabel" ((PVar "name") (PVar "pos") (PAs "inner" (PCon "Far" (PVar "at") PWild (PVar "ms")))) (EIf (EBinOp "==" (EVar "at") (EVar "pos")) (EApp (EApp (EApp (EVar "Far") (EVar "at")) (EApp (EVar "Note") (EVar "name"))) (EVar "ms")) (EVar "inner")))
(DTypeSig true "attempt" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyVar "a"))))
(DFunDef false "attempt" ((PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "noFar")) (arm (PCon "Done" (PVar "a") (PVar "pos2") (PVar "inner")) () (EApp (EApp (EApp (EVar "Done") (EVar "a")) (EVar "pos2")) (EApp (EApp (EVar "merge") (EVar "far")) (EVar "inner")))) (arm (PCon "Stop" (PCon "Far" PWild (PVar "ex") (PVar "ms"))) () (EApp (EVar "Stop") (EApp (EApp (EVar "merge") (EVar "far")) (EApp (EApp (EApp (EVar "Far") (EVar "pos")) (EVar "ex")) (EVar "ms")))))))))
(DTypeSig true "recursive" (TyFun (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyVar "a"))) (TyApp (TyCon "Parser") (TyVar "a"))))
(DFunDef false "recursive" ((PVar "f")) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EApp (EVar "failWith") (ELit (LString "recursive: the parser ran before it was built"))))) (DoLet false false (PVar "self") (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EApp (EApp (EApp (EApp (EVar "runP") (EFieldAccess (EVar "cell") "value")) (EVar "input")) (EVar "pos")) (EVar "far"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "f") (EVar "self")))) (DoExpr (EVar "self"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "sliceClamped" false))))
(DUse false (UseAlias ("char") "Char"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseAlias ("set") "Set"))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "toChars" false))))
(DData Public "ParseError" () ((variant "ParseError" (ConNamed (field "offset" (TyCon "Int")) (field "line" (TyCon "Int")) (field "column" (TyCon "Int")) (field "found" (TyApp (TyCon "Option") (TyCon "Char"))) (field "expected" (TyApp (TyCon "List") (TyCon "String"))) (field "messages" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "ParseError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ParseError" ((rf "offset" (PVar "$der$a0")) (rf "line" (PVar "$der$a1")) (rf "column" (PVar "$der$a2")) (rf "found" (PVar "$der$a3")) (rf "expected" (PVar "$der$a4")) (rf "messages" (PVar "$der$a5"))) false) (PRec "ParseError" ((rf "offset" (PVar "$der$b0")) (rf "line" (PVar "$der$b1")) (rf "column" (PVar "$der$b2")) (rf "found" (PVar "$der$b3")) (rf "expected" (PVar "$der$b4")) (rf "messages" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "ParseError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "ParseError" ((rf "offset" (PVar "$der$a0")) (rf "line" (PVar "$der$a1")) (rf "column" (PVar "$der$a2")) (rf "found" (PVar "$der$a3")) (rf "expected" (PVar "$der$a4")) (rf "messages" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ParseError {")) (ELit (LString " offset = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", line = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", column = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", found = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", expected = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", messages = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
(DImpl true "Display" ((TyCon "ParseError")) () ((im "display" ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "line"))) (ELit (LString ", column "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "column"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "reason") (EVar "e")))) (ELit (LString ""))))))
(DTypeSig false "reason" (TyFun (TyCon "ParseError") (TyCon "String")))
(DFunDef false "reason" ((PVar "e")) (EMatch (EFieldAccess (EVar "e") "messages") (arm (PList) () (EBinOp "++" (EApp (EVar "unexpected") (EFieldAccess (EVar "e") "found")) (EApp (EVar "expectedText") (EFieldAccess (EVar "e") "expected")))) (arm (PVar "ms") () (EApp (EApp (EVar "join") (ELit (LString "; "))) (EVar "ms")))))
(DTypeSig false "unexpected" (TyFun (TyApp (TyCon "Option") (TyCon "Char")) (TyCon "String")))
(DFunDef false "unexpected" ((PCon "None")) (ELit (LString "unexpected end of input")))
(DFunDef false "unexpected" ((PCon "Some" (PVar "c"))) (EBinOp "++" (EBinOp "++" (ELit (LString "unexpected ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "c")))) (ELit (LString ""))))
(DTypeSig false "expectedText" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "expectedText" ((PList)) (ELit (LString "")))
(DFunDef false "expectedText" ((PVar "names")) (EBinOp "++" (ELit (LString ", expected ")) (EApp (EVar "orList") (EVar "names"))))
(DTypeSig false "orList" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "orList" ((PList)) (ELit (LString "")))
(DFunDef false "orList" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "orList" ((PList (PVar "x") (PVar "y"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " or "))) (EApp (EVar "$core.display") (EVar "y"))) (ELit (LString ""))))
(DFunDef false "orList" ((PCons (PVar "x") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "orList") (EVar "rest")))) (ELit (LString ""))))
(DData Private "Notes" () ((variant "NoNotes" (ConPos)) (variant "Note" (ConPos (TyCon "String"))) (variant "Both" (ConPos (TyCon "Notes") (TyCon "Notes")))) ())
(DTypeSig false "both" (TyFun (TyCon "Notes") (TyFun (TyCon "Notes") (TyCon "Notes"))))
(DFunDef false "both" ((PCon "NoNotes") (PVar "b")) (EVar "b"))
(DFunDef false "both" ((PVar "a") (PCon "NoNotes")) (EVar "a"))
(DFunDef false "both" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "Both") (EVar "a")) (EVar "b")))
(DData Private "Far" () ((variant "Far" (ConPos (TyCon "Int") (TyCon "Notes") (TyCon "Notes")))) ())
(DTypeSig false "noFar" (TyCon "Far"))
(DFunDef false "noFar" () (EApp (EApp (EApp (EVar "Far") (EUnOp "-" (ELit (LInt 1)))) (EVar "NoNotes")) (EVar "NoNotes")))
(DTypeSig false "merge" (TyFun (TyCon "Far") (TyFun (TyCon "Far") (TyCon "Far"))))
(DFunDef false "merge" ((PAs "older" (PCon "Far" (PVar "at1") (PVar "ex1") (PVar "ms1"))) (PAs "newer" (PCon "Far" (PVar "at2") (PVar "ex2") (PVar "ms2")))) (EIf (EBinOp ">" (EVar "at2") (EVar "at1")) (EVar "newer") (EIf (EBinOp "<" (EVar "at2") (EVar "at1")) (EVar "older") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "Far") (EVar "at1")) (EApp (EApp (EVar "both") (EVar "ex1")) (EVar "ex2"))) (EApp (EApp (EVar "both") (EVar "ms1")) (EVar "ms2"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "failAt" (TyFun (TyCon "Int") (TyFun (TyCon "Notes") (TyFun (TyCon "Far") (TyApp (TyCon "Step") (TyVar "a"))))))
(DFunDef false "failAt" ((PVar "pos") (PVar "ex") (PVar "far")) (EApp (EVar "Stop") (EApp (EApp (EVar "merge") (EVar "far")) (EApp (EApp (EApp (EVar "Far") (EVar "pos")) (EVar "ex")) (EVar "NoNotes")))))
(DData Private "Step" ("a") ((variant "Done" (ConPos (TyVar "a") (TyCon "Int") (TyCon "Far"))) (variant "Stop" (ConPos (TyCon "Far")))) ())
(DData Abstract "ParserE" ("e" "a") ((variant "ParserE" (ConPos (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "a"))))))))) ())
(DTypeAlias true "Parser" ("a") (TyApp (TyApp (TyCon "ParserE") (TyRow () None)) (TyVar "a")))
(DTypeSig false "runP" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "a"))))))))
(DFunDef false "runP" ((PCon "ParserE" (PVar "f")) (PVar "input") (PVar "pos") (PVar "far")) (EApp (EApp (EApp (EVar "f") (EVar "input")) (EVar "pos")) (EVar "far")))
(DImpl true "DeferredMappable" ((TyCon "ParserE")) () ((im "deferMap" ((PVar "g") (PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Done" (PVar "a") (PVar "pos2") (PVar "far2")) () (EApp (EApp (EApp (EVar "Done") (EApp (EVar "g") (EVar "a"))) (EVar "pos2")) (EVar "far2"))) (arm (PCon "Stop" (PVar "far2")) () (EApp (EVar "Stop") (EVar "far2")))))))))
(DImpl true "DeferredApplicative" ((TyCon "ParserE")) () ((im "deferPure" ((PVar "a")) (EApp (EVar "ParserE") (ELam (PWild (PVar "pos") (PVar "far")) (EApp (EApp (EApp (EVar "Done") (EVar "a")) (EVar "pos")) (EVar "far"))))) (im "deferAp" ((PVar "pf") (PVar "pa")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "pf")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Stop" (PVar "far2")) () (EApp (EVar "Stop") (EVar "far2"))) (arm (PCon "Done" (PVar "f") (PVar "pos2") (PVar "far2")) () (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "pa")) (EVar "input")) (EVar "pos2")) (EVar "far2")) (arm (PCon "Done" (PVar "a") (PVar "pos3") (PVar "far3")) () (EApp (EApp (EApp (EVar "Done") (EApp (EVar "f") (EVar "a"))) (EVar "pos3")) (EVar "far3"))) (arm (PCon "Stop" (PVar "far3")) () (EApp (EVar "Stop") (EVar "far3")))))))))))
(DImpl true "DeferredThenable" ((TyCon "ParserE")) () ((im "deferThen" ((PVar "p") (PVar "k")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Stop" (PVar "far2")) () (EApp (EVar "Stop") (EVar "far2"))) (arm (PCon "Done" (PVar "a") (PVar "pos2") (PVar "far2")) () (EApp (EApp (EApp (EApp (EVar "runP") (EApp (EVar "k") (EVar "a"))) (EVar "input")) (EVar "pos2")) (EVar "far2")))))))))
(DTypeSig true "run" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyVar "a")))))
(DFunDef false "run" ((PVar "p") (PVar "text")) (EBlock (DoLet false false (PVar "input") (EApp (EVar "toChars") (EVar "text"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (ELit (LInt 0))) (EVar "noFar")) (arm (PCon "Done" (PVar "a") (PVar "pos") (PVar "far")) () (EIf (EBinOp ">=" (EVar "pos") (EApp (EVar "arrayLength") (EVar "input"))) (EApp (EVar "Ok") (EVar "a")) (EApp (EVar "Err") (EApp (EApp (EVar "errorOf") (EVar "input")) (EApp (EApp (EVar "merge") (EVar "far")) (EApp (EApp (EApp (EVar "Far") (EVar "pos")) (EApp (EVar "Note") (ELit (LString "end of input")))) (EVar "NoNotes"))))))) (arm (PCon "Stop" (PVar "far")) () (EApp (EVar "Err") (EApp (EApp (EVar "errorOf") (EVar "input")) (EVar "far"))))))))
(DTypeSig false "errorOf" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Far") (TyCon "ParseError"))))
(DFunDef false "errorOf" ((PVar "input") (PCon "Far" (PVar "at0") (PVar "ex") (PVar "ms"))) (EBlock (DoLet false false (PVar "at") (EIf (EBinOp "<" (EVar "at0") (ELit (LInt 0))) (ELit (LInt 0)) (EVar "at0"))) (DoLet false false (PTuple (PVar "line") (PVar "column")) (EApp (EApp (EVar "lineColumn") (EVar "input")) (EVar "at"))) (DoExpr (ERecordCreate "ParseError" ((fa "offset" (EVar "at")) (fa "line" (EVar "line")) (fa "column" (EVar "column")) (fa "found" (EIf (EBinOp "<" (EVar "at") (EApp (EVar "arrayLength") (EVar "input"))) (EApp (EVar "Some") (EApp (EApp (EVar "$core.index") (EVar "input")) (EVar "at"))) (EVar "None"))) (fa "expected" (EApp (EVar "flatten") (EVar "ex"))) (fa "messages" (EApp (EVar "flatten") (EVar "ms"))))))))
(DTypeSig false "lineColumn" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lineColumn" ((PVar "input") (PVar "at")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "line") (PVar "start")) (EIf (EBinOp ">=" (EVar "i") (EVar "at")) (ETuple (EVar "line") (EBinOp "+" (EBinOp "-" (EVar "at") (EVar "start")) (ELit (LInt 1)))) (EIf (EBinOp "==" (EApp (EApp (EVar "$core.index") (EVar "input")) (EVar "i")) (ELit (LChar "\n"))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "line")) (EVar "start")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0)))))
(DTypeSig false "flatten" (TyFun (TyCon "Notes") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "flatten" ((PVar "notes")) (ELetGroup ((lgb "go" (clause ((PVar "stack") (PVar "seen") (PVar "acc")) (EMatch (EVar "stack") (arm (PList) () (EApp (EVar "reverse") (EVar "acc"))) (arm (PCons (PCon "NoNotes") (PVar "rest")) () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "acc"))) (arm (PCons (PCon "Both" (PVar "a") (PVar "b")) (PVar "rest")) () (EApp (EApp (EApp (EVar "go") (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "rest")))) (EVar "seen")) (EVar "acc"))) (arm (PCons (PCon "Note" (PVar "s")) (PVar "rest")) () (EIf (EApp (EApp (EVar "Set.has") (EVar "s")) (EVar "seen")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "acc")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "Set.insert") (EVar "s")) (EVar "seen"))) (EBinOp "::" (EVar "s") (EVar "acc"))))))))) (EApp (EApp (EApp (EVar "go") (EListLit (EVar "notes"))) (EVar "Set.empty")) (EListLit))))
(DTypeSig true "satisfy" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyApp (TyCon "Parser") (TyCon "Char"))))
(DFunDef false "satisfy" ((PVar "pred")) (EApp (EVar "ParserE") (EApp (EApp (EVar "satisfyStep") (EVar "NoNotes")) (EVar "pred"))))
(DTypeSig false "satisfyStep" (TyFun (TyCon "Notes") (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyApp (TyCon "Step") (TyCon "Char"))))))))
(DFunDef false "satisfyStep" ((PVar "name") (PVar "pred") (PVar "input") (PVar "pos") (PVar "far")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "pos") (EApp (EVar "arrayLength") (EVar "input"))) (EApp (EVar "pred") (EApp (EApp (EVar "$core.index") (EVar "input")) (EVar "pos")))) (EApp (EApp (EApp (EVar "Done") (EApp (EApp (EVar "$core.index") (EVar "input")) (EVar "pos"))) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "far")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "failAt") (EVar "pos")) (EVar "name")) (EVar "far")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "char" (TyFun (TyCon "Char") (TyApp (TyCon "Parser") (TyCon "Char"))))
(DFunDef false "char" ((PVar "c")) (EApp (EVar "ParserE") (EApp (EApp (EVar "satisfyStep") (EApp (EVar "Note") (EApp (EMethodRef "debug") (EVar "c")))) (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "c"))))))
(DTypeSig true "anyChar" (TyApp (TyCon "Parser") (TyCon "Char")))
(DFunDef false "anyChar" () (EApp (EVar "ParserE") (EApp (EApp (EVar "satisfyStep") (EVar "NoNotes")) (ELam (PWild) (EVar "True")))))
(DTypeSig true "digit" (TyApp (TyCon "Parser") (TyCon "Char")))
(DFunDef false "digit" () (EApp (EVar "ParserE") (EApp (EApp (EVar "satisfyStep") (EApp (EVar "Note") (ELit (LString "digit")))) (EVar "Char.isDigit"))))
(DTypeSig true "string" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "string" ((PVar "s")) (EApp (EVar "ParserE") (EApp (EApp (EApp (EVar "stringStep") (EVar "s")) (EApp (EVar "Note") (EApp (EMethodRef "debug") (EVar "s")))) (EApp (EVar "toChars") (EVar "s")))))
(DTypeSig false "stringStep" (TyFun (TyCon "String") (TyFun (TyCon "Notes") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyApp (TyCon "Step") (TyCon "String")))))))))
(DFunDef false "stringStep" ((PVar "s") (PVar "name") (PVar "want") (PVar "input") (PVar "pos") (PVar "far")) (EIf (EApp (EApp (EApp (EVar "matchesAt") (EVar "want")) (EVar "input")) (EVar "pos")) (EApp (EApp (EApp (EVar "Done") (EVar "s")) (EBinOp "+" (EVar "pos") (EApp (EVar "arrayLength") (EVar "want")))) (EVar "far")) (EApp (EApp (EApp (EVar "failAt") (EVar "pos")) (EVar "name")) (EVar "far"))))
(DTypeSig false "matchesAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "matchesAt" ((PVar "want") (PVar "input") (PVar "pos")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EBinOp "||" (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "want"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "$core.index") (EVar "input")) (EBinOp "+" (EVar "pos") (EVar "i"))) (EApp (EApp (EVar "$core.index") (EVar "want")) (EVar "i"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EBinOp "&&" (EBinOp "<=" (EBinOp "+" (EVar "pos") (EApp (EVar "arrayLength") (EVar "want"))) (EApp (EVar "arrayLength") (EVar "input"))) (EApp (EVar "go") (ELit (LInt 0))))))
(DTypeSig true "takeWhile" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "takeWhile" ((PVar "pred")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EBlock (DoLet false false (PVar "stop") (EApp (EApp (EApp (EVar "scanWhile") (EVar "pred")) (EVar "input")) (EVar "pos"))) (DoExpr (EApp (EApp (EApp (EVar "Done") (EApp (EApp (EApp (EVar "textBetween") (EVar "input")) (EVar "pos")) (EVar "stop"))) (EVar "stop")) (EVar "far")))))))
(DTypeSig true "takeWhile1" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "takeWhile1" ((PVar "pred")) (EApp (EVar "ParserE") (EApp (EVar "takeWhile1Step") (EVar "pred"))))
(DTypeSig false "takeWhile1Step" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyApp (TyCon "Step") (TyCon "String")))))))
(DFunDef false "takeWhile1Step" ((PVar "pred") (PVar "input") (PVar "pos") (PVar "far")) (EBlock (DoLet false false (PVar "stop") (EApp (EApp (EApp (EVar "scanWhile") (EVar "pred")) (EVar "input")) (EVar "pos"))) (DoExpr (EIf (EBinOp "==" (EVar "stop") (EVar "pos")) (EApp (EApp (EApp (EVar "failAt") (EVar "pos")) (EVar "NoNotes")) (EVar "far")) (EApp (EApp (EApp (EVar "Done") (EApp (EApp (EApp (EVar "textBetween") (EVar "input")) (EVar "pos")) (EVar "stop"))) (EVar "stop")) (EVar "far"))))))
(DTypeSig false "scanWhile" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "scanWhile" ((PVar "pred") (PVar "input") (PVar "pos0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "input"))) (EApp (EVar "pred") (EApp (EApp (EVar "$core.index") (EVar "input")) (EVar "i")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i"))))) (EApp (EVar "go") (EVar "pos0"))))
(DTypeSig false "textBetween" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "textBetween" ((PVar "input") (PVar "lo") (PVar "hi")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceClamped") (EVar "lo")) (EVar "hi")) (EVar "input"))))
(DTypeSig true "spaces" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "spaces" () (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EApp (EApp (EApp (EVar "Done") (ELit LUnit)) (EApp (EApp (EApp (EVar "scanWhile") (EVar "Char.isSpace")) (EVar "input")) (EVar "pos"))) (EVar "far")))))
(DTypeSig true "eof" (TyApp (TyCon "Parser") (TyCon "Unit")))
(DFunDef false "eof" () (EApp (EVar "ParserE") (EVar "eofStep")))
(DTypeSig false "eofStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyApp (TyCon "Step") (TyCon "Unit"))))))
(DFunDef false "eofStep" ((PVar "input") (PVar "pos") (PVar "far")) (EIf (EBinOp ">=" (EVar "pos") (EApp (EVar "arrayLength") (EVar "input"))) (EApp (EApp (EApp (EVar "Done") (ELit LUnit)) (EVar "pos")) (EVar "far")) (EApp (EApp (EApp (EVar "failAt") (EVar "pos")) (EApp (EVar "Note") (ELit (LString "end of input")))) (EVar "far"))))
(DTypeSig true "failWith" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyVar "a"))))
(DFunDef false "failWith" ((PVar "msg")) (EApp (EVar "ParserE") (ELam (PWild (PVar "pos") (PVar "far")) (EApp (EVar "Stop") (EApp (EApp (EVar "merge") (EVar "far")) (EApp (EApp (EApp (EVar "Far") (EVar "pos")) (EVar "NoNotes")) (EApp (EVar "Note") (EVar "msg"))))))))
(DTypeSig true "orElse#shadow" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyVar "a")))))
(DFunDef false "orElse#shadow" ((PVar "p") (PVar "q")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Done" (PVar "a") (PVar "pos2") (PVar "far2")) () (EApp (EApp (EApp (EVar "Done") (EVar "a")) (EVar "pos2")) (EVar "far2"))) (arm (PCon "Stop" (PVar "far2")) () (EApp (EApp (EApp (EApp (EVar "runP") (EVar "q")) (EVar "input")) (EVar "pos")) (EVar "far2")))))))
(DTypeSig true "choice" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parser") (TyVar "a"))) (TyApp (TyCon "Parser") (TyVar "a"))))
(DFunDef false "choice" ((PVar "ps")) (EApp (EVar "ParserE") (EApp (EVar "choiceStep") (EVar "ps"))))
(DTypeSig false "choiceStep" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parser") (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyApp (TyCon "Step") (TyVar "a")))))))
(DFunDef false "choiceStep" ((PVar "ps0") (PVar "input") (PVar "pos") (PVar "far0")) (ELetGroup ((lgb "go" (clause ((PVar "ps") (PVar "far")) (EMatch (EVar "ps") (arm (PList) () (EApp (EApp (EApp (EVar "failAt") (EVar "pos")) (EVar "NoNotes")) (EVar "far"))) (arm (PCons (PVar "q") (PVar "rest")) () (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "q")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Done" (PVar "a") (PVar "pos2") (PVar "far2")) () (EApp (EApp (EApp (EVar "Done") (EVar "a")) (EVar "pos2")) (EVar "far2"))) (arm (PCon "Stop" (PVar "far2")) () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "far2"))))))))) (EApp (EApp (EVar "go") (EVar "ps0")) (EVar "far0"))))
(DTypeSig true "optional" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "optional" ((PVar "p")) (EApp (EApp (EVar "orElse#shadow") (EApp (EApp (EMethodRef "deferMap") (EVar "Some")) (EVar "p"))) (EApp (EMethodRef "deferPure") (EVar "None"))))
(DTypeSig true "many" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "many" ((PVar "p")) (EApp (EVar "ParserE") (EApp (EVar "manyStep") (EVar "p"))))
(DTypeSig false "manyStep" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyApp (TyCon "Step") (TyApp (TyCon "List") (TyVar "a"))))))))
(DFunDef false "manyStep" ((PVar "p") (PVar "input") (PVar "pos0") (PVar "far0")) (ELetGroup ((lgb "go" (clause ((PVar "pos") (PVar "far") (PVar "acc")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Stop" (PVar "far2")) () (EApp (EApp (EApp (EVar "Done") (EApp (EVar "reverse") (EVar "acc"))) (EVar "pos")) (EVar "far2"))) (arm (PCon "Done" (PVar "a") (PVar "pos2") (PVar "far2")) () (EIf (EBinOp "==" (EVar "pos2") (EVar "pos")) (EApp (EApp (EApp (EVar "Done") (EApp (EVar "reverse") (EVar "acc"))) (EVar "pos")) (EVar "far2")) (EApp (EApp (EApp (EVar "go") (EVar "pos2")) (EVar "far2")) (EBinOp "::" (EVar "a") (EVar "acc"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "pos0")) (EVar "far0")) (EListLit))))
(DTypeSig true "some" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "some" ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "p")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "p"))) (ELam ((PVar "xs")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "x") (EVar "xs"))))))))
(DTypeSig true "sepBy" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyApp (TyCon "Parser") (TyVar "s")) (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "sepBy" ((PVar "p") (PVar "sep")) (EApp (EApp (EVar "orElse#shadow") (EApp (EApp (EVar "sepBy1") (EVar "p")) (EVar "sep"))) (EApp (EMethodRef "deferPure") (EListLit))))
(DTypeSig true "sepBy1" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyApp (TyCon "Parser") (TyVar "s")) (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "sepBy1" ((PVar "p") (PVar "sep")) (EApp (EApp (EVar "$core.deferThen") (EVar "p")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EApp (EApp (EVar "$core.deferThen") (EVar "sep")) (ELam (PWild) (EVar "p"))))) (ELam ((PVar "xs")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "x") (EVar "xs"))))))))
(DTypeSig true "between" (TyFun (TyApp (TyCon "Parser") (TyVar "open")) (TyFun (TyApp (TyCon "Parser") (TyVar "close")) (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyVar "a"))))))
(DFunDef false "between" ((PVar "open") (PVar "close") (PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "open")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "p")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "close")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "x")))))))))
(DTypeSig true "chain" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyApp (TyCon "Parser") (TyFun (TyVar "a") (TyFun (TyVar "a") (TyVar "a")))) (TyApp (TyCon "Parser") (TyVar "a")))))
(DFunDef false "chain" ((PVar "p") (PVar "op")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Stop" (PVar "far2")) () (EApp (EVar "Stop") (EVar "far2"))) (arm (PCon "Done" (PVar "x") (PVar "pos2") (PVar "far2")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "chainStep") (EVar "p")) (EVar "op")) (EVar "input")) (EVar "x")) (EVar "pos2")) (EVar "far2")))))))
(DTypeSig false "chainStep" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyApp (TyCon "Parser") (TyFun (TyVar "a") (TyFun (TyVar "a") (TyVar "a")))) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyVar "a") (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyApp (TyCon "Step") (TyVar "a")))))))))
(DFunDef false "chainStep" ((PVar "p") (PVar "op") (PVar "input") (PVar "acc0") (PVar "pos0") (PVar "far0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "op")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Stop" (PVar "far2")) () (EApp (EApp (EApp (EVar "Done") (EVar "acc")) (EVar "pos")) (EVar "far2"))) (arm (PCon "Done" (PVar "f") (PVar "pos2") (PVar "far2")) () (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos2")) (EVar "far2")) (arm (PCon "Stop" (PVar "far3")) () (EApp (EVar "Stop") (EVar "far3"))) (arm (PCon "Done" (PVar "y") (PVar "pos3") (PVar "far3")) () (EIf (EBinOp "==" (EVar "pos3") (EVar "pos")) (EApp (EApp (EApp (EVar "Done") (EApp (EApp (EVar "f") (EVar "acc")) (EVar "y"))) (EVar "pos3")) (EVar "far3")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "f") (EVar "acc")) (EVar "y"))) (EVar "pos3")) (EVar "far3")))))))))) (EApp (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "pos0")) (EVar "far0"))))
(DTypeSig true "lookAhead" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyVar "a"))))
(DFunDef false "lookAhead" ((PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Done" (PVar "a") PWild PWild) () (EApp (EApp (EApp (EVar "Done") (EVar "a")) (EVar "pos")) (EVar "far"))) (arm (PCon "Stop" (PVar "far2")) () (EApp (EVar "Stop") (EVar "far2")))))))
(DTypeSig true "notFollowedBy" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "notFollowedBy" ((PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Done" PWild PWild PWild) () (EApp (EApp (EApp (EVar "failAt") (EVar "pos")) (EVar "NoNotes")) (EVar "far"))) (arm (PCon "Stop" PWild) () (EApp (EApp (EApp (EVar "Done") (ELit LUnit)) (EVar "pos")) (EVar "far")))))))
(DTypeSig true "capture" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "capture" ((PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "far")) (arm (PCon "Done" PWild (PVar "pos2") (PVar "far2")) () (EApp (EApp (EApp (EVar "Done") (EApp (EApp (EApp (EVar "textBetween") (EVar "input")) (EVar "pos")) (EVar "pos2"))) (EVar "pos2")) (EVar "far2"))) (arm (PCon "Stop" (PVar "far2")) () (EApp (EVar "Stop") (EVar "far2")))))))
(DTypeSig true "label" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyVar "a")))))
(DFunDef false "label" ((PVar "name") (PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "noFar")) (arm (PCon "Done" (PVar "a") (PVar "pos2") (PVar "inner")) () (EApp (EApp (EApp (EVar "Done") (EVar "a")) (EVar "pos2")) (EApp (EApp (EVar "merge") (EVar "far")) (EApp (EApp (EApp (EVar "relabel") (EVar "name")) (EVar "pos")) (EVar "inner"))))) (arm (PCon "Stop" (PVar "inner")) () (EApp (EVar "Stop") (EApp (EApp (EVar "merge") (EVar "far")) (EApp (EApp (EApp (EVar "relabel") (EVar "name")) (EVar "pos")) (EVar "inner")))))))))
(DTypeSig false "relabel" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Far") (TyCon "Far")))))
(DFunDef false "relabel" ((PVar "name") (PVar "pos") (PAs "inner" (PCon "Far" (PVar "at") PWild (PVar "ms")))) (EIf (EBinOp "==" (EVar "at") (EVar "pos")) (EApp (EApp (EApp (EVar "Far") (EVar "at")) (EApp (EVar "Note") (EVar "name"))) (EVar "ms")) (EVar "inner")))
(DTypeSig true "attempt" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyVar "a"))))
(DFunDef false "attempt" ((PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EMatch (EApp (EApp (EApp (EApp (EVar "runP") (EVar "p")) (EVar "input")) (EVar "pos")) (EVar "noFar")) (arm (PCon "Done" (PVar "a") (PVar "pos2") (PVar "inner")) () (EApp (EApp (EApp (EVar "Done") (EVar "a")) (EVar "pos2")) (EApp (EApp (EVar "merge") (EVar "far")) (EVar "inner")))) (arm (PCon "Stop" (PCon "Far" PWild (PVar "ex") (PVar "ms"))) () (EApp (EVar "Stop") (EApp (EApp (EVar "merge") (EVar "far")) (EApp (EApp (EApp (EVar "Far") (EVar "pos")) (EVar "ex")) (EVar "ms")))))))))
(DTypeSig true "recursive" (TyFun (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyVar "a"))) (TyApp (TyCon "Parser") (TyVar "a"))))
(DFunDef false "recursive" ((PVar "f")) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EApp (EVar "failWith") (ELit (LString "recursive: the parser ran before it was built"))))) (DoLet false false (PVar "self") (EApp (EVar "ParserE") (ELam ((PVar "input") (PVar "pos") (PVar "far")) (EApp (EApp (EApp (EApp (EVar "runP") (EFieldAccess (EVar "cell") "value")) (EVar "input")) (EVar "pos")) (EVar "far"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "f") (EVar "self")))) (DoExpr (EVar "self"))))
