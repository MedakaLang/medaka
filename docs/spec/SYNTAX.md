# SYNTAX.md — Medaka construct cheat-sheet

A terse, example-driven catalog of **what the current binary accepts**, so an
agent knows what syntax exists without reading the 1100-line grammar. One
minimal example per construct.

**Ground truth, in order:** the current `medaka` binary (native, self-hosted —
the OCaml reference compiler `lib/`+`bin/` was removed 2026-06-26; the
`oracle-frozen` tag preserves the last commit that had it) and the
`test/*_fixtures/` / `test/*_goldens/` corpora (verified-passing snippets).
`language-design.md` describes *intent* and includes aspirational features —
when it disagrees with this file or the binary, the binary wins. This file is
hand-maintained; the language gains constructs every Phase, so if a construct
here fails to parse, re-derive from `compiler/frontend/parser.mdk` and fix this
file.

Every fenced ` ```medaka ` / ` ```medaka-project ` block below is machine-checked
against the current binary by `test/check_syntax_examples.sh` — see
"Verification" at the bottom. That is what makes the claim above true instead
of aspirational.

---

## Literals

```medaka
p1 = 42  -- Int
p2 = 0xFF  -- hex Int
p3 = 0b1010  -- binary Int
p4 = 0o17  -- octal Int
p5 = 1_000_000  -- underscores allowed; a letter right after a number (`1a`, `10u8`) is an error
p6 = 3.14  -- Float
p7 = 3.141592  -- Float
p7a = 1e+12  -- Float (scientific: integer mantissa + exponent)
p7b = 15000000000.0  -- Float (fractional mantissa + exponent)
p7c = 9e+15  -- Float (explicit `+` exponent)
p7d = 1e-05  -- Float (negative exponent)
p8 = "hello"  -- String
p9 = """triple quoted"""  -- triple-quoted String (may span lines)
p10 = 'a'  -- Char
p11 = True  -- Bool
p12 = False  -- Bool
p13 = ()  -- Unit
p14 = [1, 2, 3]  -- List
p15 = []  -- empty List
p16 = [|1, 2, 3|]  -- Array
p17 = [||]  -- empty Array
p18 = (1, "hi")  -- Tuple
```

`Int` is a 63-bit tagged signed integer (`intMinBound`/`intMaxBound` = `-2^62`
/ `2^62 - 1`, i.e. `-4611686018427387904` / `4611686018427387903`), not a full
64-bit machine word. An **integer literal** whose magnitude exceeds `2^62` is a
**wide literal**: only a `U64` or an `I64` holds it (see below), so where its type grounds
to `Int` (or defaults to it) it is an `L-INT-OVERFLOW` compile error —
`println 9223372036854775807` (a legal-looking 64-bit-max literal) does not
silently print `-1`, it is rejected (`integer literal 9223372036854775807 does
not fit Int`). The lexer sees only the unsigned digits (the `-` is a separate
token), so it admits magnitude `2^62` = `4611686018427387904` as an `Int`
literal to keep the negative minimum `-4611686018427387904` writable; a bare
*positive* `4611686018427387904` in an expression is the wide literal 2^62,
refused at `Int`, and `intMinBound` is reachable only through the adjacent-sign
form `-4611686018427387904`, where the parser fuses the `-` and the digits into
one negative literal. A literal of `2^64` or more fits no type and is a lex
error (`integer literal too large for U64 (max 2^64 - 1)`); a negated wide
literal is refused everywhere but `I64` (`-0xFFFFFFFFFFFFFFFF` fits nothing). **Arithmetic** overflow
**panics**: `Int` is a fixed-width integer, not an arbitrary-precision bignum,
and `+`, `-`, `*`, negation and `/` whose exact result falls outside the range
stop the program with `runtime error [E-INT-OVERFLOW]: 4611686018427387903 + 1
overflows Int` (on every engine; `medaka run` adds the source location). `/`
overflows only at `intMinBound / -1`, and `%` never does. To refuse an
out-of-range result instead, `checkedAdd`, `checkedSub` and `checkedMul : Int
-> Int -> Option Int` answer `None`; for arithmetic that wraps on purpose
(hashing, RNGs, binary formats), use a `U` type below. `shiftLeft` and
`shiftRight` never trap: `shiftLeft` discards the bits shifted past bit 62 (so
bit 62 becomes the sign), `shiftRight` is arithmetic (it copies the sign), an
amount of 63 or more shifts every bit out (`0`, or `-1` for a negative
`shiftRight`), and a negative amount panics. (There is no `minInt`/`maxInt` — use
`intMinBound`/`intMaxBound`, or
the polymorphic `minBound`/`maxBound : Bounded a => a` with a type annotation.)
`Int` is neither `I64` nor `U64`.

**Fixed-width unsigned integers.** `U8`, `U16` and `U32` are builtin types
holding `0 .. 2^n - 1`; their operations and instances live in the stdlib
modules `u8`, `u16` and `u32` (`import u32 as U32`). Their `+`, `-` and `*`
**wrap** modulo 2^n; `/` and `%` are unsigned, and a zero divisor panics as for
`Int`. An integer literal takes the type its context gives it, so `7` in `U8`
position needs no suffix, and a literal whose type grounds to one of these must fit it:
`(300 : U8)` and `(-2 : U8)` are `L-INT-OVERFLOW` compile errors (`integer
literal 300 does not fit U8 (0..255)`). A computed value never narrows silently:
`fromInt` panics out of range, `tryFromInt` answers `None`, and `truncate` is
the only masking conversion. A literal **pattern** is typed by its scrutinee
when that is `U8`/`U16`/`U32` (`classify : U8 -> String; classify 10 = …`) and
is range-checked the same way; otherwise it is an `Int`. A range pattern
(`lo..=hi`) on one of these scrutinees types its integer bounds the same way;
see § Match & patterns.

**`U64`** holds `0 .. 2^64 - 1` in a boxed cell (it does not fit `Int`'s tagged
word; the native backend keeps it in a register where its type is known); its
operations live in the stdlib module `u64` (`import u64 as U64`). Its
arithmetic wraps modulo 2^64 like the rest of the family, and it compares
unsigned. A literal in `U64` position may be a wide literal
(`0x9E3779B97F4A7C15`, `18446744073709551615`); a negative one is refused.
Converting back narrows, since `Int` holds 63 bits: `U64.toInt` answers an
`Option Int`, and `U64.toIntTruncating` keeps the low 63 bits. A literal
**pattern** cannot match a `U64` (compare in a guard, `x if x == 0`). Design:
`docs/design/INTEGER-TYPES-DESIGN.md`.

**Signed fixed-width integers.** `I32` holds `-2^31 .. 2^31 - 1` in `Int`'s
word and `I64` holds `-2^63 .. 2^63 - 1` in a boxed cell; their operations
live in the stdlib modules `i32` and `i64` (`import i64 as I64`). Their `+`,
`-`, `*`, `negate` and `abs` **wrap** in two's complement (`negate minBound`
and `abs minBound` are `minBound`), `/` and `%` truncate toward zero as C does
(`minBound / -1` is `minBound`, `minBound % -1` is `0`), they compare signed,
and `shiftRight` is arithmetic. A literal is range-checked like the unsigned
types'; an `I64` literal may be a wide one down to
`-9223372036854775808`, which the parser reads as `-` applied to the wide
literal 2^63. A literal **pattern** is typed by an `I32` scrutinee (a negative
literal arm does not parse for any integer type; use a guard); it cannot match
an `I64`. Every `Int` fits an `I64`, so `fromInt` at `I64` never panics,
and `I64.toInt` answers an `Option Int`.

**Byte literals.** `b'a'` is a `U8` constant: the one ASCII character `a`, typed
`U8` directly. It is character notation, not a new integer literal, and takes no
`Num` route. Its body takes the char-literal escapes (`\n \t \r \0 \\ \'`, `\u{…}`)
and `\xNN`, exactly two hex digits from `\x00` to `\xFF`, so `b'\xFF'` is 255. The
literal and literal patterns need no import. Comparing bytes (`==`, `<`) needs
`import u8`, and so does an integer literal in `U8` position: `kind 10` against a
`U8` scrutinee needs it, `kind b'\n'` does not. A non-ASCII character is refused as
`L-BYTE-NON-ASCII`, whose fix-it lists its UTF-8 bytes: `b'é'` gets the fix-it
`b'\xC3'`, `b'\xA9'`. An empty or multi-character body, or a bad `\x` escape, is
`L-BAD-BYTE-LITERAL`. `fmt` writes a byte literal as `b'c'` for a printable ASCII
character and otherwise uses the escapes above, so `b'\x0A'` is written `b'\n'`,
`b'\x41'` is written `b'A'`, and `b'\x7F'` stays `b'\x7F'`. Byte strings `b"…"` are
not part of the language yet.

A primed name `b'` is an ordinary identifier. `b'` opens a byte literal only when
the `b` does not continue a longer identifier and what follows the apostrophe is
either a backslash (an escape) or one character, optionally followed by combining
marks, closed by `'`. So `swap (a',b') = (b',a')`, `[b',b']`, `b'+b'` and `let b'' = 5`
are plain names, while `b'`, `b'ab'`, `b''` and `b',b'` never start a literal. Once
the lexer commits, a malformed literal is an error and never falls back to a name:
`b'\` and `b'\x41` (no closing quote) are `L-BAD-BYTE-LITERAL`.

| Source | Reads as |
|---|---|
| `b'a'`, `b'\n'`, `b'\x41'` | byte literal |
| `b'é'` | `L-BYTE-NON-ASCII` |
| `b'\'`, `b'\x41`, `b'\x100'`, `b'\q'` | `L-BAD-BYTE-LITERAL` |
| `b''`, `b'ab'`, `b',b'`, `b'+b'`, `b'` before a space | identifier |

An identifier spelled `b'a'` is refused as `L-BYTE-LITERAL-IDENT`; the help text asks
for a rename of every occurrence (`b_a`), and there is no machine fix because the
use sites are not binder-shaped. The lexer reports it in three places and no others:
when the `b'a'` is glued to a following letter, digit, `_` or `'` (`b'a'z`); right
after `let`, `rec` or `mut` (`let b'a' = 3`); and at column 0, where a top-level
binder starts, so a byte literal cannot begin a line at column 0. Elsewhere `b'a'` is
a byte literal, and a binder spelled that way is a literal pattern, not a name:
`(b'a' => 1) b'a'` is `1`.

**Raw strings.** `r"…"` is one line, `r"""…"""` runs over several lines, and `r#"…"#`
holds any text. None processes escapes or interpolation: the body is the source text
between the delimiters, so `r"\{x}"` is the four characters `\{x}`. None can contain its
own closing delimiter: a one-line body ends at the first `"` and may not cross a line
break, and a triple-quoted body ends at the first `"""`, so its text can neither hold
`"""` nor end in `"`. Indentation inside a body of several lines is kept as written.

A hashed raw string opens with `r`, one or more `#`, and a `"`, and ends at the first `"`
that as many `#` follow. Its body may cross line breaks and may hold any quotes, so it is
the form for text taken from a file. Everything between the delimiters is text:
`r#"""x"""#` is the seven characters `""x""`, not `x`. A text that holds `"#` takes two
hashes, `r##"…"##`, and so on; written with one, it ends at that `"#`, and the error
`L-RAW-ENDS-EARLY` is reported there.

`r` opens a raw literal only when it does not continue an identifier and the `"` or the
run of `#` follows with no space, so `r "x"` applies a function `r` to `"x"`, and `xr"a"`
is the identifier `xr` followed by the string `a`. An unterminated raw literal is a
located error (`L-UNTERMINATED-STRING`) at its opening `r`.

