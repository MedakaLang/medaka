# Working on myapp

myapp is written in [Medaka](https://medaka-lang.dev), a typed functional
language. The program starts at `main` in `main.mdk`.

```sh
medaka check             # report every error in the project
medaka run main.mdk      # check the program, then run it
medaka test              # run the tests, and the examples in comments
medaka fmt --write .     # format every file
```

Run `medaka check` after every edit. The `help:` line under an error often has
the corrected code.

## Looking things up

The documentation is installed with the compiler, so it describes the version
you have.

```sh
medaka docs one-page               # the language in one page; read it first
medaka docs json                   # a library module and what is in it
medaka docs list.sortOn            # one function, with examples
medaka docs remove duplicates      # a search
```

`medaka docs R-UNBOUND` explains an error code, the part in brackets in a message.
`medaka mcp` is an MCP server with tools to check and test code, find or rename a name,
and explain which `impl` a call uses. Register it with your client as the command `medaka mcp`.

## What trips people up

- Arguments follow the function with spaces: `max 3 4`. `max(3, 4)` passes one
  tuple, which is a type error.
- A lambda is `x => x + 1`, without a `\` or `fun`.
- Join strings with `++` or write `"total: \{n}"`. `+` only adds numbers.
- Not equal is `a /= b`, and the opposite of `ok` is `not ok`.
- `import json` gives you `Json.parse`, with a capital. `json.parse` is an error.
- An arm of a `match` is `Some x => x`, with no `|` before it.
- Lines of a block run in order, and `let` names a result. `do` and `<-` are for
  steps that return an `Option` or a `Result`.

## Effects

A signature lists the I/O a function may do. `double` does none, and `save` can
write files:

```medaka
double : Int -> Int
double n = n * 2

save : String -> <FileWrite> Result String Unit
save text = writeFile "out.txt" text
```

A `println` inside `double` would be an error. `<IO>`, on `main`, allows all
I/O except foreign calls, such as calls to C, which need `FFI` as well. For a
function with no signature, `medaka check main.mdk` prints one you can paste in.
