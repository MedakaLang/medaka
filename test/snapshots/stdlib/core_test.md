# META
source_lines=1366
stages=DESUGAR,MARK
# SOURCE
-- Tests for the list and array rendering and string indexing in
-- `stdlib/core.mdk`.
--
-- Elements are separated by `, `, with none before the first or after the
-- last. `debug` quotes strings and `display` does not. Indexing a string
-- counts codepoints, not bytes.

import test.{
  expectEqual,
  expectTrue,
  expectFalse,
  expectAll,
  expectAtLeast,
  Expectation,
}
import array as A
import map.{Map}
import list.{lookup, replicate, reverse}
import string.{fromChars, repeat, stripPrefix}

-- # Debug and Display of lists

test "debug of an empty list" = expectEqual "[]" (debug ([] : List Int))

test "debug of a one-element list has no separator" =
  expectEqual "[1]" (debug [1])

test "debug of a list separates elements with a comma and a space" =
  expectEqual "[1, 2, 3]" (debug [1, 2, 3])

test "debug of a list of strings quotes them" =
  expectEqual "[\"a\", \"b\"]" (debug ["a", "b"])

test "debug of nested lists" =
  expectEqual "[[1, 2], [], [3]]" (debug [[1, 2], [], [3]])

test "display of an empty list" = expectEqual "[]" (display ([] : List Int))

test "display of a one-element list has no separator" =
  expectEqual "[1]" (display [1])

test "display of a list of strings leaves them unquoted" =
  expectEqual "[a, b]" (display ["a", "b"])

test "display of nested lists" =
  expectEqual "[[1, 2], [], [3]]" (display [[1, 2], [], [3]])

-- # Debug and Display of arrays

test "debug of an empty array" = expectEqual "[||]" (debug ([||] : Array Int))

test "debug of a one-element array has no separator" =
  expectEqual "[|1|]" (debug [|1|])

test "debug of an array separates elements with a comma and a space" =
  expectEqual "[|1, 2, 3|]" (debug [|1, 2, 3|])

test "debug of an array of strings quotes them" =
  expectEqual "[|\"a\", \"b\"|]" (debug [|"a", "b"|])

test "display of an empty array" =
  expectEqual "[||]" (display ([||] : Array Int))

test "display of an array of strings leaves them unquoted" =
  expectEqual "[|a, b|]" (display [|"a", "b"|])

-- # Nested and structured elements

data Shape = Circle Int | Rect Int Int | Empty deriving (Debug)

test "debug of a list of options" =
  expectEqual "[Some 1, None]" (debug [Some 1, None])

test "display of a list of options" =
  expectEqual "[Some 1, None]" (display [Some 1, None])

test "debug of a list of tuples quotes the strings" =
  expectEqual "[(1, \"x\"), (2, \"y\")]" (debug [(1, "x"), (2, "y")])

test "display of a list of tuples leaves the strings unquoted" =
  expectEqual "[(1, x), (2, y)]" (display [(1, "x"), (2, "y")])

test "debug of three levels of nesting" =
  expectEqual
    "[[Some 1], [], [None, Some 2]]"
    (debug [[Some 1], [], [None, Some 2]])

test "debug of an array of tuples" =
  expectEqual "[|(1, 'a'), (2, 'b')|]" (debug [|(1, 'a'), (2, 'b')|])

test "display of an array of options" =
  expectEqual "[|Some 1, None|]" (display [|Some 1, None|])

test "debug of a list of a derived type" =
  expectEqual "[Circle 3, Rect 1 2, Empty]" (debug [Circle 3, Rect 1 2, Empty])

test "debug of an array of a derived type" =
  expectEqual
    "[|Circle 3, Rect 1 2, Empty|]"
    (debug [|Circle 3, Rect 1 2, Empty|])

test "debug of an array of arrays" =
  expectEqual "[[|1, 2|], [||]]" (debug [[|1, 2|], [||]])

-- # Interpolation inside an interpolation hole

test "a string in a hole interpolates its own holes" =
  let n = 2
  expectAll [
    expectEqual "a [b2] c" "a \{"[b\{n}]"} c",
    expectEqual "1 (2 (3) 2) 1" "1 \{"(2 \{"(3)"} 2)"} 1",
    expectEqual "x y,z w" "x \{"y\{","}z"} w",
    expectEqual "n=4 m=3" "n=\{"\{n * 2}"} m=\{n + 1}",
  ]

test "a triple-quoted string in a hole keeps its own layout" =
  let inner = """
    k \{"v\{1}"}
    """
  expectEqual "<k v1\n>" "<\{inner}>"

-- # Indexing a string

test "indexing a string reads a codepoint" = expectEqual 'é' "héllo"[1]

test "indexing past a multibyte codepoint counts codepoints" =
  expectEqual 'o' "héllo"[4]

test "indexing the last codepoint of a wide-character string" =
  expectEqual '語' "日本語"[2]

test "indexing an ASCII string reads the first and last character" =
  expectEqual ('a', 'f') ("abcdef"[0], "abcdef"[5])

-- # Folding and comparing lists

prop "foldMap over a List monoid agrees with the left-nested reference" (xs : List Int) =
  eq (foldMap (x => [x, x]) xs) (fold (acc x => acc ++ [x, x]) [] xs)

prop "foldMap over a String monoid agrees with the left-nested reference" (xs : List Int) =
  foldMap (x => display x) xs == fold (acc x => acc ++ display x) "" xs

test "foldMap of an empty list is the monoid identity" =
  expectEqual ([] : List Int) (foldMap (x => [x]) ([] : List Int))

test "foldMap applies the function in element order" =
  expectEqual [1, 2, 3] (foldMap (x => [x]) [1, 2, 3])

test "list compare decides on the first differing element" =
  expectEqual
    (Lt, Gt, Eq)
    (compare [1, 2, 9] [1, 3], compare [2] [1, 9], compare [4, 4] [4, 4])

prop "list compare is Eq exactly when the lists are equal" (xs : List Int) (ys : List Int) =
  compare xs ys == Eq == eq xs ys

test "foldMap over a String monoid concatenates in element order" =
  expectEqual "123" (foldMap (x => display x) [1, 2, 3])

test "foldMap over a list of lists keeps the element order" =
  expectEqual [1, 2, 3, 4] (foldMap (x => [x, x + 1]) [1, 3])

-- # Filtering lists

test "filter keeps the elements that satisfy the predicate" =
  expectEqual [2, 4] (filter (x => isEven x) [1, 2, 3, 4])

test "filter keeps the order of the surviving elements" =
  expectEqual [5, 3, 9] (filter (> 2) [5, 1, 3, 0, 9])

test "filter of an empty list is empty" =
  expectEqual ([] : List Int) (filter (> 0) ([] : List Int))

test "filter drops every element when none satisfies the predicate" =
  expectEqual ([] : List Int) (filter (> 10) [1, 2])

-- # Exclusive or

test "xor of True and True is False" = expectFalse (xor True True)

test "xor of True and False is True" = expectTrue (xor True False)

test "xor of False and True is True" = expectTrue (xor False True)

test "xor of False and False is False" = expectFalse (xor False False)

-- # Tuple ordering

test "string compare orders by byte, a prefix before what extends it" =
  expectEqual
    [Eq, Eq, Lt, Gt, Lt, Gt, Lt, Gt, Lt, Gt, Lt, Gt]
    [
      compare "" "",
      compare "abc" "abc",
      compare "" "a",
      compare "a" "",
      compare "ab" "abc",
      compare "abc" "ab",
      compare "abc" "abd",
      compare "b" "abc",
      compare "Z" "a",
      compare "é" "z",
      compare "z" "é",
      compare "😀" "é",
    ]

-- The operators and `compare` are separate runtime entries; a sort that mixes
-- them needs one order.
prop "string compare agrees with the comparison operators" (a : String) (b : String) =
  match compare a b
    Lt => a < b && not (a > b) && a /= b
    Gt => a > b && not (a < b) && a /= b
    Eq => a == b && not (a < b) && not (a > b)

prop "string compare of a shared first character agrees with the operators" (a : String) (b : String) =
  match compare ("k" ++ a) ("k" ++ b)
    Lt => a < b
    Gt => a > b
    Eq => a == b

-- The runtime compares several bytes at a time, so the first difference stands
-- at every distance from the ends here, beside characters of one to four bytes.
test "string compare is the order of the code points at every length" =
  let texts =
    flatMap
        (shared =>
          flatMap
            (rest =>
              map
                (c => replicate shared 'k' ++ [c] ++ rest)
                ['a', 'b', '\u{7F}', 'é', '中', '😀'])
            [[], ['z'], replicate 9 'q'])
        [0..=18]
      ++ map (n => replicate n 'k') [0..=18]
  let keyed = map (cs => (fromChars cs, map charCode cs)) texts
  let wrong =
    flatMap
      ((a, codesA) =>
        filterMap
          ((b, codesB) =>
            if compare a b == compare codesA codesB
              && a < b == (codesA < codesB) then
              None
            else
              Some (a, b))
          keyed)
      keyed
  expectEqual [] wrong

test "pair compare decides on the first field" =
  expectEqual [Lt, Gt] [compare (1, 9) (2, 0), compare (3, 0) (2, 9)]

test "pair compare falls through to the second field on a tie" =
  expectEqual
    [Lt, Gt, Eq]
    [compare (1, 2) (1, 3), compare (1, 3) (1, 2), compare (1, 2) (1, 2)]

test "triple compare decides on each field in turn" =
  expectEqual
    [Lt, Lt, Gt, Eq]
    [
      compare (1, 9, 9) (2, 0, 0),
      compare (1, 1, 9) (1, 2, 0),
      compare (1, 2, 9) (1, 2, 0),
      compare (1, 2, 3) (1, 2, 3),
    ]

test "quadruple compare decides on each field in turn" =
  expectEqual
    [Lt, Lt, Lt, Gt, Eq]
    [
      compare (1, 9, 9, 9) (2, 0, 0, 0),
      compare (1, 1, 9, 9) (1, 2, 0, 0),
      compare (1, 1, 1, 9) (1, 1, 2, 0),
      compare (1, 1, 1, 9) (1, 1, 1, 0),
      compare (1, 1, 2, 3) (1, 1, 2, 3),
    ]

test "quintuple compare decides on each field in turn" =
  expectEqual
    [Lt, Lt, Lt, Lt, Gt, Eq]
    [
      compare (1, 9, 9, 9, 9) (2, 0, 0, 0, 0),
      compare (1, 1, 9, 9, 9) (1, 2, 0, 0, 0),
      compare (1, 1, 1, 9, 9) (1, 1, 2, 0, 0),
      compare (1, 1, 1, 1, 9) (1, 1, 1, 2, 0),
      compare (1, 1, 1, 1, 9) (1, 1, 1, 1, 0),
      compare (1, 1, 1, 2, 3) (1, 1, 1, 2, 3),
    ]

test "tuple compare returns Gt from an earlier field" =
  expectEqual
    [Gt, Gt, Gt, Gt, Gt, Gt, Gt, Gt]
    [
      compare (2, 0, 0) (1, 9, 9),
      compare (1, 2, 0) (1, 1, 9),
      compare (2, 0, 0, 0) (1, 9, 9, 9),
      compare (1, 1, 2, 0) (1, 1, 1, 9),
      compare (2, 0, 0, 0, 0) (1, 9, 9, 9, 9),
      compare (1, 2, 0, 0, 0) (1, 1, 9, 9, 9),
      compare (1, 1, 2, 0, 0) (1, 1, 1, 9, 9),
      compare (1, 1, 1, 2, 0) (1, 1, 1, 1, 9),
    ]

-- # intToString and floatToString

test "intToString renders zero, single digits, carries and negatives" =
  expectEqual
    ["0", "1", "-1", "9", "10", "99", "100", "-100"]
    [
      intToString 0,
      intToString 1,
      intToString (-1),
      intToString 9,
      intToString 10,
      intToString 99,
      intToString 100,
      intToString (-100),
    ]

test "intToString renders the Int bounds and a large value exactly" =
  expectEqual
    ["4611686018427387903", "-4611686018427387904", "1234567890123"]
    [
      intToString 4611686018427387903,
      intToString -4611686018427387904,
      intToString 1234567890123,
    ]

test "intToString cell reports its byte length as its codepoint count" =
  expectEqual
    [1, 20, 3]
    [
      stringLength (intToString 7),
      stringLength (intToString -4611686018427387904),
      stringLength (intToString (-1) ++ "x"),
    ]

test "floatToString renders the canonical lexeme" =
  expectEqual
    ["0.5", "100.0", "-2.5", "1e-07", "1e+20"]
    [
      floatToString 0.5,
      floatToString 100.0,
      floatToString (-2.5),
      floatToString 1e-07,
      floatToString 1e+20,
    ]

-- # Lazy fallbacks
--
-- The fallback panics if it runs on the hit path, and bumps a counter on the
-- miss path so "exactly once" is observable.

test "optionOrElse does not call the fallback for Some" =
  expectEqual 1 (optionOrElse (u => panic "fallback ran") (Some 1))

test "optionOrElse calls the fallback once for None" =
  let calls = Ref 0
  let v = optionOrElse (u => (calls := !calls + 1) |> (x => 7)) None
  expectEqual (7, 1) (v, !calls)

test "resultOrElse does not call the fallback for Ok" =
  expectEqual
    1
    (resultOrElse (e => panic "fallback ran") (Ok 1 : Result String Int))

test "resultOrElse calls the fallback once with the error for Err" =
  let calls = Ref 0
  let v =
    resultOrElse
      (e => (calls := !calls + 1) |> (x => stringLength e))
      (Err "boom")
  expectEqual (4, 1) (v, !calls)

test "orElseWith on Some does not call the fallback" =
  expectEqual (Some 1) (orElseWith (Some 1) (u => panic "fallback ran"))

test "orElseWith on None calls the fallback once" =
  let calls = Ref 0
  let v =
    orElseWith (None : Option Int) (u => (calls := !calls + 1) |> (x => Some 7))
  expectEqual (Some 7, 1) (v, !calls)

test "orElseWith on List appends the fallback" =
  expectEqual [1, 2, 3] (orElseWith [1, 2] (u => [3]))

-- # Short-circuiting folds

-- Each probe returns the answer and how many times the predicate ran.
countedAny : Foldable t => Int -> t Int -> (Bool, Int)
countedAny target xs =
  let calls = Ref 0
  let r = any (x => (calls := !calls + 1) |> (u => x == target)) xs
  (r, !calls)

countedAll : Foldable t => Int -> t Int -> (Bool, Int)
countedAll limit xs =
  let calls = Ref 0
  let r = all (x => (calls := !calls + 1) |> (u => x < limit)) xs
  (r, !calls)

countedFindWith : ((Int -> Bool) -> t Int -> Option Int) ->
  Int ->
  t Int ->
  (Option Int, Int)
countedFindWith searcher target xs =
  let calls = Ref 0
  let r = searcher (x => (calls := !calls + 1) |> (u => x == target)) xs
  (r, !calls)

countedFind : Foldable t => Int -> t Int -> (Option Int, Int)
countedFind target xs = countedFindWith find target xs

tenList : List Int
tenList = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]

tenArray : Array Int
tenArray = [|1, 2, 3, 4, 5, 6, 7, 8, 9, 10|]

-- Early hit, middle hit, late hit, miss.
probeTargets : List Int
probeTargets = [1, 5, 10, 99]

-- The same expected answers must hold for the `List` and the `Array`.
expectOnBoth : (Eq r, Debug r) => List r -> List r -> List r -> Expectation
expectOnBoth expected viaList viaArray =
  expectAll [expectEqual expected viaList, expectEqual expected viaArray]

test "any stops at the hit and runs n times on a miss" =
  expectOnBoth
    [(True, 1), (True, 5), (True, 10), (False, 10)]
    (map (n => countedAny n tenList) probeTargets)
    (map (n => countedAny n tenArray) probeTargets)

test "all stops at the first failure and runs n times on success" =
  expectOnBoth
    [(False, 1), (False, 5), (False, 10), (True, 10)]
    (map (n => countedAll n tenList) probeTargets)
    (map (n => countedAll n tenArray) probeTargets)

test "find returns the first hit and stops there" =
  expectOnBoth
    [(Some 1, 1), (Some 5, 5), (Some 10, 10), (None, 10)]
    (map (n => countedFind n tenList) probeTargets)
    (map (n => countedFind n tenArray) probeTargets)

test "find returns the first of several matches" =
  expectEqual (Some 4) (find (> 3) [1, 4, 9])

countedArrayFind : Int -> Array Int -> (Option Int, Int)
countedArrayFind target xs = countedFindWith A.find target xs

test "array find returns the first hit and stops there" =
  expectEqual
    [(Some 1, 1), (Some 5, 5), (Some 10, 10), (None, 10)]
    (map (n => countedArrayFind n tenArray) probeTargets)

test "array find on an empty array and with several matches" =
  expectEqual
    (None, Some 4)
    (A.find (> 0) ([||] : Array Int), A.find (> 3) [|1, 4, 9|])

test "elem on a list finds early, middle, late and misses" =
  let xs = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]
  expectEqual
    [True, True, True, False]
    [elem 1 xs, elem 5 xs, elem 10 xs, elem 99 xs]

test "elem on an array finds early, middle, late and misses" =
  let xs = [|1, 2, 3, 4, 5, 6, 7, 8, 9, 10|]
  expectEqual
    [True, True, True, False]
    [elem 1 xs, elem 5 xs, elem 10 xs, elem 99 xs]

test "any, all, elem and find on empty containers" =
  expectEqual
    (False, True, False, None)
    (
      any (> 0) ([] : List Int),
      all (> 0) ([||] : Array Int),
      elem 1 ([] : List Int),
      find (> 0) ([||] : Array Int),
    )

test "foldUntil on a list breaks with the payload and skips the rest" =
  let calls = Ref 0
  let step =
    acc x =>
      (calls := !calls + 1)
        |> (u => if x > 2 then Break (acc * 100) else Continue (acc + x))
  expectEqual (300, 3) (foldUntil step 0 [1, 2, 3, 4, 5], !calls)

test "foldUntil on an array that never breaks folds everything" =
  expectEqual 10 (foldUntil (acc x => Continue (acc + x)) 0 [|1, 2, 3, 4|])

test "foldUntil default on Option and Result" =
  expectEqual
    (7, 3, 0)
    (
      foldUntil (acc x => Continue (acc + x)) 0 (Some 7),
      foldUntil (acc x => Break (acc + x)) 0 (Ok 3 : Result String Int),
      foldUntil (acc x => Continue (acc + x)) 0 (Err "e" : Result String Int),
    )

test "foldUntil default on a Map stops early" =
  let m : Map Int Int = Map { 1 => 10, 2 => 20, 3 => 30 }
  expectEqual
    30
    (foldUntil
      (acc x => if acc + x >= 30 then Break (acc + x) else Continue (acc + x))
      0
      m)

-- # List andThen

test "List andThen concatenates in order" =
  expectEqual
    ([1, 10, 2, 20, 3, 30], [] : List Int, [1, 3], [7, 8])
    (
      andThen [1, 2, 3] (x => [x, x * 10]),
      andThen ([] : List Int) (x => [x]),
      andThen [1, 2, 3, 4] (x => if isEven x then [] else [x]),
      andThen [1, 2] (x => if x == 1 then [7, 8] else []),
    )

test "List andThen calls f once per element, left to right" =
  let log : Ref (List Int) = Ref []
  let out = andThen [1, 2, 3] (x => (log := x :: !log) |> (u => [x, x]))
  expectEqual ([1, 1, 2, 2, 3, 3], [3, 2, 1]) (out, !log)

test "ControlFlow compares, renders and hashes by constructor and payload" = expectAll
  [
    expectEqual (Continue 1) (Continue 1),
    expectEqual Lt (compare (Continue 9) (Break 0)),
    expectEqual "Break 2" (debug (Break 2)),
    expectEqual (hash (Continue 3)) (hash (Continue 3)),
  ]

test "bestEffort discards an Err and an Ok alike" = expectAll [
  expectEqual () (bestEffort "gone already" (Err "ENOENT" : Result String Int)),
  expectEqual () (bestEffort "unused" (Ok 1 : Result String Int)),
]

test "Bounded Bool limits" = expectAll [
  expectFalse (minBound : Bool),
  expectTrue (maxBound : Bool),
]

test "Bounded Ordering limits" = expectAll [
  expectEqual Lt (minBound : Ordering),
  expectEqual Gt (maxBound : Ordering),
  expectTrue ((minBound : Ordering) <= (maxBound : Ordering)),
]

-- # Semigroup and Monoid on Option

prop "Option append is associative" (a : Option (List Int)) (b : Option (List Int)) (c : Option (List Int)) =
  a ++ b ++ c == a ++ (b ++ c)

prop "None is the left identity of Option append" (a : Option (List Int)) =
  (empty : Option (List Int)) ++ a == a

prop "None is the right identity of Option append" (a : Option (List Int)) =
  a ++ (empty : Option (List Int)) == a

test "Option append lifts the payload append and skips None" = expectAll [
  expectEqual (Some [1, 2]) (Some [1] ++ None ++ Some [2]),
  expectEqual (Some "ab") (Some "a" ++ Some "b"),
  expectEqual (None : Option String) (None ++ None),
]

-- # Traversable Array

test "traverse over arrays collects, fails on the first None, and keeps empty empty" = expectAll
  [
    expectEqual (Some [||]) (traverse (x => Some x) ([||] : Array Int)),
    expectEqual (Some [|2, 4, 6|]) (traverse (x => Some (x * 2)) [|1, 2, 3|]),
    expectEqual
      (None : Option (Array Int))
      (traverse (x => if x > 0 then Some x else None) [|1, -2, 3|]),
  ]

test "traverse over an array returns the first Err" =
  expectEqual
    (Err 2 : Result Int (Array Int))
    (traverse (x => if x > 1 then Err x else Ok x) [|1, 2, 3, 4|])

test "sequence over an array of Some and of Ok" = expectAll [
  expectEqual (Some [|1, 2|]) (sequence [|Some 1, Some 2|]),
  expectEqual (None : Option (Array Int)) (sequence [|Some 1, None|]),
  expectEqual
    (Err "e" : Result String (Array Int))
    (sequence [|Ok 1, Err "e", Ok 3|]),
]

test "traverse over an array visits elements in index order" =
  let log : Ref (List Int) = Ref []
  let out = traverse (x => (log := x :: !log) |> (u => Some x)) [|1, 2, 3|]
  expectEqual (Some [|1, 2, 3|], [3, 2, 1]) (out, !log)

test "traverse over 6000 elements agrees on Array and List" =
  let xs = [1..=6000]
  let onArray = map arrayLength (traverse Some (arrayFromList xs))
  let onList = map length (traverse Some xs)
  expectEqual (Some 6000, Some 6000) (onArray, onList)

test "traverse over 5000 elements in Result and sequence over Option keep every element" = expectAll
  [
    expectEqual
      (Ok [1..=5000] : Result String (List Int))
      (traverse (x => Ok x) [1..=5000]),
    expectEqual (Some [1..=5000]) (sequence (map Some [1..=5000])),
  ]

-- # Effect order of foldRight and traverse

test "foldRight applies f to the last element first" =
  let log : Ref (List Int) = Ref []
  let out =
    foldRight (x acc => (log := x :: !log) |> (u => acc + x)) 0 [1, 2, 3, 4]
  expectEqual (10, [1, 2, 3, 4]) (out, !log)

test "foldRight past the 1024-element renderer chunk applies f last element first" =
  let log : Ref (List Int) = Ref []
  let out =
    foldRight (x acc => (log := x :: !log) |> (u => acc + 1)) 0 [1..=2500]
  expectAll [expectEqual 2500 out, expectEqual [1..=2500] !log]

test "traverse applies f left to right" =
  let log : Ref (List Int) = Ref []
  let out = traverse (x => (log := x :: !log) |> (u => Some (x * 2))) [1, 2, 3]
  expectEqual (Some [2, 4, 6], [3, 2, 1]) (out, !log)

test "traverse stops calling f after the first None" =
  let log : Ref (List Int) = Ref []
  let out =
    traverse
      (x => (log := x :: !log) |> (u => if x > 1 then None else Some x))
      [1, 2, 3]
  expectEqual (None : Option (List Int), [2, 1]) (out, !log)

test "traverse in the List monad orders results with the first element outermost" =
  expectEqual
    [[1, 2], [1, 20], [10, 2], [10, 20]]
    (traverse (x => [x, x * 10]) [1, 2])

test "traverse over 2500 elements applies f left to right" =
  let log : Ref (List Int) = Ref []
  let out = traverse (x => (log := x :: !log) |> (u => Some x)) [1..=2500]
  expectAll [
    expectEqual (Some [1..=2500]) out,
    expectEqual (reverse [1..=2500]) !log,
  ]

test "traverse over Result returns the first Err of a long list" =
  expectEqual
    (Err 1500 : Result Int (List Int))
    (traverse (x => if x >= 1500 then Err x else Ok x) [1..=2500])

-- # Rendering and folding long lists

data LongBox = LongBox (List Int) deriving (Debug)

numbersJoined : Int -> String
numbersJoined n = stringJoin ", " (map intToString [1..=n])

bracketed : Int -> String
bracketed n = "[\{numbersJoined n}]"

chunkSizes : List Int
chunkSizes = [0, 1, 2, 1023, 1024, 1025, 1026, 2047, 2048, 2049, 2050, 3073]

test "debug of a 20000-element list matches the joined reference" =
  expectEqual (bracketed 20000) (debug [1..=20000])

test "display of a 20000-element list matches the joined reference" =
  expectEqual (bracketed 20000) (display [1..=20000])

test "debug and display of lists around the 1024-element chunk boundary match the joined reference" =
  let wrong =
    filter
      (n => debug [1..=n] /= bracketed n || display [1..=n] /= bracketed n)
      chunkSizes
  expectEqual [] wrong

test "debug of a list of strings across a chunk boundary matches the joined reference" =
  let words = map (i => "w\{intToString i}") [1..=2100]
  let quoted = map (w => stringConcat ["\"", w, "\""]) words
  let want = stringConcat ["[", stringJoin ", " quoted, "]"]
  expectEqual want (debug words)

test "debug of Some, Ok and Err around a 20000-element list leaves the list bare" =
  let xs = [1..=20000]
  expectAll [
    expectEqual "Some \{bracketed 20000}" (debug (Some xs)),
    expectEqual
      "Ok \{bracketed 20000}"
      (debug (Ok xs : Result String (List Int))),
    expectEqual
      "Err \{bracketed 20000}"
      (debug (Err xs : Result (List Int) String)),
  ]

test "debug of a pair and of a derived constructor around a 20000-element list" =
  let xs = [1..=20000]
  expectAll [
    expectEqual "(\{bracketed 20000}, 1)" (debug (xs, 1)),
    expectEqual "LongBox \{bracketed 20000}" (debug (LongBox xs)),
  ]

test "foldRight over 20000 elements folds from the right" = expectAll [
  expectEqual 200010000 (foldRight (x acc => acc + x) 0 [1..=20000]),
  expectEqual [1..=20000] (foldRight (::) [] [1..=20000]),
  expectEqual "123" (foldRight (x acc => intToString x ++ acc) "" [1, 2, 3]),
  expectEqual 7 (foldRight (x acc => acc * 2 + x) 0 [1, 1, 1]),
]

-- # Arbitrary for Result, tuples and Array

test "shrink of a Result shrinks the side it holds" = expectAll [
  expectEqual [Ok 0, Ok 2] (shrink (Ok 4 : Result Int Int)),
  expectEqual [Err 0, Err 3] (shrink (Err 6 : Result Int Int)),
]

test "shrink of a pair shrinks one component at a time, leftmost first" =
  expectEqual [(0, 6), (2, 6), (4, 0), (4, 3)] (shrink (4 : Int, 6 : Int))

test "shrink of a 5-tuple shrinks one component at a time, leftmost first" =
  expectEqual
    [
      (0, 0, 6, 0, 2),
      (2, 0, 6, 0, 2),
      (4, 0, 0, 0, 2),
      (4, 0, 3, 0, 2),
      (4, 0, 6, 0, 0),
      (4, 0, 6, 0, 1),
    ]
    (shrink (4 : Int, 0 : Int, 6 : Int, 0 : Int, 2 : Int))

data P = P (Int, Bool) (Result Int Int) (Array Int)

impl Arbitrary P where
  arbitrary () =
    let t = arbitrary ()
    let r = arbitrary ()
    let a = arbitrary ()
    P t r a

withinBounds : Int -> Bool
withinBounds n = n >= -1000 && n <= 1000

withinResult : Result Int Int -> Bool
withinResult (Ok x) = withinBounds x
withinResult (Err e) = withinBounds e

prop "Arbitrary at a pair, a Result and an Array draws within the Int bounds" (p : P) =
  match p
    P (n, _) r a => withinBounds n && withinResult r && arrayLength a <= 10

-- # Parenthesizing a rendering around a long field

data Wide = Wide Int

