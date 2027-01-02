# Coming from TypeScript

This TypeScript describes a user whose status is one of three things, and prints it:

```
type Status =
  | { kind: "active" }
  | { kind: "invited" }
  | { kind: "suspended"; reason: string };

interface User { name: string; email?: string; status: Status }

function badge(status: Status): string {
  switch (status.kind) {
    case "active": return "active";
    case "invited": return "invited";
    case "suspended": return `suspended: ${status.reason}`;
  }
}

function label(user: User): string {
  return `${user.name} <${user.email ?? "no email"}> (${badge(user.status)})`;
}
```

A Medaka `data` type is a union whose tags are constructors, so there is no `kind` field to
write or compare:

```medaka
data Status = Active | Invited | Suspended String

data User = { name : String, email : Option String, status : Status }

badge : Status -> String
badge Active = "active"
badge Invited = "invited"
badge (Suspended reason) = "suspended: \{reason}"

label : User -> String
label user =
  let contact = optionOr "no email" user.email
  "\{user.name} <\{contact}> (\{badge user.status})"

main =
  println
    (label User {
      name = "Ada",
      email = Some "ada@example.com",
      status = Active,
    })
  println
    (label User { name = "Bo", email = None, status = Suspended "unpaid" })
```

```medaka-expect
Ada <ada@example.com> (active)
Bo <no email> (suspended: unpaid)
```

Inference, generics, closures and template strings carry over. `map`, `filter` and
`fold` (your `reduce`) are functions that take the list last, and `|>` chains them in the
order you are used to: `xs |> filter (> 1) |> map (* 2)`.

## Types

TypeScript compares types by shape. In Medaka two records with the same fields are still
different types, and a literal names the one it builds, as in `User { name = "Ada", … }`. It
must give every field, so an absent `Option String` is written `email = None`. Where you would
return a one-off object, return a tuple or declare a type.

There is no `null`, `undefined`, `any` or cast. In particular `JSON.parse(text) as User` has
no counterpart: `Json.parse` gives a `Json` value, and a
[decoder](recipes.md#read-json-into-records-and-say-where-it-is-wrong) turns that into a
`User` or says which field is wrong.

Conditions must be `Bool`, so test `s == ""` or `n == 0` where you would write `!s` or `!n`.
`==` compares contents, and a type of your own needs `deriving (Eq)` before you can use it.

When a `match` leaves out a constructor the compiler names it, as a `never` check would, but
this is a warning and the program still runs.

## Numbers and arrays

`Int` and `Float` are separate. `3 / 2` is `1`, and multiplying a `length` by `2.5` is a type
error until you write `intToFloat`. An `Int` has 63 bits, so 9007199254740993 is exact, and
a result that does not fit stops the program.

`[1, 2, 3]` is an immutable linked list. Reading near its end is slow, so for work by index
use an array, `[|1, 2, 3|]`. For something to `push` to, use a
[`Vector`](../stdlib/vector.md). Indexing past the end stops the program, where JavaScript
gives `undefined`; `Array.get` returns an `Option`.

## Errors and promises

A function that can fail returns a `Result`, such as `Result String User`, with the error
type first. Matching on it takes the place of `try` and `catch`, and a `do` block runs steps
until one of them is an `Err`. `panic` stops the program and cannot be caught.

`readFile path` waits for the file and returns a `Result` with its contents or an error.
There is no promise and no `await`. You can tell that a function does I/O from its effect,
as in `load : String -> <FileRead> Result String User`. The effect also says which kind: this
function reads files and cannot use the network.

To do several things at once there is a library, [`async`](../advanced/concurrency-1-tasks.md).
An `Async` value does nothing until it is run or awaited, whereas a promise has already
started by the time you hold it. Its blocks start with `defer`, and `<-` is the `await`.

## TypeScript idioms in Medaka

The Medaka column uses these imports and values:

```medaka-nocheck: setup only; the table that follows holds the cells that complete this program
import async.{Async, concurrent, run, sleep}
import env
import float
import int
import json
import list.{indexed, sort, sortOn}
import map.{Map}
import string.{join, split}
import time.duration.{millis}
import vector

data User = { name : String, email : Option String } deriving (Debug, Eq)

double : Int -> Async <Clock | e> Int
double n = defer
  sleep (millis 10)
  deferPure (n * 2)

main =
  let user = User { name = "Ada", email = None }
  let other = User { name = "Bo", email = Some "bo@example.com" }
  let users = [other, user]
  let xs = [3, 1, 2]
  let x = 3.14159
  let v = Vector.fromList xs
  let ages = Map { "ada" => 36 }
```

| TypeScript | Medaka |
|---|---|
| `` `${user.name}: ${xs.length}` `` | `"\{user.name}: \{length xs}"` |
| `console.log(user)` | `println (debug user)` |
| `{ ...user, name: "Bo" }` | `{ user \| name = "Bo" }` |
| `isDeepStrictEqual(user, other)` | `user == other` |
| `user.email ?? "none"` | `optionOr "none" user.email` |
| `user.email?.length` | `map String.length user.email` |
| `xs.length ? "some" : "none"` | `if isEmpty xs then "none" else "some"` |
| `for (const x of xs) console.log(x)` | `each println xs` |
| `` xs.forEach((x, i) => console.log(`${i}: ${x}`)) `` | `each ((i, x) => println "\{i}: \{x}") (indexed xs)` |
| `xs.map(x => x * 2)` | `map (* 2) xs` |
| `xs.filter(x => x > 1)` | `filter (> 1) xs` |
| `xs.reduce((a, x) => a + x, 0)` | `fold (+) 0 xs` |
| `xs.find(x => x > 1)` | `find (> 1) xs` |
| `xs.includes(2)` | `elem 2 xs` |
| `xs.some(x => x > 2)` | `any (> 2) xs` |
| `[...xs, 4]` | `xs ++ [4]` |
| `xs.toSorted((a, b) => a - b)` | `sort xs` |
| `users.toSorted((a, b) => a.name.localeCompare(b.name))` | `sortOn (u => u.name) users` |
| `v.push(4)` | `Vector.pushInPlace 4 v` |
| `xs.join(", ")` | `join ", " (map display xs)` |
| `"a,b".split(",")` | `split "," "a,b"` |
| `ages.get("ada")` | `Map.get "ada" ages` |
| `[...ages.entries()]` | `Map.entries ages` |
| `Number.parseInt("42", 10)` | `Int.parse "42"` |
| `x.toFixed(2)` | `Float.toFixed 2 x` |
| `JSON.stringify(xs)` | `Json.render (Json.jArray (map Json.JInt xs))` |
| `JSON.parse("[1]")` | `Json.parse "[1]"` |
| `await Promise.all([double(1), double(2)])` | `run (concurrent [double 1, double 2])` |
| `try { readFileSync("config.json", "utf8") } catch (e) { … }` | `readFile "config.json"` |
| `process.env.NAME` | `Env.get "NAME"` |
| `process.argv.slice(2)` | `args ()` |

Three rows give different answers on some input. `Int.parse "42px"` is `None`, where
`parseInt` gives 42. `String.length` counts an emoji such as 👍 as 1, where `.length` gives 2.
Strings sort by character code, so `"Zoo"` comes before `"apple"` and `"École"` after
`"zebra"`. `localeCompare` orders them as a dictionary would.
