# Library Index

Each module has a page, which also shows how to import it. To find a function by the job it does, start from the guide's [table of common tasks](../guide/06-working-with-data.md#how-do-i). Every name in the library is listed below, with its type, under [its module](#names-by-module).

## Modules by purpose

### Always in scope

Every file can use these names without an import.

* [`core`](core.md): The prelude: the basic types and interfaces, and the functions that work on them.
* [`runtime`](runtime.md): The functions built into the runtime: output, input, files, text and math.

### Text

* [`string`](string.md): Operations on text: splitting, joining, searching, replacing and trimming.
* [`char`](char.md): Operations on `Char`, one Unicode codepoint.
* [`regex`](regex.md): Regular expressions, matched in linear time.
* [`parser`](parser.md): Building a parser for a text format out of smaller parsers.
* [`grapheme`](grapheme.md): Unicode extended grapheme clusters.
* [`diff`](diff.md): Differences between two sequences, and between two texts in the unified format that `diff -u` prints.

### Collections

* [`list`](list.md): Operations on lists: sorting, searching, splitting, grouping and zipping.
* [`map`](map.md): An immutable map from keys to values, ordered by key.
* [`set`](set.md): An immutable set of distinct elements, ordered by `Ord`.
* [`array`](array.md): Fixed-size arrays with constant-time indexing.
* [`vector`](vector.md): A growable, mutable array.
* [`hash_map`](hash_map.md): A mutable hash table from keys to values.
* [`hash_set`](hash_set.md): A mutable set of distinct elements, keyed by hash.
* [`deque`](deque.md): An immutable queue that adds and removes at both ends.
* [`heap`](heap.md): A persistent priority queue, smallest element first.
* [`keyed_heap`](keyed_heap.md): A persistent priority queue in which every entry has a key.
* [`non_empty`](non_empty.md): A list with at least one element.
* [`seq`](seq.md): Lazy, reusable sequences of values.
* [`graph`](graph.md): Directed graphs held in a `Map k (List k)`, each key mapped to the nodes it has an edge to.

### Files and directories

* [`fs`](fs.md): Files and directories: reading, writing, copying, listing, searching and removing them.
* [`path`](path.md): File paths as text: joining them, taking them apart and simplifying them.
* [`temp`](temp.md): Private temporary files and directories, made in a directory you choose.
* [`file`](file.md): Open files, read or written a piece at a time.
* [`file_mode`](file_mode.md): Owner-only file permissions and private file writes.
* [`io_error`](io_error.md): The error a file or network operation fails with.

### Command-line programs and processes

* [`args`](args.md): A command-line argument parser.
* [`env`](env.md): The process's environment: its variables, arguments, working directory and executable, and the machine it runs on.
* [`io`](io.md): Printing to standard error, printing values for debugging, and running a command.
* [`log`](log.md): Structured logging through a logger that the caller passes in as a value.
* [`term`](term.md): Whether input and output are connected to a terminal, how big the terminal is, and whether to use color.
* [`term.style`](term.style.md): Text with colors and attributes such as bold, for a terminal.
* [`process`](process.md): Running other programs, to their end or alongside this one.
* [`signal`](signal.md): Handling signals, such as the one Ctrl-C sends, so that a program can clean up before it ends.

### Data formats

* [`json`](json.md): Reading, building and writing JSON.
* [`json.decoder`](json.decoder.md): Composable decoders from JSON values to application types.
* [`json.encoder`](json.encoder.md): Builders that turn application values into JSON values.
* [`csv`](csv.md): Reading and writing delimiter-separated text: CSV, and TSV by choosing a tab as the delimiter.
* [`toml`](toml.md): A reader for a subset of TOML.
* [`validation`](validation.md): A result type that collects every error instead of stopping at the first.

### Numbers

* [`int`](int.md): Operations on `Int`: its text forms, exact division, and integer powers.
* [`float`](float.md): Operations on `Float`: its text forms, rounding to an integer, and the tests for NaN and infinity.
* [`math`](math.md): Floating-point math: angles, interpolation, logarithms and statistics.
* [`random`](random.md): Random values: integers and floats in a range, choices, shuffles and samples from the seeded stream, and bytes from the operating system's entropy.
* [`random.generator`](random.generator.md): Random values without effects: each call takes a generator and returns a value and the next generator.
* [`u8`](u8.md): Unsigned 8-bit integers, the `U8` type.
* [`u16`](u16.md): Unsigned 16-bit integers, the `U16` type.
* [`u32`](u32.md): Unsigned 32-bit integers, the `U32` type.
* [`u64`](u64.md): Unsigned 64-bit integers, the `U64` type.
* [`i32`](i32.md): Signed 32-bit integers, the `I32` type.
* [`i64`](i64.md): Signed 64-bit integers, the `I64` type.

### Dates and times

* [`time`](time.md): The host clock: the time now, intervals, and waiting.
* [`time.date`](time.date.md): A calendar date, with no time of day.
* [`time.time_of_day`](time.time_of_day.md): A time of day, to the millisecond, with no date.
* [`time.date_time`](time.date_time.md): A date and time in UTC, to the millisecond.
* [`time.offset`](time.offset.md): A fixed offset from UTC.
* [`time.duration`](time.duration.md): Spans of time, to the nanosecond.
* [`time.instant`](time.instant.md): Readings of the monotonic clock, for measuring how long something took.

### Concurrency

* [`async`](async.md): Cooperative concurrency: tasks that take turns on one thread.
* [`async.scope`](async.scope.md): Starting tasks that all end before the block that started them returns.
* [`async.channel`](async.channel.md): Channels between tasks: a `Channel` is a bounded first-in first-out queue that one task sends values into and another receives them from.
* [`async.task`](async.task.md): Waiting for a spawned task that may have been cancelled.
* [`async.cancel_token`](async.cancel_token.md): Cancellation for tasks: a `CancelToken` is a flag that asks operations to stop.
* [`async.deadline`](async.deadline.md): Time limits for tasks: a `Deadline` is a moment after which an operation gives up.
* [`process_async`](process_async.md): Child processes under the async scheduler: reads, writes, waits and launches that park the task until they finish, a deadline passes, or they are cancelled.
* [`stdio_async`](stdio_async.md): The program's own standard input and output as a byte channel, for the async scheduler.

### Network

* [`http`](http.md): HTTP/1.1 messages as bytes: parsing requests and responses, and building responses.
* [`net`](net.md): TCP connections and name resolution.
* [`net_async`](net_async.md): TCP under the async scheduler: the `net` operations in a form that parks the task instead of blocking, so many connections share one thread.
* [`net.ip_addr`](net.ip_addr.md): IPv4 and IPv6 addresses.
* [`net.ip_prefix`](net.ip_prefix.md): IP networks written as an address and a prefix length, `10.0.0.0/8`.
* [`net.socket_addr`](net.socket_addr.md): An IP address and a port number.

### Testing

* [`test`](test.md): Assertions for unit tests.
* [`benchmark`](benchmark.md): Measures how long a function takes to run and how much it allocates.

### Bytes, encodings and hashes

* [`bytes`](bytes.md): An immutable string of bytes.
* [`mut_bytes`](mut_bytes.md): A mutable string of bytes, fixed at its allocated length.
* [`byte_builder`](byte_builder.md): Writing binary formats: integers and bytes, in either byte order.
* [`byte_parser`](byte_parser.md): Parser combinators over `Bytes`.
* [`hex`](hex.md): Hexadecimal encoding and decoding.
* [`base64`](base64.md): Base64 encoding and decoding, per RFC 4648.
* [`base32`](base32.md): Base32 encoding and decoding, per RFC 4648.
* [`percent`](percent.md): Percent encoding for URI components.
* [`crypto.sha256`](crypto.sha256.md): SHA-256 hashing of a byte string (FIPS 180-4).
* [`crypto.sha256_fast`](crypto.sha256_fast.md): Faster SHA-256, for data that is not secret.
* [`crypto.hmac`](crypto.hmac.md): HMAC-SHA-256 (RFC 2104) over byte strings.
* [`crypto.sha1`](crypto.sha1.md): SHA-1 hashing of a byte string (FIPS 180-4 §6.1, RFC 3174).
* [`checksum.crc32`](checksum.crc32.md): The CRC-32 checksum of a byte string, the checksum of gzip, zip and PNG.
* [`checksum.crc32c`](checksum.crc32c.md): The CRC-32C checksum of a byte string, the Castagnoli variant of CRC-32.

### Support modules

These were written for the library itself and its tests. Programs rarely import one.

* [`fs_host`](fs_host.md): The file primitives under a second name, for `fs` to call.
* [`env_host`](env_host.md): The environment primitives under a second name, for `env` to call.
* [`grapheme_data`](grapheme_data.md): Unicode 17.0.0 grapheme break property tables.
* [`checksum.crc_table`](checksum.crc_table.md): Table-driven CRC-32 checksums over any reflected polynomial.
* [`test_process`](test_process.md): Assertions for a test that runs a program.

## Names by module

### [`args`](args.md)

A command-line argument parser.

