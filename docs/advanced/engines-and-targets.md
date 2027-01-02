# Engines and Targets

A Medaka program can be run three ways. `medaka run` interprets it, `medaka build`
compiles it to a native executable, and the WebAssembly backend compiles it for a
JavaScript host, which is how the [playground](https://medaka-lang.dev) runs
programs in a browser. The guide treats these as interchangeable, and for most
programs they are. This chapter is about where they differ: speed and recursion
depth, which built-in operations each one provides, and how to ask the compiler
whether a program fits the place you mean to run it.

All three share one front end. Parsing, name resolution, type checking and effect
checking are the same code whichever way the program is then run, so a program
that `medaka check` accepts is accepted everywhere. What differs is what happens
after the check.

## `run` and `build`

`medaka run` executes bytecode and can call compiled library code. `medaka build`
spends a few seconds compiling, and the result runs at native speed. For a script
that finishes in a moment the interpreter is the better choice, and for anything
that computes it is not.

The bytecode VM reuses its frame for tail calls. The optional tree evaluator
(`--engine=eval`) gives each call a frame and stops at depth 25,000. Native
code turns a tail call into a jump. This program shows both kinds of recursion:

```medaka
count : Int -> Int
count 0 = 0
count n = 1 + count (n - 1)

loop : Int -> Int -> Int
loop acc 0 = acc
loop acc n = loop (acc + 1) (n - 1)

main =
  println (count 20000)
  println (loop 0 20000)
  println (loop 0 30000)
```

`count` is not tail-recursive: it still has an addition to do after each call
returns. `loop` is, because its recursive call is the whole result. The tree
evaluator reaches its depth limit on the last line.

```
$ medaka run --engine=eval deep.mdk
20000
20000
deep.mdk:7:25: runtime error [E-STACK-OVERFLOW]: recursion too deep: evaluator call depth exceeded 25000; try `medaka run --engine=vm` or build a native binary with `medaka build`
```

Both the default VM and the native build complete the same program.

```
$ medaka run deep.mdk
20000
20000
30000
$ medaka build deep.mdk -o deep
built deep.mdk -> deep
$ ./deep
20000
20000
30000
```

A compiled `loop` runs in constant stack space however large `n` is. A compiled
`count` still uses a frame per call, and a native stack is far deeper than the
tree evaluator's limit. In the native build, `count 1000000` returns, and
`count 100000000` ends with `runtime error [E-STACK-OVERFLOW]: stack overflow
(recursion too deep)`. For a loop over a large input, write it tail-recursively
or use a fold, and build it.

The VM allows 4 million calls to be waiting at once, and then stops with the same
error code. Fewer fit when each level of a recursion passes through a library
function that calls you back, as in this one:

```medaka
nested : Int -> Int
nested 0 = 0
nested n = fold (total m => total + nested m) 1 [n - 1]

main = println (nested 250000)
```

Under `medaka run`, about 300,000 such levels fit. A native build of `nested` goes
past 4 million.

This is also why some standard library functions that are fine when compiled
overflow under `--engine=eval` on a large input. The guide's
[scripts chapter](../guide/11-writing-scripts.md#limits-of-medaka-run) has
measured limits for the common ones.

## Not every engine provides every primitive

The built-in operations, the externs listed on the
[`runtime` page](../stdlib/runtime.md), are implemented once per engine, and not
every engine implements all of them. The type checker does not know which engine
you will use, so this is checked separately, before the program starts.

The clearest case is running a subprocess. `runCommand` is implemented natively
and by the VM, and `medaka run` starts a subprocess only when a policy says it may:

```medaka
main = match runCommand "/bin/echo" ["hi"]
  Ok (_, out, _) => print out
  Err e => println e
```

```
$ medaka run echo.mdk
error: echo.mdk:1:0: the built-in `runCommand` is reached via `main → runCommand`, and `medaka run` refuses it on purpose (a subprocess is started only under a policy that grants `Exec`) [T-TARGET-NOT-PROVIDED]
  |
1 | main = match runCommand "/bin/echo" ["hi"]
  | ^
  help: run it under a policy that grants it, `medaka run --policy <file> echo.mdk`, or build it with `medaka build echo.mdk -o <bin>`, then run `<bin>`
```

The refusal comes before anything runs, and it names the chain of calls from
`main` that reaches the primitive, so a `runCommand` buried in a library function
is reported the same way. Built, the program prints `hi`.

### Running under a policy

A policy is a TOML file that lists the effects a run may perform, in the notation
[`medaka manifest`](effects-3-labels.md#the-manifest) prints, under a heading of
its own. The manifest's `[package.capabilities]` states what a program needs; a
policy's `[agent.capabilities]` states what a run is granted:

```toml
[agent.capabilities]
Stdout = true
Exec = ["/bin/echo"]
```

```
$ medaka run --policy policy.toml echo.mdk
hi
```

A label granted `true` is granted whole. A string or an array of strings grants
those values of the label's parameter, and a label with several parameters takes a
table, `[agent.capabilities.Net]`, with one key for each, or an array of such tables,
one for each combination it grants. A label the file does not
name is not granted. The file may hold other tables, so the policy can live in a
project's `medaka.toml`.

A key names a label alone, and then it grants the label of that name in every
module, or puts the module in front: `"store.Audit" = true` grants the `Audit` that
the module `store` declares. Where the policy has both keys, the longer one decides
for its module and the bare one for the rest. `medaka manifest` writes the longer key
when a program performs two labels of one name.

The module is written as an `import` in the project writes it: `tools.store` for
`tools/store.mdk`, `dep.store` for the module `store` of the dependency `dep`, and
`fs` for the project's own `fs.mdk`, though the stdlib has an `fs` too. For a file
whose spelling could name another module, such as `my.store.mdk`, the key holds the
file's path in the project: `"./my.store.mdk.Audit"`. `medaka test --policy` uses the
name of the test file.

If a key names a module that does not declare the label, and the program performs a
label of that name which only the bare key covers, the run is refused: the policy does
not say which of the two it means. That holds for the language's own labels too, which
no module declares: `"store.FileRead"` beside `FileRead` is refused.

The flag goes before the program's file. Everything after the file is the
program's own arguments, so `medaka run echo.mdk --policy policy.toml` is a run
of `echo.mdk` under no policy with the two words as its arguments. `medaka run`
says so in a note, and refuses this program as it refuses it with no flag.

A run under `--policy` does not read `allow-internal` from the program's own
`medaka.toml`: a program that names an internal primitive is refused, unless the
host passes `--allow-internal` itself.

`medaka run --policy` compares the file with the row of `main` before the program
starts, the comparison `--target` makes with a profile's grants. A program that
performs anything the policy leaves out does not run, and the message names the
effect and the calls that reach it:

```
$ medaka run --policy git.toml echo.mdk
error: echo.mdk:1:0: `main` performs <Exec "/bin/echo">, which the policy `git.toml` does not grant; the policy grants Exec "git" [T-RUN-POLICY]
  |
1 | main = match runCommand "/bin/echo" ["hi"]
  | ^
  help: grant it under `[agent.capabilities]` with `Exec = "/bin/echo"`; `Exec` takes a list, so keep the values it has
```

The help line is the line `medaka manifest` prints for the refused effect.

The file paths a policy grants also hold while the program runs. `FileRead =
"notes/*"` admits a program whose row names `notes/link/*`, and each file that
program reaches must still lie inside `notes/` as a file, so a read through
a link that leads out of `notes/` is refused with `ENOTCAPABLE`. The programs
a policy grants hold the same way, by the file that would run. `Exec = "git"` is
the `git` that `PATH` gives when the run starts, and `Exec = "./git"` is the file
in the working directory.

An effect whose parameter is computed while the program runs has no value to
compare, so `runCommand name []` needs `Exec = true`. `medaka repl` takes no policy
and starts no subprocess.

The [engines table](../stdlib/ENGINES.md) is the full account. It has a row for
each extern that does not behave the same everywhere and a column for each way of
running a program. A cell is one of four words:

- `real`: the operation does what its documentation says.
- `canned`: the name is bound, but the effect is not performed. The call returns
  a fixed value, does nothing, or writes to a buffer.
- `refused`: the name is not bound, and a program that reaches it is rejected or
  stopped.
- `policy`: the operation is performed only by `medaka run --policy <file>`, when
  the policy grants it. `medaka run` without a policy and `medaka repl` refuse it.

Read **run (vm)** for bare `medaka run` and for plain `medaka repl`, and
**run (eval)** for `medaka run --engine=eval`. The column
**test --engines eval, repl --engine eval** is the stricter interpreter that
`medaka repl --engine eval` and `medaka test --engines eval` use. In that column
the file and environment primitives are `refused`, printing is `canned` because the output is captured,
and `sleepMs` returns at once, so that an example cannot depend on the machine it
runs on. Plain `medaka test` compiles the file and runs it natively, which is the
**native** column; `medaka test --engines wasm` is the **wasm** column.

## Target profiles

An engine says how a program runs. A *target profile* says where: which host the
program is for, and which effect labels that host grants. The profiles are:

| Profile | Runs as | Grants |
|---|---|---|
| `llvm/native-posix` | a native executable | every label, and `FFI` |
| `eval/run` | `medaka run` | every label except `FFI` |
| `wasmgc/node` | WebAssembly under Node.js | `Stdout`, `Stderr`, `Stdin`, `Clock`, `Env`, `Rand`, `FileRead`, `FileWrite`, `FileLink`, `FFI` |
| `wasmgc/browser-worker` | WebAssembly in a browser worker | `Stdout`, `Stderr`, `Clock`, `Rand`, `FileRead`, `FileWrite`, `FileLink`, `FFI` |
| `wasmgc/edge` | WebAssembly on an edge runtime | `Stdout`, `Stderr`, `Clock`, `Rand`, `Net`, `FFI` |

`native` is accepted as a short name for `llvm/native-posix`, and `wasm` for
`wasmgc/node`. The browser profile's files live in an in-memory file system, and
the edge profile's `Net` is an HTTP `fetch`, not a socket. Raw sockets exist only
natively, and subprocesses natively and under `medaka run --policy`.

Because a program's effects are in its type, whether it fits a profile is a
question the compiler can answer without running anything. `--target` on
`medaka check` asks it:

```
$ medaka check --target wasmgc/node echo.mdk
error: echo.mdk:1:0: `main` performs <Exec "/bin/echo">, and the target `wasmgc/node` does not grant Exec [T-TARGET-CAPABILITY]
  |
1 | main = match runCommand "/bin/echo" ["hi"]
  | ^
```

The check compares the row of `main` with the profile's grants. It is the same
row [`medaka manifest`](effects-3-labels.md#the-manifest) prints, so everything
the effects topic says about that row applies: it is inferred, it covers every
function `main` can reach, and a dependency that starts using the network changes
the answer.

Two built-ins need more than a label: `args` and `exit` want a process, with a
command line and an exit status. A program under `wasmgc/browser-worker`,
`wasmgc/edge` or `wasmgc/wasi-p2` has neither, so one that reaches them is refused:

```
$ medaka check --target wasmgc/edge stop.mdk
error: stop.mdk:1:0: the built-in `exit` is reached via `main → exit`, and the target `wasmgc/edge` does not provide it (PERMANENT: a program has no command line and no exit status on this host): the target cannot provide it, by design; choose a target that provides it [T-TARGET-NOT-PROVIDED]
  |
1 | main = exit 0
  | ^
```

Here is a program that reads a file and an environment variable:

```medaka
main =
  match readFile "notes.txt"
    Ok text => print text
    Err e => println "cannot read: \{e}"
  println (optionOr "unset" (getEnv "HOME"))
```

`medaka check` prints its row as
`main : <Env {"HOME"}, FileRead "notes.txt", Stdout> Unit`, and each profile
answers from that:

```
$ medaka check --target wasmgc/browser-worker config.mdk
error: config.mdk:1:0: `main` performs <Env {"HOME"}>, and the target `wasmgc/browser-worker` does not grant Env [T-TARGET-CAPABILITY]
  |
1 | main =
  | ^
$ medaka check --target wasmgc/edge config.mdk
error: config.mdk:1:0: `main` performs <Env {"HOME"}, FileRead "notes.txt">, and the target `wasmgc/edge` does not grant Env, FileRead [T-TARGET-CAPABILITY]
  |
1 | main =
  | ^
```

Under `wasmgc/node` the same program is accepted.

A project that is always built for one profile can say so in `medaka.toml`, and
`check`, `run` and `build` then apply it without the flag:

```toml
[package]
name = "worker"
version = "0.1.0"
entry = "main.mdk"

[target]
profile = "wasmgc/edge"
```

Selecting a profile also narrows the `IO` label. With no profile, `<IO>` stands
for all twelve host labels. Under a profile it stands for the labels that profile
grants, so an `<IO>` function that runs a command is refused under `wasmgc/node`
at the call to `runCommand`.
[What the Row Says](effects-1-rows.md#the-built-in-labels) has the details.

## Building for WebAssembly

`medaka build --target` takes the same profile names, and the profile's backend
decides what is produced: an executable for `llvm/native-posix`, a `.wasm` module
with a loader for the `wasmgc` profiles. The program is checked against the
profile first, so a build never produces a module its host would refuse.

The WebAssembly backend is not part of the default build of the compiler yet. A
`medaka` built from source with `make medaka` checks against any profile, but
building for one of the `wasmgc` profiles also needs the backend's emitter, which
is built separately from the source tree:

```
$ medaka build --target wasm echo.mdk
error: --target wasm needs a wasm emitter; build one with `sh test/wasm/build_wasm_oracle.sh` and set MEDAKA_WASM_EMITTER to the path of test/bin/wasm_emit_modules_main
```

[`docs/ops/EDGE-DEPLOY.md`](../ops/EDGE-DEPLOY.md) walks through building the
emitter and deploying a module to an edge runtime. The playground is the same
backend with the `wasmgc/browser-worker` profile, compiled ahead of time and
served as a static page.

## Choosing

| You want to | Use |
|---|---|
| try something, or run a short script | `medaka run` |
| run tests | `medaka test`, which compiles natively |
| process a large input, or recurse deeply | `medaka build` |
| start a subprocess, open a socket, call C | `medaka build` |
| know whether a program can run in a browser or on an edge host | `medaka check --target <profile>` |
| find out why an operation behaves differently under one engine | the [engines table](../stdlib/ENGINES.md) |
