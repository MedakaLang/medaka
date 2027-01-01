# runtime

> These are the host primitives. They are in scope everywhere without an
> import, and their `<type><Op>` names (`stringToUpper`, `intToString`)
> mark them as the primitive layer. Prefer the library name where one
> exists (`string.toUpperAscii`, `float.parse`), and reach for a name on this
> page only when no library module covers it.

The functions built into the runtime: output, input, files, text and math.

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

[Source of `putStr`](../../stdlib/runtime.mdk#L31)

### `putStrLn`

```
putStrLn : String -> <Stdout> Unit
```

Writes a string and a newline to standard output.

[Source of `putStrLn`](../../stdlib/runtime.mdk#L34)

### `ePutStr`

```
ePutStr : String -> <Stderr> Unit
```

Writes a string to standard error.

[Source of `ePutStr`](../../stdlib/runtime.mdk#L38)

### `ePutStrLn`

```
ePutStrLn : String -> <Stderr> Unit
```

Writes a string and a newline to standard error.

[Source of `ePutStrLn`](../../stdlib/runtime.mdk#L41)

### `flushStdout`

```
flushStdout : Unit -> <Stdout> Unit
```

Flushes buffered standard output.

[Source of `flushStdout`](../../stdlib/runtime.mdk#L45)

## Input

### `readLine`

```
readLine : Unit -> <Stdin> String
```

Reads one line from standard input, without its LF and a CR just before
it, as `file.readLine` reads a line. Bytes that are not valid UTF-8 read as
U+FFFD, one per ill-formed sequence.

```medaka
main =
  putStr "name: "
  flushStdout ()
  println "hello, \{readLine ()}"
```

[Source of `readLine`](../../stdlib/runtime.mdk#L59)

### `readLineOpt`

```
readLineOpt : Unit -> <Stdin> Option String
```

Types: [`Option`](core.md#option)

Reads one line from standard input, or `None` at end of input. The line
ends as `readLine`'s does. Bytes that are not valid UTF-8 read as U+FFFD,
one per ill-formed sequence.

An empty line is `Some ""`, so a loop ends at `None` and not at a blank
line:

```medaka
countLines : Int -> <Stdin> Int
countLines n = match readLineOpt ()
  Some _ => countLines (n + 1)
  None => n

main = println (countLines 0)
```

[Source of `readLineOpt`](../../stdlib/runtime.mdk#L76)

### `readAll`

```
readAll : Unit -> <Stdin> String
```

Reads all of standard input. Bytes that are not valid UTF-8 read as
U+FFFD, one per ill-formed sequence. A read that fails, rather than reaching
the end of input, stops the program with the runtime error `E-STDIN-READ`;
so do the other readers here.

```medaka
import string.{words}

main = println (length (words (readAll ())))
```

[Source of `readAll`](../../stdlib/runtime.mdk#L88)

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

[Source of `readAllBytes`](../../stdlib/runtime.mdk#L96)

### `readExactly`

```
readExactly : Int -> <Stdin> Option String
```

Types: [`Option`](core.md#option)

Reads exactly the given number of bytes from standard input, or `None`
at end of input or on a short read. Like every string read from outside the
program, each ill-formed UTF-8 sequence becomes U+FFFD, so the result's
UTF-8 length can differ from the count.

[Source of `readExactly`](../../stdlib/runtime.mdk#L102)

## Mutable references

### `Ref`

```
Ref : a -> Ref a
```

A new mutable cell holding a value. Read it with `!r` and write it
with `r := v`.

[Source of `Ref`](../../stdlib/runtime.mdk#L108)

## Files

### `readFile`

```
readFile : (path : String) -> <FileRead path> Result String String
```

Types: [`Result`](core.md#result)

The contents of a file as a string, or `Err` with the host's message.
A file that is not valid UTF-8 is an `Err` naming the path; read it with
`readFileBytes`.

[Source of `readFile`](../../stdlib/runtime.mdk#L173)

### `copyFileRaw`

```
copyFileRaw : (src : String) -> (dst : String) -> <FileRead src, FileWrite dst> Result String Unit
```

Types: [`Result`](core.md#result)

Copies bytes after reading the complete source. The source is staged in
temporary disk space before the destination is opened.

[Source of `copyFileRaw`](../../stdlib/runtime.mdk#L177)

### `readFileBytes`

```
readFileBytes : (path : String) -> <FileRead path> Result String (Array Int)
```

Types: [`Result`](core.md#result)

The contents of a file as bytes, `0` to `255` each, or `Err` with the
host's message.

[Source of `readFileBytes`](../../stdlib/runtime.mdk#L183)

### `writeFile`

```
writeFile : (path : String) -> String -> <FileWrite path> Result String Unit
```

Types: [`Result`](core.md#result)

Writes a string to a file, replacing any existing contents.

[Source of `writeFile`](../../stdlib/runtime.mdk#L220)

### `writeFileBytes`

```
writeFileBytes : (path : String) -> Array Int -> <FileWrite path> Result String Unit
```

Types: [`Result`](core.md#result)

Writes bytes, `0` to `255` each, to a file, replacing any existing
contents.

[Source of `writeFileBytes`](../../stdlib/runtime.mdk#L226)

### `writeFileMode`

```
writeFileMode : (path : String) -> Int -> String -> <FileWrite path> Result String Unit
```

Types: [`Result`](core.md#result)

Writes a string to a file, replacing any existing contents, and leaves
the file at exactly the permission bits the given mode names (`384` is
`rw-------`, `420` is `rw-r--r--`).

The contents never exist at a wider mode: the mode is set on the open
file before the first byte is written, so neither the process umask nor a
pre-existing file's own mode can widen the result.

[Source of `writeFileMode`](../../stdlib/runtime.mdk#L237)

### `appendFile`

```
appendFile : (path : String) -> String -> <FileWrite path> Result String Unit
```

Types: [`Result`](core.md#result)

Appends a string to a file, creating it when it does not exist.

[Source of `appendFile`](../../stdlib/runtime.mdk#L243)

### `appendFileExceptStdout`

```
appendFileExceptStdout : (path : String) -> String -> <FileWrite path> Result String Unit
```

Types: [`Result`](core.md#result)

Appends to a regular file, creating it if absent, while excluding stdout.
The opened file is checked against stdout by device and inode before any
bytes are written through that same descriptor. Other file kinds, stdout
aliases, and failures to inspect either descriptor return `Err`.

[Source of `appendFileExceptStdout`](../../stdlib/runtime.mdk#L251)

### `fileExists`

```
fileExists : (path : String) -> <FileRead path> Bool
```

Whether a path exists.

[Source of `fileExists`](../../stdlib/runtime.mdk#L256)

### `pathEntryExists`

```
pathEntryExists : (path : String) -> <FileRead path> Bool
```

Whether the path names a directory entry, including a dangling symbolic
link. A trailing slash requires the target to be a directory.

[Source of `pathEntryExists`](../../stdlib/runtime.mdk#L260)

### `fileMode`

```
fileMode : (path : String) -> <FileRead path> Result String Int
```

Types: [`Result`](core.md#result)

A path's permission bits, `0` to `4095` (`384` is `rw-------`), or
`Err` with the host's message. Symbolic links are followed.

[Source of `fileMode`](../../stdlib/runtime.mdk#L264)

### `canonicalizePath`

```
canonicalizePath : (path : String) -> <FileRead path> Result String String
```

Types: [`Result`](core.md#result)

The absolute path with `.`, `..`, and symbolic links resolved, or
`Err` with the host's message when it cannot be resolved (a missing
path is `ENOENT`; a path the granted authority refuses is
`Err "ENOTCAPABLE: …"`). A resolved path whose bytes are not valid UTF-8 reads
with U+FFFD in their place, and so may not name the entry it came from.

[Source of `canonicalizePath`](../../stdlib/runtime.mdk#L271)

### `listDir`

```
listDir : (path : String) -> <FileRead path> Result String (List String)
```

Types: [`Result`](core.md#result)

The names of the entries in a directory. A name whose bytes are not
valid UTF-8 reads with U+FFFD in their place, so two such names can read
alike and a returned name may not open the entry it came from. The order
of the names is unspecified; sort them, or walk with `fs.walkFiles`, for a
stable one.

[Source of `listDir`](../../stdlib/runtime.mdk#L279)

### `makeDir`

```
makeDir : (path : String) -> <FileWrite path> Result String Unit
```

Types: [`Result`](core.md#result)

Creates a directory.

[Source of `makeDir`](../../stdlib/runtime.mdk#L287)

### `removeFile`

```
removeFile : (path : String) -> <FileWrite path> Result String Unit
```

Types: [`Result`](core.md#result)

Deletes a file.

[Source of `removeFile`](../../stdlib/runtime.mdk#L290)

### `rename`

```
rename : (src : String) -> (dst : String) -> <FileWrite src, FileWrite dst> Result String Unit
```

Types: [`Result`](core.md#result)

Moves or renames a path. A `src` that is a symbolic link is refused
(`ENOTCAPABLE`): `renameLink` moves one.

[Source of `rename`](../../stdlib/runtime.mdk#L294)

### `renameLink`

```
renameLink : (src : String) -> (dst : String) -> <FileWrite src, FileWrite dst, FileLink> Result String Unit
```

Types: [`Result`](core.md#result)

Moves or renames a symbolic link, as `rename` does any other entry. The
text the link holds is not read or changed, so a relative target is read
against the link's new directory. A `src` that is not a link is an `Err`
(`EINVAL`).

[Source of `renameLink`](../../stdlib/runtime.mdk#L302)

### `fsync`

```
fsync : (path : String) -> <FileWrite path> Result String Unit
```

Types: [`Result`](core.md#result)

Flushes a path's contents to durable storage. Works on a regular file or
a directory; the durability of a `rename` is a property of the containing
directory, not of either file.

[Source of `fsync`](../../stdlib/runtime.mdk#L309)

### `removeDir`

```
removeDir : (path : String) -> <FileWrite path> Result String Unit
```

Types: [`Result`](core.md#result)

Removes an empty directory.

[Source of `removeDir`](../../stdlib/runtime.mdk#L312)

### `statFile`

```
statFile : (path : String) -> <FileRead path> Result String (Int, Bool, Bool, Float)
```

Types: [`Result`](core.md#result)

A path's size in bytes, whether it is a directory, whether it is a
regular file, and its modification time in seconds since the Unix epoch,
with the fraction the host keeps. `fs.stat` returns the same as a record.

[Source of `statFile`](../../stdlib/runtime.mdk#L317)

### `isSymlink`

```
isSymlink : (path : String) -> <FileRead path> Result String Bool
```

Types: [`Result`](core.md#result)

Whether the entry at a path is itself a symbolic link, judged without
following it: `Ok True` for a link, a dangling one included, `Ok False` for
a file, a directory or anything else, and `Err` with the host's message
when the entry cannot be examined (a missing path is `ENOENT`).

[Source of `isSymlink`](../../stdlib/runtime.mdk#L324)

### `setFileMode`

```
setFileMode : (path : String) -> Int -> <FileWrite path> Result String Unit
```

Types: [`Result`](core.md#result)

Sets a path's permission bits to the integer, which names them
(`0o755` is `rwxr-xr-x`) and must lie in `0` to `4095`, else it is an `Err`.
It acts on the entry itself and never follows a symbolic link: a path
that is a link is an `Err` on Linux and has its own mode changed on macOS.

[Source of `setFileMode`](../../stdlib/runtime.mdk#L330)

### `makeTempDir`

```
makeTempDir : (prefix : String) -> <FileWrite> Result String String
```

Types: [`Result`](core.md#result)

Makes a new, empty directory that only its owner can use, and returns
its absolute path. The directory is made under the one the `TMPDIR`
variable names (`/tmp` when it is unset or empty) and its name starts with
`prefix`, which must not contain `/`. The caller removes it.

[Source of `makeTempDir`](../../stdlib/runtime.mdk#L338)

### `readLink`

```
readLink : (path : String) -> <FileRead path> Result String String
```

Types: [`Result`](core.md#result)

The text a symbolic link holds, as it was stored: a relative target stays
relative and is not resolved, and a target of any length comes back whole.
It is `Err` with the host's message when the path is not a link (`EINVAL`) or
cannot be examined (a missing path is `ENOENT`).

[Source of `readLink`](../../stdlib/runtime.mdk#L344)

### `createSymlink`

```
createSymlink : (target : String) -> (path : String) -> <FileWrite path, FileLink> Result String Unit
```

Types: [`Result`](core.md#result)

Makes `path` a symbolic link that holds `target`, which is stored as
written and need not exist. It never replaces: a `path` that exists, of any
kind, is an `Err` (`EEXIST`).

[Source of `createSymlink`](../../stdlib/runtime.mdk#L349)

### `setModifiedTime`

```
setModifiedTime : (path : String) -> Float -> <FileWrite path> Result String Unit
```

Types: [`Result`](core.md#result)

Sets a file's modification time, and its access time to the same instant,
to a number of seconds since the Unix epoch, with the fraction the host
keeps (nanoseconds on Linux and macOS). It follows a symbolic link, as
`statFile` does. A time that is negative or not finite is an `Err`.

[Source of `setModifiedTime`](../../stdlib/runtime.mdk#L357)

## Processes and environment

### `args`

```
args : Unit -> List String
```

The command-line arguments after the program name. Bytes that are not
valid UTF-8 read as U+FFFD, one per ill-formed sequence.

[Source of `args`](../../stdlib/runtime.mdk#L365)

### `getEnv`

```
getEnv : (name : String) -> <Env name> Option String
```

Types: [`Option`](core.md#option)

The value of an environment variable, or `None` when it is unset.
Bytes that are not valid UTF-8 read as U+FFFD, one per ill-formed sequence.

```medaka
main = match getEnv "HOME"
  Some home => println home
  None => println "HOME is not set"
```

[Source of `getEnv`](../../stdlib/runtime.mdk#L376)

### `executablePath`

```
executablePath : Unit -> <Env> String
```

The absolute path of the running executable. Bytes that are not valid
UTF-8 read as U+FFFD, one per ill-formed sequence.

[Source of `executablePath`](../../stdlib/runtime.mdk#L380)

### `currentDir`

```
currentDir : Unit -> <Env> Result String String
```

Types: [`Result`](core.md#result)

The absolute path of the process's current directory, or `Err` with the
system's message when it cannot be read, for instance because the
directory has been removed. Bytes that are not valid UTF-8 read as U+FFFD,
one per ill-formed sequence.

[Source of `currentDir`](../../stdlib/runtime.mdk#L386)

### `environment`

```
environment : Unit -> <Env> List (String, String)
```

Every environment variable as (name, value), in the order the system
lists them. An entry with no `=` is left out, and a value may contain `=`.
Bytes that are not valid UTF-8 read as U+FFFD, one per ill-formed sequence.

[Source of `environment`](../../stdlib/runtime.mdk#L391)

### `buildTarget`

```
buildTarget : Unit -> String
```

The processor type and the operating system this program was built for,
such as `"x86_64-linux"`. `env.arch` and `env.os` give each a type.

[Source of `buildTarget`](../../stdlib/runtime.mdk#L395)

### `processIdRaw`

```
processIdRaw : Unit -> <Env> Int
```

The primitive behind `env.pid`.

[Source of `processIdRaw`](../../stdlib/runtime.mdk#L398)

### `hostNameRaw`

```
hostNameRaw : Unit -> <Env> String
```

The primitive behind `env.hostName`: the empty text when the system
reports none. Bytes that are not valid UTF-8 read as U+FFFD, one per
ill-formed sequence.

[Source of `hostNameRaw`](../../stdlib/runtime.mdk#L403)

### `cpuCountRaw`

```
cpuCountRaw : Unit -> <Env> Int
```

The primitive behind `env.cpuCount`.

[Source of `cpuCountRaw`](../../stdlib/runtime.mdk#L406)

### `runCommand`

```
runCommand : (program : String) -> List String -> <Exec program> Result String (Int, String, String)
```

Types: [`Result`](core.md#result)

Runs a program with arguments and waits for it. `Ok` carries the exit
code, the captured standard output, and the captured standard error; a
non-zero exit code is still `Ok`. A program that cannot be executed (no
file of that name, or one that is not executable) is `Ok` too, with the exit
code 127 and the host's message as its standard error. `Err` carries the
host's message when the run could not be started or its exit status could
not be read back, and begins `ENOTCAPABLE` when the file that would run is
outside an `Exec` bound of the call. A `program` written
without a `/` is looked up in `PATH`. The program inherits the environment,
the working directory, and the standard input. The captured output is read as UTF-8:
bytes that are not valid UTF-8 read as U+FFFD, so output that is binary
data does not come back unchanged.

```medaka
main = match runCommand "git" ["rev-parse", "HEAD"]
  Ok (0, out, _) => putStr out
  Ok (code, _, err) => putStr "git ended with \{code}: \{err}"
  Err message => println "git did not start: \{message}"
```

[Source of `runCommand`](../../stdlib/runtime.mdk#L444)

### `runCommandBatch`

```
runCommandBatch : (program : String) -> Int -> List (List String) -> <Exec program> List (Result String (Int, String, String))
```

Types: [`Result`](core.md#result)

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

[Source of `runCommandBatch`](../../stdlib/runtime.mdk#L461)

### `exit`

```
exit : Int -> a
```

Ends the program with an exit code. The call does not return, so it
stands where a value of any type is due, as `panic` does.

```medaka
main = match fileExists "medaka.toml"
  True => println "found a project"
  False =>
    ePutStrLn "no medaka.toml here"
    exit 1
```

[Source of `exit`](../../stdlib/runtime.mdk#L481)

### `panic`

```
panic : String -> a
```

Aborts the program with a message. Panics cannot be caught.

```medaka
-- The caller has checked that the list is not empty.
largest : List Int -> Int
largest [] = panic "largest: empty list"
largest (x :: rest) = fold max x rest
```

[Source of `panic`](../../stdlib/runtime.mdk#L491)

## Networking

### `netResolve`

```
netResolve : (host : String) -> <Net host> Result String (List String)
```

Types: [`Result`](core.md#result)

The numeric addresses a host name resolves to.

[Source of `netResolve`](../../stdlib/runtime.mdk#L627)

### `netTcpConnect`

```
netTcpConnect : (host : String) -> Int -> <Net host> Result String (Socket host)
```

Types: [`Result`](core.md#result), [`Socket`](core.md#socket)

Opens a TCP connection to a host and port.

[Source of `netTcpConnect`](../../stdlib/runtime.mdk#L630)

### `netTcpListen`

```
netTcpListen : (host : String) -> Int -> <Net host> Result String (ListenSocket host)
```

Types: [`Result`](core.md#result), [`ListenSocket`](core.md#listensocket)

Starts listening for TCP connections on an address and port. Port `0`
picks a free port. The empty address is every interface.

[Source of `netTcpListen`](../../stdlib/runtime.mdk#L636)

### `netListenPort`

```
netListenPort : ListenSocket a -> <Net a> Result String Int
```

Types: [`ListenSocket`](core.md#listensocket), [`Result`](core.md#result)

The port a listener is bound to. Use it after listening on port `0`.

[Source of `netListenPort`](../../stdlib/runtime.mdk#L641)

### `netTcpAccept`

```
netTcpAccept : ListenSocket a -> <Net a> Result String (Socket a)
```

Types: [`ListenSocket`](core.md#listensocket), [`Result`](core.md#result), [`Socket`](core.md#socket)

Waits for the next connection on a listener. The connection is at the
listener's authority: it is reached through the address the listener was
granted.

[Source of `netTcpAccept`](../../stdlib/runtime.mdk#L646)

### `netSend`

```
netSend : Socket h -> Array Int -> <Net h> Result String Int
```

Types: [`Socket`](core.md#socket), [`Result`](core.md#result)

Sends bytes on a connection. The result is the number of bytes
written, which may be fewer than given.

[Source of `netSend`](../../stdlib/runtime.mdk#L650)

### `netSendFrom`

```
netSendFrom : Socket h -> Array Int -> Int -> <Net h> Result String Int
```

Types: [`Socket`](core.md#socket), [`Result`](core.md#result)

Sends bytes starting at the given offset into the array. The result is the number
of bytes written, which may be fewer than given and is limited to 64 KiB per
call so a loop can retain one array while advancing through it.

[Source of `netSendFrom`](../../stdlib/runtime.mdk#L655)

### `netRecv`

```
netRecv : Socket h -> Int -> <Net h> Result String (Array Int)
```

Types: [`Socket`](core.md#socket), [`Result`](core.md#result)

Receives up to the given number of bytes from a connection. An empty array means the
other side has closed.

[Source of `netRecv`](../../stdlib/runtime.mdk#L659)

### `netShutdown`

```
netShutdown : Socket h -> Int -> <Net h> Result String Unit
```

Types: [`Socket`](core.md#socket), [`Result`](core.md#result)

Shuts down one or both directions of a connection: `0` for reading,
`1` for writing, `2` for both.

[Source of `netShutdown`](../../stdlib/runtime.mdk#L663)

### `netClose`

```
netClose : Socket h -> <Net h> Result String Unit
```

Types: [`Socket`](core.md#socket), [`Result`](core.md#result)

Closes a connection. Closing one twice is not an error.

[Source of `netClose`](../../stdlib/runtime.mdk#L666)

### `netCloseListener`

```
netCloseListener : ListenSocket a -> <Net a> Result String Unit
```

Types: [`ListenSocket`](core.md#listensocket), [`Result`](core.md#result)

Closes a listener. Closing one twice is not an error.

[Source of `netCloseListener`](../../stdlib/runtime.mdk#L669)

### `netSetTimeout`

```
netSetTimeout : Socket h -> Int -> <Net h> Result String Unit
```

Types: [`Socket`](core.md#socket), [`Result`](core.md#result)

Sets a connection's send and receive timeout in milliseconds. `0`
means no timeout.

[Source of `netSetTimeout`](../../stdlib/runtime.mdk#L673)

### `socketFd`

```
socketFd : Socket h -> Int
```

Types: [`Socket`](core.md#socket)

The number that stands for a connection in `ioPoll`. It is no descriptor
of the system's, it grants nothing, and no later connection has the same one.

[Source of `socketFd`](../../stdlib/runtime.mdk#L677)

### `listenSocketFd`

```
listenSocketFd : ListenSocket a -> Int
```

Types: [`ListenSocket`](core.md#listensocket)

The number that stands for a listener in `ioPoll`, as `socketFd` answers
a connection's.

[Source of `listenSocketFd`](../../stdlib/runtime.mdk#L681)

### `ioPoll`

```
ioPoll : Array Int -> Array Int -> Int -> <Clock> Result String (Array Int)
```

Types: [`Result`](core.md#result)

Waits until any of the descriptors is ready, or the timeout in
milliseconds passes (`-1` waits forever). The interests are parallel to the
descriptors: bit 1 asks for readable, bit 2 for writable. The result is parallel too: bit 1 readable, bit 2 writable,
both bits on an error, a hangup or a closed socket so a retry surfaces the error. A wait
reaches no endpoint: it reads and writes nothing on any descriptor it
watches, so it is a timed wait, charged as the clock.

[Source of `ioPoll`](../../stdlib/runtime.mdk#L709)

### `netSetNonblock`

```
netSetNonblock : Socket h -> Bool -> <Net h> Result String Unit
```

Types: [`Socket`](core.md#socket), [`Result`](core.md#result)

Switches a connection's non-blocking mode on or off.

[Source of `netSetNonblock`](../../stdlib/runtime.mdk#L732)

### `netSetNonblockListener`

```
netSetNonblockListener : ListenSocket a -> Bool -> <Net a> Result String Unit
```

Types: [`ListenSocket`](core.md#listensocket), [`Result`](core.md#result)

Switches a listener's non-blocking mode on or off.

[Source of `netSetNonblockListener`](../../stdlib/runtime.mdk#L735)

### `netTryAccept`

```
netTryAccept : ListenSocket a -> <Net a> Result String (Option (Socket a))
```

Types: [`ListenSocket`](core.md#listensocket), [`Result`](core.md#result), [`Option`](core.md#option), [`Socket`](core.md#socket)

`netTcpAccept` that returns `None` instead of blocking.

[Source of `netTryAccept`](../../stdlib/runtime.mdk#L740)

### `netConnectStart`

```
netConnectStart : (host : String) -> Int -> <Net host> Result String (Socket host)
```

Types: [`Result`](core.md#result), [`Socket`](core.md#socket)

`netTcpConnect` that returns as soon as the dial is under way: the lookup
of a host name, or the handshake with an address. The result is a
non-blocking socket that is not connected yet: wait for it to become
writable, then ask `netConnectCheck` whether it arrived.

[Source of `netConnectStart`](../../stdlib/runtime.mdk#L747)

### `netConnectCheck`

```
netConnectCheck : Socket h -> <Net h> Result String (Option Unit)
```

Types: [`Socket`](core.md#socket), [`Result`](core.md#result), [`Option`](core.md#option)

Whether a socket from `netConnectStart` has finished its handshake.
`None` means not yet, so a woken task asks again rather than trusting the
wake: a dial by name is woken by the lookup, and then by the handshake with
each address this goes on to. `Err` is the dial's own failure (a name with
no address, or every address refused or unreachable) and leaves the socket
for the caller to close.

[Source of `netConnectCheck`](../../stdlib/runtime.mdk#L757)

### `netTryRecv`

```
netTryRecv : Socket h -> Int -> <Net h> Result String (Option (Array Int))
```

Types: [`Socket`](core.md#socket), [`Result`](core.md#result), [`Option`](core.md#option)

`netRecv` that returns `None` instead of blocking. `Some []` is end of
stream.

[Source of `netTryRecv`](../../stdlib/runtime.mdk#L761)

### `netTryRecvBytes`

```
netTryRecvBytes : Socket h -> Int -> <Net h> Result String (Option ByteBlock)
```

Types: [`Socket`](core.md#socket), [`Result`](core.md#result), [`Option`](core.md#option)

`netTryRecv` delivering the chunk as a packed block, one byte per byte
rather than one boxed word per byte. `Some` an empty block is end of
stream. The block is allocated for this call alone and reaches the caller
with no other reference to it.

[Source of `netTryRecvBytes`](../../stdlib/runtime.mdk#L769)

### `netTrySend`

```
netTrySend : Socket h -> Array Int -> <Net h> Result String (Option Int)
```

Types: [`Socket`](core.md#socket), [`Result`](core.md#result), [`Option`](core.md#option)

`netSend` that returns `None` instead of blocking. `Some n` is the count
written, which may be short.

[Source of `netTrySend`](../../stdlib/runtime.mdk#L775)

### `netTrySendFrom`

```
netTrySendFrom : Socket h -> Array Int -> Int -> <Net h> Result String (Option Int)
```

Types: [`Socket`](core.md#socket), [`Result`](core.md#result), [`Option`](core.md#option)

`netTrySend` starting at the given offset into the array, sending at most 64 KiB
per call, so a loop over a large payload pays only for the bytes it sends.

[Source of `netTrySendFrom`](../../stdlib/runtime.mdk#L779)

### `netSendBytesFrom`

```
netSendBytesFrom : Socket h -> ByteBlock -> Int -> Int -> <Net h> Result String Int
```

Types: [`Socket`](core.md#socket), [`Result`](core.md#result)

Sends the bytes of a block in the window between two indices, from the
first index up to but not including the second, at most 64 KiB per call.
The result is the number of bytes written, which may be fewer than asked
for.

A window outside the block, where the first index is negative, the second
is less than the first, or the second is past the block's length, is
`Err`. Unlike `netSendFrom`, which clamps its offset, the window is not
clamped: a window outside the block is a caller's mistake, and clamping
would hide it.

[Source of `netSendBytesFrom`](../../stdlib/runtime.mdk#L794)

### `netTrySendBytesFrom`

```
netTrySendBytesFrom : Socket h -> ByteBlock -> Int -> Int -> <Net h> Result String (Option Int)
```

Types: [`Socket`](core.md#socket), [`Result`](core.md#result), [`Option`](core.md#option)

`netSendBytesFrom` that returns `None` instead of blocking. `Some n` is
the count written, which may be short. A window outside the block is `Err`,
as for `netSendBytesFrom`.

[Source of `netTrySendBytesFrom`](../../stdlib/runtime.mdk#L803)

## Time

### `wallTimeSec`

```
wallTimeSec : Unit -> <Clock> Float
```

The wall-clock time in seconds since the epoch.

[Source of `wallTimeSec`](../../stdlib/runtime.mdk#L812)

### `monotonicSec`

```
monotonicSec : Unit -> <Clock> Float
```

A monotonic clock reading in seconds, for measuring intervals.

[Source of `monotonicSec`](../../stdlib/runtime.mdk#L815)

### `sleepMs`

```
sleepMs : Int -> <Clock> Unit
```

Pauses the program for a number of milliseconds.

[Source of `sleepMs`](../../stdlib/runtime.mdk#L818)

### `fetchText`

```
fetchText : (url : String) -> <Net url> Result String String
```

Types: [`Result`](core.md#result)

Fetches a URL with an HTTP GET. A 2xx response gives `Ok body`, decoding
the body leniently when it is not valid UTF-8; any other status gives
`Err "<status> <statusText>"`, and a request that fails to complete, or a URL
that is not http or https, gives `Err <message>`. A URL outside a `Net`
bound of the call is not fetched, and under a bound that leaves any URL out
a redirect is not followed: both give an `Err` that begins `ENOTCAPABLE`.
A URL whose path holds a `.` or `..` segment is judged by where the
request would go as well: one that leads outside the bound, or that only
its own text grants, gives the same `Err`.
Available only on the `wasmgc/edge` target, under a host with JSPI; every
other target refuses it at check time.

[Source of `fetchText`](../../stdlib/runtime.mdk#L831)

### `allocBytes`

```
allocBytes : Unit -> <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout> Float
```

The total number of bytes the program has allocated.

[Source of `allocBytes`](../../stdlib/runtime.mdk#L834)

## Random numbers

### `randomInt`

```
randomInt : Int -> Int -> <Rand> Int
```

A random integer between its two arguments, inclusive. Seeded per run
unless `setSeed` or `MEDAKA_SEED` fixes the stream; for key material use
`osEntropyBytes`.

```medaka
main = println "you rolled \{randomInt 1 6}"
```

[Source of `randomInt`](../../stdlib/runtime.mdk#L877)

### `randomBool`

```
randomBool : Unit -> <Rand> Bool
```

A random boolean. Seeded per run unless `setSeed` or `MEDAKA_SEED` fixes
the stream; for key material use `osEntropyBytes`.

[Source of `randomBool`](../../stdlib/runtime.mdk#L881)

### `randomFloat`

```
randomFloat : Unit -> <Rand> Float
```

A random float. Seeded per run unless `setSeed` or `MEDAKA_SEED` fixes the
stream; for key material use `osEntropyBytes`.

[Source of `randomFloat`](../../stdlib/runtime.mdk#L885)

### `randomChar`

```
randomChar : Unit -> <Rand> Char
```

A random character. Seeded per run unless `setSeed` or `MEDAKA_SEED` fixes
the stream; for key material use `osEntropyBytes`.

[Source of `randomChar`](../../stdlib/runtime.mdk#L889)

### `setSeed`

```
setSeed : Int -> <Rand> Unit
```

Seeds the random number generator, making the following draws repeatable:
the same seed gives the same draws on every engine. Without it the stream is
seeded per run (see `MEDAKA_SEED` for a repeatable run without editing the
program). For key material use `osEntropyBytes`.

```medaka
main =
  setSeed 42
  println [randomInt 1 6, randomInt 1 6, randomInt 1 6]
```

[Source of `setSeed`](../../stdlib/runtime.mdk#L901)

### `randomState`

```
randomState : Unit -> <Rand> U64
```

The complete RNG state, for replay or an isolated stream. Capturing it does
not draw a value, but it does fix the per-run seed if nothing has seeded the
generator yet. `osEntropyBytes` is a separate source that never reads it.

[Source of `randomState`](../../stdlib/runtime.mdk#L907)

### `restoreRandomState`

```
restoreRandomState : U64 -> <Rand> Unit
```

Restores a state captured by `randomState`, including all 64 bits.

[Source of `restoreRandomState`](../../stdlib/runtime.mdk#L911)

### `osEntropyBytes`

```
osEntropyBytes : Int -> <Rand> Array Int
```

Exactly the given number of bytes from the operating system's entropy
source. Independent of `setSeed`. Panics for a negative length or when the
source fails.

[Source of `osEntropyBytes`](../../stdlib/runtime.mdk#L917)

## Hashing

### `hashInt`

```
hashInt : Int -> Int
```

The hash of an integer.

[Source of `hashInt`](../../stdlib/runtime.mdk#L928)

### `hashFloat`

```
hashFloat : Float -> Int
```

The hash of a float.

[Source of `hashFloat`](../../stdlib/runtime.mdk#L931)

### `hashString`

```
hashString : String -> Int
```

The hash of a string.

[Source of `hashString`](../../stdlib/runtime.mdk#L934)

### `hashStringHex`

```
hashStringHex : String -> String
```

A 64-bit digest of a string's UTF-8 bytes, as 16 lowercase hex
characters. Unlike `hashString` it is wide enough to key a cache on, and it
agrees with `hashFile` on equal bytes. Not cryptographic.

[Source of `hashStringHex`](../../stdlib/runtime.mdk#L939)

### `hashFile`

```
hashFile : (path : String) -> <FileRead path> Result String String
```

Types: [`Result`](core.md#result)

The same digest over a file's bytes, or `Err` with the host's message.
The bytes are hashed raw, so a file that is not valid UTF-8 is hashed, not
refused.

[Source of `hashFile`](../../stdlib/runtime.mdk#L944)

### `hashChar`

```
hashChar : Char -> Int
```

The hash of a character.

[Source of `hashChar`](../../stdlib/runtime.mdk#L947)

### `hashBool`

```
hashBool : Bool -> Int
```

The hash of a boolean.

[Source of `hashBool`](../../stdlib/runtime.mdk#L950)

## Numbers

### `pi`

```
pi : Float
```

The constant π.

[Source of `pi`](../../stdlib/runtime.mdk#L955)

### `e`

```
e : Float
```

The constant e, the base of natural logarithms.

[Source of `e`](../../stdlib/runtime.mdk#L958)

### `intMinBound`

```
intMinBound : Int
```

The smallest `Int`.

[Source of `intMinBound`](../../stdlib/runtime.mdk#L961)

### `intMaxBound`

```
intMaxBound : Int
```

The largest `Int`.

[Source of `intMaxBound`](../../stdlib/runtime.mdk#L964)

### `charMinBound`

```
charMinBound : Char
```

The smallest `Char`, U+0000.

[Source of `charMinBound`](../../stdlib/runtime.mdk#L967)

### `charMaxBound`

```
charMaxBound : Char
```

The largest `Char`, U+10FFFF.

[Source of `charMaxBound`](../../stdlib/runtime.mdk#L970)

### `intToFloat`

```
intToFloat : Int -> Float
```

An integer as a float.

[Source of `intToFloat`](../../stdlib/runtime.mdk#L973)

### `floatToInt`

```
floatToInt : Float -> Int
```

A float truncated towards zero as an integer.

```medaka
> (floatToInt 2.9, floatToInt (-2.9))
(2, -2)
```

[Source of `floatToInt`](../../stdlib/runtime.mdk#L980)

### `floatRem`

```
floatRem : Float -> Float -> Float
```

The remainder of `a / b` with the sign of `a`, as the `%` operator
computes it for floats.

[Source of `floatRem`](../../stdlib/runtime.mdk#L984)

### `bitAnd`

```
bitAnd : Int -> Int -> Int
```

Bitwise and.

```medaka
> bitAnd 12 10
8
```

[Source of `bitAnd`](../../stdlib/runtime.mdk#L994)

### `bitOr`

```
bitOr : Int -> Int -> Int
```

Bitwise or.

```medaka
> bitOr 12 10
14
```

[Source of `bitOr`](../../stdlib/runtime.mdk#L1000)

### `bitXor`

```
bitXor : Int -> Int -> Int
```

Bitwise exclusive or.

```medaka
> bitXor 12 10
6
```

[Source of `bitXor`](../../stdlib/runtime.mdk#L1006)

### `shiftLeft`

```
shiftLeft : Int -> Int -> Int
```

The first argument shifted left by the second, in bits. The bits shifted
past bit 62 are discarded, so bit 62 becomes the sign, and an amount of 63
or more gives `0`. A negative amount panics.

```medaka
> shiftLeft 1 10
1024
```

[Source of `shiftLeft`](../../stdlib/runtime.mdk#L1015)

### `shiftRight`

```
shiftRight : Int -> Int -> Int
```

The first argument shifted right by the second, in bits, each vacated bit
a copy of the sign. An amount of 63 or more gives `0`, or `-1` for a
negative value. A negative amount panics.

```medaka
> (shiftRight 20 2, shiftRight (-20) 2)
(5, -5)
```

[Source of `shiftRight`](../../stdlib/runtime.mdk#L1023)

### `bitNot`

```
bitNot : Int -> Int
```

Bitwise complement.

[Source of `bitNot`](../../stdlib/runtime.mdk#L1027)

## Math

### `sqrt`

```
sqrt : Float -> Float
```

The square root.

[Source of `sqrt`](../../stdlib/runtime.mdk#L1038)

### `cbrt`

```
cbrt : Float -> Float
```

The cube root.

[Source of `cbrt`](../../stdlib/runtime.mdk#L1041)

### `exp`

```
exp : Float -> Float
```

e raised to the given power.

[Source of `exp`](../../stdlib/runtime.mdk#L1044)

### `log`

```
log : Float -> Float
```

The natural logarithm.

[Source of `log`](../../stdlib/runtime.mdk#L1047)

### `log2`

```
log2 : Float -> Float
```

The base-2 logarithm.

[Source of `log2`](../../stdlib/runtime.mdk#L1050)

### `log10`

```
log10 : Float -> Float
```

The base-10 logarithm.

[Source of `log10`](../../stdlib/runtime.mdk#L1053)

### `sin`

```
sin : Float -> Float
```

The sine of an angle in radians.

[Source of `sin`](../../stdlib/runtime.mdk#L1056)

### `cos`

```
cos : Float -> Float
```

The cosine of an angle in radians.

[Source of `cos`](../../stdlib/runtime.mdk#L1059)

### `tan`

```
tan : Float -> Float
```

The tangent of an angle in radians.

[Source of `tan`](../../stdlib/runtime.mdk#L1062)

### `asin`

```
asin : Float -> Float
```

The arc sine, in radians.

[Source of `asin`](../../stdlib/runtime.mdk#L1065)

### `acos`

```
acos : Float -> Float
```

The arc cosine, in radians.

[Source of `acos`](../../stdlib/runtime.mdk#L1068)

### `atan`

```
atan : Float -> Float
```

The arc tangent, in radians.

[Source of `atan`](../../stdlib/runtime.mdk#L1071)

### `sinh`

```
sinh : Float -> Float
```

The hyperbolic sine.

[Source of `sinh`](../../stdlib/runtime.mdk#L1074)

### `cosh`

```
cosh : Float -> Float
```

The hyperbolic cosine.

[Source of `cosh`](../../stdlib/runtime.mdk#L1077)

### `tanh`

```
tanh : Float -> Float
```

The hyperbolic tangent.

[Source of `tanh`](../../stdlib/runtime.mdk#L1080)

### `floor`

```
floor : Float -> Float
```

The largest integral value not greater than the argument.

[Source of `floor`](../../stdlib/runtime.mdk#L1083)

### `ceil`

```
ceil : Float -> Float
```

The smallest integral value not less than the argument.

[Source of `ceil`](../../stdlib/runtime.mdk#L1086)

### `round`

```
round : Float -> Float
```

The nearest integral value, with halves rounded away from zero.

```medaka
> (round 2.5, round (-2.5))
(3.0, -3.0)
```

[Source of `round`](../../stdlib/runtime.mdk#L1092)

### `trunc`

```
trunc : Float -> Float
```

The integral part of the argument, rounding towards zero.

[Source of `trunc`](../../stdlib/runtime.mdk#L1095)

### `pow`

```
pow : Float -> Float -> Float
```

The first argument raised to the power of the second.

[Source of `pow`](../../stdlib/runtime.mdk#L1098)

### `atan2`

```
atan2 : Float -> Float -> Float
```

The angle in radians of the point `(x, y)`, given as `atan2 y x`.

[Source of `atan2`](../../stdlib/runtime.mdk#L1101)

### `hypot`

```
hypot : Float -> Float -> Float
```

The length of the hypotenuse, `sqrt (x * x + y * y)`, without
intermediate overflow.

[Source of `hypot`](../../stdlib/runtime.mdk#L1105)

### `intBitsToFloat`

```
intBitsToFloat : Int -> Float
```

The float whose IEEE 754 bit pattern is the given integer.

[Source of `intBitsToFloat`](../../stdlib/runtime.mdk#L1113)

### `floatToBytes64`

```
floatToBytes64 : Float -> Array Int
```

A float as its eight big-endian IEEE 754 bytes, `0` to `255` each.

[Source of `floatToBytes64`](../../stdlib/runtime.mdk#L1120)

## Rendering

### `intToString`

```
intToString : Int -> String
```

An integer in decimal.

[Source of `intToString`](../../stdlib/runtime.mdk#L1128)

### `floatToString`

```
floatToString : Float -> String
```

A float in decimal.

[Source of `floatToString`](../../stdlib/runtime.mdk#L1132)

### `floatToFixed`

```
floatToFixed : Int -> Float -> String
```

A float with a fixed number of digits after the point, the digit count
first. The text is rounded from the float's exact binary value, with exact
ties going to the even digit, and a value that rounds to zero keeps its sign.
NaN and the infinities print as `floatToString` prints them. It is only
ever called with `0` to `100` digits, by `float.toFixed`.

[Source of `floatToFixed`](../../stdlib/runtime.mdk#L1139)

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

[Source of `floatToSignificant`](../../stdlib/runtime.mdk#L1149)

## Arrays

### `arrayLength`

```
arrayLength : Array a -> Int
```

The number of elements.

[Source of `arrayLength`](../../stdlib/runtime.mdk#L1168)

### `arrayMake`

```
arrayMake : Int -> a -> Array a
```

A new array of the given length, every element a copy of the value. A
negative length panics.

[Source of `arrayMake`](../../stdlib/runtime.mdk#L1173)

### `arrayMakeWith`

```
arrayMakeWith : Int -> (Int -> <e> a) -> <e> Array a
```

A new array of the given length whose element at each index is the
function applied to that index. A negative length panics.

[Source of `arrayMakeWith`](../../stdlib/runtime.mdk#L1177)

### `arrayCopy`

```
arrayCopy : Array a -> Array a
```

A new array with the same elements.

[Source of `arrayCopy`](../../stdlib/runtime.mdk#L1188)

### `arrayFromList`

```
arrayFromList : List a -> Array a
```

A new array holding the elements of a list.

[Source of `arrayFromList`](../../stdlib/runtime.mdk#L1198)

## Byte blocks

### `byteBlockLength`

```
byteBlockLength : ByteBlock -> Int
```

The number of bytes.

[Source of `byteBlockLength`](../../stdlib/runtime.mdk#L1318)

### `byteBlockToIntArray`

```
byteBlockToIntArray : ByteBlock -> Array Int
```

A new array holding each byte as an `Int` in the range 0 to 255.

[Source of `byteBlockToIntArray`](../../stdlib/runtime.mdk#L1344)

### `byteBlockFromString`

```
byteBlockFromString : String -> ByteBlock
```

A new block holding the UTF-8 encoding of a string.

[Source of `byteBlockFromString`](../../stdlib/runtime.mdk#L1347)

## Strings

### `stringToChars`

```
stringToChars : String -> Array Char
```

The codepoints of a string.

[Source of `stringToChars`](../../stdlib/runtime.mdk#L1384)

### `stringFromChars`

```
stringFromChars : Array Char -> String
```

A string built from an array of characters.

[Source of `stringFromChars`](../../stdlib/runtime.mdk#L1387)

### `stringToUtf8Bytes`

```
stringToUtf8Bytes : String -> Array Int
```

The UTF-8 encoding of a string, one byte (`0` to `255`) per element.

[Source of `stringToUtf8Bytes`](../../stdlib/runtime.mdk#L1394)

### `stringFromUtf8Bytes`

```
stringFromUtf8Bytes : Array Int -> String
```

The string encoded by an array of UTF-8 bytes. Only the low eight bits
of each element are used, and each ill-formed sequence becomes one U+FFFD
per maximal subpart.

[Source of `stringFromUtf8Bytes`](../../stdlib/runtime.mdk#L1399)

### `charToStr`

```
charToStr : Char -> String
```

A one-character string.

[Source of `charToStr`](../../stdlib/runtime.mdk#L1402)

### `charCode`

```
charCode : Char -> Int
```

A character's codepoint.

```medaka
> charCode 'a'
97
```

[Source of `charCode`](../../stdlib/runtime.mdk#L1409)

### `charFromCode`

```
charFromCode : Int -> Option Char
```

Types: [`Option`](core.md#option)

The character with a codepoint, or `None` when the codepoint is not a
Unicode scalar value.

```medaka
> charFromCode 233
Some 'é'
> charFromCode 0xD800
None
```

[Source of `charFromCode`](../../stdlib/runtime.mdk#L1418)

### `stringLength`

```
stringLength : String -> Int
```

The number of codepoints in a string.

```medaka
> (stringLength "café", stringByteLength "café")
(4, 5)
```

[Source of `stringLength`](../../stdlib/runtime.mdk#L1425)

### `stringByteLength`

```
stringByteLength : String -> Int
```

The number of UTF-8 bytes in a string.

[Source of `stringByteLength`](../../stdlib/runtime.mdk#L1429)

### `stringSlice`

```
stringSlice : Int -> Int -> String -> String
```

The characters at positions `[lo, hi)`, clamped to the string.

```medaka
> stringSlice 1 3 "hello"
"el"
> stringSlice 3 99 "hello"
"lo"
```

[Source of `stringSlice`](../../stdlib/runtime.mdk#L1438)

### `stringConcat`

```
stringConcat : List String -> String
```

The strings joined end to end.

```medaka
> stringConcat ["a", "b", "c"]
"abc"
```

[Source of `stringConcat`](../../stdlib/runtime.mdk#L1455)

### `stringIndexOf`

```
stringIndexOf : String -> String -> Option Int
```

Types: [`Option`](core.md#option)

The position of the first occurrence of the first string in the second,
or `None`.

```medaka
> stringIndexOf "l" "hello"
Some 2
```

[Source of `stringIndexOf`](../../stdlib/runtime.mdk#L1462)

### `stringStartsWith`

```
stringStartsWith : String -> String -> Bool
```

Whether the second string begins with the first.

[Source of `stringStartsWith`](../../stdlib/runtime.mdk#L1465)

### `stringEndsWith`

```
stringEndsWith : String -> String -> Bool
```

Whether the second string ends with the first.

[Source of `stringEndsWith`](../../stdlib/runtime.mdk#L1469)

### `stringCountOccurrences`

```
stringCountOccurrences : String -> String -> Int
```

The number of non-overlapping occurrences of the first string in the
second; `0` for an empty needle.

[Source of `stringCountOccurrences`](../../stdlib/runtime.mdk#L1474)

### `stringLastIndexOf`

```
stringLastIndexOf : String -> String -> Option Int
```

Types: [`Option`](core.md#option)

The position of the last occurrence of the first string in the second,
or `None`. Occurrences may overlap; an empty needle is at the end.

[Source of `stringLastIndexOf`](../../stdlib/runtime.mdk#L1485)

### `stringToInt`

```
stringToInt : String -> Option Int
```

Types: [`Option`](core.md#option)

The integer written in decimal in the string, with an optional leading
`-` or `+`, or `None` for an empty or non-numeric string or a value outside
the `Int` range.

```medaka
> (stringToInt "42", stringToInt "4x")
(Some 42, None)
```

[Source of `stringToInt`](../../stdlib/runtime.mdk#L1494)

### `stringJoin`

```
stringJoin : String -> List String -> String
```

The strings joined with the first between each adjacent pair.

[Source of `stringJoin`](../../stdlib/runtime.mdk#L1498)

### `stringReverse`

```
stringReverse : String -> String
```

The string with its codepoints in reverse order.

```medaka
> stringReverse "stop"
"pots"
```

[Source of `stringReverse`](../../stdlib/runtime.mdk#L1505)

### `stringCompare`

```
stringCompare : String -> String -> Ordering
```

Types: [`Ordering`](core.md#ordering)

The ordering of two strings, by codepoint.

[Source of `stringCompare`](../../stdlib/runtime.mdk#L1509)

### `stringToFloat`

```
stringToFloat : String -> Option Float
```

Types: [`Option`](core.md#option)

The float written in a string, or `None`.

```medaka
> (stringToFloat "2.5", stringToFloat "two")
(Some 2.5, None)
```

[Source of `stringToFloat`](../../stdlib/runtime.mdk#L1515)

## Characters

### `charIsAlpha`

```
charIsAlpha : Char -> Bool
```

Whether a character is an ASCII letter.

[Source of `charIsAlpha`](../../stdlib/runtime.mdk#L1527)

### `charIsSpace`

```
charIsSpace : Char -> Bool
```

Whether a character is ASCII whitespace.

[Source of `charIsSpace`](../../stdlib/runtime.mdk#L1530)

### `charIsUpper`

```
charIsUpper : Char -> Bool
```

Whether a character is an ASCII uppercase letter.

[Source of `charIsUpper`](../../stdlib/runtime.mdk#L1533)

### `charIsLower`

```
charIsLower : Char -> Bool
```

Whether a character is an ASCII lowercase letter.

[Source of `charIsLower`](../../stdlib/runtime.mdk#L1536)

### `charIsPunct`

```
charIsPunct : Char -> Bool
```

Whether a character is ASCII and in a Unicode punctuation category. The
ASCII symbols `$`, `+`, `<`, `=`, `>`, `^`, `|`, `~` and the backtick
are not, and no non-ASCII character is; `char.isPunctAscii` accepts all
32 ASCII punctuation characters.

[Source of `charIsPunct`](../../stdlib/runtime.mdk#L1542)

### `charToUpper`

```
charToUpper : Char -> Char
```

An ASCII letter in uppercase. Any other character is unchanged.

[Source of `charToUpper`](../../stdlib/runtime.mdk#L1545)

### `charToLower`

```
charToLower : Char -> Char
```

An ASCII letter in lowercase. Any other character is unchanged.

[Source of `charToLower`](../../stdlib/runtime.mdk#L1548)

### `stringToUpper`

```
stringToUpper : String -> String
```

A string with every ASCII letter in uppercase.

[Source of `stringToUpper`](../../stdlib/runtime.mdk#L1551)

### `stringToLower`

```
stringToLower : String -> String
```

A string with every ASCII letter in lowercase.

[Source of `stringToLower`](../../stdlib/runtime.mdk#L1554)

## Child processes

### `processRetryStartRaw`

```
processRetryStartRaw : LaunchTicket p -> <Exec p> Result (Int, Int, String, Option (LaunchTicket p)) (Process p)
```

Types: [`LaunchTicket`](core.md#launchticket), [`Result`](core.md#result), [`Option`](core.md#option), [`Process`](core.md#process)

The primitive behind `process.retryStart`.

[Source of `processRetryStartRaw`](../../stdlib/runtime.mdk#L1590)

### `processCheckStartRaw`

```
processCheckStartRaw : LaunchTicket p -> <Exec p> Result (Int, Int, String) (Int, Option (Process p), Option (Int, Int, String))
```

Types: [`LaunchTicket`](core.md#launchticket), [`Result`](core.md#result), [`Option`](core.md#option), [`Process`](core.md#process)

The primitive behind `process.checkStart`. The result is a code for
where the launch stands, the process when it has started, and the error
when it has failed.

[Source of `processCheckStartRaw`](../../stdlib/runtime.mdk#L1596)

### `processAbortStartRaw`

```
processAbortStartRaw : LaunchTicket p -> <Exec p> Result (Int, Int, String) (Int, Option (Process p), Option (Int, Int, String))
```

Types: [`LaunchTicket`](core.md#launchticket), [`Result`](core.md#result), [`Option`](core.md#option), [`Process`](core.md#process)

The primitive behind `process.abortStart`, with the result of
`processCheckStartRaw`.

[Source of `processAbortStartRaw`](../../stdlib/runtime.mdk#L1601)

### `processPollExitRaw`

```
processPollExitRaw : Process p -> <Exec p> Result (Int, Int, String) (Option (Int, Int, Bool))
```

Types: [`Process`](core.md#process), [`Result`](core.md#result), [`Option`](core.md#option)

The primitive behind `process.pollExit`. An exit is a code for how the
child ended, its exit code or signal number, and whether it left a core
dump.

[Source of `processPollExitRaw`](../../stdlib/runtime.mdk#L1607)

### `processCloseStdinRaw`

```
processCloseStdinRaw : Process p -> <Exec p> Result (Int, Int, String) Unit
```

Types: [`Process`](core.md#process), [`Result`](core.md#result)

The primitive behind `process.closeStdin`.

[Source of `processCloseStdinRaw`](../../stdlib/runtime.mdk#L1611)

### `processDisposeRaw`

```
processDisposeRaw : Process p -> <Exec p> Result (Int, Int, String) Unit
```

Types: [`Process`](core.md#process), [`Result`](core.md#result)

The primitive behind `process.dispose`.

[Source of `processDisposeRaw`](../../stdlib/runtime.mdk#L1615)

### `processSignalRaw`

```
processSignalRaw : Process p -> Int -> <Exec p> Result (Int, Int, String) Unit
```

Types: [`Process`](core.md#process), [`Result`](core.md#result)

The primitive behind `process.signal`: `0` asks the child to exit and
`1` kills it.

[Source of `processSignalRaw`](../../stdlib/runtime.mdk#L1619)

### `processTryReadRaw`

```
processTryReadRaw : Process p -> Int -> Int -> <Exec p> Result (Int, Int, String) (Option ByteBlock)
```

Types: [`Process`](core.md#process), [`Result`](core.md#result), [`Option`](core.md#option)

The primitive behind `process.tryRead`: the stream, `1` for standard
output or `2` for standard error, then the most bytes to read.

[Source of `processTryReadRaw`](../../stdlib/runtime.mdk#L1625)

### `processTryWriteRaw`

```
processTryWriteRaw : Process p -> ByteBlock -> Int -> Int -> <Exec p> Result (Int, Int, String) (Option Int)
```

Types: [`Process`](core.md#process), [`Result`](core.md#result), [`Option`](core.md#option)

The primitive behind `process.tryWrite`: the bytes, then the offset to
start at and the number of bytes to write.

[Source of `processTryWriteRaw`](../../stdlib/runtime.mdk#L1632)

### `processStreamFdRaw`

```
processStreamFdRaw : Process p -> Int -> <Exec p> Result (Int, Int, String) Int
```

Types: [`Process`](core.md#process), [`Result`](core.md#result)

The primitive behind `process.streamFd` and `process.exitFd`.

[Source of `processStreamFdRaw`](../../stdlib/runtime.mdk#L1639)

### `processPidRaw`

```
processPidRaw : Process p -> <Exec p> Result (Int, Int, String) Int
```

Types: [`Process`](core.md#process), [`Result`](core.md#result)

The primitive behind `process.pid`.

[Source of `processPidRaw`](../../stdlib/runtime.mdk#L1644)

## Standard streams as a channel

### `StdioToken`

```
extern data StdioToken
```

The program's standard input and output, held open as a byte channel.
`stdio_async.Stdio` wraps one, and that module is the form to use.

[Source of `StdioToken`](../../stdlib/runtime.mdk#L1668)

### `stdioOpenRaw`

```
stdioOpenRaw : Unit -> <Signal, Stderr, Stdin, Stdout> Result (Int, Int, String) StdioToken
```

Types: [`Result`](core.md#result), [`StdioToken`](#stdiotoken)

The primitive behind `stdio_async.open`. An error is a code for the kind
of failure, the host's error number, and a fixed label naming the step that
failed, not the host's message. The row lists `Stderr` because text printed
while the channel is open goes to standard error, and `Signal` because the
signals that ask a program to end are held back until it is released.

[Source of `stdioOpenRaw`](../../stdlib/runtime.mdk#L1675)

### `stdioTryReadRaw`

```
stdioTryReadRaw : StdioToken -> Int -> <Stdin> Result (Int, Int, String) (Option ByteBlock)
```

Types: [`StdioToken`](#stdiotoken), [`Result`](core.md#result), [`Option`](core.md#option)

Reads up to the given number of bytes from the channel without waiting.
`None` means nothing is available yet, and an empty block is end of input.

[Source of `stdioTryReadRaw`](../../stdlib/runtime.mdk#L1680)

### `stdioTryWriteRaw`

```
stdioTryWriteRaw : StdioToken -> ByteBlock -> Int -> Int -> <Stdout> Result (Int, Int, String) (Option Int)
```

Types: [`StdioToken`](#stdiotoken), [`Result`](core.md#result), [`Option`](core.md#option)

Writes bytes of a block to the channel without waiting: the block, the
offset to start at, and the number of bytes. `None` means the output is
full, and otherwise the result is the number of bytes written.

[Source of `stdioTryWriteRaw`](../../stdlib/runtime.mdk#L1687)

### `stdioFdRaw`

```
stdioFdRaw : StdioToken -> Int -> <Stdin, Stdout> Result (Int, Int, String) Int
```

Types: [`StdioToken`](#stdiotoken), [`Result`](core.md#result)

The descriptor number of one side of the channel, `0` for input and `1`
for output, for waiting with `async.waitRead` and `async.waitWrite`.

[Source of `stdioFdRaw`](../../stdlib/runtime.mdk#L1695)

### `stdioReleaseRaw`

```
stdioReleaseRaw : StdioToken -> <Stdin, Stdout> Result (Int, Int, String) Unit
```

Types: [`StdioToken`](#stdiotoken), [`Result`](core.md#result)

The primitive behind `stdio_async.release`.

[Source of `stdioReleaseRaw`](../../stdlib/runtime.mdk#L1700)

