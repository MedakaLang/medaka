# log

Structured logging through a logger that the caller passes in as a value.

Import it in either form:

```
import log                 -- Log.info
import log.{Logger, info}  -- info
```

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

```
level=INFO msg="request done" svc=pds status=200
```

The JSON format, from `jsonLine`, is one JSON object per line:

```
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

[Source of `Level`](../../stdlib/log.mdk#L73)

### `parseLevel`

```
parseLevel : String -> Option Level
parseLevel s
```

Types: [`Option`](core.md#option), [`Level`](#level)

The level named by text, ignoring case, or `None`.

The names are debug, info, warn and error, and warning also means
`Warn`, so "Debug" and "WARNING" are read and "verbose" is `None`. Meant
for reading a level from configuration.

```medaka
import env as Env
import log
import log.{Level(..), Logger}

-- A logger at the level that the LOG_LEVEL variable names.
fromEnvironment : Unit -> <Env "LOG_LEVEL"> Logger <Stderr>
fromEnvironment () =
  let level = optionOr Info (Log.parseLevel (Env.getOr "LOG_LEVEL" "info"))
  Log.atLevel level Log.stderr
```

[Source of `parseLevel`](../../stdlib/log.mdk#L98)

### `Record`

```
data Record
  = Record { level : Level, message : String, fields : List (String, Json) }
```

Types: [`Level`](#level), [`Json`](json.md#json-1)

One log event, as a handler receives it.

`fields` holds the logger's own fields first, then the fields of the call
that made the record, each in the order given.

Instances: `Eq`, `Debug`

[Source of `Record`](../../stdlib/log.mdk#L114)

### `Handler`

```
type Handler (e : Effect) = Record -> <e> Unit
```

Types: [`Record`](#record)

A function that writes a record somewhere.

Its effect is whatever writing does: `<Stderr>` for a line on standard
error, none for a function that only updates a `Ref`.

[Source of `Handler`](../../stdlib/log.mdk#L124)

## Loggers

### `Logger`

```
data Logger (e : Effect)  -- abstract: the constructors are not exported
```

A handler with a minimum level and fields added to every record.

Build one with `fromHandler`, `stderr`, `stderrJson` or `silent`, and
adjust it with `atLevel`, `withFields` and `timed`.

[Source of `Logger`](../../stdlib/log.mdk#L132)

### `fromHandler`

```
fromHandler : Handler e -> Logger e
fromHandler handler
```

Types: [`Handler`](#handler), [`Logger`](#logger)

A logger that hands each record at level `Info` or above to the handler,
with no fields of its own.

A handler that keeps records in a `Ref` captures what a function logs, for
a test:

```medaka
import log
import log.{Logger, Record}

-- The records that an action writes, the last one first.
recorded : (Logger <> -> Unit) -> List Record
recorded action =
  let seen = Ref []
  action (Log.fromHandler (r => seen := r :: !seen))
  !seen
```

[Source of `fromHandler`](../../stdlib/log.mdk#L153)

### `stderr`

```
stderr : Logger <Stderr>
```

Types: [`Logger`](#logger)

A logger that writes each record at level `Info` or above to standard
error as a text line, in the format of `textLine`.

[Source of `stderr`](../../stdlib/log.mdk#L159)

### `stderrJson`

```
stderrJson : Logger <Stderr>
```

Types: [`Logger`](#logger)

A logger that writes each record at level `Info` or above to standard
error as a JSON line, in the format of `jsonLine`.

```medaka
import json.{Json(..)}
import log

main = Log.info Log.stderrJson "started" [("port", JInt 8080)]
```

This writes `{"level":"INFO","msg":"started","port":8080}`.

[Source of `stderrJson`](../../stdlib/log.mdk#L174)

### `silent`

```
silent : Logger e
```

Types: [`Logger`](#logger)

A logger that writes nothing, whatever its level.

It fits a logger of any effect, so a function that takes a logger can be
called from pure code. `enabled` is `False` for it at every level, and
`atLevel`, `withFields` and `timed` leave it silent.

```medaka
import log
import log.{Logger}

average : Logger e -> List Float -> <e> Float
average lg [] =
  Log.warn lg "no values" []
  0.0
average _ values = sum values / intToFloat (length values)

