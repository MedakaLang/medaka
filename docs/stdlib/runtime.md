# runtime

> These are the host primitives. They are in scope everywhere without an
> import, and their `<type><Op>` names (`stringToUpper`, `intToString`)
> mark them as the primitive layer. Prefer the library name where one
> exists (`string.toUpperAscii`, `float.parse`), and reach for a name on this
> page only when no library module covers it.

The host primitives.

Every name here is an `extern`: a function the runtime implements, where
the rest of the library is written in Medaka. A name that ends in Raw is
the plumbing under a library module, and the module is the form to call.

An effect on a return type (`<Stdout>`, `<FileRead>`, `<Net>`) names what
the primitive touches. A primitive with no effect is pure. Mutation of a
`Ref` or an array carries no effect. No primitive writes `IO`: that is
shorthand for the labels a target grants, and a primitive that can do
anything the host allows names every label.

## Output

### `putStr`

```
putStr : String -> <Stdout> Unit
```

Writes a string to standard output.

### `putStrLn`

```
putStrLn : String -> <Stdout> Unit
```

Writes a string and a newline to standard output.

### `ePutStr`

```
ePutStr : String -> <Stderr> Unit
```

Writes a string to standard error.

### `ePutStrLn`

```
ePutStrLn : String -> <Stderr> Unit
```

Writes a string and a newline to standard error.

### `flushStdout`

```
flushStdout : Unit -> <Stdout> Unit
```

Flushes buffered standard output.

## Input

### `readLine`

```
readLine : Unit -> <Stdin> String
```

Reads one line from standard input, without its LF and a CR just before
it, as `file.readLine` reads a line. Bytes that are not valid UTF-8 read as
U+FFFD, one per ill-formed sequence.

### `readLineOpt`

```
readLineOpt : Unit -> <Stdin> Option String
```

Reads one line from standard input, or `None` at end of input. The line
ends as `readLine`'s does. Bytes that are not valid UTF-8 read as U+FFFD,
one per ill-formed sequence.

### `readAll`

```
readAll : Unit -> <Stdin> String
```

Reads all of standard input. Bytes that are not valid UTF-8 read as
U+FFFD, one per ill-formed sequence. A read that fails, rather than reaching
the end of input, stops the program with the runtime error `E-STDIN-READ`;
so do the other readers here.

### `readAllBytes`

```
readAllBytes : Unit -> <Stdin> Array Int
```

Reads all of standard input as bytes, one `Int` from 0 to 255 per byte,
with no decoding. This is `readAll` without the UTF-8 step: every byte
arrives as written, ill-formed sequences and NUL bytes included. Empty input
gives `[||]`; a read that fails, from a directory or a closed descriptor,
stops the program with `E-STDIN-READ`. `bytes.fromArrayAssumeByteDomain` turns the result
into `bytes.Bytes`, which `bytes.decodeUtf8` decodes.

### `readExactly`

```
readExactly : Int -> <Stdin> Option String
```

Reads exactly the given number of bytes from standard input, or `None`
at end of input or on a short read. Like every string read from outside the
program, each ill-formed UTF-8 sequence becomes U+FFFD, so the result's
UTF-8 length can differ from the count.

## Mutable references

### `Ref`

```
Ref : a -> Ref a
```

A new mutable cell holding a value. Read it with `!r` and write it
with `r := v`.

## Files

### `readFile`

```
readFile : (path : String) -> <FileRead path> Result String String
```

The contents of a file as a string, or `Err` with the host's message.
A file that is not valid UTF-8 is an `Err` naming the path; read it with
`readFileBytes`.

### `copyFileRaw`

```
copyFileRaw : (src : String) -> (dst : String) -> <FileRead src, FileWrite dst> Result String Unit
```

Copies bytes after reading the complete source. The source is staged in
temporary disk space before the destination is opened.

### `readFileBytes`

```
readFileBytes : (path : String) -> <FileRead path> Result String (Array Int)
```

The contents of a file as bytes, `0` to `255` each, or `Err` with the
host's message.

### `writeFile`

```
writeFile : (path : String) -> String -> <FileWrite path> Result String Unit
```

Writes a string to a file, replacing any existing contents.

### `writeFileBytes`

```
writeFileBytes : (path : String) -> Array Int -> <FileWrite path> Result String Unit
```

Writes bytes, `0` to `255` each, to a file, replacing any existing
contents.

### `writeFileMode`

```
writeFileMode : (path : String) -> Int -> String -> <FileWrite path> Result String Unit
```

Writes a string to a file, replacing any existing contents, and leaves
the file at exactly the permission bits the given mode names (`384` is
`rw-------`, `420` is `rw-r--r--`).

The contents never exist at a wider mode: the mode is set on the open
file before the first byte is written, so neither the process umask nor a
pre-existing file's own mode can widen the result.

### `appendFile`

```
appendFile : (path : String) -> String -> <FileWrite path> Result String Unit
```

Appends a string to a file, creating it when it does not exist.

### `appendFileExceptStdout`

```
appendFileExceptStdout : (path : String) -> String -> <FileWrite path> Result String Unit
```

