# META
source_lines=2781
stages=TYPES
diagnostics=TYPES
# SOURCE
{- | The prelude: the basic types and interfaces, and the functions that work
   on them.

   This module defines `Option`, `Result`, and `Ordering`; the interface
   hierarchy (`Eq`, `Ord`, `Semigroup`, `Monoid`, `Debug`, `Display`,
   `Hashable`, `Num`, `Bounded`, `Mappable`, `Applicative`, `Thenable`,
   `Alternative`, `Bimappable`, `Foldable`, `Filterable`, `Traversable`,
   `Index`, `Slice`, `FromEntries`) with instances for the built-in types;
   and the standalone helpers for booleans, options, results, and functions.
   The container-specific operations live in their own modules (`list`,
   `array`, `map`, and so on).

   The guide's [interfaces chapter](../guide/05-interfaces.md) explains what an
   interface is and what `impl` and `=>` mean. -}

-- Loaded as the implicit prelude (stdlib/runtime.mdk + stdlib/core.mdk, read
-- from MEDAKA_ROOT at startup).  Interfaces appear in dependency order, each
-- followed by its impls for the built-in types.
--
-- Style: strict evaluation, so prefer tail-recursive helpers in `where`
-- clauses over right-leaning recursion when traversing potentially-large
-- data.

-- # Data types

-- | The result of a three-way comparison, produced by `compare`.
public export data Ordering = Lt | Eq | Gt

{- | A value that may be absent.

   > isSome (Some 1)
   True
   > isSome None
   False -}
public export data Option a = Some a | None

{- | A computation that either succeeded with `Ok a` or failed with `Err e`.

   Errors are ordinary values. Pattern-match to handle them, or use the
   `Thenable` instance and `do` notation to sequence steps that may fail.

   > isOk (Ok 1)
   True
   > isOk (Err "boom")
   False -}
public export data Result e a = Ok a | Err e

-- # Sockets

{- | A connected TCP socket, at the authority of the host it was opened
   for.

   Only the runtime's externs produce one, so the index is what the extern
   that opened the socket was granted. The `net` module calls it a
   connection. -}
export extern data Socket (h : Authority Net)

{- | A listening TCP socket, at the authority of the address it is bound
   to. A socket it accepts carries the same authority.

   The `net` module calls it a listener. -}
export extern data ListenSocket (a : Authority Net)

-- # Equality and ordering

{- | Equality.

   `eq` must be reflexive, symmetric, and transitive. The `==` operator on
   the primitive types is built in and does not go through this interface;
   the instances here are what let generic `Eq a =>` code work. -}
export interface Eq a where
  eq : a -> a -> Bool

-- | The negation of `eq`.
export
neq : Eq a => a -> a -> Bool
neq x y = not (eq x y)

export impl Eq Int where
  eq a b = a == b

export impl Eq Float where
  eq a b = a == b

export impl Eq Bool where
  eq a b = a == b

export impl Eq String where
  eq a b = a == b

export impl Eq Char where
  eq a b = a == b

export impl Eq Unit where
  eq _ _ = True

export impl Eq (List a) requires Eq a where
  eq [] [] = True
  eq (x :: xs) (y :: ys) = eq x y && eq xs ys
  eq _ _ = False

export impl Eq (Option a) requires Eq a where
  eq None None = True
  eq (Some x) (Some y) = eq x y
  eq _ _ = False

export impl Eq (Result e a) requires Eq e, Eq a where
  eq (Ok x) (Ok y) = eq x y
  eq (Err x) (Err y) = eq x y
  eq _ _ = False

-- Structural equality for tuples (arities 2–5): equal iff every field is.
export impl Eq (a, b) requires Eq a, Eq b where
  eq (a1, b1) (a2, b2) = eq a1 a2 && eq b1 b2

export impl Eq (a, b, c) requires Eq a, Eq b, Eq c where
  eq (a1, b1, c1) (a2, b2, c2) = eq a1 a2 && eq b1 b2 && eq c1 c2

export impl Eq (a, b, c, d) requires Eq a, Eq b, Eq c, Eq d where
  eq (a1, b1, c1, d1) (a2, b2, c2, d2) =
    eq a1 a2 && eq b1 b2 && eq c1 c2 && eq d1 d2

export impl Eq (a, b, c, d, e) requires Eq a, Eq b, Eq c, Eq d, Eq e where
  eq (a1, b1, c1, d1, e1) (a2, b2, c2, d2, e2) =
    eq a1 a2 && eq b1 b2 && eq c1 c2 && eq d1 d2 && eq e1 e2

{- | Types with an associative combining operation.

   `append` backs the `++` operator. It must be associative:
   `append a (append b c)` equals `append (append a b) c`. -}
export interface Semigroup a where
  append : a -> a -> a

export impl Semigroup (List a) where
  append xs ys = xs ++ ys

export impl Semigroup String where
  append s1 s2 = s1 ++ s2

{- | A `Semigroup` with an identity element.

   `empty` must be a left and right identity for `append`:
   `append empty x` and `append x empty` both equal `x`. -}
export interface Monoid a requires Semigroup a where
  empty : a

export impl Monoid (List a) where
  empty = []

export impl Monoid String where
  empty = ""

{- | Types with a total order.

   `compare` is the only method an instance must define. The comparison
   helpers `lt`, `gt`, `lte`, `gte`, `min`, and `max` default to definitions
   in terms of `compare`, and an instance may override them. -}
export interface Ord a requires Eq a where
  compare : a -> a -> Ordering
  lt : a -> a -> Bool
  gt : a -> a -> Bool
  lte : a -> a -> Bool
  gte : a -> a -> Bool
  min : a -> a -> a
  max : a -> a -> a
  lt x y = match compare x y
    Lt => True
    _ => False
  gt x y = match compare x y
    Gt => True
    _ => False
  lte x y = match compare x y
    Gt => False
    _ => True
  gte x y = match compare x y
    Lt => False
    _ => True
  min x y = match compare x y
    Gt => y
    _ => x
  max x y = match compare x y
    Lt => y
    _ => x

{- | `x` limited to the inclusive range `[lo, hi]`.

   Requires `lo <= hi`; otherwise the result is `lo`.

   > clamp 0 10 5
   5
   > clamp 0 10 99
   10 -}
export
clamp : Ord a => a -> a -> a -> a
clamp lo hi = min hi >> max lo

-- > clamp 0 10 (-3)
-- 0

export impl Ord Int where
  compare a b = if a < b then Lt else if a > b then Gt else Eq

-- `True` when `x`'s IEEE-754 sign bit is set.  Deliberately not `x < 0.0`:
-- this also holds for -0.0 (which compares equal to +0.0) and for -NaN (which
-- compares False against everything), and those two are exactly the cases no
-- arithmetic predicate can see.  Reads the sign out of the big-endian IEEE
-- encoding, so it costs an 8-byte Array; `compare` reaches it only for zeros
-- and NaNs, never on the ordered hot path.
floatSignBit : Float -> Bool
floatSignBit x = arrayGetUnsafe 0 (floatToBytes64 x) >= 128

-- totalOrder sign tie-break, used only by `compareNaN` to place -NaN below
-- +NaN.  `compare` does not separate -0.0 from +0.0: the zero sign is
-- normalized away so `compare (-0.0) (+0.0) = Eq`, matching `Eq Float`.
compareBySign : Float -> Float -> Ordering
compareBySign a b = match (floatSignBit a, floatSignBit b)
  (True, False) => Lt
  (False, True) => Gt
  _ => Eq

-- totalOrder for a pair where `< > ==` were all False, i.e. at least one
-- operand is a NaN.  -NaN sits below every non-NaN, +NaN above every non-NaN;
-- two NaNs of the same sign are `Eq`.  `x /= x` is the NaN test (IEEE's only
-- self-inequality); it is inlined rather than calling `isNaN`, which lives in
-- `math.mdk` and cannot be imported by the prelude.
compareNaN : Float -> Float -> Ordering
compareNaN a b
  | a /= a && b /= b = compareBySign a b
  | a /= a = if floatSignBit a then Lt else Gt
  | otherwise = if floatSignBit b then Gt else Lt

{- | Floats are totally ordered, NaN included:

   ```
   -NaN < -inf < ... < -0.0 = +0.0 < ... < +inf < +NaN
   ```

   `compare` agrees with `==` on every non-NaN value, so `-0.0` and `0.0`
   compare `Eq`. Two NaNs of the same sign also compare `Eq`, even though
   `nan == nan` is `False`. This makes `list.sort`, `min`, and `max` deterministic
   on data that contains NaN.

   `lt`, `gt`, `lte`, and `gte` are the IEEE comparisons, and are all `False`
   when either operand is NaN. -}
-- The four relational overrides are required.  `< <= > >=` at Float are the
-- primitive IEEE predicates on every path and all four are False at a NaN
-- operand; the interface defaults would derive them from `compare` and make
-- `nan < 1.0` True.  `min`/`max` keep their compare-derived defaults on
-- purpose: they are not IEEE predicates and are meant to be total.
-- (guards are not accepted in an impl method body, hence the `if` chain)
export impl Ord Float where
  compare a b =
    if a < b then
      Lt
    else if a > b then
      Gt
    else if a == b then
      -- IEEE-equal: the only sign-differing equal pair is ±0.0, normalized to
      -- `Eq` so `compare` agrees with `Eq`.
      Eq
    else
      compareNaN a b
  lt a b = a < b
  gt a b = a > b
  lte a b = a <= b
  gte a b = a >= b

export impl Ord String where
  compare a b = stringCompare a b

export impl Ord Char where
  compare a b = if a < b then Lt else if a > b then Gt else Eq

-- Lexicographic ordering for tuples (arities 2–5): compare field by field,
-- left to right, stopping at the first that differs.
export impl Ord (a, b) requires Ord a, Ord b where
  compare (a1, b1) (a2, b2) = match compare a1 a2
    Eq => compare b1 b2
    o => o

export impl Ord (a, b, c) requires Ord a, Ord b, Ord c where
  compare (a1, b1, c1) (a2, b2, c2) = match compare a1 a2
    Eq => match compare b1 b2
      Eq => compare c1 c2
      o => o
    o => o

export impl Ord (a, b, c, d) requires Ord a, Ord b, Ord c, Ord d where
  compare (a1, b1, c1, d1) (a2, b2, c2, d2) = match compare a1 a2
    Eq => match compare b1 b2
      Eq => match compare c1 c2
        Eq => compare d1 d2
        o => o
      o => o
    o => o

export impl Ord (a, b, c, d, e) requires Ord a, Ord b, Ord c, Ord d, Ord e where
  compare (a1, b1, c1, d1, e1) (a2, b2, c2, d2, e2) = match compare a1 a2
    Eq => match compare b1 b2
      Eq => match compare c1 c2
        Eq => match compare d1 d2
          Eq => compare e1 e2
          o => o
        o => o
      o => o
    o => o

{- | Lists compare lexicographically: element by element, with a proper
   prefix sorting before any list that extends it (`[1] < [1, 2]`,
   `[] < [0]`). -}
export impl Ord (List a) requires Ord a where
  compare [] [] = Eq
  compare [] _ = Lt
  compare _ [] = Gt
  compare (x :: xs) (y :: ys) = match compare x y
    Eq => compare xs ys
    o => o

-- | `None` sorts before every `Some`; two `Some`s compare by their contents.
export impl Ord (Option a) requires Ord a where
  compare None None = Eq
  compare None (Some _) = Lt
  compare (Some _) None = Gt
  compare (Some x) (Some y) = compare x y

-- | `Err` sorts before `Ok`; like constructors compare by their payloads.
export impl Ord (Result e a) requires Ord e, Ord a where
  compare (Err x) (Err y) = compare x y
  compare (Err _) (Ok _) = Lt
  compare (Ok _) (Err _) = Gt
  compare (Ok x) (Ok y) = compare x y

-- # Rendering

{- | Types with a developer-facing text rendering.

   `debug` renders a value as Medaka source: strings and characters are
   quoted and escaped, constructors are shown by name, and lists, arrays,
   and tuples use their literal syntax. `medaka test` compares a doctest's
   result against its expected text with `debug`. `Display` is the
   user-facing counterpart, which leaves strings unquoted. -}
export interface Debug a where
  debug : a -> String

export impl Debug Int where
  debug n = intToString n

export impl Debug Float where
  debug x = floatToString x

export impl Debug Bool where
  debug True = "True"
  debug False = "False"

export impl Debug Unit where
  debug _ = "()"

export impl Debug Ordering where
  debug Lt = "Lt"
  debug Eq = "Eq"
  debug Gt = "Gt"

-- Eq/Ord for Ordering are hand-written (not `deriving`): the `Eq` data
-- constructor collides with the `Eq` class name, so `deriving (Eq)` is
-- ambiguous.  Without these, `o == Lt` check-accepts and `run`s but `build`
-- fails (no Ord/Eq Ordering binary).  Rank Lt < Eq < Gt.
export impl Eq Ordering where
  eq Lt Lt = True
  eq Eq Eq = True
  eq Gt Gt = True
  eq _ _ = False

export impl Ord Ordering where
  compare Lt Lt = Eq
  compare Lt _ = Lt
  compare _ Lt = Gt
  compare Eq Eq = Eq
  compare Eq _ = Lt
  compare _ Eq = Gt
  compare Gt Gt = Eq

-- `Debug String`/`Debug Char` render a quoted, escaped literal (`debug "hi"` is
-- `"hi"`, `debug 'a'` is `'a'`) via the `debugStringLit`/`debugCharLit`
-- externs.  They live in the prelude (not `string.mdk`) so that `debug`-ing a
-- String or Char, the most common doctest result type, resolves without
-- importing `string`.
export impl Debug String where
  debug s = debugStringLit s

export impl Debug Char where
  debug c = debugCharLit c

