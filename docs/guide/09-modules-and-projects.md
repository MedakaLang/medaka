# Modules & Projects

Every example so far has been one file. This chapter is about splitting a program
across several: how a file becomes a module, how one module uses another, and what
makes a directory a project.

## A file is a module

There is no `module` keyword. Every `.mdk` file is a module, named by its path
relative to the project root: `shapes.mdk` is the module `shapes`, and
`net/http.mdk` is `net.http`. That is its name in every file of the project, the
ones in `net/` included: `net/client.mdk` also writes `import net.http`. A file with no
`medaka.toml` above it is in no project, and its imports start at its own directory.

A declaration is private to its file unless you mark it. Two keywords cross the
boundary:

- `export` in front of a declaration makes it visible to other modules.
- `import` brings another module's exports into the current file.

## Importing

`import` has several shapes, which differ in which names they bind and whether the
names are qualified.

```medaka-project
-- file: greet.mdk
export hello = "hello"
export bye = "bye"
-- file: main_single.mdk
import greet.hello  -- one name
main = println hello
-- file: main_group.mdk
import greet.{hello, bye}  -- several names
main = println (hello ++ " / " ++ bye)
-- file: main_wildcard.mdk
import greet.*  -- every export
main = println hello
```

A module in a subdirectory has a dotted name, and every shape imports it:
`import net.http`, `import net.http.{get}`, `import net.http.*` or
`import net.http as H`. `import a.b` reads the module `a.b` when there is one, and
otherwise takes the name `b` from the module `a`, as `import greet.hello` does above.
Where both exist, `import a.{b}` takes the name.

### The module's qualifier

Every import also binds the module's own name, capitalized, as a qualifier. Whatever
the import brings into scope, each export of the module can be written through it:

```medaka-project
-- file: greet.mdk
export hello = "hello"
export bye = "bye"
-- file: main.mdk
import greet.{hello}

main = println (hello ++ " / " ++ Greet.bye)
```

```medaka-expect
hello / bye
```

The qualifier is the last part of the module's name in CamelCase: `greet` is
`Greet`, `hash_map` is `HashMap`, and `net.http` is `Http`. A bare `import greet`
binds the qualifier and nothing else, which is the shape to use when every call
should say where it comes from: `Map.size m`, `Json.parse text`.

Day to day, use `import greet.hello` and `import greet.{hello, bye}`. A selective
import documents what the file uses. `import greet.*` is convenient for a small
module and worth dropping once the module grows: a later addition to `greet.mdk`
can collide with a name from another import, which is an error at the use site, or
be silently hidden by a local definition with the same name.

A selective member list may not name a `data` constructor directly.
`import colors.{Red}` is rejected, since `Red` is a constructor of `Color`,
not a type of its own. Write `import colors.{Color(..)}` to bring in all of
`Color`'s constructors, or alias the module and write `C.Red`.

### Aliases

Two modules that export the same name collide if both are imported unqualified. An
alias resolves it:

```medaka-project
-- file: red.mdk
export paint = "red"
-- file: blue.mdk
export paint = "blue"
-- file: main.mdk
import red as R  -- module alias: refer to R.paint
import blue.{paint as bluePaint}  -- member alias: rename one import

main = println (R.paint ++ "/" ++ bluePaint)
```

```medaka-expect
red/blue
```

An alias replaces the unqualified import and the module's own qualifier:
`import red as R` binds neither a bare `paint` nor `Red.paint`. A module alias has to
be capitalized, since it is used as a qualifier. A
member alias renames one imported value, and only a value: a type or a constructor
is imported under its own name or not at all.

An alias qualifies everything the module exports, not only its values. A type works
in a signature, a constructor in an expression or a pattern, and an interface in a
constraint, all spelled with the same prefix:

```medaka-project
-- file: colors.mdk
public export data Color = Red | Green

export interface Named a where
  nameOf : a -> String

export impl Named Color where
  nameOf c = match c
    Red => "red"
    Green => "green"
-- file: main.mdk
import colors as C

describe : C.Named a => a -> String
describe x = "the " ++ C.nameOf x

first : C.Color
first = C.Red

main = println (describe first)
```

```medaka-expect
the red
```

A constructor is reachable this way only when its module exports it, with
`public export data` (see Exporting below). An alias cannot be combined with a group
or wildcard import, since those already bind their names unqualified.

### A bare import binds only the qualifier

```medaka-nocheck: fragment referring to the greet module above
import greet
```

After this, `Greet.hello` works and a bare `hello` does not. The qualifier is the
capitalized name; the module's own lowercase name is not a value:

```
error: main.mdk:3:15: unbound variable `greet`: `greet` is an imported module, not a value; a name of
it is written `Greet.name`, or bound by `import greet.{name}` [R-UNBOUND]
```

