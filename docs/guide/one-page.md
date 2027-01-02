# Medaka in one page

This page has the syntax and library names you need for a first program. A table near the
end translates common Haskell, OCaml, Rust and Python forms. The [guide](00-introduction.md) explains
everything here at length. Medaka is experimental (0.1.0 preview), and its library still
changes.

```
medaka run file.mdk            check the program, then run it
medaka check file.mdk          report errors, and print the type of each definition
medaka test file.mdk           run the examples and tests in a file
medaka fmt --write file.mdk    format it
medaka build file.mdk -o prog  compile it to a native executable
```

## Definitions

```medaka
grade : Int -> String
grade n
  | n >= limit = "pass"
  | n < 0 = "invalid"
  | otherwise = "fail"
  where
    limit = 50

factorial : Int -> Int
factorial 0 = 1
factorial n = n * factorial (n - 1)

main =
  let scores = [41, 77, 50]
  let add = a b => a + b
  println (grade 50)
  println (scores |> filter (> 45) |> fold add 0)
  println "best of \{length scores}: \{optionOr 0 (maximum scores)}"
  println (if factorial 5 > 100 then "big" else "small")
```

```medaka-expect
pass
127
best of 3: 77
big
```

Arguments are separated by spaces: `grade 50`, `f (g x) y`. A lambda is `x => e`, or
`a b => e` with two parameters; `(a, b) => e` takes a single tuple. `x |> f` means `f x`.
Inside a string, `\{ }` holds any expression. `main` takes no parameter.

## Types and `match`

```medaka
data Shape = Circle Float | Rect Float Float

data User = { name : String, age : Int }

describe : Shape -> String
describe s = match s
  Circle r if r > 10.0 => "a big circle"
  Circle _ => "a circle"
  Rect w h => "\{w} by \{h}"

main =
  let ada = User { name = "Ada", age = 36 }
  let older = { ada | age = ada.age + 1 }
  println (describe (Rect 2.0 3.0))
  println "\{older.name} is \{older.age}"
```

```medaka-expect
2.0 by 3.0
Ada is 37
```

An arm is a pattern, `=>` and a body, with no `|` in front. A guard on an arm starts with
`if`; a guard on a definition starts with `|`, as in `grade`. Lists match `[]` and
`x :: rest`. Leaving out a constructor gets a warning from the compiler, and a run that
reaches the missing case stops with an error.

The Booleans are `True` and `False`. `Unit` is a type whose only value is written `()`.
Medaka has no null and no exceptions. A value that may be missing is an `Option a`, either
`Some x` or `None`. An operation that may fail returns a `Result e a`, either `Err why` or
`Ok x`, and the error type comes first: `Result String Int`.

## Blocks and `do`

Statements at the same indentation run in order. Printing and file access need no `do`.
Bind a name in such a block with `let`.

`do` is for steps that each return an `Option` or a `Result` (or another `Thenable`). It
binds with `<-`, and it stops at the first `None` or `Err`. Its last line is another such
step, or `pure x` to return a plain value. `map` and `flatMap` also work on an `Option` or
a `Result`, so `map (+ 1) (Some 2)` is `Some 3`.

```medaka
import int

half : Int -> Result String Int
half n = if n % 2 == 0 then Ok (n / 2) else Err "\{n} is odd"

quarter : String -> Result String Int
quarter text = do
  n <- okOr "not a number: \{text}" (Int.parse text)
  h <- half n
  half h

main =
  println "a plain block"
  let answer = quarter "12"
  println answer
  println (quarter "6")
```

```medaka-expect
a plain block
Ok 3
Err (3 is odd)
```

A statement in a plain block has to be of type `Unit`, so a `Result` cannot be dropped by
accident. Match on it, or write `resultOrPanic "saving" (writeFile path text)`, which
stops the program when the write fails.

## `display` and `debug`

`println`, `print` and `\{ }` call `display`, which is meant for the program's user.
`debug` renders a value as it would appear in source code, with quotes around strings.

```medaka
data Color = Red | Green deriving (Eq, Debug)

impl Display Color where
  display Red = "red"
  display Green = "green"

main =
  println "\{Green} \{debug Green}"
  println ["a", "b"]
  println (debug ["a", "b"])
```

```medaka-expect
green Green
[a, b]
["a", "b"]
```

`debug` comes from the interface `Debug` and `display` from `Display`. To print a type
with `println`, derive `Display` or write an `impl`; otherwise print `debug value`. A
derived `Display` looks like `debug` without the quotes around strings.

## Lists, arrays and maps

