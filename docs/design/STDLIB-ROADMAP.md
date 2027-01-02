# Standard library roadmap: what is left to build

Status: working roadmap, revised 2026-11-29; the rulings of 2026-12-17 at the end of
section 8 amend the text above them and none of them is built. Every new module or export still goes
through the surface review (name, signature, rationale) before it is written. Section 0
says what has been built, approved, declined and held since the first draft of
2026-11-25. Sections 1 to 8 are the survey that work started from, annotated where the
tree has caught up with it.

Checked against GitLab `main` at `e7dbdfc0f0`: 59 modules and 1,349 documented names in
[`index.md`](../stdlib/index.md) (55 and 1,283 at the first draft). The older checklist in
[`STDLIB.md`](../stdlib/STDLIB.md) and the tier tables in
[`P1-STDLIB-DESIGN.md`](../stdlib/P1-STDLIB-DESIGN.md) are history; most of what they deferred has
landed (regex, csv, bytes, lazy sequences, a real async scheduler).

## 0. State

Nineteen sprints landed since 2026-11-26. Their tracking issues hold the
detail: `MedakaLang/medaka#5384`, `MedakaLang/medaka#5396`, `MedakaLang/medaka#5408`,
`MedakaLang/medaka#5422`, `MedakaLang/medaka#5436`, `MedakaLang/medaka#5442`,
`MedakaLang/medaka#5450`, `MedakaLang/medaka#5460`, `MedakaLang/medaka#5470`,
`MedakaLang/medaka#5477`, `MedakaLang/medaka#5516`, `MedakaLang/medaka#5527`, `MedakaLang/medaka#5532`, `MedakaLang/medaka#5551`, `MedakaLang/medaka#5582`, `MedakaLang/medaka#5605`, `MedakaLang/medaka#5615`, and the
two earliest, which landed as GitLab merge requests 26 and 32.

### Built

| Area | What exists now |
|---|---|
| New modules | `deque`, `heap`, `random`, `crypto.sha1` |
| `random` | Ten effectful functions in `<Rand>`: `intBetween` (exactly uniform), `float`, `floatBetween`, `bool`, `choice`, `shuffle`, `sample`, `bytes`, and the entropy-backed `secureBytes` and `secureToken`. `random.generator` holds the same draws over a `Generator` value, with no effect; the `randomInt` and `randomChar` builtins draw exactly uniformly on every engine (`MedakaLang/medaka#5441`) |
| `heap` | `Heap a` with `fromList`, `push`, `pop`, `peek`, `merge`, `size`; `Foldable` in ascending order, `Eq`, `Debug`, `Display`, `Semigroup`, `Monoid` |
| Time | `DateTime.shift`, `durationBetween`, `Duration.scale`, `Duration.negate`, the integer clocks `nowEpochSeconds` and `nowEpochMillis`, a `millisecond` field on `DateTime`; `parseIso` refuses impossible dates; the `Weekday` type, `weekday` and `dayOfYear` (`MedakaLang/medaka#5594`) |
| Text and bytes | `int.toStringRadix`, `int.parseRadix`, `equalsIgnoreCaseAscii` in `string` and `bytes`, `string.asciiLowerCode`, `string.toUpperAscii` and `string.toLowerAscii` (`MedakaLang/medaka#417`), `base64.encodeUrlSafeUnpadded` and `decodeUrlSafeUnpadded`; the `base64` encoders and `base32Encode` build their text without a list and return at 100,000 bytes under `medaka run` (`MedakaLang/medaka#5440`); `bytebuilder.emitUvarint`, `byteparser.uvarint`; `string.toUpper`, `toLower` and `capitalize` follow Unicode 17.0 case mapping (`MedakaLang/medaka#417`); the `Char` predicates are `string.isAlphaAscii`, `isAlphaNumAscii`, `isUpperAscii`, `isLowerAscii` and `isPunctAscii` (`MedakaLang/medaka#5582`) |
| Files and errors | Every fs and net `Err` string opens with a stable code token on every engine (`"ENOENT: …"`) and `fs.errCode` reads it; `canonicalizePath` returns a `Result`; `fs.copyTree`; `fs.makeDirAll` (now `<FileRead, FileWrite>`) and `makeDirAllDurably` tell a directory from a file; every file builtin refuses a path holding a NUL |
| Hash containers | `hash_map`: `singleton`, `insertWithInPlace`, `adjustInPlace`, `union`, `unionWith`, `difference`, `intersectionWith`, `filterWithKey`, `mapWithKey`, `getOr`. `hash_set`: `singleton`, `union`, `intersection`, `difference`, `isSubsetOf`. A bare name returns a fresh container; a mutation is named `InPlace` |
| Ordered containers | `map.unions`, `map.getOr`, `set.filter`; `map`'s effectful walkers call their callback in ascending key order; `nonempty.last`, `tail`, `reduce`; an early-exit `foldUntil` on `Map`, `Set`, `Vector`, `HashMap`, `HashSet` and `Deque`, and every `Deque` operation returns at 100,000 elements under `medaka run` (`MedakaLang/medaka#5533`); `array.partitionPoint`, `list.unsnoc`, `list.isSortedBy`, `list.isSorted` |
| Instances | `Traversable Array`; `Semigroup` and `Monoid (Option a)`; `Arbitrary` for `Result`, tuples of arity 2 to 5 and `Array`; `Ord` and `Hashable (Vector a)`. The instance matrix of `MedakaLang/medaka#425` is closed |
| Lazy sequences and `Map`/`Set` equality | `seq` has 22 names (10 before): the instances `Foldable`, `Semigroup` and `Monoid` on `Seq`; `drop`, `takeWhile`, `dropWhile`, `zip`, `indexed`, `scanLeft`, `chunks`, `flatMap`, `range`, `iterate`, `repeat` and `cycle`; the adapters `map.toSeq`, `map.toSeqFrom`, `set.toSeq`, `set.toSeqFrom` and `string.toSeq`. `Eq` and `Ord` on `Map` and `Set` walk the two trees in lockstep (`MedakaLang/medaka#5534`). The `seq` surface is `MedakaLang/medaka#5535` |
| JSON | A nesting ceiling of 2048 that holds at any width on every engine |
| Generated code | `core.derivedDebugWrap`, so `deriving (Debug)` renders a field as the prelude's own types do |
| Builtins | a builtin applied to fewer arguments than it takes builds and runs on every engine (`MedakaLang/medaka#5371`) |
| Testing the library | `medaka test --engines wasm` is an opt-in third engine, and a gate runs every stdlib unit on it. `medaka test` counts each row once per engine in its text, its JSON and its exit code |
| Initialisation | a top-level value whose dispatch resolves to impls outside its own module is not an initialisation cycle; `json` and `vector` keep their chunk sizes as constants (`MedakaLang/medaka#5413`) |

### Declined

- `Mappable`, `Filterable` and `Thenable` on `Seq`: a lazy transformer cannot run an
  effectful callback. `++` appends two sequences, so there is no `seq.append`.
- `Hashable (HashMap k v)` and `Hashable (HashSet a)`. A hash table has no fixed order, so
  the hash would need a commutative combine of its own design; Rust and Python refuse it;
  `Map` and `Set` are `Hashable` and serve as keys. It returns only with a caller and a
  measured combine.
- A `Foldable` method to speed up `any` and `elem` on a `List`. The per-element cost is
  the optimizer's to remove (`MedakaLang/medaka#5451`), as Rust and GHC do.

### Held for lack of a caller

Ruled by Val on 2026-12-17: a function does not wait for a caller in the tree. The names
below are no longer held; each still goes through the surface review before it is written.

Considered in the container-fill review and not proposed, because nothing in the tree
would call them: `map.alter`, `update`, `mapKeys`, `partition`, `fromListWith`, `split`;
`set.partition`, `isDisjoint`, `unions`, an element map; `nonempty.cons`, `reverse`,
`sortBy`, `zip`, `groupBy`; `array.binarySearch`, `elemIndex`, `chunks`, `partition`,
`reverseInPlace`, `mapInPlace`, `adjustInPlace`; `vector.truncate`, `filterInPlace`;
`list.windows`, `zipLongest`, `maximumOn`, `minimumOn`. `set.isDisjoint` is the first to
add when a caller appears.

