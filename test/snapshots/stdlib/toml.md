# META
source_lines=1988
stages=DESUGAR,MARK
# SOURCE
{- | A reader for a subset of TOML.

   `parse` reads a document with `[section]` and `[[table]]` headers and
   keys whose values are basic strings (double-quoted, with TOML 1.0.0's
   escapes `\b \t \n \f \r \" \\ \uXXXX \UXXXXXXXX`), arrays of basic
   strings, integers, booleans, inline tables of these, or arrays of inline
   tables, with `#` comments.
   Anything else is an error, never silently dropped: literal strings
   (`'..'`) as values, multi-line strings, an array written over more than
   one line, an integer with `_` between its digits or in hexadecimal, octal
   or binary, floats, dates, dotted keys, any
   other escape (including TOML 1.1's `\e` and `\xHH`), and a raw control
   character other than tab inside a string.

   An inline table, `env = { LANG = "C", n = 1 }`, is read as if its members
   were written under a `[env]` header: under `[package]` the member `LANG` is
   `"package.env.LANG"`, and under the `i`-th `[[case]]` it is
   `"case.i.env.LANG"`. Its values are any the reader reads, an inline table
   among them (`a = { b = { c = 1 } }` gives `"a.b.c"`). Its keys follow the
   rules of every other key. `{}` defines the table and adds no value, so no
   lookup finds it. As TOML 1.0.0 has it, an inline table is written on one
   line, takes no comma before its `}`, defines each member once, and is
   closed: a later `[env]` header, or another definition of env, is an error.
   An array of inline tables, `step = [{ run = "a" }, { run = "b" }]`, is read as
   if each table were written under a `[[step]]` header (`"step.0.run"`), and is
   closed too.

   A key, and each segment of a header, is a bare key (`A-Za-z0-9_-`), a
   basic-quoted key with its escapes decoded, or a literal-quoted key:
   `"stdc++" = ""` and `'m' = ""` read the keys stdc++ and m, and
   `["target"]` is the table target. Any other spelling is an error, and so
   is a decoded key or segment that is empty. A key written with a `.` outside
   quotes (`a.b = 1`) is a dotted key, which is not read.

   The parsed `Toml` is a flat list of keys and values, with every key
   qualified by its section: `name` under `[package]` is `"package.name"`,
   and a key under the `i`-th `[[gate]]` header is `"gate.i.name"`. A
   header that continues the name of an array of tables belongs to its last
   element: after a `[[gate]]`, a key under `[gate.env]` is `"gate.0.env.k"`,
   and `[[gate.step]]` opens `"gate.0.step.0"`.
   A key or header segment that holds a `.` or starts with a `"` is written in quotes
   inside the qualified name, with `\` and `"` escaped by a `\`, so the name
   splits back into the segments written: `"lodash.merge" = "^1"` under
   `[deps]` is `deps."lodash.merge"`, which is not the key merge under
   `[deps.lodash]`.
   `getString`, `getInt`, `getBool` and `getArray` look a value up by that
   qualified key; `tableCount` and
   `tableEntry` work with array-of-table entries. A table that holds no key
   leaves no key in the list; `tableNames` lists every table a document
   opens. There is no writer.

   A key defined twice in one table, and a `[table]` opened twice, are errors,
   as TOML has it. `parseKeepingRepeats` reads such a document.

   Every error of `parse` starts with `line N: `, N counted from 1, the line
   the error is about. A name defined twice is reported at its second
   definition and says on which line the first was. -}

-- This module is the general TOML reader: it knows nothing about
-- `medaka.toml`'s schema.  The `[package]`/`[workspace]` accessors live in
-- `compiler/support/manifest.mdk`.

import array.{sliceClamped}
import list.{reverse}
import map.{Map, get, has, insertWith, insert}
import string.{
  lines,
  startsWith,
  endsWith,
  take,
  drop,
  indexOf,
  contains,
  replaceAll,
  trimAscii,
  padLeft,
}
import char.{isAlphaNumAscii, isDigit}
import char as Char
import string as Str
import int as Int
import core.{Display}

-- # The document

-- | A value: a string, an array of strings, an integer, or a boolean.
public export data TomlValue =
  | TString String
  | TArray (List String)
  | TInt Int
  | TBool Bool

-- | A parsed document: its keys, qualified by section, with their values.
public export data Toml = Toml (List (String, TomlValue))

-- ── Comment stripping ────────────────────────────────────────────────────────

-- Strip a `#` comment from a line, respecting quoted strings so
-- `entry = "foo#bar"` and `'a#b' = 1` are preserved.  Inside a double-quoted
-- string a backslash escapes the next character, so `\"` does not close it
-- and `\\` before `"` does; a single-quoted string has no escapes.
stripComment : String -> String
stripComment s =
  let arr = stringToChars s
  let n = arrayLength arr
  stripCommentGo arr 0 n NoQuote False []

-- Which quoted string the comment scan is inside, if any.
data QuoteState = NoQuote | InBasic | InLiteral

stripCommentGo : Array Char ->
  Int ->
  Int ->
  QuoteState ->
  Bool ->
  List Char ->
  String
stripCommentGo arr i n q esc acc
  | i >= n = stringFromChars (arrayFromList (reverse acc))
  | otherwise = stripCommentStep arr i n q esc acc (arrayGetUnsafe i arr)

stripCommentStep : Array Char ->
  Int ->
  Int ->
  QuoteState ->
  Bool ->
  List Char ->
  Char ->
  String
stripCommentStep arr i n q esc acc c = go q
  where
    keep q2 e = stripCommentGo arr (i + 1) n q2 e (c :: acc)
    go InBasic
      | esc = keep InBasic False
      | c == '\\' = keep InBasic True
      | c == '"' = keep NoQuote False
      | otherwise = keep InBasic False
    go InLiteral
      | c == '\'' = keep NoQuote False
      | otherwise = keep InLiteral False
    go NoQuote
      | c == '"' = keep InBasic False
      | c == '\'' = keep InLiteral False
      | c == '#' = stringFromChars (arrayFromList (reverse acc))
      | otherwise = keep NoQuote False

-- The first control character in a line's comment that TOML does not allow
-- there, if any.  Few lines hold a control character at all, so the comment is
-- looked for only in those.
commentControl : String -> Option Char
commentControl l
  | Str.any isRawControl l =
    Str.find isRawControl (drop (stringLength (stripComment l)) l)
  | otherwise = None

-- ── String value parser ──────────────────────────────────────────────────────

-- Parse a basic string from an Array Char starting at position i, decoding
-- its escapes.  `key` names the key being read, for the errors.
-- Returns Ok (value, nextIndex) or Err message.
parseQuotedStr : String -> Array Char -> Int -> Result String (String, Int)
parseQuotedStr key arr i
  | i >= arrayLength arr = Err "unexpected end of input"
  | arrayGetUnsafe i arr == '"' = parseQuotedBody key arr (i + 1) []
  | otherwise = Err "expected '\"'"

parseQuotedBody : String ->
  Array Char ->
  Int ->
  List Char ->
  Result String (String, Int)
parseQuotedBody key arr i0 acc0 = go i0 acc0
  where
    go i acc
      | i >= arrayLength arr = Err (unterminatedMsg key)
      | otherwise = bodyChar i acc (arrayGetUnsafe i arr)
    bodyChar i acc c
      | c == '"' = Ok (stringFromChars (arrayFromList (reverse acc)), i + 1)
      | c == '\\' = parseEscape key arr (i + 1) acc
      | isRawControl c = Err (rawControlMsg key c)
      | otherwise = go (i + 1) (c :: acc)

rawControlMsg : String -> Char -> String
rawControlMsg key c = stringConcat [
  "invalid string for key '",
  key,
  "': raw control character ",
  describeChar c,
  " must be escaped",
]

-- The reader is line-based, so a missing closing quote and a string broken
-- across lines both reach here as the line ending early.
unterminatedMsg : String -> String
unterminatedMsg key = stringConcat [
  "invalid string for key '", key,
  "': unterminated string (a string must close on the same line; write a newline as \\n)"
]

-- TOML forbids every control character but tab raw inside a basic string.
isRawControl : Char -> Bool
isRawControl c =
  let k = charCode c
  k < 32 && k /= 9 || k == 127

-- A character as it appears in an error: itself when printable ASCII,
-- otherwise its `U+XXXX` code point.
describeChar : Char -> String
describeChar c
  | charCode c > 32 && charCode c < 127 = stringConcat ["'", charToStr c, "'"]
  | otherwise = stringConcat ["U+", hexPad 4 (charCode c)]

-- `n` in lowercase hexadecimal, left-padded with zeros to `width` digits.
hexPad : Int -> Int -> String
hexPad width n = padLeft width '0' (hexDigits n)

hexDigits : Int -> String
hexDigits n
  | n < 16 = hexDigit n
  | otherwise = stringConcat [hexDigits (n / 16), hexDigit (n % 16)]

hexDigit : Int -> String
hexDigit d = match Char.fromDigit d
  Some c => charToStr c
  None => "?"

-- The character after a backslash at `i`.  It is read only once `i` is known
-- to be in bounds: a `where` binding is evaluated before the guards.
parseEscape : String ->
  Array Char ->
  Int ->
  List Char ->
  Result String (String, Int)
parseEscape key arr i acc
  | i >= arrayLength arr = Err (unterminatedMsg key)
  | otherwise = match arrayGetUnsafe i arr
    'u' => parseUnicodeEscape key arr (i + 1) 4 acc
    'U' => parseUnicodeEscape key arr (i + 1) 8 acc
    c => match simpleEscape c
      Some d => parseQuotedBody key arr (i + 1) (d :: acc)
      None =>
        Err
          (stringConcat [
            "invalid string for key '",
            key,
            "': unknown escape ",
            if charCode c > 32 && charCode c < 127 then
              stringConcat ["'\\", charToStr c, "'"]
            else
              describeChar c,
          ])

-- The character a one-letter escape stands for.
simpleEscape : Char -> Option Char
simpleEscape c
  | c == 'b' = charFromCode 8
  | c == 't' = charFromCode 9
  | c == 'n' = charFromCode 10
  | c == 'f' = charFromCode 12
  | c == 'r' = charFromCode 13
  | c == '"' = Some '"'
  | c == '\\' = Some '\\'
  | otherwise = None

-- `\u` and `\U` take exactly `width` hex digits naming a Unicode scalar
-- value (no surrogates, nothing above U+10FFFF).
parseUnicodeEscape : String ->
  Array Char ->
  Int ->
  Int ->
  List Char ->
  Result String (String, Int)
parseUnicodeEscape key arr i width acc = match hexRun arr i width 0
  None =>
    Err
      (stringConcat [
        "invalid string for key '",
        key,
        "': \\",
        if width == 4 then "u" else "U",
        " needs ",
        intToString width,
        " hex digits",
      ])
  Some cp => match charFromCode cp
    Some d => parseQuotedBody key arr (i + width) (d :: acc)
    None =>
      Err
        (stringConcat [
          "invalid string for key '",
          key,
          "': U+",
          hexPad 4 cp,
          " is not a Unicode scalar value",
        ])

-- The value of the `count` hex digits at `i`, or None if any is missing.
hexRun : Array Char -> Int -> Int -> Int -> Option Int
hexRun arr i count acc
  | count == 0 = Some acc
  | i >= arrayLength arr = None
  | otherwise = match Char.toDigit (arrayGetUnsafe i arr)
    Some d => hexRun arr (i + 1) (count - 1) (acc * 16 + d)
    None => None

-- ── Array value parser ───────────────────────────────────────────────────────

-- Parse a `["str1", "str2"]` array starting at position `i` (must point at `[`).
parseArrayValue : String ->
  Array Char ->
  Int ->
  Result String (List String, Int)
parseArrayValue key arr i
  | i >= arrayLength arr = Err "unexpected end of input"
  | arrayGetUnsafe i arr == '[' = parseArrayItems key arr (i + 1) []
  | otherwise = Err "expected '['"

-- Skip spaces and parse a string item, or close on `]`.  Called at the start
-- of the array and again after each comma, i.e. wherever an item (or the
-- close) is expected next.
parseArrayItems : String ->
  Array Char ->
  Int ->
  List String ->
  Result String (List String, Int)
parseArrayItems key arr i0 acc = go i0
  where
    go i
      | i >= arrayLength arr = Err (unclosedArrayMsg key)
      | arrayGetUnsafe i arr == ']' = Ok (reverse acc, i + 1)
      | arrayGetUnsafe i arr == ' ' = go (i + 1)
      | arrayGetUnsafe i arr == '\t' = go (i + 1)
      | arrayGetUnsafe i arr == '"' = parseArrayItemStr key arr i acc
      | otherwise =
        Err
          (stringConcat [
            "array for key '",
            key,
            "' holds an item that is not a quoted string (it starts with '",
            charToStr (arrayGetUnsafe i arr),
            "'); only an array of strings is read",
          ])

parseArrayItemStr : String ->
  Array Char ->
  Int ->
  List String ->
  Result String (List String, Int)
parseArrayItemStr key arr i acc = do
  (s, j) <- parseQuotedStr key arr i
  parseArraySep key arr j (s :: acc)

-- After a parsed item: only a `,` (another item may follow, a trailing comma
-- before `]` is fine) or `]` (close) is valid next.  Anything else, most
-- commonly another quoted item with no comma between, `["x" "y"]`, is a
-- malformed array and must be rejected loudly rather than silently accepted
-- as two adjacent items.
-- An array whose `]` is not on its own line: either never closed, or written
-- over several lines, which this reader does not read.
unclosedArrayMsg : String -> String
unclosedArrayMsg key =
  "array for key '\{key}' is not closed on its line; an array written over more than one line is not read"

parseArraySep : String ->
  Array Char ->
  Int ->
  List String ->
  Result String (List String, Int)
parseArraySep key arr i0 acc = go i0
  where
    go i
      | i >= arrayLength arr = Err (unclosedArrayMsg key)
      | arrayGetUnsafe i arr == ' ' = go (i + 1)
      | arrayGetUnsafe i arr == '\t' = go (i + 1)
      | arrayGetUnsafe i arr == ',' = parseArrayItems key arr (i + 1) acc
      | arrayGetUnsafe i arr == ']' = Ok (reverse acc, i + 1)
      | otherwise =
        Err
          (stringConcat [
            "expected ',' or ']' in array, found: '",
            charToStr (arrayGetUnsafe i arr),
            "'",
          ])

-- ── Key-value line parser ────────────────────────────────────────────────────

skipSpaces : Array Char -> Int -> Int -> Int
skipSpaces arr i0 n = go i0
  where
    go i
      | i >= n = n
      | arrayGetUnsafe i arr == ' ' = go (i + 1)
      | arrayGetUnsafe i arr == '\t' = go (i + 1)
      | otherwise = i

-- The index of the first character at or after `i` that is not ASCII
-- whitespace (code points 9 to 13 and 32, as `trimAscii` reads it): the
-- space around a key, a header segment and its dots.
skipWhite : Array Char -> Int -> Int -> Int
skipWhite arr i0 n = go i0
  where
    go i
      | i >= n = n
      | charIsSpace (arrayGetUnsafe i arr) = go (i + 1)
      | otherwise = i

-- How a key is named in the errors of a quoted key that does not decode.
quotedKeyLabel : String
quotedKeyLabel = "(quoted key)"

-- A character of a TOML bare key: `A-Za-z0-9_-`.
isBareKeyChar : Char -> Bool
isBareKeyChar c = isAlphaNumAscii c || c == '_' || c == '-'

-- The key at `i`, as TOML reads it, and the index after it: a bare key, a
-- basic-quoted key with its escapes decoded, or a literal-quoted key.  `None`
-- when no key starts at `i`.  The key may be empty or hold `.`; the caller
-- decides what that means.  `i` may be `n`, as after a header's trailing `.`,
-- so the character is read only below that guard.
readKey : Array Char -> Int -> Int -> Result String (Option (String, Int))
readKey arr n i
  | i >= n = Ok None
  | otherwise = match arrayGetUnsafe i arr
    '"' => map Some (parseQuotedStr quotedKeyLabel arr i)
    '\'' => map Some (parseLiteralKey arr n (i + 1) [])
    _ =>
      let j = bareEnd arr n i
      if j == i then Ok None else Ok (Some (charsText arr i j, j))

-- The characters at indices `[lo, hi)` of `arr`, as a string.
charsText : Array Char -> Int -> Int -> String
charsText arr lo hi = arr |> sliceClamped lo hi |> stringFromChars

-- The index after the bare-key characters that start at `i`.
bareEnd : Array Char -> Int -> Int -> Int
bareEnd arr n i0 = go i0
  where
    go i
      | i < n && isBareKeyChar (arrayGetUnsafe i arr) = go (i + 1)
      | otherwise = i

-- The text of a literal-quoted key whose opening quote is before `i`, and the
-- index after its closing quote.  A literal string has no escapes.
parseLiteralKey : Array Char ->
  Int ->
  Int ->
  List Char ->
  Result String (String, Int)
parseLiteralKey arr n i0 acc0 = go i0 acc0
  where
    go i acc
      | i >= n = Err (unterminatedMsg quotedKeyLabel)
      | otherwise = literalChar i acc (arrayGetUnsafe i arr)
    literalChar i acc c
      | c == '\'' = Ok (stringFromChars (arrayFromList (reverse acc)), i + 1)
      | isRawControl c = Err (rawControlMsg quotedKeyLabel c)
      | otherwise = go (i + 1) (c :: acc)

-- What a line defines: a qualified name and the value it holds.  An inline
-- table is a name with no value of its own, followed by its members.
type Member = (String, Option TomlValue)

-- Parse `key = value` where value is a quoted string, an array, an inline
-- table, an integer or a boolean, and the key is bare or quoted.  The names
-- are qualified by the key, not by a section.
parseKv : String -> Result String (List Member)
parseKv line =
  let arr = stringToChars line
  let n = arrayLength arr
  match readKey arr n (skipWhite arr 0 n)
    Err e => Err e
    Ok None => noKey arr n (skipWhite arr 0 n)
    Ok (Some (key, j)) =>
      let eq = skipWhite arr j n
      if eq >= n || arrayGetUnsafe eq arr /= '=' then
        noKey arr n eq
      else
        keyedValue arr n key (skipSpaces arr (eq + 1) n)

-- The value after a key that has been read.  Dotted keys (`foo.bar = "zzz"`)
-- are unsupported and stop in `noKey`, so a key that reaches here is one name,
-- and it is named as `segmentName` writes it.
keyedValue : Array Char -> Int -> String -> Int -> Result String (List Member)
keyedValue arr n key valStart
  | key == "" = Err "empty key: write a key before '='"
  | otherwise = parseKvValue arr n valStart key

-- A key or header segment as the qualified names write it.  One that holds a
-- `.` is quoted, or its name could not be told from a dotted path; one that
-- starts with a `"` is quoted too, so that a segment starts with a `"` only
-- when it is a quoted one.
segmentName : String -> String
segmentName seg
  | contains "." seg || startsWith "\"" seg = stringConcat [
    "\"",
    replaceAll "\"" "\\\"" (replaceAll "\\" "\\\\" seg),
    "\"",
  ]
  | otherwise = seg

-- The segments of a qualified name, each as `segmentName` wrote it: the inverse
-- of joining them with `.`.  It reads a quoted segment as one, which
-- `path.segments` does not, and a name is no file path.
nameSegments : String -> List String
-- lint-disable-next-line rule-stdlib-reimpl
nameSegments name = go 0 []
  where
    arr = stringToChars name
    n = arrayLength arr
    go i acc =
      let j = segmentEnd arr n i
      let acc2 = charsText arr i j :: acc
      if j >= n then reverse acc2 else go (j + 1) acc2

-- The index of the `.` that ends the segment starting at `i`, or `n`.  A
-- segment that starts with `"` ends at its closing quote, and a `\` in it
-- escapes the next character.
segmentEnd : Array Char -> Int -> Int -> Int
segmentEnd arr n i
  | i < n && arrayGetUnsafe i arr == '"' = quotedEnd (i + 1)
  | otherwise = plainEnd i
  where
    plainEnd j
      | j < n && arrayGetUnsafe j arr /= '.' = plainEnd (j + 1)
      | otherwise = j
    quotedEnd j
      | j >= n = n
      | arrayGetUnsafe j arr == '\\' = quotedEnd (j + 2)
      | arrayGetUnsafe j arr == '"' = j + 1
      | otherwise = quotedEnd (j + 1)

-- Why the line has no key before an `=` at `at`: it has no `=`, the key
-- continues as a dotted key, or the text before the `=` is no TOML key.
noKey : Array Char -> Int -> Int -> Result String (List Member)
noKey arr n at = match firstEqual arr n 0
  None => Err (stringConcat ["expected '=' in: ", stringFromChars arr])
  Some e =>
    let text = charsText arr 0 e |> trimAscii
    if at < n && arrayGetUnsafe at arr == '.' then
      Err
        (stringConcat [
          "dotted key '", text, "' is not supported: use table headers instead"
        ])
    else if text == "" then
      Err "empty key: write a key before '='"
    else
      Err
        (stringConcat [
          "key '",
          text,
          "' is not a bare key (letters, digits, `_` and `-`): write it in quotes",
        ])

-- The index of the first `=` at or after `i`, if any.
firstEqual : Array Char -> Int -> Int -> Option Int
firstEqual arr n i0 = go i0
  where
    go i
      | i >= n = None
      | arrayGetUnsafe i arr == '=' = Some i
      | otherwise = go (i + 1)

parseKvValue : Array Char -> Int -> Int -> String -> Result String (List Member)
parseKvValue arr n i key
  | i >= n = Err (stringConcat ["missing value for key: ", key])
  | arrayGetUnsafe i arr == '{' = parseKvInline arr n i key
  | tableArrayAt arr n i = do
    (members, j) <- parseTableArray arr n i (segmentName key)
    map (_ => members) (checkLineConsumed arr j key)
  | otherwise =
    map
      (read => [(segmentName key, Some (snd read))])
      (parseKvPlain arr n i key)

-- A value that is no inline table, with the key as written.
parseKvPlain : Array Char ->
  Int ->
  Int ->
  String ->
  Result String (String, TomlValue)
parseKvPlain arr n i key
  | tripleQuoteAt arr i =
    Err
      (unsupportedMsg
        key
        (restOfLine arr n i)
        "a multi-line string is not read; write it in one basic string, with \\n for each line break")
  | arrayGetUnsafe i arr == '"' = parseKvStr arr i key
  | arrayGetUnsafe i arr == '[' = parseKvArr arr i key
  | otherwise = parseKvScalar (restOfLine arr n i) key

-- ── Inline table parser ──────────────────────────────────────────────────────

-- The inline table of the key `key`, whose `{` is at `i`: the members and the
-- table itself, each named as `segmentName` and `qualifyKey` write a name
-- under a `[key]` header.
parseKvInline : Array Char ->
  Int ->
  Int ->
  String ->
  Result String (List Member)
parseKvInline arr n i key = do
  (members, j) <- parseInlineTable arr n i (segmentName key)
  map (_ => members) (checkLineConsumed arr j key)

-- The inline table named `name` whose `{` is at `i`, as its members and the
-- index after its `}`.  The table comes first, as a name with no value.
parseInlineTable : Array Char ->
  Int ->
  Int ->
  String ->
  Result String (List Member, Int)
parseInlineTable arr n i name =
  let start = skipSpaces arr (i + 1) n
  if start >= n then
    Err (unclosedInlineMsg name)
  else if arrayGetUnsafe start arr == '}' then
    Ok ([(name, None)], start + 1)
  else
    map
      (read => ((name, None) :: fst read, snd read))
      (inlineMembers arr n start name [])

-- Whether an array whose first item is an inline table starts at `i`.
tableArrayAt : Array Char -> Int -> Int -> Bool
tableArrayAt arr n i =
  isCharAt '[' arr i && isCharAt '{' arr (skipSpaces arr (i + 1) n)

-- The array of inline tables named `name` whose `[` is at `i`, as the members
-- of its tables and the index after its `]`.  The `k`-th table is named as the
-- `k`-th `[[name]]` element is, and the array's own name comes first, as a name
-- with no value.
parseTableArray : Array Char ->
  Int ->
  Int ->
  String ->
  Result String (List Member, Int)
parseTableArray arr n i name =
  map
    (read => ((name, None) :: fst read, snd read))
    (arrayTables arr n name (skipSpaces arr (i + 1) n))

-- The tables of the array `name` from the one at `start`, the first.  A `,` may
-- stand before the `]`.
arrayTables : Array Char ->
  Int ->
  String ->
  Int ->
  Result String (List Member, Int)
arrayTables arr n name start = go start 0 []
  where
    -- Table number `k` is at `i`, after the members `groups` (last first).
    go i k groups
      | i >= n = Err (unclosedArrayMsg name)
      | arrayGetUnsafe i arr == ']' = Ok (flat (reverse groups), i + 1)
      | arrayGetUnsafe i arr == '{' = do
        (members, j) <- parseInlineTable arr n i "\{name}.\{intToString k}"
        afterTable (skipSpaces arr j n) k (members :: groups)
      | otherwise =
        Err
          "array for key '\{name}' holds inline tables and an item that is none (it starts with '\{charToStr (arrayGetUnsafe i arr)}')"
    afterTable i k groups
      | i >= n = Err (unclosedArrayMsg name)
      | arrayGetUnsafe i arr == ',' =
        go (skipSpaces arr (i + 1) n) (k + 1) groups
      | arrayGetUnsafe i arr == ']' = Ok (flat (reverse groups), i + 1)
      | otherwise =
        Err
          "expected ',' or ']' in array, found: '\{charToStr (arrayGetUnsafe i arr)}'"

unclosedInlineMsg : String -> String
unclosedInlineMsg name = stringConcat [
  "inline table '",
  name,
  "' is not closed: it ends with '}' on the line it starts (TOML 1.0 allows no newline inside the braces)",
]

-- The members of the inline table `name` from the key at `i`, which is not
-- blank, after the groups of members `groups` (last first).
inlineMembers : Array Char ->
  Int ->
  Int ->
  String ->
  List (List Member) ->
  Result String (List Member, Int)
inlineMembers arr n i name groups = match readKey arr n i
  Err e => Err e
  Ok None => Err (noMemberKey arr n i name)
  Ok (Some (seg, j)) => inlineMember arr n seg (skipSpaces arr j n) name groups

noMemberKey : Array Char -> Int -> Int -> String -> String
noMemberKey arr n i name
  | i >= n = unclosedInlineMsg name
  | arrayGetUnsafe i arr == '=' = "empty key: write a key before '='"
  | otherwise = stringConcat [
    "expected a key in the inline table '",
    name,
    "', found: '",
    charToStr (arrayGetUnsafe i arr),
    "'",
  ]

-- The member whose key `seg` has been read, with `at` after it.
inlineMember : Array Char ->
  Int ->
  String ->
  Int ->
  String ->
  List (List Member) ->
  Result String (List Member, Int)
inlineMember arr n seg at name groups
  | seg == "" = Err "empty key: write a key before '='"
  | at >= n = Err (unclosedInlineMsg name)
  | arrayGetUnsafe at arr == '.' =
    Err
      (stringConcat [
        "key '",
        seg,
        "' in the inline table '",
        name,
        "' is followed by '.': a dotted key is not supported, nest a table instead",
      ])
  | arrayGetUnsafe at arr /= '=' =
    Err
      (stringConcat [
        "expected '=' after key '", seg, "' in the inline table '", name, "'"
      ])
  | otherwise =
    inlineValue
      arr
      n
      (qualifyKey name (segmentName seg))
      (skipSpaces arr (at + 1) n)
      name
      groups

-- The value of the member `member` of the inline table `name`, at `i`.
inlineValue : Array Char ->
  Int ->
  String ->
  Int ->
  String ->
  List (List Member) ->
  Result String (List Member, Int)
inlineValue arr n member i name groups
  | i >= n = Err (unclosedInlineMsg name)
  | arrayGetUnsafe i arr == '{' = do
    (members, j) <- parseInlineTable arr n i member
    inlineAfter arr n j name (members :: groups)
  | tableArrayAt arr n i = do
    (members, j) <- parseTableArray arr n i member
    inlineAfter arr n j name (members :: groups)
  | arrayGetUnsafe i arr == '"' = do
    (s, j) <- parseQuotedStr member arr i
    inlineAfter arr n j name ([(member, Some (TString s))] :: groups)
  | arrayGetUnsafe i arr == '[' = do
    (xs, j) <- parseArrayValue member arr i
    inlineAfter arr n j name ([(member, Some (TArray xs))] :: groups)
  | otherwise = inlineScalar arr n member i name groups

-- A boolean or an integer, which runs to a space, a `,` or a `}`.
inlineScalar : Array Char ->
  Int ->
  String ->
  Int ->
  String ->
  List (List Member) ->
  Result String (List Member, Int)
inlineScalar arr n member i name groups =
  let j = valueEnd arr n i
  if j == i then
    Err (stringConcat ["missing value for key: ", member])
  else do
    (_, v) <- parseKvScalar (charsText arr i j) member
    inlineAfter arr n j name ([(member, Some v)] :: groups)

-- The index of the space, `,` or `}` that ends the bare value starting at `i`,
-- or `n`.
valueEnd : Array Char -> Int -> Int -> Int
valueEnd arr n i0 = go i0
  where
    go i
      | i >= n = n
      | endsValue (arrayGetUnsafe i arr) = i
      | otherwise = go (i + 1)
    endsValue c = c == ' ' || c == '\t' || c == ',' || c == '}'

-- After a member ending at `j`: a `}` closes the table, a `,` brings the next
-- member, and nothing else may follow.  A `,` before the `}` is an error.
inlineAfter : Array Char ->
  Int ->
  Int ->
  String ->
  List (List Member) ->
  Result String (List Member, Int)
inlineAfter arr n j name groups =
  let k = skipSpaces arr j n
  if k >= n then
    Err (unclosedInlineMsg name)
  else if arrayGetUnsafe k arr == '}' then
    Ok (flat (reverse groups), k + 1)
  else if arrayGetUnsafe k arr == ',' then
    inlineNext arr n (skipSpaces arr (k + 1) n) name groups
  else
    Err
      (stringConcat [
        "expected ',' or '}' in the inline table '",
        name,
        "', found: '",
        charToStr (arrayGetUnsafe k arr),
        "'",
      ])

-- After a `,`, at `i`: the next member's key.
inlineNext : Array Char ->
  Int ->
  Int ->
  String ->
  List (List Member) ->
  Result String (List Member, Int)
inlineNext arr n i name groups
  | i >= n = Err (unclosedInlineMsg name)
  | arrayGetUnsafe i arr == '}' =
    Err
      (stringConcat [
        "inline table '",
        name,
        "' ends with a comma: TOML 1.0 allows no ',' before '}'",
      ])
  | otherwise = inlineMembers arr n i name groups

-- After a value parser returns, the rest of the line must be
-- empty (once trimmed); comments are already stripped upstream
-- (`stripComment`, called in `parseLinesAcc` before `parseKv` ever runs).
-- Anything left over is trailing garbage: `name = "abc" this is garbage`, or
-- a missing comma between array items (`["x" "y"]`).  A triple-quoted string
-- never reaches here: `parseKvPlain` refuses it by name.
checkLineConsumed : Array Char -> Int -> String -> Result String Unit
checkLineConsumed arr j key =
  let trailing = restOfLine arr (arrayLength arr) j
  if trailing == "" then
    Ok ()
  else
    Err
      (stringConcat [
        "trailing content after value for key '", key, "': ", trailing
      ])

parseKvStr : Array Char -> Int -> String -> Result String (String, TomlValue)
parseKvStr arr i key = do
  (s, j) <- parseQuotedStr key arr i
  map (_ => (key, TString s)) (checkLineConsumed arr j key)

parseKvArr : Array Char -> Int -> String -> Result String (String, TomlValue)
parseKvArr arr i key = do
  (xs, j) <- parseArrayValue key arr i
  map (_ => (key, TArray xs)) (checkLineConsumed arr j key)

-- Whether `"""` starts at `i`.
tripleQuoteAt : Array Char -> Int -> Bool
tripleQuoteAt arr i =
  isCharAt '"' arr i && isCharAt '"' arr (i + 1) && isCharAt '"' arr (i + 2)

-- The refusal of the value `tok` of `key`, with why it is not read.
unsupportedMsg : String -> String -> String -> String
unsupportedMsg key tok why =
  "unsupported value for key '\{key}': \{tok} (\{why})"

-- The remaining characters of the line from `i`, trimmed.  Used for the
-- unquoted scalar forms (integer / boolean), which run to end-of-line.
restOfLine : Array Char -> Int -> Int -> String
restOfLine arr n i = charsText arr i n |> trimAscii

-- Unquoted scalar: `true`/`false`, or an integer.  Anything else (a float, a
-- datetime, a bare word) is an error, never a silent drop: the whole point of
-- this reader is that an unmodelled construct is loud.
parseKvScalar : String -> String -> Result String (String, TomlValue)
parseKvScalar tok key
  | tok == "true" = Ok (key, TBool True)
  | tok == "false" = Ok (key, TBool False)
  | hasLeadingZero tok = Err (unsupportedMsg key tok (unreadForm tok))
  | otherwise = match Int.parse tok
    Some n => Ok (key, TInt n)
    None => Err (unsupportedMsg key tok (unreadForm tok))

-- Whether `tok` is an integer written with a zero before its other digits,
-- which TOML does not allow.
hasLeadingZero : String -> Bool
hasLeadingZero tok =
  let chars = stringToChars (withoutSign tok)
  isCharAt '0' chars 0 && digitAt chars 1 && all isDigit chars

withoutSign : String -> String
withoutSign tok =
  if startsWith "+" tok || startsWith "-" tok then drop 1 tok else tok

-- Why an unquoted token that is no boolean and no integer in range is not
-- read, by the TOML form it has.
unreadForm : String -> String
unreadForm tok =
  let body = withoutSign tok
  let chars = stringToChars body
  if startsWith "'" tok then
    "a literal string is not read; write it in double quotes, escaping each \\ and \""
  else if hasLeadingZero tok then
    "an integer has no leading zeros in TOML; quote it to carry its text"
  else if digitAt chars 0 && all isDigit chars then
    "an integer outside -4611686018427387904 to 4611686018427387903 is not read"
  else if startsWith "0x" body
    || startsWith "0o" body
    || startsWith "0b" body then
    "a hexadecimal, octal or binary integer is not read; write it in decimal"
  else if digitAt chars 0
    && all (c => isDigit c || c == '_') chars
    && any (== '_') chars then
    "an integer with `_` between its digits is not read; write it without the `_`"
  else if dateShaped chars then
    "a date or a time is not read; quote it to carry its text"
  else if floatShaped body chars then
    "a float is not read; quote it to carry its text"
  else
    "expected a quoted string, a string array, an integer, or true/false"

digitAt : Array Char -> Int -> Bool
digitAt arr i = i < arrayLength arr && isDigit (arrayGetUnsafe i arr)

isCharAt : Char -> Array Char -> Int -> Bool
isCharAt c arr i = i < arrayLength arr && arrayGetUnsafe i arr == c

-- `1979-05-27…` or `07:32…`: a year and a dash, or an hour and a colon.
dateShaped : Array Char -> Bool
dateShaped arr =
  digitAt arr 0
    && digitAt arr 1
    && (isCharAt ':' arr 2
      || digitAt arr 2 && digitAt arr 3 && isCharAt '-' arr 4)

-- `3.14`, `1e6`, `6.02e+23`, and the two words TOML gives a float.
floatShaped : String -> Array Char -> Bool
floatShaped body arr =
  body == "inf"
    || body == "nan"
    || digitAt arr 0 && all isFloatChar arr && not (all isDigit arr)

isFloatChar : Char -> Bool
isFloatChar c =
  isDigit c
    || c == '.'
    || c == 'e'
    || c == 'E'
    || c == '+'
    || c == '-'
    || c == '_'

-- ── Document parser ──────────────────────────────────────────────────────────

-- A header line: `[name]` opens a plain table, `[[name]]` opens the next
-- element of an array of tables.  Each carries the line it was written on.
-- lint-disable-next-line rule-clone-type
data Header = HTable Int String | HArrayTable Int String

-- One name a document defines: the line it is written on, its qualified name
-- and its value, which an inline table's own name has none of.
type Entry = (Int, String, Option TomlValue)

-- The text between the `open` and `close` brackets that wrap `s`, trimmed.
-- None unless `s` starts with `open` and ends with `close`.
-- It needs at least one character between them: a bare `[]` names nothing,
-- so it is not a header.
bracketed : String -> String -> String -> Option String
bracketed open close s
  | stringLength s <= stringLength open + stringLength close = None
  | startsWith open s && endsWith close s =
    Some
      (s
        |> take (stringLength s - stringLength close)
        |> drop (stringLength open)
        |> trimAscii)
  | otherwise = None

-- Detect a section header written on line `ln` and classify it, or return
-- None.  `Some (Err _)` is a header whose name is no TOML table name.
-- `[[t]]` is checked first: it also satisfies the `[t]` shape.
parseHeader : Int -> String -> Option (Result String Header)
parseHeader ln s = match bracketed "[[" "]]" s
  Some name => Some (map (HArrayTable ln) (tableName name))
  None => map (name => map (HTable ln) (tableName name)) (bracketed "[" "]" s)

-- The name a header's text spells, its segments joined by `.`: each segment
-- is a bare or quoted key, spaces may surround a `.`, and a segment may not be
-- empty after decoding.  A segment is written as `segmentName` writes it, so
-- the name splits back into the segments written (`nameSegments`).  The text
-- between empty brackets (`[ ]`) is the top-level table.
tableName : String -> Result String String
tableName text
  | text == "" = Ok ""
  | otherwise = tableSegments (stringToChars text) text 0 []

tableSegments : Array Char ->
  String ->
  Int ->
  List String ->
  Result String String
tableSegments arr text i0 acc0 = go i0 acc0
  where
    n = arrayLength arr
    go i acc = match readKey arr n (skipWhite arr i n)
      Err e => Err e
      Ok None => Err (badTableName text)
      Ok (Some (seg, j)) =>
        let next = skipWhite arr j n
        if seg == "" then
          Err (badTableName text)
        else if next >= n then
          Ok (stringConcat (reverse (segmentName seg :: acc)))
        else if arrayGetUnsafe next arr == '.' then
          go (next + 1) ("." :: segmentName seg :: acc)
        else
          Err (badTableName text)

badTableName : String -> String
badTableName text = stringConcat [
  "table name '",
  text,
  "' is not a TOML table name: each segment is a bare key (letters, digits, `_` and `-`) or a quoted one, and none is empty",
]

-- Qualify a key relative to the current section.  Every section qualifies;
-- `[package]` is not special.
qualifyKey : String -> String -> String
qualifyKey section key
  | section == "" = key
  | otherwise = stringConcat [section, ".", key]

-- The table a header names: each run of its leading segments that names an
-- array of tables stands for that array's last element, so after `[[s]]` the
-- header `[s.t]` names `s.0.t`, and `[[s.u]]` the array `s.0.u`.  The last
-- segment is the header's own name and is never an element.
inLastElement : String -> Map String Int -> String
inLastElement name counts = go (nameSegments name) ""
  where
    go [] before = before
    go [own] before = qualifyKey before own
    go (segment :: rest) before =
      let here = qualifyKey before segment
      let seen = seenCount here counts
      go rest (if seen > 0 then "\{here}.\{seen - 1}" else here)

-- How many `[[name]]` elements have been opened so far, per table name.
seenCount : String -> Map String Int -> Int
seenCount name counts = optionOr 0 (get name counts)

bumpCount : String -> Map String Int -> Map String Int
bumpCount name counts = insertWith (+) name 1 counts

-- A message about the line `n` of the document, counted from 1.
atLine : Int -> String -> String
atLine n msg = "line \{n}: \{msg}"

-- The headers a document opens and the keys it defines, each in the order
-- written.  `ln` is the number of the line `l`, and a line whose reading fails
-- ends the loop with its message prefixed by that number.
parseLinesAcc : Int ->
  List String ->
  String ->
  Map String Int ->
  List Header ->
  List Entry ->
  Result String (List Header, List Entry)
parseLinesAcc _ [] _ _ headers acc = Ok (reverse headers, reverse acc)
parseLinesAcc ln (l :: _) _ _ _ _
  | (Some c) <- commentControl l =
    Err
      (atLine
        ln
        "raw control character \{describeChar c} in a comment is not allowed in TOML")
parseLinesAcc ln (l :: ls) section counts headers acc =
  let trimmed = trimAscii (stripComment l)
  if trimmed == "" then
    parseLinesAcc (ln + 1) ls section counts headers acc
  else match parseHeader ln trimmed
    Some (Err e) => Err (atLine ln e)
    Some (Ok (HTable _ written)) =>
      let hdr = inLastElement written counts
      parseLinesAcc (ln + 1) ls hdr counts (HTable ln hdr :: headers) acc
    Some (Ok (HArrayTable _ written)) =>
      let hdr = inLastElement written counts
      let idx = seenCount hdr counts
      parseLinesAcc
        (ln + 1)
        ls
        (stringConcat [hdr, ".", intToString idx])
        (bumpCount hdr counts)
        (HArrayTable ln hdr :: headers)
        acc
    None => match parseKv trimmed
      Err e => Err (atLine ln e)
      Ok members =>
        parseLinesAcc
          (ln + 1)
          ls
          section
          counts
          headers
          (fold
            (rest member =>
              (ln, qualifyKey section (fst member), snd member) :: rest)
            acc
            members)

-- Why a document defines a name twice, or None when it defines none twice: a
-- `[table]` opened twice, a name opened both as a `[table]` and as an
-- `[[array of tables]]`, a key written twice in one table, or a name written
-- both as a key and as a table.  The reason is about the line of the second
-- definition and names the line of the first.
repeatReason : List Header -> List Entry -> Option String
repeatReason headers entries = orElseWith (orElseWith (repeatedTable
  headers
  Map.empty
  Map.empty
  Map.empty) (_ =>
  firstRepeat entries Map.empty)) (_ =>
  keyAsTable headers (keyLines entries Map.empty))

-- Each key with the line that defines it.
keyLines : List Entry -> Map String Int -> Map String Int
keyLines [] seen = seen
keyLines ((ln, name, _) :: rest) seen = keyLines rest (insert name ln seen)

-- A header whose table, or a table that holds it, is also written as a key:
-- `a = 1` with `[a]`, or with `[a.b]`, which makes `a` a table too.
keyAsTable : List Header -> Map String Int -> Option String
keyAsTable [] _ = None
keyAsTable (header :: rest) keys =
  let (ln, table) = headerAt header
  match keyOnPath (nameSegments table) "" keys
    Some (key, first) => Some (keyAndTable key table first ln)
    None => keyAsTable rest keys

headerAt : Header -> (Int, String)
headerAt (HTable ln name) = (ln, name)
headerAt (HArrayTable ln name) = (ln, name)

-- The first run of leading segments that `keys` holds, with its line.
keyOnPath : List String -> String -> Map String Int -> Option (String, Int)
keyOnPath [] _ _ = None
keyOnPath (segment :: rest) before keys =
  let here = qualifyKey before segment
  match get here keys
    Some first => Some (here, first)
    None => keyOnPath rest here keys

-- `seen` maps each key met so far to the line that defined it.
firstRepeat : List Entry -> Map String Int -> Option String
firstRepeat [] _ = None
firstRepeat ((ln, name, _) :: rest) seen = match get name seen
  Some first => Some (keyTwice name ln first)
  None => firstRepeat rest (insert name ln seen)

-- `tables` and `arrays` map the names opened so far with `[…]` and with
-- `[[…]]` to the line of their first opening, and `holders` each name that a
-- longer header makes a table, as `[a.b]` makes `a` one, to that line.  The
-- top-level table (`[ ]`) is no name, so opening it again defines nothing
-- twice; a key repeated under it is a repeated key.
repeatedTable : List Header ->
  Map String Int ->
  Map String Int ->
  Map String Int ->
  Option String
repeatedTable [] _ _ _ = None
repeatedTable ((HTable _ "") :: rest) tables arrays holders =
  repeatedTable rest tables arrays holders
repeatedTable ((HTable ln name) :: rest) tables arrays holders =
  match get name arrays
    Some first => Some (tableAndArray name ln first)
    None => match get name tables
      Some first => Some (tableTwice name (enclosingArray name arrays) ln first)
      None =>
        repeatedTable
          rest
          (insert name ln tables)
          arrays
          (withHolders ln name holders)
repeatedTable ((HArrayTable ln name) :: rest) tables arrays holders
  | has name arrays = repeatedTable rest tables arrays holders
  | otherwise = match get name tables
    Some first => Some (tableAndArray name ln first)
    None => match get name holders
      Some first => Some (holderAndArray name ln first)
      None =>
        repeatedTable
          rest
          tables
          (insert name ln arrays)
          (withHolders ln name holders)

-- `holders` with every table that holds the table `name`, each mapped to the
-- first line that makes it one.
withHolders : Int -> String -> Map String Int -> Map String Int
withHolders ln name = go (nameSegments name) ""
  where
    go [] _ holders = holders
    go [_] _ holders = holders
    go (segment :: rest) before holders =
      let here = qualifyKey before segment
      go rest here (if has here holders then
        holders
      else
        insert here ln holders)

-- The array of tables whose element holds the table `name`: the shortest run
-- of its leading segments that `[[…]]` opens.
enclosingArray : String -> Map String Int -> Option String
enclosingArray name arrays = go (nameSegments name) ""
  where
    go [] _ = None
    go [_] _ = None
    go (segment :: rest) before =
      let here = qualifyKey before segment
      if has here arrays then Some here else go rest here

-- The repeat messages: `ln` is the line of the second definition, `first` the
-- line of the first.
keyTwice : String -> Int -> Int -> String
keyTwice key ln first
  | ln == first =
    atLine
      ln
      "key '\{key}' is defined twice on this line; an inline table defines each member once"
  | otherwise =
    atLine
      ln
      "key '\{key}' is defined twice (first on line \{first}); a TOML document defines a key once"

tableTwice : String -> Option String -> Int -> Int -> String
tableTwice name None ln first =
  atLine
    ln
    "table '\{name}' is opened twice (first on line \{first}) (`[\{name}]`); a TOML document opens a table once, and an array of tables is written `[[\{name}]]`"
tableTwice name (Some array) ln first =
  atLine
    ln
    "table '\{name}' is opened twice in one element of `[[\{array}]]` (first on line \{first}); an element opens each of its tables once"

keyAndTable : String -> String -> Int -> Int -> String
keyAndTable key table keyLine tableLine =
  atLine
    (max keyLine tableLine)
    "'\{key}' is written as a key on line \{keyLine} and as the table `\{table}` on line \{tableLine}; a TOML document gives a name one meaning"

tableAndArray : String -> Int -> Int -> String
tableAndArray name ln first =
  atLine
    ln
    "'\{name}' is opened both as a table (`[\{name}]`) and as an array of tables (`[[\{name}]]`) (first on line \{first}); a TOML document uses one form for a name"

holderAndArray : String -> Int -> Int -> String
holderAndArray name ln first =
  atLine
    ln
    "'\{name}' is opened as an array of tables (`[[\{name}]]`), but the header on line \{first} makes it a table; a TOML document uses one form for a name"

-- The keys and values the entries hold, without their lines: an inline
-- table's own name holds no value.
entryPairs : List Entry -> List (String, TomlValue)
entryPairs entries = filterMap entryPair entries

entryPair : Entry -> Option (String, TomlValue)
entryPair (_, k, v) = map (value => (k, value)) v

-- # Parsing

{- | The document written in a TOML string, or `Err` with a message for
   the first line that could not be read.

   Keys are qualified by their section. Comments and blank lines are
   ignored. A key defined twice in one table is an error, and so is a
   `[table]` opened twice; each error names its line (see above).

   An inline table's members are qualified as if written under a header of
   its key; `{}` adds none. A `[table]` header, or a second definition, of
   the name of an inline table is an error.

   > parse "[package]\nname = \"hello\"\nversion = \"0.1.0\""
   Ok (Toml [("package.name", TString "hello"), ("package.version", TString "0.1.0")])
   > parse "[[gate]]\nname = \"a\"\n[[gate]]\nname = \"b\""
   Ok (Toml [("gate.0.name", TString "a"), ("gate.1.name", TString "b")])
   > parse "[[case]]\nenv = { LANG = \"C\", deep = { n = 1 } }\nnone = {}"
   Ok (Toml [("case.0.env.LANG", TString "C"), ("case.0.env.deep.n", TInt 1)])
   > parse "port = 80\nport = 8080"
   Err "line 2: key 'port' is defined twice (first on line 1); a TOML document defines a key once"
   > parse "log = \"brief\"\n[log]\nlevel = 2"
   Err "line 2: 'log' is written as a key on line 1 and as the table `log` on line 2; a TOML document gives a name one meaning" -}
export
parse : String -> Result String Toml
parse s = map (read => Toml (entryPairs (snd read))) (readOnce s)

-- The headers and entries of a document that defines no name twice.
readOnce : String -> Result String (List Header, List Entry)
readOnce s = do
  (headers, entries) <- readDocument s
  match repeatReason headers entries
    Some why => Err why
    None => Ok (headers, entries)

-- The headers and entries of a document, repeats included.  A leading byte
-- order mark is refused by name: an editor does not show it, and TOML's
-- grammar has no place for it, so it would otherwise read as a bad first line.
readDocument : String -> Result String (List Header, List Entry)
readDocument s
  | startsWith "\u{feff}" s =
    Err
      (atLine
        1
        "the document starts with a byte order mark (U+FEFF), which an editor does not show and TOML does not allow; save the file without it")
  | otherwise = parseLinesAcc 1 (lines s) "" Map.empty [] []

{- | The tables a document opens, in the order written, named as `parse`
   qualifies their keys: `[a]` is `"a"` and the `i`-th `[[g]]` is `"g.i"`.
   A table that holds no key is listed too, where `parse`'s keys cannot show
   it. Refuses what `parse` refuses.

   > tableNames "[a]\n[b]\nrun = 1"
   Ok ["a", "b"]
   > tableNames "[[step]]\n[[step]]\nname = \"x\""
   Ok ["step.0", "step.1"] -}
export
tableNames : String -> Result String (List String)
tableNames s = map (read => headerNames Map.empty (fst read)) (readOnce s)

-- Each header's name, an array table's with its index, in the order written.
headerNames : Map String Int -> List Header -> List String
headerNames _ [] = []
headerNames counts ((HTable _ name) :: rest) = name :: headerNames counts rest
headerNames counts ((HArrayTable _ name) :: rest) =
  "\{name}.\{seenCount name counts}" :: headerNames (bumpCount name counts) rest

{- | What `parse` reads, without its refusal of a name defined twice: the
   document keeps every key in the order written, a repeated one included,
   and a lookup (`getString` and the others) answers with the first. For a
   reader that reports a repeat in its own words.

   > parseKeepingRepeats "port = 80\nport = 8080"
   Ok (Toml [("port", TInt 80), ("port", TInt 8080)]) -}
export
parseKeepingRepeats : String -> Result String Toml
parseKeepingRepeats s =
  map (read => Toml (entryPairs (snd read))) (readDocument s)

-- > parse "[workspace]\nmembers = [\"pkg-a\", \"pkg-b\"]"
-- Ok (Toml [("workspace.members", TArray ["pkg-a", "pkg-b"])])
-- > parse "[limits]\nretries = 3\nverbose = true\noffset = -7" == Ok (Toml [("limits.retries", TInt 3), ("limits.verbose", TBool True), ("limits.offset", TInt (0 - 7))])
-- True
-- > parse "# just a comment\n\nname = \"x\""
-- Ok (Toml [("name", TString "x")])
-- > parse "name = \"hello\" # a comment"
-- Ok (Toml [("name", TString "hello")])

-- Parse-error cases.  An unmodelled construct is an `Err`, not a silent
-- drop: a line with no `=`, a bare unquoted word, and an inline table that
-- does not close each fail.

{- > parse "bad line no equals"
   Err "line 1: expected '=' in: bad line no equals"

   > parse "[package]\nname = unterminated"
   Err "line 2: unsupported value for key 'name': unterminated (expected a quoted string, a string array, an integer, or true/false)"

   An integer too large for `Int`, a float and a date each say what they are:

   > parse "n = 4611686018427387904"
   Err "line 1: unsupported value for key 'n': 4611686018427387904 (an integer outside -4611686018427387904 to 4611686018427387903 is not read)"

   > parse "ratio = 0.75"
   Err "line 1: unsupported value for key 'ratio': 0.75 (a float is not read; quote it to carry its text)"

   > parse "at = 2026-03-05T09:08:09Z"
   Err "line 1: unsupported value for key 'at': 2026-03-05T09:08:09Z (a date or a time is not read; quote it to carry its text)"

   > parse "ports = [80, 443]"
   Err "line 1: array for key 'ports' holds an item that is not a quoted string (it starts with '8'); only an array of strings is read"

   An inline table that does not close on its line is rejected loudly rather
   than dropped:

   > parse "[server]\naddr = {host = \"h\","
   Err "line 2: inline table 'addr' is not closed: it ends with '}' on the line it starts (TOML 1.0 allows no newline inside the braces)"

   Trailing garbage after a closed string value is rejected loudly, not
   silently dropped:

   > parse "name = \"abc\" this is garbage"
   Err "line 1: trailing content after value for key 'name': this is garbage"

   A well-formed string on its own line still parses correctly (no
   regression):

   > parse "name = \"abc\""
   Ok (Toml [("name", TString "abc")])

   Trailing garbage after a closed array value is rejected loudly:

   > parse "oracles = [\"x\"] junk"
   Err "line 1: trailing content after value for key 'oracles': junk"

   A missing comma between array items is rejected loudly, not silently
   accepted as two adjacent strings:

   > parse "oracles = [\"x\" \"y\"]"
   Err "line 1: expected ',' or ']' in array, found: '\"'"

   A well-formed array on its own line still parses correctly (no
   regression):

   > parse "oracles = [\"x\", \"y\"]"
   Ok (Toml [("oracles", TArray ["x", "y"])])

   A triple-quoted (multi-line) string is refused by name:

   > parse "name = \"\"\"x\"\"\""
   Err "line 1: unsupported value for key 'name': \"\"\"x\"\"\" (a multi-line string is not read; write it in one basic string, with \\n for each line break)"

   A dotted key is rejected loudly:

   > parse "foo.bar = \"zzz\""
   Err "line 1: dotted key 'foo.bar' is not supported: use table headers instead"

   A well-formed key under a table header still parses correctly (no
   regression):

   > parse "[foo]\nbar = \"zzz\""
   Ok (Toml [("foo.bar", TString "zzz")])

   A quoted key is the key it spells: a basic-quoted key has its escapes
   decoded, a literal-quoted key has none, and a quoted header segment is a
   segment of the table name:

   > parse "\"stdc++\" = \"\"\n'm' = 1\n\"a\\u0062\" = true"
   Ok (Toml [("stdc++", TString ""), ("m", TInt 1), ("ab", TBool True)])

   > parse "[\"target\"]\nprofile = \"x\""
   Ok (Toml [("target.profile", TString "x")])

   A key that is neither bare nor quoted is rejected loudly, not read as the
   text before the `=`:

   > parse "stdc++ = \"\""
   Err "line 1: key 'stdc++' is not a bare key (letters, digits, `_` and `-`): write it in quotes"

   A quoted key holding a dot is one key, not a dotted key, and its flat name
   keeps the quotes so that it is told from a dotted path. A table header
   segment is the same:

   > parse "[deps]\n\"lodash.merge\" = \"^1\""
   Ok (Toml [("deps.\"lodash.merge\"", TString "^1")])

   > parseGetStr "deps.\"lodash.merge\"" "[deps]\n\"lodash.merge\" = \"^1\""
   Some "^1"

   > parse "[deps.\"lodash.merge\"]\nversion = \"^1\""
   Ok (Toml [("deps.\"lodash.merge\".version", TString "^1")])

   The same key under `[deps.lodash]` is another name:

   > parse "[deps.lodash]\nmerge = \"^1\""
   Ok (Toml [("deps.lodash.merge", TString "^1")]) -}

{- | The segments of a qualified key name, as they were written: the inverse
   of the names `parse` gives. A segment written in quotes comes back without
   them, with its escapes decoded, so a key whose name holds a `.` is one
   segment.

   > keySegments "package.name"
   ["package", "name"]

   > keySegments "deps.\"lodash.merge\".version"
   ["deps", "lodash.merge", "version"]

   > keySegments "gate.0.name"
   ["gate", "0", "name"] -}
export
keySegments : String -> List String
-- A key name is no file path, which is what `path.segments` splits.
-- lint-disable-next-line rule-stdlib-reimpl
keySegments name = map unquotedSegment (nameSegments name)

-- A segment as written, from the form `segmentName` gives it.
unquotedSegment : String -> String
unquotedSegment seg
  | startsWith "\"" seg && endsWith "\"" seg && stringLength seg >= 2 =
    unescaped (stringToChars seg) (stringLength seg - 1)
  | otherwise = seg

-- The characters of [arr] from index 1 up to [end], each `\` dropped and the
-- character after it kept.
unescaped : Array Char -> Int -> String
unescaped arr end = go 1 []
  where
    go i acc
      | i >= end = stringFromChars (arrayFromList (reverse acc))
      | arrayGetUnsafe i arr == '\\' && i + 1 < end =
        go (i + 2) (arrayGetUnsafe (i + 1) arr :: acc)
      | otherwise = go (i + 1) (arrayGetUnsafe i arr :: acc)

-- # Accessors

lookupKvs : String -> List (String, TomlValue) -> Option TomlValue
lookupKvs _ [] = None
lookupKvs key ((k, v) :: rest)
  | k == key = Some v
  | otherwise = lookupKvs key rest

-- Private helpers: parse a TOML string and look up one field (used in doctests).
parseGetStr : String -> String -> Option String
parseGetStr field src = match parse src
  Err _ => None
  Ok doc => getString field doc

parseGetArr : String -> String -> Option (List String)
parseGetArr field src = match parse src
  Err _ => None
  Ok doc => getArray field doc

parseGetInt : String -> String -> Option Int
parseGetInt field src = match parse src
  Err _ => None
  Ok doc => getInt field doc

parseGetBool : String -> String -> Option Bool
parseGetBool field src = match parse src
  Err _ => None
  Ok doc => getBool field doc

parseTableCount : String -> String -> Int
parseTableCount name src = match parse src
  Err _ => 0
  Ok doc => tableCount name doc

parseTableEntryStr : String -> Int -> String -> String -> Option String
parseTableEntryStr name i field src = match parse src
  Err _ => None
  Ok doc => do
    e <- tableEntry name i doc
    getString field e

{- | The string at a qualified key, or `None` when the key is absent or
   holds another kind of value.

   > parseGetStr "package.name" "[package]\nname = \"medaka\"\nversion = \"1.0.0\"\nentry = \"main.mdk\""
   Some "medaka"
   > parseGetStr "missing" "[package]\nname = \"x\""
   None -}
export
getString : String -> Toml -> Option String
getString key (Toml kvs) = match lookupKvs key kvs
  Some (TString s) => Some s
  _ => None

-- > parseGetStr "workspace.members" "[workspace]\nmembers = [\"a\"]"
-- None
-- > parseGetStr "server.host" "[package]\nname = \"x\""
-- None

{- | The array of strings at a qualified key, or `None` when the key is
   absent or holds another kind of value.

   > parseGetArr "workspace.members" "[workspace]\nmembers = [\"pkg-a\", \"pkg-b\"]"
   Some ["pkg-a", "pkg-b"]
   > parseGetArr "workspace.members" "[workspace]\nmembers = []"
   Some [] -}
export
getArray : String -> Toml -> Option (List String)
getArray key (Toml kvs) = match lookupKvs key kvs
  Some (TArray xs) => Some xs
  _ => None

-- > parseGetArr "package.name" "[package]\nname = \"x\"\nversion = \"0.1.0\"\nentry = \"main.mdk\""
-- None
-- > parseGetArr "workspace.members" "[package]\nname = \"x\""
-- None

{- | The integer at a qualified key, or `None` when the key is absent or
   holds another kind of value.

   > parseGetInt "limits.retries" "[limits]\nretries = 3"
   Some 3
   > parseGetInt "package.name" "[package]\nname = \"x\""
   None -}
export
getInt : String -> Toml -> Option Int
getInt key (Toml kvs) = match lookupKvs key kvs
  Some (TInt n) => Some n
  _ => None

-- > parseGetInt "limits.offset" "[limits]\noffset = -7" == Some (0 - 7)
-- True

{- | The boolean at a qualified key, or `None` when the key is absent or
   holds another kind of value.

   > parseGetBool "limits.verbose" "[limits]\nverbose = true"
   Some True
   > parseGetBool "limits.retries" "[limits]\nretries = 3"
   None -}
export
getBool : String -> Toml -> Option Bool
getBool key (Toml kvs) = match lookupKvs key kvs
  Some (TBool b) => Some b
  _ => None

-- > parseGetBool "limits.verbose" "[limits]\nverbose = false"
-- Some False

-- # Arrays of tables

-- The 0-based index in a key of the shape `<name>.<idx>.<field>`, or None.
tableIdxOf : String -> String -> Option Int
tableIdxOf prefix key =
  if not (startsWith prefix key) then
    None
  else
    let rest = drop (stringLength prefix) key
    do
      d <- indexOf "." rest
      Int.parse (stringSlice 0 d rest)

-- The largest entry index of `prefix` over all keys, or -1 when there is none.
-- It is an index, not a count, so an index at the top of `Int` is not
-- incremented.
tableLastGo : String -> List (String, TomlValue) -> Int -> Int
tableLastGo _ [] best = best
tableLastGo prefix ((k, _) :: rest) best = match tableIdxOf prefix k
  None => tableLastGo prefix rest best
  Some i => tableLastGo prefix rest (max i best)

{- | The number of `[[name]]` entries in the document.

   > parseTableCount "gate" "[[gate]]\nname = \"a\"\n[[gate]]\nname = \"b\""
   2
   > parseTableCount "gate" "[package]\nname = \"x\""
   0 -}
export
tableCount : String -> Toml -> Int
tableCount name (Toml kvs) =
  let last = tableLastGo (stringConcat [name, "."]) kvs (0 - 1)
  if last == intMaxBound then last else last + 1

-- One scan of `kvs` for entry `i`: the entry's pairs with the prefix removed
-- (reversed) and the largest index seen over all keys, as `tableLastGo` finds
-- it, so an out-of-range `i` is told apart from an entry with no keys.
tableEntryGo : String ->
  String ->
  List (String, TomlValue) ->
  Int ->
  List (String, TomlValue) ->
  (Int, List (String, TomlValue))
tableEntryGo prefix entryPrefix kvs0 best0 acc0 = go kvs0 best0 acc0
  where
    go [] best acc = (best, acc)
    go ((k, v) :: rest) best acc =
      let best2 = match tableIdxOf prefix k
        None => best
        Some j => max j best
      if startsWith entryPrefix k then
        go rest best2 ((drop (stringLength entryPrefix) k, v) :: acc)
      else
        go rest best2 acc

{- | The `i`-th `[[name]]` entry, counting from `0`, as a document of its
   own, or `None` when `i` is out of range.

   The entry's keys are unqualified, so `getString` and its siblings apply
   to it directly.

   Each call reads the whole document. To visit every entry, read them all
   at once with `tableEntries`.

   > parseTableEntryStr "gate" 1 "name" "[[gate]]\nname = \"a\"\n[[gate]]\nname = \"b\""
   Some "b"
   > parseTableEntryStr "gate" 9 "name" "[[gate]]\nname = \"a\""
   None -}
export
tableEntry : String -> Int -> Toml -> Option Toml
tableEntry name i (Toml kvs)
  | i < 0 = None
  | otherwise =
    let entryPrefix = stringConcat [name, ".", intToString i, "."]
    let (last, entry) =
      tableEntryGo (stringConcat [name, "."]) entryPrefix kvs (0 - 1) []
    if i > last then None else Some (Toml (reverse entry))

-- The entry index and unqualified key of `k` when it belongs to an entry of
-- `prefix`, spelled the way `tableEntry` spells it.
entryKeyOf : String -> String -> Option (Int, String)
entryKeyOf prefix k = match tableIdxOf prefix k
  Some i if i >= 0 =>
    let entryPrefix = stringConcat [prefix, intToString i, "."]
    if startsWith entryPrefix k then
      Some (i, drop (stringLength entryPrefix) k)
    else
      None
  _ => None

-- Groups the pairs of `kvs` by entry index, document order within an entry.
-- Folds from the right so each cons lands in front of the later pairs.
groupEntries : String ->
  List (String, TomlValue) ->
  Map Int (List (String, TomlValue))
groupEntries _ [] = Map.empty
groupEntries prefix ((k, v) :: rest) =
  let groups = groupEntries prefix rest
  match entryKeyOf prefix k
    None => groups
    Some (i, key) => insertWith (++) i [(key, v)] groups

-- The most entries `tableEntries` will read. It fills a gap with one empty entry
-- per index below the largest, so an unchecked index would build a list as long
-- as that index.
tableEntryLimit : Int
tableEntryLimit = 100000

{- | Every `[[name]]` entry in the document, in document order.

   Entry `i` is what `tableEntry name i` returns, but the document is read
   once for all of them. The list is empty when there are no entries. The
   result is an `Err` when the largest entry index is 100000 or more, so the
   function reads at most 100000 entries; `medaka run` cannot build a list that
   long. The message names the table and that index.

   > map (map (getString "name")) (tableEntries "gate" (Toml [("gate.0.name", TString "a"), ("gate.1.name", TString "b")]))
   Ok [Some "a", Some "b"]
   > tableEntries "gate" (Toml [("package.name", TString "x")])
   Ok []
   > tableEntries "gate" (Toml [("gate.100000.name", TString "x")])
   Err "too many [[gate]] entries: index 100000 is past the limit of 100000" -}
export
tableEntries : String -> Toml -> Result String (List Toml)
tableEntries name (Toml kvs) =
  let prefix = stringConcat [name, "."]
  let last = tableLastGo prefix kvs (0 - 1)
  let groups = groupEntries prefix kvs
  match last >= tableEntryLimit
    True =>
      Err
        "too many [[\{name}]] entries: index \{last} is past the limit of \{tableEntryLimit}"
    False => Ok (map (i => Toml (optionOr [] (get i groups))) [0..=last])

-- ── Eq and Debug instances ──────────────────────────────────────────────────

{- Structural equality on `TomlValue`.

   > eqTomlValue (TString "a") (TString "a")
   True

   > eqTomlValue (TArray ["a", "b"]) (TArray ["a", "b"])
   True

   Different constructors never compare equal:

   > eqTomlValue (TString "a") (TArray ["a"])
   False -}
eqTomlValue : TomlValue -> TomlValue -> Bool
eqTomlValue (TString a) (TString b) = a == b
eqTomlValue (TArray a) (TArray b) = eqStrLists a b
eqTomlValue (TInt a) (TInt b) = a == b
eqTomlValue (TBool a) (TBool b) = a == b
eqTomlValue _ _ = False

eqStrLists : List String -> List String -> Bool
eqStrLists [] [] = True
eqStrLists (x :: xs) (y :: ys) = x == y && eqStrLists xs ys
eqStrLists _ _ = False

eqKvList : List (String, TomlValue) -> List (String, TomlValue) -> Bool
eqKvList [] [] = True
eqKvList ((k1, v1) :: rest1) ((k2, v2) :: rest2) =
  k1 == k2 && eqTomlValue v1 v2 && eqKvList rest1 rest2
eqKvList _ _ = False

export impl Eq TomlValue where
  eq = eqTomlValue

export impl Eq Toml where
  eq (Toml a) (Toml b) = eqKvList a b

{- Render a `TomlValue` for debugging.

   > debugTomlValue (TString "hi")
   "TString \"hi\""

   > debugTomlValue (TArray ["a", "b"])
   "TArray [\"a\", \"b\"]"

   > debugTomlValue (TInt 42)
   "TInt 42"

   > debugTomlValue (TBool True)
   "TBool True" -}
debugTomlValue : TomlValue -> String
debugTomlValue (TString s) = stringConcat ["TString ", debug s]
debugTomlValue (TArray xs) = stringConcat ["TArray ", debugStrList xs]
debugTomlValue (TInt n) = stringConcat ["TInt ", intToString n]
debugTomlValue (TBool b) =
  stringConcat ["TBool ", if b then "True" else "False"]

debugStrList : List String -> String
debugStrList xs = stringConcat ["[", joinDebugStrs xs, "]"]

joinDebugStrs : List String -> String
joinDebugStrs [] = ""
joinDebugStrs (x :: []) = debug x
joinDebugStrs (x :: xs) = stringConcat [debug x, ", ", joinDebugStrs xs]

debugKvPair : (String, TomlValue) -> String
debugKvPair (k, v) = stringConcat ["(", debug k, ", ", debugTomlValue v, ")"]

debugKvList : List (String, TomlValue) -> String
debugKvList [] = ""
debugKvList (p :: []) = debugKvPair p
debugKvList (p :: ps) = stringConcat [debugKvPair p, ", ", debugKvList ps]

export impl Debug TomlValue where
  debug = debugTomlValue

export impl Debug Toml where
  debug (Toml kvs) = stringConcat ["Toml [", debugKvList kvs, "]"]

-- `Display` is not a TOML renderer.  Emitting a document `parse` could read
-- back is deferred behind #2240 (rebuilding `toml` on `parser`);
-- shipping one here under the `Display` name would be that deferred work
-- wearing a disguise.  What `Display` owes is a stable, legible rendering of
-- the value, in the same `T { … }` shape `Display (Map k v)` and
-- `Display (Set a)` use.  Values keep TOML's own spelling for their scalars
-- (a string is quoted, a bool is `true`/`false`) so that the four variants
-- stay distinguishable: an unquoted `TString "1"` would render exactly like
-- `TInt 1`.  That injectivity is the law under test.

displayTomlValue : TomlValue -> String
displayTomlValue (TString s) = tomlString s
displayTomlValue (TArray xs) = stringConcat ["[", joinTomlStrs xs, "]"]
displayTomlValue (TInt n) = intToString n
displayTomlValue (TBool b) = if b then "true" else "false"

-- A string in TOML's basic-string spelling: `parse` reads it back.
tomlString : String -> String
tomlString s =
  let arr = stringToChars s
  stringConcat [
    "\"",
    stringConcat
      (map (i => tomlEscape (arrayGetUnsafe i arr)) [0..arrayLength arr]),
    "\"",
  ]

tomlEscape : Char -> String
tomlEscape c
  | k == 34 = "\\\""
  | k == 92 = "\\\\"
  | k == 8 = "\\b"
  | k == 9 = "\\t"
  | k == 10 = "\\n"
  | k == 12 = "\\f"
  | k == 13 = "\\r"
  | k < 32 || k == 127 = stringConcat ["\\u", hexPad 4 k]
  | otherwise = charToStr c
  where
    k = charCode c

joinTomlStrs : List String -> String
joinTomlStrs [] = ""
joinTomlStrs (x :: []) = tomlString x
joinTomlStrs (x :: xs) = stringConcat [tomlString x, ", ", joinTomlStrs xs]

displayKvPair : (String, TomlValue) -> String
displayKvPair (k, v) = stringConcat [k, " = ", displayTomlValue v]

displayKvList : List (String, TomlValue) -> String
displayKvList [] = ""
displayKvList (p :: []) = displayKvPair p
displayKvList (p :: ps) = stringConcat [displayKvPair p, ", ", displayKvList ps]

{- | `display` renders a value in TOML's own spelling: a string quoted, a
   boolean as `true` or `false`.

   > display (TString "hi")
   "\"hi\""
   > display (TBool True)
   "true" -}
export impl Display TomlValue where
  display = displayTomlValue

-- > display (TInt 42)
-- "42"
-- > display (TArray ["a", "b"])
-- "[\"a\", \"b\"]"

{- | `display` renders a document as `Toml { key = value, ... }`.

   This is not TOML text; `parse` cannot read it back.

   > display (Toml [("a.b", TInt 1), ("c", TBool False)])
   "Toml { a.b = 1, c = false }"
   > display (Toml [])
   "Toml {}" -}
export impl Display Toml where
  display (Toml []) = "Toml {}"
  display (Toml kvs) = stringConcat ["Toml { ", displayKvList kvs, " }"]

-- ── Property tests ───────────────────────────────────────────────────────────

-- Build a `[package]` document whose `version` is the given (safely-quotable)
-- string.  Used by the round-trip properties below.
mkPackage : String -> String
mkPackage v = stringConcat ["[package]\nname = \"demo\"\nversion = \"", v, "\""]

-- `intToString n` only ever yields characters in `[-0-9]`, none of which are
-- TOML-significant, so embedding it in a quoted value is safe.

prop "a section key round-trips an Int-derived value" (n : Int) =
  parseGetStr "package.version" (mkPackage (intToString n))
    == Some (intToString n)

prop "a sibling key is stable regardless of the varying value" (n : Int) =
  parseGetStr "package.name" (mkPackage (intToString n)) == Some "demo"

prop "parse is deterministic" (n : Int) =
  parse (mkPackage (intToString n)) == parse (mkPackage (intToString n))

-- An unquoted integer round-trips through `TInt` for any Int, sign included.
mkInt : Int -> String
mkInt n = stringConcat ["[limits]\nretries = ", intToString n]

prop "an unquoted integer round-trips as TInt" (n : Int) =
  parseGetInt "limits.retries" (mkInt n) == Some n

-- `[[gate]]` indexing: the i-th entry's `name` is the i-th generated name, so
-- entries never blend into one another however many are present.
mkGates : Int -> String
mkGates k = stringConcat [
  "[[gate]]\nname = \"g",
  intToString k,
  "\"\n[[gate]]\nname = \"h",
  intToString k,
  "\"\n",
]

prop "array-of-tables entries stay separate" (k : Int) =
  parseTableCount "gate" (mkGates k) == 2
    && parseTableEntryStr "gate" 0 "name" (mkGates k)
      == Some ("g" ++ intToString k)
    && parseTableEntryStr "gate" 1 "name" (mkGates k)
      == Some ("h" ++ intToString k)

-- ── Instance laws ───────────────────────────────────────────────────────

-- LAW: `Display TomlValue` is INJECTIVE across the four variants -- a
-- rendering that cannot tell a quoted `TString "1"` from an `TInt 1` is not a
-- rendering of the value.  This is the clause that pins the TOML scalar
-- spelling (quotes, lowercase bools) rather than the prelude's.
prop "Display TomlValue separates the four variants" (n : Int) (b : Bool) =
  let s = intToString n
  let vs = [TString s, TArray [s], TInt n, TBool b]
  allDistinct (map display vs)

allDistinct : List String -> Bool
allDistinct [] = True
allDistinct (x :: rest) = all (x /= _) rest && allDistinct rest

-- LAW: `Display Toml` agrees with `Eq Toml` -- equal documents render
-- identically, and documents differing in any entry render differently, so
-- the text is a faithful stand-in for the value in a test failure.
prop "Display Toml agrees with Eq Toml" (k : String) (n : Int) =
  let a = Toml [(k, TInt n)]
  let b = Toml [(k, TInt n)]
  let c = Toml [(k, TInt (n + 1))]
  let d = Toml [(k ++ "x", TInt n)]
  display a == display b
    && eq a b
    && display a /= display c
    && display a /= display d

-- LAW: every key and every value reaches the output (nothing is silently
-- dropped as the entry list grows).
prop "Display Toml renders every entry" (k : String) (n : Int) =
  let one = display (Toml [(k, TInt n)])
  let two = display (Toml [(k, TInt n), (k ++ "2", TInt n)])
  stringLength two > stringLength one
    && contains (displayTomlValue (TInt n)) two
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "sliceClamped" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "get" false) (mem "has" false) (mem "insertWith" false) (mem "insert" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "startsWith" false) (mem "endsWith" false) (mem "take" false) (mem "drop" false) (mem "indexOf" false) (mem "contains" false) (mem "replaceAll" false) (mem "trimAscii" false) (mem "padLeft" false))))
(DUse false (UseGroup ("char") ((mem "isAlphaNumAscii" false) (mem "isDigit" false))))
(DUse false (UseAlias ("char") "Char"))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("core") ((mem "Display" false))))
(DData Public "TomlValue" () ((variant "TString" (ConPos (TyCon "String"))) (variant "TArray" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "TInt" (ConPos (TyCon "Int"))) (variant "TBool" (ConPos (TyCon "Bool")))) ())
(DData Public "Toml" () ((variant "Toml" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue")))))) ())
(DTypeSig false "stripComment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripComment" ((PVar "s")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stripCommentGo") (EVar "arr")) (ELit (LInt 0))) (EVar "n")) (EVar "NoQuote")) (EVar "False")) (EListLit)))))
(DData Private "QuoteState" () ((variant "NoQuote" (ConPos)) (variant "InBasic" (ConPos)) (variant "InLiteral" (ConPos))) ())
(DTypeSig false "stripCommentGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "QuoteState") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "String"))))))))
(DFunDef false "stripCommentGo" ((PVar "arr") (PVar "i") (PVar "n") (PVar "q") (PVar "esc") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EVar "acc")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stripCommentStep") (EVar "arr")) (EVar "i")) (EVar "n")) (EVar "q")) (EVar "esc")) (EVar "acc")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "stripCommentStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "QuoteState") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyCon "Char") (TyCon "String")))))))))
(DFunDef false "stripCommentStep" ((PVar "arr") (PVar "i") (PVar "n") (PVar "q") (PVar "esc") (PVar "acc") (PVar "c")) (ELetGroup ((lgb "keep" (clause ((PVar "q2") (PVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stripCommentGo") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")) (EVar "q2")) (EVar "e")) (EBinOp "::" (EVar "c") (EVar "acc"))))) (lgb "go" (clause ((PCon "InBasic")) (EIf (EVar "esc") (EApp (EApp (EVar "keep") (EVar "InBasic")) (EVar "False")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EApp (EApp (EVar "keep") (EVar "InBasic")) (EVar "True")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EVar "keep") (EVar "NoQuote")) (EVar "False")) (EIf (EVar "otherwise") (EApp (EApp (EVar "keep") (EVar "InBasic")) (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (clause ((PCon "InLiteral")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (EApp (EApp (EVar "keep") (EVar "NoQuote")) (EVar "False")) (EIf (EVar "otherwise") (EApp (EApp (EVar "keep") (EVar "InLiteral")) (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit))))) (clause ((PCon "NoQuote")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EVar "keep") (EVar "InBasic")) (EVar "False")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (EApp (EApp (EVar "keep") (EVar "InLiteral")) (EVar "False")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "#"))) (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EVar "acc")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "keep") (EVar "NoQuote")) (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "q"))))
(DTypeSig false "commentControl" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Char"))))
(DFunDef false "commentControl" ((PVar "l")) (EIf (EApp (EApp (EVar "Str.any") (EVar "isRawControl")) (EVar "l")) (EApp (EApp (EVar "Str.find") (EVar "isRawControl")) (EApp (EApp (EVar "drop") (EApp (EVar "stringLength") (EApp (EVar "stripComment") (EVar "l")))) (EVar "l"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseQuotedStr" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "parseQuotedStr" ((PVar "key") (PVar "arr") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (ELit (LString "unexpected end of input"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\""))) (EApp (EApp (EApp (EApp (EVar "parseQuotedBody") (EVar "key")) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EListLit)) (EIf (EVar "otherwise") (EApp (EVar "Err") (ELit (LString "expected '\"'"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "parseQuotedBody" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int"))))))))
(DFunDef false "parseQuotedBody" ((PVar "key") (PVar "arr") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (EApp (EVar "unterminatedMsg") (EVar "key"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "bodyChar") (EVar "i")) (EVar "acc")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "bodyChar" (clause ((PVar "i") (PVar "acc") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EVar "Ok") (ETuple (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EVar "acc")))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EApp (EApp (EApp (EApp (EVar "parseEscape") (EVar "key")) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "acc")) (EIf (EApp (EVar "isRawControl") (EVar "c")) (EApp (EVar "Err") (EApp (EApp (EVar "rawControlMsg") (EVar "key")) (EVar "c"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "c") (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "rawControlMsg" (TyFun (TyCon "String") (TyFun (TyCon "Char") (TyCon "String"))))
(DFunDef false "rawControlMsg" ((PVar "key") (PVar "c")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "invalid string for key '")) (EVar "key") (ELit (LString "': raw control character ")) (EApp (EVar "describeChar") (EVar "c")) (ELit (LString " must be escaped")))))
(DTypeSig false "unterminatedMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unterminatedMsg" ((PVar "key")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "invalid string for key '")) (EVar "key") (ELit (LString "': unterminated string (a string must close on the same line; write a newline as \\n)")))))
(DTypeSig false "isRawControl" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isRawControl" ((PVar "c")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "charCode") (EVar "c"))) (DoExpr (EBinOp "||" (EBinOp "&&" (EBinOp "<" (EVar "k") (ELit (LInt 32))) (EBinOp "/=" (EVar "k") (ELit (LInt 9)))) (EBinOp "==" (EVar "k") (ELit (LInt 127)))))))
(DTypeSig false "describeChar" (TyFun (TyCon "Char") (TyCon "String")))
(DFunDef false "describeChar" ((PVar "c")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 127)))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "'")) (EApp (EVar "charToStr") (EVar "c")) (ELit (LString "'")))) (EIf (EVar "otherwise") (EApp (EVar "stringConcat") (EListLit (ELit (LString "U+")) (EApp (EApp (EVar "hexPad") (ELit (LInt 4))) (EApp (EVar "charCode") (EVar "c"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "hexPad" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "hexPad" ((PVar "width") (PVar "n")) (EApp (EApp (EApp (EVar "padLeft") (EVar "width")) (ELit (LChar "0"))) (EApp (EVar "hexDigits") (EVar "n"))))
(DTypeSig false "hexDigits" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "hexDigits" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 16))) (EApp (EVar "hexDigit") (EVar "n")) (EIf (EVar "otherwise") (EApp (EVar "stringConcat") (EListLit (EApp (EVar "hexDigits") (EBinOp "/" (EVar "n") (ELit (LInt 16)))) (EApp (EVar "hexDigit") (EBinOp "%" (EVar "n") (ELit (LInt 16)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "hexDigit" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "hexDigit" ((PVar "d")) (EMatch (EApp (EVar "Char.fromDigit") (EVar "d")) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "charToStr") (EVar "c"))) (arm (PCon "None") () (ELit (LString "?")))))
(DTypeSig false "parseEscape" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int"))))))))
(DFunDef false "parseEscape" ((PVar "key") (PVar "arr") (PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (EApp (EVar "unterminatedMsg") (EVar "key"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (arm (PLit (LChar "u")) () (EApp (EApp (EApp (EApp (EApp (EVar "parseUnicodeEscape") (EVar "key")) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 4))) (EVar "acc"))) (arm (PLit (LChar "U")) () (EApp (EApp (EApp (EApp (EApp (EVar "parseUnicodeEscape") (EVar "key")) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 8))) (EVar "acc"))) (arm (PVar "c") () (EMatch (EApp (EVar "simpleEscape") (EVar "c")) (arm (PCon "Some" (PVar "d")) () (EApp (EApp (EApp (EApp (EVar "parseQuotedBody") (EVar "key")) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "d") (EVar "acc")))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "invalid string for key '")) (EVar "key") (ELit (LString "': unknown escape ")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 127)))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "'\\")) (EApp (EVar "charToStr") (EVar "c")) (ELit (LString "'")))) (EApp (EVar "describeChar") (EVar "c")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "simpleEscape" (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Char"))))
(DFunDef false "simpleEscape" ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "b"))) (EApp (EVar "charFromCode") (ELit (LInt 8))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "t"))) (EApp (EVar "charFromCode") (ELit (LInt 9))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "n"))) (EApp (EVar "charFromCode") (ELit (LInt 10))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "f"))) (EApp (EVar "charFromCode") (ELit (LInt 12))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "r"))) (EApp (EVar "charFromCode") (ELit (LInt 13))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EVar "Some") (ELit (LChar "\""))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EApp (EVar "Some") (ELit (LChar "\\"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))
(DTypeSig false "parseUnicodeEscape" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int")))))))))
(DFunDef false "parseUnicodeEscape" ((PVar "key") (PVar "arr") (PVar "i") (PVar "width") (PVar "acc")) (EMatch (EApp (EApp (EApp (EApp (EVar "hexRun") (EVar "arr")) (EVar "i")) (EVar "width")) (ELit (LInt 0))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "invalid string for key '")) (EVar "key") (ELit (LString "': \\")) (EIf (EBinOp "==" (EVar "width") (ELit (LInt 4))) (ELit (LString "u")) (ELit (LString "U"))) (ELit (LString " needs ")) (EApp (EVar "intToString") (EVar "width")) (ELit (LString " hex digits")))))) (arm (PCon "Some" (PVar "cp")) () (EMatch (EApp (EVar "charFromCode") (EVar "cp")) (arm (PCon "Some" (PVar "d")) () (EApp (EApp (EApp (EApp (EVar "parseQuotedBody") (EVar "key")) (EVar "arr")) (EBinOp "+" (EVar "i") (EVar "width"))) (EBinOp "::" (EVar "d") (EVar "acc")))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "invalid string for key '")) (EVar "key") (ELit (LString "': U+")) (EApp (EApp (EVar "hexPad") (ELit (LInt 4))) (EVar "cp")) (ELit (LString " is not a Unicode scalar value"))))))))))
(DTypeSig false "hexRun" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "hexRun" ((PVar "arr") (PVar "i") (PVar "count") (PVar "acc")) (EIf (EBinOp "==" (EVar "count") (ELit (LInt 0))) (EApp (EVar "Some") (EVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EVar "Char.toDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (arm (PCon "Some" (PVar "d")) () (EApp (EApp (EApp (EApp (EVar "hexRun") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "count") (ELit (LInt 1)))) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 16))) (EVar "d")))) (arm (PCon "None") () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "parseArrayValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))))))
(DFunDef false "parseArrayValue" ((PVar "key") (PVar "arr") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (ELit (LString "unexpected end of input"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "["))) (EApp (EApp (EApp (EApp (EVar "parseArrayItems") (EVar "key")) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EListLit)) (EIf (EVar "otherwise") (EApp (EVar "Err") (ELit (LString "expected '['"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "parseArrayItems" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))))))
(DFunDef false "parseArrayItems" ((PVar "key") (PVar "arr") (PVar "i0") (PVar "acc")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (EApp (EVar "unclosedArrayMsg") (EVar "key"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "]"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "reverse") (EVar "acc")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar " "))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\t"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\""))) (EApp (EApp (EApp (EApp (EVar "parseArrayItemStr") (EVar "key")) (EVar "arr")) (EVar "i")) (EVar "acc")) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "array for key '")) (EVar "key") (ELit (LString "' holds an item that is not a quoted string (it starts with '")) (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (ELit (LString "'); only an array of strings is read"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "parseArrayItemStr" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))))))
(DFunDef false "parseArrayItemStr" ((PVar "key") (PVar "arr") (PVar "i") (PVar "acc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "parseQuotedStr") (EVar "key")) (EVar "arr")) (EVar "i"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "s") (PVar "j")) () (EApp (EApp (EApp (EApp (EVar "parseArraySep") (EVar "key")) (EVar "arr")) (EVar "j")) (EBinOp "::" (EVar "s") (EVar "acc"))))))))
(DTypeSig false "unclosedArrayMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unclosedArrayMsg" ((PVar "key")) (EBinOp "++" (EBinOp "++" (ELit (LString "array for key '")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "' is not closed on its line; an array written over more than one line is not read"))))
(DTypeSig false "parseArraySep" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))))))
(DFunDef false "parseArraySep" ((PVar "key") (PVar "arr") (PVar "i0") (PVar "acc")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (EApp (EVar "unclosedArrayMsg") (EVar "key"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar " "))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\t"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar ","))) (EApp (EApp (EApp (EApp (EVar "parseArrayItems") (EVar "key")) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "acc")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "]"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "reverse") (EVar "acc")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "expected ',' or ']' in array, found: '")) (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (ELit (LString "'"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "skipSpaces" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipSpaces" ((PVar "arr") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar " "))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\t"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "skipWhite" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipWhite" ((PVar "arr") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EApp (EVar "charIsSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "quotedKeyLabel" (TyCon "String"))
(DFunDef false "quotedKeyLabel" () (ELit (LString "(quoted key)")))
(DTypeSig false "isBareKeyChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isBareKeyChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EBinOp "==" (EVar "c") (ELit (LChar "-")))))
(DTypeSig false "readKey" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))))))))
(DFunDef false "readKey" ((PVar "arr") (PVar "n") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Ok") (EVar "None")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (arm (PLit (LChar "\"")) () (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EApp (EApp (EVar "parseQuotedStr") (EVar "quotedKeyLabel")) (EVar "arr")) (EVar "i")))) (arm (PLit (LChar "'")) () (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EApp (EApp (EApp (EVar "parseLiteralKey") (EVar "arr")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EListLit)))) (arm PWild () (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "bareEnd") (EVar "arr")) (EVar "n")) (EVar "i"))) (DoExpr (EIf (EBinOp "==" (EVar "j") (EVar "i")) (EApp (EVar "Ok") (EVar "None")) (EApp (EVar "Ok") (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "charsText") (EVar "arr")) (EVar "i")) (EVar "j")) (EVar "j"))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "charsText" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "charsText" ((PVar "arr") (PVar "lo") (PVar "hi")) (EBinOp "|>" (EBinOp "|>" (EVar "arr") (EApp (EApp (EVar "sliceClamped") (EVar "lo")) (EVar "hi"))) (EVar "stringFromChars")))
(DTypeSig false "bareEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "bareEnd" ((PVar "arr") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EVar "isBareKeyChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "parseLiteralKey" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int"))))))))
(DFunDef false "parseLiteralKey" ((PVar "arr") (PVar "n") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Err") (EApp (EVar "unterminatedMsg") (EVar "quotedKeyLabel"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "literalChar") (EVar "i")) (EVar "acc")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "literalChar" (clause ((PVar "i") (PVar "acc") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EVar "acc")))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EApp (EVar "isRawControl") (EVar "c")) (EApp (EVar "Err") (EApp (EApp (EVar "rawControlMsg") (EVar "quotedKeyLabel")) (EVar "c"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "c") (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeAlias false "Member" () (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "TomlValue"))))
(DTypeSig false "parseKv" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Member")))))
(DFunDef false "parseKv" ((PVar "line")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "line"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "readKey") (EVar "arr")) (EVar "n")) (EApp (EApp (EApp (EVar "skipWhite") (EVar "arr")) (ELit (LInt 0))) (EVar "n"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EApp (EVar "noKey") (EVar "arr")) (EVar "n")) (EApp (EApp (EApp (EVar "skipWhite") (EVar "arr")) (ELit (LInt 0))) (EVar "n")))) (arm (PCon "Ok" (PCon "Some" (PTuple (PVar "key") (PVar "j")))) () (EBlock (DoLet false false (PVar "eq") (EApp (EApp (EApp (EVar "skipWhite") (EVar "arr")) (EVar "j")) (EVar "n"))) (DoExpr (EIf (EBinOp "||" (EBinOp ">=" (EVar "eq") (EVar "n")) (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "eq")) (EVar "arr")) (ELit (LChar "=")))) (EApp (EApp (EApp (EVar "noKey") (EVar "arr")) (EVar "n")) (EVar "eq")) (EApp (EApp (EApp (EApp (EVar "keyedValue") (EVar "arr")) (EVar "n")) (EVar "key")) (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EBinOp "+" (EVar "eq") (ELit (LInt 1)))) (EVar "n")))))))))))
(DTypeSig false "keyedValue" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Member"))))))))
(DFunDef false "keyedValue" ((PVar "arr") (PVar "n") (PVar "key") (PVar "valStart")) (EIf (EBinOp "==" (EVar "key") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "empty key: write a key before '='"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "parseKvValue") (EVar "arr")) (EVar "n")) (EVar "valStart")) (EVar "key")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "segmentName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "segmentName" ((PVar "seg")) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "seg")) (EApp (EApp (EVar "startsWith") (ELit (LString "\""))) (EVar "seg"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"")) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "\""))) (ELit (LString "\\\""))) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "\\"))) (ELit (LString "\\\\"))) (EVar "seg"))) (ELit (LString "\"")))) (EIf (EVar "otherwise") (EVar "seg") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "nameSegments" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "nameSegments" ((PVar "name")) (ELetGroup ((lgb "arr" (clause () (EApp (EVar "stringToChars") (EVar "name")))) (lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "arr")))) (lgb "go" (clause ((PVar "i") (PVar "acc")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "segmentEnd") (EVar "arr")) (EVar "n")) (EVar "i"))) (DoLet false false (PVar "acc2") (EBinOp "::" (EApp (EApp (EApp (EVar "charsText") (EVar "arr")) (EVar "i")) (EVar "j")) (EVar "acc"))) (DoExpr (EIf (EBinOp ">=" (EVar "j") (EVar "n")) (EApp (EVar "reverse") (EVar "acc2")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EVar "acc2")))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EListLit))))
(DTypeSig false "segmentEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "segmentEnd" ((PVar "arr") (PVar "n") (PVar "i")) (ELetGroup ((lgb "plainEnd" (clause ((PVar "j")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "j") (EVar "n")) (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")) (ELit (LChar ".")))) (EApp (EVar "plainEnd") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "j") (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "quotedEnd" (clause ((PVar "j")) (EIf (EBinOp ">=" (EVar "j") (EVar "n")) (EVar "n") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")) (ELit (LChar "\\"))) (EApp (EVar "quotedEnd") (EBinOp "+" (EVar "j") (ELit (LInt 2)))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")) (ELit (LChar "\""))) (EBinOp "+" (EVar "j") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EVar "quotedEnd") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\"")))) (EApp (EVar "quotedEnd") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EVar "plainEnd") (EVar "i")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "noKey" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Member")))))))
(DFunDef false "noKey" ((PVar "arr") (PVar "n") (PVar "at")) (EMatch (EApp (EApp (EApp (EVar "firstEqual") (EVar "arr")) (EVar "n")) (ELit (LInt 0))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "expected '=' in: ")) (EApp (EVar "stringFromChars") (EVar "arr")))))) (arm (PCon "Some" (PVar "e")) () (EBlock (DoLet false false (PVar "text") (EBinOp "|>" (EApp (EApp (EApp (EVar "charsText") (EVar "arr")) (ELit (LInt 0))) (EVar "e")) (EVar "trimAscii"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EVar "at") (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EVar "arr")) (ELit (LChar ".")))) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "dotted key '")) (EVar "text") (ELit (LString "' is not supported: use table headers instead"))))) (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "empty key: write a key before '='"))) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "key '")) (EVar "text") (ELit (LString "' is not a bare key (letters, digits, `_` and `-`): write it in quotes"))))))))))))
(DTypeSig false "firstEqual" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "firstEqual" ((PVar "arr") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "None") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "="))) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "parseKvValue" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Member"))))))))
(DFunDef false "parseKvValue" ((PVar "arr") (PVar "n") (PVar "i") (PVar "key")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "missing value for key: ")) (EVar "key")))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "{"))) (EApp (EApp (EApp (EApp (EVar "parseKvInline") (EVar "arr")) (EVar "n")) (EVar "i")) (EVar "key")) (EIf (EApp (EApp (EApp (EVar "tableArrayAt") (EVar "arr")) (EVar "n")) (EVar "i")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "parseTableArray") (EVar "arr")) (EVar "n")) (EVar "i")) (EApp (EVar "segmentName") (EVar "key")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "members") (PVar "j")) () (EApp (EApp (EVar "map") (ELam (PWild) (EVar "members"))) (EApp (EApp (EApp (EVar "checkLineConsumed") (EVar "arr")) (EVar "j")) (EVar "key"))))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "map") (ELam ((PVar "read")) (EListLit (ETuple (EApp (EVar "segmentName") (EVar "key")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "read"))))))) (EApp (EApp (EApp (EApp (EVar "parseKvPlain") (EVar "arr")) (EVar "n")) (EVar "i")) (EVar "key"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "parseKvPlain" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "TomlValue"))))))))
(DFunDef false "parseKvPlain" ((PVar "arr") (PVar "n") (PVar "i") (PVar "key")) (EIf (EApp (EApp (EVar "tripleQuoteAt") (EVar "arr")) (EVar "i")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "unsupportedMsg") (EVar "key")) (EApp (EApp (EApp (EVar "restOfLine") (EVar "arr")) (EVar "n")) (EVar "i"))) (ELit (LString "a multi-line string is not read; write it in one basic string, with \\n for each line break")))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\""))) (EApp (EApp (EApp (EVar "parseKvStr") (EVar "arr")) (EVar "i")) (EVar "key")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "["))) (EApp (EApp (EApp (EVar "parseKvArr") (EVar "arr")) (EVar "i")) (EVar "key")) (EIf (EVar "otherwise") (EApp (EApp (EVar "parseKvScalar") (EApp (EApp (EApp (EVar "restOfLine") (EVar "arr")) (EVar "n")) (EVar "i"))) (EVar "key")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "parseKvInline" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Member"))))))))
(DFunDef false "parseKvInline" ((PVar "arr") (PVar "n") (PVar "i") (PVar "key")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "parseInlineTable") (EVar "arr")) (EVar "n")) (EVar "i")) (EApp (EVar "segmentName") (EVar "key")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "members") (PVar "j")) () (EApp (EApp (EVar "map") (ELam (PWild) (EVar "members"))) (EApp (EApp (EApp (EVar "checkLineConsumed") (EVar "arr")) (EVar "j")) (EVar "key"))))))))
(DTypeSig false "parseInlineTable" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Int"))))))))
(DFunDef false "parseInlineTable" ((PVar "arr") (PVar "n") (PVar "i") (PVar "name")) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n"))) (DoExpr (EIf (EBinOp ">=" (EVar "start") (EVar "n")) (EApp (EVar "Err") (EApp (EVar "unclosedInlineMsg") (EVar "name"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "start")) (EVar "arr")) (ELit (LChar "}"))) (EApp (EVar "Ok") (ETuple (EListLit (ETuple (EVar "name") (EVar "None"))) (EBinOp "+" (EVar "start") (ELit (LInt 1))))) (EApp (EApp (EVar "map") (ELam ((PVar "read")) (ETuple (EBinOp "::" (ETuple (EVar "name") (EVar "None")) (EApp (EVar "fst") (EVar "read"))) (EApp (EVar "snd") (EVar "read"))))) (EApp (EApp (EApp (EApp (EApp (EVar "inlineMembers") (EVar "arr")) (EVar "n")) (EVar "start")) (EVar "name")) (EListLit))))))))
(DTypeSig false "tableArrayAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "tableArrayAt" ((PVar "arr") (PVar "n") (PVar "i")) (EBinOp "&&" (EApp (EApp (EApp (EVar "isCharAt") (ELit (LChar "["))) (EVar "arr")) (EVar "i")) (EApp (EApp (EApp (EVar "isCharAt") (ELit (LChar "{"))) (EVar "arr")) (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")))))
(DTypeSig false "parseTableArray" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Int"))))))))
(DFunDef false "parseTableArray" ((PVar "arr") (PVar "n") (PVar "i") (PVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "read")) (ETuple (EBinOp "::" (ETuple (EVar "name") (EVar "None")) (EApp (EVar "fst") (EVar "read"))) (EApp (EVar "snd") (EVar "read"))))) (EApp (EApp (EApp (EApp (EVar "arrayTables") (EVar "arr")) (EVar "n")) (EVar "name")) (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")))))
(DTypeSig false "arrayTables" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Int"))))))))
(DFunDef false "arrayTables" ((PVar "arr") (PVar "n") (PVar "name") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k") (PVar "groups")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Err") (EApp (EVar "unclosedArrayMsg") (EVar "name"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "]"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "flat") (EApp (EVar "reverse") (EVar "groups"))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "{"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "parseInlineTable") (EVar "arr")) (EVar "n")) (EVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString ""))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "members") (PVar "j")) () (EApp (EApp (EApp (EVar "afterTable") (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EVar "j")) (EVar "n"))) (EVar "k")) (EBinOp "::" (EVar "members") (EVar "groups"))))))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "array for key '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' holds inline tables and an item that is none (it starts with '"))) (EApp (EVar "$core.display") (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))))) (ELit (LString "')")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (lgb "afterTable" (clause ((PVar "i") (PVar "k") (PVar "groups")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Err") (EApp (EVar "unclosedArrayMsg") (EVar "name"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar ","))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n"))) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "groups")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "]"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "flat") (EApp (EVar "reverse") (EVar "groups"))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "expected ',' or ']' in array, found: '")) (EApp (EVar "$core.display") (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))))) (ELit (LString "'")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EApp (EVar "go") (EVar "start")) (ELit (LInt 0))) (EListLit))))
(DTypeSig false "unclosedInlineMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unclosedInlineMsg" ((PVar "name")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "inline table '")) (EVar "name") (ELit (LString "' is not closed: it ends with '}' on the line it starts (TOML 1.0 allows no newline inside the braces)")))))
(DTypeSig false "inlineMembers" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Member"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Int")))))))))
(DFunDef false "inlineMembers" ((PVar "arr") (PVar "n") (PVar "i") (PVar "name") (PVar "groups")) (EMatch (EApp (EApp (EApp (EVar "readKey") (EVar "arr")) (EVar "n")) (EVar "i")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "noMemberKey") (EVar "arr")) (EVar "n")) (EVar "i")) (EVar "name")))) (arm (PCon "Ok" (PCon "Some" (PTuple (PVar "seg") (PVar "j")))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlineMember") (EVar "arr")) (EVar "n")) (EVar "seg")) (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EVar "j")) (EVar "n"))) (EVar "name")) (EVar "groups")))))
(DTypeSig false "noMemberKey" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "noMemberKey" ((PVar "arr") (PVar "n") (PVar "i") (PVar "name")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "unclosedInlineMsg") (EVar "name")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "="))) (ELit (LString "empty key: write a key before '='")) (EIf (EVar "otherwise") (EApp (EVar "stringConcat") (EListLit (ELit (LString "expected a key in the inline table '")) (EVar "name") (ELit (LString "', found: '")) (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (ELit (LString "'")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "inlineMember" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Member"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Int"))))))))))
(DFunDef false "inlineMember" ((PVar "arr") (PVar "n") (PVar "seg") (PVar "at") (PVar "name") (PVar "groups")) (EIf (EBinOp "==" (EVar "seg") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "empty key: write a key before '='"))) (EIf (EBinOp ">=" (EVar "at") (EVar "n")) (EApp (EVar "Err") (EApp (EVar "unclosedInlineMsg") (EVar "name"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EVar "arr")) (ELit (LChar "."))) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "key '")) (EVar "seg") (ELit (LString "' in the inline table '")) (EVar "name") (ELit (LString "' is followed by '.': a dotted key is not supported, nest a table instead"))))) (EIf (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EVar "arr")) (ELit (LChar "="))) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "expected '=' after key '")) (EVar "seg") (ELit (LString "' in the inline table '")) (EVar "name") (ELit (LString "'"))))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlineValue") (EVar "arr")) (EVar "n")) (EApp (EApp (EVar "qualifyKey") (EVar "name")) (EApp (EVar "segmentName") (EVar "seg")))) (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EVar "n"))) (EVar "name")) (EVar "groups")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "inlineValue" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Member"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Int"))))))))))
(DFunDef false "inlineValue" ((PVar "arr") (PVar "n") (PVar "member") (PVar "i") (PVar "name") (PVar "groups")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Err") (EApp (EVar "unclosedInlineMsg") (EVar "name"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "{"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "parseInlineTable") (EVar "arr")) (EVar "n")) (EVar "i")) (EVar "member"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "members") (PVar "j")) () (EApp (EApp (EApp (EApp (EApp (EVar "inlineAfter") (EVar "arr")) (EVar "n")) (EVar "j")) (EVar "name")) (EBinOp "::" (EVar "members") (EVar "groups"))))))) (EIf (EApp (EApp (EApp (EVar "tableArrayAt") (EVar "arr")) (EVar "n")) (EVar "i")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "parseTableArray") (EVar "arr")) (EVar "n")) (EVar "i")) (EVar "member"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "members") (PVar "j")) () (EApp (EApp (EApp (EApp (EApp (EVar "inlineAfter") (EVar "arr")) (EVar "n")) (EVar "j")) (EVar "name")) (EBinOp "::" (EVar "members") (EVar "groups"))))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\""))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "parseQuotedStr") (EVar "member")) (EVar "arr")) (EVar "i"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "s") (PVar "j")) () (EApp (EApp (EApp (EApp (EApp (EVar "inlineAfter") (EVar "arr")) (EVar "n")) (EVar "j")) (EVar "name")) (EBinOp "::" (EListLit (ETuple (EVar "member") (EApp (EVar "Some") (EApp (EVar "TString") (EVar "s"))))) (EVar "groups"))))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "["))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "parseArrayValue") (EVar "member")) (EVar "arr")) (EVar "i"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "xs") (PVar "j")) () (EApp (EApp (EApp (EApp (EApp (EVar "inlineAfter") (EVar "arr")) (EVar "n")) (EVar "j")) (EVar "name")) (EBinOp "::" (EListLit (ETuple (EVar "member") (EApp (EVar "Some") (EApp (EVar "TArray") (EVar "xs"))))) (EVar "groups"))))))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlineScalar") (EVar "arr")) (EVar "n")) (EVar "member")) (EVar "i")) (EVar "name")) (EVar "groups")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "inlineScalar" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Member"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Int"))))))))))
(DFunDef false "inlineScalar" ((PVar "arr") (PVar "n") (PVar "member") (PVar "i") (PVar "name") (PVar "groups")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "valueEnd") (EVar "arr")) (EVar "n")) (EVar "i"))) (DoExpr (EIf (EBinOp "==" (EVar "j") (EVar "i")) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "missing value for key: ")) (EVar "member")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseKvScalar") (EApp (EApp (EApp (EVar "charsText") (EVar "arr")) (EVar "i")) (EVar "j"))) (EVar "member"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "v")) () (EApp (EApp (EApp (EApp (EApp (EVar "inlineAfter") (EVar "arr")) (EVar "n")) (EVar "j")) (EVar "name")) (EBinOp "::" (EListLit (ETuple (EVar "member") (EApp (EVar "Some") (EVar "v")))) (EVar "groups")))))))))))
(DTypeSig false "valueEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "valueEnd" ((PVar "arr") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EApp (EVar "endsValue") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EVar "i") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "endsValue" (clause ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "c") (ELit (LChar "\t")))) (EBinOp "==" (EVar "c") (ELit (LChar ",")))) (EBinOp "==" (EVar "c") (ELit (LChar "}"))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "inlineAfter" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Member"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Int")))))))))
(DFunDef false "inlineAfter" ((PVar "arr") (PVar "n") (PVar "j") (PVar "name") (PVar "groups")) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EVar "j")) (EVar "n"))) (DoExpr (EIf (EBinOp ">=" (EVar "k") (EVar "n")) (EApp (EVar "Err") (EApp (EVar "unclosedInlineMsg") (EVar "name"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr")) (ELit (LChar "}"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "flat") (EApp (EVar "reverse") (EVar "groups"))) (EBinOp "+" (EVar "k") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr")) (ELit (LChar ","))) (EApp (EApp (EApp (EApp (EApp (EVar "inlineNext") (EVar "arr")) (EVar "n")) (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "n"))) (EVar "name")) (EVar "groups")) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "expected ',' or '}' in the inline table '")) (EVar "name") (ELit (LString "', found: '")) (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr"))) (ELit (LString "'")))))))))))
(DTypeSig false "inlineNext" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Member"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Int")))))))))
(DFunDef false "inlineNext" ((PVar "arr") (PVar "n") (PVar "i") (PVar "name") (PVar "groups")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Err") (EApp (EVar "unclosedInlineMsg") (EVar "name"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "}"))) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "inline table '")) (EVar "name") (ELit (LString "' ends with a comma: TOML 1.0 allows no ',' before '}'"))))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "inlineMembers") (EVar "arr")) (EVar "n")) (EVar "i")) (EVar "name")) (EVar "groups")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "checkLineConsumed" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "checkLineConsumed" ((PVar "arr") (PVar "j") (PVar "key")) (EBlock (DoLet false false (PVar "trailing") (EApp (EApp (EApp (EVar "restOfLine") (EVar "arr")) (EApp (EVar "arrayLength") (EVar "arr"))) (EVar "j"))) (DoExpr (EIf (EBinOp "==" (EVar "trailing") (ELit (LString ""))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "trailing content after value for key '")) (EVar "key") (ELit (LString "': ")) (EVar "trailing"))))))))
(DTypeSig false "parseKvStr" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "TomlValue")))))))
(DFunDef false "parseKvStr" ((PVar "arr") (PVar "i") (PVar "key")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "parseQuotedStr") (EVar "key")) (EVar "arr")) (EVar "i"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "s") (PVar "j")) () (EApp (EApp (EVar "map") (ELam (PWild) (ETuple (EVar "key") (EApp (EVar "TString") (EVar "s"))))) (EApp (EApp (EApp (EVar "checkLineConsumed") (EVar "arr")) (EVar "j")) (EVar "key"))))))))
(DTypeSig false "parseKvArr" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "TomlValue")))))))
(DFunDef false "parseKvArr" ((PVar "arr") (PVar "i") (PVar "key")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "parseArrayValue") (EVar "key")) (EVar "arr")) (EVar "i"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "xs") (PVar "j")) () (EApp (EApp (EVar "map") (ELam (PWild) (ETuple (EVar "key") (EApp (EVar "TArray") (EVar "xs"))))) (EApp (EApp (EApp (EVar "checkLineConsumed") (EVar "arr")) (EVar "j")) (EVar "key"))))))))
(DTypeSig false "tripleQuoteAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "tripleQuoteAt" ((PVar "arr") (PVar "i")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EApp (EVar "isCharAt") (ELit (LChar "\""))) (EVar "arr")) (EVar "i")) (EApp (EApp (EApp (EVar "isCharAt") (ELit (LChar "\""))) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "isCharAt") (ELit (LChar "\""))) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 2))))))
(DTypeSig false "unsupportedMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "unsupportedMsg" ((PVar "key") (PVar "tok") (PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unsupported value for key '")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EVar "tok"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")"))))
(DTypeSig false "restOfLine" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "restOfLine" ((PVar "arr") (PVar "n") (PVar "i")) (EBinOp "|>" (EApp (EApp (EApp (EVar "charsText") (EVar "arr")) (EVar "i")) (EVar "n")) (EVar "trimAscii")))
(DTypeSig false "parseKvScalar" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "TomlValue"))))))
(DFunDef false "parseKvScalar" ((PVar "tok") (PVar "key")) (EIf (EBinOp "==" (EVar "tok") (ELit (LString "true"))) (EApp (EVar "Ok") (ETuple (EVar "key") (EApp (EVar "TBool") (EVar "True")))) (EIf (EBinOp "==" (EVar "tok") (ELit (LString "false"))) (EApp (EVar "Ok") (ETuple (EVar "key") (EApp (EVar "TBool") (EVar "False")))) (EIf (EApp (EVar "hasLeadingZero") (EVar "tok")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "unsupportedMsg") (EVar "key")) (EVar "tok")) (EApp (EVar "unreadForm") (EVar "tok")))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "Int.parse") (EVar "tok")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (ETuple (EVar "key") (EApp (EVar "TInt") (EVar "n"))))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "unsupportedMsg") (EVar "key")) (EVar "tok")) (EApp (EVar "unreadForm") (EVar "tok")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "hasLeadingZero" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasLeadingZero" ((PVar "tok")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EApp (EVar "withoutSign") (EVar "tok")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EApp (EVar "isCharAt") (ELit (LChar "0"))) (EVar "chars")) (ELit (LInt 0))) (EApp (EApp (EVar "digitAt") (EVar "chars")) (ELit (LInt 1)))) (EApp (EApp (EVar "all") (EVar "isDigit")) (EVar "chars"))))))
(DTypeSig false "withoutSign" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "withoutSign" ((PVar "tok")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "+"))) (EVar "tok")) (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "tok"))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "tok")) (EVar "tok")))
(DTypeSig false "unreadForm" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unreadForm" ((PVar "tok")) (EBlock (DoLet false false (PVar "body") (EApp (EVar "withoutSign") (EVar "tok"))) (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "body"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "'"))) (EVar "tok")) (ELit (LString "a literal string is not read; write it in double quotes, escaping each \\ and \"")) (EIf (EApp (EVar "hasLeadingZero") (EVar "tok")) (ELit (LString "an integer has no leading zeros in TOML; quote it to carry its text")) (EIf (EBinOp "&&" (EApp (EApp (EVar "digitAt") (EVar "chars")) (ELit (LInt 0))) (EApp (EApp (EVar "all") (EVar "isDigit")) (EVar "chars"))) (ELit (LString "an integer outside -4611686018427387904 to 4611686018427387903 is not read")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "0x"))) (EVar "body")) (EApp (EApp (EVar "startsWith") (ELit (LString "0o"))) (EVar "body"))) (EApp (EApp (EVar "startsWith") (ELit (LString "0b"))) (EVar "body"))) (ELit (LString "a hexadecimal, octal or binary integer is not read; write it in decimal")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "digitAt") (EVar "chars")) (ELit (LInt 0))) (EApp (EApp (EVar "all") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "isDigit") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))) (EVar "chars"))) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "_"))))) (EVar "chars"))) (ELit (LString "an integer with `_` between its digits is not read; write it without the `_`")) (EIf (EApp (EVar "dateShaped") (EVar "chars")) (ELit (LString "a date or a time is not read; quote it to carry its text")) (EIf (EApp (EApp (EVar "floatShaped") (EVar "body")) (EVar "chars")) (ELit (LString "a float is not read; quote it to carry its text")) (ELit (LString "expected a quoted string, a string array, an integer, or true/false"))))))))))))
(DTypeSig false "digitAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "digitAt" ((PVar "arr") (PVar "i")) (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))))
(DTypeSig false "isCharAt" (TyFun (TyCon "Char") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "isCharAt" ((PVar "c") (PVar "arr") (PVar "i")) (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (EVar "c"))))
(DTypeSig false "dateShaped" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Bool")))
(DFunDef false "dateShaped" ((PVar "arr")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "digitAt") (EVar "arr")) (ELit (LInt 0))) (EApp (EApp (EVar "digitAt") (EVar "arr")) (ELit (LInt 1)))) (EBinOp "||" (EApp (EApp (EApp (EVar "isCharAt") (ELit (LChar ":"))) (EVar "arr")) (ELit (LInt 2))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "digitAt") (EVar "arr")) (ELit (LInt 2))) (EApp (EApp (EVar "digitAt") (EVar "arr")) (ELit (LInt 3)))) (EApp (EApp (EApp (EVar "isCharAt") (ELit (LChar "-"))) (EVar "arr")) (ELit (LInt 4)))))))
(DTypeSig false "floatShaped" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Bool"))))
(DFunDef false "floatShaped" ((PVar "body") (PVar "arr")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "body") (ELit (LString "inf"))) (EBinOp "==" (EVar "body") (ELit (LString "nan")))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "digitAt") (EVar "arr")) (ELit (LInt 0))) (EApp (EApp (EVar "all") (EVar "isFloatChar")) (EVar "arr"))) (EApp (EVar "not") (EApp (EApp (EVar "all") (EVar "isDigit")) (EVar "arr"))))))
(DTypeSig false "isFloatChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isFloatChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isDigit") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar ".")))) (EBinOp "==" (EVar "c") (ELit (LChar "e")))) (EBinOp "==" (EVar "c") (ELit (LChar "E")))) (EBinOp "==" (EVar "c") (ELit (LChar "+")))) (EBinOp "==" (EVar "c") (ELit (LChar "-")))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))
(DData Private "Header" () ((variant "HTable" (ConPos (TyCon "Int") (TyCon "String"))) (variant "HArrayTable" (ConPos (TyCon "Int") (TyCon "String")))) ())
(DTypeAlias false "Entry" () (TyTuple (TyCon "Int") (TyCon "String") (TyApp (TyCon "Option") (TyCon "TomlValue"))))
(DTypeSig false "bracketed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "bracketed" ((PVar "open") (PVar "close") (PVar "s")) (EIf (EBinOp "<=" (EApp (EVar "stringLength") (EVar "s")) (EBinOp "+" (EApp (EVar "stringLength") (EVar "open")) (EApp (EVar "stringLength") (EVar "close")))) (EVar "None") (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "open")) (EVar "s")) (EApp (EApp (EVar "endsWith") (EVar "close")) (EVar "s"))) (EApp (EVar "Some") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "s") (EApp (EVar "take") (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (EApp (EVar "stringLength") (EVar "close"))))) (EApp (EVar "drop") (EApp (EVar "stringLength") (EVar "open")))) (EVar "trimAscii"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "parseHeader" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Header"))))))
(DFunDef false "parseHeader" ((PVar "ln") (PVar "s")) (EMatch (EApp (EApp (EApp (EVar "bracketed") (ELit (LString "[["))) (ELit (LString "]]"))) (EVar "s")) (arm (PCon "Some" (PVar "name")) () (EApp (EVar "Some") (EApp (EApp (EVar "map") (EApp (EVar "HArrayTable") (EVar "ln"))) (EApp (EVar "tableName") (EVar "name"))))) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "HTable") (EVar "ln"))) (EApp (EVar "tableName") (EVar "name"))))) (EApp (EApp (EApp (EVar "bracketed") (ELit (LString "["))) (ELit (LString "]"))) (EVar "s"))))))
(DTypeSig false "tableName" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "tableName" ((PVar "text")) (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EApp (EVar "Ok") (ELit (LString ""))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "tableSegments") (EApp (EVar "stringToChars") (EVar "text"))) (EVar "text")) (ELit (LInt 0))) (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "tableSegments" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "tableSegments" ((PVar "arr") (PVar "text") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "arr")))) (lgb "go" (clause ((PVar "i") (PVar "acc")) (EMatch (EApp (EApp (EApp (EVar "readKey") (EVar "arr")) (EVar "n")) (EApp (EApp (EApp (EVar "skipWhite") (EVar "arr")) (EVar "i")) (EVar "n"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Err") (EApp (EVar "badTableName") (EVar "text")))) (arm (PCon "Ok" (PCon "Some" (PTuple (PVar "seg") (PVar "j")))) () (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "skipWhite") (EVar "arr")) (EVar "j")) (EVar "n"))) (DoExpr (EIf (EBinOp "==" (EVar "seg") (ELit (LString ""))) (EApp (EVar "Err") (EApp (EVar "badTableName") (EVar "text"))) (EIf (EBinOp ">=" (EVar "next") (EVar "n")) (EApp (EVar "Ok") (EApp (EVar "stringConcat") (EApp (EVar "reverse") (EBinOp "::" (EApp (EVar "segmentName") (EVar "seg")) (EVar "acc"))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "next")) (EVar "arr")) (ELit (LChar "."))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "next") (ELit (LInt 1)))) (EBinOp "::" (ELit (LString ".")) (EBinOp "::" (EApp (EVar "segmentName") (EVar "seg")) (EVar "acc")))) (EApp (EVar "Err") (EApp (EVar "badTableName") (EVar "text"))))))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "badTableName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "badTableName" ((PVar "text")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "table name '")) (EVar "text") (ELit (LString "' is not a TOML table name: each segment is a bare key (letters, digits, `_` and `-`) or a quoted one, and none is empty")))))
(DTypeSig false "qualifyKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "qualifyKey" ((PVar "section") (PVar "key")) (EIf (EBinOp "==" (EVar "section") (ELit (LString ""))) (EVar "key") (EIf (EVar "otherwise") (EApp (EVar "stringConcat") (EListLit (EVar "section") (ELit (LString ".")) (EVar "key"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inLastElement" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyCon "String"))))
(DFunDef false "inLastElement" ((PVar "name") (PVar "counts")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "before")) (EVar "before")) (clause ((PList (PVar "own")) (PVar "before")) (EApp (EApp (EVar "qualifyKey") (EVar "before")) (EVar "own"))) (clause ((PCons (PVar "segment") (PVar "rest")) (PVar "before")) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "qualifyKey") (EVar "before")) (EVar "segment"))) (DoLet false false (PVar "seen") (EApp (EApp (EVar "seenCount") (EVar "here")) (EVar "counts"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EIf (EBinOp ">" (EVar "seen") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "here"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EBinOp "-" (EVar "seen") (ELit (LInt 1))))) (ELit (LString ""))) (EVar "here")))))))) (EApp (EApp (EVar "go") (EApp (EVar "nameSegments") (EVar "name"))) (ELit (LString "")))))
(DTypeSig false "seenCount" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "seenCount" ((PVar "name") (PVar "counts")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "get") (EVar "name")) (EVar "counts"))))
(DTypeSig false "bumpCount" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "bumpCount" ((PVar "name") (PVar "counts")) (EApp (EApp (EApp (EApp (EVar "insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "name")) (ELit (LInt 1))) (EVar "counts")))
(DTypeSig false "atLine" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "atLine" ((PVar "n") (PVar "msg")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))
(DTypeSig false "parseLinesAcc" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Header")) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Header")) (TyApp (TyCon "List") (TyCon "Entry")))))))))))
(DFunDef false "parseLinesAcc" (PWild (PList) PWild PWild (PVar "headers") (PVar "acc")) (EApp (EVar "Ok") (ETuple (EApp (EVar "reverse") (EVar "headers")) (EApp (EVar "reverse") (EVar "acc")))))
(DFunDef false "parseLinesAcc" ((PVar "ln") (PCons (PVar "l") PWild) PWild PWild PWild PWild) (EMatch (EApp (EVar "commentControl") (EVar "l")) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "Err") (EApp (EApp (EVar "atLine") (EVar "ln")) (EBinOp "++" (EBinOp "++" (ELit (LString "raw control character ")) (EApp (EVar "$core.display") (EApp (EVar "describeChar") (EVar "c")))) (ELit (LString " in a comment is not allowed in TOML")))))) (arm (PVar "$guard$miss") () (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "parseLinesAcc" ((PVar "ln") (PCons (PVar "l") (PVar "ls")) (PVar "section") (PVar "counts") (PVar "headers") (PVar "acc")) (EBlock (DoLet false false (PVar "trimmed") (EApp (EVar "trimAscii") (EApp (EVar "stripComment") (EVar "l")))) (DoExpr (EIf (EBinOp "==" (EVar "trimmed") (ELit (LString ""))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseLinesAcc") (EBinOp "+" (EVar "ln") (ELit (LInt 1)))) (EVar "ls")) (EVar "section")) (EVar "counts")) (EVar "headers")) (EVar "acc")) (EMatch (EApp (EApp (EVar "parseHeader") (EVar "ln")) (EVar "trimmed")) (arm (PCon "Some" (PCon "Err" (PVar "e"))) () (EApp (EVar "Err") (EApp (EApp (EVar "atLine") (EVar "ln")) (EVar "e")))) (arm (PCon "Some" (PCon "Ok" (PCon "HTable" PWild (PVar "written")))) () (EBlock (DoLet false false (PVar "hdr") (EApp (EApp (EVar "inLastElement") (EVar "written")) (EVar "counts"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseLinesAcc") (EBinOp "+" (EVar "ln") (ELit (LInt 1)))) (EVar "ls")) (EVar "hdr")) (EVar "counts")) (EBinOp "::" (EApp (EApp (EVar "HTable") (EVar "ln")) (EVar "hdr")) (EVar "headers"))) (EVar "acc"))))) (arm (PCon "Some" (PCon "Ok" (PCon "HArrayTable" PWild (PVar "written")))) () (EBlock (DoLet false false (PVar "hdr") (EApp (EApp (EVar "inLastElement") (EVar "written")) (EVar "counts"))) (DoLet false false (PVar "idx") (EApp (EApp (EVar "seenCount") (EVar "hdr")) (EVar "counts"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseLinesAcc") (EBinOp "+" (EVar "ln") (ELit (LInt 1)))) (EVar "ls")) (EApp (EVar "stringConcat") (EListLit (EVar "hdr") (ELit (LString ".")) (EApp (EVar "intToString") (EVar "idx"))))) (EApp (EApp (EVar "bumpCount") (EVar "hdr")) (EVar "counts"))) (EBinOp "::" (EApp (EApp (EVar "HArrayTable") (EVar "ln")) (EVar "hdr")) (EVar "headers"))) (EVar "acc"))))) (arm (PCon "None") () (EMatch (EApp (EVar "parseKv") (EVar "trimmed")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "atLine") (EVar "ln")) (EVar "e")))) (arm (PCon "Ok" (PVar "members")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseLinesAcc") (EBinOp "+" (EVar "ln") (ELit (LInt 1)))) (EVar "ls")) (EVar "section")) (EVar "counts")) (EVar "headers")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "rest") (PVar "member")) (EBinOp "::" (ETuple (EVar "ln") (EApp (EApp (EVar "qualifyKey") (EVar "section")) (EApp (EVar "fst") (EVar "member"))) (EApp (EVar "snd") (EVar "member"))) (EVar "rest")))) (EVar "acc")) (EVar "members")))))))))))
(DTypeSig false "repeatReason" (TyFun (TyApp (TyCon "List") (TyCon "Header")) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "repeatReason" ((PVar "headers") (PVar "entries")) (EApp (EApp (EVar "orElseWith") (EApp (EApp (EVar "orElseWith") (EApp (EApp (EApp (EApp (EVar "repeatedTable") (EVar "headers")) (EVar "Map.empty")) (EVar "Map.empty")) (EVar "Map.empty"))) (ELam (PWild) (EApp (EApp (EVar "firstRepeat") (EVar "entries")) (EVar "Map.empty"))))) (ELam (PWild) (EApp (EApp (EVar "keyAsTable") (EVar "headers")) (EApp (EApp (EVar "keyLines") (EVar "entries")) (EVar "Map.empty"))))))
(DTypeSig false "keyLines" (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "keyLines" ((PList) (PVar "seen")) (EVar "seen"))
(DFunDef false "keyLines" ((PCons (PTuple (PVar "ln") (PVar "name") PWild) (PVar "rest")) (PVar "seen")) (EApp (EApp (EVar "keyLines") (EVar "rest")) (EApp (EApp (EApp (EVar "insert") (EVar "name")) (EVar "ln")) (EVar "seen"))))
(DTypeSig false "keyAsTable" (TyFun (TyApp (TyCon "List") (TyCon "Header")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "keyAsTable" ((PList) PWild) (EVar "None"))
(DFunDef false "keyAsTable" ((PCons (PVar "header") (PVar "rest")) (PVar "keys")) (EBlock (DoLet false false (PTuple (PVar "ln") (PVar "table")) (EApp (EVar "headerAt") (EVar "header"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "keyOnPath") (EApp (EVar "nameSegments") (EVar "table"))) (ELit (LString ""))) (EVar "keys")) (arm (PCon "Some" (PTuple (PVar "key") (PVar "first"))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "keyAndTable") (EVar "key")) (EVar "table")) (EVar "first")) (EVar "ln")))) (arm (PCon "None") () (EApp (EApp (EVar "keyAsTable") (EVar "rest")) (EVar "keys")))))))
(DTypeSig false "headerAt" (TyFun (TyCon "Header") (TyTuple (TyCon "Int") (TyCon "String"))))
(DFunDef false "headerAt" ((PCon "HTable" (PVar "ln") (PVar "name"))) (ETuple (EVar "ln") (EVar "name")))
(DFunDef false "headerAt" ((PCon "HArrayTable" (PVar "ln") (PVar "name"))) (ETuple (EVar "ln") (EVar "name")))
(DTypeSig false "keyOnPath" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "keyOnPath" ((PList) PWild PWild) (EVar "None"))
(DFunDef false "keyOnPath" ((PCons (PVar "segment") (PVar "rest")) (PVar "before") (PVar "keys")) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "qualifyKey") (EVar "before")) (EVar "segment"))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "here")) (EVar "keys")) (arm (PCon "Some" (PVar "first")) () (EApp (EVar "Some") (ETuple (EVar "here") (EVar "first")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "keyOnPath") (EVar "rest")) (EVar "here")) (EVar "keys")))))))
(DTypeSig false "firstRepeat" (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "firstRepeat" ((PList) PWild) (EVar "None"))
(DFunDef false "firstRepeat" ((PCons (PTuple (PVar "ln") (PVar "name") PWild) (PVar "rest")) (PVar "seen")) (EMatch (EApp (EApp (EVar "get") (EVar "name")) (EVar "seen")) (arm (PCon "Some" (PVar "first")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "keyTwice") (EVar "name")) (EVar "ln")) (EVar "first")))) (arm (PCon "None") () (EApp (EApp (EVar "firstRepeat") (EVar "rest")) (EApp (EApp (EApp (EVar "insert") (EVar "name")) (EVar "ln")) (EVar "seen"))))))
(DTypeSig false "repeatedTable" (TyFun (TyApp (TyCon "List") (TyCon "Header")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "repeatedTable" ((PList) PWild PWild PWild) (EVar "None"))
(DFunDef false "repeatedTable" ((PCons (PCon "HTable" PWild (PLit (LString ""))) (PVar "rest")) (PVar "tables") (PVar "arrays") (PVar "holders")) (EApp (EApp (EApp (EApp (EVar "repeatedTable") (EVar "rest")) (EVar "tables")) (EVar "arrays")) (EVar "holders")))
(DFunDef false "repeatedTable" ((PCons (PCon "HTable" (PVar "ln") (PVar "name")) (PVar "rest")) (PVar "tables") (PVar "arrays") (PVar "holders")) (EMatch (EApp (EApp (EVar "get") (EVar "name")) (EVar "arrays")) (arm (PCon "Some" (PVar "first")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "tableAndArray") (EVar "name")) (EVar "ln")) (EVar "first")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "get") (EVar "name")) (EVar "tables")) (arm (PCon "Some" (PVar "first")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "tableTwice") (EVar "name")) (EApp (EApp (EVar "enclosingArray") (EVar "name")) (EVar "arrays"))) (EVar "ln")) (EVar "first")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "repeatedTable") (EVar "rest")) (EApp (EApp (EApp (EVar "insert") (EVar "name")) (EVar "ln")) (EVar "tables"))) (EVar "arrays")) (EApp (EApp (EApp (EVar "withHolders") (EVar "ln")) (EVar "name")) (EVar "holders"))))))))
(DFunDef false "repeatedTable" ((PCons (PCon "HArrayTable" (PVar "ln") (PVar "name")) (PVar "rest")) (PVar "tables") (PVar "arrays") (PVar "holders")) (EIf (EApp (EApp (EVar "has") (EVar "name")) (EVar "arrays")) (EApp (EApp (EApp (EApp (EVar "repeatedTable") (EVar "rest")) (EVar "tables")) (EVar "arrays")) (EVar "holders")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "get") (EVar "name")) (EVar "tables")) (arm (PCon "Some" (PVar "first")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "tableAndArray") (EVar "name")) (EVar "ln")) (EVar "first")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "get") (EVar "name")) (EVar "holders")) (arm (PCon "Some" (PVar "first")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "holderAndArray") (EVar "name")) (EVar "ln")) (EVar "first")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "repeatedTable") (EVar "rest")) (EVar "tables")) (EApp (EApp (EApp (EVar "insert") (EVar "name")) (EVar "ln")) (EVar "arrays"))) (EApp (EApp (EApp (EVar "withHolders") (EVar "ln")) (EVar "name")) (EVar "holders"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "withHolders" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "withHolders" ((PVar "ln") (PVar "name")) (ELetGroup ((lgb "go" (clause ((PList) PWild (PVar "holders")) (EVar "holders")) (clause ((PList PWild) PWild (PVar "holders")) (EVar "holders")) (clause ((PCons (PVar "segment") (PVar "rest")) (PVar "before") (PVar "holders")) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "qualifyKey") (EVar "before")) (EVar "segment"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "here")) (EIf (EApp (EApp (EVar "has") (EVar "here")) (EVar "holders")) (EVar "holders") (EApp (EApp (EApp (EVar "insert") (EVar "here")) (EVar "ln")) (EVar "holders"))))))))) (EApp (EApp (EVar "go") (EApp (EVar "nameSegments") (EVar "name"))) (ELit (LString "")))))
(DTypeSig false "enclosingArray" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "enclosingArray" ((PVar "name") (PVar "arrays")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EVar "None")) (clause ((PList PWild) PWild) (EVar "None")) (clause ((PCons (PVar "segment") (PVar "rest")) (PVar "before")) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "qualifyKey") (EVar "before")) (EVar "segment"))) (DoExpr (EIf (EApp (EApp (EVar "has") (EVar "here")) (EVar "arrays")) (EApp (EVar "Some") (EVar "here")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "here")))))))) (EApp (EApp (EVar "go") (EApp (EVar "nameSegments") (EVar "name"))) (ELit (LString "")))))
(DTypeSig false "keyTwice" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "keyTwice" ((PVar "key") (PVar "ln") (PVar "first")) (EIf (EBinOp "==" (EVar "ln") (EVar "first")) (EApp (EApp (EVar "atLine") (EVar "ln")) (EBinOp "++" (EBinOp "++" (ELit (LString "key '")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "' is defined twice on this line; an inline table defines each member once")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "atLine") (EVar "ln")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "key '")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "' is defined twice (first on line "))) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "); a TOML document defines a key once")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "tableTwice" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "tableTwice" ((PVar "name") (PCon "None") (PVar "ln") (PVar "first")) (EApp (EApp (EVar "atLine") (EVar "ln")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "table '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is opened twice (first on line "))) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString ") (`["))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "]`); a TOML document opens a table once, and an array of tables is written `[["))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "]]`")))))
(DFunDef false "tableTwice" ((PVar "name") (PCon "Some" (PVar "array")) (PVar "ln") (PVar "first")) (EApp (EApp (EVar "atLine") (EVar "ln")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "table '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is opened twice in one element of `[["))) (EApp (EVar "$core.display") (EVar "array"))) (ELit (LString "]]` (first on line "))) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "); an element opens each of its tables once")))))
(DTypeSig false "keyAndTable" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "keyAndTable" ((PVar "key") (PVar "table") (PVar "keyLine") (PVar "tableLine")) (EApp (EApp (EVar "atLine") (EApp (EApp (EVar "max") (EVar "keyLine")) (EVar "tableLine"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "' is written as a key on line "))) (EApp (EVar "$core.display") (EVar "keyLine"))) (ELit (LString " and as the table `"))) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "` on line "))) (EApp (EVar "$core.display") (EVar "tableLine"))) (ELit (LString "; a TOML document gives a name one meaning")))))
(DTypeSig false "tableAndArray" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "tableAndArray" ((PVar "name") (PVar "ln") (PVar "first")) (EApp (EApp (EVar "atLine") (EVar "ln")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is opened both as a table (`["))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "]`) and as an array of tables (`[["))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "]]`) (first on line "))) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "); a TOML document uses one form for a name")))))
(DTypeSig false "holderAndArray" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "holderAndArray" ((PVar "name") (PVar "ln") (PVar "first")) (EApp (EApp (EVar "atLine") (EVar "ln")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is opened as an array of tables (`[["))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "]]`), but the header on line "))) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " makes it a table; a TOML document uses one form for a name")))))
(DTypeSig false "entryPairs" (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue")))))
(DFunDef false "entryPairs" ((PVar "entries")) (EApp (EApp (EVar "filterMap") (EVar "entryPair")) (EVar "entries")))
(DTypeSig false "entryPair" (TyFun (TyCon "Entry") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "TomlValue")))))
(DFunDef false "entryPair" ((PTuple PWild (PVar "k") (PVar "v"))) (EApp (EApp (EVar "map") (ELam ((PVar "value")) (ETuple (EVar "k") (EVar "value")))) (EVar "v")))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Toml"))))
(DFunDef false "parse" ((PVar "s")) (EApp (EApp (EVar "map") (ELam ((PVar "read")) (EApp (EVar "Toml") (EApp (EVar "entryPairs") (EApp (EVar "snd") (EVar "read")))))) (EApp (EVar "readOnce") (EVar "s"))))
(DTypeSig false "readOnce" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Header")) (TyApp (TyCon "List") (TyCon "Entry"))))))
(DFunDef false "readOnce" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readDocument") (EVar "s"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "headers") (PVar "entries")) () (EMatch (EApp (EApp (EVar "repeatReason") (EVar "headers")) (EVar "entries")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Err") (EVar "why"))) (arm (PCon "None") () (EApp (EVar "Ok") (ETuple (EVar "headers") (EVar "entries"))))))))))
(DTypeSig false "readDocument" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Header")) (TyApp (TyCon "List") (TyCon "Entry"))))))
(DFunDef false "readDocument" ((PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "﻿"))) (EVar "s")) (EApp (EVar "Err") (EApp (EApp (EVar "atLine") (ELit (LInt 1))) (ELit (LString "the document starts with a byte order mark (U+FEFF), which an editor does not show and TOML does not allow; save the file without it")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseLinesAcc") (ELit (LInt 1))) (EApp (EVar "lines") (EVar "s"))) (ELit (LString ""))) (EVar "Map.empty")) (EListLit)) (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "tableNames" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "tableNames" ((PVar "s")) (EApp (EApp (EVar "map") (ELam ((PVar "read")) (EApp (EApp (EVar "headerNames") (EVar "Map.empty")) (EApp (EVar "fst") (EVar "read"))))) (EApp (EVar "readOnce") (EVar "s"))))
(DTypeSig false "headerNames" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Header")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "headerNames" (PWild (PList)) (EListLit))
(DFunDef false "headerNames" ((PVar "counts") (PCons (PCon "HTable" PWild (PVar "name")) (PVar "rest"))) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "headerNames") (EVar "counts")) (EVar "rest"))))
(DFunDef false "headerNames" ((PVar "counts") (PCons (PCon "HArrayTable" PWild (PVar "name")) (PVar "rest"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EApp (EVar "seenCount") (EVar "name")) (EVar "counts")))) (ELit (LString ""))) (EApp (EApp (EVar "headerNames") (EApp (EApp (EVar "bumpCount") (EVar "name")) (EVar "counts"))) (EVar "rest"))))
(DTypeSig true "parseKeepingRepeats" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Toml"))))
(DFunDef false "parseKeepingRepeats" ((PVar "s")) (EApp (EApp (EVar "map") (ELam ((PVar "read")) (EApp (EVar "Toml") (EApp (EVar "entryPairs") (EApp (EVar "snd") (EVar "read")))))) (EApp (EVar "readDocument") (EVar "s"))))
(DTypeSig true "keySegments" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "keySegments" ((PVar "name")) (EApp (EApp (EVar "map") (EVar "unquotedSegment")) (EApp (EVar "nameSegments") (EVar "name"))))
(DTypeSig false "unquotedSegment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unquotedSegment" ((PVar "seg")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "\""))) (EVar "seg")) (EApp (EApp (EVar "endsWith") (ELit (LString "\""))) (EVar "seg"))) (EBinOp ">=" (EApp (EVar "stringLength") (EVar "seg")) (ELit (LInt 2)))) (EApp (EApp (EVar "unescaped") (EApp (EVar "stringToChars") (EVar "seg"))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "seg")) (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "seg") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "unescaped" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "unescaped" ((PVar "arr") (PVar "end")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "end")) (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EVar "acc")))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\\"))) (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "end"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "arr")) (EVar "acc"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (ELit (LInt 1))) (EListLit))))
(DTypeSig false "lookupKvs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyApp (TyCon "Option") (TyCon "TomlValue")))))
(DFunDef false "lookupKvs" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupKvs" ((PVar "key") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "key")) (EApp (EVar "Some") (EVar "v")) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupKvs") (EVar "key")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseGetStr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "parseGetStr" ((PVar "field") (PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EVar "getString") (EVar "field")) (EVar "doc")))))
(DTypeSig false "parseGetArr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "parseGetArr" ((PVar "field") (PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EVar "getArray") (EVar "field")) (EVar "doc")))))
(DTypeSig false "parseGetInt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "parseGetInt" ((PVar "field") (PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EVar "getInt") (EVar "field")) (EVar "doc")))))
(DTypeSig false "parseGetBool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Bool")))))
(DFunDef false "parseGetBool" ((PVar "field") (PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EVar "getBool") (EVar "field")) (EVar "doc")))))
(DTypeSig false "parseTableCount" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "parseTableCount" ((PVar "name") (PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" PWild) () (ELit (LInt 0))) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EVar "tableCount") (EVar "name")) (EVar "doc")))))
(DTypeSig false "parseTableEntryStr" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "parseTableEntryStr" ((PVar "name") (PVar "i") (PVar "field") (PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "tableEntry") (EVar "name")) (EVar "i")) (EVar "doc"))) (ELam ((PVar "e")) (EApp (EApp (EVar "getString") (EVar "field")) (EVar "e")))))))
(DTypeSig true "getString" (TyFun (TyCon "String") (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "getString" ((PVar "key") (PCon "Toml" (PVar "kvs"))) (EMatch (EApp (EApp (EVar "lookupKvs") (EVar "key")) (EVar "kvs")) (arm (PCon "Some" (PCon "TString" (PVar "s"))) () (EApp (EVar "Some") (EVar "s"))) (arm PWild () (EVar "None"))))
(DTypeSig true "getArray" (TyFun (TyCon "String") (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "getArray" ((PVar "key") (PCon "Toml" (PVar "kvs"))) (EMatch (EApp (EApp (EVar "lookupKvs") (EVar "key")) (EVar "kvs")) (arm (PCon "Some" (PCon "TArray" (PVar "xs"))) () (EApp (EVar "Some") (EVar "xs"))) (arm PWild () (EVar "None"))))
(DTypeSig true "getInt" (TyFun (TyCon "String") (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "getInt" ((PVar "key") (PCon "Toml" (PVar "kvs"))) (EMatch (EApp (EApp (EVar "lookupKvs") (EVar "key")) (EVar "kvs")) (arm (PCon "Some" (PCon "TInt" (PVar "n"))) () (EApp (EVar "Some") (EVar "n"))) (arm PWild () (EVar "None"))))
(DTypeSig true "getBool" (TyFun (TyCon "String") (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyCon "Bool")))))
(DFunDef false "getBool" ((PVar "key") (PCon "Toml" (PVar "kvs"))) (EMatch (EApp (EApp (EVar "lookupKvs") (EVar "key")) (EVar "kvs")) (arm (PCon "Some" (PCon "TBool" (PVar "b"))) () (EApp (EVar "Some") (EVar "b"))) (arm PWild () (EVar "None"))))
(DTypeSig false "tableIdxOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "tableIdxOf" ((PVar "prefix") (PVar "key")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "key"))) (EVar "None") (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "drop") (EApp (EVar "stringLength") (EVar "prefix"))) (EVar "key"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "indexOf") (ELit (LString "."))) (EVar "rest"))) (ELam ((PVar "d")) (EApp (EVar "Int.parse") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "d")) (EVar "rest")))))))))
(DTypeSig false "tableLastGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "tableLastGo" (PWild (PList) (PVar "best")) (EVar "best"))
(DFunDef false "tableLastGo" ((PVar "prefix") (PCons (PTuple (PVar "k") PWild) (PVar "rest")) (PVar "best")) (EMatch (EApp (EApp (EVar "tableIdxOf") (EVar "prefix")) (EVar "k")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "tableLastGo") (EVar "prefix")) (EVar "rest")) (EVar "best"))) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "tableLastGo") (EVar "prefix")) (EVar "rest")) (EApp (EApp (EVar "max") (EVar "i")) (EVar "best"))))))
(DTypeSig true "tableCount" (TyFun (TyCon "String") (TyFun (TyCon "Toml") (TyCon "Int"))))
(DFunDef false "tableCount" ((PVar "name") (PCon "Toml" (PVar "kvs"))) (EBlock (DoLet false false (PVar "last") (EApp (EApp (EApp (EVar "tableLastGo") (EApp (EVar "stringConcat") (EListLit (EVar "name") (ELit (LString "."))))) (EVar "kvs")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "==" (EVar "last") (EVar "intMaxBound")) (EVar "last") (EBinOp "+" (EVar "last") (ELit (LInt 1)))))))
(DTypeSig false "tableEntryGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))))))))))
(DFunDef false "tableEntryGo" ((PVar "prefix") (PVar "entryPrefix") (PVar "kvs0") (PVar "best0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "best") (PVar "acc")) (ETuple (EVar "best") (EVar "acc"))) (clause ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest")) (PVar "best") (PVar "acc")) (EBlock (DoLet false false (PVar "best2") (EMatch (EApp (EApp (EVar "tableIdxOf") (EVar "prefix")) (EVar "k")) (arm (PCon "None") () (EVar "best")) (arm (PCon "Some" (PVar "j")) () (EApp (EApp (EVar "max") (EVar "j")) (EVar "best"))))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "entryPrefix")) (EVar "k")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "best2")) (EBinOp "::" (ETuple (EApp (EApp (EVar "drop") (EApp (EVar "stringLength") (EVar "entryPrefix"))) (EVar "k")) (EVar "v")) (EVar "acc"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "best2")) (EVar "acc")))))))) (EApp (EApp (EApp (EVar "go") (EVar "kvs0")) (EVar "best0")) (EVar "acc0"))))
(DTypeSig true "tableEntry" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyCon "Toml"))))))
(DFunDef false "tableEntry" ((PVar "name") (PVar "i") (PCon "Toml" (PVar "kvs"))) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "entryPrefix") (EApp (EVar "stringConcat") (EListLit (EVar "name") (ELit (LString ".")) (EApp (EVar "intToString") (EVar "i")) (ELit (LString "."))))) (DoLet false false (PTuple (PVar "last") (PVar "entry")) (EApp (EApp (EApp (EApp (EApp (EVar "tableEntryGo") (EApp (EVar "stringConcat") (EListLit (EVar "name") (ELit (LString "."))))) (EVar "entryPrefix")) (EVar "kvs")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EListLit))) (DoExpr (EIf (EBinOp ">" (EVar "i") (EVar "last")) (EVar "None") (EApp (EVar "Some") (EApp (EVar "Toml") (EApp (EVar "reverse") (EVar "entry"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "entryKeyOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String"))))))
(DFunDef false "entryKeyOf" ((PVar "prefix") (PVar "k")) (EMatch (EApp (EApp (EVar "tableIdxOf") (EVar "prefix")) (EVar "k")) (arm (PCon "Some" (PVar "i")) ((GBool (EBinOp ">=" (EVar "i") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "entryPrefix") (EApp (EVar "stringConcat") (EListLit (EVar "prefix") (EApp (EVar "intToString") (EVar "i")) (ELit (LString "."))))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "entryPrefix")) (EVar "k")) (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EApp (EVar "drop") (EApp (EVar "stringLength") (EVar "entryPrefix"))) (EVar "k")))) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "groupEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue")))))))
(DFunDef false "groupEntries" (PWild (PList)) (EVar "Map.empty"))
(DFunDef false "groupEntries" ((PVar "prefix") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EBlock (DoLet false false (PVar "groups") (EApp (EApp (EVar "groupEntries") (EVar "prefix")) (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "entryKeyOf") (EVar "prefix")) (EVar "k")) (arm (PCon "None") () (EVar "groups")) (arm (PCon "Some" (PTuple (PVar "i") (PVar "key"))) () (EApp (EApp (EApp (EApp (EVar "insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "i")) (EListLit (ETuple (EVar "key") (EVar "v")))) (EVar "groups")))))))
(DTypeSig false "tableEntryLimit" (TyCon "Int"))
(DFunDef false "tableEntryLimit" () (ELit (LInt 100000)))
(DTypeSig true "tableEntries" (TyFun (TyCon "String") (TyFun (TyCon "Toml") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Toml"))))))
(DFunDef false "tableEntries" ((PVar "name") (PCon "Toml" (PVar "kvs"))) (EBlock (DoLet false false (PVar "prefix") (EApp (EVar "stringConcat") (EListLit (EVar "name") (ELit (LString "."))))) (DoLet false false (PVar "last") (EApp (EApp (EApp (EVar "tableLastGo") (EVar "prefix")) (EVar "kvs")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))) (DoLet false false (PVar "groups") (EApp (EApp (EVar "groupEntries") (EVar "prefix")) (EVar "kvs"))) (DoExpr (EMatch (EBinOp ">=" (EVar "last") (EVar "tableEntryLimit")) (arm (PCon "True") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "too many [[")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "]] entries: index "))) (EApp (EVar "$core.display") (EVar "last"))) (ELit (LString " is past the limit of "))) (EApp (EVar "$core.display") (EVar "tableEntryLimit"))) (ELit (LString ""))))) (arm (PCon "False") () (EApp (EVar "Ok") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EVar "Toml") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "get") (EVar "i")) (EVar "groups")))))) (ERangeList (ELit (LInt 0)) (EVar "last") true))))))))
(DTypeSig false "eqTomlValue" (TyFun (TyCon "TomlValue") (TyFun (TyCon "TomlValue") (TyCon "Bool"))))
(DFunDef false "eqTomlValue" ((PCon "TString" (PVar "a")) (PCon "TString" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "eqTomlValue" ((PCon "TArray" (PVar "a")) (PCon "TArray" (PVar "b"))) (EApp (EApp (EVar "eqStrLists") (EVar "a")) (EVar "b")))
(DFunDef false "eqTomlValue" ((PCon "TInt" (PVar "a")) (PCon "TInt" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "eqTomlValue" ((PCon "TBool" (PVar "a")) (PCon "TBool" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "eqTomlValue" (PWild PWild) (EVar "False"))
(DTypeSig false "eqStrLists" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "eqStrLists" ((PList) (PList)) (EVar "True"))
(DFunDef false "eqStrLists" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EVar "eqStrLists") (EVar "xs")) (EVar "ys"))))
(DFunDef false "eqStrLists" (PWild PWild) (EVar "False"))
(DTypeSig false "eqKvList" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyCon "Bool"))))
(DFunDef false "eqKvList" ((PList) (PList)) (EVar "True"))
(DFunDef false "eqKvList" ((PCons (PTuple (PVar "k1") (PVar "v1")) (PVar "rest1")) (PCons (PTuple (PVar "k2") (PVar "v2")) (PVar "rest2"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "k1") (EVar "k2")) (EApp (EApp (EVar "eqTomlValue") (EVar "v1")) (EVar "v2"))) (EApp (EApp (EVar "eqKvList") (EVar "rest1")) (EVar "rest2"))))
(DFunDef false "eqKvList" (PWild PWild) (EVar "False"))
(DImpl true "Eq" ((TyCon "TomlValue")) () ((im "eq" () (EVar "eqTomlValue"))))
(DImpl true "Eq" ((TyCon "Toml")) () ((im "eq" ((PCon "Toml" (PVar "a")) (PCon "Toml" (PVar "b"))) (EApp (EApp (EVar "eqKvList") (EVar "a")) (EVar "b")))))
(DTypeSig false "debugTomlValue" (TyFun (TyCon "TomlValue") (TyCon "String")))
(DFunDef false "debugTomlValue" ((PCon "TString" (PVar "s"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "TString ")) (EApp (EVar "debug") (EVar "s")))))
(DFunDef false "debugTomlValue" ((PCon "TArray" (PVar "xs"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "TArray ")) (EApp (EVar "debugStrList") (EVar "xs")))))
(DFunDef false "debugTomlValue" ((PCon "TInt" (PVar "n"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "TInt ")) (EApp (EVar "intToString") (EVar "n")))))
(DFunDef false "debugTomlValue" ((PCon "TBool" (PVar "b"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "TBool ")) (EIf (EVar "b") (ELit (LString "True")) (ELit (LString "False"))))))
(DTypeSig false "debugStrList" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "debugStrList" ((PVar "xs")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EVar "joinDebugStrs") (EVar "xs")) (ELit (LString "]")))))
(DTypeSig false "joinDebugStrs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinDebugStrs" ((PList)) (ELit (LString "")))
(DFunDef false "joinDebugStrs" ((PCons (PVar "x") (PList))) (EApp (EVar "debug") (EVar "x")))
(DFunDef false "joinDebugStrs" ((PCons (PVar "x") (PVar "xs"))) (EApp (EVar "stringConcat") (EListLit (EApp (EVar "debug") (EVar "x")) (ELit (LString ", ")) (EApp (EVar "joinDebugStrs") (EVar "xs")))))
(DTypeSig false "debugKvPair" (TyFun (TyTuple (TyCon "String") (TyCon "TomlValue")) (TyCon "String")))
(DFunDef false "debugKvPair" ((PTuple (PVar "k") (PVar "v"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "(")) (EApp (EVar "debug") (EVar "k")) (ELit (LString ", ")) (EApp (EVar "debugTomlValue") (EVar "v")) (ELit (LString ")")))))
(DTypeSig false "debugKvList" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyCon "String")))
(DFunDef false "debugKvList" ((PList)) (ELit (LString "")))
(DFunDef false "debugKvList" ((PCons (PVar "p") (PList))) (EApp (EVar "debugKvPair") (EVar "p")))
(DFunDef false "debugKvList" ((PCons (PVar "p") (PVar "ps"))) (EApp (EVar "stringConcat") (EListLit (EApp (EVar "debugKvPair") (EVar "p")) (ELit (LString ", ")) (EApp (EVar "debugKvList") (EVar "ps")))))
(DImpl true "Debug" ((TyCon "TomlValue")) () ((im "debug" () (EVar "debugTomlValue"))))
(DImpl true "Debug" ((TyCon "Toml")) () ((im "debug" ((PCon "Toml" (PVar "kvs"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "Toml [")) (EApp (EVar "debugKvList") (EVar "kvs")) (ELit (LString "]")))))))
(DTypeSig false "displayTomlValue" (TyFun (TyCon "TomlValue") (TyCon "String")))
(DFunDef false "displayTomlValue" ((PCon "TString" (PVar "s"))) (EApp (EVar "tomlString") (EVar "s")))
(DFunDef false "displayTomlValue" ((PCon "TArray" (PVar "xs"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EVar "joinTomlStrs") (EVar "xs")) (ELit (LString "]")))))
(DFunDef false "displayTomlValue" ((PCon "TInt" (PVar "n"))) (EApp (EVar "intToString") (EVar "n")))
(DFunDef false "displayTomlValue" ((PCon "TBool" (PVar "b"))) (EIf (EVar "b") (ELit (LString "true")) (ELit (LString "false"))))
(DTypeSig false "tomlString" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "tomlString" ((PVar "s")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EVar "tomlEscape") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))))) (ERangeList (ELit (LInt 0)) (EApp (EVar "arrayLength") (EVar "arr")) false))) (ELit (LString "\"")))))))
(DTypeSig false "tomlEscape" (TyFun (TyCon "Char") (TyCon "String")))
(DFunDef false "tomlEscape" ((PVar "c")) (ELetGroup ((lgb "k" (clause () (EApp (EVar "charCode") (EVar "c"))))) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 34))) (ELit (LString "\\\"")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 92))) (ELit (LString "\\\\")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 8))) (ELit (LString "\\b")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 9))) (ELit (LString "\\t")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 10))) (ELit (LString "\\n")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 12))) (ELit (LString "\\f")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 13))) (ELit (LString "\\r")) (EIf (EBinOp "||" (EBinOp "<" (EVar "k") (ELit (LInt 32))) (EBinOp "==" (EVar "k") (ELit (LInt 127)))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\\u")) (EApp (EApp (EVar "hexPad") (ELit (LInt 4))) (EVar "k")))) (EIf (EVar "otherwise") (EApp (EVar "charToStr") (EVar "c")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))))
(DTypeSig false "joinTomlStrs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinTomlStrs" ((PList)) (ELit (LString "")))
(DFunDef false "joinTomlStrs" ((PCons (PVar "x") (PList))) (EApp (EVar "tomlString") (EVar "x")))
(DFunDef false "joinTomlStrs" ((PCons (PVar "x") (PVar "xs"))) (EApp (EVar "stringConcat") (EListLit (EApp (EVar "tomlString") (EVar "x")) (ELit (LString ", ")) (EApp (EVar "joinTomlStrs") (EVar "xs")))))
(DTypeSig false "displayKvPair" (TyFun (TyTuple (TyCon "String") (TyCon "TomlValue")) (TyCon "String")))
(DFunDef false "displayKvPair" ((PTuple (PVar "k") (PVar "v"))) (EApp (EVar "stringConcat") (EListLit (EVar "k") (ELit (LString " = ")) (EApp (EVar "displayTomlValue") (EVar "v")))))
(DTypeSig false "displayKvList" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyCon "String")))
(DFunDef false "displayKvList" ((PList)) (ELit (LString "")))
(DFunDef false "displayKvList" ((PCons (PVar "p") (PList))) (EApp (EVar "displayKvPair") (EVar "p")))
(DFunDef false "displayKvList" ((PCons (PVar "p") (PVar "ps"))) (EApp (EVar "stringConcat") (EListLit (EApp (EVar "displayKvPair") (EVar "p")) (ELit (LString ", ")) (EApp (EVar "displayKvList") (EVar "ps")))))
(DImpl true "Display" ((TyCon "TomlValue")) () ((im "display" () (EVar "displayTomlValue"))))
(DImpl true "Display" ((TyCon "Toml")) () ((im "display" ((PCon "Toml" (PList))) (ELit (LString "Toml {}"))) (im "display" ((PCon "Toml" (PVar "kvs"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "Toml { ")) (EApp (EVar "displayKvList") (EVar "kvs")) (ELit (LString " }")))))))
(DTypeSig false "mkPackage" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "mkPackage" ((PVar "v")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[package]\nname = \"demo\"\nversion = \"")) (EVar "v") (ELit (LString "\"")))))
(DProp false "a section key round-trips an Int-derived value" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "parseGetStr") (ELit (LString "package.version"))) (EApp (EVar "mkPackage") (EApp (EVar "intToString") (EVar "n")))) (EApp (EVar "Some") (EApp (EVar "intToString") (EVar "n")))))
(DProp false "a sibling key is stable regardless of the varying value" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "parseGetStr") (ELit (LString "package.name"))) (EApp (EVar "mkPackage") (EApp (EVar "intToString") (EVar "n")))) (EApp (EVar "Some") (ELit (LString "demo")))))
(DProp false "parse is deterministic" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "parse") (EApp (EVar "mkPackage") (EApp (EVar "intToString") (EVar "n")))) (EApp (EVar "parse") (EApp (EVar "mkPackage") (EApp (EVar "intToString") (EVar "n"))))))
(DTypeSig false "mkInt" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "mkInt" ((PVar "n")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[limits]\nretries = ")) (EApp (EVar "intToString") (EVar "n")))))
(DProp false "an unquoted integer round-trips as TInt" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "parseGetInt") (ELit (LString "limits.retries"))) (EApp (EVar "mkInt") (EVar "n"))) (EApp (EVar "Some") (EVar "n"))))
(DTypeSig false "mkGates" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "mkGates" ((PVar "k")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[[gate]]\nname = \"g")) (EApp (EVar "intToString") (EVar "k")) (ELit (LString "\"\n[[gate]]\nname = \"h")) (EApp (EVar "intToString") (EVar "k")) (ELit (LString "\"\n")))))
(DProp false "array-of-tables entries stay separate" ((pp "k" (TyCon "Int"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "parseTableCount") (ELit (LString "gate"))) (EApp (EVar "mkGates") (EVar "k"))) (ELit (LInt 2))) (EBinOp "==" (EApp (EApp (EApp (EApp (EVar "parseTableEntryStr") (ELit (LString "gate"))) (ELit (LInt 0))) (ELit (LString "name"))) (EApp (EVar "mkGates") (EVar "k"))) (EApp (EVar "Some") (EBinOp "++" (ELit (LString "g")) (EApp (EVar "intToString") (EVar "k")))))) (EBinOp "==" (EApp (EApp (EApp (EApp (EVar "parseTableEntryStr") (ELit (LString "gate"))) (ELit (LInt 1))) (ELit (LString "name"))) (EApp (EVar "mkGates") (EVar "k"))) (EApp (EVar "Some") (EBinOp "++" (ELit (LString "h")) (EApp (EVar "intToString") (EVar "k")))))))
(DProp false "Display TomlValue separates the four variants" ((pp "n" (TyCon "Int")) (pp "b" (TyCon "Bool"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "intToString") (EVar "n"))) (DoLet false false (PVar "vs") (EListLit (EApp (EVar "TString") (EVar "s")) (EApp (EVar "TArray") (EListLit (EVar "s"))) (EApp (EVar "TInt") (EVar "n")) (EApp (EVar "TBool") (EVar "b")))) (DoExpr (EApp (EVar "allDistinct") (EApp (EApp (EVar "map") (EVar "display")) (EVar "vs"))))))
(DTypeSig false "allDistinct" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "allDistinct" ((PList)) (EVar "True"))
(DFunDef false "allDistinct" ((PCons (PVar "x") (PVar "rest"))) (EBinOp "&&" (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "x") (EVar "$sec$s")))) (EVar "rest")) (EApp (EVar "allDistinct") (EVar "rest"))))
(DProp false "Display Toml agrees with Eq Toml" ((pp "k" (TyCon "String")) (pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "Toml") (EListLit (ETuple (EVar "k") (EApp (EVar "TInt") (EVar "n")))))) (DoLet false false (PVar "b") (EApp (EVar "Toml") (EListLit (ETuple (EVar "k") (EApp (EVar "TInt") (EVar "n")))))) (DoLet false false (PVar "c") (EApp (EVar "Toml") (EListLit (ETuple (EVar "k") (EApp (EVar "TInt") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))))) (DoLet false false (PVar "d") (EApp (EVar "Toml") (EListLit (ETuple (EBinOp "++" (EVar "k") (ELit (LString "x"))) (EApp (EVar "TInt") (EVar "n")))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "display") (EVar "a")) (EApp (EVar "display") (EVar "b"))) (EApp (EApp (EVar "eq") (EVar "a")) (EVar "b"))) (EBinOp "/=" (EApp (EVar "display") (EVar "a")) (EApp (EVar "display") (EVar "c")))) (EBinOp "/=" (EApp (EVar "display") (EVar "a")) (EApp (EVar "display") (EVar "d")))))))
(DProp false "Display Toml renders every entry" ((pp "k" (TyCon "String")) (pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "one") (EApp (EVar "display") (EApp (EVar "Toml") (EListLit (ETuple (EVar "k") (EApp (EVar "TInt") (EVar "n"))))))) (DoLet false false (PVar "two") (EApp (EVar "display") (EApp (EVar "Toml") (EListLit (ETuple (EVar "k") (EApp (EVar "TInt") (EVar "n"))) (ETuple (EBinOp "++" (EVar "k") (ELit (LString "2"))) (EApp (EVar "TInt") (EVar "n"))))))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "two")) (EApp (EVar "stringLength") (EVar "one"))) (EApp (EApp (EVar "contains") (EApp (EVar "displayTomlValue") (EApp (EVar "TInt") (EVar "n")))) (EVar "two"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "sliceClamped" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "get" false) (mem "has" false) (mem "insertWith" false) (mem "insert" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "startsWith" false) (mem "endsWith" false) (mem "take" false) (mem "drop" false) (mem "indexOf" false) (mem "contains" false) (mem "replaceAll" false) (mem "trimAscii" false) (mem "padLeft" false))))
(DUse false (UseGroup ("char") ((mem "isAlphaNumAscii" false) (mem "isDigit" false))))
(DUse false (UseAlias ("char") "Char"))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("core") ((mem "Display" false))))
(DData Public "TomlValue" () ((variant "TString" (ConPos (TyCon "String"))) (variant "TArray" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "TInt" (ConPos (TyCon "Int"))) (variant "TBool" (ConPos (TyCon "Bool")))) ())
(DData Public "Toml" () ((variant "Toml" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue")))))) ())
(DTypeSig false "stripComment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripComment" ((PVar "s")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stripCommentGo") (EVar "arr")) (ELit (LInt 0))) (EVar "n")) (EVar "NoQuote")) (EVar "False")) (EListLit)))))
(DData Private "QuoteState" () ((variant "NoQuote" (ConPos)) (variant "InBasic" (ConPos)) (variant "InLiteral" (ConPos))) ())
(DTypeSig false "stripCommentGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "QuoteState") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "String"))))))))
(DFunDef false "stripCommentGo" ((PVar "arr") (PVar "i") (PVar "n") (PVar "q") (PVar "esc") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EVar "acc")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stripCommentStep") (EVar "arr")) (EVar "i")) (EVar "n")) (EVar "q")) (EVar "esc")) (EVar "acc")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "stripCommentStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "QuoteState") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyCon "Char") (TyCon "String")))))))))
(DFunDef false "stripCommentStep" ((PVar "arr") (PVar "i") (PVar "n") (PVar "q") (PVar "esc") (PVar "acc") (PVar "c")) (ELetGroup ((lgb "keep" (clause ((PVar "q2") (PVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stripCommentGo") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")) (EVar "q2")) (EVar "e")) (EBinOp "::" (EVar "c") (EVar "acc"))))) (lgb "go" (clause ((PCon "InBasic")) (EIf (EVar "esc") (EApp (EApp (EVar "keep") (EVar "InBasic")) (EVar "False")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EApp (EApp (EVar "keep") (EVar "InBasic")) (EVar "True")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EVar "keep") (EVar "NoQuote")) (EVar "False")) (EIf (EVar "otherwise") (EApp (EApp (EVar "keep") (EVar "InBasic")) (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (clause ((PCon "InLiteral")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (EApp (EApp (EVar "keep") (EVar "NoQuote")) (EVar "False")) (EIf (EVar "otherwise") (EApp (EApp (EVar "keep") (EVar "InLiteral")) (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit))))) (clause ((PCon "NoQuote")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EVar "keep") (EVar "InBasic")) (EVar "False")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (EApp (EApp (EVar "keep") (EVar "InLiteral")) (EVar "False")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "#"))) (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EVar "acc")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "keep") (EVar "NoQuote")) (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "q"))))
(DTypeSig false "commentControl" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Char"))))
(DFunDef false "commentControl" ((PVar "l")) (EIf (EApp (EApp (EVar "Str.any") (EVar "isRawControl")) (EVar "l")) (EApp (EApp (EVar "Str.find") (EVar "isRawControl")) (EApp (EApp (EVar "drop") (EApp (EVar "stringLength") (EApp (EVar "stripComment") (EVar "l")))) (EVar "l"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseQuotedStr" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "parseQuotedStr" ((PVar "key") (PVar "arr") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (ELit (LString "unexpected end of input"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\""))) (EApp (EApp (EApp (EApp (EVar "parseQuotedBody") (EVar "key")) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EListLit)) (EIf (EVar "otherwise") (EApp (EVar "Err") (ELit (LString "expected '\"'"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "parseQuotedBody" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int"))))))))
(DFunDef false "parseQuotedBody" ((PVar "key") (PVar "arr") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (EApp (EVar "unterminatedMsg") (EVar "key"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "bodyChar") (EVar "i")) (EVar "acc")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "bodyChar" (clause ((PVar "i") (PVar "acc") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EVar "Ok") (ETuple (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EVar "acc")))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EApp (EApp (EApp (EApp (EVar "parseEscape") (EVar "key")) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "acc")) (EIf (EApp (EVar "isRawControl") (EVar "c")) (EApp (EVar "Err") (EApp (EApp (EVar "rawControlMsg") (EVar "key")) (EVar "c"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "c") (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "rawControlMsg" (TyFun (TyCon "String") (TyFun (TyCon "Char") (TyCon "String"))))
(DFunDef false "rawControlMsg" ((PVar "key") (PVar "c")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "invalid string for key '")) (EVar "key") (ELit (LString "': raw control character ")) (EApp (EVar "describeChar") (EVar "c")) (ELit (LString " must be escaped")))))
(DTypeSig false "unterminatedMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unterminatedMsg" ((PVar "key")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "invalid string for key '")) (EVar "key") (ELit (LString "': unterminated string (a string must close on the same line; write a newline as \\n)")))))
(DTypeSig false "isRawControl" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isRawControl" ((PVar "c")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "charCode") (EVar "c"))) (DoExpr (EBinOp "||" (EBinOp "&&" (EBinOp "<" (EVar "k") (ELit (LInt 32))) (EBinOp "/=" (EVar "k") (ELit (LInt 9)))) (EBinOp "==" (EVar "k") (ELit (LInt 127)))))))
(DTypeSig false "describeChar" (TyFun (TyCon "Char") (TyCon "String")))
(DFunDef false "describeChar" ((PVar "c")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 127)))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "'")) (EApp (EVar "charToStr") (EVar "c")) (ELit (LString "'")))) (EIf (EVar "otherwise") (EApp (EVar "stringConcat") (EListLit (ELit (LString "U+")) (EApp (EApp (EVar "hexPad") (ELit (LInt 4))) (EApp (EVar "charCode") (EVar "c"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "hexPad" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "hexPad" ((PVar "width") (PVar "n")) (EApp (EApp (EApp (EVar "padLeft") (EVar "width")) (ELit (LChar "0"))) (EApp (EVar "hexDigits") (EVar "n"))))
(DTypeSig false "hexDigits" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "hexDigits" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 16))) (EApp (EVar "hexDigit") (EVar "n")) (EIf (EVar "otherwise") (EApp (EVar "stringConcat") (EListLit (EApp (EVar "hexDigits") (EBinOp "/" (EVar "n") (ELit (LInt 16)))) (EApp (EVar "hexDigit") (EBinOp "%" (EVar "n") (ELit (LInt 16)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "hexDigit" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "hexDigit" ((PVar "d")) (EMatch (EApp (EVar "Char.fromDigit") (EVar "d")) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "charToStr") (EVar "c"))) (arm (PCon "None") () (ELit (LString "?")))))
(DTypeSig false "parseEscape" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int"))))))))
(DFunDef false "parseEscape" ((PVar "key") (PVar "arr") (PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (EApp (EVar "unterminatedMsg") (EVar "key"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (arm (PLit (LChar "u")) () (EApp (EApp (EApp (EApp (EApp (EVar "parseUnicodeEscape") (EVar "key")) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 4))) (EVar "acc"))) (arm (PLit (LChar "U")) () (EApp (EApp (EApp (EApp (EApp (EVar "parseUnicodeEscape") (EVar "key")) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 8))) (EVar "acc"))) (arm (PVar "c") () (EMatch (EApp (EVar "simpleEscape") (EVar "c")) (arm (PCon "Some" (PVar "d")) () (EApp (EApp (EApp (EApp (EVar "parseQuotedBody") (EVar "key")) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "d") (EVar "acc")))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "invalid string for key '")) (EVar "key") (ELit (LString "': unknown escape ")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 127)))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "'\\")) (EApp (EVar "charToStr") (EVar "c")) (ELit (LString "'")))) (EApp (EVar "describeChar") (EVar "c")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "simpleEscape" (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Char"))))
(DFunDef false "simpleEscape" ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "b"))) (EApp (EVar "charFromCode") (ELit (LInt 8))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "t"))) (EApp (EVar "charFromCode") (ELit (LInt 9))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "n"))) (EApp (EVar "charFromCode") (ELit (LInt 10))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "f"))) (EApp (EVar "charFromCode") (ELit (LInt 12))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "r"))) (EApp (EVar "charFromCode") (ELit (LInt 13))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EVar "Some") (ELit (LChar "\""))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EApp (EVar "Some") (ELit (LChar "\\"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))
(DTypeSig false "parseUnicodeEscape" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int")))))))))
(DFunDef false "parseUnicodeEscape" ((PVar "key") (PVar "arr") (PVar "i") (PVar "width") (PVar "acc")) (EMatch (EApp (EApp (EApp (EApp (EVar "hexRun") (EVar "arr")) (EVar "i")) (EVar "width")) (ELit (LInt 0))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "invalid string for key '")) (EVar "key") (ELit (LString "': \\")) (EIf (EBinOp "==" (EVar "width") (ELit (LInt 4))) (ELit (LString "u")) (ELit (LString "U"))) (ELit (LString " needs ")) (EApp (EVar "intToString") (EVar "width")) (ELit (LString " hex digits")))))) (arm (PCon "Some" (PVar "cp")) () (EMatch (EApp (EVar "charFromCode") (EVar "cp")) (arm (PCon "Some" (PVar "d")) () (EApp (EApp (EApp (EApp (EVar "parseQuotedBody") (EVar "key")) (EVar "arr")) (EBinOp "+" (EVar "i") (EVar "width"))) (EBinOp "::" (EVar "d") (EVar "acc")))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "invalid string for key '")) (EVar "key") (ELit (LString "': U+")) (EApp (EApp (EVar "hexPad") (ELit (LInt 4))) (EVar "cp")) (ELit (LString " is not a Unicode scalar value"))))))))))
(DTypeSig false "hexRun" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "hexRun" ((PVar "arr") (PVar "i") (PVar "count") (PVar "acc")) (EIf (EBinOp "==" (EDictApp "count") (ELit (LInt 0))) (EApp (EVar "Some") (EVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EVar "Char.toDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (arm (PCon "Some" (PVar "d")) () (EApp (EApp (EApp (EApp (EVar "hexRun") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EDictApp "count") (ELit (LInt 1)))) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 16))) (EVar "d")))) (arm (PCon "None") () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "parseArrayValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))))))
(DFunDef false "parseArrayValue" ((PVar "key") (PVar "arr") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (ELit (LString "unexpected end of input"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "["))) (EApp (EApp (EApp (EApp (EVar "parseArrayItems") (EVar "key")) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EListLit)) (EIf (EVar "otherwise") (EApp (EVar "Err") (ELit (LString "expected '['"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "parseArrayItems" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))))))
(DFunDef false "parseArrayItems" ((PVar "key") (PVar "arr") (PVar "i0") (PVar "acc")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (EApp (EVar "unclosedArrayMsg") (EVar "key"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "]"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "reverse") (EVar "acc")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar " "))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\t"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\""))) (EApp (EApp (EApp (EApp (EVar "parseArrayItemStr") (EVar "key")) (EVar "arr")) (EVar "i")) (EVar "acc")) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "array for key '")) (EVar "key") (ELit (LString "' holds an item that is not a quoted string (it starts with '")) (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (ELit (LString "'); only an array of strings is read"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "parseArrayItemStr" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))))))
(DFunDef false "parseArrayItemStr" ((PVar "key") (PVar "arr") (PVar "i") (PVar "acc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "parseQuotedStr") (EVar "key")) (EVar "arr")) (EVar "i"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "s") (PVar "j")) () (EApp (EApp (EApp (EApp (EVar "parseArraySep") (EVar "key")) (EVar "arr")) (EVar "j")) (EBinOp "::" (EVar "s") (EVar "acc"))))))))
(DTypeSig false "unclosedArrayMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unclosedArrayMsg" ((PVar "key")) (EBinOp "++" (EBinOp "++" (ELit (LString "array for key '")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "' is not closed on its line; an array written over more than one line is not read"))))
(DTypeSig false "parseArraySep" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))))))
(DFunDef false "parseArraySep" ((PVar "key") (PVar "arr") (PVar "i0") (PVar "acc")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (EApp (EVar "unclosedArrayMsg") (EVar "key"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar " "))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\t"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar ","))) (EApp (EApp (EApp (EApp (EVar "parseArrayItems") (EVar "key")) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "acc")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "]"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "reverse") (EVar "acc")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "expected ',' or ']' in array, found: '")) (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (ELit (LString "'"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "skipSpaces" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipSpaces" ((PVar "arr") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar " "))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\t"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "skipWhite" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipWhite" ((PVar "arr") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EApp (EVar "charIsSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "quotedKeyLabel" (TyCon "String"))
(DFunDef false "quotedKeyLabel" () (ELit (LString "(quoted key)")))
(DTypeSig false "isBareKeyChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isBareKeyChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EBinOp "==" (EVar "c") (ELit (LChar "-")))))
(DTypeSig false "readKey" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))))))))
(DFunDef false "readKey" ((PVar "arr") (PVar "n") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Ok") (EVar "None")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (arm (PLit (LChar "\"")) () (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EApp (EApp (EVar "parseQuotedStr") (EVar "quotedKeyLabel")) (EVar "arr")) (EVar "i")))) (arm (PLit (LChar "'")) () (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EApp (EApp (EApp (EVar "parseLiteralKey") (EVar "arr")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EListLit)))) (arm PWild () (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "bareEnd") (EVar "arr")) (EVar "n")) (EVar "i"))) (DoExpr (EIf (EBinOp "==" (EVar "j") (EVar "i")) (EApp (EVar "Ok") (EVar "None")) (EApp (EVar "Ok") (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "charsText") (EVar "arr")) (EVar "i")) (EVar "j")) (EVar "j"))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "charsText" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "charsText" ((PVar "arr") (PVar "lo") (PVar "hi")) (EBinOp "|>" (EBinOp "|>" (EVar "arr") (EApp (EApp (EVar "sliceClamped") (EVar "lo")) (EVar "hi"))) (EVar "stringFromChars")))
(DTypeSig false "bareEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "bareEnd" ((PVar "arr") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EVar "isBareKeyChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "parseLiteralKey" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int"))))))))
(DFunDef false "parseLiteralKey" ((PVar "arr") (PVar "n") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Err") (EApp (EVar "unterminatedMsg") (EVar "quotedKeyLabel"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "literalChar") (EVar "i")) (EVar "acc")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "literalChar" (clause ((PVar "i") (PVar "acc") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EVar "acc")))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EApp (EVar "isRawControl") (EVar "c")) (EApp (EVar "Err") (EApp (EApp (EVar "rawControlMsg") (EVar "quotedKeyLabel")) (EVar "c"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "c") (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeAlias false "Member" () (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "TomlValue"))))
(DTypeSig false "parseKv" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Member")))))
(DFunDef false "parseKv" ((PVar "line")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "line"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "readKey") (EVar "arr")) (EVar "n")) (EApp (EApp (EApp (EVar "skipWhite") (EVar "arr")) (ELit (LInt 0))) (EVar "n"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EApp (EVar "noKey") (EVar "arr")) (EVar "n")) (EApp (EApp (EApp (EVar "skipWhite") (EVar "arr")) (ELit (LInt 0))) (EVar "n")))) (arm (PCon "Ok" (PCon "Some" (PTuple (PVar "key") (PVar "j")))) () (EBlock (DoLet false false (PVar "eq") (EApp (EApp (EApp (EVar "skipWhite") (EVar "arr")) (EVar "j")) (EVar "n"))) (DoExpr (EIf (EBinOp "||" (EBinOp ">=" (EMethodRef "eq") (EVar "n")) (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EMethodRef "eq")) (EVar "arr")) (ELit (LChar "=")))) (EApp (EApp (EApp (EVar "noKey") (EVar "arr")) (EVar "n")) (EMethodRef "eq")) (EApp (EApp (EApp (EApp (EVar "keyedValue") (EVar "arr")) (EVar "n")) (EVar "key")) (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EBinOp "+" (EMethodRef "eq") (ELit (LInt 1)))) (EVar "n")))))))))))
(DTypeSig false "keyedValue" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Member"))))))))
(DFunDef false "keyedValue" ((PVar "arr") (PVar "n") (PVar "key") (PVar "valStart")) (EIf (EBinOp "==" (EVar "key") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "empty key: write a key before '='"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "parseKvValue") (EVar "arr")) (EVar "n")) (EVar "valStart")) (EVar "key")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "segmentName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "segmentName" ((PVar "seg")) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "seg")) (EApp (EApp (EVar "startsWith") (ELit (LString "\""))) (EVar "seg"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"")) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "\""))) (ELit (LString "\\\""))) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "\\"))) (ELit (LString "\\\\"))) (EVar "seg"))) (ELit (LString "\"")))) (EIf (EVar "otherwise") (EVar "seg") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "nameSegments" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "nameSegments" ((PVar "name")) (ELetGroup ((lgb "arr" (clause () (EApp (EVar "stringToChars") (EVar "name")))) (lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "arr")))) (lgb "go" (clause ((PVar "i") (PVar "acc")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "segmentEnd") (EVar "arr")) (EVar "n")) (EVar "i"))) (DoLet false false (PVar "acc2") (EBinOp "::" (EApp (EApp (EApp (EVar "charsText") (EVar "arr")) (EVar "i")) (EVar "j")) (EVar "acc"))) (DoExpr (EIf (EBinOp ">=" (EVar "j") (EVar "n")) (EApp (EVar "reverse") (EVar "acc2")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EVar "acc2")))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EListLit))))
(DTypeSig false "segmentEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "segmentEnd" ((PVar "arr") (PVar "n") (PVar "i")) (ELetGroup ((lgb "plainEnd" (clause ((PVar "j")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "j") (EVar "n")) (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")) (ELit (LChar ".")))) (EApp (EVar "plainEnd") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "j") (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "quotedEnd" (clause ((PVar "j")) (EIf (EBinOp ">=" (EVar "j") (EVar "n")) (EVar "n") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")) (ELit (LChar "\\"))) (EApp (EVar "quotedEnd") (EBinOp "+" (EVar "j") (ELit (LInt 2)))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")) (ELit (LChar "\""))) (EBinOp "+" (EVar "j") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EVar "quotedEnd") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\"")))) (EApp (EVar "quotedEnd") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EVar "plainEnd") (EVar "i")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "noKey" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Member")))))))
(DFunDef false "noKey" ((PVar "arr") (PVar "n") (PVar "at")) (EMatch (EApp (EApp (EApp (EVar "firstEqual") (EVar "arr")) (EVar "n")) (ELit (LInt 0))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "expected '=' in: ")) (EApp (EVar "stringFromChars") (EVar "arr")))))) (arm (PCon "Some" (PVar "e")) () (EBlock (DoLet false false (PVar "text") (EBinOp "|>" (EApp (EApp (EApp (EVar "charsText") (EVar "arr")) (ELit (LInt 0))) (EVar "e")) (EVar "trimAscii"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EVar "at") (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EVar "arr")) (ELit (LChar ".")))) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "dotted key '")) (EVar "text") (ELit (LString "' is not supported: use table headers instead"))))) (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "empty key: write a key before '='"))) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "key '")) (EVar "text") (ELit (LString "' is not a bare key (letters, digits, `_` and `-`): write it in quotes"))))))))))))
(DTypeSig false "firstEqual" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "firstEqual" ((PVar "arr") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "None") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "="))) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "parseKvValue" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Member"))))))))
(DFunDef false "parseKvValue" ((PVar "arr") (PVar "n") (PVar "i") (PVar "key")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "missing value for key: ")) (EVar "key")))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "{"))) (EApp (EApp (EApp (EApp (EVar "parseKvInline") (EVar "arr")) (EVar "n")) (EVar "i")) (EVar "key")) (EIf (EApp (EApp (EApp (EVar "tableArrayAt") (EVar "arr")) (EVar "n")) (EVar "i")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "parseTableArray") (EVar "arr")) (EVar "n")) (EVar "i")) (EApp (EVar "segmentName") (EVar "key")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "members") (PVar "j")) () (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "members"))) (EApp (EApp (EApp (EVar "checkLineConsumed") (EVar "arr")) (EVar "j")) (EVar "key"))))))) (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "map") (ELam ((PVar "read")) (EListLit (ETuple (EApp (EVar "segmentName") (EVar "key")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "read"))))))) (EApp (EApp (EApp (EApp (EVar "parseKvPlain") (EVar "arr")) (EVar "n")) (EVar "i")) (EVar "key"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "parseKvPlain" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "TomlValue"))))))))
(DFunDef false "parseKvPlain" ((PVar "arr") (PVar "n") (PVar "i") (PVar "key")) (EIf (EApp (EApp (EVar "tripleQuoteAt") (EVar "arr")) (EVar "i")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "unsupportedMsg") (EVar "key")) (EApp (EApp (EApp (EVar "restOfLine") (EVar "arr")) (EVar "n")) (EVar "i"))) (ELit (LString "a multi-line string is not read; write it in one basic string, with \\n for each line break")))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\""))) (EApp (EApp (EApp (EVar "parseKvStr") (EVar "arr")) (EVar "i")) (EVar "key")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "["))) (EApp (EApp (EApp (EVar "parseKvArr") (EVar "arr")) (EVar "i")) (EVar "key")) (EIf (EVar "otherwise") (EApp (EApp (EVar "parseKvScalar") (EApp (EApp (EApp (EVar "restOfLine") (EVar "arr")) (EVar "n")) (EVar "i"))) (EVar "key")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "parseKvInline" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Member"))))))))
(DFunDef false "parseKvInline" ((PVar "arr") (PVar "n") (PVar "i") (PVar "key")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "parseInlineTable") (EVar "arr")) (EVar "n")) (EVar "i")) (EApp (EVar "segmentName") (EVar "key")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "members") (PVar "j")) () (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "members"))) (EApp (EApp (EApp (EVar "checkLineConsumed") (EVar "arr")) (EVar "j")) (EVar "key"))))))))
(DTypeSig false "parseInlineTable" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Int"))))))))
(DFunDef false "parseInlineTable" ((PVar "arr") (PVar "n") (PVar "i") (PVar "name")) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n"))) (DoExpr (EIf (EBinOp ">=" (EVar "start") (EVar "n")) (EApp (EVar "Err") (EApp (EVar "unclosedInlineMsg") (EVar "name"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "start")) (EVar "arr")) (ELit (LChar "}"))) (EApp (EVar "Ok") (ETuple (EListLit (ETuple (EVar "name") (EVar "None"))) (EBinOp "+" (EVar "start") (ELit (LInt 1))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "read")) (ETuple (EBinOp "::" (ETuple (EVar "name") (EVar "None")) (EApp (EVar "fst") (EVar "read"))) (EApp (EVar "snd") (EVar "read"))))) (EApp (EApp (EApp (EApp (EApp (EVar "inlineMembers") (EVar "arr")) (EVar "n")) (EVar "start")) (EVar "name")) (EListLit))))))))
(DTypeSig false "tableArrayAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "tableArrayAt" ((PVar "arr") (PVar "n") (PVar "i")) (EBinOp "&&" (EApp (EApp (EApp (EVar "isCharAt") (ELit (LChar "["))) (EVar "arr")) (EVar "i")) (EApp (EApp (EApp (EVar "isCharAt") (ELit (LChar "{"))) (EVar "arr")) (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")))))
(DTypeSig false "parseTableArray" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Int"))))))))
(DFunDef false "parseTableArray" ((PVar "arr") (PVar "n") (PVar "i") (PVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "read")) (ETuple (EBinOp "::" (ETuple (EVar "name") (EVar "None")) (EApp (EVar "fst") (EVar "read"))) (EApp (EVar "snd") (EVar "read"))))) (EApp (EApp (EApp (EApp (EVar "arrayTables") (EVar "arr")) (EVar "n")) (EVar "name")) (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")))))
(DTypeSig false "arrayTables" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Int"))))))))
(DFunDef false "arrayTables" ((PVar "arr") (PVar "n") (PVar "name") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k") (PVar "groups")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Err") (EApp (EVar "unclosedArrayMsg") (EVar "name"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "]"))) (EApp (EVar "Ok") (ETuple (EApp (EDictApp "flat") (EApp (EVar "reverse") (EVar "groups"))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "{"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "parseInlineTable") (EVar "arr")) (EVar "n")) (EVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString ""))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "members") (PVar "j")) () (EApp (EApp (EApp (EVar "afterTable") (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EVar "j")) (EVar "n"))) (EVar "k")) (EBinOp "::" (EVar "members") (EVar "groups"))))))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "array for key '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' holds inline tables and an item that is none (it starts with '"))) (EApp (EVar "$core.display") (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))))) (ELit (LString "')")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (lgb "afterTable" (clause ((PVar "i") (PVar "k") (PVar "groups")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Err") (EApp (EVar "unclosedArrayMsg") (EVar "name"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar ","))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n"))) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "groups")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "]"))) (EApp (EVar "Ok") (ETuple (EApp (EDictApp "flat") (EApp (EVar "reverse") (EVar "groups"))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "expected ',' or ']' in array, found: '")) (EApp (EVar "$core.display") (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))))) (ELit (LString "'")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EApp (EVar "go") (EVar "start")) (ELit (LInt 0))) (EListLit))))
(DTypeSig false "unclosedInlineMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unclosedInlineMsg" ((PVar "name")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "inline table '")) (EVar "name") (ELit (LString "' is not closed: it ends with '}' on the line it starts (TOML 1.0 allows no newline inside the braces)")))))
(DTypeSig false "inlineMembers" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Member"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Int")))))))))
(DFunDef false "inlineMembers" ((PVar "arr") (PVar "n") (PVar "i") (PVar "name") (PVar "groups")) (EMatch (EApp (EApp (EApp (EVar "readKey") (EVar "arr")) (EVar "n")) (EVar "i")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "noMemberKey") (EVar "arr")) (EVar "n")) (EVar "i")) (EVar "name")))) (arm (PCon "Ok" (PCon "Some" (PTuple (PVar "seg") (PVar "j")))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlineMember") (EVar "arr")) (EVar "n")) (EVar "seg")) (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EVar "j")) (EVar "n"))) (EVar "name")) (EVar "groups")))))
(DTypeSig false "noMemberKey" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "noMemberKey" ((PVar "arr") (PVar "n") (PVar "i") (PVar "name")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "unclosedInlineMsg") (EVar "name")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "="))) (ELit (LString "empty key: write a key before '='")) (EIf (EVar "otherwise") (EApp (EVar "stringConcat") (EListLit (ELit (LString "expected a key in the inline table '")) (EVar "name") (ELit (LString "', found: '")) (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (ELit (LString "'")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "inlineMember" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Member"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Int"))))))))))
(DFunDef false "inlineMember" ((PVar "arr") (PVar "n") (PVar "seg") (PVar "at") (PVar "name") (PVar "groups")) (EIf (EBinOp "==" (EVar "seg") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "empty key: write a key before '='"))) (EIf (EBinOp ">=" (EVar "at") (EVar "n")) (EApp (EVar "Err") (EApp (EVar "unclosedInlineMsg") (EVar "name"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EVar "arr")) (ELit (LChar "."))) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "key '")) (EVar "seg") (ELit (LString "' in the inline table '")) (EVar "name") (ELit (LString "' is followed by '.': a dotted key is not supported, nest a table instead"))))) (EIf (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EVar "arr")) (ELit (LChar "="))) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "expected '=' after key '")) (EVar "seg") (ELit (LString "' in the inline table '")) (EVar "name") (ELit (LString "'"))))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlineValue") (EVar "arr")) (EVar "n")) (EApp (EApp (EVar "qualifyKey") (EVar "name")) (EApp (EVar "segmentName") (EVar "seg")))) (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EVar "n"))) (EVar "name")) (EVar "groups")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "inlineValue" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Member"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Int"))))))))))
(DFunDef false "inlineValue" ((PVar "arr") (PVar "n") (PVar "member") (PVar "i") (PVar "name") (PVar "groups")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Err") (EApp (EVar "unclosedInlineMsg") (EVar "name"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "{"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "parseInlineTable") (EVar "arr")) (EVar "n")) (EVar "i")) (EVar "member"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "members") (PVar "j")) () (EApp (EApp (EApp (EApp (EApp (EVar "inlineAfter") (EVar "arr")) (EVar "n")) (EVar "j")) (EVar "name")) (EBinOp "::" (EVar "members") (EVar "groups"))))))) (EIf (EApp (EApp (EApp (EVar "tableArrayAt") (EVar "arr")) (EVar "n")) (EVar "i")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "parseTableArray") (EVar "arr")) (EVar "n")) (EVar "i")) (EVar "member"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "members") (PVar "j")) () (EApp (EApp (EApp (EApp (EApp (EVar "inlineAfter") (EVar "arr")) (EVar "n")) (EVar "j")) (EVar "name")) (EBinOp "::" (EVar "members") (EVar "groups"))))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\""))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "parseQuotedStr") (EVar "member")) (EVar "arr")) (EVar "i"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "s") (PVar "j")) () (EApp (EApp (EApp (EApp (EApp (EVar "inlineAfter") (EVar "arr")) (EVar "n")) (EVar "j")) (EVar "name")) (EBinOp "::" (EListLit (ETuple (EVar "member") (EApp (EVar "Some") (EApp (EVar "TString") (EVar "s"))))) (EVar "groups"))))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "["))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "parseArrayValue") (EVar "member")) (EVar "arr")) (EVar "i"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "xs") (PVar "j")) () (EApp (EApp (EApp (EApp (EApp (EVar "inlineAfter") (EVar "arr")) (EVar "n")) (EVar "j")) (EVar "name")) (EBinOp "::" (EListLit (ETuple (EVar "member") (EApp (EVar "Some") (EApp (EVar "TArray") (EVar "xs"))))) (EVar "groups"))))))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlineScalar") (EVar "arr")) (EVar "n")) (EVar "member")) (EVar "i")) (EVar "name")) (EVar "groups")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "inlineScalar" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Member"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Int"))))))))))
(DFunDef false "inlineScalar" ((PVar "arr") (PVar "n") (PVar "member") (PVar "i") (PVar "name") (PVar "groups")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "valueEnd") (EVar "arr")) (EVar "n")) (EVar "i"))) (DoExpr (EIf (EBinOp "==" (EVar "j") (EVar "i")) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "missing value for key: ")) (EVar "member")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseKvScalar") (EApp (EApp (EApp (EVar "charsText") (EVar "arr")) (EVar "i")) (EVar "j"))) (EVar "member"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "v")) () (EApp (EApp (EApp (EApp (EApp (EVar "inlineAfter") (EVar "arr")) (EVar "n")) (EVar "j")) (EVar "name")) (EBinOp "::" (EListLit (ETuple (EVar "member") (EApp (EVar "Some") (EVar "v")))) (EVar "groups")))))))))))
(DTypeSig false "valueEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "valueEnd" ((PVar "arr") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EApp (EVar "endsValue") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EVar "i") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "endsValue" (clause ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "c") (ELit (LChar "\t")))) (EBinOp "==" (EVar "c") (ELit (LChar ",")))) (EBinOp "==" (EVar "c") (ELit (LChar "}"))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "inlineAfter" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Member"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Int")))))))))
(DFunDef false "inlineAfter" ((PVar "arr") (PVar "n") (PVar "j") (PVar "name") (PVar "groups")) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EVar "j")) (EVar "n"))) (DoExpr (EIf (EBinOp ">=" (EVar "k") (EVar "n")) (EApp (EVar "Err") (EApp (EVar "unclosedInlineMsg") (EVar "name"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr")) (ELit (LChar "}"))) (EApp (EVar "Ok") (ETuple (EApp (EDictApp "flat") (EApp (EVar "reverse") (EVar "groups"))) (EBinOp "+" (EVar "k") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr")) (ELit (LChar ","))) (EApp (EApp (EApp (EApp (EApp (EVar "inlineNext") (EVar "arr")) (EVar "n")) (EApp (EApp (EApp (EVar "skipSpaces") (EVar "arr")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "n"))) (EVar "name")) (EVar "groups")) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "expected ',' or '}' in the inline table '")) (EVar "name") (ELit (LString "', found: '")) (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr"))) (ELit (LString "'")))))))))))
(DTypeSig false "inlineNext" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Member"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Int")))))))))
(DFunDef false "inlineNext" ((PVar "arr") (PVar "n") (PVar "i") (PVar "name") (PVar "groups")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Err") (EApp (EVar "unclosedInlineMsg") (EVar "name"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "}"))) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "inline table '")) (EVar "name") (ELit (LString "' ends with a comma: TOML 1.0 allows no ',' before '}'"))))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "inlineMembers") (EVar "arr")) (EVar "n")) (EVar "i")) (EVar "name")) (EVar "groups")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "checkLineConsumed" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "checkLineConsumed" ((PVar "arr") (PVar "j") (PVar "key")) (EBlock (DoLet false false (PVar "trailing") (EApp (EApp (EApp (EVar "restOfLine") (EVar "arr")) (EApp (EVar "arrayLength") (EVar "arr"))) (EVar "j"))) (DoExpr (EIf (EBinOp "==" (EVar "trailing") (ELit (LString ""))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "trailing content after value for key '")) (EVar "key") (ELit (LString "': ")) (EVar "trailing"))))))))
(DTypeSig false "parseKvStr" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "TomlValue")))))))
(DFunDef false "parseKvStr" ((PVar "arr") (PVar "i") (PVar "key")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "parseQuotedStr") (EVar "key")) (EVar "arr")) (EVar "i"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "s") (PVar "j")) () (EApp (EApp (EMethodRef "map") (ELam (PWild) (ETuple (EVar "key") (EApp (EVar "TString") (EVar "s"))))) (EApp (EApp (EApp (EVar "checkLineConsumed") (EVar "arr")) (EVar "j")) (EVar "key"))))))))
(DTypeSig false "parseKvArr" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "TomlValue")))))))
(DFunDef false "parseKvArr" ((PVar "arr") (PVar "i") (PVar "key")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "parseArrayValue") (EVar "key")) (EVar "arr")) (EVar "i"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "xs") (PVar "j")) () (EApp (EApp (EMethodRef "map") (ELam (PWild) (ETuple (EVar "key") (EApp (EVar "TArray") (EVar "xs"))))) (EApp (EApp (EApp (EVar "checkLineConsumed") (EVar "arr")) (EVar "j")) (EVar "key"))))))))
(DTypeSig false "tripleQuoteAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "tripleQuoteAt" ((PVar "arr") (PVar "i")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EApp (EVar "isCharAt") (ELit (LChar "\""))) (EVar "arr")) (EVar "i")) (EApp (EApp (EApp (EVar "isCharAt") (ELit (LChar "\""))) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "isCharAt") (ELit (LChar "\""))) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 2))))))
(DTypeSig false "unsupportedMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "unsupportedMsg" ((PVar "key") (PVar "tok") (PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unsupported value for key '")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EVar "tok"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")"))))
(DTypeSig false "restOfLine" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "restOfLine" ((PVar "arr") (PVar "n") (PVar "i")) (EBinOp "|>" (EApp (EApp (EApp (EVar "charsText") (EVar "arr")) (EVar "i")) (EVar "n")) (EVar "trimAscii")))
(DTypeSig false "parseKvScalar" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "TomlValue"))))))
(DFunDef false "parseKvScalar" ((PVar "tok") (PVar "key")) (EIf (EBinOp "==" (EVar "tok") (ELit (LString "true"))) (EApp (EVar "Ok") (ETuple (EVar "key") (EApp (EVar "TBool") (EVar "True")))) (EIf (EBinOp "==" (EVar "tok") (ELit (LString "false"))) (EApp (EVar "Ok") (ETuple (EVar "key") (EApp (EVar "TBool") (EVar "False")))) (EIf (EApp (EVar "hasLeadingZero") (EVar "tok")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "unsupportedMsg") (EVar "key")) (EVar "tok")) (EApp (EVar "unreadForm") (EVar "tok")))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "Int.parse") (EVar "tok")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (ETuple (EVar "key") (EApp (EVar "TInt") (EVar "n"))))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "unsupportedMsg") (EVar "key")) (EVar "tok")) (EApp (EVar "unreadForm") (EVar "tok")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "hasLeadingZero" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasLeadingZero" ((PVar "tok")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EApp (EVar "withoutSign") (EVar "tok")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EApp (EVar "isCharAt") (ELit (LChar "0"))) (EVar "chars")) (ELit (LInt 0))) (EApp (EApp (EVar "digitAt") (EVar "chars")) (ELit (LInt 1)))) (EApp (EApp (EDictApp "all") (EVar "isDigit")) (EVar "chars"))))))
(DTypeSig false "withoutSign" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "withoutSign" ((PVar "tok")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "+"))) (EVar "tok")) (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "tok"))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "tok")) (EVar "tok")))
(DTypeSig false "unreadForm" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unreadForm" ((PVar "tok")) (EBlock (DoLet false false (PVar "body") (EApp (EVar "withoutSign") (EVar "tok"))) (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "body"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "'"))) (EVar "tok")) (ELit (LString "a literal string is not read; write it in double quotes, escaping each \\ and \"")) (EIf (EApp (EVar "hasLeadingZero") (EVar "tok")) (ELit (LString "an integer has no leading zeros in TOML; quote it to carry its text")) (EIf (EBinOp "&&" (EApp (EApp (EVar "digitAt") (EVar "chars")) (ELit (LInt 0))) (EApp (EApp (EDictApp "all") (EVar "isDigit")) (EVar "chars"))) (ELit (LString "an integer outside -4611686018427387904 to 4611686018427387903 is not read")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "0x"))) (EVar "body")) (EApp (EApp (EVar "startsWith") (ELit (LString "0o"))) (EVar "body"))) (EApp (EApp (EVar "startsWith") (ELit (LString "0b"))) (EVar "body"))) (ELit (LString "a hexadecimal, octal or binary integer is not read; write it in decimal")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "digitAt") (EVar "chars")) (ELit (LInt 0))) (EApp (EApp (EDictApp "all") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "isDigit") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))) (EVar "chars"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "_"))))) (EVar "chars"))) (ELit (LString "an integer with `_` between its digits is not read; write it without the `_`")) (EIf (EApp (EVar "dateShaped") (EVar "chars")) (ELit (LString "a date or a time is not read; quote it to carry its text")) (EIf (EApp (EApp (EVar "floatShaped") (EVar "body")) (EVar "chars")) (ELit (LString "a float is not read; quote it to carry its text")) (ELit (LString "expected a quoted string, a string array, an integer, or true/false"))))))))))))
(DTypeSig false "digitAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "digitAt" ((PVar "arr") (PVar "i")) (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))))
(DTypeSig false "isCharAt" (TyFun (TyCon "Char") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "isCharAt" ((PVar "c") (PVar "arr") (PVar "i")) (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (EVar "c"))))
(DTypeSig false "dateShaped" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Bool")))
(DFunDef false "dateShaped" ((PVar "arr")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "digitAt") (EVar "arr")) (ELit (LInt 0))) (EApp (EApp (EVar "digitAt") (EVar "arr")) (ELit (LInt 1)))) (EBinOp "||" (EApp (EApp (EApp (EVar "isCharAt") (ELit (LChar ":"))) (EVar "arr")) (ELit (LInt 2))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "digitAt") (EVar "arr")) (ELit (LInt 2))) (EApp (EApp (EVar "digitAt") (EVar "arr")) (ELit (LInt 3)))) (EApp (EApp (EApp (EVar "isCharAt") (ELit (LChar "-"))) (EVar "arr")) (ELit (LInt 4)))))))
(DTypeSig false "floatShaped" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Bool"))))
(DFunDef false "floatShaped" ((PVar "body") (PVar "arr")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "body") (ELit (LString "inf"))) (EBinOp "==" (EVar "body") (ELit (LString "nan")))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "digitAt") (EVar "arr")) (ELit (LInt 0))) (EApp (EApp (EDictApp "all") (EVar "isFloatChar")) (EVar "arr"))) (EApp (EVar "not") (EApp (EApp (EDictApp "all") (EVar "isDigit")) (EVar "arr"))))))
(DTypeSig false "isFloatChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isFloatChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isDigit") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar ".")))) (EBinOp "==" (EVar "c") (ELit (LChar "e")))) (EBinOp "==" (EVar "c") (ELit (LChar "E")))) (EBinOp "==" (EVar "c") (ELit (LChar "+")))) (EBinOp "==" (EVar "c") (ELit (LChar "-")))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))
(DData Private "Header" () ((variant "HTable" (ConPos (TyCon "Int") (TyCon "String"))) (variant "HArrayTable" (ConPos (TyCon "Int") (TyCon "String")))) ())
(DTypeAlias false "Entry" () (TyTuple (TyCon "Int") (TyCon "String") (TyApp (TyCon "Option") (TyCon "TomlValue"))))
(DTypeSig false "bracketed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "bracketed" ((PVar "open") (PVar "close") (PVar "s")) (EIf (EBinOp "<=" (EApp (EVar "stringLength") (EVar "s")) (EBinOp "+" (EApp (EVar "stringLength") (EVar "open")) (EApp (EVar "stringLength") (EVar "close")))) (EVar "None") (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "open")) (EVar "s")) (EApp (EApp (EVar "endsWith") (EVar "close")) (EVar "s"))) (EApp (EVar "Some") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "s") (EApp (EVar "take") (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (EApp (EVar "stringLength") (EVar "close"))))) (EApp (EVar "drop") (EApp (EVar "stringLength") (EVar "open")))) (EVar "trimAscii"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "parseHeader" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Header"))))))
(DFunDef false "parseHeader" ((PVar "ln") (PVar "s")) (EMatch (EApp (EApp (EApp (EVar "bracketed") (ELit (LString "[["))) (ELit (LString "]]"))) (EVar "s")) (arm (PCon "Some" (PVar "name")) () (EApp (EVar "Some") (EApp (EApp (EMethodRef "map") (EApp (EVar "HArrayTable") (EVar "ln"))) (EApp (EVar "tableName") (EVar "name"))))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "HTable") (EVar "ln"))) (EApp (EVar "tableName") (EVar "name"))))) (EApp (EApp (EApp (EVar "bracketed") (ELit (LString "["))) (ELit (LString "]"))) (EVar "s"))))))
(DTypeSig false "tableName" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "tableName" ((PVar "text")) (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EApp (EVar "Ok") (ELit (LString ""))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "tableSegments") (EApp (EVar "stringToChars") (EVar "text"))) (EVar "text")) (ELit (LInt 0))) (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "tableSegments" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "tableSegments" ((PVar "arr") (PVar "text") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "arr")))) (lgb "go" (clause ((PVar "i") (PVar "acc")) (EMatch (EApp (EApp (EApp (EVar "readKey") (EVar "arr")) (EVar "n")) (EApp (EApp (EApp (EVar "skipWhite") (EVar "arr")) (EVar "i")) (EVar "n"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Err") (EApp (EVar "badTableName") (EVar "text")))) (arm (PCon "Ok" (PCon "Some" (PTuple (PVar "seg") (PVar "j")))) () (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "skipWhite") (EVar "arr")) (EVar "j")) (EVar "n"))) (DoExpr (EIf (EBinOp "==" (EVar "seg") (ELit (LString ""))) (EApp (EVar "Err") (EApp (EVar "badTableName") (EVar "text"))) (EIf (EBinOp ">=" (EVar "next") (EVar "n")) (EApp (EVar "Ok") (EApp (EVar "stringConcat") (EApp (EVar "reverse") (EBinOp "::" (EApp (EVar "segmentName") (EVar "seg")) (EVar "acc"))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "next")) (EVar "arr")) (ELit (LChar "."))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "next") (ELit (LInt 1)))) (EBinOp "::" (ELit (LString ".")) (EBinOp "::" (EApp (EVar "segmentName") (EVar "seg")) (EVar "acc")))) (EApp (EVar "Err") (EApp (EVar "badTableName") (EVar "text"))))))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "badTableName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "badTableName" ((PVar "text")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "table name '")) (EVar "text") (ELit (LString "' is not a TOML table name: each segment is a bare key (letters, digits, `_` and `-`) or a quoted one, and none is empty")))))
(DTypeSig false "qualifyKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "qualifyKey" ((PVar "section") (PVar "key")) (EIf (EBinOp "==" (EVar "section") (ELit (LString ""))) (EVar "key") (EIf (EVar "otherwise") (EApp (EVar "stringConcat") (EListLit (EVar "section") (ELit (LString ".")) (EVar "key"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inLastElement" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyCon "String"))))
(DFunDef false "inLastElement" ((PVar "name") (PVar "counts")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "before")) (EVar "before")) (clause ((PList (PVar "own")) (PVar "before")) (EApp (EApp (EVar "qualifyKey") (EVar "before")) (EVar "own"))) (clause ((PCons (PVar "segment") (PVar "rest")) (PVar "before")) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "qualifyKey") (EVar "before")) (EVar "segment"))) (DoLet false false (PVar "seen") (EApp (EApp (EVar "seenCount") (EVar "here")) (EVar "counts"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EIf (EBinOp ">" (EVar "seen") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "here"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EBinOp "-" (EVar "seen") (ELit (LInt 1))))) (ELit (LString ""))) (EVar "here")))))))) (EApp (EApp (EVar "go") (EApp (EVar "nameSegments") (EVar "name"))) (ELit (LString "")))))
(DTypeSig false "seenCount" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "seenCount" ((PVar "name") (PVar "counts")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "get") (EVar "name")) (EVar "counts"))))
(DTypeSig false "bumpCount" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "bumpCount" ((PVar "name") (PVar "counts")) (EApp (EApp (EApp (EApp (EVar "insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "name")) (ELit (LInt 1))) (EVar "counts")))
(DTypeSig false "atLine" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "atLine" ((PVar "n") (PVar "msg")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))
(DTypeSig false "parseLinesAcc" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Header")) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Header")) (TyApp (TyCon "List") (TyCon "Entry")))))))))))
(DFunDef false "parseLinesAcc" (PWild (PList) PWild PWild (PVar "headers") (PVar "acc")) (EApp (EVar "Ok") (ETuple (EApp (EVar "reverse") (EVar "headers")) (EApp (EVar "reverse") (EVar "acc")))))
(DFunDef false "parseLinesAcc" ((PVar "ln") (PCons (PVar "l") PWild) PWild PWild PWild PWild) (EMatch (EApp (EVar "commentControl") (EVar "l")) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "Err") (EApp (EApp (EVar "atLine") (EVar "ln")) (EBinOp "++" (EBinOp "++" (ELit (LString "raw control character ")) (EApp (EVar "$core.display") (EApp (EVar "describeChar") (EVar "c")))) (ELit (LString " in a comment is not allowed in TOML")))))) (arm (PVar "$guard$miss") () (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "parseLinesAcc" ((PVar "ln") (PCons (PVar "l") (PVar "ls")) (PVar "section") (PVar "counts") (PVar "headers") (PVar "acc")) (EBlock (DoLet false false (PVar "trimmed") (EApp (EVar "trimAscii") (EApp (EVar "stripComment") (EVar "l")))) (DoExpr (EIf (EBinOp "==" (EVar "trimmed") (ELit (LString ""))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseLinesAcc") (EBinOp "+" (EVar "ln") (ELit (LInt 1)))) (EVar "ls")) (EVar "section")) (EVar "counts")) (EVar "headers")) (EVar "acc")) (EMatch (EApp (EApp (EVar "parseHeader") (EVar "ln")) (EVar "trimmed")) (arm (PCon "Some" (PCon "Err" (PVar "e"))) () (EApp (EVar "Err") (EApp (EApp (EVar "atLine") (EVar "ln")) (EVar "e")))) (arm (PCon "Some" (PCon "Ok" (PCon "HTable" PWild (PVar "written")))) () (EBlock (DoLet false false (PVar "hdr") (EApp (EApp (EVar "inLastElement") (EVar "written")) (EVar "counts"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseLinesAcc") (EBinOp "+" (EVar "ln") (ELit (LInt 1)))) (EVar "ls")) (EVar "hdr")) (EVar "counts")) (EBinOp "::" (EApp (EApp (EVar "HTable") (EVar "ln")) (EVar "hdr")) (EVar "headers"))) (EVar "acc"))))) (arm (PCon "Some" (PCon "Ok" (PCon "HArrayTable" PWild (PVar "written")))) () (EBlock (DoLet false false (PVar "hdr") (EApp (EApp (EVar "inLastElement") (EVar "written")) (EVar "counts"))) (DoLet false false (PVar "idx") (EApp (EApp (EVar "seenCount") (EVar "hdr")) (EVar "counts"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseLinesAcc") (EBinOp "+" (EVar "ln") (ELit (LInt 1)))) (EVar "ls")) (EApp (EVar "stringConcat") (EListLit (EVar "hdr") (ELit (LString ".")) (EApp (EVar "intToString") (EVar "idx"))))) (EApp (EApp (EVar "bumpCount") (EVar "hdr")) (EVar "counts"))) (EBinOp "::" (EApp (EApp (EVar "HArrayTable") (EVar "ln")) (EVar "hdr")) (EVar "headers"))) (EVar "acc"))))) (arm (PCon "None") () (EMatch (EApp (EVar "parseKv") (EVar "trimmed")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "atLine") (EVar "ln")) (EVar "e")))) (arm (PCon "Ok" (PVar "members")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseLinesAcc") (EBinOp "+" (EVar "ln") (ELit (LInt 1)))) (EVar "ls")) (EVar "section")) (EVar "counts")) (EVar "headers")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "rest") (PVar "member")) (EBinOp "::" (ETuple (EVar "ln") (EApp (EApp (EVar "qualifyKey") (EVar "section")) (EApp (EVar "fst") (EVar "member"))) (EApp (EVar "snd") (EVar "member"))) (EVar "rest")))) (EVar "acc")) (EVar "members")))))))))))
(DTypeSig false "repeatReason" (TyFun (TyApp (TyCon "List") (TyCon "Header")) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "repeatReason" ((PVar "headers") (PVar "entries")) (EApp (EApp (EMethodRef "orElseWith") (EApp (EApp (EMethodRef "orElseWith") (EApp (EApp (EApp (EApp (EVar "repeatedTable") (EVar "headers")) (EVar "Map.empty")) (EVar "Map.empty")) (EVar "Map.empty"))) (ELam (PWild) (EApp (EApp (EVar "firstRepeat") (EVar "entries")) (EVar "Map.empty"))))) (ELam (PWild) (EApp (EApp (EVar "keyAsTable") (EVar "headers")) (EApp (EApp (EVar "keyLines") (EVar "entries")) (EVar "Map.empty"))))))
(DTypeSig false "keyLines" (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "keyLines" ((PList) (PVar "seen")) (EVar "seen"))
(DFunDef false "keyLines" ((PCons (PTuple (PVar "ln") (PVar "name") PWild) (PVar "rest")) (PVar "seen")) (EApp (EApp (EVar "keyLines") (EVar "rest")) (EApp (EApp (EApp (EVar "insert") (EVar "name")) (EVar "ln")) (EVar "seen"))))
(DTypeSig false "keyAsTable" (TyFun (TyApp (TyCon "List") (TyCon "Header")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "keyAsTable" ((PList) PWild) (EVar "None"))
(DFunDef false "keyAsTable" ((PCons (PVar "header") (PVar "rest")) (PVar "keys")) (EBlock (DoLet false false (PTuple (PVar "ln") (PVar "table")) (EApp (EVar "headerAt") (EVar "header"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "keyOnPath") (EApp (EVar "nameSegments") (EVar "table"))) (ELit (LString ""))) (EVar "keys")) (arm (PCon "Some" (PTuple (PVar "key") (PVar "first"))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "keyAndTable") (EVar "key")) (EVar "table")) (EVar "first")) (EVar "ln")))) (arm (PCon "None") () (EApp (EApp (EVar "keyAsTable") (EVar "rest")) (EVar "keys")))))))
(DTypeSig false "headerAt" (TyFun (TyCon "Header") (TyTuple (TyCon "Int") (TyCon "String"))))
(DFunDef false "headerAt" ((PCon "HTable" (PVar "ln") (PVar "name"))) (ETuple (EVar "ln") (EVar "name")))
(DFunDef false "headerAt" ((PCon "HArrayTable" (PVar "ln") (PVar "name"))) (ETuple (EVar "ln") (EVar "name")))
(DTypeSig false "keyOnPath" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "keyOnPath" ((PList) PWild PWild) (EVar "None"))
(DFunDef false "keyOnPath" ((PCons (PVar "segment") (PVar "rest")) (PVar "before") (PVar "keys")) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "qualifyKey") (EVar "before")) (EVar "segment"))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "here")) (EVar "keys")) (arm (PCon "Some" (PVar "first")) () (EApp (EVar "Some") (ETuple (EVar "here") (EVar "first")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "keyOnPath") (EVar "rest")) (EVar "here")) (EVar "keys")))))))
(DTypeSig false "firstRepeat" (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "firstRepeat" ((PList) PWild) (EVar "None"))
(DFunDef false "firstRepeat" ((PCons (PTuple (PVar "ln") (PVar "name") PWild) (PVar "rest")) (PVar "seen")) (EMatch (EApp (EApp (EVar "get") (EVar "name")) (EVar "seen")) (arm (PCon "Some" (PVar "first")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "keyTwice") (EVar "name")) (EVar "ln")) (EVar "first")))) (arm (PCon "None") () (EApp (EApp (EVar "firstRepeat") (EVar "rest")) (EApp (EApp (EApp (EVar "insert") (EVar "name")) (EVar "ln")) (EVar "seen"))))))
(DTypeSig false "repeatedTable" (TyFun (TyApp (TyCon "List") (TyCon "Header")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "repeatedTable" ((PList) PWild PWild PWild) (EVar "None"))
(DFunDef false "repeatedTable" ((PCons (PCon "HTable" PWild (PLit (LString ""))) (PVar "rest")) (PVar "tables") (PVar "arrays") (PVar "holders")) (EApp (EApp (EApp (EApp (EVar "repeatedTable") (EVar "rest")) (EVar "tables")) (EVar "arrays")) (EVar "holders")))
(DFunDef false "repeatedTable" ((PCons (PCon "HTable" (PVar "ln") (PVar "name")) (PVar "rest")) (PVar "tables") (PVar "arrays") (PVar "holders")) (EMatch (EApp (EApp (EVar "get") (EVar "name")) (EVar "arrays")) (arm (PCon "Some" (PVar "first")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "tableAndArray") (EVar "name")) (EVar "ln")) (EVar "first")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "get") (EVar "name")) (EVar "tables")) (arm (PCon "Some" (PVar "first")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "tableTwice") (EVar "name")) (EApp (EApp (EVar "enclosingArray") (EVar "name")) (EVar "arrays"))) (EVar "ln")) (EVar "first")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "repeatedTable") (EVar "rest")) (EApp (EApp (EApp (EVar "insert") (EVar "name")) (EVar "ln")) (EVar "tables"))) (EVar "arrays")) (EApp (EApp (EApp (EVar "withHolders") (EVar "ln")) (EVar "name")) (EVar "holders"))))))))
(DFunDef false "repeatedTable" ((PCons (PCon "HArrayTable" (PVar "ln") (PVar "name")) (PVar "rest")) (PVar "tables") (PVar "arrays") (PVar "holders")) (EIf (EApp (EApp (EVar "has") (EVar "name")) (EVar "arrays")) (EApp (EApp (EApp (EApp (EVar "repeatedTable") (EVar "rest")) (EVar "tables")) (EVar "arrays")) (EVar "holders")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "get") (EVar "name")) (EVar "tables")) (arm (PCon "Some" (PVar "first")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "tableAndArray") (EVar "name")) (EVar "ln")) (EVar "first")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "get") (EVar "name")) (EVar "holders")) (arm (PCon "Some" (PVar "first")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "holderAndArray") (EVar "name")) (EVar "ln")) (EVar "first")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "repeatedTable") (EVar "rest")) (EVar "tables")) (EApp (EApp (EApp (EVar "insert") (EVar "name")) (EVar "ln")) (EVar "arrays"))) (EApp (EApp (EApp (EVar "withHolders") (EVar "ln")) (EVar "name")) (EVar "holders"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "withHolders" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "withHolders" ((PVar "ln") (PVar "name")) (ELetGroup ((lgb "go" (clause ((PList) PWild (PVar "holders")) (EVar "holders")) (clause ((PList PWild) PWild (PVar "holders")) (EVar "holders")) (clause ((PCons (PVar "segment") (PVar "rest")) (PVar "before") (PVar "holders")) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "qualifyKey") (EVar "before")) (EVar "segment"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "here")) (EIf (EApp (EApp (EVar "has") (EVar "here")) (EVar "holders")) (EVar "holders") (EApp (EApp (EApp (EVar "insert") (EVar "here")) (EVar "ln")) (EVar "holders"))))))))) (EApp (EApp (EVar "go") (EApp (EVar "nameSegments") (EVar "name"))) (ELit (LString "")))))
(DTypeSig false "enclosingArray" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "enclosingArray" ((PVar "name") (PVar "arrays")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EVar "None")) (clause ((PList PWild) PWild) (EVar "None")) (clause ((PCons (PVar "segment") (PVar "rest")) (PVar "before")) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "qualifyKey") (EVar "before")) (EVar "segment"))) (DoExpr (EIf (EApp (EApp (EVar "has") (EVar "here")) (EVar "arrays")) (EApp (EVar "Some") (EVar "here")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "here")))))))) (EApp (EApp (EVar "go") (EApp (EVar "nameSegments") (EVar "name"))) (ELit (LString "")))))
(DTypeSig false "keyTwice" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "keyTwice" ((PVar "key") (PVar "ln") (PVar "first")) (EIf (EBinOp "==" (EVar "ln") (EVar "first")) (EApp (EApp (EVar "atLine") (EVar "ln")) (EBinOp "++" (EBinOp "++" (ELit (LString "key '")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "' is defined twice on this line; an inline table defines each member once")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "atLine") (EVar "ln")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "key '")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "' is defined twice (first on line "))) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "); a TOML document defines a key once")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "tableTwice" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "tableTwice" ((PVar "name") (PCon "None") (PVar "ln") (PVar "first")) (EApp (EApp (EVar "atLine") (EVar "ln")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "table '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is opened twice (first on line "))) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString ") (`["))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "]`); a TOML document opens a table once, and an array of tables is written `[["))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "]]`")))))
(DFunDef false "tableTwice" ((PVar "name") (PCon "Some" (PVar "array")) (PVar "ln") (PVar "first")) (EApp (EApp (EVar "atLine") (EVar "ln")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "table '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is opened twice in one element of `[["))) (EApp (EVar "$core.display") (EVar "array"))) (ELit (LString "]]` (first on line "))) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "); an element opens each of its tables once")))))
(DTypeSig false "keyAndTable" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "keyAndTable" ((PVar "key") (PVar "table") (PVar "keyLine") (PVar "tableLine")) (EApp (EApp (EVar "atLine") (EApp (EApp (EMethodRef "max") (EVar "keyLine")) (EVar "tableLine"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "' is written as a key on line "))) (EApp (EVar "$core.display") (EVar "keyLine"))) (ELit (LString " and as the table `"))) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "` on line "))) (EApp (EVar "$core.display") (EVar "tableLine"))) (ELit (LString "; a TOML document gives a name one meaning")))))
(DTypeSig false "tableAndArray" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "tableAndArray" ((PVar "name") (PVar "ln") (PVar "first")) (EApp (EApp (EVar "atLine") (EVar "ln")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is opened both as a table (`["))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "]`) and as an array of tables (`[["))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "]]`) (first on line "))) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "); a TOML document uses one form for a name")))))
(DTypeSig false "holderAndArray" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "holderAndArray" ((PVar "name") (PVar "ln") (PVar "first")) (EApp (EApp (EVar "atLine") (EVar "ln")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is opened as an array of tables (`[["))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "]]`), but the header on line "))) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " makes it a table; a TOML document uses one form for a name")))))
(DTypeSig false "entryPairs" (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue")))))
(DFunDef false "entryPairs" ((PVar "entries")) (EApp (EApp (EMethodRef "filterMap") (EVar "entryPair")) (EVar "entries")))
(DTypeSig false "entryPair" (TyFun (TyCon "Entry") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "TomlValue")))))
(DFunDef false "entryPair" ((PTuple PWild (PVar "k") (PVar "v"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "value")) (ETuple (EVar "k") (EVar "value")))) (EVar "v")))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Toml"))))
(DFunDef false "parse" ((PVar "s")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "read")) (EApp (EVar "Toml") (EApp (EVar "entryPairs") (EApp (EVar "snd") (EVar "read")))))) (EApp (EVar "readOnce") (EVar "s"))))
(DTypeSig false "readOnce" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Header")) (TyApp (TyCon "List") (TyCon "Entry"))))))
(DFunDef false "readOnce" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readDocument") (EVar "s"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "headers") (PVar "entries")) () (EMatch (EApp (EApp (EVar "repeatReason") (EVar "headers")) (EVar "entries")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Err") (EVar "why"))) (arm (PCon "None") () (EApp (EVar "Ok") (ETuple (EVar "headers") (EVar "entries"))))))))))
(DTypeSig false "readDocument" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Header")) (TyApp (TyCon "List") (TyCon "Entry"))))))
(DFunDef false "readDocument" ((PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "﻿"))) (EVar "s")) (EApp (EVar "Err") (EApp (EApp (EVar "atLine") (ELit (LInt 1))) (ELit (LString "the document starts with a byte order mark (U+FEFF), which an editor does not show and TOML does not allow; save the file without it")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseLinesAcc") (ELit (LInt 1))) (EApp (EVar "lines") (EVar "s"))) (ELit (LString ""))) (EVar "Map.empty")) (EListLit)) (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "tableNames" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "tableNames" ((PVar "s")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "read")) (EApp (EApp (EVar "headerNames") (EVar "Map.empty")) (EApp (EVar "fst") (EVar "read"))))) (EApp (EVar "readOnce") (EVar "s"))))
(DTypeSig false "headerNames" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Header")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "headerNames" (PWild (PList)) (EListLit))
(DFunDef false "headerNames" ((PVar "counts") (PCons (PCon "HTable" PWild (PVar "name")) (PVar "rest"))) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "headerNames") (EVar "counts")) (EVar "rest"))))
(DFunDef false "headerNames" ((PVar "counts") (PCons (PCon "HArrayTable" PWild (PVar "name")) (PVar "rest"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EApp (EVar "seenCount") (EVar "name")) (EVar "counts")))) (ELit (LString ""))) (EApp (EApp (EVar "headerNames") (EApp (EApp (EVar "bumpCount") (EVar "name")) (EVar "counts"))) (EVar "rest"))))
(DTypeSig true "parseKeepingRepeats" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Toml"))))
(DFunDef false "parseKeepingRepeats" ((PVar "s")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "read")) (EApp (EVar "Toml") (EApp (EVar "entryPairs") (EApp (EVar "snd") (EVar "read")))))) (EApp (EVar "readDocument") (EVar "s"))))
(DTypeSig true "keySegments" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "keySegments" ((PVar "name")) (EApp (EApp (EMethodRef "map") (EVar "unquotedSegment")) (EApp (EVar "nameSegments") (EVar "name"))))
(DTypeSig false "unquotedSegment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unquotedSegment" ((PVar "seg")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "\""))) (EVar "seg")) (EApp (EApp (EVar "endsWith") (ELit (LString "\""))) (EVar "seg"))) (EBinOp ">=" (EApp (EVar "stringLength") (EVar "seg")) (ELit (LInt 2)))) (EApp (EApp (EVar "unescaped") (EApp (EVar "stringToChars") (EVar "seg"))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "seg")) (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "seg") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "unescaped" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "unescaped" ((PVar "arr") (PVar "end")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "end")) (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EVar "acc")))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\\"))) (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "end"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "arr")) (EVar "acc"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (ELit (LInt 1))) (EListLit))))
(DTypeSig false "lookupKvs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyApp (TyCon "Option") (TyCon "TomlValue")))))
(DFunDef false "lookupKvs" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupKvs" ((PVar "key") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "key")) (EApp (EVar "Some") (EVar "v")) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupKvs") (EVar "key")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseGetStr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "parseGetStr" ((PVar "field") (PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EVar "getString") (EVar "field")) (EVar "doc")))))
(DTypeSig false "parseGetArr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "parseGetArr" ((PVar "field") (PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EVar "getArray") (EVar "field")) (EVar "doc")))))
(DTypeSig false "parseGetInt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "parseGetInt" ((PVar "field") (PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EVar "getInt") (EVar "field")) (EVar "doc")))))
(DTypeSig false "parseGetBool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Bool")))))
(DFunDef false "parseGetBool" ((PVar "field") (PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EVar "getBool") (EVar "field")) (EVar "doc")))))
(DTypeSig false "parseTableCount" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "parseTableCount" ((PVar "name") (PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" PWild) () (ELit (LInt 0))) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EVar "tableCount") (EVar "name")) (EVar "doc")))))
(DTypeSig false "parseTableEntryStr" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "parseTableEntryStr" ((PVar "name") (PVar "i") (PVar "field") (PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "tableEntry") (EVar "name")) (EVar "i")) (EVar "doc"))) (ELam ((PVar "e")) (EApp (EApp (EVar "getString") (EVar "field")) (EVar "e")))))))
(DTypeSig true "getString" (TyFun (TyCon "String") (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "getString" ((PVar "key") (PCon "Toml" (PVar "kvs"))) (EMatch (EApp (EApp (EVar "lookupKvs") (EVar "key")) (EVar "kvs")) (arm (PCon "Some" (PCon "TString" (PVar "s"))) () (EApp (EVar "Some") (EVar "s"))) (arm PWild () (EVar "None"))))
(DTypeSig true "getArray" (TyFun (TyCon "String") (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "getArray" ((PVar "key") (PCon "Toml" (PVar "kvs"))) (EMatch (EApp (EApp (EVar "lookupKvs") (EVar "key")) (EVar "kvs")) (arm (PCon "Some" (PCon "TArray" (PVar "xs"))) () (EApp (EVar "Some") (EVar "xs"))) (arm PWild () (EVar "None"))))
(DTypeSig true "getInt" (TyFun (TyCon "String") (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "getInt" ((PVar "key") (PCon "Toml" (PVar "kvs"))) (EMatch (EApp (EApp (EVar "lookupKvs") (EVar "key")) (EVar "kvs")) (arm (PCon "Some" (PCon "TInt" (PVar "n"))) () (EApp (EVar "Some") (EVar "n"))) (arm PWild () (EVar "None"))))
(DTypeSig true "getBool" (TyFun (TyCon "String") (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyCon "Bool")))))
(DFunDef false "getBool" ((PVar "key") (PCon "Toml" (PVar "kvs"))) (EMatch (EApp (EApp (EVar "lookupKvs") (EVar "key")) (EVar "kvs")) (arm (PCon "Some" (PCon "TBool" (PVar "b"))) () (EApp (EVar "Some") (EVar "b"))) (arm PWild () (EVar "None"))))
(DTypeSig false "tableIdxOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "tableIdxOf" ((PVar "prefix") (PVar "key")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "key"))) (EVar "None") (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "drop") (EApp (EVar "stringLength") (EVar "prefix"))) (EVar "key"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "indexOf") (ELit (LString "."))) (EVar "rest"))) (ELam ((PVar "d")) (EApp (EVar "Int.parse") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "d")) (EVar "rest")))))))))
(DTypeSig false "tableLastGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "tableLastGo" (PWild (PList) (PVar "best")) (EVar "best"))
(DFunDef false "tableLastGo" ((PVar "prefix") (PCons (PTuple (PVar "k") PWild) (PVar "rest")) (PVar "best")) (EMatch (EApp (EApp (EVar "tableIdxOf") (EVar "prefix")) (EVar "k")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "tableLastGo") (EVar "prefix")) (EVar "rest")) (EVar "best"))) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "tableLastGo") (EVar "prefix")) (EVar "rest")) (EApp (EApp (EMethodRef "max") (EVar "i")) (EVar "best"))))))
(DTypeSig true "tableCount" (TyFun (TyCon "String") (TyFun (TyCon "Toml") (TyCon "Int"))))
(DFunDef false "tableCount" ((PVar "name") (PCon "Toml" (PVar "kvs"))) (EBlock (DoLet false false (PVar "last") (EApp (EApp (EApp (EVar "tableLastGo") (EApp (EVar "stringConcat") (EListLit (EVar "name") (ELit (LString "."))))) (EVar "kvs")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "==" (EVar "last") (EVar "intMaxBound")) (EVar "last") (EBinOp "+" (EVar "last") (ELit (LInt 1)))))))
(DTypeSig false "tableEntryGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))))))))))
(DFunDef false "tableEntryGo" ((PVar "prefix") (PVar "entryPrefix") (PVar "kvs0") (PVar "best0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "best") (PVar "acc")) (ETuple (EVar "best") (EVar "acc"))) (clause ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest")) (PVar "best") (PVar "acc")) (EBlock (DoLet false false (PVar "best2") (EMatch (EApp (EApp (EVar "tableIdxOf") (EVar "prefix")) (EVar "k")) (arm (PCon "None") () (EVar "best")) (arm (PCon "Some" (PVar "j")) () (EApp (EApp (EMethodRef "max") (EVar "j")) (EVar "best"))))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "entryPrefix")) (EVar "k")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "best2")) (EBinOp "::" (ETuple (EApp (EApp (EVar "drop") (EApp (EVar "stringLength") (EVar "entryPrefix"))) (EVar "k")) (EVar "v")) (EVar "acc"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "best2")) (EVar "acc")))))))) (EApp (EApp (EApp (EVar "go") (EVar "kvs0")) (EVar "best0")) (EVar "acc0"))))
(DTypeSig true "tableEntry" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Toml") (TyApp (TyCon "Option") (TyCon "Toml"))))))
(DFunDef false "tableEntry" ((PVar "name") (PVar "i") (PCon "Toml" (PVar "kvs"))) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "entryPrefix") (EApp (EVar "stringConcat") (EListLit (EVar "name") (ELit (LString ".")) (EApp (EVar "intToString") (EVar "i")) (ELit (LString "."))))) (DoLet false false (PTuple (PVar "last") (PVar "entry")) (EApp (EApp (EApp (EApp (EApp (EVar "tableEntryGo") (EApp (EVar "stringConcat") (EListLit (EVar "name") (ELit (LString "."))))) (EVar "entryPrefix")) (EVar "kvs")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EListLit))) (DoExpr (EIf (EBinOp ">" (EVar "i") (EVar "last")) (EVar "None") (EApp (EVar "Some") (EApp (EVar "Toml") (EApp (EVar "reverse") (EVar "entry"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "entryKeyOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String"))))))
(DFunDef false "entryKeyOf" ((PVar "prefix") (PVar "k")) (EMatch (EApp (EApp (EVar "tableIdxOf") (EVar "prefix")) (EVar "k")) (arm (PCon "Some" (PVar "i")) ((GBool (EBinOp ">=" (EVar "i") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "entryPrefix") (EApp (EVar "stringConcat") (EListLit (EVar "prefix") (EApp (EVar "intToString") (EVar "i")) (ELit (LString "."))))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "entryPrefix")) (EVar "k")) (EApp (EVar "Some") (ETuple (EVar "i") (EApp (EApp (EVar "drop") (EApp (EVar "stringLength") (EVar "entryPrefix"))) (EVar "k")))) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "groupEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue")))))))
(DFunDef false "groupEntries" (PWild (PList)) (EVar "Map.empty"))
(DFunDef false "groupEntries" ((PVar "prefix") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EBlock (DoLet false false (PVar "groups") (EApp (EApp (EVar "groupEntries") (EVar "prefix")) (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "entryKeyOf") (EVar "prefix")) (EVar "k")) (arm (PCon "None") () (EVar "groups")) (arm (PCon "Some" (PTuple (PVar "i") (PVar "key"))) () (EApp (EApp (EApp (EApp (EVar "insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "i")) (EListLit (ETuple (EVar "key") (EVar "v")))) (EVar "groups")))))))
(DTypeSig false "tableEntryLimit" (TyCon "Int"))
(DFunDef false "tableEntryLimit" () (ELit (LInt 100000)))
(DTypeSig true "tableEntries" (TyFun (TyCon "String") (TyFun (TyCon "Toml") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Toml"))))))
(DFunDef false "tableEntries" ((PVar "name") (PCon "Toml" (PVar "kvs"))) (EBlock (DoLet false false (PVar "prefix") (EApp (EVar "stringConcat") (EListLit (EVar "name") (ELit (LString "."))))) (DoLet false false (PVar "last") (EApp (EApp (EApp (EVar "tableLastGo") (EVar "prefix")) (EVar "kvs")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))) (DoLet false false (PVar "groups") (EApp (EApp (EVar "groupEntries") (EVar "prefix")) (EVar "kvs"))) (DoExpr (EMatch (EBinOp ">=" (EVar "last") (EVar "tableEntryLimit")) (arm (PCon "True") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "too many [[")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "]] entries: index "))) (EApp (EVar "$core.display") (EVar "last"))) (ELit (LString " is past the limit of "))) (EApp (EVar "$core.display") (EVar "tableEntryLimit"))) (ELit (LString ""))))) (arm (PCon "False") () (EApp (EVar "Ok") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EVar "Toml") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "get") (EVar "i")) (EVar "groups")))))) (ERangeList (ELit (LInt 0)) (EVar "last") true))))))))
(DTypeSig false "eqTomlValue" (TyFun (TyCon "TomlValue") (TyFun (TyCon "TomlValue") (TyCon "Bool"))))
(DFunDef false "eqTomlValue" ((PCon "TString" (PVar "a")) (PCon "TString" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "eqTomlValue" ((PCon "TArray" (PVar "a")) (PCon "TArray" (PVar "b"))) (EApp (EApp (EVar "eqStrLists") (EVar "a")) (EVar "b")))
(DFunDef false "eqTomlValue" ((PCon "TInt" (PVar "a")) (PCon "TInt" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "eqTomlValue" ((PCon "TBool" (PVar "a")) (PCon "TBool" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "eqTomlValue" (PWild PWild) (EVar "False"))
(DTypeSig false "eqStrLists" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "eqStrLists" ((PList) (PList)) (EVar "True"))
(DFunDef false "eqStrLists" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EVar "eqStrLists") (EVar "xs")) (EVar "ys"))))
(DFunDef false "eqStrLists" (PWild PWild) (EVar "False"))
(DTypeSig false "eqKvList" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyCon "Bool"))))
(DFunDef false "eqKvList" ((PList) (PList)) (EVar "True"))
(DFunDef false "eqKvList" ((PCons (PTuple (PVar "k1") (PVar "v1")) (PVar "rest1")) (PCons (PTuple (PVar "k2") (PVar "v2")) (PVar "rest2"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "k1") (EVar "k2")) (EApp (EApp (EVar "eqTomlValue") (EVar "v1")) (EVar "v2"))) (EApp (EApp (EVar "eqKvList") (EVar "rest1")) (EVar "rest2"))))
(DFunDef false "eqKvList" (PWild PWild) (EVar "False"))
(DImpl true "Eq" ((TyCon "TomlValue")) () ((im "eq" () (EVar "eqTomlValue"))))
(DImpl true "Eq" ((TyCon "Toml")) () ((im "eq" ((PCon "Toml" (PVar "a")) (PCon "Toml" (PVar "b"))) (EApp (EApp (EVar "eqKvList") (EVar "a")) (EVar "b")))))
(DTypeSig false "debugTomlValue" (TyFun (TyCon "TomlValue") (TyCon "String")))
(DFunDef false "debugTomlValue" ((PCon "TString" (PVar "s"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "TString ")) (EApp (EMethodRef "debug") (EVar "s")))))
(DFunDef false "debugTomlValue" ((PCon "TArray" (PVar "xs"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "TArray ")) (EApp (EVar "debugStrList") (EVar "xs")))))
(DFunDef false "debugTomlValue" ((PCon "TInt" (PVar "n"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "TInt ")) (EApp (EVar "intToString") (EVar "n")))))
(DFunDef false "debugTomlValue" ((PCon "TBool" (PVar "b"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "TBool ")) (EIf (EVar "b") (ELit (LString "True")) (ELit (LString "False"))))))
(DTypeSig false "debugStrList" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "debugStrList" ((PVar "xs")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EVar "joinDebugStrs") (EVar "xs")) (ELit (LString "]")))))
(DTypeSig false "joinDebugStrs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinDebugStrs" ((PList)) (ELit (LString "")))
(DFunDef false "joinDebugStrs" ((PCons (PVar "x") (PList))) (EApp (EMethodRef "debug") (EVar "x")))
(DFunDef false "joinDebugStrs" ((PCons (PVar "x") (PVar "xs"))) (EApp (EVar "stringConcat") (EListLit (EApp (EMethodRef "debug") (EVar "x")) (ELit (LString ", ")) (EApp (EVar "joinDebugStrs") (EVar "xs")))))
(DTypeSig false "debugKvPair" (TyFun (TyTuple (TyCon "String") (TyCon "TomlValue")) (TyCon "String")))
(DFunDef false "debugKvPair" ((PTuple (PVar "k") (PVar "v"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "(")) (EApp (EMethodRef "debug") (EVar "k")) (ELit (LString ", ")) (EApp (EVar "debugTomlValue") (EVar "v")) (ELit (LString ")")))))
(DTypeSig false "debugKvList" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyCon "String")))
(DFunDef false "debugKvList" ((PList)) (ELit (LString "")))
(DFunDef false "debugKvList" ((PCons (PVar "p") (PList))) (EApp (EVar "debugKvPair") (EVar "p")))
(DFunDef false "debugKvList" ((PCons (PVar "p") (PVar "ps"))) (EApp (EVar "stringConcat") (EListLit (EApp (EVar "debugKvPair") (EVar "p")) (ELit (LString ", ")) (EApp (EVar "debugKvList") (EVar "ps")))))
(DImpl true "Debug" ((TyCon "TomlValue")) () ((im "debug" () (EVar "debugTomlValue"))))
(DImpl true "Debug" ((TyCon "Toml")) () ((im "debug" ((PCon "Toml" (PVar "kvs"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "Toml [")) (EApp (EVar "debugKvList") (EVar "kvs")) (ELit (LString "]")))))))
(DTypeSig false "displayTomlValue" (TyFun (TyCon "TomlValue") (TyCon "String")))
(DFunDef false "displayTomlValue" ((PCon "TString" (PVar "s"))) (EApp (EVar "tomlString") (EVar "s")))
(DFunDef false "displayTomlValue" ((PCon "TArray" (PVar "xs"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EVar "joinTomlStrs") (EVar "xs")) (ELit (LString "]")))))
(DFunDef false "displayTomlValue" ((PCon "TInt" (PVar "n"))) (EApp (EVar "intToString") (EVar "n")))
(DFunDef false "displayTomlValue" ((PCon "TBool" (PVar "b"))) (EIf (EVar "b") (ELit (LString "true")) (ELit (LString "false"))))
(DTypeSig false "tomlString" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "tomlString" ((PVar "s")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"")) (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EVar "tomlEscape") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))))) (ERangeList (ELit (LInt 0)) (EApp (EVar "arrayLength") (EVar "arr")) false))) (ELit (LString "\"")))))))
(DTypeSig false "tomlEscape" (TyFun (TyCon "Char") (TyCon "String")))
(DFunDef false "tomlEscape" ((PVar "c")) (ELetGroup ((lgb "k" (clause () (EApp (EVar "charCode") (EVar "c"))))) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 34))) (ELit (LString "\\\"")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 92))) (ELit (LString "\\\\")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 8))) (ELit (LString "\\b")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 9))) (ELit (LString "\\t")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 10))) (ELit (LString "\\n")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 12))) (ELit (LString "\\f")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 13))) (ELit (LString "\\r")) (EIf (EBinOp "||" (EBinOp "<" (EVar "k") (ELit (LInt 32))) (EBinOp "==" (EVar "k") (ELit (LInt 127)))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\\u")) (EApp (EApp (EVar "hexPad") (ELit (LInt 4))) (EVar "k")))) (EIf (EVar "otherwise") (EApp (EVar "charToStr") (EVar "c")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))))
(DTypeSig false "joinTomlStrs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinTomlStrs" ((PList)) (ELit (LString "")))
(DFunDef false "joinTomlStrs" ((PCons (PVar "x") (PList))) (EApp (EVar "tomlString") (EVar "x")))
(DFunDef false "joinTomlStrs" ((PCons (PVar "x") (PVar "xs"))) (EApp (EVar "stringConcat") (EListLit (EApp (EVar "tomlString") (EVar "x")) (ELit (LString ", ")) (EApp (EVar "joinTomlStrs") (EVar "xs")))))
(DTypeSig false "displayKvPair" (TyFun (TyTuple (TyCon "String") (TyCon "TomlValue")) (TyCon "String")))
(DFunDef false "displayKvPair" ((PTuple (PVar "k") (PVar "v"))) (EApp (EVar "stringConcat") (EListLit (EVar "k") (ELit (LString " = ")) (EApp (EVar "displayTomlValue") (EVar "v")))))
(DTypeSig false "displayKvList" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyCon "String")))
(DFunDef false "displayKvList" ((PList)) (ELit (LString "")))
(DFunDef false "displayKvList" ((PCons (PVar "p") (PList))) (EApp (EVar "displayKvPair") (EVar "p")))
(DFunDef false "displayKvList" ((PCons (PVar "p") (PVar "ps"))) (EApp (EVar "stringConcat") (EListLit (EApp (EVar "displayKvPair") (EVar "p")) (ELit (LString ", ")) (EApp (EVar "displayKvList") (EVar "ps")))))
(DImpl true "Display" ((TyCon "TomlValue")) () ((im "display" () (EVar "displayTomlValue"))))
(DImpl true "Display" ((TyCon "Toml")) () ((im "display" ((PCon "Toml" (PList))) (ELit (LString "Toml {}"))) (im "display" ((PCon "Toml" (PVar "kvs"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "Toml { ")) (EApp (EVar "displayKvList") (EVar "kvs")) (ELit (LString " }")))))))
(DTypeSig false "mkPackage" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "mkPackage" ((PVar "v")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[package]\nname = \"demo\"\nversion = \"")) (EVar "v") (ELit (LString "\"")))))
(DProp false "a section key round-trips an Int-derived value" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "parseGetStr") (ELit (LString "package.version"))) (EApp (EVar "mkPackage") (EApp (EVar "intToString") (EVar "n")))) (EApp (EVar "Some") (EApp (EVar "intToString") (EVar "n")))))
(DProp false "a sibling key is stable regardless of the varying value" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "parseGetStr") (ELit (LString "package.name"))) (EApp (EVar "mkPackage") (EApp (EVar "intToString") (EVar "n")))) (EApp (EVar "Some") (ELit (LString "demo")))))
(DProp false "parse is deterministic" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "parse") (EApp (EVar "mkPackage") (EApp (EVar "intToString") (EVar "n")))) (EApp (EVar "parse") (EApp (EVar "mkPackage") (EApp (EVar "intToString") (EVar "n"))))))
(DTypeSig false "mkInt" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "mkInt" ((PVar "n")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[limits]\nretries = ")) (EApp (EVar "intToString") (EVar "n")))))
(DProp false "an unquoted integer round-trips as TInt" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "parseGetInt") (ELit (LString "limits.retries"))) (EApp (EVar "mkInt") (EVar "n"))) (EApp (EVar "Some") (EVar "n"))))
(DTypeSig false "mkGates" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "mkGates" ((PVar "k")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[[gate]]\nname = \"g")) (EApp (EVar "intToString") (EVar "k")) (ELit (LString "\"\n[[gate]]\nname = \"h")) (EApp (EVar "intToString") (EVar "k")) (ELit (LString "\"\n")))))
(DProp false "array-of-tables entries stay separate" ((pp "k" (TyCon "Int"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "parseTableCount") (ELit (LString "gate"))) (EApp (EVar "mkGates") (EVar "k"))) (ELit (LInt 2))) (EBinOp "==" (EApp (EApp (EApp (EApp (EVar "parseTableEntryStr") (ELit (LString "gate"))) (ELit (LInt 0))) (ELit (LString "name"))) (EApp (EVar "mkGates") (EVar "k"))) (EApp (EVar "Some") (EBinOp "++" (ELit (LString "g")) (EApp (EVar "intToString") (EVar "k")))))) (EBinOp "==" (EApp (EApp (EApp (EApp (EVar "parseTableEntryStr") (ELit (LString "gate"))) (ELit (LInt 1))) (ELit (LString "name"))) (EApp (EVar "mkGates") (EVar "k"))) (EApp (EVar "Some") (EBinOp "++" (ELit (LString "h")) (EApp (EVar "intToString") (EVar "k")))))))
(DProp false "Display TomlValue separates the four variants" ((pp "n" (TyCon "Int")) (pp "b" (TyCon "Bool"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "intToString") (EVar "n"))) (DoLet false false (PVar "vs") (EListLit (EApp (EVar "TString") (EVar "s")) (EApp (EVar "TArray") (EListLit (EVar "s"))) (EApp (EVar "TInt") (EVar "n")) (EApp (EVar "TBool") (EVar "b")))) (DoExpr (EApp (EVar "allDistinct") (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EVar "vs"))))))
(DTypeSig false "allDistinct" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "allDistinct" ((PList)) (EVar "True"))
(DFunDef false "allDistinct" ((PCons (PVar "x") (PVar "rest"))) (EBinOp "&&" (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "x") (EVar "$sec$s")))) (EVar "rest")) (EApp (EVar "allDistinct") (EVar "rest"))))
(DProp false "Display Toml agrees with Eq Toml" ((pp "k" (TyCon "String")) (pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "Toml") (EListLit (ETuple (EVar "k") (EApp (EVar "TInt") (EVar "n")))))) (DoLet false false (PVar "b") (EApp (EVar "Toml") (EListLit (ETuple (EVar "k") (EApp (EVar "TInt") (EVar "n")))))) (DoLet false false (PVar "c") (EApp (EVar "Toml") (EListLit (ETuple (EVar "k") (EApp (EVar "TInt") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))))) (DoLet false false (PVar "d") (EApp (EVar "Toml") (EListLit (ETuple (EBinOp "++" (EVar "k") (ELit (LString "x"))) (EApp (EVar "TInt") (EVar "n")))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "display") (EVar "a")) (EApp (EMethodRef "display") (EVar "b"))) (EApp (EApp (EMethodRef "eq") (EVar "a")) (EVar "b"))) (EBinOp "/=" (EApp (EMethodRef "display") (EVar "a")) (EApp (EMethodRef "display") (EVar "c")))) (EBinOp "/=" (EApp (EMethodRef "display") (EVar "a")) (EApp (EMethodRef "display") (EVar "d")))))))
(DProp false "Display Toml renders every entry" ((pp "k" (TyCon "String")) (pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "one") (EApp (EMethodRef "display") (EApp (EVar "Toml") (EListLit (ETuple (EVar "k") (EApp (EVar "TInt") (EVar "n"))))))) (DoLet false false (PVar "two") (EApp (EMethodRef "display") (EApp (EVar "Toml") (EListLit (ETuple (EVar "k") (EApp (EVar "TInt") (EVar "n"))) (ETuple (EBinOp "++" (EVar "k") (ELit (LString "2"))) (EApp (EVar "TInt") (EVar "n"))))))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "two")) (EApp (EVar "stringLength") (EVar "one"))) (EApp (EApp (EVar "contains") (EApp (EVar "displayTomlValue") (EApp (EVar "TInt") (EVar "n")))) (EVar "two"))))))
