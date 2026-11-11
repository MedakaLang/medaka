# stdio_async

## `Stdio`

```
data Stdio  -- abstract: the constructors are not exported
```

A lease on the process's own stdin and stdout as a byte channel. The
descriptors are fetched once at `open`, because the fd query performs both
`Stdin` and `Stdout` and a reader or writer row carries only one.

## `StdioError`

```
data StdioError
  = StdioUnsupported String
  | StdioBusy
  | StdioClosed
  | StdioInvalid String
  | StdioFailed Int String
```

Why a channel operation failed. `StdioUnsupported` means the platform or
endpoint cannot host a channel.

## `open`

```
open : Unit -> <Stdin, Stdout> Result StdioError Stdio
```

Takes the process's stdin and stdout as a channel. A second open before
`release` is `StdioBusy`.

## `release`

```
release : Stdio -> <Stdin, Stdout> Result StdioError Unit
```

Ends the lease so the channel can be opened again.

## `readUntil`

```
readUntil : Stdio -> Int -> Deadline <Clock, Stdin | e> -> CancelToken -> Async <Clock, Stdin | e> (Result StdioError ReadResult)
readUntil _ limit deadline cancelToken
```

Reads one chunk of at most `limit` bytes, stopping on cancellation or
deadline. Cancellation wins over expiry, which wins over I/O.

## `writeUntil`

```
writeUntil : Stdio -> Bytes -> Deadline <Clock, Stdout | e> -> CancelToken -> Async <Clock, Stdout | e> (Result (StdioError, Int) WriteResult)
writeUntil _ bytes deadline cancelToken
```

Writes all of `bytes` in chunks, stopping on cancellation or deadline.
The count of bytes already committed is never replayed; it is carried in every
result and error.

