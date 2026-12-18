# META
source_lines=1185
stages=DESUGAR,MARK
# SOURCE
-- Tests for the path, pretty-printing and line readers in `stdlib/json.mdk`,
-- and for the strict number and string grammar of `parse`.

import json.{
  Json(..),
  asArray,
  asNumber,
  asObject,
  at,
  atPath,
  get,
  jArray,
  jObject,
  parse,
  parseLines,
  pretty,
  stringify,
  stringifyLines,
}
import list.{replicate, reverse}
import string.{join, repeat}
import test.{
  Expectation,
  expectAll,
  expectEqual,
  expectEqualLines,
  expectEqualText,
  expectErrContains,
  expectNotEqual,
  expectOkThen,
}

sample : Json
sample = jObject [
  (
    "a",
    jObject [("items", jArray [JInt 10, JInt 20, JInt 30]), ("s", JString "x")],
  ),
  ("7", JBool True),
  ("n", JNull),
  ("i", JInt 1),
  ("f", JFloat 1.5),
  ("b", JBool False),
]

pathErr : List String -> Result String Json
pathErr steps = atPath steps sample

test "atPath of an empty path is the root" =
  expectEqual (Ok sample) (atPath [] sample)

test "atPath follows keys and indexes" =
  expectEqual (Ok (JInt 20)) (atPath ["a", "items", "1"] sample)

test "atPath takes a digit key on an object as a key" =
  expectEqual (Ok (JBool True)) (atPath ["7"] sample)

test "atPath names a missing key" =
  expectEqual (Err "at a: no key \"b\"") (pathErr ["a", "b"])

test "atPath names an index out of range" =
  expectEqual
    (Err "at a.items: index 5 out of range (3 elements)")
    (pathErr ["a", "items", "5"])

test "atPath names a step into a string" =
  expectEqual
    (Err "at a.s: expected object or array, found string")
    (pathErr ["a", "s", "z"])

test "atPath names a step into each scalar" = expectAll [
  expectEqual
    (Err "at n: expected object or array, found null")
    (pathErr ["n", "z"]),
  expectEqual
    (Err "at b: expected object or array, found bool")
    (pathErr ["b", "z"]),
  expectEqual
    (Err "at i: expected object or array, found int")
    (pathErr ["i", "z"]),
  expectEqual
    (Err "at f: expected object or array, found float")
    (pathErr ["f", "z"]),
]

test "atPath names the root when the first step fails" = expectAll [
  expectEqual (Err "at <root>: no key \"zz\"") (pathErr ["zz"]),
  expectEqual
    (Err "at <root>: expected object or array, found int")
    (atPath ["x"] (JInt 1)),
]

test "atPath refuses a signed or zero-padded index" = expectAll [
  expectErrContains
    "at a.items: invalid array index \"-1\""
    (pathErr ["a", "items", "-1"]),
  expectErrContains
    "at a.items: invalid array index \"01\""
    (pathErr ["a", "items", "01"]),
  expectErrContains
    "at a.items: invalid array index \"\""
    (pathErr ["a", "items", ""]),
  expectErrContains
    "at a.items: invalid array index \"x\""
    (pathErr ["a", "items", "x"]),
]

test "atPath accepts index zero" =
  expectEqual (Ok (JInt 10)) (atPath ["a", "items", "0"] sample)

test "asNumber converts an int and keeps a float" = expectAll [
  expectEqual (Some 1.0) (asNumber (JInt 1)),
  expectEqual (Some 1.5) (asNumber (JFloat 1.5)),
  expectEqual None (asNumber (JString "1")),
  expectEqual None (asNumber JNull),
]

-- The expected texts below are the output of Python's
-- `json.dumps(v, indent=n, ensure_ascii=False)` for the same document.
prettySource : String
prettySource =
  "{\"name\":\"caf\\u00e9 \\u65e5\\u672c\",\"empty_a\":[],\"empty_o\":{},\"nested\":[[],{\"k\":[1,null,true,false]},-5],\"floats\":[1.0,0.1,1e20,-0.0,1.5e-7,0.0001],\"ctl\":\"a\\nb\\t\\\"q\\\"\\\\ \\u0001 \\u001f\",\"k\":{\"x\":{\"y\":[]}}}"

withDoc : (Json -> Expectation) -> Expectation
withDoc k = expectOkThen k (parse prettySource)

test "pretty 2 matches Python indent=2" = withDoc (j =>
  expectEqualText
    (join "\n" [
      "{", "  \"name\": \"café 日本\",", "  \"empty_a\": [],",
      "  \"empty_o\": {},", "  \"nested\": [", "    [],", "    {",
      "      \"k\": [", "        1,", "        null,", "        true,",
      "        false", "      ]", "    },", "    -5", "  ],", "  \"floats\": [",
      "    1.0,", "    0.1,", "    1e+20,", "    -0.0,", "    1.5e-07,",
      "    0.0001", "  ],",
      "  \"ctl\": \"a\\nb\\t\\\"q\\\"\\\\ \\u0001 \\u001f\",", "  \"k\": {",
      "    \"x\": {", "      \"y\": []", "    }", "  }", "}"
    ])
    (pretty 2 j))

test "pretty 4 matches Python indent=4" = withDoc (j =>
  expectEqualText
    (join "\n" [
      "{", "    \"name\": \"café 日本\",", "    \"empty_a\": [],",
      "    \"empty_o\": {},", "    \"nested\": [", "        [],", "        {",
      "            \"k\": [", "                1,", "                null,",
      "                true,", "                false", "            ]",
      "        },", "        -5", "    ],", "    \"floats\": [", "        1.0,",
      "        0.1,", "        1e+20,", "        -0.0,", "        1.5e-07,",
      "        0.0001", "    ],",
      "    \"ctl\": \"a\\nb\\t\\\"q\\\"\\\\ \\u0001 \\u001f\",", "    \"k\": {",
      "        \"x\": {", "            \"y\": []", "        }", "    }", "}"
    ])
    (pretty 4 j))

test "pretty 0 breaks lines without indentation, as Python indent=0" = withDoc
  (j =>
    expectEqualText
      (join "\n" [
        "{", "\"name\": \"café 日本\",", "\"empty_a\": [],", "\"empty_o\": {},",
        "\"nested\": [", "[],", "{", "\"k\": [", "1,", "null,", "true,",
        "false", "]", "},", "-5", "],", "\"floats\": [", "1.0,", "0.1,",
        "1e+20,", "-0.0,", "1.5e-07,", "0.0001", "],",
        "\"ctl\": \"a\\nb\\t\\\"q\\\"\\\\ \\u0001 \\u001f\",", "\"k\": {",
        "\"x\": {", "\"y\": []", "}", "}", "}"
      ])
      (pretty 0 j))

test "pretty keeps empty containers inline and ends without a newline" = expectAll
  [
    expectEqual "[]" (pretty 2 (jArray [])),
    expectEqual "{}" (pretty 2 (jObject [])),
    expectEqual "[\n  1\n]" (pretty 2 (jArray [JInt 1])),
  ]

test "parse reads back what pretty writes" = withDoc (j => expectAll [
  expectEqual (Ok j) (parse (pretty 2 j)),
  expectEqual (Ok j) (parse (pretty 0 j)),
  expectEqual (Ok j) (parse (pretty 8 j)),
])

test "stringify and pretty write non-finite floats as null, and parse reads them back" =
  let doc =
    jArray [JFloat (1.0 / 0.0), JFloat (0.0 - 1.0 / 0.0), JFloat (0.0 / 0.0)]
  expectAll [
    expectEqual "[null,null,null]" (stringify doc),
    expectEqual "[\n  null,\n  null,\n  null\n]" (pretty 2 doc),
    expectEqual (Ok (jArray [JNull, JNull, JNull])) (parse (stringify doc)),
  ]

test "parseLines numbers lines over the input, blank lines included" =
  expectEqual
    [Ok (JInt 1), Ok (JInt 2), Err "line 5, column 4: unexpected end of input"]
    (parseLines "1\n\n  \n2\n[3,")

test "parseLines reads CRLF lines" =
  expectEqual
    [Ok (jObject [("a", JInt 1)]), Ok (jArray [JInt 2])]
    (parseLines "{\"a\":1}\r\n\r\n[2]\r\n")

test "parseLines returns a bad line as an Err and goes on" =
  expectEqual
    [Err "line 1, column 1: unexpected character 'x'", Ok (JInt 2)]
    (parseLines "x\n2\n")

test "parse names a character with no glyph by its code point" =
  expectEqual
    [
      Err
        "line 1, column 1: the text starts with a byte order mark (U+FEFF), which JSON does not allow",
      Err "line 1, column 2: unexpected character U+FEFF",
      Err "line 1, column 1: unexpected character U+0001",
      Err "line 1, column 5: unexpected character U+007F",
      Err "line 1, column 1: unexpected character 'x'",
    ]
    [
      parse "\u{feff}{}",
      parse "[\u{feff}]",
      parse "\u{01}",
      parse "[1, \u{7f}]",
      parse "x",
    ]

test "parseLines of nothing is empty" = expectAll [
  expectEqual [] (parseLines ""),
  expectEqual [] (parseLines "\n \n\n"),
]

test "parseLines keeps a last line without a newline" =
  expectEqual [Ok (JInt 1), Ok (JInt 2)] (parseLines "1\n2")

test "stringifyLines ends each value with a newline" = expectAll [
  expectEqual "" (stringifyLines []),
  expectEqual "1\n\"a\"\n" (stringifyLines [JInt 1, JString "a"]),
]

test "stringifyLines round-trips through parseLines" =
  let js = [
    JNull,
    JInt 3,
    JString "a\nb",
    jArray [JBool True],
    jObject [("k", JFloat 2.5)],
  ]
  expectEqual (map Ok js) (parseLines (stringifyLines js))

test "parse rejects a leading zero before a digit" = expectAll [
  expectErrContains "leading zero" (parse "01"),
  expectErrContains "leading zero" (parse "-01"),
  expectErrContains "leading zero" (parse "00"),
  expectErrContains "leading zero" (parse "01.5"),
  expectErrContains "leading zero" (parse "[1, 007]"),
  expectErrContains "leading zero" (parse "{\"a\": 01700000060}"),
]

test "parse rejects a fraction with no digits" = expectAll [
  expectErrContains "no digits after decimal point" (parse "1."),
  expectErrContains "no digits after decimal point" (parse "-2."),
  expectErrContains "no digits after decimal point" (parse "[1.e5]"),
  expectErrContains "no digits after decimal point" (parse "{\"a\": 1.}"),
]

test "parse still reads a fraction with digits" = expectAll [
  expectEqual (Ok (JFloat 1.5)) (parse "1.5"),
  expectEqual (Ok (JFloat 100000.0)) (parse "1e5"),
  expectEqual (Ok (JFloat 100000.0)) (parse "1.0e5"),
]

test "atPath tells a dotted key from two steps" =
  expectEqual
    (Err "at \"x.y\": no key \"q\"")
    (atPath ["x.y", "q"] (jObject [("x.y", jObject [])]))

test "atPath tells an empty key from the root" =
  expectEqual
    (Err "at \"\": no key \"q\"")
    (atPath ["", "q"] (jObject [("", jObject [])]))

test "atPath prints plain steps unquoted" =
  expectEqual
    (Err "at x.y: no key \"q\"")
    (atPath ["x", "y", "q"] (jObject [("x", jObject [("y", jObject [])])]))

test "parse still reads zero in its valid forms" = expectAll [
  expectEqual (Ok (JInt 0)) (parse "0"),
  expectEqual (Ok (JInt 0)) (parse "-0"),
  expectEqual (Ok (JFloat 0.5)) (parse "0.5"),
  expectEqual (Ok (JFloat 0.0)) (parse "0e1"),
  expectEqual (Ok (JFloat (-0.5))) (parse "-0.5"),
]

test "parse rejects an unescaped control character in a string" = expectAll [
  expectErrContains "control character" (parse "\"a\tb\""),
  expectErrContains "control character" (parse "\"a\nb\""),
  expectErrContains "control character" (parse "\"a\rb\""),
  expectErrContains "control character" (parse "\"a\0b\""),
  expectErrContains "control character" (parse "\"a\u{1f}b\""),
  expectErrContains "control character" (parse "{\"k\t\": 1}"),
]

test "parse still reads escaped control characters and a space" = expectAll [
  expectEqual (Ok (JString "a\tb")) (parse "\"a\\tb\""),
  expectEqual (Ok (JString "a\u{01}b")) (parse "\"a\\u0001b\""),
  expectEqual (Ok (JString "a b")) (parse "\"a b\""),
]

nestedArrays : Int -> String
nestedArrays n = stringConcat [repeat n "[", repeat n "]"]

nestedObjects : Int -> String
nestedObjects n =
  stringConcat [repeat (n - 1) "{\"a\":", "{}", repeat (n - 1) "}"]

-- Depth `2 * k` for `[{"a":[{"a":…null…}]}]` when `innermost` is `"null"`, and
-- depth `2 * k + 1` when it is `"[null]"`.
nestedMixed : Int -> String -> String
nestedMixed k innermost = stringConcat [
  repeat k "[{\"a\":",
  innermost,
  repeat k "}]",
]

-- The refusal of the bracket at `column` of the first line.
tooDeepAt : Int -> Result String Json
tooDeepAt column =
  Err
    (stringConcat [
      "line 1, column ",
      intToString column,
      ": nesting deeper than 2048 levels",
    ])

readsBack : String -> Expectation
readsBack s = expectOkThen (j => expectEqualText s (stringify j)) (parse s)

test "parse accepts an array nested exactly 2048 deep" =
  readsBack (nestedArrays 2048)

test "parse accepts an object nested exactly 2048 deep" =
  readsBack (nestedObjects 2048)

test "parse accepts a mixed array and object nest exactly 2048 deep" =
  readsBack (nestedMixed 1024 "null")

-- What `pretty 2` writes for `nestedArrays depth`: every non-empty level
-- opens and closes on its own line, indented two spaces per level, and the
-- empty innermost array stays inline.
prettyNested : Int -> String
prettyNested depth =
  let levels = [0..=depth - 2]
  stringConcat
    (map (d => "[\n" ++ repeat (2 * (d + 1)) " ") levels
      ++ ["[]"]
      ++ map (d => "\n" ++ repeat (2 * d) " " ++ "]") (reverse levels))

-- The text is far too long to compare whole under the interpreter, so it is
-- graded by its length and its two ends, against the layout `prettyNested`
-- builds. 2048 is the deepest nesting `parse` accepts.
test "pretty writes an array at the deepest nesting parse accepts" =
  let depth = 2048
  expectOkThen
    (j =>
      let want = prettyNested depth
      let got = pretty 2 j
      expectAll [
        expectEqual (stringLength want) (stringLength got),
        expectEqualText (stringSlice 0 64 want) (stringSlice 0 64 got),
        expectEqualText
          (stringSlice (stringLength want - 64) (stringLength want) want)
          (stringSlice (stringLength got - 64) (stringLength got) got),
      ])
    (parse (nestedArrays depth))

test "parse refuses an array nested 2049 deep" =
  expectEqual (tooDeepAt 2049) (parse (nestedArrays 2049))

test "parse refuses an object nested 2049 deep" =
  expectEqual (tooDeepAt 10241) (parse (nestedObjects 2049))

test "parse refuses a mixed array and object nest 2049 deep" =
  expectEqual (tooDeepAt 6145) (parse (nestedMixed 1024 "[null]"))

test "parse counts a bracket before it is read to the end" =
  expectEqual (tooDeepAt 2049) (parse (repeat 2049 "["))

test "parse does not count brackets inside a string as nesting" =
  expectEqual
    (Ok (jArray [JString (repeat 2049 "[")]))
    (parse (stringConcat ["[\"", repeat 2049 "[", "\"]"]))

test "parse counts depth along a path, not over siblings" =
  readsBack
    (stringConcat ["[", join "," (replicate 5 (nestedArrays 2047)), "]"])

test "parse returns the refusal for a value nested 100000 deep" = expectAll [
  expectEqual (tooDeepAt 2049) (parse (nestedArrays 100000)),
  expectEqual (tooDeepAt 10241) (parse (nestedObjects 100000)),
  expectEqual (tooDeepAt 2049) (parse (repeat 100000 "[")),
]

test "parseLines refuses only the line nested over 2048 deep" =
  expectEqual
    [
      Ok (nestedArrays 2048),
      Err "line 3, column 2049: nesting deeper than 2048 levels",
      Ok "[2]",
    ]
    (map
      (map stringify)
      (parseLines
        (stringConcat [nestedArrays 2048, "\n\n", nestedArrays 2049, "\n[2]"])))

-- Width. `medaka run` stops a call chain at 25000 frames, so these inputs are
-- wide and shallow: one level deep, thousands of steps across. Each is built
-- with `repeat`, `join`, `replicate` or `arrayMakeWith`, none of which is
-- recursive in the width.

flatArray : Int -> String
flatArray n = stringConcat ["[", join "," (replicate n "1"), "]"]

memberText : Int -> String
memberText i = stringConcat ["\"k", intToString i, "\":", intToString i]

flatObject : Int -> String
flatObject n = stringConcat ["{", join "," (map memberText [1..=n]), "}"]

quoted : String -> String
quoted body = stringConcat ["\"", body, "\""]

ones : Int -> Json
ones n = JArray (arrayMakeWith n (_ => JInt 1))

keyed : Int -> Json
keyed n =
  JObject (arrayMakeWith n (i => (stringConcat ["k", intToString i], JInt i)))

lastIsTwo : Int -> Json
lastIsTwo n = JArray (arrayMakeWith n (i => JInt (if i == n - 1 then 2 else 1)))

rowCount : List a -> Int
rowCount rows = arrayLength (arrayFromList rows)

-- MedakaLang/medaka#5372 (json.parse overflows the interpreter's stack)
test "parse reads a flat array of 8000 elements" =
  expectOkThen
    (j => expectAll [
      expectEqual (Some 8000) (map arrayLength (asArray j)),
      expectEqual (Some (JInt 1)) (at 7999 j),
      expectEqual None (at 8000 j),
    ])
    (parse (flatArray 8000))

test "parse reads a flat array of 100000 elements" =
  expectOkThen
    (j => expectAll [
      expectEqual (Some 100000) (map arrayLength (asArray j)),
      expectEqual (Some (JInt 7)) (at 99999 j),
    ])
    (parse (stringConcat ["[", join "," (replicate 99999 "1"), ",7]"]))

test "parse reads an object of 4000 members" =
  expectOkThen
    (j => expectAll [
      expectEqual (Some 4000) (map arrayLength (asObject j)),
      expectEqual (Some (JInt 4000)) (get "k4000" j),
      expectEqual (Some (JInt 1)) (get "k1" j),
      expectEqual None (get "k4001" j),
    ])
    (parse (flatObject 4000))

test "parse reads a string of 10002 characters" =
  expectEqual
    (Ok (JString (repeat 10002 "a")))
    (parse (quoted (repeat 10002 "a")))

test "parse reads a string of 200000 characters" =
  expectEqual
    (Ok (JString (repeat 200000 "a")))
    (parse (quoted (repeat 200000 "a")))

test "parse reads 30000 escapes in one string" = expectAll [
  expectEqual
    (Ok (JString (repeat 30000 "\n")))
    (parse (quoted (repeat 30000 "\\n"))),
  expectEqual
    (Ok (JString (repeat 30000 "A")))
    (parse (quoted (repeat 30000 "\\u0041"))),
]

test "parse joins the runs and escapes of a string in order" = expectAll [
  expectEqual (Ok (JString "")) (parse "\"\""),
  expectEqual (Ok (JString "\n")) (parse "\"\\n\""),
  expectEqual (Ok (JString "\n\tx")) (parse "\"\\n\\tx\""),
  expectEqual (Ok (JString "ab\"cd\\")) (parse "\"ab\\\"cd\\\\\""),
  expectEqual (Ok (JString "日\n本é")) (parse "\"日\\n本é\""),
]

test "parse reads 600 runs and escapes in turn" =
  expectEqual
    (Ok (JString (repeat 600 "ab\n")))
    (parse (quoted (repeat 600 "ab\\n")))

test "parse names what cuts a string short after an escape" = expectAll [
  expectErrContains "unterminated string" (parse "\"a\\nb"),
  expectErrContains "unterminated escape" (parse "\"a\\"),
  expectErrContains "control character" (parse "\"a\\nb\tc\""),
  expectErrContains "invalid escape" (parse "\"ab\\qc\""),
]

test "parse skips 600000 spaces before a value" =
  expectEqual (Ok (JInt 1)) (parse (stringConcat [repeat 600000 " ", "1"]))

test "parse skips 300000 spaces on both sides of an element" =
  expectEqual
    (Ok (jArray [JInt 1]))
    (parse (stringConcat ["[", repeat 300000 " ", "1", repeat 300000 " ", "]"]))

-- The refusal of the number at `column` of the first line.
floatOutOfRange : Int -> Result String Json
floatOutOfRange column =
  faultAt
    1
    column
    "number out of range: a number with a fraction or an exponent is at most 1.7976931348623157e308 in size"

test "a number too large for a float is refused, and one too small is zero" = expectAll
  [
    expectEqual (floatOutOfRange 1) (parse "1e400"),
    expectEqual (floatOutOfRange 1) (parse "-1e400"),
    expectEqual (floatOutOfRange 10) (parse "{\"big\": [123456789.0e301]}"),
    expectEqual
      (Ok (JFloat 1.7976931348623157e+308))
      (parse "1.7976931348623157e308"),
    expectEqual (Ok (JFloat 0.0)) (parse "1e-400"),
  ]

-- The refusal of the integer at `column` of the first line.
outOfRange : Int -> Result String Json
outOfRange column =
  faultAt
    1
    column
    "integer out of range: an integer is from -4611686018427387904 to 4611686018427387903"

test "an integer is read exactly up to the ends of Int, and refused past them" = expectAll
  [
    expectEqual (Ok (JInt intMaxBound)) (parse "4611686018427387903"),
    expectEqual (Ok (JInt intMinBound)) (parse "-4611686018427387904"),
    expectEqual (outOfRange 1) (parse "4611686018427387904"),
    expectEqual (outOfRange 1) (parse "-4611686018427387905"),
    expectEqual (outOfRange 9) (parse "{\"id\": [18446744073709551615]}"),
    expectEqual
      (Ok (JFloat 4.611686018427388e+18))
      (parse "4611686018427387904.0"),
  ]

test "parse reads a number of 100000 digits" = expectAll [
  expectEqual (outOfRange 1) (parse (repeat 100000 "7")),
  expectEqual
    (Ok (jArray [JFloat 0.0, JInt 2]))
    (parse (stringConcat ["[0.", repeat 100000 "0", "5,2]"])),
]

test "parseLines reads one line of 60000 characters" =
  expectEqual
    [Ok (JString (repeat 60000 "a"))]
    (parseLines (quoted (repeat 60000 "a")))

test "parseLines reads 30000 lines" =
  let rows = parseLines (join "\n" (replicate 30000 "1"))
  expectAll [
    expectEqual 30000 (rowCount rows),
    expectEqual (Ok (JInt 1)) (arrayGetUnsafe 29999 (arrayFromList rows)),
  ]

test "parseLines numbers the last of 30000 lines" =
  let rows = parseLines (stringConcat [join "\n" (replicate 29999 "1"), "\nx"])
  expectAll [
    expectEqual 30000 (rowCount rows),
    expectEqual
      (Err "line 30000, column 1: unexpected character 'x'")
      (arrayGetUnsafe 29999 (arrayFromList rows)),
  ]

test "parseLines skips 30000 blank lines and a blank line of 60000 spaces" = expectAll
  [
    expectEqual 0 (rowCount (parseLines (repeat 30000 "\n"))),
    expectEqual 0 (rowCount (parseLines (repeat 60000 " "))),
  ]

