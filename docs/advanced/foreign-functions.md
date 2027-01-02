# Calling C

Medaka programs can call functions written in C. The effects topic covered what
that means for a function's type:
[a foreign call performs the `FFI` label](effects-3-labels.md#foreign-code), and
the label has to be written. This chapter covers the rest: how a foreign function
is declared and linked, which values can cross the boundary and what happens to
them on the way, and what the compiler can and cannot check about code it did not
compile.

## Declaring a foreign function

A foreign function is declared with `extern`: a name, a type, and nothing else.
The body is in C.

```medaka
extern cSqrt : Float -> <FFI "c/libm"> Float
  bind c "sqrt"

main = println (cSqrt 2.0)
```

There are three parts to the declaration.

- **The type** is an ordinary Medaka signature, restricted to the types that can
  cross (listed below).
- **The row** must name `FFI`, with a parameter that says which host and library
  the call goes to. `"c/libm"` is the C host and its math library. The compiler
  does not add the label for you. A row it rewrote would not be the row you read.
- **The `bind c` clause** names the C symbol. Without it, the symbol is the
  Medaka name itself, so `extern sqrt : …` would bind the C function `sqrt`
  directly. The clause lets the Medaka name follow Medaka's conventions.

`sqrt` is in a library every program already links, so this builds with no
further setup:

```
$ medaka build root.mdk -o root
built root.mdk -> root
$ ./root
1.4142135623730951
```

## A library of your own

Calling your own C code takes one more step, which is telling the build where
the library is. Here is a small library, `vendor/tally.c`:

```
#include <stdint.h>

int64_t tally_sum(const int64_t *xs, int64_t n) {
  int64_t total = 0;
  for (int64_t i = 0; i < n; i++) total += xs[i];
  return total;
}

void tally_double(int64_t *xs, int64_t n) {
  for (int64_t i = 0; i < n; i++) xs[i] *= 2;
}

double tally_mean(const int64_t *xs, int64_t n) {
  return n == 0 ? 0.0 : (double)tally_sum(xs, n) / (double)n;
}

int64_t tally_vowels(const char *s) {
  int64_t count = 0;
  for (; *s; s++)
    if (*s == 'a' || *s == 'e' || *s == 'i' || *s == 'o' || *s == 'u') count++;
  return count;
}

const char *tally_version(void) { return "tally 1.0"; }
```

Compile it to a static library with the C toolchain:

```
$ cc -O2 -c vendor/tally.c -o vendor/tally.o
$ ar rcs vendor/libtally.a vendor/tally.o
```

The project's `medaka.toml` names the library and the directory to find it in:

```toml
[package]
name = "tally"
version = "0.1.0"
entry = "main.mdk"

[foreign-libraries]
tally = "vendor"
```

Each key under `[foreign-libraries]` is a library name, and its value is a
directory relative to the project root. `tally = "vendor"` links
`vendor/libtally.a`. For a library the system linker already knows how to find,
leave the value empty: `curl = ""`.

A directory given here is where the linker looks, not where the finished program does. A
shared library (`.so`) found only there links, and then the program stops at startup
because the system cannot find the library. Use a static library (`.a`), or name the
directory in `LD_LIBRARY_PATH` when you run the program.

A package your project depends on may declare libraries of its own. They are linked
under the same names, whether or not you import that package, but only your project's
`[foreign-libraries]` says where to look: a dependency's directory is never searched. If
the linker cannot find such a library, the error names the dependency's manifest and
the line to write in yours.

The Medaka side declares each function and uses them like any other:

```medaka
extern tallySum : Array Int -> Int -> <FFI "c/tally"> Int
  bind c "tally_sum"

extern tallyDouble : Array Int -> Int -> <FFI "c/tally"> Unit
  bind c "tally_double"

extern tallyMean : Array Int -> Int -> <FFI "c/tally"> Float
  bind c "tally_mean"

extern tallyVowels : String -> <FFI "c/tally"> Int
  bind c "tally_vowels"

extern tallyVersion : Unit -> <FFI "c/tally"> String
  bind c "tally_version"

sumOf : Array Int -> <FFI "c/tally"> Int
sumOf xs = tallySum xs (length xs)

main =
  let xs = [|1, 2, 3, 4|]
  println (tallyVersion ())
  println (sumOf xs)
  println (tallyMean xs (length xs))
  tallyDouble xs (length xs)
  println xs
  println (tallyVowels "standard library")
```

```
$ medaka build main.mdk -o tally
built main.mdk -> tally
$ ./tally
tally 1.0
10
2.5
[|2, 4, 6, 8|]
4
```

A library that is declared but cannot be found is reported by name, before the
linker gets a chance to print its own account:

```
error [B-FFI-LIB-NOT-FOUND]: foreign library `tally` not found in ./vendor or on the linker's default search path; point the key `tally` under [foreign-libraries] in ./medaka.toml at the directory holding it, such as `tally = "vendor/lib"`
```

## What can cross

Only a fixed set of types may appear in a foreign signature. Each has a C type on
the other side:

| Medaka | C | Notes |
|---|---|---|
| `Int` | `int64_t` | an `Int` holds 63 bits |
| `Float` | `double` | |
| `Bool` | `bool` | one byte: `0` is `False`, anything else is `True`; not C's `int` |
| `Char` | `int64_t` | the codepoint |
| `String` | `const char *` | UTF-8, NUL-terminated |
| `Array Int` | `int64_t *` | arguments only |
| `Unit` | `void`, or no argument | |
| `U8`, `U16`, `U32`, `I32` | `uint8_t`, `uint16_t`, `uint32_t`, `int32_t` | |
| `U64`, `I64` | `uint64_t`, `int64_t` | the full 64 bits |

Lists, tuples, records, your own data types, and functions do not cross. A
signature that mentions one is refused when the program is checked. To pass
structured data, flatten it into arguments or into an `Array Int`.

The C type in the table has to be the one the C function has. Nothing checks it, and
another one gives wrong answers without an error. An `int` result declared `Int` is read
at twice its width, and C leaves the upper half undefined.

`Bool` is C's `bool`, from `<stdbool.h>`. Many C predicates return an `int` instead,
where zero means no and any other number means yes. Declare that result `I32` and compare
it with zero:

```medaka
import i32

extern cIsDigit : I32 -> <FFI "c/libc"> I32
  bind c "isdigit"

isDigitCode : I32 -> <FFI "c/libc"> Bool
isDigitCode c = cIsDigit c /= 0

main = println (isDigitCode 55)
```

`import i32` is what lets a literal such as `0` be an `I32`. Each fixed-width type has a
module of its name. Declared `Bool`, the same function would be read by its low byte
alone, and a yes of 256 would be `False`.

Values are converted at the call, in both directions, and C never sees a Medaka
value as Medaka stores it. A few of the conversions have consequences.

**A string argument is lent for the duration of the call.** C receives a pointer
to the string's bytes, which is valid until the function returns. A C function
that needs the text afterwards has to copy it. Keeping the pointer is an error
that nothing will report. A string that contains `\0` looks shorter to C, which stops at
the first one, unless the function also takes the length.

**A string result is copied.** Medaka copies the bytes C returns into a string of
its own and never takes over the C buffer. If C allocated that buffer, C still
has to free it. The bytes must be valid UTF-8, and the program stops with an
error at the call if they are not.

**An array argument is copied out and copied back.** C works on a copy of the
elements, and when the call returns, the copy is written back into the Medaka
array. That is what lets `tally_double` above modify its argument, and it is the
way to get an array out of C: allocate it in Medaka, pass it in, and let C fill
it. An array passed twice in one call is one copy, so C may write through either
pointer. An array cannot be a foreign function's result, because a returned pointer
carries no length.

**An array carries no length.** C gets a bare pointer, so pass the length as a
separate argument, as every `tally` function does.

**A result that does not fit stops the program.** A returned `int64_t` outside
`Int`'s 63 bits has no `Int` to become, and a returned codepoint that is not a
Unicode scalar value has no `Char`. Both end the program at the call, naming it.
Medaka does not substitute a nearby value. Declare the result `I64` when C may
return the full range.

## C cannot fail into Medaka

A foreign function has no way to raise an error on the Medaka side. It returns a
value of the declared type, and that is all the boundary carries. A C function
that can fail has to say so in what it returns: a status code, a sentinel, or a
count, as a C caller would expect of it.

The usual shape is a thin wrapper that turns the C convention into a `Result`:

```medaka
extern cParse : String -> Array Int -> <FFI "c/parse"> Int
  bind c "parse_into"

parse : String -> <FFI "c/parse"> Result String Int
parse text =
  let out = [|0|]
  match cParse text out
    0 => Ok out[0]
    code => Err "parse failed with code \{code}"
```

The C function writes its answer through the array and returns a status. Callers
of `parse` see an ordinary Medaka function, and the convention is confined to
one place.

## The label, and what it does not promise

Every function that reaches a foreign call carries its `FFI` label, like any
other effect. `check` prints `main : <FFI "c/tally", Stdout> Unit` for the
program above, and `medaka manifest` reports it:

```
$ medaka manifest main.mdk
[package.capabilities]
FFI = "c/tally"
Stdout = true
```

A function with no row cannot call one, so a foreign call cannot be hidden
inside something that looks pure:

```
error: pure.mdk:5:23: performs <FFI "c/tally"> where only <> is allowed [T-EFFECT-LEAK]
  |
5 | vowels s = tallyVowels s
  |                        ^
```

`FFI` is also not part of `IO`. A function that declares `<IO>` may print and
read files, and may not call C. A caller has to name `FFI` to permit it.

What the label records is that foreign code runs, and which library the
declaration says it is. It cannot record what that code does. A C function
shares the program's memory, and a bad pointer in C can corrupt Medaka's data
with nothing in the type system to notice. The library name is a statement by
the author, and the linker decides what is actually called. Treat a dependency
that adds an `FFI` label with the care you would give any native code.

On Linux a built binary puts one limit under the foreign code. When it starts
it gives the kernel the row of its `main`, and the kernel holds the whole
process to the files, programs and network use that row names
([What the kernel holds](effects-9-kernel-backstop.md#what-the-kernel-holds)).
So a C function that opens a file fails unless `main`'s row has a `FileRead`
or `FileWrite` that covers it:

```
main : <FFI "c/store", FileRead "data/*", FileWrite "data/*", Stdout> Unit
```

The row may name more than the body performs, which is how you say what the
library touches. `medaka build --no-confine` builds a binary without the limit.

## Where foreign calls run

A foreign call needs a host that can make it. A native build is one:

```
$ medaka run main.mdk
error: main.mdk:1:7: the extern `tallySum` is reached via `main → sumOf → tallySum`, and the target `eval/run` calls foreign code through no host (it binds `c`); build for a target whose host it binds [T-TARGET-NO-BINDING]
  |
1 | extern tallySum : Array Int -> Int -> <FFI "c/tally"> Int
  |        ^
```

The interpreter has no way to call into a C library, so a program that reaches a
foreign function has to be built. The check is the one that
[Engines and Targets](engines-and-targets.md) describes, and it reports every
foreign function `main` can reach along with the chain of calls that reaches it.

A WebAssembly build calls foreign code through JavaScript instead of C. A
declaration that should work on both hosts names both in its row and gives a
binding for each, as
[Labels, Manifests, and the Host](effects-3-labels.md#foreign-code) shows.

## Rules worth knowing

- A foreign declaration needs at least one argument. A C function that takes
  none is declared `Unit -> <FFI "c"> T` and called as `f ()`.
- C symbols that begin with `mdk_` belong to the runtime and cannot be bound.
- A C symbol has one signature in a program. Two declarations may bind the same
  symbol when their types agree, and are refused when they do not.
- A declaration may reuse a name in the [`runtime` reference](../stdlib/runtime.md).
  It is your foreign function in your module, and every other module keeps the
  built-in.