-- The elements of a list rendered by `render`, each followed by `, ` but the
-- last, as pieces for one `stringConcat`. The tail past the first element is
-- rendered `listChunkSize` elements per direct loop, so the recursion is one
-- frame per chunk: one frame per element overflows wasm's stack.
listChunkSize : Unit -> Int
listChunkSize () = 1024

listItemsChunked : (a -> String) -> List a -> List String
listItemsChunked _ [] = []
listItemsChunked render (x :: rest) = render x :: listChunksFrom render rest

listChunksFrom : (a -> String) -> List a -> List String
listChunksFrom _ [] = []
listChunksFrom render ys =
  let (rev, rest) = listChunkOf render (listChunkSize ()) ys []
  listRevMap identity rev (listChunksFrom render rest)

-- Up to `k` elements rendered as `", "` then the element, onto `acc` reversed,
-- with the unrendered rest of the list.
listChunkOf : (a -> String) ->
  Int ->
  List a ->
  List String ->
  (List String, List a)
listChunkOf _ 0 ys acc = (acc, ys)
listChunkOf _ _ [] acc = (acc, [])
listChunkOf render k (y :: rest) acc =
  listChunkOf render (k - 1) rest (render y :: ", " :: acc)

-- `typecheck.mdk` names `debugListItems` and `displayListItems`.
debugListItems : Debug a => List a -> List String
debugListItems xs = listItemsChunked debug xs

export impl Debug (List a) requires Debug a where
  debug xs = "[\{stringConcat (debugListItems xs)}]"

-- The rendered elements `lo..j` of a `Debug (Array a)` with `, ` between them,
-- prepended to `acc` from the back; mirrors `listItemsChunked` but walks by
-- index (arrays aren't cons-lists).
debugArrayItems : Debug a => Array a -> Int -> Int -> List String -> List String
debugArrayItems arr lo j acc
  | j < lo = acc
  | otherwise =
    let piece = debug (arrayGetUnsafe j arr)
    debugArrayItems arr lo (j - 1) (match acc
      [] => [piece]
      _ => piece :: ", " :: acc)

-- Lives in `core.mdk` (not `array.mdk`) so array literals render without an
-- explicit `import array`.
{- | Arrays render in their literal syntax, `[|1, 2, 3|]`.

   > debug [|1, 2, 3|]
   "[|1, 2, 3|]" -}
export impl Debug (Array a) requires Debug a where
  debug arr =
    "[|\{stringConcat (debugArrayItems arr 0 (arrayLength arr - 1) [])}|]"

-- Lives in `core.mdk` (not `array.mdk`) alongside `Debug`/`Index` so
-- `deriving (Eq)` over a field of array type builds without an `import array`.
export impl Eq (Array a) requires Eq a where
  eq a b =
    if arrayLength a /= arrayLength b then False else eqGo a b 0 (arrayLength a)

eqGo : Eq a => Array a -> Array a -> Int -> Int -> Bool
eqGo a b i n =
  if i >= n then
    True
  else if eq (arrayGetUnsafe i a) (arrayGetUnsafe i b) then
    eqGo a b (i + 1) n
  else
    False

{- | Arrays compare lexicographically, exactly as the lists of their
   elements would. -}
-- Lives here rather than in `array.mdk` for the same reason `Eq (Array a)`
-- does: `deriving (Ord)` over a field of array type must build without an
-- `import array`.
--
-- Lexicographic over the elements, then by length; agrees with `Ord (List a)`
-- on the same elements (see the props below).
export impl Ord (Array a) requires Ord a where
  compare a b =
    let la = arrayLength a
    let lb = arrayLength b
    let go i =
      if i >= la then
        compare la lb
      else if i >= lb then
        Gt
      else match compare (arrayGetUnsafe i a) (arrayGetUnsafe i b)
        Eq => go (i + 1)
        r => r
    go 0

-- Tail-recursive walks backing the `Foldable (Array a)` impl below.
arrToListGo : Array a -> Int -> List a -> List a
arrToListGo arr i acc =
  if i < 0 then acc else arrToListGo arr (i - 1) (arrayGetUnsafe i arr :: acc)

arrFoldUntilGo : (b -> a -> <e> ControlFlow b) ->
  Array a ->
  Int ->
  Int ->
  b ->
  <e> b
arrFoldUntilGo f arr i n acc =
  if i >= n then
    acc
  else match f acc (arrayGetUnsafe i arr)
    Continue acc' => arrFoldUntilGo f arr (i + 1) n acc'
    Break r => r

arrFoldGo : (b -> a -> <e> b) -> Array a -> Int -> Int -> b -> <e> b
arrFoldGo f arr i n acc =
  if i >= n then
    acc
  else
    arrFoldGo f arr (i + 1) n (f acc (arrayGetUnsafe i arr))

arrFoldRightGo : (a -> b -> <e> b) -> Array a -> Int -> b -> <e> b
arrFoldRightGo f arr i acc =
  if i < 0 then
    acc
  else
    arrFoldRightGo f arr (i - 1) (f (arrayGetUnsafe i arr) acc)

export impl Mappable Array where
  map f arr = arrayMakeWith (arrayLength arr) (i => f (arrayGetUnsafe i arr))

export impl Foldable Array where
  fold f z arr = arrFoldGo f arr 0 (arrayLength arr) z
  foldUntil f z arr = arrFoldUntilGo f arr 0 (arrayLength arr) z
  foldRight f z arr = arrFoldRightGo f arr (arrayLength arr - 1) z
  toList arr = arrToListGo arr (arrayLength arr - 1) []
  isEmpty arr = arrayLength arr == 0
  length arr = arrayLength arr

export impl Semigroup (Array a) where
  append a b =
    let la = arrayLength a
    let lb = arrayLength b
    if la == 0 then
      arrayCopy b
    else if lb == 0 then
      arrayCopy a
    else
      let out = arrayMake (la + lb) (arrayGetUnsafe 0 a)
      arrayBlit a 0 out 0 la
      arrayBlit b 0 out la lb
      out

{- | The empty array.

   > length (empty : Array Int)
   0 -}
export impl Monoid (Array a) where
  empty = [||]

-- | Lifts `append` over `Some`; `None` is the identity on either side.
export impl Semigroup (Option a) requires Semigroup a where
  append None y = y
  append x None = x
  append (Some x) (Some y) = Some (append x y)

export impl Monoid (Option a) requires Semigroup a where
  empty = None

export impl Debug (Option a) requires Debug a where
  debug None = "None"
  debug (Some x) = "Some " ++ derivedDebugWrap (debug x)

export impl Debug (Result e a) requires Debug e, Debug a where
  debug (Ok x) = "Ok " ++ derivedDebugWrap (debug x)
  debug (Err e) = "Err " ++ derivedDebugWrap (debug e)

-- Tuple rendering (arities 2–5): `(a, b)`, matching the interpreter's
-- value printer.
export impl Debug (a, b) requires Debug a, Debug b where
  debug (a, b) = "(\{debug a}, \{debug b})"

export impl Debug (a, b, c) requires Debug a, Debug b, Debug c where
  debug (a, b, c) = "(\{debug a}, \{debug b}, \{debug c})"

export impl Debug (a, b, c, d) requires Debug a, Debug b, Debug c, Debug d where
  debug (a, b, c, d) = "(\{debug a}, \{debug b}, \{debug c}, \{debug d})"

export impl Debug (a, b, c, d, e) requires Debug a, Debug b, Debug c, Debug d, Debug e where
  debug (a, b, c, d, e) =
    "(\{debug a}, \{debug b}, \{debug c}, \{debug d}, \{debug e})"

{- | Types with a user-facing text rendering.

   `display` is what string interpolation calls: `"\{e}"` is `display e`.
   It differs from `debug` in one way: strings and characters are spliced in
   as they are, not quoted. For every other type it matches `debug`, and
   nested strings stay unquoted. `deriving (Display)` works like
   `deriving (Debug)`. -}
export interface Display a where
  display : a -> String

export impl Display Int where
  display n = intToString n

export impl Display Float where
  display x = floatToString x

export impl Display Bool where
  display True = "True"
  display False = "False"

export impl Display Unit where
  display _ = "()"

export impl Display Ordering where
  display Lt = "Lt"
  display Eq = "Eq"
  display Gt = "Gt"

export impl Display String where
  display s = s

export impl Display Char where
  display c = charToStr c

displayListItems : Display a => List a -> List String
displayListItems xs = listItemsChunked display xs

export impl Display (List a) requires Display a where
  display xs = "[\{stringConcat (displayListItems xs)}]"

-- Display counterpart of `debugArrayItems`: renders via `display` (unquoted).
displayArrayItems : Display a =>
  Array a ->
  Int ->
  Int ->
  List String ->
  List String
displayArrayItems arr lo j acc
  | j < lo = acc
  | otherwise =
    let piece = display (arrayGetUnsafe j arr)
    displayArrayItems arr lo (j - 1) (match acc
      [] => [piece]
      _ => piece :: ", " :: acc)

{- | Arrays render in their literal syntax, `[|1, 2, 3|]`, with the elements
   unquoted.

   > display [|1, 2, 3|]
   "[|1, 2, 3|]" -}
export impl Display (Array a) requires Display a where
  display arr =
    "[|\{stringConcat (displayArrayItems arr 0 (arrayLength arr - 1) [])}|]"

export impl Display (Option a) requires Display a where
  display None = "None"
  display (Some x) = "Some " ++ derivedDisplayWrap (display x)

export impl Display (Result e a) requires Display e, Display a where
  display (Ok x) = "Ok " ++ derivedDisplayWrap (display x)
  display (Err e) = "Err " ++ derivedDisplayWrap (display e)

export impl Display (a, b) requires Display a, Display b where
  display (a, b) = "(\{a}, \{b})"

export impl Display (a, b, c) requires Display a, Display b, Display c where
  display (a, b, c) = "(\{a}, \{b}, \{c})"

export impl Display (a, b, c, d) requires Display a, Display b, Display c, Display d where
  display (a, b, c, d) = "(\{a}, \{b}, \{c}, \{d})"

export impl Display (a, b, c, d, e) requires Display a, Display b, Display c, Display d, Display e where
  display (a, b, c, d, e) = "(\{a}, \{b}, \{c}, \{d}, \{e})"

{- Derived `deriving (Debug, Display)` field rendering (`desugar.mdk`'s
   `showFieldPart`) must parenthesize a nested constructor-application field
   so the structure stays re-parseable — `Branch (Branch (Leaf 1) (Leaf 2))
   (Leaf 3)`, not the ambiguous `Branch Branch Leaf 1 Leaf 2 Leaf 3`.  Whether
   a field needs parens is a runtime property of ITS rendering (the field's
   own type may dispatch to any impl, derived or hand-written), not a static
   property of the derived type — so the decision is made by inspecting the
   rendered string itself, after the nested `debug`/`display` call returns,
   rather than threading a `showsPrec`-style precedence argument through the
   whole `Debug`/`Display` interface (that would ripple into every hand-written
   impl in the tree for a single desugar-local concern).

   A rendering is atomic (no parens needed) iff it is a single token:
     - empty,
     - a quoted `String`/`Char` literal (`debugStringLit`/`debugCharLit`
       always emit one whole self-delimited quoted token, so a leading quote
       is sufficient — no need to scan inside it), or
     - has no SPACE at bracket-depth 0 (so `[1, 2, 3]`, `(1, 2)`, and
       `[|1, 2, 3|]` — self-delimited by their own brackets — are already
       unambiguous and need no extra parens; a record-syntax rendering like
       `Circle { radius = 1.0 }` is NOT bracket-led — it starts with the
       bare constructor name — so it correctly falls through to needing
       parens when nested, same as a positional constructor application).
   A bare negative-number literal (`-1`) is treated as needing parens too:
   although `f -1` happens to parse as `f (-1)` in Medaka's own grammar (a
   deliberate tight-minus rule), a reader can't be expected to know that, and
   `Leaf (-1)` is unambiguous on sight — matching the classic `showsPrec`
   convention of parenthesizing negative numeric literals in argument
   position. -}

{- | Parenthesizes a rendered field unless it is a single token. Exported for
   the code the compiler generates for `deriving (Display)`. -}
