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

- Types go by name. Two records with the same fields are different types, and a literal
  names its type: `User { name = "Ada", … }`. For a one-off group of values use a tuple.
- Every field is written. An optional field has the type `Option String`, and you
  write `email = None`. There is no `null`, `undefined` or `any`.
- There are no casts. `JSON.parse(text) as User` has no counterpart. `Json.parse` gives
  a `Json` value, and a [decoder](recipes.md#read-json-into-records-and-say-where-it-is-wrong)
  turns it into a `User` or says what is wrong.
- Conditions are `Bool`. An empty string or a zero is not false. Write `s == ""` or
  `n == 0`.
- `==` compares contents. Two records with equal fields are equal, once the type says
  `deriving (Eq)`.
- A missing case is a warning. `match` tells you which constructor you left out, as a
  `never` check would, but the program still runs.

## Numbers and arrays

`Int` and `Float` are separate. `3 / 2` is `1`, and multiplying a `length` by `2.5` is a type
error until you write `intToFloat`. An `Int` has 63 bits, so 9007199254740993 is exact, and
a result that does not fit stops the program.

`[1, 2, 3]` is an immutable linked list. Reading near its end is slow, so for work by index
use an array, `[|1, 2, 3|]`. For something to `push` to, use a
[`Vector`](../stdlib/vector.md). Reading past the end stops the program instead of
giving `undefined`; `Array.get` returns an `Option`.

## Errors and promises

Nothing throws. A function that can fail returns `Result String User`, with the error type
first, and a `do` block runs steps until one of them is an `Err`. `panic` stops the program
and cannot be caught.

`readFile path` waits for the file and returns its contents, with no promise and no
`await`. You can tell that a function does I/O from its effect, as in
`load : String -> <FileRead> Result String User`. The effect also says which kind: this
function reads files and cannot use the network.

To do several things at once there is a library, [`async`](../advanced/concurrency-1-tasks.md).
An `Async` value does nothing until it is run or awaited, whereas a promise has already
started by the time you hold it. Its blocks start with `defer`, and `<-` is the `await`.

## TypeScript idioms in Medaka

The lines on the right belong to this program:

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
  let xs = [3, 1, 2]
  let v = Vector.fromList xs
  let ages = Map { "ada" => 36 }
```

| TypeScript | Medaka |
|---|---|
| `` `${user.name}: ${xs.length}` `` | `println "\{user.name}: \{length xs}"` |
| `console.log(user)` | `println (debug user)` |
| `{ ...user, name: "Bo" }` | `println (debug { user \| name = "Bo" })` |
| `isDeepStrictEqual(a, b)` | `println (user == { user \| name = "Bo" })` |
| `user.email ?? "none"` | `println (optionOr "none" user.email)` |
| `user.email?.length` | `println (map String.length user.email)` |
| `xs.length ? "some" : "none"` | `println (if isEmpty xs then "none" else "some")` |
| `for (const x of xs) console.log(x)` | `each println xs` |
| `xs.forEach((x, i) => …)` | `each ((i, x) => println "\{i}: \{x}") (indexed xs)` |
| `xs.map(x => x * 2)` | `println (map (* 2) xs)` |
| `xs.filter(x => x > 1)` | `println (filter (> 1) xs)` |
| `xs.reduce((a, x) => a + x, 0)` | `println (fold (+) 0 xs)` |
| `xs.find(x => x > 1)` | `println (find (> 1) xs)` |
| `xs.includes(2)` | `println (elem 2 xs)` |
| `xs.some(x => x > 2)` | `println (any (> 2) xs)` |
| `[...xs, 4]` | `println (xs ++ [4])` |
| `xs.toSorted((a, b) => a - b)` | `println (sort xs)` |
| `users.toSorted((a, b) => a.name.localeCompare(b.name))` | `println (debug (sortOn (u => u.name) [user]))` |
| `v.push(4)` | `Vector.pushInPlace 4 v` |
| `xs.join(", ")` | `println (join ", " (map display xs))` |
| `"a,b".split(",")` | `println (split "," "a,b")` |
| `ages.get("ada")` | `println (Map.get "ada" ages)` |
| `[...ages.entries()]` | `println (Map.entries ages)` |
| `Number.parseInt("42", 10)` | `println (Int.parse "42")` |
| `x.toFixed(2)` | `println (Float.toFixed 2 3.14159)` |
| `JSON.stringify(xs)` | `println (Json.render (Json.jArray (map Json.JInt xs)))` |
| `JSON.parse("[1]")` | `println (debug (Json.parse "[1]"))` |
| `await Promise.all([double(1), double(2)])` | `println (run (concurrent [double 1, double 2]))` |
| `try { readFileSync(p, "utf8") } catch (e) { … }` | `println (mapErr (e => "config: \{e}") (readFile "missing.json"))` |
| `process.env.NAME` | `println (debug (Env.get "NO_SUCH_VARIABLE"))` |
| `process.argv.slice(2)` | `println (debug (args ()))` |
