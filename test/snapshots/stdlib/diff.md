# META
source_lines=594
stages=DESUGAR,MARK
# SOURCE
{- | Differences between two sequences, and between two texts in the unified
   format that `diff -u` prints.

   `editScript` compares any two lists and answers with the steps that turn
   the first into the second: `Keep` an element, `Delete` one of the first
   list, `Insert` one of the second. The script is a shortest one, so it has
   as many `Keep`s as the longest common subsequence has elements. Where
   several shortest scripts exist, the one returned may differ from the one
   another tool picks. Within a run of changes, deletions come before
   insertions.

   `unified` compares two texts line by line. Lines are cut on LF alone, so a
   CR is part of its line, and a final line without its LF differs from the
   same line with one. -}

import core.{Eq, Debug}
import list.{reverse, take, groupBy}
import string.{split, concat, endsWith}
import map.{Map, fromList, get, getOr, insert, size}

-- # Edit scripts

{- | One step of an edit script.

   > Keep 1
   Keep 1 -}
public export data Edit a = Keep a | Insert a | Delete a deriving (Eq, Debug)

{- | A shortest edit script turning the first list into the second.

   Runs in time proportional to the combined length of the two lists times
   the number of insertions and deletions in the script, so similar inputs
   are cheap. Memory is proportional to the combined length, however
   different the lists are.

   > editScript [1, 2, 3] [1, 3, 4]
   [Keep 1, Delete 2, Keep 3, Insert 4]
   > editScript ['a', 'b'] ['b', 'a']
   [Delete 'a', Keep 'b', Insert 'a']
   > editScript [1, 2] ([] : List Int)
   [Delete 1, Delete 2] -}
export
editScript : Eq a => List a -> List a -> List (Edit a)
editScript a b = deletesFirst (shortest a b)

-- The most edits for which the search keeps a saved frontier per edit
-- distance, which takes a number of cells that grows with its square. A
-- problem that needs more is cut in two instead.
searchBound : Int
searchBound = 1000

shortest : Eq a => List a -> List a -> List (Edit a)
shortest a b = shortestWithin searchBound a b

-- A shortest script, with the longest common prefix and suffix cut off and
-- the rest searched within `bound` edits or split. A split makes progress
-- only when the problem needs more than one edit, so `bound` is at least 1.
shortestWithin : Eq a => Int -> List a -> List a -> List (Edit a)
shortestWithin bound a b =
  let xs = arrayFromList a
  let ys = arrayFromList b
  let n = arrayLength xs
  let m = arrayLength ys
  let pre = commonPrefix xs ys (min n m)
  let suf = commonSuffix xs ys n m (min n m - pre)
  let middle = Frame xs ys pre pre (n - pre - suf) (m - pre - suf)
  editsBetween
    Keep
    xs
    0
    pre
    (solve bound middle (editsBetween Keep xs (n - suf) n []))

commonPrefix : Eq a => Array a -> Array a -> Int -> Int
commonPrefix xs ys limit = go 0
  where
    go i
      | i < limit && arrayGetUnsafe i xs == arrayGetUnsafe i ys = go (i + 1)
      | otherwise = i

commonSuffix : Eq a => Array a -> Array a -> Int -> Int -> Int -> Int
commonSuffix xs ys n m limit = go 0
  where
    go j
      | j < limit
        && arrayGetUnsafe (n - 1 - j) xs == arrayGetUnsafe (m - 1 - j) ys =
        go (j + 1)
      | otherwise = j

-- The part of each array under comparison: the arrays, then for each the
-- index of its first element and its length. Coordinates inside a frame count
-- from its first elements.
data Frame a = Frame (Array a) (Array a) Int Int Int Int

-- The script for a frame, followed by `acc`. A search within `bound` edits
-- answers directly; a longer one is split at a middle snake, and the halves
-- are solved the same way. Each half needs fewer edits than the whole, at
-- most half of them rounded up, so the nesting is logarithmic in the edits.
solve : Eq a => Int -> Frame a -> List (Edit a) -> List (Edit a)
solve bound (fr@(Frame xs ys xlo ylo n m)) acc
  | n == 0 = editsBetween Insert ys ylo (ylo + m) acc
  | m == 0 = editsBetween Delete xs xlo (xlo + n) acc
  | otherwise = match forward fr bound
    Some (d, snaps) => backtrack fr d snaps acc
    None =>
      let (x0, y0, x1, y1) = middleSnake fr
      let right = Frame xs ys (xlo + x1) (ylo + y1) (n - x1) (m - y1)
      let left = Frame xs ys xlo ylo x0 y0
      let after = solve bound right acc
      solve bound left (editsBetween Keep xs (xlo + x0) (xlo + x1) after)

-- Within each run of changes, moves the deletions ahead of the insertions.
deletesFirst : List (Edit a) -> List (Edit a)
deletesFirst script = deletesFirstGo script [] [] []

deletesFirstGo : List (Edit a) ->
  List (Edit a) ->
  List (Edit a) ->
  List (Edit a) ->
  List (Edit a)
deletesFirstGo [] dels ins acc = reverse (ins ++ dels ++ acc)
deletesFirstGo ((Delete x) :: rest) dels ins acc =
  deletesFirstGo rest (Delete x :: dels) ins acc
deletesFirstGo ((Insert x) :: rest) dels ins acc =
  deletesFirstGo rest dels (Insert x :: ins) acc
deletesFirstGo ((Keep x) :: rest) dels ins acc =
  deletesFirstGo rest [] [] (Keep x :: ins ++ dels ++ acc)

-- The furthest-reaching x on each diagonal k lives in `v[off + k]`. Before
-- sweeping edit distance `d`, the slice of `v` for diagonals `-d-1..d+1` is saved:
-- the backtrack reads it to learn which neighbour each diagonal came from.
-- Answers `None` when the frame needs more than `bound` edits.
forward : Eq a => Frame a -> Int -> Option (Int, List (Array Int))
forward (fr@(Frame _ _ _ _ n m)) bound =
  let limit = min bound (n + m)
  let off = limit + 1
  let v = arrayMake (2 * limit + 3) 0
  search fr off v limit 0 []

search : Eq a =>
  Frame a ->
  Int ->
  Array Int ->
  Int ->
  Int ->
  List (Array Int) ->
  Option (Int, List (Array Int))
search fr off v limit d0 snaps0 = go d0 snaps0
  where
    go d snaps
      | d > limit = None
      | otherwise =
        let saved =
          arrayMakeWith (2 * d + 3) (i => arrayGetUnsafe (off - d - 1 + i) v)
        if sweep fr off v d (0 - d) then
          Some (d, saved :: snaps)
        else
          go (d + 1) (saved :: snaps)

sweep : Eq a => Frame a -> Int -> Array Int -> Int -> Int -> Bool
sweep (fr@(Frame _ _ _ _ n m)) off v d k0 = go k0
  where
    go k
      | k > d = False
      | otherwise =
        let up = arrayGetUnsafe (off + k + 1) v
        let left = arrayGetUnsafe (off + k - 1) v
        let x0 = if comesFromAbove d k left up then up else left + 1
        let x = snake fr x0 (x0 - k)
        arraySetUnsafe (off + k) x v
        if x >= n && x - k >= m then True else go (k + 2)

-- Diagonal k is reached from diagonal k + 1 by an insertion, or from k - 1 by
-- a deletion. The edge diagonals have one choice; otherwise the further one
-- wins, and a tie goes to the deletion.
comesFromAbove : Int -> Int -> Int -> Int -> Bool
comesFromAbove d k left up = k == 0 - d || k /= d && left < up

snake : Eq a => Frame a -> Int -> Int -> Int
snake (Frame xs ys xlo ylo n m) x0 y0 = go x0 y0
  where
    go x y
      | x < n
        && y < m
        && arrayGetUnsafe (xlo + x) xs == arrayGetUnsafe (ylo + y) ys =
        go (x + 1) (y + 1)
      | otherwise = x

-- Walks from the end of the frame back to its origin, one edit distance at a
-- time, building the script front to back in front of `acc`.
backtrack : Frame a -> Int -> List (Array Int) -> List (Edit a) -> List (Edit a)
backtrack (Frame xs ys xlo ylo n m) d0 hist0 acc0 = go n m d0 hist0 acc0
  where
    go x y d (saved :: rest) acc
      | d > 0 =
        let k = x - y
        let up = arrayGetUnsafe (k + d + 2) saved
        let left = arrayGetUnsafe (k + d) saved
        let fromAbove = comesFromAbove d k left up
        let prevX = if fromAbove then up else left
        let prevY = prevX - (if fromAbove then k + 1 else k - 1)
        let midX = if fromAbove then prevX else prevX + 1
        let edit =
          if fromAbove then
            Insert (arrayGetUnsafe (ylo + prevY) ys)
          else
            Delete (arrayGetUnsafe (xlo + prevX) xs)
        go
          prevX
          prevY
          (d - 1)
          rest
          (edit :: editsBetween Keep xs (xlo + midX) (xlo + x) acc)
    go x _ _ _ acc = editsBetween Keep xs xlo (xlo + x) acc

-- Prepends `Keep xs[i]` for each `i` in `[lo, hi)`.
editsBetween : (a -> Edit a) ->
  Array a ->
  Int ->
  Int ->
  List (Edit a) ->
  List (Edit a)
editsBetween edit xs lo hi0 acc0 = go hi0 acc0
  where
    go hi acc =
      if hi <= lo then
        acc
      else
        go (hi - 1) (edit (arrayGetUnsafe (hi - 1) xs) :: acc)

-- The last run of matching elements on a shortest path through the frame,
-- as its start and its end: `(x0, y0, x1, y1)`. A forward search from the
-- origin and a reverse search from the far corner each advance one edit
-- distance at a time, on two arrays of furthest-reaching points, until they
-- meet (Myers 1986, section 4b). A point is `-1` where its diagonal is not
-- reached, and a point never lies outside the frame.
middleSnake : Eq a => Frame a -> (Int, Int, Int, Int)
middleSnake (fr@(Frame _ _ _ _ n m)) =
  let half = (n + m + 1) / 2
  let off = half + 1
  let vf = arrayMake (2 * half + 3) (0 - 1)
  let vr = arrayMake (2 * half + 3) (0 - 1)
  arraySetUnsafe (off + 1) 0 vf
  arraySetUnsafe (off + 1) 0 vr
  meet fr vf vr off (n - m) 0

meet : Eq a =>
  Frame a ->
  Array Int ->
  Array Int ->
  Int ->
  Int ->
  Int ->
  (Int, Int, Int, Int)
meet fr vf vr off delta d0 = go d0
  where
    go d = match forwardStep fr vf vr off delta d (0 - d)
      Some found => found
      None => match reverseStep fr vf vr off delta d (0 - d)
        Some found => found
        None => go (d + 1)

-- Where diagonal k is entered, from the neighbour above (an insertion) or the
-- one to the left (a deletion), or `-1` when neither neighbour can step into
-- the frame. The further neighbour wins, and a tie goes to the deletion.
enterX : Int -> Int -> Int -> Int -> Array Int -> Int
enterX n m k off v =
  let up = arrayGetUnsafe (off + k + 1) v
  let left = arrayGetUnsafe (off + k - 1) v
  let upOk = up >= 0 && up - (k + 1) < m
  let leftOk = left >= 0 && left < n
  if upOk && (not leftOk || left < up) then
    up
  else if leftOk then
    left + 1
  else
    0 - 1

-- Whether a point of one search, at x on its diagonal, and a point of the
-- other search on the facing diagonal, at x' counted from the far corner,
-- reach each other. Either is `-1` when its diagonal is not reached.
reaches : Int -> Int -> Int -> Bool
reaches n x other = x >= 0 && other >= 0 && x + other >= n

-- Edit distance `d` of the forward search. With an odd `delta`, a point that
-- meets a reverse point of distance `d - 1` ends the middle snake.
forwardStep : Eq a =>
  Frame a ->
  Array Int ->
  Array Int ->
  Int ->
  Int ->
  Int ->
  Int ->
  Option (Int, Int, Int, Int)
forwardStep (fr@(Frame _ _ _ _ n m)) vf vr off delta d k0 = go k0
  where
    go k
      | k > d = None
      | k < 0 - m || k > n =
        arraySetUnsafe (off + k) (0 - 1) vf
        go (k + 2)
      | otherwise =
        let x0 = enterX n m k off vf
        let x = if x0 < 0 then 0 - 1 else snake fr x0 (x0 - k)
        arraySetUnsafe (off + k) x vf
        if isOdd delta
          && abs (delta - k) < d
          && reaches n x (arrayGetUnsafe (off + delta - k) vr) then
          Some (x0, x0 - k, x, x - k)
        else
          go (k + 2)

-- Edit distance `d` of the reverse search, which counts from the far corner.
-- With an even `delta`, a point that meets a forward point of distance `d`
-- ends the middle snake.
reverseStep : Eq a =>
  Frame a ->
  Array Int ->
  Array Int ->
  Int ->
  Int ->
  Int ->
  Int ->
  Option (Int, Int, Int, Int)
reverseStep (fr@(Frame _ _ _ _ n m)) vf vr off delta d k0 = go k0
  where
    go k
      | k > d = None
      | k < 0 - m || k > n =
        arraySetUnsafe (off + k) (0 - 1) vr
        go (k + 2)
      | otherwise =
        let x0 = enterX n m k off vr
        let x = if x0 < 0 then 0 - 1 else snakeBack fr x0 (x0 - k)
        arraySetUnsafe (off + k) x vr
        if isEven delta
          && abs (delta - k) <= d
          && reaches n x (arrayGetUnsafe (off + delta - k) vf) then
          Some (n - x, m - (x - k), n - x0, m - (x0 - k))
        else
          go (k + 2)

