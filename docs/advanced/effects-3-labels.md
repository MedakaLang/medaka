# Effects III: Labels, Manifests, and the Host

The built-in labels describe what the runtime can do. A program can also declare
labels of its own, and the reason to do so is the subject of this chapter: a row is
not only a check inside the program but a *manifest* that whoever runs the program
can read before deciding what to grant it.

## Declaring a label

A label is declared at top level with `effect`, and used in rows like any built-in:

```medaka
effect Audit

audit : String -> <Audit> Unit
audit _ = ()

transfer : Int -> <Audit, Stdout> Unit
transfer amount =
  audit "transfer \{amount}"
  putStrLn "moved \{amount}"

main = transfer 10
```

```medaka-expect
moved 10
```

Look at `audit`. Its body is `()`, which performs nothing, yet its signature says
`<Audit>`. That is allowed, since a body may perform less than its signature
claims, and it is how a label enters a program: a signature *requires* the label,
and from then on every caller is charged with it. `check` prints
`main : <Audit, Stdout> Unit`.

In a real system the function behind a label is usually a host import, an `extern`
the platform provides (`extern kvGet : String -> <FFI "c", KV> String`, with the
`FFI` every foreign declaration must carry, see below), and the label is the
platform's name for that capability. But nothing about a label depends on
that. `Audit` above is pure Medaka, and it still tracks: a function that calls
`audit` without declaring `Audit` is refused,

```
error: labels.mdk:8:8: performs <Audit> where only <Stdout> is allowed [T-EFFECT-LEAK]
  |
8 |   audit "transfer \{amount}"
  |         ^
  help: `transfer`'s signature declares <Stdout>, and a signature names every effect its body performs; `Audit` comes from `audit`
```

and so is a row that mentions a label nobody declared:

```
error: labels.mdk:1:19: unknown effect `Audit` [R-UNKNOWN-EFFECT]
  |
1 | audit : String -> <Audit> Unit
  |                    ^
```

`IO` does not cover a label you declare. It is a join of built-in host labels (all
twelve, unless a target narrows it) and nothing else, so a function that calls `audit` under an `<IO>` bound is
refused the same way:

```
error: labels.mdk:8:8: performs <Audit> where only <IO> is allowed [T-EFFECT-LEAK]
  |
8 |   audit "x"
  |         ^
```

This is deliberate. `<IO>` means "may touch the host"; a label you declare means
something the host does not know about until you tell it.

## Labels across modules

A label is exported with `export effect`, and importing anything from the module
brings the label into scope:

```medaka-project
-- file: audit.mdk
export effect Audit

export
audit : String -> <Audit, Stdout> Unit
audit msg = putStrLn "audit: \{msg}"

-- file: main.mdk
import audit.{audit}

transfer : Int -> <Audit, Stdout> Unit
transfer amount =
  audit "transfer \{amount}"
  putStrLn "moved \{amount}"

main = transfer 10
```

```medaka-expect
audit: transfer 10
moved 10
```

A label's identity is its declaring module plus its name, so two modules that each
declare an `Audit` have declared two different labels. Import both and a row that
says `<Audit>` is refused rather than guessed at:

```
error: labels.mdk:4:18: ambiguous effect label: `Audit` is declared by both `a` and `b`, and both are in scope; name the one you mean in one import, `import a.{Audit}` or `import b.{Audit}`, and in no other [R-AMBIGUOUS-EFFECT]
  |
4 | both : String -> <Audit> Unit
  |                   ^
```

## The manifest

Because a row is inferred for every binding and checked against every signature,
the row of a program's entry point is a verified statement of everything the
program can do. `medaka manifest` prints it as TOML:

```
$ medaka manifest labels.mdk
[package.capabilities]
Audit = true
Stdout = true
```

The block is one entry per label in `main`'s row. A label with no parameter
renders as `true`; [chapter 4](effects-4-authority.md) shows what a parameterized
one renders as. `--fn name` picks a different entry point:

```
$ medaka manifest labels.mdk --fn transfer
[package.capabilities]
Audit = true
Stdout = true
```

The manifest of `main` is the manifest of running the program. A `main` whose
value is not `Unit` is printed when the program runs, so `main = 6 * 7` has
`Stdout = true` in its manifest although nothing in it calls `println`.

A label a program declares under the name of one the host grants, such as its
own `effect FileWrite`, is written in the manifest of `main` with its module in
front: `"labels.FileWrite" = true`. A bare `FileWrite` line is the host's
grant, and a policy copied from the manifest would give the run the host's.

