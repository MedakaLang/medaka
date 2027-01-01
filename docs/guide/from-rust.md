# Coming from Rust

Here is a struct, a method that changes it, and a parser that uses `?`:

```
#[derive(Debug, PartialEq)]
struct Item { name: String, qty: i64 }

impl Item {
    fn restock(&mut self, n: i64) { self.qty += n; }
}

fn parse_item(line: &str) -> Result<Item, String> {
    let (name, text) = line.split_once(',').ok_or(format!("no comma in `{line}`"))?;
    let qty = text.parse().map_err(|_| format!("bad count `{text}`"))?;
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
  (name, text) <- okOr "no comma in `\{line}`" (splitOnce "," line)
  qty <- okOr "bad count `\{text}`" (Int.parse text)
  pure Item { name = name, qty = qty }

main =
  println (debug (map (restock 5) (parseItem "bolts,40")))
  println (debug (parseItem "nuts,many"))
```

```medaka-expect
Ok (Item { name = "bolts", qty = 45 })
Err "bad count `many`"
```

Enums, `match`, `Option`, `Result`, `deriving` and bounds on generic functions
work much as you expect. There are no lifetimes, references or moves, and a garbage
collector frees memory.

## What to watch for

- Mutable values are shared. Records, lists and maps cannot be changed in place, but an
  `Array`, a `Vector`, a `HashMap` and a `Ref` can. After `let b = a`, both names refer to
  the same array, and a write through `b` shows in `a`. No borrow checker stops this. Use
  `Array.copy a` when you need a second one.
- Nothing runs at the end of a scope. There is no `Drop`. `readFile` and `writeFile`
  close the file themselves. For a large file or a socket, use a function that takes the
  body and closes the handle after it, such as
  [`withReader`](../stdlib/file.md#withreader) or
  [`withConnection`](../stdlib/net.md#withconnection).
- The error type comes first. `Result<Item, String>` is `Result String Item`.
- `<-` does not convert errors. Every step of a `do` block has the same error type, so
  wrap a step that differs in `mapErr`. There is no `return` to leave a function early.
- A missing `match` arm is a warning. The program still runs, and stops with an error if
  it reaches the missing case.
- `Int` has 63 bits. Overflow stops the program in every build. For fixed widths there
  are modules such as [`u8`](../stdlib/u8.md), [`u32`](../stdlib/u32.md) and
  [`i64`](../stdlib/i64.md). There is no `as`; conversions are functions such as
  `intToFloat`.

## Traits and interfaces

A trait is an `interface`, and `impl Display Item where` reads like `impl Display for Item`.
An implementation must live with the interface or with the type, as in Rust.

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

The lines on the right belong to this program:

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
  let n = Ref 0
  let v = Vector.fromList xs
  let counts = HashMap.new ()
```

| Rust | Medaka |
|---|---|
| `println!("{}: {}", item.name, item.qty)` | `println "\{item.name}: \{item.qty}"` |
| `println!("{item:?}")` | `println (debug item)` |
| `Item { qty: 5, ..item }` | `println (debug { item \| qty = 5 })` |
| `n += 1` | `n := !n + 1` |
| `for x in &xs { println!("{x}") }` | `each println xs` |
| `for (i, x) in xs.iter().enumerate()` | `each ((i, x) => println "\{i}: \{x}") (indexed xs)` |
| `(0..3).collect::<Vec<_>>()` | `println [0..3]` |
| `xs.iter().map(\|x\| x * 2)` | `println (map (* 2) xs)` |
| `xs.iter().filter(\|x\| **x > 1).sum::<i64>()` | `println (sum (filter (> 1) xs))` |
| `xs.iter().fold(0, \|acc, x\| acc * 10 + x)` | `println (fold (acc x => acc * 10 + x) 0 xs)` |
| `xs.iter().any(\|x\| *x > 2)` | `println (any (> 2) xs)` |
| `items.sort_by_key(\|i\| i.qty)` | `println (debug (sortOn (i => i.qty) items))` |
| `s.split(',').map(str::trim)` | `println (map trim (split "," "a, b"))` |
| `"42".parse::<i64>().ok()` | `println (Int.parse "42")` |
| `xs.first().unwrap_or(&0)` | `println (optionOr 0 (head xs))` |
| `opt.and_then(f)` | `println (flatMap Int.parse (head ["7", "8"]))` |
| `if let Some(x) = xs.first() { … }` | `each println (head xs)` |
| `xs.first().is_some()` | `println (isSome (head xs))` |
| `fs::read_to_string(p).map_err(f)` | `println (mapErr (e => "config: \{e}") (readFile "missing.toml"))` |
| `fs::write(p, s).expect("write failed")` | `resultOrPanic "write failed" (writeFile "out.txt" "hello\n")` |
| `item.qty as f64 * 0.5` | `println (intToFloat item.qty * 0.5)` |
| `2.9_f64 as i64` | `println (floatToInt 2.9)` |
| `v.push(4)` | `Vector.pushInPlace 4 v` |
| `*counts.entry("a").or_insert(0) += 1` | `HashMap.insertWithInPlace (+) "a" 1 counts` |
| `env::args().skip(1)` | `println (debug (args ()))` |
