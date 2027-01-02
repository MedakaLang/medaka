# core

The prelude: the basic types and interfaces, and the functions that work
on them.

Every file can use the names on this page without an import.

This module defines `Option`, `Result`, and `Ordering`; the interface
hierarchy (`Eq`, `Ord`, `Semigroup`, `Monoid`, `Debug`, `Display`,
`Hashable`, `Num`, `Bounded`, `Mappable`, `Applicative`, `Thenable`,
`Alternative`, `Bimappable`, `Foldable`, `Filterable`, `Traversable`,
`Index`, `Slice`, `FromEntries`) with instances for the built-in types;
and the standalone helpers for booleans, options, results, and functions.
The container-specific operations live in their own modules (`list`,
`array`, `map`, and so on).

The guide's [interfaces chapter](../guide/05-interfaces.md) explains what an
interface is and what `impl` and `=>` mean.

## Data types

### `Ordering`

```
data Ordering
  = Lt
  | Eq
  | Gt
```

The result of a three-way comparison, produced by `compare`.

Instances: `Debug`, `Eq`, `Ord`, `Display`, `Hashable`, [`Bounded`](#bounded-ordering)

[Source of `Ordering`](../../stdlib/core.mdk#L27)

### `Option`

```
data Option a
  = Some a
  | None
```

A value that may be absent.

```medaka
> isSome (Some 1)
True
> isSome None
False
```

Instances: `Eq`, [`Ord`](#ord-option-a), [`Semigroup`](#semigroup-option-a), `Monoid`, `Debug`, `Display`, `Hashable`, `Mappable`, `Applicative`, `Thenable`, `Alternative`, `Foldable`, `Traversable`, [`Arbitrary`](#arbitrary-option-a)

[Source of `Option`](../../stdlib/core.mdk#L35)

### `Result`

```
data Result e a
  = Ok a
  | Err e
```

A computation that either succeeded with `Ok a` or failed with `Err e`.

Errors are ordinary values. Pattern-match to handle them, or use the
`Thenable` instance and `do` notation to sequence steps that may fail.

```medaka
> isOk (Ok 1)
True
> isOk (Err "boom")
False
```

Instances: `Eq`, [`Ord`](#ord-result-e-a), `Debug`, `Display`, `Hashable`, `Mappable`, `Applicative`, `Thenable`, `Bimappable`, `Foldable`, `Traversable`, [`Arbitrary`](#arbitrary-result-e-a)

[Source of `Result`](../../stdlib/core.mdk#L46)

## Sockets

### `Socket`

```
extern data Socket (h : Authority Net)
```

A connected TCP socket, at the authority of the host it was opened
for.

Only the runtime's externs produce one, so the index is what the extern
that opened the socket was granted. The `net` module calls it a
connection.

[Source of `Socket`](../../stdlib/core.mdk#L56)

### `ListenSocket`

```
extern data ListenSocket (a : Authority Net)
```

A listening TCP socket, at the authority of the address it is bound
to. A socket it accepts carries the same authority.

The `net` module calls it a listener.

[Source of `ListenSocket`](../../stdlib/core.mdk#L62)

## Equality and ordering

### `Eq`

```
interface Eq a
  eq : a -> a -> Bool
```

Equality.

`eq` must be reflexive, symmetric, and transitive. The `==` operator on
the primitive types is built in and does not go through this interface;
the instances here are what let generic `Eq a =>` code work.

Implemented by: `(a, b)`, `(a, b, c)`, `(a, b, c, d)`, `(a, b, c, d, e)`, [`Arch`](env.md#arch), [`ArgSpec`](args.md#argspec), [`Args`](args.md#args-1), [`Arity`](args.md#arity), `Array`, `Bool`, [`Bytes`](bytes.md#bytes-1), [`ChannelClosed`](async.channel.md#channelclosed), `Char`, [`Color`](term.style.md#color), [`Components`](time.date_time.md#components), [`ControlFlow`](core.md#controlflow), [`Date`](time.date.md#date), [`DateTime`](time.date_time.md#datetime), [`Deadline`](async.deadline.md#deadline), [`DecodeError`](json.decoder.md#decodeerror), [`DecodeProblem`](json.decoder.md#decodeproblem), [`Deque`](deque.md#deque-1), [`Down`](list.md#down), [`DrainResult`](process_async.md#drainresult), [`Duration`](time.duration.md#duration), [`Edit`](diff.md#edit), [`ExitStatus`](process.md#exitstatus), [`Expectation`](test.md#expectation), [`Family`](net.ip_addr.md#family), [`FileKind`](fs.md#filekind), [`FileStat`](fs.md#filestat), [`FlagSpec`](args.md#flagspec), `Float`, [`Generator`](random.generator.md#generator), [`Group`](regex.md#group), [`GroupChoice`](process.md#groupchoice), [`HashMap`](hash_map.md#hashmap), [`HashSet`](hash_set.md#hashset), [`Heap`](heap.md#heap-1), `I32`, `I64`, [`Instant`](time.instant.md#instant), `Int`, [`IoError`](io_error.md#ioerror), [`IpAddr`](net.ip_addr.md#ipaddr), [`IpPrefix`](net.ip_prefix.md#ipprefix), [`Json`](json.md#json-1), [`KeyedHeap`](keyed_heap.md#keyedheap), [`Kind`](io_error.md#kind), [`Level`](log.md#level), `List`, [`Map`](map.md#map-1), [`Match`](regex.md#match), [`Measurement`](benchmark.md#measurement), [`Member`](json.encoder.md#member), [`NonEmpty`](non_empty.md#nonempty), [`Offset`](time.offset.md#offset), [`Option`](core.md#option), [`Options`](benchmark.md#options), [`Ordering`](core.md#ordering), [`Os`](env.md#os), [`Outcome`](args.md#outcome), [`OutputStream`](process.md#outputstream), [`ParseError`](parser.md#parseerror), [`PathSegment`](json.decoder.md#pathsegment), [`PercentError`](percent.md#percenterror), [`PipeChoice`](process.md#pipechoice), [`ProcessError`](process.md#processerror), [`ProcessOperation`](process.md#processoperation), [`ProcessSignal`](process.md#processsignal), [`RField`](core.md#rfield), [`ReadResult`](process_async.md#readresult), [`Record`](log.md#record), [`RegexError`](regex.md#regexerror), [`Rep`](core.md#rep), [`Result`](core.md#result), [`RunEnd`](process.md#runend), [`RunOptions`](process.md#runoptions), [`RunResult`](process.md#runresult), [`Set`](set.md#set-1), [`Signal`](signal.md#signal-1), [`Size`](term.md#size), [`SocketAddr`](net.socket_addr.md#socketaddr), [`SpawnOptions`](process.md#spawnoptions), [`StopResult`](process_async.md#stopresult), `String`, [`Style`](term.style.md#style), [`TimeOfDay`](time.time_of_day.md#timeofday), [`Toml`](toml.md#toml-1), [`TomlValue`](toml.md#tomlvalue), [`Trailing`](args.md#trailing), `U16`, `U32`, `U64`, `U8`, `Unit`, [`Unknown`](args.md#unknown), [`Validation`](validation.md#validation-1), [`Vector`](vector.md#vector-1), [`Visibility`](args.md#visibility), [`WaitResult`](process_async.md#waitresult), [`Weekday`](time.date.md#weekday), [`WorkDir`](process.md#workdir), [`WriteResult`](process_async.md#writeresult)

[Source of `Eq`](../../stdlib/core.mdk#L71)

### `neq`

```
neq : Eq a => a -> a -> Bool
neq x y
```

Types: [`Eq`](#eq)

The negation of `eq`.

[Source of `neq`](../../stdlib/core.mdk#L75)

### `Semigroup`

```
interface Semigroup a
  append : a -> a -> a
```

Types with an associative combining operation.

`append` backs the `++` operator. It must be associative:
`append a (append b c)` equals `append (append a b) c`.

Implemented by: `Array`, [`Bytes`](bytes.md#bytes-1), [`Deque`](deque.md#deque-1), [`Duration`](time.duration.md#duration), [`Heap`](heap.md#heap-1), `List`, [`Map`](map.md#map-1), [`NonEmpty`](non_empty.md#nonempty), [`Option`](core.md#option), [`Seq`](seq.md#seq-1), [`Set`](set.md#set-1), `String`, [`Style`](term.style.md#style), [`Validation`](validation.md#validation-1)

[Source of `Semigroup`](../../stdlib/core.mdk#L131)

### `Monoid`

```
interface Monoid a
  empty : a
```

A `Semigroup` with an identity element.

`empty` must be a left and right identity for `append`:
`append empty x` and `append x empty` both equal `x`.

Implemented by: `Array`, [`Bytes`](bytes.md#bytes-1), [`Deque`](deque.md#deque-1), [`Duration`](time.duration.md#duration), [`Heap`](heap.md#heap-1), `List`, [`Map`](map.md#map-1), [`Option`](core.md#option), [`Seq`](seq.md#seq-1), [`Set`](set.md#set-1), `String`, [`Style`](term.style.md#style)

[Source of `Monoid`](../../stdlib/core.mdk#L144)

### `Ord`

```
interface Ord a
  compare : a -> a -> Ordering
  lt : a -> a -> Bool  -- has a default
  gt : a -> a -> Bool  -- has a default
  lte : a -> a -> Bool  -- has a default
  gte : a -> a -> Bool  -- has a default
  min : a -> a -> a  -- has a default
  max : a -> a -> a  -- has a default
```

Types: [`Ordering`](#ordering)

Types with a total order.

`compare` is the only method an instance must define. The comparison
helpers `lt`, `gt`, `lte`, `gte`, `min`, and `max` default to definitions
in terms of `compare`, and an instance may override them.

Implemented by: `(a, b)`, `(a, b, c)`, `(a, b, c, d)`, `(a, b, c, d, e)`, `Array`, [`Bytes`](bytes.md#bytes-1), `Char`, [`ControlFlow`](core.md#controlflow), [`Date`](time.date.md#date), [`DateTime`](time.date_time.md#datetime), [`Deadline`](async.deadline.md#deadline), [`Down`](list.md#down), [`Duration`](time.duration.md#duration), [`Family`](net.ip_addr.md#family), `Float`, `I32`, `I64`, [`Instant`](time.instant.md#instant), `Int`, [`IpAddr`](net.ip_addr.md#ipaddr), [`IpPrefix`](net.ip_prefix.md#ipprefix), [`Level`](log.md#level), `List`, [`Map`](map.md#map-1), [`Offset`](time.offset.md#offset), [`Option`](core.md#option), [`Ordering`](core.md#ordering), [`Result`](core.md#result), [`Set`](set.md#set-1), [`Signal`](signal.md#signal-1), [`SocketAddr`](net.socket_addr.md#socketaddr), `String`, [`TimeOfDay`](time.time_of_day.md#timeofday), `U16`, `U32`, `U64`, `U8`, [`Vector`](vector.md#vector-1), [`Weekday`](time.date.md#weekday)

[Source of `Ord`](../../stdlib/core.mdk#L158)

### `clamp`

```
clamp : Ord a => a -> a -> a -> a
clamp lo hi
```

Types: [`Ord`](#ord)

`x` limited to the inclusive range `[lo, hi]`.

Requires `lo <= hi`; otherwise the result is `lo`.

```medaka
> clamp 0 10 5
5
> clamp 0 10 99
10
```

[Source of `clamp`](../../stdlib/core.mdk#L193)

## Rendering

### `Debug`

```
interface Debug a
  debug : a -> String
```

Types with a developer-facing text rendering.

`debug` renders a value as Medaka source: strings and characters are
quoted and escaped, constructors are shown by name, and lists, arrays,
and tuples use their literal syntax. `medaka test` compares a doctest's
result against its expected text with `debug`. `Display` is the
user-facing counterpart, which leaves strings unquoted.

Implemented by: `(a, b)`, `(a, b, c)`, `(a, b, c, d)`, `(a, b, c, d, e)`, [`Arch`](env.md#arch), [`ArgSpec`](args.md#argspec), [`Args`](args.md#args-1), [`Arity`](args.md#arity), `Array`, `Bool`, [`Bytes`](bytes.md#bytes-1), [`ChannelClosed`](async.channel.md#channelclosed), `Char`, [`Color`](term.style.md#color), [`Components`](time.date_time.md#components), [`ControlFlow`](core.md#controlflow), [`Date`](time.date.md#date), [`DateTime`](time.date_time.md#datetime), [`Deadline`](async.deadline.md#deadline), [`DecodeError`](json.decoder.md#decodeerror), [`DecodeProblem`](json.decoder.md#decodeproblem), [`Deque`](deque.md#deque-1), [`Down`](list.md#down), [`DrainResult`](process_async.md#drainresult), [`Duration`](time.duration.md#duration), [`Edit`](diff.md#edit), [`ExitStatus`](process.md#exitstatus), [`Expectation`](test.md#expectation), [`Family`](net.ip_addr.md#family), [`FileKind`](fs.md#filekind), [`FileStat`](fs.md#filestat), [`FlagSpec`](args.md#flagspec), `Float`, [`Generator`](random.generator.md#generator), [`Group`](regex.md#group), [`GroupChoice`](process.md#groupchoice), [`HashMap`](hash_map.md#hashmap), [`HashSet`](hash_set.md#hashset), [`Heap`](heap.md#heap-1), `I32`, `I64`, [`Instant`](time.instant.md#instant), `Int`, [`IoError`](io_error.md#ioerror), [`IpAddr`](net.ip_addr.md#ipaddr), [`IpPrefix`](net.ip_prefix.md#ipprefix), [`Json`](json.md#json-1), [`KeyedHeap`](keyed_heap.md#keyedheap), [`Kind`](io_error.md#kind), [`LaunchProgress`](process.md#launchprogress), [`Level`](log.md#level), `List`, [`Map`](map.md#map-1), [`Match`](regex.md#match), [`Measurement`](benchmark.md#measurement), [`Member`](json.encoder.md#member), [`MutBytes`](mut_bytes.md#mutbytes), [`NonEmpty`](non_empty.md#nonempty), [`Offset`](time.offset.md#offset), [`Option`](core.md#option), [`Options`](benchmark.md#options), [`Ordering`](core.md#ordering), [`Os`](env.md#os), [`Outcome`](args.md#outcome), [`OutputStream`](process.md#outputstream), [`ParseError`](parser.md#parseerror), [`PathSegment`](json.decoder.md#pathsegment), [`PercentError`](percent.md#percenterror), [`PipeChoice`](process.md#pipechoice), [`ProcessError`](process.md#processerror), [`ProcessOperation`](process.md#processoperation), [`ProcessSignal`](process.md#processsignal), [`RField`](core.md#rfield), [`ReadResult`](process_async.md#readresult), [`Record`](log.md#record), [`Regex`](regex.md#regex-1), [`RegexError`](regex.md#regexerror), [`Rep`](core.md#rep), [`Result`](core.md#result), [`RunEnd`](process.md#runend), [`RunOptions`](process.md#runoptions), [`RunResult`](process.md#runresult), [`Set`](set.md#set-1), [`Signal`](signal.md#signal-1), [`Size`](term.md#size), [`SocketAddr`](net.socket_addr.md#socketaddr), [`SpawnOptions`](process.md#spawnoptions), [`StartError`](process.md#starterror), [`StopResult`](process_async.md#stopresult), `String`, [`Style`](term.style.md#style), [`TimeOfDay`](time.time_of_day.md#timeofday), [`Toml`](toml.md#toml-1), [`TomlValue`](toml.md#tomlvalue), [`Trailing`](args.md#trailing), `U16`, `U32`, `U64`, `U8`, `Unit`, [`Unknown`](args.md#unknown), [`Validation`](validation.md#validation-1), [`Vector`](vector.md#vector-1), [`Visibility`](args.md#visibility), [`WaitResult`](process_async.md#waitresult), [`Weekday`](time.date.md#weekday), [`WorkDir`](process.md#workdir), [`WriteResult`](process_async.md#writeresult)

[Source of `Debug`](../../stdlib/core.mdk#L342)

### `Display`

```
interface Display a
  display : a -> String
```

Types with a user-facing text rendering.

`display` is what string interpolation calls: `"\{e}"` is `display e`.
It differs from `debug` in one way: strings and characters are spliced in
as they are, not quoted. For every other type it matches `debug`, and
nested strings stay unquoted. `deriving (Display)` works like
`deriving (Debug)`.

Implemented by: `(a, b)`, `(a, b, c)`, `(a, b, c, d)`, `(a, b, c, d, e)`, `Array`, `Bool`, `Char`, [`Date`](time.date.md#date), [`DateTime`](time.date_time.md#datetime), [`DecodeError`](json.decoder.md#decodeerror), [`Deque`](deque.md#deque-1), [`Duration`](time.duration.md#duration), `Float`, [`HashMap`](hash_map.md#hashmap), [`HashSet`](hash_set.md#hashset), [`Heap`](heap.md#heap-1), `I32`, `I64`, `Int`, [`IoError`](io_error.md#ioerror), [`IpAddr`](net.ip_addr.md#ipaddr), [`IpPrefix`](net.ip_prefix.md#ipprefix), [`Json`](json.md#json-1), [`KeyedHeap`](keyed_heap.md#keyedheap), [`Level`](log.md#level), `List`, [`Map`](map.md#map-1), [`Measurement`](benchmark.md#measurement), [`NonEmpty`](non_empty.md#nonempty), [`Offset`](time.offset.md#offset), [`Option`](core.md#option), [`Ordering`](core.md#ordering), [`ParseError`](parser.md#parseerror), [`ProcessError`](process.md#processerror), [`RegexError`](regex.md#regexerror), [`Result`](core.md#result), [`Set`](set.md#set-1), [`SocketAddr`](net.socket_addr.md#socketaddr), [`StartError`](process.md#starterror), `String`, [`TimeOfDay`](time.time_of_day.md#timeofday), [`Toml`](toml.md#toml-1), [`TomlValue`](toml.md#tomlvalue), `U16`, `U32`, `U64`, `U8`, `Unit`, [`Validation`](validation.md#validation-1), [`Vector`](vector.md#vector-1)

[Source of `Display`](../../stdlib/core.mdk#L591)

### `derivedDisplayWrap`

```
derivedDisplayWrap : String -> String
derivedDisplayWrap s
```

Parenthesizes a rendered field unless it is a single token. Exported for
the code the compiler generates for `deriving (Display)`.

[Source of `derivedDisplayWrap`](../../stdlib/core.mdk#L700)

### `derivedDebugWrap`

```
derivedDebugWrap : String -> String
derivedDebugWrap s
```

Parenthesizes a rendered `Debug` field unless it is a single token, skipping
string and char literals when it looks for the first top-level space.
Exported for the code the compiler generates for `deriving (Debug)`.

[Source of `derivedDebugWrap`](../../stdlib/core.mdk#L715)

## Hashing

### `Hashable`

```
interface Hashable a
  hash : a -> Int
```

Types that can be used as hash-table keys.

Values that are equal by `Eq` must have equal hashes. Hashes need not be
unique, and may be negative. The compound instances (`Option`, `Result`,
`List`, `Array`, tuples) and `deriving (Hashable)` all use the same fold
over the fields, so an array hashes the same as the list of its
elements.

Implemented by: `(a, b)`, `(a, b, c)`, `(a, b, c, d)`, `(a, b, c, d, e)`, `Array`, `Bool`, [`Bytes`](bytes.md#bytes-1), `Char`, [`ControlFlow`](core.md#controlflow), `Float`, `I32`, `I64`, `Int`, [`IpAddr`](net.ip_addr.md#ipaddr), [`IpPrefix`](net.ip_prefix.md#ipprefix), `List`, [`Map`](map.md#map-1), [`Option`](core.md#option), [`Ordering`](core.md#ordering), [`Result`](core.md#result), [`Set`](set.md#set-1), [`SocketAddr`](net.socket_addr.md#socketaddr), `String`, `U16`, `U32`, `U64`, `U8`, `Unit`, [`Vector`](vector.md#vector-1)

[Source of `Hashable`](../../stdlib/core.mdk#L842)

### `derivedHashStep`

```
derivedHashStep : Int -> Int -> Int
derivedHashStep acc h
```

One step of the hash fold, `acc * 33 + h`. Exported for the code the
compiler generates for `deriving (Hashable)`.

[Source of `derivedHashStep`](../../stdlib/core.mdk#L889)

## Output

### `println`

```
println : Display a => a -> <Stdout> Unit
println x
```

Types: [`Display`](#display)

Writes a value to standard output, followed by a newline.

The value is rendered with `display`, so strings print without quotes
and a `map.Map` prints as `Map { 1 => 10 }`. For the `debug` rendering, use
`io.inspect`.

```medaka
main =
  println "ready"
  println [1, 2, 3]
  println "\{6 * 7} items"
```

[Source of `println`](../../stdlib/core.mdk#L951)

### `print`

```
print : Display a => a -> <Stdout> Unit
print x
```

Types: [`Display`](#display)

Writes a value to standard output with no trailing newline. See `println`.

[Source of `print`](../../stdlib/core.mdk#L956)

## Numbers

### `Num`

```
interface Num a
  add : a -> a -> a
  sub : a -> a -> a
  mul : a -> a -> a
  div : a -> a -> a
  negate : a -> a
  abs : a -> a
  signum : a -> a
  fromInt : Int -> a
  rem : a -> a -> a
```

Numeric types.

The arithmetic operators are built in for `Int` and `Float`; on any other
type, `+`, `-`, `*`, `/`, and `%` dispatch to `add`, `sub`, `mul`, `div`,
and `rem`. `div` truncates for `Int` and is true division for `Float`.
`rem` keeps the dividend's sign for a nonzero result.

```medaka
> rem (-7) 3
-1
> rem 5.5 2.0
1.5
```

Implemented by: `Float`, `I32`, `I64`, `Int`, `U16`, `U32`, `U64`, `U8`

[Source of `Num`](../../stdlib/core.mdk#L973)

### `isEven`

```
isEven : Int -> Bool
isEven n
```

Whether `n` is divisible by two. Negative numbers included.

```medaka
> isEven 4
True
> isEven 7
False
```

[Source of `isEven`](../../stdlib/core.mdk#L1057)

### `isOdd`

```
isOdd : Int -> Bool
isOdd n
```

Whether `n` is not divisible by two.

```medaka
> isOdd 3
True
```

[Source of `isOdd`](../../stdlib/core.mdk#L1065)

### `checkedAdd`

```
checkedAdd : Int -> Int -> Option Int
checkedAdd a b
```

Types: [`Option`](#option)

The sum of two integers, or `None` when it does not fit `Int`.

`+` panics on overflow. Use `checkedAdd` where an operand comes from
outside the program, such as a length read from a file or a request, and
an out-of-range value should be refused rather than stop the program.

```medaka
> checkedAdd 2 3
Some 5
> checkedAdd intMaxBound 1
None
> checkedAdd intMinBound (-1)
None
```

[Source of `checkedAdd`](../../stdlib/core.mdk#L1084)

### `checkedSub`

```
checkedSub : Int -> Int -> Option Int
checkedSub a b
```

Types: [`Option`](#option)

The difference of two integers, or `None` when it does not fit `Int`.
See `checkedAdd`.

```medaka
> checkedSub 2 3
Some (-1)
> checkedSub intMinBound 1
None
> checkedSub 0 intMinBound
None
```

[Source of `checkedSub`](../../stdlib/core.mdk#L1101)

### `checkedMul`

```
checkedMul : Int -> Int -> Option Int
checkedMul a b
```

Types: [`Option`](#option)

The product of two integers, or `None` when it does not fit `Int`.
See `checkedAdd`.

```medaka
> checkedMul 6 7
Some 42
> checkedMul intMaxBound 2
None
> checkedMul intMinBound (-1)
None
> checkedMul (-1) intMaxBound
Some (-4611686018427387903)
```

[Source of `checkedMul`](../../stdlib/core.mdk#L1120)

### `Bounded`

```
interface Bounded a
  minBound : a
  maxBound : a
```

Types with a smallest and a largest value.

Implemented by: `Bool`, `Char`, `I32`, `I64`, `Int`, [`Ordering`](core.md#ordering), `U16`, `U32`, `U64`, `U8`

[Source of `Bounded`](../../stdlib/core.mdk#L1135)

## Mapping and sequencing

### `Mappable`

```
interface Mappable f
  map : (a -> <e> b) -> f a -> <e> f b
```

Containers whose elements can be transformed in place.

`map` must preserve the container's shape: `map identity` is the identity,
and `map (g << f)` equals `map g << map f`.

Implemented by: `Array`, [`BResult`](byte_parser.md#bresult), [`Deque`](deque.md#deque-1), [`KeyedHeap`](keyed_heap.md#keyedheap), `List`, [`Map`](map.md#map-1), [`NonEmpty`](non_empty.md#nonempty), [`Option`](core.md#option), [`Result`](core.md#result), [`Validation`](validation.md#validation-1)

[Source of `Mappable`](../../stdlib/core.mdk#L1184)

### `mapConst`

```
mapConst : Mappable f => b -> f a -> f b
mapConst b fa
```

Types: [`Mappable`](#mappable)

The container with every element replaced by `b`.

Equivalent to `map (const b)`.

```medaka
> mapConst 9 (Some 5)
Some 9
```

[Source of `mapConst`](../../stdlib/core.mdk#L1207)

### `Applicative`

```
interface Applicative f
  pure : a -> f a
  ap : f (a -> b) -> f a -> f b
```

Containers that can wrap a plain value and apply a wrapped function to a
wrapped argument.

`pure` wraps a value. `ap` applies a function inside one container to a
value inside another. The instances follow the usual applicative laws.

Implemented by: `List`, [`Option`](core.md#option), [`Result`](core.md#result), [`Validation`](validation.md#validation-1)

[Source of `Applicative`](../../stdlib/core.mdk#L1216)

### `map2`

```
map2 : Applicative f => (a -> b -> c) -> f a -> f b -> f c
map2 f fa fb
```

Types: [`Applicative`](#applicative)

Combines two wrapped values with a two-argument function.

For `Option` and `Result`, the result is `None` or the first `Err` when
either input is. For lists, `f` is applied to every pair.

```medaka
> map2 (a b => a + b) (Some 3) (Some 4)
Some 7
> map2 (a b => a + b) [1, 2] [10, 20]
[11, 21, 12, 22]
```

[Source of `map2`](../../stdlib/core.mdk#L1249)

### `map3`

```
map3 : Applicative f => (a -> b -> c -> d) -> f a -> f b -> f c -> f d
map3 f fa fb fc
```

Types: [`Applicative`](#applicative)

Combines three wrapped values with a three-argument function. See
`map2`.

```medaka
> map3 (a b c => a + b + c) (Some 1) (Some 2) (Some 3)
Some 6
```

[Source of `map3`](../../stdlib/core.mdk#L1261)

### `Thenable`

```
interface Thenable m
  andThen : m a -> (a -> <e> m b) -> <e> m b
```

Containers whose computations can be sequenced, each step seeing the
result of the last.

`andThen m f` runs `m`, then passes its result to `f`. It is what `do`
notation desugars to. For `Option` and `Result`, a `None` or `Err` stops
the sequence.

Implemented by: `List`, [`Option`](core.md#option), [`Result`](core.md#result)

[Source of `Thenable`](../../stdlib/core.mdk#L1274)

### `flatMap`

```
flatMap : Thenable m => (a -> <e> m b) -> m a -> <e> m b
flatMap f ma
```

Types: [`Thenable`](#thenable)

`andThen` with its arguments swapped.

```medaka
> flatMap (n => [n, n * 10]) [1, 2]
[1, 10, 2, 20]
```

[Source of `flatMap`](../../stdlib/core.mdk#L1281)

### `flat`

```
flat : Thenable m => m (m a) -> m a
flat x
```

Types: [`Thenable`](#thenable)

Removes one level of nesting: `Some (Some 1)` becomes `Some 1`.

```medaka
> flat [[1, 2], [], [3]]
[1, 2, 3]
```

[Source of `flat`](../../stdlib/core.mdk#L1289)

### `when`

```
when : Thenable m => Bool -> m Unit -> m Unit
when b m
```

Types: [`Thenable`](#thenable)

Runs an action only when the condition holds.

```medaka
checkName : Bool -> String -> Result String String
checkName strict name = do
  when (strict && name == "") (Err "no name")
  Ok name
```

[Source of `when`](../../stdlib/core.mdk#L1301)

### `unless`

```
unless : Thenable m => Bool -> m Unit -> m Unit
unless b m
```

Types: [`Thenable`](#thenable)

Runs an action only when the condition does not hold.

[Source of `unless`](../../stdlib/core.mdk#L1306)

### `DeferredMappable`

```
interface DeferredMappable (f : Effect -> Type -> Type)
  deferMap : (a -> <e> b) -> f e a -> f e b
```

Containers that record an effect to perform later.

`Mappable`, `Applicative`, and `Thenable` perform a callback's effects at
the call. The `DeferredMappable` family instead records them in the container's
`Effect` index: `deferMap` and `deferThen` perform nothing, and the
recorded effects run when the container is eliminated (`async.run` for
`async.Async`). An `Async <IO> Int` can therefore be built inside a function
typed `<>`.

The method names differ from `map` and `andThen` so that each block form
picks one family: a `defer` block desugars to `deferThen` and `deferPure`
the way a `do` block desugars to `andThen` and `pure`.

On an `async.Async`, a `deferMap` is a step of its own, and another task may
run before it.

Implemented by: [`Async`](async.md#async-1), [`ByteParserE`](byte_parser.md#byteparsere), [`DecoderE`](json.decoder.md#decodere), [`ParserE`](parser.md#parsere)

[Source of `DeferredMappable`](../../stdlib/core.mdk#L1332)

### `DeferredApplicative`

```
interface DeferredApplicative (f : Effect -> Type -> Type)
  deferPure : a -> f e a
  deferAp : f e (a -> b) -> f e a -> f e b
```

Deferred containers with a pure injection and application.

`deferPure` wraps a value and records no effect. `deferAp` applies a
deferred function to a deferred argument.

Implemented by: [`Async`](async.md#async-1), [`ByteParserE`](byte_parser.md#byteparsere), [`DecoderE`](json.decoder.md#decodere), [`ParserE`](parser.md#parsere)

[Source of `DeferredApplicative`](../../stdlib/core.mdk#L1339)

### `DeferredThenable`

```
interface DeferredThenable (f : Effect -> Type -> Type)
  deferThen : f e a -> (a -> <e> f e b) -> f e b
```

Deferred containers that can be sequenced.

`deferThen ma f` records `f` to run on the value of `ma`. A `defer` block
desugars to it.

On an `async.Async`, each `deferThen` is a step of its own, and another task
may run between `ma` and `f`.

Implemented by: [`Async`](async.md#async-1), [`ByteParserE`](byte_parser.md#byteparsere), [`DecoderE`](json.decoder.md#decodere), [`ParserE`](parser.md#parsere)

[Source of `DeferredThenable`](../../stdlib/core.mdk#L1350)

### `deferFlatMap`

```
deferFlatMap : DeferredThenable m => (a -> <e> m e b) -> m e a -> m e b
deferFlatMap f ma
```

Types: [`DeferredThenable`](#deferredthenable)

`deferThen` with arguments flipped.

[Source of `deferFlatMap`](../../stdlib/core.mdk#L1354)

### `deferWhen`

```
deferWhen : DeferredApplicative m => Bool -> m e Unit -> m e Unit
deferWhen b m
```

Types: [`DeferredApplicative`](#deferredapplicative)

`when` for the deferred family: runs the action only when the condition
holds. `when` itself does not apply, since its type cannot describe an
`Effect`-indexed container.

[Source of `deferWhen`](../../stdlib/core.mdk#L1361)

### `deferUnless`

```
deferUnless : DeferredApplicative m => Bool -> m e Unit -> m e Unit
deferUnless b m
```

Types: [`DeferredApplicative`](#deferredapplicative)

`unless` for the deferred family: the opposite of `deferWhen`.

[Source of `deferUnless`](../../stdlib/core.mdk#L1366)

### `foldThen`

```
foldThen : Thenable m => (b -> a -> <e> m b) -> b -> List a -> <e> m b
foldThen f z _
```

Types: [`Thenable`](#thenable)

A left fold whose step is an action, run in order over the list.

```medaka
> foldThen (acc x => Some (acc + x)) 0 [1, 2, 3]
Some 6
```

[Source of `foldThen`](../../stdlib/core.mdk#L1374)

### `repeatThen`

```
repeatThen : Thenable m => Int -> m a -> m (List a)
repeatThen n action
```

Types: [`Thenable`](#thenable)

Runs an action `n` times and collects the results in order.

`pure []` when `n <= 0`.

```medaka
> repeatThen 3 (Some 7)
Some [7, 7, 7]
```

[Source of `repeatThen`](../../stdlib/core.mdk#L1385)

### `filterThen`

```
filterThen : Thenable m => (a -> <e> m Bool) -> List a -> <e> m (List a)
filterThen f _
```

Types: [`Thenable`](#thenable)

Keeps the elements for which an action returns `True`, in order.

```medaka
> filterThen (x => Some (x > 1)) [1, 2, 3]
Some [2, 3]
```

[Source of `filterThen`](../../stdlib/core.mdk#L1395)

### `forEach`

```
forEach : Thenable m => (a -> <e> m Unit) -> List a -> <e> m Unit
forEach f _
```

Types: [`Thenable`](#thenable)

Runs an action for each element in order, discarding the results.

```medaka
> forEach (x => Some ()) [1, 2, 3]
Some ()
```

[Source of `forEach`](../../stdlib/core.mdk#L1408)

### `each`

```
each : Foldable t => (a -> <e> Unit) -> t a -> <e> Unit
each f t
```

Types: [`Foldable`](#foldable)

Calls a function on each element in order, for its effect.

```medaka
> each (x => ()) [1, 2, 3]
()
> each (x => ()) [|1, 2, 3|]
()
```

[Source of `each`](../../stdlib/core.mdk#L1419)

### `runEach`

```
runEach : Thenable m => List (m a) -> m Unit
```

Types: [`Thenable`](#thenable)

Runs each action in the list in order, discarding the results.

```medaka
> runEach [Some 1, Some 2]
Some ()
```

[Source of `runEach`](../../stdlib/core.mdk#L1427)

### `Alternative`

```
interface Alternative f
  noMatch : f a
  orElse : f a -> f a -> f a
  orElseWith : f a -> (Unit -> <e> f a) -> <e> f a
```

Containers with a notion of failure and a fallback.

`noMatch` is the failing value: `None`, or the empty list. `orElse a b`
is `a` unless `a` failed, in which case it is `b`. For lists, `orElse` is
concatenation. `noMatch` is the identity for `orElse`, and `orElse` is
associative.

`orElseWith a k` is `orElse a (k ())`, except that for `Option` the
fallback `k` runs only when `a` failed.

```medaka
> orElse None (Some 2)
Some 2
> orElse [1, 2] [3]
[1, 2, 3]
> orElseWith None (u => Some 2)
Some 2
> orElseWith [1, 2] (u => [3])
[1, 2, 3]
```

Implemented by: `List`, [`Option`](core.md#option)

[Source of `Alternative`](../../stdlib/core.mdk#L1471)

### `guard`

```
guard : Alternative f => Bool -> f Unit
```

Types: [`Alternative`](#alternative)

Succeeds when the condition holds and fails otherwise.

`guard True` is `pure ()`; `guard False` is `noMatch`. Use it to stop an
`Alternative` computation on a condition.

```medaka
> (guard True : Option Unit)
Some ()
> (guard False : Option Unit)
None
```

[Source of `guard`](../../stdlib/core.mdk#L1504)

### `Bimappable`

```
interface Bimappable p
  bimap : (a -> <e> c) -> (b -> <e> d) -> p a b -> <e> p c d
  mapFirst : (a -> <e> c) -> p a b -> <e> p c b  -- has a default
  mapSecond : (b -> <e> d) -> p a b -> <e> p a d  -- has a default
```

Two-parameter types whose parameters can be mapped independently.

`bimap f g` applies `f` to the first parameter and `g` to the second.
`mapFirst` and `mapSecond` map one side and default to `bimap` with
`identity` on the other. For `Result`, the first side is `Err` and the
second is `Ok`.

```medaka
> bimap (n => n + 1) (n => n * 2) (Ok 5 : Result Int Int)
Ok 10
> bimap (n => n + 1) (n => n * 2) (Err 5 : Result Int Int)
Err 6
```

Implemented by: `(a, b)`, [`Result`](core.md#result)

[Source of `Bimappable`](../../stdlib/core.mdk#L1520)

## Containers

### `ControlFlow`

```
data ControlFlow b
  = Continue b
  | Break b
```

The step result of `foldUntil`: `Continue` carries the accumulator
onward, `Break` ends the fold with its payload as the final result.

```medaka
> foldUntil (acc x => if x > 2 then Break acc else Continue (acc + x)) 0 [1, 2, 3, 4]
3
```

Instances: `Eq`, `Ord`, `Debug`, `Hashable`

[Source of `ControlFlow`](../../stdlib/core.mdk#L1554)

### `Foldable`

```
interface Foldable t
  fold : (b -> a -> <e> b) -> b -> t a -> <e> b
  foldRight : (a -> b -> <e> b) -> b -> t a -> <e> b
  foldMap : Monoid m => (a -> <e> m) -> t a -> <e> m  -- has a default
  foldUntil : (b -> a -> <e> ControlFlow b) -> b -> t a -> <e> b  -- has a default
  toList : t a -> List a
  isEmpty : t a -> Bool  -- has a default
  length : t a -> Int  -- has a default
```

Types: [`Monoid`](#monoid), [`ControlFlow`](#controlflow)

Containers whose elements can be reduced to a single value.

`fold` is a strict left fold. `foldRight` is the right fold, which
preserves element order in the result and is the one to use when the
step builds a structure. An instance defines `fold`, `foldRight`, and
`toList`; `foldMap`, `foldUntil`, `length`, and `isEmpty` have defaults,
which an instance may override where a faster version exists.

`foldUntil` is a left fold that can stop early: the step returns
`Continue acc` to go on or `Break result` to finish with `result`,
leaving the remaining elements unvisited.

```medaka
> fold (acc x => acc + x) 0 [1, 2, 3]
6
> length (Some 5)
1
> foldUntil (acc x => if x > 2 then Break x else Continue acc) 0 [1, 2, 3, 4]
3
```

Implemented by: `Array`, [`Deque`](deque.md#deque-1), [`HashMap`](hash_map.md#hashmap), [`HashSet`](hash_set.md#hashset), [`Heap`](heap.md#heap-1), [`KeyedHeap`](keyed_heap.md#keyedheap), `List`, [`Map`](map.md#map-1), [`NonEmpty`](non_empty.md#nonempty), [`Option`](core.md#option), [`Result`](core.md#result), [`Seq`](seq.md#seq-1), [`Set`](set.md#set-1), [`Validation`](validation.md#validation-1), [`Vector`](vector.md#vector-1)

[Source of `Foldable`](../../stdlib/core.mdk#L1577)

### `Filterable`

```
interface Filterable f
  filterMap : (a -> <e> Option b) -> f a -> <e> f b
  filter : (a -> <e> Bool) -> f a -> <e> f a  -- has a default
```

Types: [`Option`](#option)

Containers whose elements can be dropped.

`filterMap` keeps the `Some` results of applying a function to each
element. `filter` keeps the elements satisfying a predicate, and defaults
to a definition in terms of `filterMap`. Not every `Mappable` container
is `Filterable`: a fixed-shape container cannot shrink.

Implemented by: `Array`, `List`, [`Map`](map.md#map-1)

[Source of `Filterable`](../../stdlib/core.mdk#L1604)

### `FromEntries`

```
interface FromEntries c e
  fromEntries : List e -> c
```

Containers that can be built from a list of entries.

The container literals desugar to `fromEntries`: `Map { k => v }` is
`fromEntries [(k, v)]` and `Set { x }` is `fromEntries [x]`, with the
result type pinned to the named container. `c` is the container and `e`
its entry type: `(k, v)` for a map, the element for a set. Each container
module defines its own instance.

Implemented by: [`Map`](map.md#map-1), [`Set`](set.md#set-1)

[Source of `FromEntries`](../../stdlib/core.mdk#L1616)

### `Index`

```
interface Index c k v
  index : c -> k -> v
```

Containers that can be read at a key.

`index c k` is the value at `k`; the `c[k]` syntax dispatches here. An
instance panics with an index error when `k` is out of range or absent.

Implemented by: `Array`, [`Bytes`](bytes.md#bytes-1), [`HashMap`](hash_map.md#hashmap), `List`, [`Map`](map.md#map-1), [`MutBytes`](mut_bytes.md#mutbytes), `String`, [`Vector`](vector.md#vector-1)

[Source of `Index`](../../stdlib/core.mdk#L1623)

### `IndexMut`

```
interface IndexMut c k v
  setIndex : c -> k -> v -> c
```

Containers that can be written at a key.

`setIndex c k v` writes `v` at `k` and returns the container, mutated in
place where the container is mutable.

Implemented by: `Array`, [`Vector`](vector.md#vector-1)

[Source of `IndexMut`](../../stdlib/core.mdk#L1630)

### `Slice`

```
interface Slice c
  slice : c -> Int -> Int -> c
```

Containers that can be sliced by a half-open index range.

`slice c lo hi` is the sub-container over indices `[lo, hi)`. The
`c.[lo..hi]` and `c.[lo..=hi]` syntax dispatches here.

Implemented by: `Array`, [`Bytes`](bytes.md#bytes-1), `List`, `String`

[Source of `Slice`](../../stdlib/core.mdk#L1699)

### `sliceInclusiveEnd`

```
sliceInclusiveEnd : Int -> Int
sliceInclusiveEnd hi
```

The exclusive end of an inclusive slice `a.[lo..=hi]`. Exported for the
code the compiler generates for that slice.

[Source of `sliceInclusiveEnd`](../../stdlib/core.mdk#L1774)

### `Traversable`

```
interface Traversable t
  traverse : Thenable m => (a -> <e> m b) -> t a -> <e> m (t b)
  sequence : Thenable m => t (m a) -> m (t a)  -- has a default
```

Types: [`Thenable`](#thenable)

Containers whose elements can be visited left to right with an action,
collecting the results inside the action's type.

`traverse f` applies `f` to each element and gathers the results.
`sequence` turns a container of actions into an action producing the
container. With `Option` or `Result` as the action, the first `None` or
`Err` is the result.

```medaka
> traverse (x => if x > 0 then Some x else None) [1, 2, 3]
Some [1, 2, 3]
> sequence [Ok 1, Err 99, Ok 3]
Err 99
```

Implemented by: `Array`, `List`, [`NonEmpty`](non_empty.md#nonempty), [`Option`](core.md#option), [`Result`](core.md#result), [`Validation`](validation.md#validation-1)

[Source of `Traversable`](../../stdlib/core.mdk#L1860)

## Folding

### `any`

```
any : Foldable t => (a -> <e> Bool) -> t a -> <e> Bool
any f xs
```

Types: [`Foldable`](#foldable)

Whether at least one element satisfies `f`.

```medaka
> any (x => x > 2) [1, 2, 3]
True
```

[Source of `any`](../../stdlib/core.mdk#L1940)

### `all`

```
all : Foldable t => (a -> <e> Bool) -> t a -> <e> Bool
all f xs
```

Types: [`Foldable`](#foldable)

Whether every element satisfies `f`.

`True` on an empty container.

```medaka
> all (x => x > 0) [1, 2, 3]
True
> all (x => x > 0) []
True
```

[Source of `all`](../../stdlib/core.mdk#L1955)

### `find`

```
find : Foldable t => (a -> <e> Bool) -> t a -> <e> Option a
find f xs
```

Types: [`Foldable`](#foldable), [`Option`](#option)

The first element satisfying `f`, or `None`.

```medaka
> find (x => x > 1) [1, 2, 3]
Some 2
```

[Source of `find`](../../stdlib/core.mdk#L1963)

### `count`

```
count : Foldable t => (a -> <e> Bool) -> t a -> <e> Int
count f xs
```

Types: [`Foldable`](#foldable)

The number of elements satisfying `f`.

```medaka
> count isEven [1, 2, 3, 4]
2
```

[Source of `count`](../../stdlib/core.mdk#L1971)

### `sum`

```
sum : (Foldable t, Num a) => t a -> a
sum xs
```

Types: [`Foldable`](#foldable), [`Num`](#num)

The sum of the elements. `0` for an empty container.

```medaka
> sum [1, 2, 3]
6
```

[Source of `sum`](../../stdlib/core.mdk#L1983)

### `product`

```
product : (Foldable t, Num a) => t a -> a
product xs
```

Types: [`Foldable`](#foldable), [`Num`](#num)

The product of the elements. `1` for an empty container.

```medaka
> product [2, 3, 4]
24
```

[Source of `product`](../../stdlib/core.mdk#L1991)

### `elem`

```
elem : (Foldable t, Eq a) => a -> t a -> Bool
elem a xs
```

Types: [`Foldable`](#foldable), [`Eq`](#eq)

Whether the value occurs in the container.

```medaka
> elem 2 [1, 2, 3]
True
```

[Source of `elem`](../../stdlib/core.mdk#L1999)

### `notElem`

```
notElem : (Foldable t, Eq a) => a -> t a -> Bool
notElem a xs
```

Types: [`Foldable`](#foldable), [`Eq`](#eq)

Whether the value does not occur in the container.

```medaka
> filter (w => notElem w ["a", "the"]) ["the", "red", "fox"]
["red", "fox"]
```

[Source of `notElem`](../../stdlib/core.mdk#L2007)

### `maximum`

```
maximum : (Foldable t, Ord a) => t a -> Option a
maximum xs
```

Types: [`Foldable`](#foldable), [`Ord`](#ord), [`Option`](#option)

The largest element, or `None` when the container is empty.

```medaka
> maximum [3, 1, 2]
Some 3
```

[Source of `maximum`](../../stdlib/core.mdk#L2015)

### `minimum`

```
minimum : (Foldable t, Ord a) => t a -> Option a
minimum xs
```

Types: [`Foldable`](#foldable), [`Ord`](#ord), [`Option`](#option)

The smallest element, or `None` when the container is empty.

```medaka
> minimum [3, 1, 2]
Some 1
```

[Source of `minimum`](../../stdlib/core.mdk#L2029)

## Booleans

### `otherwise`

```
otherwise : Bool
```

`True`, for the final guard of a guard chain.

```medaka
size : Int -> String
size n
  | n < 10 = "small"
  | n < 100 = "medium"
  | otherwise = "large"
```

[Source of `otherwise`](../../stdlib/core.mdk#L2061)

### `not`

```
not : Bool -> Bool
```

Logical negation.

[Source of `not`](../../stdlib/core.mdk#L2066)

### `and`

```
and : Bool -> Bool -> Bool
```

Logical and, with both arguments evaluated.

The `&&` operator evaluates its right operand only when the left is
`True`.

[Source of `and`](../../stdlib/core.mdk#L2075)

### `or`

```
or : Bool -> Bool -> Bool
```

Logical or, with both arguments evaluated.

The `||` operator evaluates its right operand only when the left is
`False`.

[Source of `or`](../../stdlib/core.mdk#L2084)

### `xor`

```
xor : Bool -> Bool -> Bool
xor a b
```

Exclusive or.

[Source of `xor`](../../stdlib/core.mdk#L2090)

## Options

### `isSome`

```
isSome : Option a -> Bool
```

Types: [`Option`](#option)

Whether the value is `Some`.

[Source of `isSome`](../../stdlib/core.mdk#L2097)

### `isNone`

```
isNone : Option a -> Bool
```

Types: [`Option`](#option)

Whether the value is `None`.

[Source of `isNone`](../../stdlib/core.mdk#L2103)

### `optionOr`

```
optionOr : a -> Option a -> a
optionOr d _
```

Types: [`Option`](#option)

The value inside a `Some`, or the default for `None`.

```medaka
> optionOr 0 (Some 42)
42
> optionOr 0 None
0
```

[Source of `optionOr`](../../stdlib/core.mdk#L2114)

### `optionOrElse`

```
optionOrElse : (Unit -> <e> a) -> Option a -> <e> a
optionOrElse k _
```

Types: [`Option`](#option)

The value inside a `Some`, or the result of calling `k ()` for `None`.

The fallback runs only when there is no value, so it can be expensive or
effectful.

```medaka
> optionOrElse (u => 0) (Some 42)
42
> optionOrElse (u => 0) None
0
```

[Source of `optionOrElse`](../../stdlib/core.mdk#L2128)

### `optionOrPanic`

```
optionOrPanic : String -> Option a -> a
optionOrPanic context _
```

Types: [`Option`](#option)

The value inside a `Some`, or a panic with `context` as its message
for `None`.

For an invariant the caller knows holds, where `context` says why. There
is no form without `context`. `optionOr` recovers with a default instead.

```medaka
> optionOrPanic "the table is installed before any read" (Some 42)
42
```

[Source of `optionOrPanic`](../../stdlib/core.mdk#L2141)

### `option`

```
option : b -> (a -> <e> b) -> Option a -> <e> b
option dflt f _
```

Types: [`Option`](#option)

Applies `f` to the value inside a `Some`, or returns the default for
`None`.

```medaka
> option 0 (x => x + 1) (Some 41)
42
> option 0 (x => x + 1) None
0
```

[Source of `option`](../../stdlib/core.mdk#L2153)

### `okOr`

```
okOr : e -> Option a -> Result e a
okOr e _
```

Types: [`Option`](#option), [`Result`](#result)

The option as a result, with `e` as the error for `None`.

```medaka
> okOr "missing" (Some 1)
Ok 1
> okOr "missing" (None : Option Int)
Err "missing"
```

[Source of `okOr`](../../stdlib/core.mdk#L2164)

### `toOption`

```
toOption : Result e a -> Option a
```

Types: [`Result`](#result), [`Option`](#option)

The result as an option, discarding the error.

```medaka
> toOption (Ok 1)
Some 1
> toOption (Err "boom" : Result String Int)
None
```

[Source of `toOption`](../../stdlib/core.mdk#L2175)

## Results

### `isOk`

```
isOk : Result e a -> Bool
```

Types: [`Result`](#result)

Whether the result is `Ok`.

[Source of `isOk`](../../stdlib/core.mdk#L2183)

### `isErr`

```
isErr : Result e a -> Bool
```

Types: [`Result`](#result)

Whether the result is `Err`.

[Source of `isErr`](../../stdlib/core.mdk#L2189)

### `resultOr`

```
resultOr : a -> Result e a -> a
resultOr d _
```

Types: [`Result`](#result)

The value inside an `Ok`, or the default for `Err`.

```medaka
> resultOr 0 (Ok 42)
42
> resultOr 0 (Err "boom")
0
```

[Source of `resultOr`](../../stdlib/core.mdk#L2200)

### `resultOrElse`

```
resultOrElse : (err -> <e> a) -> Result err a -> <e> a
resultOrElse k _
```

Types: [`Result`](#result)

The value inside an `Ok`, or the result of applying `k` to the error of
an `Err`.

The fallback runs only for an `Err`.

```medaka
> resultOrElse stringLength (Ok 42)
42
> resultOrElse stringLength (Err "boom")
4
```

[Source of `resultOrElse`](../../stdlib/core.mdk#L2214)

### `resultOrPanic`

```
resultOrPanic : Display e => String -> Result e a -> a
resultOrPanic context _
```

Types: [`Display`](#display), [`Result`](#result)

The value inside an `Ok`, or a panic for `Err` whose message is
`context`, a colon, and the error.

For an invariant the caller knows holds, where `context` says why and the
error says what happened. There is no form without `context`. `resultOr`
recovers with a default instead.

```medaka
> resultOrPanic "this name and value are literals" (Ok 42 : Result String Int)
42
```

[Source of `resultOrPanic`](../../stdlib/core.mdk#L2228)

### `bestEffort`

```
bestEffort : String -> Result e a -> Unit
```

Types: [`Result`](#result)

Discards a `Result`, value and error alike, and returns `()`.

For a failure that is acceptable, where the `String` argument states at
the call site why. There is no form without it, and no `Option` twin.

```medaka
> bestEffort "the file may already be gone" (Err "ENOENT" : Result String Int)
()
```

[Source of `bestEffort`](../../stdlib/core.mdk#L2240)

### `result`

```
result : (e -> <eff> c) -> (a -> <eff> c) -> Result e a -> <eff> c
result onErr onOk _
```

Types: [`Result`](#result)

Applies `onErr` to the error of an `Err`, or `onOk` to the value of an
`Ok`.

```medaka
> result (e => 0) (x => x + 1) (Ok 41)
42
> result (e => e) (x => x + 1) (Err 7)
7
```

[Source of `result`](../../stdlib/core.mdk#L2251)

### `mapErr`

```
mapErr : (e -> <x> f) -> Result e a -> <x> Result f a
mapErr f _
```

Types: [`Result`](#result)

Applies `f` to the error of an `Err`, leaving an `Ok` unchanged.

`map` is the counterpart for the `Ok` side.

```medaka
> mapErr (e => "failed: " ++ e) (Err "boom" : Result String Int)
Err "failed: boom"
```

[Source of `mapErr`](../../stdlib/core.mdk#L2262)

## Functions

### `identity`

```
identity : a -> a
identity x
```

Its argument, unchanged.

```medaka
> filterMap identity [Some 1, None, Some 3]
[1, 3]
```

[Source of `identity`](../../stdlib/core.mdk#L2273)

### `fst`

```
fst : (a, b) -> a
```

The first component of a pair.

```medaka
> fst (1, 2)
1
```

[Source of `fst`](../../stdlib/core.mdk#L2281)

### `snd`

```
snd : (a, b) -> b
```

The second component of a pair.

```medaka
> snd ("a", True)
True
```

[Source of `snd`](../../stdlib/core.mdk#L2289)

### `const`

```
const : a -> b -> a
const x _
```

A function that ignores its argument and returns `x`.

```medaka
> map (const 0) [1, 2, 3]
[0, 0, 0]
```

[Source of `const`](../../stdlib/core.mdk#L2297)

### `flip`

```
flip : (a -> b -> <e> c) -> b -> a -> <e> c
flip f b a
```

`f` with its two arguments swapped.

```medaka
> flip (a b => a - b) 1 10
9
```

[Source of `flip`](../../stdlib/core.mdk#L2305)

### `on`

```
on : (b -> b -> <e> c) -> (a -> b) -> a -> a -> <e> c
on f g x y
```

Applies `f` to the results of `g` on each argument.

`on compare fst` compares pairs by their first component.

```medaka
> on compare fst (1, 9) (2, 8)
Lt
```

[Source of `on`](../../stdlib/core.mdk#L2315)

### `curry`

```
curry : ((a, b) -> <e> c) -> a -> b -> <e> c
curry f a b
```

A function on a pair as a function of two arguments. The inverse of
`uncurry`.

```medaka
> curry fst 1 2
1
```

[Source of `curry`](../../stdlib/core.mdk#L2324)

### `uncurry`

```
uncurry : (a -> b -> <e> c) -> (a, b) -> <e> c
uncurry f _
```

A function of two arguments as a function on a pair. The inverse of
`curry`.

```medaka
> uncurry (a b => a + b) (3, 4)
7
```

[Source of `uncurry`](../../stdlib/core.mdk#L2333)

### `discard`

```
discard : Mappable f => f a -> f Unit
discard fa
```

Types: [`Mappable`](#mappable)

The container with its contents replaced by `()`.

Use it to run a computation for its effect or structure alone.

```medaka
> discard (Some 5)
Some ()
```

[Source of `discard`](../../stdlib/core.mdk#L2343)

### `compose`

```
compose : (b -> <e> c) -> (a -> <e> b) -> a -> <e> c
compose g f a
```

Right-to-left composition: `compose g f` applies `f`, then `g`. The
`<<` operator.

```medaka
> compose (+ 1) (* 2) 5
11
```

[Source of `compose`](../../stdlib/core.mdk#L2352)

### `pipe`

```
pipe : (a -> <e> b) -> (b -> <e> c) -> a -> <e> c
pipe f g a
```

Left-to-right composition: `pipe f g` applies `f`, then `g`. The `>>`
operator.

```medaka
> pipe (+ 1) (* 2) 5
12
```

[Source of `pipe`](../../stdlib/core.mdk#L2361)

### `apply`

```
apply : (a -> <e> b) -> a -> <e> b
apply f a
```

Function application as a function: `apply f x` is `f x`.

[Source of `apply`](../../stdlib/core.mdk#L2366)

## Property testing

### `Arbitrary`

```
interface Arbitrary a
  arbitrary : Unit -> <Rand> a
  shrink : a -> List a  -- has a default
```

Types that can generate random values for property tests.

`arbitrary` draws a value in the `<Rand>` effect. `shrink` lists smaller
candidates, tried in order when shrinking a failing example; it defaults
to none.

`medaka test` draws each `prop` parameter from its declared type. A type
you define is drawn through its `Arbitrary` instance when one is in
scope, and built from its constructors otherwise, whether it is the
parameter's own type or a field of another. An instance is matched
against the parameter's whole type, and a property is rejected when the
instance it needs has a `requires` clause that does not hold. `Int`,
`Bool`, `Float`, `Char`, `String`, `Unit`, `List`, `Array`, `Option`,
`Result`, and tuples are generated by the test runner itself. Their
instances are there for a generator that calls `arbitrary` on them.

A failing example is shrunk with its instance's `shrink` when it was
drawn through one, and by the test runner otherwise. An instance's draws
come from the property's seed and leave the program's own draws alone.

Implemented by: `(a, b)`, `(a, b, c)`, `(a, b, c, d)`, `(a, b, c, d, e)`, `Array`, `Bool`, `Char`, `Float`, `Int`, `List`, [`Option`](core.md#option), [`Result`](core.md#result), `String`

[Source of `Arbitrary`](../../stdlib/core.mdk#L2391)

### `arbitraryString`

```
arbitraryString : Unit -> <Rand> String
```

A random string of up to ten printable ASCII characters.

[Source of `arbitraryString`](../../stdlib/core.mdk#L2412)

### `arbitraryList`

```
arbitraryList : (Unit -> <Rand> a) -> Int -> <Rand> List a
arbitraryList gen maxLen
```

A random list of up to `maxLen` elements, each drawn with `gen`.

[Source of `arbitraryList`](../../stdlib/core.mdk#L2425)

## Generic representation

### `Rep`

```
data Rep
  = RCon String (List Rep)
  | RRecord String (List RField)
  | RInt Int
  | RFloat Float
  | RString String
  | RBool Bool
  | RChar Char
  | RUnit
```

Types: [`RField`](#rfield)

A uniform structural view of a value, produced by `deriving (Generic)`.

`RCon` is a constructor with its name and positional fields; `RRecord` is
a record with its name and named fields. The other constructors are the
primitive leaves. A function written over `Rep` works for every type
that derives `Generic`.

Instances: `Eq`, `Debug`

[Source of `Rep`](../../stdlib/core.mdk#L2516)

### `RField`

```
data RField
  = RField { fieldName : String, fieldRep : Rep }
```

Types: [`Rep`](#rep)

A named field inside an `RRecord`.

Instances: `Eq`, `Debug`

[Source of `RField`](../../stdlib/core.mdk#L2528)

### `Generic`

```
interface Generic a
  toRep : a -> Rep
  fromRep : Rep -> a  -- has a default
```

Types: [`Rep`](#rep)

Types with a structural representation.

`toRep` is generated by `deriving (Generic)`. `fromRep` is not yet
implemented and panics when called.

Implemented by: `Bool`, `Char`, `Float`, `Int`, `String`, `Unit`

[Source of `Generic`](../../stdlib/core.mdk#L2537)

## Processes

### `Process`

```
extern data Process (p : Authority Exec)
```

A child process this program started, at the authority of the program
it runs.

Only the runtime produces one, through `process.start` and its siblings.
The `process` module holds the operations on it.

[Source of `Process`](../../stdlib/core.mdk#L2752)

### `LaunchTicket`

```
extern data LaunchTicket (p : Authority Exec)
```

A launch that has not finished: the claim on a child process that is
still being started, or still being cleaned up after a failed start.

`process.submit` answers one, and `process.checkStart` and
`process.abortStart` settle it.

[Source of `LaunchTicket`](../../stdlib/core.mdk#L2759)

## File reads

### `FileReadJob`

```
extern data FileReadJob (p : Authority FileRead) a
```

A read of a whole file that the runtime makes off the program's thread, at
the authority of the path it reads. `a` is what it reads, a `String` or a
`ByteBlock`.

Only the runtime produces one, through the read-start primitives.

[Source of `FileReadJob`](../../stdlib/core.mdk#L2768)

## Bytecode

### `VmProgram`

```
extern data VmProgram
```

A bytecode program the runtime has loaded. The compiler's own tools use
it; nothing in the standard library produces one.

[Source of `VmProgram`](../../stdlib/core.mdk#L2775)

### `VmSession`

```
extern data VmSession
```

A compiler-owned session whose compiled inputs can share values.

[Source of `VmSession`](../../stdlib/core.mdk#L2778)

### `VmValue`

```
extern data VmValue
```

A value retained from one checked bytecode input.

[Source of `VmValue`](../../stdlib/core.mdk#L2781)

## Instances

- `Bool`: `Eq`, `Debug`, `Display`, `Hashable`, [`Bounded`](#bounded-bool), `Arbitrary`, `Generic`
- `Unit`: `Eq`, `Debug`, `Display`, `Hashable`, `Generic`
- `(a, b)`: `Eq`, `Ord`, `Debug`, `Display`, `Hashable`, [`Arbitrary`](#arbitrary-a-b)
- `(a, b, c)`: `Eq`, `Ord`, `Debug`, `Display`, `Hashable`, `Arbitrary`
- `(a, b, c, d)`: `Eq`, `Ord`, `Debug`, `Display`, `Hashable`, `Arbitrary`
- `(a, b, c, d, e)`: `Eq`, `Ord`, `Debug`, `Display`, `Hashable`, `Arbitrary`
- `__tuple2__`: [`Bimappable`](#bimappable-__tuple2__)

### `Ord (Option a)`

```
impl Ord (Option a) requires Ord a
```

Types: [`Ord`](#ord), [`Option`](#option)

`None` sorts before every `Some`; two `Some`s compare by their contents.

[Source of `Ord (Option a)`](../../stdlib/core.mdk#L320)

### `Ord (Result e a)`

```
impl Ord (Result e a) requires Ord e, Ord a
```

Types: [`Ord`](#ord), [`Result`](#result)

`Err` sorts before `Ok`; like constructors compare by their payloads.

[Source of `Ord (Result e a)`](../../stdlib/core.mdk#L327)

### `Semigroup (Option a)`

```
impl Semigroup (Option a) requires Semigroup a
```

Types: [`Semigroup`](#semigroup), [`Option`](#option)

Lifts `append` over `Some`; `None` is the identity on either side.

[Source of `Semigroup (Option a)`](../../stdlib/core.mdk#L553)

### `Bounded Bool`

```
impl Bounded Bool
```

Types: [`Bounded`](#bounded)

`False` is the smallest `Bool` and `True` the largest.

```medaka
> (minBound : Bool)
False
> (maxBound : Bool)
True
```

[Source of `Bounded Bool`](../../stdlib/core.mdk#L1164)

### `Bounded Ordering`

```
impl Bounded Ordering
```

Types: [`Bounded`](#bounded), [`Ordering`](#ordering)

`Lt` is the smallest `Ordering` and `Gt` the largest.

```medaka
> (minBound : Ordering)
Lt
> (maxBound : Ordering)
Gt
```

[Source of `Bounded Ordering`](../../stdlib/core.mdk#L1174)

### `Bimappable __tuple2__`

```
impl Bimappable __tuple2__
```

Types: [`Bimappable`](#bimappable)

Pairs map each field independently.

```medaka
> bimap (x => x + 1) (y => y * 2) (3, 4)
(4, 8)
> mapFirst (x => x + 1) (3, 4)
(4, 4)
```

[Source of `Bimappable __tuple2__`](../../stdlib/core.mdk#L1537)

### `Arbitrary (Option a)`

```
impl Arbitrary (Option a) requires Arbitrary a
```

Types: [`Arbitrary`](#arbitrary), [`Option`](#option)

Half the draws are `None`. A `Some` shrinks to `None`.

[Source of `Arbitrary (Option a)`](../../stdlib/core.mdk#L2442)

### `Arbitrary (Result e a)`

```
impl Arbitrary (Result e a) requires Arbitrary e, Arbitrary a
```

Types: [`Arbitrary`](#arbitrary), [`Result`](#result)

Half the draws are `Err`.

[Source of `Arbitrary (Result e a)`](../../stdlib/core.mdk#L2448)

### `Arbitrary (a, b)`

```
impl Arbitrary (a, b) requires Arbitrary a, Arbitrary b
```

Types: [`Arbitrary`](#arbitrary)

Components are drawn left to right. Shrinks one component at a time,
leftmost first.

[Source of `Arbitrary (a, b)`](../../stdlib/core.mdk#L2456)

