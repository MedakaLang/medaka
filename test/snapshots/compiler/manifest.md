# META
source_lines=624
stages=DESUGAR,MARK
# SOURCE
{- manifest.mdk — the one reader of a `medaka.toml` text, and typed accessors
   for its schema.

   `readManifestText` reads a manifest's text into its lines: each a section
   header, a key with its value, or a line the reader refuses, with its line
   number.  It reads with `stdlib/toml.mdk`: a line means what `toml.parse`
   reads it as in its section, and a line `toml.parse` refuses is refused, so
   the forms a manifest may use are the forms `toml.parse` reads, but for an
   inline table (`k = { a = 1 }`), which `toml.parse` reads as several names
   and no manifest line is, so the reader refuses it.  It knows TOML, not the
   schema: what a section or a key means stays with the
   module that reads it.

   `medaka.toml`'s field layout is the COMPILER's business, not the standard
   library's (I-1): a user reading `docs/stdlib/toml.md` should find a general
   TOML reader, not a function about a file format they may never write.  The
   target-profile accessor lives here rather than in `stdlib/toml.mdk`, and
   must not move back.

   The ruling that put it here is "manifest-schema accessors do not live in a
   general TOML module", so this file stays correct whichever general module
   supplies `Toml` and its reading: `stdlib/toml.mdk`, or a reader built on
   `stdlib/parser.mdk` (#2240). -}

import toml.{Toml(..), TomlValue(..), parseKeepingRepeats}
import list as L
import string.{
  startsWith, lines, trimAscii, drop, fromChars, stripPrefix, stripSuffix,
  chars, toUpperAscii, join
}
import support.char.{hiddenAlone, isControlChar}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup}
import support.util.{escOneHex2}

-- ── the lines of a manifest ─────────────────────────────────────────────────

-- The value a refused line opens and does not close on that line, with the key
-- it is the value of: a multi-line string, or an array without its `]`.  TOML
-- continues such a value on the lines after it.  Neither is a failure of the
-- other.
-- lint-disable-next-line rule-clone-type
public export data Opener =
  | OpensString String
  | OpensArray String
  deriving (Eq, Debug)

-- One line of a manifest, with its 1-based number and its text.  A header
-- carries the section it opens, named as `toml.parse` qualifies the keys under
-- it (`gate.1` under the second `[[gate]]`), and whether it opens an element
-- of an array of tables.  A key carries its section (`""` before any header),
-- the key as `toml.parse` returns it (a quoted key decoded, so `"m"` is `m`),
-- and its value.  A refused line carries `toml.parse`'s reason and the value
-- it opens, if it opens one.
-- A blank or comment line is no line of the list.
public export data ManifestLine =
  | HeaderLine Int String Bool String
  | KeyLine Int String String TomlValue String
  | RefusedLine Int String String (Option Opener)
  deriving (Eq, Debug)

{- | The lines of a manifest's text, read as `toml.parse` reads them.

   One byte order mark before the text is dropped.  After a line that opens a
   multi-line string or array no line is read, because a line inside one
   would be read as what it is not.

   > readManifestText "[package]\nname = \"app\" # c"
   [HeaderLine 1 "package" False "[package]", KeyLine 2 "package" "name" (TString "app") "name = \"app\" # c"]

   > readManifestText "[package]\nnotes = \"\"\"\n[dependencies]\n\"\"\""
   [HeaderLine 1 "package" False "[package]", RefusedLine 2 "notes = \"\"\"" "unsupported value for key 'notes': \"\"\" (a multi-line string is not read; write it in one basic string, with \\n for each line break)" (Some (OpensString "notes"))]

   > readManifestText "[[gate]]\nk = 1\n[[gate]]\n[ ]\nk = true"
   [HeaderLine 1 "gate.0" True "[[gate]]", KeyLine 2 "gate.0" "k" (TInt 1) "k = 1", HeaderLine 3 "gate.1" True "[[gate]]", HeaderLine 4 "" False "[ ]", KeyLine 5 "" "k" (TBool True) "k = true"]

   A header that continues an array of tables' name opens a table in its
   last element, as `toml.parse` reads it:

   > readManifestText "[[gate]]\n[[gate]]\n[gate.env]\n[[gate.step]]"
   [HeaderLine 1 "gate.0" True "[[gate]]", HeaderLine 2 "gate.1" True "[[gate]]", HeaderLine 3 "gate.1.env" False "[gate.env]", HeaderLine 4 "gate.1.step.0" True "[[gate.step]]"]

   > readManifestText "m = vendor\n\n# c\nk = 1"
   [RefusedLine 1 "m = vendor" "unsupported value for key 'm': vendor (expected a quoted string, a string array, an integer, or true/false)" None, KeyLine 4 "" "k" (TInt 1) "k = 1"] -}
export
readManifestText : String -> List ManifestLine
readManifestText text = readFrom 1 "" omEmpty (lines (withoutBom text))

{- | [text] without the one byte order mark that may start it.

   > withoutBom "\u{feff}[package]"
   "[package]"

   > withoutBom "[package]"
   "[package]" -}
export
withoutBom : String -> String
withoutBom text = optionOr text (stripPrefix "\u{feff}" text)

-- The lines from [n] on, in [section], with the count of `[[name]]` headers
-- seen so far for each name.
readFrom : Int -> String -> OrdMap Int -> List String -> List ManifestLine
readFrom _ _ _ [] = []
readFrom n section counts (l :: rest) = match lineReading l
  Blank => readFrom (n + 1) section counts rest
  Key k v => KeyLine n section k v l :: readFrom (n + 1) section counts rest
  Table name =>
    let opened = inLastElement name counts
    HeaderLine n opened False l :: readFrom (n + 1) opened counts rest
  ArrayTable name =>
    let array = inLastElement name counts
    let idx = optionOr 0 (omLookup array counts)
    let opened = "\{array}.\{intToString idx}"
    HeaderLine n opened True l
      :: readFrom (n + 1) opened (omInsert array (idx + 1) counts) rest
  Refused why => match openerOf l
    Some opens => [RefusedLine n l why (Some opens)]
    None => RefusedLine n l why None :: readFrom (n + 1) section counts rest

-- The header name [name] with each leading part that names an array of
-- tables standing for that array's last element, as `toml.parse` reads a header
-- that continues the array's name: after one `[[a]]`, `[a.b]` opens `a.0.b`.
-- [counts] holds how many elements each array has, keyed as `opened` is.
inLastElement : String -> OrdMap Int -> String
inLastElement name counts = join "." (L.reverse (go (nameParts [] (chars name)) []))
  where
    -- [before] holds the parts read so far, last first.
    go [] before = before
    go [own] before = own :: before
    go (part :: rest) before =
      let here = part :: before
      go rest (match omLookup (join "." (L.reverse here)) counts
        Some seen => intToString (seen - 1) :: here
        None => here)

-- The parts of a qualified name as `toml` writes it, split at each `.` outside
-- a quoted part; [acc] holds the current part's characters, last first.
nameParts : List Char -> List Char -> List String
nameParts acc [] = [fromChars (L.reverse acc)]
nameParts acc (c :: rest)
  | c == '.' = fromChars (L.reverse acc) :: nameParts [] rest
  | c == '"' =
    let after = afterQuote '"' rest
    let quoted = c :: L.take (length rest - length after) rest
    nameParts (L.reverse quoted ++ acc) after
  | otherwise = nameParts (c :: acc) rest

-- What `toml.parse` reads one line as.
data Reading =
  | Blank
  | Key String TomlValue
  | Table String
  | ArrayTable String
  | Refused String

-- `toml` exports the reading of a whole document only, and its grammar is
-- line-local: each line is read on its own, in its section.  So a line's
-- reading is that of the document holding the line alone.  The reading is
-- `parseKeepingRepeats`, which is `toml.parse` without its refusal of a name
-- defined twice: `headerReading` writes a header twice to tell its kind, and a
-- key a manifest repeats is reported by the module that reads its section.
-- A refusal of the one-line document starts with `line 1: `; the refused line
-- carries its own number, so that prefix is dropped from the reason.
lineReading : String -> Reading
lineReading l = match parseKeepingRepeats l
  Err why => Refused (optionOr why (stripPrefix "line 1: " why))
  Ok (Toml entries) => match inlineTableValue l
    Some why => Refused why
    None => match entries
      [(k, v)] => Key k v
      _ => headerReading l

-- The refusal of a line whose value is an inline table, or `None` when it is
-- not one.  `toml.parse` reads such a line as several names, or none, which no
-- line of a manifest is, and a manifest has no inline table for a value.
inlineTableValue : String -> Option String
inlineTableValue l = do
  (key, value) <- keyAndValue l
  if startsWith "{" value then
    Some
      "unsupported value for key '\{key}': \{trimAscii (fromChars (beforeComment (chars value)))} (expected a quoted string, a string array, an integer, or true/false)"
  else
    None

-- The characters of [cs] before a `#` outside quoted strings.
beforeComment : List Char -> List Char
beforeComment [] = []
beforeComment (c :: rest)
  | c == '#' = []
  | c == '"' || c == '\'' =
    let after = afterString c rest
    c :: L.take (length rest - length after) rest ++ beforeComment after
  | otherwise = c :: beforeComment rest

-- A line `toml.parse` reads as no key: a blank line, a comment or a header.  A
-- key `k` written after it tells them apart: a blank line leaves `k`
-- unqualified, a `[name]` header qualifies it as `name.k` however often it is
-- written, and a `[[name]]` header opens element 0, then element 1.  A header
-- naming the top-level table (`[ ]`) leaves `k` unqualified too, but only it
-- takes `k` out of a section opened before it.
headerReading : String -> Reading
headerReading l =
  let once = probedKey "\{l}\nk = 0"
  let twice = probedKey "\{l}\n\{l}\nk = 0"
  let name = optionOr "" once
  if once /= twice then
    ArrayTable (optionOr name (stripSuffix ".0.k" name))
  else if once /= Some "k" then
    Table (optionOr name (stripSuffix ".k" name))
  else if probedKey "[s]\n\{l}\nk = 0" == Some "k" then
    Table ""
  else
    Blank

-- The first key of the document [text], qualified, or `None` when it has none.
probedKey : String -> Option String
probedKey text = match parseKeepingRepeats text
  Ok (Toml ((k, _) :: _)) => Some k
  _ => None

-- The value the refused line [line] opens, if it opens one: as TOML reads the
-- line, its value starts on it and does not end on it.  That is a value that
-- starts with `"""` or `'''` and does not close on the line, or a `[` whose
-- array does not close on the line.
openerOf : String -> Option Opener
openerOf line = do
  (key, value) <- keyAndValue line
  let quote = stringSlice 0 1 value
  if startsWith "\"\"\"" value
    || startsWith
      "'''"
      value then match afterTriple (quote == "\"") (chars (drop 3 value))
    None => Some (OpensString key)
    Some _ => None
  else if startsWith "[" value && not (arrayCloses 0 (chars value)) then
    Some (OpensArray key)
  else
    None

-- [line] cut at the `=` that ends its key: the key as `toml.parse` reads it
-- and the value trimmed, or `None` when the line has no `=` outside quotes or
-- its text before that `=` is no TOML key.  A TOML key may be quoted, and a
-- quoted key may hold a `=`, so the cut is at the first `=` outside quotes;
-- the text before it is read by `toml.parse` as a key, never by a key reader
-- of this module.
keyAndValue : String -> Option (String, String)
keyAndValue line = do
  (keyText, value) <- cutAtKeyEnd [] (chars line)
  key <- probedKey "\{trimAscii (fromChars keyText)} = 0"
  Some (key, trimAscii (fromChars value))

-- [cs] cut at its first `=` outside quotes, with [seen] the characters before
-- [cs], last first.
cutAtKeyEnd : List Char -> List Char -> Option (List Char, List Char)
cutAtKeyEnd _ [] = None
cutAtKeyEnd seen (c :: rest)
  | c == '=' = Some (L.reverse seen, rest)
  | c == '"' || c == '\'' =
    let after = afterQuote c rest
    let quoted = L.take (length rest - length after) rest
    cutAtKeyEnd (L.reverse quoted ++ (c :: seen)) after
  | otherwise = cutAtKeyEnd (c :: seen) rest

{- | The key of a line as `toml.parse` reads the text before the line's first
   `=` outside quotes: a quoted key decoded.  `None` when the line has no such
   `=`, or that text is no TOML key.

   > lineKey "allow-internal = True"
   Some "allow-internal"

   > lineKey "\"a=b\" = \"\"\""
   Some "a=b"

   > lineKey "'m' = vendor"
   Some "m"

   > lineKey "k # = \"\"\""
   None

   > lineKey "[dependencies"
   None -}
export
lineKey : String -> Option String
lineKey line = map fst (keyAndValue line)

-- Whether an array closes on its line: its brackets, [depth] of them open
-- before [cs], balance outside quoted strings and before a comment.
arrayCloses : Int -> List Char -> Bool
arrayCloses _ [] = False
arrayCloses depth (c :: rest)
  | c == '[' = arrayCloses (depth + 1) rest
  | c == ']' = depth == 1 || arrayCloses (depth - 1) rest
  | c == '"' || c == '\'' = arrayCloses depth (afterString c rest)
  | c == '#' = False
  | otherwise = arrayCloses depth rest

-- The characters after the string that the [quote] before [cs] opens, none
-- when it does not close on the line.  Three quotes are one delimiter: they
-- open a multi-line string, which three quotes close.
afterString : Char -> List Char -> List Char
afterString quote cs
  | L.take 2 cs == [quote, quote] =
    optionOr [] (afterTriple (quote == '"') (L.drop 2 cs))
  | otherwise = afterQuote quote cs

-- The characters after the [quote] that closes a string; a backslash escapes
-- the character after it in a double-quoted string.
afterQuote : Char -> List Char -> List Char
afterQuote _ [] = []
afterQuote quote (c :: rest)
  | c == quote = rest
  | c == '\\' && quote == '"' = afterQuote quote (L.drop 1 rest)
  | otherwise = afterQuote quote rest

-- The characters after the three quotes that close a multi-line string, its
-- text [cs] after the three that open it, or `None` when it does not close on
-- the line.  In a [basic] string (`"""`) a backslash escapes the character
-- after it; a literal one (`'''`) has no escapes.  A run of three to five
-- quotes closes the string at its last three, so the others are the string's
-- text.
afterTriple : Bool -> List Char -> Option (List Char)
afterTriple basic cs = go cs
  where
    quote = if basic then '"' else '\''
    go [] = None
    go (c :: rest)
      | basic && c == '\\' = go (L.drop 1 rest)
      | c == quote =
        let more = length (L.takeWhile (== quote) rest)
        if more >= 2 then Some (L.drop more rest) else go (L.drop more rest)
      | otherwise = go rest

{- | The code point of the first control character of [value] (U+0000 to
   U+001F, or U+007F), if it holds one.  A path cannot hold one: the system
   reads a path up to its first NUL, and a newline prints as a line of its own.

   > controlIn "../json5\u{0}/x"
   Some 0

   > controlIn "../json5"
   None -}
export
controlIn : String -> Option Int
controlIn value = map charCode (find isControlChar (chars value))

{- | [text] with each control character (`controlIn`) spelled as TOML spells it
   in a string, and every other character as it is, `"` and `\` included, so a
   line of a manifest prints without a raw control byte.

   > controlsEscaped "a\u{1b}b = \"c\""
   "a\\u001bb = \"c\""

   > controlsEscaped "k = \"v\""
   "k = \"v\""

   > controlsEscaped "\t"
   "\\t" -}
export
controlsEscaped : String -> String
controlsEscaped text = stringConcat (map spelled (chars text))
  where
    spelled c =
      if isControlChar c then
        TString (fromChars [c]) |> display |> unquoted
      else
        fromChars [c]
    -- `display` of a string is its escaped text between two quotes.
    unquoted quoted =
      let inner = L.drop 1 (chars quoted)
      fromChars (L.take (length inner - 1) inner)

{- | [text] as a TOML basic string, its quotes included. A control character
   is written as its escape, and so is every character a reader cannot see
   (`hiddenAlone`): the string is read by whoever grants what it names, and a
   direction override or a zero-width character makes it display as other
   text.

   > tomlQuoted "in/a b.txt"
   "\"in/a b.txt\""

   > tomlQuoted "a\u{202e}b\u{9b}"
   "\"a\\u202eb\\u009b\""

   > tomlQuoted "\u{e0061}"
   "\"\\U000e0061\"" -}
export
tomlQuoted : String -> String
tomlQuoted text = "\"\{stringConcat (map tomlChar (chars text))}\""

tomlChar : Char -> String
tomlChar c
  | c == '\\' = "\\\\"
  | c == '"' = "\\\""
  | isControlChar c || hiddenAlone (charCode c) = codeEscape (charCode c)
  | otherwise = fromChars [c]

-- TOML's escape for the code point [n]: four hexadecimal digits, or eight
-- where four do not hold it.
codeEscape : Int -> String
codeEscape n
  | n < 0x10000 = "\\u\{escOneHex2 (n / 256)}\{escOneHex2 (n % 256)}"
  | otherwise =
    "\\U00\{escOneHex2 (n / 65536)}\{escOneHex2 (n / 256 % 256)}\{escOneHex2 (n % 256)}"

{- | The lines of `<dir>/medaka.toml`, or `None` when there is no manifest or
   it cannot be read. -}
export
readManifestAt : String -> <IO> Option (List ManifestLine)
readManifestAt dir = resultOr None (tryReadManifestAt dir)

{- | Whether [dir] has a `medaka.toml` entry, including a dangling or looping
   symbolic link. The read can then report the unreadable manifest. -}
export
manifestThere : String -> <IO> Bool
manifestThere dir = pathEntryExists "\{dir}/medaka.toml"

{- | The lines of `<dir>/medaka.toml`, `Ok None` when [dir] holds no manifest
   (`manifestThere`), and `Err` with the host's reason when it does and the
   manifest cannot be read. -}
export
tryReadManifestAt : String -> <IO> Result String (Option (List ManifestLine))
tryReadManifestAt dir =
  if manifestThere dir then
    map (src => Some (readManifestText src)) (readFile "\{dir}/medaka.toml")
  else
    Ok None

-- ── the target profile ──────────────────────────────────────────────────────

{- | The fault of the key [key] holding a value that is not a string: [remedy]
   says what to write, with an example.

   > notAString "m" "a directory, such as `m = \"lib\"`"
   "`m` is not a string; write a directory, such as `m = \"lib\"`" -}
export
notAString : String -> String -> String
notAString key remedy = "`\{key}` is not a string; write \{remedy}"

{- | The fault of the key [key] whose path value holds the control character
   [code] (`controlIn`).

   > controlCharText "m" 10
   "`m` holds a control character (U+000A), which a path cannot hold; write the path without the escape" -}
export
controlCharText : String -> Int -> String
controlCharText key code =
  "`\{key}` holds a control character (\{codePointText code}), which a path cannot hold; write the path without the escape"

{- | The fault of the library name [name] that holds the control character
   [code] (`controlIn`).  The name is printed as TOML writes it, so the text
   holds no raw control character.

   > controlNameText "a\nb" 10
   "`\"a\\nb\"` holds a control character (U+000A), which a library name cannot hold; write the name without the escape" -}
export
controlNameText : String -> Int -> String
controlNameText name code =
  "`\{display (TString name)}` holds a control character (\{codePointText code}), which a library name cannot hold; write the name without the escape"

{- | The line that writes [value] under [key], as the reader reads it back: the
   key bare when it is a bare key and a basic string otherwise, the value a
   basic string.

   > keyValueLine "twice" "../dep/vendor"
   "twice = \"../dep/vendor\""

   > keyValueLine "stdc++" "vendor/lib"
   "\"stdc++\" = \"vendor/lib\""

   > keyValueLine "a\"b" "d\\e"
   "\"a\\\"b\" = \"d\\\\e\"" -}
export
keyValueLine : String -> String -> String
keyValueLine key value = "\{keyText key} = \{display (TString value)}"

-- [key] as a line writes it: bare when `toml.parse` reads the bare text as the
-- key itself, a basic string otherwise.
keyText : String -> String
keyText key = match parseKeepingRepeats "\{key} = \"\""
  Ok (Toml [(k, TString "")]) if k == key => key
  _ => display (TString key)

{- | A code point below U+0100 as `U+` and four uppercase hex digits.

   > codePointText 31
   "U+001F" -}
export
codePointText : Int -> String
codePointText code = "U+00\{toUpperAscii (escOneHex2 code)}"

{- | `profile` from the `[target]` section of a manifest's lines, `Ok None`
   when the manifest states no `[target]` key at all, and `Err` with the reason
   when it states one but no profile can be read from it.  A target that cannot
   be read is never treated as no target.  A line the reader refused is no key
   of the section: the package graph faults it at its line, and this reader
   adds no message of its own.

   > targetProfile (readManifestText "[target]\nprofile = \"wasmgc/edge\"")
   Ok (Some "wasmgc/edge")

   > targetProfile (readManifestText "[package]\nname = \"x\"")
   Ok None

   > targetProfile (readManifestText "[target]\nprofile = 42")
   Err "`profile` is not a string; write a profile name, such as `profile = \"wasmgc/node\"`"

   > targetProfile (readManifestText "[target]\nprofil = \"wasmgc/node\"")
   Err "it states no `profile`; write one, such as `profile = \"wasmgc/node\"`"

   > targetProfile (readManifestText "[target]\nprofile = 'x'")
   Ok None -}
export
targetProfile : List ManifestLine -> Result String (Option String)
targetProfile ls = match filter inTargetKey ls
  [] => Ok None
  stated => match firstKey "target" "profile" stated
    Some (TString p) => Ok (Some p)
    Some _ =>
      Err
        (notAString
          "profile"
          "a profile name, such as `profile = \"wasmgc/node\"`")
    None =>
      Err
        "it states no `profile`; write one, such as `profile = \"wasmgc/node\"`"

{- | The line a fault of the manifest's `[target]` is at: the line
   `targetProfile` reads `profile` from, else the first header that opens
   `[target]` or one of its sub-tables.  A header is matched by the section it
   opens, as `toml.parse` names it, so every spelling of it is the header.

   > targetLine (readManifestText "[package]\nname = \"x\"\n\n[target]\nprofile = 5")
   Some 5

   > targetLine (readManifestText "[package]\n\n[ target ]\nprofil = \"wasmgc/node\"")
   Some 3

   > targetLine (readManifestText "[\"target\"]\nprofil = \"wasmgc/node\"")
   Some 1

   > targetLine (readManifestText "[package]\nname = \"x\"")
   None -}
export
targetLine : List ManifestLine -> Option Int
targetLine ls = match linesOfKey (== "target") "profile" (filter inTargetKey ls)
  (KeyLine n _ _ _ _) :: _ => Some n
  _ => targetHeaderLine ls

targetHeaderLine : List ManifestLine -> Option Int
targetHeaderLine [] = None
targetHeaderLine ((HeaderLine n section _ _) :: rest) =
  if inTarget section then Some n else targetHeaderLine rest
targetHeaderLine (_ :: rest) = targetHeaderLine rest

-- Whether a line is a key of `[target]` or one of its sub-tables.
inTargetKey : ManifestLine -> Bool
inTargetKey (KeyLine _ section _ _ _) = inTarget section
inTargetKey _ = False

-- Whether [section] is `[target]` or one of its sub-tables.
inTarget : String -> Bool
inTarget section = section == "target" || startsWith "target." section

-- Whether [section] is `[dependencies]`, whose keys are dependency names.
export
isDependenciesSection : String -> Bool
isDependenciesSection section = section == "dependencies"

-- Whether the keys of [section] are names, not settings: `[dependencies]` and
-- `[foreign-libraries]`.  A key the compiler reads from every other section
-- (`site-root`, `allow-internal`) is not read here, where a package or a
-- library may be called by it.
export
holdsNames : String -> Bool
holdsNames section =
  isDependenciesSection section || section == "foreign-libraries"

-- The value of the first line of [key] under the header [section] among [ls]
-- (`linesOfKey`).
export
firstKey : String -> String -> List ManifestLine -> Option TomlValue
firstKey section key = firstKeyWhere (== section) key

{- | The value of the first line of [key] in a section [inSection] holds, among
   [ls]: `None` when there is none, or when the first is a line the reader
   refused.  The first occurrence of a key decides, even when the reader refuses
   it.

   > firstKeyWhere (/= "dependencies") "k" (readManifestText "[dependencies]\nk = 1\n[p]\nk = 2")
   Some (TInt 2) -}
export
firstKeyWhere : (String -> Bool) ->
  String ->
  List ManifestLine ->
  Option TomlValue
firstKeyWhere inSection key ls = valueOfFirst (linesOfKey inSection key ls)

{- | The value of the first of [ls]: `None` when there is none, or when the
   first is a line the reader refused, which has no value.  The first
   occurrence of a key decides, even when the reader refuses it. -}
export
valueOfFirst : List ManifestLine -> Option TomlValue
valueOfFirst ((KeyLine _ _ _ v _) :: _) = Some v
valueOfFirst _ = None

{- | The lines of [ls] for [key] in a section [inSection] holds: each key line
   of the key, and each refused line whose key (`lineKey`) it is, in order.  A
   refused line is in the section its header opened.

   > linesOfKey (== "lint") "internal" (readManifestText "[lint]\ninternal = True\ninternal = true")
   [RefusedLine 2 "internal = True" "unsupported value for key 'internal': True (expected a quoted string, a string array, an integer, or true/false)" None, KeyLine 3 "lint" "internal" (TBool True) "internal = true"] -}
export
linesOfKey : (String -> Bool) ->
  String ->
  List ManifestLine ->
  List ManifestLine
linesOfKey inSection key ls = go "" ls
  where
    go _ [] = []
    go section (l :: rest) = match l
      HeaderLine _ opened _ _ => go opened rest
      KeyLine _ s k _ _ if inSection s && k == key => l :: go section rest
      RefusedLine _ text _ _ if inSection section && lineKey text == Some key =>
        l :: go section rest
      _ => go section rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("toml") ((mem "Toml" true) (mem "TomlValue" true) (mem "parseKeepingRepeats" false))))