quietAverage : List Float -> Float
quietAverage values = average Log.silent values
```

[Source of `silent`](../../stdlib/log.mdk#L197)

### `atLevel`

```
atLevel : Level -> Logger e -> Logger e
atLevel minimum _
```

Types: [`Level`](#level), [`Logger`](#logger)

The logger with `minimum` as its lowest level written.

Records below `minimum` are dropped, so `atLevel Debug` writes every
record and `atLevel Error` only errors.

[Source of `atLevel`](../../stdlib/log.mdk#L205)

### `withFields`

```
withFields : List (String, Json) -> Logger e -> Logger e
withFields fs _
```

Types: [`Json`](json.md#json-1), [`Logger`](#logger)

The logger with `fs` added to every record it writes.

The fields go after the logger's existing ones and before the fields of
each call, so the fields of a later `withFields` come after those of an
earlier one.

```medaka
import json.{Json(..)}
import log

main =
  let lg = Log.withFields [("job", JInt 7)] Log.stderr
  Log.info lg "started" []
  Log.info lg "done" [("files", JInt 12)]
```

Both lines carry the job: the second is
`level=INFO msg=done job=7 files=12`.

[Source of `withFields`](../../stdlib/log.mdk#L228)

### `timed`

```
timed : Logger e -> Logger <Clock | e>
```

Types: [`Logger`](#logger)

The logger with the current time as the first field of every record it
writes.

The field's key is time and its value a string in RFC 3339 form, in UTC
with three digits of fraction, such as 2026-12-21T20:59:33.123Z. Both
line formats write it first. The clock is read only for a record that is
written.

```medaka
import log

main = Log.info (Log.timed Log.stderr) "started" []
```

[Source of `timed`](../../stdlib/log.mdk#L246)

### `enabled`

```
enabled : Level -> Logger e -> Bool
enabled lvl _
```

Types: [`Level`](#level), [`Logger`](#logger)

Whether the logger writes a record at `lvl`.

A caller can test it before computing fields that are costly to build.
`stderr` writes `Info` and above, so it is enabled for `Warn` and not for
`Debug`.

```medaka
import json.{Json(..)}
import log
import log.{Level(..), Logger}

logTotal : Logger e -> List Int -> <e> Unit
logTotal lg values =
  if Log.enabled Debug lg then Log.debug lg "total" [("sum", JInt (sum values))]
```

[Source of `enabled`](../../stdlib/log.mdk#L279)

## Writing

### `emit`

```
emit : Level -> Logger e -> String -> List (String, Json) -> <e> Unit
emit lvl _ msg fs
```

Types: [`Level`](#level), [`Logger`](#logger), [`Json`](json.md#json-1)

Writes a record at `lvl` with the message and fields, when the logger
writes that level.

The record's fields are the logger's fields followed by `fs`. A logger
below `lvl`, and `silent`, write nothing.

[Source of `emit`](../../stdlib/log.mdk#L295)

### `debug`

```
debug : Logger e -> String -> List (String, Json) -> <e> Unit
debug lg msg fs
```

Types: [`Logger`](#logger), [`Json`](json.md#json-1)

Writes a record at level `Debug`, as `emit` does.

[Source of `debug`](../../stdlib/log.mdk#L303)

### `info`

```
info : Logger e -> String -> List (String, Json) -> <e> Unit
info lg msg fs
```

Types: [`Logger`](#logger), [`Json`](json.md#json-1)

Writes a record at level `Info`, as `emit` does.

[Source of `info`](../../stdlib/log.mdk#L308)

### `warn`

```
warn : Logger e -> String -> List (String, Json) -> <e> Unit
warn lg msg fs
```

Types: [`Logger`](#logger), [`Json`](json.md#json-1)

Writes a record at level `Warn`, as `emit` does.

[Source of `warn`](../../stdlib/log.mdk#L313)

### `error`

```
error : Logger e -> String -> List (String, Json) -> <e> Unit
error lg msg fs
```

Types: [`Logger`](#logger), [`Json`](json.md#json-1)

Writes a record at level `Error`, as `emit` does.

[Source of `error`](../../stdlib/log.mdk#L318)

## Line formats

### `textLine`

```
textLine : Record -> String
textLine r
```

Types: [`Record`](#record)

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

```
level=INFO msg="request done" svc=pds status=200
```

[Source of `textLine`](../../stdlib/log.mdk#L345)

### `jsonLine`

```
jsonLine : Record -> String
jsonLine r
```

Types: [`Record`](#record)

The record as one JSON object on one line, with no newline at the end.

The members are the level under the key level, the message under msg,
then each field in order, with a first field whose key is time moved
before the level. A newline inside a string is escaped as JSON requires.
Keys are written as given, so a field named level or msg, or a key that
repeats, gives the object two members with that key.

A record at `Error` with the message boom and the field code, the number
7, is written as:

```
{"level":"ERROR","msg":"boom","code":7}
```

[Source of `jsonLine`](../../stdlib/log.mdk#L386)

