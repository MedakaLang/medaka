# Writing a script in Medaka

A script here is a program you write once, run, and throw away: edit a file, count
what is in a directory, run a command and compare what it printed, turn a log into
a report. This chapter shows the four jobs scripts are mostly made of, each as a
complete program, then lists the things that cost most people a failed run the first
time, what `medaka run` cannot do, and a sheet of Python and shell idioms with their
Medaka spelling.

Every program in this chapter is a real file, run by the test suite, and the text
on this page is checked against those files. Where a program needs a policy file
beside it, or `medaka build` instead of `medaka run`, the page says so.

## Running a script

Put the program in a file and run it:

```
$ medaka run script.mdk
```

A first line starting with `#!` is skipped, so a script can be executable. The
interpreter has to be named with `env -S`, because on Linux a plain `env` receives
`medaka run` as one argument and looks for a program of that name:

```medaka
#!/usr/bin/env -S medaka run
main = println "hello from a script"
```

After `chmod +x hello_script.mdk`, running `./hello_script.mdk` prints:

```medaka-expect
hello from a script
```

With `#!/usr/bin/env medaka run` instead, Linux's `env` looks for a program called
`medaka run` and answers `No such file or directory`.

To run a program without a file, give `run` a `-` and write the program on standard
input. The shell here-document is the usual way:

```
$ medaka run - <<'EOF'
main = println "inline: the program came from stdin"
EOF
inline: the program came from stdin
```

The program's own standard input is empty (`readAll ()` returns `""`), because the
program text used it up. `medaka run /dev/stdin` means the same as `medaka run -`.
`check`, `build`, `test` and `doc` read a program from a file only, and refuse a pipe.

A program that draws random numbers gets a different seed on every run. Set
`MEDAKA_SEED` to a decimal integer to make the draws repeat, for `run` and for a
built program alike:

```medaka
main = println (debug (map (_ => randomInt 1 100) [1..=5]))
```

```
$ medaka run draw.mdk
[62, 84, 66, 30, 2]
$ MEDAKA_SEED=42 medaka run draw.mdk
[22, 4, 83, 21, 7]
$ MEDAKA_SEED=42 medaka run draw.mdk
[22, 4, 83, 21, 7]
```

(The first line is one possible unseeded run; it differs every time.)

`medaka test` seeds its draws the same way, once per run and for every engine. When a
test fails, the run ends with `seed: N (rerun with MEDAKA_SEED=N)`. Set that variable
to replay the draws. Under `--json`, a failing run carries the number as a top-level
`seed` member instead.

A run that aborts under the eval engine (a runtime error, a stack overflow, running
out of memory) ends without a summary, but the seed still follows the error, so the
run can be replayed. A single-file run prints it on stderr after the error, and a
directory or project run prints it once on stdout. Under `--json`, the error arrives
as one JSON document on stderr with the seed as a top-level `seed` member.

A failing property prints two seeds: the property seed (`--seed`, which generates its
cases) and the run seed (`MEDAKA_SEED`, which feeds any draws the body makes). Rerun
with both when the body draws.

## Worked examples

The programs below start by writing their own input files, so each one runs from an
empty directory. In a real script you would read files that already exist.

### Edit a file

Most scripts are text edits: read a file, change a literal, replace a block, write
it back. `editFile path f` reads the file, applies `f` to its text and writes the
result. If `f` returns an `Err`, nothing is written and the error comes back as
an `IoError` about the path; `display` renders it with the path in front.

`replaceOnce old new text` is the asserted edit. It is an `Err` unless `old` occurs
exactly once, so a pattern that has drifted fails loudly instead of editing the
wrong place or nothing at all. `cutBetween start end text` splits the text around
two anchors and gives back what came before, between and after. A multi-line block
is easiest to quote as a raw string, `r"""…"""`, in which a backslash is just a
backslash, and `dedent` removes the indentation the quoting needed. A raw block
keeps every space as written, where a plain `"""…"""` block removes that
indentation by itself. A raw block ends at the first `"""`, so its text cannot
end in a `"` or hold `"""`. A text that does goes in `r#"…"#`, which ends only at
`"#` and runs over as many lines as it needs:

```medaka
import fs.{editFile}
import string.{cutBetween, dedent, replaceOnce}

config : String
config =
  r"""
  [server]
  port = 8080
  # begin generated
  old line 1
  old line 2
  # end generated
  host = "localhost"
  """

generated : String
generated = r"""
  new line 1
  new line 2
  """

begin : String
begin = "# begin generated\n"

finish : String
finish = "# end generated\n"

replaceBlock : String -> (String, String, String) -> String
replaceBlock new (before, _, after) = before ++ begin ++ new ++ finish ++ after

splice : String -> Result String String
splice text =
  map (replaceBlock (dedent generated)) (cutBetween begin finish text)

main =
  resultOrPanic "write" (writeFile "app.toml" (dedent config))
  resultOrPanic
    "port"
    (editFile "app.toml" (replaceOnce "port = 8080" "port = 9090"))
  resultOrPanic "splice" (editFile "app.toml" splice)
  print (resultOrPanic "read" (readFile "app.toml"))
  println
    (debug
      (mapErr display (editFile "app.toml" (replaceOnce "no such text" "x"))))
  println
    (debug (mapErr display (editFile "app.toml" (replaceOnce "line" "LINE"))))
```

It prints the edited file, then what a failed edit looks like:

```medaka-expect
[server]
port = 9090
# begin generated
new line 1
new line 2
# end generated
host = "localhost"
Err "app.toml: expected 1 occurrence of `no such text`, found 0"
Err "app.toml: expected 1 occurrence of `line`, found 2, on lines 4 and 5"
```

A script usually makes several edits, often to several files. `replaceEach pairs
text` makes each pair's replacement in turn, every `old` exactly once, and says
which pair failed. `replaceExactly n old new text` is the asserted edit for a text
that is there `n` times. `insertAfter anchor new text` and `insertBefore` put text
beside an anchor that is there once. `editFiles` takes a list of paths, each with
its function, and writes no file unless every function succeeded, so a script
that fails halfway leaves nothing half-edited. The old and new texts for the `host`
line end in a quote, so they are written as `r#"…"#`:

```medaka
import fs.{editFile, editFiles}
import string.{insertAfter, replaceEach, replaceOnce}

server : String
server = r"""[server]
port = 8080
host = "localhost"
"""

client : String
client = r"""[client]
port = 8080
retries = 3
"""

-- Each old text must be there exactly once when its turn comes.
serverEdits : List (String, String)
serverEdits = [
  ("port = 8080", "port = 9090"),
  (
    r#"host = "localhost""#,
    r#"host = "0.0.0.0"
workers = 4"#,
  ),
]

main =
  resultOrPanic "write" (writeFile "server.toml" server)
  resultOrPanic "write" (writeFile "client.toml" client)
  resultOrPanic "edit" (editFile "server.toml" (replaceEach serverEdits))
  match editFiles [
    ("server.toml", insertAfter "[server]\n" "name = \"main\"\n"),
    ("client.toml", replaceOnce "port = 8080\nretries = 5\n" "port = 9090\n"),
  ]
    Ok () => println "both edited"
    Err e => println (display e)
  print (resultOrPanic "read" (readFile "server.toml"))
```

The old text for the second file has gone stale, so neither file changed. The
message says how far the old text matched and quotes the line that differs:

```medaka-expect
client.toml: expected 1 occurrence of `port = 8080…`, found 0; its first line is at line 2, and its line 2 differs at column 11:
  wanted: "retries = 5"
  found:  "retries = 3"
[server]
port = 9090
host = "0.0.0.0"
workers = 4
```

A script that only reads and writes files needs no policy: `medaka run edit.mdk`.

### Count what is in a repository

