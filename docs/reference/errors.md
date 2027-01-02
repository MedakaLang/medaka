# Error Messages

<!-- description: Every diagnostic code the Medaka compiler prints, what causes it, and what to change. -->

A message from `medaka check`, `medaka run` or `medaka build` gives the file, the
line and column, what was found, and a code in brackets:

```text
error: hello.mdk:1:7: unbound variable `printn` [R-UNBOUND]
  help: did you mean `print`?
```

Search this page for the code. Lines count from 1 and columns from 0. When one mistake
produces several errors, fix the first and check again. A warning does not stop the
program from running. An error raised while the program runs has its code in front:
`runtime error [E-DIV-ZERO]: division by zero`.

`medaka check --json` prints the same codes in a `code` field. Codes of the form
`[rule-...]` come from `medaka lint` and have [their own page](lint-rules.md).

A few codes are missing from this page because no program should be able to cause
them: they report a fault in the compiler. If you meet a code that is not listed,
please [open an issue](https://github.com/MedakaLang/medaka/issues) with the
program that produced it.

## Contents

- [Reading the File](#reading-the-file)
- [Names and Imports](#names-and-imports)
- [Definitions](#definitions)
- [Types](#types)
- [Interfaces and Impls](#interfaces-and-impls)
- [Records and Fields](#records-and-fields)
- [Effects](#effects)
- [Authorities](#authorities)
- [Foreign Functions](#foreign-functions)
- [Targets and Policies](#targets-and-policies)
- [Warnings](#warnings)
- [Building](#building)
- [Running the Program](#running-the-program)

## Reading the File

### `L-BAD-CHAR`

The file contains a character that Medaka's syntax has no use for. Often it is a
comment in another language's style, or `?` from a conditional expression.
Characters pasted from a web page or a word processor, such as a no-break space,
are also reported here, and the message names them by number because an editor does
not show them.

```medaka-nocheck: L-BAD-CHAR
# greet the user
main = println "hello"
```

Comments start with `--`:

```medaka
-- greet the user
main = println "hello"
```

### `L-BAD-CHAR-LITERAL`

Single quotes hold exactly one character. Anything longer, and the empty text, is a
`String` and takes double quotes.

```medaka-nocheck: L-BAD-CHAR-LITERAL
main = println 'hello'
```

```medaka
main = println "hello"
```

### `L-BAD-ESCAPE`

A backslash in a string starts an escape, and the character after it is not one of
`n`, `t`, `r`, `0`, `\`, `"`, `u` or `{`. Windows paths and regular expressions are the
usual source.

```medaka-nocheck: L-BAD-ESCAPE
main = println "C:\docs"
```

Double the backslash, or write a raw string, in which a backslash is an ordinary
character:

```medaka
main =
  println "C:\\docs"
  println r"C:\docs"
```

The code also covers `\"` where a string is to begin. A string inside `\{…}` has
plain quotes:

```medaka
main = println "sizes: \{debug ["S", "M"]}"
```

### `L-BAD-UNICODE-ESCAPE`

The digits inside `\u{...}` do not name a character. They must be one or more
hexadecimal digits without separators, at most `10FFFF`, and not a surrogate
(`D800` to `DFFF`). To write a character that UTF-16 splits into two surrogates,
give its one code point, as in `\u{1F41F}`.

### `L-BARE-UNICODE-ESCAPE`

Other languages write `\u0041`. Medaka needs braces around the digits: `\u{41}`.

### `L-BAD-BYTE-LITERAL`

A byte literal such as `b'a'` holds one byte. This one has an escape that is not
valid in a byte literal; `\x` in particular takes exactly two hexadecimal digits,
`b'\x04'` rather than `b'\x4'`.

### `L-BYTE-LITERAL-IDENT`

Names may contain `'`, so `b'a'` looks like a name, but it is read as a byte
literal. Rename the variable, for example to `b_a`.

### `L-BYTE-NON-ASCII`

The character in this byte literal takes more than one byte in UTF-8. The message
lists its bytes as separate literals; use those, or use a `Char` literal if you
meant the character.

### `L-BLOCKCOMMENT`

`/* ... */` is not a comment in Medaka. Write `{- ... -}` around several lines, or
`--` before one.

### `L-UNTERMINATED-COMMENT`

A `{-` has no matching `-}` before the end of the file. Block comments nest, so a
`{-` inside the comment needs a `-}` of its own.

### `L-UNTERMINATED-STRING`

No closing `"` follows this one. A string may run over several lines, so in a file
with more strings the error can appear below the real mistake, at the last quote that
has no partner.

```medaka-nocheck: L-UNTERMINATED-STRING
main = println "hello
```

```medaka
main = println "hello"
```

### `L-QUOTE-AFTER-BLOCK`

A `"""` block ends at its first `"""`, and a fourth quote follows it. If the text
should end with a quote, write that quote as `\"`.

### `L-RAW-ENDS-EARLY`

The text of an `r#"..."#` string contains `"#`, which closed it. Open and close the
string with one more `#` than the text contains: `r##"<a href="#top">"##`.

### `L-INT-OVERFLOW`

The number does not fit its type. An `Int` has 63 bits and reaches
`4611686018427387903`. [`U64`](../stdlib/u64.md) goes to 2^64 - 1, and a `Float` holds
larger numbers approximately.

### `L-FLOAT-OVERFLOW`

The literal is larger than any finite `Float`, about `1.8e308`. Check the exponent.

### `L-MALFORMED-FLOAT`

A decimal point needs a digit on both sides: `0.5` for `.5`, and `5.0e3` for
`5.e3`.

### `L-MALFORMED-RADIX`

`_` may separate the digits of `0xFF_FF`, but it cannot come directly after the
`0x`, `0b` or `0o`.

### `L-GLUED-NUMBER`

A letter follows a number with no space, as in `10u8` or `2x`. Numbers take no type
suffix and names cannot start with a digit. For `2x` write `2 * x`; for a number of
another type, give the binding a signature.

### `L-HS-LAMBDA`

```medaka-nocheck: L-HS-LAMBDA
main = println (map (\x -> x + 1) [1, 2])
```

A lambda in Medaka has no backslash, and its arrow is `=>`:

```medaka
main = println (map (x => x + 1) [1, 2])
```

### `L-HS-DOLLAR`

There is no `$` operator. Put the argument in parentheses, `println (sum xs)`, or
pipe it, `sum xs |> println`.

### `L-SEMICOLON`

Statements are separated by line breaks. Delete the `;` and put what follows it on
its own line, with the same indentation.

### `P-PARSE`

The text does not fit the grammar at this point, and no more specific message
applies. The mistake is at the reported place or shortly before it: an operator with
nothing on its right, a bracket with no partner, `->` in a `match` arm, or a line
whose indentation puts it in the wrong block. Keywords Medaka does not have, such as
`class` and `elif`, are also reported here, with what to write instead.

```medaka-nocheck: P-PARSE
size : Int -> String
size n = match n
  0 -> "none"
  _ -> "some"

main = println (size 0)
```

The arms of a `match` use `=>`; `->` appears only in types:

```medaka
size : Int -> String
size n = match n
  0 => "none"
  _ => "some"

main = println (size 0)
```

### `P-UNEXPECTED-EOF`

The last word of the file is `public`, and the `export` that belongs after it is
missing. Finish the line or delete the word. A file that stops inside an expression,
with an open bracket or nothing after the `=`, gives [`P-PARSE`](#p-parse).

### `P-RESERVED-KEYWORD`

The name is a word of the language, such as `data`, `type`, `test`, `as` or `in`.
Any of them becomes an ordinary name when you add an underscore.

```medaka-nocheck: P-RESERVED-KEYWORD
describe : String -> String
describe data = "got \{data}"

main = println (describe "mail")
```

```medaka
describe : String -> String
describe data_ = "got \{data_}"

main = println (describe "mail")
```

### `P-DEF-KEYWORD`

A function definition is its name, its parameters and `=`. It has no keyword in front,
no parentheses around the parameters and no `return`.

```medaka-nocheck: P-DEF-KEYWORD
def double(n):
  return n * 2

main = println (double 2)
```

```medaka
double : Int -> Int
double n = n * 2

main = println (double 2)
```

### `P-FOR-WHILE`

Medaka has no loop statements. To do something for each element use `each`; to
build a list use `map` or `filter`, and for a single result `fold`. A `while` loop
becomes a function that calls itself.

```medaka-nocheck: P-FOR-WHILE
main =
  for x in [1, 2, 3]
    println x
```

```medaka
main =
  each println [1, 2, 3]
  println (fold (acc x => acc + x) 0 [1, 2, 3])
```

### `P-BRACE-BLOCK`

Braces do not group statements. Write `then` and `else`, and indent the statements
of each branch under it.

### `P-BAD-NEQ`

"Not equal" is written `/=`, as in `n /= 0`.

### `P-NO-POW-OPERATOR`

Medaka has no `**`. For two `Int`s, import `pow` from [`int`](../stdlib/int.md) and write
`pow 2 8`. The `pow` for `Float`, as in `pow 2.0 0.5`, needs no import.

### `P-HS-OPERATOR`

The operator exists in Haskell and has another spelling here. `xs !! i` is `xs[i]`,
`m >>= f` is `andThen m f` or a `do` block, and `f <$> x` is `map f x`. The message
gives the replacement.

### `P-HS-SIG`

`::` adds an element to the front of a list. A type signature has one colon.

```medaka-nocheck: P-HS-SIG
add :: Int -> Int -> Int
add a b = a + b

main = println (add 1 2)
```

```medaka
add : Int -> Int -> Int
add a b = a + b

main = println (add 1 2)
```

### `P-HS-CASE`

```medaka-nocheck: P-HS-CASE
size n = case n of
  0 -> "none"
  _ -> "some"

main = println (size 0)
```

The construct is called `match`. It has no `of`, and its arms use `=>`:

```medaka
size : Int -> String
size n = match n
  0 => "none"
  _ => "some"

main = println (size 0)
```

### `P-OCAML-MATCH-WITH`

Leave out the `with`: the arms of a `match` follow on indented lines, without a
leading `|`.

### `P-GUARD-BAR-IN-MATCH`

The two places that take a condition spell it differently. An arm of a `match` uses
`if` after the pattern, and a clause of a function uses `|`.

```medaka-nocheck: P-GUARD-BAR-IN-MATCH
size : Int -> String
size n = match n
  0 => "none"
  n | n > 10 => "many"
  _ => "some"

main = println (size 12)
```

```medaka
size : Int -> String
size n = match n
  0 => "none"
  n if n > 10 => "many"
  _ => "some"

main = println (size 12)
```

### `P-GUARD-IF-IN-EQUATION`

A condition under the head of a function starts with `|`, as in
`| n > 10 = "many"`. The word `if` introduces a condition only in an arm of a
`match`.

### `P-DO-ENDS-IN-BINDING`

The last line of a `do` block is its result, so it cannot be a `let` or a `<-`.

```medaka-nocheck: P-DO-ENDS-IN-BINDING
half : Int -> Option Int
half n = if n % 2 == 0 then Some (n / 2) else None

quarter : Int -> Option Int
quarter n = do
  h <- half n
  q <- half h

main = println (quarter 12)
```

End the block with the value you want. Here the last step already is that value:

```medaka
half : Int -> Option Int
half n = if n % 2 == 0 then Some (n / 2) else None

quarter : Int -> Option Int
quarter n = do
  h <- half n
  half h

main = println (quarter 12)
```

### `P-MISSING-WHERE`

An `interface` or `impl` with members needs `where` at the end of its first line.

```medaka-nocheck: P-MISSING-WHERE
data Point = Point Int Int

impl Display Point
  display (Point x y) = "(\{x}, \{y})"

main = println (Point 1 2)
```

```medaka
data Point = Point Int Int

impl Display Point where
  display (Point x y) = "(\{x}, \{y})"

main = println (Point 1 2)
```

### `P-WHERE-BODY-SAME-LINE`

A member follows `where` on the same line. Move it to the next line and indent it.

### `P-RAW-STRING-AFTER-DOT`

`p.r"x"` was meant as the field `r` of `p` applied to a string, but `r"` opens a raw
string. A space separates the two: `p.r "x"`.

## Names and Imports

### `R-UNBOUND`

Nothing in scope has this name. It may be misspelled, defined inside another
function, or exported by a library module that the file does not import. Only the names of
[`core`](../stdlib/core.md) and [`runtime`](../stdlib/runtime.md) need no import.

```medaka-nocheck: R-UNBOUND
main = println (reverse [1, 2, 3])
```

The help line lists the modules that export the name. Import it from the one for
your type, here `list`:

```medaka
import list.{reverse}

main = println (reverse [1, 2, 3])
```

### `R-PRIVATE-NAME`

The module exists and the import names something it does not export.

```medaka-nocheck: R-PRIVATE-NAME
import list.{sorted}

main = println (sorted [3, 1, 2])
```

Check the spelling on the module's page in the
[standard library reference](../stdlib/index.md):

```medaka
import list.{sort}

main = println (sort [3, 1, 2])
```

For a module of your own, write `export` before the definition.

### `R-MODULE-LOAD`

An `import` could not be followed. Either no file of that name is beside the
importing file or in the standard library, or two modules import each other. A
cycle is broken by moving what both need into a third module.

```medaka-nocheck: R-MODULE-LOAD
import lists.{sort}

main = println (sort [3, 1, 2])
```

```medaka
import list.{sort}

main = println (sort [3, 1, 2])
```

### `R-FILE-NOT-FOUND`

`medaka` cannot read the file it was given. Usually there is no such file: the path is
taken relative to the current directory, so the command may have been started somewhere
else. A pipe is refused too, except by `medaka run -`. Save the program to a file
first. A program that `medaka build` made is refused as well: give the source file it
was built from.

### `R-FILE-NOT-UTF8`

The file has bytes that are not UTF-8 text. Older editors on Windows often save in
another encoding, and letters such as `é` then come out wrong. Save the file again as
UTF-8.

### `R-IMPORT-OWN-NAME`

The file imports a name and also defines it. Rename your definition, take the name
out of the import, or import the module under an alias and write `S.toUpper` for
its version.

### `R-AMBIGUOUS-OCCURRENCE`

Two imports bring in different definitions with this name. Rename one of them where it
is imported, `import int.{parse as parseInt}`, or qualify the use with the module's
name, `Int.parse`.

### `R-AMBIGUOUS-CTOR`

Two imported types have a constructor with this name. Import one of the modules
with an alias, `import shapes as S`, and write `S.Circle`.

### `R-AMBIGUOUS-TYPE`

Two imported modules each have a type with this name. Import one of the modules
with an alias, `import shapes as S`, and write `S.Shape` for its type.

### `R-AMBIGUOUS-INTERFACE`

Two imported modules each declare an interface with this name. Import one of them
with an alias, `import shapes as S`, and write `S.Drawable` for its interface.

### `R-AMBIGUOUS-EFFECT`

An effect label has no qualified form, so an alias does not help here. Name the
label in the import of one module only, and take it out of the other.

### `R-UNKNOWN-TYPE`

No type with this name is in scope. Besides spelling and a missing import, the cause
is often a name from another language: `Double` is `Float` here, and `Integer`
is `Int`.

```medaka-nocheck: R-UNKNOWN-TYPE
area : Double -> Double
area r = 3.14 * r * r

main = println (area 2.0)
```

```medaka
area : Float -> Float
area r = 3.14 * r * r

main = println (area 2.0)
```

### `R-UNKNOWN-CTOR`

A pattern or expression uses a constructor that is not in scope. Importing a type
does not import its constructors.

```medaka-nocheck: R-UNKNOWN-CTOR
import json.{Json}

isNull : Json -> Bool
isNull j = match j
  JNull => True
  _ => False

main = println (isNull JNull)
```

Ask for them with `(..)`:

```medaka
import json.{Json(..)}

isNull : Json -> Bool
isNull j = match j
  JNull => True
  _ => False

main = println (isNull JNull)
```

### `R-UNKNOWN-INTERFACE`

A constraint, an `impl` or a `deriving` names an interface that is not in scope.
Haskell's `Show` is `Display` for text meant for people and `Debug` for text that
looks like source code.

### `R-UNKNOWN-EFFECT`

The label between `<` and `>` is not declared. The built-in labels are listed in
[Effects I](../advanced/effects-1-rows.md); one of your own needs a line such as
`effect Audit`, or an import from the module that has it.

### `R-BARE-CTOR-IMPORT`

Constructors are imported through their type. Write `import colors.{Color(..)}`
where the import says `Red`.

### `R-NO-EXPORTED-CTORS`

The import asks for a type's constructors with `(..)`, and the module exports only
the type's name.

```medaka-nocheck: R-NO-EXPORTED-CTORS
-- file: shapes.mdk
export data Shape = Circle Int | Square Int

-- file: main.mdk
import shapes.{Shape(..)}

main = match Circle 3
  Circle r => println r
  Square s => println s
```

`public export` exports the constructors as well:

```medaka-project
-- file: shapes.mdk
public export data Shape = Circle Int | Square Int

-- file: main.mdk
import shapes.{Shape(..)}

main = match Circle 3
  Circle r => println r
  Square s => println s
```

If the module hides them on purpose, use the functions it exports to build and
inspect the type.

### `R-ABSTRACT-CTOR-IMPORT`

The import names a constructor, and the module exports only the type it belongs to.
Write `public export data` in that module to export the constructors too. If it hides
them on purpose, use its functions instead.

### `R-NEWTYPE-CTOR-PRIVATE`

The constructor of a `newtype` cannot be exported. Export a function that wraps a
value and one that unwraps it, and import those.

### `R-EFFECT-LABEL-NO-MEMBERS`

`(..)` asks for constructors, and an effect label has none. Import the label by its
name alone.

### `R-DUPLICATE-REEXPORT`

Two `export import` lines of this module pass on different definitions with the same
name, and a module that imports it could not tell them apart. Take the name out of
one of the two lines.

### `R-PRIVILEGED-REEXPORT`

A `foo_test.mdk` file may import the private names of `foo.mdk`, but it may not
export them again. Remove `export` from the import.

### `R-TEST-MODULE-IMPORT`

Only a test file can import a `*_test.mdk` module. Move the helper you need out of
the test into an ordinary module.

### `R-PACKAGE-MANIFEST`

A line of a `medaka.toml` is not valid: a dependency whose directory does not exist,
a package name that differs from the key, an unknown target. The message gives the
line. A dependency that has not been downloaded yet is reported here too; run
`medaka fetch`.

### `R-INTERNAL-EXTERN`

The name is a low-level primitive that the standard library is built on. Use the
library function instead. A project that must call it sets `allow-internal = true`
in its `medaka.toml`.

### `R-UNKNOWN-FIELD`

A record is built or matched with a field name that no record type in scope has.
Most often the name is misspelled, and the help line then shows the closest one. The
field may also have been renamed or removed in the type's declaration.

## Definitions

### `R-DUP-BINDING`

Two definitions give the same name a value. At the top level a name is defined
once, and its value never changes.

```medaka-nocheck: R-DUP-BINDING
total = 0
total = total + 5

main = println total
```

Each new value gets a new name. Inside a function you can also write `let` again,
which hides the earlier binding:

```medaka
main =
  let total = 0
  let total = total + 5
  println total
```

### `R-DUPLICATE-BINDING`

The clauses of a function must be next to each other, and this one is separated from
the rest by another definition. If you meant a different function, such as an
`area` for another shape, it needs another name: functions are not overloaded by
their parameters.

```medaka-nocheck: R-DUPLICATE-BINDING
area : Int -> Int
area side = side * side

main = println (area 2)

area width height = width * height
```

```medaka
squareArea : Int -> Int
squareArea side = side * side

rectArea : Int -> Int -> Int
rectArea width height = width * height

main = println (squareArea 2 + rectArea 2 3)
```

### `R-DUPLICATE-DEF`

Two types, two constructors or two interfaces in this file have the same name, or a
type of yours is called like a built-in one such as `Int`. Give one of them another
name. Constructors share one namespace, so two types cannot both have a `Circle`.

### `R-DUPLICATE-SIGNATURE`

A definition has two type signatures. Usually a new one was added and the old one
stayed. Delete the one that no longer fits the definition.

### `R-ORPHAN-SIGNATURE`

A type signature has no definition below it. Usually the two are spelled
differently.

```medaka-nocheck: R-ORPHAN-SIGNATURE
averge : List Int -> Int
average xs = sum xs / length xs

main = println (average [1, 2, 3])
```

```medaka
average : List Int -> Int
average xs = sum xs / length xs

main = println (average [1, 2, 3])
```

### `R-CLAUSE-ARITY`

All clauses of a function take the same number of parameters.

```medaka-nocheck: R-CLAUSE-ARITY
power : Int -> Int -> Int
power _ 0 = 1
power x = x

main = println (power 2 3)
```

The second clause forgot the exponent:

```medaka
power : Int -> Int -> Int
power _ 0 = 1
power x n = x * power x (n - 1)

main = println (power 2 3)
```

### `R-DUP-BINDER`

A name appears twice in one parameter list or pattern. A repeated name does not test
that the two values are equal; give them two names and compare them with `==`.

### `R-IMMUTABLE-ASSIGN`

`name = value` on a later line does not change `name`.

```medaka-nocheck: R-IMMUTABLE-ASSIGN
main =
  let count = 0
  count = count + 1
  println count
```

Start with `let` to bind the name again. For a value that changes over time, such as
a counter that a callback updates, use a `Ref`, which is read with `!` and written
with `:=`:

```medaka
main =
  let count = 0
  let count = count + 1
  println count
  let clicks = Ref 0
  clicks := !clicks + 1
  println !clicks
```

### `R-NONREC-VALUE-LET`

The right-hand side of a `let` uses the name being defined. Either the line below was
indented too far and became part of the definition, or the function is recursive.

```medaka-nocheck: R-NONREC-VALUE-LET
main =
  let fact = n => if n == 0 then 1 else n * fact (n - 1)
  println (fact 5)
```

A function that calls itself has its parameters to the left of the `=`. With a
lambda on the right it needs `let rec`.

```medaka
main =
  let fact n = if n == 0 then 1 else n * fact (n - 1)
  println (fact 5)
```

### `T-NONREC-VALUE-LET`

`let rec` only defines functions. If the right-hand side does not use the name, write
`let`. If it does, make it a lambda.

### `T-CYCLIC-VALUE`

A top-level value needs itself to be computed, directly or through the values the
message lists. Turn one of them into a function, or compute it from something else.

### `R-AS-PATTERN-MISPLACED`

`name@pattern` names a whole value while taking it apart. It belongs in a parameter,
a `match` pattern or the left of `<-`, and here it stands where a value is expected.

### `R-OR-PATTERN-MISPLACED`

`(a | b)` is a pattern that accepts either alternative. In an expression, "or" for
conditions is `||`.

### `R-OR-PATTERN-BINDERS`

Each alternative of an or-pattern must bind the same variables, since the code after
it can use them whichever one matched. Replace the extra variable with `_`, or write
two arms.

### `T-OR-PATTERN-BINDER-TYPES`

In a pattern such as `A x | B x`, the two constructors hold values of different types,
so `x` would have two types in the code after it. Write a separate arm for each
alternative.

### `T-OR-PATTERN-TOO-MANY`

The or-patterns in one pattern multiply out to more than 256 combinations. Match in
two steps, or test one of the parts in a guard.

### `T-MAIN-USED`

Another definition uses `main`. `main` is the program to run and has no value that
can be used. Put the shared part in a definition of its own.

## Types

### `T-TYPE-MISMATCH`

Two parts of the program need the same type and have different ones. Four causes
account for most of these.

Joining text and a number with `++`:

```medaka-nocheck: T-TYPE-MISMATCH
main =
  let total = 42
  println ("total: " ++ total)
```

Put the number in the string with `\{...}`:

```medaka
main =
  let total = 42
  println "total: \{total}"
```

Mixing `Int` and `Float`, which are never converted for you:

```medaka-nocheck: T-TYPE-MISMATCH
ratio : Int -> Int -> Float
ratio a b = a / b

main = println (ratio 1 2)
```

```medaka
ratio : Int -> Int -> Float
ratio a b = intToFloat a / intToFloat b

main = println (ratio 1 2)
```

An `if` without an `else`, whose type is `Unit`:

```medaka-nocheck: T-TYPE-MISMATCH
half : Int -> Option Int
half n = if n % 2 == 0 then Some (n / 2)

main = println (half 4)
```

```medaka
half : Int -> Option Int
half n = if n % 2 == 0 then Some (n / 2) else None

main = println (half 4)
```

Arguments in the wrong order. Functions on collections take the collection last:

```medaka-nocheck: T-TYPE-MISMATCH
main = println (map [1, 2, 3] (x => x + 1))
```

```medaka
main = println (map (x => x + 1) [1, 2, 3])
```

### `T-NO-IMPL`

The function needs a type that implements some interface, and this type does not.
For a type of your own, such as one you print or compare, derive the interface:

```medaka-nocheck: T-NO-IMPL
data Color = Red | Green

main = println Red
```

```medaka
data Color = Red | Green deriving (Display)

main = println Red
```

When the type in the message is a function, `(Int -> Int)`, a call lacks an
argument. When it is `Option` or `Result`, the value is still wrapped:

```medaka-nocheck: T-NO-IMPL
import int.{parse}

main = println (parse "42" + 1)
```

```medaka
import int.{parse}

main = match parse "42"
  Some n => println (n + 1)
  None => println "not a number"
```

### `T-NOT-A-FUNCTION`

A call gives more arguments than the function takes, or applies something that is
not a function. A missing operator or comma has the same effect, since `f x y` reads
as one call.

```medaka-nocheck: T-NOT-A-FUNCTION
main = println (intToString 3 4)
```

```medaka
main = println (intToString 3 ++ intToString 4)
```

### `T-AMBIGUOUS-INSTANCE`

The value's type is not determined, so the compiler cannot tell which `impl` to use.
An empty list and a bare `None` are typical.

```medaka-nocheck: T-AMBIGUOUS-INSTANCE
main = println []
```

State the type:

```medaka
main = println ([] : List Int)
```

With interfaces of your own, two impls may both match and neither be the more
specific. The message names them; make their types disjoint.

### `T-MISSING-CONSTRAINT`

The signature promises to work for every type `a`, and the body uses something only
some types have.

```medaka-nocheck: T-MISSING-CONSTRAINT
biggest : List a -> Option a
biggest xs = maximum xs

main = println (biggest [3, 1, 2])
```

Add the interface the message names in front of the signature:

```medaka
biggest : Ord a => List a -> Option a
biggest xs = maximum xs

main = println (biggest [3, 1, 2])
```

### `T-TYPE-TOO-GENERAL`

The signature promises more than the body delivers. It says that any type will do, and
the body works for one type only, or needs two of them to be the same.

```medaka-nocheck: T-TYPE-TOO-GENERAL
swap : (a, b) -> (b, a)
swap (x, y) = (x, y)

main = println (swap (1, "one"))
```

Decide which of the two is wrong. Here it is the body, which returns the pair
unchanged:

```medaka
swap : (a, b) -> (b, a)
swap (x, y) = (y, x)

main = println (swap (1, "one"))
```

### `T-INFINITE-TYPE`

A type would have to contain itself. It happens when a function is passed to itself,
as in `f f`, or a list is added to itself as an element, `xs :: xs`. To join two
lists use `++`.

### `T-DISCARDED-VALUE`

A line in the middle of a block computes a value that nothing uses. Values are not
changed in place, so calling `sort xs` on its own line has no effect.

```medaka-nocheck: T-DISCARDED-VALUE
import list.{sort}

main =
  let xs = [3, 1, 2]
  sort xs
  println xs
```

Bind the result and use it:

```medaka
import list.{sort}

main =
  let xs = [3, 1, 2]
  let sorted = sort xs
  println sorted
```

When the value is a `Result`, as `writeFile` returns, the line above would hide a
failure. Handle it with `match`. If the error does not matter, give the reason:
`bestEffort "the log is optional" (writeFile "log.txt" text)`. Any other value can be
dropped with `let _ =`; `medaka lint` reports that form on a `Result` or an `Option`.

### `T-BIND-OUTSIDE-DO`

`x <- e` takes the value out of an `Option`, a `Result` or a similar type, and works
only under `do`. To name the result of an ordinary call, including one that reads
input, use `let`.

```medaka-nocheck: T-BIND-OUTSIDE-DO
main =
  line <- readLine ()
  println "read: \{line}"
```

```medaka
main =
  let line = readLine ()
  println "read: \{line}"
```

### `T-DO-NOT-MONAD`

The value of a `do` block is an `Option`, a `Result`, a `List` or something similar,
and every step has that same type. Printing does not fit there.

```medaka-nocheck: T-DO-NOT-MONAD
main = do
  name <- Some "Ada"
  println "hello, \{name}"
```

Take the value out with `match` and print in its arms:

```medaka
main = match Some "Ada"
  Some name => println "hello, \{name}"
  None => println "hello"
```

A program that only prints and reads needs no `do`: the lines of a plain indented
block run in order. `Async` steps are chained with `defer`.

### `T-BANG-ON-BOOL`

In Medaka `!r` reads the contents of a `Ref`. The opposite of a condition is
`not done`.

### `T-PATTERN-ARITY`

A pattern gives a constructor too many or too few arguments.

```medaka-nocheck: T-PATTERN-ARITY
data Shape = Circle Int | Rect Int Int

area : Shape -> Int
area (Circle r) = 3 * r * r
area (Rect w) = w * w

main = println (area (Rect 2 3))
```

`Rect` was declared with two, so the pattern needs two. Name both, or write `_` for one
that the function does not use:

```medaka
data Shape = Circle Int | Rect Int Int

area : Shape -> Int
area (Circle r) = 3 * r * r
area (Rect w h) = w * h

main = println (area (Rect 2 3))
```

### `T-SIG-OVER-EXPANSIVE`

The definition has no parameters and its body does work, so it is computed once and
has a single type. A signature with a type variable or a constraint asks for more
than that. Write the concrete type, or add a parameter.

### `T-ALIAS-ARITY`

After `type Pair a = (a, a)` the alias needs its argument wherever it is used:
`Pair Int`, and never `Pair` alone. This often appears in old signatures when a
parameter has been added to the alias or removed from it.

### `T-RECURSIVE-ALIAS`

A `type` alias is only another name for an existing type, so it cannot mention
itself. Use `data` with a constructor for a type that contains itself.

### `T-WRITTEN-KIND-MISMATCH`

The type is written with the wrong number of arguments: `Option` where `Option Int`
is needed, or `impl Mappable (Box Int)`, where the interface wants `Box` alone.

### `R-UNBOUND-TYPE-VAR`

An interface or `impl` header uses a type variable in its `requires` clause or its
head that its own parameters do not include. Use one of the parameters, or add the
variable to them.

### `R-MISPLACED-CONTEXT`

A constraint such as `Ord a =>` goes at the very start of a signature. It cannot be
part of a type alias, a constructor's field, or a type inside another type.

### `T-EXPORT-OPEN-TYPE`

An exported value's type is not fully determined in this module, often because it is
an empty list or a `Ref None`. Give it a type signature.

### `T-UNROUTED-DISPATCH`

The interface has several type parameters, and the use of its method settles only some
of them, so no `impl` can be chosen.

```medaka-nocheck: T-UNROUTED-DISPATCH
interface Store k v where
  name : k -> String
  value : k -> v

data Users = Users

impl Store Users Int where
  name _ = "users"
  value _ = 3

title : Store k v => k -> String
title store = "store \{name store}"

main = println (title Users)
```

The type of `title` mentions `k` and says nothing about `v`. Write the type that `v`
stands for:

```medaka
interface Store k v where
  name : k -> String
  value : k -> v

data Users = Users

impl Store Users Int where
  name _ = "users"
  value _ = 3

title : Store k Int => k -> String
title store = "store \{name store}"

main = println (title Users)
```

If `title` should work for every `v`, move `name` to an interface that has `k` as its
only parameter.

## Interfaces and Impls

### `R-CANNOT-DERIVE`

Only some interfaces can be derived; the message lists them. Haskell's `Show` is
`Debug` or `Display`.

```medaka-nocheck: R-CANNOT-DERIVE
data Color = Red | Green deriving (Show)

main = println (debug Red)
```

```medaka
data Color = Red | Green deriving (Debug)

main = println (debug Red)
```

For any other interface write the `impl` yourself.

### `T-INCOMPLETE-IMPL`

The `impl` leaves out a method that has no default.

```medaka-nocheck: T-INCOMPLETE-IMPL
interface Shape a where
  area : a -> Int
  name : a -> String

data Square = Square Int

impl Shape Square where
  area (Square s) = s * s

main = println (area (Square 3))
```

```medaka
interface Shape a where
  area : a -> Int
  name : a -> String

data Square = Square Int

impl Shape Square where
  area (Square s) = s * s
  name _ = "square"

main = println (area (Square 3))
```

### `T-ORPHAN-IMPL`

An `impl` has to be in the module of the interface or the module of the type, so
that every program sees the same one. Here both come from elsewhere.

```medaka-nocheck: T-ORPHAN-IMPL
impl Display (Ref Int) where
  display r = "ref \{!r}"

main = println (Ref 1)
```

Wrap the existing type in one of your own:

```medaka
data Counter = Counter (Ref Int)

impl Display Counter where
  display (Counter r) = "counter \{!r}"

main = println (Counter (Ref 1))
```

### `T-CONFLICTING-IMPL`

The same interface is implemented twice for one type. `List a` and `List b` count as
one type, because both mean every list. Delete one `impl`. If both behaviors are
needed, wrap the type in a `newtype` and give that the second one.

An `impl` for `List a` and one for `List Int` can stand together. The more specific one
is used for a list of integers.

### `T-PHANTOM-METHOD`

The `impl` to call is chosen by the type of a method's arguments or result. This
method's type does not mention the interface's parameter, so nothing could choose.

```medaka-nocheck: T-PHANTOM-METHOD
interface Animal a where
  sound : String

main = println "woof"
```

Take the value as an argument:

```medaka
interface Animal a where
  sound : a -> String

data Dog = Dog

impl Animal Dog where
  sound _ = "woof"

main = println (sound Dog)
```

### `R-METHOD-NOT-IN-INTERFACE`

The `impl` defines something that the interface does not declare. Correct the
spelling, or move a helper function out of the `impl`.

### `R-DEFAULT-WITHOUT-SIGNATURE`

An interface gives a default body for a method without declaring its type. Put
`name : type` on the line above the default.

### `R-DUPLICATE-IFACE-METHOD`

Two interfaces in this file declare a method with the same name, so a call could mean
either. Give the method another name in one of the interfaces and in its impls.

### `R-DUPLICATE-METHOD-VALUE`

This file defines a function and declares an interface method with the same name. A
call could mean either, so give the function another name. If it was meant to be the
method for one type, move it into an `impl`.

### `T-AMBIGUOUS-METHOD`

Several interfaces in scope have a method with this name, and the call does not
decide between them. Import only the one you need, or qualify it with a module
alias.

### `T-AMBIGUOUS-REEXPORT`

The module you import from re-exports two definitions with this name. Import it from
the module that defines the one you want.

### `T-METHOD-MISMATCH`

An interface gives a method a default body, and the body does not have the type that
the method is declared with, as in `area : a -> Int` followed by `area _ = "none"`.
Correct one of the two lines. A wrong body in an `impl` is reported as
[`T-TYPE-MISMATCH`](#t-type-mismatch).

### `T-IMPL-MISSING-REQUIRES`

An `impl` for a container needs something of its elements. `impl Display (Box a)`
can print the contents only if they can be printed, so it must say
`impl Display (Box a) requires Display a where`.

### `T-MISSING-SUPER-IMPL`

The interface requires another one: a type that implements `Ord` must also implement
`Eq`. Add the missing `impl`, or derive both: `deriving (Eq, Ord)`.

### `T-IMPL-TOO-SPECIFIC`

The header says the `impl` works for every `a`, while the body handles one type only.
Write that type in the header, as in `impl Sizer (Box String)`, or make the body
general.

### `T-IMPL-KIND-MISMATCH`

The interface is for types that carry an effect row, like `Async`, and the type in the
header has no parameter for one, or already has it filled in. Write the type's name
without arguments, and give the type an `(e : Effect)` parameter if it lacks one.

### `T-CYCLIC-SUPERINTERFACE`

Each of these interfaces has a `requires` that leads back to itself, so no type could
ever implement the first of them. Remove the `requires` from the interface that can do
without it.

### `T-REQUIRES-CYCLE`

To use this `impl` the compiler needs a second one, and that one needs the first.
Look at the `requires` of the `impl` that the message names and remove the condition
that leads back.

### `T-REQUIRES-DEPTH`

Each `requires` asks for an `impl` at a larger type than the one before, so the
search does not end. A `requires` should ask about a part of the type, such as its
elements.

## Records and Fields

### `T-UNKNOWN-FIELD`

The record has no field with this name.

```medaka-nocheck: T-UNKNOWN-FIELD
main =
  let names = ["Ada", "Grace"]
  println names.length
```

Here the value is not a record at all. Values have no methods; `length` is a
function:

```medaka
main =
  let names = ["Ada", "Grace"]
  println (length names)
```

### `T-MISSING-FIELD`

Every field is given when a record is built.

```medaka-nocheck: T-MISSING-FIELD
data User = User { name : String, email : Option String }

main =
  let u = User { name = "Ada" }
  println u.name
```

A value that may be absent is an `Option`, and its absence is written out:

```medaka
data User = User { name : String, email : Option String }

main =
  let u = User { name = "Ada", email = None }
  println u.name
```

### `R-FIELD-NOT-IN-RECORD`

The record is built or matched with a field that belongs to another record type. The
help line lists the fields this one has.

### `T-UNKNOWN-RECORD`

The pattern has braces after a constructor whose fields have no names.

```medaka-nocheck: T-UNKNOWN-RECORD
data Shape = Circle Int | Dot

isRound : Shape -> Bool
isRound s = match s
  Circle { ... } => True
  Dot => False

main = println (isRound (Circle 3))
```

Write a pattern for each field, here `_`:

```medaka
data Shape = Circle Int | Dot

isRound : Shape -> Bool
isRound s = match s
  Circle _ => True
  Dot => False

main = println (isRound (Circle 3))
```

### `T-REPEATED-FIELD`

A field appears twice between the same braces. This happens when a line is copied and
its name is left unchanged: check whether the second one was meant for another field,
and delete it otherwise.

### `T-AMBIGUOUS-FIELD`

Several record types have this field, and the type of the value is not known yet.
Annotate the parameter in the function's signature, or the value on the spot:
`(r : Row).size`.

### `T-ABSTRACT-FIELD`

The type's module exports it without its fields. Use the functions the module
provides, or declare the type `public export data` there.

### `T-FIELD-NOT-IN-ALL-CTORS`

`.x` works on a type with several constructors only if each of them has an `x`. Use a
`match`, and read the field in the arm of a constructor that has it.

### `T-FIELD-POSITION-DIFFERS`

The constructors of the type all have the field, but not at the same position. Put it
in the same place in each, or match on the constructor.

### `T-FIELD-TYPE-DIFFERS`

Two constructors of the type give the field different types, so `.x` would have no
single type. Use a `match` with an arm for each constructor.

### `T-UPDATE-MULTI-CTOR`

`{ r | x = 1 }` needs to know which constructor to rebuild, and the type has more
than one. Match first, and build the new value in the arm.

### `T-VARIANT-UPDATE-BASE`

`Circle { s | r = 2 }` is allowed only when `s` is known to be a `Circle`. Name the
value in a pattern for that constructor:
`s@(Circle { ... }) => Circle { s | r = 2 }`. The three dots are part of the syntax.

## Effects

[Effects I](../advanced/effects-1-rows.md) introduces the `<...>` in types. Leaving
out a signature lets the compiler work out the effects for you.

### `T-EFFECT-LEAK`

A function does something its signature does not mention. A signature without `<...>`
says the function has no effects at all.

```medaka-nocheck: T-EFFECT-LEAK
double : Int -> Int
double n =
  println "doubling \{n}"
  n * 2

main = println (double 4)
```

Name the effect before the result type, or take the `println` out:

```medaka
double : Int -> <Stdout> Int
double n =
  println "doubling \{n}"
  n * 2

main = println (double 4)
```

### `T-EFFECT-LAUNDER`

The function runs a callback that may have effects, and its own type does not say
so.

```medaka-nocheck: T-EFFECT-LAUNDER
twice : (Int -> <e> Unit) -> Unit
twice f =
  f 1
  f 2

main = twice println
```

Repeat the callback's `<e>` on the function's own arrow:

```medaka
twice : (Int -> <e> Unit) -> <e> Unit
twice f =
  f 1
  f 2

main = twice println
```

### `T-TOPLEVEL-EFFECT`

Top-level values are computed before `main` starts, and may not read or print
anything.

```medaka-nocheck: T-TOPLEVEL-EFFECT
home = getEnv "HOME"

main = println (debug home)
```

Make it a function of `()`, which runs when it is called:

```medaka
home : Unit -> <Env "HOME"> Option String
home () = getEnv "HOME"

main = println (debug (home ()))
```

### `T-EFFECT-ARG-UNCOVERED`

The signature gives a callback both a label and a variable, `<Stdout | e>`, while the
function's own row has `e` alone. Running the callback prints, so the function prints
too: write `<Stdout | e>` on its arrow as well.

### `T-EFFECT-UNDETERMINED`

An effect variable appears only in the result of a method, so no caller can say what
it is. Write the actual effect, `<Stdout>`, or take a callback that carries the
variable.

### `T-EFFECT-KIND-MISMATCH`

An effect row stands where a type belongs, or the other way round. This also happens
when one letter is used for both in a signature: in `<a> a` they need two names.

### `T-EFFECT-PARAM-VARIANCE`

Two function types inside a larger type must have the same effects, and they differ.
Wrapping the function in a lambda at the place where it is used, `(s => f s)`, gives
it the type that is needed.

### `T-EFFECT-INDEX-MISMATCH`

A type such as `Async <Stdout> Unit` carries a row, and two of them must agree
exactly. Write the same row in both, or a variable: `<Stdout | e>`. See
[Effects VI](../advanced/effects-6-indexed.md).

### `T-EFFECT-INDEX-EAGER`

The method promises to keep the effects inside the value it returns, and its body
performs them straight away. Delay them inside the returned value, or put the effect
on the method's arrow.

## Authorities

An effect can name what it applies to, as in `<FileRead "config/*">`. These errors
come from such names, which [Effects IV](../advanced/effects-4-authority.md)
explains.

### `T-AUTHORITY`

The function touches something outside what its signature allows: another path,
another host, or any value where the caller is supposed to choose. Use the argument
that the signature names, or widen the row, for example from `<FileRead p>` to
`<FileRead>`.

### `R-UNBOUND-AUTHORITY`

A row such as `<FileRead path>` mentions `path`, and no argument before it has that
name. Name the argument in the same signature:
`(path : String) -> <FileRead path> String`. If the row comes from another function's
signature, its name has to change to the one used here.

### `R-MISPLACED-AUTHORITY-BINDER`

`(path : String)` gives an argument a name, and here it stands where there is no
argument, for instance inside another type: `List (path : String)`. Write the type
alone there, `List String`.

### `T-AUTHORITY-BINDER`

The row names an argument whose type is not `String`, as in
`(n : Int) -> <FileRead n> Unit`. Paths, hosts and the names of environment variables
are text. Pass the text itself as an argument, or write the label alone,
`<FileRead>`.

### `T-AUTHORITY-DOMAIN`

One argument is named in the rows of two effects that read it differently, for
instance as the path of a file and as the name of an environment variable. Give the
function two arguments, one for each effect.

### `T-EFFECT-PARAM`

The text given to the label is not in a form it accepts. `*` may only be the last
character of a path pattern, `"logs/*"`, and a label that takes a set is written
`<Env {"HOME", "PATH"}>`.

### `T-AUTHORITY-PATTERN`

The type stands for everything in a directory, and it was given the path of one file,
such as `"data/log.txt"`. Write the pattern of the directory, `"data/*"`.

### `T-AUTHORITY-KIND`

A name that stands for a type is used as an authority, or the other way round. In the
usual case a `data` type carries a path and its declaration does not say so:

```medaka-nocheck: T-AUTHORITY-KIND
import fs.{readFile}
import io_error.{IoError}

data Config p = Config String

load : Config p -> <FileRead p> Result IoError String
load (Config path) = readFile path

main = println (debug (load (Config "config/port")))
```

Declare `p` as an authority, and tie the text in the field to it with `@p`:

```medaka
import fs.{readFile}
import io_error.{IoError}

data Config (p : Authority FileRead) = Config (String @p)

load : Config p -> <FileRead p> Result IoError String
load (Config path) = readFile path

main = println (debug (load (Config "config/port")))
```

### `T-AUTHORITY-INDEX-MISMATCH`

Two types have to be equal and differ in the path, host or name that they carry, as
`Handle "a/*"` and `Handle "b/*"` do. This happens in a list of handles, and in a
function whose signature writes one fixed path. In a signature, a variable accepts
any of them: `Handle p`.

### `T-AUTHORITY-ESCAPE`

`AnySetting` below hides which environment variable its content is about. An arm that
matches on it can use the content, and a value whose type depends on the hidden name
cannot leave the arm.

```medaka-nocheck: T-AUTHORITY-ESCAPE
data Setting (p : Authority Env) = Setting (String @p)

data AnySetting = AnySetting (p : Authority Env) (Setting p)

settingName : Setting p -> String
settingName (Setting name) = name

label : AnySetting -> String
label any =
  let setting = match any
    AnySetting s => s
  settingName setting

main = println (label (AnySetting (Setting "HOME")))
```

Finish the work inside the arm, so that only the `String` leaves it:

```medaka
data Setting (p : Authority Env) = Setting (String @p)

data AnySetting = AnySetting (p : Authority Env) (Setting p)

settingName : Setting p -> String
settingName (Setting name) = name

label : AnySetting -> String
label any = match any
  AnySetting s => settingName s

main = println (label (AnySetting (Setting "HOME")))
```

If the value itself has to be returned, return it as an `AnySetting`.

### `T-AUTHORITY-EXISTENTIAL-SCOPE`

This type hides which path or host its value is for. A field whose function takes that
value cannot be read with `job.run`, and a `let` cannot take the value apart. Use a
`match` with a pattern, and call the function in its arm:

```medaka
data Job =
  Job (p : Authority Env) { name : String @p, run : String @p -> String }

start : Job -> String
start job = match job
  Job { name, run } => run name

main = println (start Job { name = "HOME", run = n => "reading \{n}" })
```

An update such as `{ job | name = "PATH" }` is refused for the same reason. Give new
values to all the fields that mention the hidden one.

### `T-AUTHORITY-PHANTOM-EXPORT`

Another module could use this public constructor to claim an authority it was never
given, because no field holds a value to prove it. Export the type without its
constructors, or add a field of type `String @p`.

### `T-EXPORT-UNSOLVED-AUTHORITY`

The type of an exported definition contains a path, host or name that nothing in this
module decides. Give the definition a type signature that writes it, for example
`Handle "data/*"`.

### `T-FILE-BOUND-VALUE`

A function that may read one file was put in a list whose type allows a whole
directory. The files a function may touch are also checked while the program runs, and
the limit of a function cannot change once it is inside a list, a tuple or another
function's argument.

```medaka-nocheck: T-FILE-BOUND-VALUE
import fs.{readFile}
import io_error.{IoError}

loadPort : Unit -> <FileRead "config/port"> Result IoError String
loadPort () = readFile "config/port"

loaders : List (Unit -> <FileRead "config/*"> Result IoError String)
loaders = [loadPort]

main = println (length loaders)
```

Give the function the limit of the list before it goes in. The shortest way is to write
that limit in its signature:

```medaka
import fs.{readFile}
import io_error.{IoError}

loadPort : Unit -> <FileRead "config/*"> Result IoError String
loadPort () = readFile "config/port"

loaders : List (Unit -> <FileRead "config/*"> Result IoError String)
loaders = [loadPort]

main = println (length loaders)
```

If the function is not yours to change, annotate it in the list:
`[(loadPort : Unit -> <FileRead "config/*"> Result IoError String)]`.

### `W-AUTHORITY-WHOLE-LABEL`

A warning: the compiler cannot tell which path this text is, so the function is
recorded as reaching every path. Name the argument in the signature if you want a
narrower row.

## Foreign Functions

[Foreign functions](../advanced/foreign-functions.md) describes `extern`
declarations.

### `T-FFI-UNLABELLED`

An `extern` must show in its type that it leaves Medaka. Add the `FFI` effect before
the result: `extern cabs : Int -> <FFI "c"> Int`.

### `T-FFI-NO-HOST`

`FFI` is given without the language that the function is written in, which is `"c"` or
`"js"`. A library follows it after a slash: `<FFI "c/libm">`.

### `T-FFI-UNBOUND-HOST`

The type names a language that has no `bind` line. An `extern` with no `bind` lines
calls the C function of its own name. For JavaScript, or once you write any `bind`
line, each language in the type needs its own: an indented `bind c "the_symbol"` or
`bind js "theName"` under the declaration.

### `T-FFI-UNNAMED-HOST`

An `extern` has a `bind` line for a language that its type does not mention, such as
`bind js` under a type with `<FFI "c">`. Add the language to the row,
`<FFI "c", FFI "js">`, or delete the line.

### `T-FFI-UNKNOWN-HOST`

The word after `bind` is the language the function is written in, and only `c` and
`js` are supported. For a library in C++ or Rust, export the function with a C
interface and bind it with `c`.

### `T-FFI-DUPLICATE-HOST`

An `extern` has two `bind c` lines or two `bind js` lines. Each language gets one
name. If the two lines name two functions, write an `extern` for each.

### `T-FFI-C-SYMBOL`

The text after `bind c` has to be the bare name of the C function, such as `"cos"`.
Common mistakes are the library in front of it, `"libm.cos"`, which belongs in the row
as `<FFI "c/libm">`, and the parameters behind it, `"cos(double)"`.

### `T-FFI-JS-NAME`

The name after `bind js` has to be a JavaScript identifier. `fetch-text` is not one,
because of the hyphen.

### `T-FFI-NONCROSSABLE`

Only simple types can be passed to a foreign function: numbers, `Bool`, `Char`,
`String`, `Unit` and `Array Int`. Convert a `List`, an `Option` or a record before
the call, or split it into several arguments.

### `T-FFI-NULLARY`

A foreign declaration is always a function. For a C function without parameters
write `extern now : Unit -> <FFI "c"> Int` and call `now ()`.

### `T-FFI-EARLY-ROW`

The effect is written on an arrow before the last. The foreign function runs when it
has all its arguments, so the row goes there: `Int -> Int -> <FFI "c"> Int`.

### `T-FFI-IO-ROW`

`IO` stands for whichever effects a target allows, which says too little about a
foreign function. List the effects it has.

### `T-FFI-RESERVED-NAME`

Symbols that start with `mdk_` belong to Medaka's runtime. Give the C function another
name, in its source and in the `bind c` line.

### `T-FFI-SYMBOL-SIGNATURE`

Two `extern` declarations bind the same C function and give it different types. Compare
both with the function's declaration in the C header, and correct the one that
disagrees.

### `R-EXTERN-WITH-BODY`

An `extern` declares a function that is written in another language, and this file also
defines a function with that name. If the Medaka version is meant to replace the
foreign one, delete the `extern`. To keep both, give the definition another name.

## Targets and Policies

### `T-TARGET-CAPABILITY`

The program does something that the chosen target does not allow, such as opening a
network connection in a browser. The message shows the chain of calls that reaches
it. Choose another `--target`, or remove the call.

### `T-TARGET-NOT-PROVIDED`

A built-in function that the program reaches does not exist on this target.
[Engines and targets](../advanced/engines-and-targets.md) lists the differences.

### `T-TARGET-NO-BINDING`

The program calls a foreign function that is not available on this target. A native
program can call C functions, and one for the browser can call JavaScript functions.
Add a `bind` line for the other language if the function exists there too, or build
for the target whose language the `extern` already names.

### `T-RUN-POLICY`

The program needs more than the file given to `medaka run --policy` grants, so it was
not started. Extend the policy if you trust the program with that.

### `E-MAIN-ASYNC-PAYLOAD`

In the playground, an asynchronous `main` must have the type `Async <...> Unit`.
Print the result inside the program.

## Warnings

### `W-NONEXHAUSTIVE`

Some value has no arm in this `match`, or the pattern of a `let` can fail. The
program stops with [`E-NONEXHAUSTIVE-MATCH`](#e-nonexhaustive-match) or
[`E-LET-REFUTE`](#e-let-refute) if it meets one.

```medaka-nocheck: W-NONEXHAUSTIVE
import list.{head}

main = match head [3, 1, 2]
  Some x => println x
```

The message names what is missing:

```medaka
import list.{head}

main = match head [3, 1, 2]
  Some x => println x
  None => println "empty"
```

### `W-NONEXHAUSTIVE-CLAUSES`

A function is written in several clauses, and some argument fits none of them. The
program stops with [`E-NONEXHAUSTIVE-MATCH`](#e-nonexhaustive-match) if it is called
with one. It appears most often after a constructor is added to a type.

```medaka-nocheck: W-NONEXHAUSTIVE-CLAUSES
data Shape = Circle Int | Square Int

area : Shape -> Int
area (Circle r) = 3 * r * r

main = println (area (Circle 2))
```

```medaka
data Shape = Circle Int | Square Int

area : Shape -> Int
area (Circle r) = 3 * r * r
area (Square s) = s * s

main = println (area (Circle 2))
```

### `W-GUARD-INEXHAUSTIVE`

No guard is certain to hold. The compiler does not reason about conditions, so it
warns even when they cover every number.

```medaka-nocheck: W-GUARD-INEXHAUSTIVE
sign : Int -> String
sign n
  | n > 0 = "positive"
  | n < 0 = "negative"

main = println (sign 3)
```

```medaka
sign : Int -> String
sign n
  | n > 0 = "positive"
  | n < 0 = "negative"
  | otherwise = "zero"

main = println (sign 3)
```

### `W-UNREACHABLE-ARM`

An earlier arm already accepts everything this one would. Look for a lower-case name
where a constructor was intended: a name matches any value.

```medaka-nocheck: W-UNREACHABLE-ARM
data Level = Low | High

name : Level -> String
name level = match level
  low => "low"
  High => "high"

main = println (name High)
```

```medaka
data Level = Low | High

name : Level -> String
name level = match level
  Low => "low"
  High => "high"

main = println (name High)
```

### `W-UNREACHABLE-CLAUSE`

An earlier clause of the function accepts these arguments. Clauses are tried from the
top, so put `fact 0 = 1` above `fact n = ...`.

### `W-UNREACHABLE-ALT`

In a pattern such as `"a" | "b"`, one alternative can never be the one that matches: an
earlier arm already accepts it, or it is written twice. Delete that alternative, or
correct it if another value was meant.

### `W-MAIN-SHAPE`

`main` is a value, so it takes no `()`, and if it is asynchronous it produces `Unit`.
`medaka run` and `medaka build` report this as an error.

```medaka-nocheck: W-MAIN-SHAPE
main () = println "hello"
```

```medaka
main = println "hello"
```

### `W-MAIN-MISSING`

`medaka run` and `medaka build` need a definition named `main`. A file meant for
other modules to import does not; give `run` the file that has it.

```medaka-nocheck: W-MAIN-MISSING
greet : String -> String
greet name = "hello, \{name}"
```

```medaka
greet : String -> String
greet name = "hello, \{name}"

main = println (greet "Ada")
```

### `W-PRELUDE-METHOD-SHADOW`

An interface method has the name of a function that every module gets from `core`,
such as `count`. In this module the short name now means the method. Rename the
method if you use both.

### `W-INCOMPARABLE-IMPLS`

Two impls overlap and neither is more specific. Nothing is wrong until some type
matches both; then it is
[`T-AMBIGUOUS-INSTANCE`](#t-ambiguous-instance).

### `W-PACKAGE-OVERRIDE`

A dependency asked for one version of a package, and your own `medaka.toml` chose
another. This is a note about which one is used.

## Building

### `B-FFI-LIB-NOT-FOUND`

The linker could not find a C library that the program or one of its packages
declares. Install its development package, or give the directory that holds it under
`[foreign-libraries]` in your `medaka.toml`. The message has the line to write.

### `R-BUILD-FAILED`

The program passed every check and `medaka build --json` failed in a later step. The
message is the output of that step, often the C compiler's or the linker's.

### `W-BINDING-NOT-SUPPLIED`

`medaka build --target wasmgc/edge` writes the JavaScript file that starts the program.
That file passes no JavaScript functions to it, so an extern with a `bind js` clause
fails when it is called. Write the starting file yourself and call `run({ bindings })`.

### `W-FFI-LIB-DIR-UNUSED`

A dependency names a directory for a C library. Only the directories in your own
`medaka.toml` are searched, and the message gives the line to copy there.

### `W-KEEP-IR-FAILED`

The program was built, but the copy of the intermediate code requested with
`--keep-ir` could not be written. Check that the directory exists and is writable.

### `W-REGION-SITE-UNKNOWN`

A function listed for region allocation does not exist in the program. Correct its
name in the `.regions.toml` file or the `--regions` option.

## Running the Program

These stop the program. None of them can be caught: test for the case first, or call a
function that returns an `Option`. The exit status is 1, except that a compiled program
exits with 134 after [`E-STACK-OVERFLOW`](#e-stack-overflow) and with 139 after
[`E-FATAL-SIGNAL`](#e-fatal-signal).

### `E-INDEX-OOB`

`xs[i]` was asked for a position the list, array or string does not have. Positions
start at 0, so the last one is `length xs - 1`.

```medaka-nocheck: E-INDEX-OOB
main =
  let xs = [10, 20, 30]
  println xs[3]
```

`get` returns an `Option`:

```medaka
import list.{get}

main =
  let xs = [10, 20, 30]
  match get 3 xs
    Some x => println x
    None => println "no fourth element"
```

### `E-SLICE-OOB`

A slice `xs.[a..b]` reaches past the end. `take` and `drop` accept any count and
return what there is.

### `E-DIV-ZERO`

An `Int` was divided by zero. An average over an empty list is the classic case.

```medaka-nocheck: E-DIV-ZERO
average : List Int -> Int
average xs = sum xs / length xs

main = println (average [])
```

```medaka
average : List Int -> Option Int
average [] = None
average xs = Some (sum xs / length xs)

main = println (average [])
```

### `E-MOD-ZERO`

The number on the right of `%` was zero. It is often the length of an empty list, as in
`players[turn % length players]`, which picks the next player in a circle. Check for
the empty list first.

### `E-INT-OVERFLOW`

The result of an `Int` calculation does not fit in 63 bits. Medaka stops here where
many languages would continue with a wrong number.

```medaka-nocheck: E-INT-OVERFLOW
main = println (product [1..=25])
```

A `Float` holds far larger numbers, rounded to about 16 digits:

```medaka
main = println (product (map intToFloat [1..=25]))
```

If the large value is itself the mistake, compare with `intMaxBound` before you
calculate.

### `E-NONEXHAUSTIVE-MATCH`

A value reached a `match`, a function or a set of guards with no case for it. `check`
warned about the place with [`W-NONEXHAUSTIVE`](#w-nonexhaustive) or a similar code.

```medaka-nocheck: E-NONEXHAUSTIVE-MATCH
label : Int -> String
label n = match n
  1 => "one"
  2 => "two"

main = println (label 3)
```

```medaka
label : Int -> String
label n = match n
  1 => "one"
  2 => "two"
  _ => "many"

main = println (label 3)
```

### `E-LET-REFUTE`

`let (Some x) = ...` met a value of another shape, here `None`. Use `match` with an
arm for each case.

### `E-VARIANT-UPDATE`

An update `Circle { s | r = 2 }` was applied to a value built with another
constructor. Match on the value and update it only in the arm for that constructor.

### `E-PANIC`

The program, or a library function it called, gave up with `panic` and the message
shown. If the failure is something a caller should deal with, such as bad input,
return a `Result` in its place.

```medaka-nocheck: E-PANIC
port : String -> Int
port text = match text
  "http" => 80
  _ => panic "unknown service \{text}"

main = println (port "gopher")
```

```medaka
port : String -> Result String Int
port text = match text
  "http" => Ok 80
  _ => Err "unknown service \{text}"

main = match port "gopher"
  Ok n => println n
  Err message => println message
```

### `E-STACK-OVERFLOW`

Calls were nested too deeply. Either a recursive function never reaches its last
case, or each call waits for the next one's result and there are very many of them.

```medaka-nocheck: E-STACK-OVERFLOW
count : Int -> Int
count n = if n == 0 then 0 else 1 + count (n - 1)

main = println (count 100000000)
```

When the recursive call is the last thing a function does, it uses no stack. Carry
the result along in a parameter:

```medaka
count : Int -> Int -> Int
count n acc = if n == 0 then acc else count (n - 1) (acc + 1)

main = println (count 100000000 0)
```

### `E-OUT-OF-MEMORY`

The system refused to give the program more memory. Look for a list that is kept
while it grows, or a whole file read at once that could be read line by line.

### `E-STDIN-READ`

Reading standard input failed, for example because it is a directory or was closed.
Reaching the end of the input is not an error.

### `E-STDOUT-WRITE`

Output was lost, usually because the disk is full. It is reported when the program
ends.

### `E-FATAL-SIGNAL`

A compiled program was stopped by the system with an invalid memory access. Suspect
the C code it calls through `extern` first. Without any, please report it as a
compiler bug.

### `E-WASM-NO-BINDING`

The program called a built-in function that the WebAssembly host does not provide.
Build it for a native target, or avoid the call there.