Appends to a regular file, creating it if absent, while excluding stdout.
The opened file is checked against stdout by device and inode before any
bytes are written through that same descriptor. Other file kinds, stdout
aliases, and failures to inspect either descriptor return `Err`.

### `fileExists`

```
fileExists : (path : String) -> <FileRead path> Bool
```

Whether a path exists.

### `pathEntryExists`

```
pathEntryExists : (path : String) -> <FileRead path> Bool
```

Whether the path names a directory entry, including a dangling symbolic
link. A trailing slash requires the target to be a directory.

### `fileMode`

```
fileMode : (path : String) -> <FileRead path> Result String Int
```

A path's permission bits, `0` to `4095` (`384` is `rw-------`), or
`Err` with the host's message. Symbolic links are followed.

### `canonicalizePath`

```
canonicalizePath : (path : String) -> <FileRead path> Result String String
```

The absolute path with `.`, `..`, and symbolic links resolved, or
`Err` with the host's message when it cannot be resolved (a missing
path is `ENOENT`; a path the granted authority refuses is
`Err "ENOTCAPABLE: …"`). A resolved path whose bytes are not valid UTF-8 reads
with U+FFFD in their place, and so may not name the entry it came from.

### `listDir`

```
listDir : (path : String) -> <FileRead path> Result String (List String)
```

The names of the entries in a directory. A name whose bytes are not
valid UTF-8 reads with U+FFFD in their place, so two such names can read
alike and a returned name may not open the entry it came from. The order
of the names is unspecified; sort them, or walk with `fs.walkFiles`, for a
stable one.

### `makeDir`

```
makeDir : (path : String) -> <FileWrite path> Result String Unit
```

Creates a directory.

### `removeFile`

```
removeFile : (path : String) -> <FileWrite path> Result String Unit
```

Deletes a file.

### `rename`

```
rename : (src : String) -> (dst : String) -> <FileWrite src, FileWrite dst> Result String Unit
```

Moves or renames a path. A `src` that is a symbolic link is refused
(`ENOTCAPABLE`): `renameLink` moves one.

### `renameLink`

```
renameLink : (src : String) -> (dst : String) -> <FileWrite src, FileWrite dst, FileLink> Result String Unit
```

Moves or renames a symbolic link, as `rename` does any other entry. The
text the link holds is not read or changed, so a relative target is read
against the link's new directory. A `src` that is not a link is an `Err`
(`EINVAL`).

### `fsync`

```
fsync : (path : String) -> <FileWrite path> Result String Unit
```

Flushes a path's contents to durable storage. Works on a regular file or
a directory; the durability of a `rename` is a property of the containing
directory, not of either file.

### `removeDir`

```
removeDir : (path : String) -> <FileWrite path> Result String Unit
```

Removes an empty directory.

### `statFile`

```
statFile : (path : String) -> <FileRead path> Result String (Int, Bool, Bool, Float)
```

A path's size in bytes, whether it is a directory, whether it is a
regular file, and its modification time in seconds since the Unix epoch,
with the fraction the host keeps. `fs.stat` returns the same as a record.

### `isSymlink`

```
isSymlink : (path : String) -> <FileRead path> Result String Bool
```

Whether the entry at a path is itself a symbolic link, judged without
following it: `Ok True` for a link, a dangling one included, `Ok False` for
a file, a directory or anything else, and `Err` with the host's message
when the entry cannot be examined (a missing path is `ENOENT`).

### `setFileMode`

```
setFileMode : (path : String) -> Int -> <FileWrite path> Result String Unit
```

Sets a path's permission bits to the integer, which names them
(`0o755` is `rwxr-xr-x`) and must lie in `0` to `4095`, else it is an `Err`.
It acts on the entry itself and never follows a symbolic link: a path
that is a link is an `Err` on Linux and has its own mode changed on macOS.

### `makeTempDir`

```
makeTempDir : (prefix : String) -> <FileWrite> Result String String
```

Makes a new, empty directory that only its owner can use, and returns
its absolute path. The directory is made under the one the `TMPDIR`
variable names (`/tmp` when it is unset or empty) and its name starts with
`prefix`, which must not contain `/`. The caller removes it.

### `readLink`

```
readLink : (path : String) -> <FileRead path> Result String String
```

The text a symbolic link holds, as it was stored: a relative target stays
relative and is not resolved, and a target of any length comes back whole.
It is `Err` with the host's message when the path is not a link (`EINVAL`) or
cannot be examined (a missing path is `ENOENT`).

### `createSymlink`

```
createSymlink : (target : String) -> (path : String) -> <FileWrite path, FileLink> Result String Unit
```

Makes `path` a symbolic link that holds `target`, which is stored as
written and need not exist. It never replaces: a `path` that exists, of any
kind, is an `Err` (`EEXIST`).

### `setModifiedTime`

```
setModifiedTime : (path : String) -> Float -> <FileWrite path> Result String Unit
```

Sets a file's modification time, and its access time to the same instant,
to a number of seconds since the Unix epoch, with the fraction the host
keeps (nanoseconds on Linux and macOS). It follows a symbolic link, as
`statFile` does. A time that is negative or not finite is an `Err`.

