# Interfaces III: A Thenable of Your Own

[Chapter 8 of the guide](../guide/08-do-and-thenables.md) used `do` with `Option`,
`Result` and `List`, and said that writing your own `Thenable` is an ordinary
`impl`. This chapter writes one, shows what comes with it, states the three laws
an implementation should satisfy, and then covers the case the plain interface
does not fit: a type that holds a function.

## What `do` asks for

A `do` block is rewritten into two method calls before it is type-checked. Each
`x <- e` becomes a call to `andThen` whose second argument is a function of `x`
holding the rest of the block, and the last line stays as it is:

```medaka
import int

viaDo : String -> String -> Option Int
viaDo a b = do
  x <- Int.parse a
  y <- Int.parse b
  pure (x + y)

viaAndThen : String -> String -> Option Int
viaAndThen a b =
  andThen (Int.parse a) (x => andThen (Int.parse b) (y => pure (x + y)))

main =
  println (viaDo "20" "22")
  println (viaAndThen "20" "22")
  println (viaAndThen "20" "x")
```

```medaka-expect
Some 42
Some 42
None
```

The two functions are the same program. So a type works in a `do` block when it
has `andThen`, from `Thenable`, and `pure`, from `Applicative`. `Thenable`
requires `Applicative`, which requires `Mappable`, so there are three
implementations to write:

| Interface | Method | What it does |
|---|---|---|
| `Mappable` | `map` | applies a function to the value inside |
| `Applicative` | `pure` | wraps a plain value |
| `Applicative` | `ap` | applies a wrapped function to a wrapped value |
| `Thenable` | `andThen` | runs a step, then a second step that depends on the first one's value |

## A worked example: a computation that keeps a log

`Logged a` is a value together with the lines logged while computing it.
Sequencing two logged steps should give the second value and both logs, first
step's lines first.

```medaka
data Logged a = Logged (List String) a

impl Mappable Logged where
  map f (Logged log x) = Logged log (f x)

impl Applicative Logged where
  pure x = Logged [] x
  ap (Logged l1 f) (Logged l2 x) = Logged (l1 ++ l2) (f x)

impl Thenable Logged where
  andThen (Logged log x) f = match f x
    Logged more y => Logged (log ++ more) y

note : String -> Logged Unit
note msg = Logged [msg] ()

halve : Int -> Logged Int
halve n = do
  note "halving \{n}"
  pure (n / 2)

pipeline : Int -> Logged Int
pipeline n = do
  a <- halve n
  b <- halve a
  note "done"
  pure (a + b)

main = match pipeline 20
  Logged log result =>
    each println log
    println result
```

```medaka-expect
halving 20
halving 10
done
15
```

All of the bookkeeping is in `andThen`: run the first step, hand its value to
`f`, and join the two logs. `pure` is the step that logs nothing. Once those
exist, `halve` and `pipeline` never mention a log. A line such as
`note "done"`, with no `<-`, is a step whose value is not needed.

The implementations are plain functions over a plain data type. `Logged` is not
special to the compiler, and neither are `Option` and `Result`.

## What comes with it

The prelude has a set of functions written against `Thenable` and `Applicative`
rather than against any one type. They accept `Logged` as it stands:

```medaka
data Logged a = Logged (List String) a

impl Mappable Logged where
  map f (Logged log x) = Logged log (f x)

impl Applicative Logged where
  pure x = Logged [] x
  ap (Logged l1 f) (Logged l2 x) = Logged (l1 ++ l2) (f x)

impl Thenable Logged where
  andThen (Logged log x) f = match f x
    Logged more y => Logged (log ++ more) y

note : String -> Logged Unit
note msg = Logged [msg] ()

add : Int -> Int -> Logged Int
add acc x = do
  note "adding \{x}"
  pure (acc + x)

logOf : Logged a -> List String
logOf (Logged log _) = log

valueOf : Logged a -> a
valueOf (Logged _ x) = x

main =
  let total = foldThen add 0 [1, 2, 3]
  println (valueOf total)
  println (logOf total)
  println (logOf (forEach (x => note "saw \{x}") ["a", "b"]))
  println (logOf (when True (note "yes")))
  println (valueOf (traverse (x => add 100 x) [5, 6]))
```