-- `snake` on the reversed frame: x and y count back from the far corner.
snakeBack : Eq a => Frame a -> Int -> Int -> Int
snakeBack (Frame xs ys xlo ylo n m) x0 y0 = go x0 y0
  where
    go x y
      | x < n
        && y < m
        && arrayGetUnsafe (xlo + n - 1 - x) xs
          == arrayGetUnsafe (ylo + m - 1 - y) ys = go (x + 1) (y + 1)
      | otherwise = x

-- # Unified format

{- | Compares two texts and prints the difference in unified format, with
   `ctx` unchanged lines around each change.

   Each text comes with the label that names it in the two header lines. The
   result is empty when the texts are equal. The format has no timestamps,
   so the headers are the label alone.

   > unified 1 ("old", "a\nb\nc\n") ("new", "a\nB\nc\n")
   "--- old\n+++ new\n@@ -1,3 +1,3 @@\n a\n-b\n+B\n c\n"
   > unified 3 ("old", "same\n") ("new", "same\n")
   ""
   > unified 0 ("old", "") ("new", "x\n")
   "--- old\n+++ new\n@@ -0,0 +1 @@\n+x\n" -}
export
unified : Int -> (String, String) -> (String, String) -> String
unified ctx (labelA, a) (labelB, b)
  | a == b = ""
  | otherwise =
    let script = lineScript (splitLines a) (splitLines b)
    let hs = hunks (if ctx < 0 then 0 else ctx) (runs (annotate script 0 0 []))
    concat ("--- \{labelA}\n+++ \{labelB}\n" :: map renderHunk hs)

-- A line with its number, which is the same for equal lines of either text,
-- and whether the other text has an equal line.
data Numbered = Numbered String Int Bool

-- The script for two texts' lines. The common first and last lines are cut
-- off, as for `editScript`. In what is left, a line the other side lacks can
-- never be kept, so only the lines that have an equal there are compared, as
-- numbers, and the others are put back in their places as deletions and
-- insertions.
lineScript : List String -> List String -> List (Edit String)
lineScript ls rs =
  let numbers = numbering (ls ++ rs) (fromList [])
  let (pre, l1, r1) = sharedLead (numbered ls numbers) (numbered rs numbers) []
  let (suf, l2, r2) = sharedLead (reverse l1) (reverse r1) []
  let middleL = reverse l2
  let middleR = reverse r2
  let idsL = map snd middleL
  let idsR = map snd middleR
  let inL = presence (size numbers) idsL
  let inR = presence (size numbers) idsR
  let left = tagged (map fst middleL) idsL inR []
  let right = tagged (map fst middleR) idsR inL []
  let script = editScript (partnered left) (partnered right)
  map keepOf (reverse pre)
    ++ deletesFirst (mergeScript left right script [])
    ++ map keepOf suf

numbered : List String -> Map String Int -> List (String, Int)
numbered lines numbers = map (line => (line, numberOf line numbers)) lines

keepOf : (String, Int) -> Edit String
keepOf (line, _) = Keep line

-- Splits off the lines two lists start with in common: those, last first,
-- then what is left of each.
sharedLead : List (String, Int) ->
  List (String, Int) ->
  List (String, Int) ->
  (List (String, Int), List (String, Int), List (String, Int))
sharedLead ((x@(_, i)) :: xs) ((_, j) :: ys) acc
  | i == j = sharedLead xs ys (x :: acc)
sharedLead xs ys acc = (acc, xs, ys)

-- Pairs each line with its number and whether `other` holds that number.
tagged : List String -> List Int -> Array Bool -> List Numbered -> List Numbered
tagged (line :: lines) (i :: ids) other acc =
  tagged lines ids other (Numbered line i (arrayGetUnsafe i other) :: acc)
tagged _ _ _ acc = reverse acc

numbering : List String -> Map String Int -> Map String Int
numbering [] seen = seen
numbering (line :: rest) seen = match get line seen
  Some _ => numbering rest seen
  None => numbering rest (insert line (size seen) seen)

numberOf : String -> Map String Int -> Int
numberOf line numbers = getOr 0 line numbers

-- Which numbers occur among `ids`, as an array indexed by number.
presence : Int -> List Int -> Array Bool
presence count ids =
  let seen = arrayMake count False
  markAll ids seen
  seen

markAll : List Int -> Array Bool -> Unit
markAll [] _ = ()
markAll (i :: rest) seen =
  arraySetUnsafe i True seen
  markAll rest seen

partnered : List Numbered -> List Int
partnered ls = flatMap partnerNumber ls

partnerNumber : Numbered -> List Int
partnerNumber (Numbered _ i True) = [i]
partnerNumber _ = []

-- Rebuilds the script of the whole lines from the script of the partnered
-- ones. At each step a line without a partner is emitted first, a deletion
-- before an insertion; otherwise the next step of `script` is taken. `acc`
-- is the script so far, in reverse.
mergeScript : List Numbered ->
  List Numbered ->
  List (Edit Int) ->
  List (Edit String) ->
  List (Edit String)
mergeScript ((Numbered l _ False) :: ls) rs script acc =
  mergeScript ls rs script (Delete l :: acc)
mergeScript ls ((Numbered r _ False) :: rs) script acc =
  mergeScript ls rs script (Insert r :: acc)
mergeScript ((Numbered l _ _) :: ls) ((Numbered _ _ _) :: rs) ((Keep _) :: script) acc =
  mergeScript ls rs script (Keep l :: acc)
mergeScript ((Numbered l _ _) :: ls) rs ((Delete _) :: script) acc =
  mergeScript ls rs script (Delete l :: acc)
mergeScript ls ((Numbered r _ _) :: rs) ((Insert _) :: script) acc =
  mergeScript ls rs script (Insert r :: acc)
mergeScript ls rs _ acc =
  reverse acc
    ++ map (n => Delete (lineOf n)) ls
    ++ map (n => Insert (lineOf n)) rs

lineOf : Numbered -> String
lineOf (Numbered l _ _) = l

-- An edit with the number of lines of each text that precede it.
data Entry = Entry (Edit String) Int Int

-- Lines keep their LF, so a last line without one differs from the same line
-- with one, as it does for `diff`. `string.lines` drops the LF and a CR, which
-- would hide that difference.
splitLines : String -> List String
-- Keeps each LF, which string.lines drops.
-- lint-disable-next-line rule-stdlib-reimpl
splitLines text = terminate (split "\n" text) []

terminate : List String -> List String -> List String
terminate [] acc = reverse acc
terminate [lastPiece] acc =
  reverse (if lastPiece == "" then acc else lastPiece :: acc)
terminate (piece :: rest) acc = terminate rest ("\{piece}\n" :: acc)

annotate : List (Edit String) -> Int -> Int -> List Entry -> List Entry
annotate [] _ _ acc = reverse acc
annotate ((e@(Keep _)) :: rest) i j acc =
  annotate rest (i + 1) (j + 1) (Entry e i j :: acc)
annotate ((e@(Delete _)) :: rest) i j acc =
  annotate rest (i + 1) j (Entry e i j :: acc)
annotate ((e@(Insert _)) :: rest) i j acc =
  annotate rest i (j + 1) (Entry e i j :: acc)

isKeep : Entry -> Bool
isKeep (Entry (Keep _) _ _) = True
isKeep _ = False

runs : List Entry -> List (List Entry)
runs = groupBy (e1 e2 => isKeep e1 == isKeep e2)

-- Cuts the runs into hunks. `prev` is the unchanged run before the current
-- change, `cur` the open hunk in reverse, `acc` the finished hunks in reverse.
-- Unchanged runs of at most `2 * ctx` lines between changes keep the hunk open.
hunks : Int -> List (List Entry) -> List (List Entry)
hunks ctx rs = hunksGo ctx rs [] [] []

hunksGo : Int ->
  List (List Entry) ->
  List Entry ->
  List Entry ->
  List (List Entry) ->
  List (List Entry)
hunksGo ctx xs0 prev cur0 acc = go xs0 cur0
  where
    go [] cur = reverse (closeHunk cur acc)
    go ((run@(entry :: _)) :: rest) cur
      | isKeep entry = keepRun ctx run rest cur acc
    go (run :: rest) cur = go rest (reverse run ++ opened ctx prev cur)

-- The open hunk, or the context that opens one when none is open.
opened : Int -> List Entry -> List Entry -> List Entry
opened ctx prev [] = take ctx (reverse prev)
opened _ _ cur = cur

keepRun : Int ->
  List Entry ->
  List (List Entry) ->
  List Entry ->
  List (List Entry) ->
  List (List Entry)
keepRun ctx run rest [] acc = hunksGo ctx rest run [] acc
keepRun ctx run [] cur acc =
  reverse (closeHunk (reverse (take ctx run) ++ cur) acc)
keepRun ctx run rest cur acc
  | length run <= 2 * ctx = hunksGo ctx rest run (reverse run ++ cur) acc
  | otherwise =
    hunksGo ctx rest run [] (closeHunk (reverse (take ctx run) ++ cur) acc)

closeHunk : List Entry -> List (List Entry) -> List (List Entry)
closeHunk [] acc = acc
closeHunk cur acc = reverse cur :: acc

renderHunk : List Entry -> String
renderHunk [] = ""
renderHunk (es@((Entry _ i j) :: _)) =
  let nA = count (e => not (isInsert e)) es
  let nB = count (e => not (isDelete e)) es
  let header = "@@ -\{range i nA} +\{range j nB} @@\n"
  concat (header :: map renderEntry es)

-- `start,count`, with the count dropped when it is 1. An empty range starts at
-- the line before it.
range : Int -> Int -> String
range before count
  | count == 0 = "\{before},0"
  | count == 1 = "\{before + 1}"
  | otherwise = "\{before + 1},\{count}"

isInsert : Entry -> Bool
isInsert (Entry (Insert _) _ _) = True
isInsert _ = False

isDelete : Entry -> Bool
isDelete (Entry (Delete _) _ _) = True
isDelete _ = False

renderEntry : Entry -> String
renderEntry (Entry e _ _) = match e
  Keep l => renderLine " " l
  Delete l => renderLine "-" l
  Insert l => renderLine "+" l

renderLine : String -> String -> String
renderLine sign l =
  if endsWith "\n" l then
    "\{sign}\{l}"
  else
    "\{sign}\{l}\n\\ No newline at end of file\n"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Eq" false) (mem "Debug" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "take" false) (mem "groupBy" false))))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "concat" false) (mem "endsWith" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "fromList" false) (mem "get" false) (mem "getOr" false) (mem "insert" false) (mem "size" false))))
