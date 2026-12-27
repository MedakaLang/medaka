# META
source_lines=1587
stages=DESUGAR,MARK
# SOURCE
-- Tests for the array-of-tables readers in `stdlib/toml.mdk`.

import toml.{
  Toml(..), TomlValue(..), parse, parseKeepingRepeats, tableCount, tableEntry,
  tableEntries, getString, tableNames
}
import int.{floorMod}
import test.{
  expectAll, expectEach, expectEqual, expectErrContains, expectOkThen
}

multi : String
multi =
  """
[package]
name = "p"
[[gate]]
name = "a"
shard = 1
[[other]]
name = "x"
[[gate]]
name = "b"
[[other]]
name = "y"
[[gate]]
name = "c"
shard = 3
"""

load : String -> Toml
load src = match parse src
  Ok doc => doc
  Err e => panic e

entriesByIndex : String -> Toml -> List (Option Toml)
entriesByIndex name doc =
  map (i => tableEntry name i doc) [0..tableCount name doc]

test "tableEntries equals tableEntry at every index, on a multi-table document" =
  let doc = load multi
  expectOkThen
    (es => expectEqual (map Some es) (entriesByIndex "gate" doc))
    (tableEntries "gate" doc)

test "tableEntries agrees with tableEntry for a second table in the same document" =
  let doc = load multi
  expectOkThen
    (es => expectEqual (map Some es) (entriesByIndex "other" doc))
    (tableEntries "other" doc)

test "tableEntries keeps document order" =
  expectOkThen
    (es =>
      expectEqual [Some "a", Some "b", Some "c"] (map (getString "name") es))
    (tableEntries "gate" (load multi))

test "tableEntries entries carry unqualified keys" =
  expectOkThen
    (es => expectEqual [Some "1"] (map (getString "name") es))
    (tableEntries "gate" (load "[[gate]]\nname = \"1\""))

test "tableEntries is empty when there are no entries" =
  expectOkThen
    (es => expectEqual 0 (length es))
    (tableEntries "gate" (load "[package]\nname = \"p\""))

test "tableEntries does not take a longer table name for a prefix" =
  expectOkThen
    (es => expectEqual 1 (length es))
    (tableEntries
      "gate"
      (load "[[gate]]\nname = \"a\"\n[[gates]]\nname = \"b\""))

test "tableEntries refuses an index past the limit, naming the table and the index" =
  expectEqual
    (Err "too many [[gate]] entries: index 5000000 is past the limit of 100000")
    (tableEntries "gate" (load "[gate.5000000]\nname = \"x\""))

test "tableEntries refuses the first index past the limit" =
  expectEqual
    (Err "too many [[gate]] entries: index 100000 is past the limit of 100000")
    (tableEntries "gate" (load "[gate.100000]\nname = \"x\""))

test "tableEntries refuses the largest index an Int holds" =
  expectEqual
    (Err
      "too many [[gate]] entries: index 4611686018427387903 is past the limit of 100000")
    (tableEntries "gate" (load "[gate.4611686018427387903]\nname = \"x\""))

test "tableCount of the largest index an Int holds does not overflow" =
  expectEqual
    4611686018427387903
    (tableCount "gate" (load "[gate.4611686018427387903]\nname = \"x\""))

test "tableEntry of the largest index an Int holds is present" =
  expectEqual
    (Some (Toml [("name", TString "x")]))
    (tableEntry
      "gate"
      4611686018427387903
      (load "[gate.4611686018427387903]\nname = \"x\""))

test "tableEntry of a negative index is None" =
  expectEqual None (tableEntry "gate" (0 - 1) (load multi))

test "tableEntry one past the last entry is None" =
  expectEqual None (tableEntry "gate" 3 (load multi))

test "tableEntry of the last entry is present" =
  expectEqual
    (Some "c")
    (tableEntry "gate" 2 (load multi) |> flatMap (getString "name"))

test "a key holding a no-break space is no bare key" =
  expectErrContains "is not a bare key" (parse "key\u{a0} = 1\n")

test "a table header with a no-break space inside the brackets is refused" =
  expectErrContains "is not a TOML table name" (parse "[a\u{a0}]\nk = \"v\"\n")

-- Each header spelling, including brackets inside brackets and empty names.
test "the one header matcher reads every spelling" = expectEach [
  ("[a]", expectEqual (Ok (Toml [("a.k", TInt 1)])) (parse "[a]\nk = 1")),
  ("[ a ]", expectEqual (Ok (Toml [("a.k", TInt 1)])) (parse "[ a ]\nk = 1")),
  (
    "[a] # c",
    expectEqual (Ok (Toml [("a.k", TInt 1)])) (parse "[a] # c\nk = 1"),
  ),
  ("[[a]]", expectEqual (Ok (Toml [("a.0.k", TInt 1)])) (parse "[[a]]\nk = 1")),
  (
    "[[ a ]]",
    expectEqual (Ok (Toml [("a.0.k", TInt 1)])) (parse "[[ a ]]\nk = 1"),
  ),
  ("[]", expectEqual (Err "line 1: expected '=' in: []") (parse "[]\nk = 1")),
  ("[[]]", expectErrContains "is not a TOML table name" (parse "[[]]\nk = 1")),
  (
    "[[]]]",
    expectErrContains "is not a TOML table name" (parse "[[]]]\nk = 1"),
  ),
  ("[a]]", expectErrContains "is not a TOML table name" (parse "[a]]\nk = 1")),
  ("[[a]", expectErrContains "is not a TOML table name" (parse "[[a]\nk = 1")),
  (
    "[a] b",
    expectEqual (Err "line 1: expected '=' in: [a] b") (parse "[a] b\nk = 1"),
  ),
  (
    "[\"a\"]",
    expectEqual (Ok (Toml [("a.k", TInt 1)])) (parse "[\"a\"]\nk = 1"),
  ),
  ("[a.b]", expectEqual (Ok (Toml [("a.b.k", TInt 1)])) (parse "[a.b]\nk = 1")),
  (
    "[[a]] # c",
    expectEqual (Ok (Toml [("a.0.k", TInt 1)])) (parse "[[a]] # c\nk = 1"),
  ),
  (" [a] ", expectEqual (Ok (Toml [("a.k", TInt 1)])) (parse " [a] \nk = 1")),
  ("[ ]", expectEqual (Ok (Toml [("k", TInt 1)])) (parse "[ ]\nk = 1")),
]

-- ── Keys and table names ─────────────────────────────────────────────────────

-- A key is read as TOML 1.0 reads it: bare, basic-quoted (escapes decoded) or
-- literal-quoted.
test "a key is a bare, a basic-quoted or a literal-quoted key" = expectEach [
  ("bare", expectEqual (Ok (Toml [("a-B_1", TInt 1)])) (parse "a-B_1 = 1")),
  (
    "basic-quoted",
    expectEqual (Ok (Toml [("stdc++", TInt 1)])) (parse "\"stdc++\" = 1"),
  ),
  ("literal-quoted", expectEqual (Ok (Toml [("m", TInt 1)])) (parse "'m' = 1")),
  (
    "a quoted bare key",
    expectEqual (Ok (Toml [("m", TInt 1)])) (parse "\"m\" = 1"),
  ),
  (
    "an escape decodes",
    expectEqual (Ok (Toml [("a\"b\n", TInt 1)])) (parse "\"a\\\"b\\n\" = 1"),
  ),
  (
    "a literal key has no escapes",
    expectEqual (Ok (Toml [("a\\n", TInt 1)])) (parse "'a\\n' = 1"),
  ),
  (
    "an `=` inside quotes",
    expectEqual (Ok (Toml [("a=b", TInt 1)])) (parse "\"a=b\" = 1"),
  ),
  (
    "a `#` inside quotes",
    expectEqual (Ok (Toml [("a#b", TInt 1)])) (parse "\"a#b\" = 1 # c"),
  ),
  (
    "a `#` inside a literal key",
    expectEqual (Ok (Toml [("a#b", TInt 1)])) (parse "'a#b' = 1 # c"),
  ),
  (
    "a quote of the other kind inside",
    expectEqual (Ok (Toml [("a'b", TInt 1)])) (parse "\"a'b\" = 1"),
  ),
  (
    "spaces around the key",
    expectEqual (Ok (Toml [("m", TInt 1)])) (parse "  \"m\"  =  1"),
  ),
  (
    "under a header",
    expectEqual
      (Ok (Toml [("foreign-libraries.stdc++", TString "")]))
      (parse "[foreign-libraries]\n\"stdc++\" = \"\""),
  ),
]

test "a key that is no TOML key is refused and says to quote it" = expectEach [
  (
    "a plus sign",
    expectErrContains "key 'stdc++' is not a bare key" (parse "stdc++ = \"\""),
  ),
  (
    "a space",
    expectErrContains "key 'a b' is not a bare key" (parse "a b = 1"),
  ),
  (
    "a no-break space",
    expectErrContains "write it in quotes" (parse "a\u{a0}b = 1"),
  ),
  (
    "a quote in a bare key",
    expectErrContains "key 'json5'' is not a bare key" (parse "json5' = 1"),
  ),
  (
    "text after a quoted key",
    expectErrContains "is not a bare key" (parse "\"a\" b = 1"),
  ),
  ("no key", expectErrContains "empty key" (parse "= 1")),
  ("no `=` at all", expectErrContains "expected '=' in: a b" (parse "a b")),
  (
    "no `=` after a quoted key",
    expectErrContains "expected '=' in: \"a\"" (parse "\"a\""),
  ),
]

test "a quoted key may hold a dot, and its name keeps the quotes" = expectEach [
  (
    "a basic-quoted key",
    expectEqual
      (Ok (Toml [("deps.\"lodash.merge\"", TString "^1")]))
      (parse "[deps]\n\"lodash.merge\" = \"^1\""),
  ),
  (
    "a literal-quoted key",
    expectEqual (Ok (Toml [("\"a.b\"", TInt 1)])) (parse "'a.b' = 1"),
  ),
  (
    "an escaped dot",
    expectEqual (Ok (Toml [("\"a.b\"", TInt 1)])) (parse "\"a\\u002eb\" = 1"),
  ),
  (
    "a header segment",
    expectEqual
      (Ok (Toml [("deps.\"lodash.merge\".version", TString "^1")]))
      (parse "[deps.\"lodash.merge\"]\nversion = \"^1\""),
  ),
  (
    "an array-of-tables segment",
    expectEqual
      (Ok (Toml [("deps.\"a.b\".0.k", TInt 1)]))
      (parse "[[deps.'a.b']]\nk = 1"),
  ),
  (
    "a key holding a quote and a backslash",
    expectEqual
      (Ok (Toml [("\"a\\\"\\\\.b\"", TInt 1)]))
      (parse "'a\"\\.b' = 1"),
  ),
  (
    "a key that starts with a quote is quoted, so no segment is mistaken for one",
    expectEqual (Ok (Toml [("\"\\\"x\"", TInt 1)])) (parse "'\"x' = 1"),
  ),
  (
    "a key with a quote inside and no dot is as it was",
    expectEqual (Ok (Toml [("a\"b", TInt 1)])) (parse "'a\"b' = 1"),
  ),
  (
    "two segments are not one quoted segment",
    expectEqual
      (Ok (Toml [("\"\\\"x\".y\"", TInt 1)]))
      (parse "['\"x']\n'y\"' = 1"),
  ),
  (
    "and one quoted segment is not two",
    expectEqual (Ok (Toml [("\"x.y\"", TInt 1)])) (parse "'x.y' = 1"),
  ),
  (
    "a lookup by the quoted name",
    expectOkThen
      (doc =>
        expectEqual
          [Some "^1", None]
          [
            getString "deps.\"lodash.merge\"" doc,
            getString "deps.lodash.merge" doc,
          ])
      (parse "[deps]\n\"lodash.merge\" = \"^1\""),
  ),
]

-- A quoted key that holds a dot is not the dotted path of the same text.
test "a quoted key holding a dot is not a dotted table path" = expectEach [
  (
    "key beside a table",
    expectEqual
      (Ok
        (Toml [
          ("deps.\"lodash.merge\"", TInt 1),
          ("deps.lodash.merge", TInt 2),
        ]))
      (parse "[deps]\n\"lodash.merge\" = 1\n[deps.lodash]\nmerge = 2"),
  ),
  (
    "key and table of the same text",
    expectEqual
      (Ok (Toml [("\"a.b\"", TInt 1), ("a.b.k", TInt 2)]))
      (parse "\"a.b\" = 1\n[a.b]\nk = 2"),
  ),
  (
    "a key that would be an array entry's field",
    expectEqual
      (Ok (Toml [("\"gate.0.name\"", TString "x")]))
      (parse "\"gate.0.name\" = \"x\""),
  ),
  (
    "so it is no array-of-tables entry",
    expectOkThen
      (doc => expectEqual 0 (tableCount "gate" doc))
      (parse "\"gate.0.name\" = \"x\""),
  ),
  (
    "a segment of a table inside an array of tables is still found",
    expectErrContains
      "table 'a.\"b.c\"' is opened twice"
      (parse "[a.\"b.c\"]\n[a.\"b.c\"]"),
  ),
  (
    "a table written twice under a dotted segment",
    expectErrContains
      "in one element of `[[a]]`"
      (parse "[[a]]\n[a.\"b.c\"]\n[a.\"b.c\"]"),
  ),
  (
    "a key and a table of the same quoted name",
    expectErrContains
      "'\"a.b\"' is written as a key"
      (parse "\"a.b\" = 1\n[\"a.b\"]"),
  ),
  (
    "a key and a table below it",
    expectErrContains "is written as a key" (parse "\"a.b\" = 1\n[\"a.b\".c]"),
  ),
]

test "a key that is empty or dotted is refused" = expectEach [
  ("empty", expectErrContains "empty key" (parse "\"\" = 1")),
  ("a dotted bare key", expectErrContains "dotted key 'a.b'" (parse "a.b = 1")),
  (
    "a quoted segment, dotted",
    expectErrContains "dotted key '\"a\".b'" (parse "\"a\".b = 1"),
  ),
  (
    "a spaced dotted key",
    expectErrContains "dotted key 'a . b'" (parse "a . b = 1"),
  ),
]

test "a quoted key that does not decode is refused" = expectEach [
  (
    "unknown escape",
    expectErrContains "unknown escape '\\q'" (parse "\"a\\qb\" = 1"),
  ),
  ("unterminated", expectErrContains "unterminated string" (parse "\"a = 1")),
  (
    "unterminated literal",
    expectErrContains "unterminated string" (parse "'a = 1"),
  ),
  (
    "raw control",
    expectErrContains
      "raw control character U+0001"
      (parse ("\"a" ++ codeStr 1 ++ "\" = 1")),
  ),
]

-- The segments of a header are keys; a name is their segments joined by `.`.
test "a table name is bare or quoted segments joined by a dot" = expectEach [
  (
    "quoted",
    expectEqual
      (Ok (Toml [("target.profile", TInt 1)]))
      (parse "[\"target\"]\nprofile = 1"),
  ),
  (
    "literal",
    expectEqual
      (Ok (Toml [("target.profile", TInt 1)]))
      (parse "['target']\nprofile = 1"),
  ),
  (
    "dotted",
    expectEqual (Ok (Toml [("a.b.k", TInt 1)])) (parse "[a.b]\nk = 1"),
  ),
  (
    "quoted and bare",
    expectEqual (Ok (Toml [("a.b.k", TInt 1)])) (parse "[ \"a\" . b ]\nk = 1"),
  ),
  (
    "escape",
    expectEqual (Ok (Toml [("a b.k", TInt 1)])) (parse "[\"a\\u0020b\"]\nk = 1"),
  ),
  (
    "an array of tables",
    expectEqual (Ok (Toml [("a.b.0.k", TInt 1)])) (parse "[[\"a\".b]]\nk = 1"),
  ),
  (
    "a `#` inside quotes",
    expectEqual (Ok (Toml [("a#b.k", TInt 1)])) (parse "[\"a#b\"] # c\nk = 1"),
  ),
  (
    "a `]` inside quotes",
    expectEqual (Ok (Toml [("a]b.k", TInt 1)])) (parse "[\"a]b\"]\nk = 1"),
  ),
]

test "a table name that is no TOML name is refused" = expectEach [
  (
    "a space in a bare segment",
    expectErrContains "table name 'a b'" (parse "[a b]"),
  ),
  ("an empty segment", expectErrContains "table name 'a..b'" (parse "[a..b]")),
  ("a leading dot", expectErrContains "table name '.a'" (parse "[.a]")),
  ("a trailing dot", expectErrContains "table name 'a.'" (parse "[a.]")),
  (
    "an empty quoted segment",
    expectErrContains "table name '\"\"'" (parse "[\"\"]"),
  ),
  ("a plus sign", expectErrContains "is not a TOML table name" (parse "[a+b]")),
  (
    "an unterminated quote",
    expectErrContains "unterminated string" (parse "[\"a]"),
  ),
]

-- After a trailing `.` the next segment would start at the end of the text.
test "a table name that ends in a dot is refused" = expectEach [
  ("[a.]", expectErrContains "table name 'a.'" (parse "[a.]\nk = 1")),
  ("[[a.]]", expectErrContains "table name 'a.'" (parse "[[a.]]\nk = 1")),
  ("[a . ]", expectErrContains "table name 'a .'" (parse "[a . ]\nk = 1")),
  (
    "[\"a\".]",
    expectErrContains "table name '\"a\".'" (parse "[\"a\".]\nk = 1"),
  ),
]

-- ── Basic-string escapes ─────────────────────────────────────────────────────

-- The one-character string for a code point.
codeStr : Int -> String
codeStr n = match charFromCode n
  Some c => charToStr c
  None => ""

str : String -> Result String Toml
str v = Ok (Toml [("k", TString v)])

test "each TOML escape decodes" = expectEach [
  ("\\b", expectEqual (str (codeStr 8)) (parse "k = \"\\b\"")),
  ("\\t", expectEqual (str (codeStr 9)) (parse "k = \"\\t\"")),
  ("\\n", expectEqual (str (codeStr 10)) (parse "k = \"\\n\"")),
  ("\\f", expectEqual (str (codeStr 12)) (parse "k = \"\\f\"")),
  ("\\r", expectEqual (str (codeStr 13)) (parse "k = \"\\r\"")),
  ("\\\"", expectEqual (str "\"") (parse "k = \"\\\"\"")),
  ("\\\\", expectEqual (str "\\") (parse "k = \"\\\\\"")),
  ("\\u00e9", expectEqual (str "é") (parse "k = \"\\u00e9\"")),
  ("\\u00E9", expectEqual (str "é") (parse "k = \"\\u00E9\"")),
  (
    "\\U0001F600",
    expectEqual (str (codeStr 128512)) (parse "k = \"\\U0001F600\""),
  ),
  ("mixed", expectEqual (str "a\nb\"c") (parse "k = \"a\\nb\\\"c\"")),
  (
    "a raw tab",
    expectEqual (str (codeStr 9)) (parse ("k = \"" ++ codeStr 9 ++ "\"")),
  ),
]

test "an invalid string is an Err naming the key and the character" = expectEach
  [
    (
      "unknown escape",
      expectErrContains "key 'k': unknown escape '\\q'" (parse "k = \"a\\qb\""),
    ),
    (
      "surrogate",
      expectErrContains
        "key 'k': U+d800 is not a Unicode scalar value"
        (parse "k = \"\\uD800\""),
    ),
    (
      "past U+10FFFF",
      expectErrContains
        "U+110000 is not a Unicode scalar value"
        (parse "k = \"\\U00110000\""),
    ),
    (
      "short \\u",
      expectErrContains
        "key 'k': \\u needs 4 hex digits"
        (parse "k = \"\\u12\""),
    ),
    (
      "short \\U",
      expectErrContains
        "key 'k': \\U needs 8 hex digits"
        (parse "k = \"\\U0001F60\""),
    ),
    (
      "raw LF",
      expectErrContains
        "key 'k': unterminated string"
        (parse ("k = \"a" ++ codeStr 10 ++ "b\"")),
    ),
    (
      "missing closing quote",
      expectErrContains
        "key 'k': unterminated string (a string must close on the same line"
        (parse "k = \"abc"),
    ),
    (
      "escape of a control character",
      expectErrContains
        "key 'k': unknown escape U+0001"
        (parse ("k = \"a\\" ++ codeStr 1 ++ "b\"")),
    ),
    (
      "raw U+0001",
      expectErrContains
        "key 'k': raw control character U+0001"
        (parse ("k = \"" ++ codeStr 1 ++ "\"")),
    ),
    (
      "raw DEL",
      expectErrContains
        "key 'k': raw control character U+007f"
        (parse ("k = \"" ++ codeStr 127 ++ "\"")),
    ),
    (
      "in an array",
      expectErrContains
        "key 'xs': unknown escape '\\q'"
        (parse "xs = [\"ok\", \"\\q\"]"),
    ),
  ]

-- The backslash is the last character, so its escape would start at the end.
test "a string that ends in a backslash is unterminated" = expectEach [
  (
    "a value",
    expectErrContains "key 'k': unterminated string" (parse "k = \"a\\"),
  ),
  (
    "an array item",
    expectErrContains "key 'xs': unterminated string" (parse "xs = [\"a\\"),
  ),
  (
    "a quoted key",
    expectErrContains "(quoted key)': unterminated string" (parse "\"a\\"),
  ),
]

test "an escaped quote does not end a string or start a comment" = expectEach [
  ("quote then hash", expectEqual (str "a\"#b") (parse "k = \"a\\\"#b\" # c")),
  (
    "escaped backslash closes",
    expectEqual (str "a\\") (parse "k = \"a\\\\\" # c"),
  ),
  (
    "backslash outside a string is not special",
    expectEqual (Ok (Toml [("k", TInt 1)])) (parse "k = 1 # \\"),
  ),
]

test "an array of strings with escapes parses" =
  expectEqual
    (Ok (Toml [("xs", TArray ["a\"b", "c\\d", "e\nf"])]))
    (parse "xs = [\"a\\\"b\", \"c\\\\d\", \"e\\nf\"] # note")

test "display spells escapes the way parse reads them" = expectEach [
  (
    "quote and backslash",
    expectEqual "\"a\\\"\\\\\"" (display (TString "a\"\\")),
  ),
  ("newline", expectEqual "\"\\n\"" (display (TString "\n"))),
  ("control", expectEqual "\"\\u0001\"" (display (TString (codeStr 1)))),
  ("array", expectEqual "[\"x\\\"y\", \"z\"]" (display (TArray ["x\"y", "z"]))),
]

-- A string built from arbitrary code points below U+012C: quotes, backslashes,
-- newlines and every other control character all occur.
stringOfCodes : List Int -> String
stringOfCodes ns = stringConcat (map (n => codeStr (floorMod n 300)) ns)