impl Debug Wide where
  debug (Wide n) = stringConcat ["W[", repeat n "x", "]"]

impl Display Wide where
  display (Wide n) = stringConcat ["W[", repeat n "x", "]"]

data Spaced = Spaced Int

impl Debug Spaced where
  debug (Spaced n) = stringConcat ["[", repeat n "x", "] "]

test "debug of Some around a rendering of 30000 characters leaves it bare" =
  expectEqual 30008 (stringLength (debug (Some (Wide 30000))))

test "debug of Ok around a rendering of 30000 characters leaves it bare" =
  expectEqual 30006 (stringLength (debug (Ok (Wide 30000) : Result Int Wide)))

test "debug of Err around a rendering of 30000 characters leaves it bare" =
  expectEqual 30007 (stringLength (debug (Err (Wide 30000) : Result Wide Int)))

test "display of Some around a rendering of 30000 characters leaves it bare" =
  expectEqual 30008 (stringLength (display (Some (Wide 30000))))

test "display of Ok around a rendering of 30000 characters leaves it bare" =
  expectEqual 30006 (stringLength (display (Ok (Wide 30000) : Result Int Wide)))

test "debug of Some around 100000 characters with a space only at the end parenthesizes" =
  let text = debug (Some (Spaced 99997))
  expectAll [
    expectEqual 100007 (stringLength text),
    expectEqual "Some ([x" (stringSlice 0 8 text),
  ]

-- # The top-level-space scan against a per-character reference

-- One frame per character, the oracle for the chunked scan.
baseHasTopLevelSpace : Array Char -> Int -> Int -> Int -> Bool
-- Bound: the copy keeps the replaced function's exact shape, so a where-local `go` would compare a different program.
-- lint-disable-next-line rule-threaded-invariant
baseHasTopLevelSpace chars i n depth =
  if i >= n then
    False
  else
    let c = arrayGetUnsafe i chars
    if c == ' ' && depth == 0 then
      True
    else if c == '(' || c == '[' || c == '{' then
      baseHasTopLevelSpace chars (i + 1) n (depth + 1)
    else if c == ')' || c == ']' || c == '}' then
      baseHasTopLevelSpace chars (i + 1) n (depth - 1)
    else
      baseHasTopLevelSpace chars (i + 1) n depth

-- The scan's answer through the prelude's exported wrapper.  The leading `,` is no
-- space, no bracket and no quote, so the wrapper decides by the scan alone, and a
-- quote after it opens a literal as one at the start of a text does.
scannedBy : (String -> String) -> String -> Bool
scannedBy wrap s =
  let text = "," ++ s
  wrap text /= text

newScan : String -> Bool
newScan s = scannedBy derivedDisplayWrap s

baseScan : String -> Bool
baseScan s = baseHasTopLevelSpace (stringToChars s) 0 (stringLength s) 0

scanPieces : Array String
scanPieces = arrayFromList [
  "a",
  "b",
  "c",
  "d",
  "e",
  "f",
  "(",
  "(",
  "[",
  "{",
  ")",
  "]",
  "}",
  " ",
  "\"",
  "'",
  "g",
  "h",
  "i",
  "j",
]

pieceFrom : Array String -> Int -> String
pieceFrom pieces x =
  let n = arrayLength pieces
  arrayGetUnsafe ((x % n + n) % n) pieces

lcgNext : Int -> Int
lcgNext x = (x * 75 + 74) % 65537

lcgPieces : (Int -> String) -> Int -> Int -> List String
lcgPieces pick seed n =
  if n <= 0 then
    []
  else
    let next = lcgNext seed
    pick next :: lcgPieces pick next (n - 1)

scanLengths : List Int
scanLengths = [1, 2, 3, 255, 256, 257, 511, 512, 513, 600]

scanSeeds : List Int
scanSeeds = [1..=40]

scanStringsFrom : Array String -> List String
scanStringsFrom pieces =
  flatMap
    (seed =>
      map
        (len => stringConcat (lcgPieces (pieceFrom pieces) seed len))
        scanLengths)
    scanSeeds

randomScanStrings : List String
randomScanStrings = scanStringsFrom scanPieces

prop "the chunked scan agrees with the one-frame-per-character scan" (xs : List Int) =
  let s = stringConcat (map (pieceFrom scanPieces) xs)
  newScan s == baseScan s

test "the chunked scan agrees with the base scan on pseudo-random strings" =
  let disagreeing = filter (s => newScan s /= baseScan s) randomScanStrings
  let hits = filter newScan randomScanStrings
  expectAll [
    expectEqual [] disagreeing,
    expectTrue (length hits > 20),
    expectTrue (length hits < 380),
  ]

markAt : Int -> List (Int, String) -> String
markAt i marks = optionOr "a" (lookup i marks)

placed : Int -> List (Int, String) -> String
placed len marks = stringConcat (map (i => markAt i marks) [0..=len - 1])

boundaryLengths : List Int
boundaryLengths = [255, 256, 257, 511, 512, 513]

boundaryPositions : List Int
boundaryPositions = [1, 2, 254, 255, 256, 257, 510, 511, 512]

-- A top-level space at p, with no bracket.
bareCases : List (String, Bool)
bareCases =
  flatMap
    (len =>
      flatMap
        (p => if p < len then [(placed len [(p, " ")], True)] else [])
        boundaryPositions)
    boundaryLengths

-- A space at p under an opening bracket at 0 that closes at q.
bracketedCases : List (String, Bool)
bracketedCases =
  flatMap
    (len =>
      flatMap
        (q =>
          flatMap
            (p =>
              if p < len && q < len && p /= q then
                [(placed len [(0, "("), (q, ")"), (p, " ")], p > q)]
              else
                [])
            [253, 255, 256, 258, 511, 512])
        [254, 255, 256, 257, 510, 511, 512])
    boundaryLengths

test "a top-level space at a chunk boundary is found by both scans" =
  let wrong =
    filter
      (c => newScan (fst c) /= snd c || baseScan (fst c) /= snd c)
      bareCases
  expectAll [expectEqual [] wrong, expectTrue (length bareCases > 30)]

test "a bracket closing at a chunk boundary decides the scan like the base" =
  let wrong =
    filter
      (c => newScan (fst c) /= snd c || baseScan (fst c) /= snd c)
      bracketedCases
  expectAll [
    expectEqual [] wrong,
    expectTrue (length bracketedCases > 50),
  ]

test "strings of 255 to 513 characters with no space and no bracket scan to False" =
  let plain = map (len => repeat len "a") boundaryLengths
  expectEqual (map (_ => False) boundaryLengths) (map newScan plain)

-- # Parenthesizing a Debug payload that holds a literal

-- The prelude's `Debug` impls of `Option` and `Result`, and the code derived for
-- `deriving (Debug)`, skip `"…"` and `'…'` literals when they decide whether to
-- parenthesize; every `Display` rendering keeps the quote-blind scan.

data Loud = Loud (List String) deriving (Debug)

data Tagged = Tagged String Int deriving (Debug)

data LoudPair = LoudPair (String, Int) deriving (Debug)

data LoudChar = LoudChar Char deriving (Debug)

data LoudStr = LoudStr String deriving (Debug)

data LoudNest = LoudNest Loud deriving (Debug)

data LoudRaw = LoudRaw Raw deriving (Debug)

data LoudNamed = LoudNamed { items : List String } deriving (Debug)

data Primed = A' Int | B { x' : Int } | C'd Int Int deriving (Debug)

-- A hand-written `Debug` whose text is arbitrary: it may hold a lone quote.
data Raw = Raw String

impl Debug Raw where
  debug (Raw s) = s

test "debug of Some around a list whose string holds a closing bracket stays bare" = expectAll
  [
    expectEqual "Some [\")\", \"b\"]" (debug (Some [")", "b"])),
    expectEqual "Some [\"]\", \"b\"]" (debug (Some ["]", "b"])),
    expectEqual "Some [\"}\", \"b\"]" (debug (Some ["}", "b"])),
  ]

test "debug of Some around a pair whose string holds a bracket stays bare" =
  expectEqual "Some (\"a)\", 1)" (debug (Some ("a)", 1)))

test "debug of Ok and Err around a list whose string holds a bracket stays bare" = expectAll
  [
    expectEqual
      "Ok [\")\", \"b\"]"
      (debug (Ok [")", "b"] : Result String (List String))),
    expectEqual
      "Err [\")\", \"b\"]"
      (debug (Err [")", "b"] : Result (List String) String)),
  ]

test "debug of Some around a list of chars holding a closing bracket stays bare" = expectAll
  [
    expectEqual "Some [')', 'b']" (debug (Some [')', 'b'])),
    expectEqual "Some [' ', ')']" (debug (Some [' ', ')'])),
    expectEqual "Some ['\"', 'b']" (debug (Some ['"', 'b'])),
    expectEqual "Some ['\\'', 'b']" (debug (Some ['\'', 'b'])),
    expectEqual "Some ['\\\\', 'b']" (debug (Some ['\\', 'b'])),
  ]

test "debug of Some around strings holding quotes and a backslash stays bare" = expectAll
  [
    expectEqual "Some [\"\\\"\", \"b\"]" (debug (Some ["\"", "b"])),
    expectEqual "Some [\"a\\\\\", \"b\"]" (debug (Some ["a\\", "b"])),
    expectEqual "Some [\"'\", \"b\"]" (debug (Some ["'", "b"])),
    expectEqual "Some \"don't stop\"" (debug (Some "don't stop")),
  ]

-- C2 rows: base already parenthesizes these, because the top-level space
-- after `Tagged` comes before the literal.
test "debug of Some around a constructor application holding a literal keeps its parentheses" = expectAll
  [
    expectEqual "Some (Tagged \"(\" 1)" (debug (Some (Tagged "(" 1))),
    expectEqual "Some (Tagged \"a b\" 1)" (debug (Some (Tagged "a b" 1))),
    expectEqual
      "Ok (Tagged \"(\" 1)"
      (debug (Ok (Tagged "(" 1) : Result String Tagged)),
  ]

