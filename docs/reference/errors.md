# Error Messages

<!-- description: Every diagnostic code the Medaka compiler prints, what causes it, and what to change. -->

A message from `medaka check`, `medaka run` or `medaka build` gives the file, the
line and column, what was found, and a code in brackets:

```text
error: hello.mdk:1:7: unbound variable `printn` [R-UNBOUND]
  help: did you mean `print`?
```

Look the code up below. Lines count from 1 and columns from 0. When one mistake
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
  [`L-BAD-CHAR`](#l-bad-char),
  [`L-BAD-CHAR-LITERAL`](#l-bad-char-literal),
  [`L-BAD-ESCAPE`](#l-bad-escape),
  [`L-BAD-UNICODE-ESCAPE`](#l-bad-unicode-escape),
  [`L-BARE-UNICODE-ESCAPE`](#l-bare-unicode-escape),
  [`L-BAD-BYTE-LITERAL`](#l-bad-byte-literal),
  [`L-BYTE-LITERAL-IDENT`](#l-byte-literal-ident),
  [`L-BYTE-NON-ASCII`](#l-byte-non-ascii),
  [`L-BLOCKCOMMENT`](#l-blockcomment),
  [`L-UNTERMINATED-COMMENT`](#l-unterminated-comment),
  [`L-UNTERMINATED-STRING`](#l-unterminated-string),
  [`L-QUOTE-AFTER-BLOCK`](#l-quote-after-block),
  [`L-RAW-ENDS-EARLY`](#l-raw-ends-early),
  [`L-INT-OVERFLOW`](#l-int-overflow),
  [`L-FLOAT-OVERFLOW`](#l-float-overflow),
  [`L-MALFORMED-FLOAT`](#l-malformed-float),
  [`L-MALFORMED-RADIX`](#l-malformed-radix),
  [`L-GLUED-NUMBER`](#l-glued-number),
  [`L-HS-LAMBDA`](#l-hs-lambda),
  [`L-HS-DOLLAR`](#l-hs-dollar),
  [`L-SEMICOLON`](#l-semicolon),
  [`P-PARSE`](#p-parse),
  [`P-UNEXPECTED-EOF`](#p-unexpected-eof),
  [`P-RESERVED-KEYWORD`](#p-reserved-keyword),
  [`P-DEF-KEYWORD`](#p-def-keyword),
  [`P-FOR-WHILE`](#p-for-while),
  [`P-BRACE-BLOCK`](#p-brace-block),
  [`P-BAD-NEQ`](#p-bad-neq),
  [`P-NO-POW-OPERATOR`](#p-no-pow-operator),
  [`P-HS-OPERATOR`](#p-hs-operator),
  [`P-HS-SIG`](#p-hs-sig),
  [`P-HS-CASE`](#p-hs-case),
  [`P-OCAML-MATCH-WITH`](#p-ocaml-match-with),
  [`P-GUARD-BAR-IN-MATCH`](#p-guard-bar-in-match),
  [`P-GUARD-IF-IN-EQUATION`](#p-guard-if-in-equation),
  [`P-DO-ENDS-IN-BINDING`](#p-do-ends-in-binding),
  [`P-MISSING-WHERE`](#p-missing-where),
  [`P-WHERE-BODY-SAME-LINE`](#p-where-body-same-line),
  [`P-RAW-STRING-AFTER-DOT`](#p-raw-string-after-dot)
- [Names and Imports](#names-and-imports)
  [`R-UNBOUND`](#r-unbound),
  [`R-PRIVATE-NAME`](#r-private-name),
  [`R-MODULE-LOAD`](#r-module-load),
  [`R-FILE-NOT-FOUND`](#r-file-not-found),
  [`R-FILE-NOT-UTF8`](#r-file-not-utf8),
  [`R-IMPORT-OWN-NAME`](#r-import-own-name),
  [`R-AMBIGUOUS-OCCURRENCE`](#r-ambiguous-occurrence),
  [`R-AMBIGUOUS-CTOR`](#r-ambiguous-ctor),
  [`R-AMBIGUOUS-TYPE`](#r-ambiguous-type),
  [`R-AMBIGUOUS-INTERFACE`](#r-ambiguous-interface),
  [`R-AMBIGUOUS-EFFECT`](#r-ambiguous-effect),
  [`R-UNKNOWN-TYPE`](#r-unknown-type),
  [`R-UNKNOWN-CTOR`](#r-unknown-ctor),
  [`R-UNKNOWN-INTERFACE`](#r-unknown-interface),
  [`R-UNKNOWN-EFFECT`](#r-unknown-effect),
  [`R-BARE-CTOR-IMPORT`](#r-bare-ctor-import),
  [`R-NO-EXPORTED-CTORS`](#r-no-exported-ctors),
  [`R-ABSTRACT-CTOR-IMPORT`](#r-abstract-ctor-import),
  [`R-NEWTYPE-CTOR-PRIVATE`](#r-newtype-ctor-private),
  [`R-EFFECT-LABEL-NO-MEMBERS`](#r-effect-label-no-members),
  [`R-DUPLICATE-REEXPORT`](#r-duplicate-reexport),
  [`R-PRIVILEGED-REEXPORT`](#r-privileged-reexport),
  [`R-TEST-MODULE-IMPORT`](#r-test-module-import),
  [`R-PACKAGE-MANIFEST`](#r-package-manifest),
  [`R-INTERNAL-EXTERN`](#r-internal-extern),
  [`R-UNKNOWN-FIELD`](#r-unknown-field)
- [Definitions](#definitions)
  [`R-DUP-BINDING`](#r-dup-binding),
  [`R-DUPLICATE-BINDING`](#r-duplicate-binding),
  [`R-DUPLICATE-DEF`](#r-duplicate-def),
  [`R-DUPLICATE-SIGNATURE`](#r-duplicate-signature),
  [`R-ORPHAN-SIGNATURE`](#r-orphan-signature),
  [`R-CLAUSE-ARITY`](#r-clause-arity),
  [`R-DUP-BINDER`](#r-dup-binder),
  [`R-IMMUTABLE-ASSIGN`](#r-immutable-assign),
  [`R-NONREC-VALUE-LET`](#r-nonrec-value-let),
  [`T-NONREC-VALUE-LET`](#t-nonrec-value-let),
  [`T-CYCLIC-VALUE`](#t-cyclic-value),
  [`R-AS-PATTERN-MISPLACED`](#r-as-pattern-misplaced),
  [`R-OR-PATTERN-MISPLACED`](#r-or-pattern-misplaced),
  [`R-OR-PATTERN-BINDERS`](#r-or-pattern-binders),
  [`T-OR-PATTERN-BINDER-TYPES`](#t-or-pattern-binder-types),
  [`T-OR-PATTERN-TOO-MANY`](#t-or-pattern-too-many),
  [`T-MAIN-USED`](#t-main-used)
- [Types](#types)
  [`T-TYPE-MISMATCH`](#t-type-mismatch),
  [`T-NO-IMPL`](#t-no-impl),
  [`T-NOT-A-FUNCTION`](#t-not-a-function),
  [`T-AMBIGUOUS-INSTANCE`](#t-ambiguous-instance),
  [`T-MISSING-CONSTRAINT`](#t-missing-constraint),
  [`T-TYPE-TOO-GENERAL`](#t-type-too-general),
  [`T-INFINITE-TYPE`](#t-infinite-type),
  [`T-DISCARDED-VALUE`](#t-discarded-value),
  [`T-BIND-OUTSIDE-DO`](#t-bind-outside-do),
  [`T-DO-NOT-MONAD`](#t-do-not-monad),
  [`T-BANG-ON-BOOL`](#t-bang-on-bool),
  [`T-PATTERN-ARITY`](#t-pattern-arity),
  [`T-SIG-OVER-EXPANSIVE`](#t-sig-over-expansive),
  [`T-ALIAS-ARITY`](#t-alias-arity),
  [`T-RECURSIVE-ALIAS`](#t-recursive-alias),
  [`T-WRITTEN-KIND-MISMATCH`](#t-written-kind-mismatch),
  [`R-UNBOUND-TYPE-VAR`](#r-unbound-type-var),
  [`R-MISPLACED-CONTEXT`](#r-misplaced-context),
  [`T-EXPORT-OPEN-TYPE`](#t-export-open-type),
  [`T-UNROUTED-DISPATCH`](#t-unrouted-dispatch)
- [Interfaces and Impls](#interfaces-and-impls)
  [`R-CANNOT-DERIVE`](#r-cannot-derive),
  [`T-INCOMPLETE-IMPL`](#t-incomplete-impl),
  [`T-ORPHAN-IMPL`](#t-orphan-impl),
  [`T-CONFLICTING-IMPL`](#t-conflicting-impl),
  [`T-PHANTOM-METHOD`](#t-phantom-method),
  [`R-METHOD-NOT-IN-INTERFACE`](#r-method-not-in-interface),
  [`R-DEFAULT-WITHOUT-SIGNATURE`](#r-default-without-signature),
  [`R-DUPLICATE-IFACE-METHOD`](#r-duplicate-iface-method),
  [`R-DUPLICATE-METHOD-VALUE`](#r-duplicate-method-value),
  [`T-AMBIGUOUS-METHOD`](#t-ambiguous-method),
  [`T-AMBIGUOUS-REEXPORT`](#t-ambiguous-reexport),
  [`T-METHOD-MISMATCH`](#t-method-mismatch),
  [`T-IMPL-MISSING-REQUIRES`](#t-impl-missing-requires),
  [`T-MISSING-SUPER-IMPL`](#t-missing-super-impl),
  [`T-IMPL-TOO-SPECIFIC`](#t-impl-too-specific),
  [`T-IMPL-KIND-MISMATCH`](#t-impl-kind-mismatch),
  [`T-CYCLIC-SUPERINTERFACE`](#t-cyclic-superinterface),
  [`T-REQUIRES-CYCLE`](#t-requires-cycle),
  [`T-REQUIRES-DEPTH`](#t-requires-depth)
- [Records and Fields](#records-and-fields)
  [`T-UNKNOWN-FIELD`](#t-unknown-field),
  [`T-MISSING-FIELD`](#t-missing-field),
  [`R-FIELD-NOT-IN-RECORD`](#r-field-not-in-record),
  [`T-UNKNOWN-RECORD`](#t-unknown-record),
  [`T-REPEATED-FIELD`](#t-repeated-field),
  [`T-AMBIGUOUS-FIELD`](#t-ambiguous-field),
  [`T-ABSTRACT-FIELD`](#t-abstract-field),
  [`T-FIELD-NOT-IN-ALL-CTORS`](#t-field-not-in-all-ctors),
  [`T-FIELD-POSITION-DIFFERS`](#t-field-position-differs),
  [`T-FIELD-TYPE-DIFFERS`](#t-field-type-differs),
  [`T-UPDATE-MULTI-CTOR`](#t-update-multi-ctor),
  [`T-VARIANT-UPDATE-BASE`](#t-variant-update-base)
- [Effects](#effects)
  [`T-EFFECT-LEAK`](#t-effect-leak),
  [`T-EFFECT-LAUNDER`](#t-effect-launder),
  [`T-TOPLEVEL-EFFECT`](#t-toplevel-effect),
  [`T-EFFECT-ARG-UNCOVERED`](#t-effect-arg-uncovered),
  [`T-EFFECT-UNDETERMINED`](#t-effect-undetermined),
  [`T-EFFECT-KIND-MISMATCH`](#t-effect-kind-mismatch),
  [`T-EFFECT-PARAM-VARIANCE`](#t-effect-param-variance),
  [`T-EFFECT-INDEX-MISMATCH`](#t-effect-index-mismatch),
  [`T-EFFECT-INDEX-EAGER`](#t-effect-index-eager)
- [Authorities](#authorities)
  [`T-AUTHORITY`](#t-authority),
  [`R-UNBOUND-AUTHORITY`](#r-unbound-authority),
  [`R-MISPLACED-AUTHORITY-BINDER`](#r-misplaced-authority-binder),
  [`T-AUTHORITY-BINDER`](#t-authority-binder),
  [`T-AUTHORITY-DOMAIN`](#t-authority-domain),
  [`T-EFFECT-PARAM`](#t-effect-param),
  [`T-AUTHORITY-PATTERN`](#t-authority-pattern),
  [`T-AUTHORITY-KIND`](#t-authority-kind),
  [`T-AUTHORITY-INDEX-MISMATCH`](#t-authority-index-mismatch),
  [`T-AUTHORITY-ESCAPE`](#t-authority-escape),
  [`T-AUTHORITY-EXISTENTIAL-SCOPE`](#t-authority-existential-scope),
  [`T-AUTHORITY-PHANTOM-EXPORT`](#t-authority-phantom-export),
  [`T-EXPORT-UNSOLVED-AUTHORITY`](#t-export-unsolved-authority),
  [`T-FILE-BOUND-VALUE`](#t-file-bound-value),
  [`W-AUTHORITY-WHOLE-LABEL`](#w-authority-whole-label)
- [Foreign Functions](#foreign-functions)
  [`T-FFI-UNLABELLED`](#t-ffi-unlabelled),
  [`T-FFI-NO-HOST`](#t-ffi-no-host),
  [`T-FFI-UNBOUND-HOST`](#t-ffi-unbound-host),
  [`T-FFI-UNNAMED-HOST`](#t-ffi-unnamed-host),
  [`T-FFI-UNKNOWN-HOST`](#t-ffi-unknown-host),
  [`T-FFI-DUPLICATE-HOST`](#t-ffi-duplicate-host),
  [`T-FFI-C-SYMBOL`](#t-ffi-c-symbol),
  [`T-FFI-JS-NAME`](#t-ffi-js-name),
  [`T-FFI-NONCROSSABLE`](#t-ffi-noncrossable),
  [`T-FFI-NULLARY`](#t-ffi-nullary),
  [`T-FFI-EARLY-ROW`](#t-ffi-early-row),
  [`T-FFI-IO-ROW`](#t-ffi-io-row),
  [`T-FFI-RESERVED-NAME`](#t-ffi-reserved-name),
  [`T-FFI-SYMBOL-SIGNATURE`](#t-ffi-symbol-signature),
  [`R-EXTERN-WITH-BODY`](#r-extern-with-body)
- [Targets and Policies](#targets-and-policies)
  [`T-TARGET-CAPABILITY`](#t-target-capability),
  [`T-TARGET-NOT-PROVIDED`](#t-target-not-provided),
  [`T-TARGET-NO-BINDING`](#t-target-no-binding),
  [`T-RUN-POLICY`](#t-run-policy),
  [`E-MAIN-ASYNC-PAYLOAD`](#e-main-async-payload)
- [Warnings](#warnings)
  [`W-NONEXHAUSTIVE`](#w-nonexhaustive),
  [`W-NONEXHAUSTIVE-CLAUSES`](#w-nonexhaustive-clauses),
  [`W-GUARD-INEXHAUSTIVE`](#w-guard-inexhaustive),
  [`W-UNREACHABLE-ARM`](#w-unreachable-arm),
  [`W-UNREACHABLE-CLAUSE`](#w-unreachable-clause),
  [`W-UNREACHABLE-ALT`](#w-unreachable-alt),
  [`W-MAIN-SHAPE`](#w-main-shape),
  [`W-MAIN-MISSING`](#w-main-missing),
  [`W-PRELUDE-METHOD-SHADOW`](#w-prelude-method-shadow),
  [`W-INCOMPARABLE-IMPLS`](#w-incomparable-impls),
  [`W-PACKAGE-OVERRIDE`](#w-package-override)
- [Building](#building)
  [`B-FFI-LIB-NOT-FOUND`](#b-ffi-lib-not-found),
  [`R-BUILD-FAILED`](#r-build-failed),
  [`W-FFI-LIB-DIR-UNUSED`](#w-ffi-lib-dir-unused),
  [`W-KEEP-IR-FAILED`](#w-keep-ir-failed),
  [`W-REGION-SITE-UNKNOWN`](#w-region-site-unknown)
- [Running the Program](#running-the-program)
  [`E-INDEX-OOB`](#e-index-oob),
  [`E-SLICE-OOB`](#e-slice-oob),
  [`E-DIV-ZERO`](#e-div-zero),
  [`E-MOD-ZERO`](#e-mod-zero),
  [`E-INT-OVERFLOW`](#e-int-overflow),
  [`E-NONEXHAUSTIVE-MATCH`](#e-nonexhaustive-match),
  [`E-LET-REFUTE`](#e-let-refute),
  [`E-VARIANT-UPDATE`](#e-variant-update),
  [`E-PANIC`](#e-panic),
  [`E-STACK-OVERFLOW`](#e-stack-overflow),
  [`E-OUT-OF-MEMORY`](#e-out-of-memory),
  [`E-STDIN-READ`](#e-stdin-read),
  [`E-STDOUT-WRITE`](#e-stdout-write),
  [`E-FATAL-SIGNAL`](#e-fatal-signal),
  [`E-WASM-NO-BINDING`](#e-wasm-no-binding)

## Reading the File

## `L-BAD-CHAR`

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

## `L-BAD-CHAR-LITERAL`

Single quotes hold exactly one character. Text of any other length, one letter or
none included, is a `String` and takes double quotes.

```medaka-nocheck: L-BAD-CHAR-LITERAL
main = println 'hello'
```

```medaka
main = println "hello"
```

## `L-BAD-ESCAPE`

A backslash in a string starts an escape, and the character after it is not one of
`n`, `t`, `r`, `0`, `\`, `"` or `u`. Windows paths and regular expressions are the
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

## `L-BAD-UNICODE-ESCAPE`

The digits inside `\u{...}` do not name a character. They must be one or more
hexadecimal digits without separators, at most `10FFFF`, and not a surrogate
(`D800` to `DFFF`). To write a character that UTF-16 splits into two surrogates,
give its one code point, as in `\u{1F41F}`.

## `L-BARE-UNICODE-ESCAPE`

Other languages write `\u0041`. Medaka needs braces around the digits: `\u{41}`.

## `L-BAD-BYTE-LITERAL`

A byte literal such as `b'a'` holds one byte. This one has an escape that is not
valid in a byte literal; `\x` in particular takes exactly two hexadecimal digits,
`b'\x04'` rather than `b'\x4'`.

## `L-BYTE-LITERAL-IDENT`

Names may contain `'`, so `b'a'` looks like a name, but it is read as a byte
literal. Rename the variable, for example to `b_a`.

## `L-BYTE-NON-ASCII`

The character in this byte literal takes more than one byte in UTF-8. The message
lists its bytes as separate literals; use those, or use a `Char` literal if you
meant the character.

## `L-BLOCKCOMMENT`

`/* ... */` is not a comment in Medaka. Write `{- ... -}` around several lines, or
`--` before one.

## `L-UNTERMINATED-COMMENT`

A `{-` has no matching `-}` before the end of the file. Block comments nest, so a
`{-` inside the comment needs a `-}` of its own.

## `L-UNTERMINATED-STRING`

No closing `"` follows this one. A string may run over several lines, so in a file
with more strings the error can appear below the real mistake, at the last quote that
has no partner.

```medaka-nocheck: L-UNTERMINATED-STRING
main = println "hello
```

```medaka
main = println "hello"
```

## `L-QUOTE-AFTER-BLOCK`

A `"""` block ends at its first `"""`, and a fourth quote follows it. If the text
should end with a quote, write that quote as `\"`.

## `L-RAW-ENDS-EARLY`

The text of an `r#"..."#` string contains `"#`, which closed it. Open and close the
string with one more `#` than the text contains: `r##"<a href="#top">"##`.

## `L-INT-OVERFLOW`

The number does not fit its type. An `Int` has 63 bits and reaches
`4611686018427387903`. [`U64`](../stdlib/u64.md) goes to 2^64 - 1, and a `Float` holds
larger numbers approximately.

## `L-FLOAT-OVERFLOW`

The literal is larger than any finite `Float`, about `1.8e308`. Check the exponent.

## `L-MALFORMED-FLOAT`

A decimal point needs a digit on both sides: `0.5` for `.5`, and `5.0e3` for
`5.e3`.

## `L-MALFORMED-RADIX`

`_` may separate the digits of `0xFF_FF`, but it cannot come directly after the
`0x`, `0b` or `0o`.

## `L-GLUED-NUMBER`

A letter follows a number with no space, as in `10u8` or `2x`. Numbers take no type
suffix and names cannot start with a digit. For `2x` write `2 * x`; for a number of
another type, give the binding a signature.

## `L-HS-LAMBDA`

```medaka-nocheck: L-HS-LAMBDA
main = println (map (\x -> x + 1) [1, 2])
```

A lambda in Medaka has no backslash, and its arrow is `=>`:

```medaka
main = println (map (x => x + 1) [1, 2])
```

## `L-HS-DOLLAR`

There is no `$` operator. Put the argument in parentheses, `println (sum xs)`, or
pipe it, `sum xs |> println`.

## `L-SEMICOLON`

Statements are separated by line breaks. Delete the `;` and put what follows it on
its own line, with the same indentation.

## `P-PARSE`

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

## `P-UNEXPECTED-EOF`

The file ends in the middle of a definition. Look for a bracket that was never
closed, or a last line that ends with `=` or an operator.

## `P-RESERVED-KEYWORD`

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

## `P-DEF-KEYWORD`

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

## `P-FOR-WHILE`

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

## `P-BRACE-BLOCK`

Braces do not group statements. Write `then` and `else`, and indent the statements
of each branch under it.

## `P-BAD-NEQ`

"Not equal" is written `/=`, as in `n /= 0`.

## `P-NO-POW-OPERATOR`

Medaka has no `**`. Call `pow` with the base and the exponent: `pow 2 8`.

## `P-HS-OPERATOR`

The operator exists in Haskell and has another spelling here. `xs !! i` is `xs[i]`,
`m >>= f` is `andThen m f` or a `do` block, and `f <$> x` is `map f x`. The message
gives the replacement.

## `P-HS-SIG`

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

## `P-HS-CASE`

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

## `P-OCAML-MATCH-WITH`

Leave out the `with`: the arms of a `match` follow on indented lines, without a
leading `|`.

## `P-GUARD-BAR-IN-MATCH`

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

## `P-GUARD-IF-IN-EQUATION`

This is the reverse of [`P-GUARD-BAR-IN-MATCH`](#p-guard-bar-in-match): under the
head of a function each condition starts with `|`, as in `| n > 10 = "many"`.

## `P-DO-ENDS-IN-BINDING`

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

## `P-MISSING-WHERE`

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

## `P-WHERE-BODY-SAME-LINE`

A member follows `where` on the same line. Move it to the next line and indent it.

## `P-RAW-STRING-AFTER-DOT`

`p.r"x"` was meant as the field `r` of `p` applied to a string, but `r"` opens a raw
string. A space separates the two: `p.r "x"`.

## Names and Imports

## `R-UNBOUND`

Nothing in scope has this name. It may be misspelled, defined inside another
function, or exported by a library module that the file does not import. Only
[`core`](../stdlib/core.md) is available without an import.

```medaka-nocheck: R-UNBOUND
main = println (reverse [1, 2, 3])
```

The help line lists the modules that export the name. Import it from the one for
your type, here `list`:

```medaka
import list.{reverse}

main = println (reverse [1, 2, 3])
```

## `R-PRIVATE-NAME`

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

## `R-MODULE-LOAD`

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

## `R-FILE-NOT-FOUND`

The path given to `medaka` cannot be read. It is taken relative to the current
directory.

## `R-FILE-NOT-UTF8`

Source files are UTF-8. Save this one again in that encoding.

## `R-IMPORT-OWN-NAME`

The file imports a name and also defines it. Rename your definition, take the name
out of the import, or import the module under an alias and write `S.toUpper` for
its version.

## `R-AMBIGUOUS-OCCURRENCE`

Two imports bring in different definitions with this name. Rename one of them where it
is imported, `import int.{parse as parseInt}`, or qualify the use with the module's
name, `Int.parse`.

## `R-AMBIGUOUS-CTOR`

Two imported types have a constructor with this name. Import one of the modules
with an alias, `import shapes as S`, and write `S.Circle`.

## `R-AMBIGUOUS-TYPE`

The type name comes from two imported modules. An alias on either import tells them
apart, in the same way as for constructors.

## `R-AMBIGUOUS-INTERFACE`

Two modules you import each declare an interface with this name. Qualify the one you
mean with a module alias.

## `R-AMBIGUOUS-EFFECT`

An effect label has no qualified form, so an alias does not help here. Name the
label in the import of one module only, and take it out of the other.

## `R-UNKNOWN-TYPE`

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

## `R-UNKNOWN-CTOR`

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

## `R-UNKNOWN-INTERFACE`

A constraint, an `impl` or a `deriving` names an interface that is not in scope.
Haskell's `Show` is `Display` for text meant for people and `Debug` for text that
looks like source code.

## `R-UNKNOWN-EFFECT`

The label between `<` and `>` is not declared. The built-in labels are listed in
[Effects I](../advanced/effects-1-rows.md); one of your own needs a line such as
`effect Audit`, or an import from the module that has it.

## `R-BARE-CTOR-IMPORT`

Constructors are imported through their type. Write `import colors.{Color(..)}`
where the import says `Red`.

## `R-NO-EXPORTED-CTORS`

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

## `R-ABSTRACT-CTOR-IMPORT`

The import names a constructor of a type that its module exports without
constructors. As for [`R-NO-EXPORTED-CTORS`](#r-no-exported-ctors), the module has to
say `public export data`.

## `R-NEWTYPE-CTOR-PRIVATE`

The constructor of a `newtype` cannot be exported. Export a function that wraps a
value and one that unwraps it, and import those.

## `R-EFFECT-LABEL-NO-MEMBERS`

`(..)` asks for constructors, and an effect label has none. Import the label by its
name alone.

## `R-DUPLICATE-REEXPORT`

This module passes on two different definitions under one name, from two
`export import` lines. Drop one of them.

## `R-PRIVILEGED-REEXPORT`

A `foo_test.mdk` file may import the private names of `foo.mdk`, but it may not
export them again. Remove `export` from the import.

## `R-TEST-MODULE-IMPORT`

Only a test file can import a `*_test.mdk` module. Move the helper you need out of
the test into an ordinary module.

## `R-PACKAGE-MANIFEST`

A line of a `medaka.toml` is not valid: a dependency whose directory does not exist,
a package name that differs from the key, an unknown target. The message gives the
line. A dependency that has not been downloaded yet is reported here too; run
`medaka fetch`.

## `R-INTERNAL-EXTERN`

The name is a low-level primitive that the standard library is built on. Use the
library function instead. A project that must call it sets `allow-internal = true`
in its `medaka.toml`.

## `R-UNKNOWN-FIELD`

A record pattern or construction names a field that no record type in scope has.

## Definitions

## `R-DUP-BINDING`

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

## `R-DUPLICATE-BINDING`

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

## `R-DUPLICATE-DEF`

Two types, constructors or interfaces in this file share a name, or the name belongs
to a built-in type such as `Int`. Rename yours.

## `R-DUPLICATE-SIGNATURE`

The name has two type signatures. Delete the one that is out of date.

## `R-ORPHAN-SIGNATURE`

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

## `R-CLAUSE-ARITY`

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

## `R-DUP-BINDER`

A name appears twice in one parameter list or pattern. A repeated name does not test
that the two values are equal; give them two names and compare them with `==`.

## `R-IMMUTABLE-ASSIGN`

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

## `R-NONREC-VALUE-LET`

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

## `T-NONREC-VALUE-LET`

`let rec` is for functions, and this right-hand side is some other value, which would
need itself before it exists. Use plain `let`, or make it a lambda.

## `T-CYCLIC-VALUE`

A top-level value needs itself to be computed, directly or through the values the
message lists. Turn one of them into a function, or compute it from something else.

## `R-AS-PATTERN-MISPLACED`

`name@pattern` names a whole value while taking it apart. It belongs in a parameter,
a `match` pattern or the left of `<-`, and here it stands where a value is expected.

## `R-OR-PATTERN-MISPLACED`

`(a | b)` is a pattern that accepts either alternative. In an expression, "or" for
conditions is `||`.

## `R-OR-PATTERN-BINDERS`

Each alternative of an or-pattern must bind the same variables, since the code after
it can use them whichever one matched. Replace the extra variable with `_`, or write
two arms.

## `T-OR-PATTERN-BINDER-TYPES`

The alternatives of `A x | B x` give `x` different types. Write an arm for each.

## `T-OR-PATTERN-TOO-MANY`

The or-patterns in one pattern multiply out to more than 256 combinations. Match in
two steps, or test one of the parts in a guard.

## `T-MAIN-USED`

Another definition uses `main`. `main` is the program to run and has no value that
can be used. Put the shared part in a definition of its own.

## Types

## `T-TYPE-MISMATCH`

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

## `T-NO-IMPL`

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

## `T-NOT-A-FUNCTION`

A call gives more arguments than the function takes, or applies something that is
not a function. A missing operator or comma has the same effect, since `f x y` reads
as one call.

```medaka-nocheck: T-NOT-A-FUNCTION
main = println (intToString 3 4)
```

```medaka
main = println (intToString 3 ++ intToString 4)
```

## `T-AMBIGUOUS-INSTANCE`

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

## `T-MISSING-CONSTRAINT`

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

## `T-TYPE-TOO-GENERAL`

The signature uses different type variables, or a variable, where the body allows
only one type.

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

## `T-INFINITE-TYPE`

A type would have to contain itself. It happens when a function is passed to itself,
as in `f f`, or a list is added to itself as an element, `xs :: xs`. To join two
lists use `++`.

## `T-DISCARDED-VALUE`

A line in the middle of a block computes a value that nothing uses. Values are not
changed in place, so calling `sort xs` on its own line has no effect.

```medaka-nocheck: T-DISCARDED-VALUE
import list.{sort}

main =
  let xs = [3, 1, 2]
  sort xs
  println xs
```

Bind the result and use it, or write `let _ =` if you do mean to drop it:

```medaka
import list.{sort}

main =
  let xs = [3, 1, 2]
  let sorted = sort xs
  println sorted
```

## `T-BIND-OUTSIDE-DO`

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

## `T-DO-NOT-MONAD`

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

## `T-BANG-ON-BOOL`

In Medaka `!r` reads the contents of a `Ref`. The opposite of a condition is
`not done`.

## `T-PATTERN-ARITY`

A pattern gives a constructor too many or too few arguments.

```medaka-nocheck: T-PATTERN-ARITY
data Shape = Circle Int | Rect Int Int

area : Shape -> Int
area (Circle r) = 3 * r * r
area (Rect w) = w * w

main = println (area (Rect 2 3))
```

`Rect` was declared with two. Use `_` for one you do not need:

```medaka
data Shape = Circle Int | Rect Int Int

area : Shape -> Int
area (Circle r) = 3 * r * r
area (Rect w h) = w * h

main = println (area (Rect 2 3))
```

## `T-SIG-OVER-EXPANSIVE`

The definition has no parameters and its body does work, so it is computed once and
has a single type. A signature with a type variable or a constraint asks for more
than that. Write the concrete type, or add a parameter.

## `T-ALIAS-ARITY`

A `type` alias is used with more or fewer arguments than it was declared with.

## `T-RECURSIVE-ALIAS`

A `type` alias is only another name for an existing type, so it cannot mention
itself. Use `data` with a constructor for a type that contains itself.

## `T-WRITTEN-KIND-MISMATCH`

The type is written with the wrong number of arguments: `Option` where `Option Int`
is needed, or `impl Mappable (Box Int)`, where the interface wants `Box` alone.

## `R-UNBOUND-TYPE-VAR`

An interface or `impl` header uses a type variable in its `requires` clause or its
head that its own parameters do not include. Use one of the parameters, or add the
variable to them.

## `R-MISPLACED-CONTEXT`

A constraint such as `Ord a =>` goes at the very start of a signature. It cannot be
part of a type alias, a constructor's field, or a type inside another type.

## `T-EXPORT-OPEN-TYPE`

An exported value's type is not fully determined in this module, often because it is
an empty list or a `Ref None`. Give it a type signature.

## `T-UNROUTED-DISPATCH`

The compiler found no single `impl` for this use of an interface method, usually in
code where one interface depends on several type parameters. Annotate the expression
or the enclosing function with its type.

## Interfaces and Impls

## `R-CANNOT-DERIVE`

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

## `T-INCOMPLETE-IMPL`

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

## `T-ORPHAN-IMPL`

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

## `T-CONFLICTING-IMPL`

The same interface is implemented twice for types that can coincide. Keep one of the
impls, or wrap one of the types in a `newtype`.

## `T-PHANTOM-METHOD`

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

## `R-METHOD-NOT-IN-INTERFACE`

The `impl` defines something that the interface does not declare. Correct the
spelling, or move a helper function out of the `impl`.

## `R-DEFAULT-WITHOUT-SIGNATURE`

An interface gives a default body for a method without declaring its type. Put
`name : type` on the line above the default.

## `R-DUPLICATE-IFACE-METHOD`

Two interfaces in this file declare a method with one name, so a call could mean
either. Rename one.

## `R-DUPLICATE-METHOD-VALUE`

A function in this file has the same name as a method of an interface in this file.
Rename the function.

## `T-AMBIGUOUS-METHOD`

Several interfaces in scope have a method with this name, and the call does not
decide between them. Import only the one you need, or qualify it with a module
alias.

## `T-AMBIGUOUS-REEXPORT`

The module you import from re-exports two definitions with this name. Import it from
the module that defines the one you want.

## `T-METHOD-MISMATCH`

The body of a method has another type than the interface declares for it, with the
interface's parameter replaced by the type of this `impl`.

## `T-IMPL-MISSING-REQUIRES`

An `impl` for a container needs something of its elements. `impl Display (Box a)`
can print the contents only if they can be printed, so it must say
`impl Display (Box a) requires Display a where`.

## `T-MISSING-SUPER-IMPL`

The interface requires another one: a type that implements `Ord` must also implement
`Eq`. Add the missing `impl`, or derive both: `deriving (Eq, Ord)`.

## `T-IMPL-TOO-SPECIFIC`

The header says the `impl` works for every `a`, while the body handles one type only.
Write that type in the header, as in `impl Sizer (Box String)`, or make the body
general.

## `T-IMPL-KIND-MISMATCH`

The interface is for types that carry an effect row, like `Async`, and the type in the
header has no parameter for one, or already has it filled in. Write the type's name
without arguments, and give the type an `(e : Effect)` parameter if it lacks one.

## `T-CYCLIC-SUPERINTERFACE`

Interfaces require each other in a circle. Remove one of the `requires`.

## `T-REQUIRES-CYCLE`

Finding an `impl` led back to the same question, because the `requires` of the impls
involved refer to each other. Change the one that the message names.

## `T-REQUIRES-DEPTH`

Each `requires` asks for an `impl` at a larger type than the one before, so the
search does not end. A `requires` should ask about a part of the type, such as its
elements.

## Records and Fields

## `T-UNKNOWN-FIELD`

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

## `T-MISSING-FIELD`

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

## `R-FIELD-NOT-IN-RECORD`

The record is built or matched with a field that belongs to another record type. The
help line lists the fields this one has.

## `T-UNKNOWN-RECORD`

The name before `{ ... }` is not a constructor with named fields. Write its arguments
without names, or declare the fields.

## `T-REPEATED-FIELD`

One field is given twice. Keep the value you want.

## `T-AMBIGUOUS-FIELD`

Several record types have this field, and the type of the value is not known yet.
Annotate the parameter in the function's signature, or the value on the spot:
`(r : Row).size`.

## `T-ABSTRACT-FIELD`

The type's module exports it without its fields. Use the functions the module
provides, or declare the type `public export data` there.

## `T-FIELD-NOT-IN-ALL-CTORS`

`.x` works on a type with several constructors only if each of them has an `x`.
Match on the constructor first.

## `T-FIELD-POSITION-DIFFERS`

The constructors of the type all have the field, but not at the same position. Put it
in the same place in each, or match on the constructor.

## `T-FIELD-TYPE-DIFFERS`

Two constructors give the field different types, so `.x` would have no single type.
Match on the constructor.

## `T-UPDATE-MULTI-CTOR`

`{ r | x = 1 }` needs to know which constructor to rebuild, and the type has more
than one. Match first, and build the new value in the arm.

## `T-VARIANT-UPDATE-BASE`

`Circle { s | r = 2 }` is allowed only when `s` is known to be a `Circle`. Bind it in
a pattern, `s@(Circle { .. }) => Circle { s | r = 2 }`.

## Effects

[Effects I](../advanced/effects-1-rows.md) introduces the `<...>` in types. Leaving
out a signature lets the compiler work out the effects for you.

## `T-EFFECT-LEAK`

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

## `T-EFFECT-LAUNDER`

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

## `T-TOPLEVEL-EFFECT`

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

## `T-EFFECT-ARG-UNCOVERED`

The signature gives a callback both a label and a variable, `<Stdout | e>`, while the
function's result carries `e` alone. Write the label in each row that has the
variable.

## `T-EFFECT-UNDETERMINED`

An effect variable appears only in the result of a method, so no caller can say what
it is. Write the actual effect, `<Stdout>`, or take a callback that carries the
variable.

## `T-EFFECT-KIND-MISMATCH`

An effect row stands where a type belongs, or the other way round. This also happens
when one letter is used for both in a signature: in `<a> a` they need two names.

## `T-EFFECT-PARAM-VARIANCE`

Two function types inside a larger type must have the same effects, and they differ.
Wrapping the function in a lambda at the place where it is used, `(s => f s)`, gives
it the type that is needed.

## `T-EFFECT-INDEX-MISMATCH`

A type such as `Async <Stdout> Unit` carries a row, and two of them must agree
exactly. Write the same row in both, or a variable: `<Stdout | e>`. See
[Effects VI](../advanced/effects-6-indexed.md).

## `T-EFFECT-INDEX-EAGER`

The method promises to keep the effects inside the value it returns, and its body
performs them straight away. Delay them inside the returned value, or put the effect
on the method's arrow.

## Authorities

An effect can name what it applies to, as in `<FileRead "config/*">`. These errors
come from such names, which [Effects IV](../advanced/effects-4-authority.md)
explains.

## `T-AUTHORITY`

The function touches something outside what its signature allows: another path,
another host, or any value where the caller is supposed to choose. Use the argument
that the signature names, or widen the row, for example from `<FileRead p>` to
`<FileRead>`.

## `R-UNBOUND-AUTHORITY`

The row mentions a name that no argument has. Name the argument in the same
signature: `(path : String) -> <FileRead path> String`.

## `R-MISPLACED-AUTHORITY-BINDER`

`(path : String)` names an argument, so it can stand only to the left of an arrow.

## `T-AUTHORITY-BINDER`

Only a `String` can be a path, host or variable name, and the argument named here has
another type.

## `T-AUTHORITY-DOMAIN`

One name is used for two effects that read it differently, for instance as a file
path and as plain text. Take two arguments.

## `T-EFFECT-PARAM`

The text given to the label is not in a form it accepts. `*` may only be the last
character of a path pattern, `"logs/*"`, and a label that takes a set is written
`<Env {"HOME", "PATH"}>`.

## `T-AUTHORITY-PATTERN`

The type expects a pattern and was given one exact path. Write the directory's
pattern, such as `"data/*"`.

## `T-AUTHORITY-KIND`

An authority is written where a type cannot carry one, or an ordinary type stands
where an authority is needed. The message says which. Often the fix is to name the
argument on the function's own signature and refer to it as `String @path` further
in.

## `T-AUTHORITY-INDEX-MISMATCH`

Two types carry different authorities and must carry the same one, as in
`Handle "a/*"` and `Handle "b/*"`. Use one variable for both.

## `T-AUTHORITY-ESCAPE`

A value holds an authority that only the enclosing `match` arm knows, and it leaves
the arm. Finish working with it inside, or return it in the constructor it came in.

## `T-AUTHORITY-EXISTENTIAL-SCOPE`

The type hides an authority, which reading a field does not reveal. Take the value
apart with a pattern: `match job` with an arm `Job { run } => ...`.

## `T-AUTHORITY-PHANTOM-EXPORT`

Another module could use this public constructor to claim an authority it was never
given, because no field holds a value to prove it. Export the type without its
constructors, or add a field of type `String @p`.

## `T-EXPORT-UNSOLVED-AUTHORITY`

An exported definition has an authority in its type that this module leaves open. Add
a signature that names it.

## `T-FILE-BOUND-VALUE`

A function with a limited row, such as `<FileRead "cfg/*">`, was put in a list, a
tuple or another function's parameter and used there with a different limit. Annotate
it with the limit you need at the place where it is written.

## `W-AUTHORITY-WHOLE-LABEL`

A warning: the compiler cannot tell which path this text is, so the function is
recorded as reaching every path. Name the argument in the signature if you want a
narrower row.

## Foreign Functions

[Foreign functions](../advanced/foreign-functions.md) describes `extern`
declarations.

## `T-FFI-UNLABELLED`

An `extern` must show in its type that it leaves Medaka. Add the `FFI` effect before
the result: `extern cabs : Int -> <FFI "c"> Int`.

## `T-FFI-NO-HOST`

`FFI` is given without the language that the function is written in, which is `"c"` or
`"js"`. A library follows it after a slash: `<FFI "c/libm">`.

## `T-FFI-UNBOUND-HOST`

The type names a host and the declaration does not say what the function is called
there. Add an indented line, `bind c "the_symbol"`.

## `T-FFI-UNNAMED-HOST`

There is a `bind` line for a host that the type does not mention. Add the host to the
row or delete the line.

## `T-FFI-UNKNOWN-HOST`

`bind` accepts `c` and `js` only.

## `T-FFI-DUPLICATE-HOST`

The declaration has two `bind` lines for one host. Keep one.

## `T-FFI-C-SYMBOL`

The name after `bind c` is not a valid C identifier.

## `T-FFI-JS-NAME`

The name after `bind js` has to be a JavaScript identifier. `fetch-text` is not one,
because of the hyphen.

## `T-FFI-NONCROSSABLE`

Only simple types can be passed to a foreign function: numbers, `Bool`, `Char`,
`String`, `Unit` and `Array Int`. Convert a `List`, an `Option` or a record before
the call, or split it into several arguments.

## `T-FFI-NULLARY`

A foreign declaration is always a function. For a C function without parameters
write `extern now : Unit -> <FFI "c"> Int` and call `now ()`.

## `T-FFI-EARLY-ROW`

The effect is written on an arrow before the last. The foreign function runs when it
has all its arguments, so the row goes there: `Int -> Int -> <FFI "c"> Int`.

## `T-FFI-IO-ROW`

`IO` stands for whichever effects a target allows, which says too little about a
foreign function. List the effects it has.

## `T-FFI-RESERVED-NAME`

Symbols that start with `mdk_` belong to Medaka's runtime. Rename the C function.

## `T-FFI-SYMBOL-SIGNATURE`

Two declarations bind one C function with different types. Correct whichever one
disagrees with the C header.

## `R-EXTERN-WITH-BODY`

An `extern` is implemented elsewhere, and this one also has a definition in Medaka.
Delete one of the two.

## Targets and Policies

## `T-TARGET-CAPABILITY`

The program does something that the chosen target does not allow, such as opening a
network connection in a browser. The message shows the chain of calls that reaches
it. Choose another `--target`, or remove the call.

## `T-TARGET-NOT-PROVIDED`

A built-in function that the program reaches does not exist on this target.
[Engines and targets](../advanced/engines-and-targets.md) lists the differences.

## `T-TARGET-NO-BINDING`

An `extern` that the program reaches has no `bind` line for this target's language.
Add one, or choose a target of the other.

## `T-RUN-POLICY`

The program needs more than the file given to `medaka run --policy` grants, so it was
not started. Extend the policy if you trust the program with that.

## `E-MAIN-ASYNC-PAYLOAD`

In the playground, an asynchronous `main` must have the type `Async <...> Unit`.
Print the result inside the program.

## Warnings

## `W-NONEXHAUSTIVE`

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

## `W-NONEXHAUSTIVE-CLAUSES`

The same, for a function written in several clauses. It appears most often after a
constructor is added to a type.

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

## `W-GUARD-INEXHAUSTIVE`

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

## `W-UNREACHABLE-ARM`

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

## `W-UNREACHABLE-CLAUSE`

An earlier clause of the function accepts these arguments. Clauses are tried from the
top, so put `fact 0 = 1` above `fact n = ...`.

## `W-UNREACHABLE-ALT`

One alternative of an or-pattern is covered by an earlier arm, or repeats another
alternative. Delete it.

## `W-MAIN-SHAPE`

`main` is a value, so it takes no `()`, and if it is asynchronous it produces `Unit`.
`medaka run` and `medaka build` report this as an error.

```medaka-nocheck: W-MAIN-SHAPE
main () = println "hello"
```

```medaka
main = println "hello"
```

## `W-MAIN-MISSING`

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

## `W-PRELUDE-METHOD-SHADOW`

An interface method has the name of a function that every module gets from `core`,
such as `count`. In this module the short name now means the method. Rename the
method if you use both.

## `W-INCOMPARABLE-IMPLS`

Two impls overlap and neither is more specific. Nothing is wrong until some type
matches both; then it is
[`T-AMBIGUOUS-INSTANCE`](#t-ambiguous-instance).

## `W-PACKAGE-OVERRIDE`

A dependency asked for one version of a package, and your own `medaka.toml` chose
another. This is a note about which one is used.

## Building

## `B-FFI-LIB-NOT-FOUND`

The linker could not find a C library that the program or one of its packages
declares. Install its development package, or give the directory that holds it under
`[foreign-libraries]` in your `medaka.toml`. The message has the line to write.

## `R-BUILD-FAILED`

The program passed every check and `medaka build --json` failed in a later step. The
message is the output of that step, often the C compiler's or the linker's.

## `W-FFI-LIB-DIR-UNUSED`

A dependency names a directory for a C library. Only the directories in your own
`medaka.toml` are searched, and the message gives the line to copy there.

## `W-KEEP-IR-FAILED`

The program was built, but the copy of the intermediate code requested with
`--keep-ir` could not be written. Check that the directory exists and is writable.

## `W-REGION-SITE-UNKNOWN`

A function listed for region allocation does not exist in the program. Correct its
name in the `.regions.toml` file or the `--regions` option.

## Running the Program

These stop the program, which then exits with status 1. None of them can be caught;
test for the case first, or call a function that returns an `Option`.

## `E-INDEX-OOB`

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

## `E-SLICE-OOB`

A slice `xs.[a..b]` reaches past the end. `take` and `drop` accept any count and
return what there is.

## `E-DIV-ZERO`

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

## `E-MOD-ZERO`

The right-hand side of `%` was zero.

## `E-INT-OVERFLOW`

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

## `E-NONEXHAUSTIVE-MATCH`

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

## `E-LET-REFUTE`

`let (Some x) = ...` met a value of another shape, here `None`. Use `match` with an
arm for each case.

## `E-VARIANT-UPDATE`

An update `Circle { s | r = 2 }` was applied to a value built with another
constructor. Match on the value and update it only in the arm for that constructor.

## `E-PANIC`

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

## `E-STACK-OVERFLOW`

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

main = println (count 1000000 0)
```

## `E-OUT-OF-MEMORY`

The system refused to give the program more memory. Look for a list that is kept
while it grows, or a whole file read at once that could be read line by line.

## `E-STDIN-READ`

Reading standard input failed, for example because it is a directory or was closed.
Reaching the end of the input is not an error.

## `E-STDOUT-WRITE`

Output was lost, usually because the disk is full. It is reported when the program
ends.

## `E-FATAL-SIGNAL`

A compiled program was stopped by the system with an invalid memory access. Suspect
the C code it calls through `extern` first. Without any, please report it as a
compiler bug.

## `E-WASM-NO-BINDING`

The program called a built-in function that the WebAssembly host does not provide.
Build it for a native target, or avoid the call there.