`walkFiles root` lists every file under a directory in a stable order, and `glob`
takes a pattern such as `"tree/**/*.mdk"`. `countOn` turns a list into a map from
each key to its count. Sorting by `Down` count puts the biggest first, and the
second element of the key breaks ties by name. `float.toFixed` writes a float with a
given number of places (`float.toSignificant` a given number of significant digits, as
`'%.6g'` does), and `int.groupThousands` puts commas in an integer:

```medaka
import fs.{glob, makeDirAll, readLines, walkFiles}
import list.{Down(..), sortOn}
import map.{countOn, entries}
import path.{extname}
import string.{padLeft, padRight, repeat}
import float.{toFixed}
import int.{groupThousands}

put path n = resultOrPanic path (writeFile path (repeat n "x = 1\n"))

makeTree _ =
  resultOrPanic "mkdir" (makeDirAll "tree/src/sub")
  resultOrPanic "mkdir" (makeDirAll "tree/docs")
  put "tree/src/a.mdk" 1200
  put "tree/src/b.mdk" 30
  put "tree/src/sub/c.mdk" 4
  put "tree/docs/guide.md" 250
  put "tree/docs/notes.md" 7
  put "tree/Makefile" 3

lineCount path = length (resultOrPanic path (readLines path))

row total (ext, n) =
  let share = 100.0 * intToFloat n / intToFloat total
  padRight 10 ' ' (if ext == "" then "(none)" else ext)
    ++ padLeft 6 ' ' (intToString n)
    ++ padLeft 8 ' ' (toFixed 1 share ++ "%")

main =
  makeTree ()
  let files = resultOrPanic "walk" (walkFiles "tree")
  let ranked =
    sortOn (kv => (Down (snd kv), fst kv)) (entries (countOn extname files))
  println "ext         files   share"
  each println (map (row (length files)) ranked)
  let total = fold (n p => n + lineCount p) 0 files
  println "\{length files} files, \{groupThousands total} lines"
  let mdk = resultOrPanic "glob" (glob "tree/**/*.mdk")
  println "mdk: \{debug mdk}"
```

It prints:

```medaka-expect
ext         files   share
.mdk           3   50.0%
.md            2   33.3%
(none)         1   16.7%
6 files, 1,494 lines
mdk: ["tree/src/a.mdk", "tree/src/b.mdk", "tree/src/sub/c.mdk"]
```

`walkFiles` follows symbolic links and stops at the first entry it cannot read.
For a tree you did not make, `walkFilesLenient root` returns `(files, problems)`:
every regular file, and a message for each entry it could not read (a dangling
link, a directory without permission). It does not enter a link to a directory,
so a link that points at its own parent cannot trap it. `withTempDir prefix body`
runs `body` with a new private directory under `TMPDIR` (or `/tmp`) and removes it
and everything in it afterwards; `removeTree path` removes a path of your own the
same way and never follows a link.

A walk reads within the tree its root's grant names, and its type says so:
`walkFiles "tree"` performs `FileRead "tree/*"`, and each path it returns can
be read under that same grant. So a function that walks one tree and reads
what it finds can be given a row that names the tree,
`<FileRead "tree/*">`, and a policy that grants `tree/*` is enough to run
it. Under such a grant a link that leads out of the tree is an entry the walk
cannot read: an `Err` from `walkFiles`, one of the problems from
`walkFilesLenient`. So is a link whose target climbs above the tree to come
back into it or is written as an absolute path, and an entry more than 127
directories down. A root written as a literal is such a grant even in a
script that declares no row. A root built from a literal and a text read at
run time, `"tree/\{name}"`, is held to the part the checker sees, `tree`. A
root with no literal part, such as one read from the arguments, has no
bound, and its walk follows links. Write the root without a `/` at its end:
each path is the root, a `/` and the path below it.

