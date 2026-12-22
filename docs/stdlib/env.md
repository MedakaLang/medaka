# env

The process's environment: its variables, arguments, working directory
and executable, and the machine it runs on.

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
listing them needs it for every name. No function here changes a variable
of the running process: `override` makes the list of variables for a child
that `process.run` starts.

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

### `override`

```
override : List (String, String) -> List (String, String) -> List (String, String)
override changes base
```

The variables of `base` with those of `changes` added, or replaced where
`base` has them.

It builds the environment of a child process, which may not name a
variable twice. The variables of `base` keep their order, and new ones
follow. When `changes` names a variable twice the later value is used, and
when `base` does the earlier.

```medaka
import env as Env
import process.{SpawnOptions(..), inheritOptions, run}

main =
  let base = inheritOptions ()
  let options = { base |
    arguments = ["-c", "echo $GREETING"],
    environment = Env.override [("GREETING", "hello")] base.environment,
  }
  println (map (result => result.out) (run "/bin/sh" options))
```

```medaka
> override [("LANG", "C"), ("HOME", "/srv")] [("HOME", "/root"), ("PATH", "/bin")]
[("HOME", "/srv"), ("PATH", "/bin"), ("LANG", "C")]
```

### `homeDir`

```
homeDir : Unit -> <Env "HOME"> Option String
```

The user's home directory: the value of `HOME`, or `None` when it is unset
or empty.

### `tempDir`

```
tempDir : Unit -> <Env "TMPDIR"> String
```

The directory for temporary files: the value of `TMPDIR`, or `/tmp` when it
is unset or empty.

`temp.createFileIn` makes a file there that no other program can guess.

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

### `pid`

```
pid : Unit -> <Env> Int
```

The number the system knows this process by.

## The machine

### `Os`

```
data Os
  = Linux
  | MacOs
  | OtherOs String
```

An operating system. `OtherOs` carries the name of one that has no
constructor of its own.

Instances: `Eq`, `Debug`

### `Arch`

```
data Arch
  = X86_64
  | Arm64
  | OtherArch String
```

A processor type. `OtherArch` carries the name of one that has no
constructor of its own.

Instances: `Eq`, `Debug`

### `os`

```
os : Os
```

The operating system this program was built for. A program built for the
browser has `OtherOs "wasm"`.

### `arch`

```
arch : Arch
```

The processor type this program was built for. A program built for the
browser has `OtherArch "wasm32"`.

### `hostName`

```
hostName : Unit -> <Env> String
```

The name the system reports for this machine, or the empty text when it
reports none.

### `cpuCount`

```
cpuCount : Unit -> <Env> Int
```

How many processors this process may use, at least 1.

On Linux it counts the processors the process is allowed to run on, which can
be fewer than the machine has. It does not see a limit on processor time,
such as a container's CPU quota.