## Processes and environment

### `args`

```
args : Unit -> List String
```

The command-line arguments after the program name. Bytes that are not
valid UTF-8 read as U+FFFD, one per ill-formed sequence.

### `getEnv`

```
getEnv : (name : String) -> <Env name> Option String
```

The value of an environment variable, or `None` when it is unset.
Bytes that are not valid UTF-8 read as U+FFFD, one per ill-formed sequence.

### `executablePath`

```
executablePath : Unit -> <Env> String
```

The absolute path of the running executable. Bytes that are not valid
UTF-8 read as U+FFFD, one per ill-formed sequence.

### `currentDir`

```
currentDir : Unit -> <Env> Result String String
```

The absolute path of the process's current directory, or `Err` with the
system's message when it cannot be read, for instance because the
directory has been removed. Bytes that are not valid UTF-8 read as U+FFFD,
one per ill-formed sequence.

### `environment`

```
environment : Unit -> <Env> List (String, String)
```

Every environment variable as (name, value), in the order the system
lists them. An entry with no `=` is left out, and a value may contain `=`.
Bytes that are not valid UTF-8 read as U+FFFD, one per ill-formed sequence.

### `buildTarget`

```
buildTarget : Unit -> String
```

The processor type and the operating system this program was built for,
such as `"x86_64-linux"`. `env.arch` and `env.os` give each a type.

### `processIdRaw`

```
processIdRaw : Unit -> <Env> Int
```

The primitive behind `env.pid`.

### `hostNameRaw`

```
hostNameRaw : Unit -> <Env> String
```

The primitive behind `env.hostName`: the empty text when the system
reports none. Bytes that are not valid UTF-8 read as U+FFFD, one per
ill-formed sequence.

### `cpuCountRaw`

```
cpuCountRaw : Unit -> <Env> Int
```

The primitive behind `env.cpuCount`.

### `runCommand`

```
runCommand : (program : String) -> List String -> <Exec program> Result String (Int, String, String)
```

Runs a program with arguments and waits for it. `Ok` carries the exit
code, the captured standard output, and the captured standard error; a
non-zero exit code is still `Ok`. `Err` carries the host's message when
the program could not be started, and begins `ENOTCAPABLE` when the file
that would run is outside an `Exec` bound of the call. A `program` written
without a `/` is looked up in `PATH`. The program inherits the environment,
the working directory, and the standard input. The captured output is read as UTF-8:
bytes that are not valid UTF-8 read as U+FFFD, so output that is binary
data does not come back unchanged.

### `runCommandBatch`

```
runCommandBatch : (program : String) -> Int -> List (List String) -> <Exec program> List (Result String (Int, String, String))
```

Runs `program` once for each argument list, at most the given number of
runs at a time, and waits for all of them. A number below 1 runs them one
at a time. Element i of the result is what `runCommand` returns for the
i-th argument list, so results are in input order whatever order the runs
finish in. As with `runCommand`, a program that cannot be executed exits
127 with the host's message on standard error, and `Err` means the run
could not be started or its exit status could not be read back; either
way the other runs still happen.

```medaka
> runCommandBatch "sh" 2 [["-c", "sleep 0.2; echo a"], ["-c", "echo b"]]
[Ok (0, "a\n", ""), Ok (0, "b\n", "")]
> runCommandBatch "echo" 0 [["x"], ["y"], ["z"]]
[Ok (0, "x\n", ""), Ok (0, "y\n", ""), Ok (0, "z\n", "")]
```

### `exit`

```
exit : Int -> a
```

Ends the program with an exit code. The call does not return, so it
stands where a value of any type is due, as `panic` does.

### `panic`

```
panic : String -> a
```

Aborts the program with a message. Panics cannot be caught.

## Networking

### `netResolve`

```
netResolve : (host : String) -> <Net host> Result String (List String)
```

The numeric addresses a host name resolves to.

### `netTcpConnect`

```
netTcpConnect : (host : String) -> Int -> <Net host> Result String (Socket host)
```

Opens a TCP connection to a host and port.

### `netTcpListen`

```
netTcpListen : (host : String) -> Int -> <Net host> Result String (ListenSocket host)
```

Starts listening for TCP connections on an address and port. Port `0`
picks a free port. The empty address is every interface.

### `netListenPort`

```
netListenPort : ListenSocket a -> <Net a> Result String Int
```

The port a listener is bound to. Use it after listening on port `0`.

### `netTcpAccept`

```
netTcpAccept : ListenSocket a -> <Net a> Result String (Socket a)
```

Waits for the next connection on a listener. The connection is at the
listener's authority: it is reached through the address the listener was
granted.

### `netSend`

```
netSend : Socket h -> Array Int -> <Net h> Result String Int
```

Sends bytes on a connection. The result is the number of bytes
written, which may be fewer than given.

### `netSendFrom`

```
netSendFrom : Socket h -> Array Int -> Int -> <Net h> Result String Int
```

