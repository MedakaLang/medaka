# Recipes

Each program here does one job and runs as it stands. Most have their input written in the
program. To use one on a file, match on `readFile path` and pass it the text from `Ok`.
Reading, editing and counting files, running commands, and command-line flags are in
[Writing a script in Medaka](11-writing-scripts.md).

## Read JSON into records and say where it is wrong

A decoder is a `defer` block that reads one field a line and ends in `deferPure`. When the
document does not fit, the error gives the path to the value at fault.

```medaka
import json.{parse}
import json.decoder.{Decoder, decode, field, int, list, optionalField, string}

data Server = { name : String, port : Int, region : Option String }

server : Decoder Server
server = defer
  name <- field "name" string
  port <- field "port" int
  region <- optionalField "region" string
  deferPure Server { name, port, region }

serversIn : String -> Result String (List Server)
serversIn text = do
  doc <- parse text
  mapErr display (decode (field "servers" (list server)) doc)

listServers : String -> <Stdout> Unit
listServers text = match serversIn text
  Ok servers =>
    each (s => println "\{s.name} \{s.port} \{optionOr "-" s.region}") servers
  Err why => println "error: \{why}"

main =
  listServers
    r#"{"servers": [{"name": "web", "port": 80, "region": "eu"}]}"#
  listServers
    r#"{"servers": [{"name": "web", "port": 80}, {"name": "db", "port": "x"}]}"#
```

```medaka-expect
web 80 eu
error: $["servers"][1]["port"]: expected integer, found string
```

[`json.decoder`](../stdlib/json.decoder.md) also has `oneOf` for a value that comes in more
than one form, and `nullable` for one that may be `null`.

## Total a CSV file by column