```medaka
import array
import map.{Map}

main =
  let xs = [1, 2, 3]
  let arr = [|4, 5, 6|]
  let ages = Map { "ada" => 36, "alan" => 41 }
  println (0 :: xs ++ [1..=3])
  println (arr[0], Array.get 9 arr)
  println (Array.fromList xs, toList arr)
  println (Map.get "ada" ages, Map.entries ages)
```

```medaka-expect
[0, 1, 2, 3, 1, 2, 3]
(4, None)
([|1, 2, 3|], [4, 5, 6])
(Some 36, [(ada, 36), (alan, 41)])
```

`[1, 2]` is a linked list and `[|1, 2|]` is an array. `map`, `fold`, `each`, `length`,
`any`, `find` and `sum` accept either. `filter` and `filterMap` accept an array only in a
file that imports `array`, and `flatMap` never does. The functions of the `list` module
take lists, so convert with `toList` first. `JArray` holds an `Array`, so a JSON array
needs this too.

To write JSON, build a `Json` value and render it:

```medaka
import json

main =
  let tags = Json.jArray (map Json.JString ["new", "blue"])
  let user = Json.jObject [("name", Json.JString "Ada"), ("tags", tags)]
  println (Json.render user)
```

```medaka-expect
{"name":"Ada","tags":["new","blue"]}
```

## Imports

| Written | Binds |
|---|---|
| `import json` | `Json.parse`, `Json.JNull` and the rest, but not `json.parse` or `parse` |
| `import json.{parse, Json(..)}` | `parse`, the type `Json`, its constructors, and `Json.` too |
| `import string as S` | `S.trim` and the rest, but not `String.trim` |

The qualifier is the module's name in CamelCase: `HashMap.` for `hash_map`, `Date.` for
`time.date`. A qualifier covers only names the module itself exports. `map`, `length`, `sum` and
`find` belong to the prelude, so after `import list` you can write `List.sort` but
`List.map` is an error; write `map`.

These names need no import:

- `map filter filterMap flatMap fold each length isEmpty toList any all find count sum
  elem maximum minimum min max fst snd not`
- `optionOr okOr mapErr isSome isOk resultOr resultOrPanic panic`
- `println print debug display intToString intToFloat floatToInt round sqrt`
- `args exit getEnv readFile writeFile appendFile readLine readAll`

These do:

- `list`: `sort reverse take drop zip head last unique`, and
  `sortOn : Ord b => (a -> <e> b) -> List a -> <e> List a`
- `string`: `split join trim splitLines words contains startsWith endsWith replaceAll toUpper
  length padLeft padRight`
- `int`, `float`: `Int.parse`, `Float.parse` (each returns an `Option`)
- `map`: `get insert entries fromList groupOn`
- `io`: `eprintln`
- `json`: `parse get asString asInt asArray jObject jArray render`
- `fs`: `listDir readLines makeDirAll walkFiles`. `walkFiles root` lists every file under
  a directory; a function that returns its result can be typed
  `String -> <FileRead> Result IoError (List String)`. The error type of all four is
  `IoError`, which you import from `io_error`. The error from `readFile` and `writeFile`
  is a `String`.
- `time.date_time`: `parseRfc3339 now`
- `async`: `concurrentAtMost timeout sleep liftIO`. Write the steps in a `defer` block,
  which ends in `deferPure x`; `do` and `pure` do not work here. Lengths of time come from
  `time.duration`, as in `sleep (millis 10)`. Type a helper as
  `job : Int -> Async <Clock | e> String`: the `| e` lets `main` print as well.

A file `shapes.mdk` is the module `shapes`. Other files can import the definitions it marks
`export`, and a type with its constructors if it is a `public export data`.

## Effects

The labels in angle brackets before a result type list the I/O the function may do. The
compiler rejects a body that does more than its signature says, and a signature with no
brackets allows no I/O at all.

```medaka
save : String -> String -> <FileWrite> Result String Unit
save path text = writeFile path text

loadConfig : Unit -> <FileRead "config/*"> Result String String
loadConfig () = readFile "config/app.toml"

log : String -> <Clock, Stderr> Unit
log text = ePutStrLn "\{wallTimeSec ()} \{text}"

twice : (Unit -> <e> Unit) -> <e> Unit
twice action =
  action ()
  action ()

main = twice (() => println "hello")
```

```medaka-expect
hello
hello
```

| Label | Covers |
|---|---|
| `Stdout`, `Stderr`, `Stdin` | the three standard streams |
| `FileRead`, `FileWrite`, `FileLink` | reading files and directories; changing them; making symbolic links |
| `Net`, `Exec` | sockets and name lookup; starting programs |
| `Env`, `Clock`, `Rand` | environment variables; the time, and sleeping; random numbers |
| `Signal`, `FFI` | operating-system signals; calls into C |
| `IO` | every label above except `FFI` |