```medaka-expect
6
[adding 1, adding 2, adding 3]
[saw a, saw b]
[yes]
[105, 106]
```

`foldThen` is a fold whose step is a `Logged` computation, `forEach` runs a step
per element, `when` runs one conditionally, and `traverse` maps a step over a list
and collects the results. None of them was written with `Logged` in mind. The
[prelude reference](../stdlib/core.md#mapping-and-sequencing) lists the rest.

## The three laws

The compiler checks the types of an implementation and nothing more. Whether
`do` behaves the way a reader expects depends on three properties of `andThen`
and `pure`:

1. **`pure` adds nothing in front.** `andThen (pure x) f` is `f x`.
2. **`pure` adds nothing behind.** `andThen m pure` is `m`.
3. **Grouping does not matter.** Running `m` then `f`, and then `g`, is the same
   as running `m` and then the combination of `f` followed by `g`.

In terms of `do` blocks, the first two say that binding a value only to return it
changes nothing, and the third says that a run of steps can be moved into a
helper function without changing the result. These are the rewrites people make
without thinking, which is why an implementation that breaks one is hard to live
with.

The laws are easy to test. Each one is an equation, and a `prop` checks an
equation over generated inputs:

```medaka
data Logged a = Logged (List String) a deriving (Eq, Debug)

impl Mappable Logged where
  map f (Logged log x) = Logged log (f x)

impl Applicative Logged where
  pure x = Logged [] x
  ap (Logged l1 f) (Logged l2 x) = Logged (l1 ++ l2) (f x)

impl Thenable Logged where
  andThen (Logged log x) f = match f x
    Logged more y => Logged (log ++ more) y

noisy : Int -> Logged Int
noisy n = Logged ["saw \{n}"] (n + 1)

prop "pure then f is f" (n : Int) = andThen (pure n) noisy == noisy n

prop "m then pure is m" (n : Int) = andThen (noisy n) pure == noisy n

prop "grouping does not matter" (n : Int) =
  andThen (andThen (noisy n) noisy) noisy
    == andThen (noisy n) (x => andThen (noisy x) noisy)

main = println (debug (noisy 1))
```

```medaka-expect
Logged ["saw 1"] 2
```

```
$ medaka test laws.mdk
running doctests in laws.mdk
  (no doctests found)
Testing "pure then f is f" [native] ... OK (100 tests passed)
Testing "m then pure is m" [native] ... OK (100 tests passed)
Testing "grouping does not matter" [native] ... OK (100 tests passed)
```

Now suppose `andThen` tried to be helpful and recorded each step itself, joining
the logs as `log ++ ["step"] ++ more`. The types are unchanged and everything
still compiles. The same three properties report the damage:

```
Testing "pure then f is f" [native] ... FAILED (n = 0)
  Seed: 123456789; Cases: 100
Testing "m then pure is m" [native] ... FAILED (n = 0)
  Seed: 123456789; Cases: 100
Testing "grouping does not matter" [native] ... OK (100 tests passed)
```

With that `andThen`, `x <- m` followed by `pure x` no longer means `m`: it means
`m` with an extra log line. The rule of thumb from the guide is the laws in one
sentence. `andThen` should do nothing but sequence, and `pure` should do nothing
at all.

## When the type holds a function

`Logged` holds data that has already been computed. Some of the most useful
types to sequence hold a function instead: a parser is a function from input to
a result and the remaining input, and a stateful computation is a function from
a state to a result and a new state. The plain interfaces do not fit these, and
the reason is in the effect system.

```medaka-nocheck: the program is refused, and the diagnostic is what the example is for
data Parser a = Parser (List Char -> Option (a, List Char))

impl Mappable Parser where
  map f (Parser p) = Parser (input => match p input
    Some (a, rest) => Some (f a, rest)
    None => None)

main = println "unreached"
```

```
error: parser.mdk:4:28: `map` runs the caller-chosen row <e> where only <> is allowed; declare it on the arrow that runs it, `-> <e> ...` [T-EFFECT-LAUNDER]
  |
4 |   map f (Parser p) = Parser (input => match p input
  |                             ^
```

`map`'s signature is `(a -> <e> b) -> f a -> <e> f b`. The `<e>` on the result
says the callback's effects are performed by the call to `map` itself. That is
true for `Logged`, which applies `f` on the spot. A parser cannot apply `f` yet,
because there is no input until the parser is run. It has to store `f` inside the
new parser's function, and that function's type says it is pure. A callback that
prints would then run from a position the types call pure, so the compiler
refuses the implementation. [Effect Polymorphism](effects-2-polymorphism.md)
covers the rule.

The answer is a type that records, in its own type, the effects of the functions
it stores. [Effect-Indexed Types](effects-6-indexed.md) introduced the mechanism.
The prelude has a second family of interfaces for such types, `DeferredMappable`,
`DeferredApplicative` and `DeferredThenable`, with the methods `deferMap`,
`deferPure`, `deferAp` and `deferThen`. A `defer` block is a `do` block over that
family: it has the same statements and is rewritten into `deferThen` and
`deferPure`.

Here is the parser again in that form, with enough combinators to parse a sum:

```medaka
import string.{fromChars, toChars}
import char.{isDigit}
import int

data Parser (e : Effect) a = Parser (List Char -> <e> Option (a, List Char))

runParser : Parser e a -> List Char -> <e> Option (a, List Char)
runParser (Parser p) input = p input

impl DeferredMappable Parser where
  deferMap f p = Parser (input => match runParser p input
    Some (a, rest) => Some (f a, rest)
    None => None)

impl DeferredApplicative Parser where
  deferPure x = Parser (input => Some (x, input))
  deferAp pf pa = deferThen pf (f => deferMap f pa)

impl DeferredThenable Parser where
  deferThen p k = Parser (input => match runParser p input
    Some (a, rest) => runParser (k a) rest
    None => None)

satisfy : (Char -> Bool) -> Parser <> Char
satisfy ok = Parser (input => match input
  c :: rest if ok c => Some (c, rest)
  _ => None)

many1 : Parser <> a -> Parser <> (List a)
many1 p = defer
  first <- p
  rest <- many p
  deferPure (first :: rest)

many : Parser <> a -> Parser <> (List a)
many p = Parser (input => match runParser (many1 p) input
  Some found => Some found
  None => Some ([], input))

number : Parser <> Int
number = defer
  digits <- many1 (satisfy isDigit)
  deferPure (optionOr 0 (Int.parse (fromChars digits)))

sumExpr : Parser <> Int
sumExpr = defer
  a <- number
  _ <- satisfy (c => c == '+')
  b <- number
  deferPure (a + b)

parse : Parser <> a -> String -> Option a
parse p s = match runParser p (toList (toChars s))
  Some (a, []) => Some a
  _ => None

main =
  println (parse sumExpr "12+30")
  println (parse sumExpr "12+")
  println (parse number "7x")
```

```medaka-expect
Some 42
None
None
```

`Parser (e : Effect) a` has an extra parameter, the row its stored function
performs, and the three implementations name the constructor bare, as in
[the previous chapter](interfaces-2-shapes.md). Every parser in this program is a
`Parser <>`, since none of them performs anything. `deferThen` is where
sequencing lives, exactly as `andThen` was for `Logged`: run the first parser,
and on success run the parser that `k` builds from its value on the rest of the
input. `sumExpr` then reads as three steps and a result.

The same three laws apply to `deferThen` and `deferPure`.

The standard library's [`byte_parser`](../stdlib/byte_parser.md) is this design
over bytes, and [`async`](../stdlib/async.md) uses the same family for tasks.
Reach for the deferred family whenever the type you want to sequence wraps a
function, and for plain `Thenable` when it wraps a value.
