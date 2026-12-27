# META
source_lines=499
stages=DESUGAR,MARK
# SOURCE
-- Tests for the `^` anchor, alternation and the control-character escapes in
-- `stdlib/regex.mdk`.
--
-- A `^` that is not on every path through the pattern must not restrict the
-- search to the start of the subject, and alternation branches keep their
-- source order.

import bytes.{Bytes}
import bytes as B
import regex.{
  Match,
  Regex,
  codesOf,
  compile,
  find,
  findAll,
  findAllBytes,
  findBytes,
  findBytesFrom,
  findFrom,
  isMatch,
  matchOnce,
  mkMatch,
  mkMatchWith,
  compileOrPanic,
  searchFrom,
  searchWindow,
  atOffsets,
  bytesIn,
  clampWindow,
  windowCodes,
}
import list.{get, reverse}
import string.{fromUtf8, join, repeat, sliceClamped}
import test.{expectEqual}
import u8 as U8

-- The message of a pattern that does not compile; `Ok ()` for one that does.
compileMessage : String -> Result String Unit
compileMessage pattern = match compile pattern
  Ok _ => Ok ()
  Err e => Err e.message

foundText : String -> String -> Option String
foundText pattern subject =
  map (m => (m : Match).text) (find (compileOrPanic pattern) subject)

-- # Escapes

test "the f, v and a escapes are the form feed, the vertical tab and the bell" =
  expectEqual
    [Some "\u{0c}", Some "\u{0b}", Some "\u{07}", Some "\u{0b}", None]
    [
      foundText "\\f" "a\u{0c}b",
      foundText "\\v" "a\u{0b}b",
      foundText "\\a" "a\u{07}b",
      foundText "[\\f\\v]" "a\u{0b}b",
      foundText "[\\f\\v\\a]" "a b",
    ]

test "x with braces names a codepoint, as u with braces does" =
  expectEqual
    [Some "é", Some "é", Some "A", Some "🐟"]
    [
      foundText "\\x{e9}" "café",
      foundText "[\\x{e0}-\\x{ff}]" "café",
      foundText "\\x{41}" "BAC",
      foundText "\\x{1F41F}" "a 🐟",
    ]

test "a bad braced x escape names x in its message" =
  expectEqual
    [
      Err "\\x{} needs at least one hexadecimal digit",
      Err "\\x{ is missing its closing brace",
    ]
    [compileMessage "\\x{}", compileMessage "\\x{4"]

-- # Classes

test "a bracket first in a class is a member" =
  expectEqual
    [Some "]", Some "a", None, Some "b", Some "]]"]
    [
      foundText "[]a]" "x]y",
      foundText "[]a]" "xay",
      foundText "[^]a]" "]a",
      foundText "[^]a]" "]ab",
      foundText "[]]+" "x]]",
    ]

test "a class holding only a bracket still needs its closing bracket" =
  expectEqual
    [
      Err "character class is missing a closing ]",
      Err "character class is missing a closing ]",
    ]
    [compileMessage "[]", compileMessage "[^]"]

-- # Anchors

test "a leading ^ matches at the start" =
  expectEqual (Some "abc") (foundText "^abc" "abcabc")

test "a leading ^ does not match later in the subject" =
  expectEqual None (foundText "^abc" "xabc")

test "^ in one alternative leaves the other alternative unanchored" =
  expectEqual (Some "b") (foundText "^a|b" "xb")

test "^ inside a group in one alternative leaves the other unanchored" =
  expectEqual (Some "b") (foundText "(^a|b)" "xb")

test "a grouped ^ before an alternation leaves the other branch unanchored" =
  expectEqual (Some "b") (foundText "(^a)|b" "xb")

test "(?m)^ matches at a later line start" =
  expectEqual (Some "b") (foundText "(?m)^b" "a\nb")

-- # Alternation

test "alternation prefers the earlier branch" =
  expectEqual (Some "a") (foundText "a|ab|abc|abcd" "abcd")

test "a wide alternation finds its branch in source order" =
  expectEqual (Some "w4") (foundText "w0|w1|w2|w3|w4|w5" "xxw4w5")

test "a nested alternation keeps source priority" =
  expectEqual (Some "a") (foundText "(a|ab)|abc" "abc")

test "an empty last branch matches the empty string" =
  expectEqual (Some "") (foundText "a|b|" "x")

-- # Repeating a body that can match the empty string

-- `x*` is `(x+)?` when `x` can be empty, as in RE2: the body's first choice is
-- the empty one, so it wins at the start of the loop too.
test "a star over a body that prefers the empty string matches the empty string" =
  expectEqual
    [Some "", Some "", Some "", Some "", Some ""]
    (map
      (p => foundText p "aa")
      ["(|a)*", "(?:|a)*", "(a??)*", "(a*?)*", "(|a){2,}"])

test "a star over a body that prefers a character takes every one" =
  expectEqual
    [Some "aab", Some "aa", Some "aa", Some "aab", Some "aab"]
    (map
      (p => foundText p "aab")
      ["(a|b*)*", "(a*)*", "(a?)*", "(?:a??)*?b", "(|a)*b"])

test "a star and a plus over the same body match the same text where one is found" =
  expectEqual
    (map
      (p => foundText (p ++ "+") "aab")
      ["(|a)", "(a|)", "(b*|a)", "(a?)", "(^|a)"])
    (map
      (p => foundText (p ++ "*") "aab")
      ["(|a)", "(a|)", "(b*|a)", "(a?)", "(^|a)"])

-- # The required literal

requiredOf : String -> List String
requiredOf pattern = (compileOrPanic pattern).required

test "the required literals are the runs of characters every match contains" =
  expectEqual
    [
      ["a", "bc", "d"],
      ["abc"],
      [],
      [],
      ["ab"],
      ["call ", "@"],
      ["a"],
      [],
      ["ab"],
    ]
    [
      requiredOf "a+bc.*d",
      requiredOf "^abc$",
      requiredOf "a|b",
      requiredOf "(?i)abc",
      requiredOf "x*(ab)+c?",
      requiredOf "^(.*call [^@]*@)x?",
      requiredOf "a?a",
      requiredOf "a*",
      requiredOf "a\\bb",
    ]

test "a subject without the required literal does not match" =
  expectEqual
    [None, Some "abcd", Some "bc", None, Some "xabab"]
    [
      foundText "a+bc.*d" "aaxd",
      foundText "a+bc.*d" "xabcd",
      foundText "bc" "abcd",
      foundText "x(ab)+" "xa",
      foundText "x(ab)+" "xababa",
    ]

matchStart : Regex -> B.Bytes -> Int -> Int -> Option Int
matchStart re bytes lo hi =
  map (m => (m : Match).start) (findBytes lo hi re bytes)

test "a byte subject is read as UTF-8 and searched in order inside the window" =
  expectEqual
    [None, Some 4, None, Some 0, Some 0, None, Some 0]
    [
      matchStart
        (compileOrPanic "é")
        (B.fromArrayAssumeByteDomain [|97, 233|])
        0
        2,
      matchStart (compileOrPanic "bc") (B.encodeUtf8 "abcabc") 3 6,
      matchStart (compileOrPanic "bc") (B.encodeUtf8 "abcx") 0 2,
      matchStart (compileOrPanic "→") (B.encodeUtf8 "→") 0 3,
      matchStart (compileOrPanic "é") (B.encodeUtf8 "é") 0 2,
      matchStart (compileOrPanic "b.*a") (B.encodeUtf8 "ab") 0 2,
      matchStart (compileOrPanic "b.*a") (B.encodeUtf8 "ba") 0 2,
    ]

-- Every string over `a`, `b` and `c` of exactly `n` characters.
subjectsOf : Int -> List String
subjectsOf 0 = [""]
subjectsOf n =
  flatMap (s => ["a" ++ s, "b" ++ s, "c" ++ s]) (subjectsOf (n - 1))

-- The match the VM alone finds, with no look for the required literal first.
unfiltered : Regex -> String -> Option Match
unfiltered re s =
  map (mkMatch re s) (searchFrom re (codesOf s) 0 False False (Ref 0))

disagreements : String -> List (String, String)
disagreements pattern =
  let re = compileOrPanic pattern
  map
    (s => (pattern, s))
    (filter
      (s =>
        find re s /= unfiltered re s
          || isMatch re s /= isSome (unfiltered re s)
          || isEmpty (findAll re s) && isSome (unfiltered re s))
      (flatMap subjectsOf [0..=6]))

test "looking for the required literal first changes no answer" =
  expectEqual
    []
    (flatMap disagreements [
      "ab",
      "a+bc",
      "^abc",
      "bc$",
      "(ab)+c",
      "a.c",
      "ab|bc",
      "c(a|b)a",
      "a?bb*",
      "(a)(b)c",
      "b.*a",
      "a+b+c",
      "\\bab",
      "cab*",
    ])

-- # Searching from a position

-- `findFrom` decodes a window that starts one character before the position
-- and grows it while the search reaches its end; the answer is the one a
-- search over the whole subject gives.
fromPatterns : List String
fromPatterns = [
  "a+",
  "b",
  "a+$",
  "^a",
  "(?m)^b",
  "(?m)a$",
  "\\ba",
  "a\\b",
  "\\Bb",
  "(a|ab)(c|bcd)?",
  "a*?b",
  "éa",
  "x",
]

-- The subject repeats a short generated text, so it is longer than the first
-- window and a match can cross the window's end.
fromSubject : List Int -> String
fromSubject xs =
  let alphabet = ["a", "b", " ", "\n", "é"]
  repeat
    40
    (join "" (map (x => optionOr "a" (get ((x % 5 + 5) % 5) alphabet)) xs))

prop "a search from a position finds what a search of the whole subject finds" (xs : List Int) =
  let s = fromSubject xs
  let n = stringLength s
  let starts = [0, 1, 2, n / 3, n / 2, n - 1, n, n + 3]
  all
    (p =>
      let re = compileOrPanic p
      all
        (at =>
          findFrom at re s == matchOnce re s (max 0 (min n at)) False False)
        starts)
    fromPatterns