- [`Arity`](args.md#arity): `data Arity = Switch | Value String | ValueList String | OneOf (List String) String | IntValue String | FloatValue String`
- [`Visibility`](args.md#visibility): `data Visibility = Public | Internal`
- [`Unknown`](args.md#unknown): `data Unknown = RejectUnknown | CollectUnknown`
- [`Trailing`](args.md#trailing): `data Trailing = TrailingReject | TrailingRaw | TrailingAfterSeparator`
- [`FlagSpec`](args.md#flagspec): `data FlagSpec = FlagSpec { names : List String, arity : Arity, summary : String, visibility : Visibility }`
- [`ArgSpec`](args.md#argspec): `data ArgSpec = ArgSpec { program : String, verb : String, flags : List FlagSpec, trailing : Trailing, unknown : Unknown, strictDash : Bool, operands : String, takesOperands : Bool }`
- [`Args`](args.md#args-1): `data Args = Args { given : List (String, Option String), positionals : List String, rest : List String, aliases : List (String, String) }`
- [`switch`](args.md#switch): `List String -> String -> FlagSpec`
- [`value`](args.md#value): `List String -> String -> String -> FlagSpec`
- [`valueList`](args.md#valuelist): `List String -> String -> String -> FlagSpec`
- [`oneOf`](args.md#oneof): `List String -> List String -> String -> FlagSpec`
- [`intValue`](args.md#intvalue): `List String -> String -> String -> FlagSpec`
- [`floatValue`](args.md#floatvalue): `List String -> String -> String -> FlagSpec`
- [`internal`](args.md#internal): `FlagSpec -> FlagSpec`
- [`spec`](args.md#spec): `String -> List FlagSpec -> ArgSpec`
- [`script`](args.md#script): `String -> List FlagSpec -> ArgSpec`
- [`withTrailing`](args.md#withtrailing): `Trailing -> ArgSpec -> ArgSpec`
- [`withUnknown`](args.md#withunknown): `Unknown -> ArgSpec -> ArgSpec`
- [`withStrictDash`](args.md#withstrictdash): `ArgSpec -> ArgSpec`
- [`withOperands`](args.md#withoperands): `String -> ArgSpec -> ArgSpec`
- [`withNoOperands`](args.md#withnooperands): `ArgSpec -> ArgSpec`
- [`canonical`](args.md#canonical): `FlagSpec -> String`
- [`rosterOf`](args.md#rosterof): `ArgSpec -> List String`
- [`commandOf`](args.md#commandof): `ArgSpec -> String`
- [`unknownFlagMessage`](args.md#unknownflagmessage): `ArgSpec -> String -> String`
- [`unexpectedOperandMessage`](args.md#unexpectedoperandmessage): `ArgSpec -> String -> String`
- [`missingValueMessage`](args.md#missingvaluemessage): `ArgSpec -> String -> String`
- [`invalidValueMessage`](args.md#invalidvaluemessage): `ArgSpec -> String -> String -> String`
- [`helpBlockOf`](args.md#helpblockof): `ArgSpec -> String`
- [`flagLabel`](args.md#flaglabel): `FlagSpec -> String`
- [`usageOf`](args.md#usageof): `ArgSpec -> String`
- [`usageExitCode`](args.md#usageexitcode): `Int`
- [`parse`](args.md#parse): `ArgSpec -> List String -> Result String Args`
- [`Outcome`](args.md#outcome): `data Outcome = Parsed Args | HelpAsked | Refused String`
- [`outcomeOf`](args.md#outcomeof): `ArgSpec -> List String -> Outcome`
- [`scriptUsageExitCode`](args.md#scriptusageexitcode): `Int`
- [`parseOrExit`](args.md#parseorexit): `ArgSpec -> <Stdout, Stderr> Args`
- [`flag`](args.md#flag): `String -> Args -> Bool`
- [`flagValue`](args.md#flagvalue): `String -> Args -> Option String`
- [`lastValue`](args.md#lastvalue): `String -> Args -> Option String`
- [`flagInt`](args.md#flagint): `String -> Args -> Option Int`
- [`flagFloat`](args.md#flagfloat): `String -> Args -> Option Float`
- [`flagValues`](args.md#flagvalues): `String -> Args -> List String`

### [`array`](array.md)

Fixed-size arrays with constant-time indexing.

- [`singleton`](array.md#singleton): `a -> Array a`
- [`make`](array.md#make): `Int -> a -> Array a`
- [`makeWith`](array.md#makewith): `Int -> (Int -> <e> a) -> <e> Array a`
- [`fromList`](array.md#fromlist): `List a -> Array a`
- [`range`](array.md#range): `Int -> Int -> Array Int`
- [`copy`](array.md#copy): `Array a -> Array a`
- [`get`](array.md#get): `Int -> Array a -> Option a`
- [`first`](array.md#first): `Array a -> Option a`
- [`last`](array.md#last): `Array a -> Option a`
- [`reverse`](array.md#reverse): `Array a -> Array a`
- [`sliceClamped`](array.md#sliceclamped): `Int -> Int -> Array a -> Array a`
- [`take`](array.md#take): `Int -> Array a -> Array a`
- [`drop`](array.md#drop): `Int -> Array a -> Array a`
- [`splitAt`](array.md#splitat): `Int -> Array a -> (Array a, Array a)`
- [`takeWhile`](array.md#takewhile): `(a -> <e> Bool) -> Array a -> <e> Array a`
- [`dropWhile`](array.md#dropwhile): `(a -> <e> Bool) -> Array a -> <e> Array a`
- [`chunks`](array.md#chunks): `Int -> Array a -> Array (Array a)`
- [`partition`](array.md#partition): `(a -> <e> Bool) -> Array a -> <e> (Array a, Array a)`
- [`concat`](array.md#concat): `Array (Array a) -> Array a`
- [`zip`](array.md#zip): `Array a -> Array b -> Array (a, b)`
- [`zipWith`](array.md#zipwith): `(a -> b -> <e> c) -> Array a -> Array b -> <e> Array c`
- [`unzip`](array.md#unzip): `Array (a, b) -> (Array a, Array b)`
- [`setInPlace`](array.md#setinplace): `Int -> a -> Array a -> Unit`
- [`swapInPlace`](array.md#swapinplace): `Int -> Int -> Array a -> Unit`
- [`fillInPlace`](array.md#fillinplace): `a -> Array a -> Unit`
- [`reverseInPlace`](array.md#reverseinplace): `Array a -> Unit`
- [`mapInPlace`](array.md#mapinplace): `(a -> <e> a) -> Array a -> <e> Unit`
- [`adjustInPlace`](array.md#adjustinplace): `(a -> <e> a) -> Int -> Array a -> <e> Unit`
- [`blitInPlace`](array.md#blitinplace): `Array a -> Int -> Array a -> Int -> Int -> Unit`
- [`sortInPlaceBy`](array.md#sortinplaceby): `(a -> a -> <e> Ordering) -> Array a -> <e> Unit`
- [`sortInPlace`](array.md#sortinplace): `Ord a => Array a -> Unit`
- [`sortBy`](array.md#sortby): `(a -> a -> <e> Ordering) -> Array a -> <e> Array a`
- [`sort`](array.md#sort): `Ord a => Array a -> Array a`
- [`sortOn`](array.md#sorton): `Ord b => (a -> <e> b) -> Array a -> <e> Array a`
- [`find`](array.md#find): `(a -> <e> Bool) -> Array a -> <e> Option a`
- [`findIndex`](array.md#findindex): `(a -> <e> Bool) -> Array a -> <e> Option Int`
- [`elemIndex`](array.md#elemindex): `Eq a => a -> Array a -> Option Int`
- [`partitionPoint`](array.md#partitionpoint): `(a -> <e> Bool) -> Array a -> <e> Int`
- [`binarySearch`](array.md#binarysearch): `Ord a => a -> Array a -> Option Int`
- [`binarySearchOn`](array.md#binarysearchon): `Ord k => (a -> <e> k) -> k -> Array a -> <e> Option Int`
- [`binarySearchBy`](array.md#binarysearchby): `(a -> a -> <e> Ordering) -> a -> Array a -> <e> Option Int`
- [`foldWithIndex`](array.md#foldwithindex): `(b -> Int -> a -> <e> b) -> b -> Array a -> <e> b`
- [`eachWithIndex`](array.md#eachwithindex): `(Int -> a -> <e> Unit) -> Array a -> <e> Unit`
- [`mapWithIndex`](array.md#mapwithindex): `(Int -> a -> <e> b) -> Array a -> <e> Array b`
- [`indexed`](array.md#indexed): `Array a -> Array (Int, a)`

### [`async`](async.md)

Cooperative concurrency: tasks that take turns on one thread.

- [`Wait`](async.md#wait): `data Wait (e : Effect)  -- abstract: the constructors are not exported`
- [`Event`](async.md#event): `data Event  -- abstract: the constructors are not exported`
- [`Async`](async.md#async-1): `data Async (e : Effect) a  -- abstract: the constructors are not exported`
- [`Task`](async.md#task): `data Task a  -- abstract: the constructors are not exported`
- [`liftIO`](async.md#liftio): `(Unit -> <e> a) -> Async e a`
- [`yield`](async.md#yield): `Async e Unit`
- [`sleep`](async.md#sleep): `Duration -> Async <Clock | e> Unit`
- [`awaitAny`](async.md#awaitany): `List (Wait e) -> Async e Unit`
- [`awaitHandOff`](async.md#awaithandoff): `(Unit -> Bool) -> List (Wait e) -> (Unit -> <e> a) -> Async e a`
- [`waitRead`](async.md#waitread): `Int -> Wait <Clock | e>`
- [`waitWrite`](async.md#waitwrite): `Int -> Wait <Clock | e>`
- [`waitFlag`](async.md#waitflag): `Ref Bool -> Wait e`
- [`waitAnyFlag`](async.md#waitanyflag): `List (Ref Bool) -> Wait e`
- [`newEvent`](async.md#newevent): `Unit -> Event`
- [`childEvent`](async.md#childevent): `Event -> Event`
- [`isEventSet`](async.md#iseventset): `Event -> Bool`
- [`setEventInPlace`](async.md#seteventinplace): `Event -> Unit`
- [`waitEvent`](async.md#waitevent): `Event -> Wait e`
- [`waitAt`](async.md#waitat): `Instant -> Wait <Clock | e>`
- [`await`](async.md#await): `Task a -> Async e a`
- [`waitTask`](async.md#waittask): `Task a -> Wait e`
- [`finished`](async.md#finished): `Task a -> Option a`
- [`wasCancelled`](async.md#wascancelled): `Task a -> Bool`
- [`concurrent`](async.md#concurrent): `List (Async e a) -> Async e (List a)`
- [`concurrentAtMost`](async.md#concurrentatmost): `Int -> List (Async e a) -> Async e (List a)`
- [`Semaphore`](async.md#semaphore): `data Semaphore  -- abstract: the constructors are not exported`
- [`newSemaphore`](async.md#newsemaphore): `Int -> Async e Semaphore`
- [`withPermit`](async.md#withpermit): `Semaphore -> Async e a -> Async e a`
- [`checkpoint`](async.md#checkpoint): `Async e a -> Async e a`
- [`attempt`](async.md#attempt): `(Unit -> <e> a) -> Async e a`
- [`until`](async.md#until): `Wait e -> Async e a -> Async e (Option a)`
- [`timeout`](async.md#timeout): `Duration -> Async <Clock | e> a -> Async <Clock | e> (Option a)`
- [`Scope`](async.md#scope): `data Scope  -- abstract: the constructors are not exported`
- [`scope`](async.md#scope-1): `(Scope -> Async e a) -> Async e a`
- [`spawnIn`](async.md#spawnin): `Scope -> Async e Unit -> Async e Unit`
- [`spawnTaskIn`](async.md#spawntaskin): `Scope -> Async e a -> Async e (Task a)`
- [`cancelScope`](async.md#cancelscope): `Scope -> Async e Unit`
- [`joinScope`](async.md#joinscope): `Scope -> Async e Unit`
- [`race`](async.md#race): `List (Async e a) -> Async e (Option a)`
- [`bracket`](async.md#bracket): `Async e r -> (r -> Async e Unit) -> (r -> Async e a) -> Async e a`
- [`finally`](async.md#finally): `Async e a -> Async e Unit -> Async e a`
- [`onCancel`](async.md#oncancel): `Async e a -> Async e Unit -> Async e a`
- [`shield`](async.md#shield): `Async e a -> Async e a`
- [`run`](async.md#run): `Async e a -> <e> a`
- [`runMain`](async.md#runmain): `Async e Unit -> <e> Unit`

### [`async.cancel_token`](async.cancel_token.md)

Cancellation for tasks: a `CancelToken` is a flag that asks operations to stop.

- [`CancelToken`](async.cancel_token.md#canceltoken): `data CancelToken  -- abstract: the constructors are not exported`
- [`new`](async.cancel_token.md#new): `Unit -> Async e CancelToken`
- [`never`](async.cancel_token.md#never): `CancelToken`
- [`child`](async.cancel_token.md#child): `CancelToken -> Async e CancelToken`
- [`cancel`](async.cancel_token.md#cancel): `CancelToken -> Async e Unit`
- [`isCancelled`](async.cancel_token.md#iscancelled): `CancelToken -> Async e Bool`
- [`isCancelledNow`](async.cancel_token.md#iscancellednow): `CancelToken -> Bool`
- [`wait`](async.cancel_token.md#wait): `CancelToken -> Wait e`

### [`async.channel`](async.channel.md)

Channels between tasks: a `Channel` is a bounded first-in first-out queue that one task sends values into and another receives them from.

- [`Channel`](async.channel.md#channel): `data Channel a  -- abstract: the constructors are not exported`
- [`ChannelClosed`](async.channel.md#channelclosed): `data ChannelClosed = ChannelClosed`
- [`new`](async.channel.md#new): `Int -> Async e (Channel a)`
- [`send`](async.channel.md#send): `Channel a -> a -> Async e (Result ChannelClosed Unit)`
- [`recv`](async.channel.md#recv): `Channel a -> Async e (Option a)`
- [`close`](async.channel.md#close): `Channel a -> Async e Unit`

### [`async.deadline`](async.deadline.md)

Time limits for tasks: a `Deadline` is a moment after which an operation gives up.

- [`Deadline`](async.deadline.md#deadline): `data Deadline  -- abstract: the constructors are not exported`
- [`after`](async.deadline.md#after): `Duration -> Async <Clock | e> Deadline`
- [`at`](async.deadline.md#at): `Instant -> Deadline`
- [`never`](async.deadline.md#never): `Deadline`
- [`wait`](async.deadline.md#wait): `Deadline -> Wait <Clock | e>`
- [`expired`](async.deadline.md#expired): `Deadline -> Async <Clock | e> Bool`
- [`expiredNow`](async.deadline.md#expirednow): `Deadline -> <Clock> Bool`
- [`remaining`](async.deadline.md#remaining): `Deadline -> <Clock> Option Duration`

### [`async.scope`](async.scope.md)

Starting tasks that all end before the block that started them returns.

- [`Scope`](async.scope.md#scope): `data Scope  -- abstract: the constructors are not exported`
- [`scope`](async.scope.md#scope-1): `(Scope -> Async e a) -> Async e a`
- [`spawn`](async.scope.md#spawn): `Scope -> Async e Unit -> Async e Unit`
- [`spawnTask`](async.scope.md#spawntask): `Scope -> Async e a -> Async e (Task a)`
- [`cancel`](async.scope.md#cancel): `Scope -> Async e Unit`
- [`join`](async.scope.md#join): `Scope -> Async e Unit`

### [`async.task`](async.task.md)

Waiting for a spawned task that may have been cancelled.

- [`join`](async.task.md#join): `Task a -> Async e (Option a)`

### [`base32`](base32.md)

Base32 encoding and decoding, per RFC 4648.

- [`encode`](base32.md#encode): `Bytes -> String`
- [`decode`](base32.md#decode): `String -> Result String Bytes`

### [`base64`](base64.md)

Base64 encoding and decoding, per RFC 4648.

- [`encode`](base64.md#encode): `Bytes -> String`
- [`encodeUrlSafe`](base64.md#encodeurlsafe): `Bytes -> String`
- [`encodeUrlSafeUnpadded`](base64.md#encodeurlsafeunpadded): `Bytes -> String`
- [`encodeString`](base64.md#encodestring): `String -> String`
- [`decode`](base64.md#decode): `String -> Result String Bytes`
- [`decodeUrlSafe`](base64.md#decodeurlsafe): `String -> Result String Bytes`
- [`decodeUrlSafeUnpadded`](base64.md#decodeurlsafeunpadded): `String -> Result String Bytes`
- [`decodeString`](base64.md#decodestring): `String -> Result String String`

### [`benchmark`](benchmark.md)

Measures how long a function takes to run and how much it allocates.

- [`Options`](benchmark.md#options): `data Options = Options { budget : Duration, samples : Int }`
- [`options`](benchmark.md#options-1): `Options`
- [`Measurement`](benchmark.md#measurement): `data Measurement = Measurement { name : String, runs : Int, nanosPerRun : Float, sampleNanos : List Float, bytesPerRun : Float }`
- [`run`](benchmark.md#run): `String -> (Unit -> <e> a) -> <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout | e> Measurement`
- [`runWith`](benchmark.md#runwith): `Options -> String -> (Unit -> <e> a) -> <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout | e> Measurement`
- [`allocated`](benchmark.md#allocated): `Int -> (Unit -> <e> a) -> <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout | e> Float`
- [`table`](benchmark.md#table): `List Measurement -> String`
- [`json`](benchmark.md#json): `Measurement -> Json`

### [`byte_builder`](byte_builder.md)

Writing binary formats: integers and bytes, in either byte order.

- [`Builder`](byte_builder.md#builder): `data Builder  -- abstract: the constructors are not exported`
- [`new`](byte_builder.md#new): `Unit -> Builder`
- [`buildArray`](byte_builder.md#buildarray): `Builder -> Array Int`
- [`buildBytes`](byte_builder.md#buildbytes): `Builder -> Bytes`
- [`emitU8`](byte_builder.md#emitu8): `U8 -> Builder -> Unit`
- [`emitBytes`](byte_builder.md#emitbytes): `Bytes -> Builder -> Unit`
- [`partsUnsafe`](byte_builder.md#partsunsafe): `Builder -> (MutBytes, Int)`
- [`emitU16BE`](byte_builder.md#emitu16be): `U16 -> Builder -> Unit`
- [`emitU24BE`](byte_builder.md#emitu24be): `Int -> Builder -> Unit`
- [`emitU32BE`](byte_builder.md#emitu32be): `U32 -> Builder -> Unit`
- [`emitU64BE`](byte_builder.md#emitu64be): `U64 -> Builder -> Unit`
- [`emitUvarint`](byte_builder.md#emituvarint): `U64 -> Builder -> Unit`
- [`emitU16LE`](byte_builder.md#emitu16le): `U16 -> Builder -> Unit`
- [`emitU24LE`](byte_builder.md#emitu24le): `Int -> Builder -> Unit`
- [`emitU32LE`](byte_builder.md#emitu32le): `U32 -> Builder -> Unit`
- [`emitU64LE`](byte_builder.md#emitu64le): `U64 -> Builder -> Unit`
- [`emitBeSint`](byte_builder.md#emitbesint): `Int -> Int -> Builder -> Unit`
- [`emitBeUint`](byte_builder.md#emitbeuint): `Int -> Int -> Builder -> Unit`
- [`emitLeSint`](byte_builder.md#emitlesint): `Int -> Int -> Builder -> Unit`
- [`emitLeUint`](byte_builder.md#emitleuint): `Int -> Int -> Builder -> Unit`

### [`byte_parser`](byte_parser.md)

Parser combinators over `Bytes`.

- [`BResult`](byte_parser.md#bresult): `data BResult a = BOk a Int | BErr String Int`
- [`ByteParserE`](byte_parser.md#byteparsere): `data ByteParserE (e : Effect) a = ByteParserE (Bytes -> Int -> Int -> <e> BResult a)`
- [`ByteParser`](byte_parser.md#byteparser): `type ByteParser a = ByteParserE <> a`
- [`runFrom`](byte_parser.md#runfrom): `ByteParserE e a -> Bytes -> Int -> Int -> <e> BResult a`
- [`onOk`](byte_parser.md#onok): `BResult a -> (a -> Int -> <e> BResult b) -> <e> BResult b`
- [`noMatch`](byte_parser.md#nomatch): `ByteParserE e a`
- [`orElse`](byte_parser.md#orelse): `ByteParserE e a -> ByteParserE e a -> ByteParserE e a`
- [`failWith`](byte_parser.md#failwith): `String -> ByteParser a`
- [`satisfy`](byte_parser.md#satisfy): `(U8 -> Bool) -> ByteParser U8`
- [`anyByte`](byte_parser.md#anybyte): `ByteParser U8`
- [`byte`](byte_parser.md#byte): `U8 -> ByteParser U8`
- [`eof`](byte_parser.md#eof): `ByteParser Unit`
- [`peek`](byte_parser.md#peek): `ByteParser U8`
- [`many`](byte_parser.md#many): `ByteParser a -> ByteParser (List a)`
- [`some`](byte_parser.md#some): `ByteParser a -> ByteParser (List a)`
- [`sepBy1`](byte_parser.md#sepby1): `ByteParser a -> ByteParser b -> ByteParser (List a)`
- [`sepBy`](byte_parser.md#sepby): `ByteParser a -> ByteParser b -> ByteParser (List a)`
- [`optional`](byte_parser.md#optional): `ByteParser a -> ByteParser (Option a)`
- [`between`](byte_parser.md#between): `ByteParser open -> ByteParser close -> ByteParser a -> ByteParser a`
- [`choice`](byte_parser.md#choice): `List (ByteParser a) -> ByteParser a`
- [`chainl1`](byte_parser.md#chainl1): `ByteParser a -> ByteParser (a -> a -> a) -> ByteParser a`
- [`takeBytes`](byte_parser.md#takebytes): `Int -> ByteParser Bytes`
- [`beUint`](byte_parser.md#beuint): `Int -> ByteParser Int`
- [`beSint`](byte_parser.md#besint): `Int -> ByteParser Int`
- [`beFloat64`](byte_parser.md#befloat64): `ByteParser Float`
- [`leUint`](byte_parser.md#leuint): `Int -> ByteParser Int`
- [`leSint`](byte_parser.md#lesint): `Int -> ByteParser Int`
- [`leFloat64`](byte_parser.md#lefloat64): `ByteParser Float`
- [`beU16`](byte_parser.md#beu16): `ByteParser U16`
- [`beU32`](byte_parser.md#beu32): `ByteParser U32`
- [`beU64`](byte_parser.md#beu64): `ByteParser U64`
- [`uvarint`](byte_parser.md#uvarint): `ByteParser U64`
- [`leU16`](byte_parser.md#leu16): `ByteParser U16`
- [`leU32`](byte_parser.md#leu32): `ByteParser U32`
- [`leU64`](byte_parser.md#leu64): `ByteParser U64`
- [`run`](byte_parser.md#run): `ByteParser a -> Bytes -> Result String a`
- [`runWithin`](byte_parser.md#runwithin): `Int -> Int -> ByteParser a -> Bytes -> Result String a`

### [`bytes`](bytes.md)

An immutable string of bytes.

- [`Bytes`](bytes.md#bytes-1): `newtype Bytes = Bytes ByteBlock`
- [`fromArray`](bytes.md#fromarray): `Array Int -> Option Bytes`
- [`fromArrayAssumeByteDomain`](bytes.md#fromarrayassumebytedomain): `Array Int -> Bytes`
- [`toArray`](bytes.md#toarray): `Bytes -> Array Int`
- [`fromU8Array`](bytes.md#fromu8array): `Array U8 -> Bytes`
- [`toU8Array`](bytes.md#tou8array): `Bytes -> Array U8`
- [`length`](bytes.md#length): `Bytes -> Int`
- [`isEmpty`](bytes.md#isempty): `Bytes -> Bool`
- [`get`](bytes.md#get): `Int -> Bytes -> Option U8`
- [`sliceClamped`](bytes.md#sliceclamped): `Int -> Int -> Bytes -> Bytes`
- [`take`](bytes.md#take): `Int -> Bytes -> Bytes`
- [`drop`](bytes.md#drop): `Int -> Bytes -> Bytes`
- [`splitAt`](bytes.md#splitat): `Int -> Bytes -> (Bytes, Bytes)`
- [`elemIndex`](bytes.md#elemindex): `U8 -> Bytes -> Option Int`
- [`elemIndexWithin`](bytes.md#elemindexwithin): `Int -> Int -> U8 -> Bytes -> Option Int`
- [`indexOfWithin`](bytes.md#indexofwithin): `Int -> Int -> Bytes -> Bytes -> Option Int`
- [`indexOf`](bytes.md#indexof): `Bytes -> Bytes -> Option Int`
- [`lastIndexOf`](bytes.md#lastindexof): `Bytes -> Bytes -> Option Int`
- [`contains`](bytes.md#contains): `Bytes -> Bytes -> Bool`
- [`startsWith`](bytes.md#startswith): `Bytes -> Bytes -> Bool`
- [`endsWith`](bytes.md#endswith): `Bytes -> Bytes -> Bool`
- [`fold`](bytes.md#fold): `(b -> U8 -> <e> b) -> b -> Bytes -> <e> b`
- [`each`](bytes.md#each): `(U8 -> <e> Unit) -> Bytes -> <e> Unit`
- [`any`](bytes.md#any): `(U8 -> <e> Bool) -> Bytes -> <e> Bool`
- [`all`](bytes.md#all): `(U8 -> <e> Bool) -> Bytes -> <e> Bool`
- [`map`](bytes.md#map): `(U8 -> <e> U8) -> Bytes -> <e> Bytes`
- [`concat`](bytes.md#concat): `List Bytes -> Bytes`
- [`split`](bytes.md#split): `Bytes -> Bytes -> List Bytes`
- [`equalsIgnoreCaseAscii`](bytes.md#equalsignorecaseascii): `Bytes -> Bytes -> Bool`
- [`encodeUtf8`](bytes.md#encodeutf8): `String -> Bytes`
- [`decodeUtf8`](bytes.md#decodeutf8): `Bytes -> Option String`
- [`decodeUtf8Lossy`](bytes.md#decodeutf8lossy): `Bytes -> String`
- [`writeStdout`](bytes.md#writestdout): `Bytes -> <Stdout> Unit`
- [`writeStderr`](bytes.md#writestderr): `Bytes -> <Stderr> Unit`
- [`fromByteBlockPrefix`](bytes.md#frombyteblockprefix): `Int -> ByteBlock -> Bytes`
- [`adoptByteBlockUnsafe`](bytes.md#adoptbyteblockunsafe): `ByteBlock -> Bytes`
- [`lendByteBlockUnsafe`](bytes.md#lendbyteblockunsafe): `Bytes -> ByteBlock`

### [`char`](char.md)

Operations on `Char`, one Unicode codepoint.

- [`code`](char.md#code): `Char -> Int`
- [`fromCode`](char.md#fromcode): `Int -> Option Char`
- [`isDigit`](char.md#isdigit): `Char -> Bool`
- [`isAlphaAscii`](char.md#isalphaascii): `Char -> Bool`
- [`isAlphaNumAscii`](char.md#isalphanumascii): `Char -> Bool`
- [`isSpace`](char.md#isspace): `Char -> Bool`
- [`isUpperAscii`](char.md#isupperascii): `Char -> Bool`
- [`isLowerAscii`](char.md#islowerascii): `Char -> Bool`
- [`isPunctAscii`](char.md#ispunctascii): `Char -> Bool`
- [`toUpperAscii`](char.md#toupperascii): `Char -> Char`
- [`toLowerAscii`](char.md#tolowerascii): `Char -> Char`
- [`toDigit`](char.md#todigit): `Char -> Option Int`
- [`fromDigit`](char.md#fromdigit): `Int -> Option Char`

### [`checksum.crc32`](checksum.crc32.md)

The CRC-32 checksum of a byte string, the checksum of gzip, zip and PNG.

- [`digest`](checksum.crc32.md#digest): `Bytes -> U32`
- [`update`](checksum.crc32.md#update): `Bytes -> U32 -> U32`

### [`checksum.crc32c`](checksum.crc32c.md)

The CRC-32C checksum of a byte string, the Castagnoli variant of CRC-32.

- [`digest`](checksum.crc32c.md#digest): `Bytes -> U32`
- [`update`](checksum.crc32c.md#update): `Bytes -> U32 -> U32`

### [`checksum.crc_table`](checksum.crc_table.md)

Table-driven CRC-32 checksums over any reflected polynomial.

- [`CrcTable`](checksum.crc_table.md#crctable): `data CrcTable  -- abstract: the constructors are not exported`
- [`fromPolynomial`](checksum.crc_table.md#frompolynomial): `U32 -> CrcTable`
- [`update`](checksum.crc_table.md#update): `CrcTable -> Bytes -> U32 -> U32`

### [`core`](core.md)

The prelude: the basic types and interfaces, and the functions that work on them.

- [`Ordering`](core.md#ordering): `data Ordering = Lt | Eq | Gt`
- [`Option`](core.md#option): `data Option a = Some a | None`
- [`Result`](core.md#result): `data Result e a = Ok a | Err e`
- [`Socket`](core.md#socket): `extern data Socket (h : Authority Net)`
- [`ListenSocket`](core.md#listensocket): `extern data ListenSocket (a : Authority Net)`
- [`Eq`](core.md#eq): `interface Eq a`
  - [`eq`](core.md#eq): `Eq a => a -> a -> Bool`
- [`neq`](core.md#neq): `Eq a => a -> a -> Bool`
- [`Semigroup`](core.md#semigroup): `interface Semigroup a`
  - [`append`](core.md#semigroup): `Semigroup a => a -> a -> a`
- [`Monoid`](core.md#monoid): `interface Monoid a`
  - [`empty`](core.md#monoid): `Monoid a => a`
- [`Ord`](core.md#ord): `interface Ord a`
  - [`compare`](core.md#ord): `Ord a => a -> a -> Ordering`
  - [`lt`](core.md#ord): `Ord a => a -> a -> Bool`
  - [`gt`](core.md#ord): `Ord a => a -> a -> Bool`
  - [`lte`](core.md#ord): `Ord a => a -> a -> Bool`
  - [`gte`](core.md#ord): `Ord a => a -> a -> Bool`
  - [`min`](core.md#ord): `Ord a => a -> a -> a`
  - [`max`](core.md#ord): `Ord a => a -> a -> a`
- [`clamp`](core.md#clamp): `Ord a => a -> a -> a -> a`
- [`Debug`](core.md#debug): `interface Debug a`
  - [`debug`](core.md#debug): `Debug a => a -> String`
- [`Display`](core.md#display): `interface Display a`
  - [`display`](core.md#display): `Display a => a -> String`
- [`derivedDisplayWrap`](core.md#deriveddisplaywrap): `String -> String`
- [`derivedDebugWrap`](core.md#deriveddebugwrap): `String -> String`
- [`Hashable`](core.md#hashable): `interface Hashable a`
  - [`hash`](core.md#hashable): `Hashable a => a -> Int`
- [`derivedHashStep`](core.md#derivedhashstep): `Int -> Int -> Int`
- [`println`](core.md#println): `Display a => a -> <Stdout> Unit`
- [`print`](core.md#print): `Display a => a -> <Stdout> Unit`
- [`Num`](core.md#num): `interface Num a`
  - [`add`](core.md#num): `Num a => a -> a -> a`
  - [`sub`](core.md#num): `Num a => a -> a -> a`
  - [`mul`](core.md#num): `Num a => a -> a -> a`
  - [`div`](core.md#num): `Num a => a -> a -> a`
  - [`negate`](core.md#num): `Num a => a -> a`
  - [`abs`](core.md#num): `Num a => a -> a`
  - [`signum`](core.md#num): `Num a => a -> a`
  - [`fromInt`](core.md#num): `Num a => Int -> a`
  - [`rem`](core.md#num): `Num a => a -> a -> a`
- [`isEven`](core.md#iseven): `Int -> Bool`
- [`isOdd`](core.md#isodd): `Int -> Bool`
- [`checkedAdd`](core.md#checkedadd): `Int -> Int -> Option Int`
- [`checkedSub`](core.md#checkedsub): `Int -> Int -> Option Int`
- [`checkedMul`](core.md#checkedmul): `Int -> Int -> Option Int`
- [`Bounded`](core.md#bounded): `interface Bounded a`
  - [`minBound`](core.md#bounded): `Bounded a => a`
  - [`maxBound`](core.md#bounded): `Bounded a => a`
- [`Mappable`](core.md#mappable): `interface Mappable f`
  - [`map`](core.md#mappable): `Mappable f => (a -> <e> b) -> f a -> <e> f b`
- [`mapConst`](core.md#mapconst): `Mappable f => b -> f a -> f b`
- [`Applicative`](core.md#applicative): `interface Applicative f`
  - [`pure`](core.md#applicative): `Applicative f => a -> f a`
  - [`ap`](core.md#applicative): `Applicative f => f (a -> b) -> f a -> f b`
- [`map2`](core.md#map2): `Applicative f => (a -> b -> c) -> f a -> f b -> f c`
- [`map3`](core.md#map3): `Applicative f => (a -> b -> c -> d) -> f a -> f b -> f c -> f d`
- [`Thenable`](core.md#thenable): `interface Thenable m`
  - [`andThen`](core.md#thenable): `Thenable m => m a -> (a -> <e> m b) -> <e> m b`
- [`flatMap`](core.md#flatmap): `Thenable m => (a -> <e> m b) -> m a -> <e> m b`
- [`flat`](core.md#flat): `Thenable m => m (m a) -> m a`
- [`when`](core.md#when): `Thenable m => Bool -> m Unit -> m Unit`
- [`unless`](core.md#unless): `Thenable m => Bool -> m Unit -> m Unit`
- [`DeferredMappable`](core.md#deferredmappable): `interface DeferredMappable (f : Effect -> Type -> Type)`
  - [`deferMap`](core.md#deferredmappable): `DeferredMappable f => (a -> <e> b) -> f e a -> f e b`
- [`DeferredApplicative`](core.md#deferredapplicative): `interface DeferredApplicative (f : Effect -> Type -> Type)`
  - [`deferPure`](core.md#deferredapplicative): `DeferredApplicative f => a -> f e a`
  - [`deferAp`](core.md#deferredapplicative): `DeferredApplicative f => f e (a -> b) -> f e a -> f e b`
- [`DeferredThenable`](core.md#deferredthenable): `interface DeferredThenable (f : Effect -> Type -> Type)`
  - [`deferThen`](core.md#deferredthenable): `DeferredThenable f => f e a -> (a -> <e> f e b) -> f e b`
- [`deferFlatMap`](core.md#deferflatmap): `DeferredThenable m => (a -> <e> m e b) -> m e a -> m e b`
- [`deferWhen`](core.md#deferwhen): `DeferredApplicative m => Bool -> m e Unit -> m e Unit`
- [`deferUnless`](core.md#deferunless): `DeferredApplicative m => Bool -> m e Unit -> m e Unit`
- [`foldThen`](core.md#foldthen): `Thenable m => (b -> a -> <e> m b) -> b -> List a -> <e> m b`
- [`repeatThen`](core.md#repeatthen): `Thenable m => Int -> m a -> m (List a)`
- [`filterThen`](core.md#filterthen): `Thenable m => (a -> <e> m Bool) -> List a -> <e> m (List a)`
- [`forEach`](core.md#foreach): `Thenable m => (a -> <e> m Unit) -> List a -> <e> m Unit`
- [`each`](core.md#each): `Foldable t => (a -> <e> Unit) -> t a -> <e> Unit`
- [`runEach`](core.md#runeach): `Thenable m => List (m a) -> m Unit`
- [`Alternative`](core.md#alternative): `interface Alternative f`
  - [`noMatch`](core.md#alternative): `Alternative f => f a`
  - [`orElse`](core.md#alternative): `Alternative f => f a -> f a -> f a`
  - [`orElseWith`](core.md#alternative): `Alternative f => f a -> (Unit -> <e> f a) -> <e> f a`
- [`guard`](core.md#guard): `Alternative f => Bool -> f Unit`
- [`Bimappable`](core.md#bimappable): `interface Bimappable p`
  - [`bimap`](core.md#bimappable): `Bimappable p => (a -> <e> c) -> (b -> <e> d) -> p a b -> <e> p c d`
  - [`mapFirst`](core.md#bimappable): `Bimappable p => (a -> <e> c) -> p a b -> <e> p c b`
  - [`mapSecond`](core.md#bimappable): `Bimappable p => (b -> <e> d) -> p a b -> <e> p a d`
- [`ControlFlow`](core.md#controlflow): `data ControlFlow b = Continue b | Break b`
- [`Foldable`](core.md#foldable): `interface Foldable t`
  - [`fold`](core.md#foldable): `Foldable t => (b -> a -> <e> b) -> b -> t a -> <e> b`
  - [`foldRight`](core.md#foldable): `Foldable t => (a -> b -> <e> b) -> b -> t a -> <e> b`
  - [`foldMap`](core.md#foldable): `(Foldable t, Monoid m) => (a -> <e> m) -> t a -> <e> m`
  - [`foldUntil`](core.md#foldable): `Foldable t => (b -> a -> <e> ControlFlow b) -> b -> t a -> <e> b`
  - [`toList`](core.md#foldable): `Foldable t => t a -> List a`
  - [`isEmpty`](core.md#foldable): `Foldable t => t a -> Bool`
  - [`length`](core.md#foldable): `Foldable t => t a -> Int`
- [`Filterable`](core.md#filterable): `interface Filterable f`
  - [`filterMap`](core.md#filterable): `Filterable f => (a -> <e> Option b) -> f a -> <e> f b`
  - [`filter`](core.md#filterable): `Filterable f => (a -> <e> Bool) -> f a -> <e> f a`
- [`FromEntries`](core.md#fromentries): `interface FromEntries c e`
  - [`fromEntries`](core.md#fromentries): `FromEntries c e => List e -> c`
- [`Index`](core.md#index): `interface Index c k v`
  - [`index`](core.md#index): `Index c k v => c -> k -> v`
- [`IndexMut`](core.md#indexmut): `interface IndexMut c k v`
  - [`setIndex`](core.md#indexmut): `IndexMut c k v => c -> k -> v -> c`
- [`Slice`](core.md#slice): `interface Slice c`
  - [`slice`](core.md#slice): `Slice c => c -> Int -> Int -> c`
- [`sliceInclusiveEnd`](core.md#sliceinclusiveend): `Int -> Int`
- [`Traversable`](core.md#traversable): `interface Traversable t`
  - [`traverse`](core.md#traversable): `(Traversable t, Thenable m) => (a -> <e> m b) -> t a -> <e> m (t b)`
  - [`sequence`](core.md#traversable): `(Traversable t, Thenable m) => t (m a) -> m (t a)`
- [`any`](core.md#any): `Foldable t => (a -> <e> Bool) -> t a -> <e> Bool`
- [`all`](core.md#all): `Foldable t => (a -> <e> Bool) -> t a -> <e> Bool`
- [`find`](core.md#find): `Foldable t => (a -> <e> Bool) -> t a -> <e> Option a`
- [`count`](core.md#count): `Foldable t => (a -> <e> Bool) -> t a -> <e> Int`
- [`sum`](core.md#sum): `(Foldable t, Num a) => t a -> a`
- [`product`](core.md#product): `(Foldable t, Num a) => t a -> a`
- [`elem`](core.md#elem): `(Foldable t, Eq a) => a -> t a -> Bool`
- [`notElem`](core.md#notelem): `(Foldable t, Eq a) => a -> t a -> Bool`
- [`maximum`](core.md#maximum): `(Foldable t, Ord a) => t a -> Option a`
- [`minimum`](core.md#minimum): `(Foldable t, Ord a) => t a -> Option a`
- [`otherwise`](core.md#otherwise): `Bool`
- [`not`](core.md#not): `Bool -> Bool`
- [`and`](core.md#and): `Bool -> Bool -> Bool`
- [`or`](core.md#or): `Bool -> Bool -> Bool`
- [`xor`](core.md#xor): `Bool -> Bool -> Bool`
- [`isSome`](core.md#issome): `Option a -> Bool`
- [`isNone`](core.md#isnone): `Option a -> Bool`
- [`optionOr`](core.md#optionor): `a -> Option a -> a`
- [`optionOrElse`](core.md#optionorelse): `(Unit -> <e> a) -> Option a -> <e> a`
- [`optionOrPanic`](core.md#optionorpanic): `String -> Option a -> a`
- [`option`](core.md#option-1): `b -> (a -> <e> b) -> Option a -> <e> b`
- [`okOr`](core.md#okor): `e -> Option a -> Result e a`
- [`toOption`](core.md#tooption): `Result e a -> Option a`
- [`isOk`](core.md#isok): `Result e a -> Bool`
- [`isErr`](core.md#iserr): `Result e a -> Bool`
- [`resultOr`](core.md#resultor): `a -> Result e a -> a`
- [`resultOrElse`](core.md#resultorelse): `(err -> <e> a) -> Result err a -> <e> a`
- [`resultOrPanic`](core.md#resultorpanic): `Display e => String -> Result e a -> a`
- [`bestEffort`](core.md#besteffort): `String -> Result e a -> Unit`
- [`result`](core.md#result-1): `(e -> <eff> c) -> (a -> <eff> c) -> Result e a -> <eff> c`
- [`mapErr`](core.md#maperr): `(e -> <x> f) -> Result e a -> <x> Result f a`
- [`identity`](core.md#identity): `a -> a`
- [`fst`](core.md#fst): `(a, b) -> a`
- [`snd`](core.md#snd): `(a, b) -> b`
- [`const`](core.md#const): `a -> b -> a`
- [`flip`](core.md#flip): `(a -> b -> <e> c) -> b -> a -> <e> c`
- [`on`](core.md#on): `(b -> b -> <e> c) -> (a -> b) -> a -> a -> <e> c`
- [`curry`](core.md#curry): `((a, b) -> <e> c) -> a -> b -> <e> c`
- [`uncurry`](core.md#uncurry): `(a -> b -> <e> c) -> (a, b) -> <e> c`
- [`discard`](core.md#discard): `Mappable f => f a -> f Unit`
- [`compose`](core.md#compose): `(b -> <e> c) -> (a -> <e> b) -> a -> <e> c`
- [`pipe`](core.md#pipe): `(a -> <e> b) -> (b -> <e> c) -> a -> <e> c`
- [`apply`](core.md#apply): `(a -> <e> b) -> a -> <e> b`
- [`Arbitrary`](core.md#arbitrary): `interface Arbitrary a`
  - [`arbitrary`](core.md#arbitrary): `Arbitrary a => Unit -> <Rand> a`
  - [`shrink`](core.md#arbitrary): `Arbitrary a => a -> List a`
- [`arbitraryString`](core.md#arbitrarystring): `Unit -> <Rand> String`
- [`arbitraryList`](core.md#arbitrarylist): `(Unit -> <Rand> a) -> Int -> <Rand> List a`
- [`Rep`](core.md#rep): `data Rep = RCon String (List Rep) | RRecord String (List RField) | RInt Int | RFloat Float | RString String | RBool Bool | RChar Char | RUnit`
- [`RField`](core.md#rfield): `data RField = RField { fieldName : String, fieldRep : Rep }`
- [`Generic`](core.md#generic): `interface Generic a`
  - [`toRep`](core.md#generic): `Generic a => a -> Rep`
  - [`fromRep`](core.md#generic): `Generic a => Rep -> a`
- [`Process`](core.md#process): `extern data Process (p : Authority Exec)`
- [`LaunchTicket`](core.md#launchticket): `extern data LaunchTicket (p : Authority Exec)`
- [`FileReadJob`](core.md#filereadjob): `extern data FileReadJob (p : Authority FileRead) a`
- [`VmProgram`](core.md#vmprogram): `extern data VmProgram`
- [`VmSession`](core.md#vmsession): `extern data VmSession`
- [`VmValue`](core.md#vmvalue): `extern data VmValue`

### [`crypto.hmac`](crypto.hmac.md)

HMAC-SHA-256 (RFC 2104) over byte strings.

- [`ctEq`](crypto.hmac.md#cteq): `Bytes -> Bytes -> Bool`
- [`sha256`](crypto.hmac.md#sha256): `Bytes -> Bytes -> Bytes`
- [`HmacSha256Key`](crypto.hmac.md#hmacsha256key): `data HmacSha256Key  -- abstract: the constructors are not exported`
- [`sha256Key`](crypto.hmac.md#sha256key): `Bytes -> HmacSha256Key`
- [`sha256WithKey`](crypto.hmac.md#sha256withkey): `HmacSha256Key -> Bytes -> Bytes`

### [`crypto.sha1`](crypto.sha1.md)

SHA-1 hashing of a byte string (FIPS 180-4 §6.1, RFC 3174).

- [`digest`](crypto.sha1.md#digest): `Bytes -> Bytes`

### [`crypto.sha256`](crypto.sha256.md)

SHA-256 hashing of a byte string (FIPS 180-4).

- [`resumeFrom`](crypto.sha256.md#resumefrom): `(U32, U32, U32, U32, U32, U32, U32, U32) -> Int -> Bytes -> Bytes`
- [`foldKeyBlock`](crypto.sha256.md#foldkeyblock): `Bytes -> (U32, U32, U32, U32, U32, U32, U32, U32)`
- [`digest`](crypto.sha256.md#digest): `Bytes -> Bytes`

### [`crypto.sha256_fast`](crypto.sha256_fast.md)

Faster SHA-256, for data that is not secret.

- [`digest`](crypto.sha256_fast.md#digest): `Bytes -> Bytes`

### [`csv`](csv.md)

Reading and writing delimiter-separated text: CSV, and TSV by choosing a tab as the delimiter.

- [`parse`](csv.md#parse): `String -> Result String (List (List String))`
- [`parseWith`](csv.md#parsewith): `Char -> String -> Result String (List (List String))`
- [`parseWithLines`](csv.md#parsewithlines): `Char -> String -> Result String (List (Int, List String))`
- [`render`](csv.md#render): `List (List String) -> String`
- [`renderWith`](csv.md#renderwith): `Char -> List (List String) -> String`

### [`deque`](deque.md)

An immutable queue that adds and removes at both ends.

- [`Deque`](deque.md#deque-1): `data Deque a  -- abstract: the constructors are not exported`
- [`fromList`](deque.md#fromlist): `List a -> Deque a`
- [`pushBack`](deque.md#pushback): `a -> Deque a -> Deque a`
- [`pushFront`](deque.md#pushfront): `a -> Deque a -> Deque a`
- [`popFront`](deque.md#popfront): `Deque a -> Option (a, Deque a)`
- [`popBack`](deque.md#popback): `Deque a -> Option (a, Deque a)`
- [`peekFront`](deque.md#peekfront): `Deque a -> Option a`
- [`peekBack`](deque.md#peekback): `Deque a -> Option a`
- [`size`](deque.md#size): `Deque a -> Int`

### [`diff`](diff.md)

Differences between two sequences, and between two texts in the unified format that `diff -u` prints.

- [`Edit`](diff.md#edit): `data Edit a = Keep a | Insert a | Delete a`
- [`editScript`](diff.md#editscript): `Eq a => List a -> List a -> List (Edit a)`
- [`unified`](diff.md#unified): `Int -> (String, String) -> (String, String) -> String`

### [`env`](env.md)

The process's environment: its variables, arguments, working directory and executable, and the machine it runs on.

- [`get`](env.md#get): `(name : String) -> <Env name> Option String`
- [`getOr`](env.md#getor): `(name : String) -> String -> <Env name> String`
- [`vars`](env.md#vars): `Unit -> <Env> List (String, String)`
- [`override`](env.md#override): `List (String, String) -> List (String, String) -> List (String, String)`
- [`homeDir`](env.md#homedir): `Unit -> <Env "HOME"> Option String`
- [`tempDir`](env.md#tempdir): `Unit -> <Env "TMPDIR"> String`
- [`args`](env.md#args): `Unit -> List String`
- [`currentDir`](env.md#currentdir): `Unit -> <Env> Result IoError String`
- [`executablePath`](env.md#executablepath): `Unit -> <Env> String`
- [`pid`](env.md#pid): `Unit -> <Env> Int`
- [`Os`](env.md#os): `data Os = Linux | MacOs | OtherOs String`
- [`Arch`](env.md#arch): `data Arch = X86_64 | Arm64 | OtherArch String`
- [`os`](env.md#os-1): `Os`
- [`arch`](env.md#arch-1): `Arch`
- [`hostName`](env.md#hostname): `Unit -> <Env> String`
- [`cpuCount`](env.md#cpucount): `Unit -> <Env> Int`

### [`env_host`](env_host.md)

The environment primitives under a second name, for `env` to call.

- [`argsRaw`](env_host.md#argsraw): `Unit -> List String`
- [`currentDirRaw`](env_host.md#currentdirraw): `Unit -> <Env> Result String String`
- [`executablePathRaw`](env_host.md#executablepathraw): `Unit -> <Env> String`

### [`file`](file.md)

Open files, read or written a piece at a time.

- [`Reader`](file.md#reader): `data Reader (path : Authority FileRead)  -- abstract: the constructors are not exported`
- [`Writer`](file.md#writer): `data Writer (path : Authority FileWrite)  -- abstract: the constructors are not exported`
- [`openReader`](file.md#openreader): `(path : String) -> <FileRead path> Result IoError (Reader path)`
- [`openWriter`](file.md#openwriter): `(path : String) -> <FileWrite path> Result IoError (Writer path)`
- [`openAppender`](file.md#openappender): `(path : String) -> <FileWrite path> Result IoError (Writer path)`
- [`read`](file.md#read): `Reader p -> Int -> <FileRead p> Result IoError Bytes`
- [`readUntil`](file.md#readuntil): `Reader p -> U8 -> <FileRead p> Result IoError (Option Bytes)`
- [`readLine`](file.md#readline): `Reader p -> <FileRead p> Result IoError (Option String)`
- [`foldLines`](file.md#foldlines): `Reader p -> (a -> String -> <FileRead p | e> Result IoError a) -> a -> <FileRead p | e> Result IoError a`
- [`write`](file.md#write): `Writer p -> Bytes -> <FileWrite p> Result IoError Unit`
- [`flush`](file.md#flush): `Writer p -> <FileWrite p> Result IoError Unit`
- [`seekReader`](file.md#seekreader): `Reader p -> Int -> <FileRead p> Result IoError Unit`
- [`seekWriter`](file.md#seekwriter): `Writer p -> Int -> <FileWrite p> Result IoError Unit`
- [`closeReader`](file.md#closereader): `Reader p -> <FileRead p> Result IoError Unit`
- [`closeWriter`](file.md#closewriter): `Writer p -> <FileWrite p> Result IoError Unit`
- [`withReader`](file.md#withreader): `(path : String) -> (Reader path -> <FileRead path | e> Result IoError a) -> <FileRead path | e> Result IoError a`
- [`withWriter`](file.md#withwriter): `(path : String) -> (Writer path -> <FileWrite path | e> Result IoError a) -> <FileWrite path | e> Result IoError a`
- [`withAppender`](file.md#withappender): `(path : String) -> (Writer path -> <FileWrite path | e> Result IoError a) -> <FileWrite path | e> Result IoError a`
- [`sameContent`](file.md#samecontent): `(a : String) -> (b : String) -> <FileRead a, FileRead b> Result IoError Bool`

### [`file_mode`](file_mode.md)

Owner-only file permissions and private file writes.

- [`ownerOnlyMode`](file_mode.md#owneronlymode): `Int`
- [`isPrivateMode`](file_mode.md#isprivatemode): `Int -> Bool`
- [`writeFilePrivate`](file_mode.md#writefileprivate): `(path : String) -> String -> <FileWrite path> Result IoError Unit`

### [`float`](float.md)

Operations on `Float`: its text forms, rounding to an integer, and the tests for NaN and infinity.

- [`toString`](float.md#tostring): `Float -> String`
- [`parse`](float.md#parse): `String -> Option Float`
- [`toFixed`](float.md#tofixed): `Int -> Float -> String`
- [`toSignificant`](float.md#tosignificant): `Int -> Float -> String`
- [`truncInt`](float.md#truncint): `Float -> Int`
- [`roundInt`](float.md#roundint): `Float -> Int`
- [`floorInt`](float.md#floorint): `Float -> Int`
- [`ceilInt`](float.md#ceilint): `Float -> Int`
- [`isNaN`](float.md#isnan): `Float -> Bool`
- [`isInfinite`](float.md#isinfinite): `Float -> Bool`
- [`isFinite`](float.md#isfinite): `Float -> Bool`

### [`fs`](fs.md)

Files and directories: reading, writing, copying, listing, searching and removing them.

- [`readFile`](fs.md#readfile): `(path : String) -> <FileRead path> Result IoError String`
- [`readFileBytes`](fs.md#readfilebytes): `(path : String) -> <FileRead path> Result IoError Bytes`
- [`readLines`](fs.md#readlines): `(path : String) -> <FileRead path> Result IoError (List String)`
- [`writeFilePrivate`](fs.md#writefileprivate): `(path : String) -> String -> <FileWrite path> Result IoError Unit`
- [`writeFile`](fs.md#writefile): `(path : String) -> String -> <FileWrite path> Result IoError Unit`
- [`writeFileBytes`](fs.md#writefilebytes): `(path : String) -> Bytes -> <FileWrite path> Result IoError Unit`
- [`appendFile`](fs.md#appendfile): `(path : String) -> String -> <FileWrite path> Result IoError Unit`
- [`listDir`](fs.md#listdir): `(path : String) -> <FileRead path> Result IoError (List String)`
- [`makeDir`](fs.md#makedir): `(path : String) -> <FileWrite path> Result IoError Unit`
- [`removeFile`](fs.md#removefile): `(path : String) -> <FileWrite path> Result IoError Unit`
- [`removeDir`](fs.md#removedir): `(path : String) -> <FileWrite path> Result IoError Unit`
- [`rename`](fs.md#rename): `(src : String) -> (dst : String) -> <FileWrite src, FileWrite dst> Result IoError Unit`
- [`renameLink`](fs.md#renamelink): `(src : String) -> (dst : String) -> <FileWrite src, FileWrite dst, FileLink> Result IoError Unit`
- [`canonicalizePath`](fs.md#canonicalizepath): `(path : String) -> <FileRead path> Result IoError String`
- [`readLink`](fs.md#readlink): `(path : String) -> <FileRead path> Result IoError String`
- [`createSymlink`](fs.md#createsymlink): `(target : String) -> (path : String) -> <FileWrite path, FileLink> Result IoError Unit`
- [`fileMode`](fs.md#filemode): `(path : String) -> <FileRead path> Result IoError Int`
- [`setFileMode`](fs.md#setfilemode): `(path : String) -> Int -> <FileWrite path> Result IoError Unit`
- [`setModifiedTime`](fs.md#setmodifiedtime): `(path : String) -> Float -> <FileWrite path> Result IoError Unit`
- [`fsync`](fs.md#fsync): `(path : String) -> <FileWrite path> Result IoError Unit`
- [`FileStat`](fs.md#filestat): `data FileStat = FileStat { size : Int, isDir : Bool, isFile : Bool, mtime : Float }`
- [`stat`](fs.md#stat): `(path : String) -> <FileRead path> Result IoError FileStat`
- [`isDir`](fs.md#isdir): `(path : String) -> <FileRead path> Result IoError Bool`
- [`isFile`](fs.md#isfile): `(path : String) -> <FileRead path> Result IoError Bool`
- [`fileSize`](fs.md#filesize): `(path : String) -> <FileRead path> Result IoError Int`
- [`FileKind`](fs.md#filekind): `data FileKind = RegularFile | Directory | SymbolicLink | SpecialFile`
- [`entryKind`](fs.md#entrykind): `(path : String) -> <FileRead path> Result IoError FileKind`
- [`findProgram`](fs.md#findprogram): `String -> <Env, FileRead> Option String`
- [`createNew`](fs.md#createnew): `(path : String) -> <FileWrite path> Result IoError Bool`
- [`copyFile`](fs.md#copyfile): `(src : String) -> (dst : String) -> <FileRead src, FileWrite dst> Result IoError Unit`
- [`editFile`](fs.md#editfile): `(path : String) -> (String -> <e> Result String String) -> <FileRead path, FileWrite path | e> Result IoError Unit`
- [`editFiles`](fs.md#editfiles): `List (String, String -> <e> Result String String) -> <FileRead, FileWrite | e> Result IoError Unit`
- [`copyTree`](fs.md#copytree): `String -> String -> <FileRead, FileWrite> Result IoError Unit`
- [`errCode`](fs.md#errcode): `String -> String`
- [`replaceDurably`](fs.md#replacedurably): `String -> String -> String -> <FileRead, FileWrite> Result IoError Unit`
- [`replaceDurablyBytes`](fs.md#replacedurablybytes): `String -> String -> Bytes -> <FileRead, FileWrite> Result IoError Unit`
- [`makeDirAll`](fs.md#makedirall): `String -> <FileRead, FileWrite> Result IoError Unit`
- [`makeDirAllDurably`](fs.md#makediralldurably): `String -> <FileRead, FileWrite> Result IoError Unit`
- [`walkDir`](fs.md#walkdir): `(root : String @FileRead*) -> <FileRead root> Result IoError (List (String @root))`
- [`walkFiles`](fs.md#walkfiles): `(root : String @FileRead*) -> <FileRead root> Result IoError (List (String @root))`
- [`walkFilesSkipping`](fs.md#walkfilesskipping): `(String -> <e> Bool) -> (root : String @FileRead*) -> <FileRead root | e> Result IoError (List (String @root))`
- [`walkFilesLenient`](fs.md#walkfileslenient): `(root : String @FileRead*) -> <FileRead root> (List (String @root), List IoError)`
- [`walkFilesLenientSkipping`](fs.md#walkfileslenientskipping): `(String -> <e> Bool) -> (root : String @FileRead*) -> <FileRead root | e> (List (String @root), List IoError)`
- [`walkTree`](fs.md#walktree): `(String -> <e> Bool) -> (root : String @FileRead*) -> <FileRead root | e> (List (String @root, FileKind), List IoError)`
- [`removeTree`](fs.md#removetree): `String -> <FileRead, FileWrite> Result IoError Unit`
- [`withTempDir`](fs.md#withtempdir): `String -> (String -> <e> a) -> <FileRead, FileWrite | e> Result IoError a`
- [`glob`](fs.md#glob): `String -> <FileRead> Result IoError (List String)`
- [`fixtureFiles`](fs.md#fixturefiles): `String -> <FileRead> Result String (List String)`
- [`fixtureFilesIn`](fs.md#fixturefilesin): `String -> <FileRead> Result String (List String)`
- [`fixtureDirs`](fs.md#fixturedirs): `String -> <FileRead> Result String (List String)`
- [`expectUnitCount`](fs.md#expectunitcount): `Int -> List a -> Result String Unit`

### [`fs_host`](fs_host.md)

The file primitives under a second name, for `fs` to call.

- [`readFileRaw`](fs_host.md#readfileraw): `(path : String) -> <FileRead path> Result String String`
- [`readFileBytesRaw`](fs_host.md#readfilebytesraw): `(path : String) -> <FileRead path> Result String (Array Int)`
- [`writeFileRaw`](fs_host.md#writefileraw): `(path : String) -> String -> <FileWrite path> Result String Unit`
- [`writeFileBytesRaw`](fs_host.md#writefilebytesraw): `(path : String) -> Array Int -> <FileWrite path> Result String Unit`
- [`appendFileRaw`](fs_host.md#appendfileraw): `(path : String) -> String -> <FileWrite path> Result String Unit`
- [`listDirRaw`](fs_host.md#listdirraw): `(path : String) -> <FileRead path> Result String (List String)`
- [`makeDirRaw`](fs_host.md#makedirraw): `(path : String) -> <FileWrite path> Result String Unit`
- [`removeFileRaw`](fs_host.md#removefileraw): `(path : String) -> <FileWrite path> Result String Unit`
- [`removeDirRaw`](fs_host.md#removedirraw): `(path : String) -> <FileWrite path> Result String Unit`
- [`renameRaw`](fs_host.md#renameraw): `(src : String) -> (dst : String) -> <FileWrite src, FileWrite dst> Result String Unit`
- [`renameLinkRaw`](fs_host.md#renamelinkraw): `(src : String) -> (dst : String) -> <FileWrite src, FileWrite dst, FileLink> Result String Unit`
- [`canonicalizePathRaw`](fs_host.md#canonicalizepathraw): `(path : String) -> <FileRead path> Result String String`
- [`readLinkRaw`](fs_host.md#readlinkraw): `(path : String) -> <FileRead path> Result String String`
- [`createSymlinkRaw`](fs_host.md#createsymlinkraw): `(target : String) -> (path : String) -> <FileWrite path, FileLink> Result String Unit`
- [`fileModeRaw`](fs_host.md#filemoderaw): `(path : String) -> <FileRead path> Result String Int`
- [`setFileModeRaw`](fs_host.md#setfilemoderaw): `(path : String) -> Int -> <FileWrite path> Result String Unit`
- [`setModifiedTimeRaw`](fs_host.md#setmodifiedtimeraw): `(path : String) -> Float -> <FileWrite path> Result String Unit`
- [`fsyncRaw`](fs_host.md#fsyncraw): `(path : String) -> <FileWrite path> Result String Unit`

### [`graph`](graph.md)

Directed graphs held in a `Map k (List k)`, each key mapped to the nodes it has an edge to.

- [`reachable`](graph.md#reachable): `Ord k => List k -> Map k (List k) -> Set k`
- [`stronglyConnected`](graph.md#stronglyconnected): `Ord k => Map k (List k) -> List (List k)`
- [`topologicalSort`](graph.md#topologicalsort): `Ord k => Map k (List k) -> Result (List k) (List k)`
- [`transpose`](graph.md#transpose): `Ord k => Map k (List k) -> Map k (List k)`

### [`grapheme`](grapheme.md)

Unicode extended grapheme clusters.

- [`length`](grapheme.md#length): `String -> Int`
- [`width`](grapheme.md#width): `String -> Int`
- [`padLeft`](grapheme.md#padleft): `Int -> Char -> String -> String`
- [`padRight`](grapheme.md#padright): `Int -> Char -> String -> String`
- [`boundaries`](grapheme.md#boundaries): `String -> List Int`
- [`fold`](grapheme.md#fold): `(a -> String -> <e> a) -> a -> String -> <e> a`
- [`split`](grapheme.md#split): `String -> List String`
- [`toSeq`](grapheme.md#toseq): `String -> Seq.Seq String`

### [`grapheme_data`](grapheme_data.md)

Unicode 17.0.0 grapheme break property tables.

- [`properties`](grapheme_data.md#properties): `Int -> Int`
- [`graphemeProperty`](grapheme_data.md#graphemeproperty): `Int -> Int`
- [`extendedPictographic`](grapheme_data.md#extendedpictographic): `Int -> Bool`
- [`conjunctProperty`](grapheme_data.md#conjunctproperty): `Int -> Int`
- [`eastAsianWide`](grapheme_data.md#eastasianwide): `Int -> Bool`

### [`hash_map`](hash_map.md)

A mutable hash table from keys to values.

- [`HashMap`](hash_map.md#hashmap): `data HashMap k v  -- abstract: the constructors are not exported`
- [`new`](hash_map.md#new): `Unit -> HashMap k v`
- [`fromList`](hash_map.md#fromlist): `(Eq k, Hashable k) => List (k, v) -> HashMap k v`
- [`fromListWith`](hash_map.md#fromlistwith): `(Eq k, Hashable k) => (v -> v -> <e> v) -> List (k, v) -> <e> HashMap k v`
- [`singleton`](hash_map.md#singleton): `(Eq k, Hashable k) => k -> v -> HashMap k v`
- [`size`](hash_map.md#size): `HashMap k v -> Int`
- [`isEmpty`](hash_map.md#isempty): `HashMap k v -> Bool`
- [`get`](hash_map.md#get): `(Eq k, Hashable k) => k -> HashMap k v -> Option v`
- [`has`](hash_map.md#has): `(Eq k, Hashable k) => k -> HashMap k v -> Bool`
- [`getOr`](hash_map.md#getor): `(Eq k, Hashable k) => v -> k -> HashMap k v -> v`
- [`insertInPlace`](hash_map.md#insertinplace): `(Eq k, Hashable k) => k -> v -> HashMap k v -> Unit`
- [`insertWithInPlace`](hash_map.md#insertwithinplace): `(Eq k, Hashable k) => (v -> v -> <e> v) -> k -> v -> HashMap k v -> <e> Unit`
- [`adjustInPlace`](hash_map.md#adjustinplace): `(Eq k, Hashable k) => (v -> <e> v) -> k -> HashMap k v -> <e> Unit`
- [`alterInPlace`](hash_map.md#alterinplace): `(Eq k, Hashable k) => (Option v -> <e> Option v) -> k -> HashMap k v -> <e> Unit`
- [`getOrInsertWithInPlace`](hash_map.md#getorinsertwithinplace): `(Eq k, Hashable k) => (k -> <e> v) -> k -> HashMap k v -> <e> v`
- [`deleteInPlace`](hash_map.md#deleteinplace): `(Eq k, Hashable k) => k -> HashMap k v -> Unit`
- [`clearInPlace`](hash_map.md#clearinplace): `HashMap k v -> Unit`
- [`union`](hash_map.md#union): `(Eq k, Hashable k) => HashMap k v -> HashMap k v -> HashMap k v`
- [`unionWith`](hash_map.md#unionwith): `(Eq k, Hashable k) => (v -> v -> <e> v) -> HashMap k v -> HashMap k v -> <e> HashMap k v`
- [`difference`](hash_map.md#difference): `(Eq k, Hashable k) => HashMap k v -> HashMap k w -> HashMap k v`
- [`intersectionWith`](hash_map.md#intersectionwith): `(Eq k, Hashable k) => (v -> w -> <e> x) -> HashMap k v -> HashMap k w -> <e> HashMap k x`
- [`filterWithKey`](hash_map.md#filterwithkey): `(Eq k, Hashable k) => (k -> v -> <e> Bool) -> HashMap k v -> <e> HashMap k v`
- [`mapWithKey`](hash_map.md#mapwithkey): `(Eq k, Hashable k) => (k -> v -> <e> w) -> HashMap k v -> <e> HashMap k w`
- [`entries`](hash_map.md#entries): `HashMap k v -> List (k, v)`
- [`keys`](hash_map.md#keys): `HashMap k v -> List k`
- [`values`](hash_map.md#values): `HashMap k v -> List v`
- [`foldWithKey`](hash_map.md#foldwithkey): `(b -> k -> v -> <e> b) -> b -> HashMap k v -> <e> b`

### [`hash_set`](hash_set.md)

A mutable set of distinct elements, keyed by hash.

- [`HashSet`](hash_set.md#hashset): `data HashSet a  -- abstract: the constructors are not exported`
- [`new`](hash_set.md#new): `Unit -> HashSet a`
- [`fromList`](hash_set.md#fromlist): `(Eq a, Hashable a) => List a -> HashSet a`
- [`singleton`](hash_set.md#singleton): `(Eq a, Hashable a) => a -> HashSet a`
- [`size`](hash_set.md#size): `HashSet a -> Int`
- [`has`](hash_set.md#has): `(Eq a, Hashable a) => a -> HashSet a -> Bool`
- [`insertInPlace`](hash_set.md#insertinplace): `(Eq a, Hashable a) => a -> HashSet a -> Unit`
- [`deleteInPlace`](hash_set.md#deleteinplace): `(Eq a, Hashable a) => a -> HashSet a -> Unit`
- [`clearInPlace`](hash_set.md#clearinplace): `HashSet a -> Unit`
- [`union`](hash_set.md#union): `(Eq a, Hashable a) => HashSet a -> HashSet a -> HashSet a`
- [`intersection`](hash_set.md#intersection): `(Eq a, Hashable a) => HashSet a -> HashSet a -> HashSet a`
- [`difference`](hash_set.md#difference): `(Eq a, Hashable a) => HashSet a -> HashSet a -> HashSet a`
- [`filter`](hash_set.md#filter): `(Eq a, Hashable a) => (a -> <e> Bool) -> HashSet a -> <e> HashSet a`
- [`symmetricDifference`](hash_set.md#symmetricdifference): `(Eq a, Hashable a) => HashSet a -> HashSet a -> HashSet a`
- [`isDisjoint`](hash_set.md#isdisjoint): `(Eq a, Hashable a) => HashSet a -> HashSet a -> Bool`
- [`isSubsetOf`](hash_set.md#issubsetof): `(Eq a, Hashable a) => HashSet a -> HashSet a -> Bool`

### [`heap`](heap.md)

A persistent priority queue, smallest element first.

- [`Heap`](heap.md#heap-1): `data Heap a  -- abstract: the constructors are not exported`
- [`fromList`](heap.md#fromlist): `Ord a => List a -> Heap a`
- [`fromListBy`](heap.md#fromlistby): `(a -> a -> Ordering) -> List a -> Heap a`
- [`emptyBy`](heap.md#emptyby): `(a -> a -> Ordering) -> Heap a`
- [`push`](heap.md#push): `a -> Heap a -> Heap a`
- [`pop`](heap.md#pop): `Heap a -> Option (a, Heap a)`
- [`peek`](heap.md#peek): `Heap a -> Option a`
- [`merge`](heap.md#merge): `Heap a -> Heap a -> Heap a`
- [`size`](heap.md#size): `Heap a -> Int`

### [`hex`](hex.md)

Hexadecimal encoding and decoding.

- [`encode`](hex.md#encode): `Bytes -> String`
- [`encodeUpper`](hex.md#encodeupper): `Bytes -> String`
- [`encodeString`](hex.md#encodestring): `String -> String`
- [`decode`](hex.md#decode): `String -> Result String Bytes`
- [`decodeString`](hex.md#decodestring): `String -> Result String String`

### [`http`](http.md)

HTTP/1.1 messages as bytes: parsing requests and responses, and building responses.

- [`maxRequestBytes`](http.md#maxrequestbytes): `Int`
- [`maxHeaderBytes`](http.md#maxheaderbytes): `Int`
- [`maxBodyBytes`](http.md#maxbodybytes): `Int`
- [`maxRequestLineBytes`](http.md#maxrequestlinebytes): `Int`
- [`maxResponseStatusLineBytes`](http.md#maxresponsestatuslinebytes): `Int`
- [`maxResponseChunkBytes`](http.md#maxresponsechunkbytes): `Int`
- [`maxHeaderFields`](http.md#maxheaderfields): `Int`
- [`maxTrailerFields`](http.md#maxtrailerfields): `Int`
- [`maxChunks`](http.md#maxchunks): `Int`
- [`maxJsonBodyBytes`](http.md#maxjsonbodybytes): `Int`
- [`maxTextBodyBytes`](http.md#maxtextbodybytes): `Int`
- [`maxRawBodyBytes`](http.md#maxrawbodybytes): `Int`
- [`checkRequestBytes`](http.md#checkrequestbytes): `Int -> Result String Unit`
- [`checkHeaderBytes`](http.md#checkheaderbytes): `Int -> Result String Unit`
- [`checkBodyBytes`](http.md#checkbodybytes): `Int -> Result String Unit`
- [`checkRequestLineBytes`](http.md#checkrequestlinebytes): `Int -> Result String Unit`
- [`checkResponseStatusLineBytes`](http.md#checkresponsestatuslinebytes): `Int -> Result String Unit`
- [`checkResponseChunkBytes`](http.md#checkresponsechunkbytes): `Int -> Result String Unit`
- [`checkHeaderFields`](http.md#checkheaderfields): `Int -> Result String Unit`
- [`checkTrailerFields`](http.md#checktrailerfields): `Int -> Result String Unit`
- [`checkChunks`](http.md#checkchunks): `Int -> Result String Unit`
- [`checkJsonBodyBytes`](http.md#checkjsonbodybytes): `Int -> Result String Unit`
- [`checkTextBodyBytes`](http.md#checktextbodybytes): `Int -> Result String Unit`
- [`checkRawBodyBytes`](http.md#checkrawbodybytes): `Int -> Result String Unit`
- [`Header`](http.md#header): `data Header  -- abstract: the constructors are not exported`
- [`Request`](http.md#request): `data Request  -- abstract: the constructors are not exported`
- [`ParseFailure`](http.md#parsefailure): `data ParseFailure = Malformed String | ResourceExcess String`
- [`parseFailureMessage`](http.md#parsefailuremessage): `ParseFailure -> String`
- [`headerName`](http.md#headername): `Header -> String`
- [`headerValue`](http.md#headervalue): `Header -> Bytes`
- [`requestMethod`](http.md#requestmethod): `Request -> String`
- [`requestTarget`](http.md#requesttarget): `Request -> String`
- [`requestHeaders`](http.md#requestheaders): `Request -> List Header`
- [`requestTrailers`](http.md#requesttrailers): `Request -> List Header`
- [`requestBody`](http.md#requestbody): `Request -> Bytes`
- [`requestBodyLength`](http.md#requestbodylength): `Request -> Int`
- [`requestKeepAlive`](http.md#requestkeepalive): `Request -> Bool`
- [`isTokenByte`](http.md#istokenbyte): `Int -> Bool`
- [`findByte`](http.md#findbyte): `Bytes -> Int -> Int -> Int -> Option Int`
- [`trimLeftOws`](http.md#trimleftows): `Bytes -> Int -> Int -> Int`
- [`trimRightOws`](http.md#trimrightows): `Bytes -> Int -> Int -> Int`
- [`parseFields`](http.md#parsefields): `Bytes -> Int -> Bool -> Result ParseFailure (List Header, Int)`
- [`hexDigit`](http.md#hexdigit): `Int -> Option Int`
- [`skipOws`](http.md#skipows): `Bytes -> Int -> Int -> Int`
- [`parseChunked`](http.md#parsechunked): `Bytes -> Int -> Result ParseFailure (Bytes, List Header, Int)`
- [`parseRequestClassified`](http.md#parserequestclassified): `Bytes -> Result ParseFailure Request`
- [`Frame`](http.md#frame): `data Frame = NeedMore | FramedAt Int | FrameFailed ParseFailure`
- [`Scan`](http.md#scan): `data Scan  -- abstract: the constructors are not exported`
- [`scanStart`](http.md#scanstart): `Scan`
- [`scanInHeaders`](http.md#scaninheaders): `Scan -> Bool`
- [`scanBodyRemaining`](http.md#scanbodyremaining): `Scan -> Int -> Option Int`
- [`scanRequestBoundaryWithin`](http.md#scanrequestboundarywithin): `MutBytes -> Int -> Int -> Scan -> (Frame, Scan)`
- [`scanRequestBoundaryFrom`](http.md#scanrequestboundaryfrom): `Bytes -> Int -> Scan -> (Frame, Scan)`
- [`scanRequestBoundary`](http.md#scanrequestboundary): `Bytes -> Int -> Frame`
- [`parseRequestAt`](http.md#parserequestat): `MutBytes -> Int -> Int -> Result ParseFailure Request`
- [`parseRequest`](http.md#parserequest): `Bytes -> Result String Request`
- [`ParsedResponse`](http.md#parsedresponse): `data ParsedResponse  -- abstract: the constructors are not exported`
- [`parsedResponseStatus`](http.md#parsedresponsestatus): `ParsedResponse -> Int`
- [`parsedResponseReason`](http.md#parsedresponsereason): `ParsedResponse -> String`
- [`parsedResponseHeaders`](http.md#parsedresponseheaders): `ParsedResponse -> List Header`
- [`parsedResponseTrailers`](http.md#parsedresponsetrailers): `ParsedResponse -> List Header`
- [`parsedResponseBody`](http.md#parsedresponsebody): `ParsedResponse -> Bytes`
- [`parsedResponseBodyLength`](http.md#parsedresponsebodylength): `ParsedResponse -> Int`
- [`parseResponseClassified`](http.md#parseresponseclassified): `Bytes -> Result ParseFailure ParsedResponse`
- [`parseResponse`](http.md#parseresponse): `Bytes -> Result String ParsedResponse`
- [`responseBoundaryWithin`](http.md#responseboundarywithin): `MutBytes -> Int -> Option Int`
- [`responseBoundary`](http.md#responseboundary): `Bytes -> Option Int`
- [`Response`](http.md#response): `data Response  -- abstract: the constructors are not exported`
- [`makeHeader`](http.md#makeheader): `String -> Bytes -> Result String Header`
- [`makeResponse`](http.md#makeresponse): `Int -> String -> List Header -> Bytes -> Result String Response`
- [`responseStatus`](http.md#responsestatus): `Response -> Int`
- [`responseHeaders`](http.md#responseheaders): `Response -> List Header`
- [`responseBody`](http.md#responsebody): `Response -> Bytes`
- [`responseReason`](http.md#responsereason): `Response -> String`
- [`serializeResponse`](http.md#serializeresponse): `Response -> Bytes`
- [`MediaType`](http.md#mediatype): `data MediaType  -- abstract: the constructors are not exported`
- [`DecodedBody`](http.md#decodedbody): `data DecodedBody = JsonBody MediaType Json | TextBody MediaType String | RawBody MediaType Bytes`
- [`QueryParam`](http.md#queryparam): `data QueryParam = QueryParam String String`
- [`parseTargetQuery`](http.md#parsetargetquery): `Request -> Result String (String, List QueryParam)`
- [`mediaTypeType`](http.md#mediatypetype): `MediaType -> String`
- [`mediaTypeSubtype`](http.md#mediatypesubtype): `MediaType -> String`
- [`parseMediaType`](http.md#parsemediatype): `Bytes -> Result String MediaType`
- [`decodeRequestBody`](http.md#decoderequestbody): `Request -> Result String DecodedBody`

### [`i32`](i32.md)

Signed 32-bit integers, the `I32` type.

- [`tryFromInt`](i32.md#tryfromint): `Int -> Option I32`
- [`truncate`](i32.md#truncate): `Int -> I32`
- [`toInt`](i32.md#toint): `I32 -> Int`
- [`fromU8`](i32.md#fromu8): `U8 -> I32`
- [`fromU16`](i32.md#fromu16): `U16 -> I32`
- [`truncateI64`](i32.md#truncatei64): `I64 -> I32`
- [`fromBits`](i32.md#frombits): `U32 -> I32`
- [`toBits`](i32.md#tobits): `I32 -> U32`
- [`bitAnd`](i32.md#bitand): `I32 -> I32 -> I32`
- [`bitOr`](i32.md#bitor): `I32 -> I32 -> I32`
- [`bitXor`](i32.md#bitxor): `I32 -> I32 -> I32`
- [`bitNot`](i32.md#bitnot): `I32 -> I32`
- [`shiftLeft`](i32.md#shiftleft): `I32 -> Int -> I32`
- [`shiftRight`](i32.md#shiftright): `I32 -> Int -> I32`

### [`i64`](i64.md)

Signed 64-bit integers, the `I64` type.

- [`toInt`](i64.md#toint): `I64 -> Option Int`
- [`fromU8`](i64.md#fromu8): `U8 -> I64`
- [`fromU16`](i64.md#fromu16): `U16 -> I64`
- [`fromU32`](i64.md#fromu32): `U32 -> I64`
- [`fromI32`](i64.md#fromi32): `I32 -> I64`
- [`fromBits`](i64.md#frombits): `U64 -> I64`
- [`toBits`](i64.md#tobits): `I64 -> U64`
- [`bitAnd`](i64.md#bitand): `I64 -> I64 -> I64`
- [`bitOr`](i64.md#bitor): `I64 -> I64 -> I64`
- [`bitXor`](i64.md#bitxor): `I64 -> I64 -> I64`
- [`bitNot`](i64.md#bitnot): `I64 -> I64`
- [`shiftLeft`](i64.md#shiftleft): `I64 -> Int -> I64`
- [`shiftRight`](i64.md#shiftright): `I64 -> Int -> I64`

### [`int`](int.md)

Operations on `Int`: its text forms, exact division, and integer powers.

- [`toString`](int.md#tostring): `Int -> String`
- [`parse`](int.md#parse): `String -> Option Int`
- [`toStringRadix`](int.md#tostringradix): `Int -> Int -> Option String`
- [`parseRadix`](int.md#parseradix): `Int -> String -> Option Int`
- [`groupThousands`](int.md#groupthousands): `Int -> String`
- [`toFloat`](int.md#tofloat): `Int -> Float`
- [`floorDiv`](int.md#floordiv): `Int -> Int -> Int`
- [`floorMod`](int.md#floormod): `Int -> Int -> Int`
- [`gcd`](int.md#gcd): `Int -> Int -> Int`
- [`lcm`](int.md#lcm): `Int -> Int -> Int`
- [`pow`](int.md#pow): `Int -> Int -> Int`

### [`io`](io.md)

Printing to standard error, printing values for debugging, and running a command.

- [`eprint`](io.md#eprint): `Display a => a -> <Stderr> Unit`
- [`eprintln`](io.md#eprintln): `Display a => a -> <Stderr> Unit`
- [`inspect`](io.md#inspect): `Debug a => a -> <Stdout> Unit`
- [`runCommandOk`](io.md#runcommandok): `(cmd : String) -> List String -> <Exec cmd> Result String (String, String)`
- [`runVerb`](io.md#runverb): `(cmd : String) -> List String -> <Exec cmd> Result String (Int, String, String)`
- [`ownerOnlyMode`](io.md#owneronlymode): `Int`
- [`isPrivateMode`](io.md#isprivatemode): `Int -> Bool`

### [`io_error`](io_error.md)

The error a file or network operation fails with.

- [`Kind`](io_error.md#kind): `data Kind = NotFound | PermissionDenied | NotCapable | AlreadyExists | NotADirectory | IsADirectory | DirectoryNotEmpty | InvalidInput | InvalidData | Closed | TimedOut | WouldBlock | Interrupted | ConnectionRefused | ConnectionReset | ConnectionAborted | NotConnected | BrokenPipe | AddressInUse | AddressNotAvailable | HostNotFound | HostUnreachable | NetworkUnreachable | StorageFull | ReadOnlyFilesystem | CrossesDevices | ResourceBusy | TooManyOpenFiles | Unsupported | Other`
- [`IoError`](io_error.md#ioerror): `data IoError = IoError { kind : Kind, code : String, subject : Option String, message : String }`
- [`new`](io_error.md#new): `Kind -> String -> IoError`
- [`newAt`](io_error.md#newat): `String -> Kind -> String -> IoError`
- [`fromHostText`](io_error.md#fromhosttext): `String -> IoError`
- [`fromHostTextAt`](io_error.md#fromhosttextat): `String -> String -> IoError`
- [`toHostText`](io_error.md#tohosttext): `IoError -> String`
- [`kindOf`](io_error.md#kindof): `String -> Kind`

### [`json`](json.md)

Reading, building and writing JSON.

- [`Json`](json.md#json-1): `data Json = JNull | JBool Bool | JInt Int | JFloat Float | JString String | JArray (Array Json) | JObject (Array (String, Json))`
- [`jArray`](json.md#jarray): `List Json -> Json`
- [`jObject`](json.md#jobject): `List (String, Json) -> Json`
- [`render`](json.md#render): `Json -> String`
- [`parse`](json.md#parse): `String -> Result String Json`
- [`get`](json.md#get): `String -> Json -> Option Json`
- [`at`](json.md#at): `Int -> Json -> Option Json`
- [`asString`](json.md#asstring): `Json -> Option String`
- [`asInt`](json.md#asint): `Json -> Option Int`
- [`asFloat`](json.md#asfloat): `Json -> Option Float`
- [`asBool`](json.md#asbool): `Json -> Option Bool`
- [`asArray`](json.md#asarray): `Json -> Option (Array Json)`
- [`asObject`](json.md#asobject): `Json -> Option (Array (String, Json))`
- [`asNumber`](json.md#asnumber): `Json -> Option Float`
- [`atPath`](json.md#atpath): `List String -> Json -> Result String Json`
- [`pretty`](json.md#pretty): `Int -> Json -> String`
- [`parseLines`](json.md#parselines): `String -> List (Result String Json)`
- [`renderLines`](json.md#renderlines): `List Json -> String`

### [`json.decoder`](json.decoder.md)

Composable decoders from JSON values to application types.

- [`PathSegment`](json.decoder.md#pathsegment): `data PathSegment = Field String | Index Int`
- [`DecodeProblem`](json.decoder.md#decodeproblem): `data DecodeProblem = Expected String String | MissingField String | MissingIndex Int | CustomFailure String | NoAlternatives`
- [`DecodeError`](json.decoder.md#decodeerror): `data DecodeError = DecodeError (List PathSegment) DecodeProblem`
- [`errorMessage`](json.decoder.md#errormessage): `DecodeError -> String`
- [`DecoderE`](json.decoder.md#decodere): `data DecoderE (e : Effect) a = DecoderE (Json -> <e> Result DecodeError a)`
- [`Decoder`](json.decoder.md#decoder): `type Decoder a = DecoderE <> a`
- [`decode`](json.decoder.md#decode): `DecoderE e a -> Json -> <e> Result DecodeError a`
- [`value`](json.decoder.md#value): `DecoderE e Json`
- [`string`](json.decoder.md#string): `DecoderE e String`
- [`int`](json.decoder.md#int): `DecoderE e Int`
- [`float`](json.decoder.md#float): `DecoderE e Float`
- [`number`](json.decoder.md#number): `DecoderE e Float`
- [`bool`](json.decoder.md#bool): `DecoderE e Bool`
- [`nullable`](json.decoder.md#nullable): `DecoderE e a -> DecoderE e (Option a)`
- [`field`](json.decoder.md#field): `String -> DecoderE e a -> DecoderE e a`
- [`optionalField`](json.decoder.md#optionalfield): `String -> DecoderE e a -> DecoderE e (Option a)`
- [`index`](json.decoder.md#index): `Int -> DecoderE e a -> DecoderE e a`
- [`list`](json.decoder.md#list): `DecoderE e a -> DecoderE e (List a)`
- [`members`](json.decoder.md#members): `DecoderE e a -> DecoderE e (List (String, a))`
- [`oneOf`](json.decoder.md#oneof): `List (DecoderE e a) -> DecoderE e a`
- [`failWith`](json.decoder.md#failwith): `String -> DecoderE e a`

### [`json.encoder`](json.encoder.md)

Builders that turn application values into JSON values.

- [`nullable`](json.encoder.md#nullable): `(a -> <e> Json) -> Option a -> <e> Json`
- [`list`](json.encoder.md#list): `(a -> <e> Json) -> List a -> <e> Json`
- [`array`](json.encoder.md#array): `(a -> <e> Json) -> Array a -> <e> Json`
- [`fromMap`](json.encoder.md#frommap): `(v -> <e> Json) -> Map String v -> <e> Json`
- [`Member`](json.encoder.md#member): `data Member  -- abstract: the constructors are not exported`
- [`field`](json.encoder.md#field): `String -> Json -> Member`
- [`optionalField`](json.encoder.md#optionalfield): `String -> (a -> <e> Json) -> Option a -> <e> Member`
- [`object`](json.encoder.md#object): `List Member -> Json`

### [`keyed_heap`](keyed_heap.md)

A persistent priority queue in which every entry has a key.

- [`KeyedHeap`](keyed_heap.md#keyedheap): `data KeyedHeap k p v  -- abstract: the constructors are not exported`
- [`empty`](keyed_heap.md#empty): `KeyedHeap k p v`
- [`singleton`](keyed_heap.md#singleton): `k -> p -> v -> KeyedHeap k p v`
- [`fromList`](keyed_heap.md#fromlist): `(Ord k, Ord p) => List (k, p, v) -> KeyedHeap k p v`
- [`size`](keyed_heap.md#size): `KeyedHeap k p v -> Int`
- [`get`](keyed_heap.md#get): `(Ord k, Ord p) => k -> KeyedHeap k p v -> Option (p, v)`
- [`has`](keyed_heap.md#has): `Ord k => k -> KeyedHeap k p v -> Bool`
- [`getMin`](keyed_heap.md#getmin): `KeyedHeap k p v -> Option (k, p, v)`
- [`entries`](keyed_heap.md#entries): `KeyedHeap k p v -> List (k, p, v)`
- [`insert`](keyed_heap.md#insert): `(Ord k, Ord p) => k -> p -> v -> KeyedHeap k p v -> KeyedHeap k p v`
- [`insertIfLower`](keyed_heap.md#insertiflower): `(Ord k, Ord p) => k -> p -> v -> KeyedHeap k p v -> KeyedHeap k p v`
- [`delete`](keyed_heap.md#delete): `(Ord k, Ord p) => k -> KeyedHeap k p v -> KeyedHeap k p v`
- [`alter`](keyed_heap.md#alter): `(Ord k, Ord p) => (Option (p, v) -> <e> Option (p, v)) -> k -> KeyedHeap k p v -> <e> KeyedHeap k p v`
- [`minView`](keyed_heap.md#minview): `Ord k => KeyedHeap k p v -> Option (k, p, v, KeyedHeap k p v)`
- [`deleteMin`](keyed_heap.md#deletemin): `Ord k => KeyedHeap k p v -> KeyedHeap k p v`
- [`atMostView`](keyed_heap.md#atmostview): `(Ord k, Ord p) => p -> KeyedHeap k p v -> (List (k, p, v), KeyedHeap k p v)`

### [`list`](list.md)

Operations on lists: sorting, searching, splitting, grouping and zipping.

- [`singleton`](list.md#singleton): `a -> List a`
- [`range`](list.md#range): `Int -> Int -> List Int`
- [`rangeStep`](list.md#rangestep): `Int -> Int -> Int -> List Int`
- [`replicate`](list.md#replicate): `Int -> a -> List a`
- [`iterate`](list.md#iterate): `Int -> (a -> <e> a) -> a -> <e> List a`
- [`unfold`](list.md#unfold): `(b -> <e> Option (a, b)) -> b -> <e> List a`
- [`head`](list.md#head): `List a -> Option a`
- [`tail`](list.md#tail): `List a -> Option (List a)`
- [`uncons`](list.md#uncons): `List a -> Option (a, List a)`
- [`last`](list.md#last): `List a -> Option a`
- [`init`](list.md#init): `List a -> Option (List a)`
- [`unsnoc`](list.md#unsnoc): `List a -> Option (List a, a)`
- [`get`](list.md#get): `Int -> List a -> Option a`
- [`reverse`](list.md#reverse): `List a -> List a`
- [`intersperse`](list.md#intersperse): `a -> List a -> List a`
- [`intercalate`](list.md#intercalate): `List a -> List (List a) -> List a`
- [`transpose`](list.md#transpose): `List (List a) -> List (List a)`
- [`subsequences`](list.md#subsequences): `List a -> List (List a)`
- [`permutations`](list.md#permutations): `List a -> List (List a)`
- [`combinations`](list.md#combinations): `Int -> List a -> List (List a)`
- [`scan`](list.md#scan): `(b -> a -> <e> b) -> b -> List a -> <e> List b`
- [`scanRight`](list.md#scanright): `(a -> b -> <e> b) -> b -> List a -> <e> List b`
- [`reduce`](list.md#reduce): `(a -> a -> <e> a) -> List a -> <e> Option a`
- [`maximumBy`](list.md#maximumby): `(a -> a -> <e> Ordering) -> List a -> <e> Option a`
- [`minimumBy`](list.md#minimumby): `(a -> a -> <e> Ordering) -> List a -> <e> Option a`
- [`maximumOn`](list.md#maximumon): `Ord k => (a -> <e> k) -> List a -> <e> Option a`
- [`minimumOn`](list.md#minimumon): `Ord k => (a -> <e> k) -> List a -> <e> Option a`
- [`findIndex`](list.md#findindex): `(a -> <e> Bool) -> List a -> <e> Option Int`
- [`findIndices`](list.md#findindices): `(a -> <e> Bool) -> List a -> <e> List Int`
- [`findLast`](list.md#findlast): `(a -> <e> Bool) -> List a -> <e> Option a`
- [`elemIndex`](list.md#elemindex): `Eq a => a -> List a -> Option Int`
- [`elemIndices`](list.md#elemindices): `Eq a => a -> List a -> List Int`
- [`lookup`](list.md#lookup): `Eq k => k -> List (k, v) -> Option v`
- [`findMap`](list.md#findmap): `(a -> <e> Option b) -> List a -> <e> Option b`
- [`mapWithIndex`](list.md#mapwithindex): `(Int -> a -> <e> b) -> List a -> <e> List b`
- [`indexed`](list.md#indexed-1): `List a -> List (Int, a)`
- [`mapAccum`](list.md#mapaccum): `(s -> a -> <e> (s, b)) -> s -> List a -> <e> (s, List b)`
- [`mapAccumRight`](list.md#mapaccumright): `(s -> a -> <e> (s, b)) -> s -> List a -> <e> (s, List b)`
- [`insertAt`](list.md#insertat): `Int -> a -> List a -> List a`
- [`updateAt`](list.md#updateat): `Int -> a -> List a -> List a`
- [`adjustAt`](list.md#adjustat): `(a -> <e> a) -> Int -> List a -> <e> List a`
- [`removeAt`](list.md#removeat): `Int -> List a -> List a`
- [`take`](list.md#take): `Int -> List a -> List a`
- [`drop`](list.md#drop): `Int -> List a -> List a`
- [`takeWhile`](list.md#takewhile): `(a -> <e> Bool) -> List a -> <e> List a`
- [`dropWhile`](list.md#dropwhile): `(a -> <e> Bool) -> List a -> <e> List a`
- [`span`](list.md#span): `(a -> <e> Bool) -> List a -> <e> (List a, List a)`
- [`break`](list.md#break): `(a -> <e> Bool) -> List a -> <e> (List a, List a)`
- [`splitAt`](list.md#splitat): `Int -> List a -> (List a, List a)`
- [`sliceClamped`](list.md#sliceclamped): `Int -> Int -> List a -> List a`
- [`chunks`](list.md#chunks): `Int -> List a -> List (List a)`
- [`takeEnd`](list.md#takeend): `Int -> List a -> List a`
- [`dropEnd`](list.md#dropend): `Int -> List a -> List a`
- [`windows`](list.md#windows): `Int -> List a -> List (List a)`
- [`dropWhileEnd`](list.md#dropwhileend): `(a -> <e> Bool) -> List a -> <e> List a`
- [`takeWhileEnd`](list.md#takewhileend): `(a -> <e> Bool) -> List a -> <e> List a`
- [`split`](list.md#split): `Eq a => List a -> List a -> List (List a)`
- [`startsWith`](list.md#startswith): `Eq a => List a -> List a -> Bool`
- [`endsWith`](list.md#endswith): `Eq a => List a -> List a -> Bool`
- [`stripPrefix`](list.md#stripprefix): `Eq a => List a -> List a -> Option (List a)`
- [`stripSuffix`](list.md#stripsuffix): `Eq a => List a -> List a -> Option (List a)`
- [`containsSub`](list.md#containssub): `Eq a => List a -> List a -> Bool`
- [`sortBy`](list.md#sortby): `(a -> a -> <e> Ordering) -> List a -> <e> List a`
- [`sort`](list.md#sort): `Ord a => List a -> List a`
- [`isSortedBy`](list.md#issortedby): `(a -> a -> <e> Bool) -> List a -> <e> Bool`
- [`isSorted`](list.md#issorted): `Ord a => List a -> Bool`
- [`Down`](list.md#down): `data Down a = Down a`
- [`sortOn`](list.md#sorton): `Ord b => (a -> <e> b) -> List a -> <e> List a`
- [`unique`](list.md#unique): `Ord a => List a -> List a`
- [`uniqueOn`](list.md#uniqueon): `Ord k => (a -> <e> k) -> List a -> <e> List a`
- [`uniqueBy`](list.md#uniqueby): `(a -> a -> <e> Bool) -> List a -> <e> List a`
- [`deleteBy`](list.md#deleteby): `(a -> a -> <e> Bool) -> a -> List a -> <e> List a`
- [`delete`](list.md#delete): `Eq a => a -> List a -> List a`
- [`groupBy`](list.md#groupby): `(a -> a -> <e> Bool) -> List a -> <e> List (List a)`
- [`group`](list.md#group): `Eq a => List a -> List (List a)`
- [`partition`](list.md#partition): `(a -> <e> Bool) -> List a -> <e> (List a, List a)`
- [`somes`](list.md#somes): `List (Option a) -> List a`
- [`oks`](list.md#oks): `List (Result e a) -> List a`
- [`errs`](list.md#errs): `List (Result e a) -> List e`
- [`partitionResults`](list.md#partitionresults): `List (Result e a) -> (List e, List a)`
- [`tally`](list.md#tally): `Eq a => List a -> List (a, Int)`
- [`zip`](list.md#zip): `List a -> List b -> List (a, b)`
- [`zipLongest`](list.md#ziplongest): `a -> b -> List a -> List b -> List (a, b)`
- [`zip3`](list.md#zip3): `List a -> List b -> List c -> List (a, b, c)`
- [`zipWith`](list.md#zipwith): `(a -> b -> <e> c) -> List a -> List b -> <e> List c`
- [`zipExact`](list.md#zipexact): `List a -> List b -> Option (List (a, b))`
- [`zipWithExact`](list.md#zipwithexact): `(a -> b -> <e> c) -> List a -> List b -> <e> Option (List c)`
- [`zip4`](list.md#zip4): `List a -> List b -> List c -> List d -> List (a, b, c, d)`
- [`zipWith3`](list.md#zipwith3): `(a -> b -> c -> <e> d) -> List a -> List b -> List c -> <e> List d`
- [`unzip`](list.md#unzip): `List (a, b) -> (List a, List b)`
- [`unzip3`](list.md#unzip3): `List (a, b, c) -> (List a, List b, List c)`
- [`Filterable`](list.md#filterable): `interface Filterable f`
- [`filter`](list.md#filter): `Filterable f => (a -> <e> Bool) -> f a -> <e> f a`
- [`filterMap`](list.md#filtermap): `Filterable f => (a -> <e> Option b) -> f a -> <e> f b`

### [`log`](log.md)

Structured logging through a logger that the caller passes in as a value.

- [`Level`](log.md#level): `data Level = Debug | Info | Warn | Error`
- [`parseLevel`](log.md#parselevel): `String -> Option Level`
- [`Record`](log.md#record): `data Record = Record { level : Level, message : String, fields : List (String, Json) }`
- [`Handler`](log.md#handler): `type Handler (e : Effect) = Record -> <e> Unit`
- [`Logger`](log.md#logger): `data Logger (e : Effect)  -- abstract: the constructors are not exported`
- [`fromHandler`](log.md#fromhandler): `Handler e -> Logger e`
- [`stderr`](log.md#stderr): `Logger <Stderr>`
- [`stderrJson`](log.md#stderrjson): `Logger <Stderr>`
- [`silent`](log.md#silent): `Logger e`
- [`atLevel`](log.md#atlevel): `Level -> Logger e -> Logger e`
- [`withFields`](log.md#withfields): `List (String, Json) -> Logger e -> Logger e`
- [`timed`](log.md#timed): `Logger e -> Logger <Clock | e>`
- [`enabled`](log.md#enabled): `Level -> Logger e -> Bool`
- [`emit`](log.md#emit): `Level -> Logger e -> String -> List (String, Json) -> <e> Unit`
- [`debug`](log.md#debug): `Logger e -> String -> List (String, Json) -> <e> Unit`
- [`info`](log.md#info): `Logger e -> String -> List (String, Json) -> <e> Unit`
- [`warn`](log.md#warn): `Logger e -> String -> List (String, Json) -> <e> Unit`
- [`error`](log.md#error): `Logger e -> String -> List (String, Json) -> <e> Unit`
- [`textLine`](log.md#textline): `Record -> String`
- [`jsonLine`](log.md#jsonline): `Record -> String`

### [`map`](map.md)

An immutable map from keys to values, ordered by key.

- [`Map`](map.md#map-1): `data Map k v  -- abstract: the constructors are not exported`
- [`empty`](map.md#empty): `Map k v`
- [`singleton`](map.md#singleton): `k -> v -> Map k v`
- [`fromList`](map.md#fromlist): `Ord k => List (k, v) -> Map k v`
- [`fromListWith`](map.md#fromlistwith): `Ord k => (v -> v -> <e> v) -> List (k, v) -> <e> Map k v`
- [`size`](map.md#size): `Map k v -> Int`
- [`isEmpty`](map.md#isempty): `Map k v -> Bool`
- [`get`](map.md#get): `Ord k => k -> Map k v -> Option v`
- [`has`](map.md#has): `Ord k => k -> Map k v -> Bool`
- [`getOr`](map.md#getor): `Ord k => v -> k -> Map k v -> v`
- [`insert`](map.md#insert): `Ord k => k -> v -> Map k v -> Map k v`
- [`insertWith`](map.md#insertwith): `Ord k => (v -> v -> <e> v) -> k -> v -> Map k v -> <e> Map k v`
- [`adjust`](map.md#adjust): `Ord k => (v -> <e> v) -> k -> Map k v -> <e> Map k v`
- [`alter`](map.md#alter): `Ord k => (Option v -> <e> Option v) -> k -> Map k v -> <e> Map k v`
- [`delete`](map.md#delete): `Ord k => k -> Map k v -> Map k v`
- [`minView`](map.md#minview): `Map k v -> Option (k, v, Map k v)`
- [`maxView`](map.md#maxview): `Map k v -> Option (k, v, Map k v)`
- [`getMin`](map.md#getmin): `Map k v -> Option (k, v)`
- [`getMax`](map.md#getmax): `Map k v -> Option (k, v)`
- [`deleteMin`](map.md#deletemin): `Map k v -> Map k v`
- [`deleteMax`](map.md#deletemax): `Map k v -> Map k v`
- [`foldRightWithKey`](map.md#foldrightwithkey): `(k -> v -> b -> <e> b) -> b -> Map k v -> <e> b`
- [`foldWithKey`](map.md#foldwithkey): `(b -> k -> v -> <e> b) -> b -> Map k v -> <e> b`
- [`entries`](map.md#entries): `Map k v -> List (k, v)`
- [`entriesFrom`](map.md#entriesfrom): `Ord k => Option k -> Option Int -> Map k v -> List (k, v)`
- [`toSeq`](map.md#toseq): `Map k v -> Seq (k, v)`
- [`toSeqFrom`](map.md#toseqfrom): `Ord k => k -> Map k v -> Seq (k, v)`
- [`keys`](map.md#keys): `Map k v -> List k`
- [`values`](map.md#values): `Map k v -> List v`
- [`mapWithKey`](map.md#mapwithkey): `(k -> v -> <e> w) -> Map k v -> <e> Map k w`
- [`mapKeys`](map.md#mapkeys): `Ord j => (k -> <e> j) -> Map k v -> <e> Map j v`
- [`split`](map.md#split): `Ord k => k -> Map k v -> (Map k v, Option v, Map k v)`
- [`filterWithKey`](map.md#filterwithkey): `Ord k => (k -> v -> <e> Bool) -> Map k v -> <e> Map k v`
- [`partition`](map.md#partition): `Ord k => (v -> <e> Bool) -> Map k v -> <e> (Map k v, Map k v)`
- [`partitionWithKey`](map.md#partitionwithkey): `Ord k => (k -> v -> <e> Bool) -> Map k v -> <e> (Map k v, Map k v)`
- [`restrictKeys`](map.md#restrictkeys): `(Foldable t, Ord k) => t k -> Map k v -> Map k v`
- [`withoutKeys`](map.md#withoutkeys): `(Foldable t, Ord k) => t k -> Map k v -> Map k v`
- [`getBelow`](map.md#getbelow): `Ord k => k -> Map k v -> Option (k, v)`
- [`getAtMost`](map.md#getatmost): `Ord k => k -> Map k v -> Option (k, v)`
- [`getAtLeast`](map.md#getatleast): `Ord k => k -> Map k v -> Option (k, v)`
- [`getAbove`](map.md#getabove): `Ord k => k -> Map k v -> Option (k, v)`
- [`union`](map.md#union): `Ord k => Map k v -> Map k v -> Map k v`
- [`unions`](map.md#unions): `Ord k => List (Map k v) -> Map k v`
- [`unionWith`](map.md#unionwith): `Ord k => (v -> v -> <e> v) -> Map k v -> Map k v -> <e> Map k v`
- [`difference`](map.md#difference): `Ord k => Map k v -> Map k w -> Map k v`
- [`intersectionWith`](map.md#intersectionwith): `Ord k => (v -> w -> <e> x) -> Map k v -> Map k w -> <e> Map k x`
- [`intersection`](map.md#intersection): `Ord k => Map k v -> Map k w -> Map k v`
- [`countOn`](map.md#counton): `Ord k => (a -> <e> k) -> List a -> <e> Map k Int`
- [`groupOn`](map.md#groupon): `Ord k => (a -> <e> k) -> List a -> <e> Map k (List a)`
- [`wellFormed`](map.md#wellformed): `Ord k => Map k v -> Bool`

### [`math`](math.md)

Floating-point math: angles, interpolation, logarithms and statistics.

- [`toRadians`](math.md#toradians): `Float -> Float`
- [`toDegrees`](math.md#todegrees): `Float -> Float`
- [`lerp`](math.md#lerp): `Float -> Float -> Float -> Float`
- [`approxEq`](math.md#approxeq): `Float -> Float -> Float -> Bool`
- [`mean`](math.md#mean): `List Float -> Option Float`
- [`median`](math.md#median): `List Float -> Option Float`
- [`stdev`](math.md#stdev): `List Float -> Option Float`
- [`percentile`](math.md#percentile): `Float -> List Float -> Option Float`
- [`logBase`](math.md#logbase): `Float -> Float -> Float`

### [`mut_bytes`](mut_bytes.md)

A mutable string of bytes, fixed at its allocated length.

- [`MutBytes`](mut_bytes.md#mutbytes): `newtype MutBytes = MutBytes ByteBlock`
- [`make`](mut_bytes.md#make): `Int -> MutBytes`
- [`length`](mut_bytes.md#length): `MutBytes -> Int`
- [`get`](mut_bytes.md#get): `Int -> MutBytes -> Option U8`
- [`setInPlace`](mut_bytes.md#setinplace): `Int -> U8 -> MutBytes -> Unit`
- [`fillInPlace`](mut_bytes.md#fillinplace): `U8 -> MutBytes -> Unit`
- [`blitInPlace`](mut_bytes.md#blitinplace): `MutBytes -> Int -> MutBytes -> Int -> Int -> Unit`
- [`freeze`](mut_bytes.md#freeze): `MutBytes -> Bytes`
- [`thaw`](mut_bytes.md#thaw): `Bytes -> MutBytes`
- [`adoptByteBlockUnsafe`](mut_bytes.md#adoptbyteblockunsafe): `ByteBlock -> MutBytes`
- [`lendByteBlockUnsafe`](mut_bytes.md#lendbyteblockunsafe): `MutBytes -> ByteBlock`

### [`net`](net.md)

TCP connections and name resolution.

- [`Connection`](net.md#connection): `type Connection (h : Authority Net) = Socket h`
- [`Listener`](net.md#listener): `type Listener (a : Authority Net) = ListenSocket a`
- [`Shutdown`](net.md#shutdown): `data Shutdown = ShutdownRead | ShutdownWrite | ShutdownBoth`
- [`joinHostPort`](net.md#joinhostport): `String -> Int -> String`
- [`resolve`](net.md#resolve): `(host : String) -> <Net host> Result IoError (List IpAddr)`
- [`connect`](net.md#connect): `(host : String) -> Int -> <Net host> Result IoError (Connection host)`
- [`listen`](net.md#listen): `(addr : String) -> Int -> <Net addr> Result IoError (Listener addr)`
- [`listenPort`](net.md#listenport): `Listener a -> <Net a> Result IoError Int`
- [`accept`](net.md#accept): `Listener a -> <Net a> Result IoError (Connection a)`
- [`send`](net.md#send): `Connection h -> Bytes -> <Net h> Result IoError Int`
- [`recv`](net.md#recv): `Connection h -> Int -> <Net h> Result IoError Bytes`
- [`sendAll`](net.md#sendall): `Connection h -> Bytes -> <Net h> Result IoError Unit`
- [`recvAll`](net.md#recvall): `Connection h -> <Net h> Result IoError Bytes`
- [`sendString`](net.md#sendstring): `Connection h -> String -> <Net h> Result IoError Unit`
- [`recvString`](net.md#recvstring): `Connection h -> <Net h> Result IoError String`
- [`sendLine`](net.md#sendline): `Connection h -> String -> <Net h> Result IoError Unit`
- [`recvLine`](net.md#recvline): `Connection h -> <Net h> Result IoError (Option String)`
- [`shutdown`](net.md#shutdown-1): `Connection h -> Shutdown -> <Net h> Result IoError Unit`
- [`close`](net.md#close): `Connection h -> <Net h> Result IoError Unit`
- [`closeListener`](net.md#closelistener): `Listener a -> <Net a> Result IoError Unit`
- [`setTimeout`](net.md#settimeout): `Connection h -> Duration -> <Net h> Result IoError Unit`
- [`withConnection`](net.md#withconnection): `(host : String) -> Int -> (Connection host -> <Net host | e> Result IoError a) -> <Net host | e> Result IoError a`
- [`withListener`](net.md#withlistener): `(addr : String) -> Int -> (Listener addr -> <Net addr | e> Result IoError a) -> <Net addr | e> Result IoError a`
- [`serve`](net.md#serve): `Listener a -> (Connection a -> <Net a | e> Result IoError Unit) -> <Net a | e> Result IoError Unit`

### [`net.ip_addr`](net.ip_addr.md)

IPv4 and IPv6 addresses.

- [`Family`](net.ip_addr.md#family): `data Family = V4 | V6`
- [`IpAddr`](net.ip_addr.md#ipaddr): `data IpAddr  -- abstract: the constructors are not exported`
- [`v4`](net.ip_addr.md#v4): `U8 -> U8 -> U8 -> U8 -> IpAddr`
- [`v6`](net.ip_addr.md#v6): `U16 -> U16 -> U16 -> U16 -> U16 -> U16 -> U16 -> U16 -> IpAddr`
- [`fromBytes`](net.ip_addr.md#frombytes): `Bytes -> Option IpAddr`
- [`toBytes`](net.ip_addr.md#tobytes): `IpAddr -> Bytes`
- [`family`](net.ip_addr.md#family-1): `IpAddr -> Family`
- [`unmap`](net.ip_addr.md#unmap): `IpAddr -> IpAddr`
- [`loopbackV4`](net.ip_addr.md#loopbackv4): `IpAddr`
- [`loopbackV6`](net.ip_addr.md#loopbackv6): `IpAddr`
- [`unspecifiedV4`](net.ip_addr.md#unspecifiedv4): `IpAddr`
- [`unspecifiedV6`](net.ip_addr.md#unspecifiedv6): `IpAddr`
- [`parse`](net.ip_addr.md#parse): `String -> Option IpAddr`
- [`isUnspecified`](net.ip_addr.md#isunspecified): `IpAddr -> Bool`
- [`isLoopback`](net.ip_addr.md#isloopback): `IpAddr -> Bool`
- [`isPrivate`](net.ip_addr.md#isprivate): `IpAddr -> Bool`
- [`isLinkLocal`](net.ip_addr.md#islinklocal): `IpAddr -> Bool`
- [`isMulticast`](net.ip_addr.md#ismulticast): `IpAddr -> Bool`
- [`isBroadcast`](net.ip_addr.md#isbroadcast): `IpAddr -> Bool`

### [`net.ip_prefix`](net.ip_prefix.md)

IP networks written as an address and a prefix length, `10.0.0.0/8`.

- [`IpPrefix`](net.ip_prefix.md#ipprefix): `data IpPrefix  -- abstract: the constructors are not exported`
- [`parse`](net.ip_prefix.md#parse): `String -> Option IpPrefix`
- [`containing`](net.ip_prefix.md#containing): `Int -> IpAddr -> Option IpPrefix`
- [`addr`](net.ip_prefix.md#addr): `IpPrefix -> IpAddr`
- [`bits`](net.ip_prefix.md#bits): `IpPrefix -> Int`
- [`contains`](net.ip_prefix.md#contains): `IpAddr -> IpPrefix -> Bool`

### [`net.socket_addr`](net.socket_addr.md)

An IP address and a port number.

- [`SocketAddr`](net.socket_addr.md#socketaddr): `data SocketAddr = SocketAddr { ip : IpAddr, port : U16 }`
- [`parse`](net.socket_addr.md#parse): `String -> Option SocketAddr`

### [`net_async`](net_async.md)

TCP under the async scheduler: the `net` operations in a form that parks the task instead of blocking, so many connections share one thread.

- [`connect`](net_async.md#connect): `(host : String) -> Int -> Async <Clock, Net host | e> (Result IoError (Connection host))`
- [`accept`](net_async.md#accept): `Listener a -> Async <Clock, Net a | e> (Result IoError (Connection a))`
- [`recv`](net_async.md#recv): `Connection h -> Int -> Async <Clock, Net h | e> (Result IoError Bytes)`
- [`send`](net_async.md#send): `Connection h -> Bytes -> Async <Clock, Net h | e> (Result IoError Int)`
- [`sendAll`](net_async.md#sendall): `Connection h -> Bytes -> Async <Clock, Net h | e> (Result IoError Unit)`
- [`sendString`](net_async.md#sendstring): `Connection h -> String -> Async <Clock, Net h | e> (Result IoError Unit)`
- [`close`](net_async.md#close): `Connection h -> Async <Net h | e> (Result IoError Unit)`
- [`closeListener`](net_async.md#closelistener): `Listener a -> Async <Net a | e> (Result IoError Unit)`
- [`serve`](net_async.md#serve): `Listener a -> (Connection a -> Async <Clock, Net a | e> (Result IoError Unit)) -> Async <Clock, Net a | e> (Result IoError Unit)`
- [`serveIn`](net_async.md#servein): `Scope -> Listener a -> (Connection a -> Async <Clock, Net a | e> (Result IoError Unit)) -> Async <Clock, Net a | e> (Result IoError Unit)`

### [`non_empty`](non_empty.md)

A list with at least one element.

- [`NonEmpty`](non_empty.md#nonempty): `data NonEmpty a = NonEmpty a (List a)`
- [`singleton`](non_empty.md#singleton): `a -> NonEmpty a`
- [`cons`](non_empty.md#cons): `a -> NonEmpty a -> NonEmpty a`
- [`fromList`](non_empty.md#fromlist): `List a -> Option (NonEmpty a)`
- [`head`](non_empty.md#head): `NonEmpty a -> a`
- [`last`](non_empty.md#last): `NonEmpty a -> a`
- [`tail`](non_empty.md#tail): `NonEmpty a -> List a`
- [`reduce`](non_empty.md#reduce): `(a -> a -> <e> a) -> NonEmpty a -> <e> a`
- [`maximum`](non_empty.md#maximum): `Ord a => NonEmpty a -> a`
- [`minimum`](non_empty.md#minimum): `Ord a => NonEmpty a -> a`
- [`reverse`](non_empty.md#reverse): `NonEmpty a -> NonEmpty a`
- [`sort`](non_empty.md#sort): `Ord a => NonEmpty a -> NonEmpty a`
- [`sortBy`](non_empty.md#sortby): `(a -> a -> <e> Ordering) -> NonEmpty a -> <e> NonEmpty a`
- [`sortOn`](non_empty.md#sorton): `Ord b => (a -> <e> b) -> NonEmpty a -> <e> NonEmpty a`
- [`zip`](non_empty.md#zip): `NonEmpty a -> NonEmpty b -> NonEmpty (a, b)`
- [`groupBy`](non_empty.md#groupby): `(a -> a -> <e> Bool) -> List a -> <e> List (NonEmpty a)`
- [`group`](non_empty.md#group): `Eq a => List a -> List (NonEmpty a)`

### [`parser`](parser.md)

Building a parser for a text format out of smaller parsers.

- [`ParseError`](parser.md#parseerror): `data ParseError = ParseError { offset : Int, line : Int, column : Int, found : Option Char, expected : List String, messages : List String }`
- [`ParserE`](parser.md#parsere): `data ParserE (e : Effect) a  -- abstract: the constructors are not exported`
- [`Parser`](parser.md#parser-1): `type Parser a = ParserE <> a`
- [`run`](parser.md#run): `Parser a -> String -> Result ParseError a`
- [`satisfy`](parser.md#satisfy): `(Char -> Bool) -> Parser Char`
- [`char`](parser.md#char): `Char -> Parser Char`
- [`anyChar`](parser.md#anychar): `Parser Char`
- [`digit`](parser.md#digit): `Parser Char`
- [`string`](parser.md#string): `String -> Parser String`
- [`takeWhile`](parser.md#takewhile): `(Char -> Bool) -> Parser String`
- [`takeWhile1`](parser.md#takewhile1): `(Char -> Bool) -> Parser String`
- [`spaces`](parser.md#spaces): `Parser Unit`
- [`eof`](parser.md#eof): `Parser Unit`
- [`failWith`](parser.md#failwith): `String -> Parser a`
- [`orElse`](parser.md#orelse): `Parser a -> Parser a -> Parser a`
- [`choice`](parser.md#choice): `List (Parser a) -> Parser a`
- [`optional`](parser.md#optional): `Parser a -> Parser (Option a)`
- [`many`](parser.md#many): `Parser a -> Parser (List a)`
- [`some`](parser.md#some): `Parser a -> Parser (List a)`
- [`sepBy`](parser.md#sepby): `Parser a -> Parser s -> Parser (List a)`
- [`sepBy1`](parser.md#sepby1): `Parser a -> Parser s -> Parser (List a)`
- [`between`](parser.md#between): `Parser open -> Parser close -> Parser a -> Parser a`
- [`chain`](parser.md#chain): `Parser a -> Parser (a -> a -> a) -> Parser a`
- [`lookAhead`](parser.md#lookahead): `Parser a -> Parser a`
- [`notFollowedBy`](parser.md#notfollowedby): `Parser a -> Parser Unit`
- [`capture`](parser.md#capture): `Parser a -> Parser String`
- [`label`](parser.md#label): `String -> Parser a -> Parser a`
- [`attempt`](parser.md#attempt): `Parser a -> Parser a`
- [`recursive`](parser.md#recursive): `(Parser a -> Parser a) -> Parser a`

### [`path`](path.md)

File paths as text: joining them, taking them apart and simplifying them.

- [`dirname`](path.md#dirname): `String -> String`
- [`basename`](path.md#basename): `String -> String`
- [`extname`](path.md#extname): `String -> String`
- [`stem`](path.md#stem): `String -> String`
- [`hasExtension`](path.md#hasextension): `String -> String -> Bool`
- [`withExtension`](path.md#withextension): `String -> String -> String`
- [`join`](path.md#join): `String -> String -> String`
- [`joinAll`](path.md#joinall): `List String -> String`
- [`segments`](path.md#segments): `String -> List String`
- [`matchGlob`](path.md#matchglob): `String -> String -> Bool`
- [`isAbsolute`](path.md#isabsolute): `String -> Bool`
- [`stripPrefix`](path.md#stripprefix): `String -> String -> Option String`
- [`normalize`](path.md#normalize): `String -> String`

### [`percent`](percent.md)

Percent encoding for URI components.

- [`PercentError`](percent.md#percenterror): `data PercentError = MalformedEscape Int | InvalidUtf8`
- [`encode`](percent.md#encode): `Bytes -> String`
- [`encodeString`](percent.md#encodestring): `String -> String`
- [`decodeBytesWithin`](percent.md#decodebyteswithin): `Int -> Int -> Bytes -> Result PercentError Bytes`
- [`decode`](percent.md#decode): `String -> Result PercentError Bytes`
- [`decodeString`](percent.md#decodestring): `String -> Result PercentError String`

### [`process`](process.md)

Running other programs, to their end or alongside this one.

- [`PipeChoice`](process.md#pipechoice): `data PipeChoice = Piped | Null | Inherit | ToStdout`
- [`GroupChoice`](process.md#groupchoice): `data GroupChoice = SameGroup | OwnGroup`
- [`ProcessSignal`](process.md#processsignal): `data ProcessSignal = Terminate | Kill`
- [`WorkDir`](process.md#workdir): `data WorkDir  -- abstract: the constructors are not exported`
- [`rootDir`](process.md#rootdir): `WorkDir`
- [`ownDir`](process.md#owndir): `Unit -> <Env> WorkDir`
- [`workDirAt`](process.md#workdirat): `(dir : String) -> <FileRead dir> Result IoError WorkDir`
- [`workDirPath`](process.md#workdirpath): `WorkDir -> String`
- [`SpawnOptions`](process.md#spawnoptions): `data SpawnOptions = SpawnOptions { arguments : List String, workDir : WorkDir, environment : List (String, String), stdin : PipeChoice, stdout : PipeChoice, stderr : PipeChoice, group : GroupChoice }`
- [`spawnOptions`](process.md#spawnoptions-1): `SpawnOptions`
- [`ProcessOperation`](process.md#processoperation): `data ProcessOperation = Validate | Pipe | Fork | Chdir | ExecImage | Wait | Close | LaunchHandshake | Read | Write | StreamLookup`
- [`ProcessError`](process.md#processerror): `data ProcessError = InvalidSpawn String | SpawnFailed ProcessOperation IoError | ProcessClosed | StillRunning | WaitFailed IoError | CloseFailed IoError | Unsupported String | LaunchCancelled | InvalidIO String | StreamFailed ProcessOperation IoError | SubmissionQueueFull | ProcessBusy`
- [`OutputStream`](process.md#outputstream): `data OutputStream = ChildStdout | ChildStderr`
- [`ExitStatus`](process.md#exitstatus): `data ExitStatus = Exited Int | Signalled Int Bool`
- [`StartError`](process.md#starterror): `data StartError ticket = StartRejected ProcessError | StartCleanupPending ProcessError ticket`
- [`LaunchProgress`](process.md#launchprogress): `data LaunchProgress process = LaunchPending | LaunchStarted process | LaunchFailed ProcessError | LaunchAborted`
- [`launchPaths`](process.md#launchpaths): `String -> SpawnOptions -> ProcessError -> ProcessError`
- [`submit`](process.md#submit): `(program : String) -> SpawnOptions -> <Exec program> Result ProcessError (LaunchTicket program)`
- [`start`](process.md#start): `(program : String) -> SpawnOptions -> <Exec program> Result (StartError (LaunchTicket program)) (Process program)`
- [`retryStart`](process.md#retrystart): `LaunchTicket p -> <Exec p> Result (StartError (LaunchTicket p)) (Process p)`
- [`checkStart`](process.md#checkstart): `LaunchTicket p -> <Exec p> Result ProcessError (LaunchProgress (Process p))`
- [`abortStart`](process.md#abortstart): `LaunchTicket p -> <Exec p> Result ProcessError (LaunchProgress (Process p))`
- [`pollExit`](process.md#pollexit): `Process p -> <Exec p> Result ProcessError (Option ExitStatus)`
- [`closeStdin`](process.md#closestdin): `Process p -> <Exec p> Result ProcessError Unit`
- [`signal`](process.md#signal): `Process p -> ProcessSignal -> <Exec p> Result ProcessError Unit`
- [`dispose`](process.md#dispose): `Process p -> <Exec p> Result ProcessError Unit`
- [`outputStreamCode`](process.md#outputstreamcode): `OutputStream -> Int`
- [`tryRead`](process.md#tryread): `Process p -> OutputStream -> Int -> <Exec p> Result ProcessError (Option Bytes)`
- [`tryWrite`](process.md#trywrite): `Process p -> Bytes -> Int -> Int -> <Exec p> Result ProcessError (Option Int)`
- [`streamFd`](process.md#streamfd): `Process p -> Int -> <Exec p> Result ProcessError Int`
- [`exitFd`](process.md#exitfd): `Process p -> <Exec p> Result ProcessError Int`
- [`pid`](process.md#pid): `Process p -> <Exec p> Result ProcessError Int`
- [`RunOptions`](process.md#runoptions): `data RunOptions = RunOptions { arguments : List String, workDir : WorkDir, environment : List (String, String), input : Option Bytes, timeoutMs : Option Int, outputLimit : Option Int, mergeStderr : Bool }`
- [`runOptions`](process.md#runoptions-1): `RunOptions`
- [`inheritOptions`](process.md#inheritoptions): `Unit -> <Env> RunOptions`
- [`RunEnd`](process.md#runend): `data RunEnd = Ended ExitStatus | TimedOut ExitStatus | OutputLimited ExitStatus`
- [`RunResult`](process.md#runresult): `data RunResult text = RunResult { outcome : RunEnd, out : text, err : text }`
- [`runBytes`](process.md#runbytes): `(program : String) -> RunOptions -> <Exec program, Clock> Result ProcessError (RunResult Bytes)`
- [`runStreaming`](process.md#runstreaming): `(program : String) -> RunOptions -> (OutputStream -> Bytes -> <e> Unit) -> <Exec program, Clock | e> Result ProcessError RunEnd`
- [`run`](process.md#run): `(program : String) -> RunOptions -> <Exec program, Clock> Result ProcessError (RunResult String)`
- [`runAttached`](process.md#runattached): `(program : String) -> RunOptions -> <Exec program, Clock> Result ProcessError RunEnd`

### [`process_async`](process_async.md)

Child processes under the async scheduler: reads, writes, waits and launches that park the task until they finish, a deadline passes, or they are cancelled.

- [`ReadResult`](process_async.md#readresult): `data ReadResult = Read Bytes | EndOfStream | ReadTimedOut | ReadCancelled`
- [`DrainResult`](process_async.md#drainresult): `data DrainResult = Drained Bytes | DrainLimited Bytes | DrainTimedOut Bytes | DrainCancelled Bytes`
- [`WriteResult`](process_async.md#writeresult): `data WriteResult = Written Int | WriteTimedOut Int | WriteCancelled Int`
- [`WaitResult`](process_async.md#waitresult): `data WaitResult = ChildExited ExitStatus | WaitTimedOut | WaitCancelled`
- [`readUntil`](process_async.md#readuntil): `Process p -> OutputStream -> Int -> Deadline -> CancelToken -> Async <Clock, Exec p | e> (Result ProcessError ReadResult)`
- [`writeUntil`](process_async.md#writeuntil): `Process p -> Bytes -> Deadline -> CancelToken -> Async <Clock, Exec p | e> (Result (ProcessError, Int) WriteResult)`
- [`drainUntil`](process_async.md#drainuntil): `Process p -> OutputStream -> Option Int -> Deadline -> CancelToken -> Async <Clock, Exec p | e> (Result ProcessError DrainResult)`
- [`waitUntil`](process_async.md#waituntil): `Process p -> Deadline -> CancelToken -> Async <Clock, Exec p | e> (Result ProcessError WaitResult)`
- [`LaunchStop`](process_async.md#launchstop): `data LaunchStop ticket = LaunchStopped | LaunchCleanupPending ticket (Option ProcessError) | LaunchCleanupFailed ProcessError`
- [`StartResult`](process_async.md#startresult): `data StartResult process ticket = Started process | StartTimedOut (LaunchStop ticket) | StartCancelled (LaunchStop ticket)`
- [`startUntil`](process_async.md#startuntil): `(program : String) -> SpawnOptions -> Deadline -> CancelToken -> Async <Clock, Exec program | e> (Result (StartError (LaunchTicket program)) (StartResult (Process program) (LaunchTicket program)))`
- [`StopResult`](process_async.md#stopresult): `data StopResult = Stopped ExitStatus | Killed ExitStatus | KillTimedOut`
- [`terminateUntil`](process_async.md#terminateuntil): `Process p -> Duration -> Deadline -> Async <Clock, Exec p | e> (Result ProcessError StopResult)`

### [`random`](random.md)

Random values: integers and floats in a range, choices, shuffles and samples from the seeded stream, and bytes from the operating system's entropy.

- [`intBetween`](random.md#intbetween): `Int -> Int -> <Rand> Int`
- [`float`](random.md#float): `Unit -> <Rand> Float`
- [`floatBetween`](random.md#floatbetween): `Float -> Float -> <Rand> Float`
- [`bool`](random.md#bool): `Unit -> <Rand> Bool`
- [`choice`](random.md#choice): `List a -> <Rand> Option a`
- [`shuffle`](random.md#shuffle): `List a -> <Rand> List a`
- [`sample`](random.md#sample): `Int -> List a -> <Rand> List a`
- [`bytes`](random.md#bytes): `Int -> <Rand> Bytes`
- [`secureBytes`](random.md#securebytes): `Int -> <Rand> Bytes`
- [`secureToken`](random.md#securetoken): `Int -> <Rand> String`

### [`random.generator`](random.generator.md)

Random values without effects: each call takes a generator and returns a value and the next generator.

- [`Generator`](random.generator.md#generator): `data Generator  -- abstract: the constructors are not exported`
- [`fromSeed`](random.generator.md#fromseed): `Int -> Generator`
- [`split`](random.generator.md#split): `Generator -> (Generator, Generator)`
- [`intBetween`](random.generator.md#intbetween): `Int -> Int -> Generator -> (Int, Generator)`
- [`float`](random.generator.md#float): `Generator -> (Float, Generator)`
- [`floatBetween`](random.generator.md#floatbetween): `Float -> Float -> Generator -> (Float, Generator)`
- [`bool`](random.generator.md#bool): `Generator -> (Bool, Generator)`
- [`choice`](random.generator.md#choice): `List a -> Generator -> (Option a, Generator)`
- [`shuffle`](random.generator.md#shuffle): `List a -> Generator -> (List a, Generator)`
- [`sample`](random.generator.md#sample): `Int -> List a -> Generator -> (List a, Generator)`
- [`bytes`](random.generator.md#bytes): `Int -> Generator -> (Bytes, Generator)`

### [`regex`](regex.md)

Regular expressions, matched in linear time.

- [`Regex`](regex.md#regex-1): `data Regex  -- abstract: the constructors are not exported`
- [`RegexError`](regex.md#regexerror): `data RegexError = RegexError { message : String, position : Int }`
- [`Group`](regex.md#group): `data Group = Group { start : Int, end : Int, text : String }`
- [`Match`](regex.md#match): `data Match = Match { start : Int, end : Int, text : String, groups : List (Option Group) }`
- [`compile`](regex.md#compile): `String -> Result RegexError Regex`
- [`compileOrPanic`](regex.md#compileorpanic): `String -> Regex`
- [`source`](regex.md#source): `Regex -> String`
- [`escape`](regex.md#escape): `String -> String`
- [`isMatch`](regex.md#ismatch): `Regex -> String -> Bool`
- [`isFullMatch`](regex.md#isfullmatch): `Regex -> String -> Bool`
- [`find`](regex.md#find): `Regex -> String -> Option Match`
- [`findFrom`](regex.md#findfrom): `Int -> Regex -> String -> Option Match`
- [`fullMatch`](regex.md#fullmatch): `Regex -> String -> Option Match`
- [`findAll`](regex.md#findall): `Regex -> String -> List Match`
- [`isFullMatchBytes`](regex.md#isfullmatchbytes): `Int -> Int -> Regex -> Bytes -> Bool`
- [`findBytes`](regex.md#findbytes): `Int -> Int -> Regex -> Bytes -> Option Match`
- [`findBytesFrom`](regex.md#findbytesfrom): `Int -> Int -> Int -> Regex -> Bytes -> Option Match`
- [`findAllBytes`](regex.md#findallbytes): `Int -> Int -> Regex -> Bytes -> List Match`
- [`replaceFirst`](regex.md#replacefirst): `Regex -> String -> String -> String`
- [`replaceAll`](regex.md#replaceall): `Regex -> String -> String -> String`
- [`replaceAllWith`](regex.md#replaceallwith): `Regex -> (Match -> <e> String) -> String -> <e> String`
- [`split`](regex.md#split): `Regex -> String -> List String`

### [`runtime`](runtime.md)

The functions built into the runtime: output, input, files, text and math.

- [`putStr`](runtime.md#putstr): `String -> <Stdout> Unit`
- [`putStrLn`](runtime.md#putstrln): `String -> <Stdout> Unit`
- [`ePutStr`](runtime.md#eputstr): `String -> <Stderr> Unit`
- [`ePutStrLn`](runtime.md#eputstrln): `String -> <Stderr> Unit`
- [`flushStdout`](runtime.md#flushstdout): `Unit -> <Stdout> Unit`
- [`readLine`](runtime.md#readline): `Unit -> <Stdin> String`
- [`readLineOpt`](runtime.md#readlineopt): `Unit -> <Stdin> Option String`
- [`readAll`](runtime.md#readall): `Unit -> <Stdin> String`
- [`readAllBytes`](runtime.md#readallbytes): `Unit -> <Stdin> Array Int`
- [`readExactly`](runtime.md#readexactly): `Int -> <Stdin> Option String`
- [`Ref`](runtime.md#ref): `a -> Ref a`
- [`readFile`](runtime.md#readfile): `(path : String) -> <FileRead path> Result String String`
- [`copyFileRaw`](runtime.md#copyfileraw): `(src : String) -> (dst : String) -> <FileRead src, FileWrite dst> Result String Unit`
- [`readFileBytes`](runtime.md#readfilebytes): `(path : String) -> <FileRead path> Result String (Array Int)`
- [`writeFile`](runtime.md#writefile): `(path : String) -> String -> <FileWrite path> Result String Unit`
- [`writeFileBytes`](runtime.md#writefilebytes): `(path : String) -> Array Int -> <FileWrite path> Result String Unit`
- [`writeFileMode`](runtime.md#writefilemode): `(path : String) -> Int -> String -> <FileWrite path> Result String Unit`
- [`appendFile`](runtime.md#appendfile): `(path : String) -> String -> <FileWrite path> Result String Unit`
- [`appendFileExceptStdout`](runtime.md#appendfileexceptstdout): `(path : String) -> String -> <FileWrite path> Result String Unit`
- [`fileExists`](runtime.md#fileexists): `(path : String) -> <FileRead path> Bool`
- [`pathEntryExists`](runtime.md#pathentryexists): `(path : String) -> <FileRead path> Bool`
- [`fileMode`](runtime.md#filemode): `(path : String) -> <FileRead path> Result String Int`
- [`canonicalizePath`](runtime.md#canonicalizepath): `(path : String) -> <FileRead path> Result String String`
- [`listDir`](runtime.md#listdir): `(path : String) -> <FileRead path> Result String (List String)`
- [`makeDir`](runtime.md#makedir): `(path : String) -> <FileWrite path> Result String Unit`
- [`removeFile`](runtime.md#removefile): `(path : String) -> <FileWrite path> Result String Unit`
- [`rename`](runtime.md#rename): `(src : String) -> (dst : String) -> <FileWrite src, FileWrite dst> Result String Unit`
- [`renameLink`](runtime.md#renamelink): `(src : String) -> (dst : String) -> <FileWrite src, FileWrite dst, FileLink> Result String Unit`
- [`fsync`](runtime.md#fsync): `(path : String) -> <FileWrite path> Result String Unit`
- [`removeDir`](runtime.md#removedir): `(path : String) -> <FileWrite path> Result String Unit`
- [`statFile`](runtime.md#statfile): `(path : String) -> <FileRead path> Result String (Int, Bool, Bool, Float)`
- [`isSymlink`](runtime.md#issymlink): `(path : String) -> <FileRead path> Result String Bool`
- [`setFileMode`](runtime.md#setfilemode): `(path : String) -> Int -> <FileWrite path> Result String Unit`
- [`makeTempDir`](runtime.md#maketempdir): `(prefix : String) -> <FileWrite> Result String String`
- [`readLink`](runtime.md#readlink): `(path : String) -> <FileRead path> Result String String`
- [`createSymlink`](runtime.md#createsymlink): `(target : String) -> (path : String) -> <FileWrite path, FileLink> Result String Unit`
- [`setModifiedTime`](runtime.md#setmodifiedtime): `(path : String) -> Float -> <FileWrite path> Result String Unit`
- [`args`](runtime.md#args): `Unit -> List String`
- [`getEnv`](runtime.md#getenv): `(name : String) -> <Env name> Option String`
- [`executablePath`](runtime.md#executablepath): `Unit -> <Env> String`
- [`currentDir`](runtime.md#currentdir): `Unit -> <Env> Result String String`
- [`environment`](runtime.md#environment): `Unit -> <Env> List (String, String)`
- [`buildTarget`](runtime.md#buildtarget): `Unit -> String`
- [`processIdRaw`](runtime.md#processidraw): `Unit -> <Env> Int`
- [`hostNameRaw`](runtime.md#hostnameraw): `Unit -> <Env> String`
- [`cpuCountRaw`](runtime.md#cpucountraw): `Unit -> <Env> Int`
- [`runCommand`](runtime.md#runcommand): `(program : String) -> List String -> <Exec program> Result String (Int, String, String)`
- [`runCommandBatch`](runtime.md#runcommandbatch): `(program : String) -> Int -> List (List String) -> <Exec program> List (Result String (Int, String, String))`
- [`exit`](runtime.md#exit): `Int -> a`
- [`panic`](runtime.md#panic): `String -> a`
- [`netResolve`](runtime.md#netresolve): `(host : String) -> <Net host> Result String (List String)`
- [`netTcpConnect`](runtime.md#nettcpconnect): `(host : String) -> Int -> <Net host> Result String (Socket host)`
- [`netTcpListen`](runtime.md#nettcplisten): `(host : String) -> Int -> <Net host> Result String (ListenSocket host)`
- [`netListenPort`](runtime.md#netlistenport): `ListenSocket a -> <Net a> Result String Int`
- [`netTcpAccept`](runtime.md#nettcpaccept): `ListenSocket a -> <Net a> Result String (Socket a)`
- [`netSend`](runtime.md#netsend): `Socket h -> Array Int -> <Net h> Result String Int`
- [`netSendFrom`](runtime.md#netsendfrom): `Socket h -> Array Int -> Int -> <Net h> Result String Int`
- [`netRecv`](runtime.md#netrecv): `Socket h -> Int -> <Net h> Result String (Array Int)`
- [`netShutdown`](runtime.md#netshutdown): `Socket h -> Int -> <Net h> Result String Unit`
- [`netClose`](runtime.md#netclose): `Socket h -> <Net h> Result String Unit`
- [`netCloseListener`](runtime.md#netcloselistener): `ListenSocket a -> <Net a> Result String Unit`
- [`netSetTimeout`](runtime.md#netsettimeout): `Socket h -> Int -> <Net h> Result String Unit`
- [`socketFd`](runtime.md#socketfd): `Socket h -> Int`
- [`listenSocketFd`](runtime.md#listensocketfd): `ListenSocket a -> Int`
- [`ioPoll`](runtime.md#iopoll): `Array Int -> Array Int -> Int -> <Clock> Result String (Array Int)`
- [`netSetNonblock`](runtime.md#netsetnonblock): `Socket h -> Bool -> <Net h> Result String Unit`
- [`netSetNonblockListener`](runtime.md#netsetnonblocklistener): `ListenSocket a -> Bool -> <Net a> Result String Unit`
- [`netTryAccept`](runtime.md#nettryaccept): `ListenSocket a -> <Net a> Result String (Option (Socket a))`
- [`netConnectStart`](runtime.md#netconnectstart): `(host : String) -> Int -> <Net host> Result String (Socket host)`
- [`netConnectCheck`](runtime.md#netconnectcheck): `Socket h -> <Net h> Result String (Option Unit)`
- [`netTryRecv`](runtime.md#nettryrecv): `Socket h -> Int -> <Net h> Result String (Option (Array Int))`
- [`netTryRecvBytes`](runtime.md#nettryrecvbytes): `Socket h -> Int -> <Net h> Result String (Option ByteBlock)`
- [`netTrySend`](runtime.md#nettrysend): `Socket h -> Array Int -> <Net h> Result String (Option Int)`
- [`netTrySendFrom`](runtime.md#nettrysendfrom): `Socket h -> Array Int -> Int -> <Net h> Result String (Option Int)`
- [`netSendBytesFrom`](runtime.md#netsendbytesfrom): `Socket h -> ByteBlock -> Int -> Int -> <Net h> Result String Int`
- [`netTrySendBytesFrom`](runtime.md#nettrysendbytesfrom): `Socket h -> ByteBlock -> Int -> Int -> <Net h> Result String (Option Int)`
- [`wallTimeSec`](runtime.md#walltimesec): `Unit -> <Clock> Float`
- [`monotonicSec`](runtime.md#monotonicsec): `Unit -> <Clock> Float`
- [`sleepMs`](runtime.md#sleepms): `Int -> <Clock> Unit`
- [`fetchText`](runtime.md#fetchtext): `(url : String) -> <Net url> Result String String`
- [`allocBytes`](runtime.md#allocbytes): `Unit -> <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout> Float`
- [`randomInt`](runtime.md#randomint): `Int -> Int -> <Rand> Int`
- [`randomBool`](runtime.md#randombool): `Unit -> <Rand> Bool`
- [`randomFloat`](runtime.md#randomfloat): `Unit -> <Rand> Float`
- [`randomChar`](runtime.md#randomchar): `Unit -> <Rand> Char`
- [`setSeed`](runtime.md#setseed): `Int -> <Rand> Unit`
- [`randomState`](runtime.md#randomstate): `Unit -> <Rand> U64`
- [`restoreRandomState`](runtime.md#restorerandomstate): `U64 -> <Rand> Unit`
- [`osEntropyBytes`](runtime.md#osentropybytes): `Int -> <Rand> Array Int`
- [`hashInt`](runtime.md#hashint): `Int -> Int`
- [`hashFloat`](runtime.md#hashfloat): `Float -> Int`
- [`hashString`](runtime.md#hashstring): `String -> Int`
- [`hashStringHex`](runtime.md#hashstringhex): `String -> String`
- [`hashFile`](runtime.md#hashfile): `(path : String) -> <FileRead path> Result String String`
- [`hashChar`](runtime.md#hashchar): `Char -> Int`
- [`hashBool`](runtime.md#hashbool): `Bool -> Int`
- [`pi`](runtime.md#pi): `Float`
- [`e`](runtime.md#e): `Float`
- [`intMinBound`](runtime.md#intminbound): `Int`
- [`intMaxBound`](runtime.md#intmaxbound): `Int`
- [`charMinBound`](runtime.md#charminbound): `Char`
- [`charMaxBound`](runtime.md#charmaxbound): `Char`
- [`intToFloat`](runtime.md#inttofloat): `Int -> Float`
- [`floatToInt`](runtime.md#floattoint): `Float -> Int`
- [`floatRem`](runtime.md#floatrem): `Float -> Float -> Float`
- [`bitAnd`](runtime.md#bitand): `Int -> Int -> Int`
- [`bitOr`](runtime.md#bitor): `Int -> Int -> Int`
- [`bitXor`](runtime.md#bitxor): `Int -> Int -> Int`
- [`shiftLeft`](runtime.md#shiftleft): `Int -> Int -> Int`
- [`shiftRight`](runtime.md#shiftright): `Int -> Int -> Int`
- [`bitNot`](runtime.md#bitnot): `Int -> Int`
- [`sqrt`](runtime.md#sqrt): `Float -> Float`
- [`cbrt`](runtime.md#cbrt): `Float -> Float`
- [`exp`](runtime.md#exp): `Float -> Float`
- [`log`](runtime.md#log): `Float -> Float`
- [`log2`](runtime.md#log2): `Float -> Float`
- [`log10`](runtime.md#log10): `Float -> Float`
- [`sin`](runtime.md#sin): `Float -> Float`
- [`cos`](runtime.md#cos): `Float -> Float`
- [`tan`](runtime.md#tan): `Float -> Float`
- [`asin`](runtime.md#asin): `Float -> Float`
- [`acos`](runtime.md#acos): `Float -> Float`
- [`atan`](runtime.md#atan): `Float -> Float`
- [`sinh`](runtime.md#sinh): `Float -> Float`
- [`cosh`](runtime.md#cosh): `Float -> Float`
- [`tanh`](runtime.md#tanh): `Float -> Float`
- [`floor`](runtime.md#floor): `Float -> Float`
- [`ceil`](runtime.md#ceil): `Float -> Float`
- [`round`](runtime.md#round): `Float -> Float`
- [`trunc`](runtime.md#trunc): `Float -> Float`
- [`pow`](runtime.md#pow): `Float -> Float -> Float`
- [`atan2`](runtime.md#atan2): `Float -> Float -> Float`
- [`hypot`](runtime.md#hypot): `Float -> Float -> Float`
- [`intBitsToFloat`](runtime.md#intbitstofloat): `Int -> Float`
- [`floatToBytes64`](runtime.md#floattobytes64): `Float -> Array Int`
- [`intToString`](runtime.md#inttostring): `Int -> String`
- [`floatToString`](runtime.md#floattostring): `Float -> String`
- [`floatToFixed`](runtime.md#floattofixed): `Int -> Float -> String`
- [`floatToSignificant`](runtime.md#floattosignificant): `Int -> Float -> String`
- [`arrayLength`](runtime.md#arraylength): `Array a -> Int`
- [`arrayMake`](runtime.md#arraymake): `Int -> a -> Array a`
- [`arrayMakeWith`](runtime.md#arraymakewith): `Int -> (Int -> <e> a) -> <e> Array a`
- [`arrayCopy`](runtime.md#arraycopy): `Array a -> Array a`
- [`arrayFromList`](runtime.md#arrayfromlist): `List a -> Array a`
- [`byteBlockLength`](runtime.md#byteblocklength): `ByteBlock -> Int`
- [`byteBlockToIntArray`](runtime.md#byteblocktointarray): `ByteBlock -> Array Int`
- [`byteBlockFromString`](runtime.md#byteblockfromstring): `String -> ByteBlock`
- [`stringToChars`](runtime.md#stringtochars): `String -> Array Char`
- [`stringFromChars`](runtime.md#stringfromchars): `Array Char -> String`
- [`stringToUtf8Bytes`](runtime.md#stringtoutf8bytes): `String -> Array Int`
- [`stringFromUtf8Bytes`](runtime.md#stringfromutf8bytes): `Array Int -> String`
- [`charToStr`](runtime.md#chartostr): `Char -> String`
- [`charCode`](runtime.md#charcode): `Char -> Int`
- [`charFromCode`](runtime.md#charfromcode): `Int -> Option Char`
- [`stringLength`](runtime.md#stringlength): `String -> Int`
- [`stringByteLength`](runtime.md#stringbytelength): `String -> Int`
- [`stringSlice`](runtime.md#stringslice): `Int -> Int -> String -> String`
- [`stringConcat`](runtime.md#stringconcat): `List String -> String`
- [`stringIndexOf`](runtime.md#stringindexof): `String -> String -> Option Int`
- [`stringStartsWith`](runtime.md#stringstartswith): `String -> String -> Bool`
- [`stringEndsWith`](runtime.md#stringendswith): `String -> String -> Bool`
- [`stringCountOccurrences`](runtime.md#stringcountoccurrences): `String -> String -> Int`
- [`stringLastIndexOf`](runtime.md#stringlastindexof): `String -> String -> Option Int`
- [`stringToInt`](runtime.md#stringtoint): `String -> Option Int`
- [`stringJoin`](runtime.md#stringjoin): `String -> List String -> String`
- [`stringReverse`](runtime.md#stringreverse): `String -> String`
- [`stringCompare`](runtime.md#stringcompare): `String -> String -> Ordering`
- [`stringToFloat`](runtime.md#stringtofloat): `String -> Option Float`
- [`charIsAlpha`](runtime.md#charisalpha): `Char -> Bool`
- [`charIsSpace`](runtime.md#charisspace): `Char -> Bool`
- [`charIsUpper`](runtime.md#charisupper): `Char -> Bool`
- [`charIsLower`](runtime.md#charislower): `Char -> Bool`
- [`charIsPunct`](runtime.md#charispunct): `Char -> Bool`
- [`charToUpper`](runtime.md#chartoupper): `Char -> Char`
- [`charToLower`](runtime.md#chartolower): `Char -> Char`
- [`stringToUpper`](runtime.md#stringtoupper): `String -> String`
- [`stringToLower`](runtime.md#stringtolower): `String -> String`
- [`processRetryStartRaw`](runtime.md#processretrystartraw): `LaunchTicket p -> <Exec p> Result (Int, Int, String, Option (LaunchTicket p)) (Process p)`
- [`processCheckStartRaw`](runtime.md#processcheckstartraw): `LaunchTicket p -> <Exec p> Result (Int, Int, String) (Int, Option (Process p), Option (Int, Int, String))`
- [`processAbortStartRaw`](runtime.md#processabortstartraw): `LaunchTicket p -> <Exec p> Result (Int, Int, String) (Int, Option (Process p), Option (Int, Int, String))`
- [`processPollExitRaw`](runtime.md#processpollexitraw): `Process p -> <Exec p> Result (Int, Int, String) (Option (Int, Int, Bool))`
- [`processCloseStdinRaw`](runtime.md#processclosestdinraw): `Process p -> <Exec p> Result (Int, Int, String) Unit`
- [`processDisposeRaw`](runtime.md#processdisposeraw): `Process p -> <Exec p> Result (Int, Int, String) Unit`
- [`processSignalRaw`](runtime.md#processsignalraw): `Process p -> Int -> <Exec p> Result (Int, Int, String) Unit`
- [`processTryReadRaw`](runtime.md#processtryreadraw): `Process p -> Int -> Int -> <Exec p> Result (Int, Int, String) (Option ByteBlock)`
- [`processTryWriteRaw`](runtime.md#processtrywriteraw): `Process p -> ByteBlock -> Int -> Int -> <Exec p> Result (Int, Int, String) (Option Int)`
- [`processStreamFdRaw`](runtime.md#processstreamfdraw): `Process p -> Int -> <Exec p> Result (Int, Int, String) Int`
- [`processPidRaw`](runtime.md#processpidraw): `Process p -> <Exec p> Result (Int, Int, String) Int`
- [`StdioToken`](runtime.md#stdiotoken): `extern data StdioToken`
- [`stdioOpenRaw`](runtime.md#stdioopenraw): `Unit -> <Signal, Stderr, Stdin, Stdout> Result (Int, Int, String) StdioToken`
- [`stdioTryReadRaw`](runtime.md#stdiotryreadraw): `StdioToken -> Int -> <Stdin> Result (Int, Int, String) (Option ByteBlock)`
- [`stdioTryWriteRaw`](runtime.md#stdiotrywriteraw): `StdioToken -> ByteBlock -> Int -> Int -> <Stdout> Result (Int, Int, String) (Option Int)`
- [`stdioFdRaw`](runtime.md#stdiofdraw): `StdioToken -> Int -> <Stdin, Stdout> Result (Int, Int, String) Int`
- [`stdioReleaseRaw`](runtime.md#stdioreleaseraw): `StdioToken -> <Stdin, Stdout> Result (Int, Int, String) Unit`

### [`seq`](seq.md)

Lazy, reusable sequences of values.

- [`Seq`](seq.md#seq-1): `data Seq a  -- abstract: the constructors are not exported`
- [`unfold`](seq.md#unfold): `(s -> Option (a, s)) -> s -> Seq a`
- [`fromList`](seq.md#fromlist): `List a -> Seq a`
- [`range`](seq.md#range): `Int -> Int -> Seq Int`
- [`iterate`](seq.md#iterate): `(a -> a) -> a -> Seq a`
- [`repeat`](seq.md#repeat): `a -> Seq a`
- [`cycle`](seq.md#cycle): `Seq a -> Seq a`
- [`next`](seq.md#next): `Seq a -> Option (a, Seq a)`
- [`map`](seq.md#map): `(a -> b) -> Seq a -> Seq b`
- [`filter`](seq.md#filter): `(a -> Bool) -> Seq a -> Seq a`
- [`take`](seq.md#take): `Int -> Seq a -> Seq a`
- [`drop`](seq.md#drop): `Int -> Seq a -> Seq a`
- [`takeWhile`](seq.md#takewhile): `(a -> Bool) -> Seq a -> Seq a`
- [`dropWhile`](seq.md#dropwhile): `(a -> Bool) -> Seq a -> Seq a`
- [`zip`](seq.md#zip): `Seq a -> Seq b -> Seq (a, b)`
- [`indexed`](seq.md#indexed): `Seq a -> Seq (Int, a)`
- [`scan`](seq.md#scan): `(b -> a -> b) -> b -> Seq a -> Seq b`
- [`chunks`](seq.md#chunks): `Int -> Seq a -> Seq (List a)`
- [`flatMap`](seq.md#flatmap): `(a -> Seq b) -> Seq a -> Seq b`
- [`toList`](seq.md#tolist): `Seq a -> List a`
- [`fold`](seq.md#fold): `(b -> a -> <e> b) -> b -> Seq a -> <e> b`
- [`find`](seq.md#find): `(a -> <e> Bool) -> Seq a -> <e> Option a`

### [`set`](set.md)

An immutable set of distinct elements, ordered by `Ord`.

- [`Set`](set.md#set-1): `data Set a  -- abstract: the constructors are not exported`
- [`empty`](set.md#empty): `Set a`
- [`singleton`](set.md#singleton): `a -> Set a`
- [`fromList`](set.md#fromlist): `Ord a => List a -> Set a`
- [`size`](set.md#size): `Set a -> Int`
- [`has`](set.md#has): `Ord a => a -> Set a -> Bool`
- [`insert`](set.md#insert): `Ord a => a -> Set a -> Set a`
- [`delete`](set.md#delete): `Ord a => a -> Set a -> Set a`
- [`minView`](set.md#minview): `Set a -> Option (a, Set a)`
- [`maxView`](set.md#maxview): `Set a -> Option (a, Set a)`
- [`getMin`](set.md#getmin): `Set a -> Option a`
- [`getMax`](set.md#getmax): `Set a -> Option a`
- [`deleteMin`](set.md#deletemin): `Set a -> Set a`
- [`deleteMax`](set.md#deletemax): `Set a -> Set a`
- [`toSeq`](set.md#toseq): `Set a -> Seq a`
- [`toSeqFrom`](set.md#toseqfrom): `Ord a => a -> Set a -> Seq a`
- [`split`](set.md#split): `Ord a => a -> Set a -> (Set a, Bool, Set a)`
- [`getBelow`](set.md#getbelow): `Ord a => a -> Set a -> Option a`
- [`getAtMost`](set.md#getatmost): `Ord a => a -> Set a -> Option a`
- [`getAtLeast`](set.md#getatleast): `Ord a => a -> Set a -> Option a`
- [`getAbove`](set.md#getabove): `Ord a => a -> Set a -> Option a`
- [`filter`](set.md#filter): `(a -> <e> Bool) -> Set a -> <e> Set a`
- [`map`](set.md#map): `Ord b => (a -> <e> b) -> Set a -> <e> Set b`
- [`partition`](set.md#partition): `Ord a => (a -> <e> Bool) -> Set a -> <e> (Set a, Set a)`
- [`union`](set.md#union): `Ord a => Set a -> Set a -> Set a`
- [`intersection`](set.md#intersection): `Ord a => Set a -> Set a -> Set a`
- [`unions`](set.md#unions): `Ord a => List (Set a) -> Set a`
- [`difference`](set.md#difference): `Ord a => Set a -> Set a -> Set a`
- [`symmetricDifference`](set.md#symmetricdifference): `Ord a => Set a -> Set a -> Set a`
- [`isDisjoint`](set.md#isdisjoint): `Ord a => Set a -> Set a -> Bool`
- [`isSubsetOf`](set.md#issubsetof): `Ord a => Set a -> Set a -> Bool`
- [`wellFormed`](set.md#wellformed): `Ord a => Set a -> Bool`

### [`signal`](signal.md)

Handling signals, such as the one Ctrl-C sends, so that a program can clean up before it ends.

- [`Signal`](signal.md#signal-1): `data Signal = Hangup | Interrupt | Terminate | User1 | User2 | WindowChange`
- [`Watch`](signal.md#watch): `data Watch  -- abstract: the constructors are not exported`
- [`withCancel`](signal.md#withcancel): `List Signal -> (CancelToken -> Async <Clock, Signal | e> (Result IoError a)) -> Async <Clock, Signal | e> (Result IoError a)`
- [`withWatch`](signal.md#withwatch): `List Signal -> (Watch -> Async <Clock, Signal | e> (Result IoError a)) -> Async <Clock, Signal | e> (Result IoError a)`
- [`next`](signal.md#next): `Watch -> Async <Clock, Signal | e> (Option Signal)`

### [`stdio_async`](stdio_async.md)

The program's own standard input and output as a byte channel, for the async scheduler.

- [`Stdio`](stdio_async.md#stdio): `data Stdio  -- abstract: the constructors are not exported`
- [`StdioError`](stdio_async.md#stdioerror): `data StdioError = StdioUnsupported String | StdioBusy | StdioClosed | StdioInvalid String | StdioFailed Int String`
- [`open`](stdio_async.md#open): `Unit -> <Signal, Stderr, Stdin, Stdout> Result StdioError Stdio`
- [`release`](stdio_async.md#release): `Stdio -> <Stdin, Stdout> Result StdioError Unit`
- [`readUntil`](stdio_async.md#readuntil): `Stdio -> Int -> Deadline -> CancelToken -> Async <Clock, Stdin | e> (Result StdioError ReadResult)`
- [`writeUntil`](stdio_async.md#writeuntil): `Stdio -> Bytes -> Deadline -> CancelToken -> Async <Clock, Stdout | e> (Result (StdioError, Int) WriteResult)`

### [`string`](string.md)

Operations on text: splitting, joining, searching, replacing and trimming.

- [`fromChar`](string.md#fromchar): `Char -> String`
- [`toChars`](string.md#tochars): `String -> Array Char`
- [`fromChars`](string.md#fromchars): `List Char -> String`
- [`toUtf8`](string.md#toutf8): `String -> Array Int`
- [`fromUtf8`](string.md#fromutf8): `Array Int -> String`
- [`length`](string.md#length): `String -> Int`
- [`byteLength`](string.md#bytelength): `String -> Int`
- [`startsWith`](string.md#startswith): `String -> String -> Bool`
- [`endsWith`](string.md#endswith): `String -> String -> Bool`
- [`stripPrefix`](string.md#stripprefix): `String -> String -> Option String`
- [`stripSuffix`](string.md#stripsuffix): `String -> String -> Option String`
- [`contains`](string.md#contains): `String -> String -> Bool`
- [`indexOf`](string.md#indexof): `String -> String -> Option Int`
- [`lastIndexOf`](string.md#lastindexof): `String -> String -> Option Int`
- [`countOccurrences`](string.md#countoccurrences): `String -> String -> Int`
- [`indexOfFrom`](string.md#indexoffrom): `Int -> String -> String -> Option Int`
- [`indicesOf`](string.md#indicesof): `String -> String -> List Int`
- [`prepend`](string.md#prepend): `String -> String -> String`
- [`concat`](string.md#concat): `List String -> String`
- [`join`](string.md#join): `String -> List String -> String`
- [`repeat`](string.md#repeat): `Int -> String -> String`
- [`reverse`](string.md#reverse): `String -> String`
- [`trimLeft`](string.md#trimleft): `String -> String`
- [`trimRight`](string.md#trimright): `String -> String`
- [`trim`](string.md#trim): `String -> String`
- [`trimAscii`](string.md#trimascii): `String -> String`
- [`toUpper`](string.md#toupper): `String -> String`
- [`toUpperAscii`](string.md#toupperascii): `String -> String`
- [`toLower`](string.md#tolower): `String -> String`
- [`toLowerAscii`](string.md#tolowerascii): `String -> String`
- [`equalsIgnoreCaseAscii`](string.md#equalsignorecaseascii): `String -> String -> Bool`
- [`asciiLowerCode`](string.md#asciilowercode): `Int -> Int`
- [`capitalize`](string.md#capitalize): `String -> String`
- [`replaceFirst`](string.md#replacefirst): `String -> String -> String -> String`
- [`replaceOnce`](string.md#replaceonce): `String -> String -> String -> Result String String`
- [`replaceExactly`](string.md#replaceexactly): `Int -> String -> String -> String -> Result String String`
- [`replaceWordExactly`](string.md#replacewordexactly): `Int -> String -> String -> String -> Result String String`
- [`replaceLines`](string.md#replacelines): `Int -> Int -> String -> String -> String -> Result String String`
- [`replaceEach`](string.md#replaceeach): `List (String, String) -> String -> Result String String`
- [`insertAfter`](string.md#insertafter): `String -> String -> String -> Result String String`
- [`insertBefore`](string.md#insertbefore): `String -> String -> String -> Result String String`
- [`cutBetween`](string.md#cutbetween): `String -> String -> String -> Result String (String, String, String)`
- [`splitOnce`](string.md#splitonce): `String -> String -> Option (String, String)`
- [`replaceAll`](string.md#replaceall): `String -> String -> String -> String`
- [`sliceClamped`](string.md#sliceclamped): `Int -> Int -> String -> String`
- [`take`](string.md#take): `Int -> String -> String`
- [`drop`](string.md#drop): `Int -> String -> String`
- [`splitAt`](string.md#splitat): `Int -> String -> (String, String)`
- [`split`](string.md#split): `String -> String -> List String`
- [`lines`](string.md#lines): `String -> List String`
- [`splitLines`](string.md#splitlines): `String -> List String`
- [`stripCR`](string.md#stripcr): `String -> String`
- [`words`](string.md#words): `String -> List String`
- [`unlines`](string.md#unlines): `List String -> String`
- [`unwords`](string.md#unwords): `List String -> String`
- [`dedent`](string.md#dedent): `String -> String`
- [`indent`](string.md#indent): `String -> String -> String`
- [`padLeft`](string.md#padleft): `Int -> Char -> String -> String`
- [`padRight`](string.md#padright): `Int -> Char -> String -> String`
- [`center`](string.md#center): `Int -> Char -> String -> String`
- [`takeWhile`](string.md#takewhile): `(Char -> <e> Bool) -> String -> <e> String`
- [`dropWhile`](string.md#dropwhile): `(Char -> <e> Bool) -> String -> <e> String`
- [`span`](string.md#span): `(Char -> <e> Bool) -> String -> <e> (String, String)`
- [`takeWhileEnd`](string.md#takewhileend): `(Char -> <e> Bool) -> String -> <e> String`
- [`dropWhileEnd`](string.md#dropwhileend): `(Char -> <e> Bool) -> String -> <e> String`
- [`all`](string.md#all): `(Char -> <e> Bool) -> String -> <e> Bool`
- [`any`](string.md#any): `(Char -> <e> Bool) -> String -> <e> Bool`
- [`find`](string.md#find): `(Char -> <e> Bool) -> String -> <e> Option Char`
- [`findIndex`](string.md#findindex): `(Char -> <e> Bool) -> String -> <e> Option Int`
- [`countWhere`](string.md#countwhere): `(Char -> <e> Bool) -> String -> <e> Int`
- [`chars`](string.md#chars): `String -> List Char`
- [`StrCursor`](string.md#strcursor): `data StrCursor  -- abstract: the constructors are not exported`
- [`startCursor`](string.md#startcursor): `String -> StrCursor`
- [`nextChar`](string.md#nextchar): `StrCursor -> Option (Char, StrCursor)`
- [`toSeq`](string.md#toseq): `String -> Seq Char`
- [`sliceBetween`](string.md#slicebetween): `StrCursor -> StrCursor -> String`

### [`temp`](temp.md)

Private temporary files and directories, made in a directory you choose.

- [`createFileIn`](temp.md#createfilein): `String -> <Rand, FileWrite> Result IoError String`
- [`createDirIn`](temp.md#createdirin): `String -> <Rand, FileWrite> Result IoError String`
- [`withFileIn`](temp.md#withfilein): `String -> (String -> <e> Result IoError a) -> <Rand, FileWrite | e> Result IoError a`

### [`term`](term.md)

Whether input and output are connected to a terminal, how big the terminal is, and whether to use color.

- [`Stream`](term.md#stream): `data Stream (e : Effect)  -- abstract: the constructors are not exported`
- [`stdin`](term.md#stdin): `Stream <Stdin>`
- [`stdout`](term.md#stdout): `Stream <Stdout>`
- [`stderr`](term.md#stderr): `Stream <Stderr>`
- [`connected`](term.md#connected): `Stream e -> <e> Bool`
- [`Size`](term.md#size): `data Size = Size { width : Int, height : Int }`
- [`size`](term.md#size-1): `Stream e -> <e> Option Size`
- [`colorEnabled`](term.md#colorenabled): `Stream e -> <Env "NO_COLOR", Env "FORCE_COLOR", Env "TERM" | e> Bool`

### [`term.style`](term.style.md)

Text with colors and attributes such as bold, for a terminal.

- [`Color`](term.style.md#color): `data Color = Black | Red | Green | Yellow | Blue | Magenta | Cyan | White | BrightBlack | BrightRed | BrightGreen | BrightYellow | BrightBlue | BrightMagenta | BrightCyan | BrightWhite`
- [`Style`](term.style.md#style): `data Style  -- abstract: the constructors are not exported`
- [`bold`](term.style.md#bold): `Style`
- [`dim`](term.style.md#dim): `Style`
- [`italic`](term.style.md#italic): `Style`
- [`underline`](term.style.md#underline): `Style`
- [`inverse`](term.style.md#inverse): `Style`
- [`color`](term.style.md#color-1): `Color -> Style`
- [`background`](term.style.md#background): `Color -> Style`
- [`paint`](term.style.md#paint): `Bool -> Style -> String -> String`

### [`test`](test.md)

Assertions for unit tests.

- [`Expectation`](test.md#expectation): `data Expectation = Pass String String | Fail String String String`
- [`pass`](test.md#pass): `Expectation`
- [`fail`](test.md#fail): `String -> Expectation`
- [`expectTrue`](test.md#expecttrue): `Bool -> Expectation`
- [`expectFalse`](test.md#expectfalse): `Bool -> Expectation`
- [`expectSatisfies`](test.md#expectsatisfies): `Debug a => String -> (a -> Bool) -> a -> Expectation`
- [`expectEqual`](test.md#expectequal): `(Eq a, Debug a) => a -> a -> Expectation`
- [`expectNotEqual`](test.md#expectnotequal): `(Eq a, Debug a) => a -> a -> Expectation`
- [`expectLessThan`](test.md#expectlessthan): `(Ord a, Debug a) => a -> a -> Expectation`
- [`expectGreaterThan`](test.md#expectgreaterthan): `(Ord a, Debug a) => a -> a -> Expectation`
- [`expectAtLeast`](test.md#expectatleast): `(Ord a, Debug a) => a -> a -> Expectation`
- [`expectAtMost`](test.md#expectatmost): `(Ord a, Debug a) => a -> a -> Expectation`
- [`expectOk`](test.md#expectok): `(Debug e, Debug a) => Result e a -> Expectation`
- [`expectErr`](test.md#expecterr): `(Debug e, Debug a) => Result e a -> Expectation`
- [`expectErrContains`](test.md#expecterrcontains): `(Debug e, Debug a, Display e) => String -> Result e a -> Expectation`
- [`expectOkThen`](test.md#expectokthen): `(Debug x, Display x) => (a -> <e> Expectation) -> Result x a -> <e> Expectation`
- [`expectSome`](test.md#expectsome): `Debug a => Option a -> Expectation`
- [`expectNone`](test.md#expectnone): `Debug a => Option a -> Expectation`
- [`expectWithin`](test.md#expectwithin): `Float -> Float -> Float -> Expectation`
- [`expectTextContainsAll`](test.md#expecttextcontainsall): `List String -> String -> Expectation`
- [`expectLineContainsAll`](test.md#expectlinecontainsall): `List String -> String -> Expectation`
- [`expectTextStartsWithAndContains`](test.md#expecttextstartswithandcontains): `String -> List String -> String -> Expectation`
- [`expectEqualText`](test.md#expectequaltext): `String -> String -> Expectation`
- [`expectEqualLines`](test.md#expectequallines): `String -> String -> Expectation`
- [`expectAll`](test.md#expectall): `List Expectation -> Expectation`
- [`labelFail`](test.md#labelfail): `String -> Expectation -> Expectation`
- [`expectEach`](test.md#expecteach): `List (String, Expectation) -> Expectation`
- [`expectNoFindings`](test.md#expectnofindings): `String -> Result String (List String) -> Expectation`
- [`expectFindings`](test.md#expectfindings): `String -> Result String (List String) -> Expectation`
- [`holds`](test.md#holds): `Expectation -> Bool`
- [`expectationTag`](test.md#expectationtag): `Expectation -> String`
- [`expectationMessage`](test.md#expectationmessage): `Expectation -> String`
- [`expectationExpected`](test.md#expectationexpected): `Expectation -> String`
- [`expectationActual`](test.md#expectationactual): `Expectation -> String`
- [`run`](test.md#run): `List (String, Unit -> Expectation) -> <Stdout> Bool`
- [`expectGolden`](test.md#expectgolden): `(path : String) -> String -> <FileRead path> Expectation`

### [`test_process`](test_process.md)

Assertions for a test that runs a program.

- [`medakaRoot`](test_process.md#medakaroot): `Unit -> <Env "MEDAKA_ROOT"> String`
- [`underRoot`](test_process.md#underroot): `String -> <Env "MEDAKA_ROOT"> String`
- [`medakaBin`](test_process.md#medakabin): `Unit -> <Env "MEDAKA_ROOT", Env "MEDAKA"> String`
- [`spawnTimeoutSeconds`](test_process.md#spawntimeoutseconds): `Int`
- [`boundedVerb`](test_process.md#boundedverb): `String -> List String -> <Exec> Result String (Int, String, String)`
- [`boundedVerbSeconds`](test_process.md#boundedverbseconds): `Int -> String -> List String -> <Exec> Result String (Int, String, String)`
- [`buildWithGc`](test_process.md#buildwithgc): `Int -> String -> List String -> <Exec> Result String (Int, String, String)`
- [`scratchDir`](test_process.md#scratchdir): `Unit -> <FileWrite> Result String String`
- [`withScratchDir`](test_process.md#withscratchdir): `(String -> <e> Expectation) -> <FileRead, FileWrite | e> Expectation`
- [`makeSymlink`](test_process.md#makesymlink): `String -> String -> <FileWrite, FileLink> Result String Unit`
- [`expectSpawnOk`](test_process.md#expectspawnok): `(cmd : String) -> List String -> <Exec cmd> Expectation`
- [`expectSpawnFails`](test_process.md#expectspawnfails): `(cmd : String) -> List String -> String -> <Exec cmd> Expectation`
- [`expectSpawnFailsAll`](test_process.md#expectspawnfailsall): `(cmd : String) -> List String -> List String -> <Exec cmd> Expectation`
- [`expectSpawnOkLine`](test_process.md#expectspawnokline): `(cmd : String) -> List String -> String -> <Exec cmd> Expectation`
- [`testFileStem`](test_process.md#testfilestem): `String -> Option String`
- [`mdkModuleStem`](test_process.md#mdkmodulestem): `String -> Option String`
- [`expectFloor`](test_process.md#expectfloor): `String -> Int -> Result String Int -> Expectation`
- [`testAssertionCount`](test_process.md#testassertioncount): `String -> List String -> <Exec, Env "MEDAKA_ROOT", Env "MEDAKA"> Result String Int`
- [`testAssertionCounts`](test_process.md#testassertioncounts): `List (String, List String) -> <Exec, Env "MEDAKA_ROOT", Env "MEDAKA", Env "MEDAKA_TEST_JOBS"> List (Result String Int)`
- [`testJobs`](test_process.md#testjobs): `Unit -> <Exec, Env "MEDAKA_TEST_JOBS"> Int`
- [`unrosteredUnits`](test_process.md#unrosteredunits): `(String -> Option String) -> List String -> List String -> List String`
- [`missingUnits`](test_process.md#missingunits): `(String -> Option String) -> List String -> List String -> List String`
- [`unrosteredTestFiles`](test_process.md#unrosteredtestfiles): `String -> List String -> <FileRead> Result String (List String)`
- [`missingTestFiles`](test_process.md#missingtestfiles): `String -> List String -> <FileRead> Result String (List String)`
- [`ungradedRosterRows`](test_process.md#ungradedrosterrows): `String -> String -> List String -> List String -> List String`
- [`disagreeingFloorBlocks`](test_process.md#disagreeingfloorblocks): `String -> String -> List String -> List String`

### [`time`](time.md)

The host clock: the time now, intervals, and waiting.

- [`now`](time.md#now): `Unit -> <Clock> Float`
- [`nowEpochSeconds`](time.md#nowepochseconds): `Unit -> <Clock> Int`
- [`nowEpochMillis`](time.md#nowepochmillis): `Unit -> <Clock> Int`
- [`sleep`](time.md#sleep): `Duration -> <Clock> Unit`

### [`time.date`](time.date.md)

A calendar date, with no time of day.

- [`Date`](time.date.md#date): `data Date  -- abstract: the constructors are not exported`
- [`Weekday`](time.date.md#weekday): `data Weekday = Monday | Tuesday | Wednesday | Thursday | Friday | Saturday | Sunday`
- [`isLeapYear`](time.date.md#isleapyear): `Int -> Bool`
- [`fromYmd`](time.date.md#fromymd): `Int -> Int -> Int -> Option Date`
- [`year`](time.date.md#year): `Date -> Int`
- [`month`](time.date.md#month): `Date -> Int`
- [`day`](time.date.md#day): `Date -> Int`
- [`fromEpochDays`](time.date.md#fromepochdays): `Int -> Date`
- [`toEpochDays`](time.date.md#toepochdays): `Date -> Int`
- [`addDays`](time.date.md#adddays): `Int -> Date -> Date`
- [`addMonths`](time.date.md#addmonths): `Int -> Date -> Date`
- [`addYears`](time.date.md#addyears): `Int -> Date -> Date`
- [`daysBetween`](time.date.md#daysbetween): `Date -> Date -> Int`
- [`weekday`](time.date.md#weekday-1): `Date -> Weekday`
- [`dayOfYear`](time.date.md#dayofyear): `Date -> Int`
- [`daysInMonth`](time.date.md#daysinmonth): `Date -> Int`
- [`formatIso`](time.date.md#formatiso): `Date -> String`
- [`parseIso`](time.date.md#parseiso): `String -> Option Date`
- [`today`](time.date.md#today): `Unit -> <Clock> Date`

### [`time.date_time`](time.date_time.md)

A date and time in UTC, to the millisecond.

- [`Components`](time.date_time.md#components): `data Components = Components { year : Int, month : Int, day : Int, hour : Int, minute : Int, second : Int, millisecond : Int }`
- [`DateTime`](time.date_time.md#datetime): `data DateTime  -- abstract: the constructors are not exported`
- [`combine`](time.date_time.md#combine): `Date -> TimeOfDay -> DateTime`
- [`date`](time.date_time.md#date): `DateTime -> Date`
- [`timeOfDay`](time.date_time.md#timeofday): `DateTime -> TimeOfDay`
- [`fromComponents`](time.date_time.md#fromcomponents): `Components -> Option DateTime`
- [`toComponents`](time.date_time.md#tocomponents): `DateTime -> Components`
- [`year`](time.date_time.md#year): `DateTime -> Int`
- [`month`](time.date_time.md#month): `DateTime -> Int`
- [`day`](time.date_time.md#day): `DateTime -> Int`
- [`hour`](time.date_time.md#hour): `DateTime -> Int`
- [`minute`](time.date_time.md#minute): `DateTime -> Int`
- [`second`](time.date_time.md#second): `DateTime -> Int`
- [`millisecond`](time.date_time.md#millisecond): `DateTime -> Int`
- [`fromEpochSeconds`](time.date_time.md#fromepochseconds): `Int -> DateTime`
- [`toEpochSeconds`](time.date_time.md#toepochseconds): `DateTime -> Int`
- [`shift`](time.date_time.md#shift): `Duration -> DateTime -> DateTime`
- [`durationBetween`](time.date_time.md#durationbetween): `DateTime -> DateTime -> Duration`
- [`addMonths`](time.date_time.md#addmonths): `Int -> DateTime -> DateTime`
- [`addYears`](time.date_time.md#addyears): `Int -> DateTime -> DateTime`
- [`weekday`](time.date_time.md#weekday): `DateTime -> Weekday`
- [`dayOfYear`](time.date_time.md#dayofyear): `DateTime -> Int`
- [`formatIso`](time.date_time.md#formatiso): `DateTime -> String`
- [`parseIso`](time.date_time.md#parseiso): `String -> Option DateTime`
- [`parseRfc3339`](time.date_time.md#parserfc3339): `String -> Option DateTime`
- [`parseRfc3339WithOffset`](time.date_time.md#parserfc3339withoffset): `String -> Option (DateTime, Offset)`
- [`formatRfc3339`](time.date_time.md#formatrfc3339): `Offset -> DateTime -> String`
- [`toComponentsAt`](time.date_time.md#tocomponentsat): `Offset -> DateTime -> Components`
- [`fromComponentsAt`](time.date_time.md#fromcomponentsat): `Offset -> Components -> Option DateTime`
- [`formatHttp`](time.date_time.md#formathttp): `DateTime -> String`
- [`parseHttp`](time.date_time.md#parsehttp): `String -> Option DateTime`
- [`now`](time.date_time.md#now): `Unit -> <Clock> DateTime`

### [`time.duration`](time.duration.md)

Spans of time, to the nanosecond.

- [`Duration`](time.duration.md#duration): `data Duration  -- abstract: the constructors are not exported`
- [`nanos`](time.duration.md#nanos): `Int -> Duration`
- [`micros`](time.duration.md#micros): `Int -> Duration`
- [`millis`](time.duration.md#millis): `Int -> Duration`
- [`seconds`](time.duration.md#seconds): `Int -> Duration`
- [`minutes`](time.duration.md#minutes): `Int -> Duration`
- [`hours`](time.duration.md#hours): `Int -> Duration`
- [`days`](time.duration.md#days): `Int -> Duration`
- [`toNanos`](time.duration.md#tonanos): `Duration -> Int`
- [`toMicros`](time.duration.md#tomicros): `Duration -> Int`
- [`toMillis`](time.duration.md#tomillis): `Duration -> Int`
- [`toSeconds`](time.duration.md#toseconds): `Duration -> Int`
- [`toMinutes`](time.duration.md#tominutes): `Duration -> Int`
- [`toHours`](time.duration.md#tohours): `Duration -> Int`
- [`toDays`](time.duration.md#todays): `Duration -> Int`
- [`toSecondsFloat`](time.duration.md#tosecondsfloat): `Duration -> Float`
- [`add`](time.duration.md#add): `Duration -> Duration -> Duration`
- [`sub`](time.duration.md#sub): `Duration -> Duration -> Duration`
- [`scale`](time.duration.md#scale): `Int -> Duration -> Duration`
- [`negate`](time.duration.md#negate): `Duration -> Duration`

### [`time.instant`](time.instant.md)

Readings of the monotonic clock, for measuring how long something took.

- [`Instant`](time.instant.md#instant): `data Instant  -- abstract: the constructors are not exported`
- [`now`](time.instant.md#now): `Unit -> <Clock> Instant`
- [`elapsed`](time.instant.md#elapsed): `Instant -> <Clock> Duration`
- [`durationBetween`](time.instant.md#durationbetween): `Instant -> Instant -> Duration`
- [`shift`](time.instant.md#shift): `Duration -> Instant -> Instant`

### [`time.offset`](time.offset.md)

A fixed offset from UTC.

- [`Offset`](time.offset.md#offset): `data Offset  -- abstract: the constructors are not exported`
- [`utc`](time.offset.md#utc): `Offset`
- [`fromMinutes`](time.offset.md#fromminutes): `Int -> Option Offset`
- [`toMinutes`](time.offset.md#tominutes): `Offset -> Int`

### [`time.time_of_day`](time.time_of_day.md)

A time of day, to the millisecond, with no date.

- [`TimeOfDay`](time.time_of_day.md#timeofday): `data TimeOfDay  -- abstract: the constructors are not exported`
- [`fromHms`](time.time_of_day.md#fromhms): `Int -> Int -> Int -> Option TimeOfDay`
- [`fromHmsMilli`](time.time_of_day.md#fromhmsmilli): `Int -> Int -> Int -> Int -> Option TimeOfDay`
- [`midnight`](time.time_of_day.md#midnight): `TimeOfDay`
- [`hour`](time.time_of_day.md#hour): `TimeOfDay -> Int`
- [`minute`](time.time_of_day.md#minute): `TimeOfDay -> Int`
- [`second`](time.time_of_day.md#second): `TimeOfDay -> Int`
- [`millisecond`](time.time_of_day.md#millisecond): `TimeOfDay -> Int`
- [`sinceMidnight`](time.time_of_day.md#sincemidnight): `TimeOfDay -> Duration`
- [`formatIso`](time.time_of_day.md#formatiso): `TimeOfDay -> String`
- [`parseIso`](time.time_of_day.md#parseiso): `String -> Option TimeOfDay`

### [`toml`](toml.md)

A reader for a subset of TOML.

- [`TomlValue`](toml.md#tomlvalue): `data TomlValue = TString String | TArray (List String) | TInt Int | TBool Bool`
- [`Toml`](toml.md#toml-1): `data Toml = Toml (List (String, TomlValue))`
- [`parse`](toml.md#parse): `String -> Result String Toml`
- [`tableNames`](toml.md#tablenames): `String -> Result String (List String)`
- [`parseKeepingRepeats`](toml.md#parsekeepingrepeats): `String -> Result String Toml`
- [`keySegments`](toml.md#keysegments): `String -> List String`
- [`getString`](toml.md#getstring): `String -> Toml -> Option String`
- [`getArray`](toml.md#getarray): `String -> Toml -> Option (List String)`
- [`getInt`](toml.md#getint): `String -> Toml -> Option Int`
- [`getBool`](toml.md#getbool): `String -> Toml -> Option Bool`
- [`tableCount`](toml.md#tablecount): `String -> Toml -> Int`
- [`tableEntry`](toml.md#tableentry): `String -> Int -> Toml -> Option Toml`
- [`tableEntries`](toml.md#tableentries): `String -> Toml -> Result String (List Toml)`

### [`u16`](u16.md)

Unsigned 16-bit integers, the `U16` type.

- [`tryFromInt`](u16.md#tryfromint): `Int -> Option U16`
- [`truncate`](u16.md#truncate): `Int -> U16`
- [`toInt`](u16.md#toint): `U16 -> Int`
- [`fromU8`](u16.md#fromu8): `U8 -> U16`
- [`truncateU32`](u16.md#truncateu32): `U32 -> U16`
- [`truncateU64`](u16.md#truncateu64): `U64 -> U16`
- [`bitAnd`](u16.md#bitand): `U16 -> U16 -> U16`
- [`bitOr`](u16.md#bitor): `U16 -> U16 -> U16`
- [`bitXor`](u16.md#bitxor): `U16 -> U16 -> U16`
- [`bitNot`](u16.md#bitnot): `U16 -> U16`
- [`shiftLeft`](u16.md#shiftleft): `U16 -> Int -> U16`
- [`shiftRight`](u16.md#shiftright): `U16 -> Int -> U16`
- [`rotateLeft`](u16.md#rotateleft): `U16 -> Int -> U16`
- [`rotateRight`](u16.md#rotateright): `U16 -> Int -> U16`
- [`popCount`](u16.md#popcount): `U16 -> Int`
- [`leadingZeros`](u16.md#leadingzeros): `U16 -> Int`
- [`trailingZeros`](u16.md#trailingzeros): `U16 -> Int`
- [`toBytesBE`](u16.md#tobytesbe): `U16 -> Bytes`
- [`toBytesLE`](u16.md#tobytesle): `U16 -> Bytes`
- [`fromBytesBE`](u16.md#frombytesbe): `Bytes -> Option U16`
- [`fromBytesLE`](u16.md#frombytesle): `Bytes -> Option U16`
- [`toHex`](u16.md#tohex): `U16 -> String`

### [`u32`](u32.md)

Unsigned 32-bit integers, the `U32` type.

- [`tryFromInt`](u32.md#tryfromint): `Int -> Option U32`
- [`truncate`](u32.md#truncate): `Int -> U32`
- [`toInt`](u32.md#toint): `U32 -> Int`
- [`fromU8`](u32.md#fromu8): `U8 -> U32`
- [`fromU16`](u32.md#fromu16): `U16 -> U32`
- [`truncateU64`](u32.md#truncateu64): `U64 -> U32`
- [`mulWide`](u32.md#mulwide): `U32 -> U32 -> U64`
- [`bitAnd`](u32.md#bitand): `U32 -> U32 -> U32`
- [`bitOr`](u32.md#bitor): `U32 -> U32 -> U32`
- [`bitXor`](u32.md#bitxor): `U32 -> U32 -> U32`
- [`bitNot`](u32.md#bitnot): `U32 -> U32`
- [`shiftLeft`](u32.md#shiftleft): `U32 -> Int -> U32`
- [`shiftRight`](u32.md#shiftright): `U32 -> Int -> U32`
- [`rotateLeft`](u32.md#rotateleft): `U32 -> Int -> U32`
- [`rotateRight`](u32.md#rotateright): `U32 -> Int -> U32`
- [`popCount`](u32.md#popcount): `U32 -> Int`
- [`leadingZeros`](u32.md#leadingzeros): `U32 -> Int`
- [`trailingZeros`](u32.md#trailingzeros): `U32 -> Int`
- [`toBytesBE`](u32.md#tobytesbe): `U32 -> Bytes`
- [`toBytesLE`](u32.md#tobytesle): `U32 -> Bytes`
- [`fromBytesBE`](u32.md#frombytesbe): `Bytes -> Option U32`
- [`fromBytesLE`](u32.md#frombytesle): `Bytes -> Option U32`
- [`toHex`](u32.md#tohex): `U32 -> String`

### [`u64`](u64.md)

Unsigned 64-bit integers, the `U64` type.

- [`tryFromInt`](u64.md#tryfromint): `Int -> Option U64`
- [`truncate`](u64.md#truncate): `Int -> U64`
- [`toInt`](u64.md#toint): `U64 -> Option Int`
- [`toIntTruncating`](u64.md#tointtruncating): `U64 -> Int`
- [`fromU8`](u64.md#fromu8): `U8 -> U64`
- [`fromU16`](u64.md#fromu16): `U16 -> U64`
- [`fromU32`](u64.md#fromu32): `U32 -> U64`
- [`bitAnd`](u64.md#bitand): `U64 -> U64 -> U64`
- [`bitOr`](u64.md#bitor): `U64 -> U64 -> U64`
- [`bitXor`](u64.md#bitxor): `U64 -> U64 -> U64`
- [`bitNot`](u64.md#bitnot): `U64 -> U64`
- [`shiftLeft`](u64.md#shiftleft): `U64 -> Int -> U64`
- [`shiftRight`](u64.md#shiftright): `U64 -> Int -> U64`
- [`rotateLeft`](u64.md#rotateleft): `U64 -> Int -> U64`
- [`rotateRight`](u64.md#rotateright): `U64 -> Int -> U64`
- [`popCount`](u64.md#popcount): `U64 -> Int`
- [`leadingZeros`](u64.md#leadingzeros): `U64 -> Int`
- [`trailingZeros`](u64.md#trailingzeros): `U64 -> Int`
- [`mulWide`](u64.md#mulwide): `U64 -> U64 -> (U64, U64)`
- [`addCarry`](u64.md#addcarry): `U64 -> U64 -> Bool -> (U64, Bool)`
- [`subBorrow`](u64.md#subborrow): `U64 -> U64 -> Bool -> (U64, Bool)`
- [`toBytesBE`](u64.md#tobytesbe): `U64 -> Bytes`
- [`toBytesLE`](u64.md#tobytesle): `U64 -> Bytes`
- [`fromBytesBE`](u64.md#frombytesbe): `Bytes -> Option U64`
- [`fromBytesLE`](u64.md#frombytesle): `Bytes -> Option U64`
- [`toHex`](u64.md#tohex): `U64 -> String`

### [`u8`](u8.md)

Unsigned 8-bit integers, the `U8` type.

- [`tryFromInt`](u8.md#tryfromint): `Int -> Option U8`
- [`truncate`](u8.md#truncate): `Int -> U8`
- [`toInt`](u8.md#toint): `U8 -> Int`
- [`truncateU16`](u8.md#truncateu16): `U16 -> U8`
- [`truncateU32`](u8.md#truncateu32): `U32 -> U8`
- [`truncateU64`](u8.md#truncateu64): `U64 -> U8`
- [`bitAnd`](u8.md#bitand): `U8 -> U8 -> U8`
- [`bitOr`](u8.md#bitor): `U8 -> U8 -> U8`
- [`bitXor`](u8.md#bitxor): `U8 -> U8 -> U8`
- [`bitNot`](u8.md#bitnot): `U8 -> U8`
- [`shiftLeft`](u8.md#shiftleft): `U8 -> Int -> U8`
- [`shiftRight`](u8.md#shiftright): `U8 -> Int -> U8`
- [`rotateLeft`](u8.md#rotateleft): `U8 -> Int -> U8`
- [`rotateRight`](u8.md#rotateright): `U8 -> Int -> U8`
- [`popCount`](u8.md#popcount): `U8 -> Int`
- [`leadingZeros`](u8.md#leadingzeros): `U8 -> Int`
- [`trailingZeros`](u8.md#trailingzeros): `U8 -> Int`
- [`toHex`](u8.md#tohex): `U8 -> String`

### [`validation`](validation.md)

A result type that collects every error instead of stopping at the first.

- [`Validation`](validation.md#validation-1): `data Validation e a = Failure e | Success a`
- [`toResult`](validation.md#toresult): `Validation e a -> Result e a`
- [`fromResult`](validation.md#fromresult): `Result e a -> Validation e a`

### [`vector`](vector.md)

A growable, mutable array.

- [`Vector`](vector.md#vector-1): `data Vector a  -- abstract: the constructors are not exported`
- [`new`](vector.md#new): `Unit -> Vector a`
- [`fromList`](vector.md#fromlist): `List a -> Vector a`
- [`fromArray`](vector.md#fromarray): `Array a -> Vector a`
- [`copy`](vector.md#copy): `Vector a -> Vector a`
- [`capacity`](vector.md#capacity): `Vector a -> Int`
- [`get`](vector.md#get): `Int -> Vector a -> Option a`
- [`first`](vector.md#first): `Vector a -> Option a`
- [`last`](vector.md#last): `Vector a -> Option a`
- [`toArray`](vector.md#toarray): `Vector a -> Array a`
- [`pushInPlace`](vector.md#pushinplace): `a -> Vector a -> Unit`
- [`popInPlace`](vector.md#popinplace): `Vector a -> Option a`
- [`setInPlace`](vector.md#setinplace): `Int -> a -> Vector a -> Unit`
- [`swapInPlace`](vector.md#swapinplace): `Int -> Int -> Vector a -> Unit`
- [`clearInPlace`](vector.md#clearinplace): `Vector a -> Unit`
- [`truncateInPlace`](vector.md#truncateinplace): `Int -> Vector a -> Unit`
- [`mapInPlace`](vector.md#mapinplace): `(a -> <e> a) -> Vector a -> <e> Unit`
- [`filterInPlace`](vector.md#filterinplace): `(a -> <e> Bool) -> Vector a -> <e> Unit`
- [`adjustInPlace`](vector.md#adjustinplace): `(a -> <e> a) -> Int -> Vector a -> <e> Unit`
- [`reverseInPlace`](vector.md#reverseinplace): `Vector a -> Unit`
- [`insertAtInPlace`](vector.md#insertatinplace): `Int -> a -> Vector a -> Unit`
- [`removeAtInPlace`](vector.md#removeatinplace): `Int -> Vector a -> Unit`
- [`sortInPlaceBy`](vector.md#sortinplaceby): `(a -> a -> <e> Ordering) -> Vector a -> <e> Unit`
- [`sortInPlace`](vector.md#sortinplace): `Ord a => Vector a -> Unit`
- [`pushArrayInPlace`](vector.md#pusharrayinplace): `Array a -> Vector a -> Unit`
- [`partsUnsafe`](vector.md#partsunsafe): `Vector a -> (Array a, Int)`

