# parser

Building a parser for a text format out of smaller parsers.

Import it in either form:

```
import parser                -- Parser.run
import parser.{Parser, run}  -- run
```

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
same result.

## Errors

### `ParseError`

```
data ParseError
  = ParseError { offset : Int, line : Int, column : Int, found : Option Char, expected : List String, messages : List String }
```

Types: [`Option`](core.md#option)

Where a parse failed and why.

`offset` counts characters from the start of the input, as
`string.indexOf` does. `line` and `column` count from 1, and a column
counts characters, so a tab is one column. `found` is the character at
the error, or `None` at the end of the input. `expected` lists what the
grammar would have accepted there, in the order first met and without
repeats. `messages` holds the `failWith` messages raised there.

Instances: `Eq`, `Debug`, [`Display`](#display-parseerror)

[Source of `ParseError`](../../stdlib/parser.mdk#L71)

## Parsers

### `ParserE`

```
data ParserE (e : Effect) a  -- abstract: the constructors are not exported
```

A parser indexed by the effect row its steps perform.

`Parser` fixes the row to the empty one, and every parser in this module
has that type. The type exists so that a `defer` block can run parsers in
sequence.

Instances: `DeferredMappable`, `DeferredApplicative`, `DeferredThenable`

[Source of `ParserE`](../../stdlib/parser.mdk#L155)

### `Parser`

```
type Parser a = ParserE <> a
```

Types: [`ParserE`](#parsere)

A parser that reads a string and produces a value. Every parser this
module exports has this type.

[Source of `Parser`](../../stdlib/parser.mdk#L165)

## Running

### `run`

```
run : Parser a -> String -> Result ParseError a
run p text
```

Types: [`Result`](core.md#result), [`ParseError`](#parseerror)

The value `p` produces from the whole of `text`, or where and why it
failed.

The parser must read all of `text`: input left over after it succeeds is
an error at the first unread character, expecting the end of the input.

```medaka
> run (sepBy (takeWhile1 Char.isDigit) (char ',')) "1,22,333"
Ok ["1", "22", "333"]
> mapErr display (run digit "x")
Err "line 1, column 1: unexpected 'x', expected digit"
```

[Source of `run`](../../stdlib/parser.mdk#L203)

## Reading characters

### `satisfy`

```
satisfy : (Char -> Bool) -> Parser Char
satisfy pred
```

One character for which `pred` holds.

It names nothing as expected: wrap it in `label` to say what it reads.

```medaka
> run (satisfy Char.isUpperAscii) "Q"
Ok 'Q'
```

[Source of `satisfy`](../../stdlib/parser.mdk#L261)

### `char`

```
char : Char -> Parser Char
char c
```

Exactly the character `c`.

It expects `c`, written in single quotes.

```medaka
> mapErr display (run (char 'a') "b")
Err "line 1, column 1: unexpected 'b', expected 'a'"
```

[Source of `char`](../../stdlib/parser.mdk#L276)

### `anyChar`

```
anyChar : Parser Char
```

Any one character. Fails only at the end of the input.

```medaka
> run (some anyChar) "héllo"
Ok ['h', 'é', 'l', 'l', 'o']
```

[Source of `anyChar`](../../stdlib/parser.mdk#L284)

### `digit`

```
digit : Parser Char
```

One ASCII digit, `0` to `9`, expecting a digit.

```medaka
> run (some digit) "2026"
Ok ['2', '0', '2', '6']
```

[Source of `digit`](../../stdlib/parser.mdk#L292)

### `string`

```
string : String -> Parser String
string s
```

Exactly the text `s`, read as one unit, returning it.

When the input does not start with `s`, the failure is at the first
character, expecting `s` in double quotes, however much of `s` matched.

```medaka
> run (string "let") "let"
Ok "let"
> mapErr display (run (string "let") "lex")
Err "line 1, column 1: unexpected 'l', expected \"let\""
```

[Source of `string`](../../stdlib/parser.mdk#L305)

### `takeWhile`

```
takeWhile : (Char -> Bool) -> Parser String
takeWhile pred
```

The longest run of characters for which `pred` holds, possibly empty.

```medaka
> run (takeWhile Char.isDigit) "123"
Ok "123"
```

[Source of `takeWhile`](../../stdlib/parser.mdk#L331)

### `takeWhile1`

```
takeWhile1 : (Char -> Bool) -> Parser String
takeWhile1 pred
```

The longest run of characters for which `pred` holds, at least one.

Like `satisfy`, it names nothing as expected.

```medaka
> run (takeWhile1 Char.isAlphaAscii) "abc"
Ok "abc"
```

[Source of `takeWhile1`](../../stdlib/parser.mdk#L343)

### `spaces`

```
spaces : Parser Unit
```

Skips zero or more whitespace characters, as `char.isSpace` decides
them. Never fails.

```medaka
> run (deferThen spaces (_ => digit)) " \n 7"
Ok '7'
```

[Source of `spaces`](../../stdlib/parser.mdk#L369)

### `eof`

```
eof : Parser Unit
```

Succeeds, reading nothing, at the end of the input, and otherwise fails
expecting the end of the input.

Use it inside a grammar, where a line ends either in a newline or at the
end of the input. `run` already requires the whole input to be read.

```medaka
> run (orElse (deferThen (char '\n') (_ => deferPure ())) eof) ""
Ok ()
```

[Source of `eof`](../../stdlib/parser.mdk#L382)

### `failWith`

```
failWith : String -> Parser a
failWith msg
```

Fails at the current position with the message `msg`.

A message replaces the expectations when the error is displayed.

```medaka
> mapErr display (run (failWith "no input allowed" : Parser Unit) "")
Err "line 1, column 1: no input allowed"
```

[Source of `failWith`](../../stdlib/parser.mdk#L399)

## Combining parsers

### `orElse`

```
orElse : Parser a -> Parser a -> Parser a
orElse p q
```

The result of `p`, or, when `p` fails, the result of `q` run from the
position where `p` started.

```medaka
> run (orElse (string "yes") (string "no")) "no"
Ok "no"
> mapErr display (run (orElse (char 'a') digit) "z")
Err "line 1, column 1: unexpected 'z', expected 'a' or digit"
```

[Source of `orElse`](../../stdlib/parser.mdk#L413)

### `choice`

```
choice : List (Parser a) -> Parser a
choice ps
```

The result of the first parser in `ps` that succeeds, each tried from
the same position. Fails when `ps` is empty or every parser fails.

```medaka
> run (choice [string "red", string "green", string "blue"]) "green"
Ok "green"
```

[Source of `choice`](../../stdlib/parser.mdk#L424)

### `optional`

```
optional : Parser a -> Parser (Option a)
optional p
```

Types: [`Option`](core.md#option)

`Some` the result of `p`, or `None`, reading nothing, when `p` fails.

```medaka
> run (optional (char '-')) "-"
Ok (Some '-')
> run (optional (char '-')) ""
Ok None
```

[Source of `optional`](../../stdlib/parser.mdk#L443)

### `many`

```
many : Parser a -> Parser (List a)
many p
```

Zero or more results of `p`, until it fails.

It also stops when `p` succeeds without reading anything, so it always
terminates. It uses constant stack, however many items it reads.

```medaka
> run (many digit) "42"
Ok ['4', '2']
> run (many digit) ""
Ok []
```

[Source of `many`](../../stdlib/parser.mdk#L458)

### `some`

```
some : Parser a -> Parser (List a)
some p
```

One or more results of `p`.

```medaka
> run (some (char 'a')) "aaa"
Ok ['a', 'a', 'a']
```

[Source of `some`](../../stdlib/parser.mdk#L477)

### `sepBy`

```
sepBy : Parser a -> Parser s -> Parser (List a)
sepBy p sep
```

Zero or more results of `p`, separated by `sep`.

A separator is read only when an item follows it, so a trailing
separator is left unread.

```medaka
> run (sepBy digit (char ',')) "1,2,3"
Ok ['1', '2', '3']
```

[Source of `sepBy`](../../stdlib/parser.mdk#L493)

### `sepBy1`

```
sepBy1 : Parser a -> Parser s -> Parser (List a)
sepBy1 p sep
```

One or more results of `p`, separated by `sep`.

```medaka
> mapErr display (run (sepBy1 digit (char ',')) "1,")
Err "line 1, column 3: unexpected end of input, expected digit"
```

[Source of `sepBy1`](../../stdlib/parser.mdk#L503)

### `between`

```
between : Parser open -> Parser close -> Parser a -> Parser a
between open close p
```

The result of `p`, read between `open` and `close`.

```medaka
> run (between (char '(') (char ')') (takeWhile Char.isAlphaAscii)) "(abc)"
Ok "abc"
```

[Source of `between`](../../stdlib/parser.mdk#L518)

### `chain`

```
chain : Parser a -> Parser (a -> a -> a) -> Parser a
chain p op
```

One or more results of `p` separated by operators, combined from the
left.

`op` reads an operator and returns the function that combines the value
so far with the next operand, so `1-2-3` means `(1-2)-3`. An operator
must be followed by an operand. It uses constant stack, however many
operators it reads.

```medaka
> run (chain (deferMap (c => Char.code c - 48) digit) (deferMap (_ => (-)) (char '-'))) "9-2-3"
Ok 4
```

[Source of `chain`](../../stdlib/parser.mdk#L538)

### `lookAhead`

```
lookAhead : Parser a -> Parser a
lookAhead p
```

The result of `p`, reading no input.

When `p` fails, its failure is reported as it is.

```medaka
> run (deferThen (lookAhead (char 'a')) (_ => anyChar)) "a"
Ok 'a'
```

[Source of `lookAhead`](../../stdlib/parser.mdk#L571)

### `notFollowedBy`

```
notFollowedBy : Parser a -> Parser Unit
notFollowedBy p
```

Succeeds, reading nothing, when `p` fails, and fails when `p` succeeds.

It ends a keyword that must not run on into a longer word.

```medaka
> run (deferThen (string "if") (_ => notFollowedBy (satisfy Char.isAlphaAscii))) "if"
Ok ()
```

[Source of `notFollowedBy`](../../stdlib/parser.mdk#L583)

### `capture`

```
capture : Parser a -> Parser String
capture p
```

The text `p` read, instead of its result.

```medaka
> run (capture (some digit)) "123"
Ok "123"
```

[Source of `capture`](../../stdlib/parser.mdk#L593)

### `label`

```
label : String -> Parser a -> Parser a
label name p
```

`p`, expecting `name`.

A failure at the position where `p` started lists `name` as expected in
place of the expectations inside `p`. A failure deeper inside `p` is
left as it is.

```medaka
> mapErr display (run (label "number" (takeWhile1 Char.isDigit)) "x")
Err "line 1, column 1: unexpected 'x', expected number"
```

[Source of `label`](../../stdlib/parser.mdk#L607)

### `attempt`

```
attempt : Parser a -> Parser a
attempt p
```

`p`, with its failure reported at the position where `p` started.

A partly read `p` then fails as one that read nothing, so its failure no
longer outranks a failure of the alternative tried after it. What `p`
expected and the messages it raised move with the failure. Wrap it in
`label` to name the whole token instead.

```medaka
> mapErr display (run (attempt (deferThen (char '<') (_ => char '='))) "<x")
Err "line 1, column 1: unexpected '<', expected '='"
```

[Source of `attempt`](../../stdlib/parser.mdk#L626)

### `recursive`

```
recursive : (Parser a -> Parser a) -> Parser a
recursive f
```

A parser that refers to itself: `f` receives the parser being defined.

Several parsers that refer to each other are written as local
definitions inside one `recursive`. Every path from the parser back to
itself must read a character first, or the parse does not terminate. A
grammar that nests uses stack in proportion to the depth of the nesting;
write a repetition with `many` or `sepBy`, which use constant stack.

```medaka
> run (recursive (self => orElse (between (char '(') (char ')') self) (string "x"))) "((x))"
Ok "x"
```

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
```

[Source of `recursive`](../../stdlib/parser.mdk#L661)

## Instances

### `Display ParseError`

```
impl Display ParseError
```

Types: [`Display`](core.md#display), [`ParseError`](#parseerror)

`display` renders the error on one line: its line and column, then
the character found and what was expected there.

At the end of the input the character found reads as end of input. When
`messages` is not empty, the messages, joined by semicolons, replace the
character found and the expectations.

```medaka
> display (ParseError { offset = 3, line = 1, column = 4, found = Some 'x', expected = ["digit", "']'"], messages = [] })
"line 1, column 4: unexpected 'x', expected digit or ']'"
```

[Source of `Display ParseError`](../../stdlib/parser.mdk#L89)