-- `findBytes` unpacks its window in growing pieces; the answer is the one a
-- search of the whole window unpacked at once gives.
wholeWindowFind : Regex -> B.Bytes -> Int -> Int -> Option Match
wholeWindowFind re bytes start end =
  let (lo, hi) = clampWindow (B.length bytes) start end
  let (codes, offsets) = windowCodes bytes lo hi hi
  map
    (slots =>
      mkMatchWith
        (from to => fromUtf8 (bytesIn bytes from to))
        re
        (atOffsets offsets slots))
    (searchWindow re codes (0, arrayLength codes) 0 False False (Ref 0))

prop "a byte search finds what a search of the whole window finds" (xs : List Int) =
  let bytes = B.encodeUtf8 (fromSubject xs)
  let n = B.length bytes
  let windows = [
    (0, n),
    (1, n),
    (n / 3, n),
    (n / 2, n / 2 + 300),
    (0, n - 1),
    (n - 1, n),
    (-2, n + 3),
    (n, n),
  ]
  all
    (p =>
      let re = compileOrPanic p
      all
        (w =>
          let (start, end) = w
          findBytes start end re bytes == wholeWindowFind re bytes start end)
        windows)
    fromPatterns

prop "a byte search finds the text a string search finds, at its byte offset" (xs : List Int) =
  let s = fromSubject xs
  let bytes = B.encodeUtf8 s
  all
    (p =>
      let re = compileOrPanic p
      let onBytes = findBytes 0 (B.length bytes) re bytes
      let onText = find re s
      map (m => (m : Match).text) onBytes == map (m => (m : Match).text) onText
        && map (m => (m : Match).start) onBytes
          == map
            (m => B.length (B.encodeUtf8 (sliceClamped 0 (m : Match).start s)))
            onText)
    fromPatterns

-- A match as its byte offsets and text, for comparing searches.
spanOf : Match -> (Int, Int, String)
spanOf m = (m.start, m.end, m.text)

-- The matches a loop of `findBytesFrom` finds, each search from where the
-- last match ended, one codepoint on after an empty match.
loopBytesFrom : Regex -> Bytes -> List Match
loopBytesFrom re bytes = go 0 (-1) []
  where
    n = B.length bytes
    go at prevEnd acc
      | at > n = reverse acc
      | otherwise = match findBytesFrom at 0 n re bytes
        None => reverse acc
        Some m =>
          let keep = not (m.end == m.start && m.start == prevEnd)
          let next = if m.end == m.start then nextStart bytes m.start else m.end
          go next m.end (if keep then m :: acc else acc)

-- The offset of the codepoint after the one at `at`, in valid UTF-8.
nextStart : Bytes -> Int -> Int
nextStart bytes at
  | at >= B.length bytes = at + 1
  | otherwise =
    let b = U8.toInt bytes[at]
    at
      + (if b < 128 then 1 else if b < 224 then 2 else if b < 240 then 3 else 4)

prop "findAllBytes finds what findAll finds in the text, at byte offsets" (xs : List Int) =
  let s = fromSubject xs
  let bytes = B.encodeUtf8 s
  let byteAt i = B.length (B.encodeUtf8 (sliceClamped 0 i s))
  all
    (p =>
      let re = compileOrPanic p
      map spanOf (findAllBytes 0 (B.length bytes) re bytes)
        == map
          (m => (
            byteAt (m : Match).start,
            byteAt (m : Match).end,
            (m : Match).text,
          ))
          (findAll re s))
    fromPatterns

prop "a loop of findBytesFrom finds what findAllBytes finds" (xs : List Int) =
  let bytes = B.encodeUtf8 (fromSubject xs)
  all
    (p =>
      let re = compileOrPanic p
      map spanOf (loopBytesFrom re bytes)
        == map spanOf (findAllBytes 0 (B.length bytes) re bytes))
    fromPatterns

test "a search from a position keeps the window's anchors" =
  expectEqual
    [Some 0, None, Some 2]
    [
      map
        (m => (m : Match).start)
        (findBytesFrom 0 0 6 (compileOrPanic "^ab") (B.encodeUtf8 "ababab")),
      map
        (m => (m : Match).start)
        (findBytesFrom 2 0 6 (compileOrPanic "^ab") (B.encodeUtf8 "ababab")),
      map
        (m => (m : Match).start)
        (findBytesFrom 1 0 3 (compileOrPanic "(?m)^b") (B.encodeUtf8 "a\nb")),
    ]

-- Pieces of bytes, valid and not: a stray continuation byte, a lead with no
-- continuation, and a sequence cut off after its first two bytes.
invalidPieces : List (List Int)
invalidPieces = [[97], [98], [255], [128], [195], [226, 130], [226, 130, 172]]

prop "a byte search reads bytes that are not UTF-8 as decodeUtf8Lossy reads them" (xs : List Int) =
  let bytes =
    B.fromArrayAssumeByteDomain
      (arrayFromList
        (flatMap (x => optionOr [97] (get ((x % 7 + 7) % 7) invalidPieces)) xs))
  let text = B.decodeUtf8Lossy bytes
  all
    (p =>
      let re = compileOrPanic p
      map (m => (m : Match).text) (findBytes 0 (B.length bytes) re bytes)
        == map (m => (m : Match).text) (find re text))
    ["a.b", "a..b", "\\u{FFFD}+", "€", "a\\u{FFFD}b", "^.", ".$", "b.*a"]

test "a literal outside ASCII is found in bytes, past the required-literal check" =
  expectEqual
    (Some (3, 8, "café"))
    (map
      (m => (m.start, m.end, m.text))
      (findBytes 0 9 (compileOrPanic "café") (B.encodeUtf8 "un café")))

test "a codepoint across the first piece's end is read whole" =
  let bytes = B.encodeUtf8 (repeat 255 "a" ++ "éb")
  expectEqual
    (Some (255, 258, "éb"))
    (map
      (m => (m.start, m.end, m.text))
      (findBytes 0 258 (compileOrPanic "éb") bytes))

test "a window that starts inside a codepoint reads its first byte as U+FFFD" =
  expectEqual
    (Some (1, 2, "\u{fffd}"))
    (map
      (m => (m.start, m.end, m.text))
      (findBytes 1 2 (compileOrPanic ".") (B.encodeUtf8 "é")))

test "a byte match may run past the first piece of its window" =
  let bytes = B.encodeUtf8 (repeat 1000 "a")
  expectEqual
    [Some (3, 1000), Some (0, 1000), Some (3, 700), Some (999, 1000)]
    [
      map
        (m => (m.start, m.end))
        (findBytes 3 1000 (compileOrPanic "a+$") bytes),
      map
        (m => (m.start, m.end))
        (findBytes 0 1000 (compileOrPanic "a+") bytes),
      map
        (m => (m.start, m.end))
        (findBytes 3 700 (compileOrPanic "^a+$") bytes),
      map
        (m => (m.start, m.end))
        (findBytes 999 1000 (compileOrPanic "a$") bytes),
    ]

test "a match from a position may run past the first window" =
  let s = repeat 1000 "a"
  expectEqual
    [Some (3, 1000), Some (0, 1000), None, Some (999, 1000)]
    [
      map (m => (m.start, m.end)) (findFrom 3 (compileOrPanic "a+$") s),
      map (m => (m.start, m.end)) (findFrom 0 (compileOrPanic "a+") s),
      map (m => (m.start, m.end)) (findFrom 3 (compileOrPanic "\\ba") s),
      map (m => (m.start, m.end)) (findFrom 999 (compileOrPanic "a$") s),
    ]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("regex") ((mem "Match" false) (mem "Regex" false) (mem "codesOf" false) (mem "compile" false) (mem "find" false) (mem "findAll" false) (mem "findAllBytes" false) (mem "findBytes" false) (mem "findBytesFrom" false) (mem "findFrom" false) (mem "isMatch" false) (mem "matchOnce" false) (mem "mkMatch" false) (mem "mkMatchWith" false) (mem "compileOrPanic" false) (mem "searchFrom" false) (mem "searchWindow" false) (mem "atOffsets" false) (mem "bytesIn" false) (mem "clampWindow" false) (mem "windowCodes" false))))
