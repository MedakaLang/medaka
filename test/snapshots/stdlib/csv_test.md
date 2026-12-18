# META
source_lines=442
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/csv.mdk`: the reading rules, the writing rules, and the
-- round trip between them.

import csv.{parse, parseWith, parseWithLines, render, renderWith}
import list.{last, zip}
import math.{floorMod}
import string.{chars, concat, repeat, take}
import test.{
  Expectation,
  expectEach,
  expectEqual,
  expectErrContains,
  expectTextContainsAll,
  pass,
}

-- # Reading

test "plain rows" =
  expectEqual (Ok [["a", "b"], ["1", "2"]]) (parse "a,b\n1,2\n")

test "empty fields are kept" = expectEach [
  ("middle", expectEqual (Ok [["a", "", "b"]]) (parse "a,,b\n")),
  ("only a delimiter", expectEqual (Ok [["", ""]]) (parse ",\n")),
  ("trailing delimiter", expectEqual (Ok [["a", ""]]) (parse "a,\n")),
]

test "quoted fields hold the delimiter, doubled quotes and line breaks" = expectEach
  [
    ("delimiter", expectEqual (Ok [["a,b", "c"]]) (parse "\"a,b\",c\n")),
    (
      "doubled quote",
      expectEqual (Ok [["say \"hi\""]]) (parse "\"say \"\"hi\"\"\"\n"),
    ),
    ("LF kept", expectEqual (Ok [["a\nb", "c"]]) (parse "\"a\nb\",c\n")),
    (
      "CRLF kept",
      expectEqual (Ok [["a\r\nb", "c"]]) (parse "\"a\r\nb\",c\r\n"),
    ),
    ("empty line inside", expectEqual (Ok [["a\n\nb"]]) (parse "\"a\n\nb\"\n")),
  ]

test "both line endings end a row, and a final one adds no row" = expectEach [
  ("LF", expectEqual (Ok [["a"], ["b"]]) (parse "a\nb\n")),
  ("CRLF", expectEqual (Ok [["a"], ["b"]]) (parse "a\r\nb\r\n")),
  ("no final break", expectEqual (Ok [["a"], ["b"]]) (parse "a\nb")),
  ("empty input", expectEqual (Ok []) (parse "")),
  (
    "empty line is the empty row",
    expectEqual (Ok [["a"], [], ["b"]]) (parse "a\n\nb\n"),
  ),
]

test "whitespace and stray quotes in unquoted fields are kept" = expectEach [
  ("spaces", expectEqual (Ok [[" a ", " b "]]) (parse " a , b \n")),
  ("quote inside", expectEqual (Ok [["ab\"c", "d"]]) (parse "ab\"c,d\n")),
  ("quote after a space", expectEqual (Ok [[" \"b\""]]) (parse " \"b\"\n")),
]

test "text after a closing quote joins the field" = expectEach [
  ("letter", expectEqual (Ok [["ab", "c"]]) (parse "\"a\"b,c\n")),
  (
    "later quote is literal",
    expectEqual (Ok [["ab\"c\"", "d"]]) (parse "\"a\"b\"c\",d\n"),
  ),
]

test "a lone CR is an ordinary character" =
  expectEqual (Ok [["a\rb", "c"]]) (parse "a\rb,c\n")

test "TSV reads quoting too" = expectEach [
  ("plain", expectEqual (Ok [["a", "b"]]) (parseWith '\t' "a\tb\n")),
  (
    "quoted tab",
    expectEqual (Ok [["x\ty", "z"]]) (parseWith '\t' "\"x\ty\"\tz\n"),
  ),
  ("comma is data", expectEqual (Ok [["a,b", "c"]]) (parseWith '\t' "a,b\tc\n")),
]

test "an unterminated quote names the line it opened on" = expectEach [
  (
    "line 1",
    expectEqual (Err "line 1: unterminated quoted field") (parse "a,\"b"),
  ),
  (
    "line 2",
    expectEqual
      (Err "line 2: unterminated quoted field")
      (parse "x\ny,\"b\nc\n"),
  ),
  (
    "opened earlier",
    expectEqual (Err "line 1: unterminated quoted field") (parse "\"a\nb\nc\n"),
  ),
  (
    "lone quote",
    expectEqual (Err "line 1: unterminated quoted field") (parse "\""),
  ),
  (
    "doubled quote at end",
    expectEqual (Err "line 1: unterminated quoted field") (parse "\"a\"\""),
  ),
]

test "a delimiter that is a quote, LF or CR is refused" = expectEach [
  ("quote", expectErrContains "double quote" (parseWith '"' "a")),
  ("LF", expectErrContains "line feed" (parseWith '\n' "a")),
  ("CR", expectErrContains "carriage return" (parseWith '\r' "a")),
]

-- # Writing

test "a field is quoted only when it has to be" = expectEach [
  ("plain", expectEqual "a,b c\n" (render [["a", "b c"]])),
  ("delimiter", expectEqual "\"a,b\",\n" (render [["a,b", ""]])),
  ("quote", expectEqual "\"say \"\"hi\"\"\"\n" (render [["say \"hi\""]])),
  ("LF", expectEqual "\"a\nb\",c\n" (render [["a\nb", "c"]])),
  ("CR", expectEqual "\"a\rb\"\n" (render [["a\rb"]])),
  ("tab is plain for CSV", expectEqual "a\tb\n" (render [["a\tb"]])),
]

test "TSV quotes the tab, not the comma" =
  expectEqual "a,b\t\"x\ty\"\n" (renderWith '\t' [["a,b", "x\ty"]])

test "every row ends in LF, never CRLF" =
  expectEqual "a\nb\n" (render [["a"], ["b"]])

test "a row of one empty field is written quoted, the empty row is not" = expectEach
  [
    ("single empty field", expectEqual "\"\"\n" (render [[""]])),
    ("empty row", expectEqual "\n" (render [[]])),
    ("single empty field reads back", expectEqual (Ok [[""]]) (parse "\"\"\n")),
    ("empty row reads back", expectEqual (Ok [[]]) (parse "\n")),
    ("two empty fields", expectEqual ",\n" (render [["", ""]])),
  ]

-- # Round trips

fragment : Int -> String
fragment i = match floorMod i 8
  0 => "a"
  1 => ","
  2 => "\""
  3 => "\r"
  4 => "\n"
  5 => ""
  6 => " "
  _ => "\t"

tableOf : List (List (List Int)) -> List (List String)
tableOf rows = map (row => map (f => concat (map fragment f)) row) rows

prop "parse undoes render, for fields holding delimiters, quotes, CR and LF" (rows : List (List (List Int))) =
  parse (render (tableOf rows)) == Ok (tableOf rows)

prop "parseWith undoes renderWith for tabs" (rows : List (List (List Int))) =
  parseWith '\t' (renderWith '\t' (tableOf rows)) == Ok (tableOf rows)

-- The line a row starts on, from the rows written before it.
startLines : List (List String) -> List Int
startLines rows = go 1 rows
  where
    go _ [] = []
    go line (row :: rest) = line :: go (line + lfCount (render [row])) rest

lfCount : String -> Int
lfCount text = count (== '\n') (chars text)

prop "parseWithLines numbers each row by the line it starts on" (rows : List (List (List Int))) =
  let table = tableOf rows
  parseWithLines ',' (render table) == Ok (zip (startLines table) table)

test "parseWithLines keeps the number of an empty line and counts CRLF once" =
  expectEqual
    (Ok [(1, ["a"]), (2, []), (3, ["b", "c\r\nd"]), (5, ["e"])])
    (parseWithLines ',' "a\r\n\r\nb,\"c\r\nd\"\r\ne")

test "the round trip holds on the awkward rows named outright" =
  let rows = [[], [""], ["", ""], ["\""], ["a,\"b\"\r\nc"], ["\n"], []]
  expectEqual (Ok rows) (parse (render rows))

-- # Totality

mixed : String
mixed = take 200 (repeat 30 "a,\"b\"\"\r\n ,")

prefixOk : Int -> Expectation
prefixOk k = match parse (take k mixed)
  Ok _ => pass
  Err e => expectTextContainsAll ["unterminated quoted field"] e

test "every prefix of a 200-character mixed input reads or is unterminated" =
  expectEach (map (k => ("prefix \{k}", prefixOk k)) [0..=200])

-- # Line endings in detail

test "a CR that ends the input ends the row" = expectEach [
  ("last field", expectEqual (Ok [["a", "b"]]) (parse "a,b\r")),
  ("single field", expectEqual (Ok [["a"]]) (parse "a\r")),
  ("after a row", expectEqual (Ok [["a"], ["b"]]) (parse "a\nb\r")),
  ("after a delimiter", expectEqual (Ok [["a", ""]]) (parse "a,\r")),
  ("after a quoted field", expectEqual (Ok [["a"]]) (parse "\"a\"\r")),
  (
    "after text joined to a quoted field",
    expectEqual (Ok [["ab"]]) (parse "\"a\"b\r"),
  ),
]

test "a line that is only a CR is the empty row" = expectEach [
  ("alone", expectEqual (Ok [[]]) (parse "\r")),
  ("before LF", expectEqual (Ok [[]]) (parse "\r\n")),
  ("between rows", expectEqual (Ok [["a"], [], ["b"]]) (parse "a\r\n\r\nb")),
  ("first", expectEqual (Ok [[], ["a"]]) (parse "\r\na\n")),
  ("last", expectEqual (Ok [["a"], []]) (parse "a\n\r")),
]

test "only the last CR of a line is a line ending" = expectEach [
  ("two before LF", expectEqual (Ok [["\r"]]) (parse "\r\r\n")),
  ("two at the end", expectEqual (Ok [["a\r"]]) (parse "a\r\r")),
  ("CR then field", expectEqual (Ok [["\rx"]]) (parse "\rx\n")),
  ("before a delimiter", expectEqual (Ok [["a\r", "b"]]) (parse "a\r,b\n")),
  (
    "mid-field before LF in a quote",
    expectEqual (Ok [["a\r\nb"]]) (parse "\"a\r\nb\""),
  ),
]

test "a quoted field followed by a line break" = expectEach [
  ("LF", expectEqual (Ok [["a"], ["b"]]) (parse "\"a\"\n\"b\"\n")),
  ("CRLF", expectEqual (Ok [["a"], ["b"]]) (parse "\"a\"\r\n\"b\"\r\n")),
  (
    "CRLF after delimiter inside",
    expectEqual (Ok [["a,b"], ["c"]]) (parse "\"a,b\"\r\nc"),
  ),
  ("empty quoted field", expectEqual (Ok [["", ""]]) (parse "\"\",\"\"\r\n")),
  ("CR kept inside the quotes", expectEqual (Ok [["a\r"]]) (parse "\"a\r\"\n")),
]

test "leading and trailing line breaks" = expectEach [
  ("only LF", expectEqual (Ok [[]]) (parse "\n")),
  ("two LF", expectEqual (Ok [[], []]) (parse "\n\n")),
  ("empty rows first", expectEqual (Ok [[], [], ["a"]]) (parse "\n\na")),
  ("blank line before the end", expectEqual (Ok [["a"], []]) (parse "a\n\n")),
  ("only a delimiter, no break", expectEqual (Ok [["", ""]]) (parse ",")),
  ("two delimiters", expectEqual (Ok [["", "", ""]]) (parse ",,")),
]

-- # Quotes in detail

test "doubled quotes and what follows the closing quote" = expectEach [
  ("empty field", expectEqual (Ok [[""]]) (parse "\"\"")),
  ("only a doubled quote", expectEqual (Ok [["\""]]) (parse "\"\"\"\"")),
  ("doubled quote inside", expectEqual (Ok [["a\"b"]]) (parse "\"a\"\"b\"")),
  ("doubled quote last", expectEqual (Ok [["a\""]]) (parse "\"a\"\"\"")),
  ("doubled quote first", expectEqual (Ok [["\"a"]]) (parse "\"\"\"a\"")),
  (
    "doubled then joined text",
    expectEqual (Ok [["a\"bc"]]) (parse "\"a\"\"b\"c"),
  ),
  (
    "several doubled quotes",
    expectEqual (Ok [["\"\"\""]]) (parse "\"\"\"\"\"\"\"\""),
  ),
  (
    "quote then more quotes after close",
    expectEqual (Ok [["ab\"c", "d"]]) (parse "\"a\"b\"c,d"),
  ),
  (
    "delimiter ends the joined text",
    expectEqual (Ok [["ab", "c\""]]) (parse "\"a\"b,c\""),
  ),
  (
    "joined text before CRLF",
    expectEqual (Ok [["ab"], ["c"]]) (parse "\"a\"b\r\nc"),
  ),
  (
    "doubled quote across a delimiter",
    expectEqual (Ok [["a\",b"]]) (parse "\"a\"\",b\""),
  ),
  (
    "quoted field across lines then more fields",
    expectEqual (Ok [["a\nb", "c"], ["d"]]) (parse "\"a\nb\",c\nd"),
  ),
]

test "an unterminated quote names the line it opened on, in detail" = expectEach
  [
    (
      "after a quoted field with line breaks",
      expectEqual
        (Err "line 3: unterminated quoted field")
        (parse "\"a\nb\"\n\"c"),
    ),
    (
      "after CRLF rows",
      expectEqual
        (Err "line 3: unterminated quoted field")
        (parse "a\r\nb\r\nc,\"d\r\n"),
    ),
    (
      "second field of the row",
      expectEqual
        (Err "line 2: unterminated quoted field")
        (parse "x\n\"a\",\"b\nc"),
    ),
    (
      "after multi-byte text",
      expectEqual (Err "line 2: unterminated quoted field") (parse "é\n\"ü"),
    ),
    (
      "a CR ends the unterminated text",
      expectEqual (Err "line 1: unterminated quoted field") (parse "\"a\r"),
    ),
    (
      "doubled quotes only",
      expectEqual (Err "line 1: unterminated quoted field") (parse "\"\"\""),
    ),
    (
      "closed fields before it",
      expectEqual
        (Err "line 1: unterminated quoted field")
        (parse "\"a\",\"b\"\"c"),
    ),
  ]

-- # Multi-byte text

test "multi-byte text in unquoted and quoted fields" = expectEach [
  ("unquoted", expectEqual (Ok [["é", "日本"], ["ü"]]) (parse "é,日本\nü\n")),
  (
    "quoted with the delimiter",
    expectEqual (Ok [["ü,ö", "x"]]) (parse "\"ü,ö\",x\n"),
  ),
  ("quoted with a line break", expectEqual (Ok [["é\nè"]]) (parse "\"é\nè\"")),
  ("doubled quote between", expectEqual (Ok [["é\"è"]]) (parse "\"é\"\"è\"")),
  (
    "joined after the closing quote",
    expectEqual (Ok [["éü", "x"]]) (parse "\"é\"ü,x"),
  ),
  (
    "CR after a multi-byte end",
    expectEqual (Ok [["é"], ["ü"]]) (parse "é\r\nü\r"),
  ),
  (
    "CR after a multi-byte quoted end",
    expectEqual (Ok [["é"]]) (parse "\"é\"\r\n"),
  ),
  ("four-byte characters", expectEqual (Ok [["😀", "a😀b"]]) (parse "😀,a😀b\n")),
]

test "a multi-byte delimiter" = expectEach [
  (
    "two bytes",
    expectEqual
      (Ok [["a", "b", "c"], ["1", "2", "3"]])
      (parseWith 'é' "aébéc\n1é2é3\n"),
  ),
  (
    "three bytes",
    expectEqual (Ok [["a", "b"], ["c"]]) (parseWith '§' "a§b\nc\n"),
  ),
  ("four bytes", expectEqual (Ok [["a", "", "b"]]) (parseWith '😀' "a😀😀b")),
  (
    "quoted holds it",
    expectEqual (Ok [["x§y", "z"]]) (parseWith '§' "\"x§y\"§z\n"),
  ),
  ("comma is data", expectEqual (Ok [["a,b", "c"]]) (parseWith '§' "a,b§c")),
  ("trailing delimiter", expectEqual (Ok [["a", ""]]) (parseWith '§' "a§")),
  (
    "joined text ends at it",
    expectEqual (Ok [["ab", "c"]]) (parseWith '§' "\"a\"b§c"),
  ),
  ("CRLF after it", expectEqual (Ok [["a", "b"]]) (parseWith '§' "a§b\r\n")),
  (
    "unterminated",
    expectEqual
      (Err "line 2: unterminated quoted field")
      (parseWith '§' "a§b\n\"c§d"),
  ),
  (
    "round trip",
    expectEqual
      (Ok [["a§b", "c\"d"], []])
      (parseWith '§' (renderWith '§' [["a§b", "c\"d"], []])),
  ),
]

fragmentWide : Int -> String
fragmentWide i = match floorMod i 10
  0 => "a"
  1 => "§"
  2 => "\""
  3 => "\r"
  4 => "\n"
  5 => "é"
  6 => ","
  7 => ""
  8 => "日"
  _ => "\"\""

tableWide : List (List (List Int)) -> List (List String)
tableWide rows = map (row => map (f => concat (map fragmentWide f)) row) rows

prop "parseWith undoes renderWith for a multi-byte delimiter and multi-byte text" (rows : List (List (List Int))) =
  parseWith '§' (renderWith '§' (tableWide rows)) == Ok (tableWide rows)

-- # Large inputs

-- Built from repeated chunks so that no list here is longer than 1,000. The
-- sizes stay under the tree-walking evaluator's call-depth limit, which the
-- row loop meets once per row.
oneColumn : String
oneColumn = repeat 20 (concat (map (i => "v\{i}\n") [1..=1000]))

eightColumns : String
eightColumns =
  repeat 100 (concat (map (i => "a\{i},b,c,d,e,f,g,\"h\{i}\"\r\n") [1..=200]))

shape : Result String (List (List String)) -> Result String (Int, Int)
shape (Ok rows) = Ok (length rows, fold (n row => n + length row) 0 rows)
shape (Err e) = Err e

test "a one-column file of 20,000 lines reads to that many rows" = expectEach [
  ("shape", expectEqual (Ok (20000, 20000)) (shape (parse oneColumn))),
  (
    "last row",
    expectEqual
      (Ok (Some ["v1000"]))
      (map (rows => last rows) (parse oneColumn)),
  ),
]

test "an eight-column file of 20,000 lines reads to that many rows" = expectEach
  [
    ("shape", expectEqual (Ok (20000, 160000)) (shape (parse eightColumns))),
    (
      "last row",
      expectEqual
        (Ok (Some ["a200", "b", "c", "d", "e", "f", "g", "h200"]))
        (map (rows => last rows) (parse eightColumns)),
    ),
  ]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("csv") ((mem "parse" false) (mem "parseWith" false) (mem "parseWithLines" false) (mem "render" false) (mem "renderWith" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "zip" false))))
(DUse false (UseGroup ("math") ((mem "floorMod" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "concat" false) (mem "repeat" false) (mem "take" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectErrContains" false) (mem "expectTextContainsAll" false) (mem "pass" false))))
(DTest false "plain rows" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "b"))) (EListLit (ELit (LString "1")) (ELit (LString "2")))))) (EApp (EVar "parse") (ELit (LString "a,b\n1,2\n")))))
(DTest false "empty fields are kept" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "middle")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "")) (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "a,,b\n"))))) (ETuple (ELit (LString "only a delimiter")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "")) (ELit (LString "")))))) (EApp (EVar "parse") (ELit (LString ",\n"))))) (ETuple (ELit (LString "trailing delimiter")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "")))))) (EApp (EVar "parse") (ELit (LString "a,\n"))))))))
(DTest false "quoted fields hold the delimiter, doubled quotes and line breaks" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "delimiter")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a,b")) (ELit (LString "c")))))) (EApp (EVar "parse") (ELit (LString "\"a,b\",c\n"))))) (ETuple (ELit (LString "doubled quote")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "say \"hi\"")))))) (EApp (EVar "parse") (ELit (LString "\"say \"\"hi\"\"\"\n"))))) (ETuple (ELit (LString "LF kept")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\nb")) (ELit (LString "c")))))) (EApp (EVar "parse") (ELit (LString "\"a\nb\",c\n"))))) (ETuple (ELit (LString "CRLF kept")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\r\nb")) (ELit (LString "c")))))) (EApp (EVar "parse") (ELit (LString "\"a\r\nb\",c\r\n"))))) (ETuple (ELit (LString "empty line inside")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\n\nb")))))) (EApp (EVar "parse") (ELit (LString "\"a\n\nb\"\n"))))))))
(DTest false "both line endings end a row, and a final one adds no row" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "LF")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "a\nb\n"))))) (ETuple (ELit (LString "CRLF")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "a\r\nb\r\n"))))) (ETuple (ELit (LString "no final break")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "a\nb"))))) (ETuple (ELit (LString "empty input")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "parse") (ELit (LString ""))))) (ETuple (ELit (LString "empty line is the empty row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit) (EListLit (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "a\n\nb\n"))))))))
(DTest false "whitespace and stray quotes in unquoted fields are kept" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "spaces")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString " a ")) (ELit (LString " b ")))))) (EApp (EVar "parse") (ELit (LString " a , b \n"))))) (ETuple (ELit (LString "quote inside")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "ab\"c")) (ELit (LString "d")))))) (EApp (EVar "parse") (ELit (LString "ab\"c,d\n"))))) (ETuple (ELit (LString "quote after a space")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString " \"b\"")))))) (EApp (EVar "parse") (ELit (LString " \"b\"\n"))))))))
(DTest false "text after a closing quote joins the field" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "letter")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "ab")) (ELit (LString "c")))))) (EApp (EVar "parse") (ELit (LString "\"a\"b,c\n"))))) (ETuple (ELit (LString "later quote is literal")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "ab\"c\"")) (ELit (LString "d")))))) (EApp (EVar "parse") (ELit (LString "\"a\"b\"c\",d\n"))))))))
(DTest false "a lone CR is an ordinary character" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\rb")) (ELit (LString "c")))))) (EApp (EVar "parse") (ELit (LString "a\rb,c\n")))))
(DTest false "TSV reads quoting too" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "plain")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "b")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "\t"))) (ELit (LString "a\tb\n"))))) (ETuple (ELit (LString "quoted tab")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "x\ty")) (ELit (LString "z")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "\t"))) (ELit (LString "\"x\ty\"\tz\n"))))) (ETuple (ELit (LString "comma is data")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a,b")) (ELit (LString "c")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "\t"))) (ELit (LString "a,b\tc\n"))))))))
(DTest false "an unterminated quote names the line it opened on" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "line 1")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "a,\"b"))))) (ETuple (ELit (LString "line 2")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "x\ny,\"b\nc\n"))))) (ETuple (ELit (LString "opened earlier")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "\"a\nb\nc\n"))))) (ETuple (ELit (LString "lone quote")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "\""))))) (ETuple (ELit (LString "doubled quote at end")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "\"a\"\""))))))))
(DTest false "a delimiter that is a quote, LF or CR is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "quote")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "double quote"))) (EApp (EApp (EVar "parseWith") (ELit (LChar "\""))) (ELit (LString "a"))))) (ETuple (ELit (LString "LF")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line feed"))) (EApp (EApp (EVar "parseWith") (ELit (LChar "\n"))) (ELit (LString "a"))))) (ETuple (ELit (LString "CR")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "carriage return"))) (EApp (EApp (EVar "parseWith") (ELit (LChar "\r"))) (ELit (LString "a"))))))))
(DTest false "a field is quoted only when it has to be" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "plain")) (EApp (EApp (EVar "expectEqual") (ELit (LString "a,b c\n"))) (EApp (EVar "render") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "b c"))))))) (ETuple (ELit (LString "delimiter")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\"a,b\",\n"))) (EApp (EVar "render") (EListLit (EListLit (ELit (LString "a,b")) (ELit (LString ""))))))) (ETuple (ELit (LString "quote")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\"say \"\"hi\"\"\"\n"))) (EApp (EVar "render") (EListLit (EListLit (ELit (LString "say \"hi\""))))))) (ETuple (ELit (LString "LF")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\"a\nb\",c\n"))) (EApp (EVar "render") (EListLit (EListLit (ELit (LString "a\nb")) (ELit (LString "c"))))))) (ETuple (ELit (LString "CR")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\"a\rb\"\n"))) (EApp (EVar "render") (EListLit (EListLit (ELit (LString "a\rb"))))))) (ETuple (ELit (LString "tab is plain for CSV")) (EApp (EApp (EVar "expectEqual") (ELit (LString "a\tb\n"))) (EApp (EVar "render") (EListLit (EListLit (ELit (LString "a\tb"))))))))))
(DTest false "TSV quotes the tab, not the comma" (EApp (EApp (EVar "expectEqual") (ELit (LString "a,b\t\"x\ty\"\n"))) (EApp (EApp (EVar "renderWith") (ELit (LChar "\t"))) (EListLit (EListLit (ELit (LString "a,b")) (ELit (LString "x\ty")))))))
(DTest false "every row ends in LF, never CRLF" (EApp (EApp (EVar "expectEqual") (ELit (LString "a\nb\n"))) (EApp (EVar "render") (EListLit (EListLit (ELit (LString "a"))) (EListLit (ELit (LString "b")))))))
(DTest false "a row of one empty field is written quoted, the empty row is not" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "single empty field")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\"\"\n"))) (EApp (EVar "render") (EListLit (EListLit (ELit (LString ""))))))) (ETuple (ELit (LString "empty row")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\n"))) (EApp (EVar "render") (EListLit (EListLit))))) (ETuple (ELit (LString "single empty field reads back")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "")))))) (EApp (EVar "parse") (ELit (LString "\"\"\n"))))) (ETuple (ELit (LString "empty row reads back")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit)))) (EApp (EVar "parse") (ELit (LString "\n"))))) (ETuple (ELit (LString "two empty fields")) (EApp (EApp (EVar "expectEqual") (ELit (LString ",\n"))) (EApp (EVar "render") (EListLit (EListLit (ELit (LString "")) (ELit (LString ""))))))))))
(DTypeSig false "fragment" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "fragment" ((PVar "i")) (EMatch (EApp (EApp (EVar "floorMod") (EVar "i")) (ELit (LInt 8))) (arm (PLit (LInt 0)) () (ELit (LString "a"))) (arm (PLit (LInt 1)) () (ELit (LString ","))) (arm (PLit (LInt 2)) () (ELit (LString "\""))) (arm (PLit (LInt 3)) () (ELit (LString "\r"))) (arm (PLit (LInt 4)) () (ELit (LString "\n"))) (arm (PLit (LInt 5)) () (ELit (LString ""))) (arm (PLit (LInt 6)) () (ELit (LString " "))) (arm PWild () (ELit (LString "\t")))))
(DTypeSig false "tableOf" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "tableOf" ((PVar "rows")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EApp (EVar "concat") (EApp (EApp (EVar "map") (EVar "fragment")) (EVar "f"))))) (EVar "row")))) (EVar "rows")))
(DProp false "parse undoes render, for fields holding delimiters, quotes, CR and LF" ((pp "rows" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))) (EBinOp "==" (EApp (EVar "parse") (EApp (EVar "render") (EApp (EVar "tableOf") (EVar "rows")))) (EApp (EVar "Ok") (EApp (EVar "tableOf") (EVar "rows")))))
(DProp false "parseWith undoes renderWith for tabs" ((pp "rows" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))) (EBinOp "==" (EApp (EApp (EVar "parseWith") (ELit (LChar "\t"))) (EApp (EApp (EVar "renderWith") (ELit (LChar "\t"))) (EApp (EVar "tableOf") (EVar "rows")))) (EApp (EVar "Ok") (EApp (EVar "tableOf") (EVar "rows")))))
(DTypeSig false "startLines" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "startLines" ((PVar "rows")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "line") (PCons (PVar "row") (PVar "rest"))) (EBinOp "::" (EVar "line") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "line") (EApp (EVar "lfCount") (EApp (EVar "render") (EListLit (EVar "row")))))) (EVar "rest")))))) (EApp (EApp (EVar "go") (ELit (LInt 1))) (EVar "rows"))))
(DTypeSig false "lfCount" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "lfCount" ((PVar "text")) (EApp (EApp (EVar "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "\n"))))) (EApp (EVar "chars") (EVar "text"))))
(DProp false "parseWithLines numbers each row by the line it starts on" ((pp "rows" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))) (EBlock (DoLet false false (PVar "table") (EApp (EVar "tableOf") (EVar "rows"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "parseWithLines") (ELit (LChar ","))) (EApp (EVar "render") (EVar "table"))) (EApp (EVar "Ok") (EApp (EApp (EVar "zip") (EApp (EVar "startLines") (EVar "table"))) (EVar "table")))))))
(DTest false "parseWithLines keeps the number of an empty line and counts CRLF once" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LString "a")))) (ETuple (ELit (LInt 2)) (EListLit)) (ETuple (ELit (LInt 3)) (EListLit (ELit (LString "b")) (ELit (LString "c\r\nd")))) (ETuple (ELit (LInt 5)) (EListLit (ELit (LString "e"))))))) (EApp (EApp (EVar "parseWithLines") (ELit (LChar ","))) (ELit (LString "a\r\n\r\nb,\"c\r\nd\"\r\ne")))))
(DTest false "the round trip holds on the awkward rows named outright" (EBlock (DoLet false false (PVar "rows") (EListLit (EListLit) (EListLit (ELit (LString ""))) (EListLit (ELit (LString "")) (ELit (LString ""))) (EListLit (ELit (LString "\""))) (EListLit (ELit (LString "a,\"b\"\r\nc"))) (EListLit (ELit (LString "\n"))) (EListLit))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "rows"))) (EApp (EVar "parse") (EApp (EVar "render") (EVar "rows")))))))
(DTypeSig false "mixed" (TyCon "String"))
(DFunDef false "mixed" () (EApp (EApp (EVar "take") (ELit (LInt 200))) (EApp (EApp (EVar "repeat") (ELit (LInt 30))) (ELit (LString "a,\"b\"\"\r\n ,")))))
(DTypeSig false "prefixOk" (TyFun (TyCon "Int") (TyCon "Expectation")))
(DFunDef false "prefixOk" ((PVar "k")) (EMatch (EApp (EVar "parse") (EApp (EApp (EVar "take") (EVar "k")) (EVar "mixed"))) (arm (PCon "Ok" PWild) () (EVar "pass")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "expectTextContainsAll") (EListLit (ELit (LString "unterminated quoted field")))) (EVar "e")))))
(DTest false "every prefix of a 200-character mixed input reads or is unterminated" (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "prefix ")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString ""))) (EApp (EVar "prefixOk") (EVar "k"))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 200)) true))))
(DTest false "a CR that ends the input ends the row" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "last field")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "a,b\r"))))) (ETuple (ELit (LString "single field")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")))))) (EApp (EVar "parse") (ELit (LString "a\r"))))) (ETuple (ELit (LString "after a row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "a\nb\r"))))) (ETuple (ELit (LString "after a delimiter")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "")))))) (EApp (EVar "parse") (ELit (LString "a,\r"))))) (ETuple (ELit (LString "after a quoted field")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")))))) (EApp (EVar "parse") (ELit (LString "\"a\"\r"))))) (ETuple (ELit (LString "after text joined to a quoted field")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "ab")))))) (EApp (EVar "parse") (ELit (LString "\"a\"b\r"))))))))
(DTest false "a line that is only a CR is the empty row" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "alone")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit)))) (EApp (EVar "parse") (ELit (LString "\r"))))) (ETuple (ELit (LString "before LF")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit)))) (EApp (EVar "parse") (ELit (LString "\r\n"))))) (ETuple (ELit (LString "between rows")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit) (EListLit (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "a\r\n\r\nb"))))) (ETuple (ELit (LString "first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit) (EListLit (ELit (LString "a")))))) (EApp (EVar "parse") (ELit (LString "\r\na\n"))))) (ETuple (ELit (LString "last")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit)))) (EApp (EVar "parse") (ELit (LString "a\n\r"))))))))
(DTest false "only the last CR of a line is a line ending" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "two before LF")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "\r")))))) (EApp (EVar "parse") (ELit (LString "\r\r\n"))))) (ETuple (ELit (LString "two at the end")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\r")))))) (EApp (EVar "parse") (ELit (LString "a\r\r"))))) (ETuple (ELit (LString "CR then field")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "\rx")))))) (EApp (EVar "parse") (ELit (LString "\rx\n"))))) (ETuple (ELit (LString "before a delimiter")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\r")) (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "a\r,b\n"))))) (ETuple (ELit (LString "mid-field before LF in a quote")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\r\nb")))))) (EApp (EVar "parse") (ELit (LString "\"a\r\nb\""))))))))
(DTest false "a quoted field followed by a line break" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "LF")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "\"a\"\n\"b\"\n"))))) (ETuple (ELit (LString "CRLF")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "\"a\"\r\n\"b\"\r\n"))))) (ETuple (ELit (LString "CRLF after delimiter inside")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a,b"))) (EListLit (ELit (LString "c")))))) (EApp (EVar "parse") (ELit (LString "\"a,b\"\r\nc"))))) (ETuple (ELit (LString "empty quoted field")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "")) (ELit (LString "")))))) (EApp (EVar "parse") (ELit (LString "\"\",\"\"\r\n"))))) (ETuple (ELit (LString "CR kept inside the quotes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\r")))))) (EApp (EVar "parse") (ELit (LString "\"a\r\"\n"))))))))
(DTest false "leading and trailing line breaks" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "only LF")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit)))) (EApp (EVar "parse") (ELit (LString "\n"))))) (ETuple (ELit (LString "two LF")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit) (EListLit)))) (EApp (EVar "parse") (ELit (LString "\n\n"))))) (ETuple (ELit (LString "empty rows first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit) (EListLit) (EListLit (ELit (LString "a")))))) (EApp (EVar "parse") (ELit (LString "\n\na"))))) (ETuple (ELit (LString "blank line before the end")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit)))) (EApp (EVar "parse") (ELit (LString "a\n\n"))))) (ETuple (ELit (LString "only a delimiter, no break")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "")) (ELit (LString "")))))) (EApp (EVar "parse") (ELit (LString ","))))) (ETuple (ELit (LString "two delimiters")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "")) (ELit (LString "")) (ELit (LString "")))))) (EApp (EVar "parse") (ELit (LString ",,"))))))))
(DTest false "doubled quotes and what follows the closing quote" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "empty field")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "")))))) (EApp (EVar "parse") (ELit (LString "\"\""))))) (ETuple (ELit (LString "only a doubled quote")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "\"")))))) (EApp (EVar "parse") (ELit (LString "\"\"\"\""))))) (ETuple (ELit (LString "doubled quote inside")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\"b")))))) (EApp (EVar "parse") (ELit (LString "\"a\"\"b\""))))) (ETuple (ELit (LString "doubled quote last")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\"")))))) (EApp (EVar "parse") (ELit (LString "\"a\"\"\""))))) (ETuple (ELit (LString "doubled quote first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "\"a")))))) (EApp (EVar "parse") (ELit (LString "\"\"\"a\""))))) (ETuple (ELit (LString "doubled then joined text")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\"bc")))))) (EApp (EVar "parse") (ELit (LString "\"a\"\"b\"c"))))) (ETuple (ELit (LString "several doubled quotes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "\"\"\"")))))) (EApp (EVar "parse") (ELit (LString "\"\"\"\"\"\"\"\""))))) (ETuple (ELit (LString "quote then more quotes after close")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "ab\"c")) (ELit (LString "d")))))) (EApp (EVar "parse") (ELit (LString "\"a\"b\"c,d"))))) (ETuple (ELit (LString "delimiter ends the joined text")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "ab")) (ELit (LString "c\"")))))) (EApp (EVar "parse") (ELit (LString "\"a\"b,c\""))))) (ETuple (ELit (LString "joined text before CRLF")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "ab"))) (EListLit (ELit (LString "c")))))) (EApp (EVar "parse") (ELit (LString "\"a\"b\r\nc"))))) (ETuple (ELit (LString "doubled quote across a delimiter")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\",b")))))) (EApp (EVar "parse") (ELit (LString "\"a\"\",b\""))))) (ETuple (ELit (LString "quoted field across lines then more fields")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\nb")) (ELit (LString "c"))) (EListLit (ELit (LString "d")))))) (EApp (EVar "parse") (ELit (LString "\"a\nb\",c\nd"))))))))
(DTest false "an unterminated quote names the line it opened on, in detail" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "after a quoted field with line breaks")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 3: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "\"a\nb\"\n\"c"))))) (ETuple (ELit (LString "after CRLF rows")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 3: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "a\r\nb\r\nc,\"d\r\n"))))) (ETuple (ELit (LString "second field of the row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "x\n\"a\",\"b\nc"))))) (ETuple (ELit (LString "after multi-byte text")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "é\n\"ü"))))) (ETuple (ELit (LString "a CR ends the unterminated text")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "\"a\r"))))) (ETuple (ELit (LString "doubled quotes only")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "\"\"\""))))) (ETuple (ELit (LString "closed fields before it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "\"a\",\"b\"\"c"))))))))
(DTest false "multi-byte text in unquoted and quoted fields" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "unquoted")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "é")) (ELit (LString "日本"))) (EListLit (ELit (LString "ü")))))) (EApp (EVar "parse") (ELit (LString "é,日本\nü\n"))))) (ETuple (ELit (LString "quoted with the delimiter")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "ü,ö")) (ELit (LString "x")))))) (EApp (EVar "parse") (ELit (LString "\"ü,ö\",x\n"))))) (ETuple (ELit (LString "quoted with a line break")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "é\nè")))))) (EApp (EVar "parse") (ELit (LString "\"é\nè\""))))) (ETuple (ELit (LString "doubled quote between")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "é\"è")))))) (EApp (EVar "parse") (ELit (LString "\"é\"\"è\""))))) (ETuple (ELit (LString "joined after the closing quote")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "éü")) (ELit (LString "x")))))) (EApp (EVar "parse") (ELit (LString "\"é\"ü,x"))))) (ETuple (ELit (LString "CR after a multi-byte end")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "é"))) (EListLit (ELit (LString "ü")))))) (EApp (EVar "parse") (ELit (LString "é\r\nü\r"))))) (ETuple (ELit (LString "CR after a multi-byte quoted end")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "é")))))) (EApp (EVar "parse") (ELit (LString "\"é\"\r\n"))))) (ETuple (ELit (LString "four-byte characters")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "😀")) (ELit (LString "a😀b")))))) (EApp (EVar "parse") (ELit (LString "😀,a😀b\n"))))))))
(DTest false "a multi-byte delimiter" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "two bytes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c"))) (EListLit (ELit (LString "1")) (ELit (LString "2")) (ELit (LString "3")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "é"))) (ELit (LString "aébéc\n1é2é3\n"))))) (ETuple (ELit (LString "three bytes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "b"))) (EListLit (ELit (LString "c")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "§"))) (ELit (LString "a§b\nc\n"))))) (ETuple (ELit (LString "four bytes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "")) (ELit (LString "b")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "😀"))) (ELit (LString "a😀😀b"))))) (ETuple (ELit (LString "quoted holds it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "x§y")) (ELit (LString "z")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "§"))) (ELit (LString "\"x§y\"§z\n"))))) (ETuple (ELit (LString "comma is data")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a,b")) (ELit (LString "c")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "§"))) (ELit (LString "a,b§c"))))) (ETuple (ELit (LString "trailing delimiter")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "§"))) (ELit (LString "a§"))))) (ETuple (ELit (LString "joined text ends at it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "ab")) (ELit (LString "c")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "§"))) (ELit (LString "\"a\"b§c"))))) (ETuple (ELit (LString "CRLF after it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "b")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "§"))) (ELit (LString "a§b\r\n"))))) (ETuple (ELit (LString "unterminated")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: unterminated quoted field")))) (EApp (EApp (EVar "parseWith") (ELit (LChar "§"))) (ELit (LString "a§b\n\"c§d"))))) (ETuple (ELit (LString "round trip")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a§b")) (ELit (LString "c\"d"))) (EListLit)))) (EApp (EApp (EVar "parseWith") (ELit (LChar "§"))) (EApp (EApp (EVar "renderWith") (ELit (LChar "§"))) (EListLit (EListLit (ELit (LString "a§b")) (ELit (LString "c\"d"))) (EListLit)))))))))
(DTypeSig false "fragmentWide" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "fragmentWide" ((PVar "i")) (EMatch (EApp (EApp (EVar "floorMod") (EVar "i")) (ELit (LInt 10))) (arm (PLit (LInt 0)) () (ELit (LString "a"))) (arm (PLit (LInt 1)) () (ELit (LString "§"))) (arm (PLit (LInt 2)) () (ELit (LString "\""))) (arm (PLit (LInt 3)) () (ELit (LString "\r"))) (arm (PLit (LInt 4)) () (ELit (LString "\n"))) (arm (PLit (LInt 5)) () (ELit (LString "é"))) (arm (PLit (LInt 6)) () (ELit (LString ","))) (arm (PLit (LInt 7)) () (ELit (LString ""))) (arm (PLit (LInt 8)) () (ELit (LString "日"))) (arm PWild () (ELit (LString "\"\"")))))
(DTypeSig false "tableWide" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "tableWide" ((PVar "rows")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EApp (EVar "concat") (EApp (EApp (EVar "map") (EVar "fragmentWide")) (EVar "f"))))) (EVar "row")))) (EVar "rows")))
(DProp false "parseWith undoes renderWith for a multi-byte delimiter and multi-byte text" ((pp "rows" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))) (EBinOp "==" (EApp (EApp (EVar "parseWith") (ELit (LChar "§"))) (EApp (EApp (EVar "renderWith") (ELit (LChar "§"))) (EApp (EVar "tableWide") (EVar "rows")))) (EApp (EVar "Ok") (EApp (EVar "tableWide") (EVar "rows")))))
(DTypeSig false "oneColumn" (TyCon "String"))
(DFunDef false "oneColumn" () (EApp (EApp (EVar "repeat") (ELit (LInt 20))) (EApp (EVar "concat") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "v")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "\n"))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 1000)) true)))))
(DTypeSig false "eightColumns" (TyCon "String"))
(DFunDef false "eightColumns" () (EApp (EApp (EVar "repeat") (ELit (LInt 100))) (EApp (EVar "concat") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString ",b,c,d,e,f,g,\"h"))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "\"\r\n"))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 200)) true)))))
(DTypeSig false "shape" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "shape" ((PCon "Ok" (PVar "rows"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "length") (EVar "rows")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PVar "row")) (EBinOp "+" (EVar "n") (EApp (EVar "length") (EVar "row"))))) (ELit (LInt 0))) (EVar "rows")))))
(DFunDef false "shape" ((PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EVar "e")))
(DTest false "a one-column file of 20,000 lines reads to that many rows" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "shape")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (ELit (LInt 20000)) (ELit (LInt 20000))))) (EApp (EVar "shape") (EApp (EVar "parse") (EVar "oneColumn"))))) (ETuple (ELit (LString "last row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EListLit (ELit (LString "v1000")))))) (EApp (EApp (EVar "map") (ELam ((PVar "rows")) (EApp (EVar "last") (EVar "rows")))) (EApp (EVar "parse") (EVar "oneColumn"))))))))
(DTest false "an eight-column file of 20,000 lines reads to that many rows" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "shape")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (ELit (LInt 20000)) (ELit (LInt 160000))))) (EApp (EVar "shape") (EApp (EVar "parse") (EVar "eightColumns"))))) (ETuple (ELit (LString "last row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EListLit (ELit (LString "a200")) (ELit (LString "b")) (ELit (LString "c")) (ELit (LString "d")) (ELit (LString "e")) (ELit (LString "f")) (ELit (LString "g")) (ELit (LString "h200")))))) (EApp (EApp (EVar "map") (ELam ((PVar "rows")) (EApp (EVar "last") (EVar "rows")))) (EApp (EVar "parse") (EVar "eightColumns"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("csv") ((mem "parse" false) (mem "parseWith" false) (mem "parseWithLines" false) (mem "render" false) (mem "renderWith" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "zip" false))))
(DUse false (UseGroup ("math") ((mem "floorMod" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "concat" false) (mem "repeat" false) (mem "take" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectErrContains" false) (mem "expectTextContainsAll" false) (mem "pass" false))))
(DTest false "plain rows" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "b"))) (EListLit (ELit (LString "1")) (ELit (LString "2")))))) (EApp (EVar "parse") (ELit (LString "a,b\n1,2\n")))))
(DTest false "empty fields are kept" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "middle")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "")) (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "a,,b\n"))))) (ETuple (ELit (LString "only a delimiter")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "")) (ELit (LString "")))))) (EApp (EVar "parse") (ELit (LString ",\n"))))) (ETuple (ELit (LString "trailing delimiter")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "")))))) (EApp (EVar "parse") (ELit (LString "a,\n"))))))))
(DTest false "quoted fields hold the delimiter, doubled quotes and line breaks" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "delimiter")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a,b")) (ELit (LString "c")))))) (EApp (EVar "parse") (ELit (LString "\"a,b\",c\n"))))) (ETuple (ELit (LString "doubled quote")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "say \"hi\"")))))) (EApp (EVar "parse") (ELit (LString "\"say \"\"hi\"\"\"\n"))))) (ETuple (ELit (LString "LF kept")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\nb")) (ELit (LString "c")))))) (EApp (EVar "parse") (ELit (LString "\"a\nb\",c\n"))))) (ETuple (ELit (LString "CRLF kept")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\r\nb")) (ELit (LString "c")))))) (EApp (EVar "parse") (ELit (LString "\"a\r\nb\",c\r\n"))))) (ETuple (ELit (LString "empty line inside")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\n\nb")))))) (EApp (EVar "parse") (ELit (LString "\"a\n\nb\"\n"))))))))
(DTest false "both line endings end a row, and a final one adds no row" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "LF")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "a\nb\n"))))) (ETuple (ELit (LString "CRLF")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "a\r\nb\r\n"))))) (ETuple (ELit (LString "no final break")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "a\nb"))))) (ETuple (ELit (LString "empty input")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "parse") (ELit (LString ""))))) (ETuple (ELit (LString "empty line is the empty row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit) (EListLit (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "a\n\nb\n"))))))))
(DTest false "whitespace and stray quotes in unquoted fields are kept" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "spaces")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString " a ")) (ELit (LString " b ")))))) (EApp (EVar "parse") (ELit (LString " a , b \n"))))) (ETuple (ELit (LString "quote inside")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "ab\"c")) (ELit (LString "d")))))) (EApp (EVar "parse") (ELit (LString "ab\"c,d\n"))))) (ETuple (ELit (LString "quote after a space")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString " \"b\"")))))) (EApp (EVar "parse") (ELit (LString " \"b\"\n"))))))))
(DTest false "text after a closing quote joins the field" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "letter")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "ab")) (ELit (LString "c")))))) (EApp (EVar "parse") (ELit (LString "\"a\"b,c\n"))))) (ETuple (ELit (LString "later quote is literal")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "ab\"c\"")) (ELit (LString "d")))))) (EApp (EVar "parse") (ELit (LString "\"a\"b\"c\",d\n"))))))))
(DTest false "a lone CR is an ordinary character" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\rb")) (ELit (LString "c")))))) (EApp (EVar "parse") (ELit (LString "a\rb,c\n")))))
(DTest false "TSV reads quoting too" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "plain")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "b")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "\t"))) (ELit (LString "a\tb\n"))))) (ETuple (ELit (LString "quoted tab")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "x\ty")) (ELit (LString "z")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "\t"))) (ELit (LString "\"x\ty\"\tz\n"))))) (ETuple (ELit (LString "comma is data")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a,b")) (ELit (LString "c")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "\t"))) (ELit (LString "a,b\tc\n"))))))))
(DTest false "an unterminated quote names the line it opened on" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "line 1")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "a,\"b"))))) (ETuple (ELit (LString "line 2")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "x\ny,\"b\nc\n"))))) (ETuple (ELit (LString "opened earlier")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "\"a\nb\nc\n"))))) (ETuple (ELit (LString "lone quote")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "\""))))) (ETuple (ELit (LString "doubled quote at end")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "\"a\"\""))))))))
(DTest false "a delimiter that is a quote, LF or CR is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "quote")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "double quote"))) (EApp (EApp (EVar "parseWith") (ELit (LChar "\""))) (ELit (LString "a"))))) (ETuple (ELit (LString "LF")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line feed"))) (EApp (EApp (EVar "parseWith") (ELit (LChar "\n"))) (ELit (LString "a"))))) (ETuple (ELit (LString "CR")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "carriage return"))) (EApp (EApp (EVar "parseWith") (ELit (LChar "\r"))) (ELit (LString "a"))))))))
(DTest false "a field is quoted only when it has to be" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "plain")) (EApp (EApp (EVar "expectEqual") (ELit (LString "a,b c\n"))) (EApp (EVar "render") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "b c"))))))) (ETuple (ELit (LString "delimiter")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\"a,b\",\n"))) (EApp (EVar "render") (EListLit (EListLit (ELit (LString "a,b")) (ELit (LString ""))))))) (ETuple (ELit (LString "quote")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\"say \"\"hi\"\"\"\n"))) (EApp (EVar "render") (EListLit (EListLit (ELit (LString "say \"hi\""))))))) (ETuple (ELit (LString "LF")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\"a\nb\",c\n"))) (EApp (EVar "render") (EListLit (EListLit (ELit (LString "a\nb")) (ELit (LString "c"))))))) (ETuple (ELit (LString "CR")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\"a\rb\"\n"))) (EApp (EVar "render") (EListLit (EListLit (ELit (LString "a\rb"))))))) (ETuple (ELit (LString "tab is plain for CSV")) (EApp (EApp (EVar "expectEqual") (ELit (LString "a\tb\n"))) (EApp (EVar "render") (EListLit (EListLit (ELit (LString "a\tb"))))))))))
(DTest false "TSV quotes the tab, not the comma" (EApp (EApp (EVar "expectEqual") (ELit (LString "a,b\t\"x\ty\"\n"))) (EApp (EApp (EVar "renderWith") (ELit (LChar "\t"))) (EListLit (EListLit (ELit (LString "a,b")) (ELit (LString "x\ty")))))))
(DTest false "every row ends in LF, never CRLF" (EApp (EApp (EVar "expectEqual") (ELit (LString "a\nb\n"))) (EApp (EVar "render") (EListLit (EListLit (ELit (LString "a"))) (EListLit (ELit (LString "b")))))))
(DTest false "a row of one empty field is written quoted, the empty row is not" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "single empty field")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\"\"\n"))) (EApp (EVar "render") (EListLit (EListLit (ELit (LString ""))))))) (ETuple (ELit (LString "empty row")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\n"))) (EApp (EVar "render") (EListLit (EListLit))))) (ETuple (ELit (LString "single empty field reads back")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "")))))) (EApp (EVar "parse") (ELit (LString "\"\"\n"))))) (ETuple (ELit (LString "empty row reads back")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit)))) (EApp (EVar "parse") (ELit (LString "\n"))))) (ETuple (ELit (LString "two empty fields")) (EApp (EApp (EVar "expectEqual") (ELit (LString ",\n"))) (EApp (EVar "render") (EListLit (EListLit (ELit (LString "")) (ELit (LString ""))))))))))
(DTypeSig false "fragment" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "fragment" ((PVar "i")) (EMatch (EApp (EApp (EVar "floorMod") (EVar "i")) (ELit (LInt 8))) (arm (PLit (LInt 0)) () (ELit (LString "a"))) (arm (PLit (LInt 1)) () (ELit (LString ","))) (arm (PLit (LInt 2)) () (ELit (LString "\""))) (arm (PLit (LInt 3)) () (ELit (LString "\r"))) (arm (PLit (LInt 4)) () (ELit (LString "\n"))) (arm (PLit (LInt 5)) () (ELit (LString ""))) (arm (PLit (LInt 6)) () (ELit (LString " "))) (arm PWild () (ELit (LString "\t")))))
(DTypeSig false "tableOf" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "tableOf" ((PVar "rows")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EApp (EVar "concat") (EApp (EApp (EMethodRef "map") (EVar "fragment")) (EVar "f"))))) (EVar "row")))) (EVar "rows")))
(DProp false "parse undoes render, for fields holding delimiters, quotes, CR and LF" ((pp "rows" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))) (EBinOp "==" (EApp (EVar "parse") (EApp (EVar "render") (EApp (EVar "tableOf") (EVar "rows")))) (EApp (EVar "Ok") (EApp (EVar "tableOf") (EVar "rows")))))
(DProp false "parseWith undoes renderWith for tabs" ((pp "rows" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))) (EBinOp "==" (EApp (EApp (EVar "parseWith") (ELit (LChar "\t"))) (EApp (EApp (EVar "renderWith") (ELit (LChar "\t"))) (EApp (EVar "tableOf") (EVar "rows")))) (EApp (EVar "Ok") (EApp (EVar "tableOf") (EVar "rows")))))
(DTypeSig false "startLines" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "startLines" ((PVar "rows")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "line") (PCons (PVar "row") (PVar "rest"))) (EBinOp "::" (EVar "line") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "line") (EApp (EVar "lfCount") (EApp (EVar "render") (EListLit (EVar "row")))))) (EVar "rest")))))) (EApp (EApp (EVar "go") (ELit (LInt 1))) (EVar "rows"))))
(DTypeSig false "lfCount" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "lfCount" ((PVar "text")) (EApp (EApp (EDictApp "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "\n"))))) (EApp (EVar "chars") (EVar "text"))))
(DProp false "parseWithLines numbers each row by the line it starts on" ((pp "rows" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))) (EBlock (DoLet false false (PVar "table") (EApp (EVar "tableOf") (EVar "rows"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "parseWithLines") (ELit (LChar ","))) (EApp (EVar "render") (EVar "table"))) (EApp (EVar "Ok") (EApp (EApp (EVar "zip") (EApp (EVar "startLines") (EVar "table"))) (EVar "table")))))))
(DTest false "parseWithLines keeps the number of an empty line and counts CRLF once" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LString "a")))) (ETuple (ELit (LInt 2)) (EListLit)) (ETuple (ELit (LInt 3)) (EListLit (ELit (LString "b")) (ELit (LString "c\r\nd")))) (ETuple (ELit (LInt 5)) (EListLit (ELit (LString "e"))))))) (EApp (EApp (EVar "parseWithLines") (ELit (LChar ","))) (ELit (LString "a\r\n\r\nb,\"c\r\nd\"\r\ne")))))
(DTest false "the round trip holds on the awkward rows named outright" (EBlock (DoLet false false (PVar "rows") (EListLit (EListLit) (EListLit (ELit (LString ""))) (EListLit (ELit (LString "")) (ELit (LString ""))) (EListLit (ELit (LString "\""))) (EListLit (ELit (LString "a,\"b\"\r\nc"))) (EListLit (ELit (LString "\n"))) (EListLit))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "rows"))) (EApp (EVar "parse") (EApp (EVar "render") (EVar "rows")))))))
(DTypeSig false "mixed" (TyCon "String"))
(DFunDef false "mixed" () (EApp (EApp (EVar "take") (ELit (LInt 200))) (EApp (EApp (EVar "repeat") (ELit (LInt 30))) (ELit (LString "a,\"b\"\"\r\n ,")))))
(DTypeSig false "prefixOk" (TyFun (TyCon "Int") (TyCon "Expectation")))
(DFunDef false "prefixOk" ((PVar "k")) (EMatch (EApp (EVar "parse") (EApp (EApp (EVar "take") (EVar "k")) (EVar "mixed"))) (arm (PCon "Ok" PWild) () (EVar "pass")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "expectTextContainsAll") (EListLit (ELit (LString "unterminated quoted field")))) (EVar "e")))))
(DTest false "every prefix of a 200-character mixed input reads or is unterminated" (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "prefix ")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString ""))) (EApp (EVar "prefixOk") (EVar "k"))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 200)) true))))
(DTest false "a CR that ends the input ends the row" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "last field")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "a,b\r"))))) (ETuple (ELit (LString "single field")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")))))) (EApp (EVar "parse") (ELit (LString "a\r"))))) (ETuple (ELit (LString "after a row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "a\nb\r"))))) (ETuple (ELit (LString "after a delimiter")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "")))))) (EApp (EVar "parse") (ELit (LString "a,\r"))))) (ETuple (ELit (LString "after a quoted field")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")))))) (EApp (EVar "parse") (ELit (LString "\"a\"\r"))))) (ETuple (ELit (LString "after text joined to a quoted field")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "ab")))))) (EApp (EVar "parse") (ELit (LString "\"a\"b\r"))))))))
(DTest false "a line that is only a CR is the empty row" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "alone")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit)))) (EApp (EVar "parse") (ELit (LString "\r"))))) (ETuple (ELit (LString "before LF")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit)))) (EApp (EVar "parse") (ELit (LString "\r\n"))))) (ETuple (ELit (LString "between rows")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit) (EListLit (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "a\r\n\r\nb"))))) (ETuple (ELit (LString "first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit) (EListLit (ELit (LString "a")))))) (EApp (EVar "parse") (ELit (LString "\r\na\n"))))) (ETuple (ELit (LString "last")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit)))) (EApp (EVar "parse") (ELit (LString "a\n\r"))))))))
(DTest false "only the last CR of a line is a line ending" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "two before LF")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "\r")))))) (EApp (EVar "parse") (ELit (LString "\r\r\n"))))) (ETuple (ELit (LString "two at the end")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\r")))))) (EApp (EVar "parse") (ELit (LString "a\r\r"))))) (ETuple (ELit (LString "CR then field")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "\rx")))))) (EApp (EVar "parse") (ELit (LString "\rx\n"))))) (ETuple (ELit (LString "before a delimiter")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\r")) (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "a\r,b\n"))))) (ETuple (ELit (LString "mid-field before LF in a quote")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\r\nb")))))) (EApp (EVar "parse") (ELit (LString "\"a\r\nb\""))))))))
(DTest false "a quoted field followed by a line break" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "LF")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "\"a\"\n\"b\"\n"))))) (ETuple (ELit (LString "CRLF")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit (ELit (LString "b")))))) (EApp (EVar "parse") (ELit (LString "\"a\"\r\n\"b\"\r\n"))))) (ETuple (ELit (LString "CRLF after delimiter inside")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a,b"))) (EListLit (ELit (LString "c")))))) (EApp (EVar "parse") (ELit (LString "\"a,b\"\r\nc"))))) (ETuple (ELit (LString "empty quoted field")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "")) (ELit (LString "")))))) (EApp (EVar "parse") (ELit (LString "\"\",\"\"\r\n"))))) (ETuple (ELit (LString "CR kept inside the quotes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\r")))))) (EApp (EVar "parse") (ELit (LString "\"a\r\"\n"))))))))
(DTest false "leading and trailing line breaks" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "only LF")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit)))) (EApp (EVar "parse") (ELit (LString "\n"))))) (ETuple (ELit (LString "two LF")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit) (EListLit)))) (EApp (EVar "parse") (ELit (LString "\n\n"))))) (ETuple (ELit (LString "empty rows first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit) (EListLit) (EListLit (ELit (LString "a")))))) (EApp (EVar "parse") (ELit (LString "\n\na"))))) (ETuple (ELit (LString "blank line before the end")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a"))) (EListLit)))) (EApp (EVar "parse") (ELit (LString "a\n\n"))))) (ETuple (ELit (LString "only a delimiter, no break")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "")) (ELit (LString "")))))) (EApp (EVar "parse") (ELit (LString ","))))) (ETuple (ELit (LString "two delimiters")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "")) (ELit (LString "")) (ELit (LString "")))))) (EApp (EVar "parse") (ELit (LString ",,"))))))))
(DTest false "doubled quotes and what follows the closing quote" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "empty field")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "")))))) (EApp (EVar "parse") (ELit (LString "\"\""))))) (ETuple (ELit (LString "only a doubled quote")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "\"")))))) (EApp (EVar "parse") (ELit (LString "\"\"\"\""))))) (ETuple (ELit (LString "doubled quote inside")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\"b")))))) (EApp (EVar "parse") (ELit (LString "\"a\"\"b\""))))) (ETuple (ELit (LString "doubled quote last")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\"")))))) (EApp (EVar "parse") (ELit (LString "\"a\"\"\""))))) (ETuple (ELit (LString "doubled quote first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "\"a")))))) (EApp (EVar "parse") (ELit (LString "\"\"\"a\""))))) (ETuple (ELit (LString "doubled then joined text")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\"bc")))))) (EApp (EVar "parse") (ELit (LString "\"a\"\"b\"c"))))) (ETuple (ELit (LString "several doubled quotes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "\"\"\"")))))) (EApp (EVar "parse") (ELit (LString "\"\"\"\"\"\"\"\""))))) (ETuple (ELit (LString "quote then more quotes after close")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "ab\"c")) (ELit (LString "d")))))) (EApp (EVar "parse") (ELit (LString "\"a\"b\"c,d"))))) (ETuple (ELit (LString "delimiter ends the joined text")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "ab")) (ELit (LString "c\"")))))) (EApp (EVar "parse") (ELit (LString "\"a\"b,c\""))))) (ETuple (ELit (LString "joined text before CRLF")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "ab"))) (EListLit (ELit (LString "c")))))) (EApp (EVar "parse") (ELit (LString "\"a\"b\r\nc"))))) (ETuple (ELit (LString "doubled quote across a delimiter")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\",b")))))) (EApp (EVar "parse") (ELit (LString "\"a\"\",b\""))))) (ETuple (ELit (LString "quoted field across lines then more fields")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a\nb")) (ELit (LString "c"))) (EListLit (ELit (LString "d")))))) (EApp (EVar "parse") (ELit (LString "\"a\nb\",c\nd"))))))))
(DTest false "an unterminated quote names the line it opened on, in detail" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "after a quoted field with line breaks")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 3: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "\"a\nb\"\n\"c"))))) (ETuple (ELit (LString "after CRLF rows")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 3: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "a\r\nb\r\nc,\"d\r\n"))))) (ETuple (ELit (LString "second field of the row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "x\n\"a\",\"b\nc"))))) (ETuple (ELit (LString "after multi-byte text")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "é\n\"ü"))))) (ETuple (ELit (LString "a CR ends the unterminated text")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "\"a\r"))))) (ETuple (ELit (LString "doubled quotes only")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "\"\"\""))))) (ETuple (ELit (LString "closed fields before it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: unterminated quoted field")))) (EApp (EVar "parse") (ELit (LString "\"a\",\"b\"\"c"))))))))
(DTest false "multi-byte text in unquoted and quoted fields" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "unquoted")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "é")) (ELit (LString "日本"))) (EListLit (ELit (LString "ü")))))) (EApp (EVar "parse") (ELit (LString "é,日本\nü\n"))))) (ETuple (ELit (LString "quoted with the delimiter")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "ü,ö")) (ELit (LString "x")))))) (EApp (EVar "parse") (ELit (LString "\"ü,ö\",x\n"))))) (ETuple (ELit (LString "quoted with a line break")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "é\nè")))))) (EApp (EVar "parse") (ELit (LString "\"é\nè\""))))) (ETuple (ELit (LString "doubled quote between")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "é\"è")))))) (EApp (EVar "parse") (ELit (LString "\"é\"\"è\""))))) (ETuple (ELit (LString "joined after the closing quote")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "éü")) (ELit (LString "x")))))) (EApp (EVar "parse") (ELit (LString "\"é\"ü,x"))))) (ETuple (ELit (LString "CR after a multi-byte end")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "é"))) (EListLit (ELit (LString "ü")))))) (EApp (EVar "parse") (ELit (LString "é\r\nü\r"))))) (ETuple (ELit (LString "CR after a multi-byte quoted end")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "é")))))) (EApp (EVar "parse") (ELit (LString "\"é\"\r\n"))))) (ETuple (ELit (LString "four-byte characters")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "😀")) (ELit (LString "a😀b")))))) (EApp (EVar "parse") (ELit (LString "😀,a😀b\n"))))))))
(DTest false "a multi-byte delimiter" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "two bytes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c"))) (EListLit (ELit (LString "1")) (ELit (LString "2")) (ELit (LString "3")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "é"))) (ELit (LString "aébéc\n1é2é3\n"))))) (ETuple (ELit (LString "three bytes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "b"))) (EListLit (ELit (LString "c")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "§"))) (ELit (LString "a§b\nc\n"))))) (ETuple (ELit (LString "four bytes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "")) (ELit (LString "b")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "😀"))) (ELit (LString "a😀😀b"))))) (ETuple (ELit (LString "quoted holds it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "x§y")) (ELit (LString "z")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "§"))) (ELit (LString "\"x§y\"§z\n"))))) (ETuple (ELit (LString "comma is data")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a,b")) (ELit (LString "c")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "§"))) (ELit (LString "a,b§c"))))) (ETuple (ELit (LString "trailing delimiter")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "§"))) (ELit (LString "a§"))))) (ETuple (ELit (LString "joined text ends at it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "ab")) (ELit (LString "c")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "§"))) (ELit (LString "\"a\"b§c"))))) (ETuple (ELit (LString "CRLF after it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "b")))))) (EApp (EApp (EVar "parseWith") (ELit (LChar "§"))) (ELit (LString "a§b\r\n"))))) (ETuple (ELit (LString "unterminated")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: unterminated quoted field")))) (EApp (EApp (EVar "parseWith") (ELit (LChar "§"))) (ELit (LString "a§b\n\"c§d"))))) (ETuple (ELit (LString "round trip")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EListLit (ELit (LString "a§b")) (ELit (LString "c\"d"))) (EListLit)))) (EApp (EApp (EVar "parseWith") (ELit (LChar "§"))) (EApp (EApp (EVar "renderWith") (ELit (LChar "§"))) (EListLit (EListLit (ELit (LString "a§b")) (ELit (LString "c\"d"))) (EListLit)))))))))
(DTypeSig false "fragmentWide" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "fragmentWide" ((PVar "i")) (EMatch (EApp (EApp (EVar "floorMod") (EVar "i")) (ELit (LInt 10))) (arm (PLit (LInt 0)) () (ELit (LString "a"))) (arm (PLit (LInt 1)) () (ELit (LString "§"))) (arm (PLit (LInt 2)) () (ELit (LString "\""))) (arm (PLit (LInt 3)) () (ELit (LString "\r"))) (arm (PLit (LInt 4)) () (ELit (LString "\n"))) (arm (PLit (LInt 5)) () (ELit (LString "é"))) (arm (PLit (LInt 6)) () (ELit (LString ","))) (arm (PLit (LInt 7)) () (ELit (LString ""))) (arm (PLit (LInt 8)) () (ELit (LString "日"))) (arm PWild () (ELit (LString "\"\"")))))
(DTypeSig false "tableWide" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "tableWide" ((PVar "rows")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EApp (EVar "concat") (EApp (EApp (EMethodRef "map") (EVar "fragmentWide")) (EVar "f"))))) (EVar "row")))) (EVar "rows")))
(DProp false "parseWith undoes renderWith for a multi-byte delimiter and multi-byte text" ((pp "rows" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))) (EBinOp "==" (EApp (EApp (EVar "parseWith") (ELit (LChar "§"))) (EApp (EApp (EVar "renderWith") (ELit (LChar "§"))) (EApp (EVar "tableWide") (EVar "rows")))) (EApp (EVar "Ok") (EApp (EVar "tableWide") (EVar "rows")))))
(DTypeSig false "oneColumn" (TyCon "String"))
(DFunDef false "oneColumn" () (EApp (EApp (EVar "repeat") (ELit (LInt 20))) (EApp (EVar "concat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "v")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "\n"))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 1000)) true)))))
(DTypeSig false "eightColumns" (TyCon "String"))
(DFunDef false "eightColumns" () (EApp (EApp (EVar "repeat") (ELit (LInt 100))) (EApp (EVar "concat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString ",b,c,d,e,f,g,\"h"))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "\"\r\n"))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 200)) true)))))
(DTypeSig false "shape" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "shape" ((PCon "Ok" (PVar "rows"))) (EApp (EVar "Ok") (ETuple (EApp (EMethodRef "length") (EVar "rows")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PVar "row")) (EBinOp "+" (EVar "n") (EApp (EMethodRef "length") (EVar "row"))))) (ELit (LInt 0))) (EVar "rows")))))
(DFunDef false "shape" ((PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EVar "e")))
(DTest false "a one-column file of 20,000 lines reads to that many rows" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "shape")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (ELit (LInt 20000)) (ELit (LInt 20000))))) (EApp (EVar "shape") (EApp (EVar "parse") (EVar "oneColumn"))))) (ETuple (ELit (LString "last row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EListLit (ELit (LString "v1000")))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "rows")) (EApp (EVar "last") (EVar "rows")))) (EApp (EVar "parse") (EVar "oneColumn"))))))))
(DTest false "an eight-column file of 20,000 lines reads to that many rows" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "shape")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (ELit (LInt 20000)) (ELit (LInt 160000))))) (EApp (EVar "shape") (EApp (EVar "parse") (EVar "eightColumns"))))) (ETuple (ELit (LString "last row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EListLit (ELit (LString "a200")) (ELit (LString "b")) (ELit (LString "c")) (ELit (LString "d")) (ELit (LString "e")) (ELit (LString "f")) (ELit (LString "g")) (ELit (LString "h200")))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "rows")) (EApp (EVar "last") (EVar "rows")))) (EApp (EVar "parse") (EVar "eightColumns"))))))))