| Source | Reads as |
|---|---|
| `r"\d+"` | `\d+`, three characters |
| `r"a\nb"` | `a\nb`, four characters: `a`, `\`, `n`, `b` |
| `r"\{x}"` | `\{x}`, four characters, no interpolation |
| `r"\"` | the single character `\` |
| `r""` | the empty string |
| `r"""a"b"""` | `a"b` |
| `r#"say "hi""#` | `say "hi"`, eight characters |
| `r#"a"""b"#` | `a"""b` |
| `r##"a"#b"##` | `a"#b` |
| `r#"a"##` | the string `a`, then a `#` the lexer rejects |
| `r "x"` | an application of `r` to `"x"` |
| `xr"a"` | the identifier `xr`, then the string `a` |

String escapes: `\n \t \r \0 \\ \"` and unicode `\u{48}` (char literals also take
`\'`). `\{` is **not** a literal-brace escape — it is the interpolation opener (see
`## String interpolation` below); a literal `{` needs no escaping at all
(`"a{b}c"` prints `a{b}c`). There is **no `\v` or `\f`** — those escapes do not exist
in Medaka.

Any other backslash-letter (`\d`, `\q`, `\v`) is a lex error in plain and triple-quoted
strings, including the text after an interpolation in either. Raw strings take no escapes,
so they never reject one. It is never silently decoded to the bare letter.

Every plain or triple-quoted string, including the final text segment after an
interpolation, requires its matching closing quote delimiter. EOF before that
delimiter is `L-UNTERMINATED-STRING`, located at the opening quote of the string
(for a string with interpolations, the quote that opens the whole string), as a raw
literal's is at its `r`; it does not supply an implicit closing string or
interpolation-end token.

A `"` directly after the closing `"""` of a triple-quoted string, plain or raw, is
`L-QUOTE-AFTER-BLOCK`, located at that quote. The string has already ended at its first
`"""`, so the fourth quote would open a second string that takes the following code as
its text. To end the text with a quote, write `\"` before the closing `"""` in a plain
triple-quoted string; a raw one cannot end its text with `"`, and `r#"…"#` is the
form for such a text. A string may still start
with a quote (`""""a"""` is `"a`), and two strings with a space between them are two
strings.

**The unicode escape is *always* braced.** The fixed-width `\uXXXX` spelling other
languages use (no braces, exactly four hex digits) is **not** Medaka syntax — only
`\u{HEX}` is. A bare `\u` followed by a hex digit is a lex error
(`L-BARE-UNICODE-ESCAPE`) naming the braced spelling to use instead, distinct from
`L-BAD-UNICODE-ESCAPE` below (that one covers a `\u{…}` the lexer already opened but
had to reject).

A `\u{HEX}` escape must name a **Unicode scalar value**: `\u{0}` through `\u{10FFFF}`,
**excluding** the UTF-16 surrogate block `\u{D800}`–`\u{DFFF}` (those encode one half of
a surrogate pair and are never characters on their own). Leading zeros are free —
`\u{0000041}` is the same `A` as `\u{41}`. Anything else is a **lex error**
(`L-BAD-UNICODE-ESCAPE`): out of range, a surrogate, or too many digits to be a
codepoint at all. This applies identically to all five places `\u{…}` is scanned — char
literals, plain and triple-quoted strings, and both interpolation continuations.

`HEX` itself is a **non-empty, unbroken run of hex digits** — `0-9`, `a-f`, `A-F` — that
must be **closed by `}`**, with at most **six significant** digits once leading zeros are
dropped. Each half of that is load-bearing and each is a lex error when violated: an
empty run (`\u{}`) names no codepoint (it is *not* a spelling of `\u{0}`), and a run
stopped by anything other than `}` (`\u{x}`, or a `\u{41` that hits the end of the
literal) is unterminated.

