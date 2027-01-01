# toml

A reader for a subset of TOML.

Import it in either form:

```
import toml          -- Toml.parse
import toml.{parse}  -- parse
```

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
definition and says on which line the first was.

## The document

### `TomlValue`

```
data TomlValue
  = TString String
  | TArray (List String)
  | TInt Int
  | TBool Bool
```

A value: a string, an array of strings, an integer, or a boolean.

Instances: `Eq`, `Debug`, [`Display`](#display-tomlvalue)

[Source of `TomlValue`](../../stdlib/toml.mdk#L86)

### `Toml`

```
data Toml
  = Toml (List (String, TomlValue))
```

Types: [`TomlValue`](#tomlvalue)

A parsed document: its keys, qualified by section, with their values.

Instances: `Eq`, `Debug`, [`Display`](#display-toml)

[Source of `Toml`](../../stdlib/toml.mdk#L93)

## Parsing

### `parse`

```
parse : String -> Result String Toml
parse s
```

Types: [`Result`](core.md#result)

The document written in a TOML string, or `Err` with a message for
the first line that could not be read.

Keys are qualified by their section. Comments and blank lines are
ignored. A key defined twice in one table is an error, and so is a
`[table]` opened twice; each error names its line (see above).

An inline table's members are qualified as if written under a header of
its key; `{}` adds none. A `[table]` header, or a second definition, of
the name of an inline table is an error.

```medaka
> parse "[package]\nname = \"hello\"\nversion = \"0.1.0\""
Ok (Toml [("package.name", TString "hello"), ("package.version", TString "0.1.0")])
> parse "[[gate]]\nname = \"a\"\n[[gate]]\nname = \"b\""
Ok (Toml [("gate.0.name", TString "a"), ("gate.1.name", TString "b")])
> parse "[[case]]\nenv = { LANG = \"C\", deep = { n = 1 } }\nnone = {}"
Ok (Toml [("case.0.env.LANG", TString "C"), ("case.0.env.deep.n", TInt 1)])
> parse "port = 80\nport = 8080"
Err "line 2: key 'port' is defined twice (first on line 1); a TOML document defines a key once"
> parse "log = \"brief\"\n[log]\nlevel = 2"
Err "line 2: 'log' is written as a key on line 1 and as the table `log` on line 2; a TOML document gives a name one meaning"
```

[Source of `parse`](../../stdlib/toml.mdk#L1288)

### `tableNames`

```
tableNames : String -> Result String (List String)
tableNames s
```

Types: [`Result`](core.md#result)

The tables a document opens, in the order written, named as `parse`
qualifies their keys: `[a]` is `"a"` and the `i`-th `[[g]]` is `"g.i"`.
A table that holds no key is listed too, where `parse`'s keys cannot show
it. Refuses what `parse` refuses.

```medaka
> tableNames "[a]\n[b]\nrun = 1"
Ok ["a", "b"]
> tableNames "[[step]]\n[[step]]\nname = \"x\""
Ok ["step.0", "step.1"]
```

[Source of `tableNames`](../../stdlib/toml.mdk#L1321)

### `parseKeepingRepeats`

```
parseKeepingRepeats : String -> Result String Toml
parseKeepingRepeats s
```

Types: [`Result`](core.md#result)

What `parse` reads, without its refusal of a name defined twice: the
document keeps every key in the order written, a repeated one included,
and a lookup (`getString` and the others) answers with the first. For a
reader that reports a repeat in its own words.

```medaka
> parseKeepingRepeats "port = 80\nport = 8080"
Ok (Toml [("port", TInt 80), ("port", TInt 8080)])
```

[Source of `parseKeepingRepeats`](../../stdlib/toml.mdk#L1339)

### `keySegments`

```
keySegments : String -> List String
keySegments name
```

The segments of a qualified key name, as they were written: the inverse
of the names `parse` gives. A segment written in quotes comes back without
them, with its escapes decoded, so a key whose name holds a `.` is one
segment.

```medaka
> keySegments "package.name"
["package", "name"]
```

```medaka
> keySegments "deps.\"lodash.merge\".version"
["deps", "lodash.merge", "version"]
```

```medaka
> keySegments "gate.0.name"
["gate", "0", "name"]
```

[Source of `keySegments`](../../stdlib/toml.mdk#L1475)

## Accessors

### `getString`

```
getString : String -> Toml -> Option String
getString key _
```

Types: [`Option`](core.md#option)

The string at a qualified key, or `None` when the key is absent or
holds another kind of value.

```medaka
> parseGetStr "package.name" "[package]\nname = \"medaka\"\nversion = \"1.0.0\"\nentry = \"main.mdk\""
Some "medaka"
> parseGetStr "missing" "[package]\nname = \"x\""
None
```

[Source of `getString`](../../stdlib/toml.mdk#L1541)

### `getArray`

```
getArray : String -> Toml -> Option (List String)
getArray key _
```

Types: [`Option`](core.md#option)

The array of strings at a qualified key, or `None` when the key is
absent or holds another kind of value.

```medaka
> parseGetArr "workspace.members" "[workspace]\nmembers = [\"pkg-a\", \"pkg-b\"]"
Some ["pkg-a", "pkg-b"]
> parseGetArr "workspace.members" "[workspace]\nmembers = []"
Some []
```

[Source of `getArray`](../../stdlib/toml.mdk#L1559)

### `getInt`

```
getInt : String -> Toml -> Option Int
getInt key _
```

Types: [`Option`](core.md#option)

The integer at a qualified key, or `None` when the key is absent or
holds another kind of value.

```medaka
> parseGetInt "limits.retries" "[limits]\nretries = 3"
Some 3
> parseGetInt "package.name" "[package]\nname = \"x\""
None
```

[Source of `getInt`](../../stdlib/toml.mdk#L1577)

### `getBool`

```
getBool : String -> Toml -> Option Bool
getBool key _
```

Types: [`Option`](core.md#option)

The boolean at a qualified key, or `None` when the key is absent or
holds another kind of value.

```medaka
> parseGetBool "limits.verbose" "[limits]\nverbose = true"
Some True
> parseGetBool "limits.retries" "[limits]\nretries = 3"
None
```

[Source of `getBool`](../../stdlib/toml.mdk#L1593)

## Arrays of tables

### `tableCount`

```
tableCount : String -> Toml -> Int
tableCount name _
```

The number of `[[name]]` entries in the document.

```medaka
> parseTableCount "gate" "[[gate]]\nname = \"a\"\n[[gate]]\nname = \"b\""
2
> parseTableCount "gate" "[package]\nname = \"x\""
0
```

[Source of `tableCount`](../../stdlib/toml.mdk#L1630)

### `tableEntry`

```
tableEntry : String -> Int -> Toml -> Option Toml
tableEntry name i _
```

Types: [`Option`](core.md#option)

The `i`-th `[[name]]` entry, counting from `0`, as a document of its
own, or `None` when `i` is out of range.

The entry's keys are unqualified, so `getString` and its siblings apply
to it directly.

Each call reads the whole document. To visit every entry, read them all
at once with `tableEntries`.

```medaka
> parseTableEntryStr "gate" 1 "name" "[[gate]]\nname = \"a\"\n[[gate]]\nname = \"b\""
Some "b"
> parseTableEntryStr "gate" 9 "name" "[[gate]]\nname = \"a\""
None
```

[Source of `tableEntry`](../../stdlib/toml.mdk#L1670)

### `tableEntries`

```
tableEntries : String -> Toml -> Result String (List Toml)
tableEntries name _
```

Types: [`Result`](core.md#result)

Every `[[name]]` entry in the document, in document order.

Entry `i` is what `tableEntry name i` returns, but the document is read
once for all of them. The list is empty when there are no entries. The
result is an `Err` when the largest entry index is 100000 or more, so the
function reads at most 100000 entries; `medaka run` cannot build a list that
long. The message names the table and that index.

```medaka
> map (map (getString "name")) (tableEntries "gate" (Toml [("gate.0.name", TString "a"), ("gate.1.name", TString "b")]))
Ok [Some "a", Some "b"]
> tableEntries "gate" (Toml [("package.name", TString "x")])
Ok []
> tableEntries "gate" (Toml [("gate.100000.name", TString "x")])
Err "too many [[gate]] entries: index 100000 is past the limit of 100000"
```

[Source of `tableEntries`](../../stdlib/toml.mdk#L1724)

## Instances

### `Display TomlValue`

```
impl Display TomlValue
```

Types: [`Display`](core.md#display), [`TomlValue`](#tomlvalue)

`display` renders a value in TOML's own spelling: a string quoted, a
boolean as `true` or `false`.

```medaka
> display (TString "hi")
"\"hi\""
> display (TBool True)
"true"
```

[Source of `Display TomlValue`](../../stdlib/toml.mdk#L1877)

### `Display Toml`

```
impl Display Toml
```

Types: [`Display`](core.md#display)

`display` renders a document as `Toml { key = value, ... }`.

This is not TOML text; `parse` cannot read it back.

```medaka
> display (Toml [("a.b", TInt 1), ("c", TBool False)])
"Toml { a.b = 1, c = false }"
> display (Toml [])
"Toml {}"
```

[Source of `Display Toml`](../../stdlib/toml.mdk#L1893)

