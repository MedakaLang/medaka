# META
source_lines=613
stages=DESUGAR,MARK
# SOURCE
{- | Manipulation of `/`-separated paths as text.

   Nothing here touches the filesystem. A path is split, joined, and
   simplified by its text alone, so `normalize` cannot tell a directory
   from a symbolic link. `fs` is the module that reads the filesystem.

   An extension includes its leading dot: `extname "a.txt"` is `".txt"`.
   A name that starts with a dot and has no other dot, such as `.bashrc`,
   has no extension, and neither has `..`. -}

-- This module is the public-API sibling of the compiler-private
-- `compiler/support/path.mdk` (a minimal internal helper used by the
-- self-hosted compiler's own module loader); the two are not merged because
-- `compiler/` deliberately avoids depending on `stdlib/`'s heavier surface
-- for its own bootstrap path.

import list.{reverse, range, last}
import string.{
  split,
  startsWith,
  endsWith,
  contains,
  lastIndexOf,
  toChars,
  dropWhile,
  dropWhileEnd,
}

-- # Components

{- | The directory part of a path: everything before the last `/`.

   `"."` when the path has no `/`. A trailing `/` is itself the last `/`, so
   it is stripped without also dropping the segment before it: `dirname "a/"`
   is `"a"`, not `"."`. Apply `normalize` first to collapse a trailing slash
   when that segment should be dropped as well.

   > dirname "a/b/c.txt"
   "a/b"
   > dirname "c.txt"
   "."
   > dirname "/a"
   "/" -}
export
dirname : String -> String
dirname path = match lastIndexOf "/" path
  None => "."
  Some i =>
    let head = stringSlice 0 i path
    if head == "" then "/" else head

{- | The last component of a path: everything after the last `/`.

   The whole path when it has no `/`, and `""` when it ends in `/`. Apply
   `normalize` first to ignore a trailing slash.

   > basename "a/b/c.txt"
   "c.txt"
   > basename "a/b/"
   "" -}
export
basename : String -> String
basename path = match lastIndexOf "/" path
  None => path
  Some i => stringSlice (i + 1) (stringLength path) path

-- > basename "c.txt"
-- "c.txt"

{- | The extension of the last component, with its dot.

   `""` when there is none, including for a name that starts with its only
   dot and for the parent directory `..`.

   > extname "a/b/c.txt"
   ".txt"
   > extname ".bashrc"
   ""
   > extname "a/.."
   "" -}
export
extname : String -> String
extname path =
  let b = basename path
  match lastIndexOf "." b
    None => ""
    Some j =>
      if j == 0 || b == ".." then "" else stringSlice j (stringLength b) b

-- > extname "README"
-- ""

{- | The last component without its extension.

   > stem "a/b/c.txt"
   "c"
   > stem ".bashrc"
   ".bashrc" -}
export
stem : String -> String
stem path =
  let b = basename path
  let e = extname path
  if e == "" then b else stringSlice 0 (stringLength b - stringLength e) b

{- | Whether the last component has the extension `ext`.

   The leading dot on `ext` is optional.

   > hasExtension "txt" "a/b.txt"
   True
   > hasExtension ".md" "a/b.txt"
   False -}
export
hasExtension : String -> String -> Bool
hasExtension ext path = normalizeExt (extname path) == normalizeExt ext

normalizeExt : String -> String
normalizeExt e = if startsWith "." e || e == "" then e else "." ++ e

{- | The path with the last component's extension replaced by `ext`.

   The leading dot on `ext` is optional. When the path has no extension,
   `ext` is appended.

   > withExtension ".md" "a/b.txt"
   "a/b.md"
   > withExtension "md" "a/b"
   "a/b.md" -}
export
withExtension : String -> String -> String
withExtension ext path =
  let base = basename path
  let e = extname path
  let newBase =
    (if e == "" then
        base
      else
        stringSlice 0 (stringLength base - stringLength e) base)
      ++ normalizeExt ext
  if contains "/" path then join (dirname path) newBase else newBase

-- # Joining and splitting

{- | Two path segments joined with a single `/`.

   Slashes already at the boundary are collapsed, and an empty segment is
   skipped.

   > join "a/b" "c.txt"
   "a/b/c.txt"
   > join "a/b/" "/c.txt"
   "a/b/c.txt" -}
export
join : String -> String -> String
join a b =
  if a == "" then
    b
  else if b == "" then
    a
  else
    "\{stripTrailingSlashes a}/\{stripLeadingSlashes b}"

-- > join "" "c.txt"
-- "c.txt"
-- > join "a//" "//c.txt"
-- "a/c.txt"
-- > join "//" "a"
-- "/a"

-- `dropWhileEnd` reads the whole string, and most segments end in no slash.
stripTrailingSlashes : String -> String
stripTrailingSlashes s = if endsWith "/" s then dropWhileEnd (== '/') s else s

stripLeadingSlashes : String -> String
stripLeadingSlashes s = if startsWith "/" s then dropWhile (== '/') s else s

{- | The segments joined in order with `join`.

   `""` for the empty list.

   > joinAll ["a", "b", "c.txt"]
   "a/b/c.txt"
   > joinAll ["a/", "/b", "", "/", "c"]
   "a/b/c" -}
export
joinAll : List String -> String
joinAll [] = ""
joinAll (s :: rest) =
  if atMost joinFoldCap rest then joinAllFold s rest else joinAllPieces s rest

-- > joinAll []
-- ""

-- Past this many further segments, copying the text so far at every seam costs
-- more than keeping the pieces: a short join is faster as a plain fold.
joinFoldCap : Int
joinFoldCap = 64

atMost : Int -> List a -> Bool
atMost _ [] = True
atMost n (_ :: rest) = n > 0 && atMost (n - 1) rest

-- Same declared signature as `string.join`, but folds via `join`'s
-- slash-normalizing join (collapses a trailing/leading `/` at each seam)
-- rather than `join`'s literal separator insertion — not a real duplicate.
joinAllFold : String -> List String -> String
-- lint-disable-next-line rule-stdlib-reimpl
joinAllFold acc [] = acc
joinAllFold acc (s :: rest) = joinAllFold (join acc s) rest

-- The same join with the text kept as its pieces, last first, none empty.
-- Same declared signature as `string.join`, but slash-normalizing — not a
-- real duplicate.
joinAllPieces : String -> List String -> String
-- lint-disable-next-line rule-stdlib-reimpl
joinAllPieces s rest =
  stringConcat (reverse (joinPiecesGo (joinPieces [] s) rest))

joinPiecesGo : List String -> List String -> List String
joinPiecesGo acc [] = acc
joinPiecesGo acc (s :: rest) = joinPiecesGo (joinPieces acc s) rest

-- `join` on the pieces: the seam drops every trailing `/` of the text so
-- far and every leading `/` of `b`, and an empty side joins nothing.
joinPieces : List String -> String -> List String
joinPieces [] b = if b == "" then [] else [b]
joinPieces (top :: older) b
  | b == "" = top :: older
  | otherwise =
    let top2 = stripTrailingSlashes top
    let kept = if top2 == "" then older else top2 :: older
    let b2 = stripLeadingSlashes b
    if b2 == "" then "/" :: kept else b2 :: "/" :: kept

{- | The non-empty components of a path, split on `/`.

   `.` and `..` are kept; apply `normalize` first to resolve them.

   > segments "a/b/c.txt"
   ["a", "b", "c.txt"]
   > segments "/a//b/"
   ["a", "b"] -}
export
segments : String -> List String
segments path = filterEmpty (split "/" path)

filterEmpty : List String -> List String
filterEmpty [] = []
filterEmpty (s :: rest) =
  if s == "" then filterEmpty rest else s :: filterEmpty rest

-- # Glob patterns

{- | Whether `path` matches the glob `pattern`.

   Both are split into segments on `/`, so repeated slashes do not matter,
   but a leading `/` must be on both or on neither. Within one segment `*`
   matches any run of characters and `?` exactly one character; neither
   crosses a `/`, and a leading `.` is matched like any other character, so
   `*` and `?` match dot names. A segment that is exactly `**` matches any
   number of whole segments, none included, so `a/**/b` matches `a/b`, but
   it never consumes a segment that starts with `.` unless that segment is
   the last of a path not ending in `/`: `**/*` matches `a/.x` and not
   `.git/x`. A literal segment such as `.git` matches as written, so
   `.git/**` matches `.git/objects/x` and not `.git/.hidden/x`. `**` inside
   a longer segment acts as `*`. A pattern ending in `/` names directories
   and matches only a path ending in `/`; a pattern without one ignores a
   trailing `/` on the path. The empty pattern matches only the empty path.

   A class matches one character: `[abc]` one of those listed, `[a-z]` one
   in the range, and `[!a-z]` or `[^a-z]` one not listed. A `]` right after
   the `[`, or after its `!` or `^`, is listed, or starts a range, rather than
   closing the class, and a `[` that no `]` closes is matched as written. There are no
   braces or escapes.

   The cost is at most the product of the lengths of the pattern and the path,
   however many wildcards the pattern holds.

   > matchGlob "*.mdk" "a.mdk"
   True
   > matchGlob "*.mdk" "sub/a.mdk"
   False
   > matchGlob "a/**/b" "a/b"
   True
   > matchGlob "a/**/b" "a/x/y/b"
   True
   > matchGlob "a/**" "a/x/y"
   True
   > matchGlob "?.txt" "a.txt"
   True
   > matchGlob "?.txt" "ab.txt"
   False
   > matchGlob "a/b.txt" "a/b.txt"
   True
   > matchGlob "a**b" "axyb"
   True
   > matchGlob "a**b" "ax/yb"
   False
   > matchGlob "*" ".hidden"
   True
   > matchGlob "*/config" ".git/config"
   True
   > matchGlob "**/x" ".git/x"
   False
   > matchGlob "**/.x" "a/.x"
   True
   > matchGlob "**/*" "a/.x"
   True
   > matchGlob "**/*" ".git/x"
   False
   > matchGlob ".git/**" ".git/objects/x"
   True
   > matchGlob ".git/**" ".git/.hidden/x"
   False
   > matchGlob "sub/*/" "sub/d/"
   True
   > matchGlob "sub/*/" "sub/f"
   False
   > matchGlob "src/**/" "src/"
   True
   > matchGlob "/a/*" "/a/b"
   True
   > matchGlob "/a/*" "a/b"
   False
   > matchGlob "a/*" "a/b/"
   True
   > matchGlob "" ""
   True
   > matchGlob "" "a"
   False
   > matchGlob "*a*a*a*a*a*a*b" "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
   False
   > matchGlob "*.[ch]" "main.h"
   True
   > matchGlob "file[0-9].txt" "file7.txt"
   True
   > matchGlob "[!.]*" ".hidden"
   False
   > matchGlob "[^a-c]x" "dx"
   True
   > matchGlob "[]a]" "]"
   True
   > matchGlob "[]-a]" "^"
   True
   > matchGlob "a[" "a["
   True -}
export
matchGlob : String -> String -> Bool
matchGlob pattern path =
  isAbsolute pattern == isAbsolute path
    && (not (endsWith "/" pattern) || endsWith "/" path)
    && matchSegments (endsWith "/" path) (segments pattern) (segments path)

-- `dir` says the path names a directory, whose last segment is then not a
-- dotfile that `**` may consume.
matchSegments : Bool -> List String -> List String -> Bool
matchSegments _ [] [] = True
matchSegments _ [] _ = False
matchSegments dir (ps@("**" :: _)) xs = matchFrom dir ps xs
matchSegments _ (_ :: _) [] = False
matchSegments dir (p :: ps) (x :: xs) =
  matchSegment p x && matchSegments dir ps xs

matchSegment : String -> String -> Bool
matchSegment p x = matchChars (toList (toChars p)) (toList (toChars x))

-- `starts` says, for each position in the path from before its first segment
-- to after its last, whether the pattern's segments before `ps` match the path
-- up to there. Every pattern segment reads the path once, so the cost is the
-- product of the two lengths however many `**` the pattern holds.
matchFrom : Bool -> List String -> List String -> Bool
matchFrom dir pattern xs = go pattern (True :: map (_ => False) xs)
  where
    go [] starts = optionOr False (last starts)
    go ("**" :: ps) starts = go ps (afterSkips dir xs starts False [])
    go (p :: ps) starts =
      any (reached => reached) starts
        && go ps (False :: afterSegment p xs starts [])

-- The positions a `**` can end at: each it starts at, and each one segment
-- past such a position when that segment is one it may consume.
afterSkips : Bool -> List String -> List Bool -> Bool -> List Bool -> List Bool
afterSkips dir (x :: xs) (start :: starts) skipped acc =
  let here = start || skipped
  let consumed = here && (not (startsWith "." x) || isEmpty xs && not dir)
  afterSkips dir xs starts consumed (here :: acc)
afterSkips _ _ (start :: _) skipped acc = reverse ((start || skipped) :: acc)
afterSkips _ _ [] _ acc = reverse acc

afterSegment : String -> List String -> List Bool -> List Bool -> List Bool
afterSegment p (x :: xs) (start :: starts) acc =
  afterSegment p xs starts ((start && matchSegment p x) :: acc)
afterSegment _ _ _ acc = reverse acc

-- One piece of a segment's pattern: `*`, `?`, a character to match as
-- written, or a class, negated or not, as its ranges.
data GlobPiece = AnyRun | AnyOne | Exactly Char | OneOf Bool (List (Char, Char))

-- Matches one segment by tracking every pattern position the text read so far
-- can leave unmatched, so the cost is the text length times the pattern
-- length however many `*` the pattern holds. A run of `*` counts as one.
matchChars : List Char -> List Char -> Bool
matchChars pat cs =
  let pa = arrayFromList (globPieces pat)
  matchRun pa (closeStars pa [0]) cs

globPieces : List Char -> List GlobPiece
globPieces ('*' :: '*' :: ps) = globPieces ('*' :: ps)
globPieces ('*' :: ps) = AnyRun :: globPieces ps
globPieces ('?' :: ps) = AnyOne :: globPieces ps
globPieces ('[' :: ps) = match classAfter ps
  Some (piece, rest) => piece :: globPieces rest
  None => Exactly '[' :: globPieces ps
globPieces (p :: ps) = Exactly p :: globPieces ps
globPieces [] = []

-- A `**` may not consume a dotfile, but a later wildcard may match it:
-- > matchGlob "**/*/**/b" "x/.h/b"
-- True
-- > matchGlob "**/x/**/b" "x/.h/b"
-- False
--
-- The cost stays small however many `**` can share the path out:
-- > matchGlob (joinAll (map (_ => "**/a") (range 0 20)) ++ "/b") (joinAll (map (_ => "a") (range 0 60)))
-- False

-- The class whose `[` precedes `ps`, with what follows its `]`, or `None` when
-- no `]` closes it.
classAfter : List Char -> Option (GlobPiece, List Char)
classAfter ('!' :: ps) = classMembers True ps
classAfter ('^' :: ps) = classMembers True ps
classAfter ps = classMembers False ps

-- A `]` first is a member, or the start of a range; any later one closes the
-- class.
classMembers : Bool -> List Char -> Option (GlobPiece, List Char)
classMembers negated (']' :: '-' :: hi :: ps)
  | hi /= ']' = classRanges negated [(']', hi)] ps
classMembers negated (']' :: ps) = classRanges negated [(']', ']')] ps
classMembers negated ps = classRanges negated [] ps

classRanges : Bool ->
  List (Char, Char) ->
  List Char ->
  Option (GlobPiece, List Char)
classRanges _ _ [] = None
classRanges negated acc (']' :: rest) = Some (OneOf negated acc, rest)
classRanges negated acc (lo :: '-' :: hi :: rest)
  | hi /= ']' = classRanges negated ((lo, hi) :: acc) rest
classRanges negated acc (c :: rest) = classRanges negated ((c, c) :: acc) rest

matchRun : Array GlobPiece -> List Int -> List Char -> Bool
matchRun _ [] _ = False
matchRun pa states [] = any (== arrayLength pa) states
matchRun pa states (c :: cs) =
  matchRun pa (closeStars pa (stepStates pa c states)) cs

-- Adds, after each position at a `*`, the position that skips it.
closeStars : Array GlobPiece -> List Int -> List Int
closeStars pa states = dedupeRuns (flatMap (skipStar pa) states)

skipStar : Array GlobPiece -> Int -> List Int
skipStar pa i = match pieceAt pa i
  Some AnyRun => [i, i + 1]
  _ => [i]

pieceAt : Array GlobPiece -> Int -> Option GlobPiece
pieceAt pa i = if i < arrayLength pa then Some (arrayGetUnsafe i pa) else None

stepStates : Array GlobPiece -> Char -> List Int -> List Int
stepStates pa c states = dedupeRuns (flatMap (stepState pa c) states)

stepState : Array GlobPiece -> Char -> Int -> List Int
stepState pa c i = match pieceAt pa i
  None => []
  Some AnyRun => [i]
  Some AnyOne => [i + 1]
  Some (Exactly p) => if p == c then [i + 1] else []
  Some (OneOf negated ranges) =>
    if any ((lo, hi) => lo <= c && c <= hi) ranges /= negated then
      [i + 1]
    else
      []

-- The positions arrive in order, so equal ones are adjacent.
dedupeRuns : List Int -> List Int
dedupeRuns (a :: b :: rest) =
  if a == b then dedupeRuns (b :: rest) else a :: dedupeRuns (b :: rest)
dedupeRuns xs = xs

-- # Predicates

{- | Whether the path starts with `/`.

   > isAbsolute "/a/b"
   True
   > isAbsolute "a/b"
   False -}
export
isAbsolute : String -> Bool
isAbsolute path = startsWith "/" path

{- | The path with `prefix` removed from its front, or `None` when the path
   does not start with `prefix` at a component boundary.

   The empty prefix always matches. The prefix is whole components, so a
   prefix that ends in `/` matches nothing: to drop a leading `./`, strip
   `"."`, or use `normalize`, which drops it too.

   > stripPrefix "a/b" "a/b/c.txt"
   Some "c.txt"
   > stripPrefix "a/x" "a/b/c.txt"
   None
   > stripPrefix "./" "./a/b"
   None
   > stripPrefix "." "./a/b"
   Some "a/b" -}
export
stripPrefix : String -> String -> Option String
-- Same declared signature as `string.stripPrefix`, but component-boundary
-- aware (only strips at a `/` or the end of the path, per the doctest
-- above) rather than a plain text-prefix strip — not a real duplicate.
-- lint-disable-next-line rule-stdlib-reimpl
stripPrefix prefix path =
  let plen = stringLength prefix
  if prefix == "" then
    Some path
  else if not (startsWith prefix path) then
    None
  else if stringLength path == plen then
    Some ""
  else if stringSlice plen (plen + 1) path == "/" then
    Some (stringSlice (plen + 1) (stringLength path) path)
  else
    None

-- > stripPrefix "a/b" "a/b"
-- Some ""
-- > stripPrefix "" "a/b"
-- Some "a/b"

-- # Normalization

{- | The path simplified by its text alone.

   Repeated `/` are collapsed, `.` segments are dropped, a `..` cancels the
   segment before it, and a trailing `/` is dropped. A leading `..` on a
   relative path is kept, and a `..` above the root of an absolute path is
   dropped. The empty path becomes `"."`.

   > normalize "a//b/./c/../d"
   "a/b/d"
   > normalize "../a/../../b"
   "../../b" -}
export
normalize : String -> String
normalize path =
  let abs = isAbsolute path
  let cleaned = normGo abs (segments path) []
  let body = joinAll (reverse cleaned)
  if abs then "/" ++ body else if body == "" then "." else body

-- > normalize "/../a"
-- "/a"
-- > normalize ""
-- "."

-- `abs`: on an absolute path, a `..` with nothing left to cancel is above the
-- root and is simply dropped; on a relative path it has no target to cancel
-- against, so it is kept (e.g. `../../b`).
normGo : Bool -> List String -> List String -> List String
normGo _ [] acc = acc
normGo abs ("." :: rest) acc = normGo abs rest acc
normGo abs (".." :: rest) [] =
  if abs then normGo abs rest [] else normGo abs rest [".."]
normGo abs (".." :: rest) (top :: acc2) =
  if top == ".." then
    normGo abs rest (".." :: ".." :: acc2)
  else
    normGo abs rest acc2
normGo abs (s :: rest) acc = normGo abs rest (s :: acc)

-- ── Properties ───────────────────────────────────────────────────────────

prop "normalize is idempotent" (p : String) =
  normalize (normalize p) == normalize p

prop "joinAll folds join over its segments" (xs : List String) = match xs
  [] => joinAll xs == ""
  first :: rest => joinAll xs == joinAllFold first rest

prop "a long join with slashes at the seams agrees with the fold" (xs : List String) =
  let seams = xs ++ ["/", "a/", "", "/b"]
  match flatMap (_ => seams) (range 0 16)
    [] => True
    first :: rest => joinAll (first :: rest) == joinAllFold first rest

prop "the piece-wise join agrees with the fold" (xs : List String) = match xs
  [] => True
  first :: rest => joinAllPieces first rest == joinAllFold first rest

prop "join then split recovers both non-empty segments" (a : String) (b : String) =
  if a == "" || b == "" || contains "/" a || contains "/" b then
    True
  else
    segments (join a b) == [a, b]

prop "dirname ++ / ++ basename normalizes back to the original absolute path" (p : String) =
  if p == "" || not (isAbsolute p) then
    True
  else
    normalize (join (dirname p) (basename p)) == normalize p
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "range" false) (mem "last" false))))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "startsWith" false) (mem "endsWith" false) (mem "contains" false) (mem "lastIndexOf" false) (mem "toChars" false) (mem "dropWhile" false) (mem "dropWhileEnd" false))))
(DTypeSig true "dirname" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dirname" ((PVar "path")) (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "None") () (ELit (LString "."))) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PVar "head") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "head") (ELit (LString ""))) (ELit (LString "/")) (EVar "head")))))))
(DTypeSig true "basename" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "basename" ((PVar "path")) (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "None") () (EVar "path")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path")))))
(DTypeSig true "extname" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "extname" ((PVar "path")) (EBlock (DoLet false false (PVar "b") (EApp (EVar "basename") (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString "."))) (EVar "b")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PVar "j")) () (EIf (EBinOp "||" (EBinOp "==" (EVar "j") (ELit (LInt 0))) (EBinOp "==" (EVar "b") (ELit (LString "..")))) (ELit (LString "")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "j")) (EApp (EVar "stringLength") (EVar "b"))) (EVar "b"))))))))
(DTypeSig true "stem" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stem" ((PVar "path")) (EBlock (DoLet false false (PVar "b") (EApp (EVar "basename") (EVar "path"))) (DoLet false false (PVar "e") (EApp (EVar "extname") (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "e") (ELit (LString ""))) (EVar "b") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "b")) (EApp (EVar "stringLength") (EVar "e")))) (EVar "b"))))))
(DTypeSig true "hasExtension" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasExtension" ((PVar "ext") (PVar "path")) (EBinOp "==" (EApp (EVar "normalizeExt") (EApp (EVar "extname") (EVar "path"))) (EApp (EVar "normalizeExt") (EVar "ext"))))
(DTypeSig false "normalizeExt" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "normalizeExt" ((PVar "e")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "e")) (EBinOp "==" (EVar "e") (ELit (LString "")))) (EVar "e") (EBinOp "++" (ELit (LString ".")) (EVar "e"))))
(DTypeSig true "withExtension" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "withExtension" ((PVar "ext") (PVar "path")) (EBlock (DoLet false false (PVar "base") (EApp (EVar "basename") (EVar "path"))) (DoLet false false (PVar "e") (EApp (EVar "extname") (EVar "path"))) (DoLet false false (PVar "newBase") (EBinOp "++" (EIf (EBinOp "==" (EVar "e") (ELit (LString ""))) (EVar "base") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "base")) (EApp (EVar "stringLength") (EVar "e")))) (EVar "base"))) (EApp (EVar "normalizeExt") (EVar "ext")))) (DoExpr (EIf (EApp (EApp (EVar "contains") (ELit (LString "/"))) (EVar "path")) (EApp (EApp (EVar "join") (EApp (EVar "dirname") (EVar "path"))) (EVar "newBase")) (EVar "newBase")))))
(DTypeSig true "join" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "join" ((PVar "a") (PVar "b")) (EIf (EBinOp "==" (EVar "a") (ELit (LString ""))) (EVar "b") (EIf (EBinOp "==" (EVar "b") (ELit (LString ""))) (EVar "a") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "stripTrailingSlashes") (EVar "a")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "stripLeadingSlashes") (EVar "b")))) (ELit (LString ""))))))
(DTypeSig false "stripTrailingSlashes" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripTrailingSlashes" ((PVar "s")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "s")) (EApp (EApp (EVar "dropWhileEnd") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "/"))))) (EVar "s")) (EVar "s")))
(DTypeSig false "stripLeadingSlashes" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripLeadingSlashes" ((PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "s")) (EApp (EApp (EVar "dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "/"))))) (EVar "s")) (EVar "s")))
(DTypeSig true "joinAll" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinAll" ((PList)) (ELit (LString "")))
(DFunDef false "joinAll" ((PCons (PVar "s") (PVar "rest"))) (EIf (EApp (EApp (EVar "atMost") (EVar "joinFoldCap")) (EVar "rest")) (EApp (EApp (EVar "joinAllFold") (EVar "s")) (EVar "rest")) (EApp (EApp (EVar "joinAllPieces") (EVar "s")) (EVar "rest"))))
(DTypeSig false "joinFoldCap" (TyCon "Int"))
(DFunDef false "joinFoldCap" () (ELit (LInt 64)))
(DTypeSig false "atMost" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "atMost" (PWild (PList)) (EVar "True"))
(DFunDef false "atMost" ((PVar "n") (PCons PWild (PVar "rest"))) (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EApp (EApp (EVar "atMost") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "joinAllFold" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "joinAllFold" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "joinAllFold" ((PVar "acc") (PCons (PVar "s") (PVar "rest"))) (EApp (EApp (EVar "joinAllFold") (EApp (EApp (EVar "join") (EVar "acc")) (EVar "s"))) (EVar "rest")))
(DTypeSig false "joinAllPieces" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "joinAllPieces" ((PVar "s") (PVar "rest")) (EApp (EVar "stringConcat") (EApp (EVar "reverse") (EApp (EApp (EVar "joinPiecesGo") (EApp (EApp (EVar "joinPieces") (EListLit)) (EVar "s"))) (EVar "rest")))))
(DTypeSig false "joinPiecesGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "joinPiecesGo" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "joinPiecesGo" ((PVar "acc") (PCons (PVar "s") (PVar "rest"))) (EApp (EApp (EVar "joinPiecesGo") (EApp (EApp (EVar "joinPieces") (EVar "acc")) (EVar "s"))) (EVar "rest")))
(DTypeSig false "joinPieces" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "joinPieces" ((PList) (PVar "b")) (EIf (EBinOp "==" (EVar "b") (ELit (LString ""))) (EListLit) (EListLit (EVar "b"))))
(DFunDef false "joinPieces" ((PCons (PVar "top") (PVar "older")) (PVar "b")) (EIf (EBinOp "==" (EVar "b") (ELit (LString ""))) (EBinOp "::" (EVar "top") (EVar "older")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "top2") (EApp (EVar "stripTrailingSlashes") (EVar "top"))) (DoLet false false (PVar "kept") (EIf (EBinOp "==" (EVar "top2") (ELit (LString ""))) (EVar "older") (EBinOp "::" (EVar "top2") (EVar "older")))) (DoLet false false (PVar "b2") (EApp (EVar "stripLeadingSlashes") (EVar "b"))) (DoExpr (EIf (EBinOp "==" (EVar "b2") (ELit (LString ""))) (EBinOp "::" (ELit (LString "/")) (EVar "kept")) (EBinOp "::" (EVar "b2") (EBinOp "::" (ELit (LString "/")) (EVar "kept")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "segments" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "segments" ((PVar "path")) (EApp (EVar "filterEmpty") (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "path"))))
(DTypeSig false "filterEmpty" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "filterEmpty" ((PList)) (EListLit))
(DFunDef false "filterEmpty" ((PCons (PVar "s") (PVar "rest"))) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EVar "filterEmpty") (EVar "rest")) (EBinOp "::" (EVar "s") (EApp (EVar "filterEmpty") (EVar "rest")))))
(DTypeSig true "matchGlob" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "matchGlob" ((PVar "pattern") (PVar "path")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "isAbsolute") (EVar "pattern")) (EApp (EVar "isAbsolute") (EVar "path"))) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "pattern"))) (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "path")))) (EApp (EApp (EApp (EVar "matchSegments") (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "path"))) (EApp (EVar "segments") (EVar "pattern"))) (EApp (EVar "segments") (EVar "path")))))
(DTypeSig false "matchSegments" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "matchSegments" (PWild (PList) (PList)) (EVar "True"))
(DFunDef false "matchSegments" (PWild (PList) PWild) (EVar "False"))
(DFunDef false "matchSegments" ((PVar "dir") (PAs "ps" (PCons (PLit (LString "**")) PWild)) (PVar "xs")) (EApp (EApp (EApp (EVar "matchFrom") (EVar "dir")) (EVar "ps")) (EVar "xs")))
(DFunDef false "matchSegments" (PWild (PCons PWild PWild) (PList)) (EVar "False"))
(DFunDef false "matchSegments" ((PVar "dir") (PCons (PVar "p") (PVar "ps")) (PCons (PVar "x") (PVar "xs"))) (EBinOp "&&" (EApp (EApp (EVar "matchSegment") (EVar "p")) (EVar "x")) (EApp (EApp (EApp (EVar "matchSegments") (EVar "dir")) (EVar "ps")) (EVar "xs"))))
(DTypeSig false "matchSegment" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "matchSegment" ((PVar "p") (PVar "x")) (EApp (EApp (EVar "matchChars") (EApp (EVar "toList") (EApp (EVar "toChars") (EVar "p")))) (EApp (EVar "toList") (EApp (EVar "toChars") (EVar "x")))))
(DTypeSig false "matchFrom" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "matchFrom" ((PVar "dir") (PVar "pattern") (PVar "xs")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "starts")) (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EVar "last") (EVar "starts")))) (clause ((PCons (PLit (LString "**")) (PVar "ps")) (PVar "starts")) (EApp (EApp (EVar "go") (EVar "ps")) (EApp (EApp (EApp (EApp (EApp (EVar "afterSkips") (EVar "dir")) (EVar "xs")) (EVar "starts")) (EVar "False")) (EListLit)))) (clause ((PCons (PVar "p") (PVar "ps")) (PVar "starts")) (EBinOp "&&" (EApp (EApp (EVar "any") (ELam ((PVar "reached")) (EVar "reached"))) (EVar "starts")) (EApp (EApp (EVar "go") (EVar "ps")) (EBinOp "::" (EVar "False") (EApp (EApp (EApp (EApp (EVar "afterSegment") (EVar "p")) (EVar "xs")) (EVar "starts")) (EListLit)))))))) (EApp (EApp (EVar "go") (EVar "pattern")) (EBinOp "::" (EVar "True") (EApp (EApp (EVar "map") (ELam (PWild) (EVar "False"))) (EVar "xs"))))))
(DTypeSig false "afterSkips" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyApp (TyCon "List") (TyCon "Bool"))))))))
(DFunDef false "afterSkips" ((PVar "dir") (PCons (PVar "x") (PVar "xs")) (PCons (PVar "start") (PVar "starts")) (PVar "skipped") (PVar "acc")) (EBlock (DoLet false false (PVar "here") (EBinOp "||" (EVar "start") (EVar "skipped"))) (DoLet false false (PVar "consumed") (EBinOp "&&" (EVar "here") (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "x"))) (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "xs")) (EApp (EVar "not") (EVar "dir")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "afterSkips") (EVar "dir")) (EVar "xs")) (EVar "starts")) (EVar "consumed")) (EBinOp "::" (EVar "here") (EVar "acc"))))))
(DFunDef false "afterSkips" (PWild PWild (PCons (PVar "start") PWild) (PVar "skipped") (PVar "acc")) (EApp (EVar "reverse") (EBinOp "::" (EBinOp "||" (EVar "start") (EVar "skipped")) (EVar "acc"))))
(DFunDef false "afterSkips" (PWild PWild (PList) PWild (PVar "acc")) (EApp (EVar "reverse") (EVar "acc")))
(DTypeSig false "afterSegment" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyApp (TyCon "List") (TyCon "Bool")))))))
(DFunDef false "afterSegment" ((PVar "p") (PCons (PVar "x") (PVar "xs")) (PCons (PVar "start") (PVar "starts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "afterSegment") (EVar "p")) (EVar "xs")) (EVar "starts")) (EBinOp "::" (EBinOp "&&" (EVar "start") (EApp (EApp (EVar "matchSegment") (EVar "p")) (EVar "x"))) (EVar "acc"))))
(DFunDef false "afterSegment" (PWild PWild PWild (PVar "acc")) (EApp (EVar "reverse") (EVar "acc")))
(DData Private "GlobPiece" () ((variant "AnyRun" (ConPos)) (variant "AnyOne" (ConPos)) (variant "Exactly" (ConPos (TyCon "Char"))) (variant "OneOf" (ConPos (TyCon "Bool") (TyApp (TyCon "List") (TyTuple (TyCon "Char") (TyCon "Char")))))) ())
(DTypeSig false "matchChars" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Bool"))))
(DFunDef false "matchChars" ((PVar "pat") (PVar "cs")) (EBlock (DoLet false false (PVar "pa") (EApp (EVar "arrayFromList") (EApp (EVar "globPieces") (EVar "pat")))) (DoExpr (EApp (EApp (EApp (EVar "matchRun") (EVar "pa")) (EApp (EApp (EVar "closeStars") (EVar "pa")) (EListLit (ELit (LInt 0))))) (EVar "cs")))))
(DTypeSig false "globPieces" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "GlobPiece"))))
(DFunDef false "globPieces" ((PCons (PLit (LChar "*")) (PCons (PLit (LChar "*")) (PVar "ps")))) (EApp (EVar "globPieces") (EBinOp "::" (ELit (LChar "*")) (EVar "ps"))))
(DFunDef false "globPieces" ((PCons (PLit (LChar "*")) (PVar "ps"))) (EBinOp "::" (EVar "AnyRun") (EApp (EVar "globPieces") (EVar "ps"))))
(DFunDef false "globPieces" ((PCons (PLit (LChar "?")) (PVar "ps"))) (EBinOp "::" (EVar "AnyOne") (EApp (EVar "globPieces") (EVar "ps"))))
(DFunDef false "globPieces" ((PCons (PLit (LChar "[")) (PVar "ps"))) (EMatch (EApp (EVar "classAfter") (EVar "ps")) (arm (PCon "Some" (PTuple (PVar "piece") (PVar "rest"))) () (EBinOp "::" (EVar "piece") (EApp (EVar "globPieces") (EVar "rest")))) (arm (PCon "None") () (EBinOp "::" (EApp (EVar "Exactly") (ELit (LChar "["))) (EApp (EVar "globPieces") (EVar "ps"))))))
(DFunDef false "globPieces" ((PCons (PVar "p") (PVar "ps"))) (EBinOp "::" (EApp (EVar "Exactly") (EVar "p")) (EApp (EVar "globPieces") (EVar "ps"))))
(DFunDef false "globPieces" ((PList)) (EListLit))
(DTypeSig false "classAfter" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "Option") (TyTuple (TyCon "GlobPiece") (TyApp (TyCon "List") (TyCon "Char"))))))
(DFunDef false "classAfter" ((PCons (PLit (LChar "!")) (PVar "ps"))) (EApp (EApp (EVar "classMembers") (EVar "True")) (EVar "ps")))
(DFunDef false "classAfter" ((PCons (PLit (LChar "^")) (PVar "ps"))) (EApp (EApp (EVar "classMembers") (EVar "True")) (EVar "ps")))
(DFunDef false "classAfter" ((PVar "ps")) (EApp (EApp (EVar "classMembers") (EVar "False")) (EVar "ps")))
(DTypeSig false "classMembers" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "Option") (TyTuple (TyCon "GlobPiece") (TyApp (TyCon "List") (TyCon "Char")))))))
(DFunDef false "classMembers" ((PVar "negated") (PCons (PLit (LChar "]")) (PCons (PLit (LChar "-")) (PCons (PVar "hi") (PVar "ps"))))) (EIf (EBinOp "/=" (EVar "hi") (ELit (LChar "]"))) (EApp (EApp (EApp (EVar "classRanges") (EVar "negated")) (EListLit (ETuple (ELit (LChar "]")) (EVar "hi")))) (EVar "ps")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "classMembers" ((PVar "negated") (PCons (PLit (LChar "]")) (PVar "ps"))) (EApp (EApp (EApp (EVar "classRanges") (EVar "negated")) (EListLit (ETuple (ELit (LChar "]")) (ELit (LChar "]"))))) (EVar "ps")))
(DFunDef false "classMembers" ((PVar "negated") (PVar "ps")) (EApp (EApp (EApp (EVar "classRanges") (EVar "negated")) (EListLit)) (EVar "ps")))
(DTypeSig false "classRanges" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Char") (TyCon "Char"))) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "Option") (TyTuple (TyCon "GlobPiece") (TyApp (TyCon "List") (TyCon "Char"))))))))
(DFunDef false "classRanges" (PWild PWild (PList)) (EVar "None"))
(DFunDef false "classRanges" ((PVar "negated") (PVar "acc") (PCons (PLit (LChar "]")) (PVar "rest"))) (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "OneOf") (EVar "negated")) (EVar "acc")) (EVar "rest"))))
(DFunDef false "classRanges" ((PVar "negated") (PVar "acc") (PCons (PVar "lo") (PCons (PLit (LChar "-")) (PCons (PVar "hi") (PVar "rest"))))) (EIf (EBinOp "/=" (EVar "hi") (ELit (LChar "]"))) (EApp (EApp (EApp (EVar "classRanges") (EVar "negated")) (EBinOp "::" (ETuple (EVar "lo") (EVar "hi")) (EVar "acc"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "classRanges" ((PVar "negated") (PVar "acc") (PCons (PVar "c") (PVar "rest"))) (EApp (EApp (EApp (EVar "classRanges") (EVar "negated")) (EBinOp "::" (ETuple (EVar "c") (EVar "c")) (EVar "acc"))) (EVar "rest")))
(DTypeSig false "matchRun" (TyFun (TyApp (TyCon "Array") (TyCon "GlobPiece")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Bool")))))
(DFunDef false "matchRun" (PWild (PList) PWild) (EVar "False"))
(DFunDef false "matchRun" ((PVar "pa") (PVar "states") (PList)) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "arrayLength") (EVar "pa"))))) (EVar "states")))
(DFunDef false "matchRun" ((PVar "pa") (PVar "states") (PCons (PVar "c") (PVar "cs"))) (EApp (EApp (EApp (EVar "matchRun") (EVar "pa")) (EApp (EApp (EVar "closeStars") (EVar "pa")) (EApp (EApp (EApp (EVar "stepStates") (EVar "pa")) (EVar "c")) (EVar "states")))) (EVar "cs")))
(DTypeSig false "closeStars" (TyFun (TyApp (TyCon "Array") (TyCon "GlobPiece")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "closeStars" ((PVar "pa") (PVar "states")) (EApp (EVar "dedupeRuns") (EApp (EApp (EVar "flatMap") (EApp (EVar "skipStar") (EVar "pa"))) (EVar "states"))))
(DTypeSig false "skipStar" (TyFun (TyApp (TyCon "Array") (TyCon "GlobPiece")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "skipStar" ((PVar "pa") (PVar "i")) (EMatch (EApp (EApp (EVar "pieceAt") (EVar "pa")) (EVar "i")) (arm (PCon "Some" (PCon "AnyRun")) () (EListLit (EVar "i") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm PWild () (EListLit (EVar "i")))))
(DTypeSig false "pieceAt" (TyFun (TyApp (TyCon "Array") (TyCon "GlobPiece")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "GlobPiece")))))
(DFunDef false "pieceAt" ((PVar "pa") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "pa"))) (EApp (EVar "Some") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pa"))) (EVar "None")))
(DTypeSig false "stepStates" (TyFun (TyApp (TyCon "Array") (TyCon "GlobPiece")) (TyFun (TyCon "Char") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "stepStates" ((PVar "pa") (PVar "c") (PVar "states")) (EApp (EVar "dedupeRuns") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "stepState") (EVar "pa")) (EVar "c"))) (EVar "states"))))
(DTypeSig false "stepState" (TyFun (TyApp (TyCon "Array") (TyCon "GlobPiece")) (TyFun (TyCon "Char") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "stepState" ((PVar "pa") (PVar "c") (PVar "i")) (EMatch (EApp (EApp (EVar "pieceAt") (EVar "pa")) (EVar "i")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PCon "AnyRun")) () (EListLit (EVar "i"))) (arm (PCon "Some" (PCon "AnyOne")) () (EListLit (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm (PCon "Some" (PCon "Exactly" (PVar "p"))) () (EIf (EBinOp "==" (EVar "p") (EVar "c")) (EListLit (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EListLit))) (arm (PCon "Some" (PCon "OneOf" (PVar "negated") (PVar "ranges"))) () (EIf (EBinOp "/=" (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "lo") (PVar "hi"))) (EBinOp "&&" (EBinOp "<=" (EVar "lo") (EVar "c")) (EBinOp "<=" (EVar "c") (EVar "hi"))))) (EVar "ranges")) (EVar "negated")) (EListLit (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EListLit)))))
(DTypeSig false "dedupeRuns" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "dedupeRuns" ((PCons (PVar "a") (PCons (PVar "b") (PVar "rest")))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (EApp (EVar "dedupeRuns") (EBinOp "::" (EVar "b") (EVar "rest"))) (EBinOp "::" (EVar "a") (EApp (EVar "dedupeRuns") (EBinOp "::" (EVar "b") (EVar "rest"))))))
(DFunDef false "dedupeRuns" ((PVar "xs")) (EVar "xs"))
(DTypeSig true "isAbsolute" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isAbsolute" ((PVar "path")) (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")))
(DTypeSig true "stripPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stripPrefix" ((PVar "prefix") (PVar "path")) (EBlock (DoLet false false (PVar "plen") (EApp (EVar "stringLength") (EVar "prefix"))) (DoExpr (EIf (EBinOp "==" (EVar "prefix") (ELit (LString ""))) (EApp (EVar "Some") (EVar "path")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "path"))) (EVar "None") (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "path")) (EVar "plen")) (EApp (EVar "Some") (ELit (LString ""))) (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "plen")) (EBinOp "+" (EVar "plen") (ELit (LInt 1)))) (EVar "path")) (ELit (LString "/"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "plen") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path"))) (EVar "None"))))))))
(DTypeSig true "normalize" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "normalize" ((PVar "path")) (EBlock (DoLet false false (PVar "abs") (EApp (EVar "isAbsolute") (EVar "path"))) (DoLet false false (PVar "cleaned") (EApp (EApp (EApp (EVar "normGo") (EVar "abs")) (EApp (EVar "segments") (EVar "path"))) (EListLit))) (DoLet false false (PVar "body") (EApp (EVar "joinAll") (EApp (EVar "reverse") (EVar "cleaned")))) (DoExpr (EIf (EVar "abs") (EBinOp "++" (ELit (LString "/")) (EVar "body")) (EIf (EBinOp "==" (EVar "body") (ELit (LString ""))) (ELit (LString ".")) (EVar "body"))))))
(DTypeSig false "normGo" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "normGo" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "normGo" ((PVar "abs") (PCons (PLit (LString ".")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "normGo") (EVar "abs")) (EVar "rest")) (EVar "acc")))
(DFunDef false "normGo" ((PVar "abs") (PCons (PLit (LString "..")) (PVar "rest")) (PList)) (EIf (EVar "abs") (EApp (EApp (EApp (EVar "normGo") (EVar "abs")) (EVar "rest")) (EListLit)) (EApp (EApp (EApp (EVar "normGo") (EVar "abs")) (EVar "rest")) (EListLit (ELit (LString ".."))))))
(DFunDef false "normGo" ((PVar "abs") (PCons (PLit (LString "..")) (PVar "rest")) (PCons (PVar "top") (PVar "acc2"))) (EIf (EBinOp "==" (EVar "top") (ELit (LString ".."))) (EApp (EApp (EApp (EVar "normGo") (EVar "abs")) (EVar "rest")) (EBinOp "::" (ELit (LString "..")) (EBinOp "::" (ELit (LString "..")) (EVar "acc2")))) (EApp (EApp (EApp (EVar "normGo") (EVar "abs")) (EVar "rest")) (EVar "acc2"))))
(DFunDef false "normGo" ((PVar "abs") (PCons (PVar "s") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "normGo") (EVar "abs")) (EVar "rest")) (EBinOp "::" (EVar "s") (EVar "acc"))))
(DProp false "normalize is idempotent" ((pp "p" (TyCon "String"))) (EBinOp "==" (EApp (EVar "normalize") (EApp (EVar "normalize") (EVar "p"))) (EApp (EVar "normalize") (EVar "p"))))
(DProp false "joinAll folds join over its segments" ((pp "xs" (TyApp (TyCon "List") (TyCon "String")))) (EMatch (EVar "xs") (arm (PList) () (EBinOp "==" (EApp (EVar "joinAll") (EVar "xs")) (ELit (LString "")))) (arm (PCons (PVar "first") (PVar "rest")) () (EBinOp "==" (EApp (EVar "joinAll") (EVar "xs")) (EApp (EApp (EVar "joinAllFold") (EVar "first")) (EVar "rest"))))))
(DProp false "a long join with slashes at the seams agrees with the fold" ((pp "xs" (TyApp (TyCon "List") (TyCon "String")))) (EBlock (DoLet false false (PVar "seams") (EBinOp "++" (EVar "xs") (EListLit (ELit (LString "/")) (ELit (LString "a/")) (ELit (LString "")) (ELit (LString "/b"))))) (DoExpr (EMatch (EApp (EApp (EVar "flatMap") (ELam (PWild) (EVar "seams"))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (ELit (LInt 16)))) (arm (PList) () (EVar "True")) (arm (PCons (PVar "first") (PVar "rest")) () (EBinOp "==" (EApp (EVar "joinAll") (EBinOp "::" (EVar "first") (EVar "rest"))) (EApp (EApp (EVar "joinAllFold") (EVar "first")) (EVar "rest"))))))))
(DProp false "the piece-wise join agrees with the fold" ((pp "xs" (TyApp (TyCon "List") (TyCon "String")))) (EMatch (EVar "xs") (arm (PList) () (EVar "True")) (arm (PCons (PVar "first") (PVar "rest")) () (EBinOp "==" (EApp (EApp (EVar "joinAllPieces") (EVar "first")) (EVar "rest")) (EApp (EApp (EVar "joinAllFold") (EVar "first")) (EVar "rest"))))))
(DProp false "join then split recovers both non-empty segments" ((pp "a" (TyCon "String")) (pp "b" (TyCon "String"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "a") (ELit (LString ""))) (EBinOp "==" (EVar "b") (ELit (LString "")))) (EApp (EApp (EVar "contains") (ELit (LString "/"))) (EVar "a"))) (EApp (EApp (EVar "contains") (ELit (LString "/"))) (EVar "b"))) (EVar "True") (EBinOp "==" (EApp (EVar "segments") (EApp (EApp (EVar "join") (EVar "a")) (EVar "b"))) (EListLit (EVar "a") (EVar "b")))))
(DProp false "dirname ++ / ++ basename normalizes back to the original absolute path" ((pp "p" (TyCon "String"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "p") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "isAbsolute") (EVar "p")))) (EVar "True") (EBinOp "==" (EApp (EVar "normalize") (EApp (EApp (EVar "join") (EApp (EVar "dirname") (EVar "p"))) (EApp (EVar "basename") (EVar "p")))) (EApp (EVar "normalize") (EVar "p")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "range" false) (mem "last" false))))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "startsWith" false) (mem "endsWith" false) (mem "contains" false) (mem "lastIndexOf" false) (mem "toChars" false) (mem "dropWhile" false) (mem "dropWhileEnd" false))))
(DTypeSig true "dirname" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dirname" ((PVar "path")) (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "None") () (ELit (LString "."))) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PVar "head") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "head") (ELit (LString ""))) (ELit (LString "/")) (EVar "head")))))))
(DTypeSig true "basename" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "basename" ((PVar "path")) (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "None") () (EVar "path")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path")))))
(DTypeSig true "extname" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "extname" ((PVar "path")) (EBlock (DoLet false false (PVar "b") (EApp (EVar "basename") (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString "."))) (EVar "b")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PVar "j")) () (EIf (EBinOp "||" (EBinOp "==" (EVar "j") (ELit (LInt 0))) (EBinOp "==" (EVar "b") (ELit (LString "..")))) (ELit (LString "")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "j")) (EApp (EVar "stringLength") (EVar "b"))) (EVar "b"))))))))
(DTypeSig true "stem" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stem" ((PVar "path")) (EBlock (DoLet false false (PVar "b") (EApp (EVar "basename") (EVar "path"))) (DoLet false false (PVar "e") (EApp (EVar "extname") (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "e") (ELit (LString ""))) (EVar "b") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "b")) (EApp (EVar "stringLength") (EVar "e")))) (EVar "b"))))))
(DTypeSig true "hasExtension" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasExtension" ((PVar "ext") (PVar "path")) (EBinOp "==" (EApp (EVar "normalizeExt") (EApp (EVar "extname") (EVar "path"))) (EApp (EVar "normalizeExt") (EVar "ext"))))
(DTypeSig false "normalizeExt" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "normalizeExt" ((PVar "e")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "e")) (EBinOp "==" (EVar "e") (ELit (LString "")))) (EVar "e") (EBinOp "++" (ELit (LString ".")) (EVar "e"))))
(DTypeSig true "withExtension" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "withExtension" ((PVar "ext") (PVar "path")) (EBlock (DoLet false false (PVar "base") (EApp (EVar "basename") (EVar "path"))) (DoLet false false (PVar "e") (EApp (EVar "extname") (EVar "path"))) (DoLet false false (PVar "newBase") (EBinOp "++" (EIf (EBinOp "==" (EVar "e") (ELit (LString ""))) (EVar "base") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "base")) (EApp (EVar "stringLength") (EVar "e")))) (EVar "base"))) (EApp (EVar "normalizeExt") (EVar "ext")))) (DoExpr (EIf (EApp (EApp (EVar "contains") (ELit (LString "/"))) (EVar "path")) (EApp (EApp (EVar "join") (EApp (EVar "dirname") (EVar "path"))) (EVar "newBase")) (EVar "newBase")))))
(DTypeSig true "join" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "join" ((PVar "a") (PVar "b")) (EIf (EBinOp "==" (EVar "a") (ELit (LString ""))) (EVar "b") (EIf (EBinOp "==" (EVar "b") (ELit (LString ""))) (EVar "a") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "stripTrailingSlashes") (EVar "a")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "stripLeadingSlashes") (EVar "b")))) (ELit (LString ""))))))
(DTypeSig false "stripTrailingSlashes" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripTrailingSlashes" ((PVar "s")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "s")) (EApp (EApp (EVar "dropWhileEnd") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "/"))))) (EVar "s")) (EVar "s")))
(DTypeSig false "stripLeadingSlashes" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripLeadingSlashes" ((PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "s")) (EApp (EApp (EVar "dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "/"))))) (EVar "s")) (EVar "s")))
(DTypeSig true "joinAll" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinAll" ((PList)) (ELit (LString "")))
(DFunDef false "joinAll" ((PCons (PVar "s") (PVar "rest"))) (EIf (EApp (EApp (EVar "atMost") (EVar "joinFoldCap")) (EVar "rest")) (EApp (EApp (EVar "joinAllFold") (EVar "s")) (EVar "rest")) (EApp (EApp (EVar "joinAllPieces") (EVar "s")) (EVar "rest"))))
(DTypeSig false "joinFoldCap" (TyCon "Int"))
(DFunDef false "joinFoldCap" () (ELit (LInt 64)))
(DTypeSig false "atMost" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "atMost" (PWild (PList)) (EVar "True"))
(DFunDef false "atMost" ((PVar "n") (PCons PWild (PVar "rest"))) (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EApp (EApp (EVar "atMost") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "joinAllFold" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "joinAllFold" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "joinAllFold" ((PVar "acc") (PCons (PVar "s") (PVar "rest"))) (EApp (EApp (EVar "joinAllFold") (EApp (EApp (EVar "join") (EVar "acc")) (EVar "s"))) (EVar "rest")))
(DTypeSig false "joinAllPieces" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "joinAllPieces" ((PVar "s") (PVar "rest")) (EApp (EVar "stringConcat") (EApp (EVar "reverse") (EApp (EApp (EVar "joinPiecesGo") (EApp (EApp (EVar "joinPieces") (EListLit)) (EVar "s"))) (EVar "rest")))))
(DTypeSig false "joinPiecesGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "joinPiecesGo" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "joinPiecesGo" ((PVar "acc") (PCons (PVar "s") (PVar "rest"))) (EApp (EApp (EVar "joinPiecesGo") (EApp (EApp (EVar "joinPieces") (EVar "acc")) (EVar "s"))) (EVar "rest")))
(DTypeSig false "joinPieces" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "joinPieces" ((PList) (PVar "b")) (EIf (EBinOp "==" (EVar "b") (ELit (LString ""))) (EListLit) (EListLit (EVar "b"))))
(DFunDef false "joinPieces" ((PCons (PVar "top") (PVar "older")) (PVar "b")) (EIf (EBinOp "==" (EVar "b") (ELit (LString ""))) (EBinOp "::" (EVar "top") (EVar "older")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "top2") (EApp (EVar "stripTrailingSlashes") (EVar "top"))) (DoLet false false (PVar "kept") (EIf (EBinOp "==" (EVar "top2") (ELit (LString ""))) (EVar "older") (EBinOp "::" (EVar "top2") (EVar "older")))) (DoLet false false (PVar "b2") (EApp (EVar "stripLeadingSlashes") (EVar "b"))) (DoExpr (EIf (EBinOp "==" (EVar "b2") (ELit (LString ""))) (EBinOp "::" (ELit (LString "/")) (EVar "kept")) (EBinOp "::" (EVar "b2") (EBinOp "::" (ELit (LString "/")) (EVar "kept")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "segments" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "segments" ((PVar "path")) (EApp (EVar "filterEmpty") (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "path"))))
(DTypeSig false "filterEmpty" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "filterEmpty" ((PList)) (EListLit))
(DFunDef false "filterEmpty" ((PCons (PVar "s") (PVar "rest"))) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EVar "filterEmpty") (EVar "rest")) (EBinOp "::" (EVar "s") (EApp (EVar "filterEmpty") (EVar "rest")))))
(DTypeSig true "matchGlob" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "matchGlob" ((PVar "pattern") (PVar "path")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "isAbsolute") (EVar "pattern")) (EApp (EVar "isAbsolute") (EVar "path"))) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "pattern"))) (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "path")))) (EApp (EApp (EApp (EVar "matchSegments") (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "path"))) (EApp (EVar "segments") (EVar "pattern"))) (EApp (EVar "segments") (EVar "path")))))
(DTypeSig false "matchSegments" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "matchSegments" (PWild (PList) (PList)) (EVar "True"))
(DFunDef false "matchSegments" (PWild (PList) PWild) (EVar "False"))
(DFunDef false "matchSegments" ((PVar "dir") (PAs "ps" (PCons (PLit (LString "**")) PWild)) (PVar "xs")) (EApp (EApp (EApp (EVar "matchFrom") (EVar "dir")) (EVar "ps")) (EVar "xs")))
(DFunDef false "matchSegments" (PWild (PCons PWild PWild) (PList)) (EVar "False"))
(DFunDef false "matchSegments" ((PVar "dir") (PCons (PVar "p") (PVar "ps")) (PCons (PVar "x") (PVar "xs"))) (EBinOp "&&" (EApp (EApp (EVar "matchSegment") (EVar "p")) (EVar "x")) (EApp (EApp (EApp (EVar "matchSegments") (EVar "dir")) (EVar "ps")) (EVar "xs"))))
(DTypeSig false "matchSegment" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "matchSegment" ((PVar "p") (PVar "x")) (EApp (EApp (EVar "matchChars") (EApp (EMethodRef "toList") (EApp (EVar "toChars") (EVar "p")))) (EApp (EMethodRef "toList") (EApp (EVar "toChars") (EVar "x")))))
(DTypeSig false "matchFrom" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "matchFrom" ((PVar "dir") (PVar "pattern") (PVar "xs")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "starts")) (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EVar "last") (EVar "starts")))) (clause ((PCons (PLit (LString "**")) (PVar "ps")) (PVar "starts")) (EApp (EApp (EVar "go") (EVar "ps")) (EApp (EApp (EApp (EApp (EApp (EVar "afterSkips") (EVar "dir")) (EVar "xs")) (EVar "starts")) (EVar "False")) (EListLit)))) (clause ((PCons (PVar "p") (PVar "ps")) (PVar "starts")) (EBinOp "&&" (EApp (EApp (EDictApp "any") (ELam ((PVar "reached")) (EVar "reached"))) (EVar "starts")) (EApp (EApp (EVar "go") (EVar "ps")) (EBinOp "::" (EVar "False") (EApp (EApp (EApp (EApp (EVar "afterSegment") (EVar "p")) (EVar "xs")) (EVar "starts")) (EListLit)))))))) (EApp (EApp (EVar "go") (EVar "pattern")) (EBinOp "::" (EVar "True") (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "False"))) (EVar "xs"))))))
(DTypeSig false "afterSkips" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyApp (TyCon "List") (TyCon "Bool"))))))))
(DFunDef false "afterSkips" ((PVar "dir") (PCons (PVar "x") (PVar "xs")) (PCons (PVar "start") (PVar "starts")) (PVar "skipped") (PVar "acc")) (EBlock (DoLet false false (PVar "here") (EBinOp "||" (EVar "start") (EVar "skipped"))) (DoLet false false (PVar "consumed") (EBinOp "&&" (EVar "here") (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "x"))) (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "xs")) (EApp (EVar "not") (EVar "dir")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "afterSkips") (EVar "dir")) (EVar "xs")) (EVar "starts")) (EVar "consumed")) (EBinOp "::" (EVar "here") (EVar "acc"))))))
(DFunDef false "afterSkips" (PWild PWild (PCons (PVar "start") PWild) (PVar "skipped") (PVar "acc")) (EApp (EVar "reverse") (EBinOp "::" (EBinOp "||" (EVar "start") (EVar "skipped")) (EVar "acc"))))
(DFunDef false "afterSkips" (PWild PWild (PList) PWild (PVar "acc")) (EApp (EVar "reverse") (EVar "acc")))
(DTypeSig false "afterSegment" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyApp (TyCon "List") (TyCon "Bool")))))))
(DFunDef false "afterSegment" ((PVar "p") (PCons (PVar "x") (PVar "xs")) (PCons (PVar "start") (PVar "starts")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "afterSegment") (EVar "p")) (EVar "xs")) (EVar "starts")) (EBinOp "::" (EBinOp "&&" (EVar "start") (EApp (EApp (EVar "matchSegment") (EVar "p")) (EVar "x"))) (EVar "acc"))))
(DFunDef false "afterSegment" (PWild PWild PWild (PVar "acc")) (EApp (EVar "reverse") (EVar "acc")))
(DData Private "GlobPiece" () ((variant "AnyRun" (ConPos)) (variant "AnyOne" (ConPos)) (variant "Exactly" (ConPos (TyCon "Char"))) (variant "OneOf" (ConPos (TyCon "Bool") (TyApp (TyCon "List") (TyTuple (TyCon "Char") (TyCon "Char")))))) ())
(DTypeSig false "matchChars" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Bool"))))
(DFunDef false "matchChars" ((PVar "pat") (PVar "cs")) (EBlock (DoLet false false (PVar "pa") (EApp (EVar "arrayFromList") (EApp (EVar "globPieces") (EVar "pat")))) (DoExpr (EApp (EApp (EApp (EVar "matchRun") (EVar "pa")) (EApp (EApp (EVar "closeStars") (EVar "pa")) (EListLit (ELit (LInt 0))))) (EVar "cs")))))
(DTypeSig false "globPieces" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "GlobPiece"))))
(DFunDef false "globPieces" ((PCons (PLit (LChar "*")) (PCons (PLit (LChar "*")) (PVar "ps")))) (EApp (EVar "globPieces") (EBinOp "::" (ELit (LChar "*")) (EVar "ps"))))
(DFunDef false "globPieces" ((PCons (PLit (LChar "*")) (PVar "ps"))) (EBinOp "::" (EVar "AnyRun") (EApp (EVar "globPieces") (EVar "ps"))))
(DFunDef false "globPieces" ((PCons (PLit (LChar "?")) (PVar "ps"))) (EBinOp "::" (EVar "AnyOne") (EApp (EVar "globPieces") (EVar "ps"))))
(DFunDef false "globPieces" ((PCons (PLit (LChar "[")) (PVar "ps"))) (EMatch (EApp (EVar "classAfter") (EVar "ps")) (arm (PCon "Some" (PTuple (PVar "piece") (PVar "rest"))) () (EBinOp "::" (EVar "piece") (EApp (EVar "globPieces") (EVar "rest")))) (arm (PCon "None") () (EBinOp "::" (EApp (EVar "Exactly") (ELit (LChar "["))) (EApp (EVar "globPieces") (EVar "ps"))))))
(DFunDef false "globPieces" ((PCons (PVar "p") (PVar "ps"))) (EBinOp "::" (EApp (EVar "Exactly") (EVar "p")) (EApp (EVar "globPieces") (EVar "ps"))))
(DFunDef false "globPieces" ((PList)) (EListLit))
(DTypeSig false "classAfter" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "Option") (TyTuple (TyCon "GlobPiece") (TyApp (TyCon "List") (TyCon "Char"))))))
(DFunDef false "classAfter" ((PCons (PLit (LChar "!")) (PVar "ps"))) (EApp (EApp (EVar "classMembers") (EVar "True")) (EVar "ps")))
(DFunDef false "classAfter" ((PCons (PLit (LChar "^")) (PVar "ps"))) (EApp (EApp (EVar "classMembers") (EVar "True")) (EVar "ps")))
(DFunDef false "classAfter" ((PVar "ps")) (EApp (EApp (EVar "classMembers") (EVar "False")) (EVar "ps")))
(DTypeSig false "classMembers" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "Option") (TyTuple (TyCon "GlobPiece") (TyApp (TyCon "List") (TyCon "Char")))))))
(DFunDef false "classMembers" ((PVar "negated") (PCons (PLit (LChar "]")) (PCons (PLit (LChar "-")) (PCons (PVar "hi") (PVar "ps"))))) (EIf (EBinOp "/=" (EVar "hi") (ELit (LChar "]"))) (EApp (EApp (EApp (EVar "classRanges") (EVar "negated")) (EListLit (ETuple (ELit (LChar "]")) (EVar "hi")))) (EVar "ps")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "classMembers" ((PVar "negated") (PCons (PLit (LChar "]")) (PVar "ps"))) (EApp (EApp (EApp (EVar "classRanges") (EVar "negated")) (EListLit (ETuple (ELit (LChar "]")) (ELit (LChar "]"))))) (EVar "ps")))
(DFunDef false "classMembers" ((PVar "negated") (PVar "ps")) (EApp (EApp (EApp (EVar "classRanges") (EVar "negated")) (EListLit)) (EVar "ps")))
(DTypeSig false "classRanges" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Char") (TyCon "Char"))) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "Option") (TyTuple (TyCon "GlobPiece") (TyApp (TyCon "List") (TyCon "Char"))))))))
(DFunDef false "classRanges" (PWild PWild (PList)) (EVar "None"))
(DFunDef false "classRanges" ((PVar "negated") (PVar "acc") (PCons (PLit (LChar "]")) (PVar "rest"))) (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "OneOf") (EVar "negated")) (EVar "acc")) (EVar "rest"))))
(DFunDef false "classRanges" ((PVar "negated") (PVar "acc") (PCons (PVar "lo") (PCons (PLit (LChar "-")) (PCons (PVar "hi") (PVar "rest"))))) (EIf (EBinOp "/=" (EVar "hi") (ELit (LChar "]"))) (EApp (EApp (EApp (EVar "classRanges") (EVar "negated")) (EBinOp "::" (ETuple (EVar "lo") (EVar "hi")) (EVar "acc"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "classRanges" ((PVar "negated") (PVar "acc") (PCons (PVar "c") (PVar "rest"))) (EApp (EApp (EApp (EVar "classRanges") (EVar "negated")) (EBinOp "::" (ETuple (EVar "c") (EVar "c")) (EVar "acc"))) (EVar "rest")))
(DTypeSig false "matchRun" (TyFun (TyApp (TyCon "Array") (TyCon "GlobPiece")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Bool")))))
(DFunDef false "matchRun" (PWild (PList) PWild) (EVar "False"))
(DFunDef false "matchRun" ((PVar "pa") (PVar "states") (PList)) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "arrayLength") (EVar "pa"))))) (EVar "states")))
(DFunDef false "matchRun" ((PVar "pa") (PVar "states") (PCons (PVar "c") (PVar "cs"))) (EApp (EApp (EApp (EVar "matchRun") (EVar "pa")) (EApp (EApp (EVar "closeStars") (EVar "pa")) (EApp (EApp (EApp (EVar "stepStates") (EVar "pa")) (EVar "c")) (EVar "states")))) (EVar "cs")))
(DTypeSig false "closeStars" (TyFun (TyApp (TyCon "Array") (TyCon "GlobPiece")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "closeStars" ((PVar "pa") (PVar "states")) (EApp (EVar "dedupeRuns") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "skipStar") (EVar "pa"))) (EVar "states"))))
(DTypeSig false "skipStar" (TyFun (TyApp (TyCon "Array") (TyCon "GlobPiece")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "skipStar" ((PVar "pa") (PVar "i")) (EMatch (EApp (EApp (EVar "pieceAt") (EVar "pa")) (EVar "i")) (arm (PCon "Some" (PCon "AnyRun")) () (EListLit (EVar "i") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm PWild () (EListLit (EVar "i")))))
(DTypeSig false "pieceAt" (TyFun (TyApp (TyCon "Array") (TyCon "GlobPiece")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "GlobPiece")))))
(DFunDef false "pieceAt" ((PVar "pa") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "pa"))) (EApp (EVar "Some") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pa"))) (EVar "None")))
(DTypeSig false "stepStates" (TyFun (TyApp (TyCon "Array") (TyCon "GlobPiece")) (TyFun (TyCon "Char") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "stepStates" ((PVar "pa") (PVar "c") (PVar "states")) (EApp (EVar "dedupeRuns") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "stepState") (EVar "pa")) (EVar "c"))) (EVar "states"))))
(DTypeSig false "stepState" (TyFun (TyApp (TyCon "Array") (TyCon "GlobPiece")) (TyFun (TyCon "Char") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "stepState" ((PVar "pa") (PVar "c") (PVar "i")) (EMatch (EApp (EApp (EVar "pieceAt") (EVar "pa")) (EVar "i")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PCon "AnyRun")) () (EListLit (EVar "i"))) (arm (PCon "Some" (PCon "AnyOne")) () (EListLit (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm (PCon "Some" (PCon "Exactly" (PVar "p"))) () (EIf (EBinOp "==" (EVar "p") (EVar "c")) (EListLit (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EListLit))) (arm (PCon "Some" (PCon "OneOf" (PVar "negated") (PVar "ranges"))) () (EIf (EBinOp "/=" (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "lo") (PVar "hi"))) (EBinOp "&&" (EBinOp "<=" (EVar "lo") (EVar "c")) (EBinOp "<=" (EVar "c") (EVar "hi"))))) (EVar "ranges")) (EVar "negated")) (EListLit (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EListLit)))))
(DTypeSig false "dedupeRuns" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "dedupeRuns" ((PCons (PVar "a") (PCons (PVar "b") (PVar "rest")))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (EApp (EVar "dedupeRuns") (EBinOp "::" (EVar "b") (EVar "rest"))) (EBinOp "::" (EVar "a") (EApp (EVar "dedupeRuns") (EBinOp "::" (EVar "b") (EVar "rest"))))))
(DFunDef false "dedupeRuns" ((PVar "xs")) (EVar "xs"))
(DTypeSig true "isAbsolute" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isAbsolute" ((PVar "path")) (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")))
(DTypeSig true "stripPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stripPrefix" ((PVar "prefix") (PVar "path")) (EBlock (DoLet false false (PVar "plen") (EApp (EVar "stringLength") (EVar "prefix"))) (DoExpr (EIf (EBinOp "==" (EVar "prefix") (ELit (LString ""))) (EApp (EVar "Some") (EVar "path")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "path"))) (EVar "None") (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "path")) (EVar "plen")) (EApp (EVar "Some") (ELit (LString ""))) (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "plen")) (EBinOp "+" (EVar "plen") (ELit (LInt 1)))) (EVar "path")) (ELit (LString "/"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "plen") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path"))) (EVar "None"))))))))
(DTypeSig true "normalize" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "normalize" ((PVar "path")) (EBlock (DoLet false false (PVar "abs") (EApp (EVar "isAbsolute") (EVar "path"))) (DoLet false false (PVar "cleaned") (EApp (EApp (EApp (EVar "normGo") (EMethodRef "abs")) (EApp (EVar "segments") (EVar "path"))) (EListLit))) (DoLet false false (PVar "body") (EApp (EVar "joinAll") (EApp (EVar "reverse") (EVar "cleaned")))) (DoExpr (EIf (EMethodRef "abs") (EBinOp "++" (ELit (LString "/")) (EVar "body")) (EIf (EBinOp "==" (EVar "body") (ELit (LString ""))) (ELit (LString ".")) (EVar "body"))))))
(DTypeSig false "normGo" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "normGo" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "normGo" ((PVar "abs") (PCons (PLit (LString ".")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "normGo") (EMethodRef "abs")) (EVar "rest")) (EVar "acc")))
(DFunDef false "normGo" ((PVar "abs") (PCons (PLit (LString "..")) (PVar "rest")) (PList)) (EIf (EMethodRef "abs") (EApp (EApp (EApp (EVar "normGo") (EMethodRef "abs")) (EVar "rest")) (EListLit)) (EApp (EApp (EApp (EVar "normGo") (EMethodRef "abs")) (EVar "rest")) (EListLit (ELit (LString ".."))))))
(DFunDef false "normGo" ((PVar "abs") (PCons (PLit (LString "..")) (PVar "rest")) (PCons (PVar "top") (PVar "acc2"))) (EIf (EBinOp "==" (EVar "top") (ELit (LString ".."))) (EApp (EApp (EApp (EVar "normGo") (EMethodRef "abs")) (EVar "rest")) (EBinOp "::" (ELit (LString "..")) (EBinOp "::" (ELit (LString "..")) (EVar "acc2")))) (EApp (EApp (EApp (EVar "normGo") (EMethodRef "abs")) (EVar "rest")) (EVar "acc2"))))
(DFunDef false "normGo" ((PVar "abs") (PCons (PVar "s") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "normGo") (EMethodRef "abs")) (EVar "rest")) (EBinOp "::" (EVar "s") (EVar "acc"))))
(DProp false "normalize is idempotent" ((pp "p" (TyCon "String"))) (EBinOp "==" (EApp (EVar "normalize") (EApp (EVar "normalize") (EVar "p"))) (EApp (EVar "normalize") (EVar "p"))))
(DProp false "joinAll folds join over its segments" ((pp "xs" (TyApp (TyCon "List") (TyCon "String")))) (EMatch (EVar "xs") (arm (PList) () (EBinOp "==" (EApp (EVar "joinAll") (EVar "xs")) (ELit (LString "")))) (arm (PCons (PVar "first") (PVar "rest")) () (EBinOp "==" (EApp (EVar "joinAll") (EVar "xs")) (EApp (EApp (EVar "joinAllFold") (EVar "first")) (EVar "rest"))))))
(DProp false "a long join with slashes at the seams agrees with the fold" ((pp "xs" (TyApp (TyCon "List") (TyCon "String")))) (EBlock (DoLet false false (PVar "seams") (EBinOp "++" (EVar "xs") (EListLit (ELit (LString "/")) (ELit (LString "a/")) (ELit (LString "")) (ELit (LString "/b"))))) (DoExpr (EMatch (EApp (EApp (EDictApp "flatMap") (ELam (PWild) (EVar "seams"))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (ELit (LInt 16)))) (arm (PList) () (EVar "True")) (arm (PCons (PVar "first") (PVar "rest")) () (EBinOp "==" (EApp (EVar "joinAll") (EBinOp "::" (EVar "first") (EVar "rest"))) (EApp (EApp (EVar "joinAllFold") (EVar "first")) (EVar "rest"))))))))
(DProp false "the piece-wise join agrees with the fold" ((pp "xs" (TyApp (TyCon "List") (TyCon "String")))) (EMatch (EVar "xs") (arm (PList) () (EVar "True")) (arm (PCons (PVar "first") (PVar "rest")) () (EBinOp "==" (EApp (EApp (EVar "joinAllPieces") (EVar "first")) (EVar "rest")) (EApp (EApp (EVar "joinAllFold") (EVar "first")) (EVar "rest"))))))
(DProp false "join then split recovers both non-empty segments" ((pp "a" (TyCon "String")) (pp "b" (TyCon "String"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "a") (ELit (LString ""))) (EBinOp "==" (EVar "b") (ELit (LString "")))) (EApp (EApp (EVar "contains") (ELit (LString "/"))) (EVar "a"))) (EApp (EApp (EVar "contains") (ELit (LString "/"))) (EVar "b"))) (EVar "True") (EBinOp "==" (EApp (EVar "segments") (EApp (EApp (EVar "join") (EVar "a")) (EVar "b"))) (EListLit (EVar "a") (EVar "b")))))
(DProp false "dirname ++ / ++ basename normalizes back to the original absolute path" ((pp "p" (TyCon "String"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "p") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "isAbsolute") (EVar "p")))) (EVar "True") (EBinOp "==" (EApp (EVar "normalize") (EApp (EApp (EVar "join") (EApp (EVar "dirname") (EVar "p"))) (EApp (EVar "basename") (EVar "p")))) (EApp (EVar "normalize") (EVar "p")))))