test "debug of Some around a primed constructor name parenthesizes" = expectAll
  [
    expectEqual "Some (A' 1)" (debug (Some (A' 1))),
    expectEqual "Some (B { x' = 1 })" (debug (Some B { x' = 1 })),
    expectEqual "Some (C'd 1 2)" (debug (Some (C'd 1 2))),
  ]

test "debug of Some around other renderings is unchanged" = expectAll [
  expectEqual "Some 1" (debug (Some 1)),
  expectEqual "Some (-1)" (debug (Some (-1))),
  expectEqual "Some (Some 1)" (debug (Some (Some 1))),
  expectEqual "Some \"a b\"" (debug (Some "a b")),
  expectEqual "Some ['a', 'b']" (debug (Some ['a', 'b'])),
  expectEqual "None" (debug (None : Option (List String))),
]

test "debug of Some and Ok around hand-written text with a lone quote parenthesizes" = expectAll
  [
    expectEqual "Some (11\" x 5\")" (debug (Some (Raw "11\" x 5\""))),
    expectEqual "Some (x\"y z)" (debug (Some (Raw "x\"y z"))),
    expectEqual "Some (+'a b')" (debug (Some (Raw "+'a b'"))),
    expectEqual
      "Ok (2\" by 4\")"
      (debug (Ok (Raw "2\" by 4\"") : Result Int Raw)),
    expectEqual "Some (5' 11\")" (debug (Some (Raw "5' 11\""))),
    expectEqual "Some (f(\"a\") b)" (debug (Some (Raw "f(\"a\") b"))),
  ]

test "debug of Some around hand-written text ending inside a literal parenthesizes" =
  expectEqual "Some (x,\"a b)" (debug (Some (Raw "x,\"a b")))

-- Residual class: a literal printed right after `:` or `,` opens one, as json's
-- compact rendering needs, so these stay bare; a literal after `=` does not,
-- so base's wrap stays.
test "debug of Some around hand-written text with a literal after an equals sign parenthesizes" = expectAll
  [
    expectEqual "Some (k=\"a b\")" (debug (Some (Raw "k=\"a b\""))),
    expectEqual "Some (a=\"b c\")" (debug (Some (Raw "a=\"b c\""))),
    expectEqual "Some name:\"a b\"" (debug (Some (Raw "name:\"a b\""))),
    expectEqual "Some a,\"x y\"" (debug (Some (Raw "a,\"x y\""))),
  ]

-- The rendering `Some <field>` gives, with `ctor` in place of `Some`.
asCtor : String -> String -> String
asCtor ctor shown = ctor ++ optionOr shown (stripPrefix "Some" shown)

test "debug of a derived constructor wraps a bracket in a string like Some does" = expectAll
  [
    expectEqual "Loud [\")\", \"b\"]" (debug (Loud [")", "b"])),
    expectEqual "Loud [\"a\", \"b\"]" (debug (Loud ["a", "b"])),
    expectEqual
      (asCtor "Loud" (debug (Some [")", "b"])))
      (debug (Loud [")", "b"])),
  ]

test "debug of a derived constructor wraps a pair, a char and a string like Some does" = expectAll
  [
    expectEqual "LoudPair (\"a)\", 1)" (debug (LoudPair ("a)", 1))),
    expectEqual
      (asCtor "LoudPair" (debug (Some ("a)", 1))))
      (debug (LoudPair ("a)", 1))),
    expectEqual "LoudChar '('" (debug (LoudChar '(')),
    expectEqual (asCtor "LoudChar" (debug (Some '('))) (debug (LoudChar '(')),
    expectEqual "LoudStr \"a b\"" (debug (LoudStr "a b")),
    expectEqual (asCtor "LoudStr" (debug (Some "a b"))) (debug (LoudStr "a b")),
  ]

test "debug of a derived constructor around a derived value wraps like Some does" = expectAll
  [
    expectEqual
      "LoudNest (Loud [\")\", \"b\"])"
      (debug (LoudNest (Loud [")", "b"]))),
    expectEqual
      (asCtor "LoudNest" (debug (Some (Loud [")", "b"]))))
      (debug (LoudNest (Loud [")", "b"]))),
  ]

test "debug of a derived constructor around hand-written text wraps like Some does" = expectAll
  [
    expectEqual
      (asCtor "LoudRaw" (debug (Some (Raw "11\" x 5\""))))
      (debug (LoudRaw (Raw "11\" x 5\""))),
    expectEqual
      (asCtor "LoudRaw" (debug (Some (Raw "x\"y z"))))
      (debug (LoudRaw (Raw "x\"y z"))),
    expectEqual
      (asCtor "LoudRaw" (debug (Some (Raw "x,\"a b"))))
      (debug (LoudRaw (Raw "x,\"a b"))),
    expectEqual "LoudRaw (11\" x 5\")" (debug (LoudRaw (Raw "11\" x 5\""))),
    expectEqual "LoudRaw (x\"y z)" (debug (LoudRaw (Raw "x\"y z"))),
    expectEqual "LoudRaw (x,\"a b)" (debug (LoudRaw (Raw "x,\"a b"))),
  ]

test "debug of a derived record with named fields is not wrapped" =
  expectEqual
    "LoudNamed { items = [\")\", \"b\"] }"
    (debug LoudNamed { items = [")", "b"] })

test "display keeps the quote-blind wrap around quotes and brackets" = expectAll
  [
    expectEqual "Some (don't stop)" (display (Some "don't stop")),
    expectEqual "Some (it's (a) b)" (display (Some "it's (a) b")),
    expectEqual
      "Ok (say \"hi\" now)"
      (display (Ok "say \"hi\" now" : Result String String)),
    expectEqual "Some [a b, c]" (display (Some ["a b", "c"])),
    expectEqual "Some (x'y z'w)" (display (Some "x'y z'w")),
    expectEqual "Some ([), b])" (display (Some [")", "b"])),
  ]

-- # The quote-aware scan against a per-character reference

quoteScan : String -> Bool
quoteScan s = scannedBy derivedDebugWrap s

-- Whether a quote after this character opens a literal: the characters the
-- prelude's renderers print before one.
refOpener : Char -> Bool
refOpener c = elem c [' ', '(', '[', '{', '|', ',', ':']

-- Reference state: (found, depth, mode, previous character); modes 0 outside a
-- literal, 1 in a string, 2 after a backslash in a string, 3 in a char
-- literal, 4 after a backslash in a char literal. A scan that ends inside a
-- literal answers as the quote-blind scan does.
refStep : (Bool, Int, Int, Char) -> Char -> (Bool, Int, Int, Char)
refStep (found, depth, mode, prev) c =
  let next = match mode
    1 =>
      if c == '\\' then
        (depth, 2)
      else if c == '"' then
        (depth, 0)
      else
        (depth, 1)
    2 => (depth, 1)
    3 =>
      if c == '\\' then
        (depth, 4)
      else if c == '\'' then
        (depth, 0)
      else
        (depth, 3)
    4 => (depth, 3)
    _ =>
      if c == '"' && refOpener prev then
        (depth, 1)
      else if c == '\'' && refOpener prev then
        (depth, 3)
      else if c == '(' || c == '[' || c == '{' then
        (depth + 1, 0)
      else if c == ')' || c == ']' || c == '}' then
        (depth - 1, 0)
      else
        (depth, 0)
  let atTopLevel = mode == 0 && c == ' ' && depth == 0
  (found || atTopLevel, fst next, snd next, c)

refQuoteScan : String -> Bool
refQuoteScan s =
  let (found, _, mode, _) =
    fold refStep (False, 0, 0, ' ') (toList (stringToChars s))
  found || mode /= 0 && baseScan s

spellingCases : List (String, Bool)
spellingCases = [
  ("[\")\", 1]", False),
  ("[\"]\", 1]", False),
  ("[\"}\", 1]", False),
  ("[\"(\", 1] x", True),
  ("\"a b\"", False),
  ("\"a\\\"b c\"", False),
  ("\"a\\\\\" x", True),
  ("\"a\\\\\"", False),
  ("[')', 1]", False),
  ("[' ', 1]", False),
  ("' '", False),
  ("'\"' x", True),
  ("'\\'' x", True),
  ("'\\\\' x", True),
  ("'\\'' ' ' x", True),
  ("\"a'b\" x", True),
  ("\"a'b c\"", False),
  ("A' 1", True),
  ("x1' 2", True),
  ("'a' b", True),
  ("['a', 'b']", False),
  ("a", False),
  ("a b", True),
  ("11\" x 5\"", True),
  ("x\"y z", True),
  ("+'a b'", True),
  ("2\" by 4\"", True),
  ("5' 11\"", True),
  ("f(\"a\") b", True),
  ("x,\"a b", True),
  ("x,'a b", True),
  ("{\"a\":\"x) y\"}", False),
  ("a=\"b c\"", True),
  ("[|\"a b\"|]", False),
]

test "each literal spelling decides the quote-aware scan and the reference alike" =
  let wrong =
    filter
      (c => quoteScan (fst c) /= snd c || refQuoteScan (fst c) /= snd c)
      spellingCases
  expectAll [expectEqual [] wrong, expectAtLeast 34 (length spellingCases)]

-- A literal opening at index p, after a comma, of a rendering of len
-- characters, holding spaces and closing brackets, then `tail`.
literalCase : Int -> Int -> String -> String
literalCase len p tail =
  let m = len - p - 2
  stringConcat [
    repeat (p - 1) "a",
    ",",
    "\"",
    repeat (m / 2) " )",
    repeat (m % 2) " ",
    "\"",
    tail,
  ]

crossLengths : List Int
crossLengths = [512, 513, 600, 1025]

crossPositions : List Int
crossPositions = [250, 251, 252, 253, 254, 255]

crossCases : List (String, Bool)
crossCases =
  flatMap
    (len =>
      flatMap
        (p => [(literalCase len p "", False), (literalCase len p " y", True)])
        crossPositions)
    crossLengths

test "a literal opening at index 250 to 255 and crossing a chunk boundary hides its spaces" =
  let wrong =
    filter
      (c => quoteScan (fst c) /= snd c || refQuoteScan (fst c) /= snd c)
      crossCases
  expectAll [
    expectEqual [] wrong,
    expectEqual
      (2 * length crossLengths * length crossPositions)
      (length crossCases),
  ]

quotePieces : Array String
quotePieces = arrayFromList [
  "a",
  "x",
  "1",
  "=",
  ":",
  "|",
  " ",
  " ",
  " ",
  "(",
  "[",
  ")",
  "]",
  "\"",
  "\"",
  "'",
  "'",
  "\\",
  ",",
  "{",
]

prop "the quote-aware chunked scan agrees with the per-character reference" (xs : List Int) =
  let s = stringConcat (map (pieceFrom quotePieces) xs)
  quoteScan s == refQuoteScan s

quoteScanStrings : List String
quoteScanStrings = scanStringsFrom quotePieces

test "the quote-aware scan agrees with the reference on pseudo-random strings" =
  let disagreeing = filter (s => quoteScan s /= refQuoteScan s) quoteScanStrings
  let found = filter quoteScan quoteScanStrings
  let blindOnly = filter (s => newScan s /= quoteScan s) quoteScanStrings
  expectAll [
    expectEqual [] disagreeing,
    expectEqual
      (length scanSeeds * length scanLengths)
      (length quoteScanStrings),
    expectTrue (length found > 20),
    expectTrue (length found < 380),
    expectTrue (length blindOnly > 20),
  ]

-- # What `Arbitrary` draws

-- Draw `n` independent values from an `Arbitrary` instance.
drawN : Arbitrary a => Int -> <Rand> List a
drawN n = if n <= 0 then [] else arbitrary () :: drawN (n - 1)

-- `Arbitrary Int`'s declared range.
inIntRange : Int -> Bool
inIntRange x = x >= -1000 && x <= 1000

optInRange : Option Int -> Bool
optInRange None = True
optInRange (Some x) = inIntRange x

listInRange : List Int -> Bool
listInRange xs = length xs <= 10 && all inIntRange xs

-- LAW: `Arbitrary (List a)` must DELEGATE to the element instance (every
-- element inside `Arbitrary Int`'s own range), must respect the documented
-- length bound, and must not be the degenerate always-empty generator — that
-- last clause is why 50 draws are taken rather than one.
prop "Arbitrary (List a) delegates, bounds length, and is not degenerate" (_n : Int) =
  let draws : List (List Int) = drawN 50
  all listInRange draws && any (xs => not (isEmpty xs)) draws

-- LAW: `Arbitrary (Option a)` must produce BOTH constructors — a generator
-- that only ever yielded `None` would satisfy every payload law vacuously —
-- and its `Some` payload must come from the element instance.
prop "Arbitrary (Option a) draws both constructors and delegates" (_n : Int) =
  let draws : List (Option Int) = drawN 50
  all optInRange draws && any isSome draws && any isNone draws
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("test") ((mem "expectEqual" false) (mem "expectTrue" false) (mem "expectFalse" false) (mem "expectAll" false) (mem "expectAtLeast" false) (mem "Expectation" false))))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "replicate" false) (mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "fromChars" false) (mem "repeat" false) (mem "stripPrefix" false))))
(DTest false "debug of an empty list" (EApp (EApp (EVar "expectEqual") (ELit (LString "[]"))) (EApp (EVar "debug") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))))
(DTest false "debug of a one-element list has no separator" (EApp (EApp (EVar "expectEqual") (ELit (LString "[1]"))) (EApp (EVar "debug") (EListLit (ELit (LInt 1))))))
(DTest false "debug of a list separates elements with a comma and a space" (EApp (EApp (EVar "expectEqual") (ELit (LString "[1, 2, 3]"))) (EApp (EVar "debug") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))))
(DTest false "debug of a list of strings quotes them" (EApp (EApp (EVar "expectEqual") (ELit (LString "[\"a\", \"b\"]"))) (EApp (EVar "debug") (EListLit (ELit (LString "a")) (ELit (LString "b"))))))
(DTest false "debug of nested lists" (EApp (EApp (EVar "expectEqual") (ELit (LString "[[1, 2], [], [3]]"))) (EApp (EVar "debug") (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit) (EListLit (ELit (LInt 3)))))))
(DTest false "display of an empty list" (EApp (EApp (EVar "expectEqual") (ELit (LString "[]"))) (EApp (EVar "display") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))))
(DTest false "display of a one-element list has no separator" (EApp (EApp (EVar "expectEqual") (ELit (LString "[1]"))) (EApp (EVar "display") (EListLit (ELit (LInt 1))))))
(DTest false "display of a list of strings leaves them unquoted" (EApp (EApp (EVar "expectEqual") (ELit (LString "[a, b]"))) (EApp (EVar "display") (EListLit (ELit (LString "a")) (ELit (LString "b"))))))
(DTest false "display of nested lists" (EApp (EApp (EVar "expectEqual") (ELit (LString "[[1, 2], [], [3]]"))) (EApp (EVar "display") (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit) (EListLit (ELit (LInt 3)))))))
(DTest false "debug of an empty array" (EApp (EApp (EVar "expectEqual") (ELit (LString "[||]"))) (EApp (EVar "debug") (EAnnot (EArrayLit) (TyApp (TyCon "Array") (TyCon "Int"))))))
(DTest false "debug of a one-element array has no separator" (EApp (EApp (EVar "expectEqual") (ELit (LString "[|1|]"))) (EApp (EVar "debug") (EArrayLit (ELit (LInt 1))))))
(DTest false "debug of an array separates elements with a comma and a space" (EApp (EApp (EVar "expectEqual") (ELit (LString "[|1, 2, 3|]"))) (EApp (EVar "debug") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))))
(DTest false "debug of an array of strings quotes them" (EApp (EApp (EVar "expectEqual") (ELit (LString "[|\"a\", \"b\"|]"))) (EApp (EVar "debug") (EArrayLit (ELit (LString "a")) (ELit (LString "b"))))))
(DTest false "display of an empty array" (EApp (EApp (EVar "expectEqual") (ELit (LString "[||]"))) (EApp (EVar "display") (EAnnot (EArrayLit) (TyApp (TyCon "Array") (TyCon "Int"))))))
(DTest false "display of an array of strings leaves them unquoted" (EApp (EApp (EVar "expectEqual") (ELit (LString "[|a, b|]"))) (EApp (EVar "display") (EArrayLit (ELit (LString "a")) (ELit (LString "b"))))))
(DData Private "Shape" () ((variant "Circle" (ConPos (TyCon "Int"))) (variant "Rect" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "Empty" (ConPos))) ())
(DImpl true "Debug" ((TyCon "Shape")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Circle" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Circle ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Rect" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Rect ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "Empty") () (ELit (LString "Empty")))))))
(DTest false "debug of a list of options" (EApp (EApp (EVar "expectEqual") (ELit (LString "[Some 1, None]"))) (EApp (EVar "debug") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None")))))
(DTest false "display of a list of options" (EApp (EApp (EVar "expectEqual") (ELit (LString "[Some 1, None]"))) (EApp (EVar "display") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None")))))
(DTest false "debug of a list of tuples quotes the strings" (EApp (EApp (EVar "expectEqual") (ELit (LString "[(1, \"x\"), (2, \"y\")]"))) (EApp (EVar "debug") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "x"))) (ETuple (ELit (LInt 2)) (ELit (LString "y")))))))
(DTest false "display of a list of tuples leaves the strings unquoted" (EApp (EApp (EVar "expectEqual") (ELit (LString "[(1, x), (2, y)]"))) (EApp (EVar "display") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "x"))) (ETuple (ELit (LInt 2)) (ELit (LString "y")))))))
(DTest false "debug of three levels of nesting" (EApp (EApp (EVar "expectEqual") (ELit (LString "[[Some 1], [], [None, Some 2]]"))) (EApp (EVar "debug") (EListLit (EListLit (EApp (EVar "Some") (ELit (LInt 1)))) (EListLit) (EListLit (EVar "None") (EApp (EVar "Some") (ELit (LInt 2))))))))
(DTest false "debug of an array of tuples" (EApp (EApp (EVar "expectEqual") (ELit (LString "[|(1, 'a'), (2, 'b')|]"))) (EApp (EVar "debug") (EArrayLit (ETuple (ELit (LInt 1)) (ELit (LChar "a"))) (ETuple (ELit (LInt 2)) (ELit (LChar "b")))))))
(DTest false "display of an array of options" (EApp (EApp (EVar "expectEqual") (ELit (LString "[|Some 1, None|]"))) (EApp (EVar "display") (EArrayLit (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None")))))
(DTest false "debug of a list of a derived type" (EApp (EApp (EVar "expectEqual") (ELit (LString "[Circle 3, Rect 1 2, Empty]"))) (EApp (EVar "debug") (EListLit (EApp (EVar "Circle") (ELit (LInt 3))) (EApp (EApp (EVar "Rect") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "Empty")))))
(DTest false "debug of an array of a derived type" (EApp (EApp (EVar "expectEqual") (ELit (LString "[|Circle 3, Rect 1 2, Empty|]"))) (EApp (EVar "debug") (EArrayLit (EApp (EVar "Circle") (ELit (LInt 3))) (EApp (EApp (EVar "Rect") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "Empty")))))
(DTest false "debug of an array of arrays" (EApp (EApp (EVar "expectEqual") (ELit (LString "[[|1, 2|], [||]]"))) (EApp (EVar "debug") (EListLit (EArrayLit (ELit (LInt 1)) (ELit (LInt 2))) (EArrayLit)))))
(DTest false "a string in a hole interpolates its own holes" (EBlock (DoLet false false (PVar "n") (ELit (LInt 2))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "a [b2] c"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a ")) (EApp (EVar "$core.display") (EBinOp "++" (EBinOp "++" (ELit (LString "[b")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "]"))))) (ELit (LString " c")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "1 (2 (3) 2) 1"))) (EBinOp "++" (EBinOp "++" (ELit (LString "1 ")) (EApp (EVar "$core.display") (EBinOp "++" (EBinOp "++" (ELit (LString "(2 ")) (EApp (EVar "$core.display") (ELit (LString "(3)")))) (ELit (LString " 2)"))))) (ELit (LString " 1")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "x y,z w"))) (EBinOp "++" (EBinOp "++" (ELit (LString "x ")) (EApp (EVar "$core.display") (EBinOp "++" (EBinOp "++" (ELit (LString "y")) (EApp (EVar "$core.display") (ELit (LString ",")))) (ELit (LString "z"))))) (ELit (LString " w")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "n=4 m=3"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "n=")) (EApp (EVar "$core.display") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EBinOp "*" (EVar "n") (ELit (LInt 2))))) (ELit (LString ""))))) (ELit (LString " m="))) (EApp (EVar "$core.display") (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (ELit (LString "")))))))))
(DTest false "a triple-quoted string in a hole keeps its own layout" (EBlock (DoLet false false (PVar "inner") (EBinOp "++" (EBinOp "++" (ELit (LString "k ")) (EApp (EVar "$core.display") (EBinOp "++" (EBinOp "++" (ELit (LString "v")) (EApp (EVar "$core.display") (ELit (LInt 1)))) (ELit (LString ""))))) (ELit (LString "\n")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "<k v1\n>"))) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EVar "inner"))) (ELit (LString ">")))))))
(DTest false "indexing a string reads a codepoint" (EApp (EApp (EVar "expectEqual") (ELit (LChar "é"))) (EApp (EApp (EVar "$core.index") (ELit (LString "héllo"))) (ELit (LInt 1)))))
(DTest false "indexing past a multibyte codepoint counts codepoints" (EApp (EApp (EVar "expectEqual") (ELit (LChar "o"))) (EApp (EApp (EVar "$core.index") (ELit (LString "héllo"))) (ELit (LInt 4)))))
(DTest false "indexing the last codepoint of a wide-character string" (EApp (EApp (EVar "expectEqual") (ELit (LChar "語"))) (EApp (EApp (EVar "$core.index") (ELit (LString "日本語"))) (ELit (LInt 2)))))
(DTest false "indexing an ASCII string reads the first and last character" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LChar "a")) (ELit (LChar "f")))) (ETuple (EApp (EApp (EVar "$core.index") (ELit (LString "abcdef"))) (ELit (LInt 0))) (EApp (EApp (EVar "$core.index") (ELit (LString "abcdef"))) (ELit (LInt 5))))))
(DProp false "foldMap over a List monoid agrees with the left-nested reference" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x") (EVar "x")))) (EVar "xs"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "++" (EVar "acc") (EListLit (EVar "x") (EVar "x"))))) (EListLit)) (EVar "xs"))))
(DProp false "foldMap over a String monoid agrees with the left-nested reference" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EVar "foldMap") (ELam ((PVar "x")) (EApp (EVar "display") (EVar "x")))) (EVar "xs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "++" (EVar "acc") (EApp (EVar "display") (EVar "x"))))) (ELit (LString ""))) (EVar "xs"))))
(DTest false "foldMap of an empty list is the monoid identity" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x")))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))))
(DTest false "foldMap applies the function in element order" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x")))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))))
(DTest false "list compare decides on the first differing element" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Lt") (EVar "Gt") (EVar "Eq"))) (ETuple (EApp (EApp (EVar "compare") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 9)))) (EListLit (ELit (LInt 1)) (ELit (LInt 3)))) (EApp (EApp (EVar "compare") (EListLit (ELit (LInt 2)))) (EListLit (ELit (LInt 1)) (ELit (LInt 9)))) (EApp (EApp (EVar "compare") (EListLit (ELit (LInt 4)) (ELit (LInt 4)))) (EListLit (ELit (LInt 4)) (ELit (LInt 4)))))))
(DProp false "list compare is Eq exactly when the lists are equal" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EBinOp "==" (EApp (EApp (EVar "compare") (EVar "xs")) (EVar "ys")) (EVar "Eq")) (EApp (EApp (EVar "eq") (EVar "xs")) (EVar "ys"))))
(DTest false "foldMap over a String monoid concatenates in element order" (EApp (EApp (EVar "expectEqual") (ELit (LString "123"))) (EApp (EApp (EVar "foldMap") (ELam ((PVar "x")) (EApp (EVar "display") (EVar "x")))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))))
(DTest false "foldMap over a list of lists keeps the element order" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EApp (EVar "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x") (EBinOp "+" (EVar "x") (ELit (LInt 1)))))) (EListLit (ELit (LInt 1)) (ELit (LInt 3))))))
(DTest false "filter keeps the elements that satisfy the predicate" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 2)) (ELit (LInt 4)))) (EApp (EApp (EVar "filter") (ELam ((PVar "x")) (EApp (EVar "isEven") (EVar "x")))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))))
(DTest false "filter keeps the order of the surviving elements" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 5)) (ELit (LInt 3)) (ELit (LInt 9)))) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 2))))) (EListLit (ELit (LInt 5)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 0)) (ELit (LInt 9))))))
(DTest false "filter of an empty list is empty" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))))
(DTest false "filter drops every element when none satisfies the predicate" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 10))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))))
(DTest false "xor of True and True is False" (EApp (EVar "expectFalse") (EApp (EApp (EVar "xor") (EVar "True")) (EVar "True"))))
(DTest false "xor of True and False is True" (EApp (EVar "expectTrue") (EApp (EApp (EVar "xor") (EVar "True")) (EVar "False"))))
(DTest false "xor of False and True is True" (EApp (EVar "expectTrue") (EApp (EApp (EVar "xor") (EVar "False")) (EVar "True"))))
(DTest false "xor of False and False is False" (EApp (EVar "expectFalse") (EApp (EApp (EVar "xor") (EVar "False")) (EVar "False"))))
(DTest false "string compare orders by byte, a prefix before what extends it" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Eq") (EVar "Eq") (EVar "Lt") (EVar "Gt") (EVar "Lt") (EVar "Gt") (EVar "Lt") (EVar "Gt") (EVar "Lt") (EVar "Gt") (EVar "Lt") (EVar "Gt"))) (EListLit (EApp (EApp (EVar "compare") (ELit (LString ""))) (ELit (LString ""))) (EApp (EApp (EVar "compare") (ELit (LString "abc"))) (ELit (LString "abc"))) (EApp (EApp (EVar "compare") (ELit (LString ""))) (ELit (LString "a"))) (EApp (EApp (EVar "compare") (ELit (LString "a"))) (ELit (LString ""))) (EApp (EApp (EVar "compare") (ELit (LString "ab"))) (ELit (LString "abc"))) (EApp (EApp (EVar "compare") (ELit (LString "abc"))) (ELit (LString "ab"))) (EApp (EApp (EVar "compare") (ELit (LString "abc"))) (ELit (LString "abd"))) (EApp (EApp (EVar "compare") (ELit (LString "b"))) (ELit (LString "abc"))) (EApp (EApp (EVar "compare") (ELit (LString "Z"))) (ELit (LString "a"))) (EApp (EApp (EVar "compare") (ELit (LString "é"))) (ELit (LString "z"))) (EApp (EApp (EVar "compare") (ELit (LString "z"))) (ELit (LString "é"))) (EApp (EApp (EVar "compare") (ELit (LString "😀"))) (ELit (LString "é"))))))
(DProp false "string compare agrees with the comparison operators" ((pp "a" (TyCon "String")) (pp "b" (TyCon "String"))) (EMatch (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b")) (arm (PCon "Lt") () (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "a") (EVar "b")) (EApp (EVar "not") (EBinOp ">" (EVar "a") (EVar "b")))) (EBinOp "/=" (EVar "a") (EVar "b")))) (arm (PCon "Gt") () (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "a") (EVar "b")) (EApp (EVar "not") (EBinOp "<" (EVar "a") (EVar "b")))) (EBinOp "/=" (EVar "a") (EVar "b")))) (arm (PCon "Eq") () (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EApp (EVar "not") (EBinOp "<" (EVar "a") (EVar "b")))) (EApp (EVar "not") (EBinOp ">" (EVar "a") (EVar "b")))))))
(DProp false "string compare of a shared first character agrees with the operators" ((pp "a" (TyCon "String")) (pp "b" (TyCon "String"))) (EMatch (EApp (EApp (EVar "compare") (EBinOp "++" (ELit (LString "k")) (EVar "a"))) (EBinOp "++" (ELit (LString "k")) (EVar "b"))) (arm (PCon "Lt") () (EBinOp "<" (EVar "a") (EVar "b"))) (arm (PCon "Gt") () (EBinOp ">" (EVar "a") (EVar "b"))) (arm (PCon "Eq") () (EBinOp "==" (EVar "a") (EVar "b")))))
(DTest false "string compare is the order of the code points at every length" (EBlock (DoLet false false (PVar "texts") (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "shared")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "rest")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "replicate") (EVar "shared")) (ELit (LChar "k"))) (EListLit (EVar "c"))) (EVar "rest")))) (EListLit (ELit (LChar "a")) (ELit (LChar "b")) (ELit (LChar "")) (ELit (LChar "é")) (ELit (LChar "中")) (ELit (LChar "😀")))))) (EListLit (EListLit) (EListLit (ELit (LChar "z"))) (EApp (EApp (EVar "replicate") (ELit (LInt 9))) (ELit (LChar "q"))))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 18)) true)) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "replicate") (EVar "n")) (ELit (LChar "k"))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 18)) true)))) (DoLet false false (PVar "keyed") (EApp (EApp (EVar "map") (ELam ((PVar "cs")) (ETuple (EApp (EVar "fromChars") (EVar "cs")) (EApp (EApp (EVar "map") (EVar "charCode")) (EVar "cs"))))) (EVar "texts"))) (DoLet false false (PVar "wrong") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "a") (PVar "codesA"))) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "b") (PVar "codesB"))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "compare") (EVar "codesA")) (EVar "codesB"))) (EBinOp "==" (EBinOp "<" (EVar "a") (EVar "b")) (EBinOp "<" (EVar "codesA") (EVar "codesB")))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "a") (EVar "b")))))) (EVar "keyed")))) (EVar "keyed"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "wrong")))))
(DTest false "pair compare decides on the first field" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Lt") (EVar "Gt"))) (EListLit (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 9)))) (ETuple (ELit (LInt 2)) (ELit (LInt 0)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 3)) (ELit (LInt 0)))) (ETuple (ELit (LInt 2)) (ELit (LInt 9)))))))
(DTest false "pair compare falls through to the second field on a tie" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Lt") (EVar "Gt") (EVar "Eq"))) (EListLit (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 2)))) (ETuple (ELit (LInt 1)) (ELit (LInt 3)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 3)))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 2)))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)))))))
(DTest false "triple compare decides on each field in turn" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Lt") (EVar "Lt") (EVar "Gt") (EVar "Eq"))) (EListLit (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)))) (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 9)))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "quadruple compare decides on each field in turn" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Lt") (EVar "Lt") (EVar "Lt") (EVar "Gt") (EVar "Eq"))) (EListLit (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)) (ELit (LInt 9)))) (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "quintuple compare decides on each field in turn" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Lt") (EVar "Lt") (EVar "Lt") (EVar "Lt") (EVar "Gt") (EVar "Eq"))) (EListLit (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)) (ELit (LInt 9)) (ELit (LInt 9)))) (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)) (ELit (LInt 9)))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "tuple compare returns Gt from an earlier field" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Gt") (EVar "Gt") (EVar "Gt") (EVar "Gt") (EVar "Gt") (EVar "Gt") (EVar "Gt") (EVar "Gt"))) (EListLit (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)))) (ETuple (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (ETuple (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)) (ELit (LInt 9)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (ETuple (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)) (ELit (LInt 9)) (ELit (LInt 9)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)) (ELit (LInt 9)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)))) (EApp (EApp (EVar "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)))))))
(DTest false "intToString renders zero, single digits, carries and negatives" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "0")) (ELit (LString "1")) (ELit (LString "-1")) (ELit (LString "9")) (ELit (LString "10")) (ELit (LString "99")) (ELit (LString "100")) (ELit (LString "-100")))) (EListLit (EApp (EVar "intToString") (ELit (LInt 0))) (EApp (EVar "intToString") (ELit (LInt 1))) (EApp (EVar "intToString") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "intToString") (ELit (LInt 9))) (EApp (EVar "intToString") (ELit (LInt 10))) (EApp (EVar "intToString") (ELit (LInt 99))) (EApp (EVar "intToString") (ELit (LInt 100))) (EApp (EVar "intToString") (EUnOp "-" (ELit (LInt 100)))))))
(DTest false "intToString renders the Int bounds and a large value exactly" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "4611686018427387903")) (ELit (LString "-4611686018427387904")) (ELit (LString "1234567890123")))) (EListLit (EApp (EVar "intToString") (ELit (LInt 4611686018427387903))) (EApp (EVar "intToString") (ELit (LInt -4611686018427387904))) (EApp (EVar "intToString") (ELit (LInt 1234567890123))))))
(DTest false "intToString cell reports its byte length as its codepoint count" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 20)) (ELit (LInt 3)))) (EListLit (EApp (EVar "stringLength") (EApp (EVar "intToString") (ELit (LInt 7)))) (EApp (EVar "stringLength") (EApp (EVar "intToString") (ELit (LInt -4611686018427387904)))) (EApp (EVar "stringLength") (EBinOp "++" (EApp (EVar "intToString") (EUnOp "-" (ELit (LInt 1)))) (ELit (LString "x")))))))
(DTest false "floatToString renders the canonical lexeme" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "0.5")) (ELit (LString "100.0")) (ELit (LString "-2.5")) (ELit (LString "1e-07")) (ELit (LString "1e+20")))) (EListLit (EApp (EVar "floatToString") (ELit (LFloat 0.5))) (EApp (EVar "floatToString") (ELit (LFloat 100.0))) (EApp (EVar "floatToString") (EUnOp "-" (ELit (LFloat 2.5)))) (EApp (EVar "floatToString") (ELit (LFloat 1e-07))) (EApp (EVar "floatToString") (ELit (LFloat 1e+20))))))
(DTest false "optionOrElse does not call the fallback for Some" (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EApp (EVar "optionOrElse") (ELam ((PVar "u")) (EApp (EVar "panic") (ELit (LString "fallback ran"))))) (EApp (EVar "Some") (ELit (LInt 1))))))
(DTest false "optionOrElse calls the fallback once for None" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "v") (EApp (EApp (EVar "optionOrElse") (ELam ((PVar "u")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1)))) (ELam ((PVar "x")) (ELit (LInt 7)))))) (EVar "None"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 7)) (ELit (LInt 1)))) (ETuple (EVar "v") (EUnOp "!" (EVar "calls")))))))
(DTest false "resultOrElse does not call the fallback for Ok" (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EApp (EVar "resultOrElse") (ELam ((PVar "e")) (EApp (EVar "panic") (ELit (LString "fallback ran"))))) (EAnnot (EApp (EVar "Ok") (ELit (LInt 1))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))
(DTest false "resultOrElse calls the fallback once with the error for Err" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "v") (EApp (EApp (EVar "resultOrElse") (ELam ((PVar "e")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1)))) (ELam ((PVar "x")) (EApp (EVar "stringLength") (EVar "e")))))) (EApp (EVar "Err") (ELit (LString "boom"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 4)) (ELit (LInt 1)))) (ETuple (EVar "v") (EUnOp "!" (EVar "calls")))))))
(DTest false "orElseWith on Some does not call the fallback" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EVar "orElseWith") (EApp (EVar "Some") (ELit (LInt 1)))) (ELam ((PVar "u")) (EApp (EVar "panic") (ELit (LString "fallback ran")))))))
(DTest false "orElseWith on None calls the fallback once" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "v") (EApp (EApp (EVar "orElseWith") (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyCon "Int")))) (ELam ((PVar "u")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1)))) (ELam ((PVar "x")) (EApp (EVar "Some") (ELit (LInt 7)))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 7))) (ELit (LInt 1)))) (ETuple (EVar "v") (EUnOp "!" (EVar "calls")))))))
(DTest false "orElseWith on List appends the fallback" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "orElseWith") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (ELam ((PVar "u")) (EListLit (ELit (LInt 3)))))))
(DTypeSig false "countedAny" (TyConstrained ((cstr "Foldable" (TyVar "t"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyVar "t") (TyCon "Int")) (TyTuple (TyCon "Bool") (TyCon "Int"))))))
(DFunDef false "countedAny" ((PVar "target") (PVar "xs")) (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "r") (EApp (EApp (EVar "any") (ELam ((PVar "x")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1)))) (ELam ((PVar "u")) (EBinOp "==" (EVar "x") (EVar "target")))))) (EVar "xs"))) (DoExpr (ETuple (EVar "r") (EUnOp "!" (EVar "calls"))))))
(DTypeSig false "countedAll" (TyConstrained ((cstr "Foldable" (TyVar "t"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyVar "t") (TyCon "Int")) (TyTuple (TyCon "Bool") (TyCon "Int"))))))
(DFunDef false "countedAll" ((PVar "limit") (PVar "xs")) (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "r") (EApp (EApp (EVar "all") (ELam ((PVar "x")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1)))) (ELam ((PVar "u")) (EBinOp "<" (EVar "x") (EVar "limit")))))) (EVar "xs"))) (DoExpr (ETuple (EVar "r") (EUnOp "!" (EVar "calls"))))))
(DTypeSig false "countedFindWith" (TyFun (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyApp (TyVar "t") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyVar "t") (TyCon "Int")) (TyTuple (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Int"))))))
(DFunDef false "countedFindWith" ((PVar "searcher") (PVar "target") (PVar "xs")) (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "r") (EApp (EApp (EVar "searcher") (ELam ((PVar "x")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1)))) (ELam ((PVar "u")) (EBinOp "==" (EVar "x") (EVar "target")))))) (EVar "xs"))) (DoExpr (ETuple (EVar "r") (EUnOp "!" (EVar "calls"))))))
(DTypeSig false "countedFind" (TyConstrained ((cstr "Foldable" (TyVar "t"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyVar "t") (TyCon "Int")) (TyTuple (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Int"))))))
(DFunDef false "countedFind" ((PVar "target") (PVar "xs")) (EApp (EApp (EApp (EVar "countedFindWith") (EVar "find")) (EVar "target")) (EVar "xs")))
(DTypeSig false "tenList" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "tenList" () (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 10))))
(DTypeSig false "tenArray" (TyApp (TyCon "Array") (TyCon "Int")))
(DFunDef false "tenArray" () (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 10))))
(DTypeSig false "probeTargets" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "probeTargets" () (EListLit (ELit (LInt 1)) (ELit (LInt 5)) (ELit (LInt 10)) (ELit (LInt 99))))
(DTypeSig false "expectOnBoth" (TyConstrained ((cstr "Eq" (TyVar "r")) (cstr "Debug" (TyVar "r"))) (TyFun (TyApp (TyCon "List") (TyVar "r")) (TyFun (TyApp (TyCon "List") (TyVar "r")) (TyFun (TyApp (TyCon "List") (TyVar "r")) (TyCon "Expectation"))))))
(DFunDef false "expectOnBoth" ((PVar "expected") (PVar "viaList") (PVar "viaArray")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "expected")) (EVar "viaList")) (EApp (EApp (EVar "expectEqual") (EVar "expected")) (EVar "viaArray")))))
(DTest false "any stops at the hit and runs n times on a miss" (EApp (EApp (EApp (EVar "expectOnBoth") (EListLit (ETuple (EVar "True") (ELit (LInt 1))) (ETuple (EVar "True") (ELit (LInt 5))) (ETuple (EVar "True") (ELit (LInt 10))) (ETuple (EVar "False") (ELit (LInt 10))))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "countedAny") (EVar "n")) (EVar "tenList")))) (EVar "probeTargets"))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "countedAny") (EVar "n")) (EVar "tenArray")))) (EVar "probeTargets"))))
(DTest false "all stops at the first failure and runs n times on success" (EApp (EApp (EApp (EVar "expectOnBoth") (EListLit (ETuple (EVar "False") (ELit (LInt 1))) (ETuple (EVar "False") (ELit (LInt 5))) (ETuple (EVar "False") (ELit (LInt 10))) (ETuple (EVar "True") (ELit (LInt 10))))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "countedAll") (EVar "n")) (EVar "tenList")))) (EVar "probeTargets"))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "countedAll") (EVar "n")) (EVar "tenArray")))) (EVar "probeTargets"))))
(DTest false "find returns the first hit and stops there" (EApp (EApp (EApp (EVar "expectOnBoth") (EListLit (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (ELit (LInt 1))) (ETuple (EApp (EVar "Some") (ELit (LInt 5))) (ELit (LInt 5))) (ETuple (EApp (EVar "Some") (ELit (LInt 10))) (ELit (LInt 10))) (ETuple (EVar "None") (ELit (LInt 10))))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "countedFind") (EVar "n")) (EVar "tenList")))) (EVar "probeTargets"))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "countedFind") (EVar "n")) (EVar "tenArray")))) (EVar "probeTargets"))))
(DTest false "find returns the first of several matches" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 4)))) (EApp (EApp (EVar "find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 3))))) (EListLit (ELit (LInt 1)) (ELit (LInt 4)) (ELit (LInt 9))))))
(DTypeSig false "countedArrayFind" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyTuple (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Int")))))
(DFunDef false "countedArrayFind" ((PVar "target") (PVar "xs")) (EApp (EApp (EApp (EVar "countedFindWith") (EVar "A.find")) (EVar "target")) (EVar "xs")))
(DTest false "array find returns the first hit and stops there" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (ELit (LInt 1))) (ETuple (EApp (EVar "Some") (ELit (LInt 5))) (ELit (LInt 5))) (ETuple (EApp (EVar "Some") (ELit (LInt 10))) (ELit (LInt 10))) (ETuple (EVar "None") (ELit (LInt 10))))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "countedArrayFind") (EVar "n")) (EVar "tenArray")))) (EVar "probeTargets"))))
(DTest false "array find on an empty array and with several matches" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 4))))) (ETuple (EApp (EApp (EVar "A.find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EAnnot (EArrayLit) (TyApp (TyCon "Array") (TyCon "Int")))) (EApp (EApp (EVar "A.find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 3))))) (EArrayLit (ELit (LInt 1)) (ELit (LInt 4)) (ELit (LInt 9)))))))
(DTest false "elem on a list finds early, middle, late and misses" (EBlock (DoLet false false (PVar "xs") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 10)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "True") (EVar "True") (EVar "True") (EVar "False"))) (EListLit (EApp (EApp (EVar "elem") (ELit (LInt 1))) (EVar "xs")) (EApp (EApp (EVar "elem") (ELit (LInt 5))) (EVar "xs")) (EApp (EApp (EVar "elem") (ELit (LInt 10))) (EVar "xs")) (EApp (EApp (EVar "elem") (ELit (LInt 99))) (EVar "xs")))))))
(DTest false "elem on an array finds early, middle, late and misses" (EBlock (DoLet false false (PVar "xs") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 10)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "True") (EVar "True") (EVar "True") (EVar "False"))) (EListLit (EApp (EApp (EVar "elem") (ELit (LInt 1))) (EVar "xs")) (EApp (EApp (EVar "elem") (ELit (LInt 5))) (EVar "xs")) (EApp (EApp (EVar "elem") (ELit (LInt 10))) (EVar "xs")) (EApp (EApp (EVar "elem") (ELit (LInt 99))) (EVar "xs")))))))
(DTest false "any, all, elem and find on empty containers" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EVar "True") (EVar "False") (EVar "None"))) (ETuple (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EAnnot (EArrayLit) (TyApp (TyCon "Array") (TyCon "Int")))) (EApp (EApp (EVar "elem") (ELit (LInt 1))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EAnnot (EArrayLit) (TyApp (TyCon "Array") (TyCon "Int")))))))
(DTest false "foldUntil on a list breaks with the payload and skips the rest" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "step") (ELam ((PVar "acc") (PVar "x")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1)))) (ELam ((PVar "u")) (EIf (EBinOp ">" (EVar "x") (ELit (LInt 2))) (EApp (EVar "Break") (EBinOp "*" (EVar "acc") (ELit (LInt 100)))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 300)) (ELit (LInt 3)))) (ETuple (EApp (EApp (EApp (EVar "foldUntil") (EVar "step")) (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EUnOp "!" (EVar "calls")))))))
(DTest false "foldUntil on an array that never breaks folds everything" (EApp (EApp (EVar "expectEqual") (ELit (LInt 10))) (EApp (EApp (EApp (EVar "foldUntil") (ELam ((PVar "acc") (PVar "x")) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x"))))) (ELit (LInt 0))) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))))
(DTest false "foldUntil default on Option and Result" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 7)) (ELit (LInt 3)) (ELit (LInt 0)))) (ETuple (EApp (EApp (EApp (EVar "foldUntil") (ELam ((PVar "acc") (PVar "x")) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x"))))) (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EApp (EApp (EVar "foldUntil") (ELam ((PVar "acc") (PVar "x")) (EApp (EVar "Break") (EBinOp "+" (EVar "acc") (EVar "x"))))) (ELit (LInt 0))) (EAnnot (EApp (EVar "Ok") (ELit (LInt 3))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))) (EApp (EApp (EApp (EVar "foldUntil") (ELam ((PVar "acc") (PVar "x")) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x"))))) (ELit (LInt 0))) (EAnnot (EApp (EVar "Err") (ELit (LString "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))))
(DTest false "foldUntil default on a Map stops early" (EBlock (DoLet false false (PVar "m") (EAnnot (EHeadAnnot (EApp (EVar "$core.fromEntries") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))))) (TyApp (TyApp (TyCon "Map") (TyVar "_k")) (TyVar "_v"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 30))) (EApp (EApp (EApp (EVar "foldUntil") (ELam ((PVar "acc") (PVar "x")) (EIf (EBinOp ">=" (EBinOp "+" (EVar "acc") (EVar "x")) (ELit (LInt 30))) (EApp (EVar "Break") (EBinOp "+" (EVar "acc") (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))) (ELit (LInt 0))) (EVar "m"))))))
(DTest false "List andThen concatenates in order" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 10)) (ELit (LInt 2)) (ELit (LInt 20)) (ELit (LInt 3)) (ELit (LInt 30))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))) (EListLit (ELit (LInt 1)) (ELit (LInt 3))) (EListLit (ELit (LInt 7)) (ELit (LInt 8))))) (ETuple (EApp (EApp (EVar "andThen") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (ELam ((PVar "x")) (EListLit (EVar "x") (EBinOp "*" (EVar "x") (ELit (LInt 10)))))) (EApp (EApp (EVar "andThen") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (ELam ((PVar "x")) (EListLit (EVar "x")))) (EApp (EApp (EVar "andThen") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (ELam ((PVar "x")) (EIf (EApp (EVar "isEven") (EVar "x")) (EListLit) (EListLit (EVar "x"))))) (EApp (EApp (EVar "andThen") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (ELam ((PVar "x")) (EIf (EBinOp "==" (EVar "x") (ELit (LInt 1))) (EListLit (ELit (LInt 7)) (ELit (LInt 8))) (EListLit)))))))
(DTest false "List andThen calls f once per element, left to right" (EBlock (DoLet false false (PVar "log") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EVar "andThen") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (ELam ((PVar "x")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "log")))) (ELam ((PVar "u")) (EListLit (EVar "x") (EVar "x"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 3))) (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))) (ETuple (EVar "out") (EUnOp "!" (EVar "log")))))))
(DTest false "ControlFlow compares, renders and hashes by constructor and payload" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Continue") (ELit (LInt 1)))) (EApp (EVar "Continue") (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EVar "compare") (EApp (EVar "Continue") (ELit (LInt 9)))) (EApp (EVar "Break") (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Break 2"))) (EApp (EVar "debug") (EApp (EVar "Break") (ELit (LInt 2))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hash") (EApp (EVar "Continue") (ELit (LInt 3))))) (EApp (EVar "hash") (EApp (EVar "Continue") (ELit (LInt 3))))))))
(DTest false "bestEffort discards an Err and an Ok alike" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit LUnit)) (EApp (EApp (EVar "bestEffort") (ELit (LString "gone already"))) (EAnnot (EApp (EVar "Err") (ELit (LString "ENOENT"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))) (EApp (EApp (EVar "expectEqual") (ELit LUnit)) (EApp (EApp (EVar "bestEffort") (ELit (LString "unused"))) (EAnnot (EApp (EVar "Ok") (ELit (LInt 1))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))))
(DTest false "Bounded Bool limits" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EAnnot (EVar "minBound") (TyCon "Bool"))) (EApp (EVar "expectTrue") (EAnnot (EVar "maxBound") (TyCon "Bool"))))))
(DTest false "Bounded Ordering limits" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EAnnot (EVar "minBound") (TyCon "Ordering"))) (EApp (EApp (EVar "expectEqual") (EVar "Gt")) (EAnnot (EVar "maxBound") (TyCon "Ordering"))) (EApp (EVar "expectTrue") (EBinOp "<=" (EAnnot (EVar "minBound") (TyCon "Ordering")) (EAnnot (EVar "maxBound") (TyCon "Ordering")))))))
(DProp false "Option append is associative" ((pp "a" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int")))) (pp "b" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int")))) (pp "c" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int"))))) (EBinOp "==" (EBinOp "++" (EBinOp "++" (EVar "a") (EVar "b")) (EVar "c")) (EBinOp "++" (EVar "a") (EBinOp "++" (EVar "b") (EVar "c")))))
(DProp false "None is the left identity of Option append" ((pp "a" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int"))))) (EBinOp "==" (EBinOp "++" (EAnnot (EVar "empty") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int")))) (EVar "a")) (EVar "a")))
(DProp false "None is the right identity of Option append" ((pp "a" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int"))))) (EBinOp "==" (EBinOp "++" (EVar "a") (EAnnot (EVar "empty") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int"))))) (EVar "a")))
(DTest false "Option append lifts the payload append and skips None" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EBinOp "++" (EBinOp "++" (EApp (EVar "Some") (EListLit (ELit (LInt 1)))) (EVar "None")) (EApp (EVar "Some") (EListLit (ELit (LInt 2)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "ab")))) (EBinOp "++" (EApp (EVar "Some") (ELit (LString "a"))) (EApp (EVar "Some") (ELit (LString "b"))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyCon "String")))) (EBinOp "++" (EVar "None") (EVar "None"))))))
(DTest false "traverse over arrays collects, fails on the first None, and keeps empty empty" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EArrayLit))) (EApp (EApp (EVar "traverse") (ELam ((PVar "x")) (EApp (EVar "Some") (EVar "x")))) (EAnnot (EArrayLit) (TyApp (TyCon "Array") (TyCon "Int"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EArrayLit (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 6))))) (EApp (EApp (EVar "traverse") (ELam ((PVar "x")) (EApp (EVar "Some") (EBinOp "*" (EVar "x") (ELit (LInt 2)))))) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyApp (TyCon "Array") (TyCon "Int"))))) (EApp (EApp (EVar "traverse") (ELam ((PVar "x")) (EIf (EBinOp ">" (EVar "x") (ELit (LInt 0))) (EApp (EVar "Some") (EVar "x")) (EVar "None")))) (EArrayLit (ELit (LInt 1)) (EUnOp "-" (ELit (LInt 2))) (ELit (LInt 3))))))))
(DTest false "traverse over an array returns the first Err" (EApp (EApp (EVar "expectEqual") (EAnnot (EApp (EVar "Err") (ELit (LInt 2))) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyApp (TyCon "Array") (TyCon "Int"))))) (EApp (EApp (EVar "traverse") (ELam ((PVar "x")) (EIf (EBinOp ">" (EVar "x") (ELit (LInt 1))) (EApp (EVar "Err") (EVar "x")) (EApp (EVar "Ok") (EVar "x"))))) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))))
(DTest false "sequence over an array of Some and of Ok" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "sequence") (EArrayLit (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 2)))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyApp (TyCon "Array") (TyCon "Int"))))) (EApp (EVar "sequence") (EArrayLit (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EApp (EVar "Err") (ELit (LString "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Array") (TyCon "Int"))))) (EApp (EVar "sequence") (EArrayLit (EApp (EVar "Ok") (ELit (LInt 1))) (EApp (EVar "Err") (ELit (LString "e"))) (EApp (EVar "Ok") (ELit (LInt 3)))))))))
(DTest false "traverse over an array visits elements in index order" (EBlock (DoLet false false (PVar "log") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EVar "traverse") (ELam ((PVar "x")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "log")))) (ELam ((PVar "u")) (EApp (EVar "Some") (EVar "x")))))) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))) (ETuple (EVar "out") (EUnOp "!" (EVar "log")))))))
(DTest false "traverse over 6000 elements agrees on Array and List" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 6000)) true)) (DoLet false false (PVar "onArray") (EApp (EApp (EVar "map") (EVar "arrayLength")) (EApp (EApp (EVar "traverse") (EVar "Some")) (EApp (EVar "arrayFromList") (EVar "xs"))))) (DoLet false false (PVar "onList") (EApp (EApp (EVar "map") (EVar "length")) (EApp (EApp (EVar "traverse") (EVar "Some")) (EVar "xs")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 6000))) (EApp (EVar "Some") (ELit (LInt 6000))))) (ETuple (EVar "onArray") (EVar "onList"))))))
(DTest false "traverse over 5000 elements in Result and sequence over Option keep every element" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EAnnot (EApp (EVar "Ok") (ERangeList (ELit (LInt 1)) (ELit (LInt 5000)) true)) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EApp (EVar "traverse") (ELam ((PVar "x")) (EApp (EVar "Ok") (EVar "x")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 5000)) true))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERangeList (ELit (LInt 1)) (ELit (LInt 5000)) true))) (EApp (EVar "sequence") (EApp (EApp (EVar "map") (EVar "Some")) (ERangeList (ELit (LInt 1)) (ELit (LInt 5000)) true)))))))
(DTest false "foldRight applies f to the last element first" (EBlock (DoLet false false (PVar "log") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "log")))) (ELam ((PVar "u")) (EBinOp "+" (EVar "acc") (EVar "x")))))) (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 10)) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (ETuple (EVar "out") (EUnOp "!" (EVar "log")))))))
(DTest false "foldRight past the 1024-element renderer chunk applies f last element first" (EBlock (DoLet false false (PVar "log") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "log")))) (ELam ((PVar "u")) (EBinOp "+" (EVar "acc") (ELit (LInt 1))))))) (ELit (LInt 0))) (ERangeList (ELit (LInt 1)) (ELit (LInt 2500)) true))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 2500))) (EVar "out")) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 2500)) true)) (EUnOp "!" (EVar "log"))))))))
(DTest false "traverse applies f left to right" (EBlock (DoLet false false (PVar "log") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EVar "traverse") (ELam ((PVar "x")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "log")))) (ELam ((PVar "u")) (EApp (EVar "Some") (EBinOp "*" (EVar "x") (ELit (LInt 2)))))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EListLit (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 6)))) (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))) (ETuple (EVar "out") (EUnOp "!" (EVar "log")))))))
(DTest false "traverse stops calling f after the first None" (EBlock (DoLet false false (PVar "log") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EVar "traverse") (ELam ((PVar "x")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "log")))) (ELam ((PVar "u")) (EIf (EBinOp ">" (EVar "x") (ELit (LInt 1))) (EVar "None") (EApp (EVar "Some") (EVar "x"))))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int")))) (EListLit (ELit (LInt 2)) (ELit (LInt 1))))) (ETuple (EVar "out") (EUnOp "!" (EVar "log")))))))
(DTest false "traverse in the List monad orders results with the first element outermost" (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 20))) (EListLit (ELit (LInt 10)) (ELit (LInt 2))) (EListLit (ELit (LInt 10)) (ELit (LInt 20))))) (EApp (EApp (EVar "traverse") (ELam ((PVar "x")) (EListLit (EVar "x") (EBinOp "*" (EVar "x") (ELit (LInt 10)))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))))
(DTest false "traverse over 2500 elements applies f left to right" (EBlock (DoLet false false (PVar "log") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EVar "traverse") (ELam ((PVar "x")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "log")))) (ELam ((PVar "u")) (EApp (EVar "Some") (EVar "x")))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 2500)) true))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERangeList (ELit (LInt 1)) (ELit (LInt 2500)) true))) (EVar "out")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "reverse") (ERangeList (ELit (LInt 1)) (ELit (LInt 2500)) true))) (EUnOp "!" (EVar "log"))))))))
(DTest false "traverse over Result returns the first Err of a long list" (EApp (EApp (EVar "expectEqual") (EAnnot (EApp (EVar "Err") (ELit (LInt 1500))) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EApp (EVar "traverse") (ELam ((PVar "x")) (EIf (EBinOp ">=" (EVar "x") (ELit (LInt 1500))) (EApp (EVar "Err") (EVar "x")) (EApp (EVar "Ok") (EVar "x"))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 2500)) true))))
(DData Private "LongBox" () ((variant "LongBox" (ConPos (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DImpl true "Debug" ((TyCon "LongBox")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LongBox" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "LongBox ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "numbersJoined" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "numbersJoined" ((PVar "n")) (EApp (EApp (EVar "stringJoin") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "intToString")) (ERangeList (ELit (LInt 1)) (EVar "n") true))))
(DTypeSig false "bracketed" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "bracketed" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "numbersJoined") (EVar "n")))) (ELit (LString "]"))))
(DTypeSig false "chunkSizes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "chunkSizes" () (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 1023)) (ELit (LInt 1024)) (ELit (LInt 1025)) (ELit (LInt 1026)) (ELit (LInt 2047)) (ELit (LInt 2048)) (ELit (LInt 2049)) (ELit (LInt 2050)) (ELit (LInt 3073))))
(DTest false "debug of a 20000-element list matches the joined reference" (EApp (EApp (EVar "expectEqual") (EApp (EVar "bracketed") (ELit (LInt 20000)))) (EApp (EVar "debug") (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true))))
(DTest false "display of a 20000-element list matches the joined reference" (EApp (EApp (EVar "expectEqual") (EApp (EVar "bracketed") (ELit (LInt 20000)))) (EApp (EVar "display") (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true))))
(DTest false "debug and display of lists around the 1024-element chunk boundary match the joined reference" (EBlock (DoLet false false (PVar "wrong") (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EBinOp "||" (EBinOp "/=" (EApp (EVar "debug") (ERangeList (ELit (LInt 1)) (EVar "n") true)) (EApp (EVar "bracketed") (EVar "n"))) (EBinOp "/=" (EApp (EVar "display") (ERangeList (ELit (LInt 1)) (EVar "n") true)) (EApp (EVar "bracketed") (EVar "n")))))) (EVar "chunkSizes"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "wrong")))))
(DTest false "debug of a list of strings across a chunk boundary matches the joined reference" (EBlock (DoLet false false (PVar "words") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "w")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 2100)) true))) (DoLet false false (PVar "quoted") (EApp (EApp (EVar "map") (ELam ((PVar "w")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"")) (EVar "w") (ELit (LString "\"")))))) (EVar "words"))) (DoLet false false (PVar "want") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "stringJoin") (ELit (LString ", "))) (EVar "quoted")) (ELit (LString "]"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "want")) (EApp (EVar "debug") (EVar "words"))))))
(DTest false "debug of Some, Ok and Err around a 20000-element list leaves the list bare" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true)) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "Some ")) (EApp (EVar "$core.display") (EApp (EVar "bracketed") (ELit (LInt 20000))))) (ELit (LString "")))) (EApp (EVar "debug") (EApp (EVar "Some") (EVar "xs")))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "Ok ")) (EApp (EVar "$core.display") (EApp (EVar "bracketed") (ELit (LInt 20000))))) (ELit (LString "")))) (EApp (EVar "debug") (EAnnot (EApp (EVar "Ok") (EVar "xs")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "Err ")) (EApp (EVar "$core.display") (EApp (EVar "bracketed") (ELit (LInt 20000))))) (ELit (LString "")))) (EApp (EVar "debug") (EAnnot (EApp (EVar "Err") (EVar "xs")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "String"))))))))))
(DTest false "debug of a pair and of a derived constructor around a 20000-element list" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true)) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "bracketed") (ELit (LInt 20000))))) (ELit (LString ", 1)")))) (EApp (EVar "debug") (ETuple (EVar "xs") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "LongBox ")) (EApp (EVar "$core.display") (EApp (EVar "bracketed") (ELit (LInt 20000))))) (ELit (LString "")))) (EApp (EVar "debug") (EApp (EVar "LongBox") (EVar "xs")))))))))
(DTest false "foldRight over 20000 elements folds from the right" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 200010000))) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "+" (EVar "acc") (EVar "x")))) (ELit (LInt 0))) (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true)) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true))) (EApp (EApp (EVar "expectEqual") (ELit (LString "123"))) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "++" (EApp (EVar "intToString") (EVar "x")) (EVar "acc")))) (ELit (LString ""))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 2))) (EVar "x")))) (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1))))))))
(DTest false "shrink of a Result shrinks the side it holds" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (ELit (LInt 0))) (EApp (EVar "Ok") (ELit (LInt 2))))) (EApp (EVar "shrink") (EAnnot (EApp (EVar "Ok") (ELit (LInt 4))) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "Int"))))) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Err") (ELit (LInt 0))) (EApp (EVar "Err") (ELit (LInt 3))))) (EApp (EVar "shrink") (EAnnot (EApp (EVar "Err") (ELit (LInt 6))) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "Int"))))))))
(DTest false "shrink of a pair shrinks one component at a time, leftmost first" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 6))) (ETuple (ELit (LInt 2)) (ELit (LInt 6))) (ETuple (ELit (LInt 4)) (ELit (LInt 0))) (ETuple (ELit (LInt 4)) (ELit (LInt 3))))) (EApp (EVar "shrink") (ETuple (EAnnot (ELit (LInt 4)) (TyCon "Int")) (EAnnot (ELit (LInt 6)) (TyCon "Int"))))))
(DTest false "shrink of a 5-tuple shrinks one component at a time, leftmost first" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 6)) (ELit (LInt 0)) (ELit (LInt 2))) (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 6)) (ELit (LInt 0)) (ELit (LInt 2))) (ETuple (ELit (LInt 4)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 2))) (ETuple (ELit (LInt 4)) (ELit (LInt 0)) (ELit (LInt 3)) (ELit (LInt 0)) (ELit (LInt 2))) (ETuple (ELit (LInt 4)) (ELit (LInt 0)) (ELit (LInt 6)) (ELit (LInt 0)) (ELit (LInt 0))) (ETuple (ELit (LInt 4)) (ELit (LInt 0)) (ELit (LInt 6)) (ELit (LInt 0)) (ELit (LInt 1))))) (EApp (EVar "shrink") (ETuple (EAnnot (ELit (LInt 4)) (TyCon "Int")) (EAnnot (ELit (LInt 0)) (TyCon "Int")) (EAnnot (ELit (LInt 6)) (TyCon "Int")) (EAnnot (ELit (LInt 0)) (TyCon "Int")) (EAnnot (ELit (LInt 2)) (TyCon "Int"))))))
(DData Private "P" () ((variant "P" (ConPos (TyTuple (TyCon "Int") (TyCon "Bool")) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "Int")) (TyApp (TyCon "Array") (TyCon "Int"))))) ())
(DImpl false "Arbitrary" ((TyCon "P")) () ((im "arbitrary" ((PLit LUnit)) (EBlock (DoLet false false (PVar "t") (EApp (EVar "arbitrary") (ELit LUnit))) (DoLet false false (PVar "r") (EApp (EVar "arbitrary") (ELit LUnit))) (DoLet false false (PVar "a") (EApp (EVar "arbitrary") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "P") (EVar "t")) (EVar "r")) (EVar "a")))))))
(DTypeSig false "withinBounds" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "withinBounds" ((PVar "n")) (EBinOp "&&" (EBinOp ">=" (EVar "n") (EUnOp "-" (ELit (LInt 1000)))) (EBinOp "<=" (EVar "n") (ELit (LInt 1000)))))
(DTypeSig false "withinResult" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "withinResult" ((PCon "Ok" (PVar "x"))) (EApp (EVar "withinBounds") (EVar "x")))
(DFunDef false "withinResult" ((PCon "Err" (PVar "e"))) (EApp (EVar "withinBounds") (EVar "e")))
(DProp false "Arbitrary at a pair, a Result and an Array draws within the Int bounds" ((pp "p" (TyCon "P"))) (EMatch (EVar "p") (arm (PCon "P" (PTuple (PVar "n") PWild) (PVar "r") (PVar "a")) () (EBinOp "&&" (EBinOp "&&" (EApp (EVar "withinBounds") (EVar "n")) (EApp (EVar "withinResult") (EVar "r"))) (EBinOp "<=" (EApp (EVar "arrayLength") (EVar "a")) (ELit (LInt 10)))))))
(DData Private "Wide" () ((variant "Wide" (ConPos (TyCon "Int")))) ())
(DImpl false "Debug" ((TyCon "Wide")) () ((im "debug" ((PCon "Wide" (PVar "n"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "W[")) (EApp (EApp (EVar "repeat") (EVar "n")) (ELit (LString "x"))) (ELit (LString "]")))))))
(DImpl false "Display" ((TyCon "Wide")) () ((im "display" ((PCon "Wide" (PVar "n"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "W[")) (EApp (EApp (EVar "repeat") (EVar "n")) (ELit (LString "x"))) (ELit (LString "]")))))))
(DData Private "Spaced" () ((variant "Spaced" (ConPos (TyCon "Int")))) ())
(DImpl false "Debug" ((TyCon "Spaced")) () ((im "debug" ((PCon "Spaced" (PVar "n"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "repeat") (EVar "n")) (ELit (LString "x"))) (ELit (LString "] ")))))))
(DTest false "debug of Some around a rendering of 30000 characters leaves it bare" (EApp (EApp (EVar "expectEqual") (ELit (LInt 30008))) (EApp (EVar "stringLength") (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EVar "Wide") (ELit (LInt 30000))))))))
(DTest false "debug of Ok around a rendering of 30000 characters leaves it bare" (EApp (EApp (EVar "expectEqual") (ELit (LInt 30006))) (EApp (EVar "stringLength") (EApp (EVar "debug") (EAnnot (EApp (EVar "Ok") (EApp (EVar "Wide") (ELit (LInt 30000)))) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "Wide")))))))
(DTest false "debug of Err around a rendering of 30000 characters leaves it bare" (EApp (EApp (EVar "expectEqual") (ELit (LInt 30007))) (EApp (EVar "stringLength") (EApp (EVar "debug") (EAnnot (EApp (EVar "Err") (EApp (EVar "Wide") (ELit (LInt 30000)))) (TyApp (TyApp (TyCon "Result") (TyCon "Wide")) (TyCon "Int")))))))
(DTest false "display of Some around a rendering of 30000 characters leaves it bare" (EApp (EApp (EVar "expectEqual") (ELit (LInt 30008))) (EApp (EVar "stringLength") (EApp (EVar "display") (EApp (EVar "Some") (EApp (EVar "Wide") (ELit (LInt 30000))))))))
(DTest false "display of Ok around a rendering of 30000 characters leaves it bare" (EApp (EApp (EVar "expectEqual") (ELit (LInt 30006))) (EApp (EVar "stringLength") (EApp (EVar "display") (EAnnot (EApp (EVar "Ok") (EApp (EVar "Wide") (ELit (LInt 30000)))) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "Wide")))))))
(DTest false "debug of Some around 100000 characters with a space only at the end parenthesizes" (EBlock (DoLet false false (PVar "text") (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EVar "Spaced") (ELit (LInt 99997)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 100007))) (EApp (EVar "stringLength") (EVar "text"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some ([x"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 8))) (EVar "text"))))))))
(DTypeSig false "baseHasTopLevelSpace" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "baseHasTopLevelSpace" ((PVar "chars") (PVar "i") (PVar "n") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "False") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "True") (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "("))) (EBinOp "==" (EVar "c") (ELit (LChar "[")))) (EBinOp "==" (EVar "c") (ELit (LChar "{")))) (EApp (EApp (EApp (EApp (EVar "baseHasTopLevelSpace") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar ")"))) (EBinOp "==" (EVar "c") (ELit (LChar "]")))) (EBinOp "==" (EVar "c") (ELit (LChar "}")))) (EApp (EApp (EApp (EApp (EVar "baseHasTopLevelSpace") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "baseHasTopLevelSpace") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")) (EVar "depth")))))))))
(DTypeSig false "scannedBy" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "scannedBy" ((PVar "wrap") (PVar "s")) (EBlock (DoLet false false (PVar "text") (EBinOp "++" (ELit (LString ",")) (EVar "s"))) (DoExpr (EBinOp "/=" (EApp (EVar "wrap") (EVar "text")) (EVar "text")))))
(DTypeSig false "newScan" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "newScan" ((PVar "s")) (EApp (EApp (EVar "scannedBy") (EVar "derivedDisplayWrap")) (EVar "s")))
(DTypeSig false "baseScan" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "baseScan" ((PVar "s")) (EApp (EApp (EApp (EApp (EVar "baseHasTopLevelSpace") (EApp (EVar "stringToChars") (EVar "s"))) (ELit (LInt 0))) (EApp (EVar "stringLength") (EVar "s"))) (ELit (LInt 0))))
(DTypeSig false "scanPieces" (TyApp (TyCon "Array") (TyCon "String")))
(DFunDef false "scanPieces" () (EApp (EVar "arrayFromList") (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")) (ELit (LString "d")) (ELit (LString "e")) (ELit (LString "f")) (ELit (LString "(")) (ELit (LString "(")) (ELit (LString "[")) (ELit (LString "{")) (ELit (LString ")")) (ELit (LString "]")) (ELit (LString "}")) (ELit (LString " ")) (ELit (LString "\"")) (ELit (LString "'")) (ELit (LString "g")) (ELit (LString "h")) (ELit (LString "i")) (ELit (LString "j")))))
(DTypeSig false "pieceFrom" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "pieceFrom" ((PVar "pieces") (PVar "x")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "pieces"))) (DoExpr (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "x") (EVar "n")) (EVar "n")) (EVar "n"))) (EVar "pieces")))))
(DTypeSig false "lcgNext" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "lcgNext" ((PVar "x")) (EBinOp "%" (EBinOp "+" (EBinOp "*" (EVar "x") (ELit (LInt 75))) (ELit (LInt 74))) (ELit (LInt 65537))))
(DTypeSig false "lcgPieces" (TyFun (TyFun (TyCon "Int") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "lcgPieces" ((PVar "pick") (PVar "seed") (PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "next") (EApp (EVar "lcgNext") (EVar "seed"))) (DoExpr (EBinOp "::" (EApp (EVar "pick") (EVar "next")) (EApp (EApp (EApp (EVar "lcgPieces") (EVar "pick")) (EVar "next")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))))
(DTypeSig false "scanLengths" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "scanLengths" () (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 255)) (ELit (LInt 256)) (ELit (LInt 257)) (ELit (LInt 511)) (ELit (LInt 512)) (ELit (LInt 513)) (ELit (LInt 600))))
(DTypeSig false "scanSeeds" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "scanSeeds" () (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true))
(DTypeSig false "scanStringsFrom" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "scanStringsFrom" ((PVar "pieces")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "seed")) (EApp (EApp (EVar "map") (ELam ((PVar "len")) (EApp (EVar "stringConcat") (EApp (EApp (EApp (EVar "lcgPieces") (EApp (EVar "pieceFrom") (EVar "pieces"))) (EVar "seed")) (EVar "len"))))) (EVar "scanLengths")))) (EVar "scanSeeds")))
(DTypeSig false "randomScanStrings" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "randomScanStrings" () (EApp (EVar "scanStringsFrom") (EVar "scanPieces")))
(DProp false "the chunked scan agrees with the one-frame-per-character scan" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EApp (EVar "pieceFrom") (EVar "scanPieces"))) (EVar "xs")))) (DoExpr (EBinOp "==" (EApp (EVar "newScan") (EVar "s")) (EApp (EVar "baseScan") (EVar "s"))))))
(DTest false "the chunked scan agrees with the base scan on pseudo-random strings" (EBlock (DoLet false false (PVar "disagreeing") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "/=" (EApp (EVar "newScan") (EVar "s")) (EApp (EVar "baseScan") (EVar "s"))))) (EVar "randomScanStrings"))) (DoLet false false (PVar "hits") (EApp (EApp (EVar "filter") (EVar "newScan")) (EVar "randomScanStrings"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "disagreeing")) (EApp (EVar "expectTrue") (EBinOp ">" (EApp (EVar "length") (EVar "hits")) (ELit (LInt 20)))) (EApp (EVar "expectTrue") (EBinOp "<" (EApp (EVar "length") (EVar "hits")) (ELit (LInt 380)))))))))
(DTypeSig false "markAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "markAt" ((PVar "i") (PVar "marks")) (EApp (EApp (EVar "optionOr") (ELit (LString "a"))) (EApp (EApp (EVar "lookup") (EVar "i")) (EVar "marks"))))
(DTypeSig false "placed" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "placed" ((PVar "len") (PVar "marks")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EVar "markAt") (EVar "i")) (EVar "marks")))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "len") (ELit (LInt 1))) true))))
(DTypeSig false "boundaryLengths" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "boundaryLengths" () (EListLit (ELit (LInt 255)) (ELit (LInt 256)) (ELit (LInt 257)) (ELit (LInt 511)) (ELit (LInt 512)) (ELit (LInt 513))))
(DTypeSig false "boundaryPositions" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "boundaryPositions" () (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 254)) (ELit (LInt 255)) (ELit (LInt 256)) (ELit (LInt 257)) (ELit (LInt 510)) (ELit (LInt 511)) (ELit (LInt 512))))
(DTypeSig false "bareCases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))))
(DFunDef false "bareCases" () (EApp (EApp (EVar "flatMap") (ELam ((PVar "len")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EIf (EBinOp "<" (EVar "p") (EVar "len")) (EListLit (ETuple (EApp (EApp (EVar "placed") (EVar "len")) (EListLit (ETuple (EVar "p") (ELit (LString " "))))) (EVar "True"))) (EListLit)))) (EVar "boundaryPositions")))) (EVar "boundaryLengths")))
(DTypeSig false "bracketedCases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))))
(DFunDef false "bracketedCases" () (EApp (EApp (EVar "flatMap") (ELam ((PVar "len")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "q")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "p") (EVar "len")) (EBinOp "<" (EVar "q") (EVar "len"))) (EBinOp "/=" (EVar "p") (EVar "q"))) (EListLit (ETuple (EApp (EApp (EVar "placed") (EVar "len")) (EListLit (ETuple (ELit (LInt 0)) (ELit (LString "("))) (ETuple (EVar "q") (ELit (LString ")"))) (ETuple (EVar "p") (ELit (LString " "))))) (EBinOp ">" (EVar "p") (EVar "q")))) (EListLit)))) (EListLit (ELit (LInt 253)) (ELit (LInt 255)) (ELit (LInt 256)) (ELit (LInt 258)) (ELit (LInt 511)) (ELit (LInt 512)))))) (EListLit (ELit (LInt 254)) (ELit (LInt 255)) (ELit (LInt 256)) (ELit (LInt 257)) (ELit (LInt 510)) (ELit (LInt 511)) (ELit (LInt 512)))))) (EVar "boundaryLengths")))
(DTest false "a top-level space at a chunk boundary is found by both scans" (EBlock (DoLet false false (PVar "wrong") (EApp (EApp (EVar "filter") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "/=" (EApp (EVar "newScan") (EApp (EVar "fst") (EVar "c"))) (EApp (EVar "snd") (EVar "c"))) (EBinOp "/=" (EApp (EVar "baseScan") (EApp (EVar "fst") (EVar "c"))) (EApp (EVar "snd") (EVar "c")))))) (EVar "bareCases"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "wrong")) (EApp (EVar "expectTrue") (EBinOp ">" (EApp (EVar "length") (EVar "bareCases")) (ELit (LInt 30)))))))))
(DTest false "a bracket closing at a chunk boundary decides the scan like the base" (EBlock (DoLet false false (PVar "wrong") (EApp (EApp (EVar "filter") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "/=" (EApp (EVar "newScan") (EApp (EVar "fst") (EVar "c"))) (EApp (EVar "snd") (EVar "c"))) (EBinOp "/=" (EApp (EVar "baseScan") (EApp (EVar "fst") (EVar "c"))) (EApp (EVar "snd") (EVar "c")))))) (EVar "bracketedCases"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "wrong")) (EApp (EVar "expectTrue") (EBinOp ">" (EApp (EVar "length") (EVar "bracketedCases")) (ELit (LInt 50)))))))))
(DTest false "strings of 255 to 513 characters with no space and no bracket scan to False" (EBlock (DoLet false false (PVar "plain") (EApp (EApp (EVar "map") (ELam ((PVar "len")) (EApp (EApp (EVar "repeat") (EVar "len")) (ELit (LString "a"))))) (EVar "boundaryLengths"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam (PWild) (EVar "False"))) (EVar "boundaryLengths"))) (EApp (EApp (EVar "map") (EVar "newScan")) (EVar "plain"))))))
(DData Private "Loud" () ((variant "Loud" (ConPos (TyApp (TyCon "List") (TyCon "String"))))) ())
(DImpl true "Debug" ((TyCon "Loud")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Loud" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Loud ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Private "Tagged" () ((variant "Tagged" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DImpl true "Debug" ((TyCon "Tagged")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Tagged" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Tagged ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Private "LoudPair" () ((variant "LoudPair" (ConPos (TyTuple (TyCon "String") (TyCon "Int"))))) ())
(DImpl true "Debug" ((TyCon "LoudPair")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LoudPair" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "LoudPair ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Private "LoudChar" () ((variant "LoudChar" (ConPos (TyCon "Char")))) ())
(DImpl true "Debug" ((TyCon "LoudChar")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LoudChar" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "LoudChar ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Private "LoudStr" () ((variant "LoudStr" (ConPos (TyCon "String")))) ())
(DImpl true "Debug" ((TyCon "LoudStr")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LoudStr" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "LoudStr ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Private "LoudNest" () ((variant "LoudNest" (ConPos (TyCon "Loud")))) ())
(DImpl true "Debug" ((TyCon "LoudNest")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LoudNest" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "LoudNest ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Private "LoudRaw" () ((variant "LoudRaw" (ConPos (TyCon "Raw")))) ())
(DImpl true "Debug" ((TyCon "LoudRaw")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LoudRaw" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "LoudRaw ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Private "LoudNamed" () ((variant "LoudNamed" (ConNamed (field "items" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Debug" ((TyCon "LoudNamed")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "LoudNamed" ((rf "items" (PVar "$der$a0"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LoudNamed {")) (ELit (LString " items = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString " }"))))))))
(DData Private "Primed" () ((variant "A'" (ConPos (TyCon "Int"))) (variant "B" (ConNamed (field "x'" (TyCon "Int")))) (variant "C'd" (ConPos (TyCon "Int") (TyCon "Int")))) ())
(DImpl true "Debug" ((TyCon "Primed")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "A'" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "A' ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PRec "B" ((rf "x'" (PVar "$der$a0"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "B {")) (ELit (LString " x' = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString " }")))) (arm (PCon "C'd" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "C'd ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Private "Raw" () ((variant "Raw" (ConPos (TyCon "String")))) ())
(DImpl false "Debug" ((TyCon "Raw")) () ((im "debug" ((PCon "Raw" (PVar "s"))) (EVar "s"))))
(DTest false "debug of Some around a list whose string holds a closing bracket stays bare" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Some [\")\", \"b\"]"))) (EApp (EVar "debug") (EApp (EVar "Some") (EListLit (ELit (LString ")")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some [\"]\", \"b\"]"))) (EApp (EVar "debug") (EApp (EVar "Some") (EListLit (ELit (LString "]")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some [\"}\", \"b\"]"))) (EApp (EVar "debug") (EApp (EVar "Some") (EListLit (ELit (LString "}")) (ELit (LString "b")))))))))
(DTest false "debug of Some around a pair whose string holds a bracket stays bare" (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (\"a)\", 1)"))) (EApp (EVar "debug") (EApp (EVar "Some") (ETuple (ELit (LString "a)")) (ELit (LInt 1)))))))
(DTest false "debug of Ok and Err around a list whose string holds a bracket stays bare" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Ok [\")\", \"b\"]"))) (EApp (EVar "debug") (EAnnot (EApp (EVar "Ok") (EListLit (ELit (LString ")")) (ELit (LString "b")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Err [\")\", \"b\"]"))) (EApp (EVar "debug") (EAnnot (EApp (EVar "Err") (EListLit (ELit (LString ")")) (ELit (LString "b")))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String"))))))))
(DTest false "debug of Some around a list of chars holding a closing bracket stays bare" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Some [')', 'b']"))) (EApp (EVar "debug") (EApp (EVar "Some") (EListLit (ELit (LChar ")")) (ELit (LChar "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some [' ', ')']"))) (EApp (EVar "debug") (EApp (EVar "Some") (EListLit (ELit (LChar " ")) (ELit (LChar ")")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some ['\"', 'b']"))) (EApp (EVar "debug") (EApp (EVar "Some") (EListLit (ELit (LChar "\"")) (ELit (LChar "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some ['\\'', 'b']"))) (EApp (EVar "debug") (EApp (EVar "Some") (EListLit (ELit (LChar "'")) (ELit (LChar "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some ['\\\\', 'b']"))) (EApp (EVar "debug") (EApp (EVar "Some") (EListLit (ELit (LChar "\\")) (ELit (LChar "b")))))))))
(DTest false "debug of Some around strings holding quotes and a backslash stays bare" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Some [\"\\\"\", \"b\"]"))) (EApp (EVar "debug") (EApp (EVar "Some") (EListLit (ELit (LString "\"")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some [\"a\\\\\", \"b\"]"))) (EApp (EVar "debug") (EApp (EVar "Some") (EListLit (ELit (LString "a\\")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some [\"'\", \"b\"]"))) (EApp (EVar "debug") (EApp (EVar "Some") (EListLit (ELit (LString "'")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some \"don't stop\""))) (EApp (EVar "debug") (EApp (EVar "Some") (ELit (LString "don't stop"))))))))
(DTest false "debug of Some around a constructor application holding a literal keeps its parentheses" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (Tagged \"(\" 1)"))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EApp (EVar "Tagged") (ELit (LString "("))) (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (Tagged \"a b\" 1)"))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EApp (EVar "Tagged") (ELit (LString "a b"))) (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ok (Tagged \"(\" 1)"))) (EApp (EVar "debug") (EAnnot (EApp (EVar "Ok") (EApp (EApp (EVar "Tagged") (ELit (LString "("))) (ELit (LInt 1)))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Tagged"))))))))
(DTest false "debug of Some around a primed constructor name parenthesizes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (A' 1)"))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EVar "A'") (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (B { x' = 1 })"))) (EApp (EVar "debug") (EApp (EVar "Some") (ERecordCreate "B" ((fa "x'" (ELit (LInt 1)))))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (C'd 1 2)"))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EApp (EVar "C'd") (ELit (LInt 1))) (ELit (LInt 2)))))))))
(DTest false "debug of Some around other renderings is unchanged" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Some 1"))) (EApp (EVar "debug") (EApp (EVar "Some") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (-1)"))) (EApp (EVar "debug") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (Some 1)"))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some \"a b\""))) (EApp (EVar "debug") (EApp (EVar "Some") (ELit (LString "a b"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some ['a', 'b']"))) (EApp (EVar "debug") (EApp (EVar "Some") (EListLit (ELit (LChar "a")) (ELit (LChar "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "None"))) (EApp (EVar "debug") (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))))
(DTest false "debug of Some and Ok around hand-written text with a lone quote parenthesizes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (11\" x 5\")"))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "11\" x 5\"")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (x\"y z)"))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "x\"y z")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (+'a b')"))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "+'a b'")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ok (2\" by 4\")"))) (EApp (EVar "debug") (EAnnot (EApp (EVar "Ok") (EApp (EVar "Raw") (ELit (LString "2\" by 4\"")))) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "Raw"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (5' 11\")"))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "5' 11\"")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (f(\"a\") b)"))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "f(\"a\") b")))))))))
(DTest false "debug of Some around hand-written text ending inside a literal parenthesizes" (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (x,\"a b)"))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "x,\"a b")))))))
(DTest false "debug of Some around hand-written text with a literal after an equals sign parenthesizes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (k=\"a b\")"))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "k=\"a b\"")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (a=\"b c\")"))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "a=\"b c\"")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some name:\"a b\""))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "name:\"a b\"")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some a,\"x y\""))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "a,\"x y\"")))))))))
(DTypeSig false "asCtor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "asCtor" ((PVar "ctor") (PVar "shown")) (EBinOp "++" (EVar "ctor") (EApp (EApp (EVar "optionOr") (EVar "shown")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "Some"))) (EVar "shown")))))
(DTest false "debug of a derived constructor wraps a bracket in a string like Some does" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Loud [\")\", \"b\"]"))) (EApp (EVar "debug") (EApp (EVar "Loud") (EListLit (ELit (LString ")")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Loud [\"a\", \"b\"]"))) (EApp (EVar "debug") (EApp (EVar "Loud") (EListLit (ELit (LString "a")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "asCtor") (ELit (LString "Loud"))) (EApp (EVar "debug") (EApp (EVar "Some") (EListLit (ELit (LString ")")) (ELit (LString "b"))))))) (EApp (EVar "debug") (EApp (EVar "Loud") (EListLit (ELit (LString ")")) (ELit (LString "b")))))))))
(DTest false "debug of a derived constructor wraps a pair, a char and a string like Some does" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "LoudPair (\"a)\", 1)"))) (EApp (EVar "debug") (EApp (EVar "LoudPair") (ETuple (ELit (LString "a)")) (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "asCtor") (ELit (LString "LoudPair"))) (EApp (EVar "debug") (EApp (EVar "Some") (ETuple (ELit (LString "a)")) (ELit (LInt 1))))))) (EApp (EVar "debug") (EApp (EVar "LoudPair") (ETuple (ELit (LString "a)")) (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "LoudChar '('"))) (EApp (EVar "debug") (EApp (EVar "LoudChar") (ELit (LChar "("))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "asCtor") (ELit (LString "LoudChar"))) (EApp (EVar "debug") (EApp (EVar "Some") (ELit (LChar "(")))))) (EApp (EVar "debug") (EApp (EVar "LoudChar") (ELit (LChar "("))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "LoudStr \"a b\""))) (EApp (EVar "debug") (EApp (EVar "LoudStr") (ELit (LString "a b"))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "asCtor") (ELit (LString "LoudStr"))) (EApp (EVar "debug") (EApp (EVar "Some") (ELit (LString "a b")))))) (EApp (EVar "debug") (EApp (EVar "LoudStr") (ELit (LString "a b"))))))))
(DTest false "debug of a derived constructor around a derived value wraps like Some does" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "LoudNest (Loud [\")\", \"b\"])"))) (EApp (EVar "debug") (EApp (EVar "LoudNest") (EApp (EVar "Loud") (EListLit (ELit (LString ")")) (ELit (LString "b"))))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "asCtor") (ELit (LString "LoudNest"))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EVar "Loud") (EListLit (ELit (LString ")")) (ELit (LString "b")))))))) (EApp (EVar "debug") (EApp (EVar "LoudNest") (EApp (EVar "Loud") (EListLit (ELit (LString ")")) (ELit (LString "b"))))))))))
(DTest false "debug of a derived constructor around hand-written text wraps like Some does" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "asCtor") (ELit (LString "LoudRaw"))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "11\" x 5\""))))))) (EApp (EVar "debug") (EApp (EVar "LoudRaw") (EApp (EVar "Raw") (ELit (LString "11\" x 5\"")))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "asCtor") (ELit (LString "LoudRaw"))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "x\"y z"))))))) (EApp (EVar "debug") (EApp (EVar "LoudRaw") (EApp (EVar "Raw") (ELit (LString "x\"y z")))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "asCtor") (ELit (LString "LoudRaw"))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "x,\"a b"))))))) (EApp (EVar "debug") (EApp (EVar "LoudRaw") (EApp (EVar "Raw") (ELit (LString "x,\"a b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "LoudRaw (11\" x 5\")"))) (EApp (EVar "debug") (EApp (EVar "LoudRaw") (EApp (EVar "Raw") (ELit (LString "11\" x 5\"")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "LoudRaw (x\"y z)"))) (EApp (EVar "debug") (EApp (EVar "LoudRaw") (EApp (EVar "Raw") (ELit (LString "x\"y z")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "LoudRaw (x,\"a b)"))) (EApp (EVar "debug") (EApp (EVar "LoudRaw") (EApp (EVar "Raw") (ELit (LString "x,\"a b")))))))))
(DTest false "debug of a derived record with named fields is not wrapped" (EApp (EApp (EVar "expectEqual") (ELit (LString "LoudNamed { items = [\")\", \"b\"] }"))) (EApp (EVar "debug") (ERecordCreate "LoudNamed" ((fa "items" (EListLit (ELit (LString ")")) (ELit (LString "b")))))))))
(DTest false "display keeps the quote-blind wrap around quotes and brackets" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (don't stop)"))) (EApp (EVar "display") (EApp (EVar "Some") (ELit (LString "don't stop"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (it's (a) b)"))) (EApp (EVar "display") (EApp (EVar "Some") (ELit (LString "it's (a) b"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ok (say \"hi\" now)"))) (EApp (EVar "display") (EAnnot (EApp (EVar "Ok") (ELit (LString "say \"hi\" now"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some [a b, c]"))) (EApp (EVar "display") (EApp (EVar "Some") (EListLit (ELit (LString "a b")) (ELit (LString "c")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (x'y z'w)"))) (EApp (EVar "display") (EApp (EVar "Some") (ELit (LString "x'y z'w"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some ([), b])"))) (EApp (EVar "display") (EApp (EVar "Some") (EListLit (ELit (LString ")")) (ELit (LString "b")))))))))
(DTypeSig false "quoteScan" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "quoteScan" ((PVar "s")) (EApp (EApp (EVar "scannedBy") (EVar "derivedDebugWrap")) (EVar "s")))
(DTypeSig false "refOpener" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "refOpener" ((PVar "c")) (EApp (EApp (EVar "elem") (EVar "c")) (EListLit (ELit (LChar " ")) (ELit (LChar "(")) (ELit (LChar "[")) (ELit (LChar "{")) (ELit (LChar "|")) (ELit (LChar ",")) (ELit (LChar ":")))))
(DTypeSig false "refStep" (TyFun (TyTuple (TyCon "Bool") (TyCon "Int") (TyCon "Int") (TyCon "Char")) (TyFun (TyCon "Char") (TyTuple (TyCon "Bool") (TyCon "Int") (TyCon "Int") (TyCon "Char")))))
(DFunDef false "refStep" ((PTuple (PVar "found") (PVar "depth") (PVar "mode") (PVar "prev")) (PVar "c")) (EBlock (DoLet false false (PVar "next") (EMatch (EVar "mode") (arm (PLit (LInt 1)) () (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (ETuple (EVar "depth") (ELit (LInt 2))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (ETuple (EVar "depth") (ELit (LInt 0))) (ETuple (EVar "depth") (ELit (LInt 1)))))) (arm (PLit (LInt 2)) () (ETuple (EVar "depth") (ELit (LInt 1)))) (arm (PLit (LInt 3)) () (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (ETuple (EVar "depth") (ELit (LInt 4))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (ETuple (EVar "depth") (ELit (LInt 0))) (ETuple (EVar "depth") (ELit (LInt 3)))))) (arm (PLit (LInt 4)) () (ETuple (EVar "depth") (ELit (LInt 3)))) (arm PWild () (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EVar "refOpener") (EVar "prev"))) (ETuple (EVar "depth") (ELit (LInt 1))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (EApp (EVar "refOpener") (EVar "prev"))) (ETuple (EVar "depth") (ELit (LInt 3))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "("))) (EBinOp "==" (EVar "c") (ELit (LChar "[")))) (EBinOp "==" (EVar "c") (ELit (LChar "{")))) (ETuple (EBinOp "+" (EVar "depth") (ELit (LInt 1))) (ELit (LInt 0))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar ")"))) (EBinOp "==" (EVar "c") (ELit (LChar "]")))) (EBinOp "==" (EVar "c") (ELit (LChar "}")))) (ETuple (EBinOp "-" (EVar "depth") (ELit (LInt 1))) (ELit (LInt 0))) (ETuple (EVar "depth") (ELit (LInt 0)))))))))) (DoLet false false (PVar "atTopLevel") (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "mode") (ELit (LInt 0))) (EBinOp "==" (EVar "c") (ELit (LChar " ")))) (EBinOp "==" (EVar "depth") (ELit (LInt 0))))) (DoExpr (ETuple (EBinOp "||" (EVar "found") (EVar "atTopLevel")) (EApp (EVar "fst") (EVar "next")) (EApp (EVar "snd") (EVar "next")) (EVar "c")))))
(DTypeSig false "refQuoteScan" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "refQuoteScan" ((PVar "s")) (EBlock (DoLet false false (PTuple (PVar "found") PWild (PVar "mode") PWild) (EApp (EApp (EApp (EVar "fold") (EVar "refStep")) (ETuple (EVar "False") (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LChar " ")))) (EApp (EVar "toList") (EApp (EVar "stringToChars") (EVar "s"))))) (DoExpr (EBinOp "||" (EVar "found") (EBinOp "&&" (EBinOp "/=" (EVar "mode") (ELit (LInt 0))) (EApp (EVar "baseScan") (EVar "s")))))))
(DTypeSig false "spellingCases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))))
(DFunDef false "spellingCases" () (EListLit (ETuple (ELit (LString "[\")\", 1]")) (EVar "False")) (ETuple (ELit (LString "[\"]\", 1]")) (EVar "False")) (ETuple (ELit (LString "[\"}\", 1]")) (EVar "False")) (ETuple (ELit (LString "[\"(\", 1] x")) (EVar "True")) (ETuple (ELit (LString "\"a b\"")) (EVar "False")) (ETuple (ELit (LString "\"a\\\"b c\"")) (EVar "False")) (ETuple (ELit (LString "\"a\\\\\" x")) (EVar "True")) (ETuple (ELit (LString "\"a\\\\\"")) (EVar "False")) (ETuple (ELit (LString "[')', 1]")) (EVar "False")) (ETuple (ELit (LString "[' ', 1]")) (EVar "False")) (ETuple (ELit (LString "' '")) (EVar "False")) (ETuple (ELit (LString "'\"' x")) (EVar "True")) (ETuple (ELit (LString "'\\'' x")) (EVar "True")) (ETuple (ELit (LString "'\\\\' x")) (EVar "True")) (ETuple (ELit (LString "'\\'' ' ' x")) (EVar "True")) (ETuple (ELit (LString "\"a'b\" x")) (EVar "True")) (ETuple (ELit (LString "\"a'b c\"")) (EVar "False")) (ETuple (ELit (LString "A' 1")) (EVar "True")) (ETuple (ELit (LString "x1' 2")) (EVar "True")) (ETuple (ELit (LString "'a' b")) (EVar "True")) (ETuple (ELit (LString "['a', 'b']")) (EVar "False")) (ETuple (ELit (LString "a")) (EVar "False")) (ETuple (ELit (LString "a b")) (EVar "True")) (ETuple (ELit (LString "11\" x 5\"")) (EVar "True")) (ETuple (ELit (LString "x\"y z")) (EVar "True")) (ETuple (ELit (LString "+'a b'")) (EVar "True")) (ETuple (ELit (LString "2\" by 4\"")) (EVar "True")) (ETuple (ELit (LString "5' 11\"")) (EVar "True")) (ETuple (ELit (LString "f(\"a\") b")) (EVar "True")) (ETuple (ELit (LString "x,\"a b")) (EVar "True")) (ETuple (ELit (LString "x,'a b")) (EVar "True")) (ETuple (ELit (LString "{\"a\":\"x) y\"}")) (EVar "False")) (ETuple (ELit (LString "a=\"b c\"")) (EVar "True")) (ETuple (ELit (LString "[|\"a b\"|]")) (EVar "False"))))
(DTest false "each literal spelling decides the quote-aware scan and the reference alike" (EBlock (DoLet false false (PVar "wrong") (EApp (EApp (EVar "filter") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "/=" (EApp (EVar "quoteScan") (EApp (EVar "fst") (EVar "c"))) (EApp (EVar "snd") (EVar "c"))) (EBinOp "/=" (EApp (EVar "refQuoteScan") (EApp (EVar "fst") (EVar "c"))) (EApp (EVar "snd") (EVar "c")))))) (EVar "spellingCases"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "wrong")) (EApp (EApp (EVar "expectAtLeast") (ELit (LInt 34))) (EApp (EVar "length") (EVar "spellingCases"))))))))
(DTypeSig false "literalCase" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "literalCase" ((PVar "len") (PVar "p") (PVar "tail")) (EBlock (DoLet false false (PVar "m") (EBinOp "-" (EBinOp "-" (EVar "len") (EVar "p")) (ELit (LInt 2)))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EBinOp "-" (EVar "p") (ELit (LInt 1)))) (ELit (LString "a"))) (ELit (LString ",")) (ELit (LString "\"")) (EApp (EApp (EVar "repeat") (EBinOp "/" (EVar "m") (ELit (LInt 2)))) (ELit (LString " )"))) (EApp (EApp (EVar "repeat") (EBinOp "%" (EVar "m") (ELit (LInt 2)))) (ELit (LString " "))) (ELit (LString "\"")) (EVar "tail"))))))
(DTypeSig false "crossLengths" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "crossLengths" () (EListLit (ELit (LInt 512)) (ELit (LInt 513)) (ELit (LInt 600)) (ELit (LInt 1025))))
(DTypeSig false "crossPositions" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "crossPositions" () (EListLit (ELit (LInt 250)) (ELit (LInt 251)) (ELit (LInt 252)) (ELit (LInt 253)) (ELit (LInt 254)) (ELit (LInt 255))))
(DTypeSig false "crossCases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))))
(DFunDef false "crossCases" () (EApp (EApp (EVar "flatMap") (ELam ((PVar "len")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EListLit (ETuple (EApp (EApp (EApp (EVar "literalCase") (EVar "len")) (EVar "p")) (ELit (LString ""))) (EVar "False")) (ETuple (EApp (EApp (EApp (EVar "literalCase") (EVar "len")) (EVar "p")) (ELit (LString " y"))) (EVar "True"))))) (EVar "crossPositions")))) (EVar "crossLengths")))
(DTest false "a literal opening at index 250 to 255 and crossing a chunk boundary hides its spaces" (EBlock (DoLet false false (PVar "wrong") (EApp (EApp (EVar "filter") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "/=" (EApp (EVar "quoteScan") (EApp (EVar "fst") (EVar "c"))) (EApp (EVar "snd") (EVar "c"))) (EBinOp "/=" (EApp (EVar "refQuoteScan") (EApp (EVar "fst") (EVar "c"))) (EApp (EVar "snd") (EVar "c")))))) (EVar "crossCases"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "wrong")) (EApp (EApp (EVar "expectEqual") (EBinOp "*" (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "length") (EVar "crossLengths"))) (EApp (EVar "length") (EVar "crossPositions")))) (EApp (EVar "length") (EVar "crossCases"))))))))
(DTypeSig false "quotePieces" (TyApp (TyCon "Array") (TyCon "String")))
(DFunDef false "quotePieces" () (EApp (EVar "arrayFromList") (EListLit (ELit (LString "a")) (ELit (LString "x")) (ELit (LString "1")) (ELit (LString "=")) (ELit (LString ":")) (ELit (LString "|")) (ELit (LString " ")) (ELit (LString " ")) (ELit (LString " ")) (ELit (LString "(")) (ELit (LString "[")) (ELit (LString ")")) (ELit (LString "]")) (ELit (LString "\"")) (ELit (LString "\"")) (ELit (LString "'")) (ELit (LString "'")) (ELit (LString "\\")) (ELit (LString ",")) (ELit (LString "{")))))
(DProp false "the quote-aware chunked scan agrees with the per-character reference" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EApp (EVar "pieceFrom") (EVar "quotePieces"))) (EVar "xs")))) (DoExpr (EBinOp "==" (EApp (EVar "quoteScan") (EVar "s")) (EApp (EVar "refQuoteScan") (EVar "s"))))))
(DTypeSig false "quoteScanStrings" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "quoteScanStrings" () (EApp (EVar "scanStringsFrom") (EVar "quotePieces")))
(DTest false "the quote-aware scan agrees with the reference on pseudo-random strings" (EBlock (DoLet false false (PVar "disagreeing") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "/=" (EApp (EVar "quoteScan") (EVar "s")) (EApp (EVar "refQuoteScan") (EVar "s"))))) (EVar "quoteScanStrings"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "filter") (EVar "quoteScan")) (EVar "quoteScanStrings"))) (DoLet false false (PVar "blindOnly") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "/=" (EApp (EVar "newScan") (EVar "s")) (EApp (EVar "quoteScan") (EVar "s"))))) (EVar "quoteScanStrings"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "disagreeing")) (EApp (EApp (EVar "expectEqual") (EBinOp "*" (EApp (EVar "length") (EVar "scanSeeds")) (EApp (EVar "length") (EVar "scanLengths")))) (EApp (EVar "length") (EVar "quoteScanStrings"))) (EApp (EVar "expectTrue") (EBinOp ">" (EApp (EVar "length") (EVar "found")) (ELit (LInt 20)))) (EApp (EVar "expectTrue") (EBinOp "<" (EApp (EVar "length") (EVar "found")) (ELit (LInt 380)))) (EApp (EVar "expectTrue") (EBinOp ">" (EApp (EVar "length") (EVar "blindOnly")) (ELit (LInt 20)))))))))
(DTypeSig false "drawN" (TyConstrained ((cstr "Arbitrary" (TyVar "a"))) (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "drawN" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EBinOp "::" (EApp (EVar "arbitrary") (ELit LUnit)) (EApp (EVar "drawN") (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))
(DTypeSig false "inIntRange" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "inIntRange" ((PVar "x")) (EBinOp "&&" (EBinOp ">=" (EVar "x") (EUnOp "-" (ELit (LInt 1000)))) (EBinOp "<=" (EVar "x") (ELit (LInt 1000)))))
(DTypeSig false "optInRange" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "optInRange" ((PCon "None")) (EVar "True"))
(DFunDef false "optInRange" ((PCon "Some" (PVar "x"))) (EApp (EVar "inIntRange") (EVar "x")))
(DTypeSig false "listInRange" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "listInRange" ((PVar "xs")) (EBinOp "&&" (EBinOp "<=" (EApp (EVar "length") (EVar "xs")) (ELit (LInt 10))) (EApp (EApp (EVar "all") (EVar "inIntRange")) (EVar "xs"))))
(DProp false "Arbitrary (List a) delegates, bounds length, and is not degenerate" ((pp "_n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "draws") (EAnnot (EApp (EVar "drawN") (ELit (LInt 50))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "all") (EVar "listInRange")) (EVar "draws")) (EApp (EApp (EVar "any") (ELam ((PVar "xs")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "xs"))))) (EVar "draws"))))))
(DProp false "Arbitrary (Option a) draws both constructors and delegates" ((pp "_n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "draws") (EAnnot (EApp (EVar "drawN") (ELit (LInt 50))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int"))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "all") (EVar "optInRange")) (EVar "draws")) (EApp (EApp (EVar "any") (EVar "isSome")) (EVar "draws"))) (EApp (EApp (EVar "any") (EVar "isNone")) (EVar "draws"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("test") ((mem "expectEqual" false) (mem "expectTrue" false) (mem "expectFalse" false) (mem "expectAll" false) (mem "expectAtLeast" false) (mem "Expectation" false))))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "replicate" false) (mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "fromChars" false) (mem "repeat" false) (mem "stripPrefix" false))))
(DTest false "debug of an empty list" (EApp (EApp (EVar "expectEqual") (ELit (LString "[]"))) (EApp (EMethodRef "debug") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))))
(DTest false "debug of a one-element list has no separator" (EApp (EApp (EVar "expectEqual") (ELit (LString "[1]"))) (EApp (EMethodRef "debug") (EListLit (ELit (LInt 1))))))
(DTest false "debug of a list separates elements with a comma and a space" (EApp (EApp (EVar "expectEqual") (ELit (LString "[1, 2, 3]"))) (EApp (EMethodRef "debug") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))))
(DTest false "debug of a list of strings quotes them" (EApp (EApp (EVar "expectEqual") (ELit (LString "[\"a\", \"b\"]"))) (EApp (EMethodRef "debug") (EListLit (ELit (LString "a")) (ELit (LString "b"))))))
(DTest false "debug of nested lists" (EApp (EApp (EVar "expectEqual") (ELit (LString "[[1, 2], [], [3]]"))) (EApp (EMethodRef "debug") (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit) (EListLit (ELit (LInt 3)))))))
(DTest false "display of an empty list" (EApp (EApp (EVar "expectEqual") (ELit (LString "[]"))) (EApp (EMethodRef "display") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))))
(DTest false "display of a one-element list has no separator" (EApp (EApp (EVar "expectEqual") (ELit (LString "[1]"))) (EApp (EMethodRef "display") (EListLit (ELit (LInt 1))))))
(DTest false "display of a list of strings leaves them unquoted" (EApp (EApp (EVar "expectEqual") (ELit (LString "[a, b]"))) (EApp (EMethodRef "display") (EListLit (ELit (LString "a")) (ELit (LString "b"))))))
(DTest false "display of nested lists" (EApp (EApp (EVar "expectEqual") (ELit (LString "[[1, 2], [], [3]]"))) (EApp (EMethodRef "display") (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit) (EListLit (ELit (LInt 3)))))))
(DTest false "debug of an empty array" (EApp (EApp (EVar "expectEqual") (ELit (LString "[||]"))) (EApp (EMethodRef "debug") (EAnnot (EArrayLit) (TyApp (TyCon "Array") (TyCon "Int"))))))
(DTest false "debug of a one-element array has no separator" (EApp (EApp (EVar "expectEqual") (ELit (LString "[|1|]"))) (EApp (EMethodRef "debug") (EArrayLit (ELit (LInt 1))))))
(DTest false "debug of an array separates elements with a comma and a space" (EApp (EApp (EVar "expectEqual") (ELit (LString "[|1, 2, 3|]"))) (EApp (EMethodRef "debug") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))))
(DTest false "debug of an array of strings quotes them" (EApp (EApp (EVar "expectEqual") (ELit (LString "[|\"a\", \"b\"|]"))) (EApp (EMethodRef "debug") (EArrayLit (ELit (LString "a")) (ELit (LString "b"))))))
(DTest false "display of an empty array" (EApp (EApp (EVar "expectEqual") (ELit (LString "[||]"))) (EApp (EMethodRef "display") (EAnnot (EArrayLit) (TyApp (TyCon "Array") (TyCon "Int"))))))
(DTest false "display of an array of strings leaves them unquoted" (EApp (EApp (EVar "expectEqual") (ELit (LString "[|a, b|]"))) (EApp (EMethodRef "display") (EArrayLit (ELit (LString "a")) (ELit (LString "b"))))))
(DData Private "Shape" () ((variant "Circle" (ConPos (TyCon "Int"))) (variant "Rect" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "Empty" (ConPos))) ())
(DImpl true "Debug" ((TyCon "Shape")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Circle" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Circle ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Rect" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Rect ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "Empty") () (ELit (LString "Empty")))))))
(DTest false "debug of a list of options" (EApp (EApp (EVar "expectEqual") (ELit (LString "[Some 1, None]"))) (EApp (EMethodRef "debug") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None")))))
(DTest false "display of a list of options" (EApp (EApp (EVar "expectEqual") (ELit (LString "[Some 1, None]"))) (EApp (EMethodRef "display") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None")))))
(DTest false "debug of a list of tuples quotes the strings" (EApp (EApp (EVar "expectEqual") (ELit (LString "[(1, \"x\"), (2, \"y\")]"))) (EApp (EMethodRef "debug") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "x"))) (ETuple (ELit (LInt 2)) (ELit (LString "y")))))))
(DTest false "display of a list of tuples leaves the strings unquoted" (EApp (EApp (EVar "expectEqual") (ELit (LString "[(1, x), (2, y)]"))) (EApp (EMethodRef "display") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "x"))) (ETuple (ELit (LInt 2)) (ELit (LString "y")))))))
(DTest false "debug of three levels of nesting" (EApp (EApp (EVar "expectEqual") (ELit (LString "[[Some 1], [], [None, Some 2]]"))) (EApp (EMethodRef "debug") (EListLit (EListLit (EApp (EVar "Some") (ELit (LInt 1)))) (EListLit) (EListLit (EVar "None") (EApp (EVar "Some") (ELit (LInt 2))))))))
(DTest false "debug of an array of tuples" (EApp (EApp (EVar "expectEqual") (ELit (LString "[|(1, 'a'), (2, 'b')|]"))) (EApp (EMethodRef "debug") (EArrayLit (ETuple (ELit (LInt 1)) (ELit (LChar "a"))) (ETuple (ELit (LInt 2)) (ELit (LChar "b")))))))
(DTest false "display of an array of options" (EApp (EApp (EVar "expectEqual") (ELit (LString "[|Some 1, None|]"))) (EApp (EMethodRef "display") (EArrayLit (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None")))))
(DTest false "debug of a list of a derived type" (EApp (EApp (EVar "expectEqual") (ELit (LString "[Circle 3, Rect 1 2, Empty]"))) (EApp (EMethodRef "debug") (EListLit (EApp (EVar "Circle") (ELit (LInt 3))) (EApp (EApp (EVar "Rect") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "Empty")))))
(DTest false "debug of an array of a derived type" (EApp (EApp (EVar "expectEqual") (ELit (LString "[|Circle 3, Rect 1 2, Empty|]"))) (EApp (EMethodRef "debug") (EArrayLit (EApp (EVar "Circle") (ELit (LInt 3))) (EApp (EApp (EVar "Rect") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "Empty")))))
(DTest false "debug of an array of arrays" (EApp (EApp (EVar "expectEqual") (ELit (LString "[[|1, 2|], [||]]"))) (EApp (EMethodRef "debug") (EListLit (EArrayLit (ELit (LInt 1)) (ELit (LInt 2))) (EArrayLit)))))
(DTest false "a string in a hole interpolates its own holes" (EBlock (DoLet false false (PVar "n") (ELit (LInt 2))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "a [b2] c"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a ")) (EApp (EVar "$core.display") (EBinOp "++" (EBinOp "++" (ELit (LString "[b")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "]"))))) (ELit (LString " c")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "1 (2 (3) 2) 1"))) (EBinOp "++" (EBinOp "++" (ELit (LString "1 ")) (EApp (EVar "$core.display") (EBinOp "++" (EBinOp "++" (ELit (LString "(2 ")) (EApp (EVar "$core.display") (ELit (LString "(3)")))) (ELit (LString " 2)"))))) (ELit (LString " 1")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "x y,z w"))) (EBinOp "++" (EBinOp "++" (ELit (LString "x ")) (EApp (EVar "$core.display") (EBinOp "++" (EBinOp "++" (ELit (LString "y")) (EApp (EVar "$core.display") (ELit (LString ",")))) (ELit (LString "z"))))) (ELit (LString " w")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "n=4 m=3"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "n=")) (EApp (EVar "$core.display") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EBinOp "*" (EVar "n") (ELit (LInt 2))))) (ELit (LString ""))))) (ELit (LString " m="))) (EApp (EVar "$core.display") (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (ELit (LString "")))))))))
(DTest false "a triple-quoted string in a hole keeps its own layout" (EBlock (DoLet false false (PVar "inner") (EBinOp "++" (EBinOp "++" (ELit (LString "k ")) (EApp (EVar "$core.display") (EBinOp "++" (EBinOp "++" (ELit (LString "v")) (EApp (EVar "$core.display") (ELit (LInt 1)))) (ELit (LString ""))))) (ELit (LString "\n")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "<k v1\n>"))) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EVar "inner"))) (ELit (LString ">")))))))
(DTest false "indexing a string reads a codepoint" (EApp (EApp (EVar "expectEqual") (ELit (LChar "é"))) (EApp (EApp (EVar "$core.index") (ELit (LString "héllo"))) (ELit (LInt 1)))))
(DTest false "indexing past a multibyte codepoint counts codepoints" (EApp (EApp (EVar "expectEqual") (ELit (LChar "o"))) (EApp (EApp (EVar "$core.index") (ELit (LString "héllo"))) (ELit (LInt 4)))))
(DTest false "indexing the last codepoint of a wide-character string" (EApp (EApp (EVar "expectEqual") (ELit (LChar "語"))) (EApp (EApp (EVar "$core.index") (ELit (LString "日本語"))) (ELit (LInt 2)))))
(DTest false "indexing an ASCII string reads the first and last character" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LChar "a")) (ELit (LChar "f")))) (ETuple (EApp (EApp (EVar "$core.index") (ELit (LString "abcdef"))) (ELit (LInt 0))) (EApp (EApp (EVar "$core.index") (ELit (LString "abcdef"))) (ELit (LInt 5))))))
(DProp false "foldMap over a List monoid agrees with the left-nested reference" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EMethodRef "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x") (EVar "x")))) (EVar "xs"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "++" (EVar "acc") (EListLit (EVar "x") (EVar "x"))))) (EListLit)) (EVar "xs"))))
(DProp false "foldMap over a String monoid agrees with the left-nested reference" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EMethodRef "foldMap") (ELam ((PVar "x")) (EApp (EMethodRef "display") (EVar "x")))) (EVar "xs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "++" (EVar "acc") (EApp (EMethodRef "display") (EVar "x"))))) (ELit (LString ""))) (EVar "xs"))))
(DTest false "foldMap of an empty list is the monoid identity" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x")))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))))
(DTest false "foldMap applies the function in element order" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EMethodRef "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x")))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))))
(DTest false "list compare decides on the first differing element" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Lt") (EVar "Gt") (EVar "Eq"))) (ETuple (EApp (EApp (EMethodRef "compare") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 9)))) (EListLit (ELit (LInt 1)) (ELit (LInt 3)))) (EApp (EApp (EMethodRef "compare") (EListLit (ELit (LInt 2)))) (EListLit (ELit (LInt 1)) (ELit (LInt 9)))) (EApp (EApp (EMethodRef "compare") (EListLit (ELit (LInt 4)) (ELit (LInt 4)))) (EListLit (ELit (LInt 4)) (ELit (LInt 4)))))))
(DProp false "list compare is Eq exactly when the lists are equal" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EVar "xs")) (EVar "ys")) (EVar "Eq")) (EApp (EApp (EMethodRef "eq") (EVar "xs")) (EVar "ys"))))
(DTest false "foldMap over a String monoid concatenates in element order" (EApp (EApp (EVar "expectEqual") (ELit (LString "123"))) (EApp (EApp (EMethodRef "foldMap") (ELam ((PVar "x")) (EApp (EMethodRef "display") (EVar "x")))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))))
(DTest false "foldMap over a list of lists keeps the element order" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EApp (EMethodRef "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x") (EBinOp "+" (EVar "x") (ELit (LInt 1)))))) (EListLit (ELit (LInt 1)) (ELit (LInt 3))))))
(DTest false "filter keeps the elements that satisfy the predicate" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 2)) (ELit (LInt 4)))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "x")) (EApp (EVar "isEven") (EVar "x")))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))))
(DTest false "filter keeps the order of the surviving elements" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 5)) (ELit (LInt 3)) (ELit (LInt 9)))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 2))))) (EListLit (ELit (LInt 5)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 0)) (ELit (LInt 9))))))
(DTest false "filter of an empty list is empty" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))))
(DTest false "filter drops every element when none satisfies the predicate" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 10))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))))
(DTest false "xor of True and True is False" (EApp (EVar "expectFalse") (EApp (EApp (EVar "xor") (EVar "True")) (EVar "True"))))
(DTest false "xor of True and False is True" (EApp (EVar "expectTrue") (EApp (EApp (EVar "xor") (EVar "True")) (EVar "False"))))
(DTest false "xor of False and True is True" (EApp (EVar "expectTrue") (EApp (EApp (EVar "xor") (EVar "False")) (EVar "True"))))
(DTest false "xor of False and False is False" (EApp (EVar "expectFalse") (EApp (EApp (EVar "xor") (EVar "False")) (EVar "False"))))
(DTest false "string compare orders by byte, a prefix before what extends it" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Eq") (EVar "Eq") (EVar "Lt") (EVar "Gt") (EVar "Lt") (EVar "Gt") (EVar "Lt") (EVar "Gt") (EVar "Lt") (EVar "Gt") (EVar "Lt") (EVar "Gt"))) (EListLit (EApp (EApp (EMethodRef "compare") (ELit (LString ""))) (ELit (LString ""))) (EApp (EApp (EMethodRef "compare") (ELit (LString "abc"))) (ELit (LString "abc"))) (EApp (EApp (EMethodRef "compare") (ELit (LString ""))) (ELit (LString "a"))) (EApp (EApp (EMethodRef "compare") (ELit (LString "a"))) (ELit (LString ""))) (EApp (EApp (EMethodRef "compare") (ELit (LString "ab"))) (ELit (LString "abc"))) (EApp (EApp (EMethodRef "compare") (ELit (LString "abc"))) (ELit (LString "ab"))) (EApp (EApp (EMethodRef "compare") (ELit (LString "abc"))) (ELit (LString "abd"))) (EApp (EApp (EMethodRef "compare") (ELit (LString "b"))) (ELit (LString "abc"))) (EApp (EApp (EMethodRef "compare") (ELit (LString "Z"))) (ELit (LString "a"))) (EApp (EApp (EMethodRef "compare") (ELit (LString "é"))) (ELit (LString "z"))) (EApp (EApp (EMethodRef "compare") (ELit (LString "z"))) (ELit (LString "é"))) (EApp (EApp (EMethodRef "compare") (ELit (LString "😀"))) (ELit (LString "é"))))))
(DProp false "string compare agrees with the comparison operators" ((pp "a" (TyCon "String")) (pp "b" (TyCon "String"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b")) (arm (PCon "Lt") () (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "a") (EVar "b")) (EApp (EVar "not") (EBinOp ">" (EVar "a") (EVar "b")))) (EBinOp "/=" (EVar "a") (EVar "b")))) (arm (PCon "Gt") () (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "a") (EVar "b")) (EApp (EVar "not") (EBinOp "<" (EVar "a") (EVar "b")))) (EBinOp "/=" (EVar "a") (EVar "b")))) (arm (PCon "Eq") () (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EApp (EVar "not") (EBinOp "<" (EVar "a") (EVar "b")))) (EApp (EVar "not") (EBinOp ">" (EVar "a") (EVar "b")))))))
(DProp false "string compare of a shared first character agrees with the operators" ((pp "a" (TyCon "String")) (pp "b" (TyCon "String"))) (EMatch (EApp (EApp (EMethodRef "compare") (EBinOp "++" (ELit (LString "k")) (EVar "a"))) (EBinOp "++" (ELit (LString "k")) (EVar "b"))) (arm (PCon "Lt") () (EBinOp "<" (EVar "a") (EVar "b"))) (arm (PCon "Gt") () (EBinOp ">" (EVar "a") (EVar "b"))) (arm (PCon "Eq") () (EBinOp "==" (EVar "a") (EVar "b")))))
(DTest false "string compare is the order of the code points at every length" (EBlock (DoLet false false (PVar "texts") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "shared")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "rest")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "replicate") (EVar "shared")) (ELit (LChar "k"))) (EListLit (EVar "c"))) (EVar "rest")))) (EListLit (ELit (LChar "a")) (ELit (LChar "b")) (ELit (LChar "")) (ELit (LChar "é")) (ELit (LChar "中")) (ELit (LChar "😀")))))) (EListLit (EListLit) (EListLit (ELit (LChar "z"))) (EApp (EApp (EVar "replicate") (ELit (LInt 9))) (ELit (LChar "q"))))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 18)) true)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EVar "replicate") (EVar "n")) (ELit (LChar "k"))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 18)) true)))) (DoLet false false (PVar "keyed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "cs")) (ETuple (EApp (EVar "fromChars") (EVar "cs")) (EApp (EApp (EMethodRef "map") (EVar "charCode")) (EVar "cs"))))) (EVar "texts"))) (DoLet false false (PVar "wrong") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "a") (PVar "codesA"))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "b") (PVar "codesB"))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b")) (EApp (EApp (EMethodRef "compare") (EVar "codesA")) (EVar "codesB"))) (EBinOp "==" (EBinOp "<" (EVar "a") (EVar "b")) (EBinOp "<" (EVar "codesA") (EVar "codesB")))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "a") (EVar "b")))))) (EVar "keyed")))) (EVar "keyed"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "wrong")))))
(DTest false "pair compare decides on the first field" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Lt") (EVar "Gt"))) (EListLit (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 9)))) (ETuple (ELit (LInt 2)) (ELit (LInt 0)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 3)) (ELit (LInt 0)))) (ETuple (ELit (LInt 2)) (ELit (LInt 9)))))))
(DTest false "pair compare falls through to the second field on a tie" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Lt") (EVar "Gt") (EVar "Eq"))) (EListLit (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 2)))) (ETuple (ELit (LInt 1)) (ELit (LInt 3)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 3)))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 2)))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)))))))
(DTest false "triple compare decides on each field in turn" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Lt") (EVar "Lt") (EVar "Gt") (EVar "Eq"))) (EListLit (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)))) (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 9)))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "quadruple compare decides on each field in turn" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Lt") (EVar "Lt") (EVar "Lt") (EVar "Gt") (EVar "Eq"))) (EListLit (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)) (ELit (LInt 9)))) (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "quintuple compare decides on each field in turn" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Lt") (EVar "Lt") (EVar "Lt") (EVar "Lt") (EVar "Gt") (EVar "Eq"))) (EListLit (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)) (ELit (LInt 9)) (ELit (LInt 9)))) (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)) (ELit (LInt 9)))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "tuple compare returns Gt from an earlier field" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Gt") (EVar "Gt") (EVar "Gt") (EVar "Gt") (EVar "Gt") (EVar "Gt") (EVar "Gt") (EVar "Gt"))) (EListLit (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)))) (ETuple (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (ETuple (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)) (ELit (LInt 9)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (ETuple (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)) (ELit (LInt 9)) (ELit (LInt 9)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)) (ELit (LInt 9)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9)))) (EApp (EApp (EMethodRef "compare") (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0)))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 9)))))))
(DTest false "intToString renders zero, single digits, carries and negatives" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "0")) (ELit (LString "1")) (ELit (LString "-1")) (ELit (LString "9")) (ELit (LString "10")) (ELit (LString "99")) (ELit (LString "100")) (ELit (LString "-100")))) (EListLit (EApp (EVar "intToString") (ELit (LInt 0))) (EApp (EVar "intToString") (ELit (LInt 1))) (EApp (EVar "intToString") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "intToString") (ELit (LInt 9))) (EApp (EVar "intToString") (ELit (LInt 10))) (EApp (EVar "intToString") (ELit (LInt 99))) (EApp (EVar "intToString") (ELit (LInt 100))) (EApp (EVar "intToString") (EUnOp "-" (ELit (LInt 100)))))))
(DTest false "intToString renders the Int bounds and a large value exactly" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "4611686018427387903")) (ELit (LString "-4611686018427387904")) (ELit (LString "1234567890123")))) (EListLit (EApp (EVar "intToString") (ELit (LInt 4611686018427387903))) (EApp (EVar "intToString") (ELit (LInt -4611686018427387904))) (EApp (EVar "intToString") (ELit (LInt 1234567890123))))))
(DTest false "intToString cell reports its byte length as its codepoint count" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 20)) (ELit (LInt 3)))) (EListLit (EApp (EVar "stringLength") (EApp (EVar "intToString") (ELit (LInt 7)))) (EApp (EVar "stringLength") (EApp (EVar "intToString") (ELit (LInt -4611686018427387904)))) (EApp (EVar "stringLength") (EBinOp "++" (EApp (EVar "intToString") (EUnOp "-" (ELit (LInt 1)))) (ELit (LString "x")))))))
(DTest false "floatToString renders the canonical lexeme" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "0.5")) (ELit (LString "100.0")) (ELit (LString "-2.5")) (ELit (LString "1e-07")) (ELit (LString "1e+20")))) (EListLit (EApp (EVar "floatToString") (ELit (LFloat 0.5))) (EApp (EVar "floatToString") (ELit (LFloat 100.0))) (EApp (EVar "floatToString") (EUnOp "-" (ELit (LFloat 2.5)))) (EApp (EVar "floatToString") (ELit (LFloat 1e-07))) (EApp (EVar "floatToString") (ELit (LFloat 1e+20))))))
(DTest false "optionOrElse does not call the fallback for Some" (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EApp (EVar "optionOrElse") (ELam ((PVar "u")) (EApp (EVar "panic") (ELit (LString "fallback ran"))))) (EApp (EVar "Some") (ELit (LInt 1))))))
(DTest false "optionOrElse calls the fallback once for None" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "v") (EApp (EApp (EVar "optionOrElse") (ELam ((PVar "u")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1)))) (ELam ((PVar "x")) (ELit (LInt 7)))))) (EVar "None"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 7)) (ELit (LInt 1)))) (ETuple (EVar "v") (EUnOp "!" (EVar "calls")))))))
(DTest false "resultOrElse does not call the fallback for Ok" (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EApp (EVar "resultOrElse") (ELam ((PVar "e")) (EApp (EVar "panic") (ELit (LString "fallback ran"))))) (EAnnot (EApp (EVar "Ok") (ELit (LInt 1))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))
(DTest false "resultOrElse calls the fallback once with the error for Err" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "v") (EApp (EApp (EVar "resultOrElse") (ELam ((PVar "e")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1)))) (ELam ((PVar "x")) (EApp (EVar "stringLength") (EVar "e")))))) (EApp (EVar "Err") (ELit (LString "boom"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 4)) (ELit (LInt 1)))) (ETuple (EVar "v") (EUnOp "!" (EVar "calls")))))))
(DTest false "orElseWith on Some does not call the fallback" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EMethodRef "orElseWith") (EApp (EVar "Some") (ELit (LInt 1)))) (ELam ((PVar "u")) (EApp (EVar "panic") (ELit (LString "fallback ran")))))))
(DTest false "orElseWith on None calls the fallback once" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "v") (EApp (EApp (EMethodRef "orElseWith") (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyCon "Int")))) (ELam ((PVar "u")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1)))) (ELam ((PVar "x")) (EApp (EVar "Some") (ELit (LInt 7)))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 7))) (ELit (LInt 1)))) (ETuple (EVar "v") (EUnOp "!" (EVar "calls")))))))
(DTest false "orElseWith on List appends the fallback" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EMethodRef "orElseWith") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (ELam ((PVar "u")) (EListLit (ELit (LInt 3)))))))
(DTypeSig false "countedAny" (TyConstrained ((cstr "Foldable" (TyVar "t"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyVar "t") (TyCon "Int")) (TyTuple (TyCon "Bool") (TyCon "Int"))))))
(DFunDef false "countedAny" ((PVar "target") (PVar "xs")) (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "r") (EApp (EApp (EDictApp "any") (ELam ((PVar "x")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1)))) (ELam ((PVar "u")) (EBinOp "==" (EVar "x") (EVar "target")))))) (EVar "xs"))) (DoExpr (ETuple (EVar "r") (EUnOp "!" (EVar "calls"))))))
(DTypeSig false "countedAll" (TyConstrained ((cstr "Foldable" (TyVar "t"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyVar "t") (TyCon "Int")) (TyTuple (TyCon "Bool") (TyCon "Int"))))))
(DFunDef false "countedAll" ((PVar "limit") (PVar "xs")) (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "r") (EApp (EApp (EDictApp "all") (ELam ((PVar "x")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1)))) (ELam ((PVar "u")) (EBinOp "<" (EVar "x") (EVar "limit")))))) (EVar "xs"))) (DoExpr (ETuple (EVar "r") (EUnOp "!" (EVar "calls"))))))
(DTypeSig false "countedFindWith" (TyFun (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyApp (TyVar "t") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyVar "t") (TyCon "Int")) (TyTuple (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Int"))))))
(DFunDef false "countedFindWith" ((PVar "searcher") (PVar "target") (PVar "xs")) (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "r") (EApp (EApp (EVar "searcher") (ELam ((PVar "x")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1)))) (ELam ((PVar "u")) (EBinOp "==" (EVar "x") (EVar "target")))))) (EVar "xs"))) (DoExpr (ETuple (EVar "r") (EUnOp "!" (EVar "calls"))))))
(DTypeSig false "countedFind" (TyConstrained ((cstr "Foldable" (TyVar "t"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyVar "t") (TyCon "Int")) (TyTuple (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Int"))))))
(DFunDef false "countedFind" ((PVar "target") (PVar "xs")) (EApp (EApp (EApp (EVar "countedFindWith") (EDictApp "find")) (EVar "target")) (EVar "xs")))
(DTypeSig false "tenList" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "tenList" () (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 10))))
(DTypeSig false "tenArray" (TyApp (TyCon "Array") (TyCon "Int")))
(DFunDef false "tenArray" () (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 10))))
(DTypeSig false "probeTargets" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "probeTargets" () (EListLit (ELit (LInt 1)) (ELit (LInt 5)) (ELit (LInt 10)) (ELit (LInt 99))))
(DTypeSig false "expectOnBoth" (TyConstrained ((cstr "Eq" (TyVar "r")) (cstr "Debug" (TyVar "r"))) (TyFun (TyApp (TyCon "List") (TyVar "r")) (TyFun (TyApp (TyCon "List") (TyVar "r")) (TyFun (TyApp (TyCon "List") (TyVar "r")) (TyCon "Expectation"))))))
(DFunDef false "expectOnBoth" ((PVar "expected") (PVar "viaList") (PVar "viaArray")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "expected")) (EVar "viaList")) (EApp (EApp (EVar "expectEqual") (EVar "expected")) (EVar "viaArray")))))
(DTest false "any stops at the hit and runs n times on a miss" (EApp (EApp (EApp (EDictApp "expectOnBoth") (EListLit (ETuple (EVar "True") (ELit (LInt 1))) (ETuple (EVar "True") (ELit (LInt 5))) (ETuple (EVar "True") (ELit (LInt 10))) (ETuple (EVar "False") (ELit (LInt 10))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EDictApp "countedAny") (EVar "n")) (EVar "tenList")))) (EVar "probeTargets"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EDictApp "countedAny") (EVar "n")) (EVar "tenArray")))) (EVar "probeTargets"))))
(DTest false "all stops at the first failure and runs n times on success" (EApp (EApp (EApp (EDictApp "expectOnBoth") (EListLit (ETuple (EVar "False") (ELit (LInt 1))) (ETuple (EVar "False") (ELit (LInt 5))) (ETuple (EVar "False") (ELit (LInt 10))) (ETuple (EVar "True") (ELit (LInt 10))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EDictApp "countedAll") (EVar "n")) (EVar "tenList")))) (EVar "probeTargets"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EDictApp "countedAll") (EVar "n")) (EVar "tenArray")))) (EVar "probeTargets"))))
(DTest false "find returns the first hit and stops there" (EApp (EApp (EApp (EDictApp "expectOnBoth") (EListLit (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (ELit (LInt 1))) (ETuple (EApp (EVar "Some") (ELit (LInt 5))) (ELit (LInt 5))) (ETuple (EApp (EVar "Some") (ELit (LInt 10))) (ELit (LInt 10))) (ETuple (EVar "None") (ELit (LInt 10))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EDictApp "countedFind") (EVar "n")) (EVar "tenList")))) (EVar "probeTargets"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EDictApp "countedFind") (EVar "n")) (EVar "tenArray")))) (EVar "probeTargets"))))
(DTest false "find returns the first of several matches" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 4)))) (EApp (EApp (EDictApp "find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 3))))) (EListLit (ELit (LInt 1)) (ELit (LInt 4)) (ELit (LInt 9))))))
(DTypeSig false "countedArrayFind" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyTuple (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Int")))))
(DFunDef false "countedArrayFind" ((PVar "target") (PVar "xs")) (EApp (EApp (EApp (EVar "countedFindWith") (EVar "A.find")) (EVar "target")) (EVar "xs")))
(DTest false "array find returns the first hit and stops there" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (ELit (LInt 1))) (ETuple (EApp (EVar "Some") (ELit (LInt 5))) (ELit (LInt 5))) (ETuple (EApp (EVar "Some") (ELit (LInt 10))) (ELit (LInt 10))) (ETuple (EVar "None") (ELit (LInt 10))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EVar "countedArrayFind") (EVar "n")) (EVar "tenArray")))) (EVar "probeTargets"))))
(DTest false "array find on an empty array and with several matches" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 4))))) (ETuple (EApp (EApp (EVar "A.find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EAnnot (EArrayLit) (TyApp (TyCon "Array") (TyCon "Int")))) (EApp (EApp (EVar "A.find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 3))))) (EArrayLit (ELit (LInt 1)) (ELit (LInt 4)) (ELit (LInt 9)))))))
(DTest false "elem on a list finds early, middle, late and misses" (EBlock (DoLet false false (PVar "xs") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 10)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "True") (EVar "True") (EVar "True") (EVar "False"))) (EListLit (EApp (EApp (EDictApp "elem") (ELit (LInt 1))) (EVar "xs")) (EApp (EApp (EDictApp "elem") (ELit (LInt 5))) (EVar "xs")) (EApp (EApp (EDictApp "elem") (ELit (LInt 10))) (EVar "xs")) (EApp (EApp (EDictApp "elem") (ELit (LInt 99))) (EVar "xs")))))))
(DTest false "elem on an array finds early, middle, late and misses" (EBlock (DoLet false false (PVar "xs") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 10)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "True") (EVar "True") (EVar "True") (EVar "False"))) (EListLit (EApp (EApp (EDictApp "elem") (ELit (LInt 1))) (EVar "xs")) (EApp (EApp (EDictApp "elem") (ELit (LInt 5))) (EVar "xs")) (EApp (EApp (EDictApp "elem") (ELit (LInt 10))) (EVar "xs")) (EApp (EApp (EDictApp "elem") (ELit (LInt 99))) (EVar "xs")))))))
(DTest false "any, all, elem and find on empty containers" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EVar "True") (EVar "False") (EVar "None"))) (ETuple (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EAnnot (EArrayLit) (TyApp (TyCon "Array") (TyCon "Int")))) (EApp (EApp (EDictApp "elem") (ELit (LInt 1))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EDictApp "find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EAnnot (EArrayLit) (TyApp (TyCon "Array") (TyCon "Int")))))))
(DTest false "foldUntil on a list breaks with the payload and skips the rest" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "step") (ELam ((PVar "acc") (PVar "x")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1)))) (ELam ((PVar "u")) (EIf (EBinOp ">" (EVar "x") (ELit (LInt 2))) (EApp (EVar "Break") (EBinOp "*" (EVar "acc") (ELit (LInt 100)))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 300)) (ELit (LInt 3)))) (ETuple (EApp (EApp (EApp (EMethodRef "foldUntil") (EVar "step")) (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EUnOp "!" (EVar "calls")))))))
(DTest false "foldUntil on an array that never breaks folds everything" (EApp (EApp (EVar "expectEqual") (ELit (LInt 10))) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam ((PVar "acc") (PVar "x")) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x"))))) (ELit (LInt 0))) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))))
(DTest false "foldUntil default on Option and Result" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 7)) (ELit (LInt 3)) (ELit (LInt 0)))) (ETuple (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam ((PVar "acc") (PVar "x")) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x"))))) (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam ((PVar "acc") (PVar "x")) (EApp (EVar "Break") (EBinOp "+" (EVar "acc") (EVar "x"))))) (ELit (LInt 0))) (EAnnot (EApp (EVar "Ok") (ELit (LInt 3))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam ((PVar "acc") (PVar "x")) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x"))))) (ELit (LInt 0))) (EAnnot (EApp (EVar "Err") (ELit (LString "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))))
(DTest false "foldUntil default on a Map stops early" (EBlock (DoLet false false (PVar "m") (EAnnot (EHeadAnnot (EApp (EVar "$core.fromEntries") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))))) (TyApp (TyApp (TyCon "Map") (TyVar "_k")) (TyVar "_v"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 30))) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam ((PVar "acc") (PVar "x")) (EIf (EBinOp ">=" (EBinOp "+" (EVar "acc") (EVar "x")) (ELit (LInt 30))) (EApp (EVar "Break") (EBinOp "+" (EVar "acc") (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))) (ELit (LInt 0))) (EVar "m"))))))
(DTest false "List andThen concatenates in order" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 10)) (ELit (LInt 2)) (ELit (LInt 20)) (ELit (LInt 3)) (ELit (LInt 30))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))) (EListLit (ELit (LInt 1)) (ELit (LInt 3))) (EListLit (ELit (LInt 7)) (ELit (LInt 8))))) (ETuple (EApp (EApp (EMethodRef "andThen") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (ELam ((PVar "x")) (EListLit (EVar "x") (EBinOp "*" (EVar "x") (ELit (LInt 10)))))) (EApp (EApp (EMethodRef "andThen") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (ELam ((PVar "x")) (EListLit (EVar "x")))) (EApp (EApp (EMethodRef "andThen") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (ELam ((PVar "x")) (EIf (EApp (EVar "isEven") (EVar "x")) (EListLit) (EListLit (EVar "x"))))) (EApp (EApp (EMethodRef "andThen") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (ELam ((PVar "x")) (EIf (EBinOp "==" (EVar "x") (ELit (LInt 1))) (EListLit (ELit (LInt 7)) (ELit (LInt 8))) (EListLit)))))))
(DTest false "List andThen calls f once per element, left to right" (EBlock (DoLet false false (PVar "log") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EMethodRef "andThen") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (ELam ((PVar "x")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "log")))) (ELam ((PVar "u")) (EListLit (EVar "x") (EVar "x"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 3))) (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))) (ETuple (EVar "out") (EUnOp "!" (EVar "log")))))))
(DTest false "ControlFlow compares, renders and hashes by constructor and payload" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Continue") (ELit (LInt 1)))) (EApp (EVar "Continue") (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "Continue") (ELit (LInt 9)))) (EApp (EVar "Break") (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Break 2"))) (EApp (EMethodRef "debug") (EApp (EVar "Break") (ELit (LInt 2))))) (EApp (EApp (EVar "expectEqual") (EApp (EMethodRef "hash") (EApp (EVar "Continue") (ELit (LInt 3))))) (EApp (EMethodRef "hash") (EApp (EVar "Continue") (ELit (LInt 3))))))))
(DTest false "bestEffort discards an Err and an Ok alike" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit LUnit)) (EApp (EApp (EVar "bestEffort") (ELit (LString "gone already"))) (EAnnot (EApp (EVar "Err") (ELit (LString "ENOENT"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))) (EApp (EApp (EVar "expectEqual") (ELit LUnit)) (EApp (EApp (EVar "bestEffort") (ELit (LString "unused"))) (EAnnot (EApp (EVar "Ok") (ELit (LInt 1))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))))
(DTest false "Bounded Bool limits" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EAnnot (EMethodRef "minBound") (TyCon "Bool"))) (EApp (EVar "expectTrue") (EAnnot (EMethodRef "maxBound") (TyCon "Bool"))))))
(DTest false "Bounded Ordering limits" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EAnnot (EMethodRef "minBound") (TyCon "Ordering"))) (EApp (EApp (EVar "expectEqual") (EVar "Gt")) (EAnnot (EMethodRef "maxBound") (TyCon "Ordering"))) (EApp (EVar "expectTrue") (EBinOp "<=" (EAnnot (EMethodRef "minBound") (TyCon "Ordering")) (EAnnot (EMethodRef "maxBound") (TyCon "Ordering")))))))
(DProp false "Option append is associative" ((pp "a" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int")))) (pp "b" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int")))) (pp "c" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int"))))) (EBinOp "==" (EBinOp "++" (EBinOp "++" (EVar "a") (EVar "b")) (EVar "c")) (EBinOp "++" (EVar "a") (EBinOp "++" (EVar "b") (EVar "c")))))
(DProp false "None is the left identity of Option append" ((pp "a" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int"))))) (EBinOp "==" (EBinOp "++" (EAnnot (EMethodRef "empty") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int")))) (EVar "a")) (EVar "a")))
(DProp false "None is the right identity of Option append" ((pp "a" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int"))))) (EBinOp "==" (EBinOp "++" (EVar "a") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int"))))) (EVar "a")))
(DTest false "Option append lifts the payload append and skips None" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EBinOp "++" (EBinOp "++" (EApp (EVar "Some") (EListLit (ELit (LInt 1)))) (EVar "None")) (EApp (EVar "Some") (EListLit (ELit (LInt 2)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "ab")))) (EBinOp "++" (EApp (EVar "Some") (ELit (LString "a"))) (EApp (EVar "Some") (ELit (LString "b"))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyCon "String")))) (EBinOp "++" (EVar "None") (EVar "None"))))))
(DTest false "traverse over arrays collects, fails on the first None, and keeps empty empty" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EArrayLit))) (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "x")) (EApp (EVar "Some") (EVar "x")))) (EAnnot (EArrayLit) (TyApp (TyCon "Array") (TyCon "Int"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EArrayLit (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 6))))) (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "x")) (EApp (EVar "Some") (EBinOp "*" (EVar "x") (ELit (LInt 2)))))) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyApp (TyCon "Array") (TyCon "Int"))))) (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "x")) (EIf (EBinOp ">" (EVar "x") (ELit (LInt 0))) (EApp (EVar "Some") (EVar "x")) (EVar "None")))) (EArrayLit (ELit (LInt 1)) (EUnOp "-" (ELit (LInt 2))) (ELit (LInt 3))))))))
(DTest false "traverse over an array returns the first Err" (EApp (EApp (EVar "expectEqual") (EAnnot (EApp (EVar "Err") (ELit (LInt 2))) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyApp (TyCon "Array") (TyCon "Int"))))) (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "x")) (EIf (EBinOp ">" (EVar "x") (ELit (LInt 1))) (EApp (EVar "Err") (EVar "x")) (EApp (EVar "Ok") (EVar "x"))))) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))))
(DTest false "sequence over an array of Some and of Ok" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EMethodRef "sequence") (EArrayLit (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 2)))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyApp (TyCon "Array") (TyCon "Int"))))) (EApp (EMethodRef "sequence") (EArrayLit (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EApp (EVar "Err") (ELit (LString "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Array") (TyCon "Int"))))) (EApp (EMethodRef "sequence") (EArrayLit (EApp (EVar "Ok") (ELit (LInt 1))) (EApp (EVar "Err") (ELit (LString "e"))) (EApp (EVar "Ok") (ELit (LInt 3)))))))))
(DTest false "traverse over an array visits elements in index order" (EBlock (DoLet false false (PVar "log") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "x")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "log")))) (ELam ((PVar "u")) (EApp (EVar "Some") (EVar "x")))))) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))) (ETuple (EVar "out") (EUnOp "!" (EVar "log")))))))
(DTest false "traverse over 6000 elements agrees on Array and List" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 6000)) true)) (DoLet false false (PVar "onArray") (EApp (EApp (EMethodRef "map") (EVar "arrayLength")) (EApp (EApp (EMethodRef "traverse") (EVar "Some")) (EApp (EVar "arrayFromList") (EVar "xs"))))) (DoLet false false (PVar "onList") (EApp (EApp (EMethodRef "map") (EMethodRef "length")) (EApp (EApp (EMethodRef "traverse") (EVar "Some")) (EVar "xs")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 6000))) (EApp (EVar "Some") (ELit (LInt 6000))))) (ETuple (EVar "onArray") (EVar "onList"))))))
(DTest false "traverse over 5000 elements in Result and sequence over Option keep every element" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EAnnot (EApp (EVar "Ok") (ERangeList (ELit (LInt 1)) (ELit (LInt 5000)) true)) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "x")) (EApp (EVar "Ok") (EVar "x")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 5000)) true))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERangeList (ELit (LInt 1)) (ELit (LInt 5000)) true))) (EApp (EMethodRef "sequence") (EApp (EApp (EMethodRef "map") (EVar "Some")) (ERangeList (ELit (LInt 1)) (ELit (LInt 5000)) true)))))))
(DTest false "foldRight applies f to the last element first" (EBlock (DoLet false false (PVar "log") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "log")))) (ELam ((PVar "u")) (EBinOp "+" (EVar "acc") (EVar "x")))))) (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 10)) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (ETuple (EVar "out") (EUnOp "!" (EVar "log")))))))
(DTest false "foldRight past the 1024-element renderer chunk applies f last element first" (EBlock (DoLet false false (PVar "log") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "log")))) (ELam ((PVar "u")) (EBinOp "+" (EVar "acc") (ELit (LInt 1))))))) (ELit (LInt 0))) (ERangeList (ELit (LInt 1)) (ELit (LInt 2500)) true))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 2500))) (EVar "out")) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 2500)) true)) (EUnOp "!" (EVar "log"))))))))
(DTest false "traverse applies f left to right" (EBlock (DoLet false false (PVar "log") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "x")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "log")))) (ELam ((PVar "u")) (EApp (EVar "Some") (EBinOp "*" (EVar "x") (ELit (LInt 2)))))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EListLit (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 6)))) (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))) (ETuple (EVar "out") (EUnOp "!" (EVar "log")))))))
(DTest false "traverse stops calling f after the first None" (EBlock (DoLet false false (PVar "log") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "x")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "log")))) (ELam ((PVar "u")) (EIf (EBinOp ">" (EVar "x") (ELit (LInt 1))) (EVar "None") (EApp (EVar "Some") (EVar "x"))))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int")))) (EListLit (ELit (LInt 2)) (ELit (LInt 1))))) (ETuple (EVar "out") (EUnOp "!" (EVar "log")))))))
(DTest false "traverse in the List monad orders results with the first element outermost" (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 20))) (EListLit (ELit (LInt 10)) (ELit (LInt 2))) (EListLit (ELit (LInt 10)) (ELit (LInt 20))))) (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "x")) (EListLit (EVar "x") (EBinOp "*" (EVar "x") (ELit (LInt 10)))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))))
(DTest false "traverse over 2500 elements applies f left to right" (EBlock (DoLet false false (PVar "log") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "x")) (EBinOp "|>" (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "log")))) (ELam ((PVar "u")) (EApp (EVar "Some") (EVar "x")))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 2500)) true))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERangeList (ELit (LInt 1)) (ELit (LInt 2500)) true))) (EVar "out")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "reverse") (ERangeList (ELit (LInt 1)) (ELit (LInt 2500)) true))) (EUnOp "!" (EVar "log"))))))))
(DTest false "traverse over Result returns the first Err of a long list" (EApp (EApp (EVar "expectEqual") (EAnnot (EApp (EVar "Err") (ELit (LInt 1500))) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "x")) (EIf (EBinOp ">=" (EVar "x") (ELit (LInt 1500))) (EApp (EVar "Err") (EVar "x")) (EApp (EVar "Ok") (EVar "x"))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 2500)) true))))
(DData Private "LongBox" () ((variant "LongBox" (ConPos (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DImpl true "Debug" ((TyCon "LongBox")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LongBox" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "LongBox ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "numbersJoined" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "numbersJoined" ((PVar "n")) (EApp (EApp (EVar "stringJoin") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (ERangeList (ELit (LInt 1)) (EVar "n") true))))
(DTypeSig false "bracketed" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "bracketed" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "numbersJoined") (EVar "n")))) (ELit (LString "]"))))
(DTypeSig false "chunkSizes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "chunkSizes" () (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 1023)) (ELit (LInt 1024)) (ELit (LInt 1025)) (ELit (LInt 1026)) (ELit (LInt 2047)) (ELit (LInt 2048)) (ELit (LInt 2049)) (ELit (LInt 2050)) (ELit (LInt 3073))))
(DTest false "debug of a 20000-element list matches the joined reference" (EApp (EApp (EVar "expectEqual") (EApp (EVar "bracketed") (ELit (LInt 20000)))) (EApp (EMethodRef "debug") (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true))))
(DTest false "display of a 20000-element list matches the joined reference" (EApp (EApp (EVar "expectEqual") (EApp (EVar "bracketed") (ELit (LInt 20000)))) (EApp (EMethodRef "display") (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true))))
(DTest false "debug and display of lists around the 1024-element chunk boundary match the joined reference" (EBlock (DoLet false false (PVar "wrong") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EBinOp "||" (EBinOp "/=" (EApp (EMethodRef "debug") (ERangeList (ELit (LInt 1)) (EVar "n") true)) (EApp (EVar "bracketed") (EVar "n"))) (EBinOp "/=" (EApp (EMethodRef "display") (ERangeList (ELit (LInt 1)) (EVar "n") true)) (EApp (EVar "bracketed") (EVar "n")))))) (EVar "chunkSizes"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "wrong")))))
(DTest false "debug of a list of strings across a chunk boundary matches the joined reference" (EBlock (DoLet false false (PVar "words") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "w")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 2100)) true))) (DoLet false false (PVar "quoted") (EApp (EApp (EMethodRef "map") (ELam ((PVar "w")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\"")) (EVar "w") (ELit (LString "\"")))))) (EVar "words"))) (DoLet false false (PVar "want") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "stringJoin") (ELit (LString ", "))) (EVar "quoted")) (ELit (LString "]"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "want")) (EApp (EMethodRef "debug") (EVar "words"))))))
(DTest false "debug of Some, Ok and Err around a 20000-element list leaves the list bare" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true)) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "Some ")) (EApp (EVar "$core.display") (EApp (EVar "bracketed") (ELit (LInt 20000))))) (ELit (LString "")))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EVar "xs")))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "Ok ")) (EApp (EVar "$core.display") (EApp (EVar "bracketed") (ELit (LInt 20000))))) (ELit (LString "")))) (EApp (EMethodRef "debug") (EAnnot (EApp (EVar "Ok") (EVar "xs")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "Err ")) (EApp (EVar "$core.display") (EApp (EVar "bracketed") (ELit (LInt 20000))))) (ELit (LString "")))) (EApp (EMethodRef "debug") (EAnnot (EApp (EVar "Err") (EVar "xs")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "String"))))))))))
(DTest false "debug of a pair and of a derived constructor around a 20000-element list" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true)) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "bracketed") (ELit (LInt 20000))))) (ELit (LString ", 1)")))) (EApp (EMethodRef "debug") (ETuple (EVar "xs") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "LongBox ")) (EApp (EVar "$core.display") (EApp (EVar "bracketed") (ELit (LInt 20000))))) (ELit (LString "")))) (EApp (EMethodRef "debug") (EApp (EVar "LongBox") (EVar "xs")))))))))
(DTest false "foldRight over 20000 elements folds from the right" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 200010000))) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "+" (EVar "acc") (EVar "x")))) (ELit (LInt 0))) (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true)) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true))) (EApp (EApp (EVar "expectEqual") (ELit (LString "123"))) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "++" (EApp (EVar "intToString") (EVar "x")) (EVar "acc")))) (ELit (LString ""))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 2))) (EVar "x")))) (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1))))))))
(DTest false "shrink of a Result shrinks the side it holds" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (ELit (LInt 0))) (EApp (EVar "Ok") (ELit (LInt 2))))) (EApp (EMethodRef "shrink") (EAnnot (EApp (EVar "Ok") (ELit (LInt 4))) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "Int"))))) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Err") (ELit (LInt 0))) (EApp (EVar "Err") (ELit (LInt 3))))) (EApp (EMethodRef "shrink") (EAnnot (EApp (EVar "Err") (ELit (LInt 6))) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "Int"))))))))
(DTest false "shrink of a pair shrinks one component at a time, leftmost first" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 6))) (ETuple (ELit (LInt 2)) (ELit (LInt 6))) (ETuple (ELit (LInt 4)) (ELit (LInt 0))) (ETuple (ELit (LInt 4)) (ELit (LInt 3))))) (EApp (EMethodRef "shrink") (ETuple (EAnnot (ELit (LInt 4)) (TyCon "Int")) (EAnnot (ELit (LInt 6)) (TyCon "Int"))))))
(DTest false "shrink of a 5-tuple shrinks one component at a time, leftmost first" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 6)) (ELit (LInt 0)) (ELit (LInt 2))) (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 6)) (ELit (LInt 0)) (ELit (LInt 2))) (ETuple (ELit (LInt 4)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 2))) (ETuple (ELit (LInt 4)) (ELit (LInt 0)) (ELit (LInt 3)) (ELit (LInt 0)) (ELit (LInt 2))) (ETuple (ELit (LInt 4)) (ELit (LInt 0)) (ELit (LInt 6)) (ELit (LInt 0)) (ELit (LInt 0))) (ETuple (ELit (LInt 4)) (ELit (LInt 0)) (ELit (LInt 6)) (ELit (LInt 0)) (ELit (LInt 1))))) (EApp (EMethodRef "shrink") (ETuple (EAnnot (ELit (LInt 4)) (TyCon "Int")) (EAnnot (ELit (LInt 0)) (TyCon "Int")) (EAnnot (ELit (LInt 6)) (TyCon "Int")) (EAnnot (ELit (LInt 0)) (TyCon "Int")) (EAnnot (ELit (LInt 2)) (TyCon "Int"))))))
(DData Private "P" () ((variant "P" (ConPos (TyTuple (TyCon "Int") (TyCon "Bool")) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "Int")) (TyApp (TyCon "Array") (TyCon "Int"))))) ())
(DImpl false "Arbitrary" ((TyCon "P")) () ((im "arbitrary" ((PLit LUnit)) (EBlock (DoLet false false (PVar "t") (EApp (EMethodRef "arbitrary") (ELit LUnit))) (DoLet false false (PVar "r") (EApp (EMethodRef "arbitrary") (ELit LUnit))) (DoLet false false (PVar "a") (EApp (EMethodRef "arbitrary") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "P") (EVar "t")) (EVar "r")) (EVar "a")))))))
(DTypeSig false "withinBounds" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "withinBounds" ((PVar "n")) (EBinOp "&&" (EBinOp ">=" (EVar "n") (EUnOp "-" (ELit (LInt 1000)))) (EBinOp "<=" (EVar "n") (ELit (LInt 1000)))))
(DTypeSig false "withinResult" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "withinResult" ((PCon "Ok" (PVar "x"))) (EApp (EVar "withinBounds") (EVar "x")))
(DFunDef false "withinResult" ((PCon "Err" (PVar "e"))) (EApp (EVar "withinBounds") (EVar "e")))
(DProp false "Arbitrary at a pair, a Result and an Array draws within the Int bounds" ((pp "p" (TyCon "P"))) (EMatch (EVar "p") (arm (PCon "P" (PTuple (PVar "n") PWild) (PVar "r") (PVar "a")) () (EBinOp "&&" (EBinOp "&&" (EApp (EVar "withinBounds") (EVar "n")) (EApp (EVar "withinResult") (EVar "r"))) (EBinOp "<=" (EApp (EVar "arrayLength") (EVar "a")) (ELit (LInt 10)))))))
(DData Private "Wide" () ((variant "Wide" (ConPos (TyCon "Int")))) ())
(DImpl false "Debug" ((TyCon "Wide")) () ((im "debug" ((PCon "Wide" (PVar "n"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "W[")) (EApp (EApp (EVar "repeat") (EVar "n")) (ELit (LString "x"))) (ELit (LString "]")))))))
(DImpl false "Display" ((TyCon "Wide")) () ((im "display" ((PCon "Wide" (PVar "n"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "W[")) (EApp (EApp (EVar "repeat") (EVar "n")) (ELit (LString "x"))) (ELit (LString "]")))))))
(DData Private "Spaced" () ((variant "Spaced" (ConPos (TyCon "Int")))) ())
(DImpl false "Debug" ((TyCon "Spaced")) () ((im "debug" ((PCon "Spaced" (PVar "n"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "repeat") (EVar "n")) (ELit (LString "x"))) (ELit (LString "] ")))))))
(DTest false "debug of Some around a rendering of 30000 characters leaves it bare" (EApp (EApp (EVar "expectEqual") (ELit (LInt 30008))) (EApp (EVar "stringLength") (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EVar "Wide") (ELit (LInt 30000))))))))
(DTest false "debug of Ok around a rendering of 30000 characters leaves it bare" (EApp (EApp (EVar "expectEqual") (ELit (LInt 30006))) (EApp (EVar "stringLength") (EApp (EMethodRef "debug") (EAnnot (EApp (EVar "Ok") (EApp (EVar "Wide") (ELit (LInt 30000)))) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "Wide")))))))
(DTest false "debug of Err around a rendering of 30000 characters leaves it bare" (EApp (EApp (EVar "expectEqual") (ELit (LInt 30007))) (EApp (EVar "stringLength") (EApp (EMethodRef "debug") (EAnnot (EApp (EVar "Err") (EApp (EVar "Wide") (ELit (LInt 30000)))) (TyApp (TyApp (TyCon "Result") (TyCon "Wide")) (TyCon "Int")))))))
(DTest false "display of Some around a rendering of 30000 characters leaves it bare" (EApp (EApp (EVar "expectEqual") (ELit (LInt 30008))) (EApp (EVar "stringLength") (EApp (EMethodRef "display") (EApp (EVar "Some") (EApp (EVar "Wide") (ELit (LInt 30000))))))))
(DTest false "display of Ok around a rendering of 30000 characters leaves it bare" (EApp (EApp (EVar "expectEqual") (ELit (LInt 30006))) (EApp (EVar "stringLength") (EApp (EMethodRef "display") (EAnnot (EApp (EVar "Ok") (EApp (EVar "Wide") (ELit (LInt 30000)))) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "Wide")))))))
(DTest false "debug of Some around 100000 characters with a space only at the end parenthesizes" (EBlock (DoLet false false (PVar "text") (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EVar "Spaced") (ELit (LInt 99997)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 100007))) (EApp (EVar "stringLength") (EVar "text"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some ([x"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 8))) (EVar "text"))))))))
(DTypeSig false "baseHasTopLevelSpace" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "baseHasTopLevelSpace" ((PVar "chars") (PVar "i") (PVar "n") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "False") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "True") (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "("))) (EBinOp "==" (EVar "c") (ELit (LChar "[")))) (EBinOp "==" (EVar "c") (ELit (LChar "{")))) (EApp (EApp (EApp (EApp (EVar "baseHasTopLevelSpace") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar ")"))) (EBinOp "==" (EVar "c") (ELit (LChar "]")))) (EBinOp "==" (EVar "c") (ELit (LChar "}")))) (EApp (EApp (EApp (EApp (EVar "baseHasTopLevelSpace") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "baseHasTopLevelSpace") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")) (EVar "depth")))))))))
(DTypeSig false "scannedBy" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "scannedBy" ((PVar "wrap") (PVar "s")) (EBlock (DoLet false false (PVar "text") (EBinOp "++" (ELit (LString ",")) (EVar "s"))) (DoExpr (EBinOp "/=" (EApp (EVar "wrap") (EVar "text")) (EVar "text")))))
(DTypeSig false "newScan" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "newScan" ((PVar "s")) (EApp (EApp (EVar "scannedBy") (EVar "derivedDisplayWrap")) (EVar "s")))
(DTypeSig false "baseScan" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "baseScan" ((PVar "s")) (EApp (EApp (EApp (EApp (EVar "baseHasTopLevelSpace") (EApp (EVar "stringToChars") (EVar "s"))) (ELit (LInt 0))) (EApp (EVar "stringLength") (EVar "s"))) (ELit (LInt 0))))
(DTypeSig false "scanPieces" (TyApp (TyCon "Array") (TyCon "String")))
(DFunDef false "scanPieces" () (EApp (EVar "arrayFromList") (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")) (ELit (LString "d")) (ELit (LString "e")) (ELit (LString "f")) (ELit (LString "(")) (ELit (LString "(")) (ELit (LString "[")) (ELit (LString "{")) (ELit (LString ")")) (ELit (LString "]")) (ELit (LString "}")) (ELit (LString " ")) (ELit (LString "\"")) (ELit (LString "'")) (ELit (LString "g")) (ELit (LString "h")) (ELit (LString "i")) (ELit (LString "j")))))
(DTypeSig false "pieceFrom" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "pieceFrom" ((PVar "pieces") (PVar "x")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "pieces"))) (DoExpr (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "x") (EVar "n")) (EVar "n")) (EVar "n"))) (EVar "pieces")))))
(DTypeSig false "lcgNext" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "lcgNext" ((PVar "x")) (EBinOp "%" (EBinOp "+" (EBinOp "*" (EVar "x") (ELit (LInt 75))) (ELit (LInt 74))) (ELit (LInt 65537))))
(DTypeSig false "lcgPieces" (TyFun (TyFun (TyCon "Int") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "lcgPieces" ((PVar "pick") (PVar "seed") (PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "next") (EApp (EVar "lcgNext") (EVar "seed"))) (DoExpr (EBinOp "::" (EApp (EVar "pick") (EVar "next")) (EApp (EApp (EApp (EVar "lcgPieces") (EVar "pick")) (EVar "next")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))))
(DTypeSig false "scanLengths" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "scanLengths" () (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 255)) (ELit (LInt 256)) (ELit (LInt 257)) (ELit (LInt 511)) (ELit (LInt 512)) (ELit (LInt 513)) (ELit (LInt 600))))
(DTypeSig false "scanSeeds" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "scanSeeds" () (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true))
(DTypeSig false "scanStringsFrom" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "scanStringsFrom" ((PVar "pieces")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "seed")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "len")) (EApp (EVar "stringConcat") (EApp (EApp (EApp (EVar "lcgPieces") (EApp (EVar "pieceFrom") (EVar "pieces"))) (EVar "seed")) (EVar "len"))))) (EVar "scanLengths")))) (EVar "scanSeeds")))
(DTypeSig false "randomScanStrings" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "randomScanStrings" () (EApp (EVar "scanStringsFrom") (EVar "scanPieces")))
(DProp false "the chunked scan agrees with the one-frame-per-character scan" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EApp (EVar "pieceFrom") (EVar "scanPieces"))) (EVar "xs")))) (DoExpr (EBinOp "==" (EApp (EVar "newScan") (EVar "s")) (EApp (EVar "baseScan") (EVar "s"))))))
(DTest false "the chunked scan agrees with the base scan on pseudo-random strings" (EBlock (DoLet false false (PVar "disagreeing") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "/=" (EApp (EVar "newScan") (EVar "s")) (EApp (EVar "baseScan") (EVar "s"))))) (EVar "randomScanStrings"))) (DoLet false false (PVar "hits") (EApp (EApp (EMethodRef "filter") (EVar "newScan")) (EVar "randomScanStrings"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "disagreeing")) (EApp (EVar "expectTrue") (EBinOp ">" (EApp (EMethodRef "length") (EVar "hits")) (ELit (LInt 20)))) (EApp (EVar "expectTrue") (EBinOp "<" (EApp (EMethodRef "length") (EVar "hits")) (ELit (LInt 380)))))))))
(DTypeSig false "markAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "markAt" ((PVar "i") (PVar "marks")) (EApp (EApp (EVar "optionOr") (ELit (LString "a"))) (EApp (EApp (EVar "lookup") (EVar "i")) (EVar "marks"))))
(DTypeSig false "placed" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "placed" ((PVar "len") (PVar "marks")) (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EVar "markAt") (EVar "i")) (EVar "marks")))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "len") (ELit (LInt 1))) true))))
(DTypeSig false "boundaryLengths" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "boundaryLengths" () (EListLit (ELit (LInt 255)) (ELit (LInt 256)) (ELit (LInt 257)) (ELit (LInt 511)) (ELit (LInt 512)) (ELit (LInt 513))))
(DTypeSig false "boundaryPositions" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "boundaryPositions" () (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 254)) (ELit (LInt 255)) (ELit (LInt 256)) (ELit (LInt 257)) (ELit (LInt 510)) (ELit (LInt 511)) (ELit (LInt 512))))
(DTypeSig false "bareCases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))))
(DFunDef false "bareCases" () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "len")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EIf (EBinOp "<" (EVar "p") (EVar "len")) (EListLit (ETuple (EApp (EApp (EVar "placed") (EVar "len")) (EListLit (ETuple (EVar "p") (ELit (LString " "))))) (EVar "True"))) (EListLit)))) (EVar "boundaryPositions")))) (EVar "boundaryLengths")))
(DTypeSig false "bracketedCases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))))
(DFunDef false "bracketedCases" () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "len")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "q")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "p") (EVar "len")) (EBinOp "<" (EVar "q") (EVar "len"))) (EBinOp "/=" (EVar "p") (EVar "q"))) (EListLit (ETuple (EApp (EApp (EVar "placed") (EVar "len")) (EListLit (ETuple (ELit (LInt 0)) (ELit (LString "("))) (ETuple (EVar "q") (ELit (LString ")"))) (ETuple (EVar "p") (ELit (LString " "))))) (EBinOp ">" (EVar "p") (EVar "q")))) (EListLit)))) (EListLit (ELit (LInt 253)) (ELit (LInt 255)) (ELit (LInt 256)) (ELit (LInt 258)) (ELit (LInt 511)) (ELit (LInt 512)))))) (EListLit (ELit (LInt 254)) (ELit (LInt 255)) (ELit (LInt 256)) (ELit (LInt 257)) (ELit (LInt 510)) (ELit (LInt 511)) (ELit (LInt 512)))))) (EVar "boundaryLengths")))
(DTest false "a top-level space at a chunk boundary is found by both scans" (EBlock (DoLet false false (PVar "wrong") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "/=" (EApp (EVar "newScan") (EApp (EVar "fst") (EVar "c"))) (EApp (EVar "snd") (EVar "c"))) (EBinOp "/=" (EApp (EVar "baseScan") (EApp (EVar "fst") (EVar "c"))) (EApp (EVar "snd") (EVar "c")))))) (EVar "bareCases"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "wrong")) (EApp (EVar "expectTrue") (EBinOp ">" (EApp (EMethodRef "length") (EVar "bareCases")) (ELit (LInt 30)))))))))
(DTest false "a bracket closing at a chunk boundary decides the scan like the base" (EBlock (DoLet false false (PVar "wrong") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "/=" (EApp (EVar "newScan") (EApp (EVar "fst") (EVar "c"))) (EApp (EVar "snd") (EVar "c"))) (EBinOp "/=" (EApp (EVar "baseScan") (EApp (EVar "fst") (EVar "c"))) (EApp (EVar "snd") (EVar "c")))))) (EVar "bracketedCases"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "wrong")) (EApp (EVar "expectTrue") (EBinOp ">" (EApp (EMethodRef "length") (EVar "bracketedCases")) (ELit (LInt 50)))))))))
(DTest false "strings of 255 to 513 characters with no space and no bracket scan to False" (EBlock (DoLet false false (PVar "plain") (EApp (EApp (EMethodRef "map") (ELam ((PVar "len")) (EApp (EApp (EVar "repeat") (EVar "len")) (ELit (LString "a"))))) (EVar "boundaryLengths"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "False"))) (EVar "boundaryLengths"))) (EApp (EApp (EMethodRef "map") (EVar "newScan")) (EVar "plain"))))))
(DData Private "Loud" () ((variant "Loud" (ConPos (TyApp (TyCon "List") (TyCon "String"))))) ())
(DImpl true "Debug" ((TyCon "Loud")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Loud" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Loud ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Private "Tagged" () ((variant "Tagged" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DImpl true "Debug" ((TyCon "Tagged")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Tagged" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Tagged ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Private "LoudPair" () ((variant "LoudPair" (ConPos (TyTuple (TyCon "String") (TyCon "Int"))))) ())
(DImpl true "Debug" ((TyCon "LoudPair")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LoudPair" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "LoudPair ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Private "LoudChar" () ((variant "LoudChar" (ConPos (TyCon "Char")))) ())
(DImpl true "Debug" ((TyCon "LoudChar")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LoudChar" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "LoudChar ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Private "LoudStr" () ((variant "LoudStr" (ConPos (TyCon "String")))) ())
(DImpl true "Debug" ((TyCon "LoudStr")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LoudStr" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "LoudStr ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Private "LoudNest" () ((variant "LoudNest" (ConPos (TyCon "Loud")))) ())
(DImpl true "Debug" ((TyCon "LoudNest")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LoudNest" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "LoudNest ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Private "LoudRaw" () ((variant "LoudRaw" (ConPos (TyCon "Raw")))) ())
(DImpl true "Debug" ((TyCon "LoudRaw")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LoudRaw" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "LoudRaw ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Private "LoudNamed" () ((variant "LoudNamed" (ConNamed (field "items" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Debug" ((TyCon "LoudNamed")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "LoudNamed" ((rf "items" (PVar "$der$a0"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LoudNamed {")) (ELit (LString " items = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString " }"))))))))
(DData Private "Primed" () ((variant "A'" (ConPos (TyCon "Int"))) (variant "B" (ConNamed (field "x'" (TyCon "Int")))) (variant "C'd" (ConPos (TyCon "Int") (TyCon "Int")))) ())
(DImpl true "Debug" ((TyCon "Primed")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "A'" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "A' ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PRec "B" ((rf "x'" (PVar "$der$a0"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "B {")) (ELit (LString " x' = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString " }")))) (arm (PCon "C'd" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "C'd ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Private "Raw" () ((variant "Raw" (ConPos (TyCon "String")))) ())
(DImpl false "Debug" ((TyCon "Raw")) () ((im "debug" ((PCon "Raw" (PVar "s"))) (EVar "s"))))
(DTest false "debug of Some around a list whose string holds a closing bracket stays bare" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Some [\")\", \"b\"]"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EListLit (ELit (LString ")")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some [\"]\", \"b\"]"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EListLit (ELit (LString "]")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some [\"}\", \"b\"]"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EListLit (ELit (LString "}")) (ELit (LString "b")))))))))
(DTest false "debug of Some around a pair whose string holds a bracket stays bare" (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (\"a)\", 1)"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (ETuple (ELit (LString "a)")) (ELit (LInt 1)))))))
(DTest false "debug of Ok and Err around a list whose string holds a bracket stays bare" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Ok [\")\", \"b\"]"))) (EApp (EMethodRef "debug") (EAnnot (EApp (EVar "Ok") (EListLit (ELit (LString ")")) (ELit (LString "b")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Err [\")\", \"b\"]"))) (EApp (EMethodRef "debug") (EAnnot (EApp (EVar "Err") (EListLit (ELit (LString ")")) (ELit (LString "b")))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String"))))))))
(DTest false "debug of Some around a list of chars holding a closing bracket stays bare" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Some [')', 'b']"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EListLit (ELit (LChar ")")) (ELit (LChar "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some [' ', ')']"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EListLit (ELit (LChar " ")) (ELit (LChar ")")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some ['\"', 'b']"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EListLit (ELit (LChar "\"")) (ELit (LChar "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some ['\\'', 'b']"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EListLit (ELit (LChar "'")) (ELit (LChar "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some ['\\\\', 'b']"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EListLit (ELit (LChar "\\")) (ELit (LChar "b")))))))))
(DTest false "debug of Some around strings holding quotes and a backslash stays bare" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Some [\"\\\"\", \"b\"]"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EListLit (ELit (LString "\"")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some [\"a\\\\\", \"b\"]"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EListLit (ELit (LString "a\\")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some [\"'\", \"b\"]"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EListLit (ELit (LString "'")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some \"don't stop\""))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (ELit (LString "don't stop"))))))))
(DTest false "debug of Some around a constructor application holding a literal keeps its parentheses" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (Tagged \"(\" 1)"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EApp (EVar "Tagged") (ELit (LString "("))) (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (Tagged \"a b\" 1)"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EApp (EVar "Tagged") (ELit (LString "a b"))) (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ok (Tagged \"(\" 1)"))) (EApp (EMethodRef "debug") (EAnnot (EApp (EVar "Ok") (EApp (EApp (EVar "Tagged") (ELit (LString "("))) (ELit (LInt 1)))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Tagged"))))))))
(DTest false "debug of Some around a primed constructor name parenthesizes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (A' 1)"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EVar "A'") (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (B { x' = 1 })"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (ERecordCreate "B" ((fa "x'" (ELit (LInt 1)))))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (C'd 1 2)"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EApp (EVar "C'd") (ELit (LInt 1))) (ELit (LInt 2)))))))))
(DTest false "debug of Some around other renderings is unchanged" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Some 1"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (-1)"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (Some 1)"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some \"a b\""))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (ELit (LString "a b"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some ['a', 'b']"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EListLit (ELit (LChar "a")) (ELit (LChar "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "None"))) (EApp (EMethodRef "debug") (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))))
(DTest false "debug of Some and Ok around hand-written text with a lone quote parenthesizes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (11\" x 5\")"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "11\" x 5\"")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (x\"y z)"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "x\"y z")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (+'a b')"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "+'a b'")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ok (2\" by 4\")"))) (EApp (EMethodRef "debug") (EAnnot (EApp (EVar "Ok") (EApp (EVar "Raw") (ELit (LString "2\" by 4\"")))) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "Raw"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (5' 11\")"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "5' 11\"")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (f(\"a\") b)"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "f(\"a\") b")))))))))
(DTest false "debug of Some around hand-written text ending inside a literal parenthesizes" (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (x,\"a b)"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "x,\"a b")))))))
(DTest false "debug of Some around hand-written text with a literal after an equals sign parenthesizes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (k=\"a b\")"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "k=\"a b\"")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (a=\"b c\")"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "a=\"b c\"")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some name:\"a b\""))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "name:\"a b\"")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some a,\"x y\""))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "a,\"x y\"")))))))))
(DTypeSig false "asCtor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "asCtor" ((PVar "ctor") (PVar "shown")) (EBinOp "++" (EVar "ctor") (EApp (EApp (EVar "optionOr") (EVar "shown")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "Some"))) (EVar "shown")))))
(DTest false "debug of a derived constructor wraps a bracket in a string like Some does" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Loud [\")\", \"b\"]"))) (EApp (EMethodRef "debug") (EApp (EVar "Loud") (EListLit (ELit (LString ")")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Loud [\"a\", \"b\"]"))) (EApp (EMethodRef "debug") (EApp (EVar "Loud") (EListLit (ELit (LString "a")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "asCtor") (ELit (LString "Loud"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EListLit (ELit (LString ")")) (ELit (LString "b"))))))) (EApp (EMethodRef "debug") (EApp (EVar "Loud") (EListLit (ELit (LString ")")) (ELit (LString "b")))))))))
(DTest false "debug of a derived constructor wraps a pair, a char and a string like Some does" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "LoudPair (\"a)\", 1)"))) (EApp (EMethodRef "debug") (EApp (EVar "LoudPair") (ETuple (ELit (LString "a)")) (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "asCtor") (ELit (LString "LoudPair"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (ETuple (ELit (LString "a)")) (ELit (LInt 1))))))) (EApp (EMethodRef "debug") (EApp (EVar "LoudPair") (ETuple (ELit (LString "a)")) (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "LoudChar '('"))) (EApp (EMethodRef "debug") (EApp (EVar "LoudChar") (ELit (LChar "("))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "asCtor") (ELit (LString "LoudChar"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (ELit (LChar "(")))))) (EApp (EMethodRef "debug") (EApp (EVar "LoudChar") (ELit (LChar "("))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "LoudStr \"a b\""))) (EApp (EMethodRef "debug") (EApp (EVar "LoudStr") (ELit (LString "a b"))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "asCtor") (ELit (LString "LoudStr"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (ELit (LString "a b")))))) (EApp (EMethodRef "debug") (EApp (EVar "LoudStr") (ELit (LString "a b"))))))))
(DTest false "debug of a derived constructor around a derived value wraps like Some does" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "LoudNest (Loud [\")\", \"b\"])"))) (EApp (EMethodRef "debug") (EApp (EVar "LoudNest") (EApp (EVar "Loud") (EListLit (ELit (LString ")")) (ELit (LString "b"))))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "asCtor") (ELit (LString "LoudNest"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EVar "Loud") (EListLit (ELit (LString ")")) (ELit (LString "b")))))))) (EApp (EMethodRef "debug") (EApp (EVar "LoudNest") (EApp (EVar "Loud") (EListLit (ELit (LString ")")) (ELit (LString "b"))))))))))
(DTest false "debug of a derived constructor around hand-written text wraps like Some does" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "asCtor") (ELit (LString "LoudRaw"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "11\" x 5\""))))))) (EApp (EMethodRef "debug") (EApp (EVar "LoudRaw") (EApp (EVar "Raw") (ELit (LString "11\" x 5\"")))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "asCtor") (ELit (LString "LoudRaw"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "x\"y z"))))))) (EApp (EMethodRef "debug") (EApp (EVar "LoudRaw") (EApp (EVar "Raw") (ELit (LString "x\"y z")))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "asCtor") (ELit (LString "LoudRaw"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EVar "Raw") (ELit (LString "x,\"a b"))))))) (EApp (EMethodRef "debug") (EApp (EVar "LoudRaw") (EApp (EVar "Raw") (ELit (LString "x,\"a b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "LoudRaw (11\" x 5\")"))) (EApp (EMethodRef "debug") (EApp (EVar "LoudRaw") (EApp (EVar "Raw") (ELit (LString "11\" x 5\"")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "LoudRaw (x\"y z)"))) (EApp (EMethodRef "debug") (EApp (EVar "LoudRaw") (EApp (EVar "Raw") (ELit (LString "x\"y z")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "LoudRaw (x,\"a b)"))) (EApp (EMethodRef "debug") (EApp (EVar "LoudRaw") (EApp (EVar "Raw") (ELit (LString "x,\"a b")))))))))
(DTest false "debug of a derived record with named fields is not wrapped" (EApp (EApp (EVar "expectEqual") (ELit (LString "LoudNamed { items = [\")\", \"b\"] }"))) (EApp (EMethodRef "debug") (ERecordCreate "LoudNamed" ((fa "items" (EListLit (ELit (LString ")")) (ELit (LString "b")))))))))
(DTest false "display keeps the quote-blind wrap around quotes and brackets" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (don't stop)"))) (EApp (EMethodRef "display") (EApp (EVar "Some") (ELit (LString "don't stop"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (it's (a) b)"))) (EApp (EMethodRef "display") (EApp (EVar "Some") (ELit (LString "it's (a) b"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ok (say \"hi\" now)"))) (EApp (EMethodRef "display") (EAnnot (EApp (EVar "Ok") (ELit (LString "say \"hi\" now"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some [a b, c]"))) (EApp (EMethodRef "display") (EApp (EVar "Some") (EListLit (ELit (LString "a b")) (ELit (LString "c")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (x'y z'w)"))) (EApp (EMethodRef "display") (EApp (EVar "Some") (ELit (LString "x'y z'w"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some ([), b])"))) (EApp (EMethodRef "display") (EApp (EVar "Some") (EListLit (ELit (LString ")")) (ELit (LString "b")))))))))
(DTypeSig false "quoteScan" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "quoteScan" ((PVar "s")) (EApp (EApp (EVar "scannedBy") (EVar "derivedDebugWrap")) (EVar "s")))
(DTypeSig false "refOpener" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "refOpener" ((PVar "c")) (EApp (EApp (EDictApp "elem") (EVar "c")) (EListLit (ELit (LChar " ")) (ELit (LChar "(")) (ELit (LChar "[")) (ELit (LChar "{")) (ELit (LChar "|")) (ELit (LChar ",")) (ELit (LChar ":")))))
(DTypeSig false "refStep" (TyFun (TyTuple (TyCon "Bool") (TyCon "Int") (TyCon "Int") (TyCon "Char")) (TyFun (TyCon "Char") (TyTuple (TyCon "Bool") (TyCon "Int") (TyCon "Int") (TyCon "Char")))))
(DFunDef false "refStep" ((PTuple (PVar "found") (PVar "depth") (PVar "mode") (PVar "prev")) (PVar "c")) (EBlock (DoLet false false (PVar "next") (EMatch (EVar "mode") (arm (PLit (LInt 1)) () (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (ETuple (EVar "depth") (ELit (LInt 2))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (ETuple (EVar "depth") (ELit (LInt 0))) (ETuple (EVar "depth") (ELit (LInt 1)))))) (arm (PLit (LInt 2)) () (ETuple (EVar "depth") (ELit (LInt 1)))) (arm (PLit (LInt 3)) () (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (ETuple (EVar "depth") (ELit (LInt 4))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (ETuple (EVar "depth") (ELit (LInt 0))) (ETuple (EVar "depth") (ELit (LInt 3)))))) (arm (PLit (LInt 4)) () (ETuple (EVar "depth") (ELit (LInt 3)))) (arm PWild () (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EVar "refOpener") (EVar "prev"))) (ETuple (EVar "depth") (ELit (LInt 1))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (EApp (EVar "refOpener") (EVar "prev"))) (ETuple (EVar "depth") (ELit (LInt 3))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "("))) (EBinOp "==" (EVar "c") (ELit (LChar "[")))) (EBinOp "==" (EVar "c") (ELit (LChar "{")))) (ETuple (EBinOp "+" (EVar "depth") (ELit (LInt 1))) (ELit (LInt 0))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar ")"))) (EBinOp "==" (EVar "c") (ELit (LChar "]")))) (EBinOp "==" (EVar "c") (ELit (LChar "}")))) (ETuple (EBinOp "-" (EVar "depth") (ELit (LInt 1))) (ELit (LInt 0))) (ETuple (EVar "depth") (ELit (LInt 0)))))))))) (DoLet false false (PVar "atTopLevel") (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "mode") (ELit (LInt 0))) (EBinOp "==" (EVar "c") (ELit (LChar " ")))) (EBinOp "==" (EVar "depth") (ELit (LInt 0))))) (DoExpr (ETuple (EBinOp "||" (EVar "found") (EVar "atTopLevel")) (EApp (EVar "fst") (EVar "next")) (EApp (EVar "snd") (EVar "next")) (EVar "c")))))
(DTypeSig false "refQuoteScan" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "refQuoteScan" ((PVar "s")) (EBlock (DoLet false false (PTuple (PVar "found") PWild (PVar "mode") PWild) (EApp (EApp (EApp (EMethodRef "fold") (EVar "refStep")) (ETuple (EVar "False") (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LChar " ")))) (EApp (EMethodRef "toList") (EApp (EVar "stringToChars") (EVar "s"))))) (DoExpr (EBinOp "||" (EVar "found") (EBinOp "&&" (EBinOp "/=" (EVar "mode") (ELit (LInt 0))) (EApp (EVar "baseScan") (EVar "s")))))))
(DTypeSig false "spellingCases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))))
(DFunDef false "spellingCases" () (EListLit (ETuple (ELit (LString "[\")\", 1]")) (EVar "False")) (ETuple (ELit (LString "[\"]\", 1]")) (EVar "False")) (ETuple (ELit (LString "[\"}\", 1]")) (EVar "False")) (ETuple (ELit (LString "[\"(\", 1] x")) (EVar "True")) (ETuple (ELit (LString "\"a b\"")) (EVar "False")) (ETuple (ELit (LString "\"a\\\"b c\"")) (EVar "False")) (ETuple (ELit (LString "\"a\\\\\" x")) (EVar "True")) (ETuple (ELit (LString "\"a\\\\\"")) (EVar "False")) (ETuple (ELit (LString "[')', 1]")) (EVar "False")) (ETuple (ELit (LString "[' ', 1]")) (EVar "False")) (ETuple (ELit (LString "' '")) (EVar "False")) (ETuple (ELit (LString "'\"' x")) (EVar "True")) (ETuple (ELit (LString "'\\'' x")) (EVar "True")) (ETuple (ELit (LString "'\\\\' x")) (EVar "True")) (ETuple (ELit (LString "'\\'' ' ' x")) (EVar "True")) (ETuple (ELit (LString "\"a'b\" x")) (EVar "True")) (ETuple (ELit (LString "\"a'b c\"")) (EVar "False")) (ETuple (ELit (LString "A' 1")) (EVar "True")) (ETuple (ELit (LString "x1' 2")) (EVar "True")) (ETuple (ELit (LString "'a' b")) (EVar "True")) (ETuple (ELit (LString "['a', 'b']")) (EVar "False")) (ETuple (ELit (LString "a")) (EVar "False")) (ETuple (ELit (LString "a b")) (EVar "True")) (ETuple (ELit (LString "11\" x 5\"")) (EVar "True")) (ETuple (ELit (LString "x\"y z")) (EVar "True")) (ETuple (ELit (LString "+'a b'")) (EVar "True")) (ETuple (ELit (LString "2\" by 4\"")) (EVar "True")) (ETuple (ELit (LString "5' 11\"")) (EVar "True")) (ETuple (ELit (LString "f(\"a\") b")) (EVar "True")) (ETuple (ELit (LString "x,\"a b")) (EVar "True")) (ETuple (ELit (LString "x,'a b")) (EVar "True")) (ETuple (ELit (LString "{\"a\":\"x) y\"}")) (EVar "False")) (ETuple (ELit (LString "a=\"b c\"")) (EVar "True")) (ETuple (ELit (LString "[|\"a b\"|]")) (EVar "False"))))
(DTest false "each literal spelling decides the quote-aware scan and the reference alike" (EBlock (DoLet false false (PVar "wrong") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "/=" (EApp (EVar "quoteScan") (EApp (EVar "fst") (EVar "c"))) (EApp (EVar "snd") (EVar "c"))) (EBinOp "/=" (EApp (EVar "refQuoteScan") (EApp (EVar "fst") (EVar "c"))) (EApp (EVar "snd") (EVar "c")))))) (EVar "spellingCases"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "wrong")) (EApp (EApp (EVar "expectAtLeast") (ELit (LInt 34))) (EApp (EMethodRef "length") (EVar "spellingCases"))))))))
(DTypeSig false "literalCase" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "literalCase" ((PVar "len") (PVar "p") (PVar "tail")) (EBlock (DoLet false false (PVar "m") (EBinOp "-" (EBinOp "-" (EVar "len") (EVar "p")) (ELit (LInt 2)))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "repeat") (EBinOp "-" (EVar "p") (ELit (LInt 1)))) (ELit (LString "a"))) (ELit (LString ",")) (ELit (LString "\"")) (EApp (EApp (EVar "repeat") (EBinOp "/" (EVar "m") (ELit (LInt 2)))) (ELit (LString " )"))) (EApp (EApp (EVar "repeat") (EBinOp "%" (EVar "m") (ELit (LInt 2)))) (ELit (LString " "))) (ELit (LString "\"")) (EVar "tail"))))))
(DTypeSig false "crossLengths" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "crossLengths" () (EListLit (ELit (LInt 512)) (ELit (LInt 513)) (ELit (LInt 600)) (ELit (LInt 1025))))
(DTypeSig false "crossPositions" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "crossPositions" () (EListLit (ELit (LInt 250)) (ELit (LInt 251)) (ELit (LInt 252)) (ELit (LInt 253)) (ELit (LInt 254)) (ELit (LInt 255))))
(DTypeSig false "crossCases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))))
(DFunDef false "crossCases" () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "len")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EListLit (ETuple (EApp (EApp (EApp (EVar "literalCase") (EVar "len")) (EVar "p")) (ELit (LString ""))) (EVar "False")) (ETuple (EApp (EApp (EApp (EVar "literalCase") (EVar "len")) (EVar "p")) (ELit (LString " y"))) (EVar "True"))))) (EVar "crossPositions")))) (EVar "crossLengths")))
(DTest false "a literal opening at index 250 to 255 and crossing a chunk boundary hides its spaces" (EBlock (DoLet false false (PVar "wrong") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "/=" (EApp (EVar "quoteScan") (EApp (EVar "fst") (EVar "c"))) (EApp (EVar "snd") (EVar "c"))) (EBinOp "/=" (EApp (EVar "refQuoteScan") (EApp (EVar "fst") (EVar "c"))) (EApp (EVar "snd") (EVar "c")))))) (EVar "crossCases"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "wrong")) (EApp (EApp (EVar "expectEqual") (EBinOp "*" (EBinOp "*" (ELit (LInt 2)) (EApp (EMethodRef "length") (EVar "crossLengths"))) (EApp (EMethodRef "length") (EVar "crossPositions")))) (EApp (EMethodRef "length") (EVar "crossCases"))))))))
(DTypeSig false "quotePieces" (TyApp (TyCon "Array") (TyCon "String")))
(DFunDef false "quotePieces" () (EApp (EVar "arrayFromList") (EListLit (ELit (LString "a")) (ELit (LString "x")) (ELit (LString "1")) (ELit (LString "=")) (ELit (LString ":")) (ELit (LString "|")) (ELit (LString " ")) (ELit (LString " ")) (ELit (LString " ")) (ELit (LString "(")) (ELit (LString "[")) (ELit (LString ")")) (ELit (LString "]")) (ELit (LString "\"")) (ELit (LString "\"")) (ELit (LString "'")) (ELit (LString "'")) (ELit (LString "\\")) (ELit (LString ",")) (ELit (LString "{")))))
(DProp false "the quote-aware chunked scan agrees with the per-character reference" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EApp (EVar "pieceFrom") (EVar "quotePieces"))) (EVar "xs")))) (DoExpr (EBinOp "==" (EApp (EVar "quoteScan") (EVar "s")) (EApp (EVar "refQuoteScan") (EVar "s"))))))
(DTypeSig false "quoteScanStrings" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "quoteScanStrings" () (EApp (EVar "scanStringsFrom") (EVar "quotePieces")))
(DTest false "the quote-aware scan agrees with the reference on pseudo-random strings" (EBlock (DoLet false false (PVar "disagreeing") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "/=" (EApp (EVar "quoteScan") (EVar "s")) (EApp (EVar "refQuoteScan") (EVar "s"))))) (EVar "quoteScanStrings"))) (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "filter") (EVar "quoteScan")) (EVar "quoteScanStrings"))) (DoLet false false (PVar "blindOnly") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "/=" (EApp (EVar "newScan") (EVar "s")) (EApp (EVar "quoteScan") (EVar "s"))))) (EVar "quoteScanStrings"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "disagreeing")) (EApp (EApp (EVar "expectEqual") (EBinOp "*" (EApp (EMethodRef "length") (EVar "scanSeeds")) (EApp (EMethodRef "length") (EVar "scanLengths")))) (EApp (EMethodRef "length") (EVar "quoteScanStrings"))) (EApp (EVar "expectTrue") (EBinOp ">" (EApp (EMethodRef "length") (EVar "found")) (ELit (LInt 20)))) (EApp (EVar "expectTrue") (EBinOp "<" (EApp (EMethodRef "length") (EVar "found")) (ELit (LInt 380)))) (EApp (EVar "expectTrue") (EBinOp ">" (EApp (EMethodRef "length") (EVar "blindOnly")) (ELit (LInt 20)))))))))
(DTypeSig false "drawN" (TyConstrained ((cstr "Arbitrary" (TyVar "a"))) (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "drawN" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EBinOp "::" (EApp (EMethodRef "arbitrary") (ELit LUnit)) (EApp (EDictApp "drawN") (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))
(DTypeSig false "inIntRange" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "inIntRange" ((PVar "x")) (EBinOp "&&" (EBinOp ">=" (EVar "x") (EUnOp "-" (ELit (LInt 1000)))) (EBinOp "<=" (EVar "x") (ELit (LInt 1000)))))
(DTypeSig false "optInRange" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "optInRange" ((PCon "None")) (EVar "True"))
(DFunDef false "optInRange" ((PCon "Some" (PVar "x"))) (EApp (EVar "inIntRange") (EVar "x")))
(DTypeSig false "listInRange" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "listInRange" ((PVar "xs")) (EBinOp "&&" (EBinOp "<=" (EApp (EMethodRef "length") (EVar "xs")) (ELit (LInt 10))) (EApp (EApp (EDictApp "all") (EVar "inIntRange")) (EVar "xs"))))
(DProp false "Arbitrary (List a) delegates, bounds length, and is not degenerate" ((pp "_n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "draws") (EAnnot (EApp (EDictApp "drawN") (ELit (LInt 50))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))) (DoExpr (EBinOp "&&" (EApp (EApp (EDictApp "all") (EVar "listInRange")) (EVar "draws")) (EApp (EApp (EDictApp "any") (ELam ((PVar "xs")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "xs"))))) (EVar "draws"))))))
(DProp false "Arbitrary (Option a) draws both constructors and delegates" ((pp "_n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "draws") (EAnnot (EApp (EDictApp "drawN") (ELit (LInt 50))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int"))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EDictApp "all") (EVar "optInRange")) (EVar "draws")) (EApp (EApp (EDictApp "any") (EVar "isSome")) (EVar "draws"))) (EApp (EApp (EDictApp "any") (EVar "isNone")) (EVar "draws"))))))
