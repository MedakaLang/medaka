# META
source_lines=713
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/parser.mdk`.
--
-- Each expected error is worked out by hand from the rule the module states:
-- the reported failure is the one farthest into the input, including those
-- inside abandoned alternatives, with every expectation recorded at that
-- position, in the order first recorded and without repeats.
--
-- The interpreter has no tail-call optimisation and caps call depth at 25000,
-- so the large-input rows here use 10,000 items: a loop costs about two
-- frames an item and fits, while a repetition that recursed through `defer`
-- once an item would not. The 100,000-item rows are in
-- `parser_stack_test.mdk`, which runs native only.

import parser.{
  ParseError(..),
  Parser,
  anyChar,
  attempt,
  between,
  capture,
  chain,
  char,
  choice,
  digit,
  eof,
  failWith,
  label,
  lookAhead,
  many,
  notFollowedBy,
  optional,
  recursive,
  run,
  satisfy,
  sepBy,
  sepBy1,
  some,
  spaces,
  string,
  takeWhile,
  takeWhile1,
}
import char as Char
import int as Int
import list as List
import string as String
import test.{expectAll, expectEqual}

-- # Helpers

-- The error `p` reports on `text`, as `display` renders it.
shown : Parser a -> String -> Option String
shown p text = match run p text
  Ok _ => None
  Err e => Some (display e)

-- The error `p` reports on `text`.
failure : Parser a -> String -> Option ParseError
failure p text = match run p text
  Ok _ => None
  Err e => Some e

-- `p` followed by `q`, keeping `q`'s result.
andThen : Parser a -> Parser b -> Parser b
andThen p q = deferThen p (_ => q)

-- A single digit as its value.
digitValue : Parser Int
digitValue = deferMap (c => Char.code c - 48) digit

-- A run of digits as a number; a run too long for `Int` is an error at its
-- start, carrying a message.
number : Parser Int
number =
  label
    "number"
    (attempt (defer
      ds <- takeWhile1 Char.isDigit
      match Int.parse ds
        Some n => deferPure n
        None => failWith "integer out of range"))

-- An operator parser returning `f`.
operator : Char -> (Int -> Int -> Int) -> Parser (Int -> Int -> Int)
operator c f = deferMap (_ => f) (char c)

-- # Reading characters

test "satisfy reads one matching character and names nothing" = expectAll [
  expectEqual (Ok 'Q') (run (satisfy Char.isUpperAscii) "Q"),
  expectEqual
    (Some "line 1, column 1: unexpected 'q'")
    (shown (satisfy Char.isUpperAscii) "q"),
  expectEqual
    (Some "line 1, column 1: unexpected end of input")
    (shown (satisfy Char.isUpperAscii) ""),
]

test "char expects the character in single quotes" = expectAll [
  expectEqual (Ok 'a') (run (char 'a') "a"),
  expectEqual
    (Some "line 1, column 1: unexpected 'b', expected 'a'")
    (shown (char 'a') "b"),
  expectEqual
    (Some "line 1, column 1: unexpected '\\n', expected ';'")
    (shown (char ';') "\n"),
]

test "anyChar fails only at the end of the input" = expectAll [
  expectEqual (Ok '\n') (run anyChar "\n"),
  expectEqual
    (Some "line 1, column 1: unexpected end of input")
    (shown anyChar ""),
]

test "digit reads one ASCII digit" = expectAll [
  expectEqual (Ok '0') (run digit "0"),
  expectEqual (Ok '9') (run digit "9"),
  expectEqual
    (Some "line 1, column 1: unexpected 'a', expected digit")
    (shown digit "a"),
]

test "string is read as one unit" = expectAll [
  expectEqual (Ok "<=") (run (string "<=") "<="),
  expectEqual (Ok "") (run (string "") ""),
  expectEqual
    (Some ParseError {
      offset = 0,
      line = 1,
      column = 1,
      found = Some '<',
      expected = ["\"<=\""],
      messages = [],
    })
    (failure (string "<=") "<x"),
  expectEqual
    (Some "line 1, column 1: unexpected 'a', expected \"abc\"")
    (shown (string "abc") "ab"),
]

test "takeWhile reads the longest run, possibly empty" = expectAll [
  expectEqual
    (Ok ("12", "ab"))
    (run
      (defer
        a <- takeWhile Char.isDigit
        b <- takeWhile Char.isAlphaAscii
        deferPure (a, b))
      "12ab"),
  expectEqual (Ok "") (run (takeWhile Char.isDigit) ""),
]

test "takeWhile1 needs one character" = expectAll [
  expectEqual (Ok "abc") (run (takeWhile1 Char.isAlphaAscii) "abc"),
  expectEqual
    (Some "line 1, column 1: unexpected '1'")
    (shown (takeWhile1 Char.isAlphaAscii) "1"),
]

test "spaces skips whitespace, newlines included, and never fails" = expectAll [
  expectEqual (Ok 'x') (run (andThen spaces (char 'x')) " \t\n x"),
  expectEqual (Ok ()) (run spaces ""),
]

test "eof inside a grammar" = expectAll [
  expectEqual
    (Ok ["a", "b"])
    (run
      (many (defer
        w <- takeWhile1 Char.isAlphaAscii
        _ <- Parser.orElse (andThen (char '\n') (deferPure ())) eof
        deferPure w))
      "a\nb"),
  expectEqual
    (Some "line 1, column 1: unexpected 'x', expected end of input")
    (shown eof "x"),
]

test "failWith fails with its message" = expectAll [
  expectEqual
    (Some ParseError {
      offset = 2,
      line = 1,
      column = 3,
      found = Some 'c',
      expected = [],
      messages = ["stop here"],
    })
    (failure
      (andThen (string "ab") (failWith "stop here" : Parser Unit))
      "abc"),
  expectEqual
    (Some "line 1, column 3: stop here; and here")
    (shown
      (andThen
        (string "ab")
        (Parser.orElse
          (failWith "stop here")
          (failWith "and here") : Parser Unit))
      "abc"),
]

-- # Combining parsers

test "orElse runs the second from where the first began" = expectAll [
  expectEqual
    (Ok "abd")
    (run (Parser.orElse (string "abc") (string "abd")) "abd"),
  expectEqual
    (Ok 'b')
    (run
      (Parser.orElse
        (andThen (char 'a') (char 'x'))
        (andThen (char 'a') (char 'b')))
      "ab"),
]

test "choice takes the first success" = expectAll [
  expectEqual (Ok "b") (run (choice [string "a", string "b", string "bb"]) "b"),
  expectEqual
    (Some "line 1, column 1: unexpected 'z', expected \"a\" or \"b\"")
    (shown (choice [string "a", string "b"]) "z"),
  expectEqual
    (Some "line 1, column 1: unexpected 'z'")
    (shown (choice [] : Parser Char) "z"),
]

test "optional reads nothing when the parser fails" = expectAll [
  expectEqual
    (Ok (Some '-', '5'))
    (run
      (defer
        s <- optional (char '-')
        d <- digit
        deferPure (s, d))
      "-5"),
  expectEqual
    (Ok (None, '5'))
    (run
      (defer
        s <- optional (char '-')
        d <- digit
        deferPure (s, d))
      "5"),
]

test "many and some" = expectAll [
  expectEqual (Ok ['a', 'a']) (run (many (char 'a')) "aa"),
  expectEqual (Ok []) (run (many (char 'a')) ""),
  expectEqual (Ok ['a']) (run (some (char 'a')) "a"),
  expectEqual
    (Some "line 1, column 1: unexpected 'b', expected 'a'")
    (shown (some (char 'a')) "b"),
]

test "many stops on a parser that succeeds without reading" = expectAll [
  expectEqual (Ok []) (run (many (takeWhile Char.isDigit)) ""),
  expectEqual (Ok [Some 'a', Some 'a']) (run (many (optional (char 'a'))) "aa"),
  expectEqual (Ok ["12"]) (run (many (takeWhile Char.isDigit)) "12"),
  expectEqual (Ok []) (run (many (lookAhead anyChar)) ""),
]

test "sepBy and sepBy1 leave a trailing separator unread" = expectAll [
  expectEqual (Ok []) (run (sepBy digit (char ',')) ""),
  expectEqual (Ok ['1']) (run (sepBy1 digit (char ',')) "1"),
  expectEqual
    (Ok (['1', '2'], ','))
    (run
      (defer
        xs <- sepBy digit (char ',')
        c <- char ','
        deferPure (xs, c))
      "1,2,"),
  expectEqual
    (Some "line 1, column 1: unexpected 'x', expected digit")
    (shown (sepBy1 digit (char ',')) "x"),
]

test "between" = expectAll [
  expectEqual (Ok '7') (run (between (char '[') (char ']') digit) "[7]"),
  expectEqual
    (Some "line 1, column 3: unexpected ')', expected ']'")
    (shown (between (char '[') (char ']') digit) "[7)"),
]

test "chain combines from the left" = expectAll [
  expectEqual (Ok 4) (run (chain digitValue (operator '-' (-))) "9-2-3"),
  expectEqual (Ok 5) (run (chain digitValue (operator '-' (-))) "5"),
  expectEqual
    (Ok 1)
    (run (chain digitValue (operator '^' (a b => a * 10 + b))) "0^0^1"),
]

test "chain needs an operand after an operator" = expectAll [
  expectEqual
    (Some "line 1, column 3: unexpected end of input, expected digit")
    (shown (chain digitValue (operator '-' (-))) "1-"),
  expectEqual
    (Some "line 1, column 3: unexpected 'x', expected digit")
    (shown (chain digitValue (operator '-' (-))) "1-x"),
]

test "lookAhead reads nothing" = expectAll [
  expectEqual
    (Ok ('a', 'a'))
    (run
      (defer
        x <- lookAhead anyChar
        y <- anyChar
        deferPure (x, y))
      "a"),
  expectEqual
    (Some "line 1, column 2: unexpected 'x', expected 'b'")
    (shown (lookAhead (andThen (string "a") (char 'b'))) "ax"),
]

test "notFollowedBy ends a keyword" = expectAll [
  expectEqual
    (Ok "if")
    (run
      (defer
        k <- string "if"
        _ <- notFollowedBy (satisfy Char.isAlphaAscii)
        deferPure k)
      "if"),
  expectEqual
    (Some "line 1, column 3: unexpected 'x'")
    (shown
      (andThen (string "if") (notFollowedBy (satisfy Char.isAlphaAscii)))
      "ifx"),
  expectEqual
    (Ok "ifx")
    (run
      (Parser.orElse
        (defer
          k <- string "if"
          _ <- notFollowedBy (satisfy Char.isAlphaAscii)
          deferPure k)
        (takeWhile1 Char.isAlphaAscii))
      "ifx"),
]

test "capture returns the text read" = expectAll [
  expectEqual
    (Ok "-12")
    (run (capture (andThen (optional (char '-')) (some digit))) "-12"),
  expectEqual (Ok "") (run (capture (many digit)) ""),
]

-- # The error model

-- A value is a digit or a bracketed, comma-separated list of values.
-- The two cases are kinds of value, not a failure and a success.
-- lint-disable-next-line rule-clone-type
data Value = Num Int | Items (List Value) deriving (Eq, Debug)

value : Parser Value
value = recursive (self =>
  let items = between (char '[') (char ']') (sepBy self (char ','))
  Parser.orElse (deferMap Num digitValue) (deferMap Items items))

test "the farthest failure inside a nested list is reported" = expectAll [
  expectEqual
    (Ok (Items [Num 1, Items [Num 2, Num 3], Items []]))
    (run value "[1,[2,3],[]]"),
  expectEqual
    (Some ParseError {
      offset = 6,
      line = 1,
      column = 7,
      found = Some 'x',
      expected = ["digit", "'['"],
      messages = [],
    })
    (failure value "[1,[2,x]]"),
  expectEqual
    (Some "line 1, column 7: unexpected 'x', expected digit or '['")
    (shown value "[1,[2,x]]"),
]

test "a succeeding alternative does not hide a deeper failure" =
  let p = defer
    _ <- optional (andThen (char 'a') (char 'b'))
    char 'c'
  expectAll [
    expectEqual
      (Some "line 1, column 2: unexpected 'x', expected 'b'")
      (shown p "ax"),
    expectEqual (Ok 'c') (run p "abc"),
  ]

test "the failure that stopped a many competes with the next one" = expectAll [
  expectEqual
    (Some "line 1, column 3: unexpected 'x', expected digit or end of input")
    (shown (many digit) "12x"),
  expectEqual
    (Some "line 1, column 3: unexpected 'x', expected ',' or ']'")
    (shown (between (char '[') (char ']') (sepBy digit (char ','))) "[1x"),
]

test "a trailing separator is reported where the item is missing" =
  expectEqual
    (Some "line 1, column 5: unexpected end of input, expected digit")
    (shown (sepBy1 digit (char ',')) "1,2,")

test "failures at the same position merge, in first-seen order, once" = expectAll
  [
    expectEqual
      (Some "line 1, column 1: unexpected 'z', expected 'a' or digit")
      (shown (Parser.orElse (char 'a') digit) "z"),
    expectEqual
      (Some "line 1, column 1: unexpected 'z', expected digit or 'a'")
      (shown (Parser.orElse digit (char 'a')) "z"),
    expectEqual
      (Some ParseError {
        offset = 0,
        line = 1,
        column = 1,
        found = Some 'z',
        expected = ["digit", "'a'", "'b'"],
        messages = [],
      })
      (failure (choice [digit, char 'a', digit, char 'b', char 'a']) "z"),
    expectEqual
      (Some "line 1, column 1: unexpected 'z', expected 'a', 'b' or 'c'")
      (shown (choice [char 'a', char 'b', char 'c']) "z"),
  ]

test "a shallower failure loses to a deeper one, whichever came first" = expectAll
  [
    expectEqual
      (Some "line 1, column 3: unexpected 'x', expected 'c'")
      (shown
        (Parser.orElse (andThen (string "ab") (char 'c')) (char 'q'))
        "abx"),
    expectEqual
      (Some "line 1, column 3: unexpected 'x', expected 'c'")
      (shown
        (Parser.orElse (char 'q') (andThen (string "ab") (char 'c')))
        "abx"),
  ]

test "labels on both sides of a tie are kept" =
  let name = label "name" (takeWhile1 Char.isAlphaAscii)
  let count = label "count" (takeWhile1 Char.isDigit)
  expectEqual
    (Some "line 1, column 1: unexpected '?', expected name or count")
    (shown (Parser.orElse name count) "?")

test "label replaces expectations only at its start" =
  let pair = label "pair" (andThen (char '(') (char ')'))
  expectAll [
    expectEqual
      (Some "line 1, column 1: unexpected 'x', expected pair")
      (shown pair "x"),
    expectEqual
      (Some "line 1, column 2: unexpected 'x', expected ')'")
      (shown pair "(x"),
    expectEqual
      (Some "line 1, column 1: unexpected '5', expected sign or 'x'")
      (shown (andThen (label "sign" (optional (char '-'))) (char 'x')) "5"),
    expectEqual
      (Some "line 1, column 1: unexpected 'x', expected sign or digit")
      (shown (andThen (label "sign" (optional (char '-'))) digit) "x"),
  ]

test "attempt reports a partly read token at its start" =
  let lessEq = andThen (char '<') (char '=')
  expectAll [
    expectEqual
      (Some "line 1, column 2: unexpected 'x', expected '=' or '-'")
      (shown (Parser.orElse lessEq (andThen (char '<') (char '-'))) "<x"),
    expectEqual
      (Some "line 1, column 1: unexpected '<', expected '='")
      (shown (attempt lessEq) "<x"),
    expectEqual
      (Some "line 1, column 1: unexpected '<', expected \"<=\" or digit")
      (shown (Parser.orElse (label "\"<=\"" (attempt lessEq)) digit) "<x"),
    expectEqual (Ok '=') (run (attempt lessEq) "<="),
  ]

test "attempt moves a message to the token's start" = expectAll [
  expectEqual (Ok 42) (run number "42"),
  expectEqual
    (Some ParseError {
      offset = 2,
      line = 1,
      column = 3,
      found = Some '9',
      expected = ["number"],
      messages = ["integer out of range"],
    })
    (failure (andThen (string "x=") number) "x=99999999999999999999999"),
  expectEqual
    (Some "line 1, column 3: integer out of range")
    (shown (andThen (string "x=") number) "x=99999999999999999999999"),
]

test "run refuses input left over" = expectAll [
  expectEqual
    (Some ParseError {
      offset = 2,
      line = 1,
      column = 3,
      found = Some 'c',
      expected = ["end of input"],
      messages = [],
    })
    (failure (string "ab") "abc"),
  expectEqual
    (Some "line 1, column 3: unexpected 'c', expected end of input")
    (shown (string "ab") "abc"),
  expectEqual (Ok "abc") (run (string "abc") "abc"),
]

-- # Positions

test "lines and columns count from one" = expectAll [
  expectEqual
    (Some ParseError {
      offset = 6,
      line = 3,
      column = 2,
      found = Some 'x',
      expected = ["'b'"],
      messages = [],
    })
    (failure
      (andThen (andThen (string "ab\na\n") (string "a")) (char 'b'))
      "ab\na\nax"),
  expectEqual
    (Some "line 2, column 1: unexpected end of input, expected digit")
    (shown (andThen (char '\n') digit) "\n"),
]

test "positions count characters, not bytes" = expectAll [
  expectEqual
    (Some ParseError {
      offset = 2,
      line = 1,
      column = 3,
      found = Some 'l',
      expected = ["'x'"],
      messages = [],
    })
    (failure (andThen (string "hé") (char 'x')) "héllo"),
  expectEqual
    (Some "line 2, column 3: unexpected '→', expected digit")
    (shown (andThen (string "é\nüö") digit) "é\nüö→"),
  expectEqual (Ok "héllo") (run (capture (many anyChar)) "héllo"),
  expectEqual (Ok "→→") (run (takeWhile (== '→')) "→→"),
  expectEqual (Ok 'é') (run (char 'é') "é"),
]

-- # Recursion

test "recursive parsers nest" = expectAll [
  expectEqual
    (Ok 3)
    (run
      (recursive (self =>
        Parser.orElse
          (deferMap (+ 1) (between (char '(') (char ')') self))
          (deferPure 0)))
      "((()))"),
  expectEqual
    (Some "line 1, column 3: unexpected ']', expected '(' or ')'")
    (shown
      (recursive (self =>
        Parser.orElse
          (deferMap (+ 1) (between (char '(') (char ')') self))
          (deferPure 0)))
      "((]"),
]

-- # Worked examples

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

test "key = value lines, the module header's example" = expectAll [
  expectEqual
    (Ok [("name", "medaka"), ("level", "3")])
    (run config "name = medaka\nlevel = 3"),
  expectEqual
    (Some "line 2, column 7: unexpected '3', expected '='")
    (shown config "name = medaka\nlevel 3"),
  expectEqual (Ok []) (run config ""),
]

-- Arithmetic over integers with the usual precedence, spaces allowed after
-- each token. A bracketed operand refers back to the whole expression
-- through the parser `recursive` hands in.
lexeme : Parser a -> Parser a
lexeme p = defer
  x <- p
  _ <- blanks
  deferPure x

symbol : Char -> Parser Char
symbol c = lexeme (char c)

arithmetic : Parser Int
arithmetic = recursive (self =>
  let factor =
    Parser.orElse (lexeme number) (between (symbol '(') (symbol ')') self)
  let times = lexeme (operator '*' (*))
  let over = lexeme (operator '/' (/))
  let plus = lexeme (operator '+' (+))
  let minus = lexeme (operator '-' (-))
  chain (chain factor (Parser.orElse times over)) (Parser.orElse plus minus))

test "arithmetic with chain" = expectAll [
  expectEqual (Ok 7) (run arithmetic "1 + 2 * 3"),
  expectEqual (Ok 9) (run arithmetic "(1 + 2) * 3"),
  expectEqual (Ok 3) (run arithmetic "10 - 4 - 3"),
  expectEqual (Ok 2) (run arithmetic "12 / 3 / 2"),
  expectEqual
    (Some "line 1, column 5: unexpected end of input, expected number or '('")
    (shown arithmetic "1 + "),
  expectEqual
    (Some
      "line 1, column 7: unexpected end of input, expected '*', '/', '+', '-' or ')'")
    (shown arithmetic "(1 + 2"),
]

-- # Large inputs

test "many reads 10,000 items" =
  expectEqual
    (Ok 10000)
    (run (deferMap length (many (char 'a'))) (String.repeat 10000 "a"))

test "sepBy reads 10,000 items" =
  expectEqual
    (Ok 10000)
    (run
      (deferMap length (sepBy digit (char ',')))
      ("7" ++ String.repeat 9999 ",7"))

test "chain reads 10,000 operands" =
  expectEqual
    (Ok 10000)
    (run (chain digitValue (operator '+' (+))) ("1" ++ String.repeat 9999 "+1"))

test "an error after 10,000 lines has the right line" =
  expectEqual
    (Some "line 10001, column 1: unexpected 'x', expected 'a' or end of input")
    (shown
      (many (andThen (char 'a') (char '\n')))
      (String.repeat 10000 "a\n" ++ "x"))

-- # Properties

prop "string reads exactly its own text" (s : String) = run (string s) s == Ok s

prop "capture of many anyChar is the whole input" (s : String) =
  run (capture (many anyChar)) s == Ok s

prop "takeWhile agrees with list.takeWhile" (s : String) =
  let digits =
    String.fromChars (List.takeWhile Char.isDigit (toList (String.toChars s)))
  let p = defer
    t <- takeWhile Char.isDigit
    _ <- many anyChar
    deferPure t
  run p s == Ok digits

prop "sepBy reads back a list of naturals" (ns : List Int) =
  let naturals = map (n => if n < 0 then 0 - (n + 1) else n) ns
  let text = String.join "," (map intToString naturals)
  run (sepBy number (char ',')) text == Ok naturals

prop "chain with minus agrees with a left fold" (x : Int) (xs : List Int) =
  let ds = map (n => (n % 10 + 10) % 10) (x :: xs)
  let text = String.join "-" (map intToString ds)
  run (chain digitValue (operator '-' (-))) text
    == Ok (fold (-) ((x % 10 + 10) % 10) (List.drop 1 ds))

prop "the error's line and column match a count over string.lines" (ks : List Int) (cut : Int) =
  let pieces =
    map (k => if k % 3 == 0 then "\n" else if k % 3 == 1 then "é" else "a") ks
  let body = String.concat pieces
  let at =
    (cut % (String.length body + 1) + String.length body + 1)
      % (String.length body + 1)
  let text = "\{String.take at body}#\{String.drop at body}"
  let before = String.lines (String.take at body)
  let expectLine = length before
  let expectColumn = String.length (optionOr "" (List.last before)) + 1
  match failure (many (satisfy (/= '#'))) text
    Some e =>
      e.offset == at
        && e.line == expectLine
        && e.column == expectColumn
        && e.found == Some '#'
    None => False

prop "many of a parser that can read nothing terminates" (s : String) =
  run (andThen (many (takeWhile (== 'a'))) (takeWhile (_ => True))) s |> isOk
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("parser") ((mem "ParseError" true) (mem "Parser" false) (mem "anyChar" false) (mem "attempt" false) (mem "between" false) (mem "capture" false) (mem "chain" false) (mem "char" false) (mem "choice" false) (mem "digit" false) (mem "eof" false) (mem "failWith" false) (mem "label" false) (mem "lookAhead" false) (mem "many" false) (mem "notFollowedBy" false) (mem "optional" false) (mem "recursive" false) (mem "run" false) (mem "satisfy" false) (mem "sepBy" false) (mem "sepBy1" false) (mem "some" false) (mem "spaces" false) (mem "string" false) (mem "takeWhile" false) (mem "takeWhile1" false))))
(DUse false (UseAlias ("parser") "Parser"))
(DUse false (UseAlias ("char") "Char"))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseAlias ("list") "List"))
(DUse false (UseAlias ("string") "String"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTypeSig false "shown" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "shown" ((PVar "p") (PVar "text")) (EMatch (EApp (EApp (EVar "run") (EVar "p")) (EVar "text")) (arm (PCon "Ok" PWild) () (EVar "None")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EApp (EVar "display") (EVar "e"))))))
(DTypeSig false "failure" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ParseError")))))
(DFunDef false "failure" ((PVar "p") (PVar "text")) (EMatch (EApp (EApp (EVar "run") (EVar "p")) (EVar "text")) (arm (PCon "Ok" PWild) () (EVar "None")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EVar "e")))))
(DTypeSig false "andThen" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyApp (TyCon "Parser") (TyVar "b")) (TyApp (TyCon "Parser") (TyVar "b")))))
(DFunDef false "andThen" ((PVar "p") (PVar "q")) (EApp (EApp (EVar "deferThen") (EVar "p")) (ELam (PWild) (EVar "q"))))
(DTypeSig false "digitValue" (TyApp (TyCon "Parser") (TyCon "Int")))
(DFunDef false "digitValue" () (EApp (EApp (EVar "deferMap") (ELam ((PVar "c")) (EBinOp "-" (EApp (EVar "Char.code") (EVar "c")) (ELit (LInt 48))))) (EVar "digit")))
(DTypeSig false "number" (TyApp (TyCon "Parser") (TyCon "Int")))
(DFunDef false "number" () (EApp (EApp (EVar "label") (ELit (LString "number"))) (EApp (EVar "attempt") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "takeWhile1") (EVar "Char.isDigit"))) (ELam ((PVar "ds")) (EMatch (EApp (EVar "Int.parse") (EVar "ds")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "deferPure") (EVar "n"))) (arm (PCon "None") () (EApp (EVar "failWith") (ELit (LString "integer out of range"))))))))))
(DTypeSig false "operator" (TyFun (TyCon "Char") (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Parser") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "operator" ((PVar "c") (PVar "f")) (EApp (EApp (EVar "deferMap") (ELam (PWild) (EVar "f"))) (EApp (EVar "char") (EVar "c"))))
(DTest false "satisfy reads one matching character and names nothing" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "Q")))) (EApp (EApp (EVar "run") (EApp (EVar "satisfy") (EVar "Char.isUpperAscii"))) (ELit (LString "Q")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'q'")))) (EApp (EApp (EVar "shown") (EApp (EVar "satisfy") (EVar "Char.isUpperAscii"))) (ELit (LString "q")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected end of input")))) (EApp (EApp (EVar "shown") (EApp (EVar "satisfy") (EVar "Char.isUpperAscii"))) (ELit (LString "")))))))
(DTest false "char expects the character in single quotes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "a")))) (EApp (EApp (EVar "run") (EApp (EVar "char") (ELit (LChar "a")))) (ELit (LString "a")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'b', expected 'a'")))) (EApp (EApp (EVar "shown") (EApp (EVar "char") (ELit (LChar "a")))) (ELit (LString "b")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected '\\n', expected ';'")))) (EApp (EApp (EVar "shown") (EApp (EVar "char") (ELit (LChar ";")))) (ELit (LString "\n")))))))
(DTest false "anyChar fails only at the end of the input" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "\n")))) (EApp (EApp (EVar "run") (EVar "anyChar")) (ELit (LString "\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected end of input")))) (EApp (EApp (EVar "shown") (EVar "anyChar")) (ELit (LString "")))))))
(DTest false "digit reads one ASCII digit" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "0")))) (EApp (EApp (EVar "run") (EVar "digit")) (ELit (LString "0")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "9")))) (EApp (EApp (EVar "run") (EVar "digit")) (ELit (LString "9")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'a', expected digit")))) (EApp (EApp (EVar "shown") (EVar "digit")) (ELit (LString "a")))))))
(DTest false "string is read as one unit" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "<=")))) (EApp (EApp (EVar "run") (EApp (EVar "string") (ELit (LString "<=")))) (ELit (LString "<=")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "")))) (EApp (EApp (EVar "run") (EApp (EVar "string") (ELit (LString "")))) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "ParseError" ((fa "offset" (ELit (LInt 0))) (fa "line" (ELit (LInt 1))) (fa "column" (ELit (LInt 1))) (fa "found" (EApp (EVar "Some") (ELit (LChar "<")))) (fa "expected" (EListLit (ELit (LString "\"<=\"")))) (fa "messages" (EListLit)))))) (EApp (EApp (EVar "failure") (EApp (EVar "string") (ELit (LString "<=")))) (ELit (LString "<x")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'a', expected \"abc\"")))) (EApp (EApp (EVar "shown") (EApp (EVar "string") (ELit (LString "abc")))) (ELit (LString "ab")))))))
(DTest false "takeWhile reads the longest run, possibly empty" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (ELit (LString "12")) (ELit (LString "ab"))))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "takeWhile") (EVar "Char.isDigit"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "takeWhile") (EVar "Char.isAlphaAscii"))) (ELam ((PVar "b")) (EApp (EVar "deferPure") (ETuple (EVar "a") (EVar "b")))))))) (ELit (LString "12ab")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "")))) (EApp (EApp (EVar "run") (EApp (EVar "takeWhile") (EVar "Char.isDigit"))) (ELit (LString "")))))))
(DTest false "takeWhile1 needs one character" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "abc")))) (EApp (EApp (EVar "run") (EApp (EVar "takeWhile1") (EVar "Char.isAlphaAscii"))) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected '1'")))) (EApp (EApp (EVar "shown") (EApp (EVar "takeWhile1") (EVar "Char.isAlphaAscii"))) (ELit (LString "1")))))))
(DTest false "spaces skips whitespace, newlines included, and never fails" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "x")))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "andThen") (EVar "spaces")) (EApp (EVar "char") (ELit (LChar "x"))))) (ELit (LString " \t\n x")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "run") (EVar "spaces")) (ELit (LString "")))))))
(DTest false "eof inside a grammar" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "a")) (ELit (LString "b"))))) (EApp (EApp (EVar "run") (EApp (EVar "many") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "takeWhile1") (EVar "Char.isAlphaAscii"))) (ELam ((PVar "w")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Parser.orElse") (EApp (EApp (EVar "andThen") (EApp (EVar "char") (ELit (LChar "\n")))) (EApp (EVar "deferPure") (ELit LUnit)))) (EVar "eof"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "w")))))))) (ELit (LString "a\nb")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'x', expected end of input")))) (EApp (EApp (EVar "shown") (EVar "eof")) (ELit (LString "x")))))))
(DTest false "failWith fails with its message" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "ParseError" ((fa "offset" (ELit (LInt 2))) (fa "line" (ELit (LInt 1))) (fa "column" (ELit (LInt 3))) (fa "found" (EApp (EVar "Some") (ELit (LChar "c")))) (fa "expected" (EListLit)) (fa "messages" (EListLit (ELit (LString "stop here")))))))) (EApp (EApp (EVar "failure") (EApp (EApp (EVar "andThen") (EApp (EVar "string") (ELit (LString "ab")))) (EAnnot (EApp (EVar "failWith") (ELit (LString "stop here"))) (TyApp (TyCon "Parser") (TyCon "Unit"))))) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: stop here; and here")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "andThen") (EApp (EVar "string") (ELit (LString "ab")))) (EAnnot (EApp (EApp (EVar "Parser.orElse") (EApp (EVar "failWith") (ELit (LString "stop here")))) (EApp (EVar "failWith") (ELit (LString "and here")))) (TyApp (TyCon "Parser") (TyCon "Unit"))))) (ELit (LString "abc")))))))
(DTest false "orElse runs the second from where the first began" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "abd")))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "Parser.orElse") (EApp (EVar "string") (ELit (LString "abc")))) (EApp (EVar "string") (ELit (LString "abd"))))) (ELit (LString "abd")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "b")))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "Parser.orElse") (EApp (EApp (EVar "andThen") (EApp (EVar "char") (ELit (LChar "a")))) (EApp (EVar "char") (ELit (LChar "x"))))) (EApp (EApp (EVar "andThen") (EApp (EVar "char") (ELit (LChar "a")))) (EApp (EVar "char") (ELit (LChar "b")))))) (ELit (LString "ab")))))))
(DTest false "choice takes the first success" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "b")))) (EApp (EApp (EVar "run") (EApp (EVar "choice") (EListLit (EApp (EVar "string") (ELit (LString "a"))) (EApp (EVar "string") (ELit (LString "b"))) (EApp (EVar "string") (ELit (LString "bb")))))) (ELit (LString "b")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'z', expected \"a\" or \"b\"")))) (EApp (EApp (EVar "shown") (EApp (EVar "choice") (EListLit (EApp (EVar "string") (ELit (LString "a"))) (EApp (EVar "string") (ELit (LString "b")))))) (ELit (LString "z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'z'")))) (EApp (EApp (EVar "shown") (EAnnot (EApp (EVar "choice") (EListLit)) (TyApp (TyCon "Parser") (TyCon "Char")))) (ELit (LString "z")))))))
(DTest false "optional reads nothing when the parser fails" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EApp (EVar "Some") (ELit (LChar "-"))) (ELit (LChar "5"))))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "optional") (EApp (EVar "char") (ELit (LChar "-"))))) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "digit")) (ELam ((PVar "d")) (EApp (EVar "deferPure") (ETuple (EVar "s") (EVar "d")))))))) (ELit (LString "-5")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EVar "None") (ELit (LChar "5"))))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "optional") (EApp (EVar "char") (ELit (LChar "-"))))) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "digit")) (ELam ((PVar "d")) (EApp (EVar "deferPure") (ETuple (EVar "s") (EVar "d")))))))) (ELit (LString "5")))))))
(DTest false "many and some" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LChar "a")) (ELit (LChar "a"))))) (EApp (EApp (EVar "run") (EApp (EVar "many") (EApp (EVar "char") (ELit (LChar "a"))))) (ELit (LString "aa")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EApp (EVar "run") (EApp (EVar "many") (EApp (EVar "char") (ELit (LChar "a"))))) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LChar "a"))))) (EApp (EApp (EVar "run") (EApp (EVar "some") (EApp (EVar "char") (ELit (LChar "a"))))) (ELit (LString "a")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'b', expected 'a'")))) (EApp (EApp (EVar "shown") (EApp (EVar "some") (EApp (EVar "char") (ELit (LChar "a"))))) (ELit (LString "b")))))))
(DTest false "many stops on a parser that succeeds without reading" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EApp (EVar "run") (EApp (EVar "many") (EApp (EVar "takeWhile") (EVar "Char.isDigit")))) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EApp (EVar "Some") (ELit (LChar "a"))) (EApp (EVar "Some") (ELit (LChar "a")))))) (EApp (EApp (EVar "run") (EApp (EVar "many") (EApp (EVar "optional") (EApp (EVar "char") (ELit (LChar "a")))))) (ELit (LString "aa")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "12"))))) (EApp (EApp (EVar "run") (EApp (EVar "many") (EApp (EVar "takeWhile") (EVar "Char.isDigit")))) (ELit (LString "12")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EApp (EVar "run") (EApp (EVar "many") (EApp (EVar "lookAhead") (EVar "anyChar")))) (ELit (LString "")))))))
(DTest false "sepBy and sepBy1 leave a trailing separator unread" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "sepBy") (EVar "digit")) (EApp (EVar "char") (ELit (LChar ","))))) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LChar "1"))))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "sepBy1") (EVar "digit")) (EApp (EVar "char") (ELit (LChar ","))))) (ELit (LString "1")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EListLit (ELit (LChar "1")) (ELit (LChar "2"))) (ELit (LChar ","))))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy") (EVar "digit")) (EApp (EVar "char") (ELit (LChar ","))))) (ELam ((PVar "xs")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "char") (ELit (LChar ",")))) (ELam ((PVar "c")) (EApp (EVar "deferPure") (ETuple (EVar "xs") (EVar "c")))))))) (ELit (LString "1,2,")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'x', expected digit")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "sepBy1") (EVar "digit")) (EApp (EVar "char") (ELit (LChar ","))))) (ELit (LString "x")))))))
(DTest false "between" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "7")))) (EApp (EApp (EVar "run") (EApp (EApp (EApp (EVar "between") (EApp (EVar "char") (ELit (LChar "[")))) (EApp (EVar "char") (ELit (LChar "]")))) (EVar "digit"))) (ELit (LString "[7]")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected ')', expected ']'")))) (EApp (EApp (EVar "shown") (EApp (EApp (EApp (EVar "between") (EApp (EVar "char") (ELit (LChar "[")))) (EApp (EVar "char") (ELit (LChar "]")))) (EVar "digit"))) (ELit (LString "[7)")))))))
(DTest false "chain combines from the left" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 4)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "chain") (EVar "digitValue")) (EApp (EApp (EVar "operator") (ELit (LChar "-"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))))) (ELit (LString "9-2-3")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 5)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "chain") (EVar "digitValue")) (EApp (EApp (EVar "operator") (ELit (LChar "-"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))))) (ELit (LString "5")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 1)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "chain") (EVar "digitValue")) (EApp (EApp (EVar "operator") (ELit (LChar "^"))) (ELam ((PVar "a") (PVar "b")) (EBinOp "+" (EBinOp "*" (EVar "a") (ELit (LInt 10))) (EVar "b")))))) (ELit (LString "0^0^1")))))))
(DTest false "chain needs an operand after an operator" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected end of input, expected digit")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "chain") (EVar "digitValue")) (EApp (EApp (EVar "operator") (ELit (LChar "-"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))))) (ELit (LString "1-")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected 'x', expected digit")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "chain") (EVar "digitValue")) (EApp (EApp (EVar "operator") (ELit (LChar "-"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))))) (ELit (LString "1-x")))))))
(DTest false "lookAhead reads nothing" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (ELit (LChar "a")) (ELit (LChar "a"))))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "lookAhead") (EVar "anyChar"))) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "anyChar")) (ELam ((PVar "y")) (EApp (EVar "deferPure") (ETuple (EVar "x") (EVar "y")))))))) (ELit (LString "a")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 2: unexpected 'x', expected 'b'")))) (EApp (EApp (EVar "shown") (EApp (EVar "lookAhead") (EApp (EApp (EVar "andThen") (EApp (EVar "string") (ELit (LString "a")))) (EApp (EVar "char") (ELit (LChar "b")))))) (ELit (LString "ax")))))))
(DTest false "notFollowedBy ends a keyword" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "if")))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "string") (ELit (LString "if")))) (ELam ((PVar "k")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "notFollowedBy") (EApp (EVar "satisfy") (EVar "Char.isAlphaAscii")))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "k"))))))) (ELit (LString "if")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected 'x'")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "andThen") (EApp (EVar "string") (ELit (LString "if")))) (EApp (EVar "notFollowedBy") (EApp (EVar "satisfy") (EVar "Char.isAlphaAscii"))))) (ELit (LString "ifx")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "ifx")))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "Parser.orElse") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "string") (ELit (LString "if")))) (ELam ((PVar "k")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "notFollowedBy") (EApp (EVar "satisfy") (EVar "Char.isAlphaAscii")))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "k"))))))) (EApp (EVar "takeWhile1") (EVar "Char.isAlphaAscii")))) (ELit (LString "ifx")))))))
(DTest false "capture returns the text read" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "-12")))) (EApp (EApp (EVar "run") (EApp (EVar "capture") (EApp (EApp (EVar "andThen") (EApp (EVar "optional") (EApp (EVar "char") (ELit (LChar "-"))))) (EApp (EVar "some") (EVar "digit"))))) (ELit (LString "-12")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "")))) (EApp (EApp (EVar "run") (EApp (EVar "capture") (EApp (EVar "many") (EVar "digit")))) (ELit (LString "")))))))
(DData Private "Value" () ((variant "Num" (ConPos (TyCon "Int"))) (variant "Items" (ConPos (TyApp (TyCon "List") (TyCon "Value"))))) ())
(DImpl true "Eq" ((TyCon "Value")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Num" (PVar "$der$a0")) (PCon "Num" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Items" (PVar "$der$a0")) (PCon "Items" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Value")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Num" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Num ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Items" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Items ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "value" (TyApp (TyCon "Parser") (TyCon "Value")))
(DFunDef false "value" () (EApp (EVar "recursive") (ELam ((PVar "self")) (EBlock (DoLet false false (PVar "items") (EApp (EApp (EApp (EVar "between") (EApp (EVar "char") (ELit (LChar "[")))) (EApp (EVar "char") (ELit (LChar "]")))) (EApp (EApp (EVar "sepBy") (EVar "self")) (EApp (EVar "char") (ELit (LChar ",")))))) (DoExpr (EApp (EApp (EVar "Parser.orElse") (EApp (EApp (EVar "deferMap") (EVar "Num")) (EVar "digitValue"))) (EApp (EApp (EVar "deferMap") (EVar "Items")) (EVar "items"))))))))
(DTest false "the farthest failure inside a nested list is reported" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Items") (EListLit (EApp (EVar "Num") (ELit (LInt 1))) (EApp (EVar "Items") (EListLit (EApp (EVar "Num") (ELit (LInt 2))) (EApp (EVar "Num") (ELit (LInt 3))))) (EApp (EVar "Items") (EListLit)))))) (EApp (EApp (EVar "run") (EVar "value")) (ELit (LString "[1,[2,3],[]]")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "ParseError" ((fa "offset" (ELit (LInt 6))) (fa "line" (ELit (LInt 1))) (fa "column" (ELit (LInt 7))) (fa "found" (EApp (EVar "Some") (ELit (LChar "x")))) (fa "expected" (EListLit (ELit (LString "digit")) (ELit (LString "'['")))) (fa "messages" (EListLit)))))) (EApp (EApp (EVar "failure") (EVar "value")) (ELit (LString "[1,[2,x]]")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 7: unexpected 'x', expected digit or '['")))) (EApp (EApp (EVar "shown") (EVar "value")) (ELit (LString "[1,[2,x]]")))))))
(DTest false "a succeeding alternative does not hide a deeper failure" (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "optional") (EApp (EApp (EVar "andThen") (EApp (EVar "char") (ELit (LChar "a")))) (EApp (EVar "char") (ELit (LChar "b")))))) (ELam (PWild) (EApp (EVar "char") (ELit (LChar "c")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 2: unexpected 'x', expected 'b'")))) (EApp (EApp (EVar "shown") (EVar "p")) (ELit (LString "ax")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "c")))) (EApp (EApp (EVar "run") (EVar "p")) (ELit (LString "abc")))))))))
(DTest false "the failure that stopped a many competes with the next one" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected 'x', expected digit or end of input")))) (EApp (EApp (EVar "shown") (EApp (EVar "many") (EVar "digit"))) (ELit (LString "12x")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected 'x', expected ',' or ']'")))) (EApp (EApp (EVar "shown") (EApp (EApp (EApp (EVar "between") (EApp (EVar "char") (ELit (LChar "[")))) (EApp (EVar "char") (ELit (LChar "]")))) (EApp (EApp (EVar "sepBy") (EVar "digit")) (EApp (EVar "char") (ELit (LChar ",")))))) (ELit (LString "[1x")))))))
(DTest false "a trailing separator is reported where the item is missing" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 5: unexpected end of input, expected digit")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "sepBy1") (EVar "digit")) (EApp (EVar "char") (ELit (LChar ","))))) (ELit (LString "1,2,")))))
(DTest false "failures at the same position merge, in first-seen order, once" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'z', expected 'a' or digit")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "Parser.orElse") (EApp (EVar "char") (ELit (LChar "a")))) (EVar "digit"))) (ELit (LString "z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'z', expected digit or 'a'")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "Parser.orElse") (EVar "digit")) (EApp (EVar "char") (ELit (LChar "a"))))) (ELit (LString "z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "ParseError" ((fa "offset" (ELit (LInt 0))) (fa "line" (ELit (LInt 1))) (fa "column" (ELit (LInt 1))) (fa "found" (EApp (EVar "Some") (ELit (LChar "z")))) (fa "expected" (EListLit (ELit (LString "digit")) (ELit (LString "'a'")) (ELit (LString "'b'")))) (fa "messages" (EListLit)))))) (EApp (EApp (EVar "failure") (EApp (EVar "choice") (EListLit (EVar "digit") (EApp (EVar "char") (ELit (LChar "a"))) (EVar "digit") (EApp (EVar "char") (ELit (LChar "b"))) (EApp (EVar "char") (ELit (LChar "a")))))) (ELit (LString "z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'z', expected 'a', 'b' or 'c'")))) (EApp (EApp (EVar "shown") (EApp (EVar "choice") (EListLit (EApp (EVar "char") (ELit (LChar "a"))) (EApp (EVar "char") (ELit (LChar "b"))) (EApp (EVar "char") (ELit (LChar "c")))))) (ELit (LString "z")))))))
(DTest false "a shallower failure loses to a deeper one, whichever came first" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected 'x', expected 'c'")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "Parser.orElse") (EApp (EApp (EVar "andThen") (EApp (EVar "string") (ELit (LString "ab")))) (EApp (EVar "char") (ELit (LChar "c"))))) (EApp (EVar "char") (ELit (LChar "q"))))) (ELit (LString "abx")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected 'x', expected 'c'")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "Parser.orElse") (EApp (EVar "char") (ELit (LChar "q")))) (EApp (EApp (EVar "andThen") (EApp (EVar "string") (ELit (LString "ab")))) (EApp (EVar "char") (ELit (LChar "c")))))) (ELit (LString "abx")))))))
(DTest false "labels on both sides of a tie are kept" (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "label") (ELit (LString "name"))) (EApp (EVar "takeWhile1") (EVar "Char.isAlphaAscii")))) (DoLet false false (PVar "count") (EApp (EApp (EVar "label") (ELit (LString "count"))) (EApp (EVar "takeWhile1") (EVar "Char.isDigit")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected '?', expected name or count")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "Parser.orElse") (EVar "name")) (EVar "count"))) (ELit (LString "?")))))))
(DTest false "label replaces expectations only at its start" (EBlock (DoLet false false (PVar "pair") (EApp (EApp (EVar "label") (ELit (LString "pair"))) (EApp (EApp (EVar "andThen") (EApp (EVar "char") (ELit (LChar "(")))) (EApp (EVar "char") (ELit (LChar ")")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'x', expected pair")))) (EApp (EApp (EVar "shown") (EVar "pair")) (ELit (LString "x")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 2: unexpected 'x', expected ')'")))) (EApp (EApp (EVar "shown") (EVar "pair")) (ELit (LString "(x")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected '5', expected sign or 'x'")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "label") (ELit (LString "sign"))) (EApp (EVar "optional") (EApp (EVar "char") (ELit (LChar "-")))))) (EApp (EVar "char") (ELit (LChar "x"))))) (ELit (LString "5")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'x', expected sign or digit")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "label") (ELit (LString "sign"))) (EApp (EVar "optional") (EApp (EVar "char") (ELit (LChar "-")))))) (EVar "digit"))) (ELit (LString "x")))))))))
(DTest false "attempt reports a partly read token at its start" (EBlock (DoLet false false (PVar "lessEq") (EApp (EApp (EVar "andThen") (EApp (EVar "char") (ELit (LChar "<")))) (EApp (EVar "char") (ELit (LChar "="))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 2: unexpected 'x', expected '=' or '-'")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "Parser.orElse") (EVar "lessEq")) (EApp (EApp (EVar "andThen") (EApp (EVar "char") (ELit (LChar "<")))) (EApp (EVar "char") (ELit (LChar "-")))))) (ELit (LString "<x")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected '<', expected '='")))) (EApp (EApp (EVar "shown") (EApp (EVar "attempt") (EVar "lessEq"))) (ELit (LString "<x")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected '<', expected \"<=\" or digit")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "Parser.orElse") (EApp (EApp (EVar "label") (ELit (LString "\"<=\""))) (EApp (EVar "attempt") (EVar "lessEq")))) (EVar "digit"))) (ELit (LString "<x")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "=")))) (EApp (EApp (EVar "run") (EApp (EVar "attempt") (EVar "lessEq"))) (ELit (LString "<=")))))))))
(DTest false "attempt moves a message to the token's start" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 42)))) (EApp (EApp (EVar "run") (EVar "number")) (ELit (LString "42")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "ParseError" ((fa "offset" (ELit (LInt 2))) (fa "line" (ELit (LInt 1))) (fa "column" (ELit (LInt 3))) (fa "found" (EApp (EVar "Some") (ELit (LChar "9")))) (fa "expected" (EListLit (ELit (LString "number")))) (fa "messages" (EListLit (ELit (LString "integer out of range")))))))) (EApp (EApp (EVar "failure") (EApp (EApp (EVar "andThen") (EApp (EVar "string") (ELit (LString "x=")))) (EVar "number"))) (ELit (LString "x=99999999999999999999999")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: integer out of range")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "andThen") (EApp (EVar "string") (ELit (LString "x=")))) (EVar "number"))) (ELit (LString "x=99999999999999999999999")))))))
(DTest false "run refuses input left over" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "ParseError" ((fa "offset" (ELit (LInt 2))) (fa "line" (ELit (LInt 1))) (fa "column" (ELit (LInt 3))) (fa "found" (EApp (EVar "Some") (ELit (LChar "c")))) (fa "expected" (EListLit (ELit (LString "end of input")))) (fa "messages" (EListLit)))))) (EApp (EApp (EVar "failure") (EApp (EVar "string") (ELit (LString "ab")))) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected 'c', expected end of input")))) (EApp (EApp (EVar "shown") (EApp (EVar "string") (ELit (LString "ab")))) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "abc")))) (EApp (EApp (EVar "run") (EApp (EVar "string") (ELit (LString "abc")))) (ELit (LString "abc")))))))
(DTest false "lines and columns count from one" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "ParseError" ((fa "offset" (ELit (LInt 6))) (fa "line" (ELit (LInt 3))) (fa "column" (ELit (LInt 2))) (fa "found" (EApp (EVar "Some") (ELit (LChar "x")))) (fa "expected" (EListLit (ELit (LString "'b'")))) (fa "messages" (EListLit)))))) (EApp (EApp (EVar "failure") (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "andThen") (EApp (EVar "string") (ELit (LString "ab\na\n")))) (EApp (EVar "string") (ELit (LString "a"))))) (EApp (EVar "char") (ELit (LChar "b"))))) (ELit (LString "ab\na\nax")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 2, column 1: unexpected end of input, expected digit")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "andThen") (EApp (EVar "char") (ELit (LChar "\n")))) (EVar "digit"))) (ELit (LString "\n")))))))
(DTest false "positions count characters, not bytes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "ParseError" ((fa "offset" (ELit (LInt 2))) (fa "line" (ELit (LInt 1))) (fa "column" (ELit (LInt 3))) (fa "found" (EApp (EVar "Some") (ELit (LChar "l")))) (fa "expected" (EListLit (ELit (LString "'x'")))) (fa "messages" (EListLit)))))) (EApp (EApp (EVar "failure") (EApp (EApp (EVar "andThen") (EApp (EVar "string") (ELit (LString "hé")))) (EApp (EVar "char") (ELit (LChar "x"))))) (ELit (LString "héllo")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 2, column 3: unexpected '→', expected digit")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "andThen") (EApp (EVar "string") (ELit (LString "é\nüö")))) (EVar "digit"))) (ELit (LString "é\nüö→")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "héllo")))) (EApp (EApp (EVar "run") (EApp (EVar "capture") (EApp (EVar "many") (EVar "anyChar")))) (ELit (LString "héllo")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "→→")))) (EApp (EApp (EVar "run") (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "→")))))) (ELit (LString "→→")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "é")))) (EApp (EApp (EVar "run") (EApp (EVar "char") (ELit (LChar "é")))) (ELit (LString "é")))))))
(DTest false "recursive parsers nest" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 3)))) (EApp (EApp (EVar "run") (EApp (EVar "recursive") (ELam ((PVar "self")) (EApp (EApp (EVar "Parser.orElse") (EApp (EApp (EVar "deferMap") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "between") (EApp (EVar "char") (ELit (LChar "(")))) (EApp (EVar "char") (ELit (LChar ")")))) (EVar "self")))) (EApp (EVar "deferPure") (ELit (LInt 0))))))) (ELit (LString "((()))")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected ']', expected '(' or ')'")))) (EApp (EApp (EVar "shown") (EApp (EVar "recursive") (ELam ((PVar "self")) (EApp (EApp (EVar "Parser.orElse") (EApp (EApp (EVar "deferMap") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "between") (EApp (EVar "char") (ELit (LChar "(")))) (EApp (EVar "char") (ELit (LChar ")")))) (EVar "self")))) (EApp (EVar "deferPure") (ELit (LInt 0))))))) (ELit (LString "((]")))))))
(DTypeSig false "blanks" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "blanks" () (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar " "))))))
(DTypeSig false "entry" (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "entry" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "takeWhile1") (EVar "Char.isAlphaNumAscii"))) (ELam ((PVar "key")) (EApp (EApp (EVar "$core.deferThen") (EVar "blanks")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "char") (ELit (LChar "=")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "blanks")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LChar "\n")))))) (ELam ((PVar "value")) (EApp (EVar "deferPure") (ETuple (EVar "key") (EVar "value"))))))))))))))
(DTypeSig false "config" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "config" () (EApp (EApp (EVar "sepBy") (EVar "entry")) (EApp (EVar "char") (ELit (LChar "\n")))))
(DTest false "key = value lines, the module header's example" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ETuple (ELit (LString "name")) (ELit (LString "medaka"))) (ETuple (ELit (LString "level")) (ELit (LString "3")))))) (EApp (EApp (EVar "run") (EVar "config")) (ELit (LString "name = medaka\nlevel = 3")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 2, column 7: unexpected '3', expected '='")))) (EApp (EApp (EVar "shown") (EVar "config")) (ELit (LString "name = medaka\nlevel 3")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EApp (EVar "run") (EVar "config")) (ELit (LString "")))))))
(DTypeSig false "lexeme" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyVar "a"))))
(DFunDef false "lexeme" ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "p")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "blanks")) (ELam (PWild) (EApp (EVar "deferPure") (EVar "x")))))))
(DTypeSig false "symbol" (TyFun (TyCon "Char") (TyApp (TyCon "Parser") (TyCon "Char"))))
(DFunDef false "symbol" ((PVar "c")) (EApp (EVar "lexeme") (EApp (EVar "char") (EVar "c"))))
(DTypeSig false "arithmetic" (TyApp (TyCon "Parser") (TyCon "Int")))
(DFunDef false "arithmetic" () (EApp (EVar "recursive") (ELam ((PVar "self")) (EBlock (DoLet false false (PVar "factor") (EApp (EApp (EVar "Parser.orElse") (EApp (EVar "lexeme") (EVar "number"))) (EApp (EApp (EApp (EVar "between") (EApp (EVar "symbol") (ELit (LChar "(")))) (EApp (EVar "symbol") (ELit (LChar ")")))) (EVar "self")))) (DoLet false false (PVar "times") (EApp (EVar "lexeme") (EApp (EApp (EVar "operator") (ELit (LChar "*"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "*" (EVar "$sec$a") (EVar "$sec$b")))))) (DoLet false false (PVar "over") (EApp (EVar "lexeme") (EApp (EApp (EVar "operator") (ELit (LChar "/"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "/" (EVar "$sec$a") (EVar "$sec$b")))))) (DoLet false false (PVar "plus") (EApp (EVar "lexeme") (EApp (EApp (EVar "operator") (ELit (LChar "+"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))))) (DoLet false false (PVar "minus") (EApp (EVar "lexeme") (EApp (EApp (EVar "operator") (ELit (LChar "-"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))))) (DoExpr (EApp (EApp (EVar "chain") (EApp (EApp (EVar "chain") (EVar "factor")) (EApp (EApp (EVar "Parser.orElse") (EVar "times")) (EVar "over")))) (EApp (EApp (EVar "Parser.orElse") (EVar "plus")) (EVar "minus"))))))))
(DTest false "arithmetic with chain" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 7)))) (EApp (EApp (EVar "run") (EVar "arithmetic")) (ELit (LString "1 + 2 * 3")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 9)))) (EApp (EApp (EVar "run") (EVar "arithmetic")) (ELit (LString "(1 + 2) * 3")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 3)))) (EApp (EApp (EVar "run") (EVar "arithmetic")) (ELit (LString "10 - 4 - 3")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 2)))) (EApp (EApp (EVar "run") (EVar "arithmetic")) (ELit (LString "12 / 3 / 2")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 5: unexpected end of input, expected number or '('")))) (EApp (EApp (EVar "shown") (EVar "arithmetic")) (ELit (LString "1 + ")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 7: unexpected end of input, expected '*', '/', '+', '-' or ')'")))) (EApp (EApp (EVar "shown") (EVar "arithmetic")) (ELit (LString "(1 + 2")))))))
(DTest false "many reads 10,000 items" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 10000)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "deferMap") (EVar "length")) (EApp (EVar "many") (EApp (EVar "char") (ELit (LChar "a")))))) (EApp (EApp (EVar "String.repeat") (ELit (LInt 10000))) (ELit (LString "a"))))))
(DTest false "sepBy reads 10,000 items" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 10000)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "deferMap") (EVar "length")) (EApp (EApp (EVar "sepBy") (EVar "digit")) (EApp (EVar "char") (ELit (LChar ",")))))) (EBinOp "++" (ELit (LString "7")) (EApp (EApp (EVar "String.repeat") (ELit (LInt 9999))) (ELit (LString ",7")))))))
(DTest false "chain reads 10,000 operands" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 10000)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "chain") (EVar "digitValue")) (EApp (EApp (EVar "operator") (ELit (LChar "+"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))))) (EBinOp "++" (ELit (LString "1")) (EApp (EApp (EVar "String.repeat") (ELit (LInt 9999))) (ELit (LString "+1")))))))
(DTest false "an error after 10,000 lines has the right line" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 10001, column 1: unexpected 'x', expected 'a' or end of input")))) (EApp (EApp (EVar "shown") (EApp (EVar "many") (EApp (EApp (EVar "andThen") (EApp (EVar "char") (ELit (LChar "a")))) (EApp (EVar "char") (ELit (LChar "\n")))))) (EBinOp "++" (EApp (EApp (EVar "String.repeat") (ELit (LInt 10000))) (ELit (LString "a\n"))) (ELit (LString "x"))))))
(DProp false "string reads exactly its own text" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EApp (EVar "run") (EApp (EVar "string") (EVar "s"))) (EVar "s")) (EApp (EVar "Ok") (EVar "s"))))
(DProp false "capture of many anyChar is the whole input" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EApp (EVar "run") (EApp (EVar "capture") (EApp (EVar "many") (EVar "anyChar")))) (EVar "s")) (EApp (EVar "Ok") (EVar "s"))))
(DProp false "takeWhile agrees with list.takeWhile" ((pp "s" (TyCon "String"))) (EBlock (DoLet false false (PVar "digits") (EApp (EVar "String.fromChars") (EApp (EApp (EVar "List.takeWhile") (EVar "Char.isDigit")) (EApp (EVar "toList") (EApp (EVar "String.toChars") (EVar "s")))))) (DoLet false false (PVar "p") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "takeWhile") (EVar "Char.isDigit"))) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "anyChar"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "t"))))))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "run") (EVar "p")) (EVar "s")) (EApp (EVar "Ok") (EVar "digits"))))))
(DProp false "sepBy reads back a list of naturals" ((pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "naturals") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "n")))) (EVar "ns"))) (DoLet false false (PVar "text") (EApp (EApp (EVar "String.join") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "intToString")) (EVar "naturals")))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "run") (EApp (EApp (EVar "sepBy") (EVar "number")) (EApp (EVar "char") (ELit (LChar ","))))) (EVar "text")) (EApp (EVar "Ok") (EVar "naturals"))))))
(DProp false "chain with minus agrees with a left fold" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ds") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "n") (ELit (LInt 10))) (ELit (LInt 10))) (ELit (LInt 10))))) (EBinOp "::" (EVar "x") (EVar "xs")))) (DoLet false false (PVar "text") (EApp (EApp (EVar "String.join") (ELit (LString "-"))) (EApp (EApp (EVar "map") (EVar "intToString")) (EVar "ds")))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "run") (EApp (EApp (EVar "chain") (EVar "digitValue")) (EApp (EApp (EVar "operator") (ELit (LChar "-"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))))) (EVar "text")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "x") (ELit (LInt 10))) (ELit (LInt 10))) (ELit (LInt 10)))) (EApp (EApp (EVar "List.drop") (ELit (LInt 1))) (EVar "ds"))))))))
(DProp false "the error's line and column match a count over string.lines" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int"))) (pp "cut" (TyCon "Int"))) (EBlock (DoLet false false (PVar "pieces") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EIf (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 3))) (ELit (LInt 0))) (ELit (LString "\n")) (EIf (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LString "é")) (ELit (LString "a")))))) (EVar "ks"))) (DoLet false false (PVar "body") (EApp (EVar "String.concat") (EVar "pieces"))) (DoLet false false (PVar "at") (EBinOp "%" (EBinOp "+" (EBinOp "+" (EBinOp "%" (EVar "cut") (EBinOp "+" (EApp (EVar "String.length") (EVar "body")) (ELit (LInt 1)))) (EApp (EVar "String.length") (EVar "body"))) (ELit (LInt 1))) (EBinOp "+" (EApp (EVar "String.length") (EVar "body")) (ELit (LInt 1))))) (DoLet false false (PVar "text") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "String.take") (EVar "at")) (EVar "body")))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "String.drop") (EVar "at")) (EVar "body")))) (ELit (LString "")))) (DoLet false false (PVar "before") (EApp (EVar "String.lines") (EApp (EApp (EVar "String.take") (EVar "at")) (EVar "body")))) (DoLet false false (PVar "expectLine") (EApp (EVar "length") (EVar "before"))) (DoLet false false (PVar "expectColumn") (EBinOp "+" (EApp (EVar "String.length") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "List.last") (EVar "before")))) (ELit (LInt 1)))) (DoExpr (EMatch (EApp (EApp (EVar "failure") (EApp (EVar "many") (EApp (EVar "satisfy") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LChar "#"))))))) (EVar "text")) (arm (PCon "Some" (PVar "e")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "e") "offset") (EVar "at")) (EBinOp "==" (EFieldAccess (EVar "e") "line") (EVar "expectLine"))) (EBinOp "==" (EFieldAccess (EVar "e") "column") (EVar "expectColumn"))) (EBinOp "==" (EFieldAccess (EVar "e") "found") (EApp (EVar "Some") (ELit (LChar "#")))))) (arm (PCon "None") () (EVar "False"))))))
(DProp false "many of a parser that can read nothing terminates" ((pp "s" (TyCon "String"))) (EBinOp "|>" (EApp (EApp (EVar "run") (EApp (EApp (EVar "andThen") (EApp (EVar "many") (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "a"))))))) (EApp (EVar "takeWhile") (ELam (PWild) (EVar "True"))))) (EVar "s")) (EVar "isOk")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("parser") ((mem "ParseError" true) (mem "Parser" false) (mem "anyChar" false) (mem "attempt" false) (mem "between" false) (mem "capture" false) (mem "chain" false) (mem "char" false) (mem "choice" false) (mem "digit" false) (mem "eof" false) (mem "failWith" false) (mem "label" false) (mem "lookAhead" false) (mem "many" false) (mem "notFollowedBy" false) (mem "optional" false) (mem "recursive" false) (mem "run" false) (mem "satisfy" false) (mem "sepBy" false) (mem "sepBy1" false) (mem "some" false) (mem "spaces" false) (mem "string" false) (mem "takeWhile" false) (mem "takeWhile1" false))))
(DUse false (UseAlias ("parser") "Parser"))
(DUse false (UseAlias ("char") "Char"))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseAlias ("list") "List"))
(DUse false (UseAlias ("string") "String"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTypeSig false "shown" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "shown" ((PVar "p") (PVar "text")) (EMatch (EApp (EApp (EVar "run") (EVar "p")) (EVar "text")) (arm (PCon "Ok" PWild) () (EVar "None")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EApp (EMethodRef "display") (EVar "e"))))))
(DTypeSig false "failure" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ParseError")))))
(DFunDef false "failure" ((PVar "p") (PVar "text")) (EMatch (EApp (EApp (EVar "run") (EVar "p")) (EVar "text")) (arm (PCon "Ok" PWild) () (EVar "None")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EVar "e")))))
(DTypeSig false "andThen#shadow" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyFun (TyApp (TyCon "Parser") (TyVar "b")) (TyApp (TyCon "Parser") (TyVar "b")))))
(DFunDef false "andThen#shadow" ((PVar "p") (PVar "q")) (EApp (EApp (EMethodRef "deferThen") (EVar "p")) (ELam (PWild) (EVar "q"))))
(DTypeSig false "digitValue" (TyApp (TyCon "Parser") (TyCon "Int")))
(DFunDef false "digitValue" () (EApp (EApp (EMethodRef "deferMap") (ELam ((PVar "c")) (EBinOp "-" (EApp (EVar "Char.code") (EVar "c")) (ELit (LInt 48))))) (EVar "digit")))
(DTypeSig false "number" (TyApp (TyCon "Parser") (TyCon "Int")))
(DFunDef false "number" () (EApp (EApp (EVar "label") (ELit (LString "number"))) (EApp (EVar "attempt") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "takeWhile1") (EVar "Char.isDigit"))) (ELam ((PVar "ds")) (EMatch (EApp (EVar "Int.parse") (EVar "ds")) (arm (PCon "Some" (PVar "n")) () (EApp (EMethodRef "deferPure") (EVar "n"))) (arm (PCon "None") () (EApp (EVar "failWith") (ELit (LString "integer out of range"))))))))))
(DTypeSig false "operator" (TyFun (TyCon "Char") (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Parser") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "operator" ((PVar "c") (PVar "f")) (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (EVar "f"))) (EApp (EVar "char") (EVar "c"))))
(DTest false "satisfy reads one matching character and names nothing" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "Q")))) (EApp (EApp (EVar "run") (EApp (EVar "satisfy") (EVar "Char.isUpperAscii"))) (ELit (LString "Q")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'q'")))) (EApp (EApp (EVar "shown") (EApp (EVar "satisfy") (EVar "Char.isUpperAscii"))) (ELit (LString "q")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected end of input")))) (EApp (EApp (EVar "shown") (EApp (EVar "satisfy") (EVar "Char.isUpperAscii"))) (ELit (LString "")))))))
(DTest false "char expects the character in single quotes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "a")))) (EApp (EApp (EVar "run") (EApp (EVar "char") (ELit (LChar "a")))) (ELit (LString "a")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'b', expected 'a'")))) (EApp (EApp (EVar "shown") (EApp (EVar "char") (ELit (LChar "a")))) (ELit (LString "b")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected '\\n', expected ';'")))) (EApp (EApp (EVar "shown") (EApp (EVar "char") (ELit (LChar ";")))) (ELit (LString "\n")))))))
(DTest false "anyChar fails only at the end of the input" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "\n")))) (EApp (EApp (EVar "run") (EVar "anyChar")) (ELit (LString "\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected end of input")))) (EApp (EApp (EVar "shown") (EVar "anyChar")) (ELit (LString "")))))))
(DTest false "digit reads one ASCII digit" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "0")))) (EApp (EApp (EVar "run") (EVar "digit")) (ELit (LString "0")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "9")))) (EApp (EApp (EVar "run") (EVar "digit")) (ELit (LString "9")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'a', expected digit")))) (EApp (EApp (EVar "shown") (EVar "digit")) (ELit (LString "a")))))))
(DTest false "string is read as one unit" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "<=")))) (EApp (EApp (EVar "run") (EApp (EVar "string") (ELit (LString "<=")))) (ELit (LString "<=")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "")))) (EApp (EApp (EVar "run") (EApp (EVar "string") (ELit (LString "")))) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "ParseError" ((fa "offset" (ELit (LInt 0))) (fa "line" (ELit (LInt 1))) (fa "column" (ELit (LInt 1))) (fa "found" (EApp (EVar "Some") (ELit (LChar "<")))) (fa "expected" (EListLit (ELit (LString "\"<=\"")))) (fa "messages" (EListLit)))))) (EApp (EApp (EVar "failure") (EApp (EVar "string") (ELit (LString "<=")))) (ELit (LString "<x")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'a', expected \"abc\"")))) (EApp (EApp (EVar "shown") (EApp (EVar "string") (ELit (LString "abc")))) (ELit (LString "ab")))))))
(DTest false "takeWhile reads the longest run, possibly empty" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (ELit (LString "12")) (ELit (LString "ab"))))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "takeWhile") (EVar "Char.isDigit"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "takeWhile") (EVar "Char.isAlphaAscii"))) (ELam ((PVar "b")) (EApp (EMethodRef "deferPure") (ETuple (EVar "a") (EVar "b")))))))) (ELit (LString "12ab")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "")))) (EApp (EApp (EVar "run") (EApp (EVar "takeWhile") (EVar "Char.isDigit"))) (ELit (LString "")))))))
(DTest false "takeWhile1 needs one character" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "abc")))) (EApp (EApp (EVar "run") (EApp (EVar "takeWhile1") (EVar "Char.isAlphaAscii"))) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected '1'")))) (EApp (EApp (EVar "shown") (EApp (EVar "takeWhile1") (EVar "Char.isAlphaAscii"))) (ELit (LString "1")))))))
(DTest false "spaces skips whitespace, newlines included, and never fails" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "x")))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "andThen#shadow") (EVar "spaces")) (EApp (EVar "char") (ELit (LChar "x"))))) (ELit (LString " \t\n x")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "run") (EVar "spaces")) (ELit (LString "")))))))
(DTest false "eof inside a grammar" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "a")) (ELit (LString "b"))))) (EApp (EApp (EVar "run") (EApp (EVar "many") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "takeWhile1") (EVar "Char.isAlphaAscii"))) (ELam ((PVar "w")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Parser.orElse") (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "char") (ELit (LChar "\n")))) (EApp (EMethodRef "deferPure") (ELit LUnit)))) (EVar "eof"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "w")))))))) (ELit (LString "a\nb")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'x', expected end of input")))) (EApp (EApp (EVar "shown") (EVar "eof")) (ELit (LString "x")))))))
(DTest false "failWith fails with its message" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "ParseError" ((fa "offset" (ELit (LInt 2))) (fa "line" (ELit (LInt 1))) (fa "column" (ELit (LInt 3))) (fa "found" (EApp (EVar "Some") (ELit (LChar "c")))) (fa "expected" (EListLit)) (fa "messages" (EListLit (ELit (LString "stop here")))))))) (EApp (EApp (EVar "failure") (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "string") (ELit (LString "ab")))) (EAnnot (EApp (EVar "failWith") (ELit (LString "stop here"))) (TyApp (TyCon "Parser") (TyCon "Unit"))))) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: stop here; and here")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "string") (ELit (LString "ab")))) (EAnnot (EApp (EApp (EVar "Parser.orElse") (EApp (EVar "failWith") (ELit (LString "stop here")))) (EApp (EVar "failWith") (ELit (LString "and here")))) (TyApp (TyCon "Parser") (TyCon "Unit"))))) (ELit (LString "abc")))))))
(DTest false "orElse runs the second from where the first began" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "abd")))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "Parser.orElse") (EApp (EVar "string") (ELit (LString "abc")))) (EApp (EVar "string") (ELit (LString "abd"))))) (ELit (LString "abd")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "b")))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "Parser.orElse") (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "char") (ELit (LChar "a")))) (EApp (EVar "char") (ELit (LChar "x"))))) (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "char") (ELit (LChar "a")))) (EApp (EVar "char") (ELit (LChar "b")))))) (ELit (LString "ab")))))))
(DTest false "choice takes the first success" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "b")))) (EApp (EApp (EVar "run") (EApp (EVar "choice") (EListLit (EApp (EVar "string") (ELit (LString "a"))) (EApp (EVar "string") (ELit (LString "b"))) (EApp (EVar "string") (ELit (LString "bb")))))) (ELit (LString "b")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'z', expected \"a\" or \"b\"")))) (EApp (EApp (EVar "shown") (EApp (EVar "choice") (EListLit (EApp (EVar "string") (ELit (LString "a"))) (EApp (EVar "string") (ELit (LString "b")))))) (ELit (LString "z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'z'")))) (EApp (EApp (EVar "shown") (EAnnot (EApp (EVar "choice") (EListLit)) (TyApp (TyCon "Parser") (TyCon "Char")))) (ELit (LString "z")))))))
(DTest false "optional reads nothing when the parser fails" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EApp (EVar "Some") (ELit (LChar "-"))) (ELit (LChar "5"))))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "optional") (EApp (EVar "char") (ELit (LChar "-"))))) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "digit")) (ELam ((PVar "d")) (EApp (EMethodRef "deferPure") (ETuple (EVar "s") (EVar "d")))))))) (ELit (LString "-5")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EVar "None") (ELit (LChar "5"))))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "optional") (EApp (EVar "char") (ELit (LChar "-"))))) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "digit")) (ELam ((PVar "d")) (EApp (EMethodRef "deferPure") (ETuple (EVar "s") (EVar "d")))))))) (ELit (LString "5")))))))
(DTest false "many and some" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LChar "a")) (ELit (LChar "a"))))) (EApp (EApp (EVar "run") (EApp (EVar "many") (EApp (EVar "char") (ELit (LChar "a"))))) (ELit (LString "aa")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EApp (EVar "run") (EApp (EVar "many") (EApp (EVar "char") (ELit (LChar "a"))))) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LChar "a"))))) (EApp (EApp (EVar "run") (EApp (EVar "some") (EApp (EVar "char") (ELit (LChar "a"))))) (ELit (LString "a")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'b', expected 'a'")))) (EApp (EApp (EVar "shown") (EApp (EVar "some") (EApp (EVar "char") (ELit (LChar "a"))))) (ELit (LString "b")))))))
(DTest false "many stops on a parser that succeeds without reading" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EApp (EVar "run") (EApp (EVar "many") (EApp (EVar "takeWhile") (EVar "Char.isDigit")))) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EApp (EVar "Some") (ELit (LChar "a"))) (EApp (EVar "Some") (ELit (LChar "a")))))) (EApp (EApp (EVar "run") (EApp (EVar "many") (EApp (EVar "optional") (EApp (EVar "char") (ELit (LChar "a")))))) (ELit (LString "aa")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "12"))))) (EApp (EApp (EVar "run") (EApp (EVar "many") (EApp (EVar "takeWhile") (EVar "Char.isDigit")))) (ELit (LString "12")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EApp (EVar "run") (EApp (EVar "many") (EApp (EVar "lookAhead") (EVar "anyChar")))) (ELit (LString "")))))))
(DTest false "sepBy and sepBy1 leave a trailing separator unread" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "sepBy") (EVar "digit")) (EApp (EVar "char") (ELit (LChar ","))))) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LChar "1"))))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "sepBy1") (EVar "digit")) (EApp (EVar "char") (ELit (LChar ","))))) (ELit (LString "1")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EListLit (ELit (LChar "1")) (ELit (LChar "2"))) (ELit (LChar ","))))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy") (EVar "digit")) (EApp (EVar "char") (ELit (LChar ","))))) (ELam ((PVar "xs")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "char") (ELit (LChar ",")))) (ELam ((PVar "c")) (EApp (EMethodRef "deferPure") (ETuple (EVar "xs") (EVar "c")))))))) (ELit (LString "1,2,")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'x', expected digit")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "sepBy1") (EVar "digit")) (EApp (EVar "char") (ELit (LChar ","))))) (ELit (LString "x")))))))
(DTest false "between" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "7")))) (EApp (EApp (EVar "run") (EApp (EApp (EApp (EVar "between") (EApp (EVar "char") (ELit (LChar "[")))) (EApp (EVar "char") (ELit (LChar "]")))) (EVar "digit"))) (ELit (LString "[7]")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected ')', expected ']'")))) (EApp (EApp (EVar "shown") (EApp (EApp (EApp (EVar "between") (EApp (EVar "char") (ELit (LChar "[")))) (EApp (EVar "char") (ELit (LChar "]")))) (EVar "digit"))) (ELit (LString "[7)")))))))
(DTest false "chain combines from the left" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 4)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "chain") (EVar "digitValue")) (EApp (EApp (EVar "operator") (ELit (LChar "-"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))))) (ELit (LString "9-2-3")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 5)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "chain") (EVar "digitValue")) (EApp (EApp (EVar "operator") (ELit (LChar "-"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))))) (ELit (LString "5")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 1)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "chain") (EVar "digitValue")) (EApp (EApp (EVar "operator") (ELit (LChar "^"))) (ELam ((PVar "a") (PVar "b")) (EBinOp "+" (EBinOp "*" (EVar "a") (ELit (LInt 10))) (EVar "b")))))) (ELit (LString "0^0^1")))))))
(DTest false "chain needs an operand after an operator" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected end of input, expected digit")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "chain") (EVar "digitValue")) (EApp (EApp (EVar "operator") (ELit (LChar "-"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))))) (ELit (LString "1-")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected 'x', expected digit")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "chain") (EVar "digitValue")) (EApp (EApp (EVar "operator") (ELit (LChar "-"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))))) (ELit (LString "1-x")))))))
(DTest false "lookAhead reads nothing" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (ELit (LChar "a")) (ELit (LChar "a"))))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "lookAhead") (EVar "anyChar"))) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "anyChar")) (ELam ((PVar "y")) (EApp (EMethodRef "deferPure") (ETuple (EVar "x") (EVar "y")))))))) (ELit (LString "a")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 2: unexpected 'x', expected 'b'")))) (EApp (EApp (EVar "shown") (EApp (EVar "lookAhead") (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "string") (ELit (LString "a")))) (EApp (EVar "char") (ELit (LChar "b")))))) (ELit (LString "ax")))))))
(DTest false "notFollowedBy ends a keyword" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "if")))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "string") (ELit (LString "if")))) (ELam ((PVar "k")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "notFollowedBy") (EApp (EVar "satisfy") (EVar "Char.isAlphaAscii")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "k"))))))) (ELit (LString "if")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected 'x'")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "string") (ELit (LString "if")))) (EApp (EVar "notFollowedBy") (EApp (EVar "satisfy") (EVar "Char.isAlphaAscii"))))) (ELit (LString "ifx")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "ifx")))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "Parser.orElse") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "string") (ELit (LString "if")))) (ELam ((PVar "k")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "notFollowedBy") (EApp (EVar "satisfy") (EVar "Char.isAlphaAscii")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "k"))))))) (EApp (EVar "takeWhile1") (EVar "Char.isAlphaAscii")))) (ELit (LString "ifx")))))))
(DTest false "capture returns the text read" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "-12")))) (EApp (EApp (EVar "run") (EApp (EVar "capture") (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "optional") (EApp (EVar "char") (ELit (LChar "-"))))) (EApp (EVar "some") (EVar "digit"))))) (ELit (LString "-12")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "")))) (EApp (EApp (EVar "run") (EApp (EVar "capture") (EApp (EVar "many") (EVar "digit")))) (ELit (LString "")))))))
(DData Private "Value" () ((variant "Num" (ConPos (TyCon "Int"))) (variant "Items" (ConPos (TyApp (TyCon "List") (TyCon "Value"))))) ())
(DImpl true "Eq" ((TyCon "Value")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Num" (PVar "$der$a0")) (PCon "Num" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Items" (PVar "$der$a0")) (PCon "Items" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Value")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Num" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Num ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Items" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Items ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "value" (TyApp (TyCon "Parser") (TyCon "Value")))
(DFunDef false "value" () (EApp (EVar "recursive") (ELam ((PVar "self")) (EBlock (DoLet false false (PVar "items") (EApp (EApp (EApp (EVar "between") (EApp (EVar "char") (ELit (LChar "[")))) (EApp (EVar "char") (ELit (LChar "]")))) (EApp (EApp (EVar "sepBy") (EVar "self")) (EApp (EVar "char") (ELit (LChar ",")))))) (DoExpr (EApp (EApp (EVar "Parser.orElse") (EApp (EApp (EMethodRef "deferMap") (EVar "Num")) (EVar "digitValue"))) (EApp (EApp (EMethodRef "deferMap") (EVar "Items")) (EVar "items"))))))))
(DTest false "the farthest failure inside a nested list is reported" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Items") (EListLit (EApp (EVar "Num") (ELit (LInt 1))) (EApp (EVar "Items") (EListLit (EApp (EVar "Num") (ELit (LInt 2))) (EApp (EVar "Num") (ELit (LInt 3))))) (EApp (EVar "Items") (EListLit)))))) (EApp (EApp (EVar "run") (EVar "value")) (ELit (LString "[1,[2,3],[]]")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "ParseError" ((fa "offset" (ELit (LInt 6))) (fa "line" (ELit (LInt 1))) (fa "column" (ELit (LInt 7))) (fa "found" (EApp (EVar "Some") (ELit (LChar "x")))) (fa "expected" (EListLit (ELit (LString "digit")) (ELit (LString "'['")))) (fa "messages" (EListLit)))))) (EApp (EApp (EVar "failure") (EVar "value")) (ELit (LString "[1,[2,x]]")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 7: unexpected 'x', expected digit or '['")))) (EApp (EApp (EVar "shown") (EVar "value")) (ELit (LString "[1,[2,x]]")))))))
(DTest false "a succeeding alternative does not hide a deeper failure" (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "optional") (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "char") (ELit (LChar "a")))) (EApp (EVar "char") (ELit (LChar "b")))))) (ELam (PWild) (EApp (EVar "char") (ELit (LChar "c")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 2: unexpected 'x', expected 'b'")))) (EApp (EApp (EVar "shown") (EVar "p")) (ELit (LString "ax")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "c")))) (EApp (EApp (EVar "run") (EVar "p")) (ELit (LString "abc")))))))))
(DTest false "the failure that stopped a many competes with the next one" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected 'x', expected digit or end of input")))) (EApp (EApp (EVar "shown") (EApp (EVar "many") (EVar "digit"))) (ELit (LString "12x")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected 'x', expected ',' or ']'")))) (EApp (EApp (EVar "shown") (EApp (EApp (EApp (EVar "between") (EApp (EVar "char") (ELit (LChar "[")))) (EApp (EVar "char") (ELit (LChar "]")))) (EApp (EApp (EVar "sepBy") (EVar "digit")) (EApp (EVar "char") (ELit (LChar ",")))))) (ELit (LString "[1x")))))))
(DTest false "a trailing separator is reported where the item is missing" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 5: unexpected end of input, expected digit")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "sepBy1") (EVar "digit")) (EApp (EVar "char") (ELit (LChar ","))))) (ELit (LString "1,2,")))))
(DTest false "failures at the same position merge, in first-seen order, once" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'z', expected 'a' or digit")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "Parser.orElse") (EApp (EVar "char") (ELit (LChar "a")))) (EVar "digit"))) (ELit (LString "z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'z', expected digit or 'a'")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "Parser.orElse") (EVar "digit")) (EApp (EVar "char") (ELit (LChar "a"))))) (ELit (LString "z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "ParseError" ((fa "offset" (ELit (LInt 0))) (fa "line" (ELit (LInt 1))) (fa "column" (ELit (LInt 1))) (fa "found" (EApp (EVar "Some") (ELit (LChar "z")))) (fa "expected" (EListLit (ELit (LString "digit")) (ELit (LString "'a'")) (ELit (LString "'b'")))) (fa "messages" (EListLit)))))) (EApp (EApp (EVar "failure") (EApp (EVar "choice") (EListLit (EVar "digit") (EApp (EVar "char") (ELit (LChar "a"))) (EVar "digit") (EApp (EVar "char") (ELit (LChar "b"))) (EApp (EVar "char") (ELit (LChar "a")))))) (ELit (LString "z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'z', expected 'a', 'b' or 'c'")))) (EApp (EApp (EVar "shown") (EApp (EVar "choice") (EListLit (EApp (EVar "char") (ELit (LChar "a"))) (EApp (EVar "char") (ELit (LChar "b"))) (EApp (EVar "char") (ELit (LChar "c")))))) (ELit (LString "z")))))))
(DTest false "a shallower failure loses to a deeper one, whichever came first" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected 'x', expected 'c'")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "Parser.orElse") (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "string") (ELit (LString "ab")))) (EApp (EVar "char") (ELit (LChar "c"))))) (EApp (EVar "char") (ELit (LChar "q"))))) (ELit (LString "abx")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected 'x', expected 'c'")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "Parser.orElse") (EApp (EVar "char") (ELit (LChar "q")))) (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "string") (ELit (LString "ab")))) (EApp (EVar "char") (ELit (LChar "c")))))) (ELit (LString "abx")))))))
(DTest false "labels on both sides of a tie are kept" (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "label") (ELit (LString "name"))) (EApp (EVar "takeWhile1") (EVar "Char.isAlphaAscii")))) (DoLet false false (PVar "count") (EApp (EApp (EVar "label") (ELit (LString "count"))) (EApp (EVar "takeWhile1") (EVar "Char.isDigit")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected '?', expected name or count")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "Parser.orElse") (EVar "name")) (EDictApp "count"))) (ELit (LString "?")))))))
(DTest false "label replaces expectations only at its start" (EBlock (DoLet false false (PVar "pair") (EApp (EApp (EVar "label") (ELit (LString "pair"))) (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "char") (ELit (LChar "(")))) (EApp (EVar "char") (ELit (LChar ")")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'x', expected pair")))) (EApp (EApp (EVar "shown") (EVar "pair")) (ELit (LString "x")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 2: unexpected 'x', expected ')'")))) (EApp (EApp (EVar "shown") (EVar "pair")) (ELit (LString "(x")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected '5', expected sign or 'x'")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "andThen#shadow") (EApp (EApp (EVar "label") (ELit (LString "sign"))) (EApp (EVar "optional") (EApp (EVar "char") (ELit (LChar "-")))))) (EApp (EVar "char") (ELit (LChar "x"))))) (ELit (LString "5")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected 'x', expected sign or digit")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "andThen#shadow") (EApp (EApp (EVar "label") (ELit (LString "sign"))) (EApp (EVar "optional") (EApp (EVar "char") (ELit (LChar "-")))))) (EVar "digit"))) (ELit (LString "x")))))))))
(DTest false "attempt reports a partly read token at its start" (EBlock (DoLet false false (PVar "lessEq") (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "char") (ELit (LChar "<")))) (EApp (EVar "char") (ELit (LChar "="))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 2: unexpected 'x', expected '=' or '-'")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "Parser.orElse") (EVar "lessEq")) (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "char") (ELit (LChar "<")))) (EApp (EVar "char") (ELit (LChar "-")))))) (ELit (LString "<x")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected '<', expected '='")))) (EApp (EApp (EVar "shown") (EApp (EVar "attempt") (EVar "lessEq"))) (ELit (LString "<x")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 1: unexpected '<', expected \"<=\" or digit")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "Parser.orElse") (EApp (EApp (EVar "label") (ELit (LString "\"<=\""))) (EApp (EVar "attempt") (EVar "lessEq")))) (EVar "digit"))) (ELit (LString "<x")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "=")))) (EApp (EApp (EVar "run") (EApp (EVar "attempt") (EVar "lessEq"))) (ELit (LString "<=")))))))))
(DTest false "attempt moves a message to the token's start" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 42)))) (EApp (EApp (EVar "run") (EVar "number")) (ELit (LString "42")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "ParseError" ((fa "offset" (ELit (LInt 2))) (fa "line" (ELit (LInt 1))) (fa "column" (ELit (LInt 3))) (fa "found" (EApp (EVar "Some") (ELit (LChar "9")))) (fa "expected" (EListLit (ELit (LString "number")))) (fa "messages" (EListLit (ELit (LString "integer out of range")))))))) (EApp (EApp (EVar "failure") (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "string") (ELit (LString "x=")))) (EVar "number"))) (ELit (LString "x=99999999999999999999999")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: integer out of range")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "string") (ELit (LString "x=")))) (EVar "number"))) (ELit (LString "x=99999999999999999999999")))))))
(DTest false "run refuses input left over" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "ParseError" ((fa "offset" (ELit (LInt 2))) (fa "line" (ELit (LInt 1))) (fa "column" (ELit (LInt 3))) (fa "found" (EApp (EVar "Some") (ELit (LChar "c")))) (fa "expected" (EListLit (ELit (LString "end of input")))) (fa "messages" (EListLit)))))) (EApp (EApp (EVar "failure") (EApp (EVar "string") (ELit (LString "ab")))) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected 'c', expected end of input")))) (EApp (EApp (EVar "shown") (EApp (EVar "string") (ELit (LString "ab")))) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "abc")))) (EApp (EApp (EVar "run") (EApp (EVar "string") (ELit (LString "abc")))) (ELit (LString "abc")))))))
(DTest false "lines and columns count from one" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "ParseError" ((fa "offset" (ELit (LInt 6))) (fa "line" (ELit (LInt 3))) (fa "column" (ELit (LInt 2))) (fa "found" (EApp (EVar "Some") (ELit (LChar "x")))) (fa "expected" (EListLit (ELit (LString "'b'")))) (fa "messages" (EListLit)))))) (EApp (EApp (EVar "failure") (EApp (EApp (EVar "andThen#shadow") (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "string") (ELit (LString "ab\na\n")))) (EApp (EVar "string") (ELit (LString "a"))))) (EApp (EVar "char") (ELit (LChar "b"))))) (ELit (LString "ab\na\nax")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 2, column 1: unexpected end of input, expected digit")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "char") (ELit (LChar "\n")))) (EVar "digit"))) (ELit (LString "\n")))))))
(DTest false "positions count characters, not bytes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "ParseError" ((fa "offset" (ELit (LInt 2))) (fa "line" (ELit (LInt 1))) (fa "column" (ELit (LInt 3))) (fa "found" (EApp (EVar "Some") (ELit (LChar "l")))) (fa "expected" (EListLit (ELit (LString "'x'")))) (fa "messages" (EListLit)))))) (EApp (EApp (EVar "failure") (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "string") (ELit (LString "hé")))) (EApp (EVar "char") (ELit (LChar "x"))))) (ELit (LString "héllo")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 2, column 3: unexpected '→', expected digit")))) (EApp (EApp (EVar "shown") (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "string") (ELit (LString "é\nüö")))) (EVar "digit"))) (ELit (LString "é\nüö→")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "héllo")))) (EApp (EApp (EVar "run") (EApp (EVar "capture") (EApp (EVar "many") (EVar "anyChar")))) (ELit (LString "héllo")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "→→")))) (EApp (EApp (EVar "run") (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "→")))))) (ELit (LString "→→")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LChar "é")))) (EApp (EApp (EVar "run") (EApp (EVar "char") (ELit (LChar "é")))) (ELit (LString "é")))))))
(DTest false "recursive parsers nest" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 3)))) (EApp (EApp (EVar "run") (EApp (EVar "recursive") (ELam ((PVar "self")) (EApp (EApp (EVar "Parser.orElse") (EApp (EApp (EMethodRef "deferMap") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "between") (EApp (EVar "char") (ELit (LChar "(")))) (EApp (EVar "char") (ELit (LChar ")")))) (EVar "self")))) (EApp (EMethodRef "deferPure") (ELit (LInt 0))))))) (ELit (LString "((()))")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 3: unexpected ']', expected '(' or ')'")))) (EApp (EApp (EVar "shown") (EApp (EVar "recursive") (ELam ((PVar "self")) (EApp (EApp (EVar "Parser.orElse") (EApp (EApp (EMethodRef "deferMap") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "between") (EApp (EVar "char") (ELit (LChar "(")))) (EApp (EVar "char") (ELit (LChar ")")))) (EVar "self")))) (EApp (EMethodRef "deferPure") (ELit (LInt 0))))))) (ELit (LString "((]")))))))
(DTypeSig false "blanks" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "blanks" () (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar " "))))))
(DTypeSig false "entry" (TyApp (TyCon "Parser") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "entry" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "takeWhile1") (EVar "Char.isAlphaNumAscii"))) (ELam ((PVar "key")) (EApp (EApp (EVar "$core.deferThen") (EVar "blanks")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "char") (ELit (LChar "=")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "blanks")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LChar "\n")))))) (ELam ((PVar "value")) (EApp (EMethodRef "deferPure") (ETuple (EVar "key") (EVar "value"))))))))))))))
(DTypeSig false "config" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "config" () (EApp (EApp (EVar "sepBy") (EVar "entry")) (EApp (EVar "char") (ELit (LChar "\n")))))
(DTest false "key = value lines, the module header's example" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ETuple (ELit (LString "name")) (ELit (LString "medaka"))) (ETuple (ELit (LString "level")) (ELit (LString "3")))))) (EApp (EApp (EVar "run") (EVar "config")) (ELit (LString "name = medaka\nlevel = 3")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 2, column 7: unexpected '3', expected '='")))) (EApp (EApp (EVar "shown") (EVar "config")) (ELit (LString "name = medaka\nlevel 3")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EApp (EVar "run") (EVar "config")) (ELit (LString "")))))))
(DTypeSig false "lexeme" (TyFun (TyApp (TyCon "Parser") (TyVar "a")) (TyApp (TyCon "Parser") (TyVar "a"))))
(DFunDef false "lexeme" ((PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "p")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "blanks")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "x")))))))
(DTypeSig false "symbol" (TyFun (TyCon "Char") (TyApp (TyCon "Parser") (TyCon "Char"))))
(DFunDef false "symbol" ((PVar "c")) (EApp (EVar "lexeme") (EApp (EVar "char") (EVar "c"))))
(DTypeSig false "arithmetic" (TyApp (TyCon "Parser") (TyCon "Int")))
(DFunDef false "arithmetic" () (EApp (EVar "recursive") (ELam ((PVar "self")) (EBlock (DoLet false false (PVar "factor") (EApp (EApp (EVar "Parser.orElse") (EApp (EVar "lexeme") (EVar "number"))) (EApp (EApp (EApp (EVar "between") (EApp (EVar "symbol") (ELit (LChar "(")))) (EApp (EVar "symbol") (ELit (LChar ")")))) (EVar "self")))) (DoLet false false (PVar "times") (EApp (EVar "lexeme") (EApp (EApp (EVar "operator") (ELit (LChar "*"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "*" (EVar "$sec$a") (EVar "$sec$b")))))) (DoLet false false (PVar "over") (EApp (EVar "lexeme") (EApp (EApp (EVar "operator") (ELit (LChar "/"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "/" (EVar "$sec$a") (EVar "$sec$b")))))) (DoLet false false (PVar "plus") (EApp (EVar "lexeme") (EApp (EApp (EVar "operator") (ELit (LChar "+"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))))) (DoLet false false (PVar "minus") (EApp (EVar "lexeme") (EApp (EApp (EVar "operator") (ELit (LChar "-"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))))) (DoExpr (EApp (EApp (EVar "chain") (EApp (EApp (EVar "chain") (EVar "factor")) (EApp (EApp (EVar "Parser.orElse") (EVar "times")) (EVar "over")))) (EApp (EApp (EVar "Parser.orElse") (EVar "plus")) (EVar "minus"))))))))
(DTest false "arithmetic with chain" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 7)))) (EApp (EApp (EVar "run") (EVar "arithmetic")) (ELit (LString "1 + 2 * 3")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 9)))) (EApp (EApp (EVar "run") (EVar "arithmetic")) (ELit (LString "(1 + 2) * 3")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 3)))) (EApp (EApp (EVar "run") (EVar "arithmetic")) (ELit (LString "10 - 4 - 3")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 2)))) (EApp (EApp (EVar "run") (EVar "arithmetic")) (ELit (LString "12 / 3 / 2")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 5: unexpected end of input, expected number or '('")))) (EApp (EApp (EVar "shown") (EVar "arithmetic")) (ELit (LString "1 + ")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 1, column 7: unexpected end of input, expected '*', '/', '+', '-' or ')'")))) (EApp (EApp (EVar "shown") (EVar "arithmetic")) (ELit (LString "(1 + 2")))))))
(DTest false "many reads 10,000 items" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 10000)))) (EApp (EApp (EVar "run") (EApp (EApp (EMethodRef "deferMap") (EMethodRef "length")) (EApp (EVar "many") (EApp (EVar "char") (ELit (LChar "a")))))) (EApp (EApp (EVar "String.repeat") (ELit (LInt 10000))) (ELit (LString "a"))))))
(DTest false "sepBy reads 10,000 items" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 10000)))) (EApp (EApp (EVar "run") (EApp (EApp (EMethodRef "deferMap") (EMethodRef "length")) (EApp (EApp (EVar "sepBy") (EVar "digit")) (EApp (EVar "char") (ELit (LChar ",")))))) (EBinOp "++" (ELit (LString "7")) (EApp (EApp (EVar "String.repeat") (ELit (LInt 9999))) (ELit (LString ",7")))))))
(DTest false "chain reads 10,000 operands" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 10000)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "chain") (EVar "digitValue")) (EApp (EApp (EVar "operator") (ELit (LChar "+"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))))) (EBinOp "++" (ELit (LString "1")) (EApp (EApp (EVar "String.repeat") (ELit (LInt 9999))) (ELit (LString "+1")))))))
(DTest false "an error after 10,000 lines has the right line" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "line 10001, column 1: unexpected 'x', expected 'a' or end of input")))) (EApp (EApp (EVar "shown") (EApp (EVar "many") (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "char") (ELit (LChar "a")))) (EApp (EVar "char") (ELit (LChar "\n")))))) (EBinOp "++" (EApp (EApp (EVar "String.repeat") (ELit (LInt 10000))) (ELit (LString "a\n"))) (ELit (LString "x"))))))
(DProp false "string reads exactly its own text" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EApp (EVar "run") (EApp (EVar "string") (EVar "s"))) (EVar "s")) (EApp (EVar "Ok") (EVar "s"))))
(DProp false "capture of many anyChar is the whole input" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EApp (EVar "run") (EApp (EVar "capture") (EApp (EVar "many") (EVar "anyChar")))) (EVar "s")) (EApp (EVar "Ok") (EVar "s"))))
(DProp false "takeWhile agrees with list.takeWhile" ((pp "s" (TyCon "String"))) (EBlock (DoLet false false (PVar "digits") (EApp (EVar "String.fromChars") (EApp (EApp (EVar "List.takeWhile") (EVar "Char.isDigit")) (EApp (EMethodRef "toList") (EApp (EVar "String.toChars") (EVar "s")))))) (DoLet false false (PVar "p") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "takeWhile") (EVar "Char.isDigit"))) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EVar "anyChar"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "t"))))))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "run") (EVar "p")) (EVar "s")) (EApp (EVar "Ok") (EVar "digits"))))))
(DProp false "sepBy reads back a list of naturals" ((pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "naturals") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "n")))) (EVar "ns"))) (DoLet false false (PVar "text") (EApp (EApp (EVar "String.join") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EVar "naturals")))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "run") (EApp (EApp (EVar "sepBy") (EVar "number")) (EApp (EVar "char") (ELit (LChar ","))))) (EVar "text")) (EApp (EVar "Ok") (EVar "naturals"))))))
(DProp false "chain with minus agrees with a left fold" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ds") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "n") (ELit (LInt 10))) (ELit (LInt 10))) (ELit (LInt 10))))) (EBinOp "::" (EVar "x") (EVar "xs")))) (DoLet false false (PVar "text") (EApp (EApp (EVar "String.join") (ELit (LString "-"))) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EVar "ds")))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "run") (EApp (EApp (EVar "chain") (EVar "digitValue")) (EApp (EApp (EVar "operator") (ELit (LChar "-"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))))) (EVar "text")) (EApp (EVar "Ok") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "x") (ELit (LInt 10))) (ELit (LInt 10))) (ELit (LInt 10)))) (EApp (EApp (EVar "List.drop") (ELit (LInt 1))) (EVar "ds"))))))))
(DProp false "the error's line and column match a count over string.lines" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int"))) (pp "cut" (TyCon "Int"))) (EBlock (DoLet false false (PVar "pieces") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EIf (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 3))) (ELit (LInt 0))) (ELit (LString "\n")) (EIf (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LString "é")) (ELit (LString "a")))))) (EVar "ks"))) (DoLet false false (PVar "body") (EApp (EVar "String.concat") (EVar "pieces"))) (DoLet false false (PVar "at") (EBinOp "%" (EBinOp "+" (EBinOp "+" (EBinOp "%" (EVar "cut") (EBinOp "+" (EApp (EVar "String.length") (EVar "body")) (ELit (LInt 1)))) (EApp (EVar "String.length") (EVar "body"))) (ELit (LInt 1))) (EBinOp "+" (EApp (EVar "String.length") (EVar "body")) (ELit (LInt 1))))) (DoLet false false (PVar "text") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "String.take") (EVar "at")) (EVar "body")))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "String.drop") (EVar "at")) (EVar "body")))) (ELit (LString "")))) (DoLet false false (PVar "before") (EApp (EVar "String.lines") (EApp (EApp (EVar "String.take") (EVar "at")) (EVar "body")))) (DoLet false false (PVar "expectLine") (EApp (EMethodRef "length") (EVar "before"))) (DoLet false false (PVar "expectColumn") (EBinOp "+" (EApp (EVar "String.length") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "List.last") (EVar "before")))) (ELit (LInt 1)))) (DoExpr (EMatch (EApp (EApp (EVar "failure") (EApp (EVar "many") (EApp (EVar "satisfy") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LChar "#"))))))) (EVar "text")) (arm (PCon "Some" (PVar "e")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "e") "offset") (EVar "at")) (EBinOp "==" (EFieldAccess (EVar "e") "line") (EVar "expectLine"))) (EBinOp "==" (EFieldAccess (EVar "e") "column") (EVar "expectColumn"))) (EBinOp "==" (EFieldAccess (EVar "e") "found") (EApp (EVar "Some") (ELit (LChar "#")))))) (arm (PCon "None") () (EVar "False"))))))
(DProp false "many of a parser that can read nothing terminates" ((pp "s" (TyCon "String"))) (EBinOp "|>" (EApp (EApp (EVar "run") (EApp (EApp (EVar "andThen#shadow") (EApp (EVar "many") (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "a"))))))) (EApp (EVar "takeWhile") (ELam (PWild) (EVar "True"))))) (EVar "s")) (EVar "isOk")))
