# log

Structured logging through a logger that the caller passes in as a value.

A logger is an ordinary argument, not a global setting. A library function
that logs takes a `Logger` and writes through it, so its type carries the
logger's effect: the signature shows whether the function can log, and the
effect says what logging does, such as writing to standard error, appending
to a file, or nothing at all. Handed `silent`, a function that logs stays
pure.

```medaka
import json.{Json(..)}
import log

double : Log.Logger e -> Int -> <e> Int
double lg n =
  Log.debug lg "doubling" [("n", JInt n)]
  n * 2

main =
  let lg =
    Log.stderr
      |> Log.withFields [("svc", JString "demo")]
      |> Log.atLevel Log.Debug
  println (double lg 21)
```

Each call makes a `Record`: a `Level`, a message and a list of fields, each
a key and a JSON value. A logger drops a record below its minimum level
(`Info` unless `atLevel` says otherwise), puts its own fields in front of
the call's, and hands the record to its `Handler`, a plain function.
`stderr` and `stderrJson` write one line per record to standard error;
`fromHandler` turns any function into a logger.

The text format, from `textLine`, is a key and value pair for the level,
the message and each field:

```text
level=INFO msg="request done" svc=pds status=200
```

The JSON format, from `jsonLine`, is one JSON object per line:

```text
{"level":"INFO","msg":"request done","svc":"pds","status":200}
```

Neither format writes the time unless the logger is `timed`. A newline in
a message, key or value is written escaped, so every record is exactly one
line.

## Levels and records

### `Level`

```
data Level
  = Debug
  | Info
  | Warn
  | Error
```

How severe a record is, lowest first.

Levels compare in that order, so `Debug` is the least and `Error` the
greatest. `display` writes the name in capitals, such as WARN, as both
line formats do.

Instances: `Eq`, `Ord`, `Debug`, `Display`

### `parseLevel`

```
parseLevel : String -> Option Level
parseLevel s
```

The level named by text, ignoring case, or `None`.

The names are debug, info, warn and error, and warning also means
`Warn`, so "Debug" and "WARNING" are read and "verbose" is `None`. Meant
for reading a level from configuration.

### `Record`

```
data Record
  = Record { level : Level, message : String, fields : List (String, Json) }
```

One log event, as a handler receives it.

`fields` holds the logger's own fields first, then the fields of the call
that made the record, each in the order given.

Instances: `Eq`, `Debug`

### `Handler`

```
type Handler (e : Effect) = Record -> <e> Unit
```

A function that writes a record somewhere.

Its effect is whatever writing does: `<Stderr>` for a line on standard
error, none for a function that only updates a `Ref`.

## Loggers

### `Logger`

```
data Logger (e : Effect)  -- abstract: the constructors are not exported
```

A handler with a minimum level and fields added to every record.

Build one with `fromHandler`, `stderr`, `stderrJson` or `silent`, and
adjust it with `atLevel`, `withFields` and `timed`.

### `fromHandler`

```
fromHandler : Handler e -> Logger e
fromHandler handler
```

A logger that hands each record at level `Info` or above to the handler,
with no fields of its own.

A handler that keeps records in a `Ref` captures what a function logs, for
a test:

```medaka
let seen = Ref []
let lg = fromHandler (r => seen := r :: !seen)
```

### `stderr`

```
stderr : Logger <Stderr>
```

A logger that writes each record at level `Info` or above to standard
error as a text line, in the format of `textLine`.

### `stderrJson`

```
stderrJson : Logger <Stderr>
```

A logger that writes each record at level `Info` or above to standard
error as a JSON line, in the format of `jsonLine`.

### `silent`

```
silent : Logger e
```

A logger that writes nothing, whatever its level.

It fits a logger of any effect, so a function that takes a logger can be
called from pure code. `enabled` is `False` for it at every level, and
`atLevel`, `withFields` and `timed` leave it silent.

### `atLevel`

```
atLevel : Level -> Logger e -> Logger e
atLevel minimum _
```

The logger with `minimum` as its lowest level written.

Records below `minimum` are dropped, so `atLevel Debug` writes every
record and `atLevel Error` only errors.

### `withFields`

```
withFields : List (String, Json) -> Logger e -> Logger e
withFields fs _
```

The logger with `fs` added to every record it writes.

The fields go after the logger's existing ones and before the fields of
each call, so the fields of a later `withFields` come after those of an
earlier one.

### `timed`

```
timed : Logger e -> Logger <Clock | e>
```

The logger with the current time as the first field of every record it
writes.

The field's key is time and its value a string in RFC 3339 form, in UTC
with three digits of fraction, such as 2026-12-21T20:59:33.123Z. Both
line formats write it first. The clock is read only for a record that is
written.

### `enabled`

```
enabled : Level -> Logger e -> Bool
enabled lvl _
```

Whether the logger writes a record at `lvl`.

A caller can test it before computing fields that are costly to build.
`stderr` writes `Info` and above, so it is enabled for `Warn` and not for
`Debug`.

## Writing

### `emit`

```
emit : Level -> Logger e -> String -> List (String, Json) -> <e> Unit
emit lvl _ msg fs
```

Writes a record at `lvl` with the message and fields, when the logger
writes that level.

The record's fields are the logger's fields followed by `fs`. A logger
below `lvl`, and `silent`, write nothing.

### `debug`

```
debug : Logger e -> String -> List (String, Json) -> <e> Unit
debug lg msg fs
```

Writes a record at level `Debug`, as `emit` does.

### `info`

```
info : Logger e -> String -> List (String, Json) -> <e> Unit
info lg msg fs
```

Writes a record at level `Info`, as `emit` does.

### `warn`

```
warn : Logger e -> String -> List (String, Json) -> <e> Unit
warn lg msg fs
```

Writes a record at level `Warn`, as `emit` does.

### `error`

```
error : Logger e -> String -> List (String, Json) -> <e> Unit
error lg msg fs
```

Writes a record at level `Error`, as `emit` does.

## Line formats

### `textLine`

```
textLine : Record -> String
textLine r
```

The record as one line of key=value pairs, with no newline at the end.

The pairs are the level under the key level, the message under msg, then
each field in order. A string value is written as its text and any other
value as its JSON text. A key or value is written bare unless it is empty
or holds a space, an equals sign, a double quote or a control character
(code below 32, such as a newline or a tab). Then it is written as a JSON
string: in double quotes, with those characters escaped, so the line never
breaks.

A first field with the key time is written before the level, as `timed`
arranges. Other keys are written as given: a key named level or msg, or
one that repeats, is neither renamed nor dropped.

A record at `Info` with the message "request done" and the fields svc,
the string pds, and status, the number 200, is written as:

```text
level=INFO msg="request done" svc=pds status=200
```

### `jsonLine`

```
jsonLine : Record -> String
jsonLine r
```

The record as one JSON object on one line, with no newline at the end.

The members are the level under the key level, the message under msg,
then each field in order, with a first field whose key is time moved
before the level. A newline inside a string is escaped as JSON requires.
Keys are written as given, so a field named level or msg, or a key that
repeats, gives the object two members with that key.

A record at `Error` with the message boom and the field code, the number
7, is written as:

```text
{"level":"ERROR","msg":"boom","code":7}
```

