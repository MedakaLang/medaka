# Interfaces I: How an Implementation Is Chosen

[Chapter 5 of the guide](../guide/05-interfaces.md) said that the compiler picks
the right `impl` for each call. This chapter is about how it picks: what it looks
at, what happens when the program does not give it enough to go on, how it settles
two implementations that both apply, and why a signature can change which one a
function uses.

As in the effects topic, `medaka check` is the tool. It prints the type it
inferred for every top-level binding, constraints included, so you can see where a
choice was made and where it was left open.

## The type decides, wherever it comes from

A method call is resolved from the type at the interface's parameter. In
`price (Ticket 12.5)` that type is an argument's. It does not have to be. A method
can mention the parameter only in its result, and then the type the surrounding
code expects is what selects the implementation:

```medaka
interface Blank a where
  blank : a

impl Blank Int where
  blank = 0

impl Blank String where
  blank = "(none)"

impl Blank (List a) where
  blank = []

orBlank : Blank a => Option a -> a
orBlank (Some x) = x
orBlank None = blank

main =
  println (blank : Int)
  println (orBlank (None : Option String))
  let n : Int = blank
  println (n + 1)
  println (length (blank : List Bool))
```

```medaka-expect
0
(none)
1
0
```

`blank` takes no arguments, so every use above is decided by what the value is
used as: an annotation on the expression, an annotation on a `let`, or the
signature of the function it is returned from. The prelude's `pure`, `empty`,
`fromInt`, `minBound` and `maxBound` are selected the same way.

## When nothing decides

If no type reaches the method, the compiler has nothing to choose with, and it
says so instead of guessing. `debug` accepts any type with a `Debug` impl, so in
`debug blank` nothing says which `blank` is meant:

```medaka-nocheck: the program is refused, and the diagnostic is what the example is for
interface Blank a where
  blank : a

impl Blank Int where
  blank = 0

impl Blank String where
  blank = "(none)"

main = println (debug blank)
```

```
error: select.mdk:10:22: ambiguous instance for `Blank`: the type here does not determine whether `impl Blank Int` or `impl Blank String` applies; add a type annotation [T-AMBIGUOUS-INSTANCE]
  |
10 | main = println (debug blank)
  |                       ^
```

The fix is the one the message names. `debug (blank : Int)` is enough.

Number literals are the one place the compiler does choose for you. A literal such
as `2` can be any type with a `Num` impl, and when nothing else settles the
question, it becomes an `Int`:

```medaka
half x = x / 2

main =
  println (half 9)
  println (half 9.0)
  let n = 7
  println (n / 2)
```

```medaka-expect
4
4.5
3
```

`check` prints `half : Num a => a -> a`, so `half` itself works at any numeric
type and the `2` inside it follows the argument. `half 9.0` divides floats. In
`half 9` and `let n = 7` nothing but a literal is in sight, so both are `Int`, and
the division truncates.

## A constraint hands the choice to the caller

Where a method is resolved depends on what the enclosing function's type says. A
constraint in the signature means "the caller supplies this", so the choice is
made at each call. Without the constraint, the function has to make the choice
itself, once, from what it knows.

That difference is visible as soon as two implementations apply to the same type:

```medaka
interface Render a where
  render : a -> String

impl Render (List a) where
  render xs = "a list of \{length xs}"

impl Render (List Int) where
  render xs = "\{length xs} ints"

decided : List a -> String
decided xs = render xs

deferred : Render (List a) => List a -> String
deferred xs = render xs

inferred xs = render xs

main =
  println (decided [1, 2])
  println (deferred [1, 2])
  println (inferred [1, 2])
  println (inferred [True])
```

```medaka-expect
a list of 2
2 ints
2 ints
a list of 1
```

All three functions have the same body. `decided` promises to work for a list of
any `a` and asks nothing of its caller, so the only implementation it can use is
the one that covers every list. That is settled where `decided` is defined, and
passing it a `List Int` later does not reopen the question. `deferred` states the
constraint, so each caller brings the implementation for its own type, and a
`List Int` gets the specific one.

`inferred` has no signature, and `check` shows what the compiler worked out for
it:

```
decided : List a -> String
deferred : Render (List a) => List a -> String
inferred : Render a => a -> String
```

Left to itself, the compiler keeps the choice open: it infers the constraint
rather than committing. So leaving a signature off never loses a more specific
implementation. Writing one can, when the signature is more general than the
function's body needs and omits the constraint.

> ⚠️ **A signature without the constraint chooses for every caller.** If a generic
> function gives the general answer for a type that has a more specific `impl`,
> look at its signature first. Add the constraint, `Render (List a) =>`, and the
> choice moves to the call.

A local definition behaves the same way. A `let`-bound function with no
annotation is inferred with its constraint and resolved separately at each use.

## Overlap: the most specific impl wins

Two implementations overlap when some type matches both. `impl Render (List a)`
and `impl Render (List Int)` overlap at `List Int`. Medaka allows this and picks
the more specific one, where "more specific" has an exact meaning: one head is
more specific than another when it is the other head with some of its type
variables filled in. `List Int` is `List a` with `a` filled in as `Int`.

The rule holds at every depth, not only for the call you can see. Here the
general implementation needs a `Blank` for its element type, and that inner
requirement is resolved by the same rule:

```medaka
interface Blank a where
  blank : a

impl Blank Int where
  blank = 0

impl Blank (List a) requires Blank a where
  blank = [blank]

impl Blank (List Int) where
  blank = [7, 7]

main =
  println (blank : List Int)
  println (blank : List (List Int))
```

```medaka-expect
[7, 7]
[[7, 7]]
```