Built on 2026-12-19, from a surface table written under the 2026-12-17 naming rulings: the
names above, with the nearest-key lookups `getBelow`, `getAtMost`, `getAtLeast` and
`getAbove` of `map` and `set`, `map.restrictKeys` and `withoutKeys`, the `hash_map` and
`hash_set` counterparts (`alterInPlace`, `clearInPlace`, `fromListWith`, `isDisjoint`,
`symmetricDifference`), and for `list` `takeEnd`, `dropEnd`, `findLast`, `stripPrefix`,
`stripSuffix`, `combinations` and `adjustAt`. `vector.truncate` is `truncateInPlace`, and
`map.update` is not built because `alter` covers it. `set.map` and `hash_set.filter`
followed once `MedakaLang/medaka#5705` was fixed (a module's own constrained function
named like a prelude method was called with no dictionary inside that module). Not built:
`map.keySet`, which would make every program that imports `map` load `set`. For the same reason
`restrictKeys` and `withoutKeys` take any `Foldable` of keys, not a `Set`.

### Decided, not yet built

- The `IoError` type (`MedakaLang/medaka#3756`): first placed after 0.1.0; ruled by Val on
  2026-12-17 that it need not wait for the release. The type is built, in the `io_error`
  module, and `fs` and `temp` return it. Each file
  primitive has a typed form of its own name in `fs` (`Fs.readFile`); the primitive keeps
  its `Result String`. `net` and `file` return it too. `ProcessError` keeps its
  cases for the states of a launch and carries an `IoError` in the four that
  report a host failure (`SpawnFailed`, `WaitFailed`, `CloseFailed`,
  `StreamFailed`), in place of an error number and a step name (Val, 2026-12-19).
- No `list.tabulate`: the run-safe list builder two test files each carry stays a pair of
  copies until `medaka run` stops overflowing on a long `map` (`MedakaLang/medaka#5473`;
  adopted under decision triage).
- The iteration protocol (`MedakaLang/medaka#4513`, D2; ruled by Val on 2026-12-01, see
  [`ITERATION-PROTOCOL-DESIGN.md`](ITERATION-PROTOCOL-DESIGN.md)): a pure `seq.Seq a` is
  the one external iterator beside `Foldable`, and it is pure, so effectful iteration
  stays in the byte streams of D1 as folds. Its `seq` surface is built (section 0).

### Limits a library author meets today

- `medaka run` has no tail calls and stops at 25,000 frames, so a walk that recurses once
  per element fails near that length under the interpreter while passing on the VM, native
  and Wasm (`MedakaLang/medaka#5439`; the interpreter epic
  `MedakaLang/medaka#4811` owns it). New walks in the library are written in chunks and
  carry a 100,000-element test row on every engine. Most existing walks are not: on a
  100,000-element list, 105 of 122 `list` and `core` operations stop `medaka run`, as do 15
  of 23 `bytes` walks, `hex` and the `base64` and `base32` decoders, while the VM and
  native return every one. Whether the library goes on answering the limit walk by walk
  is open (`MedakaLang/medaka#5615`).
- Every native program carries every prelude instance, used or not
  (`MedakaLang/medaka#5404`), so each instance added to `core` costs every build.
- A scan or fold of a `List` or an `Array` with a step known at the call compiles, in a
  native build, to the loop written by hand: 8 to 16 instructions per element. A step
  known only at run time stays a closure call, and the interpreter calls every step as a
  closure, so replacing a hand-written loop with a library call on a hot path is measured
  first where either holds.
- One `test` that reaches a subprocess or `allocBytes` keeps every `test` of its file off
  the Wasm gate (`MedakaLang/medaka#5446`); such rows live in a sibling file.

### Changes a user can notice

- A program whose own instance under `Option`, `Result` or a tuple used to settle an
  unconstrained type is now rejected as ambiguous and needs an annotation.
- `import set.*` followed by `filter` on a `List` is a type error, because `set.filter`
  shadows the prelude's. `import nonempty.*` beside `import list.*` makes a bare `last`,
  `tail` or `reduce` ambiguous.
- `fs.makeDirAll` needs `FileRead` in its caller's effect row.
- `findWithDefault` is `getOr` in `map` and `hash_map`.
- A seed from before this change gives different `randomInt` and `randomChar` draws for a
  span that is not a power of two; a power-of-two span draws as before.
- A top-level value whose dispatch resolves to impls outside its module, such as an `Int`
  constant in a module that declares its own `impl Eq`, is no longer rejected as an
  initialisation cycle.
- `import seq.*` now brings `seq.flatMap`, which shadows the prelude's `flatMap` in that
  file, and beside the wildcard import of another module that exports the same name makes
  that bare name ambiguous: `drop`, `takeWhile`, `dropWhile`, `zip`, `indexed`, `scanLeft`,
  `chunks`, `range` and `iterate` beside `list`; `drop` and `repeat` beside `string`;
  `drop`, `zip` and `range` beside `array`; `drop` beside `bytes`. Import `seq` as `S`, as
  its header says. Likewise `toSeq` is exported by `map`, `set` and `string`, and
  `toSeqFrom` by `map` and `set`, so two of those wildcard imports in one file make the bare
  name ambiguous. A program that imports `map`, `set` or `string` loads `seq` as well.
