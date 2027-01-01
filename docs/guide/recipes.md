# Recipes

Each program here does one job and runs as it stands. Its input is written in the
program, so to use one on a file, replace that text with the result of `readFile path`.
Reading, editing and counting files, running commands, and command-line flags are in
[Writing a script in Medaka](11-writing-scripts.md).

## Read JSON into records and say where it is wrong

A decoder describes the shape you expect. When the document does not have it, the error
gives the path to the value at fault.

```medaka
import json.{parse}
import json.decoder.{Decoder, decode, field, int, list, optionalField, string}

data Server = { name : String, port : Int, region : Option String }

server : Decoder Server
server = defer
  name <- field "name" string
  port <- field "port" int
  region <- optionalField "region" string
  deferPure Server { name = name, port = port, region = region }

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
import float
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

The [`toml`](../stdlib/toml.md) reader looks a value up by its section and key. Here an
environment variable overrides the file.

```medaka
import env
import int
import toml

data Settings = { host : String, port : Int, verbose : Bool }

-- The environment wins over the file, and the file over the default.
port : Option String -> Option Int -> Result String Int
port (Some text) _ =
  okOr "SERVER_PORT: `\{text}` is not a number" (Int.parse text)
port None fromFile = Ok (optionOr 8080 fromFile)

settings : String -> <Env "SERVER_PORT"> Result String Settings
settings text = do
  doc <- Toml.parse text
  p <- port (Env.get "SERVER_PORT") (Toml.getInt "server.port" doc)
  pure Settings {
    host = optionOr "localhost" (Toml.getString "server.host" doc),
    port = p,
    verbose = optionOr False (Toml.getBool "server.verbose" doc),
  }

file = """
  [server]
  port = 9000
  """

main = match settings file
  Ok s => println "\{s.host}:\{s.port}, verbose: \{s.verbose}"
  Err why => println why
```

```medaka-expect
localhost:9000, verbose: False
```

```
$ SERVER_PORT=80 medaka run settings.mdk
localhost:80, verbose: False
$ SERVER_PORT=http medaka run settings.mdk
SERVER_PORT: `http` is not a number
```

## Work out dates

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

A `do` block over `Result` stops at the first error. `ap` over a
[`Validation`](../stdlib/validation.md) runs every check and joins the errors.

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
  V.toResult (ap (ap (map build (email e)) (age a)) (plan p))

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

## Remember the results of a slow function

[`getOrInsertWithInPlace`](../stdlib/hash_map.md#getorinsertwithinplace) calls its function
only when the key is missing. The program finds the number up to 10,000 with the longest
Collatz sequence, and each sequence reuses the ones already counted.

```medaka
import hash_map.{HashMap, getOrInsertWithInPlace, new, size}

-- The number of steps the Collatz sequence takes from `n` to 1.
steps : HashMap Int Int -> Int -> Int
steps _ 1 = 0
steps seen n =
  let next = if isEven n then n / 2 else 3 * n + 1
  getOrInsertWithInPlace (_ => 1 + steps seen next) n seen

main =
  let seen = new ()
  let longest = maximum (map (n => (steps seen n, n)) [1..=10000])
  println (debug longest)
  println "\{size seen} results kept"
```

```medaka-expect
Some (261, 6171)
21663 results kept
```

The caller creates the table and passes it in. Nothing in the type of `steps` shows that it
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

shout : Connection h -> Async <Clock, Net h | e> (Result IoError Unit)
shout conn = deferThen (Net.recv conn 1024) (received => match received
  Ok bytes => Net.sendString conn (toUpper (optionOr "?" (B.decodeUtf8 bytes)))
  Err e => deferPure (Err e))

ask : Int -> String -> Async <Clock, Net "127.0.0.1" | e> String
ask port text = defer
  opened <- Net.connect "127.0.0.1" port
  match opened
    Err e => deferPure "cannot connect: \{e}"
    Ok conn => defer
      _ <- Net.sendString conn text
      reply <- Net.recv conn 1024
      _ <- Net.close conn
      deferPure (match reply
        Ok bytes => optionOr "?" (B.decodeUtf8 bytes)
        Err e => "no reply: \{e}")

main : Async <Clock, Net "127.0.0.1", Stdout> Unit
main = match listen "127.0.0.1" 0
  Err e => liftIO (_ => println "cannot listen: \{e}")
  Ok listener => scope (owner => defer
    Scope.spawn owner (deferMap (_ => ()) (Net.serve listener shout))
    answer <- ask (resultOr 0 (listenPort listener)) "hello"
    liftIO (_ => println answer)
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