[`parseWithLines`](../stdlib/csv.md#parsewithlines) keeps the line on which each row
starts, for the error message. `traverse` stops at the first row that `sale` refuses.

```medaka
import csv.{parseWithLines}

import float.{toFixed}
import list.{drop}
import map.{entries, groupOn}
import string.{padLeft, padRight}

data Sale = { region : String, amount : Float }

sale : (Int, List String) -> Result String Sale
sale (line, [_, region, amount]) = match Float.parse amount
  Some n => Ok Sale { region = region, amount = n }
  None => Err "line \{line}: `\{amount}` is not a number"
sale (line, fields) =
  Err "line \{line}: expected 3 fields, found \{length fields}"

-- The first row is the header.
salesIn : String -> Result String (List Sale)
salesIn text = do
  rows <- parseWithLines ',' text
  traverse sale (drop 1 rows)

total : (String, List Sale) -> String
total (region, sales) =
  let amount = sum (map (s => s.amount) sales)
  padRight 14 ' ' region ++ padLeft 8 ' ' (toFixed 2 amount)

report : String -> <Stdout> Unit
report text = match salesIn text
  Ok sales => each (println << total) (entries (groupOn (s => s.region) sales))
  Err why => println why

main =
  report
    """
    date,region,amount
    2027-03-01,North,120.50
    2027-03-01,"South, coast",80.00
    2027-03-02,North,42.25
    """
  report "date,region,amount\n2027-03-04,North,n/a\n"
```

```medaka-expect
North           162.75
South, coast     80.00
line 2: `n/a` is not a number
```

## Read settings from a file, with defaults

[`getInt`](../stdlib/toml.md#getint) returns `None` when a key is absent and also when its
value has another type. `setting` tells the two apart, so that `port = "9000"` is reported
and does not turn into the default. An environment variable overrides the file.

```medaka
import env
import int
import list.{lookup}
import toml
import toml.{Toml(..)}

data Settings = { host : String, port : Int }

-- The value at `key`, or `fallback` when the file leaves it out. The `get`
-- functions of `toml` answer `None` for a value of another type too.
setting : (String -> Toml -> Option a) -> a -> String -> Toml -> Result String a
setting get fallback key (doc@(Toml entries)) = match get key doc
  Some value => Ok value
  None => match lookup key entries
    None => Ok fallback
    Some found => Err "\{key}: \{found} has the wrong type"

settingsIn : String -> <Env "SERVER_PORT"> Result String Settings
settingsIn text = do
  doc <- Toml.parse text
  host <- setting Toml.getString "localhost" "server.host" doc
  written <- setting Toml.getInt 8080 "server.port" doc
  port <- match Env.get "SERVER_PORT"
    Some n => okOr "SERVER_PORT: `\{n}` is not a number" (Int.parse n)
    None => Ok written
  pure Settings { host, port }

main = match flatMap settingsIn (readFile "settings.toml")
  Ok s => println "listening on \{s.host}:\{s.port}"
  Err why => println "cannot start: \{why}"
```

```
$ cat settings.toml
[server]
port = 9000
$ medaka run settings.mdk
listening on localhost:9000
$ SERVER_PORT=80 medaka run settings.mdk
listening on localhost:80
$ printf '[server]\nport = "9000"\n' > settings.toml
$ medaka run settings.mdk
cannot start: server.port: "9000" has the wrong type
```

## List monthly payment dates

[`addMonths`](../stdlib/time.date.md#addmonths) moves to the last day of a month that is too
short. Count every payment from the first one, because adding a month to 28 February gives
28 March.

```medaka
import time.date.{Date, addMonths, daysBetween, formatIso, parseIso, weekday}

-- The next `n` monthly payments. Each is counted from the first, so a loan
-- that starts on the 31st returns to the 31st after a short month.
payments : Int -> Date -> List Date
payments n first = map (i => addMonths i first) [0..n]

main = match (parseIso "2027-01-31", parseIso "2027-06-15")
  (Some first, Some review) =>
    each (d => println "\{formatIso d} \{debug (weekday d)}") (payments 4 first)
    println "\{daysBetween first review} days until the review"
  _ => println "expected dates as YYYY-MM-DD"
```

```medaka-expect
2027-01-31 Sunday
2027-02-28 Sunday
2027-03-31 Wednesday
2027-04-30 Friday
135 days until the review
```

[`today`](../stdlib/time.date.md#today) gives the current date in UTC, and
[`time.date_time`](../stdlib/time.date_time.md) has dates with a time of day.

## Report every mistake in a form

A `do` block over `Result` stops at the first error. [`map3`](../stdlib/core.md#map3) over
three [`Validation`](../stdlib/validation.md) values runs every check and joins the errors.

```medaka
import int
import string.{contains}
import validation as V
import validation.{Validation(..)}

data Signup = { email : String, age : Int, plan : String } deriving (Debug)

check : String -> Bool -> a -> Validation (List String) a
check message ok value = if ok then Success value else Failure [message]

email : String -> Validation (List String) String
email text = check "email: no @ in `\{text}`" (contains "@" text) text

age : String -> Validation (List String) Int
age text = match Int.parse text
  Some n => check "age: must be at least 18" (n >= 18) n
  None => Failure ["age: `\{text}` is not a number"]

plan : String -> Validation (List String) String
plan text =
  check "plan: `\{text}` is not free or pro" (elem text ["free", "pro"]) text

signup : String -> String -> String -> Result (List String) Signup
signup e a p =
  let build = e a p => Signup { email = e, age = a, plan = p }
  V.toResult (map3 build (email e) (age a) (plan p))

report : Result (List String) Signup -> <Stdout> Unit
report (Ok s) = println "welcome, \{s.email}"
report (Err problems) = each println problems

main =
  report (signup "ada@example.com" "36" "pro")
  report (signup "ada.example.com" "12" "gold")
```

```medaka-expect
welcome, ada@example.com
email: no @ in `ada.example.com`
age: must be at least 18
plan: `gold` is not free or pro
```

## Remember results to suggest the closest word

The number of edits between two words depends on the edits between their beginnings, and
the same beginnings come up again and again.
[`getOrInsertWithInPlace`](../stdlib/hash_map.md#getorinsertwithinplace) works each one out
once and then reads it from the table.

```medaka
import hash_map.{HashMap, getOrInsertWithInPlace, new}
import list.{minimumOn}
import string
import string.{toChars}

-- The letters to add, remove or change to turn the first `i` of `a` into the
-- first `j` of `b`.
edits : HashMap (Int, Int) Int -> Array Char -> Array Char -> Int -> Int -> Int
edits _ _ _ 0 j = j
edits _ _ _ i 0 = i
edits seen a b i j =
  let go = edits seen a b
  getOrInsertWithInPlace
    (_ =>
      if a[i - 1] == b[j - 1] then
        go (i - 1) (j - 1)
      else
        1 + min (go (i - 1) (j - 1)) (min (go (i - 1) j) (go i (j - 1))))
    (i, j)
    seen

distance : String -> String -> Int
distance a b =
  edits (new ()) (toChars a) (toChars b) (String.length a) (String.length b)

main =
  let commands = ["checkout", "cherry-pick", "commit", "configuration"]
  println (distance "kitten" "sitting")
  println (minimumOn (distance "chekcout") commands)
  println (minimumOn (distance "comit") commands)
```

```medaka-expect
3
Some checkout
Some commit
```

`distance` creates the table and passes it in. Nothing in the type of `edits` shows that it
writes to the table, because changing a value in memory is not an effect.

## Retry, and give up after a time limit

`retry` takes any task that returns a `Result`. [`timeout`](../stdlib/async.md#timeout)
covers all the attempts and the waits between them.

```medaka
import async.{Async, liftIO, sleep, timeout}
import time.duration.{Duration, millis, scale, seconds}

-- Runs `task` up to `tries` times and doubles the wait after each failure.
retry : Int ->
  Duration ->
  Async <Clock | e> (Result err a) ->
  Async <Clock | e> (Result err a)
retry tries wait task = defer
  result <- task
  match result
    Err _ if tries > 1 => defer
      sleep wait
      retry (tries - 1) (scale 2 wait) task
    _ => deferPure result

-- Stands in for a request to a service that fails twice and then answers.
fetch : Ref Int -> Async <Stdout | e> (Result String String)
fetch calls = liftIO (_ =>
  calls := !calls + 1
  println "attempt \{!calls}"
  if !calls < 3 then Err "busy" else Ok "42 items")

main : Async <Clock, Stdout> Unit
main = defer
  answer <- timeout (seconds 5) (retry 4 (millis 20) (fetch (Ref 0)))
  liftIO (_ => match answer
    Some (Ok body) => println body
    Some (Err why) => println "gave up: \{why}"
    None => println "no answer within 5 seconds")
```

```medaka-expect
attempt 1
attempt 2
attempt 3
42 items
```

## Run tasks at the same time when some may fail

[`concurrentAtMost`](../stdlib/async.md#concurrentatmost) keeps two downloads going and
returns the results in the order of the list. A download that fails is an `Err` in that
list, and the others carry on.

```medaka
import async.{Async, concurrentAtMost, liftIO, sleep}
import list.{partitionResults}
import time.duration.{millis}

-- Stands in for a download.
download : (String, Int) -> Async <Clock | e> (Result String String)
download (name, ms) = defer
  sleep (millis ms)
  deferPure (if name == "b.txt" then
    Err "\{name}: not found"
  else
    Ok "\{name}: saved")

files = [("a.txt", 60), ("b.txt", 10), ("c.txt", 30)]

main : Async <Clock, Stdout> Unit
main = defer
  results <- concurrentAtMost 2 (map download files)
  let (failed, saved) = partitionResults results
  liftIO (_ =>
    each println saved
    println "\{length failed} failed: \{failed}")
```

```medaka-expect
a.txt: saved
c.txt: saved
1 failed: [b.txt: not found]
```

## Send a message over TCP and read the reply

The program is both the server and its client. Port 0 asks the system for a free port.

```medaka
import async.{Async, liftIO}
import async.scope.{Scope, scope}
import bytes as B
import io_error.{IoError}
import net.{Connection, listen, listenPort}
import net_async as Net
import string.{toUpper}

textOf : B.Bytes -> String
textOf received = optionOr "?" (B.decodeUtf8 received)

shout : Connection h -> Async <Clock, Net h | e> (Result IoError Unit)
shout conn = defer
  received <- Net.recv conn 1024
  match received
    Ok bytes => Net.sendString conn (toUpper (textOf bytes))
    Err e => deferPure (Err e)

ask : Int ->
  String ->
  Async <Clock, Net "127.0.0.1" | e> (Result IoError String)
ask port text = defer
  opened <- Net.connect "127.0.0.1" port
  match opened
    Err e => deferPure (Err e)
    Ok conn => defer
      sent <- Net.sendString conn text
      reply <- match sent
        Ok _ => Net.recv conn 1024
        Err e => deferPure (Err e)
      _ <- Net.close conn
      deferPure (map textOf reply)

main : Async <Clock, Net "127.0.0.1", Stdout> Unit
main = match listen "127.0.0.1" 0
  Err e => liftIO (_ => println "cannot listen: \{e}")
  Ok listener => scope (owner => defer
    Scope.spawn owner (deferMap (_ => ()) (Net.serve listener shout))
    answer <- ask (resultOr 0 (listenPort listener)) "hello"
    liftIO (_ => match answer
      Ok text => println text
      Err e => println "failed: \{e}")
    _ <- Net.closeListener listener
    deferPure ())
```

`medaka run` has no sockets, so build it:

```
$ medaka build shout.mdk -o shout
built shout.mdk -> shout
$ ./shout
HELLO
```

TCP delivers a stream of bytes, and one `recv` may return only part of a message. A real
protocol has to mark where each message ends.
[Sockets](../advanced/concurrency-2-sockets.md) has a server with several clients and time
limits.

## Check a property on random input

`medaka test` runs each `prop` on 100 generated values. When one fails, it looks for a
smaller value that also fails and prints that.

```medaka
import list.{group, head, replicate}

-- Run-length encoding: "aaab" becomes [('a', 3), ('b', 1)].
encode : Eq a => List a -> List (a, Int)
encode xs = filterMap (run => map (x => (x, length run)) (head run)) (group xs)

decode : List (a, Int) -> List a
decode runs = flatMap ((x, n) => replicate n x) runs

prop "decode undoes encode" (xs : List Bool) = decode (encode xs) == xs

prop "encode is never longer" (xs : List Int) = length (encode xs) <= length xs

main = println (debug (encode ['a', 'a', 'a', 'b', 'c', 'c']))
```

```medaka-expect
[('a', 3), ('b', 1), ('c', 2)]
```

```
$ medaka test rle.mdk
running doctests in rle.mdk
  (no doctests found)
Testing "decode undoes encode" [native] ... OK (100 tests passed)
Testing "encode is never longer" [native] ... OK (100 tests passed)

rle.mdk: properties 2/2 passed
```

[Testing in Depth](../advanced/testing.md#properties) shows how to control what is
generated.