Sends bytes starting at the given offset into the array. The result is the number
of bytes written, which may be fewer than given and is limited to 64 KiB per
call so a loop can retain one array while advancing through it.

### `netRecv`

```
netRecv : Socket h -> Int -> <Net h> Result String (Array Int)
```

Receives up to the given number of bytes from a connection. An empty array means the
other side has closed.

### `netShutdown`

```
netShutdown : Socket h -> Int -> <Net h> Result String Unit
```

Shuts down one or both directions of a connection: `0` for reading,
`1` for writing, `2` for both.

### `netClose`

```
netClose : Socket h -> <Net h> Result String Unit
```

Closes a connection. Closing one twice is not an error.

### `netCloseListener`

```
netCloseListener : ListenSocket a -> <Net a> Result String Unit
```

Closes a listener. Closing one twice is not an error.

### `netSetTimeout`

```
netSetTimeout : Socket h -> Int -> <Net h> Result String Unit
```

Sets a connection's send and receive timeout in milliseconds. `0`
means no timeout.

### `socketFd`

```
socketFd : Socket h -> Int
```

The number that stands for a connection in `ioPoll`. It is no descriptor
of the system's, it grants nothing, and no later connection has the same one.

### `listenSocketFd`

```
listenSocketFd : ListenSocket a -> Int
```

The number that stands for a listener in `ioPoll`, as `socketFd` answers
a connection's.

### `ioPoll`

```
ioPoll : Array Int -> Array Int -> Int -> <Clock> Result String (Array Int)
```

Waits until any of the descriptors is ready, or the timeout in
milliseconds passes (`-1` waits forever). The interests are parallel to the
descriptors: bit 1 asks for readable, bit 2 for writable. The result is parallel too: bit 1 readable, bit 2 writable,
both bits on an error, a hangup or a closed socket so a retry surfaces the error. A wait
reaches no endpoint: it reads and writes nothing on any descriptor it
watches, so it is a timed wait, charged as the clock.

### `ioWatch`

```
ioWatch : Int -> Array Int -> Int -> <Clock> Result String (Array Int)
```

One wait on the descriptors of a set, where `0` makes a new set, for the
timeout in milliseconds that `ioPoll` takes. The array holds three numbers for each change to the set, in
order: a slot the caller chose, a descriptor and an interest, as `ioPoll` has
them, or an interest of `0` to end the waits of the slot. The answer is the
number of the set, then each slot with a wait that is satisfied, whose waits
have then ended. A call can answer before its timeout with no slot. It is a
timed wait, charged as the clock.

### `ioWatchEnd`

```
ioWatchEnd : Int -> <Clock> Unit
```

Ends a set of waits and gives back what the runtime holds for it.

### `netSetNonblock`

```
netSetNonblock : Socket h -> Bool -> <Net h> Result String Unit
```

Switches a connection's non-blocking mode on or off.

### `netSetNonblockListener`

```
netSetNonblockListener : ListenSocket a -> Bool -> <Net a> Result String Unit
```

Switches a listener's non-blocking mode on or off.

### `netTryAccept`

```
netTryAccept : ListenSocket a -> <Net a> Result String (Option (Socket a))
```

`netTcpAccept` that returns `None` instead of blocking.

### `netConnectStart`

```
netConnectStart : (host : String) -> Int -> <Net host> Result String (Socket host)
```

`netTcpConnect` that returns as soon as the dial is under way: the lookup
of a host name, or the handshake with an address. The result is a
non-blocking socket that is not connected yet: wait for it to become
writable, then ask `netConnectCheck` whether it arrived.

### `netConnectCheck`

```
netConnectCheck : Socket h -> <Net h> Result String (Option Unit)
```

Whether a socket from `netConnectStart` has finished its handshake.
`None` means not yet, so a woken task asks again rather than trusting the
wake: a dial by name is woken by the lookup, and then by the handshake with
each address this goes on to. `Err` is the dial's own failure (a name with
no address, or every address refused or unreachable) and leaves the socket
for the caller to close.

### `netTryRecv`

```
netTryRecv : Socket h -> Int -> <Net h> Result String (Option (Array Int))
```

`netRecv` that returns `None` instead of blocking. `Some []` is end of
stream.

### `netTryRecvBytes`

```
netTryRecvBytes : Socket h -> Int -> <Net h> Result String (Option ByteBlock)
```

`netTryRecv` delivering the chunk as a packed block, one byte per byte
rather than one boxed word per byte. `Some` an empty block is end of
stream. The block is allocated for this call alone and reaches the caller
with no other reference to it.

### `netTrySend`

```
netTrySend : Socket h -> Array Int -> <Net h> Result String (Option Int)
```

`netSend` that returns `None` instead of blocking. `Some n` is the count
written, which may be short.

### `netTrySendFrom`

```
netTrySendFrom : Socket h -> Array Int -> Int -> <Net h> Result String (Option Int)
```

`netTrySend` starting at the given offset into the array, sending at most 64 KiB
per call, so a loop over a large payload pays only for the bytes it sends.

### `netSendBytesFrom`