If you leave a signature off, `medaka check` prints the one it inferred, effects included,
and you can paste that line in. Changing a `Ref` is not an effect: after `let n = Ref 0`,
write `n := !n + 1`.

`medaka run` refuses a program that calls `runCommand`. Either build it with
`medaka build`, or write a policy that lists every label it uses and run it with
`medaka run --policy policy.toml file.mdk`:

```toml
[agent.capabilities]
Exec = ["git"]
FileRead = true
Stdout = true
```

On Linux the policy also holds the programs that are started: without `FileRead`, git could
not read the repository. A built program holds them to the effect row of `main`, so there
the signature of `main` has to name `FileRead`.

## Tests

`medaka test` runs the example in the comment and the `test` declaration.

```medaka
import test.{expectEqual}

-- > double 4
-- 8
double : Int -> Int
double n = n * 2

test "double of a negative number" = expectEqual (-6) (double (-3))
```

## Habits from other languages

| From | Instead of | Write |
|---|---|---|
| Haskell | `\x -> e`, `f $ g x`, `show x` | `x => e`, `f (g x)`, `debug x` |
| Haskell | `Maybe`, `Just`, `Left`, `Right` | `Option`, `Some`, `Err`, `Ok` |
| Haskell | `class`, `instance`, `Monad` | `interface`, `impl`, `Thenable` |
| Haskell | `do` for IO, ``x `f` y``, `xs !! 1` | a plain block, `f x y`, `xs[1]` |
| OCaml | `match x with`, `\| A -> e` | `match x`, `A => e` |
| OCaml | `fun x -> e`, `a ^ b`, `xs @ ys`, `a; b` | `x => e`, `a ++ b`, `xs ++ ys`, two lines |
| Rust | `f(a, b)`, `xs.len()` | `f a b`, `length xs` |
| Rust | `Result<T, E>`, `let x = read()?;` | `Result e t`, `x <- read ()` in a `do` |
| Rust | `let mut`, `!ok`, `a != b` | a `Ref`, `not ok`, `a /= b` |
| Python | `def`, `return`, `and`, `or` | `f x = …`, the last expression, `&&`, `\|\|` |
| Python | `for x in xs:`, `[f(x) for x in xs]` | `each (x => …) xs`, `map f xs` |
| Python | `len(s)`, `s + t`, `xs[-1]` | `String.length s`, `s ++ t`, `List.last xs` |

Dividing one `Int` by another drops the fraction. An `Int` has 63 bits, and a result that
does not fit stops the program.

## A whole program

```medaka
import io.{eprintln}
import json.{Json, asArray, asBool, asString, get, parse}
import list.{sort}

-- The name of a user object whose "active" is true.
activeName : Json -> Option String
activeName user = do
  active <- flatMap asBool (get "active" user)
  name <- flatMap asString (get "name" user)
  if active then Some name else None

namesIn : String -> Result String (List String)
namesIn text = do
  doc <- parse text
  users <- okOr "no \"users\" array" (flatMap asArray (get "users" doc))
  pure (sort (filterMap activeName (toList users)))

run : String -> <FileRead, Stdout, Stderr> Unit
run path = match flatMap namesIn (readFile path)
  Ok names => each println names
  Err why =>
    eprintln "active: \{path}: \{why}"
    exit 1

main : <FileRead, Stdout, Stderr> Unit
main = match args ()
  [path] => run path
  _ =>
    eprintln "usage: active <users.json>"
    exit 2
```

```
$ cat users.json
{"users": [{"name": "Lin", "active": true}, {"name": "Bo", "active": false}]}
$ medaka run active.mdk users.json
Lin
$ echo '{}' > empty.json
$ medaka run active.mdk empty.json; echo "exit $?"
active: empty.json: no "users" array
exit 1
```

## Where to look things up

- Library functions: [names by module](../stdlib/all-names.md) lists every name with
  its type. The names you can use with no import are on the
  [`core`](../stdlib/core.md) and [`runtime`](../stdlib/runtime.md) pages.
- Syntax: the [syntax reference](../spec/SYNTAX.md) has an example of each construct.
- Common tasks: the table at the end of
  [Working with Data](06-working-with-data.md#how-do-i), and
  [Coming from Python](from-python.md).
- Effects: [the reference chapter](../advanced/effects-7-reference.md) has every spelling
  and the errors you may meet.
- Error messages: the `help:` line often contains the corrected code.