prop "parse reads back what display writes for a string" (ns : List Int) =
  let s = stringOfCodes ns
  parse ("k = " ++ display (TString s)) == str s

prop "parse reads back what display writes for an array of strings" (ns : List Int) (ms : List Int) =
  let xs = [stringOfCodes ns, stringOfCodes ms]
  parse ("xs = " ++ display (TArray xs)) == Ok (Toml [("xs", TArray xs)])

-- ── A name defined twice ─────────────────────────────────────────────────────

test "a key defined twice in one table is refused, by its qualified name" = expectEach
  [
    (
      "at the top",
      expectErrContains "key 'a' is defined twice" (parse "a = 1\na = 2"),
    ),
    (
      "in a table",
      expectErrContains
        "key 'package.name' is defined twice"
        (parse "[package]\nname = \"a\"\nversion = \"1\"\nname = \"b\""),
    ),
    (
      "in an element of an array of tables",
      expectErrContains
        "key 'gate.1.name' is defined twice"
        (parse "[[gate]]\nname = \"a\"\n[[gate]]\nname = \"b\"\nname = \"c\""),
    ),
    (
      "under two spellings of one key",
      expectErrContains "key 'a' is defined twice" (parse "a = 1\n\"a\" = 2"),
    ),
    (
      "with the same value",
      expectErrContains "key 'a' is defined twice" (parse "a = 1\na = 1"),
    ),
  ]

test "the same key in two tables, and in two elements, is two keys" = expectEach
  [
    (
      "two tables",
      expectEqual
        (Ok (Toml [("a.name", TString "x"), ("b.name", TString "y")]))
        (parse "[a]\nname = \"x\"\n[b]\nname = \"y\""),
    ),
    (
      "two elements",
      expectEqual
        (Ok (Toml [("t.0.k", TInt 1), ("t.1.k", TInt 1)]))
        (parse "[[t]]\nk = 1\n[[t]]\nk = 1"),
    ),
    (
      "a table and the top level",
      expectEqual
        (Ok (Toml [("k", TInt 1), ("a.k", TInt 2)]))
        (parse "k = 1\n[a]\nk = 2"),
    ),
  ]

test "a name written both as a key and as a table is refused" = expectEach [
  (
    "a key, then its table",
    expectEqual
      (Err
        "line 2: 'a' is written as a key on line 1 and as the table `a` on line 2; a TOML document gives a name one meaning")
      (parse "a = \"x\"\n[a]\ny = 1"),
  ),
  (
    "a key, then a table inside it",
    expectErrContains
      "'a' is written as a key on line 1 and as the table `a.b.c` on line 3"
      (parse "a = 1\n\n[a.b.c]\ny = 1"),
  ),
  (
    "a table, then the key in its parent",
    expectErrContains
      "line 4: 'x.a' is written as a key on line 4 and as the table `x.a` on line 1"
      (parse "[x.a]\nk = 1\n[x]\na = 2"),
  ),
  (
    "a key and an array of tables",
    expectErrContains
      "'gate' is written as a key on line 1 and as the table `gate` on line 2"
      (parse "gate = 1\n[[gate]]\nname = \"a\""),
  ),
  (
    "a key that only starts like a table's name is no clash",
    expectEqual
      (Ok (Toml [("ab", TInt 1), ("a.k", TInt 2)]))
      (parse "ab = 1\n[a]\nk = 2"),
  ),
]

test "a scalar that is not read says which form it has" = expectEach [
  (
    "an integer one past the largest",
    expectErrContains
      "an integer outside -4611686018427387904 to 4611686018427387903 is not read"
      (parse "n = 4611686018427387904"),
  ),
  (
    "a negative integer one past the smallest",
    expectErrContains "an integer outside" (parse "n = -4611686018427387905"),
  ),
  (
    "the largest integer is read",
    expectEqual
      (Ok (Toml [("n", TInt 4611686018427387903)]))
      (parse "n = 4611686018427387903"),
  ),
  (
    "an integer with a digit separator",
    expectErrContains
      "(an integer with `_` between its digits is not read"
      (parse "n = 1_000"),
  ),
  (
    "a hexadecimal integer",
    expectErrContains
      "(a hexadecimal, octal or binary integer is not read"
      (parse "n = 0x10"),
  ),
  (
    "a literal string",
    expectErrContains "(a literal string is not read" (parse "k = 'C:\\dir'"),
  ),
  (
    "a multi-line string",
    expectErrContains
      "(a multi-line string is not read"
      (parse "k = \"\"\"\nline\n\"\"\""),
  ),
  (
    "an array over two lines",
    expectErrContains
      "line 1: array for key 'm' is not closed on its line; an array written over more than one line is not read"
      (parse "m = [\n  \"a\",\n]"),
  ),
  ("a float", expectErrContains "(a float is not read" (parse "x = 6.02e+23")),
  ("a float word", expectErrContains "(a float is not read" (parse "x = -inf")),
  (
    "a date",
    expectErrContains "(a date or a time is not read" (parse "d = 1979-05-27"),
  ),
  (
    "a time",
    expectErrContains "(a date or a time is not read" (parse "t = 07:32:00"),
  ),
  (
    "a bare word keeps the list of what is read",
    expectErrContains
      "(expected a quoted string, a string array, an integer, or true/false)"
      (parse "k = vendor"),
  ),
  (
    "an array of integers",
    expectErrContains
      "array for key 'p' holds an item that is not a quoted string (it starts with '1')"
      (parse "p = [1, 2]"),
  ),
]

test "a table opened twice is refused and names the array-of-tables form" = expectEach
  [
    (
      "with different keys",
      expectErrContains
        "line 5: table 'task' is opened twice (first on line 1) (`[task]`)"
        (parse "[task]\na = 1\n[other]\nb = 2\n[task]\nc = 3"),
    ),
    (
      "the way out",
      expectErrContains
        "an array of tables is written `[[task]]`"
        (parse "[task]\n[task]"),
    ),
    (
      "a dotted name",
      expectErrContains
        "table 'task.build' is opened twice"
        (parse "[task.build]\na = 1\n[task.build]\nb = 2"),
    ),
    (
      "under two spellings",
      expectErrContains "table 'a' is opened twice" (parse "[a]\n[\"a\"]"),
    ),
  ]

test "a table and its sub-table are two tables" =
  expectEqual
    (Ok (Toml [("a.b.k", TInt 1), ("a.k", TInt 2)]))
    (parse "[a.b]\nk = 1\n[a]\nk = 2")

test "the top-level table may be opened again" =
  expectEqual
    (Ok (Toml [("k", TInt 1), ("a.k", TInt 2), ("j", TInt 3)]))
    (parse "k = 1\n[a]\nk = 2\n[ ]\nj = 3")

test "a key repeated across two openings of the top-level table is refused" =
  expectErrContains "key 'k' is defined twice" (parse "k = 1\n[a]\n[ ]\nk = 3")

test "one name is a table or an array of tables, not both" = expectEach [
  (
    "table first",
    expectErrContains
      "line 3: 'a' is opened both as a table (`[a]`) and as an array of tables (`[[a]]`) (first on line 1)"
      (parse "[a]\nk = 1\n[[a]]\nk = 2"),
  ),
  (
    "array first",
    expectErrContains
      "line 3: 'a' is opened both as a table (`[a]`) and as an array of tables (`[[a]]`) (first on line 1)"
      (parse "[[a]]\nk = 1\n[a]\nj = 2"),
  ),
]

test "a table under an array of tables belongs to its last element" = expectEach
  [
    (
      "one element",
      expectEqual
        (Ok (Toml [("s.0.name", TString "a"), ("s.0.t.q", TBool True)]))
        (parse "[[s]]\nname = \"a\"\n[s.t]\nq = true"),
    ),
    (
      "the same table under each element",
      expectEqual
        (Ok (Toml [("gate.0.env.k", TInt 1), ("gate.1.env.k", TInt 2)]))
        (parse "[[gate]]\n[gate.env]\nk = 1\n[[gate]]\n[gate.env]\nk = 2"),
    ),
    (
      "an array of tables inside an element",
      expectEqual
        (Ok
          (Toml [
            ("a.0.b.0.k", TInt 1),
            ("a.0.b.1.k", TInt 2),
            ("a.1.b.0.k", TInt 3),
          ]))
        (parse "[[a]]\n[[a.b]]\nk = 1\n[[a.b]]\nk = 2\n[[a]]\n[[a.b]]\nk = 3"),
    ),
    (
      "the table names",
      expectEqual
        (Ok ["s.0", "s.0.t", "s.1", "s.1.t"])
        (tableNames "[[s]]\n[s.t]\n[[s]]\n[s.t]"),
    ),
    (
      "a table opened twice in one element",
      expectErrContains
        "line 3: table 'gate.0.env' is opened twice in one element of `[[gate]]` (first on line 2)"
        (parse "[[gate]]\n[gate.env]\n[gate.env]"),
    ),
  ]

test "parseKeepingRepeats reads what parse refuses, in the order written" = expectEach
  [
    (
      "a key",
      expectEqual
        (Ok (Toml [("a", TInt 1), ("a", TInt 2)]))
        (parseKeepingRepeats "a = 1\na = 2"),
    ),
    (
      "a table",
      expectEqual
        (Ok (Toml [("t.a", TInt 1), ("t.b", TInt 2)]))
        (parseKeepingRepeats "[t]\na = 1\n[t]\nb = 2"),
    ),
    (
      "a lookup answers with the first",
      expectEqual
        (Ok (Some "x"))
        (map (getString "k") (parseKeepingRepeats "k = \"x\"\nk = \"y\"")),
    ),
  ]

prop "parse and parseKeepingRepeats agree on a document that repeats nothing" (n : Int) =
  let keys =
    map (i => "k\{intToString i} = \{intToString i}") [0..floorMod n 40]
  let text = stringConcat (map (++ "\n") keys)
  parse text == parseKeepingRepeats text

-- ── The line an error names ──────────────────────────────────────────────────

test "an error names the line it is about, counting blank and comment lines" = expectEach
  [
    (
      "the first line",
      expectEqual (Err "line 1: expected '=' in: bad") (parse "bad"),
    ),
    (
      "after blank lines",
      expectEqual (Err "line 4: expected '=' in: bad") (parse "\n\n\nbad"),
    ),
    (
      "after comment lines and a trailing comment",
      expectEqual
        (Err "line 4: expected '=' in: bad")
        (parse "# one\na = 1 # two\n  # three\nbad"),
    ),
    (
      "after a header",
      expectEqual (Err "line 2: expected '=' in: bad") (parse "[a]\nbad"),
    ),
    (
      "after an array-of-tables header",
      expectEqual
        (Err "line 4: expected '=' in: bad")
        (parse "[[a]]\nk = 1\n[[a]]\nbad"),
    ),
    (
      "a header that is no table name",
      expectErrContains "line 3: table name 'a b'" (parse "k = 1\n\n[a b]"),
    ),
    (
      "a value that cannot be read",
      expectErrContains
        "line 2: unsupported value for key 'k': x"
        (parse "[t]\nk = x"),
    ),
    (
      "a last line with no newline",
      expectEqual
        (Err "line 3: trailing content after value for key 'k': y")
        (parse "a = 1\nb = 2\nk = \"v\" y"),
    ),
    (
      "a last line with a newline",
      expectEqual
        (Err "line 3: trailing content after value for key 'k': y")
        (parse """
a = 1
b = 2
k = "v" y
"""),
    ),
    (
      "the first bad line of several",
      expectErrContains "line 2: " (parse "a = 1\nb\nc"),
    ),
  ]

test "parseKeepingRepeats prefixes its errors with the line too" = expectEach [
  (
    "a bad line",
    expectEqual
      (Err "line 3: expected '=' in: bad")
      (parseKeepingRepeats "a = 1\n\nbad"),
  ),
  (
    "a repeat is not an error",
    expectEqual
      (Ok (Toml [("a", TInt 1), ("a", TInt 2)]))
      (parseKeepingRepeats "a = 1\na = 2"),
  ),
]

test "a repeat is reported at its second definition and names the first" = expectEach
  [
    (
      "a key",
      expectEqual
        (Err
          "line 7: key 'port' is defined twice (first on line 3); a TOML document defines a key once")
        (parse """
# c

port = 80
host = "h"

# d
port = 8080
"""),
    ),
    (
      "a key in a table",
      expectEqual
        (Err
          "line 4: key 'package.name' is defined twice (first on line 2); a TOML document defines a key once")
        (parse "[package]\nname = \"a\"\n\nname = \"b\""),
    ),
    (
      "a table",
      expectEqual
        (Err
          "line 9: table 'task.build' is opened twice (first on line 2) (`[task.build]`); a TOML document opens a table once, and an array of tables is written `[[task.build]]`")
        (parse
          "# t\n[task.build]\na = 1\n\n[other]\nb = 2\n\n# again\n[task.build]\nc = 3"),
    ),
    (
      "a table opened twice in one element of an array of tables",
      expectEqual
        (Err
          "line 4: table 'gate.0.env' is opened twice in one element of `[[gate]]` (first on line 2); an element opens each of its tables once")
        (parse "[[gate]]\n[gate.env]\nk = 1\n[gate.env]\nk = 2"),
    ),
    (
      "a table, then an array of tables",
      expectEqual
        (Err
          "line 4: 'a' is opened both as a table (`[a]`) and as an array of tables (`[[a]]`) (first on line 2); a TOML document uses one form for a name")
        (parse "# t\n[a]\nk = 1\n[[a]]\nk = 2"),
    ),
    (
      "an array of tables, then a table",
      expectEqual
        (Err
          "line 6: 'a' is opened both as a table (`[a]`) and as an array of tables (`[[a]]`) (first on line 1); a TOML document uses one form for a name")
        (parse "[[a]]\nk = 1\n[[a]]\nk = 2\n\n[a]\nj = 2"),
    ),
    (
      "an array of tables opened a third time keeps its first line",
      expectEqual
        (Err
          "line 7: 'a' is opened both as a table (`[a]`) and as an array of tables (`[[a]]`) (first on line 1); a TOML document uses one form for a name")
        (parse "[[a]]\n[[a]]\n[[a]]\n[[b]]\n\n\n[a]"),
    ),
  ]

test "the same key in two elements of an array of tables is not a repeat" =
  expectEqual
    (Ok (Toml [("t.0.k", TInt 1), ("t.1.k", TInt 1)]))
    (parse "[[t]]\nk = 1\n\n[[t]]\nk = 1")

-- `n` good lines, then one bad line: the error is about line `n + 1`.
goodLines : Int -> String
goodLines n =
  stringConcat (map (i => "k\{intToString i} = \{intToString i}\n") [0..n])

prop "a bad line after n good lines is reported as line n + 1" (n : Int) =
  let k = floorMod n 60
  parse (goodLines k ++ "bad line")
    == Err "line \{k + 1}: expected '=' in: bad line"

-- ── Inline tables ────────────────────────────────────────────────────────────

closedMsg : String -> String
closedMsg name =
  "inline table '\{name}' is not closed: it ends with '}' on the line it starts (TOML 1.0 allows no newline inside the braces)"

oneMeaning : String -> String -> String
oneMeaning key table =
  "'\{key}' is written as a key on line 1 and as the table `\{table}` on line 2; a TOML document gives a name one meaning"

caseStr : Int -> String -> Toml -> Option String
caseStr i key doc = flatMap (getString key) (tableEntry "case" i doc)

test "an inline table under a section qualifies its members under the key" =
  expectEqual
    (Ok
      (Toml [
        ("package.env.LANG", TString "C"),
        ("package.env.n", TInt 1),
        ("package.env.ok", TBool True),
        ("package.env.ps", TArray ["p", "q"]),
        ("package.name", TString "x"),
      ]))
    (parse
      "[package]\nenv = { LANG = \"C\", n = 1, ok = true, ps = [\"p\", \"q\"] }\nname = \"x\"")

test "an inline table at the top level has no section prefix" =
  expectEqual
    (Ok (Toml [("env.LANG", TString "C")]))
    (parse "env = { LANG = \"C\" }")

test "an inline table under the i-th array-of-tables entry" =
  let src =
    "[[case]]\nname = \"a\"\nenv = { LANG = \"C\" }\n[[case]]\nname = \"b\"\nenv = { LANG = \"D\", X = \"1\" }"
  expectEqual
    (Ok
      (Toml [
        ("case.0.name", TString "a"),
        ("case.0.env.LANG", TString "C"),
        ("case.1.name", TString "b"),
        ("case.1.env.LANG", TString "D"),
        ("case.1.env.X", TString "1"),
      ]))
    (parse src)

test "tableEntry sees an inline table's members under the entry" =
  let src = "[[case]]\nenv = { LANG = \"C\" }\n[[case]]\nenv = { X = \"1\" }"
  expectOkThen
    (doc =>
      expectEqual
        [Some "C", None, None, Some "1"]
        [
          caseStr 0 "env.LANG" doc,
          caseStr 0 "env.X" doc,
          caseStr 1 "env.LANG" doc,
          caseStr 1 "env.X" doc,
        ])
    (parse src)

test "inline tables nest" = expectEach [
  (
    "two deep",
    expectEqual (Ok (Toml [("a.b.c", TInt 1)])) (parse "a = { b = { c = 1 } }"),
  ),
  (
    "beside a sibling and under a section",
    expectEqual
      (Ok (Toml [("s.a.b.c", TBool False), ("s.a.d", TString "e")]))
      (parse "[s]\na = { b = { c = false }, d = \"e\" }"),
  ),
  (
    "an empty table inside a table",
    expectEqual (Ok (Toml [("a.n", TInt 2)])) (parse "a = { e = {}, n = 2 }"),
  ),
]

test "the spaces around an inline table's parts are free" = expectEach [
  (
    "none at all",
    expectEqual (Ok (Toml [("a.b", TInt 1)])) (parse "a={b=1}"),
  ),
  (
    "many, and tabs",
    expectEqual
      (Ok (Toml [("a.b", TInt 1), ("a.c", TInt 2)]))
      (parse "a =  {\tb  =  1 ,c=2\t}  "),
  ),
]

test "a string in an inline table may hold a comma, a brace and a hash" =
  expectEqual
    (Ok (Toml [("a.b", TString "x, y} # z"), ("a.c", TInt 1)]))
    (parse "a = { b = \"x, y} # z\", c = 1 } # a comment")

test "an array in an inline table may hold commas and closing brackets" =
  expectEqual
    (Ok (Toml [("a.b", TArray ["x,", "]", "}"]), ("a.c", TInt 1)]))
    (parse "a = { b = [\"x,\", \"]\", \"}\"], c = 1 }")

test "an inline table's keys are bare, basic-quoted or literal-quoted" = expectEach
  [
    (
      "a quoted member holding a dot is quoted in the name",
      expectEqual
        (Ok
          (Toml [
            ("s.env.\"a.b\"", TInt 1),
            ("s.env.\"c.d\"", TInt 2),
            ("s.env.ef", TInt 3),
          ]))
        (parse "[s]\nenv = { \"a.b\" = 1, 'c.d' = 2, \"e\\u0066\" = 3 }"),
    ),
    (
      "a quoted key holding a dot names the table",
      expectEqual
        (Ok (Toml [("s.\"x.y\".a", TInt 1)]))
        (parse "[s]\n\"x.y\" = { a = 1 }"),
    ),
    (
      "a nested quoted key",
      expectEqual
        (Ok (Toml [("a.\"b.c\".d", TInt 1)]))
        (parse "a = { \"b.c\" = { d = 1 } }"),
    ),
  ]

test "an empty inline table defines its key's table and adds no values" = expectEach
  [
    ("alone", expectEqual (Ok (Toml [])) (parse "env = {}")),
    ("with a space", expectEqual (Ok (Toml [])) (parse "env = { }")),
    (
      "beside the keys around it",
      expectEqual
        (Ok (Toml [("s.a", TInt 1), ("s.b", TInt 2)]))
        (parse "[s]\na = 1\nenv = {}\nb = 2"),
    ),
    (
      "no lookup finds it",
      expectEqual (Ok None) (map (getString "s.env") (parse "[s]\nenv = {}")),
    ),
  ]

test "an inline table is closed: a header or another definition of its name is refused" = expectEach
  [
    (
      "a header after it",
      expectEqual
        (Err "line 2: \{oneMeaning "env" "env"}")
        (parse "env = { LANG = \"C\" }\n[env]\nX = \"1\""),
    ),
    (
      "a header after an empty one",
      expectEqual
        (Err "line 2: \{oneMeaning "env" "env"}")
        (parse "env = {}\n[env]"),
    ),
    (
      "a sub-table header after it",
      expectEqual
        (Err
          "line 3: 's.env' is written as a key on line 2 and as the table `s.env.sub` on line 3; a TOML document gives a name one meaning")
        (parse "[s]\nenv = { a = 1 }\n[s.env.sub]"),
    ),
    (
      "a nested table is closed too",
      expectEqual
        (Err "line 2: \{oneMeaning "a" "a.b"}")
        (parse "a = { b = { c = 1 } }\n[a.b]"),
    ),
    (
      "an array-of-tables header after it",
      expectEqual
        (Err "line 2: \{oneMeaning "env" "env"}")
        (parse "env = {}\n[[env]]"),
    ),
    (
      "the same key as an inline table twice",
      expectEqual
        (Err
          "line 2: key 'env' is defined twice (first on line 1); a TOML document defines a key once")
        (parse "env = { a = 1 }\nenv = { b = 2 }"),
    ),
    (
      "an inline table after a plain key",
      expectEqual
        (Err
          "line 2: key 'env' is defined twice (first on line 1); a TOML document defines a key once")
        (parse "env = 1\nenv = {}"),
    ),
    (
      "a plain key after an inline table",
      expectEqual
        (Err
          "line 2: key 'env' is defined twice (first on line 1); a TOML document defines a key once")
        (parse "env = {}\nenv = 1"),
    ),
    (
      "a table of the same name under another section is another name",
      expectEqual
        (Ok (Toml [("a.env.x", TInt 1), ("b.env.x", TInt 1)]))
        (parse "[a]\nenv = { x = 1 }\n[b]\nenv = { x = 1 }"),
    ),
  ]

test "a member defined twice in one inline table is refused" = expectEach [
  (
    "a repeated key",
    expectEqual
      (Err
        "line 2: key 's.env.a' is defined twice on this line; an inline table defines each member once")
      (parse "[s]\nenv = { a = 1, a = 2 }"),
  ),
  (
    "a table and a value of one name",
    expectEqual
      (Err
        "line 1: key 'env.a' is defined twice on this line; an inline table defines each member once")
      (parse "env = { a = { x = 1 }, a = 2 }"),
  ),
  (
    "under two spellings",
    expectEqual
      (Err
        "line 1: key 'env.a' is defined twice on this line; an inline table defines each member once")
      (parse "env = { a = 1, \"a\" = 2 }"),
  ),
  (
    "parseKeepingRepeats keeps both",
    expectEqual
      (Ok (Toml [("env.a", TInt 1), ("env.a", TInt 2)]))
      (parseKeepingRepeats "env = { a = 1, a = 2 }"),
  ),
]