What any import does, including this one, is bring the module's `impl`s into scope
for the rest of the file, along with those of every module it imports in turn. If
`greet.mdk` defines `impl Display Message`, importing `greet` in any form is what
makes `display` work on a `Message` here.

You rarely need an import for its impls alone. An `impl` has to live in the file that
declares its interface or in the file that declares a type it is written for, so the
import that gave you the type or the interface has already brought the impl with it.
An impl anywhere else is an error:

```
error: display_widget.mdk:3:5: impl of `Display` for `Widget` is an orphan: this module declares
neither the interface nor a type in the head. Declare it in the module of `Display` or of one of
the head's types (`core`, `widget`), or wrap the type in a local `data` [T-ORPHAN-IMPL]
```

The sized integers are where a bare import does the work. `U8` is a built-in type you
can name without importing anything, and its impls are in the `u8` module:

```medaka
import u8

main =
  let level : U8 = 200
  println (display level)
```

```medaka-expect
200
```

Delete the `import u8` line and the program no longer compiles. The first error says why:

```
error: main.mdk:3:11: no impl of Display for U8 [T-NO-IMPL]
  |
3 |   println (display level)
  |            ^
  help: import `u8`, which declares `impl Display U8`
```

## Exporting

`export` in front of a binding, an `interface`, an `impl`, or a `type` alias makes it
visible under its own name.

`data` gets one extra distinction, because a type and its constructors are separate
things to expose. `public export data` exports both. Plain `export data` exports the
type only and keeps the constructors private, which is called an abstract export.

```medaka-project
-- file: account.mdk
public export data Point = Point Int Int  -- type and constructors

export data Account = Account Int  -- type only; the constructor stays private

export
mkAccount : Int -> Account
mkAccount n = Account n

export
balanceOf : Account -> Int
balanceOf (Account n) = n
-- file: main.mdk
import account.{Point(..), Account, mkAccount, balanceOf}

main = println (balanceOf (mkAccount 100))
```

```medaka-expect
100
```

`Point(..)` imports the type with its constructors, and works because `Point` was
exported with `public`. Trying the same on `Account` is refused at the import:

```
error: main.mdk:1:16: `Account` exports no constructors from module `account`, which exports it abstractly; remove `(..)` or declare `Account` a `public export data` in `account` [R-NO-EXPORTED-CTORS]
```

An abstract export is how a module keeps control of a type's representation.
`account.mdk` can change what an `Account` is made of later, and nothing that only
ever called `mkAccount` and `balanceOf` has to change.

To re-export something you imported, write `export import`:

```medaka
export import list.{reverse, take}
```

Importers of this module then see `reverse` and `take` as if it had defined them.

A re-export carries whatever the import spelling beside it carries, constructors
included: `export import account.{Point(..)}` re-exports `Point` with its
constructors, and `export import account.{Point}` re-exports it abstractly. There is
no separate spelling for the first: `public` applies to `data` declarations, never
to an import.

A name you write in an `export import` list wins over the same name brought by an
`export import m.*` line, in any order. Two lists that write one name for two different
declarations are an error.

## `medaka.toml` and project layout

A directory becomes a project by containing a `medaka.toml`. Import paths resolve
relative to that directory, and `medaka` finds it by walking up from the file you
give it. `medaka new` creates one:

```
$ medaka new expenses
Created expenses/
```

```
expenses/
├── .gitignore
├── AGENTS.md
├── README.md
├── main.mdk
└── medaka.toml
```

```toml
[package]
name = "expenses"
version = "0.1.0"
entry = "main.mdk"
```

`README.md` and `AGENTS.md` list the commands you will use most, and `AGENTS.md` adds
notes for someone new to the language, or for a coding agent. The generated
`main.mdk` runs as is:

```medaka
main : <IO> Unit
main = println "Hello, Medaka"
```

```medaka-expect
Hello, Medaka
```

There is no required directory layout. A small project keeps its `.mdk` files next
to `medaka.toml`. A larger one can nest them, since a module's name comes from its
path. `medaka.toml` can also list `[dependencies]` on other projects, by path or by
git commit, and `[foreign-libraries]` to link against. Advanced Topics covers both, in
[Projects with Dependencies](../advanced/projects-with-dependencies.md) and
[Calling C](../advanced/foreign-functions.md). A project that must build the same
way everywhere, such as one whose CI installs a compiler release, can name that
release with `medaka = "0.1.0-preview.3"` under `[package]`; every command then
refuses to run it with any other release. Every section and key the compiler
reads from `medaka.toml` is listed in the
[manifest schema](../spec/MANIFEST.md).

---

The next chapter, [Tooling & Workflow](10-tooling-and-workflow.md), is about the
commands you run while writing Medaka: checking, formatting, linting, and testing.