(DUse false (UseAlias ("list") "L"))
(DUse false (UseGroup ("string") ((mem "startsWith" false) (mem "lines" false) (mem "trimAscii" false) (mem "drop" false) (mem "fromChars" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "chars" false) (mem "toUpperAscii" false) (mem "join" false))))
(DUse false (UseGroup ("support" "char") ((mem "hiddenAlone" false) (mem "isControlChar" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "escOneHex2" false))))
(DData Public "Opener" () ((variant "OpensString" (ConPos (TyCon "String"))) (variant "OpensArray" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Opener")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OpensString" (PVar "$der$a0")) (PCon "OpensString" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OpensArray" (PVar "$der$a0")) (PCon "OpensArray" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Opener")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OpensString" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OpensString ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OpensArray" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OpensArray ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "ManifestLine" () ((variant "HeaderLine" (ConPos (TyCon "Int") (TyCon "String") (TyCon "Bool") (TyCon "String"))) (variant "KeyLine" (ConPos (TyCon "Int") (TyCon "String") (TyCon "String") (TyCon "TomlValue") (TyCon "String"))) (variant "RefusedLine" (ConPos (TyCon "Int") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Opener"))))) ())
(DImpl true "Eq" ((TyCon "ManifestLine")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "HeaderLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "HeaderLine" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3")))) (arm (PTuple (PCon "KeyLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "KeyLine" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple (PCon "RefusedLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "RefusedLine" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ManifestLine")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "HeaderLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "HeaderLine ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3"))))) (arm (PCon "KeyLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "KeyLine ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a4"))))) (arm (PCon "RefusedLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "RefusedLine ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))))))))
(DTypeSig true "readManifestText" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ManifestLine"))))
(DFunDef false "readManifestText" ((PVar "text")) (EApp (EApp (EApp (EApp (EVar "readFrom") (ELit (LInt 1))) (ELit (LString ""))) (EVar "omEmpty")) (EApp (EVar "lines") (EApp (EVar "withoutBom") (EVar "text")))))
(DTypeSig true "withoutBom" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "withoutBom" ((PVar "text")) (EApp (EApp (EVar "optionOr") (EVar "text")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "﻿"))) (EVar "text"))))
(DTypeSig false "readFrom" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ManifestLine")))))))
(DFunDef false "readFrom" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "readFrom" ((PVar "n") (PVar "section") (PVar "counts") (PCons (PVar "l") (PVar "rest"))) (EMatch (EApp (EVar "lineReading") (EVar "l")) (arm (PCon "Blank") () (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "section")) (EVar "counts")) (EVar "rest"))) (arm (PCon "Key" (PVar "k") (PVar "v")) () (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "KeyLine") (EVar "n")) (EVar "section")) (EVar "k")) (EVar "v")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "section")) (EVar "counts")) (EVar "rest")))) (arm (PCon "Table" (PVar "name")) () (EBlock (DoLet false false (PVar "opened") (EApp (EApp (EVar "inLastElement") (EVar "name")) (EVar "counts"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "HeaderLine") (EVar "n")) (EVar "opened")) (EVar "False")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "opened")) (EVar "counts")) (EVar "rest")))))) (arm (PCon "ArrayTable" (PVar "name")) () (EBlock (DoLet false false (PVar "array") (EApp (EApp (EVar "inLastElement") (EVar "name")) (EVar "counts"))) (DoLet false false (PVar "idx") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "array")) (EVar "counts")))) (DoLet false false (PVar "opened") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "array"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "idx")))) (ELit (LString "")))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "HeaderLine") (EVar "n")) (EVar "opened")) (EVar "True")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "opened")) (EApp (EApp (EApp (EVar "omInsert") (EVar "array")) (EBinOp "+" (EVar "idx") (ELit (LInt 1)))) (EVar "counts"))) (EVar "rest")))))) (arm (PCon "Refused" (PVar "why")) () (EMatch (EApp (EVar "openerOf") (EVar "l")) (arm (PCon "Some" (PVar "opens")) () (EListLit (EApp (EApp (EApp (EApp (EVar "RefusedLine") (EVar "n")) (EVar "l")) (EVar "why")) (EApp (EVar "Some") (EVar "opens"))))) (arm (PCon "None") () (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "RefusedLine") (EVar "n")) (EVar "l")) (EVar "why")) (EVar "None")) (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "section")) (EVar "counts")) (EVar "rest"))))))))
(DTypeSig false "inLastElement" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyCon "String"))))
(DFunDef false "inLastElement" ((PVar "name") (PVar "counts")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "before")) (EVar "before")) (clause ((PList (PVar "own")) (PVar "before")) (EBinOp "::" (EVar "own") (EVar "before"))) (clause ((PCons (PVar "part") (PVar "rest")) (PVar "before")) (EBlock (DoLet false false (PVar "here") (EBinOp "::" (EVar "part") (EVar "before"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "join") (ELit (LString "."))) (EApp (EVar "L.reverse") (EVar "here")))) (EVar "counts")) (arm (PCon "Some" (PVar "seen")) () (EBinOp "::" (EApp (EVar "intToString") (EBinOp "-" (EVar "seen") (ELit (LInt 1)))) (EVar "here"))) (arm (PCon "None") () (EVar "here"))))))))) (EApp (EApp (EVar "join") (ELit (LString "."))) (EApp (EVar "L.reverse") (EApp (EApp (EVar "go") (EApp (EApp (EVar "nameParts") (EListLit)) (EApp (EVar "chars") (EVar "name")))) (EListLit))))))
(DTypeSig false "nameParts" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "nameParts" ((PVar "acc") (PList)) (EListLit (EApp (EVar "fromChars") (EApp (EVar "L.reverse") (EVar "acc")))))
(DFunDef false "nameParts" ((PVar "acc") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "."))) (EBinOp "::" (EApp (EVar "fromChars") (EApp (EVar "L.reverse") (EVar "acc"))) (EApp (EApp (EVar "nameParts") (EListLit)) (EVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "afterQuote") (ELit (LChar "\""))) (EVar "rest"))) (DoLet false false (PVar "quoted") (EBinOp "::" (EVar "c") (EApp (EApp (EVar "L.take") (EBinOp "-" (EApp (EVar "length") (EVar "rest")) (EApp (EVar "length") (EVar "after")))) (EVar "rest")))) (DoExpr (EApp (EApp (EVar "nameParts") (EBinOp "++" (EApp (EVar "L.reverse") (EVar "quoted")) (EVar "acc"))) (EVar "after")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "nameParts") (EBinOp "::" (EVar "c") (EVar "acc"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DData Private "Reading" () ((variant "Blank" (ConPos)) (variant "Key" (ConPos (TyCon "String") (TyCon "TomlValue"))) (variant "Table" (ConPos (TyCon "String"))) (variant "ArrayTable" (ConPos (TyCon "String"))) (variant "Refused" (ConPos (TyCon "String")))) ())
(DTypeSig false "lineReading" (TyFun (TyCon "String") (TyCon "Reading")))
(DFunDef false "lineReading" ((PVar "l")) (EMatch (EApp (EVar "parseKeepingRepeats") (EVar "l")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Refused") (EApp (EApp (EVar "optionOr") (EVar "why")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "line 1: "))) (EVar "why"))))) (arm (PCon "Ok" (PCon "Toml" (PVar "entries"))) () (EMatch (EApp (EVar "inlineTableValue") (EVar "l")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Refused") (EVar "why"))) (arm (PCon "None") () (EMatch (EVar "entries") (arm (PList (PTuple (PVar "k") (PVar "v"))) () (EApp (EApp (EVar "Key") (EVar "k")) (EVar "v"))) (arm PWild () (EApp (EVar "headerReading") (EVar "l")))))))))
(DTypeSig false "inlineTableValue" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "inlineTableValue" ((PVar "l")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "keyAndValue") (EVar "l"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "key") (PVar "value")) () (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "{"))) (EVar "value")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unsupported value for key '")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EApp (EVar "trimAscii") (EApp (EVar "fromChars") (EApp (EVar "beforeComment") (EApp (EVar "chars") (EVar "value"))))))) (ELit (LString " (expected a quoted string, a string array, an integer, or true/false)")))) (EVar "None")))))))
(DTypeSig false "beforeComment" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "Char"))))
(DFunDef false "beforeComment" ((PList)) (EListLit))
(DFunDef false "beforeComment" ((PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "#"))) (EListLit) (EIf (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBinOp "==" (EVar "c") (ELit (LChar "'")))) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "afterString") (EVar "c")) (EVar "rest"))) (DoExpr (EBinOp "::" (EVar "c") (EBinOp "++" (EApp (EApp (EVar "L.take") (EBinOp "-" (EApp (EVar "length") (EVar "rest")) (EApp (EVar "length") (EVar "after")))) (EVar "rest")) (EApp (EVar "beforeComment") (EVar "after")))))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "c") (EApp (EVar "beforeComment") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "headerReading" (TyFun (TyCon "String") (TyCon "Reading")))
(DFunDef false "headerReading" ((PVar "l")) (EBlock (DoLet false false (PVar "once") (EApp (EVar "probedKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\nk = 0"))))) (DoLet false false (PVar "twice") (EApp (EVar "probedKey") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\nk = 0"))))) (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "once"))) (DoExpr (EIf (EBinOp "/=" (EVar "once") (EVar "twice")) (EApp (EVar "ArrayTable") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".0.k"))) (EVar "name")))) (EIf (EBinOp "/=" (EVar "once") (EApp (EVar "Some") (ELit (LString "k")))) (EApp (EVar "Table") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".k"))) (EVar "name")))) (EIf (EBinOp "==" (EApp (EVar "probedKey") (EBinOp "++" (EBinOp "++" (ELit (LString "[s]\n")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\nk = 0")))) (EApp (EVar "Some") (ELit (LString "k")))) (EApp (EVar "Table") (ELit (LString ""))) (EVar "Blank")))))))
(DTypeSig false "probedKey" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "probedKey" ((PVar "text")) (EMatch (EApp (EVar "parseKeepingRepeats") (EVar "text")) (arm (PCon "Ok" (PCon "Toml" (PCons (PTuple (PVar "k") PWild) PWild))) () (EApp (EVar "Some") (EVar "k"))) (arm PWild () (EVar "None"))))
(DTypeSig false "openerOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Opener"))))
(DFunDef false "openerOf" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "keyAndValue") (EVar "line"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "key") (PVar "value")) () (ELet false (PVar "quote") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "value")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "\"\"\""))) (EVar "value")) (EApp (EApp (EVar "startsWith") (ELit (LString "'''"))) (EVar "value"))) (EMatch (EApp (EApp (EVar "afterTriple") (EBinOp "==" (EVar "quote") (ELit (LString "\"")))) (EApp (EVar "chars") (EApp (EApp (EVar "drop") (ELit (LInt 3))) (EVar "value")))) (arm (PCon "None") () (EApp (EVar "Some") (EApp (EVar "OpensString") (EVar "key")))) (arm (PCon "Some" PWild) () (EVar "None"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "["))) (EVar "value")) (EApp (EVar "not") (EApp (EApp (EVar "arrayCloses") (ELit (LInt 0))) (EApp (EVar "chars") (EVar "value"))))) (EApp (EVar "Some") (EApp (EVar "OpensArray") (EVar "key"))) (EVar "None")))))))))
(DTypeSig false "keyAndValue" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "keyAndValue" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "cutAtKeyEnd") (EListLit)) (EApp (EVar "chars") (EVar "line")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "keyText") (PVar "value")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "probedKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "trimAscii") (EApp (EVar "fromChars") (EVar "keyText"))))) (ELit (LString " = 0"))))) (ELam ((PVar "key")) (EApp (EVar "Some") (ETuple (EVar "key") (EApp (EVar "trimAscii") (EApp (EVar "fromChars") (EVar "value"))))))))))))
(DTypeSig false "cutAtKeyEnd" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "Char")))))))
(DFunDef false "cutAtKeyEnd" (PWild (PList)) (EVar "None"))
(DFunDef false "cutAtKeyEnd" ((PVar "seen") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "="))) (EApp (EVar "Some") (ETuple (EApp (EVar "L.reverse") (EVar "seen")) (EVar "rest"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBinOp "==" (EVar "c") (ELit (LChar "'")))) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "afterQuote") (EVar "c")) (EVar "rest"))) (DoLet false false (PVar "quoted") (EApp (EApp (EVar "L.take") (EBinOp "-" (EApp (EVar "length") (EVar "rest")) (EApp (EVar "length") (EVar "after")))) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "cutAtKeyEnd") (EBinOp "++" (EApp (EVar "L.reverse") (EVar "quoted")) (EBinOp "::" (EVar "c") (EVar "seen")))) (EVar "after")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "cutAtKeyEnd") (EBinOp "::" (EVar "c") (EVar "seen"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "lineKey" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lineKey" ((PVar "line")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "keyAndValue") (EVar "line"))))
(DTypeSig false "arrayCloses" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Bool"))))
(DFunDef false "arrayCloses" (PWild (PList)) (EVar "False"))
(DFunDef false "arrayCloses" ((PVar "depth") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "["))) (EApp (EApp (EVar "arrayCloses") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "rest")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "]"))) (EBinOp "||" (EBinOp "==" (EVar "depth") (ELit (LInt 1))) (EApp (EApp (EVar "arrayCloses") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "rest"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBinOp "==" (EVar "c") (ELit (LChar "'")))) (EApp (EApp (EVar "arrayCloses") (EVar "depth")) (EApp (EApp (EVar "afterString") (EVar "c")) (EVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "#"))) (EVar "False") (EIf (EVar "otherwise") (EApp (EApp (EVar "arrayCloses") (EVar "depth")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "afterString" (TyFun (TyCon "Char") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "Char")))))
(DFunDef false "afterString" ((PVar "quote") (PVar "cs")) (EIf (EBinOp "==" (EApp (EApp (EVar "L.take") (ELit (LInt 2))) (EVar "cs")) (EListLit (EVar "quote") (EVar "quote"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "afterTriple") (EBinOp "==" (EVar "quote") (ELit (LChar "\"")))) (EApp (EApp (EVar "L.drop") (ELit (LInt 2))) (EVar "cs")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "afterQuote") (EVar "quote")) (EVar "cs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "afterQuote" (TyFun (TyCon "Char") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "Char")))))
(DFunDef false "afterQuote" (PWild (PList)) (EListLit))
(DFunDef false "afterQuote" ((PVar "quote") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (EVar "quote")) (EVar "rest") (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EBinOp "==" (EVar "quote") (ELit (LChar "\"")))) (EApp (EApp (EVar "afterQuote") (EVar "quote")) (EApp (EApp (EVar "L.drop") (ELit (LInt 1))) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "afterQuote") (EVar "quote")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "afterTriple" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Char"))))))
(DFunDef false "afterTriple" ((PVar "basic") (PVar "cs")) (ELetGroup ((lgb "quote" (clause () (EIf (EVar "basic") (ELit (LChar "\"")) (ELit (LChar "'"))))) (lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "&&" (EVar "basic") (EBinOp "==" (EVar "c") (ELit (LChar "\\")))) (EApp (EVar "go") (EApp (EApp (EVar "L.drop") (ELit (LInt 1))) (EVar "rest"))) (EIf (EBinOp "==" (EVar "c") (EVar "quote")) (EBlock (DoLet false false (PVar "more") (EApp (EVar "length") (EApp (EApp (EVar "L.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "quote")))) (EVar "rest")))) (DoExpr (EIf (EBinOp ">=" (EVar "more") (ELit (LInt 2))) (EApp (EVar "Some") (EApp (EApp (EVar "L.drop") (EVar "more")) (EVar "rest"))) (EApp (EVar "go") (EApp (EApp (EVar "L.drop") (EVar "more")) (EVar "rest")))))) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "cs"))))
(DTypeSig true "controlIn" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "controlIn" ((PVar "value")) (EApp (EApp (EVar "map") (EVar "charCode")) (EApp (EApp (EVar "find") (EVar "isControlChar")) (EApp (EVar "chars") (EVar "value")))))
(DTypeSig true "controlsEscaped" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "controlsEscaped" ((PVar "text")) (ELetGroup ((lgb "spelled" (clause ((PVar "c")) (EIf (EApp (EVar "isControlChar") (EVar "c")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "TString") (EApp (EVar "fromChars") (EListLit (EVar "c")))) (EVar "display")) (EVar "unquoted")) (EApp (EVar "fromChars") (EListLit (EVar "c")))))) (lgb "unquoted" (clause ((PVar "quoted")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "L.drop") (ELit (LInt 1))) (EApp (EVar "chars") (EVar "quoted")))) (DoExpr (EApp (EVar "fromChars") (EApp (EApp (EVar "L.take") (EBinOp "-" (EApp (EVar "length") (EVar "inner")) (ELit (LInt 1)))) (EVar "inner")))))))) (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EVar "spelled")) (EApp (EVar "chars") (EVar "text"))))))
(DTypeSig true "tomlQuoted" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "tomlQuoted" ((PVar "text")) (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "$core.display") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EVar "tomlChar")) (EApp (EVar "chars") (EVar "text")))))) (ELit (LString "\""))))
(DTypeSig false "tomlChar" (TyFun (TyCon "Char") (TyCon "String")))
(DFunDef false "tomlChar" ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (ELit (LString "\\\\")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (ELit (LString "\\\"")) (EIf (EBinOp "||" (EApp (EVar "isControlChar") (EVar "c")) (EApp (EVar "hiddenAlone") (EApp (EVar "charCode") (EVar "c")))) (EApp (EVar "codeEscape") (EApp (EVar "charCode") (EVar "c"))) (EIf (EVar "otherwise") (EApp (EVar "fromChars") (EListLit (EVar "c"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "codeEscape" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "codeEscape" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 65536))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\\u")) (EApp (EVar "$core.display") (EApp (EVar "escOneHex2") (EBinOp "/" (EVar "n") (ELit (LInt 256)))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "escOneHex2") (EBinOp "%" (EVar "n") (ELit (LInt 256)))))) (ELit (LString ""))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\\U00")) (EApp (EVar "$core.display") (EApp (EVar "escOneHex2") (EBinOp "/" (EVar "n") (ELit (LInt 65536)))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "escOneHex2") (EBinOp "%" (EBinOp "/" (EVar "n") (ELit (LInt 256))) (ELit (LInt 256)))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "escOneHex2") (EBinOp "%" (EVar "n") (ELit (LInt 256)))))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "readManifestAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ManifestLine"))))))
(DFunDef false "readManifestAt" ((PVar "dir")) (EApp (EApp (EVar "resultOr") (EVar "None")) (EApp (EVar "tryReadManifestAt") (EVar "dir"))))
(DTypeSig true "manifestThere" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "manifestThere" ((PVar "dir")) (EApp (EVar "pathEntryExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))))
(DTypeSig true "tryReadManifestAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ManifestLine")))))))
(DFunDef false "tryReadManifestAt" ((PVar "dir")) (EIf (EApp (EVar "manifestThere") (EVar "dir")) (EApp (EApp (EVar "map") (ELam ((PVar "src")) (EApp (EVar "Some") (EApp (EVar "readManifestText") (EVar "src"))))) (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml"))))) (EApp (EVar "Ok") (EVar "None"))))
(DTypeSig true "notAString" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "notAString" ((PVar "key") (PVar "remedy")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` is not a string; write "))) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ""))))
(DTypeSig true "controlCharText" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "controlCharText" ((PVar "key") (PVar "code")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` holds a control character ("))) (EApp (EVar "$core.display") (EApp (EVar "codePointText") (EVar "code")))) (ELit (LString "), which a path cannot hold; write the path without the escape"))))
(DTypeSig true "controlNameText" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "controlNameText" ((PVar "name") (PVar "code")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "display") (EApp (EVar "TString") (EVar "name"))))) (ELit (LString "` holds a control character ("))) (EApp (EVar "$core.display") (EApp (EVar "codePointText") (EVar "code")))) (ELit (LString "), which a library name cannot hold; write the name without the escape"))))
(DTypeSig true "keyValueLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "keyValueLine" ((PVar "key") (PVar "value")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "keyText") (EVar "key")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "display") (EApp (EVar "TString") (EVar "value"))))) (ELit (LString ""))))
(DTypeSig false "keyText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "keyText" ((PVar "key")) (EMatch (EApp (EVar "parseKeepingRepeats") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " = \"\"")))) (arm (PCon "Ok" (PCon "Toml" (PList (PTuple (PVar "k") (PCon "TString" (PLit (LString ""))))))) ((GBool (EBinOp "==" (EVar "k") (EVar "key")))) (EVar "key")) (arm PWild () (EApp (EVar "display") (EApp (EVar "TString") (EVar "key"))))))
(DTypeSig true "codePointText" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "codePointText" ((PVar "code")) (EBinOp "++" (EBinOp "++" (ELit (LString "U+00")) (EApp (EVar "$core.display") (EApp (EVar "toUpperAscii") (EApp (EVar "escOneHex2") (EVar "code"))))) (ELit (LString ""))))
(DTypeSig true "targetProfile" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "targetProfile" ((PVar "ls")) (EMatch (EApp (EApp (EVar "filter") (EVar "inTargetKey")) (EVar "ls")) (arm (PList) () (EApp (EVar "Ok") (EVar "None"))) (arm (PVar "stated") () (EMatch (EApp (EApp (EApp (EVar "firstKey") (ELit (LString "target"))) (ELit (LString "profile"))) (EVar "stated")) (arm (PCon "Some" (PCon "TString" (PVar "p"))) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "p")))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "notAString") (ELit (LString "profile"))) (ELit (LString "a profile name, such as `profile = \"wasmgc/node\"`"))))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "it states no `profile`; write one, such as `profile = \"wasmgc/node\"`"))))))))
(DTypeSig true "targetLine" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "targetLine" ((PVar "ls")) (EMatch (EApp (EApp (EApp (EVar "linesOfKey") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "target"))))) (ELit (LString "profile"))) (EApp (EApp (EVar "filter") (EVar "inTargetKey")) (EVar "ls"))) (arm (PCons (PCon "KeyLine" (PVar "n") PWild PWild PWild PWild) PWild) () (EApp (EVar "Some") (EVar "n"))) (arm PWild () (EApp (EVar "targetHeaderLine") (EVar "ls")))))
(DTypeSig false "targetHeaderLine" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "targetHeaderLine" ((PList)) (EVar "None"))
(DFunDef false "targetHeaderLine" ((PCons (PCon "HeaderLine" (PVar "n") (PVar "section") PWild PWild) (PVar "rest"))) (EIf (EApp (EVar "inTarget") (EVar "section")) (EApp (EVar "Some") (EVar "n")) (EApp (EVar "targetHeaderLine") (EVar "rest"))))
(DFunDef false "targetHeaderLine" ((PCons PWild (PVar "rest"))) (EApp (EVar "targetHeaderLine") (EVar "rest")))
(DTypeSig false "inTargetKey" (TyFun (TyCon "ManifestLine") (TyCon "Bool")))
(DFunDef false "inTargetKey" ((PCon "KeyLine" PWild (PVar "section") PWild PWild PWild)) (EApp (EVar "inTarget") (EVar "section")))
(DFunDef false "inTargetKey" (PWild) (EVar "False"))
(DTypeSig false "inTarget" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "inTarget" ((PVar "section")) (EBinOp "||" (EBinOp "==" (EVar "section") (ELit (LString "target"))) (EApp (EApp (EVar "startsWith") (ELit (LString "target."))) (EVar "section"))))
(DTypeSig true "isDependenciesSection" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDependenciesSection" ((PVar "section")) (EBinOp "==" (EVar "section") (ELit (LString "dependencies"))))
(DTypeSig true "holdsNames" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "holdsNames" ((PVar "section")) (EBinOp "||" (EApp (EVar "isDependenciesSection") (EVar "section")) (EBinOp "==" (EVar "section") (ELit (LString "foreign-libraries")))))
(DTypeSig true "firstKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "Option") (TyCon "TomlValue"))))))
(DFunDef false "firstKey" ((PVar "section") (PVar "key")) (EApp (EApp (EVar "firstKeyWhere") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "section")))) (EVar "key")))
(DTypeSig true "firstKeyWhere" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "Option") (TyCon "TomlValue"))))))
(DFunDef false "firstKeyWhere" ((PVar "inSection") (PVar "key") (PVar "ls")) (EApp (EVar "valueOfFirst") (EApp (EApp (EApp (EVar "linesOfKey") (EVar "inSection")) (EVar "key")) (EVar "ls"))))
(DTypeSig true "valueOfFirst" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "Option") (TyCon "TomlValue"))))
(DFunDef false "valueOfFirst" ((PCons (PCon "KeyLine" PWild PWild PWild (PVar "v") PWild) PWild)) (EApp (EVar "Some") (EVar "v")))
(DFunDef false "valueOfFirst" (PWild) (EVar "None"))
(DTypeSig true "linesOfKey" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "List") (TyCon "ManifestLine"))))))
(DFunDef false "linesOfKey" ((PVar "inSection") (PVar "key") (PVar "ls")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "section") (PCons (PVar "l") (PVar "rest"))) (EMatch (EVar "l") (arm (PCon "HeaderLine" PWild (PVar "opened") PWild PWild) () (EApp (EApp (EVar "go") (EVar "opened")) (EVar "rest"))) (arm (PCon "KeyLine" PWild (PVar "s") (PVar "k") PWild PWild) ((GBool (EBinOp "&&" (EApp (EVar "inSection") (EVar "s")) (EBinOp "==" (EVar "k") (EVar "key"))))) (EBinOp "::" (EVar "l") (EApp (EApp (EVar "go") (EVar "section")) (EVar "rest")))) (arm (PCon "RefusedLine" PWild (PVar "text") PWild PWild) ((GBool (EBinOp "&&" (EApp (EVar "inSection") (EVar "section")) (EBinOp "==" (EApp (EVar "lineKey") (EVar "text")) (EApp (EVar "Some") (EVar "key")))))) (EBinOp "::" (EVar "l") (EApp (EApp (EVar "go") (EVar "section")) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "go") (EVar "section")) (EVar "rest"))))))) (EApp (EApp (EVar "go") (ELit (LString ""))) (EVar "ls"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("toml") ((mem "Toml" true) (mem "TomlValue" true) (mem "parseKeepingRepeats" false))))
(DUse false (UseAlias ("list") "L"))
(DUse false (UseGroup ("string") ((mem "startsWith" false) (mem "lines" false) (mem "trimAscii" false) (mem "drop" false) (mem "fromChars" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "chars" false) (mem "toUpperAscii" false) (mem "join" false))))
(DUse false (UseGroup ("support" "char") ((mem "hiddenAlone" false) (mem "isControlChar" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "escOneHex2" false))))
(DData Public "Opener" () ((variant "OpensString" (ConPos (TyCon "String"))) (variant "OpensArray" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Opener")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OpensString" (PVar "$der$a0")) (PCon "OpensString" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OpensArray" (PVar "$der$a0")) (PCon "OpensArray" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Opener")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OpensString" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OpensString ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OpensArray" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OpensArray ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "ManifestLine" () ((variant "HeaderLine" (ConPos (TyCon "Int") (TyCon "String") (TyCon "Bool") (TyCon "String"))) (variant "KeyLine" (ConPos (TyCon "Int") (TyCon "String") (TyCon "String") (TyCon "TomlValue") (TyCon "String"))) (variant "RefusedLine" (ConPos (TyCon "Int") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Opener"))))) ())
(DImpl true "Eq" ((TyCon "ManifestLine")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "HeaderLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "HeaderLine" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3")))) (arm (PTuple (PCon "KeyLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "KeyLine" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple (PCon "RefusedLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "RefusedLine" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ManifestLine")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "HeaderLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "HeaderLine ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3"))))) (arm (PCon "KeyLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "KeyLine ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a4"))))) (arm (PCon "RefusedLine" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "RefusedLine ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))))))))
(DTypeSig true "readManifestText" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ManifestLine"))))
(DFunDef false "readManifestText" ((PVar "text")) (EApp (EApp (EApp (EApp (EVar "readFrom") (ELit (LInt 1))) (ELit (LString ""))) (EVar "omEmpty")) (EApp (EVar "lines") (EApp (EVar "withoutBom") (EVar "text")))))
(DTypeSig true "withoutBom" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "withoutBom" ((PVar "text")) (EApp (EApp (EVar "optionOr") (EVar "text")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "﻿"))) (EVar "text"))))
(DTypeSig false "readFrom" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ManifestLine")))))))
(DFunDef false "readFrom" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "readFrom" ((PVar "n") (PVar "section") (PVar "counts") (PCons (PVar "l") (PVar "rest"))) (EMatch (EApp (EVar "lineReading") (EVar "l")) (arm (PCon "Blank") () (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "section")) (EVar "counts")) (EVar "rest"))) (arm (PCon "Key" (PVar "k") (PVar "v")) () (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "KeyLine") (EVar "n")) (EVar "section")) (EVar "k")) (EVar "v")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "section")) (EVar "counts")) (EVar "rest")))) (arm (PCon "Table" (PVar "name")) () (EBlock (DoLet false false (PVar "opened") (EApp (EApp (EVar "inLastElement") (EVar "name")) (EVar "counts"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "HeaderLine") (EVar "n")) (EVar "opened")) (EVar "False")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "opened")) (EVar "counts")) (EVar "rest")))))) (arm (PCon "ArrayTable" (PVar "name")) () (EBlock (DoLet false false (PVar "array") (EApp (EApp (EVar "inLastElement") (EVar "name")) (EVar "counts"))) (DoLet false false (PVar "idx") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "array")) (EVar "counts")))) (DoLet false false (PVar "opened") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "array"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "idx")))) (ELit (LString "")))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "HeaderLine") (EVar "n")) (EVar "opened")) (EVar "True")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "opened")) (EApp (EApp (EApp (EVar "omInsert") (EVar "array")) (EBinOp "+" (EVar "idx") (ELit (LInt 1)))) (EVar "counts"))) (EVar "rest")))))) (arm (PCon "Refused" (PVar "why")) () (EMatch (EApp (EVar "openerOf") (EVar "l")) (arm (PCon "Some" (PVar "opens")) () (EListLit (EApp (EApp (EApp (EApp (EVar "RefusedLine") (EVar "n")) (EVar "l")) (EVar "why")) (EApp (EVar "Some") (EVar "opens"))))) (arm (PCon "None") () (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "RefusedLine") (EVar "n")) (EVar "l")) (EVar "why")) (EVar "None")) (EApp (EApp (EApp (EApp (EVar "readFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "section")) (EVar "counts")) (EVar "rest"))))))))
(DTypeSig false "inLastElement" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyCon "String"))))
(DFunDef false "inLastElement" ((PVar "name") (PVar "counts")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "before")) (EVar "before")) (clause ((PList (PVar "own")) (PVar "before")) (EBinOp "::" (EVar "own") (EVar "before"))) (clause ((PCons (PVar "part") (PVar "rest")) (PVar "before")) (EBlock (DoLet false false (PVar "here") (EBinOp "::" (EVar "part") (EVar "before"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "join") (ELit (LString "."))) (EApp (EVar "L.reverse") (EVar "here")))) (EVar "counts")) (arm (PCon "Some" (PVar "seen")) () (EBinOp "::" (EApp (EVar "intToString") (EBinOp "-" (EVar "seen") (ELit (LInt 1)))) (EVar "here"))) (arm (PCon "None") () (EVar "here"))))))))) (EApp (EApp (EVar "join") (ELit (LString "."))) (EApp (EVar "L.reverse") (EApp (EApp (EVar "go") (EApp (EApp (EVar "nameParts") (EListLit)) (EApp (EVar "chars") (EVar "name")))) (EListLit))))))
(DTypeSig false "nameParts" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "nameParts" ((PVar "acc") (PList)) (EListLit (EApp (EVar "fromChars") (EApp (EVar "L.reverse") (EVar "acc")))))
(DFunDef false "nameParts" ((PVar "acc") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "."))) (EBinOp "::" (EApp (EVar "fromChars") (EApp (EVar "L.reverse") (EVar "acc"))) (EApp (EApp (EVar "nameParts") (EListLit)) (EVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "afterQuote") (ELit (LChar "\""))) (EVar "rest"))) (DoLet false false (PVar "quoted") (EBinOp "::" (EVar "c") (EApp (EApp (EVar "L.take") (EBinOp "-" (EApp (EMethodRef "length") (EVar "rest")) (EApp (EMethodRef "length") (EVar "after")))) (EVar "rest")))) (DoExpr (EApp (EApp (EVar "nameParts") (EBinOp "++" (EApp (EVar "L.reverse") (EVar "quoted")) (EVar "acc"))) (EVar "after")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "nameParts") (EBinOp "::" (EVar "c") (EVar "acc"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DData Private "Reading" () ((variant "Blank" (ConPos)) (variant "Key" (ConPos (TyCon "String") (TyCon "TomlValue"))) (variant "Table" (ConPos (TyCon "String"))) (variant "ArrayTable" (ConPos (TyCon "String"))) (variant "Refused" (ConPos (TyCon "String")))) ())
(DTypeSig false "lineReading" (TyFun (TyCon "String") (TyCon "Reading")))
(DFunDef false "lineReading" ((PVar "l")) (EMatch (EApp (EVar "parseKeepingRepeats") (EVar "l")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Refused") (EApp (EApp (EVar "optionOr") (EVar "why")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "line 1: "))) (EVar "why"))))) (arm (PCon "Ok" (PCon "Toml" (PVar "entries"))) () (EMatch (EApp (EVar "inlineTableValue") (EVar "l")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Refused") (EVar "why"))) (arm (PCon "None") () (EMatch (EVar "entries") (arm (PList (PTuple (PVar "k") (PVar "v"))) () (EApp (EApp (EVar "Key") (EVar "k")) (EVar "v"))) (arm PWild () (EApp (EVar "headerReading") (EVar "l")))))))))
(DTypeSig false "inlineTableValue" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "inlineTableValue" ((PVar "l")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "keyAndValue") (EVar "l"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "key") (PVar "value")) () (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "{"))) (EVar "value")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unsupported value for key '")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EApp (EVar "trimAscii") (EApp (EVar "fromChars") (EApp (EVar "beforeComment") (EApp (EVar "chars") (EVar "value"))))))) (ELit (LString " (expected a quoted string, a string array, an integer, or true/false)")))) (EVar "None")))))))
(DTypeSig false "beforeComment" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "Char"))))
(DFunDef false "beforeComment" ((PList)) (EListLit))
(DFunDef false "beforeComment" ((PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "#"))) (EListLit) (EIf (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBinOp "==" (EVar "c") (ELit (LChar "'")))) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "afterString") (EVar "c")) (EVar "rest"))) (DoExpr (EBinOp "::" (EVar "c") (EBinOp "++" (EApp (EApp (EVar "L.take") (EBinOp "-" (EApp (EMethodRef "length") (EVar "rest")) (EApp (EMethodRef "length") (EVar "after")))) (EVar "rest")) (EApp (EVar "beforeComment") (EVar "after")))))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "c") (EApp (EVar "beforeComment") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "headerReading" (TyFun (TyCon "String") (TyCon "Reading")))
(DFunDef false "headerReading" ((PVar "l")) (EBlock (DoLet false false (PVar "once") (EApp (EVar "probedKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\nk = 0"))))) (DoLet false false (PVar "twice") (EApp (EVar "probedKey") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\nk = 0"))))) (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "once"))) (DoExpr (EIf (EBinOp "/=" (EVar "once") (EVar "twice")) (EApp (EVar "ArrayTable") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".0.k"))) (EVar "name")))) (EIf (EBinOp "/=" (EVar "once") (EApp (EVar "Some") (ELit (LString "k")))) (EApp (EVar "Table") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".k"))) (EVar "name")))) (EIf (EBinOp "==" (EApp (EVar "probedKey") (EBinOp "++" (EBinOp "++" (ELit (LString "[s]\n")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\nk = 0")))) (EApp (EVar "Some") (ELit (LString "k")))) (EApp (EVar "Table") (ELit (LString ""))) (EVar "Blank")))))))
(DTypeSig false "probedKey" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "probedKey" ((PVar "text")) (EMatch (EApp (EVar "parseKeepingRepeats") (EVar "text")) (arm (PCon "Ok" (PCon "Toml" (PCons (PTuple (PVar "k") PWild) PWild))) () (EApp (EVar "Some") (EVar "k"))) (arm PWild () (EVar "None"))))
(DTypeSig false "openerOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Opener"))))
(DFunDef false "openerOf" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "keyAndValue") (EVar "line"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "key") (PVar "value")) () (ELet false (PVar "quote") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "value")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "\"\"\""))) (EVar "value")) (EApp (EApp (EVar "startsWith") (ELit (LString "'''"))) (EVar "value"))) (EMatch (EApp (EApp (EVar "afterTriple") (EBinOp "==" (EVar "quote") (ELit (LString "\"")))) (EApp (EVar "chars") (EApp (EApp (EVar "drop") (ELit (LInt 3))) (EVar "value")))) (arm (PCon "None") () (EApp (EVar "Some") (EApp (EVar "OpensString") (EVar "key")))) (arm (PCon "Some" PWild) () (EVar "None"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "["))) (EVar "value")) (EApp (EVar "not") (EApp (EApp (EVar "arrayCloses") (ELit (LInt 0))) (EApp (EVar "chars") (EVar "value"))))) (EApp (EVar "Some") (EApp (EVar "OpensArray") (EVar "key"))) (EVar "None")))))))))
(DTypeSig false "keyAndValue" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "keyAndValue" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "cutAtKeyEnd") (EListLit)) (EApp (EVar "chars") (EVar "line")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "keyText") (PVar "value")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "probedKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "trimAscii") (EApp (EVar "fromChars") (EVar "keyText"))))) (ELit (LString " = 0"))))) (ELam ((PVar "key")) (EApp (EVar "Some") (ETuple (EVar "key") (EApp (EVar "trimAscii") (EApp (EVar "fromChars") (EVar "value"))))))))))))
(DTypeSig false "cutAtKeyEnd" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "Char")))))))
(DFunDef false "cutAtKeyEnd" (PWild (PList)) (EVar "None"))
(DFunDef false "cutAtKeyEnd" ((PVar "seen") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "="))) (EApp (EVar "Some") (ETuple (EApp (EVar "L.reverse") (EVar "seen")) (EVar "rest"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBinOp "==" (EVar "c") (ELit (LChar "'")))) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "afterQuote") (EVar "c")) (EVar "rest"))) (DoLet false false (PVar "quoted") (EApp (EApp (EVar "L.take") (EBinOp "-" (EApp (EMethodRef "length") (EVar "rest")) (EApp (EMethodRef "length") (EVar "after")))) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "cutAtKeyEnd") (EBinOp "++" (EApp (EVar "L.reverse") (EVar "quoted")) (EBinOp "::" (EVar "c") (EVar "seen")))) (EVar "after")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "cutAtKeyEnd") (EBinOp "::" (EVar "c") (EVar "seen"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "lineKey" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lineKey" ((PVar "line")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "keyAndValue") (EVar "line"))))
(DTypeSig false "arrayCloses" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Bool"))))
(DFunDef false "arrayCloses" (PWild (PList)) (EVar "False"))
(DFunDef false "arrayCloses" ((PVar "depth") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "["))) (EApp (EApp (EVar "arrayCloses") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "rest")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "]"))) (EBinOp "||" (EBinOp "==" (EVar "depth") (ELit (LInt 1))) (EApp (EApp (EVar "arrayCloses") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "rest"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBinOp "==" (EVar "c") (ELit (LChar "'")))) (EApp (EApp (EVar "arrayCloses") (EVar "depth")) (EApp (EApp (EVar "afterString") (EVar "c")) (EVar "rest"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "#"))) (EVar "False") (EIf (EVar "otherwise") (EApp (EApp (EVar "arrayCloses") (EVar "depth")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "afterString" (TyFun (TyCon "Char") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "Char")))))
(DFunDef false "afterString" ((PVar "quote") (PVar "cs")) (EIf (EBinOp "==" (EApp (EApp (EVar "L.take") (ELit (LInt 2))) (EVar "cs")) (EListLit (EVar "quote") (EVar "quote"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "afterTriple") (EBinOp "==" (EVar "quote") (ELit (LChar "\"")))) (EApp (EApp (EVar "L.drop") (ELit (LInt 2))) (EVar "cs")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "afterQuote") (EVar "quote")) (EVar "cs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "afterQuote" (TyFun (TyCon "Char") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "Char")))))
(DFunDef false "afterQuote" (PWild (PList)) (EListLit))
(DFunDef false "afterQuote" ((PVar "quote") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EVar "c") (EVar "quote")) (EVar "rest") (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EBinOp "==" (EVar "quote") (ELit (LChar "\"")))) (EApp (EApp (EVar "afterQuote") (EVar "quote")) (EApp (EApp (EVar "L.drop") (ELit (LInt 1))) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "afterQuote") (EVar "quote")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "afterTriple" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Char"))))))
(DFunDef false "afterTriple" ((PVar "basic") (PVar "cs")) (ELetGroup ((lgb "quote" (clause () (EIf (EVar "basic") (ELit (LChar "\"")) (ELit (LChar "'"))))) (lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "&&" (EVar "basic") (EBinOp "==" (EVar "c") (ELit (LChar "\\")))) (EApp (EVar "go") (EApp (EApp (EVar "L.drop") (ELit (LInt 1))) (EVar "rest"))) (EIf (EBinOp "==" (EVar "c") (EVar "quote")) (EBlock (DoLet false false (PVar "more") (EApp (EMethodRef "length") (EApp (EApp (EVar "L.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "quote")))) (EVar "rest")))) (DoExpr (EIf (EBinOp ">=" (EVar "more") (ELit (LInt 2))) (EApp (EVar "Some") (EApp (EApp (EVar "L.drop") (EVar "more")) (EVar "rest"))) (EApp (EVar "go") (EApp (EApp (EVar "L.drop") (EVar "more")) (EVar "rest")))))) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "cs"))))
(DTypeSig true "controlIn" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "controlIn" ((PVar "value")) (EApp (EApp (EMethodRef "map") (EVar "charCode")) (EApp (EApp (EDictApp "find") (EVar "isControlChar")) (EApp (EVar "chars") (EVar "value")))))
(DTypeSig true "controlsEscaped" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "controlsEscaped" ((PVar "text")) (ELetGroup ((lgb "spelled" (clause ((PVar "c")) (EIf (EApp (EVar "isControlChar") (EVar "c")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "TString") (EApp (EVar "fromChars") (EListLit (EVar "c")))) (EMethodRef "display")) (EVar "unquoted")) (EApp (EVar "fromChars") (EListLit (EVar "c")))))) (lgb "unquoted" (clause ((PVar "quoted")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "L.drop") (ELit (LInt 1))) (EApp (EVar "chars") (EVar "quoted")))) (DoExpr (EApp (EVar "fromChars") (EApp (EApp (EVar "L.take") (EBinOp "-" (EApp (EMethodRef "length") (EVar "inner")) (ELit (LInt 1)))) (EVar "inner")))))))) (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EVar "spelled")) (EApp (EVar "chars") (EVar "text"))))))
(DTypeSig true "tomlQuoted" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "tomlQuoted" ((PVar "text")) (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "$core.display") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EVar "tomlChar")) (EApp (EVar "chars") (EVar "text")))))) (ELit (LString "\""))))
(DTypeSig false "tomlChar" (TyFun (TyCon "Char") (TyCon "String")))
(DFunDef false "tomlChar" ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (ELit (LString "\\\\")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (ELit (LString "\\\"")) (EIf (EBinOp "||" (EApp (EVar "isControlChar") (EVar "c")) (EApp (EVar "hiddenAlone") (EApp (EVar "charCode") (EVar "c")))) (EApp (EVar "codeEscape") (EApp (EVar "charCode") (EVar "c"))) (EIf (EVar "otherwise") (EApp (EVar "fromChars") (EListLit (EVar "c"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "codeEscape" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "codeEscape" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 65536))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\\u")) (EApp (EVar "$core.display") (EApp (EVar "escOneHex2") (EBinOp "/" (EVar "n") (ELit (LInt 256)))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "escOneHex2") (EBinOp "%" (EVar "n") (ELit (LInt 256)))))) (ELit (LString ""))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\\U00")) (EApp (EVar "$core.display") (EApp (EVar "escOneHex2") (EBinOp "/" (EVar "n") (ELit (LInt 65536)))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "escOneHex2") (EBinOp "%" (EBinOp "/" (EVar "n") (ELit (LInt 256))) (ELit (LInt 256)))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "escOneHex2") (EBinOp "%" (EVar "n") (ELit (LInt 256)))))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "readManifestAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ManifestLine"))))))
(DFunDef false "readManifestAt" ((PVar "dir")) (EApp (EApp (EVar "resultOr") (EVar "None")) (EApp (EVar "tryReadManifestAt") (EVar "dir"))))
(DTypeSig true "manifestThere" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "manifestThere" ((PVar "dir")) (EApp (EVar "pathEntryExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))))
(DTypeSig true "tryReadManifestAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ManifestLine")))))))
(DFunDef false "tryReadManifestAt" ((PVar "dir")) (EIf (EApp (EVar "manifestThere") (EVar "dir")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "src")) (EApp (EVar "Some") (EApp (EVar "readManifestText") (EVar "src"))))) (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml"))))) (EApp (EVar "Ok") (EVar "None"))))
(DTypeSig true "notAString" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "notAString" ((PVar "key") (PVar "remedy")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` is not a string; write "))) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ""))))
(DTypeSig true "controlCharText" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "controlCharText" ((PVar "key") (PVar "code")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` holds a control character ("))) (EApp (EVar "$core.display") (EApp (EVar "codePointText") (EVar "code")))) (ELit (LString "), which a path cannot hold; write the path without the escape"))))
(DTypeSig true "controlNameText" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "controlNameText" ((PVar "name") (PVar "code")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EApp (EVar "TString") (EVar "name"))))) (ELit (LString "` holds a control character ("))) (EApp (EVar "$core.display") (EApp (EVar "codePointText") (EVar "code")))) (ELit (LString "), which a library name cannot hold; write the name without the escape"))))
(DTypeSig true "keyValueLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "keyValueLine" ((PVar "key") (PVar "value")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "keyText") (EVar "key")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EApp (EVar "TString") (EVar "value"))))) (ELit (LString ""))))
(DTypeSig false "keyText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "keyText" ((PVar "key")) (EMatch (EApp (EVar "parseKeepingRepeats") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " = \"\"")))) (arm (PCon "Ok" (PCon "Toml" (PList (PTuple (PVar "k") (PCon "TString" (PLit (LString ""))))))) ((GBool (EBinOp "==" (EVar "k") (EVar "key")))) (EVar "key")) (arm PWild () (EApp (EMethodRef "display") (EApp (EVar "TString") (EVar "key"))))))
(DTypeSig true "codePointText" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "codePointText" ((PVar "code")) (EBinOp "++" (EBinOp "++" (ELit (LString "U+00")) (EApp (EVar "$core.display") (EApp (EVar "toUpperAscii") (EApp (EVar "escOneHex2") (EVar "code"))))) (ELit (LString ""))))
(DTypeSig true "targetProfile" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "targetProfile" ((PVar "ls")) (EMatch (EApp (EApp (EMethodRef "filter") (EVar "inTargetKey")) (EVar "ls")) (arm (PList) () (EApp (EVar "Ok") (EVar "None"))) (arm (PVar "stated") () (EMatch (EApp (EApp (EApp (EVar "firstKey") (ELit (LString "target"))) (ELit (LString "profile"))) (EVar "stated")) (arm (PCon "Some" (PCon "TString" (PVar "p"))) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "p")))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "notAString") (ELit (LString "profile"))) (ELit (LString "a profile name, such as `profile = \"wasmgc/node\"`"))))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "it states no `profile`; write one, such as `profile = \"wasmgc/node\"`"))))))))
(DTypeSig true "targetLine" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "targetLine" ((PVar "ls")) (EMatch (EApp (EApp (EApp (EVar "linesOfKey") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "target"))))) (ELit (LString "profile"))) (EApp (EApp (EMethodRef "filter") (EVar "inTargetKey")) (EVar "ls"))) (arm (PCons (PCon "KeyLine" (PVar "n") PWild PWild PWild PWild) PWild) () (EApp (EVar "Some") (EVar "n"))) (arm PWild () (EApp (EVar "targetHeaderLine") (EVar "ls")))))
(DTypeSig false "targetHeaderLine" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "targetHeaderLine" ((PList)) (EVar "None"))
(DFunDef false "targetHeaderLine" ((PCons (PCon "HeaderLine" (PVar "n") (PVar "section") PWild PWild) (PVar "rest"))) (EIf (EApp (EVar "inTarget") (EVar "section")) (EApp (EVar "Some") (EVar "n")) (EApp (EVar "targetHeaderLine") (EVar "rest"))))
(DFunDef false "targetHeaderLine" ((PCons PWild (PVar "rest"))) (EApp (EVar "targetHeaderLine") (EVar "rest")))
(DTypeSig false "inTargetKey" (TyFun (TyCon "ManifestLine") (TyCon "Bool")))
(DFunDef false "inTargetKey" ((PCon "KeyLine" PWild (PVar "section") PWild PWild PWild)) (EApp (EVar "inTarget") (EVar "section")))
(DFunDef false "inTargetKey" (PWild) (EVar "False"))
(DTypeSig false "inTarget" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "inTarget" ((PVar "section")) (EBinOp "||" (EBinOp "==" (EVar "section") (ELit (LString "target"))) (EApp (EApp (EVar "startsWith") (ELit (LString "target."))) (EVar "section"))))
(DTypeSig true "isDependenciesSection" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDependenciesSection" ((PVar "section")) (EBinOp "==" (EVar "section") (ELit (LString "dependencies"))))
(DTypeSig true "holdsNames" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "holdsNames" ((PVar "section")) (EBinOp "||" (EApp (EVar "isDependenciesSection") (EVar "section")) (EBinOp "==" (EVar "section") (ELit (LString "foreign-libraries")))))
(DTypeSig true "firstKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "Option") (TyCon "TomlValue"))))))
(DFunDef false "firstKey" ((PVar "section") (PVar "key")) (EApp (EApp (EVar "firstKeyWhere") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "section")))) (EVar "key")))
(DTypeSig true "firstKeyWhere" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "Option") (TyCon "TomlValue"))))))
(DFunDef false "firstKeyWhere" ((PVar "inSection") (PVar "key") (PVar "ls")) (EApp (EVar "valueOfFirst") (EApp (EApp (EApp (EVar "linesOfKey") (EVar "inSection")) (EVar "key")) (EVar "ls"))))
(DTypeSig true "valueOfFirst" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "Option") (TyCon "TomlValue"))))
(DFunDef false "valueOfFirst" ((PCons (PCon "KeyLine" PWild PWild PWild (PVar "v") PWild) PWild)) (EApp (EVar "Some") (EVar "v")))
(DFunDef false "valueOfFirst" (PWild) (EVar "None"))
(DTypeSig true "linesOfKey" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "List") (TyCon "ManifestLine"))))))
(DFunDef false "linesOfKey" ((PVar "inSection") (PVar "key") (PVar "ls")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "section") (PCons (PVar "l") (PVar "rest"))) (EMatch (EVar "l") (arm (PCon "HeaderLine" PWild (PVar "opened") PWild PWild) () (EApp (EApp (EVar "go") (EVar "opened")) (EVar "rest"))) (arm (PCon "KeyLine" PWild (PVar "s") (PVar "k") PWild PWild) ((GBool (EBinOp "&&" (EApp (EVar "inSection") (EVar "s")) (EBinOp "==" (EVar "k") (EVar "key"))))) (EBinOp "::" (EVar "l") (EApp (EApp (EVar "go") (EVar "section")) (EVar "rest")))) (arm (PCon "RefusedLine" PWild (PVar "text") PWild PWild) ((GBool (EBinOp "&&" (EApp (EVar "inSection") (EVar "section")) (EBinOp "==" (EApp (EVar "lineKey") (EVar "text")) (EApp (EVar "Some") (EVar "key")))))) (EBinOp "::" (EVar "l") (EApp (EApp (EVar "go") (EVar "section")) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "go") (EVar "section")) (EVar "rest"))))))) (EApp (EApp (EVar "go") (ELit (LString ""))) (EVar "ls"))))
