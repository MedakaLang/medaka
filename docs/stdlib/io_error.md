# io_error

The error a file or network operation fails with.

Import it in either form:

```
import io_error                      -- IoError.IoError
import io_error.{Kind(..), IoError}  -- IoError
```

An `IoError` says what kind of failure it was, what the call was about and
what the host said. Branch on `kind`, which is the same on every platform,
and show the error with `display`:

```medaka
import io_error.{IoError, Kind(..)}

report : IoError -> String
report e = match e.kind
  NotFound => "nothing there yet"
  PermissionDenied => "not allowed: \{display e}"
  _ => display e
```

`code` keeps the host's own name for the failure, such as `"ENOENT"`, for
a log or for a case `Kind` does not tell apart.

## The error

### `Kind`

```
data Kind
  = NotFound
  | PermissionDenied
  | NotCapable
  | AlreadyExists
  | NotADirectory
  | IsADirectory
  | DirectoryNotEmpty
  | InvalidInput
  | InvalidData
  | Closed
  | TimedOut
  | WouldBlock
  | Interrupted
  | ConnectionRefused
  | ConnectionReset
  | ConnectionAborted
  | NotConnected
  | BrokenPipe
  | AddressInUse
  | AddressNotAvailable
  | HostNotFound
  | HostUnreachable
  | NetworkUnreachable
  | StorageFull
  | ReadOnlyFilesystem
  | CrossesDevices
  | ResourceBusy
  | TooManyOpenFiles
  | Unsupported
  | Other
```

The portable category of a failure.

`NotCapable` is a path or host outside the authority the program was
granted. `InvalidData` is content that could not be read as asked, such as
a file that is not UTF-8. `Closed` is a handle used after it was closed.
`Other` is every failure with no category of its own; its `code` still
names it.

Instances: `Eq`, `Debug`

[Source of `Kind`](../../stdlib/io_error.mdk#L41)

### `IoError`

```
data IoError
  = IoError { kind : Kind, code : String, subject : Option String, message : String }
```

Types: [`Kind`](#kind), [`Option`](core.md#option)

A failed file or network operation.

`kind` is the portable category. `code` is the host's token for the
failure, such as `"ENOENT"`, or `"EUNKNOWN"` when the host named none.
`subject` is the path or `host:port` the failing call named, when it named
one. `message` is the host's text, without the token and without the
subject.

Instances: `Eq`, `Debug`, [`Display`](#display-ioerror)

[Source of `IoError`](../../stdlib/io_error.mdk#L81)

## Building one

### `new`

```
new : Kind -> String -> IoError
new kind message
```

Types: [`Kind`](#kind)

An error of `kind` that this program raises itself, with no subject.

`code` is the token a host uses for that kind.

```medaka
> (new InvalidInput "a port is between 0 and 65535").code
"EINVAL"
```

[Source of `new`](../../stdlib/io_error.mdk#L109)

### `newAt`

```
newAt : String -> Kind -> String -> IoError
newAt subject kind message
```

Types: [`Kind`](#kind)

An error of `kind` about `subject` that this program raises itself.

```medaka
> display (newAt "out" AlreadyExists "already exists")
"out: already exists"
```

[Source of `newAt`](../../stdlib/io_error.mdk#L122)

### `fromHostText`

```
fromHostText : String -> IoError
fromHostText text
```

The error that a `runtime` extern's `Err` text describes.

The text opens with the host's token, as in `"ENOENT: No such file or
directory"`. Text with no token gives `Other` and the code `"EUNKNOWN"`,
with the whole text as the message.

```medaka
> (fromHostText "ENOENT: No such file or directory").kind
NotFound
> (fromHostText "ENOENT: No such file or directory").message
"No such file or directory"
```

[Source of `fromHostText`](../../stdlib/io_error.mdk#L136)

### `fromHostTextAt`

```
fromHostTextAt : String -> String -> IoError
fromHostTextAt subject text
```

The error that a `runtime` extern's `Err` text describes, for a call
that named `subject`.

Where the host repeated the subject in its text, the message drops it.

```medaka
> (fromHostTextAt "a.txt" "ENOENT: a.txt: No such file or directory").message
"No such file or directory"
```

[Source of `fromHostTextAt`](../../stdlib/io_error.mdk#L153)

### `toHostText`

```
toHostText : IoError -> String
toHostText e
```

The error as the text a `runtime` extern's `Err` carries: the code,
then what `display` gives.

`fromHostText` reads the text back as the same error. An error with no
code, one whose `code` is `"EUNKNOWN"`, is its `display` alone.

```medaka
> toHostText (fromHostTextAt "a.txt" "ENOENT: a.txt: No such file or directory")
"ENOENT: a.txt: No such file or directory"
> toHostText (fromHostText "boom")
"boom"
```

[Source of `toHostText`](../../stdlib/io_error.mdk#L174)

### `kindOf`

```
kindOf : String -> Kind
```

Types: [`Kind`](#kind)

The category of a host token.

A token with no category of its own is `Other`.

```medaka
> kindOf "EEXIST"
AlreadyExists
> kindOf "EAI_NONAME"
HostNotFound
```

[Source of `kindOf`](../../stdlib/io_error.mdk#L187)

## Instances

### `Display IoError`

```
impl Display IoError
```

Types: [`Display`](core.md#display)

`display` renders the subject and the message, as `out/log.txt:
Permission denied`, and the message alone when there is no subject.

[Source of `Display IoError`](../../stdlib/io_error.mdk#L90)