(DUse false (UseGroup ("list") ((mem "get" false) (mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "fromUtf8" false) (mem "join" false) (mem "repeat" false) (mem "sliceClamped" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DUse false (UseAlias ("u8") "U8"))
(DTypeSig false "compileMessage" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "compileMessage" ((PVar "pattern")) (EMatch (EApp (EVar "compile") (EVar "pattern")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EFieldAccess (EVar "e") "message")))))
(DTypeSig false "foundText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "foundText" ((PVar "pattern") (PVar "subject")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "text"))) (EApp (EApp (EVar "find") (EApp (EVar "compileOrPanic") (EVar "pattern"))) (EVar "subject"))))
(DTest false "the f, v and a escapes are the form feed, the vertical tab and the bell" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString "\u{0c}"))) (EApp (EVar "Some") (ELit (LString "\u{0b}"))) (EApp (EVar "Some") (ELit (LString "\u{07}"))) (EApp (EVar "Some") (ELit (LString "\u{0b}"))) (EVar "None"))) (EListLit (EApp (EApp (EVar "foundText") (ELit (LString "\\f"))) (ELit (LString "a\u{0c}b"))) (EApp (EApp (EVar "foundText") (ELit (LString "\\v"))) (ELit (LString "a\u{0b}b"))) (EApp (EApp (EVar "foundText") (ELit (LString "\\a"))) (ELit (LString "a\u{07}b"))) (EApp (EApp (EVar "foundText") (ELit (LString "[\\f\\v]"))) (ELit (LString "a\u{0b}b"))) (EApp (EApp (EVar "foundText") (ELit (LString "[\\f\\v\\a]"))) (ELit (LString "a b"))))))
(DTest false "x with braces names a codepoint, as u with braces does" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString "é"))) (EApp (EVar "Some") (ELit (LString "é"))) (EApp (EVar "Some") (ELit (LString "A"))) (EApp (EVar "Some") (ELit (LString "🐟"))))) (EListLit (EApp (EApp (EVar "foundText") (ELit (LString "\\x{e9}"))) (ELit (LString "café"))) (EApp (EApp (EVar "foundText") (ELit (LString "[\\x{e0}-\\x{ff}]"))) (ELit (LString "café"))) (EApp (EApp (EVar "foundText") (ELit (LString "\\x{41}"))) (ELit (LString "BAC"))) (EApp (EApp (EVar "foundText") (ELit (LString "\\x{1F41F}"))) (ELit (LString "a 🐟"))))))
(DTest false "a bad braced x escape names x in its message" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Err") (ELit (LString "\\x{} needs at least one hexadecimal digit"))) (EApp (EVar "Err") (ELit (LString "\\x{ is missing its closing brace"))))) (EListLit (EApp (EVar "compileMessage") (ELit (LString "\\x{}"))) (EApp (EVar "compileMessage") (ELit (LString "\\x{4"))))))
(DTest false "a bracket first in a class is a member" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString "]"))) (EApp (EVar "Some") (ELit (LString "a"))) (EVar "None") (EApp (EVar "Some") (ELit (LString "b"))) (EApp (EVar "Some") (ELit (LString "]]"))))) (EListLit (EApp (EApp (EVar "foundText") (ELit (LString "[]a]"))) (ELit (LString "x]y"))) (EApp (EApp (EVar "foundText") (ELit (LString "[]a]"))) (ELit (LString "xay"))) (EApp (EApp (EVar "foundText") (ELit (LString "[^]a]"))) (ELit (LString "]a"))) (EApp (EApp (EVar "foundText") (ELit (LString "[^]a]"))) (ELit (LString "]ab"))) (EApp (EApp (EVar "foundText") (ELit (LString "[]]+"))) (ELit (LString "x]]"))))))
(DTest false "a class holding only a bracket still needs its closing bracket" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Err") (ELit (LString "character class is missing a closing ]"))) (EApp (EVar "Err") (ELit (LString "character class is missing a closing ]"))))) (EListLit (EApp (EVar "compileMessage") (ELit (LString "[]"))) (EApp (EVar "compileMessage") (ELit (LString "[^]"))))))
(DTest false "a leading ^ matches at the start" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "abc")))) (EApp (EApp (EVar "foundText") (ELit (LString "^abc"))) (ELit (LString "abcabc")))))
(DTest false "a leading ^ does not match later in the subject" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "foundText") (ELit (LString "^abc"))) (ELit (LString "xabc")))))
(DTest false "^ in one alternative leaves the other alternative unanchored" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "b")))) (EApp (EApp (EVar "foundText") (ELit (LString "^a|b"))) (ELit (LString "xb")))))
(DTest false "^ inside a group in one alternative leaves the other unanchored" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "b")))) (EApp (EApp (EVar "foundText") (ELit (LString "(^a|b)"))) (ELit (LString "xb")))))
(DTest false "a grouped ^ before an alternation leaves the other branch unanchored" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "b")))) (EApp (EApp (EVar "foundText") (ELit (LString "(^a)|b"))) (ELit (LString "xb")))))
(DTest false "(?m)^ matches at a later line start" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "b")))) (EApp (EApp (EVar "foundText") (ELit (LString "(?m)^b"))) (ELit (LString "a\nb")))))
(DTest false "alternation prefers the earlier branch" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "a")))) (EApp (EApp (EVar "foundText") (ELit (LString "a|ab|abc|abcd"))) (ELit (LString "abcd")))))
(DTest false "a wide alternation finds its branch in source order" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "w4")))) (EApp (EApp (EVar "foundText") (ELit (LString "w0|w1|w2|w3|w4|w5"))) (ELit (LString "xxw4w5")))))
(DTest false "a nested alternation keeps source priority" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "a")))) (EApp (EApp (EVar "foundText") (ELit (LString "(a|ab)|abc"))) (ELit (LString "abc")))))
(DTest false "an empty last branch matches the empty string" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "")))) (EApp (EApp (EVar "foundText") (ELit (LString "a|b|"))) (ELit (LString "x")))))
(DTest false "a star over a body that prefers the empty string matches the empty string" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString ""))) (EApp (EVar "Some") (ELit (LString ""))) (EApp (EVar "Some") (ELit (LString ""))) (EApp (EVar "Some") (ELit (LString ""))) (EApp (EVar "Some") (ELit (LString ""))))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "foundText") (EVar "p")) (ELit (LString "aa"))))) (EListLit (ELit (LString "(|a)*")) (ELit (LString "(?:|a)*")) (ELit (LString "(a??)*")) (ELit (LString "(a*?)*")) (ELit (LString "(|a){2,}"))))))
(DTest false "a star over a body that prefers a character takes every one" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString "aab"))) (EApp (EVar "Some") (ELit (LString "aa"))) (EApp (EVar "Some") (ELit (LString "aa"))) (EApp (EVar "Some") (ELit (LString "aab"))) (EApp (EVar "Some") (ELit (LString "aab"))))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "foundText") (EVar "p")) (ELit (LString "aab"))))) (EListLit (ELit (LString "(a|b*)*")) (ELit (LString "(a*)*")) (ELit (LString "(a?)*")) (ELit (LString "(?:a??)*?b")) (ELit (LString "(|a)*b"))))))
(DTest false "a star and a plus over the same body match the same text where one is found" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "foundText") (EBinOp "++" (EVar "p") (ELit (LString "+")))) (ELit (LString "aab"))))) (EListLit (ELit (LString "(|a)")) (ELit (LString "(a|)")) (ELit (LString "(b*|a)")) (ELit (LString "(a?)")) (ELit (LString "(^|a)"))))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "foundText") (EBinOp "++" (EVar "p") (ELit (LString "*")))) (ELit (LString "aab"))))) (EListLit (ELit (LString "(|a)")) (ELit (LString "(a|)")) (ELit (LString "(b*|a)")) (ELit (LString "(a?)")) (ELit (LString "(^|a)"))))))
(DTypeSig false "requiredOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "requiredOf" ((PVar "pattern")) (EFieldAccess (EApp (EVar "compileOrPanic") (EVar "pattern")) "required"))
(DTest false "the required literals are the runs of characters every match contains" (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "bc")) (ELit (LString "d"))) (EListLit (ELit (LString "abc"))) (EListLit) (EListLit) (EListLit (ELit (LString "ab"))) (EListLit (ELit (LString "call ")) (ELit (LString "@"))) (EListLit (ELit (LString "a"))) (EListLit) (EListLit (ELit (LString "ab"))))) (EListLit (EApp (EVar "requiredOf") (ELit (LString "a+bc.*d"))) (EApp (EVar "requiredOf") (ELit (LString "^abc$"))) (EApp (EVar "requiredOf") (ELit (LString "a|b"))) (EApp (EVar "requiredOf") (ELit (LString "(?i)abc"))) (EApp (EVar "requiredOf") (ELit (LString "x*(ab)+c?"))) (EApp (EVar "requiredOf") (ELit (LString "^(.*call [^@]*@)x?"))) (EApp (EVar "requiredOf") (ELit (LString "a?a"))) (EApp (EVar "requiredOf") (ELit (LString "a*"))) (EApp (EVar "requiredOf") (ELit (LString "a\\bb"))))))
(DTest false "a subject without the required literal does not match" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "None") (EApp (EVar "Some") (ELit (LString "abcd"))) (EApp (EVar "Some") (ELit (LString "bc"))) (EVar "None") (EApp (EVar "Some") (ELit (LString "xabab"))))) (EListLit (EApp (EApp (EVar "foundText") (ELit (LString "a+bc.*d"))) (ELit (LString "aaxd"))) (EApp (EApp (EVar "foundText") (ELit (LString "a+bc.*d"))) (ELit (LString "xabcd"))) (EApp (EApp (EVar "foundText") (ELit (LString "bc"))) (ELit (LString "abcd"))) (EApp (EApp (EVar "foundText") (ELit (LString "x(ab)+"))) (ELit (LString "xa"))) (EApp (EApp (EVar "foundText") (ELit (LString "x(ab)+"))) (ELit (LString "xababa"))))))
(DTypeSig false "matchStart" (TyFun (TyCon "Regex") (TyFun (TyCon "B.Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "matchStart" ((PVar "re") (PVar "bytes") (PVar "lo") (PVar "hi")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "start"))) (EApp (EApp (EApp (EApp (EVar "findBytes") (EVar "lo")) (EVar "hi")) (EVar "re")) (EVar "bytes"))))
(DTest false "a byte subject is read as UTF-8 and searched in order inside the window" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "None") (EApp (EVar "Some") (ELit (LInt 4))) (EVar "None") (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (ELit (LInt 0))))) (EListLit (EApp (EApp (EApp (EApp (EVar "matchStart") (EApp (EVar "compileOrPanic") (ELit (LString "é")))) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 97)) (ELit (LInt 233))))) (ELit (LInt 0))) (ELit (LInt 2))) (EApp (EApp (EApp (EApp (EVar "matchStart") (EApp (EVar "compileOrPanic") (ELit (LString "bc")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "abcabc")))) (ELit (LInt 3))) (ELit (LInt 6))) (EApp (EApp (EApp (EApp (EVar "matchStart") (EApp (EVar "compileOrPanic") (ELit (LString "bc")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "abcx")))) (ELit (LInt 0))) (ELit (LInt 2))) (EApp (EApp (EApp (EApp (EVar "matchStart") (EApp (EVar "compileOrPanic") (ELit (LString "→")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "→")))) (ELit (LInt 0))) (ELit (LInt 3))) (EApp (EApp (EApp (EApp (EVar "matchStart") (EApp (EVar "compileOrPanic") (ELit (LString "é")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "é")))) (ELit (LInt 0))) (ELit (LInt 2))) (EApp (EApp (EApp (EApp (EVar "matchStart") (EApp (EVar "compileOrPanic") (ELit (LString "b.*a")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "ab")))) (ELit (LInt 0))) (ELit (LInt 2))) (EApp (EApp (EApp (EApp (EVar "matchStart") (EApp (EVar "compileOrPanic") (ELit (LString "b.*a")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "ba")))) (ELit (LInt 0))) (ELit (LInt 2))))))
(DTypeSig false "subjectsOf" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "subjectsOf" ((PLit (LInt 0))) (EListLit (ELit (LString ""))))
(DFunDef false "subjectsOf" ((PVar "n")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "s")) (EListLit (EBinOp "++" (ELit (LString "a")) (EVar "s")) (EBinOp "++" (ELit (LString "b")) (EVar "s")) (EBinOp "++" (ELit (LString "c")) (EVar "s"))))) (EApp (EVar "subjectsOf") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))
(DTypeSig false "unfiltered" (TyFun (TyCon "Regex") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Match")))))
(DFunDef false "unfiltered" ((PVar "re") (PVar "s")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "mkMatch") (EVar "re")) (EVar "s"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "searchFrom") (EVar "re")) (EApp (EVar "codesOf") (EVar "s"))) (ELit (LInt 0))) (EVar "False")) (EVar "False")) (EApp (EVar "Ref") (ELit (LInt 0))))))
(DTypeSig false "disagreements" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "disagreements" ((PVar "pattern")) (EBlock (DoLet false false (PVar "re") (EApp (EVar "compileOrPanic") (EVar "pattern"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EVar "pattern") (EVar "s")))) (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EApp (EVar "find") (EVar "re")) (EVar "s")) (EApp (EApp (EVar "unfiltered") (EVar "re")) (EVar "s"))) (EBinOp "/=" (EApp (EApp (EVar "isMatch") (EVar "re")) (EVar "s")) (EApp (EVar "isSome") (EApp (EApp (EVar "unfiltered") (EVar "re")) (EVar "s"))))) (EBinOp "&&" (EApp (EVar "isEmpty") (EApp (EApp (EVar "findAll") (EVar "re")) (EVar "s"))) (EApp (EVar "isSome") (EApp (EApp (EVar "unfiltered") (EVar "re")) (EVar "s"))))))) (EApp (EApp (EVar "flatMap") (EVar "subjectsOf")) (ERangeList (ELit (LInt 0)) (ELit (LInt 6)) true)))))))
(DTest false "looking for the required literal first changes no answer" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "flatMap") (EVar "disagreements")) (EListLit (ELit (LString "ab")) (ELit (LString "a+bc")) (ELit (LString "^abc")) (ELit (LString "bc$")) (ELit (LString "(ab)+c")) (ELit (LString "a.c")) (ELit (LString "ab|bc")) (ELit (LString "c(a|b)a")) (ELit (LString "a?bb*")) (ELit (LString "(a)(b)c")) (ELit (LString "b.*a")) (ELit (LString "a+b+c")) (ELit (LString "\\bab")) (ELit (LString "cab*"))))))
(DTypeSig false "fromPatterns" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "fromPatterns" () (EListLit (ELit (LString "a+")) (ELit (LString "b")) (ELit (LString "a+$")) (ELit (LString "^a")) (ELit (LString "(?m)^b")) (ELit (LString "(?m)a$")) (ELit (LString "\\ba")) (ELit (LString "a\\b")) (ELit (LString "\\Bb")) (ELit (LString "(a|ab)(c|bcd)?")) (ELit (LString "a*?b")) (ELit (LString "éa")) (ELit (LString "x"))))
(DTypeSig false "fromSubject" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "fromSubject" ((PVar "xs")) (EBlock (DoLet false false (PVar "alphabet") (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString " ")) (ELit (LString "\n")) (ELit (LString "é")))) (DoExpr (EApp (EApp (EVar "repeat") (ELit (LInt 40))) (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EVar "optionOr") (ELit (LString "a"))) (EApp (EApp (EVar "get") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "x") (ELit (LInt 5))) (ELit (LInt 5))) (ELit (LInt 5)))) (EVar "alphabet"))))) (EVar "xs")))))))
(DProp false "a search from a position finds what a search of the whole subject finds" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "fromSubject") (EVar "xs"))) (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoLet false false (PVar "starts") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (EBinOp "/" (EVar "n") (ELit (LInt 3))) (EBinOp "/" (EVar "n") (ELit (LInt 2))) (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "p")) (EBlock (DoLet false false (PVar "re") (EApp (EVar "compileOrPanic") (EVar "p"))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "at")) (EBinOp "==" (EApp (EApp (EApp (EVar "findFrom") (EVar "at")) (EVar "re")) (EVar "s")) (EApp (EApp (EApp (EApp (EApp (EVar "matchOnce") (EVar "re")) (EVar "s")) (EApp (EApp (EVar "max") (ELit (LInt 0))) (EApp (EApp (EVar "min") (EVar "n")) (EVar "at")))) (EVar "False")) (EVar "False"))))) (EVar "starts")))))) (EVar "fromPatterns")))))
(DTypeSig false "wholeWindowFind" (TyFun (TyCon "Regex") (TyFun (TyCon "B.Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Match")))))))
(DFunDef false "wholeWindowFind" ((PVar "re") (PVar "bytes") (PVar "start") (PVar "end")) (EBlock (DoLet false false (PTuple (PVar "lo") (PVar "hi")) (EApp (EApp (EApp (EVar "clampWindow") (EApp (EVar "B.length") (EVar "bytes"))) (EVar "start")) (EVar "end"))) (DoLet false false (PTuple (PVar "codes") (PVar "offsets")) (EApp (EApp (EApp (EApp (EVar "windowCodes") (EVar "bytes")) (EVar "lo")) (EVar "hi")) (EVar "hi"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "slots")) (EApp (EApp (EApp (EVar "mkMatchWith") (ELam ((PVar "from") (PVar "to")) (EApp (EVar "fromUtf8") (EApp (EApp (EApp (EVar "bytesIn") (EVar "bytes")) (EVar "from")) (EVar "to"))))) (EVar "re")) (EApp (EApp (EVar "atOffsets") (EVar "offsets")) (EVar "slots"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "searchWindow") (EVar "re")) (EVar "codes")) (ETuple (ELit (LInt 0)) (EApp (EVar "arrayLength") (EVar "codes")))) (ELit (LInt 0))) (EVar "False")) (EVar "False")) (EApp (EVar "Ref") (ELit (LInt 0))))))))
(DProp false "a byte search finds what a search of the whole window finds" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "B.encodeUtf8") (EApp (EVar "fromSubject") (EVar "xs")))) (DoLet false false (PVar "n") (EApp (EVar "B.length") (EVar "bytes"))) (DoLet false false (PVar "windows") (EListLit (ETuple (ELit (LInt 0)) (EVar "n")) (ETuple (ELit (LInt 1)) (EVar "n")) (ETuple (EBinOp "/" (EVar "n") (ELit (LInt 3))) (EVar "n")) (ETuple (EBinOp "/" (EVar "n") (ELit (LInt 2))) (EBinOp "+" (EBinOp "/" (EVar "n") (ELit (LInt 2))) (ELit (LInt 300)))) (ETuple (ELit (LInt 0)) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (ETuple (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "n")) (ETuple (EUnOp "-" (ELit (LInt 2))) (EBinOp "+" (EVar "n") (ELit (LInt 3)))) (ETuple (EVar "n") (EVar "n")))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "p")) (EBlock (DoLet false false (PVar "re") (EApp (EVar "compileOrPanic") (EVar "p"))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "w")) (EBlock (DoLet false false (PTuple (PVar "start") (PVar "end")) (EVar "w")) (DoExpr (EBinOp "==" (EApp (EApp (EApp (EApp (EVar "findBytes") (EVar "start")) (EVar "end")) (EVar "re")) (EVar "bytes")) (EApp (EApp (EApp (EApp (EVar "wholeWindowFind") (EVar "re")) (EVar "bytes")) (EVar "start")) (EVar "end"))))))) (EVar "windows")))))) (EVar "fromPatterns")))))
(DProp false "a byte search finds the text a string search finds, at its byte offset" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "fromSubject") (EVar "xs"))) (DoLet false false (PVar "bytes") (EApp (EVar "B.encodeUtf8") (EVar "s"))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "p")) (EBlock (DoLet false false (PVar "re") (EApp (EVar "compileOrPanic") (EVar "p"))) (DoLet false false (PVar "onBytes") (EApp (EApp (EApp (EApp (EVar "findBytes") (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bytes"))) (EVar "re")) (EVar "bytes"))) (DoLet false false (PVar "onText") (EApp (EApp (EVar "find") (EVar "re")) (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "text"))) (EVar "onBytes")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "text"))) (EVar "onText"))) (EBinOp "==" (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "start"))) (EVar "onBytes")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EVar "B.length") (EApp (EVar "B.encodeUtf8") (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 0))) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "start")) (EVar "s")))))) (EVar "onText")))))))) (EVar "fromPatterns")))))
(DTypeSig false "spanOf" (TyFun (TyCon "Match") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))
(DFunDef false "spanOf" ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end") (EFieldAccess (EVar "m") "text")))
(DTypeSig false "loopBytesFrom" (TyFun (TyCon "Regex") (TyFun (TyCon "Bytes") (TyApp (TyCon "List") (TyCon "Match")))))
(DFunDef false "loopBytesFrom" ((PVar "re") (PVar "bytes")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "B.length") (EVar "bytes")))) (lgb "go" (clause ((PVar "at") (PVar "prevEnd") (PVar "acc")) (EIf (EBinOp ">" (EVar "at") (EVar "n")) (EApp (EVar "reverse") (EVar "acc")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findBytesFrom") (EVar "at")) (ELit (LInt 0))) (EVar "n")) (EVar "re")) (EVar "bytes")) (arm (PCon "None") () (EApp (EVar "reverse") (EVar "acc"))) (arm (PCon "Some" (PVar "m")) () (EBlock (DoLet false false (PVar "keep") (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "m") "end") (EFieldAccess (EVar "m") "start")) (EBinOp "==" (EFieldAccess (EVar "m") "start") (EVar "prevEnd"))))) (DoLet false false (PVar "next") (EIf (EBinOp "==" (EFieldAccess (EVar "m") "end") (EFieldAccess (EVar "m") "start")) (EApp (EApp (EVar "nextStart") (EVar "bytes")) (EFieldAccess (EVar "m") "start")) (EFieldAccess (EVar "m") "end"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "next")) (EFieldAccess (EVar "m") "end")) (EIf (EVar "keep") (EBinOp "::" (EVar "m") (EVar "acc")) (EVar "acc"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EUnOp "-" (ELit (LInt 1)))) (EListLit))))
(DTypeSig false "nextStart" (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "nextStart" ((PVar "bytes") (PVar "at")) (EIf (EBinOp ">=" (EVar "at") (EApp (EVar "B.length") (EVar "bytes"))) (EBinOp "+" (EVar "at") (ELit (LInt 1))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "b") (EApp (EVar "U8.toInt") (EApp (EApp (EVar "$core.index") (EVar "bytes")) (EVar "at")))) (DoExpr (EBinOp "+" (EVar "at") (EIf (EBinOp "<" (EVar "b") (ELit (LInt 128))) (ELit (LInt 1)) (EIf (EBinOp "<" (EVar "b") (ELit (LInt 224))) (ELit (LInt 2)) (EIf (EBinOp "<" (EVar "b") (ELit (LInt 240))) (ELit (LInt 3)) (ELit (LInt 4)))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DProp false "findAllBytes finds what findAll finds in the text, at byte offsets" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "fromSubject") (EVar "xs"))) (DoLet false false (PVar "bytes") (EApp (EVar "B.encodeUtf8") (EVar "s"))) (DoLet false true (PVar "byteAt") (ELam ((PVar "i")) (EApp (EVar "B.length") (EApp (EVar "B.encodeUtf8") (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 0))) (EVar "i")) (EVar "s")))))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "p")) (EBlock (DoLet false false (PVar "re") (EApp (EVar "compileOrPanic") (EVar "p"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "map") (EVar "spanOf")) (EApp (EApp (EApp (EApp (EVar "findAllBytes") (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bytes"))) (EVar "re")) (EVar "bytes"))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "byteAt") (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "start")) (EApp (EVar "byteAt") (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "end")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "text")))) (EApp (EApp (EVar "findAll") (EVar "re")) (EVar "s")))))))) (EVar "fromPatterns")))))
(DProp false "a loop of findBytesFrom finds what findAllBytes finds" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "B.encodeUtf8") (EApp (EVar "fromSubject") (EVar "xs")))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "p")) (EBlock (DoLet false false (PVar "re") (EApp (EVar "compileOrPanic") (EVar "p"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "map") (EVar "spanOf")) (EApp (EApp (EVar "loopBytesFrom") (EVar "re")) (EVar "bytes"))) (EApp (EApp (EVar "map") (EVar "spanOf")) (EApp (EApp (EApp (EApp (EVar "findAllBytes") (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bytes"))) (EVar "re")) (EVar "bytes")))))))) (EVar "fromPatterns")))))
(DTest false "a search from a position keeps the window's anchors" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (ELit (LInt 2))))) (EListLit (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "start"))) (EApp (EApp (EApp (EApp (EApp (EVar "findBytesFrom") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 6))) (EApp (EVar "compileOrPanic") (ELit (LString "^ab")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "ababab"))))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "start"))) (EApp (EApp (EApp (EApp (EApp (EVar "findBytesFrom") (ELit (LInt 2))) (ELit (LInt 0))) (ELit (LInt 6))) (EApp (EVar "compileOrPanic") (ELit (LString "^ab")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "ababab"))))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "start"))) (EApp (EApp (EApp (EApp (EApp (EVar "findBytesFrom") (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 3))) (EApp (EVar "compileOrPanic") (ELit (LString "(?m)^b")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "a\nb"))))))))
(DTypeSig false "invalidPieces" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "invalidPieces" () (EListLit (EListLit (ELit (LInt 97))) (EListLit (ELit (LInt 98))) (EListLit (ELit (LInt 255))) (EListLit (ELit (LInt 128))) (EListLit (ELit (LInt 195))) (EListLit (ELit (LInt 226)) (ELit (LInt 130))) (EListLit (ELit (LInt 226)) (ELit (LInt 130)) (ELit (LInt 172)))))
(DProp false "a byte search reads bytes that are not UTF-8 as decodeUtf8Lossy reads them" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "B.fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "flatMap") (ELam ((PVar "x")) (EApp (EApp (EVar "optionOr") (EListLit (ELit (LInt 97)))) (EApp (EApp (EVar "get") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "x") (ELit (LInt 7))) (ELit (LInt 7))) (ELit (LInt 7)))) (EVar "invalidPieces"))))) (EVar "xs"))))) (DoLet false false (PVar "text") (EApp (EVar "B.decodeUtf8Lossy") (EVar "bytes"))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "p")) (EBlock (DoLet false false (PVar "re") (EApp (EVar "compileOrPanic") (EVar "p"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "text"))) (EApp (EApp (EApp (EApp (EVar "findBytes") (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bytes"))) (EVar "re")) (EVar "bytes"))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "text"))) (EApp (EApp (EVar "find") (EVar "re")) (EVar "text")))))))) (EListLit (ELit (LString "a.b")) (ELit (LString "a..b")) (ELit (LString "\\u{FFFD}+")) (ELit (LString "€")) (ELit (LString "a\\u{FFFD}b")) (ELit (LString "^.")) (ELit (LString ".$")) (ELit (LString "b.*a")))))))
(DTest false "a literal outside ASCII is found in bytes, past the required-literal check" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LInt 8)) (ELit (LString "café"))))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end") (EFieldAccess (EVar "m") "text")))) (EApp (EApp (EApp (EApp (EVar "findBytes") (ELit (LInt 0))) (ELit (LInt 9))) (EApp (EVar "compileOrPanic") (ELit (LString "café")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "un café")))))))
(DTest false "a codepoint across the first piece's end is read whole" (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "B.encodeUtf8") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 255))) (ELit (LString "a"))) (ELit (LString "éb"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 255)) (ELit (LInt 258)) (ELit (LString "éb"))))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end") (EFieldAccess (EVar "m") "text")))) (EApp (EApp (EApp (EApp (EVar "findBytes") (ELit (LInt 0))) (ELit (LInt 258))) (EApp (EVar "compileOrPanic") (ELit (LString "éb")))) (EVar "bytes")))))))
(DTest false "a window that starts inside a codepoint reads its first byte as U+FFFD" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LString "�"))))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end") (EFieldAccess (EVar "m") "text")))) (EApp (EApp (EApp (EApp (EVar "findBytes") (ELit (LInt 1))) (ELit (LInt 2))) (EApp (EVar "compileOrPanic") (ELit (LString ".")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "é")))))))
(DTest false "a byte match may run past the first piece of its window" (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "B.encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000))) (ELit (LString "a"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LInt 1000)))) (EApp (EVar "Some") (ETuple (ELit (LInt 0)) (ELit (LInt 1000)))) (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LInt 700)))) (EApp (EVar "Some") (ETuple (ELit (LInt 999)) (ELit (LInt 1000)))))) (EListLit (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end")))) (EApp (EApp (EApp (EApp (EVar "findBytes") (ELit (LInt 3))) (ELit (LInt 1000))) (EApp (EVar "compileOrPanic") (ELit (LString "a+$")))) (EVar "bytes"))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end")))) (EApp (EApp (EApp (EApp (EVar "findBytes") (ELit (LInt 0))) (ELit (LInt 1000))) (EApp (EVar "compileOrPanic") (ELit (LString "a+")))) (EVar "bytes"))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end")))) (EApp (EApp (EApp (EApp (EVar "findBytes") (ELit (LInt 3))) (ELit (LInt 700))) (EApp (EVar "compileOrPanic") (ELit (LString "^a+$")))) (EVar "bytes"))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end")))) (EApp (EApp (EApp (EApp (EVar "findBytes") (ELit (LInt 999))) (ELit (LInt 1000))) (EApp (EVar "compileOrPanic") (ELit (LString "a$")))) (EVar "bytes"))))))))
(DTest false "a match from a position may run past the first window" (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "repeat") (ELit (LInt 1000))) (ELit (LString "a")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LInt 1000)))) (EApp (EVar "Some") (ETuple (ELit (LInt 0)) (ELit (LInt 1000)))) (EVar "None") (EApp (EVar "Some") (ETuple (ELit (LInt 999)) (ELit (LInt 1000)))))) (EListLit (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end")))) (EApp (EApp (EApp (EVar "findFrom") (ELit (LInt 3))) (EApp (EVar "compileOrPanic") (ELit (LString "a+$")))) (EVar "s"))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end")))) (EApp (EApp (EApp (EVar "findFrom") (ELit (LInt 0))) (EApp (EVar "compileOrPanic") (ELit (LString "a+")))) (EVar "s"))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end")))) (EApp (EApp (EApp (EVar "findFrom") (ELit (LInt 3))) (EApp (EVar "compileOrPanic") (ELit (LString "\\ba")))) (EVar "s"))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end")))) (EApp (EApp (EApp (EVar "findFrom") (ELit (LInt 999))) (EApp (EVar "compileOrPanic") (ELit (LString "a$")))) (EVar "s"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("regex") ((mem "Match" false) (mem "Regex" false) (mem "codesOf" false) (mem "compile" false) (mem "find" false) (mem "findAll" false) (mem "findAllBytes" false) (mem "findBytes" false) (mem "findBytesFrom" false) (mem "findFrom" false) (mem "isMatch" false) (mem "matchOnce" false) (mem "mkMatch" false) (mem "mkMatchWith" false) (mem "compileOrPanic" false) (mem "searchFrom" false) (mem "searchWindow" false) (mem "atOffsets" false) (mem "bytesIn" false) (mem "clampWindow" false) (mem "windowCodes" false))))
(DUse false (UseGroup ("list") ((mem "get" false) (mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "fromUtf8" false) (mem "join" false) (mem "repeat" false) (mem "sliceClamped" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DUse false (UseAlias ("u8") "U8"))
(DTypeSig false "compileMessage" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "compileMessage" ((PVar "pattern")) (EMatch (EApp (EVar "compile") (EVar "pattern")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EFieldAccess (EVar "e") "message")))))
(DTypeSig false "foundText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "foundText" ((PVar "pattern") (PVar "subject")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "text"))) (EApp (EApp (EDictApp "find") (EApp (EVar "compileOrPanic") (EVar "pattern"))) (EVar "subject"))))
(DTest false "the f, v and a escapes are the form feed, the vertical tab and the bell" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString "\u{0c}"))) (EApp (EVar "Some") (ELit (LString "\u{0b}"))) (EApp (EVar "Some") (ELit (LString "\u{07}"))) (EApp (EVar "Some") (ELit (LString "\u{0b}"))) (EVar "None"))) (EListLit (EApp (EApp (EVar "foundText") (ELit (LString "\\f"))) (ELit (LString "a\u{0c}b"))) (EApp (EApp (EVar "foundText") (ELit (LString "\\v"))) (ELit (LString "a\u{0b}b"))) (EApp (EApp (EVar "foundText") (ELit (LString "\\a"))) (ELit (LString "a\u{07}b"))) (EApp (EApp (EVar "foundText") (ELit (LString "[\\f\\v]"))) (ELit (LString "a\u{0b}b"))) (EApp (EApp (EVar "foundText") (ELit (LString "[\\f\\v\\a]"))) (ELit (LString "a b"))))))
(DTest false "x with braces names a codepoint, as u with braces does" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString "é"))) (EApp (EVar "Some") (ELit (LString "é"))) (EApp (EVar "Some") (ELit (LString "A"))) (EApp (EVar "Some") (ELit (LString "🐟"))))) (EListLit (EApp (EApp (EVar "foundText") (ELit (LString "\\x{e9}"))) (ELit (LString "café"))) (EApp (EApp (EVar "foundText") (ELit (LString "[\\x{e0}-\\x{ff}]"))) (ELit (LString "café"))) (EApp (EApp (EVar "foundText") (ELit (LString "\\x{41}"))) (ELit (LString "BAC"))) (EApp (EApp (EVar "foundText") (ELit (LString "\\x{1F41F}"))) (ELit (LString "a 🐟"))))))
(DTest false "a bad braced x escape names x in its message" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Err") (ELit (LString "\\x{} needs at least one hexadecimal digit"))) (EApp (EVar "Err") (ELit (LString "\\x{ is missing its closing brace"))))) (EListLit (EApp (EVar "compileMessage") (ELit (LString "\\x{}"))) (EApp (EVar "compileMessage") (ELit (LString "\\x{4"))))))
(DTest false "a bracket first in a class is a member" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString "]"))) (EApp (EVar "Some") (ELit (LString "a"))) (EVar "None") (EApp (EVar "Some") (ELit (LString "b"))) (EApp (EVar "Some") (ELit (LString "]]"))))) (EListLit (EApp (EApp (EVar "foundText") (ELit (LString "[]a]"))) (ELit (LString "x]y"))) (EApp (EApp (EVar "foundText") (ELit (LString "[]a]"))) (ELit (LString "xay"))) (EApp (EApp (EVar "foundText") (ELit (LString "[^]a]"))) (ELit (LString "]a"))) (EApp (EApp (EVar "foundText") (ELit (LString "[^]a]"))) (ELit (LString "]ab"))) (EApp (EApp (EVar "foundText") (ELit (LString "[]]+"))) (ELit (LString "x]]"))))))
(DTest false "a class holding only a bracket still needs its closing bracket" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Err") (ELit (LString "character class is missing a closing ]"))) (EApp (EVar "Err") (ELit (LString "character class is missing a closing ]"))))) (EListLit (EApp (EVar "compileMessage") (ELit (LString "[]"))) (EApp (EVar "compileMessage") (ELit (LString "[^]"))))))
(DTest false "a leading ^ matches at the start" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "abc")))) (EApp (EApp (EVar "foundText") (ELit (LString "^abc"))) (ELit (LString "abcabc")))))
(DTest false "a leading ^ does not match later in the subject" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "foundText") (ELit (LString "^abc"))) (ELit (LString "xabc")))))
(DTest false "^ in one alternative leaves the other alternative unanchored" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "b")))) (EApp (EApp (EVar "foundText") (ELit (LString "^a|b"))) (ELit (LString "xb")))))
(DTest false "^ inside a group in one alternative leaves the other unanchored" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "b")))) (EApp (EApp (EVar "foundText") (ELit (LString "(^a|b)"))) (ELit (LString "xb")))))
(DTest false "a grouped ^ before an alternation leaves the other branch unanchored" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "b")))) (EApp (EApp (EVar "foundText") (ELit (LString "(^a)|b"))) (ELit (LString "xb")))))
(DTest false "(?m)^ matches at a later line start" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "b")))) (EApp (EApp (EVar "foundText") (ELit (LString "(?m)^b"))) (ELit (LString "a\nb")))))
(DTest false "alternation prefers the earlier branch" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "a")))) (EApp (EApp (EVar "foundText") (ELit (LString "a|ab|abc|abcd"))) (ELit (LString "abcd")))))
(DTest false "a wide alternation finds its branch in source order" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "w4")))) (EApp (EApp (EVar "foundText") (ELit (LString "w0|w1|w2|w3|w4|w5"))) (ELit (LString "xxw4w5")))))
(DTest false "a nested alternation keeps source priority" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "a")))) (EApp (EApp (EVar "foundText") (ELit (LString "(a|ab)|abc"))) (ELit (LString "abc")))))
(DTest false "an empty last branch matches the empty string" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "")))) (EApp (EApp (EVar "foundText") (ELit (LString "a|b|"))) (ELit (LString "x")))))
(DTest false "a star over a body that prefers the empty string matches the empty string" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString ""))) (EApp (EVar "Some") (ELit (LString ""))) (EApp (EVar "Some") (ELit (LString ""))) (EApp (EVar "Some") (ELit (LString ""))) (EApp (EVar "Some") (ELit (LString ""))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "foundText") (EVar "p")) (ELit (LString "aa"))))) (EListLit (ELit (LString "(|a)*")) (ELit (LString "(?:|a)*")) (ELit (LString "(a??)*")) (ELit (LString "(a*?)*")) (ELit (LString "(|a){2,}"))))))
(DTest false "a star over a body that prefers a character takes every one" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString "aab"))) (EApp (EVar "Some") (ELit (LString "aa"))) (EApp (EVar "Some") (ELit (LString "aa"))) (EApp (EVar "Some") (ELit (LString "aab"))) (EApp (EVar "Some") (ELit (LString "aab"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "foundText") (EVar "p")) (ELit (LString "aab"))))) (EListLit (ELit (LString "(a|b*)*")) (ELit (LString "(a*)*")) (ELit (LString "(a?)*")) (ELit (LString "(?:a??)*?b")) (ELit (LString "(|a)*b"))))))
(DTest false "a star and a plus over the same body match the same text where one is found" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "foundText") (EBinOp "++" (EVar "p") (ELit (LString "+")))) (ELit (LString "aab"))))) (EListLit (ELit (LString "(|a)")) (ELit (LString "(a|)")) (ELit (LString "(b*|a)")) (ELit (LString "(a?)")) (ELit (LString "(^|a)"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "foundText") (EBinOp "++" (EVar "p") (ELit (LString "*")))) (ELit (LString "aab"))))) (EListLit (ELit (LString "(|a)")) (ELit (LString "(a|)")) (ELit (LString "(b*|a)")) (ELit (LString "(a?)")) (ELit (LString "(^|a)"))))))
(DTypeSig false "requiredOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "requiredOf" ((PVar "pattern")) (EFieldAccess (EApp (EVar "compileOrPanic") (EVar "pattern")) "required"))
(DTest false "the required literals are the runs of characters every match contains" (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LString "a")) (ELit (LString "bc")) (ELit (LString "d"))) (EListLit (ELit (LString "abc"))) (EListLit) (EListLit) (EListLit (ELit (LString "ab"))) (EListLit (ELit (LString "call ")) (ELit (LString "@"))) (EListLit (ELit (LString "a"))) (EListLit) (EListLit (ELit (LString "ab"))))) (EListLit (EApp (EVar "requiredOf") (ELit (LString "a+bc.*d"))) (EApp (EVar "requiredOf") (ELit (LString "^abc$"))) (EApp (EVar "requiredOf") (ELit (LString "a|b"))) (EApp (EVar "requiredOf") (ELit (LString "(?i)abc"))) (EApp (EVar "requiredOf") (ELit (LString "x*(ab)+c?"))) (EApp (EVar "requiredOf") (ELit (LString "^(.*call [^@]*@)x?"))) (EApp (EVar "requiredOf") (ELit (LString "a?a"))) (EApp (EVar "requiredOf") (ELit (LString "a*"))) (EApp (EVar "requiredOf") (ELit (LString "a\\bb"))))))
(DTest false "a subject without the required literal does not match" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "None") (EApp (EVar "Some") (ELit (LString "abcd"))) (EApp (EVar "Some") (ELit (LString "bc"))) (EVar "None") (EApp (EVar "Some") (ELit (LString "xabab"))))) (EListLit (EApp (EApp (EVar "foundText") (ELit (LString "a+bc.*d"))) (ELit (LString "aaxd"))) (EApp (EApp (EVar "foundText") (ELit (LString "a+bc.*d"))) (ELit (LString "xabcd"))) (EApp (EApp (EVar "foundText") (ELit (LString "bc"))) (ELit (LString "abcd"))) (EApp (EApp (EVar "foundText") (ELit (LString "x(ab)+"))) (ELit (LString "xa"))) (EApp (EApp (EVar "foundText") (ELit (LString "x(ab)+"))) (ELit (LString "xababa"))))))
(DTypeSig false "matchStart" (TyFun (TyCon "Regex") (TyFun (TyCon "B.Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "matchStart" ((PVar "re") (PVar "bytes") (PVar "lo") (PVar "hi")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "start"))) (EApp (EApp (EApp (EApp (EVar "findBytes") (EVar "lo")) (EVar "hi")) (EVar "re")) (EVar "bytes"))))
(DTest false "a byte subject is read as UTF-8 and searched in order inside the window" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "None") (EApp (EVar "Some") (ELit (LInt 4))) (EVar "None") (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (ELit (LInt 0))))) (EListLit (EApp (EApp (EApp (EApp (EVar "matchStart") (EApp (EVar "compileOrPanic") (ELit (LString "é")))) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 97)) (ELit (LInt 233))))) (ELit (LInt 0))) (ELit (LInt 2))) (EApp (EApp (EApp (EApp (EVar "matchStart") (EApp (EVar "compileOrPanic") (ELit (LString "bc")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "abcabc")))) (ELit (LInt 3))) (ELit (LInt 6))) (EApp (EApp (EApp (EApp (EVar "matchStart") (EApp (EVar "compileOrPanic") (ELit (LString "bc")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "abcx")))) (ELit (LInt 0))) (ELit (LInt 2))) (EApp (EApp (EApp (EApp (EVar "matchStart") (EApp (EVar "compileOrPanic") (ELit (LString "→")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "→")))) (ELit (LInt 0))) (ELit (LInt 3))) (EApp (EApp (EApp (EApp (EVar "matchStart") (EApp (EVar "compileOrPanic") (ELit (LString "é")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "é")))) (ELit (LInt 0))) (ELit (LInt 2))) (EApp (EApp (EApp (EApp (EVar "matchStart") (EApp (EVar "compileOrPanic") (ELit (LString "b.*a")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "ab")))) (ELit (LInt 0))) (ELit (LInt 2))) (EApp (EApp (EApp (EApp (EVar "matchStart") (EApp (EVar "compileOrPanic") (ELit (LString "b.*a")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "ba")))) (ELit (LInt 0))) (ELit (LInt 2))))))
(DTypeSig false "subjectsOf" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "subjectsOf" ((PLit (LInt 0))) (EListLit (ELit (LString ""))))
(DFunDef false "subjectsOf" ((PVar "n")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "s")) (EListLit (EBinOp "++" (ELit (LString "a")) (EVar "s")) (EBinOp "++" (ELit (LString "b")) (EVar "s")) (EBinOp "++" (ELit (LString "c")) (EVar "s"))))) (EApp (EVar "subjectsOf") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))
(DTypeSig false "unfiltered" (TyFun (TyCon "Regex") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Match")))))
(DFunDef false "unfiltered" ((PVar "re") (PVar "s")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "mkMatch") (EVar "re")) (EVar "s"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "searchFrom") (EVar "re")) (EApp (EVar "codesOf") (EVar "s"))) (ELit (LInt 0))) (EVar "False")) (EVar "False")) (EApp (EVar "Ref") (ELit (LInt 0))))))
(DTypeSig false "disagreements" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "disagreements" ((PVar "pattern")) (EBlock (DoLet false false (PVar "re") (EApp (EVar "compileOrPanic") (EVar "pattern"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EVar "pattern") (EVar "s")))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EApp (EDictApp "find") (EVar "re")) (EVar "s")) (EApp (EApp (EVar "unfiltered") (EVar "re")) (EVar "s"))) (EBinOp "/=" (EApp (EApp (EVar "isMatch") (EVar "re")) (EVar "s")) (EApp (EVar "isSome") (EApp (EApp (EVar "unfiltered") (EVar "re")) (EVar "s"))))) (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "findAll") (EVar "re")) (EVar "s"))) (EApp (EVar "isSome") (EApp (EApp (EVar "unfiltered") (EVar "re")) (EVar "s"))))))) (EApp (EApp (EDictApp "flatMap") (EVar "subjectsOf")) (ERangeList (ELit (LInt 0)) (ELit (LInt 6)) true)))))))
(DTest false "looking for the required literal first changes no answer" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EDictApp "flatMap") (EVar "disagreements")) (EListLit (ELit (LString "ab")) (ELit (LString "a+bc")) (ELit (LString "^abc")) (ELit (LString "bc$")) (ELit (LString "(ab)+c")) (ELit (LString "a.c")) (ELit (LString "ab|bc")) (ELit (LString "c(a|b)a")) (ELit (LString "a?bb*")) (ELit (LString "(a)(b)c")) (ELit (LString "b.*a")) (ELit (LString "a+b+c")) (ELit (LString "\\bab")) (ELit (LString "cab*"))))))
(DTypeSig false "fromPatterns" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "fromPatterns" () (EListLit (ELit (LString "a+")) (ELit (LString "b")) (ELit (LString "a+$")) (ELit (LString "^a")) (ELit (LString "(?m)^b")) (ELit (LString "(?m)a$")) (ELit (LString "\\ba")) (ELit (LString "a\\b")) (ELit (LString "\\Bb")) (ELit (LString "(a|ab)(c|bcd)?")) (ELit (LString "a*?b")) (ELit (LString "éa")) (ELit (LString "x"))))
(DTypeSig false "fromSubject" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "fromSubject" ((PVar "xs")) (EBlock (DoLet false false (PVar "alphabet") (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString " ")) (ELit (LString "\n")) (ELit (LString "é")))) (DoExpr (EApp (EApp (EVar "repeat") (ELit (LInt 40))) (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EVar "optionOr") (ELit (LString "a"))) (EApp (EApp (EVar "get") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "x") (ELit (LInt 5))) (ELit (LInt 5))) (ELit (LInt 5)))) (EVar "alphabet"))))) (EVar "xs")))))))
(DProp false "a search from a position finds what a search of the whole subject finds" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "fromSubject") (EVar "xs"))) (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoLet false false (PVar "starts") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (EBinOp "/" (EVar "n") (ELit (LInt 3))) (EBinOp "/" (EVar "n") (ELit (LInt 2))) (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 3))))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "p")) (EBlock (DoLet false false (PVar "re") (EApp (EVar "compileOrPanic") (EVar "p"))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "at")) (EBinOp "==" (EApp (EApp (EApp (EVar "findFrom") (EVar "at")) (EVar "re")) (EVar "s")) (EApp (EApp (EApp (EApp (EApp (EVar "matchOnce") (EVar "re")) (EVar "s")) (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EApp (EApp (EMethodRef "min") (EVar "n")) (EVar "at")))) (EVar "False")) (EVar "False"))))) (EVar "starts")))))) (EVar "fromPatterns")))))
(DTypeSig false "wholeWindowFind" (TyFun (TyCon "Regex") (TyFun (TyCon "B.Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Match")))))))
(DFunDef false "wholeWindowFind" ((PVar "re") (PVar "bytes") (PVar "start") (PVar "end")) (EBlock (DoLet false false (PTuple (PVar "lo") (PVar "hi")) (EApp (EApp (EApp (EVar "clampWindow") (EApp (EVar "B.length") (EVar "bytes"))) (EVar "start")) (EVar "end"))) (DoLet false false (PTuple (PVar "codes") (PVar "offsets")) (EApp (EApp (EApp (EApp (EVar "windowCodes") (EVar "bytes")) (EVar "lo")) (EVar "hi")) (EVar "hi"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "slots")) (EApp (EApp (EApp (EVar "mkMatchWith") (ELam ((PVar "from") (PVar "to")) (EApp (EVar "fromUtf8") (EApp (EApp (EApp (EVar "bytesIn") (EVar "bytes")) (EVar "from")) (EVar "to"))))) (EVar "re")) (EApp (EApp (EVar "atOffsets") (EVar "offsets")) (EVar "slots"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "searchWindow") (EVar "re")) (EVar "codes")) (ETuple (ELit (LInt 0)) (EApp (EVar "arrayLength") (EVar "codes")))) (ELit (LInt 0))) (EVar "False")) (EVar "False")) (EApp (EVar "Ref") (ELit (LInt 0))))))))
(DProp false "a byte search finds what a search of the whole window finds" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "B.encodeUtf8") (EApp (EVar "fromSubject") (EVar "xs")))) (DoLet false false (PVar "n") (EApp (EVar "B.length") (EVar "bytes"))) (DoLet false false (PVar "windows") (EListLit (ETuple (ELit (LInt 0)) (EVar "n")) (ETuple (ELit (LInt 1)) (EVar "n")) (ETuple (EBinOp "/" (EVar "n") (ELit (LInt 3))) (EVar "n")) (ETuple (EBinOp "/" (EVar "n") (ELit (LInt 2))) (EBinOp "+" (EBinOp "/" (EVar "n") (ELit (LInt 2))) (ELit (LInt 300)))) (ETuple (ELit (LInt 0)) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (ETuple (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "n")) (ETuple (EUnOp "-" (ELit (LInt 2))) (EBinOp "+" (EVar "n") (ELit (LInt 3)))) (ETuple (EVar "n") (EVar "n")))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "p")) (EBlock (DoLet false false (PVar "re") (EApp (EVar "compileOrPanic") (EVar "p"))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "w")) (EBlock (DoLet false false (PTuple (PVar "start") (PVar "end")) (EVar "w")) (DoExpr (EBinOp "==" (EApp (EApp (EApp (EApp (EVar "findBytes") (EVar "start")) (EVar "end")) (EVar "re")) (EVar "bytes")) (EApp (EApp (EApp (EApp (EVar "wholeWindowFind") (EVar "re")) (EVar "bytes")) (EVar "start")) (EVar "end"))))))) (EVar "windows")))))) (EVar "fromPatterns")))))
(DProp false "a byte search finds the text a string search finds, at its byte offset" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "fromSubject") (EVar "xs"))) (DoLet false false (PVar "bytes") (EApp (EVar "B.encodeUtf8") (EVar "s"))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "p")) (EBlock (DoLet false false (PVar "re") (EApp (EVar "compileOrPanic") (EVar "p"))) (DoLet false false (PVar "onBytes") (EApp (EApp (EApp (EApp (EVar "findBytes") (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bytes"))) (EVar "re")) (EVar "bytes"))) (DoLet false false (PVar "onText") (EApp (EApp (EDictApp "find") (EVar "re")) (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "text"))) (EVar "onBytes")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "text"))) (EVar "onText"))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "start"))) (EVar "onBytes")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EVar "B.length") (EApp (EVar "B.encodeUtf8") (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 0))) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "start")) (EVar "s")))))) (EVar "onText")))))))) (EVar "fromPatterns")))))
(DTypeSig false "spanOf" (TyFun (TyCon "Match") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))
(DFunDef false "spanOf" ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end") (EFieldAccess (EVar "m") "text")))
(DTypeSig false "loopBytesFrom" (TyFun (TyCon "Regex") (TyFun (TyCon "Bytes") (TyApp (TyCon "List") (TyCon "Match")))))
(DFunDef false "loopBytesFrom" ((PVar "re") (PVar "bytes")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "B.length") (EVar "bytes")))) (lgb "go" (clause ((PVar "at") (PVar "prevEnd") (PVar "acc")) (EIf (EBinOp ">" (EVar "at") (EVar "n")) (EApp (EVar "reverse") (EVar "acc")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findBytesFrom") (EVar "at")) (ELit (LInt 0))) (EVar "n")) (EVar "re")) (EVar "bytes")) (arm (PCon "None") () (EApp (EVar "reverse") (EVar "acc"))) (arm (PCon "Some" (PVar "m")) () (EBlock (DoLet false false (PVar "keep") (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "m") "end") (EFieldAccess (EVar "m") "start")) (EBinOp "==" (EFieldAccess (EVar "m") "start") (EVar "prevEnd"))))) (DoLet false false (PVar "next") (EIf (EBinOp "==" (EFieldAccess (EVar "m") "end") (EFieldAccess (EVar "m") "start")) (EApp (EApp (EVar "nextStart") (EVar "bytes")) (EFieldAccess (EVar "m") "start")) (EFieldAccess (EVar "m") "end"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "next")) (EFieldAccess (EVar "m") "end")) (EIf (EVar "keep") (EBinOp "::" (EVar "m") (EVar "acc")) (EVar "acc"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EUnOp "-" (ELit (LInt 1)))) (EListLit))))
(DTypeSig false "nextStart" (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "nextStart" ((PVar "bytes") (PVar "at")) (EIf (EBinOp ">=" (EVar "at") (EApp (EVar "B.length") (EVar "bytes"))) (EBinOp "+" (EVar "at") (ELit (LInt 1))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "b") (EApp (EVar "U8.toInt") (EApp (EApp (EVar "$core.index") (EVar "bytes")) (EVar "at")))) (DoExpr (EBinOp "+" (EVar "at") (EIf (EBinOp "<" (EVar "b") (ELit (LInt 128))) (ELit (LInt 1)) (EIf (EBinOp "<" (EVar "b") (ELit (LInt 224))) (ELit (LInt 2)) (EIf (EBinOp "<" (EVar "b") (ELit (LInt 240))) (ELit (LInt 3)) (ELit (LInt 4)))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DProp false "findAllBytes finds what findAll finds in the text, at byte offsets" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "fromSubject") (EVar "xs"))) (DoLet false false (PVar "bytes") (EApp (EVar "B.encodeUtf8") (EVar "s"))) (DoLet false true (PVar "byteAt") (ELam ((PVar "i")) (EApp (EVar "B.length") (EApp (EVar "B.encodeUtf8") (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 0))) (EVar "i")) (EVar "s")))))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "p")) (EBlock (DoLet false false (PVar "re") (EApp (EVar "compileOrPanic") (EVar "p"))) (DoExpr (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "spanOf")) (EApp (EApp (EApp (EApp (EVar "findAllBytes") (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bytes"))) (EVar "re")) (EVar "bytes"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "byteAt") (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "start")) (EApp (EVar "byteAt") (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "end")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "text")))) (EApp (EApp (EVar "findAll") (EVar "re")) (EVar "s")))))))) (EVar "fromPatterns")))))
(DProp false "a loop of findBytesFrom finds what findAllBytes finds" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "B.encodeUtf8") (EApp (EVar "fromSubject") (EVar "xs")))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "p")) (EBlock (DoLet false false (PVar "re") (EApp (EVar "compileOrPanic") (EVar "p"))) (DoExpr (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "spanOf")) (EApp (EApp (EVar "loopBytesFrom") (EVar "re")) (EVar "bytes"))) (EApp (EApp (EMethodRef "map") (EVar "spanOf")) (EApp (EApp (EApp (EApp (EVar "findAllBytes") (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bytes"))) (EVar "re")) (EVar "bytes")))))))) (EVar "fromPatterns")))))
(DTest false "a search from a position keeps the window's anchors" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (ELit (LInt 2))))) (EListLit (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "start"))) (EApp (EApp (EApp (EApp (EApp (EVar "findBytesFrom") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 6))) (EApp (EVar "compileOrPanic") (ELit (LString "^ab")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "ababab"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "start"))) (EApp (EApp (EApp (EApp (EApp (EVar "findBytesFrom") (ELit (LInt 2))) (ELit (LInt 0))) (ELit (LInt 6))) (EApp (EVar "compileOrPanic") (ELit (LString "^ab")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "ababab"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "start"))) (EApp (EApp (EApp (EApp (EApp (EVar "findBytesFrom") (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 3))) (EApp (EVar "compileOrPanic") (ELit (LString "(?m)^b")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "a\nb"))))))))
(DTypeSig false "invalidPieces" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "invalidPieces" () (EListLit (EListLit (ELit (LInt 97))) (EListLit (ELit (LInt 98))) (EListLit (ELit (LInt 255))) (EListLit (ELit (LInt 128))) (EListLit (ELit (LInt 195))) (EListLit (ELit (LInt 226)) (ELit (LInt 130))) (EListLit (ELit (LInt 226)) (ELit (LInt 130)) (ELit (LInt 172)))))
(DProp false "a byte search reads bytes that are not UTF-8 as decodeUtf8Lossy reads them" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "B.fromArrayAssumeByteDomain") (EApp (EVar "arrayFromList") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "x")) (EApp (EApp (EVar "optionOr") (EListLit (ELit (LInt 97)))) (EApp (EApp (EVar "get") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "x") (ELit (LInt 7))) (ELit (LInt 7))) (ELit (LInt 7)))) (EVar "invalidPieces"))))) (EVar "xs"))))) (DoLet false false (PVar "text") (EApp (EVar "B.decodeUtf8Lossy") (EVar "bytes"))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "p")) (EBlock (DoLet false false (PVar "re") (EApp (EVar "compileOrPanic") (EVar "p"))) (DoExpr (EBinOp "==" (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "text"))) (EApp (EApp (EApp (EApp (EVar "findBytes") (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bytes"))) (EVar "re")) (EVar "bytes"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EAnnot (EVar "m") (TyCon "Match")) "text"))) (EApp (EApp (EDictApp "find") (EVar "re")) (EVar "text")))))))) (EListLit (ELit (LString "a.b")) (ELit (LString "a..b")) (ELit (LString "\\u{FFFD}+")) (ELit (LString "€")) (ELit (LString "a\\u{FFFD}b")) (ELit (LString "^.")) (ELit (LString ".$")) (ELit (LString "b.*a")))))))
(DTest false "a literal outside ASCII is found in bytes, past the required-literal check" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LInt 8)) (ELit (LString "café"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end") (EFieldAccess (EVar "m") "text")))) (EApp (EApp (EApp (EApp (EVar "findBytes") (ELit (LInt 0))) (ELit (LInt 9))) (EApp (EVar "compileOrPanic") (ELit (LString "café")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "un café")))))))
(DTest false "a codepoint across the first piece's end is read whole" (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "B.encodeUtf8") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 255))) (ELit (LString "a"))) (ELit (LString "éb"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 255)) (ELit (LInt 258)) (ELit (LString "éb"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end") (EFieldAccess (EVar "m") "text")))) (EApp (EApp (EApp (EApp (EVar "findBytes") (ELit (LInt 0))) (ELit (LInt 258))) (EApp (EVar "compileOrPanic") (ELit (LString "éb")))) (EVar "bytes")))))))
(DTest false "a window that starts inside a codepoint reads its first byte as U+FFFD" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LString "�"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end") (EFieldAccess (EVar "m") "text")))) (EApp (EApp (EApp (EApp (EVar "findBytes") (ELit (LInt 1))) (ELit (LInt 2))) (EApp (EVar "compileOrPanic") (ELit (LString ".")))) (EApp (EVar "B.encodeUtf8") (ELit (LString "é")))))))
(DTest false "a byte match may run past the first piece of its window" (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "B.encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000))) (ELit (LString "a"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LInt 1000)))) (EApp (EVar "Some") (ETuple (ELit (LInt 0)) (ELit (LInt 1000)))) (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LInt 700)))) (EApp (EVar "Some") (ETuple (ELit (LInt 999)) (ELit (LInt 1000)))))) (EListLit (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end")))) (EApp (EApp (EApp (EApp (EVar "findBytes") (ELit (LInt 3))) (ELit (LInt 1000))) (EApp (EVar "compileOrPanic") (ELit (LString "a+$")))) (EVar "bytes"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end")))) (EApp (EApp (EApp (EApp (EVar "findBytes") (ELit (LInt 0))) (ELit (LInt 1000))) (EApp (EVar "compileOrPanic") (ELit (LString "a+")))) (EVar "bytes"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end")))) (EApp (EApp (EApp (EApp (EVar "findBytes") (ELit (LInt 3))) (ELit (LInt 700))) (EApp (EVar "compileOrPanic") (ELit (LString "^a+$")))) (EVar "bytes"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end")))) (EApp (EApp (EApp (EApp (EVar "findBytes") (ELit (LInt 999))) (ELit (LInt 1000))) (EApp (EVar "compileOrPanic") (ELit (LString "a$")))) (EVar "bytes"))))))))
(DTest false "a match from a position may run past the first window" (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "repeat") (ELit (LInt 1000))) (ELit (LString "a")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LInt 1000)))) (EApp (EVar "Some") (ETuple (ELit (LInt 0)) (ELit (LInt 1000)))) (EVar "None") (EApp (EVar "Some") (ETuple (ELit (LInt 999)) (ELit (LInt 1000)))))) (EListLit (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end")))) (EApp (EApp (EApp (EVar "findFrom") (ELit (LInt 3))) (EApp (EVar "compileOrPanic") (ELit (LString "a+$")))) (EVar "s"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end")))) (EApp (EApp (EApp (EVar "findFrom") (ELit (LInt 0))) (EApp (EVar "compileOrPanic") (ELit (LString "a+")))) (EVar "s"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end")))) (EApp (EApp (EApp (EVar "findFrom") (ELit (LInt 3))) (EApp (EVar "compileOrPanic") (ELit (LString "\\ba")))) (EVar "s"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "start") (EFieldAccess (EVar "m") "end")))) (EApp (EApp (EApp (EVar "findFrom") (ELit (LInt 999))) (EApp (EVar "compileOrPanic") (ELit (LString "a$")))) (EVar "s"))))))))