test "stringify writes an array of 30000 elements and parse reads it back" =
  let text = stringify (ones 30000)
  expectAll [
    expectEqual 60001 (stringLength text),
    expectEqual (Ok (ones 30000)) (parse text),
  ]

test "stringify writes an object of 4000 members and parse reads it back" =
  let text = stringify (keyed 4000)
  expectAll [
    expectEqualText "{\"k0\":0,\"k1\":1" (stringSlice 0 14 text),
    expectEqual (Ok (keyed 4000)) (parse text),
  ]

test "stringify writes a string of 30000 characters" = expectAll [
  expectEqual 30002 (stringLength (stringify (JString (repeat 30000 "a")))),
  expectEqual 60002 (stringLength (stringify (JString (repeat 30000 "\n")))),
  expectEqual
    (Ok (JString (repeat 30000 "\n")))
    (parse (stringify (JString (repeat 30000 "\n")))),
]

test "pretty writes an array of 30000 elements and parse reads it back" =
  let text = pretty 2 (ones 30000)
  expectAll [
    expectEqual 150002 (stringLength text),
    expectEqual (Ok (ones 30000)) (parse text),
  ]

test "pretty writes an object of 4000 members and parse reads it back" =
  expectEqual (Ok (keyed 4000)) (parse (pretty 2 (keyed 4000)))

test "stringifyLines writes 30000 values and parseLines reads them back" =
  let text = stringifyLines (replicate 30000 (JInt 1))
  expectAll [
    expectEqual 60000 (stringLength text),
    expectEqual 30000 (rowCount (parseLines text)),
  ]

test "get finds the last key of an object of 30000 members" = expectAll [
  expectEqual (Some (JInt 29999)) (get "k29999" (keyed 30000)),
  expectEqual None (get "k30000" (keyed 30000)),
]

test "equality compares arrays and objects of 30000 members" = expectAll [
  expectEqual (ones 30000) (ones 30000),
  expectNotEqual (ones 30000) (lastIsTwo 30000),
  expectEqual (keyed 30000) (keyed 30000),
  expectNotEqual (keyed 30000) (keyed 29999),
]

test "atPath reads index 29999 and refuses a step of 30000 digits" = expectAll [
  expectEqual (Ok (JInt 1)) (atPath ["29999"] (ones 30000)),
  expectErrContains
    "invalid array index"
    (atPath [repeat 30000 "0"] (ones 30000)),
  expectErrContains
    "invalid array index"
    (atPath [stringConcat ["1", repeat 30000 "0"]] (ones 30000)),
]

-- Wide inside deep. `medaka run` stops a call chain at 25000 frames, so a
-- nesting level may not cost frames in the number of elements before its
-- bracket: `d` levels, each with `w` scalars before the nested value, around
-- an innermost `1`. The texts below are built with `repeat` and `join`.

-- The deepest nesting `parse` accepts (`maxNesting` in json.mdk).
wideDepth : Int
wideDepth = 2048

wideArrayOpen : Int -> String
wideArrayOpen w =
  if w == 0 then "[" else stringConcat ["[", join "," (replicate w "0"), ","]

memberZero : Int -> String
memberZero i = stringConcat ["\"k", intToString i, "\":0"]

wideObjectOpen : Int -> String
wideObjectOpen w = stringConcat [
  "{",
  join "," (map memberZero [1..=w]),
  if w == 0 then "" else ",",
  "\"n\":",
]

-- The column of the first character of the level after `n` whole levels of
-- `open`.
levelsBefore : Int -> String -> Int
levelsBefore n open = n * stringLength open + 1

wideArrayText : Int -> Int -> String
wideArrayText d w = stringConcat [repeat d (wideArrayOpen w), "1", repeat d "]"]

wideObjectText : Int -> Int -> String
wideObjectText d w =
  stringConcat [repeat d (wideObjectOpen w), "1", repeat d "}"]

-- The same text as `pretty 0` writes it: a newline before every element.
wideArrayPretty : Int -> Int -> String
wideArrayPretty d w =
  let open =
    if w == 0 then
      "[\n"
    else
      stringConcat ["[\n", join ",\n" (replicate w "0"), ",\n"]
  stringConcat [repeat d open, "1", repeat d "\n]"]

wideObjectPretty : Int -> Int -> String
wideObjectPretty d w =
  let scalars = map (i => stringConcat ["\"k", intToString i, "\": 0"]) [1..=w]
  let open = stringConcat [
    "{\n",
    join ",\n" scalars,
    if w == 0 then "" else ",\n",
    "\"n\": ",
  ]
  stringConcat [repeat d open, "1", repeat d "\n}"]

wideArrayValue : Int -> Int -> Json
wideArrayValue 0 _ = JInt 1
wideArrayValue d w =
  JArray (arrayFromList (replicate w (JInt 0) ++ [wideArrayValue (d - 1) w]))

wideObjectValue : Int -> Int -> Json
wideObjectValue 0 _ = JInt 1
wideObjectValue d w =
  JObject
    (arrayFromList
      (map (i => (stringConcat ["k", intToString i], JInt 0)) [1..=w]
        ++ [("n", wideObjectValue (d - 1) w)]))

-- The value `levels` brackets down, by the step that leaves one bracket.
wideInnermost : (Json -> Option Json) -> Int -> Json -> Option Json
wideInnermost _ 0 j = Some j
wideInnermost down levels j = match down j
  Some inner => wideInnermost down (levels - 1) inner
  None => None

wideParseRow : (Int -> String) -> (Json -> Option Json) -> Expectation
wideParseRow text down = wideParseRowAt wideDepth text down

wideParseRowAt : Int -> (Int -> String) -> (Json -> Option Json) -> Expectation
wideParseRowAt depth text down =
  expectOkThen
    (j => expectEqual (Some (JInt 1)) (wideInnermost down depth j))
    (parse (text depth))

wideWriteRow : String -> String -> Json -> Expectation
wideWriteRow compact spread j = expectAll [
  expectEqualLines compact (stringify j),
  expectEqualLines spread (pretty 0 j),
]

test "parse reads an array 2048 deep with 5 scalars before each bracket" =
  wideParseRow (d => wideArrayText d 5) (at 5)

test "parse reads an array 2048 deep with 20 scalars before each bracket" =
  wideParseRow (d => wideArrayText d 20) (at 20)

test "parse reads an array 2048 deep with 31 scalars before each bracket" =
  wideParseRow (d => wideArrayText d 31) (at 31)

test "parse reads an array 2048 deep with 64 scalars before each bracket" =
  wideParseRow (d => wideArrayText d 64) (at 64)

test "parse reads an array 2048 deep with 200 scalars before each bracket" =
  wideParseRow (d => wideArrayText d 200) (at 200)

test "parse reads an object 2048 deep with 5 scalar members before each bracket" =
  wideParseRow (d => wideObjectText d 5) (get "n")

test "parse reads an object 2048 deep with 20 scalar members before each bracket" =
  wideParseRow (d => wideObjectText d 20) (get "n")

test "parse reads an object 2048 deep with 31 scalar members before each bracket" =
  wideParseRow (d => wideObjectText d 31) (get "n")

test "parse reads an object 2048 deep with 64 scalar members before each bracket" =
  wideParseRow (d => wideObjectText d 64) (get "n")

test "parse reads an object 2048 deep with 80 scalar members before each bracket" =
  wideParseRow (d => wideObjectText d 80) (get "n")

test "parse refuses an array and an object 2049 deep with 5 scalars before each bracket" = expectAll
  [
    expectEqual
      (tooDeepAt (levelsBefore wideDepth (wideArrayOpen 5)))
      (parse (wideArrayText (wideDepth + 1) 5)),
    expectEqual
      (tooDeepAt (levelsBefore wideDepth (wideObjectOpen 5)))
      (parse (wideObjectText (wideDepth + 1) 5)),
  ]

test "parse refuses an array and an object 2049 deep with 31 scalars before each bracket" = expectAll
  [
    expectEqual
      (tooDeepAt (levelsBefore wideDepth (wideArrayOpen 31)))
      (parse (wideArrayText (wideDepth + 1) 31)),
    expectEqual
      (tooDeepAt (levelsBefore wideDepth (wideObjectOpen 31)))
      (parse (wideObjectText (wideDepth + 1) 31)),
  ]

test "stringify and pretty write an array 2048 deep with 5 scalars before each bracket" =
  wideWriteRow
    (wideArrayText wideDepth 5)
    (wideArrayPretty wideDepth 5)
    (wideArrayValue wideDepth 5)

test "stringify and pretty write an array 2048 deep with 20 scalars before each bracket" =
  wideWriteRow
    (wideArrayText wideDepth 20)
    (wideArrayPretty wideDepth 20)
    (wideArrayValue wideDepth 20)

test "stringify and pretty write an array 2048 deep with 31 scalars before each bracket" =
  wideWriteRow
    (wideArrayText wideDepth 31)
    (wideArrayPretty wideDepth 31)
    (wideArrayValue wideDepth 31)

test "stringify and pretty write an array 2048 deep with 64 scalars before each bracket" =
  wideWriteRow
    (wideArrayText wideDepth 64)
    (wideArrayPretty wideDepth 64)
    (wideArrayValue wideDepth 64)

test "stringify and pretty write an array 2048 deep with 200 scalars before each bracket" =
  wideWriteRow
    (wideArrayText wideDepth 200)
    (wideArrayPretty wideDepth 200)
    (wideArrayValue wideDepth 200)

test "stringify and pretty write an object 2048 deep with 5 scalar members before each bracket" =
  wideWriteRow
    (wideObjectText wideDepth 5)
    (wideObjectPretty wideDepth 5)
    (wideObjectValue wideDepth 5)

test "stringify and pretty write an object 2048 deep with 20 scalar members before each bracket" =
  wideWriteRow
    (wideObjectText wideDepth 20)
    (wideObjectPretty wideDepth 20)
    (wideObjectValue wideDepth 20)

test "stringify and pretty write an object 2048 deep with 31 scalar members before each bracket" =
  wideWriteRow
    (wideObjectText wideDepth 31)
    (wideObjectPretty wideDepth 31)
    (wideObjectValue wideDepth 31)

test "stringify and pretty write an object 2048 deep with 64 scalar members before each bracket" =
  wideWriteRow
    (wideObjectText wideDepth 64)
    (wideObjectPretty wideDepth 64)
    (wideObjectValue wideDepth 64)

test "stringify and pretty write an object 2048 deep with 80 scalar members before each bracket" =
  wideWriteRow
    (wideObjectText wideDepth 80)
    (wideObjectPretty wideDepth 80)
    (wideObjectValue wideDepth 80)

test "equality compares an array 2048 deep with 5 scalars before each bracket" =
  expectEqual (wideArrayValue wideDepth 5) (wideArrayValue wideDepth 5)

test "equality compares an array 2048 deep with 20 scalars before each bracket" =
  expectEqual (wideArrayValue wideDepth 20) (wideArrayValue wideDepth 20)

test "equality compares an array 2048 deep with 31 scalars before each bracket" =
  expectEqual (wideArrayValue wideDepth 31) (wideArrayValue wideDepth 31)

test "equality compares an array 2048 deep with 64 scalars before each bracket" =
  expectEqual (wideArrayValue wideDepth 64) (wideArrayValue wideDepth 64)

test "equality compares an array 2048 deep with 200 scalars before each bracket" =
  expectEqual (wideArrayValue wideDepth 200) (wideArrayValue wideDepth 200)

test "equality compares an object 2048 deep with 5 scalar members before each bracket" =
  expectEqual (wideObjectValue wideDepth 5) (wideObjectValue wideDepth 5)

test "equality compares an object 2048 deep with 20 scalar members before each bracket" =
  expectEqual (wideObjectValue wideDepth 20) (wideObjectValue wideDepth 20)

test "equality compares an object 2048 deep with 31 scalar members before each bracket" =
  expectEqual (wideObjectValue wideDepth 31) (wideObjectValue wideDepth 31)

test "equality compares an object 2048 deep with 64 scalar members before each bracket" =
  expectEqual (wideObjectValue wideDepth 64) (wideObjectValue wideDepth 64)

test "equality compares an object 2048 deep with 80 scalar members before each bracket" =
  expectEqual (wideObjectValue wideDepth 80) (wideObjectValue wideDepth 80)

test "equality tells an array and an object 2048 deep from one level shorter" = expectAll
  [
    expectNotEqual
      (wideArrayValue wideDepth 20)
      (wideArrayValue (wideDepth - 1) 20),
    expectNotEqual
      (wideObjectValue wideDepth 20)
      (wideObjectValue (wideDepth - 1) 20),
  ]

-- Bracketed siblings: `w` one-member objects before each nested value. The
-- nested value is the level's last bracket, which a level descends into from
-- its own frame.

oneObjectText : String
oneObjectText = "{\"a\":1}"

-- `oneObjectText` as `pretty 0` writes it.
oneObjectPretty : String
oneObjectPretty = "{\n\"a\": 1\n}"

objectsArrayOpen : String
objectsArrayOpen =
  stringConcat ["[", join "," (replicate 16 oneObjectText), ","]

objectsArrayText : Int -> Int -> String
objectsArrayText d w =
  let open = stringConcat ["[", join "," (replicate w oneObjectText), ","]
  stringConcat [repeat d open, "1", repeat d "]"]

objectsArrayPretty : Int -> Int -> String
objectsArrayPretty d w =
  let open =
    stringConcat ["[\n", join ",\n" (replicate w oneObjectPretty), ",\n"]
  stringConcat [repeat d open, "1", repeat d "\n]"]

objectsArrayValue : Int -> Int -> Json
objectsArrayValue 0 _ = JInt 1
objectsArrayValue d w =
  JArray
    (arrayFromList
      (replicate w (jObject [("a", JInt 1)]) ++ [objectsArrayValue (d - 1) w]))

objectMember : String -> Int -> String
objectMember sib i = stringConcat ["\"k", intToString i, "\":", sib]

objectsObjectOpen : String
objectsObjectOpen = stringConcat [
  "{",
  join "," (map (objectMember oneObjectText) [1..=16]),
  ",\"n\":",
]

objectsObjectText : Int -> Int -> String
objectsObjectText d w =
  let members = join "," (map (objectMember oneObjectText) [1..=w])
  stringConcat [
    repeat d (stringConcat ["{", members, ",\"n\":"]),
    "1",
    repeat d "}",
  ]

objectsObjectPretty : Int -> Int -> String
objectsObjectPretty d w =
  let member i = stringConcat ["\"k", intToString i, "\": ", oneObjectPretty]
  let open = stringConcat ["{\n", join ",\n" (map member [1..=w]), ",\n\"n\": "]
  stringConcat [repeat d open, "1", repeat d "\n}"]

objectsObjectValue : Int -> Int -> Json
objectsObjectValue 0 _ = JInt 1
objectsObjectValue d w =
  JObject
    (arrayFromList
      (map
          (i => (stringConcat ["k", intToString i], jObject [("a", JInt 1)]))
          [1..=w]
        ++ [("n", objectsObjectValue (d - 1) w)]))

-- The objects beside the innermost nested value are one bracket deeper, so
-- the deepest text `parse` accepts is one level shorter.
test "parse reads an array 2047 deep with 16 objects before each bracket and refuses one 2048 deep" = expectAll
  [
    wideParseRowAt (wideDepth - 1) (d => objectsArrayText d 16) (at 16),
    expectEqual
      (tooDeepAt (levelsBefore (wideDepth - 1) objectsArrayOpen + 1))
      (parse (objectsArrayText wideDepth 16)),
  ]

test "parse reads an object 2047 deep with 16 object members before each bracket and refuses one 2048 deep" = expectAll
  [
    wideParseRowAt (wideDepth - 1) (d => objectsObjectText d 16) (get "n"),
    expectEqual
      (tooDeepAt
        (levelsBefore (wideDepth - 1) objectsObjectOpen
          + stringLength "{\"k1\":"))
      (parse (objectsObjectText wideDepth 16)),
  ]

test "stringify and pretty write an array 2048 deep with 16 objects before each bracket" =
  wideWriteRow
    (objectsArrayText wideDepth 16)
    (objectsArrayPretty wideDepth 16)
    (objectsArrayValue wideDepth 16)

test "stringify and pretty write an object 2048 deep with 16 object members before each bracket" =
  wideWriteRow
    (objectsObjectText wideDepth 16)
    (objectsObjectPretty wideDepth 16)
    (objectsObjectValue wideDepth 16)

test "equality compares an array and an object 2048 deep with 16 objects before each bracket" = expectAll
  [
    expectEqual
      (objectsArrayValue wideDepth 16)
      (objectsArrayValue wideDepth 16),
    expectEqual
      (objectsObjectValue wideDepth 16)
      (objectsObjectValue wideDepth 16),
  ]

-- Where a fault is. The columns below are counted by hand from the text:
-- the index of the character the fault is about, plus one.

faultAt : Int -> Int -> String -> Result String Json
faultAt line column why =
  Err
    (stringConcat [
      "line ",
      intToString line,
      ", column ",
      intToString column,
      ": ",
      why,
    ])

test "parse puts a wrong character at its own column" = expectAll [
  expectEqual (faultAt 1 4 "expected ',' or ']' in array") (parse "[1 2]"),
  expectEqual
    (faultAt 1 8 "expected ',' or '}' in object")
    (parse "{\"a\":1 \"b\":2}"),
  expectEqual (faultAt 1 2 "expected string key in object") (parse "{1:2}"),
  expectEqual (faultAt 1 6 "expected ':' after object key") (parse "{\"a\" 1}"),
  expectEqual (faultAt 1 1 "unexpected word 'nope'") (parse "nope"),
  expectEqual (faultAt 1 1 "unexpected word 'this'") (parse "this is not json"),
  expectEqual (faultAt 1 1 "unexpected word 'broken'") (parse "broken"),
  expectEqual (faultAt 1 1 "invalid literal, expected 'null'") (parse "nul"),
  expectEqual (faultAt 1 2 "invalid literal, expected 'true'") (parse "[tru]"),
  expectEqual
    (faultAt 1 5 "invalid literal, expected 'false'")
    (parse "[1, fals]"),
  expectEqual (faultAt 1 5 "unexpected character '?'") (parse "[1, ?]"),
]

test "parse puts trailing characters at the first one that is not whitespace" = expectAll
  [
    expectEqual
      (faultAt 1 5 "trailing characters after JSON value")
      (parse "[1] x"),
    expectEqual
      (faultAt 2 3 "trailing characters after JSON value")
      (parse "1 \n  x"),
  ]

test "parse puts what the text lacks at its end" = expectAll [
  expectEqual (faultAt 1 4 "unexpected end of input") (parse "[1,"),
  expectEqual (faultAt 1 6 "unexpected end of input") (parse "{\"a\":"),
  expectEqual (faultAt 1 2 "unexpected end of input") (parse "["),
  expectEqual (faultAt 1 5 "unterminated string") (parse "\"abc"),
  expectEqual (faultAt 1 3 "unterminated array") (parse "[1"),
  expectEqual (faultAt 1 4 "unterminated array") (parse "[1 "),
  expectEqual (faultAt 1 7 "unterminated object") (parse "{\"a\":1"),
  expectEqual (faultAt 1 2 "unterminated object") (parse "{"),
  expectEqual (faultAt 1 5 "unterminated object") (parse "{\"a\""),
  expectEqual (faultAt 1 4 "unterminated escape") (parse "\"a\\"),
]

test "parse puts a control character in a string at that character" = expectAll
  [
    expectEqual
      (faultAt 1 3 "unescaped control character in string")
      (parse "\"a\tb\""),
    expectEqual
      (faultAt 1 4 "unescaped control character in string")
      (parse "{\"k\t\": 1}"),
  ]

test "parse puts a bad escape at its backslash" = expectAll [
  expectEqual (faultAt 1 4 "invalid escape sequence") (parse "\"ab\\qc\""),
  expectEqual (faultAt 1 4 "invalid escape sequence") (parse "\"\\n\\q\""),
  expectEqual (faultAt 1 2 "invalid \\u escape") (parse "\"\\u12G4\""),
  expectEqual (faultAt 1 2 "invalid \\u escape") (parse "\"\\u12\""),
  expectEqual (faultAt 1 3 "invalid \\u escape") (parse "\"x\\uD834\""),
  expectEqual (faultAt 1 3 "invalid \\u escape") (parse "\"a\\uDC00\""),
  expectEqual (faultAt 1 2 "invalid \\u escape") (parse "\"\\uD834\\u0041\""),
]

test "parse puts a bad number at its first character" = expectAll [
  expectEqual (faultAt 1 1 "invalid number: no digits") (parse "-"),
  expectEqual (faultAt 1 2 "invalid number: no digits") (parse "[-]"),
  expectEqual
    (faultAt 1 1 "invalid number: no digits after decimal point")
    (parse "1."),
  expectEqual (faultAt 1 5 "invalid number: leading zero") (parse "[1, 01]"),
  expectEqual (faultAt 1 3 "invalid number: leading zero") (parse "[ -01]"),
  expectEqual (faultAt 1 1 "invalid number") (parse "1e"),
  expectEqual (faultAt 1 5 "invalid number") (parse "[0, -1e+]"),
  expectEqual
    (faultAt
      1
      2
      "number out of range: a number with a fraction or an exponent is at most 1.7976931348623157e308 in size")
    (parse "[1e400]"),
  expectEqual
    (faultAt
      1
      7
      "integer out of range: an integer is from -4611686018427387904 to 4611686018427387903")
    (parse "{\"a\": 4611686018427387904}"),
]

test "parse counts a line from the start of its text and ends it at a newline" = expectAll
  [
    expectEqual
      (faultAt 3 8 "unexpected character '?'")
      (parse "{\n  \"a\": 1,\n  \"b\": ?\n}"),
    expectEqual
      (faultAt 3 8 "unexpected character '?'")
      (parse "{\r\n  \"a\": 1,\r\n  \"b\": ?\r\n}"),
  ]

test "parse counts a carriage return and a tab as one character of their line" = expectAll
  [
    expectEqual
      (faultAt 1 7 "expected ',' or ']' in array")
      (parse "[1,\r2 x]"),
    expectEqual
      (faultAt 1 7 "expected ',' or ']' in array")
      (parse "[1,\t2 x]"),
    expectEqual (faultAt 2 1 "unexpected end of input") (parse "[1,\r\n"),
  ]

test "parse counts a character outside ASCII as one column" = expectAll [
  expectEqual (faultAt 1 6 "expected ',' or ']' in array") (parse "[\"é\" x]"),
  expectEqual (faultAt 1 6 "expected ',' or ']' in array") (parse "[\"😀\" x]"),
  expectEqual
    (faultAt 2 5 "expected ',' or ']' in array")
    (parse "[\"é\",\n\"😀\" x]"),
  expectEqual
    (faultAt 2 2 "trailing characters after JSON value")
    (parse "\"😀\"\n x"),
]

test "parse puts the end of an empty or blank text on its last line" = expectAll
  [
    expectEqual (faultAt 1 1 "unexpected end of input") (parse ""),
    expectEqual (faultAt 2 1 "unexpected end of input") (parse "\n"),
    expectEqual (faultAt 3 2 "unexpected end of input") (parse "  \n\n "),
  ]

test "parseLines gives the line and the column in that line" =
  expectEqual
    [
      Ok (JInt 1),
      faultAt 3 6 "expected ',' or ']' in array",
      Ok (JInt 4),
    ]
    (parseLines "1\n\n  [2 3]\n4")

test "parseLines gives a column on a third line with no blank line before it" =
  expectEqual
    [Ok (JInt 1), Ok (JInt 2), faultAt 3 3 "unexpected character 'x'"]
    (parseLines "1\n2\n  x")