(DData Public "Edit" ("a") ((variant "Keep" (ConPos (TyVar "a"))) (variant "Insert" (ConPos (TyVar "a"))) (variant "Delete" (ConPos (TyVar "a")))) ())
(DImpl true "Eq" ((TyApp (TyCon "Edit") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Keep" (PVar "$der$a0")) (PCon "Keep" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Insert" (PVar "$der$a0")) (PCon "Insert" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Delete" (PVar "$der$a0")) (PCon "Delete" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyApp (TyCon "Edit") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Keep" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Keep ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Insert" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Insert ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Delete" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Delete ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "editScript" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a")))))))
(DFunDef false "editScript" ((PVar "a") (PVar "b")) (EApp (EVar "deletesFirst") (EApp (EApp (EVar "shortest") (EVar "a")) (EVar "b"))))
(DTypeSig false "searchBound" (TyCon "Int"))
(DFunDef false "searchBound" () (ELit (LInt 1000)))
(DTypeSig false "shortest" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a")))))))
(DFunDef false "shortest" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "shortestWithin") (EVar "searchBound")) (EVar "a")) (EVar "b")))
(DTypeSig false "shortestWithin" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))))))))
(DFunDef false "shortestWithin" ((PVar "bound") (PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "xs") (EApp (EVar "arrayFromList") (EVar "a"))) (DoLet false false (PVar "ys") (EApp (EVar "arrayFromList") (EVar "b"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "xs"))) (DoLet false false (PVar "m") (EApp (EVar "arrayLength") (EVar "ys"))) (DoLet false false (PVar "pre") (EApp (EApp (EApp (EVar "commonPrefix") (EVar "xs")) (EVar "ys")) (EApp (EApp (EVar "min") (EVar "n")) (EVar "m")))) (DoLet false false (PVar "suf") (EApp (EApp (EApp (EApp (EApp (EVar "commonSuffix") (EVar "xs")) (EVar "ys")) (EVar "n")) (EVar "m")) (EBinOp "-" (EApp (EApp (EVar "min") (EVar "n")) (EVar "m")) (EVar "pre")))) (DoLet false false (PVar "middle") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Frame") (EVar "xs")) (EVar "ys")) (EVar "pre")) (EVar "pre")) (EBinOp "-" (EBinOp "-" (EVar "n") (EVar "pre")) (EVar "suf"))) (EBinOp "-" (EBinOp "-" (EVar "m") (EVar "pre")) (EVar "suf")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "editsBetween") (EVar "Keep")) (EVar "xs")) (ELit (LInt 0))) (EVar "pre")) (EApp (EApp (EApp (EVar "solve") (EVar "bound")) (EVar "middle")) (EApp (EApp (EApp (EApp (EApp (EVar "editsBetween") (EVar "Keep")) (EVar "xs")) (EBinOp "-" (EVar "n") (EVar "suf"))) (EVar "n")) (EListLit)))))))
(DTypeSig false "commonPrefix" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "commonPrefix" ((PVar "xs") (PVar "ys") (PVar "limit")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "limit")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "xs")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "ys")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "commonSuffix" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))))
(DFunDef false "commonSuffix" ((PVar "xs") (PVar "ys") (PVar "n") (PVar "m") (PVar "limit")) (ELetGroup ((lgb "go" (clause ((PVar "j")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "j") (EVar "limit")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "j"))) (EVar "xs")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "-" (EVar "m") (ELit (LInt 1))) (EVar "j"))) (EVar "ys")))) (EApp (EVar "go") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "j") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DData Private "Frame" ("a") ((variant "Frame" (ConPos (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))) ())
(DTypeSig false "solve" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))))))))
(DFunDef false "solve" ((PVar "bound") (PAs "fr" (PCon "Frame" (PVar "xs") (PVar "ys") (PVar "xlo") (PVar "ylo") (PVar "n") (PVar "m"))) (PVar "acc")) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EVar "editsBetween") (EVar "Insert")) (EVar "ys")) (EVar "ylo")) (EBinOp "+" (EVar "ylo") (EVar "m"))) (EVar "acc")) (EIf (EBinOp "==" (EVar "m") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EVar "editsBetween") (EVar "Delete")) (EVar "xs")) (EVar "xlo")) (EBinOp "+" (EVar "xlo") (EVar "n"))) (EVar "acc")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "forward") (EVar "fr")) (EVar "bound")) (arm (PCon "Some" (PTuple (PVar "d") (PVar "snaps"))) () (EApp (EApp (EApp (EApp (EVar "backtrack") (EVar "fr")) (EVar "d")) (EVar "snaps")) (EVar "acc"))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "x0") (PVar "y0") (PVar "x1") (PVar "y1")) (EApp (EVar "middleSnake") (EVar "fr"))) (DoLet false false (PVar "right") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Frame") (EVar "xs")) (EVar "ys")) (EBinOp "+" (EVar "xlo") (EVar "x1"))) (EBinOp "+" (EVar "ylo") (EVar "y1"))) (EBinOp "-" (EVar "n") (EVar "x1"))) (EBinOp "-" (EVar "m") (EVar "y1")))) (DoLet false false (PVar "left") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Frame") (EVar "xs")) (EVar "ys")) (EVar "xlo")) (EVar "ylo")) (EVar "x0")) (EVar "y0"))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "solve") (EVar "bound")) (EVar "right")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EVar "solve") (EVar "bound")) (EVar "left")) (EApp (EApp (EApp (EApp (EApp (EVar "editsBetween") (EVar "Keep")) (EVar "xs")) (EBinOp "+" (EVar "xlo") (EVar "x0"))) (EBinOp "+" (EVar "xlo") (EVar "x1"))) (EVar "after"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "deletesFirst" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a")))))
(DFunDef false "deletesFirst" ((PVar "script")) (EApp (EApp (EApp (EApp (EVar "deletesFirstGo") (EVar "script")) (EListLit)) (EListLit)) (EListLit)))
(DTypeSig false "deletesFirstGo" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))))))))
(DFunDef false "deletesFirstGo" ((PList) (PVar "dels") (PVar "ins") (PVar "acc")) (EApp (EVar "reverse") (EBinOp "++" (EBinOp "++" (EVar "ins") (EVar "dels")) (EVar "acc"))))
(DFunDef false "deletesFirstGo" ((PCons (PCon "Delete" (PVar "x")) (PVar "rest")) (PVar "dels") (PVar "ins") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "deletesFirstGo") (EVar "rest")) (EBinOp "::" (EApp (EVar "Delete") (EVar "x")) (EVar "dels"))) (EVar "ins")) (EVar "acc")))
(DFunDef false "deletesFirstGo" ((PCons (PCon "Insert" (PVar "x")) (PVar "rest")) (PVar "dels") (PVar "ins") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "deletesFirstGo") (EVar "rest")) (EVar "dels")) (EBinOp "::" (EApp (EVar "Insert") (EVar "x")) (EVar "ins"))) (EVar "acc")))
(DFunDef false "deletesFirstGo" ((PCons (PCon "Keep" (PVar "x")) (PVar "rest")) (PVar "dels") (PVar "ins") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "deletesFirstGo") (EVar "rest")) (EListLit)) (EListLit)) (EBinOp "::" (EApp (EVar "Keep") (EVar "x")) (EBinOp "++" (EBinOp "++" (EVar "ins") (EVar "dels")) (EVar "acc")))))
(DTypeSig false "forward" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyCon "Array") (TyCon "Int")))))))))
(DFunDef false "forward" ((PAs "fr" (PCon "Frame" PWild PWild PWild PWild (PVar "n") (PVar "m"))) (PVar "bound")) (EBlock (DoLet false false (PVar "limit") (EApp (EApp (EVar "min") (EVar "bound")) (EBinOp "+" (EVar "n") (EVar "m")))) (DoLet false false (PVar "off") (EBinOp "+" (EVar "limit") (ELit (LInt 1)))) (DoLet false false (PVar "v") (EApp (EApp (EVar "arrayMake") (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "limit")) (ELit (LInt 3)))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "search") (EVar "fr")) (EVar "off")) (EVar "v")) (EVar "limit")) (ELit (LInt 0))) (EListLit)))))
(DTypeSig false "search" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Array") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyCon "Array") (TyCon "Int")))))))))))))
(DFunDef false "search" ((PVar "fr") (PVar "off") (PVar "v") (PVar "limit") (PVar "d0") (PVar "snaps0")) (ELetGroup ((lgb "go" (clause ((PVar "d") (PVar "snaps")) (EIf (EBinOp ">" (EVar "d") (EVar "limit")) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "saved") (EApp (EApp (EVar "arrayMakeWith") (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "d")) (ELit (LInt 3)))) (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "-" (EBinOp "-" (EVar "off") (EVar "d")) (ELit (LInt 1))) (EVar "i"))) (EVar "v"))))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EApp (EVar "sweep") (EVar "fr")) (EVar "off")) (EVar "v")) (EVar "d")) (EBinOp "-" (ELit (LInt 0)) (EVar "d"))) (EApp (EVar "Some") (ETuple (EVar "d") (EBinOp "::" (EVar "saved") (EVar "snaps")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EBinOp "::" (EVar "saved") (EVar "snaps")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "d0")) (EVar "snaps0"))))
(DTypeSig false "sweep" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))))
(DFunDef false "sweep" ((PAs "fr" (PCon "Frame" PWild PWild PWild PWild (PVar "n") (PVar "m"))) (PVar "off") (PVar "v") (PVar "d") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EIf (EBinOp ">" (EVar "k") (EVar "d")) (EVar "False") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "up") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "+" (EVar "off") (EVar "k")) (ELit (LInt 1)))) (EVar "v"))) (DoLet false false (PVar "left") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "+" (EVar "off") (EVar "k")) (ELit (LInt 1)))) (EVar "v"))) (DoLet false false (PVar "x0") (EIf (EApp (EApp (EApp (EApp (EVar "comesFromAbove") (EVar "d")) (EVar "k")) (EVar "left")) (EVar "up")) (EVar "up") (EBinOp "+" (EVar "left") (ELit (LInt 1))))) (DoLet false false (PVar "x") (EApp (EApp (EApp (EVar "snake") (EVar "fr")) (EVar "x0")) (EBinOp "-" (EVar "x0") (EVar "k")))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "off") (EVar "k"))) (EVar "x")) (EVar "v"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "x") (EVar "n")) (EBinOp ">=" (EBinOp "-" (EVar "x") (EVar "k")) (EVar "m"))) (EVar "True") (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 2))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "k0"))))
(DTypeSig false "comesFromAbove" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "comesFromAbove" ((PVar "d") (PVar "k") (PVar "left") (PVar "up")) (EBinOp "||" (EBinOp "==" (EVar "k") (EBinOp "-" (ELit (LInt 0)) (EVar "d"))) (EBinOp "&&" (EBinOp "/=" (EVar "k") (EVar "d")) (EBinOp "<" (EVar "left") (EVar "up")))))
(DTypeSig false "snake" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "snake" ((PCon "Frame" (PVar "xs") (PVar "ys") (PVar "xlo") (PVar "ylo") (PVar "n") (PVar "m")) (PVar "x0") (PVar "y0")) (ELetGroup ((lgb "go" (clause ((PVar "x") (PVar "y")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "x") (EVar "n")) (EBinOp "<" (EVar "y") (EVar "m"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "xlo") (EVar "x"))) (EVar "xs")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "ylo") (EVar "y"))) (EVar "ys")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "x") (ELit (LInt 1)))) (EBinOp "+" (EVar "y") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "x") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "x0")) (EVar "y0"))))
(DTypeSig false "backtrack" (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Array") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))))))))
(DFunDef false "backtrack" ((PCon "Frame" (PVar "xs") (PVar "ys") (PVar "xlo") (PVar "ylo") (PVar "n") (PVar "m")) (PVar "d0") (PVar "hist0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "x") (PVar "y") (PVar "d") (PCons (PVar "saved") (PVar "rest")) (PVar "acc")) (EIf (EBinOp ">" (EVar "d") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "k") (EBinOp "-" (EVar "x") (EVar "y"))) (DoLet false false (PVar "up") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "+" (EVar "k") (EVar "d")) (ELit (LInt 2)))) (EVar "saved"))) (DoLet false false (PVar "left") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "k") (EVar "d"))) (EVar "saved"))) (DoLet false false (PVar "fromAbove") (EApp (EApp (EApp (EApp (EVar "comesFromAbove") (EVar "d")) (EVar "k")) (EVar "left")) (EVar "up"))) (DoLet false false (PVar "prevX") (EIf (EVar "fromAbove") (EVar "up") (EVar "left"))) (DoLet false false (PVar "prevY") (EBinOp "-" (EVar "prevX") (EIf (EVar "fromAbove") (EBinOp "+" (EVar "k") (ELit (LInt 1))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (DoLet false false (PVar "midX") (EIf (EVar "fromAbove") (EVar "prevX") (EBinOp "+" (EVar "prevX") (ELit (LInt 1))))) (DoLet false false (PVar "edit") (EIf (EVar "fromAbove") (EApp (EVar "Insert") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "ylo") (EVar "prevY"))) (EVar "ys"))) (EApp (EVar "Delete") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "xlo") (EVar "prevX"))) (EVar "xs"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "prevX")) (EVar "prevY")) (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "edit") (EApp (EApp (EApp (EApp (EApp (EVar "editsBetween") (EVar "Keep")) (EVar "xs")) (EBinOp "+" (EVar "xlo") (EVar "midX"))) (EBinOp "+" (EVar "xlo") (EVar "x"))) (EVar "acc")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "x") PWild PWild PWild (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "editsBetween") (EVar "Keep")) (EVar "xs")) (EVar "xlo")) (EBinOp "+" (EVar "xlo") (EVar "x"))) (EVar "acc"))))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "n")) (EVar "m")) (EVar "d0")) (EVar "hist0")) (EVar "acc0"))))
(DTypeSig false "editsBetween" (TyFun (TyFun (TyVar "a") (TyApp (TyCon "Edit") (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a")))))))))
(DFunDef false "editsBetween" ((PVar "edit") (PVar "xs") (PVar "lo") (PVar "hi0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "hi") (PVar "acc")) (EIf (EBinOp "<=" (EVar "hi") (EVar "lo")) (EVar "acc") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "edit") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EVar "xs"))) (EVar "acc"))))))) (EApp (EApp (EVar "go") (EVar "hi0")) (EVar "acc0"))))
(DTypeSig false "middleSnake" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "middleSnake" ((PAs "fr" (PCon "Frame" PWild PWild PWild PWild (PVar "n") (PVar "m")))) (EBlock (DoLet false false (PVar "half") (EBinOp "/" (EBinOp "+" (EBinOp "+" (EVar "n") (EVar "m")) (ELit (LInt 1))) (ELit (LInt 2)))) (DoLet false false (PVar "off") (EBinOp "+" (EVar "half") (ELit (LInt 1)))) (DoLet false false (PVar "vf") (EApp (EApp (EVar "arrayMake") (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "half")) (ELit (LInt 3)))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))) (DoLet false false (PVar "vr") (EApp (EApp (EVar "arrayMake") (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "half")) (ELit (LInt 3)))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "off") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "vf"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "off") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "vr"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "meet") (EVar "fr")) (EVar "vf")) (EVar "vr")) (EVar "off")) (EBinOp "-" (EVar "n") (EVar "m"))) (ELit (LInt 0))))))
(DTypeSig false "meet" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))))))
(DFunDef false "meet" ((PVar "fr") (PVar "vf") (PVar "vr") (PVar "off") (PVar "delta") (PVar "d0")) (ELetGroup ((lgb "go" (clause ((PVar "d")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "forwardStep") (EVar "fr")) (EVar "vf")) (EVar "vr")) (EVar "off")) (EVar "delta")) (EVar "d")) (EBinOp "-" (ELit (LInt 0)) (EVar "d"))) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reverseStep") (EVar "fr")) (EVar "vf")) (EVar "vr")) (EVar "off")) (EVar "delta")) (EVar "d")) (EBinOp "-" (ELit (LInt 0)) (EVar "d"))) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EApp (EVar "go") (EBinOp "+" (EVar "d") (ELit (LInt 1))))))))))) (EApp (EVar "go") (EVar "d0"))))
(DTypeSig false "enterX" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "Int")))))))
(DFunDef false "enterX" ((PVar "n") (PVar "m") (PVar "k") (PVar "off") (PVar "v")) (EBlock (DoLet false false (PVar "up") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "+" (EVar "off") (EVar "k")) (ELit (LInt 1)))) (EVar "v"))) (DoLet false false (PVar "left") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "+" (EVar "off") (EVar "k")) (ELit (LInt 1)))) (EVar "v"))) (DoLet false false (PVar "upOk") (EBinOp "&&" (EBinOp ">=" (EVar "up") (ELit (LInt 0))) (EBinOp "<" (EBinOp "-" (EVar "up") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "m")))) (DoLet false false (PVar "leftOk") (EBinOp "&&" (EBinOp ">=" (EVar "left") (ELit (LInt 0))) (EBinOp "<" (EVar "left") (EVar "n")))) (DoExpr (EIf (EBinOp "&&" (EVar "upOk") (EBinOp "||" (EApp (EVar "not") (EVar "leftOk")) (EBinOp "<" (EVar "left") (EVar "up")))) (EVar "up") (EIf (EVar "leftOk") (EBinOp "+" (EVar "left") (ELit (LInt 1))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))))))
(DTypeSig false "reaches" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "reaches" ((PVar "n") (PVar "x") (PVar "other")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "x") (ELit (LInt 0))) (EBinOp ">=" (EVar "other") (ELit (LInt 0)))) (EBinOp ">=" (EBinOp "+" (EVar "x") (EVar "other")) (EVar "n"))))
(DTypeSig false "forwardStep" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))))))))
(DFunDef false "forwardStep" ((PAs "fr" (PCon "Frame" PWild PWild PWild PWild (PVar "n") (PVar "m"))) (PVar "vf") (PVar "vr") (PVar "off") (PVar "delta") (PVar "d") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EIf (EBinOp ">" (EVar "k") (EVar "d")) (EVar "None") (EIf (EBinOp "||" (EBinOp "<" (EVar "k") (EBinOp "-" (ELit (LInt 0)) (EVar "m"))) (EBinOp ">" (EVar "k") (EVar "n"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "off") (EVar "k"))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EVar "vf"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 2)))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "x0") (EApp (EApp (EApp (EApp (EApp (EVar "enterX") (EVar "n")) (EVar "m")) (EVar "k")) (EVar "off")) (EVar "vf"))) (DoLet false false (PVar "x") (EIf (EBinOp "<" (EVar "x0") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EApp (EApp (EApp (EVar "snake") (EVar "fr")) (EVar "x0")) (EBinOp "-" (EVar "x0") (EVar "k"))))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "off") (EVar "k"))) (EVar "x")) (EVar "vf"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isOdd") (EVar "delta")) (EBinOp "<" (EApp (EVar "abs") (EBinOp "-" (EVar "delta") (EVar "k"))) (EVar "d"))) (EApp (EApp (EApp (EVar "reaches") (EVar "n")) (EVar "x")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "+" (EVar "off") (EVar "delta")) (EVar "k"))) (EVar "vr")))) (EApp (EVar "Some") (ETuple (EVar "x0") (EBinOp "-" (EVar "x0") (EVar "k")) (EVar "x") (EBinOp "-" (EVar "x") (EVar "k")))) (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 2))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "k0"))))
(DTypeSig false "reverseStep" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))))))))
(DFunDef false "reverseStep" ((PAs "fr" (PCon "Frame" PWild PWild PWild PWild (PVar "n") (PVar "m"))) (PVar "vf") (PVar "vr") (PVar "off") (PVar "delta") (PVar "d") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EIf (EBinOp ">" (EVar "k") (EVar "d")) (EVar "None") (EIf (EBinOp "||" (EBinOp "<" (EVar "k") (EBinOp "-" (ELit (LInt 0)) (EVar "m"))) (EBinOp ">" (EVar "k") (EVar "n"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "off") (EVar "k"))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EVar "vr"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 2)))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "x0") (EApp (EApp (EApp (EApp (EApp (EVar "enterX") (EVar "n")) (EVar "m")) (EVar "k")) (EVar "off")) (EVar "vr"))) (DoLet false false (PVar "x") (EIf (EBinOp "<" (EVar "x0") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EApp (EApp (EApp (EVar "snakeBack") (EVar "fr")) (EVar "x0")) (EBinOp "-" (EVar "x0") (EVar "k"))))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "off") (EVar "k"))) (EVar "x")) (EVar "vr"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEven") (EVar "delta")) (EBinOp "<=" (EApp (EVar "abs") (EBinOp "-" (EVar "delta") (EVar "k"))) (EVar "d"))) (EApp (EApp (EApp (EVar "reaches") (EVar "n")) (EVar "x")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "+" (EVar "off") (EVar "delta")) (EVar "k"))) (EVar "vf")))) (EApp (EVar "Some") (ETuple (EBinOp "-" (EVar "n") (EVar "x")) (EBinOp "-" (EVar "m") (EBinOp "-" (EVar "x") (EVar "k"))) (EBinOp "-" (EVar "n") (EVar "x0")) (EBinOp "-" (EVar "m") (EBinOp "-" (EVar "x0") (EVar "k"))))) (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 2))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "k0"))))
(DTypeSig false "snakeBack" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "snakeBack" ((PCon "Frame" (PVar "xs") (PVar "ys") (PVar "xlo") (PVar "ylo") (PVar "n") (PVar "m")) (PVar "x0") (PVar "y0")) (ELetGroup ((lgb "go" (clause ((PVar "x") (PVar "y")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "x") (EVar "n")) (EBinOp "<" (EVar "y") (EVar "m"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "-" (EBinOp "+" (EVar "xlo") (EVar "n")) (ELit (LInt 1))) (EVar "x"))) (EVar "xs")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "-" (EBinOp "+" (EVar "ylo") (EVar "m")) (ELit (LInt 1))) (EVar "y"))) (EVar "ys")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "x") (ELit (LInt 1)))) (EBinOp "+" (EVar "y") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "x") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "x0")) (EVar "y0"))))
(DTypeSig true "unified" (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))))
(DFunDef false "unified" ((PVar "ctx") (PTuple (PVar "labelA") (PVar "a")) (PTuple (PVar "labelB") (PVar "b"))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit (LString "")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "script") (EApp (EApp (EVar "lineScript") (EApp (EVar "splitLines") (EVar "a"))) (EApp (EVar "splitLines") (EVar "b")))) (DoLet false false (PVar "hs") (EApp (EApp (EVar "hunks") (EIf (EBinOp "<" (EVar "ctx") (ELit (LInt 0))) (ELit (LInt 0)) (EVar "ctx"))) (EApp (EVar "runs") (EApp (EApp (EApp (EApp (EVar "annotate") (EVar "script")) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit))))) (DoExpr (EApp (EVar "concat") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "--- ")) (EApp (EVar "$core.display") (EVar "labelA"))) (ELit (LString "\n+++ "))) (EApp (EVar "$core.display") (EVar "labelB"))) (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EVar "renderHunk")) (EVar "hs")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Private "Numbered" () ((variant "Numbered" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Bool")))) ())
(DTypeSig false "lineScript" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyCon "String"))))))
(DFunDef false "lineScript" ((PVar "ls") (PVar "rs")) (EBlock (DoLet false false (PVar "numbers") (EApp (EApp (EVar "numbering") (EBinOp "++" (EVar "ls") (EVar "rs"))) (EApp (EVar "fromList") (EListLit)))) (DoLet false false (PTuple (PVar "pre") (PVar "l1") (PVar "r1")) (EApp (EApp (EApp (EVar "sharedLead") (EApp (EApp (EVar "numbered") (EVar "ls")) (EVar "numbers"))) (EApp (EApp (EVar "numbered") (EVar "rs")) (EVar "numbers"))) (EListLit))) (DoLet false false (PTuple (PVar "suf") (PVar "l2") (PVar "r2")) (EApp (EApp (EApp (EVar "sharedLead") (EApp (EVar "reverse") (EVar "l1"))) (EApp (EVar "reverse") (EVar "r1"))) (EListLit))) (DoLet false false (PVar "middleL") (EApp (EVar "reverse") (EVar "l2"))) (DoLet false false (PVar "middleR") (EApp (EVar "reverse") (EVar "r2"))) (DoLet false false (PVar "idsL") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "middleL"))) (DoLet false false (PVar "idsR") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "middleR"))) (DoLet false false (PVar "inL") (EApp (EApp (EVar "presence") (EApp (EVar "size") (EVar "numbers"))) (EVar "idsL"))) (DoLet false false (PVar "inR") (EApp (EApp (EVar "presence") (EApp (EVar "size") (EVar "numbers"))) (EVar "idsR"))) (DoLet false false (PVar "left") (EApp (EApp (EApp (EApp (EVar "tagged") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "middleL"))) (EVar "idsL")) (EVar "inR")) (EListLit))) (DoLet false false (PVar "right") (EApp (EApp (EApp (EApp (EVar "tagged") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "middleR"))) (EVar "idsR")) (EVar "inL")) (EListLit))) (DoLet false false (PVar "script") (EApp (EApp (EVar "editScript") (EApp (EVar "partnered") (EVar "left"))) (EApp (EVar "partnered") (EVar "right")))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "keepOf")) (EApp (EVar "reverse") (EVar "pre"))) (EApp (EVar "deletesFirst") (EApp (EApp (EApp (EApp (EVar "mergeScript") (EVar "left")) (EVar "right")) (EVar "script")) (EListLit)))) (EApp (EApp (EVar "map") (EVar "keepOf")) (EVar "suf"))))))
(DTypeSig false "numbered" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "numbered" ((PVar "lines") (PVar "numbers")) (EApp (EApp (EVar "map") (ELam ((PVar "line")) (ETuple (EVar "line") (EApp (EApp (EVar "numberOf") (EVar "line")) (EVar "numbers"))))) (EVar "lines")))
(DTypeSig false "keepOf" (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "Edit") (TyCon "String"))))
(DFunDef false "keepOf" ((PTuple (PVar "line") PWild)) (EApp (EVar "Keep") (EVar "line")))
(DTypeSig false "sharedLead" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))))
(DFunDef false "sharedLead" ((PCons (PAs "x" (PTuple PWild (PVar "i"))) (PVar "xs")) (PCons (PTuple PWild (PVar "j")) (PVar "ys")) (PVar "acc")) (EIf (EBinOp "==" (EVar "i") (EVar "j")) (EApp (EApp (EApp (EVar "sharedLead") (EVar "xs")) (EVar "ys")) (EBinOp "::" (EVar "x") (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "sharedLead" ((PVar "xs") (PVar "ys") (PVar "acc")) (ETuple (EVar "acc") (EVar "xs") (EVar "ys")))
(DTypeSig false "tagged" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Numbered")) (TyApp (TyCon "List") (TyCon "Numbered")))))))
(DFunDef false "tagged" ((PCons (PVar "line") (PVar "lines")) (PCons (PVar "i") (PVar "ids")) (PVar "other") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "tagged") (EVar "lines")) (EVar "ids")) (EVar "other")) (EBinOp "::" (EApp (EApp (EApp (EVar "Numbered") (EVar "line")) (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "other"))) (EVar "acc"))))
(DFunDef false "tagged" (PWild PWild PWild (PVar "acc")) (EApp (EVar "reverse") (EVar "acc")))
(DTypeSig false "numbering" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "numbering" ((PList) (PVar "seen")) (EVar "seen"))
(DFunDef false "numbering" ((PCons (PVar "line") (PVar "rest")) (PVar "seen")) (EMatch (EApp (EApp (EVar "get") (EVar "line")) (EVar "seen")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "numbering") (EVar "rest")) (EVar "seen"))) (arm (PCon "None") () (EApp (EApp (EVar "numbering") (EVar "rest")) (EApp (EApp (EApp (EVar "insert") (EVar "line")) (EApp (EVar "size") (EVar "seen"))) (EVar "seen"))))))
(DTypeSig false "numberOf" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "numberOf" ((PVar "line") (PVar "numbers")) (EApp (EApp (EApp (EVar "getOr") (ELit (LInt 0))) (EVar "line")) (EVar "numbers")))
(DTypeSig false "presence" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Array") (TyCon "Bool")))))
(DFunDef false "presence" ((PVar "count") (PVar "ids")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "arrayMake") (EVar "count")) (EVar "False"))) (DoExpr (EApp (EApp (EVar "markAll") (EVar "ids")) (EVar "seen"))) (DoExpr (EVar "seen"))))
(DTypeSig false "markAll" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Bool")) (TyCon "Unit"))))
(DFunDef false "markAll" ((PList) PWild) (ELit LUnit))
(DFunDef false "markAll" ((PCons (PVar "i") (PVar "rest")) (PVar "seen")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EVar "True")) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "markAll") (EVar "rest")) (EVar "seen")))))
(DTypeSig false "partnered" (TyFun (TyApp (TyCon "List") (TyCon "Numbered")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "partnered" ((PVar "ls")) (EApp (EApp (EVar "flatMap") (EVar "partnerNumber")) (EVar "ls")))
(DTypeSig false "partnerNumber" (TyFun (TyCon "Numbered") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "partnerNumber" ((PCon "Numbered" PWild (PVar "i") (PCon "True"))) (EListLit (EVar "i")))
(DFunDef false "partnerNumber" (PWild) (EListLit))
(DTypeSig false "mergeScript" (TyFun (TyApp (TyCon "List") (TyCon "Numbered")) (TyFun (TyApp (TyCon "List") (TyCon "Numbered")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyCon "String"))) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyCon "String"))))))))
(DFunDef false "mergeScript" ((PCons (PCon "Numbered" (PVar "l") PWild (PCon "False")) (PVar "ls")) (PVar "rs") (PVar "script") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "mergeScript") (EVar "ls")) (EVar "rs")) (EVar "script")) (EBinOp "::" (EApp (EVar "Delete") (EVar "l")) (EVar "acc"))))
(DFunDef false "mergeScript" ((PVar "ls") (PCons (PCon "Numbered" (PVar "r") PWild (PCon "False")) (PVar "rs")) (PVar "script") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "mergeScript") (EVar "ls")) (EVar "rs")) (EVar "script")) (EBinOp "::" (EApp (EVar "Insert") (EVar "r")) (EVar "acc"))))
(DFunDef false "mergeScript" ((PCons (PCon "Numbered" (PVar "l") PWild PWild) (PVar "ls")) (PCons (PCon "Numbered" PWild PWild PWild) (PVar "rs")) (PCons (PCon "Keep" PWild) (PVar "script")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "mergeScript") (EVar "ls")) (EVar "rs")) (EVar "script")) (EBinOp "::" (EApp (EVar "Keep") (EVar "l")) (EVar "acc"))))
(DFunDef false "mergeScript" ((PCons (PCon "Numbered" (PVar "l") PWild PWild) (PVar "ls")) (PVar "rs") (PCons (PCon "Delete" PWild) (PVar "script")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "mergeScript") (EVar "ls")) (EVar "rs")) (EVar "script")) (EBinOp "::" (EApp (EVar "Delete") (EVar "l")) (EVar "acc"))))
(DFunDef false "mergeScript" ((PVar "ls") (PCons (PCon "Numbered" (PVar "r") PWild PWild) (PVar "rs")) (PCons (PCon "Insert" PWild) (PVar "script")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "mergeScript") (EVar "ls")) (EVar "rs")) (EVar "script")) (EBinOp "::" (EApp (EVar "Insert") (EVar "r")) (EVar "acc"))))
(DFunDef false "mergeScript" ((PVar "ls") (PVar "rs") PWild (PVar "acc")) (EBinOp "++" (EBinOp "++" (EApp (EVar "reverse") (EVar "acc")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EVar "Delete") (EApp (EVar "lineOf") (EVar "n"))))) (EVar "ls"))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EVar "Insert") (EApp (EVar "lineOf") (EVar "n"))))) (EVar "rs"))))
(DTypeSig false "lineOf" (TyFun (TyCon "Numbered") (TyCon "String")))
(DFunDef false "lineOf" ((PCon "Numbered" (PVar "l") PWild PWild)) (EVar "l"))
(DData Private "Entry" () ((variant "Entry" (ConPos (TyApp (TyCon "Edit") (TyCon "String")) (TyCon "Int") (TyCon "Int")))) ())
(DTypeSig false "splitLines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "splitLines" ((PVar "text")) (EApp (EApp (EVar "terminate") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "text"))) (EListLit)))
(DTypeSig false "terminate" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "terminate" ((PList) (PVar "acc")) (EApp (EVar "reverse") (EVar "acc")))
(DFunDef false "terminate" ((PList (PVar "lastPiece")) (PVar "acc")) (EApp (EVar "reverse") (EIf (EBinOp "==" (EVar "lastPiece") (ELit (LString ""))) (EVar "acc") (EBinOp "::" (EVar "lastPiece") (EVar "acc")))))
(DFunDef false "terminate" ((PCons (PVar "piece") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "terminate") (EVar "rest")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "piece"))) (ELit (LString "\n"))) (EVar "acc"))))
(DTypeSig false "annotate" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyApp (TyCon "List") (TyCon "Entry")))))))
(DFunDef false "annotate" ((PList) PWild PWild (PVar "acc")) (EApp (EVar "reverse") (EVar "acc")))
(DFunDef false "annotate" ((PCons (PAs "e" (PCon "Keep" PWild)) (PVar "rest")) (PVar "i") (PVar "j") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "annotate") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EApp (EVar "Entry") (EVar "e")) (EVar "i")) (EVar "j")) (EVar "acc"))))
(DFunDef false "annotate" ((PCons (PAs "e" (PCon "Delete" PWild)) (PVar "rest")) (PVar "i") (PVar "j") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "annotate") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "j")) (EBinOp "::" (EApp (EApp (EApp (EVar "Entry") (EVar "e")) (EVar "i")) (EVar "j")) (EVar "acc"))))
(DFunDef false "annotate" ((PCons (PAs "e" (PCon "Insert" PWild)) (PVar "rest")) (PVar "i") (PVar "j") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "annotate") (EVar "rest")) (EVar "i")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EApp (EVar "Entry") (EVar "e")) (EVar "i")) (EVar "j")) (EVar "acc"))))
(DTypeSig false "isKeep" (TyFun (TyCon "Entry") (TyCon "Bool")))
(DFunDef false "isKeep" ((PCon "Entry" (PCon "Keep" PWild) PWild PWild)) (EVar "True"))
(DFunDef false "isKeep" (PWild) (EVar "False"))
(DTypeSig false "runs" (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry")))))
(DFunDef false "runs" () (EApp (EVar "groupBy") (ELam ((PVar "e1") (PVar "e2")) (EBinOp "==" (EApp (EVar "isKeep") (EVar "e1")) (EApp (EVar "isKeep") (EVar "e2"))))))
(DTypeSig false "hunks" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry"))))))
(DFunDef false "hunks" ((PVar "ctx") (PVar "rs")) (EApp (EApp (EApp (EApp (EApp (EVar "hunksGo") (EVar "ctx")) (EVar "rs")) (EListLit)) (EListLit)) (EListLit)))
(DTypeSig false "hunksGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry"))) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry")))))))))
(DFunDef false "hunksGo" ((PVar "ctx") (PVar "xs0") (PVar "prev") (PVar "cur0") (PVar "acc")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "cur")) (EApp (EVar "reverse") (EApp (EApp (EVar "closeHunk") (EVar "cur")) (EVar "acc")))) (clause ((PCons (PAs "run" (PCons (PVar "entry") PWild)) (PVar "rest")) (PVar "cur")) (EIf (EApp (EVar "isKeep") (EVar "entry")) (EApp (EApp (EApp (EApp (EApp (EVar "keepRun") (EVar "ctx")) (EVar "run")) (EVar "rest")) (EVar "cur")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons (PVar "run") (PVar "rest")) (PVar "cur")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "++" (EApp (EVar "reverse") (EVar "run")) (EApp (EApp (EApp (EVar "opened") (EVar "ctx")) (EVar "prev")) (EVar "cur"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "cur0"))))
(DTypeSig false "opened" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyApp (TyCon "List") (TyCon "Entry"))))))
(DFunDef false "opened" ((PVar "ctx") (PVar "prev") (PList)) (EApp (EApp (EVar "take") (EVar "ctx")) (EApp (EVar "reverse") (EVar "prev"))))
(DFunDef false "opened" (PWild PWild (PVar "cur")) (EVar "cur"))
(DTypeSig false "keepRun" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry"))) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry")))))))))
(DFunDef false "keepRun" ((PVar "ctx") (PVar "run") (PVar "rest") (PList) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "hunksGo") (EVar "ctx")) (EVar "rest")) (EVar "run")) (EListLit)) (EVar "acc")))
(DFunDef false "keepRun" ((PVar "ctx") (PVar "run") (PList) (PVar "cur") (PVar "acc")) (EApp (EVar "reverse") (EApp (EApp (EVar "closeHunk") (EBinOp "++" (EApp (EVar "reverse") (EApp (EApp (EVar "take") (EVar "ctx")) (EVar "run"))) (EVar "cur"))) (EVar "acc"))))
(DFunDef false "keepRun" ((PVar "ctx") (PVar "run") (PVar "rest") (PVar "cur") (PVar "acc")) (EIf (EBinOp "<=" (EApp (EVar "length") (EVar "run")) (EBinOp "*" (ELit (LInt 2)) (EVar "ctx"))) (EApp (EApp (EApp (EApp (EApp (EVar "hunksGo") (EVar "ctx")) (EVar "rest")) (EVar "run")) (EBinOp "++" (EApp (EVar "reverse") (EVar "run")) (EVar "cur"))) (EVar "acc")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "hunksGo") (EVar "ctx")) (EVar "rest")) (EVar "run")) (EListLit)) (EApp (EApp (EVar "closeHunk") (EBinOp "++" (EApp (EVar "reverse") (EApp (EApp (EVar "take") (EVar "ctx")) (EVar "run"))) (EVar "cur"))) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "closeHunk" (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry"))))))
(DFunDef false "closeHunk" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "closeHunk" ((PVar "cur") (PVar "acc")) (EBinOp "::" (EApp (EVar "reverse") (EVar "cur")) (EVar "acc")))
(DTypeSig false "renderHunk" (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyCon "String")))
(DFunDef false "renderHunk" ((PList)) (ELit (LString "")))
(DFunDef false "renderHunk" ((PAs "es" (PCons (PCon "Entry" PWild (PVar "i") (PVar "j")) PWild))) (EBlock (DoLet false false (PVar "nA") (EApp (EApp (EVar "count") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EVar "isInsert") (EVar "e"))))) (EVar "es"))) (DoLet false false (PVar "nB") (EApp (EApp (EVar "count") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EVar "isDelete") (EVar "e"))))) (EVar "es"))) (DoLet false false (PVar "header") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@@ -")) (EApp (EVar "$core.display") (EApp (EApp (EVar "range") (EVar "i")) (EVar "nA")))) (ELit (LString " +"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "range") (EVar "j")) (EVar "nB")))) (ELit (LString " @@\n")))) (DoExpr (EApp (EVar "concat") (EBinOp "::" (EVar "header") (EApp (EApp (EVar "map") (EVar "renderEntry")) (EVar "es")))))))
(DTypeSig false "range" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "range" ((PVar "before") (PVar "count")) (EIf (EBinOp "==" (EVar "count") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString ",0"))) (EIf (EBinOp "==" (EVar "count") (ELit (LInt 1))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "before") (ELit (LInt 1))))) (ELit (LString ""))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "before") (ELit (LInt 1))))) (ELit (LString ","))) (EApp (EVar "$core.display") (EVar "count"))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "isInsert" (TyFun (TyCon "Entry") (TyCon "Bool")))
(DFunDef false "isInsert" ((PCon "Entry" (PCon "Insert" PWild) PWild PWild)) (EVar "True"))
(DFunDef false "isInsert" (PWild) (EVar "False"))
(DTypeSig false "isDelete" (TyFun (TyCon "Entry") (TyCon "Bool")))
(DFunDef false "isDelete" ((PCon "Entry" (PCon "Delete" PWild) PWild PWild)) (EVar "True"))
(DFunDef false "isDelete" (PWild) (EVar "False"))
(DTypeSig false "renderEntry" (TyFun (TyCon "Entry") (TyCon "String")))
(DFunDef false "renderEntry" ((PCon "Entry" (PVar "e") PWild PWild)) (EMatch (EVar "e") (arm (PCon "Keep" (PVar "l")) () (EApp (EApp (EVar "renderLine") (ELit (LString " "))) (EVar "l"))) (arm (PCon "Delete" (PVar "l")) () (EApp (EApp (EVar "renderLine") (ELit (LString "-"))) (EVar "l"))) (arm (PCon "Insert" (PVar "l")) () (EApp (EApp (EVar "renderLine") (ELit (LString "+"))) (EVar "l")))))
(DTypeSig false "renderLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "renderLine" ((PVar "sign") (PVar "l")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "\n"))) (EVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sign"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sign"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\n\\ No newline at end of file\n")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Eq" false) (mem "Debug" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "take" false) (mem "groupBy" false))))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "concat" false) (mem "endsWith" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "fromList" false) (mem "get" false) (mem "getOr" false) (mem "insert" false) (mem "size" false))))
(DData Public "Edit" ("a") ((variant "Keep" (ConPos (TyVar "a"))) (variant "Insert" (ConPos (TyVar "a"))) (variant "Delete" (ConPos (TyVar "a")))) ())
(DImpl true "Eq" ((TyApp (TyCon "Edit") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Keep" (PVar "$der$a0")) (PCon "Keep" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Insert" (PVar "$der$a0")) (PCon "Insert" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Delete" (PVar "$der$a0")) (PCon "Delete" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyApp (TyCon "Edit") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Keep" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Keep ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Insert" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Insert ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Delete" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Delete ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "editScript" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a")))))))
(DFunDef false "editScript" ((PVar "a") (PVar "b")) (EApp (EVar "deletesFirst") (EApp (EApp (EDictApp "shortest") (EVar "a")) (EVar "b"))))
(DTypeSig false "searchBound" (TyCon "Int"))
(DFunDef false "searchBound" () (ELit (LInt 1000)))
(DTypeSig false "shortest" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a")))))))
(DFunDef false "shortest" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EDictApp "shortestWithin") (EVar "searchBound")) (EVar "a")) (EVar "b")))
(DTypeSig false "shortestWithin" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))))))))
(DFunDef false "shortestWithin" ((PVar "bound") (PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "xs") (EApp (EVar "arrayFromList") (EVar "a"))) (DoLet false false (PVar "ys") (EApp (EVar "arrayFromList") (EVar "b"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "xs"))) (DoLet false false (PVar "m") (EApp (EVar "arrayLength") (EVar "ys"))) (DoLet false false (PVar "pre") (EApp (EApp (EApp (EDictApp "commonPrefix") (EVar "xs")) (EVar "ys")) (EApp (EApp (EMethodRef "min") (EVar "n")) (EVar "m")))) (DoLet false false (PVar "suf") (EApp (EApp (EApp (EApp (EApp (EDictApp "commonSuffix") (EVar "xs")) (EVar "ys")) (EVar "n")) (EVar "m")) (EBinOp "-" (EApp (EApp (EMethodRef "min") (EVar "n")) (EVar "m")) (EVar "pre")))) (DoLet false false (PVar "middle") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Frame") (EVar "xs")) (EVar "ys")) (EVar "pre")) (EVar "pre")) (EBinOp "-" (EBinOp "-" (EVar "n") (EVar "pre")) (EVar "suf"))) (EBinOp "-" (EBinOp "-" (EVar "m") (EVar "pre")) (EVar "suf")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "editsBetween") (EVar "Keep")) (EVar "xs")) (ELit (LInt 0))) (EVar "pre")) (EApp (EApp (EApp (EDictApp "solve") (EVar "bound")) (EVar "middle")) (EApp (EApp (EApp (EApp (EApp (EVar "editsBetween") (EVar "Keep")) (EVar "xs")) (EBinOp "-" (EVar "n") (EVar "suf"))) (EVar "n")) (EListLit)))))))
(DTypeSig false "commonPrefix" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "commonPrefix" ((PVar "xs") (PVar "ys") (PVar "limit")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "limit")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "xs")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "ys")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "commonSuffix" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))))
(DFunDef false "commonSuffix" ((PVar "xs") (PVar "ys") (PVar "n") (PVar "m") (PVar "limit")) (ELetGroup ((lgb "go" (clause ((PVar "j")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "j") (EVar "limit")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "j"))) (EVar "xs")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "-" (EVar "m") (ELit (LInt 1))) (EVar "j"))) (EVar "ys")))) (EApp (EVar "go") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "j") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DData Private "Frame" ("a") ((variant "Frame" (ConPos (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))) ())
(DTypeSig false "solve" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))))))))
(DFunDef false "solve" ((PVar "bound") (PAs "fr" (PCon "Frame" (PVar "xs") (PVar "ys") (PVar "xlo") (PVar "ylo") (PVar "n") (PVar "m"))) (PVar "acc")) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EVar "editsBetween") (EVar "Insert")) (EVar "ys")) (EVar "ylo")) (EBinOp "+" (EVar "ylo") (EVar "m"))) (EVar "acc")) (EIf (EBinOp "==" (EVar "m") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EVar "editsBetween") (EVar "Delete")) (EVar "xs")) (EVar "xlo")) (EBinOp "+" (EVar "xlo") (EVar "n"))) (EVar "acc")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EDictApp "forward") (EVar "fr")) (EVar "bound")) (arm (PCon "Some" (PTuple (PVar "d") (PVar "snaps"))) () (EApp (EApp (EApp (EApp (EVar "backtrack") (EVar "fr")) (EVar "d")) (EVar "snaps")) (EVar "acc"))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "x0") (PVar "y0") (PVar "x1") (PVar "y1")) (EApp (EDictApp "middleSnake") (EVar "fr"))) (DoLet false false (PVar "right") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Frame") (EVar "xs")) (EVar "ys")) (EBinOp "+" (EVar "xlo") (EVar "x1"))) (EBinOp "+" (EVar "ylo") (EVar "y1"))) (EBinOp "-" (EVar "n") (EVar "x1"))) (EBinOp "-" (EVar "m") (EVar "y1")))) (DoLet false false (PVar "left") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Frame") (EVar "xs")) (EVar "ys")) (EVar "xlo")) (EVar "ylo")) (EVar "x0")) (EVar "y0"))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EDictApp "solve") (EVar "bound")) (EVar "right")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EDictApp "solve") (EVar "bound")) (EVar "left")) (EApp (EApp (EApp (EApp (EApp (EVar "editsBetween") (EVar "Keep")) (EVar "xs")) (EBinOp "+" (EVar "xlo") (EVar "x0"))) (EBinOp "+" (EVar "xlo") (EVar "x1"))) (EVar "after"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "deletesFirst" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a")))))
(DFunDef false "deletesFirst" ((PVar "script")) (EApp (EApp (EApp (EApp (EVar "deletesFirstGo") (EVar "script")) (EListLit)) (EListLit)) (EListLit)))
(DTypeSig false "deletesFirstGo" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))))))))
(DFunDef false "deletesFirstGo" ((PList) (PVar "dels") (PVar "ins") (PVar "acc")) (EApp (EVar "reverse") (EBinOp "++" (EBinOp "++" (EVar "ins") (EVar "dels")) (EVar "acc"))))
(DFunDef false "deletesFirstGo" ((PCons (PCon "Delete" (PVar "x")) (PVar "rest")) (PVar "dels") (PVar "ins") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "deletesFirstGo") (EVar "rest")) (EBinOp "::" (EApp (EVar "Delete") (EVar "x")) (EVar "dels"))) (EVar "ins")) (EVar "acc")))
(DFunDef false "deletesFirstGo" ((PCons (PCon "Insert" (PVar "x")) (PVar "rest")) (PVar "dels") (PVar "ins") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "deletesFirstGo") (EVar "rest")) (EVar "dels")) (EBinOp "::" (EApp (EVar "Insert") (EVar "x")) (EVar "ins"))) (EVar "acc")))
(DFunDef false "deletesFirstGo" ((PCons (PCon "Keep" (PVar "x")) (PVar "rest")) (PVar "dels") (PVar "ins") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "deletesFirstGo") (EVar "rest")) (EListLit)) (EListLit)) (EBinOp "::" (EApp (EVar "Keep") (EVar "x")) (EBinOp "++" (EBinOp "++" (EVar "ins") (EVar "dels")) (EVar "acc")))))
(DTypeSig false "forward" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyCon "Array") (TyCon "Int")))))))))
(DFunDef false "forward" ((PAs "fr" (PCon "Frame" PWild PWild PWild PWild (PVar "n") (PVar "m"))) (PVar "bound")) (EBlock (DoLet false false (PVar "limit") (EApp (EApp (EMethodRef "min") (EVar "bound")) (EBinOp "+" (EVar "n") (EVar "m")))) (DoLet false false (PVar "off") (EBinOp "+" (EVar "limit") (ELit (LInt 1)))) (DoLet false false (PVar "v") (EApp (EApp (EVar "arrayMake") (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "limit")) (ELit (LInt 3)))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EDictApp "search") (EVar "fr")) (EVar "off")) (EVar "v")) (EVar "limit")) (ELit (LInt 0))) (EListLit)))))
(DTypeSig false "search" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Array") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyCon "Array") (TyCon "Int")))))))))))))
(DFunDef false "search" ((PVar "fr") (PVar "off") (PVar "v") (PVar "limit") (PVar "d0") (PVar "snaps0")) (ELetGroup ((lgb "go" (clause ((PVar "d") (PVar "snaps")) (EIf (EBinOp ">" (EVar "d") (EVar "limit")) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "saved") (EApp (EApp (EVar "arrayMakeWith") (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "d")) (ELit (LInt 3)))) (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "-" (EBinOp "-" (EVar "off") (EVar "d")) (ELit (LInt 1))) (EVar "i"))) (EVar "v"))))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EApp (EDictApp "sweep") (EVar "fr")) (EVar "off")) (EVar "v")) (EVar "d")) (EBinOp "-" (ELit (LInt 0)) (EVar "d"))) (EApp (EVar "Some") (ETuple (EVar "d") (EBinOp "::" (EVar "saved") (EVar "snaps")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EBinOp "::" (EVar "saved") (EVar "snaps")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "d0")) (EVar "snaps0"))))
(DTypeSig false "sweep" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))))
(DFunDef false "sweep" ((PAs "fr" (PCon "Frame" PWild PWild PWild PWild (PVar "n") (PVar "m"))) (PVar "off") (PVar "v") (PVar "d") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EIf (EBinOp ">" (EVar "k") (EVar "d")) (EVar "False") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "up") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "+" (EVar "off") (EVar "k")) (ELit (LInt 1)))) (EVar "v"))) (DoLet false false (PVar "left") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "+" (EVar "off") (EVar "k")) (ELit (LInt 1)))) (EVar "v"))) (DoLet false false (PVar "x0") (EIf (EApp (EApp (EApp (EApp (EVar "comesFromAbove") (EVar "d")) (EVar "k")) (EVar "left")) (EVar "up")) (EVar "up") (EBinOp "+" (EVar "left") (ELit (LInt 1))))) (DoLet false false (PVar "x") (EApp (EApp (EApp (EDictApp "snake") (EVar "fr")) (EVar "x0")) (EBinOp "-" (EVar "x0") (EVar "k")))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "off") (EVar "k"))) (EVar "x")) (EVar "v"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "x") (EVar "n")) (EBinOp ">=" (EBinOp "-" (EVar "x") (EVar "k")) (EVar "m"))) (EVar "True") (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 2))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "k0"))))
(DTypeSig false "comesFromAbove" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "comesFromAbove" ((PVar "d") (PVar "k") (PVar "left") (PVar "up")) (EBinOp "||" (EBinOp "==" (EVar "k") (EBinOp "-" (ELit (LInt 0)) (EVar "d"))) (EBinOp "&&" (EBinOp "/=" (EVar "k") (EVar "d")) (EBinOp "<" (EVar "left") (EVar "up")))))
(DTypeSig false "snake" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "snake" ((PCon "Frame" (PVar "xs") (PVar "ys") (PVar "xlo") (PVar "ylo") (PVar "n") (PVar "m")) (PVar "x0") (PVar "y0")) (ELetGroup ((lgb "go" (clause ((PVar "x") (PVar "y")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "x") (EVar "n")) (EBinOp "<" (EVar "y") (EVar "m"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "xlo") (EVar "x"))) (EVar "xs")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "ylo") (EVar "y"))) (EVar "ys")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "x") (ELit (LInt 1)))) (EBinOp "+" (EVar "y") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "x") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "x0")) (EVar "y0"))))
(DTypeSig false "backtrack" (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Array") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))))))))
(DFunDef false "backtrack" ((PCon "Frame" (PVar "xs") (PVar "ys") (PVar "xlo") (PVar "ylo") (PVar "n") (PVar "m")) (PVar "d0") (PVar "hist0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "x") (PVar "y") (PVar "d") (PCons (PVar "saved") (PVar "rest")) (PVar "acc")) (EIf (EBinOp ">" (EVar "d") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "k") (EBinOp "-" (EVar "x") (EVar "y"))) (DoLet false false (PVar "up") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "+" (EVar "k") (EVar "d")) (ELit (LInt 2)))) (EVar "saved"))) (DoLet false false (PVar "left") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "k") (EVar "d"))) (EVar "saved"))) (DoLet false false (PVar "fromAbove") (EApp (EApp (EApp (EApp (EVar "comesFromAbove") (EVar "d")) (EVar "k")) (EVar "left")) (EVar "up"))) (DoLet false false (PVar "prevX") (EIf (EVar "fromAbove") (EVar "up") (EVar "left"))) (DoLet false false (PVar "prevY") (EBinOp "-" (EVar "prevX") (EIf (EVar "fromAbove") (EBinOp "+" (EVar "k") (ELit (LInt 1))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (DoLet false false (PVar "midX") (EIf (EVar "fromAbove") (EVar "prevX") (EBinOp "+" (EVar "prevX") (ELit (LInt 1))))) (DoLet false false (PVar "edit") (EIf (EVar "fromAbove") (EApp (EVar "Insert") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "ylo") (EVar "prevY"))) (EVar "ys"))) (EApp (EVar "Delete") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "xlo") (EVar "prevX"))) (EVar "xs"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "prevX")) (EVar "prevY")) (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "edit") (EApp (EApp (EApp (EApp (EApp (EVar "editsBetween") (EVar "Keep")) (EVar "xs")) (EBinOp "+" (EVar "xlo") (EVar "midX"))) (EBinOp "+" (EVar "xlo") (EVar "x"))) (EVar "acc")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "x") PWild PWild PWild (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "editsBetween") (EVar "Keep")) (EVar "xs")) (EVar "xlo")) (EBinOp "+" (EVar "xlo") (EVar "x"))) (EVar "acc"))))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "n")) (EVar "m")) (EVar "d0")) (EVar "hist0")) (EVar "acc0"))))
(DTypeSig false "editsBetween" (TyFun (TyFun (TyVar "a") (TyApp (TyCon "Edit") (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a")))))))))
(DFunDef false "editsBetween" ((PVar "edit") (PVar "xs") (PVar "lo") (PVar "hi0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "hi") (PVar "acc")) (EIf (EBinOp "<=" (EVar "hi") (EVar "lo")) (EVar "acc") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "edit") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EVar "xs"))) (EVar "acc"))))))) (EApp (EApp (EVar "go") (EVar "hi0")) (EVar "acc0"))))
(DTypeSig false "middleSnake" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "middleSnake" ((PAs "fr" (PCon "Frame" PWild PWild PWild PWild (PVar "n") (PVar "m")))) (EBlock (DoLet false false (PVar "half") (EBinOp "/" (EBinOp "+" (EBinOp "+" (EVar "n") (EVar "m")) (ELit (LInt 1))) (ELit (LInt 2)))) (DoLet false false (PVar "off") (EBinOp "+" (EVar "half") (ELit (LInt 1)))) (DoLet false false (PVar "vf") (EApp (EApp (EVar "arrayMake") (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "half")) (ELit (LInt 3)))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))) (DoLet false false (PVar "vr") (EApp (EApp (EVar "arrayMake") (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "half")) (ELit (LInt 3)))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "off") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "vf"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "off") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "vr"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EDictApp "meet") (EVar "fr")) (EVar "vf")) (EVar "vr")) (EVar "off")) (EBinOp "-" (EVar "n") (EVar "m"))) (ELit (LInt 0))))))
(DTypeSig false "meet" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))))))
(DFunDef false "meet" ((PVar "fr") (PVar "vf") (PVar "vr") (PVar "off") (PVar "delta") (PVar "d0")) (ELetGroup ((lgb "go" (clause ((PVar "d")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EDictApp "forwardStep") (EVar "fr")) (EVar "vf")) (EVar "vr")) (EVar "off")) (EVar "delta")) (EVar "d")) (EBinOp "-" (ELit (LInt 0)) (EVar "d"))) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EDictApp "reverseStep") (EVar "fr")) (EVar "vf")) (EVar "vr")) (EVar "off")) (EVar "delta")) (EVar "d")) (EBinOp "-" (ELit (LInt 0)) (EVar "d"))) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EApp (EVar "go") (EBinOp "+" (EVar "d") (ELit (LInt 1))))))))))) (EApp (EVar "go") (EVar "d0"))))
(DTypeSig false "enterX" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "Int")))))))
(DFunDef false "enterX" ((PVar "n") (PVar "m") (PVar "k") (PVar "off") (PVar "v")) (EBlock (DoLet false false (PVar "up") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "+" (EVar "off") (EVar "k")) (ELit (LInt 1)))) (EVar "v"))) (DoLet false false (PVar "left") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "+" (EVar "off") (EVar "k")) (ELit (LInt 1)))) (EVar "v"))) (DoLet false false (PVar "upOk") (EBinOp "&&" (EBinOp ">=" (EVar "up") (ELit (LInt 0))) (EBinOp "<" (EBinOp "-" (EVar "up") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "m")))) (DoLet false false (PVar "leftOk") (EBinOp "&&" (EBinOp ">=" (EVar "left") (ELit (LInt 0))) (EBinOp "<" (EVar "left") (EVar "n")))) (DoExpr (EIf (EBinOp "&&" (EVar "upOk") (EBinOp "||" (EApp (EVar "not") (EVar "leftOk")) (EBinOp "<" (EVar "left") (EVar "up")))) (EVar "up") (EIf (EVar "leftOk") (EBinOp "+" (EVar "left") (ELit (LInt 1))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))))))
(DTypeSig false "reaches" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "reaches" ((PVar "n") (PVar "x") (PVar "other")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "x") (ELit (LInt 0))) (EBinOp ">=" (EVar "other") (ELit (LInt 0)))) (EBinOp ">=" (EBinOp "+" (EVar "x") (EVar "other")) (EVar "n"))))
(DTypeSig false "forwardStep" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))))))))
(DFunDef false "forwardStep" ((PAs "fr" (PCon "Frame" PWild PWild PWild PWild (PVar "n") (PVar "m"))) (PVar "vf") (PVar "vr") (PVar "off") (PVar "delta") (PVar "d") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EIf (EBinOp ">" (EVar "k") (EVar "d")) (EVar "None") (EIf (EBinOp "||" (EBinOp "<" (EVar "k") (EBinOp "-" (ELit (LInt 0)) (EVar "m"))) (EBinOp ">" (EVar "k") (EVar "n"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "off") (EVar "k"))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EVar "vf"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 2)))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "x0") (EApp (EApp (EApp (EApp (EApp (EVar "enterX") (EVar "n")) (EVar "m")) (EVar "k")) (EVar "off")) (EVar "vf"))) (DoLet false false (PVar "x") (EIf (EBinOp "<" (EVar "x0") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EApp (EApp (EApp (EDictApp "snake") (EVar "fr")) (EVar "x0")) (EBinOp "-" (EVar "x0") (EVar "k"))))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "off") (EVar "k"))) (EVar "x")) (EVar "vf"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isOdd") (EVar "delta")) (EBinOp "<" (EApp (EMethodRef "abs") (EBinOp "-" (EVar "delta") (EVar "k"))) (EVar "d"))) (EApp (EApp (EApp (EVar "reaches") (EVar "n")) (EVar "x")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "+" (EVar "off") (EVar "delta")) (EVar "k"))) (EVar "vr")))) (EApp (EVar "Some") (ETuple (EVar "x0") (EBinOp "-" (EVar "x0") (EVar "k")) (EVar "x") (EBinOp "-" (EVar "x") (EVar "k")))) (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 2))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "k0"))))
(DTypeSig false "reverseStep" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))))))))
(DFunDef false "reverseStep" ((PAs "fr" (PCon "Frame" PWild PWild PWild PWild (PVar "n") (PVar "m"))) (PVar "vf") (PVar "vr") (PVar "off") (PVar "delta") (PVar "d") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EIf (EBinOp ">" (EVar "k") (EVar "d")) (EVar "None") (EIf (EBinOp "||" (EBinOp "<" (EVar "k") (EBinOp "-" (ELit (LInt 0)) (EVar "m"))) (EBinOp ">" (EVar "k") (EVar "n"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "off") (EVar "k"))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EVar "vr"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 2)))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "x0") (EApp (EApp (EApp (EApp (EApp (EVar "enterX") (EVar "n")) (EVar "m")) (EVar "k")) (EVar "off")) (EVar "vr"))) (DoLet false false (PVar "x") (EIf (EBinOp "<" (EVar "x0") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EApp (EApp (EApp (EDictApp "snakeBack") (EVar "fr")) (EVar "x0")) (EBinOp "-" (EVar "x0") (EVar "k"))))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "+" (EVar "off") (EVar "k"))) (EVar "x")) (EVar "vr"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEven") (EVar "delta")) (EBinOp "<=" (EApp (EMethodRef "abs") (EBinOp "-" (EVar "delta") (EVar "k"))) (EVar "d"))) (EApp (EApp (EApp (EVar "reaches") (EVar "n")) (EVar "x")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "+" (EVar "off") (EVar "delta")) (EVar "k"))) (EVar "vf")))) (EApp (EVar "Some") (ETuple (EBinOp "-" (EVar "n") (EVar "x")) (EBinOp "-" (EVar "m") (EBinOp "-" (EVar "x") (EVar "k"))) (EBinOp "-" (EVar "n") (EVar "x0")) (EBinOp "-" (EVar "m") (EBinOp "-" (EVar "x0") (EVar "k"))))) (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 2))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "k0"))))
(DTypeSig false "snakeBack" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Frame") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "snakeBack" ((PCon "Frame" (PVar "xs") (PVar "ys") (PVar "xlo") (PVar "ylo") (PVar "n") (PVar "m")) (PVar "x0") (PVar "y0")) (ELetGroup ((lgb "go" (clause ((PVar "x") (PVar "y")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "x") (EVar "n")) (EBinOp "<" (EVar "y") (EVar "m"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "-" (EBinOp "+" (EVar "xlo") (EVar "n")) (ELit (LInt 1))) (EVar "x"))) (EVar "xs")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "-" (EBinOp "+" (EVar "ylo") (EVar "m")) (ELit (LInt 1))) (EVar "y"))) (EVar "ys")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "x") (ELit (LInt 1)))) (EBinOp "+" (EVar "y") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "x") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "x0")) (EVar "y0"))))
(DTypeSig true "unified" (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))))
(DFunDef false "unified" ((PVar "ctx") (PTuple (PVar "labelA") (PVar "a")) (PTuple (PVar "labelB") (PVar "b"))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit (LString "")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "script") (EApp (EApp (EVar "lineScript") (EApp (EVar "splitLines") (EVar "a"))) (EApp (EVar "splitLines") (EVar "b")))) (DoLet false false (PVar "hs") (EApp (EApp (EVar "hunks") (EIf (EBinOp "<" (EVar "ctx") (ELit (LInt 0))) (ELit (LInt 0)) (EVar "ctx"))) (EApp (EVar "runs") (EApp (EApp (EApp (EApp (EVar "annotate") (EVar "script")) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit))))) (DoExpr (EApp (EVar "concat") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "--- ")) (EApp (EVar "$core.display") (EVar "labelA"))) (ELit (LString "\n+++ "))) (EApp (EVar "$core.display") (EVar "labelB"))) (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EVar "renderHunk")) (EVar "hs")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Private "Numbered" () ((variant "Numbered" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Bool")))) ())
(DTypeSig false "lineScript" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyCon "String"))))))
(DFunDef false "lineScript" ((PVar "ls") (PVar "rs")) (EBlock (DoLet false false (PVar "numbers") (EApp (EApp (EVar "numbering") (EBinOp "++" (EVar "ls") (EVar "rs"))) (EApp (EVar "fromList") (EListLit)))) (DoLet false false (PTuple (PVar "pre") (PVar "l1") (PVar "r1")) (EApp (EApp (EApp (EVar "sharedLead") (EApp (EApp (EVar "numbered") (EVar "ls")) (EVar "numbers"))) (EApp (EApp (EVar "numbered") (EVar "rs")) (EVar "numbers"))) (EListLit))) (DoLet false false (PTuple (PVar "suf") (PVar "l2") (PVar "r2")) (EApp (EApp (EApp (EVar "sharedLead") (EApp (EVar "reverse") (EVar "l1"))) (EApp (EVar "reverse") (EVar "r1"))) (EListLit))) (DoLet false false (PVar "middleL") (EApp (EVar "reverse") (EVar "l2"))) (DoLet false false (PVar "middleR") (EApp (EVar "reverse") (EVar "r2"))) (DoLet false false (PVar "idsL") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "middleL"))) (DoLet false false (PVar "idsR") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "middleR"))) (DoLet false false (PVar "inL") (EApp (EApp (EVar "presence") (EApp (EVar "size") (EVar "numbers"))) (EVar "idsL"))) (DoLet false false (PVar "inR") (EApp (EApp (EVar "presence") (EApp (EVar "size") (EVar "numbers"))) (EVar "idsR"))) (DoLet false false (PVar "left") (EApp (EApp (EApp (EApp (EVar "tagged") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "middleL"))) (EVar "idsL")) (EVar "inR")) (EListLit))) (DoLet false false (PVar "right") (EApp (EApp (EApp (EApp (EVar "tagged") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "middleR"))) (EVar "idsR")) (EVar "inL")) (EListLit))) (DoLet false false (PVar "script") (EApp (EApp (EDictApp "editScript") (EApp (EVar "partnered") (EVar "left"))) (EApp (EVar "partnered") (EVar "right")))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "keepOf")) (EApp (EVar "reverse") (EVar "pre"))) (EApp (EVar "deletesFirst") (EApp (EApp (EApp (EApp (EVar "mergeScript") (EVar "left")) (EVar "right")) (EVar "script")) (EListLit)))) (EApp (EApp (EMethodRef "map") (EVar "keepOf")) (EVar "suf"))))))
(DTypeSig false "numbered" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "numbered" ((PVar "lines") (PVar "numbers")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "line")) (ETuple (EVar "line") (EApp (EApp (EVar "numberOf") (EVar "line")) (EVar "numbers"))))) (EVar "lines")))
(DTypeSig false "keepOf" (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "Edit") (TyCon "String"))))
(DFunDef false "keepOf" ((PTuple (PVar "line") PWild)) (EApp (EVar "Keep") (EVar "line")))
(DTypeSig false "sharedLead" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))))
(DFunDef false "sharedLead" ((PCons (PAs "x" (PTuple PWild (PVar "i"))) (PVar "xs")) (PCons (PTuple PWild (PVar "j")) (PVar "ys")) (PVar "acc")) (EIf (EBinOp "==" (EVar "i") (EVar "j")) (EApp (EApp (EApp (EVar "sharedLead") (EVar "xs")) (EVar "ys")) (EBinOp "::" (EVar "x") (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "sharedLead" ((PVar "xs") (PVar "ys") (PVar "acc")) (ETuple (EVar "acc") (EVar "xs") (EVar "ys")))
(DTypeSig false "tagged" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Numbered")) (TyApp (TyCon "List") (TyCon "Numbered")))))))
(DFunDef false "tagged" ((PCons (PVar "line") (PVar "lines")) (PCons (PVar "i") (PVar "ids")) (PVar "other") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "tagged") (EVar "lines")) (EVar "ids")) (EVar "other")) (EBinOp "::" (EApp (EApp (EApp (EVar "Numbered") (EVar "line")) (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "other"))) (EVar "acc"))))
(DFunDef false "tagged" (PWild PWild PWild (PVar "acc")) (EApp (EVar "reverse") (EVar "acc")))
(DTypeSig false "numbering" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "numbering" ((PList) (PVar "seen")) (EVar "seen"))
(DFunDef false "numbering" ((PCons (PVar "line") (PVar "rest")) (PVar "seen")) (EMatch (EApp (EApp (EVar "get") (EVar "line")) (EVar "seen")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "numbering") (EVar "rest")) (EVar "seen"))) (arm (PCon "None") () (EApp (EApp (EVar "numbering") (EVar "rest")) (EApp (EApp (EApp (EVar "insert") (EVar "line")) (EApp (EVar "size") (EVar "seen"))) (EVar "seen"))))))
(DTypeSig false "numberOf" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "numberOf" ((PVar "line") (PVar "numbers")) (EApp (EApp (EApp (EVar "getOr") (ELit (LInt 0))) (EVar "line")) (EVar "numbers")))
(DTypeSig false "presence" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Array") (TyCon "Bool")))))
(DFunDef false "presence" ((PVar "count") (PVar "ids")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "arrayMake") (EDictApp "count")) (EVar "False"))) (DoExpr (EApp (EApp (EVar "markAll") (EVar "ids")) (EVar "seen"))) (DoExpr (EVar "seen"))))
(DTypeSig false "markAll" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Bool")) (TyCon "Unit"))))
(DFunDef false "markAll" ((PList) PWild) (ELit LUnit))
(DFunDef false "markAll" ((PCons (PVar "i") (PVar "rest")) (PVar "seen")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EVar "True")) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "markAll") (EVar "rest")) (EVar "seen")))))
(DTypeSig false "partnered" (TyFun (TyApp (TyCon "List") (TyCon "Numbered")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "partnered" ((PVar "ls")) (EApp (EApp (EDictApp "flatMap") (EVar "partnerNumber")) (EVar "ls")))
(DTypeSig false "partnerNumber" (TyFun (TyCon "Numbered") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "partnerNumber" ((PCon "Numbered" PWild (PVar "i") (PCon "True"))) (EListLit (EVar "i")))
(DFunDef false "partnerNumber" (PWild) (EListLit))
(DTypeSig false "mergeScript" (TyFun (TyApp (TyCon "List") (TyCon "Numbered")) (TyFun (TyApp (TyCon "List") (TyCon "Numbered")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyCon "String"))) (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyCon "String"))))))))
(DFunDef false "mergeScript" ((PCons (PCon "Numbered" (PVar "l") PWild (PCon "False")) (PVar "ls")) (PVar "rs") (PVar "script") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "mergeScript") (EVar "ls")) (EVar "rs")) (EVar "script")) (EBinOp "::" (EApp (EVar "Delete") (EVar "l")) (EVar "acc"))))
(DFunDef false "mergeScript" ((PVar "ls") (PCons (PCon "Numbered" (PVar "r") PWild (PCon "False")) (PVar "rs")) (PVar "script") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "mergeScript") (EVar "ls")) (EVar "rs")) (EVar "script")) (EBinOp "::" (EApp (EVar "Insert") (EVar "r")) (EVar "acc"))))
(DFunDef false "mergeScript" ((PCons (PCon "Numbered" (PVar "l") PWild PWild) (PVar "ls")) (PCons (PCon "Numbered" PWild PWild PWild) (PVar "rs")) (PCons (PCon "Keep" PWild) (PVar "script")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "mergeScript") (EVar "ls")) (EVar "rs")) (EVar "script")) (EBinOp "::" (EApp (EVar "Keep") (EVar "l")) (EVar "acc"))))
(DFunDef false "mergeScript" ((PCons (PCon "Numbered" (PVar "l") PWild PWild) (PVar "ls")) (PVar "rs") (PCons (PCon "Delete" PWild) (PVar "script")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "mergeScript") (EVar "ls")) (EVar "rs")) (EVar "script")) (EBinOp "::" (EApp (EVar "Delete") (EVar "l")) (EVar "acc"))))
(DFunDef false "mergeScript" ((PVar "ls") (PCons (PCon "Numbered" (PVar "r") PWild PWild) (PVar "rs")) (PCons (PCon "Insert" PWild) (PVar "script")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "mergeScript") (EVar "ls")) (EVar "rs")) (EVar "script")) (EBinOp "::" (EApp (EVar "Insert") (EVar "r")) (EVar "acc"))))
(DFunDef false "mergeScript" ((PVar "ls") (PVar "rs") PWild (PVar "acc")) (EBinOp "++" (EBinOp "++" (EApp (EVar "reverse") (EVar "acc")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EVar "Delete") (EApp (EVar "lineOf") (EVar "n"))))) (EVar "ls"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EVar "Insert") (EApp (EVar "lineOf") (EVar "n"))))) (EVar "rs"))))
(DTypeSig false "lineOf" (TyFun (TyCon "Numbered") (TyCon "String")))
(DFunDef false "lineOf" ((PCon "Numbered" (PVar "l") PWild PWild)) (EVar "l"))
(DData Private "Entry" () ((variant "Entry" (ConPos (TyApp (TyCon "Edit") (TyCon "String")) (TyCon "Int") (TyCon "Int")))) ())
(DTypeSig false "splitLines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "splitLines" ((PVar "text")) (EApp (EApp (EVar "terminate") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "text"))) (EListLit)))
(DTypeSig false "terminate" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "terminate" ((PList) (PVar "acc")) (EApp (EVar "reverse") (EVar "acc")))
(DFunDef false "terminate" ((PList (PVar "lastPiece")) (PVar "acc")) (EApp (EVar "reverse") (EIf (EBinOp "==" (EVar "lastPiece") (ELit (LString ""))) (EVar "acc") (EBinOp "::" (EVar "lastPiece") (EVar "acc")))))
(DFunDef false "terminate" ((PCons (PVar "piece") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "terminate") (EVar "rest")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "piece"))) (ELit (LString "\n"))) (EVar "acc"))))
(DTypeSig false "annotate" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyApp (TyCon "List") (TyCon "Entry")))))))
(DFunDef false "annotate" ((PList) PWild PWild (PVar "acc")) (EApp (EVar "reverse") (EVar "acc")))
(DFunDef false "annotate" ((PCons (PAs "e" (PCon "Keep" PWild)) (PVar "rest")) (PVar "i") (PVar "j") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "annotate") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EApp (EVar "Entry") (EVar "e")) (EVar "i")) (EVar "j")) (EVar "acc"))))
(DFunDef false "annotate" ((PCons (PAs "e" (PCon "Delete" PWild)) (PVar "rest")) (PVar "i") (PVar "j") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "annotate") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "j")) (EBinOp "::" (EApp (EApp (EApp (EVar "Entry") (EVar "e")) (EVar "i")) (EVar "j")) (EVar "acc"))))
(DFunDef false "annotate" ((PCons (PAs "e" (PCon "Insert" PWild)) (PVar "rest")) (PVar "i") (PVar "j") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "annotate") (EVar "rest")) (EVar "i")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EApp (EVar "Entry") (EVar "e")) (EVar "i")) (EVar "j")) (EVar "acc"))))
(DTypeSig false "isKeep" (TyFun (TyCon "Entry") (TyCon "Bool")))
(DFunDef false "isKeep" ((PCon "Entry" (PCon "Keep" PWild) PWild PWild)) (EVar "True"))
(DFunDef false "isKeep" (PWild) (EVar "False"))
(DTypeSig false "runs" (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry")))))
(DFunDef false "runs" () (EApp (EVar "groupBy") (ELam ((PVar "e1") (PVar "e2")) (EBinOp "==" (EApp (EVar "isKeep") (EVar "e1")) (EApp (EVar "isKeep") (EVar "e2"))))))
(DTypeSig false "hunks" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry"))))))
(DFunDef false "hunks" ((PVar "ctx") (PVar "rs")) (EApp (EApp (EApp (EApp (EApp (EVar "hunksGo") (EVar "ctx")) (EVar "rs")) (EListLit)) (EListLit)) (EListLit)))
(DTypeSig false "hunksGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry"))) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry")))))))))
(DFunDef false "hunksGo" ((PVar "ctx") (PVar "xs0") (PVar "prev") (PVar "cur0") (PVar "acc")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "cur")) (EApp (EVar "reverse") (EApp (EApp (EVar "closeHunk") (EVar "cur")) (EVar "acc")))) (clause ((PCons (PAs "run" (PCons (PVar "entry") PWild)) (PVar "rest")) (PVar "cur")) (EIf (EApp (EVar "isKeep") (EVar "entry")) (EApp (EApp (EApp (EApp (EApp (EVar "keepRun") (EVar "ctx")) (EVar "run")) (EVar "rest")) (EVar "cur")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons (PVar "run") (PVar "rest")) (PVar "cur")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "++" (EApp (EVar "reverse") (EVar "run")) (EApp (EApp (EApp (EVar "opened") (EVar "ctx")) (EVar "prev")) (EVar "cur"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "cur0"))))
(DTypeSig false "opened" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyApp (TyCon "List") (TyCon "Entry"))))))
(DFunDef false "opened" ((PVar "ctx") (PVar "prev") (PList)) (EApp (EApp (EVar "take") (EVar "ctx")) (EApp (EVar "reverse") (EVar "prev"))))
(DFunDef false "opened" (PWild PWild (PVar "cur")) (EVar "cur"))
(DTypeSig false "keepRun" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry"))) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry")))))))))
(DFunDef false "keepRun" ((PVar "ctx") (PVar "run") (PVar "rest") (PList) (PVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "hunksGo") (EVar "ctx")) (EVar "rest")) (EVar "run")) (EListLit)) (EVar "acc")))
(DFunDef false "keepRun" ((PVar "ctx") (PVar "run") (PList) (PVar "cur") (PVar "acc")) (EApp (EVar "reverse") (EApp (EApp (EVar "closeHunk") (EBinOp "++" (EApp (EVar "reverse") (EApp (EApp (EVar "take") (EVar "ctx")) (EVar "run"))) (EVar "cur"))) (EVar "acc"))))
(DFunDef false "keepRun" ((PVar "ctx") (PVar "run") (PVar "rest") (PVar "cur") (PVar "acc")) (EIf (EBinOp "<=" (EApp (EMethodRef "length") (EVar "run")) (EBinOp "*" (ELit (LInt 2)) (EVar "ctx"))) (EApp (EApp (EApp (EApp (EApp (EVar "hunksGo") (EVar "ctx")) (EVar "rest")) (EVar "run")) (EBinOp "++" (EApp (EVar "reverse") (EVar "run")) (EVar "cur"))) (EVar "acc")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "hunksGo") (EVar "ctx")) (EVar "rest")) (EVar "run")) (EListLit)) (EApp (EApp (EVar "closeHunk") (EBinOp "++" (EApp (EVar "reverse") (EApp (EApp (EVar "take") (EVar "ctx")) (EVar "run"))) (EVar "cur"))) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "closeHunk" (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Entry"))))))
(DFunDef false "closeHunk" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "closeHunk" ((PVar "cur") (PVar "acc")) (EBinOp "::" (EApp (EVar "reverse") (EVar "cur")) (EVar "acc")))
(DTypeSig false "renderHunk" (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyCon "String")))
(DFunDef false "renderHunk" ((PList)) (ELit (LString "")))
(DFunDef false "renderHunk" ((PAs "es" (PCons (PCon "Entry" PWild (PVar "i") (PVar "j")) PWild))) (EBlock (DoLet false false (PVar "nA") (EApp (EApp (EDictApp "count") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EVar "isInsert") (EVar "e"))))) (EVar "es"))) (DoLet false false (PVar "nB") (EApp (EApp (EDictApp "count") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EVar "isDelete") (EVar "e"))))) (EVar "es"))) (DoLet false false (PVar "header") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@@ -")) (EApp (EVar "$core.display") (EApp (EApp (EVar "range") (EVar "i")) (EVar "nA")))) (ELit (LString " +"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "range") (EVar "j")) (EVar "nB")))) (ELit (LString " @@\n")))) (DoExpr (EApp (EVar "concat") (EBinOp "::" (EVar "header") (EApp (EApp (EMethodRef "map") (EVar "renderEntry")) (EVar "es")))))))
(DTypeSig false "range" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "range" ((PVar "before") (PVar "count")) (EIf (EBinOp "==" (EDictApp "count") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString ",0"))) (EIf (EBinOp "==" (EDictApp "count") (ELit (LInt 1))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "before") (ELit (LInt 1))))) (ELit (LString ""))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "before") (ELit (LInt 1))))) (ELit (LString ","))) (EApp (EVar "$core.display") (EDictApp "count"))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "isInsert" (TyFun (TyCon "Entry") (TyCon "Bool")))
(DFunDef false "isInsert" ((PCon "Entry" (PCon "Insert" PWild) PWild PWild)) (EVar "True"))
(DFunDef false "isInsert" (PWild) (EVar "False"))
(DTypeSig false "isDelete" (TyFun (TyCon "Entry") (TyCon "Bool")))
(DFunDef false "isDelete" ((PCon "Entry" (PCon "Delete" PWild) PWild PWild)) (EVar "True"))
(DFunDef false "isDelete" (PWild) (EVar "False"))
(DTypeSig false "renderEntry" (TyFun (TyCon "Entry") (TyCon "String")))
(DFunDef false "renderEntry" ((PCon "Entry" (PVar "e") PWild PWild)) (EMatch (EVar "e") (arm (PCon "Keep" (PVar "l")) () (EApp (EApp (EVar "renderLine") (ELit (LString " "))) (EVar "l"))) (arm (PCon "Delete" (PVar "l")) () (EApp (EApp (EVar "renderLine") (ELit (LString "-"))) (EVar "l"))) (arm (PCon "Insert" (PVar "l")) () (EApp (EApp (EVar "renderLine") (ELit (LString "+"))) (EVar "l")))))
(DTypeSig false "renderLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "renderLine" ((PVar "sign") (PVar "l")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "\n"))) (EVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sign"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sign"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "\n\\ No newline at end of file\n")))))