test "an inline table's malformed forms are refused with their line" = expectEach
  [
    (
      "a trailing comma",
      expectEqual
        (Err
          "line 2: inline table 'env' ends with a comma: TOML 1.0 allows no ',' before '}'")
        (parse "[s]\nenv = { a = 1, }"),
    ),
    (
      "a trailing comma after a space",
      expectEqual
        (Err
          "line 1: inline table 'env' ends with a comma: TOML 1.0 allows no ',' before '}'")
        (parse "env = { a = 1 , }"),
    ),
    (
      "a lone comma",
      expectEqual
        (Err "line 1: expected a key in the inline table 'env', found: ','")
        (parse "env = { , }"),
    ),
    (
      "a newline after the brace",
      expectEqual
        (Err "line 1: \{closedMsg "env"}")
        (parse "env = {\n  a = 1\n}"),
    ),
    (
      "a newline after a comma",
      expectEqual
        (Err "line 1: \{closedMsg "env"}")
        (parse "env = { a = 1,\n  b = 2 }"),
    ),
    (
      "an unterminated brace",
      expectEqual (Err "line 2: \{closedMsg "env"}") (parse "\nenv = { a = 1"),
    ),
    (
      "a lone brace",
      expectEqual (Err "line 1: \{closedMsg "env"}") (parse "env = {"),
    ),
    (
      "an unterminated nested brace",
      expectEqual
        (Err "line 1: \{closedMsg "env.b"}")
        (parse "env = { b = { c = 1"),
    ),
    (
      "an unterminated outer brace after a nested one",
      expectEqual
        (Err "line 1: \{closedMsg "env"}")
        (parse "env = { b = { c = 1 }"),
    ),
    (
      "a missing comma",
      expectEqual
        (Err
          "line 1: expected ',' or '}' in the inline table 'env', found: 'b'")
        (parse "env = { a = 1 b = 2 }"),
    ),
    (
      "a missing equals sign",
      expectEqual
        (Err "line 1: expected '=' after key 'a' in the inline table 'env'")
        (parse "env = { a }"),
    ),
    (
      "a missing value",
      expectEqual
        (Err "line 1: missing value for key: env.a")
        (parse "env = { a = }"),
    ),
    (
      "an empty key",
      expectEqual
        (Err "line 1: empty key: write a key before '='")
        (parse "env = { = 1 }"),
    ),
    (
      "a dotted key",
      expectEqual
        (Err
          "line 1: key 'a' in the inline table 'env' is followed by '.': a dotted key is not supported, nest a table instead")
        (parse "env = { a.b = 1 }"),
    ),
    (
      "text after the closing brace",
      expectEqual
        (Err "line 1: trailing content after value for key 'env': junk")
        (parse "env = { a = 1 } junk"),
    ),
    (
      "a float member",
      expectEqual
        (Err
          "line 1: unsupported value for key 'env.a': 1.5 (a float is not read; quote it to carry its text)")
        (parse "env = { a = 1.5 }"),
    ),
    (
      "a bad member string names the member",
      expectErrContains
        "invalid string for key 'env.a': unknown escape '\\q'"
        (parse "env = { a = \"\\q\" }"),
    ),
    (
      "an array of integers as a member",
      expectErrContains
        "array for key 'env.a' holds an item that is not a quoted string"
        (parse "env = { a = [1] }"),
    ),
    (
      "an inline table after a string in an array",
      expectErrContains
        "array for key 'env.a' holds an item that is not a quoted string (it starts with '{')"
        (parse "env = { a = [\"c\", { b = 1 }] }"),
    ),
  ]

prop "an inline table reads as the same members under a table header" (n : Int) (b : Bool) =
  let v = intToString n
  let flag = if b then "true" else "false"
  parse "[s]\nk = { a = \"\{v}\", b = \{v}, c = \{flag}, d = [\"\{v}\"] }"
    == parse "[s.k]\na = \"\{v}\"\nb = \{v}\nc = \{flag}\nd = [\"\{v}\"]"

test "tableNames lists every table a document opens, an empty one included" = expectAll
  [
    expectEqual (Ok ["a", "b"]) (tableNames """
[a]
[b]
run = ["x"]
"""),
    expectEqual (Ok ["a"]) (tableNames "[a]\n"),
    expectEqual (Ok []) (tableNames "top = 1\n"),
    expectEqual
      (Ok ["package", "gate.0", "other.0", "gate.1", "other.1", "gate.2"])
      (tableNames multi),
    expectEqual (Ok ["c.d", "\"x.y\""]) (tableNames """
[c.d]
["x.y"]
"""),
    expectEqual (Ok ["step.0", "step.1"]) (tableNames """
[[step]]
[[step]]
"""),
  ]

test "tableNames refuses what parse refuses" = expectAll [
  expectErrContains "opened twice" (tableNames """
[a]
[a]
"""),
  expectErrContains "line 2" (tableNames "[a]\nbad line\n"),
]

test "a leading byte order mark is refused by name" = expectAll [
  expectErrContains
    "line 1: the document starts with a byte order mark"
    (parse "\u{feff}[a]\nk = 1\n"),
  expectErrContains "byte order mark" (parseKeepingRepeats "\u{feff}k = 1\n"),
  expectErrContains "byte order mark" (tableNames "\u{feff}[a]\n"),
  expectEqual
    (Ok (Toml [("k", TString "\u{feff}")]))
    (parse "k = \"\u{feff}\"\n"),
]

test "an array of inline tables reads as an array of tables does" = expectEach [
  (
    "two tables",
    expectEqual
      (parse "[s]\n[[s.a]]\nb = 1\n[[s.a]]\nc = [\"d\"]")
      (parse "[s]\na = [{ b = 1 }, { c = [\"d\"] }]"),
  ),
  (
    "a comma may end it",
    expectEqual (Ok (Toml [("a.0.b", TInt 1)])) (parse "a = [ {b = 1} , ] # c"),
  ),
  (
    "in an inline table",
    expectEqual
      (Ok (Toml [("a.b.0.c", TInt 1), ("a.d", TInt 2)]))
      (parse "a = { b = [{ c = 1 }], d = 2 }"),
  ),
  (
    "an empty table takes its number",
    expectEqual (Ok (Toml [("a.1.b", TInt 1)])) (parse "a = [{}, { b = 1 }]"),
  ),
]

test "a malformed array of inline tables is refused" = expectEach [
  (
    "a table and a string",
    expectEqual
      (Err
        "line 1: array for key 'a' holds inline tables and an item that is none (it starts with '\"')")
      (parse "a = [{ b = 1 }, \"c\"]"),
  ),
  (
    "no comma",
    expectEqual
      (Err "line 1: expected ',' or ']' in array, found: '{'")
      (parse "a = [{ b = 1 } { b = 2 }]"),
  ),
  (
    "not closed",
    expectErrContains
      "line 1: array for key 'a' is not closed on its line"
      (parse "a = [{ b = 1 },"),
  ),
  (
    "a later element",
    expectErrContains
      "'a' is written as a key on line 1 and as the table `a` on line 2"
      (parse "a = [{ b = 1 }]\n[[a]]\nc = 2"),
  ),
  (
    "text after it",
    expectErrContains
      "trailing content after value for key 'a': x"
      (parse "a = [{ b = 1 }] x"),
  ),
]

test "an integer has no leading zeros" = expectEach [
  (
    "zeros before it",
    expectErrContains
      "an integer has no leading zeros in TOML"
      (parse "a = 007"),
  ),
  (
    "after a sign",
    expectErrContains
      "an integer has no leading zeros in TOML"
      (parse "a = -01"),
  ),
  (
    "zero itself",
    expectEqual
      (Ok (Toml [("a", TInt 0), ("b", TInt 0), ("c", TInt 10)]))
      (parse "a = 0\nb = -0\nc = +10"),
  ),
]

test "a control character in a comment is refused" = expectEach [
  (
    "after a value",
    expectEqual
      (Err
        "line 2: raw control character U+0001 in a comment is not allowed in TOML")
      (parse "a = 1\nb = 2 # x\u{1}"),
  ),
  (
    "on a line of its own",
    expectErrContains "raw control character U+007f" (parse "#\u{7f}"),
  ),
  ("a tab is allowed", expectEqual (Ok (Toml [])) (parse "#\ta")),
]

test "a table that a longer header made is no array of tables" = expectEach [
  (
    "its parent",
    expectEqual
      (Err
        "line 3: 'a' is opened as an array of tables (`[[a]]`), but the header on line 1 makes it a table; a TOML document uses one form for a name")
      (parse "[a.b]\nx = 1\n[[a]]\ny = 2"),
  ),
  (
    "the holder of an array of tables",
    expectErrContains
      "the header on line 1 makes it a table"
      (parse "[[a.b]]\n[[a]]"),
  ),
  (
    "the array first",
    expectEqual
      (Ok (Toml [("a.0.y", TInt 2), ("a.0.b.x", TInt 1)]))
      (parse "[[a]]\ny = 2\n[a.b]\nx = 1"),
  ),
  (
    "a table after it",
    expectEqual
      (Ok (Toml [("a.b.x", TInt 1), ("a.y", TInt 2)]))
      (parse "[a.b]\nx = 1\n[a]\ny = 2"),
  ),
]

-- # White space

test "a tab and a space are the white space around a key, a header and a value" =
  expectEqual
    (Ok (Toml [("t.a.b", TInt 1)]))
    (parse "\t[ t\t.\ta ] \n \t\n b\t= \t1 \t")

test "a form feed, a vertical tab and a stray carriage return are not white space" =
  expectEqual
    []
    (filter
      (text => isOk (parse text))
      [
        "\u{0C}a = 1",
        "a\u{0B}= 1",
        "a = \u{0C}1",
        "a = 1\u{0B}",
        "a = true\r ",
        "a = 1\n\u{0C}\nb = 2",
        "\u{0B}[t]\na = 1",
        "[t]\r \na = 1",
        "[t\u{0C}]\na = 1",
        "a \r. b = 1",
      ])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("toml") ((mem "Toml" true) (mem "TomlValue" true) (mem "parse" false) (mem "parseKeepingRepeats" false) (mem "tableCount" false) (mem "tableEntry" false) (mem "tableEntries" false) (mem "getString" false) (mem "tableNames" false))))
