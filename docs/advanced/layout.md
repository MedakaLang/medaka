# Layout: How Indentation Is Read

The guide's [first chapter](../guide/01-quick-start.md) said that indentation is
the syntax and left it there, because most code follows the obvious pattern: a
block's lines start in the same column, and a nested block starts further right.
This chapter states the actual rule. It is short, and knowing it explains every
layout error you are likely to see, including the ones that do not mention
indentation.

`medaka fmt` produces one canonical layout, and you can let it make most of these
decisions for you. The rule still matters when you are typing, when you are
reading an error, and when a line you meant as a statement turns out to be an
argument.

## One rule: compare the line with its block

Every block has a column, the column its first line starts in. The top level of
a file is a block at column 0. When the compiler reaches a new line, it compares
the column of that line's first token with the column of the block it is in.
There are three outcomes.

**The same column: the next item.** The line is the next statement, the next
`match` arm, the next definition.

**Further left: the block is over.** The line closes the current block, and every
enclosing block that started to its right. It has to land exactly on the column
of a block that is still open. A line that stops between two of them belongs
nowhere:

```
error: layout.mdk:2:2: unexpected `where`; this line is indented to column 2, which matches no enclosing block [P-PARSE]
  |
2 |   where
  |   ^
```

**Further right: it depends on the line above.** A deeper line either opens a new
block or continues the line before it. Which one is decided by how the previous
line ended and how the new line begins, and the rest of this chapter is about
that decision.

Blank lines and lines holding only a comment are skipped entirely. A comment at
column 0 in the middle of an indented block does not close it.

## What opens a block

A deeper line opens a block when the line above it stopped somewhere an
expression cannot stop. Ending a line with `=`, `=>`, `then`, `else`, `do` or
`where` leaves it waiting for something, and the deeper line is the start of what
it was waiting for:

```medaka
describe : Option Int -> <IO> Unit
describe value = match value
  Some n =>
    let doubled = n * 2
    if doubled > 10 then
      println "twice \{n} is \{doubled}"
      println "that is a lot"
    else
      println "twice \{n} is only \{doubled}"
  None => println "nothing"

main =
  describe (Some 6)
  describe None
```

```medaka-expect
twice 6 is 12
that is a lot
nothing
```

The `=` after `main` opens its body, a block of two statements. The `=>` after
`Some n` opens that arm's body, and `then` and `else` each open a block of their
own. Each block ends when a line returns to a column further left: the `else`
closes the `then` block, and `None` closes everything the first arm opened.

`match` is the one case that needs no line-ending token. A line containing
`match` makes the deeper lines that follow its arms, so `match value` can end
with the value being matched.

## What continues a line

A deeper line that follows a complete expression does not open a block. It
continues the expression, in one of three ways. `medaka fmt` uses all three when a
line is too long to fit:

```medaka
data Expense = { payee : String, amount : Float, category : String }

ledger : List Expense
ledger = [
  Expense { payee = "Cafe Fish", amount = 4.0, category = "food" },
  Expense { payee = "Landlord", amount = 1200.0, category = "housing" },
  Expense { payee = "Bookshop", amount = 18.0, category = "books" },
]

describe : String -> Float -> String -> String -> String
describe payee amount category note =
  "\{payee}: \{amount} (\{category}) \{note}"

main =
  let foodTotal =
    ledger
      |> filter (e => e.category == "food")
      |> map (e => e.amount)
      |> fold (+) 0.0
  let withFees =
    foodTotal
      + foodTotal * 0.5
      + foodTotal * 0.25
      + foodTotal * 0.125
      + 1.0
      + 0.5
  println
    (describe
      "Cafe Fish and Sons, Limited"
      withFees
      "food and drink"
      "reimbursed in the next cycle")
```

```medaka-expect
Cafe Fish and Sons, Limited: 9.0 (food and drink) reimbursed in the next cycle
```

**A line that begins with a binary operator** continues the line above. That is
the pipeline under `foodTotal` and the sum under `withFees`. The operators that
do this are `|>`, `>>`, `<<`, `&&`, `||`, `++`, `::`, the comparisons, and the
arithmetic operators.

**A line that ends with a binary operator** is continued by the line below. You
can write `1 +` and put `2` on the next line. The formatter prefers the leading
form, so you will mostly see this one in code that has not been formatted.

**A line that begins with something that can be an argument** becomes one more
argument to the expression above. This is how the call to `describe` is spread
over five lines: `describe` ends a complete expression, each deeper line starts
with a string or a name, and so each is applied as the next argument. A name, a
literal, a constructor, and an opening bracket all count.

The third rule is the one to remember, because it applies whether or not you
meant it.

## When a statement becomes an argument

Indent a statement one space too far, and it follows a complete expression and
begins with a name. By the third rule it is an argument:

```medaka-nocheck: the program is refused, and the diagnostic is what the example is for
main =
  println "one"
   println "two"
```

```
error: layout.mdk:2:2: `println` takes 1 argument but is applied to 2 [T-NOT-A-FUNCTION]
  |
2 |   println "one"
  |   ^
```

The program was read as `println "one" println "two"`. The message is about the
first `println`, on the line above the one that is wrong, and it says nothing
about indentation. A second error about an ambiguous `Display` usually follows
it, for the same reason.

The same thing happens after a `let`. Here the stray line is added to the value
being bound:

```
error: layout.mdk:3:17: this expression has type String and is not a function; it cannot be applied to an argument [T-NOT-A-FUNCTION]
  |
3 |   let greeting = "hello"
  |                  ^
  help: this is a value, not a function; remove the argument
```

When an error says a function has too many arguments, or that a value is being
applied, and the call on that line looks right, look at the next line's
indentation.

A line that is too far *left* fails differently. It closes the block it was
meant to be in, so the names that block defined are gone:

```medaka-nocheck: the program is refused, and the diagnostic is what the example is for
main =
  let n = 3
  if n > 2 then
    let m = n * 2
    println m
  println m
```

```
error: layout.mdk:6:10: unbound variable `m` [R-UNBOUND]
  |
6 |   println m
  |           ^
```

The last line is back in `main`'s block, where `m` does not exist. This is the
"unbound variable for a name you can plainly see" that the guide warns about.

## A minus sign at the start of a line

`-` is both the subtraction operator and the sign of a negative number, so a line
that begins with one is read by its spacing. A `-` followed by a space is the
operator, and continues the line above. A `-` attached to what follows is a
negative number, which is not an argument and not an operator, so the line tries
to open a block where none can be:

```medaka-nocheck: the program is refused, and the diagnostic is what the example is for
main =
  let a = 10
    -3
  println a
```

```
error: layout.mdk:3:4: unexpected indentation; expected the end of the block [P-PARSE]
  |
3 |     -3
  |     ^
```

Written `- 3`, the same two lines are `10 - 3`. To pass a negative number as an
argument on its own line, put it in parentheses.

## Inside brackets

Between `(` and `)`, `[` and `]`, `[|` and `|]`, or `{` and `}`, line breaks and
indentation mean nothing. That is why a list, a record or a long parenthesized
expression can be laid out however reads best, and why the trailing commas in a
multi-line list need no special treatment.

There is one exception, so that a `match` or a multi-line lambda can be an
argument. Inside brackets, a line that contains `match` or `do`, or that ends
with a lambda's `=>`, starts a block as it would outside them:

```medaka
main =
  println (match [3, 1, 2]
    [] => "empty"
    first :: _ => "starts with \{first}")
  each
    (n =>
      let square = n * n
      println "\{n} squared is \{square}")
    [1, 2]
```

```medaka-expect
starts with 3
1 squared is 1
2 squared is 4
```

The closing bracket ends such a block, and it has to come at the end of the
block's last line. On a line of its own it is an error:

```
error: layout.mdk:4:13: unexpected line break; expected `)` [P-PARSE]
  |
4 |     None => 0
  |              ^
```

## `let … in` stays on one line

`let x = e in body` is an expression, and it is read as one when `in` is on the
same line as the binding. An `in` that starts a line of its own in the block's
column is refused:

```
error: layout.mdk:3:2: unexpected `in`; expected the end of the block [P-PARSE]
  |
3 |   in a
  |   ^
```

Inside a block there is no need for `in` at all. Put each `let` on its own line
and the bindings are visible for the rest of the block, as in every multi-line
example in the guide.

## Tabs

A tab moves to the next column that is a multiple of eight. It is not eight
spaces and it is not one. A file that indents with spaces and has one line
indented with a tab will have that line in a column you did not expect, and the
result is one of the errors above. `medaka fmt` writes spaces, and it is simplest
to do the same.

## Reading layout errors

| The compiler says | The usual cause |
|---|---|
| a function "takes N arguments but is applied to" more | the next line is indented too far, and became an argument |
| a value "is not a function; it cannot be applied" | the same, after a `let` or a literal |
| `unbound variable` for a name defined just above | the line is indented too little, and has left the block that defines the name |
| "unexpected indentation; expected the end of the block" | a deeper line that cannot continue the line above: it starts with a keyword, or with a tight `-` |
| "indented to column N, which matches no enclosing block" | a line moved left to a column where no block starts |
| "expected `:` or `=` after the definition head" | a statement moved left past the body it belongs to, and is being read as the start of a new definition |

In every one of these, the fix is to move a line, and running `medaka fmt` on the
file afterwards will confirm that the layout now says what you meant.