- `string.toUpper`, `toLower` and `capitalize` follow Unicode 17.0: `toUpper "straße"` is `"STRASSE"`, `toLower` gives a final `ς` at the end of a Greek word, and `capitalize "ǆungla"` is `"ǅungla"`. Code that wants only the ASCII letters changed calls `toUpperAscii` or `toLowerAscii`; `isUpperAscii` and `isLowerAscii` test ASCII letters only.
- `string.isAlpha`, `isAlphaNum`, `isUpper`, `isLower` and `isPunct` are now `isAlphaAscii`, `isAlphaNumAscii`, `isUpperAscii`, `isLowerAscii` and `isPunctAscii`. The first four behave as before; `isPunctAscii` is now true for all 32 ASCII punctuation characters, where `isPunct` was false for ``$ + < = > ^ ` | ~``. The old names are gone, so a program that uses one no longer compiles; the error does not name the new one. `isDigit` and `isSpace` are unchanged.
- `time.date_time` exports `Weekday`, its constructors `Monday` to `Sunday`, `weekday` and `dayOfYear` (since 2026-12-20 the type and its constructors come from `time.date`). A program's own definition of one of those names still wins over `import time.date_time.*`, but beside another wildcard import that brings one of those names (a `Monday` constructor, a `weekday` or `dayOfYear` function, a `Weekday` type) the bare name is ambiguous and the program no longer compiles.

## 1. Summary

The library is strong where the compiler and the PDS needed it: byte handling,
fixed-width integers, files, child processes, JSON, regex, the list and string
vocabularies. It is thin where neither needed it. Measured against the reference
set in section 2, the gaps fall into five groups.

1. **Owed work.** Seven approved additions were never built, and six filed gaps
   were open. Built since, except the file-system batteries of unit A3 and the
   process record of A6 (section 5, phase A).
2. **Thin modules.** `hash_map` (12 names then, 22 now), `hash_set` (6, now 12) and
   `nonempty` (5, now 9) had a small fraction of the surface their peers carry in
   every reference library, and `time` could not add a duration to a date. Those
   are filled as far as the tree has callers for. `seq` (10 names, now 22) has its
   additions built (section 0).
3. **Missing modules that every reference library ships.** `random`, a queue and
   a priority queue are built. Still missing: logging,
   environment and signals, UDP.
4. **Missing abstractions.** There is no shared byte-stream interface (four
   unrelated reader/writer families), no shared I/O error type, no iteration
   protocol, and no encode side to the JSON decoders.
5. **Things that should not be in the standard library.** With packages v0 there
   is now somewhere else for code to live. URL, HTTP client, TLS, X.509, gzip,
   SQLite and the time zone database belong there, and some repo-private names
   should leave the published surface (section 6).

The first draft recommended three sprints: the owed additions (A1, A2), the first
step of the shared I/O error type (A5), then `random` with `deque` and `heap` (C1,
C2). All three are done. What comes next is in section 7.

## 2. The reference set

Each library is here for a reason, and each also has a part its own community
regrets. Both halves are used below.

| Library | What it is the benchmark for | What its community regrets |
|---|---|---|
| Go | Batteries done well: `io.Reader`/`io.Writer`, `time`, `encoding/*`, `net`, `testing`, `crypto/*` in pure Go | Frozen early APIs (`log`, `flag`, `math/rand` v1); structured logging arrived only in 1.21 after a decade of incompatible loggers |
| Rust `std` | The minimal case: vocabulary types and the OS, nothing that evolves (`collections`, `Iterator`, `Read`/`Write`, `Path`, `Duration`, `process`, `net`) | Newcomers must learn which crate is the real one for random numbers, regex, time and serialization |
| Python | The maximal case: `itertools`, `collections`, `heapq`, `bisect`, `statistics`, `pathlib`, `secrets`, `textwrap`, `difflib` | PEP 594 removed nineteen "dead batteries"; `urllib` lost to a third-party client; naive versus aware `datetime` |
| Elixir | Strings and Unicode, `Enum`/`Stream`, calendar types with a pluggable time zone database, `Logger`, `URI`, `Version` | Little; the time zone database is deliberately a package |
| Haskell `base` and boot packages | A typed functional container API (`containers` is the reference for `map` and `set`) | `String`, lazy I/O, partial prelude functions, and no standard streaming abstraction (three competing libraries) |
| OCaml `Stdlib` | `Seq`, `Buffer`, `Hashtbl`, `Queue`, `Format` | Thin enough that three replacement standard libraries exist |
| Elm and Gleam | Small typed functional libraries designed for coherence; Elm's `Random` generators and JSON decoders | Hand-written JSON codecs are the most common complaint in both. Gleam has since moved `queue`, `regex` and `iterator` out to packages |
| Zig `std` | Pure-language crypto and a TLS client inside the standard library | The reader/writer interfaces were redesigned more than once |

The three lessons that drive this plan:

- **Shared interfaces age best.** `io.Reader`, `Iterator` and `Read`/`Write` are the
  most praised parts of Go and Rust, and the absence of an equivalent is the most
  cited regret in Haskell and OCaml.
- **Things that follow someone else's schedule age worst.** Protocol clients, time
  zone data and anything security-sensitive are what Python removed and what Rust
  never admitted.
- **A missing vocabulary type costs more than a missing function.** Go's logging
  and Rust's "which crate" problem are both the cost of leaving a shared type out.

## 3. The boundary rule

Until 2026-11-24 the only alternative to the standard library was a sibling
directory in this repository. Packages v0 (exact commit pins,
[`PACKAGES-DESIGN.md`](PACKAGES-DESIGN.md)) changes that. The rule below
restates rulings already made; it is written down so a new proposal can be sorted
without asking again.

**Three rings.**

- **Ring 0, the prelude (`core`).** Grows only for interface instances and for
  names the language itself desugars to. Its blast radius is five golden families.
- **Ring 1, the standard library.** Ships with the compiler and carries its
  compatibility promise.
- **Ring 2, first-party packages.** Same organization, same documentation register,
  tested in the same CI, pinned by commit. This is where the sibling projects go.

**A surface belongs in ring 1 when at least one of these holds.**

| Test | Meaning | Examples already in the tree |
|---|---|---|
| Vocabulary | Independent libraries must agree on the type or interface | `Option`, `Bytes`, `Duration`, `Json` |
| Host floor | Only an extern can reach it, and its effect label is the runtime's | files, sockets, clock, entropy, processes |
| Toolchain | The compiler, `medaka test` or the scripting verbs use it | `toml`, `args`, `diff`, `regex`, `fs` |
| Finished standard | Small, pure, and the specification is closed | base64, RFC 4180 CSV, SHA-256, UAX #29 |

**It belongs in ring 2 when any of these holds, even if a test above passes.**

| Exclusion | Meaning | Ruling it restates |
|---|---|---|
| Moving target | Correctness depends on data or a protocol that changes on another body's schedule | url and httpc outside the library (2026-11-17); TLS as its own project |
| Overclaim | Its presence reads as a recommendation the project cannot back | PBKDF2 returned to the PDS; secp256k1 held back by `MedakaLang/medaka#2872` (crypto destination) |
| Framework policy | It encodes an application's choices | `cors` dropped, `websocket` left in the PDS (2026-09-16) |
| One consumer | Nothing outside one project calls it | the `pds/lib` graduation rule in `MedakaLang/medaka#2971` (pds stdlib graduation) |

**Graduation.** A ring 2 package moves to ring 1 when its API has been stable across
a release and two independent consumers use it. That is the rule the PDS design
already applies to its field and scalar code. `url` is the likeliest first
graduate: Go, Python, Elixir, Elm, Gleam and Zig all carry a URL type in the
standard library because other libraries need to share it.

## 4. Coverage

Verdicts: **solid** (comparable to the references), **thin** (present, well short
of them), **missing**, **ring 2** (exists or should exist as a package).

### Data and algorithms

| Area | Medaka today | Reference norm | Verdict |
|---|---|---|---|
| Prelude types and interfaces | `Option`, `Result`, `Ordering`, the functor family, `Foldable`, `Traversable`, `Hashable`, `Generic` | same | solid; the instance matrix is closed, `MedakaLang/medaka#83` (Enum for ranges) is open |
| Lists | 77 names | Haskell `Data.List`, Elixir `Enum` | solid; `unsnoc`, `isSorted` and `isSortedBy` are built; sliding windows and `zipLongest` are held |
| Arrays and `vector` | construction, sort, in-place writes; `Vector` is `Ord` and `Hashable` | Rust slices and `Vec` | solid; `array.partitionPoint` (the bound search) is built; `retain`, `truncate`, `chunks` are held |
| Ordered `map` and `set` | weight-balanced trees, 35 and 19 names, with `map.unions` and `set.filter` | Haskell `containers` | solid for what the tree calls; held: `alter`/`update`, `mapKeys`, `partition`, `fromListWith`, and for `set` `partition`, `isDisjoint` and a mapping function |
| `hash_map` and `hash_set` | 22 and 12 names | Rust `HashMap` (entry API), Python `dict` | solid; no entry-style `getOrInsertWith`, no `clear` |
| Queue, deque, priority queue | `deque` and `heap` | Rust `VecDeque`/`BinaryHeap`, Python `deque`/`heapq`, Go `container/heap`, OCaml `Queue` | solid; `keyed_heap` is the queue whose entries are found and changed by key |
| Lazy sequences | `seq`, 10 + 12 names, with the instances `Foldable`, `Semigroup` and `Monoid` and the five adapters (`map`, `set`, `string`) | Rust `Iterator`, Elixir `Stream`, OCaml `Seq`, Python `itertools` | built (`MedakaLang/medaka#5535`); `MedakaLang/medaka#4513` (iteration protocol) is ruled (D2). Still thin: no `Deque`, `Heap` or `NonEmpty` adapter (held) |
| `nonempty` | 9 names, with `last`, `tail` and `reduce` | Haskell `Data.List.NonEmpty` | thin, and unused in the tree; held: `cons`, `reverse`, grouping into non-empty groups |
| Graph algorithms | the `graph` module: `reachable`, `stronglyConnected`, `topologicalSort` and `transpose` over a `Map k (List k)`; the compiler keeps its private string-keyed versions in `compiler/support/graph.mdk` and `scc.mdk` | Haskell Data.Graph, Python graphlib | present; no shortest paths |
| Numbers | `Int`, `Float`, `U8` to `U64`, `I32`, `I64`, checked arithmetic, `math` | same | solid; no arbitrary-precision integer, rational or decimal |
| Random | the `random` module: ranges, `choice`, `shuffle`, `sample`, bytes, entropy-backed tokens, all in `<Rand>`; `random.generator`, the same draws from a generator that is a value | Elm `Random`, Python `random` and `secrets`, Go `math/rand/v2` | solid |

### Text and formats

| Area | Medaka today | Reference norm | Verdict |
|---|---|---|---|
| Strings | 64 names, always valid UTF-8, an opaque cursor | Elixir `String` | solid for ASCII; case mapping follows Unicode 17.0, letter and punctuation classification is ASCII, under `Ascii` names (`isAlphaAscii` and the rest); `isDigit` accepts ASCII digits and `isSpace` also accepts the Unicode spaces (`MedakaLang/medaka#417`) |
| Unicode | grapheme clusters at Unicode 17 | Elixir, Go `unicode`, Rust `char` | thin: no general categories, no normalization, no caseless comparison |
| Number formatting | interpolation, `float.toFixed`, `int.groupThousands`, padding, `toHex` on fixed widths, `int.toStringRadix` and `int.parseRadix` | Go `strconv`, Rust `fmt` | thin: no exponent or precision control |
| Bytes and binary | `bytes`, `mut_bytes`, `bytebuilder`, `byteparser`, hex, base32, base64 (padded and unpadded), percent, uvarint | Go `bytes` and `encoding/binary` | solid |
| Regex | linear-time, RE2 family | Go `regexp`, Rust `regex` crate | solid |
| Text parsing | `parser` over characters, `byte_parser` over bytes | Elm `Parser` | solid; rebuilding `toml` on `parser` is open (`MedakaLang/medaka#2240`) |
| JSON | value type, parser, serializer, pretty printer, JSON Lines, composable decoders, a nesting ceiling of 2048 | Go `encoding/json`, Elm `Json.Decode` and `Json.Encode` | solid on decode; encoders in `json.encoder`; no derived codecs |
| TOML | reader for a subset, no writer | Python `tomllib` (read only) | thin; waits on the parser promotion |
| CSV, diff | present | Python `csv`, `difflib` | solid |
| YAML, XML, HTML, Markdown, templates | none | Go and Python ship XML and templates | ring 2 |

### The host

| Area | Medaka today | Reference norm | Verdict |
|---|---|---|---|
| Files and paths | `fs`, `file` (buffered readers and writers), `path`, `temp`, glob, walk, `copyTree`, durable replace | Go `os` and `path/filepath`, Python `pathlib` and `shutil` | solid; open gaps in `MedakaLang/medaka#430` (fs batteries): working directory, symlinks, permissions, recursive remove |
| I/O errors | `Result String` on most externs, each string opening with a stable code token that `fs.errCode` reads; `file` and `process` each have their own typed error | Rust `io::ErrorKind`, Go `errors.Is`, Elixir POSIX atoms | the token is the first half; the shared type is `MedakaLang/medaka#3756` (IoError), after 0.1.0 |
| Byte streams | four unrelated families: `file.Reader`/`Writer`, `net.Connection`, `process` streams, `stdio_async` | Go `io.Reader`/`io.Writer`, Rust `Read`/`Write`/`BufRead` | missing as an interface |
| Processes | staged launch, pipes, signals, async waits with deadlines and cancellation | Rust `process`, Python `subprocess` | solid; the simple one-call record is `MedakaLang/medaka#4626` (process-spawn record) |
| Environment and OS | `getEnv`, `args`, `executablePath`, `exit` | Go `os`, Rust `env` | solid: `env` lists variables and answers for the working directory, process id, host name, platform and home directory; nothing sets a variable of the process, by ruling (C5) |
| Signals | `signal`: a cancel token, or each signal in turn | Go `os/signal`, Python `signal` | solid; sending to an arbitrary process is left out |
| Command line | `args` parser | Go `flag`, Python `argparse` | solid; terminal queries and styles are in `term` |
| Time | `Duration`, a UTC `DateTime` with milliseconds, date arithmetic, the weekday and the day of the year, ISO 8601, wall and monotonic clocks as `Float`, integer clocks | Go `time`, Elixir calendar types, Rust `Duration`/`Instant` | thin: no date-only or time-only type, no UTC offsets, one format |
| Time zones | none | Go embeds or reads the system database; Elixir and Rust leave it to packages | ring 2 |
| TCP and DNS | blocking and async, timeouts | Go `net` | solid; `MedakaLang/medaka#2928` (resolve blocks the scheduler) |
| UDP, Unix sockets, address types | `net.ip_addr`, `net.socket_addr`, `net.ip_prefix`; no UDP or Unix-domain sockets | Go `net`, Rust `net` (`IpAddr`, `SocketAddr`) | partial: the address types are built |
| HTTP | HTTP/1.1 framing: request parsing, response building and parsing | Go `net/http` | codec solid; client and URL are ring 2 by ruling; no server loop outside the PDS |
| Concurrency | cooperative tasks on one thread, deadlines, descriptor waits | Go channels and `context`, Elixir `Task` | present: `async.deadline`, `async.cancel_token`, `async.channel` and `async.task` are shared by the process, standard-stream and network modules; by ruling M3 there is no timeout of an arbitrary task |
| Hashing and crypto | SHA-256, SHA-1, HMAC-SHA-256, constant-time compare, OS entropy | Go `crypto/*`, Python `hashlib`/`hmac`/`secrets` | thin: no SHA-512; CRC-32 and CRC-32C are in `checksum`; direction set by `MedakaLang/medaka#4440` (native crypto, Medaka versions under `crypto.experimental`) |
| Compression, archives | none; `gzip` is a sibling project | Go, Python and Zig ship them; Rust, Elm and Haskell `base` do not | ring 2 |
| Databases | `sqlite` and `sqlite3` sibling projects | only Python ships a driver | ring 2 |
| Logging | `log`: a logger is a value the caller passes | Go `log/slog`, Python `logging`, Elixir `Logger` | solid |
| Testing | assertions, properties with shrinking, doctests, goldens, three engines (interpreter, native, Wasm) | Go `testing` | solid; timing and allocation are in `benchmark` |

## 5. The work, in phases

Each row is a unit small enough for one surface review.

`test/pinned_paths.txt` lists more than a gate compares. Measured on 2026-11-26 at
GitLab `main` `e87a95c99f`:

- **Compared byte for byte** by `pds/test/constant_time_signing.sh`:
  `stdlib/crypto/sha256.mdk`, `stdlib/crypto/hmac.mdk`, `stdlib/u32.mdk`,
  `stdlib/u64.mdk` and the listed `pds/lib` files. Any edit, a comment included,
  needs a re-audit. No unit below depends on one.
- **Listed but not compared**: `stdlib/{string,list,core,hex,array,bytes,u8}.mdk`
  and `runtime/medaka_rt.c`. A new function in any of them moves no gate. A change
  to an existing function that the signing closure calls was not measured; check it
  per function.
- For every listed path, `medaka fmt --write` and `lint --fix` refuse it, so those
  files are formatted by hand.

The word "pinned" in the notes below means "on the list", which costs hand
formatting and nothing more unless the file is in the first group.

### Phase A: owed

Approved or already filed. No placement question remains; only signatures. State as of
2026-11-29: A1, A2 and the instances of A4 are built, A5 is half built, A3 and A6 are open.

| # | Unit | Source | Notes |
|---|---|---|---|
| A1 | `crypto.sha1`, `deque`, radix formatting for `Int`, `equalsIgnoreCaseAscii`, unpadded URL-safe base64, uvarint read and write | `MedakaLang/medaka#3149` (approved additions), shortlist of 2026-09-16 | **Built.** All over `Bytes`. The radix pair is `string.fromIntRadix` and `toIntRadix` |
| A2 | `DateTime` plus and minus `Duration`, difference of two `DateTime`s, scale and negate; integer clock (`nowEpochSeconds`, `nowMillis`) | `MedakaLang/medaka#428` (time arithmetic); shortlist item 6 | **Built**, as `DateTime.shift`, `durationBetween`, `Duration.scale`, `Duration.negate`, `nowEpochSeconds`, `nowEpochMillis` |
| A3 | Working directory, symlink read and create, permission read and set, recursive remove, `copyTree` | `MedakaLang/medaka#430` (fs batteries), `MedakaLang/medaka#4635` (fs traversal) | `copyTree` is built. The rest are new externs on three engines; do after A5 so they are born with the typed error |
| A4 | Instance holes; `Enum` | `MedakaLang/medaka#425` (instance matrix), `MedakaLang/medaka#83` (Enum for ranges) | The instances are **built** and `MedakaLang/medaka#425` is closed. `Enum` is open |
| A5 | One `IoError` (kind, message, path) for every file, network and process extern | `MedakaLang/medaka#3756` (IoError), successor to `MedakaLang/medaka#429` (stringly errors) | First step **built**: a code token on every `Err` string and `fs.errCode`. The type is built (`io_error`), `fs`, `temp`, `net`, `net_async` and `file` return it, and `fs` has a typed form of each file primitive; `process` does not return it yet. Every I/O function added before it lands is one more signature to migrate |
| A6 | The one-call process record: stdin, timeout with a distinct `TimedOut`, inherited or captured output | `MedakaLang/medaka#4626` (process-spawn record) | |

### Phase B: finish the thin modules

State as of 2026-11-29: B1 to B4 went through the surface review. What the tree has
callers for is built or being built; the rest of each row is held (section 0). B5 has
steps 1 to 3 built (the `Ascii` case mappings, Unicode case mapping, the `Ascii` predicates); B6 has steps 1 to 4 built (`Weekday`, `weekday`, `dayOfYear`, `MedakaLang/medaka#5594`; then `Date` and `TimeOfDay`; then offsets and the HTTP date; then `Instant` and a nanosecond `Duration`; then month and year arithmetic), B7 has its JSON depth ceiling and its encoders built, and B8 is built (sprint `stdlib-seq`, `MedakaLang/medaka#5551`).

| # | Unit | Reference | Notes |
|---|---|---|---|
| B1 | `hash_map`: `update`, `getOrInsertWith`, `union`, `unionWith`, `filterWithKey`, `mapWithKey`, `foldWithKey`, `clear`. `hash_set`: `union`, `intersection`, `difference`, `isSubsetOf`, `clear` | Rust `HashMap`, convention 5 | **Built** as the parity list in section 0, and on 2026-12-19 `alterInPlace` (which covers `update`), `clearInPlace`, `fromListWith`, `hash_set.filter`, `isDisjoint` and `symmetricDifference`, then `foldWithKey` (in the order of `entries`) and `getOrInsertWithInPlace` (the listed `getOrInsertWith`; it changes the table, so it carries `InPlace`, and its function is given the key) |
| B2 | `map`: `alter`, `update`, `mapKeys`, `partition`, `filterMap`, `unions`, `fromListWith`, `split` at a key. `set`: `filter`, `partition`, `isDisjoint`, `unions`, an element map under a non-clashing name | Haskell `containers` | **Built:** all of it. `map.unions` and `set.filter` first (`map.filterMap` already existed through `Filterable`), the rest on 2026-12-19; `alter` covers `update`, and the element map is `set.map` |
| B3 | `nonempty`: `last`, `tail`, `cons`, `reverse`, `reduce`, `sortBy`, `zip`, `groupBy` returning non-empty groups | Haskell `Data.List.NonEmpty` | **Built:** all of it (`last`, `tail`, `reduce` first, the rest on 2026-12-19). Total peers are licensed by convention 1 |
| B4 | `array` and `vector`: `binarySearch`, `binarySearchBy`, `indexOf`, `chunks`, `partition`, `reverseInPlace`, `mapInPlace` (array), `truncate`, `retain` (vector). `list`: `windows`, `zipLongest`, `isSorted`, `maximumOn`, `minimumOn`, `unsnoc` | Rust slices, Python `bisect` | **Built:** `array.partitionPoint`, `list.unsnoc`, `isSorted`, `isSortedBy` first; on 2026-12-19 `array.binarySearch`, `binarySearchOn`, `binarySearchBy`, `elemIndex` (the listed `indexOf`), `chunks`, `partition`, `reverseInPlace`, `mapInPlace`, `adjustInPlace`, `vector.truncateInPlace` and `filterInPlace` (the listed `truncate` and `retain`), and `list.windows`, `zipLongest`, `maximumOn`, `minimumOn`. |
| B5 | Unicode: full case mapping behind `toUpper`/`toLower`, ASCII forms named `toUpperAscii`/`toLowerAscii`, general categories, caseless comparison, NFC and NFD in a `unicode` module | Elixir `String`, Rust `char`, Go `unicode` | Step 1 is **built**: `string.toUpperAscii` and `string.toLowerAscii` (`MedakaLang/medaka#417`). Step 2 is **built**: full Unicode case mapping behind `toUpper`/`toLower` and a titlecasing `capitalize` (`MedakaLang/medaka#417`). Step 3 is **built** (`MedakaLang/medaka#5582`; approved by Val on 2026-12-02 on `MedakaLang/medaka#417`): the `string` predicates `isAlpha`, `isAlphaNum`, `isUpper`, `isLower` and `isPunct` are now `isAlphaAscii`, `isAlphaNumAscii`, `isUpperAscii`, `isLowerAscii` and `isPunctAscii`, with the old names removed; `isPunctAscii` is true for all 32 ASCII punctuation characters. No Unicode predicate is added, so the plain names stay free for one. `isDigit` and `isSpace` are unchanged, and the runtime's `charToUpper`, `charToLower` and `charIs*` keep their names. Left on `toUpper`/`toLower` on purpose, because they test or document them: `test/visitor_battery/`, `test/check_policy_fixtures/policy_stdlib_import.mdk`, `test/diff_compiler_run_entry_subdir_test.mdk`, `test/doc_fixtures/library/gadget.mdk`. Tables generated from UCD 17.0.0 by `test/case_fixtures/generate.py` into a private region of `string.mdk`. `string` is pinned. See decision U below |
| B6 | Time: a sub-second field, `weekday`, `dayOfYear`, `Date` and `TimeOfDay`, fixed UTC offsets, RFC 3339 with offset, the HTTP date format, an `Instant` type for the monotonic clock | Elixir calendar types, Rust `Instant` | Step 1 is **built** (approved by Val on 2026-12-03, `MedakaLang/medaka#5594`): `Weekday` (`Monday` first, deriving `Eq`, `Ord` and `Debug`), `weekday` and `dayOfYear` (January 1st is 1). The sub-second field was built earlier, as `DateTime`'s `millisecond`. Step 2 is **built** (the whole remaining surface was approved by Val on 2026-12-20, as three steps): `time.date` holds the abstract `Date` (`fromYmd`, `year`, `month`, `day`, `fromEpochDays`, `toEpochDays`, `addDays`, `daysBetween`, `weekday`, `dayOfYear`, `daysInMonth`, `isLeapYear`, `formatIso`, `parseIso`, `today`) and `Weekday`, which moved there; `time.time_of_day` holds the abstract `TimeOfDay` (`fromHms`, `fromHmsMilli`, `midnight`, `hour`, `minute`, `second`, `millisecond`, `sinceMidnight`, `formatIso`, `parseIso`); `time.date_time` gains `combine`, `date` and `timeOfDay`, and a `DateTime` is now a `Date` and a `TimeOfDay`. The supported years are -999999 to 999999: a constructor answers `None` outside them and arithmetic that leaves them panics, where a large year used to overflow `Int`. Step 3 is **built**: `time.offset` holds the abstract `Offset`, whole minutes east of UTC within 23:59 (`utc`, `fromMinutes`, `toMinutes`), and `time.date_time` gains `formatRfc3339`, `parseRfc3339WithOffset`, `toComponentsAt`, `fromComponentsAt`, `formatHttp` and `parseHttp`. An offset is an argument, not a second date-time type: every `DateTime` stays UTC. `parseHttp` reads the three forms RFC 9110 requires, with a two-digit year from 70 to 99 in the 1900s. Step 4 is **built**: `time.instant` holds the abstract `Instant`, a reading of the monotonic clock (`now`, `elapsed`, `durationBetween`, `shift`), and `Duration` is exact to the nanosecond (`micros`, `nanos`, `toMicros`, `toNanos`, `toSecondsFloat`), held as whole seconds and nanoseconds because one `Int` of nanoseconds spans only 146 years; a `DateTime` stays at the millisecond, and `shift` and `sleep` drop a finer part. `time.monotonic` and `time.elapsedSince` are removed; their callers read an `Instant`. Month and year arithmetic is **built** (approved by Val on 2026-12-21): `addMonths` and `addYears` in `time.date` and `time.date_time`, where a day the new month lacks becomes that month's last day. Named zones are ring 2 |
| B7 | JSON encoders (`json_encode`), a parse depth ceiling, then the codec interfaces of D4 | Elm `Json.Encode` | The depth ceiling is **built** (2048). The encoders are **built** as `json.encoder` (2026-12-21): `nullable`, `list`, `array`, `fromMap`, and `object` over `field` and `optionalField`, where an `optionalField` with no value is left out of the object. There are no `string` or `int` encoders, because the constructors of `Json` are public and already are them. Not built: the codec interfaces of D4 |
| B8 | `seq`: instances (`Foldable`, `Semigroup`, `Monoid`), `drop`, `takeWhile`, `dropWhile`, `zip`, `indexed`, `scanLeft`, `chunks`, `flatMap`, `range`, `iterate`, `repeat`, `cycle`, and the adapters `map.toSeq`, `map.toSeqFrom`, `set.toSeq`, `set.toSeqFrom`, `string.toSeq` | OCaml `Seq`, Elixir `Stream` | **Built** (approved by Val on 2026-12-01; section 0; the tables are on `MedakaLang/medaka#5535`). `append` became the `Semigroup` instance and `scan` became `scanLeft`. `seq` is edited after B5 step 2, which also edits `string` |

### Phase C: new modules

State as of 2026-12-22: C1, C2, C4 to C7 and C10 are built, and part of C3 (the `parser`
module), C8 (the address types) and C9 (the checksums).

| # | Module | What it holds | Reference | Ring 1 test |
|---|---|---|---|---|
| C1 | `random` (**built**; the generator value is `random.generator`, approved by Val on 2026-12-21: `fromSeed`, `split`, and each draw of `random` as a function from a `Generator` to a value and the next `Generator`, drawing the stream that `setSeed` gives) | A generator as a value (seed in, value and seed out) over the existing SplitMix64; `shuffle`, `sample`, `choice`, `intBetween`, `floatBetween`, `bytes`; effectful conveniences in `<Rand>`; a separate entropy-backed `secureBytes` and `secureToken` | Elm `Random`, Python `random` and `secrets`, Go `math/rand/v2` | host floor, vocabulary |
| C2 | `deque`, `heap`, `keyed_heap` (**built**; the heap is a leftist heap, so `merge` is cheap; every walk of both is chunked and returns at 100,000 elements under `medaka run`; the keyed variant is its own module, approved by Val on 2026-12-21: a `KeyedHeap k p v` over two maps, with `insertIfLower`, `alter`, `minView` and `atMostView`) | FIFO and double-ended queue (A1); a binary heap with `push`, `pop`, `peek`, `fromList`, and a keyed variant | Rust `VecDeque`/`BinaryHeap`, Python `heapq` | vocabulary |
| C3 | `parser` (**the module is built**, approved by Val on 2026-12-21: pure parsers, the error is the one that got farthest into the input, `run` must read the whole input, recursion through `recursive`; `sqlite` is built on it and the `parsec` project is gone; `toml` is the later step) | The character-level combinators from the `parsec` project, tests first; then `toml` rebuilt on it, with a writer | Elm `Parser`; `MedakaLang/medaka#2240` | toolchain |
| C4 | `log` (**built**, approved by Val on 2026-12-21: a `Logger e` is a value the caller passes in, and its effect is its handler's, so there is no logging label and `silent` keeps a function pure; `atLevel`, `withFields`, `timed`; text and JSON line formats) | Levels, structured key and value fields, a handler that is a function, a default handler to stderr | Go `log/slog`, Elixir `Logger` | vocabulary: libraries must share it |
| C5 | `env`, `signal` (**built**, approved by Val on 2026-12-22: `env` gained `os`, `arch`, `pid`, `hostName`, `cpuCount`, `homeDir`, `tempDir` and `override`; `signal` cancels a token or hands over each signal, and replaces the two PDS externs. There is no function that sets a variable of the process or changes its directory: either would change what a granted `FileRead`, `Exec` or `Net` bound names while the program runs. A child gets its own through `process.run`) | List and set variables, working directory, process id, host name, platform, home directory; a general signal wait that replaces `pdsSignalStart` | Go `os` and `os/signal`, Rust `env` | host floor |
| C6 | `term` (**built**, approved by Val on 2026-12-22: `connected`, `size` and `colorEnabled` over a `Stream` that carries its own label, and pure styles in `term.style`; coloured compiler diagnostics are a later step) | Is a terminal, width, ANSI styles that turn themselves off when output is not a terminal | Go `x/term` (a package there), Python `shutil.get_terminal_size` | toolchain: the compiler's own diagnostics |
| C7 | `graph` (**built**, approved by Val on 2026-12-21: `reachable`, `stronglyConnected`, `topologicalSort`, `transpose` over a `Map k (List k)`, an edge meaning "depends on"; the compiler keeps its private string-keyed versions) | Strongly connected components and reachability promoted from `compiler/support` and generalized over the key type; topological sort | Haskell `Data.Graph`, Python `graphlib` | toolchain, and the default-to-stdlib rule |
| C8 | `net` additions (**the address types are built**, approved by Val on 2026-12-21: `net.ip_addr`, `net.socket_addr` and `net.ip_prefix`, with strict parsing and one `IpAddr` type for both families; the parts that need new primitives are open) | UDP, Unix-domain sockets, `IpAddr` and `SocketAddr` with parsing, a resolve that does not block the scheduler | Go `net`, Rust `net` | host floor |
| C9 | `crypto` additions (**the checksums are built**, approved by Val on 2026-12-21, as `checksum.crc32` and `checksum.crc32c`, outside `crypto` because they are not cryptographic) | SHA-512 and SHA-384, CRC-32, HMAC over any of the hashes | Go `crypto/*`, `hash/crc32` | finished standard. Sequenced by `MedakaLang/medaka#4440` |
| C10 | `benchmark` (**built**, approved by Val on 2026-12-21; `bench` is still a reserved word: `run` and `runWith` return a `Measurement` with the median time per run and the bytes allocated per run, `allocated` measures bytes only, `table` and `json` render; `run`, `runWith` and `allocated` are refused on Wasm, which has no allocation counter) | Run a function for a time budget, report time and allocation per run | Go `testing.B` | toolchain |

### Phase D: abstractions that need a design note first

These are the items the reference libraries are praised for, and each one changes
many signatures. None should start as code.

| # | Design | Why it cannot wait long | Reference |
|---|---|---|---|
| D1 | **Byte streams** (design note written: [`BYTE-STREAMS-DESIGN.md`](BYTE-STREAMS-DESIGN.md)). One `Reader` and one `Writer` interface that `file`, `net`, `process` and standard input and output all implement, with buffering and line reading written once | Every protocol library (HTTP client, TLS, gzip, SQLite) currently picks one concrete transport or takes callbacks. The effect row each stream performs, and the blocking versus async split (`net` and `net_async`, `process` and `process_async`), are the open design questions | Go `io`, Rust `std::io`; Haskell's lack of one is its cautionary tale |
| D2 | **Iteration protocol** (design note written and ruled 2026-12-01: [`ITERATION-PROTOCOL-DESIGN.md`](ITERATION-PROTOCOL-DESIGN.md)). A pure `seq.Seq a` is the one `next`-style iterator beside `Foldable` | `seq`, the `string.toSeq` adapter and the lockstep walks are built (B8, `MedakaLang/medaka#5535`; `MedakaLang/medaka#5534`); the string cursor is built, and fused pipelines are the optimizer's | `MedakaLang/medaka#4513` (iteration protocol) |
| D3 | **Async vocabulary** (**built**, approved by Val on 2026-12-21: `async.deadline`, `async.cancel_token`, `async.channel`, `async.task`; a `Deadline` is an instant with no effect parameter; as first built, a time limit was a `Deadline` passed to each operation that parks, with no `timeout` of an arbitrary task (ruling M3), `process_async` and `stdio_async` took the shared types, and `net_async` gained `connectUntil`, `recvUntil` and `sendAllUntil`; since 2026-12-30 `async.timeout` and `async.until` bound an arbitrary task, and the limited forms of `net_async`, `async.task` and `async.channel` are retired for them, see `docs/design/ASYNC-RUNTIME-DESIGN.md`). A channel between tasks, `timeout`, and the `Deadline` and `CancelToken` types lifted from `process_async` into `async` so network code uses the same ones | Two async modules already carry their own deadline handling | Go channels and `context`, Elixir `Task` |
| D4 | **Codec interfaces.** `ToJson` and `FromJson` with defaults through `Generic`, so a record gets a codec from `deriving` | Hand-written codecs are the top complaint about Elm and Gleam; `Generic` already exists | Rust `serde`, Haskell `aeson` |

## 6. What stays out, and what should leave

**Ring 2, first-party packages.** These exist in the tree or on a branch and should
be published as packages, not promoted.

| Package | State | Why not ring 1 |
|---|---|---|
| `url`, `httpc` | branch `feat/http-client` | ruled outside; `url` is the graduation candidate |
| `tls`, `x509`, `xcrypto` | branch `feat/tls-client` | moving target, overclaim |
| `gzip` | sibling project | finished standard, but no ring 1 consumer; graduates if the toolchain needs it |
| `sqlite3`, `sqlite` | sibling projects | no reference library but Python ships a driver |
| time zone database | not started | data changes several times a year |
| `websocket`, `cors`, `jwt`, CBOR, base58, multiformats | `pds/lib` | framework policy or one consumer (`MedakaLang/medaka#2971`) |

**Not planned in any ring until someone needs it:** arbitrary-precision integers,
rationals, decimals, complex numbers, YAML, XML, HTML, Markdown, templates, UUID,
semantic versions, zip and tar, locale and translation, OS threads.

**Declined.** `Reader`, `Writer` and `State` as value-level monads, listed in
`MedakaLang/medaka#435` (post-P1 roadmap): the effect system already expresses
what they would be used for, and no reference library outside Haskell carries them.
The monoid newtypes from the same list wait on a call site that wants `foldMap`.

**Names that should leave the published surface.** The reference at `docs/stdlib/all-names.md` is
the answer to "does Medaka have X", and these are repo-private vocabulary in it:

| Name | Where | Proposal |
|---|---|---|
| `medakaRoot`, `medakaBin`, `unrosteredUnits`, `ungradedRosterRows`, `disagreeingFloorBlocks` and the rest of the roster helpers | `test_process` | move to a compiler-private test kit; keep the generic process assertions |
| `fixtureFiles`, `fixtureDirs`, `expectUnitCount` | `fs` | same |
| `pdsSignalStart`, `pdsSignalRequested` | `runtime` | removed; `signal` replaces them |
| `grapheme_data` | its own page | internal to `grapheme` |

## 7. Order

Steps 1, 3 and 5 are done, and step 2's first half. What is left, in order: the design
notes of step 4 (D1 and D2 are written; D2 is ruled), then steps 6 and 7; the second half of step 2
is under way: the type is built, the `fs` and `temp` functions return it, and `fs` has a
typed form of each file primitive; `net`, `file` and `process` are left.

1. **A1 and A2.** Done. Approved, pure, small, and they cleared the oldest promises.
2. **A5 in two steps.** First the step Val ruled for before 0.1.0 on
   `MedakaLang/medaka#429` (stringly IO errors): a stable code token on every fs and
   net `Err` string, `fs.errCode`, and `canonicalizePath` returning a `Result`. Then
   `IoError` (`MedakaLang/medaka#3756`), which she first placed after 0.1.0 and released
   from it on 2026-12-17; the type is the `io_error` module. The token is
   the transport `IoError` needs, so the library can build the typed error from it
   and the externs keep their signatures. New I/O surface (A3, C5, C8) still waits
   for `IoError`.
3. **C1 and C2** (`random`, `deque`, `heap`). Done. New files, no pinned modules, no
   prelude goldens, and each is in every reference library.
4. **D1 and D2 as design notes**, in parallel with the above. They gated B8 (built), the
   ring 2 protocol packages, and D3.
5. **B1 to B4**, the container fill. Done as far as the tree has callers for; the
   last four names are built.
6. **B5 and B6**, Unicode and time. Larger, table-driven, self-contained.
7. **C3 to C10** as their consumers appear; C4 (`log`) first, because it is the one
   whose absence compounds.

`MedakaLang/medaka#3694` (first-visitor stdlib gaps) and the surface review in
`MedakaLang/medaka#2306` (stdlib API surface review) are not new work and are not
re-planned here; they should be closed out before the phase B additions widen the
surface they review.

## 8. Decisions

Adopted under decision triage. Each can be overturned in one line.

| # | Decision | Settled by |
|---|---|---|
| R | The three rings and the tests in section 3 | Restates the rulings of 2026-09-16, 2026-09-24 and 2026-11-17; Go (`golang.org/x`), Elm (`elm/*`) and Haskell's boot packages all run a first-party ring |
| U | `toUpper` and `toLower` perform full Unicode case mapping; the ASCII forms get `Ascii` in the name (confirmed by Val, 2026-11-30 and 2026-12-01); the `Char` predicates take `Ascii` names too, the old names removed and `isPunctAscii` the 32-character ASCII set (Val, 2026-12-02) | Rust, Go, Elixir, Python and Haskell `text` all do this, and OCaml renamed its functions to `uppercase_ascii` after regretting the ambiguity |
| Z | The standard library carries UTC and fixed offsets; named time zones are a package | Elixir ships exactly this split and does not regret it; Rust ships less |
| N | Arbitrary-precision integers are not planned for ring 1 | Rust and OCaml leave them to a package without regret; no consumer in the tree |
| M | `Reader`, `Writer` and `State` monads are declined | One mechanism: the effect system |
| E | New I/O surface waits for `IoError` (amended 2026-12-17: `IoError` no longer waits for 0.1.0, so the wait is for the type, not for the release) | One error type across engines; a string error added now is a migration later |
| O | The `MedakaLang/medaka#429` code-token step comes before `IoError` | Val's ruling of 2026-10-03 on that issue, which this document first missed; and the token is `IoError`'s transport, so nothing is built twice |
| F | `IoError` is one flat kind type, in its own module, applied in one sweep at the library layer; `ProcessError` stays and carries it | Rust `io::ErrorKind`, OCaml `Unix.error` and Haskell `IOErrorType` are flat and not regretted; stdlib convention 4 keeps the extern primitive and types the library form. Names and signatures still go to Val as a surface table |
| H | On a hash container a bare name never mutates: a two-container operation returns a fresh container | Stdlib convention 10 puts every mutation behind an `InPlace` name |
| J | The JSON nesting ceiling is 2048 | A record nested 2003 deep that the atproto reference accepts is in the tree, and the interpreter fails between 2500 and 3000 |
| T | `time.date_time.durationBetween` keeps its name (the 2026-10-03 approval on `MedakaLang/medaka#428` said `diff`) | No reference library exports the bare word; `diff` is also a stdlib module; every sibling in `time` carries its type. A one-name rename if overturned |

Ruled by Val, 2026-11-25: **the order in section 7 stands** (optimize for not
building anything twice). The design notes D1 and D2 run alongside phase A as
notes; each still ends in its own ruling before any code (D2's came on 2026-12-01).

Ruled by Val since, each through the surface review:

| Date | Ruling | Record |
|---|---|---|
| 2026-11-25 | `DateTime` gains a `millisecond` field; the shift function is named `shiftDateTime`; byte streams are two types, one blocking and one async | this effort's first review; the byte-streams note |
| 2026-11-27 | The `random` module's first version, the `heap` module, and the hash-container parity table, each row as built | `MedakaLang/medaka#5436` |
| 2026-11-28 | `fs.mkdirAll` (since renamed `makeDirAll`) gains `FileRead` | `MedakaLang/medaka#5392` |
| 2026-11-28 | `Ord (Vector a)` and `Hashable (Vector a)` are added; `Hashable` on `HashMap` and `HashSet` is declined | `MedakaLang/medaka#425` |
| 2026-11-28 | No `Foldable` method for `any` and `elem`; the cost is the optimizer's | `MedakaLang/medaka#5451`, `MedakaLang/medaka#4546` |
| 2026-11-28 | `string.asciiLowerCode`; `core.derivedDebugWrap` | `MedakaLang/medaka#5452`, `MedakaLang/medaka#5434` |
| 2026-11-29 | The `randomInt` builtin is fixed and its seeded stream may change, before 0.1.0 | `MedakaLang/medaka#5441` |
| 2026-11-28 and 29 | The three container-fill tables: `map.unions`, `set.filter`; `nonempty.last`, `tail`, `reduce`; `array.partitionPoint`, `list.unsnoc`, `isSortedBy`, `isSorted` | `MedakaLang/medaka#5464` |
| 2026-12-17 | `IoError` need not wait for 0.1.0, and the file, environment and network surface may be built on it. Amends decisions E and O and step 2 of section 7 | the standard library audit of that date; no tracking issue yet |
| 2026-12-17 | A function does not wait for a caller in the tree. The held list of section 0 is released | the same audit |
| 2026-12-17 | A name never repeats its module: `base32.encode`, `path.join`, `args.parse`. The prelude and the `runtime` externs, which are written unqualified, are outside the rule, and a type keeps a distinctive name (`regex.RegexError`) | the same audit |
| 2026-12-17 | An import binds the module's own name, capitalized, as its qualifier: `import hash_map` gives `HashMap.get`, and `import m as A` is for a clash. A language change, which amends the rule that a bare import binds no name | the same audit |
| 2026-12-17 | A type with its own operations gets its own nested module, named so that its qualifier is the type's name: `time.duration` gives `Duration.add`, `http.request` gives `Request.method` | the same audit |
| 2026-12-17 | The unmarked name is the left-to-right form and `Right` is the only direction suffix: `scan` and `scanRight`, `mapAccum` and `mapAccumRight`, `foldWithKey` and `foldRightWithKey`. Amends the `scanLeft` of B8 | the same audit |
| 2026-12-17 | In a name, `By` takes a binary function (a comparator or a relation) and `On` takes a key: `map.countBy` and `groupByKey` become `countOn` and `groupOn` | the same audit |
| 2026-12-17 | `list.nub` becomes `unique` and needs `Ord`; `nubBy` becomes `uniqueBy`; `uniqueOn` takes a key | the same audit |
| 2026-12-17 | Every mutating function ends in `InPlace`, on every container: `vector.pushInPlace`, `array.swapInPlace`. Widens convention 10 of `stdlib/README.md` and decision H | the same audit |
| 2026-12-18 | `IoError` says what a call was about in one field, `subject`, a path or a `host:port`; `io_error.toHostText` is exported | the same audit |
| 2026-12-19 | `ProcessError` carries an `IoError` in `SpawnFailed`, `WaitFailed`, `CloseFailed` and `StreamFailed`, so a caller matches a portable kind and not a host's error number | the same audit |
| 2026-12-18 | A file primitive's typed form keeps the primitive's name, in `fs`: `Fs.readFile`, `Fs.writeFile`, `Fs.listDir`. The primitive stays, with its `Result String`. `readLines` and `writeFilePrivate` move from `io` to `fs`, and `mkdirAll` becomes `makeDirAll` | the same audit |

Adopted under decision triage in the audit of 2026-12-17, each overturnable in one line.
Built since: the `insert`, `replaceFirst` and `replaceAll`, `each` and module-name rows,
and the callback row for `string`, `map`, `hash_map`, `vector.mapInPlace`,
`core.mapErr` and `fs` (`editFile` and the predicates of `walkFilesSkipping`,
`walkFilesLenientSkipping` and `walkTree`), the `int`, `float` and `char` modules, and
the first modules per type: `time.duration`, `time.date_time` and `json.decoder` (was
`json_decode`).
`Map`, `Set`, `HashMap`, `HashSet`, `Vector`, `Duration` and `DateTime` are abstract. `map`
and `set` each export `empty`, which needs no `Ord`; compiler source writes it `Map.empty`.
`DateTime` is built from the public record `Components` by `fromComponents`, which answers
`None` for fields that name no date and time; `toComponents` and the accessors `year` to
`millisecond` read it (chosen by Val on 2026-12-20, with the name `Components`).
Not built: the other modules per type.
`fs.replaceDurablyBytes` takes `Bytes`, as `writeFileBytes` does.

- `map.set` becomes `insert`, beside `insertWith` and `set.insert`. An index write on an
  array or a vector keeps `set`.
- `string` and `regex` have `replaceFirst` and `replaceAll` and no bare `replace`, which in
  `string` replaced the first occurrence only.
- `each` takes any `Foldable`, and an effectful loop is named `each` (`bytes.forEach` and
  `array.forEachWithIndex` become `each` and `eachWithIndex`); `forEach` stays the
  `Thenable` walk.
- A callback is effect-polymorphic unless the structure is lazy, as `seq` is.
- `Map`, `Set`, `HashMap`, `HashSet`, `Vector`, `Duration` and `DateTime` become abstract.
  `map` needs an exported empty map first: 46 files import the constructors of `Map` or
  `Set`.
- Module names join their words with an underscore, so that the qualifier is the type's
  name: `non_empty`, `byte_builder`, `byte_parser`. `int`, `float` and `char` modules give
  the `runtime` primitives of those types a library name.
- No visibility level between private and exported is added. Of 56 names that read as
  internal, 5 are used nowhere outside their module, 3 only by other library modules, and
  the rest by another package (the PDS, the compiler's generated code, the test suites).
- In `net` and `net_async` (2026-12-18): a failed `connect` or `listen` has the subject
  `host:port`, which `net.joinHostPort` builds, as Go's `net.JoinHostPort` does; a failed
  operation on a handle has no subject. A `*Within` deadline that passes is an error of
  kind `TimedOut`, where it was the text `EAGAIN: timed out`. The body of
  `withConnection` and `withListener` returns `Result IoError`, as the body of
  `temp.withFileIn` does.
- In `env` (Val, 2026-12-18): a new module gives the environment primitives qualified
  names: `Env.get`, `Env.getOr` (was `io.getEnvOr`, which is removed), `Env.vars`,
  `Env.args`, `Env.currentDir` (returns `IoError`) and `Env.executablePath`. The primitives
  stay in scope bare. Setting a variable, changing directory, process id, host name,
  platform and home directory need new primitives and stay with unit C5.
- In `char`, `int` and `float` (2026-12-19, adopted while building and overturnable):
  each type's functions live in its own module, and nothing is left behind in `string` or
  `math`. `char` takes the tests on one character (`Char.isDigit`, `Char.isSpace`, the
  `Ascii` predicates), names the codepoint primitives (`Char.code`, `Char.fromCode`) and
  the ASCII case pair (`Char.toUpperAscii`, `Char.toLowerAscii`), and holds the
  hexadecimal digits as `Char.toDigit`, a character to its value, and `Char.fromDigit`, a
  value to its character. `string.fromDigit` and `string.toDigit` had those two the other
  way round; one takes a `Char` and the other an `Int`, so an old call does not compile
  under the new name. `int` takes `Int.parse` (was `string.toInt`), `Int.parseRadix`,
  `Int.toStringRadix`, `Int.groupThousands`, `Int.toString`, `Int.toFloat`, `Int.floorDiv`,
  `Int.floorMod`, `Int.gcd`, `Int.lcm` and `Int.pow` (was `math.powInt`). `float` takes
  `Float.parse` (was `string.toFloat`), `Float.toFixed`, `Float.toSignificant`,
  `Float.toString`, `isNaN`, `isInfinite` and `isFinite`, and rounding to an integer, which
  keeps its `Int` suffix (`Float.roundInt`, `floorInt`, `ceilInt` and the new `truncInt`)
  because the prelude's `round`, `floor`, `ceil` and `trunc` return a `Float`. The bit
  operations, `minBound`, `maxBound`, `abs` and `rem` have prelude names already and get
  no second one.
- `time` is split (2026-12-19, adopted while building and overturnable). `time.duration`
  holds `Duration`, its unit constructors and readers, and `add`, `sub`, `scale` and
  `negate` (were `addDuration` and the rest); the `Duration` constructor is no longer
  exported. `time.date_time` holds `DateTime`, `Weekday`, the epoch and text conversions,
  `shift` (was `shiftDateTime`), `durationBetween` and `now` (was `nowDateTime`).
  `Weekday` has one function, so it has no module of its own (it moved to `time.date`
  with `Date` on 2026-12-20). `time` keeps the clock:
  `now`, `nowEpochSeconds`, `nowEpochMillis` and `sleep` (`monotonic` and `elapsedSince` went on 2026-12-20; `time.instant` replaces them).
- In `file` (2026-12-18): `FileError` and `FileErrorKind` are gone and every operation
  returns `IoError`, with the path as its subject. `WrongKind` had no one counterpart: a
  directory where a file was wanted is `IsADirectory`, a path that runs through a file is
  `NotADirectory` (the runtime reports the two apart), and a path that is not a regular
  file, a pipe or a socket, is `InvalidInput`. A line that is not UTF-8 is `InvalidData`,
  as in `fs`. `file.readBytes` is removed (Val, 2026-12-18): `fs.readFileBytes` is the one
  whole-file binary read. It still goes through the primitive's `Array Int`; a primitive
  that returns `Bytes` is a separate runtime change.

Adopted under decision triage while building, and still overturnable: `medaka test
--engines wasm` as an opt-in engine, which amends the deferral in
`MedakaLang/medaka#2299`; the test runner keeps one build per arm, so a row a target
cannot build moves to a sibling file (`MedakaLang/medaka#5402`,
`MedakaLang/medaka#5446`); a test sibling's alias of its subject supplies the names the
subject imports, as [`TEST-SIBLING-ACCESS-DESIGN.md`](TEST-SIBLING-ACCESS-DESIGN.md)
rules (`MedakaLang/medaka#5471`).
