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
import float.{roundInt}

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
dependency's project directory, relative to this project's root. (A line can also name
a git repository; that is [further down](#git-dependencies).) The name is the one
the dependency's own `medaka.toml` gives its package, and it becomes the first segment
of every import from that project. A line under another name is refused. (`medaka add`,
described under git dependencies, writes the package's own name.)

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
error: main.mdk:1:21: `Money` exports no constructors from module `money.amount`, which exports it abstractly; remove `(..)` or declare `Money` a `public export data` in `money.amount` [R-NO-EXPORTED-CTORS]
  |
1 | import money.amount.{Money(..)}
  |                      ^
```

An implementation for the library's type cannot be added from outside. `Money`
has no `Debug` implementation, and the application cannot supply one, because it
declares neither `Debug` nor `Money`:

```
error: main.mdk:3:5: impl of `Debug` for `Money` is an orphan: this module declares neither the interface nor a type in the head. Declare it in the module of `Debug` or of one of the head's types (`core`, `money.amount`), or wrap the type in a local `data` [T-ORPHAN-IMPL]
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

Three rules keep a dependency's name meaning one thing. All are checked before the
program runs, on `check`, `run` and `build` alike, and the complete list of what a
manifest may hold is in the [manifest schema](../spec/MANIFEST.md).

**A dependency is declared under its package's own name.** The key under
`[dependencies]` is the `[package] name` of the manifest in the directory it names, so a
package has one name in every build. A project that writes

```toml
[package]
name = "app"
version = "0.1.0"

[dependencies]
g = "../gamma"
```

for a package that `../gamma/medaka.toml` names `gamma` is refused, at the manifest line,
with the line to write:

```
./medaka.toml:5: dependency `g` is the package `gamma` (./../gamma), and a dependency is declared under its package's own name. Write `gamma = "../gamma"`, then import it as `gamma.<module>`. [R-PACKAGE-MANIFEST]
```

A dependency is a package, so its directory holds a `medaka.toml` that names it; a directory
with none is refused at the line, and the message says what to create:

```
./medaka.toml:5: dependency `gamma` (./../gamma) has no medaka.toml, and a dependency is a package: a directory whose medaka.toml names it. Create ./../gamma/medaka.toml with `[package]` and `name = "gamma"`. [R-PACKAGE-MANIFEST]
```

The project that starts the build needs neither a manifest nor a name. A package whose name
cannot be a key, such as `my-app`, is refused with the reason and no line to write: it is
renamed in its own manifest.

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
./medaka.toml:6: dependency `list` has the name of a module `list` of the stdlib, so `import list.x` could mean either, and a package named `list` cannot be declared here. To declare it, rename the package in ./../mylist/medaka.toml and declare it under its new name. [R-PACKAGE-MANIFEST]
```

A package named `list` cannot be a dependency of this project. Named `mylist` in its own
manifest and declared as `mylist = "../mylist"`, it is, and `import mylist.extra` reads the
library's `extra` module.

**One name means one directory in a build.** If `alpha` and `beta` each depend on a
`gamma`, and the two `gamma` lines point at different directories, an application
that uses both would have two copies of every type `gamma` defines. That is refused:

```
dependency `gamma` names two directories: `app/../alpha/../gamma1` (required by `alpha` at app/../alpha/medaka.toml:6) and `app/../beta/../gamma2` (required by `beta` at app/../beta/medaka.toml:6). One name means one directory per build: declare `gamma` in the root manifest app/medaka.toml to choose. [R-PACKAGE-MANIFEST]
```

The remedy the message names is for the application to declare `gamma` itself,
under `[dependencies]` in its own `medaka.toml`. Its directory then holds for every
project in the build, and `alpha` and `beta` both use it. The rule is the same for git
dependencies: two requirements for one name at two commits are refused before anything
is fetched, and the application chooses by declaring the name.

### A package inside a project

A directory that holds a `medaka.toml` is a package, wherever it lies, and a file
belongs to the package whose directory is nearest above it. A project that keeps a
package in one of its own directories treats it like any other dependency: it
declares the package by path and imports it by name. The import is never allowed to
reach into the package through the project's own directory.

Take a project `outer` with a package `app` inside it:

```
outer/
├── medaka.toml
├── main.mdk
└── app/
    ├── medaka.toml
    └── apponly.mdk
```

The two manifests are `[package]` sections with `name = "outer"` and `name = "app"`,
and `outer` declares nothing. `main.mdk` imports a module of the inner package:

```medaka-nocheck: one module of a multi-project example; it imports from a package the single-file checker cannot see
import app.apponly as P

main : <IO> Unit
main = println P.secret
```

`apponly.mdk` is a file of `app`, not of `outer`, so the import is refused, at the
import, with the line to add:

```
$ cd outer
$ medaka check main.mdk
error: main.mdk:1:0: import `app.apponly` in main.mdk: ./app/apponly.mdk belongs to package `app` (./app), not to `outer`. Add `app = "./app"` under `[dependencies]` in ./medaka.toml. [R-MODULE-LOAD]
  |
1 | import app.apponly as P
  | ^
```

Add that line to `outer/medaka.toml`:

```toml
[package]
name = "outer"

[dependencies]
app = "./app"
```

and `medaka run main.mdk` prints `app-private`. The key in the line is the package's own
`[package] name`, which is also the key `medaka add` writes, so the line the message
suggests and the line `add` would write are the same.

Not every package name can be a key. A name such as `my-app` is not one import segment,
`let` is a reserved word, `2d` starts with a digit, and `list` is a module of the
stdlib, so a dependency under that key would be refused. For such a package the message
says why and offers no line:

```
error: main.mdk:1:0: import `inner.x` in main.mdk: ./inner/x.mdk belongs to package `my-app` (./inner), not to `app`. `my-app` cannot be the key of that line: a dependency name is one import segment. Rename the package `my-app` in ./inner/medaka.toml, then declare it under its new name. [R-MODULE-LOAD]
```

The package is renamed in its own manifest, and then declared under that name.

A declared package has one spelling of its imports. A different project, also named
`app`, declares `gamma = "./vendor/gamma"` for a package that lives in its own
directory `vendor/gamma`. `import gamma.core` reads that package's `core` module, and
`import vendor.gamma.core` would read the same file by passing the package's root on
the way. That spelling is refused, and the message names the declared one:

```
$ cd app
$ medaka check main.mdk
error: main.mdk:1:0: import `vendor.gamma.core` in main.mdk: ./vendor/gamma/core.mdk belongs to package `gamma` (./vendor/gamma), not to `app`. `app` declares it as `gamma`: write `import gamma.core`. [R-MODULE-LOAD]
  |
1 | import vendor.gamma.core as V
  | ^
```

Writing `import gamma.core` instead loads the program. The same rule applies inside a
dependency: a package nested in a dependency's directory is not that dependency's, and
the fault is reported in the dependency's file, with the line to add to the dependency's
manifest, which every dependency has.

The package of a file is judged by where the file really is, as well as by how the
import spells it. A symbolic link in your project that leads into another package's
directory gives the same fault, in the same words, as spelling the directory out; a
link to a directory that lies in no package keeps its spelling, and the file is read as
the spelling says.

Because a package inside the project is a dependency like any other, a key may be the
name of the directory the package is in, which is the layout a workspace uses. With
`sub = "./sub"` under `[dependencies]` and a module `sub/x.mdk`, `import sub.x` reads
that module and `medaka run main.mdk` prints `sub-x`. The key does not collide with the
directory, because the directory is the dependency.

## Git dependencies

A dependency does not have to sit beside the application. It can live in a git
repository, pinned to one commit, and `medaka fetch` copies it into a cache on your
machine. The rest of the tools read the copy and never go to the network. `medaka add`
writes the line for you and fetches the copy in one step; it comes after the example
that writes the line by hand.

The example needs a library that is a repository, a second library that depends on
it, and an application that depends on the second. The first is `money` from above,
made into a repository:

```
$ cd money
$ git init -q
$ git add -A
$ git commit -q -m "money 0.1.0"
$ git rev-parse HEAD
64bb2dfdb407d514ac70a85f601c7fb5feb5de70
```

The second is `billing`, a library that adds up invoice lines with `money`. Its
manifest names `money` by repository and commit:

```toml
[package]
name = "billing"
version = "0.1.0"

[dependencies]
money = "git+file:///home/ada/money#64bb2dfdb407d514ac70a85f601c7fb5feb5de70"
```

```medaka-nocheck: one module of a multi-project example; it imports from a dependency the single-file checker cannot see
import money.amount.{Money, combine, fromCents}

export
invoiceTotal : List Int -> Money
invoiceTotal xs = fold combine (fromCents 0) (map fromCents xs)
```

`billing` is committed in the same way, which gives it a commit of its own,
`e57955dd754fd7194583ddd849a9e3c39a37247b`. The application, `invoices`, depends on
`billing` alone:

```toml
[package]
name = "invoices"
version = "0.1.0"
entry = "main.mdk"

[dependencies]
billing = "git+file:///home/ada/billing#e57955dd754fd7194583ddd849a9e3c39a37247b"
```

```medaka-nocheck: one module of a multi-project example; it imports from a dependency the single-file checker cannot see
import billing.invoice.{invoiceTotal}

main = println (invoiceTotal [1999, 500, 12])
```

A git dependency is one string, `git+<url>#<commit>`. The URL starts with `https://`,
`ssh://` or `file://`. The commit is the full 40-digit id, in lowercase, which
`git rev-parse` prints. A branch, a tag or a shortened id is refused in the manifest,
because those can change meaning or be ambiguous, and a commit cannot. `medaka add`
turns a branch or a tag into its commit when it writes the line. The line above uses
`file://` so that the example runs on one machine; a library on a code host is
`git+https://…` in the same form.

Nothing has been fetched yet, so the application does not check:

```
$ cd ../invoices
$ medaka check main.mdk
./medaka.toml:7: dependency `billing` (`git+file:///home/ada/billing#e57955dd754fd7194583ddd849a9e3c39a37247b`) is not fetched: its cache entry `/home/ada/.cache/medaka/pkg/billing/e57955dd754fd7194583ddd849a9e3c39a37247b` does not exist or is empty. Run `medaka fetch` here to fetch it. [R-PACKAGE-MANIFEST]
```

The message is at the manifest line, and it names the directory where the library is
expected, its cache entry. `medaka fetch` fills the cache:

```
$ medaka fetch
medaka fetch: fetching `billing` (git+file:///home/ada/billing#e57955dd754fd7194583ddd849a9e3c39a37247b)
medaka fetch: fetching `money` (git+file:///home/ada/money#64bb2dfdb407d514ac70a85f601c7fb5feb5de70)
medaka fetch: fetched 2 into /home/ada/.cache/medaka/pkg.
```

It fetched `money` as well, because it follows the dependencies of what it fetches.
Run again, it has nothing to do, and the application now runs:

```
$ medaka fetch
medaka fetch: nothing to fetch.
$ medaka run main.mdk
$25.11
```

### Adding and moving a dependency with `medaka add`

Writing the line by hand means finding the commit first. `medaka add` does both. It takes
the URL and, after an `@`, a branch, a tag or a full commit, looks the ref up in the
repository, fetches that commit, and writes the line. A third project, `reports`, makes
a fresh start:

```
$ cd ..
$ medaka new reports
Created reports/
$ cd reports
$ medaka add file:///home/ada/billing
medaka add: file:///home/ada/billing at e57955dd754fd7194583ddd849a9e3c39a37247b
medaka add: added `billing` = git+file:///home/ada/billing#e57955dd754fd7194583ddd849a9e3c39a37247b at /home/ada/reports/medaka.toml:7
medaka fetch: nothing to fetch.
```

With no ref, `add` takes the commit the repository's `HEAD` names. It printed that
commit, wrote the line, and then did what `medaka fetch` does. Nothing was left to
fetch, because the cache already held `billing` and `money` from the last section. The
manifest now has a `[dependencies]` section that `medaka new` did not write:

```toml
[package]
name = "reports"
version = "0.1.0"
entry = "main.mdk"

[dependencies]
billing = "git+file:///home/ada/billing#e57955dd754fd7194583ddd849a9e3c39a37247b"
```

The key is `billing` because that is the name in `billing`'s own `medaka.toml`.
`medaka add` takes the name from the package it fetched and has no flag to choose
another, so the name in your imports is the name the package gives itself. A package
whose manifest has no name is refused, and nothing is written. So is a package whose name
is not one import segment (`a.b`, `a-b`), holds a `'`, which a TOML key does not allow,
or is a reserved word such as `let`; the message shows the name as the package wrote it.
A dependency is declared under its package's own name, so no line is offered: the package
is added once a commit of it states a name a dependency can have.

To move the dependency, add it again with another ref. `billing` gets a new function and
a tag:

```medaka-nocheck: a function added to a module of the multi-project example
export
invoiceCount : List Int -> Int
invoiceCount xs = length xs
```

```
$ cd ../billing
$ git commit -q -am "billing 0.2.0"
$ git tag -a v0.2.0 -m "billing 0.2.0"
$ cd ../reports
$ medaka add file:///home/ada/billing@v0.2.0
medaka add: file:///home/ada/billing at b9f1833a87c1283281ba0c5e56ba3096577fbc40
medaka add: replaced git+file:///home/ada/billing#e57955dd754fd7194583ddd849a9e3c39a37247b with git+file:///home/ada/billing#b9f1833a87c1283281ba0c5e56ba3096577fbc40 for `billing` at /home/ada/reports/medaka.toml:7
medaka fetch: nothing to fetch.
```

The line is replaced where it stands, and the old value is printed so that the change can
be undone by hand. The tag was an annotated one, and the line holds the commit it tags,
not the tag's own object. The fetch found nothing to do because `add` had already
fetched the commit it wrote. Running the same command again changes nothing and says
so:

```
$ medaka add file:///home/ada/billing@v0.2.0
medaka add: file:///home/ada/billing at b9f1833a87c1283281ba0c5e56ba3096577fbc40
medaka add: `billing` already is git+file:///home/ada/billing#b9f1833a87c1283281ba0c5e56ba3096577fbc40; nothing written
medaka fetch: nothing to fetch.
```

`reports` can now use the new function:

```medaka-nocheck: one module of a multi-project example; it imports from a dependency the single-file checker cannot see
import billing.invoice.{invoiceCount, invoiceTotal}

main =
  println (invoiceCount [100, 250])
  println (invoiceTotal [100, 250])
```

```
$ medaka run main.mdk
2
$3.50
```

`medaka add` finds the project's manifest from any directory inside the project, the
way `medaka fetch` does, so a dependency can be added from a subdirectory. Here `reports`
takes `money` directly as well:

```
$ mkdir tests
$ cd tests
$ medaka add file:///home/ada/money
medaka add: file:///home/ada/money at 64bb2dfdb407d514ac70a85f601c7fb5feb5de70
medaka add: added `money` = git+file:///home/ada/money#64bb2dfdb407d514ac70a85f601c7fb5feb5de70 at /home/ada/reports/medaka.toml:8
medaka fetch: nothing to fetch.
```

Only the one line of the manifest changes, and every other byte of the file stays. A
line that `medaka add` would write and the project would then refuse is not kept: when
the fault is at the line, or when the project had no fault before and has one now (the
package's own manifest is refused, it needs a name at a second source, or a package it
declares in turn is refused once `add` has fetched it), the manifest is put back exactly
as it was, the fault is printed as `medaka check` prints it, and the exit code is 1; what
`add` fetched on the way stays in the cache. A project that already had a fault keeps the
new line and exits 1 while the fault stays. A ref that names nothing is refused before anything is fetched:

```
$ cd ..
$ medaka add file:///home/ada/billing@v1
medaka add: `v1` is not HEAD, a branch (refs/heads/v1) or a tag (refs/tags/v1) of file:///home/ada/billing
```

and so is a shortened commit, which `add` does not guess at:

```
$ medaka add file:///home/ada/billing@e57955d
medaka add: `e57955d` names no branch or tag of file:///home/ada/billing; a commit is written in full, as 40 lowercase hex digits
```

A ref is matched exactly: `v1` is a branch `refs/heads/v1` or a tag `refs/tags/v1`, and
never the end of some longer name such as `refs/heads/feature/v1`. The full names work
too: `@refs/tags/v0.2.0` is exactly that tag, even in a repository that also has a branch
with that name. A full commit is fetched from the URL you wrote even when the cache
already holds it, so a mistyped URL is refused here and not on the next machine.
[The manifest schema](../spec/MANIFEST.md) lists every ref `add` accepts, every refusal
and what each says. `medaka add` never creates a manifest. In a directory with no
`medaka.toml` above it, it says so and points at `medaka new`.

While it writes the line and fills the cache, `add` holds a lock, the directory
`medaka.toml.lock` beside the manifest, so that two `add`s in one project cannot lose
each other's line. The second is refused before it touches the network and writes
nothing; an `add` that was killed leaves the lock, and the message says which directory
to remove and how:

```
medaka add: another medaka add is writing /home/ada/reports/medaka.toml; if none is running, remove /home/ada/reports/medaka.toml.lock with rmdir /home/ada/reports/medaka.toml.lock
```

An `add` killed by a signal can also leave a `.fetch@XXXXXXXX` directory under
`<cache>/pkg`, as a killed fetch does (see below); it is safe to remove, and so is the lock.

### Where the copies live

Each commit is one directory, `<cache>/pkg/<repository>/<commit>/`, where `<cache>` is
`$MEDAKA_CACHE_DIR` if it is set, otherwise `$XDG_CACHE_HOME/medaka`, otherwise
`$HOME/.cache/medaka` (the directory that `medaka build` already keeps its object cache
in), and `<repository>` is the last part of the URL, here `billing` and `money`. The
directory holds the repository's files at that commit and no `.git`. A symlink in the
repository is a plain file there, holding the text of the link's target, so an entry
never reads anything outside itself. It is made in a scratch directory and renamed into
place, so a fetch that is interrupted leaves no half-made entry, and it is never
changed afterwards. A fetch that is killed outright can leave its scratch directory,
`<cache>/pkg/.fetch@XXXXXXXX` (a `medaka add` killed the same way can too), which
nothing reads as an entry and which is safe to delete. Every project on the machine that asks for the same commit uses the same
directory. A directory with nothing in it where an entry belongs counts as not fetched,
and `medaka fetch` fills it.

### What a fetch does and does not do

`medaka fetch` and `medaka add` are the only commands that start `git` against a remote.
`check`, `run`,
`build`, `test`, the language server and the MCP server read the cache and start no
networked `git`, so an editor that checks on every save never waits on a network, and
the answer to `medaka check` depends only on the files on disk. (`medaka test <dir>`
does run a local `git ls-files`, `medaka build --stamp-build` a local
`git rev-parse` and `git status` for its stamp, and `medaka check --changed` and
the MCP server's check a local `git diff`; none reaches a remote. Each is run
with the repository's file-system monitor and hooks turned off, since a
directory that arrives as an archive brings its own `.git/config`.) `medaka fetch` finds the
project from any directory inside it: `medaka fetch`, `medaka fetch .` and
`medaka fetch <path>` give the same answer from a subdirectory.

Fetching never runs anything from a package. Only the three URL forms above reach
`git`, so a source such as `ext::…`, which would make `git` run a command, is refused
in the manifest. A fetch uses no submodule, runs no hook, and does not ask for a
password. A package has no install step and no build script: it is its source files.

A fetch does not start on a project that is already refused. If two of your
dependencies need the same name at two commits, or a path in your manifest does not
exist, `medaka fetch` prints every fault and fetches nothing. A fetch that fails
says which dependency, which commit and what `git` said, and leaves no entry in the
cache. A commit that the repository does not have is one way to fail:

```
medaka fetch: could not fetch `money`: commit 0000000000000000000000000000000000000000 of file:///home/ada/money: fatal: unable to read tree (0000000000000000000000000000000000000000)
```

### Working on a dependency

To work on a dependency, replace its line with a path to your own copy. For a direct
dependency that is all, because the line is yours: change
`money = "git+…"` to `money = "../money"` and the application reads the directory.
Going back is `medaka add file:///home/ada/money@<ref>`, which replaces the path line
with the commit the ref names, again under the key `money`.

A dependency of a dependency is declared by someone else, and the answer is the same:
declare it yourself. A name means one directory in a build, and when the application
declares the name, its choice holds for every package. Here `billing` requires `money`
at a commit, and `invoices` adds a line of its own:

```toml
[dependencies]
billing = "git+file:///home/ada/billing#e57955dd754fd7194583ddd849a9e3c39a37247b"
money = "../money"
```

```
$ medaka check main.mdk
/home/ada/.cache/medaka/pkg/billing/e57955dd754fd7194583ddd849a9e3c39a37247b/medaka.toml:6: note: dependency `money` of `billing` (`git+file:///home/ada/money#64bb2dfdb407d514ac70a85f601c7fb5feb5de70`) is replaced by the root manifest's `money = "../money"` (./medaka.toml:8). [W-PACKAGE-OVERRIDE]
main : <Stdout> Unit
```

Nothing is hidden: the build says which requirement it replaced, where that requirement
is written, and which line replaced it. The note is a warning, and the command succeeds.
`medaka fetch` skips a line that your manifest replaced. Edits to `../money` are picked
up by the next `check`, `run` or `build`. When the work is done, commit it, pin the new
commit in the manifest, and delete the `money` line.

### What is not supported

A package must be the root of its repository: a package in a subdirectory of a
repository cannot be named, and a submodule inside a repository is not fetched. A
dependency is one commit, so there are no version ranges, no solver and no lock file.
A path dependency of a fetched package must stay inside the fetched repository, and
`medaka check` refuses one that leaves it. [The manifest schema](../spec/MANIFEST.md)
lists every form a dependency line may take and the text of each refusal.

## Dependencies are directories

A dependency is a directory on disk: the directory a path names, or the cache directory
of a commit that `medaka fetch` made. There is no registry and no version resolution,
and the `version` field in `medaka.toml` is not consulted when a dependency is
resolved. Only `medaka fetch` and `medaka add` download anything. A project that uses a library from
elsewhere keeps a checkout of it at a path, or pins a commit of it.

In return, the build is simple to reason about. The source that is compiled is the
source in that directory. For a path, a change to the library is picked up by the next
`check`, `run` or `build` of the application; for a commit, the source cannot change,
because the commit names it.

`medaka test` in the application runs the tests of every `.mdk` file of the
application: the files under its directory, short of any directory below it that has
a `medaka.toml` of its own. Such a directory is another project, so a library kept
inside the application's directory, such as `vendor/money`, runs none of its tests
with the application's. `medaka test` names the projects it passed over:

```
$ medaka test
medaka test: no target given; testing the project at /home/ada/till
medaka test: `/home/ada/till/vendor/money` is a project of its own, and its tests were not run; name it as a target to run them
```

`medaka test vendor/money` runs them, as `medaka test` in that directory does. A
directory that is in no project itself and holds several side by side, as the
directory above `till` and `money` does, has the tests of each run by one
`medaka test` on it.
