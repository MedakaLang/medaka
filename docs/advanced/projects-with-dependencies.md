# Projects with Dependencies

[Chapter 9 of the guide](../guide/09-modules-and-projects.md) covered one project:
a directory with a `medaka.toml`, whose `.mdk` files are its modules. It
mentioned that a project can depend on another and stopped there. This chapter
builds a small library and an application that uses it, and looks at what the
boundary between two projects enforces and what it leaves to convention.

## A library

A library is a project like any other. Nothing in `medaka.toml` marks it as one.
What makes it a library is that its modules are written to be imported: they
export a deliberate set of names and keep the rest private.

Here is a library for amounts of money, in a directory named `money`:

```
money/
├── medaka.toml
├── amount.mdk
├── amount_test.mdk
└── rounding.mdk
```

```toml
[package]
name = "money"
version = "0.1.0"
entry = "amount.mdk"
```

`amount.mdk` holds the type and its operations:

```medaka-nocheck: one module of a multi-project example; it imports a sibling module the single-file checker cannot see
import rounding.{roundCents}

export data Money = Money Int

export
fromCents : Int -> Money
fromCents n = Money n

export
fromFloat : Float -> Money
fromFloat x = Money (roundCents x)

export
cents : Money -> Int
cents (Money n) = n

export
combine : Money -> Money -> Money
combine (Money a) (Money b) = Money (a + b)

export impl Display Money where
  display (Money n) = "$\{n / 100}.\{pad (n % 100)}"

pad : Int -> String
pad n = if n < 10 then "0\{n}" else "\{n}"
```

`rounding.mdk` holds a helper:

```medaka
import math.{roundInt}

export
roundCents : Float -> Int
roundCents x = roundInt (x * 100.0)
```

Three decisions in `amount.mdk` are what make it a usable library.

- **`Money` is exported abstractly.** `export data`, without `public`, exports
  the type and keeps its constructor. Code outside the module can hold a `Money`
  and pass it around, and can only make one through `fromCents` or `fromFloat`.
  The library is free to change the representation later.