The manifest goes to standard output and nothing else does. Where a line of it
grants more than it appears to, `medaka manifest` says so on standard error, in
lines that begin `note:`. A program that starts another has one:

```
$ medaka manifest fetch.mdk
[package.capabilities]
Exec = "git"
Stdout = true
note: `Exec` hands this manifest on: a program it starts is not checked, and the kernel holds it to the files and the network of this manifest only in a built binary or a run under a policy, on Linux; anywhere else a started program is held by nothing
```

A note refuses nothing and does not change the exit status.
[Chapter VIII](effects-8-threat-model.md#what-the-manifest-says-of-itself)
lists the notes.

The point of the manifest is that the author did not write it. It is the join of
the rows of every primitive the entry can reach, and the escape check has already
refused every attempt to hide a label. Adding a dependency that quietly opens a
network connection changes the manifest, and a manifest checked into a repository
would show the change in review. What it can still get wrong is a *parameter*:
[chapter 4](effects-4-authority.md) lists the places where a bound is
narrower than what the program reaches, and
[the threat model](effects-8-threat-model.md) the ones that are still open.

## Checking a policy

`medaka check-policy` takes the other side: a list of what the host is willing to
grant, and a verdict. Its shape comes from a plugin scenario, where a host loads a
module and calls a function named `transform` on each request:

```medaka
effect Audit

audit : String -> <Audit> Unit
audit _ = ()

transform : String -> <Audit, Stdout> String
transform request =
  audit "request \{request}"
  putStrLn "handling \{request}"
  "ok"
```

```
$ medaka check-policy plugin.mdk --fn transform --allow Stdout
rejected. transform requires <Audit, Stdout>. Not permitted by policy {Stdout}
   reached via: transform → audit
```

The verdict names the label that is not allowed and the call chain that reaches
it, through whichever of the program's modules the calls pass. Exit code 1. Widen the policy and the module is accepted, and the tool then
runs the plugin once on a sample request to show it working:

```
$ medaka check-policy plugin.mdk --fn transform --allow Audit,Stdout
accepted. transform requires only <Audit, Stdout>
handling X-Forwarded-For: 192.168.1.1
   transform "X-Forwarded-For: 192.168.1.1" = ok
```

The verdict is about the row, and it prints before the sample runs. A sample that
fails changes neither the verdict nor the exit code; one line after the verdict
gives the error:

```
accepted. transform requires only pure
   the sample run of 'transform' on "X-Forwarded-For: 192.168.1.1" failed: plugin.mdk:2:15: runtime error [E-PANIC]: no such header
```

The sample run applies only to an entry of type `String -> String`. An accepted
entry of any other shape, such as `transfer : Int -> <Audit, Stdout> Int` or a
thunk `Unit -> Int`, gets its verdict and one line saying no sample was run,
and the exit code is still 0:

```
$ medaka check-policy plugin.mdk --fn transfer --allow Audit,Stdout
accepted. transfer requires only <Audit, Stdout>
   no sample run: 'transfer' is not a String -> String entry
```

The same holds for an entry that reaches a function the sample run does not
provide, such as a foreign function of the module's own: the line names the
function, and the exit code is 0.

`--allow` names labels, each granted whole. A grant with a value is a line of a
policy file, passed with `--policy`, as
[chapter 4](effects-4-authority.md) shows.

Together the two commands are the whole story of "effects as capabilities". The
compiler computes what a module needs. The host decides what it is willing to
give. Neither has to trust the other's prose.

`medaka run --policy <file>` applies the same comparison to a whole program: it
reads the grants from a file and runs the program only if the row of `main` fits
them. [Engines and targets](engines-and-targets.md#running-under-a-policy) shows
the file.

## What the host charges

The manifest is the row of *invoking* the entry, which is more than the row of
forcing it. If an entry returns a function, the host may call that function, so
its latent row is charged too:

```medaka
makeLogger : String -> String -> <Stdout> Unit
makeLogger prefix = msg => putStrLn "\{prefix}: \{msg}"
```

```
$ medaka manifest closures.mdk --fn makeLogger
[package.capabilities]
Stdout = true
```

`makeLogger "app"` performs nothing, but a host holding the result can make it
print, so the manifest says `Stdout`. The rule is by position: an arrow the entry
*hands out* (its result, a field of a record it returns, an element of a list it
returns) is charged; an arrow the entry *takes* (a callback parameter) is the
host's own function and is not. The same reading applies through data the entry
returns: a type parameter the data only produces counts as handed out, one it
only consumes counts as taken, and a slot the compiler cannot classify either way
is charged as if it were both.

## `main` is the grant root

Inside the language, `main` is an ordinary binding. It may declare any row, or
none, and the escape check treats its signature like any other:

```medaka
main : <Stdout> Unit
main = putStrLn "bounded main"
```

```medaka-expect
bounded main
```

There is no rule that `main` may only use certain labels. Bounding a program is
the host's job, done by reading the manifest, and the type system's job ends at
computing it truthfully. A `main` declared `<Stdout>` may call `println`, which
is `<Stdout>` too; one declared `<Stderr>` that calls it is an error, and
not because of anything special about `main`.

## Foreign code

An `extern` you declare yourself is a call into C, and the compiler makes you say
so. The row must name `FFI`:

```
error: ffi.mdk:1:14: foreign declaration `cAbs` does not name the `FFI` effect in its result row; write `<FFI "c">` joined with whatever else the row names, such as `<FFI "c", Net "a.com/*">` [T-FFI-UNLABELLED]
  |
1 | extern cAbs : Int -> Int
  |               ^
```

The parameter names the library. The compiler checks it like any other parameter,
so a function bounded to `<FFI "c/libc">` cannot call a `<FFI "c/libm">` extern; what
it cannot check is where the call really goes, since the linker decides that:

```medaka
extern cSqrt : Float -> <FFI "c/libm"> Float

root : Float -> <FFI "c/libm"> Float
root x = cSqrt x
```

The parameter is host-qualified: `"c"` or `"c/libm"` for C, `"js"` or
`"js/fetch"` for JavaScript. A bare `<FFI>` is refused on an extern declaration row (a bound, and any row that is not an extern, is unaffected; `"c*"` is the bound spelling). A declaration that runs
on both hosts names one atom per host and says which symbol each one calls, with
an indented `bind` clause per host:

```medaka-nocheck: needs a C library and a JS bindings module, so it is quoted rather than run
extern fetchText : String -> <FFI "c/libfetch", FFI "js/fetch"> String
  bind c "fetch_text"
  bind js "fetchText"
```

`bind c` is the C symbol the native build links (the Medaka name is not the
symbol once a clause says otherwise); with no clause the declaration is bound to
`c` under its own name. Every host the row names needs a binding, and a `js`
binding is never implied.

That is one declaration run on two hosts. Built native, `fetchText` calls the C
symbol `fetch_text`; built with `--target wasmgc/node`, it calls the function named
`fetchText` in the bindings module the host was given (`node test/wasm/run.js
prog.wasm bindings.mjs`, or `createHost(profile, { bindings })` in a page). The
program is the same and prints the same bytes on both. A `js` binding the host
does not supply is a `CapabilityError` when the call happens, not when the module
loads. `test/two_host_fixtures/` is a runnable example covering every crossable
type.

`FFI` is not part of `IO`. A function declared `<IO>` cannot call a foreign
function:

```
error: ffi.mdk:4:17: performs <FFI "c"> where only <IO> is allowed [T-EFFECT-LEAK]
  |
4 | wrapped n = cAbs n
  |                  ^
```

The reason is the same as for user labels, sharpened: foreign code can do anything
at all, including things the twelve labels do not describe, so a boundary has to opt
into it by name.

The externs in the standard library's runtime catalog are the exception. They are
the effect vocabulary itself, not foreign declarations, so they carry the labels
from the table in chapter 1 with no `FFI`. Their declared rows are the trusted
base of the whole system: after checking, rows are erased, so a catalog extern
that claimed a narrower row than it performs would be a hole nothing downstream
could detect. That is also why a program cannot restate one. An `extern` you write
is a foreign function of your own, even when it is spelled like a catalog extern,
so it must name `FFI` like any other:

```
error: ffi.mdk:1:18: foreign declaration `putStrLn` does not name the `FFI` effect in its result row; write `<FFI "c">` joined with whatever else the row names, such as `<FFI "c", Net "a.com/*">` [T-FFI-UNLABELLED]
  |
1 | extern putStrLn : String -> <> Unit
  |                   ^
```

So far every label has been all-or-nothing: a program may read files or may not.
The next chapter refines that to *which* files.