**`_` is not a digit separator here.** It separates digits in *integer* literals
(`1_000`, `0xD_EAD`) but has no meaning inside `\u{…}`, so `\u{4_1}` is a lex error
rather than another way to write `\u{41}`. This asymmetry with integer literals is
**deliberate** (decided #592): rejecting `_` is the *reversible* direction — it can be
widened later to accept `_` without invalidating a single program that compiles today,
whereas accepting it now could never be walked back. A codepoint is also at most six
digits, and separators exist to group long runs; Unicode's own notation (U+10FFFF) is
unbroken.

Before #592 none of this was enforced — the lexer read whatever hex prefix it could,
*assumed* a `}` followed it, and let the remainder fall through into the string as
literal data. That silently produced a different string at exit 0, which is why the
grammar of the run is specified here and not left to the value rules above.

## String interpolation (`\{ }`)

```medaka
name = "world"
a = 1
b = 2
p1 = "hello \{name}!"  -- desugars to `display name` (auto Display, no manual debug)
p2 = "\{a} and \{b}"  -- multiple holes
p3 = "result: \{1 + 2}"  -- arbitrary expression
p4 = "multi \{name}"  -- works in triple-quoted too
```

A string inside a hole is an expression like any other, so it may interpolate
too: `"a \{"[\{n}]"} c"` is `"a [" ++ display n ++ "] c"`, at any depth and with
plain and triple-quoted strings mixed. A triple-quoted string inside a hole
dedents by its own lines. An escaped backslash such as `\\{` opens no hole.

## Type annotations & signatures

```medaka
x : Int
x = 5
add : Int -> Int -> Int  -- curried arrow
add a b = a + b
id : a -> a  -- type variable (lowercase)
id v = v
head : List a -> Option a  -- type application
head xs = match xs
  h :: _ => Some h
  [] => None
neq : Eq a => a -> a -> Bool  -- one constraint
neq p q = p /= q
f : (Eq a, Ord b) => a -> b -> Bool  -- multiple constraints
f p q = True
p1 = 5 : Int  -- annotation in expression position
p2 = let y : Int = 5 in y + 1  -- annotated let
```

Constraints may also be chained: `Eq a => Ord b => a -> b -> Bool` means
`(Eq a, Ord b) => a -> b -> Bool`, and `medaka fmt` writes it that way.

A context is written at the start of a signature, before the whole type. One
written anywhere else is an error (`R-MISPLACED-CONTEXT`): after an arrow
(`Int -> Eq a => a -> Bool`), inside a type argument or a tuple
(`List (Eq a => a)`), in a `type` alias (`type Cmp a = Ord a => a -> a -> Bool`),
or on a constructor's field (`data Box a = Box (Eq a => a)`). There it would
constrain nothing, so the context goes on each signature that needs it.
An `impl` head's own qualifier (`impl Zero (Eq x => Int)`) is not an error: the head
is the type under the qualifier (`docs/spec/DICT-SEMANTICS.md` §3).

A signature wraps after an arrow, with the continuation lines indented, and its
type may begin on the line after the `:`. `medaka fmt` starts the type on the
`:` line and wraps only a signature too long for one line.

```medaka-nocheck: accepted, but not fmt's canonical rendering
between : Int ->
  Int ->
  Int ->
  Bool
between lo hi n = lo <= n && n <= hi
inside :
  Int ->
  Int ->
  Int ->
  Bool
inside lo hi n = lo < n && n < hi
```

Effect rows in signatures (see Effects):

```medaka
readFile : String -> <IO> String  -- single effect label
readFile _ = "stub"
fetch : String -> <Clock, IO> String  -- multiple effect labels
fetch _ = "stub"
applyTo : (a -> <e> b) -> a -> <e> b  -- effect variable, charged where g runs
applyTo g v = g v
run : (Unit -> <IO | e> a) -> <IO | e> a  -- open tail row
run g = g ()
relay : (Unit -> <IO | e | e2> a) -> <IO | e | e2> a  -- a JOIN of tail vars
relay g = g ()
```

An effect label's parameter is a literal, the name of an argument written to
its left in the same signature, or absent (the label bare, meaning the whole
domain).  A named argument is written `(name : String)` immediately left of an
arrow; an atom that names it charges the effect on whatever that argument is:

```medaka
effect Store Prefix
extern load : (path : String) -> <FFI "c", Store path> Int
extern move : (src : String) ->
  (dst : String) ->
  <FFI "c", Store src, Store dst> Unit
under : (path : String) -> <FFI "c*", Store path> Int  -- may read path, nothing else
under path = load path
config : String -> <FFI "c*", Store "cfg/*"> Int  -- the caller extends the path
config name = under ("cfg/" ++ name)
pathOf : (dir : String @Store) -> String @dir  -- a domain on the binder, no charge
pathOf dir = dir
```

An extension of a named argument (`path ++ "/x"`) is the label's whole domain,
since the caller may pass an exact element that admits only itself: forward the
argument and build the longer path at the call site, as `config` does, or
declare the binder pattern-ranging with a `*` on its label.

A binder written `(dir : String @Store*)`, or a parameter of kind
`Authority Store*`, ranges over the domain's patterns only, so an extension
on the right stays within it.  A caller's exact element closes to the pattern
it begins (`"cfg/"` is charged `"cfg/*"`), and an exact path, under
`FileRead` or `FileWrite`, to the pattern of everything under it (`"cfg"` is
charged `"cfg/*"`).  The label must be a `Prefix`
domain or a `Product` whose first axis is `Prefix`.  A bare index variable
(`d` in `Dir d`) takes its slot's range; a written binder without the `*`
cannot fill a pattern slot, and neither can an exact literal
(`Dir "cfg/app"`), both `T-AUTHORITY-PATTERN`.

```medaka
effect Store Prefix
extern load : (path : String) -> <FFI "c", Store path> Int
under : (dir : String @Store*) -> String -> <FFI "c*", Store dir> Int
under dir name = load (dir ++ name)  -- stays within `dir`
data Dir (d : Authority Store*) = Dir (String @d)
readIn : Dir d -> String -> <FFI "c*", Store d> Int
readIn (Dir root) name = load (root ++ "blocks/" ++ name)
cfg : Dir "cfg/*"
cfg = Dir "cfg/"
```

A qualified value type is written with a spaced `@`: `String @path` names the
argument's authority on a value derived from it.  A joined qualifier names
several binders in parentheses, `String @(src | dst)`, a value within either
authority; it is the spelling a joined authority renders as.  A qualifier or
an index may also write literals: `String @"cfg/*"`,
`String @("a.com/*" | p)`, `Socket ("a.com/x" | "b.com/y")`, a set of
elements as it renders.  A qualifier's literal with no label is text.  A label
before it reads it in that label's domain, a path under `FileRead` or
`FileWrite` and a program name under `Exec`: `String @FileRead "cfg/*"`,
`String @(FileRead "a/*" | FileRead "b/*")`.  A `Prefix` element without a trailing `*` is exact
and needs no `/`: `<FileRead "notes.txt">` is a legal bound.  A qualifier's
binders must be `String` authorities of one domain shape (two Prefix labels
are one shape).  A named argument may write its domain after its type,
`(dir : String @Store)`: the label names the domain the binder's authority is
drawn from (a `Product` label's primary axis, the one a string lifts into) and
charges nothing, so `pathOf` above performs no effect.  That `@Store` belongs
to the binder, not to `String`: the argument's type is unqualified.  A named
argument that the signature names as an authority may write a bound on its
type instead, `(dir : String @FileRead "cfg/*") -> String @dir`: the binder is
drawn from the domain the bound is read in, the body may pass the argument
wherever the bound is admitted, and each use must pass a value within the
bound.  This is the form `check --types` prints for a binding that bounds its
argument, so a bound printed on one of a signature's own arguments can be
written back.  A type takes one `@`, so
a binder writes a bound or a domain, not both.  One argument writes a binder's
bound: another argument of the same name, or a named argument of a function
type inside the signature, keeps the qualifier it writes beside the binder's
authority, and its value must lie within both.  A named argument that nothing
names as an authority binds none, and `(dir : String @FileRead "cfg/*")` is
then a bounded text with a name.  A named
argument used only in a qualifier, with no written domain or bound, atom or
index naming it, has no domain and is an error.  The quoted underscore
(`<Store "_">`) is a parse error naming the replacement.

A `data` head may declare an `Authority`-kinded parameter, `(p : Authority
Store)`: the label fixes the domain, and the parameter may qualify a field
(`String @p`), parameterize an atom in a field's arrow (`<Store p>`) or index
another type (`Other p`).  Applying the constructor checks the stored value
against the field's qualifier, so the constructor is a proof source; matching
recovers exactly the declared field types under the scrutinee's index and never
learns anything about the index.  An `Authority`-kinded type-ARGUMENT slot
takes an authority term, kind-directed as an `Effect` slot takes a row: a named
argument's name (`Handle path`), a bare lowercase name, which is a quantified
authority variable of the signature usable to its right exactly as a type
variable is (`read : Handle p -> <Store p> Int`), a literal of the label's
domain (`Handle "config/*"`), or `*` for the whole domain (`Handle *`, what a
handle opened at a runtime path is).  The index is invariant.  A constructor may
bind an existential authority by a kinded group leading its fields: a match arm
or a function clause whose pattern names it opens a fresh authority scoped to
that arm or clause; a `let` pattern cannot.  A `public export data` with an
`Authority` parameter must carry it in every constructor's fields; a
constructor that does not is a proof source only in its declaring module, which
exports the type abstractly (`export data`).  Carrying is decided by the
field's type: `String @p`, a tuple holding one, or an index of a type whose
every constructor carries it; `List (Handle p)` and a closure carry nothing.
A field read of a record field under an existential binder recovers the
domain's top.  An impl head takes a name in an `Authority` slot
(`impl Describe (Handle p)`), never a written term.

```medaka
effect Store Prefix
load : (path : String) -> <Store path> Int
load _ = 1
data Handle (p : Authority Store) = Handle (String @p)  -- the field is qualified
data AnyHandle = AnyHandle (p : Authority Store) (Handle p)  -- an existential binder
data Conf (p : Authority Store) = Conf { path : String @p, retries : Int }
open : (path : String) -> Handle path  -- a handle at the argument's authority
open path = Handle path
read : Handle p -> <Store p> Int  -- `p` quantifies like a type variable
read (Handle s) = load s
readAny : AnyHandle -> <Store> Int  -- the opened authority widens to the domain
readAny (AnyHandle h) = read h
cfg : Unit -> Handle "config/*"  -- a literal index
cfg _ = Handle "config/app.toml"
anyAt : String -> Handle *  -- the whole domain
anyAt s = Handle s
```

A row may name several tail variables (#821): `<IO | e | e2>` is the row of `IO`
together with whatever either variable performs.  In an `Effect`-kinded type-
ARGUMENT slot a label-free join is written with parentheses instead of angle
brackets — `jmap : (a -> <e2> b) -> f e a -> f (e | e2) b` — and that is the
spelling the formatter prints back.

Effect-label declarations (Phase 146 gap 2 — builtins are
`IO, Rand, Stdout, Stderr, Stdin, Clock, Env, Exec, Net,
FileRead, FileWrite, Signal, FFI`; declare more):

```medaka
effect KV  -- a user/platform effect label, usable as <KV> in rows
export effect Fetch  -- export-marked (cross-module import works; Phase 146 gap 3 ✅ 2026-06-07)
effect Store Prefix  -- a domain-carrying label: `<Store "cfg/*">`
effect Var Set  -- `<Var {"HOME", "PATH"}>`
effect Http Product (Host : Prefix, Method : Set)  -- a Product declares its axes;
-- `<Http "a.com/*">` lifts into the FIRST axis, `<Http Host="a.com/*" Method={"GET"}>`
-- names them; a Product without axes, or axes on another domain, is refused
```

Any axis of a product may name an argument written to its left, as a whole
parameter may: `(host : String) -> (method : String) -> <Http Host=host
Method=method> Int`.  Each such argument is an authority of that axis's own
domain (`host` a Prefix element, `method` a Set element).  Only an effect
atom's axes take a name; an axis in a qualifier or an index takes a literal.

A row atom whose authority is a symbolic join, or a set of elements, prints
as one atom per operand, `<FileWrite src, FileWrite dst>` or
`<Net "a.com/*", Net "b.com/*">`, which is also how it is written: the parser
gathers same-label atoms into one. A row written in source keeps at most 16
elements per label; an inferred row prints exactly, at any size.

## Function definitions

```medaka
double x = x + x  -- simple
factorial 0 = 1  -- pattern-matching head; multiple clauses stack
factorial n = n * factorial (n - 1)
data Point = Pt { x : Int, y : Int }
setX v (p@(Pt { x, y })) = Pt { p | x = v }  -- `@` as-pattern param (binds whole + fields)
```

Implicitly self-recursive and mutually recursive at top level — no keyword.

All clauses of one function take the same number of parameters. This holds for every
form that has clauses: a top-level function, a `let` or `where` group, an `impl`
method and an interface default. A group whose clauses differ is the error
`R-CLAUSE-ARITY`, reported at the first clause that differs and naming both counts. A
single clause written without parameters (`f = x => ...`) is not a group of two.

A clause that the earlier ones already cover warns `W-UNREACHABLE-CLAUSE`, as a `match`
arm does: a literal covers only its value, a range covers nothing, and neither does a
clause whose guard can fall through.

Guards (arm fires only if every comma-separated qualifier holds; else fall through).
⚠️ An **equation** (function-clause) guard is introduced by a leading **`|`** — a
**match-arm** guard uses **`if`** instead (see "Match-arm guards" below). The two
spellings are NOT interchangeable: `|` in a match arm and `if` in an equation guard
are both parse errors.

```medaka
classify n
  | n < 0 = "neg"
  | n > 0 = "pos"
  | otherwise = "zero"

-- inline single-guard form is allowed:
drop n xs
  | n <= 0 = xs
drop n (x :: xs) = drop (n - 1) xs
drop n [] = []

-- pattern-bind qualifier `pat <- expr`; binds scope rightward + into body:
filterMap f (x :: xs)
  | (Some y) <- f x = y :: filterMap f xs
  | None <- f x = filterMap f xs
filterMap f [] = []
```

A qualifier's expression may use any binary operator but `:=` without parentheses,
`|>`, `>>` and `<<` included; a lambda needs them. The qualifiers of one guard stay on
one line.

`where` block (local defs). `where` may sit at the *end of the body line* or on
its own indented line below the body (Haskell-style); both parse:

```medaka
f x = g x
  where
    g y = y * 2
```

```medaka
f x = g x
  where
    g y = y * 2
```

When the body begins on the line after `=`, the `where` sits at the
indentation of the body's statements and scopes over all of them:

```medaka
area w h =
  let total = scale w * scale h
  total + border
  where
    scale n = n * 2
    border = 4
```

A `where` on its own line may also scope over *all* arms of a guarded function
(place it at the same indentation as the guards):

```medaka
classify x
  | x > limit = "big"
  | otherwise = "small"
  where
    limit = 100
```

When the body is one `match`, `do` or `defer` opened on the `=` line, the
`where` sits at the indentation of the arms or the statements, ends them, and
scopes over the whole body. This is the form `medaka fmt` writes:

```medaka
total xs = match xs
  [] => base
  x :: rest => x + total rest
  where
    base = 0

half : Int -> Option Int
half n = if n > 1 then Some (n / 2) else None

quarter : Int -> Option Int
quarter n = do
  h <- half n
  q <- half h
  Some (q + bias)
  where
    bias = 0
```

A function bound in a `where` takes everything a top-level clause does, a `where` of
its own included:

```medaka
clamp limit xs = map keep xs
  where
    keep x
      | x > top = top
      | otherwise = x
      where
        top = limit * 2
```

A `where` block's bindings may refer to each other in any order, recursively
or not. They are typed in dependency order, as top-level definitions are: a
binding its siblings only use is generalized first, so two siblings may use it
at two types (`a = g 1` beside `b = g True`); only bindings that reach each
other share one group. A `where` value is computed after every sibling value it
reaches, ties in source order, and one that evaluates itself is rejected
(`T-NONREC-VALUE-LET`), as a top-level value is (`docs/spec/language-design.md`,
I1 and I3); it may mention itself where the mention is read only when called, as
in a stored lambda or the continuation of a `defer` block. A `where` function whose type mentions a numeric
literal's type generalizes it (`two _ = 2` may be used at `Int` and `Float`); a
number a `where` value holds has one shared type, so a sibling or the body fixes it
(`scale = 100` beside `go y = y / scale` makes `scale` a `Float`), and the
enclosing definition defaults it to `Int` if nothing does. The rest of such a value
generalizes: in `p = (100, x => x)` the function may be used at two types while the
`100` has one.

## Lambdas

```medaka
p1 = x => x + 1  -- single param. NOTE: no `\` or `fun` prefix
p2 = x y => x + y  -- multi-param (NOT curried `x => y => ...`)
p3 = (x, y) => x + y  -- tuple-destructuring param
p4 = (Some x) => x  -- constructor-pattern param
p5 = _ => 0  -- wildcard param
p6 = (xs@rest) => xs  -- as-pattern param
p8 = (x : Int) => x + 1  -- annotated param (parenthesised)

-- point-free one-arg lambda that immediately matches (no `function` keyword)
p7 =
  x => match x
    Some x => x
    None => 0
```

Parentheses hold one parameter: `(None) (True) => e` takes two. A constructor name in
front without them takes the atoms after it as its arguments, so `Some x => e` takes one.

A parameter is a pattern: text that is not a pattern, such as `(1 + 2) => x`, is a parse error (`expected a pattern`, at the first token no pattern has there), never a wildcard.

## Operators

```medaka
x = 1
y = 2
p = True
q = False
double n = n + n
inc n = n + 1
data Person = { name : String }
person = Person { name = "n" }

e1 = 2 + 3  -- arithmetic
e2 = 10 - 4
e3 = 3 * 4
e4 = 10 / 2
e5 = 5 % 2
e6 = -5  -- unary minus
e7 = x == y
e8 = x /= y
e9 = x < y
e10 = x > y
e11 = x <= y
e12 = x >= y
e13 = p && q  -- boolean
e14 = p || q
e15 = not True  -- boolean negation (`not` is the ONLY spelling)
e16 = 1 :: [2, 3]  -- cons
e17 = [1, 2] ++ [3, 4]  -- append (Semigroup): works on lists...
e18 = "ab" ++ "cd"  -- ...and strings too
e19 = 5 |> double  -- pipe (apply value through fn)
e20 = double >> inc  -- left-to-right composition
e21 = inc << double  -- right-to-left composition
e22 = person.name  -- dot = field/module access ONLY
```

### Precedence and grouping

The rows below run from loosest to tightest. Operators in a row group as
shown; parentheses override the grouping. This contract follows the historical
operator grammar (`lib/parser.mly` before its removal, commit `06356a803^`),
the pipe/composition decision in `archive/PLAN-ARCHIVE.md`, and the assignment
and postfix decisions in `archive/design/INDEX-DESIGN.md`. The current spelling
for inequality is `/=`.

| Form | Associativity |
|---|---|
| Reference assignment `:=` | right |
| Pipe `\|>` | left |
| Composition `>>`, `<<` | left |
| Boolean `\|\|` | left |
| Boolean `&&` | left |
| Comparisons `==`, `/=`, `<`, `>`, `<=`, `>=` | left |
| Cons `::` | right |
| Append `++` | left |
| Additive `+`, `-` | left |
| Multiplicative `*`, `/`, `%` | left |
| Prefix `-`, `!` | prefix; its operand includes application |
| Function application | left |
| Postfix field access and indexing | left |
| Parentheses | explicit grouping |

For example, `a + b * c` groups as `a + (b * c)`, `a :: b :: c`
as `a :: (b :: c)`, `a - b - c` as `(a - b) - c`, and
`a := b := c` as `a := (b := c)`. Application groups as `(f x) y`;
`-f x` means `-(f x)`. Parentheses override these rules: `(a + b) * c`.
A tight negative literal after a nonnumeric application head is an argument:
`f -1` means `f (-1)`. After a numeric head it is subtraction: `5 -1`
means `5 - 1`. See `LAYOUT-SEMANTICS.md` §5 for the distinct rule for a
minus at the start of a line.

There is no backtick-infix operator syntax (`` x `f` y ``) — see "Removed — do not use".

Sections (parenthesized partial operators):

```medaka
p1 = (+ 5)  -- right section  x => x + 5
p2 = (2 * _)  -- left section   x => 2 * x
p3 = (+)  -- bare operator as function
p4 = (-)
```

Every binary operator but `:=` can be sectioned.
`(- 1)` is unary negation, not a right section; use a lambda for
subtraction from a fixed right operand.

Indexing & slicing:

```medaka
arr = [|1, 2, 3, 4, 5, 6|]
p1 = arr[0]  -- index
p2 = arr.[2..5]  -- slice, half-open
p3 = arr.[0..=3]  -- slice, inclusive
```

## Ranges

```medaka
p1 = [1..10]  -- List Int, half-open [1,10)
p2 = [1..=10]  -- List Int, inclusive
p3 = [|1..=100|]  -- Array Int, inclusive
-- and in patterns (see below)
```

## Match & patterns

A match arm has a pattern, an optional `if` guard, `=>`, and a body. After
the scrutinee, an indented block starts the arms; wrap the whole scrutinee in
parentheses to continue it across such a line. In malformed input an expression
can also be a pattern, so a diagnostic cannot infer which was intended. The
compiler reports the missing arm or arrow and offers conditional continuation
help only for narrowly recognizable parenthesized arrow expressions. Uncertain
forms receive no continuation suggestion. A tab anywhere in the source also
suppresses this optional suggestion, because raw character columns do not prove
layout indentation. A root `->` before a supposed following arm suppresses it.
This diagnostic policy does not change the grammar.

```medaka
data Person = Person { name : String, age : Int }

m1 x = match x
  0 => "zero"  -- literal
  n => debug n  -- variable (also serves as catch-all)

m2 t = match t
  (a, b) => a  -- tuple

m3 xs = match xs
  x :: rest => x  -- cons
  [] => 0

m3b lst = match lst
  [1, 2, 3] => 0  -- explicit list
  _ => 1  -- wildcard

m4 o = match o
  Some x => x  -- constructor
  _ => 0

m5 xs = match xs
  ys@(x :: _) => x  -- as-pattern (binds whole + parts)
  _ => 0

m6 n = match n
  1..9 => "single digit"  -- int range pattern
  _ => "multi"

m7 c = match c
  'a'..='z' => "lower"  -- char range pattern (inclusive)
  _ => "other"

m8 p = match p
  Person { name } => name  -- record pattern (pun)

m9 p = match p
  Person { name = "Al", age } => debug age  -- record pattern (explicit + bind)
  Person { name, ... } => name  -- record pattern with rest

m10 p = match p
  Person { ... } => 0  -- record rest only
```

**Fixed-width range patterns.** On a `U8`, `U16` or `U32` scrutinee, `lo..=hi` (and
the exclusive `lo..hi`) takes integer bounds typed by the scrutinee and range-checked
the way a literal pattern is: `0..=300` on a `U8` scrutinee is `integer literal 300 does
not fit U8 (0..255)`. A byte-literal bound is a `U8` bound, so `b'a'..=b'z'` matches
the ASCII lowercase letters. A range that mixes a byte bound with an integer or
character bound is a parse error; write both bounds as byte literals, or neither. A
reversed range such as `b'z'..=b'a'` is accepted and never matches. A range does not
make a `U8` match exhaustive: a range-only match warns `non-exhaustive match on U8:
missing _`, so it needs a `_` arm.

```medaka
kind : U8 -> String
kind b = match b
  b'0'..=b'9' => "digit"
  b'a'..=b'z' | b'A'..=b'Z' => "letter"
  0..=31 => "control"
  _ => "other"

main = (kind b'7', kind b'q', kind b'\n', kind b' ')
```

```medaka-expect
(digit, letter, control, other)
```

Match-arm guards — the SAME qualifiers as equation guards (`cond`, comma-`,`
conjunction, `pat <- expr` binds), but introduced by **`if`**, not the equation
guard's leading `|`:

```medaka
f : Int -> Option Int
f n = if n > 10 then Some n else None

classify n = match n
  x if x > 0 => "pos"
  x if (Some y) <- f x, y > 0 => "some-pos"
  _ => "other"
```

A refutable pattern in a `let`, a lambda parameter, or a `do`/`defer` bind gets
`W-NONEXHAUSTIVE` from `check`, the same verdict a `match` gets, and traps at run
time if the value misses it. `if let`, guard qualifiers (`pat <- e`) and match arms
are where refutation is intended, so they never warn for being refutable. An `if let`
or a guard qualifier whose pattern always matches does not warn either: its `else`, or
the next guard, is not reported as an unreachable arm.
Irrefutable binders (a tuple of irrefutable patterns, a single-constructor data,
`_`, a variable, `()`) never warn.

### Or-patterns

Alternatives are joined by `|` inside a pattern, and the pattern matches when any
one of them matches. An or-pattern is allowed wherever a binding pattern is: a match
arm, nested inside another pattern (`Some (Red | Green)`, `[Red | Green, x]`,
`Car { paint = Red | Green }`), as an as-pattern
(`whole@(Red | Blue)`), in a `let`, as a lambda parameter, as a `do` bind, as a guard
bind (`pat <- e`), and as a function-clause parameter. A function-clause parameter
must be parenthesized, as in `side (L n | R n) = n`. A bare `|` after the clause
patterns starts an equation guard instead, as in `f x | x > 0 = x`.

- A pattern's or-patterns expand to the product of their alternatives, and a pattern
  context (one arm, clause or binding) may expand to at most 256 of them. Beyond that,
  `check` reports `T-OR-PATTERN-TOO-MANY`; split the pattern into nested matches.
- When a guard after an or-pattern fails, the next alternative that matches is tried,
  and the guards after it run again. Guard binds in a chain
  (`((x, _) | (_, x)) <- p, ((y, _) | (_, y)) <- q, x < y`) therefore try every
  combination, the last bind's alternatives fastest, until one passes. The code of a
  chain grows with its length, not with the number of combinations.
- An or-pattern wraps across lines only inside parentheses. A `|` ending a line, or a
  line beginning with `|`, is not a continuation:

  ```medaka-nocheck: a layout illustration of a parenthesized or-pattern wrapped over three lines, which medaka fmt joins and which names constructors no data declaration here defines
  w k = match k
    (K1
      | K2
      | K3) => 1
    K4 => 0
  ```

- Every alternative binds the same names, and each name has one type in every
  alternative. A name mismatch is the resolve error `R-OR-PATTERN-BINDERS`; a type
  mismatch is the type error `T-OR-PATTERN-BINDER-TYPES`.
- Alternatives are tried left to right, and the first one that matches supplies the
  bindings. With nested or-patterns, the leftmost one varies slowest.
- A guard is tried for each matching alternative, in that order, until one passes.
  If it fails under one alternative, the next matching alternative is tried with its
  own bindings before control moves to the next arm (Rust RFC 2535). A single value
  can therefore run a guard more than once. Guard binds and equation guards follow
  the same rule. The expression of a guard bind runs once for the alternatives of its
  own pattern: `(2 | 3) <- f x` calls `f` once and tries both on its result.
- An alternative that an earlier arm, or an earlier alternative of the same unguarded
  arm, already covers warns `W-UNREACHABLE-ALT`. An arm whose alternatives are all covered
  warns `W-UNREACHABLE-ARM` instead. Alternatives nested in a pattern are checked too,
  and a literal covers the arms and alternatives that match only its value. A range
  covers nothing here, and neither does an arm with a guard; in a guarded arm an earlier
  alternative never covers a later one, since the guard may fail and retry it.
- Exhaustiveness counts the constructors the alternatives name. On a type with a
  third constructor `Tc`, the arm `Ta | Tb => 1` alone warns `W-NONEXHAUSTIVE`, naming
  `Tc`.

```medaka
data C = Red | Green | Blue | Gray Int | Mix C C

kind : C -> Int
kind c = match c
  Red | Green | Blue => 1
  Gray _ => 2
  Mix _ _ => 3

firstWins : (Int, Int) -> Int
firstWins p = match p
  (x, 4) | (x, 0) | (0, x) => x
  _ => 0 - 1

main =
  println "\{kind Red} \{kind Blue} \{kind (Gray 4)} \{kind (Mix Red Red)}"
  println
    "\{firstWins (3, 4)} \{firstWins (5, 0)} \{firstWins (0, 7)} \{firstWins (1, 2)}"
```

Its output is:

```medaka-expect
1 1 2 3
3 5 7 -1
```

## Control flow

```medaka
opt = Some 5
doThing () = println "a"
doOther () = println "b"

p1 = if 1 > 0 then 1 else 0
p2 = match opt
  Some v => v
  _ => 0  -- if-let (single-ctor bind)
p3 x = if x > 0 then println "pos"  -- else-less: else defaults to (); then must be Unit
main =
  if 1 > 0 then
    -- else-less with an indented side-effecting block
    doThing ()
    doOther ()
```

Branches may be inline or indented blocks, in any combination; `else` may begin
a line. An else-less `if` is for side effects — its `then` branch must be `Unit`.

A `let` in a branch follows the normal `let` rules: an inline `let` needs `in`
(`else let x = e in body`), and a multi-statement body uses a block — put `else`
on its own line, then indent the `let … ⏎ body` (`then`/`else` with a `let` and
the body on a *following* line, all on the `else` line, is **not** a block opener —
`else let x = e ⏎ body` is a parse error by design; see LAYOUT-SEMANTICS.md §9).

## let / mutation

```medaka
p1 = let x = 5 in x + 1
p2 = let f x = x + 1 in f 5  -- let-bound function
p3 = let g x y = x + y in g 1 2
p4 = f 0
  where
    f = x => f x  -- recursive value (read only when called)
```

There is no `let-else` (`let PAT = EXPR else DEFAULT`) — see "Removed — do not use".

`let rec` binds exactly ONE recursive binding — there is no `with` grouping
for mutual recursion (removed; define each binding as its own separate
`let rec`). This also works as a top-level declaration:

```medaka
isOdd n = if n == 0 then False else isEven (n - 1)
let rec isEven n = if n == 0 then True else isOdd (n - 1)
```

Inside a bare (non-`do`) indented block, statements may be `let` or
expression statements. **`<-` is forbidden in a bare block** — use `do`.

**Bindings are immutable.** `=` (with `let`, or a top-level definition) is
*declaration only*; there is no mutable binding. A bare reassignment `x = e` of
an already-bound name is an error (`R-IMMUTABLE-ASSIGN`), and `let mut` has been
removed (a parse error pointing at `Ref`). Shadowing — a *new* `let x = …` that reuses a
name — stays legal (it declares a fresh binding). For in-place mutable state,
use a `Ref` (see [Refs](#refs)).

## do notation (`do` keyword required)

```medaka
computation1 = Some 1
computation2 x = Some (x + 1)

result = do
  x <- computation1  -- monadic bind
  y <- computation2 x
  let z = x + y  -- pure let (no `mut`)
  pure z  -- expression statement, must unify to `m a`
```

`do` abstracts over any monad (Option, Result, custom). It is true sugar
(lowers to `andThen`/`pure`). For imperative IO sequencing, use a **bare**
indented block, not `do`.

## defer blocks (`defer` keyword)

```medaka
import async.{Async, run, liftIO}

prog : Async <Stdout> Int
prog = defer
  x <- liftIO (u => 20)
  y <- deferPure 22
  deferPure (x + y)
```

`defer` is a `do` block over the graded `Deferred*` family in the prelude
(`DeferredMappable.deferMap`, `DeferredApplicative.deferPure`/`deferAp`,
`DeferredThenable.deferThen`) rather than `Mappable`/`Applicative`/`Thenable`.
Every statement form (`x <- e`, a bare `e`, `let`), the refutable-pattern
lowering, and the layout rules are identical to `do`; only the two methods the
block lowers to differ — `deferThen`/`deferPure` instead of `andThen`/`pure`.
It exists so an effect-indexed constructor such as `Async (e : Effect) a`, whose
bind changes the effect index, can still be written in statement form. The
keyword is unrelated to Go's or Zig's scope-exit `defer`.

## Data types

```medaka
data MyBool =
  | MyTrue  -- inline sum
  | MyFalse
data MyOption a =
  | MySome a  -- with payload + type param
  | MyNone
data Shape =
  -- block form
  | Circle Float
  | Rectangle Float Float

data Point = Pt { x : Int, y : Int }  -- named-field variant (inline)
data Vec = { x : Int, y : Int }  -- SHORT form: single braced ctor,
-- name omitted → ctor name = tycon
-- (`Vec`); == `data Vec = Vec { … }`.
-- Only for a lone `{ … }` ctor with
-- no `|`; multi-ctor stays explicit.
data Event =
  -- named-field variant (block)
  | Click { x : Int, y : Int }
  | Scroll Int

data MyColor =
  | MyRed  -- deriving
  | MyGreen
  deriving (Debug)

data Multi =
  -- deriving MAY sit on its own
  | Foo  -- indented line
  | Bar
  deriving (Debug)

-- one-line decl, deriving inline
data Flag = On | Off deriving (Eq)

p = Pt { x = 1, y = 2 }
p2 = Pt { p | y = 9 }  -- variant functional update (copy p, override y)
```

**The base of `Con { v | .. }` must be known to hold a `Con`.** Where the type has one
constructor, any base is. Where it has more, the base is a name an as-pattern bound over
a pattern of that constructor, and nothing else: not a parameter, a `let`, a call, a
field read, nor the scrutinee of a `match` inside the constructor's arm. Any other base
is the type error `T-VARIANT-UPDATE-BASE`.

```medaka
data Shape = Circle { r : Int } | Rect { w : Int, h : Int }

widen : Shape -> Shape
widen (s@(Rect { ... })) = Rect { s | w = 9 }  -- `s` is bound over a pattern of `Rect`
widen other = other
```

**`deriving` may sit inline or on its own indented line, after either decl shape.** A
one-line decl accepts both `data Flag = On | Off deriving (Eq)` and

```medaka-nocheck: accepted, but not fmt's canonical rendering — see the paragraph below
data Flag = On | Off
  deriving (Eq)
```

The two placements parse to the same declaration: the AST records only the derived
names, not where the source put them. That is why the example blocks here only ever
show one of the two — every one is canonically `medaka fmt`-formatted, and `fmt`
resolves the choice by width alone. A multi-constructor decl renders as one group:
on a single line when it fits (`Flag` above), and otherwise fully broken, variants
to a `|` block AND `deriving` to its own indented line (`MyColor`/`Multi` above). A
single record-shaped constructor never gets a `|`: it stays `data P = P { x : Int }`
on one line, and when its fields do not fit it breaks inside the braces, one field
per line with a trailing comma, `}` back at the decl's column, and `deriving` on its
own indented line below. A one-line variant list with an own-line `deriving` is
therefore legal input that `fmt` never emits.

**A program's own type may share a prelude type's name** (`Option`, `Result`,
`Ordering`, `Socket`, …), as a `data`, `newtype` or `type` declaration. Inside
the program the name means the program's type; the prelude's type is still
reached through its own constructors and functions (`Ok`, `resultOr`), and a
mismatch between the two names both origins. What a program cannot declare is a
built-in type's name (`Int`, `String`, `List`, …), a prelude constructor's name
(`data Result = Ok Int` is refused; #3471), or a prelude interface's name. Each
of these errors is located at the declaration.

```medaka
data Result a = Good a | Bad deriving (Debug)

describe : Result Int -> String
describe r = match r
  Good n => "good \{intToString n}"
  Bad => "bad"

fallback : Int
fallback = resultOr 7 (Err "the prelude's Result")
```

## Records

A record is just a single-constructor `data` type with named fields. There is no
separate `record` keyword — write `data X = { … }` (the constructor is named after
the type) or the explicit `data X = X { … }`.

Because there is no keyword, **`record` is an ordinary identifier** (#62): it is
legal as a value, a parameter, a field name, a type name, an interface method,
or a module name (`import record.*`). Only the removed *declaration* shapes are
still rejected, with a hint naming the `data` replacement — see the
shape-coverage list under "Reserved words / keywords" below for exactly which.

⚠️ `docs/spec/language-design.md` still shows the removed brace-less `record`
form as the product-type syntax. That section is stale; this file is ground
truth for what the current binary accepts.

```medaka
data Person = { name : String, age : Int }  -- record = single-ctor named data
-- (ctor implicitly named `Person`)
-- equivalent explicit form: data Person = Person { name : String, age : Int }

p1 = Person { name = "Alice", age = 30 }  -- construction (all fields required)

name = "Bob"
age = 40
p2 = Person { name, age }  -- pun shorthand (name = name, ...)

n = p1.name  -- field access
p3 = { p1 | age = 31 }  -- functional update

data Address = { city : String }
data PersonA = { address : Address }
pa = PersonA { address = Address { city = "NYC" } }
pa2 = { pa | address.city = "Boston" }  -- a dotted path updates a nested record; the base is evaluated once
pa3 = { pa | address = { pa.address | city = "Boston" } }  -- the same update written out

data Boxed =
  | { x : Int }  -- deriving on a record-shaped data type
  deriving (Debug)
```

A record head names the constructor of its spelling. A construction, a pattern or an
update (`R { v | .. }`) through a type imported without `(..)` is an unbound constructor,
the same rule as `R 5`: `import shapes.{Rect}` and `import shapes.Rect` both reject the
head with `R-UNKNOWN-CTOR`, whose remedy is `import shapes.{Rect(..)}`. The accepted
spelling:

```medaka-project
-- file: shapes.mdk
public export data Rect = { w : Int, h : Int }
-- file: main.mdk
import shapes.{Rect(..)}

r = Rect { w = 2, h = 3 }
main = println (intToString r.w)
```

## Type aliases & newtypes

```medaka
type Name = String
type Wrapper a = Option a
newtype UserId = UserId Int
newtype Age = Age Int deriving (Eq)
```

Every type variable a `data`, `newtype` or `type` declaration uses is one of its
parameters: `data T = T a` and `type Q = List a` are refused (`R-UNBOUND-TYPE-VAR`), and the
only existential a constructor binds is an authority (`EFFECTS-SEMANTICS.md`). A parameter the declaration does not use
(`data T a = T`) is allowed. The same holds for a variable that ends an effect row:
`data Task = Task (Unit -> <e> Int)` is refused, and `data Task (e : Effect) = ...` declares it.

## Declared parameter kinds (`(p : Kind)` on a head)

A type parameter's kind is written on the declaration head; `Kind ::= Type | Effect
| Authority Label | Authority Label* | Kind -> Kind | ( Kind )`, arrow
right-associative; the `*` makes the parameter range over the label's patterns. `Type`, `Effect`
and `Authority` are ordinary identifiers recognised only in kind position (not
keywords). Partial annotation is the common case. An UNANNOTATED parameter is never
`Effect`- or `Authority`-kinded — a parameter used as an effect row (an arrow's `<e>`
tail, or an `Effect` slot of another type) MUST be declared, or
`T-EFFECT-KIND-MISMATCH` is reported at the field that demands it; a parameter used as
an authority (`String @p`, `<L p>`, an `Authority` slot) MUST be declared `(p :
Authority L)`, and `L` must declare a domain (`effect L Prefix`, `Set` or
`Product`): an atomic label, `IO` included, has no authorities to range over.
`impl` heads take no annotation, and an `interface` head takes no `Authority`
kind. Spec: `docs/spec/EFFECTS-SEMANTICS.md` §4.1, §6.1–§6.5.

```medaka
data Async (e : Effect) a = Done a | Suspend (Unit -> <e> Async e a)
newtype Box (e : Effect) = MkBox (Unit -> <e> Unit)
type LaterInt (e : Effect) = Async e Int
interface Suspendable (f : Effect -> Type -> Type) where
  suspendThen : f e a -> (a -> <e> f e b) -> f e b
-- the prelude's `DeferredThenable` has this head

data Wrap (g : (Type -> Type) -> Type) = W (g Option)  -- Effect-free arrow kinds may also be written
data Phantom (e : Effect) a = Phantom a  -- legal: declared, never used
data Handle (p : Authority FileRead) = Handle (String @p)  -- an authority index, its field qualified
newtype Boxed (p : Authority FileRead) = MkBoxed (Handle p)  -- the index passed on
type Cfg = Handle "config/*"  -- a literal index; `Handle *` is the whole domain
```

## Interfaces & implementations

```medaka
interface Eq2 a where
  eq2 : a -> a -> Bool

interface Ord2 a requires Eq2 a where
  compare2 : a -> a -> Ordering
-- superclass constraint: its arguments are type variables of the interface

interface Greeter a where
  -- default method body
  greet : a -> String  -- the default body's sig MUST mention `a`
  greet x = "Hello!"  -- (dispatch needs it in the signature)

interface Empty a  -- marker interface (no `where`)

data Widget = Widget

impl Empty Widget  -- an impl needs no `where` either, when its interface has no methods

impl Eq2 Int where
  eq2 a b = a == b

data Box a = Box a

impl Eq2 (Box a) requires Eq2 a where
  eq2 (Box x) (Box y) = eq2 x y
-- conditional impl
```

Write several clauses for a default, next to each other; every one is kept, in order,
typed against the method's signature, and they take the same number of parameters (see
Function definitions). A clause may have equation guards, as a function's may. A clause
of a member after another member's default is an error (`clauses of ... must be
contiguous`); signatures between the clauses do not separate them.
The clauses of an `impl`'s method are held to the same rule, and an interface member has
one signature. A default needs it: a member with a default body and no signature is
refused (`R-DEFAULT-WITHOUT-SIGNATURE`).

The arguments of a superinterface are type parameters of the interface that requires it:
`interface Sub a requires Sup b` is refused (`R-UNBOUND-TYPE-VAR`), and so is an `impl`'s
`requires` clause that names a variable its head does not. An interface takes one type
per parameter wherever it is named, in an `impl` head, a constraint or a `requires`
clause: `impl Display Int Int` is refused (`T-WRITTEN-KIND-MISMATCH`).

An impl method body accepts the same equation-guard shapes as a top-level
multi-clause function — inline `| cond = body`, an indented `| … = …` arm
block, and multiple guarded/unguarded clauses stacked by name (#508):

```medaka
interface Eq2 a where
  eq2 : a -> a -> Bool

interface Ord2 a requires Eq2 a where
  compare2 : a -> a -> Ordering

data T = T Int

impl Eq2 T where
  eq2 (T a) (T b) = a == b

impl Ord2 T where
  compare2 (T a) (T b)
    | a < b = Lt
    | a > b = Gt
    | otherwise = Eq

main = println (compare2 (T 1) (T 2))
```

There are no **named impls** (`impl Name of Iface Ty where`), no `default impl`, and
no `@Name` impl-hint at a use site — all three were removed together (a plain `impl`
covers every case; overlap resolves by picking the most-specific instance
automatically). See "Removed — do not use".

## Modules — import / export

A module lives in its own file; import paths are relative to the project root
(`medaka.toml`). The forms below (in a `main*.mdk` consumer of `utils.mdk` /
`colors.mdk` / `m.mdk`):

```medaka-project
-- file: utils.mdk
export greet = "hi"
export helper = "help"
-- file: colors.mdk
public export data Color = Red | Green | Blue deriving (Debug)
-- file: m.mdk
export f = 1
public export data T = TA | TB
export g = 2
-- file: main_single.mdk
import utils.greet  -- single name
main = println greet
-- file: main_group.mdk
import utils.{greet, helper}  -- group
main = println (greet ++ helper)
-- file: main_wildcard.mdk
import utils.*  -- wildcard
main = println greet
-- file: main_type.mdk
import colors.{Color(..)}  -- type + all its constructors
main = println (debug Red)
-- file: main_mixed.mdk
import m.{f, T(..), g}  -- mixed
main = println (f + g)
-- file: main_reexport.mdk
export import list.{reverse, take}  -- re-export
main = println (reverse (take 2 [1, 2, 3]))
```

### The module qualifier

Every import also binds the module's own name as a **qualifier**: the last segment of
the module path in CamelCase, each `_`-separated word capitalized (`map` → `Map`,
`hash_map` → `HashMap`, `crypto.sha256` → `Sha256`, `u32` → `U32`). Whatever names the
import form brings into scope, everything the module exports can be written through
the qualifier, in each position a module alias covers (below): a value `Map.size`, a
type `Map.Map k v`, a constructor `Json.JNull` in an expression or a pattern, an
interface in an `impl` head or a constraint.

```medaka-project
-- file: paint_box.mdk
public export data Paint = Red | Blue

export name p = match p
  Red => "red"
  Blue => "blue"

export mix a b = name a ++ "+" ++ name b
-- file: main.mdk
import paint_box.{mix}

first : PaintBox.Paint
first = PaintBox.Red

main = println (mix first PaintBox.Blue ++ " / " ++ PaintBox.name first)
```

| form | qualifier |
|---|---|
| `import m` | `M.`, and nothing else: the bare form binds no unqualified name |
| `import m.{a, b}` / `import m.*` / `import m.{T(..)}` | `M.`, beside the names the form binds |
| `import m as A` | `A.` only. `as` names the qualifier, so `M.` is not bound |
| `import a.b` | the module `a.b` when there is one, bound as `B.`; otherwise the name `b` of the module `a`, with `A.` |

`import a.b` reads a module first. Where a module `a.b` exists and the module `a` also
exports a name `b`, `import a.b` is the module and `import a.{b}` takes the name.

A qualifier is not a value, a type or a constructor, so it collides with none of them:
`import map.{Map}` gives the type `Map` and the qualifier `Map.` at once. Two imports
whose modules derive one qualifier (`path` and `support.path`) share it, as two
`import … as A` of one alias do: `Path.name` means whichever of the modules exports
`name`, and is an ambiguous-occurrence error when both do, resolved by giving one of
them an `as`. A qualifier an `as` writes is that module's alone: beside
`import support.path as Path`, `import path.{baseOf}` binds no `Path.`. The implicit
prelude has no qualifier until a file imports it (`import core` binds `Core.`).

A module's exports fall into nine namespaces
(`compiler/frontend/resolve.mdk`'s `ExpNs` block): values, types,
constructors, type→constructor sets (what `T(..)` expands), field owners,
interfaces, interface methods, effect labels, and newtype constructors
(always module-private — never importable or re-exportable). The block
carries one further descriptor that binds no names and so has no row below:
which exported types withhold their constructors (`export data` without
`public`), a subset of the types namespace that only sharpens a diagnostic.
The table states, for each form, whether it brings a namespace's names into
scope (`import`) or forwards them across a re-export hop (`export import`):

| Namespace | `import m.name` / `.{a, b}` | `import m.{T(..)}` | `import m.*` | `import m as A` | `export import m.{...}` | `export import m.*` |
|---|---|---|---|---|---|---|
| Values | yes | — | yes | yes, as `A.name` | yes | yes |
| Types | yes | yes (the type itself) | yes | yes, as `A.Name` | yes | yes |
| Constructors | no (rejected, #3314) | yes | yes | yes, as `A.Ctor` | only through `T(..)` | yes |
| Type→ctor sets | — | yes (what `(..)` expands through) | — | — | yes | yes |
| Field owners | travels with the owning type | travels with the owning type | travels with the owning type | travels with the owning type | yes | yes |
| Interfaces | yes | — | yes | yes, as `A.Iface` | yes | yes |
| Interface methods | the named method only (`import m.{I}` binds no bare method, SHADOW-SEMANTICS L2) | — | every method of every exported interface | none bare; re-keyed under `A.name` | yes | yes |
| Effect labels | yes, ALL of `m`'s labels — any import installs the whole set, not just the named ones | — (rejected on a label, see below) | yes | yes, bare — never `A.`-qualified | the named labels only | yes |
| Newtype constructors | no | no | no | no | no | no |

The wildcard form (`import m.*`) brings in every namespace `m` exports — see
the table above — but a name a selective import or a dotted name binds answers
over one a wildcard binds: a value, method, type, interface or effect label
(SHADOW-SEMANTICS L3, NS2). Constructors are the exception for now: an explicit
`T(..)` and a wildcard that bring two constructors of one spelling are ambiguous
(NS3). A selective import can likewise name an exported effect label
directly (`import eff.{Logging, doLog}`) — `(..)` on a label is rejected,
since a label has no members for `(..)` to bring in (`import
eff.{Logging(..), doLog}` fails with a diagnostic saying so).

A selective member list may **not** name a `data` constructor directly
(`import colors.{Red}` is rejected — `Red` is a constructor of `Color`, not a
type). Bring its constructors in as a set with `Color(..)`, or alias the
module and write `C.Red` (#3314).

Export forms:

```medaka-project
-- file: exports_demo.mdk
export foo x = x
-- export the following declaration

public export data Shade =
  | Light  -- export type + constructors
  | Dark
export data Hidden = HiddenCtor  -- abstract export (type only)
-- file: main.mdk
import exports_demo.{foo, Shade(..), Hidden}
main =
  println
    (foo (match Light
      Light => "l"
      Dark => "d"))
```

**`public` only applies to `data`.** `public export data` (`VisPublic`) exports the type
**and** its constructors; plain `export data` (`VisAbstract`) exports the type only —
its constructors stay private, so callers can pattern-match nothing and construct nothing
directly. Referencing a self-named abstract constructor through a module alias
(`import m as A`, then `A.Hidden` where `data Hidden = Hidden`) names the abstract
export directly (``unknown constructor `A.Hidden`: `Hidden` is exported abstractly by `m`;
declare it a `public export data` in `m` ``), as the bare spelling does, rather than the
generic `Unbound variable` a plain missing name gets
(#3313). Every other exportable declaration — `interface`, `impl`, `type` (alias),
`newtype`, `extern`, a plain binding/function, `import` (as `export import`) — takes only
bare `export`; there is no public/abstract distinction for them, so writing `public` in
front of one is a mistake, not an alternate spelling. `export interface Foo a where …`
and `export impl Foo Int where …` are the valid forms (both used already, in
`stdlib/core.mdk`, above); `public export interface Foo a where …` is rejected with
`` `public` applies only to `data` declarations; write plain `export` ``, caret on the `public` token.

`export import` carries a name along a chain of re-exports, including a name that
originates in the implicit prelude module `core`: a module that writes
`export import core.{filter}` makes `import <mod>.{filter}` resolve in a third module,
at every hop. (`filter` itself needs no import, since `core` is the prelude; the form
matters to a module publishing a curated surface.) A name an `export import` list
writes answers over the same name from an `export import m.*`, and two lists that write
one name for two declarations are the error `R-DUPLICATE-REEXPORT`. It carries what `core` exports, as
from any other module: naming one of core's private helpers in `import core.{helper}` or
`export import core.{helper}` is an error at the member.

### Import aliasing (`as`)

Two forms, both of which make a name collision between modules resolvable. Landed
2026-07-13 (before that, `as` parsed and was silently ignored).

```medaka-project
-- file: emit_a.mdk
export emit = "A"
-- file: emit_b.mdk
export emit = "B"
-- file: main.mdk
import emit_a as EA  -- module alias: refer to EA.emit
import emit_b.{emit as emitB}  -- member alias: rename one value
main = println (EA.emit ++ emitB)
```

| form | meaning |
|---|---|
| `import m as A` | qualifies the module's whole namespace, not a per-entity-kind list — see the namespace-carriage table above (`A.name`/`A.Name`/`A.Ctor`/`A.Iface`), matching Haskell's `import qualified` and Rust's paths. Does **not** bind any of these bare. `A.Ctor` also reaches a constructor `m` only carries through an `export import` re-export hop. It is `m`'s constructor whatever other `Ctor` the importing module declares or imports, so two aliases keep two modules' same-named constructors apart (SHADOW-SEMANTICS NS6). |
| `import m.sub as A` | same, for a nested module path |
| `import m.{a as b, c}` | binds `m`'s `a` as `b`, plus `c`. Does **not** bind bare `a`. |
| `import core as C` / `import core.{a as b}` | the implicit prelude takes both forms like any other module (#95). The bare prelude names stay in scope either way — an explicit `core` import adds spellings, it never replaces them. The alias surface is core's EXPORTS, so a private core helper is not reachable as `C.name`. |

**An alias REPLACES the unqualified import and the module's own qualifier** (like
Python's `import x as y`, or Haskell's `qualified … as`). That is what makes a collision resolvable: `import emit_a as A`
and `import emit_b as B` puts both modules' `emit` in scope, as `A.emit` and `B.emit`.

**Interface methods follow the same rule.** `import m as A` binds `m`'s methods as
`A.method` only; the bare `method` stays unbound until a selective import
(`import m.{method}`) or a wildcard brings it in. `import m.{I}` (an interface name)
binds no bare method name either. What every import form shares, aliased or not, is
dispatch: importing a module in any form brings its `impl`s into scope, the same rule that
makes a bare `import map` (binding only the qualifier `Map.`) still change dispatch behavior (see
stdlib import forms, above).

**A bare name means one declaration, chosen by scope alone** (SHADOW-SEMANTICS L1-L5).
The rungs, innermost first: local binders; the module's own top-level declarations
(including the methods of its own interfaces); explicit imports (`import m.{x}`,
`import m.{y as x}`); wildcard imports; the prelude. No impl, receiver type or syntactic
position takes part, so `length xs`, `xs |> length` and `map length [xs]` all mean the
same `length`. An explicit import of a name the module also declares at top level is an
error at the import member; a wildcard import loses to the module's own declaration
silently. The same holds for a constructor, type, interface or effect label the module
declares: `import m.{T(..)}` beside an own `T`, or beside an own constructor that `T(..)`
brings, is an error at the member (SHADOW-SEMANTICS NS1). What the module
exports follows the same order in each namespace: its own exported declaration hides one of
the same spelling that an `export import m.*` would carry (SHADOW-SEMANTICS L10). An interface method and a
top-level function of one name in one module is a duplicate-declaration error. Record
fields are not bare bindings (`w.size` reads a field).

**A member RENAME of a method binds only its alias; so does a module ALIAS.**
`import m.{size as sz}` binds the local name `sz` to `m`'s method and nothing else, so a
module that also declares its own `size` keeps that one for the bare `size`, and `sz`
reaches the method past it. `import m as M` does the same under the dotted spelling
`M.size`. This is the only way to reach a method that a nearer rung hides (L8): the
prelude, aliasable as of #95, is the case where it is easiest to hit, because its names
are in scope everywhere without an import. Pinned at
`test/shadow_fixtures/x19_prelude_module_alias_escapes_shadow.mdk` (module alias) and
`test/shadow_fixtures/x20_prelude_member_rename_lands_on_shadow.mdk` (member rename); both
print `(False, True)`. A module's own top-level binding named like the alias wins over the
alias: with `import m.{size as sz}` and a top-level `sz`, `sz` is the module's own.

Rules, each a real error rather than a silent no-op:

| rejected form | why |
|---|---|
| `import m.{a} as A` | group + alias is contradictory (the group already binds names unqualified) |
| `import m.* as A` | wildcard + alias, same reason |
| `import m as l` | a module alias must be **Uppercase** — it is used as a qualifier (`A.name`), and a lowercase one would be ambiguous with `record.field` |
| `import m.{Foo as Bar}` | only a **value** member can be renamed. Impl coherence and constructor identity resolve on the REAL name globally, so aliasing a type/ctor/interface would be a soundness hole, not a rename |
| `export import m as A` | an alias is FILE-LOCAL. Re-exporting `A.name` would export a name no importer could write |

A qualified VALUE reference `A.name` is lowered by `frontend/desugar.mdk` to the flat name
`A.name` (a dot cannot occur in an identifier, so it cannot collide), and
`types/private_mangle.mdk` maps it back to the origin module's real symbol — no dotted
name reaches the emitted code.

A qualified TYPE `A.Name` takes the other route, and the difference is forced by what a
type's identity is. `frontend/parser.mdk` folds the two tokens into one dotted type-head
name, and `frontend/resolve.mdk` attributes it to `m` and SHORTENS it to `Name` in the
same step — a type's identity is the pair (name, declaring module), so `A.Name` left
spelled that way would be a different type from the `Name` an `import m.{Name}` denotes.
Downstream of resolve the two spellings are indistinguishable, which is the point:

```medaka-nocheck: names a sibling module that only exists in this example
import m as A
import m.{Name}

viaAlias : A.Name -> Int   -- the same type as `Name` below, not a copy of it
byName : Name -> Int
```

A qualified CONSTRUCTOR `A.Ctor` (expression and pattern position) and a qualified
INTERFACE `A.Iface` (predicate, `impl` head, `requires`) both parse and resolve to
`m`'s declaration, the same as a type: a constructor and an interface are each
identified by the module that declares them and the name, so `A.Ctor` and `B.Ctor` are
two constructors, and neither is a `Ctor` the importing module declares itself.

### Test siblings

A `foo_test.mdk` beside `foo.mdk` is the test sibling of `foo`: same directory, the file
name with `.mdk` replaced by `_test.mdk`, one level only. A sibling may import any top-level
name of `foo`, exported or not: private values and types, the constructors of `export data`
types, private interfaces, and the names `foo` itself imports. It sees only its own subject's
names. Two errors guard that privilege.

A file whose name does not end in `_test.mdk` cannot import a `*_test.mdk` module. The
import is rejected with `R-TEST-MODULE-IMPORT`, located at the `import`:

```text
import `foo_test` in <file>: `foo_test` is a test module; only `*_test.mdk` files may import one. Move the shared code out of the test file.
```

A sibling may import a private name but may not re-export it. A selective
`export import foo.{helper}` in `foo_test.mdk`, where `foo` keeps `helper` private, is
rejected with `R-PRIVILEGED-REEXPORT`:

```text
module `foo` does not export `helper`, and its test sibling may import it but not re-export it; drop `helper` from this `export import` or import it without `export`
```

## Externs (primitive declarations — see stdlib/runtime.mdk)

An `extern` you declare in your own code is a **foreign C call**. Its declared
effect row must name `FFI` — the compiler does not add the label for you, because a
row it rewrote would no longer be the row you read.

```medaka
extern foo : Int -> <FFI "c"> String
extern add2 : Int -> Int -> <FFI "c"> Int
extern cCurlVersion : Unit -> <FFI "c/libcurl"> String
```

The optional string parameter names the library, exactly as `<Exec "clang">` names a
binary. It is a **statement about where the call goes, not an enforcement** — the
linker decides what actually resolves. The parameter is host-qualified: `"c"` is the
C host and `"c/libcurl"` is a library on it. An extern's own row writes `"HOST"` or
`"HOST/LIBRARY"` with HOST `c` or `js`; anything else, bare `<FFI>` included, is
`T-FFI-NO-HOST`. A bound (a row on any other signature, or a policy) compares the
parameter as text: `"c*"` admits both `"c"` and `"c/libcurl"`, `"c"` admits only
`"c"`, and `"c/*"` does not admit `"c"`.

### Host bindings: the `bind` clause

By default an extern is a C function whose symbol is its own name. Indented
`bind` clauses under the signature say otherwise, one per host:

```text
extern fetchText : (url : String) -> <FFI "c/libfetch", FFI "js/fetch"> String
  bind c "fetch_text"
  bind js "fetchText"
```

`bind c "sym"` names the C symbol the native target links the call to; the
Medaka name is only the name the program uses. `bind js "name"` names the
JavaScript function for a JavaScript host. With no clause at all the declaration
is bound to `c` under its own name; a `js` binding is never implied, and a
declaration with only a `js` clause has no C binding, so the native target emits
no `declare` or call for it. Two Medaka names may bind one C symbol when their
signatures agree; when they disagree, the program is refused naming the symbol and
both Medaka names.

Each `FFI` atom in the extern's own row must have a binding for its host
(`T-FFI-UNBOUND-HOST`), and each written `bind` clause's host must be named by
an `FFI` atom of that row (`T-FFI-UNNAMED-HOST`): a declaration bound to both
hosts writes `<FFI "c", FFI "js">`, since each target calls its own host's
binding and the row is what a manifest states. A host bound twice is `T-FFI-DUPLICATE-HOST`; a host
other than `c` or `js` is `T-FFI-UNKNOWN-HOST`. A C symbol is
`[A-Za-z_][A-Za-z0-9_]*` (`T-FFI-C-SYMBOL`), a JavaScript name
`[A-Za-z_$][A-Za-z0-9_$]*` (`T-FFI-JS-NAME`). A bound written `<FFI "c*", FFI "js*">` on a non-extern signature is
unchanged.

Rules, each a located error when broken:

- The row must name `FFI`, joined with whatever else it names
  (`String -> <FFI "c", Net "a.com/*"> String` is fine). Omitting it is
  `T-FFI-UNLABELLED`.
- The row is written once, on the last arrow: the foreign function is called
  when its last argument is given. A row on an earlier arrow
  (`Int -> <FFI "c"> Int -> Int`) is `T-FFI-EARLY-ROW`.
- Only the types in `compiler/FFI-ABI.md` §1 may cross: `Int`, `Float`, `Bool`,
  `Char`, `String`, `Array Int`, `Unit`, and the fixed-width integers `U8`, `U16`,
  `U32`, `U64`, `I32` and `I64`. Anything else is `T-FFI-NONCROSSABLE`.
  An `Array Int` crosses as an argument only: a reached extern that returns one is
  refused with the same code by `build` and `check --target`, since a foreign call
  returns one value and the array would come with no length.
- `Bool` is C's one-byte `bool`: a result byte of 0 is `False` and any other is
  `True`. A C function that answers yes or no in an `int` is declared `I32` and
  compared with 0; declared `Bool`, only its low byte is read.
- A **nullary** `extern k : Int` is refused (`T-FFI-NULLARY`) — an effect row lives
  on an arrow's result, so a signature with no arrow has nowhere to write `FFI`.
  Write `extern k : Unit -> <FFI "c"> Int` and call it as `k ()`.
- C symbols beginning `mdk_` or `__mdk_`, and `main`, are the runtime's own
  (`T-FFI-RESERVED-NAME`); the rule judges the bound symbol, so an extern named
  `mdk_shim` may bind `shim_word`, and one named `nilWord` may not bind `mdk_nil`.
- `__setRef__` and `__fallthrough__` are the runtime's own names, and no program
  may declare them (`T-FFI-RESERVED-NAME`).
- One C symbol has one signature program-wide; two declarations binding the same
  symbol (by name or by a `bind c` clause) with different shapes is refused
  (`T-FFI-SYMBOL-SIGNATURE`).
- A module declares an extern name once (`R-DUPLICATE-DEF`).

`<FFI "c*">` is **not** an `<IO>` alias member, deliberately: an `<IO>` bound does not
admit `<FFI "c*">`, so a boundary has to say `FFI` literally to let a foreign call
through.

The externs in `stdlib/runtime.mdk` are the compiler's own catalog and are exempt:
they are the effect vocabulary rather than foreign declarations.

An `extern` spelled like one of them is the program's own foreign function, and
beats the prelude's name as any own definition does:

```medaka
extern log : Float -> <FFI "c"> Float

main = println (log 1.0)  -- libm's `log`, not the prelude's
```

It meets every rule above, so a prelude extern cannot be restated: `extern putStrLn
: String -> <Stdout> Unit` is `T-FFI-UNLABELLED`. A program that wants the
prelude's function calls it without declaring it.

An `extern` spells its labels out: `IO` is shorthand for what a target grants, and
an extern's row is the same on every target (`T-FFI-IO-ROW`).

### Extern types

An `extern data` head declares an opaque type whose values only the runtime
catalog's externs produce, as the prelude's `Socket` and `ListenSocket` are:

```medaka
export extern data Channel (h : Authority Net)
```

It has no constructors, derives nothing and cannot be `public`: a constructor
list, a `deriving` clause or `public export extern data` is a parse error. So
the externs that return one are its only proof sources, and an
`Authority`-kinded parameter is the authority the opening extern was granted
(`netTcpConnect : (host : String) -> Int -> <Net host> Result String (Socket
host)`). At runtime a value is whatever the C side returned, one tagged word;
nothing is boxed. A foreign extern cannot return one, since its types must cross
the C boundary and an extern type does not. So an `extern data` a program
declares for itself names a type with no values.

### Linking a C library

A foreign call needs its library on the link line. Declare it in the project's
`medaka.toml`, keyed by library name, valued by the directory to search (omit the
value to use the linker's default search path):

```toml
[foreign-libraries]
mylib = "vendor/lib"
# System libraries need no search directory.
curl = ""
```

`mylib = "vendor/lib"` becomes `-Lvendor/lib -lmylib`. Directories are resolved
relative to the project root. A package the project depends on may declare libraries
too: their names are linked and their directories are not searched
(`docs/spec/MANIFEST.md`, `[foreign-libraries]`). Blank lines and lines whose first non-whitespace
character is `#` are comments and declare no library. A declared library that
does not resolve is a `B-FFI-LIB-NOT-FOUND` diagnostic naming the library, the
manifest key, and the manifest path — not a raw linker wall. A project with no
`[foreign-libraries]` section links exactly as before.

A foreign call runs through the binding of the host the target calls foreign
code through: `c` for a native build, `js` for `--target wasm`. A reached extern
with no binding for that host is refused at its declaration, with the hosts it does
bind, by `check --target`, `build` and `test --native` (`T-TARGET-NO-BINDING`), and `medaka run` (the tree-walking interpreter), which
calls foreign code through no host, refuses every reached user FFI extern.

⚠️ `<FFI "c*">` tracks **authority, not memory safety**. A foreign function shares the
address space and the GC heap; nothing in the effect system detects or prevents a
bad pointer. See `docs/KNOWN-GAPS.md`.

## Tests (declaration forms)

```medaka
prop "commutative" (x : Int) = x + 0 == x
```

A property body must have type `Bool`. Its annotated parameters describe the
inputs generated by the test runner; a body of another type is a type error.

`bench "name" = expr` no longer parses — see "Removed — do not use".

## Attributes

An attribute goes above a declaration's signature, or above a definition that
has none, and above `export` when the declaration has it. The usual shape:

```medaka
@deprecated "use bar"
foo : Int -> Int
foo x = x

@inline
bar : Int -> Int
bar x = x

@must_use
baz : Int -> Int
baz x = x
```

An attribute may stand above any declaration, an `extern`, a type, an interface, an
`impl` or an `import` included. It is metadata: the declaration under it declares, and
exports, exactly what it would without the attribute.

The names are `deprecated`, `inline`, `must_use` and `noinline`. Any other name is
a parse error. `@deprecated` takes its message optionally, and the others take none.

`@noinline` keeps a top-level function a separate symbol in a native binary:
every define the LLVM backend emits for it, its float and raw workers
included, carries LLVM's `noinline`, so a check that reads its machine code
(the PDS constant-time gates disassemble their crypto helpers) has a
definition to read. It applies to functions defined with parameters. A
top-level binding to a lambda (`f = x => …`) compiles to a global holding a
closure, whose body it does not mark, and on a declaration that is no
function (`data`, `impl`, …) it does nothing. Other engines emit no `noinline`
attribute, but the Core IR passes `inline-trivial-calls`,
`propagate-literal-globals` and `inline-small-calls` honour it for every engine:
a call to a marked function is kept, and a marked zero-parameter literal value
is not propagated into its uses.

## Refs

Mutable state lives in a `Ref` cell, not in the binding. Mutation is untracked
(no effect label). Construct with `Ref v`, write with the `:=` operator, read
with the `!` operator — the OCaml spelling:

```medaka
main =
  let count = Ref 0  -- immutable BINDING of a mutable CELL
  count := 42  -- `:=` writes the cell (the same write as `setRef count 42`)
  count := !count + 1  -- `!` reads the cell; `:=` is right-assoc, low prec
  println !count  -- => 43
```

`x := e` is surface sugar for the runtime's ref write (type
`Ref a -> a -> Unit`), so `x` must be a `Ref`; a non-`Ref` left side is a
type error. The write is named by a generated name no program can bind, so a
binding, import, parameter or local of your own called `setRef` does not
capture it. `setRef` may still be called directly; a written `setRef` is
whatever the name denotes where it is written.

`!x` reads the cell. It binds TIGHTER than function application, so `f !x` is
`f (!x)` — no parentheses needed in argument position. `.value` remains a valid
spelling of the same read (`!x` and `x.value` are the same operation), but `!`
is the canonical one.

A record may declare a field named `value`. On a value of that record type
`r.value` is the record's field; `!r` is always the `Ref` read. The type of `r`
may come from later in the same expression, as in `map (r => r.value) rows`.
Where nothing gives `r` a type by the end of the declaration, or `r` is the
parameter of a local function that is closed first, `r.value` is the `Ref` read.

⚠️ `!` is NOT boolean negation — `not` is, and it is the only spelling. Applying
`!` to a `Bool` is a located error (`T-BANG-ON-BOOL`) naming `not`.

## Map / Set literals

Requires an explicit named import of the module *and* the type — a bare
`import map` / `import set` does not bring any names into scope:

```medaka
import map.{Map, get}
import set.{Set, has}

main =
  println (get "a" Map { "a" => 1, "b" => 2 })
  println (has 2 Set { 1, 2, 3 })
```

One brace holds one kind of item: `field = value` and bare field names, `key => value`
entries, or single elements. The first item that is not a bare name says which, and an
item of another kind, as in `Set { 1, 2 => 3 }`, is a parse error.

## Comments

```medaka
-- line comment
{- block comment {- nests -} -}

-- > 1 + 1        -- doctest side-channel: `-- > expr` then the expected value
-- 2
-- > match 1 + 1  -- an input line indented under the one above continues it
-- >   2 => "two"
-- >   _ => "other"
-- "two"
main = println "ok"
```

### Shebang line

A file whose first line starts with the two characters `#!` has that line
skipped, from offset 0 up to (not including) its newline, so every later token
keeps its real line and column. A `#!` anywhere else is a lex error. `medaka
fmt` keeps the line verbatim as the first line. Use `#!/usr/bin/env -S medaka
run` (plain `env` passes `medaka run` as one argument on Linux, which fails),
then `chmod +x` the file.

## Layout notes

- **Indentation-sensitive** (INDENT/DEDENT/NEWLINE). No braces for blocks.
- For the exact wrapping rules, see `LAYOUT-SEMANTICS.md` §11. In brief:
  a deeper-indented line continues the current logical line (no `INDENT`) when
  the previous token is a trailing-continuation operator, **or** the line starts
  with a leading-continuation operator from §5.0 of `LAYOUT-SEMANTICS.md`
  (a leading `-` requires an immediate ASCII space), **or** the previous token
  can end an expression and the new line starts with an atom.
  Otherwise the deeper line opens a block, causing a parse error in expression-RHS
  position.
- `then` **may** start a line — like `else`, a leading `then` continues the
  enclosing `if` (§5.4 of `LAYOUT-SEMANTICS.md`).
- Tabs round to the next multiple of 8 (`LAYOUT-SEMANTICS.md` §3); mixing a tab
  after spaces in indentation can produce surprising column values.

## Removed — do not use

These constructs previously existed (or were briefly floated in this file) and no
longer parse. Each has a dedicated, located parser diagnostic — the parser doesn't
just choke, it names the removal and points at a replacement. Tree-wide gate:
`test/check_removed_constructs_test.mdk`.

| removed | replacement |
|---|---|
| the `record` keyword, `record X = { … }` | `data X = { … }` (a record is a single-ctor named `data` type — see Records). ⚠️ Unlike every other row here, the *word* `record` is **not reserved** (#62) — it is an ordinary identifier, and only the removed declaration SHAPE is diagnosed |
| the `function` keyword (point-free-by-last-arg sugar) | point-free `match` lambda: `x => match x  …` |
| backtick infix, `` x `f` y `` | prefix application: `f x y` |
| `let mut` | immutable `let` + a `Ref` cell for mutable state (see Refs) |
| `let PAT = EXPR else DEFAULT` (let-else) | `if let PAT = EXPR then … else DEFAULT`, or `match` |
| named impls, `impl Name of Iface Ty where` | a plain `impl Iface Ty where` — overlap resolves to the most-specific instance automatically |
| `default impl Iface Ty where` | a plain `impl Iface Ty where` |
| `@Name` impl-hint at a call site (`combine @Additive`) | n/a — named instances are gone, so there is nothing left to hint at |
| block field assignment, `v.x = e` and `a.b.c = e` | record update: `{ v \| x = e }`, nested `{ a \| b = { a.b \| c = e } }` — bindings are immutable, and the assignment never typechecked (#3744) |
| `bench "name" = expr` | `test/bench.sh` — no runner ever consumed the declaration, so it typechecked and then did nothing (#2291). The *word* `bench` stays reserved so the removal is diagnosed rather than mis-parsed |

---

## Reserved words / keywords

These spellings are **never legal as an ordinary identifier** — a variable,
function, field, or pattern-binding name. Every one of them comes from the
lexer's own keyword table, `keywordOrIdent`; any spelling not in that table
lexes as a plain `TIdent` and is fair game as a name.

⚠️ **Derive the set; do not trust the list below or any count.** This section
said "31" while `record` was still reserved and would have gone on saying it:

```sh
grep -n '^keywordOrIdent "' compiler/frontend/lex_scan.mdk | sed 's/.*"\(.*\)".*/\1/' | sort
```

⚠️ **If `medaka check` reports `expected a dedent` (or another confusing,
mis-located error) on code that looks syntactically fine, check whether one of
your identifiers is on this list first** — that is the classic symptom of
hitting a reserved word where the parser expected a name, and it is a much
more common cause than an actual parser bug.

As of 2026-09-02 that command yields 31 spellings:

```
as        bench     data      default   defer     deriving  do
effect    else      export    extern    function  if        impl
import    in        interface let       match     mut       newtype
of        prop      public    rec       requires  test      then
type      where     with
```

⚠️ **`record` is NOT on this list.** It was, until #62; it is now an ordinary
identifier — see "Removed — do not use" above, and `keywordOrIdent`'s own
comment in `compiler/frontend/lex_scan.mdk` for why it was freed while `mut` and
`function` were deliberately kept.

They fall into three groups, by how misusing one as an identifier actually
fails:

1. **Clean, located `P-RESERVED-KEYWORD` diagnostic** — the common case, and
   the one `reservedIdentKeyword` (`compiler/frontend/parser.mdk`) drives
   wherever a pattern/identifier is expected. It produces a message of the
   shape `` `test` is a reserved keyword — it can't be used as a variable or
   pattern name. Rename it (e.g. `test_`). `` with a machine-applicable fix
   (`medaka check --json` reports diagnostic code `P-RESERVED-KEYWORD` — see
   `compiler/DIAGNOSTIC-CODES-DESIGN.md`). Derive the members rather than
   trusting a list:
   `grep -n '^reservedIdentKeyword T' compiler/frontend/parser.mdk`
2. **Reserved-but-removed constructs** — `mut`, `function`, `with` have *no
   remaining valid grammar use at all* (unlike group 1's keywords, which are
   legal in their own declaration form — just not as a name elsewhere). A
   dedicated pre-grammar scan in `parse_hints.mdk` (`prescanWalk`, via
   `prescanTokHit`) catches every occurrence of these three
   before the generic diagnostic ever fires, and reports the *removal*
   directly — e.g. a bare `mut = 5` fails as `` `let mut` has been removed —
   bindings are immutable… `` (verified on the current binary; diagnostic code
   `P-PARSE`, not `P-RESERVED-KEYWORD` — these are removal errors, not
   reserved-identifier errors).
   The removed `record` **declaration** is diagnosed the same way, but by
   `recordHeadIdx` (run from `prescanLineStart`), which keys on the construct's SHAPE rather than on the
   word — which is exactly what lets the word itself be a name. Because it is
   shape-keyed, its coverage is a defined set rather than "any `record`", and
   that set is worth knowing. It fires on a top-level line starting
   `record Upper` (after an `export`/`public` modifier) that then either

   - has `= { … }` with **no `|`** in the braces — one line, or with the braces
     indented below the `=`; or
   - reaches the end of its logical line with **no `=` at all** — the brace-less
     `record Person` / indented `name : String` form.

   A `record`-headed line outside that set (say `record Foo = someExpr`) gets an
   ordinary parse error, not the removal hint. That is the deliberate trade for
   freeing the word: the scan must never claim a line that could be valid code,
   and `record Foo = { r | x = 1 }` **is** valid — it defines a function named
   `record`.
3. **Contextual keywords** — `let`, `rec`, `if`, `then`, `else` are
   deliberately **absent** from `reservedIdentKeyword` because each is
   legitimately expected to follow a pattern in some position (`rec` after
   `let`, `if` as a match-arm guard's leading token, etc.), so the parser
   cannot treat their mere appearance as fatal. They are still reserved.
   Since #935, the unambiguous case — one of the five at the start of a
   **top-level** line, immediately followed by `=` or `:` — gets the same clean
   located `P-RESERVED-KEYWORD` (and the same `append _` fix) as group 1, via
   the `phCtxKw` rule of `prescanLineStart`:

   ```
   $ echo 'let = 5' > t.mdk && medaka check t.mdk
   t.mdk:1:0: `let` is a reserved keyword — it can't be used as a variable or pattern name. Rename it (e.g. `let_`).
   ```

   Used as an identifier in any *other* position (a parameter, a field, a
   `let`-bound local) one of these five still surfaces as a generic parse
   error with a confusing caret; that residue is the price of keeping the
   guard and `let rec` grammars recoverable.

None of these spellings can be redefined or shadowed as a name in any of the
three groups; group is only about *how clear the resulting error is*, not
whether the word is usable.

---

## Verification

Every ` ```medaka ` (single-file) and ` ```medaka-project ` (multi-file, using
`-- file: name.mdk` markers and one or more `main*.mdk` entry points) fenced
block in this file is extracted and run through `medaka check` by
`test/check_syntax_examples.sh`. A block tagged plain ` ``` ` (no language) or
` ```sh ` is prose/shell and is not checked; a block that is genuinely
grammar-illustration-only (not a full example) would be tagged
` ```medaka-nocheck: reason ` — none currently are. Run after any grammar
change:

```sh
make medaka                              # in a worktree
sh test/check_syntax_examples.sh         # POSIX sh; dash-compatible
```

Constructs are additionally exercised end-to-end by the `test/diff_compiler_*.sh`
gate suite (see AGENTS.md "Build & test").
