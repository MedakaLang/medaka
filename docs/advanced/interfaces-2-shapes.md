# Interfaces II: Type Constructors and Several Parameters

Every interface in [chapter 5 of the guide](../guide/05-interfaces.md) described
one ordinary type: `Priced Ticket`, `Display Expense`. Two other shapes carry most
of the standard library. `Mappable`, `Foldable` and `Thenable` describe a type
*constructor*, such as `List` or `Option`, with its element type left open.
`Index` and `FromEntries` take more than one parameter. This chapter covers both
shapes, and then what an `impl` of any shape must and may contain.

## An interface over a type constructor

Look at how `Mappable` uses its parameter:

```medaka-nocheck: an interface declaration quoted from the prelude, not a standalone program
interface Mappable f where
  map : (a -> <e> b) -> f a -> <e> f b
```

`f` is applied to other types, `f a` and `f b`. So `f` is not a type like `Int`.
It stands for something that takes a type and gives one back: `List`, `Option`,
`Array`. The implementation names the constructor bare, with no element type,
because the method has to work for every element type.

Any type you declare with a parameter can take part:

```medaka
data Tree a = Leaf | Node (Tree a) a (Tree a)

impl Mappable Tree where
  map _ Leaf = Leaf
  map f (Node l x r) = Node (map f l) (f x) (map f r)

impl Foldable Tree where
  fold _ acc Leaf = acc
  fold f acc (Node l x r) = fold f (f (fold f acc l) x) r
  foldRight _ acc Leaf = acc
  foldRight f acc (Node l x r) = foldRight f (f x (foldRight f acc r)) l
  toList t = foldRight (x acc => x :: acc) [] t

sample : Tree Int
sample = Node (Node Leaf 1 Leaf) 2 (Node Leaf 3 Leaf)

main =
  println (toList (map (x => x * 10) sample))
  println (sum sample)
  println (length sample)
  println (any (x => x > 2) sample)
  println (maximum sample)
```

```medaka-expect
[10, 20, 30]
6
3
True
Some 3
```

Three methods of `Foldable` were written here, and five things worked. `sum`,
`any` and `maximum` are ordinary prelude functions with a `Foldable t =>`
constraint, and `length` is a `Foldable` method with a default. This is the
payoff of implementing a constructor-level interface: everything already written
against the interface now accepts your type.

## Kinds

The difference between `Int` and `List` has a name. `Int` has kind `Type`: it is a
type of values. `List` has kind `Type -> Type`: give it a type and it is one. An
interface's parameter has whichever kind its methods use it at, and an `impl` has
to supply a type of that kind. Supplying the wrong one is an error at the head:

```
error: kinds.mdk:3:15: `Tree` has kind `Type`, but a type of kind `Type -> Type` is expected here; write a type of that kind [T-WRITTEN-KIND-MISMATCH]
  |
3 | impl Mappable (Tree Int) where
  |                ^
```

`Tree Int` is already a complete type, so there is no element type left for `map`
to change.

A constructor with two parameters has kind `Type -> Type -> Type`, which does not
fit either. Fill in its first parameter and what remains does:

```medaka
data Tagged t a = Tagged t a

impl Mappable (Tagged t) where
  map f (Tagged t x) = Tagged t (f x)

label : Tagged String Int -> String
label (Tagged t n) = "\{t}=\{n}"

main = println (label (map (x => x + 1) (Tagged "n" 41)))
```

```medaka-expect
n=42
```

`Tagged t` is a `Tagged` whose tag type is fixed, with the payload type still
open, and that is the parameter `map` works on. Only a leading run of parameters
can be filled in this way, so the mapped parameter is always the last one. That
is the reason `Result e a` puts its error type first: `Result e` is the
constructor that `Mappable` and `Thenable` are implemented for, and `map` reaches
the `Ok` side.

## Declaring one yourself

Nothing marks an interface as constructor-level. Use the parameter applied to
another type in the methods, and it is one:

```medaka
import list.{reverse}

interface Container f where
  fresh : f a
  insert : a -> f a -> f a
  items : f a -> List a

data Stack a = Stack (List a)

data Queue a = Queue (List a)

impl Container Stack where
  fresh = Stack []
  insert x (Stack xs) = Stack (x :: xs)
  items (Stack xs) = xs

impl Container Queue where
  fresh = Queue []
  insert x (Queue xs) = Queue (x :: xs)
  items (Queue xs) = reverse xs

fill : Container f => List a -> f a
fill xs = fold (acc x => insert x acc) fresh xs

main =
  println (items (fill [1, 2, 3] : Stack Int))
  println (items (fill [1, 2, 3] : Queue Int))
```

```medaka-expect
[3, 2, 1]
[1, 2, 3]
```

`fill` is written once and builds either container. Which one is decided by the
result type, as in [the previous chapter](interfaces-1-selection.md): the two
annotations in `main` are the only place `Stack` and `Queue` are named.