(DUse false (UseGroup ("int") ((mem "floorMod" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectErrContains" false) (mem "expectOkThen" false))))
(DTypeSig false "multi" (TyCon "String"))
(DFunDef false "multi" () (ELit (LString "[package]\nname = \"p\"\n[[gate]]\nname = \"a\"\nshard = 1\n[[other]]\nname = \"x\"\n[[gate]]\nname = \"b\"\n[[other]]\nname = \"y\"\n[[gate]]\nname = \"c\"\nshard = 3\n")))
(DTypeSig false "load" (TyFun (TyCon "String") (TyCon "Toml")))
(DFunDef false "load" ((PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Ok" (PVar "doc")) () (EVar "doc")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "panic") (EVar "e")))))
(DTypeSig false "entriesByIndex" (TyFun (TyCon "String") (TyFun (TyCon "Toml") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Toml"))))))
(DFunDef false "entriesByIndex" ((PVar "name") (PVar "doc")) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "tableEntry") (EVar "name")) (EVar "i")) (EVar "doc")))) (ERangeList (ELit (LInt 0)) (EApp (EApp (EVar "tableCount") (EVar "name")) (EVar "doc")) false)))
(DTest false "tableEntries equals tableEntry at every index, on a multi-table document" (EBlock (DoLet false false (PVar "doc") (EApp (EVar "load") (EVar "multi"))) (DoExpr (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "es")) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (EVar "Some")) (EVar "es"))) (EApp (EApp (EVar "entriesByIndex") (ELit (LString "gate"))) (EVar "doc"))))) (EApp (EApp (EVar "tableEntries") (ELit (LString "gate"))) (EVar "doc"))))))
(DTest false "tableEntries agrees with tableEntry for a second table in the same document" (EBlock (DoLet false false (PVar "doc") (EApp (EVar "load") (EVar "multi"))) (DoExpr (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "es")) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (EVar "Some")) (EVar "es"))) (EApp (EApp (EVar "entriesByIndex") (ELit (LString "other"))) (EVar "doc"))))) (EApp (EApp (EVar "tableEntries") (ELit (LString "other"))) (EVar "doc"))))))
(DTest false "tableEntries keeps document order" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "es")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString "a"))) (EApp (EVar "Some") (ELit (LString "b"))) (EApp (EVar "Some") (ELit (LString "c"))))) (EApp (EApp (EVar "map") (EApp (EVar "getString") (ELit (LString "name")))) (EVar "es"))))) (EApp (EApp (EVar "tableEntries") (ELit (LString "gate"))) (EApp (EVar "load") (EVar "multi")))))
(DTest false "tableEntries entries carry unqualified keys" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "es")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString "1"))))) (EApp (EApp (EVar "map") (EApp (EVar "getString") (ELit (LString "name")))) (EVar "es"))))) (EApp (EApp (EVar "tableEntries") (ELit (LString "gate"))) (EApp (EVar "load") (ELit (LString "[[gate]]\nname = \"1\""))))))
(DTest false "tableEntries is empty when there are no entries" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "es")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "length") (EVar "es"))))) (EApp (EApp (EVar "tableEntries") (ELit (LString "gate"))) (EApp (EVar "load") (ELit (LString "[package]\nname = \"p\""))))))
(DTest false "tableEntries does not take a longer table name for a prefix" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "es")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "length") (EVar "es"))))) (EApp (EApp (EVar "tableEntries") (ELit (LString "gate"))) (EApp (EVar "load") (ELit (LString "[[gate]]\nname = \"a\"\n[[gates]]\nname = \"b\""))))))
(DTest false "tableEntries refuses an index past the limit, naming the table and the index" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "too many [[gate]] entries: index 5000000 is past the limit of 100000")))) (EApp (EApp (EVar "tableEntries") (ELit (LString "gate"))) (EApp (EVar "load") (ELit (LString "[gate.5000000]\nname = \"x\""))))))
(DTest false "tableEntries refuses the first index past the limit" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "too many [[gate]] entries: index 100000 is past the limit of 100000")))) (EApp (EApp (EVar "tableEntries") (ELit (LString "gate"))) (EApp (EVar "load") (ELit (LString "[gate.100000]\nname = \"x\""))))))
(DTest false "tableEntries refuses the largest index an Int holds" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "too many [[gate]] entries: index 4611686018427387903 is past the limit of 100000")))) (EApp (EApp (EVar "tableEntries") (ELit (LString "gate"))) (EApp (EVar "load") (ELit (LString "[gate.4611686018427387903]\nname = \"x\""))))))
(DTest false "tableCount of the largest index an Int holds does not overflow" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4611686018427387903))) (EApp (EApp (EVar "tableCount") (ELit (LString "gate"))) (EApp (EVar "load") (ELit (LString "[gate.4611686018427387903]\nname = \"x\""))))))
(DTest false "tableEntry of the largest index an Int holds is present" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "TString") (ELit (LString "x")))))))) (EApp (EApp (EApp (EVar "tableEntry") (ELit (LString "gate"))) (ELit (LInt 4611686018427387903))) (EApp (EVar "load") (ELit (LString "[gate.4611686018427387903]\nname = \"x\""))))))
(DTest false "tableEntry of a negative index is None" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "tableEntry") (ELit (LString "gate"))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EVar "load") (EVar "multi")))))
(DTest false "tableEntry one past the last entry is None" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "tableEntry") (ELit (LString "gate"))) (ELit (LInt 3))) (EApp (EVar "load") (EVar "multi")))))
(DTest false "tableEntry of the last entry is present" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "c")))) (EBinOp "|>" (EApp (EApp (EApp (EVar "tableEntry") (ELit (LString "gate"))) (ELit (LInt 2))) (EApp (EVar "load") (EVar "multi"))) (EApp (EVar "flatMap") (EApp (EVar "getString") (ELit (LString "name")))))))
(DTest false "a key holding a no-break space is no bare key" (EApp (EApp (EVar "expectErrContains") (ELit (LString "is not a bare key"))) (EApp (EVar "parse") (ELit (LString "key  = 1\n")))))
(DTest false "a table header with a no-break space inside the brackets is refused" (EApp (EApp (EVar "expectErrContains") (ELit (LString "is not a TOML table name"))) (EApp (EVar "parse") (ELit (LString "[a ]\nk = \"v\"\n")))))
(DTest false "the one header matcher reads every spelling" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "[a]")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[a]\nk = 1"))))) (ETuple (ELit (LString "[ a ]")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[ a ]\nk = 1"))))) (ETuple (ELit (LString "[a] # c")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[a] # c\nk = 1"))))) (ETuple (ELit (LString "[[a]]")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.0.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[[a]]\nk = 1"))))) (ETuple (ELit (LString "[[ a ]]")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.0.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[[ a ]]\nk = 1"))))) (ETuple (ELit (LString "[]")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: expected '=' in: []")))) (EApp (EVar "parse") (ELit (LString "[]\nk = 1"))))) (ETuple (ELit (LString "[[]]")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "is not a TOML table name"))) (EApp (EVar "parse") (ELit (LString "[[]]\nk = 1"))))) (ETuple (ELit (LString "[[]]]")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "is not a TOML table name"))) (EApp (EVar "parse") (ELit (LString "[[]]]\nk = 1"))))) (ETuple (ELit (LString "[a]]")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "is not a TOML table name"))) (EApp (EVar "parse") (ELit (LString "[a]]\nk = 1"))))) (ETuple (ELit (LString "[[a]")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "is not a TOML table name"))) (EApp (EVar "parse") (ELit (LString "[[a]\nk = 1"))))) (ETuple (ELit (LString "[a] b")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: expected '=' in: [a] b")))) (EApp (EVar "parse") (ELit (LString "[a] b\nk = 1"))))) (ETuple (ELit (LString "[\"a\"]")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[\"a\"]\nk = 1"))))) (ETuple (ELit (LString "[a.b]")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[a.b]\nk = 1"))))) (ETuple (ELit (LString "[[a]] # c")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.0.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[[a]] # c\nk = 1"))))) (ETuple (ELit (LString " [a] ")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString " [a] \nk = 1"))))) (ETuple (ELit (LString "[ ]")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[ ]\nk = 1"))))))))
(DTest false "a key is a bare, a basic-quoted or a literal-quoted key" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "bare")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a-B_1")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "a-B_1 = 1"))))) (ETuple (ELit (LString "basic-quoted")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "stdc++")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "\"stdc++\" = 1"))))) (ETuple (ELit (LString "literal-quoted")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "m")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "'m' = 1"))))) (ETuple (ELit (LString "a quoted bare key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "m")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "\"m\" = 1"))))) (ETuple (ELit (LString "an escape decodes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a\"b\n")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "\"a\\\"b\\n\" = 1"))))) (ETuple (ELit (LString "a literal key has no escapes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a\\n")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "'a\\n' = 1"))))) (ETuple (ELit (LString "an `=` inside quotes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a=b")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "\"a=b\" = 1"))))) (ETuple (ELit (LString "a `#` inside quotes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a#b")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "\"a#b\" = 1 # c"))))) (ETuple (ELit (LString "a `#` inside a literal key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a#b")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "'a#b' = 1 # c"))))) (ETuple (ELit (LString "a quote of the other kind inside")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a'b")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "\"a'b\" = 1"))))) (ETuple (ELit (LString "spaces around the key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "m")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "  \"m\"  =  1"))))) (ETuple (ELit (LString "under a header")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "foreign-libraries.stdc++")) (EApp (EVar "TString") (ELit (LString "")))))))) (EApp (EVar "parse") (ELit (LString "[foreign-libraries]\n\"stdc++\" = \"\""))))))))
(DTest false "a key that is no TOML key is refused and says to quote it" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a plus sign")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'stdc++' is not a bare key"))) (EApp (EVar "parse") (ELit (LString "stdc++ = \"\""))))) (ETuple (ELit (LString "a space")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'a b' is not a bare key"))) (EApp (EVar "parse") (ELit (LString "a b = 1"))))) (ETuple (ELit (LString "a no-break space")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "write it in quotes"))) (EApp (EVar "parse") (ELit (LString "a b = 1"))))) (ETuple (ELit (LString "a quote in a bare key")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'json5'' is not a bare key"))) (EApp (EVar "parse") (ELit (LString "json5' = 1"))))) (ETuple (ELit (LString "text after a quoted key")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "is not a bare key"))) (EApp (EVar "parse") (ELit (LString "\"a\" b = 1"))))) (ETuple (ELit (LString "no key")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "empty key"))) (EApp (EVar "parse") (ELit (LString "= 1"))))) (ETuple (ELit (LString "no `=` at all")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "expected '=' in: a b"))) (EApp (EVar "parse") (ELit (LString "a b"))))) (ETuple (ELit (LString "no `=` after a quoted key")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "expected '=' in: \"a\""))) (EApp (EVar "parse") (ELit (LString "\"a\""))))))))
(DTest false "a quoted key may hold a dot, and its name keeps the quotes" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a basic-quoted key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "deps.\"lodash.merge\"")) (EApp (EVar "TString") (ELit (LString "^1")))))))) (EApp (EVar "parse") (ELit (LString "[deps]\n\"lodash.merge\" = \"^1\""))))) (ETuple (ELit (LString "a literal-quoted key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "\"a.b\"")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "'a.b' = 1"))))) (ETuple (ELit (LString "an escaped dot")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "\"a.b\"")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "\"a\\u002eb\" = 1"))))) (ETuple (ELit (LString "a header segment")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "deps.\"lodash.merge\".version")) (EApp (EVar "TString") (ELit (LString "^1")))))))) (EApp (EVar "parse") (ELit (LString "[deps.\"lodash.merge\"]\nversion = \"^1\""))))) (ETuple (ELit (LString "an array-of-tables segment")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "deps.\"a.b\".0.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[[deps.'a.b']]\nk = 1"))))) (ETuple (ELit (LString "a key holding a quote and a backslash")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "\"a\\\"\\\\.b\"")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "'a\"\\.b' = 1"))))) (ETuple (ELit (LString "a key that starts with a quote is quoted, so no segment is mistaken for one")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "\"\\\"x\"")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "'\"x' = 1"))))) (ETuple (ELit (LString "a key with a quote inside and no dot is as it was")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a\"b")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "'a\"b' = 1"))))) (ETuple (ELit (LString "two segments are not one quoted segment")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "\"\\\"x\".y\"")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "['\"x']\n'y\"' = 1"))))) (ETuple (ELit (LString "and one quoted segment is not two")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "\"x.y\"")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "'x.y' = 1"))))) (ETuple (ELit (LString "a lookup by the quoted name")) (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "doc")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString "^1"))) (EVar "None"))) (EListLit (EApp (EApp (EVar "getString") (ELit (LString "deps.\"lodash.merge\""))) (EVar "doc")) (EApp (EApp (EVar "getString") (ELit (LString "deps.lodash.merge"))) (EVar "doc")))))) (EApp (EVar "parse") (ELit (LString "[deps]\n\"lodash.merge\" = \"^1\""))))))))
(DTest false "a quoted key holding a dot is not a dotted table path" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "key beside a table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "deps.\"lodash.merge\"")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "deps.lodash.merge")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "[deps]\n\"lodash.merge\" = 1\n[deps.lodash]\nmerge = 2"))))) (ETuple (ELit (LString "key and table of the same text")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "\"a.b\"")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a.b.k")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "\"a.b\" = 1\n[a.b]\nk = 2"))))) (ETuple (ELit (LString "a key that would be an array entry's field")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "\"gate.0.name\"")) (EApp (EVar "TString") (ELit (LString "x")))))))) (EApp (EVar "parse") (ELit (LString "\"gate.0.name\" = \"x\""))))) (ETuple (ELit (LString "so it is no array-of-tables entry")) (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "doc")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EApp (EVar "tableCount") (ELit (LString "gate"))) (EVar "doc"))))) (EApp (EVar "parse") (ELit (LString "\"gate.0.name\" = \"x\""))))) (ETuple (ELit (LString "a segment of a table inside an array of tables is still found")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table 'a.\"b.c\"' is opened twice"))) (EApp (EVar "parse") (ELit (LString "[a.\"b.c\"]\n[a.\"b.c\"]"))))) (ETuple (ELit (LString "a table written twice under a dotted segment")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "in one element of `[[a]]`"))) (EApp (EVar "parse") (ELit (LString "[[a]]\n[a.\"b.c\"]\n[a.\"b.c\"]"))))) (ETuple (ELit (LString "a key and a table of the same quoted name")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "'\"a.b\"' is written as a key"))) (EApp (EVar "parse") (ELit (LString "\"a.b\" = 1\n[\"a.b\"]"))))) (ETuple (ELit (LString "a key and a table below it")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "is written as a key"))) (EApp (EVar "parse") (ELit (LString "\"a.b\" = 1\n[\"a.b\".c]"))))))))
(DTest false "a key that is empty or dotted is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "empty")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "empty key"))) (EApp (EVar "parse") (ELit (LString "\"\" = 1"))))) (ETuple (ELit (LString "a dotted bare key")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "dotted key 'a.b'"))) (EApp (EVar "parse") (ELit (LString "a.b = 1"))))) (ETuple (ELit (LString "a quoted segment, dotted")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "dotted key '\"a\".b'"))) (EApp (EVar "parse") (ELit (LString "\"a\".b = 1"))))) (ETuple (ELit (LString "a spaced dotted key")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "dotted key 'a . b'"))) (EApp (EVar "parse") (ELit (LString "a . b = 1"))))))))
(DTest false "a quoted key that does not decode is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "unknown escape")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "unknown escape '\\q'"))) (EApp (EVar "parse") (ELit (LString "\"a\\qb\" = 1"))))) (ETuple (ELit (LString "unterminated")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "unterminated string"))) (EApp (EVar "parse") (ELit (LString "\"a = 1"))))) (ETuple (ELit (LString "unterminated literal")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "unterminated string"))) (EApp (EVar "parse") (ELit (LString "'a = 1"))))) (ETuple (ELit (LString "raw control")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "raw control character U+0001"))) (EApp (EVar "parse") (EBinOp "++" (EBinOp "++" (ELit (LString "\"a")) (EApp (EVar "codeStr") (ELit (LInt 1)))) (ELit (LString "\" = 1")))))))))
(DTest false "a table name is bare or quoted segments joined by a dot" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "quoted")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "target.profile")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[\"target\"]\nprofile = 1"))))) (ETuple (ELit (LString "literal")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "target.profile")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "['target']\nprofile = 1"))))) (ETuple (ELit (LString "dotted")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[a.b]\nk = 1"))))) (ETuple (ELit (LString "quoted and bare")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[ \"a\" . b ]\nk = 1"))))) (ETuple (ELit (LString "escape")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a b.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[\"a\\u0020b\"]\nk = 1"))))) (ETuple (ELit (LString "an array of tables")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b.0.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[[\"a\".b]]\nk = 1"))))) (ETuple (ELit (LString "a `#` inside quotes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a#b.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[\"a#b\"] # c\nk = 1"))))) (ETuple (ELit (LString "a `]` inside quotes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a]b.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[\"a]b\"]\nk = 1"))))))))
(DTest false "a table name that is no TOML name is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a space in a bare segment")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table name 'a b'"))) (EApp (EVar "parse") (ELit (LString "[a b]"))))) (ETuple (ELit (LString "an empty segment")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table name 'a..b'"))) (EApp (EVar "parse") (ELit (LString "[a..b]"))))) (ETuple (ELit (LString "a leading dot")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table name '.a'"))) (EApp (EVar "parse") (ELit (LString "[.a]"))))) (ETuple (ELit (LString "a trailing dot")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table name 'a.'"))) (EApp (EVar "parse") (ELit (LString "[a.]"))))) (ETuple (ELit (LString "an empty quoted segment")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table name '\"\"'"))) (EApp (EVar "parse") (ELit (LString "[\"\"]"))))) (ETuple (ELit (LString "a plus sign")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "is not a TOML table name"))) (EApp (EVar "parse") (ELit (LString "[a+b]"))))) (ETuple (ELit (LString "an unterminated quote")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "unterminated string"))) (EApp (EVar "parse") (ELit (LString "[\"a]"))))))))
(DTest false "a table name that ends in a dot is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "[a.]")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table name 'a.'"))) (EApp (EVar "parse") (ELit (LString "[a.]\nk = 1"))))) (ETuple (ELit (LString "[[a.]]")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table name 'a.'"))) (EApp (EVar "parse") (ELit (LString "[[a.]]\nk = 1"))))) (ETuple (ELit (LString "[a . ]")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table name 'a .'"))) (EApp (EVar "parse") (ELit (LString "[a . ]\nk = 1"))))) (ETuple (ELit (LString "[\"a\".]")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table name '\"a\".'"))) (EApp (EVar "parse") (ELit (LString "[\"a\".]\nk = 1"))))))))
(DTypeSig false "codeStr" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "codeStr" ((PVar "n")) (EMatch (EApp (EVar "charFromCode") (EVar "n")) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "charToStr") (EVar "c"))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "str" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Toml"))))
(DFunDef false "str" ((PVar "v")) (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "k")) (EApp (EVar "TString") (EVar "v")))))))
(DTest false "each TOML escape decodes" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "\\b")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (EApp (EVar "codeStr") (ELit (LInt 8))))) (EApp (EVar "parse") (ELit (LString "k = \"\\b\""))))) (ETuple (ELit (LString "\\t")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (EApp (EVar "codeStr") (ELit (LInt 9))))) (EApp (EVar "parse") (ELit (LString "k = \"\\t\""))))) (ETuple (ELit (LString "\\n")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (EApp (EVar "codeStr") (ELit (LInt 10))))) (EApp (EVar "parse") (ELit (LString "k = \"\\n\""))))) (ETuple (ELit (LString "\\f")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (EApp (EVar "codeStr") (ELit (LInt 12))))) (EApp (EVar "parse") (ELit (LString "k = \"\\f\""))))) (ETuple (ELit (LString "\\r")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (EApp (EVar "codeStr") (ELit (LInt 13))))) (EApp (EVar "parse") (ELit (LString "k = \"\\r\""))))) (ETuple (ELit (LString "\\\"")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (ELit (LString "\"")))) (EApp (EVar "parse") (ELit (LString "k = \"\\\"\""))))) (ETuple (ELit (LString "\\\\")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (ELit (LString "\\")))) (EApp (EVar "parse") (ELit (LString "k = \"\\\\\""))))) (ETuple (ELit (LString "\\u00e9")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (ELit (LString "é")))) (EApp (EVar "parse") (ELit (LString "k = \"\\u00e9\""))))) (ETuple (ELit (LString "\\u00E9")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (ELit (LString "é")))) (EApp (EVar "parse") (ELit (LString "k = \"\\u00E9\""))))) (ETuple (ELit (LString "\\U0001F600")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (EApp (EVar "codeStr") (ELit (LInt 128512))))) (EApp (EVar "parse") (ELit (LString "k = \"\\U0001F600\""))))) (ETuple (ELit (LString "mixed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (ELit (LString "a\nb\"c")))) (EApp (EVar "parse") (ELit (LString "k = \"a\\nb\\\"c\""))))) (ETuple (ELit (LString "a raw tab")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (EApp (EVar "codeStr") (ELit (LInt 9))))) (EApp (EVar "parse") (EBinOp "++" (EBinOp "++" (ELit (LString "k = \"")) (EApp (EVar "codeStr") (ELit (LInt 9)))) (ELit (LString "\"")))))))))
(DTest false "an invalid string is an Err naming the key and the character" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "unknown escape")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': unknown escape '\\q'"))) (EApp (EVar "parse") (ELit (LString "k = \"a\\qb\""))))) (ETuple (ELit (LString "surrogate")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': U+d800 is not a Unicode scalar value"))) (EApp (EVar "parse") (ELit (LString "k = \"\\uD800\""))))) (ETuple (ELit (LString "past U+10FFFF")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "U+110000 is not a Unicode scalar value"))) (EApp (EVar "parse") (ELit (LString "k = \"\\U00110000\""))))) (ETuple (ELit (LString "short \\u")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': \\u needs 4 hex digits"))) (EApp (EVar "parse") (ELit (LString "k = \"\\u12\""))))) (ETuple (ELit (LString "short \\U")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': \\U needs 8 hex digits"))) (EApp (EVar "parse") (ELit (LString "k = \"\\U0001F60\""))))) (ETuple (ELit (LString "raw LF")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': unterminated string"))) (EApp (EVar "parse") (EBinOp "++" (EBinOp "++" (ELit (LString "k = \"a")) (EApp (EVar "codeStr") (ELit (LInt 10)))) (ELit (LString "b\"")))))) (ETuple (ELit (LString "missing closing quote")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': unterminated string (a string must close on the same line"))) (EApp (EVar "parse") (ELit (LString "k = \"abc"))))) (ETuple (ELit (LString "escape of a control character")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': unknown escape U+0001"))) (EApp (EVar "parse") (EBinOp "++" (EBinOp "++" (ELit (LString "k = \"a\\")) (EApp (EVar "codeStr") (ELit (LInt 1)))) (ELit (LString "b\"")))))) (ETuple (ELit (LString "raw U+0001")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': raw control character U+0001"))) (EApp (EVar "parse") (EBinOp "++" (EBinOp "++" (ELit (LString "k = \"")) (EApp (EVar "codeStr") (ELit (LInt 1)))) (ELit (LString "\"")))))) (ETuple (ELit (LString "raw DEL")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': raw control character U+007f"))) (EApp (EVar "parse") (EBinOp "++" (EBinOp "++" (ELit (LString "k = \"")) (EApp (EVar "codeStr") (ELit (LInt 127)))) (ELit (LString "\"")))))) (ETuple (ELit (LString "in an array")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'xs': unknown escape '\\q'"))) (EApp (EVar "parse") (ELit (LString "xs = [\"ok\", \"\\q\"]"))))))))
(DTest false "a string that ends in a backslash is unterminated" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a value")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': unterminated string"))) (EApp (EVar "parse") (ELit (LString "k = \"a\\"))))) (ETuple (ELit (LString "an array item")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'xs': unterminated string"))) (EApp (EVar "parse") (ELit (LString "xs = [\"a\\"))))) (ETuple (ELit (LString "a quoted key")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(quoted key)': unterminated string"))) (EApp (EVar "parse") (ELit (LString "\"a\\"))))))))
(DTest false "an escaped quote does not end a string or start a comment" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "quote then hash")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (ELit (LString "a\"#b")))) (EApp (EVar "parse") (ELit (LString "k = \"a\\\"#b\" # c"))))) (ETuple (ELit (LString "escaped backslash closes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (ELit (LString "a\\")))) (EApp (EVar "parse") (ELit (LString "k = \"a\\\\\" # c"))))) (ETuple (ELit (LString "backslash outside a string is not special")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "k = 1 # \\"))))))))
(DTest false "an array of strings with escapes parses" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "xs")) (EApp (EVar "TArray") (EListLit (ELit (LString "a\"b")) (ELit (LString "c\\d")) (ELit (LString "e\nf"))))))))) (EApp (EVar "parse") (ELit (LString "xs = [\"a\\\"b\", \"c\\\\d\", \"e\\nf\"] # note")))))
(DTest false "display spells escapes the way parse reads them" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "quote and backslash")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\"a\\\"\\\\\""))) (EApp (EVar "display") (EApp (EVar "TString") (ELit (LString "a\"\\")))))) (ETuple (ELit (LString "newline")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\"\\n\""))) (EApp (EVar "display") (EApp (EVar "TString") (ELit (LString "\n")))))) (ETuple (ELit (LString "control")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\"\\u0001\""))) (EApp (EVar "display") (EApp (EVar "TString") (EApp (EVar "codeStr") (ELit (LInt 1))))))) (ETuple (ELit (LString "array")) (EApp (EApp (EVar "expectEqual") (ELit (LString "[\"x\\\"y\", \"z\"]"))) (EApp (EVar "display") (EApp (EVar "TArray") (EListLit (ELit (LString "x\"y")) (ELit (LString "z"))))))))))
(DTypeSig false "stringOfCodes" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "stringOfCodes" ((PVar "ns")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EVar "codeStr") (EApp (EApp (EVar "floorMod") (EVar "n")) (ELit (LInt 300)))))) (EVar "ns"))))
(DProp false "parse reads back what display writes for a string" ((pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "stringOfCodes") (EVar "ns"))) (DoExpr (EBinOp "==" (EApp (EVar "parse") (EBinOp "++" (ELit (LString "k = ")) (EApp (EVar "display") (EApp (EVar "TString") (EVar "s"))))) (EApp (EVar "str") (EVar "s"))))))
(DProp false "parse reads back what display writes for an array of strings" ((pp "ns" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ms" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "xs") (EListLit (EApp (EVar "stringOfCodes") (EVar "ns")) (EApp (EVar "stringOfCodes") (EVar "ms")))) (DoExpr (EBinOp "==" (EApp (EVar "parse") (EBinOp "++" (ELit (LString "xs = ")) (EApp (EVar "display") (EApp (EVar "TArray") (EVar "xs"))))) (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "xs")) (EApp (EVar "TArray") (EVar "xs"))))))))))
(DTest false "a key defined twice in one table is refused, by its qualified name" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "at the top")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'a' is defined twice"))) (EApp (EVar "parse") (ELit (LString "a = 1\na = 2"))))) (ETuple (ELit (LString "in a table")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'package.name' is defined twice"))) (EApp (EVar "parse") (ELit (LString "[package]\nname = \"a\"\nversion = \"1\"\nname = \"b\""))))) (ETuple (ELit (LString "in an element of an array of tables")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'gate.1.name' is defined twice"))) (EApp (EVar "parse") (ELit (LString "[[gate]]\nname = \"a\"\n[[gate]]\nname = \"b\"\nname = \"c\""))))) (ETuple (ELit (LString "under two spellings of one key")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'a' is defined twice"))) (EApp (EVar "parse") (ELit (LString "a = 1\n\"a\" = 2"))))) (ETuple (ELit (LString "with the same value")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'a' is defined twice"))) (EApp (EVar "parse") (ELit (LString "a = 1\na = 1"))))))))
(DTest false "the same key in two tables, and in two elements, is two keys" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "two tables")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.name")) (EApp (EVar "TString") (ELit (LString "x")))) (ETuple (ELit (LString "b.name")) (EApp (EVar "TString") (ELit (LString "y")))))))) (EApp (EVar "parse") (ELit (LString "[a]\nname = \"x\"\n[b]\nname = \"y\""))))) (ETuple (ELit (LString "two elements")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "t.0.k")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "t.1.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[[t]]\nk = 1\n[[t]]\nk = 1"))))) (ETuple (ELit (LString "a table and the top level")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "k")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a.k")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "k = 1\n[a]\nk = 2"))))))))
(DTest false "a name written both as a key and as a table is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a key, then its table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: 'a' is written as a key on line 1 and as the table `a` on line 2; a TOML document gives a name one meaning")))) (EApp (EVar "parse") (ELit (LString "a = \"x\"\n[a]\ny = 1"))))) (ETuple (ELit (LString "a key, then a table inside it")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "'a' is written as a key on line 1 and as the table `a.b.c` on line 3"))) (EApp (EVar "parse") (ELit (LString "a = 1\n\n[a.b.c]\ny = 1"))))) (ETuple (ELit (LString "a table, then the key in its parent")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 4: 'x.a' is written as a key on line 4 and as the table `x.a` on line 1"))) (EApp (EVar "parse") (ELit (LString "[x.a]\nk = 1\n[x]\na = 2"))))) (ETuple (ELit (LString "a key and an array of tables")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "'gate' is written as a key on line 1 and as the table `gate` on line 2"))) (EApp (EVar "parse") (ELit (LString "gate = 1\n[[gate]]\nname = \"a\""))))) (ETuple (ELit (LString "a key that only starts like a table's name is no clash")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "ab")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a.k")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "ab = 1\n[a]\nk = 2"))))))))
(DTest false "a scalar that is not read says which form it has" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "an integer one past the largest")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "an integer outside -4611686018427387904 to 4611686018427387903 is not read"))) (EApp (EVar "parse") (ELit (LString "n = 4611686018427387904"))))) (ETuple (ELit (LString "a negative integer one past the smallest")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "an integer outside"))) (EApp (EVar "parse") (ELit (LString "n = -4611686018427387905"))))) (ETuple (ELit (LString "the largest integer is read")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "n")) (EApp (EVar "TInt") (ELit (LInt 4611686018427387903)))))))) (EApp (EVar "parse") (ELit (LString "n = 4611686018427387903"))))) (ETuple (ELit (LString "an integer with a digit separator")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(an integer with `_` between its digits is not read"))) (EApp (EVar "parse") (ELit (LString "n = 1_000"))))) (ETuple (ELit (LString "a hexadecimal integer")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(a hexadecimal, octal or binary integer is not read"))) (EApp (EVar "parse") (ELit (LString "n = 0x10"))))) (ETuple (ELit (LString "a literal string")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(a literal string is not read"))) (EApp (EVar "parse") (ELit (LString "k = 'C:\\dir'"))))) (ETuple (ELit (LString "a multi-line string")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(a multi-line string is not read"))) (EApp (EVar "parse") (ELit (LString "k = \"\"\"\nline\n\"\"\""))))) (ETuple (ELit (LString "an array over two lines")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 1: array for key 'm' is not closed on its line; an array written over more than one line is not read"))) (EApp (EVar "parse") (ELit (LString "m = [\n  \"a\",\n]"))))) (ETuple (ELit (LString "a float")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(a float is not read"))) (EApp (EVar "parse") (ELit (LString "x = 6.02e+23"))))) (ETuple (ELit (LString "a float word")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(a float is not read"))) (EApp (EVar "parse") (ELit (LString "x = -inf"))))) (ETuple (ELit (LString "a date")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(a date or a time is not read"))) (EApp (EVar "parse") (ELit (LString "d = 1979-05-27"))))) (ETuple (ELit (LString "a time")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(a date or a time is not read"))) (EApp (EVar "parse") (ELit (LString "t = 07:32:00"))))) (ETuple (ELit (LString "a bare word keeps the list of what is read")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(expected a quoted string, a string array, an integer, or true/false)"))) (EApp (EVar "parse") (ELit (LString "k = vendor"))))) (ETuple (ELit (LString "an array of integers")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "array for key 'p' holds an item that is not a quoted string (it starts with '1')"))) (EApp (EVar "parse") (ELit (LString "p = [1, 2]"))))))))
(DTest false "a table opened twice is refused and names the array-of-tables form" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "with different keys")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 5: table 'task' is opened twice (first on line 1) (`[task]`)"))) (EApp (EVar "parse") (ELit (LString "[task]\na = 1\n[other]\nb = 2\n[task]\nc = 3"))))) (ETuple (ELit (LString "the way out")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "an array of tables is written `[[task]]`"))) (EApp (EVar "parse") (ELit (LString "[task]\n[task]"))))) (ETuple (ELit (LString "a dotted name")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table 'task.build' is opened twice"))) (EApp (EVar "parse") (ELit (LString "[task.build]\na = 1\n[task.build]\nb = 2"))))) (ETuple (ELit (LString "under two spellings")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table 'a' is opened twice"))) (EApp (EVar "parse") (ELit (LString "[a]\n[\"a\"]"))))))))
(DTest false "a table and its sub-table are two tables" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b.k")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a.k")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "[a.b]\nk = 1\n[a]\nk = 2")))))
(DTest false "the top-level table may be opened again" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "k")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a.k")) (EApp (EVar "TInt") (ELit (LInt 2)))) (ETuple (ELit (LString "j")) (EApp (EVar "TInt") (ELit (LInt 3)))))))) (EApp (EVar "parse") (ELit (LString "k = 1\n[a]\nk = 2\n[ ]\nj = 3")))))
(DTest false "a key repeated across two openings of the top-level table is refused" (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k' is defined twice"))) (EApp (EVar "parse") (ELit (LString "k = 1\n[a]\n[ ]\nk = 3")))))
(DTest false "one name is a table or an array of tables, not both" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "table first")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 3: 'a' is opened both as a table (`[a]`) and as an array of tables (`[[a]]`) (first on line 1)"))) (EApp (EVar "parse") (ELit (LString "[a]\nk = 1\n[[a]]\nk = 2"))))) (ETuple (ELit (LString "array first")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 3: 'a' is opened both as a table (`[a]`) and as an array of tables (`[[a]]`) (first on line 1)"))) (EApp (EVar "parse") (ELit (LString "[[a]]\nk = 1\n[a]\nj = 2"))))))))
(DTest false "a table under an array of tables belongs to its last element" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "one element")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "s.0.name")) (EApp (EVar "TString") (ELit (LString "a")))) (ETuple (ELit (LString "s.0.t.q")) (EApp (EVar "TBool") (EVar "True"))))))) (EApp (EVar "parse") (ELit (LString "[[s]]\nname = \"a\"\n[s.t]\nq = true"))))) (ETuple (ELit (LString "the same table under each element")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "gate.0.env.k")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "gate.1.env.k")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "[[gate]]\n[gate.env]\nk = 1\n[[gate]]\n[gate.env]\nk = 2"))))) (ETuple (ELit (LString "an array of tables inside an element")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.0.b.0.k")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a.0.b.1.k")) (EApp (EVar "TInt") (ELit (LInt 2)))) (ETuple (ELit (LString "a.1.b.0.k")) (EApp (EVar "TInt") (ELit (LInt 3)))))))) (EApp (EVar "parse") (ELit (LString "[[a]]\n[[a.b]]\nk = 1\n[[a.b]]\nk = 2\n[[a]]\n[[a.b]]\nk = 3"))))) (ETuple (ELit (LString "the table names")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "s.0")) (ELit (LString "s.0.t")) (ELit (LString "s.1")) (ELit (LString "s.1.t"))))) (EApp (EVar "tableNames") (ELit (LString "[[s]]\n[s.t]\n[[s]]\n[s.t]"))))) (ETuple (ELit (LString "a table opened twice in one element")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 3: table 'gate.0.env' is opened twice in one element of `[[gate]]` (first on line 2)"))) (EApp (EVar "parse") (ELit (LString "[[gate]]\n[gate.env]\n[gate.env]"))))))))
(DTest false "parseKeepingRepeats reads what parse refuses, in the order written" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parseKeepingRepeats") (ELit (LString "a = 1\na = 2"))))) (ETuple (ELit (LString "a table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "t.a")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "t.b")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parseKeepingRepeats") (ELit (LString "[t]\na = 1\n[t]\nb = 2"))))) (ETuple (ELit (LString "a lookup answers with the first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "x"))))) (EApp (EApp (EVar "map") (EApp (EVar "getString") (ELit (LString "k")))) (EApp (EVar "parseKeepingRepeats") (ELit (LString "k = \"x\"\nk = \"y\"")))))))))
(DProp false "parse and parseKeepingRepeats agree on a document that repeats nothing" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "keys") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "k")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))) (ERangeList (ELit (LInt 0)) (EApp (EApp (EVar "floorMod") (EVar "n")) (ELit (LInt 40))) false))) (DoLet false false (PVar "text") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "$sec$s") (ELit (LString "\n"))))) (EVar "keys")))) (DoExpr (EBinOp "==" (EApp (EVar "parse") (EVar "text")) (EApp (EVar "parseKeepingRepeats") (EVar "text"))))))
(DTest false "an error names the line it is about, counting blank and comment lines" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "the first line")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: expected '=' in: bad")))) (EApp (EVar "parse") (ELit (LString "bad"))))) (ETuple (ELit (LString "after blank lines")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 4: expected '=' in: bad")))) (EApp (EVar "parse") (ELit (LString "\n\n\nbad"))))) (ETuple (ELit (LString "after comment lines and a trailing comment")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 4: expected '=' in: bad")))) (EApp (EVar "parse") (ELit (LString "# one\na = 1 # two\n  # three\nbad"))))) (ETuple (ELit (LString "after a header")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: expected '=' in: bad")))) (EApp (EVar "parse") (ELit (LString "[a]\nbad"))))) (ETuple (ELit (LString "after an array-of-tables header")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 4: expected '=' in: bad")))) (EApp (EVar "parse") (ELit (LString "[[a]]\nk = 1\n[[a]]\nbad"))))) (ETuple (ELit (LString "a header that is no table name")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 3: table name 'a b'"))) (EApp (EVar "parse") (ELit (LString "k = 1\n\n[a b]"))))) (ETuple (ELit (LString "a value that cannot be read")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 2: unsupported value for key 'k': x"))) (EApp (EVar "parse") (ELit (LString "[t]\nk = x"))))) (ETuple (ELit (LString "a last line with no newline")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 3: trailing content after value for key 'k': y")))) (EApp (EVar "parse") (ELit (LString "a = 1\nb = 2\nk = \"v\" y"))))) (ETuple (ELit (LString "a last line with a newline")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 3: trailing content after value for key 'k': y")))) (EApp (EVar "parse") (ELit (LString "a = 1\nb = 2\nk = \"v\" y\n"))))) (ETuple (ELit (LString "the first bad line of several")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 2: "))) (EApp (EVar "parse") (ELit (LString "a = 1\nb\nc"))))))))
(DTest false "parseKeepingRepeats prefixes its errors with the line too" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a bad line")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 3: expected '=' in: bad")))) (EApp (EVar "parseKeepingRepeats") (ELit (LString "a = 1\n\nbad"))))) (ETuple (ELit (LString "a repeat is not an error")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parseKeepingRepeats") (ELit (LString "a = 1\na = 2"))))))))
(DTest false "a repeat is reported at its second definition and names the first" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 7: key 'port' is defined twice (first on line 3); a TOML document defines a key once")))) (EApp (EVar "parse") (ELit (LString "# c\n\nport = 80\nhost = \"h\"\n\n# d\nport = 8080\n"))))) (ETuple (ELit (LString "a key in a table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 4: key 'package.name' is defined twice (first on line 2); a TOML document defines a key once")))) (EApp (EVar "parse") (ELit (LString "[package]\nname = \"a\"\n\nname = \"b\""))))) (ETuple (ELit (LString "a table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 9: table 'task.build' is opened twice (first on line 2) (`[task.build]`); a TOML document opens a table once, and an array of tables is written `[[task.build]]`")))) (EApp (EVar "parse") (ELit (LString "# t\n[task.build]\na = 1\n\n[other]\nb = 2\n\n# again\n[task.build]\nc = 3"))))) (ETuple (ELit (LString "a table opened twice in one element of an array of tables")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 4: table 'gate.0.env' is opened twice in one element of `[[gate]]` (first on line 2); an element opens each of its tables once")))) (EApp (EVar "parse") (ELit (LString "[[gate]]\n[gate.env]\nk = 1\n[gate.env]\nk = 2"))))) (ETuple (ELit (LString "a table, then an array of tables")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 4: 'a' is opened both as a table (`[a]`) and as an array of tables (`[[a]]`) (first on line 2); a TOML document uses one form for a name")))) (EApp (EVar "parse") (ELit (LString "# t\n[a]\nk = 1\n[[a]]\nk = 2"))))) (ETuple (ELit (LString "an array of tables, then a table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 6: 'a' is opened both as a table (`[a]`) and as an array of tables (`[[a]]`) (first on line 1); a TOML document uses one form for a name")))) (EApp (EVar "parse") (ELit (LString "[[a]]\nk = 1\n[[a]]\nk = 2\n\n[a]\nj = 2"))))) (ETuple (ELit (LString "an array of tables opened a third time keeps its first line")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 7: 'a' is opened both as a table (`[a]`) and as an array of tables (`[[a]]`) (first on line 1); a TOML document uses one form for a name")))) (EApp (EVar "parse") (ELit (LString "[[a]]\n[[a]]\n[[a]]\n[[b]]\n\n\n[a]"))))))))
(DTest false "the same key in two elements of an array of tables is not a repeat" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "t.0.k")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "t.1.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[[t]]\nk = 1\n\n[[t]]\nk = 1")))))
(DTypeSig false "goodLines" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "goodLines" ((PVar "n")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "k")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "\n"))))) (ERangeList (ELit (LInt 0)) (EVar "n") false))))
(DProp false "a bad line after n good lines is reported as line n + 1" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "floorMod") (EVar "n")) (ELit (LInt 60)))) (DoExpr (EBinOp "==" (EApp (EVar "parse") (EBinOp "++" (EApp (EVar "goodLines") (EVar "k")) (ELit (LString "bad line")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "k") (ELit (LInt 1))))) (ELit (LString ": expected '=' in: bad line"))))))))
(DTypeSig false "closedMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "closedMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "inline table '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is not closed: it ends with '}' on the line it starts (TOML 1.0 allows no newline inside the braces)"))))
(DTypeSig false "oneMeaning" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "oneMeaning" ((PVar "key") (PVar "table")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "' is written as a key on line 1 and as the table `"))) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "` on line 2; a TOML document gives a name one meaning"))))
(DTypeSig false "caseStr" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "caseStr" ((PVar "i") (PVar "key") (PVar "doc")) (EApp (EApp (EVar "flatMap") (EApp (EVar "getString") (EVar "key"))) (EApp (EApp (EApp (EVar "tableEntry") (ELit (LString "case"))) (EVar "i")) (EVar "doc"))))
(DTest false "an inline table under a section qualifies its members under the key" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "package.env.LANG")) (EApp (EVar "TString") (ELit (LString "C")))) (ETuple (ELit (LString "package.env.n")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "package.env.ok")) (EApp (EVar "TBool") (EVar "True"))) (ETuple (ELit (LString "package.env.ps")) (EApp (EVar "TArray") (EListLit (ELit (LString "p")) (ELit (LString "q"))))) (ETuple (ELit (LString "package.name")) (EApp (EVar "TString") (ELit (LString "x")))))))) (EApp (EVar "parse") (ELit (LString "[package]\nenv = { LANG = \"C\", n = 1, ok = true, ps = [\"p\", \"q\"] }\nname = \"x\"")))))
(DTest false "an inline table at the top level has no section prefix" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "env.LANG")) (EApp (EVar "TString") (ELit (LString "C")))))))) (EApp (EVar "parse") (ELit (LString "env = { LANG = \"C\" }")))))
(DTest false "an inline table under the i-th array-of-tables entry" (EBlock (DoLet false false (PVar "src") (ELit (LString "[[case]]\nname = \"a\"\nenv = { LANG = \"C\" }\n[[case]]\nname = \"b\"\nenv = { LANG = \"D\", X = \"1\" }"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "case.0.name")) (EApp (EVar "TString") (ELit (LString "a")))) (ETuple (ELit (LString "case.0.env.LANG")) (EApp (EVar "TString") (ELit (LString "C")))) (ETuple (ELit (LString "case.1.name")) (EApp (EVar "TString") (ELit (LString "b")))) (ETuple (ELit (LString "case.1.env.LANG")) (EApp (EVar "TString") (ELit (LString "D")))) (ETuple (ELit (LString "case.1.env.X")) (EApp (EVar "TString") (ELit (LString "1")))))))) (EApp (EVar "parse") (EVar "src"))))))
(DTest false "tableEntry sees an inline table's members under the entry" (EBlock (DoLet false false (PVar "src") (ELit (LString "[[case]]\nenv = { LANG = \"C\" }\n[[case]]\nenv = { X = \"1\" }"))) (DoExpr (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "doc")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString "C"))) (EVar "None") (EVar "None") (EApp (EVar "Some") (ELit (LString "1"))))) (EListLit (EApp (EApp (EApp (EVar "caseStr") (ELit (LInt 0))) (ELit (LString "env.LANG"))) (EVar "doc")) (EApp (EApp (EApp (EVar "caseStr") (ELit (LInt 0))) (ELit (LString "env.X"))) (EVar "doc")) (EApp (EApp (EApp (EVar "caseStr") (ELit (LInt 1))) (ELit (LString "env.LANG"))) (EVar "doc")) (EApp (EApp (EApp (EVar "caseStr") (ELit (LInt 1))) (ELit (LString "env.X"))) (EVar "doc")))))) (EApp (EVar "parse") (EVar "src"))))))
(DTest false "inline tables nest" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "two deep")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b.c")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "a = { b = { c = 1 } }"))))) (ETuple (ELit (LString "beside a sibling and under a section")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "s.a.b.c")) (EApp (EVar "TBool") (EVar "False"))) (ETuple (ELit (LString "s.a.d")) (EApp (EVar "TString") (ELit (LString "e")))))))) (EApp (EVar "parse") (ELit (LString "[s]\na = { b = { c = false }, d = \"e\" }"))))) (ETuple (ELit (LString "an empty table inside a table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.n")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "a = { e = {}, n = 2 }"))))))))
(DTest false "the spaces around an inline table's parts are free" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "none at all")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "a={b=1}"))))) (ETuple (ELit (LString "many, and tabs")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a.c")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "a =  {\tb  =  1 ,c=2\t}  "))))))))
(DTest false "a string in an inline table may hold a comma, a brace and a hash" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b")) (EApp (EVar "TString") (ELit (LString "x, y} # z")))) (ETuple (ELit (LString "a.c")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "a = { b = \"x, y} # z\", c = 1 } # a comment")))))
(DTest false "an array in an inline table may hold commas and closing brackets" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b")) (EApp (EVar "TArray") (EListLit (ELit (LString "x,")) (ELit (LString "]")) (ELit (LString "}"))))) (ETuple (ELit (LString "a.c")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "a = { b = [\"x,\", \"]\", \"}\"], c = 1 }")))))
(DTest false "an inline table's keys are bare, basic-quoted or literal-quoted" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a quoted member holding a dot is quoted in the name")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "s.env.\"a.b\"")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "s.env.\"c.d\"")) (EApp (EVar "TInt") (ELit (LInt 2)))) (ETuple (ELit (LString "s.env.ef")) (EApp (EVar "TInt") (ELit (LInt 3)))))))) (EApp (EVar "parse") (ELit (LString "[s]\nenv = { \"a.b\" = 1, 'c.d' = 2, \"e\\u0066\" = 3 }"))))) (ETuple (ELit (LString "a quoted key holding a dot names the table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "s.\"x.y\".a")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[s]\n\"x.y\" = { a = 1 }"))))) (ETuple (ELit (LString "a nested quoted key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.\"b.c\".d")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "a = { \"b.c\" = { d = 1 } }"))))))))
(DTest false "an empty inline table defines its key's table and adds no values" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "alone")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit)))) (EApp (EVar "parse") (ELit (LString "env = {}"))))) (ETuple (ELit (LString "with a space")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit)))) (EApp (EVar "parse") (ELit (LString "env = { }"))))) (ETuple (ELit (LString "beside the keys around it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "s.a")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "s.b")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "[s]\na = 1\nenv = {}\nb = 2"))))) (ETuple (ELit (LString "no lookup finds it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EApp (EApp (EVar "map") (EApp (EVar "getString") (ELit (LString "s.env")))) (EApp (EVar "parse") (ELit (LString "[s]\nenv = {}")))))))))
(DTest false "an inline table is closed: a header or another definition of its name is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a header after it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 2: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "oneMeaning") (ELit (LString "env"))) (ELit (LString "env"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "env = { LANG = \"C\" }\n[env]\nX = \"1\""))))) (ETuple (ELit (LString "a header after an empty one")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 2: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "oneMeaning") (ELit (LString "env"))) (ELit (LString "env"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "env = {}\n[env]"))))) (ETuple (ELit (LString "a sub-table header after it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 3: 's.env' is written as a key on line 2 and as the table `s.env.sub` on line 3; a TOML document gives a name one meaning")))) (EApp (EVar "parse") (ELit (LString "[s]\nenv = { a = 1 }\n[s.env.sub]"))))) (ETuple (ELit (LString "a nested table is closed too")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 2: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "oneMeaning") (ELit (LString "a"))) (ELit (LString "a.b"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "a = { b = { c = 1 } }\n[a.b]"))))) (ETuple (ELit (LString "an array-of-tables header after it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 2: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "oneMeaning") (ELit (LString "env"))) (ELit (LString "env"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "env = {}\n[[env]]"))))) (ETuple (ELit (LString "the same key as an inline table twice")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: key 'env' is defined twice (first on line 1); a TOML document defines a key once")))) (EApp (EVar "parse") (ELit (LString "env = { a = 1 }\nenv = { b = 2 }"))))) (ETuple (ELit (LString "an inline table after a plain key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: key 'env' is defined twice (first on line 1); a TOML document defines a key once")))) (EApp (EVar "parse") (ELit (LString "env = 1\nenv = {}"))))) (ETuple (ELit (LString "a plain key after an inline table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: key 'env' is defined twice (first on line 1); a TOML document defines a key once")))) (EApp (EVar "parse") (ELit (LString "env = {}\nenv = 1"))))) (ETuple (ELit (LString "a table of the same name under another section is another name")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.env.x")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "b.env.x")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[a]\nenv = { x = 1 }\n[b]\nenv = { x = 1 }"))))))))
(DTest false "a member defined twice in one inline table is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a repeated key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: key 's.env.a' is defined twice on this line; an inline table defines each member once")))) (EApp (EVar "parse") (ELit (LString "[s]\nenv = { a = 1, a = 2 }"))))) (ETuple (ELit (LString "a table and a value of one name")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: key 'env.a' is defined twice on this line; an inline table defines each member once")))) (EApp (EVar "parse") (ELit (LString "env = { a = { x = 1 }, a = 2 }"))))) (ETuple (ELit (LString "under two spellings")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: key 'env.a' is defined twice on this line; an inline table defines each member once")))) (EApp (EVar "parse") (ELit (LString "env = { a = 1, \"a\" = 2 }"))))) (ETuple (ELit (LString "parseKeepingRepeats keeps both")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "env.a")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "env.a")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parseKeepingRepeats") (ELit (LString "env = { a = 1, a = 2 }"))))))))
(DTest false "an inline table's malformed forms are refused with their line" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a trailing comma")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: inline table 'env' ends with a comma: TOML 1.0 allows no ',' before '}'")))) (EApp (EVar "parse") (ELit (LString "[s]\nenv = { a = 1, }"))))) (ETuple (ELit (LString "a trailing comma after a space")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: inline table 'env' ends with a comma: TOML 1.0 allows no ',' before '}'")))) (EApp (EVar "parse") (ELit (LString "env = { a = 1 , }"))))) (ETuple (ELit (LString "a lone comma")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: expected a key in the inline table 'env', found: ','")))) (EApp (EVar "parse") (ELit (LString "env = { , }"))))) (ETuple (ELit (LString "a newline after the brace")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 1: ")) (EApp (EVar "$core.display") (EApp (EVar "closedMsg") (ELit (LString "env"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "env = {\n  a = 1\n}"))))) (ETuple (ELit (LString "a newline after a comma")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 1: ")) (EApp (EVar "$core.display") (EApp (EVar "closedMsg") (ELit (LString "env"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "env = { a = 1,\n  b = 2 }"))))) (ETuple (ELit (LString "an unterminated brace")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 2: ")) (EApp (EVar "$core.display") (EApp (EVar "closedMsg") (ELit (LString "env"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "\nenv = { a = 1"))))) (ETuple (ELit (LString "a lone brace")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 1: ")) (EApp (EVar "$core.display") (EApp (EVar "closedMsg") (ELit (LString "env"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "env = {"))))) (ETuple (ELit (LString "an unterminated nested brace")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 1: ")) (EApp (EVar "$core.display") (EApp (EVar "closedMsg") (ELit (LString "env.b"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "env = { b = { c = 1"))))) (ETuple (ELit (LString "an unterminated outer brace after a nested one")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 1: ")) (EApp (EVar "$core.display") (EApp (EVar "closedMsg") (ELit (LString "env"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "env = { b = { c = 1 }"))))) (ETuple (ELit (LString "a missing comma")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: expected ',' or '}' in the inline table 'env', found: 'b'")))) (EApp (EVar "parse") (ELit (LString "env = { a = 1 b = 2 }"))))) (ETuple (ELit (LString "a missing equals sign")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: expected '=' after key 'a' in the inline table 'env'")))) (EApp (EVar "parse") (ELit (LString "env = { a }"))))) (ETuple (ELit (LString "a missing value")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: missing value for key: env.a")))) (EApp (EVar "parse") (ELit (LString "env = { a = }"))))) (ETuple (ELit (LString "an empty key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: empty key: write a key before '='")))) (EApp (EVar "parse") (ELit (LString "env = { = 1 }"))))) (ETuple (ELit (LString "a dotted key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: key 'a' in the inline table 'env' is followed by '.': a dotted key is not supported, nest a table instead")))) (EApp (EVar "parse") (ELit (LString "env = { a.b = 1 }"))))) (ETuple (ELit (LString "text after the closing brace")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: trailing content after value for key 'env': junk")))) (EApp (EVar "parse") (ELit (LString "env = { a = 1 } junk"))))) (ETuple (ELit (LString "a float member")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: unsupported value for key 'env.a': 1.5 (a float is not read; quote it to carry its text)")))) (EApp (EVar "parse") (ELit (LString "env = { a = 1.5 }"))))) (ETuple (ELit (LString "a bad member string names the member")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "invalid string for key 'env.a': unknown escape '\\q'"))) (EApp (EVar "parse") (ELit (LString "env = { a = \"\\q\" }"))))) (ETuple (ELit (LString "an array of integers as a member")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "array for key 'env.a' holds an item that is not a quoted string"))) (EApp (EVar "parse") (ELit (LString "env = { a = [1] }"))))) (ETuple (ELit (LString "an inline table after a string in an array")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "array for key 'env.a' holds an item that is not a quoted string (it starts with '{')"))) (EApp (EVar "parse") (ELit (LString "env = { a = [\"c\", { b = 1 }] }"))))))))
(DProp false "an inline table reads as the same members under a table header" ((pp "n" (TyCon "Int")) (pp "b" (TyCon "Bool"))) (EBlock (DoLet false false (PVar "v") (EApp (EVar "intToString") (EVar "n"))) (DoLet false false (PVar "flag") (EIf (EVar "b") (ELit (LString "true")) (ELit (LString "false")))) (DoExpr (EBinOp "==" (EApp (EVar "parse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[s]\nk = { a = \"")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "\", b = "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ", c = "))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString ", d = [\""))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "\"] }")))) (EApp (EVar "parse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[s.k]\na = \"")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "\"\nb = "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "\nc = "))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "\nd = [\""))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "\"]"))))))))
(DTest false "tableNames lists every table a document opens, an empty one included" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "a")) (ELit (LString "b"))))) (EApp (EVar "tableNames") (ELit (LString "[a]\n[b]\nrun = [\"x\"]\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "a"))))) (EApp (EVar "tableNames") (ELit (LString "[a]\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "tableNames") (ELit (LString "top = 1\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "package")) (ELit (LString "gate.0")) (ELit (LString "other.0")) (ELit (LString "gate.1")) (ELit (LString "other.1")) (ELit (LString "gate.2"))))) (EApp (EVar "tableNames") (EVar "multi"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "c.d")) (ELit (LString "\"x.y\""))))) (EApp (EVar "tableNames") (ELit (LString "[c.d]\n[\"x.y\"]\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "step.0")) (ELit (LString "step.1"))))) (EApp (EVar "tableNames") (ELit (LString "[[step]]\n[[step]]\n")))))))
(DTest false "tableNames refuses what parse refuses" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectErrContains") (ELit (LString "opened twice"))) (EApp (EVar "tableNames") (ELit (LString "[a]\n[a]\n")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 2"))) (EApp (EVar "tableNames") (ELit (LString "[a]\nbad line\n")))))))
(DTest false "a leading byte order mark is refused by name" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 1: the document starts with a byte order mark"))) (EApp (EVar "parse") (ELit (LString "﻿[a]\nk = 1\n")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "byte order mark"))) (EApp (EVar "parseKeepingRepeats") (ELit (LString "﻿k = 1\n")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "byte order mark"))) (EApp (EVar "tableNames") (ELit (LString "﻿[a]\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "k")) (EApp (EVar "TString") (ELit (LString "﻿")))))))) (EApp (EVar "parse") (ELit (LString "k = \"﻿\"\n")))))))
(DTest false "an array of inline tables reads as an array of tables does" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "two tables")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "parse") (ELit (LString "[s]\n[[s.a]]\nb = 1\n[[s.a]]\nc = [\"d\"]")))) (EApp (EVar "parse") (ELit (LString "[s]\na = [{ b = 1 }, { c = [\"d\"] }]"))))) (ETuple (ELit (LString "a comma may end it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.0.b")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "a = [ {b = 1} , ] # c"))))) (ETuple (ELit (LString "in an inline table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b.0.c")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a.d")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "a = { b = [{ c = 1 }], d = 2 }"))))) (ETuple (ELit (LString "an empty table takes its number")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.1.b")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "a = [{}, { b = 1 }]"))))))))
(DTest false "a malformed array of inline tables is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a table and a string")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: array for key 'a' holds inline tables and an item that is none (it starts with '\"')")))) (EApp (EVar "parse") (ELit (LString "a = [{ b = 1 }, \"c\"]"))))) (ETuple (ELit (LString "no comma")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: expected ',' or ']' in array, found: '{'")))) (EApp (EVar "parse") (ELit (LString "a = [{ b = 1 } { b = 2 }]"))))) (ETuple (ELit (LString "not closed")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 1: array for key 'a' is not closed on its line"))) (EApp (EVar "parse") (ELit (LString "a = [{ b = 1 },"))))) (ETuple (ELit (LString "a later element")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "'a' is written as a key on line 1 and as the table `a` on line 2"))) (EApp (EVar "parse") (ELit (LString "a = [{ b = 1 }]\n[[a]]\nc = 2"))))) (ETuple (ELit (LString "text after it")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "trailing content after value for key 'a': x"))) (EApp (EVar "parse") (ELit (LString "a = [{ b = 1 }] x"))))))))
(DTest false "an integer has no leading zeros" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "zeros before it")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "an integer has no leading zeros in TOML"))) (EApp (EVar "parse") (ELit (LString "a = 007"))))) (ETuple (ELit (LString "after a sign")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "an integer has no leading zeros in TOML"))) (EApp (EVar "parse") (ELit (LString "a = -01"))))) (ETuple (ELit (LString "zero itself")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "TInt") (ELit (LInt 0)))) (ETuple (ELit (LString "b")) (EApp (EVar "TInt") (ELit (LInt 0)))) (ETuple (ELit (LString "c")) (EApp (EVar "TInt") (ELit (LInt 10)))))))) (EApp (EVar "parse") (ELit (LString "a = 0\nb = -0\nc = +10"))))))))
(DTest false "a control character in a comment is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "after a value")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: raw control character U+0001 in a comment is not allowed in TOML")))) (EApp (EVar "parse") (ELit (LString "a = 1\nb = 2 # x\u{01}"))))) (ETuple (ELit (LString "on a line of its own")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "raw control character U+007f"))) (EApp (EVar "parse") (ELit (LString "#"))))) (ETuple (ELit (LString "a tab is allowed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit)))) (EApp (EVar "parse") (ELit (LString "#\ta"))))))))
(DTest false "a table that a longer header made is no array of tables" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "its parent")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 3: 'a' is opened as an array of tables (`[[a]]`), but the header on line 1 makes it a table; a TOML document uses one form for a name")))) (EApp (EVar "parse") (ELit (LString "[a.b]\nx = 1\n[[a]]\ny = 2"))))) (ETuple (ELit (LString "the holder of an array of tables")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "the header on line 1 makes it a table"))) (EApp (EVar "parse") (ELit (LString "[[a.b]]\n[[a]]"))))) (ETuple (ELit (LString "the array first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.0.y")) (EApp (EVar "TInt") (ELit (LInt 2)))) (ETuple (ELit (LString "a.0.b.x")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[[a]]\ny = 2\n[a.b]\nx = 1"))))) (ETuple (ELit (LString "a table after it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b.x")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a.y")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "[a.b]\nx = 1\n[a]\ny = 2"))))))))
(DTest false "a tab and a space are the white space around a key, a header and a value" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "t.a.b")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "\t[ t\t.\ta ] \n \t\n b\t= \t1 \t")))))
(DTest false "a form feed, a vertical tab and a stray carriage return are not white space" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "filter") (ELam ((PVar "text")) (EApp (EVar "isOk") (EApp (EVar "parse") (EVar "text"))))) (EListLit (ELit (LString "\u{0c}a = 1")) (ELit (LString "a\u{0b}= 1")) (ELit (LString "a = \u{0c}1")) (ELit (LString "a = 1\u{0b}")) (ELit (LString "a = true\r ")) (ELit (LString "a = 1\n\u{0c}\nb = 2")) (ELit (LString "\u{0b}[t]\na = 1")) (ELit (LString "[t]\r \na = 1")) (ELit (LString "[t\u{0c}]\na = 1")) (ELit (LString "a \r. b = 1"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("toml") ((mem "Toml" true) (mem "TomlValue" true) (mem "parse" false) (mem "parseKeepingRepeats" false) (mem "tableCount" false) (mem "tableEntry" false) (mem "tableEntries" false) (mem "getString" false) (mem "tableNames" false))))
(DUse false (UseGroup ("int") ((mem "floorMod" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectErrContains" false) (mem "expectOkThen" false))))
(DTypeSig false "multi" (TyCon "String"))
(DFunDef false "multi" () (ELit (LString "[package]\nname = \"p\"\n[[gate]]\nname = \"a\"\nshard = 1\n[[other]]\nname = \"x\"\n[[gate]]\nname = \"b\"\n[[other]]\nname = \"y\"\n[[gate]]\nname = \"c\"\nshard = 3\n")))
(DTypeSig false "load" (TyFun (TyCon "String") (TyCon "Toml")))
(DFunDef false "load" ((PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Ok" (PVar "doc")) () (EVar "doc")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "panic") (EVar "e")))))
(DTypeSig false "entriesByIndex" (TyFun (TyCon "String") (TyFun (TyCon "Toml") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Toml"))))))
(DFunDef false "entriesByIndex" ((PVar "name") (PVar "doc")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "tableEntry") (EVar "name")) (EVar "i")) (EVar "doc")))) (ERangeList (ELit (LInt 0)) (EApp (EApp (EVar "tableCount") (EVar "name")) (EVar "doc")) false)))
(DTest false "tableEntries equals tableEntry at every index, on a multi-table document" (EBlock (DoLet false false (PVar "doc") (EApp (EVar "load") (EVar "multi"))) (DoExpr (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "es")) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (EVar "Some")) (EVar "es"))) (EApp (EApp (EVar "entriesByIndex") (ELit (LString "gate"))) (EVar "doc"))))) (EApp (EApp (EVar "tableEntries") (ELit (LString "gate"))) (EVar "doc"))))))
(DTest false "tableEntries agrees with tableEntry for a second table in the same document" (EBlock (DoLet false false (PVar "doc") (EApp (EVar "load") (EVar "multi"))) (DoExpr (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "es")) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (EVar "Some")) (EVar "es"))) (EApp (EApp (EVar "entriesByIndex") (ELit (LString "other"))) (EVar "doc"))))) (EApp (EApp (EVar "tableEntries") (ELit (LString "other"))) (EVar "doc"))))))
(DTest false "tableEntries keeps document order" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "es")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString "a"))) (EApp (EVar "Some") (ELit (LString "b"))) (EApp (EVar "Some") (ELit (LString "c"))))) (EApp (EApp (EMethodRef "map") (EApp (EVar "getString") (ELit (LString "name")))) (EVar "es"))))) (EApp (EApp (EVar "tableEntries") (ELit (LString "gate"))) (EApp (EVar "load") (EVar "multi")))))
(DTest false "tableEntries entries carry unqualified keys" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "es")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString "1"))))) (EApp (EApp (EMethodRef "map") (EApp (EVar "getString") (ELit (LString "name")))) (EVar "es"))))) (EApp (EApp (EVar "tableEntries") (ELit (LString "gate"))) (EApp (EVar "load") (ELit (LString "[[gate]]\nname = \"1\""))))))
(DTest false "tableEntries is empty when there are no entries" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "es")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EMethodRef "length") (EVar "es"))))) (EApp (EApp (EVar "tableEntries") (ELit (LString "gate"))) (EApp (EVar "load") (ELit (LString "[package]\nname = \"p\""))))))
(DTest false "tableEntries does not take a longer table name for a prefix" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "es")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EMethodRef "length") (EVar "es"))))) (EApp (EApp (EVar "tableEntries") (ELit (LString "gate"))) (EApp (EVar "load") (ELit (LString "[[gate]]\nname = \"a\"\n[[gates]]\nname = \"b\""))))))
(DTest false "tableEntries refuses an index past the limit, naming the table and the index" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "too many [[gate]] entries: index 5000000 is past the limit of 100000")))) (EApp (EApp (EVar "tableEntries") (ELit (LString "gate"))) (EApp (EVar "load") (ELit (LString "[gate.5000000]\nname = \"x\""))))))
(DTest false "tableEntries refuses the first index past the limit" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "too many [[gate]] entries: index 100000 is past the limit of 100000")))) (EApp (EApp (EVar "tableEntries") (ELit (LString "gate"))) (EApp (EVar "load") (ELit (LString "[gate.100000]\nname = \"x\""))))))
(DTest false "tableEntries refuses the largest index an Int holds" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "too many [[gate]] entries: index 4611686018427387903 is past the limit of 100000")))) (EApp (EApp (EVar "tableEntries") (ELit (LString "gate"))) (EApp (EVar "load") (ELit (LString "[gate.4611686018427387903]\nname = \"x\""))))))
(DTest false "tableCount of the largest index an Int holds does not overflow" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4611686018427387903))) (EApp (EApp (EVar "tableCount") (ELit (LString "gate"))) (EApp (EVar "load") (ELit (LString "[gate.4611686018427387903]\nname = \"x\""))))))
(DTest false "tableEntry of the largest index an Int holds is present" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "TString") (ELit (LString "x")))))))) (EApp (EApp (EApp (EVar "tableEntry") (ELit (LString "gate"))) (ELit (LInt 4611686018427387903))) (EApp (EVar "load") (ELit (LString "[gate.4611686018427387903]\nname = \"x\""))))))
(DTest false "tableEntry of a negative index is None" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "tableEntry") (ELit (LString "gate"))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EVar "load") (EVar "multi")))))
(DTest false "tableEntry one past the last entry is None" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "tableEntry") (ELit (LString "gate"))) (ELit (LInt 3))) (EApp (EVar "load") (EVar "multi")))))
(DTest false "tableEntry of the last entry is present" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "c")))) (EBinOp "|>" (EApp (EApp (EApp (EVar "tableEntry") (ELit (LString "gate"))) (ELit (LInt 2))) (EApp (EVar "load") (EVar "multi"))) (EApp (EDictApp "flatMap") (EApp (EVar "getString") (ELit (LString "name")))))))
(DTest false "a key holding a no-break space is no bare key" (EApp (EApp (EVar "expectErrContains") (ELit (LString "is not a bare key"))) (EApp (EVar "parse") (ELit (LString "key  = 1\n")))))
(DTest false "a table header with a no-break space inside the brackets is refused" (EApp (EApp (EVar "expectErrContains") (ELit (LString "is not a TOML table name"))) (EApp (EVar "parse") (ELit (LString "[a ]\nk = \"v\"\n")))))
(DTest false "the one header matcher reads every spelling" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "[a]")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[a]\nk = 1"))))) (ETuple (ELit (LString "[ a ]")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[ a ]\nk = 1"))))) (ETuple (ELit (LString "[a] # c")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[a] # c\nk = 1"))))) (ETuple (ELit (LString "[[a]]")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.0.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[[a]]\nk = 1"))))) (ETuple (ELit (LString "[[ a ]]")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.0.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[[ a ]]\nk = 1"))))) (ETuple (ELit (LString "[]")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: expected '=' in: []")))) (EApp (EVar "parse") (ELit (LString "[]\nk = 1"))))) (ETuple (ELit (LString "[[]]")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "is not a TOML table name"))) (EApp (EVar "parse") (ELit (LString "[[]]\nk = 1"))))) (ETuple (ELit (LString "[[]]]")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "is not a TOML table name"))) (EApp (EVar "parse") (ELit (LString "[[]]]\nk = 1"))))) (ETuple (ELit (LString "[a]]")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "is not a TOML table name"))) (EApp (EVar "parse") (ELit (LString "[a]]\nk = 1"))))) (ETuple (ELit (LString "[[a]")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "is not a TOML table name"))) (EApp (EVar "parse") (ELit (LString "[[a]\nk = 1"))))) (ETuple (ELit (LString "[a] b")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: expected '=' in: [a] b")))) (EApp (EVar "parse") (ELit (LString "[a] b\nk = 1"))))) (ETuple (ELit (LString "[\"a\"]")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[\"a\"]\nk = 1"))))) (ETuple (ELit (LString "[a.b]")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[a.b]\nk = 1"))))) (ETuple (ELit (LString "[[a]] # c")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.0.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[[a]] # c\nk = 1"))))) (ETuple (ELit (LString " [a] ")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString " [a] \nk = 1"))))) (ETuple (ELit (LString "[ ]")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[ ]\nk = 1"))))))))
(DTest false "a key is a bare, a basic-quoted or a literal-quoted key" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "bare")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a-B_1")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "a-B_1 = 1"))))) (ETuple (ELit (LString "basic-quoted")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "stdc++")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "\"stdc++\" = 1"))))) (ETuple (ELit (LString "literal-quoted")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "m")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "'m' = 1"))))) (ETuple (ELit (LString "a quoted bare key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "m")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "\"m\" = 1"))))) (ETuple (ELit (LString "an escape decodes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a\"b\n")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "\"a\\\"b\\n\" = 1"))))) (ETuple (ELit (LString "a literal key has no escapes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a\\n")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "'a\\n' = 1"))))) (ETuple (ELit (LString "an `=` inside quotes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a=b")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "\"a=b\" = 1"))))) (ETuple (ELit (LString "a `#` inside quotes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a#b")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "\"a#b\" = 1 # c"))))) (ETuple (ELit (LString "a `#` inside a literal key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a#b")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "'a#b' = 1 # c"))))) (ETuple (ELit (LString "a quote of the other kind inside")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a'b")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "\"a'b\" = 1"))))) (ETuple (ELit (LString "spaces around the key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "m")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "  \"m\"  =  1"))))) (ETuple (ELit (LString "under a header")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "foreign-libraries.stdc++")) (EApp (EVar "TString") (ELit (LString "")))))))) (EApp (EVar "parse") (ELit (LString "[foreign-libraries]\n\"stdc++\" = \"\""))))))))
(DTest false "a key that is no TOML key is refused and says to quote it" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a plus sign")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'stdc++' is not a bare key"))) (EApp (EVar "parse") (ELit (LString "stdc++ = \"\""))))) (ETuple (ELit (LString "a space")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'a b' is not a bare key"))) (EApp (EVar "parse") (ELit (LString "a b = 1"))))) (ETuple (ELit (LString "a no-break space")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "write it in quotes"))) (EApp (EVar "parse") (ELit (LString "a b = 1"))))) (ETuple (ELit (LString "a quote in a bare key")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'json5'' is not a bare key"))) (EApp (EVar "parse") (ELit (LString "json5' = 1"))))) (ETuple (ELit (LString "text after a quoted key")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "is not a bare key"))) (EApp (EVar "parse") (ELit (LString "\"a\" b = 1"))))) (ETuple (ELit (LString "no key")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "empty key"))) (EApp (EVar "parse") (ELit (LString "= 1"))))) (ETuple (ELit (LString "no `=` at all")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "expected '=' in: a b"))) (EApp (EVar "parse") (ELit (LString "a b"))))) (ETuple (ELit (LString "no `=` after a quoted key")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "expected '=' in: \"a\""))) (EApp (EVar "parse") (ELit (LString "\"a\""))))))))
(DTest false "a quoted key may hold a dot, and its name keeps the quotes" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a basic-quoted key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "deps.\"lodash.merge\"")) (EApp (EVar "TString") (ELit (LString "^1")))))))) (EApp (EVar "parse") (ELit (LString "[deps]\n\"lodash.merge\" = \"^1\""))))) (ETuple (ELit (LString "a literal-quoted key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "\"a.b\"")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "'a.b' = 1"))))) (ETuple (ELit (LString "an escaped dot")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "\"a.b\"")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "\"a\\u002eb\" = 1"))))) (ETuple (ELit (LString "a header segment")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "deps.\"lodash.merge\".version")) (EApp (EVar "TString") (ELit (LString "^1")))))))) (EApp (EVar "parse") (ELit (LString "[deps.\"lodash.merge\"]\nversion = \"^1\""))))) (ETuple (ELit (LString "an array-of-tables segment")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "deps.\"a.b\".0.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[[deps.'a.b']]\nk = 1"))))) (ETuple (ELit (LString "a key holding a quote and a backslash")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "\"a\\\"\\\\.b\"")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "'a\"\\.b' = 1"))))) (ETuple (ELit (LString "a key that starts with a quote is quoted, so no segment is mistaken for one")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "\"\\\"x\"")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "'\"x' = 1"))))) (ETuple (ELit (LString "a key with a quote inside and no dot is as it was")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a\"b")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "'a\"b' = 1"))))) (ETuple (ELit (LString "two segments are not one quoted segment")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "\"\\\"x\".y\"")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "['\"x']\n'y\"' = 1"))))) (ETuple (ELit (LString "and one quoted segment is not two")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "\"x.y\"")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "'x.y' = 1"))))) (ETuple (ELit (LString "a lookup by the quoted name")) (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "doc")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString "^1"))) (EVar "None"))) (EListLit (EApp (EApp (EVar "getString") (ELit (LString "deps.\"lodash.merge\""))) (EVar "doc")) (EApp (EApp (EVar "getString") (ELit (LString "deps.lodash.merge"))) (EVar "doc")))))) (EApp (EVar "parse") (ELit (LString "[deps]\n\"lodash.merge\" = \"^1\""))))))))
(DTest false "a quoted key holding a dot is not a dotted table path" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "key beside a table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "deps.\"lodash.merge\"")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "deps.lodash.merge")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "[deps]\n\"lodash.merge\" = 1\n[deps.lodash]\nmerge = 2"))))) (ETuple (ELit (LString "key and table of the same text")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "\"a.b\"")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a.b.k")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "\"a.b\" = 1\n[a.b]\nk = 2"))))) (ETuple (ELit (LString "a key that would be an array entry's field")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "\"gate.0.name\"")) (EApp (EVar "TString") (ELit (LString "x")))))))) (EApp (EVar "parse") (ELit (LString "\"gate.0.name\" = \"x\""))))) (ETuple (ELit (LString "so it is no array-of-tables entry")) (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "doc")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EApp (EVar "tableCount") (ELit (LString "gate"))) (EVar "doc"))))) (EApp (EVar "parse") (ELit (LString "\"gate.0.name\" = \"x\""))))) (ETuple (ELit (LString "a segment of a table inside an array of tables is still found")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table 'a.\"b.c\"' is opened twice"))) (EApp (EVar "parse") (ELit (LString "[a.\"b.c\"]\n[a.\"b.c\"]"))))) (ETuple (ELit (LString "a table written twice under a dotted segment")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "in one element of `[[a]]`"))) (EApp (EVar "parse") (ELit (LString "[[a]]\n[a.\"b.c\"]\n[a.\"b.c\"]"))))) (ETuple (ELit (LString "a key and a table of the same quoted name")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "'\"a.b\"' is written as a key"))) (EApp (EVar "parse") (ELit (LString "\"a.b\" = 1\n[\"a.b\"]"))))) (ETuple (ELit (LString "a key and a table below it")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "is written as a key"))) (EApp (EVar "parse") (ELit (LString "\"a.b\" = 1\n[\"a.b\".c]"))))))))
(DTest false "a key that is empty or dotted is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "empty")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "empty key"))) (EApp (EVar "parse") (ELit (LString "\"\" = 1"))))) (ETuple (ELit (LString "a dotted bare key")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "dotted key 'a.b'"))) (EApp (EVar "parse") (ELit (LString "a.b = 1"))))) (ETuple (ELit (LString "a quoted segment, dotted")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "dotted key '\"a\".b'"))) (EApp (EVar "parse") (ELit (LString "\"a\".b = 1"))))) (ETuple (ELit (LString "a spaced dotted key")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "dotted key 'a . b'"))) (EApp (EVar "parse") (ELit (LString "a . b = 1"))))))))
(DTest false "a quoted key that does not decode is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "unknown escape")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "unknown escape '\\q'"))) (EApp (EVar "parse") (ELit (LString "\"a\\qb\" = 1"))))) (ETuple (ELit (LString "unterminated")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "unterminated string"))) (EApp (EVar "parse") (ELit (LString "\"a = 1"))))) (ETuple (ELit (LString "unterminated literal")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "unterminated string"))) (EApp (EVar "parse") (ELit (LString "'a = 1"))))) (ETuple (ELit (LString "raw control")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "raw control character U+0001"))) (EApp (EVar "parse") (EBinOp "++" (EBinOp "++" (ELit (LString "\"a")) (EApp (EVar "codeStr") (ELit (LInt 1)))) (ELit (LString "\" = 1")))))))))
(DTest false "a table name is bare or quoted segments joined by a dot" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "quoted")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "target.profile")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[\"target\"]\nprofile = 1"))))) (ETuple (ELit (LString "literal")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "target.profile")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "['target']\nprofile = 1"))))) (ETuple (ELit (LString "dotted")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[a.b]\nk = 1"))))) (ETuple (ELit (LString "quoted and bare")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[ \"a\" . b ]\nk = 1"))))) (ETuple (ELit (LString "escape")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a b.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[\"a\\u0020b\"]\nk = 1"))))) (ETuple (ELit (LString "an array of tables")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b.0.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[[\"a\".b]]\nk = 1"))))) (ETuple (ELit (LString "a `#` inside quotes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a#b.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[\"a#b\"] # c\nk = 1"))))) (ETuple (ELit (LString "a `]` inside quotes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a]b.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[\"a]b\"]\nk = 1"))))))))
(DTest false "a table name that is no TOML name is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a space in a bare segment")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table name 'a b'"))) (EApp (EVar "parse") (ELit (LString "[a b]"))))) (ETuple (ELit (LString "an empty segment")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table name 'a..b'"))) (EApp (EVar "parse") (ELit (LString "[a..b]"))))) (ETuple (ELit (LString "a leading dot")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table name '.a'"))) (EApp (EVar "parse") (ELit (LString "[.a]"))))) (ETuple (ELit (LString "a trailing dot")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table name 'a.'"))) (EApp (EVar "parse") (ELit (LString "[a.]"))))) (ETuple (ELit (LString "an empty quoted segment")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table name '\"\"'"))) (EApp (EVar "parse") (ELit (LString "[\"\"]"))))) (ETuple (ELit (LString "a plus sign")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "is not a TOML table name"))) (EApp (EVar "parse") (ELit (LString "[a+b]"))))) (ETuple (ELit (LString "an unterminated quote")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "unterminated string"))) (EApp (EVar "parse") (ELit (LString "[\"a]"))))))))
(DTest false "a table name that ends in a dot is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "[a.]")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table name 'a.'"))) (EApp (EVar "parse") (ELit (LString "[a.]\nk = 1"))))) (ETuple (ELit (LString "[[a.]]")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table name 'a.'"))) (EApp (EVar "parse") (ELit (LString "[[a.]]\nk = 1"))))) (ETuple (ELit (LString "[a . ]")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table name 'a .'"))) (EApp (EVar "parse") (ELit (LString "[a . ]\nk = 1"))))) (ETuple (ELit (LString "[\"a\".]")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table name '\"a\".'"))) (EApp (EVar "parse") (ELit (LString "[\"a\".]\nk = 1"))))))))
(DTypeSig false "codeStr" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "codeStr" ((PVar "n")) (EMatch (EApp (EVar "charFromCode") (EVar "n")) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "charToStr") (EVar "c"))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "str" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Toml"))))
(DFunDef false "str" ((PVar "v")) (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "k")) (EApp (EVar "TString") (EVar "v")))))))
(DTest false "each TOML escape decodes" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "\\b")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (EApp (EVar "codeStr") (ELit (LInt 8))))) (EApp (EVar "parse") (ELit (LString "k = \"\\b\""))))) (ETuple (ELit (LString "\\t")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (EApp (EVar "codeStr") (ELit (LInt 9))))) (EApp (EVar "parse") (ELit (LString "k = \"\\t\""))))) (ETuple (ELit (LString "\\n")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (EApp (EVar "codeStr") (ELit (LInt 10))))) (EApp (EVar "parse") (ELit (LString "k = \"\\n\""))))) (ETuple (ELit (LString "\\f")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (EApp (EVar "codeStr") (ELit (LInt 12))))) (EApp (EVar "parse") (ELit (LString "k = \"\\f\""))))) (ETuple (ELit (LString "\\r")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (EApp (EVar "codeStr") (ELit (LInt 13))))) (EApp (EVar "parse") (ELit (LString "k = \"\\r\""))))) (ETuple (ELit (LString "\\\"")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (ELit (LString "\"")))) (EApp (EVar "parse") (ELit (LString "k = \"\\\"\""))))) (ETuple (ELit (LString "\\\\")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (ELit (LString "\\")))) (EApp (EVar "parse") (ELit (LString "k = \"\\\\\""))))) (ETuple (ELit (LString "\\u00e9")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (ELit (LString "é")))) (EApp (EVar "parse") (ELit (LString "k = \"\\u00e9\""))))) (ETuple (ELit (LString "\\u00E9")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (ELit (LString "é")))) (EApp (EVar "parse") (ELit (LString "k = \"\\u00E9\""))))) (ETuple (ELit (LString "\\U0001F600")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (EApp (EVar "codeStr") (ELit (LInt 128512))))) (EApp (EVar "parse") (ELit (LString "k = \"\\U0001F600\""))))) (ETuple (ELit (LString "mixed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (ELit (LString "a\nb\"c")))) (EApp (EVar "parse") (ELit (LString "k = \"a\\nb\\\"c\""))))) (ETuple (ELit (LString "a raw tab")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (EApp (EVar "codeStr") (ELit (LInt 9))))) (EApp (EVar "parse") (EBinOp "++" (EBinOp "++" (ELit (LString "k = \"")) (EApp (EVar "codeStr") (ELit (LInt 9)))) (ELit (LString "\"")))))))))
(DTest false "an invalid string is an Err naming the key and the character" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "unknown escape")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': unknown escape '\\q'"))) (EApp (EVar "parse") (ELit (LString "k = \"a\\qb\""))))) (ETuple (ELit (LString "surrogate")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': U+d800 is not a Unicode scalar value"))) (EApp (EVar "parse") (ELit (LString "k = \"\\uD800\""))))) (ETuple (ELit (LString "past U+10FFFF")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "U+110000 is not a Unicode scalar value"))) (EApp (EVar "parse") (ELit (LString "k = \"\\U00110000\""))))) (ETuple (ELit (LString "short \\u")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': \\u needs 4 hex digits"))) (EApp (EVar "parse") (ELit (LString "k = \"\\u12\""))))) (ETuple (ELit (LString "short \\U")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': \\U needs 8 hex digits"))) (EApp (EVar "parse") (ELit (LString "k = \"\\U0001F60\""))))) (ETuple (ELit (LString "raw LF")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': unterminated string"))) (EApp (EVar "parse") (EBinOp "++" (EBinOp "++" (ELit (LString "k = \"a")) (EApp (EVar "codeStr") (ELit (LInt 10)))) (ELit (LString "b\"")))))) (ETuple (ELit (LString "missing closing quote")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': unterminated string (a string must close on the same line"))) (EApp (EVar "parse") (ELit (LString "k = \"abc"))))) (ETuple (ELit (LString "escape of a control character")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': unknown escape U+0001"))) (EApp (EVar "parse") (EBinOp "++" (EBinOp "++" (ELit (LString "k = \"a\\")) (EApp (EVar "codeStr") (ELit (LInt 1)))) (ELit (LString "b\"")))))) (ETuple (ELit (LString "raw U+0001")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': raw control character U+0001"))) (EApp (EVar "parse") (EBinOp "++" (EBinOp "++" (ELit (LString "k = \"")) (EApp (EVar "codeStr") (ELit (LInt 1)))) (ELit (LString "\"")))))) (ETuple (ELit (LString "raw DEL")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': raw control character U+007f"))) (EApp (EVar "parse") (EBinOp "++" (EBinOp "++" (ELit (LString "k = \"")) (EApp (EVar "codeStr") (ELit (LInt 127)))) (ELit (LString "\"")))))) (ETuple (ELit (LString "in an array")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'xs': unknown escape '\\q'"))) (EApp (EVar "parse") (ELit (LString "xs = [\"ok\", \"\\q\"]"))))))))
(DTest false "a string that ends in a backslash is unterminated" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a value")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k': unterminated string"))) (EApp (EVar "parse") (ELit (LString "k = \"a\\"))))) (ETuple (ELit (LString "an array item")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'xs': unterminated string"))) (EApp (EVar "parse") (ELit (LString "xs = [\"a\\"))))) (ETuple (ELit (LString "a quoted key")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(quoted key)': unterminated string"))) (EApp (EVar "parse") (ELit (LString "\"a\\"))))))))
(DTest false "an escaped quote does not end a string or start a comment" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "quote then hash")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (ELit (LString "a\"#b")))) (EApp (EVar "parse") (ELit (LString "k = \"a\\\"#b\" # c"))))) (ETuple (ELit (LString "escaped backslash closes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "str") (ELit (LString "a\\")))) (EApp (EVar "parse") (ELit (LString "k = \"a\\\\\" # c"))))) (ETuple (ELit (LString "backslash outside a string is not special")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "k = 1 # \\"))))))))
(DTest false "an array of strings with escapes parses" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "xs")) (EApp (EVar "TArray") (EListLit (ELit (LString "a\"b")) (ELit (LString "c\\d")) (ELit (LString "e\nf"))))))))) (EApp (EVar "parse") (ELit (LString "xs = [\"a\\\"b\", \"c\\\\d\", \"e\\nf\"] # note")))))
(DTest false "display spells escapes the way parse reads them" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "quote and backslash")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\"a\\\"\\\\\""))) (EApp (EMethodRef "display") (EApp (EVar "TString") (ELit (LString "a\"\\")))))) (ETuple (ELit (LString "newline")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\"\\n\""))) (EApp (EMethodRef "display") (EApp (EVar "TString") (ELit (LString "\n")))))) (ETuple (ELit (LString "control")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\"\\u0001\""))) (EApp (EMethodRef "display") (EApp (EVar "TString") (EApp (EVar "codeStr") (ELit (LInt 1))))))) (ETuple (ELit (LString "array")) (EApp (EApp (EVar "expectEqual") (ELit (LString "[\"x\\\"y\", \"z\"]"))) (EApp (EMethodRef "display") (EApp (EVar "TArray") (EListLit (ELit (LString "x\"y")) (ELit (LString "z"))))))))))
(DTypeSig false "stringOfCodes" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "stringOfCodes" ((PVar "ns")) (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EVar "codeStr") (EApp (EApp (EVar "floorMod") (EVar "n")) (ELit (LInt 300)))))) (EVar "ns"))))
(DProp false "parse reads back what display writes for a string" ((pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "stringOfCodes") (EVar "ns"))) (DoExpr (EBinOp "==" (EApp (EVar "parse") (EBinOp "++" (ELit (LString "k = ")) (EApp (EMethodRef "display") (EApp (EVar "TString") (EVar "s"))))) (EApp (EVar "str") (EVar "s"))))))
(DProp false "parse reads back what display writes for an array of strings" ((pp "ns" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ms" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "xs") (EListLit (EApp (EVar "stringOfCodes") (EVar "ns")) (EApp (EVar "stringOfCodes") (EVar "ms")))) (DoExpr (EBinOp "==" (EApp (EVar "parse") (EBinOp "++" (ELit (LString "xs = ")) (EApp (EMethodRef "display") (EApp (EVar "TArray") (EVar "xs"))))) (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "xs")) (EApp (EVar "TArray") (EVar "xs"))))))))))
(DTest false "a key defined twice in one table is refused, by its qualified name" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "at the top")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'a' is defined twice"))) (EApp (EVar "parse") (ELit (LString "a = 1\na = 2"))))) (ETuple (ELit (LString "in a table")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'package.name' is defined twice"))) (EApp (EVar "parse") (ELit (LString "[package]\nname = \"a\"\nversion = \"1\"\nname = \"b\""))))) (ETuple (ELit (LString "in an element of an array of tables")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'gate.1.name' is defined twice"))) (EApp (EVar "parse") (ELit (LString "[[gate]]\nname = \"a\"\n[[gate]]\nname = \"b\"\nname = \"c\""))))) (ETuple (ELit (LString "under two spellings of one key")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'a' is defined twice"))) (EApp (EVar "parse") (ELit (LString "a = 1\n\"a\" = 2"))))) (ETuple (ELit (LString "with the same value")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'a' is defined twice"))) (EApp (EVar "parse") (ELit (LString "a = 1\na = 1"))))))))
(DTest false "the same key in two tables, and in two elements, is two keys" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "two tables")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.name")) (EApp (EVar "TString") (ELit (LString "x")))) (ETuple (ELit (LString "b.name")) (EApp (EVar "TString") (ELit (LString "y")))))))) (EApp (EVar "parse") (ELit (LString "[a]\nname = \"x\"\n[b]\nname = \"y\""))))) (ETuple (ELit (LString "two elements")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "t.0.k")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "t.1.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[[t]]\nk = 1\n[[t]]\nk = 1"))))) (ETuple (ELit (LString "a table and the top level")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "k")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a.k")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "k = 1\n[a]\nk = 2"))))))))
(DTest false "a name written both as a key and as a table is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a key, then its table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: 'a' is written as a key on line 1 and as the table `a` on line 2; a TOML document gives a name one meaning")))) (EApp (EVar "parse") (ELit (LString "a = \"x\"\n[a]\ny = 1"))))) (ETuple (ELit (LString "a key, then a table inside it")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "'a' is written as a key on line 1 and as the table `a.b.c` on line 3"))) (EApp (EVar "parse") (ELit (LString "a = 1\n\n[a.b.c]\ny = 1"))))) (ETuple (ELit (LString "a table, then the key in its parent")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 4: 'x.a' is written as a key on line 4 and as the table `x.a` on line 1"))) (EApp (EVar "parse") (ELit (LString "[x.a]\nk = 1\n[x]\na = 2"))))) (ETuple (ELit (LString "a key and an array of tables")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "'gate' is written as a key on line 1 and as the table `gate` on line 2"))) (EApp (EVar "parse") (ELit (LString "gate = 1\n[[gate]]\nname = \"a\""))))) (ETuple (ELit (LString "a key that only starts like a table's name is no clash")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "ab")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a.k")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "ab = 1\n[a]\nk = 2"))))))))
(DTest false "a scalar that is not read says which form it has" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "an integer one past the largest")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "an integer outside -4611686018427387904 to 4611686018427387903 is not read"))) (EApp (EVar "parse") (ELit (LString "n = 4611686018427387904"))))) (ETuple (ELit (LString "a negative integer one past the smallest")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "an integer outside"))) (EApp (EVar "parse") (ELit (LString "n = -4611686018427387905"))))) (ETuple (ELit (LString "the largest integer is read")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "n")) (EApp (EVar "TInt") (ELit (LInt 4611686018427387903)))))))) (EApp (EVar "parse") (ELit (LString "n = 4611686018427387903"))))) (ETuple (ELit (LString "an integer with a digit separator")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(an integer with `_` between its digits is not read"))) (EApp (EVar "parse") (ELit (LString "n = 1_000"))))) (ETuple (ELit (LString "a hexadecimal integer")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(a hexadecimal, octal or binary integer is not read"))) (EApp (EVar "parse") (ELit (LString "n = 0x10"))))) (ETuple (ELit (LString "a literal string")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(a literal string is not read"))) (EApp (EVar "parse") (ELit (LString "k = 'C:\\dir'"))))) (ETuple (ELit (LString "a multi-line string")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(a multi-line string is not read"))) (EApp (EVar "parse") (ELit (LString "k = \"\"\"\nline\n\"\"\""))))) (ETuple (ELit (LString "an array over two lines")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 1: array for key 'm' is not closed on its line; an array written over more than one line is not read"))) (EApp (EVar "parse") (ELit (LString "m = [\n  \"a\",\n]"))))) (ETuple (ELit (LString "a float")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(a float is not read"))) (EApp (EVar "parse") (ELit (LString "x = 6.02e+23"))))) (ETuple (ELit (LString "a float word")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(a float is not read"))) (EApp (EVar "parse") (ELit (LString "x = -inf"))))) (ETuple (ELit (LString "a date")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(a date or a time is not read"))) (EApp (EVar "parse") (ELit (LString "d = 1979-05-27"))))) (ETuple (ELit (LString "a time")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(a date or a time is not read"))) (EApp (EVar "parse") (ELit (LString "t = 07:32:00"))))) (ETuple (ELit (LString "a bare word keeps the list of what is read")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "(expected a quoted string, a string array, an integer, or true/false)"))) (EApp (EVar "parse") (ELit (LString "k = vendor"))))) (ETuple (ELit (LString "an array of integers")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "array for key 'p' holds an item that is not a quoted string (it starts with '1')"))) (EApp (EVar "parse") (ELit (LString "p = [1, 2]"))))))))
(DTest false "a table opened twice is refused and names the array-of-tables form" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "with different keys")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 5: table 'task' is opened twice (first on line 1) (`[task]`)"))) (EApp (EVar "parse") (ELit (LString "[task]\na = 1\n[other]\nb = 2\n[task]\nc = 3"))))) (ETuple (ELit (LString "the way out")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "an array of tables is written `[[task]]`"))) (EApp (EVar "parse") (ELit (LString "[task]\n[task]"))))) (ETuple (ELit (LString "a dotted name")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table 'task.build' is opened twice"))) (EApp (EVar "parse") (ELit (LString "[task.build]\na = 1\n[task.build]\nb = 2"))))) (ETuple (ELit (LString "under two spellings")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "table 'a' is opened twice"))) (EApp (EVar "parse") (ELit (LString "[a]\n[\"a\"]"))))))))
(DTest false "a table and its sub-table are two tables" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b.k")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a.k")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "[a.b]\nk = 1\n[a]\nk = 2")))))
(DTest false "the top-level table may be opened again" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "k")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a.k")) (EApp (EVar "TInt") (ELit (LInt 2)))) (ETuple (ELit (LString "j")) (EApp (EVar "TInt") (ELit (LInt 3)))))))) (EApp (EVar "parse") (ELit (LString "k = 1\n[a]\nk = 2\n[ ]\nj = 3")))))
(DTest false "a key repeated across two openings of the top-level table is refused" (EApp (EApp (EVar "expectErrContains") (ELit (LString "key 'k' is defined twice"))) (EApp (EVar "parse") (ELit (LString "k = 1\n[a]\n[ ]\nk = 3")))))
(DTest false "one name is a table or an array of tables, not both" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "table first")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 3: 'a' is opened both as a table (`[a]`) and as an array of tables (`[[a]]`) (first on line 1)"))) (EApp (EVar "parse") (ELit (LString "[a]\nk = 1\n[[a]]\nk = 2"))))) (ETuple (ELit (LString "array first")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 3: 'a' is opened both as a table (`[a]`) and as an array of tables (`[[a]]`) (first on line 1)"))) (EApp (EVar "parse") (ELit (LString "[[a]]\nk = 1\n[a]\nj = 2"))))))))
(DTest false "a table under an array of tables belongs to its last element" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "one element")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "s.0.name")) (EApp (EVar "TString") (ELit (LString "a")))) (ETuple (ELit (LString "s.0.t.q")) (EApp (EVar "TBool") (EVar "True"))))))) (EApp (EVar "parse") (ELit (LString "[[s]]\nname = \"a\"\n[s.t]\nq = true"))))) (ETuple (ELit (LString "the same table under each element")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "gate.0.env.k")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "gate.1.env.k")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "[[gate]]\n[gate.env]\nk = 1\n[[gate]]\n[gate.env]\nk = 2"))))) (ETuple (ELit (LString "an array of tables inside an element")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.0.b.0.k")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a.0.b.1.k")) (EApp (EVar "TInt") (ELit (LInt 2)))) (ETuple (ELit (LString "a.1.b.0.k")) (EApp (EVar "TInt") (ELit (LInt 3)))))))) (EApp (EVar "parse") (ELit (LString "[[a]]\n[[a.b]]\nk = 1\n[[a.b]]\nk = 2\n[[a]]\n[[a.b]]\nk = 3"))))) (ETuple (ELit (LString "the table names")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "s.0")) (ELit (LString "s.0.t")) (ELit (LString "s.1")) (ELit (LString "s.1.t"))))) (EApp (EVar "tableNames") (ELit (LString "[[s]]\n[s.t]\n[[s]]\n[s.t]"))))) (ETuple (ELit (LString "a table opened twice in one element")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 3: table 'gate.0.env' is opened twice in one element of `[[gate]]` (first on line 2)"))) (EApp (EVar "parse") (ELit (LString "[[gate]]\n[gate.env]\n[gate.env]"))))))))
(DTest false "parseKeepingRepeats reads what parse refuses, in the order written" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parseKeepingRepeats") (ELit (LString "a = 1\na = 2"))))) (ETuple (ELit (LString "a table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "t.a")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "t.b")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parseKeepingRepeats") (ELit (LString "[t]\na = 1\n[t]\nb = 2"))))) (ETuple (ELit (LString "a lookup answers with the first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "x"))))) (EApp (EApp (EMethodRef "map") (EApp (EVar "getString") (ELit (LString "k")))) (EApp (EVar "parseKeepingRepeats") (ELit (LString "k = \"x\"\nk = \"y\"")))))))))
(DProp false "parse and parseKeepingRepeats agree on a document that repeats nothing" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "keys") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "k")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))) (ERangeList (ELit (LInt 0)) (EApp (EApp (EVar "floorMod") (EVar "n")) (ELit (LInt 40))) false))) (DoLet false false (PVar "text") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "$sec$s") (ELit (LString "\n"))))) (EVar "keys")))) (DoExpr (EBinOp "==" (EApp (EVar "parse") (EVar "text")) (EApp (EVar "parseKeepingRepeats") (EVar "text"))))))
(DTest false "an error names the line it is about, counting blank and comment lines" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "the first line")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: expected '=' in: bad")))) (EApp (EVar "parse") (ELit (LString "bad"))))) (ETuple (ELit (LString "after blank lines")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 4: expected '=' in: bad")))) (EApp (EVar "parse") (ELit (LString "\n\n\nbad"))))) (ETuple (ELit (LString "after comment lines and a trailing comment")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 4: expected '=' in: bad")))) (EApp (EVar "parse") (ELit (LString "# one\na = 1 # two\n  # three\nbad"))))) (ETuple (ELit (LString "after a header")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: expected '=' in: bad")))) (EApp (EVar "parse") (ELit (LString "[a]\nbad"))))) (ETuple (ELit (LString "after an array-of-tables header")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 4: expected '=' in: bad")))) (EApp (EVar "parse") (ELit (LString "[[a]]\nk = 1\n[[a]]\nbad"))))) (ETuple (ELit (LString "a header that is no table name")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 3: table name 'a b'"))) (EApp (EVar "parse") (ELit (LString "k = 1\n\n[a b]"))))) (ETuple (ELit (LString "a value that cannot be read")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 2: unsupported value for key 'k': x"))) (EApp (EVar "parse") (ELit (LString "[t]\nk = x"))))) (ETuple (ELit (LString "a last line with no newline")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 3: trailing content after value for key 'k': y")))) (EApp (EVar "parse") (ELit (LString "a = 1\nb = 2\nk = \"v\" y"))))) (ETuple (ELit (LString "a last line with a newline")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 3: trailing content after value for key 'k': y")))) (EApp (EVar "parse") (ELit (LString "a = 1\nb = 2\nk = \"v\" y\n"))))) (ETuple (ELit (LString "the first bad line of several")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 2: "))) (EApp (EVar "parse") (ELit (LString "a = 1\nb\nc"))))))))
(DTest false "parseKeepingRepeats prefixes its errors with the line too" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a bad line")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 3: expected '=' in: bad")))) (EApp (EVar "parseKeepingRepeats") (ELit (LString "a = 1\n\nbad"))))) (ETuple (ELit (LString "a repeat is not an error")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parseKeepingRepeats") (ELit (LString "a = 1\na = 2"))))))))
(DTest false "a repeat is reported at its second definition and names the first" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 7: key 'port' is defined twice (first on line 3); a TOML document defines a key once")))) (EApp (EVar "parse") (ELit (LString "# c\n\nport = 80\nhost = \"h\"\n\n# d\nport = 8080\n"))))) (ETuple (ELit (LString "a key in a table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 4: key 'package.name' is defined twice (first on line 2); a TOML document defines a key once")))) (EApp (EVar "parse") (ELit (LString "[package]\nname = \"a\"\n\nname = \"b\""))))) (ETuple (ELit (LString "a table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 9: table 'task.build' is opened twice (first on line 2) (`[task.build]`); a TOML document opens a table once, and an array of tables is written `[[task.build]]`")))) (EApp (EVar "parse") (ELit (LString "# t\n[task.build]\na = 1\n\n[other]\nb = 2\n\n# again\n[task.build]\nc = 3"))))) (ETuple (ELit (LString "a table opened twice in one element of an array of tables")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 4: table 'gate.0.env' is opened twice in one element of `[[gate]]` (first on line 2); an element opens each of its tables once")))) (EApp (EVar "parse") (ELit (LString "[[gate]]\n[gate.env]\nk = 1\n[gate.env]\nk = 2"))))) (ETuple (ELit (LString "a table, then an array of tables")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 4: 'a' is opened both as a table (`[a]`) and as an array of tables (`[[a]]`) (first on line 2); a TOML document uses one form for a name")))) (EApp (EVar "parse") (ELit (LString "# t\n[a]\nk = 1\n[[a]]\nk = 2"))))) (ETuple (ELit (LString "an array of tables, then a table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 6: 'a' is opened both as a table (`[a]`) and as an array of tables (`[[a]]`) (first on line 1); a TOML document uses one form for a name")))) (EApp (EVar "parse") (ELit (LString "[[a]]\nk = 1\n[[a]]\nk = 2\n\n[a]\nj = 2"))))) (ETuple (ELit (LString "an array of tables opened a third time keeps its first line")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 7: 'a' is opened both as a table (`[a]`) and as an array of tables (`[[a]]`) (first on line 1); a TOML document uses one form for a name")))) (EApp (EVar "parse") (ELit (LString "[[a]]\n[[a]]\n[[a]]\n[[b]]\n\n\n[a]"))))))))
(DTest false "the same key in two elements of an array of tables is not a repeat" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "t.0.k")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "t.1.k")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[[t]]\nk = 1\n\n[[t]]\nk = 1")))))
(DTypeSig false "goodLines" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "goodLines" ((PVar "n")) (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "k")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "\n"))))) (ERangeList (ELit (LInt 0)) (EVar "n") false))))
(DProp false "a bad line after n good lines is reported as line n + 1" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "floorMod") (EVar "n")) (ELit (LInt 60)))) (DoExpr (EBinOp "==" (EApp (EVar "parse") (EBinOp "++" (EApp (EVar "goodLines") (EVar "k")) (ELit (LString "bad line")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "k") (ELit (LInt 1))))) (ELit (LString ": expected '=' in: bad line"))))))))
(DTypeSig false "closedMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "closedMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "inline table '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is not closed: it ends with '}' on the line it starts (TOML 1.0 allows no newline inside the braces)"))))
(DTypeSig false "oneMeaning" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "oneMeaning" ((PVar "key") (PVar "table")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "' is written as a key on line 1 and as the table `"))) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "` on line 2; a TOML document gives a name one meaning"))))
(DTypeSig false "caseStr" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "caseStr" ((PVar "i") (PVar "key") (PVar "doc")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "getString") (EVar "key"))) (EApp (EApp (EApp (EVar "tableEntry") (ELit (LString "case"))) (EVar "i")) (EVar "doc"))))
(DTest false "an inline table under a section qualifies its members under the key" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "package.env.LANG")) (EApp (EVar "TString") (ELit (LString "C")))) (ETuple (ELit (LString "package.env.n")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "package.env.ok")) (EApp (EVar "TBool") (EVar "True"))) (ETuple (ELit (LString "package.env.ps")) (EApp (EVar "TArray") (EListLit (ELit (LString "p")) (ELit (LString "q"))))) (ETuple (ELit (LString "package.name")) (EApp (EVar "TString") (ELit (LString "x")))))))) (EApp (EVar "parse") (ELit (LString "[package]\nenv = { LANG = \"C\", n = 1, ok = true, ps = [\"p\", \"q\"] }\nname = \"x\"")))))
(DTest false "an inline table at the top level has no section prefix" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "env.LANG")) (EApp (EVar "TString") (ELit (LString "C")))))))) (EApp (EVar "parse") (ELit (LString "env = { LANG = \"C\" }")))))
(DTest false "an inline table under the i-th array-of-tables entry" (EBlock (DoLet false false (PVar "src") (ELit (LString "[[case]]\nname = \"a\"\nenv = { LANG = \"C\" }\n[[case]]\nname = \"b\"\nenv = { LANG = \"D\", X = \"1\" }"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "case.0.name")) (EApp (EVar "TString") (ELit (LString "a")))) (ETuple (ELit (LString "case.0.env.LANG")) (EApp (EVar "TString") (ELit (LString "C")))) (ETuple (ELit (LString "case.1.name")) (EApp (EVar "TString") (ELit (LString "b")))) (ETuple (ELit (LString "case.1.env.LANG")) (EApp (EVar "TString") (ELit (LString "D")))) (ETuple (ELit (LString "case.1.env.X")) (EApp (EVar "TString") (ELit (LString "1")))))))) (EApp (EVar "parse") (EVar "src"))))))
(DTest false "tableEntry sees an inline table's members under the entry" (EBlock (DoLet false false (PVar "src") (ELit (LString "[[case]]\nenv = { LANG = \"C\" }\n[[case]]\nenv = { X = \"1\" }"))) (DoExpr (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "doc")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString "C"))) (EVar "None") (EVar "None") (EApp (EVar "Some") (ELit (LString "1"))))) (EListLit (EApp (EApp (EApp (EVar "caseStr") (ELit (LInt 0))) (ELit (LString "env.LANG"))) (EVar "doc")) (EApp (EApp (EApp (EVar "caseStr") (ELit (LInt 0))) (ELit (LString "env.X"))) (EVar "doc")) (EApp (EApp (EApp (EVar "caseStr") (ELit (LInt 1))) (ELit (LString "env.LANG"))) (EVar "doc")) (EApp (EApp (EApp (EVar "caseStr") (ELit (LInt 1))) (ELit (LString "env.X"))) (EVar "doc")))))) (EApp (EVar "parse") (EVar "src"))))))
(DTest false "inline tables nest" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "two deep")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b.c")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "a = { b = { c = 1 } }"))))) (ETuple (ELit (LString "beside a sibling and under a section")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "s.a.b.c")) (EApp (EVar "TBool") (EVar "False"))) (ETuple (ELit (LString "s.a.d")) (EApp (EVar "TString") (ELit (LString "e")))))))) (EApp (EVar "parse") (ELit (LString "[s]\na = { b = { c = false }, d = \"e\" }"))))) (ETuple (ELit (LString "an empty table inside a table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.n")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "a = { e = {}, n = 2 }"))))))))
(DTest false "the spaces around an inline table's parts are free" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "none at all")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "a={b=1}"))))) (ETuple (ELit (LString "many, and tabs")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a.c")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "a =  {\tb  =  1 ,c=2\t}  "))))))))
(DTest false "a string in an inline table may hold a comma, a brace and a hash" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b")) (EApp (EVar "TString") (ELit (LString "x, y} # z")))) (ETuple (ELit (LString "a.c")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "a = { b = \"x, y} # z\", c = 1 } # a comment")))))
(DTest false "an array in an inline table may hold commas and closing brackets" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b")) (EApp (EVar "TArray") (EListLit (ELit (LString "x,")) (ELit (LString "]")) (ELit (LString "}"))))) (ETuple (ELit (LString "a.c")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "a = { b = [\"x,\", \"]\", \"}\"], c = 1 }")))))
(DTest false "an inline table's keys are bare, basic-quoted or literal-quoted" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a quoted member holding a dot is quoted in the name")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "s.env.\"a.b\"")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "s.env.\"c.d\"")) (EApp (EVar "TInt") (ELit (LInt 2)))) (ETuple (ELit (LString "s.env.ef")) (EApp (EVar "TInt") (ELit (LInt 3)))))))) (EApp (EVar "parse") (ELit (LString "[s]\nenv = { \"a.b\" = 1, 'c.d' = 2, \"e\\u0066\" = 3 }"))))) (ETuple (ELit (LString "a quoted key holding a dot names the table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "s.\"x.y\".a")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[s]\n\"x.y\" = { a = 1 }"))))) (ETuple (ELit (LString "a nested quoted key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.\"b.c\".d")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "a = { \"b.c\" = { d = 1 } }"))))))))
(DTest false "an empty inline table defines its key's table and adds no values" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "alone")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit)))) (EApp (EVar "parse") (ELit (LString "env = {}"))))) (ETuple (ELit (LString "with a space")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit)))) (EApp (EVar "parse") (ELit (LString "env = { }"))))) (ETuple (ELit (LString "beside the keys around it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "s.a")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "s.b")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "[s]\na = 1\nenv = {}\nb = 2"))))) (ETuple (ELit (LString "no lookup finds it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "getString") (ELit (LString "s.env")))) (EApp (EVar "parse") (ELit (LString "[s]\nenv = {}")))))))))
(DTest false "an inline table is closed: a header or another definition of its name is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a header after it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 2: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "oneMeaning") (ELit (LString "env"))) (ELit (LString "env"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "env = { LANG = \"C\" }\n[env]\nX = \"1\""))))) (ETuple (ELit (LString "a header after an empty one")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 2: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "oneMeaning") (ELit (LString "env"))) (ELit (LString "env"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "env = {}\n[env]"))))) (ETuple (ELit (LString "a sub-table header after it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 3: 's.env' is written as a key on line 2 and as the table `s.env.sub` on line 3; a TOML document gives a name one meaning")))) (EApp (EVar "parse") (ELit (LString "[s]\nenv = { a = 1 }\n[s.env.sub]"))))) (ETuple (ELit (LString "a nested table is closed too")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 2: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "oneMeaning") (ELit (LString "a"))) (ELit (LString "a.b"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "a = { b = { c = 1 } }\n[a.b]"))))) (ETuple (ELit (LString "an array-of-tables header after it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 2: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "oneMeaning") (ELit (LString "env"))) (ELit (LString "env"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "env = {}\n[[env]]"))))) (ETuple (ELit (LString "the same key as an inline table twice")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: key 'env' is defined twice (first on line 1); a TOML document defines a key once")))) (EApp (EVar "parse") (ELit (LString "env = { a = 1 }\nenv = { b = 2 }"))))) (ETuple (ELit (LString "an inline table after a plain key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: key 'env' is defined twice (first on line 1); a TOML document defines a key once")))) (EApp (EVar "parse") (ELit (LString "env = 1\nenv = {}"))))) (ETuple (ELit (LString "a plain key after an inline table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: key 'env' is defined twice (first on line 1); a TOML document defines a key once")))) (EApp (EVar "parse") (ELit (LString "env = {}\nenv = 1"))))) (ETuple (ELit (LString "a table of the same name under another section is another name")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.env.x")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "b.env.x")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[a]\nenv = { x = 1 }\n[b]\nenv = { x = 1 }"))))))))
(DTest false "a member defined twice in one inline table is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a repeated key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: key 's.env.a' is defined twice on this line; an inline table defines each member once")))) (EApp (EVar "parse") (ELit (LString "[s]\nenv = { a = 1, a = 2 }"))))) (ETuple (ELit (LString "a table and a value of one name")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: key 'env.a' is defined twice on this line; an inline table defines each member once")))) (EApp (EVar "parse") (ELit (LString "env = { a = { x = 1 }, a = 2 }"))))) (ETuple (ELit (LString "under two spellings")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: key 'env.a' is defined twice on this line; an inline table defines each member once")))) (EApp (EVar "parse") (ELit (LString "env = { a = 1, \"a\" = 2 }"))))) (ETuple (ELit (LString "parseKeepingRepeats keeps both")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "env.a")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "env.a")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parseKeepingRepeats") (ELit (LString "env = { a = 1, a = 2 }"))))))))
(DTest false "an inline table's malformed forms are refused with their line" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a trailing comma")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: inline table 'env' ends with a comma: TOML 1.0 allows no ',' before '}'")))) (EApp (EVar "parse") (ELit (LString "[s]\nenv = { a = 1, }"))))) (ETuple (ELit (LString "a trailing comma after a space")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: inline table 'env' ends with a comma: TOML 1.0 allows no ',' before '}'")))) (EApp (EVar "parse") (ELit (LString "env = { a = 1 , }"))))) (ETuple (ELit (LString "a lone comma")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: expected a key in the inline table 'env', found: ','")))) (EApp (EVar "parse") (ELit (LString "env = { , }"))))) (ETuple (ELit (LString "a newline after the brace")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 1: ")) (EApp (EVar "$core.display") (EApp (EVar "closedMsg") (ELit (LString "env"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "env = {\n  a = 1\n}"))))) (ETuple (ELit (LString "a newline after a comma")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 1: ")) (EApp (EVar "$core.display") (EApp (EVar "closedMsg") (ELit (LString "env"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "env = { a = 1,\n  b = 2 }"))))) (ETuple (ELit (LString "an unterminated brace")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 2: ")) (EApp (EVar "$core.display") (EApp (EVar "closedMsg") (ELit (LString "env"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "\nenv = { a = 1"))))) (ETuple (ELit (LString "a lone brace")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 1: ")) (EApp (EVar "$core.display") (EApp (EVar "closedMsg") (ELit (LString "env"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "env = {"))))) (ETuple (ELit (LString "an unterminated nested brace")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 1: ")) (EApp (EVar "$core.display") (EApp (EVar "closedMsg") (ELit (LString "env.b"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "env = { b = { c = 1"))))) (ETuple (ELit (LString "an unterminated outer brace after a nested one")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line 1: ")) (EApp (EVar "$core.display") (EApp (EVar "closedMsg") (ELit (LString "env"))))) (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "env = { b = { c = 1 }"))))) (ETuple (ELit (LString "a missing comma")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: expected ',' or '}' in the inline table 'env', found: 'b'")))) (EApp (EVar "parse") (ELit (LString "env = { a = 1 b = 2 }"))))) (ETuple (ELit (LString "a missing equals sign")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: expected '=' after key 'a' in the inline table 'env'")))) (EApp (EVar "parse") (ELit (LString "env = { a }"))))) (ETuple (ELit (LString "a missing value")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: missing value for key: env.a")))) (EApp (EVar "parse") (ELit (LString "env = { a = }"))))) (ETuple (ELit (LString "an empty key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: empty key: write a key before '='")))) (EApp (EVar "parse") (ELit (LString "env = { = 1 }"))))) (ETuple (ELit (LString "a dotted key")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: key 'a' in the inline table 'env' is followed by '.': a dotted key is not supported, nest a table instead")))) (EApp (EVar "parse") (ELit (LString "env = { a.b = 1 }"))))) (ETuple (ELit (LString "text after the closing brace")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: trailing content after value for key 'env': junk")))) (EApp (EVar "parse") (ELit (LString "env = { a = 1 } junk"))))) (ETuple (ELit (LString "a float member")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: unsupported value for key 'env.a': 1.5 (a float is not read; quote it to carry its text)")))) (EApp (EVar "parse") (ELit (LString "env = { a = 1.5 }"))))) (ETuple (ELit (LString "a bad member string names the member")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "invalid string for key 'env.a': unknown escape '\\q'"))) (EApp (EVar "parse") (ELit (LString "env = { a = \"\\q\" }"))))) (ETuple (ELit (LString "an array of integers as a member")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "array for key 'env.a' holds an item that is not a quoted string"))) (EApp (EVar "parse") (ELit (LString "env = { a = [1] }"))))) (ETuple (ELit (LString "an inline table after a string in an array")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "array for key 'env.a' holds an item that is not a quoted string (it starts with '{')"))) (EApp (EVar "parse") (ELit (LString "env = { a = [\"c\", { b = 1 }] }"))))))))
(DProp false "an inline table reads as the same members under a table header" ((pp "n" (TyCon "Int")) (pp "b" (TyCon "Bool"))) (EBlock (DoLet false false (PVar "v") (EApp (EVar "intToString") (EVar "n"))) (DoLet false false (PVar "flag") (EIf (EVar "b") (ELit (LString "true")) (ELit (LString "false")))) (DoExpr (EBinOp "==" (EApp (EVar "parse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[s]\nk = { a = \"")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "\", b = "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ", c = "))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString ", d = [\""))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "\"] }")))) (EApp (EVar "parse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[s.k]\na = \"")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "\"\nb = "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "\nc = "))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "\nd = [\""))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "\"]"))))))))
(DTest false "tableNames lists every table a document opens, an empty one included" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "a")) (ELit (LString "b"))))) (EApp (EVar "tableNames") (ELit (LString "[a]\n[b]\nrun = [\"x\"]\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "a"))))) (EApp (EVar "tableNames") (ELit (LString "[a]\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "tableNames") (ELit (LString "top = 1\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "package")) (ELit (LString "gate.0")) (ELit (LString "other.0")) (ELit (LString "gate.1")) (ELit (LString "other.1")) (ELit (LString "gate.2"))))) (EApp (EVar "tableNames") (EVar "multi"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "c.d")) (ELit (LString "\"x.y\""))))) (EApp (EVar "tableNames") (ELit (LString "[c.d]\n[\"x.y\"]\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "step.0")) (ELit (LString "step.1"))))) (EApp (EVar "tableNames") (ELit (LString "[[step]]\n[[step]]\n")))))))
(DTest false "tableNames refuses what parse refuses" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectErrContains") (ELit (LString "opened twice"))) (EApp (EVar "tableNames") (ELit (LString "[a]\n[a]\n")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 2"))) (EApp (EVar "tableNames") (ELit (LString "[a]\nbad line\n")))))))
(DTest false "a leading byte order mark is refused by name" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 1: the document starts with a byte order mark"))) (EApp (EVar "parse") (ELit (LString "﻿[a]\nk = 1\n")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "byte order mark"))) (EApp (EVar "parseKeepingRepeats") (ELit (LString "﻿k = 1\n")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "byte order mark"))) (EApp (EVar "tableNames") (ELit (LString "﻿[a]\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "k")) (EApp (EVar "TString") (ELit (LString "﻿")))))))) (EApp (EVar "parse") (ELit (LString "k = \"﻿\"\n")))))))
(DTest false "an array of inline tables reads as an array of tables does" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "two tables")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "parse") (ELit (LString "[s]\n[[s.a]]\nb = 1\n[[s.a]]\nc = [\"d\"]")))) (EApp (EVar "parse") (ELit (LString "[s]\na = [{ b = 1 }, { c = [\"d\"] }]"))))) (ETuple (ELit (LString "a comma may end it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.0.b")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "a = [ {b = 1} , ] # c"))))) (ETuple (ELit (LString "in an inline table")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b.0.c")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a.d")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "a = { b = [{ c = 1 }], d = 2 }"))))) (ETuple (ELit (LString "an empty table takes its number")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.1.b")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "a = [{}, { b = 1 }]"))))))))
(DTest false "a malformed array of inline tables is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a table and a string")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: array for key 'a' holds inline tables and an item that is none (it starts with '\"')")))) (EApp (EVar "parse") (ELit (LString "a = [{ b = 1 }, \"c\"]"))))) (ETuple (ELit (LString "no comma")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 1: expected ',' or ']' in array, found: '{'")))) (EApp (EVar "parse") (ELit (LString "a = [{ b = 1 } { b = 2 }]"))))) (ETuple (ELit (LString "not closed")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "line 1: array for key 'a' is not closed on its line"))) (EApp (EVar "parse") (ELit (LString "a = [{ b = 1 },"))))) (ETuple (ELit (LString "a later element")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "'a' is written as a key on line 1 and as the table `a` on line 2"))) (EApp (EVar "parse") (ELit (LString "a = [{ b = 1 }]\n[[a]]\nc = 2"))))) (ETuple (ELit (LString "text after it")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "trailing content after value for key 'a': x"))) (EApp (EVar "parse") (ELit (LString "a = [{ b = 1 }] x"))))))))
(DTest false "an integer has no leading zeros" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "zeros before it")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "an integer has no leading zeros in TOML"))) (EApp (EVar "parse") (ELit (LString "a = 007"))))) (ETuple (ELit (LString "after a sign")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "an integer has no leading zeros in TOML"))) (EApp (EVar "parse") (ELit (LString "a = -01"))))) (ETuple (ELit (LString "zero itself")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "TInt") (ELit (LInt 0)))) (ETuple (ELit (LString "b")) (EApp (EVar "TInt") (ELit (LInt 0)))) (ETuple (ELit (LString "c")) (EApp (EVar "TInt") (ELit (LInt 10)))))))) (EApp (EVar "parse") (ELit (LString "a = 0\nb = -0\nc = +10"))))))))
(DTest false "a control character in a comment is refused" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "after a value")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 2: raw control character U+0001 in a comment is not allowed in TOML")))) (EApp (EVar "parse") (ELit (LString "a = 1\nb = 2 # x\u{01}"))))) (ETuple (ELit (LString "on a line of its own")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "raw control character U+007f"))) (EApp (EVar "parse") (ELit (LString "#"))))) (ETuple (ELit (LString "a tab is allowed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit)))) (EApp (EVar "parse") (ELit (LString "#\ta"))))))))
(DTest false "a table that a longer header made is no array of tables" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "its parent")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 3: 'a' is opened as an array of tables (`[[a]]`), but the header on line 1 makes it a table; a TOML document uses one form for a name")))) (EApp (EVar "parse") (ELit (LString "[a.b]\nx = 1\n[[a]]\ny = 2"))))) (ETuple (ELit (LString "the holder of an array of tables")) (EApp (EApp (EVar "expectErrContains") (ELit (LString "the header on line 1 makes it a table"))) (EApp (EVar "parse") (ELit (LString "[[a.b]]\n[[a]]"))))) (ETuple (ELit (LString "the array first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.0.y")) (EApp (EVar "TInt") (ELit (LInt 2)))) (ETuple (ELit (LString "a.0.b.x")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "[[a]]\ny = 2\n[a.b]\nx = 1"))))) (ETuple (ELit (LString "a table after it")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "a.b.x")) (EApp (EVar "TInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a.y")) (EApp (EVar "TInt") (ELit (LInt 2)))))))) (EApp (EVar "parse") (ELit (LString "[a.b]\nx = 1\n[a]\ny = 2"))))))))
(DTest false "a tab and a space are the white space around a key, a header and a value" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Toml") (EListLit (ETuple (ELit (LString "t.a.b")) (EApp (EVar "TInt") (ELit (LInt 1)))))))) (EApp (EVar "parse") (ELit (LString "\t[ t\t.\ta ] \n \t\n b\t= \t1 \t")))))
(DTest false "a form feed, a vertical tab and a stray carriage return are not white space" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "text")) (EApp (EVar "isOk") (EApp (EVar "parse") (EVar "text"))))) (EListLit (ELit (LString "\u{0c}a = 1")) (ELit (LString "a\u{0b}= 1")) (ELit (LString "a = \u{0c}1")) (ELit (LString "a = 1\u{0b}")) (ELit (LString "a = true\r ")) (ELit (LString "a = 1\n\u{0c}\nb = 2")) (ELit (LString "\u{0b}[t]\na = 1")) (ELit (LString "[t]\r \na = 1")) (ELit (LString "[t\u{0c}]\na = 1")) (ELit (LString "a \r. b = 1"))))))
