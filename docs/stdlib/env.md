# env

The process's environment: its variables, arguments, working directory
and executable.

The primitives `getEnv`, `environment`, `args`, `currentDir` and
`executablePath` are in scope without an import. This module gives each a
qualified name, and gives `currentDir` a typed error.

```medaka
import env as Env

main = match Env.currentDir ()
  Err e => println "cannot read the working directory: \{e}"
  Ok dir => println "\{Env.getOr "USER" "someone"} is in \{dir}"
```

Reading a variable needs the `Env` effect for that variable's name, and
listing them needs it for every name.

## Variables

### `get`

```
get : (name : String) -> <Env name> Option String
get name
```

The value of the environment variable `name`, or `None` when it is unset.

A variable set to the empty text is `Some ""`. Bytes that are not valid
UTF-8 read as U+FFFD.

```medaka
> get "MEDAKA_DOCTEST_UNSET_VARIABLE"
None
```

### `getOr`

```
getOr : (name : String) -> String -> <Env name> String
getOr name fallback
```

The value of the environment variable `name`, or `fallback` when it is
unset.

```medaka
> getOr "MEDAKA_DOCTEST_UNSET_VARIABLE" "fallback"
"fallback"
```

### `vars`

```
vars : Unit -> <Env> List (String, String)
```

Every environment variable as a name and its value, in the order the
system lists them.

A value may contain `=`. An entry the system lists without `=` is left
out.

## The process

### `args`

```
args : Unit -> List String
```

The command-line arguments after the program name.

### `currentDir`

```
currentDir : Unit -> <Env> Result IoError String
```

The absolute path of the process's working directory.

It is an `Err` when the directory cannot be read, for instance because it
has been removed.

### `executablePath`

```
executablePath : Unit -> <Env> String
```

The absolute path of the running executable.