## Interfaces with several parameters

An interface can relate more than one type. The prelude's `Index` has three: the
container, the key, and the value read at that key.

```medaka-nocheck: an interface declaration quoted from the prelude, not a standalone program
interface Index c k v where
  index : c -> k -> v
```

The `c[k]` syntax calls `index`, so an implementation gives a type of your own
square brackets. All of the parameters take part in choosing an implementation,
which lets one container be indexed in more than one way:

```medaka
data Grid = Grid Int (Array Int)

impl Index Grid (Int, Int) Int where
  index (Grid w cells) (r, c) = cells[r * w + c]

impl Index Grid Int (List Int) where
  index (Grid w cells) r = map (c => cells[r * w + c]) [0..w]

main =
  let g = Grid 2 [|1, 2, 3, 4|]
  println g[(1, 0)]
  println g[1]
```

```medaka-expect
3
[3, 4]
```

A pair of indices reads one cell, and a single index reads a row. The two
implementations share the container type and differ in the key, and the key's
type at each use picks between them.

`FromEntries` is the two-parameter interface behind the literal syntax of `Map`
and `Set`. Its parameters are the container and the type of one entry, and
implementing it gives your own type a literal:

```medaka
data Bag a = Bag (List a)

impl FromEntries (Bag a) a where
  fromEntries xs = Bag xs

data Assoc k v = Assoc (List (k, v))

impl FromEntries (Assoc k v) (k, v) where
  fromEntries xs = Assoc xs

size : Bag a -> Int
size (Bag xs) = length xs

keysOf : Assoc k v -> List k
keysOf (Assoc xs) = map fst xs

main =
  println (size Bag { 1, 2, 2, 3 })
  println (keysOf Assoc { "a" => 1, "b" => 2 })
```

```medaka-expect
4
[a, b]
```

`Name { x, y }` is `fromEntries [x, y]` at the type `Name`, and
`Name { k => v }` is `fromEntries [(k, v)]`. The entry type in the `impl` head
says which of the two forms a container takes.

## What an impl must contain

An `impl` defines every method that has no default, and nothing else. Leaving one
out is an error that names it:

```
error: shape.mdk:8:17: `impl Shape Box` is missing the method `name`; define `name` in the impl [T-INCOMPLETE-IMPL]
  |
8 |   area (Box w) = w
  |                  ^
```

So is defining something the interface does not declare:

```
error: shape.mdk:8:22: interface `Shape` has no method `perimeter` [R-METHOD-NOT-IN-INTERFACE]
  |
8 |   perimeter (Box w) = 4.0 * w
  |                       ^
```

A method with a default can be left out or defined. Defining it is worth doing
when the type can answer faster than the default does. `Foldable`'s `length`
counts by folding, and a container that stores its size can simply return it:

```medaka
data Counted a = Counted Int (List a)

impl Foldable Counted where
  fold f acc (Counted _ xs) = fold f acc xs
  foldRight f acc (Counted _ xs) = foldRight f acc xs
  toList (Counted _ xs) = xs
  length (Counted n _) = n

main =
  let c = Counted 3 ["a", "b", "c"]
  println (length c)
  println (isEmpty c)
```

```medaka-expect
3
False
```

An override has to agree with the default it replaces. Generic code calls
`length` without knowing which definition it gets.

## Interfaces that require others

`requires` on an interface makes another interface a precondition. Two things
follow, one for whoever writes an implementation and one for whoever uses the
interface.

```medaka
interface Shape a where
  area : a -> Float

interface Solid a requires Shape a where
  height : a -> Float
  volume : a -> Float
  volume x = area x * height x

data Box = Box Float Float Float

impl Shape Box where
  area (Box w d _) = w * d

impl Solid Box where
  height (Box _ _ h) = h

describe : Solid a => a -> String
describe x = "area \{area x}, volume \{volume x}"

main = println (describe (Box 2.0 3.0 4.0))
```

```medaka-expect
area 6.0, volume 24.0
```

For the user, `Solid a` in a signature brings `Shape a` with it. `describe` calls
`area` under a `Solid` constraint alone, and so does the default body of `volume`
inside the interface.

For the implementer, `impl Solid Box` is accepted only because `impl Shape Box`
exists. Without it:

```
error: solid.mdk:9:5: `impl Solid Box` requires the superinterface `Shape Box`, which no impl covers; add an `impl Shape Box` covering it, or add `requires Shape Box` to the impl [T-MISSING-SUPER-IMPL]
  |
9 | impl Solid Box where
  |      ^
```

The prelude's hierarchy is built this way. `Ord` requires `Eq`. `Thenable`
requires `Applicative`, which requires `Mappable`, so a type that works in a `do`
block has all three. The [next chapter](interfaces-3-thenable.md) writes those
three implementations for a type of its own.
