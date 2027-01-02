# args

A command-line argument parser.

Import it in either form:

```
import args                -- Args.parse
import args.{spec, parse}  -- parse
```

Describe a command's flags as a value, an `ArgSpec` built with `spec`
and the flag constructors (`switch`, `value`, `oneOf`, `intValue`), then
`parse` turns an argument list into an `Args` or a finished error
sentence. Because the specification is a value, the help text, the
`(known: ...)` list in an error, and the parser itself all come from the
same source and cannot disagree.

A flag with a value accepts both `--flag v` and `--flag=v`. Every name
in a flag's `names` list is accepted; the first is the canonical name
the query functions use.

Single-letter flags can share one token, as `-in` gives `-i` and `-n`,
and a single-letter flag with a value takes the rest of its token, as
`-C3` gives `-C` the value `3`. A token is read this way only when its
first letter is a declared flag.

## Specifications

### `Arity`

```
data Arity
  = Switch
  | Value String
  | ValueList String
  | OneOf (List String) String
  | IntValue String
  | FloatValue String
```

What a flag does with the token after it.

`Switch` takes no value. The others take one, and carry the name shown
for it in help, such as `PATH` or `N`. `OneOf` also carries the set the
value must belong to; `IntValue` requires the value to be an integer and
`FloatValue` a finite number;
`ValueList` is a comma-separated list, shown in help as `--flag=<M>` and
split by the caller.

Instances: `Eq`, `Debug`