Only the general implementation matches `List (List Int)`, so it is used for the
outer list. Its element type is then `List Int`, and for that the specific
implementation wins, exactly as it does on the first line. An implementation is
never chosen differently because of where the need for it arose.

Only the heads are compared. A `requires` clause is a condition the chosen
implementation must then satisfy, and it plays no part in choosing. Two
implementations with the same head and different `requires` clauses are therefore
duplicates, and the second is refused:

```
error: select.mdk:7:12: overlapping impls of Label: List a and List b can match the same type; make them disjoint or wrap one type in a newtype [T-CONFLICTING-IMPL]
  |
7 | impl Label (List a) requires Debug a where
  |             ^
```

Two implementations for one plain type are refused the same way.

> **Coming from Haskell?** This is `OVERLAPPING` without the pragmas, with one
> difference that matters: selection is never incoherent. The most specific
> implementation is chosen for a requirement wherever it arises, and a function
> that commits early says so in its signature by omitting the constraint.

## When neither is more specific

Two heads can overlap without either being a filled-in form of the other.
`Pair Int b` and `Pair a Int` both match `Pair Int Int`, and neither is more
specific:

```medaka-nocheck: the program is refused, and the diagnostic is what the example is for
data Pair a b = Pair a b

interface Label a where
  label : a -> String

impl Label (Pair Int b) where
  label _ = "int first"

impl Label (Pair a Int) where
  label _ = "int second"

main =
  println (label (Pair 1 "x"))
  println (label (Pair 1 2))
```

Without the last line, the program is accepted, with a warning that names the
gap:

```
warning: select.mdk:9:12: overlapping impls of Label: neither Pair a Int nor Pair Int b is more specific than the other, so a goal matching both has no impl to pick [W-INCOMPARABLE-IMPLS]
  |
9 | impl Label (Pair a Int) where
  |             ^
  help: add an impl at the two heads' common instance so it is more specific than both, or make the two heads disjoint
```

`label (Pair 1 "x")` is fine, because only the first implementation matches it.
The error comes at the use that falls in the gap:

```
error: select.mdk:14:11: ambiguous instance for `Label`: the goal `Label (Pair Int Int)` matches `impl Label (Pair Int b)` and `impl Label (Pair a Int)`, and neither is more specific than the other; make them disjoint, or annotate this expression with a type only one of them matches [T-AMBIGUOUS-INSTANCE]
  |
14 |   println (label (Pair 1 2))
  |            ^
```

Declaration order is not consulted, and neither is the order of imports. The way
out is the one the warning suggests. Add an implementation for the type where the
two meet, and it is more specific than both, so the use is no longer ambiguous:

```medaka
data Pair a b = Pair a b

interface Label a where
  label : a -> String

impl Label (Pair Int b) where
  label _ = "int first"

impl Label (Pair a Int) where
  label _ = "int second"

impl Label (Pair Int Int) where
  label _ = "int twice"

main =
  println (label (Pair 1 "x"))
  println (label (Pair "x" 1))
  println (label (Pair 1 2))
```

```medaka-expect
int first
int second
int twice
```

With the third implementation in place the warning is gone too.

## Where an impl may live

Selection would mean little if any module could add an implementation for any
type. Two libraries could each supply their own, and which one a call used would
depend on what happened to be imported. So an `impl` has to be written in one of
two places: the module that declares the interface, or a module that declares
one of the types in the head. Anywhere else it is an *orphan*, and it is refused:

```medaka-nocheck: three files of a project; the program is refused, and the diagnostic is what the example is for
-- file: shapes.mdk
public export data Shape = Circle Float | Square Float

-- file: describe.mdk
export interface Describe a where
  describe : a -> String

-- file: extras.mdk
import shapes.{Shape(..)}
import describe.{Describe}

impl Describe Shape where
  describe _ = "a shape"
```

```
error: extras.mdk:4:5: impl of `Describe` for `Shape` is an orphan: this module declares neither the interface nor a type in the head. Declare it in the module of `Describe` or of one of the head's types (`describe`, `shapes`), or wrap the type in a local `data` [T-ORPHAN-IMPL]
  |
4 | impl Describe Shape where
  |      ^
```

Moved into `shapes.mdk` or `describe.mdk`, the same four lines are accepted. The
consequence for a reader is that the candidates for a given interface and type
are always in a known, short list of modules, and that importing the type or the
interface brings them along. The guide's
[modules chapter](../guide/09-modules-and-projects.md) covers how imports carry
implementations.

When both the interface and the type belong to someone else, wrap the type. A
`newtype` declared in your module is a type of yours, so an implementation for
it is at home there:

```medaka-project
-- file: shapes.mdk
public export data Shape = Circle Float | Square Float
-- file: describe.mdk
export interface Describe a where
  describe : a -> String
-- file: main.mdk
import shapes.{Shape(..)}
import describe.{Describe, describe}

newtype Labelled = Labelled Shape

impl Describe Labelled where
  describe (Labelled _) = "a labelled shape"

main = println (describe (Labelled (Circle 1.0)))
```

```medaka-expect
a labelled shape
```

## No implementation at all

The last case is the plain one. When no implementation matches, the error names
the interface and the type, at the call that needed it:

```
error: select.mdk:13:11: no impl of Label for Coin [T-NO-IMPL]
  |
13 |   println (label Heads)
  |            ^
  help: write `impl Label Coin`
```

For a generic function the call in question is the caller's. A function inferred
as `Label a => a -> String` is accepted on its own, and the error appears where it
is applied to a type with no `Label`.

That covers selection for an interface over one ordinary type. The
[next chapter](interfaces-2-shapes.md) looks at interfaces whose parameter is a
type constructor, such as `Mappable`, and at interfaces with more than one
parameter.