test "parseLines counts characters, and a carriage return as one" = expectAll [
  expectEqual
    [
      Ok (JInt 1),
      Ok (JInt 2),
      faultAt 3 5 "trailing characters after JSON value",
    ]
    (parseLines "1\n2\n\"é\" x"),
  expectEqual [faultAt 1 5 "unexpected end of input"] (parseLines "[2,\r\n"),
]

test "parse and parseLines place a fault at the end of a long text at once" = expectAll
  [
    expectEqual
      (faultAt 1 200004 "trailing characters after JSON value")
      (parse (stringConcat [quoted (repeat 200000 "a"), " x"])),
    expectEqual
      (faultAt 1 200002 "unterminated string")
      (parse (stringConcat ["\"", repeat 200000 "a"])),
    expectEqual
      (faultAt 1 200001 "unexpected character 'x'")
      (parse (stringConcat [repeat 200000 " ", "x"])),
    expectEqual
      (faultAt 100001 1 "unexpected character 'x'")
      (parse (stringConcat [repeat 100000 "\n", "x"])),
    expectEqual
      [Ok (JInt 1), faultAt 2 60001 "unexpected character 'x'"]
      (parseLines (stringConcat ["1\n", repeat 60000 " ", "x"])),
  ]
# DESUGAR
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asArray" false) (mem "asNumber" false) (mem "asObject" false) (mem "at" false) (mem "atPath" false) (mem "get" false) (mem "jArray" false) (mem "jObject" false) (mem "parse" false) (mem "parseLines" false) (mem "pretty" false) (mem "stringify" false) (mem "stringifyLines" false))))
(DUse false (UseGroup ("list") ((mem "replicate" false) (mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "repeat" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectEqualLines" false) (mem "expectEqualText" false) (mem "expectErrContains" false) (mem "expectNotEqual" false) (mem "expectOkThen" false))))
(DTypeSig false "sample" (TyCon "Json"))
(DFunDef false "sample" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "items")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 10))) (EApp (EVar "JInt") (ELit (LInt 20))) (EApp (EVar "JInt") (ELit (LInt 30)))))) (ETuple (ELit (LString "s")) (EApp (EVar "JString") (ELit (LString "x"))))))) (ETuple (ELit (LString "7")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "n")) (EVar "JNull")) (ETuple (ELit (LString "i")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "f")) (EApp (EVar "JFloat") (ELit (LFloat 1.5)))) (ETuple (ELit (LString "b")) (EApp (EVar "JBool") (EVar "False"))))))
(DTypeSig false "pathErr" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))
(DFunDef false "pathErr" ((PVar "steps")) (EApp (EApp (EVar "atPath") (EVar "steps")) (EVar "sample")))
(DTest false "atPath of an empty path is the root" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "sample"))) (EApp (EApp (EVar "atPath") (EListLit)) (EVar "sample"))))
(DTest false "atPath follows keys and indexes" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 20))))) (EApp (EApp (EVar "atPath") (EListLit (ELit (LString "a")) (ELit (LString "items")) (ELit (LString "1")))) (EVar "sample"))))
(DTest false "atPath takes a digit key on an object as a key" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JBool") (EVar "True")))) (EApp (EApp (EVar "atPath") (EListLit (ELit (LString "7")))) (EVar "sample"))))
(DTest false "atPath names a missing key" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at a: no key \"b\"")))) (EApp (EVar "pathErr") (EListLit (ELit (LString "a")) (ELit (LString "b"))))))
(DTest false "atPath names an index out of range" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at a.items: index 5 out of range (3 elements)")))) (EApp (EVar "pathErr") (EListLit (ELit (LString "a")) (ELit (LString "items")) (ELit (LString "5"))))))
(DTest false "atPath names a step into a string" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at a.s: expected object or array, found string")))) (EApp (EVar "pathErr") (EListLit (ELit (LString "a")) (ELit (LString "s")) (ELit (LString "z"))))))
(DTest false "atPath names a step into each scalar" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at n: expected object or array, found null")))) (EApp (EVar "pathErr") (EListLit (ELit (LString "n")) (ELit (LString "z"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at b: expected object or array, found bool")))) (EApp (EVar "pathErr") (EListLit (ELit (LString "b")) (ELit (LString "z"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at i: expected object or array, found int")))) (EApp (EVar "pathErr") (EListLit (ELit (LString "i")) (ELit (LString "z"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at f: expected object or array, found float")))) (EApp (EVar "pathErr") (EListLit (ELit (LString "f")) (ELit (LString "z"))))))))
(DTest false "atPath names the root when the first step fails" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at <root>: no key \"zz\"")))) (EApp (EVar "pathErr") (EListLit (ELit (LString "zz"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at <root>: expected object or array, found int")))) (EApp (EApp (EVar "atPath") (EListLit (ELit (LString "x")))) (EApp (EVar "JInt") (ELit (LInt 1))))))))
(DTest false "atPath refuses a signed or zero-padded index" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectErrContains") (ELit (LString "at a.items: invalid array index \"-1\""))) (EApp (EVar "pathErr") (EListLit (ELit (LString "a")) (ELit (LString "items")) (ELit (LString "-1"))))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "at a.items: invalid array index \"01\""))) (EApp (EVar "pathErr") (EListLit (ELit (LString "a")) (ELit (LString "items")) (ELit (LString "01"))))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "at a.items: invalid array index \"\""))) (EApp (EVar "pathErr") (EListLit (ELit (LString "a")) (ELit (LString "items")) (ELit (LString ""))))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "at a.items: invalid array index \"x\""))) (EApp (EVar "pathErr") (EListLit (ELit (LString "a")) (ELit (LString "items")) (ELit (LString "x"))))))))
(DTest false "atPath accepts index zero" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 10))))) (EApp (EApp (EVar "atPath") (EListLit (ELit (LString "a")) (ELit (LString "items")) (ELit (LString "0")))) (EVar "sample"))))
(DTest false "asNumber converts an int and keeps a float" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LFloat 1.0)))) (EApp (EVar "asNumber") (EApp (EVar "JInt") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LFloat 1.5)))) (EApp (EVar "asNumber") (EApp (EVar "JFloat") (ELit (LFloat 1.5))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "asNumber") (EApp (EVar "JString") (ELit (LString "1"))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "asNumber") (EVar "JNull"))))))
(DTypeSig false "prettySource" (TyCon "String"))
(DFunDef false "prettySource" () (ELit (LString "{\"name\":\"caf\\u00e9 \\u65e5\\u672c\",\"empty_a\":[],\"empty_o\":{},\"nested\":[[],{\"k\":[1,null,true,false]},-5],\"floats\":[1.0,0.1,1e20,-0.0,1.5e-7,0.0001],\"ctl\":\"a\\nb\\t\\\"q\\\"\\\\ \\u0001 \\u001f\",\"k\":{\"x\":{\"y\":[]}}}")))
(DTypeSig false "withDoc" (TyFun (TyFun (TyCon "Json") (TyCon "Expectation")) (TyCon "Expectation")))
(DFunDef false "withDoc" ((PVar "k")) (EApp (EApp (EVar "expectOkThen") (EVar "k")) (EApp (EVar "parse") (EVar "prettySource"))))
(DTest false "pretty 2 matches Python indent=2" (EApp (EVar "withDoc") (ELam ((PVar "j")) (EApp (EApp (EVar "expectEqualText") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EListLit (ELit (LString "{")) (ELit (LString "  \"name\": \"café 日本\",")) (ELit (LString "  \"empty_a\": [],")) (ELit (LString "  \"empty_o\": {},")) (ELit (LString "  \"nested\": [")) (ELit (LString "    [],")) (ELit (LString "    {")) (ELit (LString "      \"k\": [")) (ELit (LString "        1,")) (ELit (LString "        null,")) (ELit (LString "        true,")) (ELit (LString "        false")) (ELit (LString "      ]")) (ELit (LString "    },")) (ELit (LString "    -5")) (ELit (LString "  ],")) (ELit (LString "  \"floats\": [")) (ELit (LString "    1.0,")) (ELit (LString "    0.1,")) (ELit (LString "    1e+20,")) (ELit (LString "    -0.0,")) (ELit (LString "    1.5e-07,")) (ELit (LString "    0.0001")) (ELit (LString "  ],")) (ELit (LString "  \"ctl\": \"a\\nb\\t\\\"q\\\"\\\\ \\u0001 \\u001f\",")) (ELit (LString "  \"k\": {")) (ELit (LString "    \"x\": {")) (ELit (LString "      \"y\": []")) (ELit (LString "    }")) (ELit (LString "  }")) (ELit (LString "}"))))) (EApp (EApp (EVar "pretty") (ELit (LInt 2))) (EVar "j"))))))
(DTest false "pretty 4 matches Python indent=4" (EApp (EVar "withDoc") (ELam ((PVar "j")) (EApp (EApp (EVar "expectEqualText") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EListLit (ELit (LString "{")) (ELit (LString "    \"name\": \"café 日本\",")) (ELit (LString "    \"empty_a\": [],")) (ELit (LString "    \"empty_o\": {},")) (ELit (LString "    \"nested\": [")) (ELit (LString "        [],")) (ELit (LString "        {")) (ELit (LString "            \"k\": [")) (ELit (LString "                1,")) (ELit (LString "                null,")) (ELit (LString "                true,")) (ELit (LString "                false")) (ELit (LString "            ]")) (ELit (LString "        },")) (ELit (LString "        -5")) (ELit (LString "    ],")) (ELit (LString "    \"floats\": [")) (ELit (LString "        1.0,")) (ELit (LString "        0.1,")) (ELit (LString "        1e+20,")) (ELit (LString "        -0.0,")) (ELit (LString "        1.5e-07,")) (ELit (LString "        0.0001")) (ELit (LString "    ],")) (ELit (LString "    \"ctl\": \"a\\nb\\t\\\"q\\\"\\\\ \\u0001 \\u001f\",")) (ELit (LString "    \"k\": {")) (ELit (LString "        \"x\": {")) (ELit (LString "            \"y\": []")) (ELit (LString "        }")) (ELit (LString "    }")) (ELit (LString "}"))))) (EApp (EApp (EVar "pretty") (ELit (LInt 4))) (EVar "j"))))))
(DTest false "pretty 0 breaks lines without indentation, as Python indent=0" (EApp (EVar "withDoc") (ELam ((PVar "j")) (EApp (EApp (EVar "expectEqualText") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EListLit (ELit (LString "{")) (ELit (LString "\"name\": \"café 日本\",")) (ELit (LString "\"empty_a\": [],")) (ELit (LString "\"empty_o\": {},")) (ELit (LString "\"nested\": [")) (ELit (LString "[],")) (ELit (LString "{")) (ELit (LString "\"k\": [")) (ELit (LString "1,")) (ELit (LString "null,")) (ELit (LString "true,")) (ELit (LString "false")) (ELit (LString "]")) (ELit (LString "},")) (ELit (LString "-5")) (ELit (LString "],")) (ELit (LString "\"floats\": [")) (ELit (LString "1.0,")) (ELit (LString "0.1,")) (ELit (LString "1e+20,")) (ELit (LString "-0.0,")) (ELit (LString "1.5e-07,")) (ELit (LString "0.0001")) (ELit (LString "],")) (ELit (LString "\"ctl\": \"a\\nb\\t\\\"q\\\"\\\\ \\u0001 \\u001f\",")) (ELit (LString "\"k\": {")) (ELit (LString "\"x\": {")) (ELit (LString "\"y\": []")) (ELit (LString "}")) (ELit (LString "}")) (ELit (LString "}"))))) (EApp (EApp (EVar "pretty") (ELit (LInt 0))) (EVar "j"))))))
(DTest false "pretty keeps empty containers inline and ends without a newline" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "[]"))) (EApp (EApp (EVar "pretty") (ELit (LInt 2))) (EApp (EVar "jArray") (EListLit)))) (EApp (EApp (EVar "expectEqual") (ELit (LString "{}"))) (EApp (EApp (EVar "pretty") (ELit (LInt 2))) (EApp (EVar "jObject") (EListLit)))) (EApp (EApp (EVar "expectEqual") (ELit (LString "[\n  1\n]"))) (EApp (EApp (EVar "pretty") (ELit (LInt 2))) (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))))))))))
(DTest false "parse reads back what pretty writes" (EApp (EVar "withDoc") (ELam ((PVar "j")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "j"))) (EApp (EVar "parse") (EApp (EApp (EVar "pretty") (ELit (LInt 2))) (EVar "j")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "j"))) (EApp (EVar "parse") (EApp (EApp (EVar "pretty") (ELit (LInt 0))) (EVar "j")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "j"))) (EApp (EVar "parse") (EApp (EApp (EVar "pretty") (ELit (LInt 8))) (EVar "j")))))))))
(DTest false "stringify and pretty write non-finite floats as null, and parse reads them back" (EBlock (DoLet false false (PVar "doc") (EApp (EVar "jArray") (EListLit (EApp (EVar "JFloat") (EBinOp "/" (ELit (LFloat 1.0)) (ELit (LFloat 0.0)))) (EApp (EVar "JFloat") (EBinOp "-" (ELit (LFloat 0.0)) (EBinOp "/" (ELit (LFloat 1.0)) (ELit (LFloat 0.0))))) (EApp (EVar "JFloat") (EBinOp "/" (ELit (LFloat 0.0)) (ELit (LFloat 0.0))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "[null,null,null]"))) (EApp (EVar "stringify") (EVar "doc"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "[\n  null,\n  null,\n  null\n]"))) (EApp (EApp (EVar "pretty") (ELit (LInt 2))) (EVar "doc"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "jArray") (EListLit (EVar "JNull") (EVar "JNull") (EVar "JNull"))))) (EApp (EVar "parse") (EApp (EVar "stringify") (EVar "doc")))))))))
(DTest false "parseLines numbers lines over the input, blank lines included" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 1)))) (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 2)))) (EApp (EVar "Err") (ELit (LString "line 5, column 4: unexpected end of input"))))) (EApp (EVar "parseLines") (ELit (LString "1\n\n  \n2\n[3,")))))
(DTest false "parseLines reads CRLF lines" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1))))))) (EApp (EVar "Ok") (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 2)))))))) (EApp (EVar "parseLines") (ELit (LString "{\"a\":1}\r\n\r\n[2]\r\n")))))
(DTest false "parseLines returns a bad line as an Err and goes on" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Err") (ELit (LString "line 1, column 1: unexpected character 'x'"))) (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 2)))))) (EApp (EVar "parseLines") (ELit (LString "x\n2\n")))))
(DTest false "parse names a character with no glyph by its code point" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Err") (ELit (LString "line 1, column 1: the text starts with a byte order mark (U+FEFF), which JSON does not allow"))) (EApp (EVar "Err") (ELit (LString "line 1, column 2: unexpected character U+FEFF"))) (EApp (EVar "Err") (ELit (LString "line 1, column 1: unexpected character U+0001"))) (EApp (EVar "Err") (ELit (LString "line 1, column 5: unexpected character U+007F"))) (EApp (EVar "Err") (ELit (LString "line 1, column 1: unexpected character 'x'"))))) (EListLit (EApp (EVar "parse") (ELit (LString "﻿{}"))) (EApp (EVar "parse") (ELit (LString "[﻿]"))) (EApp (EVar "parse") (ELit (LString "\u{01}"))) (EApp (EVar "parse") (ELit (LString "[1, ]"))) (EApp (EVar "parse") (ELit (LString "x"))))))
(DTest false "parseLines of nothing is empty" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "parseLines") (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "parseLines") (ELit (LString "\n \n\n")))))))
(DTest false "parseLines keeps a last line without a newline" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 1)))) (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 2)))))) (EApp (EVar "parseLines") (ELit (LString "1\n2")))))
(DTest false "stringifyLines ends each value with a newline" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "stringifyLines") (EListLit))) (EApp (EApp (EVar "expectEqual") (ELit (LString "1\n\"a\"\n"))) (EApp (EVar "stringifyLines") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))) (EApp (EVar "JString") (ELit (LString "a")))))))))
(DTest false "stringifyLines round-trips through parseLines" (EBlock (DoLet false false (PVar "js") (EListLit (EVar "JNull") (EApp (EVar "JInt") (ELit (LInt 3))) (EApp (EVar "JString") (ELit (LString "a\nb"))) (EApp (EVar "jArray") (EListLit (EApp (EVar "JBool") (EVar "True")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "k")) (EApp (EVar "JFloat") (ELit (LFloat 2.5)))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (EVar "Ok")) (EVar "js"))) (EApp (EVar "parseLines") (EApp (EVar "stringifyLines") (EVar "js")))))))
(DTest false "parse rejects a leading zero before a digit" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectErrContains") (ELit (LString "leading zero"))) (EApp (EVar "parse") (ELit (LString "01")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "leading zero"))) (EApp (EVar "parse") (ELit (LString "-01")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "leading zero"))) (EApp (EVar "parse") (ELit (LString "00")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "leading zero"))) (EApp (EVar "parse") (ELit (LString "01.5")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "leading zero"))) (EApp (EVar "parse") (ELit (LString "[1, 007]")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "leading zero"))) (EApp (EVar "parse") (ELit (LString "{\"a\": 01700000060}")))))))
(DTest false "parse rejects a fraction with no digits" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectErrContains") (ELit (LString "no digits after decimal point"))) (EApp (EVar "parse") (ELit (LString "1.")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "no digits after decimal point"))) (EApp (EVar "parse") (ELit (LString "-2.")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "no digits after decimal point"))) (EApp (EVar "parse") (ELit (LString "[1.e5]")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "no digits after decimal point"))) (EApp (EVar "parse") (ELit (LString "{\"a\": 1.}")))))))
(DTest false "parse still reads a fraction with digits" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JFloat") (ELit (LFloat 1.5))))) (EApp (EVar "parse") (ELit (LString "1.5")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JFloat") (ELit (LFloat 100000.0))))) (EApp (EVar "parse") (ELit (LString "1e5")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JFloat") (ELit (LFloat 100000.0))))) (EApp (EVar "parse") (ELit (LString "1.0e5")))))))
(DTest false "atPath tells a dotted key from two steps" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at \"x.y\": no key \"q\"")))) (EApp (EApp (EVar "atPath") (EListLit (ELit (LString "x.y")) (ELit (LString "q")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "x.y")) (EApp (EVar "jObject") (EListLit))))))))
(DTest false "atPath tells an empty key from the root" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at \"\": no key \"q\"")))) (EApp (EApp (EVar "atPath") (EListLit (ELit (LString "")) (ELit (LString "q")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "")) (EApp (EVar "jObject") (EListLit))))))))
(DTest false "atPath prints plain steps unquoted" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at x.y: no key \"q\"")))) (EApp (EApp (EVar "atPath") (EListLit (ELit (LString "x")) (ELit (LString "y")) (ELit (LString "q")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "x")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "y")) (EApp (EVar "jObject") (EListLit)))))))))))
(DTest false "parse still reads zero in its valid forms" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 0))))) (EApp (EVar "parse") (ELit (LString "0")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 0))))) (EApp (EVar "parse") (ELit (LString "-0")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JFloat") (ELit (LFloat 0.5))))) (EApp (EVar "parse") (ELit (LString "0.5")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JFloat") (ELit (LFloat 0.0))))) (EApp (EVar "parse") (ELit (LString "0e1")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JFloat") (EUnOp "-" (ELit (LFloat 0.5)))))) (EApp (EVar "parse") (ELit (LString "-0.5")))))))
(DTest false "parse rejects an unescaped control character in a string" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectErrContains") (ELit (LString "control character"))) (EApp (EVar "parse") (ELit (LString "\"a\tb\"")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "control character"))) (EApp (EVar "parse") (ELit (LString "\"a\nb\"")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "control character"))) (EApp (EVar "parse") (ELit (LString "\"a\rb\"")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "control character"))) (EApp (EVar "parse") (ELit (LString "\"a\0b\"")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "control character"))) (EApp (EVar "parse") (ELit (LString "\"a\u{1f}b\"")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "control character"))) (EApp (EVar "parse") (ELit (LString "{\"k\t\": 1}")))))))
(DTest false "parse still reads escaped control characters and a space" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (ELit (LString "a\tb"))))) (EApp (EVar "parse") (ELit (LString "\"a\\tb\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (ELit (LString "a\u{01}b"))))) (EApp (EVar "parse") (ELit (LString "\"a\\u0001b\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (ELit (LString "a b"))))) (EApp (EVar "parse") (ELit (LString "\"a b\"")))))))
(DTypeSig false "nestedArrays" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "nestedArrays" ((PVar "n")) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "n")) (ELit (LString "["))) (EApp (EApp (EVar "repeat") (EVar "n")) (ELit (LString "]"))))))
(DTypeSig false "nestedObjects" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "nestedObjects" ((PVar "n")) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (ELit (LString "{\"a\":"))) (ELit (LString "{}")) (EApp (EApp (EVar "repeat") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (ELit (LString "}"))))))
(DTypeSig false "nestedMixed" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nestedMixed" ((PVar "k") (PVar "innermost")) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "k")) (ELit (LString "[{\"a\":"))) (EVar "innermost") (EApp (EApp (EVar "repeat") (EVar "k")) (ELit (LString "}]"))))))
(DTypeSig false "tooDeepAt" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))
(DFunDef false "tooDeepAt" ((PVar "column")) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "line 1, column ")) (EApp (EVar "intToString") (EVar "column")) (ELit (LString ": nesting deeper than 2048 levels"))))))
(DTypeSig false "readsBack" (TyFun (TyCon "String") (TyCon "Expectation")))
(DFunDef false "readsBack" ((PVar "s")) (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "j")) (EApp (EApp (EVar "expectEqualText") (EVar "s")) (EApp (EVar "stringify") (EVar "j"))))) (EApp (EVar "parse") (EVar "s"))))
(DTest false "parse accepts an array nested exactly 2048 deep" (EApp (EVar "readsBack") (EApp (EVar "nestedArrays") (ELit (LInt 2048)))))
(DTest false "parse accepts an object nested exactly 2048 deep" (EApp (EVar "readsBack") (EApp (EVar "nestedObjects") (ELit (LInt 2048)))))
(DTest false "parse accepts a mixed array and object nest exactly 2048 deep" (EApp (EVar "readsBack") (EApp (EApp (EVar "nestedMixed") (ELit (LInt 1024))) (ELit (LString "null")))))
(DTypeSig false "prettyNested" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "prettyNested" ((PVar "depth")) (EBlock (DoLet false false (PVar "levels") (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "depth") (ELit (LInt 2))) true)) (DoExpr (EApp (EVar "stringConcat") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EBinOp "++" (ELit (LString "[\n")) (EApp (EApp (EVar "repeat") (EBinOp "*" (ELit (LInt 2)) (EBinOp "+" (EVar "d") (ELit (LInt 1))))) (ELit (LString " ")))))) (EVar "levels")) (EListLit (ELit (LString "[]")))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EBinOp "++" (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EVar "repeat") (EBinOp "*" (ELit (LInt 2)) (EVar "d"))) (ELit (LString " ")))) (ELit (LString "]"))))) (EApp (EVar "reverse") (EVar "levels"))))))))
(DTest false "pretty writes an array at the deepest nesting parse accepts" (EBlock (DoLet false false (PVar "depth") (ELit (LInt 2048))) (DoExpr (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "j")) (EBlock (DoLet false false (PVar "want") (EApp (EVar "prettyNested") (EVar "depth"))) (DoLet false false (PVar "got") (EApp (EApp (EVar "pretty") (ELit (LInt 2))) (EVar "j"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "stringLength") (EVar "want"))) (EApp (EVar "stringLength") (EVar "got"))) (EApp (EApp (EVar "expectEqualText") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 64))) (EVar "want"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 64))) (EVar "got"))) (EApp (EApp (EVar "expectEqualText") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EApp (EVar "stringLength") (EVar "want")) (ELit (LInt 64)))) (EApp (EVar "stringLength") (EVar "want"))) (EVar "want"))) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EApp (EVar "stringLength") (EVar "got")) (ELit (LInt 64)))) (EApp (EVar "stringLength") (EVar "got"))) (EVar "got"))))))))) (EApp (EVar "parse") (EApp (EVar "nestedArrays") (EVar "depth")))))))
(DTest false "parse refuses an array nested 2049 deep" (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (ELit (LInt 2049)))) (EApp (EVar "parse") (EApp (EVar "nestedArrays") (ELit (LInt 2049))))))
(DTest false "parse refuses an object nested 2049 deep" (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (ELit (LInt 10241)))) (EApp (EVar "parse") (EApp (EVar "nestedObjects") (ELit (LInt 2049))))))
(DTest false "parse refuses a mixed array and object nest 2049 deep" (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (ELit (LInt 6145)))) (EApp (EVar "parse") (EApp (EApp (EVar "nestedMixed") (ELit (LInt 1024))) (ELit (LString "[null]"))))))
(DTest false "parse counts a bracket before it is read to the end" (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (ELit (LInt 2049)))) (EApp (EVar "parse") (EApp (EApp (EVar "repeat") (ELit (LInt 2049))) (ELit (LString "["))))))
(DTest false "parse does not count brackets inside a string as nesting" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 2049))) (ELit (LString "[")))))))) (EApp (EVar "parse") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[\"")) (EApp (EApp (EVar "repeat") (ELit (LInt 2049))) (ELit (LString "["))) (ELit (LString "\"]")))))))
(DTest false "parse counts depth along a path, not over siblings" (EApp (EVar "readsBack") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "replicate") (ELit (LInt 5))) (EApp (EVar "nestedArrays") (ELit (LInt 2047))))) (ELit (LString "]"))))))
(DTest false "parse returns the refusal for a value nested 100000 deep" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (ELit (LInt 2049)))) (EApp (EVar "parse") (EApp (EVar "nestedArrays") (ELit (LInt 100000))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (ELit (LInt 10241)))) (EApp (EVar "parse") (EApp (EVar "nestedObjects") (ELit (LInt 100000))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (ELit (LInt 2049)))) (EApp (EVar "parse") (EApp (EApp (EVar "repeat") (ELit (LInt 100000))) (ELit (LString "["))))))))
(DTest false "parseLines refuses only the line nested over 2048 deep" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (EApp (EVar "nestedArrays") (ELit (LInt 2048)))) (EApp (EVar "Err") (ELit (LString "line 3, column 2049: nesting deeper than 2048 levels"))) (EApp (EVar "Ok") (ELit (LString "[2]"))))) (EApp (EApp (EVar "map") (EApp (EVar "map") (EVar "stringify"))) (EApp (EVar "parseLines") (EApp (EVar "stringConcat") (EListLit (EApp (EVar "nestedArrays") (ELit (LInt 2048))) (ELit (LString "\n\n")) (EApp (EVar "nestedArrays") (ELit (LInt 2049))) (ELit (LString "\n[2]"))))))))
(DTypeSig false "flatArray" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "flatArray" ((PVar "n")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "replicate") (EVar "n")) (ELit (LString "1")))) (ELit (LString "]")))))
(DTypeSig false "memberText" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "memberText" ((PVar "i")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"k")) (EApp (EVar "intToString") (EVar "i")) (ELit (LString "\":")) (EApp (EVar "intToString") (EVar "i")))))
(DTypeSig false "flatObject" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "flatObject" ((PVar "n")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "{")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "memberText")) (ERangeList (ELit (LInt 1)) (EVar "n") true))) (ELit (LString "}")))))
(DTypeSig false "quoted" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "quoted" ((PVar "body")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"")) (EVar "body") (ELit (LString "\"")))))
(DTypeSig false "ones" (TyFun (TyCon "Int") (TyCon "Json")))
(DFunDef false "ones" ((PVar "n")) (EApp (EVar "JArray") (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam (PWild) (EApp (EVar "JInt") (ELit (LInt 1)))))))
(DTypeSig false "keyed" (TyFun (TyCon "Int") (TyCon "Json")))
(DFunDef false "keyed" ((PVar "n")) (EApp (EVar "JObject") (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (ETuple (EApp (EVar "stringConcat") (EListLit (ELit (LString "k")) (EApp (EVar "intToString") (EVar "i")))) (EApp (EVar "JInt") (EVar "i")))))))
(DTypeSig false "lastIsTwo" (TyFun (TyCon "Int") (TyCon "Json")))
(DFunDef false "lastIsTwo" ((PVar "n")) (EApp (EVar "JArray") (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (EApp (EVar "JInt") (EIf (EBinOp "==" (EVar "i") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (ELit (LInt 2)) (ELit (LInt 1))))))))
(DTypeSig false "rowCount" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int")))
(DFunDef false "rowCount" ((PVar "rows")) (EApp (EVar "arrayLength") (EApp (EVar "arrayFromList") (EVar "rows"))))
(DTest false "parse reads a flat array of 8000 elements" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "j")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 8000)))) (EApp (EApp (EVar "map") (EVar "arrayLength")) (EApp (EVar "asArray") (EVar "j")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "JInt") (ELit (LInt 1))))) (EApp (EApp (EVar "at") (ELit (LInt 7999))) (EVar "j"))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "at") (ELit (LInt 8000))) (EVar "j"))))))) (EApp (EVar "parse") (EApp (EVar "flatArray") (ELit (LInt 8000))))))
(DTest false "parse reads a flat array of 100000 elements" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "j")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 100000)))) (EApp (EApp (EVar "map") (EVar "arrayLength")) (EApp (EVar "asArray") (EVar "j")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "JInt") (ELit (LInt 7))))) (EApp (EApp (EVar "at") (ELit (LInt 99999))) (EVar "j"))))))) (EApp (EVar "parse") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "replicate") (ELit (LInt 99999))) (ELit (LString "1")))) (ELit (LString ",7]")))))))
(DTest false "parse reads an object of 4000 members" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "j")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 4000)))) (EApp (EApp (EVar "map") (EVar "arrayLength")) (EApp (EVar "asObject") (EVar "j")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "JInt") (ELit (LInt 4000))))) (EApp (EApp (EVar "get") (ELit (LString "k4000"))) (EVar "j"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "JInt") (ELit (LInt 1))))) (EApp (EApp (EVar "get") (ELit (LString "k1"))) (EVar "j"))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "get") (ELit (LString "k4001"))) (EVar "j"))))))) (EApp (EVar "parse") (EApp (EVar "flatObject") (ELit (LInt 4000))))))
(DTest false "parse reads a string of 10002 characters" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 10002))) (ELit (LString "a")))))) (EApp (EVar "parse") (EApp (EVar "quoted") (EApp (EApp (EVar "repeat") (ELit (LInt 10002))) (ELit (LString "a")))))))
(DTest false "parse reads a string of 200000 characters" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 200000))) (ELit (LString "a")))))) (EApp (EVar "parse") (EApp (EVar "quoted") (EApp (EApp (EVar "repeat") (ELit (LInt 200000))) (ELit (LString "a")))))))
(DTest false "parse reads 30000 escapes in one string" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "\n")))))) (EApp (EVar "parse") (EApp (EVar "quoted") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "\\n")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "A")))))) (EApp (EVar "parse") (EApp (EVar "quoted") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "\\u0041")))))))))
(DTest false "parse joins the runs and escapes of a string in order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "\"\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (ELit (LString "\n"))))) (EApp (EVar "parse") (ELit (LString "\"\\n\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (ELit (LString "\n\tx"))))) (EApp (EVar "parse") (ELit (LString "\"\\n\\tx\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (ELit (LString "ab\"cd\\"))))) (EApp (EVar "parse") (ELit (LString "\"ab\\\"cd\\\\\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (ELit (LString "日\n本é"))))) (EApp (EVar "parse") (ELit (LString "\"日\\n本é\"")))))))
(DTest false "parse reads 600 runs and escapes in turn" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 600))) (ELit (LString "ab\n")))))) (EApp (EVar "parse") (EApp (EVar "quoted") (EApp (EApp (EVar "repeat") (ELit (LInt 600))) (ELit (LString "ab\\n")))))))
(DTest false "parse names what cuts a string short after an escape" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectErrContains") (ELit (LString "unterminated string"))) (EApp (EVar "parse") (ELit (LString "\"a\\nb")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "unterminated escape"))) (EApp (EVar "parse") (ELit (LString "\"a\\")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "control character"))) (EApp (EVar "parse") (ELit (LString "\"a\\nb\tc\"")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "invalid escape"))) (EApp (EVar "parse") (ELit (LString "\"ab\\qc\"")))))))
(DTest false "parse skips 600000 spaces before a value" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 1))))) (EApp (EVar "parse") (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (ELit (LInt 600000))) (ELit (LString " "))) (ELit (LString "1")))))))
(DTest false "parse skips 300000 spaces on both sides of an element" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))))))) (EApp (EVar "parse") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "repeat") (ELit (LInt 300000))) (ELit (LString " "))) (ELit (LString "1")) (EApp (EApp (EVar "repeat") (ELit (LInt 300000))) (ELit (LString " "))) (ELit (LString "]")))))))
(DTypeSig false "floatOutOfRange" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))
(DFunDef false "floatOutOfRange" ((PVar "column")) (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (EVar "column")) (ELit (LString "number out of range: a number with a fraction or an exponent is at most 1.7976931348623157e308 in size"))))
(DTest false "a number too large for a float is refused, and one too small is zero" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "floatOutOfRange") (ELit (LInt 1)))) (EApp (EVar "parse") (ELit (LString "1e400")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "floatOutOfRange") (ELit (LInt 1)))) (EApp (EVar "parse") (ELit (LString "-1e400")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "floatOutOfRange") (ELit (LInt 10)))) (EApp (EVar "parse") (ELit (LString "{\"big\": [123456789.0e301]}")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JFloat") (ELit (LFloat 1.7976931348623157e+308))))) (EApp (EVar "parse") (ELit (LString "1.7976931348623157e308")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JFloat") (ELit (LFloat 0.0))))) (EApp (EVar "parse") (ELit (LString "1e-400")))))))
(DTypeSig false "outOfRange" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))
(DFunDef false "outOfRange" ((PVar "column")) (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (EVar "column")) (ELit (LString "integer out of range: an integer is from -4611686018427387904 to 4611686018427387903"))))
(DTest false "an integer is read exactly up to the ends of Int, and refused past them" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JInt") (EVar "intMaxBound")))) (EApp (EVar "parse") (ELit (LString "4611686018427387903")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JInt") (EVar "intMinBound")))) (EApp (EVar "parse") (ELit (LString "-4611686018427387904")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "outOfRange") (ELit (LInt 1)))) (EApp (EVar "parse") (ELit (LString "4611686018427387904")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "outOfRange") (ELit (LInt 1)))) (EApp (EVar "parse") (ELit (LString "-4611686018427387905")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "outOfRange") (ELit (LInt 9)))) (EApp (EVar "parse") (ELit (LString "{\"id\": [18446744073709551615]}")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JFloat") (ELit (LFloat 4.611686018427388e+18))))) (EApp (EVar "parse") (ELit (LString "4611686018427387904.0")))))))
(DTest false "parse reads a number of 100000 digits" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "outOfRange") (ELit (LInt 1)))) (EApp (EVar "parse") (EApp (EApp (EVar "repeat") (ELit (LInt 100000))) (ELit (LString "7"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "jArray") (EListLit (EApp (EVar "JFloat") (ELit (LFloat 0.0))) (EApp (EVar "JInt") (ELit (LInt 2))))))) (EApp (EVar "parse") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[0.")) (EApp (EApp (EVar "repeat") (ELit (LInt 100000))) (ELit (LString "0"))) (ELit (LString "5,2]")))))))))
(DTest false "parseLines reads one line of 60000 characters" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 60000))) (ELit (LString "a"))))))) (EApp (EVar "parseLines") (EApp (EVar "quoted") (EApp (EApp (EVar "repeat") (ELit (LInt 60000))) (ELit (LString "a")))))))
(DTest false "parseLines reads 30000 lines" (EBlock (DoLet false false (PVar "rows") (EApp (EVar "parseLines") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "replicate") (ELit (LInt 30000))) (ELit (LString "1")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 30000))) (EApp (EVar "rowCount") (EVar "rows"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 1))))) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 29999))) (EApp (EVar "arrayFromList") (EVar "rows")))))))))
(DTest false "parseLines numbers the last of 30000 lines" (EBlock (DoLet false false (PVar "rows") (EApp (EVar "parseLines") (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "replicate") (ELit (LInt 29999))) (ELit (LString "1")))) (ELit (LString "\nx")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 30000))) (EApp (EVar "rowCount") (EVar "rows"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 30000, column 1: unexpected character 'x'")))) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 29999))) (EApp (EVar "arrayFromList") (EVar "rows")))))))))
(DTest false "parseLines skips 30000 blank lines and a blank line of 60000 spaces" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "rowCount") (EApp (EVar "parseLines") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "\n")))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "rowCount") (EApp (EVar "parseLines") (EApp (EApp (EVar "repeat") (ELit (LInt 60000))) (ELit (LString " ")))))))))
(DTest false "stringify writes an array of 30000 elements and parse reads it back" (EBlock (DoLet false false (PVar "text") (EApp (EVar "stringify") (EApp (EVar "ones") (ELit (LInt 30000))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 60001))) (EApp (EVar "stringLength") (EVar "text"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "ones") (ELit (LInt 30000))))) (EApp (EVar "parse") (EVar "text"))))))))
(DTest false "stringify writes an object of 4000 members and parse reads it back" (EBlock (DoLet false false (PVar "text") (EApp (EVar "stringify") (EApp (EVar "keyed") (ELit (LInt 4000))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqualText") (ELit (LString "{\"k0\":0,\"k1\":1"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 14))) (EVar "text"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "keyed") (ELit (LInt 4000))))) (EApp (EVar "parse") (EVar "text"))))))))
(DTest false "stringify writes a string of 30000 characters" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 30002))) (EApp (EVar "stringLength") (EApp (EVar "stringify") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "a"))))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 60002))) (EApp (EVar "stringLength") (EApp (EVar "stringify") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "\n"))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "\n")))))) (EApp (EVar "parse") (EApp (EVar "stringify") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "\n"))))))))))
(DTest false "pretty writes an array of 30000 elements and parse reads it back" (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "pretty") (ELit (LInt 2))) (EApp (EVar "ones") (ELit (LInt 30000))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 150002))) (EApp (EVar "stringLength") (EVar "text"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "ones") (ELit (LInt 30000))))) (EApp (EVar "parse") (EVar "text"))))))))
(DTest false "pretty writes an object of 4000 members and parse reads it back" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "keyed") (ELit (LInt 4000))))) (EApp (EVar "parse") (EApp (EApp (EVar "pretty") (ELit (LInt 2))) (EApp (EVar "keyed") (ELit (LInt 4000)))))))
(DTest false "stringifyLines writes 30000 values and parseLines reads them back" (EBlock (DoLet false false (PVar "text") (EApp (EVar "stringifyLines") (EApp (EApp (EVar "replicate") (ELit (LInt 30000))) (EApp (EVar "JInt") (ELit (LInt 1)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 60000))) (EApp (EVar "stringLength") (EVar "text"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 30000))) (EApp (EVar "rowCount") (EApp (EVar "parseLines") (EVar "text")))))))))
(DTest false "get finds the last key of an object of 30000 members" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "JInt") (ELit (LInt 29999))))) (EApp (EApp (EVar "get") (ELit (LString "k29999"))) (EApp (EVar "keyed") (ELit (LInt 30000))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "get") (ELit (LString "k30000"))) (EApp (EVar "keyed") (ELit (LInt 30000))))))))
(DTest false "equality compares arrays and objects of 30000 members" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "ones") (ELit (LInt 30000)))) (EApp (EVar "ones") (ELit (LInt 30000)))) (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "ones") (ELit (LInt 30000)))) (EApp (EVar "lastIsTwo") (ELit (LInt 30000)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "keyed") (ELit (LInt 30000)))) (EApp (EVar "keyed") (ELit (LInt 30000)))) (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "keyed") (ELit (LInt 30000)))) (EApp (EVar "keyed") (ELit (LInt 29999)))))))
(DTest false "atPath reads index 29999 and refuses a step of 30000 digits" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 1))))) (EApp (EApp (EVar "atPath") (EListLit (ELit (LString "29999")))) (EApp (EVar "ones") (ELit (LInt 30000))))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "invalid array index"))) (EApp (EApp (EVar "atPath") (EListLit (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "0"))))) (EApp (EVar "ones") (ELit (LInt 30000))))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "invalid array index"))) (EApp (EApp (EVar "atPath") (EListLit (EApp (EVar "stringConcat") (EListLit (ELit (LString "1")) (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "0"))))))) (EApp (EVar "ones") (ELit (LInt 30000))))))))
(DTypeSig false "wideDepth" (TyCon "Int"))
(DFunDef false "wideDepth" () (ELit (LInt 2048)))
(DTypeSig false "wideArrayOpen" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "wideArrayOpen" ((PVar "w")) (EIf (EBinOp "==" (EVar "w") (ELit (LInt 0))) (ELit (LString "[")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "replicate") (EVar "w")) (ELit (LString "0")))) (ELit (LString ","))))))
(DTypeSig false "memberZero" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "memberZero" ((PVar "i")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"k")) (EApp (EVar "intToString") (EVar "i")) (ELit (LString "\":0")))))
(DTypeSig false "wideObjectOpen" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "wideObjectOpen" ((PVar "w")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "{")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "memberZero")) (ERangeList (ELit (LInt 1)) (EVar "w") true))) (EIf (EBinOp "==" (EVar "w") (ELit (LInt 0))) (ELit (LString "")) (ELit (LString ","))) (ELit (LString "\"n\":")))))
(DTypeSig false "levelsBefore" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "levelsBefore" ((PVar "n") (PVar "open")) (EBinOp "+" (EBinOp "*" (EVar "n") (EApp (EVar "stringLength") (EVar "open"))) (ELit (LInt 1))))
(DTypeSig false "wideArrayText" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "wideArrayText" ((PVar "d") (PVar "w")) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "d")) (EApp (EVar "wideArrayOpen") (EVar "w"))) (ELit (LString "1")) (EApp (EApp (EVar "repeat") (EVar "d")) (ELit (LString "]"))))))
(DTypeSig false "wideObjectText" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "wideObjectText" ((PVar "d") (PVar "w")) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "d")) (EApp (EVar "wideObjectOpen") (EVar "w"))) (ELit (LString "1")) (EApp (EApp (EVar "repeat") (EVar "d")) (ELit (LString "}"))))))
(DTypeSig false "wideArrayPretty" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "wideArrayPretty" ((PVar "d") (PVar "w")) (EBlock (DoLet false false (PVar "open") (EIf (EBinOp "==" (EVar "w") (ELit (LInt 0))) (ELit (LString "[\n")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[\n")) (EApp (EApp (EVar "join") (ELit (LString ",\n"))) (EApp (EApp (EVar "replicate") (EVar "w")) (ELit (LString "0")))) (ELit (LString ",\n")))))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "d")) (EVar "open")) (ELit (LString "1")) (EApp (EApp (EVar "repeat") (EVar "d")) (ELit (LString "\n]"))))))))
(DTypeSig false "wideObjectPretty" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "wideObjectPretty" ((PVar "d") (PVar "w")) (EBlock (DoLet false false (PVar "scalars") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"k")) (EApp (EVar "intToString") (EVar "i")) (ELit (LString "\": 0")))))) (ERangeList (ELit (LInt 1)) (EVar "w") true))) (DoLet false false (PVar "open") (EApp (EVar "stringConcat") (EListLit (ELit (LString "{\n")) (EApp (EApp (EVar "join") (ELit (LString ",\n"))) (EVar "scalars")) (EIf (EBinOp "==" (EVar "w") (ELit (LInt 0))) (ELit (LString "")) (ELit (LString ",\n"))) (ELit (LString "\"n\": "))))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "d")) (EVar "open")) (ELit (LString "1")) (EApp (EApp (EVar "repeat") (EVar "d")) (ELit (LString "\n}"))))))))
(DTypeSig false "wideArrayValue" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "wideArrayValue" ((PLit (LInt 0)) PWild) (EApp (EVar "JInt") (ELit (LInt 1))))
(DFunDef false "wideArrayValue" ((PVar "d") (PVar "w")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EBinOp "++" (EApp (EApp (EVar "replicate") (EVar "w")) (EApp (EVar "JInt") (ELit (LInt 0)))) (EListLit (EApp (EApp (EVar "wideArrayValue") (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EVar "w")))))))
(DTypeSig false "wideObjectValue" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "wideObjectValue" ((PLit (LInt 0)) PWild) (EApp (EVar "JInt") (ELit (LInt 1))))
(DFunDef false "wideObjectValue" ((PVar "d") (PVar "w")) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EApp (EVar "stringConcat") (EListLit (ELit (LString "k")) (EApp (EVar "intToString") (EVar "i")))) (EApp (EVar "JInt") (ELit (LInt 0)))))) (ERangeList (ELit (LInt 1)) (EVar "w") true)) (EListLit (ETuple (ELit (LString "n")) (EApp (EApp (EVar "wideObjectValue") (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EVar "w"))))))))
(DTypeSig false "wideInnermost" (TyFun (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Json"))) (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Json"))))))
(DFunDef false "wideInnermost" (PWild (PLit (LInt 0)) (PVar "j")) (EApp (EVar "Some") (EVar "j")))
(DFunDef false "wideInnermost" ((PVar "down") (PVar "levels") (PVar "j")) (EMatch (EApp (EVar "down") (EVar "j")) (arm (PCon "Some" (PVar "inner")) () (EApp (EApp (EApp (EVar "wideInnermost") (EVar "down")) (EBinOp "-" (EVar "levels") (ELit (LInt 1)))) (EVar "inner"))) (arm (PCon "None") () (EVar "None"))))
(DTypeSig false "wideParseRow" (TyFun (TyFun (TyCon "Int") (TyCon "String")) (TyFun (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Json"))) (TyCon "Expectation"))))
(DFunDef false "wideParseRow" ((PVar "text") (PVar "down")) (EApp (EApp (EApp (EVar "wideParseRowAt") (EVar "wideDepth")) (EVar "text")) (EVar "down")))
(DTypeSig false "wideParseRowAt" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyCon "String")) (TyFun (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Json"))) (TyCon "Expectation")))))
(DFunDef false "wideParseRowAt" ((PVar "depth") (PVar "text") (PVar "down")) (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "j")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "JInt") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "wideInnermost") (EVar "down")) (EVar "depth")) (EVar "j"))))) (EApp (EVar "parse") (EApp (EVar "text") (EVar "depth")))))
(DTypeSig false "wideWriteRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Expectation")))))
(DFunDef false "wideWriteRow" ((PVar "compact") (PVar "spread") (PVar "j")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqualLines") (EVar "compact")) (EApp (EVar "stringify") (EVar "j"))) (EApp (EApp (EVar "expectEqualLines") (EVar "spread")) (EApp (EApp (EVar "pretty") (ELit (LInt 0))) (EVar "j"))))))
(DTest false "parse reads an array 2048 deep with 5 scalars before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideArrayText") (EVar "d")) (ELit (LInt 5))))) (EApp (EVar "at") (ELit (LInt 5)))))
(DTest false "parse reads an array 2048 deep with 20 scalars before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideArrayText") (EVar "d")) (ELit (LInt 20))))) (EApp (EVar "at") (ELit (LInt 20)))))
(DTest false "parse reads an array 2048 deep with 31 scalars before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideArrayText") (EVar "d")) (ELit (LInt 31))))) (EApp (EVar "at") (ELit (LInt 31)))))
(DTest false "parse reads an array 2048 deep with 64 scalars before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideArrayText") (EVar "d")) (ELit (LInt 64))))) (EApp (EVar "at") (ELit (LInt 64)))))
(DTest false "parse reads an array 2048 deep with 200 scalars before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideArrayText") (EVar "d")) (ELit (LInt 200))))) (EApp (EVar "at") (ELit (LInt 200)))))
(DTest false "parse reads an object 2048 deep with 5 scalar members before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideObjectText") (EVar "d")) (ELit (LInt 5))))) (EApp (EVar "get") (ELit (LString "n")))))
(DTest false "parse reads an object 2048 deep with 20 scalar members before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideObjectText") (EVar "d")) (ELit (LInt 20))))) (EApp (EVar "get") (ELit (LString "n")))))
(DTest false "parse reads an object 2048 deep with 31 scalar members before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideObjectText") (EVar "d")) (ELit (LInt 31))))) (EApp (EVar "get") (ELit (LString "n")))))
(DTest false "parse reads an object 2048 deep with 64 scalar members before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideObjectText") (EVar "d")) (ELit (LInt 64))))) (EApp (EVar "get") (ELit (LString "n")))))
(DTest false "parse reads an object 2048 deep with 80 scalar members before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideObjectText") (EVar "d")) (ELit (LInt 80))))) (EApp (EVar "get") (ELit (LString "n")))))
(DTest false "parse refuses an array and an object 2049 deep with 5 scalars before each bracket" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (EApp (EApp (EVar "levelsBefore") (EVar "wideDepth")) (EApp (EVar "wideArrayOpen") (ELit (LInt 5)))))) (EApp (EVar "parse") (EApp (EApp (EVar "wideArrayText") (EBinOp "+" (EVar "wideDepth") (ELit (LInt 1)))) (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (EApp (EApp (EVar "levelsBefore") (EVar "wideDepth")) (EApp (EVar "wideObjectOpen") (ELit (LInt 5)))))) (EApp (EVar "parse") (EApp (EApp (EVar "wideObjectText") (EBinOp "+" (EVar "wideDepth") (ELit (LInt 1)))) (ELit (LInt 5))))))))
(DTest false "parse refuses an array and an object 2049 deep with 31 scalars before each bracket" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (EApp (EApp (EVar "levelsBefore") (EVar "wideDepth")) (EApp (EVar "wideArrayOpen") (ELit (LInt 31)))))) (EApp (EVar "parse") (EApp (EApp (EVar "wideArrayText") (EBinOp "+" (EVar "wideDepth") (ELit (LInt 1)))) (ELit (LInt 31))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (EApp (EApp (EVar "levelsBefore") (EVar "wideDepth")) (EApp (EVar "wideObjectOpen") (ELit (LInt 31)))))) (EApp (EVar "parse") (EApp (EApp (EVar "wideObjectText") (EBinOp "+" (EVar "wideDepth") (ELit (LInt 1)))) (ELit (LInt 31))))))))
(DTest false "stringify and pretty write an array 2048 deep with 5 scalars before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideArrayText") (EVar "wideDepth")) (ELit (LInt 5)))) (EApp (EApp (EVar "wideArrayPretty") (EVar "wideDepth")) (ELit (LInt 5)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 5)))))
(DTest false "stringify and pretty write an array 2048 deep with 20 scalars before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideArrayText") (EVar "wideDepth")) (ELit (LInt 20)))) (EApp (EApp (EVar "wideArrayPretty") (EVar "wideDepth")) (ELit (LInt 20)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 20)))))
(DTest false "stringify and pretty write an array 2048 deep with 31 scalars before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideArrayText") (EVar "wideDepth")) (ELit (LInt 31)))) (EApp (EApp (EVar "wideArrayPretty") (EVar "wideDepth")) (ELit (LInt 31)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 31)))))
(DTest false "stringify and pretty write an array 2048 deep with 64 scalars before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideArrayText") (EVar "wideDepth")) (ELit (LInt 64)))) (EApp (EApp (EVar "wideArrayPretty") (EVar "wideDepth")) (ELit (LInt 64)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 64)))))
(DTest false "stringify and pretty write an array 2048 deep with 200 scalars before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideArrayText") (EVar "wideDepth")) (ELit (LInt 200)))) (EApp (EApp (EVar "wideArrayPretty") (EVar "wideDepth")) (ELit (LInt 200)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 200)))))
(DTest false "stringify and pretty write an object 2048 deep with 5 scalar members before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideObjectText") (EVar "wideDepth")) (ELit (LInt 5)))) (EApp (EApp (EVar "wideObjectPretty") (EVar "wideDepth")) (ELit (LInt 5)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 5)))))
(DTest false "stringify and pretty write an object 2048 deep with 20 scalar members before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideObjectText") (EVar "wideDepth")) (ELit (LInt 20)))) (EApp (EApp (EVar "wideObjectPretty") (EVar "wideDepth")) (ELit (LInt 20)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 20)))))
(DTest false "stringify and pretty write an object 2048 deep with 31 scalar members before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideObjectText") (EVar "wideDepth")) (ELit (LInt 31)))) (EApp (EApp (EVar "wideObjectPretty") (EVar "wideDepth")) (ELit (LInt 31)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 31)))))
(DTest false "stringify and pretty write an object 2048 deep with 64 scalar members before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideObjectText") (EVar "wideDepth")) (ELit (LInt 64)))) (EApp (EApp (EVar "wideObjectPretty") (EVar "wideDepth")) (ELit (LInt 64)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 64)))))
(DTest false "stringify and pretty write an object 2048 deep with 80 scalar members before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideObjectText") (EVar "wideDepth")) (ELit (LInt 80)))) (EApp (EApp (EVar "wideObjectPretty") (EVar "wideDepth")) (ELit (LInt 80)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 80)))))
(DTest false "equality compares an array 2048 deep with 5 scalars before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 5)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 5)))))
(DTest false "equality compares an array 2048 deep with 20 scalars before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 20)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 20)))))
(DTest false "equality compares an array 2048 deep with 31 scalars before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 31)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 31)))))
(DTest false "equality compares an array 2048 deep with 64 scalars before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 64)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 64)))))
(DTest false "equality compares an array 2048 deep with 200 scalars before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 200)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 200)))))
(DTest false "equality compares an object 2048 deep with 5 scalar members before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 5)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 5)))))
(DTest false "equality compares an object 2048 deep with 20 scalar members before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 20)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 20)))))
(DTest false "equality compares an object 2048 deep with 31 scalar members before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 31)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 31)))))
(DTest false "equality compares an object 2048 deep with 64 scalar members before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 64)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 64)))))
(DTest false "equality compares an object 2048 deep with 80 scalar members before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 80)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 80)))))
(DTest false "equality tells an array and an object 2048 deep from one level shorter" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectNotEqual") (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 20)))) (EApp (EApp (EVar "wideArrayValue") (EBinOp "-" (EVar "wideDepth") (ELit (LInt 1)))) (ELit (LInt 20)))) (EApp (EApp (EVar "expectNotEqual") (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 20)))) (EApp (EApp (EVar "wideObjectValue") (EBinOp "-" (EVar "wideDepth") (ELit (LInt 1)))) (ELit (LInt 20)))))))
(DTypeSig false "oneObjectText" (TyCon "String"))
(DFunDef false "oneObjectText" () (ELit (LString "{\"a\":1}")))
(DTypeSig false "oneObjectPretty" (TyCon "String"))
(DFunDef false "oneObjectPretty" () (ELit (LString "{\n\"a\": 1\n}")))
(DTypeSig false "objectsArrayOpen" (TyCon "String"))
(DFunDef false "objectsArrayOpen" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "replicate") (ELit (LInt 16))) (EVar "oneObjectText"))) (ELit (LString ",")))))
(DTypeSig false "objectsArrayText" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "objectsArrayText" ((PVar "d") (PVar "w")) (EBlock (DoLet false false (PVar "open") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "replicate") (EVar "w")) (EVar "oneObjectText"))) (ELit (LString ","))))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "d")) (EVar "open")) (ELit (LString "1")) (EApp (EApp (EVar "repeat") (EVar "d")) (ELit (LString "]"))))))))
(DTypeSig false "objectsArrayPretty" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "objectsArrayPretty" ((PVar "d") (PVar "w")) (EBlock (DoLet false false (PVar "open") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[\n")) (EApp (EApp (EVar "join") (ELit (LString ",\n"))) (EApp (EApp (EVar "replicate") (EVar "w")) (EVar "oneObjectPretty"))) (ELit (LString ",\n"))))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "d")) (EVar "open")) (ELit (LString "1")) (EApp (EApp (EVar "repeat") (EVar "d")) (ELit (LString "\n]"))))))))
(DTypeSig false "objectsArrayValue" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "objectsArrayValue" ((PLit (LInt 0)) PWild) (EApp (EVar "JInt") (ELit (LInt 1))))
(DFunDef false "objectsArrayValue" ((PVar "d") (PVar "w")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EBinOp "++" (EApp (EApp (EVar "replicate") (EVar "w")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1))))))) (EListLit (EApp (EApp (EVar "objectsArrayValue") (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EVar "w")))))))
(DTypeSig false "objectMember" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "objectMember" ((PVar "sib") (PVar "i")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"k")) (EApp (EVar "intToString") (EVar "i")) (ELit (LString "\":")) (EVar "sib"))))
(DTypeSig false "objectsObjectOpen" (TyCon "String"))
(DFunDef false "objectsObjectOpen" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "{")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "map") (EApp (EVar "objectMember") (EVar "oneObjectText"))) (ERangeList (ELit (LInt 1)) (ELit (LInt 16)) true))) (ELit (LString ",\"n\":")))))
(DTypeSig false "objectsObjectText" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "objectsObjectText" ((PVar "d") (PVar "w")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "map") (EApp (EVar "objectMember") (EVar "oneObjectText"))) (ERangeList (ELit (LInt 1)) (EVar "w") true)))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "d")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "{")) (EVar "members") (ELit (LString ",\"n\":"))))) (ELit (LString "1")) (EApp (EApp (EVar "repeat") (EVar "d")) (ELit (LString "}"))))))))
(DTypeSig false "objectsObjectPretty" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "objectsObjectPretty" ((PVar "d") (PVar "w")) (EBlock (DoLet false true (PVar "member") (ELam ((PVar "i")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"k")) (EApp (EVar "intToString") (EVar "i")) (ELit (LString "\": ")) (EVar "oneObjectPretty"))))) (DoLet false false (PVar "open") (EApp (EVar "stringConcat") (EListLit (ELit (LString "{\n")) (EApp (EApp (EVar "join") (ELit (LString ",\n"))) (EApp (EApp (EVar "map") (EVar "member")) (ERangeList (ELit (LInt 1)) (EVar "w") true))) (ELit (LString ",\n\"n\": "))))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "d")) (EVar "open")) (ELit (LString "1")) (EApp (EApp (EVar "repeat") (EVar "d")) (ELit (LString "\n}"))))))))
(DTypeSig false "objectsObjectValue" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "objectsObjectValue" ((PLit (LInt 0)) PWild) (EApp (EVar "JInt") (ELit (LInt 1))))
(DFunDef false "objectsObjectValue" ((PVar "d") (PVar "w")) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EApp (EVar "stringConcat") (EListLit (ELit (LString "k")) (EApp (EVar "intToString") (EVar "i")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1))))))))) (ERangeList (ELit (LInt 1)) (EVar "w") true)) (EListLit (ETuple (ELit (LString "n")) (EApp (EApp (EVar "objectsObjectValue") (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EVar "w"))))))))
(DTest false "parse reads an array 2047 deep with 16 objects before each bracket and refuses one 2048 deep" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EApp (EVar "wideParseRowAt") (EBinOp "-" (EVar "wideDepth") (ELit (LInt 1)))) (ELam ((PVar "d")) (EApp (EApp (EVar "objectsArrayText") (EVar "d")) (ELit (LInt 16))))) (EApp (EVar "at") (ELit (LInt 16)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (EBinOp "+" (EApp (EApp (EVar "levelsBefore") (EBinOp "-" (EVar "wideDepth") (ELit (LInt 1)))) (EVar "objectsArrayOpen")) (ELit (LInt 1))))) (EApp (EVar "parse") (EApp (EApp (EVar "objectsArrayText") (EVar "wideDepth")) (ELit (LInt 16))))))))
(DTest false "parse reads an object 2047 deep with 16 object members before each bracket and refuses one 2048 deep" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EApp (EVar "wideParseRowAt") (EBinOp "-" (EVar "wideDepth") (ELit (LInt 1)))) (ELam ((PVar "d")) (EApp (EApp (EVar "objectsObjectText") (EVar "d")) (ELit (LInt 16))))) (EApp (EVar "get") (ELit (LString "n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (EBinOp "+" (EApp (EApp (EVar "levelsBefore") (EBinOp "-" (EVar "wideDepth") (ELit (LInt 1)))) (EVar "objectsObjectOpen")) (EApp (EVar "stringLength") (ELit (LString "{\"k1\":")))))) (EApp (EVar "parse") (EApp (EApp (EVar "objectsObjectText") (EVar "wideDepth")) (ELit (LInt 16))))))))
(DTest false "stringify and pretty write an array 2048 deep with 16 objects before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "objectsArrayText") (EVar "wideDepth")) (ELit (LInt 16)))) (EApp (EApp (EVar "objectsArrayPretty") (EVar "wideDepth")) (ELit (LInt 16)))) (EApp (EApp (EVar "objectsArrayValue") (EVar "wideDepth")) (ELit (LInt 16)))))
(DTest false "stringify and pretty write an object 2048 deep with 16 object members before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "objectsObjectText") (EVar "wideDepth")) (ELit (LInt 16)))) (EApp (EApp (EVar "objectsObjectPretty") (EVar "wideDepth")) (ELit (LInt 16)))) (EApp (EApp (EVar "objectsObjectValue") (EVar "wideDepth")) (ELit (LInt 16)))))
(DTest false "equality compares an array and an object 2048 deep with 16 objects before each bracket" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "objectsArrayValue") (EVar "wideDepth")) (ELit (LInt 16)))) (EApp (EApp (EVar "objectsArrayValue") (EVar "wideDepth")) (ELit (LInt 16)))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "objectsObjectValue") (EVar "wideDepth")) (ELit (LInt 16)))) (EApp (EApp (EVar "objectsObjectValue") (EVar "wideDepth")) (ELit (LInt 16)))))))
(DTypeSig false "faultAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))))
(DFunDef false "faultAt" ((PVar "line") (PVar "column") (PVar "why")) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString ", column ")) (EApp (EVar "intToString") (EVar "column")) (ELit (LString ": ")) (EVar "why")))))
(DTest false "parse puts a wrong character at its own column" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 4))) (ELit (LString "expected ',' or ']' in array")))) (EApp (EVar "parse") (ELit (LString "[1 2]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 8))) (ELit (LString "expected ',' or '}' in object")))) (EApp (EVar "parse") (ELit (LString "{\"a\":1 \"b\":2}")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "expected string key in object")))) (EApp (EVar "parse") (ELit (LString "{1:2}")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 6))) (ELit (LString "expected ':' after object key")))) (EApp (EVar "parse") (ELit (LString "{\"a\" 1}")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LString "unexpected word 'nope'")))) (EApp (EVar "parse") (ELit (LString "nope")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LString "unexpected word 'this'")))) (EApp (EVar "parse") (ELit (LString "this is not json")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LString "unexpected word 'broken'")))) (EApp (EVar "parse") (ELit (LString "broken")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LString "invalid literal, expected 'null'")))) (EApp (EVar "parse") (ELit (LString "nul")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "invalid literal, expected 'true'")))) (EApp (EVar "parse") (ELit (LString "[tru]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 5))) (ELit (LString "invalid literal, expected 'false'")))) (EApp (EVar "parse") (ELit (LString "[1, fals]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 5))) (ELit (LString "unexpected character '?'")))) (EApp (EVar "parse") (ELit (LString "[1, ?]")))))))
(DTest false "parse puts trailing characters at the first one that is not whitespace" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 5))) (ELit (LString "trailing characters after JSON value")))) (EApp (EVar "parse") (ELit (LString "[1] x")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 2))) (ELit (LInt 3))) (ELit (LString "trailing characters after JSON value")))) (EApp (EVar "parse") (ELit (LString "1 \n  x")))))))
(DTest false "parse puts what the text lacks at its end" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 4))) (ELit (LString "unexpected end of input")))) (EApp (EVar "parse") (ELit (LString "[1,")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 6))) (ELit (LString "unexpected end of input")))) (EApp (EVar "parse") (ELit (LString "{\"a\":")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "unexpected end of input")))) (EApp (EVar "parse") (ELit (LString "[")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 5))) (ELit (LString "unterminated string")))) (EApp (EVar "parse") (ELit (LString "\"abc")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 3))) (ELit (LString "unterminated array")))) (EApp (EVar "parse") (ELit (LString "[1")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 4))) (ELit (LString "unterminated array")))) (EApp (EVar "parse") (ELit (LString "[1 ")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 7))) (ELit (LString "unterminated object")))) (EApp (EVar "parse") (ELit (LString "{\"a\":1")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "unterminated object")))) (EApp (EVar "parse") (ELit (LString "{")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 5))) (ELit (LString "unterminated object")))) (EApp (EVar "parse") (ELit (LString "{\"a\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 4))) (ELit (LString "unterminated escape")))) (EApp (EVar "parse") (ELit (LString "\"a\\")))))))
(DTest false "parse puts a control character in a string at that character" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 3))) (ELit (LString "unescaped control character in string")))) (EApp (EVar "parse") (ELit (LString "\"a\tb\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 4))) (ELit (LString "unescaped control character in string")))) (EApp (EVar "parse") (ELit (LString "{\"k\t\": 1}")))))))
(DTest false "parse puts a bad escape at its backslash" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 4))) (ELit (LString "invalid escape sequence")))) (EApp (EVar "parse") (ELit (LString "\"ab\\qc\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 4))) (ELit (LString "invalid escape sequence")))) (EApp (EVar "parse") (ELit (LString "\"\\n\\q\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "invalid \\u escape")))) (EApp (EVar "parse") (ELit (LString "\"\\u12G4\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "invalid \\u escape")))) (EApp (EVar "parse") (ELit (LString "\"\\u12\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 3))) (ELit (LString "invalid \\u escape")))) (EApp (EVar "parse") (ELit (LString "\"x\\uD834\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 3))) (ELit (LString "invalid \\u escape")))) (EApp (EVar "parse") (ELit (LString "\"a\\uDC00\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "invalid \\u escape")))) (EApp (EVar "parse") (ELit (LString "\"\\uD834\\u0041\"")))))))
(DTest false "parse puts a bad number at its first character" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LString "invalid number: no digits")))) (EApp (EVar "parse") (ELit (LString "-")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "invalid number: no digits")))) (EApp (EVar "parse") (ELit (LString "[-]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LString "invalid number: no digits after decimal point")))) (EApp (EVar "parse") (ELit (LString "1.")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 5))) (ELit (LString "invalid number: leading zero")))) (EApp (EVar "parse") (ELit (LString "[1, 01]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 3))) (ELit (LString "invalid number: leading zero")))) (EApp (EVar "parse") (ELit (LString "[ -01]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LString "invalid number")))) (EApp (EVar "parse") (ELit (LString "1e")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 5))) (ELit (LString "invalid number")))) (EApp (EVar "parse") (ELit (LString "[0, -1e+]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "number out of range: a number with a fraction or an exponent is at most 1.7976931348623157e308 in size")))) (EApp (EVar "parse") (ELit (LString "[1e400]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 7))) (ELit (LString "integer out of range: an integer is from -4611686018427387904 to 4611686018427387903")))) (EApp (EVar "parse") (ELit (LString "{\"a\": 4611686018427387904}")))))))
(DTest false "parse counts a line from the start of its text and ends it at a newline" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 3))) (ELit (LInt 8))) (ELit (LString "unexpected character '?'")))) (EApp (EVar "parse") (ELit (LString "{\n  \"a\": 1,\n  \"b\": ?\n}")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 3))) (ELit (LInt 8))) (ELit (LString "unexpected character '?'")))) (EApp (EVar "parse") (ELit (LString "{\r\n  \"a\": 1,\r\n  \"b\": ?\r\n}")))))))
(DTest false "parse counts a carriage return and a tab as one character of their line" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 7))) (ELit (LString "expected ',' or ']' in array")))) (EApp (EVar "parse") (ELit (LString "[1,\r2 x]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 7))) (ELit (LString "expected ',' or ']' in array")))) (EApp (EVar "parse") (ELit (LString "[1,\t2 x]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 2))) (ELit (LInt 1))) (ELit (LString "unexpected end of input")))) (EApp (EVar "parse") (ELit (LString "[1,\r\n")))))))
(DTest false "parse counts a character outside ASCII as one column" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 6))) (ELit (LString "expected ',' or ']' in array")))) (EApp (EVar "parse") (ELit (LString "[\"é\" x]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 6))) (ELit (LString "expected ',' or ']' in array")))) (EApp (EVar "parse") (ELit (LString "[\"😀\" x]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 2))) (ELit (LInt 5))) (ELit (LString "expected ',' or ']' in array")))) (EApp (EVar "parse") (ELit (LString "[\"é\",\n\"😀\" x]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 2))) (ELit (LInt 2))) (ELit (LString "trailing characters after JSON value")))) (EApp (EVar "parse") (ELit (LString "\"😀\"\n x")))))))
(DTest false "parse puts the end of an empty or blank text on its last line" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LString "unexpected end of input")))) (EApp (EVar "parse") (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 2))) (ELit (LInt 1))) (ELit (LString "unexpected end of input")))) (EApp (EVar "parse") (ELit (LString "\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 3))) (ELit (LInt 2))) (ELit (LString "unexpected end of input")))) (EApp (EVar "parse") (ELit (LString "  \n\n ")))))))
(DTest false "parseLines gives the line and the column in that line" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 3))) (ELit (LInt 6))) (ELit (LString "expected ',' or ']' in array"))) (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 4)))))) (EApp (EVar "parseLines") (ELit (LString "1\n\n  [2 3]\n4")))))
(DTest false "parseLines gives a column on a third line with no blank line before it" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 1)))) (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 2)))) (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 3))) (ELit (LInt 3))) (ELit (LString "unexpected character 'x'"))))) (EApp (EVar "parseLines") (ELit (LString "1\n2\n  x")))))
(DTest false "parseLines counts characters, and a carriage return as one" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 1)))) (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 2)))) (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LString "trailing characters after JSON value"))))) (EApp (EVar "parseLines") (ELit (LString "1\n2\n\"é\" x")))) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 5))) (ELit (LString "unexpected end of input"))))) (EApp (EVar "parseLines") (ELit (LString "[2,\r\n")))))))
(DTest false "parse and parseLines place a fault at the end of a long text at once" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 200004))) (ELit (LString "trailing characters after JSON value")))) (EApp (EVar "parse") (EApp (EVar "stringConcat") (EListLit (EApp (EVar "quoted") (EApp (EApp (EVar "repeat") (ELit (LInt 200000))) (ELit (LString "a")))) (ELit (LString " x")))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 200002))) (ELit (LString "unterminated string")))) (EApp (EVar "parse") (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"")) (EApp (EApp (EVar "repeat") (ELit (LInt 200000))) (ELit (LString "a"))))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 200001))) (ELit (LString "unexpected character 'x'")))) (EApp (EVar "parse") (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (ELit (LInt 200000))) (ELit (LString " "))) (ELit (LString "x")))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 100001))) (ELit (LInt 1))) (ELit (LString "unexpected character 'x'")))) (EApp (EVar "parse") (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (ELit (LInt 100000))) (ELit (LString "\n"))) (ELit (LString "x")))))) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 2))) (ELit (LInt 60001))) (ELit (LString "unexpected character 'x'"))))) (EApp (EVar "parseLines") (EApp (EVar "stringConcat") (EListLit (ELit (LString "1\n")) (EApp (EApp (EVar "repeat") (ELit (LInt 60000))) (ELit (LString " "))) (ELit (LString "x")))))))))
# MARK
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asArray" false) (mem "asNumber" false) (mem "asObject" false) (mem "at" false) (mem "atPath" false) (mem "get" false) (mem "jArray" false) (mem "jObject" false) (mem "parse" false) (mem "parseLines" false) (mem "pretty" false) (mem "stringify" false) (mem "stringifyLines" false))))
(DUse false (UseGroup ("list") ((mem "replicate" false) (mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "repeat" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectEqualLines" false) (mem "expectEqualText" false) (mem "expectErrContains" false) (mem "expectNotEqual" false) (mem "expectOkThen" false))))
(DTypeSig false "sample" (TyCon "Json"))
(DFunDef false "sample" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "items")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 10))) (EApp (EVar "JInt") (ELit (LInt 20))) (EApp (EVar "JInt") (ELit (LInt 30)))))) (ETuple (ELit (LString "s")) (EApp (EVar "JString") (ELit (LString "x"))))))) (ETuple (ELit (LString "7")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "n")) (EVar "JNull")) (ETuple (ELit (LString "i")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "f")) (EApp (EVar "JFloat") (ELit (LFloat 1.5)))) (ETuple (ELit (LString "b")) (EApp (EVar "JBool") (EVar "False"))))))
(DTypeSig false "pathErr" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))
(DFunDef false "pathErr" ((PVar "steps")) (EApp (EApp (EVar "atPath") (EVar "steps")) (EVar "sample")))
(DTest false "atPath of an empty path is the root" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "sample"))) (EApp (EApp (EVar "atPath") (EListLit)) (EVar "sample"))))
(DTest false "atPath follows keys and indexes" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 20))))) (EApp (EApp (EVar "atPath") (EListLit (ELit (LString "a")) (ELit (LString "items")) (ELit (LString "1")))) (EVar "sample"))))
(DTest false "atPath takes a digit key on an object as a key" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JBool") (EVar "True")))) (EApp (EApp (EVar "atPath") (EListLit (ELit (LString "7")))) (EVar "sample"))))
(DTest false "atPath names a missing key" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at a: no key \"b\"")))) (EApp (EVar "pathErr") (EListLit (ELit (LString "a")) (ELit (LString "b"))))))
(DTest false "atPath names an index out of range" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at a.items: index 5 out of range (3 elements)")))) (EApp (EVar "pathErr") (EListLit (ELit (LString "a")) (ELit (LString "items")) (ELit (LString "5"))))))
(DTest false "atPath names a step into a string" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at a.s: expected object or array, found string")))) (EApp (EVar "pathErr") (EListLit (ELit (LString "a")) (ELit (LString "s")) (ELit (LString "z"))))))
(DTest false "atPath names a step into each scalar" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at n: expected object or array, found null")))) (EApp (EVar "pathErr") (EListLit (ELit (LString "n")) (ELit (LString "z"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at b: expected object or array, found bool")))) (EApp (EVar "pathErr") (EListLit (ELit (LString "b")) (ELit (LString "z"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at i: expected object or array, found int")))) (EApp (EVar "pathErr") (EListLit (ELit (LString "i")) (ELit (LString "z"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at f: expected object or array, found float")))) (EApp (EVar "pathErr") (EListLit (ELit (LString "f")) (ELit (LString "z"))))))))
(DTest false "atPath names the root when the first step fails" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at <root>: no key \"zz\"")))) (EApp (EVar "pathErr") (EListLit (ELit (LString "zz"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at <root>: expected object or array, found int")))) (EApp (EApp (EVar "atPath") (EListLit (ELit (LString "x")))) (EApp (EVar "JInt") (ELit (LInt 1))))))))
(DTest false "atPath refuses a signed or zero-padded index" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectErrContains") (ELit (LString "at a.items: invalid array index \"-1\""))) (EApp (EVar "pathErr") (EListLit (ELit (LString "a")) (ELit (LString "items")) (ELit (LString "-1"))))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "at a.items: invalid array index \"01\""))) (EApp (EVar "pathErr") (EListLit (ELit (LString "a")) (ELit (LString "items")) (ELit (LString "01"))))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "at a.items: invalid array index \"\""))) (EApp (EVar "pathErr") (EListLit (ELit (LString "a")) (ELit (LString "items")) (ELit (LString ""))))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "at a.items: invalid array index \"x\""))) (EApp (EVar "pathErr") (EListLit (ELit (LString "a")) (ELit (LString "items")) (ELit (LString "x"))))))))
(DTest false "atPath accepts index zero" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 10))))) (EApp (EApp (EVar "atPath") (EListLit (ELit (LString "a")) (ELit (LString "items")) (ELit (LString "0")))) (EVar "sample"))))
(DTest false "asNumber converts an int and keeps a float" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LFloat 1.0)))) (EApp (EVar "asNumber") (EApp (EVar "JInt") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LFloat 1.5)))) (EApp (EVar "asNumber") (EApp (EVar "JFloat") (ELit (LFloat 1.5))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "asNumber") (EApp (EVar "JString") (ELit (LString "1"))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "asNumber") (EVar "JNull"))))))
(DTypeSig false "prettySource" (TyCon "String"))
(DFunDef false "prettySource" () (ELit (LString "{\"name\":\"caf\\u00e9 \\u65e5\\u672c\",\"empty_a\":[],\"empty_o\":{},\"nested\":[[],{\"k\":[1,null,true,false]},-5],\"floats\":[1.0,0.1,1e20,-0.0,1.5e-7,0.0001],\"ctl\":\"a\\nb\\t\\\"q\\\"\\\\ \\u0001 \\u001f\",\"k\":{\"x\":{\"y\":[]}}}")))
(DTypeSig false "withDoc" (TyFun (TyFun (TyCon "Json") (TyCon "Expectation")) (TyCon "Expectation")))
(DFunDef false "withDoc" ((PVar "k")) (EApp (EApp (EVar "expectOkThen") (EVar "k")) (EApp (EVar "parse") (EVar "prettySource"))))
(DTest false "pretty 2 matches Python indent=2" (EApp (EVar "withDoc") (ELam ((PVar "j")) (EApp (EApp (EVar "expectEqualText") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EListLit (ELit (LString "{")) (ELit (LString "  \"name\": \"café 日本\",")) (ELit (LString "  \"empty_a\": [],")) (ELit (LString "  \"empty_o\": {},")) (ELit (LString "  \"nested\": [")) (ELit (LString "    [],")) (ELit (LString "    {")) (ELit (LString "      \"k\": [")) (ELit (LString "        1,")) (ELit (LString "        null,")) (ELit (LString "        true,")) (ELit (LString "        false")) (ELit (LString "      ]")) (ELit (LString "    },")) (ELit (LString "    -5")) (ELit (LString "  ],")) (ELit (LString "  \"floats\": [")) (ELit (LString "    1.0,")) (ELit (LString "    0.1,")) (ELit (LString "    1e+20,")) (ELit (LString "    -0.0,")) (ELit (LString "    1.5e-07,")) (ELit (LString "    0.0001")) (ELit (LString "  ],")) (ELit (LString "  \"ctl\": \"a\\nb\\t\\\"q\\\"\\\\ \\u0001 \\u001f\",")) (ELit (LString "  \"k\": {")) (ELit (LString "    \"x\": {")) (ELit (LString "      \"y\": []")) (ELit (LString "    }")) (ELit (LString "  }")) (ELit (LString "}"))))) (EApp (EApp (EVar "pretty") (ELit (LInt 2))) (EVar "j"))))))
(DTest false "pretty 4 matches Python indent=4" (EApp (EVar "withDoc") (ELam ((PVar "j")) (EApp (EApp (EVar "expectEqualText") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EListLit (ELit (LString "{")) (ELit (LString "    \"name\": \"café 日本\",")) (ELit (LString "    \"empty_a\": [],")) (ELit (LString "    \"empty_o\": {},")) (ELit (LString "    \"nested\": [")) (ELit (LString "        [],")) (ELit (LString "        {")) (ELit (LString "            \"k\": [")) (ELit (LString "                1,")) (ELit (LString "                null,")) (ELit (LString "                true,")) (ELit (LString "                false")) (ELit (LString "            ]")) (ELit (LString "        },")) (ELit (LString "        -5")) (ELit (LString "    ],")) (ELit (LString "    \"floats\": [")) (ELit (LString "        1.0,")) (ELit (LString "        0.1,")) (ELit (LString "        1e+20,")) (ELit (LString "        -0.0,")) (ELit (LString "        1.5e-07,")) (ELit (LString "        0.0001")) (ELit (LString "    ],")) (ELit (LString "    \"ctl\": \"a\\nb\\t\\\"q\\\"\\\\ \\u0001 \\u001f\",")) (ELit (LString "    \"k\": {")) (ELit (LString "        \"x\": {")) (ELit (LString "            \"y\": []")) (ELit (LString "        }")) (ELit (LString "    }")) (ELit (LString "}"))))) (EApp (EApp (EVar "pretty") (ELit (LInt 4))) (EVar "j"))))))
(DTest false "pretty 0 breaks lines without indentation, as Python indent=0" (EApp (EVar "withDoc") (ELam ((PVar "j")) (EApp (EApp (EVar "expectEqualText") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EListLit (ELit (LString "{")) (ELit (LString "\"name\": \"café 日本\",")) (ELit (LString "\"empty_a\": [],")) (ELit (LString "\"empty_o\": {},")) (ELit (LString "\"nested\": [")) (ELit (LString "[],")) (ELit (LString "{")) (ELit (LString "\"k\": [")) (ELit (LString "1,")) (ELit (LString "null,")) (ELit (LString "true,")) (ELit (LString "false")) (ELit (LString "]")) (ELit (LString "},")) (ELit (LString "-5")) (ELit (LString "],")) (ELit (LString "\"floats\": [")) (ELit (LString "1.0,")) (ELit (LString "0.1,")) (ELit (LString "1e+20,")) (ELit (LString "-0.0,")) (ELit (LString "1.5e-07,")) (ELit (LString "0.0001")) (ELit (LString "],")) (ELit (LString "\"ctl\": \"a\\nb\\t\\\"q\\\"\\\\ \\u0001 \\u001f\",")) (ELit (LString "\"k\": {")) (ELit (LString "\"x\": {")) (ELit (LString "\"y\": []")) (ELit (LString "}")) (ELit (LString "}")) (ELit (LString "}"))))) (EApp (EApp (EVar "pretty") (ELit (LInt 0))) (EVar "j"))))))
(DTest false "pretty keeps empty containers inline and ends without a newline" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "[]"))) (EApp (EApp (EVar "pretty") (ELit (LInt 2))) (EApp (EVar "jArray") (EListLit)))) (EApp (EApp (EVar "expectEqual") (ELit (LString "{}"))) (EApp (EApp (EVar "pretty") (ELit (LInt 2))) (EApp (EVar "jObject") (EListLit)))) (EApp (EApp (EVar "expectEqual") (ELit (LString "[\n  1\n]"))) (EApp (EApp (EVar "pretty") (ELit (LInt 2))) (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))))))))))
(DTest false "parse reads back what pretty writes" (EApp (EVar "withDoc") (ELam ((PVar "j")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "j"))) (EApp (EVar "parse") (EApp (EApp (EVar "pretty") (ELit (LInt 2))) (EVar "j")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "j"))) (EApp (EVar "parse") (EApp (EApp (EVar "pretty") (ELit (LInt 0))) (EVar "j")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "j"))) (EApp (EVar "parse") (EApp (EApp (EVar "pretty") (ELit (LInt 8))) (EVar "j")))))))))
(DTest false "stringify and pretty write non-finite floats as null, and parse reads them back" (EBlock (DoLet false false (PVar "doc") (EApp (EVar "jArray") (EListLit (EApp (EVar "JFloat") (EBinOp "/" (ELit (LFloat 1.0)) (ELit (LFloat 0.0)))) (EApp (EVar "JFloat") (EBinOp "-" (ELit (LFloat 0.0)) (EBinOp "/" (ELit (LFloat 1.0)) (ELit (LFloat 0.0))))) (EApp (EVar "JFloat") (EBinOp "/" (ELit (LFloat 0.0)) (ELit (LFloat 0.0))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "[null,null,null]"))) (EApp (EVar "stringify") (EVar "doc"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "[\n  null,\n  null,\n  null\n]"))) (EApp (EApp (EVar "pretty") (ELit (LInt 2))) (EVar "doc"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "jArray") (EListLit (EVar "JNull") (EVar "JNull") (EVar "JNull"))))) (EApp (EVar "parse") (EApp (EVar "stringify") (EVar "doc")))))))))
(DTest false "parseLines numbers lines over the input, blank lines included" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 1)))) (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 2)))) (EApp (EVar "Err") (ELit (LString "line 5, column 4: unexpected end of input"))))) (EApp (EVar "parseLines") (ELit (LString "1\n\n  \n2\n[3,")))))
(DTest false "parseLines reads CRLF lines" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1))))))) (EApp (EVar "Ok") (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 2)))))))) (EApp (EVar "parseLines") (ELit (LString "{\"a\":1}\r\n\r\n[2]\r\n")))))
(DTest false "parseLines returns a bad line as an Err and goes on" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Err") (ELit (LString "line 1, column 1: unexpected character 'x'"))) (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 2)))))) (EApp (EVar "parseLines") (ELit (LString "x\n2\n")))))
(DTest false "parse names a character with no glyph by its code point" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Err") (ELit (LString "line 1, column 1: the text starts with a byte order mark (U+FEFF), which JSON does not allow"))) (EApp (EVar "Err") (ELit (LString "line 1, column 2: unexpected character U+FEFF"))) (EApp (EVar "Err") (ELit (LString "line 1, column 1: unexpected character U+0001"))) (EApp (EVar "Err") (ELit (LString "line 1, column 5: unexpected character U+007F"))) (EApp (EVar "Err") (ELit (LString "line 1, column 1: unexpected character 'x'"))))) (EListLit (EApp (EVar "parse") (ELit (LString "﻿{}"))) (EApp (EVar "parse") (ELit (LString "[﻿]"))) (EApp (EVar "parse") (ELit (LString "\u{01}"))) (EApp (EVar "parse") (ELit (LString "[1, ]"))) (EApp (EVar "parse") (ELit (LString "x"))))))
(DTest false "parseLines of nothing is empty" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "parseLines") (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "parseLines") (ELit (LString "\n \n\n")))))))
(DTest false "parseLines keeps a last line without a newline" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 1)))) (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 2)))))) (EApp (EVar "parseLines") (ELit (LString "1\n2")))))
(DTest false "stringifyLines ends each value with a newline" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "stringifyLines") (EListLit))) (EApp (EApp (EVar "expectEqual") (ELit (LString "1\n\"a\"\n"))) (EApp (EVar "stringifyLines") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))) (EApp (EVar "JString") (ELit (LString "a")))))))))
(DTest false "stringifyLines round-trips through parseLines" (EBlock (DoLet false false (PVar "js") (EListLit (EVar "JNull") (EApp (EVar "JInt") (ELit (LInt 3))) (EApp (EVar "JString") (ELit (LString "a\nb"))) (EApp (EVar "jArray") (EListLit (EApp (EVar "JBool") (EVar "True")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "k")) (EApp (EVar "JFloat") (ELit (LFloat 2.5)))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (EVar "Ok")) (EVar "js"))) (EApp (EVar "parseLines") (EApp (EVar "stringifyLines") (EVar "js")))))))
(DTest false "parse rejects a leading zero before a digit" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectErrContains") (ELit (LString "leading zero"))) (EApp (EVar "parse") (ELit (LString "01")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "leading zero"))) (EApp (EVar "parse") (ELit (LString "-01")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "leading zero"))) (EApp (EVar "parse") (ELit (LString "00")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "leading zero"))) (EApp (EVar "parse") (ELit (LString "01.5")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "leading zero"))) (EApp (EVar "parse") (ELit (LString "[1, 007]")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "leading zero"))) (EApp (EVar "parse") (ELit (LString "{\"a\": 01700000060}")))))))
(DTest false "parse rejects a fraction with no digits" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectErrContains") (ELit (LString "no digits after decimal point"))) (EApp (EVar "parse") (ELit (LString "1.")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "no digits after decimal point"))) (EApp (EVar "parse") (ELit (LString "-2.")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "no digits after decimal point"))) (EApp (EVar "parse") (ELit (LString "[1.e5]")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "no digits after decimal point"))) (EApp (EVar "parse") (ELit (LString "{\"a\": 1.}")))))))
(DTest false "parse still reads a fraction with digits" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JFloat") (ELit (LFloat 1.5))))) (EApp (EVar "parse") (ELit (LString "1.5")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JFloat") (ELit (LFloat 100000.0))))) (EApp (EVar "parse") (ELit (LString "1e5")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JFloat") (ELit (LFloat 100000.0))))) (EApp (EVar "parse") (ELit (LString "1.0e5")))))))
(DTest false "atPath tells a dotted key from two steps" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at \"x.y\": no key \"q\"")))) (EApp (EApp (EVar "atPath") (EListLit (ELit (LString "x.y")) (ELit (LString "q")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "x.y")) (EApp (EVar "jObject") (EListLit))))))))
(DTest false "atPath tells an empty key from the root" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at \"\": no key \"q\"")))) (EApp (EApp (EVar "atPath") (EListLit (ELit (LString "")) (ELit (LString "q")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "")) (EApp (EVar "jObject") (EListLit))))))))
(DTest false "atPath prints plain steps unquoted" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "at x.y: no key \"q\"")))) (EApp (EApp (EVar "atPath") (EListLit (ELit (LString "x")) (ELit (LString "y")) (ELit (LString "q")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "x")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "y")) (EApp (EVar "jObject") (EListLit)))))))))))
(DTest false "parse still reads zero in its valid forms" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 0))))) (EApp (EVar "parse") (ELit (LString "0")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 0))))) (EApp (EVar "parse") (ELit (LString "-0")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JFloat") (ELit (LFloat 0.5))))) (EApp (EVar "parse") (ELit (LString "0.5")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JFloat") (ELit (LFloat 0.0))))) (EApp (EVar "parse") (ELit (LString "0e1")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JFloat") (EUnOp "-" (ELit (LFloat 0.5)))))) (EApp (EVar "parse") (ELit (LString "-0.5")))))))
(DTest false "parse rejects an unescaped control character in a string" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectErrContains") (ELit (LString "control character"))) (EApp (EVar "parse") (ELit (LString "\"a\tb\"")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "control character"))) (EApp (EVar "parse") (ELit (LString "\"a\nb\"")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "control character"))) (EApp (EVar "parse") (ELit (LString "\"a\rb\"")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "control character"))) (EApp (EVar "parse") (ELit (LString "\"a\0b\"")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "control character"))) (EApp (EVar "parse") (ELit (LString "\"a\u{1f}b\"")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "control character"))) (EApp (EVar "parse") (ELit (LString "{\"k\t\": 1}")))))))
(DTest false "parse still reads escaped control characters and a space" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (ELit (LString "a\tb"))))) (EApp (EVar "parse") (ELit (LString "\"a\\tb\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (ELit (LString "a\u{01}b"))))) (EApp (EVar "parse") (ELit (LString "\"a\\u0001b\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (ELit (LString "a b"))))) (EApp (EVar "parse") (ELit (LString "\"a b\"")))))))
(DTypeSig false "nestedArrays" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "nestedArrays" ((PVar "n")) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "n")) (ELit (LString "["))) (EApp (EApp (EVar "repeat") (EVar "n")) (ELit (LString "]"))))))
(DTypeSig false "nestedObjects" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "nestedObjects" ((PVar "n")) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (ELit (LString "{\"a\":"))) (ELit (LString "{}")) (EApp (EApp (EVar "repeat") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (ELit (LString "}"))))))
(DTypeSig false "nestedMixed" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nestedMixed" ((PVar "k") (PVar "innermost")) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "k")) (ELit (LString "[{\"a\":"))) (EVar "innermost") (EApp (EApp (EVar "repeat") (EVar "k")) (ELit (LString "}]"))))))
(DTypeSig false "tooDeepAt" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))
(DFunDef false "tooDeepAt" ((PVar "column")) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "line 1, column ")) (EApp (EVar "intToString") (EVar "column")) (ELit (LString ": nesting deeper than 2048 levels"))))))
(DTypeSig false "readsBack" (TyFun (TyCon "String") (TyCon "Expectation")))
(DFunDef false "readsBack" ((PVar "s")) (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "j")) (EApp (EApp (EVar "expectEqualText") (EVar "s")) (EApp (EVar "stringify") (EVar "j"))))) (EApp (EVar "parse") (EVar "s"))))
(DTest false "parse accepts an array nested exactly 2048 deep" (EApp (EVar "readsBack") (EApp (EVar "nestedArrays") (ELit (LInt 2048)))))
(DTest false "parse accepts an object nested exactly 2048 deep" (EApp (EVar "readsBack") (EApp (EVar "nestedObjects") (ELit (LInt 2048)))))
(DTest false "parse accepts a mixed array and object nest exactly 2048 deep" (EApp (EVar "readsBack") (EApp (EApp (EVar "nestedMixed") (ELit (LInt 1024))) (ELit (LString "null")))))
(DTypeSig false "prettyNested" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "prettyNested" ((PVar "depth")) (EBlock (DoLet false false (PVar "levels") (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "depth") (ELit (LInt 2))) true)) (DoExpr (EApp (EVar "stringConcat") (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EBinOp "++" (ELit (LString "[\n")) (EApp (EApp (EVar "repeat") (EBinOp "*" (ELit (LInt 2)) (EBinOp "+" (EVar "d") (ELit (LInt 1))))) (ELit (LString " ")))))) (EVar "levels")) (EListLit (ELit (LString "[]")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EBinOp "++" (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EVar "repeat") (EBinOp "*" (ELit (LInt 2)) (EVar "d"))) (ELit (LString " ")))) (ELit (LString "]"))))) (EApp (EVar "reverse") (EVar "levels"))))))))
(DTest false "pretty writes an array at the deepest nesting parse accepts" (EBlock (DoLet false false (PVar "depth") (ELit (LInt 2048))) (DoExpr (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "j")) (EBlock (DoLet false false (PVar "want") (EApp (EVar "prettyNested") (EVar "depth"))) (DoLet false false (PVar "got") (EApp (EApp (EVar "pretty") (ELit (LInt 2))) (EVar "j"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "stringLength") (EVar "want"))) (EApp (EVar "stringLength") (EVar "got"))) (EApp (EApp (EVar "expectEqualText") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 64))) (EVar "want"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 64))) (EVar "got"))) (EApp (EApp (EVar "expectEqualText") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EApp (EVar "stringLength") (EVar "want")) (ELit (LInt 64)))) (EApp (EVar "stringLength") (EVar "want"))) (EVar "want"))) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EApp (EVar "stringLength") (EVar "got")) (ELit (LInt 64)))) (EApp (EVar "stringLength") (EVar "got"))) (EVar "got"))))))))) (EApp (EVar "parse") (EApp (EVar "nestedArrays") (EVar "depth")))))))
(DTest false "parse refuses an array nested 2049 deep" (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (ELit (LInt 2049)))) (EApp (EVar "parse") (EApp (EVar "nestedArrays") (ELit (LInt 2049))))))
(DTest false "parse refuses an object nested 2049 deep" (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (ELit (LInt 10241)))) (EApp (EVar "parse") (EApp (EVar "nestedObjects") (ELit (LInt 2049))))))
(DTest false "parse refuses a mixed array and object nest 2049 deep" (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (ELit (LInt 6145)))) (EApp (EVar "parse") (EApp (EApp (EVar "nestedMixed") (ELit (LInt 1024))) (ELit (LString "[null]"))))))
(DTest false "parse counts a bracket before it is read to the end" (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (ELit (LInt 2049)))) (EApp (EVar "parse") (EApp (EApp (EVar "repeat") (ELit (LInt 2049))) (ELit (LString "["))))))
(DTest false "parse does not count brackets inside a string as nesting" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 2049))) (ELit (LString "[")))))))) (EApp (EVar "parse") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[\"")) (EApp (EApp (EVar "repeat") (ELit (LInt 2049))) (ELit (LString "["))) (ELit (LString "\"]")))))))
(DTest false "parse counts depth along a path, not over siblings" (EApp (EVar "readsBack") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "replicate") (ELit (LInt 5))) (EApp (EVar "nestedArrays") (ELit (LInt 2047))))) (ELit (LString "]"))))))
(DTest false "parse returns the refusal for a value nested 100000 deep" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (ELit (LInt 2049)))) (EApp (EVar "parse") (EApp (EVar "nestedArrays") (ELit (LInt 100000))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (ELit (LInt 10241)))) (EApp (EVar "parse") (EApp (EVar "nestedObjects") (ELit (LInt 100000))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (ELit (LInt 2049)))) (EApp (EVar "parse") (EApp (EApp (EVar "repeat") (ELit (LInt 100000))) (ELit (LString "["))))))))
(DTest false "parseLines refuses only the line nested over 2048 deep" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (EApp (EVar "nestedArrays") (ELit (LInt 2048)))) (EApp (EVar "Err") (ELit (LString "line 3, column 2049: nesting deeper than 2048 levels"))) (EApp (EVar "Ok") (ELit (LString "[2]"))))) (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EVar "stringify"))) (EApp (EVar "parseLines") (EApp (EVar "stringConcat") (EListLit (EApp (EVar "nestedArrays") (ELit (LInt 2048))) (ELit (LString "\n\n")) (EApp (EVar "nestedArrays") (ELit (LInt 2049))) (ELit (LString "\n[2]"))))))))
(DTypeSig false "flatArray" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "flatArray" ((PVar "n")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "replicate") (EVar "n")) (ELit (LString "1")))) (ELit (LString "]")))))
(DTypeSig false "memberText" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "memberText" ((PVar "i")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"k")) (EApp (EVar "intToString") (EVar "i")) (ELit (LString "\":")) (EApp (EVar "intToString") (EVar "i")))))
(DTypeSig false "flatObject" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "flatObject" ((PVar "n")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "{")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "memberText")) (ERangeList (ELit (LInt 1)) (EVar "n") true))) (ELit (LString "}")))))
(DTypeSig false "quoted" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "quoted" ((PVar "body")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"")) (EVar "body") (ELit (LString "\"")))))
(DTypeSig false "ones" (TyFun (TyCon "Int") (TyCon "Json")))
(DFunDef false "ones" ((PVar "n")) (EApp (EVar "JArray") (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam (PWild) (EApp (EVar "JInt") (ELit (LInt 1)))))))
(DTypeSig false "keyed" (TyFun (TyCon "Int") (TyCon "Json")))
(DFunDef false "keyed" ((PVar "n")) (EApp (EVar "JObject") (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (ETuple (EApp (EVar "stringConcat") (EListLit (ELit (LString "k")) (EApp (EVar "intToString") (EVar "i")))) (EApp (EVar "JInt") (EVar "i")))))))
(DTypeSig false "lastIsTwo" (TyFun (TyCon "Int") (TyCon "Json")))
(DFunDef false "lastIsTwo" ((PVar "n")) (EApp (EVar "JArray") (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (EApp (EVar "JInt") (EIf (EBinOp "==" (EVar "i") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (ELit (LInt 2)) (ELit (LInt 1))))))))
(DTypeSig false "rowCount" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int")))
(DFunDef false "rowCount" ((PVar "rows")) (EApp (EVar "arrayLength") (EApp (EVar "arrayFromList") (EVar "rows"))))
(DTest false "parse reads a flat array of 8000 elements" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "j")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 8000)))) (EApp (EApp (EMethodRef "map") (EVar "arrayLength")) (EApp (EVar "asArray") (EVar "j")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "JInt") (ELit (LInt 1))))) (EApp (EApp (EVar "at") (ELit (LInt 7999))) (EVar "j"))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "at") (ELit (LInt 8000))) (EVar "j"))))))) (EApp (EVar "parse") (EApp (EVar "flatArray") (ELit (LInt 8000))))))
(DTest false "parse reads a flat array of 100000 elements" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "j")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 100000)))) (EApp (EApp (EMethodRef "map") (EVar "arrayLength")) (EApp (EVar "asArray") (EVar "j")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "JInt") (ELit (LInt 7))))) (EApp (EApp (EVar "at") (ELit (LInt 99999))) (EVar "j"))))))) (EApp (EVar "parse") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "replicate") (ELit (LInt 99999))) (ELit (LString "1")))) (ELit (LString ",7]")))))))
(DTest false "parse reads an object of 4000 members" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "j")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 4000)))) (EApp (EApp (EMethodRef "map") (EVar "arrayLength")) (EApp (EVar "asObject") (EVar "j")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "JInt") (ELit (LInt 4000))))) (EApp (EApp (EVar "get") (ELit (LString "k4000"))) (EVar "j"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "JInt") (ELit (LInt 1))))) (EApp (EApp (EVar "get") (ELit (LString "k1"))) (EVar "j"))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "get") (ELit (LString "k4001"))) (EVar "j"))))))) (EApp (EVar "parse") (EApp (EVar "flatObject") (ELit (LInt 4000))))))
(DTest false "parse reads a string of 10002 characters" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 10002))) (ELit (LString "a")))))) (EApp (EVar "parse") (EApp (EVar "quoted") (EApp (EApp (EVar "repeat") (ELit (LInt 10002))) (ELit (LString "a")))))))
(DTest false "parse reads a string of 200000 characters" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 200000))) (ELit (LString "a")))))) (EApp (EVar "parse") (EApp (EVar "quoted") (EApp (EApp (EVar "repeat") (ELit (LInt 200000))) (ELit (LString "a")))))))
(DTest false "parse reads 30000 escapes in one string" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "\n")))))) (EApp (EVar "parse") (EApp (EVar "quoted") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "\\n")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "A")))))) (EApp (EVar "parse") (EApp (EVar "quoted") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "\\u0041")))))))))
(DTest false "parse joins the runs and escapes of a string in order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (ELit (LString ""))))) (EApp (EVar "parse") (ELit (LString "\"\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (ELit (LString "\n"))))) (EApp (EVar "parse") (ELit (LString "\"\\n\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (ELit (LString "\n\tx"))))) (EApp (EVar "parse") (ELit (LString "\"\\n\\tx\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (ELit (LString "ab\"cd\\"))))) (EApp (EVar "parse") (ELit (LString "\"ab\\\"cd\\\\\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (ELit (LString "日\n本é"))))) (EApp (EVar "parse") (ELit (LString "\"日\\n本é\"")))))))
(DTest false "parse reads 600 runs and escapes in turn" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 600))) (ELit (LString "ab\n")))))) (EApp (EVar "parse") (EApp (EVar "quoted") (EApp (EApp (EVar "repeat") (ELit (LInt 600))) (ELit (LString "ab\\n")))))))
(DTest false "parse names what cuts a string short after an escape" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectErrContains") (ELit (LString "unterminated string"))) (EApp (EVar "parse") (ELit (LString "\"a\\nb")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "unterminated escape"))) (EApp (EVar "parse") (ELit (LString "\"a\\")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "control character"))) (EApp (EVar "parse") (ELit (LString "\"a\\nb\tc\"")))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "invalid escape"))) (EApp (EVar "parse") (ELit (LString "\"ab\\qc\"")))))))
(DTest false "parse skips 600000 spaces before a value" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 1))))) (EApp (EVar "parse") (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (ELit (LInt 600000))) (ELit (LString " "))) (ELit (LString "1")))))))
(DTest false "parse skips 300000 spaces on both sides of an element" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))))))) (EApp (EVar "parse") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "repeat") (ELit (LInt 300000))) (ELit (LString " "))) (ELit (LString "1")) (EApp (EApp (EVar "repeat") (ELit (LInt 300000))) (ELit (LString " "))) (ELit (LString "]")))))))
(DTypeSig false "floatOutOfRange" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))
(DFunDef false "floatOutOfRange" ((PVar "column")) (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (EVar "column")) (ELit (LString "number out of range: a number with a fraction or an exponent is at most 1.7976931348623157e308 in size"))))
(DTest false "a number too large for a float is refused, and one too small is zero" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "floatOutOfRange") (ELit (LInt 1)))) (EApp (EVar "parse") (ELit (LString "1e400")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "floatOutOfRange") (ELit (LInt 1)))) (EApp (EVar "parse") (ELit (LString "-1e400")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "floatOutOfRange") (ELit (LInt 10)))) (EApp (EVar "parse") (ELit (LString "{\"big\": [123456789.0e301]}")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JFloat") (ELit (LFloat 1.7976931348623157e+308))))) (EApp (EVar "parse") (ELit (LString "1.7976931348623157e308")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JFloat") (ELit (LFloat 0.0))))) (EApp (EVar "parse") (ELit (LString "1e-400")))))))
(DTypeSig false "outOfRange" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))
(DFunDef false "outOfRange" ((PVar "column")) (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (EVar "column")) (ELit (LString "integer out of range: an integer is from -4611686018427387904 to 4611686018427387903"))))
(DTest false "an integer is read exactly up to the ends of Int, and refused past them" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JInt") (EVar "intMaxBound")))) (EApp (EVar "parse") (ELit (LString "4611686018427387903")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JInt") (EVar "intMinBound")))) (EApp (EVar "parse") (ELit (LString "-4611686018427387904")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "outOfRange") (ELit (LInt 1)))) (EApp (EVar "parse") (ELit (LString "4611686018427387904")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "outOfRange") (ELit (LInt 1)))) (EApp (EVar "parse") (ELit (LString "-4611686018427387905")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "outOfRange") (ELit (LInt 9)))) (EApp (EVar "parse") (ELit (LString "{\"id\": [18446744073709551615]}")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JFloat") (ELit (LFloat 4.611686018427388e+18))))) (EApp (EVar "parse") (ELit (LString "4611686018427387904.0")))))))
(DTest false "parse reads a number of 100000 digits" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "outOfRange") (ELit (LInt 1)))) (EApp (EVar "parse") (EApp (EApp (EVar "repeat") (ELit (LInt 100000))) (ELit (LString "7"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "jArray") (EListLit (EApp (EVar "JFloat") (ELit (LFloat 0.0))) (EApp (EVar "JInt") (ELit (LInt 2))))))) (EApp (EVar "parse") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[0.")) (EApp (EApp (EVar "repeat") (ELit (LInt 100000))) (ELit (LString "0"))) (ELit (LString "5,2]")))))))))
(DTest false "parseLines reads one line of 60000 characters" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 60000))) (ELit (LString "a"))))))) (EApp (EVar "parseLines") (EApp (EVar "quoted") (EApp (EApp (EVar "repeat") (ELit (LInt 60000))) (ELit (LString "a")))))))
(DTest false "parseLines reads 30000 lines" (EBlock (DoLet false false (PVar "rows") (EApp (EVar "parseLines") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "replicate") (ELit (LInt 30000))) (ELit (LString "1")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 30000))) (EApp (EVar "rowCount") (EVar "rows"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 1))))) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 29999))) (EApp (EVar "arrayFromList") (EVar "rows")))))))))
(DTest false "parseLines numbers the last of 30000 lines" (EBlock (DoLet false false (PVar "rows") (EApp (EVar "parseLines") (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "replicate") (ELit (LInt 29999))) (ELit (LString "1")))) (ELit (LString "\nx")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 30000))) (EApp (EVar "rowCount") (EVar "rows"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 30000, column 1: unexpected character 'x'")))) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 29999))) (EApp (EVar "arrayFromList") (EVar "rows")))))))))
(DTest false "parseLines skips 30000 blank lines and a blank line of 60000 spaces" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "rowCount") (EApp (EVar "parseLines") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "\n")))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "rowCount") (EApp (EVar "parseLines") (EApp (EApp (EVar "repeat") (ELit (LInt 60000))) (ELit (LString " ")))))))))
(DTest false "stringify writes an array of 30000 elements and parse reads it back" (EBlock (DoLet false false (PVar "text") (EApp (EVar "stringify") (EApp (EVar "ones") (ELit (LInt 30000))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 60001))) (EApp (EVar "stringLength") (EVar "text"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "ones") (ELit (LInt 30000))))) (EApp (EVar "parse") (EVar "text"))))))))
(DTest false "stringify writes an object of 4000 members and parse reads it back" (EBlock (DoLet false false (PVar "text") (EApp (EVar "stringify") (EApp (EVar "keyed") (ELit (LInt 4000))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqualText") (ELit (LString "{\"k0\":0,\"k1\":1"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 14))) (EVar "text"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "keyed") (ELit (LInt 4000))))) (EApp (EVar "parse") (EVar "text"))))))))
(DTest false "stringify writes a string of 30000 characters" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 30002))) (EApp (EVar "stringLength") (EApp (EVar "stringify") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "a"))))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 60002))) (EApp (EVar "stringLength") (EApp (EVar "stringify") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "\n"))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "\n")))))) (EApp (EVar "parse") (EApp (EVar "stringify") (EApp (EVar "JString") (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "\n"))))))))))
(DTest false "pretty writes an array of 30000 elements and parse reads it back" (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "pretty") (ELit (LInt 2))) (EApp (EVar "ones") (ELit (LInt 30000))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 150002))) (EApp (EVar "stringLength") (EVar "text"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "ones") (ELit (LInt 30000))))) (EApp (EVar "parse") (EVar "text"))))))))
(DTest false "pretty writes an object of 4000 members and parse reads it back" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "keyed") (ELit (LInt 4000))))) (EApp (EVar "parse") (EApp (EApp (EVar "pretty") (ELit (LInt 2))) (EApp (EVar "keyed") (ELit (LInt 4000)))))))
(DTest false "stringifyLines writes 30000 values and parseLines reads them back" (EBlock (DoLet false false (PVar "text") (EApp (EVar "stringifyLines") (EApp (EApp (EVar "replicate") (ELit (LInt 30000))) (EApp (EVar "JInt") (ELit (LInt 1)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 60000))) (EApp (EVar "stringLength") (EVar "text"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 30000))) (EApp (EVar "rowCount") (EApp (EVar "parseLines") (EVar "text")))))))))
(DTest false "get finds the last key of an object of 30000 members" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "JInt") (ELit (LInt 29999))))) (EApp (EApp (EVar "get") (ELit (LString "k29999"))) (EApp (EVar "keyed") (ELit (LInt 30000))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "get") (ELit (LString "k30000"))) (EApp (EVar "keyed") (ELit (LInt 30000))))))))
(DTest false "equality compares arrays and objects of 30000 members" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "ones") (ELit (LInt 30000)))) (EApp (EVar "ones") (ELit (LInt 30000)))) (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "ones") (ELit (LInt 30000)))) (EApp (EVar "lastIsTwo") (ELit (LInt 30000)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "keyed") (ELit (LInt 30000)))) (EApp (EVar "keyed") (ELit (LInt 30000)))) (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "keyed") (ELit (LInt 30000)))) (EApp (EVar "keyed") (ELit (LInt 29999)))))))
(DTest false "atPath reads index 29999 and refuses a step of 30000 digits" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 1))))) (EApp (EApp (EVar "atPath") (EListLit (ELit (LString "29999")))) (EApp (EVar "ones") (ELit (LInt 30000))))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "invalid array index"))) (EApp (EApp (EVar "atPath") (EListLit (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "0"))))) (EApp (EVar "ones") (ELit (LInt 30000))))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "invalid array index"))) (EApp (EApp (EVar "atPath") (EListLit (EApp (EVar "stringConcat") (EListLit (ELit (LString "1")) (EApp (EApp (EVar "repeat") (ELit (LInt 30000))) (ELit (LString "0"))))))) (EApp (EVar "ones") (ELit (LInt 30000))))))))
(DTypeSig false "wideDepth" (TyCon "Int"))
(DFunDef false "wideDepth" () (ELit (LInt 2048)))
(DTypeSig false "wideArrayOpen" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "wideArrayOpen" ((PVar "w")) (EIf (EBinOp "==" (EVar "w") (ELit (LInt 0))) (ELit (LString "[")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "replicate") (EVar "w")) (ELit (LString "0")))) (ELit (LString ","))))))
(DTypeSig false "memberZero" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "memberZero" ((PVar "i")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"k")) (EApp (EVar "intToString") (EVar "i")) (ELit (LString "\":0")))))
(DTypeSig false "wideObjectOpen" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "wideObjectOpen" ((PVar "w")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "{")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "memberZero")) (ERangeList (ELit (LInt 1)) (EVar "w") true))) (EIf (EBinOp "==" (EVar "w") (ELit (LInt 0))) (ELit (LString "")) (ELit (LString ","))) (ELit (LString "\"n\":")))))
(DTypeSig false "levelsBefore" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "levelsBefore" ((PVar "n") (PVar "open")) (EBinOp "+" (EBinOp "*" (EVar "n") (EApp (EVar "stringLength") (EVar "open"))) (ELit (LInt 1))))
(DTypeSig false "wideArrayText" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "wideArrayText" ((PVar "d") (PVar "w")) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "d")) (EApp (EVar "wideArrayOpen") (EVar "w"))) (ELit (LString "1")) (EApp (EApp (EVar "repeat") (EVar "d")) (ELit (LString "]"))))))
(DTypeSig false "wideObjectText" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "wideObjectText" ((PVar "d") (PVar "w")) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "d")) (EApp (EVar "wideObjectOpen") (EVar "w"))) (ELit (LString "1")) (EApp (EApp (EVar "repeat") (EVar "d")) (ELit (LString "}"))))))
(DTypeSig false "wideArrayPretty" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "wideArrayPretty" ((PVar "d") (PVar "w")) (EBlock (DoLet false false (PVar "open") (EIf (EBinOp "==" (EVar "w") (ELit (LInt 0))) (ELit (LString "[\n")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[\n")) (EApp (EApp (EVar "join") (ELit (LString ",\n"))) (EApp (EApp (EVar "replicate") (EVar "w")) (ELit (LString "0")))) (ELit (LString ",\n")))))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "d")) (EVar "open")) (ELit (LString "1")) (EApp (EApp (EVar "repeat") (EVar "d")) (ELit (LString "\n]"))))))))
(DTypeSig false "wideObjectPretty" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "wideObjectPretty" ((PVar "d") (PVar "w")) (EBlock (DoLet false false (PVar "scalars") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"k")) (EApp (EVar "intToString") (EVar "i")) (ELit (LString "\": 0")))))) (ERangeList (ELit (LInt 1)) (EVar "w") true))) (DoLet false false (PVar "open") (EApp (EVar "stringConcat") (EListLit (ELit (LString "{\n")) (EApp (EApp (EVar "join") (ELit (LString ",\n"))) (EVar "scalars")) (EIf (EBinOp "==" (EVar "w") (ELit (LInt 0))) (ELit (LString "")) (ELit (LString ",\n"))) (ELit (LString "\"n\": "))))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "d")) (EVar "open")) (ELit (LString "1")) (EApp (EApp (EVar "repeat") (EVar "d")) (ELit (LString "\n}"))))))))
(DTypeSig false "wideArrayValue" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "wideArrayValue" ((PLit (LInt 0)) PWild) (EApp (EVar "JInt") (ELit (LInt 1))))
(DFunDef false "wideArrayValue" ((PVar "d") (PVar "w")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EBinOp "++" (EApp (EApp (EVar "replicate") (EVar "w")) (EApp (EVar "JInt") (ELit (LInt 0)))) (EListLit (EApp (EApp (EVar "wideArrayValue") (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EVar "w")))))))
(DTypeSig false "wideObjectValue" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "wideObjectValue" ((PLit (LInt 0)) PWild) (EApp (EVar "JInt") (ELit (LInt 1))))
(DFunDef false "wideObjectValue" ((PVar "d") (PVar "w")) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EApp (EVar "stringConcat") (EListLit (ELit (LString "k")) (EApp (EVar "intToString") (EVar "i")))) (EApp (EVar "JInt") (ELit (LInt 0)))))) (ERangeList (ELit (LInt 1)) (EVar "w") true)) (EListLit (ETuple (ELit (LString "n")) (EApp (EApp (EVar "wideObjectValue") (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EVar "w"))))))))
(DTypeSig false "wideInnermost" (TyFun (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Json"))) (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Json"))))))
(DFunDef false "wideInnermost" (PWild (PLit (LInt 0)) (PVar "j")) (EApp (EVar "Some") (EVar "j")))
(DFunDef false "wideInnermost" ((PVar "down") (PVar "levels") (PVar "j")) (EMatch (EApp (EVar "down") (EVar "j")) (arm (PCon "Some" (PVar "inner")) () (EApp (EApp (EApp (EVar "wideInnermost") (EVar "down")) (EBinOp "-" (EVar "levels") (ELit (LInt 1)))) (EVar "inner"))) (arm (PCon "None") () (EVar "None"))))
(DTypeSig false "wideParseRow" (TyFun (TyFun (TyCon "Int") (TyCon "String")) (TyFun (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Json"))) (TyCon "Expectation"))))
(DFunDef false "wideParseRow" ((PVar "text") (PVar "down")) (EApp (EApp (EApp (EVar "wideParseRowAt") (EVar "wideDepth")) (EVar "text")) (EVar "down")))
(DTypeSig false "wideParseRowAt" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyCon "String")) (TyFun (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Json"))) (TyCon "Expectation")))))
(DFunDef false "wideParseRowAt" ((PVar "depth") (PVar "text") (PVar "down")) (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "j")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "JInt") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "wideInnermost") (EVar "down")) (EVar "depth")) (EVar "j"))))) (EApp (EVar "parse") (EApp (EVar "text") (EVar "depth")))))
(DTypeSig false "wideWriteRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Expectation")))))
(DFunDef false "wideWriteRow" ((PVar "compact") (PVar "spread") (PVar "j")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqualLines") (EVar "compact")) (EApp (EVar "stringify") (EVar "j"))) (EApp (EApp (EVar "expectEqualLines") (EVar "spread")) (EApp (EApp (EVar "pretty") (ELit (LInt 0))) (EVar "j"))))))
(DTest false "parse reads an array 2048 deep with 5 scalars before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideArrayText") (EVar "d")) (ELit (LInt 5))))) (EApp (EVar "at") (ELit (LInt 5)))))
(DTest false "parse reads an array 2048 deep with 20 scalars before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideArrayText") (EVar "d")) (ELit (LInt 20))))) (EApp (EVar "at") (ELit (LInt 20)))))
(DTest false "parse reads an array 2048 deep with 31 scalars before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideArrayText") (EVar "d")) (ELit (LInt 31))))) (EApp (EVar "at") (ELit (LInt 31)))))
(DTest false "parse reads an array 2048 deep with 64 scalars before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideArrayText") (EVar "d")) (ELit (LInt 64))))) (EApp (EVar "at") (ELit (LInt 64)))))
(DTest false "parse reads an array 2048 deep with 200 scalars before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideArrayText") (EVar "d")) (ELit (LInt 200))))) (EApp (EVar "at") (ELit (LInt 200)))))
(DTest false "parse reads an object 2048 deep with 5 scalar members before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideObjectText") (EVar "d")) (ELit (LInt 5))))) (EApp (EVar "get") (ELit (LString "n")))))
(DTest false "parse reads an object 2048 deep with 20 scalar members before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideObjectText") (EVar "d")) (ELit (LInt 20))))) (EApp (EVar "get") (ELit (LString "n")))))
(DTest false "parse reads an object 2048 deep with 31 scalar members before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideObjectText") (EVar "d")) (ELit (LInt 31))))) (EApp (EVar "get") (ELit (LString "n")))))
(DTest false "parse reads an object 2048 deep with 64 scalar members before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideObjectText") (EVar "d")) (ELit (LInt 64))))) (EApp (EVar "get") (ELit (LString "n")))))
(DTest false "parse reads an object 2048 deep with 80 scalar members before each bracket" (EApp (EApp (EVar "wideParseRow") (ELam ((PVar "d")) (EApp (EApp (EVar "wideObjectText") (EVar "d")) (ELit (LInt 80))))) (EApp (EVar "get") (ELit (LString "n")))))
(DTest false "parse refuses an array and an object 2049 deep with 5 scalars before each bracket" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (EApp (EApp (EVar "levelsBefore") (EVar "wideDepth")) (EApp (EVar "wideArrayOpen") (ELit (LInt 5)))))) (EApp (EVar "parse") (EApp (EApp (EVar "wideArrayText") (EBinOp "+" (EVar "wideDepth") (ELit (LInt 1)))) (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (EApp (EApp (EVar "levelsBefore") (EVar "wideDepth")) (EApp (EVar "wideObjectOpen") (ELit (LInt 5)))))) (EApp (EVar "parse") (EApp (EApp (EVar "wideObjectText") (EBinOp "+" (EVar "wideDepth") (ELit (LInt 1)))) (ELit (LInt 5))))))))
(DTest false "parse refuses an array and an object 2049 deep with 31 scalars before each bracket" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (EApp (EApp (EVar "levelsBefore") (EVar "wideDepth")) (EApp (EVar "wideArrayOpen") (ELit (LInt 31)))))) (EApp (EVar "parse") (EApp (EApp (EVar "wideArrayText") (EBinOp "+" (EVar "wideDepth") (ELit (LInt 1)))) (ELit (LInt 31))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (EApp (EApp (EVar "levelsBefore") (EVar "wideDepth")) (EApp (EVar "wideObjectOpen") (ELit (LInt 31)))))) (EApp (EVar "parse") (EApp (EApp (EVar "wideObjectText") (EBinOp "+" (EVar "wideDepth") (ELit (LInt 1)))) (ELit (LInt 31))))))))
(DTest false "stringify and pretty write an array 2048 deep with 5 scalars before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideArrayText") (EVar "wideDepth")) (ELit (LInt 5)))) (EApp (EApp (EVar "wideArrayPretty") (EVar "wideDepth")) (ELit (LInt 5)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 5)))))
(DTest false "stringify and pretty write an array 2048 deep with 20 scalars before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideArrayText") (EVar "wideDepth")) (ELit (LInt 20)))) (EApp (EApp (EVar "wideArrayPretty") (EVar "wideDepth")) (ELit (LInt 20)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 20)))))
(DTest false "stringify and pretty write an array 2048 deep with 31 scalars before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideArrayText") (EVar "wideDepth")) (ELit (LInt 31)))) (EApp (EApp (EVar "wideArrayPretty") (EVar "wideDepth")) (ELit (LInt 31)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 31)))))
(DTest false "stringify and pretty write an array 2048 deep with 64 scalars before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideArrayText") (EVar "wideDepth")) (ELit (LInt 64)))) (EApp (EApp (EVar "wideArrayPretty") (EVar "wideDepth")) (ELit (LInt 64)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 64)))))
(DTest false "stringify and pretty write an array 2048 deep with 200 scalars before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideArrayText") (EVar "wideDepth")) (ELit (LInt 200)))) (EApp (EApp (EVar "wideArrayPretty") (EVar "wideDepth")) (ELit (LInt 200)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 200)))))
(DTest false "stringify and pretty write an object 2048 deep with 5 scalar members before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideObjectText") (EVar "wideDepth")) (ELit (LInt 5)))) (EApp (EApp (EVar "wideObjectPretty") (EVar "wideDepth")) (ELit (LInt 5)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 5)))))
(DTest false "stringify and pretty write an object 2048 deep with 20 scalar members before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideObjectText") (EVar "wideDepth")) (ELit (LInt 20)))) (EApp (EApp (EVar "wideObjectPretty") (EVar "wideDepth")) (ELit (LInt 20)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 20)))))
(DTest false "stringify and pretty write an object 2048 deep with 31 scalar members before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideObjectText") (EVar "wideDepth")) (ELit (LInt 31)))) (EApp (EApp (EVar "wideObjectPretty") (EVar "wideDepth")) (ELit (LInt 31)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 31)))))
(DTest false "stringify and pretty write an object 2048 deep with 64 scalar members before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideObjectText") (EVar "wideDepth")) (ELit (LInt 64)))) (EApp (EApp (EVar "wideObjectPretty") (EVar "wideDepth")) (ELit (LInt 64)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 64)))))
(DTest false "stringify and pretty write an object 2048 deep with 80 scalar members before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "wideObjectText") (EVar "wideDepth")) (ELit (LInt 80)))) (EApp (EApp (EVar "wideObjectPretty") (EVar "wideDepth")) (ELit (LInt 80)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 80)))))
(DTest false "equality compares an array 2048 deep with 5 scalars before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 5)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 5)))))
(DTest false "equality compares an array 2048 deep with 20 scalars before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 20)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 20)))))
(DTest false "equality compares an array 2048 deep with 31 scalars before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 31)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 31)))))
(DTest false "equality compares an array 2048 deep with 64 scalars before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 64)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 64)))))
(DTest false "equality compares an array 2048 deep with 200 scalars before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 200)))) (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 200)))))
(DTest false "equality compares an object 2048 deep with 5 scalar members before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 5)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 5)))))
(DTest false "equality compares an object 2048 deep with 20 scalar members before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 20)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 20)))))
(DTest false "equality compares an object 2048 deep with 31 scalar members before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 31)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 31)))))
(DTest false "equality compares an object 2048 deep with 64 scalar members before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 64)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 64)))))
(DTest false "equality compares an object 2048 deep with 80 scalar members before each bracket" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 80)))) (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 80)))))
(DTest false "equality tells an array and an object 2048 deep from one level shorter" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectNotEqual") (EApp (EApp (EVar "wideArrayValue") (EVar "wideDepth")) (ELit (LInt 20)))) (EApp (EApp (EVar "wideArrayValue") (EBinOp "-" (EVar "wideDepth") (ELit (LInt 1)))) (ELit (LInt 20)))) (EApp (EApp (EVar "expectNotEqual") (EApp (EApp (EVar "wideObjectValue") (EVar "wideDepth")) (ELit (LInt 20)))) (EApp (EApp (EVar "wideObjectValue") (EBinOp "-" (EVar "wideDepth") (ELit (LInt 1)))) (ELit (LInt 20)))))))
(DTypeSig false "oneObjectText" (TyCon "String"))
(DFunDef false "oneObjectText" () (ELit (LString "{\"a\":1}")))
(DTypeSig false "oneObjectPretty" (TyCon "String"))
(DFunDef false "oneObjectPretty" () (ELit (LString "{\n\"a\": 1\n}")))
(DTypeSig false "objectsArrayOpen" (TyCon "String"))
(DFunDef false "objectsArrayOpen" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "replicate") (ELit (LInt 16))) (EVar "oneObjectText"))) (ELit (LString ",")))))
(DTypeSig false "objectsArrayText" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "objectsArrayText" ((PVar "d") (PVar "w")) (EBlock (DoLet false false (PVar "open") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "replicate") (EVar "w")) (EVar "oneObjectText"))) (ELit (LString ","))))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "d")) (EVar "open")) (ELit (LString "1")) (EApp (EApp (EVar "repeat") (EVar "d")) (ELit (LString "]"))))))))
(DTypeSig false "objectsArrayPretty" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "objectsArrayPretty" ((PVar "d") (PVar "w")) (EBlock (DoLet false false (PVar "open") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[\n")) (EApp (EApp (EVar "join") (ELit (LString ",\n"))) (EApp (EApp (EVar "replicate") (EVar "w")) (EVar "oneObjectPretty"))) (ELit (LString ",\n"))))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "d")) (EVar "open")) (ELit (LString "1")) (EApp (EApp (EVar "repeat") (EVar "d")) (ELit (LString "\n]"))))))))
(DTypeSig false "objectsArrayValue" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "objectsArrayValue" ((PLit (LInt 0)) PWild) (EApp (EVar "JInt") (ELit (LInt 1))))
(DFunDef false "objectsArrayValue" ((PVar "d") (PVar "w")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EBinOp "++" (EApp (EApp (EVar "replicate") (EVar "w")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1))))))) (EListLit (EApp (EApp (EVar "objectsArrayValue") (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EVar "w")))))))
(DTypeSig false "objectMember" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "objectMember" ((PVar "sib") (PVar "i")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"k")) (EApp (EVar "intToString") (EVar "i")) (ELit (LString "\":")) (EVar "sib"))))
(DTypeSig false "objectsObjectOpen" (TyCon "String"))
(DFunDef false "objectsObjectOpen" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "{")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EApp (EVar "objectMember") (EVar "oneObjectText"))) (ERangeList (ELit (LInt 1)) (ELit (LInt 16)) true))) (ELit (LString ",\"n\":")))))
(DTypeSig false "objectsObjectText" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "objectsObjectText" ((PVar "d") (PVar "w")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EApp (EVar "objectMember") (EVar "oneObjectText"))) (ERangeList (ELit (LInt 1)) (EVar "w") true)))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "d")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "{")) (EVar "members") (ELit (LString ",\"n\":"))))) (ELit (LString "1")) (EApp (EApp (EVar "repeat") (EVar "d")) (ELit (LString "}"))))))))
(DTypeSig false "objectsObjectPretty" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "objectsObjectPretty" ((PVar "d") (PVar "w")) (EBlock (DoLet false true (PVar "member") (ELam ((PVar "i")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"k")) (EApp (EVar "intToString") (EVar "i")) (ELit (LString "\": ")) (EVar "oneObjectPretty"))))) (DoLet false false (PVar "open") (EApp (EVar "stringConcat") (EListLit (ELit (LString "{\n")) (EApp (EApp (EVar "join") (ELit (LString ",\n"))) (EApp (EApp (EMethodRef "map") (EVar "member")) (ERangeList (ELit (LInt 1)) (EVar "w") true))) (ELit (LString ",\n\"n\": "))))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EVar "d")) (EVar "open")) (ELit (LString "1")) (EApp (EApp (EVar "repeat") (EVar "d")) (ELit (LString "\n}"))))))))
(DTypeSig false "objectsObjectValue" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "objectsObjectValue" ((PLit (LInt 0)) PWild) (EApp (EVar "JInt") (ELit (LInt 1))))
(DFunDef false "objectsObjectValue" ((PVar "d") (PVar "w")) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EApp (EVar "stringConcat") (EListLit (ELit (LString "k")) (EApp (EVar "intToString") (EVar "i")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1))))))))) (ERangeList (ELit (LInt 1)) (EVar "w") true)) (EListLit (ETuple (ELit (LString "n")) (EApp (EApp (EVar "objectsObjectValue") (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EVar "w"))))))))
(DTest false "parse reads an array 2047 deep with 16 objects before each bracket and refuses one 2048 deep" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EApp (EVar "wideParseRowAt") (EBinOp "-" (EVar "wideDepth") (ELit (LInt 1)))) (ELam ((PVar "d")) (EApp (EApp (EVar "objectsArrayText") (EVar "d")) (ELit (LInt 16))))) (EApp (EVar "at") (ELit (LInt 16)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (EBinOp "+" (EApp (EApp (EVar "levelsBefore") (EBinOp "-" (EVar "wideDepth") (ELit (LInt 1)))) (EVar "objectsArrayOpen")) (ELit (LInt 1))))) (EApp (EVar "parse") (EApp (EApp (EVar "objectsArrayText") (EVar "wideDepth")) (ELit (LInt 16))))))))
(DTest false "parse reads an object 2047 deep with 16 object members before each bracket and refuses one 2048 deep" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EApp (EVar "wideParseRowAt") (EBinOp "-" (EVar "wideDepth") (ELit (LInt 1)))) (ELam ((PVar "d")) (EApp (EApp (EVar "objectsObjectText") (EVar "d")) (ELit (LInt 16))))) (EApp (EVar "get") (ELit (LString "n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "tooDeepAt") (EBinOp "+" (EApp (EApp (EVar "levelsBefore") (EBinOp "-" (EVar "wideDepth") (ELit (LInt 1)))) (EVar "objectsObjectOpen")) (EApp (EVar "stringLength") (ELit (LString "{\"k1\":")))))) (EApp (EVar "parse") (EApp (EApp (EVar "objectsObjectText") (EVar "wideDepth")) (ELit (LInt 16))))))))
(DTest false "stringify and pretty write an array 2048 deep with 16 objects before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "objectsArrayText") (EVar "wideDepth")) (ELit (LInt 16)))) (EApp (EApp (EVar "objectsArrayPretty") (EVar "wideDepth")) (ELit (LInt 16)))) (EApp (EApp (EVar "objectsArrayValue") (EVar "wideDepth")) (ELit (LInt 16)))))
(DTest false "stringify and pretty write an object 2048 deep with 16 object members before each bracket" (EApp (EApp (EApp (EVar "wideWriteRow") (EApp (EApp (EVar "objectsObjectText") (EVar "wideDepth")) (ELit (LInt 16)))) (EApp (EApp (EVar "objectsObjectPretty") (EVar "wideDepth")) (ELit (LInt 16)))) (EApp (EApp (EVar "objectsObjectValue") (EVar "wideDepth")) (ELit (LInt 16)))))
(DTest false "equality compares an array and an object 2048 deep with 16 objects before each bracket" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "objectsArrayValue") (EVar "wideDepth")) (ELit (LInt 16)))) (EApp (EApp (EVar "objectsArrayValue") (EVar "wideDepth")) (ELit (LInt 16)))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "objectsObjectValue") (EVar "wideDepth")) (ELit (LInt 16)))) (EApp (EApp (EVar "objectsObjectValue") (EVar "wideDepth")) (ELit (LInt 16)))))))
(DTypeSig false "faultAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))))
(DFunDef false "faultAt" ((PVar "line") (PVar "column") (PVar "why")) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString ", column ")) (EApp (EVar "intToString") (EVar "column")) (ELit (LString ": ")) (EVar "why")))))
(DTest false "parse puts a wrong character at its own column" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 4))) (ELit (LString "expected ',' or ']' in array")))) (EApp (EVar "parse") (ELit (LString "[1 2]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 8))) (ELit (LString "expected ',' or '}' in object")))) (EApp (EVar "parse") (ELit (LString "{\"a\":1 \"b\":2}")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "expected string key in object")))) (EApp (EVar "parse") (ELit (LString "{1:2}")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 6))) (ELit (LString "expected ':' after object key")))) (EApp (EVar "parse") (ELit (LString "{\"a\" 1}")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LString "unexpected word 'nope'")))) (EApp (EVar "parse") (ELit (LString "nope")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LString "unexpected word 'this'")))) (EApp (EVar "parse") (ELit (LString "this is not json")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LString "unexpected word 'broken'")))) (EApp (EVar "parse") (ELit (LString "broken")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LString "invalid literal, expected 'null'")))) (EApp (EVar "parse") (ELit (LString "nul")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "invalid literal, expected 'true'")))) (EApp (EVar "parse") (ELit (LString "[tru]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 5))) (ELit (LString "invalid literal, expected 'false'")))) (EApp (EVar "parse") (ELit (LString "[1, fals]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 5))) (ELit (LString "unexpected character '?'")))) (EApp (EVar "parse") (ELit (LString "[1, ?]")))))))
(DTest false "parse puts trailing characters at the first one that is not whitespace" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 5))) (ELit (LString "trailing characters after JSON value")))) (EApp (EVar "parse") (ELit (LString "[1] x")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 2))) (ELit (LInt 3))) (ELit (LString "trailing characters after JSON value")))) (EApp (EVar "parse") (ELit (LString "1 \n  x")))))))
(DTest false "parse puts what the text lacks at its end" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 4))) (ELit (LString "unexpected end of input")))) (EApp (EVar "parse") (ELit (LString "[1,")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 6))) (ELit (LString "unexpected end of input")))) (EApp (EVar "parse") (ELit (LString "{\"a\":")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "unexpected end of input")))) (EApp (EVar "parse") (ELit (LString "[")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 5))) (ELit (LString "unterminated string")))) (EApp (EVar "parse") (ELit (LString "\"abc")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 3))) (ELit (LString "unterminated array")))) (EApp (EVar "parse") (ELit (LString "[1")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 4))) (ELit (LString "unterminated array")))) (EApp (EVar "parse") (ELit (LString "[1 ")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 7))) (ELit (LString "unterminated object")))) (EApp (EVar "parse") (ELit (LString "{\"a\":1")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "unterminated object")))) (EApp (EVar "parse") (ELit (LString "{")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 5))) (ELit (LString "unterminated object")))) (EApp (EVar "parse") (ELit (LString "{\"a\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 4))) (ELit (LString "unterminated escape")))) (EApp (EVar "parse") (ELit (LString "\"a\\")))))))
(DTest false "parse puts a control character in a string at that character" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 3))) (ELit (LString "unescaped control character in string")))) (EApp (EVar "parse") (ELit (LString "\"a\tb\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 4))) (ELit (LString "unescaped control character in string")))) (EApp (EVar "parse") (ELit (LString "{\"k\t\": 1}")))))))
(DTest false "parse puts a bad escape at its backslash" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 4))) (ELit (LString "invalid escape sequence")))) (EApp (EVar "parse") (ELit (LString "\"ab\\qc\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 4))) (ELit (LString "invalid escape sequence")))) (EApp (EVar "parse") (ELit (LString "\"\\n\\q\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "invalid \\u escape")))) (EApp (EVar "parse") (ELit (LString "\"\\u12G4\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "invalid \\u escape")))) (EApp (EVar "parse") (ELit (LString "\"\\u12\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 3))) (ELit (LString "invalid \\u escape")))) (EApp (EVar "parse") (ELit (LString "\"x\\uD834\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 3))) (ELit (LString "invalid \\u escape")))) (EApp (EVar "parse") (ELit (LString "\"a\\uDC00\"")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "invalid \\u escape")))) (EApp (EVar "parse") (ELit (LString "\"\\uD834\\u0041\"")))))))
(DTest false "parse puts a bad number at its first character" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LString "invalid number: no digits")))) (EApp (EVar "parse") (ELit (LString "-")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "invalid number: no digits")))) (EApp (EVar "parse") (ELit (LString "[-]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LString "invalid number: no digits after decimal point")))) (EApp (EVar "parse") (ELit (LString "1.")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 5))) (ELit (LString "invalid number: leading zero")))) (EApp (EVar "parse") (ELit (LString "[1, 01]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 3))) (ELit (LString "invalid number: leading zero")))) (EApp (EVar "parse") (ELit (LString "[ -01]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LString "invalid number")))) (EApp (EVar "parse") (ELit (LString "1e")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 5))) (ELit (LString "invalid number")))) (EApp (EVar "parse") (ELit (LString "[0, -1e+]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "number out of range: a number with a fraction or an exponent is at most 1.7976931348623157e308 in size")))) (EApp (EVar "parse") (ELit (LString "[1e400]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 7))) (ELit (LString "integer out of range: an integer is from -4611686018427387904 to 4611686018427387903")))) (EApp (EVar "parse") (ELit (LString "{\"a\": 4611686018427387904}")))))))
(DTest false "parse counts a line from the start of its text and ends it at a newline" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 3))) (ELit (LInt 8))) (ELit (LString "unexpected character '?'")))) (EApp (EVar "parse") (ELit (LString "{\n  \"a\": 1,\n  \"b\": ?\n}")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 3))) (ELit (LInt 8))) (ELit (LString "unexpected character '?'")))) (EApp (EVar "parse") (ELit (LString "{\r\n  \"a\": 1,\r\n  \"b\": ?\r\n}")))))))
(DTest false "parse counts a carriage return and a tab as one character of their line" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 7))) (ELit (LString "expected ',' or ']' in array")))) (EApp (EVar "parse") (ELit (LString "[1,\r2 x]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 7))) (ELit (LString "expected ',' or ']' in array")))) (EApp (EVar "parse") (ELit (LString "[1,\t2 x]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 2))) (ELit (LInt 1))) (ELit (LString "unexpected end of input")))) (EApp (EVar "parse") (ELit (LString "[1,\r\n")))))))
(DTest false "parse counts a character outside ASCII as one column" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 6))) (ELit (LString "expected ',' or ']' in array")))) (EApp (EVar "parse") (ELit (LString "[\"é\" x]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 6))) (ELit (LString "expected ',' or ']' in array")))) (EApp (EVar "parse") (ELit (LString "[\"😀\" x]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 2))) (ELit (LInt 5))) (ELit (LString "expected ',' or ']' in array")))) (EApp (EVar "parse") (ELit (LString "[\"é\",\n\"😀\" x]")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 2))) (ELit (LInt 2))) (ELit (LString "trailing characters after JSON value")))) (EApp (EVar "parse") (ELit (LString "\"😀\"\n x")))))))
(DTest false "parse puts the end of an empty or blank text on its last line" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LString "unexpected end of input")))) (EApp (EVar "parse") (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 2))) (ELit (LInt 1))) (ELit (LString "unexpected end of input")))) (EApp (EVar "parse") (ELit (LString "\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 3))) (ELit (LInt 2))) (ELit (LString "unexpected end of input")))) (EApp (EVar "parse") (ELit (LString "  \n\n ")))))))
(DTest false "parseLines gives the line and the column in that line" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 3))) (ELit (LInt 6))) (ELit (LString "expected ',' or ']' in array"))) (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 4)))))) (EApp (EVar "parseLines") (ELit (LString "1\n\n  [2 3]\n4")))))
(DTest false "parseLines gives a column on a third line with no blank line before it" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 1)))) (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 2)))) (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 3))) (ELit (LInt 3))) (ELit (LString "unexpected character 'x'"))))) (EApp (EVar "parseLines") (ELit (LString "1\n2\n  x")))))
(DTest false "parseLines counts characters, and a carriage return as one" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 1)))) (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 2)))) (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LString "trailing characters after JSON value"))))) (EApp (EVar "parseLines") (ELit (LString "1\n2\n\"é\" x")))) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 5))) (ELit (LString "unexpected end of input"))))) (EApp (EVar "parseLines") (ELit (LString "[2,\r\n")))))))
(DTest false "parse and parseLines place a fault at the end of a long text at once" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 200004))) (ELit (LString "trailing characters after JSON value")))) (EApp (EVar "parse") (EApp (EVar "stringConcat") (EListLit (EApp (EVar "quoted") (EApp (EApp (EVar "repeat") (ELit (LInt 200000))) (ELit (LString "a")))) (ELit (LString " x")))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 200002))) (ELit (LString "unterminated string")))) (EApp (EVar "parse") (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"")) (EApp (EApp (EVar "repeat") (ELit (LInt 200000))) (ELit (LString "a"))))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 1))) (ELit (LInt 200001))) (ELit (LString "unexpected character 'x'")))) (EApp (EVar "parse") (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (ELit (LInt 200000))) (ELit (LString " "))) (ELit (LString "x")))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 100001))) (ELit (LInt 1))) (ELit (LString "unexpected character 'x'")))) (EApp (EVar "parse") (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (ELit (LInt 100000))) (ELit (LString "\n"))) (ELit (LString "x")))))) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (EApp (EVar "JInt") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "faultAt") (ELit (LInt 2))) (ELit (LInt 60001))) (ELit (LString "unexpected character 'x'"))))) (EApp (EVar "parseLines") (EApp (EVar "stringConcat") (EListLit (ELit (LString "1\n")) (EApp (EApp (EVar "repeat") (ELit (LInt 60000))) (ELit (LString " "))) (ELit (LString "x")))))))))