- **The `Display` implementation lives with the type.** It has to: an `impl` goes
  in the module of its interface or of its type, as
  [the interfaces topic](interfaces-1-selection.md#where-an-impl-may-live)
  explains. Anyone who imports `Money` gets the implementation with it.
- **`pad` is private.** It has no `export`, so it does not exist outside the
  module.

The library tests itself with a test sibling, which can see the constructor and
`pad`:

```medaka-nocheck: a test sibling of the module above, run with medaka test
import amount.{Money(..), combine, pad}
import test.{expectEqual}

test "pad keeps two digits" = expectEqual "05" (pad 5)

test "combine sums the cents" = match combine (Money 150) (Money 275)
  Money n => expectEqual 425 n
```

```
$ cd money
$ medaka test
medaka test: no target given; testing the project at /home/ada/money
running doctests in /home/ada/money/amount.mdk
  (no doctests found)
running doctests in /home/ada/money/amount_test.mdk
  (no doctests found)
  running /home/ada/money/amount_test.mdk:4: pad keeps two digits [native]
  ok   /home/ada/money/amount_test.mdk:4: pad keeps two digits [native]
  running /home/ada/money/amount_test.mdk:6: combine sums the cents [native]
  ok   /home/ada/money/amount_test.mdk:6: combine sums the cents [native]

/home/ada/money/amount_test.mdk: 2/2 passed
running doctests in /home/ada/money/rounding.mdk
  (no doctests found)
```

## An application that depends on it

The application is a second project, beside the first:

```
expenses/
├── medaka.toml
├── ledger.mdk
└── main.mdk
```

Its `medaka.toml` declares the dependency:

```toml
[package]
name = "expenses"
version = "0.1.0"
entry = "main.mdk"

[dependencies]
money = "../money"
```

Each line under `[dependencies]` is a name and a path. The path is the
dependency's project directory, relative to this project's root. The name is
yours to choose, and it becomes the first segment of every import from that
project.

So the module `amount` of the dependency named `money` is imported as
`money.amount`:

```medaka-nocheck: one module of a multi-project example; it imports from a dependency the single-file checker cannot see
import money.amount.{Money, combine, fromFloat}
import money.amount as A
import ledger.{total}

main =
  let coffee = fromFloat 4.5
  let rent = A.fromCents 120000
  println coffee
  println (combine coffee rent)
  println (total [coffee, coffee, rent])
```

`ledger.mdk` is a module of the application, imported by its plain name, and it
uses the library too:

```medaka-nocheck: one module of a multi-project example; it imports from a dependency the single-file checker cannot see
import money.amount.{Money, combine, fromCents}

export
total : List Money -> Money
total xs = fold combine (fromCents 0) xs
```

```
$ cd expenses
$ medaka run main.mdk
$4.50
$1204.50
$1209.00
```

Every import form from the guide works through the prefix: selective imports, a
module alias, `(..)` on a type that exports its constructors. `medaka` finds the
project by walking up from the file it is given, so the command can be run from
any directory, and `medaka build` compiles the application and the modules it
uses from the library into one executable.

Inside the library nothing changed. `amount.mdk` still says `import rounding`,
with no prefix. A project's own modules are always imported by their plain
names, and the prefix is only how a *dependent* project refers to them.

## What the boundary enforces

Everything the library kept private stays private from the application.

The constructor of an abstractly exported type cannot be imported:

```
error: main.mdk:1:21: `Money` exports no constructors from module `money.amount`, which exports it abstractly; remove `(..)` or declare `Money` a `public export data` in `money.amount`
  |
1 | import money.amount.{Money(..)}
  |                      ^
```

An implementation for the library's type cannot be added from outside. `Money`
has no `Debug` implementation, and the application cannot supply one, because it
declares neither `Debug` nor `Money`:

```
error: main.mdk:3:5: impl of `Debug` for `Money` is an orphan: this module declares neither the interface nor a type in the head. Declare it in the module of `Debug` or of one of the head's types (`core`, `money.amount`), or wrap the type in a local `data`
  |
3 | impl Debug Money where
  |      ^
```

The application's choices are the ones the message lists. It can ask the
library's author to add the implementation, or wrap `Money` in a `newtype` of its
own and implement `Debug` for that.

A dependency's modules are reachable only through the name it was declared
under. `import amount` in the application is an unknown module, even though
`money/amount.mdk` is on disk, and a project cannot reach a library it has not
listed in its own `medaka.toml`.

The test privilege does not cross either. A test sibling sees the private names
of the module beside it and of no other, so the application's tests work with
the library through its exports, like the rest of the application.

## What it does not

The unit of privacy is the module, not the project. `rounding.mdk` exports
`roundCents` because `amount.mdk`, a different module, needs it. That makes it
importable by anyone:

```medaka-nocheck: one module of a multi-project example; it imports from a dependency the single-file checker cannot see
import money.rounding.{roundCents}

main = println (roundCents 4.5)
```

There is no way to mark a name as visible within its project and hidden outside
it. A library with helpers shared between its modules has two ways to manage
that, and both are conventions.

The first is to keep such helpers in the module that uses them whenever that is
practical, where they need no `export`.

The second is a module that states the library's public surface. `export import`
re-exports names under the module that imports them:

```medaka-nocheck: one module of a multi-project example; it imports a sibling module the single-file checker cannot see
export import amount.{Money, cents, combine, fromCents, fromFloat}
```

Saved as `money/api.mdk`, this gives applications one module to import from,
`money.api`, and gives the library's author one file that says what is
supported. Modules not re-exported there can still be imported, but doing so is
visibly reaching past the front door.

## Names and roots

Two rules keep a dependency's name meaning one thing. Both are checked before the
program runs, on `check`, `run` and `build` alike, and the complete list of what a
manifest may hold is in the [manifest schema](../spec/MANIFEST.md).

**A dependency's name must not be the name of something an import could already
mean.** The key under `[dependencies]` is the first segment of every import from
that project, so it may not be a module or directory of the standard library, of
the project that declares it, or of the project the build starts from. A project that keeps its own copy of a list
library might write:

```toml
[package]
name = "app"
version = "0.1.0"

[dependencies]
list = "../mylist"
```

and is refused, at the manifest line:

```
app/medaka.toml:6: dependency `list` has the name of a module `list` of the stdlib, so `import list.x` could mean either. Rename the key: the key is the name imports use (`mylib = "../mylist"`).
```

Under another key, `mylist = "../mylist"`, the same project runs, and
`import mylist.extra` reads the library's `extra` module.

**One name means one directory in a build.** If `alpha` and `beta` each depend on a
`gamma`, and the two `gamma` lines point at different directories, an application
that uses both would have two copies of every type `gamma` defines. That is refused:

```
dependency `gamma` names two directories: `app/../alpha/../gamma1` (required by `alpha` at app/../alpha/medaka.toml:6) and `app/../beta/../gamma2` (required by `beta` at app/../beta/medaka.toml:6). One name means one directory per build: declare `gamma` in the root manifest app/medaka.toml to choose.
```

The remedy the message names is for the application to declare `gamma` itself,
under `[dependencies]` in its own `medaka.toml`. Its directory then holds for every
project in the build, and `alpha` and `beta` both use it.

## Dependencies are paths

A dependency is a directory on disk. There is no registry, no version
resolution, and no download step, and the `version` field in `medaka.toml` is
not consulted when a dependency is resolved. A project that uses a library from
elsewhere keeps a copy of it, or a checkout, at the path it names.

In return, the build is simple to reason about. The source that is compiled is
the source at that path, and a change to the library is picked up by the next
`check`, `run` or `build` of the application.

`medaka test` in the application runs the application's tests. It does not run
the library's, which are run from the library's own directory. A repository that
holds several projects runs `medaka test` in each.