```
netSendBytesFrom : Socket h -> ByteBlock -> Int -> Int -> <Net h> Result String Int
```

Sends the bytes of a block in the window between two indices, from the
first index up to but not including the second, at most 64 KiB per call.
The result is the number of bytes written, which may be fewer than asked
for.

A window outside the block, where the first index is negative, the second
is less than the first, or the second is past the block's length, is
`Err`. Unlike `netSendFrom`, which clamps its offset, the window is not
clamped: a window outside the block is a caller's mistake, and clamping
would hide it.

### `netTrySendBytesFrom`

```
netTrySendBytesFrom : Socket h -> ByteBlock -> Int -> Int -> <Net h> Result String (Option Int)
```

`netSendBytesFrom` that returns `None` instead of blocking. `Some n` is
the count written, which may be short. A window outside the block is `Err`,
as for `netSendBytesFrom`.

## Time

### `wallTimeSec`

```
wallTimeSec : Unit -> <Clock> Float
```

The wall-clock time in seconds since the epoch.

### `monotonicSec`

```
monotonicSec : Unit -> <Clock> Float
```

A monotonic clock reading in seconds, for measuring intervals.

### `sleepMs`

```
sleepMs : Int -> <Clock> Unit
```

Pauses the program for a number of milliseconds.

### `fetchText`

```
fetchText : (url : String) -> <Net url> Result String String
```

Fetches a URL with an HTTP GET. A 2xx response gives `Ok body`, decoding
the body leniently when it is not valid UTF-8; any other status gives
`Err "<status> <statusText>"`, and a request that fails to complete, or a URL
that is not http or https, gives `Err <message>`. A URL outside a `Net`
bound of the call is not fetched, and under a bound that leaves any URL out
a redirect is not followed: both give an `Err` that begins `ENOTCAPABLE`.
Available only on the `wasmgc/edge` target, under a host with JSPI; every
other target refuses it at check time.

### `allocBytes`

```
allocBytes : Unit -> <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout> Float
```

The total number of bytes the program has allocated.

## Random numbers

### `randomInt`

```
randomInt : Int -> Int -> <Rand> Int
```

A random integer between its two arguments, inclusive. Seeded per run
unless `setSeed` or `MEDAKA_SEED` fixes the stream; for key material use
`osEntropyBytes`.

### `randomBool`

```
randomBool : Unit -> <Rand> Bool
```

A random boolean. Seeded per run unless `setSeed` or `MEDAKA_SEED` fixes
the stream; for key material use `osEntropyBytes`.

### `randomFloat`

```
randomFloat : Unit -> <Rand> Float
```

A random float. Seeded per run unless `setSeed` or `MEDAKA_SEED` fixes the
stream; for key material use `osEntropyBytes`.

### `randomChar`

```
randomChar : Unit -> <Rand> Char
```

A random character. Seeded per run unless `setSeed` or `MEDAKA_SEED` fixes
the stream; for key material use `osEntropyBytes`.

### `setSeed`

```
setSeed : Int -> <Rand> Unit
```

Seeds the random number generator, making the following draws repeatable:
the same seed gives the same draws on every engine. Without it the stream is
seeded per run (see `MEDAKA_SEED` for a repeatable run without editing the
program). For key material use `osEntropyBytes`.

### `randomState`

```
randomState : Unit -> <Rand> U64
```

The complete RNG state, for replay or an isolated stream. Capturing it does
not draw a value, but it does fix the per-run seed if nothing has seeded the
generator yet. `osEntropyBytes` is a separate source that never reads it.

### `restoreRandomState`

```
restoreRandomState : U64 -> <Rand> Unit
```

Restores a state captured by `randomState`, including all 64 bits.

### `osEntropyBytes`

```
osEntropyBytes : Int -> <Rand> Array Int
```

Exactly the given number of bytes from the operating system's entropy
source. Independent of `setSeed`. Panics for a negative length or when the
source fails.

## Hashing

### `hashInt`

```
hashInt : Int -> Int
```

The hash of an integer.

### `hashFloat`

```
hashFloat : Float -> Int
```

The hash of a float.

### `hashString`

```
hashString : String -> Int
```

The hash of a string.

### `hashStringHex`

```
hashStringHex : String -> String
```

A 64-bit digest of a string's UTF-8 bytes, as 16 lowercase hex
characters. Unlike `hashString` it is wide enough to key a cache on, and it
agrees with `hashFile` on equal bytes. Not cryptographic.

### `hashFile`

```
hashFile : (path : String) -> <FileRead path> Result String String
```

The same digest over a file's bytes, or `Err` with the host's message.
The bytes are hashed raw, so a file that is not valid UTF-8 is hashed, not
refused.

### `hashChar`

```
hashChar : Char -> Int
```

The hash of a character.

### `hashBool`

```
hashBool : Bool -> Int
```

The hash of a boolean.

## Numbers

### `pi`

```
pi : Float
```

The constant π.

### `e`

```
e : Float
```

The constant e, the base of natural logarithms.

### `intMinBound`

```
intMinBound : Int
```

The smallest `Int`.

### `intMaxBound`