export
derivedDisplayWrap : String -> String
-- Callers: the `Display` impls for `Option` and `Result` above, and the
-- generated `deriving (Display)` code (desugar.mdk's `showFieldPart`). Every
-- wasm program that keeps those impls ships this cluster, so it is written with
-- `if` rather than guards (a guard chain emits a non-exhaustive-match trap body
-- per function) and scans one `stringToChars` array. This scan is quote-blind: a
-- bracket or quote character in the rendering counts as itself, which is right
-- for `Display` (strings print raw); `Debug` uses `derivedDebugWrap` below.
derivedDisplayWrap s =
  if derivedArgNeedsParens (-1) s then "(" ++ s ++ ")" else s

{- | Parenthesizes a rendered `Debug` field unless it is a single token, skipping
   string and char literals when it looks for the first top-level space.
   Exported for the code the compiler generates for `deriving (Debug)`. -}
export
derivedDebugWrap : String -> String
-- Callers: the `Debug` impls for `Option` and `Result` above, and the
-- generated `deriving (Debug)` code (desugar.mdk's `wrappedFieldCall`). A
-- quote opens a string or char literal at the start of the text and after one
-- of ` ([{|,:`: the derived and container renderers print a literal only
-- there, and `json`'s compact rendering prints one right after each `:` and
-- `,`. The scan skips such a literal and counts any other quote as itself; a
-- scan that ends inside a literal answers as the quote-blind scan does. Two
-- residual directions follow from a user `Debug` impl printing a closed
-- literal right after an opener: a space inside the literal stops counting, so
-- the rendering's only top-level space can go unseen (left bare); a bracket
-- inside it stops counting, so a space the blind scan took for nested now
-- counts (wrapped).
derivedDebugWrap s = if derivedArgNeedsParens 0 s then "(" ++ s ++ ")" else s

-- `q0` is the scan's literal mode at the start: -1 is quote-blind, 0 skips
-- literals (see `derivedSpaceRun`).
derivedArgNeedsParens : Int -> String -> Bool
derivedArgNeedsParens q0 s =
  if stringLength s == 0 then
    False
  else
    let chars = stringToChars s
    let c = arrayGetUnsafe 0 chars
    if c == '"' || c == '\'' then
      False
    else
      c == '-' || derivedHasTopLevelSpace chars 0 (stringLength s) 0 q0

-- The scan runs one direct loop per 256-character chunk under a halving split,
-- so the interpreter's frame depth is logarithmic in the rendering's length
-- rather than one frame per character; the split returns the bracket depth and
-- the literal mode at its end so the right half resumes where the left stopped
-- (a literal may cross a chunk boundary).
derivedHasTopLevelSpace : Array Char -> Int -> Int -> Int -> Int -> Bool
derivedHasTopLevelSpace chars i n depth q =
  let (found, _, q2) = derivedSpaceSplit chars i n depth q
  if found || q2 <= 0 then
    found
  else
    let (blind, _, _) = derivedSpaceSplit chars i n depth (-1)
    blind

derivedSpaceSplit : Array Char -> Int -> Int -> Int -> Int -> (Bool, Int, Int)
derivedSpaceSplit chars i n depth q =
  if n - i <= 256 then
    derivedSpaceRun chars i n depth q
  else
    let mid = i + (n - i) / 2
    let (found, d2, q2) = derivedSpaceSplit chars i mid depth q
    if found then (True, d2, q2) else derivedSpaceSplit chars mid n d2 q2

-- Literal mode `q`: -1 blind, 0 outside a literal, 1 inside `"…"`, 2 after a
-- backslash inside `"…"`, 3 inside `'…'`, 4 after a backslash inside `'…'`.
-- Only `q == 0` opens a literal; a blind scan never leaves -1.
-- The mode is an `Int`: a six-constructor `data` for it measured +63 funcs and
-- +46 KB over the wasm modules corpus.
derivedSpaceRun : Array Char -> Int -> Int -> Int -> Int -> (Bool, Int, Int)
derivedSpaceRun chars i n depth q =
  if i >= n then
    (False, depth, q)
  else
    let c = arrayGetUnsafe i chars
    if q == 1 then
      derivedSpaceRun
        chars
        (i + 1)
        n
        depth
        (if c == '\\' then 2 else if c == '"' then 0 else 1)
    else if q == 2 then
      derivedSpaceRun chars (i + 1) n depth 1
    else if q == 3 then
      derivedSpaceRun
        chars
        (i + 1)
        n
        depth
        (if c == '\\' then 4 else if c == '\'' then 0 else 3)
    else if q == 4 then
      derivedSpaceRun chars (i + 1) n depth 3
    else if q == 0 && (c == '"' || c == '\'') && derivedOpensLit chars i then
      derivedSpaceRun chars (i + 1) n depth (if c == '"' then 1 else 3)
    else if c == ' ' && depth == 0 then
      (True, depth, q)
    else if c == '(' || c == '[' || c == '{' then
      derivedSpaceRun chars (i + 1) n (depth + 1) q
    else if c == ')' || c == ']' || c == '}' then
      derivedSpaceRun chars (i + 1) n (depth - 1) q
    else
      derivedSpaceRun chars (i + 1) n depth q

-- A quote opens a literal only at the start of the text or after a character
-- the renderers print before one; a quote after anything else (`5'`, `A'`, `+'`,
-- `k=`) is part of a name or of free text.
derivedOpensLit : Array Char -> Int -> Bool
derivedOpensLit chars i =
  if i == 0 then
    True
  else
    let p = arrayGetUnsafe (i - 1) chars
    p == ' '
      || p == '('
      || p == '['
      || p == '{'
      || p == '|'
      || p == ','
      || p == ':'

-- # Hashing

{- | Types that can be used as hash-table keys.

   Values that are equal by `Eq` must have equal hashes. Hashes need not be
   unique, and may be negative. The compound instances (`Option`, `Result`,
   `List`, `Array`, tuples) and `deriving (Hashable)` all use the same fold
   over the fields, so an array hashes the same as the list of its
   elements. -}
-- Primitive impls delegate to per-type externs (`hashInt`/`hashString`/…,
-- deterministic and byte-identical across the tree-walker and the native
-- backend).  The compound fold: seed with the constructor ordinal, then
-- `acc = acc * 33 + hash field` left-to-right over fields, computed in `U64`
-- so it wraps by definition (an `Int` fold would overflow after about 13
-- elements).  The result is the low 63 bits, which is the value a wrapping
-- 63-bit fold gives, and is not masked non-negative; hash_map/hash_set mask at
-- the point of use.
export interface Hashable a where
  hash : a -> Int

export impl Hashable Int where
  hash n = hashInt n

export impl Hashable Float where
  hash x = hashFloat x

export impl Hashable String where
  hash s = hashString s

export impl Hashable Char where
  hash c = hashChar c

export impl Hashable Bool where
  hash b = hashBool b

export impl Hashable Unit where
  hash _ = 0

-- Lt=0, Eq=1, Gt=2 — matches constructor declaration order.
export impl Hashable Ordering where
  hash Lt = 0
  hash Eq = 1
  hash Gt = 2

-- None=1 (ordinal 1, no fields); Some x seeds at 0 then folds: 0*33+hash x.
export impl Hashable (Option a) requires Hashable a where
  hash None = 1
  hash (Some x) = hash x

-- Ok seeds at 0, Err at 1.
export impl Hashable (Result e a) requires Hashable e, Hashable a where
  hash (Ok x) = hash x
  hash (Err e) = derivedHashStep 1 (hash e)

-- One step of the compound fold, `acc * 33 + h` modulo 2^64, narrowed to the
-- low 63 bits.  The derived `Hashable` impls call it too (desugar.mdk's
-- `hashFold`), so a derived and a hand-written impl of the same shape agree.
-- Narrowing between steps loses nothing: the low 63 bits of a step depend only
-- on the low 63 bits of its inputs.  The accumulator is carried as that `Int`
-- rather than a `U64`, which would be a heap cell per step; the step itself is
-- one `U64` expression, computed unboxed.

{- | One step of the hash fold, `acc * 33 + h`. Exported for the code the
   compiler generates for `deriving (Hashable)`. -}
export
derivedHashStep : Int -> Int -> Int
derivedHashStep acc h = u64TruncateToInt (u64Truncate acc * 33 + u64Truncate h)

-- Left-fold: acc starts at 0, each element: acc = acc*33 + hash x.
hashListItems : Hashable a => Int -> List a -> Int
hashListItems acc [] = acc
hashListItems acc (x :: xs) = hashListItems (derivedHashStep acc (hash x)) xs

export impl Hashable (List a) requires Hashable a where
  hash xs = hashListItems 0 xs

-- The same `acc * 33 + hash x` fold `Hashable (List a)` uses, so an array
-- and the list of the same elements hash equally.  Agrees with `Eq (Array a)`
-- by construction: equal arrays have equal elements in equal order.
export impl Hashable (Array a) requires Hashable a where
  hash arr = hashArrGo 0 arr 0 (arrayLength arr)

hashArrGo : Hashable a => Int -> Array a -> Int -> Int -> Int
hashArrGo acc arr i n =
  if i >= n then
    acc
  else
    hashArrGo (derivedHashStep acc (hash (arrayGetUnsafe i arr))) arr (i + 1) n

export impl Hashable (a, b) requires Hashable a, Hashable b where
  hash (a, b) = derivedHashStep (hash a) (hash b)

export impl Hashable (a, b, c) requires Hashable a, Hashable b, Hashable c where
  hash (a, b, c) = derivedHashStep (derivedHashStep (hash a) (hash b)) (hash c)

export impl Hashable (a, b, c, d) requires Hashable a, Hashable b, Hashable c, Hashable d where
  hash (a, b, c, d) =
    derivedHashStep
      (derivedHashStep (derivedHashStep (hash a) (hash b)) (hash c))
      (hash d)

export impl Hashable (a, b, c, d, e) requires Hashable a, Hashable b, Hashable c, Hashable d, Hashable e where
  hash (a, b, c, d, e) =
    derivedHashStep
      (derivedHashStep
        (derivedHashStep (derivedHashStep (hash a) (hash b)) (hash c))
        (hash d))
      (hash e)

-- # Output

{- | Writes a value to standard output, followed by a newline.

   The value is rendered with `display`, so strings print without quotes
   and a `map.Map` prints as `Map { 1 => 10 }`. For the `debug` rendering, use
   `io.inspect`.

   ```medaka
   main =
     println "ready"
     println [1, 2, 3]
     println "\{6 * 7} items"
   ``` -}
-- Ordinary Medaka functions over the string-only `putStr`/`putStrLn`
-- externs: the `Display` constraint has to live in Medaka, where dict-passing
-- works (an extern can't receive a dictionary).
export
println : Display a => a -> <Stdout> Unit
println x = putStrLn (display x)

-- | Writes a value to standard output with no trailing newline. See `println`.
export
print : Display a => a -> <Stdout> Unit
print x = putStr (display x)

-- # Numbers

{- | Numeric types.

   The arithmetic operators are built in for `Int` and `Float`; on any other
   type, `+`, `-`, `*`, `/`, and `%` dispatch to `add`, `sub`, `mul`, `div`,
   and `rem`. `div` truncates for `Int` and is true division for `Float`.
   `rem` keeps the dividend's sign for a nonzero result.

   > rem (-7) 3
   -1
   > rem 5.5 2.0
   1.5 -}
export interface Num a requires Eq a where
  add : a -> a -> a
  sub : a -> a -> a
  mul : a -> a -> a
  div : a -> a -> a
  negate : a -> a
  abs : a -> a
  signum : a -> a
  fromInt : Int -> a
  rem : a -> a -> a

export impl Num Int where
  add a b = a + b
  sub a b = a - b
  mul a b = a * b
  div a b = a / b
  negate a = 0 - a
  abs a = if a < 0 then 0 - a else a
  signum a = if a > 0 then 1 else if a < 0 then 0 - 1 else 0
  fromInt x = x
  rem a b = a % b

export impl Num Float where
  add a b = a + b
  sub a b = a - b
  mul a b = a * b
  div a b = a / b
  -- the builtin negation (a primitive operand is never dispatched), which flips
  -- the sign of `0.0` where `0.0 - a` would not
  negate a = -a
  abs a = if a < 0.0 then 0.0 - a else a
  signum a = if a > 0.0 then 1.0 else if a < 0.0 then 0.0 - 1.0 else 0.0
  fromInt x = intToFloat x
  rem a b = a % b

-- `U64`'s arithmetic and comparisons are builtin operators, but an operator on
-- `U64` still needs these impls in scope, and the prelude's `Hashable` fold is
-- written in `U64`.  The rest of the type's surface is the `u64` module, which
-- the prelude cannot import.
export impl Eq U64 where
  eq a b = a == b

-- Every method is defined, not only `compare`, so each one is a single builtin
-- comparison and a generic caller never falls back to an interface default.
-- `min` and `max` are the methods being defined, so they are written out.
-- lint-disable-next-line rule-if-max-min
export impl Ord U64 where
  compare a b = if a < b then Lt else if a > b then Gt else Eq
  lt a b = a < b
  gt a b = a > b
  lte a b = a <= b
  gte a b = a >= b
  min a b = if a <= b then a else b
  max a b = if a >= b then a else b

{- | Arithmetic modulo 2^64. `fromInt` panics on a negative `Int`; it is what
   a literal in a generic `Num a =>` position becomes, and `u64.tryFromInt` and
   `u64.truncate` are the non-panicking conversions. -}
export impl Num U64 where
  add a b = a + b
  sub a b = a - b
  mul a b = a * b
  div a b = a / b
  negate a = 0 - a
  abs a = a
  signum a = if a == 0 then 0 else 1
  fromInt n =
    if n < 0 then
      panic "fromInt: \{n} does not fit U64 (0..18446744073709551615)"
    else
      u64Truncate n
  rem a b = a % b

-- > (-7) % 3
-- -1
-- > 5.5 % 2.0
-- 1.5

{- | Whether `n` is divisible by two. Negative numbers included.

   > isEven 4
   True
   > isEven 7
   False -}
export
isEven : Int -> Bool
isEven n = n % 2 == 0

{- | Whether `n` is not divisible by two.

   > isOdd 3
   True -}
export
isOdd : Int -> Bool
isOdd n = n % 2 /= 0

-- > isOdd 8
-- False

{- | The sum of two integers, or `None` when it does not fit `Int`.

   `+` panics on overflow. Use `checkedAdd` where an operand comes from
   outside the program, such as a length read from a file or a request, and
   an out-of-range value should be refused rather than stop the program.

   > checkedAdd 2 3
   Some 5
   > checkedAdd intMaxBound 1
   None
   > checkedAdd intMinBound (-1)
   None -}
export
checkedAdd : Int -> Int -> Option Int
checkedAdd a b =
  if b > 0 && a > intMaxBound - b || b < 0 && a < intMinBound - b then
    None
  else
    Some (a + b)

{- | The difference of two integers, or `None` when it does not fit `Int`.
   See `checkedAdd`.

   > checkedSub 2 3
   Some (-1)
   > checkedSub intMinBound 1
   None
   > checkedSub 0 intMinBound
   None -}
export
checkedSub : Int -> Int -> Option Int
checkedSub a b =
  if b < 0 && a > intMaxBound + b || b > 0 && a < intMinBound + b then
    None
  else
    Some (a - b)

{- | The product of two integers, or `None` when it does not fit `Int`.
   See `checkedAdd`.

   > checkedMul 6 7
   Some 42
   > checkedMul intMaxBound 2
   None
   > checkedMul intMinBound (-1)
   None
   > checkedMul (-1) intMaxBound
   Some (-4611686018427387903) -}
export
checkedMul : Int -> Int -> Option Int
checkedMul a b = if mulOverflows a b then None else Some (a * b)

-- Each comparison is against a quotient that cannot itself overflow: the
-- divisor is never `-1` where the dividend is `intMinBound`.
mulOverflows : Int -> Int -> Bool
mulOverflows a b
  | a > 0 && b > 0 = a > intMaxBound / b
  | a > 0 = b < intMinBound / a
  | b > 0 = a < intMinBound / b
  | a == 0 = False
  | otherwise = b < intMaxBound / a

-- | Types with a smallest and a largest value.
export interface Bounded a where
  minBound : a
  maxBound : a

{- | The platform's 63-bit integer limits.

   > (minBound : Int) < (maxBound : Int)
   True -}
export impl Bounded Int where
  minBound = intMinBound
  maxBound = intMaxBound

{- | The Unicode scalar values, U+0000 to U+10FFFF.

   > charCode (maxBound : Char)
   1114111 -}
export impl Bounded Char where
  minBound = charMinBound
  maxBound = charMaxBound

-- > charCode (minBound : Char)
-- 0

{- | `False` is the smallest `Bool` and `True` the largest.

   > (minBound : Bool)
   False
   > (maxBound : Bool)
   True -}
export impl Bounded Bool where
  minBound = False
  maxBound = True

{- | `Lt` is the smallest `Ordering` and `Gt` the largest.

   > (minBound : Ordering)
   Lt
   > (maxBound : Ordering)
   Gt -}
export impl Bounded Ordering where
  minBound = Lt
  maxBound = Gt

-- # Mapping and sequencing

{- | Containers whose elements can be transformed in place.

   `map` must preserve the container's shape: `map identity` is the identity,
   and `map (g << f)` equals `map g << map f`. -}
export interface Mappable f where
  map : (a -> <e> b) -> f a -> <e> f b

export impl Mappable List where
  map _ [] = []
  map f (x :: xs) = f x :: map f xs

export impl Mappable Option where
  map f (Some a) = Some (f a)
  map _ None = None

export impl Mappable (Result e) where
  map f (Ok a) = Ok (f a)
  -- rebuilt (not returned as-is): `map _ e = e` would identify the method's
  -- `a`/`b`, which W3 method-scheme fidelity forbids (DICT-SEMANTICS §3)
  map _ (Err x) = Err x

{- | The container with every element replaced by `b`.

   Equivalent to `map (const b)`.

   > mapConst 9 (Some 5)
   Some 9 -}
export
mapConst : Mappable f => b -> f a -> f b
mapConst b fa = map (_ => b) fa

{- | Containers that can wrap a plain value and apply a wrapped function to a
   wrapped argument.

   `pure` wraps a value. `ap` applies a function inside one container to a
   value inside another. The instances follow the usual applicative laws. -}
export interface Applicative f requires Mappable f where
  pure : a -> f a
  ap : f (a -> b) -> f a -> f b

-- List of functions × list of arguments → cross product of applications.
-- Equivalent to `concatMap (f => map f xs) fs` but spelled out so we don't
-- depend on `concatMap` at this point in the file.
export impl Applicative List where
  pure a = [a]
  ap [] _ = []
  ap (f :: fs) xs = map f xs ++ ap fs xs

export impl Applicative Option where
  pure a = Some a
  ap None _ = None
  ap _ None = None
  ap (Some f) (Some a) = Some (f a)

export impl Applicative (Result e) where
  pure a = Ok a
  ap (Ok f) (Ok a) = Ok (f a)
  ap (Err e) _ = Err e
  ap _ (Err e) = Err e

{- | Combines two wrapped values with a two-argument function.

   For `Option` and `Result`, the result is `None` or the first `Err` when
   either input is. For lists, `f` is applied to every pair.

   > map2 (a b => a + b) (Some 3) (Some 4)
   Some 7
   > map2 (a b => a + b) [1, 2] [10, 20]
   [11, 21, 12, 22] -}
export
map2 : Applicative f => (a -> b -> c) -> f a -> f b -> f c
map2 f fa fb = ap (map f fa) fb

-- > map2 (a b => a + b) (None : Option Int) (Some 4)
-- None

{- | Combines three wrapped values with a three-argument function. See
   `map2`.

   > map3 (a b c => a + b + c) (Some 1) (Some 2) (Some 3)
   Some 6 -}
export
map3 : Applicative f => (a -> b -> c -> d) -> f a -> f b -> f c -> f d
map3 f fa fb fc = ap (ap (map f fa) fb) fc

-- > map3 (a b c => a + b + c) [1] [10, 20] [100]
-- [111, 121]

{- | Containers whose computations can be sequenced, each step seeing the
   result of the last.

   `andThen m f` runs `m`, then passes its result to `f`. It is what `do`
   notation desugars to. For `Option` and `Result`, a `None` or `Err` stops
   the sequence. -}
export interface Thenable m requires Applicative m where
  andThen : m a -> (a -> <e> m b) -> <e> m b

{- | `andThen` with its arguments swapped.

   > flatMap (n => [n, n * 10]) [1, 2]
   [1, 10, 2, 20] -}
export
flatMap : Thenable m => (a -> <e> m b) -> m a -> <e> m b
flatMap f ma = andThen ma f

{- | Removes one level of nesting: `Some (Some 1)` becomes `Some 1`.

   > flat [[1, 2], [], [3]]
   [1, 2, 3] -}
export
flat : Thenable m => m (m a) -> m a
flat x = andThen x identity

{- | Runs an action only when the condition holds.

   ```medaka
   checkName : Bool -> String -> Result String String
   checkName strict name = do
     when (strict && name == "") (Err "no name")
     Ok name
   ``` -}
export
when : Thenable m => Bool -> m Unit -> m Unit
when b m = if b then m else pure ()

-- | Runs an action only when the condition does not hold.
export
unless : Thenable m => Bool -> m Unit -> m Unit
unless b m = if b then pure () else m

-- The grade is graded-lite: one shared effect variable per signature
-- (docs/spec/EFFECTS-SEMANTICS.md §6; the two families are peers, not a
-- general and a special case, §6.6). An impl stores its callback under the
-- container's own `<e>` thunk rather than applying it
-- (`deferMap g (Done a) = Suspend (u => Done (g a))`, never `Done (g a)`):
-- applying it eagerly performs `<e>` on an arrow the signature declares pure
-- and is rejected (`T-EFFECT-INDEX-EAGER`).
{- | Containers that record an effect to perform later.

   `Mappable`, `Applicative`, and `Thenable` perform a callback's effects at
   the call. The `DeferredMappable` family instead records them in the container's
   `Effect` index: `deferMap` and `deferThen` perform nothing, and the
   recorded effects run when the container is eliminated (`async.run` for
   `async.Async`). An `Async <IO> Int` can therefore be built inside a function
   typed `<>`.

   The method names differ from `map` and `andThen` so that each block form
   picks one family: a `defer` block desugars to `deferThen` and `deferPure`
   the way a `do` block desugars to `andThen` and `pure`.

   On an `async.Async`, a `deferMap` is a step of its own, and another task may
   run before it. -}
export interface DeferredMappable (f : Effect -> Type -> Type) where
  deferMap : (a -> <e> b) -> f e a -> f e b

{- | Deferred containers with a pure injection and application.

   `deferPure` wraps a value and records no effect. `deferAp` applies a
   deferred function to a deferred argument. -}
export interface DeferredApplicative (f : Effect -> Type -> Type) requires DeferredMappable f where
  deferPure : a -> f e a
  deferAp : f e (a -> b) -> f e a -> f e b

{- | Deferred containers that can be sequenced.

   `deferThen ma f` records `f` to run on the value of `ma`. A `defer` block
   desugars to it.

   On an `async.Async`, each `deferThen` is a step of its own, and another task
   may run between `ma` and `f`. -}
export interface DeferredThenable (f : Effect -> Type -> Type) requires DeferredApplicative f where
  deferThen : f e a -> (a -> <e> f e b) -> f e b

-- | `deferThen` with arguments flipped.
export
deferFlatMap : DeferredThenable m => (a -> <e> m e b) -> m e a -> m e b
deferFlatMap f ma = deferThen ma f

-- | `when` for the deferred family: runs the action only when the condition
-- holds. `when` itself does not apply, since its type cannot describe an
-- `Effect`-indexed container.
export
deferWhen : DeferredApplicative m => Bool -> m e Unit -> m e Unit
deferWhen b m = if b then m else deferPure ()

-- | `unless` for the deferred family: the opposite of `deferWhen`.
export
deferUnless : DeferredApplicative m => Bool -> m e Unit -> m e Unit
deferUnless b m = if b then deferPure () else m

{- | A left fold whose step is an action, run in order over the list.

   > foldThen (acc x => Some (acc + x)) 0 [1, 2, 3]
   Some 6 -}
export
foldThen : Thenable m => (b -> a -> <e> m b) -> b -> List a -> <e> m b
foldThen _ z [] = pure z
foldThen f z (x :: xs) = andThen (f z x) (z2 => foldThen f z2 xs)

{- | Runs an action `n` times and collects the results in order.

   `pure []` when `n <= 0`.

   > repeatThen 3 (Some 7)
   Some [7, 7, 7] -}
export
repeatThen : Thenable m => Int -> m a -> m (List a)
repeatThen n action
  | n <= 0 = pure []
  | otherwise = andThen action (x => map (x :: _) (repeatThen (n - 1) action))

{- | Keeps the elements for which an action returns `True`, in order.

   > filterThen (x => Some (x > 1)) [1, 2, 3]
   Some [2, 3] -}
export
filterThen : Thenable m => (a -> <e> m Bool) -> List a -> <e> m (List a)
filterThen _ [] = pure []
filterThen f (x :: xs) = andThen (f x) (keep => andThen (filterThen
  f
  xs) (rest => pure (if keep then x :: rest else rest)))

-- The doctest also pins the fn-first argument order: a reorder is silent
-- wherever both arguments still typecheck, but a lambda is not a `List`.
{- | Runs an action for each element in order, discarding the results.

   > forEach (x => Some ()) [1, 2, 3]
   Some () -}
export
forEach : Thenable m => (a -> <e> m Unit) -> List a -> <e> m Unit
forEach _ [] = pure ()
forEach f (x :: xs) = andThen (f x) (_ => forEach f xs)

{- | Calls a function on each element in order, for its effect.

   > each (x => ()) [1, 2, 3]
   ()
   > each (x => ()) [|1, 2, 3|]
   () -}
export
each : Foldable t => (a -> <e> Unit) -> t a -> <e> Unit
each f t = fold (_ x => f x) () t

{- | Runs each action in the list in order, discarding the results.

   > runEach [Some 1, Some 2]
   Some () -}
export
runEach : Thenable m => List (m a) -> m Unit
runEach [] = pure ()
runEach (x :: xs) = andThen x (_ => runEach xs)

export impl Thenable List where
  andThen [] _ = []
  andThen xs f = revOnto (collect xs []) []
    where
      -- Every recursive call is a tail call, so no engine grows its stack with
      -- the input or inner-list length; `f` runs once per element, left to
      -- right, building the result reversed. (core has no `reverse`; that
      -- lives in `list.mdk`.)
      collect [] acc = acc
      collect (x :: rest) acc = collect rest (revOnto (f x) acc)
      revOnto [] acc = acc
      revOnto (y :: ys) acc = revOnto ys (y :: acc)

export impl Thenable Option where
  andThen None _ = None
  andThen (Some a) f = f a

export impl Thenable (Result e) where
  andThen (Err e) _ = Err e
  andThen (Ok a) f = f a

{- | Containers with a notion of failure and a fallback.

   `noMatch` is the failing value: `None`, or the empty list. `orElse a b`
   is `a` unless `a` failed, in which case it is `b`. For lists, `orElse` is
   concatenation. `noMatch` is the identity for `orElse`, and `orElse` is
   associative.

   `orElseWith a k` is `orElse a (k ())`, except that for `Option` the
   fallback `k` runs only when `a` failed.

   > orElse None (Some 2)
   Some 2
   > orElse [1, 2] [3]
   [1, 2, 3]
   > orElseWith None (u => Some 2)
   Some 2
   > orElseWith [1, 2] (u => [3])
   [1, 2, 3] -}
export interface Alternative f requires Applicative f where
  noMatch : f a
  orElse : f a -> f a -> f a
  orElseWith : f a -> (Unit -> <e> f a) -> <e> f a

export impl Alternative List where
  noMatch = []
  orElse xs ys = xs ++ ys
  orElseWith xs k = xs ++ k ()

export impl Alternative Option where
  noMatch = None
  orElse (Some x) _ = Some x
  orElse None b = b
  orElseWith (Some x) _ = Some x
  orElseWith None k = k ()

-- > isSome (orElse (Some 1) (Some 2))
-- True
-- > isSome (orElse None (None : Option Int))
-- False
-- > isEmpty (orElse ([] : List Int) [1])
-- False

{- | Succeeds when the condition holds and fails otherwise.

   `guard True` is `pure ()`; `guard False` is `noMatch`. Use it to stop an
   `Alternative` computation on a condition.

   > (guard True : Option Unit)
   Some ()
   > (guard False : Option Unit)
   None -}
export
guard : Alternative f => Bool -> f Unit
guard True = pure ()
guard False = noMatch

{- | Two-parameter types whose parameters can be mapped independently.

   `bimap f g` applies `f` to the first parameter and `g` to the second.
   `mapFirst` and `mapSecond` map one side and default to `bimap` with
   `identity` on the other. For `Result`, the first side is `Err` and the
   second is `Ok`.

   > bimap (n => n + 1) (n => n * 2) (Ok 5 : Result Int Int)
   Ok 10
   > bimap (n => n + 1) (n => n * 2) (Err 5 : Result Int Int)
   Err 6 -}
export interface Bimappable p where
  bimap : (a -> <e> c) -> (b -> <e> d) -> p a b -> <e> p c d
  mapFirst : (a -> <e> c) -> p a b -> <e> p c b
  mapFirst f = bimap f identity
  mapSecond : (b -> <e> d) -> p a b -> <e> p a d
  mapSecond g = bimap identity g

export impl Bimappable Result where
  bimap f _ (Err e) = Err (f e)
  bimap _ g (Ok a) = Ok (g a)

{- | Pairs map each field independently.

   > bimap (x => x + 1) (y => y * 2) (3, 4)
   (4, 8)
   > mapFirst (x => x + 1) (3, 4)
   (4, 4) -}
export impl Bimappable (,) where
  bimap f g (x, y) = (f x, g y)

-- > mapSecond (y => y * 2) (3, 4)
-- (3, 8)

-- # Containers

{- | The step result of `foldUntil`: `Continue` carries the accumulator
   onward, `Break` ends the fold with its payload as the final result.

   > foldUntil (acc x => if x > 2 then Break acc else Continue (acc + x)) 0 [1, 2, 3, 4]
   3 -}
-- `Result` would read as failure: `Break` is a successful early exit, not an error.
-- No `Display`: each `Display` impl adds about 4 KB to every wasm module
-- (`test/wasm/diff_wasm_emitted_size.sh`), and `debug` already renders it.
-- lint-disable-next-line rule-clone-type
public export data ControlFlow b =
  | Continue b
  | Break b
  deriving (Eq, Ord, Debug, Hashable)

{- | Containers whose elements can be reduced to a single value.

   `fold` is a strict left fold. `foldRight` is the right fold, which
   preserves element order in the result and is the one to use when the
   step builds a structure. An instance defines `fold`, `foldRight`, and
   `toList`; `foldMap`, `foldUntil`, `length`, and `isEmpty` have defaults,
   which an instance may override where a faster version exists.

   `foldUntil` is a left fold that can stop early: the step returns
   `Continue acc` to go on or `Break result` to finish with `result`,
   leaving the remaining elements unvisited.

   > fold (acc x => acc + x) 0 [1, 2, 3]
   6
   > length (Some 5)
   1
   > foldUntil (acc x => if x > 2 then Break x else Continue acc) 0 [1, 2, 3, 4]
   3 -}
export interface Foldable t where
  fold : (b -> a -> <e> b) -> b -> t a -> <e> b
  foldRight : (a -> b -> <e> b) -> b -> t a -> <e> b
  foldMap : Monoid m => (a -> <e> m) -> t a -> <e> m
  foldUntil : (b -> a -> <e> ControlFlow b) -> b -> t a -> <e> b
  toList : t a -> List a
  isEmpty : t a -> Bool
  length : t a -> Int
  -- `fold` conses newest-first, so `listFoldMapGo` reverses while appending; the
  -- result equals the left fold only when `append` is associative (Monoid laws).
  -- An unlawful Monoid sees the appends nested to the right.
  foldMap f t = listFoldMapGo empty (fold (acc x => f x :: acc) [] t)
  foldUntil f z t = foldUntilList f z (toList t)
  length t = fold (acc _ => acc + 1) 0 t
  isEmpty t = match toList t
    [] => True
    _ => False

-- > isEmpty (None : Option Int)
-- True

{- | Containers whose elements can be dropped.

   `filterMap` keeps the `Some` results of applying a function to each
   element. `filter` keeps the elements satisfying a predicate, and defaults
   to a definition in terms of `filterMap`. Not every `Mappable` container
   is `Filterable`: a fixed-shape container cannot shrink. -}
export interface Filterable f requires Mappable f where
  filterMap : (a -> <e> Option b) -> f a -> <e> f b
  filter : (a -> <e> Bool) -> f a -> <e> f a
  filter p = filterMap (x => if p x then Some x else None)

{- | Containers that can be built from a list of entries.

   The container literals desugar to `fromEntries`: `Map { k => v }` is
   `fromEntries [(k, v)]` and `Set { x }` is `fromEntries [x]`, with the
   result type pinned to the named container. `c` is the container and `e`
   its entry type: `(k, v)` for a map, the element for a set. Each container
   module defines its own instance. -}
export interface FromEntries c e where
  fromEntries : List e -> c

{- | Containers that can be read at a key.

   `index c k` is the value at `k`; the `c[k]` syntax dispatches here. An
   instance panics with an index error when `k` is out of range or absent. -}
export interface Index c k v where
  index : c -> k -> v

{- | Containers that can be written at a key.

   `setIndex c k v` writes `v` at `k` and returns the container, mutated in
   place where the container is mutable. -}
export interface IndexMut c k v requires Index c k v where
  setIndex : c -> k -> v -> c

{- | `arr[i]` reads the element at `i` in `O(1)`.

   Panics with an index error when `i` is out of range; `array.get` is the
   `Option`-returning form. -}
export impl Index (Array a) Int a where
  index arr i = arrayIndexAt 0 arr i

-- The `Index` impls' bodies, with the packed source site of the read their
-- out-of-range error reports (0 for none).  A native build calls one straight
-- from a located `xs[i]` with that site (`core_ir_lower.siteTrapCalls`); the
-- impls pass 0.
arrayIndexAt : Int -> Array a -> Int -> a
arrayIndexAt site arr i =
  if i < 0 || i >= arrayLength arr then
    indexErrorAtSite site i
  else
    arrayGetUnsafe i arr

{- | Writes the element at `i` in place, in `O(1)`.

   Panics with an index error when `i` is out of range. -}
export impl IndexMut (Array a) Int a where
  setIndex arr i v =
    if i < 0 || i >= arrayLength arr then
      indexErrorAt i
    else
      arraySetUnsafe i v arr
      arr

{- | `xs[i]` walks the list to position `i`, so it costs `O(i)`.

   Panics with an index error when `i` is out of range; `list.get` is the
   `Option`-returning form. Lists are immutable, so there is no `IndexMut`
   instance. -}
export impl Index (List a) Int a where
  index xs i = listIndexAt 0 xs i

listIndexAt : Int -> List a -> Int -> a
listIndexAt site xs i =
  if i < 0 then indexErrorAtSite site i else indexGo site xs i i

-- Threads the caller's ORIGINAL index alongside the one being decremented down
-- to the base case, so the out-of-bounds message can name the index the caller
-- passed rather than the leftover 0 from the recursion.
indexGo : Int -> List a -> Int -> Int -> a
indexGo site [] i0 _ = indexErrorAtSite site i0
indexGo site (h :: t) i0 i = if i <= 0 then h else indexGo site t i0 (i - 1)

{- | The character at a codepoint position: `s[i]`.

   Panics with an index error when the position is out of range. Positions
   count codepoints, matching `string.toChars`. -}
export impl Index String Int Char where
  index s i = stringIndexAt 0 s i

stringIndexAt : Int -> String -> Int -> Char
stringIndexAt site s i =
  if i < 0 || i >= stringLength s then
    indexErrorAtSite site i
  else
    arrayGetUnsafe 0 (stringToChars (stringSlice i (i + 1) s))

{- | Containers that can be sliced by a half-open index range.

   `slice c lo hi` is the sub-container over indices `[lo, hi)`. The
   `c.[lo..hi]` and `c.[lo..=hi]` syntax dispatches here. -}
export interface Slice c where
  slice : c -> Int -> Int -> c

{- | Copies the elements over `[lo, hi)` into a new array, in `O(hi - lo)`.

   Panics with a slice error when the range runs outside the array;
   `array.sliceClamped` clamps instead.

   > slice [|10, 20, 30, 40, 50|] 1 3
   [|20, 30|] -}
export impl Slice (Array a) where
  slice arr lo hi =
    -- The emptiness test is `hi < lo`, not `hi - lo < 0`: the difference
    -- overflows once `lo` and `hi` are far enough apart. The two `Slice` impls
    -- below and `Slice Bytes` in `stdlib/bytes.mdk` carry the same test for the
    -- same reason.
    if lo < 0 || hi > arrayLength arr || hi < lo then
      sliceError lo (sliceLastIndex hi)
    else
      sliceArrayCopy arr lo hi

{- | The substring over codepoint positions `[lo, hi)`.

   Panics with a slice error when the range runs outside the string;
   `string.sliceClamped` clamps instead.

   > slice "hello" 1 4
   "ell" -}
export impl Slice String where
  slice s lo hi =
    if lo < 0 || hi > stringLength s || hi < lo then
      sliceError lo (sliceLastIndex hi)
    else
      stringSlice lo hi s

{- | The sublist over `[lo, hi)`, in `O(hi)`.

   Panics with a slice error when the range runs outside the list;
   `list.sliceClamped` clamps instead.

   > slice [10, 20, 30, 40] 1 3
   [20, 30] -}
export impl Slice (List a) where
  slice xs lo hi =
    let refused = Ref False
    let kept = sliceListWithin refused xs lo hi
    if !refused then sliceError lo (sliceLastIndex hi) else kept

-- The elements over `[lo, hi)`, which lies inside `arr`.  Apart from the bounds
-- test so that `slice` is small enough to inline: a refusal then names the
-- slice the program wrote.
sliceArrayCopy : Array a -> Int -> Int -> Array a
sliceArrayCopy arr lo hi =
  if hi == lo then
    [||]
  else
    let out = arrayMake (hi - lo) (arrayGetUnsafe lo arr)
    arrayBlit arr lo out 0 (hi - lo)
    out

-- The inclusive last index a slice error reports for the half-open end `hi`.
-- `hi - 1` has no `Int` when `hi` is `intMinBound`; that refusal reports
-- `intMinBound` itself rather than overflowing before it can refuse.  An end of
-- `intMaxBound` is also what `sliceInclusiveEnd` gives for `..=intMaxBound`, so
-- it reports itself, the bound the program wrote.
sliceLastIndex : Int -> Int
sliceLastIndex hi =
  if hi == intMinBound || hi == intMaxBound then hi else hi - 1

-- The half-open end of `a.[lo..=hi]` (desugar.mdk).  `hi + 1` has no `Int` when
-- `hi` is `intMaxBound`, and no container reaches that index, so the end stays
-- `intMaxBound` and the slice refuses as out of range.

{- | The exclusive end of an inclusive slice `a.[lo..=hi]`. Exported for the
   code the compiler generates for that slice. -}
export
sliceInclusiveEnd : Int -> Int
sliceInclusiveEnd hi = if hi == intMaxBound then hi else hi + 1

-- The elements of `xs` over `[lo, hi)`, or `refused` set when those are no
-- bounds of a slice of `xs`.  `slice` raises the error itself, since a call
-- inlines `slice` and the error then names the slice the program wrote, which
-- one raised inside the recursive walk cannot.
sliceListWithin : Ref Bool -> List a -> Int -> Int -> List a
sliceListWithin refused xs lo hi
  | lo < 0 || hi < lo =
    refused := True
    []
  | otherwise = sliceListGo refused xs 0 lo hi

-- Cons-chain walk: keep heads whose running index is in `[lo, hi)`, stop at
-- `hi`.  Reaching the end of the chain while the running index is still below
-- `hi` is the `hi > length` half of `Slice (Array a)`'s guard, decided here so
-- the walk doubles as the length check.
sliceListGo : Ref Bool -> List a -> Int -> Int -> Int -> List a
sliceListGo refused [] i _ hi
  | i >= hi = []
  | otherwise =
    refused := True
    []
sliceListGo refused (x :: xs) i lo hi
  | i >= hi = []
  | i >= lo = x :: sliceListGo refused xs (i + 1) lo hi
  | otherwise = sliceListGo refused xs (i + 1) lo hi

listRevMap : (a -> <e> b) -> List a -> List b -> <e> List b
listRevMap _ [] acc = acc
listRevMap f (x :: xs) acc = listRevMap f xs (f x :: acc)

listFoldMapGo : Monoid m => m -> List m -> m
listFoldMapGo acc [] = acc
listFoldMapGo acc (y :: ys) = listFoldMapGo (append y acc) ys

foldUntilList : (b -> a -> <e> ControlFlow b) -> b -> List a -> <e> b
foldUntilList _ acc [] = acc
foldUntilList f acc (x :: xs) = match f acc x
  Continue acc' => foldUntilList f acc' xs
  Break r => r

-- `length` goes through the strict left fold; `1 + length xs` would
-- accumulate stack frames proportional to list length.
export impl Foldable List where
  fold _ acc [] = acc
  fold f acc (x :: xs) = fold f (f acc x) xs
  foldUntil = foldUntilList
  foldRight f acc xs = fold (a x => f x a) acc (listRevMap identity xs [])
  toList = identity
  isEmpty [] = True
  isEmpty _ = False
  length xs = fold (acc _ => acc + 1) 0 xs
  foldMap f xs = listFoldMapGo empty (listRevMap f xs [])

-- `Option` and `Result e` each fold as a 0-or-1-element container.
export impl Foldable Option where
  fold _ acc None = acc
  fold f acc (Some x) = f acc x
  foldRight _ acc None = acc
  foldRight f acc (Some x) = f x acc
  toList None = []
  toList (Some x) = [x]

export impl Foldable (Result e) where
  fold _ acc (Err _) = acc
  fold f acc (Ok x) = f acc x
  foldRight _ acc (Err _) = acc
  foldRight f acc (Ok x) = f x acc
  toList (Err _) = []
  toList (Ok x) = [x]

{- | Containers whose elements can be visited left to right with an action,
   collecting the results inside the action's type.

   `traverse f` applies `f` to each element and gathers the results.
   `sequence` turns a container of actions into an action producing the
   container. With `Option` or `Result` as the action, the first `None` or
   `Err` is the result.

   > traverse (x => if x > 0 then Some x else None) [1, 2, 3]
   Some [1, 2, 3]
   > sequence [Ok 1, Err 99, Ok 3]
   Err 99 -}
export interface Traversable t requires Mappable t, Foldable t where
  traverse : Thenable m => (a -> <e> m b) -> t a -> <e> m (t b)
  sequence : Thenable m => t (m a) -> m (t a)
  sequence ta = traverse identity ta
-- `sequence` is an interface default: every instance that does not write it
-- runs this one body with its own dictionary as the receiver, so each
-- List/Option/Result instance dispatches `traverse` on that receiver and
-- codegens correctly.  Written eta-expanded (`sequence ta = …`,
-- not point-free `sequence = traverse identity`): the point-free form loses the
-- `m` dictionary and mis-dispatches the inner `pure` to the `t` instance.

-- > traverse (x => if x > 0 then Some x else None) [1, -2, 3]
-- None
-- > traverse (x => if x > 0 then Some (x + 1) else None) (Some 5)
-- Some (Some 6)
-- > traverse (x => if x > 0 then Ok x else Err x) [1, 2, 3]
-- Ok [1, 2, 3]
-- > traverse (x => if x > 0 then Ok x else Err x) [1, -2, 3]
-- Err (-2)
-- > sequence [Some 1, Some 2, Some 3]
-- Some [1, 2, 3]
-- > sequence [Some 1, None, Some 3]
-- None
-- > sequence ([Ok 1, Ok 2, Ok 3] : List (Result String Int))
-- Ok [1, 2, 3]

-- Each `traverse` impl is a single clause, not separate per-constructor
-- clauses: the multi-clause form of a generic `Thenable m =>` method whose
-- body has a return-position `pure` loops in eval (dict-passing × multi-clause
-- desugar).  Do not split them back out.  `Option` and `Result` use an inner
-- `match`; `List` is a left fold through `foldThen` collecting the results
-- reversed, because a recursion nesting `andThen` once per element overflows
-- wasm's stack.
export impl Traversable List where
  traverse f xs =
    map
      (ys => listRevMap identity ys [])
      (foldThen (acc x => map (:: acc) (f x)) [] xs)

-- Single clause with an inner `match`, for the reason above.
-- lint-disable-next-line rule-match-on-param
export impl Traversable Option where
  traverse f opt = match opt
    None => pure None
    Some x => map Some (f x)

-- Single clause with an inner `match`, for the reason above.
-- lint-disable-next-line rule-match-on-param
export impl Traversable (Result e) where
  traverse f res = match res
    Err e => pure (Err e)
    Ok x => map Ok (f x)

-- | Runs the action on each element in index order; the first failure is the
-- result.
export impl Traversable Array where
  -- Single clause, as for `Traversable List` above.
  traverse f arr = map arrayFromList (traverse f (toList arr))

-- # Folding

-- `any`, `all`, `elem` and `find` stop at the deciding element via `foldUntil`;
-- a miss is a shared constant, so it allocates nothing.  The default `foldUntil`
-- conses the whole `toList` first, so a container that is not a list overrides
-- it.  Each scan names its container, a parameter the compiler cannot add: it
-- lowers this module without the impls of the programs that import it, and one
-- that takes fewer parameters does work before its last argument.
anyMiss : ControlFlow Bool
anyMiss = Continue False

allMiss : ControlFlow Bool
allMiss = Continue True

findMiss : ControlFlow (Option a)
findMiss = Continue None

{- | Whether at least one element satisfies `f`.

   > any (x => x > 2) [1, 2, 3]
   True -}
export
any : Foldable t => (a -> <e> Bool) -> t a -> <e> Bool
any f xs = foldUntil (_ x => if f x then Break True else anyMiss) False xs

-- > any (x => x > 10) [1, 2, 3]
-- False

{- | Whether every element satisfies `f`.

   `True` on an empty container.

   > all (x => x > 0) [1, 2, 3]
   True
   > all (x => x > 0) []
   True -}
export
all : Foldable t => (a -> <e> Bool) -> t a -> <e> Bool
all f xs = foldUntil (_ x => if f x then allMiss else Break False) True xs

{- | The first element satisfying `f`, or `None`.

   > find (x => x > 1) [1, 2, 3]
   Some 2 -}
export
find : Foldable t => (a -> <e> Bool) -> t a -> <e> Option a
find f xs = foldUntil (_ x => if f x then Break (Some x) else findMiss) None xs

{- | The number of elements satisfying `f`.

   > count isEven [1, 2, 3, 4]
   2 -}
export
count : Foldable t => (a -> <e> Bool) -> t a -> <e> Int
count f xs = fold g 0 xs
  where
    g acc x
      | f x = acc + 1
      | otherwise = acc

{- | The sum of the elements. `0` for an empty container.

   > sum [1, 2, 3]
   6 -}
export
sum : (Foldable t, Num a) => t a -> a
sum xs = fold (+) (fromInt 0) xs

{- | The product of the elements. `1` for an empty container.

   > product [2, 3, 4]
   24 -}
export
product : (Foldable t, Num a) => t a -> a
product xs = fold (*) (fromInt 1) xs

{- | Whether the value occurs in the container.

   > elem 2 [1, 2, 3]
   True -}
export
elem : (Foldable t, Eq a) => a -> t a -> Bool
elem a xs = foldUntil (_ x => if x == a then Break True else anyMiss) False xs

{- | Whether the value does not occur in the container.

   > filter (w => notElem w ["a", "the"]) ["the", "red", "fox"]
   ["red", "fox"] -}
export
notElem : (Foldable t, Eq a) => a -> t a -> Bool
notElem a xs = not (elem a xs)

{- | The largest element, or `None` when the container is empty.

   > maximum [3, 1, 2]
   Some 3 -}
export
maximum : (Foldable t, Ord a) => t a -> Option a
maximum xs = fold step None xs
  where
    step None x = Some x
    step (Some m) x = Some (max m x)

-- > maximum ([] : List Int)
-- None

{- | The smallest element, or `None` when the container is empty.

   > minimum [3, 1, 2]
   Some 1 -}
export
minimum : (Foldable t, Ord a) => t a -> Option a
minimum xs = fold step None xs
  where
    step None x = Some x
    step (Some m) x = Some (min m x)

-- Lives in `core` (rather than `list.mdk`) so the `filter` name is in scope
-- for the rest of the stdlib; `list.mdk` re-exports it.
{- | `filter` and `filterMap` on lists.

   > filter (x => x > 2) [1, 2, 3, 4]
   [3, 4] -}
export impl Filterable List where
  filterMap _ [] = []
  filterMap f (x :: xs) = match f x
    Some y => y :: filterMap f xs
    None => filterMap f xs
  filter _ [] = []
  filter p (x :: xs) = if p x then x :: filter p xs else filter p xs

-- # Booleans

{- | `True`, for the final guard of a guard chain.

   ```medaka
   size : Int -> String
   size n
     | n < 10 = "small"
     | n < 100 = "medium"
     | otherwise = "large"
   ``` -}
export
otherwise : Bool
otherwise = True

-- | Logical negation.
export
not : Bool -> Bool
not True = False
not False = True

{- | Logical and, with both arguments evaluated.

   The `&&` operator evaluates its right operand only when the left is
   `True`. -}
export
and : Bool -> Bool -> Bool
and True True = True
and _ _ = False

{- | Logical or, with both arguments evaluated.

   The `||` operator evaluates its right operand only when the left is
   `False`. -}
export
or : Bool -> Bool -> Bool
or False False = False
or _ _ = True

-- | Exclusive or.
export
xor : Bool -> Bool -> Bool
xor a b = if a then not b else b

-- # Options

-- | Whether the value is `Some`.
export
isSome : Option a -> Bool
isSome (Some _) = True
isSome None = False

-- | Whether the value is `None`.
export
isNone : Option a -> Bool
isNone None = True
isNone (Some _) = False

{- | The value inside a `Some`, or the default for `None`.

   > optionOr 0 (Some 42)
   42
   > optionOr 0 None
   0 -}
export
optionOr : a -> Option a -> a
optionOr _ (Some a) = a
optionOr d None = d

{- | The value inside a `Some`, or the result of calling `k ()` for `None`.

   The fallback runs only when there is no value, so it can be expensive or
   effectful.

   > optionOrElse (u => 0) (Some 42)
   42
   > optionOrElse (u => 0) None
   0 -}
export
optionOrElse : (Unit -> <e> a) -> Option a -> <e> a
optionOrElse _ (Some a) = a
optionOrElse k None = k ()

{- | The value inside a `Some`, or a panic with `context` as its message
   for `None`.

   For an invariant the caller knows holds, where `context` says why. There
   is no form without `context`. `optionOr` recovers with a default instead.

   > optionOrPanic "the table is installed before any read" (Some 42)
   42 -}
export
optionOrPanic : String -> Option a -> a
optionOrPanic _ (Some a) = a
optionOrPanic context None = panic context

{- | Applies `f` to the value inside a `Some`, or returns the default for
   `None`.

   > option 0 (x => x + 1) (Some 41)
   42
   > option 0 (x => x + 1) None
   0 -}
export
option : b -> (a -> <e> b) -> Option a -> <e> b
option _ f (Some x) = f x
option dflt _ None = dflt

{- | The option as a result, with `e` as the error for `None`.

   > okOr "missing" (Some 1)
   Ok 1
   > okOr "missing" (None : Option Int)
   Err "missing" -}
export
okOr : e -> Option a -> Result e a
okOr _ (Some a) = Ok a
okOr e None = Err e

{- | The result as an option, discarding the error.

   > toOption (Ok 1)
   Some 1
   > toOption (Err "boom" : Result String Int)
   None -}
export
toOption : Result e a -> Option a
toOption (Ok a) = Some a
toOption (Err _) = None

-- # Results

-- | Whether the result is `Ok`.
export
isOk : Result e a -> Bool
isOk (Ok _) = True
isOk (Err _) = False

-- | Whether the result is `Err`.
export
isErr : Result e a -> Bool
isErr (Err _) = True
isErr (Ok _) = False

{- | The value inside an `Ok`, or the default for `Err`.

   > resultOr 0 (Ok 42)
   42
   > resultOr 0 (Err "boom")
   0 -}
export
resultOr : a -> Result e a -> a
resultOr _ (Ok a) = a
resultOr d (Err _) = d

{- | The value inside an `Ok`, or the result of applying `k` to the error of
   an `Err`.

   The fallback runs only for an `Err`.

   > resultOrElse stringLength (Ok 42)
   42
   > resultOrElse stringLength (Err "boom")
   4 -}
export
resultOrElse : (err -> <e> a) -> Result err a -> <e> a
resultOrElse _ (Ok a) = a
resultOrElse k (Err e) = k e

{- | The value inside an `Ok`, or a panic for `Err` whose message is
   `context`, a colon, and the error.

   For an invariant the caller knows holds, where `context` says why and the
   error says what happened. There is no form without `context`. `resultOr`
   recovers with a default instead.

   > resultOrPanic "this name and value are literals" (Ok 42 : Result String Int)
   42 -}
export
resultOrPanic : Display e => String -> Result e a -> a
resultOrPanic _ (Ok a) = a
resultOrPanic context (Err e) = panic "\{context}: \{e}"

{- | Discards a `Result`, value and error alike, and returns `()`.

   For a failure that is acceptable, where the `String` argument states at
   the call site why. There is no form without it, and no `Option` twin.

   > bestEffort "the file may already be gone" (Err "ENOENT" : Result String Int)
   () -}
export
bestEffort : String -> Result e a -> Unit
bestEffort _ _ = ()

{- | Applies `onErr` to the error of an `Err`, or `onOk` to the value of an
   `Ok`.

   > result (e => 0) (x => x + 1) (Ok 41)
   42
   > result (e => e) (x => x + 1) (Err 7)
   7 -}
export
result : (e -> <eff> c) -> (a -> <eff> c) -> Result e a -> <eff> c
result _ onOk (Ok x) = onOk x
result onErr _ (Err e) = onErr e

{- | Applies `f` to the error of an `Err`, leaving an `Ok` unchanged.

   `map` is the counterpart for the `Ok` side.

   > mapErr (e => "failed: " ++ e) (Err "boom" : Result String Int)
   Err "failed: boom" -}
export
mapErr : (e -> <x> f) -> Result e a -> <x> Result f a
mapErr f (Err e) = Err (f e)
mapErr _ (Ok a) = Ok a

-- # Functions

{- | Its argument, unchanged.

   > filterMap identity [Some 1, None, Some 3]
   [1, 3] -}
export
identity : a -> a
identity x = x

{- | The first component of a pair.

   > fst (1, 2)
   1 -}
export
fst : (a, b) -> a
fst (a, _) = a

{- | The second component of a pair.

   > snd ("a", True)
   True -}
export
snd : (a, b) -> b
snd (_, b) = b

{- | A function that ignores its argument and returns `x`.

   > map (const 0) [1, 2, 3]
   [0, 0, 0] -}
export
const : a -> b -> a
const x _ = x

{- | `f` with its two arguments swapped.

   > flip (a b => a - b) 1 10
   9 -}
export
flip : (a -> b -> <e> c) -> b -> a -> <e> c
flip f b a = f a b

{- | Applies `f` to the results of `g` on each argument.

   `on compare fst` compares pairs by their first component.

   > on compare fst (1, 9) (2, 8)
   Lt -}
export
on : (b -> b -> <e> c) -> (a -> b) -> a -> a -> <e> c
on f g x y = f (g x) (g y)

{- | A function on a pair as a function of two arguments. The inverse of
   `uncurry`.

   > curry fst 1 2
   1 -}
export
curry : ((a, b) -> <e> c) -> a -> b -> <e> c
curry f a b = f (a, b)

{- | A function of two arguments as a function on a pair. The inverse of
   `curry`.

   > uncurry (a b => a + b) (3, 4)
   7 -}
export
uncurry : (a -> b -> <e> c) -> (a, b) -> <e> c
uncurry f (a, b) = f a b

{- | The container with its contents replaced by `()`.

   Use it to run a computation for its effect or structure alone.

   > discard (Some 5)
   Some () -}
export
discard : Mappable f => f a -> f Unit
discard fa = map (_ => ()) fa

{- | Right-to-left composition: `compose g f` applies `f`, then `g`. The
   `<<` operator.

   > compose (+ 1) (* 2) 5
   11 -}
export
compose : (b -> <e> c) -> (a -> <e> b) -> a -> <e> c
compose g f a = g (f a)

{- | Left-to-right composition: `pipe f g` applies `f`, then `g`. The `>>`
   operator.

   > pipe (+ 1) (* 2) 5
   12 -}
export
pipe : (a -> <e> b) -> (b -> <e> c) -> a -> <e> c
pipe f g a = g (f a)

-- | Function application as a function: `apply f x` is `f x`.
export
apply : (a -> <e> b) -> a -> <e> b
apply f a = f a

-- # Property testing

{- | Types that can generate random values for property tests.

   `arbitrary` draws a value in the `<Rand>` effect. `shrink` lists smaller
   candidates, tried in order when shrinking a failing example; it defaults
   to none.

   `medaka test` draws each `prop` parameter from its declared type. A type
   you define is drawn through its `Arbitrary` instance when one is in
   scope, and built from its constructors otherwise, whether it is the
   parameter's own type or a field of another. An instance is matched
   against the parameter's whole type, and a property is rejected when the
   instance it needs has a `requires` clause that does not hold. `Int`,
   `Bool`, `Float`, `Char`, `String`, `Unit`, `List`, `Array`, `Option`,
   `Result`, and tuples are generated by the test runner itself. Their
   instances are there for a generator that calls `arbitrary` on them.

   A failing example is shrunk with its instance's `shrink` when it was
   drawn through one, and by the test runner otherwise. An instance's draws
   come from the property's seed and leave the program's own draws alone. -}
export interface Arbitrary a where
  arbitrary : Unit -> <Rand> a
  shrink : a -> List a
  shrink _ = []

-- | Draws from `-1000` to `1000`. Shrinks towards `0`.
export impl Arbitrary Int where
  arbitrary () = randomInt (-1000) 1000
  shrink 0 = []
  shrink n = [0, n / 2]

export impl Arbitrary Bool where
  arbitrary () = randomBool ()

export impl Arbitrary Float where
  arbitrary () = randomFloat ()

export impl Arbitrary Char where
  arbitrary () = randomChar ()

-- | A random string of up to ten printable ASCII characters.
export
arbitraryString : Unit -> <Rand> String
arbitraryString () = go (randomInt 0 10) ""
  where
    go 0 acc = acc
    -- Bound: at most ten steps, the count comes from randomInt 0 10.
    -- lint-disable-next-line rule-accumulator-append
    go n acc = go (n - 1) (acc ++ charToStr (randomChar ()))

export impl Arbitrary String where
  arbitrary () = arbitraryString ()

-- | A random list of up to `maxLen` elements, each drawn with `gen`.
export
arbitraryList : (Unit -> <Rand> a) -> Int -> <Rand> List a
arbitraryList gen maxLen = go (randomInt 0 maxLen) []
  where
    go 0 acc = acc
    go n acc = go (n - 1) (gen () :: acc)

{- | A random list of up to ten elements drawn from the element's instance. -}
-- `medaka test` draws a `prop` parameter at `List a` from its declared type
-- rather than from this instance; the instance supplies element dictionaries
-- to hand-written custom generators that call
-- `arbitrary` at `List a`.  `arbitraryList` stays as the explicit-generator
-- escape hatch for a different generator or a longer list.
export impl Arbitrary (List a) requires Arbitrary a where
  arbitrary () = arbitraryList arbitrary 10

-- | Half the draws are `None`. A `Some` shrinks to `None`.
export impl Arbitrary (Option a) requires Arbitrary a where
  arbitrary () = if randomInt 0 1 == 0 then None else Some (arbitrary ())
  shrink (Some _) = [None]
  shrink None = []

-- | Half the draws are `Err`.
export impl Arbitrary (Result e a) requires Arbitrary e, Arbitrary a where
  arbitrary () =
    if randomInt 0 1 == 0 then Err (arbitrary ()) else Ok (arbitrary ())
  shrink (Ok x) = map Ok (shrink x)
  shrink (Err e) = map Err (shrink e)

-- | Components are drawn left to right. Shrinks one component at a time,
-- leftmost first.
export impl Arbitrary (a, b) requires Arbitrary a, Arbitrary b where
  arbitrary () =
    let x1 = arbitrary ()
    let x2 = arbitrary ()
    (x1, x2)
  shrink (a, b) = map (x => (x, b)) (shrink a) ++ map (y => (a, y)) (shrink b)

export impl Arbitrary (a, b, c) requires Arbitrary a, Arbitrary b, Arbitrary c where
  arbitrary () =
    let x1 = arbitrary ()
    let x2 = arbitrary ()
    let x3 = arbitrary ()
    (x1, x2, x3)
  shrink (a, b, c) =
    map (x => (x, b, c)) (shrink a)
      ++ map (y => (a, y, c)) (shrink b)
      ++ map (z => (a, b, z)) (shrink c)

export impl Arbitrary (a, b, c, d) requires Arbitrary a, Arbitrary b, Arbitrary c, Arbitrary d where
  arbitrary () =
    let x1 = arbitrary ()
    let x2 = arbitrary ()
    let x3 = arbitrary ()
    let x4 = arbitrary ()
    (x1, x2, x3, x4)
  shrink (a, b, c, d) =
    map (x => (x, b, c, d)) (shrink a)
      ++ map (y => (a, y, c, d)) (shrink b)
      ++ map (z => (a, b, z, d)) (shrink c)
      ++ map (w => (a, b, c, w)) (shrink d)

export impl Arbitrary (a, b, c, d, e) requires Arbitrary a, Arbitrary b, Arbitrary c, Arbitrary d, Arbitrary e where
  arbitrary () =
    let x1 = arbitrary ()
    let x2 = arbitrary ()
    let x3 = arbitrary ()
    let x4 = arbitrary ()
    let x5 = arbitrary ()
    (x1, x2, x3, x4, x5)
  shrink (a, b, c, d, e) =
    map (x => (x, b, c, d, e)) (shrink a)
      ++ map (y => (a, y, c, d, e)) (shrink b)
      ++ map (z => (a, b, z, d, e)) (shrink c)
      ++ map (w => (a, b, c, w, e)) (shrink d)
      ++ map (v => (a, b, c, d, v)) (shrink e)

-- | A random array of up to ten elements drawn from the element's instance.
export impl Arbitrary (Array a) requires Arbitrary a where
  arbitrary () =
    let xs = arbitraryList arbitrary 10
    arrayFromList xs

-- # Generic representation

{- | A uniform structural view of a value, produced by `deriving (Generic)`.

   `RCon` is a constructor with its name and positional fields; `RRecord` is
   a record with its name and named fields. The other constructors are the
   primitive leaves. A function written over `Rep` works for every type
   that derives `Generic`. -}
public export data Rep =
  | RCon String (List Rep)
  | RRecord String (List RField)
  | RInt Int
  | RFloat Float
  | RString String
  | RBool Bool
  | RChar Char
  | RUnit
  deriving (Eq, Debug)

-- | A named field inside an `RRecord`.
public export data RField = RField {
  fieldName : String,
  fieldRep : Rep,
} deriving (Eq, Debug)

{- | Types with a structural representation.

   `toRep` is generated by `deriving (Generic)`. `fromRep` is not yet
   implemented and panics when called. -}
export interface Generic a where
  toRep : a -> Rep
  fromRep : Rep -> a
  fromRep _ = panic "fromRep: not implemented (Phase 1 is toRep only)"

export impl Generic Int where
  toRep n = RInt n

export impl Generic Float where
  toRep x = RFloat x

export impl Generic String where
  toRep s = RString s

export impl Generic Bool where
  toRep b = RBool b

export impl Generic Char where
  toRep c = RChar c

export impl Generic Unit where
  toRep _ = RUnit

-- ─── Properties (executed by `medaka test`) ──────────────────────────────

prop "neq is the negation of eq" (x : Int) (y : Int) = neq x y == not (eq x y)

prop "compare agrees with lt/gt/eq" (x : Int) (y : Int) = match compare x y
  Lt => lt x y && not (gt x y) && neq x y
  Gt => gt x y && not (lt x y) && neq x y
  Eq => eq x y && not (lt x y) && not (gt x y)

prop "clamp keeps values inside the interval" (x : Int) =
  let c = clamp 0 100 x
  c >= 0 && c <= 100

prop "filter . filter p == filter p" (xs : List Int) =
  eq (filter (> 0) (filter (> 0) xs)) (filter (> 0) xs)

prop "length matches a counting fold" (xs : List Int) =
  length xs == fold (acc _ => acc + 1) 0 xs

prop "any/all duality" (xs : List Int) = any (> 0) xs == not (all (<= 0) xs)

prop "optionOr d (Some x) == x" (x : Int) (d : Int) = optionOr d (Some x) == x

prop "okOr/toOption round-trip on Some" (x : Int) =
  eq (toOption (okOr "missing" (Some x))) (Some x)

prop "option dflt f (Some x) == f x" (x : Int) (d : Int) =
  option d (* 2) (Some x) == x * 2

prop "option dflt f None == dflt" (d : Int) =
  option d (* 2) (None : Option Int) == d

prop "result onErr onOk (Ok x) == onOk x" (x : Int) =
  result (e => 0) (* 2) (Ok x) == x * 2

prop "result onErr onOk (Err e) == onErr e" (e : Int) =
  result (* 2) (n => 0) (Err e : Result Int Int) == e * 2

prop "Ord (List a) is reflexive" (xs : List Int) = match compare xs xs
  Eq => True
  _ => False

prop "discard replaces the payload with Unit" (x : Int) =
  eq (discard (Some x)) (Some ())

prop "on agrees with its hand expansion" (a : Int) (b : Int) =
  on (+) (* 2) a b == a * 2 + b * 2

prop "map2 on Some matches direct application" (a : Int) (b : Int) =
  eq (map2 (+) (Some a) (Some b)) (Some (a + b))

prop "map3 on Some matches direct application" (a : Int) (b : Int) (c : Int) =
  eq (map3 (x y z => x + y + z) (Some a) (Some b) (Some c)) (Some (a + b + c))

prop "mapFirst on Result generalizes mapErr" (n : Int) =
  eq (mapFirst (+ 1) (Err n : Result Int Int)) (mapErr (+ 1) (Err n))

prop "foldThen with Some agrees with a pure fold" (xs : List Int) =
  eq (foldThen (acc x => Some (acc + x)) 0 xs) (Some (fold (+) 0 xs))

-- ─── Instance laws ───────────────────────────────────────────────────────
{- Two things constrain how these are written.

   1. `medaka test`'s property runner consults a user `Arbitrary` instance for
      a `prop` parameter's own type and for that type reached as a field of
      another, but deliberately never for `Int`/`Bool`/`Float`/`Char`/`String`
      or built-in container heads. These use the runner's structural plan.
      This keeps these instance laws independent of parameter generation.
      Since the types below have no eligible instance route in scope here
      anyway, every law calls `arbitrary` / `shrink` explicitly rather than
      relying on a `prop` parameter to draw them.
   2. Inside this module the `==` OPERATOR does not resolve to `Eq` for a
      non-primitive (`Some n == Some n` fails to check here while
      `eq (Some n) (Some n)` succeeds, and the same program compiles in any
      other module).  Every existing prop in this file already uses `eq` for
      that reason; these follow suit. -}

-- LAW: `shrink` must return strictly smaller values.  `None` is the only
-- `Option` smaller than a `Some`, and nothing is smaller than `None`.
prop "Arbitrary (Option a) shrinks Some to None and None no further" (x : Int) =
  let none : Option Int = None
  eq (shrink (Some x)) [none] && eq (shrink none) []

-- LAW: derived `Eq`/`Debug` on `Rep`/`RField` are structural and must agree —
-- the comparison has to reach through `RRecord`'s `List RField` into each
-- field's nested `Rep`, which is the whole point of a generic representation
-- being inspectable.
prop "Eq/Debug on Rep reach through RRecord into a nested field" (n : Int) (nm : String) =
  let a = RRecord "R" [RField { fieldName = nm, fieldRep = RInt n }]
  let b = RRecord "R" [RField { fieldName = nm, fieldRep = RInt n }]
  let c = RRecord "R" [RField { fieldName = nm, fieldRep = RInt (n + 1) }]
  eq a b
    && not (eq a c)
    && eq (debug a) (debug b)
    && not (eq (debug a) (debug c))

prop "Eq Rep separates the primitive leaves" (n : Int) =
  eq (RInt n) (RInt n)
    && not (eq (RInt n) RUnit)
    && not (eq (RCon "A" []) (RCon "B" []))
    && not (eq (RCon "A" [RInt n]) (RCon "A" []))

-- LAW: `Ord (Array a)` is `Ord (List a)` transported along
-- `toList`/`arrayFromList` — same lexicographic order, and consistent with
-- `Eq (Array a)` (`compare` is `Eq` exactly when the arrays are equal).
prop "Ord Array agrees with Ord List elementwise" (xs : List Int) (ys : List Int) =
  let a = arrayFromList xs
  let b = arrayFromList ys
  eq (compare a b) (compare xs ys)

prop "Ord Array is consistent with Eq Array" (xs : List Int) (ys : List Int) =
  let a = arrayFromList xs
  let b = arrayFromList ys
  eq (eq (compare a b) Eq) (eq a b)

prop "Ord Array: a proper prefix sorts before its extension" (xs : List Int) (y : Int) =
  eq (compare (arrayFromList xs) (arrayFromList (xs ++ [y]))) Lt

-- LAW: `Hashable (Array a)` agrees with `Hashable (List a)` on the same
-- elements (the peer relationship), and equal arrays hash equally (the
-- `Hashable`/`Eq` law that makes it usable as a `HashMap` key).
prop "Hashable Array agrees with Hashable List" (xs : List Int) =
  eq (hash (arrayFromList xs)) (hash xs)

prop "Hashable Array: equal arrays hash equally" (xs : List Int) =
  eq (hash (arrayFromList xs)) (hash (arrayFromList xs))

-- LAW: the compound fold never overflows, however long its input.  An `Int`
-- accumulator passes 2^62 after about 13 elements; 1,000 elements is far past
-- it, and the list, the array and a fold of `derivedHashStep` (the step the
-- tuple and derived impls use) must agree.
prop "Hashable List: a 1,000-element list hashes as its array and its step fold" (x : Int) =
  let xs = map (i => bitXor i x) [1..1000]
  eq (hash xs) (hash (arrayFromList xs))
    && eq (hash xs) (fold derivedHashStep 0 (map hash xs))

-- LAW: the Array `Mappable`/`Foldable`/`Semigroup` impls are prelude impls,
-- so this module (which imports nothing) can use them; each agrees with the
-- List meaning of the same call.
prop "Array Foldable agrees with List Foldable" (xs : List Int) =
  let arr = arrayFromList xs
  eq (length arr) (length xs)
    && eq (toList arr) xs
    && eq
      (fold (acc x => acc * 31 + x) 7 arr)
      (fold (acc x => acc * 31 + x) 7 xs)
    && eq (foldRight (::) [] arr) xs

prop "Array Mappable and Semigroup agree with List" (xs : List Int) (ys : List Int) =
  eq
    (toList (append (map (+ 1) (arrayFromList xs)) (arrayFromList ys)))
    (map (+ 1) xs ++ ys)

-- LAW: `append` agrees with list append and always returns a fresh array:
-- writing into the result leaves both inputs unchanged. The left input is
-- nonempty here; the empty-left case is the next prop.
prop "Array append agrees with List append and does not alias its inputs" (xs : List Int) (ys : List Int) =
  let a = arrayFromList (0 :: xs)
  let b = arrayFromList ys
  let r = append a b
  let snapshot = toList r
  arraySetUnsafe 0 0 r
  eq snapshot ((0 :: xs) ++ ys) && eq (toList a) (0 :: xs) && eq (toList b) ys

-- LAW: appending to an empty left array returns a fresh copy of the right one.
prop "Array append with an empty left side copies the right input" (ys : List Int) =
  let b = arrayFromList (1 :: ys)
  let r = append (arrayFromList ([] : List Int)) b
  arraySetUnsafe 0 0 r
  eq (toList b) (1 :: ys) && eq (toList r) (0 :: ys)

-- LAW: `slice` on arrays agrees with `slice` on lists over every in-range
-- window, including empty windows.
prop "Array slice agrees with List slice" (xs : List Int) (lo : Int) (hi : Int) =
  let n = length xs
  let l = if lo < 0 then 0 else min lo n
  let h = if hi < l then l else min hi n
  eq (toList (slice (arrayFromList xs) l h)) (slice xs l h)

-- LAW: `Ord (Array a)` on equal prefixes orders by length.
prop "Ord Array: equal prefixes order by length" (xs : List Int) (ys : List Int) =
  eq
    (compare (arrayFromList xs) (arrayFromList (xs ++ ys)))
    (compare (length xs) (length (xs ++ ys)))

-- # Processes

{- | A child process this program started, at the authority of the program
   it runs.

   Only the runtime produces one, through `process.start` and its siblings.
   The `process` module holds the operations on it. -}
export extern data Process (p : Authority Exec)

{- | A launch that has not finished: the claim on a child process that is
   still being started, or still being cleaned up after a failed start.

   `process.submit` answers one, and `process.checkStart` and
   `process.abortStart` settle it. -}
export extern data LaunchTicket (p : Authority Exec)

-- # File reads

{- | A read of a whole file that the runtime makes off the program's thread, at
   the authority of the path it reads. `a` is what it reads, a `String` or a
   `ByteBlock`.

   Only the runtime produces one, through the read-start primitives. -}
export extern data FileReadJob (p : Authority FileRead) a

-- # Bytecode

-- Loaded bytecode is owned by a collector-scanned native handle.
{- | A bytecode program the runtime has loaded. The compiler's own tools use
   it; nothing in the standard library produces one. -}
export extern data VmProgram

{- | A compiler-owned session whose compiled inputs can share values. -}
export extern data VmSession

{- | A value retained from one checked bytecode input. -}
export extern data VmValue
# TYPES
eq : Eq a => a -> a -> Bool
append : Semigroup a => a -> a -> a
empty : Monoid a => a
compare : Ord a => a -> a -> Ordering
lt : Ord a => a -> a -> Bool
gt : Ord a => a -> a -> Bool
lte : Ord a => a -> a -> Bool
gte : Ord a => a -> a -> Bool
min : Ord a => a -> a -> a
max : Ord a => a -> a -> a
debug : Debug a => a -> String
display : Display a => a -> String
hash : Hashable a => a -> Int
add : Num a => a -> a -> a
sub : Num a => a -> a -> a
mul : Num a => a -> a -> a
div : Num a => a -> a -> a
negate : Num a => a -> a
abs : Num a => a -> a
signum : Num a => a -> a
fromInt : Num a => Int -> a
rem : Num a => a -> a -> a
minBound : Bounded a => a
maxBound : Bounded a => a
map : Mappable c => (a -> <e> b) -> c a -> <e> c b
pure : Applicative b => a -> b a
ap : Applicative a => a (b -> c) -> a b -> a c
andThen : Thenable a => a b -> (b -> <e> a c) -> <e> a c
deferMap : DeferredMappable c => (a -> <e> b) -> c e a -> c e b
deferPure : DeferredApplicative b => a -> b e a
deferAp : DeferredApplicative a => a e (b -> c) -> a e b -> a e c
deferThen : DeferredThenable a => a e b -> (b -> <e> a e c) -> a e c
noMatch : Alternative a => a b
orElse : Alternative a => a b -> a b -> a b
orElseWith : Alternative a => a b -> (Unit -> <e> a b) -> <e> a b
bimap : Bimappable f => (a -> <e> b) -> (c -> <e> d) -> f a c -> <e> f b d
mapFirst : Bimappable c => (a -> <e> b) -> c a d -> <e> c b d
mapSecond : Bimappable c => (a -> <e> b) -> c d a -> <e> c d b
fold : Foldable c => (a -> b -> <e> a) -> a -> c b -> <e> a
foldRight : Foldable c => (a -> b -> <e> b) -> b -> c a -> <e> b
foldMap : (Foldable c, Monoid b) => (a -> <e> b) -> c a -> <e> b
foldUntil : Foldable c => (a -> b -> <e> ControlFlow a) -> a -> c b -> <e> a
toList : Foldable a => a b -> List b
isEmpty : Foldable a => a b -> Bool
length : Foldable a => a b -> Int
filterMap : Filterable c => (a -> <e> Option b) -> c a -> <e> c b
filter : Filterable b => (a -> <e> Bool) -> b a -> <e> b a
fromEntries : FromEntries b a => List a -> b
index : Index a b c => a -> b -> c
setIndex : IndexMut a b c => a -> b -> c -> a
slice : Slice a => a -> Int -> Int -> a
traverse : (Thenable b, Traversable d) => (a -> <e> b c) -> d a -> <e> b (d c)
sequence : (Thenable b, Traversable a) => a (b c) -> b (a c)
arbitrary : Arbitrary a => Unit -> <Rand> a
shrink : Arbitrary a => a -> List a
toRep : Generic a => a -> Rep
fromRep : Generic a => Rep -> a
not : Bool -> Bool
neq : Eq a => a -> a -> Bool
clamp : Ord a => a -> a -> a -> a
floatSignBit : Float -> Bool
compareBySign : Float -> Float -> Ordering
otherwise : Bool
compareNaN : Float -> Float -> Ordering
listChunkSize : Unit -> Int
listChunkOf : (a -> String) -> Int -> List a -> List String -> (List String, List a)
listRevMap : (a -> <e> b) -> List a -> List b -> <e> List b
identity : a -> a
listChunksFrom : (a -> String) -> List a -> List String
listItemsChunked : (a -> String) -> List a -> List String
debugListItems : Debug a => List a -> List String
debugArrayItems : Debug a => Array a -> Int -> Int -> List String -> List String
eqGo : Eq a => Array a -> Array a -> Int -> Int -> Bool
arrToListGo : Array a -> Int -> List a -> List a
arrFoldUntilGo : (a -> b -> <e> ControlFlow a) -> Array b -> Int -> Int -> a -> <e> a
arrFoldGo : (a -> b -> <e> a) -> Array b -> Int -> Int -> a -> <e> a
arrFoldRightGo : (a -> b -> <e> b) -> Array a -> Int -> b -> <e> b
displayListItems : Display a => List a -> List String
displayArrayItems : Display a => Array a -> Int -> Int -> List String -> List String
derivedOpensLit : Array Char -> Int -> Bool
derivedSpaceRun : Array Char -> Int -> Int -> Int -> Int -> (Bool, Int, Int)
derivedSpaceSplit : Array Char -> Int -> Int -> Int -> Int -> (Bool, Int, Int)
derivedHasTopLevelSpace : Array Char -> Int -> Int -> Int -> Int -> Bool
derivedArgNeedsParens : Int -> String -> Bool
derivedDisplayWrap : String -> String
derivedDebugWrap : String -> String
derivedHashStep : Int -> Int -> Int
hashListItems : Hashable a => Int -> List a -> Int
hashArrGo : Hashable a => Int -> Array a -> Int -> Int -> Int
println : Display a => a -> <Stdout> Unit
print : Display a => a -> <Stdout> Unit
isEven : Int -> Bool
isOdd : Int -> Bool
checkedAdd : Int -> Int -> Option Int
checkedSub : Int -> Int -> Option Int
mulOverflows : Int -> Int -> Bool
checkedMul : Int -> Int -> Option Int
mapConst : Mappable b => a -> b c -> b a
map2 : Applicative d => (a -> b -> c) -> d a -> d b -> d c
map3 : Applicative f => (a -> b -> c -> d) -> f a -> f b -> f c -> f d
flatMap : Thenable b => (a -> <e> b c) -> b a -> <e> b c
flat : Thenable a => a (a b) -> a b
when : Thenable a => Bool -> a Unit -> a Unit
unless : Thenable a => Bool -> a Unit -> a Unit
deferFlatMap : DeferredThenable b => (a -> <e> b e c) -> b e a -> b e c
deferWhen : DeferredApplicative a => Bool -> a e Unit -> a e Unit
deferUnless : DeferredApplicative a => Bool -> a e Unit -> a e Unit
foldThen : Thenable c => (a -> b -> <e> c a) -> a -> List b -> <e> c a
repeatThen : Thenable a => Int -> a b -> a (List b)
filterThen : Thenable b => (a -> <e> b Bool) -> List a -> <e> b (List a)
forEach : Thenable b => (a -> <e> b Unit) -> List a -> <e> b Unit
each : Foldable b => (a -> <e> Unit) -> b a -> <e> Unit
runEach : Thenable a => List (a b) -> a Unit
guard : Alternative a => Bool -> a Unit
arrayIndexAt : Int -> Array a -> Int -> a
indexGo : Int -> List a -> Int -> Int -> a
listIndexAt : Int -> List a -> Int -> a
stringIndexAt : Int -> String -> Int -> Char
sliceArrayCopy : Array a -> Int -> Int -> Array a
sliceLastIndex : Int -> Int
sliceInclusiveEnd : Int -> Int
sliceListGo : Ref Bool -> List a -> Int -> Int -> Int -> List a
sliceListWithin : Ref Bool -> List a -> Int -> Int -> List a
listFoldMapGo : Monoid a => a -> List a -> a
foldUntilList : (a -> b -> <e> ControlFlow a) -> a -> List b -> <e> a
anyMiss : ControlFlow Bool
allMiss : ControlFlow Bool
findMiss : ControlFlow (Option a)
any : Foldable b => (a -> <e> Bool) -> b a -> <e> Bool
all : Foldable b => (a -> <e> Bool) -> b a -> <e> Bool
find : Foldable b => (a -> <e> Bool) -> b a -> <e> Option a
count : Foldable b => (a -> <e> Bool) -> b a -> <e> Int
sum : (Foldable a, Num b) => a b -> b
product : (Foldable a, Num b) => a b -> b
elem : (Eq a, Foldable b) => a -> b a -> Bool
notElem : (Eq a, Foldable b) => a -> b a -> Bool
maximum : (Foldable a, Ord b) => a b -> Option b
minimum : (Foldable a, Ord b) => a b -> Option b
and : Bool -> Bool -> Bool
or : Bool -> Bool -> Bool
xor : Bool -> Bool -> Bool
isSome : Option a -> Bool
isNone : Option a -> Bool
optionOr : a -> Option a -> a
optionOrElse : (Unit -> <e> a) -> Option a -> <e> a
optionOrPanic : String -> Option a -> a
option : a -> (b -> <e> a) -> Option b -> <e> a
okOr : a -> Option b -> Result a b
toOption : Result a b -> Option b
isOk : Result a b -> Bool
isErr : Result a b -> Bool
resultOr : a -> Result b a -> a
resultOrElse : (a -> <e> b) -> Result a b -> <e> b
resultOrPanic : Display a => String -> Result a b -> b
bestEffort : String -> Result a b -> Unit
result : (a -> <e> b) -> (c -> <e> b) -> Result a c -> <e> b
mapErr : (a -> <e> b) -> Result a c -> <e> Result b c
fst : (a, b) -> a
snd : (a, b) -> b
const : a -> b -> a
flip : (a -> b -> <e> c) -> b -> a -> <e> c
on : (a -> a -> <e> b) -> (c -> a) -> c -> c -> <e> b
curry : ((a, b) -> <e> c) -> a -> b -> <e> c
uncurry : (a -> b -> <e> c) -> (a, b) -> <e> c
discard : Mappable a => a b -> a Unit
compose : (a -> <e> b) -> (c -> <e> a) -> c -> <e> b
pipe : (a -> <e> b) -> (b -> <e> c) -> a -> <e> c
apply : (a -> <e> b) -> a -> <e> b
arbitraryString : Unit -> <Rand> String
arbitraryList : (Unit -> <Rand> a) -> Int -> <Rand> List a
