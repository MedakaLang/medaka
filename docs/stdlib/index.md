# Library Index

Each module has a page, which also shows how to import it. To find a function by the job it does, start from the guide's [table of common tasks](../guide/06-working-with-data.md#how-do-i).

## Names by module

Every name in the library, with its type, is on [a page of its own](all-names.md).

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