[Source of `Arity`](../../stdlib/args.mdk#L56)

### `Visibility`

```
data Visibility
  = Public
  | Internal
```

Whether a flag appears in `helpBlockOf`. Both kinds appear in
`rosterOf` and are parsed.

Instances: `Eq`, `Debug`

[Source of `Visibility`](../../stdlib/args.mdk#L67)

### `Unknown`

```
data Unknown
  = RejectUnknown
  | CollectUnknown
```

What happens to a flag-shaped token no `FlagSpec` claims.

`RejectUnknown` makes it an error. `CollectUnknown` records it in
`given`, taking the next token as its value, for a command whose flags
are not known in advance.

Instances: `Eq`, `Debug`

[Source of `Unknown`](../../stdlib/args.mdk#L74)

### `Trailing`

```
data Trailing
  = TrailingReject
  | TrailingRaw
  | TrailingAfterSeparator
```

How the command treats arguments after its own.

`TrailingReject` means there are none, so `--` is an ordinary unknown
flag. `TrailingRaw` ends flag scanning at the first positional and
leaves everything after it, `--` included, in `rest`.
`TrailingAfterSeparator` consumes the first `--` and puts everything
after it in `rest`.

Instances: `Eq`, `Debug`

[Source of `Trailing`](../../stdlib/args.mdk#L83)

### `FlagSpec`

```
data FlagSpec
  = FlagSpec { names : List String, arity : Arity, summary : String, visibility : Visibility }
```

Types: [`Arity`](#arity), [`Visibility`](#visibility)

One flag and every spelling it answers to.

`names` holds complete tokens with their dashes, such as
`["--write", "-w"]`. The first is the canonical name: the key recorded
in `Args.given` and queried by `flag` and `flagValue`, whichever
spelling was typed.

Instances: `Eq`, `Debug`

[Source of `FlagSpec`](../../stdlib/args.mdk#L95)

### `ArgSpec`

```
data ArgSpec
  = ArgSpec { program : String, verb : String, flags : List FlagSpec, trailing : Trailing, unknown : Unknown, strictDash : Bool, operands : String, takesOperands : Bool }
```

Types: [`FlagSpec`](#flagspec), [`Trailing`](#trailing), [`Unknown`](#unknown)

A command's whole argument vocabulary.

`program` and `verb` name the command in an error sentence and in
`usageOf`: `medaka fmt` for a specification built with `spec "fmt"`, and
the script's own name for one built with `script`.

`operands` is what the usage line says the command takes after its
flags. It is text for the reader, set by `withOperands`, and the parse
does not read it. `takesOperands` is whether the parse accepts an
argument no flag claims; `withNoOperands` turns it off.

`strictDash` controls an undeclared single-dash token such as `-x`.
When `False`, the default, it is a positional, so a file name starting
with `-` still reaches the command. When `True`, it is flag-shaped and
goes to the `unknown` policy like an undeclared `--x`. A lone `-` is a
positional either way.

Instances: `Eq`, `Debug`

[Source of `ArgSpec`](../../stdlib/args.mdk#L118)

### `Args`

```
data Args
  = Args { given : List (String, Option String), positionals : List String, rest : List String, aliases : List (String, String) }
```

Types: [`Option`](core.md#option)

The result of a successful parse.

`given` holds each flag by its canonical name with its value, in the
order given, so `flagValue` takes the first occurrence and `lastValue`
the last. `positionals` holds the arguments no flag claimed, and `rest`
holds the trailing section. `aliases` pairs every other name a flag
declares with the flag's canonical name, so a query by any of its names
answers for the flag.

Instances: `Eq`, `Debug`

[Source of `Args`](../../stdlib/args.mdk#L137)

## Building a specification

### `switch`

```
switch : List String -> String -> FlagSpec
switch ns s
```

Types: [`FlagSpec`](#flagspec)

A flag that takes no value.

```medaka
> canonical (switch ["--write", "-w"] "rewrite in place")
"--write"
```

[Source of `switch`](../../stdlib/args.mdk#L150)

### `value`

```
value : List String -> String -> String -> FlagSpec
value ns m s
```

Types: [`FlagSpec`](#flagspec)

A flag that takes one value, shown in help under the given name.

```medaka
> flagLabel (value ["--out", "-o"] "PATH" "where to write")
"--out, -o <PATH>"
```

[Source of `value`](../../stdlib/args.mdk#L159)

### `valueList`

```
valueList : List String -> String -> String -> FlagSpec
valueList ns m s
```

Types: [`FlagSpec`](#flagspec)

A flag whose value is a comma-separated list.

The parser does not split the list; the caller does.

```medaka
> flagLabel (valueList ["--stages"] "STAGES" "stages to render")
"--stages=<STAGES>"
```

[Source of `valueList`](../../stdlib/args.mdk#L170)

### `oneOf`

```
oneOf : List String -> List String -> String -> FlagSpec
oneOf ns ms s
```

Types: [`FlagSpec`](#flagspec)

A flag whose value must be one of a fixed set.

Help and the error for a bad value both list the set.

```medaka
> flagLabel (oneOf ["--engine"] ["eval", "native"] "which engine")
"--engine <eval|native>"
```

[Source of `oneOf`](../../stdlib/args.mdk#L185)

### `intValue`

```
intValue : List String -> String -> String -> FlagSpec
intValue ns m s
```

Types: [`FlagSpec`](#flagspec)

A flag whose value must be an integer.

```medaka
> flagLabel (intValue ["--jobs"] "N" "worker count")
"--jobs <N>"
```

[Source of `intValue`](../../stdlib/args.mdk#L198)

### `floatValue`

```
floatValue : List String -> String -> String -> FlagSpec
floatValue ns m s
```

Types: [`FlagSpec`](#flagspec)

A flag whose value must be a finite number, such as `0.5` or `2`.

The values "nan" and "inf", and a number too large for a `Float`, are refused.

```medaka
> flagLabel (floatValue ["--factor"] "F" "growth per attempt")
"--factor <F>"
```

[Source of `floatValue`](../../stdlib/args.mdk#L209)

### `internal`

```
internal : FlagSpec -> FlagSpec
internal f
```

Types: [`FlagSpec`](#flagspec)

The flag hidden from help.

It is still parsed and still listed in `rosterOf`.

```medaka
> helpBlockOf (spec "check" [internal (switch ["--allow-internal"] "x")])
""
```

[Source of `internal`](../../stdlib/args.mdk#L224)

### `spec`

```
spec : String -> List FlagSpec -> ArgSpec
spec v fs
```

Types: [`FlagSpec`](#flagspec), [`ArgSpec`](#argspec)

A specification for the command `v` with the given flags, no trailing
section, and unknown flags rejected.

```medaka
> rosterOf (spec "fmt" [switch ["--write", "-w"] "rewrite in place"])
["--write", "-w"]
```

[Source of `spec`](../../stdlib/args.mdk#L233)

### `script`

```
script : String -> List FlagSpec -> ArgSpec
script name fs
```

Types: [`FlagSpec`](#flagspec), [`ArgSpec`](#argspec)

A specification for a script called `name`, with the given flags, no
trailing section, and unknown flags rejected. Its error sentences and
its usage text start with `name` alone.

```medaka
> unknownFlagMessage (script "census" [switch ["--all"] "count every file"]) "--zzz"
"census: unrecognized flag '--zzz' (known: --all)"
```

[Source of `script`](../../stdlib/args.mdk#L252)

### `withTrailing`

```
withTrailing : Trailing -> ArgSpec -> ArgSpec
withTrailing t sp
```

Types: [`Trailing`](#trailing), [`ArgSpec`](#argspec)

The specification with a trailing-section policy.

```medaka
> map
>     (found => found.rest)
>     (parse
>       (withTrailing TrailingAfterSeparator (spec "run" [switch ["-v"] "say more"]))
>       ["-v", "--", "ls", "-l"])
Ok ["ls", "-l"]
```

[Source of `withTrailing`](../../stdlib/args.mdk#L266)

### `withUnknown`

```
withUnknown : Unknown -> ArgSpec -> ArgSpec
withUnknown u sp
```

Types: [`Unknown`](#unknown), [`ArgSpec`](#argspec)

The specification with an unknown-flag policy.

```medaka
> map
>     (found => found.given)
>     (parse (withUnknown CollectUnknown (spec "set" [])) ["--color", "red"])
Ok [("--color", Some "red")]
```

[Source of `withUnknown`](../../stdlib/args.mdk#L276)

### `withStrictDash`

```
withStrictDash : ArgSpec -> ArgSpec
withStrictDash sp
```

Types: [`ArgSpec`](#argspec)

The specification with undeclared single-dash tokens treated as flags.

See `ArgSpec`.

```medaka
> parse (withStrictDash (spec "x" [])) ["-foo"]
Err "medaka x: unrecognized flag '-foo' (known: none)"
```

[Source of `withStrictDash`](../../stdlib/args.mdk#L286)

### `withOperands`

```
withOperands : String -> ArgSpec -> ArgSpec
withOperands text sp
```

Types: [`ArgSpec`](#argspec)

The specification with `text` as what its usage line says the command
takes, in place of `[arguments]`.

```medaka
> usageOf (withOperands "<directory>..." (script "census" []))
"usage: census <directory>..."
```

[Source of `withOperands`](../../stdlib/args.mdk#L295)

### `withNoOperands`

```
withNoOperands : ArgSpec -> ArgSpec
withNoOperands sp
```

Types: [`ArgSpec`](#argspec)

The specification of a command that takes nothing but its flags. Its
usage line names no operands, and an argument no flag claims is refused.

```medaka
> usageOf (withNoOperands (script "census" []))
"usage: census"
> parse (withNoOperands (script "census" [])) ["src"]
Err "census: unexpected argument 'src' (census takes no arguments)"
```

[Source of `withNoOperands`](../../stdlib/args.mdk#L306)

## Renderings of a specification

### `canonical`

```
canonical : FlagSpec -> String
canonical f
```

Types: [`FlagSpec`](#flagspec)

A flag's canonical name, the first in its `names`.

```medaka
> canonical (switch ["-w"] "rewrite in place")
"-w"
```

[Source of `canonical`](../../stdlib/args.mdk#L316)

### `rosterOf`

```
rosterOf : ArgSpec -> List String
rosterOf sp
```

Types: [`ArgSpec`](#argspec)

Every name of every flag, in declaration order.

This is the `(known: ...)` list in an unknown-flag error.

```medaka
> rosterOf (spec "run" [switch ["--json"] "j", switch ["--release", "-r"] "r"])
["--json", "--release", "-r"]
```

[Source of `rosterOf`](../../stdlib/args.mdk#L328)

### `commandOf`

```
commandOf : ArgSpec -> String
commandOf sp
```

Types: [`ArgSpec`](#argspec)

The name a specification's messages start with.

```medaka
> commandOf (spec "fmt" [])
"medaka fmt"
> commandOf (script "census" [])
"census"
```

[Source of `commandOf`](../../stdlib/args.mdk#L338)

### `unknownFlagMessage`

```
unknownFlagMessage : ArgSpec -> String -> String
unknownFlagMessage sp tok
```

Types: [`ArgSpec`](#argspec)

The error for a flag the specification does not know.

```medaka
> unknownFlagMessage (spec "fmt" [switch ["--write", "-w"] "w"]) "--zzz"
"medaka fmt: unrecognized flag '--zzz' (known: --write, -w)"
```

[Source of `unknownFlagMessage`](../../stdlib/args.mdk#L352)

### `unexpectedOperandMessage`

```
unexpectedOperandMessage : ArgSpec -> String -> String
unexpectedOperandMessage sp tok
```

Types: [`ArgSpec`](#argspec)

The error for an argument no flag claims, given to a command that
takes none.

```medaka
> unexpectedOperandMessage (script "census" []) "src"
"census: unexpected argument 'src' (census takes no arguments)"
```

[Source of `unexpectedOperandMessage`](../../stdlib/args.mdk#L365)

### `missingValueMessage`

```
missingValueMessage : ArgSpec -> String -> String
missingValueMessage sp flg
```

Types: [`ArgSpec`](#argspec)

The error for a flag given without its value. `flg` is the flag as
typed.

```medaka
> missingValueMessage (spec "build" [value ["-o"] "PATH" "out"]) "-o"
"medaka build: -o requires a value"
```

[Source of `missingValueMessage`](../../stdlib/args.mdk#L375)

### `invalidValueMessage`

```
invalidValueMessage : ArgSpec -> String -> String -> String
invalidValueMessage sp flg v
```

Types: [`ArgSpec`](#argspec)

The error for a value a `OneOf`, `IntValue` or `FloatValue` flag does not accept.

```medaka
> invalidValueMessage (spec "test" [oneOf ["--engine"] ["eval", "native"] "e"]) "--engine" "zzz"
"medaka test: --engine: unrecognized value 'zzz' (known: eval, native)"
> invalidValueMessage (spec "gate" [intValue ["--jobs"] "N" "j"]) "--jobs" "x"
"medaka gate: --jobs: expected an integer, got 'x'"
> invalidValueMessage (spec "gate" [intValue ["--jobs"] "N" "j"]) "--jobs" "99999999999999999999"
"medaka gate: --jobs: integer out of range, got '99999999999999999999': an integer is from -4611686018427387904 to 4611686018427387903"
```

[Source of `invalidValueMessage`](../../stdlib/args.mdk#L387)

### `helpBlockOf`

```
helpBlockOf : ArgSpec -> String
helpBlockOf sp
```

Types: [`ArgSpec`](#argspec)

The flag table of a help message: one row per public flag, in two
columns, with no trailing newline.

`""` when the specification has no public flags.

```medaka
> helpBlockOf (spec "fmt" [switch ["--write", "-w"] "rewrite in place", value ["--out"] "PATH" "where to write"])
"  --write, -w    rewrite in place\n  --out <PATH>   where to write"
```

[Source of `helpBlockOf`](../../stdlib/args.mdk#L411)

### `flagLabel`

```
flagLabel : FlagSpec -> String
flagLabel f
```

Types: [`FlagSpec`](#flagspec)

The left column of a flag's help row: every spelling, then its value
name.

```medaka
> flagLabel (switch ["--check"] "check only")
"--check"
```

[Source of `flagLabel`](../../stdlib/args.mdk#L422)

### `usageOf`

```
usageOf : ArgSpec -> String
usageOf sp
```

Types: [`ArgSpec`](#argspec)

The usage text of a command: its name and what it takes, then the flag
table of `helpBlockOf` when it has a public flag. No trailing newline.

```medaka
> usageOf (script "census" [switch ["--all", "-a"] "count every file"])
"usage: census [options] [arguments]\n\noptions:\n  --all, -a   count every file"
> usageOf (script "census" [])
"usage: census [arguments]"
```

[Source of `usageOf`](../../stdlib/args.mdk#L459)

### `usageExitCode`

```
usageExitCode : Int
```

The exit code for a usage error.

```medaka
> usageExitCode
1
```

[Source of `usageExitCode`](../../stdlib/args.mdk#L476)

## Parsing

### `parse`

```
parse : ArgSpec -> List String -> Result String Args
parse sp argv
```

Types: [`ArgSpec`](#argspec), [`Result`](core.md#result)

The arguments parsed against a specification, or `Err` with an error
sentence ready to print. A caller that prints it exits with
`usageExitCode`.

```medaka
> map (a => flagValue "--out" a) (parse (spec "fmt" [value ["--out", "-o"] "PATH" "o"]) ["-o", "x"])
Ok (Some "x")
> map (a => a.positionals) (parse (spec "fmt" [switch ["--write"] "w"]) ["a.mdk", "--write", "b.mdk"])
Ok ["a.mdk", "b.mdk"]
> map (_ => "ok") (parse (spec "fmt" [switch ["--write", "-w"] "w"]) ["--zzz"])
Err "medaka fmt: unrecognized flag '--zzz' (known: --write, -w)"
```

[Source of `parse`](../../stdlib/args.mdk#L492)

## A script's own arguments

### `Outcome`

```
data Outcome
  = Parsed Args
  | HelpAsked
  | Refused String
```

What a script does with its argument list: go on with the parsed
arguments, print the usage text, or stop on an error sentence.

Instances: `Eq`, `Debug`

[Source of `Outcome`](../../stdlib/args.mdk#L753)

### `outcomeOf`

```
outcomeOf : ArgSpec -> List String -> Outcome
outcomeOf sp argv
```

Types: [`ArgSpec`](#argspec), [`Outcome`](#outcome)

The outcome of an argument list against a specification.

`--help` or `-h` before any `--` asks for the usage text, unless the
specification declares a flag of that name itself.

```medaka
> outcomeOf (script "census" [switch ["--all"] "a"]) ["x", "--help"]
HelpAsked
> outcomeOf (script "census" [switch ["--all"] "a"]) ["--zzz"]
Refused "census: unrecognized flag '--zzz' (known: --all)"
```

[Source of `outcomeOf`](../../stdlib/args.mdk#L768)

### `scriptUsageExitCode`

```
scriptUsageExitCode : Int
```

The exit code of a script whose arguments were refused.

```medaka
> scriptUsageExitCode
2
```

[Source of `scriptUsageExitCode`](../../stdlib/args.mdk#L818)

### `parseOrExit`

```
parseOrExit : ArgSpec -> <Stdout, Stderr> Args
parseOrExit sp
```

Types: [`ArgSpec`](#argspec)

The program's own arguments parsed against a specification.

On `--help` or `-h` it prints `usageOf` on standard output and exits
with status 0. On an argument the specification refuses it prints the
error sentence on standard error and exits with `scriptUsageExitCode`.

```medaka
import args.{flag, parseOrExit, script, switch}
import fs.{readLines}

main =
  let found =
    parseOrExit (script "count" [switch ["--all"] "count blank lines too"])
  let keep = line => flag "--all" found || line /= ""
  each
    (path =>
      let lines = resultOrPanic "count" (readLines path)
      println "\{path}: \{count keep lines}")
    found.positionals
```

[Source of `parseOrExit`](../../stdlib/args.mdk#L842)

## Querying a parse

### `flag`

```
flag : String -> Args -> Bool
flag nm a
```

Whether the flag was given.

```medaka
> map (a => flag "--write" a) (parse (spec "fmt" [switch ["--write", "-w"] "w"]) [])
Ok False
```

[Source of `flag`](../../stdlib/args.mdk#L879)

### `flagValue`

```
flagValue : String -> Args -> Option String
flagValue nm a
```

Types: [`Option`](core.md#option)

The value of the flag's first occurrence, or `None`.

```medaka
> map (a => flagValue "--out" a) (parse (spec "fmt" [value ["--out"] "P" "o"]) ["--out", "a", "--out", "b"])
Ok (Some "a")
```

[Source of `flagValue`](../../stdlib/args.mdk#L889)

### `lastValue`

```
lastValue : String -> Args -> Option String
lastValue nm a
```

Types: [`Option`](core.md#option)

The value of the flag's last occurrence, or `None`.

```medaka
> map (a => lastValue "--out" a) (parse (spec "fmt" [value ["--out"] "P" "o"]) ["--out", "a", "--out", "b"])
Ok (Some "b")
```

[Source of `lastValue`](../../stdlib/args.mdk#L903)

### `flagInt`

```
flagInt : String -> Args -> Option Int
flagInt nm a
```

Types: [`Option`](core.md#option)

The value of the flag's first occurrence as an `Int`, or `None`.

The flag is declared with `intValue`, whose value `parse` has already
checked, so `None` means the flag was not given.

```medaka
> map (a => flagInt "--jobs" a) (parse (spec "gate" [intValue ["--jobs"] "N" "j"]) ["--jobs", "4"])
Ok (Some 4)
> map (a => flagInt "--jobs" a) (parse (spec "gate" [intValue ["--jobs"] "N" "j"]) [])
Ok None
```

[Source of `flagInt`](../../stdlib/args.mdk#L925)

### `flagFloat`

```
flagFloat : String -> Args -> Option Float
flagFloat nm a
```

Types: [`Option`](core.md#option)

The value of the flag's first occurrence as a `Float`, or `None`.

The flag is declared with `floatValue`, whose value `parse` has already
checked, so `None` means the flag was not given.

```medaka
> map (a => flagFloat "--factor" a) (parse (spec "r" [floatValue ["--factor"] "F" "f"]) ["--factor", "1.5"])
Ok (Some 1.5)
```

[Source of `flagFloat`](../../stdlib/args.mdk#L936)

### `flagValues`

```
flagValues : String -> Args -> List String
flagValues nm a
```

The values of every occurrence of the flag, in order, under any of its
names.

```medaka
> map (a => flagValues "--out" a) (parse (spec "fmt" [value ["--out", "-o"] "P" "o"]) ["--out", "a", "-o", "b"])
Ok ["a", "b"]
> map (a => flagValues "-o" a) (parse (spec "fmt" [value ["--out", "-o"] "P" "o"]) ["--out", "a", "-o", "b"])
Ok ["a", "b"]
```

[Source of `flagValues`](../../stdlib/args.mdk#L947)