```
intMaxBound : Int
```

The largest `Int`.

### `charMinBound`

```
charMinBound : Char
```

The smallest `Char`, U+0000.

### `charMaxBound`

```
charMaxBound : Char
```

The largest `Char`, U+10FFFF.

### `intToFloat`

```
intToFloat : Int -> Float
```

An integer as a float.

### `floatToInt`

```
floatToInt : Float -> Int
```

A float truncated towards zero as an integer.

### `floatRem`

```
floatRem : Float -> Float -> Float
```

The remainder of `a / b` with the sign of `a`, as the `%` operator
computes it for floats.

### `bitAnd`

```
bitAnd : Int -> Int -> Int
```

Bitwise and.

### `bitOr`

```
bitOr : Int -> Int -> Int
```

Bitwise or.

### `bitXor`

```
bitXor : Int -> Int -> Int
```

Bitwise exclusive or.

### `shiftLeft`

```
shiftLeft : Int -> Int -> Int
```

The first argument shifted left by the second, in bits. The bits shifted
past bit 62 are discarded, so bit 62 becomes the sign, and an amount of 63
or more gives `0`. A negative amount panics.

### `shiftRight`

```
shiftRight : Int -> Int -> Int
```

The first argument shifted right by the second, in bits, each vacated bit
a copy of the sign. An amount of 63 or more gives `0`, or `-1` for a
negative value. A negative amount panics.

### `bitNot`

```
bitNot : Int -> Int
```

Bitwise complement.

## Math

### `sqrt`

```
sqrt : Float -> Float
```

The square root.

### `cbrt`

```
cbrt : Float -> Float
```

The cube root.

### `exp`

```
exp : Float -> Float
```

e raised to the given power.

### `log`

```
log : Float -> Float
```

The natural logarithm.

### `log2`

```
log2 : Float -> Float
```

The base-2 logarithm.

### `log10`

```
log10 : Float -> Float
```

The base-10 logarithm.

### `sin`

```
sin : Float -> Float
```

The sine of an angle in radians.

### `cos`

```
cos : Float -> Float
```

The cosine of an angle in radians.

### `tan`

```
tan : Float -> Float
```

The tangent of an angle in radians.

### `asin`

```
asin : Float -> Float
```

The arc sine, in radians.

### `acos`

```
acos : Float -> Float
```

The arc cosine, in radians.

### `atan`

```
atan : Float -> Float
```

The arc tangent, in radians.

### `sinh`

```
sinh : Float -> Float
```

The hyperbolic sine.

### `cosh`

```
cosh : Float -> Float
```

The hyperbolic cosine.

### `tanh`

```
tanh : Float -> Float
```

The hyperbolic tangent.

### `floor`

```
floor : Float -> Float
```

The largest integral value not greater than the argument.

### `ceil`

```
ceil : Float -> Float
```

The smallest integral value not less than the argument.

### `round`

```
round : Float -> Float
```

The nearest integral value, with halves rounded away from zero.

### `trunc`

```
trunc : Float -> Float
```

The integral part of the argument, rounding towards zero.

### `pow`

```
pow : Float -> Float -> Float
```

The first argument raised to the power of the second.

### `atan2`

```
atan2 : Float -> Float -> Float
```

The angle in radians of the point `(x, y)`, given as `atan2 y x`.

### `hypot`

```
hypot : Float -> Float -> Float
```

The length of the hypotenuse, `sqrt (x * x + y * y)`, without
intermediate overflow.

### `intBitsToFloat`

```
intBitsToFloat : Int -> Float
```

The float whose IEEE 754 bit pattern is the given integer.

### `floatToBytes64`

```
floatToBytes64 : Float -> Array Int
```

A float as its eight big-endian IEEE 754 bytes, `0` to `255` each.

## Rendering

### `intToString`

```
intToString : Int -> String
```

An integer in decimal.

### `floatToString`

```
floatToString : Float -> String
```

A float in decimal.

### `floatToFixed`

```
floatToFixed : Int -> Float -> String
```

A float with a fixed number of digits after the point, the digit count
first. The text is rounded from the float's exact binary value, with exact
ties going to the even digit, and a value that rounds to zero keeps its sign.
NaN and the infinities print as `floatToString` prints them. It is only
ever called with `0` to `100` digits, by `float.toFixed`.

### `floatToSignificant`

```
floatToSignificant : Int -> Float -> String
```

A float to a number of significant digits, the digit count first, as C
writes `%.*g`. The digits are rounded from the float's exact binary value, with
exact ties going to the even digit, and trailing zeros go with the point. The
text is in fixed notation when the decimal exponent of the rounded value is
from `-4` up to one below the digit count, and in exponent notation (`1e+06`)
otherwise. Zero is `0` and negative zero is `-0`. NaN and the infinities
print as `floatToString` prints them. It is only ever called with `1` to `100`
digits, by `float.toSignificant`.

## Arrays

### `arrayLength`

```
arrayLength : Array a -> Int
```

The number of elements.

### `arrayMake`

```
arrayMake : Int -> a -> Array a
```

