# Coming from Rust

Here is a struct, a method that changes it, and a parser that uses `?`:

```
#[derive(Debug, PartialEq)]
struct Item { name: String, qty: i64 }

impl Item {
    fn restock(&mut self, n: i64) { self.qty += n; }
}

fn parse_item(line: &str) -> Result<Item, String> {
    let (name, count) = line.split_once(',').ok_or(format!("no comma in `{line}`"))?;
    let qty = count.parse().map_err(|_| format!("bad count `{count}`"))?;
    Ok(Item { name: name.to_string(), qty })
}
```

In Medaka the method becomes a function that returns a new record, and `?` becomes `<-` in
a `do` block:

```medaka
import int
import string.{splitOnce}

data Item = { name : String, qty : Int } deriving (Debug, Eq)

restock : Int -> Item -> Item
restock n item = { item | qty = item.qty + n }

parseItem : String -> Result String Item
parseItem line = do
  (name, count) <- okOr "no comma in `\{line}`" (splitOnce "," line)
  qty <- okOr "bad count `\{count}`" (Int.parse count)
  pure Item { name, qty }

main =
  println (debug (map (restock 5) (parseItem "bolts,40")))
  println (debug (parseItem "nuts,many"))
```

```medaka-expect
Ok (Item { name = "bolts", qty = 45 })
Err "bad count `many`"
```

Enums, `match`, `Option`, `Result`, `deriving` and bounds on generic functions work much as
you expect.

## Memory

There are no lifetimes, references or moves, and a garbage collector frees memory. Records,
lists and maps cannot be changed in place, so sharing them is safe. An `Array`, a `Vector`, a
`HashMap` and a `Ref` can be changed, and after `let b = a` a write through `b` shows in `a`.
Rust would refuse that program; here you have to notice it yourself, and call
`Array.copy a` where you need a second array.

`[1, 2, 3]` is an immutable linked list, not a `Vec`. For indexing use an array,
`[|1, 2, 3|]`, and for `push` a [`Vector`](../stdlib/vector.md).

There is no `Drop`. `readFile` and `writeFile` close the file themselves, and for a large
file or a socket there are functions that take the body and close the handle after it, such
as [`withReader`](../stdlib/file.md#withreader) and
[`withConnection`](../stdlib/net.md#withconnection).

## Errors, `match` and numbers

`Result<Item, String>` is written `Result String Item`, with the error type first. Every
step of a `do` block must have the same error type, because `<-` does not call `From` the
way `?` does. Wrap a step that differs in `mapErr`. The block is the only early exit you
get, since there is no `return`.

If a `match` leaves out a constructor the compiler warns and still builds the program, which
stops with an error if it reaches the missing case.

An `Int` has 63 bits, and overflow stops the program in every build. The modules
[`u8`](../stdlib/u8.md), [`u32`](../stdlib/u32.md), [`i64`](../stdlib/i64.md) and others have
the fixed widths. Conversions are functions such as `intToFloat`, where Rust has `as`.

## Traits and interfaces

A trait is an `interface`, and `impl Display Item where` reads like `impl Display for Item`.
An implementation must be in the module that declares the interface or the module that
declares the type. Rust's rule is per crate; this one is per module.

Values have no methods, so a function of an interface is called like any other:
`display item`. Implementations may overlap, and
[the most specific one is used](../advanced/interfaces-1-selection.md). There is no
`dyn Trait`: for a list of mixed things, use a `data` type with a constructor for each, or
a record of functions.

## Effects, `unsafe` and `async`

A signature lists the I/O a function may do, as in
`load : String -> <FileRead> Result String Config`. Callers inherit the label, much as
callers of an `async fn` become `async`, but the call itself is an ordinary call with no
`.await`. A function that takes a callback can pass the callback's effects along, so `map`
and `each` work with functions that do I/O and with functions that do none.

A function with no labels can still write to an array it was given, or stop the program.
There is no `unsafe` keyword; a function that calls into C has the label `FFI`.

Async code is a library, [`async`](../advanced/concurrency-1-tasks.md). An `Async` value
does nothing until it is run, like a `Future`. All tasks share one thread, so there is no
`Send` or `Sync`, and a long computation holds up the other tasks.

## Rust idioms in Medaka

The Medaka column uses these imports and values:

```medaka-nocheck: setup only; the table that follows holds the cells that complete this program
import float
import hash_map
import int
import list.{indexed, head, sortOn}
import string.{split, trim}
import vector

data Item = { name : String, qty : Int } deriving (Debug, Eq)

main =
  let item = Item { name = "bolts", qty = 40 }
  let items = [item, Item { name = "nuts", qty = 12 }]
  let xs = [1, 2, 3]
  let opt = Some "7"
  let n = Ref 0
  let v = Vector.fromList xs
  let counts = HashMap.new ()
```

| Rust | Medaka |
|---|---|
| `format!("{}: {}", item.name, item.qty)` | `"\{item.name}: \{item.qty}"` |
| `format!("{item:?}")` | `debug item` |
| `Item { qty: 5, ..item }` | `{ item \| qty = 5 }` |
| `n += 1` | `n := !n + 1` |
| `for x in &xs { println!("{x}") }` | `each println xs` |
| `for (i, x) in xs.iter().enumerate() { println!("{i}: {x}") }` | `each ((i, x) => println "\{i}: \{x}") (indexed xs)` |
| `(0..3).collect::<Vec<_>>()` | `[0..3]` |
| `xs.iter().map(\|x\| x * 2)` | `map (* 2) xs` |
| `xs.iter().filter(\|x\| **x > 1).sum::<i64>()` | `sum (filter (> 1) xs)` |
| `xs.iter().fold(0, \|acc, x\| acc * 10 + x)` | `fold (acc x => acc * 10 + x) 0 xs` |
| `xs.iter().any(\|x\| *x > 2)` | `any (> 2) xs` |
| `items.sort_by_key(\|i\| i.qty)` | `sortOn (i => i.qty) items` |
| `"a, b".split(',').map(str::trim)` | `map trim (split "," "a, b")` |
| `"42".parse::<i64>().ok()` | `Int.parse "42"` |
| `xs.first().unwrap_or(&0)` | `optionOr 0 (head xs)` |
| `opt.and_then(\|s\| s.parse::<i64>().ok())` | `flatMap Int.parse opt` |
| `if let Some(x) = xs.first() { println!("{x}") }` | `each println (head xs)` |
| `xs.first().is_some()` | `isSome (head xs)` |
| `fs::read_to_string("config.toml").map_err(\|e\| format!("config: {e}"))` | `mapErr (e => "config: \{e}") (readFile "config.toml")` |
| `fs::write("out.txt", "hello\n").expect("write failed")` | `resultOrPanic "write failed" (writeFile "out.txt" "hello\n")` |
| `item.qty as f64 * 0.5` | `intToFloat item.qty * 0.5` |
| `2.9_f64 as i64` | `floatToInt 2.9` |
| `v.push(4)` | `Vector.pushInPlace 4 v` |
| `*counts.entry("a").or_insert(0) += 1` | `HashMap.insertWithInPlace (+) "a" 1 counts` |
| `env::args().skip(1)` | `args ()` |

`sortOn` returns a new list, where `sort_by_key` changes the one it is given.