`fs.readLines` is used to count lines rather than `string.lines`: see
[Line counts](#line-counts) below.

### Run a command and compare outputs

`io.runCommandOk program args` runs a program and returns its standard output and
standard error, or an `Err` naming the exit code. `diff.unified n (labelA, textA)
(labelB, textB)` prints the difference between two texts in the format `diff -u`
uses, with `n` lines of context, and prints nothing when the texts are equal.

`medaka run` starts a subprocess only when it is told which ones it may start.
Without that it refuses a program that can reach `runCommand`, before it runs
anything:

```
$ medaka run run_compare.mdk
error: run_compare.mdk:…: the built-in `runCommand` is reached via `main → capture → runCommandOk → runCommand`, and `medaka run` refuses it on purpose (a subprocess is started only under a policy that grants `Exec`) [T-TARGET-NOT-PROVIDED]
  …
  help: run it under a policy that grants it, `medaka run --policy <file> run_compare.mdk`, or build it with `medaka build run_compare.mdk -o <bin>`, then run `<bin>`
```

A policy is a TOML file that lists the effects a run may perform. This one lets the
script print, and start `printf` and `sh`:

```toml
[agent.capabilities]
Stdout = true
Exec = ["printf", "sh"]
```

`medaka run --policy` compares the policy with the effects of `main` before anything
runs, so a script that would start any other program, or read a file, does not
start at all. `medaka manifest run_compare.mdk` prints the effects of `main` in the
same notation, which is the quickest way to write the policy: copy its lines under
the heading `[agent.capabilities]`. The manifest's own heading is
`[package.capabilities]`, what a program needs, and a policy that keeps it grants
nothing. It prints a single
program as a string, `Exec = "printf"`, which means the same as the one-element
list. The comparison is why
`report` and `capture` below say `<Stdout>` and not `<IO>`: `IO` stands for every
host effect, and this policy grants two.

On Linux the policy also holds the programs the script starts. `medaka run
--policy` gives it to the kernel, so `printf` and `sh`, and whatever they start
in turn, read and write only the files the policy grants and the system's own
directories, and open no network socket unless it grants `Net`. A command that
needs a temporary file, such as a compiler or `mktemp`, has a directory made
for the run: `TMPDIR` names it, and it is removed shortly after the run ends.
`--no-confine` runs the script without the kernel's part. Both flags go before the
file: after it they are the script's own arguments, and `medaka run` prints a note
that it did not read them. A script you
`medaka build` is held the same way with no policy file: the binary gives the
kernel what its own `main` performs.
[The Kernel Backstop on Linux](../advanced/effects-9-kernel-backstop.md#what-the-kernel-holds)
says exactly what the kernel admits.


```medaka
import diff.{unified}
import io.{runCommandOk}

golden : String
golden = "alpha\nbeta\ngamma\ndelta\n"

report : String -> String -> <Stdout> Unit
report label out =
  if out == golden then
    println "\{label}: same"
  else
    print (unified 1 ("golden", golden) (label, out))

capture : String -> String -> <Exec "printf", Stdout> Unit
capture label text =
  let (out, _) = resultOrPanic label (runCommandOk "printf" [text])
  report label out

main =
  capture "run-a" golden
  capture "run-b" "alpha\nBeta\ngamma\n"
  println (debug (runCommandOk "sh" ["-c", "echo oops >&2; exit 3"]))
```

```
$ medaka run --policy run_compare.toml run_compare.mdk
run-a: same
--- golden
+++ run-b
@@ -1,4 +1,3 @@
 alpha
-beta
+Beta
 gamma
-delta
Err "sh exited 3: oops\n"
```

The captured output is a `String`, so bytes that are not UTF-8 arrive as U+FFFD.
`runCommand` takes no working directory and no environment: give them to the
program (`git -C dir status`), to `sh -c` as the `cd d && cmd` row of the
[table below](#python-and-shell-idioms-in-medaka) does, or use `process.run`,
described [next](#give-a-command-a-time-limit).

### Give a command a time limit

`runCommand` waits for as long as the program runs, and takes no working directory
and no environment. `process.run program options` takes both, with the arguments, text
for standard input and a time limit in milliseconds: build the options from
`runOptions` and change the fields that differ. It runs the program to its end, reads
standard output and standard error while it runs, and answers how it ended with
what each stream held. When the limit passes it asks the child's whole process group
to stop, kills the group 200 ms later if it has not, and answers `TimedOut` with what
the child had written until then. `outputLimit = Some n` keeps at most `n` bytes of each
stream: a child that writes more is stopped the same way, and the answer is
`OutputLimited`, so a child that never stops writing cannot fill this program's memory.

The program is an absolute path, or a name such as `sh`, which `run` looks up in the
script's own `PATH` as a shell does. No shell is involved either way, and a path that
is not absolute, such as `./tool.sh`, is refused: `fs.findProgram "./tool.sh"` answers
its absolute path. The child
gets exactly the directory and the environment (empty unless `environment` says
otherwise) its options name. The directory is `process.rootDir`, which is `/`, unless
`workDir` says otherwise: `process.ownDir ()` is the script's current directory, and
`process.workDirAt dir` names another one, carrying `FileRead dir` in its row. The
output is text: bytes that are not UTF-8 arrive as U+FFFD, and `process.runBytes`
answers the bytes instead. A program that does not exist is an `Err`.

```medaka
import process.{ExitStatus(..), RunEnd(..), RunResult(..), run, runOptions}

describe : RunEnd -> String
describe (Ended (Exited code)) = "exit \{code}"
describe (Ended (Signalled n _)) = "killed by signal \{n}"
describe (TimedOut _) = "stopped at the time limit"
describe (OutputLimited _) = "stopped at the output limit"

limited : (program : String) ->
  List String ->
  Int ->
  <Exec program, Clock, Stdout> Unit
limited program arguments ms =
  let options = { runOptions |
    arguments = arguments,
    environment = [("PATH", "/usr/bin:/bin")],
    timeoutMs = Some ms,
  }
  match run program options
    Err _ => println "did not start"
    Ok result =>
      print result.out
      println (describe result.outcome)

main =
  limited "/bin/sh" ["-c", "echo quick"] 5000
  limited "/bin/sh" ["-c", "echo slow; sleep 30; echo never"] 200
```

`process` works on Linux, under a policy that grants `Exec` for the program and `Clock`
for the wait, or in a native build:

```toml
[agent.capabilities]
Stdout = true
Clock = true
Exec = ["/bin/sh"]
```

```
$ medaka run --policy time_limit.toml time_limit.mdk
quick
exit 0
slow
stopped at the time limit
```

`runOptions` starts the child in `/` with an empty environment, where a shell starts it
in the directory it is in with its own variables. `inheritOptions ()` is `runOptions`
with the current directory and the whole environment of the script.
`Env.override` sets a variable for the child, replacing the value it
has when the script was started with one:

```medaka
import env as Env
import process.{RunResult(..), inheritOptions, run}
import string.{lines, trim}

main = match currentDir ()
  Ok here =>
    let base = inheritOptions ()
    let options = { base |
      arguments = ["-c", "echo $GREETING; pwd -P"],
      environment = Env.override [("GREETING", "hello")] base.environment,
    }
    match run "sh" options
      Ok result => match lines (trim result.out)
        [greeting, dir] =>
          println greeting
          println "same directory: \{dir == here}"
        _ => println "unexpected output"
      Err _ => println "did not start"
  Err _ => println "no current directory"
```

Reading the directory and the environment is `Env`. The program is written in the
script as a name, so the policy names it too, and admits the file `PATH` gives for
that name when the script runs:

```toml
[agent.capabilities]
Stdout = true
Clock = true
Env = true
Exec = ["sh"]
```

```
$ medaka run --policy run_here.toml run_here.mdk
hello
same directory: True
```

`currentDir ()` is an `Err` when the directory has been removed, and then
`inheritOptions ()` leaves `workDir` at `rootDir`. `environment ()` lists the variables in the
order the system gives them.

`run` answers with the output when the child has ended. A script that wraps a long
command shows the output while the command runs: `process.runStreaming` takes the same
options and a function, calls the function with each piece of output as it is read,
and answers how the run ended.

```medaka
import bytes as B
import process.{OutputStream(..), runOptions, runStreaming}

forward : OutputStream -> B.Bytes -> <Stdout, Stderr> Unit
forward ChildStdout bytes = B.writeStdout bytes
forward ChildStderr bytes = B.writeStderr bytes

main =
  let options = { runOptions |
    arguments = ["-c", "echo compiling; echo linking; exit 3"],
    timeoutMs = Some 5000,
  }
  println (debug (runStreaming "/bin/sh" options forward))
```

```toml
[agent.capabilities]
Stdout = true
Stderr = true
Clock = true
Exec = ["/bin/sh"]
```

```
$ medaka run --policy live_output.toml live_output.mdk
compiling
linking
Ok (Ended (Exited 3))
```

A piece is what one read returned, so a line can arrive in two pieces, and so can a
character of several bytes: `forward` hands the bytes on as they are
(`writeStdout`, `writeStderr`) and decodes nothing. The two streams
are separate pipes: a piece of one and a piece of the other can arrive in either order,
whichever the child wrote first, so error lines can show before output the child wrote
earlier. A wrapper that only passes the output on keeps the child's order with
`runAttached`, below; `runStreaming` is for a script that reads or captures what passes. A script that wants whole lines keeps the bytes left
over from the piece before, puts the new piece after them and cuts at the newline with
`bytes.split`: every piece of the answer but the last is a whole line, and the last is
the start of the line still to come.

A command that needs the terminal, such as an editor or a pager, or one whose output
the script only passes on, runs with `process.runAttached`. It takes the same options;
the child reads and writes the script's own streams, nothing it writes passes through
the script, and the answer is how it ended, such as `Ok (Ended (Exited 0))`. The child
stays in the script's process group, so an interrupt from the terminal reaches both.

The same module starts a child and returns a handle at once (`start`, with `tryRead`,
`pollExit` and `signal`), for a script that talks to the child while it runs. The
`process_async` module has those operations as tasks that wait, with deadlines and
cancellation. A data type that keeps a `Process p` in a field declares the parameter
with the kind `Process` takes:
`data Job (p : Authority Exec) = Job { child : Process p, name : String }`.

### Turn JSON into a report

`json.parseLines` reads JSON Lines: one result per non-blank line, so a malformed
line is an `Err` for that line and the rest still parse. `json.decoder` turns a
value into a record: a decoder is a `defer` block that reads one field a line and
ends in `deferPure`, and `decode` runs it. Its `Err` is a `DecodeError` that
prints as the path and the reason, `$["ms"]: expected number, found string`.
For one value out of a document, `json.atPath` follows a list of keys and indexes,
each written as a string (`["rows", "0", "name"]`), and its `Err` says which step
failed.
`math` has `mean`, `median`, `stdev` and `percentile`, and `float.roundInt` rounds a
float to an `Int`. `json.pretty n` prints a value over several lines, indented `n` spaces,
and `csv.render` writes rows of fields as CSV, quoting where it must:

```medaka
import csv as C
import json.{Json(..), atPath, jObject, parseLines, pretty}
import json.decoder as D
import list.{partitionResults}
import map.{entries, groupOn}
import math.{mean, median, percentile}
import float.{roundInt, toFixed}
import string.{dedent}

log : String
log =
  r"""
  {"path": "/home", "ms": 12.5, "status": 200}
  {"path": "/api", "ms": 80, "status": 200}
  {"path": "/api", "ms": 240.25, "status": 500}
  not json
  {"path": "/home", "ms": 15, "status": 404}
  """

data Req = { path : String, ms : Float, status : Int }

request : D.Decoder Req
request = defer
  path <- D.field "path" D.string
  ms <- D.field "ms" D.number
  status <- D.field "status" D.int
  deferPure Req { path = path, ms = ms, status = status }

whole : Option Float -> Json
whole x = JInt (roundInt (optionOr 0.0 x))

pathRow : (String, List Req) -> List String
pathRow (path, rs) =
  let avg = optionOr 0.0 (mean (map (r => r.ms) rs))
  [path, intToString (length rs), toFixed 1 avg]

main =
  let (bad, parsed) = partitionResults (parseLines (dedent log))
  let (unusable, reqs) = partitionResults (map (D.decode request) parsed)
  let times = map (r => r.ms) reqs
  let byStatus = entries (groupOn (r => r.status) reqs)
  let stats = jObject [
    ("mean", whole (mean times)),
    ("median", whole (median times)),
    ("p90", whole (percentile 90.0 times)),
  ]
  let statuses = map ((s, rs) => (intToString s, JInt (length rs))) byStatus
  let report = jObject [
    ("requests", JInt (length reqs)),
    ("skipped", JInt (length bad + length unusable)),
    ("ms", stats),
    ("by_status", jObject statuses),
  ]
  println (pretty 2 report)
  println (debug (atPath ["by_status", "200"] report))
  println (debug (atPath ["ms", "max"] report))
  let byPath = entries (groupOn (r => r.path) reqs)
  print (C.render (["path", "count", "mean_ms"] :: map pathRow byPath))
```

It prints:

```medaka-expect
{
  "requests": 4,
  "skipped": 1,
  "ms": {
    "mean": 87,
    "median": 48,
    "p90": 192
  },
  "by_status": {
    "200": 2,
    "404": 1,
    "500": 1
  }
}
Ok 2
Err "at ms: no key \"max\""
path,count,mean_ms
/api,2,160.1
/home,2,13.8
```

To read a whole JSON document, use `json.parse` in place of `parseLines`. To write
JSON Lines, `json.renderLines` is the other half of `parseLines`.

A decoder reads into a document as far as it needs: `D.field "rows" (D.list
request)` is the list of records under `rows`, `D.members D.int` is an object's
keys with their values, where Python has `.items()`, and `D.optionalField` and
`D.nullable` read what may be absent or `null`. A script that cannot go on without
its input ends on the error: `resultOrPanic "rows" (D.decode rows doc)`.

A JSON array is a `JArray` holding an `Array`, not a list. `toList` gives its
elements as a list: `names (JArray items) = map name (toList items)`. An array
is written `[|1, 2, 3|]`, where `[1, 2, 3]` is a list, and `array.fromList`
turns one into the other.

## First round trips

These are the facts that most often cost a failed run. The compiler's message names
most of them; the aim here is to save the round trip.

### A plain block, not `do`

Statements in `main` are lines of an indented block. `do` is for chaining `Option`
and `Result` values, not for sequencing output; used for output it gives
`` this `do` block needs a `Thenable` value here, such as `Option` or `Result`, but got `Unit` ``,
with the help `` a `Unit` statement belongs in a plain block, and inside a `do` block it is written `let _ = …` ``.

```medaka
main =
  println "a plain indented block"
  println (debug [1, 2, 3])
  println (debug "text")
  println (display "text")
```

```medaka-expect
a plain indented block
[1, 2, 3]
"text"
text
```

Medaka has no `show`: the function is `debug`, which renders a value the way a
program would write it, strings in quotes. `display` renders the plain text.
Writing `show` gives `` unbound variable `show` `` with the help
`` did you mean `debug`? (Haskell's `show` is `debug` in Medaka) ``.

### Results are values, not statements

`writeFile`, `readFile` and most of `fs` return a `Result`. A `Result` cannot stand
alone as a statement: the compiler says `` this statement's value (`Result String Unit`) is discarded; only a `Unit` expression may stand alone as a statement ``. Either unwrap it
with `resultOrPanic "context" (…)`, which stops the script with the context and the
error when it is an `Err`, or match on it:

```medaka
main =
  resultOrPanic "write demo.txt" (writeFile "demo.txt" "hello\n")
  match readFile "demo.txt"
    Ok text => print text
    Err e => println "cannot read: \{e}"
  println (debug (readFile "missing.txt"))
```

```medaka-expect
hello
Err "ENOENT: missing.txt: No such file or directory"
```

`readFile` returns text, so a file that is not valid UTF-8 is an `Err`:
`EILSEQ: <path>: not valid UTF-8 (use readFileBytes for raw bytes)`. Python's
`open(p).read()` raises `UnicodeDecodeError` on the same file. A script that reads
files it did not write, such as every file of a repository, matches on that `Err` and
skips the file, or reads it with `readFileBytes`.

A step that may fail follows another with `flatMap`, which takes the step first and so
sits after `|>`: `Int.parse text |> flatMap half`, for a `half : Int -> Option Int`.
`andThen` takes the value first, `andThen (Int.parse text) half`, so
`Int.parse text |> andThen half` hands it the two the wrong way round and is a type
mismatch.

`let _ = writeFile …` also compiles, and throws the `Err` away without a word. The
house style keeps `let _ =` inside `do` blocks; in a plain block, unwrap or match.
A failure that is acceptable is dropped with `bestEffort`, which takes the reason
first, as text the reader of the call can see:
`bestEffort "the lock file may already be gone" (removeFile lockPath)`.

```medaka
main =
  let _ = readFile "missing.txt"
  println "the Err above was dropped without a word"
```

```medaka-expect
the Err above was dropped without a word
```

### Effects in signatures

A function with a signature must name every effect it performs. A `shout : String ->
Unit` that calls `println` is rejected with `` performs <Stdout> where only <> is allowed ``. Write the row, here
`<IO>`, or leave the signature off: inference fills the row in, and leaving `main`
and script helpers unsigned is the easiest way.

`medaka check file.mdk` prints the signature it inferred for each top-level name,
row included: `shout : String -> <Stdout> Unit`. To sign a helper, leave the
signature off, run `check`, and paste the line it prints. `medaka lint` warns about
each top-level name but `main` that has no signature, so a script kept for later ends
up signed this way, and one written to run once need not be.

```medaka
shout : String -> <IO> Unit
shout s = println (s ++ "!")

main = shout "a helper with a signature names its effects"
```

```medaka-expect
a helper with a signature names its effects!
```

A top-level value performs no effect, because it is initialised once, at startup.
`home = Env.getOr "HOME" "/"` is rejected with `` top-level value `home` performs <Env {"HOME"}> when it is initialised ``.
Make it a function of `()`, `home () = Env.getOr "HOME" "/"`, and call it as `home ()`.

### Imports

A bare `import fs` binds only the module's qualifier: call `Fs.walkDir`. To call it
as plain `walkDir`, write `import fs.{walkDir}`. Using a module's function without
either gives `` unbound variable `walkDir` `` with the help line `` add `import fs.{walkDir}` ``.

Most of what scripts need is not in the prelude. Where the common names live:

- `string`: `trim`, `padLeft`, `padRight`, `repeat`, `lines`, `split`, `join`,
  `contains`, `replaceFirst`, `replaceAll`, `replaceOnce`, `replaceEach`,
  `insertAfter`, `chars`, and the
  questions about a string's characters: `all`, `any`, `find`, `countWhere`,
  `takeWhile`, `dropWhile`, `span`.
- `list`: `sortOn`, `sort`, `tally`, `take`, `drop`, `reverse`, `zip`, and `last`,
  which gives an `Option` because a list may be empty.
- `path`: `basename`, `dirname`, `extname`.
- `map`: `countOn`, `groupOn`, `entries`, and for one key `get`, `getOr`, `has`,
  `insert` and `delete`, where Haskell and Python have `lookup`, `member` and
  `remove`. `set` has `has`, `insert` and `delete`. An empty map or set is
  `empty`, from the prelude.
- The prelude, with no import: `map`, `filter`, `filterMap`, `flatMap`, `fold`,
  `each`, `forEach`, `length`, `isEmpty`, `toList`, `any`, `all`, `find`, `count`,
  `sum`, `product`, `elem`, `maximum`, `minimum`, `fst`, `snd`, `optionOr`, `mapErr`,
  `resultOr`, `resultOrPanic`, `intToString`, `debug`. Haskell's prelude has some
  that Medaka's does not: `head`, `take`, `drop`, `zip` and `reverse` come from
  `list`, and reading a number from text is `int.parse`, which gives an
  `Option Int`. There is no `concatMap` (it is `flatMap`) and
  no `foldl` (it is `fold`); `concatMap` gives
  `` unbound variable `concatMap` ``, with the help
  `` did you mean `flatMap`? (Haskell's `concatMap` is `flatMap` in Medaka) ``.

The [library index](../stdlib/index.md) lists every name of every module with its
type, one to a line, so a search of that one file for a name or for part of a type
(`zip`, `-> Array Char`) says where the function lives and how it is called. Search
it before writing a helper. Every name the prelude gives with no import is on the
[`core` page](../stdlib/core.md), and in the index under `core`.

`string.chars` gives a string's characters as a `List Char`, for a function that
walks them with pattern matching (`string.toChars` gives an `Array Char`). A question
about the characters needs no list: `string.all`, `any`, `find`, `countWhere`,
`takeWhile`, `dropWhile` and `span` take the string itself. Several of those names
are also the prelude's list functions, so import the module under a name
(`import string as S`) and write `S.all`.

```medaka
import fs as F
import fs.{listDir}
import list.{sortOn, tally}
import path.{basename}
import string as S
import char
import string.{lines, padLeft, repeat, trim}

main =
  println (debug (basename "src/lib/main.mdk"))
  println (debug (trim "  padded  "))
  println (S.takeWhile (c => c /= '#') "guide.md#imports")
  println (debug (S.all Char.isDigit "2026"))
  println (debug (S.chars "abc"))
  println (padLeft 5 '.' "ab")
  println (repeat 3 "ab")
  println (debug (lines "a\nb"))
  println (debug (sortOn negate [3, 1, 2]))
  println (debug (tally ["x", "y", "x"]))
  println (debug (flatMap (x => [x, x]) [1, 2]))
  println (debug (fold (+) 0 [1, 2, 3]))
  println (debug (any (> 2) [1, 2, 3]))
  println (debug (F.isFile "no-such-file"))
  println (debug (listDir "no-such-dir"))
```

```medaka-expect
"main.mdk"
"padded"
guide.md
True
['a', 'b', 'c']
...ab
ababab
["a", "b"]
[3, 2, 1]
[("x", 2), ("y", 1)]
[1, 1, 2, 2]
6
True
Err (IoError { kind = NotFound, code = "ENOENT", subject = Some "no-such-file", message = "No such file or directory" })
Err (IoError { kind = NotFound, code = "ENOENT", subject = Some "no-such-dir", message = "No such file or directory" })
```

### Floats and integers

`round` returns a `Float`. Integer `/` and `%` need an `Int`, so convert with
`floatToInt (round x)`, or use `float.roundInt` (also `floorInt` and `ceilInt`):

```medaka
import float.{roundInt}

main =
  println (debug (round 7.6))
  println (debug (floatToInt (round 7.6) / 2))
  println (debug (roundInt 7.6 / 2))
```

```medaka-expect
8.0
4
4
```

Three answers differ from Python's, and only for a negative or a halfway number, so a
ported script can pass its tests and still be wrong. Integer `/` and `%` round toward
zero, as in C, where Python's `//` and `%` round down; `int.floorDiv` and
`int.floorMod` round down. `round` takes a half away from zero, where Python's takes
it to the even neighbour:

```medaka
import int.{floorDiv, floorMod}

main =
  println (debug [(0 - 7) / 2, (0 - 7) % 2])
  println (debug [floorDiv (0 - 7) 2, floorMod (0 - 7) 2])
  println (debug [round 0.5, round 1.5, round 2.5])
```

```medaka-expect
[-3, -1]
[-4, 1]
[1.0, 2.0, 3.0]
```

Python prints `[-4, 1]` for `[-7 // 2, -7 % 2]` and `[0, 2, 2]` for the three calls of
`round`.

### Regular expressions

`regex` uses RE2. Write patterns as raw strings, `r"\d+"`, instead of doubling every
backslash. A replacement template names groups `$1`, `$2`, not `\1`: a backslash
followed by a digit is kept as literal text. `Match` and `Group` both have a `text`
field; a lambda that reads it takes its record from what the lambda is applied to.
Where nothing in the declaration says which record is meant, as in a top-level
`textOf m = m.text` with no signature, the compiler says
`` ambiguous field `.text`: it is declared by `Group` and `Match` and the record type is undetermined; annotate the record, as in `(r : Group).text` ``.
A signature or an annotation such as `(m : R.Match).text` settles it.

```medaka
import regex as R

main =
  let re = R.compileOrPanic r"(\w+)@(\w+)"
  println (R.replaceAll re "$2/$1" "user@host, ann@site")
  println (R.replaceAll re r"\2/\1" "user@host")
  println (debug (map (m => m.text) (R.findAll re "user@host, ann@site")))
```

```medaka-expect
host/user, site/ann
\2/\1
["user@host", "ann@site"]
```

### Replacing text

`string.replaceFirst old new s` replaces only the first occurrence. Python's
`s.replace(old, new)` replaces every one. For every occurrence use `replaceAll`; for
an edit that must hit exactly one place, use `replaceOnce`, which is an `Err` when
the text occurs no times or more than once:

```medaka
import string.{replaceFirst, replaceAll, replaceOnce}

main =
  println (replaceFirst "a" "o" "banana")
  println (replaceAll "a" "o" "banana")
  println (debug (replaceOnce "ban" "pan" "banana"))
  println (debug (replaceOnce "n" "m" "banana"))
```

```medaka-expect
bonana
bonono
Ok "panana"
Err "expected 1 occurrence of `n`, found 2"
```

### Line counts

`string.lines` splits on every `\n`, so a text that ends in a newline ends in an
empty line. `fs.readLines` does not produce that last empty line. The file
`wc -l` counts as two lines is two lines with `readLines`. Both remove a `\r`
before the `\n`, so a file with CRLF line ends gives the same lines as one
without; where the `\r` matters, as it does to `sed` and `grep`, write
`split "\n" text`:

```medaka
import fs.{readLines}
import string.{lines}

main =
  println (debug (lines "a\nb\n"))
  resultOrPanic "write" (writeFile "two.txt" "a\nb\n")
  println (debug (readLines "two.txt"))
```

```medaka-expect
["a", "b", ""]
Ok ["a", "b"]
```

### An empty list

`xs == []` compares elements, so it needs `Eq` for the element type: on a list of
records that do not derive it, the message is
``no impl of Eq for Link``, and its help reads
``add `deriving (Eq)` to `Link` or write `impl Eq Link` ``.
`isEmpty xs` asks the question of any list, and so does a `match` with a `[]` arm:

```medaka
data Link = Link { target : String }

main =
  let broken : List Link = []
  println (isEmpty broken)
```

```medaka-expect
True
```

### Checksums

`crypto.sha256_fast.digest` is the digest `sha256sum` prints, computed in the
runtime. It takes `Bytes`, which `bytes.fromArray` makes from what `readFileBytes`
returns, and `hex.encode` writes the digest out:

```medaka
import bytes as B
import crypto.sha256_fast
import hex as H

main =
  resultOrPanic "write" (writeFile "two.txt" "a\nb\n")
  match readFileBytes "two.txt"
    Err e => println e
    Ok ints => match B.fromArray ints
      None => println "not bytes"
      Some bytes => println (H.encode (Sha256Fast.digest bytes))
```

```medaka-expect
911169ddaaf146aff539f58c26c489af3b892dff0fe283c1c264c65ae5aa59a2
```

`crypto.sha256.digest` returns the same digest and is the one to use on secret
material: `crypto.sha256_fast.digest` makes no constant-time promise.

### Standard input and exit codes

`readAll ()` returns the whole of standard input as one string, `exit n` ends the
program with status `n`, and `io.eprintln` writes a line to standard error. A hook
or a filter needs no more. This one reads a tool call as JSON and refuses a command
by its exit code:

```medaka
import io.{eprintln}
import json.{Json(..), atPath, parse}
import string.{contains}

-- A tool-call hook. The call arrives as one JSON document on standard input.
-- Exit code 2 refuses the call, with the reason on standard error.
refusal : String -> Option String
refusal input = match parse input
  Err _ => None
  Ok call => match atPath ["tool_input", "command"] call
    Ok (JString command) if contains "rm -rf" command =>
      Some "refused: this hook lets no tool run `rm -rf`"
    _ => None

main = match refusal (readAll ())
  None => println "allowed"
  Some reason =>
    eprintln reason
    exit 2
```

```medaka-expect
allowed
```

```
$ echo '{"tool_input": {"command": "ls -l"}}' | medaka run rt_stdin.mdk
allowed
$ echo '{"tool_input": {"command": "rm -rf build"}}' | medaka run rt_stdin.mdk; echo "exit $?"
refused: this hook lets no tool run `rm -rf`
exit 2
```

A script that answers as its input arrives reads one line at a time with
`readLineOpt ()`, which is `None` at the end of the input:

```medaka
number : Int -> <Stdin, Stdout> Unit
number n = match readLineOpt ()
  None => println "\{n} lines"
  Some line =>
    println "\{n + 1}: \{line}"
    number (n + 1)

main = number 0
```

```medaka-expect
0 lines
```

```
$ printf 'a\nb\n' | medaka run rt_lines.mdk
1: a
2: b
2 lines
```

`exit` does not return, so it stands where a value of any type is due. A script can
keep one way out for bad input and call it from anywhere:

```medaka
import io.{eprintln}
import int

die : String -> <Stderr> a
die why =
  eprintln why
  exit 2

port : String -> <Stderr> Int
port text = match Int.parse text
  Some n => n
  None => die "not a port: \{text}"

main = println (port "8080")
```

```medaka-expect
8080
```

A `String` is always valid UTF-8, so `readAll` puts U+FFFD in place of each input
byte that is not. Python's `sys.stdin.read()` raises on such input instead. Where a
script and its Python original must agree on JSON, two more differences matter:
`json.get` returns the first member with a given key where a Python `dict` keeps the
last, and `json.parse` refuses `NaN`, `Infinity` and a number too large for a float
(`1e400`), which `json.loads` reads. It also refuses an integer outside the range of
`Int`, which is -2^62 to 2^62 - 1: a 64-bit identifier in a data file can be such a
number, and a file that holds one has to carry it as a string.

A file saved with a byte order mark keeps it in the text `readFile` returns, as it
does in Python's `open(p).read()`, and the first heading or the first column name of
such a file then does not compare equal to what the script expects.
`optionOr text (stripPrefix "\u{feff}" text)`, with `stripPrefix` from `string`,
is the text without it.

Standard output is buffered when it is a pipe or a file, and standard error is not.
A script's lines still arrive in the order it wrote them: what waits in the buffer
is written before a line goes to standard error, before a read of standard input,
before `sleepMs` and before a child process starts. A long computation that prints
progress with none of those in between can call `flushStdout ()` to show a line at
once. When standard output cannot be written, as on a full disk, the script says so
on standard error and exits with status 1. When its reader has gone away, as in
`script | head -1`, the script stops at its next write without a message, and the
shell sees status 141, as from any other tool. A program started with `runCommand`
or `process` is stopped the same way when the reader of its own output leaves.

A script that does not start has no status of its own: `medaka run` exits with
status 1 when the script does not check, when the policy refuses it, and when the
arguments before the script's name are wrong, each with the reason on standard
error. A script whose caller must tell its verdict apart from those does not use
status 1 for it.

### Flags and `--help`

`args ()` is the list of arguments after the script's name. Everything after the name
is the script's, a `--` included: `medaka run tool.mdk -- x` gives `["--", "x"]`, and
the options of `medaka run` itself (`--policy`) go before the name. For a script with
flags, describe them once with the `args` module: `script` names the script and
lists its flags, `withOperands` says what else it takes, and `parseOrExit` reads
the arguments against that list.

```medaka
import args.{
  flag, flagValue, intValue, parseOrExit, script, switch, withOperands
}
import string.{join}

flags = [
  switch ["--all", "-a"] "count hidden files too",
  intValue ["--top"] "N" "show only the N largest",
]

census = withOperands "<directory>..." (script "census" flags)

main =
  let given = parseOrExit census
  let top = optionOr "10" (flagValue "--top" given)
  println "all=\{debug (flag "--all" given)} top=\{top}"
  println (join " " ("directories:" :: given.positionals))
```

```medaka-expect
all=False top=10
directories:
```

```
$ medaka run rt_flags.mdk --top 3 src docs
all=False top=3
directories: src docs
$ medaka run rt_flags.mdk --help
usage: census [options] <directory>...

options:
  --all, -a   count hidden files too
  --top <N>   show only the N largest
$ medaka run rt_flags.mdk --top many; echo "exit $?"
census: --top: expected an integer, got 'many'
exit 2
```

`--help` and `-h` print that usage text and exit with status 0. An argument the
list refuses is reported on standard error under the script's name, with exit
status 2. `flag`, `flagValue` and `flagValues` then ask what was given, and
`.positionals` holds the arguments no flag claimed. A `value` flag may be given
more than once, and `flagValues` returns every value in the order given. A bare
`--` is refused like an unknown flag unless the list is also wrapped in
`withTrailing TrailingAfterSeparator`; everything after the `--` is then in
`.rest`, flags included. A script that takes only
flags wraps its list in `withNoOperands` instead of `withOperands`, and such an
argument is then refused like an unknown flag. A script that wants to decide
for itself calls `outcomeOf` on `args ()` and matches on `Parsed`, `HelpAsked` and
`Refused`.

A flag may be given more than once: `flagValues` lists every value in the order
given, where `flagValue` is the first. A script that wraps another command takes
that command after a `--`, so that the command's own flags are not read as the
script's. `withTrailing TrailingAfterSeparator` asks for that, and `.rest` holds
everything after the `--`:

```medaka
import args.{
  Trailing(..), flagValues, parseOrExit, script, value, withOperands,
  withTrailing
}

flags = [value ["--env"] "NAME=VALUE" "set a variable for the command"]

wrap =
  withTrailing
    TrailingAfterSeparator
    (withOperands "-- <command>..." (script "wrap" flags))

main =
  let given = parseOrExit wrap
  println "env: \{debug (flagValues "--env" given)}"
  println "command: \{debug given.rest}"
```

```medaka-expect
env: []
command: []
```

The same wrapping serves a script whose operands may begin with `-`, such as file
names. A script that takes operands and is not wrapped this way refuses `--` as
an unknown flag. Wrapped, it accepts `tool -- -odd-name.txt`, and its operands
are `given.positionals ++ given.rest`.

```
$ medaka run rt_wrap.mdk --env A=1 --env B=2 -- make --keep-going test
env: ["A=1", "B=2"]
command: ["make", "--keep-going", "test"]
```

### Testing a script

Tests go in a file beside the script. `main_test.mdk` tests `main.mdk`, and it
imports what it tests like any other module: `import main.{parse, total}`. Being
the test file of `main`, it may import names that `main.mdk` does not export, as
[chapter 10](10-tooling-and-workflow.md) describes for any module.
`medaka test main_test.mdk` runs that file, and `medaka test .` runs every test
file of the directory.

A test that needs a scratch directory hands its body to a helper as a function,
and the function goes in parentheses:

```medaka-nocheck: a test file, which needs a module to test
import test.{expectEqual}
import test_process.{withScratchDir}

test "a note is written and read back" = withScratchDir (dir =>
  let path = "\{dir}/note.txt"
  match writeFile path "one\n"
    Err e => expectEqual "" e
    Ok _ => expectEqual (Ok "one\n") (readFile path))
```

Without the parentheses, `withScratchDir dir => ...` is a function of two
parameters named `withScratchDir` and `dir`, and `medaka check` says so.

`expectEqual` takes the expected value first, and a failure reads
`expected A but got B`. It compares its two values and prints them when they differ, so a type
of the script's own that a test compares is declared `deriving (Eq, Debug)`. Tuples
of up to five elements have both; past that, compare a record. `medaka test .` runs
every `.mdk` file under the directory, a scratch program kept there included, so
keep those elsewhere.

Several checks in one test go in a list, `expectAll [...]`, and a failure names
the member that failed: `member 2 of 3: expected ...`. A `Result` has checks of
its own. `expectOkThen k r` runs `k` on the `Ok` payload and otherwise fails
naming the error, `expectErrContains "ENOENT" r` passes on an `Err` whose text
contains the needle, and `expectOk` and `expectErr` check only which side it is.
A helper of the test file's own that sets something up and then runs the test's
body takes the body as a function, as `withScratchDir` does. Its signature carries
an effect row `e` for whatever the body performs, so the helper does not list it:

```medaka-nocheck: a test file, which needs a module to test
import test.{Expectation, expectAll, expectEqual, expectErrContains, expectOkThen, fail}
import test_process.{withScratchDir}
import main.{double}

-- A scratch directory that already holds `notes.txt`.
withNotes : (String -> <e> Expectation) -> <FileRead, FileWrite | e> Expectation
withNotes body = withScratchDir (dir =>
  match writeFile "\{dir}/notes.txt" "one\n"
    Err e => fail e
    Ok _ => body dir)

test "notes are read back, and a missing file is an error" = withNotes (dir =>
  expectAll [
    expectOkThen (text => expectEqual "one\n" text) (readFile "\{dir}/notes.txt"),
    expectErrContains "ENOENT" (readFile "\{dir}/missing.txt"),
    expectEqual 4 (double 2),
  ])
```

`Expectation` is imported to be named in the signature.

A test can also run the script as a program and read what it printed.
`test_process.medakaBin ()` is the `medaka` that is running the tests. The
test's working directory is the one `medaka test` was started in, so a test that
names `main.mdk` is run from the script's directory (a wrapper script changes to
it first):

```medaka-nocheck: a test file, which needs a script to run
import string.{startsWith}
import test.{expectEqual}
import test_process.{medakaBin}

test "the script prints its usage" =
  match runCommand (medakaBin ()) ["run", "main.mdk", "--help"]
    Err e => expectEqual "" e
    Ok (status, out, _) => expectEqual (0, True) (status, startsWith "usage:" out)
```

A script that runs under a policy is started the same way with its policy,
`["run", "--policy", "tool.toml", "main.mdk", "--help"]`. On the VM the test file
needs a policy of its own that lets it start a program and find the binary,
`medaka test --engines vm --policy test.toml main_test.mdk` with:

```toml
[agent.capabilities]
Exec = true
Env = ["MEDAKA", "MEDAKA_ROOT"]
```

Without it every test of the file is refused, the ones that start nothing
included, so tests that run the program are best kept in a file of their own.
A test that starts the program with `process.run` instead of `runCommand` also
waits on a clock, so its policy adds `Clock = true`.
A test of that file that uses `withScratchDir` reads and writes files at a path
known only when it runs, so the policy grants those too, with `FileRead = true`
and `FileWrite = true`.

What a test writes with `println` or `eprintln` is kept out of the report while
the test passes. When it fails, both are printed under its `FAIL` line, so a
print is a way to see what a failing test saw:

```
  FAIL main_test.mdk:9: a total is the sum of its rows
       expected 6 but got 5
       printed on standard output:
         rows: [1, 2, 2]
```

A property runs its law on many inputs and then on smaller and smaller ones, so
what those runs print would bury the case that matters. When a property fails,
its law is run once more on the counterexample it ended at, and only what that
last run prints is shown, under the counterexample.

A doctest sits in the module it documents, not in the test file: a `-- > expr`
line in a function's doc comment, then the expected value. `medaka test main.mdk`
runs them. The example is one expression, so a name it needs is bound with
`let ... in` on the same line, `-- > let rows = [1, 2] in total rows`; a `let`
with no `in` does not parse. It sees the names the module sees, so an example that
needs another import belongs in the test file instead
([chapter 10](10-tooling-and-workflow.md) has the rest).

### Which engine

Use `medaka run` to execute a script on the bytecode VM. The first run of a
script, and the first after an edit to it or to a module it imports, prepares the
program, which takes a few tenths of a second; later runs reuse that work and
start in a few hundredths. `MEDAKA_NO_RUN_CACHE=1` turns the reuse off. For repeated runs of a
compute-heavy script, `medaka build` produces a native executable. A script that
starts a subprocess runs under `medaka run --policy <file>`, or as a native build.
Its tests run the same two ways: `medaka test` builds them natively, and
`medaka test --engines vm --policy <file>` runs them on the VM under the policy,
with no native build.
The [engines table](../stdlib/ENGINES.md) lists which operations each engine
supports.

## Limits of `medaka run`

The default bytecode VM reuses frames for tail calls. The CSV example below
prints `rows: 25000` with bare `medaka run`. The tree-walking evaluator,
selected with `--engine=eval`, has a call-depth limit of 25,000. These
measurements show where that evaluator reaches its limit on the given input
shapes, alongside sizes handled by native builds.

| call | `medaka run --engine=eval` | `medaka build` |
|---|---|---|
| `csv.parse` of rows `a,b,c` | 24,000 rows ok; 25,000 overflow | 300,000 ok |
| `diff.editScript` of two lists of lines, one in a thousand different | 12,000 lines ok; 13,000 overflow | 100,000 ok |
| `fs.walkDir` of one directory of empty files | 20,000 ok; 25,000 overflow | 120,000 ok |

For big inputs, `medaka build`. The `json` functions are not in the table: `parse`
and `parseLines` run under `run` on wide input, such as an array of 100,000 objects,
a string of 200,000 characters or 100,000 lines. They refuse a value nested deeper
than 2048 levels under either engine. With `--engine=eval`, the report program
above still reaches the depth limit on a large JSON Lines log because
`list.partitionResults` consumes one evaluator frame per row after `parseLines`
returns. The CSV probe reads its row count from the environment.

```medaka
import csv as C
import string.{repeat}
import int

main =
  let n = optionOr 1000 (Int.parse (optionOr "1000" (getEnv "N")))
  match C.parse (repeat n "a,b,c\n")
    Ok rows => println "rows: \{length rows}"
    Err e => println "err \{e}"
```

```
$ N=24000 medaka run --engine=eval limit_csv.mdk
rows: 24000
$ N=25000 medaka run limit_csv.mdk
rows: 25000
$ N=25000 medaka run --engine=eval limit_csv.mdk
…: runtime error [E-STACK-OVERFLOW]: recursion too deep: evaluator call depth exceeded 25000; try `medaka run --engine=vm` or build a native binary with `medaka build`
```

### Floats in JSON

`json.pretty` and `json.render` write a float with `floatToString`, which
switches to an exponent from 1e12, while Python's `json.dumps` writes digits until
1e16. A script that writes large floats into JSON for another program to read should
check that the program accepts both spellings.

```medaka
import json.{Json(..), pretty}

main =
  each
    (x => println (pretty 2 (JFloat x)))
    [100000000000.0, 1e+12, 1.5e+14, 1e+15, 1e+16]
```

Medaka prints:

```medaka-expect
100000000000.0
1e+12
1.5e+14
1e+15
1e+16
```

Python's `json.dumps` of the same numbers prints:

```
100000000000.0
1000000000000.0
150000000000000.0
1000000000000000.0
1e+16
```

### Diffs that differ from GNU `diff`

`diff.unified` finds a shortest edit script, and where several shortest scripts
exist it may choose a different one from GNU `diff -u`. Both are correct; a golden
file compared byte for byte with `diff -u` output can differ. For these inputs:

```medaka
import diff.{unified}

main = print (unified 3 ("A", "b\na\na\na\na\n") ("B", "a\na\nb\n"))
```

Medaka prints:

```medaka-expect
--- A
+++ B
@@ -1,5 +1,3 @@
-b
 a
 a
-a
-a
+b
```

GNU `diff -U3 --label A --label B` prints:

```
--- A
+++ B
@@ -1,5 +1,3 @@
-b
-a
-a
 a
 a
+b
```

## Python and shell idioms in Medaka

The thirty idioms below are the ones Python and shell scripts reach for most. The
table is sorted by the middle column, which counts the scripts each idiom appeared in.
The last two rows, for links and file times, were added after the count and show a
dash. A file's modification time, as `fs.stat` and `statFile` answer it, is in seconds
since the Unix epoch with the fraction the file system keeps, and `setModifiedTime`
takes the same.
Where Python and shell spell the same thing differently, both are given. Each cell on
the right is a line from a program that runs in the test suite, with the first set of
definitions below in force. The cells that use `sh` or `runCommand` come from a second
program, whose definitions follow the first and which runs under this policy:

```toml
[agent.capabilities]
Stdout = true
Exec = ["echo", "sh"]
FileRead = true
FileWrite = true
```

```medaka-nocheck: setup only; the table that follows holds the cells that complete this program
import diff.{unified}
import fs.{copyFile, makeDirAll, readLines}
import env
import json.{atPath, parse}
import list.{last, reverse, sort, sortOn, take}
import map.{countOn, entries}
import path.{basename}
import regex as R
import string.{contains, lines, replaceAll, split, trim}
import float.{toFixed, toSignificant}

matchText : R.Match -> String
matchText m = m.text

main =
  let digits = R.compileOrPanic r"\d+"
  let doc = resultOrPanic "json" (parse "{\"a\": {\"b\": 1}}")
  let text = "alpha beta\nbeta gamma\ngamma\n"
  let s = "  banana split  "
  resultOrPanic "setup" (writeFile "notes.txt" text)
  -- cells
```

```medaka-nocheck: setup only; the table that follows holds the cells that complete this program
import fs.{makeDirAll}
import string.{trim}

main =
  let sh script = runCommand "sh" ["-c", script]
  let stdout (_, out, _) = out
  let merged (_, out, err) = out ++ err
  resultOrPanic "setup" (makeDirAll "src")
  resultOrPanic "setup" (writeFile "src/a.mdk" "")
  resultOrPanic "setup" (writeFile "src/b.mdk" "")
  -- cells
```

| Python or shell | scripts | Medaka |
|---|---:|---|
| `os.environ.get("K", "d")`, `${K:-d}` | 7,176 | `println (Env.getOr "NO_SUCH_VARIABLE" "default")` |
| `print(f"total: {1 + 2}")`, `echo "total: $((1 + 2))"` | 6,557 | `println "total: \{1 + 2}"` |
| `open(p, "w").write(t)`, `echo t > p` | 6,176 | `resultOrPanic "write" (writeFile "out.txt" "hello\n")` |
| `s.replace("a", "o")` | 6,165 | `println (replaceAll "a" "o" s)` |
| `s.strip()` | 6,165 | `println (debug (trim s))` |
| `s.split(",")` | 6,165 | `println (debug (split "," "a,b,c"))` |
| `open(p).read()`, `cat p` | 6,105 | `println (debug (readFile "out.txt"))` |
| `a \| b` | 5,872 | `println (debug ([3, 1, 2] \|> sort \|> reverse))` |
| `cmd 2>&1`, `subprocess.run(..., stderr=STDOUT)` | 4,974 | `println (debug (map merged (sh "echo out; echo err >&2")))` |
| `cd d && cmd` | 4,315 | `println (debug (map stdout (sh "cd src && ls")))` |
| `$?`, `proc.returncode` | 4,292 | `println (debug (sh "echo out; echo err >&2; exit 2"))` |
| `for x in xs:` | 3,749 | `each println ["a", "b"]` |
| `$(cmd)`, `subprocess.check_output` | 3,079 | `println (debug (map (trim << stdout) (runCommand "echo" ["hi"])))` |
| `grep beta file` | 2,651 | `each println (filter (contains "beta") (lines text))` |
| `tail -n 1 file` | 2,179 | `println (debug (map last (readLines "notes.txt")))` |
| `head -n 2 file` | 1,807 | `println (debug (take 2 (lines text)))` |
| `mkdir -p a/b/c`, `os.makedirs(p, exist_ok=True)` | 1,555 | `resultOrPanic "mkdir" (makeDirAll "a/b/c")` |
| `sys.argv[1:]`, `"$@"` | 1,328 | `println (debug (args ()))` |
| `sed 's/b+/B/g'`, `re.sub(r"b+", "B", s)` | 1,255 | `println (R.replaceAll (R.compileOrPanic r"b+") "B" "abba")` |
| `[x * x for x in xs if x % 2 == 0]` | 1,253 | `println (debug (map (x => x * x) (filter isEven [1, 2, 3, 4])))` |
| `rm f`, `os.remove(f)` | 1,249 | `resultOrPanic "rm" (removeFile "out.txt")` |
| `re.findall(r"\d+", s)` | 1,051 | `println (debug (map matchText (R.findAll digits "a1b22")))` |
| `printf "%.2f"`, `f"{x:.2f}"` | 882 | `println (toFixed 2 3.14159)` |
| `'%.6g' % x`, `f"{x:.6g}"` | – | `println (toSignificant 6 3.14159265)` |
| `sorted(xs, key=len)` | 789 | `println (debug (sortOn stringLength ["ccc", "a", "bb"]))` |
| `wc -l file` | 777 | `println (debug (map length (readLines "notes.txt")))` |
| `cp a b`, `shutil.copy(a, b)` | 712 | `resultOrPanic "cp" (copyFile "notes.txt" "copy.txt")` |
| `json.loads(s)["a"]["b"]` | 679 | `println (debug (atPath ["a", "b"] doc))` |
| `basename p`, `os.path.basename(p)` | 552 | `println (basename "src/lib/main.mdk")` |
| `sort \| uniq -c`, `Counter(xs)` | 507 | `println (debug (entries (countOn (x => x) ["a", "b", "a"])))` |
| `diff -u a b`, `difflib.unified_diff` | 336 | `print (unified 1 ("old", "a\nb\n") ("new", "a\nB\n"))` |
| `os.symlink(t, p)`, `ln -s t p` | – | `resultOrPanic "ln" (createSymlink "notes.txt" "latest.txt")` |
| `os.utime(p, (t, t))`, `touch -d @t p` | – | `resultOrPanic "touch" (setModifiedTime "notes.txt" 1700000000.5)` |

Where a count is shared (the three string idioms), the three were counted together.
A cell that prints nothing, such as the `makeDirAll` one, is a statement whose effect is the point.