A new array of the given length, every element a copy of the value. A
negative length panics.

### `arrayMakeWith`

```
arrayMakeWith : Int -> (Int -> <e> a) -> <e> Array a
```

A new array of the given length whose element at each index is the
function applied to that index. A negative length panics.

### `arrayCopy`

```
arrayCopy : Array a -> Array a
```

A new array with the same elements.

### `arrayFromList`

```
arrayFromList : List a -> Array a
```

A new array holding the elements of a list.

## Byte blocks

### `byteBlockLength`

```
byteBlockLength : ByteBlock -> Int
```

The number of bytes.

### `byteBlockToIntArray`

```
byteBlockToIntArray : ByteBlock -> Array Int
```

A new array holding each byte as an `Int` in the range 0 to 255.

### `byteBlockFromString`

```
byteBlockFromString : String -> ByteBlock
```

A new block holding the UTF-8 encoding of a string.

## Strings

### `stringToChars`

```
stringToChars : String -> Array Char
```

The codepoints of a string.

### `stringFromChars`

```
stringFromChars : Array Char -> String
```

A string built from an array of characters.

### `stringToUtf8Bytes`

```
stringToUtf8Bytes : String -> Array Int
```

The UTF-8 encoding of a string, one byte (`0` to `255`) per element.

### `stringFromUtf8Bytes`

```
stringFromUtf8Bytes : Array Int -> String
```

The string encoded by an array of UTF-8 bytes. Only the low eight bits
of each element are used, and each ill-formed sequence becomes one U+FFFD
per maximal subpart.

### `charToStr`

```
charToStr : Char -> String
```

A one-character string.

### `charCode`

```
charCode : Char -> Int
```

A character's codepoint.

### `charFromCode`

```
charFromCode : Int -> Option Char
```

The character with a codepoint, or `None` when the codepoint is not a
Unicode scalar value.

### `stringLength`

```
stringLength : String -> Int
```

The number of codepoints in a string.

### `stringByteLength`

```
stringByteLength : String -> Int
```

The number of UTF-8 bytes in a string.

### `stringSlice`

```
stringSlice : Int -> Int -> String -> String
```

The characters at positions `[lo, hi)`, clamped to the string.

### `stringConcat`

```
stringConcat : List String -> String
```

The strings joined end to end.

### `stringIndexOf`

```
stringIndexOf : String -> String -> Option Int
```

The position of the first occurrence of the first string in the second,
or `None`.

### `stringStartsWith`

```
stringStartsWith : String -> String -> Bool
```

Whether the second string begins with the first.

### `stringEndsWith`

```
stringEndsWith : String -> String -> Bool
```

Whether the second string ends with the first.

### `stringCountOccurrences`

```
stringCountOccurrences : String -> String -> Int
```

The number of non-overlapping occurrences of the first string in the
second; `0` for an empty needle.

### `stringLastIndexOf`

```
stringLastIndexOf : String -> String -> Option Int
```

The position of the last occurrence of the first string in the second,
or `None`. Occurrences may overlap; an empty needle is at the end.

### `stringToInt`

```
stringToInt : String -> Option Int
```

The integer written in decimal in the string, with an optional leading
`-` or `+`, or `None` for an empty or non-numeric string or a value outside
the `Int` range.

### `stringJoin`

```
stringJoin : String -> List String -> String
```

The strings joined with the first between each adjacent pair.

### `stringReverse`

```
stringReverse : String -> String
```

The string with its codepoints in reverse order.

### `stringCompare`

```
stringCompare : String -> String -> Ordering
```

The ordering of two strings, by codepoint.

### `stringToFloat`

```
stringToFloat : String -> Option Float
```

The float written in a string, or `None`.

## Characters

### `charIsAlpha`

```
charIsAlpha : Char -> Bool
```

Whether a character is an ASCII letter.

### `charIsSpace`

```
charIsSpace : Char -> Bool
```

Whether a character is ASCII whitespace.

### `charIsUpper`

```
charIsUpper : Char -> Bool
```

Whether a character is an ASCII uppercase letter.

### `charIsLower`

```
charIsLower : Char -> Bool
```

Whether a character is an ASCII lowercase letter.

### `charIsPunct`

```
charIsPunct : Char -> Bool
```

Whether a character is ASCII and in a Unicode punctuation category. The
ASCII symbols `$`, `+`, `<`, `=`, `>`, `^`, `|`, `~` and the backtick
are not, and no non-ASCII character is; `char.isPunctAscii` accepts all
32 ASCII punctuation characters.

### `charToUpper`

```
charToUpper : Char -> Char
```

An ASCII letter in uppercase. Any other character is unchanged.

### `charToLower`

```
charToLower : Char -> Char
```

An ASCII letter in lowercase. Any other character is unchanged.

### `stringToUpper`

```
stringToUpper : String -> String
```

A string with every ASCII letter in uppercase.

### `stringToLower`

```
stringToLower : String -> String
```

A string with every ASCII letter in lowercase.

## Child processes

### `processSubmitRaw`

```
processSubmitRaw : (program : String) -> List String -> String -> List (String, String) -> Int -> Int -> Int -> Int -> <Exec program> Result (Int, Int, String) (LaunchTicket program)
```

The primitive behind `process.submit`. The four integers choose what
standard input, output and error are connected to, and the process group.
An error is a code for the kind of failure, the host's error number, and
the name of the step that failed, which `process` decodes into a
`process.ProcessError`.

### `processStartRaw`

```
processStartRaw : (program : String) -> List String -> String -> List (String, String) -> Int -> Int -> Int -> Int -> <Exec program> Result (Int, Int, String, Option (LaunchTicket program)) (Process program)
```

The primitive behind `process.start`, with the arguments of
`processSubmitRaw`. An error also carries a ticket when a child may still
exist.

### `processRetryStartRaw`

```
processRetryStartRaw : LaunchTicket p -> <Exec p> Result (Int, Int, String, Option (LaunchTicket p)) (Process p)
```

The primitive behind `process.retryStart`.

### `processCheckStartRaw`

```
processCheckStartRaw : LaunchTicket p -> <Exec p> Result (Int, Int, String) (Int, Option (Process p), Option (Int, Int, String))
```

The primitive behind `process.checkStart`. The result is a code for
where the launch stands, the process when it has started, and the error
when it has failed.

### `processAbortStartRaw`

```
processAbortStartRaw : LaunchTicket p -> <Exec p> Result (Int, Int, String) (Int, Option (Process p), Option (Int, Int, String))
```

The primitive behind `process.abortStart`, with the result of
`processCheckStartRaw`.

### `processPollExitRaw`

```
processPollExitRaw : Process p -> <Exec p> Result (Int, Int, String) (Option (Int, Int, Bool))
```

The primitive behind `process.pollExit`. An exit is a code for how the
child ended, its exit code or signal number, and whether it left a core
dump.

### `processCloseStdinRaw`

```
processCloseStdinRaw : Process p -> <Exec p> Result (Int, Int, String) Unit
```

The primitive behind `process.closeStdin`.

### `processDisposeRaw`

```
processDisposeRaw : Process p -> <Exec p> Result (Int, Int, String) Unit
```

The primitive behind `process.dispose`.

### `processSignalRaw`

```
processSignalRaw : Process p -> Int -> <Exec p> Result (Int, Int, String) Unit
```

The primitive behind `process.signal`: `0` asks the child to exit and
`1` kills it.

### `processTryReadRaw`

```
processTryReadRaw : Process p -> Int -> Int -> <Exec p> Result (Int, Int, String) (Option ByteBlock)
```

The primitive behind `process.tryRead`: the stream, `1` for standard
output or `2` for standard error, then the most bytes to read.

### `processTryWriteRaw`

```
processTryWriteRaw : Process p -> ByteBlock -> Int -> Int -> <Exec p> Result (Int, Int, String) (Option Int)
```

The primitive behind `process.tryWrite`: the bytes, then the offset to
start at and the number of bytes to write.

### `processStreamFdRaw`

```
processStreamFdRaw : Process p -> Int -> <Exec p> Result (Int, Int, String) Int
```

The primitive behind `process.streamFd` and `process.exitFd`.

### `processPidRaw`

```
processPidRaw : Process p -> <Exec p> Result (Int, Int, String) Int
```

The primitive behind `process.pid`.

## Standard streams as a channel

### `StdioToken`

```
extern data StdioToken
```

The program's standard input and output, held open as a byte channel.
`stdio_async.Stdio` wraps one, and that module is the form to use.

### `stdioOpenRaw`

```
stdioOpenRaw : Unit -> <Signal, Stderr, Stdin, Stdout> Result (Int, Int, String) StdioToken
```

The primitive behind `stdio_async.open`. An error is a code for the kind
of failure, the host's error number, and a fixed label naming the step that
failed, not the host's message. The row lists `Stderr` because text printed
while the channel is open goes to standard error, and `Signal` because the
signals that ask a program to end are held back until it is released.

### `stdioTryReadRaw`

```
stdioTryReadRaw : StdioToken -> Int -> <Stdin> Result (Int, Int, String) (Option ByteBlock)
```

Reads up to the given number of bytes from the channel without waiting.
`None` means nothing is available yet, and an empty block is end of input.

### `stdioTryWriteRaw`

```
stdioTryWriteRaw : StdioToken -> ByteBlock -> Int -> Int -> <Stdout> Result (Int, Int, String) (Option Int)
```

Writes bytes of a block to the channel without waiting: the block, the
offset to start at, and the number of bytes. `None` means the output is
full, and otherwise the result is the number of bytes written.

### `stdioFdRaw`

```
stdioFdRaw : StdioToken -> Int -> <Stdin, Stdout> Result (Int, Int, String) Int
```

The descriptor number of one side of the channel, `0` for input and `1`
for output, for waiting with `async.waitRead` and `async.waitWrite`.

### `stdioReleaseRaw`

```
stdioReleaseRaw : StdioToken -> <Stdin, Stdout> Result (Int, Int, String) Unit
```

The primitive behind `stdio_async.release`.

